#!/usr/bin/env escript
%% -*- erlang -*-
%%! -hidden
%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================
%%
%% Converts a Bondy export file into a backup file that 1.0.0-rc.65 restores.
%%
%%     export_to_legacy.escript convert --release LIBDIR [--allow-skips] IN OUT
%%     export_to_legacy.escript check   --release LIBDIR IN
%%
%% IN is a file written by `bondy.export.create' on 1.2.x or 1.3.x (header
%% `format => bondy_db_export', `vsn => <<"2.0.0">>'). OUT is a `disk_log' file
%% in the rc.65 `bondy_backup' format, for `bondy.backup.restore' on one node of
%% a new rc.65 cluster. `check' reads IN and prints the report; nothing is
%% written.
%%
%% LIBDIR is the `lib' directory of the release that wrote IN. Keys are decoded
%% with that release's own modules, so the codec exists once. Only its `bondy_*'
%% applications are added to the code path. Run this script with an `escript'
%% whose OTP can load that release's beams.
%%
%% THE REPORT has two classes:
%%
%%   dropped  data rc.65 has no place for, or that is deliberately not carried:
%%            tickets, access tokens, expired refresh tokens, legacy refresh
%%            pointers, interfaces, MCP documents and pins, the master realm,
%%            a realm's `rate_limit', grants with no permissions, and the
%%            membership facts once joined. Reported; never an error.
%%   skipped  data rc.65 could hold that this script has a named reason not
%%            to convert: an unknown table, a realm with keys encrypted at
%%            rest, a realm record of another size. The exit status is 1 when
%%            anything is skipped, unless --allow-skips.
%%
%% An entry of a known table whose value has a shape this script does not
%% know is neither: the script crashes, and no OUT is written.
%%
%% OUT is written as `OUT.partial', readable by its owner only (it holds
%% private keys, password hashes and refresh tokens), and renamed to OUT when
%% the conversion is complete. A failed run removes it.
%%
%% THE RECORDS: each is `{{{Prefix, Sub}, Key}, {object, Clock}}', the dvvset
%% `{[{Actor, 1, [{Value, {0, 0, 0}}]}], []}' in the shape plum_db's
%% `plum_db_object:modify/4' builds. rc.65 restores each with `plum_db:merge/2'.
%% The timestamp is the earliest there is on purpose. A fresh rc.65 node
%% writes its master realm, and the realms and users of its configuration,
%% before the restore; the restored value is then a concurrent sibling, and
%% rc.65 reads siblings last-writer-wins by that timestamp. With the
%% conversion time instead, converting after the node booted replaced the
%% node's master realm with the exported one, keys and all (measured on an
%% rc.65 node). With `{0, 0, 0}' what the node holds wins, as declarative
%% configuration does on 1.2 and 1.3, in whatever order the steps run.
%%
%% Every record carries the same clock, so rc.65 merges nothing from a second
%% converted file for a key it already restored (measured: 0 of 23). Restore a
%% re-converted file on a fresh node.
%%
%% ACTION REQUIRED: a realm 1.3 never signed anything for has no keys (1.3
%% mints them on first use). rc.65 mints them only in `bondy_realm:public_keys/1'
%% and `private_keys/1', not on the token and ticket path, which fails with
%% `function_clause' until then (measured). The report lists such realms with
%% the call that mints their keys on the rc.65 node.
%%
%% REFRESH TOKENS: a 1.3 refresh token string carries its cell key,
%% `bondy:rtoken:1:<Id>.<base64(term_to_binary(CellKey))>'. rc.65 parses the
%% same scheme and reads the decoded key as an opaque plum_db key
%% (`bondy_oauth_token:find_in_set/2'). So each live refresh token is written
%% as an rc.65 token set holding that one token, under its 1.3 cell key in
%% `{bondy_oauth_token, AuthRealm}', and the string the client holds refreshes
%% on rc.65. What that costs, all in rc.65's `do_refresh/2' and
%% `do_revoke/2', which write their result under `store_key(AuthId)' and never
%% under the key they read:
%%
%%   - a converted token stays usable after it is used, and survives its own
%%     revocation and the per-user `revoke_all/2', until it expires; deleting
%%     the user or revoking the whole realm ends it;
%%   - each refresh of a converted token replaces the user's `store_key' set,
%%     so a user with N converted tokens keeps one session through refresh,
%%     and up to N - 1 clients log in again at their second refresh. The
%%     report counts them.
%%
%% A 1.3 `legacy:' pointer resolves a bare pre-1.2 string; rc.65's refresh
%% path only accepts strings it can parse, so these are dropped and counted.
%%
%% EXIT STATUS: 0 converted (or checked) with nothing skipped, or skips allowed;
%% 1 something was skipped; 2 usage, unreadable input, a refused header or a
%% failed write; 127 (escript's own) the script crashed on an entry it does not
%% know. OUT exists only after status 0 or 1.

-mode(compile).

-define(EXPORT_FORMAT, bondy_db_export).
-define(EXPORT_VSN, <<"2.0.0">>).
-define(LEGACY_VSN, <<"1.2.0">>).
-define(ACTOR, '$bondy_export_to_legacy').
-define(MEMBER_FWD, <<"f">>).
-define(MEMBER_REV, <<"r">>).
-define(ENC_TAG, '$bondy_enc').
-define(MASTER_REALM, <<"com.leapsight.bondy">>).
-define(EXIT_SKIPPED, 1).
-define(EXIT_ERROR, 2).

%% The release functions the conversion calls. Checked before reading.
-define(REQUIRED, [
    {bondy_oplog_index_key, decode_tuple, 1},
    {bondy_rbac, decode_key, 1},
    {bondy_rbac_source, decode_key, 1},
    {bondy_realm, keys_value_to_entries, 1}
]).

%% =============================================================================
%% MAIN
%% =============================================================================

main(Args) ->
    try
        run(parse_args(Args))
    catch
        throw:{usage, Msg} ->
            io:format(standard_error, "error: ~ts~n~n", [Msg]),
            usage(),
            halt(?EXIT_ERROR);
        throw:{fatal, Fmt, FmtArgs} ->
            io:format(standard_error, "error: " ++ Fmt ++ "~n", FmtArgs),
            halt(?EXIT_ERROR)
    end.

usage() ->
    io:format(
        standard_error,
        "usage: export_to_legacy.escript convert --release LIBDIR "
        "[--allow-skips] IN OUT~n"
        "       export_to_legacy.escript check --release LIBDIR IN~n",
        []
    ).

parse_args([Cmd | Rest]) when Cmd == "convert"; Cmd == "check" ->
    Opts = parse_opts(Rest, #{cmd => list_to_atom(Cmd), allow_skips => false}),
    maps:is_key(release, Opts) orelse throw({usage, "--release is required"}),
    case {Cmd, maps:get(files, Opts, [])} of
        {"convert", [In, Out]} -> Opts#{in => In, out => Out};
        {"check", [In]} -> Opts#{in => In};
        _ -> throw({usage, "wrong number of files"})
    end;
parse_args(_) ->
    throw({usage, "unknown command"}).

parse_opts([], Opts) ->
    Opts#{files => lists:reverse(maps:get(files, Opts, []))};
parse_opts(["--release", Dir | T], Opts) ->
    parse_opts(T, Opts#{release => Dir});
parse_opts(["--allow-skips" | T], Opts) ->
    parse_opts(T, Opts#{allow_skips => true});
parse_opts(["--" ++ _ = Flag | _], _) ->
    throw({usage, "unknown option " ++ Flag});
parse_opts([File | T], Opts) ->
    parse_opts(T, Opts#{files => [File | maps:get(files, Opts, [])]}).

run(#{release := LibDir, in := In} = Opts) ->
    Out = maps:get(out, Opts, undefined),
    ok = check_output_free(Out),
    ok = load_release(LibDir),
    %% One clock for both passes, so the report counts the tokens pass 2
    %% writes.
    Now = erlang:system_time(second),
    Index = index(In, Now),
    Report = convert(In, Out, Index, Now),
    ok = print_report(Report),
    halt(exit_status(Report, Opts)).

exit_status(#{skipped := S}, #{allow_skips := false}) when map_size(S) > 0 ->
    ?EXIT_SKIPPED;
exit_status(_, _) ->
    0.

%% =============================================================================
%% RELEASE CODE PATH
%% =============================================================================

load_release(LibDir) ->
    filelib:is_dir(LibDir) orelse
        throw({fatal, "~ts is not a directory", [LibDir]}),
    Ebins = filelib:wildcard(filename:join([LibDir, "bondy_*", "ebin"])),
    Ebins =/= [] orelse
        throw({fatal, "no bondy_* application under ~ts", [LibDir]}),
    ok = code:add_pathsa(Ebins),
    lists:foreach(fun check_exported/1, ?REQUIRED).

check_exported({M, F, A}) ->
    case code:ensure_loaded(M) of
        {module, M} ->
            erlang:function_exported(M, F, A) orelse
                throw(
                    {fatal, "~p:~p/~p is not exported by the release", [
                        M, F, A
                    ]}
                ),
            ok;
        {error, Reason} ->
            throw({fatal, "cannot load ~p from the release: ~p", [M, Reason]})
    end.

%% =============================================================================
%% READING THE EXPORT
%% =============================================================================

%% Folds `Fun' over every entry of the export, after checking its header.
fold_export(File, Fun, Acc0) ->
    Name = {?MODULE, make_ref()},
    Log =
        case disk_log:open([{name, Name}, {file, File}, {mode, read_only}]) of
            {ok, L} ->
                L;
            {repaired, L, {recovered, _}, {badbytes, _}} ->
                L;
            {error, Reason} ->
                throw({fatal, "cannot open ~ts: ~p", [File, Reason]})
        end,
    try
        fold_chunks(disk_log:chunk(Log, start), head, Log, Fun, Acc0)
    after
        _ = disk_log:close(Log)
    end.

