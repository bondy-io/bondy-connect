%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_export_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("kernel/include/file.hrl").
-include("bondy_db_tables.hrl").
-include("bondy_uris.hrl").
-include("bondy.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-compile([nowarn_export_all, export_all]).

-define(REALM, <<"com.example.export_test">>).

-define(TOKEN_REALM, <<"com.example.export_token">>).
-define(TOKEN_USER, <<"tokuser">>).

all() ->
    [
        export_import_roundtrip,
        membership_export_roundtrip,
        legacy_user_membership_roundtrip,
        legacy_user_alias_roundtrip,
        legacy_poison_record_is_skipped,
        legacy_token_refresh_roundtrip,
        empty_file_is_refused_as_empty,
        truncated_last_record_imports_the_rest,
        crashed_import_is_reported,
        dry_run_reports_without_writing,
        unimportable_entries_are_counted_as_skipped,
        status_reads_another_file_during_an_import,
        importing_a_file_again_writes_the_same_records,
        export_to_legacy_roundtrip,
        export_to_legacy_mapping,
        export_to_legacy_exit_status,
        a_path_that_is_not_text_is_refused,
        a_missing_file_status_is_not_found,
        a_file_that_is_not_an_export_has_status_invalid_format,
        topics_carry_the_path_as_a_string
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    %% A real realm so per-realm table enumeration includes it. Durable main
    %% DB ⇒ may survive a prior run.
    _ =
        case bondy_realm:exists(?REALM) of
            true -> ok;
            false -> bondy_realm:create(?REALM)
        end,
    Config.

end_per_suite(Config) ->
    {save_config, Config}.

%% Round-trips a per-realm entry (security_users under the test realm's URI
%% band) and a global-band entry (bondy_bridge_relay under the <<>> band)
%% through export -> delete -> import, exercising both enumeration paths and
%% the new bondy_db export file format.
export_import_roundtrip(Config) ->
    Priv = ?config(priv_dir, Config),
    UsersTab = bondy_namespace_catalog:table(security_users),
    BridgeTab = bondy_namespace_catalog:table(bondy_bridge_relay),
    ?assertNotEqual(undefined, UsersTab),
    ?assertNotEqual(undefined, BridgeTab),

    UKey = <<"alice">>,
    UVal = #{username => UKey, marker => <<"export_test">>},
    BKey = <<"export_test_bridge">>,
    BVal = #{name => BKey, marker => <<"export_test">>},

    ok = bondy_db:apply(UsersTab, ?REALM, UKey, {set, UVal}),
    ok = bondy_db:apply(BridgeTab, <<>>, BKey, {set, BVal}),
    ?assertMatch({ok, {UVal, _}}, bondy_db:read(UsersTab, ?REALM, UKey)),
    ?assertMatch({ok, {BVal, _}}, bondy_db:read(BridgeTab, <<>>, BKey)),

    {ok, #{filename := File}} = bondy_export:export(#{path => Priv}),
    ok = wait_idle(100),

    {ok, Head} = bondy_export:status(#{filename => File}),
    ?assertMatch(
        #{format := bondy_db_export, vsn := <<"2.0.0">>, status := ok},
        Head
    ),

    ok = bondy_db:apply(UsersTab, ?REALM, UKey, clear),
    ok = bondy_db:apply(BridgeTab, <<>>, BKey, clear),
    ?assertEqual({error, not_found}, bondy_db:read(UsersTab, ?REALM, UKey)),
    ?assertEqual({error, not_found}, bondy_db:read(BridgeTab, <<>>, BKey)),

    {ok, _} = bondy_export:import(#{filename => File}),
    ok = wait_idle(100),

    ?assertMatch({ok, {UVal, _}}, bondy_db:read(UsersTab, ?REALM, UKey)),
    ?assertMatch({ok, {BVal, _}}, bondy_db:read(BridgeTab, <<>>, BKey)),
    ok.

membership_export_roundtrip(Config) ->
    Priv = ?config(priv_dir, Config),
    Realm = <<"com.example.export_membership">>,
    _ =
        case bondy_realm:exists(Realm) of
            true -> ok;
            false -> bondy_realm:create(Realm)
        end,
    G = <<"exp_group">>,
    U = <<"exp_user">>,
    _ =
        case bondy_rbac_group:lookup(Realm, G) of
            {error, not_found} ->
                {ok, _} = bondy_rbac_group:add(
                    Realm, bondy_rbac_group:new(#{name => G})
                );
            _ ->
                ok
        end,
    _ =
        case bondy_rbac_user:lookup(Realm, U) of
            {error, not_found} ->
                {ok, _} = bondy_rbac_user:add(
                    Realm,
                    bondy_rbac_user:new(#{username => U, groups => [G]})
                );
            _ ->
                ok
        end,

    ?assertEqual(
        [G],
        bondy_rbac_user:groups(bondy_rbac_user:fetch(Realm, U))
    ),

    {ok, #{filename := File}} = bondy_export:export(#{path => Priv}),
    ok = wait_idle(100),

    ok = bondy_rbac_user:remove_group(Realm, U, G),
    ?assertEqual(
        [], bondy_rbac_user:groups(bondy_rbac_user:fetch(Realm, U))
    ),

    {ok, _} = bondy_export:import(#{filename => File}),
    ok = wait_idle(100),

    ?assertEqual(
        [G],
        bondy_rbac_user:groups(bondy_rbac_user:fetch(Realm, U))
    ),
    ok.

legacy_user_membership_roundtrip(Config) ->
    %% A plum_db-era backup carries a user's groups INLINE on the user record —
    %% the membership relation did not exist yet. Importing one must land those
    %% groups in the relation, which is the only place authorization reads them.
    Priv = ?config(priv_dir, Config),
    Realm = <<"com.example.export_legacy_membership">>,
    _ =
        case bondy_realm:exists(Realm) of
            true -> ok;
            false -> bondy_realm:create(Realm)
        end,
    G = <<"legacy_group">>,
    U = <<"legacy_user">>,
    _ =
        case bondy_rbac_group:lookup(Realm, G) of
            {error, not_found} ->
                {ok, _} = bondy_rbac_group:add(
                    Realm, bondy_rbac_group:new(#{name => G})
                );
            _ ->
                ok
        end,

    File = filename:join(Priv, "legacy_membership.log"),
    _ = file:delete(File),
    LegacyUser = [
        {<<"groups">>, [G]},
        {<<"meta">>, #{}},
        {<<"password">>, [{auth_name, pbkdf2}]}
    ],
    Term =
        {
            {{security_users, Realm}, U},
            {object, {[{{1, node1}, 1, [{LegacyUser, {1700, 0, 0}}]}], []}}
        },
    {ok, Log} = disk_log:open([
        {name, legacy_membership_log},
        {file, File},
        {type, halt},
        {size, infinity},
        {head, #{format => dvvset_log, vsn => <<"1.0.0">>}}
    ]),
    ok = disk_log:log(Log, Term),
    ok = disk_log:close(Log),

    {ok, _} = bondy_export:import(#{filename => File}),
    ok = wait_idle(100),

    ?assertMatch({ok, _}, bondy_rbac_user:lookup(Realm, U)),
    ?assertEqual(
        [G], bondy_rbac_user:groups(bondy_rbac_user:fetch(Realm, U))
    ),

    %% And the restored cell is in the CURRENT shape: membership lives in the
    %% relation, never inline on the record.
    Table = bondy_namespace_catalog:table(?BONDY_DB_USER_TAB),
    {ok, {Stored, _Hlc}} = bondy_db:read(Table, Realm, U),
    ?assertNot(maps:is_key(groups, Stored)),
    ok.

legacy_user_alias_roundtrip(Config) ->
    %% `security_users` holds two kinds of cell: user records, and alias-pointer
    %% cells (`#{type => alias, username => Target}`) that let a user
    %% authenticate under a second name. A legacy backup carries both, under the
    %% same prefix. The restore must keep them apart: the alias must land under
    %% its OWN key and resolve to its target, and it must not be mistaken for a
    %% user record — the target's record is the one thing an alias must never
    %% overwrite.
    Priv = ?config(priv_dir, Config),
    Realm = <<"com.example.export_legacy_alias">>,
    _ =
        case bondy_realm:exists(Realm) of
            true -> ok;
            false -> bondy_realm:create(Realm)
        end,
    G = <<"alias_group">>,
    U = <<"alias_target">>,
    Alias = <<"alias_one">>,
    _ =
        case bondy_rbac_group:lookup(Realm, G) of
            {error, not_found} ->
                {ok, _} = bondy_rbac_group:add(
                    Realm, bondy_rbac_group:new(#{name => G})
                );
            _ ->
                ok
        end,

    File = filename:join(Priv, "legacy_alias.log"),
    _ = file:delete(File),

    LegacyUser = [
        {<<"groups">>, [G]},
        {<<"aliases">>, [Alias]},
        {<<"meta">>, #{}},
        {<<"password">>, [{auth_name, pbkdf2}]}
    ],
    %% The alias cell is a MAP, keyed by the alias, whose `username` names the
    %% target. It carries a `username` key just like a user record does, which
    %% is exactly why the two cannot be told apart by that key alone.
    AliasEntry = #{type => alias, username => U},

    {ok, Log} = disk_log:open([
        {name, legacy_alias_log},
        {file, File},
        {type, halt},
        {size, infinity},
        {head, #{format => dvvset_log, vsn => <<"1.0.0">>}}
    ]),
    %% User first, alias second — the order in which the alias overwrites the
    %% target if the two cell kinds are conflated.
    ok = disk_log:log(Log, legacy_user_term(Realm, U, LegacyUser)),
    ok = disk_log:log(Log, legacy_user_term(Realm, Alias, AliasEntry)),
    ok = disk_log:close(Log),

    {ok, _} = bondy_export:import(#{filename => File}),
    ok = wait_idle(100),

    %% The target user survived intact, with the membership its record declared.
    ?assertMatch({ok, #{type := user}}, bondy_rbac_user:lookup(Realm, U)),
    ?assertEqual(
        [G], bondy_rbac_user:groups(bondy_rbac_user:fetch(Realm, U))
    ),

    ?assertMatch(
        {ok, #{type := user, username := U}},
        bondy_rbac_user:lookup(Realm, Alias)
    ),

    %% And it is stored as an alias cell under its own key, not as a user.
    Table = bondy_namespace_catalog:table(?BONDY_DB_USER_TAB),
    ?assertMatch(
        {ok, {#{type := alias, username := U}, _Hlc}},
        bondy_db:read(Table, Realm, Alias)
    ),
    ok.

%% @private
legacy_user_term(Realm, Key, Payload) ->
    {
        {{security_users, Realm}, Key},
        {object, {[{{1, node1}, 1, [{Payload, {1700, 0, 0}}]}], []}}
    }.

legacy_poison_record_is_skipped(Config) ->
    %% One unimportable record must not abort the whole restore. The records
    %% after it still land, and the failure is counted rather than raised.
    Priv = ?config(priv_dir, Config),
    Realm = <<"com.example.export_legacy_poison">>,
    _ =
        case bondy_realm:exists(Realm) of
            true -> ok;
            false -> bondy_realm:create(Realm)
        end,

    File = filename:join(Priv, "legacy_poison.log"),
    _ = file:delete(File),

    %% A user whose payload is not a proplist or a current user map: the
    %% translation raises on it.
    Poison =
        {
            {{security_users, Realm}, <<"poison_user">>},
            {object,
                {[{{1, node1}, 1, [{not_a_user_payload, {1700, 0, 0}}]}], []}}
        },
    Good = [{<<"groups">>, []}, {<<"meta">>, #{}}],
    Sound =
        {
            {{security_users, Realm}, <<"sound_user">>},
            {object, {[{{1, node1}, 1, [{Good, {1700, 0, 0}}]}], []}}
        },

    {ok, Log} = disk_log:open([
        {name, legacy_poison_log},
        {file, File},
        {type, halt},
        {size, infinity},
        {head, #{format => dvvset_log, vsn => <<"1.0.0">>}}
    ]),
    ok = disk_log:log(Log, Poison),
    ok = disk_log:log(Log, Sound),
    ok = disk_log:close(Log),

    %% The import runs asynchronously; it completing at all is the point.
    {ok, _} = bondy_export:import(#{filename => File}),
    ok = wait_idle(100),

    %% The record AFTER the poison one was still applied — the import skipped
    %% the bad record and carried on rather than dying on it.
    ?assertMatch({ok, _}, bondy_rbac_user:lookup(Realm, <<"sound_user">>)),
    ?assertEqual(
        {error, not_found}, bondy_rbac_user:lookup(Realm, <<"poison_user">>)
    ),
    ok.

%% A legacy refresh-token string, imported via bondy_oauth_token:import_legacy/1,
%% must resolve on its first refresh (yielding a current self-describing token)
%% and then be one-time: the legacy string fails afterwards, the new token works.
legacy_token_refresh_roundtrip(_Config) ->
    ok = ensure_realm(?TOKEN_REALM),
    ok = ensure_user(?TOKEN_REALM, ?TOKEN_USER),

    Now = erlang:system_time(second),
    Legacy = <<"LEGACYrefreshTOKENstring0123456789abcd">>,
    Spec = #{
        authrealm => ?TOKEN_REALM,
        refresh_token => Legacy,
        username => ?TOKEN_USER,
        client_id => <<"test_client">>,
        device_id => all,
        groups => [],
        meta => #{},
        expires_in => 3600,
        issued_at => Now
    },

    ?assertEqual(ok, bondy_oauth_token:import_legacy(Spec)),

    %% First refresh with the bare legacy string resolves via the pointer and
    %% returns a current, self-describing refresh token.
    {ok, NewToken} = bondy_oauth_token:refresh(?TOKEN_REALM, Legacy),
    NewRefresh = bondy_oauth_token:to_refresh_token(NewToken),
    ?assertNotEqual(Legacy, NewRefresh),
    ?assertMatch(<<"bondy:rtoken:", _/binary>>, NewRefresh),

    %% One-time: the legacy string no longer resolves (pointer cleared).
    ?assertMatch({error, _}, bondy_oauth_token:refresh(?TOKEN_REALM, Legacy)),

    ?assertMatch({ok, _}, bondy_oauth_token:refresh(?TOKEN_REALM, NewRefresh)),
    ok.

%% @private
ensure_realm(Uri) ->
    case bondy_realm:exists(Uri) of
        true ->
            ok;
        false ->
            _ = bondy_realm:create(#{uri => Uri, security_enabled => true}),
            ok
    end.

%% @private
ensure_user(Realm, Username) ->
    case bondy_rbac_user:lookup(Realm, Username) of
        {ok, _} ->
            ok;
        {error, not_found} ->
            User = bondy_rbac_user:new(#{username => Username, groups => []}),
            {ok, _} = bondy_rbac_user:add(Realm, User),
            ok
    end.

%% An export file holding no terms at all, not even the header, is refused as
%% `empty_file`: the import reports what is wrong with the file instead of the
%% clause that failed on it.
empty_file_is_refused_as_empty(Config) ->
    File = filename:join(?config(priv_dir, Config), "empty.bak"),
    {ok, Log} = disk_log:open([
        {name, empty_export_file}, {file, File}, {type, halt}
    ]),
    ok = disk_log:close(Log),
    ok = meck:new(bondy_event_manager, [passthrough, no_link]),
    try
        {ok, _} = bondy_export:import(#{filename => File}),
        ok = wait_idle(100),
        Failures = [
            Reason
         || {_,
                {bondy_event_manager, notify, [
                    {[bondy, export, import, exception], #{reason := Reason}}
                ]},
                _} <- meck:history(bondy_event_manager)
        ],
        ?assertEqual([empty_file], Failures)
    after
        meck:unload(bondy_event_manager)
    end.

%% A backup whose last record was cut short reads back as bad bytes. The
%% complete records before it, a refresh token among them, still import.
truncated_last_record_imports_the_rest(Config) ->
    Realm = <<"com.example.export_truncated">>,
    ok = ensure_realm(Realm),
    File = filename:join(?config(priv_dir, Config), "truncated.bak"),
    _ = file:delete(File),
    Now = erlang:system_time(second),
    Legacy = <<"TRUNCATEDlegacyREFRESHtoken0123456789">>,
    Token =
        {bondy_oauth2_token, <<"client">>, <<"kept_user">>, [], #{}, 3600, Now,
            true},
    Good = [{<<"groups">>, []}, {<<"meta">>, #{}}],
    {ok, Log} = disk_log:open([
        {name, truncated_export_file},
        {file, File},
        {type, halt},
        {size, infinity},
        {head, #{format => dvvset_log, vsn => <<"1.2.0">>}}
    ]),
    ok = disk_log:log(Log, legacy_user_term(Realm, <<"kept_user">>, Good)),
    Group = #{
        type => group,
        version => <<"1.1">>,
        name => <<"kept_group">>,
        groups => [],
        meta => #{}
    },
    ok = disk_log:log(Log, {
        {{security_groups, Realm}, <<"kept_group">>},
        {object, {[{{1, node1}, 1, [{Group, {1700, 0, 0}}]}], []}}
    }),
    ok = disk_log:log(Log, {
        {{oauth2_refresh_tokens, <<Realm/binary, ",client">>}, Legacy},
        {object, {[{{1, node1}, 1, [{Token, {1700, 0, 0}}]}], []}}
    }),
    ok = disk_log:log(Log, legacy_user_term(Realm, <<"cut_user">>, Good)),
    ok = disk_log:close(Log),
    Size = filelib:file_size(File),
    {ok, Fd} = file:open(File, [read, write, binary]),
    {ok, _} = file:position(Fd, Size - 10),
    ok = file:truncate(Fd),
    ok = file:close(Fd),

    ok = meck:new(bondy_event_manager, [passthrough, no_link]),
    try
        {ok, _} = bondy_export:import(#{filename => File}),
        ok = wait_idle(100),
        Outcomes = [
            {Event, maps:get(reason, Info, maps:get(bad_bytes, Info, none))}
         || {_,
                {bondy_event_manager, notify, [
                    {[bondy, export, import, Event], Info}
                ]},
                _} <- meck:history(bondy_event_manager),
            Event =/= start
        ],
        ?assertMatch([{stop, BadBytes}] when BadBytes > 0, Outcomes)
    after
        meck:unload(bondy_event_manager)
    end,
    ?assertMatch({ok, _}, bondy_rbac_user:lookup(Realm, <<"kept_user">>)),
    ?assertMatch(
        #{name := <<"kept_group">>},
        bondy_rbac_group:lookup(Realm, <<"kept_group">>)
    ),
    ?assertEqual(
        {error, not_found}, bondy_rbac_user:lookup(Realm, <<"cut_user">>)
    ),
    {ok, #{import := Report}} = bondy_export:status(#{filename => File}),
    ?assertMatch(
        #{
            outcome := finished,
            bad_bytes := Bad,
            written := #{
                security_users := 1,
                security_groups := 1,
                bondy_oauth_token := 1
            }
        } when Bad > 0,
        Report
    ),
    _ = json:encode(Report),
    ?assertMatch({ok, _}, bondy_oauth_token:refresh(Realm, Legacy)).

%% An import worker that exits mid-file is reported as an import exception
%% carrying its exit reason, and the server goes back to idle. The status of
%% the file reports what was written before the exit.
crashed_import_is_reported(Config) ->
    Realm = <<"com.example.export_crash">>,
    ok = ensure_realm(Realm),
    File = filename:join(?config(priv_dir, Config), "crash.bak"),
    _ = file:delete(File),
    {ok, Log} = disk_log:open([
        {name, crash_export_file},
        {file, File},
        {type, halt},
        {size, infinity},
        {head, #{format => dvvset_log, vsn => <<"1.2.0">>}}
    ]),
    Good = [{<<"groups">>, []}, {<<"meta">>, #{}}],
    ok = disk_log:log(Log, legacy_user_term(Realm, <<"written_user">>, Good)),
    ok = disk_log:log(Log, legacy_user_term(Realm, <<"crash_user">>, Good)),
    ok = disk_log:close(Log),
    Server = whereis(bondy_export),
    ok = meck:new(bondy_event_manager, [passthrough, no_link]),
    ok = meck:new(bondy_rbac_user, [passthrough, no_link]),
    try
        ok = meck:expect(bondy_rbac_user, put_legacy_cell, fun
            (_, <<"crash_user">>, _) -> exit(import_worker_crashed);
            (Band, Key, Cell) -> meck:passthrough([Band, Key, Cell])
        end),
        {ok, _} = bondy_export:import(#{filename => File}),
        ok = wait_idle(100),
        Outcomes = [
            {Event, maps:get(reason, Info, none)}
         || {_,
                {bondy_event_manager, notify, [
                    {[bondy, export, import, Event], Info}
                ]},
                _} <- meck:history(bondy_event_manager),
            Event =/= start
        ],
        ?assertEqual([{exception, import_worker_crashed}], Outcomes),
        ?assertEqual(Server, whereis(bondy_export)),
        {ok, #{import := Report}} = bondy_export:status(#{filename => File}),
        ?assertMatch(
            #{outcome := failed, written := #{security_users := 1}}, Report
        )
    after
        meck:unload(bondy_rbac_user),
        meck:unload(bondy_event_manager)
    end.

%% A dry run reads the whole file through the import loop and reports what the
%% import would write and skip, a user record the import refuses included,
%% while nothing is written.
dry_run_reports_without_writing(Config) ->
    Realm = <<"com.example.export_dry_run">>,
    ok = ensure_realm(Realm),
    %% The token's user exists, so only the dry run keeps the token unwritten.
    ok = ensure_user(Realm, <<"dry_token_user">>),
    File = filename:join(?config(priv_dir, Config), "dry_run.bak"),
    _ = file:delete(File),
    Now = erlang:system_time(second),
    Legacy = <<"DRYRUNlegacyREFRESHtoken0123456789abc">>,
    Token =
        {bondy_oauth2_token, <<"client">>, <<"dry_token_user">>, [], #{}, 3600,
            Now, true},
    Group = #{
        type => group,
        version => <<"1.1">>,
        name => <<"dry_group">>,
        groups => [],
        meta => #{}
    },
    Good = [{<<"groups">>, []}, {<<"meta">>, #{}}],
    Object = fun(V) ->
        {object, {[{{1, node1}, 1, [{V, {1700, 0, 0}}]}], []}}
    end,
    {ok, Log} = disk_log:open([
        {name, dry_run_export_file},
        {file, File},
        {type, halt},
        {size, infinity},
        {head, #{format => dvvset_log, vsn => <<"1.2.0">>}}
    ]),
    ok = disk_log:log(Log, legacy_user_term(Realm, <<"dry_user">>, Good)),
    ok = disk_log:log(
        Log, legacy_user_term(Realm, <<"dry_poison">>, not_a_user_payload)
    ),
    ok = disk_log:log(
        Log, {{{security_groups, Realm}, <<"dry_group">>}, Object(Group)}
    ),
    ok = disk_log:log(Log, {
        {{oauth2_refresh_tokens, <<Realm/binary, ",client">>}, Legacy},
        Object(Token)
    }),
    ok = disk_log:log(Log, {{{no_such_prefix, Realm}, <<"k">>}, Object(v)}),
    ok = disk_log:close(Log),

    ok = meck:new(bondy_event_manager, [passthrough, no_link]),
    try
        {ok, _} = bondy_export:import(#{
            <<"filename">> => list_to_binary(File), <<"dry_run">> => true
        }),
        ok = wait_idle(100),
        Events = [
            {Event, maps:get(dry_run, Info, missing)}
         || {_,
                {bondy_event_manager, notify, [
                    {[bondy, export, import, Event], Info}
                ]},
                _} <- meck:history(bondy_event_manager)
        ],
        ?assertEqual([{start, true}, {stop, true}], Events)
    after
        meck:unload(bondy_event_manager)
    end,
    {ok, #{import := Report}} = bondy_export:status(#{filename => File}),
    ?assertMatch(
        #{
            outcome := finished,
            dry_run := true,
            read_count := 5,
            written := #{
                security_users := 1,
                security_groups := 1,
                bondy_oauth_token := 1
            },
            skipped := #{
                <<"{unsupported_prefix,no_such_prefix}">> := 1,
                <<"import_error">> := 1
            }
        },
        Report
    ),
    ?assertEqual(
        {error, not_found}, bondy_rbac_user:lookup(Realm, <<"dry_user">>)
    ),
    ?assertEqual(
        {error, not_found}, bondy_rbac_group:lookup(Realm, <<"dry_group">>)
    ),
    ?assertMatch({error, _}, bondy_oauth_token:refresh(Realm, Legacy)).

%% An entry for a table this node does not provision, and a term that is not
%% an entry, are reported as skipped.
unimportable_entries_are_counted_as_skipped(Config) ->
    File = filename:join(?config(priv_dir, Config), "unimportable.bak"),
    _ = file:delete(File),
    {ok, Log} = disk_log:open([
        {name, unimportable_export_file},
        {file, File},
        {type, halt},
        {size, infinity},
        {head, #{format => bondy_db_export, vsn => <<"2.0.0">>}}
    ]),
    ok = disk_log:log(Log, {entry, no_such_table, <<>>, <<"k">>, v}),
    ok = disk_log:log(Log, not_an_entry),
    ok = disk_log:close(Log),
    {ok, _} = bondy_export:import(#{filename => File}),
    ok = wait_idle(100),
    {ok, #{import := Report}} = bondy_export:status(#{filename => File}),
    ?assertMatch(
        #{
            outcome := finished,
            read_count := 2,
            written_count := 0,
            skipped := #{
                <<"{table_not_provisioned,no_such_table}">> := 1,
                <<"unknown_term">> := 1
            }
        },
        Report
    ).

%% While an import runs, the status of another file reads that file's header.
status_reads_another_file_during_an_import(Config) ->
    Realm = <<"com.example.export_status_other">>,
    ok = ensure_realm(Realm),
    Good = [{<<"groups">>, []}, {<<"meta">>, #{}}],
    [Slow, Other] = [
        begin
            File = filename:join(?config(priv_dir, Config), Name),
            _ = file:delete(File),
            {ok, Log} = disk_log:open([
                {name, list_to_atom(Name)},
                {file, File},
                {type, halt},
                {size, infinity},
                {head, #{format => dvvset_log, vsn => <<"1.2.0">>}}
            ]),
            ok = disk_log:log(Log, legacy_user_term(Realm, <<"u">>, Good)),
            ok = disk_log:close(Log),
            File
        end
     || Name <- ["status_slow.bak", "status_other.bak"]
    ],
    Self = self(),
    ok = meck:new(bondy_rbac_user, [passthrough, no_link]),
    try
        ok = meck:expect(bondy_rbac_user, put_legacy_cell, fun(B, K, C) ->
            Self ! {importing, self()},
            receive
                proceed -> meck:passthrough([B, K, C])
            end
        end),
        {ok, _} = bondy_export:import(#{filename => Slow}),
        Worker =
            receive
                {importing, Pid} -> Pid
            after 10000 -> error(import_not_started)
            end,
        ?assertMatch(
            {ok, #{status := ok, format := dvvset_log}},
            bondy_export:status(#{filename => Other})
        ),
        Worker ! proceed,
        ok = wait_idle(100)
    after
        meck:unload(bondy_rbac_user)
    end.

%% A file imported twice imports the same records the second time, and its
%% legacy refresh token resolves again. This is the recovery for a node whose
%% import of a truncated file stopped part way.
importing_a_file_again_writes_the_same_records(Config) ->
    File = filename:join(?config(priv_dir, Config), "truncated.bak"),
    Reports = [
        begin
            truncated_last_record_imports_the_rest(Config),
            {ok, #{import := Report}} = bondy_export:status(#{filename => File}),
            Report
        end
     || _ <- [first, second]
    ],
    ?assertMatch([Same, Same], Reports).

%% `scripts/export_to_legacy.escript' converts an export into the rc.65 backup
%% format. Importing that file back on this release goes through the legacy
%% import (`bondy_export:legacy_translate/4'), so the security model coming
%% back unchanged shows the converter is the inverse of the forward
%% translation for users, aliases, memberships (one of them retracted),
%% groups, grants and sources. It does not show that rc.65 accepts the file,
%% and cannot cover realms, which the legacy import skips.
%%
%% Other cases leave cells this converter refuses (a user cell with no `type'),
%% so it runs with `--allow-skips', and asserts that refusal is the only skip;
%% `export_to_legacy_exit_status/1' covers the refusal.
export_to_legacy_roundtrip(Config) ->
    Priv = ?config(priv_dir, Config),
    Realm = <<"com.example.export_to_legacy">>,
    ok = legacy_rollback_fixture(Realm),
    Before = security_state(Realm),
    %% The third group is the realm's own `anonymous'.
    ?assertMatch(
        #{users := [_, _, _], groups := [_, _, _], sources := [_, _]}, Before
    ),

    {ok, #{filename := Export}} = bondy_export:export(#{path => Priv}),
    ok = wait_idle(100),
    Converted = <<Export/binary, ".rc65">>,
    _ = file:delete(Converted),
    {0, Report} = export_to_legacy(
        [
            "convert",
            "--allow-skips",
            binary_to_list(Export),
            binary_to_list(Converted)
        ]
    ),
    ct:pal("export ~ts~nconverted ~ts~n~ts", [Export, Converted, Report]),
    ?assertEqual(
        [<<"{unexpected,security_users}">>],
        maps:keys(report_section(<<"skipped">>, Report))
    ),

    ok = remove_security(Realm),
    ?assertMatch(
        #{users := [], groups := [#{name := anonymous}], sources := []},
        security_state(Realm)
    ),

    {ok, _} = bondy_export:import(#{filename => Converted}),
    ok = wait_idle(100),
    ?assertEqual(Before, security_state(Realm)).

%% What the converter writes for the entries the roundtrip cannot see, read
%% back from the output file: realms (the legacy import skips them) and
%% refresh tokens. The export is synthetic; each value has the shape this
%% release stores, built from `bondy_realm:fetch/1' and the token map of
%% `bondy_oauth_token'. It covers the key join, the dropped `rate_limit', a
%% realm whose keys cell holds only encryption keys (keyless), the one-token
%% set and its `token_version', which tokens are dropped, the membership
%% join, and the output file's mode. It does not show that rc.65 reads any
%% of it.
export_to_legacy_mapping(Config) ->
    Priv = ?config(priv_dir, Config),
    Now = erlang:system_time(second),
    Keyed = <<"com.example.legacy_keyed">>,
    EncOnly = <<"com.example.legacy_enc_only">>,
    %% As stored: the identity record holds no keys.
    Stored = lists:foldl(
        fun(Pos, R) -> setelement(Pos, R, #{}) end,
        bondy_realm:fetch(?REALM),
        [12, 13, 14]
    ),
    16 = tuple_size(Stored),
    KeyedRec = setelement(16, setelement(2, Stored, Keyed), #{}),
    EncOnlyRec = setelement(16, setelement(2, Stored, EncOnly), undefined),
    Sign = jose_jwk:generate_key({namedCurve, secp256r1}),
    Enc = jose_jwk:generate_key({namedCurve, secp256r1}),
    Scope = #{realm => Keyed, client_id => all, device_id => all},
    Token = fun(Id, Type, IssuedAt) ->
        #{
            type => bondy_oauth_token,
            id => Id,
            token_type => Type,
            issued_at => IssuedAt,
            refresh_expires_in => 3600,
            authrealm => Keyed,
            authid => <<"u1">>,
            authscope => Scope,
            token_version => 7
        }
    end,
    Member = fun(Cols) -> bondy_oplog_index_key:encode_tuple(Cols) end,
    Entries = [
        {entry, bondy_realm, <<>>, Keyed, KeyedRec},
        {entry, bondy_realm_keys, <<>>, Keyed, #{
            <<"k1">> => [
                #{private => Sign, public => jose_jwk:to_public(Sign)}
            ],
            <<"e1">> => [#{encryption => Enc}]
        }},
        {entry, bondy_realm, <<>>, EncOnly, EncOnlyRec},
        {entry, bondy_realm_keys, <<>>, EncOnly, #{
            <<"e2">> => [#{encryption => Enc}]
        }},
        {entry, security_users, Keyed, <<"u1">>, #{
            type => user, username => <<"u1">>
        }},
        {entry, security_group_members, Keyed,
            Member([<<"f">>, <<"u1">>, <<"g1">>]), true},
        {entry, security_group_members, Keyed,
            Member([<<"r">>, <<"g1">>, <<"u1">>]), true},
        {entry, bondy_oauth_token, Keyed, <<"cell1">>,
            Token(<<"t1">>, refresh, Now)},
        {entry, bondy_oauth_token, Keyed, <<"cell2">>,
            Token(<<"t2">>, refresh, Now)},
        {entry, bondy_oauth_token, Keyed, <<"cell3">>,
            Token(<<"t3">>, refresh, Now - 7200)},
        {entry, bondy_oauth_token, Keyed, <<"cell4">>,
            Token(<<"t4">>, access, Now)},
        {entry, bondy_oauth_token, Keyed, <<"cell5">>, #{
            type => legacy_refresh_pointer
        }}
    ],
    In = write_log(
        filename:join(Priv, "mapping.bondy"),
        #{format => bondy_db_export, vsn => <<"2.0.0">>},
        Entries
    ),
    Out = filename:join(Priv, "mapping.out"),
    _ = file:delete(Out),
    {0, Report} = export_to_legacy(["convert", In, Out]),
    ct:pal("~ts", [Report]),

    {ok, #file_info{mode = Mode}} = file:read_file_info(Out),
    ?assertEqual(8#600, Mode band 8#777),
    ?assertNot(filelib:is_file(Out ++ ".partial")),

    Records = read_legacy(Out),
    #{{bondy_realm, Keyed} := #{Keyed := KeyedOut}} = Records,
    ?assertEqual(15, tuple_size(KeyedOut)),
    ?assertEqual([<<"k1">>], maps:keys(element(12, KeyedOut))),
    ?assertEqual([<<"k1">>], maps:keys(element(13, KeyedOut))),
    ?assertEqual([<<"e1">>], maps:keys(element(14, KeyedOut))),
    #{{bondy_realm, EncOnly} := #{EncOnly := EncOnlyOut}} = Records,
    ?assertEqual(#{}, element(12, EncOnlyOut)),
    ?assertEqual([<<"e2">>], maps:keys(element(14, EncOnlyOut))),
    ?assertMatch(
        #{<<"u1">> := #{groups := [<<"g1">>]}},
        maps:get({security_users, Keyed}, Records)
    ),
    Sets = maps:get({bondy_oauth_token, Keyed}, Records),
    ?assertEqual([<<"cell1">>, <<"cell2">>], lists:sort(maps:keys(Sets))),
    #{
        type := bondy_oauth_token_set,
        size := 1,
        index := #{<<"t1">> := Scope},
        data := #{Scope := T1}
    } = maps:get(<<"cell1">>, Sets),
    ?assertEqual(maps:remove(token_version, Token(<<"t1">>, refresh, Now)), T1),

    ?assertEqual(#{}, report_section(<<"skipped">>, Report)),
    ?assertEqual(
        #{
            <<"access_token">> => 1,
            <<"legacy_refresh_pointer">> => 1,
            <<"membership_fact_joined">> => 1,
            <<"membership_mirror">> => 1,
            <<"realm_keys_joined">> => 2,
            <<"refresh_token_expired">> => 1,
            <<"{realm_field_dropped,rate_limit}">> => 1
        },
        report_section(<<"dropped">>, Report)
    ),
    ?assertMatch({_, _}, binary:match(Report, <<"up to 1 clients">>)),
    [_, Action] = binary:split(Report, <<"action required">>),
    ?assertMatch({_, _}, binary:match(Action, EncOnly)),
    ?assertEqual(nomatch, binary:match(Action, Keyed)).

%% Exit status 1 when an entry rc.65 could hold is not converted, 0 with
%% `--allow-skips'; 2 for a file that is not a 1.2/1.3 export; escript's 127
%% for an entry of a known table in a shape the converter does not know, even
%% with `--allow-skips'. No output file and no partial one after 2 or 127: the
%% crash happens in pass 2, after the partial file was opened.
export_to_legacy_exit_status(Config) ->
    Priv = ?config(priv_dir, Config),
    Unexpected = {entry, security_users, <<"com.example.x">>, <<"u">>, #{}},
    Good = write_log(
        filename:join(Priv, "skip.bondy"),
        #{format => bondy_db_export, vsn => <<"2.0.0">>},
        [Unexpected]
    ),
    Out1 = filename:join(Priv, "skip.out1"),
    Out2 = filename:join(Priv, "skip.out2"),
    _ = [file:delete(F) || F <- [Out1, Out2]],
    ?assertMatch({1, _}, export_to_legacy(["convert", Good, Out1])),
    ?assertMatch(
        {0, _}, export_to_legacy(["convert", "--allow-skips", Good, Out2])
    ),
    Legacy = write_log(
        filename:join(Priv, "legacy_header.bondy"),
        #{format => dvvset_log, vsn => <<"1.2.0">>},
        []
    ),
    Out3 = filename:join(Priv, "legacy_header.out"),
    _ = file:delete(Out3),
    ?assertMatch({2, _}, export_to_legacy(["convert", Legacy, Out3])),
    ?assertNot(filelib:is_file(Out3)),
    BadGrant =
        {entry, security_user_grants, <<"com.example.x">>, not_a_key, #{
            permissions => [<<"wamp.call">>]
        }},
    Crash = write_log(
        filename:join(Priv, "crash.bondy"),
        #{format => bondy_db_export, vsn => <<"2.0.0">>},
        [Unexpected, BadGrant]
    ),
    Out4 = filename:join(Priv, "crash.out"),
    _ = file:delete(Out4),
    ?assertMatch(
        {127, _}, export_to_legacy(["convert", "--allow-skips", Crash, Out4])
    ),
    ?assertNot(filelib:is_file(Out4)),
    ?assertNot(filelib:is_file(Out4 ++ ".partial")).

%% @private
legacy_rollback_fixture(Realm) ->
    ok = ensure_realm(Realm),
    [
        {ok, _} = bondy_rbac_group:add(Realm, bondy_rbac_group:new(G))
     || G <- [
            #{name => <<"g_parent">>},
            #{name => <<"g_child">>, groups => [<<"g_parent">>]}
        ],
        {error, not_found} =:=
            bondy_rbac_group:lookup(Realm, maps:get(name, G))
    ],
    Cra = #{protocol => cra, params => #{kdf => pbkdf2, iterations => 4096}},
    Scram = #{
        protocol => scram, params => #{kdf => pbkdf2, iterations => 4096}
    },
    [
        {ok, _} = bondy_rbac_user:add(
            Realm,
            bondy_rbac_user:new(
                #{
                    username => U,
                    password => <<"secret-", U/binary>>,
                    groups => Gs
                },
                #{password_opts => Opts}
            )
        )
     || {U, Gs, Opts} <- [
            {<<"u_cra">>, [<<"g_child">>], Cra},
            {<<"u_scram">>, [<<"g_parent">>], Scram},
            {<<"u_retracted">>, [<<"g_parent">>], Scram}
        ],
        {error, not_found} =:= bondy_rbac_user:lookup(Realm, U)
    ],
    %% A membership retracted on this release must not come back on rc.65.
    ok = bondy_rbac_user:remove_group(Realm, <<"u_retracted">>, <<"g_parent">>),
    ok = bondy_rbac_user:add_alias(Realm, <<"u_cra">>, <<"u_cra_alias">>),
    ok = bondy_rbac:grant(Realm, #{
        ~"permissions" => [~"wamp.call", ~"wamp.register"],
        ~"uri" => ~"com.example.legacy.",
        ~"match" => ~"prefix",
        ~"roles" => [~"u_cra"]
    }),
    ok = bondy_rbac:grant(Realm, #{
        ~"permissions" => [~"wamp.subscribe"],
        ~"uri" => ~"com.example.legacy.topic",
        ~"match" => ~"exact",
        ~"roles" => [~"g_parent"]
    }),
    {ok, _} = bondy_rbac_source:add(Realm, #{
        ~"usernames" => [~"u_cra", ~"u_scram"],
        ~"authmethod" => ~"password",
        ~"cidr" => ~"10.0.0.0/8",
        ~"meta" => #{}
    }),
    ok.

%% @private
%% The realm's security model as its own modules read it back.
security_state(Realm) ->
    Users = lists:sort(bondy_rbac_user:list(Realm)),
    Names = [maps:get(username, U) || U <- Users],
    Groups = lists:sort(bondy_rbac_group:list(Realm)),
    #{
        users => Users,
        alias => bondy_rbac_user:lookup(Realm, <<"u_cra_alias">>),
        groups => Groups,
        user_grants => [
            {U, lists:sort(bondy_rbac:user_grants(Realm, U))}
         || U <- Names
        ],
        group_grants => [
            {G, lists:sort(bondy_rbac:group_grants(Realm, G))}
         || #{name := G} <- Groups
        ],
        sources => lists:sort(bondy_rbac_source:list(Realm))
    }.

%% @private
remove_security(Realm) ->
    _ = [
        ok = bondy_rbac_user:remove(Realm, maps:get(username, U))
     || U <- bondy_rbac_user:list(Realm)
    ],
    _ = [
        ok = bondy_rbac_group:remove(Realm, G)
     || #{name := G} <- bondy_rbac_group:list(Realm),
        G =/= anonymous
    ],
    ok.

%% @private
write_log(File, Head, Terms) ->
    _ = file:delete(File),
    {ok, Log} = disk_log:open([
        {name, {?MODULE, File}},
        {file, File},
        {type, halt},
        {size, infinity},
        {head, Head}
    ]),
    ok = disk_log:log_terms(Log, Terms),
    ok = disk_log:close(Log),
    File.

%% @private
%% Runs the converter with this node's own escript and code, returning its
%% exit status and output. The repository root is found lexically from the
%% `_build/<profile>/lib/bondy_router' path: that entry is a symlink, so
%% resolving `..' through it would land in `apps/'.
export_to_legacy([Cmd | Args]) ->
    LibDir = filename:dirname(code:lib_dir(bondy_router)),
    Root = filename:join(
        lists:sublist(
            filename:split(LibDir), length(filename:split(LibDir)) - 3
        )
    ),
    Script = filename:join([Root, "scripts", "export_to_legacy.escript"]),
    Escript = filename:join([code:root_dir(), "bin", "escript"]),
    Port = open_port({spawn_executable, Escript}, [
        {args, [Script, Cmd, "--release", LibDir | Args]},
        exit_status,
        stderr_to_stdout,
        binary
    ]),
    collect_port(Port, []).

%% @private
%% One section of the converter's report, `<Name>:' followed by indented
%% `Reason Count' lines, as `#{Reason => Count}'; `#{}' when it is absent.
report_section(Name, Report) ->
    Lines = binary:split(Report, <<"\n">>, [global]),
    case lists:dropwhile(fun(L) -> L =/= <<Name/binary, ":">> end, Lines) of
        [] ->
            #{};
        [_ | Rest] ->
            maps:from_list([
                {Reason, binary_to_integer(Count)}
             || <<"  ", Row/binary>> <- lists:takewhile(
                    fun(L) -> binary:match(L, <<"  ">>) =:= {0, 2} end, Rest
                ),
                [Reason, Count] <- [
                    binary:split(Row, <<" ">>, [global, trim_all])
                ]
            ])
    end.

%% @private
%% The records of a converted file, as `#{Prefix => #{Key => Value}}', after
%% checking each carries the converter's one-sibling `{0, 0, 0}' object.
read_legacy(File) ->
    {ok, Log} = disk_log:open([
        {name, {?MODULE, File}}, {file, File}, {mode, read_only}
    ]),
    try
        {_, [#{format := dvvset_log} | Terms]} = disk_log:chunk(Log, start),
        lists:foldl(
            fun(
                {
                    {Prefix, Key},
                    {object, {[{_Actor, 1, [{V, {0, 0, 0}}]}], []}}
                },
                Acc
            ) ->
                maps:update_with(
                    Prefix, fun(M) -> M#{Key => V} end, #{Key => V}, Acc
                )
            end,
            #{},
            Terms
        )
    after
        ok = disk_log:close(Log)
    end.

%% @private
collect_port(Port, Acc) ->
    receive
        {Port, {data, Data}} ->
            collect_port(Port, [Data | Acc]);
        {Port, {exit_status, Status}} ->
            {Status, iolist_to_binary(lists:reverse(Acc))}
    after 120000 ->
        error(export_to_legacy_timeout)
    end.

%% @private
%% Polls the (async) export/import worker until it returns to idle.
wait_idle(0) ->
    {error, timeout};
wait_idle(N) ->
    case bondy_export:status(#{}) of
        {ok, undefined} ->
            ok;
        {ok, _InProgress} ->
            timer:sleep(100),
            wait_idle(N - 1)
    end.

%% A path that is not Unicode text is refused by each call before it reaches
%% the server: code points out of range or surrogates, a non-integer, an
%% improper list, bytes that are not UTF-8. Text in either form is accepted.
a_path_that_is_not_text_is_refused(_) ->
    Bad = [[1114112], [55296], [foo], [97 | 98], <<255>>],
    Calls = [
        {~"path", fun(P) -> bondy_export:export(#{path => P}) end},
        {~"filename", fun(P) -> bondy_export:import(#{filename => P}) end},
        {~"filename", fun(P) -> bondy_export:status(#{filename => P}) end}
    ],
    _ = [
        ?assertMatch(
            {Key, P, {error, #{code := invalid_value, key := Key}}},
            {Key, P, Call(P)}
        )
     || {Key, Call} <- Calls, P <- Bad
    ],
    Pid = whereis(bondy_export),
    _ = [
        ?assertEqual({error, not_found}, bondy_export:status(#{filename => P}))
     || P <- [<<"/no/such/dir/file">>, "/no/such/dir/file"]
    ],
    ?assertEqual(Pid, whereis(bondy_export)).

%% A status call for a file that does not exist answers `not_found`, permanent,
%% through both procedures: a missing file, a path under a regular file, and
%% the file of the last import once deleted (the clause that adds the import
%% report). A directory answers `invalid_value`, permanent; any other file
%% error passes through (a symlink loop). Not exercised: a log process that
%% dies during the open, and `eacces` (CT may run as root).
a_missing_file_status_is_not_found(Config) ->
    Priv = ?config(priv_dir, Config),
    Missing = filename:join(Priv, "no_such_file.bondy"),
    _ = [
        begin
            M = bondy_wamp_message:call(
                1, #{}, Proc, [#{~"filename" => list_to_binary(Missing)}], #{}
            ),
            {reply, #error{error_uri = Uri, kwargs = KWArgs}} =
                bondy_wamp_api:handle_call(
                    M, bondy_context:local_context(?MASTER_REALM_URI)
                ),
            ?assertEqual({Proc, ~"bondy.error.not_found"}, {Proc, Uri}),
            ?assertMatch(#{~"nature" := ~"permanent"}, KWArgs)
        end
     || Proc <- [?BONDY_EXPORT_STATUS, ?BONDY_BACKUP_STATUS]
    ],
    Regular = filename:join(Priv, "regular_file"),
    ok = file:write_file(Regular, <<>>),
    ?assertEqual(
        {error, not_found},
        bondy_export:status(#{filename => filename:join(Regular, "x")})
    ),
    ?assertMatch(
        {error, {invalid_value, filename, _, _}},
        bondy_export:status(#{filename => Priv})
    ),
    DirCall = bondy_wamp_message:call(
        1, #{}, ?BONDY_EXPORT_STATUS, [#{~"filename" => list_to_binary(Priv)}]
    ),
    {reply, #error{error_uri = DirUri, kwargs = DirKWArgs}} =
        bondy_wamp_api:handle_call(
            DirCall, bondy_context:local_context(?MASTER_REALM_URI)
        ),
    ?assertEqual(~"bondy.error.invalid_value", DirUri),
    ?assertMatch(#{~"nature" := ~"permanent"}, DirKWArgs),
    LoopA = filename:join(Priv, "loop_a"),
    LoopB = filename:join(Priv, "loop_b"),
    ok = file:make_symlink(LoopB, LoopA),
    ok = file:make_symlink(LoopA, LoopB),
    ?assertMatch(
        {error, {file_error, _, eloop}},
        bondy_export:status(#{filename => LoopA})
    ),
    {ok, #{filename := File}} = bondy_export:export(#{path => Priv}),
    ok = wait_idle(100),
    {ok, _} = bondy_export:import(#{filename => File, dry_run => true}),
    ok = wait_idle(100),
    ?assertMatch(
        {ok, #{import := _}}, bondy_export:status(#{filename => File})
    ),
    ok = file:delete(File),
    ?assertEqual({error, not_found}, bondy_export:status(#{filename => File})).

%% A file that is not an export answers status `invalid_format`, never an
%% error: a file that is not a disk log (empty, text), and disk logs whose
%% first term import refuses (another format, not a map, an export header with
%% no version). Status `ok` means import would accept the header, so the
%% version-less header, which import refuses, is checked through both.
a_file_that_is_not_an_export_has_status_invalid_format(Config) ->
    Priv = ?config(priv_dir, Config),
    Empty = filename:join(Priv, "empty_file"),
    ok = file:write_file(Empty, <<>>),
    Text = filename:join(Priv, "text_file"),
    ok = file:write_file(Text, <<"hello\n">>),
    WriteLog = fun(Name, Term) ->
        F = filename:join(Priv, Name),
        {ok, L} = disk_log:open([{name, make_ref()}, {file, F}, {type, halt}]),
        ok = disk_log:log(L, Term),
        ok = disk_log:close(L),
        F
    end,
    Other = WriteLog("other_format.log", #{format => other}),
    NotMap = WriteLog("not_a_map.log", {x, 1}),
    NoVsn = WriteLog("no_vsn.log", #{format => bondy_db_export}),
    %% Bytes after the header that are not a record: the first chunk reports
    %% them (9 here), and an `invalid_format` answer carries that count.
    Garbled = WriteLog("garbled.log", #{format => other}),
    {ok, Logged} = file:read_file(Garbled),
    ok = file:write_file(Garbled, <<Logged/binary, "garbage!garbage!">>),
    _ = [
        ?assertEqual(
            {ok, #{filename => list_to_binary(F), status => invalid_format}},
            bondy_export:status(#{filename => F})
        )
     || F <- [Empty, Text]
    ],
    _ = [
        ?assertMatch(
            {F, {ok, #{status := invalid_format, bad_bytes := 0}}},
            {F, bondy_export:status(#{filename => F})}
        )
     || F <- [Other, NotMap, NoVsn]
    ],
    ?assertNot(
        maps:is_key(
            format, element(2, bondy_export:status(#{filename => NoVsn}))
        )
    ),
    ?assertMatch(
        {ok, #{status := invalid_format, bad_bytes := 9}},
        bondy_export:status(#{filename => Garbled})
    ),
    M = bondy_wamp_message:call(
        1, #{}, ?BONDY_EXPORT_STATUS, [#{~"filename" => list_to_binary(Text)}]
    ),
    ?assertMatch(
        {reply, #result{args = [#{status := invalid_format}]}},
        bondy_wamp_api:handle_call(
            M, bondy_context:local_context(?MASTER_REALM_URI)
        )
    ),
    ok = meck:new(bondy_event_manager, [passthrough, no_link]),
    try
        {ok, _} = bondy_export:import(#{filename => NoVsn, dry_run => true}),
        ok = wait_idle(100),
        Failures = [
            Reason
         || {_,
                {bondy_event_manager, notify, [
                    {[bondy, export, import, exception], #{reason := Reason}}
                ]},
                _} <- meck:history(bondy_event_manager)
        ],
        ?assertMatch([{invalid_header, #{format := bondy_db_export}}], Failures)
    after
        meck:unload(bondy_event_manager)
    end.

%% Each of the six export topics carries the path the call named, as a
%% binary; encoded as JSON, it is a string. Events are matched
%% by subscription, as the publisher does not keep their order.
topics_carry_the_path_as_a_string(Config) ->
    Priv = ?config(priv_dir, Config),
    Master = ?MASTER_REALM_URI,
    Topics = [
        ?BONDY_EXPORT_STARTED,
        ?BONDY_EXPORT_FINISHED,
        ?BONDY_EXPORT_FAILED,
        ?BONDY_EXPORT_IMPORT_STARTED,
        ?BONDY_EXPORT_IMPORT_FINISHED,
        ?BONDY_EXPORT_IMPORT_FAILED
    ],
    Ref = bondy_ref:new(internal, self(), bondy_session_id:new()),
    Subs = [
        {Topic,
            element(
                2, {ok, _} = bondy_broker:subscribe(Master, #{}, Topic, Ref)
            )}
     || Topic <- Topics
    ],
    try
        Missing = filename:join(Priv, "no_such_dir"),
        {ok, #{filename := Failed}} = bondy_export:export(#{path => Missing}),
        ok = wait_idle(100),
        {ok, #{filename := File}} = bondy_export:export(#{path => Priv}),
        ok = wait_idle(100),
        {ok, #{filename := File}} = bondy_export:import(#{filename => File}),
        ok = wait_idle(100),
        Absent = <<"/no/such/dir/import.bondy">>,
        {ok, #{filename := Absent}} = bondy_export:import(#{filename => Absent}),
        ok = wait_idle(100),
        Expected = #{
            ?BONDY_EXPORT_FAILED => Failed,
            ?BONDY_EXPORT_STARTED => File,
            ?BONDY_EXPORT_FINISHED => File,
            ?BONDY_EXPORT_IMPORT_STARTED => File,
            ?BONDY_EXPORT_IMPORT_FINISHED => File,
            ?BONDY_EXPORT_IMPORT_FAILED => Absent
        },
        Received = maps:from_list([
            receive
                {?BONDY_REQ, _, Master, #event{subscription_id = SubId} = E} ->
                    {Topic, E#event.args}
            after 5000 -> error({no_event, Topic})
            end
         || {Topic, SubId} <- Subs
        ]),
        ?assertEqual(maps:map(fun(_, P) -> [P] end, Expected), Received),
        {_, FinishedSub} = lists:keyfind(?BONDY_EXPORT_FINISHED, 1, Subs),
        Wire = bondy_wamp_encoding:encode(
            bondy_wamp_message:event(
                FinishedSub, 1, #{}, maps:get(?BONDY_EXPORT_FINISHED, Received)
            ),
            json
        ),
        %% The text itself: a JSON string, not an array of integers.
        ?assertNotEqual(
            nomatch,
            binary:match(iolist_to_binary(Wire), <<$", File/binary, $">>)
        )
    after
        _ = [bondy_broker:unsubscribe(SubId, Master) || {_, SubId} <- Subs]
    end.
