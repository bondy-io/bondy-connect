%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_cbor).

-moduledoc """
A utility module that offers partial encoding/decoding and some customisation
options over the `bondy_cbor` module.
""".

-include("bondy_wamp.hrl").

-define(DEFAULT_ENCODE_OPTS, []).
%% Map both CBOR null and undefined to Erlang undefined for JSON compatibility
-define(DECODERS, #{null => undefined, undefined => undefined}).
-define(DEFAULT_DECODE_OPTS, [{decoders, ?DECODERS}]).

%% CBOR major types
-define(CBOR_UINT, 0).
-define(CBOR_NEGINT, 1).
-define(CBOR_BYTES, 2).
-define(CBOR_TEXT, 3).
-define(CBOR_ARRAY, 4).
-define(CBOR_MAP, 5).
-define(CBOR_TAG, 6).
-define(CBOR_SIMPLE, 7).

-type encode_opt() :: {check_duplicate_keys, boolean()}.

-type decode_opt() :: {decoders, bondy_cbor:decoders()}.

-export([decode/1]).
-export([decode/2]).
-export([decode_opts/0]).
-export([decode_head/2]).
-export([decode_tail/2]).
-export([encode/1]).
-export([encode/2]).
-export([encode_with_tail/4]).
-export([kept_tail/1]).
-export([try_decode/1]).
-export([try_decode/2]).
-export([validate_opts/1]).

%% =============================================================================
%% API
%% =============================================================================

-spec encode(any()) -> binary().

encode(Term) ->
    Opts = bondy_wamp_config:get([cbor, encode_opts], ?DEFAULT_ENCODE_OPTS),
    encode(Term, Opts).

-spec encode(any(), [encode_opt()]) -> iodata() | binary().

encode(Term, Opts) ->
    do_encode(Term, Opts).

-doc """
Encodes a list of elements (WAMP message) together with a tail and its element
count, both obtained previously using `decode_head/2` (or `kept_tail/1`).

The elements are encoded as `encode/2` encodes them with `Opts`, so a message
reads the same whether its payload was decoded or not.
""".
-spec encode_with_tail(
    Elements :: [term(), ...],
    Tail :: binary(),
    Count :: 1..2,
    Opts :: [encode_opt()]
) -> iodata().

encode_with_tail([_ | _] = Elements, TailBin, Count, Opts) when
    is_binary(TailBin), (Count =:= 1 orelse Count =:= 2)
->
    %% Returned as iodata: flattening would copy the (potentially large)
    %% tail payload once per subscriber, and every consumer accepts
    %% iodata.
    Encode = encoder(Opts),
    [
        encode_array_header(length(Elements) + Count),
        [bondy_cbor:encode(E, Encode) || E <- Elements],
        TailBin
    ].

-spec decode(binary()) -> term() | no_return().

decode(Term) ->
    decode(Term, ?DEFAULT_DECODE_OPTS).

-spec decode(binary(), [decode_opt()]) -> term() | no_return().

decode(Term, Opts) ->
    do_decode(Term, Opts).

-doc """
The options a WAMP message is decoded with. A null decodes as `undefined`,
as it does in `bondy_msgpack`.
""".
-spec decode_opts() -> [decode_opt()].

decode_opts() ->
    ?DEFAULT_DECODE_OPTS.

-doc """
Decodes only the first N control elements from WAMP messages containing payloads,
keeping the rest as binary.

The rest must complete the frame's array with the WAMP `Arguments` list and
`ArgumentsKw` map, each optional, and nothing may follow the array. Otherwise,
or if `Bin` is not one CBOR array, the call raises `badarg`. The router sends the rest on as received, so it parses it once
here and discards the result. The rest of an indefinite-length array is
returned without its break byte.

An empty `Arguments` list and an empty `ArgumentsKw` map are not kept, as WAMP
recommends and as the encoder of a decoded message does: with nothing left the
call returns the elements alone, and with an empty `ArgumentsKw` the rest is the
`Arguments` list only, in the bytes it arrived in. An empty `Arguments` list
stays before an `ArgumentsKw` that is not empty.

With a rest, the call also returns the number of items in it: 1 (`Arguments`)
or 2 (`Arguments` and `ArgumentsKw`), which `encode_with_tail/4` and
`decode_tail/2` take.
""".
-spec decode_head(binary(), pos_integer()) ->
    [term()] | {[term()], binary(), 1..2}.

decode_head(Bin, NumElements) when
    is_binary(Bin), is_integer(NumElements), NumElements > 0
->
    case parse_array_header(Bin) of
        {ok, ArrayLen, Rest} ->
            decode_n_elements(Rest, NumElements, ArrayLen, []);
        {indefinite, Rest} ->
            decode_n_elements_indefinite(Rest, NumElements, []);
        error ->
            error(badarg)
    end;
decode_head(Bin, NumElements) ->
    error(
        bondy_connect_error:new(badarg, #{
            details => #{1 => Bin, 2 => NumElements}
        })
    ).

