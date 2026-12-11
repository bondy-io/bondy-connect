%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_json_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include_lib("bondy_wamp.hrl").
-compile(export_all).

all() ->
    [
        test_encode_basic,
        test_encode_undefined,
        test_float,
        test_datetime,
        test_decode_basic,
        test_decode_with_opts,
        test_try_decode,
        test_key_value_list,
        test_check_duplicate_keys,
        test_decode_head,
        test_decode_tail,
        test_encode_with_tail,
        a_head_that_is_empty_or_starts_with_a_pair_is_refused,
        test_validate_opts,
        test_roundtrip,
        test_error_cases,
        test_decode_invalid_json_is_badarg,
        bytes_are_a_nul_and_base64_string,
        only_wamp_decoding_reads_the_binary_form,
        the_head_of_a_partial_message_is_encoded_as_wamp
    ].

init_per_suite(Config) ->
    _ = application:ensure_all_started(bondy_wamp),
    ok = bondy_wamp_config:init(),
    Config.

end_per_suite(_) ->
    ok.

%% Floats are written as OTP `json` writes them, the shortest text that reads
%% back as the same double, through `encode/1` (the path of the callers that
%% are not WAMP), `encode/2` and `encode_with_tail/3`. The values include the
%% three the fixed-point form with 16 decimals broke: `1.0e300` raised
%% `badarg`, and `-1.5e-300` and the smallest denormal became `0.0`.
test_float(_) ->
    Cases = [
        {0.0, ~"0.0"},
        {-0.0, ~"-0.0"},
        {1.0, ~"1.0"},
        {0.1, ~"0.1"},
        {1.01234, ~"1.01234"},
        {123456.789, ~"123456.789"},
        {1.0e22, ~"1.0e22"},
        {1.0e300, ~"1.0e300"},
        {-1.5e-300, ~"-1.5e-300"},
        {5.0e-324, ~"5.0e-324"}
    ],
    lists:foreach(
        fun({F, Text}) ->
            ?assertEqual(Text, iolist_to_binary(json:encode(F)), F),
            ?assertEqual(Text, bondy_wamp_json:encode(F), F),
            ?assertEqual(
                Text, bondy_wamp_json:encode(F, [{wamp_binary, true}]), F
            ),
            ?assertEqual(
                <<"[1,", Text/binary, ",[]]">>,
                iolist_to_binary(
                    bondy_wamp_json:encode_with_tail(
                        [1, F], ~",[]]", [{wamp_binary, true}]
                    )
                ),
                F
            ),
            ?assertEqual(F, bondy_wamp_json:decode(Text), F)
        end,
        Cases
    ).

