%% Seeds password users, injected with `bondy-connect eval`. Measurement aid
%% only; not product code. The password is hashed once and the same
%% credential is stored for every user, so seeding does not pay one key
%% derivation per user; a login still pays the full verification. A user add
%% is a synchronous durable write, so @@WORKERS@@ processes add in parallel.
%% Progress goes to /tmp/seed_users.log, one term per line.
Realm = <<"@@REALM@@">>,
From = @@FROM@@,
To = @@TO@@,
Workers = @@WORKERS@@,
Pass = <<"@@PASS@@">>,
Log = fun(Term) ->
    file:write_file(
        "/tmp/seed_users.log", io_lib:format("~0p.~n", [Term]), [append]
    )
end,
Name = fun(I) -> <<"user", (integer_to_binary(I))/binary>> end,
spawn(fun() ->
    T0 = erlang:monotonic_time(millisecond),
    Since = fun() -> erlang:monotonic_time(millisecond) - T0 end,
    PWD = bondy_password:new(Pass, bondy_password:default_opts()),
    Add = fun(I) ->
        User = bondy_rbac_user:new(#{username => Name(I), password => PWD}),
        case bondy_rbac_user:add(Realm, User) of
            {ok, _} -> ok;
            {error, already_exists} -> ok;
            {error, Reason} -> Log({error, I, Reason})
        end,
        case I rem 10000 of
            0 -> Log({added, I, Since()});
            _ -> ok
        end
    end,
    Parent = self(),
    Pids = [
        spawn_monitor(fun() ->
            try
                lists:foreach(Add, lists:seq(From + K, To, Workers))
            catch
                Class:Reason:Stack -> Log({crashed, K, Class, Reason, Stack})
            end,
            Parent ! {finished, K}
        end)
     || K <- lists:seq(0, Workers - 1)
    ],
    _ = [receive {'DOWN', Ref, process, _, _} -> ok end || {_, Ref} <- Pids],
    {ok, Stored} = bondy_rbac_user:lookup(Realm, Name(To)),
    Log({done, To - From + 1, Since(),
        {password_verifies,
            bondy_password:verify_string(Pass, bondy_rbac_user:password(Stored))}})
end).
