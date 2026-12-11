%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_rbac_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_security.hrl").

-define(U1, <<"user_1">>).
-define(U2, <<"user_2">>).
-define(U3, <<"user_3">>).

-compile([nowarn_export_all, export_all]).

all() ->
    [
        test_1,
        a_refusal_names_its_cause_over_wamp,
        test_grants,
        group_topsort_error,
        group_topsort,
        prototype_1,

        is_reserved_name_atoms,
        is_reserved_name_binaries,
        is_reserved_name_non_reserved,
        normalise_name_casefold,
        request_v1_format,
        request_v2_format,
        grant_revoke_lifecycle,
        partial_revoke,
        grant_deduplication,
        grant_unknown_role_error,
        revoke_user_grants,
        revoke_group_grants,
        exact_match_grant,
        a_prefix_grant_matches_as_wamp_does,
        wildcard_match_grant,
        mixed_match_strategies,
        user_specific_grants,
        anonymous_context_authorization,
        anonymous_permission_denied_message,
        revoke_from_anonymous,
        grant_to_anonymous_after_another_role,
        context_refresh_after_epoch,
        explicit_groups_oidc,
        explicit_groups_exclude_local_memberships,
        nested_group_inheritance_deep,
        explicit_groups_deep_inheritance,
        externalize_grant_formats,
        group_deletion_cascades_grants,
        a_grant_on_any_is_refused,
        an_add_needs_its_realm,
        leftovers_can_be_removed_without_their_realm,
        a_create_into_leftovers_is_refused,
        a_refused_create_leaves_nothing,
        oauth2_groups_are_built_in,
        a_grant_on_a_built_in_group_applies,
        a_prototype_grant_on_a_built_in_group_applies,
        a_stored_oauth2_group_wins,
        a_prototype_oauth2_group_wins,
        a_refused_grant_names_its_reason,
        a_listed_grant_revokes_that_grant,
        a_grant_to_all_in_a_list_reaches_every_user,
        a_listed_grant_of_all_or_anonymous_revokes_it,
        deleting_a_group_writes_only_its_children,
        a_parent_change_that_changes_nothing_writes_nothing,
        a_refused_parent_change_answers_an_error,
        the_empty_prefix_grant_covers_every_uri,
        a_stored_grant_on_any_is_not_read,
        reverse_grants_on_resource,
        reverse_grants_drop_on_revoke,
        recreated_group_inherits_nothing,
        every_publishing_table_has_a_live_subscriber,
        security_disabled_allows_all,
        claim_identities_are_subject_to_sources,
        session_rbac_invalidated_on_revoke,
        session_rbac_invalidated_on_grant_to_all,
        session_rbac_invalidated_on_group_inheritance_change
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    RealmUri = <<"com.example.test.rbac">>,
    ok = add_realm(RealmUri),

    [{realm_uri, RealmUri} | Config].

end_per_suite(Config) ->
    {save_config, Config}.

add_realm(RealmUri) ->
    add_realm(RealmUri, undefined).

add_realm(RealmUri, Prototype) ->
    Config = #{
        uri => RealmUri,
        description => <<"A test realm">>,
        authmethods => [
            ?TRUST_AUTH
        ],
        prototype_uri => Prototype,
        security_enabled => true,
        groups => [
            #{
                name => <<"com.thing.system.service">>,
                groups => [],
                meta => #{}
            },
            #{
                name => <<"com.thing.system.other">>,
                groups => [],
                meta => #{}
            }
        ],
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
                roles => [
                    <<"com.thing.system.service">>,
                    <<"com.thing.system.other">>,
                    ?U3
                ]
            },
            #{
                permissions => [
                    <<"wamp.subscribe">>,
                    <<"wamp.unsubscribe">>,
                    <<"wamp.call">>,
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
                groups => [<<"com.thing.system.service">>],
                meta => #{}
            },
            #{
                username => ?U2,
                groups => [],
                meta => #{}
            },
            #{
                username => ?U3,
                groups => [],
                meta => #{}
            }
        ],
        sources => [
            #{
                usernames => [?U1],
                authmethod => ?TRUST_AUTH,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => [?U2],
                authmethod => ?TRUST_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    },
    _ = bondy_realm:create(Config),
    ok.

test_1(Config) ->
    RealmUri = ?config(realm_uri, Config),
    Peer = {{127, 0, 0, 0}, 52000},
    SessionOpts = #{
        is_anonymous => false,
        security_enabled => bondy_realm:is_security_enabled(RealmUri),
        roles => #{
            caller => #{
                features => #{
                    call_timeout => true,
                    caller_identification => true,
                    call_trustlevels => true,
                    call_canceling => true,
                    progressive_call_results => false
                }
            }
        }
    },
    U1Ctxt = #{
        realm_uri => RealmUri,
        security_enabled => true,
        authid => ?U1,
        session => bondy_session:new(
            RealmUri, SessionOpts#{authid => ?U1, peer => Peer}
        )
    },
    U2Ctxt = #{
        realm_uri => RealmUri,
        security_enabled => true,
        authid => ?U2,
        session => bondy_session:new(
            RealmUri, SessionOpts#{authid => ?U2, peer => Peer}
        )
    },
    U3Ctxt = #{
        realm_uri => RealmUri,
        security_enabled => true,
        authid => ?U3,
        session => bondy_session:new(
            RealmUri, SessionOpts#{authid => ?U3, peer => Peer}
        )
    },

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.my.call">>, U1Ctxt),
        "U1 can register"
    ),

    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.my.call">>, U2Ctxt),
        "U2 cannot register"
    ),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.my.call">>, U3Ctxt),
        "U3 can register"
    ).

test_grants(_) ->
    Uri = <<"com.example.foo">>,
    Data = #{
        uri => Uri,
        authmethods => [
            <<"wampcra">>, <<"anonymous">>, <<"password">>, <<"cryptosign">>
        ],
        security_enabled => true,
        users => [
            #{
                username => <<"urn:user:admin">>,
                authorized_keys => [
                    <<"1766c9e6ec7d7b354fd7a2e4542753a23cae0b901228305621e5b8713299ccdd">>
                ],
                groups => [
                    <<"urn:group:system:admin">>
                ]
            },
            #{
                username => <<"urn:user:device_registry">>,
                authorized_keys => [
                    <<"1766c9e6ec7d7b354fd7a2e4542753a23cae0b901228305621e5b8713299ccdd">>
                ],
                groups => [
                    <<"urn:group:system:service:device_registry">>
                ]
            },
            #{
                username => <<"urn:user:account">>,
                authorized_keys => [
                    <<"1766c9e6ec7d7b354fd7a2e4542753a23cae0b901228305621e5b8713299ccdd">>
                ],
                groups => [
                    <<"urn:group:system:service:account">>
                ]
            },
            #{
                username => <<"device_registry_test">>,
                password => <<"Password123">>,
                authorized_keys => [
                    <<"1766c9e6ec7d7b354fd7a2e4542753a23cae0b901228305621e5b8713299ccdd">>
                ],
                groups => [
                    <<"urn:group:device_manager">>,
                    <<"urn:group:system:admin">>
                ]
            }
        ],
        groups => [
            #{
                name => <<"urn:group:system:service:device_registry">>,
                groups => [
                    <<"urn:group:system:service">>
                ]
            },
            #{
                name => <<"urn:group:system:service:account">>,
                groups => [
                    <<"urn:group:system:service">>
                ]
            },
            #{
                name => <<"urn:group:device_manager">>,
                groups => []
            },
            #{
                name => <<"urn:group:system:admin">>,
                groups => []
            },
            #{
                name => <<"urn:group:system:admin">>,
                groups => []
            },
            #{
                name => <<"urn:group:system:service">>,
                groups => []
            }
        ],
        sources => [
            #{
                usernames => <<"all">>,
                authmethod => <<"wampcra">>,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => <<"all">>,
                authmethod => <<"cryptosign">>,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => <<"all">>,
                authmethod => <<"trust">>,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => [<<"anonymous">>],
                authmethod => <<"anonymous">>,
                cidr => <<"0.0.0.0/0">>
            }
        ],
        grants => [
            #{
                permissions => [
                    <<"wamp.call">>,
                    <<"wamp.cancel">>,
                    <<"wamp.subscribe">>,
                    <<"wamp.unsubscribe">>
                ],
                resources => [
                    #{uri => <<"bondy.">>, match => <<"prefix">>},
                    #{uri => <<"wamp.">>, match => <<"prefix">>}
                ],
                roles => [
                    <<"urn:group:system:admin">>,
                    <<"urn:group:device_manager">>
                ]
            },
            #{
                permissions => [
                    <<"wamp.call">>,
                    <<"wamp.cancel">>,
                    <<"wamp.subscribe">>,
                    <<"wamp.unsubscribe">>
                ],
                resources => [
                    #{uri => <<"bondy.">>, match => <<"prefix">>},
                    #{uri => <<"wamp.">>, match => <<"prefix">>}
                ],
                roles => [
                    <<"urn:group:system:service">>
                ]
            },
            #{
                permissions => [
                    <<"wamp.call">>
                ],
                resources => [
                    #{uri => <<"bondy.">>, match => <<"prefix">>}
                ],
                roles => [<<"anonymous">>]
            }
        ]
    },
    _ = bondy_realm:create(Data),
    C = bondy_rbac:get_context(Uri, <<"device_registry_test">>),

    ?assertMatch(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"bondy.realm.list">>, C)
    ).

group_topsort_error(_) ->
    Groups = [
        bondy_rbac_group:new(G)
     || G <- [
            #{
                name => <<"a">>,
                groups => [<<"b">>],
                meta => #{}
            },
            #{
                name => <<"b">>,
                groups => [<<"a">>],
                meta => #{}
            }
        ]
    ],
    ?assertError(
        {cycle, [<<"b">>, <<"a">>]},
        [maps:get(name, G) || G <- bondy_rbac_group:topsort(Groups)]
    ).

group_topsort(_) ->
    Groups = [
        bondy_rbac_group:new(G)
     || G <- [
            #{
                name => <<"a">>,
                groups => [<<"z">>],
                meta => #{}
            },
            #{
                name => <<"b">>,
                groups => [<<"a">>],
                meta => #{}
            },
            #{
                name => <<"c">>,
                groups => [<<"d">>, <<"b">>],
                meta => #{}
            },
            #{
                name => <<"d">>,
                groups => [<<"z">>],
                meta => #{}
            }
        ]
    ],

    {_, L} = lists:foldl(
        fun(X, {Cnt, Acc}) ->
            NewCnt = Cnt + 1,
            {NewCnt, [{maps:get(name, X), NewCnt} | Acc]}
        end,
        {1, []},
        bondy_rbac_group:topsort(Groups)
    ),
    Map = maps:from_list(L),

    ?assert(
        maps:get(<<"a">>, Map) < maps:get(<<"b">>, Map)
    ),
    ?assert(
        maps:get(<<"b">>, Map) < maps:get(<<"c">>, Map)
    ),
    ?assert(
        maps:get(<<"d">>, Map) < maps:get(<<"c">>, Map)
    ).

prototype_1(_) ->
    Config = #{
        uri => <<"prototype_1.proto">>,
        authmethods => [
            ?TRUST_AUTH
        ],
        is_prototype => true,
        prototype_uri => undefined,
        security_enabled => true,
        groups => [
            #{
                name => <<"prototype_group_a">>,
                groups => [<<"prototype_group_b">>, <<"prototype_group_c">>]
            },
            #{
                name => <<"prototype_group_b">>
            },
            #{
                name => <<"prototype_group_c">>
            }
        ],
        grants => [
            #{
                permissions => [
                    <<"test.permission">>
                ],
                uri => <<"bar">>,
                match => <<"exact">>,
                roles => [<<"prototype_group_b">>]
            },
            #{
                permissions => [
                    <<"test.permission">>
                ],
                uri => <<"foo">>,
                match => <<"exact">>,
                roles => <<"all">>
            }
        ]
    },
    _ = bondy_realm:create(Config),

    Uri = <<"prototype_1.child">>,
    _ = add_realm(Uri, <<"prototype_1.proto">>),

    C1 = bondy_rbac:get_context(Uri, ?U1),
    ?assertMatch(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"any_procedure">>, C1),
        "Allowed by child realm"
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"test.permission">>, <<"foo">>, C1),
        "Allowed by proto. Grants to 'all' are merged between proto and child"
    ),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"test.permission">>, <<"bar">>, C1),
        "U1 should not yet have permission"
    ),

    ?assertMatch(
        ok,
        bondy_rbac_user:add_group(Uri, ?U1, <<"prototype_group_a">>)
    ),

    C2 = bondy_rbac:get_context(Uri, ?U1),

    ?assertMatch(
        ok,
        bondy_rbac:authorize(<<"test.permission">>, <<"bar">>, C2),
        "U1 should now have permission via prototypical inheritance"
    ),

    _ = bondy_rbac_group:add(
        Uri, bondy_rbac_group:new(#{name => <<"prototype_group_b">>})
    ),

    C3 = bondy_rbac:get_context(Uri, ?U1),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"test.permission">>, <<"bar">>, C3),
        "U1 should no longer have permission via prototypical inheritance, because we have overridden prototype_group_b"
    ).

