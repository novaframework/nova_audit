-module(nova_audit_sql).
-moduledoc false.

-export([insert/2, select/3, page/2, columns/0]).

-define(COLUMNS, [
    ~"event_id",
    ~"schema_version",
    ~"occurred_at",
    ~"actor_type",
    ~"actor_id",
    ~"action",
    ~"target_type",
    ~"target_id",
    ~"outcome",
    ~"source",
    ~"request_id",
    ~"metadata"
]).

-spec columns() -> [binary()].
columns() ->
    ?COLUMNS.

-spec insert(binary(), nova_audit:event()) -> {binary(), [term()]}.
insert(Table, Event) ->
    SQL = <<
        "INSERT INTO ", Table/binary,
        " (event_id, schema_version, occurred_at, actor_type, actor_id, "
        " action, target_type, target_id, outcome, source, request_id, metadata) "
        "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12::jsonb)"
    >>,
    {SQL, event_to_params(Event)}.

-spec select(binary(), nova_audit:filter(), nova_audit_adapter:query_opts()) ->
    {ok, binary(), [term()]} | {error, invalid_cursor}.
select(Table, Filter, Opts) ->
    {Where, Params} = filter_to_where(Filter),
    case cursor_clause(maps:get(cursor, Opts, undefined), Where, Params) of
        {ok, CursorClause, Params2} ->
            SQL = iolist_to_binary([
                <<
                    "SELECT event_id, schema_version, occurred_at, actor_type, actor_id, "
                    " action, target_type, target_id, outcome, source, request_id, metadata "
                    "FROM "
                >>,
                Table,
                Where,
                CursorClause,
                <<" ORDER BY occurred_at, event_id LIMIT $">>,
                integer_to_binary(length(Params2) + 1)
            ]),
            {ok, SQL, Params2 ++ [limit(Opts)]};
        {error, _} = Err ->
            Err
    end.

-spec page([[term()]], nova_audit_adapter:query_opts()) ->
    {ok, [nova_audit:event()], nova_audit_adapter:cursor()}.
page(Rows, Opts) ->
    Events = [row_to_event(R) || R <- Rows],
    {ok, Events, next_cursor(Events, limit(Opts))}.

limit(Opts) ->
    maps:get(limit, Opts, 100).

