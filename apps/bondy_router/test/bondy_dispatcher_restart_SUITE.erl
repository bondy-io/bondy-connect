%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_dispatcher_restart_SUITE).
-moduledoc """
A restart of `bondy_oplog_core_dispatcher` keeps every subscription to the
`bondy_db` change feed, so the node-local reactors (`bondy_aae_reactor`,
`bondy_http_gateway`, `bondy_mcp_gateway`) keep receiving changes. Each case
kills the dispatcher, so run this suite in a VM of its own.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include("bondy_db_tables.hrl").

-compile([nowarn_export_all, export_all]).

-define(DISPATCHER, bondy_oplog_core_dispatcher).

all() ->
    [
        a_restart_keeps_every_subscription,
        a_merge_after_a_restart_reaches_the_reactor,
        a_merge_while_the_dispatcher_is_down_reaches_the_reactor,
        a_subscriber_that_dies_after_a_restart_is_dropped,
        a_subscriber_that_died_during_a_restart_is_dropped
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    Config.

end_per_suite(Config) ->
    {save_config, Config}.

%% The subscriptions of the reactors that `bondy_router` starts are all still
%% there after the dispatcher restarts.
a_restart_keeps_every_subscription(_) ->
    Before = ?DISPATCHER:subscription_count(),
    ?assert(Before > 0),
    ok = restart_dispatcher(),
    ?assertEqual(Before, ?DISPATCHER:subscription_count()).

%% A peer's change merged after the restart reaches `bondy_aae_reactor`: a
%% `security_sources` merge that replaces a different value raises the
%% reactor's conflict alarm, observed through its telemetry event. The first
%% merge, before the restart, shows the observation works.
a_merge_after_a_restart_reaches_the_reactor(_) ->
    with_conflict_handler(fun() ->
        ok = publish_source_merge(<<"com.test.before">>),
        ?assertEqual(ok, await_conflict(<<"com.test.before">>)),
        ok = restart_dispatcher(),
        ok = publish_source_merge(<<"com.test.after">>),
        ?assertEqual(ok, await_conflict(<<"com.test.after">>))
    end).

%% A merge published while no dispatcher runs still reaches the reactor: the
%% supervisor is suspended, so the dispatcher stays down during the publish.
a_merge_while_the_dispatcher_is_down_reaches_the_reactor(_) ->
    with_conflict_handler(fun() ->
        Sup = bondy_oplog_sup,
        Old = whereis(?DISPATCHER),
        ok = sys:suspend(Sup),
        try
            ok = kill_and_wait(Old),
            ok = publish_source_merge(<<"com.test.down">>),
            ?assertEqual(ok, await_conflict(<<"com.test.down">>))
        after
            ok = sys:resume(Sup)
        end,
        ok = await_new_dispatcher(Old)
    end).

%% The restarted dispatcher monitors the subscribers it kept, so one that dies
%% afterwards loses its subscription.
a_subscriber_that_dies_after_a_restart_is_dropped(_) ->
    {Pid, Before} = start_subscriber(),
    ok = restart_dispatcher(),
    ?assertEqual(Before, ?DISPATCHER:subscription_count()),
    ok = stop_subscriber(Pid),
    ?assertEqual(Before - 1, ?DISPATCHER:subscription_count()).

%% A subscriber that dies while no dispatcher runs has no one to tell. The
%% supervisor is suspended so the dispatcher stays down while it dies; the
%% restarted dispatcher must drop its subscription.
a_subscriber_that_died_during_a_restart_is_dropped(_) ->
    {Pid, Before} = start_subscriber(),
    Sup = bondy_oplog_sup,
    Old = whereis(?DISPATCHER),
    ok = sys:suspend(Sup),
    try
        ok = kill_and_wait(Old),
        ok = kill_and_wait(Pid)
    after
        ok = sys:resume(Sup)
    end,
    ok = await_new_dispatcher(Old),
    ?assertEqual(Before - 1, ?DISPATCHER:subscription_count()).

%% =============================================================================
%% HELPERS
%% =============================================================================

restart_dispatcher() ->
    Old = whereis(?DISPATCHER),
    ok = kill_and_wait(Old),
    await_new_dispatcher(Old).

kill_and_wait(Pid) ->
    Mon = erlang:monitor(process, Pid),
    true = exit(Pid, kill),
    receive
        {'DOWN', Mon, process, Pid, killed} -> ok
    after 5_000 -> error({not_killed, Pid})
    end.

await_new_dispatcher(Old) ->
    await_new_dispatcher(Old, 100).

await_new_dispatcher(_, 0) ->
    error(dispatcher_not_restarted);
await_new_dispatcher(Old, N) ->
    case whereis(?DISPATCHER) of
        New when is_pid(New), New =/= Old ->
            %% Returns once `init/1` has run, and after every message the
            %% new dispatcher received before this call.
            _ = sys:get_state(New),
            ok;
        _ ->
            ok = timer:sleep(50),
            await_new_dispatcher(Old, N - 1)
    end.

%% A process subscribed to the change feed, and the subscription count with it.
start_subscriber() ->
    Self = self(),
    Pid = spawn(fun() ->
        {ok, _} = bondy_oplog_core:subscribe(source_ns(), all),
        Self ! {subscribed, self()},
        receive
            stop -> ok
        end
    end),
    receive
        {subscribed, Pid} -> ok
    after 5_000 -> error(not_subscribed)
    end,
    {Pid, ?DISPATCHER:subscription_count()}.

stop_subscriber(Pid) ->
    ok = kill_and_wait(Pid),
    %% The dispatcher handles the subscriber's `DOWN` before this call returns.
    _ = sys:get_state(?DISPATCHER),
    ok.

source_ns() ->
    bondy_db:namespace(bondy_namespace_catalog:table(?BONDY_DB_SOURCE_TAB)).

%% Runs `Fun` with the reactor's conflict-alarm telemetry forwarded to this
%% process as `{merge_conflict, RealmUri}`.
with_conflict_handler(Fun) ->
    Self = self(),
    Handler = {?MODULE, merge_conflict},
    ok = telemetry:attach(
        Handler,
        [bondy, aae, merge_conflict],
        fun(_, _, #{realm_uri := Uri}, _) -> Self ! {merge_conflict, Uri} end,
        undefined
    ),
    try
        Fun()
    after
        _ = telemetry:detach(Handler)
    end.

publish_source_merge(RealmUri) ->
    Key = <<RealmUri/binary, 0, "k">>,
    bondy_oplog_core:publish_merge(source_ns(), Key, 0, {set, new}, old).

await_conflict(RealmUri) ->
    receive
        {merge_conflict, RealmUri} -> ok
    after 5_000 -> timeout
    end.
