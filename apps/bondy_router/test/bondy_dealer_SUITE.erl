%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_dealer_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("proper/include/proper.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_security.hrl").

-compile([export_all]).

-define(REALM, ~"com.example.test.dealer").
-define(SECURE_REALM, ~"com.example.test.dealer.secure").
-define(REVOKED_REALM, ~"com.example.test.dealer.revoked").

all() ->
    [
        unregister_of_an_unknown_id_is_an_error,
        a_session_cannot_unregister_the_registration_of_another,
        a_grant_does_not_let_a_session_unregister_another,
        the_owner_unregisters_after_its_grants_are_revoked,
        a_refused_ticket_is_a_not_authorized_error,
        an_invocation_names_the_session_of_the_caller,
        a_callee_can_ask_for_the_session_of_the_caller,
        session_self_names_its_extension_keys_with_an_underscore,
        registered_is_the_reply_to_register,
        a_register_in_a_reserved_namespace_is_refused,
        a_uri_that_only_starts_like_a_reserved_namespace_is_free,
        a_call_goes_to_the_best_matching_registration,
        a_repeated_kill_cancel_interrupts_the_callee_once,
        a_killnowait_after_a_kill_does_not_interrupt_again
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    _ = bondy_realm:create(#{
        uri => ?REALM,
        description => ~"dealer test realm",
        security_enabled => false
    }),
    _ = bondy_realm:create(#{
        uri => ?SECURE_REALM,
        description => ~"dealer test realm with security enabled",
        authmethods => [?WAMP_ANON_AUTH],
        security_enabled => true,
        grants => [
            #{
                permissions => [
                    ~"wamp.register",
                    ~"wamp.unregister",
                    ~"wamp.subscribe",
                    ~"wamp.unsubscribe",
                    ~"wamp.publish"
                ],
                uri => ~"",
                match => ~"prefix",
                roles => ~"all"
            }
        ],
        sources => [
            #{
                usernames => [~"anonymous"],
                authmethod => ?WAMP_ANON_AUTH,
                cidr => ~"0.0.0.0/0"
            }
        ]
    }),
    _ = bondy_realm:create(#{
        uri => ?REVOKED_REALM,
        description => ~"dealer test realm whose grants a case revokes",
        authmethods => [?WAMP_ANON_AUTH],
        security_enabled => true,
        grants => [
            #{
                permissions => [
                    ~"wamp.register",
                    ~"wamp.unregister",
                    ~"wamp.subscribe",
                    ~"wamp.unsubscribe",
                    ~"wamp.publish"
                ],
                uri => ~"",
                match => ~"prefix",
                roles => ~"all"
            }
        ],
        sources => [
            #{
                usernames => [~"anonymous"],
                authmethod => ?WAMP_ANON_AUTH,
                cidr => ~"0.0.0.0/0"
            }
        ]
    }),
    Config.

end_per_suite(Config) ->
    {save_config, Config}.

%% -----------------------------------------------------------------------------
%% UNREGISTER for an id that names no registration
%% -----------------------------------------------------------------------------

%% The reply is an ERROR for the UNREGISTER whose message names the id in
%% decimal. Covers the ids on both sides of each byte boundary and 200 random
%% ids of the WAMP id range; every id is unknown because the session has no
%% registration.
unregister_of_an_unknown_id_is_an_error(_Config) ->
    Ctxt = client_context(),
    lists:foreach(
        fun(Id) -> ?assert(unknown_unregister_is_an_error(Id, Ctxt)) end,
        [0, 39, 127, 128, 255, 256, 9007199254740992]
    ),
    ?assert(
        proper:quickcheck(
            ?FORALL(
                Id,
                range(0, 9007199254740992),
                unknown_unregister_is_an_error(Id, Ctxt)
            ),
            [{numtests, 200}, {to_file, user}]
        )
    ).

