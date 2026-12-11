%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_regulator_sup).
-moduledoc """
Top supervisor for the `bondy_regulator` application.
""".

-behaviour(supervisor).

-export([start_link/0]).

-export([init/1]).

-define(SERVER, ?MODULE).

start_link() ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        %% The children share no state, so one restarts alone: a sampler
        %% crash must not refill the limiter's buckets
        %% (`bondy_regulator_SUITE:a_sampler_crash_keeps_the_rate_limits`).
        strategy => one_for_one,
        intensity => 5,
        period => 10
    },
    ChildSpecs = [
        %% Node load monitor (run-queue sampler behind busy/0). No
        %% dependency relationship with the rate limiter below.
        #{
            id => bondy_regulator_load,
            start => {bondy_regulator_load, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [bondy_regulator_load]
        },
        %% Node memory monitor (usage-vs-limit sampler behind high/0). Same
        %% standing as the load monitor: independent of the rate limiter below.
        #{
            id => bondy_regulator_memory,
            start => {bondy_regulator_memory, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [bondy_regulator_memory]
        },
        %% Keyed, GC'd token buckets (`bondy_regulator_rate_limit`), in a table
        %% borrowed from `bondy_connect_table_manager`.
        #{
            id => bondy_rate_limiter,
            start => {bondy_rate_limiter, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [bondy_rate_limiter]
        }
    ],
    {ok, {SupFlags, ChildSpecs}}.