event_to_params(Event) ->
    Actor = maps:get(actor, Event),
    Target = maps:get(target, Event, undefined),
    [
        maps:get(event_id, Event),
        maps:get(schema_version, Event, 1),
        maps:get(occurred_at, Event),
        atom_to_binary(maps:get(type, Actor)),
        maps:get(id, Actor),
        maps:get(action, Event),
        target_field(Target, type),
        target_field(Target, id),
        outcome_to_binary(maps:get(outcome, Event, undefined)),
        maps:get(source, Event, null),
        maps:get(request_id, Event, null),
        iolist_to_binary(json:encode(maps:get(metadata, Event, #{})))
    ].

target_field(undefined, _) -> null;
target_field(T, F) -> maps:get(F, T, null).

outcome_to_binary(undefined) -> null;
outcome_to_binary(A) when is_atom(A) -> atom_to_binary(A).

filter_to_where(Filter) ->
    {Clauses, Params, _N} = maps:fold(
        fun
            (actor_id, V, {Cs, Ps, N}) ->
                {[clause(<<"actor_id">>, N) | Cs], [V | Ps], N + 1};
            (action, V, {Cs, Ps, N}) ->
                {[clause(<<"action">>, N) | Cs], [V | Ps], N + 1};
            (outcome, V, {Cs, Ps, N}) ->
                {[clause(<<"outcome">>, N) | Cs], [atom_to_binary(V) | Ps], N + 1};
            (target_id, V, {Cs, Ps, N}) ->
                {[clause(<<"target_id">>, N) | Cs], [V | Ps], N + 1};
            (target_type, V, {Cs, Ps, N}) ->
                {[clause(<<"target_type">>, N) | Cs], [V | Ps], N + 1};
            (request_id, V, {Cs, Ps, N}) ->
                {[clause(<<"request_id">>, N) | Cs], [V | Ps], N + 1};
            (occurred_after, V, {Cs, Ps, N}) ->
                C = <<"occurred_at >= $", (integer_to_binary(N))/binary>>,
                {[C | Cs], [V | Ps], N + 1};
            (occurred_before, V, {Cs, Ps, N}) ->
                C = <<"occurred_at < $", (integer_to_binary(N))/binary>>,
                {[C | Cs], [V | Ps], N + 1};
            (_, _, Acc) ->
                Acc
        end,
        {[], [], 1},
        Filter
    ),
    case Clauses of
        [] -> {<<>>, []};
        _ ->
            Joined = lists:join(<<" AND ">>, lists:reverse(Clauses)),
            {iolist_to_binary([<<" WHERE ">> | Joined]), lists:reverse(Params)}
    end.

clause(Field, N) ->
    <<Field/binary, " = $", (integer_to_binary(N))/binary>>.

cursor_clause(undefined, _Where, Params) ->
    {ok, <<>>, Params};
cursor_clause(done, _Where, Params) ->
    {ok, <<>>, Params};
cursor_clause(Cursor, Where, Params) ->
    case decode_cursor(Cursor) of
        {ok, At, Id} ->
            Connector =
                case Where of
                    <<>> -> <<" WHERE ">>;
                    _ -> <<" AND ">>
                end,
            N = length(Params) + 1,
            Clause = iolist_to_binary([
                Connector,
                <<"(occurred_at, event_id) > ($">>,
                integer_to_binary(N),
                <<", $">>,
                integer_to_binary(N + 1),
                <<")">>
            ]),
            {ok, Clause, Params ++ [At, Id]};
        error ->
            {error, invalid_cursor}
    end.

decode_cursor(Cursor) when is_binary(Cursor) ->
    case binary:split(Cursor, <<",">>) of
        [At, Id] when Id =/= <<>> ->
            try
                {ok, binary_to_integer(At), Id}
            catch
                error:badarg -> error
            end;
        _ ->
            error
    end;
decode_cursor(_) ->
    error.

next_cursor([], _) ->
    done;
next_cursor(Events, Limit) when length(Events) < Limit ->
    done;
next_cursor(Events, _) ->
    #{occurred_at := At, event_id := Id} = lists:last(Events),
    <<(integer_to_binary(At))/binary, ",", Id/binary>>.

row_to_event([
    EventId,
    SchemaVersion,
    OccurredAt,
    ActorType,
    ActorId,
    Action,
    TargetType,
    TargetId,
    Outcome,
    Source,
    RequestId,
    Metadata
]) ->
    Base = #{
        event_id => EventId,
        schema_version => SchemaVersion,
        occurred_at => OccurredAt,
        actor => actor_from_row(ActorType, ActorId),
        action => Action,
        metadata => decode_metadata(Metadata)
    },
    Base1 = maybe_put(target, target_from_row(TargetType, TargetId), Base),
    Base2 = maybe_put(outcome, outcome_from_row(Outcome), Base1),
    Base3 = maybe_put(source, nullable(Source), Base2),
    maybe_put(request_id, nullable(RequestId), Base3).

actor_from_row(Type, Id) ->
    #{type => actor_type(Type), id => Id}.

actor_type(~"user") -> user;
actor_type(~"service") -> service;
actor_type(~"system") -> system;
actor_type(~"anonymous") -> anonymous;
actor_type(Type) -> Type.

target_from_row(null, _) -> undefined;
target_from_row(_, null) -> undefined;
target_from_row(Type, Id) -> #{type => Type, id => Id}.

outcome_from_row(null) -> undefined;
outcome_from_row(<<"success">>) -> success;
outcome_from_row(<<"failure">>) -> failure;
outcome_from_row(O) -> O.

nullable(null) -> undefined;
nullable(V) -> V.

maybe_put(_K, undefined, M) -> M;
maybe_put(K, V, M) -> M#{K => V}.

decode_metadata(null) -> #{};
decode_metadata(M) when is_map(M) -> M;
decode_metadata(B) when is_binary(B) ->
    try json:decode(B) of
        M when is_map(M) -> M;
        _ -> #{}
    catch
        _:_ -> #{}
    end.
