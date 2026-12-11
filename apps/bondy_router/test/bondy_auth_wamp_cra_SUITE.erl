%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_auth_wamp_cra_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_security.hrl").

-define(U1, <<"user_1">>).
-define(U2, <<"user_2">>).
-define(U_NOPASS, <<"user_no_password">>).
-define(P1, <<"aWe11KeptSecret">>).
-define(P2, <<"An0therWe11KeptSecret">>).

-compile([nowarn_export_all, export_all]).

all() ->
    [
        test_1,

        full_cra_flow,
        challenge_extra_has_required_keys,

        wrong_signature_fails,
        empty_signature_fails,
        random_binary_signature_fails,

        user1_allowed_from_any_ip,
        user2_rejected_outside_cidr,
        user2_allowed_within_cidr,

        method_mismatch_after_challenge,
        password_auth_not_in_cra_only_realm,
        invalid_method_rejected,

        user_without_password_excluded,

        nonexistent_user_error,
        nonexistent_realm_error,

        context_method_set_after_challenge,

        available_methods_keep_the_client_order
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    RealmUri = <<"com.example.test.cra_auth">>,
    ok = add_realm(RealmUri),
    [{realm_uri, RealmUri} | Config].

end_per_suite(Config) ->
    {save_config, Config}.

add_realm(RealmUri) ->
    Config = #{
        uri => RealmUri,
        description => <<"A test realm">>,
        authmethods => [
            ?WAMP_CRA_AUTH
        ],
        security_enabled => true,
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
        ],
        users => [
            #{
                username => ?U1,
                password => ?P1,
                groups => [],
                meta => #{}
            },
            #{
                username => ?U2,
                password => ?P1,
                groups => [],
                meta => #{}
            },
            #{
                username => ?U_NOPASS,
                groups => [],
                meta => #{}
            }
        ],
        sources => [
            #{
                usernames => [?U1],
                authmethod => ?WAMP_CRA_AUTH,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => [?U2],
                authmethod => ?WAMP_CRA_AUTH,
                cidr => <<"192.168.0.0/16">>
            },
            #{
                usernames => [?U_NOPASS],
                authmethod => ?WAMP_CRA_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    },
    _ = bondy_realm:create(Config),
    ok.

%% The router challenges the head of `available_methods/2`. The sublist keeps
%% the order of `HELLO.Details.authmethods`, so the client's first available
%% method wins. An unordered intersection picked by the order of the set,
%% which is alphabetical for these names on OTP 29.
available_methods_keep_the_client_order(_) ->
    RealmUri = <<"com.example.test.cra_auth.order">>,
    _ = bondy_realm:create(#{
        uri => RealmUri,
        authmethods => [?WAMP_CRA_AUTH, ?WAMP_TICKET_AUTH],
        security_enabled => true,
        users => [#{username => ?U1, password => ?P1, groups => []}],
        sources => [
            #{
                usernames => [?U1],
                authmethod => Method,
                cidr => <<"0.0.0.0/0">>
            }
         || Method <- [?WAMP_CRA_AUTH, ?WAMP_TICKET_AUTH]
        ]
    }),
    {ok, Ctxt} = bondy_auth:init(
        bondy_session_id:new(), RealmUri, ?U1, all, {127, 0, 0, 1}
    ),
    ?assertEqual(
        lists:sort([?WAMP_CRA_AUTH, ?WAMP_TICKET_AUTH]),
        lists:sort(bondy_auth:available_methods(Ctxt))
    ),
    ?assertEqual(
        [?WAMP_CRA_AUTH, ?WAMP_TICKET_AUTH],
        bondy_auth:available_methods([?WAMP_CRA_AUTH, ?WAMP_TICKET_AUTH], Ctxt)
    ),
    ?assertEqual(
        [?WAMP_TICKET_AUTH, ?WAMP_CRA_AUTH],
        bondy_auth:available_methods([?WAMP_TICKET_AUTH, ?WAMP_CRA_AUTH], Ctxt)
    ),
    %% A method the user cannot use, and a repeat, are left out.
    ?assertEqual(
        [?WAMP_CRA_AUTH],
        bondy_auth:available_methods(
            [<<"cryptosign">>, ?WAMP_CRA_AUTH, ?WAMP_CRA_AUTH], Ctxt
        )
    ),
    %% End to end: the CHALLENGE that answers a HELLO names the first method
    %% of `authmethods` that the user can use.
    [
        ?assertEqual(First, challenge_method(RealmUri, [First, Second]))
     || {First, Second} <- [
            {?WAMP_CRA_AUTH, ?WAMP_TICKET_AUTH},
            {?WAMP_TICKET_AUTH, ?WAMP_CRA_AUTH}
        ]
    ].

