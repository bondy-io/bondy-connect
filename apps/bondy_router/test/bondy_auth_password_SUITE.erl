%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_auth_password_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-include("bondy.hrl").
-include("bondy_security.hrl").

-define(U1, <<"user_1">>).
-define(U2, <<"user_2">>).
-define(U3, <<"user_3">>).
-define(U4, <<"user_no_password">>).
-define(U_L10, <<"legacy_v10_user">>).
-define(U_L11, <<"legacy_v11_user">>).
-define(P1, <<"aWe11KeptSecret">>).
-define(P2, <<"An0therWe11KeptSecret">>).

-compile([nowarn_export_all, export_all]).

all() ->
    [
        test_1,
        test_2,

        user1_allowed_from_any_ip,
        user2_rejected_outside_cidr,
        user2_allowed_within_cidr,

        correct_password_succeeds,
        wrong_password_fails,
        empty_password_string_fails,

        challenge_returns_true_empty_map,

        method_not_in_realm_rejected,
        invalid_method_name_rejected,
        already_set_method_mismatch,

        user_without_password_excluded,

        anonymous_user_password_not_available,

        nonexistent_user_error,

        nonexistent_realm_error,

        authenticate_returns_empty_extra,

        context_accessors,

        password_coexists_with_other_methods,
        legacy_password_offers_password_not_cra,

        full_challenge_authenticate_flow,

        multiple_source_cidrs,

        %% The AE fence refuses non-bearer methods too
        aae_fence_refuses_password_when_stale,
        aae_fence_follows_the_listener,
        aae_fence_is_switched_per_listener_at_runtime,
        aae_fence_refuses_without_the_security_tables,
        aae_fence_alarm_measures_the_refusal,
        aae_fence_alarm_follows_the_fence,

        oidc_is_not_an_authmethod,
        a_source_for_a_method_without_wamp_auth_is_skipped
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    RealmUri = <<"com.example.test.auth_password">>,
    ok = add_realm(RealmUri),
    MultiRealmUri = <<"com.example.test.auth_password_multi">>,
    ok = add_multi_method_realm(MultiRealmUri),
    MultiCidrRealmUri = <<"com.example.test.auth_password_cidr">>,
    ok = add_multi_cidr_realm(MultiCidrRealmUri),
    [
        {realm_uri, RealmUri},
        {multi_realm_uri, MultiRealmUri},
        {multi_cidr_realm_uri, MultiCidrRealmUri}
        | Config
    ].

end_per_suite(Config) ->
    {save_config, Config}.

add_realm(RealmUri) ->
    Config = #{
        uri => RealmUri,
        description => <<"A test realm">>,
        authmethods => [
            ?PASSWORD_AUTH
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
                username => ?U4,
                groups => [],
                meta => #{}
            }
        ],
        sources => [
            #{
                usernames => [?U1],
                authmethod => ?PASSWORD_AUTH,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => [?U2],
                authmethod => ?PASSWORD_AUTH,
                cidr => <<"192.168.0.0/16">>
            },
            #{
                usernames => [?U4],
                authmethod => ?PASSWORD_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    },
    _ = bondy_realm:create(Config),
    ok.

add_multi_method_realm(RealmUri) ->
    Config = #{
        uri => RealmUri,
        description => <<"A realm with multiple auth methods">>,
        authmethods => [
            ?PASSWORD_AUTH,
            ?WAMP_CRA_AUTH,
            ?WAMP_ANON_AUTH
        ],
        security_enabled => true,
        grants => [
            #{
                permissions => [<<"wamp.call">>],
                uri => <<"">>,
                match => <<"prefix">>,
                roles => <<"all">>
            }
        ],
        users => [
            #{
                username => ?U3,
                password => ?P2,
                groups => [],
                meta => #{}
            }
        ],
        sources => [
            #{
                usernames => [?U3],
                authmethod => ?PASSWORD_AUTH,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => [?U3],
                authmethod => ?WAMP_CRA_AUTH,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => all,
                authmethod => ?WAMP_ANON_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    },
    _ = bondy_realm:create(Config),
    ok.

