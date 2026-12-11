%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_connect_resilience_SUITE).

-moduledoc """
Resilience tests.

- **Config** (pure): `reconnect`/`ping`/`network_timeout` defaults, user-merge
  and validation.
- **Keepalive** (live): an idle connection configured with a short ping interval
  survives well past its idle timeout — proving the router answers our pings and
  no false reconnect happens.
- **Reconnect + replay** (live): abruptly killing a connection's *server-side*
  ranch handler drops the socket without a GOODBYE; the client reconnects and
  replays its declared registration so the procedure is callable again. The
  new session numbers its requests from 1, as WAMP requires of session-scope
  ids.
- **Revocation** (live): a router-driven `registration_revocation` drops only
  the *established* registration (the callee survives, stops serving it) while
  keeping the *declared* entry, so a later reconnect replays it — a revocation
  is session-scoped and must not survive the reconnect.
- **Fail-fast** (live): an in-flight async call is terminated with
  `{error, #{kind := client, reason := disconnected}}` when the link drops;
  and the initial connect to a dead endpoint fails fast by default (no
  blocking on retries).
- **A request the SDK cannot send** (live): an argument, keyword argument or
  option the session's serializer cannot write, an option of the wrong type,
  or arguments that are not a list. The connection process serves every
  request on the connection, so such a request must be refused to its sender
  alone: the connection keeps its pid and a call already in flight on it
  completes. Covered for CALL, PUBLISH, a progressive-call chunk, a callee
  reply and a callee's progressive result, on JSON, msgpack and CBOR, the
  serializers the SDK offers (`bondy_connect_framing:serializer()`). The
  CALL, PUBLISH and callee reply cases run on every one; the others on JSON.
  All run over TCP; the other transports reach the same
  `bondy_connect_codec:serialize/3`, which `bondy_connect_codec_SUITE` covers
  on its own.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_connect.hrl").

-compile([nowarn_export_all, export_all]).

-define(REALM, <<"com.example.bondy_connect.m4.resilience">>).
-define(HOST, "127.0.0.1").
-define(PORT, 18082).
-define(DEAD_PORT, 18099).
%% The refusal of a message serializer `S` cannot write, as `call/*` and
%% `publish_ack/*` tag it; `publish/*` and `send_input/4` return it untagged.
-define(REFUSED(S), {error, #{kind => client, reason => {unencodable, S}}}).

all() ->
    [
        %% pure config
        config_defaults,
        config_merge_user_over_defaults,
        config_rejects_bad_option,
        config_handler_options,
        config_handler_rate_is_checked_when_configured,

        %% live
        ping_keepalive_survives_idle,
        ping_failure_triggers_reconnect,
        reconnect_replays_registration,
        reconnect_restarts_request_ids,
        malformed_frame_triggers_reconnect,
        revocation_keeps_declared_replays_on_reconnect,
        register_duplicate_uri_errors,
        unregister_unknown_ref_errors,
        in_flight_call_fails_on_drop,
        initial_connect_fails_fast,
        transient_abort_retries_until_admitted,
        transient_abort_retry_backs_off,
        permanent_abort_still_fails_fast,
        connect_error_reports_the_router_reason,
        initial_connect_retries_when_enabled,
        reconnect_budget_exhaustion_gives_up,
        pre_session_drops_back_off_and_give_up,
        shutdown_goodbye_reconnects_after_delay,

        %% a request the SDK cannot send
        an_unencodable_argument_is_refused,
        an_unencodable_keyword_argument_is_refused,
        an_unencodable_publication_is_refused,
        an_option_of_the_wrong_type_is_refused,
        an_unencodable_extension_option_is_refused,
        arguments_that_are_not_a_list_are_refused,
        an_unencodable_stream_chunk_is_refused,
        an_unencodable_callee_reply_is_an_internal_error,
        an_unencodable_progressive_result_ends_the_invocation,
        an_oversized_callee_reply_is_an_internal_error,
        a_refused_registration_or_subscription_is_not_declared,
        a_uri_that_is_not_utf8_raises_in_the_caller,
        a_registration_the_router_refuses_is_not_declared,
        a_registration_in_flight_at_a_disconnect_is_not_declared,
        a_registration_that_times_out_is_not_declared,
        a_late_confirmation_is_undone,
        a_refused_async_call_is_delivered_as_a_call_error,
        a_callee_reply_that_cannot_be_built_is_an_internal_error,
        an_invalid_handler_return_is_not_logged,
        a_stream_operation_before_the_session_is_not_established
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    {ok, _} = application:ensure_all_started(bondy_connect_sdk),
    ok = add_anon_realm(?REALM),
    Config.

end_per_suite(_) ->
    ok.

%% =============================================================================
%% CONFIG (pure)
%% =============================================================================

config_defaults(_) ->
    {ok, C} = bondy_connect_config:validate(#{realm => ?REALM}),
    R = maps:get(reconnect, C),
    ?assertEqual(true, maps:get(enabled, R)),
    ?assertEqual(false, maps:get(retry_initial_connect, R)),
    ?assertEqual(10, maps:get(max_retries, R)),
    ?assertEqual(3000, maps:get(interval, R)),
    ?assertEqual(true, maps:get(backoff_enabled, R)),
    P = maps:get(ping, C),
    ?assertEqual(true, maps:get(enabled, P)),
    ?assertEqual(30000, maps:get(idle_timeout, P)),
    ?assertEqual(10000, maps:get(timeout, P)),
    ?assertEqual(3, maps:get(max_attempts, P)),
    ?assertEqual(60000, maps:get(network_timeout, C)).

config_merge_user_over_defaults(_) ->
    {ok, C} = bondy_connect_config:validate(#{
        realm => ?REALM,
        reconnect => #{enabled => false, max_retries => 3}
    }),
    R = maps:get(reconnect, C),
    %% user values win, untouched defaults survive
    ?assertEqual(false, maps:get(enabled, R)),
    ?assertEqual(3, maps:get(max_retries, R)),
    ?assertEqual(3000, maps:get(interval, R)).

config_rejects_bad_option(_) ->
    ?assertMatch(
        {error, {unknown_option, reconnect, bogus}},
        bondy_connect_config:validate(#{
            realm => ?REALM, reconnect => #{bogus => 1}
        })
    ),
    ?assertMatch(
        {error, {invalid_option, ping, enabled, yes}},
        bondy_connect_config:validate(#{
            realm => ?REALM, ping => #{enabled => yes}
        })
    ),
    ?assertMatch(
        {error, {invalid_option, reconnect, max_retries, -1}},
        bondy_connect_config:validate(#{
            realm => ?REALM, reconnect => #{max_retries => -1}
        })
    ),
    ?assertMatch(
        {error, {invalid_network_timeout, -1}},
        bondy_connect_config:validate(#{realm => ?REALM, network_timeout => -1})
    ).

%% The optional `handler' load-regulation config is plumbed through
%% validation so `max_concurrency'/`rate' are reachable by the connection's
%% `bondy_connect_load:new/1' (an absent `handler' means unlimited, no rate).
config_handler_options(_) ->
    {ok, C0} = bondy_connect_config:validate(#{realm => ?REALM}),
    ?assertEqual(#{}, maps:get(handler, C0)),

    {ok, C1} = bondy_connect_config:validate(#{
        realm => ?REALM, handler => #{max_concurrency => 4}
    }),
    ?assertEqual(#{max_concurrency => 4}, maps:get(handler, C1)),

    ?assertMatch(
        {error, {invalid_option, handler, max_concurrency, -1}},
        bondy_connect_config:validate(#{
            realm => ?REALM, handler => #{max_concurrency => -1}
        })
    ),
    ?assertMatch(
        {error, {unknown_option, handler, bogus}},
        bondy_connect_config:validate(#{
            realm => ?REALM, handler => #{bogus => 1}
        })
    ).

%% A `handler.rate` the token bucket cannot hold is refused when the client is
%% configured, with `{invalid_option, handler, rate, Value}`, instead of raising
%% `badarg` later in the connection process. The check builds the bucket as the
%% connection does, so it accepts exactly what the connection can use: a
%% `rate` without `capacity` takes the default burst. Covers a zero rate, a zero
%% capacity, a rate over the bucket's bound and a value that is not a map.
config_handler_rate_is_checked_when_configured(_) ->
    [
        ?assertEqual(
            {error, {invalid_option, handler, rate, Rate}},
            bondy_connect_config:validate(#{
                realm => ?REALM, handler => #{rate => Rate}
            }),
            Rate
        )
     || Rate <- [
            #{rate => 0},
            #{capacity => 0},
            #{rate => 1_000_000_001, capacity => 1},
            fast
        ]
    ],
    [
        ?assertMatch(
            {ok, #{handler := #{rate := Rate}}},
            bondy_connect_config:validate(#{
                realm => ?REALM, handler => #{rate => Rate}
            }),
            Rate
        )
     || Rate <- [#{rate => 20, capacity => 100}, #{capacity => 5}, #{}]
    ].

%% =============================================================================
%% LIVE
%% =============================================================================

%% A connection with a short ping idle interval must stay established across an
%% idle period far longer than that interval: the router answers each ping and
%% the client never falsely reconnects.
ping_keepalive_survives_idle(_) ->
    {Conn, _Server} = connect_and_server(#{
        ping => #{
            enabled => true,
            idle_timeout => 300,
            timeout => 1000,
            max_attempts => 3
        }
    }),
    ?assertEqual(established, bondy_connect_client:status(Conn)),
    %% Idle ~7x the ping interval — several ping/pong cycles must occur.
    timer:sleep(2000),
    ?assertEqual(established, bondy_connect_client:status(Conn)),
    {ok, _} = bondy_connect_client:register(
        Conn, <<"com.example.res.ka">>, ok_handler()
    ),
    {ok, R} = bondy_connect_client:call(Conn, <<"com.example.res.ka">>, [
        <<"hi">>
    ]),
    ?assertEqual([<<"hi">>], maps:get(args, R)),
    ok = bondy_connect_client:disconnect(Conn).

%% The flip side of the above: a client whose pings go *unanswered* gives up
%% after `max_attempts` and reconnects. The client dials a **mock** raw-socket
%% server that completes the WAMP handshake + an anonymous WELCOME — so the
%% client genuinely reaches `established` — but then stays SILENT on pings. The
%% link is otherwise healthy, so the only possible cause of the reconnect is
%% the ping timeout, observed as a socket swap on the *same* connection process
%% (its Erlang port changes). A keepalive unable to give up on a silent link
%% leaves this case at `established` until the wait_until ceiling fires.
ping_failure_triggers_reconnect(_) ->
    Server = start_silent_server(),
    Port = silent_server_port(Server),
    try
        {ok, Conn} = bondy_connect_client:connect(#{
            transport => tcp,
            endpoint => {?HOST, Port},
            realm => ?REALM,
            auth => #{method => ?WAMP_ANON_AUTH},
            serializers => [json],
            ping => #{
                enabled => true,
                idle_timeout => 200,
                timeout => 200,
                max_attempts => 2
            }
        }),
        ?assertEqual(established, bondy_connect_client:status(Conn)),
        Port0 = socket_port(Conn),
        ?assert(is_port(Port0)),

        %% Unanswered pings exhaust the budget -> give up -> reconnect on a fresh
        %% socket (same connection pid). ~600ms to the first reconnect; poll up
        %% to 5s.
        ok = wait_until(
            fun() ->
                bondy_connect_client:status(Conn) =:= established andalso
                    is_port(socket_port(Conn)) andalso
                    socket_port(Conn) =/= Port0
            end,
            50,
            100
        ),
        ?assert(is_process_alive(conn_pid(Conn))),
        ok = bondy_connect_client:disconnect(Conn)
    after
        stop_silent_server(Server)
    end.

%% Killing the callee's server-side handler drops its socket without a GOODBYE;
%% the client reconnects and replays its declared registration, so the procedure
%% is callable again on the fresh session.
reconnect_replays_registration(_) ->
    Proc = <<"com.example.res.echo">>,
    {Callee, CalleeServer} = connect_and_server(#{}),
    {ok, _} = bondy_connect_client:register(Callee, Proc, echo_handler()),

    Caller = connect(#{}),
    {ok, R0} = bondy_connect_client:call(Caller, Proc, [<<"a">>]),
    ?assertEqual([<<"a">>], maps:get(args, R0)),

    true = is_process_alive(CalleeServer),
    _ = exit(CalleeServer, kill),

    ok = wait_until(
        fun() -> bondy_connect_client:status(Callee) =:= established end,
        100,
        100
    ),

    %% ...and the replayed registration makes the procedure callable again.
    ok = wait_until(
        fun() ->
            case bondy_connect_client:call(Caller, Proc, [<<"b">>]) of
                {ok, #{args := [<<"b">>]}} -> true;
                _ -> false
            end
        end,
        100,
        100
    ),

    ok = bondy_connect_client:disconnect(Caller),
    ok = bondy_connect_client:disconnect(Callee).

%% A malformed frame arriving on an established connection must trigger
%% on_transport_failure -> reconnect (the codec returns {protocol_error,_}),
%% NOT crash the gen_statem. We inject a valid raw-socket frame header whose
%% payload is undecodable WAMP straight into the connection's socket mailbox
%% (identical in shape to what the kernel delivers in {active, once} mode). The
%% same connection process must reconnect on a fresh socket and replay its
%% declared registration.
malformed_frame_triggers_reconnect(_) ->
    Proc = <<"com.example.res.malformed">>,
    Callee = connect(#{}),
    {ok, _} = bondy_connect_client:register(Callee, Proc, echo_handler()),

    Caller = connect(#{}),
    {ok, R0} = bondy_connect_client:call(Caller, Proc, [<<"a">>]),
    ?assertEqual([<<"a">>], maps:get(args, R0)),

    Port0 = socket_port(Callee),
    ?assert(is_port(Port0)),

    %% Frame: <<Reserved:5=0, Type:3=0 (message), Len:24, Payload>> with a
    %% payload that is not decodable WAMP -> codec {protocol_error,_}.
    Payload = <<"not-a-json">>,
    Frame = <<0:5, 0:3, (byte_size(Payload)):24, Payload/binary>>,
    conn_pid(Callee) ! {tcp, Port0, Frame},

    %% The reconnect opens a *new* socket (different port) on the *same*
    %% connection process — a definitive signal a genuine reconnect occurred
    %% (and that the statem did not crash/restart).
    ok = wait_until(
        fun() ->
            bondy_connect_client:status(Callee) =:= established andalso
                is_port(socket_port(Callee)) andalso
                socket_port(Callee) =/= Port0
        end,
        100,
        100
    ),
    ?assert(is_process_alive(conn_pid(Callee))),

    %% ...and the replayed registration makes the procedure callable again.
    ok = wait_until(
        fun() ->
            case bondy_connect_client:call(Caller, Proc, [<<"b">>]) of
                {ok, #{args := [<<"b">>]}} -> true;
                _ -> false
            end
        end,
        100,
        100
    ),

    ok = bondy_connect_client:disconnect(Caller),
    ok = bondy_connect_client:disconnect(Callee).

%% A router-driven registration_revocation (an unsolicited UNREGISTERED with
%% request_id 0) drops only the *established* registration: the callee stops
%% serving it but its connection survives. The *declared* entry is kept, and
%% because a revocation is scoped to the current session (Bondy has no durable
%% sessions) a later reconnect replays the declared registration and the
%% procedure is callable again — the revocation must NOT survive the reconnect
revocation_keeps_declared_replays_on_reconnect(_) ->
    Proc = <<"com.example.res.revoked">>,
    {Callee, CalleeServer} = connect_and_server(#{}),
    {ok, RegId} = bondy_connect_client:register(Callee, Proc, echo_handler()),

    Caller = connect(#{}),
    {ok, R0} = bondy_connect_client:call(Caller, Proc, [<<"a">>]),
    ?assertEqual([<<"a">>], maps:get(args, R0)),

    %% Inject a synthetic router revocation straight into the callee's socket
    %% mailbox: an unsolicited UNREGISTERED (request_id 0) naming RegId, framed
    %% with the same codec the router uses so it round-trips to the record the
    %% connection routes on.
    Port = socket_port(Callee),
    ?assert(is_port(Port)),
    Revocation = bondy_wamp_message:unregistered(0, #{registration => RegId}),
    Codec = bondy_connect_codec:new(json, 1048576, 1048576),
    {ok, Frame} = bondy_connect_codec:encode(Revocation, Codec),
    conn_pid(Callee) ! {tcp, Port, Frame},

    %% The established registration is gone: the router still routes the
    %% INVOCATION here, but the callee no longer knows RegId and answers
    %% no_such_registration — and its connection stays up (graceful handling,
    %% no crash/reconnect).
    ok = wait_until(
        fun() ->
            case bondy_connect_client:call(Caller, Proc, [<<"b">>]) of
                {error, #{kind := wamp, uri := ?WAMP_NO_SUCH_REGISTRATION}} ->
                    true;
                _ ->
                    false
            end
        end,
        100,
        100
    ),
    ?assertEqual(established, bondy_connect_client:status(Callee)),

    %% Force a reconnect (an abrupt server-side drop, which also clears the
    %% router-side registration). The kept declared entry replays, so the
    %% procedure is callable again — proving the revocation did not survive the
    %% reconnect.
    true = is_process_alive(CalleeServer),
    _ = exit(CalleeServer, kill),
    ok = wait_until(
        fun() -> bondy_connect_client:status(Callee) =:= established end,
        200,
        100
    ),
    ok = wait_until(
        fun() ->
            case bondy_connect_client:call(Caller, Proc, [<<"c">>]) of
                {ok, #{args := [<<"c">>]}} -> true;
                _ -> false
            end
        end,
        200,
        100
    ),

    ok = bondy_connect_client:disconnect(Caller),
    ok = bondy_connect_client:disconnect(Callee).

%% register/subscribe/unregister/unsubscribe share error_payload/1 with call*:
%% a router-refused REGISTER is a `kind := wamp` call_error(), not a bare atom.
register_duplicate_uri_errors(_) ->
    Proc = <<"com.example.res.duplicate">>,
    Callee1 = connect(#{}),
    {ok, _} = bondy_connect_client:register(Callee1, Proc, echo_handler()),

    Callee2 = connect(#{}),
    Result = bondy_connect_client:register(Callee2, Proc, echo_handler()),
    ?assertMatch(
        {error, #{kind := wamp, uri := ?WAMP_PROCEDURE_ALREADY_EXISTS}},
        Result
    ),

    ok = bondy_connect_client:disconnect(Callee1),
    ok = bondy_connect_client:disconnect(Callee2).

%% An unresolvable URI is rejected locally (no router round-trip) as a
%% `kind := client` call_error() — the sibling of register's `kind := wamp`
%% case above.
unregister_unknown_ref_errors(_) ->
    Callee = connect(#{}),
    ?assertEqual(
        {error, #{kind => client, reason => no_such_registration}},
        bondy_connect_client:unregister(
            Callee, <<"com.example.res.never_registered">>
        )
    ),
    ok = bondy_connect_client:disconnect(Callee).

%% An in-flight async call is terminated with {error, disconnected} (fail-fast)
%% when the caller's link drops.
in_flight_call_fails_on_drop(_) ->
    Proc = <<"com.example.res.slow">>,
    Self = self(),
    Callee = connect(#{}),
    %% A slow handler that first signals the test that it is running, so we drop
    %% the link only once the CALL is provably in flight on the callee — and the
    %% long sleep guarantees the real reply can never win the race against the
    %% disconnect (no fixed pre-kill sleep, no false "in flight").
    Handler = fun(_, _, _) ->
        Self ! invocation_started,
        timer:sleep(3000),
        {ok, #{args => [<<"too_late">>]}}
    end,
    {ok, _} = bondy_connect_client:register(Callee, Proc, Handler),

    {Caller, CallerServer} = connect_and_server(#{}),
    {ok, Token} = bondy_connect_client:call_async(Caller, Proc, []),
    receive
        invocation_started -> ok
    after 5000 ->
        ct:fail(invocation_not_started)
    end,

    _ = exit(CallerServer, kill),

    receive
        {bondy_connect_client, Token, Reply} ->
            ?assertEqual(
                {error, #{kind => client, reason => disconnected}}, Reply
            )
    after 5000 ->
        ct:fail(no_disconnected_reply)
    end,

    ok = bondy_connect_client:disconnect(Caller),
    ok = bondy_connect_client:disconnect(Callee).

%% By default the initial connect is fail-fast: a dead endpoint returns an error
%% promptly rather than blocking on the reconnect budget.
initial_connect_fails_fast(_) ->
    {Elapsed, Result} = timer:tc(fun() ->
        bondy_connect_client:connect(#{
            transport => tcp,
            endpoint => {?HOST, ?DEAD_PORT},
            realm => ?REALM,
            auth => #{method => ?WAMP_ANON_AUTH},
            serializers => [json]
        })
    end),
    ?assertMatch({error, _}, Result),
    %% Well under the 30s await_ready ceiling — proves it did not retry-loop.
    ?assert(Elapsed < 5000000).

%% A router ABORT whose `nature` is `transient` is NOT fatal: the HELLO
%% load-admission gate sheds new sessions under load with
%% `wamp.error.unavailable`, expecting well-behaved clients to back off and come
%% back. This is the FIRST connect, where `retry_initial_connect` defaults to
%% `false` — a transient abort is the opposite of the misconfiguration that
%% fail-fast exists for. The gate is closed deterministically rather than by
%% generating real load: suspend the sampler so it cannot re-evaluate (it
%% re-samples every 100ms), then flip the shared status cell it publishes.
transient_abort_retries_until_admitted(_) ->
    ok = force_hello_gate(closed),
    Parent = self(),

    %% `connect/1` blocks, so drive it from a helper and watch what it does.
    Pid = spawn_link(fun() ->
        Parent !
            {result, self(),
                bondy_connect_client:connect(#{
                    transport => tcp,
                    endpoint => {?HOST, ?PORT},
                    realm => ?REALM,
                    auth => #{method => ?WAMP_ANON_AUTH},
                    serializers => [json],
                    reconnect => #{backoff_min => 200, backoff_max => 500}
                })}
    end),

    %% It must still be trying: a fail-fast would have answered by now.
    receive
        {result, Pid, Early} ->
            ok = force_hello_gate(open),
            ct:fail({gave_up_on_transient_abort, Early})
    after 1500 ->
        ok
    end,

    %% Open the gate; the in-flight backoff loop must now get in.
    ok = force_hello_gate(open),
    receive
        {result, Pid, {ok, Conn}} ->
            ?assertEqual(established, bondy_connect_client:status(Conn)),
            ok = bondy_connect_client:disconnect(Conn);
        {result, Pid, Other} ->
            ct:fail({did_not_recover, Other})
    after 30000 ->
        ct:fail(no_reply_after_gate_opened)
    end.

%% Retrying is only half the contract — retrying WITHOUT backoff is worse than
%% not retrying at all, because an un-backed-off reconnect loop is itself what
%% keeps the router's run queues deep. The case above does not cover it (a hot
%% loop passes it just as happily). The trap is specific: on a refused
%% handshake the TCP connect SUCCEEDS every time, so the connect-failure path
%% never runs, and a plain re-entry into `connecting` would re-dial at once.
%% Count actual HELLO arrivals at the router over a fixed window: with the
%% `bondy_connect_retry` ladder engaged (min 300ms, jittered) a few attempts
%% fit.
transient_abort_retry_backs_off(_) ->
    ok = force_hello_gate(closed),
    Before = hello_refusals(),
    Parent = self(),

    Pid = spawn(fun() ->
        Parent !
            {result, self(),
                bondy_connect_client:connect(#{
                    transport => tcp,
                    endpoint => {?HOST, ?PORT},
                    realm => ?REALM,
                    auth => #{method => ?WAMP_ANON_AUTH},
                    serializers => [json],
                    reconnect => #{
                        backoff_min => 300, backoff_max => 5000, deadline => 0
                    }
                })}
    end),

    timer:sleep(3000),
    Attempts = hello_refusals() - Before,
    _ = exit(Pid, kill),
    ok = force_hello_gate(open),

    ?assert(Attempts >= 1),
    %% ...and must NOT have hammered. 3s of 300ms-and-growing jittered backoff
    %% is well under 20; a 0ms-timer loop is in the hundreds or thousands.
    ?assert(
        Attempts =< 20,
        lists:flatten(
            io_lib:format("no backoff: ~p HELLO refusals in 3s", [Attempts])
        )
    ).

%% @private Count of HELLOs the load gate has refused on this node.
hello_refusals() ->
    lists:sum([
        V
     || {_, V} <- prometheus_counter:values(default, bondy_wamp_dropped_total)
    ]).

%% The other half of the contract: a `permanent` abort must still fail fast.
%% An unknown realm is refused with `wamp.error.no_such_realm`, nature
%% `permanent` — retrying that forever would be strictly worse than surfacing it.
permanent_abort_still_fails_fast(_) ->
    {Elapsed, Result} = timer:tc(fun() ->
        bondy_connect_client:connect(#{
            transport => tcp,
            endpoint => {?HOST, ?PORT},
            realm => <<"com.example.no.such.realm.at.all">>,
            auth => #{method => ?WAMP_ANON_AUTH},
            serializers => [json]
        })
    end),
    ?assertMatch({error, _}, Result),
    ?assert(Elapsed < 5000000).

%% `connect/1` must say WHY it failed. Replying every waiter a flat
%% `{error, disconnected}` from `terminate/3` would make a wrong realm, a bad
%% credential and a router refusal indistinguishable — to the caller and to
%% anyone debugging one.
connect_error_reports_the_router_reason(_) ->
    Result = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, ?PORT},
        realm => <<"com.example.no.such.realm.at.all">>,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json]
    }),
    ?assertMatch(
        {error, {abort, <<"wamp.error.no_such_realm">>, _}}, Result
    ).

%% @private Force the router's HELLO admission gate open or closed.
force_hello_gate(State) ->
    Ref = persistent_term:get({bondy_regulator_load, status}),
    case State of
        closed ->
            ok = sys:suspend(bondy_regulator_load),
            atomics:put(Ref, 1, 1);
        open ->
            atomics:put(Ref, 1, 0),
            ok = sys:resume(bondy_regulator_load)
    end,
    ok.

%% With retry_initial_connect => true the initial connect retries the configured
%% budget and then returns an error (still bounded, no infinite block).
initial_connect_retries_when_enabled(_) ->
    Result = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, ?DEAD_PORT},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json],
        reconnect => #{
            enabled => true,
            retry_initial_connect => true,
            max_retries => 2,
            interval => 200,
            deadline => 0,
            backoff_enabled => false
        }
    }),
    ?assertMatch({error, _}, Result).

%% After a connection has *established once*, an abrupt server disappearance
%% drives the reconnect/backoff loop; once the retry budget is exhausted the
%% connection gives up and terminates with `{shutdown, {reconnect_failed, _}}`
%% (distinct from the *initial*-connect budget path above — this one only
%% becomes reachable via `established_once = true`). A mock raw-socket server
%% completes the handshake + WELCOME, then on cue closes both the live socket
%% (the client sees the drop) and the listen socket (so every reconnect attempt
%% is refused fast). Ping is disabled so the only reconnect driver is the drop.
reconnect_budget_exhaustion_gives_up(_) ->
    Server = start_drop_server(),
    Port = drop_server_port(Server),
    %% connect/1 blocks until established, so on return established_once is set.
    {ok, Conn} = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, Port},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json],
        ping => #{enabled => false},
        reconnect => #{
            enabled => true,
            retry_initial_connect => false,
            max_retries => 2,
            interval => 100,
            deadline => 0,
            backoff_enabled => false
        }
    }),
    ?assertEqual(established, bondy_connect_client:status(Conn)),
    Pid = conn_pid(Conn),
    Ref = erlang:monitor(process, Pid),
    %% Make the server vanish: the live socket close triggers the reconnect, the
    %% listen socket close makes each retry fail fast with econnrefused.
    ok = drop_server_drop(Server),
    try
        receive
            {'DOWN', Ref, process, Pid, Reason} ->
                ?assertMatch({shutdown, {reconnect_failed, _}}, Reason)
        after 5000 ->
            ct:fail(connection_did_not_give_up)
        end
    after
        stop_drop_server(Server)
    end,
    %% The process is gone for good — no restart.
    ?assertEqual(down, bondy_connect_client:status(Conn)).

%% A router that accepts every connection and drops it before WELCOME: after
%% the first session was up, each pre-session drop must consume the retry
%% budget with backoff, so the client gives up at the limit instead of
%% redialling at full speed with a fresh budget each time.
pre_session_drops_back_off_and_give_up(_) ->
    Server = start_flap_server(self()),
    Port = drop_server_port(Server),
    {ok, Conn} = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, Port},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json],
        ping => #{enabled => false},
        reconnect => #{
            enabled => true,
            retry_initial_connect => false,
            max_retries => 3,
            interval => 200,
            deadline => 0,
            backoff_enabled => false
        }
    }),
    Pid = conn_pid(Conn),
    Ref = erlang:monitor(process, Pid),
    ok = drop_server_drop(Server),
    try
        receive
            {'DOWN', Ref, process, Pid, Reason} ->
                ?assertMatch({shutdown, {reconnect_failed, _}}, Reason)
        after 10000 ->
            ct:fail({did_not_give_up, flap_dials()})
        end,
        %% The established dial, the first redial after the session dropped,
        %% then one per retry.
        Dials = flap_dials(),
        ?assert(Dials =< 6, {redialled_without_backoff, Dials})
    after
        stop_drop_server(Server)
    end.

%% A router announcing its shutdown (GOODBYE `wamp.close.system_shutdown`) is
%% reconnected to, but not at once: the GOODBYE consumes the retry budget, so
%% the next dial waits the configured interval.
shutdown_goodbye_reconnects_after_delay(_) ->
    Interval = 500,
    Server = start_goodbye_server(self()),
    Port = drop_server_port(Server),
    {ok, Conn} = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, Port},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json],
        ping => #{enabled => false},
        reconnect => #{
            enabled => true,
            retry_initial_connect => false,
            max_retries => 3,
            interval => Interval,
            deadline => 0,
            backoff_enabled => false
        }
    }),
    try
        ok = drop_server_drop(Server),
        GoodbyeAt =
            receive
                {goodbye_sent, T} -> T
            after 5000 -> ct:fail(no_goodbye)
            end,
        RedialAt =
            receive
                {redialed, T2} -> T2
            after 5000 -> ct:fail(no_redial)
            end,
        ?assert(
            RedialAt - GoodbyeAt >= Interval,
            {redialed_after_ms, RedialAt - GoodbyeAt}
        )
    after
        _ = bondy_connect_client:disconnect(Conn),
        stop_drop_server(Server)
    end.

reconnect_restarts_request_ids(_) ->
    Port = start_request_id_server(self()),
    {ok, Conn} = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, Port},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json],
        ping => #{enabled => false},
        reconnect => #{
            enabled => true,
            retry_initial_connect => false,
            max_retries => 3,
            interval => 100,
            deadline => 0,
            backoff_enabled => false
        }
    }),
    try
        ok = bondy_connect_client:publish(Conn, ~"com.example.topic", []),
        ?assertEqual({request_id, 1}, next_server_report()),
        ?assertEqual(welcomed, next_server_report()),
        ok = wait_until(
            fun() -> bondy_connect_client:status(Conn) =:= established end,
            50,
            100
        ),
        ok = bondy_connect_client:publish(Conn, ~"com.example.topic", []),
        ?assertEqual({request_id, 1}, next_server_report())
    after
        bondy_connect_client:disconnect(Conn)
    end.

%% =============================================================================
%% A REQUEST THE SDK CANNOT SEND (live)
%% =============================================================================

an_unencodable_argument_is_refused(_) ->
    [
        refused_alone(S, fun(Conn, Proc) ->
            ?assertEqual(
                ?REFUSED(S), bondy_connect_client:call(Conn, Proc, [self()])
            )
        end)
     || S <- [json, msgpack, cbor]
    ].

an_unencodable_keyword_argument_is_refused(_) ->
    [
        refused_alone(S, fun(Conn, Proc) ->
            ?assertEqual(
                ?REFUSED(S),
                bondy_connect_client:call(Conn, Proc, [], #{~"k" => make_ref()})
            )
        end)
     || S <- [json, msgpack, cbor]
    ].

-doc """
Both forms of PUBLISH: the check runs before anything is sent, so the
fire-and-forget form can return the refusal too.
""".
an_unencodable_publication_is_refused(_) ->
    Topic = ~"com.example.resilience.unencodable",
    [
        begin
            refused_alone(S, fun(Conn, _) ->
                ?assertEqual(
                    ?REFUSED(S),
                    bondy_connect_client:publish_ack(Conn, Topic, [self()])
                )
            end),
            refused_alone(S, fun(Conn, _) ->
                ?assertEqual(
                    {error, {unencodable, S}},
                    bondy_connect_client:publish(Conn, Topic, [self()])
                )
            end)
        end
     || S <- [json, msgpack, cbor]
    ].

-doc """
The message is built in the caller's process, so the constructor's exception
reaches the caller and nothing reaches the connection.
""".
an_option_of_the_wrong_type_is_refused(_) ->
    refused_alone(json, fun(Conn, Proc) ->
        ?assertError(
            {validation_failed, _},
            bondy_connect_client:call(
                Conn, Proc, [], #{}, #{disclose_me => ~"yes"}
            )
        )
    end).

-doc """
An extension option has no declared type, so its value reaches the encoder
unchecked.
""".
an_unencodable_extension_option_is_refused(_) ->
    refused_alone(json, fun(Conn, Proc) ->
        ?assertEqual(
            ?REFUSED(json),
            bondy_connect_client:call(
                Conn, Proc, [], #{}, #{'_routing_max_candidates' => self()}
            )
        )
    end).

-doc """
The message constructor refuses arguments that are not a list, in the process
of the caller. The stream functions check their own arguments. A CALL sent
with such arguments would make the router end the session.
""".
arguments_that_are_not_a_list_are_refused(_) ->
    refused_alone(json, fun(Conn, Proc) ->
        ?assertError(
            function_clause, bondy_connect_client:call(Conn, Proc, not_a_list)
        ),
        ?assertError(
            function_clause,
            bondy_connect_client:publish(Conn, ~"com.example.t", not_a_list)
        )
    end).

an_unencodable_stream_chunk_is_refused(_) ->
    Proc = ~"com.example.resilience.stream",
    Callee = connect(#{}),
    {ok, _} = bondy_connect_client:register(Callee, Proc, fun(
        [First], _, #{input := Input}
    ) ->
        {ok, #{args => [drain(Input, First)]}}
    end),
    refused_alone(json, fun(Conn, _) ->
        {ok, Token} = bondy_connect_client:call_stream(
            Conn, Proc, [1], #{}, #{}
        ),
        ?assertEqual(
            {error, {unencodable, json}},
            bondy_connect_client:send_input(Conn, Token, [self()], #{})
        )
    end),
    ok = bondy_connect_client:disconnect(Callee).

-doc """
A callee's reply is sent by its connection, so a reply the serializer cannot
write is answered as an invalid handler return is: the caller gets the SDK's
internal error, and the callee's connection keeps its pid and serves the next
call.
""".
an_unencodable_callee_reply_is_an_internal_error(_) ->
    [
        begin
            N = integer_to_binary(erlang:unique_integer([positive])),
            Proc = <<"com.example.resilience.bad_reply.", N/binary>>,
            Callee = connect(#{serializers => [S]}),
            CalleePid = conn_pid(Callee),
            Ref = erlang:monitor(process, CalleePid),
            {ok, _} = bondy_connect_client:register(Callee, Proc, fun
                ([~"bad"], _, _) -> {ok, #{args => [self()]}};
                ([~"good"], _, _) -> {ok, #{args => [~"good"]}}
            end),
            Caller = connect(#{}),
            ?assertMatch(
                {S, {error, #{uri := ?BONDY_CONNECT_INTERNAL_ERROR}}},
                {S, bondy_connect_client:call(Caller, Proc, [~"bad"])}
            ),
            ?assertMatch(
                {S, {ok, #{args := [~"good"]}}},
                {S, bondy_connect_client:call(Caller, Proc, [~"good"])}
            ),
            receive
                {'DOWN', Ref, process, CalleePid, Reason} ->
                    ct:fail({S, callee_connection_down, Reason})
            after 0 ->
                ok
            end,
            ok = bondy_connect_client:disconnect(Caller),
            ok = bondy_connect_client:disconnect(Callee)
        end
     || S <- [json, msgpack, cbor]
    ].

-doc """
A progressive result the serializer cannot write ends the invocation: the
caller gets the results sent before it and then the SDK's internal error, the
worker is killed, and the callee's connection keeps its pid. Dropping the
result alone would hand the caller an incomplete stream that looks complete.
""".
an_unencodable_progressive_result_ends_the_invocation(_) ->
    Proc = ~"com.example.resilience.bad_progress",
    Test = self(),
    Callee = connect(#{}),
    CalleePid = conn_pid(Callee),
    Ref = erlang:monitor(process, CalleePid),
    {ok, _} = bondy_connect_client:register(Callee, Proc, fun(
        _, _, #{progress := Progress}
    ) ->
        Test ! {worker, self()},
        ok = Progress([~"first"], #{}),
        ok = Progress([self()], #{}),
        timer:sleep(2000),
        Test ! callee_continued,
        {ok, #{args => [~"final"]}}
    end),
    Caller = connect(#{}),
    {ok, Token} = bondy_connect_client:call_async(
        Caller, Proc, [], #{}, #{receive_progress => true}
    ),
    Worker =
        receive
            {worker, W} -> W
        after 5000 -> ct:fail(handler_not_running)
        end,
    MRef = erlang:monitor(process, Worker),
    ?assertMatch({progress, #{args := [~"first"]}}, next_reply(Token)),
    ?assertMatch(
        {error, #{uri := ?BONDY_CONNECT_INTERNAL_ERROR}}, next_reply(Token)
    ),
    receive
        {'DOWN', MRef, process, Worker, _} -> ok;
        callee_continued -> ct:fail(invocation_not_ended)
    after 5000 ->
        ct:fail(worker_not_killed)
    end,
    receive
        {bondy_connect_client, Token, Extra} -> ct:fail({extra_reply, Extra})
    after 1000 -> ok
    end,
    receive
        {'DOWN', Ref, process, CalleePid, Reason} ->
            ct:fail({callee_connection_down, Reason})
    after 0 ->
        ok
    end,
    ok = bondy_connect_client:disconnect(Caller),
    ok = bondy_connect_client:disconnect(Callee).

-doc """
A callee reply or progressive result larger than a raw socket frame (2^24
bytes) is refused by the transport as `message_too_large`, and is handled as
an unencodable one is: a final reply is answered with the SDK's internal
error, and a progressive result ends the invocation with it. The callee's
connection keeps its pid. The case covers the size refusal over TCP with
json, not a dead link.
""".
an_oversized_callee_reply_is_an_internal_error(_) ->
    Proc = ~"com.example.resilience.oversized_reply",
    Oversized = binary:copy(~"x", 1 bsl 24),
    Callee = connect(#{}),
    CalleePid = conn_pid(Callee),
    Ref = erlang:monitor(process, CalleePid),
    {ok, _} = bondy_connect_client:register(Callee, Proc, fun
        ([~"final"], _, _) ->
            {ok, #{args => [Oversized]}};
        ([~"progress"], _, #{progress := Progress}) ->
            ok = Progress([Oversized], #{}),
            timer:sleep(2000),
            {ok, #{args => [~"final"]}}
    end),
    Caller = connect(#{}),
    ?assertMatch(
        {error, #{uri := ?BONDY_CONNECT_INTERNAL_ERROR}},
        bondy_connect_client:call(Caller, Proc, [~"final"])
    ),
    {ok, Token} = bondy_connect_client:call_async(
        Caller, Proc, [~"progress"], #{}, #{receive_progress => true}
    ),
    ?assertMatch(
        {error, #{uri := ?BONDY_CONNECT_INTERNAL_ERROR}}, next_reply(Token)
    ),
    receive
        {'DOWN', Ref, process, CalleePid, Reason} ->
            ct:fail({callee_connection_down, Reason})
    after 0 ->
        ok
    end,
    ok = bondy_connect_client:disconnect(Caller),
    ok = bondy_connect_client:disconnect(Callee).

-doc """
A reply the YIELD or ERROR constructor would refuse, here an error URI that is
not a URI, arguments that are not a list and keyword arguments that are not a
map, is an invalid handler return. The caller gets the SDK's internal error and
the callee's connection keeps its pid and serves the next call.
""".
a_callee_reply_that_cannot_be_built_is_an_internal_error(_) ->
    Proc = ~"com.example.resilience.unbuildable_reply",
    Callee = connect(#{}),
    CalleePid = conn_pid(Callee),
    Ref = erlang:monitor(process, CalleePid),
    {ok, _} = bondy_connect_client:register(Callee, Proc, fun
        ([~"bad_uri"], _, _) -> {error, #{uri => ~"bad uri!"}};
        ([~"bad_args"], _, _) -> {ok, #{args => not_a_list}};
        ([~"bad_kwargs"], _, _) -> {ok, #{args => [], kwargs => [a]}};
        ([~"bad_error_args"], _, _) -> {error, #{uri => ~"a.b", args => x}};
        ([~"good"], _, _) -> {ok, #{args => [~"good"]}}
    end),
    Caller = connect(#{}),
    [
        ?assertMatch(
            {error, #{uri := ?BONDY_CONNECT_INTERNAL_ERROR}},
            bondy_connect_client:call(Caller, Proc, [Bad]),
            Bad
        )
     || Bad <- [~"bad_uri", ~"bad_args", ~"bad_kwargs", ~"bad_error_args"]
    ],
    ?assertMatch(
        {ok, #{args := [~"good"]}},
        bondy_connect_client:call(Caller, Proc, [~"good"])
    ),
    receive
        {'DOWN', Ref, process, CalleePid, Reason} ->
            ct:fail({callee_connection_down, Reason})
    after 0 ->
        ok
    end,
    ok = bondy_connect_client:disconnect(Caller),
    ok = bondy_connect_client:disconnect(Callee).

-doc """
A handler return that is not a valid reply is reported with a warning that
does not carry the return, since the return holds the reply's payload. The
case covers arguments that are not a list; the log of a handler that raises
is not covered.
""".
an_invalid_handler_return_is_not_logged(_) ->
    Proc = ~"com.example.resilience.invalid_return_log",
    Secret = ~"SECRET-PAYLOAD-0123456789",
    Callee = connect(#{}),
    {ok, _} = bondy_connect_client:register(
        Callee, Proc, fun(_, _, _) -> {ok, #{args => Secret}} end
    ),
    Caller = connect(#{}),
    ok = logger:add_handler(?FUNCTION_NAME, ?MODULE, #{
        level => warning, config => #{pid => self()}
    }),
    try
        ?assertMatch(
            {error, #{uri := ?BONDY_CONNECT_INTERNAL_ERROR}},
            bondy_connect_client:call(Caller, Proc, [])
        ),
        receive
            {invalid_return_logged, Report} ->
                ?assertEqual(
                    nomatch,
                    binary:match(
                        iolist_to_binary(io_lib:format("~0p", [Report])), Secret
                    )
                )
        after 5000 -> ct:fail(no_warning)
        end
    after
        ok = logger:remove_handler(?FUNCTION_NAME),
        ok = bondy_connect_client:disconnect(Caller),
        ok = bondy_connect_client:disconnect(Callee)
    end.

%% logger handler callback: forwards the invalid handler return warning, and
%% nothing else, to the test process.
log(
    #{
        msg :=
            {report,
                #{
                    description :=
                        "Callee handler returned an unexpected value."
                } = Report}
    },
    #{config := #{pid := Pid}}
) ->
    Pid ! {invalid_return_logged, Report},
    ok;
log(_Event, _Config) ->
    ok.

-doc """
Before the session is established, the progressive-call operations return
`not_established`, as `call/*` does. The mock server completes the raw socket
handshake and never sends WELCOME, which holds the connection in
`establishing`. The other states before `established` are not covered.
""".
a_stream_operation_before_the_session_is_not_established(_) ->
    {ok, LSock} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {reuseaddr, true}
    ]),
    {ok, Port} = inet:port(LSock),
    Server = spawn(fun() ->
        receive
            go -> ok
        end,
        {ok, Sock} = gen_tcp:accept(LSock, 10000),
        {ok, Handshake} = gen_tcp:recv(Sock, 4, 5000),
        ok = gen_tcp:send(Sock, Handshake),
        receive
            stop -> ok
        end
    end),
    ok = gen_tcp:controlling_process(LSock, Server),
    Server ! go,
    {ok, Pid} = bondy_connect_manager:connect(undefined, #{
        transport => tcp,
        endpoint => {?HOST, Port},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json],
        ping => #{enabled => false},
        reconnect => #{enabled => false}
    }),
    try
        ok = wait_until(
            fun() -> bondy_connect_connection:status(Pid) =:= establishing end,
            100,
            20
        ),
        Uri = ~"com.example.resilience.before_established",
        NotEstablished = {error, not_established},
        Tagged = {error, #{kind => client, reason => not_established}},
        ?assertEqual(
            Tagged, bondy_connect_connection:call(Pid, Uri, [], #{}, #{})
        ),
        ?assertEqual(
            Tagged,
            bondy_connect_connection:call_stream(Pid, Uri, [], #{}, #{})
        ),
        ?assertEqual(
            NotEstablished,
            bondy_connect_connection:send_input(Pid, make_ref(), [], #{})
        ),
        ?assertEqual(
            NotEstablished,
            bondy_connect_connection:finish_input(Pid, make_ref(), [], #{})
        )
    after
        _ = bondy_connect_manager:disconnect(Pid),
        Server ! stop
    end.

-doc """
A REGISTER and a SUBSCRIBE sent but not yet answered when the link drops
return `disconnected`, and leave nothing declared for the reconnect to replay.
The mock server establishes the session, never answers, and then closes the
link; the case covers a disconnect, not a timeout.
""".
a_registration_in_flight_at_a_disconnect_is_not_declared(_) ->
    Server = start_drop_server(),
    {ok, Conn} = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, drop_server_port(Server)},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json],
        ping => #{enabled => false},
        reconnect => #{
            enabled => true,
            retry_initial_connect => false,
            max_retries => 100,
            interval => 100,
            deadline => 0,
            backoff_enabled => false
        }
    }),
    try
        [RegCaller, SubCaller] = in_flight_declarations(
            Conn, ~"com.example.resilience.in_flight"
        ),
        ok = drop_server_drop(Server),
        Disconnected = {error, #{kind => client, reason => disconnected}},
        ?assertEqual({register, Disconnected}, caller_result(RegCaller)),
        ?assertEqual({subscribe, Disconnected}, caller_result(SubCaller)),
        ?assertEqual({[], []}, declared(Conn))
    after
        ok = bondy_connect_client:disconnect(Conn),
        stop_drop_server(Server)
    end.

-doc """
A REGISTER and a SUBSCRIBE the router never answers return `timeout`, and
leave nothing declared for a reconnect to replay. The mock server establishes
the session and stays silent; the case covers the admin timeout, not a
disconnect.
""".
a_registration_that_times_out_is_not_declared(_) ->
    Server = start_silent_server(),
    {ok, Conn} = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, silent_server_port(Server)},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json],
        ping => #{enabled => false},
        reconnect => #{enabled => false}
    }),
    try
        [RegCaller, SubCaller] = in_flight_declarations(
            Conn, ~"com.example.resilience.timed_out"
        ),
        TimedOut = {error, #{kind => client, reason => timeout}},
        ?assertEqual({register, TimedOut}, caller_result(RegCaller)),
        ?assertEqual({subscribe, TimedOut}, caller_result(SubCaller)),
        ?assertEqual({[], []}, declared(Conn))
    after
        ok = bondy_connect_client:disconnect(Conn),
        stop_silent_server(Server)
    end.

-doc """
A REGISTERED or SUBSCRIBED that arrives after the request timed out is undone
with an UNREGISTER or UNSUBSCRIBE: its caller was told `timeout`, so nothing
is declared, and a registration left on the router would be answered with
`no_such_registration`. A late SUBSCRIBED that carries the id of a
subscription the connection holds is left alone: the router answers a second
SUBSCRIBE to a topic with the id of the first, so undoing it would remove the
first. The mock server is scripted by the case.

