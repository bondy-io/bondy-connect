%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

%% End-to-end RPC across a REAL bridge relay: two sovereign standalone routers
%% (`bondy_ct:start_nodes/2`: no Partisan, no replicated registry), the edge
%% dialing the core's `bridge_relay` listener and authenticating by
%% cryptosign. A callee registered on the edge is proxied into the core's
%% registry by the bridge, and a core-side caller's CALL crosses the bridge on
%% the dealer's entry-addressed forward path — the path a clustered suite can
%% never reach, since RIB routing node-addresses every cluster forward.
%%
%% Pinned here: the cluster-forward hop marker
%% (`bondy_telemetry:maybe_hop_trace/1`) is stamped on that path too —
%% the delivered INVOCATION details and BOTH legs' latency events carry
%% the SAME `bondyhop=` id with traceparent/baggage verbatim, and an
%% untraced call still carries nothing. The probe, caller, capture and
%% assertion machinery is `bondy_trace_context_SUITE`'s, reused
%% cross-module so the bridged path is held to exactly the assertions
%% the RIB path already passes.
%%
%% Not covered: the edge's network monitor. Standalone, the bridge client's
%% `bondy_cluster:monitor_network/1` subscribes to nothing, so no case here
%% delivers a `network_disconnected` signal.
-module(bondy_bridge_relay_rpc_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy.hrl").
-include("bondy_security.hrl").

-compile([export_all, nowarn_export_all]).

-define(CORE, bondy_bridge_rpc_core).
-define(EDGE, bondy_bridge_rpc_edge).
-define(REALM, <<"com.bondy.bridge_rpc">>).
-define(PROC, <<"com.bridge.rpc.echo">>).
-define(DEVICE, <<"ct_device">>).
-define(PUB_REALM, <<"com.bondy.bridge_pub">>).
-define(PUB_TOPIC, <<"com.bridge.pub.encoded">>).
-define(LATE_REALM, <<"com.bondy.bridge_late">>).
-define(EXT_REALM, <<"com.bondy.bridge_ext">>).
-define(CBOR_REALM, <<"com.bondy.bridge_cbor_call">>).
-define(CBOR_PROC, <<"com.bridge.rpc.cbor_echo">>).
-define(PPT_REALM, <<"com.bondy.bridge_ppt">>).
-define(PPT_PROC, <<"com.bridge.rpc.ppt">>).

all() ->
    [
        boot_loads_every_app_module,
        bridged_call_hop_trace,
        bridged_encoded_publish_keeps_payload,
        a_relayed_partial_from_an_older_release_is_checked_on_receipt,
        a_bridged_cbor_call_keeps_its_payload_both_ways,
        a_bridge_peer_cannot_set_the_ppt_attributes_of_an_invocation,
        registry_changes_after_the_bridge_opens_reach_the_core,
        crashing_server_redials_with_backoff,
        retry_budget_has_no_time_limit,
        a_lost_connection_keeps_the_client,
        a_bridge_with_ping_off_keeps_its_connection,
        a_silent_bridge_is_dropped_at_its_idle_timeout,
        a_silent_bridge_with_no_idle_timeout_stays_up,
        a_refused_session_redials_with_backoff,
        a_refused_dial_without_reconnect_stops_the_bridge,
        a_lost_connection_without_reconnect_stops_the_bridge
    ].

init_per_suite(Config) ->
    %% The core node declares a `bridge_relay` listener on an ephemeral
    %% port. Setting the inventory replaces the per-node default, so the
    %% `admin` entry is restated at port 0 — left out, the listener
    %% manager's default binds it at the fixed port 18081 and peers on
    %% this host race for it (see bondy_ct:node_env/2).
    Listeners = [
        {admin, #{
            transport => tcp,
            protocol => http,
            port => 0,
            start_phase => early,
            services => [admin_api, wamp_ws, admin, metrics]
        }},
        {bridge, #{transport => tcp, protocol => bridge_relay, port => 0}}
    ],
    Nodes = bondy_ct:start_nodes(
        [{?CORE, [{[bondy_router, listeners], Listeners}]}, ?EDGE],
        Config
    ),
    _ = [push_modules(N) || {_, N, _} <- Nodes],
    [{nodes, Nodes} | Config].

end_per_suite(Config) ->
    Nodes = proplists:get_value(nodes, Config, []),
    try
        bondy_ct:stop_cluster(Nodes)
    catch
        _:_ -> ok
    end,
    ok.

%% =============================================================================
%% CASES
%% =============================================================================

%% Every module of every application present at boot is LOADED on a
%% freshly booted node, so every atom those modules name is in the atom
%% table before the first `[safe]` wire decode (the bridge relay wire,
%% both ends). A release boot script loads ALL release apps before starting
%% any; under CT the `ensure_all_started` calls that precede
%% `bondy_router_sup:start_link/0` pull in the apps listed. This case does
%% NOT cover apps loaded later under CT/shell (bondy_mcp, bondy_mail, ...).
boot_loads_every_app_module(Config) ->
    Apps = [
        tuplespace,
        partisan,
        bondy_db,
        bondy_oplog,
        bondy_mst,
        bondy_wamp,
        bondy_router
    ],
    [
        begin
            Missing = erpc:call(N, ?MODULE, do_unloaded_modules, [Apps]),
            ?assertEqual({N, []}, {N, Missing})
        end
     || {_, N, _} <- proplists:get_value(nodes, Config)
    ],
    ok.

bridged_call_hop_trace(Config) ->
    [{_, Core, _}, {_, Edge, _}] = proplists:get_value(nodes, Config),
    #{public := Pub} = KeyPair = bondy_cryptosign:generate_key(),

    %% Peer error logs relayed to this process: on any failure below,
    %% the peers' crash reports land in the CT log next to the error.
    Self = self(),
    _ = [
        ok = erpc:call(N, ?MODULE, do_attach_log_relay, [Self])
     || N <- [Core, Edge]
    ],
    try
        bridged_call_hop_trace_steps(Core, Edge, KeyPair, Pub)
    catch
        Class:Reason:Stack ->
            ct:pal("peer error logs:~n~p", [flush_peer_logs()]),
            erlang:raise(Class, Reason, Stack)
    end.

bridged_call_hop_trace_steps(Core, Edge, KeyPair, Pub) ->
    %% Sovereign realms: the core's authenticates the bridge device by
    %% cryptosign (security ENABLED — the bridge authenticates for
    %% real); the edge's hosts the callee probe.
    ok = erpc:call(Core, ?MODULE, do_create_core_realm, [?REALM, Pub]),
    ok = erpc:call(
        Edge, bondy_trace_context_SUITE, do_create_open_realm, [?REALM]
    ),

    %% Callee on the edge, then the bridge: `proxy_existing` ships the
    %% registration to the core the moment the bridge session opens.
    ok = erpc:call(
        Edge,
        bondy_trace_context_SUITE,
        do_start_yielding_callee,
        [?REALM, [?PROC]]
    ),
    Port = erpc:call(Core, ranch, get_port, [bridge]),
    ok = erpc:call(Edge, ?MODULE, do_add_bridge, [Port, ?REALM, KeyPair]),

    %% The core holds a proxy entry (a bridge_relay-typed local
    %% entry) for the edge's registration.
    ok = wait_proxy_registration(Core, ?REALM, ?PROC, Edge),

    Self = self(),
    _ = [
        ok =
            erpc:call(
                N,
                bondy_trace_context_SUITE,
                do_attach_latency_capture,
                [Self]
            )
     || N <- [Core, Edge]
    ],
    try
        %% One traced + one plain CALL from the core-side caller.
        ok = erpc:call(
            Core, bondy_trace_context_SUITE, do_call_pair, [?REALM, ?PROC]
        ),

        %% The INVOCATION delivered on the edge carries the hop-prefixed
        %% tracestate with traceparent/baggage verbatim; the untraced
        %% call carries nothing — the exact cross-node contract.
        ok = bondy_trace_context_SUITE:assert_cross_call_trace_pair(Edge),

        %% Four latency events (2 calls x 2 legs). The traced pair:
        %% call leg on the core, invocation leg on the edge, both
        %% carrying the SAME hop id (minted once at the forward seat).
        Events = bondy_trace_context_SUITE:collect_latency(?PROC, 4),
        Traced = [
            {N, M}
         || {N, #{trace := T} = M} <- Events, map_size(T) > 0
        ],
        ?assertEqual(
            lists:sort([{Core, call}, {Edge, invocation}]),
            lists:sort([{N, maps:get(kind, M)} || {N, M} <- Traced])
        ),
        [HopA, HopB] = [
            bondy_trace_context_SUITE:assert_hop_trace(maps:get(trace, M))
         || {_, M} <- Traced
        ],
        ?assertEqual(HopA, HopB),
        Untraced = [M || {_, #{trace := T} = M} <- Events, map_size(T) == 0],
        ?assertEqual(2, length(Untraced))
    after
        lists:foreach(
            fun(N) ->
                try
                    erpc:call(
                        N,
                        bondy_trace_context_SUITE,
                        do_detach_latency_capture,
                        []
                    )
                catch
                    _:_ -> ok
                end
            end,
            [Core, Edge]
        )
    end.

%% A PUBLISH from a JSON or CBOR client on the edge arrives with its payload
%% still encoded; the core re-publishes it from its arguments, so a core-side
%% subscriber must receive the payload the edge client sent.
bridged_encoded_publish_keeps_payload(Config) ->
    [{_, Core, _}, {_, Edge, _}] = proplists:get_value(nodes, Config),
    #{public := Pub} = KeyPair = bondy_cryptosign:generate_key(),
    ok = erpc:call(Core, ?MODULE, do_create_core_realm, [?PUB_REALM, Pub]),
    ok = erpc:call(
        Edge, bondy_trace_context_SUITE, do_create_open_realm, [?PUB_REALM]
    ),
    ok = erpc:call(
        Core, ?MODULE, do_subscribe_relay, [?PUB_REALM, ?PUB_TOPIC, self()]
    ),
    Port = erpc:call(Core, ranch, get_port, [bridge]),
    Topics = [#{uri => ?PUB_TOPIC, match => <<"exact">>, direction => out}],
    ok = erpc:call(
        Edge,
        ?MODULE,
        do_add_bridge,
        [Port, ?PUB_REALM, KeyPair, <<"ct_pub_bridge">>, Topics]
    ),
    try
        lists:foreach(
            fun(Enc) ->
                #event{args = Args, kwargs = KWArgs} =
                    publish_until_received(Edge, Enc, 50),
                ?assertEqual([atom_to_binary(Enc)], Args),
                ?assertEqual(#{<<"k">> => 1}, KWArgs)
            end,
            [json, cbor]
        )
    after
        _ = erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [
            <<"ct_pub_bridge">>
        ])
    end.

%% A router on an earlier release relays a CBOR partial without its item count
%% (`{cbor, Tail}`), the shape every release puts in a frame. The frames here
%% are built as such a router builds them and written to the edge client's
%% socket: a valid one is delivered on the core, and each malformed tail
%% (truncated, three items, one item then garbage) drops that one message.
%% The last valid frame arrives on the same connection, so it stayed up; before
%% the check, a malformed PUBLISH tail aborted the connection. The new-release
%% direction is `bridged_encoded_publish_keeps_payload`, which fails if a send
%% site leaves the count in the frame (the receiver refuses `{cbor, _, _}`).
a_relayed_partial_from_an_older_release_is_checked_on_receipt(Config) ->
    [{_, Core, _}, {_, Edge, _}] = proplists:get_value(nodes, Config),
    Topic = <<"com.bridge.pub.external">>,
    Name = <<"ct_external_bridge">>,
    #{public := Pub} = KeyPair = bondy_cryptosign:generate_key(),
    ok = erpc:call(Core, ?MODULE, do_create_core_realm, [?EXT_REALM, Pub]),
    ok = erpc:call(
        Edge, bondy_trace_context_SUITE, do_create_open_realm, [?EXT_REALM]
    ),
    ok = erpc:call(
        Core, ?MODULE, do_subscribe_relay, [?EXT_REALM, Topic, self()]
    ),
    Port = erpc:call(Core, ranch, get_port, [bridge]),
    ok = erpc:call(
        Edge, ?MODULE, do_add_bridge, [Port, ?EXT_REALM, KeyPair, Name, []]
    ),
    Frame = fun(Tail) ->
        Publish = #publish{
            request_id = 1,
            options = #{},
            topic_uri = Topic,
            partial = {cbor, Tail}
        },
        {forward, undefined, Publish, #{}}
    end,
    Valid = fun(Arg) ->
        Bin = bondy_wamp_cbor:encode(
            [?PUBLISH, 1, #{}, Topic, [Arg], #{~"k" => 1}]
        ),
        {_, Tail, 2} = bondy_wamp_cbor:decode_head(Bin, 4),
        Frame(Tail)
    end,
    Malformed = [
        Frame(T)
     || T <- [
            <<16#59, 0>>, <<16#81, 1, 16#81, 2, 16#81, 3>>, <<16#81, 1, 16#FF>>
        ]
    ],
    try
        Client = erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name]),
        Frames = [Valid(~"first")] ++ Malformed ++ [Valid(~"last")],
        ok = erpc:call(
            Edge,
            ?MODULE,
            do_send_raw_session_messages,
            [Name, ?EXT_REALM, Frames]
        ),
        ?assertEqual(
            [[~"first"], [~"last"]],
            [receive_core_event_args(Topic) || _ <- [1, 2]]
        ),
        receive
            {core_event, #event{} = Unexpected} ->
                error({unexpected_event, Unexpected})
        after 1000 ->
            ok
        end,
        ?assertEqual(
            Client, erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name])
        )
    after
        _ = erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [Name])
    end.

%% A CBOR CALL decoded off the wire on the core reaches the edge callee with
%% its payload as it arrived ({cbor, _, 2}), and the callee's CBOR YIELD, also
%% off the wire, returns to the core caller the same way. The CALL leg is the
%% only check on the server's send site (`handle_out/4`) and the client's
%% receive path; the YIELD leg checks the client's send site and the server's
%% non-PUBLISH receive. Before the call, one malformed frame goes each way (an
%% INVOCATION to the client, a CALL to the server): each side logs that it
%% dropped its frame (the warnings are relayed from the peers), the client
%% process is the same afterwards, and the call still completes on that
%% connection. A missed `to_external/1` raises `function_clause` in the
%% receiver's `from_external_partial/1`, and the call never completes. Edge
%% callers cannot reach core callees: the bridge proxies registrations from
%% edge to core only.
a_bridged_cbor_call_keeps_its_payload_both_ways(Config) ->
    [{_, Core, _}, {_, Edge, _}] = proplists:get_value(nodes, Config),
    Name = <<"ct_cbor_call_bridge">>,
    #{public := Pub} = KeyPair = bondy_cryptosign:generate_key(),
    ok = erpc:call(Core, ?MODULE, do_create_core_realm, [?CBOR_REALM, Pub]),
    ok = erpc:call(
        Edge, bondy_trace_context_SUITE, do_create_open_realm, [?CBOR_REALM]
    ),
    ok = erpc:call(
        Edge, ?MODULE, do_start_cbor_echo_callee, [
            ?CBOR_REALM, ?CBOR_PROC, self()
        ]
    ),
    Port = erpc:call(Core, ranch, get_port, [bridge]),
    ok = erpc:call(
        Edge, ?MODULE, do_add_bridge, [Port, ?CBOR_REALM, KeyPair, Name, []]
    ),
    try
        ok = wait_proxy_registration(Core, ?CBOR_REALM, ?CBOR_PROC, Edge),
        Client = erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name]),
        Self = self(),
        _ = [
            ok = erpc:call(N, ?MODULE, do_attach_log_relay, [Self])
         || N <- [Core, Edge]
        ],
        Bad = <<16#81, 1, 16#FF>>,
        BadInvocation = #invocation{
            request_id = 1,
            registration_id = 1,
            details = #{},
            partial = {cbor, Bad}
        },
        ok = erpc:call(
            Core,
            ?MODULE,
            do_send_raw_to_client,
            [?CBOR_REALM, [{forward, undefined, BadInvocation, #{}}]]
        ),
        BadCall = #call{
            request_id = 1,
            options = #{},
            procedure_uri = ?CBOR_PROC,
            partial = {cbor, Bad}
        },
        ok = erpc:call(
            Edge,
            ?MODULE,
            do_send_raw_session_messages,
            [Name, ?CBOR_REALM, [{forward, undefined, BadCall, #{}}]]
        ),
        Deadline = erlang:monotonic_time(millisecond) + 10000,
        ok = await_drop_warnings([Edge, Core], Deadline),
        Result = erpc:call(Core, ?MODULE, do_cbor_call, [
            ?CBOR_REALM, ?CBOR_PROC
        ]),
        receive
            {edge_invocation, Partial, Args, KwArgs} ->
                ?assertMatch({cbor, _, 2}, Partial),
                ?assertEqual([~"cbor"], Args),
                ?assertEqual(#{~"k" => 1}, KwArgs)
        after 10000 ->
            error(no_edge_invocation)
        end,
        ?assertMatch({{cbor, _, 2}, [~"cbor"], #{~"k" := 1}}, Result),
        ?assertEqual(
            Client, erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name])
        )
    after
        _ = [
            erpc:call(N, logger, remove_handler, [ct_bridge_log_relay])
         || N <- [Core, Edge]
        ],
        _ = erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [Name])
    end.

%% Two frames a bridge peer writes by hand, each with the JSON payload `[1, 2]`.
%% A CALL to the core whose options carry `ppt_scheme` fails the PPT check on
%% receipt: the core logs that it dropped it, and the connection stays up. A
%% CALL to the edge callee whose options carry no `ppt_scheme`, but whose
%% `'$private'.invocation_details` does, passes the check; the INVOCATION the
%% edge builds takes its PPT attributes from the CALL's options, so it carries
%% none and encodes for a msgpack callee as `[1, 2]`. Before, the INVOCATION
%% copied `ppt_scheme` from `'$private'`, and its msgpack encode raised, which
%% closes a msgpack callee's connection. The callee is an in-VM session that
%% hands each INVOCATION to this process, which encodes it as a msgpack
%% transport does (`bondy_wamp_encoding:encode/2`); no socket is involved, as
%% the peer nodes run no client listener.
a_bridge_peer_cannot_set_the_ppt_attributes_of_an_invocation(Config) ->
    [{_, Core, _}, {_, Edge, _}] = proplists:get_value(nodes, Config),
    Name = <<"ct_ppt_bridge">>,
    #{public := Pub} = KeyPair = bondy_cryptosign:generate_key(),
    ok = erpc:call(Core, ?MODULE, do_create_core_realm, [?PPT_REALM, Pub]),
    ok = erpc:call(
        Edge, bondy_trace_context_SUITE, do_create_open_realm, [?PPT_REALM]
    ),
    {CalleeRef, RegId} = erpc:call(
        Edge, ?MODULE, do_start_reporting_callee, [
            ?PPT_REALM, ?PPT_PROC, self()
        ]
    ),
    Port = erpc:call(Core, ranch, get_port, [bridge]),
    ok = erpc:call(
        Edge, ?MODULE, do_add_bridge, [Port, ?PPT_REALM, KeyPair, Name, []]
    ),
    Payload = {json, <<"[1,2]]">>},
    try
        ok = wait_proxy_registration(Core, ?PPT_REALM, ?PPT_PROC, Edge),
        Client = erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name]),
        ok = erpc:call(Core, ?MODULE, do_attach_log_relay, [self()]),
        PptCall = #call{
            request_id = 1,
            options = #{ppt_scheme => ~"x"},
            procedure_uri = ?PPT_PROC,
            partial = Payload
        },
        ok = erpc:call(
            Edge,
            ?MODULE,
            do_send_raw_session_messages,
            [Name, ?PPT_REALM, [{forward, undefined, PptCall, #{}}]]
        ),
        ok = await_drop_warnings(
            [Core], erlang:monotonic_time(millisecond) + 10000
        ),
        PrivateCall = #call{
            request_id = 1,
            options = #{
                '$private' => #{
                    call_id => 1,
                    registration_id => RegId,
                    invocation_details => #{ppt_scheme => ~"x"}
                }
            },
            procedure_uri = ?PPT_PROC,
            partial = Payload
        },
        Caller = erpc:call(Core, bondy_ref, new, [internal, self()]),
        ok = erpc:call(
            Core,
            ?MODULE,
            do_send_raw_to_client,
            [
                ?PPT_REALM,
                [{forward, CalleeRef, PrivateCall, #{from => Caller}}]
            ]
        ),
        Invocation =
            receive
                {edge_invocation, #invocation{} = I} -> I
            after 10000 ->
                error(no_edge_invocation)
            end,
        ?assertMatch(
            {[#invocation{args = [1, 2]} = Encoded], <<>>} when
                not is_map_key(ppt_scheme, Encoded#invocation.details),
            bondy_wamp_encoding:decode(
                {ws, binary, msgpack},
                iolist_to_binary(
                    bondy_wamp_encoding:encode(Invocation, msgpack)
                )
            )
        ),
        ?assertEqual(
            Client, erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name])
        )
    after
        _ = erpc:call(Core, logger, remove_handler, [ct_bridge_log_relay]),
        _ = erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [Name])
    end.

%% @private A callee on this node for `Proc` that sends each INVOCATION it
%% receives to `To`. Returns its ref and its registration id.
do_start_reporting_callee(RealmUri, Proc, To) ->
    Parent = self(),
    Pid = spawn(fun() ->
        Session0 = bondy_session:new(RealmUri, #{
            peer => {{127, 0, 0, 1}, 10997},
            authid => <<"pptcallee">>,
            authmethod => ?WAMP_ANON_AUTH,
            is_anonymous => true,
            security_enabled => false,
            authroles => [<<"anonymous">>],
            roles => #{callee => #{}}
        }),
        {ok, Session} = bondy_session:store(Session0),
        Ref = bondy_ref:new(client, self(), bondy_session:id(Session)),
        {ok, RegId} = bondy_dealer:register(Proc, #{}, RealmUri, Ref),
        Parent ! {self(), {Ref, RegId}},
        reporting_loop(To)
    end),
    receive
        {Pid, Result} -> Result
    after 5000 -> error(callee_start_timeout)
    end.

reporting_loop(To) ->
    receive
        {?BONDY_REQ, _, _, #invocation{} = I} ->
            To ! {edge_invocation, I},
            reporting_loop(To)
    end.

%% @private Waits for each of `Nodes` to relay the warning a bridge connection
%% logs when it drops a relayed message whose payload fails the WAMP ingress
%% check. One loop waits for all of them, as their warnings arrive in no set
%% order; the receive selects them, so other relayed events stay queued.
await_drop_warnings([], _Deadline) ->
    ok;
await_drop_warnings(Nodes, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {peer_log, Node, #{
            msg :=
                {report, #{
                    description :=
                        "Dropped a relayed message whose payload fails the "
                        "WAMP ingress check"
                }}
        }} ->
            await_drop_warnings(lists:delete(Node, Nodes), Deadline)
    after Timeout ->
        error({no_drop_warning, Nodes})
    end.

%% @private A callee on this node for `Proc` that reports each INVOCATION to
%% `To` (its partial and its decoded payload) and answers with a YIELD of the
%% same payload, encoded in CBOR and decoded off the wire, so the YIELD keeps
%% its payload as it arrived.
do_start_cbor_echo_callee(RealmUri, Proc, To) ->
    Parent = self(),
    Pid = spawn(fun() ->
        Session0 = bondy_session:new(RealmUri, #{
            peer => {{127, 0, 0, 1}, 10995},
            authid => <<"cborcallee">>,
            authmethod => ?WAMP_ANON_AUTH,
            is_anonymous => true,
            security_enabled => false,
            authroles => [<<"anonymous">>],
            roles => #{callee => #{}}
        }),
        {ok, Session} = bondy_session:store(Session0),
        Ref = bondy_ref:new(client, self(), bondy_session:id(Session)),
        {ok, _} = bondy_dealer:register(
            Proc, #{invoke => ~"single"}, RealmUri, Ref
        ),
        Ctxt = bondy_context:new(
            bondy_session:peer(Session), {ws, binary, cbor}, #{
                session => Session
            }
        ),
        Parent ! {self(), ready},
        cbor_echo_loop(To, Ctxt)
    end),
    receive
        {Pid, ready} -> ok
    after 5000 -> error(callee_start_timeout)
    end.

cbor_echo_loop(To, Ctxt) ->
    receive
        {?BONDY_REQ, _, _, #invocation{} = I} ->
            Full = bondy_wamp_message:decode_partial(I),
            Args = Full#invocation.args,
            KwArgs = Full#invocation.kwargs,
            To ! {edge_invocation, bondy_wamp_message:partial(I), Args, KwArgs},
            Yield = off_the_wire(
                bondy_wamp_message:yield(
                    I#invocation.request_id, #{}, Args, KwArgs
                )
            ),
            {ok, _} = bondy_router:forward(Yield, Ctxt),
            cbor_echo_loop(To, Ctxt)
    end.

%% @private A CBOR CALL decoded off the wire, forwarded from this node; returns
%% the RESULT's partial and its decoded payload.
do_cbor_call(RealmUri, Proc) ->
    Call = off_the_wire(
        bondy_wamp_message:call(1, #{}, Proc, [~"cbor"], #{~"k" => 1})
    ),
    {cbor, _, 2} = bondy_wamp_message:partial(Call),
    %% A stored session whose transport is this process, so the RESULT
    %% comes back here.
    Session0 = bondy_session:new(RealmUri, #{
        peer => {{127, 0, 0, 1}, 10996},
        authid => <<"cborcaller">>,
        authmethod => ?WAMP_ANON_AUTH,
        is_anonymous => true,
        security_enabled => false,
        authroles => [<<"anonymous">>],
        roles => #{caller => #{}}
    }),
    {ok, Session} = bondy_session:store(Session0),
    Ctxt = bondy_context:new(
        bondy_session:peer(Session), {ws, binary, cbor}, #{session => Session}
    ),
    {ok, _} = bondy_router:forward(Call, Ctxt),
    receive
        {?BONDY_REQ, _, _, #result{} = R} ->
            Full = bondy_wamp_message:decode_partial(R),
            {
                bondy_wamp_message:partial(R),
                Full#result.args,
                Full#result.kwargs
            }
    after 10000 ->
        error(no_result)
    end.

off_the_wire(M) ->
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, cbor)),
    {[Decoded], <<>>} = bondy_wamp_encoding:decode({ws, binary, cbor}, Bin),
    Decoded.

%% @private As `do_send_raw_session_messages/3`, toward the client: writes
%% each payload to the socket of the bridge server connection that holds
%% `RealmUri`'s session. The server's state is read by position: `transport`
%% is its 3rd element, `socket` the 5th and `sessions_by_realm` the 16th
%% (`bondy_bridge_relay_server`'s `#state{}`).
do_send_raw_to_client(RealmUri, Payloads) ->
    States = [
        S
     || Pid <- ranch:procs(bridge, connections),
        {_, S} <- [sys:get_state(Pid)],
        element(1, S) =:= state,
        maps:is_key(RealmUri, element(16, S))
    ],
    [S] = States,
    Transport = element(3, S),
    Socket = element(5, S),
    SessionId = maps:get(RealmUri, element(16, S)),
    lists:foreach(
        fun(Payload) ->
            ok = Transport:send(
                Socket, term_to_binary({session_message, SessionId, Payload})
            )
        end,
        Payloads
    ).

%% @private
receive_core_event_args(Topic) ->
    receive
        {core_event, #event{args = Args}} -> Args
    after 10000 ->
        error({no_core_event, Topic})
    end.

%% @private Writes each payload to the bridge client's socket as a
%% `session_message` frame of `RealmUri`'s session, encoded as every release
%% encodes one (`term_to_binary/1`, the socket is `{packet, 4}`), bypassing the
%% client's own send path. Waits for the session to open first. The client's
%% state is read by position: `transport` is its 2nd element, `socket` the 5th
%% and `sessions_by_realm` the 15th (`bondy_bridge_relay_client`'s `#state{}`).
do_send_raw_session_messages(Name, RealmUri, Payloads) ->
    Pid = do_bridge_child_pid(Name),
    State = fun() ->
        {_, S} = sys:get_state(Pid),
        state = element(1, S),
        S
    end,
    ok = wait_until(
        fun() -> maps:is_key(RealmUri, element(15, State())) end,
        {bridge_session, Name},
        erlang:monotonic_time(millisecond) + 30000
    ),
    S = State(),
    Transport = element(2, S),
    Socket = element(5, S),
    SessionId = maps:get(RealmUri, element(15, S)),
    lists:foreach(
        fun(Payload) ->
            ok = Transport:send(
                Socket, term_to_binary({session_message, SessionId, Payload})
            )
        end,
        Payloads
    ).

%% `proxy_existing` ships the edge's registrations and subscriptions once, when
%% the bridge session opens; a client that adds or removes one later reaches the
%% core only through the bridge client's registry event handler.
registry_changes_after_the_bridge_opens_reach_the_core(Config) ->
    [{_, Core, _}, {_, Edge, _}] = proplists:get_value(nodes, Config),
    #{public := Pub} = KeyPair = bondy_cryptosign:generate_key(),
    ok = erpc:call(Core, ?MODULE, do_create_core_realm, [?LATE_REALM, Pub]),
    ok = erpc:call(
        Edge, bondy_trace_context_SUITE, do_create_open_realm, [?LATE_REALM]
    ),
    Early = <<"com.bridge.late.early">>,
    Late = <<"com.bridge.late.late">>,
    _ = client_peer(Edge, ?LATE_REALM, registration, Early),
    Port = erpc:call(Core, ranch, get_port, [bridge]),
    ok = erpc:call(
        Edge,
        ?MODULE,
        do_add_bridge,
        [Port, ?LATE_REALM, KeyPair, <<"ct_late_bridge">>, []]
    ),
    try
        ok = wait_proxy_registration(Core, ?LATE_REALM, Early, Edge),
        lists:foreach(
            fun(Type) ->
                Client = client_peer(Edge, ?LATE_REALM, Type, Late),
                ok = wait_proxy(Core, Type, Late, true),
                Client ! remove,
                ok = wait_proxy(Core, Type, Late, false)
            end,
            [registration, subscription]
        )
    after
        _ = erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [
            <<"ct_late_bridge">>
        ])
    end.

%% A router that accepts and then dies on every connection: the client
%% must treat each session-less death as a retry FAILURE — redialing
%% with the configured backoff and stopping at the retry limit, where
%% its permanent supervisor child restarts it on a fresh budget (a
%% bridge cycles at the backoff pace by design; it never redials in a
%% tight loop). A budget that resets on TCP establishment never reaches
%% the limit. The accept counter bounds the dial rate; the pid change pins
%% the exhaustion.
crashing_server_redials_with_backoff(Config) ->
    [_, {_, Edge, _}] = proplists:get_value(nodes, Config),
    Self = self(),
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() -> accept_close_loop(LSock, Self) end),
    try
        %% Fresh log relay (warning level): the exhaustion witness
        %% below arrives through it.
        ok = erpc:call(Edge, ?MODULE, do_attach_log_relay, [Self]),
        ok = erpc:call(Edge, ?MODULE, do_add_crashing_bridge, [Port]),
        InitialPid = erpc:call(Edge, ?MODULE, do_bridge_child_pid, [
            <<"ct_bridge_backoff">>
        ]),
        ?assert(is_pid(InitialPid)),

        %% Dial schedule with backoff_min 500 / backoff_max 1000 /
        %% max_retries 3: accepts at ~0, 1000, 2000, 3000ms, as the first
        %% backoff failure already doubles 500 to 1000; then the budget is
        %% exhausted and the restarted client dials at once.
        timer:sleep(4000),
        Count = drain_accepts(0),
        ?assert(Count >= 3, {too_few_dials, Count}),
        ?assert(Count =< 8, {redial_loop_not_backed_off, Count}),

        %% Budget exhaustion is REAL and directly observed: the client
        %% logs the exhaustion warning and stops ({shutdown, _}); its
        %% permanent supervisor child restarts it on a fresh budget —
        %% by design a bridge cycles at the backoff pace, it never
        %% gives up and never tight-loops. A budget that resets
        %% mid-episode never reaches the limit and
        %% never emits this warning.
        ok = await_exhaustion_warning(
            Edge, erlang:monotonic_time(millisecond) + 8000
        )
    after
        exit(Acceptor, kill),
        gen_tcp:close(LSock),
        _ =
            try
                erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [
                    <<"ct_bridge_backoff">>
                ])
            catch
                _:_ -> ok
            end
    end.

%% `bondy_connect_retry` ends a budget at its deadline, 30 s by default. A
%% bridge's budget is `max_retries` alone: 100 retries a second apart are not
%% exhausted 34 s in.
retry_budget_has_no_time_limit(Config) ->
    [_, {_, Edge, _}] = proplists:get_value(nodes, Config),
    Self = self(),
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() -> accept_close_loop(LSock, Self) end),
    try
        %% The log relay forwards 20 events at most; another bridge's
        %% warnings must not use them up.
        undefined = erpc:call(Edge, ?MODULE, do_bridge_child_pid, [
            <<"ct_bridge_backoff">>
        ]),
        ok = erpc:call(Edge, ?MODULE, do_attach_log_relay, [Self]),
        ok = erpc:call(Edge, ?MODULE, do_add_crashing_bridge, [
            <<"ct_bridge_budget">>,
            Port,
            #{
                enabled => true,
                max_retries => 100,
                backoff_min => 1000,
                backoff_max => 1000,
                backoff_type => normal
            }
        ]),
        ok = refute_exhaustion_warning(
            Edge,
            <<"ct_bridge_budget">>,
            erlang:monotonic_time(millisecond) + 34000
        ),
        ?assert(drain_accepts(0) >= 25)
    after
        exit(Acceptor, kill),
        gen_tcp:close(LSock),
        _ =
            try
                erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [
                    <<"ct_bridge_budget">>
                ])
            catch
                _:_ -> ok
            end
    end.