-doc """
Decodes a tail and its element count, obtained from `decode_head/2` or
`kept_tail/1`, into the payload list, with the options of `decode_opts/0`.
Raises `badarg` if `Tail` is not `Count` well-formed CBOR items.
""".
-spec decode_tail(Tail :: binary(), Count :: 1..2) -> list() | no_return().

decode_tail(Bin, Count) when
    is_binary(Bin), (Count =:= 1 orelse Count =:= 2)
->
    do_decode(
        <<(encode_array_header(Count))/binary, Bin/binary>>,
        ?DEFAULT_DECODE_OPTS
    ).

-doc """
Returns the part of a tail that `decode_head/2` keeps, with its item count,
for a tail that arrived without that check: a partial stored or relayed by
another router, which keeps no count.

The tail must pass the check `decode_head/2` applies to a frame's payload: one
or two well-formed CBOR items and nothing after them, the first a list and the
second, if present, a map. Otherwise the call returns `error`. Empty items are
dropped as `decode_head/2` drops them, so a tail another router kept with them
reads as one that ingress keeps here; with nothing left the call returns
`{ok, none}`. It decodes the tail once.
""".
-spec kept_tail(Tail :: binary()) -> {ok, {binary(), 1..2} | none} | error.

kept_tail(Bin) when is_binary(Bin) ->
    try
        Items = tail_items(Bin, []),
        case check_payload(Items) of
            none ->
                {ok, none};
            all ->
                {ok, {Bin, length(Items)}};
            arguments ->
                {ok, Args, _} = skip_cbor_value(Bin),
                {ok, {Args, 1}}
        end
    catch
        error:badarg -> error
    end.

try_decode(Term) ->
    try_decode(Term, []).

try_decode(Term, Opts) ->
    try
        {ok, decode(Term, Opts)}
    catch
        error:Reason ->
            {error, Reason}
    end.

validate_opts(List) when is_list(List) ->
    lists:map(fun validate_opt/1, List).

%% =============================================================================
%% PRIVATE
%% =============================================================================

validate_opt({check_duplicate_keys, Arg} = Term) ->
    is_boolean(Arg) orelse
        error(badarg, {check_duplicate_keys, Arg}),
    Term;
validate_opt({datetime_format, _Opts} = Term) ->
    %% TODO
    Term;
validate_opt(Term) ->
    Term.

%% @private
do_encode(Term, Opts) ->
    iolist_to_binary(bondy_cbor:encode(Term, encoder(Opts))).

