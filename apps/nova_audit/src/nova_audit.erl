-module(nova_audit).
-moduledoc """
Public API for the nova_audit library.

Append-only domain-event log. "Who did what when" trail. Compounds the
compliance story for DORA, NIS2, GDPR, AI Act audit-trail requirements.

## Quick start

```erlang
%% sys.config
{nova_audit, [{logs, #{
    app_events => #{
        adapter => nova_audit_kura,
        repo => default,
        table => audit_events,
        redactor => fun my_app:redact_pii/1
    },
    access_log => #{adapter => nova_audit_log, level => info}
}}]}.

%% application code
Event = #{
    actor => #{type => user, id => <<"alice">>},
    action => <<"document.delete">>,
    target => #{type => <<"document">>, id => <<"doc-42">>},
    outcome => success
},
ok = nova_audit:log(app_events, Event).
```

## Append-only

The public API has no update or delete. Storage-level enforcement is the
operator's responsibility; see `nova_audit_kura:hardening_sql/0` for the
Postgres-revoke pattern.

## Redaction

Per-log `redactor => fun((event()) -> event())` is applied before the
adapter sees the event. Write-time only. Query-time access control is the
caller's responsibility; this library exposes raw events from `query/2,3`.
""".

-export([log/2, log_async/2, query/2, query/3]).

-doc "Name of an audit log, as configured under the `logs` app env.".
-type log_name() :: atom().
-doc "Kind of actor that performed the action.".
-type actor_type() :: user | service | system | anonymous.
-doc "Who performed the action. `attributes` holds extra binary key/value pairs.".
-type actor() :: #{
    id := binary(),
    type := actor_type(),
    attributes => #{binary() => binary()}
}.
-doc "What the action was performed on. `attributes` holds extra binary key/value pairs.".
-type target() :: #{
    id := binary(),
    type := binary(),
    attributes => #{binary() => binary()}
}.
-doc """
An audit event.

`actor` and `action` are required. `event_id` (a UUIDv7 string),
`occurred_at` (system time in microseconds) and `schema_version` are filled
in by `log/2` and `log_async/2`; a caller-supplied `event_id` or
`occurred_at` is kept, `schema_version` is always overwritten with the
current version.
""".
-type event() :: #{
    actor := actor(),
    action := binary(),
    occurred_at => non_neg_integer(),
    event_id => binary(),
    schema_version => pos_integer(),
    target => target(),
    outcome => success | failure,
    source => binary(),
    request_id => binary(),
    metadata => #{binary() => term()}
}.
-doc """
Query filter. Every key present must match. `occurred_after` is inclusive and
`occurred_before` exclusive, both in microseconds.
""".
-type filter() :: #{
    actor_id => binary(),
    action => binary(),
    occurred_after => non_neg_integer(),
    occurred_before => non_neg_integer(),
    outcome => success | failure,
    target_id => binary(),
    target_type => binary(),
    request_id => binary()
}.

-export_type([log_name/0, actor/0, target/0, event/0, filter/0]).

-doc """
Write `Event` to the log `LogName` synchronously in the calling process.

Completes the event (see `t:event/0`), applies the log's `redactor` if one is
configured, then calls the adapter's `write/2` and returns its result.
Returns `{error, not_found}` if no log called `LogName` is running. Raises
`{missing_required_field, actor | action}` if a required field is missing.
Emits `[nova_audit, log, start | stop | exception]` telemetry events.
""".
-spec log(log_name(), event()) -> ok | {error, term()}.
log(LogName, Event0) ->
    Event = nova_audit_event:build(Event0),
    with_log(LogName, fun(Adapter, State, _Worker, Spec) ->
        Redacted = apply_redactor(Spec, Event),
        nova_audit_telemetry:span(log, LogName, Adapter, fun() ->
            Adapter:write(Redacted, State)
        end)
    end).

-doc """
Queue `Event` for writing to the log `LogName` without waiting for the
adapter.

Completes and redacts the event as `log/2` does. If the `shigoto` module is
loaded, the event is enqueued as a shigoto job on the `nova_audit` queue for
the `nova_audit_shigoto_job` worker module and the result of
`shigoto:enqueue/1` is returned, or `ok` if it raises. Otherwise the event is
sent to the log's worker (see `nova_audit_worker:write/2`) and `ok` is
returned whether or not it was queued. Neither path reports whether the event
was written.

Returns `{error, not_found}` if no log called `LogName` is running. Raises
`{missing_required_field, actor | action}` if a required field is missing.
""".
-spec log_async(log_name(), event()) -> ok | {error, term()}.
log_async(LogName, Event0) ->
    Event = nova_audit_event:build(Event0),
    with_log(LogName, fun(Adapter, _State, Worker, Spec) ->
        Redacted = apply_redactor(Spec, Event),
        dispatch_async(LogName, Worker, Adapter, Redacted)
    end).

-doc "Query the log `LogName` with default options. Same as `query/3` with empty options.".
-spec query(log_name(), filter()) ->
    {ok, [event()], nova_audit_adapter:cursor()} | {error, term()}.
query(LogName, Filter) ->
    query(LogName, Filter, #{}).

-doc """
Query the log `LogName` through its adapter's `query/3`.

Events are returned as stored: redaction only happens at write time and
access control is the caller's responsibility. Returns `{error, not_found}` if no log called `LogName` is
running. Emits `[nova_audit, query, start | stop | exception]` telemetry
events.
""".
-spec query(log_name(), filter(), nova_audit_adapter:query_opts()) ->
    {ok, [event()], nova_audit_adapter:cursor()} | {error, term()}.
query(LogName, Filter, Opts) ->
    with_log(LogName, fun(Adapter, State, _Worker, _Spec) ->
        nova_audit_telemetry:span(query, LogName, Adapter, fun() ->
            Adapter:query(Filter, Opts, State)
        end)
    end).

%% Internal

with_log(LogName, Fun) ->
    case nova_audit_registry:lookup(LogName) of
        {ok, Adapter, State, Worker} ->
            Spec = log_spec(LogName),
            Fun(Adapter, State, Worker, Spec);
        {error, _} = E ->
            E
    end.

log_spec(LogName) ->
    case application:get_env(nova_audit, logs, #{}) of
        #{LogName := Spec} -> Spec;
        _ -> #{}
    end.

apply_redactor(#{redactor := F}, Event) when is_function(F, 1) ->
    F(Event);
apply_redactor(_, Event) ->
    Event.

dispatch_async(LogName, Worker, Adapter, Event) ->
    case shigoto_available() of
        true -> shigoto_enqueue(LogName, Adapter, Event);
        false -> nova_audit_worker:write(Worker, Event)
    end.

shigoto_available() ->
    case code:is_loaded(shigoto) of
        {file, _} -> true;
        false -> false
    end.

shigoto_enqueue(LogName, Adapter, Event) ->
    try
        M = shigoto,
        F = enqueue,
        apply(M, F, [#{
            queue => nova_audit,
            module => nova_audit_shigoto_job,
            args => #{log_name => LogName, adapter => Adapter, event => Event}
        }])
    catch
        _:_ -> ok
    end.
