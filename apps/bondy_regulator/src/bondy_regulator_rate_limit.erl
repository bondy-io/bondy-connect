%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_regulator_rate_limit).

-moduledoc """
Token-bucket rate limiters.

A bucket holds at most `capacity` tokens and refills at `rate` tokens per
second (from 1.0e-9 to 1,000,000), the unit every rate-limit setting is
configured in. Both are required: the bucket is a mechanism, and default
budgets are the policy of whoever configures it. `allow/1` admits a request
when the bucket holds a token, and takes it. A caller reads and updates a
bucket without a process call.

A bucket has no key and no table row: its owner holds the term `new/2`
returns, in a process's state or in `m:bondy_rate_limiter`'s table, and the
VM frees its atomics array when the last reference goes.

A bucket stores one integer, its theoretical arrival time (the generic cell
rate algorithm): the instant at which it would be full again, in nanoseconds of
the monotonic clock since the bucket was made. Each token taken moves it
`1 / rate` later, and `allow/1` admits a request while it stays within
`capacity / rate` of now. Nothing is rounded to whole tokens, so admission
matches a token bucket kept in exact arithmetic
(`gcra_matches_an_exact_token_bucket_test` in this module) and a caller below
the rate is never refused
(`bondy_rate_limiter_test:a_caller_below_the_rate_is_never_refused`).
`allow/1` replaces the integer with `compare_exchange` and retries when another
caller changed it first, so callers racing on one bucket spend each token once
(`bondy_rate_limiter_test:concurrent_callers_spend_each_token_once`).
""".

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-endif.

-define(MAX_TOLERANCE, (1 bsl 62)).
%% A token's refill is a whole number of nanoseconds, at least 1000 at this
%% rate, so every accepted rate is enforced within 0.05% of itself
%% (`every_accepted_rate_is_enforced_within_a_twentieth_of_a_percent_test`).
-define(MAX_RATE, 1_000_000).
%% One token's refill at this rate, 10^18 nanoseconds, fits the 2^62 a bucket
%% holds, so a rate the check accepts never overflows `?INTERVAL` and is never
%% refused for its capacity at a capacity of 1
%% (`bondy_rate_limiter_test:check_is_the_rule_new_applies`).
-define(MIN_RATE, 1.0e-9).
%% Nanoseconds of refill per token at `Rate` tokens per second. A macro, not a
%% function, because `check/1` uses it in a guard.
-define(INTERVAL(Rate), round(1.0e9 / (Rate))).

-record(bondy_regulator_rate_limit, {
    algorithm :: algorithm(),
    %% Nanoseconds of refill per token, `1 / rate`.
    interval :: pos_integer(),
    %% Nanoseconds of refill a full bucket holds, `capacity / rate`.
    tolerance :: pos_integer(),
    %% Monotonic nanosecond the arrival time counts from.
    epoch :: integer(),
    atomics :: atomics:atomics_ref()
}).

-type t() :: #?MODULE{}.
-type algorithm() :: token_bucket.
-type opts() :: #{
    capacity := pos_integer(),
    rate := number()
}.

-export_type([t/0]).
-export_type([opts/0]).

-export([check/1]).
-export([new/2]).
-export([allow/1]).

%% =============================================================================
%% API
%% =============================================================================

-doc """
Checks that a bucket can hold `Options`, the rule every configuration surface
applies to a budget. Returns `ok`, or `{error, Reason}` naming what is wrong:
`rate` or `capacity` missing, `rate` not a number from 1.0e-9 to 1000000
tokens per second, or `capacity` not a positive integer with `capacity / rate`
at most 2^62 nanoseconds. `new/2` refuses exactly what this refuses
(`bondy_rate_limiter_test:check_is_the_rule_new_applies`).
""".
-spec check(Options :: map()) -> ok | {error, Reason :: binary()}.

