-module(nova_audit_sql_tests).

-include_lib("eunit/include/eunit.hrl").

known_actor_type_test() ->
    {ok, [#{actor := Actor}], done} = nova_audit_sql:page([row(~"service")], #{}),
    ?assertEqual(#{type => service, id => ~"svc"}, Actor).

unknown_actor_type_test() ->
    Type = ~"robot_never_an_atom_9c1",
    {ok, [#{actor := Actor}], done} = nova_audit_sql:page([row(Type)], #{}),
    ?assertEqual(#{type => Type, id => ~"svc"}, Actor),
    ?assertError(badarg, binary_to_existing_atom(Type)).

row(Type) ->
    [~"id", 1, 100, Type, ~"svc", ~"x", null, null, null, null, null, null].

insert_ignores_stored_event_id_test() ->
    {SQL, _} = nova_audit_sql:insert(~"audit_events", #{
        event_id => ~"id",
        occurred_at => 1,
        actor => #{type => user, id => ~"a"},
        action => ~"x"
    }),
    ?assertMatch({_, _}, binary:match(SQL, ~" ON CONFLICT (event_id) DO NOTHING")).
