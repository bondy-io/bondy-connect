%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_protocol).
-moduledoc """
Implements the WAMP protocol state machine shared by the WAMP transports
(WebSocket, raw socket, HTTP SSE and long-poll). It handles subprotocol
negotiation, the HELLO/CHALLENGE/AUTHENTICATE/WELCOME handshake and
authentication, and the encoding, decoding and routing of inbound and
outbound WAMP messages.
""".
-behaviour(bondy_sensitive).
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy.hrl").
-include("bondy_uris.hrl").
-include("bondy_security.hrl").

-define(SHUTDOWN_TIMEOUT, 5000).
%% How long a connection may go without a session when its listener sets no
%% `auth_timeout`, in milliseconds.
-define(AUTH_TIMEOUT, 30000).
-define(IS_TRANSPORT(X),
    (X =:= ws orelse X =:= raw orelse X =:= http_sse orelse X =:= http_longpoll)
).

-record(wamp_state, {
    subprotocol :: subprotocol() | undefined,
    authmethod :: any(),
    auth_claims :: map() | undefined,
    auth_context :: map() | undefined,
    auth_timestamp :: integer() | undefined,
    state_name :: state_name(),
    context :: bondy_context:t() | undefined,
    %% The session's message limiter (`bondy_rate_limit:new_session_limiter/1`),
    %% set when the session is established.
    msg_limiter :: bondy_rate_limit:session_limiter() | undefined,
    %% The listener this connection arrived on (the ranch/cowboy ref),
    %% handed in through the init opts by the connection handlers — the
    %% listener-scope dimension of the rate-limit chain, and the listener
    %% whose `auth_fence` setting applies (`bondy_auth:security_fence/2`).
    %% `undefined` when the caller of `init/3` names none.
    listener :: atom() | undefined,
    %% The largest encoded message the peer accepts, in octets: the LENGTH a
    %% RawSocket client announces in its handshake. `infinity` for carriers
    %% where the peer announces no limit (WebSocket, HTTP).
    max_message_size = infinity :: pos_integer() | infinity,
    %% Calls and invocations this session ended because a chunk of a stream
    %% exceeded `max_message_size': a progressive RESULT to the caller, or an
    %% INVOCATION to the callee. Any later message of that stream is dropped.
    %% They are kept for the session: the dealer looks a call up before it
    %% sends, so a chunk can arrive at any time after the call ended, and no
    %% message marks the last one. Call and invocation ids are separate
    %% number spaces, hence the tag.
    abandoned = #{} :: #{{call | invocation, id()} => true},
    %% The Erlang monotonic time, in milliseconds, by which the connection
    %% must have a session: `init/3' sets it from the listener's
    %% `auth_timeout', or takes it from its options (`auth_deadline/1'). `start_auth_timer/1' arms `auth_tref' for it, and the
    %% WELCOME cancels it.
    auth_deadline = infinity :: integer() | infinity,
    auth_tref :: reference() | undefined
}).

-type state() :: #wamp_state{} | undefined.
-type state_name() ::
    closed
    | establishing
    | challenging
    | failed
    | established
    | shutting_down.
-doc """
A WAMP message and nothing else. Ping, pong and transport errors are handled by
the connection handler before this layer sees them, so no
`{raw, ping | pong | _}` arm belongs here.
""".
-type raw_wamp_message() :: bondy_wamp_message:t().

-export_type([frame_type/0]).
-export_type([encoding/0]).
-export_type([subprotocol/0]).
-export_type([state/0]).

%% BONDY_SENSITIVE CALLBACKS
-export([format_status/1]).

-ifdef(TEST).
%% Exported for regression testing of the generic pre-auth ABORT.
-export([abort_message/1]).
-endif.

%% API
-export([init/3]).
-export([peer/1]).
-export([agent/1]).
-export([session_id/1]).
-export([realm_uri/1]).
-export([ref/1]).
-export([context/1]).
-export([handle_inbound/2]).
-export([handle_outbound/2]).
-export([set_auth_claims/2]).
-export([auth_deadline/1]).
-export([auth_timer/1]).
-export([start_auth_timer/1]).
-export([handle_auth_timeout/2]).
-export([terminate/1]).
-export([validate_subprotocol/1]).
-export([update_process_metadata/1]).

%% =============================================================================
%% BONDY_SENSITIVE CALLBACKS
%% =============================================================================

-spec format_status(State :: state()) -> state().

format_status(#wamp_state{} = State) ->
    NewAuthCtxt = bondy_sensitive:format_status(
        bondy_auth, State#wamp_state.auth_context
    ),
    NewCtxt = bondy_sensitive:format_status(
        bondy_context, State#wamp_state.context
    ),
    State#wamp_state{
        auth_context = NewAuthCtxt,
        context = NewCtxt
    }.

%% =============================================================================
%% API
%% =============================================================================

-spec init(binary() | subprotocol(), bondy_session:peer(), map()) ->
    {ok, state()} | {error, any(), state()}.

init(Term, Peer, Opts) ->
    case validate_subprotocol(Term) of
        {ok, Sub} ->
            do_init(Sub, Peer, Opts);
        {error, Reason} ->
            {error, Reason, undefined}
    end.

-spec peer(state()) -> {inet:ip_address(), inet:port_number()}.

peer(#wamp_state{context = Ctxt}) ->
    bondy_context:peer(Ctxt).

-spec agent(state()) -> id().

agent(#wamp_state{context = Ctxt}) ->
    bondy_context:agent(Ctxt).

-spec realm_uri(state()) -> id().

realm_uri(#wamp_state{context = Ctxt}) ->
    bondy_context:realm_uri(Ctxt).

-spec session_id(state()) -> id().

session_id(#wamp_state{context = Ctxt}) ->
    bondy_context:session_id(Ctxt).

-spec ref(state()) -> bondy_ref:t().

ref(#wamp_state{context = Ctxt}) ->
    bondy_context:ref(Ctxt).

-spec context(state()) -> bondy_context:t().

context(#wamp_state{context = Ctxt}) ->
    Ctxt.

-doc """
Sets the auth ticket (e.g. from a `bondy_ticket` cookie) in the protocol
state. Used by HTTP transport sessions to inject the ticket before WAMP
HELLO processing.
""".
-spec set_auth_claims(map() | undefined, state()) -> state().

set_auth_claims(Claims, #wamp_state{} = St) ->
    St#wamp_state{auth_claims = Claims}.

-doc """
The Erlang monotonic time, in milliseconds, by which a connection that starts
now on `Listener` must have a session, from the listener's `auth_timeout`.
`init/3` uses it unless its options carry `auth_deadline`: the RawSocket handler
reads it once the socket is ready (after the TLS handshake and the PROXY header,
which have their own limits) and before the RawSocket handshake.
""".
-spec auth_deadline(Listener :: atom()) -> integer() | infinity.

auth_deadline(Listener) when is_atom(Listener) ->
    %% A listener the manager does not hold (one a test started on its own)
    %% and a connection that names none get the default.
    Timeout =
        case bondy_listener_manager:listener(Listener) of
            {ok, #{auth_timeout := T}} -> T;
            {ok, #{}} -> ?AUTH_TIMEOUT;
            {error, not_found} -> ?AUTH_TIMEOUT
        end,
    case Timeout of
        infinity -> infinity;
        Ms when is_integer(Ms) -> erlang:monotonic_time(millisecond) + Ms
    end.

-doc """
A timer that sends the calling process `{timeout, Ref, auth_timeout}` at
`Deadline`, or `undefined` for no deadline.
""".
-spec auth_timer(integer() | infinity) -> reference() | undefined.

auth_timer(infinity) ->
    undefined;
auth_timer(Deadline) when is_integer(Deadline) ->
    erlang:start_timer(Deadline, self(), auth_timeout, [{abs, true}]).

-doc """
Arms the timer for the deadline `init/3` set. The calling process receives
`{timeout, Ref, auth_timeout}` when the deadline passes, and hands `Ref` to
`handle_auth_timeout/2`. Call it from the process that runs the connection:
the WebSocket handler runs `init/3` in another process.
""".
-spec start_auth_timer(state()) -> state().

start_auth_timer(#wamp_state{auth_deadline = Deadline} = St) ->
    St#wamp_state{auth_tref = auth_timer(Deadline)}.

-doc """
Handles the timer `start_auth_timer/1` armed. While the connection has no
session the result is the ABORT `wamp.error.timeout` to send before the
connection closes. A timer the WELCOME cancelled can still have delivered its
message; that `Ref` is not the current one and the result is `{noreply, _}`
(`bondy_wamp_auth_timeout_SUITE`).
""".
-spec handle_auth_timeout(reference(), state()) ->
    {noreply, state()} | {stop, Reason :: any(), [iodata()], state()}.

handle_auth_timeout(Ref, #wamp_state{auth_tref = Ref} = St) when
    is_reference(Ref)
->
    ?LOG_INFO(#{
        description => "Closing a connection that has no session",
        reason => auth_timeout,
        state_name => St#wamp_state.state_name
    }),
    stop(auth_timeout, St#wamp_state{auth_tref = undefined});
handle_auth_timeout(Ref, #wamp_state{} = St) when is_reference(Ref) ->
    {noreply, St}.

-spec terminate(state()) -> ok.

terminate(#wamp_state{context = undefined}) ->
    ok;
terminate(#wamp_state{} = State) ->
    Ctxt = State#wamp_state.context,

    case bondy_context:has_session(Ctxt) of
        true ->
            Session = bondy_context:session(Ctxt),
            %% We just cleanup without specifying reason to avoid sending a
            %% GOODBYE message as it should have already been sent.
            bondy_session_manager:close(Session);
        false ->
            ok
    end,

    bondy_context:close(Ctxt);
terminate(_) ->
    ok.

-spec validate_subprotocol(binary() | subprotocol()) ->
    {ok, subprotocol()} | {error, invalid_subprotocol}.

validate_subprotocol(T) when is_binary(T) ->
    validate_subprotocol(subprotocol(T));
validate_subprotocol({ws, text, json} = S) ->
    {ok, S};
validate_subprotocol({raw, binary, json} = S) ->
    {ok, S};
validate_subprotocol({raw, binary, erl} = S) ->
    {ok, S};
validate_subprotocol({http_sse, text, json} = S) ->
    {ok, S};
validate_subprotocol({http_longpoll, text, json} = S) ->
    {ok, S};
validate_subprotocol({T, binary, cbor} = S) when ?IS_TRANSPORT(T) ->
    {ok, S};
validate_subprotocol({T, binary, msgpack} = S) when ?IS_TRANSPORT(T) ->
    {ok, S};
%% NOTE: bert / bert_batched are intentionally NOT accepted — bert:decode/1 uses
%% binary_to_term/1 without [safe] (pre-auth atom-table exhaustion DoS). See
%% bondy_wamp_subprotocol:from_binary/1.
validate_subprotocol({error, _} = Error) ->
    Error;
validate_subprotocol(_) ->
    {error, invalid_subprotocol}.

-doc """
Handles wamp frames, decoding 1 or more messages, routing them and replying
when required.
""".
-spec handle_inbound(binary(), state()) ->
    {noreply, state()}
    | {reply, [iodata()], state()}
    | {stop, state()}
    | {stop, [iodata()], state()}
    | {stop, Reason :: any(), [iodata()], state()}.

handle_inbound(Data, St) ->
    try bondy_wamp_encoding:decode(St#wamp_state.subprotocol, Data) of
        {[], <<>>} ->
            {noreply, St};
        {[M | _] = Messages, <<>>} ->
            %% At the moment messages contain only one message as we do not yet
            %% support batched encoding. Notifying here (single site, with the
            %% frame's wire size) covers every inbound message uniformly.
            ok = notify(M, byte_size(Data), St),
            handle_inbound_messages(Messages, St)
    catch
        _:{unsupported_encoding, _} = Reason ->
            stop(Reason, St);
        _:badarg ->
            stop(decoding_error, St);
        _:{invalid_uri, _, #{request_id := undefined}} ->
            %% The message has no request id for an ERROR to answer, so the
            %% invalid URI is a protocol error (WAMP §2.3.3). The ABORT omits
            %% the URI: the session can be unauthenticated.
            stop({protocol_violation, <<"An invalid URI was received.">>}, St);
        _:{invalid_uri, Uri, ReqInfo} ->
            #{request_type := ReqType, request_id := ReqId} = ReqInfo,
            Error = bondy_wamp_message:error(
                ReqType,
                ReqId,
                #{},
                ?WAMP_INVALID_URI,
                [<<"The URI '", Uri/binary, "' is not a valid WAMP URI.">>],
                #{}
            ),
            Bin = bondy_wamp_encoding:encode(Error, encoding(St)),
            %% The request has an id, so it gets an ERROR and the session
            %% goes on. A frame holds one message (batched encoding is not
            %% supported), so no later message is lost here.
            {reply, [Bin], St};
        _:{validation_failed, _, _} = Reason ->
            stop(Reason, St);
        _:{invalid_message, _} = Reason ->
            stop(Reason, St);
        Class:Reason:Stacktrace ->
            %% WE SHOULD NEVER REACH THIS POINT AS THIS WILL STOP THE
            %% CONNECTION.
            ?LOG_ERROR(#{
                description => <<"Error while evaluating inbound data">>,
                class => Class,
                reason => Reason,
                stacktrace => Stacktrace,
                data => Data
            }),
            stop(internal_error, St)
    end.

-spec handle_outbound(bondy_wamp_message:t(), state()) ->
    {ok, state()}
    | {ok, iodata(), state()}
    | {error, any(), state()}
    | {stop, state()}
    | {stop, iodata(), state()}
    | {stop, iodata(), state(), After :: non_neg_integer()}.

handle_outbound(#result{request_id = CallId}, St) when
    is_map_key({call, CallId}, St#wamp_state.abandoned)
->
    {ok, St};
handle_outbound(#error{request_type = ?CALL, request_id = CallId}, St) when
    is_map_key({call, CallId}, St#wamp_state.abandoned)
->
    {ok, St};
handle_outbound(
    #result{request_id = CallId, details = #{progress := true}} = M, St0
) ->
    Ctxt0 = St0#wamp_state.context,
    St1 = update_context(bondy_context:reset(Ctxt0), St0),

    case sendable(M, St1) of
        {ok, Bin, Size} ->
            ok = notify(M, Size, St1),
            {ok, Bin, St1};
        {refused, Reason} ->
            %% The dealer ends the call, so no new chunk is sent, and
            %% `abandoned' drops the ones already on their way. The
            %% caller gets only the chunks before this one, then the ERROR.
            ok = bondy_dealer:abandon_call(CallId, St1#wamp_state.context),
            Error = refusal_error(Reason, ?CALL, CallId),
            ErrorBin = bondy_wamp_encoding:encode(Error, encoding(St1)),
            ok = notify(Error, erlang:iolist_size(ErrorBin), St1),
            St2 = abandon({call, CallId}, St1),
            {ok, ErrorBin, St2}
    end;
handle_outbound(#result{request_id = CallId} = M, St0) ->
    Ctxt0 = St0#wamp_state.context,
    St1 = update_context(bondy_context:reset(Ctxt0), St0),
    encode_call_reply(M, CallId, St1);
handle_outbound(#error{request_type = ?CALL, request_id = CallId} = M, St0) ->
    Ctxt0 = St0#wamp_state.context,
    St1 = update_context(bondy_context:reset(Ctxt0), St0),
    encode_call_reply(M, CallId, St1);
handle_outbound(#event{} = M, St) ->
    case sendable(M, St) of
        {ok, Bin, Size} ->
            ok = notify(M, Size, St),
            {ok, Bin, St};
        {refused, _} ->
            %% The event is dropped for this subscriber only.
            {ok, St}
    end;
handle_outbound(#invocation{request_id = InvocationId}, St) when
    is_map_key({invocation, InvocationId}, St#wamp_state.abandoned)
->
    {ok, St};
handle_outbound(#invocation{request_id = InvocationId} = M, St) ->
    case sendable(M, St) of
        {ok, Bin, Size} ->
            ok = notify(M, Size, St),
            {ok, Bin, St};
        {refused, Reason} ->
            %% The callee never sees this INVOCATION. Its session answers it
            %% with an ERROR, which the dealer returns to the caller the way
            %% it returns any callee ERROR, and drops the later chunks of a
            %% progressive call. A callee that got earlier chunks is still
            %% running the invocation, so it is interrupted; one that got
            %% none ignores the INTERRUPT, as it does any INTERRUPT for an
            %% invocation it has finished.
            Error = refusal_error(Reason, ?INVOCATION, InvocationId),
            {ok, Ctxt} = bondy_router:route(Error, St#wamp_state.context),
            St1 = abandon({invocation, InvocationId}, update_context(Ctxt, St)),
            Roles = bondy_context:roles(Ctxt),

            case
                key_value:get([callee, features, call_canceling], Roles, false)
            of
                true ->
                    Interrupt = bondy_wamp_message:interrupt(
                        InvocationId, #{mode => <<"killnowait">>}
                    ),
                    Bin1 = bondy_wamp_encoding:encode(Interrupt, encoding(St1)),
                    ok = notify(Interrupt, erlang:iolist_size(Bin1), St1),
                    {ok, Bin1, St1};
                false ->
                    {ok, St1}
            end
    end;
handle_outbound(#goodbye{} = M, St0) ->
    %% Bondy is shutting_down this session, we will stop when we
    %% get the client's goodbye response
    Bin = bondy_wamp_encoding:encode(M, encoding(St0)),
    ok = notify(M, erlang:iolist_size(Bin), St0),
    St1 = St0#wamp_state{state_name = shutting_down},
    %% We stop the connection after the timeout.
    %% This is to guarantee the client the chance to reply the
    %% goodbye message.
    {stop, Bin, St1, ?SHUTDOWN_TIMEOUT};
handle_outbound(M, St) ->
    case bondy_wamp_message:is_message(M) of
        true ->
            Bin = bondy_wamp_encoding:encode(M, encoding(St)),
            ok = notify(M, erlang:iolist_size(Bin), St),
            {ok, Bin, St};
        false ->
            %% This SHOULD not happen, we drop the message
            ?LOG_ERROR(#{
                description =>
                    "Invalid WAMP message dropped by protocol handler",
                data => M
            }),
            {ok, St}
    end.

%% =============================================================================
%% PRIVATE: HANDLING INBOUND MESSAGES
%% =============================================================================

-spec handle_inbound_messages([raw_wamp_message()], state()) ->
    {noreply, state()}
    | {reply, [iodata()], state()}
    | {stop, state()}
    | {stop, [iodata()], state()}
    | {stop, Reason :: any(), [iodata()], state()}.

handle_inbound_messages(Messages, St) ->
    try
        handle_inbound_messages(Messages, St, [])
    catch
        throw:Reason ->
            stop(Reason, St)
    end.

%% @private
-doc """
Handles one or more messages, routing them and returning a reply
when required.
""".
-spec handle_inbound_messages(
    [raw_wamp_message()], state(), Acc :: [raw_wamp_message()]
) ->
    {noreply, state()}
    | {stop, state()}
    | {stop, [iodata()], state()}
    | {stop, Reason :: any(), [iodata()], state()}
    | {reply, [iodata()], state()}.

handle_inbound_messages(
    [#abort{} = M | _], #wamp_state{state_name = established} = St0, []
) ->
    ?LOG_INFO(#{
        description => "Client aborted",
        reason => M#abort.reason_uri,
        details => M#abort.details
    }),
    St1 = St0#wamp_state{state_name = closed},

    {stop, St1};
handle_inbound_messages(
    [#goodbye{} | _], #wamp_state{state_name = established} = St0, Acc
) ->
    %% Client initiated goodbye, we ignore any subsequent messages
    %% We reply with all previous messages plus a goodbye and stop
    Reply = bondy_wamp_message:goodbye(
        #{message => <<"Session closed by client.">>},
        ?WAMP_GOODBYE_AND_OUT
    ),
    Bin = bondy_wamp_encoding:encode(Reply, encoding(St0)),
    %% `M#goodbye.reason_uri` is DROPPED: `terminate/1` closes the session
    %% with `undefined`, so `wamp.close.logout` is not honoured and a client
    %% cannot revoke its own ticket by disconnecting.
    St1 = St0#wamp_state{state_name = closed},

    ok = notify(Reply, erlang:iolist_size(Bin), St1),

    {stop, normal, lists:reverse([Bin | Acc]), St1};
handle_inbound_messages(
    [#goodbye{} | _], #wamp_state{state_name = shutting_down} = St0, Acc
) ->
    %% Client is replying to our goodbye, we ignore any subsequent messages
    %% We reply all previous messages and close
    St1 = St0#wamp_state{state_name = closed},

    {stop, shutdown, lists:reverse(Acc), St1};
handle_inbound_messages(
    [#hello{} | _], #wamp_state{context = #{session := _}} = St, Acc
) ->
    %% Client already has a session!
    %% RFC:
    %% It is a protocol error to receive a second "HELLO" message during
    %% the lifetime of the session and the _Peer_ must fail the session if that
    %% happens.
    %% We reply all previous messages plus an abort message and close
    %% state_name might be 'close' already
    Reason = <<
        "Duplicate Session Initialization. "
        "You've attempted to send a HELLO message when you already "
        "have an active session established."
    >>,
    stop({protocol_violation, Reason}, Acc, St);
handle_inbound_messages(
    [#hello{} = M | _],
    #wamp_state{state_name = closed} = St0,
    _
) ->
    %% HELLO: the reply is a WELCOME, a CHALLENGE or an ABORT. Admission gate
    %% first (two atomics reads): with deep run queues an admitted session
    %% spends seconds in scheduling delay and times out on the client after
    %% holding a socket and auth work; near the memory limit every session is
    %% heap the node cannot afford. Refusing HERE costs a parse and an ABORT
    %% whose reason URI (wamp.error.unavailable) is retryable.
    case admit_hello() of
        {refuse, Reason} ->
            ok = bondy_telemetry:wamp_dropped(admission, hello),
            stop(Reason, St0);
        ok ->
            handle_hello(M, St0)
    end;
handle_inbound_messages([#hello{} | _], #wamp_state{} = St, _) ->
    %% Client does not have a session but we already received a HELLO message
    %% once, otherwise we would be in the 'close' state and match the previous
    %% clause
    Reason = <<"You've sent a HELLO message more than once.">>,
    stop({protocol_violation, Reason}, St);
handle_inbound_messages(
    [#authenticate{} | _],
    #wamp_state{state_name = established, context = #{session := _}} = St,
    _
) ->
    %% Client already has a session so is already authenticated.
    Reason = <<"You've sent an AUTHENTICATE message more than once.">>,
    stop({protocol_violation, Reason}, St);
handle_inbound_messages(
    [#authenticate{} = M | _], #wamp_state{state_name = challenging} = St0, _
) ->
    %% Client is responding to a challenge
    %% throttle credential-verification attempts per source IP so a
    %% credential-stuffing / brute-force flood is rate-limited (no-op unless
    %% enabled). Applied before the (expensive) verification.
    case throttle(auth, St0) of
        throttled ->
            stop({rate_limited, auth}, St0);
        ok ->
            AuthMethod = St0#wamp_state.authmethod,
            AuthCtxt0 = St0#wamp_state.auth_context,
            Signature = M#authenticate.signature,
            Extra = M#authenticate.extra,

            case
                bondy_auth:authenticate(AuthMethod, Signature, Extra, AuthCtxt0)
            of
                {ok, WelcomeAuthExtra, AuthCtxt1} ->
                    St1 = St0#wamp_state{auth_context = AuthCtxt1},
                    open_session(WelcomeAuthExtra, St1);
                {error, Reason} ->
                    stop({authentication_failed, Reason}, St0)
            end
    end;
handle_inbound_messages(
    [#authenticate{} | _], #wamp_state{state_name = Name} = St, _
) when
    Name =/= challenging
->
    %% Client has not been sent a challenge
    Reason = <<"You need to establish a session first.">>,
    stop({protocol_violation, Reason}, St);
handle_inbound_messages(
    [M | _],
    #wamp_state{state_name = established, context = #{session := _}} = St,
    _
) when
    is_record(M, welcome);
    is_record(M, challenge);
    is_record(M, published);
    is_record(M, subscribed);
    is_record(M, unsubscribed);
    is_record(M, event);
    is_record(M, result);
    is_record(M, registered);
    is_record(M, unregistered);
    is_record(M, invocation);
    is_record(M, interrupt)
->
    %% WAMP "Protocol Violations": a message that no client role sends.
    Reason = <<"You've sent a message that only a router sends.">>,
    stop({protocol_violation, Reason}, St);
handle_inbound_messages(
    [H | T],
    #wamp_state{state_name = established, context = #{session := _}} = St0,
    Acc
) ->
    %% Opt-in: per-session throttle for flood-prone verbs before routing.
    case msg_throttle(H, St0) of
        {allow, St} ->
            case bondy_router:forward(H, St#wamp_state.context) of
                {ok, Ctxt} ->
                    handle_inbound_messages(T, update_context(Ctxt, St), Acc);
                {reply, M, Ctxt} ->
                    Bin = bondy_wamp_encoding:encode(M, encoding(St)),
                    ok = notify(M, erlang:iolist_size(Bin), St),
                    handle_inbound_messages(
                        T, update_context(Ctxt, St), [Bin | Acc]
                    );
                {stop, #abort{} = M, Ctxt} ->
                    stop(M, Acc, update_context(Ctxt, St))
            end;
        {throttled, ErrorMsg, St} ->
            Bin = bondy_wamp_encoding:encode(ErrorMsg, encoding(St)),
            handle_inbound_messages(T, St, [Bin | Acc]);
        {drop, St} ->
            handle_inbound_messages(T, St, Acc)
    end;
handle_inbound_messages(_, #wamp_state{state_name = shutting_down} = St, _) ->
    %% TODO should we reply with ERROR and keep on waiting for the client
    %% GOODBYE?
    Reason = <<
        "Router is shutting down. "
        "You should have replied with GOODBYE message."
    >>,
    stop({protocol_violation, Reason}, St);
handle_inbound_messages([], St, []) ->
    {noreply, St};
handle_inbound_messages([], St, Acc) ->
    {reply, lists:reverse(Acc), St};
handle_inbound_messages(_, St, _) ->
    %% Client does not have a session and message is not HELLO
    Reason = <<"You need to establish a session first.">>,
    stop({protocol_violation, Reason}, St).

%% =============================================================================
%% PRIVATE: AUTH & SESSION
%% =============================================================================

%% @private
maybe_open_session({send_challenge, AuthMethod, Challenge, St0}) ->
    M = bondy_wamp_message:challenge(AuthMethod, Challenge),
    Bin = bondy_wamp_encoding:encode(M, encoding(St0)),
    ok = notify(M, erlang:iolist_size(Bin), St0),
    St1 = St0#wamp_state{
        state_name = challenging,
        authmethod = AuthMethod
    },
    {reply, [Bin], St1};
maybe_open_session({ok, AuthExtra, St}) ->
    %% No need for a challenge, anonymous|trust or security disabled
    open_session(AuthExtra, St);
maybe_open_session({error, Reason, St}) ->
    stop(Reason, St).

%% @private
%% Replies are ALWAYS proper lists of encoded messages: a bare iodata
%% message would be indistinguishable from a message list downstream.
-spec open_session(map(), state()) ->
    {reply, [iodata()], state()}
    | {stop, iodata(), state()}.

open_session(Extra, St0) when is_map(Extra) ->
    try
        Ctxt0 = St0#wamp_state.context,
        AuthCtxt = St0#wamp_state.auth_context,
        RealmUri = bondy_context:realm_uri(Ctxt0),
        SessionId0 = bondy_context:session_id(Ctxt0),

        ReqDetails = bondy_context:request_details(Ctxt0),
        ReqRoles = maps:get(roles, ReqDetails, undefined),

        Authrealm = bondy_auth:authrealm(AuthCtxt),
        Authid = bondy_auth:user_id(AuthCtxt),
        %% Authrole might be undefined here. This happens when the user sends
        %% 'default' or NULL (althrough WAMP clients should not send NULL).
        Authrole = bondy_auth:role(AuthCtxt),
        Authroles = bondy_auth:roles(AuthCtxt),
        Authprovider = bondy_auth:provider(AuthCtxt),
        AuthmethodDetails = maps:get(authmethod_details, Extra, undefined),
        Authmethod =
            case bondy_auth:method(AuthCtxt) of
                ?WAMP_COOKIE_AUTH = M ->
                    %% Exchange with authmethod from ticket (cookie)
                    maps:get(authmethod, AuthmethodDetails, M);
                M ->
                    %% WAMP-level authmethod
                    M
            end,
        Agent = maps:get(agent, ReqDetails, undefined),
        Peer = bondy_context:peer(Ctxt0),

        Properties = #{
            peer => Peer,
            security_enabled => bondy_realm:is_security_enabled(RealmUri),
            is_anonymous => Authid == anonymous,
            agent => Agent,
            roles => ReqRoles,
            authrealm => Authrealm,
            authid => maybe_gen_authid(Authid),
            authprovider => Authprovider,
            authmethod => Authmethod,
            authmethod_details => AuthmethodDetails,
            authrole => Authrole,
            authroles => Authroles,
            transport_type => maps:get(transport_type, Ctxt0, undefined),
            transport_id => maps:get(transport_id, Ctxt0, undefined),
            encoding => encoding(St0)
        },

        Result = bondy_session_manager:open(SessionId0, RealmUri, Properties),
        Session = resulto:throw_or_unwrap(Result),

        %% This might be different than the SessionId0 in case we found a
        %% collision while storing (almost impossible).
        SessionId = bondy_session:external_id(Session),

        Ctxt1 = bondy_context:set_session(Ctxt0, Session),
        St1 = update_context(Ctxt1, St0),

        SessionInfo = bondy_session:to_external(Session),

        %% `wamp-scram` returns the server signature as `verifier`, which the
        %% client checks to authenticate the router. It is sent in this
        %% WELCOME only and is not kept in the session.
        AuthExtra = maps:merge(
            maps:get(authextra, SessionInfo), maps:with([verifier], Extra)
        ),

        Welcome = bondy_wamp_message:welcome(
            SessionId,
            SessionInfo#{
                authextra => AuthExtra,
                realm => RealmUri,
                agent => bondy_router:agent(),
                roles => bondy_router:roles()
            }
        ),
        Bin = bondy_wamp_encoding:encode(Welcome, encoding(St1)),
        ok = notify(Welcome, erlang:iolist_size(Bin), St1),

        %% We define the process metadata and which keys are exposed as logger
        %% metadata.
        Meta = #{
            agent => bondy_router_utils:maybe_slice(Agent, 0, 64),
            authid => Authid,
            authmethod => Authmethod,
            authrealm => Authrealm,
            protocol_session_id => SessionId,
            realm => RealmUri,
            session_id => SessionId0
        },
        %% Do not expose authid as it might be private info
        LogKeys = [agent, authmethod, protocol_session_id, realm, session_id],

        ok = bondy_router_peer:set_process_metadata(Meta, LogKeys),

        %% The session's message limiter, now that the session is open. It
        %% re-reads its budgets every few seconds (`bondy_rate_limit`).
        {reply, [Bin], St1#wamp_state{
            state_name = established,
            auth_tref = cancel_auth_timer(St1#wamp_state.auth_tref),
            msg_limiter = bondy_rate_limit:new_session_limiter(#{
                listener => St1#wamp_state.listener,
                realm => RealmUri
            })
        }}
    catch
        throw:Reason ->
            stop(Reason, St0);
        error:pool_busy = Reason ->
            stop(Reason, St0);
        error:{invalid_options, missing_client_role} = Reason ->
            stop(Reason, St0)
    end.

%% @private
maybe_gen_authid(anonymous) ->
    bondy_router_utils:uuid();
maybe_gen_authid(UserId) ->
    UserId.

maybe_auth_challenge(Details, Realm, St) ->
    case bondy_realm:allow_connections(Realm) of
        true ->
            Status = bondy_realm:security_status(Realm),
            maybe_auth_challenge(Status, Details, Realm, St);
        false ->
            {error, connections_not_allowed, St}
    end.

%% @private
maybe_auth_challenge(Flag, #{authid := <<"anonymous">>} = Details, Realm, St) ->
    maybe_auth_challenge(Flag, maps:without([authid], Details), Realm, St);
maybe_auth_challenge(
    disabled,
    #{authid := _},
    _,
    St
) ->
    Reason = <<
        "You've provided and authid but the realm's security is disabled"
    >>,
    {error, {authentication_failed, Reason}, St};
maybe_auth_challenge(
    enabled,
    Details,
    Realm,
    #wamp_state{auth_claims = Claims} = St0
) when is_map(Claims) ->
    %% Cookie-based authentication — identity comes from ticket claims
    Ctxt0 = St0#wamp_state.context,
    Ctxt1 = bondy_context:set_request_details(Ctxt0, Details),

    SessionId = bondy_context:session_id(Ctxt1),
    SourceIP = bondy_context:source_ip(Ctxt1),

    Authid = maps:get(authid, Claims),
    Authroles = maps:get(authroles, Claims, []),

    Ctxt = bondy_context:set_authid(Ctxt1, Authid),
    St1 = update_context(Ctxt, St0),

    Opts = #{claims => Claims, listener => St0#wamp_state.listener},

    case
        bondy_auth:init(
            SessionId, Realm, Authid, Authroles, SourceIP, Opts
        )
    of
        {ok, AuthCtxt} ->
            St2 = St1#wamp_state{auth_context = AuthCtxt},

            case bondy_auth:check_credential(cookie, Claims, AuthCtxt) of
                ok ->
                    auth_challenge(?WAMP_COOKIE_AUTH, St2);
                {error, no_authmethod} ->
                    {error, {no_authmethod, [?WAMP_COOKIE_AUTH]}, St2}
            end;
        {error, Reason} ->
            {error, {authentication_failed, Reason}, St1}
    end;
maybe_auth_challenge(enabled, #{authid := UserId} = Details, Realm, St0) ->
    Ctxt0 = St0#wamp_state.context,
    Ctxt1 = bondy_context:set_request_details(Ctxt0, Details),
    Ctxt = bondy_context:set_authid(Ctxt1, UserId),
    St1 = update_context(Ctxt, St0),

    SessionId = bondy_context:session_id(Ctxt),
    Roles = authroles(Details),
    SourceIP = bondy_context:source_ip(Ctxt),

    ReqMethods = maps:get(authmethods, Details, []),

    Opts = #{listener => St1#wamp_state.listener},

    case bondy_auth:init(SessionId, Realm, UserId, Roles, SourceIP, Opts) of
        {ok, AuthCtxt} ->
            St2 = St1#wamp_state{auth_context = AuthCtxt},

            case bondy_auth:available_methods(ReqMethods, AuthCtxt) of
                [] ->
                    refuse_user({no_authmethod, ReqMethods}, Realm, St2);
                [Method | _] ->
                    auth_challenge(Method, St2)
            end;
        {error, {no_such_user, _} = Reason} ->
            refuse_user(Reason, Realm, St1);
        {error, user_disabled = Reason} ->
            refuse_user(Reason, Realm, St1);
        {error, {no_such_groups, _} = Reason} ->
            refuse_user(Reason, Realm, St1);
        {error, Reason} ->
            {error, {authentication_failed, Reason}, St1}
    end;
maybe_auth_challenge(_, Details, Realm, St0) ->
    %% Anonymous: authid missing or matched prev clause with <<"anonymous">>
    Ctxt0 = St0#wamp_state.context,
    Ctxt1 = bondy_context:set_request_details(Ctxt0, Details),
    Ctxt = bondy_context:set_authid(Ctxt1, anonymous),
    St1 = update_context(Ctxt, St0),

    SessionId = bondy_context:session_id(Ctxt),
    Roles = [<<"anonymous">>],
    SourceIP = bondy_context:source_ip(Ctxt),

    Opts = #{listener => St1#wamp_state.listener},

    case bondy_auth:init(SessionId, Realm, anonymous, Roles, SourceIP, Opts) of
        {ok, AuthCtxt} ->
            St = St1#wamp_state{auth_context = AuthCtxt},
            auth_challenge(?WAMP_ANON_AUTH, St);
        {error, Reason} ->
            {error, {authentication_failed, Reason}, St1}
    end.

%% @private
%% A refusal whose reason depends on the user: unknown, disabled, not holding
%% the requested role, or without a source for the requested methods. The
%% reply must be the one an existing user gets, so the reason is only logged.
%% When the client asked for a password method the realm enables, the reply is
%% a decoy challenge (`bondy_auth:decoy/7`); otherwise it is the generic ABORT.
%% A request naming no method the realm enables is refused the same way for
%% every user, so that refusal keeps its specific message.
refuse_user(Reason, Realm, St0) ->
    Ctxt = St0#wamp_state.context,
    Details = bondy_context:request_details(Ctxt),
    ReqMethods = maps:get(authmethods, Details, []),
    RealmMethods = bondy_realm:authmethods(Realm),
    Enabled = [M || M <- ReqMethods, lists:member(M, RealmMethods)],
    Password = [
        M
     || M <- Enabled, M == ?WAMP_SCRAM_AUTH orelse M == ?WAMP_CRA_AUTH
    ],
    ?LOG_INFO(#{
        description =>
            "Authentication refused before the challenge; replying as for an "
            "existing user to avoid user enumeration",
        reason => Reason,
        authid => bondy_context:authid(Ctxt)
    }),
    case {Enabled, Password} of
        {[], []} ->
            {error, {no_authmethod, ReqMethods}, St0};
        {_, [Method | _]} ->
            Decoy = bondy_auth:decoy(
                bondy_context:session_id(Ctxt),
                Realm,
                bondy_context:authid(Ctxt),
                authroles(Details),
                Method,
                bondy_context:source_ip(Ctxt),
                #{listener => St0#wamp_state.listener}
            ),
            auth_challenge(Method, St0#wamp_state{auth_context = Decoy});
        {_, []} ->
            {error, {authentication_failed, refused}, St0}
    end.

%% @private
authroles(Details) ->
    case maps:get('_authroles', Details, undefined) of
        undefined ->
            case maps:get(authrole, Details, undefined) of
                undefined ->
                    %% null
                    undefined;
                <<>> ->
                    %% empty string
                    undefined;
                Role ->
                    Role
            end;
        List when is_list(List) ->
            List;
        _ ->
            Reason =
                <<"The value for '_authroles' is invalid. It should be a list of groupnames.">>,
            throw({protocol_violation, Reason})
    end.

%% @private
-spec auth_challenge(Method :: binary(), State :: state()) ->
    {ok, AuthExtra :: map(), NewState :: state()}
    | {send_challenge, Method :: binary(), ChallengeExtra :: map(),
        NewState :: state()}
    | {error, {authentication_failed, Reason :: any()}, NewState :: state()}.

auth_challenge(Method, St0) ->
    Ctxt = St0#wamp_state.context,
    AuthCtxt0 = St0#wamp_state.auth_context,

    Details = bondy_context:request_details(Ctxt),

    case bondy_auth:challenge(Method, Details, AuthCtxt0) of
        {false, AuthCtxt1} ->
            Ticket = St0#wamp_state.auth_claims,
            Result = bondy_auth:authenticate(
                Method, Ticket, #{}, AuthCtxt1
            ),

            case Result of
                {ok, AuthExtra, AuthCtxt2} ->
                    St1 = St0#wamp_state{
                        auth_context = AuthCtxt2,
                        auth_timestamp = erlang:system_time(millisecond)
                    },
                    {ok, AuthExtra, St1};
                {error, Reason} ->
                    {error, {authentication_failed, Reason}, St0}
            end;
        {true, ChallengeExtra, AuthCtxt1} ->
            St1 = St0#wamp_state{
                auth_context = AuthCtxt1,
                auth_timestamp = erlang:system_time(millisecond)
            },
            {send_challenge, Method, ChallengeExtra, St1};
        {error, Reason} ->
            {error, {authentication_failed, Reason}, St0}
    end.

%% =============================================================================
%% PRIVATE: ADMISSION & RATE LIMITING
%% =============================================================================

%% @private
%% The admission gate for new sessions: refuses when the node is in the
%% busy state (deep run queues — see `bondy_regulator_load`) or the
%% memory-high state (usage near its limit — see `bondy_regulator_memory`)
%% and the gate is enabled (`load_regulation.hello.enabled`, default on).
%% Every read is lock-free; each monitor fails open.
-spec admit_hello() -> ok | {refuse, overload | memory_pressure}.

admit_hello() ->
    case bondy_config:get([load_regulation, hello, enabled], true) of
        true ->
            case bondy_regulator_load:busy() of
                true ->
                    {refuse, overload};
                false ->
                    case bondy_regulator_memory:high() of
                        true -> {refuse, memory_pressure};
                        false -> ok
                    end
            end;
        false ->
            ok
    end.

%% @private
%% The admitted-HELLO path: per-source-IP handshake throttle, then realm
%% lookup and the auth challenge / session open.
handle_hello(#hello{realm_uri = Uri} = M, St0) ->
    %% throttle the pre-auth handshake per source IP (no-op unless
    %% enabled).
    case throttle(handshake, St0) of
        throttled ->
            stop({rate_limited, handshake}, St0);
        ok ->
            T0 = erlang:monotonic_time(microsecond),
            Ctxt0 = St0#wamp_state.context,
            Ctxt1 = bondy_context:set_realm_uri(Ctxt0, Uri),
            St1 = update_context(Ctxt1, St0),
            St = set_next_state(establishing, St1),

            %% Lookup or create realm
            Result =
                case bondy_realm:get(Uri) of
                    {ok, Realm} ->
                        ok = logger:update_process_metadata(#{realm => Uri}),
                        maybe_open_session(
                            maybe_auth_challenge(M#hello.details, Realm, St)
                        );
                    {error, not_found} ->
                        stop({authentication_failed, {no_such_realm, Uri}}, St)
                end,
            DurationUs = erlang:monotonic_time(microsecond) - T0,
            ok = bondy_telemetry:wamp_hello(DurationUs),
            Result
    end.

%% @private
%% Per-source-IP inbound throttle for the handshake / auth classes. Delegates to
%% the shared `bondy_rate_limit` policy (off by default).
%% The realm dimension is the context's realm where one has been named
%% (`auth` fires after HELLO, so it carries one; `handshake` fires
%% before, so it is `undefined` and the realm scope stays out of its
%% chain).
throttle(Class, #wamp_state{} = St) ->
    {IP, _Port} = peer(St),
    bondy_rate_limit:throttle(Class, IP, #{
        listener => St#wamp_state.listener,
        realm => bondy_context:realm_uri(St#wamp_state.context)
    }).

%% @private
%% opt-in per-session throttle for the flood-prone verbs
%% (CALL/PUBLISH/SUBSCRIBE/REGISTER), keyed by session id. Returns
%% `{allow, St}`, `{throttled, ErrorMsg, St}` (a WAMP ERROR to return), or
%% `{drop, St}` (throttled but the verb expects no reply — an unacknowledged
%% PUBLISH), with `St` holding the limiter `bondy_rate_limit:allow_session/1`
%% returned. Other verbs are `{allow, St}` unchanged.
msg_throttle(#call{} = M, St) ->
    do_msg_throttle(M, St, reply);
msg_throttle(#subscribe{} = M, St) ->
    do_msg_throttle(M, St, reply);
msg_throttle(#register{} = M, St) ->
    do_msg_throttle(M, St, reply);
msg_throttle(#publish{options = Opts} = M, St) ->
    Reply =
        case maps:get(acknowledge, Opts, false) of
            true -> reply;
            _ -> noreply
        end,
    do_msg_throttle(M, St, Reply);
msg_throttle(_M, St) ->
    {allow, St}.

%% @private
do_msg_throttle(M, #wamp_state{msg_limiter = Limiter0} = St0, Reply) ->
    {Verdict, Limiter} = bondy_rate_limit:allow_session(Limiter0),
    St = St0#wamp_state{msg_limiter = Limiter},
    case Verdict of
        ok ->
            {allow, St};
        throttled when Reply == reply ->
            Details = #{
                message => <<"Rate limited. Please slow down and retry.">>
            },
            {throttled,
                bondy_wamp_message:error_from(M, Details, ?WAMP_UNAVAILABLE),
                St};
        throttled ->
            {drop, St}
    end.

%% =============================================================================
%% PRIVATE: UTILS
%% =============================================================================

%% @private

stop(Reason, St) ->
    stop(Reason, [], St).

%% @private
stop(#abort{reason_uri = Uri} = M, Acc, St0) ->
    Bin = bondy_wamp_encoding:encode(M, encoding(St0)),
    ok = notify(M, erlang:iolist_size(Bin), St0),

    %% We reply all previous messages plus an abort message and close
    St1 = St0#wamp_state{state_name = closed},
    {stop, Uri, lists:reverse([Bin | Acc]), St1};
stop({authentication_failed, Reason} = Failure, Acc, St) ->
    %% The client gets a generic ABORT, so this line is the only record of
    %% why. `Reason` is logged as is: an auth callback must never put a
    %% credential in it.
    Ctxt = St#wamp_state.context,
    Requested =
        case bondy_context:request_details(Ctxt) of
            #{authmethods := Methods} -> Methods;
            #{} -> [];
            undefined -> []
        end,
    ?LOG_INFO(#{
        description => "WAMP authentication failed",
        reason => Reason,
        authid => bondy_context:authid(Ctxt),
        authmethod => St#wamp_state.authmethod,
        authmethods => Requested
    }),
    stop(abort_message(Failure), Acc, St);
stop(Reason, Acc, St) ->
    stop(abort_message(Reason), Acc, St).

%% @private
%% Each clause picks the error type whose catalogued URI is the one this abort
%% has always used, so the reason URI on the wire is unchanged. Routing through
%% bondy_connect_error is what adds the standard keys - notably `nature', which lets a
%% client tell a retryable refusal (overload, fence) from a permanent one.
abort_message(internal_error) ->
    abort(
        internal_error,
        <<"Internal system error, contact your administrator.">>
    );
abort_message(decoding_error) ->
    abort(
        protocol_violation,
        <<"An error occurred while deserealising a message.">>
    );
abort_message({invalid_message, _M}) ->
    abort(protocol_violation, <<"An invalid message was received.">>);
abort_message({no_authmethod, []}) ->
    abort(
        not_auth_method,
        <<"No authentication method requested. At least one authentication method is required.">>
    );
abort_message({no_authmethod, ReqMethods}) ->
    abort(
        not_auth_method,
        <<"The requested authentication methods are not available for this user on this realm.">>,
        <<"The requested methods are either not enabled for the authenticating user or realm or they are restricted to a specific network address range that doesn't match the client's. Check the realm configuration including the user (its roles) and the assigned sources.">>,
        #{requested_methods => ReqMethods}
    );
abort_message(connections_not_allowed) ->
    abort(
        authentication_failed,
        <<"The Realm does not allow user connections ('allow_connections' setting is off). This might be a temporary measure taken by the administrator or the realm is meant to be used only as a Same Sign-on (SSO) realm.">>
    );
abort_message(overload) ->
    %% The load admission gate refused this session: the node's run
    %% queues are too deep to establish a session within a useful time.
    %% An availability condition, not a client error — the retryable URI
    %% tells clients to back off and try again (possibly reaching
    %% another node through their load balancer).
    abort(
        service_unavailable,
        <<
            "The router is overloaded and cannot accept new sessions "
            "at the moment. Please retry."
        >>
    );
abort_message(memory_pressure) ->
    %% The admission gate refused this session: the node's memory use is
    %% above its high watermark, so the heap a session open allocates is
    %% heap the node cannot afford. The same availability condition as
    %% `overload' from the client's point of view — retryable, and
    %% possibly served by another node through the load balancer.
    abort(
        service_unavailable,
        <<
            "The router is under memory pressure and cannot accept new "
            "sessions at the moment. Please retry."
        >>
    );
abort_message({rate_limited, _Class}) ->
    %% inbound throttle tripped. A pre-auth signal, so the reason is not a
    %% user-enumeration oracle; keep it generic and non-specific about the limit.
    abort(
        service_unavailable,
        <<"Too many requests. Please slow down and retry later.">>
    );
abort_message(auth_timeout) ->
    abort(timeout, <<"The session was not established in time.">>);
abort_message(no_such_realm) ->
    abort(no_such_realm, <<"Realm does not exist.">>);
abort_message({no_such_realm, Realm}) ->
    abort(
        no_such_realm,
        <<"Realm '", Realm/binary, "' does not exist.">>,
        <<>>,
        #{realm_uri => Realm}
    );
abort_message({no_such_groups, Groups}) when is_list(Groups) ->
    Joined = lists:join(<<", ">>, Groups),
    Msg = iolist_to_binary(
        [<<"The following groups do not exist: ">>, Joined]
    ),
    abort(no_such_role, Msg, <<>>, #{groups => Groups});
abort_message({no_such_user, Username}) ->
    ?LOG_INFO(#{
        description =>
            "Authentication failed; returning a generic reason to the client "
            "to avoid user enumeration.",
        reason => no_such_user,
        authid => Username
    }),
    generic_authentication_failed();
abort_message({protocol_violation, Reason}) when is_binary(Reason) ->
    abort(protocol_violation, Reason);
abort_message({authentication_failed, invalid_authmethod}) ->
    abort(authentication_failed, <<"Unsupported authentication method.">>);
abort_message({authentication_failed, temporarily_unavailable}) ->
    %% The AE auth fence refused because this node cannot currently confirm
    %% its security view is fresh. This is an availability condition, not a
    %% credential failure — a retryable URI stops clients (and their humans)
    %% from treating it as a bad password.
    abort(
        service_unavailable,
        <<
            "Authentication is temporarily unavailable on this node. "
            "Please retry."
        >>
    );
abort_message({authentication_failed, {no_such_realm, Realm}}) ->
    abort(
        no_such_realm,
        <<"Realm '", Realm/binary, "' does not exist.">>,
        <<>>,
        #{realm_uri => Realm}
    );
abort_message({authentication_failed, {no_such_groups, Groups}}) when
    is_list(Groups)
->
    Joined = lists:join(<<", ">>, Groups),
    Msg = iolist_to_binary([
        <<"The following groups requested via 'authrole' or '_authroles' ">>,
        <<"do not exist: ">>,
        Joined
    ]),
    abort(no_such_role, Msg, <<>>, #{groups => Groups});
abort_message({authentication_failed, {no_such_user, _}}) ->
    generic_authentication_failed();
abort_message({authentication_failed, user_disabled}) ->
    generic_authentication_failed();
abort_message({authentication_failed, invalid_scheme}) ->
    abort(authentication_failed, <<"Unsupported authentication scheme.">>);
abort_message({authentication_failed, missing_signature}) ->
    generic_authentication_failed();
abort_message({authentication_failed, oauth2_invalid_grant}) ->
    abort(
        authentication_failed,
        <<
            "The access token provided is expired, revoked, malformed,"
            " or invalid either because it does not match the Realm used in the"
            " request, or because it was issued to another peer."
        >>
    );
abort_message({authentication_failed, _}) ->
    %% Wrong password, bad signature, or any other unspecified auth failure.
    %% Kept byte-identical to the unknown/disabled-user responses above so the
    %% client cannot distinguish them (no user-enumeration oracle).
    generic_authentication_failed();
abort_message({unsupported_encoding, Encoding}) ->
    abort(
        protocol_violation,
        <<
            "Unsupported message encoding '",
            (atom_to_binary(Encoding))/binary,
            "'."
        >>
    );
abort_message({validation_failed, Details, _ReqInfo}) ->
    bondy_wamp_message:abort(Details, ?WAMP_PROTOCOL_VIOLATION);
abort_message({invalid_options, missing_client_role}) ->
    abort(
        protocol_violation,
        <<
            "No client roles provided. Please provide at least one client role."
        >>
    );
abort_message({missing_param, Param}) ->
    abort(
        protocol_violation,
        <<"Missing value for required parameter '", Param/binary, "'.">>,
        <<>>,
        #{parameter => Param}
    );
abort_message({unsupported_authmethod, Method}) ->
    abort(
        not_auth_method,
        <<
            "Router could not use the '",
            Method/binary,
            "' authmethod requested."
            " Either the method is not supported by the Router or it is not"
            " allowed by the Realm."
        >>,
        <<>>,
        #{authmethod => Method}
    );
abort_message({invalid_authmethod, Method}) ->
    abort(
        not_auth_method,
        <<
            "Router could not use the authmethod requested ('",
            Method/binary,
            "')."
        >>,
        <<>>,
        #{authmethod => Method}
    );
abort_message({Code, Term}) when is_atom(Term) ->
    abort_message({Code, ?CHARS2BIN(atom_to_list(Term))});
abort_message(Reason) ->
    %% stop/2 is reached from every protocol path, so an unmatched reason must
    %% still close the connection with a valid ABORT rather than crash the
    %% handler. The reason itself stays in the log, not on the wire.
    ?LOG_ERROR(#{
        description => "Unhandled abort reason; aborting with a generic error.",
        reason => Reason
    }),
    abort(
        internal_error,
        <<"Internal system error, contact your administrator.">>
    ).

%% @private
abort(Type, Message) ->
    abort(Type, Message, <<>>, #{}).

%% @private
abort(Type, Message, Description, Details) ->
    bondy_wamp_error:to_abort(
        bondy_connect_error:new(Type, #{
            message => Message,
            description => Description,
            details => Details
        })
    ).

%% @private
%% A single, client-indistinguishable ABORT for every pre-authentication
%% credential/identity failure — unknown user, disabled user, bad or missing
%% signature, wrong password. Distinct reason URIs or messages here would be a
%% user-enumeration oracle (CWE-204); the specific reason is logged server-side
%% by the callers. Every caller must receive a byte-identical message.
generic_authentication_failed() ->
    abort(authentication_failed, <<"Authentication failed.">>).

-spec subprotocol(binary()) ->
    bondy_wamp_protocol:subprotocol() | {error, invalid_subprotocol}.

subprotocol(?WAMP2_JSON) -> {ws, text, json};
subprotocol(?WAMP2_CBOR) -> {ws, binary, cbor};
subprotocol(?WAMP2_MSGPACK) -> {ws, binary, msgpack};
subprotocol(?WAMP2_JSON_BATCHED) -> {ws, text, json_batched};
subprotocol(?WAMP2_CBOR_BATCHED) -> {ws, binary, cbor_batched};
subprotocol(?WAMP2_MSGPACK_BATCHED) -> {ws, binary, msgpack_batched};
subprotocol(?WAMP2_BERT) -> {ws, binary, bert};
subprotocol(?WAMP2_ERL) -> {ws, binary, erl};
subprotocol(?WAMP2_BERT_BATCHED) -> {ws, binary, bert_batched};
subprotocol(?WAMP2_ERL_BATCHED) -> {ws, binary, erl_batched};
subprotocol(?WAMP2_JSON_SSE) -> {http_sse, text, json};
subprotocol(_) -> {error, invalid_subprotocol}.

%% @private
encoding(#wamp_state{subprotocol = {_, _, Serializer}}) ->
    Serializer.

%% @private
do_init({_, _, _} = Subprotocol, Peer, Opts) ->
    Ctxt = bondy_context:new(Peer, Subprotocol, Opts),
    Listener = maps:get(listener, Opts, undefined),
    State = #wamp_state{
        state_name = closed,
        subprotocol = Subprotocol,
        context = Ctxt,
        listener = Listener,
        max_message_size = maps:get(max_message_size, Opts, infinity),
        auth_deadline =
            case maps:find(auth_deadline, Opts) of
                {ok, Deadline} -> Deadline;
                error -> auth_deadline(Listener)
            end
    },

    ok = update_process_metadata(State),

    {ok, State}.

%% @private
cancel_auth_timer(undefined) ->
    undefined;
cancel_auth_timer(Ref) when is_reference(Ref) ->
    ok = erlang:cancel_timer(Ref, [{async, true}, {info, false}]),
    undefined.

%% @private
update_context(Ctxt, St) ->
    St#wamp_state{context = Ctxt}.

%% @private
set_next_state(Name, St) ->
    St#wamp_state{state_name = Name}.

update_process_metadata(#wamp_state{} = State) ->
    #wamp_state{
        subprotocol = {_, _, Serializer},
        context = Ctxt
    } = State,

    ok = logger:update_process_metadata(#{
        protocol => wamp,
        serializer => Serializer,
        peername => bondy_context:peername(Ctxt)
    }).

notify(M, WireSize, State) ->
    bondy_telemetry:wamp_message(M, WireSize, State#wamp_state.context).

%% @private
abandon(Key, #wamp_state{abandoned = Abandoned} = St) ->
    St#wamp_state{abandoned = Abandoned#{Key => true}}.

%% @private
%% Encodes an EVENT, INVOCATION, RESULT or call ERROR for this session's peer,
%% or refuses it: the peer cannot receive a message larger than its maximum
%% message size, nor a term its encoding cannot write. A refusal can fan out
%% with a publication, so each is logged at debug and counted in
%% `bondy_wamp_dropped_total`, which also shows an internal callee's reply the
%% peer cannot receive; the caller chooses the reaction.
sendable(M, #wamp_state{max_message_size = Max} = St) ->
    case bondy_wamp_encoding:try_encode(M, encoding(St)) of
        {ok, Bin} ->
            Size = erlang:iolist_size(Bin),
            case Max =:= infinity orelse Size =< Max of
                true ->
                    {ok, Bin, Size};
                false ->
                    refuse(M, payload_size_exceeded, St, #{
                        description =>
                            "Message exceeds the peer's maximum message size",
                        message_size => Size,
                        max_message_size => Max
                    })
            end;
        {error, {unencodable, _}} ->
            refuse(M, unencodable, St, #{
                description =>
                    "Message holds a term the peer's encoding cannot write"
            })
    end.

%% @private
refuse(M, Reason, St, Log) ->
    Type = element(1, M),
    ?LOG_DEBUG(Log#{
        reason => Reason,
        message_type => Type,
        encoding => encoding(St),
        id =>
            case M of
                #event{publication_id = Id} -> {publication_id, Id};
                _ -> {request_id, bondy_wamp_message:request_id(M)}
            end
    }),
    ok = bondy_telemetry:wamp_dropped(Reason, Type),
    {refused, Reason}.

%% @private
%% Encodes the final RESULT or ERROR of a CALL. When the caller's peer cannot
%% receive it, the caller gets an ERROR for the same request instead, so the
%% call is answered rather than left to time out.
encode_call_reply(M, CallId, St) ->
    case sendable(M, St) of
        {ok, Bin, Size} ->
            ok = notify(M, Size, St),
            {ok, Bin, St};
        {refused, Reason} ->
            Error = refusal_error(Reason, ?CALL, CallId),
            ErrorBin = bondy_wamp_encoding:encode(Error, encoding(St)),
            ok = notify(Error, erlang:iolist_size(ErrorBin), St),
            {ok, ErrorBin, St}
    end.

%% @private
refusal_error(payload_size_exceeded, RequestType, RequestId) ->
    refusal_error(
        payload_size_exceeded,
        ~"The message exceeds the peer's maximum message size.",
        RequestType,
        RequestId
    );
refusal_error(unencodable, RequestType, RequestId) ->
    refusal_error(
        invalid_payload,
        ~"The message holds a term the peer's encoding cannot write.",
        RequestType,
        RequestId
    ).

%% @private
refusal_error(Type, Description, RequestType, RequestId) ->
    bondy_wamp_error:to_wamp(
        bondy_connect_error:new(Type, #{
            message => atom_to_binary(Type),
            description => Description
        }),
        RequestType,
        RequestId,
        #{}
    ).