add_multi_cidr_realm(RealmUri) ->
    Config = #{
        uri => RealmUri,
        description => <<"A realm testing multiple CIDRs per user">>,
        authmethods => [
            ?PASSWORD_AUTH
        ],
        security_enabled => true,
        grants => [
            #{
                permissions => [<<"wamp.call">>],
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
            }
        ],
        sources => [
            #{
                usernames => [?U1],
                authmethod => ?PASSWORD_AUTH,
                cidr => <<"10.0.0.0/8">>
            },
            #{
                usernames => [?U1],
                authmethod => ?PASSWORD_AUTH,
                cidr => <<"172.16.0.0/12">>
            }
        ]
    },
    _ = bondy_realm:create(Config),
    ok.

oidc_is_not_an_authmethod(_Config) ->
    ?assertError(
        #{code := invalid_datatype, key := ~"authmethods"},
        bondy_realm:create(#{
            uri => ~"com.example.test.auth_password_oidc",
            authmethods => [?PASSWORD_AUTH, ~"oidc"],
            security_enabled => true
        })
    ).

%% `tls` and `oidcrp` have no WAMP authentication module. A source that names
%% one for a user must not stop that user from using another method.
a_source_for_a_method_without_wamp_auth_is_skipped(_Config) ->
    RealmUri = ~"com.example.test.auth_password_no_wamp_auth",
    _ = bondy_realm:create(#{
        uri => RealmUri,
        authmethods => [?PASSWORD_AUTH, ?WAMP_TLS_AUTH, ?OIDCRP_AUTH],
        security_enabled => true,
        users => [#{username => ?U1, password => ?P1, groups => []}],
        sources => [
            #{usernames => [?U1], authmethod => M, cidr => ~"0.0.0.0/0"}
         || M <- [?PASSWORD_AUTH, ?WAMP_TLS_AUTH, ?OIDCRP_AUTH]
        ]
    }),
    {ok, Ctxt} = bondy_auth:init(
        bondy_session_id:new(), RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    ?assertEqual([?PASSWORD_AUTH], bondy_auth:available_methods(Ctxt)).

test_1(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),
    Roles = [],
    SourceIP = {127, 0, 0, 1},

    {ok, Ctxt1} = bondy_auth:init(SessionId, RealmUri, ?U1, Roles, SourceIP),

    ?assertEqual(
        true,
        lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(Ctxt1))
    ),

    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt1)
    ),
    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P2, undefined, Ctxt1)
    ),

    ?assertMatch(
        {error, method_not_allowed},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, ?P1, undefined, Ctxt1)
    ),

    ?assertMatch(
        {error, invalid_method},
        bondy_auth:authenticate(<<"foo">>, ?P1, undefined, Ctxt1)
    ),

    %% user 2 is not granted access from Peer (see test_2)
    {ok, Ctxt2} = bondy_auth:init(SessionId, RealmUri, ?U2, Roles, SourceIP),

    ?assertEqual(
        false,
        lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(Ctxt2))
    ),

    ?assertMatch(
        {error, method_not_allowed},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt2)
    ).

test_2(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),
    Roles = [],
    SourceIP = {192, 168, 1, 45},

    {ok, Ctxt2} = bondy_auth:init(SessionId, RealmUri, ?U2, Roles, SourceIP),

    ?assertEqual(
        true,
        lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(Ctxt2))
    ),

    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt2)
    ),
    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P2, undefined, Ctxt2)
    ),

    ?assertMatch(
        {error, method_not_allowed},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, ?P1, undefined, Ctxt2)
    ),

    ?assertMatch(
        {error, invalid_method},
        bondy_auth:authenticate(<<"foo">>, ?P1, undefined, Ctxt2)
    ),

    %% user 1 is granted access from any net (see test_1)
    {ok, Ctxt1} = bondy_auth:init(SessionId, RealmUri, ?U1, Roles, SourceIP),

    ?assertEqual(
        true,
        lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(Ctxt1))
    ),

    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt1)
    ).

%% =============================================================================
%% SOURCE / CIDR FILTERING
%% =============================================================================

user1_allowed_from_any_ip(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    %% U1 has source 0.0.0.0/0 — should work from localhost
    {ok, C1} = bondy_auth:init(SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}),
    ?assert(lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(C1))),

    {ok, C2} = bondy_auth:init(SessionId, RealmUri, ?U1, [], {10, 0, 0, 5}),
    ?assert(lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(C2))),

    {ok, C3} = bondy_auth:init(SessionId, RealmUri, ?U1, [], {8, 8, 8, 8}),
    ?assert(lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(C3))).

