-module(nova_audit_kura).
-moduledoc """
Kura-backed adapter for `nova_audit`.

Writes events to a Postgres table through Kura's raw SQL API,
`kura_repo_worker:query/4`, so no Kura schema module is needed. Schema is
defined by the consumer via `rebar3 kura compile` migrations; see this
module's `schema_sql/0` for the recommended shape.

## Configuration

```erlang
#{
    adapter => nova_audit_kura,
    repo => my_repo,
    table => audit_events
}
```

`repo` is the Kura repo module (default `default`); `table` defaults to
`audit_events`.

## Hardening

After running the consumer's Kura migration, apply `hardening_sql/0` to
REVOKE UPDATE and DELETE privileges on the audit table for the application
role. The audit log is append-only by API contract; database-level
enforcement closes the gap.

```erlang
{ok, [Revoke | _PerRoleExample]} = nova_audit_kura:hardening_sql(),
%% Apply Revoke with admin credentials, not from the application.
```
""".

-behaviour(gen_server).
-behaviour(nova_audit_adapter).

-export([start_link/2]).
-export([write/2, query/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export([hardening_sql/0, hardening_sql/1, schema_sql/0]).

-record(state, {name :: atom(), handle :: term()}).
-record(handle, {
    name :: atom(),
    repo :: atom(),
    table :: binary()
}).

-doc false.
start_link(Name, Opts) ->
    gen_server:start_link(?MODULE, {Name, Opts}, []).

-doc """
Insert `Event` as one row with a parameterised `INSERT` through
`kura_repo_worker:query/4` on the configured repo. `metadata` is JSON-encoded.
The insert has `ON CONFLICT (event_id) DO NOTHING`, so writing an `event_id`
that is already stored returns `ok` and leaves the stored row alone; the
table needs a primary key or unique index on `event_id`.

Returns `ok` on insert, the error Kura returns, or `{error, kura_not_loaded}`
if `kura_repo_worker` cannot be loaded or does not export `query/4`.
""".
-spec write(nova_audit:event(), #handle{}) -> ok | {error, term()}.
write(Event, #handle{repo = Repo, table = Table}) ->
    {SQL, Params} = nova_audit_sql:insert(Table, Event),
    case run(Repo, SQL, Params) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end.

-doc """
Select events matching `Filter`, ordered by `occurred_at` then `event_id`,
through `kura_repo_worker:query/4`.

Paging and decoding work as in `nova_audit_pgo:query/3`: `limit` defaults to
100, the cursor encodes the last event's `occurred_at` and `event_id`, and a
cursor that does not decode returns `{error, invalid_cursor}`. Other errors
are reported as in `write/2`.
""".
-spec query(nova_audit:filter(), nova_audit_adapter:query_opts(), #handle{}) ->
    {ok, [nova_audit:event()], nova_audit_adapter:cursor()} | {error, term()}.
query(Filter, Opts, #handle{repo = Repo, table = Table}) ->
    case nova_audit_sql:select(Table, Filter, Opts) of
        {ok, SQL, Params} ->
            case run(Repo, SQL, Params) of
                {ok, Rows} -> nova_audit_sql:page([values(R) || R <- Rows], Opts);
                {error, _} = Err -> Err
            end;
        {error, _} = Err ->
            Err
    end.

-doc false.
init({Name, Opts}) ->
    Repo = maps:get(repo, Opts, default),
    Table = to_binary(maps:get(table, Opts, audit_events)),
    Handle = #handle{name = Name, repo = Repo, table = Table},
    {ok, Worker} = nova_audit_worker:start_link(Name, ?MODULE, Handle),
    ok = nova_audit_registry:register(Name, ?MODULE, Handle, Worker),
    {ok, #state{name = Name, handle = Handle}}.

-doc false.
handle_call(_, _, S) -> {reply, {error, unknown_call}, S}.
-doc false.
handle_cast(_, S) -> {noreply, S}.
-doc false.
handle_info(_, S) -> {noreply, S}.

-doc "Same as `hardening_sql/1` for the table `audit_events`.".
-spec hardening_sql() -> {ok, [binary()]}.
hardening_sql() ->
    hardening_sql(<<"audit_events">>).

-doc """
SQL that revokes `UPDATE` and `DELETE` on `Table` from `PUBLIC`.

Returns three binaries: the `REVOKE ... FROM PUBLIC;` statement followed by
two `--` comment lines showing the per-role form to adapt. `Table` is
interpolated into the SQL unescaped, so pass a trusted identifier. Run the
statement with admin credentials, not as the application role.
""".
-spec hardening_sql(binary()) -> {ok, [binary()]}.
hardening_sql(Table) ->
    {ok, [
        <<"REVOKE UPDATE, DELETE ON ", Table/binary, " FROM PUBLIC;">>,
        <<"-- Apply per-role grant separately, e.g.:">>,
        <<"-- REVOKE UPDATE, DELETE ON ", Table/binary, " FROM your_app_role;">>
    ]}.

-doc """
Recommended Postgres DDL for the audit table: `CREATE TABLE IF NOT EXISTS
audit_events` plus indexes on `occurred_at`, `actor_id`, `action`,
`target_id` and `request_id`. The table name is fixed at `audit_events`.
""".
-spec schema_sql() -> binary().
schema_sql() ->
    <<
        "CREATE TABLE IF NOT EXISTS audit_events (\n"
        "  event_id        UUID PRIMARY KEY,\n"
        "  schema_version  INTEGER NOT NULL DEFAULT 1,\n"
        "  occurred_at     BIGINT NOT NULL,\n"
        "  actor_type      TEXT NOT NULL,\n"
        "  actor_id        TEXT NOT NULL,\n"
        "  action          TEXT NOT NULL,\n"
        "  target_type     TEXT,\n"
        "  target_id       TEXT,\n"
        "  outcome         TEXT,\n"
        "  source          TEXT,\n"
        "  request_id      TEXT,\n"
        "  metadata        JSONB NOT NULL DEFAULT '{}'::jsonb\n"
        ");\n"
        "CREATE INDEX audit_events_occurred_at_idx ON audit_events (occurred_at);\n"
        "CREATE INDEX audit_events_actor_id_idx ON audit_events (actor_id);\n"
        "CREATE INDEX audit_events_action_idx ON audit_events (action);\n"
        "CREATE INDEX audit_events_target_id_idx ON audit_events (target_id) WHERE target_id IS NOT NULL;\n"
        "CREATE INDEX audit_events_request_id_idx ON audit_events (request_id) WHERE request_id IS NOT NULL;\n"
    >>.

%% Internal

run(Repo, SQL, Params) ->
    case code:ensure_loaded(kura_repo_worker) of
        {module, M} ->
            case erlang:function_exported(M, query, 4) of
                true -> apply(M, query, [Repo, SQL, Params, #{keys => binary}]);
                false -> {error, kura_not_loaded}
            end;
        {error, _} ->
            {error, kura_not_loaded}
    end.

values(Row) ->
    [maps:get(Column, Row, null) || Column <- nova_audit_sql:columns()].

to_binary(B) when is_binary(B) -> B;
to_binary(A) when is_atom(A) -> atom_to_binary(A).
