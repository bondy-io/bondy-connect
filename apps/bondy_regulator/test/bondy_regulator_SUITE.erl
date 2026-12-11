%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_regulator_SUITE).
-moduledoc "The `bondy_regulator` supervision tree.".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0]).
-export([init_per_suite/1]).
-export([end_per_suite/1]).
-export([a_sampler_crash_keeps_the_rate_limits/1]).
-export([a_limiter_crash_keeps_the_rate_limits/1]).

all() ->
    [
        a_sampler_crash_keeps_the_rate_limits,
        a_limiter_crash_keeps_the_rate_limits
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(bondy_regulator),
    Config.

end_per_suite(_Config) ->
    ok.

%% The samplers and the rate limiter share no state. A sampler that crashes
%% and restarts must leave the limiter's process and its buckets as they were:
%% restarting the limiter would refill every bucket, the node-wide `auth`
%% bound among them. Each sampler is killed in turn against one emptied bucket.
a_sampler_crash_keeps_the_rate_limits(_Config) ->
    Key = {?MODULE, erlang:unique_integer([positive])},
    Opts = #{rate => 1, capacity => 1},
    true = bondy_rate_limiter:allow(Key, Opts),
    false = bondy_rate_limiter:allow(Key, Opts),
    Limiter = whereis(bondy_rate_limiter),
    [ok = crash(S) || S <- [bondy_regulator_load, bondy_regulator_memory]],
    ?assertEqual(Limiter, whereis(bondy_rate_limiter)),
    ?assertNot(bondy_rate_limiter:allow(Key, Opts)).

%% The limiter's buckets outlive the limiter: a limiter that crashes and
%% restarts must find the emptied bucket still empty, not a fresh table.
a_limiter_crash_keeps_the_rate_limits(_Config) ->
    Key = {?MODULE, erlang:unique_integer([positive])},
    Opts = #{rate => 1, capacity => 1},
    true = bondy_rate_limiter:allow(Key, Opts),
    false = bondy_rate_limiter:allow(Key, Opts),
    ok = crash(bondy_rate_limiter),
    ?assertNot(bondy_rate_limiter:allow(Key, Opts)).

crash(Name) ->
    Pid = whereis(Name),
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, killed} -> ok
    end,
    restarted(Name, Pid, 100).

restarted(Name, _Old, 0) ->
    ct:fail({not_restarted, Name});
restarted(Name, Old, N) ->
    case whereis(Name) of
        Old ->
            retry_restarted(Name, Old, N);
        undefined ->
            retry_restarted(Name, Old, N);
        Pid when is_pid(Pid) ->
            ok
    end.

retry_restarted(Name, Old, N) ->
    timer:sleep(10),
    restarted(Name, Old, N - 1).