user2_rejected_outside_cidr(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    %% U2 has source 192.168.0.0/16 — should be rejected from 10.x.x.x
    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U2, [], {10, 0, 0, 1}
    ),
    ?assertNot(
        lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(Ctxt))
    ),

    ?assertMatch(
        {error, method_not_allowed},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt)
    ).

user2_allowed_within_cidr(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    %% U2 has source 192.168.0.0/16 — should succeed from 192.168.x.x
    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U2, [], {192, 168, 50, 100}
    ),
    ?assert(lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(Ctxt))),
    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt)
    ).

aae_fence_refuses_password_when_stale(Config) ->
    %% The AE freshness fence lives in the common `bondy_auth:authenticate/4`
    %% path, so a stale/isolated node refuses EVERY method — not just the
    %% bearer-token path. This case covers password auth (a non-oauth2 method).
    %%
    %% The refusal is conditional on clustering being enabled: with clustering
    %% disabled there is no peer to lag and the node authenticates (asserted
    %% first), so the stale refusal is exercised against a membership with an
    %% unreachable peer.
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),
    {ok, Ctxt} = bondy_auth:init(SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}),

    %% AAE off (the default): the fence is a no-op, the correct password works.
    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt)
    ),

    ok = application:set_env(bondy_oplog, aae_enabled, true),
    ok = application:set_env(bondy_router, auth_fence_on_isolation, refuse),
    try
        %% Clustering disabled: no peer to lag, so password auth still works
        %% with AAE on.
        ok = application:set_env(bondy_cluster, enabled, false),
        ok = bondy_ct:aae_reset_all_stale(),
        ok = bondy_ct:aae_bump_isolated_all(),
        ?assertMatch(
            {ok, _, _},
            bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt)
        ),
        ok = application:set_env(bondy_cluster, enabled, true),

        %% A member that cannot reach its peer: the security tables read
        %% stale, so the common fence refuses with the generic, method-agnostic
        %% reason — even though the password itself is correct.
        ok = bondy_ct:aae_mock_unreachable_peer(),
        try
            ok = bondy_ct:aae_reset_all_stale(),
            ok = bondy_ct:aae_bump_isolated_all(),
            ?assertEqual(
                {error, temporarily_unavailable},
                bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt)
            )
        after
            ok = bondy_ct:aae_unmock_unreachable_peer()
        end
    after
        ok = application:set_env(bondy_cluster, enabled, true),
        ok = application:set_env(bondy_router, auth_fence_on_isolation, refuse),
        ok = application:set_env(bondy_oplog, aae_enabled, false)
    end,

    %% Restored to the default — the fence is dormant and auth resumes.
    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt)
    ).

%% =============================================================================
%% PASSWORD VERIFICATION
%% =============================================================================

