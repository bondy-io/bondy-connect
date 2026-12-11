%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_cbor_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include_lib("bondy_wamp.hrl").
-compile(export_all).

all() ->
    [
        test_encode_basic,
        test_encode_undefined,
        test_datetime,
        test_decode_basic,
        test_decode_with_opts,
        test_try_decode,
        test_key_value_list,
        test_check_duplicate_keys,
        test_decode_head,
        test_decode_head_indefinite_string,
        test_decode_tail,
        test_encode_with_tail,
        an_empty_head_is_refused,
        the_head_of_a_partial_message_is_encoded_as_wamp,
        test_validate_opts,
        test_roundtrip,
        test_error_cases,
        test_utf8_binary_is_text_string,
        test_non_utf8_binary_is_byte_string,
        test_map_keys_are_text_strings,
        test_challenge_method_is_text_string
    ].

init_per_suite(Config) ->
    _ = application:ensure_all_started(bondy_wamp),
    ok = bondy_wamp_config:init(),
    Config.

end_per_suite(_) ->
    ok.

test_datetime(_) ->
    %% Test basic datetime encoding (returns datetime string)
    DT1 = {{2025, 10, 20}, {14, 30, 45}},
    Encoded1 = bondy_wamp_cbor:encode(DT1),
    Decoded1 = bondy_wamp_cbor:decode(Encoded1),
    ?assertEqual(<<"2025-10-20T14:30:45Z">>, Decoded1),

    DT2 = {{2025, 1, 1}, {0, 0, 12.345}},
    Encoded2 = bondy_wamp_cbor:encode(DT2),
    Decoded2 = bondy_wamp_cbor:decode(Encoded2),
    ?assertEqual(<<"2025-01-01T00:00:12.345Z">>, Decoded2),

    %% Test year padding
    DT3 = {{999, 12, 31}, {23, 59, 59}},
    Encoded3 = bondy_wamp_cbor:encode(DT3),
    Decoded3 = bondy_wamp_cbor:decode(Encoded3),
    ?assertEqual(<<"0999-12-31T23:59:59Z">>, Decoded3),

    %% Test year < 100
    DT4 = {{99, 5, 15}, {12, 0, 0}},
    Encoded4 = bondy_wamp_cbor:encode(DT4),
    Decoded4 = bondy_wamp_cbor:decode(Encoded4),
    ?assertEqual(<<"0099-05-15T12:00:00Z">>, Decoded4).

test_encode_basic(_) ->
    ?assertEqual(1, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(1))),
    ?assertEqual(-42, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(-42))),
    ?assertEqual(
        <<"hello">>,
        bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(<<"hello">>))
    ),
    ?assertEqual(true, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(true))),
    ?assertEqual(false, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(false))),

    ?assertEqual([], bondy_wamp_cbor:decode(bondy_wamp_cbor:encode([]))),
    ?assertEqual(
        [1, 2, 3], bondy_wamp_cbor:decode(bondy_wamp_cbor:encode([1, 2, 3]))
    ),
    ?assertEqual(
        [<<"a">>, <<"b">>, <<"c">>],
        bondy_wamp_cbor:decode(
            bondy_wamp_cbor:encode([<<"a">>, <<"b">>, <<"c">>])
        )
    ),

    ?assertEqual(#{}, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(#{}))),
    Obj = #{<<"key">> => <<"value">>},
    ?assertEqual(Obj, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(Obj))),

    Nested = [1, #{<<"nested">> => [2, 3]}, 4],
    ?assertEqual(
        Nested, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(Nested))
    ),

    ?assertEqual(1.5, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(1.5))),
    ?assertEqual(
        3.14159, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(3.14159))
    ).

test_encode_undefined(_) ->
    %% undefined should encode to null
    ?assertEqual(
        undefined, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(undefined))
    ),

    %% undefined in arrays
    ?assertEqual(
        [1, undefined, 3],
        bondy_wamp_cbor:decode(bondy_wamp_cbor:encode([1, undefined, 3]))
    ),

    Map = #{<<"key">> => undefined},
    ?assertEqual(Map, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(Map))).

