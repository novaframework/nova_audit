-module(nova_audit_adapter).
-moduledoc """
Behaviour for nova_audit adapters.

Adapters own their own process. The `State` returned at registration time is
opaque to `nova_audit` and passed back to every callback.

## Append-only contract

Adapters MUST NOT expose update or delete operations through this behaviour.
The audit log is append-only by API contract. Storage-level enforcement
(database privileges, immutable buckets) is the operator's responsibility;
see `nova_audit_kura:hardening_sql/0` for the Kura-backed pattern.
""".

-doc "Name of an audit log, as configured under the `logs` app env.".
-type log_name() :: atom().
-doc "An audit event. See `t:nova_audit:event/0`.".
-type event() :: nova_audit:event().
-doc "A query filter. See `t:nova_audit:filter/0`.".
-type filter() :: nova_audit:filter().
-doc """
Query options. `limit` caps the number of events returned; `cursor` is a
value returned by a previous `query/3` call. Adapters choose their own default
limit.
""".
-type query_opts() :: #{cursor => binary() | done, limit => pos_integer()}.
-doc "Pagination cursor. An adapter-defined binary to pass back for the next page, or `done` when there are no more results.".
-type cursor() :: binary() | done.

-export_type([log_name/0, query_opts/0, cursor/0]).

-doc """
Start the adapter process for the log `Name`.

Called by the nova_audit supervisor with the log's spec from the `logs` app
env. During start the adapter must build its `State`, start a worker with
`nova_audit_worker:start_link/3` for `nova_audit:log_async/2`, and register
both with nova_audit's internal registry
(`nova_audit_registry:register(Name, Module, State, Worker)`). The registry
monitors the registering process and drops the entry when it exits.
""".
-callback start_link(Name :: log_name(), Opts :: map()) -> {ok, pid()} | {error, term()}.
-doc """
Persist one event.

`Event` has already been completed (`event_id`, `occurred_at`,
`schema_version`) and passed through the log's redactor. Called in the
caller's process by `nova_audit:log/2`, whose return value this becomes, and
in the worker process for async writes, where `{error, Reason}` is logged and
reported as a `[nova_audit, write_error]` telemetry event. For a log with
`async => shigoto` it is also called from a shigoto job, which is retried on
`{error, Reason}` and may write the same `event_id` again; ignore an
`event_id` that is already stored. `State` must therefore be safe to use
from any process.
""".
-callback write(Event :: event(), State :: term()) -> ok | {error, term()}.
-doc """
Return events matching `Filter`, oldest first, with a cursor for the next
page. Every filter key present must match. Adapters that cannot read events
back return `{error, query_not_supported}`.
""".
-callback query(Filter :: filter(), Opts :: query_opts(), State :: term()) ->
    {ok, [event()], cursor()} | {error, term()}.
