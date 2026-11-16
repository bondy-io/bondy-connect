%% Per-second sync sampler for restart-sync.sh. Appends one Erlang term per
%% line to /tmp/rib_samples.log: readiness, run queue, sessions, RIB stubs,
%% and for each registry oplog instance its lifecycle, applied frontier,
%% in-flight sync sessions and mailbox lengths, plus sync telemetry counts.
Out = "/tmp/rib_samples.log",
%% restart-sync.sh rewrites this line to `All = true,` for an idle run, where
%% sampling every instance (not only the registry ones) is cheap.
All = false,
Counted = [
    {bondy_registry_rib, rebuild, 1},
    {bondy_registry_rib, restate, 4},
    {bondy_registry_rib, on_remote_merge, 2},
    {bondy_oplog_core_dispatcher, publish_bootstrap, 2},
    {bondy_oplog_core_dispatcher, publish_merge, 5},
    {bondy_oplog_core_dispatcher, publish, 4},
    {bondy_oplog_applier, commit_stage, 4}
],
Timed = [
    {bondy_registry_rib, restate, 4},
    {bondy_registry_rib, write_cell, 7},
    {bondy_db, fold_all, 4}
],
Safe = fun(F) -> try F() catch C:E -> {err, C, E} end end,
CntTab = rib_probe_counts,
Events = [
    [bondy_oplog, sync_scheduler, bootstrap, started],
    [bondy_oplog, sync_scheduler, bootstrap, ended],
    [bondy_oplog, sync_scheduler, live, started],
    [bondy_oplog, sync_scheduler, live, ended],
    [bondy_oplog, sync_scheduler, bootstrap_capped],
    [bondy_oplog, sync_scheduler, live_capped],
    [bondy_oplog, sync_scheduler, bootstrap_backoff_deferred],
    [bondy_oplog, sync_scheduler, bootstrap_retry_scheduled],
    [bondy_oplog, sync_scheduler, bootstrap_load_deferred],
    [bondy_oplog, sync_scheduler, live_load_deferred],
    [bondy_oplog, sync_scheduler, load_yield],
    [bondy_oplog, sync_scheduler, live_sync_skipped],
    [bondy_oplog, sync_scheduler, live_sync_poll],
    [bondy_oplog, sync_scheduler, rebootstrap_scheduled],
    [bondy_oplog, sync_scheduler, dispatch_bootstrap],
    [bondy_oplog, sync_session, frontier_gap],
    [bondy_oplog, sync, catalogue_bootstrap, complete],
    [bondy_oplog, sync, catalogue_bootstrap, ok],
    [bondy_oplog, sync, catalogue_bootstrap, error],
    [bondy_oplog, sync, catalogue_bootstrap, busy],
    [bondy_oplog, catalogue_snapshot, refused],
    [bondy_oplog, sync, ok],
    [bondy_oplog, sync, error]
],
IsReg = fun(Meta) ->
    case Meta of
        #{instance_id := <<"registry", _/binary>>} -> reg;
        #{instance_id := _} -> other;
        _ -> na
    end
end,
Handler = fun(Name, Meas, Meta, _) ->
    Tag = fun Tag(T) when is_tuple(T), tuple_size(T) > 0 -> Tag(element(1, T));
              Tag(A) when is_atom(A) -> A;
              Tag(_) -> other
          end,
    K = {Name, IsReg(Meta), Tag(maps:get(reason, Meta, none)),
         maps:get(peer, Meta, none), maps:get(kind, Meta, none)},
    ets:update_counter(CntTab, K, 1, {K, 0}),
    case Meas of
        #{duration := D} when is_integer(D) ->
            DK = {dur, Name, IsReg(Meta)},
            ets:update_counter(CntTab, DK, D, {DK, 0});
        _ ->
            ok
    end
end,
Top = fun() ->
    L = [
        {Q, P}
     || P <- erlang:processes(),
        {message_queue_len, Q} <- [erlang:process_info(P, message_queue_len)],
        Q > 200
    ],
    [
        {Q, erlang:process_info(P, [registered_name, initial_call, current_function]),
            case erlang:process_info(P, {dictionary, '$initial_call'}) of
                {_, IC} -> IC;
                _ -> undefined
            end}
     || {Q, P} <- lists:sublist(lists:reverse(lists:sort(L)), 6)
    ]