%% The fence is set per listener (`listeners.<name>.auth_fence`). On this node
%% `admin` serves the Admin API and states no value, so it exempts the master
%% realm only; `admin_api_https` states `off`; `api_gateway_http` is fenced.
%% With the security tables stale:
%% - `bondy_auth:security_fence/2` admits the master realm on `admin`, and any
%%   realm on `admin_api_https`, and refuses every other combination, an
%%   unknown listener, a binary name and no listener included;
%% - `bondy_auth:authenticate/4` follows it: a user of this suite's realm is
%%   admitted on `admin_api_https` and refused on `admin`, on
%%   `api_gateway_http` and with no listener;
%% - a decoy on `admin_api_https` is not refused by the fence, and one on
%%   `api_gateway_http` is, as a stored user is on each.
%% Not covered: that the decoy's error on an unfenced listener equals a stored
%% user's wrong-password error, and the transports that set the listener.
aae_fence_follows_the_listener(Config) ->
    RealmUri = ?config(realm_uri, Config),
    IP = {127, 0, 0, 1},
    ?assertMatch(
        {ok, #{auth_fence := master_realm}},
        bondy_listener_manager:listener(admin)
    ),
    ?assertMatch(
        {ok, #{auth_fence := off}},
        bondy_listener_manager:listener(admin_api_https)
    ),
    ?assertMatch(
        {ok, #{auth_fence := on}},
        bondy_listener_manager:listener(api_gateway_http)
    ),
    Auth = fun(Opts) ->
        {ok, Ctxt} = bondy_auth:init(
            bondy_session_id:new(), RealmUri, ?U1, [], IP, Opts
        ),
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt)
    end,
    Refused = {error, temporarily_unavailable},

    ok = application:set_env(bondy_oplog, aae_enabled, true),
    ok = application:set_env(bondy_router, auth_fence_on_isolation, refuse),
    ok = bondy_ct:aae_mock_unreachable_peer(),
    try
        ok = bondy_ct:aae_reset_all_stale(),
        ok = bondy_ct:aae_bump_isolated_all(),
        ?assertEqual(Refused, bondy_auth:security_fence()),

        Master = ?MASTER_REALM_URI,
        lists:foreach(
            fun({Listener, Uri, Expected}) ->
                ?assertEqual(
                    Expected,
                    bondy_auth:security_fence(Listener, Uri),
                    {Listener, Uri}
                )
            end,
            [
                {admin, Master, ok},
                {admin, RealmUri, Refused},
                {admin_api_https, Master, ok},
                {admin_api_https, RealmUri, ok},
                {api_gateway_http, Master, Refused},
                {api_gateway_http, RealmUri, Refused},
                {no_such_listener, Master, Refused},
                {~"admin", Master, Refused},
                {undefined, Master, Refused}
            ]
        ),

        ?assertMatch({ok, _, _}, Auth(#{listener => admin_api_https})),
        lists:foreach(
            fun(Opts) -> ?assertEqual(Refused, Auth(Opts), Opts) end,
            [#{listener => admin}, #{listener => api_gateway_http}, #{}]
        ),

        {ok, Realm} = bondy_realm:lookup(RealmUri),
        Decoy = fun(Listener) ->
            D0 = bondy_auth:decoy(
                bondy_session_id:new(),
                Realm,
                ~"ghost",
                undefined,
                ?WAMP_CRA_AUTH,
                IP,
                #{listener => Listener}
            ),
            {true, _, D1} = bondy_auth:challenge(?WAMP_CRA_AUTH, #{}, D0),
            bondy_auth:authenticate(?WAMP_CRA_AUTH, ~"bad", undefined, D1)
        end,
        ?assertEqual(Refused, Decoy(api_gateway_http)),
        {error, Unfenced} = Decoy(admin_api_https),
        ?assertNotEqual(temporarily_unavailable, Unfenced)
    after
        ok = bondy_ct:aae_unmock_unreachable_peer(),
        ok = application:set_env(bondy_router, auth_fence_on_isolation, refuse),
        ok = application:set_env(bondy_oplog, aae_enabled, false)
    end.

%% The listener setting is a gate in front of the node's policy, and it can be
%% changed at runtime (`bondy_auth:set_listener_fence/2`). With the security
%% tables stale and no peer connected:
%% - turning the fence off on `api_gateway_http` admits there, and `wamp_tcp`
%%   still refuses;
%% - turning it on on `admin_api_https`, which is configured `off`, refuses
%%   there;
%% - `default` returns each listener to its configured setting;
%% - a listener has no policy of its own: with the fence on it follows the
%%   node's policy, so `proceed` on the node admits on every fenced listener.
aae_fence_is_switched_per_listener_at_runtime(Config) ->
    RealmUri = ?config(realm_uri, Config),
    Refused = {error, temporarily_unavailable},
    Fence = fun(Listener) -> bondy_auth:security_fence(Listener, RealmUri) end,
    ?assertEqual(
        {error, not_found},
        bondy_auth:set_listener_fence(no_such_listener, off)
    ),
    ok = application:set_env(bondy_oplog, aae_enabled, true),
    ok = bondy_ct:aae_mock_unreachable_peer(),
    try
        ok = bondy_ct:aae_reset_all_stale(),
        ?assertEqual(
            [Refused, Refused, ok],
            [Fence(L) || L <- [api_gateway_http, wamp_tcp, admin_api_https]]
        ),

        ok = bondy_auth:set_listener_fence(api_gateway_http, off),
        ok = bondy_auth:set_listener_fence(admin_api_https, on),
        ?assertEqual({ok, off}, bondy_auth:listener_fence(api_gateway_http)),
        ?assertEqual(
            [ok, Refused, Refused],
            [Fence(L) || L <- [api_gateway_http, wamp_tcp, admin_api_https]]
        ),

        ok = bondy_auth:set_listener_fence(api_gateway_http, default),
        ok = bondy_auth:set_listener_fence(admin_api_https, default),
        ?assertEqual({ok, on}, bondy_auth:listener_fence(api_gateway_http)),
        ?assertEqual({ok, off}, bondy_auth:listener_fence(admin_api_https)),
        ?assertEqual(
            [Refused, Refused, ok],
            [Fence(L) || L <- [api_gateway_http, wamp_tcp, admin_api_https]]
        ),

        ok = bondy_auth:set_fence_on_isolation(proceed),
        ?assertEqual(
            [ok, ok, ok],
            [Fence(L) || L <- [api_gateway_http, wamp_tcp, admin_api_https]]
        )
    after
        ok = application:unset_env(bondy_router, auth_fence_listeners),
        ok = bondy_auth:set_fence_on_isolation(refuse),
        ok = bondy_ct:aae_unmock_unreachable_peer(),
        ok = application:set_env(bondy_oplog, aae_enabled, false)
    end.

%% While the catalogue has not provisioned the security tables the fence
%% refuses under every policy and with clustering disabled: there is no view to
%% read. The catalogue lookup is mocked to answer `undefined` for every table.
aae_fence_refuses_without_the_security_tables(_Config) ->
    Refused = {error, temporarily_unavailable},
    ok = application:set_env(bondy_oplog, aae_enabled, true),
    ok = meck:new(bondy_namespace_catalog, [passthrough, no_link]),
    ok = meck:expect(bondy_namespace_catalog, table, fun(_) -> undefined end),
    try
        ?assertEqual({stale, []}, bondy_auth:fence_freshness()),
        lists:foreach(
            fun(Policy) ->
                ok = bondy_auth:set_fence_on_isolation(Policy),
                ?assertEqual(Refused, bondy_auth:security_fence(), Policy)
            end,
            [refuse, proceed, quorum]
        ),
        ok = application:set_env(bondy_cluster, enabled, false),
        ?assertEqual(Refused, bondy_auth:security_fence())
    after
        ok = application:set_env(bondy_cluster, enabled, true),
        ok = meck:unload(bondy_namespace_catalog),
        ok = bondy_auth:set_fence_on_isolation(refuse),
        ok = application:set_env(bondy_oplog, aae_enabled, false)
    end.

%% The alarm measures how long the fence has refused
%% (`bondy_aae_reactor`), with a threshold of 200 ms here:
%% - a first check that sees the fence refuse raises nothing, and a check
%%   after the threshold raises;
%% - once the fence admits, the alarm clears and the measure starts again, so
%%   the next refusal is not raised at once;
%% - a node whose every enabled listener has the fence off raises nothing,
%%   and `bondy_auth:fenced_listeners_refuse/0` is `false` there;
%% - under `quorum` without a majority the fence refuses on a fresh view, and
%%   the alarm's `namespaces` detail is then empty.
aae_fence_alarm_measures_the_refusal(_Config) ->
    Check = fun() -> ok = bondy_aae_reactor:check_auth_fence() end,
    Fresh = fun() ->
        ok = application:set_env(bondy_cluster, enabled, false),
        ok = bondy_ct:aae_bump_isolated_all(),
        ok = application:set_env(bondy_cluster, enabled, true)
    end,
    ok = application:set_env(bondy_oplog, aae_enabled, true),
    ok = application:set_env(bondy_router, auth_fence_alarm_ms, 200),
    ok = bondy_ct:aae_mock_unreachable_peer(),
    try
        Fresh(),
        Check(),
        ?assertEqual(none, await_fence_alarm(cleared)),

        ok = bondy_ct:aae_reset_all_stale(),
        Check(),
        timer:sleep(50),
        ?assertEqual(none, fence_alarm()),
        timer:sleep(200),
        Check(),
        ?assertMatch(
            #{details := #{namespaces := [_ | _]}}, await_fence_alarm(raised)
        ),

        Fresh(),
        Check(),
        ?assertEqual(none, await_fence_alarm(cleared)),
        ok = bondy_ct:aae_reset_all_stale(),
        Check(),
        timer:sleep(50),
        ?assertEqual(none, fence_alarm()),

        timer:sleep(200),
        Enabled = [
            N
         || #{name := N, enabled := true} <- bondy_listener_manager:listeners()
        ],
        [ok = bondy_auth:set_listener_fence(N, off) || N <- Enabled],
        ?assertEqual(false, bondy_auth:fenced_listeners_refuse()),
        Check(),
        ?assertEqual(none, await_fence_alarm(cleared)),
        [ok = bondy_auth:set_listener_fence(N, default) || N <- Enabled],
        ?assertEqual(true, bondy_auth:fenced_listeners_refuse()),

        Fresh(),
        ok = bondy_auth:set_fence_on_isolation(quorum),
        ?assertEqual(ok, bondy_auth:fence_freshness()),
        Check(),
        timer:sleep(250),
        Check(),
        ?assertMatch(
            #{details := #{namespaces := []}}, await_fence_alarm(raised)
        )
    after
        ok = application:unset_env(bondy_router, auth_fence_listeners),
        ok = bondy_auth:set_fence_on_isolation(refuse),
        ok = bondy_ct:aae_unmock_unreachable_peer(),
        ok = application:unset_env(bondy_router, auth_fence_alarm_ms),
        ok = application:set_env(bondy_oplog, aae_enabled, false),
        ok = bondy_aae_reactor:check_auth_fence()
    end.

%% The alarm follows the fence and its threshold: it is raised once the fence
%% has refused for the threshold, cleared and held off by a threshold of `0`,
%% raised again when the threshold returns, and cleared when the fence admits
%% (here, with clustering disabled).
aae_fence_alarm_follows_the_fence(_Config) ->
    ok = application:set_env(bondy_oplog, aae_enabled, true),
    ok = application:set_env(bondy_router, auth_fence_on_isolation, refuse),
    ok = application:set_env(bondy_router, auth_fence_alarm_ms, 1),
    try
        ok = bondy_ct:aae_mock_unreachable_peer(),
        try
            ok = bondy_ct:aae_reset_all_stale(),
            %% The first check records when the fence was seen to refuse; the
            %% alarm is raised by a check at least the threshold later.
            ok = bondy_aae_reactor:check_auth_fence(),
            timer:sleep(5),
            ok = bondy_aae_reactor:check_auth_fence(),
            ?assertMatch(
                #{details := #{namespaces := [_ | _], threshold_ms := 1}},
                await_fence_alarm(raised)
            ),

            ok = application:set_env(bondy_router, auth_fence_alarm_ms, 0),
            ok = bondy_aae_reactor:check_auth_fence(),
            ?assertEqual(none, await_fence_alarm(cleared)),

            ok = application:set_env(bondy_router, auth_fence_alarm_ms, 1),
            ok = bondy_aae_reactor:check_auth_fence(),
            ?assertMatch(#{}, await_fence_alarm(raised))
        after
            ok = bondy_ct:aae_unmock_unreachable_peer()
        end,

        ok = application:set_env(bondy_cluster, enabled, false),
        ok = bondy_ct:aae_bump_isolated_all(),
        ?assertEqual(ok, bondy_auth:security_fence()),
        ok = bondy_aae_reactor:check_auth_fence(),
        ?assertEqual(none, await_fence_alarm(cleared))
    after
        ok = application:set_env(bondy_cluster, enabled, true),
        ok = application:unset_env(bondy_router, auth_fence_alarm_ms),
        ok = application:set_env(bondy_oplog, aae_enabled, false)
    end.

correct_password_succeeds(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt)
    ).

wrong_password_fails(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P2, undefined, Ctxt)
    ),
    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(
            ?PASSWORD_AUTH, <<"totally_wrong">>, undefined, Ctxt
        )
    ).

empty_password_string_fails(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(?PASSWORD_AUTH, <<>>, undefined, Ctxt)
    ).

%% =============================================================================
%% CHALLENGE STEP
%% =============================================================================

challenge_returns_true_empty_map(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),

    {true, Extra, Ctxt1} = bondy_auth:challenge(
        ?PASSWORD_AUTH, #{}, Ctxt0
    ),
    ?assertEqual(#{}, Extra),

    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, Ctxt1)
    ).

%% =============================================================================
%% METHOD SELECTION
%% =============================================================================

method_not_in_realm_rejected(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),

    %% The realm only allows PASSWORD_AUTH; CRA should not be available
    ?assertNot(
        lists:member(?WAMP_CRA_AUTH, bondy_auth:available_methods(Ctxt))
    ),
    ?assertMatch(
        {error, method_not_allowed},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, ?P1, undefined, Ctxt)
    ).

invalid_method_name_rejected(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),

    ?assertMatch(
        {error, invalid_method},
        bondy_auth:authenticate(
            <<"nonexistent_method">>, ?P1, undefined, Ctxt
        )
    ).

already_set_method_mismatch(Config) ->
    RealmUri = ?config(multi_realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U3, [], {127, 0, 0, 1}
    ),

    {true, _, Ctxt1} = bondy_auth:challenge(?PASSWORD_AUTH, #{}, Ctxt0),

    ?assertMatch(
        {error, invalid_method},
        bondy_auth:authenticate(?WAMP_CRA_AUTH, ?P2, undefined, Ctxt1)
    ).

%% =============================================================================
%% USER WITHOUT PASSWORD
%% =============================================================================

user_without_password_excluded(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    %% U4 has no password — password auth should not be available even
    %% though the source allows it
    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U4, [], {127, 0, 0, 1}
    ),
    ?assertNot(
        lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(Ctxt))
    ),
    ?assertMatch(
        {error, method_not_allowed},
        bondy_auth:authenticate(?PASSWORD_AUTH, <<"anything">>, undefined, Ctxt)
    ).

%% =============================================================================
%% ANONYMOUS USER
%% =============================================================================

anonymous_user_password_not_available(Config) ->
    RealmUri = ?config(multi_realm_uri, Config),
    SessionId = bondy_session_id:new(),

    %% Anonymous users cannot use password auth (requires identification)
    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, anonymous, undefined, {127, 0, 0, 1}
    ),
    ?assertNot(
        lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(Ctxt))
    ).

