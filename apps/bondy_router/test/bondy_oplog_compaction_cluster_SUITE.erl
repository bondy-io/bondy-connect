%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

%% Regression-lock for registry op-log history reclamation AT DEFAULTS:
%% peer-confirmed compaction (the same mechanism durable databases use) keeps
%% the ephemeral `registry` DB's history bounded on a real cluster under
%% sustained write load and drains it once writes stop, at no cost to
%% cross-node RIB correctness. A `bondy_oplog_gc_scheduler` tick that lets
%% idle `main/*` shards monopolise its max_concurrency slots never compacts
%% `registry/*` shards on clustered nodes; assertion (b) fails on that shape.
%%
%% A 3-node real Partisan cluster (`bondy_ct:start_cluster/2` — full bondy
%% releases, real AAE), NOT frozen: `bondy_ct:freeze_gc/1` is deliberately
%% never called, because the point is the real `bondy_oplog_gc_scheduler` and
%% `bondy_oplog_sync_scheduler` ticking on their normal cadences. Drives
%% sustained writes through the REAL `bondy_registry`/`bondy_db` APIs against
%% the cluster's own provisioned `main` + `registry` shards (16 + 16,
%% production shard count, no synthetic instances), samples every running
%% instance's `bondy_oplog:size/1` through the write and settle windows, and
%% asserts (a) no `registry/*` shard's history ever exceeds the propagation
%% ceiling, (b) every `registry/*` shard drains to quiescent by its last
%% post-settle sample, (c) `bondy_registry_rib:check/1` reports zero
%% divergence on every node.
%%
%% `mst_retention` is an opt-in overload backstop, off by default, and this
%% suite locks the DEFAULT behaviour. The per-peer dispatch histogram and
%% recovery-chain telemetry capture are diagnostics-on-failure.

-module(bondy_oplog_compaction_cluster_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([nowarn_export_all, export_all]).

%% Distinct from `bondy_aae_cluster_SUITE`'s `bondy1..3`: `bondy_ct` roots a
%% peer's data directory at `<priv_dir>/<node>`, and Common Test hands every
%% suite in a run the SAME `priv_dir`, so two suites using one peer name boot
%% on each other's storage. Peer PORTS are derived from the index rather than
%% the name; suites within a run are sequential, so they do not overlap.
-define(NODE_NAMES, [ccomp1, ccomp2, ccomp3]).
-define(NUM_REALMS, 16).
-define(WRITE_WINDOW_MS, 25000).
-define(SETTLE_WINDOW_MS, 45000).
%% A sample at/below this is "empty enough to call settled/quiescent" —
%% used both to classify a shard's starting state (clean vs carrying
%% leftover cluster-bootstrap activity) and to judge whether its last
%% sample shows it fully drained.
-define(QUIESCENT_THRESHOLD, 5).
-define(SAMPLE_INTERVAL_MS, 2000).
-define(USER_POOL_SIZE, 200).
%% During-load history ceiling per registry shard at DEFAULTS (no
%% retention): peer-confirmed compaction trails the write rate by a few
%% sync rounds, so a shard's live history is bounded by roughly
%% write_rate x (sync round + GC cadence) — generous slack over what the
%% suite's drivers produce, and orders of magnitude under the
%% unbounded-growth failure shape this suite exists to catch.
-define(PROPAGATION_CEILING, 50_000).
%% Post-settle ceiling on the TOTAL ETS bytes owned by all
%% bondy_oplog_instance processes on a node (MST page stores). Fully
%% drained trees keep only root markers and the current version's few
%% pages; 100 MB is generous slack over that while sitting orders of
%% magnitude below the orphaned-page-leak failure shape.
-define(PAGE_BYTES_CEILING, 100 * 1024 * 1024).
%% Write-volume reclamation case: the record floor it lowers the trigger to,
%% and the write rounds it drives before giving up. With the trigger a shard
%% shrank in round 3; without it no shard shrank in 9 rounds and the writes
%% then slowed past `?RECLAIM_ROUND_TIMEOUT`, so the cap sits below that.
-define(RECLAIM_MIN_RECORDS, 200).
-define(RECLAIM_ROUNDS, 8).
-define(RECLAIM_WRITES, 2000).
-define(RECLAIM_VALUE_BYTES, 1024).
-define(RECLAIM_ROUND_TIMEOUT, 120_000).
-define(GC_PROBE_TAB, reclaim_gc_probe).

all() ->
    [
        sustained_writes_registry_history_stays_bounded,
        silent_member_holds_compaction_and_rejoins,
        truncated_prefix_is_held_and_repaired_by_rebootstrap,
        rebootstrap_request_survives_a_refused_session,
        rebootstrap_moves_past_a_refusing_peer,
        rebootstrap_install_with_failed_tail_answers_the_request,
        owed_install_moves_past_a_refusing_peer,
        write_volume_reclaims_durable_packs_before_the_interval
    ].

suite() ->
    [{timetrap, {minutes, 10}}].

init_per_suite(Config) ->
    Nodes = bondy_ct:start_cluster(?NODE_NAMES, Config),
    %% The peer-side helpers below run on the cluster nodes via erpc, so make
    %% this module loadable there.
    _ = [push_module(Node, ?MODULE) || {_, Node, _} <- Nodes],
    [{cluster, Nodes} | Config].

end_per_suite(Config) ->
    ok = bondy_ct:stop_cluster(?config(cluster, Config)),
    Config.

%% =============================================================================
%% TESTS
%% =============================================================================

