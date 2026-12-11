%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_rate_limiter_test).
-moduledoc "The keyed, GC'd token-bucket rate limiter.".

-include_lib("eunit/include/eunit.hrl").

-define(M, bondy_rate_limiter).
%% Near-zero refill so the bucket does not top up within a test — `capacity`
%% is the deterministic burst size.
-define(OPTS(Cap), #{rate => 0.01, capacity => Cap}).

rate_limiter_test_() ->
    {setup, fun setup/0, fun cleanup/1, [
        fun allow_within_capacity/0,
        fun deny_over_capacity/0,
        fun reuses_bucket_per_key/0,
        fun distinct_keys_independent/0,
        fun forget_resets/0,
        fun changed_limits_apply_from_the_next_call/0,
        fun forget_drops_the_buckets_of_every_limit/0,
        fun gc_sweeps_idle/0,
        fun last_use_is_rewritten_at_most_once_a_second/0,
        fun last_use_is_on_the_monotonic_clock/0,
        fun limits_the_bucket_rejects_raise/0,
        fun rate_is_tokens_per_second/0,
        fun bounds_are_in_tokens_per_second/0,
        fun a_bucket_states_both_numbers/0,
        fun check_is_the_rule_new_applies/0,
        {timeout, 60, fun concurrent_callers_spend_each_token_once/0},
        {timeout, 60, fun concurrent_first_use_charges_every_caller/0},
        {timeout, 30, fun a_caller_below_the_rate_is_never_refused/0}
    ]}.

setup() ->
    %% Start the shared `bondy_regulator` APP rather than its registered
    %% gen_servers directly: `ensure_all_started/1` is idempotent, the
    %% supervisor owns the children, and the app staying up serves every
    %% sibling. A direct `start_link/0` leaves an UNSUPERVISED registered
    %% orphan behind, and a later fixture's
    %% `application:start(bondy_regulator)` then fails with
    %% `{already_started, _}` on the sup child.
    {ok, _} = application:ensure_all_started(bondy_regulator),
    ok.

cleanup(_) ->
    %% Deliberately NOT stopping the shared app: siblings and later
    %% fixtures keep using it, and `ensure_all_started/1` makes every
    %% setup idempotent against it running.
    ok.

key(Name) ->
    {test, Name, erlang:unique_integer([positive])}.

allow_within_capacity() ->
    K = key(within),
    ?assert(?M:allow(K, ?OPTS(3))),
    ?assert(?M:allow(K, ?OPTS(3))),
    ?assert(?M:allow(K, ?OPTS(3))).

deny_over_capacity() ->
    K = key(over),
    ?assert(?M:allow(K, ?OPTS(2))),
    ?assert(?M:allow(K, ?OPTS(2))),
    ?assertNot(?M:allow(K, ?OPTS(2))).

reuses_bucket_per_key() ->
    %% Repeated calls with the same key deplete the SAME bucket.
    K = key(reuse),
    [?assert(?M:allow(K, ?OPTS(5))) || _ <- lists:seq(1, 5)],
    ?assertNot(?M:allow(K, ?OPTS(5))).

distinct_keys_independent() ->
    K1 = key(indep_a),
    K2 = key(indep_b),
    ?assert(?M:allow(K1, ?OPTS(1))),
    ?assertNot(?M:allow(K1, ?OPTS(1))),
    %% A different key has its own bucket.
    ?assert(?M:allow(K2, ?OPTS(1))).

forget_resets() ->
    K = key(forget),
    ?assert(?M:allow(K, ?OPTS(1))),
    ?assertNot(?M:allow(K, ?OPTS(1))),
    ?assertMatch([_], ets:lookup(bondy_rate_limiter, {K, ?OPTS(1)})),
    ok = ?M:forget(K),
    ?assertEqual([], ets:lookup(bondy_rate_limiter, {K, ?OPTS(1)})),
    %% A fresh bucket is minted after forget.
    ?assert(?M:allow(K, ?OPTS(1))).

gc_sweeps_idle() ->
    K = key(gc),
    ?assert(?M:allow(K, ?OPTS(1))),
    Id = {K, ?OPTS(1)},
    ?assertMatch([_], ets:lookup(bondy_rate_limiter, Id)),
    %% Age the entry past the TTL and drive a sweep cycle directly.
    Old = erlang:monotonic_time(millisecond) - 3_600_000,
    true = ets:update_element(bondy_rate_limiter, Id, {3, Old}),
    bondy_rate_limiter ! sweep,
    ok = wait_gone(bondy_rate_limiter, Id, 50),
    ?assertEqual([], ets:lookup(bondy_rate_limiter, Id)).

%% A hit within a second of the row's last-use time leaves the row unwritten,
%% so concurrent hits on a busy key do not all write the same row. A hit on a
%% row last used over a second ago rewrites the time, so the sweep still sees
%% it in use.
last_use_is_rewritten_at_most_once_a_second() ->
    K = key(touch),
    Id = {K, ?OPTS(100)},
    ?assert(?M:allow(K, ?OPTS(100))),
    [{Id, _, Last0}] = ets:lookup(bondy_rate_limiter, Id),
    ok = timer:sleep(5),
    ?assert(?M:allow(K, ?OPTS(100))),
    ?assertMatch([{Id, _, Last0}], ets:lookup(bondy_rate_limiter, Id)),
    Old = erlang:monotonic_time(millisecond) - 2000,
    true = ets:update_element(bondy_rate_limiter, Id, {3, Old}),
    ?assert(?M:allow(K, ?OPTS(100))),
    [{Id, _, Last1}] = ets:lookup(bondy_rate_limiter, Id),
    ?assert(Last1 >= Old + 2000).

%% The last-use time is read from the monotonic clock, which an OS clock step
%% does not move. On the system clock, under the default `multi_time_warp`, a
%% step forward past the idle TTL would sweep every live bucket, refilling each,
%% and a step back would stop touch and sweep until the clock caught up. The
%% test checks the clock a fresh row is stamped from; it cannot step the clock.
last_use_is_on_the_monotonic_clock() ->
    K = key(monotonic),
    Before = erlang:monotonic_time(millisecond),
    ?assert(?M:allow(K, ?OPTS(1))),
    After = erlang:monotonic_time(millisecond),
    [{_, _, Last}] = ets:lookup(bondy_rate_limiter, {K, ?OPTS(1)}),
    ?assert(Before =< Last andalso Last =< After).

%% One key, its limits changed between calls, both ways. Raising the capacity
%% of an exhausted bucket admits again at once; lowering it refuses once the
%% new capacity is spent, though the old bucket still holds tokens. Changing
%% back to the first limits finds the first bucket, still exhausted. It does
%% not cover a change racing a call on the same key.
changed_limits_apply_from_the_next_call() ->
    K = key(changed),
    ?assert(?M:allow(K, ?OPTS(1))),
    ?assertNot(?M:allow(K, ?OPTS(1))),
    ?assert(?M:allow(K, ?OPTS(3))),
    ?assert(?M:allow(K, ?OPTS(3))),
    ?assert(?M:allow(K, ?OPTS(3))),
    ?assertNot(?M:allow(K, ?OPTS(3))),
    K2 = key(lowered),
    ?assert(?M:allow(K2, ?OPTS(5))),
    ?assert(?M:allow(K2, ?OPTS(1))),
    ?assertNot(?M:allow(K2, ?OPTS(1))),
    ?assertNot(?M:allow(K, ?OPTS(1))).

%% `forget/1` takes a key without limits, so it must drop the bucket of every
%% limit the key was used with, and no bucket of another key.
forget_drops_the_buckets_of_every_limit() ->
    K = key(forget_all),
    Other = key(forget_other),
    ?assert(?M:allow(K, ?OPTS(1))),
    ?assert(?M:allow(K, ?OPTS(2))),
    ?assert(?M:allow(Other, ?OPTS(1))),
    ok = ?M:forget(K),
    ?assertEqual([], ets:lookup(bondy_rate_limiter, {K, ?OPTS(1)})),
    ?assertEqual([], ets:lookup(bondy_rate_limiter, {K, ?OPTS(2)})),
    ?assertMatch([_], ets:lookup(bondy_rate_limiter, {Other, ?OPTS(1)})),
    ?assertNot(?M:allow(Other, ?OPTS(1))).

wait_gone(_Tab, _K, 0) ->
    {error, still_present};
wait_gone(Tab, K, N) ->
    case ets:lookup(Tab, K) of
        [] ->
            ok;
        _ ->
            timer:sleep(20),
            wait_gone(Tab, K, N - 1)
    end.

%% Limits `bondy_regulator_rate_limit` rejects raise `badarg` from `allow/2`,
%% on first use, and leave no row behind.
limits_the_bucket_rejects_raise() ->
    K = {?MODULE, erlang:unique_integer([positive])},
    [
        ?assertError(badarg, bondy_rate_limiter:allow(K, Opts))
     || Opts <- [#{rate => 0, capacity => 1}, #{rate => 1, capacity => 0}]
    ],
    ?assertEqual(
        0,
        ets:select_count(bondy_rate_limiter, [
            {{{'$1', '_'}, '_', '_'}, [{'=:=', '$1', {const, K}}], [true]}
        ])
    ).

%% A bucket of 1 token a second, emptied, refuses 50 ms later. Read as tokens per
%% millisecond, the same rate would have refilled it 50 times over.
rate_is_tokens_per_second() ->
    {ok, T} = bondy_regulator_rate_limit:new(
        token_bucket, #{rate => 1, capacity => 1}
    ),
    ?assert(bondy_regulator_rate_limit:allow(T)),
    ok = timer:sleep(50),
    ?assertNot(bondy_regulator_rate_limit:allow(T)).

%% The bounds are those every configuration surface states, in tokens per
%% second: each bound makes a bucket and one past it raises.
bounds_are_in_tokens_per_second() ->
    New = fun(Rate, Capacity) ->
        bondy_regulator_rate_limit:new(
            token_bucket, #{rate => Rate, capacity => Capacity}
        )
    end,
    ?assertMatch({ok, _}, New(1_000_000, 1)),
    ?assertMatch({ok, _}, New(1, 4_611_686_018)),
    ?assertError(badarg, New(1_000_001, 1)),
    ?assertError(badarg, New(1, 4_611_686_019)).

%% The bucket has no default numbers: a map missing either raises.
a_bucket_states_both_numbers() ->
    [
        ?assertError(badarg, bondy_regulator_rate_limit:new(token_bucket, Opts))
     || Opts <- [#{rate => 1}, #{capacity => 1}, #{}]
    ].

%% `check/1` is the one rule for a valid budget: it names what is wrong, and
%% `new/2` refuses exactly the budgets it refuses. The cases cover each
%% reason and the edges of each bound; they do not cover every number.
check_is_the_rule_new_applies() ->
    Cases = [
        {#{rate => 1_000_000, capacity => 1}, ok},
        {#{rate => 1, capacity => 4_611_686_018}, ok},
        {#{rate => 0.01, capacity => 1}, ok},
        {#{rate => 1.0e-9, capacity => 4}, ok},
        {#{rate => 1.0e-9, capacity => 5}, capacity},
        {#{rate => 1.0e-12, capacity => 1}, rate},
        {#{rate => 1.0e-300, capacity => 1}, rate},
        {#{rate => 0, capacity => 1}, rate},
        {#{rate => -1, capacity => 1}, rate},
        {#{rate => 1_000_001, capacity => 1}, rate},
        {#{rate => one, capacity => 1}, rate},
        {#{rate => 1, capacity => 0}, capacity},
        {#{rate => 1, capacity => 1.5}, capacity},
        {#{rate => 1, capacity => 4_611_686_019}, capacity},
        {#{rate => 1}, required},
        {#{capacity => 1}, required},
        {#{}, required}
    ],
    [
        begin
            Result = bondy_regulator_rate_limit:check(Opts),
            ?assertEqual(Expected, reason_kind(Result), Opts),
            case Result of
                ok ->
                    ?assertMatch(
                        {ok, _},
                        bondy_regulator_rate_limit:new(token_bucket, Opts)
                    );
                {error, _} ->
                    ?assertError(
                        badarg,
                        bondy_regulator_rate_limit:new(token_bucket, Opts)
                    )
            end
        end
     || {Opts, Expected} <- Cases
    ].

reason_kind(ok) ->
    ok;
reason_kind({error, <<"rate and capacity are required">>}) ->
    required;
reason_kind({error, <<"rate ", _/binary>>}) ->
    rate;
reason_kind({error, <<"capacity ", _/binary>>}) ->
    capacity.

%% Callers released together on one bucket: each token is spent by exactly one
%% of them, so the bucket admits its capacity and no more. Rounds repeat the
%% race because a single round need not interleave.
concurrent_callers_spend_each_token_once() ->
    Capacity = 50,
    [
        begin
            {ok, T} = bondy_regulator_rate_limit:new(
                token_bucket, ?OPTS(Capacity)
            ),
            Allow = fun() ->
                bondy_regulator_rate_limit:allow(T)
            end,
            ?assertEqual(Capacity, admitted_concurrently(Allow, 64, 10))
        end
     || _ <- lists:seq(1, 20)
    ].

%% Callers released together on a key and limits that no caller has used yet,
%% so they race to create its bucket. Each is charged to the one bucket that
%% wins, so the key admits its capacity and no more. Rounds repeat the race on
%% fresh keys because a single round need not interleave; it does not cover a
%% sweep or `forget/1` racing the creation.
concurrent_first_use_charges_every_caller() ->
    Capacity = 5,
    [
        begin
            K = key(first_use),
            Allow = fun() -> ?M:allow(K, ?OPTS(Capacity)) end,
            ?assertEqual(Capacity, admitted_concurrently(Allow, 64, 1))
        end
     || _ <- lists:seq(1, 50)
    ].

%% 4.5 calls a second against a bucket refilling 5 a second, with gaps that
%% each add a fraction of a token. Sleeping late only adds refill.
a_caller_below_the_rate_is_never_refused() ->
    {ok, T} = bondy_regulator_rate_limit:new(
        token_bucket, #{rate => 5, capacity => 2}
    ),
    Admitted = [
        begin
            timer:sleep(Gap),
            bondy_regulator_rate_limit:allow(T)
        end
     || Gap <- lists:append(lists:duplicate(10, [150, 290]))
    ],
    ?assertEqual(lists:duplicate(20, true), Admitted).

admitted_concurrently(Allow, Callers, Calls) ->
    Self = self(),
    Pids = [
        spawn_link(fun() ->
            receive
                go -> ok
            end,
            Admitted = length([
                ok
             || _ <- lists:seq(1, Calls),
                Allow()
            ]),
            Self ! {admitted, self(), Admitted}
        end)
     || _ <- lists:seq(1, Callers)
    ],
    [Pid ! go || Pid <- Pids],
    lists:sum([
        receive
            {admitted, Pid, N} -> N
        end
     || Pid <- Pids
    ]).