%% =============================================================================
%% is_reserved_name / normalise_name
%% =============================================================================

is_reserved_name_atoms(_) ->
    ?assert(bondy_rbac:is_reserved_name(all)),
    ?assert(bondy_rbac:is_reserved_name(anonymous)),
    ?assert(bondy_rbac:is_reserved_name(any)),
    ?assert(bondy_rbac:is_reserved_name(on)),
    ?assert(bondy_rbac:is_reserved_name(to)),
    ?assert(bondy_rbac:is_reserved_name(from)),
    ?assertNot(bondy_rbac:is_reserved_name(foobar)),
    ?assertNot(bondy_rbac:is_reserved_name(admin)).

is_reserved_name_binaries(_) ->
    ?assert(bondy_rbac:is_reserved_name(<<"all">>)),
    ?assert(bondy_rbac:is_reserved_name(<<"anonymous">>)),
    ?assert(bondy_rbac:is_reserved_name(<<"any">>)),
    ?assert(bondy_rbac:is_reserved_name(<<"on">>)),
    ?assert(bondy_rbac:is_reserved_name(<<"to">>)),
    ?assert(bondy_rbac:is_reserved_name(<<"from">>)),
    ?assertNot(bondy_rbac:is_reserved_name(<<"not_a_reserved_name_xyz123">>)).

is_reserved_name_non_reserved(_) ->
    ?assertNot(bondy_rbac:is_reserved_name(<<"admin">>)),
    ?assertNot(bondy_rbac:is_reserved_name(<<"my_group">>)),
    ?assertNot(bondy_rbac:is_reserved_name(<<"com.example.service">>)),
    ?assertError(invalid_name, bondy_rbac:is_reserved_name(123)).

normalise_name_casefold(_) ->
    ?assertEqual(<<"hello">>, bondy_rbac:normalise_name(<<"Hello">>)),
    ?assertEqual(<<"hello">>, bondy_rbac:normalise_name(<<"HELLO">>)),
    ?assertEqual(<<"hello">>, bondy_rbac:normalise_name(<<"hello">>)),
    Name = <<"MiXeD_CaSe">>,
    N1 = bondy_rbac:normalise_name(Name),
    N2 = bondy_rbac:normalise_name(N1),
    ?assertEqual(N1, N2).

%% =============================================================================
%% REQUEST VALIDATION
%% =============================================================================

request_v1_format(_) ->
    Data = #{
        <<"permissions">> => [<<"wamp.call">>],
        <<"uri">> => <<"com.example.">>,
        <<"match">> => <<"prefix">>,
        <<"roles">> => [<<"my_group">>]
    },
    Req = bondy_rbac:request(Data),
    ?assertMatch(#{type := request}, Req),
    ?assertEqual([<<"wamp.call">>], maps:get(permissions, Req)),
    ?assertEqual([<<"my_group">>], maps:get(roles, Req)),
    ?assertMatch(
        [{<<"com.example.">>, <<"prefix">>}], maps:get(resources, Req)
    ).

request_v2_format(_) ->
    Data = #{
        <<"permissions">> => [<<"wamp.call">>, <<"wamp.subscribe">>],
        <<"resources">> => [
            #{<<"uri">> => <<"com.foo.">>, <<"match">> => <<"prefix">>},
            #{<<"uri">> => <<"com.bar.baz">>, <<"match">> => <<"exact">>}
        ],
        <<"roles">> => [<<"admin">>]
    },
    Req = bondy_rbac:request(Data),
    ?assertMatch(#{type := request}, Req),
    ?assertEqual(
        [<<"wamp.call">>, <<"wamp.subscribe">>],
        maps:get(permissions, Req)
    ),
    Resources = maps:get(resources, Req),
    ?assertEqual(2, length(Resources)),
    ?assert(lists:member({<<"com.foo.">>, <<"prefix">>}, Resources)),
    ?assert(lists:member({<<"com.bar.baz">>, <<"exact">>}, Resources)).

%% =============================================================================
%% GRANT / REVOKE LIFECYCLE
%% =============================================================================

grant_revoke_lifecycle(_) ->
    Uri = <<"com.test.grant_revoke_lifecycle">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"testers">>}],
        users => [#{username => <<"tester_1">>, groups => [<<"testers">>]}]
    }),

    ok = bondy_rbac:grant(Uri, #{
        <<"permissions">> => [<<"wamp.call">>],
        <<"uri">> => <<"com.api.">>,
        <<"match">> => <<"prefix">>,
        <<"roles">> => [<<"testers">>]
    }),

    C1 = bondy_rbac:get_context(Uri, <<"tester_1">>),
    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.call">>, <<"com.api.foo">>, C1)
    ),

    ok = bondy_rbac:revoke(Uri, #{
        <<"permissions">> => [<<"wamp.call">>],
        <<"uri">> => <<"com.api.">>,
        <<"match">> => <<"prefix">>,
        <<"roles">> => [<<"testers">>]
    }),

    C2 = bondy_rbac:get_context(Uri, <<"tester_1">>),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.api.foo">>, C2)
    ).

partial_revoke(_) ->
    Uri = <<"com.test.partial_revoke">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"devs">>}],
        users => [#{username => <<"dev_1">>, groups => [<<"devs">>]}]
    }),

    ok = bondy_rbac:grant(Uri, #{
        <<"permissions">> => [<<"wamp.call">>, <<"wamp.register">>],
        <<"uri">> => <<"com.svc.">>,
        <<"match">> => <<"prefix">>,
        <<"roles">> => [<<"devs">>]
    }),

    C1 = bondy_rbac:get_context(Uri, <<"dev_1">>),
    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.call">>, <<"com.svc.a">>, C1)
    ),
    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.register">>, <<"com.svc.a">>, C1)
    ),

    ok = bondy_rbac:revoke(Uri, #{
        <<"permissions">> => [<<"wamp.register">>],
        <<"uri">> => <<"com.svc.">>,
        <<"match">> => <<"prefix">>,
        <<"roles">> => [<<"devs">>]
    }),

    C2 = bondy_rbac:get_context(Uri, <<"dev_1">>),
    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.call">>, <<"com.svc.a">>, C2)
    ),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.svc.a">>, C2)
    ).

grant_deduplication(_) ->
    Uri = <<"com.test.dedup">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"ops">>}],
        users => [#{username => <<"op_1">>, groups => [<<"ops">>]}]
    }),

    Grant = #{
        <<"permissions">> => [<<"wamp.call">>],
        <<"uri">> => <<"com.dup.">>,
        <<"match">> => <<"prefix">>,
        <<"roles">> => [<<"ops">>]
    },

    ok = bondy_rbac:grant(Uri, Grant),
    ok = bondy_rbac:grant(Uri, Grant),

    Grants = bondy_rbac:group_grants(Uri, <<"ops">>),
    PermLists = [Perms || {_, Perms} <- Grants],
    lists:foreach(
        fun(Perms) ->
            ?assertEqual(lists:usort(Perms), Perms)
        end,
        PermLists
    ).

grant_unknown_role_error(_) ->
    Uri = <<"com.test.unknown_role">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH]
    }),

    Result = bondy_rbac:grant(Uri, #{
        <<"permissions">> => [<<"wamp.call">>],
        <<"uri">> => <<"com.x.">>,
        <<"match">> => <<"prefix">>,
        <<"roles">> => [<<"nonexistent_role">>]
    }),
    ?assertMatch({error, {unknown_roles, [<<"nonexistent_role">>]}}, Result).

revoke_user_grants(_) ->
    Uri = <<"com.test.revoke_user">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        users => [#{username => <<"revoke_me">>}],
        grants => [
            #{
                permissions => [<<"wamp.call">>, <<"wamp.register">>],
                uri => <<"">>,
                match => <<"prefix">>,
                roles => [<<"revoke_me">>]
            }
        ]
    }),

    C1 = bondy_rbac:get_context(Uri, <<"revoke_me">>),
    ?assertEqual(ok, bondy_rbac:authorize(<<"wamp.call">>, <<"anything">>, C1)),

    ok = bondy_rbac:revoke_user(Uri, <<"revoke_me">>),

    C2 = bondy_rbac:get_context(Uri, <<"revoke_me">>),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, <<"anything">>, C2)
    ).

revoke_group_grants(_) ->
    Uri = <<"com.test.revoke_group">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"doomed">>}],
        users => [#{username => <<"member_1">>, groups => [<<"doomed">>]}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"">>,
                match => <<"prefix">>,
                roles => [<<"doomed">>]
            }
        ]
    }),

    C1 = bondy_rbac:get_context(Uri, <<"member_1">>),
    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.call">>, <<"any_uri">>, C1)
    ),

    ok = bondy_rbac:revoke_group(Uri, <<"doomed">>),

    C2 = bondy_rbac:get_context(Uri, <<"member_1">>),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, <<"any_uri">>, C2)
    ).

%% =============================================================================
%% MATCH STRATEGIES
%% =============================================================================

exact_match_grant(_) ->
    Uri = <<"com.test.exact_match">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"exact_g">>}],
        users => [#{username => <<"exact_u">>, groups => [<<"exact_g">>]}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.my.procedure">>,
                match => <<"exact">>,
                roles => [<<"exact_g">>]
            }
        ]
    }),

    C = bondy_rbac:get_context(Uri, <<"exact_u">>),

    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.call">>, <<"com.my.procedure">>, C)
    ),

    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.my.procedure.sub">>, C)
    ),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.my.other">>, C)
    ).

