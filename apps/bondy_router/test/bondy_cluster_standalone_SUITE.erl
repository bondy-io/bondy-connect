%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_cluster_standalone_SUITE).

-moduledoc """
Boots a standalone router (`[bondy_cluster, enabled]` false) next to a
clustered one, and asserts what clustering off changes: the standalone node
does not start Partisan, refuses connections on the address its peer service
would listen on, refuses `bondy.cluster.leave` with
`bondy.error.cluster_disabled`, and still becomes ready as a cluster of one
whose authentication fence passes with anti-entropy on (`db.oplog.aae`, which
every `bondy_ct` peer enables).
The clustered node is the control: the same probes find Partisan running, its
peer address accepting and `leave` reaching the membership check, so a probe
that cannot tell the modes apart fails there.

The `enabling` group restarts a node that wrote and truncated with clustering
disabled as the first node of a cluster that two nodes booted with clustering
enabled join, and asserts every write it kept reads back on all three and
every key it deleted stays deleted. Its negative case joins two nodes that
each truncated with clustering disabled, and asserts that each refuses to
install the other's snapshot (`source_behind_truncation`) while keeping its
own writes. That is the operator rule that a node that truncated alone joins
only nodes that never truncated: in `proofs/quint/specs/JoinInstall.qnt`, the
`_SoloJoinAny` instance violates `noStrandedRecord` and `_SoloClean`
holds it.

The `leaving` group restarts a node that left under
`cluster.automatic_leave`, and asserts that it refuses to start with the data
it left with (`left_cluster_with_data`), and that it starts, rejoins and reads
every write once its data directory is emptied. A return with the data is the
one `JoinInstall_Truncation_CompactMembers_Leave_JoinAny` shows stranding a
truncation record. The last member of a cluster leaves nobody, so it restarts
with its data, and a node that cannot write the marker does not leave.

WAMP and the bridge relay between standalone routers are covered by
`bondy_bridge_relay_rpc_SUITE`, whose nodes `bondy_ct:start_nodes/2` boots
standalone.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy.hrl").
-include("bondy_uris.hrl").

-export([all/0]).
-export([groups/0]).
-export([suite/0]).
-export([init_per_group/2]).
-export([end_per_group/2]).
-export([standalone_does_not_start_partisan/1]).
-export([standalone_peer_address_refuses/1]).
-export([standalone_is_a_ready_cluster_of_one/1]).
-export([standalone_refuses_leave/1]).
-export([standalone_partisan_config_is_bondys/1]).
-export([an_unauthenticated_clustered_node_refuses_to_start/1]).
-export([a_standalone_node_without_peer_authentication_starts/1]).
-export([an_exposed_peer_listener_that_authenticates_starts/1]).
-export([an_exposed_peer_listener_that_requires_certificates_starts/1]).
-export([nodes_that_share_a_peer_key_form_a_cluster/1]).
-export([nodes_with_different_peer_keys_do_not_form_a_cluster/1]).
-export([nodes_that_trust_each_others_cryptosign_key_form_a_cluster/1]).
-export([
    a_node_whose_cryptosign_key_is_not_trusted_does_not_form_a_cluster/1
]).
-export([a_node_with_a_certificate_of_another_ca_does_not_form_a_cluster/1]).
-export([nodes_with_mutual_tls_form_a_cluster/1]).
-export([nodes_on_ipv6_listen_addresses_form_a_cluster/1]).
-export([enabling_clustering_keeps_every_write/1]).
-export([nodes_that_truncated_alone_refuse_each_other/1]).
-export([a_node_that_left_refuses_to_start_with_its_data/1]).
-export([the_last_member_restarts_with_its_data/1]).
-export([a_node_that_cannot_write_the_marker_stays_a_member/1]).
-export([do_apply/2]).
-export([do_read/2]).
-export([do_truncate_main/0]).
-export([do_bootstrap_truncated_main_from/1]).

-define(CLUSTERED, [{[bondy_cluster, enabled], true}]).
-define(BAND, ~"com.bondy.enabling").
-define(AUTO_LEAVE, [
    {[bondy_cluster, enabled], true},
    {[bondy_router, automatic_leave], true}
]).
%% `bondy_ct` gives every node a peer key; a case that runs without peer
%% authentication sets no method.
-define(NO_PEER_AUTH, {[partisan, peer_auth_methods], []}).
-define(PEER_AUTH, [
    {[partisan, peer_auth_methods], [hmac_secret]},
    {[partisan, peer_auth_secret], ~"a key of the cluster under test."}
]).

suite() -> [{timetrap, {minutes, 15}}].

all() ->
    [{group, modes}, {group, gate}, {group, enabling}, {group, leaving}].

groups() ->
    [
        {modes, [], [
            standalone_does_not_start_partisan,
            standalone_peer_address_refuses,
            standalone_is_a_ready_cluster_of_one,
            standalone_refuses_leave,
            standalone_partisan_config_is_bondys,
            lone_clustered_node_is_fenced_and_held
        ]},
        {gate, [], [
            an_unauthenticated_clustered_node_refuses_to_start,
            a_standalone_node_without_peer_authentication_starts,
            an_exposed_peer_listener_that_authenticates_starts,
            an_exposed_peer_listener_that_requires_certificates_starts,
            nodes_that_share_a_peer_key_form_a_cluster,
            nodes_with_different_peer_keys_do_not_form_a_cluster,
            nodes_that_trust_each_others_cryptosign_key_form_a_cluster,
            a_node_whose_cryptosign_key_is_not_trusted_does_not_form_a_cluster,
            a_node_with_a_certificate_of_another_ca_does_not_form_a_cluster,
            nodes_with_mutual_tls_form_a_cluster,
            nodes_on_ipv6_listen_addresses_form_a_cluster
        ]},
        {enabling, [], [
            enabling_clustering_keeps_every_write,
            nodes_that_truncated_alone_refuse_each_other
        ]},
        {leaving, [], [
            a_node_that_left_refuses_to_start_with_its_data,
            the_last_member_restarts_with_its_data,
            a_node_that_cannot_write_the_marker_stays_a_member
        ]}
    ].

init_per_group(modes, Config) ->
    [Standalone, Clustered] = bondy_ct:start_nodes(
        [bondy_standalone1, {bondy_clustered1, ?CLUSTERED}], Config
    ),
    [{standalone, Standalone}, {clustered, Clustered} | Config];
init_per_group(gate, Config) ->
    Config;
init_per_group(enabling, Config) ->
    Config;
init_per_group(leaving, Config) ->
    Config.

end_per_group(modes, Config) ->
    bondy_ct:stop_cluster([
        ?config(standalone, Config), ?config(clustered, Config)
    ]);
end_per_group(gate, _Config) ->
    ok;
end_per_group(enabling, _Config) ->
    ok;
end_per_group(leaving, _Config) ->
    ok.

%% A clustered node that does not authenticate peers refuses to start with
%% `insecure_cluster_peer_plane`, whether its peer listener binds loopback or
%% another address: the listener runs code for any peer that connects. The
%% other address is 192.0.2.1 (TEST-NET-1, RFC 5737), which no host can bind.
%% A node that started Partisan before the gate would fail on the bind with
%% another reason, so the case also covers the order. The clustered node of the
%% `modes` group is the control: it binds loopback, holds the `bondy_ct` peer
%% key and starts.
an_unauthenticated_clustered_node_refuses_to_start(Config) ->
    [
        ?assertError(
            {exception,
                {error,
                    {bondy_router,
                        {bad_return,
                            {_,
                                {'EXIT', {
                                    {insecure_cluster_peer_plane,
                                        unauthenticated_peers},
                                    _
                                }}}}}},
                _},
            bondy_ct:start_nodes(
                [
                    {Name, [
                        {[bondy_cluster, enabled], true},
                        {[partisan, peer_ip], IP},
                        ?NO_PEER_AUTH
                    ]}
                ],
                Config
            )
        )
     || {Name, IP} <- [
            {bondy_loopback1, {127, 0, 0, 1}},
            {bondy_exposed1, {192, 0, 2, 1}}
        ]
    ].

%% A standalone node starts with the configuration that the gate refuses on a
%% clustered node: a peer address that is not loopback, peer discovery on, and
%% no peer authentication. The case above is the control: the same address
%% with clustering enabled refuses to start. The address is 192.0.2.1, which
%% no host can bind, so a node that started the peer listener would fail on
%% the bind. The node becomes ready and its authentication fence passes.
a_standalone_node_without_peer_authentication_starts(Config) ->
    Env = [
        {[bondy_cluster, enabled], false},
        {[partisan, peer_ip], {192, 0, 2, 1}},
        {[partisan, peer_discovery], #{enabled => true}},
        ?NO_PEER_AUTH
    ],
    [{_, Node, _} = S] = bondy_ct:start_nodes(
        [{bondy_standalone2, Env}], Config
    ),
    try
        ?assertNot(erpc:call(Node, bondy_cluster, enabled, [])),
        ?assertNot(
            erpc:call(Node, partisan_peer_auth, authenticates_peers, [])
        ),
        ?assertMatch(
            [#{ip := {192, 0, 2, 1}} | _],
            erpc:call(Node, partisan_config, listen_addrs, [])
        ),
        ?assertMatch(
            {ok, #{enabled := true}},
            erpc:call(Node, application, get_env, [partisan, peer_discovery])
        ),
        ?assertNot(runs_partisan(Node)),
        ?assert(erpc:call(Node, bondy_router_app, is_ready, [])),
        ?assertEqual(ok, fence(Node, 50))
    after
        bondy_ct:stop_cluster([S])
    end.

%% A clustered node that binds the wildcard address and requires peer
%% authentication starts. Its listener sends an authentication challenge as
%% the first frame. To a peer that answers with a frame of the cluster
%% protocol it sends an authentication error and closes the connection. The case covers the `hmac_secret` method
%% over TCP. Not covered: the other methods.
an_exposed_peer_listener_that_authenticates_starts(Config) ->
    Exposed = [
        {[bondy_cluster, enabled], true},
        {[partisan, peer_ip], {0, 0, 0, 0}}
        | ?PEER_AUTH
    ],
    [{_, Node, _} = S] = bondy_ct:start_nodes(
        [{bondy_exposed2, Exposed}], Config
    ),
    try
        #{listen_addrs := [#{port := Port} | _]} =
            erpc:call(Node, partisan, node_spec, []),
        {ok, Socket} = gen_tcp:connect(
            {127, 0, 0, 1}, Port, [binary, {packet, 4}, {active, false}], 2000
        ),
        ?assertMatch(
            {ok, <<"PAUTH1", 1, _/binary>>}, gen_tcp:recv(Socket, 0, 5000)
        ),
        ok = gen_tcp:send(
            Socket, term_to_binary({hello, 'intruder@127.0.0.1', undefined})
        ),
        ?assertEqual({ok, <<"PAUTH1", 4>>}, gen_tcp:recv(Socket, 0, 5000)),
        ?assertEqual({error, closed}, gen_tcp:recv(Socket, 0, 5000))
    after
        bondy_ct:stop_cluster([S])
    end.

%% A clustered node that binds the wildcard address with TLS and
%% `verify_peer` on both sides starts, with no `fail_if_no_peer_cert` in its
%% configuration: `bondy_config` sets it. Its listener refuses a client that
%% presents no certificate, and admits a client with a certificate of the
%% trusted CA. The case covers TLS 1.3. Not covered: two such nodes forming a
%% cluster.
an_exposed_peer_listener_that_requires_certificates_starts(Config) ->
    Dir = ssl_dir(filename:dirname(code:which(?MODULE))),
    File = fun(Who, Name) -> filename:join([Dir, Who, Name]) end,
    Exposed = [
        {[bondy_cluster, enabled], true},
        {[partisan, peer_ip], {0, 0, 0, 0}},
        ?NO_PEER_AUTH
        | mutual_tls(
            {
                File("server", "cert.pem"),
                File("server", "key.pem"),
                File("server", "cacerts.pem")
            },
            {
                File("client", "cert.pem"),
                File("client", "key.pem"),
                File("client", "cacerts.pem")
            }
        )
    ],
    [{_, Node, _} = S] = bondy_ct:start_nodes(
        [{bondy_exposed3, Exposed}], Config
    ),
    try
        ?assert(
            erpc:call(Node, partisan_peer_auth, requires_tls_certificates, [])
        ),
        #{listen_addrs := [#{port := Port} | _]} =
            erpc:call(Node, partisan, node_spec, []),
        {ok, _} = application:ensure_all_started(ssl),
        Opts = [
            binary,
            {packet, 4},
            {active, false},
            {verify, verify_none},
            {versions, ['tlsv1.3']},
            {server_name_indication, disable}
        ],
        {ok, NoCert} = ssl:connect({127, 0, 0, 1}, Port, Opts, 5000),
        ?assertMatch(
            {error, {tls_alert, {certificate_required, _}}},
            ssl:recv(NoCert, 0, 5000)
        ),
        {ok, WithCert} = ssl:connect(
            {127, 0, 0, 1},
            Port,
            [
                {certfile, File("client", "cert.pem")},
                {keyfile, File("client", "key.pem")}
                | Opts
            ],
            5000
        ),
        {ok, Frame} = ssl:recv(WithCert, 0, 5000),
        ?assertEqual({hello, Node}, binary_to_term(Frame))
    after
        bondy_ct:stop_cluster([S])
    end.

%% Two nodes that hold the same peer key and require peer authentication
%% form a cluster. The case below is its negative.
nodes_that_share_a_peer_key_form_a_cluster(Config) ->
    Env = ?CLUSTERED ++ ?PEER_AUTH,
    [N1, N2] =
        Nodes = bondy_ct:start_nodes([{cpa1, Env}, {cpa2, Env}], Config),
    try
        [
            ?assert(erpc:call(N, partisan_peer_auth, is_required, []))
         || {_, N, _} <- Nodes
        ],
        ok = bondy_ct:rejoin(N2, [N1, N2], 30000),
        ?assert(reaches(node_of(N1), node_of(N2))),
        ?assert(reaches(node_of(N2), node_of(N1)))
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% Two nodes that require peer authentication with different keys do not
%% form a cluster, whichever node dials: neither reaches the other over
%% Partisan and neither lists the other as a member. Each dial is held for
%% 10 seconds; a node retries a connection every second. Both nodes keep
%% running Partisan.
%% The case above is the control: the same join with one key forms a cluster.
%% Not covered: the `gossip_keyring` method, which the Partisan suites cover.
nodes_with_different_peer_keys_do_not_form_a_cluster(Config) ->
    Env = fun(Key) ->
        ?CLUSTERED ++
            [
                {[partisan, peer_auth_methods], [hmac_secret]},
                {[partisan, peer_auth_secret], Key}
            ]
    end,
    Nodes = bondy_ct:start_nodes(
        [
            {cpk1, Env(~"the first key of the test cluster.")},
            {cpk2, Env(~"the second key of the test cluster")}
        ],
        Config
    ),
    try
        ok = refused_both_ways(Nodes)
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% Two nodes under `cryptosign` that each list the other's public key form a
%% cluster. The case below is its negative.
nodes_that_trust_each_others_cryptosign_key_form_a_cluster(Config) ->
    [K1, K2] = [cryptosign_key() || _ <- [1, 2]],
    Trusted = #{peer_name(csg1) => pub(K1), peer_name(csg2) => pub(K2)},
    [N1, N2] =
        Nodes = bondy_ct:start_nodes(
            [
                {csg1, cryptosign_env(K1, Trusted)},
                {csg2, cryptosign_env(K2, Trusted)}
            ],
            Config
        ),
    try
        [
            ?assert(erpc:call(N, partisan_peer_auth, is_required, []))
         || {_, N, _} <- Nodes
        ],
        ok = bondy_ct:rejoin(N2, [N1, N2], 30000),
        ?assert(reaches(node_of(N1), node_of(N2))),
        ?assert(reaches(node_of(N2), node_of(N1)))
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% Under `cryptosign`, a node whose public key the other node does not list
%% does not form a cluster with it, whichever node dials, although it lists
%% the other node's key. Each dial is held for 10 seconds. The case above is
%% the control: with both keys listed the same join forms a cluster.
a_node_whose_cryptosign_key_is_not_trusted_does_not_form_a_cluster(Config) ->
    [K1, K2] = [cryptosign_key() || _ <- [1, 2]],
    Only1 = #{peer_name(csn1) => pub(K1)},
    Both = Only1#{peer_name(csn2) => pub(K2)},
    Nodes = bondy_ct:start_nodes(
        [{csn1, cryptosign_env(K1, Only1)}, {csn2, cryptosign_env(K2, Both)}],
        Config
    ),
    try
        ok = refused_both_ways(Nodes)
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% Under mutual TLS, a node whose certificate another CA signed does not form
%% a cluster with a node of the cluster CA, whichever node dials, although it
%% trusts the cluster CA. Each dial is held for 10 seconds. Both CAs come from
%% `deployment/cluster-ca-bootstrap.sh`. `nodes_with_mutual_tls_form_a_cluster`
%% is the control: with certificates of one CA the same join forms a cluster.
a_node_with_a_certificate_of_another_ca_does_not_form_a_cluster(Config) ->
    [Cluster, Other] = [
        cluster_ca(Dir, Config)
     || Dir <- ["cca-cluster-ca", "cca-other-ca"]
    ],
    {_, _, ClusterCa} = Cluster,
    {OtherCert, OtherKey, _} = Other,
    Stranger = {OtherCert, OtherKey, ClusterCa},
    Env = fun(Files) ->
        ?CLUSTERED ++
            [
                {[partisan, peer_ip], {127, 0, 0, 1}},
                ?NO_PEER_AUTH
                | mutual_tls(Files, Files)
            ]
    end,
    Nodes = bondy_ct:start_nodes(
        [{cca1, Env(Cluster)}, {cca2, Env(Stranger)}], Config
    ),
    try
        ok = refused_both_ways(Nodes)
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% Each node of the pair dials the other; after each dial the nodes stay
%% apart for 10 seconds: neither reaches the other over Partisan, neither
%% lists the other as a member, and both keep running Partisan.
refused_both_ways([{_, A, _}, {_, B, _}]) ->
    State = fun() ->
        {
            reaches(A, B),
            reaches(B, A),
            erpc:call(A, bondy_cluster, members, []),
            erpc:call(B, bondy_cluster, members, [])
        }
    end,
    Apart = {false, false, [A], [B]},
    ?assertEqual(Apart, State()),
    [
        begin
            Spec = erpc:call(To, partisan, node_spec, []),
            ok = erpc:call(From, partisan_peer_service, join, [Spec]),
            ?assertEqual(ok, hold(State, Apart, 10000))
        end
     || {From, To} <- [{B, A}, {A, B}]
    ],
    [?assert(runs_partisan(N)) || N <- [A, B]],
    ok.

cryptosign_key() ->
    partisan_peer_auth_cryptosign:generate_key().

pub(#{public_key := Public}) ->
    binary:encode_hex(Public).

cryptosign_env(#{private_key := Private}, Trusted) ->
    ?CLUSTERED ++
        [
            {[partisan, peer_auth_methods], [cryptosign]},
            {[partisan, peer_auth_cryptosign], #{
                private_key => binary:encode_hex(Private),
                trusted_peers => Trusted
            }}
        ].

%% The node name `bondy_ct` gives the peer `Name`: the host of the CT node,
%% which `bondy_ct:start_disterl/0` names.
peer_name(Name) ->
    ok = bondy_ct:start_disterl(),
    [_, Host] = string:split(atom_to_list(node()), "@"),
    list_to_binary(atom_to_list(Name) ++ "@" ++ Host).

%% A CA from `deployment/cluster-ca-bootstrap.sh` in `Dir` under the
%% `priv_dir`, with a certificate for 127.0.0.1, as
%% `{CertFile, KeyFile, CaCertFile}`. The script runs in the `priv_dir` with a
%% relative directory: OpenSSL refuses a path as long as the `priv_dir` of a
%% case run on its own ("File name too long"), and the script then exits 1
%% and leaves an empty certificate.
cluster_ca(Dir, Config) ->
    Root = filename:dirname(
        filename:dirname(ssl_dir(filename:dirname(code:which(?MODULE))))
    ),
    Script = filename:join([Root, "deployment", "cluster-ca-bootstrap.sh"]),
    Priv = ?config(priv_dir, Config),
    Out = os:cmd(
        "cd '" ++ Priv ++ "' && '" ++ Script ++ "' " ++ Dir ++
            " 127.0.0.1 >/dev/null 2>&1; echo $?"
    ),
    ?assertEqual("0\n", Out),
    Files = {
        filename:join([Priv, Dir, "127.0.0.1-cert.pem"]),
        filename:join([Priv, Dir, "127.0.0.1-key.pem"]),
        filename:join([Priv, Dir, "ca.pem"])
    },
    [?assert(filelib:file_size(F) > 0, F) || F <- tuple_to_list(Files)],
    Files.

%% `From` asks `To` for its name over Partisan. Partisan counts a client in
%% `partisan_peer_connections:is_connected/1` from its TCP connect and holds
%% every frame until the authentication phase succeeds, so a round trip, not
%% the connection count, shows that frames pass. Membership
%% (`bondy_cluster:members/0`, Partisan's member list) is the other signal.
reaches(From, To) ->
    erpc:call(From, partisan_rpc, call, [To, partisan, node, [], 2000]) =:= To.

%% Returns `ok` when `Fun` returns `Want` at every check for `Ms`
%% milliseconds, and `{violated, Got}` at the first check that it does not.
hold(Fun, Want, Ms) ->
    hold_until(Fun, Want, erlang:monotonic_time(millisecond) + Ms).

hold_until(Fun, Want, Deadline) ->
    Got = Fun(),
    case {Got =:= Want, erlang:monotonic_time(millisecond) >= Deadline} of
        {false, _} ->
            {violated, Got};
        {true, true} ->
            ok;
        {true, false} ->
            timer:sleep(200),
            hold_until(Fun, Want, Deadline)
    end.

%% Two nodes that verify each other's certificate, with no peer authentication
%% method, connect. `deployment/cluster-ca-bootstrap.sh` makes the cluster CA
%% and one certificate for 127.0.0.1, which both nodes present as server and
%% as client.
nodes_with_mutual_tls_form_a_cluster(Config) ->
    Files = cluster_ca("cluster-ca", Config),
    Env =
        ?CLUSTERED ++
            [
                {[partisan, peer_ip], {127, 0, 0, 1}},
                ?NO_PEER_AUTH
                | mutual_tls(Files, Files)
            ],
    [N1, N2] =
        Nodes = bondy_ct:start_nodes([{cmt1, Env}, {cmt2, Env}], Config),
    try
        [
            ?assertEqual(
                {true, false},
                {
                    erpc:call(
                        N, partisan_peer_auth, requires_tls_certificates, []
                    ),
                    erpc:call(N, partisan_peer_auth, is_required, [])
                }
            )
         || {_, N, _} <- Nodes
        ],
        ok = bondy_ct:rejoin(N2, [N1, N2], 30000),
        ?assert(reaches(node_of(N1), node_of(N2))),
        ?assert(reaches(node_of(N2), node_of(N1)))
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% Two nodes whose only peer listener is on the IPv6 loopback address connect.
%% The addresses are set as tuples, the form the `cluster.listen_addresses`
%% translation gives an IPv6 address.
nodes_on_ipv6_listen_addresses_form_a_cluster(Config) ->
    V6 = {0, 0, 0, 0, 0, 0, 0, 1},
    Env = fun() ->
        {ok, Socket} = gen_tcp:listen(0, [inet6, {ip, V6}]),
        {ok, {V6, Port}} = inet:sockname(Socket),
        ok = gen_tcp:close(Socket),
        ?CLUSTERED ++ [{[partisan, listen_addrs], [{V6, Port}]}]
    end,
    [N1, N2] =
        Nodes = bondy_ct:start_nodes([{cv61, Env()}, {cv62, Env()}], Config),
    try
        [
            ?assertMatch(
                #{listen_addrs := [#{ip := V6}]},
                erpc:call(N, partisan, node_spec, [])
            )
         || {_, N, _} <- Nodes
        ],
        ok = bondy_ct:rejoin(N2, [N1, N2], 30000)
    after
        bondy_ct:stop_cluster(Nodes)
    end.

standalone_does_not_start_partisan(Config) ->
    ?assertNot(runs_partisan(node_of(standalone, Config))),
    ?assert(runs_partisan(node_of(clustered, Config))).

standalone_peer_address_refuses(Config) ->
    ?assertEqual(
        {error, econnrefused}, connect_peer(node_of(standalone, Config))
    ),
    ?assertMatch({ok, _}, connect_peer(node_of(clustered, Config))).

standalone_is_a_ready_cluster_of_one(Config) ->
    Node = node_of(standalone, Config),
    ?assertNot(erpc:call(Node, bondy_cluster, enabled, [])),
    ?assertEqual(
        [erpc:call(Node, partisan, node, [])],
        erpc:call(Node, bondy_cluster, members, [])
    ),
    ?assert(erpc:call(Node, bondy_router_app, is_ready, [])),
    ?assert(
        erpc:call(Node, application, get_env, [bondy_oplog, aae_enabled]) =:=
            {ok, true}
    ),
    ?assertEqual(ok, fence(Node, 50)).

%% A node left on `cluster.enabled = on` with no other member is not a single
%% node: under the default `db.oplog.aae.fence.on_isolation = refuse` it never
%% certifies its security tables, and compaction holds with `no_members`.
lone_clustered_node_is_fenced_and_held(Config) ->
    ok = push_module(?config(clustered, Config)),
    Node = node_of(clustered, Config),
    ?assert(erpc:call(Node, bondy_cluster, enabled, [])),
    ?assertEqual(
        {ok, true},
        erpc:call(Node, application, get_env, [bondy_oplog, aae_enabled])
    ),
    ?assertEqual({error, temporarily_unavailable}, fence(Node, 50)),
    [Instance | _] = erpc:call(Node, ?MODULE, main_instances, []),
    ?assertEqual(
        {error, no_members},
        erpc:call(Node, bondy_oplog_compaction, compact, [Instance])
    ).

standalone_refuses_leave(Config) ->
    ?assertEqual(
        ~"bondy.error.cluster_disabled",
        leave_error_uri(node_of(standalone, Config), ~"nosuch@nowhere")
    ),
    ?assertNotEqual(
        ~"bondy.error.cluster_disabled",
        leave_error_uri(node_of(clustered, Config), ~"nosuch@nowhere")
    ).

%% Partisan's own default for `pid_encoding` is `true`; Bondy sets `false`. A
%% standalone node never starts Partisan, so only `bondy_config:init/1` can
%% have put Bondy's value into the configuration Partisan reads.
standalone_partisan_config_is_bondys(Config) ->
    [
        ?assertNot(erpc:call(N, partisan_config, get, [pid_encoding]))
     || N <- [node_of(standalone, Config), node_of(clustered, Config)]
    ].

%% N1 writes, deletes and truncates with clustering disabled, then restarts
%% with it enabled; N2 and N3 boot with clustering enabled, so they cannot
%% truncate before joining, and join N1.
enabling_clustering_keeps_every_write(Config) ->
    [N1, N2, N3] = up(
        bondy_ct:start_nodes(
            [cen1, {cen2, ?CLUSTERED}, {cen3, ?CLUSTERED}], Config
        )
    ),
    try
        {Kept, Removed} = write_and_remove(N1, ~"cen", 20),
        ?assertMatch({0, [_ | _]}, call(N1, do_truncate_main, [])),
        N1b = restart_clustered(N1, 1, Config),
        ok = bondy_ct:rejoin(N2, [N1b, N2], 30000),
        ok = bondy_ct:rejoin(N3, [N1b, N2, N3], 30000),
        ok = await_reads([N1b, N2, N3], Kept, Removed)
    after
        bondy_ct:stop_cluster(get(?MODULE))
    end.

%% Both nodes truncate with clustering disabled, then join: each holds events
%% in its truncation record the other never received, so neither may install
%% the other's snapshot, and neither loses its own writes.
nodes_that_truncated_alone_refuse_each_other(Config) ->
    [A, B] = up(bondy_ct:start_nodes([cneg1, cneg2], Config)),
    try
        {KeptA, _} = write_and_remove(A, ~"cnega", 10),
        {KeptB, _} = write_and_remove(B, ~"cnegb", 10),
        ?assertMatch({0, [_ | _]}, call(A, do_truncate_main, [])),
        ?assertMatch({0, [_ | _]}, call(B, do_truncate_main, [])),
        %% Periodic sync off: the scheduler would otherwise bootstrap an
        %% instance that only one node truncated from that node, after which
        %% the other node is no longer behind its truncation and the
        %% bootstrap below succeeds. The only sessions are the test's own.
        NoSync = [{[bondy_oplog, sync_interval_ms], 0}],
        Ab = restart_clustered(A, 1, NoSync, Config),
        Bb = restart_clustered(B, 2, NoSync, Config),
        ok = bondy_ct:rejoin(Bb, [Ab, Bb], 30000),
        ok = await_serving([Ab, Bb], 240),
        lists:foreach(
            fun({Node, Peer}) ->
                Results = call(
                    Node, do_bootstrap_truncated_main_from, [node_of(Peer)]
                ),
                ?assertNotEqual([], Results),
                [
                    ?assertMatch(
                        {_,
                            {bootstrap_catalogue_failed,
                                {source_behind_truncation, _}}},
                        R
                    )
                 || R <- Results
                ]
            end,
            [{Ab, Bb}, {Bb, Ab}]
        ),
        ok = await_reads([Ab], KeptA, []),
        ok = await_reads([Bb], KeptB, [])
    after
        bondy_ct:stop_cluster(get(?MODULE))
    end.

%% N1 leaves on its graceful stop while N2 is a member, so it writes the left
%% marker, N2 no longer counts it, and it refuses the restart with its data.
%% Standalone, it starts on that data, which it may use since it joins
%% nobody. With its data directory emptied it starts clustered, rejoins N2 and
%% installs every write N1 made before the leave. Covered: `automatic_leave` with one other member. Not covered: a
%% removal by another node's `bondy.cluster.leave`, which writes no marker on
%% the removed node.
a_node_that_left_refuses_to_start_with_its_data(Config) ->
    [N1, N2] = up(
        bondy_ct:start_nodes(
            [{cleft1, ?AUTO_LEAVE}, {cleft2, ?CLUSTERED}], Config
        )
    ),
    try
        ok = bondy_ct:rejoin(N2, [N1, N2], 30000),
        {Kept, Removed} = write_and_remove(N1, ~"cleft", 10),
        ok = await_reads([N2], Kept, Removed),
        ?assertError(
            {exception,
                {error,
                    {bondy_router,
                        {bad_return,
                            {_,
                                {'EXIT', {
                                    {left_cluster_with_data, _}, _
                                }}}}}},
                _},
            bondy_ct:restart_node(N1, 1, ?AUTO_LEAVE, Config, graceful)
        ),
        ?assertNot(lists:member(node_of(N1), members(N2))),
        DataDir = filename:join(?config(priv_dir, Config), "cleft1"),
        Marker = filename:join(DataDir, "left_cluster"),
        ?assert(filelib:is_regular(Marker)),
        [Ns] = bondy_ct:start_nodes(
            [{cleft1, [{[bondy_router, automatic_leave], true}]}], Config
        ),
        ok = push_module(Ns),
        put(?MODULE, [Ns, N2]),
        ok = await_reads([Ns], Kept, Removed),
        ok = bondy_ct:stop_node(Ns, halt),
        ?assert(filelib:is_regular(Marker)),
        ok = file:del_dir_r(DataDir),
        [N1b] = bondy_ct:start_nodes([{cleft1, ?AUTO_LEAVE}], Config),
        ok = push_module(N1b),
        put(?MODULE, [N1b, N2]),
        ok = bondy_ct:rejoin(N1b, [N2, N1b], 30000),
        ok = await_reads([N1b], Kept, Removed)
    after
        bondy_ct:stop_cluster(get(?MODULE))
    end.

%% A clustered node with no other member leaves nobody's count, so its leave
%% writes no marker, and it restarts with its data and reads its writes.
the_last_member_restarts_with_its_data(Config) ->
    [N1] = up(bondy_ct:start_nodes([{cleft3, ?AUTO_LEAVE}], Config)),
    try
        {Kept, Removed} = write_and_remove(N1, ~"clast", 10),
        N1b = restart_clustered(N1, 1, ?AUTO_LEAVE, Config),
        DataDir = filename:join(?config(priv_dir, Config), "cleft3"),
        ?assertNot(filelib:is_regular(filename:join(DataDir, "left_cluster"))),
        ok = await_reads([N1b], Kept, Removed)
    after
        bondy_ct:stop_cluster(get(?MODULE))
    end.

%% A directory stands where the marker's temporary file goes, so the left
%% marker cannot be written, whatever user runs the node: N1 does not leave, and N2 still counts it. The first
%% case is the control: there the leave removes N1 from N2's membership.
a_node_that_cannot_write_the_marker_stays_a_member(Config) ->
    [N1, N2] = up(
        bondy_ct:start_nodes(
            [{cleft4, ?AUTO_LEAVE}, {cleft5, ?CLUSTERED}], Config
        )
    ),
    DataDir = filename:join(?config(priv_dir, Config), "cleft4"),
    try
        ok = bondy_ct:rejoin(N2, [N1, N2], 30000),
        ok = file:make_dir(filename:join(DataDir, "left_cluster.tmp")),
        ok = bondy_ct:stop_node(N1, graceful),
        timer:sleep(3000),
        ?assert(lists:member(node_of(N1), members(N2))),
        ?assertNot(filelib:is_regular(filename:join(DataDir, "left_cluster")))
    after
        bondy_ct:stop_cluster(get(?MODULE))
    end.

members(S) ->
    erpc:call(node_of(S), bondy_cluster, members, []).

%% The directory of the test certificates, `config/_ssl` of the repository.
%% TLS 1.3 on the peer plane with `verify_peer` on both sides and no value for
%% `fail_if_no_peer_cert`. Each argument is `{CertFile, KeyFile, CaCertFile}`.
mutual_tls(Server, Client) ->
    Tls = fun({Cert, Key, CaCert}) ->
        [
            {verify, verify_peer},
            {certfile, Cert},
            {keyfile, Key},
            {cacertfile, CaCert},
            {versions, ['tlsv1.3']}
        ]
    end,
    [
        {[partisan, tls], true},
        {[partisan, tls_server_options], Tls(Server)},
        {[partisan, tls_client_options], Tls(Client)}
    ].

ssl_dir(Dir) ->
    Candidate = filename:join([Dir, "config", "_ssl"]),
    case {filelib:is_dir(Candidate), filename:dirname(Dir)} of
        {true, _} ->
            Candidate;
        {false, Dir} ->
            ct:fail(ssl_dir_not_found);
        {false, Parent} ->
            ssl_dir(Parent)
    end.

node_of({_, Node, _}) ->
    Node.

node_of(Key, Config) ->
    {_, Node, _} = ?config(Key, Config),
    Node.

leave_error_uri(Node, Name) ->
    Ctxt = erpc:call(Node, bondy_context, local_context, [?MASTER_REALM_URI]),
    M = erpc:call(
        Node, bondy_wamp_message, call, [1, #{}, ?BONDY_CLUSTER_LEAVE, [Name]]
    ),
    {reply, #error{error_uri = Uri}} =
        erpc:call(Node, bondy_wamp_api, handle_call, [M, Ctxt]),
    Uri.

%% The fence passes once the sync scheduler's first tick has certified the
%% security tables fresh.
fence(Node, 0) ->
    erpc:call(Node, bondy_auth, security_fence, []);
fence(Node, N) ->
    case erpc:call(Node, bondy_auth, security_fence, []) of
        ok ->
            ok;
        {error, _} ->
            timer:sleep(200),
            fence(Node, N - 1)
    end.

%% The suite's nodes are kept where `after` can stop them, whichever
%% incarnation is current.
up(Nodes) ->
    _ = [push_module(N) || N <- Nodes],
    put(?MODULE, Nodes),
    Nodes.

restart_clustered(S, Idx, Config) ->
    restart_clustered(S, Idx, [], Config).

restart_clustered({Name, _, _} = S, Idx, ExtraEnv, Config) ->
    New = bondy_ct:restart_node(S, Idx, ExtraEnv, Config, graceful),
    ok = push_module(New),
    put(?MODULE, lists:keyreplace(Name, 1, get(?MODULE), New)),
    New.

push_module({_, Node, _}) ->
    {Mod, Bin, File} = code:get_object_code(?MODULE),
    {module, Mod} = erpc:call(Node, code, load_binary, [Mod, File, Bin]),
    ok.

call(S, Fun, Args) ->
    erpc:call(node_of(S), ?MODULE, Fun, Args, 120000).

%% Writes `Count` keys on `S` and deletes every third one.
write_and_remove(S, Prefix, Count) ->
    Keys = [
        {<<Prefix/binary, "_", (integer_to_binary(I))/binary>>, I}
     || I <- lists:seq(1, Count)
    ],
    _ = [ok = call(S, do_apply, [K, {set, V}]) || {K, V} <- Keys],
    Removed = [K || {K, V} <- Keys, V rem 3 =:= 0],
    _ = [ok = call(S, do_apply, [K, clear]) || K <- Removed],
    {[{K, V} || {K, V} <- Keys, V rem 3 =/= 0], Removed}.

%% Polls until every node reads every kept value and no removed key, driving
%% the sync scheduler between attempts.
%% A restarted instance refuses to serve a peer (`refold_owed') until its
%% replay has presented every event its frontier does not claim. A bootstrap
%% against it is then refused for that reason, whatever else holds, so a test
%% of another refusal waits until every `main' instance serves.
await_serving(Nodes, 0) ->
    error({refold_still_owed, owing(Nodes)});
await_serving(Nodes, Tries) ->
    case owing(Nodes) of
        [] ->
            ok;
        _ ->
            timer:sleep(250),
            await_serving(Nodes, Tries - 1)
    end.

owing(Nodes) ->
    [
        {node_of(N), I}
     || N <- Nodes,
        I <- call(N, main_instances, []),
        erpc:call(node_of(N), bondy_oplog_instance, serving, [I]) =/= ok
    ].

await_reads(Nodes, Kept, Removed) ->
    await_reads(Nodes, Kept, Removed, 180).

await_reads(Nodes, Kept, Removed, Tries) ->
    Wanted =
        [{K, {ok, V}} || {K, V} <- Kept] ++
            [{K, {error, not_found}} || K <- Removed],
    Wrong = [
        {node_of(S), K, Got}
     || S <- Nodes,
        {K, Want} <- Wanted,
        {Got, Want1} <- [{value(call(S, do_read, [?BAND, K])), Want}],
        Got =/= Want1
    ],
    case {Wrong, Tries} of
        {[], _} ->
            ok;
        {_, 0} ->
            ct:fail({reads_did_not_converge, Wrong});
        _ ->
            _ = [trigger_sync(S) || S <- Nodes],
            timer:sleep(1000),
            await_reads(Nodes, Kept, Removed, Tries - 1)
    end.

trigger_sync(S) ->
    try
        erpc:call(node_of(S), bondy_oplog_sync_scheduler, trigger, [])
    catch
        _:_ -> ok
    end.

value({ok, {V, _Hlc}}) -> {ok, V};
value(Other) -> Other.

do_apply(Key, Op) ->
    bondy_db:apply(users_table(), ?BAND, Key, Op).

do_read(Band, Key) ->
    bondy_db:read(users_table(), Band, Key).

users_table() ->
    bondy_namespace_catalog:table(security_users).

%% Compacts and sweeps every main-DB instance until none holds a live event,
%% and returns the live events left with the instances holding a watermark.
do_truncate_main() ->
    do_truncate_main(30).

do_truncate_main(Tries) ->
    Main = main_instances(),
    _ = [bondy_oplog:compact(I) || I <- Main],
    _ = [bondy_oplog_instance:reclaim_stable_cells(I) || I <- Main],
    Live = lists:sum([bondy_oplog:size(I) || I <- Main]),
    case Live =:= 0 orelse Tries =:= 0 of
        true ->
            {Live, [
                I
             || I <- Main, bondy_oplog:current_watermark(I) =/= undefined
            ]};
        false ->
            timer:sleep(200),
            do_truncate_main(Tries - 1)
    end.

%% One catalogue install from `Peer` on every main-DB instance whose
%% truncation record is not empty.
do_bootstrap_truncated_main_from(Peer) ->
    Opts = application:get_env(bondy_oplog, sync_session_opts, #{}),
    [
        {I,
            await_exit(
                bondy_oplog_sync_session:start_bootstrap_catalogue(
                    I, Peer, Opts
                )
            )}
     || I <- main_instances(), bondy_oplog_registry:truncated(I) =/= #{}
    ].

await_exit({ok, Pid, Ref}) ->
    receive
        {'DOWN', Ref, process, Pid, Reason} -> Reason
    after 60_000 -> error({no_exit, Pid})
    end.

main_instances() ->
    Main = bondy_namespace_catalog:main_db_name(),
    [I || I <- bondy_oplog:list_instances(), bondy_oplog:db_of(I) =:= Main].

runs_partisan(Node) ->
    lists:keymember(
        partisan, 1, erpc:call(Node, application, which_applications, [])
    ).

%% The address the node's peer service listens on when it runs, read from the
%% node's own Partisan configuration.
connect_peer(Node) ->
    #{listen_addrs := [#{ip := IP, port := Port} | _]} =
        erpc:call(Node, partisan, node_spec, []),
    case gen_tcp:connect(IP, Port, [], 2000) of
        {ok, Socket} ->
            ok = gen_tcp:close(Socket),
            {ok, Port};
        Error ->
            Error
    end.
