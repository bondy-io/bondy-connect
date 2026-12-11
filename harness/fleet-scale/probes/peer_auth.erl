%% Run on one fleet node with @@VICTIM@@ set to another node's private IP.
%% Returns this node's peer authentication settings, and what the other
%% node's peer listener does with a client that holds no key: the first frame
%% must be the authentication challenge (<<"PAUTH1", 1, ...>>), a cluster
%% `hello` in its place must get the authentication error
%% (<<"PAUTH1", 4>>), and the listener must then close the connection.
%% The same frames are asserted by bondy_cluster_standalone_SUITE case
%% an_exposed_peer_listener_that_authenticates_starts.
Prefix = fun
    ({ok, <<P:7/binary, _/binary>>}) -> {ok, P};
    ({ok, B}) -> {ok, B};
    ({error, R}) -> {error, R}
end,
{ok, IP} = inet:parse_address("@@VICTIM@@"),
Family = case tuple_size(IP) of 4 -> inet; 8 -> inet6 end,
Port = partisan_config:get(peer_port),
Local = #{
    methods => partisan_peer_auth:methods(),
    required => partisan_peer_auth:is_required(),
    authenticates => partisan_peer_auth:authenticates_peers(),
    tls => partisan_config:get(tls)
},
Remote =
    case gen_tcp:connect(
        IP, Port, [Family, binary, {packet, 4}, {active, false}], 5000
    ) of
        {ok, S} ->
            First = Prefix(gen_tcp:recv(S, 0, 5000)),
            ok = gen_tcp:send(
                S, term_to_binary({hello, 'intruder@10.255.255.1', undefined})
            ),
            Reply = Prefix(gen_tcp:recv(S, 0, 5000)),
            Then = Prefix(gen_tcp:recv(S, 0, 5000)),
            ok = gen_tcp:close(S),
            #{first => First, reply => Reply, then => Then};
        {error, Reason} ->
            #{connect_error => Reason}
    end,
{Local, Remote}.