test_decode_basic(_) ->
    %% CBOR uses binary format, so we test by encoding then decoding
    ?assertEqual(1, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(1))),
    ?assertEqual(-42, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(-42))),
    ?assertEqual(
        <<"hello">>, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(<<"hello">>))
    ),
    ?assertEqual(true, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(true))),
    ?assertEqual(false, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(false))),
    ?assertEqual(
        undefined, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(undefined))
    ),

    ?assertEqual([], bondy_wamp_cbor:decode(bondy_wamp_cbor:encode([]))),
    ?assertEqual(
        [1, 2, 3], bondy_wamp_cbor:decode(bondy_wamp_cbor:encode([1, 2, 3]))
    ),
    ?assertEqual(
        [<<"a">>, <<"b">>, <<"c">>],
        bondy_wamp_cbor:decode(
            bondy_wamp_cbor:encode([<<"a">>, <<"b">>, <<"c">>])
        )
    ),

    ?assertEqual(#{}, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(#{}))),
    ?assertEqual(
        #{<<"key">> => <<"value">>},
        bondy_wamp_cbor:decode(
            bondy_wamp_cbor:encode(#{<<"key">> => <<"value">>})
        )
    ),

    ?assertEqual(
        [1, #{<<"nested">> => [2, 3]}, 4],
        bondy_wamp_cbor:decode(
            bondy_wamp_cbor:encode([1, #{<<"nested">> => [2, 3]}, 4])
        )
    ).

test_decode_with_opts(_) ->
    %% Test with custom decoders
    Encoded = bondy_wamp_cbor:encode(undefined),
    Opts = [{decoders, #{null => null_atom}}],
    ?assertEqual(null_atom, bondy_wamp_cbor:decode(Encoded, Opts)),

    EncodedArray = bondy_wamp_cbor:encode([1, undefined, 3]),
    ?assertEqual([1, null_atom, 3], bondy_wamp_cbor:decode(EncodedArray, Opts)),

    %% Default decoder should return undefined for null
    ?assertEqual(undefined, bondy_wamp_cbor:decode(Encoded)),
    ?assertEqual([1, undefined, 3], bondy_wamp_cbor:decode(EncodedArray)).

test_try_decode(_) ->
    %% Successful decode
    ?assertEqual(
        {ok, 1}, bondy_wamp_cbor:try_decode(bondy_wamp_cbor:encode(1))
    ),
    ?assertEqual(
        {ok, [1, 2, 3]},
        bondy_wamp_cbor:try_decode(bondy_wamp_cbor:encode([1, 2, 3]))
    ),
    ?assertEqual(
        {ok, #{<<"key">> => <<"value">>}},
        bondy_wamp_cbor:try_decode(
            bondy_wamp_cbor:encode(#{<<"key">> => <<"value">>})
        )
    ),

    {error, _} = bondy_wamp_cbor:try_decode(<<255, 255, 255>>),
    {error, _} = bondy_wamp_cbor:try_decode(<<>>),

    Opts = [{decoders, #{null => my_null}}],
    ?assertEqual(
        {ok, my_null},
        bondy_wamp_cbor:try_decode(bondy_wamp_cbor:encode(undefined), Opts)
    ).

test_key_value_list(_) ->
    %% Key-value lists (proplists) should be encoded as objects
    KVList = [{<<"key1">>, <<"value1">>}, {<<"key2">>, <<"value2">>}],
    Result = bondy_wamp_cbor:encode(KVList),

    Decoded = bondy_wamp_cbor:decode(Result),
    ?assertEqual(
        #{<<"key1">> => <<"value1">>, <<"key2">> => <<"value2">>}, Decoded
    ),

    NestedKV = [{<<"outer">>, [{<<"inner">>, <<"value">>}]}],
    NestedResult = bondy_wamp_cbor:encode(NestedKV),
    NestedDecoded = bondy_wamp_cbor:decode(NestedResult),
    ?assertEqual(
        #{<<"outer">> => #{<<"inner">> => <<"value">>}}, NestedDecoded
    ).

test_check_duplicate_keys(_) ->
    %% Without duplicate checking (default) - duplicates are allowed
    KVList = [{<<"key">>, 1}, {<<"key">>, 2}],
    Result1 = bondy_wamp_cbor:encode(KVList, []),
    ?assert(is_binary(Result1)),

    %% With duplicate checking - should throw error on duplicates
    Opts = [{check_duplicate_keys, true}],
    ?assertError({duplicate_key, _}, bondy_wamp_cbor:encode(KVList, Opts)),

    %% With duplicate checking but no duplicates - should succeed
    UniqueKVList = [{<<"key1">>, 1}, {<<"key2">>, 2}],
    Result2 = bondy_wamp_cbor:encode(UniqueKVList, Opts),
    ?assert(is_binary(Result2)),

    %% Verify option validation
    ?assertError(
        badarg,
        bondy_wamp_cbor:encode([], [{check_duplicate_keys, not_boolean}])
    ).

test_decode_head(_) ->
    %% Decode first 2 elements of a WAMP message
    CBOR = bondy_wamp_cbor:encode([1, 2, [3], #{<<"k">> => 4}]),
    {Elements, Tail, 2} = bondy_wamp_cbor:decode_head(CBOR, 2),
    ?assertEqual([1, 2], Elements),
    %% Tail is raw CBOR elements without array wrapper
    TailDecoded = bondy_wamp_cbor:decode_tail(Tail, 2),
    ?assertEqual([[3], #{<<"k">> => 4}], TailDecoded),
    ?assertEqual(
        {[1, 2], <<16#81, 3>>, 1},
        bondy_wamp_cbor:decode_head(<<16#9f, 1, 2, 16#81, 3, 16#ff>>, 2)
    ),
    %% The rest must be a WAMP Arguments list and ArgumentsKw map
    ?assertError(
        badarg,
        bondy_wamp_cbor:decode_head(bondy_wamp_cbor:encode([1, 2, 3, 4, 5]), 2)
    ),

    %% Decode first 3 elements
    CBOR2 = bondy_wamp_cbor:encode([
        <<"hello">>, 42, true, [undefined, [1, 2, 3]]
    ]),
    {Elements2, Tail2, 1} = bondy_wamp_cbor:decode_head(CBOR2, 3),
    ?assertEqual([<<"hello">>, 42, true], Elements2),
    TailDecoded2 = bondy_wamp_cbor:decode_tail(Tail2, 1),
    ?assertEqual([[undefined, [1, 2, 3]]], TailDecoded2),

    %% Decode all elements (should return just the list)
    CBOR3 = bondy_wamp_cbor:encode([1, 2, 3]),
    Result3 = bondy_wamp_cbor:decode_head(CBOR3, 3),
    ?assertEqual([1, 2, 3], Result3),

    %% Nested structures in head
    CBOR4 = bondy_wamp_cbor:encode([
        #{<<"key">> => <<"value">>}, [1, 2], [3], #{}
    ]),
    %% The empty ArgumentsKw is not kept, so the count is 1.
    {Elements4, Tail4, 1} = bondy_wamp_cbor:decode_head(CBOR4, 2),
    ?assertEqual([#{<<"key">> => <<"value">>}, [1, 2]], Elements4),
    ?assertEqual([[3]], bondy_wamp_cbor:decode_tail(Tail4, 1)).

%% RFC 8949 section 3.2.3: an indefinite-length string is a sequence of
%% definite-length chunks closed by the break byte. The head decoder must
%% hand the whole item to the decoder, not the break byte alone, and the
%% tail must start at the element after it.
test_decode_head_indefinite_string(_) ->
    Text = <<16#7f, 16#63, "foo", 16#62, "ar", 16#ff>>,
    Bytes = <<16#5f, 16#42, "ab", 16#41, "c", 16#ff>>,
    Payload = <<16#81, 16#02, 16#a0>>,
    CBOR = <<16#84, Text/binary, Bytes/binary, Payload/binary>>,
    %% The empty ArgumentsKw is not kept.
    {Elements, Tail, 1} = bondy_wamp_cbor:decode_head(CBOR, 2),
    ?assertEqual([<<"fooar">>, <<"abc">>], Elements),
    ?assertEqual([[2]], bondy_wamp_cbor:decode_tail(Tail, 1)),
    CBOR1 = <<16#83, Text/binary, Payload/binary>>,
    {Elements1, Tail1, 1} = bondy_wamp_cbor:decode_head(CBOR1, 1),
    ?assertEqual([<<"fooar">>], Elements1),
    ?assertEqual([[2]], bondy_wamp_cbor:decode_tail(Tail1, 1)).

test_decode_tail(_) ->
    CBOR = bondy_wamp_cbor:encode([1, 2, [3, 4, 5]]),
    {_, Tail1, Count1} = bondy_wamp_cbor:decode_head(CBOR, 2),
    ?assertEqual([[3, 4, 5]], bondy_wamp_cbor:decode_tail(Tail1, Count1)),

    CBOR3 = bondy_wamp_cbor:encode([1, [undefined, 5]]),
    {_, Tail3, Count3} = bondy_wamp_cbor:decode_head(CBOR3, 1),
    ?assertEqual([[undefined, 5]], bondy_wamp_cbor:decode_tail(Tail3, Count3)),

    CBOR4 = bondy_wamp_cbor:encode([1, [undefined, [1, 2, 3]]]),
    {_, Tail4, Count4} = bondy_wamp_cbor:decode_head(CBOR4, 1),
    ?assertEqual(
        [[undefined, [1, 2, 3]]], bondy_wamp_cbor:decode_tail(Tail4, Count4)
    ),

    %% A tail that is not `Count` well-formed items is refused.
    ?assertError(badarg, bondy_wamp_cbor:decode_tail(<<16#81, 1, 16#FF>>, 1)),
    ?assertError(badarg, bondy_wamp_cbor:decode_tail(<<16#81, 1>>, 2)).

test_encode_with_tail(_) ->
    CBOR = bondy_wamp_cbor:encode([1, 2, [3, 4, 5]]),
    {_, Tail1, Count1} = bondy_wamp_cbor:decode_head(CBOR, 2),
    Result1 = iolist_to_binary(
        bondy_wamp_cbor:encode_with_tail([10, 20], Tail1, Count1, [])
    ),
    ?assertEqual([10, 20, [3, 4, 5]], bondy_wamp_cbor:decode(Result1)),

    %% Complex elements with tail
    CBOR3 = bondy_wamp_cbor:encode([1, [2, 3]]),
    {_, Tail3, Count3} = bondy_wamp_cbor:decode_head(CBOR3, 1),
    Result3 = iolist_to_binary(
        bondy_wamp_cbor:encode_with_tail(
            [#{<<"key">> => <<"value">>}], Tail3, Count3, []
        )
    ),
    ?assertEqual(
        [#{<<"key">> => <<"value">>}, [2, 3]], bondy_wamp_cbor:decode(Result3)
    ),

    %% Single element with tail
    CBOR4 = bondy_wamp_cbor:encode([10, 20, [30, 40]]),
    {_, Tail4, Count4} = bondy_wamp_cbor:decode_head(CBOR4, 2),
    Result4 = iolist_to_binary(
        bondy_wamp_cbor:encode_with_tail([1], Tail4, Count4, [])
    ),
    ?assertEqual([1, [30, 40]], bondy_wamp_cbor:decode(Result4)),

    %% Arguments and ArgumentsKw: the header counts both.
    CBOR5 = bondy_wamp_cbor:encode([36, 1, 2, #{}, [1], #{<<"k">> => 2}]),
    {Head5, Tail5, 2} = bondy_wamp_cbor:decode_head(CBOR5, 4),
    ?assertEqual(
        CBOR5,
        iolist_to_binary(bondy_wamp_cbor:encode_with_tail(Head5, Tail5, 2, []))
    ).

%% An empty head wrapped the tail in a one-element array before the head was
%% encoded with one encoder; no caller sends one (heads come from `pack/1`).
an_empty_head_is_refused(_) ->
    {_, Tail, Count} = bondy_wamp_cbor:decode_head(
        bondy_wamp_cbor:encode([36, 1, 2, #{}, [1]]), 4
    ),
    ?assertError(
        function_clause,
        bondy_wamp_cbor:encode_with_tail([], Tail, Count, [])
    ).

test_validate_opts(_) ->
    %% Valid check_duplicate_keys
    ?assertEqual(
        [{check_duplicate_keys, true}],
        bondy_wamp_cbor:validate_opts([{check_duplicate_keys, true}])
    ),
    ?assertEqual(
        [{check_duplicate_keys, false}],
        bondy_wamp_cbor:validate_opts([{check_duplicate_keys, false}])
    ),

    %% Invalid options should error
    ?assertError(
        badarg,
        bondy_wamp_cbor:validate_opts([{check_duplicate_keys, not_bool}])
    ),

    %% Unknown options should pass through (for extensibility)
    ?assertEqual(
        [{some_option, some_value}],
        bondy_wamp_cbor:validate_opts([{some_option, some_value}])
    ).

test_roundtrip(_) ->
    ?assertEqual(1, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(1))),
    ?assertEqual(
        <<"text">>, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(<<"text">>))
    ),
    ?assertEqual(true, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(true))),
    ?assertEqual(false, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(false))),
    ?assertEqual(
        undefined, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(undefined))
    ),

    ?assertEqual(1.5, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(1.5))),
    ?assertEqual(-3.14, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(-3.14))),

    List = [1, 2, 3, <<"hello">>, true, undefined],
    ?assertEqual(List, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(List))),

    Map = #{<<"key1">> => 1, <<"key2">> => <<"value">>, <<"key3">> => true},
    ?assertEqual(Map, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(Map))),

    Nested = [
        1,
        #{<<"a">> => [2, 3, #{<<"b">> => 4}]},
        [5, 6],
        undefined
    ],
    ?assertEqual(
        Nested, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(Nested))
    ),

    %% Partial encode/decode roundtrip
    FullArray = [1, 2, [3, 4, 5]],
    Encoded = bondy_wamp_cbor:encode(FullArray),
    {Head, Tail, Count} = bondy_wamp_cbor:decode_head(Encoded, 2),
    ?assertEqual([1, 2], Head),
    TailDecoded = bondy_wamp_cbor:decode_tail(Tail, Count),
    ?assertEqual(FullArray, Head ++ TailDecoded),

    %% Encode with tail roundtrip
    {Head2, Tail2, Count2} = bondy_wamp_cbor:decode_head(
        bondy_wamp_cbor:encode([10, 20, [30], #{<<"k">> => 40}]), 2
    ),
    Encoded2 = iolist_to_binary(
        bondy_wamp_cbor:encode_with_tail(Head2, Tail2, Count2, [])
    ),
    ?assertEqual(
        [10, 20, [30], #{<<"k">> => 40}], bondy_wamp_cbor:decode(Encoded2)
    ),

    LargeInt = 9007199254740993,
    ?assertEqual(
        LargeInt, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(LargeInt))
    ),

    BinData = <<1, 2, 3, 4, 5, 255, 254, 253>>,
    ?assertEqual(
        BinData, bondy_wamp_cbor:decode(bondy_wamp_cbor:encode(BinData))
    ).

test_error_cases(_) ->
    ?assertError(_, bondy_wamp_cbor:decode(<<255, 255, 255>>)),

    %% decode_head with invalid input (not an array)
    MapEncoded = bondy_wamp_cbor:encode(#{}),
    ?assertError(_, bondy_wamp_cbor:decode_head(MapEncoded, 1)),

    IntEncoded = bondy_wamp_cbor:encode(42),
    ?assertError(_, bondy_wamp_cbor:decode_head(IntEncoded, 1)),

    %% decode_head with invalid count
    ArrayEncoded = bondy_wamp_cbor:encode([1, 2]),
    ?assertError(_, bondy_wamp_cbor:decode_head(ArrayEncoded, -1)),
    ?assertError(_, bondy_wamp_cbor:decode_head(ArrayEncoded, 0)),

    %% Invalid encode options
    ?assertError(
        badarg, bondy_wamp_cbor:encode(#{}, [{check_duplicate_keys, invalid}])
    ).

%% =============================================================================
%% STRING TYPES
%%
%% WAMP's CBOR serialization carries strings as CBOR text strings (major type
%% 3). Bondy's own decoder reads both text and byte strings as binaries, so a
%% round trip cannot tell them apart; these check the encoded bytes.
%% =============================================================================

test_utf8_binary_is_text_string(_) ->
    ?assertEqual(<<16#65, "hello">>, bondy_wamp_cbor:encode(<<"hello">>)),
    ?assertEqual(<<16#60>>, bondy_wamp_cbor:encode(<<>>)),
    Accented = <<"h", 16#C3, 16#A9, "llo">>,
    ?assertEqual(<<16#66, Accented/binary>>, bondy_wamp_cbor:encode(Accented)).

test_non_utf8_binary_is_byte_string(_) ->
    ?assertEqual(<<16#42, 255, 0>>, bondy_wamp_cbor:encode(<<255, 0>>)),
    %% Truncated multi-byte sequence.
    ?assertEqual(<<16#41, 16#C3>>, bondy_wamp_cbor:encode(<<16#C3>>)).

test_map_keys_are_text_strings(_) ->
    ?assertEqual(
        <<16#A1, 16#63, "key", 16#65, "value">>,
        bondy_wamp_cbor:encode(#{<<"key">> => <<"value">>})
    ).

%% A client looks up its authenticator by the CHALLENGE's AuthMethod; sent as a
%% byte string, strict clients reject it (autobahn-python) or find no
%% authenticator (wampy).
test_challenge_method_is_text_string(_) ->
    M = bondy_wamp_message:challenge(
        <<"cryptosign">>, #{<<"challenge">> => <<"5D1E7FAF">>}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, cbor)),
    ?assertMatch(<<16#83, 4, 16#6A, "cryptosign", _/binary>>, Bin),
    ?assertMatch(
        [4, <<"cryptosign">>, #{<<"challenge">> := <<"5D1E7FAF">>}],
        bondy_wamp_cbor:decode(Bin)
    ).

%% The elements before an encoded payload are encoded as `encode/2` encodes
%% them: bytes that are not UTF-8, `undefined`, a float and a key-value list
%% read the same whether the payload was decoded or not.
the_head_of_a_partial_message_is_encoded_as_wamp(_) ->
    Details = #{
        ~"bytes" => <<255, 254>>,
        ~"text" => ~"a.b",
        ~"nil" => undefined,
        ~"float" => 1.5,
        ~"kv" => [{~"k", 1}]
    },
    Payload = [[<<255, 254>>, ~"text"], #{~"k" => 1.5}],
    lists:foreach(
        fun(Opts) ->
            Full = iolist_to_binary(
                bondy_wamp_cbor:encode([36, 1, 2, Details | Payload], Opts)
            ),
            {[36, 1, 2, _] = Head, Tail, 2} =
                bondy_wamp_cbor:decode_head(Full, 4),
            ?assertEqual(
                Full,
                iolist_to_binary(
                    bondy_wamp_cbor:encode_with_tail(
                        [36, 1, 2, Details], Tail, 2, Opts
                    )
                )
            ),
            ?assertEqual(
                Full,
                iolist_to_binary(
                    bondy_wamp_cbor:encode_with_tail(Head, Tail, 2, Opts)
                )
            )
        end,
        [[], [{check_duplicate_keys, true}]]
    ).
