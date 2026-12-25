-module(nova_audit_pgo_SUITE).

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct.hrl").

all() ->
    [
        write_returns_error_when_pgo_not_loaded,
        query_returns_error_when_pgo_not_loaded,
        hardening_sql_returns_revoke_statements,
        schema_sql_returns_create_table,
        starts_via_supervisor,
        cursor_keeps_rows_with_equal_timestamps,
        invalid_cursor_returns_error
    ].

init_per_suite(Config) ->
    _ = application:load(nova_audit),
    application:set_env(nova_audit, logs, #{
        pgo_suite => #{adapter => nova_audit_pgo, pool => fake_pool, table => <<"audit_events">>}
    }),
    {ok, _} = application:ensure_all_started(nova_audit),
    Config.

end_per_suite(_) ->
    application:stop(nova_audit),
    ok.

starts_via_supervisor(_Config) ->
    %% Adapter starts even though pgo isn't loaded; calls will fail at write/query
    {ok, _, _, _} = nova_audit_registry:lookup(pgo_suite).

write_returns_error_when_pgo_not_loaded(_Config) ->
    {error, pgo_not_loaded} = nova_audit:log(pgo_suite, sample_event()).

query_returns_error_when_pgo_not_loaded(_Config) ->
    {error, pgo_not_loaded} = nova_audit:query(pgo_suite, #{}).

hardening_sql_returns_revoke_statements(_Config) ->
    {ok, [First | _]} = nova_audit_pgo:hardening_sql(),
    true = binary:match(First, <<"REVOKE">>) =/= nomatch.

schema_sql_returns_create_table(_Config) ->
    Sql = nova_audit_pgo:schema_sql(),
    true = binary:match(Sql, <<"CREATE TABLE">>) =/= nomatch,
    true = binary:match(Sql, <<"audit_events">>) =/= nomatch.

sample_event() ->
    #{
        actor => #{type => user, id => <<"alice">>},
        action => <<"x">>
    }.

cursor_keeps_rows_with_equal_timestamps(_Config) ->
    with_fake_pgo(fun() ->
        persistent_term:put(nova_audit_fake_pgo_reply, #{rows => [row(~"id-a"), row(~"id-b")]}),
        {ok, [_, _], Cursor} = nova_audit:query(pgo_suite, #{}, #{limit => 2}),
        flush_queries(),
        persistent_term:put(nova_audit_fake_pgo_reply, #{rows => []}),
        {ok, [], done} = nova_audit:query(pgo_suite, #{}, #{limit => 2, cursor => Cursor}),
        receive
            {pgo_query, SQL, Params} ->
                true = binary:match(SQL, ~"(occurred_at, event_id) > ($1, $2)") =/= nomatch,
                true = binary:match(SQL, ~"ORDER BY occurred_at, event_id") =/= nomatch,
                [100, ~"id-b", 2] = Params
        after 0 -> ct:fail(no_query)
        end
    end).

invalid_cursor_returns_error(_Config) ->
    with_fake_pgo(fun() ->
        persistent_term:put(nova_audit_fake_pgo_reply, #{rows => []}),
        {error, invalid_cursor} = nova_audit:query(pgo_suite, #{}, #{cursor => ~"nope"})
    end).

with_fake_pgo(Fun) ->
    {module, pgo} = code:ensure_loaded(pgo),
    try
        Fun()
    after
        _ = persistent_term:erase(nova_audit_fake_pgo_reply),
        code:purge(pgo),
        code:delete(pgo),
        flush_queries()
    end.

flush_queries() ->
    receive
        {pgo_query, _, _} -> flush_queries()
    after 0 -> ok
    end.

row(Id) ->
    {Id, 1, 100, ~"user", ~"alice", ~"x", null, null, null, null, null, null}.