a_prefix_grant_matches_as_wamp_does(_) ->
    Uri = <<"com.test.prefix_grant">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"pfx_g">>}],
        users => [#{username => <<"pfx_u">>, groups => [<<"pfx_g">>]}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.app.order">>,
                match => <<"prefix">>,
                roles => [<<"pfx_g">>]
            },
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.app.invoice.">>,
                match => <<"prefix">>,
                roles => [<<"pfx_g">>]
            }
        ]
    }),

    C = bondy_rbac:get_context(Uri, <<"pfx_u">>),
    Call = fun(Procedure) ->
        try
            bondy_rbac:authorize(<<"wamp.call">>, Procedure, C)
        catch
            error:{not_authorized, _} -> not_authorized
        end
    end,

    %% The grant covers every URI that starts with its pattern, as a `prefix'
    %% registration or subscription matches one (WAMP "Prefix Matching"). The
    %% match does not stop at a URI component.
    ?assertEqual(ok, Call(<<"com.app.order">>)),
    ?assertEqual(ok, Call(<<"com.app.order.create">>)),
    ?assertEqual(ok, Call(<<"com.app.orders.secret">>)),
    ?assertEqual(ok, Call(<<"com.app.orders_admin.delete">>)),
    ?assertEqual(not_authorized, Call(<<"com.app.orde">>)),
    ?assertEqual(not_authorized, Call(<<"com.app.other">>)),

    %% A pattern that ends with a dot covers the URIs below that component
    %% only.
    ?assertEqual(ok, Call(<<"com.app.invoice.create">>)),
    ?assertEqual(not_authorized, Call(<<"com.app.invoices.create">>)),
    ?assertEqual(not_authorized, Call(<<"com.app.invoice">>)).

wildcard_match_grant(_) ->
    Uri = <<"com.test.wildcard_match">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"wild_g">>}],
        users => [#{username => <<"wild_u">>, groups => [<<"wild_g">>]}],
        grants => [
            #{
                permissions => [<<"wamp.subscribe">>],
                resources => [
                    #{
                        uri => <<"com..events">>,
                        match => <<"wildcard">>
                    }
                ],
                roles => [<<"wild_g">>]
            }
        ]
    }),

    C = bondy_rbac:get_context(Uri, <<"wild_u">>),

    %% Wildcard should match any single component in the gap
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.subscribe">>, <<"com.foo.events">>, C)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.subscribe">>, <<"com.bar.events">>, C)
    ),

    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.subscribe">>, <<"com.foo.other">>, C)
    ).

mixed_match_strategies(_) ->
    Uri = <<"com.test.mixed_match">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"mixed_g">>}],
        users => [#{username => <<"mixed_u">>, groups => [<<"mixed_g">>]}],
        grants => [
            #{
                permissions => [<<"wamp.register">>],
                resources => [
                    #{uri => <<"com.api.health">>, match => <<"exact">>}
                ],
                roles => [<<"mixed_g">>]
            },
            #{
                permissions => [<<"wamp.call">>],
                resources => [
                    #{uri => <<"com.api.">>, match => <<"prefix">>}
                ],
                roles => [<<"mixed_g">>]
            }
        ]
    }),

    C = bondy_rbac:get_context(Uri, <<"mixed_u">>),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.api.health">>, C)
    ),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.api.other">>, C)
    ),

    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.call">>, <<"com.api.health">>, C)
    ),
    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.call">>, <<"com.api.other">>, C)
    ).

user_specific_grants(_) ->
    Uri = <<"com.test.user_grants">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"base_g">>}],
        users => [
            #{username => <<"direct_u">>, groups => [<<"base_g">>]},
            #{username => <<"group_only_u">>, groups => [<<"base_g">>]}
        ],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.shared.">>,
                match => <<"prefix">>,
                roles => [<<"base_g">>]
            },
            #{
                permissions => [<<"wamp.register">>],
                uri => <<"com.special.">>,
                match => <<"prefix">>,
                roles => [<<"direct_u">>]
            }
        ]
    }),

    CDirect = bondy_rbac:get_context(Uri, <<"direct_u">>),
    CGroupOnly = bondy_rbac:get_context(Uri, <<"group_only_u">>),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.shared.x">>, CDirect)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.shared.x">>, CGroupOnly)
    ),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.special.x">>, CDirect)
    ),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(
            <<"wamp.register">>, <<"com.special.x">>, CGroupOnly
        )
    ).

%% =============================================================================
%% ANONYMOUS AUTHORIZATION
%% =============================================================================

anonymous_context_authorization(_) ->
    Uri = <<"com.test.anon_auth">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH, ?WAMP_ANON_AUTH],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.public.">>,
                match => <<"prefix">>,
                roles => <<"all">>
            }
        ],
        sources => [
            #{
                usernames => [<<"anonymous">>],
                authmethod => ?WAMP_ANON_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    }),

    AnonC = bondy_rbac:get_anonymous_context(Uri, <<"anon_user">>),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.public.data">>, AnonC)
    ),

    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.public.data">>, AnonC)
    ).

anonymous_permission_denied_message(_) ->
    Uri = <<"com.test.anon_denied_msg">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH]
    }),

    AnonC = bondy_rbac:get_anonymous_context(Uri, <<"anon_test">>),

    try
        bondy_rbac:authorize(<<"wamp.register">>, <<"some.uri">>, AnonC),
        ct:fail("Expected not_authorized error")
    catch
        error:{not_authorized, Msg} ->
            ?assert(is_binary(Msg)),
            ?assertNotEqual(nomatch, binary:match(Msg, <<"Anonymous user">>))
    end.

revoke_from_anonymous(_) ->
    Uri = ~"com.test.revoke_from_anonymous",
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH, ?WAMP_ANON_AUTH]
    }),
    Request = #{
        ~"permissions" => [~"wamp.call"],
        ~"uri" => ~"com.public.",
        ~"match" => ~"prefix",
        ~"roles" => [~"anonymous"]
    },
    ok = bondy_rbac:grant(Uri, Request),
    C1 = bondy_rbac:get_anonymous_context(Uri, ~"anon_1"),
    ?assertEqual(
        ok, bondy_rbac:authorize(~"wamp.call", ~"com.public.data", C1)
    ),

    ?assertEqual(ok, bondy_rbac:revoke(Uri, Request)),

    C2 = bondy_rbac:get_anonymous_context(Uri, ~"anon_2"),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(~"wamp.call", ~"com.public.data", C2)
    ).

grant_to_anonymous_after_another_role(_) ->
    Uri = ~"com.test.grant_to_anonymous_after_another_role",
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH, ?WAMP_ANON_AUTH],
        users => [#{username => ~"alice"}]
    }),

    ?assertEqual(
        ok,
        bondy_rbac:grant(Uri, #{
            ~"permissions" => [~"wamp.call"],
            ~"uri" => ~"com.public.",
            ~"match" => ~"prefix",
            ~"roles" => [~"alice", ~"anonymous"]
        })
    ),

    Alice = bondy_rbac:get_context(Uri, ~"alice"),
    ?assertEqual(
        ok, bondy_rbac:authorize(~"wamp.call", ~"com.public.data", Alice)
    ),
    Anon = bondy_rbac:get_anonymous_context(Uri, ~"anon_1"),
    ?assertEqual(
        ok, bondy_rbac:authorize(~"wamp.call", ~"com.public.data", Anon)
    ).

%% =============================================================================
%% CONTEXT REFRESH
%% =============================================================================

context_refresh_after_epoch(_) ->
    Uri = <<"com.test.ctx_refresh">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"refresh_g">>}],
        users => [#{username => <<"refresh_u">>, groups => [<<"refresh_g">>]}]
    }),

    C1 = bondy_rbac:get_context(Uri, <<"refresh_u">>),

    {false, C2} = bondy_rbac:refresh_context(C1),
    ?assertEqual(C1, C2),

    %% Wait for epoch to expire (CTXT_REFRESH_SECS = 1 in TEST mode)
    timer:sleep(1100),

    {true, _C3} = bondy_rbac:refresh_context(C1).

session_rbac_invalidated_on_revoke(_) ->
    Uri = <<"com.test.s95_invalidate">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        users => [#{username => <<"s95_u">>, groups => []}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.s95.">>,
                match => <<"prefix">>,
                roles => [<<"s95_u">>]
            }
        ],
        sources => [
            #{
                usernames => [<<"s95_u">>],
                authmethod => ?TRUST_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    }),

    %% A STORED session — only a stored session caches its RBAC context in ETS;
    %% an unstored one rebuilds on every read and would not exercise the cache.
    {ok, Session} = bondy_session:store(
        bondy_session:new(Uri, #{
            peer => {{127, 0, 0, 1}, 52050},
            authid => <<"s95_u">>,
            authmethod => ?TRUST_AUTH,
            security_enabled => true,
            roles => #{caller => #{}}
        })
    ),

    Ctxt = #{
        realm_uri => Uri,
        security_enabled => true,
        authid => <<"s95_u">>,
        session => Session
    },

    %% First authorize builds and CACHES the context on the session.
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.s95.foo">>, Ctxt)
    ),

    %% Revoke must invalidate the live session's cached context so the
    %% NEXT authorize re-reads current grants, WITHOUT closing the session.
    ok = bondy_rbac:revoke(Uri, #{
        <<"permissions">> => [<<"wamp.call">>],
        <<"uri">> => <<"com.s95.">>,
        <<"match">> => <<"prefix">>,
        <<"roles">> => [<<"s95_u">>]
    }),

    %% Checked immediately (well within the 1s TEST epoch), so a denial is
    %% attributable to eager invalidation, not the lazy epoch refresh.
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.s95.foo">>, Ctxt)
    ),

    %% The session was re-evaluated in place, NOT torn down.
    ?assertMatch({ok, _}, bondy_session:lookup(bondy_session:id(Session))).

session_rbac_invalidated_on_grant_to_all(_) ->
    Uri = <<"com.test.grant_all_invalidate">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        users => [#{username => <<"ga_u">>, groups => []}],
        sources => [
            #{
                usernames => [<<"ga_u">>],
                authmethod => ?TRUST_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    }),
    {ok, Session} = bondy_session:store(
        bondy_session:new(Uri, #{
            peer => {{127, 0, 0, 1}, 52051},
            authid => <<"ga_u">>,
            authmethod => ?TRUST_AUTH,
            security_enabled => true,
            roles => #{caller => #{}}
        })
    ),
    Ctxt = #{
        realm_uri => Uri,
        security_enabled => true,
        authid => <<"ga_u">>,
        session => Session
    },
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.ga.foo">>, Ctxt)
    ),
    ok = bondy_rbac:grant(Uri, #{
        <<"permissions">> => [<<"wamp.call">>],
        <<"uri">> => <<"com.ga.">>,
        <<"match">> => <<"prefix">>,
        <<"roles">> => <<"all">>
    }),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.ga.foo">>, Ctxt)
    ).

session_rbac_invalidated_on_group_inheritance_change(_) ->
    %% A group's parent list is a role-inheritance edge, and a cached context
    %% bakes in the grants it resolves to. Removing a parent is therefore a
    %% revocation and must invalidate live sessions in place, exactly as
    %% revoking the grant directly does.
    Uri = <<"com.test.group_inherit_invalidate">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [
            #{name => <<"gi_parent">>},
            #{name => <<"gi_child">>, groups => [<<"gi_parent">>]}
        ],
        users => [#{username => <<"gi_u">>, groups => [<<"gi_child">>]}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.gi.">>,
                match => <<"prefix">>,
                roles => [<<"gi_parent">>]
            }
        ],
        sources => [
            #{
                usernames => [<<"gi_u">>],
                authmethod => ?TRUST_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    }),

    %% A STORED session, so the context is cached in ETS rather than rebuilt.
    {ok, Session} = bondy_session:store(
        bondy_session:new(Uri, #{
            peer => {{127, 0, 0, 1}, 52051},
            authid => <<"gi_u">>,
            authmethod => ?TRUST_AUTH,
            security_enabled => true,
            roles => #{caller => #{}}
        })
    ),

    Ctxt = #{
        realm_uri => Uri,
        security_enabled => true,
        authid => <<"gi_u">>,
        session => Session
    },

    %% The permission reaches the user only through gi_child -> gi_parent.
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.gi.foo">>, Ctxt)
    ),

    %% Cut the inheritance edge. No grant and no membership changed — only the
    %% group record.
    ok = bondy_rbac_group:remove_group(Uri, <<"gi_child">>, <<"gi_parent">>),

    %% Checked immediately, well within the 1s TEST epoch, so a denial is
    %% attributable to eager invalidation and not to the lazy epoch refresh.
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.gi.foo">>, Ctxt)
    ),

    %% Re-evaluated in place, not torn down.
    ?assertMatch({ok, _}, bondy_session:lookup(bondy_session:id(Session))).

%% =============================================================================
%% EXPLICIT GROUPS (OIDC)
%% =============================================================================

explicit_groups_oidc(_) ->
    Uri = <<"com.test.oidc_groups">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [
            #{name => <<"idp_admin">>},
            #{name => <<"idp_reader">>}
        ],
        grants => [
            #{
                permissions => [<<"wamp.register">>],
                uri => <<"com.admin.">>,
                match => <<"prefix">>,
                roles => [<<"idp_admin">>]
            },
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.read.">>,
                match => <<"prefix">>,
                roles => [<<"idp_reader">>]
            }
        ]
    }),

    %% User not in local DB, but carries groups from IdP claims
    C = bondy_rbac:get_context(
        Uri, <<"oidc_user@idp.com">>, [<<"idp_admin">>, <<"idp_reader">>]
    ),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.admin.x">>, C)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.read.y">>, C)
    ),

    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.publish">>, <<"com.admin.x">>, C)
    ).

%% Explicit-groups contexts must NOT
%% fold in grants from the user's LOCALLY-STORED group memberships. The
%% explicit (IdP-claimed) list is the sole authority on group-derived
%% permissions — a local membership outside the claims would otherwise
%% escalate a claim-restricted session to the union of both. Direct user
%% grants (role = the username itself) still apply.
explicit_groups_exclude_local_memberships(_) ->
    Uri = <<"com.test.oidc_local_membership">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [
            #{name => <<"claimed_g">>},
            #{name => <<"local_g">>}
        ],
        %% The user IS locally a member of local_g...
        users => [#{username => <<"claims_u">>, groups => [<<"local_g">>]}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.claimed.">>,
                match => <<"prefix">>,
                roles => [<<"claimed_g">>]
            },
            #{
                permissions => [<<"wamp.publish">>],
                uri => <<"com.local.">>,
                match => <<"prefix">>,
                roles => [<<"local_g">>]
            },
            #{
                permissions => [<<"wamp.subscribe">>],
                uri => <<"com.direct.">>,
                match => <<"prefix">>,
                roles => [<<"claims_u">>]
            }
        ]
    }),

    %% ...but the session's claims name only claimed_g.
    C = bondy_rbac:get_context(Uri, <<"claims_u">>, [<<"claimed_g">>]),

    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.call">>, <<"com.claimed.x">>, C)
    ),
    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.subscribe">>, <<"com.direct.x">>, C)
    ),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.publish">>, <<"com.local.x">>, C)
    ).

%% =============================================================================
%% NESTED GROUP INHERITANCE
%% =============================================================================

nested_group_inheritance_deep(_) ->
    Uri = <<"com.test.deep_groups">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [
            #{name => <<"level_0">>},
            #{name => <<"level_1">>, groups => [<<"level_0">>]},
            #{name => <<"level_2">>, groups => [<<"level_1">>]},
            #{name => <<"level_3">>, groups => [<<"level_2">>]}
        ],
        users => [
            #{username => <<"deep_user">>, groups => [<<"level_3">>]}
        ],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.deep.">>,
                match => <<"prefix">>,
                roles => [<<"level_0">>]
            }
        ]
    }),

    C = bondy_rbac:get_context(Uri, <<"deep_user">>),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.deep.resource">>, C)
    ).

%% `bondy_rbac:get_context/3` (the OIDC explicit-groups path) computes the
%% transitive closure of group inheritance four levels deep (`level_0` to
%% `level_3`), with grants at every level, and across a diamond (`level_2d`
%% under both `level_1` and `level_1b`, which share `level_0`).
explicit_groups_deep_inheritance(_) ->
    Uri = <<"com.test.oidc_deep_groups">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [
            #{name => <<"level_0">>},
            #{name => <<"level_1">>, groups => [<<"level_0">>]},
            #{name => <<"level_2">>, groups => [<<"level_1">>]},
            #{name => <<"level_3">>, groups => [<<"level_2">>]},
            #{name => <<"level_1b">>, groups => [<<"level_0">>]},
            #{name => <<"level_2d">>, groups => [<<"level_1">>, <<"level_1b">>]}
        ],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.l0.">>,
                match => <<"prefix">>,
                roles => [<<"level_0">>]
            },
            #{
                permissions => [<<"wamp.register">>],
                uri => <<"com.l1.">>,
                match => <<"prefix">>,
                roles => [<<"level_1">>]
            },
            #{
                permissions => [<<"wamp.subscribe">>],
                uri => <<"com.l2.">>,
                match => <<"prefix">>,
                roles => [<<"level_2">>]
            },
            #{
                permissions => [<<"wamp.publish">>],
                uri => <<"com.l3.">>,
                match => <<"prefix">>,
                roles => [<<"level_3">>]
            }
        ]
    }),

    C3 = bondy_rbac:get_context(
        Uri, <<"oidc_deep@idp.com">>, [<<"level_3">>]
    ),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.publish">>, <<"com.l3.x">>, C3)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.subscribe">>, <<"com.l2.x">>, C3)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.l1.x">>, C3)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.l0.x">>, C3)
    ),

    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.unregister">>, <<"com.l0.x">>, C3)
    ),

    C2 = bondy_rbac:get_context(
        Uri, <<"oidc_mid@idp.com">>, [<<"level_2">>]
    ),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.subscribe">>, <<"com.l2.x">>, C2)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.l1.x">>, C2)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.l0.x">>, C2)
    ),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.publish">>, <<"com.l3.x">>, C2)
    ),

    %% Redundant but should not break (level_1 already visited via level_3)
    CMulti = bondy_rbac:get_context(
        Uri, <<"oidc_multi@idp.com">>, [<<"level_3">>, <<"level_1">>]
    ),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.publish">>, <<"com.l3.x">>, CMulti)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.l0.x">>, CMulti)
    ),

    %% level_2d → level_1 → level_0  AND  level_2d → level_1b → level_0
    %% Should get grants from level_1, level_1b, and level_0 (no duplicates)
    CDiamond = bondy_rbac:get_context(
        Uri, <<"oidc_diamond@idp.com">>, [<<"level_2d">>]
    ),

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.l1.x">>, CDiamond)
    ),
    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.l0.x">>, CDiamond)
    ),

    ok.

externalize_grant_formats(_) ->
    Ext1 = bondy_rbac:externalize_grant(
        {{<<"group/admin">>, {<<"com.api.">>, <<"prefix">>}}, [<<"wamp.call">>]}
    ),
    ?assertMatch(
        #{
            <<"roles">> := [<<"group/admin">>],
            <<"resource">> := #{
                <<"uri">> := <<"com.api.">>,
                <<"match">> := <<"prefix">>
            },
            <<"permissions">> := [<<"wamp.call">>]
        },
        Ext1
    ),

    Ext2 = bondy_rbac:externalize_grant(
        {{<<"com.my.proc">>, <<"exact">>}, [<<"wamp.register">>]}
    ),
    ?assertMatch(
        #{
            <<"resource">> := #{
                <<"uri">> := <<"com.my.proc">>,
                <<"match">> := <<"exact">>
            },
            <<"permissions">> := [<<"wamp.register">>]
        },
        Ext2
    ),

    Ext3 = bondy_rbac:externalize_grant(
        {{<<>>, <<"prefix">>}, [<<"wamp.call">>]}
    ),
    ?assertMatch(
        #{
            <<"resource">> := #{
                <<"uri">> := <<>>,
                <<"match">> := <<"prefix">>
            },
            <<"permissions">> := [<<"wamp.call">>]
        },
        Ext3
    ),

    Ext4 = bondy_rbac:externalize_grant(
        {{<<"group/all">>, {<<>>, <<"prefix">>}}, [<<"wamp.call">>]}
    ),
    ?assertMatch(
        #{
            <<"roles">> := [<<"group/all">>],
            <<"resource">> := #{
                <<"uri">> := <<>>,
                <<"match">> := <<"prefix">>
            },
            <<"permissions">> := [<<"wamp.call">>]
        },
        Ext4
    ).

group_deletion_cascades_grants(_) ->
    Uri = <<"com.test.group_delete_cascade">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"ephemeral">>}],
        users => [#{username => <<"cascade_u">>, groups => [<<"ephemeral">>]}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.eph.">>,
                match => <<"prefix">>,
                roles => [<<"ephemeral">>]
            }
        ]
    }),

    C1 = bondy_rbac:get_context(Uri, <<"cascade_u">>),
    ?assertEqual(
        ok, bondy_rbac:authorize(<<"wamp.call">>, <<"com.eph.x">>, C1)
    ),

    ok = bondy_rbac_group:remove(Uri, <<"ephemeral">>),

    C2 = bondy_rbac:get_context(Uri, <<"cascade_u">>),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, <<"com.eph.x">>, C2)
    ).

%% =============================================================================
%% REVERSE GRANTS — "who can act on resource R"
%% =============================================================================

reverse_grants_on_resource(_) ->
    Uri = <<"com.test.reverse_grants">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"g_alpha">>}, #{name => <<"g_beta">>}],
        users => [#{username => <<"u_solo">>}],
        grants => [
            %% Two groups AND one user, all granted on the SAME resource.
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.shared.api">>,
                match => <<"exact">>,
                roles => [<<"g_alpha">>, <<"g_beta">>, <<"u_solo">>]
            },
            %% A different resource, granted to one group only.
            #{
                permissions => [<<"wamp.publish">>],
                uri => <<"com.other.api">>,
                match => <<"exact">>,
                roles => [<<"g_alpha">>]
            }
        ]
    }),
    ok = flush_grant_indexes(),

    %% Discover the stored (normalised) resource shapes from a forward grant, so
    %% the reverse query term matches byte-for-byte regardless of normalisation.
    AllGrants = bondy_rbac:grants(Uri, #{}),
    Shared = stored_resource(AllGrants, <<"com.shared.api">>),
    Other = stored_resource(AllGrants, <<"com.other.api">>),

    %% Reverse: every role (2 groups + 1 user, across BOTH grant tables) granted
    %% on the shared resource.
    ?assertEqual(
        lists:sort([<<"g_alpha">>, <<"g_beta">>, <<"u_solo">>]),
        reverse_roles(Uri, Shared)
    ),
    ?assertEqual([<<"g_alpha">>], reverse_roles(Uri, Other)),
    ?assertEqual(
        [], bondy_rbac:grants_on_resource(Uri, {<<"com.nobody">>, <<"exact">>})
    ),

    %% Realm isolation: the SAME resource granted in a different realm must not
    %% leak into this realm's reverse query.
    Uri2 = <<"com.test.reverse_grants_other">>,
    _ = bondy_realm:create(#{
        uri => Uri2,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"g_intruder">>}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.shared.api">>,
                match => <<"exact">>,
                roles => [<<"g_intruder">>]
            }
        ]
    }),
    ok = flush_grant_indexes(),
    ?assertEqual(
        lists:sort([<<"g_alpha">>, <<"g_beta">>, <<"u_solo">>]),
        reverse_roles(Uri, Shared)
    ),
    ?assertEqual([<<"g_intruder">>], reverse_roles(Uri2, Shared)).

reverse_grants_drop_on_revoke(_) ->
    %% The `by_resource` index is a second structure derived from the grant
    %% cells, and a revoke has to reach both: the index entry is retracted with
    %% its grant, asserted here on the raw index rows and not only on what the
    %% reverse query returns — that query re-reads each candidate primary and
    %% drops the ones that are gone, so an index full of stale rows would still
    %% read correctly and hide the leak. That fetch covers the window before
    %% the asynchronous index writer catches up; retraction is what this case
    %% pins.
    Uri = <<"com.test.reverse_grants_revoke">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => <<"g_keep">>}, #{name => <<"g_drop">>}],
        users => [#{username => <<"u_drop">>}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"com.revoked.api">>,
                match => <<"exact">>,
                roles => [<<"g_keep">>, <<"g_drop">>, <<"u_drop">>]
            }
        ]
    }),
    ok = flush_grant_indexes(),

    Resource = stored_resource(
        bondy_rbac:grants(Uri, #{}), <<"com.revoked.api">>
    ),
    ?assertEqual(
        lists:sort([<<"g_keep">>, <<"g_drop">>, <<"u_drop">>]),
        reverse_roles(Uri, Resource)
    ),
    %% One index row per granted role, so the emptiness asserted at the end is
    %% retraction rather than a helper that never finds anything.
    ?assertEqual(3, length(index_rows(Uri, Resource))),

    %% Revoke through the grant API: the group keeps existing, only the grant
    %% goes, so anything the reverse query still reports is a stale index entry.
    ok = bondy_rbac:revoke(Uri, #{
        <<"permissions">> => [<<"wamp.call">>],
        <<"uri">> => <<"com.revoked.api">>,
        <<"match">> => <<"exact">>,
        <<"roles">> => [<<"g_drop">>]
    }),
    ok = flush_grant_indexes(),
    ?assertEqual(
        lists:sort([<<"g_keep">>, <<"u_drop">>]), reverse_roles(Uri, Resource)
    ),

    %% Revoking every grant of a role at once (the user-delete path) drops its
    %% entries too.
    ok = bondy_rbac:revoke_user(Uri, <<"u_drop">>),
    ok = flush_grant_indexes(),
    ?assertEqual([<<"g_keep">>], reverse_roles(Uri, Resource)),

    %% And when the last grant on the resource goes, the reverse query is empty
    %% rather than pointing at cells that are no longer there.
    ok = bondy_rbac:revoke_group(Uri, <<"g_keep">>),
    ok = flush_grant_indexes(),
    ?assertEqual([], reverse_roles(Uri, Resource)),

    %% Read the index itself, not just what the composition returns: the entries
    %% are retracted with their grants, so the emptiness above is retraction and
    %% not the forward fetch quietly filtering a table full of stale rows.
    ?assertEqual([], index_rows(Uri, Resource)).

recreated_group_inherits_nothing(_) ->
    %% A group name is a key like a username is. Re-creating one must not hand
    %% the new group the old one's grants, nor the members the old one had.
    Uri = <<"com.test.group_recreate">>,
    Group = <<"g_recreated">>,
    Member = <<"member_r">>,
    Resource = <<"com.grouprecreate.">>,

    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => Group}],
        users => [#{username => Member, groups => [Group]}],
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => Resource,
                match => <<"prefix">>,
                roles => [Group]
            }
        ]
    }),

    C0 = bondy_rbac:get_context(Uri, Member),
    ?assertEqual(ok, bondy_rbac:authorize(<<"wamp.call">>, Resource, C0)),

    ok = bondy_rbac_group:remove(Uri, Group),
    {ok, _} = bondy_rbac_group:add(
        Uri, bondy_rbac_group:new(#{name => Group})
    ),

    %% The member's membership went with the deleted group...
    ?assertEqual(
        [],
        bondy_rbac_user:groups(bondy_rbac_user:fetch(Uri, Member))
    ),
    {Members, _Cont} = bondy_rbac_group:members(Uri, Group, #{}),
    ?assertEqual([], Members),

    %% ...and so did its grants, so re-joining the new group grants nothing.
    ok = bondy_rbac_user:add_group(Uri, Member, Group),
    C1 = bondy_rbac:get_context(Uri, Member),
    ?assertError(
        {not_authorized, _},
        bondy_rbac:authorize(<<"wamp.call">>, Resource, C1)
    ).

every_publishing_table_has_a_live_subscriber(_) ->
    %% `publish => true` on a table spec only wires the change-event hook; the
    %% side-effect it exists for lives in a consumer that has to subscribe to
    %% that table's namespace. The flag and the consumer are declared in
    %% different modules, so an unconsumed flag is a reaction that silently
    %% never happens. Asserted against the live dispatcher rather than a list
    %% of module names, so it holds whoever the consumer is. Only
    %% `missed_events => must_not_miss` tables (the default) carry the
    %% invariant:
    %% a `recovered_on_attach` consumer rebuilds from the table when it
    %% subscribes.
    Publishing = [
        Name
     || #{name := Name} = Spec <- bondy_namespace_catalog:tables(),
        maps:get(publish, Spec, false),
        maps:get(missed_events, Spec, must_not_miss) =:= must_not_miss
    ],
    ?assertNotEqual([], Publishing),

    Unconsumed = [
        Name
     || Name <- Publishing,
        bondy_oplog_core_dispatcher:subscription_count(
            bondy_db:namespace(bondy_namespace_catalog:table(Name))
        ) == 0
    ],
    ?assertEqual([], Unconsumed, "a table publishes changes nobody consumes").

%% The stored, normalised resource for a grant whose URI is `WantUri`.
stored_resource(Grants, WantUri) ->
    hd([
        Res
     || {{_Role, {U, _S} = Res}, _Perms} <- Grants, U == WantUri
    ]).

reverse_roles(Uri, Resource) ->
    lists:sort([
        Role
     || {{Role, _Res}, _Perms} <- bondy_rbac:grants_on_resource(Uri, Resource)
    ]).

%% The raw `by_resource` index rows for a resource, across both grant tables —
%% the candidate primary keys, before the forward fetch filters them.
index_rows(Uri, Resource) ->
    lists:append([
        begin
            Table = bondy_namespace_catalog:table(Name),
            {ok, Rows} = bondy_db:index_get(
                Table, Uri, by_resource, Resource, #{}
            ),
            Rows
        end
     || Name <- [security_user_grants, security_group_grants]
    ]).

%% The by_resource index is asynchronous; flush both grant tables' writers so the
%% reverse read is deterministic (read-your-writes).
flush_grant_indexes() ->
    UserTab = bondy_namespace_catalog:table(security_user_grants),
    GroupTab = bondy_namespace_catalog:table(security_group_grants),
    ok = bondy_db:await_index(UserTab, by_resource),
    ok = bondy_db:await_index(GroupTab, by_resource).

security_disabled_allows_all(_) ->
    Uri = <<"com.test.sec_disabled">>,
    _ = bondy_realm:create(#{
        uri => Uri,
        security_enabled => false,
        authmethods => [?TRUST_AUTH]
    }),

    Peer = {{127, 0, 0, 1}, 9999},
    SessionOpts = #{
        is_anonymous => false,
        security_enabled => false,
        roles => #{caller => #{features => #{}}},
        authid => <<"anyone">>,
        peer => Peer
    },
    Ctxt = #{
        realm_uri => Uri,
        security_enabled => false,
        authid => <<"anyone">>,
        session => bondy_session:new(Uri, SessionOpts)
    },

    ?assertEqual(
        ok,
        bondy_rbac:authorize(<<"wamp.register">>, <<"com.any.thing">>, Ctxt)
    ).

%% The check a WAMP session opened with the ticket cookie makes
%% (`bondy_wamp_protocol`): `bondy_auth:init/6` with the ticket's claims, then
%% `available_methods/2` for `cookie`. A subject Bondy holds no record for is
%% matched against the realm's `all` sources, as a stored user is.
claim_identities_are_subject_to_sources(_) ->
    Uri = ~"com.test.claim_sources",
    Cidr = ~"10.0.0.0/8",
    _ = bondy_realm:create(#{
        uri => Uri,
        authmethods => [?WAMP_COOKIE_AUTH],
        security_enabled => true
    }),
    Authid = ~"external@example.com",
    Methods = fun(IP) ->
        {ok, Ctxt} = bondy_auth:init(
            bondy_session_id:new(),
            Uri,
            Authid,
            [],
            IP,
            #{claims => #{authid => Authid, authroles => []}}
        ),
        bondy_auth:available_methods([?WAMP_COOKIE_AUTH], Ctxt)
    end,
    ?assertEqual([], Methods({10, 1, 2, 3})),
    {ok, _} = bondy_rbac_source:add(Uri, #{
        ~"usernames" => ~"all",
        ~"authmethod" => ?WAMP_COOKIE_AUTH,
        ~"cidr" => Cidr,
        ~"meta" => #{}
    }),
    try
        ?assertEqual([?WAMP_COOKIE_AUTH], Methods({10, 1, 2, 3})),
        ?assertEqual([], Methods({127, 0, 0, 1}))
    after
        ok = bondy_rbac_source:remove(Uri, all, Cidr)
    end.

%% An administration call that names a user, a group or a role that does not
%% exist, gives a value of the wrong datatype or a wrong current password is
%% answered with an error that names the cause. Each call goes through
%% `bondy_wamp_api:handle_call/2`. Only two raises are converted, as
%% `bondy_dealer:apply_static_callback/3` would: an `#error{}`, and the
%% validation map `maps_utils:validate/2` raises. Any other raise fails the
%% case.
a_refusal_names_its_cause_over_wamp(Config) ->
    RealmUri = ?config(realm_uri, Config),
    User = ~"refusal_user",
    Ghost = ~"refusal_ghost",
    {ok, _} = bondy_rbac_user:add(
        RealmUri,
        bondy_rbac_user:new(#{username => User, password => ~"Password1!"})
    ),
    %% A group with the name of the user makes that name ambiguous in a grant.
    {ok, _} = bondy_rbac_group:add(
        RealmUri, bondy_rbac_group:new(#{name => User})
    ),
    Grant = fun(Roles) ->
        [
            RealmUri,
            #{
                ~"roles" => Roles,
                ~"permissions" => [~"wamp.call"],
                ~"resources" => [#{~"uri" => ~"", ~"match" => ~"prefix"}]
            }
        ]
    end,
    Cases = [
        {~"wamp.error.no_such_principal", ~"bondy.source.add", [
            RealmUri,
            #{
                ~"usernames" => [~"refusal_ghost"],
                ~"cidr" => ~"0.0.0.0/0",
                ~"authmethod" => ~"password"
            }
        ]},
        {~"wamp.error.no_such_role", ~"bondy.user.add", [
            RealmUri,
            #{~"username" => ~"refusal_user_2", ~"groups" => [~"refusal_ghost"]}
        ]},
        {~"bondy.error.not_found", ~"bondy.group.update", [
            RealmUri, ~"refusal_ghost", #{}
        ]},
        {~"wamp.error.no_such_role", ~"bondy.grant.create", [
            RealmUri,
            #{
                ~"roles" => [~"refusal_ghost"],
                ~"permissions" => [~"wamp.call"],
                ~"resources" => [#{~"uri" => ~"", ~"match" => ~"prefix"}]
            }
        ]},
        {~"bondy.error.invalid_value", ~"bondy.grant.create", Grant([User])},
        {
            ~"wamp.error.no_such_role",
            ~"bondy.grant.create",
            Grant([User, ~"refusal_ghost"])
        },
        {~"bondy.error.invalid_credentials", ~"bondy.user.change_password", [
            RealmUri, User, ~"Password2!", ~"not the password"
        ]},
        {~"bondy.error.invalid_value", ~"bondy.user.add", [
            RealmUri, #{~"username" => 1}
        ]},
        {~"wamp.error.no_such_role", ~"bondy.group.add", [
            RealmUri, #{~"name" => ~"refusal_group_2", ~"groups" => [Ghost]}
        ]},
        {~"wamp.error.no_such_role", ~"bondy.group.update", [
            RealmUri, User, #{~"groups" => [Ghost]}
        ]},
        {~"bondy.error.not_found", ~"bondy.group.delete", [RealmUri, Ghost]},
        {~"bondy.error.not_found", ~"bondy.group.add_group", [
            RealmUri, Ghost, User
        ]},
        {~"wamp.error.no_such_role", ~"bondy.group.add_group", [
            RealmUri, User, Ghost
        ]},
        {~"wamp.error.no_such_role", ~"bondy.group.add_groups", [
            RealmUri, User, [Ghost]
        ]},
        {~"bondy.error.not_found", ~"bondy.group.remove_group", [
            RealmUri, Ghost, User
        ]},
        {~"bondy.error.not_found", ~"bondy.group.remove_groups", [
            RealmUri, Ghost, [User]
        ]},
        {~"wamp.error.no_such_role", ~"bondy.user.update", [
            RealmUri, User, #{~"groups" => [Ghost]}
        ]},
        {~"wamp.error.no_such_role", ~"bondy.user.add_group", [
            RealmUri, User, Ghost
        ]},
        {~"wamp.error.no_such_principal", ~"bondy.user.add_group", [
            RealmUri, Ghost, User
        ]},
        {~"wamp.error.no_such_role", ~"bondy.grant.revoke", Grant([Ghost])}
    ],
    Ctxt = bondy_context:local_context(RealmUri),
    Got = [
        begin
            M = bondy_wamp_message:call(1, #{}, Proc, Args),
            Reply =
                try bondy_wamp_api:handle_call(M, Ctxt) of
                    {reply, R} -> R
                catch
                    error:#error{} = E ->
                        E;
                    %% `maps_utils:validate/2` raises its refusal as a map
                    %% (`bondy.user.add` with a username of the wrong type).
                    error:Reason when
                        is_map(Reason), Proc =:= ~"bondy.user.add"
                    ->
                        bondy_wamp_api_utils:maybe_error({error, Reason}, M)
                end,
            {Proc, error_uri(Reply)}
        end
     || {_, Proc, Args} <- Cases
    ],
    ?assertEqual([{Proc, Uri} || {Uri, Proc, _} <- Cases], Got).

%% @private
error_uri(#error{error_uri = Uri}) -> Uri;
error_uri(#result{} = Result) -> Result.

%% `any` is refused as a grant resource with every match, in both request
%% formats, by create and revoke, and in a configuration file applied as boot
%% applies it.
a_grant_on_any_is_refused(Config) ->
    Realm = ~"com.test.any_refused",
    ok = add_ops_realm(Realm),
    Base = #{~"roles" => [~"ops"], ~"permissions" => [~"wamp.call"]},
    Resources = [
        #{~"uri" => ~"any"}
        | [
            #{~"uri" => ~"any", ~"match" => M}
         || M <- [~"exact", ~"prefix", ~"wildcard"]
        ]
    ],
    Requests =
        [Base#{~"resources" => [R]} || R <- Resources] ++
            [maps:merge(Base, R) || R <- Resources],
    Got = [
        {Proc, Req, refusal(wamp_call(Proc, [Realm, Req]))}
     || Proc <- [~"bondy.grant.create", ~"bondy.grant.revoke"],
        Req <- Requests
    ],
    ?assertEqual(
        [
            {Proc, Req, {~"bondy.error.invalid_value", ~"uri"}}
         || {Proc, Req, _} <- Got
        ],
        Got
    ),
    ?assertEqual([], listed(Realm, ~"bondy.group.grants", [~"ops"])),

    BootRealm = ~"com.test.any_refused_at_boot",
    File = filename:join(?config(priv_dir, Config), "any_grant.json"),
    ok = file:write_file(
        File,
        bondy_wamp_json:encode([
            #{
                ~"uri" => BootRealm,
                ~"security_enabled" => true,
                ~"authmethods" => [~"trust"],
                ~"groups" => [#{~"name" => ~"ops"}],
                ~"grants" => [
                    Base#{~"resources" => [#{~"uri" => ~"any"}]}
                ]
            }
        ])
    ),
    ?assertError(
        #{type := invalid_value, details := #{~"key" := ~"uri"}},
        bondy_realm:from_file(File, #{declarative => true})
    ),
    ?assertNot(bondy_realm:exists(BootRealm)).

%% A refused request answers its own reason, whichever format it is in, and
%% the format before `resources` still grants.
a_refused_grant_names_its_reason(_) ->
    Realm = ~"com.test.refusal_reason",
    ok = add_ops_realm(Realm),
    Base = #{~"roles" => [~"ops"], ~"permissions" => [~"wamp.call"]},
    ?assertEqual(
        {~"bondy.error.invalid_value", ~"match"},
        refusal(
            wamp_call(~"bondy.grant.revoke", [
                Realm,
                Base#{
                    ~"resources" => [
                        #{~"uri" => ~"group/ops", ~"match" => ~"any"}
                    ]
                }
            ])
        )
    ),
    #result{} = wamp_call(~"bondy.grant.create", [
        Realm, Base#{~"uri" => ~"com.b.", ~"match" => ~"prefix"}
    ]),
    ?assertMatch(
        [#{~"resource" := #{~"uri" := ~"com.b.", ~"match" := ~"prefix"}}],
        listed(Realm, ~"bondy.group.grants", [~"ops"])
    ).

%% Each grant a listing shows, sent back to `bondy.grant.revoke` as listed,
%% revokes that grant and no other, for each match and for the empty URI.
%% `all` and `anonymous` are covered by
%% `a_listed_grant_of_all_or_anonymous_revokes_it`.
a_listed_grant_revokes_that_grant(_) ->
    Realm = ~"com.test.listed_grant_revoke",
    ok = add_ops_realm(Realm),
    Resources = [
        #{~"uri" => ~"", ~"match" => ~"prefix"},
        #{~"uri" => ~"com.a.", ~"match" => ~"prefix"},
        #{~"uri" => ~"com.a.b", ~"match" => ~"exact"},
        #{~"uri" => ~"com..x", ~"match" => ~"wildcard"}
    ],
    Request = fun(Roles, Rs) ->
        [
            Realm,
            #{
                ~"roles" => Roles,
                ~"permissions" => [~"wamp.call"],
                ~"resources" => Rs
            }
        ]
    end,
    %% A realm listing names the role of each grant; a role listing does not.
    Rounds = [
        {~"ops", ~"bondy.group.grants", [~"ops"], fun(_) -> [~"ops"] end},
        {~"alice", ~"bondy.user.grants", [~"alice"], fun(_) -> [~"alice"] end},
        {~"ops", ~"bondy.realm.grants", [], fun(#{~"roles" := R}) -> R end}
    ],
    lists:foreach(
        fun({Role, Proc, Args, RolesOf}) ->
            lists:foreach(
                fun(N) ->
                    #result{} = wamp_call(
                        ~"bondy.grant.create", Request([Role], Resources)
                    ),
                    Entry = lists:nth(N, listed(Realm, Proc, Args)),
                    #{~"resource" := Resource} = Entry,
                    #result{} = wamp_call(
                        ~"bondy.grant.revoke",
                        Request(RolesOf(Entry), [Resource])
                    ),
                    Left = [
                        R
                     || #{~"resource" := R} <- listed(Realm, Proc, Args)
                    ],
                    ?assertEqual(
                        {Proc, lists:sort(Resources -- [Resource])},
                        {Proc, lists:sort(Left)}
                    )
                end,
                lists:seq(1, length(Resources))
            ),
            #result{} = wamp_call(
                ~"bondy.grant.revoke", Request([Role], Resources)
            )
        end,
        Rounds
    ).

%% `all` in a list of roles, written in any case, alone or with other roles,
%% grants to every user, and revokes the same way; a bare string is accepted
%% only for `all`.
a_grant_to_all_in_a_list_reaches_every_user(_) ->
    Realm = ~"com.test.grant_to_all_list",
    ok = add_ops_realm(Realm),
    Request = fun(Roles) ->
        [
            Realm,
            #{
                ~"roles" => Roles,
                ~"permissions" => [~"wamp.call"],
                ~"resources" => [
                    #{~"uri" => ~"com.all.", ~"match" => ~"prefix"}
                ]
            }
        ]
    end,
    Authorized = fun() ->
        #result{args = [Answer]} = wamp_call(~"bondy.rbac.authorize", [
            Realm, ~"alice", ~"wamp.call", ~"com.all.x"
        ]),
        Answer
    end,
    lists:foreach(
        fun(Roles) ->
            #result{} = wamp_call(~"bondy.grant.create", Request(Roles)),
            ?assertEqual({Roles, true}, {Roles, Authorized()}),
            ?assertMatch(
                [#{~"roles" := [~"group/all"]}],
                listed(Realm, ~"bondy.realm.grants", [])
            ),
            #result{} = wamp_call(~"bondy.grant.revoke", Request(Roles)),
            ?assertEqual({Roles, false}, {Roles, Authorized()})
        end,
        [[~"all"], [~"ALL"], ~"ALL", ~"group/all", [~"Group/All"]]
    ),
    #result{} = wamp_call(~"bondy.grant.create", Request([~"all", ~"ops"])),
    ?assertEqual(
        [[~"group/all"], [~"group/ops"]],
        lists:sort([
            R
         || #{~"roles" := R} <- listed(Realm, ~"bondy.realm.grants", [])
        ])
    ),
    #result{} = wamp_call(~"bondy.grant.revoke", Request([~"all", ~"ops"])),
    ?assertEqual([], listed(Realm, ~"bondy.realm.grants", [])),
    ?assertEqual(
        [~"bondy.error.invalid_value", ~"bondy.error.invalid_value"],
        [
            error_uri(wamp_call(~"bondy.grant.create", Request(Roles)))
         || Roles <- [~"anonymous", <<255, "ALL">>]
        ]
    ).

%% The realm listing names the reserved groups `group/all` and
%% `group/anonymous`; revoking with the listed role removes that grant and
%% leaves the other.
a_listed_grant_of_all_or_anonymous_revokes_it(_) ->
    Realm = ~"com.test.listed_reserved_revoke",
    ok = add_ops_realm(Realm),
    Resource = #{~"uri" => ~"com.r.", ~"match" => ~"prefix"},
    Request = fun(Roles) ->
        [
            Realm,
            #{
                ~"roles" => Roles,
                ~"permissions" => [~"wamp.call"],
                ~"resources" => [Resource]
            }
        ]
    end,
    Roles = [[~"group/all"], [~"group/anonymous"]],
    lists:foreach(
        fun(Listed) ->
            #result{} = wamp_call(~"bondy.grant.create", Request([~"all"])),
            #result{} = wamp_call(
                ~"bondy.grant.create", Request([~"anonymous"])
            ),
            ?assertEqual(
                Roles,
                lists:sort([
                    R
                 || #{~"roles" := R} <- listed(
                        Realm, ~"bondy.realm.grants", []
                    )
                ])
            ),
            #result{} = wamp_call(~"bondy.grant.revoke", Request(Listed)),
            ?assertEqual(
                {Listed, Roles -- [Listed]},
                {Listed, [
                    R
                 || #{~"roles" := R} <- listed(
                        Realm, ~"bondy.realm.grants", []
                    )
                ]}
            )
        end,
        Roles
    ).