test_datetime(_) ->
    DT1 = {{2025, 10, 20}, {14, 30, 45}},
    ?assertEqual(<<"\"2025-10-20T14:30:45Z\"">>, bondy_wamp_json:encode(DT1)),

    DT2 = {{2025, 1, 1}, {0, 0, 12.345}},
    ?assertEqual(
        <<"\"2025-01-01T00:00:12.345Z\"">>, bondy_wamp_json:encode(DT2)
    ),

    DT3 = {{999, 12, 31}, {23, 59, 59}},
    ?assertEqual(<<"\"0999-12-31T23:59:59Z\"">>, bondy_wamp_json:encode(DT3)),

    DT4 = {{99, 5, 15}, {12, 0, 0}},
    ?assertEqual(<<"\"0099-05-15T12:00:00Z\"">>, bondy_wamp_json:encode(DT4)),

    %% JSON has no date type: a datetime decodes as its ISO 8601 string.
    ?assertEqual(
        #{<<"created">> => <<"2025-10-20T14:30:45Z">>},
        bondy_wamp_json:decode(bondy_wamp_json:encode(#{created => DT1}))
    ).

test_encode_basic(_) ->
    ?assertEqual(<<"1">>, bondy_wamp_json:encode(1)),
    ?assertEqual(<<"-42">>, bondy_wamp_json:encode(-42)),
    ?assertEqual(<<"\"hello\"">>, bondy_wamp_json:encode(<<"hello">>)),
    %% Note: Erlang strings (lists of chars) encode as arrays, use binaries for
    %% JSON strings
    ?assertEqual(<<"[119,111,114,108,100]">>, bondy_wamp_json:encode("world")),
    ?assertEqual(<<"true">>, bondy_wamp_json:encode(true)),
    ?assertEqual(<<"false">>, bondy_wamp_json:encode(false)),

    ?assertEqual(<<"[]">>, bondy_wamp_json:encode([])),
    ?assertEqual(<<"[1,2,3]">>, bondy_wamp_json:encode([1, 2, 3])),
    ?assertEqual(
        <<"[\"a\",\"b\",\"c\"]">>,
        bondy_wamp_json:encode([<<"a">>, <<"b">>, <<"c">>])
    ),

    ?assertEqual(<<"{}">>, bondy_wamp_json:encode(#{})),
    Obj = #{<<"key">> => <<"value">>},
    ?assertEqual(<<"{\"key\":\"value\"}">>, bondy_wamp_json:encode(Obj)),

    Nested = [1, #{<<"nested">> => [2, 3]}, 4],
    Result = bondy_wamp_json:encode(Nested),
    ?assertEqual(<<"[1,{\"nested\":[2,3]},4]">>, Result).

test_encode_undefined(_) ->
    %% undefined should encode to null
    ?assertEqual(<<"null">>, bondy_wamp_json:encode(undefined)),

    %% undefined in arrays
    ?assertEqual(
        <<"[1,null,3]">>,
        bondy_wamp_json:encode([1, undefined, 3])
    ),

    Map = #{<<"key">> => undefined},
    ?assertEqual(<<"{\"key\":null}">>, bondy_wamp_json:encode(Map)).

test_decode_basic(_) ->
    ?assertEqual(1, bondy_wamp_json:decode(<<"1">>)),
    ?assertEqual(-42, bondy_wamp_json:decode(<<"-42">>)),
    ?assertEqual(<<"hello">>, bondy_wamp_json:decode(<<"\"hello\"">>)),
    ?assertEqual(true, bondy_wamp_json:decode(<<"true">>)),
    ?assertEqual(false, bondy_wamp_json:decode(<<"false">>)),
    ?assertEqual(undefined, bondy_wamp_json:decode(<<"null">>)),

    ?assertEqual([], bondy_wamp_json:decode(<<"[]">>)),
    ?assertEqual([1, 2, 3], bondy_wamp_json:decode(<<"[1,2,3]">>)),
    ?assertEqual(
        [<<"a">>, <<"b">>, <<"c">>],
        bondy_wamp_json:decode(<<"[\"a\",\"b\",\"c\"]">>)
    ),

    ?assertEqual(#{}, bondy_wamp_json:decode(<<"{}">>)),
    ?assertEqual(
        #{<<"key">> => <<"value">>},
        bondy_wamp_json:decode(<<"{\"key\":\"value\"}">>)
    ),

    ?assertEqual(
        [1, #{<<"nested">> => [2, 3]}, 4],
        bondy_wamp_json:decode(<<"[1,{\"nested\":[2,3]},4]">>)
    ).

test_decode_with_opts(_) ->
    %% Test with custom decoders
    Opts = [{decoders, #{null => null_atom}}],
    ?assertEqual(null_atom, bondy_wamp_json:decode(<<"null">>, Opts)),
    ?assertEqual(
        [1, null_atom, 3], bondy_wamp_json:decode(<<"[1,null,3]">>, Opts)
    ),

    %% Default decoder should return undefined for null
    ?assertEqual(undefined, bondy_wamp_json:decode(<<"null">>)),
    ?assertEqual([1, undefined, 3], bondy_wamp_json:decode(<<"[1,null,3]">>)).

test_try_decode(_) ->
    %% Successful decode
    ?assertEqual({ok, 1}, bondy_wamp_json:try_decode(<<"1">>)),
    ?assertEqual({ok, [1, 2, 3]}, bondy_wamp_json:try_decode(<<"[1,2,3]">>)),
    ?assertEqual(
        {ok, #{<<"key">> => <<"value">>}},
        bondy_wamp_json:try_decode(<<"{\"key\":\"value\"}">>)
    ),

    {error, _} = bondy_wamp_json:try_decode(<<"{invalid json}">>),
    {error, _} = bondy_wamp_json:try_decode(<<"[1,2,">>),

    Opts = [{decoders, #{null => my_null}}],
    ?assertEqual({ok, my_null}, bondy_wamp_json:try_decode(<<"null">>, Opts)).

test_key_value_list(_) ->
    %% Key-value lists (proplists) should be encoded as objects
    KVList = [{<<"key1">>, <<"value1">>}, {<<"key2">>, <<"value2">>}],
    Result = bondy_wamp_json:encode(KVList),

    Decoded = bondy_wamp_json:decode(Result),
    ?assertEqual(
        #{<<"key1">> => <<"value1">>, <<"key2">> => <<"value2">>}, Decoded
    ),

    NestedKV = [{<<"outer">>, [{<<"inner">>, <<"value">>}]}],
    NestedResult = bondy_wamp_json:encode(NestedKV),
    NestedDecoded = bondy_wamp_json:decode(NestedResult),
    ?assertEqual(
        #{<<"outer">> => #{<<"inner">> => <<"value">>}}, NestedDecoded
    ).

test_check_duplicate_keys(_) ->
    %% Without duplicate checking (default) - duplicates are allowed
    KVList = [{<<"key">>, 1}, {<<"key">>, 2}],
    Result1 = bondy_wamp_json:encode(KVList, []),
    ?assert(is_binary(Result1)),

    %% With duplicate checking - should throw error on duplicates
    Opts = [{check_duplicate_keys, true}],
    ?assertError({duplicate_key, _}, bondy_wamp_json:encode(KVList, Opts)),

    %% With duplicate checking but no duplicates - should succeed
    UniqueKVList = [{<<"key1">>, 1}, {<<"key2">>, 2}],
    Result2 = bondy_wamp_json:encode(UniqueKVList, Opts),
    ?assert(is_binary(Result2)),

    %% Verify option validation
    ?assertError(
        badarg,
        bondy_wamp_json:encode([], [{check_duplicate_keys, not_boolean}])
    ).

test_decode_head(_) ->
    %% Decode first 2 elements of a WAMP message
    JSON = <<"[1,2,[3],{\"k\":4}]">>,
    {Elements, Tail} = bondy_wamp_json:decode_head(JSON, 2),
    ?assertEqual([1, 2], Elements),
    %% Note: Tail doesn't include leading comma (it's stripped during extraction)
    ?assertEqual(<<"[3],{\"k\":4}]">>, Tail),

    %% Decode first 3 elements
    JSON2 = <<"[\"hello\",42,true,[1,2,3]]">>,
    {Elements2, Tail2} = bondy_wamp_json:decode_head(JSON2, 3),
    ?assertEqual([<<"hello">>, 42, true], Elements2),
    ?assertEqual(<<"[1,2,3]]">>, Tail2),

    %% Decode all elements (tail should be just closing bracket)
    JSON3 = <<"[1,2,3]">>,
    Result3 = bondy_wamp_json:decode_head(JSON3, 3),
    ?assertEqual([1, 2, 3], Result3),

    %% Nested structures in head
    JSON4 = <<"[{\"key\":\"value\"},[1,2],[3,4]]">>,
    {Elements4, Tail4} = bondy_wamp_json:decode_head(JSON4, 2),
    ?assertEqual([#{<<"key">> => <<"value">>}, [1, 2]], Elements4),
    ?assertEqual(<<"[3,4]]">>, Tail4),

    %% With whitespace
    JSON5 = <<"[ 1 , 2 , [3] , {} ]">>,
    {Elements5, Tail5} = bondy_wamp_json:decode_head(JSON5, 2),
    ?assertEqual([1, 2], Elements5),
    %% The empty ArgumentsKw is not kept; the Arguments keep their bytes.
    ?assertEqual(<<"[3]]">>, Tail5),

    %% The rest must be a WAMP Arguments list and ArgumentsKw object
    ?assertError(badarg, bondy_wamp_json:decode_head(<<"[1,2,3,4,5]">>, 2)),
    ?assertError(badarg, bondy_wamp_json:decode_head(<<"[1,2,[3]]x">>, 2)).

test_decode_tail(_) ->
    %% Decode tail with leading comma
    Tail1 = <<",3,4,5]">>,
    Result1 = bondy_wamp_json:decode_tail(Tail1),
    ?assertEqual([3, 4, 5], Result1),

    %% Decode tail without leading comma (typical from decode_head)
    Tail2 = <<"3,4,5]">>,
    Result2 = bondy_wamp_json:decode_tail(Tail2),
    ?assertEqual([3, 4, 5], Result2),

    %% Decode tail that is just closing bracket
    Tail3 = <<"]">>,
    Result3 = bondy_wamp_json:decode_tail(Tail3),
    ?assertEqual([], Result3),

    %% Tail with null (with leading comma)
    Tail4 = <<",null,5]">>,
    Result4 = bondy_wamp_json:decode_tail(Tail4),
    ?assertEqual([undefined, 5], Result4),

    %% Tail with null (without leading comma)
    Tail4b = <<"null,5]">>,
    Result4b = bondy_wamp_json:decode_tail(Tail4b),
    ?assertEqual([undefined, 5], Result4b),

    %% A tail produced by `decode_head/2` starts with the comma that
    %% followed the last head element, or is the closing bracket alone.
    %% A comma-less tail whose last element is itself an array is
    %% ambiguous and is not a shape `decode_head/2` produces.
    Tail4c = <<",null,[1,2,3]]">>,
    Result4c = bondy_wamp_json:decode_tail(Tail4c),
    ?assertEqual([undefined, [1, 2, 3]], Result4c),

    %% With whitespace and leading comma
    Tail5 = <<" , 3 , 4 ]">>,
    Result5 = bondy_wamp_json:decode_tail(Tail5),
    ?assertEqual([3, 4], Result5),

    Opts = [{decoders, #{null => custom_null}}],
    Tail6 = <<",null,1]">>,
    Result6 = bondy_wamp_json:decode_tail(Tail6, Opts),
    ?assertEqual([custom_null, 1], Result6).

test_encode_with_tail(_) ->
    %% Encode new elements with tail that has leading comma
    Elements1 = [1, 2],
    Tail1 = <<",3,4,5]">>,
    Result1 = iolist_to_binary(
        bondy_wamp_json:encode_with_tail(Elements1, Tail1)
    ),
    ?assertEqual(<<"[1,2,3,4,5]">>, Result1),

    %% Encode with tail that is just closing bracket
    Elements2 = [1, 2, 3],
    Tail2 = <<"]">>,
    Result2 = iolist_to_binary(
        bondy_wamp_json:encode_with_tail(Elements2, Tail2)
    ),
    ?assertEqual(<<"[1,2,3]">>, Result2),

    %% Encode with tail without leading comma (typical from decode_head)
    Elements3 = [<<"a">>, <<"b">>],
    Tail3 = <<"\"c\",\"d\"]">>,
    Result3 = iolist_to_binary(
        bondy_wamp_json:encode_with_tail(Elements3, Tail3)
    ),
    ?assertEqual(<<"[\"a\",\"b\",\"c\",\"d\"]">>, Result3),

    %% Complex elements with tail with leading comma
    Elements4 = [#{<<"key">> => <<"value">>}],
    Tail4 = <<",2,3]">>,
    Result4 = iolist_to_binary(
        bondy_wamp_json:encode_with_tail(Elements4, Tail4)
    ),
    ?assertEqual(<<"[{\"key\":\"value\"},2,3]">>, Result4),

    %% Complex elements with tail without leading comma
    Elements5 = [1],
    Tail5 = <<"2,3]">>,
    Result5 = iolist_to_binary(
        bondy_wamp_json:encode_with_tail(Elements5, Tail5)
    ),
    ?assertEqual(<<"[1,2,3]">>, Result5).

%% Both heads produced malformed JSON before the head was encoded element by
%% element (`[,1]` and `{"a":1,"b":2,3]`); no caller sends either.
a_head_that_is_empty_or_starts_with_a_pair_is_refused(_) ->
    ?assertError(
        function_clause,
        bondy_wamp_json:encode_with_tail([], <<",1]">>, [])
    ),
    ?assertError(
        {unsupported_type, {~"a", 1}},
        bondy_wamp_json:encode_with_tail([{~"a", 1}, {~"b", 2}], <<"3]">>, [])
    ).

test_validate_opts(_) ->
    %% Valid check_duplicate_keys
    ?assertEqual(
        [{check_duplicate_keys, true}],
        bondy_wamp_json:validate_opts([{check_duplicate_keys, true}])
    ),
    ?assertEqual(
        [{check_duplicate_keys, false}],
        bondy_wamp_json:validate_opts([{check_duplicate_keys, false}])
    ),

    %% Invalid options should error
    ?assertError(
        badarg,
        bondy_wamp_json:validate_opts([{check_duplicate_keys, not_bool}])
    ),

    %% `float_format` is no longer read. A configuration from an earlier
    %% release that sets it fails, whatever the value, with an error that
    %% names the option; `encode/2` raises the same.
    lists:foreach(
        fun(Format) ->
            ?assertError(
                {removed_option, float_format},
                bondy_wamp_json:validate_opts([{float_format, Format}])
            ),
            ?assertError(
                {removed_option, float_format},
                bondy_wamp_json:encode(1.0, [{float_format, Format}])
            )
        end,
        [[{decimals, 16}], [short], [compact, {decimals, 4}], [foo]]
    ).

test_roundtrip(_) ->
    ?assertEqual(1, bondy_wamp_json:decode(bondy_wamp_json:encode(1))),
    ?assertEqual(
        <<"text">>, bondy_wamp_json:decode(bondy_wamp_json:encode(<<"text">>))
    ),
    ?assertEqual(true, bondy_wamp_json:decode(bondy_wamp_json:encode(true))),
    ?assertEqual(false, bondy_wamp_json:decode(bondy_wamp_json:encode(false))),
    ?assertEqual(
        undefined, bondy_wamp_json:decode(bondy_wamp_json:encode(undefined))
    ),

    List = [1, 2, 3, <<"hello">>, true, undefined],
    ?assertEqual(List, bondy_wamp_json:decode(bondy_wamp_json:encode(List))),

    Map = #{<<"key1">> => 1, <<"key2">> => <<"value">>, <<"key3">> => true},
    ?assertEqual(Map, bondy_wamp_json:decode(bondy_wamp_json:encode(Map))),

    Nested = [
        1,
        #{<<"a">> => [2, 3, #{<<"b">> => 4}]},
        [5, 6],
        undefined
    ],
    ?assertEqual(
        Nested, bondy_wamp_json:decode(bondy_wamp_json:encode(Nested))
    ),

    %% Partial encode/decode roundtrip (decode_head strips leading comma from tail)
    FullArray = [1, 2, [3, 4], #{<<"k">> => 5}],
    {Head, Tail} = bondy_wamp_json:decode_head(
        bondy_wamp_json:encode(FullArray), 2
    ),
    ?assertEqual([1, 2], Head),
    ?assertEqual(<<"[3,4],{\"k\":5}]">>, Tail),
    TailDecoded = bondy_wamp_json:decode_tail(Tail),
    ?assertEqual(FullArray, Head ++ TailDecoded),

    %% Encode with tail roundtrip (with leading comma)
    Elements = [1, 2],
    OriginalTail = <<",3,4,5]">>,
    Encoded = iolist_to_binary(
        bondy_wamp_json:encode_with_tail(Elements, OriginalTail)
    ),
    ?assertEqual([1, 2, 3, 4, 5], bondy_wamp_json:decode(Encoded)),

    %% Encode with tail roundtrip (without leading comma, from decode_head)
    {Head2, Tail2} = bondy_wamp_json:decode_head(<<"[10,20,[30],{}]">>, 2),
    Encoded2 = iolist_to_binary(bondy_wamp_json:encode_with_tail(Head2, Tail2)),
    %% The empty ArgumentsKw is not kept.
    ?assertEqual([10, 20, [30]], bondy_wamp_json:decode(Encoded2)).

test_error_cases(_) ->
    ?assertError(_, bondy_wamp_json:decode(<<"{invalid}">>)),
    ?assertError(_, bondy_wamp_json:decode(<<"[1,2,">>)),
    ?assertError(_, bondy_wamp_json:decode(<<"not json">>)),

    %% decode_head with invalid input
    ?assertError(_, bondy_wamp_json:decode_head(<<"{}">>, 1)),
    ?assertError(_, bondy_wamp_json:decode_head(<<"test">>, 1)),
    ?assertError(_, bondy_wamp_json:decode_head(<<"[1,2]">>, -1)),
    ?assertError(_, bondy_wamp_json:decode_head(<<"[1,2]">>, 0)).

test_decode_invalid_json_is_badarg(_) ->
    Opts = [{decoders, #{null => undefined}}],
    _ = [
        begin
            ?assertError(badarg, bondy_wamp_json:decode(Bin, []), Bin),
            ?assertError(badarg, bondy_wamp_json:decode(Bin, Opts), Bin)
        end
     || Bin <- [~"[", ~"[1]x", ~"[tru]", ~"{\"a\"}", ~"\"\\q\"", ~"[1] [2]"]
    ],
    ?assertError(badarg, bondy_wamp_json:decode_head(~"[48,1,{]", 2)),
    ok.

%% Bytes that are not UTF-8 leave as the WAMP string for binary data and come
%% back as the same bytes, as an element, a map value and a map key, and in
%% the payload a partial decode keeps. A string that starts with NUL and is
%% not Base64 stays a string.
bytes_are_a_nul_and_base64_string(_) ->
    Bytes = <<255, 254, 0>>,
    Opts = bondy_wamp_json:decode_opts(),
    Wamp = [{wamp_binary, true}],

    ?assertEqual(~B(["\u0000//4A"]), bondy_wamp_json:encode([Bytes], Wamp)),
    ?assertEqual(
        ~B({"\u0000//4A":"\u0000//4A"}),
        bondy_wamp_json:encode(#{Bytes => Bytes}, Wamp)
    ),
    ?assertEqual(
        [Bytes, #{Bytes => Bytes}],
        bondy_wamp_json:decode(
            bondy_wamp_json:encode([Bytes, #{Bytes => Bytes}], Wamp), Opts
        )
    ),

    %% Text that starts with NUL would be read as bytes, so it is sent as
    %% bytes.
    ?assertEqual(
        ~B(["\u0000AEFC"]), bondy_wamp_json:encode([<<0, "AB">>], Wamp)
    ),

    {[36, 1, 2, #{}], Tail} = bondy_wamp_json:decode_head(
        ~B([36,1,2,{},["\u0000//4A"],{"k":"\u0000//4A"}]), 4
    ),
    ?assertEqual(
        [[Bytes], #{~"k" => Bytes}], bondy_wamp_json:decode_tail(Tail)
    ),
    ?assertEqual(
        [Bytes, ~"a"],
        bondy_wamp_json:decode_head(~B(["\u0000//4A","a"]), 2)
    ),

    lists:foreach(
        fun(Text) ->
            JSON = iolist_to_binary(json:encode([Text])),
            ?assertEqual([Text], bondy_wamp_json:decode(JSON, Opts))
        end,
        [
            <<0, "//4">>,
            <<0, "//4A=">>,
            <<0, "=//4">>,
            <<0, "a b ">>,
            <<0, "é"/utf8>>
        ]
    ).

%% The module also serves JSON that is not a WAMP message: without the WAMP
%% options a binary that is not UTF-8 is refused, and a string in the WAMP
%% form is left as it is.
only_wamp_decoding_reads_the_binary_form(_) ->
    ?assertError({invalid_byte, 255}, bondy_wamp_json:encode([<<255>>])),
    ?assertEqual(
        [<<0, "//4A">>], bondy_wamp_json:decode(~B(["\u0000//4A"]))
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
                bondy_wamp_json:encode([36, 1, 2, Details | Payload], Opts)
            ),
            {[36, 1, 2, _] = Head, Tail} = bondy_wamp_json:decode_head(Full, 4),
            ?assertEqual(
                Full,
                iolist_to_binary(
                    bondy_wamp_json:encode_with_tail(
                        [36, 1, 2, Details], Tail, Opts
                    )
                )
            ),
            ?assertEqual(
                Full,
                iolist_to_binary(
                    bondy_wamp_json:encode_with_tail(Head, Tail, Opts)
                )
            )
        end,
        [
            [{wamp_binary, true}],
            [{wamp_binary, true}, {check_duplicate_keys, true}]
        ]
    ).