%% =============================================================================
%% ERROR CASES
%% =============================================================================

nonexistent_user_error(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    ?assertMatch(
        {error, {no_such_user, <<"ghost_user">>}},
        bondy_auth:init(
            SessionId, RealmUri, <<"ghost_user">>, [], {127, 0, 0, 1}
        )
    ).

nonexistent_realm_error(_Config) ->
    SessionId = bondy_session_id:new(),

    ?assertMatch(
        {error, {no_such_realm, <<"com.does.not.exist">>}},
        bondy_auth:init(
            SessionId,
            <<"com.does.not.exist">>,
            ?U1,
            [],
            {127, 0, 0, 1}
        )
    ).

%% =============================================================================
%% RETURN VALUES
%% =============================================================================

authenticate_returns_empty_extra(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),
    {ok, Extra, _} = bondy_auth:authenticate(
        ?PASSWORD_AUTH, ?P1, undefined, Ctxt
    ),
    ?assertEqual(#{}, Extra).

%% =============================================================================
%% CONTEXT ACCESSORS
%% =============================================================================

context_accessors(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),
    SourceIP = {127, 0, 0, 1},

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], SourceIP
    ),

    ?assertEqual(RealmUri, bondy_auth:realm_uri(Ctxt)),
    ?assertEqual(SessionId, bondy_auth:session_id(Ctxt)),
    ?assertEqual(?U1, bondy_auth:user_id(Ctxt)),
    ?assertEqual(SourceIP, bondy_auth:source_ip(Ctxt)),
    ?assertNotEqual(undefined, bondy_auth:user(Ctxt)).

