-module(nova_audit_shigoto_worker).
-moduledoc """
Durable delivery for `nova_audit:log_async/2` through
[shigoto](https://hex.pm/packages/shigoto).

A log opts in with `async => shigoto` in its spec. `nova_audit:log_async/2`
then completes and redacts the event, inserts it as a shigoto job for this
worker, and returns once the job row is committed. The job outlives a crash
or a restart of the node; shigoto runs it on a node that has the log and
retries it with its backoff when the adapter returns `{error, Reason}`.

```erlang
{nova_audit, [{logs, #{
    app_events => #{
        adapter => nova_audit_kura,
        repo => my_repo,
        async => shigoto,
        shigoto_queue => ~"audit"
    }
}}]},
{shigoto, [
    {repo, my_repo},
    {workers, [nova_audit_shigoto_worker]},
    {queues, [{~"audit", 5}]}
]}
```

shigoto is an optional dependency: add it to your release, list this module
in shigoto's `workers`, and run the queue named by `shigoto_queue` (default
`~"default"`). This module implements the `shigoto_worker` callbacks
`perform/1` and `on_discard/2` without declaring the behaviour, so
nova_audit compiles without shigoto.

The job args hold the log name and the event in a JSON-safe form, after
redaction. The event keeps its `event_id`, so a retried or repeated job
writes the same event; the Postgres adapters ignore an `event_id` that is
already stored. A job that uses all its attempts is discarded and reported
as a `[nova_audit, write_error]` telemetry event with reason
`{discarded, Errors}`. It stays in shigoto's tables until they are pruned and
can be retried with `shigoto:retry/1`.
""".

-export([enqueue/3, perform/1, on_discard/2]).
-export([encode/1, decode/1]).

-define(EVENT_KEYS, #{
    ~"actor" => actor,
    ~"action" => action,
    ~"occurred_at" => occurred_at,
    ~"event_id" => event_id,
    ~"schema_version" => schema_version,
    ~"target" => target,
    ~"outcome" => outcome,
    ~"source" => source,
    ~"request_id" => request_id,
    ~"metadata" => metadata
}).