%% =============================================================================
%% REMOTE FUNCTIONS (run on the peer nodes via erpc)
%% =============================================================================

%% @private Every `{App, Module}` of `Apps` whose module is not loaded
%% on this node. Empty on a node whose boot interned every app atom.
do_unloaded_modules(Apps) ->
    [
        {App, M}
     || App <- Apps,
        {ok, Mods} <- [application:get_key(App, modules)],
        M <- Mods,
        code:is_loaded(M) =:= false
    ].

%% @private Relay error-level log events on this node to `To` (the CT
%% process). This module doubles as the logger handler (`log/2`).
%% CAPPED: a crash loop on a peer (e.g. a server that dies on every
%% inbound connection while the client reconnects) emits large crash
%% reports continuously, and an unbounded relay copies every one into
%% the CT process mailbox. The first few reports carry all the signal.
do_attach_log_relay(To) ->
    _ = logger:remove_handler(ct_bridge_log_relay),
    logger:add_handler(ct_bridge_log_relay, ?MODULE, #{
        config => #{to => To, budget => atomics:new(1, [])}, level => warning
    }).

%% @private logger handler callback (runs on the peers).
log(LogEvent, #{config := #{to := To, budget := Counter}}) ->
    case atomics:add_get(Counter, 1, 1) =< 20 of
        true -> To ! {peer_log, node(), LogEvent};
        false -> ok
    end,
    ok.

%% @private The core realm: cryptosign-only, security enabled, with the
%% bridge device's public key authorized and a blanket grant for its
%% session's actions (registering the proxied procedures, routing the
%% calls). The suite's internal caller/probe sessions set their own
%% `security_enabled => false`, so no anonymous grants are needed.
do_create_core_realm(Uri, PubKey) ->
    _ = bondy_realm:create(#{
        uri => Uri,
        description => <<"bridge relay rpc test realm">>,
        authmethods => [?WAMP_CRYPTOSIGN_AUTH],
        security_enabled => true,
        users => [
            #{
                username => ?DEVICE,
                authorized_keys => [PubKey],
                groups => [],
                meta => #{}
            }
        ],
        sources => [
            #{
                usernames => [?DEVICE],
                authmethod => ?WAMP_CRYPTOSIGN_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ],
        grants => [
            #{
                permissions => [
                    <<"wamp.register">>,
                    <<"wamp.unregister">>,
                    <<"wamp.subscribe">>,
                    <<"wamp.unsubscribe">>,
                    <<"wamp.call">>,
                    <<"wamp.cancel">>,
                    <<"wamp.publish">>
                ],
                uri => <<"">>,
                match => <<"prefix">>,
                roles => <<"all">>
            }
        ]
    }),
    ok.