unknown_unregister_is_an_error(Id, Ctxt) ->
    ReqId = 7,
    ok = bondy_dealer:forward(bondy_wamp_message:unregister(ReqId, Id), Ctxt),
    receive
        {'$bondy_request', _, _, #error{} = Error} ->
            #error{
                request_type = ?UNREGISTER,
                request_id = ReqId,
                error_uri = ?WAMP_NO_SUCH_REGISTRATION,
                args = [Message]
            } = Error,
            Expected = iolist_to_binary(
                io_lib:format(
                    "There are no registered procedures matching the id '~b'", [
                        Id
                    ]
                )
            ),
            Expected =:= Message
    after 5000 ->
        false
    end.

%% -----------------------------------------------------------------------------
%% UNREGISTER for the registration of another session
%% -----------------------------------------------------------------------------

%% Session B names the id of session A's registration. B gets the ERROR of an
%% unknown id, the registration stays, and A can then unregister. Both
%% sessions are on this node, so the case does not cover a remote owner.
a_session_cannot_unregister_the_registration_of_another(_Config) ->
    owner_only(?REALM, false).

%% The same on a realm with security enabled where B holds the
%% `wamp.unregister` grant on the procedure.
a_grant_does_not_let_a_session_unregister_another(_Config) ->
    owner_only(?SECURE_REALM, true).