%% =============================================================================
%% MULTIPLE AUTH METHODS
%% =============================================================================

password_coexists_with_other_methods(Config) ->
    RealmUri = ?config(multi_realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt} = bondy_auth:init(
        SessionId, RealmUri, ?U3, [], {127, 0, 0, 1}
    ),

    Methods = bondy_auth:available_methods(Ctxt),

    %% Both password and CRA should be available (user has password with
    %% a protocol in [cra, scram])
    ?assert(lists:member(?PASSWORD_AUTH, Methods)),
    ?assert(lists:member(?WAMP_CRA_AUTH, Methods)),

    %% Anonymous should NOT be available (user is identified)
    ?assertNot(lists:member(?WAMP_ANON_AUTH, Methods)),

    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P2, undefined, Ctxt)
    ).

legacy_password_offers_password_not_cra(Config) ->
    RealmUri = ?config(multi_realm_uri, Config),
    Password = ~"aLegacyS3cretValue",
    Salt = crypto:strong_rand_bytes(16),
    Hash = fun(HashFun, Len) ->
        crypto:pbkdf2_hmac(HashFun, Password, Salt, 4096, Len)
    end,
    Legacy = [
        {?U_L10, #{
            version => ~"1.0",
            auth_name => pbkdf2,
            hash_func => sha,
            iterations => 4096,
            salt => Salt,
            hash_pass => binary:encode_hex(Hash(sha, 20), lowercase)
        }},
        {?U_L11, #{
            version => ~"1.1",
            auth_name => pbkdf2,
            hash_func => sha256,
            iterations => 4096,
            hash_len => 32,
            salt => Salt,
            hash_pass => base64:encode(Hash(sha256, 32))
        }}
    ],
    lists:foreach(
        fun({Username, LegacyPassword}) ->
            User0 = bondy_rbac_user:new(#{
                username => Username,
                password => ~"placeholder-password",
                groups => []
            }),
            User = maps:put(password, LegacyPassword, User0),
            ok = bondy_rbac_user:import_legacy(RealmUri, Username, User),
            _ = [
                {ok, _} = bondy_rbac_source:add(RealmUri, #{
                    usernames => [Username],
                    authmethod => Method,
                    cidr => ~"0.0.0.0/0"
                })
             || Method <- [?PASSWORD_AUTH, ?WAMP_CRA_AUTH]
            ],

            Methods = bondy_auth:available_methods(
                legacy_ctxt(RealmUri, Username)
            ),
            ?assert(lists:member(?PASSWORD_AUTH, Methods)),
            ?assertNot(lists:member(?WAMP_CRA_AUTH, Methods)),

            ?assertMatch(
                {ok, _, _},
                bondy_auth:authenticate(
                    ?PASSWORD_AUTH,
                    Password,
                    undefined,
                    legacy_ctxt(RealmUri, Username)
                )
            ),
            ?assertMatch(
                {error, _},
                bondy_auth:authenticate(
                    ?PASSWORD_AUTH,
                    ~"not-the-password",
                    undefined,
                    legacy_ctxt(RealmUri, Username)
                )
            )
        end,
        Legacy
    ).