%% @private Dial the core's bridge listener and start the bridge. The
%% `privkey` field is the testing-only signer the client supports
%% (`bondy_bridge_relay_client:signer/2`); keys travel hex-encoded as
%% they do in bondy.conf.
do_add_bridge(Port, RealmUri, KeyPair) ->
    do_add_bridge(Port, RealmUri, KeyPair, <<"ct_bridge">>, []).

do_add_bridge(Port, RealmUri, #{public := Pub, secret := Priv}, Name, Topics) ->
    Data = #{
        name => Name,
        enabled => true,
        endpoint => {{127, 0, 0, 1}, Port},
        transport => tcp,
        realms => [
            #{
                uri => RealmUri,
                authid => ?DEVICE,
                topics => Topics,
                cryptosign => #{
                    pubkey => binary:encode_hex(Pub, lowercase),
                    privkey => binary:encode_hex(Priv, lowercase)
                }
            }
        ]
    },
    {ok, _} = bondy_bridge_relay_manager:add_bridge(
        Data, #{autostart => true}
    ),
    %% The client is a temporary child: a crash removes it and its
    %% reason with it. Watch it briefly so a config/connect/auth
    %% failure surfaces as this call's error instead of a downstream
    %% wait timeout.
    case supervisor:which_children(bondy_bridge_relay_client_sup) of
        [{_, Pid, _, _} | _] when is_pid(Pid) ->
            Ref = monitor(process, Pid),
            receive
                {'DOWN', Ref, process, Pid, Reason} ->
                    error({bridge_client_died, Reason})
            after 3000 ->
                demonitor(Ref, [flush]),
                ok
            end;
        Other ->
            error({bridge_client_not_running, Other})
    end.

