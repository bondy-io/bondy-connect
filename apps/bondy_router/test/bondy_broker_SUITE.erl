%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_broker_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("proper/include/proper.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_security.hrl").

-compile([export_all]).

-define(REALM, ~"com.example.test.broker").
-define(SECURE_REALM, ~"com.example.test.broker.secure").
-define(REVOKED_REALM, ~"com.example.test.broker.revoked").

all() ->
    [
        unsubscribe_of_an_unknown_id_is_an_error,
        a_session_cannot_unsubscribe_the_subscription_of_another,
        a_grant_does_not_let_a_session_unsubscribe_another,
        the_owner_unsubscribes_after_its_grants_are_revoked,
        a_retained_event_honours_the_session_lists,
        a_retained_cbor_payload_reaches_a_later_subscriber_as_it_arrived,
        a_retained_message_with_a_malformed_payload_is_skipped,
        a_retained_ppt_message_that_breaks_the_rule_is_skipped,
        an_event_names_the_session_of_the_publisher,
        welcome_announces_no_unimplemented_extension,
        subscribed_is_the_reply_to_subscribe,
        a_defect_in_the_fan_out_answers_the_publisher
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    _ = bondy_realm:create(#{
        uri => ?REALM,
        description => ~"broker test realm",
        security_enabled => false
    }),
    _ = bondy_realm:create(#{
        uri => ?SECURE_REALM,
        description => ~"broker test realm with security enabled",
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
        description => ~"broker test realm whose grants a case revokes",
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
%% UNSUBSCRIBE for an id that names no subscription
%% -----------------------------------------------------------------------------

%% The reply is an ERROR for the UNSUBSCRIBE whose message names the id in
%% decimal. Covers the ids on both sides of each byte boundary and 200 random
%% ids of the WAMP id range; every id is unknown because the session has no
%% subscription.
unsubscribe_of_an_unknown_id_is_an_error(_Config) ->
    Ctxt = client_context(),
    lists:foreach(
        fun(Id) -> ?assert(unknown_unsubscribe_is_an_error(Id, Ctxt)) end,
        [0, 39, 127, 128, 255, 256, 9007199254740992]
    ),
    ?assert(
        proper:quickcheck(
            ?FORALL(
                Id,
                range(0, 9007199254740992),
                unknown_unsubscribe_is_an_error(Id, Ctxt)
            ),
            [{numtests, 200}, {to_file, user}]
        )
    ).

unknown_unsubscribe_is_an_error(Id, Ctxt) ->
    ReqId = 7,
    ok = bondy_broker:forward(bondy_wamp_message:unsubscribe(ReqId, Id), Ctxt),
    receive
        {'$bondy_request', _, _, #error{} = Error} ->
            #error{
                request_type = ?UNSUBSCRIBE,
                request_id = ReqId,
                error_uri = ?WAMP_NO_SUCH_SUBSCRIPTION,
                args = [Message]
            } = Error,
            Expected = iolist_to_binary(
                io_lib:format(
                    "There are no subscriptions matching the id '~b'", [Id]
                )
            ),
            Expected =:= Message
    after 5000 ->
        false
    end.

%% -----------------------------------------------------------------------------
%% UNSUBSCRIBE for the subscription of another session
%% -----------------------------------------------------------------------------

%% Session B names the id of session A's subscription. B gets the ERROR of an
%% unknown id, A still receives the next event, and A can then unsubscribe.
%% The registry finds the entry under A's key and not under B's. Both sessions
%% are on this node, so the case does not cover a remote owner.
a_session_cannot_unsubscribe_the_subscription_of_another(_Config) ->
    owner_only(?REALM, false).

%% The same on a realm with security enabled where B holds the
%% `wamp.unsubscribe` grant on the topic.
a_grant_does_not_let_a_session_unsubscribe_another(_Config) ->
    owner_only(?SECURE_REALM, true).

owner_only(Realm, SecurityEnabled) ->
    Topic = ~"com.example.broker.owned",
    A = client_context(Realm, SecurityEnabled),
    B = client_context(Realm, SecurityEnabled),
    SubId = subscribe(1, #{}, Topic, A),

    KeyOf = fun(Ctxt) ->
        bondy_registry_entry:key_pattern(
            Realm, bondy_context:session_id(Ctxt), SubId
        )
    end,
    ?assertMatch({ok, _}, bondy_registry:lookup(subscription, KeyOf(A))),
    ?assertEqual(
        {error, not_found}, bondy_registry:lookup(subscription, KeyOf(B))
    ),

    ok = bondy_broker:forward(bondy_wamp_message:unsubscribe(2, SubId), B),
    receive
        {'$bondy_request', _, _, #error{} = Error} ->
            ?assertMatch(
                #error{
                    request_type = ?UNSUBSCRIBE,
                    request_id = 2,
                    error_uri = ?WAMP_NO_SUCH_SUBSCRIPTION
                },
                Error
            );
        {'$bondy_request', _, _, #unsubscribed{}} ->
            ct:fail(another_session_unsubscribed)
    after 5000 -> ct:fail(no_reply_to_b)
    end,

    ok = bondy_broker:forward(bondy_wamp_message:publish(3, #{}, Topic), B),
    receive
        {'$bondy_request', _, _, #event{subscription_id = SubId}} -> ok
    after 5000 -> ct:fail(a_lost_its_subscription)
    end,

    ok = bondy_broker:forward(bondy_wamp_message:unsubscribe(4, SubId), A),
    receive
        {'$bondy_request', _, _, #unsubscribed{request_id = 4}} -> ok
    after 5000 -> ct:fail(owner_could_not_unsubscribe)
    end,
    ?assertEqual(
        {error, not_found}, bondy_registry:lookup(subscription, Realm, SubId)
    ).

%% -----------------------------------------------------------------------------
%% UNSUBSCRIBE after the grants are revoked
%% -----------------------------------------------------------------------------

%% A revoked grant removes nothing from the registry, so the session must be
%% able to remove the subscription itself. It subscribes while it holds the
%% grants, every grant of the realm is then revoked, and its UNSUBSCRIBE still
%% answers UNSUBSCRIBED and removes the entry. A second session in the realm
%% still cannot subscribe, which shows the revocation took effect.
the_owner_unsubscribes_after_its_grants_are_revoked(_Config) ->
    Topic = ~"com.example.broker.revoked",
    A = client_context(?REVOKED_REALM, true),
    SubId = subscribe(1, #{}, Topic, A),
    ok = revoke_all(?REVOKED_REALM),

    B = client_context(?REVOKED_REALM, true),
    ok = bondy_broker:forward(bondy_wamp_message:subscribe(2, #{}, Topic), B),
    receive
        {'$bondy_request', _, _, #error{request_type = ?SUBSCRIBE} = Refused} ->
            ?assertMatch(#error{request_id = 2}, Refused)
    after 5000 -> ct:fail(revocation_did_not_take_effect)
    end,

    ok = bondy_broker:forward(bondy_wamp_message:unsubscribe(3, SubId), A),
    receive
        {'$bondy_request', _, _, #unsubscribed{request_id = 3}} -> ok;
        {'$bondy_request', _, _, #error{} = Error} -> ct:fail({refused, Error})
    after 5000 -> ct:fail(no_reply)
    end,
    ?assertEqual(
        {error, not_found},
        bondy_registry:lookup(subscription, ?REVOKED_REALM, SubId)
    ).

revoke_all(Realm) ->
    bondy_rbac:revoke(Realm, #{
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
    }).

%% -----------------------------------------------------------------------------
%% Retained events and the session lists of the publication
%% -----------------------------------------------------------------------------

%% A retained event reaches a later subscriber only if the publication would
%% have: not its publisher (`exclude_me`, the default), not a session in
%% `exclude`, and only a session in `eligible` when that list is present. Each
%% case has a subscriber that must receive the event, which arrives before the
%% check that the other received none. All sessions are on this node.
a_retained_event_honours_the_session_lists(_Config) ->
    P = client_context(),
    A = client_context(),
    B = client_context(),
    Id = fun(Ctxt) ->
        bondy_session_id:to_external(bondy_context:session_id(Ctxt))
    end,
    Suffix = integer_to_binary(erlang:unique_integer([positive])),
    Topic = fun(Name) ->
        <<"com.example.broker.retained.", Name/binary, ".", Suffix/binary>>
    end,
    lists:foreach(
        fun({Name, Opts, Refused, Served}) ->
            T = Topic(Name),
            ok = bondy_broker:forward(
                bondy_wamp_message:publish(1, Opts#{retain => true}, T, [Name]),
                P
            ),
            RefusedSub = subscribe_retained(T, Refused),
            ServedSub = subscribe_retained(T, Served),
            receive
                {'$bondy_request', _, _, #event{subscription_id = ServedSub}} ->
                    ok
            after 5000 -> ct:fail({no_retained_event, Name})
            end,
            receive
                {'$bondy_request', _, _, #event{subscription_id = RefusedSub}} ->
                    ct:fail({retained_event_to_a_refused_session, Name})
            after 200 -> ok
            end
        end,
        [
            {~"exclude_me", #{}, P, A},
            {~"exclude", #{exclude => [Id(A)]}, A, B},
            {~"eligible", #{eligible => [Id(A)]}, B, A},
            {~"include_me", #{exclude_me => false, exclude => [Id(B)]}, B, P}
        ]
    ).

subscribe_retained(Topic, Ctxt) ->
    subscribe(2, #{get_retained => true}, Topic, Ctxt).

%% A CBOR publication retained with its payload as it arrived is stored in the
%% shape every release reads, `{cbor, Tail}` (read back from the store), and a
%% later subscriber receives the payload a live subscriber received: the same
%% tail bytes and item count, so the same EVENT payload bytes on the wire.
a_retained_cbor_payload_reaches_a_later_subscriber_as_it_arrived(_Config) ->
    T =
        <<"com.example.broker.retained.cbor.",
            (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    P = client_context(),
    LiveSub = subscribe(1, #{}, T, client_context()),
    M = bondy_wamp_message:publish(
        1, #{retain => true}, T, [~"retained"], #{~"k" => 1}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, cbor)),
    {[Publish], <<>>} = bondy_wamp_encoding:decode({ws, binary, cbor}, Bin),
    {cbor, Tail, 2} = bondy_wamp_message:partial(Publish),
    ok = bondy_broker:forward(Publish, P),
    Live = receive_event(LiveSub),
    %% `partial` is the 8th element of `#bondy_retained_message{}`.
    ?assertEqual(
        {cbor, Tail}, element(8, bondy_retained_message:get(?REALM, T))
    ),
    Retained = receive_event(subscribe_retained(T, client_context())),
    ?assertEqual({cbor, Tail, 2}, bondy_wamp_message:partial(Live)),
    ?assertEqual({cbor, Tail, 2}, bondy_wamp_message:partial(Retained)),
    Wire = iolist_to_binary(bondy_wamp_encoding:encode(Retained, cbor)),
    ?assertEqual(Tail, binary:part(Wire, byte_size(Wire), -byte_size(Tail))),
    ?assertMatch(
        [?EVENT, _, _, #{~"retained" := true}, [~"retained"], #{~"k" := 1}],
        bondy_wamp_cbor:decode(Wire)
    ).

%% A stored payload that fails the WAMP ingress check (one item, then garbage)
%% is skipped for a later subscriber, which stays subscribed and receives the
%% next live event. `put/4` stores the tail the way the broker does, so the
%% record is the one a corrupted store would hold.
a_retained_message_with_a_malformed_payload_is_skipped(_Config) ->
    T =
        <<"com.example.broker.retained.malformed.",
            (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    Event = #event{
        subscription_id = 1,
        publication_id = 1,
        details = #{},
        partial = {cbor, <<16#81, 1, 16#FF>>, 1}
    },
    ok = bondy_retained_message:put(?REALM, T, Event, #{}),
    Sub = subscribe_retained(T, client_context()),
    receive
        {'$bondy_request', _, _, #event{subscription_id = Sub} = Unexpected} ->
            ct:fail({malformed_retained_event_sent, Unexpected})
    after 500 ->
        ok
    end,
    ok = bondy_broker:forward(
        bondy_wamp_message:publish(1, #{}, T, [~"live"]), client_context()
    ),
    ?assertMatch(#event{args = [~"live"]}, receive_event(Sub)).

%% A retained event whose details carry `ppt_scheme` and whose stored payload
%% is `[1, 2]`, which a release before the ingress PPT check could store from
%% a JSON or CBOR publisher, is skipped for a later subscriber, which stays
%% subscribed and receives the next live event. Before, the event was sent,
%% and its encode for a subscriber of another encoding raised. The subscriber
%% here is in-VM: the skip is decided before any encode.
a_retained_ppt_message_that_breaks_the_rule_is_skipped(_Config) ->
    T =
        <<"com.example.broker.retained.ppt.",
            (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    Event = #event{
        subscription_id = 1,
        publication_id = 1,
        details = #{ppt_scheme => ~"x"},
        partial = {json, <<"[1,2]]">>}
    },
    ok = bondy_retained_message:put(?REALM, T, Event, #{}),
    Sub = subscribe_retained(T, client_context()),
    receive
        {'$bondy_request', _, _, #event{subscription_id = Sub} = Unexpected} ->
            ct:fail({ppt_retained_event_sent, Unexpected})
    after 500 ->
        ok
    end,
    ok = bondy_broker:forward(
        bondy_wamp_message:publish(1, #{}, T, [~"live"]), client_context()
    ),
    ?assertMatch(#event{args = [~"live"]}, receive_event(Sub)).

receive_event(SubscriptionId) ->
    receive
        {'$bondy_request', _, _, #event{subscription_id = SubscriptionId} = E} ->
            E
    after 5000 ->
        ct:fail({no_event, SubscriptionId})
    end.

%% -----------------------------------------------------------------------------
%% Publisher disclosure
%% -----------------------------------------------------------------------------

%% The EVENT carries the publisher's cluster-wide session id as
%% `_publisher_guid`, beside the WAMP session id in `publisher`, and no key
%% that starts with `x_`. Checked in the router's message, in its JSON form
%% and in what a client's decoder keeps. Both sessions are on this node.
an_event_names_the_session_of_the_publisher(_Config) ->
    Topic = ~"com.example.broker.disclosed",
    Subscriber = client_context(),
    Publisher = client_context(),
    Guid = bondy_context:session_id(Publisher),
    _ = subscribe(1, #{}, Topic, Subscriber),
    ok = bondy_broker:forward(
        bondy_wamp_message:publish(2, #{}, Topic), Publisher
    ),
    Event =
        receive
            {'$bondy_request', _, _, #event{} = M} -> M
        after 5000 -> ct:fail(no_event)
        end,
    {Details, Wire, Read} = details_in_each_form(Event),
    ?assertMatch(
        #{
            '_publisher_guid' := Guid,
            publisher := _
        },
        Details
    ),
    ?assertEqual(Guid, maps:get(~"_publisher_guid", Wire, undefined)),
    ?assertEqual(Guid, maps:get('_publisher_guid', Read, undefined)),
    ?assertEqual(~"anonymous", maps:get(~"publisher_authrole", Wire, none)),
    ?assertEqual([], [K || <<"x_", _/binary>> = K <- maps:keys(Wire)]),

    %% A publisher with no role discloses none: the key is absent.
    NoRole = client_context(?REALM, false, []),
    ok = bondy_broker:forward(
        bondy_wamp_message:publish(3, #{}, Topic), NoRole
    ),
    {_, NoRoleWire, _} =
        receive
            {'$bondy_request', _, _, #event{} = E} -> details_in_each_form(E)
        after 5000 -> ct:fail(no_event)
        end,
    ?assertEqual(none, maps:get(~"publisher_authrole", NoRoleWire, none)),
    ?assertMatch(#{~"publisher" := _}, NoRoleWire).

%% -----------------------------------------------------------------------------
%% The broker features of WELCOME
%% -----------------------------------------------------------------------------

%% WELCOME does not announce `acknowledge_event_received` or
%% `acknowledge_subscriber_received`: neither is a WAMP feature, neither starts
%% with an underscore, and Bondy implements neither. A client that announces
%% one in HELLO still gets a session, which has the feature off.
welcome_announces_no_unimplemented_extension(_Config) ->
    #{broker := #{features := Features}} = bondy_router:roles(),
    Extensions = [acknowledge_event_received, acknowledge_subscriber_received],
    ?assertEqual(#{}, maps:with(Extensions, Features)),

    Session = bondy_session:new(?REALM, #{
        peer => {{127, 0, 0, 1}, 10994},
        authid => anonymous,
        authmethod => ?WAMP_ANON_AUTH,
        is_anonymous => true,
        security_enabled => false,
        authroles => [~"anonymous"],
        roles => #{
            subscriber => #{
                features => #{acknowledge_subscriber_received => true}
            },
            publisher => #{features => #{acknowledge_event_received => true}}
        }
    }),
    ?assertMatch(
        #{
            subscriber := #{
                features := #{acknowledge_subscriber_received := false}
            },
            publisher := #{features := #{acknowledge_event_received := false}}
        },
        bondy_session:roles(Session)
    ).

%% -----------------------------------------------------------------------------
%% SUBSCRIBED is the reply to SUBSCRIBE
%% -----------------------------------------------------------------------------

%% The broker returns SUBSCRIBED to the subscriber's process and does not send
%% it as a message, for a new subscription and for one that already exists
%% (the same id). The subscriber's process writes a reply before it reads its
%% mailbox, so no EVENT of the subscription, which arrives as a message, can
%% be ahead of it. The order on a connection is covered by
%% `bondy_wamp_protocol_SUITE:an_acknowledgement_precedes_what_it_announces`,
%% and an HTTP transport, which gets SUBSCRIBED in its queue, by
%% `bondy_http_longpoll_SUITE:subscribed_precedes_the_first_event`.
subscribed_is_the_reply_to_subscribe(_Config) ->
    Topic = ~"com.example.broker.reply",
    Ctxt = client_context(),
    Id = subscribe(1, #{}, Topic, Ctxt),
    ?assertEqual(Id, subscribe(2, #{}, Topic, Ctxt)),
    receive
        {'$bondy_request', _, _, #subscribed{}} ->
            ct:fail(subscribed_sent_as_a_message)
    after 200 -> ok
    end.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% Subscribes and returns the subscription id of the SUBSCRIBED the broker
%% returns.
subscribe(ReqId, Opts, Topic, Ctxt) ->
    {reply, #subscribed{request_id = ReqId, subscription_id = Id}} =
        bondy_broker:forward(
            bondy_wamp_message:subscribe(ReqId, Opts, Topic), Ctxt
        ),
    Id.

%% The context of a session whose transport is the calling process.
client_context() ->
    client_context(?REALM, false).

client_context(Realm, SecurityEnabled) ->
    client_context(Realm, SecurityEnabled, [~"anonymous"]).

client_context(Realm, SecurityEnabled, Authroles) ->
    Session0 = bondy_session:new(Realm, #{
        peer => {{127, 0, 0, 1}, 10994},
        authid => anonymous,
        authmethod => ?WAMP_ANON_AUTH,
        is_anonymous => true,
        security_enabled => SecurityEnabled,
        authroles => Authroles,
        roles => #{subscriber => #{}, publisher => #{}}
    }),
    {ok, Session} = bondy_session:store(Session0),
    bondy_context:new(
        bondy_session:peer(Session), {ws, text, json}, #{session => Session}
    ).

%% The details of the EVENT `Msg` as the router holds them, as a JSON peer receives them
%% and as the decoder of a client reads them.
details_in_each_form(Msg) ->
    JSON = iolist_to_binary(bondy_wamp_encoding:encode(Msg, json)),
    {[Decoded], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, JSON),
    {
        Msg#event.details,
        lists:nth(4, bondy_wamp_json:decode(JSON)),
        Decoded#event.details
    }.

%% -----------------------------------------------------------------------------
%% A defect in the fan-out
%% -----------------------------------------------------------------------------

%% A PUBLISH carrying a hand-built partial that does not decode (set past
%% ingress) is routed from a local publisher to ten JSON subscribers (the
%% broker's form threshold). Building the JSON form raises in the fan-out,
%% before the first subscriber is sent to: the publisher gets the ERROR of
%% `forward/2`'s catch (the PUBLISH asked for no acknowledgement) and no
%% subscriber gets an EVENT. The same partial published to nine JSON
%% subscribers builds no form: each gets the original PUBLISH's EVENT (its
%% transport would meet the defect), and the publisher gets no ERROR. All
%% contexts deliver to this process. Mutations: threshold nine, the second
%% publication gives no EVENT and an ERROR; never build a form, the first
%% gives ten EVENTs.
a_defect_in_the_fan_out_answers_the_publisher(_Config) ->
    Ten = ~"com.example.broker.fan_out_defect.ten",
    Nine = ~"com.example.broker.fan_out_defect.nine",
    Pub = client_context(),
    _ = [
        subscribe(1, #{}, Topic, encoding_context(json))
     || {Topic, N} <- [{Ten, 10}, {Nine, 9}], _ <- lists:seq(1, N)
    ],
    Partial = {cbor, <<16#59, 0>>, 1},
    Publish = fun(ReqId, Topic) ->
        M = bondy_wamp_message:publish(ReqId, #{}, Topic),
        ok = bondy_broker:forward(
            bondy_wamp_message:set_partial(M, Partial), Pub
        )
    end,
    ok = Publish(9, Ten),
    receive
        {'$bondy_request', _, _, #error{} = Error} ->
            ?assertMatch(#error{request_type = ?PUBLISH, request_id = 9}, Error)
    after 5000 -> ct:fail(no_error_for_the_publisher)
    end,
    ok = assert_no_event(),
    ok = Publish(10, Nine),
    [
        receive
            {'$bondy_request', _, _, #event{} = Event} ->
                ?assertEqual(Partial, Event#event.partial)
        after 5000 -> ct:fail(missing_event)
        end
     || _ <- lists:seq(1, 9)
    ],
    ok = assert_no_event(),
    receive
        {'$bondy_request', _, _, #error{} = Unexpected} ->
            ct:fail({unexpected_error, Unexpected})
    after 0 -> ok
    end.

assert_no_event() ->
    receive
        {'$bondy_request', _, _, #event{} = Event} ->
            ct:fail({unexpected_event, Event})
    after 500 -> ok
    end.

%% The context of a session of encoding `Enc` whose transport is the calling
%% process.
encoding_context(Enc) ->
    Session0 = bondy_session:new(?REALM, #{
        peer => {{127, 0, 0, 1}, 10994},
        authid => anonymous,
        authmethod => ?WAMP_ANON_AUTH,
        is_anonymous => true,
        security_enabled => false,
        authroles => [~"anonymous"],
        roles => #{subscriber => #{}, publisher => #{}},
        encoding => Enc
    }),
    {ok, Session} = bondy_session:store(Session0),
    bondy_context:new(
        bondy_session:peer(Session), {ws, text, Enc}, #{session => Session}
    ).