legacy_ctxt(RealmUri, Username) ->
    {ok, Ctxt} = bondy_auth:init(
        bondy_session_id:new(), RealmUri, Username, [], {127, 0, 0, 1}
    ),
    Ctxt.

%% =============================================================================
%% FULL CHALLENGE-AUTHENTICATE FLOW
%% =============================================================================

full_challenge_authenticate_flow(Config) ->
    RealmUri = ?config(realm_uri, Config),
    SessionId = bondy_session_id:new(),

    {ok, Ctxt0} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {127, 0, 0, 1}
    ),

    {true, ChallengeExtra, Ctxt1} = bondy_auth:challenge(
        ?PASSWORD_AUTH, #{}, Ctxt0
    ),
    ?assertEqual(#{}, ChallengeExtra),

    {ok, AuthExtra, Ctxt2} = bondy_auth:authenticate(
        ?PASSWORD_AUTH, ?P1, undefined, Ctxt1
    ),
    ?assertEqual(#{}, AuthExtra),

    ?assertEqual(?PASSWORD_AUTH, bondy_auth:method(Ctxt2)),

    ?assertMatch(
        {error, bad_signature},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P2, undefined, Ctxt1)
    ).

%% =============================================================================
%% MULTIPLE SOURCE CIDRS
%% =============================================================================

multiple_source_cidrs(Config) ->
    RealmUri = ?config(multi_cidr_realm_uri, Config),
    SessionId = bondy_session_id:new(),

    %% User has sources for 10.0.0.0/8 and 172.16.0.0/12.
    %% Should work from both ranges.
    {ok, C1} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {10, 0, 0, 5}
    ),
    ?assert(lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(C1))),
    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, C1)
    ),

    {ok, C2} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {172, 16, 5, 1}
    ),
    ?assert(lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(C2))),
    ?assertMatch(
        {ok, _, _},
        bondy_auth:authenticate(?PASSWORD_AUTH, ?P1, undefined, C2)
    ),

    {ok, C3} = bondy_auth:init(
        SessionId, RealmUri, ?U1, [], {192, 168, 1, 1}
    ),
    ?assertNot(
        lists:member(?PASSWORD_AUTH, bondy_auth:available_methods(C3))
    ).

%% =============================================================================
%% HELPERS
%% =============================================================================

%% The alarm is raised through an asynchronous `gen_event:notify/2`.
await_fence_alarm(Expect) ->
    await_fence_alarm(Expect, 50).

await_fence_alarm(Expect, Retries) ->
    Current = fence_alarm(),
    case settled(Expect, Current) orelse Retries =:= 0 of
        true ->
            Current;
        false ->
            timer:sleep(20),
            await_fence_alarm(Expect, Retries - 1)
    end.

settled(raised, Current) -> is_map(Current);
settled(cleared, Current) -> Current =:= none.

fence_alarm() ->
    case
        [
            A
         || #{id := bondy_auth_fence_closed} = A <- bondy_alarm_handler:list()
        ]
    of
        [Alarm] -> Alarm;
        [] -> none
    end.