%% Deleting a group writes and announces only the groups that had it as a
%% parent; the others keep their cell, and the deleted group is announced as
%% deleted only.
deleting_a_group_writes_only_its_children(_) ->
    Realm = ~"com.test.group_delete_writes",
    ok = add_ops_realm(Realm),
    _ = [add_group(Realm, N, []) || N <- [~"a", ~"b", ~"probe"]],
    ok = add_group(Realm, ~"c", [~"probe"]),
    Before = #{N => group_hlc(Realm, N) || N <- [~"a", ~"b", ~"c"]},
    Events = with_group_events(Realm, fun() ->
        ok = bondy_rbac_group:remove(Realm, ~"probe")
    end),
    ?assertEqual(
        [{deleted, ~"probe"}, {updated, ~"c"}], lists:sort(Events)
    ),
    ?assertEqual(maps:get(~"a", Before), group_hlc(Realm, ~"a")),
    ?assertEqual(maps:get(~"b", Before), group_hlc(Realm, ~"b")),
    ?assertNotEqual(maps:get(~"c", Before), group_hlc(Realm, ~"c")),
    ?assertMatch(#{groups := []}, bondy_rbac_group:fetch(Realm, ~"c")).

%% A parent or membership change that is refused answers the refusal instead of
%% raising, so the dealer logs no crash. Calls the Erlang API directly: a raise
%% fails the case. Case 6 refuses a delete twice, first in the member drain and
%% then in the parent pass, each on a group only the prototype stored.
a_refused_parent_change_answers_an_error(Config) ->
    Realm = ?config(realm_uri, Config),
    Ghost = ~"refused_change_ghost",
    G = ~"refused_change_g",
    ok = add_group(Realm, G, []),
    ?assertEqual(
        lists:duplicate(4, {error, unknown_group}),
        [
            bondy_rbac_group:add_group(Realm, Ghost, G),
            bondy_rbac_group:add_groups(Realm, Ghost, [G]),
            bondy_rbac_group:remove_group(Realm, Ghost, G),
            bondy_rbac_group:remove_groups(Realm, Ghost, [G])
        ]
    ),
    ?assertEqual(
        {error, {no_such_groups, [Ghost]}},
        bondy_rbac_group:add_group(Realm, G, Ghost)
    ),
    ?assertMatch(#{groups := []}, bondy_rbac_group:fetch(Realm, G)),
    %% An unstored built-in has no parents: removing one changes nothing, and
    %% adding one is an update, refused until `bondy.group.add` stores it.
    Fresh = builtin_uri(~"refused_change"),
    ok = add_trust_realm(Fresh, #{groups => [#{name => ~"g"}]}),
    ?assertEqual(
        {error, unknown_group},
        bondy_rbac_group:add_group(Fresh, ~"api_clients", ~"g")
    ),
    ?assertEqual(
        ok, bondy_rbac_group:remove_group(Fresh, ~"api_clients", ~"g")
    ),
    ?assertEqual(
        lists:duplicate(4, {error, {no_such_user, Ghost}}),
        [
            bondy_rbac_user:add_group(Realm, Ghost, G),
            bondy_rbac_user:add_groups(Realm, Ghost, [G]),
            bondy_rbac_user:remove_group(Realm, Ghost, G),
            bondy_rbac_user:remove_groups(Realm, Ghost, [G])
        ]
    ),
    Proto = builtin_uri(~"refused_change_proto"),
    ok = add_trust_realm(Proto, #{
        is_prototype => true, groups => [#{name => ~"x"}]
    }),
    Child = builtin_uri(~"refused_change_child"),
    ok = add_trust_realm(Child, #{
        prototype_uri => Proto,
        groups => [
            #{name => ~"probe"}, #{name => ~"c", groups => [~"probe", ~"x"]}
        ],
        users => [
            #{username => ~"refused_member", groups => [~"probe", ~"x"]}
        ]
    }),
    ok = bondy_rbac_group:remove(Proto, ~"x"),
    Refused = {error, {no_such_groups, [~"x"]}},
    ?assertEqual(Refused, bondy_rbac_group:remove(Child, ~"probe")),
    ok = bondy_rbac_user:remove(Child, ~"refused_member"),
    ?assertEqual(Refused, bondy_rbac_group:remove(Child, ~"probe")).

%% A parent change that leaves a group's parents as they would be stored
%% writes and announces nothing; one that changes them does both. The group
%% starts with parents `[y, x]`, an order a set union does not return.
a_parent_change_that_changes_nothing_writes_nothing(_) ->
    Realm = ~"com.test.group_noop_parent_change",
    ok = add_ops_realm(Realm),
    _ = [add_group(Realm, N, []) || N <- [~"x", ~"y", ~"z"]],
    ok = add_group(Realm, ~"g", [~"y", ~"x"]),
    ?assertMatch(
        #{groups := [~"y", ~"x"]}, bondy_rbac_group:fetch(Realm, ~"g")
    ),
    ?assertNotEqual(
        [~"y", ~"x"],
        sets:to_list(
            sets:union(sets:from_list([~"y", ~"x"]), sets:from_list([~"y"]))
        )
    ),
    %% The HLC witnesses a write even when the value is the same: an explicit
    %% update with the stored parents replaces it.
    Hlc0 = group_hlc(Realm, ~"g"),
    {ok, _} = bondy_rbac_group:update(Realm, ~"g", #{groups => [~"y", ~"x"]}),
    ?assertNotEqual(Hlc0, group_hlc(Realm, ~"g")),
    Hlc = group_hlc(Realm, ~"g"),
    lists:foreach(
        fun({Op, Arg}) ->
            Events = with_group_events(Realm, fun() ->
                ok = bondy_rbac_group:Op(Realm, ~"g", Arg)
            end),
            ?assertEqual({Op, Arg, []}, {Op, Arg, Events}),
            ?assertEqual({Op, Arg, Hlc}, {Op, Arg, group_hlc(Realm, ~"g")})
        end,
        [{add_group, ~"y"}, {add_group, ~"Y"}, {remove_group, ~"z"}]
    ),
    Events = with_group_events(Realm, fun() ->
        ok = bondy_rbac_group:add_group(Realm, ~"g", ~"z")
    end),
    ?assertEqual([{updated, ~"g"}], Events),
    ?assertNotEqual(Hlc, group_hlc(Realm, ~"g")).

%% Group, source (for `all`), user and grant adds on a URI with no realm are
%% refused, and nothing is stored there.
an_add_needs_its_realm(_) ->
    Realm = ~"com.test.no_such_realm_adds",
    false = bondy_realm:exists(Realm),
    Calls = [
        {~"bondy.group.add", [Realm, #{~"name" => ~"orphan"}]},
        {~"bondy.source.add", [
            Realm,
            #{
                ~"usernames" => ~"all",
                ~"authmethod" => ~"trust",
                ~"cidr" => ~"0.0.0.0/0"
            }
        ]},
        {~"bondy.user.add", [Realm, #{~"username" => ~"orphan_user"}]},
        {~"bondy.grant.create", [
            Realm,
            #{
                ~"roles" => [~"orphan"],
                ~"permissions" => [~"wamp.call"],
                ~"resources" => [#{~"uri" => ~"com.a.", ~"match" => ~"prefix"}]
            }
        ]}
    ],
    ?assertEqual(
        [{P, ~"wamp.error.no_such_realm"} || {P, _} <- Calls],
        [{P, error_uri(wamp_call(P, A))} || {P, A} <- Calls]
    ),
    ?assertEqual({error, not_found}, bondy_rbac_group:lookup(Realm, ~"orphan")),
    ?assertEqual(
        {error, not_found}, bondy_rbac_user:lookup(Realm, ~"orphan_user")
    ),
    ?assertEqual([], bondy_rbac_source:list(Realm)).

%% Grants to `all` and `anonymous` left under a URI with no realm (as a shed
%% realm delete or 1.2.1 leaves them) are removed by `grant.revoke`; the list
%% form reaches the named-role clause, which reads the realm's prototype.
leftovers_can_be_removed_without_their_realm(_) ->
    Realm = ~"com.test.leftover_grants",
    false = bondy_realm:exists(Realm),
    Table = bondy_rbac:grant_table(group),
    Resource = {~"com.left.", ~"prefix"},
    _ = [
        ok = bondy_db:apply(
            Table,
            Realm,
            bondy_rbac:encode_key({Role, Resource}),
            {set, #{resource => Resource, permissions => [~"wamp.call"]}}
        )
     || Role <- [all, anonymous]
    ],
    _ = [
        #result{} = wamp_call(~"bondy.grant.revoke", [
            Realm,
            #{
                ~"roles" => [Name],
                ~"permissions" => [~"wamp.call"],
                ~"resources" => [
                    #{~"uri" => ~"com.left.", ~"match" => ~"prefix"}
                ]
            }
        ])
     || Name <- [~"all", ~"anonymous"]
    ],
    ?assertEqual(
        [undefined, undefined],
        [
            bondy_rbac:do_get(Table, Realm, {R, Resource})
         || R <- [all, anonymous]
        ]
    ).

%% For each kind of RBAC data left under a URI with no realm (made the way an
%% unfinished realm delete leaves it: the realm cell cleared, its data kept),
%% `realm.create` answers `bondy.error.conflict` naming the kind and creates
%% nothing; once the data is removed through the API, the create succeeds.
a_create_into_leftovers_is_refused(_) ->
    Cidr = ~"10.0.0.0/8",
    Cases = [
        {groups, [groups], #{groups => [#{name => ~"g"}]}, fun(R) ->
            #result{} = wamp_call(~"bondy.group.delete", [R, ~"g"])
        end},
        {users, [users], #{users => [#{username => ~"leftover"}]}, fun(R) ->
            #result{} = wamp_call(~"bondy.user.delete", [R, ~"leftover"])
        end},
        {sources, [sources],
            #{
                sources => [
                    #{usernames => ~"all", authmethod => ~"trust", cidr => Cidr}
                ]
            },
            fun(R) ->
                #result{} = wamp_call(~"bondy.source.delete", [R, ~"all", Cidr])
            end},
        {grants, [grants],
            #{
                grants => [
                    #{
                        roles => ~"all",
                        permissions => [~"wamp.call"],
                        uri => ~"com.left.",
                        match => ~"prefix"
                    }
                ]
            },
            fun(R) ->
                #result{} = wamp_call(~"bondy.grant.revoke", [
                    R,
                    #{
                        ~"roles" => ~"all",
                        ~"permissions" => [~"wamp.call"],
                        ~"uri" => ~"com.left.",
                        ~"match" => ~"prefix"
                    }
                ])
            end},
        %% A grant to a user is in the user grant table; deleting the user
        %% revokes it.
        {user_grants, [grants, users],
            #{
                users => [#{username => ~"granted"}],
                grants => [
                    #{
                        roles => [~"granted"],
                        permissions => [~"wamp.call"],
                        uri => ~"com.left.",
                        match => ~"prefix"
                    }
                ]
            },
            fun(R) ->
                #result{} = wamp_call(~"bondy.user.delete", [R, ~"granted"])
            end}
    ],
    lists:foreach(
        fun({Name, Kinds, Data, Remove}) ->
            R = <<"com.test.leftovers.", (atom_to_binary(Name))/binary>>,
            _ = bondy_realm:create(Data#{
                uri => R, security_enabled => true, authmethods => [?TRUST_AUTH]
            }),
            ok = bondy_db:apply(bondy_realm:table(), <<>>, R, clear),
            false = bondy_realm:exists(R),
            Refused = wamp_call(~"bondy.realm.create", [#{~"uri" => R}]),
            ?assertEqual(
                {Name, ~"bondy.error.conflict", Kinds},
                {Name, error_uri(Refused), conflict_kinds(Refused)}
            ),
            ?assertNot(bondy_realm:exists(R)),
            Remove(R),
            #result{} = wamp_call(~"bondy.realm.create", [#{~"uri" => R}]),
            ?assert(bondy_realm:exists(R))
        end,
        Cases
    ),
    %% A 1.2.1 grant on `any` authorizes nothing and no call revokes it, so
    %% it does not refuse the create. Twenty of them sort before one readable
    %% grant, more than one page of the read, which still finds that grant.
    Any = ~"com.test.leftovers.any",
    Table = bondy_rbac:grant_table(group),
    Set = fun(Key, Resource) ->
        ok = bondy_db:apply(
            Table,
            Any,
            bondy_rbac:encode_key(Key),
            {set, #{resource => Resource, permissions => [~"wamp.call"]}}
        )
    end,
    _ = [
        Set({<<"a", (integer_to_binary(N))/binary>>, any}, any)
     || N <- lists:seq(10, 29)
    ],
    Readable = {~"zz", {~"com.left.", ~"prefix"}},
    Set(Readable, element(2, Readable)),
    ?assertEqual(
        [grants],
        conflict_kinds(wamp_call(~"bondy.realm.create", [#{~"uri" => Any}]))
    ),
    ok = bondy_db:apply(Table, Any, bondy_rbac:encode_key(Readable), clear),
    #result{} = wamp_call(~"bondy.realm.create", [#{~"uri" => Any}]),
    ?assert(bondy_realm:exists(Any)).

%% A create refused in its RBAC phase leaves no realm, no key material, no
%% RBAC data under its URI, and no SSO user it added; an SSO user that existed
%% before stays. Each request holds valid data of the earlier phases before
%% the refusal it names, so each removal is exercised.
a_refused_create_leaves_nothing(_) ->
    SSO = ~"com.test.refused.sso",
    _ = bondy_realm:create(#{
        uri => SSO,
        is_sso_realm => true,
        allow_connections => false,
        security_enabled => true,
        authmethods => [?PASSWORD_AUTH]
    }),
    SSOUser = fun(Name) ->
        #{username => Name, password => ~"Passw0rd!", sso_realm_uri => SSO}
    end,
    %% An SSO user no realm links, so only the snapshot keeps the rollback
    %% from removing it (a linked one would be kept by `remove/3`'s `in_use`).
    {ok, _} = bondy_rbac_user:add(
        SSO,
        bondy_rbac_user:new(#{
            username => ~"sso_existing", password => ~"Passw0rd!"
        })
    ),
    true = bondy_rbac_user:exists(SSO, ~"sso_existing"),
    Source = fun(Names) ->
        #{
            usernames => Names,
            authmethod => ?PASSWORD_AUTH,
            cidr => ~"10.0.0.0/8"
        }
    end,
    Grant = fun(Roles) ->
        #{
            roles => Roles,
            permissions => [~"wamp.call"],
            uri => ~"com.refused.",
            match => ~"prefix"
        }
    end,
    Cases = [
        %% Refused in the source phase, after a new SSO user.
        {
            ~"com.test.refused.source",
            {no_such_users, [~"ghost"]},
            [~"sso_new_1"],
            #{
                groups => [#{name => ~"g"}],
                users => [SSOUser(~"sso_new_1")],
                sources => [Source([~"ghost"])]
            }
        },
        %% Refused in the grant phase, after a valid grant.
        {~"com.test.refused.grant", {unknown_roles, [~"ghost"]}, [], #{
            groups => [#{name => ~"g"}],
            users => [#{username => ~"local"}],
            sources => [Source([~"local"])],
            grants => [Grant([~"g"]), Grant([~"ghost"])]
        }},
        %% An SSO user that existed before stays.
        {~"com.test.refused.existing", {unknown_roles, [~"ghost"]}, [], #{
            users => [SSOUser(~"sso_existing")],
            grants => [Grant([~"ghost"])]
        }},
        %% A user refused before a user with a new SSO user.
        {
            ~"com.test.refused.early",
            {no_such_groups, [~"no_such_group"]},
            [~"sso_new_4"],
            #{
                users => [
                    #{username => ~"bad", groups => [~"no_such_group"]},
                    SSOUser(~"sso_new_4")
                ]
            }
        }
    ],
    lists:foreach(
        fun({Uri, Expected, NewSSO, Data}) ->
            {Refusal, Uri} =
                try
                    bondy_realm:create(Data#{
                        uri => Uri,
                        sso_realm_uri => SSO,
                        security_enabled => true,
                        authmethods => [?PASSWORD_AUTH]
                    })
                catch
                    error:{_, Uri} = Raised -> Raised
                end,
            ?assertEqual({Uri, Expected}, {Uri, Refusal}),
            ?assertEqual(
                {Uri, false, [], #{}, []},
                {
                    Uri,
                    bondy_realm:exists(Uri),
                    bondy_realm:leftover_kinds(Uri),
                    bondy_realm:read_keys(Uri),
                    [N || N <- NewSSO, bondy_rbac_user:exists(SSO, N)]
                }
            ),
            _ = bondy_realm:create(#{uri => Uri}),
            ?assert(bondy_realm:exists(Uri))
        end,
        Cases
    ),
    ?assert(bondy_rbac_user:exists(SSO, ~"sso_existing")).

%% The grant on the empty URI with `prefix` is the one grant on every URI.
the_empty_prefix_grant_covers_every_uri(_) ->
    Realm = ~"com.test.empty_prefix_grant",
    ok = add_ops_realm(Realm),
    #result{} = wamp_call(~"bondy.grant.create", [
        Realm,
        #{
            ~"roles" => [~"ops"],
            ~"permissions" => [~"wamp.call"],
            ~"resources" => [#{~"uri" => ~"", ~"match" => ~"prefix"}]
        }
    ]),
    Authorize = fun(Permission, Uri) ->
        #result{args = [Answer]} = wamp_call(~"bondy.rbac.authorize", [
            Realm, ~"alice", Permission, Uri
        ]),
        Answer
    end,
    ?assertEqual(
        [true, true, true],
        [Authorize(~"wamp.call", U) || U <- [~"a", ~"a.b", ~"a.b.c.d.e"]]
    ),
    %% The grant names one permission only.
    ?assertNot(Authorize(~"wamp.register", ~"a.b")).

