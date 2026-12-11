%% =============================================================================
%% SPDX-FileCopyrightText: 2023 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_oplog_sync_scheduler_SUITE).
-moduledoc """
The bootstrap peer choice of `bondy_oplog_sync_scheduler` after refused
sessions, what a stopped instance leaves in the scheduler, and what the tick
reads from an instance.

The cases run one node with a static peer list of names that are not nodes,
so every bootstrap session fails and records its peer as the last refuser,
as a refusal does. A three-node cluster cannot show the peer choice: each
node has two peers, and the defect needs three.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("proper/include/proper.hrl").

-export([all/0]).
-export([init_per_suite/1]).
-export([end_per_suite/1]).
-export([init_per_testcase/2]).
-export([end_per_testcase/2]).
-export([round_robin_asks_every_peer_after_refusals/1]).
-export([first_asks_every_peer_after_refusals/1]).
-export([stopped_instance_leaves_no_scheduler_state/1]).
-export([a_suspended_instance_does_not_hold_the_tick/1]).
-export([a_suspended_throttled_instance_does_not_hold_the_tick/1]).
-export([a_root_change_ends_the_quiet_window/1]).
-export([a_killed_instance_owes_nothing/1]).
-export([a_restart_publishes_its_mark_first/1]).
-export([a_mark_set_by_begin_install_is_seen_on_the_next_tick/1]).
-export([prop_the_published_mark_follows_the_instance/1]).

-define(PEERS, [p1, p2, p3]).
-define(SCHEDULER, bondy_oplog_sync_scheduler).
%% An AE target makes an instance back the auth freshness fence, so the tick
%% dispatches its live syncs without the adaptive throttle.
-define(FENCE, #{ae_targets => [{?MODULE, primary, 0}]}).
%% A target the frontier never claims: no event carries this origin.
-define(UNCLAIMED, #{<<"no_such_origin">> => 1}).

all() ->
    [
        round_robin_asks_every_peer_after_refusals,
        first_asks_every_peer_after_refusals,
        stopped_instance_leaves_no_scheduler_state,
        a_suspended_instance_does_not_hold_the_tick,
        a_suspended_throttled_instance_does_not_hold_the_tick,
        a_root_change_ends_the_quiet_window,
        a_killed_instance_owes_nothing,
        a_restart_publishes_its_mark_first,
        a_mark_set_by_begin_install_is_seen_on_the_next_tick,
        prop_the_published_mark_follows_the_instance
    ].

%% The cases that dispatch bootstraps of one `pre_bootstrap` instance.
-define(PEER_CHOICE_CASES, [
    round_robin_asks_every_peer_after_refusals,
    first_asks_every_peer_after_refusals,
    stopped_instance_leaves_no_scheduler_state
]).

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(bondy_db),
    Config.

end_per_suite(Config) ->
    Config.

init_per_testcase(Case, Config0) ->
    #{interval_ms := IntervalMs} = bondy_oplog_sync_scheduler:info(),
    Saved = #{
        interval_ms => IntervalMs,
        strategy => bondy_oplog_config:bootstrap_peer_strategy(),
        retry_base_ms => bondy_oplog_config:bootstrap_retry_base_ms(),
        retry_max_ms => bondy_oplog_config:bootstrap_retry_max_ms(),
        retry_jitter => bondy_oplog_config:bootstrap_retry_jitter(),
        throttle => [
            {K, application:get_env(bondy_oplog, K)}
         || K <- [live_sync_adaptive, live_sync_base_ms, live_sync_max_ms]
        ]
    },
    ok = bondy_oplog_sync_scheduler:set_interval_ms(3_600_000),
    ok = bondy_oplog_sync_scheduler:set_dispatch(
        fun bondy_oplog_sync_scheduler:default_dispatch/2
    ),
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => ?PEERS}
    ),
    %% Every session fails, and each failure would put the instance in
    %% backoff; the cases assert peer choices, not pacing.
    ok = bondy_oplog_config:set_bootstrap_retry_base_ms(0),
    ok = bondy_oplog_config:set_bootstrap_retry_max_ms(0),
    ok = bondy_oplog_config:set_bootstrap_retry_jitter(false),
    Config = [{saved, Saved} | Config0],
    case lists:member(Case, ?PEER_CHOICE_CASES) of
        true -> [{instance, pre_bootstrap_instance(Config)} | Config];
        false -> Config
    end.

end_per_testcase(_Case, Config) ->
    %% Only the instances the cases start, whose ids begin with `ss`.
    _ = [
        bondy_oplog:stop_instance(Id)
     || <<"ss", _/binary>> = Id <- bondy_oplog:list_instances()
    ],
    #{
        interval_ms := IntervalMs,
        strategy := Strategy,
        retry_base_ms := Base,
        retry_max_ms := Max,
        retry_jitter := Jitter,
        throttle := Throttle
    } = ?config(saved, Config),
    _ = [
        case Saved of
            {ok, V} -> application:set_env(bondy_oplog, K, V);
            undefined -> application:unset_env(bondy_oplog, K)
        end
     || {K, Saved} <- Throttle
    ],
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(Strategy),
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => []}
    ),
    ok = bondy_oplog_config:set_bootstrap_retry_base_ms(Base),
    ok = bondy_oplog_config:set_bootstrap_retry_max_ms(Max),
    ok = bondy_oplog_config:set_bootstrap_retry_jitter(Jitter),
    ok = bondy_oplog_sync_scheduler:set_interval_ms(IntervalMs),
    Config.

%% =============================================================================
%% CASES
%% =============================================================================

%% Under `round_robin` every session is refused, and the dispatches still ask
%% each peer in turn. Shifting the list the round-robin index points into,
%% after each refusal, asked `[p1,p3,p3,p1,p3,p3,...]`: `p2` never, so an
%% instance whose only serving peer sat there never installed. The model is
%% `proofs/quint/specs/BootstrapDispatch.qnt`
%% (`_FixedRotate_RoundRobin_NoProjection3`).
%%
%% Covered: three peers, every session failing. Not covered: a peer list that
%% changes between dispatches.
round_robin_asks_every_peer_after_refusals(Config) ->
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(round_robin),
    Asked = asked_peers(?config(instance, Config), 9),
    ct:pal("round_robin after refusals asked ~p", [Asked]),
    ?assertEqual([p1, p2, p3, p1, p2, p3, p1, p2, p3], Asked).

%% Under `first` every session is refused, and each dispatch asks the peer
%% after the one the last session asked, wrapping. Asking the head every time
%% held up an instance whose head peer kept refusing.
%%
%% Covered: three peers, every session failing, no flagging peer. The cluster
%% cases cover a flagged and an owed instance with two peers.
first_asks_every_peer_after_refusals(Config) ->
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(first),
    Asked = asked_peers(?config(instance, Config), 7),
    ct:pal("first after refusals asked ~p", [Asked]),
    ?assertEqual([p1, p2, p3, p1, p2, p3, p1], Asked).

%% Stopping an instance drops every scheduler row keyed by it: retry backoff,
%% live-sync window, round-robin counter, re-bootstrap request, last refuser,
%% gap strikes and in-flight rows. The case makes real dispatches for the
%% counter, backoff and refuser rows, and plants the other rows as the
%% scheduler writes them.
%%
%% Covered: rows present at the stop. Not covered: a session still running at
%% the stop, whose `'DOWN'` would arrive after the rows are gone.
stopped_instance_leaves_no_scheduler_state(Config) ->
    Id = ?config(instance, Config),
    ok = bondy_oplog_config:set_bootstrap_peer_strategy(round_robin),
    _ = asked_peers(Id, 2),
    Now = erlang:system_time(millisecond),
    Planted = [
        {bondy_oplog_sync_scheduler_live_backoff, {Id, undefined, Now, 1000}},
        {bondy_oplog_sync_scheduler_rebootstrap, {Id, p1}},
        {bondy_oplog_sync_scheduler_gap_strikes, {{Id, p1}, Now}},
        {bondy_oplog_sync_scheduler_gap_strikes, {{unservable, Id, p2}, 1, Now}},
        {bondy_oplog_sync_scheduler_inflight, {self(), Id, live, p3, Now}}
    ],
    _ = [true = ets:insert(Tab, Row) || {Tab, Row} <- Planted],
    Before = rows_for(Id),
    ct:pal("scheduler rows for ~ts before the stop: ~p", [Id, Before]),
    ?assertEqual(
        lists:sort([
            bondy_oplog_sync_scheduler_backoff,
            bondy_oplog_sync_scheduler_gap_strikes,
            bondy_oplog_sync_scheduler_inflight,
            bondy_oplog_sync_scheduler_live_backoff,
            bondy_oplog_sync_scheduler_rebootstrap,
            bondy_oplog_sync_scheduler_refusers,
            bondy_oplog_sync_scheduler_rr
        ]),
        lists:usort([Tab || {Tab, _} <- Before])
    ),
    ok = bondy_oplog:stop_instance(Id),
    %% Ordered after the `forget_instance` cast this process sent.
    _ = bondy_oplog_sync_scheduler:info(),
    ?assertEqual([], rows_for(Id)).

%% An instance that cannot answer a call does not hold the tick or exit the
%% scheduler: the other instance is dispatched, the tick ends, and the
%% scheduler is the same process. The tick used to ask every live instance
%% `owes_install` with a 5 s call that did not catch a timeout.
%%
%% Covered: two live instances that back the fence, one suspended
%% (`sys:suspend/1`), in either tick order. Not covered: an instance that does
%% not back the fence, which the adaptive throttle reads
%% (`a_suspended_throttled_instance_does_not_hold_the_tick/1`).
a_suspended_instance_does_not_hold_the_tick(Config) ->
    tick_with_one_suspended([live_instance(Config, ?FENCE) || _ <- [1, 2]]).

%% As `a_suspended_instance_does_not_hold_the_tick/1`, for instances that do
%% not back the fence, with the adaptive throttle on (the default). The
%% throttle used to read each instance's root with a 5 s call that did not
%% catch a timeout.
%%
%% Covered: two live instances with no AE target, one suspended. Not covered:
%% the throttle with the load yield on, which defers before it reads.
a_suspended_throttled_instance_does_not_hold_the_tick(Config) ->
    ok = bondy_oplog_config:set_live_sync_adaptive(true),
    tick_with_one_suspended([live_instance(Config, #{}) || _ <- [1, 2]]).

%% The throttle sees a write as activity, so a quiescent instance whose window
%% has grown is dispatched on the next tick after one. The write is a raw op,
%% which no projection folds, so it moves the MST root and not the applied
%% frontier: a throttle that read the frontier would skip it.
%%
%% Covered: a local append, then an event merged from a peer by a sync session,
%% on an `ets` tree and on a pack-store tree. Not covered: a compaction, which
%% moves the root too.
a_root_change_ends_the_quiet_window(Config) ->
    ok = bondy_oplog_config:set_live_sync_adaptive(true),
    ok = bondy_oplog_config:set_live_sync_base_ms(3_600_000),
    ok = bondy_oplog_config:set_live_sync_max_ms(3_600_000),
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => [p1]}
    ),
    Started = [bondy_oplog, sync_scheduler, live, started],
    Ended = [bondy_oplog, sync_scheduler, live, ended],
    Skipped = [bondy_oplog, sync_scheduler, live_sync_skipped],
    lists:foreach(
        fun(Backend) ->
            Id = instance(Config, Backend),
            live = bondy_oplog_instance:lifecycle_state(Id),
            with_events([Started, Ended, Skipped], fun() ->
                ok = bondy_oplog_sync_scheduler:trigger(),
                _ = await_event(Started, Id),
                _ = await_event(Ended, Id),
                ok = bondy_oplog_sync_scheduler:trigger(),
                _ = await_event(Skipped, Id),
                _ = bondy_oplog:append(Id, {op, erlang:unique_integer()}),
                ok = bondy_oplog_instance:await_apply(Id),
                ok = bondy_oplog_sync_scheduler:trigger(),
                ?assertMatch(#{instance_id := Id}, await_event(Started, Id)),
                _ = await_event(Ended, Id),
                ok = bondy_oplog_sync_scheduler:trigger(),
                _ = await_event(Skipped, Id),
                Peer = instance(Config, memory),
                _ = bondy_oplog:append(Peer, {op, erlang:unique_integer()}),
                ok = bondy_oplog_instance:await_apply(Peer),
                {ok, _} = bondy_oplog_sync_session:run(Id, Peer, #{}),
                ok = bondy_oplog_sync_scheduler:trigger(),
                ?assertMatch(#{instance_id := Id}, await_event(Started, Id)),
                ok = bondy_oplog:stop_instance(Peer)
            end),
            ok = bondy_oplog:stop_instance(Id)
        end,
        [memory, durable]
    ).

%% One peer each, so the two instances' sessions stay under the node cap
%% (`aae_max_concurrency`), which applies to an instance that does not back
%% the fence.
tick_with_one_suspended([Stuck, Other]) ->
    ok = bondy_oplog_sync_scheduler:set_peer_source(
        bondy_oplog_peer_source_static, #{peers => [p1]}
    ),
    Scheduler = whereis(?SCHEDULER),
    StuckPid = bondy_oplog_instance:whereis(Stuck),
    ok = sys:suspend(StuckPid),
    try
        Events = [
            [bondy_oplog, sync_scheduler, live, started],
            [bondy_oplog, scheduler, sync, tick]
        ],
        with_events(Events, fun() ->
            ok = bondy_oplog_sync_scheduler:trigger(),
            ?assertMatch(
                #{instance_id := Other},
                await_event([bondy_oplog, sync_scheduler, live, started], Other)
            ),
            ?assertMatch(
                #{}, await_event([bondy_oplog, scheduler, sync, tick], any)
            )
        end),
        ?assertEqual(Scheduler, whereis(?SCHEDULER))
    after
        sys:resume(StuckPid)
    end.

%% An instance that held the re-fold mark and was killed reads as owing
%% nothing until it restarts: `terminate/2` leaves the registry row in place,
%% and a kill skips `terminate/2` too, so the row outlives the process. The
%% restarted instance owes the install again, because the mark is in its
%% checkpoint.
%%
%% Covered: the window between the kill and the restart, held open by
%% suspending the instance's supervisor. Not covered: a kill during `init/1`.
a_killed_instance_owes_nothing(Config) ->
    Id = instance(Config, durable),
    {ok, _} = bondy_oplog_instance:begin_install(Id, [], #{}),
    ?assert(bondy_oplog_registry:owes_install(Id)),
    Sup = bondy_oplog_registry:sup_pid(Id),
    Pid = bondy_oplog_instance:whereis(Id),
    ok = sys:suspend(Sup),
    try
        ok = kill(Pid),
        ?assertNot(bondy_oplog_registry:owes_install(Id))
    after
        sys:resume(Sup)
    end,
    ok = await_restart(Id, Pid),
    ?assert(bondy_oplog_registry:owes_install(Id)).

%% A restarted instance writes the mark its boot finds before its first
%% publish puts its pid in the row, which still holds the killed instance's
%% mark. So every read that sees the new pid sees the new mark: owing on a
%% durable instance, whose checkpoint keeps the mark, and not owing on an
%% in-memory one, whose mark dies with it.
%%
%% Covered: both backends, read in a loop from the kill until the restart has
%% finished `init/1`. A loop can miss a short window; the case reports how many
%% reads saw the new pid.
a_restart_publishes_its_mark_first(Config) ->
    lists:foreach(
        fun({Backend, Expected}) ->
            Id = instance(Config, Backend),
            {ok, _} = bondy_oplog_instance:begin_install(Id, [], #{}),
            Sup = bondy_oplog_registry:sup_pid(Id),
            Old = bondy_oplog_instance:whereis(Id),
            ok = sys:suspend(Sup),
            ok = kill(Old),
            Reader = spawn_link(fun() ->
                read_marks(Id, Old, Expected, 0, 0)
            end),
            ok = sys:resume(Sup),
            ok = await_restart(Id, Old),
            Reader ! {stop, self()},
            {Reads, Wrong} =
                receive
                    {reads, R, W} -> {R, W}
                after 5_000 -> error(reader_lost)
                end,
            ct:pal(
                "~p: ~p reads saw the restarted pid, ~p of them a wrong mark",
                [Backend, Reads, Wrong]
            ),
            ?assert(Reads > 0),
            ?assertEqual(0, Wrong),
            ok = bondy_oplog:stop_instance(Id)
        end,
        [{memory, false}, {durable, true}]
    ).

%% A mark that `begin_install/3` sets, with no session left to clear it, is
%% seen by the next tick, which dispatches a re-bootstrap.
%%
%% Covered: a live instance whose only change is the mark. Not covered: a
%% mark found at boot, which `prop_the_published_mark_follows_the_instance`
%% covers.
a_mark_set_by_begin_install_is_seen_on_the_next_tick(Config) ->
    Id = live_instance(Config, ?FENCE),
    {ok, _} = bondy_oplog_instance:begin_install(Id, [], #{}),
    with_events([[bondy_oplog, sync_scheduler, dispatch_bootstrap]], fun() ->
        ok = bondy_oplog_sync_scheduler:trigger(),
        ?assertMatch(
            #{instance_id := Id},
            await_event([bondy_oplog, sync_scheduler, dispatch_bootstrap], Id)
        )
    end).

%% The owed-install flag the registry publishes equals, after every step, the
%% one a model of the re-fold mark predicts. The steps are the ones that set,
%% move or clear the mark: `begin_install/3` sets it, `install_target/2` moves
%% it to a target, a compaction clears it once the frontier claims the target,
%% and a restart finds it in the checkpoint, which only a durable MST backend
%% keeps (`maybe_persist_frontier/1` writes none for `ets`).
%%
%% Covered: sequences of up to 12 steps with at most 3 restarts, on a durable
%% and on an in-memory instance, with a target the frontier claims (`#{}`) or
%% never claims. Not covered: a target that becomes claimed by events arriving
%% later, and a failed checkpoint write.
prop_the_published_mark_follows_the_instance(Config) ->
    Step = frequency([
        {3, begin_install},
        {3, {install_target, oneof([claimed, unclaimed])}},
        {3, compact},
        {1, restart}
    ]),
    Steps = ?SUCHTHAT(
        L,
        ?LET(N, integer(0, 12), vector(N, Step)),
        length([S || restart = S <- L]) =< 3
    ),
    Prop = ?FORALL(
        {Backend, Run},
        {oneof([durable, memory]), Steps},
        begin
            Id = instance(Config, Backend),
            try
                run_steps(Id, Backend, Run, none)
            after
                bondy_oplog:stop_instance(Id)
            end
        end
    ),
    ?assert(proper:quickcheck(Prop, [{numtests, 40}, {to_file, user}])).

%% =============================================================================
%% PROPERTY MODEL
%% =============================================================================

%% Runs `Steps` against `Id`, carrying the model's re-fold mark: `none`,
%% `refold` (found at boot), `installing`, or `{target, claimed | unclaimed}`.
%% The mark owes an install when it is `refold` or `installing`.
run_steps(_Id, _Backend, [], _Mark) ->
    true;
run_steps(Id, Backend, [Step | Rest], Mark0) ->
    Mark = step(Id, Backend, Step, Mark0),
    Published = bondy_oplog_registry:owes_install(Id),
    case Published =:= (Mark =:= refold orelse Mark =:= installing) of
        true ->
            run_steps(Id, Backend, Rest, Mark);
        false ->
            ct:pal(
                "after ~p the model holds ~p, the registry publishes ~p",
                [Step, Mark, Published]
            ),
            false
    end.

step(Id, _Backend, begin_install, _Mark) ->
    {ok, _} = bondy_oplog_instance:begin_install(Id, [], #{}),
    installing;
step(Id, _Backend, {install_target, Kind}, Mark) ->
    Target =
        case Kind of
            claimed -> #{};
            unclaimed -> ?UNCLAIMED
        end,
    ok = bondy_oplog_instance:install_target(Id, Target),
    case Mark of
        installing -> {target, Kind};
        none -> none;
        refold -> refold;
        {target, Previous} -> {target, Previous}
    end;
step(Id, _Backend, compact, Mark) ->
    _ = bondy_oplog:compact(Id),
    case Mark of
        {target, claimed} -> none;
        {target, unclaimed} -> {target, unclaimed};
        none -> none;
        refold -> refold;
        installing -> installing
    end;
step(Id, Backend, restart, Mark) ->
    Pid = bondy_oplog_instance:whereis(Id),
    ok = kill(Pid),
    ok = await_restart(Id, Pid),
    case {Backend, Mark} of
        {durable, none} -> none;
        {durable, refold} -> refold;
        {durable, installing} -> refold;
        {durable, {target, _Kind}} -> refold;
        {memory, none} -> none;
        {memory, refold} -> none;
        {memory, installing} -> none;
        {memory, {target, _Kind}} -> none
    end.

%% =============================================================================
%% HELPERS
%% =============================================================================

%% A live instance: no storage path, so it starts `live`.
live_instance(_Config, Opts) ->
    Id = iolist_to_binary([
        "ssl_", integer_to_binary(erlang:unique_integer([positive]))
    ]),
    {ok, _} = bondy_oplog_test_projection:start_instance(Id, Opts),
    live = bondy_oplog_instance:lifecycle_state(Id),
    Id.

%% A live instance whose checkpoint survives a restart (`durable`: a seeded
%% pack-store MST) or does not (`memory`).
instance(Config, durable) ->
    Id = iolist_to_binary([
        "ssd_", integer_to_binary(erlang:unique_integer([positive]))
    ]),
    Dir = filename:join(?config(priv_dir, Config), binary_to_list(Id)),
    ok = filelib:ensure_path(Dir),
    {ok, _} = bondy_oplog_test_projection:start_instance(Id, #{
        backend => bondy_mst_pack_store,
        storage_path => list_to_binary(Dir),
        seed => true
    }),
    Id;
instance(Config, memory) ->
    live_instance(Config, #{}).

kill(Pid) ->
    MRef = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', MRef, process, Pid, killed} -> ok
    after 5_000 -> error({not_killed, Pid})
    end.

%% Returns once `Id` runs in a process other than `Old` and has finished
%% `init/1`: `serving/1` is a call, answered only after `init/1` returns.
await_restart(Id, Old) ->
    await_restart(Id, Old, 10_000).

await_restart(Id, _Old, Remaining) when Remaining =< 0 ->
    error({no_restart, Id});
await_restart(Id, Old, Remaining) ->
    case bondy_oplog_instance:whereis(Id) of
        undefined ->
            timer:sleep(20),
            await_restart(Id, Old, Remaining - 20);
        Old ->
            timer:sleep(20),
            await_restart(Id, Old, Remaining - 20);
        New when is_pid(New) ->
            _ = bondy_oplog_instance:serving(Id),
            ok
    end.

%% Reads `Id`'s row until told to stop. A read whose row names a pid other
%% than `Old` counts, and is wrong unless its flag is `Expected`. The pid is
%% read first: the restarted instance writes its flag before its pid.
read_marks(Id, Old, Expected, Reads, Wrong) ->
    receive
        {stop, From} -> From ! {reads, Reads, Wrong}
    after 0 ->
        case bondy_oplog_registry:instance_pid(Id) of
            Old ->
                read_marks(Id, Old, Expected, Reads, Wrong);
            New when is_pid(New) ->
                case bondy_oplog_registry:owes_install(Id) =:= Expected of
                    true ->
                        read_marks(Id, Old, Expected, Reads + 1, Wrong);
                    false ->
                        read_marks(Id, Old, Expected, Reads + 1, Wrong + 1)
                end
        end
    end.

%% Runs `Fun` with every event in `Events` forwarded to this process.
with_events(Events, Fun) ->
    Self = self(),
    HandlerId = {?MODULE, make_ref()},
    ok = telemetry:attach_many(
        HandlerId,
        Events,
        fun(Event, _, Meta, _) -> Self ! {event, Event, Meta} end,
        []
    ),
    try
        Fun()
    after
        telemetry:detach(HandlerId)
    end.

%% The metadata of the first `Event` for instance `Id` (`any`: for any
%% instance) within 3 s. Other messages stay in the mailbox.
await_event(Event, Id) ->
    receive
        {event, Event, #{instance_id := Id} = Meta} -> Meta;
        {event, Event, Meta} when Id =:= any -> Meta
    after 3_000 -> error({no_event, Event, Id})
    end.

pre_bootstrap_instance(Config) ->
    Id = iolist_to_binary([
        "ssc_", integer_to_binary(erlang:unique_integer([positive]))
    ]),
    Dir = filename:join(?config(priv_dir, Config), binary_to_list(Id)),
    ok = filelib:ensure_path(Dir),
    {ok, _} = bondy_oplog_test_projection:start_instance(Id, #{
        storage_path => list_to_binary(Dir)
    }),
    pre_bootstrap = bondy_oplog_instance:lifecycle_state(Id),
    Id.

%% The peers of `N` bootstrap dispatches of `Id`, in order. Each dispatch
%% waits for the previous session to end and its `'DOWN'` to be handled, so
%% the refuser it recorded is in place, as in production.
asked_peers(Id, N) ->
    Self = self(),
    Ref = make_ref(),
    HandlerId = {?MODULE, Ref},
    ok = telemetry:attach(
        HandlerId,
        [bondy_oplog, sync_scheduler, dispatch_bootstrap],
        fun(_, _, #{instance_id := I, peer := P}, _) ->
            I =:= Id andalso (Self ! {Ref, P})
        end,
        []
    ),
    try
        [
            begin
                ok = await_settled(Id, 30_000),
                await_dispatch(Ref, 30_000)
            end
         || _ <- lists:seq(1, N)
        ]
    after
        telemetry:detach(HandlerId)
    end.

%% A trigger while the previous session is in flight dispatches nothing for
%% the instance, so this triggers again on a short cadence.
await_dispatch(_Ref, Remaining) when Remaining =< 0 ->
    error(no_dispatch);
await_dispatch(Ref, Remaining) ->
    ok = bondy_oplog_sync_scheduler:trigger(),
    receive
        {Ref, P} -> P
    after 200 -> await_dispatch(Ref, Remaining - 200)
    end.

%% Returns once `Id` has no session in flight and the scheduler has handled
%% its `'DOWN'` (the second `info/0` is ordered after it).
await_settled(_Id, Remaining) when Remaining =< 0 ->
    error(session_never_ended);
await_settled(Id, Remaining) ->
    _ = bondy_oplog_sync_scheduler:info(),
    case bondy_oplog_sync_scheduler:inflight_for(Id) of
        [] ->
            _ = bondy_oplog_sync_scheduler:info(),
            ok;
        [_ | _] ->
            timer:sleep(20),
            await_settled(Id, Remaining - 20)
    end.

%% The scheduler rows keyed by `Id`, as `{Table, Row}`.
rows_for(Id) ->
    Keyed = [
        bondy_oplog_sync_scheduler_backoff,
        bondy_oplog_sync_scheduler_live_backoff,
        bondy_oplog_sync_scheduler_rr,
        bondy_oplog_sync_scheduler_rebootstrap,
        bondy_oplog_sync_scheduler_refusers
    ],
    [{Tab, Row} || Tab <- Keyed, Row <- ets:lookup(Tab, Id)] ++
        [
            {bondy_oplog_sync_scheduler_gap_strikes, Row}
         || Row <- ets:select(bondy_oplog_sync_scheduler_gap_strikes, [
                {{{Id, '_'}, '_'}, [], ['$_']},
                {{{unservable, Id, '_'}, '_', '_'}, [], ['$_']}
            ])
        ] ++
        [
            {bondy_oplog_sync_scheduler_inflight, Row}
         || Row <- ets:match_object(
                bondy_oplog_sync_scheduler_inflight, {'_', Id, '_', '_', '_'}
            )
        ].
