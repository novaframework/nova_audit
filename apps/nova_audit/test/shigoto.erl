-module(shigoto).

-export([enqueue/1]).

enqueue(Job) ->
    case whereis(nova_audit_fake_shigoto) of
        undefined -> ok;
        Pid -> Pid ! {enqueued, Job}
    end,
    {ok, Job}.