%% @private A bridge dialing the crashing listener: tight, jitter-free
%% retry config so the dial schedule is assertable. The realm config is
%% never exercised — every connection dies before AUTH — but the spec
%% requires a well-formed entry.
do_add_crashing_bridge(Port) ->
    do_add_crashing_bridge(<<"ct_bridge_backoff">>, Port, #{
        enabled => true,
        max_retries => 3,
        backoff_min => 500,
        backoff_max => 1000,
        backoff_type => normal
    }).

do_add_crashing_bridge(Name, Port, Reconnect) ->
    do_add_crashing_bridge(Name, Port, Reconnect, #{}).

do_add_crashing_bridge(Name, Port, Reconnect, Extra) ->
    Hex = binary:copy(<<"ab">>, 32),
    Data = Extra#{
        name => Name,
        enabled => true,
        endpoint => {{127, 0, 0, 1}, Port},
        transport => tcp,
        reconnect => Reconnect,
        realms => [
            #{
                uri => <<"com.bondy.bridge_backoff">>,
                authid => ?DEVICE,
                cryptosign => #{
                    pubkey => Hex,
                    privkey => Hex
                }
            }
        ]
    },
    {ok, _} = bondy_bridge_relay_manager:add_bridge(
        Data, #{autostart => true}
    ),
    ok.

