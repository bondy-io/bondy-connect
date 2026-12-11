%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_graceful_stop_SUITE).

-moduledoc """
Stops a router with `init:stop/0` and measures how long the node takes to go
down against `shutdown.grace_period`.

- With no client connection the stop does not wait for the grace period.
- With a client that answers the router's GOODBYE after 3 s, the stop lasts
  at least those 3 s and ends well before the grace period.
- With a client connection that stays open the stop waits for the whole
  grace period and then closes it.
- In a cluster of two, when the stop returns the other node holds a count of
  0 for each of the 50 procedures the stopped node's client had registered.
- In a cluster of two where each node has a client with 50 registrations,
  stopping both nodes at the same time ends well before the grace period.
- In a cluster of two where the other node's sync scheduler is suspended, so
  it does not pull, the stop is still waiting after 3 s and ends well before
  the grace period once the other node is halted.

The clients connect to `ordering_probe_tls`, the `normal`-phase raw socket
listener every `bondy_ct` peer starts.

Not covered: WebSocket and HTTP connections, and a session that receives the
GOODBYE and does not answer (the router closes that one after its own 5 s
timeout).
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0]).
-export([suite/0]).
-export([init_per_suite/1]).
-export([end_per_suite/1]).
-export([stop_without_clients_does_not_wait/1]).
-export([stop_ends_when_the_client_answers_goodbye/1]).
-export([stop_waits_the_grace_period_for_an_open_connection/1]).
-export([stop_retracts_registrations_on_peers/1]).
-export([stop_of_two_nodes_at_once_does_not_wait/1]).
-export([stop_does_not_wait_for_a_peer_that_went_down/1]).
-export([do_create_open_realm/1]).
-export([do_counts/2]).

-define(H, bondy_aae_cluster_SUITE).
-define(REALM, ~"com.bondy.graceful_stop").
-define(LISTENER, ordering_probe_tls).
%% Longer than a stop takes without the wait, so an elapsed time under half
%% of it shows the grace period was not waited for.
-define(LONG_GRACE_SECS, 40).
-define(SHORT_GRACE_SECS, 8).
%% How long the client of `stop_ends_when_the_client_answers_goodbye` holds
%% its answer, in milliseconds: under the 5 s after which the router closes a
%% session that does not answer.
-define(ANSWER_AFTER, 3000).

suite() -> [{timetrap, {minutes, 5}}].

all() ->
    [
        stop_without_clients_does_not_wait,
        stop_ends_when_the_client_answers_goodbye,
        stop_waits_the_grace_period_for_an_open_connection,
        stop_retracts_registrations_on_peers,
        stop_of_two_nodes_at_once_does_not_wait,
        stop_does_not_wait_for_a_peer_that_went_down
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    Config.

end_per_suite(Config) ->
    Config.

%% =============================================================================
%% TESTS
%% =============================================================================

stop_without_clients_does_not_wait(Config) ->
    S = start(bondy_gstop1, ?LONG_GRACE_SECS, Config),
    Elapsed = stop(S),
    ?assert(Elapsed < timer:seconds(?LONG_GRACE_SECS) div 2, Elapsed).

stop_ends_when_the_client_answers_goodbye(Config) ->
    {_, Node, _} = S = start(bondy_gstop2, ?LONG_GRACE_SECS, Config),
    ok = ?H:push_module(Node, ?MODULE),
    ok = erpc:call(Node, ?MODULE, do_create_open_realm, [?REALM]),
    Port = port(Node),
    Parent = self(),
    {Client, Ref} = spawn_monitor(fun() ->
        client(Parent, Port, [], ?ANSWER_AFTER)
    end),
    ok = from_client(Client, Ref, welcome),

    Elapsed = stop(S),

    %% The session was open when the stop began: the client got the router's
    %% GOODBYE, and the router closed the connection on the client's answer.
    ok = from_client(
        Client,
        Ref,
        {goodbye, ~"wamp.close.system_shutdown", {error, closed}}
    ),
    ?assert(Elapsed >= ?ANSWER_AFTER, Elapsed),
    ?assert(Elapsed < timer:seconds(?LONG_GRACE_SECS) div 2, Elapsed).

stop_waits_the_grace_period_for_an_open_connection(Config) ->
    {_, Node, _} = S = start(bondy_gstop3, ?SHORT_GRACE_SECS, Config),
    %% A TLS connection with no WAMP handshake: it has no session, so the
    %% router sends it nothing and it stays open.
    {ok, Sock} = connect(port(Node)),
    ok = ?H:wait_until(
        fun() ->
            length(
                erpc:call(Node, bondy_listener_manager, connections, [
                    ?LISTENER
                ])
            ) =:= 1
        end,
        5000
    ),

    Elapsed = stop(S),

    ?assert(Elapsed >= timer:seconds(?SHORT_GRACE_SECS), Elapsed),
    ?assertEqual({error, closed}, ssl:recv(Sock, 0, 5000)).

stop_retracts_registrations_on_peers(Config) ->
    Extra = [{[bondy_router, shutdown_grace_period], ?LONG_GRACE_SECS}],
    Nodes = bondy_ct:start_cluster(
        [
            {bondy_gstop4, [{[partisan, peer_port], 18241} | Extra]},
            {bondy_gstop5, [{[partisan, peer_port], 18242} | Extra]}
        ],
        Config
    ),
    [{_, Peer, _}, {_, Node, _} = S] = Nodes,
    try
        _ = [ok = ?H:push_module(N, ?MODULE) || N <- [Peer, Node]],
        ok = erpc:call(Peer, ?MODULE, do_create_open_realm, [?REALM]),
        ok = ?H:wait_realm(Node, ?REALM),
        NodeStr = erpc:call(Node, bondy_config, nodestring, []),
        ok = register_procs(Node, Peer),
        _ = stop(S),
        ?assertEqual(#{0 => 50}, counts(Peer, procs(), NodeStr))
    after
        bondy_ct:stop_cluster(Nodes)
    end.

stop_of_two_nodes_at_once_does_not_wait(Config) ->
    Extra = [{[bondy_router, shutdown_grace_period], ?LONG_GRACE_SECS}],
    Nodes = bondy_ct:start_cluster(
        [
            {bondy_gstop6, [{[partisan, peer_port], 18243} | Extra]},
            {bondy_gstop7, [{[partisan, peer_port], 18244} | Extra]}
        ],
        Config
    ),
    [{_, A, _}, {_, B, _}] = Nodes,
    try
        _ = [ok = ?H:push_module(N, ?MODULE) || N <- [A, B]],
        ok = erpc:call(A, ?MODULE, do_create_open_realm, [?REALM]),
        ok = ?H:wait_realm(B, ?REALM),
        ok = register_procs(A, B),
        ok = register_procs(B, A),
        Parent = self(),
        Stops = [
            spawn_monitor(fun() -> Parent ! {self(), stop(S)} end)
         || S <- Nodes
        ],
        lists:foreach(
            fun({Pid, Ref}) ->
                receive
                    {Pid, Elapsed} ->
                        ?assert(
                            Elapsed < timer:seconds(?LONG_GRACE_SECS) div 2,
                            Elapsed
                        );
                    {'DOWN', Ref, process, Pid, Reason} ->
                        ct:fail({stop_exited, Reason})
                end
            end,
            Stops
        )
    after
        bondy_ct:stop_cluster(Nodes)
    end.

stop_does_not_wait_for_a_peer_that_went_down(Config) ->
    Extra = [{[bondy_router, shutdown_grace_period], ?LONG_GRACE_SECS}],
    Nodes = bondy_ct:start_cluster(
        [
            {bondy_gstop8, [{[partisan, peer_port], 18245} | Extra]},
            {bondy_gstop9, [{[partisan, peer_port], 18246} | Extra]}
        ],
        Config
    ),
    [{_, Peer, _} = PeerS, {_, Node, _} = S] = Nodes,
    try
        _ = [ok = ?H:push_module(N, ?MODULE) || N <- [Peer, Node]],
        ok = erpc:call(Peer, ?MODULE, do_create_open_realm, [?REALM]),
        ok = ?H:wait_realm(Node, ?REALM),
        ok = register_procs(Node, Peer),
        ok = erpc:call(Peer, sys, suspend, [bondy_oplog_sync_scheduler]),
        Parent = self(),
        {Pid, Ref} = spawn_monitor(fun() -> Parent ! {self(), stop(S)} end),
        receive
            {Pid, Early} -> ct:fail({stop_ended_with_the_peer_up, Early});
            {'DOWN', Ref, process, Pid, Reason0} -> ct:fail({stop, Reason0})
        after 3000 -> ok
        end,
        ok = bondy_ct:stop_node(PeerS, halt),
        receive
            {Pid, Elapsed} ->
                ?assert(
                    Elapsed < timer:seconds(?LONG_GRACE_SECS) div 2, Elapsed
                );
            {'DOWN', Ref, process, Pid, Reason} ->
                ct:fail({stop, Reason})
        after timer:seconds(2 * ?LONG_GRACE_SECS) ->
            ct:fail(stop_did_not_return)
        end
    after
        bondy_ct:stop_cluster(Nodes)
    end.

%% =============================================================================
%% PRIVATE
%% =============================================================================

start(Name, GraceSecs, Config) ->
    [S] = bondy_ct:start_nodes(
        [{Name, [{[bondy_router, shutdown_grace_period], GraceSecs}]}],
        Config
    ),
    S.

%% Milliseconds from `init:stop/0` to the node being down.
stop(S) ->
    T0 = erlang:monotonic_time(millisecond),
    ok = bondy_ct:stop_node(S, graceful),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ct:pal("graceful stop took ~p ms", [Elapsed]),
    Elapsed.

port(Node) ->
    erpc:call(Node, ranch, get_port, [?LISTENER]).

connect(Port) ->
    ssl:connect(
        {127, 0, 0, 1},
        Port,
        [binary, {active, false}, {verify, verify_none}],
        5000
    ).

procs() ->
    [
        <<"com.example.graceful_stop.p", (integer_to_binary(I))/binary>>
     || I <- lists:seq(1, 50)
    ].

%% Opens a client session on `Node` that registers `procs()` and returns when
%% `Peer` holds a count of 1 for each of them.
register_procs(Node, Peer) ->
    NodeStr = erpc:call(Node, bondy_config, nodestring, []),
    Port = port(Node),
    Parent = self(),
    {Client, Ref} = spawn_monitor(
        fun() -> client(Parent, Port, procs(), 0) end
    ),
    ok = from_client(Client, Ref, welcome),
    ?H:wait_until(
        fun() -> counts(Peer, procs(), NodeStr) =:= #{1 => 50} end, 60000
    ).

%% How many of `Procs` have each count in the routing cell `Owner` wrote, as
%% `Peer` holds it. `missing` counts the cells `Peer` does not hold.
counts(Peer, Procs, Owner) ->
    erpc:call(Peer, ?MODULE, do_counts, [Procs, Owner]).

from_client(Client, Ref, Expected) ->
    receive
        {Client, Expected} ->
            ok;
        {Client, Other} ->
            ct:fail({client_sent, Other, expected, Expected});
        {'DOWN', Ref, process, Client, Reason} ->
            ct:fail({client_exited, Reason})
    after 60000 ->
        ct:fail({no_message_from_client, Expected})
    end.

%% A raw socket WAMP client (JSON): opens a session, registers `Procs`,
%% reports `welcome`, waits for the router's GOODBYE, answers it after
%% `AnswerAfter` milliseconds and reports the reason it was given and what the
%% next read returned.
client(Parent, Port, Procs, AnswerAfter) ->
    {ok, Sock} = connect(Port),
    ok = ssl:send(Sock, <<16#7F, 15:4, 1:4, 0:16>>),
    {ok, <<16#7F, _:4, 1:4, 0:16>>} = ssl:recv(Sock, 4, 5000),
    ok = send_msg(Sock, [1, ?REALM, #{~"roles" => #{~"callee" => #{}}}]),
    [2 | _] = recv_msg(Sock),
    lists:foreach(
        fun({I, Proc}) ->
            ok = send_msg(Sock, [64, I, #{}, Proc]),
            [65, I, _] = recv_msg(Sock)
        end,
        lists:enumerate(Procs)
    ),
    Parent ! {self(), welcome},
    [6, _, Reason] = recv_msg(Sock),
    ok = timer:sleep(AnswerAfter),
    ok = send_msg(Sock, [6, #{}, ~"wamp.close.goodbye_and_out"]),
    Parent ! {self(), {goodbye, Reason, ssl:recv(Sock, 0, 30000)}}.

send_msg(Sock, Msg) ->
    Bin = iolist_to_binary(json:encode(Msg)),
    ssl:send(Sock, <<0:5, 0:3, (byte_size(Bin)):24, Bin/binary>>).

%% The next WAMP message. Answers a PING frame and skips a PONG frame.
recv_msg(Sock) ->
    {ok, <<0:5, Type:3, Len:24>>} = ssl:recv(Sock, 4, 60000),
    Payload = recv_payload(Sock, Len),
    case Type of
        0 ->
            json:decode(Payload);
        1 ->
            ok = ssl:send(Sock, <<0:5, 2:3, Len:24, Payload/binary>>),
            recv_msg(Sock);
        2 ->
            recv_msg(Sock)
    end.

recv_payload(_Sock, 0) ->
    <<>>;
recv_payload(Sock, Len) ->
    {ok, Payload} = ssl:recv(Sock, Len, 5000),
    Payload.

%% =============================================================================
%% PEER-SIDE
%% =============================================================================

%% Security disabled, so an anonymous client opens a session. One write: a
%% realm created and then opened can reach another node in two syncs, and a
%% client connecting between them gets ABORT `authentication_failed'.
do_create_open_realm(Uri) ->
    _ = bondy_realm:create(#{uri => Uri, security_enabled => false}),
    ok.

do_counts(Procs, Owner) ->
    Table = bondy_namespace_catalog:table(bondy_rib_registrations),
    lists:foldl(
        fun(Proc, Acc) ->
            Key = term_to_binary({?REALM, ~"exact", Proc, Owner}),
            Count =
                case bondy_db:read(Table, ?REALM, Key) of
                    {ok, {#{count := C}, _Hlc}} -> C;
                    {error, _} -> missing
                end,
            maps:update_with(Count, fun(N) -> N + 1 end, 1, Acc)
        end,
        #{},
        Procs
    ).
