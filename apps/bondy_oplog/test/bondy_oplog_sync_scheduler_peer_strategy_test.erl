%% =============================================================================
%% SPDX-FileCopyrightText: 2023 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================
%% Tests the `bootstrap_peer_strategy` plumbing in
%% `bondy_oplog_sync_scheduler`. Each test asserts the chosen peer
%% reported via telemetry meta against an expected pattern for the
%% configured strategy:
%%
%%   - `first`        : always head of peer list.
%%   - `random`       : drawn uniformly; verified by sampling many
%%                      dispatches and asserting the empirical
%%                      distribution covers >1 of the offered peers.
%%   - `round_robin`  : per-instance index advances on every
%%                      dispatch; consecutive dispatches yield
%%                      consecutive peers, wrapping at length(Peers).
%%
%% The tests do NOT exercise the actual bootstrap session — they
%% install a no-op dispatch wrapper that records the chosen peer
%% through the existing scheduler-emitted telemetry event. That keeps
%% these tests independent of the bootstrap protocol itself.
%%
%% Every session here fails, and under `first` a failed session makes the
%% next dispatch ask the peer after the one it asked
%% (`pick_bootstrap_peer/3`). Before each dispatch the helpers wait for the
%% previous session to end and clear that record, so these tests see the
%% strategy alone. The choice after refusals is covered by
%% `bondy_oplog_sync_scheduler_SUITE`, and in a cluster by
%% `bondy_oplog_compaction_cluster_SUITE:rebootstrap_moves_past_a_refusing_peer`
%% and `owed_install_moves_past_a_refusing_peer`.
%% =============================================================================
-module(bondy_oplog_sync_scheduler_peer_strategy_test).

-include_lib("eunit/include/eunit.hrl").

setup() ->
    {ok, _} = application:ensure_all_started(bondy_db),
    %% Clean slate: a test that fails or times out never reaches its own
    %% `stop_instance`, and a leaked instance receives dispatches meant for
    %% the next test's assertions. Same discipline as the other scheduler
    %% test modules.
    _ = [bondy_oplog:stop_instance(I) || I <- bondy_oplog:list_instances()],
    ok = bondy_oplog_sync_scheduler:set_interval_ms(0),
    ok = bondy_oplog_sync_scheduler:set_dispatch(
        fun bondy_oplog_sync_scheduler:default_dispatch/2
    ),
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => []}
    ),
    %% Disable backoff: these tests assert routing decisions on
    %% rapid-fire triggers. Backoff is exercised by its own
    %% dedicated suite.
    ok = bondy_oplog_config:set_bootstrap_retry_base_ms(0),
    ok = bondy_oplog_config:set_bootstrap_retry_max_ms(0),
    ok = bondy_oplog_config:set_bootstrap_retry_jitter(false),
    ok.

cleanup(_) ->
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(first),
    ok = bondy_oplog_sync_scheduler:set_interval_ms(500),
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => []}
    ),
    ok = bondy_oplog_config:set_bootstrap_retry_base_ms(500),
    ok = bondy_oplog_config:set_bootstrap_retry_max_ms(30000),
    ok = bondy_oplog_config:set_bootstrap_retry_jitter(true),
    [bondy_oplog:stop_instance(I) || I <- bondy_oplog:list_instances()],
    ok.

%% `foreach`, not `setup`: setup/cleanup bracket EVERY test, so a timed-out
%% test cannot leak its instance into the next one.
%%
%% The outer eunit timeout must DOMINATE the inner per-dispatch guard in
%% `capture_chosen_peers/2` (30s), or the guard is unreachable: eunit's kill
%% fires first, cancels the remaining fixture tests, and skips the test's own
%% cleanup. Under whole-suite load `random_strategy_distributes`'s 60 dispatch
%% round-trips can take longer than 10s.
%% Letting the inner guard fire instead yields a legible `no_dispatch` error
%% pointing at the stalled dispatch rather than a bare fixture cancellation.
peer_strategy_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        {timeout, 120, fun first_strategy_picks_head/0},
        {timeout, 120, fun random_strategy_distributes/0},
        {timeout, 120, fun round_robin_strategy_advances/0},
        {timeout, 120, fun unknown_strategy_falls_back_to_first/0},
        {timeout, 120, fun set_strategy_takes_effect_next_tick/0},
        {timeout, 120, fun info_reports_strategy/0}
    ]}.

first_strategy_picks_head() ->
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(first),
    Inst = pre_bootstrap_instance(),
    Peers = [p1, p2, p3],
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => Peers}
    ),
    Chosen = capture_chosen_peers(Inst, 5),
    ?assertEqual([p1, p1, p1, p1, p1], Chosen),
    bondy_oplog:stop_instance(Inst).

random_strategy_distributes() ->
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(random),
    Inst = pre_bootstrap_instance(),
    Peers = [p1, p2, p3, p4],
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => Peers}
    ),
    %% Sample 60 dispatches. With uniform draw the probability that
    %% only one peer appears is (1/4)^59 ≈ 3.4e-36 — effectively zero.
    Chosen = capture_chosen_peers(Inst, 60),
    Unique = lists:usort(Chosen),
    ?assert(length(Unique) > 1),
    ?assertEqual([], Unique -- Peers),
    bondy_oplog:stop_instance(Inst).

round_robin_strategy_advances() ->
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(
        round_robin
    ),
    Inst = pre_bootstrap_instance(),
    Peers = [p1, p2, p3],
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => Peers}
    ),
    %% The RR counter is keyed by instance id and this id is fresh, so
    %% the counter starts at 0 whatever other tests advanced.
    Chosen = capture_chosen_peers(Inst, 7),
    ?assertEqual([p1, p2, p3, p1, p2, p3, p1], Chosen),
    bondy_oplog:stop_instance(Inst).

