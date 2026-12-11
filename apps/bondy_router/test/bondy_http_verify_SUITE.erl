%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_http_verify_SUITE).
-moduledoc """
Integration tests for the credential verification endpoint.

Starts a full Bondy node, loads an API Gateway specification carrying an `oidc`
security scheme, and drives `<base_path>/oidc/verify` over real HTTP.

The routing group asserts on the parser output directly, since route mounting
is decided before any request is served.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-include("bondy_security.hrl").
-include_lib("oidcc/include/oidcc_token.hrl").

-compile([nowarn_export_all, export_all]).

-define(API_PORT, 18080).
-define(REALM, <<"com.example.verify">>).
-define(OTHER_REALM, <<"com.example.verify.other">>).
-define(BASE_PATH, <<"/vtest/v1.0">>).
-define(VERIFY_PATH, "/vtest/v1.0/oidc/verify").
-define(USER, <<"alice">>).
-define(DISABLED_USER, <<"bob">>).
-define(PROVIDER, <<"testidp">>).
-define(SOURCES_REALM, <<"com.example.verify.sources">>).
-define(SOURCES_VERIFY, "/vsrc/v1.0/oidc/verify").

%% SSO topology, mirroring bondy_trusted_issuer_SUITE:
%%   SSO      — an SSO realm
%%   M1, M2   — member realms (sso_realm_uri = SSO)
%%   M3       — a member realm the user is NOT a member of
%%   X        — ?OTHER_REALM, unrelated (no sso_realm_uri)
-define(SSO, <<"com.example.verify.sso">>).
-define(M1, <<"com.example.verify.m1">>).
-define(M2, <<"com.example.verify.m2">>).
-define(M3, <<"com.example.verify.m3">>).
-define(M1_VERIFY, "/vm1/v1.0/oidc/verify").
-define(M2_VERIFY, "/vm2/v1.0/oidc/verify").
-define(M3_VERIFY, "/vm3/v1.0/oidc/verify").
-define(X_VERIFY, "/vx/v1.0/oidc/verify").

all() ->
    [
        {group, routing},
        {group, http},
        {group, sso}
    ].

groups() ->
    [
        {routing, [], [
            mounts_verify_route,
            mounts_verify_route_with_zero_paths,
            does_not_duplicate_verify_route,
            verify_path_override,
            oauth2_scheme_mounts_verify_route
        ]},
        {http, [], [
            cookie_credential_is_accepted,
            bearer_credential_is_accepted,
            ticket_header_credential_is_accepted,
            identity_headers_match_body,
            no_cors_headers,
            does_not_leak_oidc_tokens,
            sets_no_store_cache_headers,
            no_credential_is_rejected,
            expired_ticket_is_rejected,
            tampered_ticket_is_rejected,
            revoked_ticket_is_rejected,
            cross_realm_ticket_is_rejected,
            disabled_user_is_rejected,
            oidc_ticket_accepted_when_user_is_externally_managed,
            deleted_user_still_verifies_for_oidc_ticket,
            deleted_user_is_rejected_for_locally_issued_ticket,
            credential_is_subject_to_the_realms_sources,
            oidcrp_admits_the_oidc_credential_and_cookie_carries_it,
            cookie_admits_an_oidc_credential_with_a_deprecation_warning,
            oidc_login_requires_the_realm_to_admit_oidcrp,
            malformed_credentials_never_500,
            deleted_realm_never_500,
            oidc_paths_answer_a_missing_provider_or_realm,
            post_is_not_allowed,
            oidc_preflight_is_answered_without_a_crash,
            preflight_draws_from_the_http_class,
            verify_routes_draw_from_the_http_class,
            oidc_routes_draw_from_the_auth_class
        ]},
        {sso, [], [
            sso_ticket_is_sso_shaped,
            sso_ticket_accepted_by_issuing_member,
            sso_ticket_accepted_by_sibling_member,
            sso_ticket_rejected_by_unrelated_realm,
            sso_ticket_rejected_when_not_a_member_of_target_realm,
            sso_ticket_rejected_when_user_disabled_in_target_realm,
            prototype_realm_inherits_sso_trust
        ]}
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    ok = ensure_realm(?REALM),
    ok = ensure_realm(?OTHER_REALM),
    ok = ensure_user(?REALM, ?USER),
    ok = ensure_user(?REALM, ?DISABLED_USER),
    ok = ensure_user(?OTHER_REALM, ?USER),
    ok = load_spec(),
    Config.

end_per_suite(Config) ->
    try
        bondy_http_gateway:delete(<<"com.example.verify.api">>)
    catch
        _:_ -> ok
    end,
    {save_config, Config}.

init_per_group(sso, Config) ->
    ok = add_sso_realm(?SSO),
    ok = add_member_realm(?M1, ?SSO, [?USER]),
    ok = add_member_realm(?M2, ?SSO, [?USER]),
    %% M3 shares the SSO realm but the user is not one of its members.
    ok = add_member_realm(?M3, ?SSO, []),
    ok = load_spec(<<"com.example.verify.m1">>, ?M1, <<"/vm1/v1.0">>),
    ok = load_spec(<<"com.example.verify.m2">>, ?M2, <<"/vm2/v1.0">>),
    ok = load_spec(<<"com.example.verify.m3">>, ?M3, <<"/vm3/v1.0">>),
    ok = load_spec(<<"com.example.verify.x">>, ?OTHER_REALM, <<"/vx/v1.0">>),
    ok = await_route(?M1_VERIFY, 50),
    ok = await_route(?M2_VERIFY, 50),
    ok = await_route(?M3_VERIFY, 50),
    ok = await_route(?X_VERIFY, 50),
    Config;
init_per_group(_, Config) ->
    Config.

end_per_group(sso, Config) ->
    _ = [
        try
            bondy_http_gateway:delete(Id)
        catch
            _:_ -> ok
        end
     || Id <- [
            <<"com.example.verify.m1">>,
            <<"com.example.verify.m2">>,
            <<"com.example.verify.m3">>,
            <<"com.example.verify.x">>
        ]
    ],
    Config;
end_per_group(_, Config) ->
    Config.

%% =============================================================================
%% ROUTING
%% =============================================================================

mounts_verify_route(_) ->
    Rules = scheme_rules(spec(#{})),
    ?assert(
        lists:member(<<?BASE_PATH/binary, "/oidc/verify">>, paths(Rules)),
        "the oidc security scheme must mount the verify endpoint"
    ).

mounts_verify_route_with_zero_paths(_) ->
    %% An API that exists only to expose the security scheme endpoints declares
    %% no paths of its own. This is the shape of examples/config/oidc_api_spec.
    Rules = scheme_rules(spec(#{}, #{})),
    Paths = paths(Rules),
    ?assert(
        lists:member(<<?BASE_PATH/binary, "/oidc/verify">>, Paths),
        "verify must mount even when the version declares no paths"
    ),
    ?assert(
        lists:member(<<?BASE_PATH/binary, "/oidc/login">>, Paths),
        "the other security scheme routes must mount too"
    ).

does_not_duplicate_verify_route(_) ->
    %% security_scheme_rules/5 is evaluated once per version AND once per path,
    %% so a three-path spec emits the tuple four times. Identical rules collapse
    %% in build_dispatch_table/3 because a leap_relation is a set.
    Spec = spec(#{}, #{
        <<"/a">> => path_spec(),
        <<"/b">> => path_spec(),
        <<"/c">> => path_spec()
    }),
    Verify = <<?BASE_PATH/binary, "/oidc/verify">>,
    Table = bondy_http_gateway_api_spec_parser:dispatch_table(
        [bondy_http_gateway_api_spec_parser:parse(Spec)], []
    ),
    ?assertEqual(1, count_path(Verify, Table)).

verify_path_override(_) ->
    Rules = scheme_rules(spec(#{<<"verify_path">> => <<"/oidc/check">>})),
    Paths = paths(Rules),
    ?assert(lists:member(<<?BASE_PATH/binary, "/oidc/check">>, Paths)),
    ?assertNot(lists:member(<<?BASE_PATH/binary, "/oidc/verify">>, Paths)).

oauth2_scheme_mounts_verify_route(_) ->
    Sec = #{
        <<"type">> => <<"oauth2">>,
        <<"flow">> => <<"resource_owner_password_credentials">>,
        <<"schemes">> => [<<"http">>]
    },
    Rules = scheme_rules(spec_with_security(Sec, #{})),
    ?assert(
        lists:member(<<?BASE_PATH/binary, "/oauth/verify">>, paths(Rules))
    ).

%% =============================================================================
%% HTTP
%% =============================================================================

cookie_credential_is_accepted(_) ->
    {ok, JWT, _} = issue_ticket(?REALM, ?USER),
    {Status, _, Body} = get_verify(cookie_header(?REALM, JWT)),
    ?assertEqual(200, Status),
    ?assertMatch(#{~"active" := true, ~"authid" := ?USER}, decode(Body)).

bearer_credential_is_accepted(_) ->
    {ok, JWT, _} = issue_ticket(?REALM, ?USER),
    {Status, _, Body} = get_verify([
        {<<"authorization">>, <<"Bearer ", JWT/binary>>}
    ]),
    ?assertEqual(200, Status),
    ?assertMatch(#{~"authid" := ?USER}, decode(Body)).

ticket_header_credential_is_accepted(_) ->
    {ok, JWT, _} = issue_ticket(?REALM, ?USER),
    {Status, _, Body} = get_verify([{<<"x-bondy-ticket">>, JWT}]),
    ?assertEqual(200, Status),
    ?assertMatch(#{~"authid" := ?USER}, decode(Body)).

identity_headers_match_body(_) ->
    {ok, JWT, _} = issue_ticket(?REALM, ?USER),
    {200, Headers, Body} = get_verify(cookie_header(?REALM, JWT)),
    Decoded = decode(Body),
    ?assertEqual(?USER, header(<<"x-bondy-authid">>, Headers)),
    ?assertEqual(?REALM, header(<<"x-bondy-authrealm">>, Headers)),
    ?assertEqual(?REALM, header(<<"x-bondy-realm">>, Headers)),
    ?assertEqual(
        maps:get(~"authid", Decoded), header(<<"x-bondy-authid">>, Headers)
    ),
    ?assertEqual(
        integer_to_binary(maps:get(~"expires_at", Decoded)),
        header(<<"x-bondy-expires-at">>, Headers)
    ).

no_cors_headers(_) ->
    {ok, JWT, _} = issue_ticket(?REALM, ?USER),
    Headers0 = [{<<"origin">>, <<"https://evil.example">>}],
    {200, Headers, _} = get_verify(Headers0 ++ cookie_header(?REALM, JWT)),
    %% Without an Allow-Origin header a browser will not let a foreign origin
    %% read the identity, even though it can cause the cookie to be sent.
    ?assertEqual(
        undefined, header(<<"access-control-allow-origin">>, Headers)
    ),
    ?assertEqual(
        undefined, header(<<"access-control-allow-credentials">>, Headers)
    ).

does_not_leak_oidc_tokens(_) ->
    IdToken = <<"id-token-must-not-be-echoed">>,
    RefreshToken = <<"refresh-token-must-not-be-echoed">>,
    {ok, JWT, _} = bondy_oidc_ticket:issue(
        ?REALM,
        ?USER,
        ?PROVIDER,
        #{id_token => IdToken, refresh_token => RefreshToken},
        #{authroles => [], expiry_time_secs => 3600}
    ),
    {200, _, Body} = get_verify(cookie_header(?REALM, JWT)),
    ?assertEqual(nomatch, binary:match(Body, IdToken)),
    ?assertEqual(nomatch, binary:match(Body, RefreshToken)).

sets_no_store_cache_headers(_) ->
    {ok, JWT, _} = issue_ticket(?REALM, ?USER),
    {200, Headers, _} = get_verify(cookie_header(?REALM, JWT)),
    CacheControl = header(<<"cache-control">>, Headers),
    ?assertNotEqual(nomatch, binary:match(CacheControl, <<"no-store">>)),
    ?assertNotEqual(undefined, header(<<"vary">>, Headers)).

%% RFC 6750 §3.1: a request with no credential gets a challenge with no error.
no_credential_is_rejected(_) ->
    {Status, Headers, Body} = get_verify([]),
    ?assertEqual(401, Status),
    ?assertMatch(#{~"active" := false}, decode(Body)),
    ?assertEqual(
        <<"Bearer realm=\"", ?REALM/binary, "\"">>,
        header(<<"www-authenticate">>, Headers)
    ).

expired_ticket_is_rejected(_) ->
    %% The verifier allows a 120s leeway, so the ticket must be older than that.
    {ok, JWT, _} = issue_ticket(?REALM, ?USER, -300),
    {Status, _, Body} = get_verify(cookie_header(?REALM, JWT)),
    ?assertEqual(401, Status),
    ?assertEqual(
        ~"bondy.error.token_expired", maps:get(~"uri", decode(Body))
    ).

tampered_ticket_is_rejected(_) ->
    {ok, JWT, _} = issue_ticket(?REALM, ?USER),
    Tampered = tamper(JWT),
    {Status, Headers, Body} = get_verify(cookie_header(?REALM, Tampered)),
    ?assertEqual(401, Status),
    ?assertEqual(
        ~"bondy.error.token_invalid", maps:get(~"uri", decode(Body))
    ),
    ?assertEqual(
        <<"Bearer realm=\"", ?REALM/binary, "\", error=\"invalid_token\"">>,
        header(<<"www-authenticate">>, Headers)
    ).

revoked_ticket_is_rejected(_) ->
    %% `allow_not_found` lets a node trust the signature of a ticket it has not
    %% received yet. A revoked ticket is not that case: its cell holds a
    %% marker, so it is refused under both settings.
    Key = [security, ticket, allow_not_found],
    Original = bondy_config:get(Key),

    {ok, JWT, Claims} = issue_ticket(?REALM, ?USER),
    {200, _, _} = get_verify(cookie_header(?REALM, JWT)),
    ok = bondy_ticket:revoke(Claims),

    try
        ok = bondy_config:set(Key, true),
        ?assertMatch({401, _, _}, get_verify(cookie_header(?REALM, JWT))),
        ok = bondy_config:set(Key, false),
        ?assertMatch({401, _, _}, get_verify(cookie_header(?REALM, JWT)))
    after
        bondy_config:set(Key, Original)
    end.

cross_realm_ticket_is_rejected(_) ->
    {ok, JWT, _} = issue_ticket(?OTHER_REALM, ?USER),
    {Status, _, _} = get_verify(cookie_header(?OTHER_REALM, JWT)),
    ?assertEqual(401, Status).

disabled_user_is_rejected(_) ->
    %% Also pins the boundary of the `oidcrp` carve-out below: this ticket is
    %% an OIDC one, so ordering the principal check the other way round —
    %% tolerating a missing record before asking whether the record found is
    %% enabled — would let a disabled user back in.
    {ok, JWT, _} = issue_ticket(?REALM, ?DISABLED_USER),
    {200, _, _} = get_verify(cookie_header(?REALM, JWT)),
    %% Signature and expiry are untouched by this; only the user changed.
    ok = bondy_rbac_user:disable(?REALM, ?DISABLED_USER),
    try
        {Status, _, _} = get_verify(cookie_header(?REALM, JWT)),
        ?assertEqual(401, Status)
    after
        try
            bondy_rbac_user:enable(?REALM, ?DISABLED_USER)
        catch
            _:_ -> ok
        end
    end.

%% The endpoint applies the realm's sources as a session opened with the same
%% credential does. The method is the one a session authenticates the
%% credential with, whatever carries it: `cookie` for a ticket the OIDC flow
%% issued, also when sent in `X-Bondy-Ticket`; `ticket` for a ticket a WAMP
%% session issued; `oauth2` for an access token. Each source admits its own
%% method's credentials only. The WAMP ticket goes to a second user: issuing it
%% to the first would replace the OIDC ticket's stored claims.
credential_is_subject_to_the_realms_sources(_) ->
    Realm = ?SOURCES_REALM,
    OidcUser = ~"carol",
    User = ~"erin",
    _ =
        case bondy_realm:exists(Realm) of
            true ->
                ok;
            false ->
                bondy_realm:create(#{
                    uri => Realm,
                    authmethods => [
                        ?WAMP_COOKIE_AUTH, ?WAMP_TICKET_AUTH, ?OAUTH2_AUTH
                    ],
                    security_enabled => true,
                    grants => [
                        #{
                            permissions => [~"bondy.issue"],
                            uri => ~"",
                            match => ~"prefix",
                            roles => ~"all"
                        }
                    ]
                })
        end,
    _ = bondy_rbac_user:add(
        Realm,
        bondy_rbac_user:new(#{username => User, password => ~"erin-Passw0rd"})
    ),
    ok = load_spec(<<"com.example.verify.sources">>, Realm, <<"/vsrc/v1.0">>),
    ok = await_route(?SOURCES_VERIFY, 50),
    {ok, OidcTicket, _} = issue_ticket(Realm, OidcUser),
    {WampTicket, _} = issue_wamp_ticket(Realm, User),
    {ok, Ctxt} = bondy_auth:init(
        bondy_session_id:new(), Realm, User, all, {127, 0, 0, 1}
    ),
    {ok, Token} = bondy_oauth_token:issue(password, Ctxt, #{}),
    {ok, {AccessToken, _}} = bondy_oauth_token:to_access_token(Token),
    Requests = [
        cookie_header(Realm, OidcTicket),
        [{~"x-bondy-ticket", OidcTicket}],
        [{~"x-bondy-ticket", WampTicket}],
        [{~"authorization", <<"Bearer ", AccessToken/binary>>}]
    ],
    Statuses = fun() ->
        [element(1, get_verify(?SOURCES_VERIFY, H)) || H <- Requests]
    end,
    Cidr = ~"127.0.0.1/32",
    AddSource = fun(Method) ->
        {ok, _} = bondy_rbac_source:add(Realm, #{
            ~"usernames" => ~"all",
            ~"authmethod" => Method,
            ~"cidr" => Cidr,
            ~"meta" => #{}
        })
    end,
    try
        ?assertEqual([401, 401, 401, 401], Statuses()),
        AddSource(?WAMP_COOKIE_AUTH),
        ?assertEqual([200, 200, 401, 401], Statuses()),
        AddSource(?WAMP_TICKET_AUTH),
        ?assertEqual([200, 200, 200, 401], Statuses()),
        AddSource(?OAUTH2_AUTH),
        ?assertEqual([200, 200, 200, 200], Statuses())
    after
        ok = bondy_rbac_source:remove(Realm, all, Cidr)
    end.

%% `oidcrp` admits a ticket from the OIDC login flow and `ticket` any other
%% ticket, whatever carries them; a ticket in the cookie also needs `cookie`.
%% `oidcrp` is admitted, so no deprecation warning is logged.
oidcrp_admits_the_oidc_credential_and_cookie_carries_it(_) ->
    Realm = ~"com.example.verify.oidcrp",
    Path = "/voidcrp/v1.0/oidc/verify",
    ok = carrier_realm(
        Realm,
        [?OIDCRP_AUTH, ?WAMP_COOKIE_AUTH, ?WAMP_TICKET_AUTH],
        <<"/voidcrp/v1.0">>
    ),
    ok = await_route(Path, 50),
    {ok, _} = bondy_rbac_user:add(
        Realm,
        bondy_rbac_user:new(#{username => ~"olga", password => ~"olga-Passw0rd"})
    ),
    {ok, OidcTicket, _} = issue_ticket(Realm, ~"oscar"),
    {WampTicket, _} = issue_wamp_ticket(Realm, ~"olga"),
    Requests = [
        cookie_header(Realm, OidcTicket),
        [{~"x-bondy-ticket", OidcTicket}],
        cookie_header(Realm, WampTicket),
        [{~"x-bondy-ticket", WampTicket}]
    ],
    Statuses = fun() ->
        [element(1, get_verify(Path, H)) || H <- Requests]
    end,
    Steps = [
        {?OIDCRP_AUTH, [401, 200, 401, 401]},
        {?WAMP_TICKET_AUTH, [401, 200, 401, 200]},
        {?WAMP_COOKIE_AUTH, [200, 200, 200, 200]}
    ],
    {Results, Warnings} = legacy_cookie_warnings(Realm, fun() ->
        Before = Statuses(),
        [Before | [add_loopback_source(Realm, M, Statuses) || {M, _} <- Steps]]
    end),
    ?assertEqual(
        {[[401, 401, 401, 401] | [Expected || {_, Expected} <- Steps]], 0},
        {Results, Warnings}
    ).

%% A realm that admits `cookie` but not `oidcrp` still admits an OIDC ticket,
%% and Bondy logs one deprecation warning for the realm however many requests
%% use it.
cookie_admits_an_oidc_credential_with_a_deprecation_warning(_) ->
    Realm = ~"com.example.verify.legacy_cookie",
    Path = "/vlegacy/v1.0/oidc/verify",
    ok = carrier_realm(
        Realm, [?OIDCRP_AUTH, ?WAMP_COOKIE_AUTH], <<"/vlegacy/v1.0">>
    ),
    ok = await_route(Path, 50),
    {ok, OidcTicket, _} = issue_ticket(Realm, ~"lena"),
    Statuses = fun() ->
        [
            element(1, get_verify(Path, H))
         || H <- [
                cookie_header(Realm, OidcTicket),
                [{~"x-bondy-ticket", OidcTicket}],
                cookie_header(Realm, OidcTicket)
            ]
        ]
    end,
    ?assertEqual(
        {[200, 200, 200], 1},
        legacy_cookie_warnings(Realm, fun() ->
            add_loopback_source(Realm, ?WAMP_COOKIE_AUTH, Statuses)
        end)
    ).

%% The OIDC login issues the ticket cookie only when the realm admits `oidcrp`
%% for the user from the caller's address, and creates no user before then.
%% The provider is mocked: the code exchange returns an ID token naming the
%% user, and userinfo fails, so the ID token's claims are used.
oidc_login_requires_the_realm_to_admit_oidcrp(_) ->
    Realm = ~"com.example.verify.login",
    User = ~"lucia",
    _ = bondy_realm:create(#{
        uri => Realm,
        authmethods => [?OIDCRP_AUTH, ?WAMP_COOKIE_AUTH],
        security_enabled => true,
        info => #{
            ~"oidc_providers" => #{
                ?PROVIDER => #{
                    ~"issuer" => ~"http://127.0.0.1:1",
                    ~"client_id" => ~"client",
                    ~"client_secret" => ~"secret",
                    ~"redirect_uri" => ~"http://127.0.0.1:18080/cb",
                    ~"auto_provision" => true
                }
            }
        }
    }),
    ok = load_spec(<<Realm/binary, ".api">>, Realm, <<"/vlogin/v1.0">>),
    ok = await_route("/vlogin/v1.0/oidc/verify", 50),
    Callback = fun() ->
        StateToken = bondy_router_utils:uuid(),
        ok = bondy_oidc_state:new(
            StateToken,
            ~"nonce",
            ~"verifier",
            ?PROVIDER,
            Realm,
            ~"http://127.0.0.1/app",
            ~"web",
            ~"device"
        ),
        {ok, Status, _, Ref} = hackney:request(
            get,
            api_url(
                "/vlogin/v1.0/oidc/" ++ binary_to_list(?PROVIDER) ++
                    "/callback?code=c&state=" ++ binary_to_list(StateToken)
            ),
            [],
            <<>>,
            []
        ),
        {ok, _} = hackney:body(Ref),
        Status
    end,
    Mocked = [oidcc_token, oidcc_userinfo, bondy_oidc_provider],
    ok = meck:new(Mocked, [passthrough, no_link]),
    try
        ok = meck:expect(oidcc_token, retrieve, fun(_, _, _) ->
            {ok, #oidcc_token{
                id = #oidcc_token_id{
                    token = ~"id-token",
                    claims = #{~"sub" => User, ~"preferred_username" => User}
                },
                access = none,
                refresh = none,
                scope = []
            }}
        end),
        ok = meck:expect(oidcc_userinfo, retrieve, fun(_, _, _) ->
            {error, mocked}
        end),
        ok = meck:expect(bondy_oidc_provider, get_client_context, fun(_, _) ->
            {ok, client_context}
        end),
        ok = meck:expect(bondy_oidc_provider, get_refresh_jwks_fun, fun(_, _) ->
            {error, mocked}
        end),
        Refused = Callback(),
        Provisioned = bondy_rbac_user:lookup(Realm, User),
        {Admitted, Warnings} = legacy_cookie_warnings(Realm, fun() ->
            add_loopback_source(Realm, ?OIDCRP_AUTH, Callback)
        end),
        ?assertEqual(
            {403, {error, not_found}, 302, 0},
            {Refused, Provisioned, Admitted, Warnings}
        ),
        ?assertMatch({ok, _}, bondy_rbac_user:lookup(Realm, User))
    after
        ok = meck:unload(Mocked)
    end.

oidc_ticket_accepted_when_user_is_externally_managed(_) ->
    %% The provider is configured without `auto_provision`, so the subject the
    %% IdP authenticated has no local record and never will. The cookie opens a
    %% WAMP session (`bondy_auth:init_from_claims/8` tolerates the missing
    %% user), so it must verify here too.
    Username = <<"dave">>,
    ?assertEqual({error, not_found}, bondy_rbac_user:lookup(?REALM, Username)),

    {ok, JWT, _} = bondy_oidc_ticket:issue(
        ?REALM,
        Username,
        ?PROVIDER,
        #{},
        #{authroles => [<<"viewer">>], expiry_time_secs => 3600}
    ),
    {Status, _, Body} = get_verify(cookie_header(?REALM, JWT)),
    ?assertEqual(200, Status),
    %% With no record to read them from, the identity is wholly the claims'.
    ?assertMatch(
        #{
            ~"active" := true,
            ~"authid" := Username,
            ~"authmethod" := ~"oidcrp",
            ~"authroles" := [~"viewer"]
        },
        decode(Body)
    ).

deleted_user_still_verifies_for_oidc_ticket(_) ->
    %% The cost of the carve-out, asserted so it cannot change silently:
    %% removing the local record of an externally managed subject does not
    %% revoke their ticket. Locking them out means the IdP, or revoking the
    %% ticket with `security.ticket.allow_not_found = off`.
    Username = <<"carol">>,
    ok = ensure_user(?REALM, Username),
    {ok, JWT, _} = issue_ticket(?REALM, Username),
    {200, _, _} = get_verify(cookie_header(?REALM, JWT)),

    ok = bondy_rbac_user:remove(?REALM, Username),
    ?assertMatch({200, _, _}, get_verify(cookie_header(?REALM, JWT))).

deleted_user_is_rejected_for_locally_issued_ticket(_) ->
    %% And the other half: the carve-out is scoped to `oidcrp`. A ticket from
    %% `bondy.ticket.issue` names a locally managed user, so the record check
    %% remains a real revocation control — as it does for WAMP `ticket` auth,
    %% which resolves the user through `bondy_auth:init_from_user/8`.
    %% The password is what a WAMP ticket's holder authenticated with to obtain
    %% it, and the `ticket` method requires one.
    Username = <<"erin">>,
    {ok, _} = bondy_rbac_user:add(
        ?REALM,
        bondy_rbac_user:new(#{
            username => Username, password => ~"erin-Passw0rd"
        })
    ),
    {JWT, Claims} = issue_wamp_ticket(?REALM, Username),
    ?assertNotEqual(~"oidcrp", maps:get(authmethod, Claims)),
    {200, _, _} = get_verify(cookie_header(?REALM, JWT)),

    ok = bondy_rbac_user:remove(?REALM, Username),
    {Status, _, Body} = get_verify(cookie_header(?REALM, JWT)),
    ?assertEqual(401, Status),
    ?assertEqual(
        ~"bondy.error.invalid_credentials", maps:get(~"uri", decode(Body))
    ).

malformed_credentials_never_500(_) ->
    %% cow_http_hd:parse_authorization/1 and cow_cookie:parse_cookie/1 raise on
    %% each of these, which would otherwise surface as a 500 plus a crash report
    %% for any unauthenticated caller.
    Cases = [
        [{<<"authorization">>, <<"garbage">>}],
        [{<<"authorization">>, <<"Bearer">>}],
        [{<<"authorization">>, <<"Bearer ">>}],
        [{<<"authorization">>, <<"Basic zzz">>}],
        [{<<"authorization">>, <<"Bearer a.b.c">>}],
        [{<<"authorization">>, <<"Bearer eyJhbGciOiJub25lIn0.W10.">>}],
        [{<<"cookie">>, <<"=x">>}],
        [{<<"x-bondy-ticket">>, <<"not-a-jwt">>}],
        cookie_header(?REALM, <<"not-a-jwt">>)
    ],
    lists:foreach(
        fun(Headers) ->
            {Status, _, _} = get_verify(Headers),
            ?assertEqual(401, Status, {unexpected_status, Headers})
        end,
        Cases
    ).

%% A route outlives its realm until the dispatch table is rebuilt, so a request
%% can reach the verify route of a realm that was deleted. Every credential is
%% refused with 401, never a 5xx, which a proxy cannot act on.
deleted_realm_never_500(_) ->
    Realm = ~"com.example.verify.transient",
    Path = "/vtransient/v1.0/oidc/verify",
    ok = carrier_realm(
        Realm,
        [?OIDCRP_AUTH, ?WAMP_COOKIE_AUTH, ?OAUTH2_AUTH],
        <<"/vtransient/v1.0">>
    ),
    ok = await_route(Path, 50),
    {ok, _} = bondy_rbac_user:add(
        Realm,
        bondy_rbac_user:new(#{username => ~"tess", password => ~"tess-Passw0rd"})
    ),
    {ok, OidcTicket, _} = issue_ticket(Realm, ~"tom"),
    {ok, Ctxt} = bondy_auth:init(
        bondy_session_id:new(), Realm, ~"tess", all, {127, 0, 0, 1}
    ),
    {ok, Token} = bondy_oauth_token:issue(password, Ctxt, #{}),
    {ok, {AccessToken, _}} = bondy_oauth_token:to_access_token(Token),
    ok = bondy_realm:delete(Realm, #{force => true}),
    Statuses = [
        element(1, get_verify(Path, H))
     || H <- [
            cookie_header(Realm, OidcTicket),
            [{~"x-bondy-ticket", OidcTicket}],
            [{~"authorization", <<"Bearer ", AccessToken/binary>>}]
        ]
    ],
    ?assertEqual([401, 401, 401], Statuses).

oidc_paths_answer_a_missing_provider_or_realm(_) ->
    Realm = ~"com.example.verify.gone",
    Base = "/vgone/v1.0",
    ok = carrier_realm(Realm, [?OIDCRP_AUTH], list_to_binary(Base)),
    ok = await_route(Base ++ "/oidc/verify", 50),
    StateToken = bondy_router_utils:uuid(),
    ok = bondy_oidc_state:new(
        StateToken,
        ~"nonce",
        ~"verifier",
        ?PROVIDER,
        Realm,
        ~"http://127.0.0.1/app",
        ~"web",
        ~"device"
    ),
    Get = fun(P) ->
        {ok, Status, _, Ref} = hackney:request(get, api_url(P), [], <<>>, []),
        {ok, Body} = hackney:body(Ref),
        {Status, Body}
    end,
    NoProvider = Get(Base ++ "/oidc/login"),
    {ok, OidcTicket, _} = issue_ticket(Realm, ~"tom"),
    {ok, LogoutStatus, _, LogoutRef} = hackney:request(
        get,
        api_url(Base ++ "/oidc/logout"),
        cookie_header(Realm, OidcTicket),
        <<>>,
        []
    ),
    {ok, _} = hackney:body(LogoutRef),
    ?assertEqual(302, LogoutStatus),
    ok = bondy_realm:delete(Realm, #{force => true}),
    Paths = [
        Base ++ "/oidc/login",
        Base ++ "/oidc/" ++ binary_to_list(?PROVIDER) ++
            "/callback?code=c&state=" ++ binary_to_list(StateToken)
    ],
    Replies = [NoProvider | [Get(P) || P <- Paths]],
    ?assertEqual([404, 404, 404], [S || {S, _} <- Replies], Replies),
    ?assertEqual(
        [
            {~"unknown_provider", ~"bondy.error.unknown_provider"},
            {~"no_such_realm", ~"wamp.error.no_such_realm"},
            {~"no_such_realm", ~"wamp.error.no_such_realm"}
        ],
        [
            {E, U}
         || {_, B} <- Replies,
            #{~"error" := E, ~"uri" := U} <- [json:decode(B)]
        ]
    ).

post_is_not_allowed(_) ->
    {ok, Status, _, _} = hackney:request(
        post, api_url(?VERIFY_PATH), [], <<>>, []
    ),
    ?assertEqual(405, Status).

%% A CORS preflight to each OIDC route answers `200` and the handler logs no
%% error after replying.
oidc_preflight_is_answered_without_a_crash(_) ->
    Base = binary_to_list(?BASE_PATH),
    Paths = [
        Base ++ "/oidc/login",
        Base ++ "/oidc/" ++ binary_to_list(?PROVIDER) ++ "/callback",
        Base ++ "/oidc/logout"
    ],
    {Statuses, Errors} = errors_mentioning(bondy_oidc_handler, fun() ->
        [preflight(P) || P <- Paths]
    end),
    ?assertEqual({[200, 200, 200], []}, {Statuses, Errors}).

%% A CORS preflight authenticates nothing, so on an `auth` route it draws from
%% the `http` class: only `http` trips 429 for it.
preflight_draws_from_the_http_class(_) ->
    Path = binary_to_list(?BASE_PATH) ++ "/oidc/logout",
    Observed = [
        {Class, lists:member(429, burst(Class, fun() -> preflight(Path) end))}
     || Class <- [auth, http]
    ],
    ?assertEqual([{auth, false}, {http, true}], Observed).

%% Both verify routes draw from the `http` class and not from `auth`: with
%% `http` tightened a burst trips 429, with `auth` tightened it never does.
%% Statuses before the 429 are not asserted; requests carry no credential.
verify_routes_draw_from_the_http_class(_) ->
    Base = "/voauth/v1.0",
    Id = <<"com.example.verify.oauth2">>,
    Sec = #{
        <<"type">> => <<"oauth2">>,
        <<"flow">> => <<"resource_owner_password_credentials">>
    },
    ok = bondy_http_gateway:load(
        spec(Id, ?REALM, list_to_binary(Base), Sec, #{})
    ),
    _ = bondy_http_gateway:rebuild_dispatch_tables(),
    Observed =
        try
            ok = await_route(Base ++ "/oauth/verify", 50),
            [
                {Path, Class, lists:member(429, burst(Class, Path))}
             || Path <- [?VERIFY_PATH, Base ++ "/oauth/verify"],
                Class <- [http, auth]
            ]
        after
            ok = bondy_http_gateway:delete(Id)
        end,
    ?assertEqual(
        [
            {?VERIFY_PATH, http, true},
            {?VERIFY_PATH, auth, false},
            {Base ++ "/oauth/verify", http, true},
            {Base ++ "/oauth/verify", auth, false}
        ],
        Observed
    ).

%% The OIDC login, callback and logout routes draw from the `auth` class and
%% not from `http`. The callback names no state, so no provider is contacted.
oidc_routes_draw_from_the_auth_class(_) ->
    Base = binary_to_list(?BASE_PATH),
    Paths = [
        Base ++ "/oidc/login",
        Base ++ "/oidc/" ++ binary_to_list(?PROVIDER) ++ "/callback",
        Base ++ "/oidc/logout"
    ],
    Observed = [
        {Path, Class, lists:member(429, burst(Class, Path))}
     || Path <- Paths, Class <- [auth, http]
    ],
    ?assertEqual(
        [{P, C, C =:= auth} || P <- Paths, C <- [auth, http]],
        Observed
    ).

%% =============================================================================
%% SSO AND REALM INHERITANCE
%% =============================================================================

sso_ticket_is_sso_shaped(_) ->
    %% Guards every other case in this group: if the ticket stopped being
    %% SSO-scoped they would silently degrade into same-realm tests and the
    %% trust boundary below would no longer be exercised at all.
    {_, Claims} = issue_sso_ticket(),
    ?assertMatch(#{scope := #{realm := all}}, Claims),
    ?assertEqual(?SSO, maps:get(authrealm, Claims)).

sso_ticket_accepted_by_issuing_member(_) ->
    {JWT, _} = issue_sso_ticket(),
    {Status, _, Body} = get_verify(?M1_VERIFY, cookie_header(?SSO, JWT)),
    ?assertEqual(200, Status),
    ?assertMatch(#{~"authid" := ?USER, ~"authrealm" := ?SSO}, decode(Body)).

sso_ticket_accepted_by_sibling_member(_) ->
    %% The `is_trusted_issuer/2` SSO branch: M2 never issued this ticket, but
    %% it shares M1's SSO realm, so the issuer is trusted.
    {JWT, _} = issue_sso_ticket(),
    {Status, _, Body} = get_verify(?M2_VERIFY, cookie_header(?SSO, JWT)),
    ?assertEqual(200, Status),
    ?assertMatch(#{~"realm" := ?M2, ~"authrealm" := ?SSO}, decode(Body)).

sso_ticket_rejected_by_unrelated_realm(_) ->
    %% The security crux. `matches_realm/2` returns true for ANY realm when the
    %% scope is SSO-wide, so the scope check alone would let this through.
    %% `is_trusted_issuer/2` is what actually pins it: X has no SSO realm.
    {JWT, Claims} = issue_sso_ticket(),
    ?assert(
        bondy_auth_scope:matches_realm(maps:get(scope, Claims), ?OTHER_REALM)
    ),
    ?assertNot(bondy_realm:is_trusted_issuer(?OTHER_REALM, ?SSO)),

    {Status, _, Body} = get_verify(?X_VERIFY, cookie_header(?SSO, JWT)),
    ?assertEqual(401, Status),
    ?assertEqual(
        ~"bondy.error.token_invalid", maps:get(~"uri", decode(Body))
    ).

sso_ticket_rejected_when_not_a_member_of_target_realm(_) ->
    %% M3 trusts the issuer and the scope is realm-wide, so both realm checks
    %% pass — only the principal check stands between the caller and a 200.
    %% An SSO realm can name a user; it cannot make them a member of M3.
    {JWT, _} = issue_sso_ticket(),
    ?assert(bondy_realm:is_trusted_issuer(?M3, ?SSO)),
    ?assertEqual({error, not_found}, bondy_rbac_user:lookup(?M3, ?USER)),

    {Status, _, _} = get_verify(?M3_VERIFY, cookie_header(?SSO, JWT)),
    ?assertEqual(401, Status).

sso_ticket_rejected_when_user_disabled_in_target_realm(_) ->
    %% Disabled in M2 only: M1 must keep working, so this proves the check is
    %% made against the realm being accessed, not the issuing one. The ticket
    %% is issued after the disable, which revokes every ticket the user held
    %% (`bondy_ticket:revoke_all/2`).
    ok = bondy_rbac_user:disable(?M2, ?USER),
    {JWT, _} = issue_sso_ticket(),
    try
        ?assertMatch(
            {401, _, _}, get_verify(?M2_VERIFY, cookie_header(?SSO, JWT))
        ),
        ?assertMatch(
            {200, _, _}, get_verify(?M1_VERIFY, cookie_header(?SSO, JWT))
        )
    after
        try
            bondy_rbac_user:enable(?M2, ?USER)
        catch
            _:_ -> ok
        end
    end.

prototype_realm_inherits_sso_trust(_) ->
    %% `bondy_realm:sso_realm_uri/1` walks the prototype chain, so a realm that
    %% declares no SSO realm of its own still trusts its prototype's.
    Proto = <<"com.example.verify.proto">>,
    Child = <<"com.example.verify.child">>,
    ok = add_prototype_realm(Proto, ?SSO),
    ok = add_prototype_child_realm(Child, Proto, [?USER]),

    ?assertEqual(?SSO, bondy_realm:sso_realm_uri(Child)),
    ?assert(bondy_realm:is_trusted_issuer(Child, ?SSO)),

    ok = load_spec(<<"com.example.verify.child">>, Child, <<"/vchild/v1.0">>),
    Path = "/vchild/v1.0/oidc/verify",
    ok = await_route(Path, 50),

    try
        {JWT, _} = issue_sso_ticket(),
        {Status, _, Body} = get_verify(Path, cookie_header(?SSO, JWT)),
        ?assertEqual(200, Status),
        ?assertMatch(#{~"realm" := Child}, decode(Body))
    after
        try
            bondy_http_gateway:delete(<<"com.example.verify.child">>)
        catch
            _:_ -> ok
        end
    end.

%% =============================================================================
%% HELPERS
%% =============================================================================

%% An IPv4 literal, so the caller's address is the one the realms' loopback
%% sources name: `localhost` can resolve to `::1`.
api_url(Path) ->
    iolist_to_binary([
        "http://127.0.0.1:", integer_to_list(?API_PORT), Path
    ]).

get_verify(Headers) ->
    get_verify(?VERIFY_PATH, Headers).

get_verify(Path, Headers) ->
    {ok, Status, RespHeaders, Ref} = hackney:request(
        get, api_url(Path), Headers, <<>>, []
    ),
    Body =
        case hackney:body(Ref) of
            {ok, B} -> B;
            {error, _} -> <<>>
        end,
    {Status, RespHeaders, Body}.

%% The status of a CORS preflight for a `POST` to `Path`.
preflight(Path) ->
    {ok, Status, _, Ref} = hackney:request(
        options,
        api_url(Path),
        [
            {~"origin", ~"http://127.0.0.1"},
            {~"access-control-request-method", ~"POST"}
        ],
        <<>>,
        []
    ),
    _ = hackney:body(Ref),
    Status.

%% Six GETs of `Path` with the node scope on and `Class` at rate 1 and
%% capacity 2, from fresh buckets. The node switch enables every class, so
%% the other classes run at their defaults, which six requests cannot
%% exhaust.
burst(Class, Path) when is_list(Path) ->
    burst(Class, fun() -> element(1, get_verify(Path, [])) end);
burst(Class, Request) when is_function(Request, 0) ->
    ok = lists:foreach(
        fun(C) ->
            ok = bondy_rate_limiter:forget(
                {bondy_rate_limit, C, {127, 0, 0, 1}}
            )
        end,
        [http, auth]
    ),
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true,
        Class => #{rate => 1, capacity => 2}
    }),
    try
        [Request() || _ <- lists:seq(1, 6)]
    after
        ok = bondy_config:set([security, rate_limit], undefined)
    end.

cookie_header(RealmUri, JWT) ->
    Name = bondy_http_utils:ticket_cookie_name(RealmUri),
    [{<<"cookie">>, <<Name/binary, "=", JWT/binary>>}].

header(Name, Headers) ->
    case lists:keyfind(Name, 1, Headers) of
        {_, Value} -> Value;
        false -> undefined
    end.

decode(<<>>) ->
    #{};
decode(Body) ->
    json:decode(Body).

%% Flips a byte of the signature so the JWT stays well-formed but fails
%% verification.
tamper(JWT) ->
    [H, P, S] = binary:split(JWT, <<".">>, [global]),
    <<First:8, Rest/binary>> = S,
    Flipped =
        case First of
            $A -> $B;
            _ -> $A
        end,
    <<H/binary, ".", P/binary, ".", Flipped, Rest/binary>>.

issue_ticket(RealmUri, Authid) ->
    issue_ticket(RealmUri, Authid, 3600).

issue_ticket(RealmUri, Authid, ExpirySecs) ->
    bondy_oidc_ticket:issue(
        RealmUri,
        Authid,
        ?PROVIDER,
        #{},
        #{authroles => [], expiry_time_secs => ExpirySecs}
    ).

%% A ticket that did NOT come from the OIDC flow: `bondy_ticket:issue/2` stamps
%% the session's authmethod into the claims, so this is the counterpart to
%% `issue_ticket/2` for asserting that the `oidcrp` carve-out is scoped.
issue_wamp_ticket(RealmUri, Authid) ->
    Session = bondy_session:new(RealmUri, #{
        peer => {{127, 0, 0, 1}, 0},
        authrealm => RealmUri,
        authid => Authid,
        authmethod => ?WAMP_CRA_AUTH,
        security_enabled => true,
        authroles => [],
        roles => #{caller => #{}}
    }),
    ets:insert(
        bondy_session:table(bondy_session:external_id(Session)), Session
    ),
    {ok, Ticket, Claims} = bondy_ticket:issue(Session, #{}),
    {Ticket, Claims}.

%% A realm with `Methods`, no sources, the grant `issue_wamp_ticket/2` needs,
%% and a verify route under `BasePath`.
carrier_realm(Realm, Methods, BasePath) ->
    _ = bondy_realm:create(#{
        uri => Realm,
        authmethods => Methods,
        security_enabled => true,
        grants => [
            #{
                permissions => [~"bondy.issue"],
                uri => ~"",
                match => ~"prefix",
                roles => ~"all"
            }
        ]
    }),
    load_spec(<<Realm/binary, ".api">>, Realm, BasePath).

%% Adds a source allowing `Method` to every user from 127.0.0.1, then returns
%% `Statuses()`.
add_loopback_source(Realm, Method, Statuses) ->
    {ok, _} = bondy_rbac_source:add(Realm, #{
        ~"usernames" => ~"all",
        ~"authmethod" => Method,
        ~"cidr" => ~"127.0.0.1/32",
        ~"meta" => #{}
    }),
    Statuses().

%% Runs `Fun` and returns its result with the number of deprecation warnings
%% logged for `Realm` while it ran.
legacy_cookie_warnings(Realm, Fun) ->
    Id = verify_suite_legacy_cookie,
    ok = logger:add_handler(Id, ?MODULE, #{
        level => warning, config => #{pid => self(), realm => Realm}
    }),
    try
        Result = Fun(),
        {Result, count_warnings(0)}
    after
        ok = logger:remove_handler(Id)
    end.

%% Runs `Fun` and returns its result with the error events logged while it ran
%% that mention `Module`, each formatted on one line.
errors_mentioning(Module, Fun) ->
    Id = verify_suite_errors,
    ok = logger:add_handler(Id, ?MODULE, #{
        level => error, config => #{pid => self(), errors => true}
    }),
    try
        Result = Fun(),
        {Result, collect_errors(atom_to_binary(Module), [])}
    after
        ok = logger:remove_handler(Id)
    end.

collect_errors(Needle, Acc) ->
    receive
        {logged_error, Text} ->
            case binary:match(Text, Needle) of
                nomatch -> collect_errors(Needle, Acc);
                _ -> collect_errors(Needle, [Text | Acc])
            end
    after 500 ->
        lists:reverse(Acc)
    end.

count_warnings(N) ->
    receive
        legacy_cookie_warning -> count_warnings(N + 1)
    after 200 ->
        N
    end.

log(Event, #{config := #{pid := Pid, errors := true}}) ->
    Text = logger_formatter:format(Event, #{single_line => true}),
    Pid ! {logged_error, unicode:characters_to_binary(Text)},
    ok;
log(
    #{msg := {report, #{realm_uri := Realm, description := Description}}},
    #{config := #{pid := Pid, realm := Realm}}
) ->
    case string:find(Description, "through the 'cookie' method") of
        nomatch -> ok;
        _ -> Pid ! legacy_cookie_warning
    end;
log(#{}, #{config := #{pid := _}}) ->
    ok.

ensure_realm(RealmUri) ->
    Config = #{
        uri => RealmUri,
        description => <<"Verify endpoint test realm">>,
        authmethods => [?WAMP_COOKIE_AUTH, <<"ticket">>, <<"anonymous">>],
        security_enabled => true,
        sources => loopback_sources(),
        %% `bondy_ticket:do_issue/2` authorizes the caller, so without this
        %% `issue_wamp_ticket/2` cannot mint the non-OIDC ticket it needs. The
        %% endpoint itself performs no authorization, so this is invisible to
        %% every other case. Mirrors `add_member_realm/3`.
        grants => [
            #{
                permissions => [<<"bondy.issue">>],
                uri => <<"">>,
                match => <<"prefix">>,
                roles => <<"all">>
            }
        ]
    },
    _ =
        case bondy_realm:exists(RealmUri) of
            true -> bondy_realm:fetch(RealmUri);
            false -> bondy_realm:create(Config)
        end,
    ok.

%% The endpoint applies the realm's methods and sources, so a realm it verifies
%% against allows the two methods its credentials map to from loopback.
loopback_sources() ->
    [
        #{
            usernames => <<"all">>,
            authmethod => Method,
            cidr => <<"127.0.0.0/8">>
        }
     || Method <- [?WAMP_COOKIE_AUTH, ?WAMP_TICKET_AUTH]
    ].

ensure_user(RealmUri, Username) ->
    case bondy_rbac_user:lookup(RealmUri, Username) of
        {ok, _} ->
            ok;
        {error, not_found} ->
            User = bondy_rbac_user:new(#{
                username => Username,
                groups => [],
                meta => #{}
            }),
            {ok, _} = bondy_rbac_user:add(RealmUri, User),
            ok
    end.

load_spec() ->
    ok = bondy_http_gateway:load(spec(#{}, #{})),
    _ = bondy_http_gateway:rebuild_dispatch_tables(),
    ok = await_route(?VERIFY_PATH, 50).

load_spec(Id, RealmUri, BasePath) ->
    Sec = #{
        <<"type">> => <<"oidc">>,
        <<"provider">> => ?PROVIDER
    },
    ok = bondy_http_gateway:load(spec(Id, RealmUri, BasePath, Sec, #{})),
    _ = bondy_http_gateway:rebuild_dispatch_tables(),
    ok.

%% Polls the endpoint itself rather than inspecting the dispatch table: rebuilds
%% are debounced, and `bondy_http_gateway:dispatch_table/1` hands back a
%% `{persistent_term, Key}` indirection rather than the routes. An unmounted
%% path answers 404; a mounted one answers 401 for a request with no credential.
await_route(_, 0) ->
    error(verify_route_not_mounted);
await_route(Path, N) ->
    case get_verify(Path, []) of
        {404, _, _} ->
            timer:sleep(100),
            await_route(Path, N - 1);
        _ ->
            ok
    end.

%% Mints a genuinely SSO-scoped ticket: `alice` is SSO-managed in M1, so
%% `bondy_ticket:issue/2` with `allow_sso` yields `scope.realm = all` and
%% `authrealm = SSO`.
issue_sso_ticket() ->
    Session = bondy_session:new(?M1, #{
        peer => {{127, 0, 0, 1}, 0},
        authrealm => ?SSO,
        authid => ?USER,
        authmethod => ?WAMP_CRA_AUTH,
        security_enabled => true,
        authroles => [],
        roles => #{caller => #{}}
    }),
    ets:insert(
        bondy_session:table(bondy_session:external_id(Session)), Session
    ),
    {ok, Ticket, Claims} = bondy_ticket:issue(Session, #{allow_sso => true}),
    {Ticket, Claims}.

add_sso_realm(Uri) ->
    _ = bondy_realm:create(#{
        uri => Uri,
        description => <<"Verify endpoint SSO realm">>,
        authmethods => [?WAMP_CRA_AUTH, ?WAMP_CRYPTOSIGN_AUTH],
        security_enabled => true,
        is_sso_realm => true,
        allow_connections => false
    }),
    ok.

add_member_realm(Uri, SSOUri, Usernames) ->
    _ = bondy_realm:create(#{
        uri => Uri,
        description => <<"Verify endpoint member realm">>,
        authmethods => [
            ?WAMP_COOKIE_AUTH, ?WAMP_TICKET_AUTH, ?WAMP_CRA_AUTH, ?PASSWORD_AUTH
        ],
        security_enabled => true,
        sso_realm_uri => SSOUri,
        grants => [
            #{
                permissions => [<<"bondy.issue">>],
                uri => <<"">>,
                match => <<"prefix">>,
                roles => <<"all">>
            }
        ],
        users => [
            #{
                username => U,
                password => <<"aWe11KeptSecret">>,
                groups => [],
                sso_realm_uri => SSOUri
            }
         || U <- Usernames
        ],
        sources => [
            #{
                usernames => <<"all">>,
                authmethod => ?WAMP_CRA_AUTH,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => <<"all">>,
                authmethod => ?WAMP_TICKET_AUTH,
                cidr => <<"0.0.0.0/0">>
            },
            #{
                usernames => <<"all">>,
                authmethod => ?WAMP_COOKIE_AUTH,
                cidr => <<"0.0.0.0/0">>
            }
        ]
    }),
    ok.

add_prototype_realm(Uri, SSOUri) ->
    _ = bondy_realm:create(#{
        uri => Uri,
        description => <<"Verify endpoint prototype realm">>,
        is_prototype => true,
        security_enabled => true,
        sso_realm_uri => SSOUri,
        authmethods => [?WAMP_COOKIE_AUTH, ?WAMP_TICKET_AUTH],
        sources => loopback_sources(),
        %% Required, and not merely tidy: `bondy_realm:allow_connections/1`
        %% falls back to `not is_prototype` when the value is unset, and a child
        %% realm inherits that computed `false`. Leaving it out here would close
        %% the child realm to every caller and make this test fail for a reason
        %% having nothing to do with SSO trust.
        allow_connections => true
    }),
    ok.

add_prototype_child_realm(Uri, ProtoUri, Usernames) ->
    _ = bondy_realm:create(#{
        uri => Uri,
        description => <<"Verify endpoint prototype child realm">>,
        prototype_uri => ProtoUri,
        security_enabled => true,
        users => [
            #{
                username => U,
                password => <<"aWe11KeptSecret">>,
                groups => []
            }
         || U <- Usernames
        ]
    }),
    ok.

%% The parser emits [{Scheme, [{Host, [{Path, Mod, State}]}]}].
count_path(Path, Table) ->
    length([
        P
     || {_Scheme, Hosts} <- Table,
        {_Host, Paths} <- Hosts,
        {P, _, _} <- Paths,
        P == Path
    ]).

scheme_rules(Spec) ->
    bondy_http_gateway_api_spec_parser:dispatch_table(
        [bondy_http_gateway_api_spec_parser:parse(Spec)], []
    ).

paths(Table) ->
    lists:usort([
        P
     || {_Scheme, Hosts} <- Table,
        {_Host, Paths} <- Hosts,
        {P, _, _} <- Paths
    ]).

path_spec() ->
    #{
        <<"is_collection">> => false,
        <<"get">> => #{
            <<"action">> => #{<<"type">> => <<"static">>},
            <<"response">> => #{
                <<"on_result">> => #{<<"body">> => <<>>},
                <<"on_error">> => #{<<"body">> => <<>>}
            }
        }
    }.

spec(SecurityExtra) ->
    spec(SecurityExtra, #{<<"/things">> => path_spec()}).

spec(SecurityExtra, Paths) ->
    Sec = maps:merge(
        #{
            <<"type">> => <<"oidc">>,
            <<"provider">> => ?PROVIDER
        },
        SecurityExtra
    ),
    spec_with_security(Sec, Paths).

spec_with_security(Sec, Paths) ->
    spec(<<"com.example.verify.api">>, ?REALM, ?BASE_PATH, Sec, Paths).

spec(Id, RealmUri, BasePath, Sec, Paths) ->
    #{
        <<"id">> => Id,
        <<"name">> => Id,
        <<"host">> => <<"_">>,
        <<"realm_uri">> => RealmUri,
        <<"variables">> => #{
            <<"schemes">> => [<<"http">>],
            <<"security">> => Sec
        },
        <<"defaults">> => #{
            <<"timeout">> => 15000,
            <<"security">> => <<"{{variables.security}}">>,
            <<"schemes">> => <<"{{variables.schemes}}">>
        },
        <<"versions">> => #{
            <<"1.0.0">> => #{
                <<"base_path">> => BasePath,
                <<"paths">> => Paths
            }
        }
    }.
