%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

%% MEASUREMENT ONLY, not a regression test: it asserts nothing about the
%% counts it reports. Temporary; see `_design/aae/SYNC_ADMISSION.md` §10.8
%% (M1, M2).
%%
%% A 3-node cluster. One node holds ?PEER_CELLS registrations, the victim
%% holds ?OWN_CELLS. The victim restarts with no bootstrap budget, so the
%% probes are in place before any bootstrap commits; the budget is then
%% opened and the calls are counted until the reactor is idle. Repeated with
%% two snapshot batch sizes on the serving nodes.
-module(bondy_rib_rebuild_measure_SUITE).

-compile([nowarn_export_all, export_all]).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-define(H, bondy_aae_cluster_SUITE).
-define(URI, <<"com.bondy.rib_measure">>).
-define(PEER_CELLS, 1280).
-define(OWN_CELLS, 320).
-define(CONVERGE_MS, 180000).
-define(PORT(I), 18230 + I).

all() ->
    [measure, seed].

init_per_suite(Config) ->
    Config.

end_per_suite(Config) ->
    Config.

measure(Config) ->
    Names = [
        {bondy_meas1, [{[partisan, peer_port], ?PORT(1)}]},
        {bondy_meas2, [{[partisan, peer_port], ?PORT(2)}]},
        {bondy_meas3, [{[partisan, peer_port], ?PORT(3)}]}
    ],
    Nodes = bondy_ct:start_cluster(Names, Config),
    [S1, S2, S3] = Nodes,
    {_, Healthy, _} = S1,
    {_, Other, _} = S2,
    {_, Victim, _} = S3,
    try
        _ = [push(N) || N <- [Healthy, Other, Victim]],
        ok = erpc:call(Healthy, ?H, do_create_simple_realm, [?URI]),
        ok = ?H:wait_realm(Victim, ?URI),
        ok = erpc:call(Healthy, ?MODULE, do_add_many, [<<"peer">>, ?PEER_CELLS]),
        ok = erpc:call(Victim, ?MODULE, do_add_many, [<<"own">>, ?OWN_CELLS]),
        ok = ?H:wait_until(
            fun() -> stubs(Victim) >= ?PEER_CELLS end, ?CONVERGE_MS
        ),
        ok = ?H:wait_until(
            fun() -> stubs(Healthy) >= ?OWN_CELLS end, ?CONVERGE_MS
        ),
        S3b = run(64, S3, [S1, S2], Config),
        S3c = run(16, S3b, [S1, S2], Config),
        bondy_ct:stop_node(S3c)
    after
        try
            bondy_ct:stop_cluster(Nodes)
        catch
            _:_ -> ok
        end
    end.

%% Runs the fleet seeding probe on one node of a 2-node cluster: time per
%% user, and whether the stored credential verifies.
seed(Config) ->
    Names = [
        {bondy_seed1, [{[partisan, peer_port], ?PORT(4)}]},
        {bondy_seed2, [{[partisan, peer_port], ?PORT(5)}]}
    ],
    Nodes = bondy_ct:start_cluster(Names, Config),
    [{_, N1, _}, {_, N2, _}] = Nodes,
    try
        _ = [push(N) || N <- [N1, N2]],
        ok = erpc:call(N1, ?H, do_create_simple_realm, [?URI]),
        ok = ?H:wait_realm(N2, ?URI),
        {ok, Src0} = file:read_file(
            filename:join(
                os:getenv("RIB_REPO"),
                "harness/fleet-scale/probes/seed_users.erl"
            )
        ),
        Src = lists:foldl(
            fun({K, V}, A) -> binary:replace(A, K, V, [global]) end,
            Src0,
            [
                {<<"@@REALM@@">>, ?URI},
                {<<"@@FROM@@">>, <<"1">>},
                {<<"@@TO@@">>, <<"20000">>},
                {<<"@@WORKERS@@">>, <<"32">>},
                {<<"@@PASS@@">>, <<"fleet-load-pass">>}
            ]
        ),
        _ = erpc:call(N1, file, delete, ["/tmp/seed_users.log"]),
        _ = erpc:call(N1, ?MODULE, do_eval, [Src]),
        ok = ?H:wait_until(
            fun() ->
                case file:read_file("/tmp/seed_users.log") of
                    {ok, B} ->
                        binary:match(B, [<<"done">>, <<"crashed">>]) =/=
                            nomatch;
                    {error, enoent} ->
                        false
                end
            end,
            ?CONVERGE_MS
        ),
        {ok, Out} = file:read_file("/tmp/seed_users.log"),
        T0 = erlang:monotonic_time(millisecond),
        ok = ?H:wait_until(
            fun() ->
                erpc:call(N2, ?MODULE, do_has_user, [20000]) =:= {ok, found}
            end,
            ?CONVERGE_MS
        ),
        ct:pal("SEED ~s replicated_last_user_after_ms=~p", [
            Out, erlang:monotonic_time(millisecond) - T0
        ]),
        ok = file:write_file(
            os:getenv("RIB_MEASURE_OUT", "/dev/null"),
            [
                Out,
                io_lib:format("{replicated_ms,~p}.~n", [
                    erlang:monotonic_time(millisecond) - T0
                ])
            ],
            [append]
        )
    after
        try
            bondy_ct:stop_cluster(Nodes)
        catch
            _:_ -> ok
        end
    end.

