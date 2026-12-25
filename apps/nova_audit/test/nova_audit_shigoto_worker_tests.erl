-module(nova_audit_shigoto_worker_tests).

-include_lib("eunit/include/eunit.hrl").

round_trip_test() ->
    _ = rand:seed(exsss, {1, 2, 3}),
    [round_trip(event()) || _ <- lists:seq(1, 500)].

round_trip(Event) ->
    {ok, Encoded} = nova_audit_shigoto_worker:encode(Event),
    ?assertEqual({ok, Event}, nova_audit_shigoto_worker:decode(Encoded)),
    Json = json:decode(iolist_to_binary(json:encode(Encoded))),
    ?assertEqual({ok, Event}, nova_audit_shigoto_worker:decode(Json)).

encoded_is_binary_keyed_test() ->
    {ok, Encoded} = nova_audit_shigoto_worker:encode(#{
        actor => #{type => service, id => ~"svc"},
        action => ~"x",
        outcome => failure
    }),
    ?assertEqual(
        #{
            ~"actor" => #{~"type" => ~"service", ~"id" => ~"svc"},
            ~"action" => ~"x",
            ~"outcome" => ~"failure"
        },
        Encoded
    ).

unknown_values_stay_binary_test() ->
    Count = erlang:system_info(atom_count),
    {ok, Event} = nova_audit_shigoto_worker:decode(#{
        ~"actor" => #{~"type" => ~"robot_9d2f", ~"id" => ~"r", ~"extra_7c1e" => ~"v"},
        ~"action" => ~"x",
        ~"outcome" => ~"maybe_4b1a",
        ~"unknown_key_3e8d" => 1
    }),
    ?assertEqual(
        #{
            actor => #{type => ~"robot_9d2f", id => ~"r", ~"extra_7c1e" => ~"v"},
            action => ~"x",
            outcome => ~"maybe_4b1a",
            ~"unknown_key_3e8d" => 1
        },
        Event
    ),
    ?assertEqual(Count, erlang:system_info(atom_count)).

decode_rejects_incomplete_test() ->
    ?assertEqual({error, invalid_event}, nova_audit_shigoto_worker:decode(#{~"action" => ~"x"})),
    ?assertEqual(
        {error, invalid_event},
        nova_audit_shigoto_worker:decode(#{~"actor" => ~"a", ~"action" => ~"x"})
    ),
    ?assertEqual({error, invalid_event}, nova_audit_shigoto_worker:decode(~"x")).

encode_rejects_non_json_metadata_test() ->
    ?assertMatch(
        {error, {invalid_event, _}},
        nova_audit_shigoto_worker:encode(#{
            actor => #{type => user, id => ~"a"},
            action => ~"x",
            metadata => #{~"k" => {not_json}}
        })
    ).

perform_rejects_unknown_log_test() ->
    ?assertEqual(
        {error, {unknown_log, ~"no_such_log_5f0a"}},
        nova_audit_shigoto_worker:perform(#{~"log" => ~"no_such_log_5f0a", ~"event" => #{}})
    ),
    ?assertEqual({error, invalid_args}, nova_audit_shigoto_worker:perform(#{})).

event() ->
    Optional = [
        {occurred_at, rand:uniform(1 bsl 52)},
        {event_id, text()},
        {schema_version, rand:uniform(5)},
        {target, party(text())},
        {outcome, pick([success, failure])},
        {source, text()},
        {request_id, text()},
        {metadata, json_object(2)}
    ],
    Base = #{actor => party(pick([user, service, system, anonymous])), action => text()},
    maps:merge(Base, maps:from_list([KV || KV <- Optional, rand:uniform(2) =:= 1])).

party(Type) ->
    P = #{type => Type, id => text()},
    case rand:uniform(2) of
        1 -> P;
        2 -> P#{attributes => #{text() => text() || _ <- lists:seq(1, rand:uniform(3))}}
    end.

json_object(Depth) ->
    #{text() => json_value(Depth) || _ <- lists:seq(1, rand:uniform(4) - 1)}.

json_value(0) ->
    pick([text(), rand:uniform(1000) - 500, rand:uniform() * 100, true, false, null]);
json_value(Depth) ->
    case rand:uniform(6) of
        1 -> json_object(Depth - 1);
        2 -> [json_value(Depth - 1) || _ <- lists:seq(1, rand:uniform(3) - 1)];
        _ -> json_value(0)
    end.

text() ->
    unicode:characters_to_binary([pick([$a, $Z, $0, $-, $\s, 16#e5, 16#4e8b]) || _ <- lists:seq(0, rand:uniform(8))]).

pick(List) ->
    lists:nth(rand:uniform(length(List)), List).