%% @private
%% The `authmethod` of the CHALLENGE that a HELLO from `?U1` gets.
challenge_method(RealmUri, AuthMethods) ->
    {ok, St0} = bondy_wamp_protocol:init(
        {raw, binary, erl}, {{127, 0, 0, 1}, 5000}, #{}
    ),
    Hello = bondy_wamp_message:hello(RealmUri, #{
        roles => #{caller => #{}},
        authid => ?U1,
        authmethods => AuthMethods
    }),
    {reply, [Bin], _} = bondy_wamp_protocol:handle_inbound(
        bondy_wamp_encoding:encode(Hello, erl), St0
    ),
    {[#challenge{auth_method = Method}], <<>>} =
        bondy_wamp_encoding:decode({raw, binary, erl}, Bin),
    Method.

%% =============================================================================
%% HELPERS
%% =============================================================================

%% @private
compute_signature(Password, ChallengeExtra) ->
    #{
        challenge := Challenge,
        salt := Salt,
        keylen := KeyLen,
        iterations := Iterations
    } = ChallengeExtra,

    SPass = bondy_password_cra:salted_password(Password, Salt, #{
        kdf => pbkdf2,
        iterations => Iterations,
        hash_length => KeyLen,
        hash_function => sha256
    }),
    base64:encode(crypto:mac(hmac, sha256, SPass, Challenge)).

%% =============================================================================
%% CRA AUTHENTICATION PER USER
%% =============================================================================

test_1(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),
    Roles = [],
    SourceIP = {127, 0, 0, 1},

    {ok, U1Ctxt1} = bondy_auth:init(SessionId, RealmUri, ?U1, Roles, SourceIP),

    ?assertEqual(
        true,
        lists:member(?WAMP_CRA_AUTH, bondy_auth:available_methods(U1Ctxt1))
    ),

    {true, U1Extra, U1Ctxt2} = bondy_auth:challenge(
        ?WAMP_CRA_AUTH, #{}, U1Ctxt1
    ),
    #{
        challenge := U1Challenge,
        salt := U1Salt,
        keylen := U1KeyLen,
        iterations := U1Iterations
    } = U1Extra,

    U1SPass = bondy_password_cra:salted_password(?P1, U1Salt, #{
        kdf => pbkdf2,
        iterations => U1Iterations,
        hash_length => U1KeyLen,
        hash_function => sha256
    }),
    U1Signature = base64:encode(
        crypto:mac(hmac, sha256, U1SPass, U1Challenge)
    ),

    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, U1Signature, undefined, U1Ctxt2)
    ),

    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, <<>>, undefined, U1Ctxt2)
    ),

    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, ?P2, undefined, U1Ctxt2)
    ),

    ?assertMatch(
        {error, invalid_method},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, U1Ctxt2)
    ),

    ?assertMatch(
        {error, invalid_method},
        bondy_auth:authenticate(<<"foo">>, ?P1, undefined, U1Ctxt2)
    ),

    %% user 2 is not granted access from Peer (see user2_rejected_outside_cidr)
    {ok, Ctxt2} = bondy_auth:init(SessionId, RealmUri, ?U2, Roles, SourceIP),

    ?assertEqual(
        false,
        lists:member(?WAMP_CRA_AUTH, bondy_auth:available_methods(Ctxt2))
    ),

    ?assertMatch(
        {error, method_not_allowed},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, ?P1, undefined, Ctxt2)
    ).

%% =============================================================================
%% FULL CHALLENGE-RESPONSE FLOW
%% =============================================================================