%% A grant on the atom `any`, as 1.2.1 and the legacy backup import stored it,
%% is not read: no listing, context or token sees it, and deleting its role
%% still clears it.
a_stored_grant_on_any_is_not_read(_) ->
    Realm = ~"com.test.stored_any_grant",
    ok = add_ops_realm(Realm),
    #result{} = wamp_call(~"bondy.grant.create", [
        Realm,
        #{
            ~"roles" => [~"ops"],
            ~"permissions" => [~"wamp.call"],
            ~"resources" => [#{~"uri" => ~"com.a.", ~"match" => ~"prefix"}]
        }
    ]),
    Table = bondy_rbac:grant_table(group),
    Key = {~"ops", any},
    ok = bondy_db:apply(
        Table,
        Realm,
        bondy_rbac:encode_key(Key),
        {set, #{resource => any, permissions => [~"wamp.register"]}}
    ),
    ?assertEqual([~"wamp.register"], bondy_rbac:do_get(Table, Realm, Key)),

    Listed = #{
        ~"resource" => #{~"uri" => ~"com.a.", ~"match" => ~"prefix"},
        ~"permissions" => [~"wamp.call"]
    },
    ?assertEqual([Listed], listed(Realm, ~"bondy.group.grants", [~"ops"])),
    ?assertEqual([Listed], listed(Realm, ~"bondy.user.grants", [~"alice"])),
    ?assertEqual(
        [Listed#{~"roles" => [~"group/ops"]}],
        listed(Realm, ~"bondy.realm.grants", [])
    ),
    ?assertEqual(
        [{{~"com.a.", ~"prefix"}, [~"wamp.call"]}],
        bondy_rbac:user_grants(Realm, ~"alice")
    ),
    #result{args = [false]} = wamp_call(
        ~"bondy.rbac.authorize",
        [Realm, ~"alice", ~"wamp.register", ~"x.y"]
    ),

    ok = bondy_rbac_group:remove(Realm, ~"ops"),
    ?assertEqual(undefined, bondy_rbac:do_get(Table, Realm, Key)).