The case holds the connection for 300 ms while the callers issue the requests,
so each caller starts to wait before the connection does. A caller whose wait
ended first would be told `timeout` while the connection still accepted the
answer. Not covered: a late answer to a request replayed after a reconnect.
""".
a_late_confirmation_is_undone(_) ->
    Server = start_scripted_server(),
    {ok, Conn} = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, scripted_server_port(Server)},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json],
        ping => #{enabled => false},
        reconnect => #{enabled => false}
    }),
    Test = self(),
    Held = ~"com.example.resilience.late.held",
    Other = ~"com.example.resilience.late.other",
    Subscribe = fun(Topic) ->
        bondy_connect_client:subscribe(Conn, Topic, fun(_, _, _) -> ok end, #{})
    end,
    try
        _ = spawn_link(fun() -> Test ! {held, Subscribe(Held)} end),
        #subscribe{request_id = HeldReq} = scripted_next(Server, 5000),
        ok = scripted_send(Server, bondy_wamp_message:subscribed(HeldReq, 888)),
        receive
            {held, Result} -> ?assertEqual({ok, 888}, Result)
        after 5000 -> ct:fail(held_subscription_not_confirmed)
        end,
        Ops = [
            fun() ->
                bondy_connect_client:register(Conn, Other, ok_handler(), #{})
            end,
            fun() -> Subscribe(Other) end,
            fun() -> Subscribe(Held) end
        ],
        %% The connection takes the requests 300 ms after the callers issue
        %% them, so each caller starts waiting 300 ms before the connection
        %% does.
        ok = sys:suspend(conn_pid(Conn)),
        _ = [spawn_link(fun() -> Test ! {late, Op()} end) || Op <- Ops],
        ok = timer:sleep(300),
        ok = sys:resume(conn_pid(Conn)),
        Requests = [scripted_next(Server, 5000) || _ <- Ops],
        TimedOut = {error, #{kind => client, reason => timeout}},
        [
            receive
                {late, Late} -> ?assertEqual(TimedOut, Late)
            after 20000 -> ct:fail(request_did_not_time_out)
            end
         || _ <- Ops
        ],
        [#register{request_id = RegReq}] = [
            R
         || #register{} = R <- Requests
        ],
        [#subscribe{request_id = OtherReq}] = [
            R
         || #subscribe{topic_uri = T} = R <- Requests, T =:= Other
        ],
        [#subscribe{request_id = AgainReq}] = [
            R
         || #subscribe{topic_uri = T} = R <- Requests, T =:= Held
        ],
        ok = scripted_send(Server, bondy_wamp_message:registered(RegReq, 777)),
        ok = scripted_send(
            Server, bondy_wamp_message:subscribed(OtherReq, 999)
        ),
        ok = scripted_send(
            Server, bondy_wamp_message:subscribed(AgainReq, 888)
        ),
        ?assertMatch(
            #unregister{registration_id = 777}, scripted_next(Server, 5000)
        ),
        ?assertMatch(
            #unsubscribe{subscription_id = 999}, scripted_next(Server, 5000)
        ),
        ?assertEqual(none, scripted_next(Server, 1000)),
        {Regs, Subs} = declared(Conn),
        ?assertEqual({[], [Held]}, {Regs, [U || {U, _, _} <- Subs]})
    after
        ok = bondy_connect_client:disconnect(Conn),
        stop_scripted_server(Server)
    end.

-doc """
A REGISTER the router answers with an ERROR (here a second registration of a
procedure another session holds) returns that error, and leaves nothing
declared for a reconnect to replay. A refused second REGISTER of a procedure
the same connection holds leaves the first handler declared. The case covers a
router refusal, not a timeout or a disconnect while the request is in flight.
""".
a_registration_the_router_refuses_is_not_declared(_) ->
    Uri = ~"com.example.resilience.router_refused_registration",
    Holder = connect(#{}),
    {ok, _} = bondy_connect_client:register(Holder, Uri, ok_handler(), #{}),
    Conn = connect(#{reconnect => #{enabled => false}}),
    ?assertMatch(
        {error, #{kind := wamp}},
        bondy_connect_client:register(Conn, Uri, ok_handler(), #{})
    ),
    {Regs, _} = declared(Conn),
    ?assertEqual([], [U || {U, _, _} <- Regs, U =:= Uri]),
    Second = fun(_, _, _) -> {ok, #{args => [~"second"]}} end,
    ?assertMatch(
        {error, #{kind := wamp}},
        bondy_connect_client:register(Holder, Uri, Second, #{})
    ),
    {HolderRegs, _} = declared(Holder),
    ?assertEqual(
        [ok_handler()], [H || {U, H, _} <- HolderRegs, U =:= Uri]
    ),
    ok = bondy_connect_client:disconnect(Conn),
    ok = bondy_connect_client:disconnect(Holder).

-doc """
A REGISTER or SUBSCRIBE the transport refuses was never sent, so the router
holds nothing for it, and the caller gets no id to undo it with. It must
therefore leave no declaration behind: a declaration is what a reconnect
replays. The case uses a URI larger than a raw socket frame (2^24 bytes),
which the transport refuses as `message_too_large`. White-box: the
connection's registry is read with `sys:get_state/1`, as no public function
exposes it.
""".
a_refused_registration_or_subscription_is_not_declared(_) ->
    Conn = connect(#{reconnect => #{enabled => false}}),
    Uri = <<
        "com.example.resilience.refused_declaration.",
        (binary:copy(~"x", 1 bsl 24))/binary
    >>,
    ?assertMatch(
        {error, #{kind := client, reason := {message_too_large, _, _}}},
        bondy_connect_client:register(Conn, Uri, ok_handler(), #{})
    ),
    ?assertMatch(
        {error, #{kind := client, reason := {message_too_large, _, _}}},
        bondy_connect_client:subscribe(Conn, Uri, fun(_, _, _) -> ok end, #{})
    ),
    {Regs, Subs} = declared(Conn),
    ?assertEqual(
        {[], []},
        {
            [U || {U, _, _} <- Regs, U =:= Uri],
            [U || {U, _, _} <- Subs, U =:= Uri]
        }
    ),
    ok = bondy_connect_client:disconnect(Conn).

-doc """
WAMP URIs "MUST be Unicode strings" (WAMP §2.1.1), so a `register/*` or
`subscribe/*` whose URI is not valid UTF-8 raises `{invalid_uri, Uri}` in the
caller, as any invalid URI does, and nothing reaches the connection.
""".
a_uri_that_is_not_utf8_raises_in_the_caller(_) ->
    Conn = connect(#{}),
    Pid = conn_pid(Conn),
    Uri = <<"com.example.resilience.non_utf8.", 255>>,
    ?assertError(
        {invalid_uri, Uri},
        bondy_connect_client:register(Conn, Uri, ok_handler(), #{})
    ),
    ?assertError(
        {invalid_uri, Uri},
        bondy_connect_client:subscribe(Conn, Uri, fun(_, _, _) -> ok end, #{})
    ),
    ?assertEqual(Pid, conn_pid(Conn)),
    ?assert(is_process_alive(Pid)),
    ok = bondy_connect_client:disconnect(Conn).

-doc """
`call_async/5` promises that the terminal delivery is
`{error, bondy_connect_client:call_error()}`, a `kind`-tagged map, so a CALL
refused before it is sent must be delivered tagged like any other client error.
""".
a_refused_async_call_is_delivered_as_a_call_error(_) ->
    Conn = connect(#{reconnect => #{enabled => false}}),
    {ok, Token} = bondy_connect_client:call_async(
        Conn, ~"com.example.resilience.any", [self()]
    ),
    ?assertEqual(?REFUSED(json), next_reply(Token)),
    ok = bondy_connect_client:disconnect(Conn).

%% =============================================================================
%% HELPERS
%% =============================================================================

%% @private A mock raw-socket server for two sessions in turn. On each it reports
%% the request id of the first frame the client sends, then closes the socket;
%% before reading on the second it reports `welcomed`.
start_request_id_server(Parent) ->
    {ok, LSock} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {reuseaddr, true},
        {packet, 0}
    ]),
    {ok, Port} = inet:port(LSock),
    Server = spawn(fun() ->
        receive
            go -> request_id_accept(LSock, Parent, first)
        end
    end),
    ok = gen_tcp:controlling_process(LSock, Server),
    Server ! go,
    Port.

request_id_accept(LSock, Parent, Session) ->
    {ok, Sock} = gen_tcp:accept(LSock, 10000),
    ok = serve_welcome(Sock),
    Session =:= second andalso (Parent ! {request_id_server, welcomed}),
    {ok, <<_:8, Len:24>> = Header} = gen_tcp:recv(Sock, 4, 10000),
    {ok, Payload} = gen_tcp:recv(Sock, Len, 5000),
    Codec = bondy_connect_codec:new(json, 1048576, 1048576),
    {ok, [#publish{request_id = Id}], _} = bondy_connect_codec:decode(
        <<Header/binary, Payload/binary>>, Codec
    ),
    Parent ! {request_id_server, {request_id, Id}},
    ok = gen_tcp:close(Sock),
    case Session of
        first -> request_id_accept(LSock, Parent, second);
        second -> gen_tcp:close(LSock)
    end.

next_server_report() ->
    receive
        {request_id_server, Report} -> Report
    after 10000 -> ct:fail(no_server_report)
    end.

%% @private
%% Runs `Check` on a connection using serializer `S` while a call is in
%% flight on it. `Check` makes a request and asserts how it was refused; this
%% then checks the refusal touched that request alone: the connection keeps
%% its pid and the call in flight completes.
refused_alone(S, Check) ->
    %% Unique, so a failed run's callee cannot hold the next run's procedure.
    N = integer_to_binary(erlang:unique_integer([positive])),
    Proc = <<"com.example.resilience.slow.", N/binary>>,
    Callee = connect(#{}),
    {ok, _} = bondy_connect_client:register(Callee, Proc, fun(_, _, _) ->
        timer:sleep(500),
        {ok, #{args => [~"done"]}}
    end),
    Conn = connect(#{serializers => [S], reconnect => #{enabled => false}}),
    Pid = conn_pid(Conn),
    Ref = erlang:monitor(process, Pid),
    {ok, Token} = bondy_connect_client:call_async(Conn, Proc, []),
    _ = Check(Conn, Proc),
    InFlight =
        receive
            {bondy_connect_client, Token, Reply} -> Reply
        after 5000 -> no_reply
        end,
    ?assertMatch({S, {ok, #{args := [~"done"]}}}, {S, InFlight}),
    receive
        {'DOWN', Ref, process, Pid, Reason} ->
            ct:fail({S, connection_down, Reason})
    after 0 ->
        ok
    end,
    ok = bondy_connect_client:disconnect(Conn),
    ok = bondy_connect_client:disconnect(Callee).

%% @private
%% The connection's declared registrations and subscriptions.
declared(Conn) ->
    {_State, Data} = sys:get_state(conn_pid(Conn)),
    [Registry] = [
        E
     || E <- tuple_to_list(Data),
        is_tuple(E),
        tuple_size(E) > 0,
        element(1, E) =:= registry
    ],
    {
        bondy_connect_registry:declared_registrations(Registry),
        bondy_connect_registry:declared_subscriptions(Registry)
    }.

%% @private Start a `register` and a `subscribe` of `Uri` from their own
%% processes, and return once the connection has sent both.
in_flight_declarations(Conn, Uri) ->
    Test = self(),
    Callers = [
        spawn_link(fun() ->
            Test ! {caller_result, self(), {Op, Fun(Conn, Uri)}}
        end)
     || {Op, Fun} <- [
            {register, fun(C, U) ->
                bondy_connect_client:register(C, U, ok_handler(), #{})
            end},
            {subscribe, fun(C, U) ->
                bondy_connect_client:subscribe(
                    C, U, fun(_, _, _) -> ok end, #{}
                )
            end}
        ]
    ],
    ok = wait_until(
        fun() ->
            lists:all(
                fun(P) -> process_info(P, status) =:= {status, waiting} end,
                Callers
            )
        end,
        100,
        10
    ),
    %% A system message is handled after the calls already queued before it.
    _ = sys:get_state(conn_pid(Conn)),
    Callers.

%% @private
caller_result(Caller) ->
    receive
        {caller_result, Caller, Result} -> Result
    after 20000 -> ct:fail({no_result, Caller})
    end.

%% @private
next_reply(Token) ->
    receive
        {bondy_connect_client, Token, Reply} -> Reply
    after 5000 ->
        ct:fail(no_reply)
    end.

%% @private
drain(Input, Acc) ->
    case Input() of
        {more, _, _} -> drain(Input, Acc);
        {last, _, _} -> Acc
    end.

%% @private
ok_handler() ->
    fun(Args, _, _) -> {ok, #{args => Args}} end.

echo_handler() ->
    fun(Args, _, _) -> {ok, #{args => Args}} end.

%% @private Establish a connection (with extra config merged in).
connect(Extra) ->
    Base = #{
        transport => tcp,
        endpoint => {?HOST, ?PORT},
        realm => ?REALM,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [json]
    },
    {ok, Conn} = bondy_connect_client:connect(maps:merge(Base, Extra)),
    Conn.

%% @private Establish a connection and return its *server-side* ranch handler pid
%% (identified as the new TCP connection that appears during connect).
connect_and_server(Extra) ->
    Before = bondy_listener_manager:connections(wamp_tcp),
    Conn = connect(Extra),
    Server = new_server_conn(Before, 100),
    {Conn, Server}.

%% @private
new_server_conn(_Before, 0) ->
    error(no_new_server_conn);
new_server_conn(Before, N) ->
    case bondy_listener_manager:connections(wamp_tcp) -- Before of
        [Pid | _] ->
            Pid;
        [] ->
            timer:sleep(50),
            new_server_conn(Before, N - 1)
    end.

%% @private Start a mock raw-socket WAMP server that completes the handshake +
%% an anonymous WELCOME (so a connecting client reaches `established`) but then
%% stays SILENT on pings — it never sends a pong. Accepts reconnects forever.
%% Returns an opaque handle for `silent_server_port/1` and `stop_silent_server/1`.
start_silent_server() ->
    {ok, LSock} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {reuseaddr, true},
        {packet, 0}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() ->
        receive
            go -> silent_accept_loop(LSock)
        end
    end),
    ok = gen_tcp:controlling_process(LSock, Acceptor),
    Acceptor ! go,
    {silent_server, Port, Acceptor}.

%% @private
silent_server_port({silent_server, Port, _Acceptor}) ->
    Port.

%% @private
stop_silent_server({silent_server, _Port, Acceptor}) ->
    %% The acceptor owns the listen socket, so killing it closes the socket; the
    %% per-connection handlers exit on their own when the client closes.
    _ = exit(Acceptor, kill),
    ok.

%% @private Accept reconnects until the listen socket is closed; serve each on
%% its own process.
silent_accept_loop(LSock) ->
    case gen_tcp:accept(LSock, 1000) of
        {ok, Sock} ->
            Handler = spawn(fun() ->
                receive
                    go -> serve_silent(Sock)
                end
            end),
            ok = gen_tcp:controlling_process(Sock, Handler),
            Handler ! go,
            silent_accept_loop(LSock);
        {error, timeout} ->
            silent_accept_loop(LSock);
        {error, _Closed} ->
            ok
    end.

%% @private Complete the raw handshake + an anonymous WELCOME, then read-and-
%% discard all inbound frames (pings included) until the client closes the
%% socket — deliberately never sending a pong.
serve_silent(Sock) ->
    ok = serve_welcome(Sock),
    %% Stay silent: drain & drop everything (incl. pings) until the client gives
    %% up and closes the socket.
    silent_drain(Sock).

%% @private Drive a connecting client to `established`: echo the 4-octet raw
%% handshake (the non-zero serializer nibble reads as success), read-and-discard
%% the HELLO frame, then send an anonymous WELCOME. Shared by the silent and the
%% drop mock servers.
serve_welcome(Sock) ->
    {ok, <<16#7F, _:8, 0:16>> = Req} = gen_tcp:recv(Sock, 4, 5000),
    ok = gen_tcp:send(Sock, Req),
    {ok, <<_:8, Len:24>>} = gen_tcp:recv(Sock, 4, 5000),
    {ok, _Hello} = gen_tcp:recv(Sock, Len, 5000),
    Welcome = bondy_wamp_message:welcome(erlang:unique_integer([positive]), #{
        realm => ?REALM,
        roles => #{dealer => #{}, broker => #{}},
        authid => <<"anonymous">>,
        authrole => <<"anonymous">>,
        authmethod => <<"anonymous">>
    }),
    Codec = bondy_connect_codec:new(json, 1048576, 1048576),
    {ok, Frame} = bondy_connect_codec:encode(Welcome, Codec),
    ok = gen_tcp:send(Sock, Frame),
    ok.

%% @private
silent_drain(Sock) ->
    case gen_tcp:recv(Sock, 0, infinity) of
        {ok, _Data} -> silent_drain(Sock);
        {error, _} -> ok
    end.

%% @private Start a mock raw-socket WAMP server for one session that the test
%% scripts: after the handshake and an anonymous WELCOME it forwards each WAMP
%% message the client sends to the starting process (`scripted_next/2`) and
%% sends the client what it is told to (`scripted_send/2`). The codec is JSON.
start_scripted_server() ->
    {ok, LSock} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {reuseaddr, true},
        {packet, 0}
    ]),
    {ok, Port} = inet:port(LSock),
    Test = self(),
    Pid = spawn(fun() ->
        receive
            go -> ok
        end,
        {ok, Sock} = gen_tcp:accept(LSock, 10000),
        ok = serve_welcome(Sock),
        ok = inet:setopts(Sock, [{active, true}]),
        scripted_loop(
            Sock, Test, bondy_connect_codec:new(json, 1048576, 1048576)
        )
    end),
    ok = gen_tcp:controlling_process(LSock, Pid),
    Pid ! go,
    {scripted_server, Port, Pid}.

%% @private
scripted_server_port({scripted_server, Port, _Pid}) ->
    Port.

%% @private
stop_scripted_server({scripted_server, _Port, Pid}) ->
    _ = exit(Pid, kill),
    ok.

%% @private Send `Msg` to the client.
scripted_send({scripted_server, _Port, Pid}, Msg) ->
    Pid ! {scripted_send, Msg},
    ok.

%% @private The next WAMP message the client sent, or `none` after `Timeout`.
scripted_next({scripted_server, _Port, Pid}, Timeout) ->
    receive
        {scripted_server, Pid, Msg} -> Msg
    after Timeout -> none
    end.

%% @private
scripted_loop(Sock, Test, Codec) ->
    receive
        {tcp, Sock, Data} ->
            {ok, Items, Codec1} = bondy_connect_codec:decode(Data, Codec),
            _ = [Test ! {scripted_server, self(), Item} || Item <- Items],
            scripted_loop(Sock, Test, Codec1);
        {scripted_send, Msg} ->
            {ok, Frame} = bondy_connect_codec:encode(Msg, Codec),
            ok = gen_tcp:send(Sock, Frame),
            scripted_loop(Sock, Test, Codec);
        {tcp_closed, Sock} ->
            ok
    end.

%% @private Start a mock raw-socket WAMP server that establishes *one* session
%% (handshake + WELCOME), then — on `drop_server_drop/1` — closes both the live
%% socket and the listen socket, so the client reconnects into a refused port.
%% Returns an opaque handle for `drop_server_port/1`, `drop_server_drop/1` and
%% `stop_drop_server/1`.
start_drop_server() ->
    {ok, LSock} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {reuseaddr, true},
        {packet, 0}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() ->
        receive
            go -> drop_accept(LSock)
        end
    end),
    ok = gen_tcp:controlling_process(LSock, Acceptor),
    Acceptor ! go,
    {drop_server, Port, Acceptor}.

%% @private
drop_server_port({drop_server, Port, _Acceptor}) ->
    Port.

%% @private Tell the server to vanish: drop the live socket and stop listening.
drop_server_drop({drop_server, _Port, Acceptor}) ->
    Acceptor ! drop,
    ok.

%% @private
stop_drop_server({drop_server, _Port, Acceptor}) ->
    _ = exit(Acceptor, kill),
    ok.

%% @private Accept exactly one connection, establish it, then wait for the
%% `drop' cue (or a generous timeout) before closing both sockets.
drop_accept(LSock) ->
    {ok, Sock} = gen_tcp:accept(LSock, 5000),
    ok = serve_welcome(Sock),
    receive
        drop -> ok
    after 10000 -> ok
    end,
    _ = gen_tcp:close(Sock),
    _ = gen_tcp:close(LSock),
    ok.

%% @private A mock raw-socket server whose first connection establishes a
%% session and is dropped on `drop_server_drop/1`; every later connection is
%% closed after the client's HELLO, before WELCOME. Each accept is reported to
%% `Parent` as `flap_dial`.
start_flap_server(Parent) ->
    {ok, LSock} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {reuseaddr, true},
        {packet, 0}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() ->
        receive
            go -> flap_first(LSock, Parent)
        end
    end),
    ok = gen_tcp:controlling_process(LSock, Acceptor),
    Acceptor ! go,
    {drop_server, Port, Acceptor}.

%% @private
flap_first(LSock, Parent) ->
    {ok, Sock} = gen_tcp:accept(LSock, 5000),
    Parent ! flap_dial,
    ok = serve_welcome(Sock),
    receive
        drop -> ok
    after 10000 -> ok
    end,
    _ = gen_tcp:close(Sock),
    flap_rest(LSock, Parent).

%% @private
flap_rest(LSock, Parent) ->
    case gen_tcp:accept(LSock, 15000) of
        {ok, Sock} ->
            Parent ! flap_dial,
            _ = drop_after_hello(Sock),
            _ = gen_tcp:close(Sock),
            flap_rest(LSock, Parent);
        {error, _} ->
            ok
    end.

%% @private Complete the raw handshake and read the HELLO, then return so the
%% caller closes the socket before any WELCOME.
drop_after_hello(Sock) ->
    {ok, <<16#7F, _:8, 0:16>> = Req} = gen_tcp:recv(Sock, 4, 5000),
    ok = gen_tcp:send(Sock, Req),
    {ok, <<_:8, Len:24>>} = gen_tcp:recv(Sock, 4, 5000),
    {ok, _Hello} = gen_tcp:recv(Sock, Len, 5000),
    ok.

%% @private A mock raw-socket server that establishes one session and, on
%% `drop_server_drop/1`, sends GOODBYE `wamp.close.system_shutdown` on it,
%% reporting `{goodbye_sent, Ms}` to `Parent`, then reports the next accept as
%% `{redialed, Ms}` (monotonic milliseconds).
start_goodbye_server(Parent) ->
    {ok, LSock} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {reuseaddr, true},
        {packet, 0}
    ]),
    {ok, Port} = inet:port(LSock),
    Acceptor = spawn(fun() ->
        receive
            go -> goodbye_accept(LSock, Parent)
        end
    end),
    ok = gen_tcp:controlling_process(LSock, Acceptor),
    Acceptor ! go,
    {drop_server, Port, Acceptor}.

%% @private
goodbye_accept(LSock, Parent) ->
    {ok, Sock} = gen_tcp:accept(LSock, 5000),
    ok = serve_welcome(Sock),
    receive
        drop -> ok
    end,
    Goodbye = bondy_wamp_message:goodbye(#{}, ?WAMP_SYSTEM_SHUTDOWN),
    Codec = bondy_connect_codec:new(json, 1048576, 1048576),
    {ok, Frame} = bondy_connect_codec:encode(Goodbye, Codec),
    ok = gen_tcp:send(Sock, Frame),
    Parent ! {goodbye_sent, erlang:monotonic_time(millisecond)},
    {ok, Sock2} = gen_tcp:accept(LSock, 10000),
    Parent ! {redialed, erlang:monotonic_time(millisecond)},
    _ = gen_tcp:close(Sock),
    _ = gen_tcp:close(Sock2),
    ok.

%% @private Accepts reported so far by the flap server.
flap_dials() ->
    flap_dials(0).

flap_dials(N) ->
    receive
        flap_dial -> flap_dials(N + 1)
    after 0 -> N
    end.

%% @private The TCP socket port owned by a connection process (`undefined` if
%% there is not exactly one — e.g. mid-reconnect between close and re-connect).
%% Lets a test inject a synthetic `{tcp, Port, _}` and observe the post-reconnect
%% socket swap without depending on the connection's private record layout.
socket_port(Conn) ->
    Pid = conn_pid(Conn),
    Ports = [
        P
     || P <- erlang:ports(),
        erlang:port_info(P, connected) =:= {connected, Pid},
        erlang:port_info(P, name) =:= {name, "tcp_inet"}
    ],
    case Ports of
        [P] -> P;
        _ -> undefined
    end.

%% @private The underlying connection process pid behind an opaque conn() handle.
%% White-box tests need the raw pid to inject socket messages / probe liveness.
conn_pid({bondy_connect_client, Pid}) when is_pid(Pid) -> Pid;
conn_pid(Pid) when is_pid(Pid) -> Pid.

%% @private Poll `Fun` until it returns `true` (or fail after Tries x SleepMs).
wait_until(_Fun, 0, _Sleep) ->
    ct:fail(condition_not_met);
wait_until(Fun, Tries, Sleep) ->
    case Fun() of
        true ->
            ok;
        _ ->
            timer:sleep(Sleep),
            wait_until(Fun, Tries - 1, Sleep)
    end.

%% @private
add_anon_realm(RealmUri) ->
    Cfg = #{
        uri => RealmUri,
        authmethods => [?WAMP_ANON_AUTH],
        security_enabled => true,
        grants => [
            #{
                permissions => [
                    <<"wamp.register">>,
                    <<"wamp.unregister">>,
                    <<"wamp.call">>,
                    <<"wamp.subscribe">>,
                    <<"wamp.publish">>
                ],
                uri => <<"">>,
                match => <<"prefix">>,
                roles => [<<"anonymous">>]
            }
        ],
        sources => [
            #{
                usernames => [<<"anonymous">>],
                authmethod => ?WAMP_ANON_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    },
    _ = bondy_realm:create(Cfg),
    ok.
