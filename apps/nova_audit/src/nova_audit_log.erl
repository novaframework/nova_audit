-module(nova_audit_log).
-moduledoc """
OTP-logger adapter for `nova_audit`.

Writes events as a structured report via `logger:log/2` at a configurable
level.
Useful for dev environments and deployments without a database. Does NOT
support `query/3` — events are not retained for read-back.

## Configuration

```erlang
#{adapter => nova_audit_log, level => info}
```
""".

-behaviour(gen_server).
-behaviour(nova_audit_adapter).

-export([start_link/2]).
-export([write/2, query/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {name :: atom(), level :: logger:level()}).
-record(handle, {name :: atom(), level :: logger:level()}).

-doc false.
start_link(Name, Opts) ->
    gen_server:start_link(?MODULE, {Name, Opts}, []).

-doc "Log `Event` with `logger:log/2` at the configured level as the report `#{event => nova_audit, log_name => Name, audit_event => Event}`. Always returns `ok`.".
-spec write(nova_audit:event(), #handle{}) -> ok.
write(Event, #handle{level = Level, name = Name}) ->
    logger:log(Level, #{event => nova_audit, log_name => Name, audit_event => Event}),
    ok.

-doc "Not supported. Always returns `{error, query_not_supported}`.".
-spec query(nova_audit:filter(), nova_audit_adapter:query_opts(), term()) ->
    {error, query_not_supported}.
query(_Filter, _Opts, _State) ->
    {error, query_not_supported}.

-doc false.
init({Name, Opts}) ->
    Level = maps:get(level, Opts, info),
    Handle = #handle{name = Name, level = Level},
    {ok, Worker} = nova_audit_worker:start_link(Name, ?MODULE, Handle),
    ok = nova_audit_registry:register(Name, ?MODULE, Handle, Worker),
    {ok, #state{name = Name, level = Level}}.

-doc false.
handle_call(_, _, S) -> {reply, {error, unknown_call}, S}.
-doc false.
handle_cast(_, S) -> {noreply, S}.
-doc false.
handle_info(_, S) -> {noreply, S}.