full_cra_flow(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),

    {true, Extra, Ctxt1} = bondy_auth:challenge(?WAMP_CRA_AUTH, #{}, Ctxt0),

    Signature = compute_signature(?P1, Extra),
    {ok, AuthExtra, Ctxt2} = bondy_auth:authenticate(
        ?WAMP_CRA_AUTH, Signature, undefined, Ctxt1
    ),

    ?assertEqual(#{}, AuthExtra),

    ?assertEqual(?WAMP_CRA_AUTH, bondy_auth:method(Ctxt2)).

challenge_extra_has_required_keys(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    {true, Extra, _} = bondy_auth:challenge(?WAMP_CRA_AUTH, #{}, Ctxt0),

    ?assert(maps:is_key(challenge, Extra)),
    ?assert(maps:is_key(salt, Extra)),
    ?assert(maps:is_key(keylen, Extra)),
    ?assert(maps:is_key(iterations, Extra)),

    ?assert(is_binary(maps:get(challenge, Extra))),
    ?assert(is_binary(maps:get(salt, Extra))),
    ?assert(is_integer(maps:get(keylen, Extra))),
    ?assert(maps:get(keylen, Extra) > 0),
    ?assert(is_integer(maps:get(iterations, Extra))),
    ?assert(maps:get(iterations, Extra) > 0).

%% =============================================================================
%% WRONG SIGNATURES
%% =============================================================================

wrong_signature_fails(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    {true, Extra, Ctxt1} = bondy_auth:challenge(?WAMP_CRA_AUTH, #{}, Ctxt0),

    WrongSig = compute_signature(?P2, Extra),
    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, WrongSig, undefined, Ctxt1)
    ).

empty_signature_fails(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    {true, _, Ctxt1} = bondy_auth:challenge(?WAMP_CRA_AUTH, #{}, Ctxt0),

    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, <<>>, undefined, Ctxt1)
    ).

random_binary_signature_fails(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    {true, _, Ctxt1} = bondy_auth:challenge(?WAMP_CRA_AUTH, #{}, Ctxt0),

    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(
            ?WAMP_CRA_AUTH, <<"totally_wrong_sig">>, undefined, Ctxt1
        )
    ).

%% =============================================================================
%% SOURCE / CIDR
%% =============================================================================

user1_allowed_from_any_ip(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    IPs = [{127, 0, 0, 1}, {10, 0, 0, 5}, {8, 8, 8, 8}],
    lists:foreach(
        fun(IP) ->
            {ok, Ctxt} = bondy_auth:init(
                SessionId, RealmUri, ?U1, [], IP
            ),
            ?assert(
                lists:member(
                    ?WAMP_CRA_AUTH, bondy_auth:available_methods(Ctxt)
                )
            )
        end,
        IPs
    ).

user2_rejected_outside_cidr(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U2, [], {10, 0, 0, 1}
    ),
    ?assertNot(
        lists:member(?WAMP_CRA_AUTH, bondy_auth:available_methods(Ctxt))
    ).

user2_allowed_within_cidr(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U2, [], {192, 168, 1, 50}
    ),
    ?assert(
        lists:member(?WAMP_CRA_AUTH, bondy_auth:available_methods(Ctxt0))
    ),

    {true, Extra, Ctxt1} = bondy_auth:challenge(?WAMP_CRA_AUTH, #{}, Ctxt0),
    Signature = compute_signature(?P1, Extra),
    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, Signature, undefined, Ctxt1)
    ).

%% =============================================================================
%% METHOD SELECTION
%% =============================================================================

method_mismatch_after_challenge(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    {true, _, Ctxt1} = bondy_auth:challenge(?WAMP_CRA_AUTH, #{}, Ctxt0),

    ?assertMatch(
        {error, invalid_method},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt1)
    ).

password_auth_not_in_cra_only_realm(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),

    %% Realm only allows CRA; password should not be available
    ?assertNot(
        lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(Ctxt))
    ).

invalid_method_rejected(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    ?assertMatch(
        {error, invalid_method},
        bondy_auth:authenticate(
            <<"bogus_method">>, <<"data">>, undefined, Ctxt
        )
    ).

%% =============================================================================
%% USER WITHOUT PASSWORD
%% =============================================================================

user_without_password_excluded(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U_NOPASS, [], {127, 0, 0, 1}
    ),
    %% CRA requires password with cra protocol; user without password excluded
    ?assertNot(
        lists:member(?WAMP_CRA_AUTH, bondy_auth:available_methods(Ctxt))
    ).

%% =============================================================================
%% ERROR CASES
%% =============================================================================

nonexistent_user_error(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    ?assertMatch(
        {error, {no_such_user, <<"ghost">>}},
        bondy_auth:init(SessionId, RealmUri, <<"ghost">>, [], {127, 0, 0, 1})
    ).

nonexistent_realm_error(_Config) ->
    SessionId = bondy_session_id:new(),

    ?assertMatch(
        {error, {no_such_realm, <<"com.no.such.realm">>}},
        bondy_auth:init(
            SessionId,
            <<"com.no.such.realm">>,
            ?U1,
            [],
            {127, 0, 0, 1}
        )
    ).

%% =============================================================================
%% CONTEXT AFTER CHALLENGE
%% =============================================================================

context_method_set_after_challenge(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),

    ?assertEqual(error, maps:find(method, Ctxt0)),

    {true, _, Ctxt1} = bondy_auth:challenge(?WAMP_CRA_AUTH, #{}, Ctxt0),
    ?assertEqual(?WAMP_CRA_AUTH, bondy_auth:method(Ctxt1)),
    ?assertEqual(RealmUri, bondy_auth:realm_uri(Ctxt1)),
    ?assertEqual(?U1, bondy_auth:user_id(Ctxt1)).