do_eval(Src) ->
    {ok, Toks, _} = erl_scan:string(binary_to_list(Src)),
    {ok, Exprs} = erl_parse:parse_exprs(Toks),
    {value, V, _} = erl_eval:exprs(Exprs, erl_eval:new_bindings()),
    V.

do_has_user(I) ->
    case
        bondy_rbac_user:lookup(?URI, <<"user", (integer_to_binary(I))/binary>>)
    of
        {ok, _} -> {ok, found};
        {error, _} = E -> E
    end.

run(Batch, Victim0, [S1, S2] = Peers, Config) ->
    {_, Healthy, _} = S1,
    _ = [
        ok = erpc:call(N, application, set_env, [
            bondy_oplog, catalogue_snapshot_batch_size, Batch
        ])
     || {_, N, _} <- Peers
    ],
    S = bondy_ct:restart_node(
        Victim0,
        3,
        [
            {[partisan, peer_port], ?PORT(3)},
            {[bondy_oplog, max_inflight_bootstraps], 0}
        ],
        Config,
        graceful
    ),
    {_, Victim, _} = S,
    ok = push(Victim),
    ok = bondy_ct:rejoin(S, [S1, S2, S], 60000),
    %% Let the attach-time rebuild and the frontier-gap strikes pass.
    timer:sleep(15000),
    Before = stubs(Victim),
    ok = erpc:call(Victim, ?MODULE, do_trace_on, []),
    T0 = erlang:monotonic_time(millisecond),
    ok = erpc:call(
        Victim, bondy_oplog_config, set_max_inflight_bootstraps, [4]
    ),
    ok = ?H:wait_until(
        fun() -> ?H:registry_covers(Victim, Healthy) end, ?CONVERGE_MS
    ),
    TCover = erlang:monotonic_time(millisecond) - T0,
    ok = ?H:wait_until(
        fun() -> stubs(Victim) >= ?PEER_CELLS end, ?CONVERGE_MS
    ),
    ok = ?H:wait_until(
        fun() -> erpc:call(Victim, ?MODULE, do_reactor_idle, []) end,
        ?CONVERGE_MS
    ),
    TIdle = erlang:monotonic_time(millisecond) - T0,
    timer:sleep(3000),
    Result = erpc:call(Victim, ?MODULE, do_trace_read, []),
    Report = #{
        batch => Batch,
        stubs_before => Before,
        stubs_after => stubs(Victim),
        ms_to_cover => TCover,
        ms_to_reactor_idle => TIdle,
        probes => Result
    },
    ct:pal("RIB_MEASURE ~0p", [Report]),
    ok = file:write_file(
        os:getenv("RIB_MEASURE_OUT", "/dev/null"),
        io_lib:format("~0p.~n", [Report]),
        [append]
    ),
    S.

push(Node) ->
    ok = ?H:push_module(Node, ?H),
    ok = ?H:push_module(Node, ?MODULE).

stubs(Node) ->
    erpc:call(Node, ets, info, [bondy_registry_rib_stubs, size]).

%% =============================================================================
%% PEER-SIDE
%% =============================================================================

do_add_many(Tag, N) ->
    lists:foreach(
        fun(I) ->
            Proc =
                <<"com.example.measure.", Tag/binary, ".",
                    (integer_to_binary(I))/binary>>,
            ok = ?H:do_add_registration(?URI, Proc)
        end,
        lists:seq(1, N)
    ).

counted() ->
    [
        {bondy_registry_rib, rebuild, 1},
        {bondy_registry_rib, restate, 4},
        {bondy_registry_rib, on_remote_set, 3},
        {bondy_registry_rib, on_remote_merge, 2},
        {bondy_oplog_core_dispatcher, publish_bootstrap, 2},
        {bondy_oplog_core_dispatcher, publish_merge, 5},
        {bondy_oplog_core_dispatcher, publish, 4},
        {bondy_oplog_applier, commit_stage, 4}
    ].

timed() ->
    [
        {bondy_registry_rib, rebuild, 1},
        {bondy_registry_rib, restate, 4},
        {bondy_registry_rib, write_cell, 7},
        {bondy_db, fold_all, 4}
    ].

%% Tracing ends when the tracer exits, so a process that stays alive sets it.
do_trace_on() ->
    Reactor = whereis(bondy_aae_reactor),
    Parent = self(),
    Holder = spawn(fun() ->
        _ = [erlang:trace_pattern(M, true, [call_count]) || M <- counted()],
        _ = [erlang:trace_pattern(M, true, [call_time]) || M <- timed()],
        1 = erlang:trace(Reactor, true, [call, silent]),
        Parent ! {self(), ready},
        receive
            stop -> ok
        end
    end),
    receive
        {Holder, ready} -> ok
    end.

do_trace_read() ->
    Reactor = whereis(bondy_aae_reactor),
    #{
        counts => [
            {M, element(2, erlang:trace_info(M, call_count))}
         || M <- counted()
        ],
        %% {Calls, Microseconds} in the reactor process.
        reactor_time => [
            {M, [
                {C, S * 1000000 + Us}
             || {P, C, S, Us} <- element(2, erlang:trace_info(M, call_time)),
                P =:= Reactor
            ]}
         || M <- timed()
        ]
    }.

do_reactor_idle() ->
    {message_queue_len, Q} = erlang:process_info(
        whereis(bondy_aae_reactor), message_queue_len
    ),
    {current_function, CF} = erlang:process_info(
        whereis(bondy_aae_reactor), current_function
    ),
    Q =:= 0 andalso CF =:= {gen_server, loop, 5}.
