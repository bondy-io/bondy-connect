%% Samples the load admission gate against CPU use, injected with
%% `bondy-connect eval`. Measurement aid only; not product code.
%%
%% Every 100 ms (the gate's own sampling period): the gate status, the run
%% queue of the normal and of the dirty schedulers, the utilisation of the
%% normal schedulers since the previous tick, and the number of HELLOs that
%% reached the gate. One term per second goes to @@OUT@@, with the ticks
%% split by gate status:
%%   {busy|normal, Ticks, MeanUtilPct, MinUtilPct, TicksWithEmptyRunQueue,
%%    MeanNormalRunQueue, MeanDirtyRunQueue, Hellos}
Out = "@@OUT@@",
Hello = {bondy_wamp_protocol, admit_hello, 0},
S = erlang:system_info(schedulers),
Swt = fun() ->
    lists:foldl(
        fun({Id, A, T}, {AA, TT}) when Id =< S -> {AA + A, TT + T};
           (_, Acc) -> Acc
        end,
        {0, 0},
        erlang:statistics(scheduler_wall_time_all)
    )
end,
Busy = fun() ->
    try bondy_regulator_load:busy() of
        true -> busy;
        false -> normal
    catch
        error:undef -> normal
    end
end,
Hellos = fun() ->
    case erlang:trace_info(Hello, call_count) of
        {call_count, N} when is_integer(N) -> N;
        _ -> 0
    end
end,
Cpu = fun() ->
    case file:read_file("/proc/stat") of
        {ok, Bin} -> hd(binary:split(Bin, <<"\n">>));
        {error, _} -> <<>>
    end
end,
Fold = fun({St, Util, RqN, RqD, H}, Acc) ->
    {N, SumU, MinU, Empty, SumN, SumD, SumH} = maps:get(St, Acc, {0, 0, 100, 0, 0, 0, 0}),
    E = case RqN of 0 -> 1; _ -> 0 end,
    Acc#{St => {N + 1, SumU + Util, min(MinU, Util), Empty + E, SumN + RqN, SumD + RqD, SumH + H}}
end,
Tick = fun Tick(Fd, {A0, T0}, H0, Ticks, Sec) ->
    timer:sleep(100),
    {A1, T1} = Swt(),
    H1 = Hellos(),
    Util = case T1 - T0 of 0 -> 0; D -> (A1 - A0) * 100 div D end,
    Rqs = erlang:statistics(run_queue_lengths_all),
    {Normal, Dirty} = lists:split(S, Rqs),
    Row = {Busy(), Util, lists:sum(Normal), lists:sum(Dirty), H1 - H0},
    Now = erlang:system_time(second),
    case Now of
        Sec ->
            Tick(Fd, {A1, T1}, H1, [Row | Ticks], Sec);
        _ ->
            Agg = lists:foldl(Fold, #{}, Ticks),
            Line = #{
                t => Sec,
                cpu => Cpu(),
                by_status => [
                    {St, N, SumU div N, MinU, Empty, SumN div N, SumD div N, SumH}
                 || {St, {N, SumU, MinU, Empty, SumN, SumD, SumH}} <- maps:to_list(Agg)
                ]
            },
            io:format(Fd, "~0p.~n", [Line]),
            Tick(Fd, {A1, T1}, H1, [Row], Now)
    end
end,
case whereis(gate_sampler) of
    undefined ->
        spawn(fun() ->
            true = register(gate_sampler, self()),
            _ = erlang:system_flag(scheduler_wall_time, true),
            _ = erlang:trace_pattern(Hello, true, [call_count]),
            {ok, Fd} = file:open(Out, [append]),
            Tick(Fd, Swt(), Hellos(), [], erlang:system_time(second))
        end);
    _ ->
        already_running
end.
