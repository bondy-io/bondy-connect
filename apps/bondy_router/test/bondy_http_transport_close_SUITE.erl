%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_http_transport_close_SUITE).
-moduledoc """
The last message the router sends before it closes a WAMP session over HTTP
long-poll or SSE (an ABORT or a GOODBYE) reaches a client that has no receive
request or SSE stream open at that moment. The client's next receive gets it,
after anything queued before it, and the receive after that finds no
transport. Driven over real HTTP requests to the test node's
`api_gateway_http` listener. Each case sets `auth_timeout` on that listener to
1000 ms and puts the node's inventory back afterwards.
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_security.hrl").

-compile([export_all, nowarn_export_all]).

-define(PORT, 18080).
-define(AUTH_TIMEOUT, 1000).
-define(CRA_REALM, ~"com.example.test.http_close.cra").
-define(OPEN_REALM, ~"com.example.test.http_close.open").
-define(MISSING_REALM, ~"com.example.test.http_close.missing").

all() ->
    [
        a_longpoll_abort_waits_for_the_next_receive,
        a_longpoll_auth_timeout_abort_waits_for_the_next_receive,
        a_longpoll_client_receives_the_backlog_before_the_goodbye,
        a_send_after_the_abort_does_not_lose_it,
        a_longpoll_client_receives_nothing_queued_after_the_abort,
        an_unclaimed_abort_ends_the_transport,
        an_sse_abort_waits_for_the_next_stream,
        an_sse_stream_carries_nothing_queued_after_the_abort,
        an_sse_abort_reaches_a_connected_stream_once
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    {ok, _} = application:ensure_all_started(gun),
    _ = bondy_realm:create(#{
        uri => ?CRA_REALM,
        description => ~"http_close test realm with wampcra",
        authmethods => [?WAMP_CRA_AUTH],
        security_enabled => true
    }),
    _ = bondy_realm:create(#{
        uri => ?OPEN_REALM,
        description => ~"http_close test realm with security disabled",
        security_enabled => false
    }),
    [{listeners, bondy_config:get(listeners)} | Config].

end_per_suite(Config) ->
    {save_config, Config}.

init_per_testcase(_, Config) ->
    Listeners = [
        {Name, maybe_set_auth_timeout(Name, Spec)}
     || {Name, Spec} <- ?config(listeners, Config)
    ],
    ok = bondy_config:set(listeners, Listeners),
    ok = bondy_listener_manager:init(),
    {ok, Conn} = gun:open("127.0.0.1", ?PORT, #{protocols => [http]}),
    {ok, http} = gun:await_up(Conn, 5000),
    [{conn, Conn} | Config].

end_per_testcase(_, Config) ->
    ok = gun:close(?config(conn, Config)),
    ok = bondy_config:set(listeners, ?config(listeners, Config)),
    ok = bondy_listener_manager:init().

%% =============================================================================
%% LONG-POLL
%% =============================================================================

%% A HELLO for a realm that does not exist is refused with an ABORT while no
%% receive is open. The next receive gets the ABORT; the one after it finds no
%% transport.
a_longpoll_abort_waits_for_the_next_receive(Config) ->
    Conn = ?config(conn, Config),
    Id = lp_open(Conn),
    ?assertEqual(202, lp_send(Conn, Id, hello(?MISSING_REALM))),
    ?assertMatch({200, [3, _, ?WAMP_NO_SUCH_REALM | _]}, lp_receive(Conn, Id)),
    ?assertMatch({404, _}, lp_receive(Conn, Id)).

%% The ABORT for a CHALLENGE not answered before `auth_timeout` comes from a
%% timer in the transport session, not from a request. It waits for the next
%% receive the same way.
a_longpoll_auth_timeout_abort_waits_for_the_next_receive(Config) ->
    Conn = ?config(conn, Config),
    Id = lp_open(Conn),
    ?assertEqual(202, lp_send(Conn, Id, cra_hello())),
    ?assertMatch({200, [4, ?WAMP_CRA_AUTH | _]}, lp_receive(Conn, Id)),
    timer:sleep(2 * ?AUTH_TIMEOUT),
    ?assertMatch({200, [3, _, ?WAMP_ERROR_TIMEOUT | _]}, lp_receive(Conn, Id)),
    ?assertMatch({404, _}, lp_receive(Conn, Id)).

%% Nothing is received until the router has answered the client's GOODBYE.
%% WELCOME and SUBSCRIBED were queued before the router's GOODBYE, so they
%% come first, in the order they were sent, one per receive.
a_longpoll_client_receives_the_backlog_before_the_goodbye(Config) ->
    Conn = ?config(conn, Config),
    Id = lp_open(Conn),
    ?assertEqual(202, lp_send(Conn, Id, hello(?OPEN_REALM))),
    ?assertEqual(202, lp_send(Conn, Id, subscribe())),
    ?assertEqual(202, lp_send(Conn, Id, goodbye())),
    ?assertMatch({200, [2 | _]}, lp_receive(Conn, Id)),
    ?assertMatch({200, [33, 1 | _]}, lp_receive(Conn, Id)),
    ?assertMatch({200, [6, _, ?WAMP_GOODBYE_AND_OUT]}, lp_receive(Conn, Id)),
    ?assertMatch({404, _}, lp_receive(Conn, Id)).

%% A message the client sends after the router closed the session is refused,
%% and the ABORT is still there for the next receive.
a_send_after_the_abort_does_not_lose_it(Config) ->
    Conn = ?config(conn, Config),
    Id = lp_open(Conn),
    ?assertEqual(202, lp_send(Conn, Id, hello(?MISSING_REALM))),
    ?assertEqual(400, lp_send(Conn, Id, hello(?OPEN_REALM))),
    ?assertMatch({200, [3, _, ?WAMP_NO_SUCH_REALM | _]}, lp_receive(Conn, Id)),
    ?assertMatch({404, _}, lp_receive(Conn, Id)).

%% A delivery the router queues after the session closed (one that raced the
%% close) is not the client's: the receive after the ABORT finds no transport.
a_longpoll_client_receives_nothing_queued_after_the_abort(Config) ->
    Conn = ?config(conn, Config),
    Id = lp_open(Conn),
    ?assertEqual(202, lp_send(Conn, Id, hello(?MISSING_REALM))),
    ok = bondy_http_transport_queue:enqueue(Id, late_event(), #{}),
    ?assertMatch({200, [3, _, ?WAMP_NO_SUCH_REALM | _]}, lp_receive(Conn, Id)),
    ?assertMatch({404, _}, lp_receive(Conn, Id)).

%% A client that never comes back does not keep the transport: its process
%% ends on its own.
an_unclaimed_abort_ends_the_transport(Config) ->
    Conn = ?config(conn, Config),
    Id = lp_open(Conn),
    Pid = bondy_http_transport_session:whereis(Id),
    MRef = monitor(process, Pid),
    ?assertEqual(202, lp_send(Conn, Id, hello(?MISSING_REALM))),
    receive
        {'DOWN', MRef, process, Pid, _} -> ok
    after 15000 -> ct:fail(transport_session_alive)
    end,
    ?assertMatch({404, _}, lp_receive(Conn, Id)).

%% =============================================================================
%% SSE
%% =============================================================================

%% The ABORT arrives while no stream is open. The next stream gets it and then
%% ends; a stream after that finds no transport.
an_sse_abort_waits_for_the_next_stream(Config) ->
    Conn = ?config(conn, Config),
    Id = sse_open(Conn),
    ?assertEqual(202, sse_send(Conn, Id, hello(?MISSING_REALM))),
    ?assertMatch(
        {200, [[3, _, ?WAMP_NO_SUCH_REALM | _]]}, sse_stream(Conn, Id)
    ),
    ?assertMatch({404, _}, sse_stream(Conn, Id)).

%% The stream that takes the ABORT ends after it, and what the router queued
%% after the close is not sent.
an_sse_stream_carries_nothing_queued_after_the_abort(Config) ->
    Conn = ?config(conn, Config),
    Id = sse_open(Conn),
    ?assertEqual(202, sse_send(Conn, Id, hello(?MISSING_REALM))),
    ok = bondy_http_transport_queue:enqueue(Id, late_event(), #{}),
    ?assertMatch(
        {200, [[3, _, ?WAMP_NO_SUCH_REALM | _]]}, sse_stream(Conn, Id)
    ),
    ?assertMatch({404, _}, sse_stream(Conn, Id)).

%% A stream that is open when the router aborts gets the ABORT once, then
%% ends.
an_sse_abort_reaches_a_connected_stream_once(Config) ->
    Conn = ?config(conn, Config),
    Id = sse_open(Conn),
    Ref = gun:get(Conn, sse_path(Id, "receive"), [
        {~"accept", ~"text/event-stream"}
    ]),
    {response, nofin, 200, _} = gun:await(Conn, Ref, 5000),
    {ok, Send} = gun:open("127.0.0.1", ?PORT, #{protocols => [http]}),
    {ok, http} = gun:await_up(Send, 5000),
    ?assertEqual(202, sse_send(Send, Id, hello(?MISSING_REALM))),
    ok = gun:close(Send),
    ?assertMatch([[3, _, ?WAMP_NO_SUCH_REALM | _]], sse_events(Conn, Ref)).

%% =============================================================================
%% PRIVATE
%% =============================================================================

maybe_set_auth_timeout(api_gateway_http, Spec) ->
    Spec#{auth_timeout => ?AUTH_TIMEOUT};
maybe_set_auth_timeout(Name, Spec) when is_atom(Name) ->
    Spec.

hello(Realm) ->
    [1, Realm, #{~"roles" => #{~"subscriber" => #{}}}].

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

subscribe() ->
    [32, 1, #{}, ~"com.example.http_close.topic"].

goodbye() ->
    [6, #{}, ?WAMP_CLOSE_NORMAL].

late_event() ->
    #event{
        subscription_id = 1,
        publication_id = 1,
        details = #{},
        args = [~"after the close"],
        kwargs = undefined
    }.

post(Conn, Path, Body) ->
    Ref = gun:post(
        Conn, Path, [{~"content-type", ~"application/json"}], Body
    ),
    case gun:await(Conn, Ref, 10000) of
        {response, fin, Status, _} ->
            {Status, <<>>};
        {response, nofin, Status, _} ->
            {ok, Reply} = gun:await_body(Conn, Ref, 10000),
            {Status, Reply}
    end.

lp_path(Id, Action) ->
    iolist_to_binary(["/wamp/longpoll/", Id, "/", Action]).

lp_open(Conn) ->
    {200, Reply} = post(
        Conn,
        "/wamp/longpoll/open",
        json:encode(#{~"protocols" => [~"wamp.2.json"]})
    ),
    #{~"transport" := Id} = json:decode(Reply),
    Id.

lp_send(Conn, Id, Message) ->
    {Status, _} = post(Conn, lp_path(Id, "send"), json:encode(Message)),
    Status.

%% The next message a long-poll client receives, as decoded JSON, or the
%% status of a receive that returned none.
lp_receive(Conn, Id) ->
    case post(Conn, lp_path(Id, "receive"), <<>>) of
        {200, Reply} -> {200, json:decode(Reply)};
        {Status, Reply} -> {Status, Reply}
    end.

sse_path(Id, Action) ->
    iolist_to_binary(["/wamp/sse/", Id, "/", Action]).

sse_open(Conn) ->
    {200, Reply} = post(
        Conn,
        "/wamp/sse/open",
        json:encode(#{~"protocols" => [~"wamp.2.json.sse"]})
    ),
    #{~"transport" := Id} = json:decode(Reply),
    Id.

sse_send(Conn, Id, Message) ->
    {Status, _} = post(Conn, sse_path(Id, "send"), json:encode(Message)),
    Status.

%% Opens a stream and reads it to its end: the WAMP messages it carried, or
%% the status of a stream that was refused.
sse_stream(Conn, Id) ->
    Ref = gun:get(Conn, sse_path(Id, "receive"), [
        {~"accept", ~"text/event-stream"}
    ]),
    case gun:await(Conn, Ref, 5000) of
        {response, nofin, 200, _} ->
            {200, sse_events(Conn, Ref)};
        {response, nofin, Status, _} ->
            {ok, Reply} = gun:await_body(Conn, Ref, 5000),
            {Status, Reply}
    end.

%% The `wamp` events of a stream, decoded, once the server has ended it.
sse_events(Conn, Ref) ->
    {ok, Body} = gun:await_body(Conn, Ref, 10000),
    [
        json:decode(Data)
     || Event <- binary:split(Body, ~"\n\n", [global, trim_all]),
        {match, [Data]} <- [
            re:run(
                Event,
                ~"^event: wamp\ndata: (.*)$",
                [{capture, all_but_first, binary}, dotall]
            )
        ]
    ].
