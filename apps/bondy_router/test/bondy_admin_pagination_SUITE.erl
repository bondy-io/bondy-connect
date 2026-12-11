%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_admin_pagination_SUITE).

-moduledoc """
The paginated `bondy.*` procedures and their Admin API routes.

The cases drive the procedures over WAMP sessions, over HTTP, and in-process
from the master realm. Most cases walk a collection to the end with `limit`
and `cursor`. Such a case sends back the `cursor` of each page as it received
it. It checks that the pages together hold the whole collection, with no value
repeated. The other cases check how a procedure refuses a cursor or an id.
Each case runs in its own realm. A collection scoped to that realm holds only
what the case created. A case that reads a collection across realms or nodes
compares the pages with a one-page read instead.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_security.hrl").

-compile([nowarn_export_all, export_all]).

-define(HOST, "127.0.0.1").
-define(PORT, 18082).

-define(MASTER, ~"com.leapsight.bondy").
-define(OPERATOR, ~"pagination-operator").

all() ->
    [
        registration_list_pages_over_every_serializer,
        user_list_pages_through_changes,
        group_list_sends_anonymous_once,
        source_list_pages,
        source_match_pages_each_source_once,
        grants_page,
        realm_list_pages,
        callees_of_a_registration_page,
        subscribers_of_a_subscription_page,
        a_page_of_a_missing_entry_is_no_such_entry,
        a_cursor_of_another_procedure_is_refused,
        a_forged_cursor_is_refused,
        registry_matches_page,
        bounded_sources_page,
        http_callees_route_pages_callees,
        http_pages_with_limit_and_cursor,
        http_refuses_a_junk_cursor
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    {ok, _} = application:ensure_all_started(bondy_connect_sdk),
    ok = add_operator(),
    Config.

end_per_suite(_) ->
    ok.

init_per_testcase(Case, Config) ->
    Realm = <<"com.example.pagination.", (atom_to_binary(Case))/binary>>,
    ok = add_anon_realm(Realm),
    Empty = <<Realm/binary, ".empty">>,
    _ = bondy_realm:create(#{uri => Empty}),
    [{realm, Realm}, {empty_realm, Empty} | Config].

end_per_testcase(_, _) ->
    ok.

%% =============================================================================
%% TESTS
%% =============================================================================

%% Seven registrations, paged three at a time, over each serializer. The case
%% sends back each cursor as the serializer delivered it. A cursor that a
%% serializer altered fails the walk with `invalid_argument`.
registration_list_pages_over_every_serializer(Config) ->
    Realm = ?config(realm, Config),
    Owner = connect(Realm, json),
    Ids = [
        begin
            Uri =
                <<"com.example.pagination.proc",
                    (integer_to_binary(N))/binary>>,
            {ok, Id} = bondy_connect_client:register(
                Owner, Uri, fun(_, _, _) -> {ok, #{}} end, #{}
            ),
            Id
        end
     || N <- lists:seq(1, 7)
    ],
    %% The realm can hold registrations that the case did not make. So the
    %% reference set is one page that is large enough for all of them.
    [All] = walk(Owner, ~"bondy.registration.list", [Realm], 1000),
    Expected = lists:sort([maps:get(~"id", V) || V <- All]),
    ?assertEqual([], Ids -- Expected),
    lists:foreach(
        fun(Serializer) ->
            Conn = connect(Realm, Serializer),
            Pages = walk(Conn, ~"bondy.registration.list", [Realm], 3),
            ok = bondy_connect_client:disconnect(Conn),
            ?assert(length(Pages) >= 3, Serializer),
            Got = [maps:get(~"id", V) || V <- lists:append(Pages)],
            ?assertEqual(length(Got), length(lists:usort(Got)), Serializer),
            ?assertEqual(Expected, lists:sort(Got), Serializer)
        end,
        [json, msgpack, cbor]
    ),
    ok = bondy_connect_client:disconnect(Owner).

%% Seven users, paged three at a time. After the first page, the case deletes
%% one user that the walk has not reached yet, and adds one user. Every user
%% present for the whole walk appears exactly once.
user_list_pages_through_changes(Config) ->
    Realm = ?config(realm, Config),
    Names = [add_user(Realm, N) || N <- lists:seq(1, 7)],
    [First | _] =
        Pages = admin_walk(
            ~"bondy.user.list",
            [Realm],
            3,
            fun
                (1, Seen) ->
                    Unseen = Names -- [field(username, U) || U <- Seen],
                    ok = bondy_rbac_user:remove(Realm, lists:last(Unseen)),
                    _ = add_user(Realm, 8),
                    ok;
                (_, _) ->
                    ok
            end
        ),
    ?assertEqual(3, length(First)),
    Got = [field(username, U) || U <- lists:append(Pages)],
    ?assertEqual(length(Got), length(lists:usort(Got))),
    Survivors =
        Names -- [lists:last(Names -- [field(username, U) || U <- First])],
    ?assertEqual([], Survivors -- Got).

%% The synthetic `anonymous` group is on the first page only. It counts
%% against `limit`, also when it fills the page alone.
group_list_sends_anonymous_once(Config) ->
    Realm = ?config(realm, Config),
    Groups = [add_group(Realm, N) || N <- lists:seq(1, 4)],
    lists:foreach(
        fun(Limit) ->
            [P1 | _] = Pages = admin_walk(~"bondy.group.list", [Realm], Limit),
            ?assertEqual(~"anonymous", bin(field(name, hd(P1))), Limit),
            ?assertEqual(Limit, length(P1)),
            Got = [bin(field(name, G)) || G <- lists:append(Pages)],
            ?assertEqual(length(Got), length(lists:usort(Got)), Limit),
            ?assertEqual(
                lists:sort([~"anonymous" | Groups]), lists:sort(Got), Limit
            )
        end,
        [1, 2, 5]
    ),
    %% A realm with no stored groups lists `anonymous` alone, with no cursor.
    [[Anonymous]] =
        admin_walk(~"bondy.group.list", [?config(empty_realm, Config)], 1),
    ?assertEqual(~"anonymous", bin(field(name, Anonymous))).

source_list_pages(Config) ->
    Realm = ?config(realm, Config),
    Names = [add_user(Realm, N) || N <- lists:seq(1, 4)],
    [add_source(Realm, Name, ~"10.0.0.0/8") || Name <- Names],
    [add_source(Realm, Name, ~"192.168.0.0/16") || Name <- Names],
    Pages = admin_walk(~"bondy.source.list", [Realm], 3),
    Got = [source_id(S) || S <- lists:append(Pages)],
    ?assertEqual(length(Got), length(lists:usort(Got))),
    Expected = [
        source_id(bondy_rbac_source:to_external(S))
     || S <- bondy_rbac_source:list(Realm)
    ],
    ?assertEqual(lists:sort(Expected), lists:sort(Got)),
    %% The realm's own anonymous source and the eight added here.
    ?assertEqual(9, length(Got)).

%% The sources of a user and the `all` sources of the realm, paged one at a
%% time, appear once each. With an address, the page follows `match/3`: the
%% sources of the user first, and within each group the narrowest CIDR first.
source_match_pages_each_source_once(Config) ->
    Realm = ?config(realm, Config),
    Name = add_user(Realm, 1),
    add_source(Realm, Name, ~"10.0.0.0/8"),
    add_source(Realm, Name, ~"10.1.0.0/16"),
    add_source(Realm, all, ~"10.1.2.0/24"),
    add_source(Realm, all, ~"0.0.0.0/0"),
    Pages = admin_walk(~"bondy.source.match", [Realm, Name], 1),
    Got = [source_id(S) || S <- lists:append(Pages)],
    ?assertEqual(length(Got), length(lists:usort(Got))),
    ?assertEqual(
        lists:usort([
            source_id(bondy_rbac_source:to_external(S))
         || S <- bondy_rbac_source:match(Realm, Name)
        ]),
        lists:sort(Got)
    ),
    ByIp = lists:append(
        admin_walk(~"bondy.source.match", [Realm, Name, {10, 1, 2, 3}], 2)
    ),
    ?assertEqual(
        [~"10.1.0.0/16", ~"10.0.0.0/8", ~"10.1.2.0/24", ~"0.0.0.0/0"],
        [field(cidr, S) || S <- ByIp]
    ).

%% Each grants procedure pages its whole list, one grant at a time.
grants_page(Config) ->
    Realm = ?config(realm, Config),
    Name = add_user(Realm, 1),
    Group = add_group(Realm, 1),
    Resources = [
        <<"com.example.grant.", (integer_to_binary(N))/binary>>
     || N <- lists:seq(1, 5)
    ],
    [
        ok = bondy_rbac:grant(Realm, #{
            ~"permissions" => [~"wamp.call"],
            ~"uri" => R,
            ~"match" => ~"exact",
            ~"roles" => [Name, Group]
        })
     || R <- Resources
    ],
    lists:foreach(
        fun({Proc, Args, Expected}) ->
            Pages = admin_walk(Proc, Args, 2),
            Got = lists:append(Pages),
            ?assertEqual(length(Expected), length(Got), Proc),
            ?assertEqual(lists:sort(Expected), lists:sort(Got), Proc)
        end,
        [
            {
                ~"bondy.user.grants",
                [Realm, Name],
                ext_grants(
                    bondy_rbac:user_grants(Realm, Name)
                )
            },
            {
                ~"bondy.group.grants",
                [Realm, Group],
                ext_grants(
                    bondy_rbac:group_grants(Realm, Group)
                )
            },
            {
                ~"bondy.realm.grants",
                [Realm],
                ext_grants(
                    bondy_realm:grants(Realm)
                )
            }
        ]
    ),
    %% A cursor minted for one user is stale for another.
    Other = add_user(Realm, 2),
    {reply, #result{args = [#{~"cursor" := Cursor}]}} = admin_call(
        ~"bondy.user.grants", [Realm, Name], #{~"limit" => 1}
    ),
    ?assertEqual(
        ~"wamp.error.invalid_argument",
        error_uri(
            admin_call(
                ~"bondy.user.grants", [Realm, Other], #{~"cursor" => Cursor}
            )
        )
    ).

realm_list_pages(Config) ->
    Realm = ?config(realm, Config),
    Expected = [bondy_realm:uri(R) || R <- bondy_realm:list()],
    ?assert(lists:member(Realm, Expected)),
    Pages = admin_walk(~"bondy.realm.list", [], 2),
    Got = [field(uri, R) || R <- lists:append(Pages)],
    ?assertEqual(length(Got), length(lists:usort(Got))),
    ?assertEqual(lists:sort(Expected), lists:sort(Got)).

%% Three callees of one shared registration, and two callees of a prefix
%% registration. The case pages each set one at a time, from each of its ids.
callees_of_a_registration_page(Config) ->
    Realm = ?config(realm, Config),
    lists:foreach(
        fun({Uri, Opts, N}) ->
            Conns = [connect(Realm, json) || _ <- lists:seq(1, N)],
            Ids = [
                begin
                    {ok, Id} = bondy_connect_client:register(
                        C, Uri, fun(_, _, _) -> {ok, #{}} end, Opts
                    ),
                    Id
                end
             || C <- Conns
            ],
            Sessions = lists:sort([session_id(C) || C <- Conns]),
            lists:foreach(
                fun(Id) ->
                    Pages = admin_walk(
                        ~"bondy.registration.list_callees", [Realm, Id], 1
                    ),
                    Got = [field(session_id, V) || V <- lists:append(Pages)],
                    ?assertEqual(Sessions, lists:sort(Got), Uri)
                end,
                lists:usort(Ids)
            ),
            [ok = bondy_connect_client:disconnect(C) || C <- Conns]
        end,
        [
            {~"com.example.pagination.shared", #{invoke => ~"roundrobin"}, 3},
            {
                ~"com.example.pagination.",
                #{
                    match => ~"prefix", invoke => ~"roundrobin"
                },
                2
            }
        ]
    ).

subscribers_of_a_subscription_page(Config) ->
    Realm = ?config(realm, Config),
    Conns = [connect(Realm, json) || _ <- lists:seq(1, 3)],
    Ids = [
        begin
            {ok, Id} = bondy_connect_client:subscribe(
                C,
                ~"com.example.pagination.topic.",
                fun(_, _, _) -> ok end,
                #{match => ~"prefix"}
            ),
            Id
        end
     || C <- Conns
    ],
    %% Each subscriber holds its own entry, with its own id, under one key. So
    %% the members of each entry are all three subscribers.
    Sessions = lists:sort([session_id(C) || C <- Conns]),
    lists:foreach(
        fun(Id) ->
            Pages = admin_walk(
                ~"bondy.subscription.list_subscribers", [Realm, Id], 2
            ),
            Got = [field(session_id, V) || V <- lists:append(Pages)],
            ?assertEqual(Sessions, lists:sort(Got))
        end,
        Ids
    ),
    [ok = bondy_connect_client:disconnect(C) || C <- Conns].

a_page_of_a_missing_entry_is_no_such_entry(Config) ->
    Realm = ?config(realm, Config),
    ?assertEqual(
        ~"wamp.error.no_such_registration",
        error_uri(
            admin_call(~"bondy.registration.list_callees", [Realm, 1], #{})
        )
    ),
    ?assertEqual(
        ~"wamp.error.no_such_subscription",
        error_uri(
            admin_call(~"bondy.subscription.list_subscribers", [Realm, 1], #{})
        )
    ).

%% A cursor is bound to the procedure and the arguments that minted it. Each
%% procedure refuses these cursors, and does not resume from them:
%% - a cursor from another procedure on the same realm;
%% - a cursor from the same procedure on another realm.
a_cursor_of_another_procedure_is_refused(Config) ->
    Realm = ?config(realm, Config),
    Other = ?config(empty_realm, Config),
    _ = [add_user(Realm, N) || N <- lists:seq(1, 3)],
    _ = [add_group(Realm, N) || N <- lists:seq(1, 3)],
    _ = [add_user(Other, N) || N <- lists:seq(1, 3)],
    _ = [add_group(Other, N) || N <- lists:seq(1, 3)],
    Names = [add_user(Realm, N) || N <- [4, 5]],
    _ = [add_user(Other, N) || N <- [4, 5]],
    [add_source(Realm, Name, ~"10.0.0.0/8") || Name <- Names],
    [add_source(Other, Name, ~"10.0.0.0/8") || Name <- Names],
    Cursor = fun(Proc, Args) ->
        {reply, #result{args = [#{~"cursor" := C}]}} =
            admin_call(Proc, Args, #{~"limit" => 1}),
        C
    end,
    UserCursor = Cursor(~"bondy.user.list", [Realm]),
    Refused =
        [
            {Proc, Args, UserCursor}
         || {Proc, Args} <- [
                {~"bondy.group.list", [Realm]},
                {~"bondy.source.list", [Realm]},
                {~"bondy.realm.list", []},
                {~"bondy.registration.list", [Realm]}
            ]
        ] ++
            [
                {Proc, [Other], Cursor(Proc, [Realm])}
             || Proc <- [
                    ~"bondy.user.list",
                    ~"bondy.group.list",
                    ~"bondy.source.list"
                ]
            ],
    [
        ?assertEqual(
            ~"wamp.error.invalid_argument",
            error_uri(admin_call(Proc, Args, #{~"cursor" => C})),
            {Proc, Args}
        )
     || {Proc, Args, C} <- Refused
    ].

%% A client can mint a cursor, because a fingerprint is a hash of public terms.
%% A cursor can carry the right fingerprint and a payload that the procedure
%% does not mint. The procedure answers `invalid_argument`, not an internal
%% error.
a_forged_cursor_is_refused(Config) ->
    Realm = ?config(realm, Config),
    _ = [add_user(Realm, N) || N <- lists:seq(1, 3)],
    _ = [add_group(Realm, N) || N <- lists:seq(1, 3)],
    Forged = fun(FP, Payload) ->
        bondy_pagination:encode_cursor(bondy_pagination:new_cursor(FP, Payload))
    end,
    Cases = [
        {
            ~"bondy.user.list",
            [Realm],
            Forged(bondy_rbac_user:page_fingerprint(Realm), #{key => 1})
        },
        {
            ~"bondy.group.list",
            [Realm],
            Forged(bondy_rbac_group:page_fingerprint(Realm), {relation, 1})
        },
        {
            ~"bondy.group.list",
            [Realm],
            Forged(bondy_rbac_group:page_fingerprint(Realm), {relation, ~"x"})
        },
        {
            ~"bondy.realm.list",
            [],
            Forged(bondy_realm:page_fingerprint(), #{
                key => ~"k", shard => 1 bsl 20
            })
        },
        {
            ~"bondy.registration.list",
            [Realm],
            Forged(
                bondy_registry_meta:fingerprint(registration, Realm, list),
                #{nodes => [~"not_an_atom"], after_id => 1}
            )
        },
        {
            ~"bondy.registration.list",
            [Realm],
            Forged(
                bondy_registry_meta:fingerprint(registration, Realm, list),
                [not_a_map]
            )
        },
        {
            ~"bondy.registration.list",
            [Realm],
            Forged(
                bondy_registry_meta:fingerprint(registration, Realm, list),
                #{nodes => []}
            )
        },
        {
            ~"bondy.registration.list",
            [Realm],
            Forged(
                bondy_registry_meta:fingerprint(registration, Realm, list),
                #{nodes => [node(), node()], after_id => undefined}
            )
        },
        {
            ~"bondy.alarm.history",
            [],
            Forged(~"bondy_alarm_history_v2", #{
                nodes => foo, after_seq => undefined, unreached => []
            })
        },
        {
            ~"bondy.alarm.history",
            [],
            Forged(~"bondy_alarm_history_v2", [not_a_map])
        },
        {
            ~"bondy.task.catalogue",
            [],
            Forged(
                bondy_pagination:source_fingerprint(~"bondy.task.catalogue"),
                {pos, 3}
            )
        }
    ],
    [
        ?assertEqual(
            ~"wamp.error.invalid_argument",
            error_uri(admin_call(Proc, Args, #{~"cursor" => C})),
            Proc
        )
     || {Proc, Args, C} <- Cases
    ],
    %% A node walk that names unknown nodes walks only the known ones. It
    %% drops the position that belonged to the unknown head node. With an
    %% `after_id` above every id, only a reset position lists the entry.
    Conn = connect(Realm, json),
    {ok, RegId} = bondy_connect_client:register(
        Conn,
        ~"com.example.pagination.forged",
        fun(_, _, _) -> {ok, #{}} end,
        #{}
    ),
    Known = bondy_pagination:encode_cursor(
        bondy_pagination:new_cursor(
            bondy_registry_meta:fingerprint(registration, Realm, list),
            #{nodes => [no_such_node, partisan:node()], after_id => 1 bsl 60}
        )
    ),
    {reply, #result{args = [#{~"values" := Values}]}} =
        admin_call(~"bondy.registration.list", [Realm], #{~"cursor" => Known}),
    ?assert(lists:member(RegId, [field(id, V) || V <- Values])),
    ok = bondy_connect_client:disconnect(Conn).

%% The case pages `bondy.registration.match`, `bondy.subscription.list` and
%% `bondy.subscription.match` to the end, and compares each with one page.
registry_matches_page(Config) ->
    Realm = ?config(realm, Config),
    Conn = connect(Realm, json),
    [
        begin
            Uri = <<"com.example.pagination.m", (integer_to_binary(N))/binary>>,
            {ok, _} = bondy_connect_client:register(
                Conn, Uri, fun(_, _, _) -> {ok, #{}} end, #{}
            ),
            {ok, _} = bondy_connect_client:subscribe(
                Conn, Uri, fun(_, _, _) -> ok end, #{}
            )
        end
     || N <- lists:seq(1, 4)
    ],
    {ok, _} = bondy_connect_client:subscribe(
        Conn, ~"com.example.pagination.", fun(_, _, _) -> ok end, #{
            match => ~"prefix"
        }
    ),
    %% With a prefix registration too, `bondy.registration.match` on one URI
    %% matches two entries and spans two pages.
    {ok, _} = bondy_connect_client:register(
        Conn, ~"com.example.pagination.", fun(_, _, _) -> {ok, #{}} end, #{
            match => ~"prefix"
        }
    ),
    lists:foreach(
        fun({Proc, Args}) ->
            {reply, #result{args = [#{~"values" := Whole}]}} =
                admin_call(Proc, Args, #{~"limit" => 1000}),
            Walked = lists:append(admin_walk(Proc, Args, 1)),
            ?assertEqual(
                lists:sort([field(id, V) || V <- Whole]),
                lists:sort([field(id, V) || V <- Walked]),
                Proc
            ),
            ?assert(length(admin_walk(Proc, Args, 1)) >= 2, Proc)
        end,
        [
            {~"bondy.registration.match", [Realm, ~"com.example.pagination.m1"]},
            {~"bondy.subscription.list", [Realm]},
            {~"bondy.subscription.match", [Realm, ~"com.example.pagination.m2"]}
        ]
    ),
    ok = bondy_connect_client:disconnect(Conn).

%% Each source that a procedure reads whole on every call, walked at a small
%% limit. The pages together are the one-page answer, with nothing repeated.
%% The entries that a procedure sends beside the page are on every page.
bounded_sources_page(_) ->
    Ids = [{pagination_probe, N} || N <- [<<"a">>, <<"b">>, <<"c">>]],
    _ = [alarm_handler:set_alarm({I, <<"probe">>}) || I <- Ids],
    try
        lists:foreach(
            fun({Proc, Limit, Extras}) ->
                {reply, #result{args = [Whole]}} =
                    admin_call(Proc, [], #{~"limit" => 1000}),
                ?assertEqual(false, maps:get(~"has_more", Whole), Proc),
                Pages = admin_pages(Proc, [], Limit),
                ?assertEqual(
                    maps:get(~"values", Whole),
                    lists:append([maps:get(~"values", P) || P <- Pages]),
                    Proc
                ),
                [
                    ?assertEqual(
                        [], Extras -- maps:keys(P), {Proc, missing_extras}
                    )
                 || P <- Pages
                ]
            end,
            [
                {~"bondy.task.catalogue", 3, [~"vocabularies", ~"out_of_scope"]},
                {~"bondy.alarm.catalogue", 7, []},
                {~"bondy.alarm.list", 1, [~"nodes"]},
                {~"bondy.cluster.members", 1, []},
                {~"bondy.cluster.connections", 1, [~"node"]},
                {~"bondy.http_gateway.api.list", 1, []},
                {~"bondy.interface.list", 1, []},
                {~"bondy.router.bridge.list", 1, []},
                {~"bondy.mcp.overlay.list", 1, []}
            ]
        ),
        %% The probe alarms make `bondy.alarm.list` longer than one page.
        ?assert(length(admin_pages(~"bondy.alarm.list", [], 1)) >= 3)
    after
        _ = [alarm_handler:clear_alarm(I) || I <- Ids]
    end.

%% `GET /realms/:realm_uri/callees` called a procedure that no module defines.
%% The route lists the callees of the realm, a page at a time.
http_callees_route_pages_callees(Config) ->
    Realm = ?config(realm, Config),
    Conn = connect(Realm, json),
    {ok, _} = bondy_connect_client:register(
        Conn,
        ~"com.example.pagination.callee",
        fun(_, _, _) -> {ok, #{}} end,
        #{}
    ),
    {200, Page} = http_get(["/realms/", Realm, "/callees"]),
    ?assertMatch(
        #{~"values" := [#{~"session_id" := _}], ~"has_more" := false}, Page
    ),
    ok = bondy_connect_client:disconnect(Conn).

%% Users, registrations and realms, paged over HTTP with `_limit` and
%% `_cursor`. The case puts each cursor in the query string as it received
%% it, with no escaping, because base64url needs none. A request without the
%% parameters gets the default page.
%%
%% The case does not try a cursor in the old standard alphabet. Cowboy's
%% `cow_qs:parse_qs/1` reads an unescaped `+` as a space, so such a cursor
%% arrived altered. `-` and `_` pass through unchanged.
http_pages_with_limit_and_cursor(Config) ->
    Realm = ?config(realm, Config),
    Names = [add_user(Realm, N) || N <- lists:seq(1, 5)],
    Pages = http_walk(["/realms/", Realm, "/users"], 2),
    ?assertEqual(3, length(Pages)),
    Got = [maps:get(~"username", U) || U <- lists:append(Pages)],
    ?assertEqual(lists:sort(Names), lists:sort(Got)),
    {200, #{~"values" := All, ~"has_more" := false}} =
        http_get(["/realms/", Realm, "/users"]),
    ?assertEqual(5, length(All)),

    Conn = connect(Realm, json),
    [
        {ok, _} = bondy_connect_client:register(
            Conn,
            <<"com.example.pagination.http", (integer_to_binary(N))/binary>>,
            fun(_, _, _) -> {ok, #{}} end,
            #{}
        )
     || N <- lists:seq(1, 5)
    ],
    {200, #{~"values" := Regs}} =
        http_get(["/realms/", Realm, "/registrations?_limit=1000"]),
    RegPages = http_walk(["/realms/", Realm, "/registrations"], 2),
    ?assertEqual(
        lists:sort([maps:get(~"id", R) || R <- Regs]),
        lists:sort([maps:get(~"id", R) || R <- lists:append(RegPages)])
    ),
    %% `/realms` and `/api_specs` forward `_limit` and `_cursor` too. A walk
    %% two at a time lists what one page lists. Only `/realms` is sure to span
    %% several pages here, because `/api_specs` can hold two specs or fewer.
    lists:foreach(
        fun({Path, Key}) ->
            {200, #{~"values" := Whole, ~"has_more" := false}} =
                http_get([Path, "?_limit=1000"]),
            Walked = lists:append(http_walk(Path, 2)),
            ?assertEqual(
                lists:sort([maps:get(Key, X) || X <- Whole]),
                lists:sort([maps:get(Key, X) || X <- Walked]),
                Path
            )
        end,
        [{"/realms", ~"uri"}, {"/api_specs", ~"id"}]
    ),
    ?assert(length(http_walk("/realms", 2)) > 1),
    ok = bondy_connect_client:disconnect(Conn).

http_refuses_a_junk_cursor(Config) ->
    Realm = ?config(realm, Config),
    ?assertMatch(
        {400, #{~"code" := ~"wamp.error.invalid_argument"}},
        http_get(["/realms/", Realm, "/users?_cursor=junk"])
    ).

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% The `values` of every page of an Admin API collection route at `_limit`.
%% Each request sends `_cursor` exactly as the last page returned it.
http_walk(Path, Limit) ->
    http_walk(Path, Limit, undefined, []).

%% @private
http_walk(Path, Limit, Cursor, Acc) ->
    Query =
        case Cursor of
            undefined ->
                ["?_limit=", integer_to_list(Limit)];
            C when is_binary(C) ->
                ["?_limit=", integer_to_list(Limit), "&_cursor=", C]
        end,
    {200, Page} = http_get([Path, Query]),
    #{~"values" := Values} = Page,
    ?assert(length(Values) =< Limit),
    case Page of
        #{~"cursor" := Next, ~"has_more" := true} ->
            http_walk(Path, Limit, Next, [Values | Acc]);
        #{~"has_more" := false} ->
            lists:reverse([Values | Acc])
    end.

%% @private
http_get(Path) ->
    {ok, #{bind := {port, Port}}} = bondy_listener_manager:listener(admin),
    Url = iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port), Path]),
    {ok, Status, _, Ref} = hackney:request(
        get,
        Url,
        [{~"authorization", <<"Bearer ", (token())/binary>>}],
        <<>>,
        []
    ),
    {ok, Body} = hackney:body(Ref),
    {Status, json:decode(Body)}.

%% @private
%% An administrator, configured as an operator would configure one. The
%% master realm gets `oauth2` among its methods, and the user gets a loopback
%% `oauth2` source.
add_operator() ->
    Methods = bondy_realm:authmethods(?MASTER),
    _ = bondy_realm:update(?MASTER, #{
        ~"authmethods" => lists:usort([?OAUTH2_AUTH | Methods])
    }),
    {ok, _} = bondy_rbac_user:add(
        ?MASTER,
        bondy_rbac_user:new(#{
            username => ?OPERATOR,
            password => ~"pagination-Passw0rd",
            groups => [~"bondy.administrators"]
        })
    ),
    {ok, _} = bondy_rbac_source:add(?MASTER, #{
        ~"usernames" => [?OPERATOR],
        ~"authmethod" => ?OAUTH2_AUTH,
        ~"cidr" => ~"127.0.0.0/8",
        ~"meta" => #{}
    }),
    ok.

%% @private
token() ->
    {ok, Ctxt} = bondy_auth:init(
        bondy_session_id:new(), ?MASTER, ?OPERATOR, all, {127, 0, 0, 1}
    ),
    {ok, Token} = bondy_oauth_token:issue(password, Ctxt, #{}),
    {ok, {JWT, _}} = bondy_oauth_token:to_access_token(Token),
    JWT.

%% @private
%% Every page map of a procedure, in the order that `admin_walk/3` walks.
admin_pages(Uri, Args, Limit) ->
    admin_pages(Uri, Args, Limit, #{}, []).

%% @private
admin_pages(Uri, Args, Limit, KWArgs, Acc) ->
    {reply, #result{args = [Page]}} = admin_call(
        Uri, Args, KWArgs#{~"limit" => Limit}
    ),
    case Page of
        #{~"cursor" := Cursor} ->
            admin_pages(Uri, Args, Limit, #{~"cursor" => Cursor}, [Page | Acc]);
        #{} ->
            lists:reverse([Page | Acc])
    end.

%% @private
%% Every page of a `bondy.*` procedure, called in-process from the master
%% realm. Each call sends the wire cursor of the last page. `Between(N, Seen)`
%% runs after page `N`.
admin_walk(Uri, Args, Limit) ->
    admin_walk(Uri, Args, Limit, fun(_, _) -> ok end).

%% @private
admin_walk(Uri, Args, Limit, Between) ->
    admin_walk(Uri, Args, Limit, Between, #{}, []).

%% @private
admin_walk(Uri, Args, Limit, Between, KWArgs, Acc) ->
    {reply, #result{args = [Page]}} = admin_call(
        Uri, Args, KWArgs#{~"limit" => Limit}
    ),
    #{~"values" := Values, ~"has_more" := HasMore} = Page,
    ?assert(length(Values) =< Limit),
    Acc1 = [Values | Acc],
    case Page of
        #{~"cursor" := Cursor} ->
            ?assertEqual(true, HasMore),
            ok = Between(length(Acc1), lists:append(lists:reverse(Acc1))),
            admin_walk(
                Uri, Args, Limit, Between, #{~"cursor" => Cursor}, Acc1
            );
        #{} ->
            ?assertEqual(false, HasMore),
            lists:reverse(Acc1)
    end.

%% @private
admin_call(Uri, Args, KWArgs) ->
    M = bondy_wamp_message:call(1, #{}, Uri, Args, KWArgs),
    bondy_wamp_api:handle_call(M, bondy_context:local_context(?MASTER)).

%% @private
error_uri({reply, #error{error_uri = Uri}}) ->
    Uri.

%% @private
add_user(Realm, N) ->
    Name = <<"user", (integer_to_binary(N))/binary>>,
    {ok, _} = bondy_rbac_user:add(
        Realm,
        bondy_rbac_user:new(#{username => Name, password => ~"Passw0rd!x"})
    ),
    Name.

%% @private
add_group(Realm, N) ->
    Name = <<"group", (integer_to_binary(N))/binary>>,
    {ok, _} = bondy_rbac_group:add(
        Realm, bondy_rbac_group:new(#{name => Name})
    ),
    Name.

%% @private
add_source(Realm, Username, CIDR) ->
    Usernames =
        case Username of
            all -> all;
            Name when is_binary(Name) -> [Name]
        end,
    {ok, _} = bondy_rbac_source:add(Realm, #{
        ~"usernames" => Usernames,
        ~"authmethod" => ?PASSWORD_AUTH,
        ~"cidr" => CIDR,
        ~"meta" => #{}
    }),
    ok.

%% @private
source_id(S) ->
    {field(username, S), field(cidr, S), field(authmethod, S)}.

%% @private
ext_grants(Grants) ->
    [bondy_rbac:externalize_grant(G) || G <- Grants].

%% @private
session_id(Conn) ->
    {ok, #{args := [#{~"session" := Id}]}} =
        bondy_connect_client:call(Conn, ~"bondy.session.self", []),
    Id.

%% @private
bin(A) when is_atom(A) -> atom_to_binary(A);
bin(B) when is_binary(B) -> B.

%% @private
%% A field of an external map read in-process. A source can key the field by
%% atom or by binary, and the wire makes both binaries.
field(Key, Map) when is_atom(Key) ->
    case Map of
        #{Key := V} -> V;
        #{} -> maps:get(atom_to_binary(Key), Map)
    end.

%% @private
%% The `values` of every page of `Uri` at `Limit`, in order. The walk asserts
%% that `has_more` is true exactly when a `cursor` is present. It also asserts
%% that no page is longer than `Limit`.
walk(Conn, Uri, Args, Limit) ->
    walk(Conn, Uri, Args, Limit, #{}, []).

%% @private
walk(Conn, Uri, Args, Limit, KWArgs, Acc) ->
    {ok, #{args := [Page]}} = bondy_connect_client:call(
        Conn, Uri, Args, KWArgs#{~"limit" => Limit}
    ),
    #{~"values" := Values, ~"has_more" := HasMore} = Page,
    ?assert(length(Values) =< Limit),
    case Page of
        #{~"cursor" := Cursor} ->
            ?assertEqual(true, HasMore),
            ?assert(is_binary(Cursor)),
            walk(Conn, Uri, Args, Limit, #{~"cursor" => Cursor}, [Values | Acc]);
        #{} ->
            ?assertEqual(false, HasMore),
            lists:reverse([Values | Acc])
    end.

%% @private
connect(Realm, Serializer) ->
    {ok, Conn} = bondy_connect_client:connect(#{
        transport => tcp,
        endpoint => {?HOST, ?PORT},
        realm => Realm,
        auth => #{method => ?WAMP_ANON_AUTH},
        serializers => [Serializer]
    }),
    Conn.

%% @private
add_anon_realm(Uri) ->
    _ = bondy_realm:create(#{
        uri => Uri,
        authmethods => [?WAMP_ANON_AUTH],
        security_enabled => true,
        grants => [
            #{
                permissions => [
                    ~"wamp.register",
                    ~"wamp.unregister",
                    ~"wamp.subscribe",
                    ~"wamp.unsubscribe",
                    ~"wamp.call",
                    ~"wamp.publish"
                ],
                uri => ~"",
                match => ~"prefix",
                roles => [~"anonymous"]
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
    ok.
