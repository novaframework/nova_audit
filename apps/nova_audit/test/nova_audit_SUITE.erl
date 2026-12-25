-module(nova_audit_SUITE).

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [
        log_sync_writes_via_logger_adapter,
        log_async_writes_via_worker,
        log_async_ignores_loaded_shigoto,
        log_async_enqueues_redacted_shigoto_job,
        log_async_uses_default_shigoto_queue,
        log_async_reports_shigoto_insert_error,
        log_async_reports_missing_shigoto,
        log_async_rejects_unknown_async,
        shigoto_job_writes_through_adapter,
        shigoto_job_returns_adapter_error,
        shigoto_discard_emits_write_error,
        event_gets_event_id_assigned,
        event_gets_schema_version_assigned,
        event_gets_occurred_at_assigned,
        missing_required_field_errors,
        redactor_applied_before_write,
        query_returns_not_supported_for_log_adapter,
        unknown_log_returns_error
    ].

init_per_suite(Config) ->
    _ = application:load(nova_audit),
    application:set_env(nova_audit, logs, #{
        suite => #{adapter => nova_audit_log, level => info},
        red_suite => #{
            adapter => nova_audit_log,
            level => info,
            redactor => fun(Event) -> Event#{metadata => #{<<"redacted">> => true}} end
        },
        durable => #{
            adapter => nova_audit_test_adapter,
            async => shigoto,
            shigoto_queue => ~"audit",
            redactor => fun(Event) -> Event#{metadata => #{~"redacted" => true}} end
        },
        durable_default => #{adapter => nova_audit_test_adapter, async => shigoto},
        odd_async => #{adapter => nova_audit_log, async => sometimes}
    }),
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, _} = application:ensure_all_started(nova_audit),
    Config.

init_per_testcase(_Case, Config) ->
    ok = application:set_env(shigoto, testing, manual),
    ok = application:set_env(shigoto, testing_confirm_no_persistence, true),
    shigoto_testing:reset(),
    Config.

end_per_testcase(_Case, _Config) ->
    _ = persistent_term:erase({nova_audit_test_adapter, result}),
    ok = application:unset_env(shigoto, testing),
    ok = application:unset_env(shigoto, testing_confirm_no_persistence).

end_per_suite(_Config) ->
    ok = application:stop(nova_audit),
    ok.

log_sync_writes_via_logger_adapter(_Config) ->
    ok = nova_audit:log(suite, sample_event()).

log_async_writes_via_worker(_Config) ->
    ok = nova_audit:log_async(suite, sample_event()),
    timer:sleep(50).

event_gets_event_id_assigned(_Config) ->
    Built = nova_audit_event:build(sample_event_no_id()),
    Id = maps:get(event_id, Built),
    true = is_binary(Id),
    %% UUIDv7 string length 36 (8-4-4-4-12)
    36 = byte_size(Id).

event_gets_schema_version_assigned(_Config) ->
    Built = nova_audit_event:build(sample_event_no_id()),
    1 = maps:get(schema_version, Built).

event_gets_occurred_at_assigned(_Config) ->
    Built = nova_audit_event:build(sample_event_no_id()),
    T = maps:get(occurred_at, Built),
    true = is_integer(T),
    true = T > 1_700_000_000_000_000.

