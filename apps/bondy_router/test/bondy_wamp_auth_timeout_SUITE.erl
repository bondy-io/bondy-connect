%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_auth_timeout_SUITE).
-moduledoc """
A WAMP connection that has no session when its listener's `auth_timeout` runs
out gets ABORT `wamp.error.timeout` and is closed. Driven over a real WebSocket
and a real RawSocket connection to the test node's `api_gateway_http` and
`wamp_tcp` listeners, and over an HTTP long-poll transport session in this VM.
Each case sets `auth_timeout` on those listeners to 1000 ms and puts the node's
inventory back afterwards.
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_security.hrl").

-compile([export_all, nowarn_export_all]).

-define(AUTH_TIMEOUT, 1000).
-define(CRA_REALM, ~"com.example.test.auth_timeout.cra").
-define(OPEN_REALM, ~"com.example.test.auth_timeout.open").

all() ->
    [
        a_challenged_websocket_session_is_aborted,
        a_challenged_rawsocket_session_is_aborted,
        a_challenged_longpoll_session_is_aborted,
        a_websocket_connection_without_hello_is_aborted,
        a_rawsocket_connection_without_hello_is_aborted,
        a_rawsocket_connection_without_handshake_is_closed,
        a_late_rawsocket_handshake_keeps_the_deadline_of_the_accept,
        a_websocket_session_opened_in_time_outlives_the_deadline,
        a_rawsocket_session_opened_in_time_outlives_the_deadline,
        an_infinite_auth_timeout_sets_no_deadline
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    {ok, _} = application:ensure_all_started(gun),
    _ = bondy_realm:create(#{
        uri => ?CRA_REALM,
        description => ~"auth_timeout test realm with wampcra",
        authmethods => [?WAMP_CRA_AUTH],
        security_enabled => true
    }),
    _ = bondy_realm:create(#{
        uri => ?OPEN_REALM,
        description => ~"auth_timeout test realm with security disabled",
        security_enabled => false
    }),
    [{listeners, bondy_config:get(listeners)} | Config].

end_per_suite(Config) ->
    {save_config, Config}.

init_per_testcase(an_infinite_auth_timeout_sets_no_deadline, Config) ->
    ok = set_auth_timeout(infinity, Config),
    Config;
init_per_testcase(_, Config) ->
    ok = set_auth_timeout(?AUTH_TIMEOUT, Config),
    Config.

end_per_testcase(_, Config) ->
    ok = bondy_config:set(listeners, ?config(listeners, Config)),
    ok = bondy_listener_manager:init().

%% =============================================================================
%% A CHALLENGE that is never answered
%% =============================================================================

%% HELLO with `wampcra` for an authid the realm does not know gets the decoy
%% CHALLENGE; the client never sends AUTHENTICATE. The ABORT comes after the
%% deadline, not before it, and the connection is closed after it.
a_challenged_websocket_session_is_aborted(_Config) ->
    Start = now_ms(),
    {Conn, Ws} = ws_open(),
    ok = ws_send(Conn, Ws, cra_hello()),
    ?assertMatch([4, ?WAMP_CRA_AUTH | _], ws_recv(Conn, Ws)),
    ?assertMatch([3, _, ?WAMP_ERROR_TIMEOUT | _], ws_recv(Conn, Ws)),
    ?assert(now_ms() - Start >= ?AUTH_TIMEOUT),
    ok = ws_await_closed(Conn, Ws).

a_challenged_rawsocket_session_is_aborted(_Config) ->
    Start = now_ms(),
    Sock = raw_open(),
    ok = raw_send(Sock, cra_hello()),
    ?assertMatch([4, ?WAMP_CRA_AUTH | _], raw_recv(Sock)),
    ?assertMatch([3, _, ?WAMP_ERROR_TIMEOUT | _], raw_recv(Sock)),
    ?assert(now_ms() - Start >= ?AUTH_TIMEOUT),
    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 5000)).

%% The long-poll transport session in this VM, opened as the long-poll handler
%% opens it. A poll waits while the deadline passes and returns the ABORT, and
%% the session process ends.
a_challenged_longpoll_session_is_aborted(_Config) ->
    {ok, Pid} = bondy_http_transport_session_sup:start_child(
        base64:encode(crypto:strong_rand_bytes(16)),
        <<>>,
        bondy_session_id:new()
    ),
    MRef = monitor(process, Pid),
    Start = now_ms(),
    ok = bondy_http_transport_session:init_protocol(
        Pid,
        {http_longpoll, text, json},
        {{127, 0, 0, 1}, 12345},
        #{listener => api_gateway_http}
    ),
    ok = bondy_http_transport_session:handle_client_message(
        Pid, iolist_to_binary(json:encode(cra_hello()))
    ),
    ?assertMatch([4, ?WAMP_CRA_AUTH | _], polled(Pid)),
    ?assertMatch([3, _, ?WAMP_ERROR_TIMEOUT | _], polled(Pid)),
    ?assert(now_ms() - Start >= ?AUTH_TIMEOUT),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    after 5000 -> ct:fail(transport_session_alive)
    end.

%% =============================================================================
%% No HELLO at all
%% =============================================================================

a_websocket_connection_without_hello_is_aborted(_Config) ->
    {Conn, Ws} = ws_open(),
    ?assertMatch([3, _, ?WAMP_ERROR_TIMEOUT | _], ws_recv(Conn, Ws)),
    ok = ws_await_closed(Conn, Ws).

a_rawsocket_connection_without_hello_is_aborted(_Config) ->
    Sock = raw_open(),
    ?assertMatch([3, _, ?WAMP_ERROR_TIMEOUT | _], raw_recv(Sock)),
    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 5000)).

%% No RawSocket handshake: there is no serializer for an ABORT, so the router
%% closes the connection after the deadline and sends nothing.
a_rawsocket_connection_without_handshake_is_closed(_Config) ->
    Start = now_ms(),
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1},
        ranch:get_port(wamp_tcp),
        [binary, {active, false}],
        5000
    ),
    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 5000)),
    ?assert(now_ms() - Start >= ?AUTH_TIMEOUT).

%% The deadline runs from the moment the socket is ready, not from the
%% handshake: a handshake sent twice the deadline after connecting finds the
%% connection closed. Counted from the handshake, it would get the handshake
%% reply and the ABORT a deadline later. The case checks which of the two
%% happens, not when, so a slow node cannot make it fail.
a_late_rawsocket_handshake_keeps_the_deadline_of_the_accept(_Config) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1},
        ranch:get_port(wamp_tcp),
        [binary, {active, false}],
        5000
    ),
    timer:sleep(2 * ?AUTH_TIMEOUT),
    _ = gen_tcp:send(Sock, <<16#7F, 15:4, 1:4, 0:8, 0:8>>),
    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 4, 5000)).

%% =============================================================================
%% A session opened before the deadline
%% =============================================================================

%% WELCOME ends the deadline: the session is still served twice the deadline
%% later. The SUBSCRIBE after the wait gets SUBSCRIBED, so the connection is
%% open and the session is the one WELCOME announced.
a_websocket_session_opened_in_time_outlives_the_deadline(_Config) ->
    {Conn, Ws} = ws_open(),
    ok = ws_send(Conn, Ws, open_hello()),
    ?assertMatch([2 | _], ws_recv(Conn, Ws)),
    timer:sleep(2 * ?AUTH_TIMEOUT),
    ok = ws_send(Conn, Ws, subscribe()),
    ?assertMatch([33, 1 | _], ws_recv(Conn, Ws)),
    ok = gun:close(Conn).

a_rawsocket_session_opened_in_time_outlives_the_deadline(_Config) ->
    Sock = raw_open(),
    ok = raw_send(Sock, open_hello()),
    ?assertMatch([2 | _], raw_recv(Sock)),
    timer:sleep(2 * ?AUTH_TIMEOUT),
    ok = raw_send(Sock, subscribe()),
    ?assertMatch([33, 1 | _], raw_recv(Sock)),
    ok = gen_tcp:close(Sock).

%% =============================================================================
%% No deadline
%% =============================================================================

%% With `auth_timeout = infinity` a CHALLENGE that is not answered for twice
%% the deadline of the other cases leaves the connection open: nothing arrives
%% and the next AUTHENTICATE is still read (it is refused, the authid is
%% unknown, so the reply is ABORT `wamp.error.authentication_failed`).
an_infinite_auth_timeout_sets_no_deadline(_Config) ->
    Sock = raw_open(),
    ok = raw_send(Sock, cra_hello()),
    ?assertMatch([4, ?WAMP_CRA_AUTH | _], raw_recv(Sock)),
    ?assertEqual({error, timeout}, gen_tcp:recv(Sock, 0, 2 * ?AUTH_TIMEOUT)),
    ok = raw_send(Sock, [5, ~"c2lnbmF0dXJl", #{}]),
    ?assertMatch([3, _, ?WAMP_AUTHENTICATION_FAILED | _], raw_recv(Sock)),
    ok = gen_tcp:close(Sock).

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% Sets `auth_timeout` on the node's WebSocket and RawSocket listeners. The
%% listeners keep running; a connection reads the setting when it opens.
set_auth_timeout(Timeout, Config) ->
    Listeners = [
        {Name, maybe_set_auth_timeout(Name, Spec, Timeout)}
     || {Name, Spec} <- ?config(listeners, Config)
    ],
    ok = bondy_config:set(listeners, Listeners),
    bondy_listener_manager:init().

maybe_set_auth_timeout(Name, Spec, Timeout) when
    Name =:= api_gateway_http; Name =:= wamp_tcp
->
    Spec#{auth_timeout => Timeout};
maybe_set_auth_timeout(Name, Spec, _) when is_atom(Name) ->
    Spec.

cra_hello() ->
    [
        1,
        ?CRA_REALM,
        #{
            ~"roles" => #{~"caller" => #{}},
            ~"authid" => ~"ghost",
            ~"authmethods" => [?WAMP_CRA_AUTH]
        }
    ].

open_hello() ->
    [1, ?OPEN_REALM, #{~"roles" => #{~"subscriber" => #{}}}].

subscribe() ->
    [32, 1, #{}, ~"com.example.auth_timeout.topic"].

now_ms() ->
    erlang:monotonic_time(millisecond).

ws_open() ->
    {ok, Conn} = gun:open("127.0.0.1", 18080, #{protocols => [http]}),
    {ok, http} = gun:await_up(Conn, 5000),
    Ws = gun:ws_upgrade(Conn, "/ws", [], #{
        protocols => [{~"wamp.2.json", gun_ws_h}]
    }),
    receive
        {gun_upgrade, Conn, Ws, [~"websocket"], _} -> {Conn, Ws}
    after 5000 -> ct:fail(no_websocket)
    end.

ws_send(Conn, Ws, Message) ->
    gun:ws_send(Conn, Ws, {text, iolist_to_binary(json:encode(Message))}).

ws_recv(Conn, Ws) ->
    receive
        {gun_ws, Conn, Ws, {text, Bin}} -> json:decode(Bin)
    after 5000 -> ct:fail(no_websocket_message)
    end.

%% The server closes the WebSocket: a close frame, or the connection going
%% down.
ws_await_closed(Conn, Ws) ->
    receive
        {gun_ws, Conn, Ws, close} -> ok;
        {gun_ws, Conn, Ws, {close, _, _}} -> ok;
        {gun_down, Conn, _, _, _} -> ok
    after 5000 -> ct:fail(websocket_not_closed)
    end,
    gun:close(Conn).

raw_open() ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1},
        ranch:get_port(wamp_tcp),
        [binary, {active, false}],
        5000
    ),
    ok = gen_tcp:send(Sock, <<16#7F, 15:4, 1:4, 0:8, 0:8>>),
    {ok, <<16#7F, _:4, 1:4, 0:8, 0:8>>} = gen_tcp:recv(Sock, 4, 5000),
    Sock.

raw_send(Sock, Message) ->
    Bin = iolist_to_binary(json:encode(Message)),
    gen_tcp:send(Sock, [<<0:5, 0:3, (byte_size(Bin)):24>>, Bin]).

raw_recv(Sock) ->
    {ok, <<0:5, 0:3, Len:24>>} = gen_tcp:recv(Sock, 4, 5000),
    {ok, Bin} = gen_tcp:recv(Sock, Len, 5000),
    json:decode(Bin).

%% The next message a long-poll client receives, as decoded JSON.
polled(Pid) ->
    case bondy_http_transport_session:poll_receive(Pid, 5000) of
        {ok, {replies, [Bin]}} ->
            json:decode(iolist_to_binary(Bin));
        {ok, {messages, [M]}} ->
            json:decode(bondy_wamp_encoding:encode(M, json))
    end.