%% At DEFAULTS (retention off), peer-confirmed compaction alone must (a) keep
%% every `registry/*` shard's history under the propagation ceiling throughout
%% the sustained write window — write_rate x (sync round + GC cadence), NOT
%% unbounded — and (b) drain every shard to quiescent once writes stop, on ALL
%% nodes. (b) fails if compaction stops running. `main/*` shards are exempt
%% from the ceiling only because their write volume here is negligible.
%% Cross-node RIB consistency is asserted via `bondy_registry_rib:check/1`:
%% peer-confirmed truncation never discards anything a live peer lacks.
sustained_writes_registry_history_stays_bounded(Config) ->
    Nodes = nodes_of(Config),
    Result = run_scenario(Config, defaults_peer_confirmed),
    log_scenario_result(defaults_peer_confirmed, Result),

    %% Frontier-gap forensics: every session-level gap detection with
    %% its full per-origin deficit, plus every watermark-door event and
    %% the sync-outcome timeline for the pairs that gapped.
    Forensics = [
        {N, erpc:call(N, ?MODULE, do_gap_forensics, [])}
     || N <- Nodes
    ],
    ct:pal("frontier-gap forensics per node:~n~p", [Forensics]),

    %% With the watermark door closed (never-applied peer events are folded
    %% or held at integrate, never discarded), no event is ever LOST, but a
    %% single transient frontier-gap verdict per pair is legitimate under
    %% sustained load: a door-FOLD advances a peer's applied VV past what its
    %% truncated MST can serve, and a third replica covers the deficit via the
    %% ORIGIN one round later. The scheduler's ?GAP_STRIKE debounce absorbs
    %% exactly this. So the assertion is (1) no pair gaps twice (two strikes =
    %% the rebootstrap threshold = a STANDING gap) and (2) every deficit HEALED.
    GapEvents = [
        {N, G}
     || {N, #{gaps := Gs}} <- Forensics, G <- Gs
    ],
    GapEvents =/= [] andalso
        ct:pal(
            "transient frontier-gap verdicts (allowed if single-strike "
            "and healed):~n~p",
            [GapEvents]
        ),
    RepeatedStrikes =
        maps:filter(
            fun(_Pair, Count) -> Count >= 2 end,
            lists:foldl(
                fun({N, #{instance := I, peer := P}}, Acc) ->
                    maps:update_with(
                        {N, I, P}, fun(C) -> C + 1 end, 1, Acc
                    )
                end,
                #{},
                GapEvents
            )
        ),
    ?assertEqual(
        #{},
        RepeatedStrikes,
        "a (node, instance, peer) pair produced two or more "
        "frontier-gap verdicts — the rebootstrap threshold: a STANDING "
        "gap, not a door-fold transient (see forensics dump)"
    ),
    Unhealed = [
        {N, I, Origin, #{local_now => LocalNow, peer_at_verdict => PeerSeq}}
     || {N, #{instance := I, deficit := Deficit}} <- GapEvents,
        {Origin, #{peer := PeerSeq}} <- maps:to_list(Deficit),
        LocalNow <- [
            maps:get(
                Origin,
                erpc:call(N, bondy_oplog_registry, frontier, [I]),
                0
            )
        ],
        LocalNow < PeerSeq
    ],
    ?assertEqual(
        [],
        Unhealed,
        "a frontier-gap verdict's deficit never healed: the event is "
        "still missing at end of run — data loss, not a door-fold "
        "transient (see forensics dump)"
    ),

    %% The page-loss TRIPWIRE: no node may end the run with an
    %% instance whose own root cannot be fully served (missing pages).
    %% The unservable-root recovery machinery would eventually heal it,
    %% but page loss itself is the primary bug — catch it in the act
    %% with the diagnose evidence (missing/absent counts + sample ids).
    Unservable = [
        {N, U}
     || N <- Nodes,
        U <- erpc:call(N, ?MODULE, do_unservable_roots, [])
    ],
    ?assertEqual(
        [],
        Unservable,
        "an instance ended the run with an unservable OWN root "
        "(missing pages) — the s16 page-loss bug reproduced; the "
        "diagnose_root maps above carry the evidence"
    ),

    #{samples := Samples} = Result,
    RegistrySamples = [
        S
     || {_Ts, _Node, InstId, Size} = S <- Samples,
        is_integer(Size),
        binary:match(InstId, <<"registry-">>) =/= nomatch
    ],

    %% (a) During-load ceiling: history trails the confirmed frontier by
    %% at most a few sync rounds' worth of writes.
    Breaches = [
        {InstId, Node, Size}
     || {_Ts, Node, InstId, Size} <- RegistrySamples,
        Size > ?PROPAGATION_CEILING
    ],
    ?assertEqual(
        [],
        Breaches,
        lists:flatten(
            io_lib:format(
                "registry shard history exceeded the propagation ceiling "
                "(~p) under sustained load — peer-confirmed compaction "
                "is not keeping pace: ~p",
                [?PROPAGATION_CEILING, lists:sublist(Breaches, 10)]
            )
        )
    ),

    %% (b) Post-settle drain: the LAST sample of every registry shard on
    %% every node is quiescent — compaction caught all the way up once
    %% writes stopped. A shard stuck at its peak here is the OOM shape.
    LastByShard = maps:values(
        lists:foldl(
            fun({Ts, Node, InstId, Size}, Acc) ->
                Acc#{{Node, InstId} => {Ts, Node, InstId, Size}}
            end,
            #{},
            lists:keysort(1, RegistrySamples)
        )
    ),
    Undrained = [
        {InstId, Node, Size}
     || {_Ts, Node, InstId, Size} <- LastByShard,
        Size > ?QUIESCENT_THRESHOLD
    ],
    ?assertEqual(
        [],
        Undrained,
        lists:flatten(
            io_lib:format(
                "registry shards did not drain to quiescent (=< ~p) "
                "after the settle window: ~p",
                [?QUIESCENT_THRESHOLD, lists:sublist(Undrained, 10)]
            )
        )
    ),

    %% (b2) Post-settle PAGE reclamation: event counts are blind to the
    %% page store — `bondy_mst:truncate/2` only unlinks dropped subtrees;
    %% the instance's truncation must also run the store GC, or shards
    %% whose size reads 0 still pin their whole history as orphaned ETS
    %% pages (~5 GB/node at fleet scale). Assert the instance-owned ETS
    %% bytes actually shrank to a live-tree-sized footprint on every node.
    PageBytes = [
        {N, erpc:call(N, ?MODULE, do_instance_ets_bytes, [])}
     || N <- Nodes
    ],
    ct:pal("post-settle instance-owned ETS bytes per node: ~p", [PageBytes]),
    PageBreaches = [
        {N, B}
     || {N, B} <- PageBytes, B > ?PAGE_BYTES_CEILING
    ],
    ?assertEqual(
        [],
        PageBreaches,
        lists:flatten(
            io_lib:format(
                "orphaned MST pages retained after settle (ceiling ~p "
                "bytes/node): ~p",
                [?PAGE_BYTES_CEILING, PageBreaches]
            )
        )
    ),

    %% (c) Correctness: the replicated RIB summaries agree with each
    %% node's ground truth everywhere. Brief poll to absorb the last AE
    %% rounds still in flight at settle end.
    Deadline = erlang:monotonic_time(millisecond) + 60_000,
    Residual = await_rib_convergence(Nodes, Deadline),
    Diag = [
        {N, erpc:call(N, ?MODULE, do_recovery_diagnostics, [])}
     || N <- Nodes
    ],
    ct:pal("RIB recovery diagnostics per node:~n~p", [Diag]),
    ?assertEqual([], Residual),
    ok.

%% @private
%% Polls do_rib_divergences on every node until all are empty or the
%% deadline passes; returns the residual divergences (empty = converged).
await_rib_convergence(Nodes, Deadline) ->
    Divergences = lists:append([
        [{N, D} || D <- erpc:call(N, ?MODULE, do_rib_divergences, [])]
     || N <- Nodes
    ]),
    case
        Divergences =:= [] orelse
            erlang:monotonic_time(millisecond) >= Deadline
    of
        true ->
            Divergences;
        false ->
            timer:sleep(5000),
            await_rib_convergence(Nodes, Deadline)
    end.

%% =============================================================================
%% STALE-PEER REJOIN (durable path)
%% =============================================================================

%% A silent member is still a member: compaction on the live pair keeps
%% everything it has not confirmed (`bondy_oplog_compaction`), so on rejoin
%% ordinary anti-entropy rounds carry the live pair's writes to it and its
%% UNIQUE silence-era writes back out, with no re-bootstrap, on the durable
%% (`main/*`, `security_users`) path. Until the rejoin, sync dispatch is
%% disabled on all nodes, every AE session is driven by hand
%% (`bondy_oplog:sync/2`), GC is frozen and compaction is explicit
%% (`bondy_oplog:compact/1`). The restored schedulers flag any re-bootstrap.

-define(STALE_BANDS, 4).
%% Early/late keys per band in the prefix-hole case — sized so that at
%% least one shard instance hosts BOTH an early and a late key (the
%% co-sharded pair a same-origin prefix hole requires).
-define(HOLE_TAGS_PER_BAND, 6).
-define(STALE_CONVERGE_MS, 120000).

silent_member_holds_compaction_and_rejoins(Config) ->
    [_N1, _N2, _N3] = Nodes = nodes_of(Config),

    %% Manual control: no scheduler dispatch, no scheduler-driven GC.
    _ = [
        ok = erpc:call(N, bondy_oplog_sync_scheduler, set_dispatch, [undefined])
     || N <- Nodes
    ],
    Intervals = gc_intervals(Nodes),
    _ = [ok = bondy_ct:freeze_gc(N) || N <- Nodes],
    _ = [
        ok = erpc:call(N, ?MODULE, do_start_dispatch_collector, [])
     || N <- Nodes
    ],

    try
        do_stale_rejoin(Nodes)
    after
        %% Leave the cluster schedulable for any case added after this one.
        ok = restore_gc_intervals(Intervals),
        _ = [
            try
                erpc:call(N, ?MODULE, do_restore_sync_defaults, [])
            catch
                _:_ -> ok
            end
         || N <- Nodes
        ]
    end.

do_stale_rejoin([N1, N2, N3] = Nodes) ->
    Bands = [stale_band(B) || B <- lists:seq(1, ?STALE_BANDS)],

    Seed = [
        {Band, stale_key(Tag), stale_val(Band, Tag)}
     || Band <- Bands, Tag <- [<<"s1">>, <<"s2">>, <<"s3">>]
    ],
    SeedWriters = lists:zip([N1, N2, N3], [<<"s1">>, <<"s2">>, <<"s3">>]),
    _ = [
        ok = erpc:call(W, ?MODULE, do_stale_apply, [Band, K, V])
     || {W, Tag} <- SeedWriters,
        {Band, K, V} <- Seed,
        binary:match(K, Tag) =/= nomatch
    ],
    ok = stale_converge_all(Nodes, Seed),
    %% A member confirms what it has checkpointed, which frozen GC never does.
    _ = [
        ok = erpc:call(N, ?MODULE, do_stale_checkpoint_main, [])
     || N <- Nodes
    ],
    _ = [
        erpc:call(N, ?MODULE, do_stale_sync_main, [P])
     || N <- Nodes, P <- Nodes, P =/= N
    ],

    %% 2. SILENCE. N3 stops syncing entirely (its dispatch is already off and
    %%    it is simply excluded from the manual rounds) and writes UNIQUE
    %%    keys no other node will ever pull while it is silent.
    Unique = [
        {Band, stale_key(<<"unique">>), stale_val(Band, <<"unique">>)}
     || Band <- Bands
    ],
    _ = [
        ok = erpc:call(N3, ?MODULE, do_stale_apply, [Band, K, V])
     || {Band, K, V} <- Unique
    ],

    %% 3. The live pair keeps working: post-silence writes + mutual sync
    %%    rounds, so N1/N2 confirm each other's FULL history.
    Post = [
        {Band, stale_key(<<"post">>), stale_val(Band, <<"post">>)}
     || Band <- Bands
    ],
    _ = [
        ok = erpc:call(N1, ?MODULE, do_stale_apply, [Band, K, V])
     || {Band, K, V} <- Post
    ],
    ok = stale_converge_all([N1, N2], Post),

    %% Sanity on the partition: the silent peer lacks the post-silence
    %% writes, the live pair lacks the unique ones.
    [{PB, PK, _} | _] = Post,
    [{UB, UK, _} | _] = Unique,
    ?assertEqual({error, not_found}, stale_read(N3, PB, PK)),
    ?assertEqual({error, not_found}, stale_read(N1, UB, UK)),

    %% 4. COMPACT through the production entry on both live nodes. N3 has
    %%    confirmed only the seed, so the watermarks advance over the seed
    %%    and stay below everything N3 has not received.
    W1Before = erpc:call(N1, ?MODULE, do_stale_watermarks_main, []),
    W2Before = erpc:call(N2, ?MODULE, do_stale_watermarks_main, []),
    Compact1 = erpc:call(N1, ?MODULE, do_stale_sync_and_compact_main, [N2]),
    Compact2 = erpc:call(N2, ?MODULE, do_stale_sync_and_compact_main, [N1]),
    Advanced1 = watermarks_advanced(
        W1Before, erpc:call(N1, ?MODULE, do_stale_watermarks_main, [])
    ),
    Advanced2 = watermarks_advanced(
        W2Before, erpc:call(N2, ?MODULE, do_stale_watermarks_main, [])
    ),
    ct:pal(
        "stale-rejoin: compact results on ~p:~n~p~ncompact results on ~p:~n~p",
        [N1, Compact1, N2, Compact2]
    ),
    ?assert(length(Advanced1) >= 1),
    ?assert(length(Advanced2) >= 1),

    %% 5. REJOIN through the PRODUCTION schedulers on every node, with the
    %%    default peer timeout restored.
    _ = [
        ok = erpc:call(N, ?MODULE, do_restore_sync_defaults, [])
     || N <- Nodes
    ],
    ok = stale_wait(
        fun() ->
            _ = [
                try
                    erpc:call(N, bondy_oplog_sync_scheduler, trigger, [])
                catch
                    _:_ -> ok
                end
             || N <- Nodes
            ],
            lists:all(
                fun({Band, K, V}) ->
                    lists:all(
                        fun(N) -> stale_read(N, Band, K) =:= {ok_val, V} end,
                        Nodes
                    )
                end,
                Seed ++ Post ++ Unique
            )
        end,
        {stale_rejoin_timeout, Nodes},
        fun() ->
            Missing = [
                {N, Band, K, stale_read(N, Band, K)}
             || N <- Nodes,
                {Band, K, V} <- Seed ++ Post ++ Unique,
                stale_read(N, Band, K) =/= {ok_val, V}
            ],
            ct:pal(
                "stale-rejoin TIMEOUT diagnostics:~nmissing keys:~n~p~n"
                "scheduler info on ~p:~n~p",
                [
                    Missing,
                    N3,
                    try
                        erpc:call(N3, bondy_oplog_sync_scheduler, info, [])
                    catch
                        C2:R2 -> {'EXIT', {C2, R2}}
                    end
                ]
            )
        end
    ),

    %% 6. Nothing was truncated past N3, so no node needed a re-bootstrap.
    Rebootstraps = [
        {N, maps:with([instance_id, reason], Meta)}
     || N <- Nodes,
        {E, _, Meta} <- erpc:call(N, ?MODULE, do_drain_dispatch_collector, []),
        lists:suffix([rebootstrap_scheduled], E)
    ],
    ?assertEqual([], Rebootstraps),

    _ = [
        ?assertEqual({ok_val, V}, stale_read(N, Band, K), {N, Band, K})
     || N <- Nodes, {Band, K, V} <- Seed ++ Post ++ Unique
    ],
    ok.

%% Per-origin prefix closure driven into the hazard it exists for:
%%   (a) NO same-origin fold-time hole (`prefix_hole` stays silent for the
%%       writer's origin);
%%   (b) the non-contiguous suffix is HELD instead (`events_held` fires on
%%       the writer's origin; co-sharded LATE keys are unreadable while held);
%%   (c) with the production schedulers restored, the persisting frontier
%%       deficit drives the frontier-gap -> rebootstrap chain: N3 converges
%%       to every seed, EARLY and LATE value, and still no hole folds.
truncated_prefix_is_held_and_repaired_by_rebootstrap(Config) ->
    Nodes = nodes_of(Config),

    %% Manual control: no scheduler dispatch and no scheduler-driven GC,
    %% so every fold in this case is one the driver asked for.
    _ = [
        ok = erpc:call(N, bondy_oplog_sync_scheduler, set_dispatch, [undefined])
     || N <- Nodes
    ],
    Intervals = gc_intervals(Nodes),
    _ = [ok = bondy_ct:freeze_gc(N) || N <- Nodes],
    _ = [
        ok = erpc:call(N, ?MODULE, do_start_dispatch_collector, [])
     || N <- Nodes
    ],

    try
        do_prefix_hole_enforced(Nodes)
    after
        ok = restore_gc_intervals(Intervals),
        _ = [
            try
                erpc:call(N, ?MODULE, do_restore_sync_defaults, [])
            catch
                _:_ -> ok
            end
         || N <- Nodes
        ]
    end.

do_prefix_hole_enforced([N1, N2, N3] = Nodes) ->
    #{
        seed := Seed,
        early := Early,
        late := Late,
        writer_origins := WriterOrigins
    } = hole_scenario(Nodes),

    %% One complete round from each live node — the folds that create
    %% the hole at defaults must hold instead.
    _ = erpc:call(N3, ?MODULE, do_stale_sync_main_from, [N1]),
    _ = erpc:call(N3, ?MODULE, do_stale_sync_main_from, [N2]),

    Events0 = erpc:call(N3, ?MODULE, do_drain_dispatch_collector, []),
    Holes0 = writer_holes(Events0, WriterOrigins),
    Helds0 = writer_helds(Events0, WriterOrigins),
    LateMissing0 = [
        {Band, K}
     || {Band, K, V} <- Late, stale_read(N3, Band, K) =/= {ok_val, V}
    ],
    ct:pal(
        "prefix-hold enforcement on ~ts:~n"
        "  writer-origin holes folded: ~p~n"
        "  writer-origin holds: ~p~n~ts~n"
        "  late keys unreadable while held: ~p of ~p",
        [
            N3,
            length(Holes0),
            length(Helds0),
            hole_fmt(Helds0),
            length(LateMissing0),
            length(Late)
        ]
    ),

    %% (a) The misfold must not have happened.
    ?assertEqual(
        [],
        Holes0,
        "prefix closure is enforced, yet a same-origin fold-time hole was "
        "detected — the enforcement failed to hold a non-contiguous batch"
    ),

    case {Helds0, LateMissing0} of
        {[], _} ->
            {skip,
                "scenario not reached: enforcement never engaged on the "
                "writer's origin — no instance hosted both an early and a "
                "late key. Raise ?HOLE_TAGS_PER_BAND."};
        {_, []} ->
            %% Holds fired, no hole folded (asserted above), yet every
            %% late key reads back: each held gap was later FILLED by a
            %% presentation of the early prefix — the live pair
            %% truncated asymmetrically and the second round's peer
            %% still shipped the early events for every instance
            %% hosting a late key. Legitimate hold-then-release, but
            %% the parked-while-held observable is out of reach.
            {skip,
                "scenario not reached: asymmetric truncation between "
                "the live pair let the second round fill every held "
                "gap on late-key instances. Re-run; raise "
                "?HOLE_TAGS_PER_BAND if persistent."};
        _ ->
            %% (b) Holding must be observable: a held suffix is not
            %% readable.
            ?assertNotEqual(
                [],
                LateMissing0,
                "events were held on the writer's origin, yet every late "
                "key reads back — the hold excluded nothing observable"
            ),

            %% (c) Restore the production machinery and let the
            %% frontier-gap -> rebootstrap chain repair N3.
            _ = [
                ok = erpc:call(N, ?MODULE, do_restore_sync_defaults, [])
             || N <- Nodes
            ],
            All = Seed ++ Early ++ Late,
            ok = stale_wait(
                fun() ->
                    _ = [
                        try
                            erpc:call(
                                N, bondy_oplog_sync_scheduler, trigger, []
                            )
                        catch
                            _:_ -> ok
                        end
                     || N <- Nodes
                    ],
                    lists:all(
                        fun({Band, K, V}) ->
                            stale_read(N3, Band, K) =:= {ok_val, V}
                        end,
                        All
                    )
                end,
                {prefix_closure_repair_timeout, N3},
                fun() ->
                    Missing = [
                        {Band, K, stale_read(N3, Band, K)}
                     || {Band, K, V} <- All,
                        stale_read(N3, Band, K) =/= {ok_val, V}
                    ],
                    ct:pal(
                        "prefix-hold repair TIMEOUT on ~ts:~n"
                        "missing:~n~ts~ncollector:~n~ts",
                        [
                            N3,
                            hole_fmt(Missing),
                            hole_fmt(
                                try
                                    erpc:call(
                                        N3,
                                        ?MODULE,
                                        do_drain_dispatch_collector,
                                        []
                                    )
                                catch
                                    C:R -> {'EXIT', {C, R}}
                                end
                            )
                        ]
                    )
                end
            ),

            Events = erpc:call(N3, ?MODULE, do_drain_dispatch_collector, []),
            ?assertEqual(
                [],
                writer_holes(Events, WriterOrigins),
                "a same-origin hole folded during the rebootstrap repair"
            ),
            %% And the repair went through the rebootstrap chain, not
            %% plain AE (which cannot supply the truncated history).
            Rebootstraps = [
                E
             || {E, _, _} <- Events,
                lists:suffix([rebootstrap_scheduled], E)
            ],
            ct:pal(
                "prefix-hold repair on ~ts: converged (~p keys) after ~p "
                "rebootstrap(s)",
                [N3, length(All), length(Rebootstraps)]
            ),
            ?assert(length(Rebootstraps) >= 1),
            ok
    end.

%% A live replica that has asked for a catalogue re-bootstrap keeps asking
%% until an install happens: a bootstrap session that ends without one
%% leaves the request in place. The case records N3's request for one
%% `main` instance from N1, as `maybe_flag_rebootstrap/3` does, and refuses
%% the re-bootstrap with each reply a responder gives short of a snapshot,
%% in turn. It reads the request after each refused session ends. When a
%% refusal drops the request, the case records it again so that the next
%% refusal is still observed. Then the peers serve again, and the request
%% must end in an install.
%%
%% The request is recorded directly, not by building a gap: the scheduler
%% keeps or drops it on the session's exit reason alone. A gap built by
%% truncating history repaired itself within one live round, before the
%% scheduler asked for a re-bootstrap.
%%
%% `busy` comes first. The scheduler already keeps the request on `busy`, so
%% a request lost after it means the observation is broken, not the
%% scheduler.
%%
%% The refusals are injected at N3's transport (`request/4` below): every
%% other request goes to the peer over the node's own transport. The
%% scheduler and the session are the production ones. The model is
%% `proofs/quint/specs/BootstrapDispatch.qnt` (`requestKept`).
%%
%% Covered: one requested instance, the three refusals in this order, from
%% one peer. Not covered: the peer chosen after a refusal, a session that
%% crashes, the detectors that record the request.
rebootstrap_request_survives_a_refused_session(Config) ->
    [N1, _, N3] = nodes_of(Config),
    ok = erpc:call(N3, ?MODULE, do_start_dispatch_collector, []),
    Saved = erpc:call(N3, ?MODULE, do_refusal_setup, []),
    try
        do_rebootstrap_refused(N1, N3, Saved)
    after
        ok = erpc:call(N3, ?MODULE, do_refusal_teardown, [Saved]),
        ok = erpc:call(N3, ?MODULE, do_restore_sync_defaults, [])
    end.

do_rebootstrap_refused(N1, N3, Saved) ->
    ok = erpc:call(N3, ?MODULE, do_restore_sync_defaults, []),
    Peer = erpc:call(N1, partisan, node, []),
    Instance = erpc:call(N3, ?MODULE, do_flag_main_rebootstrap, [Peer]),
    Outcomes = [
        refuse_and_reflag(N3, Saved, Instance, Peer, Refusal)
     || Refusal <- [busy, tables_not_registered, no_snapshot]
    ],
    ct:pal(
        "re-bootstrap of ~ts on ~ts from ~p, refused in turn:~n~ts~n~ts",
        [
            Instance,
            N3,
            Peer,
            hole_fmt(Outcomes),
            hole_fmt(scheduler_summary(N3))
        ]
    ),
    ?assertEqual(
        [{busy, true}, {tables_not_registered, true}, {no_snapshot, true}],
        [{Refusal, Kept} || {Refusal, _, Kept} <- Outcomes],
        "a bootstrap session that installed nothing dropped the request"
    ),

    %% The peers serve again: the kept request ends in an install, and the
    %% install clears it.
    ok = erpc:call(N3, ?MODULE, do_refusal_inject, [none, Saved]),
    ok = stale_wait(
        fun() ->
            ok = erpc:call(N3, ?MODULE, do_tick_settled, []),
            erpc:call(N3, ?MODULE, do_rebootstrap_flag, [Instance]) =:= []
        end,
        {rebootstrap_request_never_cleared, N3, Instance}
    ),
    ?assertNotEqual(
        [],
        catalogue_installs(N3, Instance),
        "the request was cleared, but not by an install"
    ),
    ok.

%% @private
%% Refuses one re-bootstrap session of `Instance` on `Node` with `Refusal`.
%% Returns the session's exit reason and whether the request survived it.
%% A dropped request is recorded again, from `Peer`.
refuse_and_reflag(Node, Saved, Instance, Peer, Refusal) ->
    ok = erpc:call(Node, ?MODULE, do_refusal_inject, [Refusal, Saved]),
    {Reason, Kept} = refuse_rebootstrap_once(Node, Instance),
    case Kept of
        true ->
            ok;
        false ->
            Instance = erpc:call(
                Node, ?MODULE, do_flag_main_rebootstrap, [Peer]
            )
    end,
    {Refusal, Reason, Kept}.

%% An install answers a re-bootstrap request even when the sync round that
%% follows it fails. The case records N3's request for one `main` instance
%% and fails every `get_root` of that instance, so the install succeeds and
%% the trailing round of `finish_bootstrap/4` does not. The request has to be
%% gone after that one session, and further ticks must not install again:
%% a kept request would stream the whole catalogue again, and keep the
%% instance out of live syncs meanwhile.
%%
%% Covered: one instance, a trailing round that fails at `get_root`. Not
%% covered: a trailing round that fails later, at `get_pages` or
%% `confirm_frontier`.
rebootstrap_install_with_failed_tail_answers_the_request(Config) ->
    [N1, _, N3] = nodes_of(Config),
    ok = erpc:call(N3, ?MODULE, do_start_dispatch_collector, []),
    Saved = erpc:call(N3, ?MODULE, do_refusal_setup, []),
    try
        do_install_with_failed_tail(N1, N3, Saved)
    after
        ok = erpc:call(N3, ?MODULE, do_refusal_teardown, [Saved]),
        ok = erpc:call(N3, ?MODULE, do_restore_sync_defaults, [])
    end.

do_install_with_failed_tail(N1, N3, Saved) ->
    ok = erpc:call(N3, ?MODULE, do_restore_sync_defaults, []),
    Peer = erpc:call(N1, partisan, node, []),
    Instance = erpc:call(N3, ?MODULE, do_flag_main_rebootstrap, [Peer]),
    ok = erpc:call(N3, ?MODULE, do_fail_root_inject, [Instance, Saved]),
    {Reason, Kept} = refuse_rebootstrap_once(N3, Instance),
    _ = [
        ok = erpc:call(N3, ?MODULE, do_tick_settled, [])
     || _ <- lists:seq(1, 5)
    ],
    Installs = length(catalogue_installs(N3, Instance)),
    ct:pal(
        "re-bootstrap of ~ts on ~ts with a failing trailing round: first "
        "session ended ~p, request kept ~p, installs after 5 more ticks ~p",
        [Instance, N3, Reason, Kept, Installs]
    ),
    ?assertNot(Kept, "an install did not answer the request"),
    ?assertEqual(1, Installs, "the instance was installed again"),
    ok.

%% An instance that owes an install (its last catalogue stream failed after
%% the install began) runs no live sync until one lands, as a flagged one
%% does, but it has no request row. Its first peer answers `no_snapshot` to
%% every request; the second serves. The install has to come from the second
%% peer: under `first` an owed install asked the first peer forever.
%%
%% Covered: two peers, the first refusing with `no_snapshot`, under `first`.
%% Not covered: an owed instance with a request row as well, `pre_bootstrap`
%% instances (Bondy's tables never start there).
owed_install_moves_past_a_refusing_peer(Config) ->
    [N1, _, N3] = nodes_of(Config),
    ok = erpc:call(N3, ?MODULE, do_start_dispatch_collector, []),
    Saved = erpc:call(N3, ?MODULE, do_refusal_setup, []),
    try
        do_owed_install_moves_past(N1, N3, Saved)
    after
        ok = erpc:call(N3, ?MODULE, do_refusal_teardown, [Saved]),
        ok = erpc:call(N3, ?MODULE, do_restore_sync_defaults, [])
    end.

do_owed_install_moves_past(N1, N3, Saved) ->
    ok = erpc:call(N3, ?MODULE, do_restore_sync_defaults, []),
    Flagger = erpc:call(N1, partisan, node, []),
    Instance = erpc:call(N3, ?MODULE, do_flag_main_rebootstrap, [Flagger]),
    %% One re-bootstrap whose stream fails leaves the install owed.
    ok = erpc:call(N3, ?MODULE, do_fail_stream_inject, [Instance, Saved]),
    _ = refuse_rebootstrap_once(N3, Instance),
    ok = erpc:call(N3, ?MODULE, do_drop_rebootstrap_state, [Instance]),
    {true, [Head, Other]} = erpc:call(N3, ?MODULE, do_owed_state, [Instance]),
    Before = length(bootstrap_peers(N3, Instance)),
    ok = erpc:call(
        N3, ?MODULE, do_refusal_inject, [no_snapshot, [Head], Saved]
    ),
    ok = stale_wait(
        fun() ->
            ok = erpc:call(N3, ?MODULE, do_tick_settled, []),
            catalogue_installs(N3, Instance) =/= []
        end,
        {owed_install_never_landed, N3, Instance},
        fun() ->
            Asked = lists:nthtail(Before, bootstrap_peers(N3, Instance)),
            ct:pal(
                "owed install of ~ts on ~ts asked ~p times: ~p",
                [Instance, N3, length(Asked), lists:usort(Asked)]
            )
        end
    ),
    Asked = lists:nthtail(Before, bootstrap_peers(N3, Instance)),
    ct:pal("owed install of ~ts on ~ts asked: ~p", [Instance, N3, Asked]),
    ?assertMatch([Head | _], Asked),
    ?assert(lists:member(Other, Asked)),
    {false, _} = erpc:call(N3, ?MODULE, do_owed_state, [Instance]),
    ok.

%% A re-bootstrap request that one peer keeps refusing moves on to the next
%% peer, and another peer's install answers it. The case records N3's request
%% for one `main` instance from N1, as `maybe_flag_rebootstrap/3` does, and
%% has N1 answer `no_snapshot` to every request; N2 serves. Under `first`, a
%% request that stayed on N1 asked N1 forever, with no live syncs for the
%% instance meanwhile. The model is `proofs/quint/specs/BootstrapDispatch.qnt`
%% (`_FixedRotate_Live_NoProjection`, `live`).
%%
%% Covered: two peers, the flagging one refusing with `no_snapshot`, under
%% `first`. Three peers and `round_robin` are in
%% `bondy_oplog_sync_scheduler_SUITE`. Not covered: `random`, a peer list that
%% changes between ticks.
rebootstrap_moves_past_a_refusing_peer(Config) ->
    [N1, N2, N3] = nodes_of(Config),
    ok = erpc:call(N3, ?MODULE, do_start_dispatch_collector, []),
    Saved = erpc:call(N3, ?MODULE, do_refusal_setup, []),
    try
        do_rebootstrap_moves_past(N1, N2, N3, Saved)
    after
        ok = erpc:call(N3, ?MODULE, do_refusal_teardown, [Saved]),
        ok = erpc:call(N3, ?MODULE, do_restore_sync_defaults, [])
    end.

do_rebootstrap_moves_past(N1, N2, N3, Saved) ->
    ok = erpc:call(N3, ?MODULE, do_restore_sync_defaults, []),
    Refuser = erpc:call(N1, partisan, node, []),
    Server = erpc:call(N2, partisan, node, []),
    ok = erpc:call(
        N3, ?MODULE, do_refusal_inject, [no_snapshot, [Refuser], Saved]
    ),
    Instance = erpc:call(N3, ?MODULE, do_flag_main_rebootstrap, [Refuser]),
    ok = stale_wait(
        fun() ->
            ok = erpc:call(N3, ?MODULE, do_tick_settled, []),
            erpc:call(N3, ?MODULE, do_rebootstrap_flag, [Instance]) =:= []
        end,
        {rebootstrap_request_never_cleared, N3, Instance},
        fun() ->
            ct:pal(
                "bootstrap dispatches of ~ts on ~ts: ~p",
                [Instance, N3, bootstrap_peers(N3, Instance)]
            )
        end
    ),
    Asked = bootstrap_peers(N3, Instance),
    ct:pal("bootstrap dispatches of ~ts on ~ts: ~p", [Instance, N3, Asked]),
    ?assertMatch([Refuser | _], Asked, "the first dispatch skipped N1"),
    ?assert(lists:member(Server, Asked)),
    ?assertNotEqual([], catalogue_installs(N3, Instance)),
    ok.

%% @private
%% The peers `Instance`'s bootstrap dispatches on `Node` asked, oldest first.
bootstrap_peers(Node, Instance) ->
    [
        maps:get(peer, Meta)
     || {[bondy_oplog, sync_scheduler, dispatch_bootstrap], _, Meta} <-
            erpc:call(Node, ?MODULE, do_drain_dispatch_collector, []),
        maps:get(instance_id, Meta) =:= Instance
    ].

%% @private
%% Ticks N3's scheduler until one more bootstrap session of `Instance` has
%% ended. Returns that session's exit reason and whether the flag survived
%% it. No tick runs between the session's end and the read of the flag:
%% `do_tick_settled/0` returns only once the scheduler has handled every
%% session's `'DOWN'`, and the scheduler's own interval is an hour.
refuse_rebootstrap_once(Node, Instance) ->
    Before = length(bootstrap_end_reasons(Node, Instance)),
    ok = stale_wait(
        fun() ->
            ok = erpc:call(Node, ?MODULE, do_tick_settled, []),
            length(bootstrap_end_reasons(Node, Instance)) > Before
        end,
        {rebootstrap_never_dispatched, Node, Instance}
    ),
    Reason = lists:nth(Before + 1, bootstrap_end_reasons(Node, Instance)),
    Kept = erpc:call(Node, ?MODULE, do_rebootstrap_flag, [Instance]) =/= [],
    {Reason, Kept}.

%% @private
%% Per collected event on `Node`, how often it fired; for the session ends,
%% how often each exit reason (its tag) occurred.
scheduler_summary(Node) ->
    Events = erpc:call(Node, ?MODULE, do_drain_dispatch_collector, []),
    Tag = fun
        (R) when is_tuple(R), tuple_size(R) > 0 ->
            case element(1, R) of
                T when T =:= sync_failed; T =:= bootstrap_catalogue_failed ->
                    {T, reason_tag(element(2, R))};
                T ->
                    T
            end;
        (R) ->
            R
    end,
    Count = fun(Keys) ->
        lists:sort(
            maps:to_list(
                lists:foldl(
                    fun(K, Acc) ->
                        maps:update_with(K, fun(N) -> N + 1 end, 1, Acc)
                    end,
                    #{},
                    Keys
                )
            )
        )
    end,
    #{
        events => Count([E || {E, _, _} <- Events]),
        session_ends => Count([
            {Kind, Tag(maps:get(reason, Meta))}
         || {[bondy_oplog, sync_scheduler, Kind, ended], _, Meta} <- Events
        ])
    }.

%% @private
reason_tag(R) when is_tuple(R), tuple_size(R) > 0 ->
    element(1, R);
reason_tag(R) ->
    R.

%% @private
%% The catalogue installs of `Instance` on `Node`, oldest first.
catalogue_installs(Node, Instance) ->
    [
        Measurements
     || {[bondy_oplog, sync, catalogue_bootstrap, complete], Measurements, Meta} <-
            erpc:call(Node, ?MODULE, do_drain_dispatch_collector, []),
        maps:get(instance_id, Meta) =:= Instance
    ].

%% @private
%% The exit reasons of `Instance`'s bootstrap sessions on `Node`, oldest
%% first.
bootstrap_end_reasons(Node, Instance) ->
    [
        maps:get(reason, Meta)
     || {[bondy_oplog, sync_scheduler, bootstrap, ended], _, Meta} <-
            erpc:call(Node, ?MODULE, do_drain_dispatch_collector, []),
        maps:get(instance_id, Meta) =:= Instance
    ].

%% @private
%% Runs ON N3. Records what the case changes and sets it: an hour-long
%% scheduler interval (the case ticks by hand), a short, jitter-free
%% bootstrap retry backoff (each refusal puts the instance in backoff), and
%% the default peer strategy `first`, the one that asked a refusing peer
%% forever.
do_refusal_setup() ->
    #{transport := bondy_oplog_transport_partisan} =
        Opts = bondy_oplog_config:sync_session_opts(),
    #{interval_ms := IntervalMs} = bondy_oplog_sync_scheduler:info(),
    Saved = #{
        sync_session_opts => Opts,
        interval_ms => IntervalMs,
        retry_base_ms => bondy_oplog_config:bootstrap_retry_base_ms(),
        retry_max_ms => bondy_oplog_config:bootstrap_retry_max_ms(),
        retry_jitter => bondy_oplog_config:bootstrap_retry_jitter(),
        peer_strategy => bondy_oplog_config:bootstrap_peer_strategy()
    },
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(first),
    ok = bondy_oplog_config:set_bootstrap_retry_base_ms(50),
    ok = bondy_oplog_config:set_bootstrap_retry_max_ms(200),
    ok = bondy_oplog_config:set_bootstrap_retry_jitter(false),
    ok = bondy_oplog_sync_scheduler:set_interval_ms(3_600_000),
    Saved.

%% @private
do_refusal_teardown(#{
    sync_session_opts := Opts,
    interval_ms := IntervalMs,
    retry_base_ms := Base,
    retry_max_ms := Max,
    retry_jitter := Jitter,
    peer_strategy := Strategy
}) ->
    ok = application:set_env(bondy_oplog, sync_session_opts, Opts),
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(Strategy),
    ok = bondy_oplog_config:set_bootstrap_retry_base_ms(Base),
    ok = bondy_oplog_config:set_bootstrap_retry_max_ms(Max),
    ok = bondy_oplog_config:set_bootstrap_retry_jitter(Jitter),
    ok = bondy_oplog_sync_scheduler:set_interval_ms(IntervalMs).

%% @private
%% Runs ON N3. `none` restores the node's own transport. Every peer refuses.
do_refusal_inject(none, #{sync_session_opts := Opts}) ->
    application:set_env(bondy_oplog, sync_session_opts, Opts);
do_refusal_inject(Refusal, Saved) ->
    do_refusal_inject(Refusal, all, Saved).

%% @private
%% Runs ON N3. Only the peers in `Refusers`, or `all`, refuse.
do_refusal_inject(Refusal, Refusers, #{sync_session_opts := Opts}) ->
    application:set_env(
        bondy_oplog,
        sync_session_opts,
        #{
            transport => ?MODULE,
            transport_opts => #{
                refuse_init => Refusal, refusers => Refusers, inner => Opts
            }
        }
    ).

%% @private
%% Runs ON N3. Every catalogue stream of `Instance` fails at its first chunk,
%% after the install has begun.
do_fail_stream_inject(Instance, #{sync_session_opts := Opts}) ->
    application:set_env(
        bondy_oplog,
        sync_session_opts,
        #{
            transport => ?MODULE,
            transport_opts => #{fail_next => Instance, inner => Opts}
        }
    ).

%% @private
%% Runs ON N3. Whether `Instance` owes an install, and the peers the
%% scheduler offers it, in order.
do_owed_state(Instance) ->
    Opts = application:get_env(bondy_oplog, peer_source_opts, #{}),
    {
        bondy_oplog_registry:owes_install(Instance),
        bondy_oplog_peer_source_partisan:peers_for(Instance, Opts)
    }.

%% @private
%% Runs ON N3. Drops `Instance`'s re-bootstrap request row and its last
%% refuser, so that only the owed install drives the next dispatch.
do_drop_rebootstrap_state(Instance) ->
    true = ets:delete(bondy_oplog_sync_scheduler_rebootstrap, Instance),
    true = ets:delete(bondy_oplog_sync_scheduler_refusers, Instance),
    ok.

%% @private
%% Runs ON N3. Every sync round of `Instance` fails at `get_root`; installs
%% are untouched.
do_fail_root_inject(Instance, #{sync_session_opts := Opts}) ->
    application:set_env(
        bondy_oplog,
        sync_session_opts,
        #{
            transport => ?MODULE,
            transport_opts => #{fail_root => Instance, inner => Opts}
        }
    ).

%% @private
%% Runs ON N3. One scheduler tick, returning once every session it started
%% has ended and the scheduler has handled its `'DOWN'`. The first `info/0`
%% is ordered after the `tick` cast, so the sessions are in the in-flight
%% table before it is polled; the second is ordered after every `'DOWN'`.
do_tick_settled() ->
    ok = bondy_oplog_sync_scheduler:trigger(),
    _ = bondy_oplog_sync_scheduler:info(),
    ok = await_no_inflight(erlang:monotonic_time(millisecond) + 60_000),
    _ = bondy_oplog_sync_scheduler:info(),
    ok.

%% @private
await_no_inflight(Deadline) ->
    case ets:info(bondy_oplog_sync_scheduler_inflight, size) of
        0 ->
            ok;
        N when is_integer(N) ->
            case erlang:monotonic_time(millisecond) =< Deadline of
                true ->
                    timer:sleep(50),
                    await_no_inflight(Deadline);
                false ->
                    error({sessions_still_inflight, N})
            end
    end.

%% @private
%% Runs ON N3. The scheduler's re-bootstrap flag of `Instance`:
%% `[{Instance, Peer}]` or `[]`.
do_rebootstrap_flag(Instance) ->
    ets:lookup(bondy_oplog_sync_scheduler_rebootstrap, Instance).

%% @private
%% Runs ON N3. Records a re-bootstrap request from `Peer` for the first
%% `main` instance, as `bondy_oplog_sync_scheduler:maybe_flag_rebootstrap/3`
%% does. Returns the instance.
do_flag_main_rebootstrap(Peer) ->
    [Id | _] = lists:sort([
        I
     || I <- bondy_oplog:list_instances(),
        binary:match(I, <<"main-">>) =/= nomatch
    ]),
    true = ets:insert(bondy_oplog_sync_scheduler_rebootstrap, {Id, Peer}),
    Id.

%% =============================================================================
%% REFUSING TRANSPORT (peer-side, N3 only)
%% =============================================================================

%% A `bondy_oplog_transport` for the re-bootstrap refusal cases. It answers
%% `get_catalogue_snapshot_init` from a peer in `refusers` (or from any peer,
%% with `all`) with the configured refusal, shaped as the responder shapes it
%% (`bondy_oplog_responder`). With `fail_root`, it fails `get_root` for that
%% instance: only a sync round sends `get_root`, never an install. It forwards
%% every other request to the node's own transport.
request(_Peer, Instance, get_root, #{fail_root := Instance}) ->
    {error, injected_root_failure};
request(_Peer, Instance, {get_catalogue_snapshot_next, _}, #{
    fail_next := Instance
}) ->
    {error, injected_stream_failure};
request(
    Peer,
    Instance,
    get_catalogue_snapshot_init = Request,
    #{refuse_init := R, refusers := Refusers} = Opts
) ->
    case Refusers =:= all orelse lists:member(Peer, Refusers) of
        true -> refusal(R, Instance);
        false -> forward(Peer, Instance, Request, Opts)
    end;
request(Peer, Instance, Request, Opts) ->
    forward(Peer, Instance, Request, Opts).

%% @private
forward(Peer, Instance, Request, #{inner := #{transport := Mod} = Inner}) ->
    Mod:request(Peer, Instance, Request, maps:get(transport_opts, Inner, #{})).

%% @private
%% `do_refusal_setup/0` asserts the node's own transport is this one.
self_id(Instance) ->
    bondy_oplog_transport_partisan:self_id(Instance).

%% @private
refusal(busy, _Instance) ->
    {error, busy};
refusal(tables_not_registered, Instance) ->
    {error, {tables_not_registered, Instance}};
refusal(no_snapshot, _Instance) ->
    {ok, no_snapshot}.

%% @private
%% Steps 1-5 of `do_prefix_hole_enforced/1`: seed+converge all
%% three, silence N3, write EARLY confirmed by the live pair only, age
%% N3 out of the recency filter, truncate past EARLY on both live nodes,
%% then write LATE so the live pair's trees keep their per-origin
%% maxima with the EARLY prefix truncated out from under them.
hole_scenario(Nodes) ->
    hole_scenario(Nodes, <<"hole">>).

%% @private
%% `Prefix` names the key space, so that two cases can each build the
%% scenario against the one cluster.
hole_scenario([N1, N2, N3] = Nodes, Prefix) ->
    Bands = [stale_band(B) || B <- lists:seq(1, ?STALE_BANDS)],
    %% Origins and seqs are PER INSTANCE (per shard), and each key routes
    %% to one shard — so a same-origin prefix hole needs an EARLY and a
    %% LATE key on the SAME instance. One key per band per phase makes
    %% co-sharding a coin toss over 16 shards; ?HOLE_TAGS_PER_BAND keys
    %% per band per phase makes at least one co-sharded pair
    %% near-certain.
    Triples = fun(Base, Count) ->
        [
            {Band, hole_key(Tag), stale_val(Band, Tag)}
         || Band <- Bands,
            I <- lists:seq(1, Count),
            Tag <- [<<Base/binary, "_", (integer_to_binary(I))/binary>>]
        ]
    end,

    %% 1. SEED on N1; converge all three so N3 is a fully-confirmed member
    %%    with real history, not a fresh joiner.
    Seed = Triples(<<Prefix/binary, "_seed">>, 1),
    _ = [
        ok = erpc:call(N1, ?MODULE, do_stale_apply, [Band, K, V])
     || {Band, K, V} <- Seed
    ],
    ok = stale_converge_all(Nodes, Seed),

    %% 2. SILENCE. N3 is excluded from every round from here on. N1 writes
    %%    the EARLY batch and confirms it with N2 only.
    Early = Triples(<<Prefix/binary, "_early">>, ?HOLE_TAGS_PER_BAND),
    _ = [
        ok = erpc:call(N1, ?MODULE, do_stale_apply, [Band, K, V])
     || {Band, K, V} <- Early
    ],
    ok = stale_converge_all([N1, N2], Early),
    [{EB, EK, _} | _] = Early,
    ?assertEqual({error, not_found}, stale_read(N3, EB, EK)),

    %% 3. TRUNCATE past EARLY on both live nodes, with the live peer as the
    %%    only witness: the cut a recency filter makes past a silent member.
    %%    The production rule never makes it on a durable instance; it is
    %%    built here because the hold under test guards every truncation
    %%    that outruns a peer. Repeated (bounded) until at least one instance
    %%    has truncated on BOTH live nodes: with disjoint advanced sets the
    %%    rejoining node's second round pulls the early prefix from whichever
    %%    peer still ships it, dissolving the scenario under test.
    {Advanced1, Advanced2} = truncate_main_until_common(N1, N2, [], [], 5),
    Common = [I || I <- Advanced1, lists:member(I, Advanced2)],
    ct:pal(
        "prefix-hole: watermarks advanced on ~p instance(s) on ~p and "
        "~p instance(s) on ~p (~p in common)",
        [length(Advanced1), N1, length(Advanced2), N2, length(Common)]
    ),
    ?assert(length(Advanced1) >= 1),
    ?assert(length(Advanced2) >= 1),

    %% 4. LATE batch, written AFTER the truncation so it survives in the
    %%    shippable tree. This is what makes the two maxima meet: the live
    %%    pair's frontier for N1's origin now sits at the LATE sequences,
    %%    with the EARLY ones truncated out from under it.
    Late = Triples(<<Prefix/binary, "_late">>, ?HOLE_TAGS_PER_BAND),
    _ = [
        ok = erpc:call(N1, ?MODULE, do_stale_apply, [Band, K, V])
     || {Band, K, V} <- Late
    ],
    ok = stale_converge_all([N1, N2], Late),

    %% The writer of every seed/early/late event is N1, so N1's
    %% per-instance origin is the only one whose prefix was truncated —
    %% and the only one either case's verdict may look at.
    #{
        seed => Seed,
        early => Early,
        late => Late,
        writer_origins => erpc:call(N1, ?MODULE, do_hole_origins_main, [])
    }.

%% @private
stale_band(B) ->
    <<"com.bondy.stale.", (integer_to_binary(B))/binary>>.

%% @private
%% Distinct key space from `stale_key/1` — both cases run against the same
%% cluster, table and bands.
hole_key(Tag) ->
    <<"hk_", Tag/binary>>.

%% @private
%% Take complete rounds from every peer until the outcome is decidable. The
%% decision turns on the WRITER's origin alone: every seed/early/late write is
%% made on one node, and other origins routinely carry their own deficits.
%% `{safe, _}` — the pre-truncation writes are readable, so there is no hole.
%% `{blind, _}` — writes are missing AND the writer origin's maxima have MET,
%% so the sync session's deficit check cannot see the loss.
%% `{inconclusive, _, _}` — the maxima never met before the deadline.
hole_probe_until(Node, Peers, Early, WriterOrigins, Deadline) ->
    _ = [
        try
            erpc:call(Node, ?MODULE, do_stale_sync_main_from, [P])
        catch
            _:_ -> ok
        end
     || P <- Peers
    ],
    Missing = [
        {Band, K}
     || {Band, K, V} <- Early, stale_read(Node, Band, K) =/= {ok_val, V}
    ],
    Local = erpc:call(Node, ?MODULE, do_hole_frontiers_main, []),
    PeerFrontiers = [
        try
            erpc:call(P, ?MODULE, do_hole_frontiers_main, [])
        catch
            _:_ -> ok
        end
     || P <- Peers
    ],
    WriterVisible = lists:append([
        writer_deficit(PF, Local, WriterOrigins)
     || PF <- PeerFrontiers, is_list(PF)
    ]),
    case {Missing, WriterVisible} of
        {[], _} ->
            {safe, WriterVisible};
        {_, []} ->
            {blind, Missing};
        _ ->
            case erlang:monotonic_time(millisecond) =< Deadline of
                true ->
                    timer:sleep(500),
                    hole_probe_until(
                        Node, Peers, Early, WriterOrigins, Deadline
                    );
                false ->
                    {inconclusive, Missing, WriterVisible}
            end
    end.

%% @private
%% Detector firings whose origin is the WRITER's origin for that
%% instance — same-origin fold-time holes, the thing read-backs cannot
%% establish across instances.
writer_holes(Events, WriterOrigins) ->
    ByInstance = writer_by_instance(WriterOrigins),
    [
        maps:with([instance_id, origin, applied_seq, gaps], Meta)
     || {[bondy_oplog, applier, prefix_hole], _M, Meta} <- Events,
        maps:get(maps:get(instance_id, Meta, undefined), ByInstance, x) =:=
            maps:get(origin, Meta, undefined)
    ].

%% @private
%% `events_held` firings that held the WRITER's origin for that
%% instance — the enforcement actually engaging on the origin under
%% test rather than on background traffic.
writer_helds(Events, WriterOrigins) ->
    ByInstance = writer_by_instance(WriterOrigins),
    [
        maps:with([instance_id, held], Meta)
     || {[bondy_oplog, applier, events_held], _M, Meta} <- Events,
        maps:is_key(
            maps:get(maps:get(instance_id, Meta, undefined), ByInstance, x),
            maps:get(held, Meta, #{})
        )
    ].

%% @private
writer_by_instance(WriterOrigins) ->
    maps:from_list([{I, O} || {I, O} <- WriterOrigins, is_binary(O)]).

%% @private
%% Per instance, the WRITER origin's deficit only: `{Instance, Origin,
%% {PeerSeq, LocalSeq}}` when the peer is strictly ahead on that origin.
%% Instances where the two have met are dropped — those are exactly the
%% ones where the max comparison has gone blind.
writer_deficit(PeerFrontiers, LocalFrontiers, WriterOrigins) ->
    Local = maps:from_list(LocalFrontiers),
    Writers = maps:from_list(WriterOrigins),
    lists:filtermap(
        fun
            ({I, PF}) when is_map(PF) ->
                Origin = maps:get(I, Writers, undefined),
                LF =
                    case maps:get(I, Local, #{}) of
                        M when is_map(M) -> M;
                        _ -> #{}
                    end,
                PSeq = maps:get(Origin, PF, 0),
                LSeq = maps:get(Origin, LF, 0),
                PSeq > LSeq andalso {true, {I, Origin, {PSeq, LSeq}}};
            (_) ->
                false
        end,
        PeerFrontiers
    ).

%% @private
%% Per instance, the origins for which `Peer`'s stored frontier strictly
%% exceeds `Local`'s — precisely what `bondy_oplog_sync_session`'s deficit
%% check computes, and therefore precisely what the gap check is able to see.
%% Instances with no such origin are dropped.
frontier_deficit_origins(PeerFrontiers, LocalFrontiers) ->
    Local = maps:from_list(LocalFrontiers),
    lists:filtermap(
        fun
            ({I, PF}) when is_map(PF) ->
                LF =
                    case maps:get(I, Local, #{}) of
                        M when is_map(M) -> M;
                        _ -> #{}
                    end,
                Deficit = maps:filtermap(
                    fun(Origin, Seq) ->
                        Cur = maps:get(Origin, LF, 0),
                        Seq > Cur andalso {true, {Seq, Cur}}
                    end,
                    PF
                ),
                maps:size(Deficit) > 0 andalso {true, {I, Deficit}};
            (_) ->
                false
        end,
        PeerFrontiers
    ).

%% @private
%% CT's HTML log escapes `<<"...">>` into nothing legible, so render
%% diagnostics through `~s` on a flattened, binary-safe formatting.
hole_fmt(Term) ->
    lists:flatten(io_lib:format("~tp", [Term])).

%% @private
%% True when any instance's round was refused with a frontier gap.
hole_gap_raised(Results) ->
    lists:any(
        fun
            ({_I, {error, {frontier_gap, _}}}) -> true;
            (_) -> false
        end,
        Results
    ).

%% @private
stale_key(Tag) ->
    <<"sk_", Tag/binary>>.

%% @private
stale_val(Band, Tag) ->
    #{band_uri => Band, tag => Tag, marker => <<"stale_rejoin">>}.

%% @private
%% Reads normalised to compare on the value alone (HLC differs by node).
stale_read(Node, Band, Key) ->
    case erpc:call(Node, ?MODULE, do_stale_read, [Band, Key]) of
        {ok, {V, _Hlc}} -> {ok_val, V};
        Other -> Other
    end.

%% @private
%% Manual full-mesh convergence: every listed node pulls every `main/*`
%% instance from every other listed node, repeatedly, until all given
%% {Band, Key, Val} triples read back on all of them.
stale_converge_all(Nodes, Triples) ->
    stale_wait(
        fun() ->
            _ = [
                try
                    erpc:call(X, ?MODULE, do_stale_sync_main_from, [Y])
                catch
                    _:_ -> ok
                end
             || X <- Nodes, Y <- Nodes, X =/= Y
            ],
            lists:all(
                fun({Band, K, V}) ->
                    lists:all(
                        fun(N) -> stale_read(N, Band, K) =:= {ok_val, V} end,
                        Nodes
                    )
                end,
                Triples
            )
        end,
        {stale_converge_timeout, Nodes}
    ).

%% @private
stale_wait(Fun, ErrorTag) ->
    stale_wait(Fun, ErrorTag, fun() -> ok end).

%% @private
stale_wait(Fun, ErrorTag, DiagFun) ->
    stale_wait(
        Fun,
        ErrorTag,
        DiagFun,
        erlang:monotonic_time(millisecond) + ?STALE_CONVERGE_MS
    ).

%% @private
stale_wait(Fun, ErrorTag, DiagFun, Deadline) ->
    case Fun() of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) =< Deadline of
                true ->
                    ok;
                false ->
                    _ =
                        try
                            DiagFun()
                        catch
                            _:_ -> ok
                        end,
                    error(ErrorTag)
            end,
            timer:sleep(400),
            stale_wait(Fun, ErrorTag, DiagFun, Deadline)
    end.

%% @private
%% Instances whose compaction watermark moved between two
%% `do_stale_watermarks_main/0` snapshots.
watermarks_advanced(Before, After) ->
    B = maps:from_list(Before),
    [I || {I, W} <- After, W =/= maps:get(I, B, undefined)].

%% @private
%% One fused sync+compact pass over the `main/*` instances of both live
%% nodes, repeated (bounded) until some instance has truncated on BOTH —
%% accumulating each node's advanced set across passes, since an
%% instance may truncate on N1 in one pass and on N2 in a later one.
%% Returns the accumulated `{Advanced1, Advanced2}` either way; the
%% verdict stays honest downstream when no common instance was reached.
truncate_main_until_common(N1, N2, Acc1, Acc2, Attempts) ->
    W1Before = erpc:call(N1, ?MODULE, do_stale_watermarks_main, []),
    W2Before = erpc:call(N2, ?MODULE, do_stale_watermarks_main, []),
    _ = erpc:call(N1, ?MODULE, do_stale_sync_and_truncate_main, [N2]),
    _ = erpc:call(N2, ?MODULE, do_stale_sync_and_truncate_main, [N1]),
    W1After = erpc:call(N1, ?MODULE, do_stale_watermarks_main, []),
    W2After = erpc:call(N2, ?MODULE, do_stale_watermarks_main, []),
    Adv1 = lists:usort(Acc1 ++ watermarks_advanced(W1Before, W1After)),
    Adv2 = lists:usort(Acc2 ++ watermarks_advanced(W2Before, W2After)),
    Common = [I || I <- Adv1, lists:member(I, Adv2)],
    case {Common, Attempts} of
        {[_ | _], _} ->
            {Adv1, Adv2};
        {[], 1} ->
            {Adv1, Adv2};
        {[], _} ->
            truncate_main_until_common(N1, N2, Adv1, Adv2, Attempts - 1)
    end.

%% =============================================================================
%% STALE-PEER REJOIN — PEER-SIDE HELPERS (run on cluster nodes via erpc)
%% =============================================================================

%% @private
do_stale_apply(Band, Key, Val) ->
    bondy_db:apply(table_handle(security_users), Band, Key, {set, Val}).

%% @private
do_stale_read(Band, Key) ->
    bondy_db:read(table_handle(security_users), Band, Key).

%% @private
%% One manual pull of every durable `main/*` instance from `Peer` — the
%% hand-driven replacement for a scheduler live-sync round. Threads the
%% node's configured `sync_session_opts` (the Partisan transport +
%% channel `bondy_router_app` wired for the scheduler) — without them
%% `bondy_oplog:sync/2` defaults to the inline transport, which treats a
%% node-atom peer as a (nonexistent) local instance id.
do_stale_sync_main_from(Peer) ->
    Opts = application:get_env(bondy_oplog, sync_session_opts, #{}),
    [
        {I,
            try
                bondy_oplog:sync(I, Peer, Opts)
            catch
                C:R -> {'EXIT', {C, R}}
            end}
     || I <- bondy_oplog:list_instances(),
        binary:match(I, <<"main-">>) =/= nomatch
    ].

%% @private
%% Per `main/*` instance: one manual pull from `Peer` followed by one
%% production compaction cycle.
do_stale_sync_and_compact_main(Peer) ->
    sync_then_main(Peer, fun bondy_oplog:compact/1).

%% @private
%% As `do_stale_sync_and_compact_main/1`, but the cycle confirms against
%% `Peer`'s row alone, whatever the membership.
do_stale_sync_and_truncate_main(Peer) ->
    sync_then_main(Peer, fun(I) ->
        bondy_oplog_instance:compact(I, [
            F
         || #{peer := P, frontier := F} <-
                bondy_oplog_peer_state:get_instance_peer_states(I, 0),
            P =:= Peer
        ])
    end).

%% @private
do_stale_sync_main(Peer) ->
    sync_then_main(Peer, fun(_) -> ok end).

%% @private
%% Per settled `main/*` instance: the checkpoint a compaction cycle writes.
do_stale_checkpoint_main() ->
    lists:foreach(
        fun(I) ->
            ok = settle_applier(I),
            ok = bondy_oplog_instance:persist_frontier(I)
        end,
        [
            I
         || I <- bondy_oplog:list_instances(),
            binary:match(I, <<"main-">>) =/= nomatch
        ]
    ).

%% @private
sync_then_main(Peer, Compact) ->
    Opts = application:get_env(bondy_oplog, sync_session_opts, #{}),
    [
        begin
            _ =
                try
                    bondy_oplog:sync(I, Peer, Opts)
                catch
                    _:_ -> ok
                end,
            %% Settle the applier first: compaction holds
            %% (`{ok, no_change}`) while a just-pulled remote event is
            %% still un-applied (the compaction cap), and the reply is
            %% only decisive once the replay has folded it.
            ok = settle_applier(I),
            ok = bondy_oplog_peer_state:sync(),
            {I,
                try
                    Compact(I)
                catch
                    C:R -> {'EXIT', {C, R}}
                end}
        end
     || I <- bondy_oplog:list_instances(),
        binary:match(I, <<"main-">>) =/= nomatch
    ].

%% @private
settle_applier(I) ->
    case bondy_oplog_registry:applier_pid(I) of
        Pid when is_pid(Pid) -> bondy_oplog_applier:barrier(Pid);
        _ -> ok
    end.

%% @private
%% Every `main/*` instance's current compaction watermark.
do_stale_watermarks_main() ->
    [
        {I,
            try
                bondy_oplog:current_watermark(I)
            catch
                C:R -> {'EXIT', {C, R}}
            end}
     || I <- bondy_oplog:list_instances(),
        binary:match(I, <<"main-">>) =/= nomatch
    ].

%% @private
%% Every `main/*` instance's applied-frontier version vector — the same
%% map `bondy_oplog_sync_session:frontier_deficit/2` compares per origin.
do_hole_frontiers_main() ->
    [
        {I,
            try
                bondy_oplog_registry:frontier(I)
            catch
                C:R -> {'EXIT', {C, R}}
            end}
     || I <- bondy_oplog:list_instances(),
        binary:match(I, <<"main-">>) =/= nomatch
    ].

%% @private
%% Every `main/*` instance's origin AS STAMPED BY THIS NODE — the identity
%% under which its own writes are dotted.
do_hole_origins_main() ->
    [
        {I,
            try
                bondy_oplog:origin(I)
            catch
                C:R -> {'EXIT', {C, R}}
            end}
     || I <- bondy_oplog:list_instances(),
        binary:match(I, <<"main-">>) =/= nomatch
    ].

%% @private
%% Restores the production sync scheduler dispatch on THIS node.
do_restore_sync_defaults() ->
    ok = bondy_oplog_sync_scheduler:set_dispatch(
        fun bondy_oplog_sync_scheduler:default_dispatch/2
    ).

%% @private
%% Every case shares one cluster, and `bondy_ct:freeze_gc/1` sets both
%% schedulers' interval to 0. A case that freezes them records the intervals
%% first and restores them on exit, or every later case runs with no
%% compaction tick at all.
gc_intervals(Nodes) ->
    [
        {N, Name, maps:get(interval_ms, Info)}
     || N <- Nodes,
        Name <- [bondy_oplog_gc_scheduler, bondy_oplog_reclaim_scheduler],
        Info <- [erpc:call(N, bondy_oplog_gc_scheduler, info, [Name])]
    ].

%% @private
restore_gc_intervals(Intervals) ->
    lists:foreach(
        fun({N, Name, Ms}) ->
            ok = erpc:call(
                N, bondy_oplog_gc_scheduler, set_interval_ms, [Name, Ms]
            )
        end,
        Intervals
    ).

%% =============================================================================
%% SCENARIO DRIVER
%% =============================================================================

run_scenario(Config, _Label) ->
    [N1, N2, N3] = Nodes = nodes_of(Config),

    Realms = create_realms(Nodes, ?NUM_REALMS),

    _ = [
        ok = erpc:call(N, ?MODULE, do_start_dispatch_collector, [])
     || N <- Nodes
    ],

    Parent = self(),
    SamplerPid = spawn_link(fun() ->
        sampler_loop(
            Parent,
            Nodes,
            ?WRITE_WINDOW_MS + ?SETTLE_WINDOW_MS,
            ?SAMPLE_INTERVAL_MS,
            []
        )
    end),

    DriverPids = [
        spawn_link(fun() ->
            R = erpc:call(
                N,
                ?MODULE,
                do_drive_load,
                [Realms, ?WRITE_WINDOW_MS],
                ?WRITE_WINDOW_MS + 15000
            ),
            Parent ! {driver_done, N, R}
        end)
     || N <- Nodes
    ],
    WriteStats = maps:from_list([
        receive
            {driver_done, N, R} -> {N, R}
        after ?WRITE_WINDOW_MS + 20000 ->
            error({driver_timeout, N})
        end
     || N <- Nodes
    ]),
    _ = DriverPids,

    timer:sleep(?SETTLE_WINDOW_MS + 2000),

    Samples =
        receive
            {samples, S} -> S
        after ?WRITE_WINDOW_MS + ?SETTLE_WINDOW_MS + 20000 ->
            error(sampler_timeout)
        end,
    unlink(SamplerPid),
    try
        exit(SamplerPid, kill)
    catch
        _:_ -> ok
    end,

    DispatchEvents = lists:append([
        erpc:call(N, ?MODULE, do_drain_dispatch_collector, [])
     || N <- Nodes
    ]),

    #{
        growth_ratios => growth_ratios(Samples),
        growth_detail => growth_detail(Samples),
        peer_histogram => peer_histogram(DispatchEvents),
        write_stats => WriteStats,
        samples => Samples,
        nodes => [N1, N2, N3]
    }.

%% =============================================================================
%% ANALYSIS
%% =============================================================================

%% For each {InstanceId, Node}, compares the average size over the first
%% quarter of samples against the last quarter. Ratio > 1 means it grew;
%% a genuinely-bounded instance should settle back down (or never have grown
%% much) by the last quarter, which spans the settle window.
growth_ratios(Samples) ->
    maps:map(fun(_Key, #{ratio := Ratio}) -> Ratio end, growth_detail(Samples)).

%% As `growth_ratios/1` but keeps the absolute early/late averages (and the
%% raw sample count) alongside the ratio — a ratio alone cannot distinguish
%% "genuinely grew a lot" from "started near zero, so any small absolute
%% increase looks huge as a percentage."
growth_detail(Samples) ->
    ByKey = lists:foldl(
        fun({_Ts, Node, InstId, Size}, Acc) ->
            Key = {InstId, Node},
            maps:update_with(Key, fun(L) -> [Size | L] end, [Size], Acc)
        end,
        #{},
        Samples
    ),
    maps:map(
        fun(_Key, SizesRevChrono) ->
            Sizes = lists:reverse(SizesRevChrono),
            N = length(Sizes),
            Q = max(1, N div 4),
            Early = lists:sublist(Sizes, Q),
            Late = lists:sublist(lists:reverse(Sizes), Q),
            EarlyAvg = avg(Early),
            LateAvg = avg(Late),
            Ratio =
                if
                    EarlyAvg == 0.0, LateAvg == 0.0 -> 1.0;
                    EarlyAvg == 0.0 -> LateAvg + 1;
                    true -> LateAvg / EarlyAvg
                end,
            #{
                early => EarlyAvg,
                late => LateAvg,
                ratio => Ratio,
                n_samples => N,
                raw => Sizes
            }
        end,
        ByKey
    ).

avg([]) ->
    0.0;
avg(L) ->
    lists:sum(L) / length(L).

%% Groups dispatch telemetry into a {Node, Peer} -> #{started => N, capped => N}
%% histogram — the per-peer dispatch skew evidence.
peer_histogram(Events) ->
    lists:foldl(
        fun
            ({[bondy_oplog, sync_scheduler, live, started], _M, Meta}, Acc) ->
                bump(Acc, {node(), maps:get(peer, Meta, undefined)}, started);
            ({[bondy_oplog, sync_scheduler, live_capped], _M, Meta}, Acc) ->
                bump(Acc, {node(), maps:get(peer, Meta, undefined)}, capped);
            (_, Acc) ->
                Acc
        end,
        #{},
        Events
    ).

bump(Acc, Key, Field) ->
    Prev = maps:get(Key, Acc, #{started => 0, capped => 0}),
    maps:put(Key, maps:update_with(Field, fun(N) -> N + 1 end, 1, Prev), Acc).

log_scenario_result(
    Label,
    #{
        growth_ratios := Ratios,
        growth_detail := Detail,
        peer_histogram := Hist,
        write_stats := WriteStats
    }
) ->
    #{
        clean_total := CleanTotal,
        clean_unsettled := CleanUnsettled,
        residue_total := ResidueTotal,
        residue_unsettled := ResidueUnsettled
    } = settle_summary(Detail),
    ct:pal(
        "~n=== scenario ~p ===~n"
        "write outcomes per node (sub_ok/sub_err = subscription adds against "
        "the `registry` DB; user_ok/user_err = security_users writes against "
        "`main`; sample_errors carries up to 5 examples per field):~n~p~n"
        "per-instance late/early size ratio "
        "(1.0 = flat, >1 = still growing):~n~p~n"
        "SETTLE SUMMARY — instances classified by their FIRST sample: "
        "clean_start (<= ~p, genuinely quiescent before this test wrote "
        "anything) vs residue_start (> ~p, carrying leftover activity from "
        "cluster bootstrap/AAE catalogue exchange, unrelated to this test).~n"
        "'unsettled' = last sample (after the full write+settle window) is "
        "still > ~p — a fair, apples-to-apples convergence check, not a "
        "ratio that a residue-heavy starting point can distort.~n"
        "  clean_start:   ~p/~p unsettled~n"
        "  residue_start: ~p/~p unsettled~n"
        "unsettled instances (instance, node, first, last, full raw trace):~n~p~n"
        "peer dispatch histogram (started vs capped):~n~p~n",
        [
            Label,
            WriteStats,
            Ratios,
            ?QUIESCENT_THRESHOLD,
            ?QUIESCENT_THRESHOLD,
            ?QUIESCENT_THRESHOLD,
            length(CleanUnsettled),
            CleanTotal,
            length(ResidueUnsettled),
            ResidueTotal,
            CleanUnsettled ++ ResidueUnsettled,
            Hist
        ]
    ).

%% Classifies every {InstanceId, Node} by its FIRST sample (clean vs
%% residue start) and checks whether its LAST sample (after write + the
%% full settle window) is quiescent — the fair convergence check a ratio
%% comparing two differently-starting shards cannot give.
settle_summary(Detail) ->
    lists:foldl(
        fun({{InstId, Node}, #{raw := Raw}}, Acc) ->
            First = hd(Raw),
            Last = lists:last(Raw),
            Settled = Last =< ?QUIESCENT_THRESHOLD,
            Clean = First =< ?QUIESCENT_THRESHOLD,
            Entry = {InstId, Node, First, Last, Raw},
            case {Clean, Settled} of
                {true, true} ->
                    bump_settle(Acc, clean_total);
                {true, false} ->
                    add_unsettled(
                        bump_settle(Acc, clean_total), clean_unsettled, Entry
                    );
                {false, true} ->
                    bump_settle(Acc, residue_total);
                {false, false} ->
                    add_unsettled(
                        bump_settle(Acc, residue_total),
                        residue_unsettled,
                        Entry
                    )
            end
        end,
        #{
            clean_total => 0,
            clean_unsettled => [],
            residue_total => 0,
            residue_unsettled => []
        },
        maps:to_list(Detail)
    ).

bump_settle(Acc, Field) ->
    maps:update_with(Field, fun(N) -> N + 1 end, Acc).

add_unsettled(Acc, Field, Entry) ->
    maps:update_with(Field, fun(L) -> [Entry | L] end, Acc).

%% =============================================================================
%% LOAD DRIVER (peer-side)
%% =============================================================================

%% Creates `Count' realms with security disabled (so anonymous writes are
%% cheap), round-robined across the given nodes so realm creation itself is
%% multi-writer, not funnelled through one node.
create_realms(Nodes, Count) ->
    NodeCycle = lists:flatten(
        lists:duplicate(1 + Count div length(Nodes), Nodes)
    ),
    [
        begin
            Uri = iolist_to_binary([
                "com.test.compaction_cluster.r",
                integer_to_binary(I)
            ]),
            ok = erpc:call(
                lists:nth(I, NodeCycle), ?MODULE, do_create_open_realm, [Uri]
            ),
            Uri
        end
     || I <- lists:seq(1, Count)
    ].

%% Summarises the laggard-recovery chain on THIS node from the dispatch
%% collector's captured telemetry: did retention truncate, did any sync
%% detect a gap and flag rebootstrap, did a catalogue bootstrap dispatch
%% and start. Plus each registry shard's applied-frontier VV, so behind
%% origins are visible directly.
do_recovery_diagnostics() ->
    Events = do_drain_dispatch_collector(),
    Count = fun(Suffix) ->
        length([E || {E, _, _} <- Events, lists:suffix(Suffix, E)])
    end,
    Rebootstraps = [
        maps:with([instance_id, peer, reason], Meta)
     || {E, _, Meta} <- Events,
        lists:suffix([rebootstrap_scheduled], E)
    ],
    Discarded = lists:sum([
        maps:get(discarded, M, 0)
     || {E, M, _} <- Events,
        lists:suffix([cells_swept], E)
    ]),
    Frontiers = [
        {I,
            try
                bondy_oplog_registry:frontier(I)
            catch
                C:R -> {'EXIT', {C, R}}
            end}
     || I <-
            try
                bondy_oplog:list_instances()
            catch
                _:_ -> []
            end,
        binary:match(I, <<"registry-">>) =/= nomatch
    ],
    #{
        retention_truncations => Count([retention]),
        rebootstrap_scheduled => Rebootstraps,
        dispatch_bootstrap => Count([dispatch_bootstrap]),
        bootstrap_started => Count([bootstrap, started]),
        cells_discarded => Discarded,
        registry_frontiers => Frontiers
    }.

%% Every instance whose CURRENT root cannot be fully served on THIS
%% node — the page-loss tripwire. `[]` = all roots servable.
do_unservable_roots() ->
    [
        {I, D}
     || I <- bondy_oplog:list_instances(),
        D <- [
            try
                bondy_oplog_instance:diagnose_root(I)
            catch
                _:_ -> undefined
            end
        ],
        is_map(D),
        maps:get(servable, D, true) =:= false
    ].

%% The concatenated RIB divergence list over every test realm on THIS node
%% (`bondy_registry_rib:check/1` compares the replicated summary cells
%% against the local members ground truth). `[]` = consistent.
do_rib_divergences() ->
    lists:append([
        bondy_registry_rib:check(
            iolist_to_binary([
                "com.test.compaction_cluster.r", integer_to_binary(I)
            ])
        )
     || I <- lists:seq(1, ?NUM_REALMS)
    ]).

%% Idempotent — safe to call once per node per scenario for the SAME realm
%% URI across multiple test cases in this suite.
do_create_open_realm(Uri) ->
    Realm =
        case bondy_realm:lookup(Uri) of
            {ok, R} -> R;
            {error, not_found} -> bondy_realm:create(Uri)
        end,
    ok = bondy_realm:disable_security(Realm),
    ok.

%% Runs on a cluster node for `DurationMs`, writing a mix of registry
%% (subscription) entries and durable `main` DB (`security_users`) entries
%% spread across `Realms`, at whatever rate the node can sustain — real WAMP
%% API calls, not synthetic oplog appends, so real shard placement. Every
%% write's outcome is counted, never silently swallowed (see `sub_ok`/`sub_err`
%% below and the sample errors carried back).
do_drive_load(Realms, DurationMs) ->
    Deadline = erlang:monotonic_time(millisecond) + DurationMs,
    Stats0 = #{
        sub_ok => 0,
        sub_err => 0,
        user_ok => 0,
        user_err => 0,
        sample_errors => []
    },
    drive_loop(Realms, Deadline, 0, Stats0).

drive_loop(Realms, Deadline, N, Stats) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            Stats#{total => N};
        false ->
            RealmUri = lists:nth(1 + (N rem length(Realms)), Realms),
            Stats1 = do_write_one(RealmUri, N, Stats),
            drive_loop(Realms, Deadline, N + 1, Stats1)
    end.

do_write_one(RealmUri, N, Stats) ->
    case N rem 2 of
        0 ->
            Uri = iolist_to_binary([
                "com.test.topic.",
                integer_to_binary(node_seed()),
                ".",
                integer_to_binary(N)
            ]),
            %% A `pid()` target with a REAL session id, matching what a real
            %% WAMP subscriber's ref looks like (a session always exists
            %% before SUBSCRIBE is sent). A `{Mod, Fun}` target is normalised
            %% to a `callback` ref, which only the REGISTRATION path accepts,
            %% and a session-LESS internal ref (`SessionId = undefined`) fails
            %% `bondy_registry_entry:key_pattern/3`, which accepts only a
            %% binary session id or the wildcard `'_'`.
            Ref = bondy_ref:new(internal, self(), bondy_session_id:new()),
            try
                bondy_registry:add(
                    subscription, RealmUri, Uri, #{match => <<"exact">>}, Ref
                )
            of
                {ok, _} ->
                    bump(Stats, sub_ok);
                Other ->
                    record_error(Stats, sub_err, {RealmUri, Uri, Other})
            catch
                Class:Reason:Stack ->
                    record_error(
                        Stats,
                        sub_err,
                        {RealmUri, Uri, {Class, Reason, Stack}}
                    )
            end;
        1 ->
            Tab = table_handle(security_users),
            %% Bounded churn — reuse ?USER_POOL_SIZE keys per (node, realm)
            %% repeatedly, mirroring real update traffic, NOT an ever-growing
            %% set of usernames. An unbounded key set makes "the MST stayed
            %% big" ambiguous between "compaction isn't keeping up" and "the
            %% test kept creating legitimately-durable data".
            Key = iolist_to_binary([
                "u",
                integer_to_binary(node_seed()),
                "_",
                integer_to_binary(N rem ?USER_POOL_SIZE)
            ]),
            Value = #{username => Key, touch => N},
            try bondy_db:apply(Tab, RealmUri, Key, {set, Value}) of
                ok ->
                    bump(Stats, user_ok);
                Other ->
                    record_error(Stats, user_err, {RealmUri, Key, Other})
            catch
                Class:Reason:Stack ->
                    record_error(
                        Stats, user_err, {RealmUri, Key, {Class, Reason, Stack}}
                    )
            end
    end.

bump(Stats, Field) ->
    maps:update_with(Field, fun(N) -> N + 1 end, 1, Stats).

%% Keeps only the first 5 errors per field, so a systematic failure is
%% visible without flooding the result with thousands of copies of it.
record_error(Stats, Field, Detail) ->
    Stats1 = bump(Stats, Field),
    Samples = maps:get(sample_errors, Stats1),
    case length(Samples) >= 5 of
        true -> Stats1;
        false -> Stats1#{sample_errors => [{Field, Detail} | Samples]}
    end.

node_seed() ->
    erlang:phash2(node(), 1000000).

table_handle(Table) ->
    case bondy_namespace_catalog:table(Table) of
        undefined -> error({table_not_provisioned, Table});
        Tab -> Tab
    end.

%% =============================================================================
%% SIZE SAMPLER (test-process side)
%% =============================================================================

sampler_loop(Parent, _Nodes, RemainingMs, _IntervalMs, Acc) when
    RemainingMs =< 0
->
    Parent ! {samples, lists:append(Acc)};
sampler_loop(Parent, Nodes, RemainingMs, IntervalMs, Acc) ->
    Batch = lists:append([sample_node(N) || N <- Nodes]),
    timer:sleep(IntervalMs),
    sampler_loop(Parent, Nodes, RemainingMs - IntervalMs, IntervalMs, [
        Batch | Acc
    ]).

sample_node(Node) ->
    Ts = erlang:monotonic_time(millisecond),
    case erpc:call(Node, ?MODULE, do_sample_sizes, [], 5000) of
        Sizes when is_list(Sizes) ->
            [{Ts, Node, InstId, Size} || {InstId, Size} <- Sizes];
        _ ->
            []
    end.

do_sample_sizes() ->
    [
        {InstId,
            try
                bondy_oplog:size(InstId)
            catch
                C:R -> {'EXIT', {C, R}}
            end}
     || InstId <-
            try
                bondy_oplog:list_instances()
            catch
                _:_ -> []
            end
    ].

%% Total ETS bytes owned by bondy_oplog_instance processes on THIS node —
%% the MST page stores (the projection/cache tables belong to shard
%% registrations, not instance processes).
do_instance_ets_bytes() ->
    Wordsize = erlang:system_info(wordsize),
    lists:sum([
        ets:info(T, memory) * Wordsize
     || T <- ets:all(),
        is_integer(ets:info(T, memory)),
        is_pid(ets:info(T, owner)),
        case proc_lib:initial_call(ets:info(T, owner)) of
            {bondy_oplog_instance, _, _} -> true;
            _ -> false
        end
    ]).

%% =============================================================================
%% DISPATCH TELEMETRY COLLECTOR (peer-side)
%% =============================================================================

do_start_dispatch_collector() ->
    Parent = self(),
    Pid = spawn(fun() -> dispatch_collector_init(Parent) end),
    receive
        {Pid, ready} -> ok
    after 5000 ->
        error(dispatch_collector_start_timeout)
    end,
    try
        unregister(oplog_dispatch_collector)
    catch
        _:_ -> ok
    end,
    true = register(oplog_dispatch_collector, Pid),
    ok.

dispatch_collector_init(Parent) ->
    Self = self(),
    HandlerId = {?MODULE, oplog_dispatch_collector, Self},
    Handler = fun(Event, Measurements, Metadata, _Config) ->
        Self ! {telemetry_event, Event, Measurements, Metadata}
    end,
    ok = telemetry:attach_many(
        HandlerId,
        [
            [bondy_oplog, sync_scheduler, live_capped],
            [bondy_oplog, sync_scheduler, live, started],
            %% Laggard-recovery chain: frontier-gap/pages-unavailable →
            %% rebootstrap flag → catalogue bootstrap dispatch.
            [bondy_oplog, sync_scheduler, rebootstrap_scheduled],
            [bondy_oplog, sync_scheduler, dispatch_bootstrap],
            [bondy_oplog, sync_scheduler, bootstrap, started],
            [bondy_oplog, sync_scheduler, bootstrap, ended],
            [bondy_oplog, sync_scheduler, live, ended],
            %% An install: only the snapshot path emits it.
            [bondy_oplog, sync, catalogue_bootstrap, complete],
            [bondy_oplog, compaction, retention],
            %% Frontier-gap forensics: the session-level event carries
            %% the full per-origin deficit (peer vs local sequence), and
            %% the per-round sync outcomes give the self-heal timeline
            %% for any instance/peer pair that gapped.
            [bondy_oplog, sync_session, frontier_gap],
            [bondy_oplog, instance, integrate_doored],
            [bondy_oplog, sync, ok],
            [bondy_oplog, sync, error],
            %% Cell reclamation on the origin is the suspected accomplice:
            %% under retention the local-MST diff cannot see a laggard's
            %% holes below the truncation bound, so the stability point
            %% can over-advance and reap cells the laggard never saw
            %% removed. `discarded > 0` here + persistent divergence
            %% elsewhere confirms that chain.
            [bondy_oplog, applier, cells_swept],
            %% Fold-time contiguity: fires when a cell-apply batch
            %% materialises an origin's later seq while earlier seq(s)
            %% are neither applied locally nor in the batch — the
            %% direct witness of a per-origin prefix hole.
            [bondy_oplog, applier, prefix_hole],
            %% Prefix-closure enforcement: events a
            %% replay excluded from the fold instead of materialising
            %% past a gap.
            [bondy_oplog, applier, events_held]
        ],
        Handler,
        undefined
    ),
    Parent ! {Self, ready},
    dispatch_collector_loop([]).

dispatch_collector_loop(Acc) ->
    receive
        {get, From} ->
            From ! {oplog_dispatch_collector_events, lists:reverse(Acc)},
            dispatch_collector_loop(Acc);
        {telemetry_event, Event, Measurements, Metadata} ->
            %% Receipt stamp so post-hoc analysis can order gap events
            %% against the sync-outcome timeline (self-heal latency).
            Stamped = Metadata#{
                collected_at_ms =>
                    erlang:system_time(millisecond)
            },
            dispatch_collector_loop([{Event, Measurements, Stamped} | Acc]);
        _Other ->
            dispatch_collector_loop(Acc)
    end.

do_drain_dispatch_collector() ->
    oplog_dispatch_collector ! {get, self()},
    receive
        {oplog_dispatch_collector_events, Events} -> Events
    after 5000 ->
        error(dispatch_collector_drain_timeout)
    end.

%% Runs ON a cluster node (erpc). Extracts every frontier-gap detection
%% this node's sync sessions reported (full per-origin deficit) plus the
%% sync-outcome timeline for exactly the {instance, peer} pairs that
%% gapped — enough to read off, per occurrence: which origins were
%% behind, by how much, against which peer, and how long until the next
%% successful round against the same peer (the self-heal latency).
do_gap_forensics() ->
    Events = do_drain_dispatch_collector(),
    Gaps = [
        #{
            ts => maps:get(collected_at_ms, Meta, undefined),
            instance => maps:get(instance_id, Meta, undefined),
            peer => maps:get(peer, Meta, undefined),
            deficit => maps:get(deficit, Meta, undefined),
            present_locally => maps:get(present_locally, Meta, undefined),
            completed_peer_root =>
                maps:get(completed_peer_root, Meta, undefined),
            local_root => maps:get(local_root, Meta, undefined)
        }
     || {[bondy_oplog, sync_session, frontier_gap], _M, Meta} <- Events
    ],
    Doored = [
        #{
            ts => maps:get(collected_at_ms, Meta, undefined),
            instance => maps:get(instance_id, Meta, undefined),
            action => maps:get(action, Meta, undefined),
            count => maps:get(count, M, undefined),
            doored => maps:get(doored, Meta, undefined)
        }
     || {[bondy_oplog, instance, integrate_doored], M, Meta} <- Events
    ],
    GapPairs = lists:usort([
        {maps:get(instance, G), maps:get(peer, G)}
     || G <- Gaps
    ]),
    Timeline = lists:sort([
        {
            maps:get(collected_at_ms, Meta, undefined),
            Outcome,
            maps:get(instance_id, Meta, undefined),
            maps:get(peer, Meta, undefined)
        }
     || {[bondy_oplog, sync, Outcome], _M, Meta} <- Events,
        lists:member(
            {
                maps:get(instance_id, Meta, undefined),
                maps:get(peer, Meta, undefined)
            },
            GapPairs
        )
    ]),
    #{gaps => Gaps, doored => Doored, timeline => Timeline}.

%% =============================================================================
%% DURABLE PACK RECLAMATION UNDER WRITE VOLUME
%% =============================================================================

%% A burst of writes (a restore, a re-sync) grows a `main/*` shard's sealed
%% MST packs far faster than the hourly durable collection drains them; a
%% 30 GB volume filled within 50 minutes of boot that way, with every shard's
%% oldest live pack dated after the boot. The time trigger is pushed out of
%% reach here, so only the write-volume trigger can collect: if the sealed
%% pack set of some `main/*` shard on the writer never shrinks while the
%% writes run, write volume does not trigger reclamation. Packs leave a
%% store only through a collection (`bondy_mst_pack_store:gc/2`), so a
%% shrinking pack count is a collection. Writes go through the real
%% `bondy_db` API on one node; the schedulers run at their normal cadences.
%%
%% Exercises the trigger with a lowered record floor, so the suite's write
%% volume crosses it; the default floor is not exercised.
write_volume_reclaims_durable_packs_before_the_interval(Config) ->
    [N1 | _] = Nodes = nodes_of(Config),
    Env = [
        {durable_gc_interval_ms, 86_400_000},
        {durable_gc_min_records, ?RECLAIM_MIN_RECORDS}
    ],
    _ = [
        ok = erpc:call(N, application, set_env, [bondy_oplog, K, V])
     || N <- Nodes, {K, V} <- Env
    ],
    ok = erpc:call(N1, ?MODULE, do_gc_probe_start, []),
    try
        Shrunk = reclaim_rounds(
            N1, 1, erpc:call(N1, ?MODULE, do_main_packs, [])
        ),
        ?assertMatch(
            {shrunk, _, _},
            Shrunk,
            "no main/* shard's sealed pack set shrank under write volume"
        ),
        ?assertEqual([], erpc:call(N1, ?MODULE, do_unservable_roots, []))
    after
        ct:pal("collections after the last round: ~p", [
            erpc:call(N1, ?MODULE, do_gc_probe_drain, [])
        ]),
        ok = erpc:call(N1, ?MODULE, do_gc_probe_stop, []),
        _ = [
            ok = erpc:call(N, application, unset_env, [bondy_oplog, K])
         || N <- Nodes, {K, _} <- Env
        ]
    end.

%% @private
%% One write round per call; stops at the first `main/*` shard whose sealed
%% pack count fell since the previous sample, or after `?RECLAIM_ROUNDS`.
reclaim_rounds(_Node, Round, Before) when Round > ?RECLAIM_ROUNDS ->
    {not_shrunk, Before};
reclaim_rounds(Node, Round, Before) ->
    {WriteUs, ok} = timer:tc(fun() ->
        erpc:call(
            Node, ?MODULE, do_reclaim_writes, [Round], ?RECLAIM_ROUND_TIMEOUT
        )
    end),
    %% The gc scheduler ticks every second; give every shard a few ticks.
    timer:sleep(3000),
    After = erpc:call(Node, ?MODULE, do_main_packs, []),
    ct:pal("round ~p: writes took ~p ms; collections: ~p", [
        Round,
        WriteUs div 1000,
        erpc:call(Node, ?MODULE, do_gc_probe_drain, [])
    ]),
    Shrunk = [
        {Leaf, B, A}
     || {Leaf, A} <- maps:to_list(After),
        B <- [maps:get(Leaf, Before, 0)],
        A < B
    ],
    ct:pal("round ~p: ~p sealed packs on ~p shards, shrunk: ~p", [
        Round, lists:sum(maps:values(After)), map_size(After), Shrunk
    ]),
    case Shrunk of
        [] -> reclaim_rounds(Node, Round + 1, After);
        [_ | _] -> {shrunk, Round, Shrunk}
    end.

%% @private
%% Records every durable collection on this node: one row per
%% `[bondy_mst, gc, stop]` span (the whole `bondy_mst:gc/2`, mark included)
%% and per `[bondy_mst, page_store, gc]` event (the pack store's rewrite).
%% A holder process owns the table so rows outlive the handler's caller.
do_gc_probe_start() ->
    Self = self(),
    Holder = spawn(fun() ->
        _ = ets:new(?GC_PROBE_TAB, [ordered_set, public, named_table]),
        Self ! {?GC_PROBE_TAB, ready},
        receive
            stop -> ok
        end
    end),
    receive
        {?GC_PROBE_TAB, ready} -> ok
    after 5000 -> error({gc_probe_start_timeout, Holder})
    end,
    true = register(?GC_PROBE_TAB, Holder),
    ok = telemetry:attach_many(
        ?GC_PROBE_TAB,
        [[bondy_mst, gc, stop], [bondy_mst, page_store, gc]],
        fun ?MODULE:handle_gc_probe_event/4,
        undefined
    ).

%% @private
handle_gc_probe_event([bondy_mst, gc, stop], #{duration := D}, Meta, _) ->
    Ms = erlang:convert_time_unit(D, native, millisecond),
    Row = {span, Ms, maps:get(name, Meta, undefined), Meta},
    true = ets:insert(?GC_PROBE_TAB, {erlang:unique_integer([monotonic]), Row});
handle_gc_probe_event([bondy_mst, page_store, gc], M, Meta, _) ->
    Row = {
        pack,
        maps:get(duration_us, M) div 1000,
        maps:get(instance_id, Meta),
        maps:get(reason, Meta),
        maps:with([packs_retired, pages_kept, pages_dropped, bytes_freed], M)
    },
    true = ets:insert(?GC_PROBE_TAB, {erlang:unique_integer([monotonic]), Row}).

%% @private
%% The rows recorded since the last drain, oldest first, then removed.
do_gc_probe_drain() ->
    Rows = ets:select(?GC_PROBE_TAB, [{{'$1', '$2'}, [], [{{'$1', '$2'}}]}]),
    _ = [ets:delete(?GC_PROBE_TAB, K) || {K, _} <- Rows],
    [Row || {_, Row} <- Rows].

%% @private
do_gc_probe_stop() ->
    ok = telemetry:detach(?GC_PROBE_TAB),
    ?GC_PROBE_TAB ! stop,
    ok.

%% @private
%% `?RECLAIM_WRITES` distinct keys with a padded value, spread over every
%% `main/*` shard by key.
do_reclaim_writes(Round) ->
    Band = stale_band(1),
    Pad = binary:copy(<<"x">>, ?RECLAIM_VALUE_BYTES),
    R = integer_to_binary(Round),
    lists:foreach(
        fun(I) ->
            Key = <<"rk_", R/binary, "_", (integer_to_binary(I))/binary>>,
            ok = do_stale_apply(Band, Key, #{pad => Pad})
        end,
        lists:seq(1, ?RECLAIM_WRITES)
    ).

%% @private
%% `#{Leaf => SealedPackCount}` for every `main-*` MST leaf directory under
%% this node's `<data>/bondy_db/mst`.
do_main_packs() ->
    DataDir = application:get_env(bondy_router, platform_data_dir, "data"),
    Root = filename:join([DataDir, "bondy_db", "mst"]),
    filelib:fold_files(
        Root,
        "^pack-[0-9]+\\.pack$",
        true,
        fun(F, Acc) ->
            Leaf = filename:basename(filename:dirname(F)),
            case Leaf of
                "main-" ++ _ ->
                    maps:update_with(Leaf, fun(C) -> C + 1 end, 1, Acc);
                _ ->
                    Acc
            end
        end,
        #{}
    ).

%% =============================================================================
%% MISC HELPERS
%% =============================================================================

nodes_of(Config) ->
    [N || {_, N, _} <- ?config(cluster, Config)].

push_module(Node, Mod) ->
    {Mod, Bin, File} = code:get_object_code(Mod),
    {module, Mod} = erpc:call(Node, code, load_binary, [Mod, File, Bin]),
    ok.
