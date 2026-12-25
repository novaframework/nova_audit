-module(nova_audit_kura_SUITE).

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    write_returns_error_without_kura/1,
    write_inserts_through_kura/1,
    query_returns_events_and_cursor/1,
    query_returns_kura_error/1
]).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [
        write_returns_error_without_kura,
        write_inserts_through_kura,
        query_returns_events_and_cursor,
        query_returns_kura_error
    ].

init_per_suite(Config) ->
    _ = application:load(nova_audit),
    ok = application:set_env(nova_audit, logs, #{
        kura_suite => #{adapter => nova_audit_kura, repo => my_repo}
    }),
    {ok, _} = application:ensure_all_started(nova_audit),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(nova_audit).

write_returns_error_without_kura(_Config) ->
    {error, kura_not_loaded} = nova_audit:log(kura_suite, event()).

write_inserts_through_kura(Config) ->
    with_fake_kura(Config, {ok, []}, fun() ->
        ok = nova_audit:log(kura_suite, event()),
        receive
            {kura_query, my_repo, SQL, Params, #{keys := binary}} ->
                <<"INSERT INTO audit_events ", _/binary>> = SQL,
                ?assertEqual(12, length(Params))
        after 0 -> ct:fail(no_query)
        end
    end).

query_returns_events_and_cursor(Config) ->
    Rows = [row(~"id-a"), row(~"id-b")],
    with_fake_kura(Config, {ok, Rows}, fun() ->
        {ok, [First, _], Cursor} = nova_audit:query(kura_suite, #{}, #{limit => 2}),
        ?assertEqual(~"100,id-b", Cursor),
        ?assertMatch(
            #{
                event_id := ~"id-a",
                occurred_at := 100,
                actor := #{type := user, id := ~"alice"},
                action := ~"doc.read",
                outcome := success,
                metadata := #{~"k" := 1}
            },
            First
        ),
        ?assertNot(maps:is_key(target, First))
    end).

query_returns_kura_error(Config) ->
    with_fake_kura(Config, {error, boom}, fun() ->
        {error, boom} = nova_audit:query(kura_suite, #{})
    end).

with_fake_kura(Config, Reply, Fun) ->
    Dir = filename:join(?config(priv_dir, Config), "fake_kura"),
    ok = filelib:ensure_path(Dir),
    {ok, kura_repo_worker, Bin} = compile:forms(fake_forms()),
    ok = file:write_file(filename:join(Dir, "kura_repo_worker.beam"), Bin),
    true = code:add_patha(Dir),
    persistent_term:put(nova_audit_fake_kura_reply, Reply),
    try
        Fun()
    after
        _ = persistent_term:erase(nova_audit_fake_kura_reply),
        code:purge(kura_repo_worker),
        code:delete(kura_repo_worker),
        code:purge(kura_repo_worker),
        true = code:del_path(Dir)
    end.

fake_forms() ->
    [
        form("-module(kura_repo_worker)."),
        form("-export([query/4])."),
        form(
            "query(Repo, SQL, Params, Opts) ->\n"
            "    self() ! {kura_query, Repo, SQL, Params, Opts},\n"
            "    persistent_term:get(nova_audit_fake_kura_reply)."
        )
    ].

form(Source) ->
    {ok, Tokens, _} = erl_scan:string(Source),
    {ok, Form} = erl_parse:parse_form(Tokens),
    Form.

event() ->
    #{actor => #{type => user, id => ~"alice"}, action => ~"doc.read"}.

row(Id) ->
    #{
        ~"event_id" => Id,
        ~"schema_version" => 1,
        ~"occurred_at" => 100,
        ~"actor_type" => ~"user",
        ~"actor_id" => ~"alice",
        ~"action" => ~"doc.read",
        ~"target_type" => null,
        ~"target_id" => null,
        ~"outcome" => ~"success",
        ~"source" => null,
        ~"request_id" => null,
        ~"metadata" => ~"{\"k\":1}"
    }.