owner_only(Realm, SecurityEnabled) ->
    Procedure = ~"com.example.dealer.owned",
    A = client_context(Realm, SecurityEnabled),
    B = client_context(Realm, SecurityEnabled),
    RegId = register(1, #{}, Procedure, A),

    ok = bondy_dealer:forward(bondy_wamp_message:unregister(2, RegId), B),
    receive
        {'$bondy_request', _, _, #error{} = Error} ->
            ?assertMatch(
                #error{
                    request_type = ?UNREGISTER,
                    request_id = 2,
                    error_uri = ?WAMP_NO_SUCH_REGISTRATION
                },
                Error
            );
        {'$bondy_request', _, _, #unregistered{}} ->
            ct:fail(another_session_was_told_unregistered)
    after 5000 -> ct:fail(no_reply_to_b)
    end,
    ?assertMatch(
        {ok, _}, bondy_registry:lookup(registration, Realm, RegId)
    ),

    ok = bondy_dealer:forward(bondy_wamp_message:unregister(3, RegId), A),
    receive
        {'$bondy_request', _, _, #unregistered{request_id = 3}} -> ok
    after 5000 -> ct:fail(owner_could_not_unregister)
    end,
    ?assertEqual(
        {error, not_found}, bondy_registry:lookup(registration, Realm, RegId)
    ).

%% -----------------------------------------------------------------------------
%% UNREGISTER after the grants are revoked
%% -----------------------------------------------------------------------------

%% A revoked grant removes nothing from the registry, so the session must be
%% able to remove the registration itself. It registers while it holds the
%% grants, every grant of the realm is then revoked, and its UNREGISTER still
%% answers UNREGISTERED and removes the entry. A second session in the realm
%% still cannot register, which shows the revocation took effect.
the_owner_unregisters_after_its_grants_are_revoked(_Config) ->
    Procedure = ~"com.example.dealer.revoked",
    A = client_context(?REVOKED_REALM, true),
    RegId = register(1, #{}, Procedure, A),
    ok = bondy_rbac:revoke(?REVOKED_REALM, #{
        permissions => [
            ~"wamp.register",
            ~"wamp.unregister",
            ~"wamp.subscribe",
            ~"wamp.unsubscribe",
            ~"wamp.publish"
        ],
        uri => ~"",
        match => ~"prefix",
        roles => ~"all"
    }),

    B = client_context(?REVOKED_REALM, true),
    ?assertEqual(
        {error, ?WAMP_NOT_AUTHORIZED},
        register_outcome(2, #{}, ~"com.example.dealer.other", B)
    ),

    ok = bondy_dealer:forward(bondy_wamp_message:unregister(3, RegId), A),
    receive
        {'$bondy_request', _, _, #unregistered{request_id = 3}} -> ok;
        {'$bondy_request', _, _, #error{} = Error} -> ct:fail({refused, Error})
    after 5000 -> ct:fail(no_reply)
    end,
    ?assertEqual(
        {error, not_found},
        bondy_registry:lookup(registration, ?REVOKED_REALM, RegId)
    ).

%% -----------------------------------------------------------------------------
%% A `bondy.*` procedure that refuses with a reason
%% -----------------------------------------------------------------------------

%% `bondy.ticket.issue` from an anonymous session, whose authentication method
%% may not issue tickets. The ERROR is `wamp.error.not_authorized` and carries
%% the catalogue's `not_authorized` error with the reason as its message, in
%% Args and in KWArgs. Covers this one refusal of the procedure.
a_refused_ticket_is_a_not_authorized_error(_Config) ->
    Ctxt = client_context(),
    Call = bondy_wamp_message:call(7, #{}, ~"bondy.ticket.issue"),
    {reply, #error{} = Error} = bondy_wamp_api:handle_call(Call, Ctxt),
    #error{
        request_type = ?CALL,
        request_id = 7,
        error_uri = ?WAMP_NOT_AUTHORIZED,
        args = [Map],
        kwargs = KWArgs
    } = Error,
    Expected = bondy_connect_error:to_map(
        bondy_connect_error:new(not_authorized, #{})
    ),
    ?assertEqual(
        maps:without([~"message"], Expected),
        maps:without([~"message"], Map)
    ),
    ?assertMatch(
        #{
            ~"uri" := ?WAMP_NOT_AUTHORIZED,
            ~"nature" := ~"permanent",
            ~"message" := <<"The authentication method 'anonymous'", _/binary>>
        },
        Map
    ),
    ?assertEqual(Map, KWArgs).

%% -----------------------------------------------------------------------------
%% Caller disclosure
%% -----------------------------------------------------------------------------

%% The INVOCATION carries the caller's cluster-wide session id as
%% `_caller_guid`, beside the WAMP session id in `caller`, and no key that
%% starts with `x_`. Checked in the router's message, in its JSON form and in
%% what a client's decoder keeps. Caller and callee are on this node.
an_invocation_names_the_session_of_the_caller(_Config) ->
    Procedure = ~"com.example.dealer.disclosed",
    Callee = client_context(),
    Caller = client_context(),
    Guid = bondy_context:session_id(Caller),
    _ = register(1, #{}, Procedure, Callee),
    ok = bondy_dealer:forward(
        bondy_wamp_message:call(2, #{}, Procedure), Caller
    ),
    Invocation =
        receive
            {'$bondy_request', _, _, #invocation{} = M} -> M
        after 5000 -> ct:fail(no_invocation)
        end,
    {Details, Wire, Read} = details_in_each_form(Invocation),
    ?assertMatch(
        #{
            '_caller_guid' := Guid,
            caller := _
        },
        Details
    ),
    ?assertEqual(Guid, maps:get(~"_caller_guid", Wire, undefined)),
    ?assertEqual(Guid, maps:get('_caller_guid', Read, undefined)),
    ?assertEqual(~"anonymous", maps:get(~"caller_authrole", Wire, none)),
    ?assertEqual([], [K || <<"x_", _/binary>> = K <- maps:keys(Wire)]),

    %% A caller with no role discloses none: the key is absent.
    NoRole = client_context(?REALM, false, []),
    ok = bondy_dealer:forward(
        bondy_wamp_message:call(3, #{}, Procedure), NoRole
    ),
    {_, NoRoleWire, _} =
        receive
            {'$bondy_request', _, _, #invocation{} = I} ->
                details_in_each_form(I)
        after 5000 -> ct:fail(no_invocation)
        end,
    ?assertEqual(none, maps:get(~"caller_authrole", NoRoleWire, none)),
    ?assertMatch(#{~"caller" := _}, NoRoleWire).

%% A registration with `_disclose_session_info` gets `_session_info` in the
%% INVOCATION, with the caller's role list in `_authroles` and its metadata in
%% `_meta`. The former option `x_disclose_session_info` gets nothing. No key
%% of the details or of the session info starts with `x_`.
a_callee_can_ask_for_the_session_of_the_caller(_Config) ->
    lists:foreach(
        fun({Name, Option, Expected}) ->
            Procedure = <<"com.example.dealer.session_info.", Name/binary>>,
            Callee = client_context(),
            Caller = client_context(),
            _ = register(1, Option, Procedure, Callee),
            ok = bondy_dealer:forward(
                bondy_wamp_message:call(2, #{}, Procedure), Caller
            ),
            Invocation =
                receive
                    {'$bondy_request', _, _, #invocation{} = M} -> M
                after 5000 -> ct:fail(no_invocation)
                end,
            {_, Wire, Read} = details_in_each_form(Invocation),
            ?assertEqual(
                {Name, Expected}, {Name, is_map_key(~"_session_info", Wire)}
            ),
            ?assertEqual(
                {Name, Expected}, {Name, is_map_key('_session_info', Read)}
            ),
            Info = maps:get(~"_session_info", Wire, #{}),
            Expected andalso
                ?assertMatch(
                    #{
                        ~"_authroles" := [~"anonymous"],
                        ~"_meta" := #{},
                        ~"session" := _
                    },
                    Info
                ),
            ?assertEqual(
                [],
                [
                    K
                 || <<"x_", _/binary>> = K <-
                        maps:keys(Wire) ++ maps:keys(Info)
                ]
            )
        end,
        [
            {~"underscore", #{'_disclose_session_info' => true}, true},
            {~"x", #{~"x_disclose_session_info" => true}, false},
            {~"none", #{}, false}
        ]
    ).

%% `bondy.session.self` returns the role list in `_authroles` and the metadata
%% in `_meta`, and no key that starts with `x_`.
session_self_names_its_extension_keys_with_an_underscore(_Config) ->
    Call = bondy_wamp_message:call(7, #{}, ~"bondy.session.self"),
    {reply, #result{args = [Info]}} = bondy_wamp_api:handle_call(
        Call, client_context()
    ),
    ?assertMatch(#{'_authroles' := [~"anonymous"], '_meta' := #{}}, Info),
    [_, _, _, [Wire]] = bondy_wamp_json:decode(
        iolist_to_binary(
            bondy_wamp_encoding:encode(
                bondy_wamp_message:result(7, #{}, [Info]), json
            )
        )
    ),
    ?assertEqual([], [K || <<"x_", _/binary>> = K <- maps:keys(Wire)]).

%% -----------------------------------------------------------------------------
%% REGISTERED is the reply to REGISTER
%% -----------------------------------------------------------------------------

%% The dealer returns REGISTERED to the callee's process and does not send it
%% as a message. The callee's process writes a reply before it reads its
%% mailbox, so no INVOCATION of the registration, which arrives as a message,
%% can be ahead of it. The order on a connection is covered by
%% `bondy_wamp_protocol_SUITE:an_acknowledgement_precedes_what_it_announces`.
registered_is_the_reply_to_register(_Config) ->
    _ = register(1, #{}, ~"com.example.dealer.reply", client_context()),
    receive
        {'$bondy_request', _, _, #registered{}} ->
            ct:fail(registered_sent_as_a_message)
    after 200 -> ok
    end.

%% -----------------------------------------------------------------------------
%% Reserved namespaces
%% -----------------------------------------------------------------------------

%% Bondy serves the procedures under `wamp`, `bondy`, `com.bondy` and
%% `com.leapsight.bondy` itself and never looks them up in the registry, so a
%% REGISTER there is refused. Covers each namespace as the whole URI and as
%% the leading components of a longer one, with every form the `exact`,
%% `prefix` and `wildcard` policies accept, in a realm with security disabled.
a_register_in_a_reserved_namespace_is_refused(_Config) ->
    Ctxt = client_context(),
    Cases = [
        {<<NS/binary, Rest/binary>>, Match}
     || NS <- [~"wamp", ~"bondy", ~"com.bondy", ~"com.leapsight.bondy"],
        {Rest, Match} <- [
            {~"", ~"exact"},
            {~".sdk.x", ~"exact"},
            {~"", ~"prefix"},
            {~".", ~"prefix"},
            {~".sdk.x", ~"prefix"},
            {~"", ~"wildcard"},
            {~".sdk.x", ~"wildcard"},
            {~"..x", ~"wildcard"}
        ]
    ],
    lists:foreach(
        fun({Uri, Match}) ->
            ?assertEqual(
                {Uri, Match, {error, ?WAMP_NOT_AUTHORIZED}},
                {Uri, Match, register_outcome(1, #{match => Match}, Uri, Ctxt)}
            )
        end,
        Cases
    ).

%% A namespace is reserved by URI component, not by its bytes: a URI whose
%% first component only starts with the name of a reserved namespace is an
%% application URI. Each one is registered, and a call to it reaches the
%% registration. Callee and caller are on this node.
a_uri_that_only_starts_like_a_reserved_namespace_is_free(_Config) ->
    Ctxt = client_context(),
    Unique = integer_to_binary(erlang:unique_integer([positive])),
    lists:foreach(
        fun({ReqId, Head}) ->
            Uri = <<Head/binary, ".", Unique/binary>>,
            {registered, RegId} = register_outcome(ReqId, #{}, Uri, Ctxt),
            ok = bondy_dealer:forward(
                bondy_wamp_message:call(ReqId, #{}, Uri), Ctxt
            ),
            receive
                {'$bondy_request', _, _, #invocation{registration_id = Id}} ->
                    ?assertEqual({Uri, RegId}, {Uri, Id})
            after 5000 -> ct:fail({no_invocation, Uri})
            end
        end,
        lists:enumerate([
            ~"wampire.x",
            ~"wamp_x",
            ~"bondyx.foo",
            ~"bondy-x.foo",
            ~"com.bondyx.foo",
            ~"com.leapsight.bondyx.foo",
            ~"com.leapsight.bondy_x"
        ])
    ).

%% -----------------------------------------------------------------------------
%% A call that matches several registrations
%% -----------------------------------------------------------------------------

%% The example of the WAMP specification ("Calls matching multiple
%% registrations"): seven registrations, and for each call the one it names.
%% An exact match wins, then the longest prefix, then the wildcard pattern
%% with the longest portion matched before each wildcard. The specification's
%% call `a1.b2.c33.d4.e5` is run without the two prefix registrations: Bondy
%% matches a prefix by bytes, so `a1.b2.c3` matches it, and the case covers
%% the choice between the wildcard patterns only. Every callee is on this
%% node.
a_call_goes_to_the_best_matching_registration(_Config) ->
    Root =
        <<"com.example.dealer.rank",
            (integer_to_binary(erlang:unique_integer([positive])))/binary,
            ".">>,
    Uri = fun(Suffix) -> <<Root/binary, Suffix/binary>> end,
    Register = fun(N, Suffix, Match) ->
        {N, register(N, #{match => Match}, Uri(Suffix), client_context())}
    end,
    Wildcards = [
        Register(4, ~"a1.b2..d4.e5", ~"wildcard"),
        Register(5, ~"a1.b2.c33..e5", ~"wildcard"),
        Register(6, ~"a1.b2..d4.e5..g7", ~"wildcard"),
        Register(7, ~"a1.b2..d4..f6.g7", ~"wildcard")
    ],
    Caller = client_context(),
    Routed = fun(ReqId, Suffix, Registrations) ->
        ok = bondy_dealer:forward(
            bondy_wamp_message:call(ReqId, #{}, Uri(Suffix)), Caller
        ),
        receive
            {'$bondy_request', _, _, #invocation{registration_id = Id}} ->
                {N, Id} = lists:keyfind(Id, 2, Registrations),
                N;
            {'$bondy_request', _, _, #error{
                request_type = ?CALL, error_uri = ?WAMP_NO_SUCH_PROCEDURE
            }} ->
                no_such_procedure
        after 5000 -> ct:fail({no_outcome, Suffix})
        end
    end,
    ?assertEqual(5, Routed(1, ~"a1.b2.c33.d4.e5", Wildcards)),
    ?assertEqual(4, Routed(2, ~"a1.b2.c55.d4.e5", Wildcards)),
    ?assertEqual(6, Routed(3, ~"a1.b2.c88.d4.e5.f6.g7", Wildcards)),

    All =
        [
            Register(1, ~"a1.b2.c3.d4.e55", ~"exact"),
            Register(2, ~"a1.b2.c3", ~"prefix"),
            Register(3, ~"a1.b2.c3.d4", ~"prefix")
        ] ++ Wildcards,
    lists:foreach(
        fun({ReqId, Suffix, Expected}) ->
            ?assertEqual(
                {Suffix, Expected}, {Suffix, Routed(ReqId, Suffix, All)}
            )
        end,
        [
            {4, ~"a1.b2.c3.d4.e55", 1},
            {5, ~"a1.b2.c3.d98.e74", 2},
            {6, ~"a1.b2.c3.d4.e325", 3},
            {7, ~"a1.b2.c55.d4.e5", 4},
            {8, ~"a1.b2.c88.d4.e5.f6.g7", 6},
            {9, ~"a2.b2.c2.d2.e2", no_such_procedure},
            %% WAMP "Prefix Matching": a prefix matches inside a URI
            %% component, as `com.myapp.myobject1` matches
            %% `com.myapp.myobject1-mysubobject1` in the specification.
            {10, ~"a1.b2.c33.d4.e5", 2},
            {11, ~"a1.b2.c3-x", 2}
        ]
    ).

%% -----------------------------------------------------------------------------
%% A repeated CANCEL
%% -----------------------------------------------------------------------------

%% A `kill` CANCEL keeps the call open until the callee answers, so the caller
%% may send it again. The callee gets one INTERRUPT for the invocation however
%% many CANCELs arrive, and the caller gets one ERROR once the callee answers.
%% Caller and callee are sessions on this node, so the case covers the local
%% path (`handle_cancel_local/4`), not a callee on another node.
a_repeated_kill_cancel_interrupts_the_callee_once(_Config) ->
    {Caller, Callee, InvocationId} = invoked(~"kill"),
    lists:foreach(
        fun(_) ->
            ok = bondy_dealer:forward(
                bondy_wamp_message:cancel(1, #{mode => ~"kill"}), Caller
            )
        end,
        lists:seq(1, 3)
    ),
    ok = answer_canceled(InvocationId, Callee),
    ?assertEqual({1, 1}, interrupts_and_errors()).

%% A `killnowait` CANCEL after a `kill` one settles the call at once but
%% sends the callee no second INTERRUPT: it already has one for the
%% invocation.
a_killnowait_after_a_kill_does_not_interrupt_again(_Config) ->
    {Caller, _Callee, _InvocationId} = invoked(~"killnowait"),
    ok = bondy_dealer:forward(
        bondy_wamp_message:cancel(1, #{mode => ~"kill"}), Caller
    ),
    ok = bondy_dealer:forward(
        bondy_wamp_message:cancel(1, #{mode => ~"killnowait"}), Caller
    ),
    ?assertEqual({1, 1}, interrupts_and_errors()).

%% A callee that announces call canceling registers, and a caller calls it
%% with request id 1. Returns both contexts and the id of the INVOCATION.
invoked(Suffix) ->
    Procedure = <<"com.example.dealer.cancel.", Suffix/binary>>,
    Roles = #{
        callee => #{features => #{call_canceling => true}},
        caller => #{features => #{call_canceling => true}}
    },
    Callee = client_context(?REALM, false, [~"anonymous"], Roles),
    Caller = client_context(?REALM, false, [~"anonymous"], Roles),
    _ = register(1, #{}, Procedure, Callee),
    ok = bondy_dealer:forward(
        bondy_wamp_message:call(1, #{}, Procedure), Caller
    ),
    receive
        {'$bondy_request', _, _, #invocation{request_id = InvocationId}} ->
            {Caller, Callee, InvocationId}
    after 5000 -> ct:fail(no_invocation)
    end.

%% The callee answers the INVOCATION as interrupted.
answer_canceled(InvocationId, Callee) ->
    bondy_dealer:forward(
        bondy_wamp_message:error(
            ?INVOCATION, InvocationId, #{}, ?WAMP_CANCELLED
        ),
        Callee
    ).

%% The INTERRUPTs and the ERRORs for the CALL in the mailbox, counted until
%% the first ERROR and then for 500 ms more.
interrupts_and_errors() ->
    interrupts_and_errors({0, 0}, 5000).

interrupts_and_errors({Interrupts, Errors}, Timeout) ->
    receive
        {'$bondy_request', _, _, #interrupt{}} ->
            interrupts_and_errors({Interrupts + 1, Errors}, Timeout);
        {'$bondy_request', _, _, #error{request_type = ?CALL}} ->
            interrupts_and_errors({Interrupts, Errors + 1}, 500)
    after Timeout -> {Interrupts, Errors}
    end.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% Registers and returns the registration id of the REGISTERED the dealer
%% returns.
register(ReqId, Opts, Procedure, Ctxt) ->
    {reply, #registered{request_id = ReqId, registration_id = Id}} =
        bondy_dealer:forward(
            bondy_wamp_message:register(ReqId, Opts, Procedure), Ctxt
        ),
    Id.

%% What the dealer answers a REGISTER: the registration id of the REGISTERED
%% it returns, or the URI of the ERROR it sends to the session.
register_outcome(ReqId, Opts, Procedure, Ctxt) ->
    Register = bondy_wamp_message:register(ReqId, Opts, Procedure),
    case bondy_dealer:forward(Register, Ctxt) of
        {reply, #registered{request_id = ReqId, registration_id = Id}} ->
            {registered, Id};
        ok ->
            receive
                {'$bondy_request', _, _, #error{
                    request_type = ?REGISTER,
                    request_id = ReqId,
                    error_uri = ErrorUri
                }} ->
                    {error, ErrorUri}
            after 5000 -> ct:fail({no_reply_to_register, Procedure})
            end
    end.

%% The context of a session whose transport is the calling process.
client_context() ->
    client_context(?REALM, false).

client_context(Realm, SecurityEnabled) ->
    client_context(Realm, SecurityEnabled, [~"anonymous"]).

client_context(Realm, SecurityEnabled, Authroles) ->
    client_context(
        Realm, SecurityEnabled, Authroles, #{callee => #{}, caller => #{}}
    ).

client_context(Realm, SecurityEnabled, Authroles, Roles) ->
    Session0 = bondy_session:new(Realm, #{
        peer => {{127, 0, 0, 1}, 10994},
        authid => anonymous,
        authmethod => ?WAMP_ANON_AUTH,
        is_anonymous => true,
        security_enabled => SecurityEnabled,
        authroles => Authroles,
        roles => Roles
    }),
    {ok, Session} = bondy_session:store(Session0),
    bondy_context:new(
        bondy_session:peer(Session), {ws, text, json}, #{session => Session}
    ).

%% The details of `Msg` as the router holds them, as a JSON peer receives them
%% and as the decoder of a client reads them.
details_in_each_form(Msg) ->
    JSON = iolist_to_binary(bondy_wamp_encoding:encode(Msg, json)),
    {[Decoded], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, JSON),
    {
        bondy_wamp_message:details(Msg),
        lists:nth(4, bondy_wamp_json:decode(JSON)),
        bondy_wamp_message:details(Decoded)
    }.
