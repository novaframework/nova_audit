-module(nova_audit_shigoto_SUITE).

-export([all/0, init_per_suite/1, end_per_suite/1, end_per_testcase/2]).
-export([
    async_event_lands_after_drain/1,
    redelivered_event_is_written_once/1,
    failed_write_is_retried/1
]).

-include_lib("stdlib/include/assert.hrl").

-define(POOL, nova_audit_test_pool).

all() ->
    [
        async_event_lands_after_drain,
        redelivered_event_is_written_once,
        failed_write_is_retried
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(telemetry),
    case start_pool() of
        ok ->
            setup(),
            Config;
        {error, Reason} ->
            case os:getenv("CI") of
                false -> {skip, {no_postgres, Reason}};
                _ -> ct:fail({no_postgres, Reason})
            end
    end.

end_per_suite(_Config) ->
    _ = application:stop(nova_audit),
    _ = shigoto_migration:down(?POOL),
    _ = query(~"DROP TABLE IF EXISTS audit_events", []),
    ok.

end_per_testcase(_Case, _Config) ->
    _ = query(~"ALTER TABLE IF EXISTS audit_events_moved RENAME TO audit_events", []),
    #{} = query(~"TRUNCATE audit_events", []),
    #{} = query(~"DELETE FROM shigoto_jobs", []),
    ok.

async_event_lands_after_drain(_Config) ->
    ok = nova_audit:log_async(e2e, event(#{})),
    ?assertEqual([~"available"], job_states()),
    ?assertEqual([], rows()),
    ok = shigoto:drain_queue(~"audit"),
    ?assertEqual([~"completed"], job_states()),
    [#{actor_type := ~"user", actor_id := ~"alice", action := ~"doc.upload", metadata := Meta}] =
        rows(),
    ?assertEqual(#{~"redacted" => true}, json:decode(Meta)).

redelivered_event_is_written_once(_Config) ->
    Event = event(#{event_id => ~"01a2aed0-047b-7b9f-923b-67153570577c"}),
    ok = nova_audit:log_async(e2e, Event),
    ok = nova_audit:log_async(e2e, Event),
    ok = shigoto:drain_queue(~"audit"),
    ?assertEqual([~"completed", ~"completed"], job_states()),
    ?assertMatch([#{event_id := ~"01a2aed0-047b-7b9f-923b-67153570577c"}], rows()).

failed_write_is_retried(_Config) ->
    #{} = query(~"ALTER TABLE audit_events RENAME TO audit_events_moved", []),
    ok = nova_audit:log_async(e2e, event(#{})),
    ok = shigoto:drain_queue(~"audit"),
    ?assertEqual([~"retryable"], job_states()),
    #{} = query(~"ALTER TABLE audit_events_moved RENAME TO audit_events", []),
    #{} = query(~"UPDATE shigoto_jobs SET scheduled_at = now()", []),
    ok = shigoto:drain_queue(~"audit"),
    ?assertEqual([~"completed"], job_states()),
    ?assertMatch([#{action := ~"doc.upload"}], rows()).

start_pool() ->
    Port = list_to_integer(os:getenv("NOVA_AUDIT_TEST_DB_PORT", "5558")),
    Conn = #{
        host => "localhost",
        port => Port,
        database => "nova_audit_test",
        user => "postgres",
        password => "root",
        pool_size => 2
    },
    try shigoto_db:start_pool(?POOL, Conn) of
        {ok, _} ->
            case query(~"SELECT 1", []) of
                #{rows := [_]} -> ok;
                Other -> {error, Other}
            end;
        {error, _} = Err ->
            Err
    catch
        Class:Reason -> {error, {Class, Reason}}
    end.

setup() ->
    ok = application:set_env(shigoto, pool, ?POOL),
    ok = application:set_env(shigoto, workers, [nova_audit_shigoto_worker]),
    ok = shigoto_migration:up(?POOL),
    _ = query(~"DROP TABLE IF EXISTS audit_events", []),
    [
        #{} = query(Statement, [])
     || Statement <- binary:split(nova_audit_kura:schema_sql(), ~";\n", [global]),
        Statement =/= <<>>
    ],
    _ = application:load(nova_audit),
    ok = application:set_env(nova_audit, logs, #{
        e2e => #{
            adapter => nova_audit_test_adapter,
            pool => ?POOL,
            table => ~"audit_events",
            async => shigoto,
            shigoto_queue => ~"audit",
            redactor => fun(E) -> E#{metadata => #{~"redacted" => true}} end
        }
    }),
    {ok, _} = application:ensure_all_started(nova_audit),
    ok.

event(Extra) ->
    maps:merge(
        #{
            actor => #{type => user, id => ~"alice"},
            action => ~"doc.upload",
            metadata => #{~"email" => ~"alice@example.com"}
        },
        Extra
    ).

job_states() ->
    #{rows := Rows} = query(~"SELECT state FROM shigoto_jobs ORDER BY id", []),
    [State || #{state := State} <- Rows].

rows() ->
    #{rows := Rows} = query(
        ~"SELECT event_id::text AS event_id, actor_type, actor_id, action, metadata::text AS metadata FROM audit_events",
        []
    ),
    Rows.

query(SQL, Params) ->
    shigoto_db:query(?POOL, SQL, Params).
