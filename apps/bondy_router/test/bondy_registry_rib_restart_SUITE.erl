%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_registry_rib_restart_SUITE).

-compile([nowarn_export_all, export_all]).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include("bondy_db_tables.hrl").

%% =============================================================================
%% WHAT THIS LOCKS
%% =============================================================================
%%
%% `bondy_registry_rib:check/1' compares the node set derivable from ground
%% truth (this node's members table plus its stub store) against the one
%% derivable from the RIB summary cells in its local projection. `[]' is the
%% precondition for routing on summaries.
%%
%% THE INVARIANT: a node that rejoins with an EMPTY local projection, inside
%% an otherwise QUIET cluster, converges back to `check/1 == []'.
%%
%% TRAP — `check/1 == []' IS VACUOUSLY TRUE ON AN EMPTY PROJECTION. With no
%% cells and no stubs nothing can disagree, so a wait on it returns at once
%% and the case passes having asserted nothing. Every assertion here
%% therefore waits for cells to be INSTALLED first (`wait_rib_cells/2').
%%
%% TRAP — DO NOT FORCE A SYNC in the post-restart wait. Triggering the sync
%% scheduler would MANUFACTURE the merge events whose absence is the
%% hypothesis, turning a real defect into a green test. The settle loop polls
%% only and lets the cluster run its ordinary AAE cadence.
%%
%% Both RIB tables are `durability => ephemeral', so a restart empties the
%% projection completely and the cells are re-acquired from the peer. Both
%% repair paths — the stub store and `restate/4' — are driven by AAE merge
%% events alone, and the catalogue-snapshot bootstrap a fresh replica takes
%% emits none. That is the defect this suite exists to falsify. It is not
%% RIB-specific: the same install path serves every `publish => true' table,
%% but the RIB is where it bites, because its reaction BUILDS the only copy
%% of the stub view rather than invalidating a cache. See
%% `publish_hook_fires_for_bootstrap_installed_cells/1'.
%%
%% ON FAILURE the divergence terms are reported verbatim as
%% `{{Type, Policy, Uri}, #{full_entries := E, rib := A}}'; `A' names the
%% mechanism — the PEER's nodestring means the stub store was never rebuilt,
%% THIS node's means `restate/4' never ran on its own resurrected cells.

-define(REALM, <<"com.bondy.rib_restart">>).
-define(PROC_1, <<"com.bondy.rib_restart.proc.one">>).
-define(PROC_2, <<"com.bondy.rib_restart.proc.two">>).
-define(TOPIC_1, <<"com.bondy.rib_restart.topic.one">>).
-define(TOPIC_2, <<"com.bondy.rib_restart.topic.two">>).

%% Peer ports and node NAMES must be unique across the whole CT run: ports
%% collide, and two suites sharing a peer name share its data directory.
-define(N1_PEER_PORT, 18196).
-define(N2_PEER_PORT, 18197).
-define(N1_NAME, bondy_ribrestart1).
-define(N2_NAME, bondy_ribrestart2).
%% `restart_node/4' needs the node's ORIGINAL index from `start_cluster/2'
%% (it selects the port block) and its ORIGINAL ExtraEnv.
-define(N2_IDX, 2).

%% Second case: its own names/ports so it cannot share a data directory with
%% the first.
-define(B1_NAME, bondy_ribboot1).
-define(B2_NAME, bondy_ribboot2).
-define(B1_PEER_PORT, 18198).
-define(B2_PEER_PORT, 18199).
-define(B2_IDX, 2).
-define(BOOT_REALM, <<"com.bondy.rib_restart.boot">>).
-define(PLAIN_REALM, <<"com.bondy.rib_restart.plain">>).
-define(P1_NAME, bondy_ribplain1).
-define(P2_NAME, bondy_ribplain2).
-define(P1_PEER_PORT, 18200).
-define(P2_PEER_PORT, 18201).
-define(P2_IDX, 2).
-define(O1_NAME, bondy_ribonce1).
-define(O2_NAME, bondy_ribonce2).
-define(O1_PEER_PORT, 18206).
-define(O2_PEER_PORT, 18207).
-define(O2_IDX, 2).
-define(ONCE_REALM, <<"com.bondy.rib_restart.once">>).
%% Registrations the survivor holds: about 10 per registry shard, so with a
%% snapshot batch of 2 every shard's install spans several batches.
-define(ONCE_PROCS, 160).
-define(Y1_NAME, bondy_ribyield1).
-define(Y2_NAME, bondy_ribyield2).
-define(Y1_PEER_PORT, 18208).
-define(Y2_PEER_PORT, 18209).
-define(Y2_IDX, 2).
-define(YIELD_REALM, <<"com.bondy.rib_restart.yield">>).
-define(YIELD_PROCS, 20).
%% The serve-limit cases: `L' with a limit of 1 on the first node, `D' with
%% the default.
-define(L1_NAME, bondy_riblimit1).
-define(L2_NAME, bondy_riblimit2).
-define(L1_PEER_PORT, 18213).
-define(L2_PEER_PORT, 18214).
-define(D1_NAME, bondy_ribserve1).
-define(D2_NAME, bondy_ribserve2).
-define(D1_PEER_PORT, 18215).
-define(D2_PEER_PORT, 18216).
-define(SERVE_PROBE, bondy_rib_restart_serve_probe).
-define(F1_NAME, bondy_ribfail1).
-define(F2_NAME, bondy_ribfail2).
-define(F1_PEER_PORT, 18217).
-define(F2_PEER_PORT, 18218).
-define(R1_NAME, bondy_ribrefuse1).
-define(R2_NAME, bondy_ribrefuse2).
-define(R1_PEER_PORT, 18219).
-define(R2_PEER_PORT, 18220).
-define(STOP_NAME, bondy_ribstop1).
-define(G1_NAME, bondy_ribprop1).
-define(G2_NAME, bondy_ribprop2).
-define(G1_PEER_PORT, 18221).
-define(G2_PEER_PORT, 18222).
-define(PROP_REALM, <<"com.bondy.rib_restart.prop">>).
-define(PROP_PROCS, 20).
%% Longer than the time a throttled shard takes to back off to its longest
%% interval (0.5 s doubling to `live_sync_max_ms', 5 s).
-define(PROP_QUIET_MS, 15000).
-define(PROP_BOUND_MS, 2000).
-define(REBOOTSTRAP_TAB, bondy_oplog_sync_scheduler_rebootstrap).
-define(BOOT_GROUP, <<"rib_restart_boot_group">>).
-define(PROBE, bondy_rib_restart_probe).

-define(CONVERGE_MS, 120000).
%% Post-restart settle budget. Must comfortably exceed several AAE rounds so
%% a green result means "the cluster really did repair itself", not "we did
%% not wait long enough".
-define(SETTLE_MS, 90000).

all() ->
    [
        rib_consistent_after_node_rebuild,
        rib_consistent_after_plain_restart,
        publish_hook_fires_for_bootstrap_installed_cells,
        bootstrap_announces_once_per_install,
        registry_bootstraps_while_node_yields,
        registration_is_routable_on_the_peer_within_bound,
        bootstrap_serve_limit_is_never_exceeded,
        default_serve_limit_refuses_no_restart,
        failed_bootstrap_releases_the_serving_slot,
        refused_rebootstrap_stays_scheduled,
        stopped_instance_drops_its_snapshot_sessions
    ].

init_per_suite(Config) ->
    Config.

end_per_suite(Config) ->
    Config.

%% =============================================================================
%% TEST CASE
%% =============================================================================

rib_consistent_after_node_rebuild(Config) ->
    N2Env = [{[partisan, peer_port], ?N2_PEER_PORT}],
    Names = [
        {?N1_NAME, [{[partisan, peer_port], ?N1_PEER_PORT}]},
        {?N2_NAME, N2Env}
    ],
    Nodes = bondy_ct:start_cluster(Names, Config),
    [S1, S2] = Nodes,
    {_, N1, _} = S1,
    {_, N2, _} = S2,

    try
        _ = [push_module(N, ?MODULE) || N <- [N1, N2]],

        ok = erpc:call(N1, ?MODULE, do_create_realm, [?REALM]),
        ok = wait_realm(N2, ?REALM),

        Node1Str = erpc:call(N1, bondy_config, nodestring, []),
        Node2Str = erpc:call(N2, bondy_config, nodestring, []),

        %% Entries on BOTH nodes: each must then carry a stub for the other,
        %% so the restart exercises the peer-cell path AND the own-cell path.
        ok = erpc:call(N1, ?MODULE, do_register, [?REALM, ?PROC_1]),
        ok = erpc:call(N1, ?MODULE, do_subscribe, [?REALM, ?TOPIC_1]),
        ok = erpc:call(N2, ?MODULE, do_register, [?REALM, ?PROC_2]),
        ok = erpc:call(N2, ?MODULE, do_subscribe, [?REALM, ?TOPIC_2]),

        %% Each node must actually SEE the other before the restart means
        %% anything: a node that never learned the peer's cells cannot be
        %% said to have lost them afterwards.
        ok = wait_stub_node(N1, ?REALM, ?TOPIC_2, Node2Str),
        ok = wait_stub_node(N2, ?REALM, ?TOPIC_1, Node1Str),

        %% Precondition: the gate is clean on both nodes. Forcing sync here
        %% is fine — this is setup, not the measurement.
        ok = wait_rib_clean(N1, ?REALM, ?CONVERGE_MS, true),
        ok = wait_rib_clean(N2, ?REALM, ?CONVERGE_MS, true),
        ct:pal("precondition: check/1 == [] on both nodes"),

        %% N2 goes down and returns with an EMPTY projection. The
        %% cluster is quiet: nothing writes a registry entry while it is
        %% away, so no peer cell CHANGES and no merge event is owed to it.
        ok = bondy_ct:stop_node(S2),
        ok = wipe_data_dir(?N2_NAME, Config),
        S2b = bondy_ct:restart_node(S2, ?N2_IDX, N2Env, Config),

        try
            {_, N2b, _} = S2b,
            ok = push_module(N2b, ?MODULE),
            ok = bondy_ct:rejoin(S2b, [S1, S2b], 60000),
            ct:pal("N2 rebuilt and rejoined; settling up to ~pms", [
                ?SETTLE_MS
            ]),

            %% NON-VACUITY GATE (header TRAP on vacuous truth): the
            %% bootstrap must have installed cells before `check/1' means
            %% anything. Without this the assertion below passes on an empty
            %% projection.
            ok = wait_rib_cells(N2b, ?REALM),

            %% THE ASSERTION. Poll only — see the header TRAP on forcing a
            %% sync.
            ok = wait_rib_clean(N2b, ?REALM, ?SETTLE_MS, false),

            ok = wait_rib_clean(N1, ?REALM, ?CONVERGE_MS, false)
        after
            try
                bondy_ct:stop_node(S2b)
            catch
                _:_ -> ok
            end
        end
    after
        try
            bondy_ct:stop_cluster(Nodes)
        catch
            _:_ -> ok
        end
    end.

%% A PLAIN restart, data directory intact. The RIB tables are
%% `durability => ephemeral`, so a plain restart empties their projection
%% just as thoroughly as a wipe does — the durable `main` directory surviving
%% is irrelevant to them. Asserted separately from
%% `rib_consistent_after_node_rebuild/1` because the two differ in what ELSE
%% is empty: here `main` survives, so the node is `pre_bootstrap` only for
%% the registry.
rib_consistent_after_plain_restart(Config) ->
    N2Env = [{[partisan, peer_port], ?P2_PEER_PORT}],
    Names = [
        {?P1_NAME, [{[partisan, peer_port], ?P1_PEER_PORT}]},
        {?P2_NAME, N2Env}
    ],
    Nodes = bondy_ct:start_cluster(Names, Config),
    [S1, S2] = Nodes,
    {_, N1, _} = S1,
    {_, N2, _} = S2,

    try
        _ = [push_module(N, ?MODULE) || N <- [N1, N2]],
        ok = erpc:call(N1, ?MODULE, do_create_realm, [?PLAIN_REALM]),
        ok = wait_realm(N2, ?PLAIN_REALM),

        ok = erpc:call(N1, ?MODULE, do_register, [?PLAIN_REALM, ?PROC_1]),
        ok = erpc:call(N1, ?MODULE, do_subscribe, [?PLAIN_REALM, ?TOPIC_1]),
        ok = erpc:call(N2, ?MODULE, do_register, [?PLAIN_REALM, ?PROC_2]),
        ok = erpc:call(N2, ?MODULE, do_subscribe, [?PLAIN_REALM, ?TOPIC_2]),

        Node1Str = erpc:call(N1, bondy_config, nodestring, []),
        ok = wait_stub_node(N2, ?PLAIN_REALM, ?TOPIC_1, Node1Str),
        ok = wait_rib_clean(N1, ?PLAIN_REALM, ?CONVERGE_MS, true),
        ok = wait_rib_clean(N2, ?PLAIN_REALM, ?CONVERGE_MS, true),

        %% Plain restart: data directory INTACT, unlike the rebuild case. A
        %% crash-stop: the stale-echo the self-heal must correct is the one
        %% an UNGRACEFUL restart leaves behind (`bondy_registry_rib`
        %% moduledoc).
        ok = bondy_ct:stop_node(S2, halt),
        S2b = bondy_ct:restart_node(S2, ?P2_IDX, N2Env, Config),

        try
            {_, N2b, _} = S2b,
            ok = push_module(N2b, ?MODULE),
            %% Diagnostic only (no assertion): says which path delivered the
            %% RIB cells to the restarted node, which is what distinguishes
            %% "the install never announced" from "the announcement fired but
            %% the rebuild skipped the cells".
            ok = erpc:call(N2b, ?MODULE, do_probe_start, [
                [?BONDY_DB_REGISTRATION_RIB_TAB, ?BONDY_DB_SUBSCRIPTION_RIB_TAB]
            ]),
            ok = bondy_ct:rejoin(S2b, [S1, S2b], 60000),
            ok = wait_rib_cells(N2b, ?PLAIN_REALM),
            ct:pal(
                "plain restart, notifications by table/path: ~p",
                [erpc:call(N2b, ?MODULE, do_probe_counts, [])]
            ),
            ok = wait_rib_clean(N2b, ?PLAIN_REALM, ?SETTLE_MS, false),
            ok = wait_rib_clean(N1, ?PLAIN_REALM, ?CONVERGE_MS, false)
        after
            try
                bondy_ct:stop_node(S2b)
            catch
                _:_ -> ok
            end
        end
    after
        try
            bondy_ct:stop_cluster(Nodes)
        catch
            _:_ -> ok
        end
    end.

%% The UNIVERSAL form of the same defect, covering the DURABLE class too: a
%% durable `publish => true' table (`security_groups', `db => main') alongside
%% an ephemeral one (`bondy_rib_registrations'), so a RIB-only patch cannot
%% turn it green. The node is WIPED, so BOTH classes bootstrap as a fresh
%% `pre_bootstrap' replica. The probe subscribes BETWEEN start and rejoin,
%% because the snapshot bootstrap runs at SYNC time. Each half passes on
%% BASELINE OR NOTIFICATION (`probe_loop/2'); the deterministic install-path
%% guard lives in `bondy_oplog_applier_bootstrap_test'.
publish_hook_fires_for_bootstrap_installed_cells(Config) ->
    N2Env = [{[partisan, peer_port], ?B2_PEER_PORT}],
    Names = [
        {?B1_NAME, [{[partisan, peer_port], ?B1_PEER_PORT}]},
        {?B2_NAME, N2Env}
    ],
    Nodes = bondy_ct:start_cluster(Names, Config),
    [S1, S2] = Nodes,
    {_, N1, _} = S1,
    {_, N2, _} = S2,

    try
        _ = [push_module(N, ?MODULE) || N <- [N1, N2]],

        %% DURABLE publish => true state and EPHEMERAL publish => true
        %% state. The durable carrier is `security_groups`, NOT `bondy_realm`:
        %% a wiped node's `bondy_realm` never goes through the
        %% catalogue-install path at all. `security_groups` does — but only
        %% installs, and therefore only notifies, when it actually HOLDS
        %% something, which is why a group is created here rather than a
        %% realm alone.
        ok = erpc:call(N1, ?MODULE, do_create_realm, [?BOOT_REALM]),
        ok = wait_realm(N2, ?BOOT_REALM),
        ok = erpc:call(N1, ?MODULE, do_create_group, [
            ?BOOT_REALM,
            ?BOOT_GROUP
        ]),
        ok = wait_group(N2, ?BOOT_REALM, ?BOOT_GROUP),
        ok = erpc:call(N1, ?MODULE, do_register, [?BOOT_REALM, ?PROC_1]),
        ok = erpc:call(N1, ?MODULE, do_subscribe, [?BOOT_REALM, ?TOPIC_1]),
        Node1Str = erpc:call(N1, bondy_config, nodestring, []),
        ok = wait_stub_node(N2, ?BOOT_REALM, ?TOPIC_1, Node1Str),

        ok = bondy_ct:stop_node(S2),
        ok = wipe_data_dir(?B2_NAME, Config),

        S2b = bondy_ct:restart_node(S2, ?B2_IDX, N2Env, Config),

        try
            {_, N2b, _} = S2b,
            ok = push_module(N2b, ?MODULE),
            ok = erpc:call(N2b, ?MODULE, do_probe_start, [
                [?BONDY_DB_GROUP_TAB, ?BONDY_DB_REGISTRATION_RIB_TAB]
            ]),
            %% ATTACH BASELINE, read AFTER the probe's subscriptions are
            %% placed (`do_probe_start` returns only then). The survivor
            %% auto-dials the restarted node the moment its listener binds —
            %% during boot, before this testcase can attach anything — so an
            %% individual shard MAY have synced already. Whatever is visible
            %% now is the reconcile half of the contract; everything that
            %% lands later must be announced.
            BaselineCells = erpc:call(N2b, ?MODULE, do_rib_cell_count, [
                ?BOOT_REALM
            ]),
            BaselineGroup = erpc:call(N2b, ?MODULE, do_group_exists, [
                ?BOOT_REALM, ?BOOT_GROUP
            ]),
            ok = bondy_ct:rejoin(S2b, [S1, S2b], 60000),

            %% Proof the bootstrap installed something, so a zero count below
            %% cannot be vacuous.
            ok = wait_realm(N2b, ?BOOT_REALM),
            ok = wait_group(N2b, ?BOOT_REALM, ?BOOT_GROUP),
            ok = wait_rib_cells(N2b, ?BOOT_REALM),

            %% The cells being VISIBLE does not mean the announcement has
            %% been DELIVERED: the dispatcher fans events out asynchronously,
            %% so a counts read taken the instant `wait_rib_cells/2` returns
            %% can beat an already-emitted event to the probe's mailbox.
            %% Settle until both tables are covered, or a deadline elapses
            %% and the assertion below reports what did (not) arrive.
            Counts = wait_probe_counts(
                N2b,
                [
                    {?BONDY_DB_GROUP_TAB, BaselineGroup},
                    {?BONDY_DB_REGISTRATION_RIB_TAB, BaselineCells > 0}
                ],
                ?SETTLE_MS
            ),
            ct:pal(
                "attach baseline: group=~p rib_cells=~p; notifications on "
                "the bootstrapped node, by table/path: ~p",
                [BaselineGroup, BaselineCells, Counts]
            ),
            Durable = notified(?BONDY_DB_GROUP_TAB, Counts),
            Ephemeral = notified(?BONDY_DB_REGISTRATION_RIB_TAB, Counts),
            %% Both halves assert the CONTRACT a `publish => true` subscriber
            %% has: state that arrived before you attached is yours to
            %% RECONCILE from the projection at attach; everything that lands
            %% after must be ANNOUNCED by either path. A dropped bootstrap
            %% publish still fails this case whenever the install lands
            %% post-attach (empty baseline, no event); the deterministic
            %% guard lives in `bondy_oplog_applier_bootstrap_test`.
            ?assertEqual(
                #{
                    durable_covered => true,
                    ephemeral_covered => true
                },
                #{
                    durable_covered => Durable > 0 orelse BaselineGroup,
                    ephemeral_covered =>
                        Ephemeral > 0 orelse BaselineCells > 0
                }
            )
        after
            try
                bondy_ct:stop_node(S2b)
            catch
                _:_ -> ok
            end
        end
    after
        try
            bondy_ct:stop_cluster(Nodes)
        catch
            _:_ -> ok
        end
    end.

%% A catalogue install announces each published table ONCE, when the whole
%% install has been written — not once per snapshot batch. A subscriber that
%% rebuilds from the projection (`bondy_aae_reactor`) does a full pass per
%% announcement, so one per batch makes a bootstrap of N cells cost N / batch
%% passes.
%%
%% Three cases, on real nodes:
%%
%% 1. A restarted node bootstraps a registry whose every shard needs several
%%    batches. The announcements of the registration table do not exceed the
%%    installs committed. Announcing per batch gives several per install.
%% 2. An install that writes and prunes nothing is silent.
%% 3. An install that fails after its first batch still announces: the cells
%%    of that batch were replaced. The failure is a truncated spool record.
%%
%% Not covered: an install that fails on a projection write.
bootstrap_announces_once_per_install(Config) ->
    N2Env = [{[partisan, peer_port], ?O2_PEER_PORT}],
    Names = [
        {?O1_NAME, [{[partisan, peer_port], ?O1_PEER_PORT}]},
        {?O2_NAME, N2Env}
    ],
    Nodes = bondy_ct:start_cluster(Names, Config),
    [S1, S2] = Nodes,
    {_, N1, _} = S1,
    {_, N2, _} = S2,
    try
        _ = [push_module(N, ?MODULE) || N <- [N1, N2]],
        ok = erpc:call(N1, ?MODULE, do_create_realm, [?ONCE_REALM]),
        ok = wait_realm(N2, ?ONCE_REALM),
        ok = erpc:call(N1, ?MODULE, do_register_many, [
            ?ONCE_REALM, ?ONCE_PROCS
        ]),
        ok = wait_stub_rows(N2, ?ONCE_PROCS),
        ok = erpc:call(N1, application, set_env, [
            bondy_oplog, catalogue_snapshot_batch_size, 2
        ]),

        %% No bootstrap budget, so the probes are in place before any install.
        S2b = bondy_ct:restart_node(
            S2,
            ?O2_IDX,
            [{[bondy_oplog, max_inflight_bootstraps], 0} | N2Env],
            Config
        ),
        try
            {_, N2b, _} = S2b,
            ok = push_module(N2b, ?MODULE),
            Tables = [
                ?BONDY_DB_REGISTRATION_RIB_TAB, ?BONDY_DB_SUBSCRIPTION_RIB_TAB
            ],
            ok = erpc:call(N2b, ?MODULE, do_probe_start, [Tables]),
            ok = erpc:call(N2b, ?MODULE, do_count_installs, []),
            ok = bondy_ct:rejoin(S2b, [S1, S2b], 60000),
            ok = erpc:call(
                N2b, bondy_oplog_config, set_max_inflight_bootstraps, [4]
            ),
            ok = wait_stub_rows(N2b, ?ONCE_PROCS),

            %% Case 1.
            Announced = settled_bootstraps(
                N2b, ?BONDY_DB_REGISTRATION_RIB_TAB
            ),
            Installs = erpc:call(N2b, ?MODULE, do_installs, []),
            ct:pal("announcements=~p installs=~p", [Announced, Installs]),
            ?assert(Announced >= 1),
            ?assert(Announced =< Installs),

            %% The scheduler may still bootstrap a shard it has flagged. Close
            %% its budget so that only the installs below announce.
            ok = erpc:call(
                N2b, bondy_oplog_config, set_max_inflight_bootstraps, [0]
            ),
            ok = wait_no_bootstrap(N2b),
            Reg0 = settled_bootstraps(N2b, ?BONDY_DB_REGISTRATION_RIB_TAB),
            Sub0 = settled_bootstraps(N2b, ?BONDY_DB_SUBSCRIPTION_RIB_TAB),

            {Id, Buckets, Cells, Frontier} = erpc:call(
                N1, ?MODULE, do_registry_snapshot, []
            ),
            Shipped = lists:usort([B || {B, _, _} <- Cells]),

            %% Case 2: the buckets the snapshot scanned and shipped no cell
            %% for are empty on both nodes.
            {ok, Token2} = erpc:call(
                N2b, bondy_oplog_instance, begin_install, [
                    Id, Buckets -- Shipped, Frontier
                ]
            ),
            ?assertMatch(
                {ok, #{installed := 0, pruned := 0}},
                erpc:call(N2b, bondy_oplog_instance, rederive_projection, [
                    Id, Token2
                ])
            ),
            ?assertEqual(
                {Reg0, Sub0},
                {
                    settled_bootstraps(N2b, ?BONDY_DB_REGISTRATION_RIB_TAB),
                    settled_bootstraps(N2b, ?BONDY_DB_SUBSCRIPTION_RIB_TAB)
                }
            ),

            %% Case 3. Every published table of the stage is announced.
            {ok, Token3} = erpc:call(
                N2b, bondy_oplog_instance, begin_install, [
                    Id, Buckets, Frontier
                ]
            ),
            ok = erpc:call(
                N2b, bondy_oplog_instance, install_catalogue_batch, [
                    Id, Token3, Cells
                ]
            ),
            ok = erpc:call(N2b, ?MODULE, do_truncate_spool, []),
            ?assertMatch(
                {error, {install_spool, {truncated, _}}},
                erpc:call(N2b, bondy_oplog_instance, rederive_projection, [
                    Id, Token3
                ])
            ),
            ?assertEqual(
                {Reg0 + 1, Sub0 + 1},
                {
                    settled_bootstraps(N2b, ?BONDY_DB_REGISTRATION_RIB_TAB),
                    settled_bootstraps(N2b, ?BONDY_DB_SUBSCRIPTION_RIB_TAB)
                }
            )
        after
            try
                bondy_ct:stop_node(S2b)
            catch
                _:_ -> ok
            end
        end
    after
        try
            bondy_ct:stop_cluster(Nodes)
        catch
            _:_ -> ok
        end
    end.

%% The second node runs with `db.oplog.aae.load_adaptive' on and a threshold
%% of 0.0, so its scheduler yields to load on every tick.
%%
%% After a restart (crash-stop, same settings) it holds the 20 procedures
%% registered on the first node: its registry shards start empty and bootstrap
%% in spite of the yield.
%%
%% Not covered: the re-bootstrap of a live instance, which goes through the
%% same `maybe_dispatch_bootstrap/2'. Live syncs are not asserted to be
%% deferred, because on a node they are not: `bondy_db:start_shard_instance'
%% gives every shard a fence target, and `backs_fence/1' exempts such an
%% instance from the yield.
registry_bootstraps_while_node_yields(Config) ->
    N2Env = [
        {[partisan, peer_port], ?Y2_PEER_PORT},
        {[bondy_oplog, aae_load_adaptive], true},
        {[bondy_oplog, aae_load_run_queue_threshold], 0.0}
    ],
    Names = [
        {?Y1_NAME, [{[partisan, peer_port], ?Y1_PEER_PORT}]},
        {?Y2_NAME, N2Env}
    ],
    Nodes = bondy_ct:start_cluster(Names, Config),
    [S1, S2] = Nodes,
    {_, N1, _} = S1,
    {_, N2, _} = S2,
    Yielding = fun(N) ->
        maps:get(
            load_yielding, erpc:call(N, bondy_oplog_sync_scheduler, info, [])
        )
    end,
    Cells = fun(N) ->
        erpc:call(N, ?MODULE, do_rib_cell_count, [?YIELD_REALM])
    end,

    try
        _ = [push_module(N, ?MODULE) || N <- [N1, N2]],
        ok = erpc:call(N1, ?MODULE, do_create_realm, [?YIELD_REALM]),
        ok = wait_realm(N2, ?YIELD_REALM),
        ?assert(Yielding(N2)),

        ok = erpc:call(N1, ?MODULE, do_register_many, [
            ?YIELD_REALM, ?YIELD_PROCS
        ]),
        ?assertEqual(?YIELD_PROCS, Cells(N1)),

        ok = bondy_ct:stop_node(S2, halt),
        S2b = bondy_ct:restart_node(S2, ?Y2_IDX, N2Env, Config),
        try
            {_, N2b, _} = S2b,
            ok = push_module(N2b, ?MODULE),
            ok = bondy_ct:rejoin(S2b, [S1, S2b], 60000),
            ?assert(Yielding(N2b)),
            ok = bondy_aae_cluster_SUITE:wait_until(
                fun() -> Cells(N2b) =:= ?YIELD_PROCS end, ?SETTLE_MS
            )
        after
            bondy_ct:stop_node(S2b)
        end
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% Both nodes run with the shipped scheduler settings that the CT harness
%% overrides (tick 500 ms, quiet-shard throttle on, concurrency cap 3), and
%% with the load yield on and yielding (threshold 0.0). No restart: the
%% registry is left
%% unwritten for `?PROP_QUIET_MS', then the first node registers
%% `?PROP_PROCS' procedures.
%%
%% - Within `?PROP_BOUND_MS' of the start of the registrations, the second
%%   node holds a stub that names the first node for every procedure. The
%%   stub is what the dealer matches a remote callee on.
%%
%% Not covered: an actual CALL from the second node, a cluster of more than
%% two nodes (a node then syncs with a sample of its peers), and subscriptions.
registration_is_routable_on_the_peer_within_bound(Config) ->
    Env = fun(Port) ->
        [
            {[partisan, peer_port], Port},
            {[bondy_oplog, sync_interval_ms], 500},
            {[bondy_oplog, live_sync_adaptive], true},
            {[bondy_oplog, aae_max_concurrency], 3},
            {[bondy_oplog, aae_load_adaptive], true},
            {[bondy_oplog, aae_load_run_queue_threshold], 0.0}
        ]
    end,
    Nodes = bondy_ct:start_cluster(
        [{?G1_NAME, Env(?G1_PEER_PORT)}, {?G2_NAME, Env(?G2_PEER_PORT)}],
        Config
    ),
    [{_, N1, _}, {_, N2, _}] = Nodes,
    Info = fun(N) -> erpc:call(N, bondy_oplog_sync_scheduler, info, []) end,
    try
        _ = [
            push_module(N, M)
         || N <- [N1, N2], M <- [?MODULE, bondy_rpc_failover_cluster_SUITE]
        ],
        ok = erpc:call(N1, ?MODULE, do_create_realm, [?PROP_REALM]),
        ok = wait_realm(N2, ?PROP_REALM),
        _ = [
            ?assertMatch(
                #{
                    load_yielding := true,
                    live_sync_adaptive := true,
                    live_sync_max_ms := 5000,
                    interval_ms := 500,
                    aae_max_concurrency := 3
                },
                Info(N)
            )
         || N <- [N1, N2]
        ],
        ok = timer:sleep(?PROP_QUIET_MS),

        T0 = erlang:monotonic_time(millisecond),
        ok = erpc:call(N1, ?MODULE, do_register_many, [
            ?PROP_REALM, ?PROP_PROCS
        ]),
        Missing = erpc:call(N2, ?MODULE, do_await_stubs, [
            ?PROP_REALM, ?PROP_PROCS, atom_to_binary(N1, utf8), ?PROP_BOUND_MS
        ]),
        Elapsed = erlang:monotonic_time(millisecond) - T0,
        ct:pal("stubs missing: ~p, elapsed: ~p ms", [Missing, Elapsed]),
        ?assertEqual([], Missing),
        ?assert(Elapsed < ?PROP_BOUND_MS, Elapsed)
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% The first node serves at most one bootstrap at a time
%% (`db.oplog.aae.bootstrap.serve.max_concurrency = 1'). The second node
%% restarts with an empty routing table and asks for up to 4 at once.
%%
%% - The restarted node ends with all 160 routing entries.
%% - The first node refused at least one bootstrap.
%% - The first node's cursor table, sampled every millisecond, never held more
%%   than one row.
%%
%% The sampling can miss a second row that lived under a millisecond. That it
%% sees overlap when there is some is what
%% `default_serve_limit_refuses_no_restart' asserts.
bootstrap_serve_limit_is_never_exceeded(Config) ->
    {MaxOpen, Refused} = restart_under_serve_limit(
        {?L1_NAME, ?L1_PEER_PORT},
        {?L2_NAME, ?L2_PEER_PORT},
        [{[bondy_oplog, max_served_bootstraps], 1}],
        Config
    ),
    ?assert(Refused > 0, Refused),
    ?assertEqual(1, MaxOpen).

%% The same restart with the default limit (8): the first node refuses no
%% bootstrap and serves more than one at a time.
default_serve_limit_refuses_no_restart(Config) ->
    {MaxOpen, Refused} = restart_under_serve_limit(
        {?D1_NAME, ?D1_PEER_PORT}, {?D2_NAME, ?D2_PEER_PORT}, [], Config
    ),
    ?assertEqual(0, Refused),
    ?assert(MaxOpen > 1, MaxOpen).

%% The first node serves one bootstrap at a time and fails every batch request
%% (`bondy_oplog_catalogue_snapshot:next/2' mocked to `{error, injected}'), so
%% each session it opens for the restarted second node fails on its first
%% batch.
%%
%% - Within 30 s the first node receives at least 3 batch requests. Each one
%%   follows a session that was opened, and only one can be open, so the
%%   failed sessions gave their slot back: a cursor that is not released
%%   lives 60 s.
%% - With the mock removed, the second node ends with all 160 routing entries.
%%
%% Not covered: a stream that fails on a request timeout.
failed_bootstrap_releases_the_serving_slot(Config) ->
    N2Env = [{[partisan, peer_port], ?F2_PEER_PORT}],
    Nodes = bondy_ct:start_cluster(
        [
            {?F1_NAME, [
                {[partisan, peer_port], ?F1_PEER_PORT},
                {[bondy_oplog, max_served_bootstraps], 1}
            ]},
            {?F2_NAME, N2Env}
        ],
        Config
    ),
    [S1, S2] = Nodes,
    {_, N1, _} = S1,
    {_, N2, _} = S2,
    Snapshot = bondy_oplog_catalogue_snapshot,
    try
        _ = [push_module(N, ?MODULE) || N <- [N1, N2]],
        ok = erpc:call(N1, ?MODULE, do_create_realm, [?ONCE_REALM]),
        ok = wait_realm(N2, ?ONCE_REALM),
        ok = erpc:call(N1, ?MODULE, do_register_many, [
            ?ONCE_REALM, ?ONCE_PROCS
        ]),
        ok = wait_stub_rows(N2, ?ONCE_PROCS),
        ok = erpc:call(N1, ?MODULE, do_fail_snapshot_batches, []),

        S2b = bondy_ct:restart_node(S2, 2, N2Env, Config),
        try
            {_, N2b, _} = S2b,
            ok = bondy_ct:rejoin(S2b, [S1, S2b], 60000),
            ok = bondy_aae_cluster_SUITE:wait_until(
                fun() ->
                    erpc:call(N1, meck, num_calls, [Snapshot, next, '_']) >= 3
                end,
                30000
            ),
            ok = erpc:call(N1, meck, unload, [Snapshot]),
            ok = wait_stub_rows(N2b, ?ONCE_PROCS)
        after
            bondy_ct:stop_node(S2b)
        end
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% The first node serves no bootstrap
%% (`db.oplog.aae.bootstrap.serve.max_concurrency = 0'). On the second node a
%% live registry instance is flagged for a re-bootstrap from the first.
%%
%% - The first node refuses that re-bootstrap at least twice and the flag is
%%   still set: a refusal does not consume it.
%% - With the limit raised to 8 the flag is dropped and the instance is live:
%%   the re-bootstrap ran.
%%
%% The flag is written straight into the scheduler's table; what sets it in
%% production (a peer that reclaimed pages, a standing frontier gap) is not
%% exercised.
refused_rebootstrap_stays_scheduled(Config) ->
    Nodes = bondy_ct:start_cluster(
        [
            {?R1_NAME, [
                {[partisan, peer_port], ?R1_PEER_PORT},
                {[bondy_oplog, max_served_bootstraps], 0}
            ]},
            {?R2_NAME, [{[partisan, peer_port], ?R2_PEER_PORT}]}
        ],
        Config
    ),
    [{_, N1, _}, {_, N2, _}] = Nodes,
    try
        _ = [push_module(N, ?MODULE) || N <- [N1, N2]],
        ok = erpc:call(N1, ?MODULE, do_create_realm, [?ONCE_REALM]),
        ok = wait_realm(N2, ?ONCE_REALM),
        ok = erpc:call(N1, ?MODULE, do_serve_probe_start, []),
        Peer = erpc:call(N1, partisan, node, []),
        Id = erpc:call(N2, ?MODULE, do_flag_rebootstrap, [Peer]),
        Flagged = fun() ->
            erpc:call(N2, ets, member, [?REBOOTSTRAP_TAB, Id])
        end,

        ok = bondy_aae_cluster_SUITE:wait_until(
            fun() ->
                {_, Refused} = erpc:call(N1, ?MODULE, do_serve_probe, []),
                Refused >= 2
            end,
            60000
        ),
        ?assert(Flagged()),

        ok = erpc:call(N1, application, set_env, [
            bondy_oplog, max_served_bootstraps, 8
        ]),
        ok = bondy_aae_cluster_SUITE:wait_until(
            fun() -> not Flagged() end, 60000
        ),
        ?assertEqual(
            live, erpc:call(N2, bondy_oplog_instance, lifecycle_state, [Id])
        )
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% On one node: a snapshot session is opened on a registry instance, the
%% instance is stopped with `bondy_oplog:stop_instance/1', and no session is
%% open on it afterwards.
stopped_instance_drops_its_snapshot_sessions(Config) ->
    [{_, Node, _} = S] = bondy_ct:start_nodes([?STOP_NAME], Config),
    try
        ok = push_module(Node, ?MODULE),
        ?assertEqual(
            {true, false},
            erpc:call(Node, ?MODULE, do_stop_with_open_session, [])
        )
    after
        bondy_ct:stop_node(S)
    end.

%% Two nodes; the first holds `?ONCE_PROCS' registrations and ships snapshot
%% batches of 2 cells, so each shard's bootstrap spans several requests. The
%% second is crash-stopped, restarted and rejoined. Returns, from the first
%% node, the largest number of open snapshot cursors sampled and the number
%% of bootstraps it refused, once the second holds every routing entry again.
restart_under_serve_limit({Name1, Port1}, {Name2, Port2}, N1Env, Config) ->
    N2Env = [{[partisan, peer_port], Port2}],
    Nodes = bondy_ct:start_cluster(
        [{Name1, [{[partisan, peer_port], Port1} | N1Env]}, {Name2, N2Env}],
        Config
    ),
    [S1, S2] = Nodes,
    {_, N1, _} = S1,
    {_, N2, _} = S2,
    try
        _ = [push_module(N, ?MODULE) || N <- [N1, N2]],
        ok = erpc:call(N1, ?MODULE, do_create_realm, [?ONCE_REALM]),
        ok = wait_realm(N2, ?ONCE_REALM),
        ok = erpc:call(N1, ?MODULE, do_register_many, [
            ?ONCE_REALM, ?ONCE_PROCS
        ]),
        ok = wait_stub_rows(N2, ?ONCE_PROCS),
        ok = erpc:call(N1, application, set_env, [
            bondy_oplog, catalogue_snapshot_batch_size, 2
        ]),
        ok = erpc:call(N1, ?MODULE, do_serve_probe_start, []),

        S2b = bondy_ct:restart_node(S2, 2, N2Env, Config),
        try
            {_, N2b, _} = S2b,
            ok = push_module(N2b, ?MODULE),
            T0 = erlang:monotonic_time(millisecond),
            ok = bondy_ct:rejoin(S2b, [S1, S2b], 60000),
            ok = wait_stub_rows(N2b, ?ONCE_PROCS),
            Result = erpc:call(N1, ?MODULE, do_serve_probe, []),
            ct:pal(
                "rejoined and recovered in ~p ms; {max open, refused} = ~p", [
                    erlang:monotonic_time(millisecond) - T0, Result
                ]
            ),
            Result
        after
            bondy_ct:stop_node(S2b)
        end
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% =============================================================================
%% WAITERS (controller side)
%% =============================================================================

%% @private
%% Deletes a peer's data directory so it returns as a fresh `pre_bootstrap'
%% replica for the DURABLE tables too, not just the ephemeral ones. The path
%% is the one `bondy_ct:start_node/5' derives: PrivDir/<node name>.
wipe_data_dir(Name, Config) ->
    PrivDir = proplists:get_value(priv_dir, Config),
    PrivDir =/= undefined orelse error({missing_priv_dir, Config}),
    Dir = filename:join(PrivDir, atom_to_list(Name)),
    case file:del_dir_r(Dir) of
        ok -> ok;
        {error, enoent} -> ok;
        {error, Reason} -> error({cannot_wipe_data_dir, Dir, Reason})
    end.

%% @private
%% Polls until the node's RIB projection actually holds cells for `Realm'.
wait_rib_cells(Node, Realm) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CONVERGE_MS,
    wait_rib_cells_loop(Node, Realm, Deadline).

%% @private
wait_rib_cells_loop(Node, Realm, Deadline) ->
    N =
        try
            erpc:call(Node, ?MODULE, do_rib_cell_count, [Realm])
        catch
            _:_ -> 0
        end,
    case N > 0 of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true ->
                    error({rib_cells_never_installed, Node, Realm});
                false ->
                    timer:sleep(500),
                    wait_rib_cells_loop(Node, Realm, Deadline)
            end
    end.

%% @private
%% Polls `check/1' until it is `[]'. `Force' triggers a sync round each
%% iteration — ONLY safe during setup; see the header note on why the
%% post-restart wait must not do it.
wait_rib_clean(Node, Realm, Timeout, Force) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    wait_rib_clean_loop(Node, Realm, Deadline, Force).

%% @private
wait_rib_clean_loop(Node, Realm, Deadline, Force) ->
    ok = maybe_trigger(Node, Force),
    Actual =
        try
            erpc:call(Node, bondy_registry_rib, check, [Realm])
        catch
            C:R -> {'EXIT', {C, R}}
        end,
    case Actual of
        [] ->
            ok;
        Other ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true ->
                    ct:pal(
                        "RIB divergence on ~p did not clear.~n"
                        "Each term is {{Type, Policy, Uri}, "
                        "#{full_entries := Truth, rib := Summaries}}.~n"
                        "`rib` naming the PEER  => stub store not rebuilt at "
                        "boot.~n"
                        "`rib` naming THIS node => restate/4 never ran.~n"
                        "~p",
                        [Node, Other]
                    ),
                    error({rib_divergence, Node, Other});
                false ->
                    timer:sleep(1000),
                    wait_rib_clean_loop(Node, Realm, Deadline, Force)
            end
    end.

%% @private
%% Polls until `Node's stub view names `NodeStr' for `Topic'.
wait_stub_node(Node, Realm, Topic, NodeStr) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CONVERGE_MS,
    Want = binary_to_atom(NodeStr, utf8),
    wait_stub_node_loop(Node, Realm, Topic, Want, Deadline).

%% @private
wait_stub_node_loop(Node, Realm, Topic, Want, Deadline) ->
    ok = maybe_trigger(Node, true),
    Ns =
        try
            erpc:call(
                Node, bondy_registry_rib, subscription_nodes, [
                    Realm, Topic, #{}
                ]
            )
        catch
            _:_ -> []
        end,
    case lists:member(Want, Ns) of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true ->
                    error({stub_never_appeared, Node, Topic, Want, Ns});
                false ->
                    timer:sleep(500),
                    wait_stub_node_loop(Node, Realm, Topic, Want, Deadline)
            end
    end.

%% @private
wait_group(Node, Realm, Name) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CONVERGE_MS,
    wait_group_loop(Node, Realm, Name, Deadline).

%% @private
wait_group_loop(Node, Realm, Name, Deadline) ->
    ok = maybe_trigger(Node, true),
    Exists =
        try
            erpc:call(Node, ?MODULE, do_group_exists, [Realm, Name])
        catch
            _:_ -> false
        end,
    case Exists of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true ->
                    error({group_never_replicated, Node, Realm, Name});
                false ->
                    timer:sleep(500),
                    wait_group_loop(Node, Realm, Name, Deadline)
            end
    end.

%% @private
wait_realm(Node, Realm) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CONVERGE_MS,
    wait_realm_loop(Node, Realm, Deadline).

%% @private
wait_realm_loop(Node, Realm, Deadline) ->
    ok = maybe_trigger(Node, true),
    Exists =
        try
            erpc:call(Node, bondy_realm, exists, [Realm])
        catch
            _:_ -> false
        end,
    case Exists of
        true ->
            ok;
        _ ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true ->
                    error({realm_never_replicated, Node, Realm});
                false ->
                    timer:sleep(500),
                    wait_realm_loop(Node, Realm, Deadline)
            end
    end.

%% @private
%% Forces a sync round. ONLY for setup waits — see the header note on why
%% the post-restart measurement must never do this.
maybe_trigger(_Node, false) ->
    ok;
maybe_trigger(Node, true) ->
    try
        _ = erpc:call(Node, bondy_oplog_sync_scheduler, trigger, []),
        ok
    catch
        _:_ -> ok
    end.

%% @private
push_module(Node, Mod) ->
    {Mod, Bin, File} = code:get_object_code(Mod),
    {module, Mod} = erpc:call(Node, code, load_binary, [Mod, File, Bin]),
    ok.

%% =============================================================================
%% PEER-SIDE HELPERS (run on the cluster nodes via erpc)
%% =============================================================================

%% @private
%% Durable `publish => true` payload. `security_groups` only installs — and
%% therefore only notifies — when it holds rows.
do_create_group(RealmUri, Name) ->
    case
        bondy_rbac_group:add(
            RealmUri, bondy_rbac_group:new(#{name => Name})
        )
    of
        {ok, _} -> ok;
        {error, already_exists} -> ok;
        Other -> error({group_add_failed, Other})
    end.

%% @private
do_group_exists(RealmUri, Name) ->
    case bondy_rbac_group:lookup(RealmUri, Name) of
        {error, not_found} -> false;
        _ -> true
    end.

%% @private
do_create_realm(Uri) ->
    Realm = bondy_realm:create(Uri),
    ok = bondy_realm:disable_security(Realm),
    ok.

%% @private
do_register(Uri, Proc) ->
    Ref = bondy_ref:new(internal, {?MODULE, rib_echo}),
    case bondy_dealer:register(Proc, #{invoke => <<"single">>}, Uri, Ref) of
        {ok, _} -> ok;
        Other -> error({register_failed, Other})
    end.

%% @private
%% The subscriber must be a LIVE process on this node: a process-less
%% callback ref works for registrations, but a subscription whose target is
%% dead can be reaped by registry hygiene between assertions.
do_subscribe(Uri, Topic) ->
    Keeper = spawn(?MODULE, keeper_loop, []),
    Ref = bondy_ref:new(internal, Keeper, bondy_session_id:new()),
    case bondy_registry:add(subscription, Uri, Topic, #{}, Ref) of
        {ok, _} -> ok;
        Other -> error({subscribe_failed, Other})
    end.

%% @private
%% Subscribes to the merge-event namespace of each table and counts the
%% `bondy_oplog_core_merge_event' messages that arrive. Started BEFORE the
%% join so it is listening while the snapshot bootstrap runs.
do_probe_start(Tables) ->
    _ =
        case whereis(?PROBE) of
            undefined ->
                ok;
            Old ->
                exit(Old, kill),
                timer:sleep(100)
        end,
    Deadline = erlang:monotonic_time(millisecond) + 30000,
    NsMap = probe_namespaces(Tables, Deadline),
    Caller = self(),
    Pid = spawn(?MODULE, probe_loop_init, [NsMap, Caller]),
    %% Return only once the subscriptions are PLACED: the caller reads its
    %% attach baseline right after this, and that read is sound only if no
    %% event can slip between it and the subscribe.
    receive
        {probe_ready, Pid} -> ok
    after 10000 ->
        error(probe_subscribe_timeout)
    end,
    true = register(?PROBE, Pid),
    ok.

%% @private
%% The catalogue provisions tables asynchronously after boot; a probe that
%% resolved to an empty namespace set would count zero events for a reason
%% that has nothing to do with the defect.
probe_namespaces(Tables, Deadline) ->
    Resolved = lists:foldl(
        fun(T, Acc) ->
            case bondy_namespace_catalog:table(T) of
                undefined -> Acc;
                Handle -> maps:put(bondy_db:namespace(Handle), T, Acc)
            end
        end,
        #{},
        Tables
    ),
    case maps:size(Resolved) =:= length(Tables) of
        true ->
            Resolved;
        false ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true ->
                    error({tables_not_provisioned, Tables, Resolved});
                false ->
                    timer:sleep(250),
                    probe_namespaces(Tables, Deadline)
            end
    end.

%% @private
probe_loop_init(NsMap, Caller) ->
    _ = [
        {ok, _} = bondy_oplog_core:subscribe(NS, all)
     || NS <- maps:keys(NsMap)
    ],
    Caller ! {probe_ready, self()},
    probe_loop(NsMap, #{}).

%% @private
%% Counts NOTIFICATIONS, not one specific tag. The question this case asks is
%% "was a subscriber of this table told its projection arrived?", and a
%% snapshot bootstrap answers with `bondy_oplog_core_bootstrap_event' (one per
%% table) while op-based anti-entropy answers with
%% `bondy_oplog_core_merge_event' (one per cell). Either discharges the
%% obligation; counting only the merge tag asserts a particular
%% IMPLEMENTATION rather than the property. Kept separate in the tally so the
%% log still says which path ran.
probe_loop(NsMap, Counts) ->
    receive
        {bondy_oplog_core_merge_event, NS, _Key, _Hlc, _Op, _Old} ->
            probe_loop(NsMap, bump(NsMap, NS, merge, Counts));
        {bondy_oplog_core_bootstrap_event, NS, _Bucket} ->
            probe_loop(NsMap, bump(NsMap, NS, bootstrap, Counts));
        {bondy_oplog_core_event, _NS, _Key, _Hlc, _Op} ->
            %% Local write — neither a merge nor a bootstrap.
            probe_loop(NsMap, Counts);
        {counts, From} ->
            From ! {probe_counts, Counts},
            probe_loop(NsMap, Counts);
        _Other ->
            probe_loop(NsMap, Counts)
    end.

%% @private
bump(NsMap, NS, Kind, Counts) ->
    Table = maps:get(NS, NsMap, NS),
    Inner0 = maps:get(Table, Counts, #{merge => 0, bootstrap => 0}),
    Inner = maps:update_with(Kind, fun(C) -> C + 1 end, 1, Inner0),
    maps:put(Table, Inner, Counts).

%% @private
%% Total notifications for `Table', whichever path delivered them.
notified(Table, Counts) ->
    Inner = maps:get(Table, Counts, #{}),
    maps:get(merge, Inner, 0) + maps:get(bootstrap, Inner, 0).

%% @private
%% Polls the probe until every `{Table, BaselineCovered}' is covered — by its
%% attach baseline or by a notification — or the deadline lapses, in which
%% case the LAST counts read are returned and the caller's assertion reports
%% what did (not) arrive.
wait_probe_counts(Node, Tables, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_probe_counts_loop(Node, Tables, Deadline).

%% @private
wait_probe_counts_loop(Node, Tables, Deadline) ->
    Counts = erpc:call(Node, ?MODULE, do_probe_counts, []),
    AllCovered = lists:all(
        fun({T, Baseline}) -> Baseline orelse notified(T, Counts) > 0 end,
        Tables
    ),
    Expired = erlang:monotonic_time(millisecond) > Deadline,
    case AllCovered orelse Expired of
        true ->
            Counts;
        false ->
            timer:sleep(500),
            wait_probe_counts_loop(Node, Tables, Deadline)
    end.

%% @private
wait_stub_rows(Node, Min) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CONVERGE_MS,
    wait_stub_rows_loop(Node, Min, Deadline).

%% @private
wait_stub_rows_loop(Node, Min, Deadline) ->
    Rows = erpc:call(Node, ets, info, [bondy_registry_rib_stubs, size]),
    case is_integer(Rows) andalso Rows >= Min of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true ->
                    error({stub_rows_timeout, Rows, Min});
                false ->
                    timer:sleep(250),
                    wait_stub_rows_loop(Node, Min, Deadline)
            end
    end.

%% @private
wait_no_bootstrap(Node) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CONVERGE_MS,
    wait_no_bootstrap_loop(Node, Deadline).

%% @private
wait_no_bootstrap_loop(Node, Deadline) ->
    #{current_inflight_bootstraps := N} = erpc:call(
        Node, gen_server, call, [bondy_oplog_sync_scheduler, info]
    ),
    case N of
        0 ->
            ok;
        _ ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true ->
                    error({bootstraps_in_flight, N});
                false ->
                    timer:sleep(250),
                    wait_no_bootstrap_loop(Node, Deadline)
            end
    end.

%% @private
%% The bootstrap announcements `Table`'s subscribers have received, read once
%% the count has held for 3 s: the dispatcher delivers asynchronously.
settled_bootstraps(Node, Table) ->
    settled_bootstraps(Node, Table, bootstraps(Node, Table)).

%% @private
settled_bootstraps(Node, Table, Before) ->
    timer:sleep(3000),
    case bootstraps(Node, Table) of
        Before -> Before;
        Now -> settled_bootstraps(Node, Table, Now)
    end.

%% @private
bootstraps(Node, Table) ->
    Counts = erpc:call(Node, ?MODULE, do_probe_counts, []),
    maps:get(bootstrap, maps:get(Table, Counts, #{}), 0).

%% @private
%% Appends a record header that promises more bytes than follow to the one
%% staged install spool on this node. A memory database keeps its spools
%% under the platform temporary directory.
do_truncate_spool() ->
    [Spool] = filelib:wildcard(
        filename:join([
            bondy_config:get(platform_tmp_dir),
            "**",
            "catalogue_install.spool"
        ])
    ),
    file:write_file(Spool, <<100:32, "abc">>, [append]).

%% @private
do_register_many(Uri, N) ->
    lists:foreach(
        fun(I) ->
            ok = do_register(Uri, proc_uri(I))
        end,
        lists:seq(1, N)
    ).

%% @private
proc_uri(I) ->
    <<"com.bondy.rib_restart.once.", (integer_to_binary(I))/binary>>.

%% @private
%% Polls this node every 10 ms until it holds a stub naming `Nodestring' for
%% each of the `N' procedures of `do_register_many/2', or `Timeout' passes.
%% Returns the procedure numbers still without one.
do_await_stubs(Uri, N, Nodestring, Timeout) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    await_stubs(Uri, lists:seq(1, N), Nodestring, Deadline).

%% @private
await_stubs(Uri, Pending0, Nodestring, Deadline) ->
    Pending = [
        I
     || I <- Pending0,
        not bondy_rpc_failover_cluster_SUITE:do_has_stub(
            Uri, proc_uri(I), Nodestring
        )
    ],
    case Pending =:= [] orelse erlang:monotonic_time(millisecond) > Deadline of
        true ->
            Pending;
        false ->
            ok = timer:sleep(10),
            await_stubs(Uri, Pending, Nodestring, Deadline)
    end.

%% @private
%% Every snapshot batch request on this node fails; opening and releasing a
%% session work as usual. `no_link': the caller is a short-lived `erpc'
%% process.
do_fail_snapshot_batches() ->
    ok = meck:new(bondy_oplog_catalogue_snapshot, [passthrough, no_link]),
    meck:expect(
        bondy_oplog_catalogue_snapshot,
        next,
        fun(_InstanceId, _Cursor) -> {error, injected} end
    ).

%% @private
%% Flags this node's first registry instance for a re-bootstrap from `Peer',
%% as `bondy_oplog_sync_scheduler:maybe_flag_rebootstrap/3' does.
do_flag_rebootstrap(Peer) ->
    [Id | _] = lists:sort([
        I
     || I = <<"registry", _/binary>> <- bondy_oplog:list_instances()
    ]),
    true = ets:insert(?REBOOTSTRAP_TAB, {Id, Peer}),
    Id.

%% @private
%% Whether a session is open on this node's first registry instance before
%% and after the instance is stopped.
do_stop_with_open_session() ->
    [Id | _] = lists:sort([
        I
     || I = <<"registry", _/binary>> <- bondy_oplog:list_instances()
    ]),
    {ok, {_, _, _}} = bondy_oplog_catalogue_snapshot:init(Id),
    Before = bondy_oplog_catalogue_cursor:any_open(Id),
    ok = bondy_oplog:stop_instance(Id),
    {Before, bondy_oplog_catalogue_cursor:any_open(Id)}.

%% @private
%% Starts a process that samples the size of this node's snapshot cursor table
%% every millisecond and counts the bootstraps the node refuses.
do_serve_probe_start() ->
    Pid = spawn(fun() ->
        ok = telemetry:attach(
            ?SERVE_PROBE,
            [bondy_oplog, catalogue_snapshot, refused],
            fun ?MODULE:serve_probe_refused/4,
            self()
        ),
        serve_probe_loop(0, 0)
    end),
    true = register(?SERVE_PROBE, Pid),
    ok.

serve_probe_refused(_Event, _Measurements, _Meta, Probe) ->
    Probe ! refused,
    ok.

%% @private
serve_probe_loop(MaxOpen, Refused) ->
    receive
        refused ->
            serve_probe_loop(MaxOpen, Refused + 1);
        {read, From, Ref} ->
            From ! {Ref, {MaxOpen, Refused}},
            serve_probe_loop(MaxOpen, Refused)
    after 1 ->
        #{table_size := Open} = bondy_oplog_catalogue_cursor:info(),
        serve_probe_loop(max(MaxOpen, Open), Refused)
    end.

%% @private
%% `{MaxOpen, Refused}' since `do_serve_probe_start/0'.
do_serve_probe() ->
    Ref = make_ref(),
    ?SERVE_PROBE ! {read, self(), Ref},
    receive
        {Ref, Result} -> Result
    after 5000 -> error(serve_probe_timeout)
    end.

%% @private
%% Call counting needs no tracer and counts in every process.
do_count_installs() ->
    _ = erlang:trace_pattern(
        {bondy_oplog_applier, commit_stage, 4}, true, [call_count]
    ),
    ok.

%% @private
do_installs() ->
    {call_count, N} = erlang:trace_info(
        {bondy_oplog_applier, commit_stage, 4}, call_count
    ),
    N.

%% @private
%% The whole snapshot of the first registry instance that holds a cell:
%% `{InstanceId, BucketsScanned, Cells, AppliedFrontier}`.
do_registry_snapshot() ->
    do_registry_snapshot([
        I
     || I = <<"registry", _/binary>> <- bondy_oplog:list_instances()
    ]).

%% @private
do_registry_snapshot([Id | Rest]) ->
    {ok, {_, Cursor, Buckets}} = bondy_oplog_catalogue_snapshot:init(Id),
    case snapshot_cells(Id, Cursor, []) of
        [] -> do_registry_snapshot(Rest);
        Cells -> {Id, Buckets, Cells, bondy_oplog_instance:frontier(Id)}
    end.

%% @private
snapshot_cells(Id, Cursor, Acc) ->
    case bondy_oplog_catalogue_snapshot:next(Id, Cursor) of
        {ok, {batch, {Next, Cells}}} -> snapshot_cells(Id, Next, Acc ++ Cells);
        {ok, {done, Cells}} -> Acc ++ Cells
    end.

%% @private
do_probe_counts() ->
    case whereis(?PROBE) of
        undefined ->
            error(probe_not_running);
        Pid ->
            Pid ! {counts, self()},
            receive
                {probe_counts, Counts} -> Counts
            after 10000 -> error(probe_timeout)
            end
    end.

%% @private
do_rib_cell_count(Realm) ->
    case bondy_namespace_catalog:table(?BONDY_DB_REGISTRATION_RIB_TAB) of
        undefined ->
            0;
        Table ->
            case bondy_db:list(Table, Realm) of
                {ok, Rows} -> length(Rows);
                _ -> 0
            end
    end.

%% @private
keeper_loop() ->
    receive
        stop -> ok
    end.

%% The dynamic-callback convention: {ok, Details, Args, KWArgs} -> RESULT.
rib_echo() ->
    {ok, #{}, [<<"pong">>], #{}}.

rib_echo(_) ->
    rib_echo().

rib_echo(_, _) ->
    rib_echo().
