%% =============================================================================
%% SPDX-FileCopyrightText: 2023 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_pagination_test).

-include_lib("eunit/include/eunit.hrl").

-define(FP, <<"fp-v1">>).

new_cursor_accessors_test() ->
    C = bondy_pagination:new_cursor(?FP, {3, <<"k">>}),
    ?assertEqual(?FP, bondy_pagination:fingerprint(C)),
    ?assertEqual({3, <<"k">>}, bondy_pagination:payload(C)).

result_final_page_test() ->
    R = bondy_pagination:result([a, b, c], undefined),
    ?assertEqual(
        #{values => [a, b, c], next => undefined, has_more => false},
        R
    ).

result_more_pages_test() ->
    C = bondy_pagination:new_cursor(?FP, next_pos),
    R = bondy_pagination:result([a, b], C),
    ?assertMatch(#{values := [a, b], has_more := true}, R),
    ?assertEqual(C, maps:get(next, R)).

codec_roundtrip_test() ->
    C = bondy_pagination:new_cursor(?FP, {7, <<"key/with/slashes">>}),
    Bin = bondy_pagination:encode_cursor(C),
    ?assert(is_binary(Bin)),
    ?assertEqual({ok, C}, bondy_pagination:decode_cursor(?FP, Bin)).

decode_foreign_fingerprint_is_stale_test() ->
    C = bondy_pagination:new_cursor(?FP, payload),
    Bin = bondy_pagination:encode_cursor(C),
    ?assertEqual(
        {error, stale},
        bondy_pagination:decode_cursor(<<"other-fp">>, Bin)
    ).

decode_garbage_is_malformed_test() ->
    ?assertEqual(
        {error, malformed},
        bondy_pagination:decode_cursor(?FP, <<"not-a-cursor">>)
    ),
    Url = #{mode => urlsafe, padding => false},
    Bin = base64:encode(term_to_binary({some, other, term}), Url),
    ?assertEqual(
        {error, malformed},
        bondy_pagination:decode_cursor(?FP, Bin)
    ),
    [
        ?assertEqual(
            {error, malformed}, bondy_pagination:decode_cursor(?FP, Garbage)
        )
     || Garbage <- [
            %% Outside the base64url alphabet.
            <<"!!!!">>,
            <<"a+b/">>,
            %% Padding, which `encode_cursor/1` never emits.
            <<"QQ==">>,
            %% A length of 4k + 1, which no byte string encodes to.
            <<"A">>,
            <<"AAAAA">>,
            %% base64url that is not an external term.
            base64:encode(<<1, 2, 3>>, Url)
        ]
    ].

%% An earlier release minted cursors in the standard, padded alphabet. Such a
%% cursor is `malformed` when it holds `+`, `/` or `=`. The client then
%% restarts from the first page. A cursor that holds none of them is the same
%% text in both alphabets. It decodes to the same cursor, never to another.
decode_standard_alphabet_cursor_test() ->
    Results = [
        {
            binary:match(Old, [<<"+">>, <<"/">>, <<"=">>]),
            bondy_pagination:decode_cursor(?FP, Old),
            C
        }
     || N <- lists:seq(1, 64),
        C <- [bondy_pagination:new_cursor(?FP, binary:copy(<<"k">>, N))],
        Old <- [base64:encode(term_to_binary(C))]
    ],
    [
        case Match of
            nomatch -> ?assertEqual({ok, C}, Got);
            {_, _} -> ?assertEqual({error, malformed}, Got)
        end
     || {Match, Got, C} <- Results
    ],
    ?assert(lists:any(fun({M, _, _}) -> M =/= nomatch end, Results)).

to_external_final_page_omits_cursor_test() ->
    R = bondy_pagination:result([<<"a">>, <<"b">>], undefined),
    Ext = bondy_pagination:to_external(R),
    ?assertEqual(
        #{<<"values">> => [<<"a">>, <<"b">>], <<"has_more">> => false},
        Ext
    ),
    ?assertNot(maps:is_key(<<"cursor">>, Ext)).

to_external_more_pages_encodes_cursor_test() ->
    C = bondy_pagination:new_cursor(?FP, {1, <<"k">>}),
    R = bondy_pagination:result([<<"a">>], C),
    Ext = bondy_pagination:to_external(R),
    ?assertEqual(true, maps:get(<<"has_more">>, Ext)),
    Wire = maps:get(<<"cursor">>, Ext),
    ?assert(is_binary(Wire)),
    %% The externalised cursor is exactly the wire binary and round-trips.
    ?assertEqual({ok, C}, bondy_pagination:decode_cursor(?FP, Wire)).

%% The external page must be composed only of encoder-portable scalars so it
%% survives JSON/CBOR/MessagePack: binary keys, and values that are binaries,
%% numbers, booleans, or lists/maps thereof.
to_external_is_encoder_portable_test() ->
    C = bondy_pagination:new_cursor(?FP, {2, <<"k">>}),
    R = bondy_pagination:result(
        [#{<<"id">> => 1}, #{<<"id">> => 2}], C
    ),
    Ext = bondy_pagination:to_external(R),
    ?assert(is_portable(Ext)).

%% =============================================================================
%% keyset/4
%% =============================================================================

keyset_empty_collection_is_one_final_page_test() ->
    ?assertEqual(
        {ok, #{values => [], next => undefined, has_more => false}},
        bondy_pagination:keyset(?FP, [], 10, undefined)
    ).

%% The size of the collection is an exact multiple of the limit. The page with
%% the last entries says that no page follows, so no empty page comes after.
keyset_exact_multiple_ends_on_the_last_full_page_test() ->
    Entries = [{K, K * 10} || K <- [4, 2, 3, 1]],
    {ok, P1} = bondy_pagination:keyset(?FP, Entries, 2, undefined),
    ?assertMatch(#{values := [10, 20], has_more := true}, P1),
    {ok, P2} = bondy_pagination:keyset(?FP, Entries, 2, maps:get(next, P1)),
    ?assertEqual(
        #{values => [30, 40], next => undefined, has_more => false}, P2
    ).

%% The cursor names a key, not a position. Between the two pages, the case
%% deletes that key and an entry before it, and adds an entry after it. The
%% walk skips and repeats nothing after the cursor.
keyset_resumes_after_a_deleted_key_test() ->
    Before = [{<<"a">>, 1}, {<<"b">>, 2}, {<<"c">>, 3}, {<<"d">>, 4}],
    {ok, P1} = bondy_pagination:keyset(?FP, Before, 2, undefined),
    ?assertMatch(#{values := [1, 2]}, P1),
    After = [{<<"c">>, 3}, {<<"d">>, 4}, {<<"bb">>, 22}],
    {ok, P2} = bondy_pagination:keyset(?FP, After, 2, maps:get(next, P1)),
    ?assertMatch(#{values := [22, 3], has_more := true}, P2),
    {ok, P3} = bondy_pagination:keyset(?FP, After, 2, maps:get(next, P2)),
    ?assertMatch(#{values := [4], has_more := false}, P3).

keyset_limit_beyond_the_collection_is_one_page_test() ->
    ?assertMatch(
        {ok, #{values := [a, b], has_more := false}},
        bondy_pagination:keyset(?FP, [{2, b}, {1, a}], 1000, undefined)
    ).

keyset_cursor_wire_round_trip_test() ->
    Entries = [
        {<<"k", (integer_to_binary(N))/binary>>, N}
     || N <- lists:seq(1, 5)
    ],
    {ok, #{next := Next}} = bondy_pagination:keyset(?FP, Entries, 2, undefined),
    Wire = bondy_pagination:encode_cursor(Next),
    {ok, Decoded} = bondy_pagination:decode_cursor(?FP, Wire),
    ?assertMatch(
        {ok, #{values := [3, 4]}},
        bondy_pagination:keyset(?FP, Entries, 2, Decoded)
    ).

%% A cursor is wire input. A cursor of another source is `stale`. A cursor
%% under this fingerprint, with a payload that `keyset/4` does not mint, is
%% `malformed`. Neither cursor raises.
keyset_refused_cursors_test() ->
    Entries = [{1, a}, {2, b}],
    ?assertEqual(
        {error, stale},
        bondy_pagination:keyset(
            ?FP, Entries, 1, bondy_pagination:new_cursor(<<"other">>, {key, 1})
        )
    ),
    [
        ?assertEqual(
            {error, malformed},
            bondy_pagination:keyset(
                ?FP, Entries, 1, bondy_pagination:new_cursor(?FP, Payload)
            )
        )
     || Payload <- [key, {key}, {pos, 1}, #{key => 1}, [key, 1], {key, 1, 2}]
    ].

%% Two entries under one key cannot be paged: a boundary between them would
%% skip the second. `1` and `1.0` are one key, as the resume comparison reads
%% them.
keyset_duplicate_key_raises_test() ->
    ?assertError(
        {duplicate_key, <<"a">>},
        bondy_pagination:keyset(?FP, [{<<"a">>, 1}, {<<"a">>, 2}], 5, undefined)
    ),
    ?assertError(
        {duplicate_key, _},
        bondy_pagination:keyset(?FP, [{1, x}, {1.0, y}], 5, undefined)
    ).

%% Entries that share a natural key get distinct keys. So a walk at any limit
%% visits every entry once. Only equal values share an ordinal sequence.
numbered_tells_equal_keys_apart_test() ->
    Entries = [{b, x}, {a, 1}, {b, x}, {a, 2}, {c, y}],
    Numbered = bondy_pagination:numbered(fun id/1, Entries),
    Keys = [K || {K, _} <- Numbered],
    ?assertEqual(length(Keys), length(lists:usort(Keys))),
    %% The two equal `{b, x}` entries share a hash and take ordinals 1 and 2.
    %% The two `a` entries differ in value, so each starts its own sequence.
    [{b, H, 1}, {b, H, 2}] = [K || {{b, _, _} = K, _} <- Numbered],
    ?assertEqual([1, 1], [N || {{a, _, N}, _} <- Numbered]),
    ?assertEqual([], bondy_pagination:numbered(fun id/1, [])),
    ?assertEqual(
        lists:sort([1, 2, x, x, y]), lists:sort(walk_all(Numbered, 1))
    ).

%% Two entries share a natural key and have different values. The lower one
%% leaves between two pages, and the next page still holds the other one. An
%% ordinal over the natural key alone would move the other entry to the
%% ordinal of the one that left. The walk would then skip it.
numbered_survivor_is_not_skipped_test() ->
    Before = bondy_pagination:numbered(fun id/1, [{k, v1}, {k, v2}]),
    {ok, #{values := [First], next := Next}} =
        bondy_pagination:keyset(?FP, Before, 1, undefined),
    [Survivor] = [v1, v2] -- [First],
    After = bondy_pagination:numbered(fun id/1, [{k, Survivor}]),
    ?assertMatch(
        {ok, #{values := [Survivor]}},
        bondy_pagination:keyset(?FP, After, 1, Next)
    ).

%% The value of an entry changes between two pages, as when an alarm updates.
%% The entry keeps its key when `Identity` reads only what does not change.
%% So the next page does not list the last entry of a page again.
numbered_updated_entry_is_not_repeated_test() ->
    Identity = fun(#{raised_at := At}) -> At end,
    A = #{raised_at => 1, details => old},
    B = #{raised_at => 2, details => x},
    Before = bondy_pagination:numbered(Identity, [{k, A}, {k, B}]),
    {ok, #{values := [First], next := Next}} =
        bondy_pagination:keyset(?FP, Before, 1, undefined),
    Updated = First#{details => new},
    [Other] = [A, B] -- [First],
    After = bondy_pagination:numbered(Identity, [{k, Updated}, {k, Other}]),
    ?assertMatch(
        {ok, #{values := [Other], has_more := false}},
        bondy_pagination:keyset(?FP, After, 1, Next)
    ).

id(X) -> X.

walk_all(Entries, Limit) ->
    walk_all(Entries, Limit, undefined, []).

walk_all(Entries, Limit, Cursor, Acc) ->
    {ok, #{values := Vs, next := Next, has_more := HasMore}} =
        bondy_pagination:keyset(?FP, Entries, Limit, Cursor),
    case HasMore of
        false -> Acc ++ Vs;
        true -> walk_all(Entries, Limit, Next, Acc ++ Vs)
    end.

%% =============================================================================
%% source_fingerprint/1
%% =============================================================================

source_fingerprint_names_the_identity_test() ->
    A = bondy_pagination:source_fingerprint({proc, <<"realm.a">>}),
    ?assertEqual(A, bondy_pagination:source_fingerprint({proc, <<"realm.a">>})),
    ?assertNotEqual(
        A, bondy_pagination:source_fingerprint({proc, <<"realm.b">>})
    ),
    ?assertEqual(16, byte_size(A)).

%% @private
is_portable(M) when is_map(M) ->
    maps:fold(
        fun(K, V, Acc) -> Acc andalso is_binary(K) andalso is_portable(V) end,
        true,
        M
    );
is_portable(L) when is_list(L) ->
    lists:all(fun is_portable/1, L);
is_portable(V) ->
    is_binary(V) orelse is_number(V) orelse is_boolean(V).
