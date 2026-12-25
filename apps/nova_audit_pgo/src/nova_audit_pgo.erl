-module(nova_audit_pgo).
-moduledoc """
pgo-backed adapter for `nova_audit`.

Writes events directly to a Postgres table via `pgo`, bypassing any ORM
layer. Useful for apps that already use pgo (or want to) and don't want
Kura as a transitive dependency.

## Configuration

```erlang
#{
    adapter => nova_audit_pgo,
    pool => default,
    table => <<"audit_events">>
}
```

The `pgo` pool must be started by the application; this adapter does NOT
manage pool lifecycle.

## Schema

Uses the same table shape as `nova_audit_kura`. See
`nova_audit_pgo:schema_sql/0` (identical to `nova_audit_kura:schema_sql/0`).

## Hardening

After applying the schema, REVOKE UPDATE and DELETE on the audit table
for your application role. See `nova_audit_pgo:hardening_sql/0` or use
the Kura adapter's helper interchangeably.

## pg_types configuration

For UUIDv7 round-tripping through pgo, configure `pg_types` with
`uuid_format=string` at startup so `event_id` arrives as a binary on
both write and read paths.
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
    pool :: atom(),
    table :: binary()
}).

-doc false.
start_link(Name, Opts) ->
    gen_server:start_link(?MODULE, {Name, Opts}, []).

-doc """
Insert `Event` as one row with a parameterised `INSERT` through `pgo:query/3`
on the configured pool. `metadata` is JSON-encoded. As in
`nova_audit_kura:write/2`, an `event_id` that is already stored is ignored.

Returns `ok` on insert, `{error, Reason}` on a pgo error,
`{error, {unexpected_pgo_result, Result}}` for any other result, and
`{error, pgo_not_loaded}` if the `pgo` module cannot be loaded or does not
export `query/3`.
""".
-spec write(nova_audit:event(), #handle{}) -> ok | {error, term()}.
write(Event, #handle{pool = Pool, table = Table}) ->
    {SQL, Params} = nova_audit_sql:insert(Table, Event),
    case pgo_available() of
        true ->
            case apply(pgo, query, [SQL, Params, #{pool => Pool}]) of
                #{command := insert} -> ok;
                #{error := Reason} -> {error, Reason};
                Other -> {error, {unexpected_pgo_result, Other}}
            end;
        false ->
            {error, pgo_not_loaded}
    end.

-doc """
Select events matching `Filter`, ordered by `occurred_at` then `event_id`,
through `pgo:query/3`.

`limit` defaults to 100. The returned cursor encodes the last event's
`occurred_at` and `event_id` when a full page came back, otherwise `done`;
passing it back selects the rows after that pair, so rows sharing a timestamp
are neither skipped nor repeated. A cursor that does not decode returns
`{error, invalid_cursor}`. Rows are converted back to `t:nova_audit:event/0`
maps, with null columns left out; an `actor_type` other than the four
`t:nova_audit:actor_type/0` values stays a binary rather than becoming an
atom. Other errors are reported as in
`write/2`.
""".
-spec query(nova_audit:filter(), nova_audit_adapter:query_opts(), #handle{}) ->
    {ok, [nova_audit:event()], nova_audit_adapter:cursor()} | {error, term()}.
query(Filter, Opts, #handle{pool = Pool, table = Table}) ->
    case nova_audit_sql:select(Table, Filter, Opts) of
        {ok, SQL, Params} -> select(Pool, SQL, Params, Opts);
        {error, _} = Err -> Err
    end.

select(Pool, SQL, Params, Opts) ->
    case pgo_available() of
        true ->
            case apply(pgo, query, [SQL, Params, #{pool => Pool}]) of
                #{rows := Rows} ->
                    nova_audit_sql:page([tuple_to_list(R) || R <- Rows], Opts);
                #{error := Reason} ->
                    {error, Reason};
                Other ->
                    {error, {unexpected_pgo_result, Other}}
            end;
        false ->
            {error, pgo_not_loaded}
    end.

-doc false.
init({Name, Opts}) ->
    Pool = maps:get(pool, Opts, default),
    Table = to_binary(maps:get(table, Opts, <<"audit_events">>)),
    Handle = #handle{name = Name, pool = Pool, table = Table},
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

-doc "Same DDL as `nova_audit_kura:schema_sql/0`, which it calls.".
-spec schema_sql() -> binary().
schema_sql() ->
    nova_audit_kura:schema_sql().

%% Internal

pgo_available() ->
    case code:ensure_loaded(pgo) of
        {module, pgo} -> erlang:function_exported(pgo, query, 3);
        {error, _} -> false
    end.

to_binary(B) when is_binary(B) -> B;
to_binary(A) when is_atom(A) -> atom_to_binary(A).