unknown_strategy_falls_back_to_first() ->
    %% Write an unknown atom directly through app env (the setter
    %% guards against it).
    application:set_env(bondy_oplog, bootstrap_peer_strategy, gibberish),
    Inst = pre_bootstrap_instance(),
    Peers = [p1, p2, p3],
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => Peers}
    ),
    Chosen = capture_chosen_peers(Inst, 4),
    ?assertEqual([p1, p1, p1, p1], Chosen),
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(first),
    bondy_oplog:stop_instance(Inst).

set_strategy_takes_effect_next_tick() ->
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(first),
    Inst = pre_bootstrap_instance(),
    Peers = [p1, p2, p3],
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => Peers}
    ),
    [p1] = capture_chosen_peers(Inst, 1),
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(
        round_robin
    ),
    %% Round-robin starts fresh for this instance id (no prior
    %% counter entry). First call after the switch must be p1.
    [p1, p2, p3] = capture_chosen_peers(Inst, 3),
    bondy_oplog:stop_instance(Inst).

info_reports_strategy() ->
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(random),
    Info = bondy_oplog_sync_scheduler:info(),
    ?assertEqual(random, maps:get(bootstrap_peer_strategy, Info)),
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(first),
    Info2 = bondy_oplog_sync_scheduler:info(),
    ?assertEqual(first, maps:get(bootstrap_peer_strategy, Info2)).

%% =============================================================================
%% Helpers
%% =============================================================================

pre_bootstrap_instance() ->
    Id = mk_id(),
    %% The OS pid segment makes the path unique PER BEAM RUN:
    %% `erlang:unique_integer/1` restarts across runs, so without it a fresh
    %% run re-draws ids used by earlier runs and inherits their directories —
    %% including WALs torn by a killed test, which the instance (correctly)
    %% refuses to open (`{head_segment, _, truncated_header}`). Same trick as
    %% the library's default storage path. The explicit delete covers a
    %% same-pid collision after an OS pid wrap.
    Dir = filename:join([
        "/tmp",
        "bondy_mst_peer_strategy_test",
        os:getpid(),
        binary_to_list(Id)
    ]),
    _ = file:del_dir_r(Dir),
    ok = filelib:ensure_path(Dir),
    {ok, _} = bondy_oplog_test_projection:start_instance(Id, #{
        storage_path => list_to_binary(Dir)
    }),
    ?assertEqual(pre_bootstrap, bondy_oplog_instance:lifecycle_state(Id)),
    Id.

%% Triggers `N` ticks and returns the peers chosen for `InstanceId`,
%% in dispatch order. We attach to the telemetry event the scheduler
%% emits on every `dispatch_bootstrap` decision and read the `peer`
%% metadata. The bootstrap session itself fails (`some-peer` is not
%% registered) — fine, this test exercises the routing layer only.
capture_chosen_peers(InstanceId, N) ->
    Self = self(),
    Ref = make_ref(),
    HandlerId = {?MODULE, Ref},
    telemetry:attach(
        HandlerId,
        [bondy_oplog, sync_scheduler, dispatch_bootstrap],
        fun(_, _, Meta, _) ->
            case maps:get(instance_id, Meta) of
                InstanceId ->
                    Self ! {Ref, maps:get(peer, Meta)};
                _ ->
                    ok
            end
        end,
        []
    ),
    try
        [
            begin
                ok = settle_and_forget_refuser(InstanceId),
                await_dispatch(Ref, 30_000)
            end
         || _ <- lists:seq(1, N)
        ]
    after
        telemetry:detach(HandlerId)
    end.

%% Triggers until one dispatch for the instance is observed, then returns the
%% chosen peer.
%%
%% Trigger-to-dispatch is deliberately NOT 1:1 in the scheduler: a trigger
%% that lands while the instance's previous (failed) bootstrap session is
%% still in flight — its exit `DOWN` not yet processed — dispatches nothing
%% for that instance. Waiting a long time for a swallowed trigger can never
%% succeed, so this re-triggers on a short cadence instead. Sound for every
%% strategy under test because the assertions are per OBSERVED dispatch: the
%% round-robin cursor advances only when a dispatch happens, `first` is
%% constant, and the distribution test just needs `N` uniform samples.
await_dispatch(_Ref, Remaining) when Remaining =< 0 ->
    error(no_dispatch);
await_dispatch(Ref, Remaining) ->
    bondy_oplog_sync_scheduler:trigger(),
    receive
        {Ref, P} -> P
    after 500 -> await_dispatch(Ref, Remaining - 500)
    end.

%% Waits until `InstanceId` has no session in flight and the scheduler has
%% handled its `'DOWN'` (the `info/0` call is ordered after it), then clears
%% its last refuser.
settle_and_forget_refuser(InstanceId) ->
    settle_and_forget_refuser(InstanceId, 30_000).

settle_and_forget_refuser(_InstanceId, Remaining) when Remaining =< 0 ->
    error(session_never_ended);
settle_and_forget_refuser(InstanceId, Remaining) ->
    _ = bondy_oplog_sync_scheduler:info(),
    case bondy_oplog_sync_scheduler:inflight_for(InstanceId) of
        [] ->
            _ = bondy_oplog_sync_scheduler:info(),
            true = ets:delete(bondy_oplog_sync_scheduler_refusers, InstanceId),
            ok;
        [_ | _] ->
            timer:sleep(20),
            settle_and_forget_refuser(InstanceId, Remaining - 20)
    end.

mk_id() ->
    iolist_to_binary([
        "ps_",
        integer_to_binary(erlang:unique_integer([positive]))
    ]).