end,
Inst = fun() ->
    [
        begin
            {I,
                Safe(fun() -> bondy_oplog_instance:lifecycle_state(I) end),
                Safe(fun() -> bondy_oplog_instance:frontier(I) end),
                Safe(fun() -> bondy_oplog_sync_scheduler:inflight_for(I) end),
                Safe(fun() ->
                    {ok, M} = bondy_oplog_registry:lookup(I),
                    [
                        {K, element(2, erlang:process_info(P, message_queue_len))}
                     || {K, P} <- maps:to_list(M), is_pid(P), is_process_alive(P)
                    ]
                end)}
        end
     || I <- Safe(fun() -> bondy_oplog:list_instances() end),
        All orelse binary:match(I, <<"registry">>) =:= {0, 8}
    ]
end,
Loop = fun Loop(Fd) ->
    T0 = erlang:monotonic_time(millisecond),
    Row = #{
        t => erlang:system_time(millisecond),
        node => node(),
        traced => Safe(fun() -> erlang:trace(whereis(bondy_aae_reactor), true, [call, silent]) end),
        fence => Safe(fun() -> bondy_auth:security_fence() end),
        ready => Safe(fun() -> bondy_router_app:is_ready() end),
        run_queue => erlang:statistics(run_queue),
        sessions => Safe(fun() -> bondy_session:size() end),
        stubs => Safe(fun() -> ets:info(bondy_registry_rib_stubs, size) end),
        %% Bootstraps this node is serving to other nodes.
        served => Safe(fun() -> ets:info(bondy_oplog_catalogue_cursor_tab, size) end),
        sub_nodes => Safe(fun() ->
            bondy_registry_rib:realm_nodestrings(subscription, <<"com.leapsight.fleet">>)
        end),
        peers => Safe(fun() -> length(partisan:nodes()) end),
        sched => Safe(fun() ->
            maps:with(
                [current_load, load_yielding, current_inflight_total,
                 current_inflight_bootstraps, bootstrap_peer_strategy,
                 aae_max_concurrency, max_inflight_bootstraps, aae_load_adaptive,
                 interval_ms],
                gen_server:call(bondy_oplog_sync_scheduler, info, 800)
            )
        end),
        counts => ets:tab2list(CntTab),
        calls => [{M, element(2, erlang:trace_info(M, call_count))} || M <- Counted],
        reactor_time => [
            {M, [
                {C, S * 1000000 + Us}
             || {P, C, S, Us} <- element(2, erlang:trace_info(M, call_time)),
                P =:= whereis(bondy_aae_reactor)
            ]}
         || M <- Timed
        ],
        reductions => element(1, erlang:statistics(reductions)),
        top => Safe(Top),
        inst => Inst(),
        owes => case All of
            true ->
                [
                    {I, Safe(fun() -> bondy_oplog_instance:owes_install(I) end)}
                 || I <- Safe(fun() -> bondy_oplog:list_instances() end)
                ];
            false ->
                []
        end
    },
    io:format(Fd, "~0p.~n", [Row]),
    Took = erlang:monotonic_time(millisecond) - T0,
    timer:sleep(max(50, 1000 - Took)),
    Loop(Fd)
end,
case ets:whereis(CntTab) of
    undefined ->
        spawn(fun() ->
            _ = ets:new(CntTab, [named_table, public, set, {write_concurrency, true}]),
            _ = telemetry:detach(<<"rib-probe">>),
            ok = telemetry:attach_many(<<"rib-probe">>, Events, Handler, undefined),
            %% Call counts need no process flag. Call time is recorded only
            %% for a process with `call` set; the loop sets it, because the
            %% reactor may not be registered yet when a node has just booted.
            _ = [erlang:trace_pattern(M, true, [call_count]) || M <- Counted],
            _ = [erlang:trace_pattern(M, true, [call_time]) || M <- Timed],
            {ok, Fd} = file:open(Out, [append]),
            Loop(Fd)
        end);
    _ ->
        already_running
end.