%% Connections lost before a session opens do not stop the client: a budget
%% that is never exhausted redials from the same process.
a_lost_connection_keeps_the_client(Config) ->
    [_, {_, Edge, _}] = proplists:get_value(nodes, Config),
    Self = self(),
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() -> accept_close_loop(LSock, Self) end),
    Name = ~"ct_bridge_lost",
    try
        ok = erpc:call(Edge, ?MODULE, do_add_crashing_bridge, [
            Name,
            Port,
            #{
                enabled => true,
                max_retries => 1000,
                backoff_min => 20,
                backoff_max => 20,
                backoff_type => normal
            }
        ]),
        Pid = erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name]),
        lists:foreach(
            fun(N) ->
                receive
                    accepted -> ok
                after 5000 -> error({too_few_dials, N})
                end
            end,
            lists:seq(1, 100)
        ),
        ?assertEqual(Pid, erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name]))
    after
        exit(Acceptor, kill),
        gen_tcp:close(LSock),
        erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [Name])
    end.

%% A bridge with `ping` off keeps the connection it opened. The router never
%% answers, so the client stays in `active` with no session; the listener holds
%% the socket open, so a second dial means the client process died.
a_bridge_with_ping_off_keeps_its_connection(Config) ->
    with_holding_listener(
        Config,
        ~"ct_bridge_ping_off",
        #{ping => #{enabled => false}},
        fun(Edge, Name) ->
            Pid = erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name]),
            ?assert(is_pid(Pid)),
            receive
                accepted -> error(redialed)
            after 2000 -> ok
            end,
            ?assertEqual(
                Pid, erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name])
            )
        end
    ).

