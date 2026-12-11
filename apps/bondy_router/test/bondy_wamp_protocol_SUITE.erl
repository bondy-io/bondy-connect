%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_protocol_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_security.hrl").

-compile([export_all]).

all() ->
    [
        format_status,
        validate_subprotocol,
        abort_message_preauth_is_generic,
        init_error,
        init_ok,
        terminate,
        handle_inbound,
        a_term_outside_the_wamp_data_model_is_a_protocol_violation,
        a_malformed_payload_is_a_decoding_error,
        invalid_json_is_a_decoding_error,
        a_frame_that_is_not_an_array_is_an_invalid_message,
        an_invalid_id_is_an_invalid_message,
        a_field_of_the_wrong_type_is_an_invalid_message,
        a_partially_decoded_message_is_validated,
        a_uri_that_is_not_utf8_is_an_invalid_uri,
        a_hello_with_an_invalid_realm_is_a_protocol_violation,
        a_callee_error_with_a_uri_that_is_not_utf8_is_a_protocol_violation,
        invalid_hello_roles_are_a_protocol_violation,
        invalid_cbor_is_a_decoding_error,
        throttle_disabled_by_default,
        throttle_when_enabled,
        throttle_message_class,
        hello_admission_when_busy,
        hello_admission_disabled,
        hello_admission_under_memory_pressure,
        router_abort_close_logs_the_reason,
        tcp_handler_status_redacts_the_protocol_state,
        unknown_authid_gets_a_challenge_like_a_known_one,
        unknown_authid_gets_a_wampcra_challenge_like_a_known_one,
        a_decoy_password_has_the_params_of_a_stored_one,
        an_authentication_failure_logs_its_reason,
        an_error_for_anything_but_an_invocation_is_a_protocol_violation,
        an_invalid_uri_without_a_request_id_is_an_abort,
        a_hello_with_an_authid_that_is_not_utf8_is_refused,
        a_scram_welcome_carries_the_server_signature,
        a_hello_requests_roles_with_underscore_authroles,
        a_session_with_no_role_reports_none,
        a_realm_without_security_opens_only_anonymous_sessions,
        a_cancel_with_an_unknown_mode_is_an_abort,
        a_router_only_message_is_a_protocol_violation,
        a_rawsocket_frame_with_a_reserved_bit_closes_the_connection,
        a_rawsocket_frame_of_a_reserved_type_closes_the_connection,
        an_acknowledgement_precedes_what_it_announces,
        an_unrequested_progressive_yield_is_an_abort,
        floats_reach_a_json_subscriber_as_sent,
        a_ppt_publish_that_breaks_the_rule_stops_only_its_publisher,
        a_later_input_chunk_carries_its_own_ppt_attributes,
        an_event_a_subscriber_cannot_receive_is_dropped_for_it_alone,
        a_publication_payload_is_converted_once_per_encoding,
        an_unencodable_payload_is_tried_once_per_encoding,
        a_payload_is_converted_once_from_ten_subscribers,
        a_session_holds_the_encoding_its_peer_negotiated,
        an_invocation_a_callee_cannot_receive_is_answered_with_an_error,
        a_reply_a_caller_cannot_receive_is_replaced_by_an_error,
        a_size_refusal_is_counted_for_every_message_type,
        a_batched_offer_falls_through_to_the_next,
        a_batched_only_offer_is_refused,
        the_admin_listener_opens_a_session_over_http2,
        two_sessions_share_one_http2_connection
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    [{realm_uri, <<"com.example.test.wamp_protocol">>} | Config].

end_per_suite(Config) ->
    {save_config, Config}.

%% -----------------------------------------------------------------------------
%% bondy_wamp_protocol:format_status
%% -----------------------------------------------------------------------------

format_status(_Config) ->
    lists:foreach(
        fun(State) ->
            ?assertError(
                function_clause, bondy_wamp_protocol:format_status(State)
            )
        end,
        [S || S <- [{}, {wamp_state}]]
    ),

    %% No sensitive info at wamp_state level, the reformatting is delegated to
    %% other modules.
    lists:foreach(
        fun(
            {SubProtocol, AuthMethod, AuthClaims, AuthContext, AuthTime, Name,
                Context, MsgLimiter, Listener, MaxMessageSize, Abandoned,
                AuthDeadline, AuthTRef}
        ) ->
            State =
                {wamp_state, SubProtocol, AuthMethod, AuthClaims, AuthContext,
                    AuthTime, Name, Context, MsgLimiter, Listener,
                    MaxMessageSize, Abandoned, AuthDeadline, AuthTRef},
            NewState = bondy_wamp_protocol:format_status(State),
            ?assertEqual(State, NewState)
        end,
        [
            {SP, AM, ACl, AC, AT, SN, Co, ML, LS, MS, AB, AD, AR}
         || SP <- [undefined, {raw, binary, json}],
            AM <- [undefined, cryptosign],
            ACl <- [undefined, #{}],
            AC <- [undefined, #{}],
            AT <- [undefined, 123],
            SN <- [closed, establishing],
            Co <- [undefined, #{}],
            ML <- [undefined],
            LS <- [undefined, admin_api],
            MS <- [infinity, 2048],
            AB <- [#{}, #{{call, 1} => true}],
            AD <- [infinity, 123],
            AR <- [undefined, make_ref()]
        ]
    ).

%% -----------------------------------------------------------------------------
%% bondy_wamp_protocol:validate_subprotocol
%% -----------------------------------------------------------------------------

-define(PROTOCOLS, [raw, ws]).
-define(FRAMES, [binary, text]).
-define(ENCODINGS, [
    bert,
    bert_batched,
    erl,
    erl_batched,
    json,
    json_batched,
    msgpack,
    msgpack_batched,
    cbor,
    cbor_batched
]).
%% NOTE: bert / bert_batched are intentionally absent — de-listed as a pre-auth
%% DoS (bert:decode/1 => binary_to_term/1 without [safe]).
-define(SUPPORTED_SUB_PROTOCOLS, [
    {raw, binary, erl},
    {raw, binary, json},
    {raw, binary, cbor},
    {raw, binary, msgpack},
    {ws, binary, msgpack},
    {ws, binary, cbor},
    {ws, text, json}
]).
%% Includes ?WAMP2_BERT and ?WAMP2_BERT_BATCHED, which
%% `bondy_wamp_subprotocol:from_binary/1' refuses.
-define(WAMP2_ENCODINGS, [
    ?WAMP2_JSON,
    ?WAMP2_MSGPACK,
    ?WAMP2_CBOR,
    ?WAMP2_BERT,
    ?WAMP2_ERL,
    ?WAMP2_CBOR_BATCHED,
    ?WAMP2_MSGPACK_BATCHED,
    ?WAMP2_JSON_BATCHED,
    ?WAMP2_BERT_BATCHED,
    ?WAMP2_ERL_BATCHED
]).

validate_subprotocol(_Config) ->
    lists:foreach(
        fun(SubProtocol) ->
            ValidateResult = bondy_wamp_protocol:validate_subprotocol(
                SubProtocol
            ),
            case lists:member(SubProtocol, ?SUPPORTED_SUB_PROTOCOLS) of
                true ->
                    ?assertEqual({ok, SubProtocol}, ValidateResult);
                false ->
                    ?assertEqual({error, invalid_subprotocol}, ValidateResult)
            end
        end,
        [{P, F, E} || P <- ?PROTOCOLS, F <- ?FRAMES, E <- ?ENCODINGS]
    ),

    lists:foreach(
        fun(SubProtocolBinary) ->
            SubProtocol = bondy_wamp_subprotocol:from_binary(SubProtocolBinary),
            ValidateResult = bondy_wamp_protocol:validate_subprotocol(
                SubProtocolBinary
            ),
            case lists:member(SubProtocol, ?SUPPORTED_SUB_PROTOCOLS) of
                true ->
                    ?assertEqual({ok, SubProtocol}, ValidateResult);
                false ->
                    ?assertEqual({error, invalid_subprotocol}, ValidateResult)
            end
        end,
        ?WAMP2_ENCODINGS
    ),

    Error = {error, whatever},
    ?assertEqual(Error, bondy_wamp_protocol:validate_subprotocol(Error)),

    ?assertEqual(
        {error, invalid_subprotocol},
        bondy_wamp_protocol:validate_subprotocol(<<"wamp.2.not.supported">>)
    ),

    ?assertEqual(
        {error, invalid_subprotocol},
        bondy_wamp_subprotocol:from_binary(?WAMP2_BERT)
    ),
    ?assertEqual(
        {error, invalid_subprotocol},
        bondy_wamp_subprotocol:from_binary(?WAMP2_BERT_BATCHED)
    ),
    ?assertEqual(
        {error, invalid_subprotocol},
        bondy_wamp_protocol:validate_subprotocol({ws, binary, bert})
    ),
    ?assertEqual(
        {error, invalid_subprotocol},
        bondy_wamp_protocol:validate_subprotocol({raw, binary, bert})
    ),
    ?assertEqual(
        {error, invalid_subprotocol},
        bondy_wamp_protocol:validate_subprotocol({ws, binary, bert_batched})
    ).

%% -----------------------------------------------------------------------------
%% pre-auth ABORT must not be a user-enumeration oracle
%% -----------------------------------------------------------------------------

abort_message_preauth_is_generic(_Config) ->
    %% Every pre-authentication credential/identity failure must produce a
    %% identical client-facing ABORT (same reason_uri AND details), so a
    %% client cannot distinguish "no such user" / "disabled" from "bad password".
    Reasons = [
        {no_such_user, <<"ghost">>},
        {authentication_failed, {no_such_user, <<"ghost">>}},
        {authentication_failed, user_disabled},
        {authentication_failed, missing_signature},
        {authentication_failed, bad_signature}
    ],
    Aborts = [bondy_wamp_protocol:abort_message(R) || R <- Reasons],
    Uris = lists:usort([U || #abort{reason_uri = U} <- Aborts]),
    Details = lists:usort([D || #abort{details = D} <- Aborts]),
    ?assertEqual([?WAMP_AUTHENTICATION_FAILED], Uris),
    ?assertEqual(1, length(Details)),

    %% no_such_realm stays distinct — realm existence is not a user-enumeration
    %% oracle and is needed for routing.
    #abort{reason_uri = RealmReason} =
        bondy_wamp_protocol:abort_message(no_such_realm),
    ?assertNotEqual(?WAMP_AUTHENTICATION_FAILED, RealmReason).

%% -----------------------------------------------------------------------------
%% bondy_wamp_protocol:init
%% -----------------------------------------------------------------------------

init_error(_Config) ->
    UnsupportedSubProtocol = {ws, binary, erl},
    Peer = {{127, 0, 0, 1}, 7},
    Options = #{},
    Result = bondy_wamp_protocol:init(UnsupportedSubProtocol, Peer, Options),
    ?assertEqual({error, invalid_subprotocol, undefined}, Result).

init_ok(_Config) ->
    SubProtocol = {raw, binary, erl},
    Peer = {{127, 0, 0, 1}, 7},
    Options = #{},
    {ok, State} = bondy_wamp_protocol:init(SubProtocol, Peer, Options),

    Context = bondy_wamp_protocol:context(State),
    SessionId = bondy_context:session_id(Context),
    ?assertEqual(SessionId, bondy_wamp_protocol:session_id(State)),
    ?assertEqual(Peer, bondy_wamp_protocol:peer(State)),
    ?assertEqual(undefined, bondy_wamp_protocol:agent(State)),
    ?assertEqual(undefined, bondy_wamp_protocol:realm_uri(State)),
    ?assertError(function_clause, bondy_wamp_protocol:ref(State)).

%% -----------------------------------------------------------------------------
%% The inbound handshake throttle, through HELLO
%% -----------------------------------------------------------------------------

%% With rate limiting off (the default), no HELLO from one source IP is refused
%% as rate limited. Each is refused for its unknown realm instead, which shows
%% it got past the throttle.
throttle_disabled_by_default(_Config) ->
    ok = bondy_config:set([security, rate_limit], undefined),
    ?assertEqual(
        lists:duplicate(50, passed), hellos_from({10, 9, 9, 9}, 50)
    ).

%% With a `handshake` capacity of 3, the fourth HELLO from one source IP is
%% refused with `wamp.error.unavailable` before any realm lookup; another source
%% IP has its own bucket. An `auth` budget is configured too, and HELLO does
%% not draw from it.
throttle_when_enabled(_Config) ->
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true,
        handshake => #{rate => 1, capacity => 3},
        auth => #{rate => 1, capacity => 1}
    }),
    try
        ?assertEqual(
            [passed, passed, passed, throttled],
            hellos_from({10, 7, 7, 7}, 4)
        ),
        ?assertEqual([passed], hellos_from({10, 7, 7, 8}, 1))
    after
        ok = bondy_config:set([security, rate_limit], undefined)
    end.

%% Sends `N` HELLOs for a realm that does not exist, each on a new session from
%% `IP`, and returns `throttled` for each refused as rate limited and `passed`
%% for each that reached the realm lookup.
hellos_from(IP, N) ->
    Hello = bondy_wamp_message:hello(
        <<"com.example.test.wamp_protocol.no_realm">>,
        #{roles => #{caller => #{}}}
    ),
    Data = bondy_wamp_encoding:encode(Hello, erl),
    [
        begin
            {ok, St} = bondy_wamp_protocol:init(
                {raw, binary, erl}, {IP, 5000}, #{}
            ),
            case bondy_wamp_protocol:handle_inbound(Data, St) of
                {stop, ?WAMP_UNAVAILABLE, _, _} -> throttled;
                {stop, ?WAMP_NO_SUCH_REALM, _, _} -> passed
            end
        end
     || _ <- lists:seq(1, N)
    ].

%% A busy node refuses a new HELLO with a retryable
%% wamp.error.unavailable ABORT before doing any realm or auth work.
hello_admission_when_busy(_Config) ->
    Ref = persistent_term:get({bondy_regulator_load, status}),
    %% Suspend the sampler so the forced busy state cannot be reverted
    %% by a tick mid-test (the test node is idle).
    ok = sys:suspend(bondy_regulator_load),
    ok = atomics:put(Ref, 1, 1),
    try
        ?assert(bondy_regulator_load:busy()),

        {ok, St} = bondy_wamp_protocol:init(
            {raw, binary, erl}, {{10, 8, 8, 8}, 5000}, #{}
        ),
        Hello = bondy_wamp_message:hello(
            <<"com.example.test.wamp_protocol">>,
            #{roles => #{caller => #{}}}
        ),
        Data = bondy_wamp_encoding:encode(Hello, erl),

        ?assertMatch(
            {stop, ?WAMP_UNAVAILABLE, [_Abort], _},
            bondy_wamp_protocol:handle_inbound(Data, St)
        )
    after
        ok = atomics:put(Ref, 1, 0),
        ok = sys:resume(bondy_regulator_load)
    end.

%% With the gate disabled a busy node still processes the HELLO (here it
%% fails later on the unknown realm — proving it got past admission).
hello_admission_disabled(_Config) ->
    Ref = persistent_term:get({bondy_regulator_load, status}),
    ok = sys:suspend(bondy_regulator_load),
    ok = atomics:put(Ref, 1, 1),
    ok = bondy_config:set([load_regulation, hello, enabled], false),
    try
        {ok, St} = bondy_wamp_protocol:init(
            {raw, binary, erl}, {{10, 8, 8, 9}, 5000}, #{}
        ),
        Hello = bondy_wamp_message:hello(
            <<"com.example.test.wamp_protocol.does_not_exist">>,
            #{roles => #{caller => #{}}}
        ),
        Data = bondy_wamp_encoding:encode(Hello, erl),

        Result = bondy_wamp_protocol:handle_inbound(Data, St),
        ?assertMatch({stop, _, _, _}, Result),
        {stop, Uri, _, _} = Result,
        ?assertNotEqual(?WAMP_UNAVAILABLE, Uri)
    after
        ok = bondy_config:set([load_regulation, hello, enabled], true),
        ok = atomics:put(Ref, 1, 0),
        ok = sys:resume(bondy_regulator_load)
    end.

%% A node whose memory use is above its high watermark refuses a new
%% HELLO with the same retryable wamp.error.unavailable ABORT as a busy
%% one, and before any realm or auth work: the realm here does not exist,
%% and the refusal comes first. The state is the real sampler's (see
%% `bondy_ct:with_memory_high/1'), not a forced status, so this covers
%% the sensor-to-gate path; once memory is back to normal the same HELLO
%% gets past admission and fails on the realm instead.
hello_admission_under_memory_pressure(_Config) ->
    Hello = bondy_wamp_message:hello(
        <<"com.example.test.wamp_protocol.does_not_exist">>,
        #{roles => #{caller => #{}}}
    ),
    Data = bondy_wamp_encoding:encode(Hello, erl),
    Subprotocol = {raw, binary, erl},
    NewState = fun() ->
        {ok, St} = bondy_wamp_protocol:init(
            Subprotocol, {{10, 8, 8, 10}, 5000}, #{}
        ),
        St
    end,

    bondy_ct:with_memory_high(fun() ->
        %% Not the load gate: the node is idle.
        ?assertNot(bondy_regulator_load:busy()),
        {stop, Uri, [Bin], _} =
            bondy_wamp_protocol:handle_inbound(Data, NewState()),
        ?assertEqual(?WAMP_UNAVAILABLE, Uri),
        %% The message names the condition, so a client's logs tell it
        %% from an overloaded node.
        {[#abort{details = Details}], <<>>} =
            bondy_wamp_encoding:decode(Subprotocol, Bin),
        ?assertMatch(
            #{
                <<"nature">> := <<"transient">>,
                <<"message">> :=
                    <<"The router is under memory pressure", _/binary>>
            },
            Details
        )
    end),

    {stop, Uri2, _, _} = bondy_wamp_protocol:handle_inbound(Data, NewState()),
    ?assertNotEqual(?WAMP_UNAVAILABLE, Uri2).

throttle_message_class(_Config) ->
    %% The per-message class needs BOTH the master flag AND its own opt-in flag.
    %% Master on but message off => message class disabled.
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true, message => #{enabled => false}
    }),
    ?assertEqual([], message_scopes()),
    ?assertEqual(ok, bondy_rate_limit:throttle(message, sess_key(), #{})),

    %% Both on => throttles after capacity.
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true,
        message => #{enabled => true, rate => 1, capacity => 2}
    }),
    try
        ?assertEqual([node], message_scopes()),
        K = sess_key(),
        ?assertEqual(ok, bondy_rate_limit:throttle(message, K, #{})),
        ?assertEqual(ok, bondy_rate_limit:throttle(message, K, #{})),
        ?assertEqual(throttled, bondy_rate_limit:throttle(message, K, #{}))
    after
        ok = bondy_config:set([security, rate_limit], undefined)
    end.

sess_key() ->
    {session, erlang:unique_integer([positive])}.

%% The scopes a new session's `message` limiter draws from.
message_scopes() ->
    bondy_rate_limit:session_scopes(bondy_rate_limit:new_session_limiter(#{})).

%% -----------------------------------------------------------------------------
%% bondy_wamp_protocol:terminate
%% -----------------------------------------------------------------------------

terminate(_Config) ->
    SubProtocol = {raw, binary, erl},

    %% undefined context
    StateNoContext =
        {wamp_state, SubProtocol, cryptosign, undefined, #{}, 123, failed,
            undefined, undefined, undefined, infinity, #{}, infinity,
            undefined},
    ?assertEqual(undefined, bondy_wamp_protocol:context(StateNoContext)),
    ?assertEqual(ok, bondy_wamp_protocol:terminate(StateNoContext)),

    %% no session
    Peer = {{127, 0, 0, 1}, 7},
    {ok, State} = bondy_wamp_protocol:init(SubProtocol, Peer, #{}),
    Context = bondy_wamp_protocol:context(State),
    ?assertNot(bondy_context:has_session(Context)),
    ?assertEqual(ok, bondy_wamp_protocol:terminate(State)).

%% -----------------------------------------------------------------------------
%% bondy_wamp_protocol:handle_inbound
%% -----------------------------------------------------------------------------

handle_inbound(_Config) ->
    EncodingUnsupported = unsupported,
    SubProtocolInvalid = {ws, text, EncodingUnsupported},
    StateInvalidSP =
        {wamp_state, SubProtocolInvalid, wampcra, undefined, #{}, 123,
            establishing, undefined, undefined, undefined, infinity, #{},
            infinity, undefined},
    Error = {unsupported_encoding, EncodingUnsupported},
    ?assertError(
        Error, bondy_wamp_protocol:handle_inbound(<<>>, StateInvalidSP)
    ).

%% An `erl` peer can send any term `binary_to_term/2` accepts. A list with an
%% improper tail or a tuple below the message level has no WAMP value, so the
%% frame is refused as malformed, as a JSON frame that does not parse is.
a_term_outside_the_wamp_data_model_is_a_protocol_violation(_Config) ->
    Realm = ~"com.example.test.wamp_protocol",
    lists:foreach(
        fun(Value) ->
            {ok, St} = bondy_wamp_protocol:init(
                {raw, binary, erl}, {{127, 0, 0, 1}, 5000}, #{}
            ),
            Data = term_to_binary([
                ?HELLO, Realm, #{~"roles" => #{~"caller" => #{}}, ~"x" => Value}
            ]),
            ?assertMatch(
                {stop, ?WAMP_PROTOCOL_VIOLATION, [_], _},
                bondy_wamp_protocol:handle_inbound(Data, St),
                Value
            )
        end,
        [[1 | 2], [[~"a", 1 | ~"b"]], {1, 2}]
    ).

invalid_json_is_a_decoding_error(_Config) ->
    assert_abort(
        {ws, text, json},
        ~"An error occurred while deserealising a message.",
        [
            ~"[",
            ~"[1,\"com.x\",{}]x",
            ~"[1,\"com.x\",{]",
            ~"[48,1,{}]",
            ~"[48,1,{]"
        ]
    ).

a_frame_that_is_not_an_array_is_an_invalid_message(_Config) ->
    Text = ~"An invalid message was received.",
    assert_abort({ws, text, json}, Text, [~"{}", ~"\"x\"", ~"1", ~"null"]),
    assert_abort(
        {ws, binary, cbor},
        Text,
        [iolist_to_binary(bondy_cbor:encode(V)) || V <- [#{}, ~"x", 1, null]]
    ).

an_invalid_id_is_an_invalid_message(_Config) ->
    Text = ~"An invalid message was received.",
    assert_abort(
        {ws, text, json},
        Text,
        [
            ~"[48,\"a\",{},\"com.p\"]",
            ~"[48,-1,{},\"com.p\"]",
            ~"[48,9007199254740993,{},\"com.p\"]",
            ~"[48,1.5,{},\"com.p\",[1]]"
        ]
    ),
    assert_abort(
        {ws, binary, cbor},
        Text,
        [iolist_to_binary(bondy_cbor:encode([48, ~"a", #{}, ~"com.p"]))]
    ).

a_field_of_the_wrong_type_is_an_invalid_message(_Config) ->
    Text = ~"An invalid message was received.",
    assert_abort(
        {ws, text, json},
        Text,
        [
            ~"[1,10,{\"roles\":{\"caller\":{}}}]",
            ~"[1,\"com.x\",10]",
            ~"[2,1,10]",
            ~"[3,10,\"wamp.close.x\"]",
            ~"[4,\"ticket\",10]",
            ~"[5,\"signature\",10]",
            ~"[6,1,\"x\"]",
            ~"[8,\"x\",1,{},\"wamp.error.x\"]",
            ~"[8,48,1,10,\"wamp.error.x\"]",
            ~"[32,1,10,\"com.p\"]",
            ~"[48,1,10,\"com.p\"]",
            ~"[48,1,{},10]",
            ~"[50,1,10]",
            ~"[67,1,10]"
        ]
    ),
    assert_abort(
        {ws, binary, cbor},
        Text,
        [iolist_to_binary(bondy_cbor:encode([48, 1, 10, ~"com.p"]))]
    ).

a_partially_decoded_message_is_validated(_Config) ->
    Enc = fun(L) -> iolist_to_binary(bondy_cbor:encode(L)) end,
    Invalid = [
        {{ws, text, json}, ~"[16,1,{\"exclude_me\":1},\"com.p\",[1]]"},
        {
            {ws, binary, cbor},
            Enc([16, 1, #{~"exclude_me" => 1}, ~"com.p", [1]])
        },
        {{ws, text, json}, ~"[48,1,{\"timeout\":\"x\"},\"com.p\",[1]]"}
    ],
    lists:foreach(
        fun({Subprotocol, Frame}) ->
            {ok, St} = bondy_wamp_protocol:init(
                Subprotocol, {{127, 0, 0, 1}, 5000}, #{}
            ),
            ?assertMatch(
                {stop, ?WAMP_PROTOCOL_VIOLATION, [_], _},
                bondy_wamp_protocol:handle_inbound(Frame, St),
                Frame
            )
        end,
        Invalid
    ),
    {ok, St} = bondy_wamp_protocol:init(
        {ws, text, json}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    {reply, [Error], _} = bondy_wamp_protocol:handle_inbound(
        ~"[16,1,{},\"com..p\",[1]]", St
    ),
    ?assertNotEqual(
        nomatch,
        binary:match(iolist_to_binary(Error), ~"is not a valid WAMP URI")
    ).

%% WAMP URIs "MUST be Unicode strings" (WAMP §2.1.1), and a JSON frame cannot
%% carry anything else. Over msgpack and cbor a REGISTER whose procedure is not
%% valid UTF-8 is answered with `wamp.error.invalid_uri`, as any invalid URI
%% is, and the session goes on to serve a valid REGISTER. The case covers an
%% established session, not HELLO.
a_uri_that_is_not_utf8_is_an_invalid_uri(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.non_utf8",
    _ = bondy_realm:create(Realm),
    ok = bondy_realm:disable_security(Realm),
    lists:foreach(
        fun(Enc) ->
            Sub = {raw, binary, Enc},
            Encode = fun(L) -> iolist_to_binary(raw_encode(L, Enc)) end,
            Decode = fun(B) ->
                {[M], <<>>} = bondy_wamp_encoding:decode(
                    Sub, iolist_to_binary(B)
                ),
                M
            end,
            {ok, St0} = bondy_wamp_protocol:init(
                Sub, {{127, 0, 0, 1}, 5000}, #{}
            ),
            Hello = bondy_wamp_message:hello(Realm, #{
                roles => #{callee => #{}}, authmethods => [?WAMP_ANON_AUTH]
            }),
            {reply, [Welcome], St1} = bondy_wamp_protocol:handle_inbound(
                iolist_to_binary(bondy_wamp_encoding:encode(Hello, Enc)), St0
            ),
            ?assertMatch(#welcome{}, Decode(Welcome)),
            Bad = <<"com.example.non_utf8.", 255>>,
            {reply, [Err], St2} = bondy_wamp_protocol:handle_inbound(
                Encode([?REGISTER, 1, #{}, Bad]), St1
            ),
            ?assertMatch(
                {Enc, #error{
                    request_type = ?REGISTER,
                    request_id = 1,
                    error_uri = ?WAMP_INVALID_URI
                }},
                {Enc, Decode(Err)}
            ),
            Good = <<"com.example.non_utf8.", (atom_to_binary(Enc))/binary>>,
            %% REGISTERED is the reply to the request.
            {reply, [Registered], _} = bondy_wamp_protocol:handle_inbound(
                Encode([?REGISTER, 2, #{}, Good]), St2
            ),
            ?assertMatch(
                {Enc, #registered{request_id = 2}}, {Enc, Decode(Registered)}
            )
        end,
        [msgpack, cbor]
    ).

%% A HELLO whose realm is not a valid URI has no request to answer with an
%% ERROR, so it is a protocol error (WAMP §2.3.3): the router sends ABORT
%% `wamp.error.protocol_violation` and stops, for a malformed realm over JSON
%% and a realm that is not valid UTF-8 over msgpack and cbor.
a_hello_with_an_invalid_realm_is_a_protocol_violation(_Config) ->
    Text = ~"An invalid URI was received.",
    Details = #{~"roles" => #{~"caller" => #{}}},
    assert_abort(
        {ws, text, json}, Text, [~"[1,\"com..x\",{\"roles\":{\"caller\":{}}}]"]
    ),
    lists:foreach(
        fun(Enc) ->
            assert_abort(
                {raw, binary, Enc},
                Text,
                [
                    iolist_to_binary(
                        raw_encode(
                            [?HELLO, <<"com.example.", 255>>, Details], Enc
                        )
                    )
                ]
            )
        end,
        [msgpack, cbor]
    ).

%% An ERROR a callee sends for an INVOCATION is itself not a request, so one
%% whose error URI is not valid UTF-8 has nothing to be answered with: on an
%% established session, over msgpack and cbor, the router sends ABORT
%% `wamp.error.protocol_violation` and stops. The URI is refused when the frame
%% is decoded, so the case sends the ERROR with no INVOCATION outstanding; it
%% does not cover what happens to a pending call.
a_callee_error_with_a_uri_that_is_not_utf8_is_a_protocol_violation(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.non_utf8_error",
    _ = bondy_realm:create(Realm),
    ok = bondy_realm:disable_security(Realm),
    Hello = bondy_wamp_message:hello(Realm, #{
        roles => #{callee => #{}}, authmethods => [?WAMP_ANON_AUTH]
    }),
    lists:foreach(
        fun(Enc) ->
            Sub = {raw, binary, Enc},
            {ok, St0} = bondy_wamp_protocol:init(
                Sub, {{127, 0, 0, 1}, 5000}, #{}
            ),
            {reply, [Welcome], St1} = bondy_wamp_protocol:handle_inbound(
                iolist_to_binary(bondy_wamp_encoding:encode(Hello, Enc)), St0
            ),
            {[#welcome{}], <<>>} = bondy_wamp_encoding:decode(
                Sub, iolist_to_binary(Welcome)
            ),
            Error = [?ERROR, ?INVOCATION, 1, #{}, <<"com.example.", 255>>],
            {stop, ?WAMP_PROTOCOL_VIOLATION, [Abort], _} =
                bondy_wamp_protocol:handle_inbound(
                    iolist_to_binary(raw_encode(Error, Enc)), St1
                ),
            ?assertNotEqual(
                nomatch,
                binary:match(
                    iolist_to_binary(Abort), ~"An invalid URI was received."
                ),
                Enc
            )
        end,
        [msgpack, cbor]
    ).

%% A WAMP message as a plain list, encoded without the message constructors,
%% so it can carry a field they would refuse.
raw_encode(L, msgpack) -> bondy_wamp_encoding:encode(L, msgpack);
raw_encode(L, cbor) -> bondy_wamp_encoding:encode(L, cbor, []).

invalid_hello_roles_are_a_protocol_violation(_Config) ->
    {ok, St} = bondy_wamp_protocol:init(
        {ws, text, json}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    ?assertMatch(
        {stop, ?WAMP_PROTOCOL_VIOLATION, [_], _},
        bondy_wamp_protocol:handle_inbound(~"[1,\"com.x\",{\"roles\":{}}]", St)
    ).

invalid_cbor_is_a_decoding_error(_Config) ->
    Enc = fun(L) -> iolist_to_binary(bondy_cbor:encode(L)) end,
    Hello = Enc([1, ~"com.x", #{}]),
    Call = Enc([48, 1, #{}, ~"com.p", [1]]),
    assert_abort(
        {ws, binary, cbor},
        ~"An error occurred while deserealising a message.",
        [
            <<>>,
            <<16#85, 16#18, 48, 16#1A, 0>>,
            <<16#84, 16#18, 48, 1, 16#A0>>,
            binary:part(Hello, 0, byte_size(Hello) - 1),
            <<Hello/binary, 0>>,
            <<16#83, 1, 16#1F, 16#A0>>,
            <<16#83, 1, 16#F8, 0, 16#A0>>,
            binary:part(Call, 0, byte_size(Call) - 1),
            <<Call/binary, 0>>,
            Enc([48, 1, #{}, ~"com.p", #{~"a" => 1}])
        ]
    ).

%% The router passes a payload on as received, so one that does not complete
%% the frame as a WAMP message aborts the sender before anything is routed.
a_malformed_payload_is_a_decoding_error(_Config) ->
    assert_abort(
        {ws, text, json},
        ~"An error occurred while deserealising a message.",
        [
            ~"[48,1,{},\"com.p\",[1]]x",
            ~"[48,1,{},\"com.p\",[1",
            ~"[48,1,{},\"com.p\",[1],{},\"extra\"]",
            ~"[16,1,{},\"com.t\",[1]]x"
        ]
    ).

assert_abort(Subprotocol, Text, Frames) ->
    lists:foreach(
        fun(Frame) ->
            {ok, St} = bondy_wamp_protocol:init(
                Subprotocol, {{127, 0, 0, 1}, 5000}, #{}
            ),
            {stop, ?WAMP_PROTOCOL_VIOLATION, [Abort], _} =
                bondy_wamp_protocol:handle_inbound(Frame, St),
            ?assertNotEqual(
                nomatch, binary:match(iolist_to_binary(Abort), Text), Frame
            )
        end,
        Frames
    ).

%% -----------------------------------------------------------------------------
%% HELLO must not reveal whether a user exists
%% -----------------------------------------------------------------------------

%% A wamp-scram HELLO for an unknown authid, or for a real user naming a role
%% it does not hold, gets a CHALLENGE with the same keys as a real user's, and
%% an unknown authid gets the same salt every time, as a real user does. A
%% wrong proof is then refused with the same ABORT in every case.
unknown_authid_gets_a_challenge_like_a_known_one(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.enumeration",
    _ = bondy_realm:create(#{
        uri => Uri,
        description => ~"user enumeration test realm",
        authmethods => [~"wamp-scram"],
        security_enabled => true,
        users => [#{username => ~"alice", password => ~"aWe11KeptSecret"}],
        sources => [
            #{
                usernames => [~"alice"],
                authmethod => ~"wamp-scram",
                cidr => ~"0.0.0.0/0"
            }
        ]
    }),
    {#challenge{auth_method = ~"wamp-scram", extra = Known}, KnownSt} =
        scram_hello(Uri, ~"alice", #{}),
    {#challenge{auth_method = ~"wamp-scram", extra = Ghost1}, GhostSt} =
        scram_hello(Uri, ~"ghost", #{}),
    {#challenge{extra = Ghost2}, _} = scram_hello(Uri, ~"Ghost", #{}),
    {#challenge{extra = NoRole}, NoRoleSt} =
        scram_hello(Uri, ~"alice", #{authrole => ~"not_a_member"}),

    Keys = lists:sort(maps:keys(Known)),
    ?assertEqual(Keys, lists:sort(maps:keys(Ghost1))),
    ?assertEqual(Keys, lists:sort(maps:keys(NoRole))),
    ?assertEqual(maps:get(~"salt", Ghost1), maps:get(~"salt", Ghost2)),
    ?assertNotEqual(maps:get(~"salt", Known), maps:get(~"salt", Ghost1)),

    Refusal = wrong_proof(KnownSt),
    ?assertMatch({stop, ?WAMP_AUTHENTICATION_FAILED, [_], _}, Refusal),
    ?assertEqual(element(3, Refusal), element(3, wrong_proof(GhostSt))),
    ?assertEqual(element(3, Refusal), element(3, wrong_proof(NoRoleSt))).

scram_hello(RealmUri, Authid, Extra) ->
    {ok, St} = bondy_wamp_protocol:init(
        {raw, binary, erl}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    Hello = bondy_wamp_message:hello(RealmUri, Extra#{
        roles => #{caller => #{}},
        authid => Authid,
        authmethods => [~"wamp-scram"],
        authextra => #{
            ~"nonce" => base64:encode(crypto:strong_rand_bytes(16))
        }
    }),
    Data = bondy_wamp_encoding:encode(Hello, erl),
    {reply, [Reply], St1} = bondy_wamp_protocol:handle_inbound(Data, St),
    {[Msg], <<>>} = bondy_wamp_encoding:decode({raw, binary, erl}, Reply),
    {Msg, St1}.

%% The wampcra counterpart, over JSON so the CHALLENGE must also encode. A
%% HELLO for an unknown authid returns a CHALLENGE whose `salt`, `keylen` and
%% `iterations` have the form of a stored user's, the unknown authid gets the
%% same salt every time, and a wrong signature is refused with the same ABORT.
%% It does not compare timings.
unknown_authid_gets_a_wampcra_challenge_like_a_known_one(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.cra_enumeration",
    _ = bondy_realm:create(#{
        uri => Uri,
        description => ~"wampcra user enumeration test realm",
        authmethods => [?WAMP_CRA_AUTH],
        security_enabled => true,
        groups => [#{name => ~"staff"}],
        users => [
            #{
                username => ~"alice",
                password => ~"aWe11KeptSecret",
                groups => [~"staff"]
            }
        ],
        sources => [
            #{
                usernames => [~"alice"],
                authmethod => ?WAMP_CRA_AUTH,
                cidr => ~"0.0.0.0/0"
            }
        ]
    }),
    {#challenge{auth_method = ?WAMP_CRA_AUTH, extra = Known}, KnownSt} =
        cra_hello(Uri, ~"alice", #{}),
    {#challenge{auth_method = ?WAMP_CRA_AUTH, extra = Ghost1}, GhostSt} =
        cra_hello(Uri, ~"ghost", #{}),
    {#challenge{extra = Ghost2}, _} = cra_hello(Uri, ~"Ghost", #{}),

    ?assertEqual(
        lists:sort(maps:keys(Known)), lists:sort(maps:keys(Ghost1))
    ),
    #{~"salt" := KnownSalt, ~"keylen" := KeyLen, ~"iterations" := Iters} =
        Known,
    #{~"salt" := GhostSalt} = Ghost1,
    ?assertEqual(KeyLen, maps:get(~"keylen", Ghost1)),
    ?assertEqual(Iters, maps:get(~"iterations", Ghost1)),
    ?assertEqual(
        byte_size(base64:decode(KnownSalt)),
        byte_size(base64:decode(GhostSalt))
    ),
    ?assertEqual(GhostSalt, maps:get(~"salt", Ghost2)),
    ?assertNotEqual(KnownSalt, GhostSalt),

    %% The challenge string names the role: a holder of the requested role,
    %% a user that does not hold it and an unknown authid all see it echoed,
    %% and all see none when none is requested.
    ?assertEqual(undefined, cra_challenge_role(Known)),
    ?assertEqual(undefined, cra_challenge_role(Ghost1)),
    lists:foreach(
        fun({Authid, Role}) ->
            {#challenge{extra = Extra}, _} =
                cra_hello(Uri, Authid, #{authrole => Role}),
            ?assertEqual({Authid, Role}, {Authid, cra_challenge_role(Extra)})
        end,
        [{~"alice", ~"staff"}, {~"alice", ~"other"}, {~"ghost", ~"staff"}]
    ),

    Refusal = wrong_cra_signature(KnownSt),
    ?assertMatch({stop, ?WAMP_AUTHENTICATION_FAILED, [_], _}, Refusal),
    ?assertEqual(element(3, Refusal), element(3, wrong_cra_signature(GhostSt))).

cra_challenge_role(#{~"challenge" := Challenge}) ->
    maps:get(~"authrole", bondy_wamp_json:decode(Challenge)).

cra_hello(RealmUri, Authid, Extra) ->
    {ok, St} = bondy_wamp_protocol:init(
        {raw, binary, json}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    Hello = bondy_wamp_message:hello(RealmUri, Extra#{
        roles => #{caller => #{}},
        authid => Authid,
        authmethods => [?WAMP_CRA_AUTH]
    }),
    Data = bondy_wamp_encoding:encode(Hello, json),
    {reply, [Reply], St1} = bondy_wamp_protocol:handle_inbound(Data, St),
    {[Msg], <<>>} = bondy_wamp_encoding:decode({raw, binary, json}, Reply),
    {Msg, St1}.

wrong_cra_signature(St) ->
    Authenticate = bondy_wamp_message:authenticate(
        base64:encode(crypto:strong_rand_bytes(32)), #{}
    ),
    bondy_wamp_protocol:handle_inbound(
        bondy_wamp_encoding:encode(Authenticate, json), St
    ).

%% -----------------------------------------------------------------------------
%% WAMP-SCRAM: the router proves it knows the password
%% -----------------------------------------------------------------------------

%% After a valid client proof the WELCOME carries `authextra.verifier`, and its
%% value is the server signature the client computes from the password, the
%% challenge and its own nonce. Over JSON, so the test reads the wire form.
%% It keeps the other `authextra` keys. No channel binding.
a_scram_welcome_carries_the_server_signature(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.scram_verifier",
    ok = scram_realm(Uri),
    {#{~"authextra" := AuthExtra}, ServerSignature} = scram_session(Uri, #{}),
    ?assertEqual(
        <<"v=", (base64:encode(ServerSignature))/binary>>,
        maps:get(~"verifier", AuthExtra, undefined)
    ),
    ?assertMatch(#{~"session_guid" := _, ~"node" := _}, AuthExtra).

%% -----------------------------------------------------------------------------
%% The roles a HELLO requests
%% -----------------------------------------------------------------------------

%% `_authroles` in the HELLO names the groups the session takes, out of those
%% the user is a member of; without it the session takes them all. The former
%% key `x_authroles` is not read, so such a HELLO gets them all. A value that
%% is not a list is refused. The WELCOME reports the roles in `authrole`.
a_hello_requests_roles_with_underscore_authroles(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.authroles",
    ok = scram_realm(Uri),
    Role = fun(Extra) ->
        {#{~"authrole" := Authrole}, _} = scram_session(Uri, Extra),
        lists:sort(binary:split(Authrole, ~",", [global]))
    end,
    ?assertEqual([~"ops", ~"staff"], Role(#{})),
    ?assertEqual([~"staff"], Role(#{'_authroles' => [~"staff"]})),
    ?assertEqual([~"ops", ~"staff"], Role(#{~"x_authroles" => [~"staff"]})),

    {ok, St} = bondy_wamp_protocol:init(
        {raw, binary, json}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    Hello = bondy_wamp_message:hello(Uri, #{
        roles => #{caller => #{}},
        authid => ~"alice",
        authmethods => [~"wamp-scram"],
        '_authroles' => ~"staff"
    }),
    ?assertMatch(
        {stop, ?WAMP_PROTOCOL_VIOLATION, [_], _},
        bondy_wamp_protocol:handle_inbound(
            bondy_wamp_encoding:encode(Hello, json), St
        )
    ).

%% A user that is a member of no group opens a session with no role. The
%% WELCOME then has no `authrole`: not the string `undefined`, and not a null.
a_session_with_no_role_reports_none(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.no_role",
    ok = scram_realm(Uri, []),
    {Details, _} = scram_session(Uri, #{}),
    ?assertEqual(error, maps:find(~"authrole", Details)),
    ?assertMatch(#{~"authid" := ~"alice"}, Details).

%% On a realm with security disabled, a HELLO with no `authid` opens an
%% anonymous session: WELCOME names the realm, the `authid` is a random UUID,
%% and `authmethod` and `authrole` are `anonymous`. A HELLO with an `authid`
%% gets ABORT `wamp.error.authentication_failed`, whether a user of that name
%% exists or not and whatever `authmethods` it lists; the ABORT details are
%% the whole error map. Over JSON, with the protocol state machine alone.
a_realm_without_security_opens_only_anonymous_sessions(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.no_security",
    _ = bondy_realm:create(#{
        uri => Uri,
        description => ~"realm without security",
        security_enabled => false,
        users => [#{username => ~"bob", password => ~"aWe11KeptSecret"}]
    }),
    Reply = fun(HelloDetails) ->
        {ok, St0} = bondy_wamp_protocol:init(
            {raw, binary, json}, {{127, 0, 0, 1}, 5000}, #{}
        ),
        Hello = bondy_wamp_message:hello(Uri, HelloDetails#{
            roles => #{caller => #{}}
        }),
        case
            bondy_wamp_protocol:handle_inbound(
                bondy_wamp_encoding:encode(Hello, json), St0
            )
        of
            {reply, [Bin], _} ->
                bondy_wamp_json:decode(iolist_to_binary(Bin));
            {stop, ?WAMP_AUTHENTICATION_FAILED, [Bin], _} ->
                bondy_wamp_json:decode(iolist_to_binary(Bin))
        end
    end,

    [?WELCOME, _, Welcome] = Reply(#{}),
    ?assertMatch(
        #{
            ~"realm" := Uri,
            ~"authmethod" := ~"anonymous",
            ~"authrole" := ~"anonymous"
        },
        Welcome
    ),
    #{~"authid" := Authid} = Welcome,
    ?assertMatch(
        {match, _},
        re:run(
            Authid,
            ~"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"
        )
    ),

    lists:foreach(
        fun(HelloDetails) ->
            ?assertMatch(
                {HelloDetails, [
                    ?ABORT,
                    #{
                        ~"code" := ~"authentication_failed",
                        ~"nature" := ~"permanent",
                        ~"message" := _,
                        ~"uri" := ?WAMP_AUTHENTICATION_FAILED
                    },
                    ?WAMP_AUTHENTICATION_FAILED
                ]},
                {HelloDetails, Reply(HelloDetails)}
            )
        end,
        [
            #{authid => ~"alice"},
            #{authid => ~"alice", authmethods => [~"anonymous"]},
            #{authid => ~"bob"},
            #{authid => ~"bob", authmethods => [~"password"]}
        ]
    ).

%% A CANCEL whose `mode` is not `skip`, `kill` or `killnowait` gets ABORT
%% `wamp.error.protocol_violation`, and the ABORT details name the option
%% (`key` `mode`, `code` `invalid_datatype`). Sent as JSON text, because the
%% message constructor refuses such a mode.
a_cancel_with_an_unknown_mode_is_an_abort(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.cancel_mode",
    _ = bondy_realm:create(#{
        uri => Uri,
        description => ~"cancel mode test realm",
        security_enabled => false
    }),
    {ok, St0} = bondy_wamp_protocol:init(
        {raw, binary, json}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    Hello = bondy_wamp_message:hello(Uri, #{roles => #{caller => #{}}}),
    {reply, [_Welcome], St1} = bondy_wamp_protocol:handle_inbound(
        bondy_wamp_encoding:encode(Hello, json), St0
    ),
    {stop, ?WAMP_PROTOCOL_VIOLATION, [Bin], _} =
        bondy_wamp_protocol:handle_inbound(
            ~"[49, 7, {\"mode\": \"halt\"}]", St1
        ),
    ?assertMatch(
        [
            ?ABORT,
            #{~"key" := ~"mode", ~"code" := ~"invalid_datatype"},
            ?WAMP_PROTOCOL_VIOLATION
        ],
        bondy_wamp_json:decode(iolist_to_binary(Bin))
    ).

%% A realm where `alice` authenticates with wamp-scram and is a member of the
%% groups `staff` and `ops`.
scram_realm(Uri) ->
    scram_realm(Uri, [~"staff", ~"ops"]).

%% The same realm with `alice` a member of `Groups`.
scram_realm(Uri, Groups) ->
    _ = bondy_realm:create(#{
        uri => Uri,
        description => ~"wamp-scram test realm",
        authmethods => [~"wamp-scram"],
        security_enabled => true,
        groups => [#{name => ~"staff"}, #{name => ~"ops"}],
        users => [
            #{
                username => ~"alice",
                password => ~"aWe11KeptSecret",
                groups => Groups
            }
        ],
        sources => [
            #{
                usernames => [~"alice"],
                authmethod => ~"wamp-scram",
                cidr => ~"0.0.0.0/0"
            }
        ]
    }),
    ok.

%% Opens a session for `alice` on a realm of `scram_realm/1` over JSON, with
%% `HelloExtra` added to the HELLO details. Returns the WELCOME details as a
%% JSON peer reads them, and the server signature computed here, with plain
%% HMAC (RFC 5802 section 3), and not by the router.
scram_session(Uri, HelloExtra) ->
    Password = ~"aWe11KeptSecret",
    Subprotocol = {raw, binary, json},
    ClientNonce = crypto:strong_rand_bytes(16),
    {ok, St0} = bondy_wamp_protocol:init(
        Subprotocol, {{127, 0, 0, 1}, 5000}, #{}
    ),
    Hello = bondy_wamp_message:hello(Uri, HelloExtra#{
        roles => #{caller => #{}},
        authid => ~"alice",
        authmethods => [~"wamp-scram"],
        authextra => #{~"nonce" => base64:encode(ClientNonce)}
    }),
    {reply, [ChallengeBin], St1} = bondy_wamp_protocol:handle_inbound(
        bondy_wamp_encoding:encode(Hello, json), St0
    ),
    {[#challenge{extra = Extra}], <<>>} = bondy_wamp_encoding:decode(
        Subprotocol, iolist_to_binary(ChallengeBin)
    ),
    #{
        ~"nonce" := ServerNonceB64,
        ~"salt" := SaltB64,
        ~"iterations" := Iterations,
        ~"kdf" := ~"pbkdf2"
    } = Extra,
    Salt = base64:decode(SaltB64),
    AuthMessage = bondy_password_scram:auth_message(
        ~"alice", ClientNonce, base64:decode(ServerNonceB64), Salt, Iterations
    ),
    SaltedPassword = bondy_password_scram:salted_password(Password, Salt, #{
        kdf => pbkdf2,
        iterations => Iterations,
        hash_function => bondy_password_scram:hash_function(),
        hash_length => bondy_password_scram:hash_length()
    }),
    ClientKey = bondy_password_scram:client_key(SaltedPassword),
    Proof = bondy_password_scram:client_proof(
        ClientKey,
        bondy_password_scram:client_signature(
            bondy_password_scram:stored_key(ClientKey), AuthMessage
        )
    ),
    ServerSignature = crypto:mac(
        hmac,
        sha256,
        crypto:mac(hmac, sha256, SaltedPassword, ~"Server Key"),
        AuthMessage
    ),
    Authenticate = bondy_wamp_message:authenticate(base64:encode(Proof), #{
        ~"nonce" => ServerNonceB64
    }),
    {reply, [WelcomeBin], _} = bondy_wamp_protocol:handle_inbound(
        bondy_wamp_encoding:encode(Authenticate, json), St1
    ),
    [2, _, Details] = bondy_wamp_json:decode(iolist_to_binary(WelcomeBin)),
    {Details, ServerSignature}.

%% An authid or an authrole that is not UTF-8, which CBOR and MessagePack
%% carry as a byte string and JSON in the WAMP string form for binary data.
%% The realm has security enabled and no user. Each HELLO gets an ABORT.
a_hello_with_an_authid_that_is_not_utf8_is_refused(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.bytes_authid",
    Bytes = <<255, 254>>,
    _ = bondy_realm:create(#{
        uri => Uri,
        description => ~"non UTF-8 authid test realm",
        authmethods => [?WAMP_CRA_AUTH, ~"wamp-scram", ~"ticket"],
        security_enabled => true
    }),
    lists:foreach(
        fun({{_, _, Enc} = Subprotocol, Method, Auth}) ->
            {ok, St} = bondy_wamp_protocol:init(
                Subprotocol, {{127, 0, 0, 1}, 5000}, #{}
            ),
            Details = Auth#{
                ~"roles" => #{~"caller" => #{}},
                ~"authmethods" => [Method],
                ~"authextra" => #{
                    ~"nonce" => base64:encode(crypto:strong_rand_bytes(16))
                }
            },
            Frame = iolist_to_binary(
                bondy_wamp_encoding:encode([1, Uri, Details], Enc)
            ),
            ?assertMatch(
                {stop, ?WAMP_PROTOCOL_VIOLATION, [_], _},
                bondy_wamp_protocol:handle_inbound(Frame, St),
                {Subprotocol, Method, Auth}
            )
        end,
        [
            {SP, M, A}
         || SP <- [{ws, text, json}, {ws, binary, cbor}, {ws, binary, msgpack}],
            M <- [?WAMP_CRA_AUTH, ~"wamp-scram", ~"ticket", ~"anonymous"],
            A <- [
                #{~"authid" => Bytes},
                #{~"authid" => ~"ghost", ~"authrole" => Bytes}
            ]
        ]
    ).

%% The decoy password of each method carries the params keys and the data
%% keys of a password `bondy_password:new/2` stores for that method. A decoy
%% that lacks a key a stored record has is what made the wampcra challenge
%% loop.
a_decoy_password_has_the_params_of_a_stored_one(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.decoy_shape",
    Realm = bondy_realm:create(#{
        uri => Uri,
        description => ~"decoy shape test realm",
        authmethods => [?WAMP_CRA_AUTH, ?WAMP_SCRAM_AUTH],
        security_enabled => true
    }),
    lists:foreach(
        fun({Method, Protocol}) ->
            Stored = bondy_password:new(
                ~"aWe11KeptSecret", bondy_password:default_opts(Protocol)
            ),
            Decoy = bondy_rbac_user:password(
                bondy_auth:user(
                    bondy_auth:decoy(
                        bondy_session_id:new(),
                        Realm,
                        ~"ghost",
                        undefined,
                        Method,
                        {127, 0, 0, 1},
                        #{}
                    )
                )
            ),
            Shape = fun(PW) ->
                {
                    bondy_password:protocol(PW),
                    lists:sort(maps:keys(bondy_password:params(PW))),
                    lists:sort(maps:keys(bondy_password:data(PW)))
                }
            end,
            ?assertEqual({Method, Shape(Stored)}, {Method, Shape(Decoy)})
        end,
        [{?WAMP_CRA_AUTH, cra}, {?WAMP_SCRAM_AUTH, scram}]
    ).

%% -----------------------------------------------------------------------------
%% A refused AUTHENTICATE is logged with its reason
%% -----------------------------------------------------------------------------

%% An AUTHENTICATE without the SCRAM nonce gets the generic ABORT, so the log
%% line is the operator's only record of why. The report is matched whole, so
%% it carries no part of the proof. Covers the AUTHENTICATE stage only.
an_authentication_failure_logs_its_reason(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.auth_failure_log",
    _ = bondy_realm:create(#{
        uri => Uri,
        description => ~"authentication failure log test realm",
        authmethods => [~"wamp-scram"],
        security_enabled => true,
        users => [#{username => ~"alice", password => ~"aWe11KeptSecret"}],
        sources => [
            #{
                usernames => [~"alice"],
                authmethod => ~"wamp-scram",
                cidr => ~"0.0.0.0/0"
            }
        ]
    }),
    #{level := Primary} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, all),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{pid => self()}}),
    try
        {#challenge{}, St} = scram_hello(Uri, ~"alice", #{}),
        Proof = base64:encode(crypto:strong_rand_bytes(32)),
        Authenticate = bondy_wamp_message:authenticate(Proof, #{}),
        ?assertMatch(
            {stop, ?WAMP_AUTHENTICATION_FAILED, [_], _},
            bondy_wamp_protocol:handle_inbound(
                bondy_wamp_encoding:encode(Authenticate, erl), St
            )
        ),
        receive
            {authentication_failed, Report, #{realm := Realm}} ->
                ?assertEqual(Uri, Realm),
                ?assertEqual(
                    #{
                        description => "WAMP authentication failed",
                        reason => invalid_nonce,
                        authid => ~"alice",
                        authmethod => ~"wamp-scram",
                        authmethods => [~"wamp-scram"]
                    },
                    Report
                )
        after 1000 ->
            ct:fail(no_authentication_failure_log)
        end
    after
        ok = logger:remove_handler(?MODULE),
        ok = logger:set_primary_config(level, Primary)
    end.

wrong_proof(St) ->
    Authenticate = bondy_wamp_message:authenticate(
        base64:encode(crypto:strong_rand_bytes(32)), #{}
    ),
    bondy_wamp_protocol:handle_inbound(
        bondy_wamp_encoding:encode(Authenticate, erl), St
    ).

%% -----------------------------------------------------------------------------
%% An invalid URI in a message that has no request id
%% -----------------------------------------------------------------------------

%% HELLO, ABORT and GOODBYE carry a URI and no request id, and the decoder
%% reports none for ERROR, so no ERROR can answer them. Each frame goes to a
%% new connection that has no session and must get ABORT
%% `wamp.error.protocol_violation`. The JSON frames carry URIs that are not
%% valid; the CBOR and MessagePack frames carry a realm that is not UTF-8.
an_invalid_uri_without_a_request_id_is_an_abort(_Config) ->
    lists:foreach(
        fun(Frame) ->
            {ok, St} = bondy_wamp_protocol:init(
                {ws, text, json}, {{127, 0, 0, 1}, 5000}, #{}
            ),
            ?assertMatch(
                {stop, ?WAMP_PROTOCOL_VIOLATION, [_], _},
                bondy_wamp_protocol:handle_inbound(Frame, St),
                Frame
            )
        end,
        [
            ~"[1,\"\",{\"roles\":{\"caller\":{}}}]",
            ~"[1,\"a..b\",{\"roles\":{\"caller\":{}}}]",
            ~"[1,\"a b\",{\"roles\":{\"caller\":{}}}]",
            ~"[3,{},\"a b\"]",
            ~"[6,{},\"a b\"]",
            ~"[8,68,1,{},\"a b\"]"
        ]
    ),
    %% A realm that is not UTF-8, which CBOR and MessagePack carry as a byte
    %% string. The ABORT must not send those bytes back.
    Hello = [1, <<255, 254>>, #{~"roles" => #{~"caller" => #{}}}],
    lists:foreach(
        fun({Subprotocol, Frame}) ->
            {ok, St} = bondy_wamp_protocol:init(
                Subprotocol, {{127, 0, 0, 1}, 5000}, #{}
            ),
            {stop, ?WAMP_PROTOCOL_VIOLATION, [Abort], _} =
                bondy_wamp_protocol:handle_inbound(Frame, St),
            ?assertEqual(
                {Subprotocol, nomatch},
                {
                    Subprotocol,
                    binary:match(iolist_to_binary(Abort), <<255, 254>>)
                }
            )
        end,
        [
            {{ws, binary, cbor}, iolist_to_binary(bondy_cbor:encode(Hello))},
            {
                {ws, binary, msgpack},
                iolist_to_binary(bondy_msgpack:encode(Hello))
            }
        ]
    ),
    %% A request with such a URI has an id, so it gets an ERROR.
    {ok, CallSt} = bondy_wamp_protocol:init(
        {ws, binary, cbor}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    Call = iolist_to_binary(bondy_cbor:encode([48, 7, #{}, <<255, 254>>])),
    {reply, [Reply], _} = bondy_wamp_protocol:handle_inbound(Call, CallSt),
    ?assertMatch(
        {
            [
                #error{
                    request_type = ?CALL,
                    request_id = 7,
                    error_uri = ?WAMP_INVALID_URI
                }
            ],
            <<>>
        },
        bondy_wamp_encoding:decode({ws, binary, cbor}, iolist_to_binary(Reply))
    ).

%% -----------------------------------------------------------------------------
%% A client may not send a message that only a router sends
%% -----------------------------------------------------------------------------

%% Each message goes to a new established session, since the ABORT ends it.
a_router_only_message_is_a_protocol_violation(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.router_only",
    _ = bondy_realm:create(#{
        uri => Uri,
        description => ~"router-only message test realm",
        authmethods => [?WAMP_ANON_AUTH],
        security_enabled => true,
        sources => [
            #{
                usernames => [~"anonymous"],
                authmethod => ?WAMP_ANON_AUTH,
                cidr => ~"0.0.0.0/0"
            }
        ]
    }),
    Hello = bondy_wamp_message:hello(Uri, #{
        roles => #{caller => #{}, callee => #{}, subscriber => #{}},
        authmethods => [?WAMP_ANON_AUTH]
    }),
    Messages = [
        bondy_wamp_message:welcome(1, #{
            realm => Uri,
            authid => ~"x",
            authrole => ~"x",
            authmethod => ?WAMP_ANON_AUTH,
            authprovider => ~"x",
            roles => #{dealer => #{}}
        }),
        bondy_wamp_message:challenge(~"ticket", #{}),
        bondy_wamp_message:published(1, 2),
        bondy_wamp_message:subscribed(1, 2),
        bondy_wamp_message:unsubscribed(1),
        bondy_wamp_message:event(1, 2, #{}),
        bondy_wamp_message:result(1, #{}),
        bondy_wamp_message:registered(1, 2),
        bondy_wamp_message:unregistered(1),
        bondy_wamp_message:invocation(1, 2, #{}),
        bondy_wamp_message:interrupt(1, #{})
    ],
    Outcomes = [
        {element(1, M), router_only_outcome(Hello, M)}
     || M <- Messages
    ],
    ?assertEqual(
        [{Type, protocol_violation} || {Type, _} <- Outcomes], Outcomes
    ).

router_only_outcome(Hello, M) ->
    {ok, St0} = bondy_wamp_protocol:init(
        {raw, binary, erl}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    {reply, [_Welcome], St1} = bondy_wamp_protocol:handle_inbound(
        bondy_wamp_encoding:encode(Hello, erl), St0
    ),
    try
        bondy_wamp_protocol:handle_inbound(
            bondy_wamp_encoding:encode(M, erl), St1
        )
    of
        {stop, ?WAMP_PROTOCOL_VIOLATION, [_], _} -> protocol_violation;
        Other -> Other
    catch
        Class:Reason -> {Class, Reason}
    end.

%% -----------------------------------------------------------------------------
%% A RawSocket frame header with a reserved bit set
%% -----------------------------------------------------------------------------

%% After the handshake, a frame header whose five high bits are not zero gets
%% the error octets for "use of reserved bits" and the router closes the
%% connection. Covers every value of the five bits, on the TCP listener, with a
%% header only and with a header followed by more bytes.
a_rawsocket_frame_with_a_reserved_bit_closes_the_connection(_Config) ->
    Port = ranch:get_port(wamp_tcp),
    lists:foreach(
        fun({Reserved, Tail}) ->
            {ok, Sock} = gen_tcp:connect(
                {127, 0, 0, 1}, Port, [binary, {active, false}], 5000
            ),
            ok = gen_tcp:send(Sock, <<16#7F, 15:4, 1:4, 0:8, 0:8>>),
            {ok, <<16#7F, _:4, 1:4, 0:8, 0:8>>} = gen_tcp:recv(Sock, 4, 5000),
            ok = gen_tcp:send(Sock, <<Reserved:5, 0:3, 2:24, Tail/binary>>),
            ?assertEqual(
                {Reserved, {ok, <<16#7F, 3:4, 0:20>>}},
                {Reserved, gen_tcp:recv(Sock, 4, 5000)}
            ),
            ?assertEqual(
                {Reserved, {error, closed}},
                {Reserved, gen_tcp:recv(Sock, 1, 5000)}
            ),
            ok = gen_tcp:close(Sock)
        end,
        [{R, Tail} || R <- lists:seq(1, 31), Tail <- [<<>>, ~"[]", ~"[]xyz"]]
    ).

%% A frame of a reserved type (3 to 7) is treated as a reserved bit: the error
%% octets for "use of reserved bits", then the connection closes. Covers every
%% reserved type, on the TCP listener, with the frame's payload alone and with
%% a valid PING after it, which the router must not answer.
a_rawsocket_frame_of_a_reserved_type_closes_the_connection(_Config) ->
    Port = ranch:get_port(wamp_tcp),
    Ping = <<0:5, 1:3, 4:24, "ping">>,
    lists:foreach(
        fun({Type, Tail}) ->
            {ok, Sock} = gen_tcp:connect(
                {127, 0, 0, 1}, Port, [binary, {active, false}], 5000
            ),
            ok = gen_tcp:send(Sock, <<16#7F, 15:4, 1:4, 0:8, 0:8>>),
            {ok, <<16#7F, _:4, 1:4, 0:8, 0:8>>} = gen_tcp:recv(Sock, 4, 5000),
            ok = gen_tcp:send(Sock, <<0:5, Type:3, 2:24, "[]", Tail/binary>>),
            ?assertEqual(
                {Type, {ok, <<16#7F, 3:4, 0:20>>}},
                {Type, gen_tcp:recv(Sock, 4, 5000)}
            ),
            ?assertEqual(
                {Type, {error, closed}},
                {Type, gen_tcp:recv(Sock, 1, 5000)}
            ),
            ok = gen_tcp:close(Sock)
        end,
        [{T, Tail} || T <- lists:seq(3, 7), Tail <- [<<>>, Ping]]
    ).

%% -----------------------------------------------------------------------------
%% SUBSCRIBED before the first EVENT, REGISTERED before the first INVOCATION
%% -----------------------------------------------------------------------------

%% A client on a TCP connection subscribes and unsubscribes 500 times while
%% four sessions publish to the topic without pause, then registers and
%% unregisters 500 times while four sessions call the procedure without pause.
%% On the wire, no EVENT of a subscription is ahead of its SUBSCRIBED and no
%% INVOCATION of a registration is ahead of its REGISTERED (WAMP section 7.1).
%% A frame that arrives late, for an id already removed, names another id and
%% does not count. WAMP orders nothing after UNSUBSCRIBED, so an EVENT already
%% in flight can arrive after it, even during the registration round. The client answers every INVOCATION and each caller waits for the
%% outcome of its call, so the case leaves no call pending in the node. The
%% case can pass by chance on code that has the race; it never fails on code
%% that does not.
an_acknowledgement_precedes_what_it_announces(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.ack_order",
    Topic = ~"com.example.ack_order.topic",
    Procedure = ~"com.example.ack_order.procedure",
    _ = bondy_realm:create(#{
        uri => Realm,
        description => ~"acknowledgement order test realm",
        security_enabled => false
    }),
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1},
        ranch:get_port(wamp_tcp),
        [binary, {active, false}],
        5000
    ),
    ok = gen_tcp:send(Sock, <<16#7F, 15:4, 1:4, 0:8, 0:8>>),
    {ok, <<16#7F, _:4, 1:4, 0:8, 0:8>>} = gen_tcp:recv(Sock, 4, 5000),
    ok = send_frame(Sock, [
        1,
        Realm,
        #{~"roles" => #{~"subscriber" => #{}, ~"callee" => #{}}}
    ]),
    [2 | _] = recv_frame(Sock),

    Test = self(),
    Busy = fun(Make, Forward) ->
        Pids = [
            spawn_link(fun() ->
                Ctxt = busy_context(Realm),
                Test ! started,
                forward_until_stopped(Make, Forward, Ctxt, 1)
            end)
         || _ <- lists:seq(1, 4)
        ],
        lists:foreach(
            fun(_) ->
                receive
                    started -> ok
                after 5000 -> ct:fail(no_busy_session)
                end
            end,
            Pids
        ),
        Pids
    end,
    Stop = fun(Pids) -> lists:foreach(fun(Pid) -> Pid ! stop end, Pids) end,

    Publishers = Busy(
        fun(N) -> bondy_wamp_message:publish(N, #{}, Topic) end,
        fun bondy_broker:forward/2
    ),
    EarlyEvents = lists:sum([
        early(Sock, 32, 33, 36, 34, 35, Topic, N)
     || N <- lists:seq(1, 1000, 2)
    ]),
    Stop(Publishers),

    Callers = Busy(
        fun(N) -> bondy_wamp_message:call(N, #{}, Procedure) end,
        fun bondy_dealer:forward/2
    ),
    EarlyInvocations = lists:sum([
        early(Sock, 64, 65, 68, 66, 67, Procedure, N)
     || N <- lists:seq(1001, 2000, 2)
    ]),
    Stop(Callers),
    ok = gen_tcp:close(Sock),
    ?assertEqual({0, 0}, {EarlyEvents, EarlyInvocations}).

%% -----------------------------------------------------------------------------
%% A progressive YIELD for a call that did not ask for progressive results
%% -----------------------------------------------------------------------------

%% WAMP: a protocol violation, which ends the session with ABORT. A callee on
%% a TCP connection registers a procedure and answers a call that did not set
%% `receive_progress` with a YIELD that sets `progress`. It reads ABORT
%% `wamp.error.protocol_violation`, not GOODBYE, and then finds the connection
%% closed. The caller gets an ERROR for its call. Caller and callee are on
%% this node.
an_unrequested_progressive_yield_is_an_abort(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.unrequested_progress",
    Procedure = ~"com.example.unrequested_progress.procedure",
    _ = bondy_realm:create(#{
        uri => Realm,
        description => ~"unrequested progressive result test realm",
        security_enabled => false
    }),
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1},
        ranch:get_port(wamp_tcp),
        [binary, {active, false}],
        5000
    ),
    ok = gen_tcp:send(Sock, <<16#7F, 15:4, 1:4, 0:8, 0:8>>),
    {ok, <<16#7F, _:4, 1:4, 0:8, 0:8>>} = gen_tcp:recv(Sock, 4, 5000),
    ok = send_frame(Sock, [
        1,
        Realm,
        #{
            ~"roles" => #{
                ~"callee" => #{
                    ~"features" => #{
                        ~"progressive_call_results" => true,
                        ~"call_canceling" => true
                    }
                }
            }
        }
    ]),
    [2 | _] = recv_frame(Sock),
    ok = send_frame(Sock, [64, 1, #{}, Procedure]),
    [65, 1, _RegistrationId] = recv_frame(Sock),

    Caller = busy_context(Realm),
    ok = bondy_dealer:forward(
        bondy_wamp_message:call(1, #{}, Procedure), Caller
    ),
    [68, InvocationId, _, Details] = recv_frame(Sock),
    ?assertEqual(error, maps:find(~"receive_progress", Details)),

    ok = send_frame(Sock, [70, InvocationId, #{~"progress" => true}, [1]]),
    ?assertMatch([3, #{}, ~"wamp.error.protocol_violation"], recv_frame(Sock)),
    ?assertEqual({error, closed}, gen_tcp:recv(Sock, 1, 5000)),
    receive
        {'$bondy_request', _, _, #error{request_type = ?CALL, request_id = 1}} ->
            ok;
        {'$bondy_request', _, _, #result{}} ->
            ct:fail(caller_got_a_result)
    after 5000 -> ct:fail(caller_not_answered)
    end.

%% Sends the request `[Request, N, {}, Uri]`, counts the frames of type
%% `Routed` that name the new id and are ahead of its acknowledgement, and
%% removes the subscription or registration with request `N + 1`.
early(Sock, Request, Ack, Routed, Undo, Undone, Uri, N) ->
    ok = send_frame(Sock, [Request, N, #{}, Uri]),
    {Id, Before} = frames_until_ack(Sock, Ack, Routed, N, []),
    ok = send_frame(Sock, [Undo, N + 1, Id]),
    ok = frames_until(Sock, [Undone, N + 1]),
    length([X || X <- Before, X =:= Id]).

frames_until_ack(Sock, Ack, Routed, N, Before) ->
    case recv_frame(Sock) of
        [Ack, N, Id] ->
            {Id, Before};
        [Routed, Request, Id | _] when Routed =:= 68 ->
            %% INVOCATION: [68, Request, Registration, Details]
            ok = send_frame(Sock, [70, Request, #{}]),
            frames_until_ack(Sock, Ack, Routed, N, [Id | Before]);
        [Routed, Id | _] when Routed =:= 36 ->
            %% EVENT: [36, Subscription, Publication, Details]
            frames_until_ack(Sock, Ack, Routed, N, [Id | Before]);
        [36 | _] ->
            %% A late EVENT of the subscription round, in flight when its
            %% UNSUBSCRIBED was sent. It cannot name a registration.
            frames_until_ack(Sock, Ack, Routed, N, Before);
        [Other | _] when Other =:= 69; Other =:= 8 ->
            %% An INTERRUPT or an ERROR for an invocation already removed.
            frames_until_ack(Sock, Ack, Routed, N, Before)
    end.

frames_until(Sock, Frame) ->
    case recv_frame(Sock) of
        Frame ->
            ok;
        [68, Request | _] ->
            ok = send_frame(Sock, [70, Request, #{}]),
            frames_until(Sock, Frame);
        [_ | _] ->
            frames_until(Sock, Frame)
    end.

send_frame(Sock, Message) ->
    send_raw(Sock, json:encode(Message)).

recv_frame(Sock) ->
    json:decode(recv_raw(Sock)).

%% The context of a session whose transport is the calling process.
busy_context(Realm) ->
    Session0 = bondy_session:new(Realm, #{
        peer => {{127, 0, 0, 1}, 10994},
        authid => anonymous,
        authmethod => ?WAMP_ANON_AUTH,
        is_anonymous => true,
        security_enabled => false,
        authroles => [~"anonymous"],
        roles => #{publisher => #{}, caller => #{}}
    }),
    {ok, Session} = bondy_session:store(Session0),
    bondy_context:new(
        bondy_session:peer(Session), {ws, text, json}, #{session => Session}
    ).

%% Forwards one message after another. After a CALL it waits for the RESULT
%% or the ERROR before the next, so it has one call pending at most.
forward_until_stopped(Make, Forward, Ctxt, N) ->
    receive
        stop -> ok
    after 0 ->
        M = Make(N),
        ok = Forward(M, Ctxt),
        case M of
            #call{} ->
                receive
                    {'$bondy_request', _, _, #result{}} -> ok;
                    {'$bondy_request', _, _, #error{}} -> ok
                after 5000 -> exit(call_not_answered)
                end;
            #publish{} ->
                ok
        end,
        forward_until_stopped(Make, Forward, Ctxt, N + 1)
    end.

%% -----------------------------------------------------------------------------
%% A client may send ERROR only for an INVOCATION
%% -----------------------------------------------------------------------------

%% WAMP defines no ERROR for an INTERRUPT, an EVENT or a RESULT, and a client
%% never receives a CALL, SUBSCRIBE or PUBLISH it could answer; a callee answers
%% a `kill` cancel with ERROR for the INVOCATION. Any other ERROR request type
%% is a protocol incompatible message, which the spec ("Protocol Violations")
%% makes an ABORT. Each type gets its own session, since the ABORT ends it.
an_error_for_anything_but_an_invocation_is_a_protocol_violation(_Config) ->
    Uri = ~"com.example.test.wamp_protocol.error_types",
    _ = bondy_realm:create(#{
        uri => Uri,
        description => ~"inbound ERROR request type test realm",
        authmethods => [?WAMP_ANON_AUTH],
        security_enabled => true,
        sources => [
            #{
                usernames => [~"anonymous"],
                authmethod => ?WAMP_ANON_AUTH,
                cidr => ~"0.0.0.0/0"
            }
        ]
    }),
    Hello = bondy_wamp_message:hello(Uri, #{
        roles => #{callee => #{features => #{call_canceling => true}}},
        authmethods => [?WAMP_ANON_AUTH]
    }),
    Outcomes = [
        {Type, error_outcome(Hello, Type)}
     || Type <- [?INTERRUPT, ?EVENT, ?RESULT, ?CALL, ?SUBSCRIBE, ?PUBLISH]
    ],
    ?assertEqual(
        [{Type, protocol_violation} || {Type, _} <- Outcomes], Outcomes
    ).

error_outcome(Hello, Type) ->
    {ok, St0} = bondy_wamp_protocol:init(
        {raw, binary, erl}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    {reply, [Welcome], St1} = bondy_wamp_protocol:handle_inbound(
        bondy_wamp_encoding:encode(Hello, erl), St0
    ),
    {[#welcome{}], <<>>} = bondy_wamp_encoding:decode(
        {raw, binary, erl}, Welcome
    ),
    Error = bondy_wamp_message:error(Type, 1, #{}, ?WAMP_CANCELLED),
    case
        bondy_wamp_protocol:handle_inbound(
            bondy_wamp_encoding:encode(Error, erl), St1
        )
    of
        {stop, ?WAMP_PROTOCOL_VIOLATION, [_], _} -> protocol_violation;
        Other -> Other
    end.

%% -----------------------------------------------------------------------------
%% bondy_wamp_tcp_connection_handler: format_status
%% -----------------------------------------------------------------------------

%% `sys:get_status/1` on an established RawSocket connection shows the
%% handler's state with only its protocol state replaced, by
%% `bondy_wamp_protocol:format_status/1`.
tcp_handler_status_redacts_the_protocol_state(_Config) ->
    Realm = bondy_realm:create(~"com.example.test.wamp_protocol.status"),
    ok = bondy_realm:disable_security(Realm),
    Port = ranch:get_port(wamp_tcp),
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1}, Port, [binary, {active, false}], 5000
    ),
    try
        ok = gen_tcp:send(Sock, <<16#7F, 15:4, 1:4, 0:8, 0:8>>),
        {ok, <<16#7F, _:4, 1:4, 0:8, 0:8>>} = gen_tcp:recv(Sock, 4, 5000),
        Hello = iolist_to_binary(
            json:encode([
                1, bondy_realm:uri(Realm), #{roles => #{caller => #{}}}
            ])
        ),
        ok = gen_tcp:send(
            Sock, <<0:5, 0:3, (byte_size(Hello)):24, Hello/binary>>
        ),
        {ok, <<0:5, 0:3, Len:24>>} = gen_tcp:recv(Sock, 4, 5000),
        {ok, WelcomeBin} = gen_tcp:recv(Sock, Len, 5000),
        ?assertMatch([2, _, #{}], json:decode(WelcomeBin)),
        Checked = [
            check_redacted_status(Pid)
         || Pid <- ranch:procs(wamp_tcp, connections),
            protocol_state_index(sys:get_state(Pid)) =/= undefined
        ],
        ?assertNotEqual([], Checked)
    after
        gen_tcp:close(Sock)
    end.

%% @private
check_redacted_status(Pid) ->
    Raw = sys:get_state(Pid),
    I = protocol_state_index(Raw),
    {status, Pid, _, [_, _, _, _, Misc]} = sys:get_status(Pid),
    [Shown] = [St || {data, L} <- Misc, {"State", St} <- L],
    Expected = setelement(
        I, Raw, bondy_wamp_protocol:format_status(element(I, Raw))
    ),
    ?assertEqual(Expected, Shown).

%% @private
protocol_state_index(State) ->
    Is = [
        I
     || {I, E} <- lists:enumerate(tuple_to_list(State)),
        is_tuple(E),
        tuple_size(E) > 0,
        element(1, E) =:= wamp_state
    ],
    case Is of
        [I] -> I;
        [] -> undefined
    end.

%% -----------------------------------------------------------------------------
%% bondy_wamp_tcp_connection_handler: a router-initiated close names its reason
%% -----------------------------------------------------------------------------

%% A HELLO for a realm that does not exist makes the router send an ABORT and
%% close the connection. The handler stops with `shutdown' and its `terminate/2'
%% logged `reason => shutdown' — every router-initiated close looked the same,
%% which is how 218 of them in a customer's logs went unexplained. The ABORT's
%% reason URI is in the handler state (`shutdown_reason'); the log line must
%% carry it. The wire half (an ABORT with that URI) is asserted too, so the
%% case cannot pass by logging some other close.
router_abort_close_logs_the_reason(_Config) ->
    #{level := Primary} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, all),
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{pid => self()}}),
    try
        Port = ranch:get_port(wamp_tcp),
        {ok, Sock} = gen_tcp:connect(
            {127, 0, 0, 1}, Port, [binary, {active, false}], 5000
        ),
        %% RawSocket handshake: max length nibble 15, serializer 1 (JSON).
        ok = gen_tcp:send(Sock, <<16#7F, 15:4, 1:4, 0:8, 0:8>>),
        {ok, <<16#7F, _:4, 1:4, 0:8, 0:8>>} = gen_tcp:recv(Sock, 4, 5000),

        Hello = iolist_to_binary(
            json:encode([
                1,
                ~"com.example.no.such.realm",
                #{roles => #{caller => #{}}}
            ])
        ),
        ok = gen_tcp:send(
            Sock, <<0:5, 0:3, (byte_size(Hello)):24, Hello/binary>>
        ),
        {ok, <<0:5, 0:3, Len:24>>} = gen_tcp:recv(Sock, 4, 5000),
        {ok, AbortBin} = gen_tcp:recv(Sock, Len, 5000),
        ?assertMatch(
            [3, #{}, ?WAMP_NO_SUCH_REALM], json:decode(AbortBin)
        ),

        receive
            {closed_by_router, Reason} ->
                ?assertEqual(?WAMP_NO_SUCH_REALM, Reason)
        after 5000 ->
            ct:fail(no_close_log_event)
        end,
        ok = gen_tcp:close(Sock)
    after
        ok = logger:remove_handler(?MODULE),
        ok = logger:set_primary_config(level, Primary)
    end.

%% Floats a msgpack publisher and then a CBOR publisher send reach a JSON
%% subscriber as the same numbers, over TCP. The three values are the ones the
%% fixed-point form with 16 decimals broke: `1.0e300` raised in the encoder, and
%% `-1.5e-300` and the smallest denormal were written as `0.0`. The CBOR
%% payload arrives undecoded, so it also covers the tail decoded for a peer of
%% another encoding. Receiving each EVENT shows the subscriber's connection
%% stays up. Not covered: WebSocket and HTTP transports, which encode with the
%% same `bondy_wamp_encoding:encode/2`.
floats_reach_a_json_subscriber_as_sent(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.floats",
    Topic = ~"com.example.floats.topic",
    Floats = [1.0e300, -1.5e-300, 5.0e-324],
    _ = bondy_realm:create(#{
        uri => Realm,
        description => ~"float form test realm",
        security_enabled => false
    }),
    Sub = raw_connect(json),
    ok = send_frame(Sub, [1, Realm, #{~"roles" => #{~"subscriber" => #{}}}]),
    [2 | _] = recv_frame(Sub),
    ok = send_frame(Sub, [32, 1, #{}, Topic]),
    [33, 1, SubscriptionId] = recv_frame(Sub),
    try
        lists:foreach(
            fun(Enc) ->
                Pub = raw_connect(Enc),
                try
                    Hello = bondy_wamp_message:hello(Realm, #{
                        roles => #{publisher => #{}},
                        authmethods => [?WAMP_ANON_AUTH]
                    }),
                    ok = send_raw(
                        Pub, bondy_wamp_encoding:encode(Hello, Enc)
                    ),
                    {[#welcome{}], <<>>} = bondy_wamp_encoding:decode(
                        {raw, binary, Enc}, recv_raw(Pub)
                    ),
                    ok = send_raw(
                        Pub, raw_encode([16, 1, #{}, Topic, Floats], Enc)
                    ),
                    ?assertMatch(
                        [36, SubscriptionId, _, _, Floats],
                        recv_frame(Sub),
                        Enc
                    )
                after
                    ok = gen_tcp:close(Pub)
                end
            end,
            [msgpack, cbor]
        )
    after
        ok = gen_tcp:close(Sub)
    end.

%% A JSON PUBLISH whose options carry `ppt_scheme` and whose payload is
%% `[1, 2]` stops the publisher's connection with the decoding error's ABORT,
%% and a msgpack subscriber to the topic receives nothing. A later passthru
%% PUBLISH with one binary argument reaches that subscriber, so its connection
%% stayed up. Before the check, the PUBLISH decoded, and the EVENT's encode
%% for the msgpack subscriber raised and closed the subscriber's connection.
a_ppt_publish_that_breaks_the_rule_stops_only_its_publisher(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.ppt",
    Topic = ~"com.example.ppt.topic",
    Ppt = #{~"ppt_scheme" => ~"x"},
    _ = bondy_realm:create(#{
        uri => Realm,
        description => ~"ppt ingress test realm",
        security_enabled => false
    }),
    Sub = raw_connect(msgpack),
    SendSub = fun(L) -> ok = send_raw(Sub, raw_encode(L, msgpack)) end,
    RecvSub = fun() ->
        {[M], <<>>} = bondy_wamp_encoding:decode(
            {raw, binary, msgpack}, recv_raw(Sub)
        ),
        M
    end,
    Publisher = fun() ->
        Pub = raw_connect(json),
        ok = send_frame(Pub, [1, Realm, #{~"roles" => #{~"publisher" => #{}}}]),
        [2 | _] = recv_frame(Pub),
        Pub
    end,
    try
        SendSub([1, Realm, #{~"roles" => #{~"subscriber" => #{}}}]),
        #welcome{} = RecvSub(),
        SendSub([32, 1, #{}, Topic]),
        #subscribed{subscription_id = SubscriptionId} = RecvSub(),
        Bad = Publisher(),
        ok = send_frame(Bad, [16, 1, Ppt, Topic, [1, 2]]),
        ?assertMatch(
            [3, _, ~"wamp.error.protocol_violation"], recv_frame(Bad)
        ),
        ?assertEqual({error, closed}, gen_tcp:recv(Bad, 0, 5000)),
        ?assertEqual({error, timeout}, gen_tcp:recv(Sub, 0, 500)),
        Good = Publisher(),
        try
            ok = send_frame(Good, [16, 2, Ppt, Topic, [~"opaque"]]),
            ?assertMatch(
                #event{
                    subscription_id = SubscriptionId,
                    details = #{ppt_scheme := ~"x"},
                    args = [~"opaque"]
                },
                RecvSub()
            )
        after
            ok = gen_tcp:close(Good)
        end
    after
        ok = gen_tcp:close(Sub)
    end.

%% A JSON caller sends a progressive-input CALL to a msgpack callee: chunk 1
%% carries `ppt_scheme` and one binary argument, chunk 2 carries neither
%% `ppt_scheme` nor a passthru payload (`[1, 2]`). The callee receives chunk 2
%% as `[1, 2]` without `ppt_scheme`: each chunk's INVOCATION takes its PPT
%% attributes from its own CALL. Before, chunk 2's INVOCATION reused chunk 1's
%% details, so it carried `ppt_scheme`, its encode for the callee raised, and
%% the callee's connection closed.
a_later_input_chunk_carries_its_own_ppt_attributes(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.ppt_chunks",
    Proc = ~"com.example.ppt.chunks",
    %% The dealer also requires `call_canceling` of a progressive callee.
    Progressive = #{
        ~"features" => #{
            ~"progressive_call_invocations" => true, ~"call_canceling" => true
        }
    },
    _ = bondy_realm:create(#{
        uri => Realm,
        description => ~"ppt chunk test realm",
        security_enabled => false
    }),
    %% The feature is global to the node and off by default; the case puts
    %% back what it found.
    Key = [wamp, dealer, features, progressive_call_invocations],
    Found = bondy_config:get(Key, false),
    ok = bondy_config:set(Key, true),
    Callee = raw_connect(msgpack),
    SendCallee = fun(L) -> ok = send_raw(Callee, raw_encode(L, msgpack)) end,
    RecvCallee = fun() ->
        {[M], <<>>} = bondy_wamp_encoding:decode(
            {raw, binary, msgpack}, recv_raw(Callee)
        ),
        M
    end,
    Caller = raw_connect(json),
    try
        SendCallee([1, Realm, #{~"roles" => #{~"callee" => Progressive}}]),
        #welcome{} = RecvCallee(),
        SendCallee([64, 1, #{}, Proc]),
        #registered{} = RecvCallee(),
        ok = send_frame(
            Caller, [1, Realm, #{~"roles" => #{~"caller" => Progressive}}]
        ),
        [2 | _] = recv_frame(Caller),
        ok = send_frame(Caller, [
            48,
            1,
            #{~"progress" => true, ~"ppt_scheme" => ~"x"},
            Proc,
            [~"opaque"]
        ]),
        ?assertMatch(
            #invocation{
                details = #{ppt_scheme := ~"x"}, args = [~"opaque"]
            },
            RecvCallee()
        ),
        ok = send_frame(Caller, [48, 1, #{~"progress" => true}, Proc, [1, 2]]),
        #invocation{details = Details, args = Args} = RecvCallee(),
        ?assertEqual([1, 2], Args),
        ?assertEqual([], maps:keys(maps:with(?WAMP_PPT_ATTRS, Details)))
    after
        ok = gen_tcp:close(Caller),
        ok = gen_tcp:close(Callee),
        ok = bondy_config:set(Key, Found)
    end.

%% A JSON publisher sends an integer outside 64 bits, which a msgpack
%% subscriber cannot receive (a msgpack format limit). The EVENT is dropped for
%% that subscriber alone and counted with `reason="unencodable"`, a JSON
%% subscriber receives it, and a later EVENT reaches the msgpack subscriber, so
%% its connection stayed up. Before, the encode raised in the subscriber's
%% connection process and closed it. The payload reaches the msgpack
%% subscriber's encode as a JSON partial, decoded for it.
an_event_a_subscriber_cannot_receive_is_dropped_for_it_alone(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.unencodable_event",
    Topic = ~"com.example.unencodable.topic",
    Big = 1 bsl 64,
    ok = test_realm(Realm),
    Subscriber = #{~"subscriber" => #{}},
    MsgpackSub = raw_session(Realm, Subscriber, msgpack),
    JsonSub = raw_session(Realm, Subscriber, json),
    Pub = raw_session(Realm, #{~"publisher" => #{}}, json),
    ok = attach_dropped(),
    try
        ok = send_list(MsgpackSub, [32, 1, #{}, Topic], msgpack),
        #subscribed{subscription_id = SubId} = recv_message(
            MsgpackSub, msgpack
        ),
        ok = send_frame(JsonSub, [32, 1, #{}, Topic]),
        [33, 1, _] = recv_frame(JsonSub),
        ok = send_frame(Pub, [16, 1, #{}, Topic, [Big]]),
        ?assertMatch([36, _, _, _, [Big]], recv_frame(JsonSub)),
        ok = await_dropped(unencodable, event),
        ?assertEqual({error, timeout}, gen_tcp:recv(MsgpackSub, 0, 500)),
        ok = send_frame(Pub, [16, 2, #{}, Topic, [1]]),
        ?assertMatch(
            #event{subscription_id = SubId, args = [1]},
            recv_message(MsgpackSub, msgpack)
        ),
        ok = assert_no_more_drops()
    after
        ok = detach_dropped(),
        ok = gen_tcp:close(Pub),
        ok = gen_tcp:close(JsonSub),
        ok = gen_tcp:close(MsgpackSub)
    end.

%% An `erl` caller passes a pid, which a JSON callee cannot receive. The caller
%% gets ERROR `wamp.error.invalid_payload` for its CALL, the drop is counted
%% with `reason="unencodable"`, and the callee receives nothing, then serves a
%% later CALL, so its connection stayed up. Before, the encode raised in the
%% callee's connection process and closed it.
an_invocation_a_callee_cannot_receive_is_answered_with_an_error(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.unencodable_invocation",
    Proc = ~"com.example.unencodable.invocation",
    ok = test_realm(Realm),
    Callee = raw_session(Realm, #{~"callee" => #{}}, json),
    Caller = raw_session(Realm, #{~"caller" => #{}}, erl),
    ok = attach_dropped(),
    try
        ok = send_frame(Callee, [64, 1, #{}, Proc]),
        [65, 1, _] = recv_frame(Callee),
        ok = send_list(Caller, [48, 1, #{}, Proc, [self()]], erl),
        ?assertMatch(
            #error{
                request_type = ?CALL,
                request_id = 1,
                error_uri = ?WAMP_INVALID_PAYLOAD
            },
            recv_message(Caller, erl)
        ),
        ok = await_dropped(unencodable, invocation),
        ?assertEqual({error, timeout}, gen_tcp:recv(Callee, 0, 500)),
        ok = send_list(Caller, [48, 2, #{}, Proc, [1]], erl),
        [68, InvocationId, _, _, [1]] = recv_frame(Callee),
        ok = send_frame(Callee, [70, InvocationId, #{}, [2]]),
        ?assertMatch(
            #result{request_id = 2, args = [2]}, recv_message(Caller, erl)
        ),
        ok = assert_no_more_drops()
    after
        ok = detach_dropped(),
        ok = gen_tcp:close(Caller),
        ok = gen_tcp:close(Callee)
    end.

%% An `erl` callee answers with a ref, which a JSON caller cannot receive: in a
%% final YIELD, in an ERROR, and in a progressive YIELD after a chunk the
%% caller received. Each time the caller gets ERROR `wamp.error.invalid_payload`
%% for its CALL instead, and the drop is counted with `reason="unencodable"`
%% and the message type. After the refused chunk the callee is interrupted and
%% the caller receives nothing more for that call: the next frame it receives
%% answers a later CALL, so its connection stayed up. Before, each encode
%% raised in the caller's connection process and closed it.
a_reply_a_caller_cannot_receive_is_replaced_by_an_error(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.unencodable_reply",
    Proc = ~"com.example.unencodable.reply",
    %% The dealer asks a callee for progress only if it can interrupt it.
    Progressive = #{
        ~"features" => #{
            ~"progressive_call_results" => true, ~"call_canceling" => true
        }
    },
    ok = test_realm(Realm),
    Callee = raw_session(Realm, #{~"callee" => Progressive}, erl),
    Caller = raw_session(Realm, #{~"caller" => Progressive}, json),
    Invoke = fun(ReqId, Options) ->
        ok = send_frame(Caller, [48, ReqId, Options, Proc, []]),
        #invocation{request_id = InvocationId} = recv_message(Callee, erl),
        InvocationId
    end,
    Refused = fun(ReqId) ->
        ?assertMatch(
            [8, 48, ReqId, _, ~"wamp.error.invalid_payload" | _],
            recv_frame(Caller)
        )
    end,
    ok = attach_dropped(),
    try
        ok = send_list(Callee, [64, 1, #{}, Proc], erl),
        #registered{} = recv_message(Callee, erl),
        I1 = Invoke(1, #{}),
        ok = send_list(Callee, [70, I1, #{}, [make_ref()]], erl),
        Refused(1),
        ok = await_dropped(unencodable, result),
        I2 = Invoke(2, #{}),
        ok = send_list(
            Callee, [8, 68, I2, #{}, ~"com.example.error", [make_ref()]], erl
        ),
        Refused(2),
        ok = await_dropped(unencodable, error),
        I3 = Invoke(3, #{~"receive_progress" => true}),
        ok = send_list(Callee, [70, I3, #{~"progress" => true}, [1]], erl),
        ?assertMatch([50, 3, #{~"progress" := true}, [1]], recv_frame(Caller)),
        ok = send_list(
            Callee, [70, I3, #{~"progress" => true}, [make_ref()]], erl
        ),
        Refused(3),
        ok = await_dropped(unencodable, result),
        ?assertMatch(#interrupt{request_id = I3}, recv_message(Callee, erl)),
        ok = send_list(Callee, [70, I3, #{}, [3]], erl),
        I4 = Invoke(4, #{}),
        ok = send_list(Callee, [70, I4, #{}, [4]], erl),
        ?assertMatch([50, 4, _, [4]], recv_frame(Caller)),
        ok = assert_no_more_drops()
    after
        ok = detach_dropped(),
        ok = gen_tcp:close(Caller),
        ok = gen_tcp:close(Callee)
    end.

%% A message larger than its receiver's rawsocket maximum length is refused as
%% an EVENT, an INVOCATION, a final RESULT and a call ERROR, and each refusal
%% is counted with `reason="payload_size_exceeded"` and the message type.
%% Before, only the EVENT was counted. Each receiver announces a maximum of
%% 1 KiB and each sender 16 MiB (Bondy applies a client's maximum to what it
%% sends too); each refused payload is 2 KiB.
a_size_refusal_is_counted_for_every_message_type(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.size_refusal",
    Topic = ~"com.example.size.topic",
    ToSmall = ~"com.example.size.to_small_callee",
    FromBig = ~"com.example.size.from_big_callee",
    Big = binary:copy(~"a", 2048),
    ok = test_realm(Realm),
    SmallCallee = raw_session(
        Realm, #{~"callee" => #{}, ~"subscriber" => #{}}, json, 1
    ),
    BigCaller = raw_session(
        Realm, #{~"caller" => #{}, ~"publisher" => #{}}, json
    ),
    BigCallee = raw_session(Realm, #{~"callee" => #{}}, json),
    SmallCaller = raw_session(Realm, #{~"caller" => #{}}, json, 1),
    SizeExceeded = fun(Sock, ReqId) ->
        ?assertMatch(
            [8, 48, ReqId, _, ~"wamp.error.payload_size_exceeded" | _],
            recv_frame(Sock)
        )
    end,
    ok = attach_dropped(),
    try
        ok = send_frame(SmallCallee, [64, 1, #{}, ToSmall]),
        [65, 1, _] = recv_frame(SmallCallee),
        ok = send_frame(SmallCallee, [32, 2, #{}, Topic]),
        [33, 2, _] = recv_frame(SmallCallee),
        ok = send_frame(BigCallee, [64, 1, #{}, FromBig]),
        [65, 1, _] = recv_frame(BigCallee),
        ok = send_frame(BigCaller, [16, 1, #{}, Topic, [Big]]),
        ok = await_dropped(payload_size_exceeded, event),
        ok = send_frame(BigCaller, [48, 1, #{}, ToSmall, [Big]]),
        SizeExceeded(BigCaller, 1),
        ok = await_dropped(payload_size_exceeded, invocation),
        ok = send_frame(SmallCaller, [48, 2, #{}, FromBig, []]),
        [68, I2, _, _] = recv_frame(BigCallee),
        ok = send_frame(BigCallee, [70, I2, #{}, [Big]]),
        SizeExceeded(SmallCaller, 2),
        ok = await_dropped(payload_size_exceeded, result),
        ok = send_frame(SmallCaller, [48, 3, #{}, FromBig, []]),
        [68, I3, _, _] = recv_frame(BigCallee),
        ok = send_frame(
            BigCallee, [8, 68, I3, #{}, ~"com.example.error", [Big]]
        ),
        SizeExceeded(SmallCaller, 3),
        ok = await_dropped(payload_size_exceeded, error),
        ok = assert_no_more_drops()
    after
        ok = detach_dropped(),
        _ = [
            ok = gen_tcp:close(S)
         || S <- [SmallCallee, BigCaller, BigCallee, SmallCaller]
        ]
    end.

%% A rawsocket connection to the `wamp_tcp` listener, past the handshake.
raw_connect(Enc) ->
    raw_connect(Enc, 15).

%% As `raw_connect/1`, with a maximum message length of `2 ^ (9 + LenExp)`.
raw_connect(Enc, LenExp) ->
    {ok, Sock} = gen_tcp:connect(
        {127, 0, 0, 1},
        ranch:get_port(wamp_tcp),
        [binary, {active, false}],
        5000
    ),
    Serializer = rawsocket_serializer(Enc),
    ok = gen_tcp:send(Sock, <<16#7F, LenExp:4, Serializer:4, 0:8, 0:8>>),
    {ok, <<16#7F, _:4, Serializer:4, 0:8, 0:8>>} = gen_tcp:recv(Sock, 4, 5000),
    Sock.

rawsocket_serializer(json) -> 1;
rawsocket_serializer(msgpack) -> 2;
rawsocket_serializer(cbor) -> 3;
%% The slot `bondy_ct` configures for `erl`.
rawsocket_serializer(erl) -> 15.

%% A WAMP message as a plain list, sent unchecked over a rawsocket connection
%% of encoding `Enc`. An `erl` frame is `term_to_binary/1` of the list, so it
%% can carry a pid, which `bondy_wamp_erl`'s encoder would write as a binary.
send_list(Sock, L, json) -> send_frame(Sock, L);
send_list(Sock, L, erl) -> send_raw(Sock, term_to_binary(L));
send_list(Sock, L, Enc) -> send_raw(Sock, raw_encode(L, Enc)).

%% The next WAMP message on a rawsocket connection of encoding `Enc`.
recv_message(Sock, Enc) ->
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {raw, binary, Enc}, recv_raw(Sock)
    ),
    M.

%% A rawsocket session of encoding `Enc` in `Realm` with `Roles`.
raw_session(Realm, Roles, Enc) ->
    raw_session(Realm, Roles, Enc, 15).

raw_session(Realm, Roles, Enc, LenExp) ->
    Sock = raw_connect(Enc, LenExp),
    ok = send_list(Sock, [1, Realm, #{~"roles" => Roles}], Enc),
    #welcome{} = recv_message(Sock, Enc),
    Sock.

%% Sends the case's process `{dropped, Reason, Family}` for each
%% `[bondy, wamp, dropped]` event until `detach_dropped/0`. The suite runs its
%% cases one at a time.
attach_dropped() ->
    Self = self(),
    ok = telemetry:attach(
        {?MODULE, dropped},
        [bondy, wamp, dropped],
        fun(_, _, #{reason := Reason, family := Family}, _) ->
            Self ! {dropped, Reason, Family}
        end,
        undefined
    ).

detach_dropped() ->
    ok = telemetry:detach({?MODULE, dropped}).

%% Sees only drops already delivered: those a connection process emitted before
%% the last frame the case read from it.
assert_no_more_drops() ->
    receive
        {dropped, Reason, Family} -> error({unexpected_drop, Reason, Family})
    after 0 -> ok
    end.

await_dropped(Reason, Family) ->
    receive
        {dropped, Reason, Family} -> ok
    after 5000 -> error({no_drop, Reason, Family})
    end.

%% A realm without security for a case.
test_realm(Realm) ->
    _ = bondy_realm:create(#{
        uri => Realm,
        description => ~"outbound refusal test realm",
        security_enabled => false
    }),
    ok.

send_raw(Sock, IOData) ->
    Bin = iolist_to_binary(IOData),
    gen_tcp:send(Sock, [<<0:5, 0:3, (byte_size(Bin)):24>>, Bin]).

recv_raw(Sock) ->
    {ok, <<0:5, 0:3, Len:24>>} = gen_tcp:recv(Sock, 4, 5000),
    {ok, Bin} = gen_tcp:recv(Sock, Len, 5000),
    Bin.

%% Through the WebSocket listener `bondy_ct` starts on port 18080.
a_batched_offer_falls_through_to_the_next(_Config) ->
    ?assertEqual(
        {upgrade, ~"wamp.2.json"},
        ws_handshake([~"wamp.2.json.batched", ~"wamp.2.json"])
    ).

a_batched_only_offer_is_refused(_Config) ->
    ?assertMatch(
        {response, Status} when Status >= 400,
        ws_handshake([~"wamp.2.json.batched", ~"wamp.2.msgpack.batched"])
    ).

ws_handshake(Offered) ->
    {ok, Conn} = gun:open("127.0.0.1", 18080, #{protocols => [http]}),
    try
        {ok, http} = gun:await_up(Conn, 5000),
        Ref = gun:ws_upgrade(
            Conn, "/ws", [], #{protocols => [{P, gun_ws_h} || P <- Offered]}
        ),
        case gun:await(Conn, Ref, 5000) of
            {upgrade, [~"websocket"], Headers} ->
                {_, Chosen} = lists:keyfind(
                    ~"sec-websocket-protocol", 1, Headers
                ),
                {upgrade, Chosen};
            {response, _IsFin, Status, _Headers} ->
                {response, Status}
        end
    after
        ok = gun:close(Conn)
    end.

%% The admin listener `bondy_ct` starts on port 18081 mounts a WebSocket
%% service next to the admin API. A client held to HTTP/2 opens a WebSocket
%% on it and gets a WELCOME.
%%
%% Not covered: HTTP/2 over TLS on this listener; the listener is plaintext,
%% so the client uses HTTP/2 with prior knowledge.
the_admin_listener_opens_a_session_over_http2(_Config) ->
    Realm = bondy_realm:create(~"com.example.test.wamp_protocol.h2_admin"),
    ok = bondy_realm:disable_security(Realm),
    Conn = h2_open(18081),
    try
        Ws = h2_websocket(Conn),
        ?assertMatch([2, _, #{}], h2_hello(Conn, Ws, Realm))
    after
        ok = gun:close(Conn)
    end.

%% Two WebSockets on one HTTP/2 connection are two sessions: each gets its
%% own session id, and an EVENT published on one reaches the subscription of
%% the other.
%%
%% Not covered: what happens to one session when the other ends. The `gun`
%% client closes the whole connection when a WebSocket on it closes
%% (`gun_http2:tunnel_commands/5`), so this client cannot observe it.
two_sessions_share_one_http2_connection(_Config) ->
    Realm = bondy_realm:create(~"com.example.test.wamp_protocol.h2_shared"),
    ok = bondy_realm:disable_security(Realm),
    Topic = ~"com.example.h2_shared.topic",
    Conn = h2_open(18080),
    try
        Sub = h2_websocket(Conn),
        Pub = h2_websocket(Conn),
        [2, SubSession, #{}] = h2_hello(Conn, Sub, Realm),
        [2, PubSession, #{}] = h2_hello(Conn, Pub, Realm),
        ?assertNotEqual(SubSession, PubSession),

        ok = h2_send(Conn, Sub, [32, 1, #{}, Topic]),
        [33, 1, SubscriptionId] = h2_recv(Conn, Sub),
        ok = h2_send(
            Conn, Pub, [16, 2, #{acknowledge => true}, Topic, [~"hello"]]
        ),
        [17, 2, PublicationId] = h2_recv(Conn, Pub),
        ?assertMatch(
            [36, SubscriptionId, PublicationId, #{}, [~"hello"]],
            h2_recv(Conn, Sub)
        )
    after
        ok = gun:close(Conn)
    end.

%% A plaintext connection held to HTTP/2, once the server's SETTINGS frame
%% has arrived: `gun` opens a WebSocket on HTTP/2 only after it.
h2_open(Port) ->
    {ok, Conn} = gun:open("127.0.0.1", Port, #{
        protocols => [http2],
        http2_opts => #{notify_settings_changed => true}
    }),
    {ok, http2} = gun:await_up(Conn, 5000),
    receive
        {gun_notify, Conn, settings_changed, _} -> Conn
    after 5000 -> ct:fail(no_http2_settings)
    end.

h2_websocket(Conn) ->
    Ref = gun:ws_upgrade(Conn, "/ws", [], #{
        protocols => [{~"wamp.2.json", gun_ws_h}]
    }),
    receive
        {gun_upgrade, Conn, Ref, [~"websocket"], _} -> Ref
    after 5000 -> ct:fail(no_websocket)
    end.

h2_hello(Conn, Ws, Realm) ->
    ok = h2_send(
        Conn,
        Ws,
        [
            1,
            bondy_realm:uri(Realm),
            #{roles => #{publisher => #{}, subscriber => #{}}}
        ]
    ),
    h2_recv(Conn, Ws).

h2_send(Conn, Ws, Message) ->
    gun:ws_send(Conn, Ws, {text, iolist_to_binary(json:encode(Message))}).

h2_recv(Conn, Ws) ->
    receive
        {gun_ws, Conn, Ws, {text, Bin}} -> json:decode(Bin)
    after 5000 -> ct:fail(no_wamp_message)
    end.

%% logger handler callback: forwards the handler's close line and the
%% authentication failure line, and nothing else, to the test process.
log(
    #{msg := {report, #{description := "Connection closed by router"} = R}},
    #{config := #{pid := Pid}}
) ->
    Pid ! {closed_by_router, maps:get(reason, R)},
    ok;
log(
    #{
        msg := {report, #{description := "WAMP authentication failed"} = R},
        meta := Meta
    },
    #{config := #{pid := Pid}}
) ->
    Pid ! {authentication_failed, R, Meta},
    ok;
log(_Event, _Config) ->
    ok.

%% -----------------------------------------------------------------------------
%% A publication's payload, once per subscriber encoding
%% -----------------------------------------------------------------------------

%% A JSON publisher sends a payload in bytes a re-encode would change
%% (whitespace, an escaped character, `1.0e2`). Ten RawSocket subscribers per
%% encoding (json, cbor, msgpack; the broker's form threshold) and one
%% internal subscriber (a pid, no session) receive it. The JSON subscribers
%% receive the publisher's bytes; the cbor and msgpack ones the encode of the
%% decoded EVENT in their encoding; the internal one the PUBLISH's partial.
%% `for_encoding/2` runs once per encoding present (3). Mutation: build the
%% form per subscriber; the count is 30.
%%
%% Not covered here: WebSocket and SSE subscribers (the broker reads the
%% encoding from the session whatever its transport;
%% `a_session_holds_the_encoding_its_peer_negotiated` covers the field for
%% them), and callback subscribers, which receive the original PUBLISH
%% (`MakeEvent(M, _)` in `bondy_broker:do_publish/7`).
a_publication_payload_is_converted_once_per_encoding(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.once_per_encoding",
    Topic = ~"com.example.once.topic",
    ok = test_realm(Realm),
    Roles = #{~"subscriber" => #{}},
    Subs = [
        {Enc, raw_session(Realm, Roles, Enc)}
     || Enc <- [json, cbor, msgpack], _ <- lists:seq(1, 10)
    ],
    Pub = raw_session(Realm, #{~"publisher" => #{}}, json),
    {ok, InternalId} = bondy_broker:subscribe(Realm, #{}, Topic, self()),
    MFA = {bondy_wamp_encoding, for_encoding, 2},
    try
        [ok = subscribe_raw(S, Enc, Topic) || {Enc, S} <- Subs],
        Tail = <<"[ \"\\u00fc\", 1.0e2 ] ]">>,
        Frame = <<"[16,1,{},\"", Topic/binary, "\",", Tail/binary>>,
        _ = erlang:trace_pattern(MFA, true, [call_count]),
        ok = send_raw(Pub, Frame),
        Received = [{Enc, recv_raw(S)} || {Enc, S} <- Subs],
        {call_count, Count} = erlang:trace_info(MFA, call_count),
        ?assertEqual(3, Count),
        [ok = assert_event_bytes(Enc, Bin, Tail) || {Enc, Bin} <- Received],
        receive
            {'$bondy_request', _, _, #event{partial = Partial}} ->
                ?assertEqual({json, Tail}, Partial)
        after 5000 -> ct:fail(no_internal_event)
        end
    after
        _ = erlang:trace_pattern(MFA, false, [call_count]),
        ok = bondy_broker:unsubscribe(InternalId, Realm),
        ok = gen_tcp:close(Pub),
        [ok = gen_tcp:close(S) || {_, S} <- Subs]
    end.

%% An `erl` publisher's payload holds a pid, which json cannot write (erl
%% ingress refuses tuples, a pid passes). Ten JSON RawSocket subscribers and
%% one `erl` subscriber: the `erl` one receives the EVENT, the ten JSON
%% transports refuse it by the one refusal rule (ten drops), and a later
%% publication reaches them, so their connections and the publisher's stayed
%% up. `for_encoding/2` runs once, for json; the single `erl` subscriber is
%% below the threshold and gets none (total 1). Mutation: store nothing on
%% error; the total is 10.
an_unencodable_payload_is_tried_once_per_encoding(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.unencodable_once",
    Topic = ~"com.example.unencodable_once.topic",
    ok = test_realm(Realm),
    Roles = #{~"subscriber" => #{}},
    JsonSubs = [raw_session(Realm, Roles, json) || _ <- lists:seq(1, 10)],
    ErlSub = raw_session(Realm, Roles, erl),
    Pub = raw_session(Realm, #{~"publisher" => #{}}, erl),
    MFA = {bondy_wamp_encoding, for_encoding, 2},
    ok = attach_dropped(),
    try
        [ok = subscribe_raw(S, json, Topic) || S <- JsonSubs],
        ok = subscribe_raw(ErlSub, erl, Topic),
        _ = erlang:trace_pattern(MFA, true, [call_count]),
        ok = send_list(Pub, [16, 1, #{}, Topic, [self()]], erl),
        ?assertMatch(#event{}, recv_message(ErlSub, erl)),
        [ok = await_dropped(unencodable, event) || _ <- JsonSubs],
        {call_count, Count} = erlang:trace_info(MFA, call_count),
        ?assertEqual(1, Count),
        [
            ?assertEqual({error, timeout}, gen_tcp:recv(S, 0, 500))
         || S <- JsonSubs
        ],
        ok = send_list(Pub, [16, 2, #{}, Topic, [1]], erl),
        [?assertMatch([36, _, _, _, [1]], recv_frame(S)) || S <- JsonSubs],
        ok = assert_no_more_drops()
    after
        _ = erlang:trace_pattern(MFA, false, [call_count]),
        ok = detach_dropped(),
        ok = gen_tcp:close(Pub),
        ok = gen_tcp:close(ErlSub),
        [ok = gen_tcp:close(S) || S <- JsonSubs]
    end.

%% The threshold's two sides: an `erl` publisher's map payload reaches nine
%% JSON and ten CBOR RawSocket subscribers. Each receives the bytes a full
%% encode of the decoded EVENT in its encoding writes: the JSON ones through
%% their own conversion, the CBOR ones through the form. `for_encoding/2`
%% runs once, for cbor. Mutations: threshold eleven, the count is 0;
%% threshold nine, 2.
a_payload_is_converted_once_from_ten_subscribers(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.form_threshold",
    Topic = ~"com.example.form_threshold.topic",
    ok = test_realm(Realm),
    Roles = #{~"subscriber" => #{}},
    Subs = [
        {Enc, raw_session(Realm, Roles, Enc)}
     || {Enc, N} <- [{json, 9}, {cbor, 10}], _ <- lists:seq(1, N)
    ],
    Pub = raw_session(Realm, #{~"publisher" => #{}}, erl),
    Payload = #{~"a" => 1, ~"b" => [1.5, ~"x"]},
    MFA = {bondy_wamp_encoding, for_encoding, 2},
    try
        [ok = subscribe_raw(S, Enc, Topic) || {Enc, S} <- Subs],
        _ = erlang:trace_pattern(MFA, true, [call_count]),
        ok = send_list(Pub, [16, 1, #{}, Topic, [Payload]], erl),
        Received = [{Enc, recv_raw(S)} || {Enc, S} <- Subs],
        {call_count, Count} = erlang:trace_info(MFA, call_count),
        ?assertEqual(1, Count),
        [
            ?assertEqual([Payload], full_encode_args(Enc, Bin))
         || {Enc, Bin} <- Received
        ]
    after
        _ = erlang:trace_pattern(MFA, false, [call_count]),
        ok = gen_tcp:close(Pub),
        [ok = gen_tcp:close(S) || {_, S} <- Subs]
    end.

%% `bondy_session:encoding/1` gives the encoding the peer negotiated, for the
%% nine pairs a session can open today: json, cbor and msgpack on RawSocket
%% and WebSocket, erl on RawSocket, json on SSE and long-poll. It gives
%% `undefined` for a session `bondy_wamp_protocol` did not open, for an id
%% with no session, and for `undefined`. `parse_properties/3` drops a value
%% its guard does not list, so this case is what catches a missing one.
%% Mutation: drop `erl` from the guard; the erl assertion fails.
a_session_holds_the_encoding_its_peer_negotiated(_Config) ->
    Realm = ~"com.example.test.wamp_protocol.session_encoding",
    ok = test_realm(Realm),
    {ok, _} = application:ensure_all_started(gun),
    Raw = [
        {raw, Enc, raw_welcome(Realm, Enc)}
     || Enc <- [json, cbor, msgpack, erl]
    ],
    Ws = [{ws, Enc, ws_welcome(Realm, Enc)} || Enc <- [json, cbor, msgpack]],
    Http = [
        {longpoll, json, longpoll_welcome(Realm)},
        {sse, json, sse_welcome(Realm)}
    ],
    try
        [
            begin
                {ok, Session} = bondy_session:lookup(Realm, ExtId),
                Id = bondy_session:id(Session),
                ?assertEqual({T, Enc}, {T, bondy_session:encoding(Id)}),
                ?assertEqual({T, Enc}, {T, bondy_session:encoding(Session)})
            end
         || {T, Enc, {_, ExtId}} <- Raw ++ Ws ++ Http
        ],
        Internal0 = bondy_session:new(Realm, #{
            peer => {{127, 0, 0, 1}, 10994},
            authid => anonymous,
            authmethod => ?WAMP_ANON_AUTH,
            is_anonymous => true,
            security_enabled => false,
            authroles => [~"anonymous"],
            roles => #{subscriber => #{}}
        }),
        {ok, Internal} = bondy_session:store(Internal0),
        InternalId = bondy_session:id(Internal),
        ?assertEqual(undefined, bondy_session:encoding(InternalId)),
        ?assertEqual(undefined, bondy_session:encoding(~"no-such-session")),
        ?assertEqual(undefined, bondy_session:encoding(undefined))
    after
        [ok = gen_tcp:close(S) || {_, _, {S, _}} <- Raw],
        [ok = gun:close(C) || {_, _, {C, _}} <- Ws ++ Http]
    end.

subscribe_raw(Sock, Enc, Topic) ->
    ok = send_list(Sock, [32, 1, #{}, Topic], Enc),
    #subscribed{} = recv_message(Sock, Enc),
    ok.

%% A JSON subscriber receives the publisher's tail bytes; another receives
%% what a full encode of the decoded EVENT in its encoding writes.
assert_event_bytes(json, Bin, Tail) ->
    Size = byte_size(Tail),
    ?assertEqual(Tail, binary:part(Bin, byte_size(Bin) - Size, Size)),
    ok;
assert_event_bytes(Enc, Bin, _) ->
    ?assertEqual([<<"\x{fc}"/utf8>>, 100.0], full_encode_args(Enc, Bin)),
    ok.

%% The args of the EVENT in `Bin`, after asserting that `Bin` is what a full
%% encode of the decoded EVENT in `Enc` writes.
full_encode_args(Enc, Bin) ->
    {[M], <<>>} = bondy_wamp_encoding:decode({raw, binary, Enc}, Bin),
    Decoded = bondy_wamp_message:decode_partial(M),
    ?assertEqual(
        Bin, iolist_to_binary(bondy_wamp_encoding:encode(Decoded, Enc))
    ),
    Decoded#event.args.

%% `{Sock, SessionExternalId}` of a RawSocket session of encoding `Enc`.
raw_welcome(Realm, Enc) ->
    Sock = raw_connect(Enc),
    Hello = [1, Realm, #{~"roles" => #{~"subscriber" => #{}}}],
    ok = send_list(Sock, Hello, Enc),
    #welcome{session_id = ExtId} = recv_message(Sock, Enc),
    {Sock, ExtId}.

%% `{Conn, SessionExternalId}` of a WebSocket session of encoding `Enc`.
ws_welcome(Realm, Enc) ->
    {ok, Conn} = gun:open("127.0.0.1", 18080, #{protocols => [http]}),
    {ok, http} = gun:await_up(Conn, 5000),
    Proto = <<"wamp.2.", (atom_to_binary(Enc))/binary>>,
    Ref = gun:ws_upgrade(Conn, "/ws", [], #{protocols => [{Proto, gun_ws_h}]}),
    {upgrade, [~"websocket"], _} = gun:await(Conn, Ref, 5000),
    Hello = [1, Realm, #{~"roles" => #{~"subscriber" => #{}}}],
    {Kind, Sub} = ws_frame(Enc),
    ok = gun:ws_send(Conn, Ref, {Kind, raw_encode_any(Hello, Enc)}),
    receive
        {gun_ws, Conn, Ref, {Kind, Data}} ->
            {[#welcome{session_id = ExtId}], <<>>} =
                bondy_wamp_encoding:decode(Sub, Data),
            {Conn, ExtId}
    after 5000 -> ct:fail({no_welcome, ws, Enc})
    end.

ws_frame(json) -> {text, {ws, text, json}};
ws_frame(cbor) -> {binary, {ws, binary, cbor}};
ws_frame(msgpack) -> {binary, {ws, binary, msgpack}}.

raw_encode_any(L, json) -> iolist_to_binary(json:encode(L));
raw_encode_any(L, Enc) -> iolist_to_binary(raw_encode(L, Enc)).

%% `{Conn, SessionExternalId}` of a long-poll session.
longpoll_welcome(Realm) ->
    {ok, Conn} = gun:open("127.0.0.1", 18080, #{protocols => [http]}),
    {ok, http} = gun:await_up(Conn, 5000),
    {200, Open} = http_post(
        Conn,
        "/wamp/longpoll/open",
        json:encode(#{~"protocols" => [~"wamp.2.json"]})
    ),
    #{~"transport" := Id} = json:decode(Open),
    Base = <<"/wamp/longpoll/", Id/binary>>,
    {202, _} = http_post(
        Conn,
        <<Base/binary, "/send">>,
        json:encode([1, Realm, #{~"roles" => #{~"subscriber" => #{}}}])
    ),
    {200, Reply} = http_post(Conn, <<Base/binary, "/receive">>, <<>>),
    [2, ExtId, _] = json:decode(Reply),
    {Conn, ExtId}.

%% `{Conn, SessionExternalId}` of an SSE session: the WELCOME arrives on the
%% receive stream as `data: [2, ...]`.
sse_welcome(Realm) ->
    {ok, Conn} = gun:open("127.0.0.1", 18080, #{protocols => [http]}),
    {ok, http} = gun:await_up(Conn, 5000),
    {200, Open} = http_post(
        Conn,
        "/wamp/sse/open",
        json:encode(#{~"protocols" => [~"wamp.2.json.sse"]})
    ),
    #{~"transport" := Id} = json:decode(Open),
    Base = <<"/wamp/sse/", Id/binary>>,
    {202, _} = http_post(
        Conn,
        <<Base/binary, "/send">>,
        json:encode([1, Realm, #{~"roles" => #{~"subscriber" => #{}}}])
    ),
    StreamRef = gun:get(
        Conn, <<Base/binary, "/receive">>, [{~"accept", ~"text/event-stream"}]
    ),
    {response, nofin, 200, _} = gun:await(Conn, StreamRef, 5000),
    {Conn, sse_welcome_id(Conn, StreamRef, <<>>)}.

sse_welcome_id(Conn, StreamRef, Acc0) ->
    receive
        {gun_data, Conn, StreamRef, nofin, Data} ->
            Acc = <<Acc0/binary, Data/binary>>,
            case binary:match(Acc, ~"data: [2,") of
                {Start, _} ->
                    From = Start + 6,
                    Rest = binary:part(Acc, From, byte_size(Acc) - From),
                    case binary:split(Rest, ~"\n") of
                        [Line, _] ->
                            [2, ExtId, _] = json:decode(Line),
                            ExtId;
                        [_] ->
                            sse_welcome_id(Conn, StreamRef, Acc)
                    end;
                nomatch ->
                    sse_welcome_id(Conn, StreamRef, Acc)
            end
    after 5000 -> ct:fail(no_sse_welcome)
    end.

http_post(Conn, Path, Body) ->
    Ref = gun:post(Conn, Path, [{~"content-type", ~"application/json"}], Body),
    case gun:await(Conn, Ref, 5000) of
        {response, fin, Status, _} ->
            {Status, <<>>};
        {response, nofin, Status, _} ->
            {ok, Reply} = gun:await_body(Conn, Ref, 5000),
            {Status, Reply}
    end.
