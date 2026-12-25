-module(nova_audit_worker).
-moduledoc """
Per-log async worker for `nova_audit`.

Backbone for `nova_audit:log_async/2`.
Bounded mailbox; on overflow, the oldest queued event is kept and the
newest is dropped. Drops emit `[nova_audit, overflow]` telemetry events
so consumers can alarm.

In-flight events are lost on process crash. For "must land" events use
the synchronous `nova_audit:log/2` path, or `async => shigoto` on the log
(see `m:nova_audit_shigoto_worker`).
""".

-behaviour(gen_server).

-export([start_link/3, write/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(DEFAULT_MAX_QUEUE, 10_000).

-define(NAME_KEY, nova_audit_worker_name).
-define(MAX_KEY, nova_audit_worker_max_queue).

-record(state, {
    name :: atom(),
    adapter :: module(),
    adapter_state :: term()
}).

-doc """
Start an unregistered worker that writes events for the log `Name` by calling
`Adapter:write(Event, AdapterState)`.

Adapters start one from their own start-up and register it alongside their
state. The mailbox bound is the log spec's `max_queue` from the `logs` app
env, default 10000. Write errors are logged and emitted as
`[nova_audit, write_error]` telemetry events; the worker carries on.
""".
-spec start_link(atom(), module(), term()) -> gen_server:start_ret().
start_link(Name, Adapter, AdapterState) ->
    gen_server:start_link(?MODULE, {Name, Adapter, AdapterState}, []).

-doc """
Queue `Event` on `Worker`, or drop it if the worker's mailbox already holds
`max_queue` messages.

A drop emits a `[nova_audit, overflow]` telemetry event. Returns `ok` either
way. The bound is read with `erlang:process_info/2`, so this never waits on
the worker.
""".
-spec write(pid(), nova_audit:event()) -> ok.
write(Worker, Event) ->
    Info = erlang:process_info(Worker, [
        message_queue_len, {dictionary, ?MAX_KEY}, {dictionary, ?NAME_KEY}
    ]),
    case Info of
        [{message_queue_len, N}, {_, Max}, {_, Name}] when is_integer(Max), N >= Max ->
            nova_audit_telemetry:overflow(Name);
        _ ->
            Worker ! {nova_audit_write, Event}
    end,
    ok.

-doc false.
init({Name, Adapter, AdapterState}) ->
    Logs = application:get_env(nova_audit, logs, #{}),
    MaxQueue =
        case maps:get(Name, Logs, #{}) of
            #{max_queue := M} -> M;
            _ -> ?DEFAULT_MAX_QUEUE
        end,
    erlang:put(?NAME_KEY, Name),
    erlang:put(?MAX_KEY, MaxQueue),
    {ok, #state{name = Name, adapter = Adapter, adapter_state = AdapterState}}.

-doc false.
handle_call(_, _, S) ->
    {reply, {error, unknown_call}, S}.

-doc false.
handle_cast(_, S) ->
    {noreply, S}.

-doc false.
handle_info(
    {nova_audit_write, Event},
    S = #state{adapter = A, adapter_state = AS, name = Name}
) ->
    case A:write(Event, AS) of
        ok -> ok;
        {error, Reason} -> nova_audit_telemetry:write_error(Name, Reason, Event)
    end,
    {noreply, S};
handle_info(_, S) ->
    {noreply, S}.