%% @private
%% The encode rules, shared by `do_encode/2` and `encode_with_tail/4`.
encoder(Opts) ->
    ValidatedOpts = validate_opts(Opts),
    Checked = key_value:get(check_duplicate_keys, ValidatedOpts, false),

    fun
        (undefined, _Encode) ->
            %% Encode undefined as CBOR null for JSON compatibility
            <<16#F6>>;
        ({{Y, M, D}, {H, Mi, S}}, _Encode) when
            ?IS_DATETIME(Y, M, D, H, Mi, S)
        ->
            bondy_cbor:encode_string(
                bondy_wamp_encoding:format_datetime({{Y, M, D}, {H, Mi, S}})
            );
        ([{K, _} | _] = Value, Encode) when ?IS_KEY_VALUE_KEY(K) ->
            case {bondy_wamp_encoding:is_key_value_list(Value), Checked} of
                {true, true} ->
                    bondy_cbor:encode_key_value_list_checked(Value, Encode);
                {true, false} ->
                    bondy_cbor:encode_key_value_list(Value, Encode);
                {false, _} ->
                    bondy_cbor:encode_value(Value, Encode)
            end;
        (Bin, _Encode) when is_binary(Bin) ->
            encode_binary(Bin);
        (Value, Encode) ->
            bondy_cbor:encode_value(Value, Encode)
    end.

%% @private
%% WAMP's CBOR serialization carries strings as CBOR text strings (major type
%% 3), and clients look values up by them -- a CHALLENGE's AuthMethod, a dict
%% key. Erlang has one type for both text and bytes, so a binary that is valid
%% UTF-8 is sent as text, and anything else as a byte string (major type 2).
%% This matches what a JSON client sees, where every binary is a string.
encode_binary(Bin) ->
    case unicode:characters_to_binary(Bin) of
        Bin -> bondy_cbor:encode_string(Bin);
        _ -> bondy_cbor:encode_binary(Bin)
    end.

%% @private
do_decode(Term, []) ->
    well_formed(fun() -> bondy_cbor:decode(Term) end);