missing_required_field_errors(_Config) ->
    try
        nova_audit:log(suite, nova_audit_test_typing:ill_typed(#{action => <<"x">>})),
        ct:fail(should_have_errored)
    catch
        error:{missing_required_field, actor} -> ok
    end.

redactor_applied_before_write(_Config) ->
    %% Just verify it doesn't crash; redactor returns event with replaced metadata
    ok = nova_audit:log(red_suite, sample_event()).

query_returns_not_supported_for_log_adapter(_Config) ->
    {error, query_not_supported} = nova_audit:query(suite, #{}).

unknown_log_returns_error(_Config) ->
    {error, not_found} = nova_audit:log(no_such_log, sample_event()).

sample_event() ->
    #{
        actor => #{type => user, id => <<"alice">>},
        action => <<"doc.upload">>,
        target => #{type => <<"document">>, id => <<"doc-1">>}
    }.

sample_event_no_id() -> sample_event().

log_async_ignores_loaded_shigoto(_Config) ->
    {module, shigoto} = code:ensure_loaded(shigoto),
    ok = nova_audit:log_async(suite, sample_event()),
    [] = shigoto_testing:all_enqueued().

log_async_enqueues_redacted_shigoto_job(_Config) ->
    ok = nova_audit:log_async(durable, sample_event()),
    [#{worker := ~"nova_audit_shigoto_worker", queue := ~"audit", args := Args}] =
        shigoto_testing:all_enqueued(),
    #{~"log" := ~"durable", ~"event" := Encoded} = Args,
    {ok, Event} = nova_audit_shigoto_worker:decode(Encoded),
    #{
        actor := #{type := user, id := ~"alice"},
        metadata := #{~"redacted" := true},
        event_id := <<_:36/binary>>,
        schema_version := 1
    } = Event.

log_async_uses_default_shigoto_queue(_Config) ->
    ok = nova_audit:log_async(durable_default, sample_event()),
    [#{queue := ~"default"}] = shigoto_testing:all_enqueued().

log_async_reports_shigoto_insert_error(_Config) ->
    ok = application:unset_env(shigoto, testing),
    {error, {shigoto_config, {invalid, pool, undefined}}} =
        nova_audit:log_async(durable, sample_event()).

log_async_reports_missing_shigoto(_Config) ->
    Path = code:which(shigoto),
    true = is_list(Path),
    Dir = filename:dirname(Path),
    true = code:del_path(Dir),
    _ = code:purge(shigoto),
    true = code:delete(shigoto),
    _ = code:purge(shigoto),
    try
        {error, shigoto_not_loaded} = nova_audit:log_async(durable, sample_event())
    after
        true = code:add_patha(Dir),
        {module, shigoto} = code:ensure_loaded(shigoto)
    end.

log_async_rejects_unknown_async(_Config) ->
    {error, {unsupported_async, sometimes}} = nova_audit:log_async(odd_async, sample_event()).

shigoto_job_writes_through_adapter(_Config) ->
    true = register(nova_audit_test_sink, self()),
    try
        ok = nova_audit:log_async(durable, sample_event()),
        [#{args := Args}] = shigoto_testing:all_enqueued(),
        #{} = Json = json:decode(iolist_to_binary(json:encode(Args))),
        ok = shigoto:perform_job(nova_audit_shigoto_worker, Json),
        {ok, Expected} = nova_audit_shigoto_worker:decode(maps:get(~"event", Args)),
        receive
            {written, durable, Written} -> ?assertEqual(Expected, Written)
        after 1000 -> ct:fail(not_written)
        end
    after
        unregister(nova_audit_test_sink)
    end.

shigoto_job_returns_adapter_error(_Config) ->
    persistent_term:put({nova_audit_test_adapter, result}, {error, down}),
    ok = nova_audit:log_async(durable, sample_event()),
    [#{args := Args}] = shigoto_testing:all_enqueued(),
    {error, down} = shigoto:perform_job(nova_audit_shigoto_worker, Args).

shigoto_discard_emits_write_error(_Config) ->
    Ref = make_ref(),
    Self = self(),
    ok = telemetry:attach(
        Ref,
        [nova_audit, write_error],
        fun(_, _, Meta, _) -> Self ! {Ref, Meta} end,
        undefined
    ),
    try
        ok = nova_audit:log_async(durable, sample_event()),
        [#{args := Args}] = shigoto_testing:all_enqueued(),
        ok = nova_audit_shigoto_worker:on_discard(Args, [#{~"error" => ~"down"}]),
        receive
            {Ref, #{log_name := durable, reason := {discarded, [_]}}} -> ok
        after 1000 -> ct:fail(no_write_error)
        end
    after
        telemetry:detach(Ref)
    end.
