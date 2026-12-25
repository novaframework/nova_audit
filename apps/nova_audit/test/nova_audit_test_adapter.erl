-module(nova_audit_test_adapter).

-behaviour(gen_server).
-behaviour(nova_audit_adapter).

-export([start_link/2, write/2, query/3]).
-export([init/1, handle_call/3, handle_cast/2]).

start_link(Name, Opts) ->
    gen_server:start_link(?MODULE, {Name, Opts}, []).

write(Event, #{pool := Pool, table := Table}) ->
    {SQL, Params} = nova_audit_sql:insert(Table, Event),
    case shigoto_db:query(Pool, SQL, Params) of
        #{command := insert} -> ok;
        {error, _} = Err -> Err
    end;
write(Event, #{name := Name}) ->
    case whereis(nova_audit_test_sink) of
        undefined -> ok;
        Pid -> Pid ! {written, Name, Event}
    end,
    persistent_term:get({?MODULE, result}, ok).

query(_Filter, _Opts, _State) ->
    {error, query_not_supported}.

init({Name, Opts}) ->
    State = maps:merge(#{name => Name}, maps:with([pool, table], Opts)),
    {ok, Worker} = nova_audit_worker:start_link(Name, ?MODULE, State),
    ok = nova_audit_registry:register(Name, ?MODULE, State, Worker),
    {ok, State}.

handle_call(_, _, S) -> {reply, {error, unknown_call}, S}.
handle_cast(_, S) -> {noreply, S}.