%% A silent connection is dropped once `idle_timeout` has passed since the
%% last message, counting the `ping.idle_timeout` the client spent silent before
%% it went idle. The permanent client then redials, so the second dial marks
%% the drop, about 2s after the first here.
a_silent_bridge_is_dropped_at_its_idle_timeout(Config) ->
    with_holding_listener(
        Config,
        ~"ct_bridge_idle",
        #{
            idle_timeout => 2000,
            ping => #{enabled => false, idle_timeout => 1500}
        },
        fun(_Edge, _Name) ->
            T0 = erlang:monotonic_time(millisecond),
            receive
                accepted -> ok
            after 6000 -> error(not_dropped)
            end,
            Elapsed = erlang:monotonic_time(millisecond) - T0,
            ?assert(Elapsed >= 1500, Elapsed),
            ?assert(Elapsed =< 3000, Elapsed)
        end
    ).

%% With `idle_timeout = infinity`, a connection that goes silent and idle stays
%% up.
a_silent_bridge_with_no_idle_timeout_stays_up(Config) ->
    with_holding_listener(
        Config,
        ~"ct_bridge_no_idle",
        #{
            idle_timeout => infinity,
            ping => #{enabled => false, idle_timeout => 500}
        },
        fun(Edge, Name) ->
            Pid = erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name]),
            receive
                accepted -> error(redialed)
            after 2500 -> ok
            end,
            ?assertEqual(
                Pid, erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name])
            )
        end
    ).