do_decode(Term, Opts) ->
    Decoders = key_value:get(decoders, Opts, #{}),
    case well_formed(fun() -> bondy_cbor:decode(Term, ok, Decoders) end) of
        {Value, ok, <<>>} -> Value;
        {_, ok, <<_, _/binary>>} -> error(badarg)
    end.

%% @private
%% `bondy_cbor` raises only these on input that is not one well-formed CBOR
%% item (`bondy_cbor:decode/1` doc, `prop_bondy_cbor`).
well_formed(Decode) ->
    try
        Decode()
    catch
        error:incomplete -> error(badarg);
        error:trailing_bytes -> error(badarg);
        error:unexpected_break -> error(badarg);
        error:{invalid_ai, _} -> error(badarg);
        error:{invalid_indefinite_chunk, _} -> error(badarg);
        error:{invalid_simple_value, _} -> error(badarg)
    end.

%% =============================================================================
%% PRIVATE: CBOR PARSING HELPERS
%% =============================================================================

%% @private
parse_array_header(<<?CBOR_ARRAY:3, Info:5, Rest/binary>>) when Info < 24 ->
    {ok, Info, Rest};
parse_array_header(<<?CBOR_ARRAY:3, 24:5, Len:8, Rest/binary>>) ->
    {ok, Len, Rest};
parse_array_header(<<?CBOR_ARRAY:3, 25:5, Len:16, Rest/binary>>) ->
    {ok, Len, Rest};
parse_array_header(<<?CBOR_ARRAY:3, 26:5, Len:32, Rest/binary>>) ->
    {ok, Len, Rest};
parse_array_header(<<?CBOR_ARRAY:3, 27:5, Len:64, Rest/binary>>) ->
    {ok, Len, Rest};
parse_array_header(<<?CBOR_ARRAY:3, 31:5, Rest/binary>>) ->
    {indefinite, Rest};
parse_array_header(Bin) when is_binary(Bin) ->
    error.

%% @private
encode_array_header(Len) when Len < 24 ->
    Byte = (?CBOR_ARRAY bsl 5) bor Len,
    <<Byte>>;
encode_array_header(Len) when Len < 256 ->
    Byte = (?CBOR_ARRAY bsl 5) bor 24,
    <<Byte, Len:8>>;
encode_array_header(Len) when Len < 65536 ->
    Byte = (?CBOR_ARRAY bsl 5) bor 25,
    <<Byte, Len:16>>;
encode_array_header(Len) when Len < 4294967296 ->
    Byte = (?CBOR_ARRAY bsl 5) bor 26,
    <<Byte, Len:32>>;
encode_array_header(Len) ->
    Byte = (?CBOR_ARRAY bsl 5) bor 27,
    <<Byte, Len:64>>.

%% @private
decode_n_elements(<<>>, _N, 0, Acc) ->
    lists:reverse(Acc);
decode_n_elements(Rest, 0, Remaining, Acc) ->
    payload(encode_array_header(Remaining), Rest, Rest, Acc);
decode_n_elements(<<>>, _N, _ArrayLen, _Acc) ->
    error(badarg);
decode_n_elements(Bin, N, ArrayLen, Acc) when N > 0, ArrayLen > 0 ->
    {Element, Rest} = decode_element(Bin),
    decode_n_elements(Rest, N - 1, ArrayLen - 1, [Element | Acc]);
decode_n_elements(<<_, _/binary>>, _N, 0, _Acc) ->
    error(badarg).

%% @private
decode_n_elements_indefinite(<<16#ff>>, _N, Acc) ->
    lists:reverse(Acc);
decode_n_elements_indefinite(<<16#ff, _, _/binary>>, _N, _Acc) ->
    error(badarg);
decode_n_elements_indefinite(Rest, 0, Acc) ->
    Tail = binary:part(Rest, 0, byte_size(Rest) - 1),
    payload(<<16#9f>>, Rest, Tail, Acc);
decode_n_elements_indefinite(Bin, N, Acc) when N > 0 ->
    {Element, Rest} = decode_element(Bin),
    decode_n_elements_indefinite(Rest, N - 1, [Element | Acc]).

%% @private
decode_element(Bin) ->
    {Element, ok, Rest} = well_formed(fun() ->
        bondy_cbor:decode(Bin, ok, ?DECODERS)
    end),
    {Element, Rest}.

%% @private
%% The decoded elements `Acc`, with the part of the tail to send on and its
%% item count if there is one. `Rest` completes the array that `Header` opens,
%% and `Tail` is its elements.
payload(Header, Rest, Tail, Acc) ->
    case
        well_formed(fun() ->
            bondy_cbor:decode(<<Header/binary, Rest/binary>>, ok, #{})
        end)
    of
        {Payload, ok, <<>>} ->
            case check_payload(Payload) of
                none ->
                    lists:reverse(Acc);
                all ->
                    {lists:reverse(Acc), Tail, length(Payload)};
                arguments ->
                    {ok, Args, _} = skip_cbor_value(Tail),
                    {lists:reverse(Acc), Args, 1}
            end;
        {_, ok, <<_, _/binary>>} ->
            error(badarg)
    end.

%% @private
%% The items of a tail, at most two (a WAMP payload), or `badarg`.
tail_items(Bin, Acc) when length(Acc) < 2 ->
    case well_formed(fun() -> bondy_cbor:decode(Bin, ok, #{}) end) of
        {Item, ok, <<>>} -> lists:reverse([Item | Acc]);
        {Item, ok, Rest} -> tail_items(Rest, [Item | Acc])
    end;
tail_items(_, _) ->
    error(badarg).

%% @private
%% Which elements of a payload to send on.
check_payload([]) ->
    none;
check_payload([[]]) ->
    none;
check_payload([Args]) when is_list(Args) ->
    all;
check_payload([[], KwArgs]) when map_size(KwArgs) =:= 0 ->
    none;
check_payload([Args, KwArgs]) when is_list(Args), map_size(KwArgs) =:= 0 ->
    arguments;
check_payload([Args, KwArgs]) when is_list(Args), is_map(KwArgs) ->
    all;
check_payload(L) when is_list(L) ->
    error(badarg).

%% @private
skip_cbor_value(<<>>) ->
    error;
skip_cbor_value(<<MajorAndInfo, Rest/binary>> = Bin) ->
    Major = MajorAndInfo bsr 5,
    Info = MajorAndInfo band 16#1f,

    case Major of
        ?CBOR_UINT ->
            skip_uint(Bin, Info, Rest);
        ?CBOR_NEGINT ->
            skip_uint(Bin, Info, Rest);
        ?CBOR_BYTES ->
            skip_bytes_or_text(Bin, Info, Rest);
        ?CBOR_TEXT ->
            skip_bytes_or_text(Bin, Info, Rest);
        ?CBOR_ARRAY ->
            skip_array(Bin, Info, Rest);
        ?CBOR_MAP ->
            skip_map(Bin, Info, Rest);
        ?CBOR_TAG ->
            skip_tag(Bin, Info, Rest);
        ?CBOR_SIMPLE ->
            skip_simple(Bin, Info, Rest)
    end.

%% @private
skip_uint(Bin, Info, Rest) when Info < 24 ->
    {ok, binary:part(Bin, 0, 1), Rest};
skip_uint(Bin, 24, Rest) ->
    <<_:8, Rest2/binary>> = Rest,
    {ok, binary:part(Bin, 0, 2), Rest2};
skip_uint(Bin, 25, Rest) ->
    <<_:16, Rest2/binary>> = Rest,
    {ok, binary:part(Bin, 0, 3), Rest2};
skip_uint(Bin, 26, Rest) ->
    <<_:32, Rest2/binary>> = Rest,
    {ok, binary:part(Bin, 0, 5), Rest2};
skip_uint(Bin, 27, Rest) ->
    <<_:64, Rest2/binary>> = Rest,
    {ok, binary:part(Bin, 0, 9), Rest2};
skip_uint(_, _, _) ->
    error.

%% @private
skip_bytes_or_text(Bin, Info, Rest) when Info < 24 ->
    case Rest of
        <<_:Info/binary, Rest2/binary>> ->
            Len = 1 + Info,
            {ok, binary:part(Bin, 0, Len), Rest2};
        _ ->
            error
    end;
skip_bytes_or_text(Bin, 24, Rest) ->
    <<DataLen:8, Data/binary>> = Rest,
    case Data of
        <<_:DataLen/binary, Rest2/binary>> ->
            Len = 2 + DataLen,
            {ok, binary:part(Bin, 0, Len), Rest2};
        _ ->
            error
    end;
skip_bytes_or_text(Bin, 25, Rest) ->
    <<DataLen:16, Data/binary>> = Rest,
    case Data of
        <<_:DataLen/binary, Rest2/binary>> ->
            Len = 3 + DataLen,
            {ok, binary:part(Bin, 0, Len), Rest2};
        _ ->
            error
    end;
skip_bytes_or_text(Bin, 26, Rest) ->
    <<DataLen:32, Data/binary>> = Rest,
    case Data of
        <<_:DataLen/binary, Rest2/binary>> ->
            Len = 5 + DataLen,
            {ok, binary:part(Bin, 0, Len), Rest2};
        _ ->
            error
    end;
skip_bytes_or_text(Bin, 27, Rest) ->
    <<DataLen:64, Data/binary>> = Rest,
    case Data of
        <<_:DataLen/binary, Rest2/binary>> ->
            Len = 9 + DataLen,
            {ok, binary:part(Bin, 0, Len), Rest2};
        _ ->
            error
    end;
skip_bytes_or_text(Bin, 31, Rest) ->
    skip_until_break(Rest, 1, Bin);
skip_bytes_or_text(_, _, _) ->
    error.

%% @private
skip_array(Bin, Info, Rest) when Info < 24 ->
    skip_n_values(Rest, Info, 1, Bin);
skip_array(Bin, 24, Rest) ->
    <<ArrayLen:8, Rest2/binary>> = Rest,
    skip_n_values(Rest2, ArrayLen, 2, Bin);
skip_array(Bin, 25, Rest) ->
    <<ArrayLen:16, Rest2/binary>> = Rest,
    skip_n_values(Rest2, ArrayLen, 3, Bin);
skip_array(Bin, 26, Rest) ->
    <<ArrayLen:32, Rest2/binary>> = Rest,
    skip_n_values(Rest2, ArrayLen, 5, Bin);
skip_array(Bin, 27, Rest) ->
    <<ArrayLen:64, Rest2/binary>> = Rest,
    skip_n_values(Rest2, ArrayLen, 9, Bin);
skip_array(Bin, 31, Rest) ->
    skip_until_break(Rest, 1, Bin);
skip_array(_, _, _) ->
    error.

%% @private
skip_map(Bin, Info, Rest) when Info < 24 ->
    %% Map has Info pairs, so 2*Info values
    skip_n_values(Rest, Info * 2, 1, Bin);
skip_map(Bin, 24, Rest) ->
    <<MapLen:8, Rest2/binary>> = Rest,
    skip_n_values(Rest2, MapLen * 2, 2, Bin);
skip_map(Bin, 25, Rest) ->
    <<MapLen:16, Rest2/binary>> = Rest,
    skip_n_values(Rest2, MapLen * 2, 3, Bin);
skip_map(Bin, 26, Rest) ->
    <<MapLen:32, Rest2/binary>> = Rest,
    skip_n_values(Rest2, MapLen * 2, 5, Bin);
skip_map(Bin, 27, Rest) ->
    <<MapLen:64, Rest2/binary>> = Rest,
    skip_n_values(Rest2, MapLen * 2, 9, Bin);
skip_map(Bin, 31, Rest) ->
    skip_until_break(Rest, 1, Bin);
skip_map(_, _, _) ->
    error.

%% @private
skip_tag(Bin, Info, Rest) ->
    {_HeaderLen, Rest2} =
        case Info of
            I when I < 24 ->
                {1, Rest};
            24 ->
                <<_:8, R/binary>> = Rest,
                {2, R};
            25 ->
                <<_:16, R/binary>> = Rest,
                {3, R};
            26 ->
                <<_:32, R/binary>> = Rest,
                {5, R};
            27 ->
                <<_:64, R/binary>> = Rest,
                {9, R};
            _ ->
                {0, error}
        end,

    case Rest2 of
        error ->
            error;
        _ ->
            case skip_cbor_value(Rest2) of
                {ok, _ValueBin, Rest3} ->
                    TotalLen = byte_size(Bin) - byte_size(Rest3),
                    {ok, binary:part(Bin, 0, TotalLen), Rest3};
                error ->
                    error
            end
    end.

%% @private
skip_simple(Bin, Info, Rest) when Info < 24 ->
    {ok, binary:part(Bin, 0, 1), Rest};
skip_simple(Bin, 24, Rest) ->
    <<_:8, Rest2/binary>> = Rest,
    {ok, binary:part(Bin, 0, 2), Rest2};
skip_simple(Bin, 25, Rest) ->
    <<_:16, Rest2/binary>> = Rest,
    {ok, binary:part(Bin, 0, 3), Rest2};
skip_simple(Bin, 26, Rest) ->
    <<_:32, Rest2/binary>> = Rest,
    {ok, binary:part(Bin, 0, 5), Rest2};
skip_simple(Bin, 27, Rest) ->
    <<_:64, Rest2/binary>> = Rest,
    {ok, binary:part(Bin, 0, 9), Rest2};
skip_simple(_, _, _) ->
    error.

%% @private
skip_n_values(Rest, 0, _HeaderLen, OrigBin) ->
    TotalLen = byte_size(OrigBin) - byte_size(Rest),
    {ok, binary:part(OrigBin, 0, TotalLen), Rest};
skip_n_values(Bin, N, HeaderLen, OrigBin) when N > 0 ->
    case skip_cbor_value(Bin) of
        {ok, _ValueBin, Rest} ->
            skip_n_values(Rest, N - 1, HeaderLen, OrigBin);
        error ->
            error
    end.

%% @private
skip_until_break(<<16#ff, Rest/binary>>, _HeaderLen, OrigBin) ->
    TotalLen = byte_size(OrigBin) - byte_size(Rest),
    {ok, binary:part(OrigBin, 0, TotalLen), Rest};
skip_until_break(Bin, HeaderLen, OrigBin) ->
    case skip_cbor_value(Bin) of
        {ok, _ValueBin, Rest} ->
            skip_until_break(Rest, HeaderLen, OrigBin);
        error ->
            error
    end.