check(#{rate := Rate, capacity := Capacity}) ->
    case is_number(Rate) andalso Rate >= ?MIN_RATE andalso Rate =< ?MAX_RATE of
        false ->
            {error, <<
                "rate should be a number from ",
                (float_to_binary(?MIN_RATE, [short]))/binary,
                " to ",
                (integer_to_binary(?MAX_RATE))/binary
            >>};
        true when
            is_integer(Capacity) andalso Capacity > 0 andalso
                Capacity * ?INTERVAL(Rate) =< ?MAX_TOLERANCE
        ->
            ok;
        true ->
            {error, <<
                "capacity should be a positive integer, and capacity / rate "
                "at most 2^62 nanoseconds"
            >>}
    end;
check(#{}) ->
    {error, <<"rate and capacity are required">>}.

-doc """
Creates a full bucket. The caller's reference to the returned term is the only
thing keeping its atomics array alive, so there is no teardown to run.

Fails with `badarg` when `Algo` is not `token_bucket`, or when `check/1`
refuses `Options`; the error's cause is `check/1`'s reason.
""".
-spec new(Algo :: algorithm(), Options :: opts()) -> {ok, t()}.

new(token_bucket = Algo, Opts) ->
    case check(Opts) of
        ok ->
            #{rate := Rate, capacity := Capacity} = Opts,
            Interval = ?INTERVAL(Rate),
            T = #?MODULE{
                algorithm = Algo,
                interval = Interval,
                tolerance = Capacity * Interval,
                epoch = erlang:monotonic_time(nanosecond),
                atomics = atomics:new(1, [{signed, false}])
            },
            %% Full: the arrival time is now.
            ok = atomics:put(T#?MODULE.atomics, 1, elapsed(T)),
            {ok, T};
        {error, Reason} ->
            error(badarg, [Algo, Opts], [
                {error_info, #{cause => #{2 => Reason}}}
            ])
    end;
new(Algo, Opts) ->
    error(
        badarg,
        [Algo, Opts],
        [{error_info, #{cause => #{1 => <<"algorithm not supported">>}}}]
    ).

-doc """
Takes one token from the bucket, after refilling it for the time since its
last refill. Returns `true` when the bucket held a token, and `false` when it
did not; the bucket is then left unchanged.
""".
-spec allow(t()) -> boolean().

allow(#?MODULE{} = T) ->
    try_take(T, atomics:get(T#?MODULE.atomics, 1), elapsed(T)).

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% A refusal writes nothing, so the refill keeps accruing.
try_take(T, Tat, Now) ->
    #?MODULE{interval = Interval, tolerance = Tolerance} = T,
    New = max(Tat, Now) + Interval,
    case New - Now =< Tolerance of
        true ->
            case atomics:compare_exchange(T#?MODULE.atomics, 1, Tat, New) of
                ok ->
                    true;
                Current when is_integer(Current) ->
                    try_take(T, Current, elapsed(T))
            end;
        false ->
            false
    end.

elapsed(#?MODULE{epoch = Epoch}) ->
    erlang:monotonic_time(nanosecond) - Epoch.

%% =============================================================================
%% EUNIT
%% =============================================================================

-ifdef(TEST).

token_bucket_test() ->
    %% 20 a second without bursting: refused until the token's 50 ms has passed.
    {ok, T} = new(token_bucket, #{capacity => 1, rate => 20}),
    ?assert(allow(T)),
    ?assertNot(allow(T)),
    ok = timer:sleep(60),
    ?assert(allow(T)).

%% A token's refill is a whole number of nanoseconds, so a rate is enforced as
%% 10^9 divided by that number. Every rate the bucket accepts must be enforced
%% within 0.05% of itself, and a rate past the bound refused. The rates are the
%% bound, rates just above each halving of the interval near it, where the
%% rounding error peaks, and random ones.
every_accepted_rate_is_enforced_within_a_twentieth_of_a_percent_test() ->
    _ = rand:seed(exsss, {5, 7, 11}),
    Rates =
        [1_000_000, 999_999, 666_667, 500_001, 400_001, 0.01, 1] ++
            [rand:uniform() * 1_000_000 || _ <- lists:seq(1, 1000)],
    [
        begin
            {ok, #?MODULE{interval = Interval}} =
                new(token_bucket, #{rate => Rate, capacity => 1}),
            ?assert(abs(1.0e9 / Interval - Rate) / Rate =< 0.0005, Rate)
        end
     || Rate <- Rates
    ],
    ?assertMatch({error, _}, check(#{rate => 1_000_001, capacity => 1})).

%% The exact bucket counts tokens as nanoseconds of refill, so it rounds
%% nothing. Random gaps must get the same decisions.
gcra_matches_an_exact_token_bucket_test() ->
    _ = rand:seed(exsss, {17, 23, 31}),
    [
        exact_bucket_run(rand:uniform(5), rand:uniform(7) * 1_000)
     || _ <- lists:seq(1, 500)
    ].

exact_bucket_run(Capacity, Interval) ->
    T = #?MODULE{
        algorithm = token_bucket,
        interval = Interval,
        tolerance = Capacity * Interval,
        epoch = 0,
        atomics = atomics:new(1, [{signed, false}])
    },
    exact_bucket_run(T, 40, 0, Capacity * Interval).

exact_bucket_run(_, 0, _, _) ->
    ok;
exact_bucket_run(T, Steps, Now0, Level0) ->
    #?MODULE{interval = Interval, tolerance = Tolerance} = T,
    %% A mean gap of one interval keeps the level near empty, so both
    %% decisions occur.
    Now = Now0 + rand:uniform(2 * Interval) - 1,
    Level1 = min(Tolerance, Level0 + Now - Now0),
    {Expected, Level} =
        case Level1 >= Interval of
            true -> {true, Level1 - Interval};
            false -> {false, Level1}
        end,
    ?assertEqual(
        Expected, try_take(T, atomics:get(T#?MODULE.atomics, 1), Now)
    ),
    exact_bucket_run(T, Steps - 1, Now, Level).

-endif.