%% @private Starts bridge `Name` with `Extra` against a listener that accepts
%% and holds every connection, waits for the first dial, then runs `Fun`.
with_holding_listener(Config, Name, Extra, Fun) ->
    [_, {_, Edge, _}] = proplists:get_value(nodes, Config),
    Self = self(),
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() -> accept_hold_loop(LSock, Self, []) end),
    try
        ok = erpc:call(Edge, ?MODULE, do_add_crashing_bridge, [
            Name,
            Port,
            #{
                enabled => true,
                max_retries => 1000,
                backoff_min => 20,
                backoff_max => 20,
                backoff_type => normal
            },
            Extra
        ]),
        receive
            accepted -> ok
        after 5000 -> error(no_dial)
        end,
        Fun(Edge, Name)
    after
        exit(Acceptor, kill),
        gen_tcp:close(LSock),
        erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [Name])
    end.

%% A router that refuses every session with ABORT is redialed at the backoff
%% pace by the same client. The listener answers each HELLO with an ABORT and
%% holds the socket, so only the ABORT can end a connection. At 500 ms a step,
%% 3 s allow about 7 dials.
a_refused_session_redials_with_backoff(Config) ->
    [_, {_, Edge, _}] = proplists:get_value(nodes, Config),
    Self = self(),
    {ok, LSock} = gen_tcp:listen(0, [
        binary,
        {packet, 4},
        {ip, {127, 0, 0, 1}},
        {active, false},
        {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() -> accept_abort_loop(LSock, Self, []) end),
    Name = ~"ct_bridge_refused",
    try
        ok = erpc:call(Edge, ?MODULE, do_add_crashing_bridge, [
            Name,
            Port,
            #{
                enabled => true,
                max_retries => 1000,
                backoff_min => 500,
                backoff_max => 500,
                backoff_type => normal
            }
        ]),
        Pid = erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name]),
        ?assert(is_pid(Pid)),
        timer:sleep(3000),
        Count = drain_accepts(0),
        ?assert(Count >= 2, {too_few_dials, Count}),
        ?assert(Count =< 8, {refusal_not_backed_off, Count}),
        ?assertEqual(Pid, erpc:call(Edge, ?MODULE, do_bridge_child_pid, [Name]))
    after
        exit(Acceptor, kill),
        gen_tcp:close(LSock),
        erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [Name])
    end.

%% With reconnect off, a refused dial stops the bridge for good: the manager
%% reports it `stopped`, where a supervisor restart reports `running` or
%% `restarting`. The port is closed before the bridge dials it.
a_refused_dial_without_reconnect_stops_the_bridge(Config) ->
    [_, {_, Edge, _}] = proplists:get_value(nodes, Config),
    {ok, LSock} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(LSock),
    ok = gen_tcp:close(LSock),
    Name = ~"ct_bridge_refused_dial",
    try
        ok = erpc:call(Edge, ?MODULE, do_add_crashing_bridge, [
            Name, Port, #{enabled => false}
        ]),
        ok = await_bridge_stopped(Edge, Name)
    after
        erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [Name])
    end.

%% With reconnect off, a connection lost before a session opens stops the
%% bridge for good. The listener closes every connection, so each dial is a
%% lost connection; exactly one dial means the bridge did not come back.
a_lost_connection_without_reconnect_stops_the_bridge(Config) ->
    [_, {_, Edge, _}] = proplists:get_value(nodes, Config),
    Self = self(),
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() -> accept_close_loop(LSock, Self) end),
    Name = ~"ct_bridge_lost_no_reconnect",
    try
        ok = erpc:call(Edge, ?MODULE, do_add_crashing_bridge, [
            Name, Port, #{enabled => false}
        ]),
        ok = await_bridge_stopped(Edge, Name),
        timer:sleep(1000),
        ?assertEqual(1, drain_accepts(0))
    after
        exit(Acceptor, kill),
        gen_tcp:close(LSock),
        erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [Name])
    end.

%% @private Waits until the manager reports `Name` stopped: the supervisor
%% holds its child spec with no process, and will not restart it.
await_bridge_stopped(Edge, Name) ->
    wait_until(
        fun() ->
            Status = erpc:call(Edge, bondy_bridge_relay_manager, status, []),
            maps:get(Name, Status, undefined) =:= #{status => stopped}
        end,
        {bridge_not_stopped, Name},
        erlang:monotonic_time(millisecond) + 5000
    ).

%% @private The child's pid, `undefined` for a terminated (or absent)
%% child, `restarting` while the supervisor restarts it.
do_bridge_child_pid(Id) ->
    case
        lists:keyfind(
            Id, 1, supervisor:which_children(bondy_bridge_relay_client_sup)
        )
    of
        {Id, Pid, _, _} -> Pid;
        false -> undefined
    end.

%% =============================================================================
%% HELPERS
%% =============================================================================

%% @private Accept, notify, close immediately — a router that dies on
%% every inbound connection, distilled.
accept_close_loop(LSock, To) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            To ! accepted,
            gen_tcp:close(Sock),
            accept_close_loop(LSock, To);
        {error, _} ->
            ok
    end.

%% @private Accept, notify and keep every socket open, so a client sees a
%% live connection that never answers.
accept_hold_loop(LSock, To, Socks) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            To ! accepted,
            accept_hold_loop(LSock, To, [Sock | Socks]);
        {error, _} ->
            ok
    end.