fold_chunks(eof, head, _, _, _) ->
    throw({fatal, "the export file holds no header", []});
fold_chunks(eof, body, _, _, Acc) ->
    Acc;
fold_chunks({error, Reason}, _, _, _, _) ->
    throw({fatal, "cannot read the export file: ~p", [Reason]});
fold_chunks({Cont, Terms, BadBytes}, Mode, Log, Fun, Acc) ->
    throw_bad_bytes(BadBytes),
    fold_chunks({Cont, Terms}, Mode, Log, Fun, Acc);
fold_chunks({Cont, [Head | Terms]}, head, Log, Fun, Acc) ->
    ok = check_header(Head),
    fold_chunks({Cont, Terms}, body, Log, Fun, Acc);
fold_chunks({Cont, Terms}, body, Log, Fun, Acc0) ->
    Acc = lists:foldl(Fun, Acc0, Terms),
    fold_chunks(disk_log:chunk(Log, Cont), body, Log, Fun, Acc).

%% A conversion that silently loses the bytes `disk_log' could not read is
%% not a rollback; the operator takes a new export instead.
throw_bad_bytes(0) ->
    ok;
throw_bad_bytes(N) ->
    throw({fatal, "the export file has ~b unreadable bytes", [N]}).

check_header(#{format := ?EXPORT_FORMAT, vsn := ?EXPORT_VSN}) ->
    ok;
check_header(H) ->
    throw(
        {fatal, "not a ~p ~ts export file; header: ~0tp", [
            ?EXPORT_FORMAT, ?EXPORT_VSN, H
        ]}
    ).

%% Pass 1: what pass 2 joins into the records it writes. Forward membership
%% facts that are live (`true'), as `#{{Realm, User} => [Group]}', and the
%% `bondy_realm_keys' cells, as `#{Uri => [{Kid, Bundle}]}'. It also counts
%% the live refresh tokens per user, for the report. Every other entry is
%% left to pass 2, which classifies each one.
index(File, Now) ->
    fold_export(
        File,
        fun
            ({entry, security_group_members, Realm, Key, true}, Acc) ->
                case member_key(Key) of
                    {fwd, User, Group} -> add_member(Realm, User, Group, Acc);
                    rev -> Acc
                end;
            ({entry, bondy_realm_keys, <<>>, Uri, Value}, #{keys := K} = Acc) ->
                Entries = bondy_realm:keys_value_to_entries(Value),
                Acc#{keys => K#{Uri => Entries}};
            (
                {entry, bondy_oauth_token, Realm, _,
                    #{type := bondy_oauth_token, token_type := refresh} = T},
                #{tokens := Ts} = Acc
            ) ->
                case live_refresh_token(T, Now) of
                    true ->
                        UserKey = {Realm, maps:get(authid, T)},
                        Acc#{tokens => bump(UserKey, Ts)};
                    false ->
                        Acc
                end;
            (_, Acc) ->
                Acc
        end,
        #{members => #{}, keys => #{}, tokens => #{}}
    ).

live_refresh_token(#{issued_at := IssuedAt, refresh_expires_in := Exp}, Now) ->
    IssuedAt + Exp > Now.

add_member(Realm, User, Group, #{members := M} = Acc) ->
    Acc#{
        members => maps:update_with(
            {Realm, User}, fun(Gs) -> [Group | Gs] end, [Group], M
        )
    }.

%% Each membership fact is two cells, `[f, User, Group]' and its mirror
%% `[r, Group, User]' (`bondy_rbac_user:mkey_fwd/2' and `mkey_rev/2'). The
%% forward cell carries the fact; any other key shape crashes the run.
member_key(Key) ->
    case bondy_oplog_index_key:decode_tuple(Key) of
        [?MEMBER_FWD, User, Group] -> {fwd, User, Group};
        [?MEMBER_REV, _Group, _User] -> rev
    end.

%% =============================================================================
%% CONVERSION
%% =============================================================================

%% Pass 2. With `Out =:= undefined' (check) nothing is written.
convert(In, undefined, Index, Now) ->
    Acc = fold_export(
        In, fun convert_term/2, convert_acc(undefined, Index, Now)
    ),
    maps:without([log, buf], flush(Acc));
convert(In, Out, Index, Now) ->
    Partial = partial(Out),
    Log = open_output(Partial),
    try
        Acc0 = convert_acc(Log, Index, Now),
        Acc = flush(fold_export(In, fun convert_term/2, Acc0)),
        ok = close_output(Partial, Log),
        case file:rename(Partial, Out) of
            ok -> ok;
            {error, Reason} -> fatal_write(Out, Reason)
        end,
        maps:without([log, buf], Acc)
    after
        remove_partial(Partial, Log)
    end.

convert_acc(Log, Index, Now) ->
    #{
        index => Index,
        now => Now,
        log => Log,
        buf => [],
        read => 0,
        written => #{},
        dropped => #{},
        skipped => #{},
        keyless => []
    }.

partial(Out) ->
    Out ++ ".partial".

%% Before pass 1, so a refusal costs no read. A leftover `OUT.partial' is a
%% run that was killed, or one still running.
check_output_free(undefined) ->
    ok;
check_output_free(Out) ->
    lists:foreach(
        fun(F) ->
            filelib:is_file(F) andalso
                throw({fatal, "~ts exists; refusing to overwrite it", [F]})
        end,
        [Out, partial(Out)]
    ).

fatal_write(File, Reason) ->
    throw({fatal, "cannot write ~ts: ~p", [File, Reason]}).

open_output(Partial) ->
    Opts = [
        {name, {?MODULE, out}},
        {file, Partial},
        {type, halt},
        {size, infinity},
        {head, #{
            format => dvvset_log,
            mod => bondy_backup,
            mod_vsn => 0,
            node => node(),
            timestamp => erlang:system_time(second),
            vsn => ?LEGACY_VSN
        }}
    ],
    Log =
        case disk_log:open(Opts) of
            {ok, L} -> L;
            {error, Reason} -> fatal_write(Partial, Reason)
        end,
    %% `disk_log' creates the file with the umask's mode and writes the header
    %% at once; no record is written before the mode is narrowed.
    case file:change_mode(Partial, 8#600) of
        ok ->
            Log;
        {error, ModeReason} ->
            ok = disk_log:close(Log),
            ok = file:delete(Partial),
            fatal_write(Partial, ModeReason)
    end.

close_output(Partial, Log) ->
    case disk_log:close(Log) of
        ok -> ok;
        {error, Reason} -> fatal_write(Partial, Reason)
    end.

%% Runs on every exit from pass 2. After a successful rename the log is
%% closed and the partial file gone; otherwise both are cleaned up here.
remove_partial(Partial, Log) ->
    case disk_log:close(Log) of
        ok -> ok;
        {error, no_such_log} -> ok
    end,
    case file:delete(Partial) of
        ok -> ok;
        {error, enoent} -> ok
    end.

%% No `try': an entry of a known table in a shape `entry/5' does not know is
%% a gap in this script, and crashing beats converting around it.
convert_term({entry, Table, Band, Key, Value}, Acc0) ->
    Acc = Acc0#{read => maps:get(read, Acc0) + 1},
    case entry(Table, Band, Key, Value, Acc) of
        {write, Prefix, LKey, LValue} ->
            emit(Table, Prefix, LKey, LValue, Acc);
        {write, Prefix, LKey, LValue, Notes} ->
            lists:foldl(
                fun note/2, emit(Table, Prefix, LKey, LValue, Acc), Notes
            );
        {drop, Reason} ->
            count(dropped, Reason, Acc);
        {skip, Reason} ->
            count(skipped, Reason, Acc)
    end;
convert_term(Other, _) ->
    throw(
        {fatal, "the export holds a term that is not an entry: ~0tP", [
            Other, 10
        ]}
    ).

note({dropped, Reason}, Acc) ->
    count(dropped, Reason, Acc);
note({keyless, Uri}, #{keyless := L} = Acc) ->
    Acc#{keyless => [Uri | L]}.

%% One export entry → `{write, Prefix, Key, Value}' (optionally with a list of
%% notes, `{dropped, Reason}' or `{keyless, Uri}'), `{drop, Reason}' or
%% `{skip, Reason}'.
entry(bondy_realm, <<>>, ?MASTER_REALM, _, _) ->
    %% rc.65 creates its own at boot, and that one wins (see THE RECORDS).
    {drop, master_realm_kept_by_rc65};
entry(bondy_realm, <<>>, Uri, Value, #{index := #{keys := Keys}}) ->
    realm(Uri, Value, maps:get(Uri, Keys, []));
entry(bondy_realm_keys, <<>>, _, _, _) ->
    %% Joined into the realm record (pass 1); not a record of its own.
    {drop, realm_keys_joined};
entry(security_users, Realm, Key, #{type := alias} = Alias, _) ->
    {write, {security_users, Realm}, Key, Alias};
entry(security_users, Realm, Key, #{type := user} = User, Acc) ->
    #{index := #{members := Members}} = Acc,
    Groups = lists:usort(maps:get({Realm, Key}, Members, [])),
    {write, {security_users, Realm}, Key, User#{groups => Groups}};
entry(security_groups, Realm, Name, #{type := group} = Group, _) ->
    {write, {security_groups, Realm}, Name, Group};
entry(security_group_members, _, Key, Live, _) when is_boolean(Live) ->
    case {member_key(Key), Live} of
        {{fwd, _, _}, true} -> {drop, membership_fact_joined};
        {{fwd, _, _}, false} -> {drop, membership_fact_retracted};
        {rev, _} -> {drop, membership_mirror}
    end;
entry(Table, Realm, Key, #{permissions := Perms}, _) when
    Table == security_user_grants; Table == security_group_grants
->
    case Perms of
        [] -> {drop, empty_grant};
        [_ | _] -> {write, {Table, Realm}, bondy_rbac:decode_key(Key), Perms}
    end;
entry(security_sources, Realm, Key, #{type := source} = Source, _) ->
    {write, {security_sources, Realm}, bondy_rbac_source:decode_key(Key),
        Source};
entry(api_gateway, <<>>, Id, Spec, _) when is_map(Spec) ->
    {write, {api_gateway, api_specs}, Id, Spec};
entry(bondy_bridge_relay, <<>>, Name, Bridge, _) when is_map(Bridge) ->
    {write, {bondy_bridge_relay, all}, Name, Bridge};
entry(retained_messages, Realm, Topic, Msg, _) when
    element(1, Msg) == bondy_retained_message
->
    {write, {retained_messages, Realm}, Topic, Msg};
entry(bondy_oauth_token, Realm, Key, #{type := bondy_oauth_token} = T, Acc) ->
    refresh_token(Realm, Key, T, maps:get(now, Acc));
entry(bondy_oauth_token, _, _, #{type := legacy_refresh_pointer}, _) ->
    {drop, legacy_refresh_pointer};
entry(bondy_ticket, _, _, _, _) ->
    {drop, {not_converted, bondy_ticket}};
entry(Table, _, _, _, _) when
    Table == bondy_interface; Table == mcp_gateway; Table == mcp_upstream
->
    {drop, {no_legacy_counterpart, Table}};
entry(Table, _, _, _, _) ->
    {skip, {unexpected, Table}}.

%% See REFRESH TOKENS. The set is rc.65's `bondy_oauth_token_set' holding one
%% token; `token_version' is a 1.3 field rc.65 never wrote.
refresh_token(Realm, Key, #{token_type := access}, _) when
    is_binary(Realm), is_binary(Key)
->
    {drop, access_token};
refresh_token(Realm, Key, #{token_type := refresh} = T0, Now) when
    is_binary(Realm), is_binary(Key)
->
    case live_refresh_token(T0, Now) of
        false ->
            {drop, refresh_token_expired};
        true ->
            T = maps:remove(token_version, T0),
            #{id := Id, authscope := Scope} = T,
            Set = #{
                type => bondy_oauth_token_set,
                data => #{Scope => T},
                index => #{Id => Scope},
                size => 1
            },
            {write, {bondy_oauth_token, Realm}, Key, Set}
    end.

%% The rc.65 `#realm{}' is today's record without its trailing `rate_limit'
%% field, with the key maps inside the record. A 1.3 record holds no keys
%% (they live in `bondy_realm_keys'); a record written before that split may
%% still hold its own, and is kept as is when the keys cell is empty, as
%% `bondy_realm:merge_keys/2' does.
realm(Uri, Rec, KeyEntries) when is_tuple(Rec), element(1, Rec) == realm ->
    case tuple_size(Rec) of
        16 ->
            Drops =
                case element(16, Rec) of
                    undefined -> [];
                    #{} -> [{dropped, {realm_field_dropped, rate_limit}}]
                end,
            realm_keys(Uri, erlang:delete_element(16, Rec), KeyEntries, Drops);
        15 ->
            realm_keys(Uri, Rec, KeyEntries, []);
        N ->
            {skip, {realm_record_size, N}}
    end;
realm(_, _, _) ->
    {skip, realm_not_a_record}.

%% A realm is keyless when it ends up with no signing key, whatever else its
%% keys cell holds: 1.3 mints encryption keys on their own
%% (`bondy_realm:get_random_encryption_key/1', from the MCP gateway), and
%% rc.65 signs with the private keys only.
realm_keys(Uri, Rec0, Entries, Notes) ->
    case lists:any(fun is_encrypted_bundle/1, Entries) of
        true ->
            {skip, realm_keys_encrypted};
        false ->
            Rec = join_keys(Rec0, Entries),
            %% rc.65 field 12 is private_keys.
            Keyless = [{keyless, Uri} || map_size(element(12, Rec)) =:= 0],
            {write, {bondy_realm, Uri}, Uri, Rec, Keyless ++ Notes}
    end.

join_keys(Rec, []) ->
    Rec;
join_keys(Rec, Entries) ->
    {Priv, Pub, Enc} = lists:foldl(fun key_entry/2, {#{}, #{}, #{}}, Entries),
    %% rc.65 field positions (element 1 is the tag `realm'):
    %% 12 private_keys, 13 public_keys, 14 encryption_keys.
    setelement(14, setelement(13, setelement(12, Rec, Priv), Pub), Enc).

key_entry({Kid, #{encryption := E}}, {P, Pu, Enc}) ->
    {P, Pu, Enc#{Kid => E}};
key_entry({Kid, #{public := Pub} = B}, {P, Pu, Enc}) ->
    P1 =
        case maps:get(private, B, undefined) of
            undefined -> P;
            Priv -> P#{Kid => Priv}
        end,
    {P1, Pu#{Kid => Pub}, Enc}.

%% The sensitive fields of a bundle (`bondy_realm' `?SENSITIVE_KEY_FIELDS').
%% Each is absent or `undefined', a plaintext `jose_jwk' record, or sealed by
%% the node's keyring (`bondy_realm:encrypt_field/4'); any other value crashes.
is_encrypted_bundle({_Kid, Bundle}) ->
    lists:any(
        fun(Field) -> is_sealed(maps:get(Field, Bundle, undefined)) end,
        [private, encryption]
    ).

is_sealed({?ENC_TAG, _}) -> true;
is_sealed(undefined) -> false;
is_sealed(Jwk) when element(1, Jwk) =:= jose_jwk -> false.

%% =============================================================================
%% WRITING
%% =============================================================================

emit(Table, Prefix, Key, Value, #{buf := Buf} = Acc) ->
    Object = {object, {[{?ACTOR, 1, [{Value, {0, 0, 0}}]}], []}},
    Acc1 = Acc#{
        buf => [{{Prefix, Key}, Object} | Buf],
        written => bump(Table, maps:get(written, Acc))
    },
    case length(Buf) >= 499 of
        true -> flush(Acc1);
        false -> Acc1
    end.

flush(#{log := undefined} = Acc) ->
    Acc#{buf => []};
flush(#{buf := Buf, log := Log} = Acc) ->
    case disk_log:log_terms(Log, lists:reverse(Buf)) of
        ok ->
            Acc#{buf => []};
        {error, Reason} ->
            throw({fatal, "cannot write the output: ~p", [Reason]})
    end.

count(Class, Reason, Acc) ->
    Acc#{Class => bump(Reason, maps:get(Class, Acc))}.

bump(K, M) ->
    maps:update_with(K, fun(N) -> N + 1 end, 1, M).

%% =============================================================================
%% REPORT
%% =============================================================================

print_report(#{read := Read, written := W, dropped := D, skipped := S} = R) ->
    io:format("read      ~b entries~n", [Read]),
    io:format("written   ~b records~n", [lists:sum(maps:values(W))]),
    section("written", W),
    section("dropped", D),
    section("skipped", S),
    shared_tokens(maps:get(tokens, maps:get(index, R))),
    keyless(lists:sort(maps:get(keyless, R))).

%% See REFRESH TOKENS: per user, one converted token keeps its session through
%% refresh; the others' clients log in again at their second refresh.
shared_tokens(PerUser) ->
    Multi = [N || N <- maps:values(PerUser), N > 1],
    case Multi of
        [] ->
            ok;
        [_ | _] ->
            io:format(
                "refresh tokens: ~b users hold more than one. rc.65 keeps one "
                "session per user through refresh; up to ~b clients log in "
                "again at their second refresh.~n",
                [length(Multi), lists:sum(Multi) - length(Multi)]
            )
    end.

keyless([]) ->
    ok;
keyless(Uris) ->
    io:format(
        "action required: these realms have no keys. After the restore, run "
        "on the rc.65 node, for each:~n"
        "  bin/bondy eval 'bondy_realm:public_keys(<<\"URI\">>).'~n",
        []
    ),
    [io:format("  ~ts~n", [U]) || U <- Uris],
    ok.

section(_, M) when map_size(M) == 0 ->
    ok;
section(Name, M) ->
    io:format("~ts:~n", [Name]),
    [
        io:format("  ~-40ts ~b~n", [io_lib:format("~0tp", [K]), N])
     || {K, N} <- lists:sort(maps:to_list(M))
    ],
    ok.
