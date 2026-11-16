%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_graceful_stop_SUITE).

-moduledoc """
Stops a standalone router with `init:stop/0` and measures how long the node
takes to go down against `shutdown.grace_period`.

- With no client connection the stop does not wait for the grace period.
- With a client that answers the router's GOODBYE the stop ends when that
  client's connection closes.
- With a client connection that stays open the stop waits for the whole
  grace period and then closes it.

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
-export([do_create_open_realm/1]).

-define(H, bondy_aae_cluster_SUITE).
-define(REALM, ~"com.bondy.graceful_stop").
-define(LISTENER, ordering_probe_tls).
%% Longer than a stop takes without the wait, so an elapsed time under half
%% of it shows the grace period was not waited for.
-define(LONG_GRACE_SECS, 40).
-define(SHORT_GRACE_SECS, 8).

suite() -> [{timetrap, {minutes, 5}}].

all() ->
    [
        stop_without_clients_does_not_wait,
        stop_ends_when_the_client_answers_goodbye,
        stop_waits_the_grace_period_for_an_open_connection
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
    {Client, Ref} = spawn_monitor(fun() -> client(Parent, Port) end),
    ok = from_client(Client, Ref, welcome),

    Elapsed = stop(S),

    %% The session was open when the stop began: the client got the router's
    %% GOODBYE, and the router closed the connection on the client's answer.
    ok = from_client(
        Client,
        Ref,
        {goodbye, ~"wamp.close.system_shutdown", {error, closed}}
    ),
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

%% A raw socket WAMP client (JSON): opens a session, reports `welcome`, waits
%% for the router's GOODBYE, answers it and reports the reason it was given
%% and what the next read returned.
client(Parent, Port) ->
    {ok, Sock} = connect(Port),
    ok = ssl:send(Sock, <<16#7F, 15:4, 1:4, 0:16>>),
    {ok, <<16#7F, _:4, 1:4, 0:16>>} = ssl:recv(Sock, 4, 5000),
    ok = send_msg(Sock, [1, ?REALM, #{~"roles" => #{~"subscriber" => #{}}}]),
    [2 | _] = recv_msg(Sock),
    Parent ! {self(), welcome},
    [6, _, Reason] = recv_msg(Sock),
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

%% Security disabled, so an anonymous client opens a session.
do_create_open_realm(Uri) ->
    Realm = bondy_realm:create(Uri),
    bondy_realm:disable_security(Realm).