%% @private Accept, notify, answer the first frame with an ABORT and keep the
%% socket open.
accept_abort_loop(LSock, To, Socks) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            To ! accepted,
            {ok, _Hello} = gen_tcp:recv(Sock, 0, 5000),
            Abort = {abort, undefined, authentication_failed, #{}},
            ok = gen_tcp:send(Sock, term_to_binary(Abort)),
            accept_abort_loop(LSock, To, [Sock | Socks]);
        {error, _} ->
            ok
    end.

%% @private
drain_accepts(N) ->
    receive
        accepted -> drain_accepts(N + 1)
    after 0 -> N
    end.

%% @private The relayed retry-budget-exhaustion warning from `Node`
%% (`bondy_bridge_relay_client:redial_failed/2`'s limit branch); other
%% relayed events are skipped.
await_exhaustion_warning(Node, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {peer_log, Node, #{msg := {report, #{description := D}}}} when
            is_list(D)
        ->
            case string:prefix(D, "Bridge relay retry budget exhausted") of
                nomatch -> await_exhaustion_warning(Node, Deadline);
                _ -> ok
            end;
        {peer_log, _, _} ->
            await_exhaustion_warning(Node, Deadline)
    after Timeout ->
        error(retry_budget_never_exhausted)
    end.

%% @private Fails if `Node` relays bridge `Name`'s retry-budget-exhaustion
%% warning before `Deadline`.
refute_exhaustion_warning(Node, Name, Deadline) ->
    Timeout = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {peer_log, Node, #{
            msg := {report, #{description := D}}, meta := #{id := Name}
        }} when is_list(D) ->
            case string:prefix(D, "Bridge relay retry budget exhausted") of
                nomatch -> refute_exhaustion_warning(Node, Name, Deadline);
                _ -> error(retry_budget_exhausted)
            end;
        {peer_log, _, _} ->
            refute_exhaustion_warning(Node, Name, Deadline)
    after Timeout ->
        ok
    end.

%% @private The suite's own module plus the helper module whose probe,
%% caller and capture functions run on the peers.
push_modules(Node) ->
    lists:foreach(
        fun(Mod) ->
            {Mod, Bin, File} = code:get_object_code(Mod),
            {module, Mod} =
                erpc:call(Node, code, load_binary, [Mod, File, Bin])
        end,
        [?MODULE, bondy_trace_context_SUITE]
    ).

%% @private A process on this node subscribed to `Topic` that relays every
%% event it receives to `To`, decoded.
do_subscribe_relay(RealmUri, Topic, To) ->
    Parent = self(),
    Pid = spawn(fun() ->
        {ok, _} = bondy_broker:subscribe(RealmUri, #{}, Topic, self()),
        Parent ! {subscribed, self()},
        relay_events(To)
    end),
    receive
        {subscribed, Pid} -> ok
    after 5000 -> error(subscribe_timeout)
    end.

relay_events(To) ->
    receive
        {?BONDY_REQ, _, _, #event{} = Event} ->
            To ! {core_event, bondy_wamp_message:decode_partial(Event)},
            relay_events(To)
    end.

%% @private A PUBLISH as the WebSocket path hands it to the router: encoded,
%% then decoded with partial decoding on. Its one argument names `Enc`.
do_publish_off_the_wire(RealmUri, Topic, Enc) ->
    M = bondy_wamp_message:publish(
        1, #{}, Topic, [atom_to_binary(Enc)], #{<<"k">> => 1}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, Enc)),
    Sub =
        case Enc of
            json -> {ws, text, json};
            cbor -> {ws, binary, cbor}
        end,
    {[Publish], <<>>} = bondy_wamp_encoding:decode(Sub, Bin),
    Enc = element(1, bondy_wamp_message:partial(Publish)),
    Ctxt = bondy_context:local_context(
        RealmUri, bondy_ref:new(internal, self())
    ),
    bondy_broker:forward(Publish, Ctxt).

%% @private The bridge session and its topic subscription open asynchronously,
%% so publish until the first event crosses.
publish_until_received(_, Enc, 0) ->
    error({no_bridged_event, Enc});
publish_until_received(Edge, Enc, N) ->
    ok = erpc:call(
        Edge, ?MODULE, do_publish_off_the_wire, [?PUB_REALM, ?PUB_TOPIC, Enc]
    ),
    receive
        {core_event, #event{} = Event} ->
            flush_core_events(),
            Event
    after 200 ->
        publish_until_received(Edge, Enc, N - 1)
    end.

flush_core_events() ->
    receive
        {core_event, _} -> flush_core_events()
    after 500 -> ok
    end.

%% @private The bridge connect + session open + registration proxying
%% are all asynchronous; the proxy entry appearing in the core registry
%% is the one observable that says the route exists. On timeout the
%% error carries the bridge's own status from both ends, so a
%% connect/auth failure is readable from the CT log.
wait_proxy_registration(Node, Uri, Proc, Edge) ->
    try
        wait_until(
            fun() ->
                erpc:call(Node, bondy_registry, has_matches, [
                    registration, Uri, Proc
                ])
            end,
            {proxy_registration, Node, Proc},
            erlang:monotonic_time(millisecond) + 30000
        )
    catch
        error:{timeout, Tag} ->
            Status =
                try
                    erpc:call(Edge, bondy_bridge_relay_manager, status, [])
                catch
                    C1:R1 -> {C1, R1}
                end,
            Children =
                try
                    erpc:call(Edge, supervisor, which_children, [
                        bondy_bridge_relay_client_sup
                    ])
                catch
                    C2:R2 -> {C2, R2}
                end,
            %% Stop the bridge before failing: a client that keeps
            %% redialing a crashing server churns crash reports for as
            %% long as the peers live.
            _ =
                try
                    erpc:call(Edge, bondy_bridge_relay_manager, remove_bridge, [
                        <<"ct_bridge">>
                    ])
                catch
                    _:_ -> ok
                end,
            error({timeout, Tag, {bridge_status, Status}, {sup, Children}})
    end.

%% @private
flush_peer_logs() ->
    receive
        {peer_log, Node, Event} -> [{Node, Event} | flush_peer_logs()]
    after 0 -> []
    end.

%% Starts a client on `Node` that registers or subscribes to `Uri` with a WAMP
%% REGISTER or SUBSCRIBE, as a connected client does, and undoes it on
%% `remove`.
client_peer(Node, RealmUri, Type, Uri) ->
    Self = self(),
    Pid = erpc:call(Node, ?MODULE, do_client_peer, [RealmUri, Type, Uri, Self]),
    receive
        {Pid, added} -> Pid
    after 5000 ->
        error({client_peer_not_added, Type, Uri})
    end.

%% @private
do_client_peer(RealmUri, Type, Uri, Parent) ->
    spawn(fun() ->
        Session0 = bondy_session:new(RealmUri, #{
            peer => {{127, 0, 0, 1}, 10994},
            authid => <<"late_client">>,
            authmethod => ?WAMP_ANON_AUTH,
            is_anonymous => true,
            security_enabled => false,
            authroles => [<<"anonymous">>],
            roles => #{callee => #{}, subscriber => #{}}
        }),
        {ok, Session} = bondy_session:store(Session0),
        Ctxt = bondy_context:new(
            bondy_session:peer(Session), {ws, text, json}, #{session => Session}
        ),
        Id = client_add(Type, Uri, Ctxt),
        Parent ! {self(), added},
        receive
            remove -> client_remove(Type, Id, Ctxt)
        end,
        receive
            stop -> ok
        end
    end).

%% @private
client_add(registration, Uri, Ctxt) ->
    {reply, #registered{registration_id = Id}} =
        bondy_dealer:forward(bondy_wamp_message:register(1, #{}, Uri), Ctxt),
    Id;
client_add(subscription, Uri, Ctxt) ->
    {reply, #subscribed{subscription_id = Id}} =
        bondy_broker:forward(bondy_wamp_message:subscribe(1, #{}, Uri), Ctxt),
    Id.

%% @private
client_remove(registration, Id, Ctxt) ->
    ok = bondy_dealer:forward(bondy_wamp_message:unregister(2, Id), Ctxt),
    receive
        {'$bondy_request', _, _, #unregistered{}} -> ok
    end;
client_remove(subscription, Id, Ctxt) ->
    ok = bondy_broker:forward(bondy_wamp_message:unsubscribe(2, Id), Ctxt),
    receive
        {'$bondy_request', _, _, #unsubscribed{}} -> ok
    end.

%% @private
wait_proxy(Core, Type, Uri, Present) ->
    wait_until(
        fun() ->
            Present =:=
                erpc:call(Core, bondy_registry, has_matches, [
                    Type, ?LATE_REALM, Uri
                ])
        end,
        {proxy, Type, Uri, Present},
        erlang:monotonic_time(millisecond) + 30000
    ).

%% @private
wait_until(Fun, Tag, Deadline) ->
    case Fun() of
        true ->
            ok;
        _ ->
            erlang:monotonic_time(millisecond) < Deadline orelse
                error({timeout, Tag}),
            timer:sleep(100),
            wait_until(Fun, Tag, Deadline)
    end.
