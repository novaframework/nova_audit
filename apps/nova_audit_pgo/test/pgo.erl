-module(pgo).

-export([query/3]).

query(SQL, Params, _Opts) ->
    self() ! {pgo_query, SQL, Params},
    persistent_term:get(nova_audit_fake_pgo_reply).