-define(PARTY_KEYS, #{~"id" => id, ~"type" => type, ~"attributes" => attributes}).

-doc """
Insert a shigoto job that writes `Event` to `LogName`.

`Event` is expected to be completed and redacted already, as
`nova_audit:log_async/2` passes it. The job goes to the queue named by the
spec's `shigoto_queue`, or shigoto's default queue.

Returns `ok` once shigoto has stored the job, `{error, shigoto_not_loaded}`
if shigoto is not available, `{error, {invalid_event, Reason}}` if the event
cannot be encoded as JSON, or `{error, Reason}` when shigoto refuses or fails
the insert.
""".
-spec enqueue(nova_audit:log_name(), nova_audit:event(), map()) -> ok | {error, term()}.
enqueue(LogName, Event, Spec) ->
    case loaded() of
        true ->
            case encode(Event) of
                {ok, Encoded} ->
                    Args = #{~"log" => atom_to_binary(LogName), ~"event" => Encoded},
                    insert(job(Args, Spec));
                {error, _} = Err ->
                    Err
            end;
        false ->
            {error, shigoto_not_loaded}
    end.

-doc """
Run a job inserted by `enqueue/3`: decode the event and write it through the
log's adapter, as `nova_audit:log/2` does, without redacting it again.

Returns the adapter's result, so shigoto retries on `{error, Reason}`. Also
returns `{error, {unknown_log, Name}}` when no log of that name exists on
this node, `{error, not_found}` when the log is not running, and
`{error, invalid_event}` or `{error, invalid_args}` for args it cannot read.
""".
-spec perform(map()) -> ok | {error, term()}.
perform(#{~"log" := Log, ~"event" := Encoded}) ->
    case {log_name(Log), decode(Encoded)} of
        {{ok, Name}, {ok, Event}} -> write(Name, Event);
        {{error, _} = Err, _} -> Err;
        {_, {error, _} = Err} -> Err
    end;
perform(_Args) ->
    {error, invalid_args}.

-doc """
Report a discarded job as a `[nova_audit, write_error]` telemetry event with
reason `{discarded, Errors}`, and log it at error level.
""".
-spec on_discard(map(), [map()]) -> ok.
on_discard(Args, Errors) ->
    Log =
        case Args of
            #{~"log" := L} -> L;
            _ -> undefined
        end,
    Name =
        case log_name(Log) of
            {ok, N} -> N;
            {error, _} -> Log
        end,
    Event =
        case Args of
            #{~"event" := E} -> E;
            _ -> undefined
        end,
    _ = nova_audit_telemetry:write_error(Name, {discarded, Errors}, Event),
    ok.

-doc """
Encode an event as a map with binary keys that JSON-encodes losslessly.

Atom keys, the actor `type` and `outcome` become binaries; `metadata` must
already be JSON. Returns `{error, {invalid_event, Reason}}` when it is not.
""".
-spec encode(nova_audit:event()) -> {ok, map()} | {error, {invalid_event, term()}}.
encode(Event) ->
    Encoded = #{key(K) => value(K, V) || K := V <- Event},
    try json:encode(Encoded) of
        _ -> {ok, Encoded}
    catch
        error:Reason -> {error, {invalid_event, Reason}}
    end.

-doc """
Rebuild an event from `encode/1` output, or from the same map after a JSON
round trip.

Only the documented event keys, the four actor types and the two outcomes
become atoms, through a fixed mapping; any other key or value stays a binary,
so untrusted job args cannot create atoms. Returns `{error, invalid_event}`
unless the result has an `actor` map with an `id` and a binary `action`.
""".
-spec decode(term()) -> {ok, nova_audit:event()} | {error, invalid_event}.
decode(Encoded) when is_map(Encoded) ->
    Event = #{field(K) => field_value(field(K), V) || K := V <- Encoded},
    case Event of
        #{actor := #{id := Id}, action := Action} when is_binary(Id), is_binary(Action) ->
            {ok, Event};
        _ ->
            {error, invalid_event}
    end;
decode(_) ->
    {error, invalid_event}.

write(Name, Event) ->
    case nova_audit_registry:lookup(Name) of
        {ok, Adapter, State, _Worker} ->
            nova_audit_telemetry:span(log, Name, Adapter, fun() -> Adapter:write(Event, State) end);
        {error, _} = Err ->
            Err
    end.

loaded() ->
    case code:ensure_loaded(shigoto) of
        {module, shigoto} -> erlang:function_exported(shigoto, insert, 1);
        {error, _} -> false
    end.

job(Args, #{shigoto_queue := Queue}) ->
    #{worker => ?MODULE, args => Args, queue => Queue};
job(Args, _Spec) ->
    #{worker => ?MODULE, args => Args}.

insert(Job) ->
    try apply(shigoto, insert, [Job]) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    catch
        error:Reason -> {error, Reason};
        exit:Reason -> {error, Reason}
    end.

log_name(Log) when is_binary(Log) ->
    try
        {ok, binary_to_existing_atom(Log)}
    catch
        error:badarg -> {error, {unknown_log, Log}}
    end;
log_name(Log) ->
    {error, {unknown_log, Log}}.

key(K) when is_atom(K) -> atom_to_binary(K);
key(K) -> K.

value(actor, Actor) when is_map(Actor) -> party(Actor);
value(target, Target) when is_map(Target) -> party(Target);
value(outcome, Outcome) when is_atom(Outcome) -> atom_to_binary(Outcome);
value(_, V) -> V.

party(Party) ->
    #{key(K) => party_value(K, V) || K := V <- Party}.

party_value(type, Type) when is_atom(Type) -> atom_to_binary(Type);
party_value(_, V) -> V.

field(K) -> maps:get(K, ?EVENT_KEYS, K).

field_value(actor, Actor) when is_map(Actor) ->
    #{party_field(K) => actor_value(party_field(K), V) || K := V <- Actor};
field_value(target, Target) when is_map(Target) ->
    #{party_field(K) => V || K := V <- Target};
field_value(outcome, ~"success") ->
    success;
field_value(outcome, ~"failure") ->
    failure;
field_value(_, V) ->
    V.

party_field(K) -> maps:get(K, ?PARTY_KEYS, K).

actor_value(type, Type) when is_binary(Type) -> nova_audit_event:actor_type(Type);
actor_value(_, V) -> V.