%% @private
%% A realm with the group `ops` and its member `alice`.
add_ops_realm(Realm) ->
    _ = bondy_realm:create(#{
        uri => Realm,
        security_enabled => true,
        authmethods => [?TRUST_AUTH],
        groups => [#{name => ~"ops"}],
        users => [#{username => ~"alice", groups => [~"ops"]}]
    }),
    ok.

%% @private
%% The reply of procedure `Proc` called by the master realm's operator, who
%% may name any realm: the RESULT, or the ERROR a client would get. The
%% caught shapes are the ones the grant cases reach; the dealer turns each
%% into an ERROR the same way (`bondy_dealer:apply_static_callback/3`).
wamp_call(Proc, Args) ->
    M = bondy_wamp_message:call(1, #{}, Proc, Args),
    Ctxt = bondy_context:local_context(~"com.leapsight.bondy"),
    try bondy_wamp_api:handle_call(M, Ctxt) of
        {reply, Reply} -> Reply
    catch
        error:#error{} = E ->
            E;
        error:Reason when is_map(Reason) ->
            bondy_wamp_api_utils:maybe_error({error, Reason}, M)
    end.

%% @private
%% The grants a listing procedure returns for `Realm`, in one page.
listed(Realm, Proc, Args) ->
    #result{args = [#{~"values" := Values, ~"has_more" := false}]} =
        wamp_call(Proc, [Realm | Args]),
    Values.

%% @private
%% The error URI of a refusal and the key its details name.
refusal(#error{error_uri = Uri, kwargs = #{~"details" := #{~"key" := Key}}}) ->
    {Uri, Key}.

%% @private
add_group(Realm, Name, Parents) ->
    {ok, _} = bondy_rbac_group:add(
        Realm, bondy_rbac_group:new(#{name => Name, groups => Parents})
    ),
    ok.

%% @private
%% The HLC of a group's cell, which every write of the cell replaces.
group_hlc(Realm, Name) ->
    {ok, {_, Hlc}} = bondy_db:read(bondy_rbac_group:table(), Realm, Name),
    Hlc.

%% @private
%% The group lifecycle notifications `Fun` sends for `Realm`, as
%% `{Kind, Name}`, in the order sent.
with_group_events(Realm, Fun) ->
    ok = meck:new(bondy_event_manager, [passthrough]),
    try
        Fun(),
        [
            {Kind, Name}
         || {_,
                {bondy_event_manager, notify, [
                    {[bondy, rbac, group, Kind], R, Name}
                ]},
                _} <- meck:history(bondy_event_manager),
            R =:= Realm
        ]
    after
        ok = meck:unload(bondy_event_manager)
    end.

%% @private
%% The kinds of leftover data a create's conflict names.
conflict_kinds(#error{kwargs = #{~"details" := #{~"kinds" := Kinds}}}) ->
    lists:sort([binary_to_existing_atom(bin(K)) || K <- Kinds]).

%% @private
bin(A) when is_atom(A) -> atom_to_binary(A);
bin(B) when is_binary(B) -> B.

%% =============================================================================
%% BUILT-IN OAUTH2 GROUPS
%% =============================================================================

%% Every realm resolves `resource_owners` and `api_clients` with no stored
%% group: users and OAuth2 clients join them, nothing is written for them, the
%% listing does not show them, and `update/3` and `remove/3` see no stored group.
%% A URI with no realm resolves them too (its prototype is read without
%% raising).
oauth2_groups_are_built_in(_) ->
    Uri = builtin_uri(~"plain"),
    ok = add_trust_realm(Uri, #{}),
    Names = [~"resource_owners", ~"api_clients"],
    _ = [
        begin
            ?assertMatch(
                #{name := Name, groups := [], meta := #{~"description" := _}},
                bondy_rbac_group:lookup(Uri, Name)
            ),
            ?assert(bondy_rbac_group:exists(Uri, Name))
        end
     || Name <- Names
    ],
    %% The 1.2.1 gateway's text: a member's metadata merges it.
    ?assertEqual(
        [
            ~"A group of entities capable of granting access to a protected resource. When the resource owner is a person, it is referred to as an end-user.",
            ~"A group of applications making protected resource requests through Bondy API Gateway by themselves or on behalf of a Resource Owner."
        ],
        [
            maps:get(
                ~"description",
                bondy_rbac_group:meta(bondy_rbac_group:lookup(Uri, Name))
            )
         || Name <- Names
        ]
    ),
    {ok, _} = bondy_rbac_user:add(
        Uri,
        bondy_rbac_user:new(#{
            username => ~"member", groups => [~"api_clients"]
        })
    ),
    {ok, _} = bondy_oauth2_client:add(Uri, #{
        ~"client_id" => ~"builtin_client",
        ~"client_secret" => ~"client-secret-0"
    }),
    Table = bondy_namespace_catalog:table(security_groups),
    Listed = [bondy_rbac_group:name(G) || G <- bondy_rbac_group:list(Uri)],
    _ = [
        begin
            ?assertEqual({error, not_found}, bondy_db:read(Table, Uri, Name)),
            ?assertNot(lists:member(Name, Listed)),
            ?assertEqual(
                {error, unknown_group},
                bondy_rbac_group:update(Uri, Name, #{meta => #{}})
            ),
            ?assertEqual(
                {error, unknown_group}, bondy_rbac_group:remove(Uri, Name)
            )
        end
     || Name <- Names
    ],
    NoRealm = builtin_uri(~"no_realm"),
    ?assertMatch(
        #{name := ~"api_clients"},
        bondy_rbac_group:lookup(NoRealm, ~"api_clients")
    ).

%% A grant on the built-in `api_clients`, in a realm that stores no such group,
%% authorizes its members and nobody else.
a_grant_on_a_built_in_group_applies(_) ->
    Uri = builtin_uri(~"grant"),
    ok = add_trust_realm(Uri, #{
        users => [
            #{username => ~"member", groups => [~"api_clients"]},
            #{username => ~"outsider"}
        ]
    }),
    ok = bondy_rbac:grant(Uri, builtin_grant(~"api_clients")),
    ?assertEqual(ok, authorize_call(Uri, ~"member")),
    ?assertError({not_authorized, _}, authorize_call(Uri, ~"outsider")).

%% A grant on the built-in `api_clients` made in a prototype that stores no such
%% group reaches a member in a child realm that stores none either.
a_prototype_grant_on_a_built_in_group_applies(_) ->
    Proto = builtin_uri(~"proto_grant"),
    ok = add_trust_realm(Proto, #{
        is_prototype => true, grants => [builtin_grant(~"api_clients")]
    }),
    Child = builtin_uri(~"proto_grant_child"),
    ok = add_trust_realm(Child, #{
        prototype_uri => Proto,
        users => [#{username => ~"member", groups => [~"api_clients"]}]
    }),
    ?assertEqual(ok, authorize_call(Child, ~"member")).

%% A stored `api_clients` takes precedence over the built-in: its parent's grant
%% reaches its members. Once it is removed, the built-in, with no parent,
%% resolves again.
a_stored_oauth2_group_wins(_) ->
    Uri = builtin_uri(~"stored"),
    ok = add_trust_realm(Uri, #{
        groups => [
            #{name => ~"parent"},
            #{name => ~"api_clients", groups => [~"parent"]}
        ],
        users => [#{username => ~"member", groups => [~"api_clients"]}],
        grants => [builtin_grant(~"parent")]
    }),
    ?assertEqual(ok, authorize_call(Uri, ~"member")),
    ok = bondy_rbac_group:remove(Uri, ~"api_clients"),
    ?assertMatch(
        #{name := ~"api_clients", groups := []},
        bondy_rbac_group:lookup(Uri, ~"api_clients")
    ).

%% A prototype's stored `api_clients` takes precedence over the built-in in a
%% child realm: the prototype group's parent grant reaches the child's member.
a_prototype_oauth2_group_wins(_) ->
    Proto = builtin_uri(~"proto_stored"),
    ok = add_trust_realm(Proto, #{
        is_prototype => true,
        groups => [
            #{name => ~"parent"},
            #{name => ~"api_clients", groups => [~"parent"]}
        ],
        grants => [builtin_grant(~"parent")]
    }),
    Child = builtin_uri(~"proto_stored_child"),
    ok = add_trust_realm(Child, #{
        prototype_uri => Proto,
        users => [#{username => ~"member", groups => [~"api_clients"]}]
    }),
    ?assertEqual(ok, authorize_call(Child, ~"member")).

%% @private
%% A URI no earlier run used: the store is durable across runs.
builtin_uri(Name) ->
    N = integer_to_binary(erlang:unique_integer([positive])),
    T = integer_to_binary(erlang:system_time(millisecond)),
    <<"com.test.builtin.", Name/binary, ".", T/binary, ".", N/binary>>.

%% @private
%% `bondy_realm:create/1` raises on a refusal.
add_trust_realm(Uri, Extra) ->
    Base = #{
        uri => Uri, security_enabled => true, authmethods => [?TRUST_AUTH]
    },
    _ = bondy_realm:create(maps:merge(Base, Extra)),
    ok.

%% @private
builtin_grant(Role) ->
    #{
        permissions => [~"wamp.call"],
        uri => ~"com.builtin.",
        match => ~"prefix",
        roles => [Role]
    }.

%% @private
authorize_call(Uri, Username) ->
    bondy_rbac:authorize(
        ~"wamp.call", ~"com.builtin.op", bondy_rbac:get_context(Uri, Username)
    ).
