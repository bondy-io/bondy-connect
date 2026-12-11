%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_json).

-moduledoc """
A utility module that offers partial encoding/decoding and some customisation
options over the Erlang `json` module.

## Binary data

JSON has no type for bytes. WAMP defines a conversion for its JSON
serialization: bytes travel as a string that starts with the character
`\u0000`, followed by the Base64 text of the bytes.

The conversion applies to WAMP messages only. With the encode option
`{wamp_binary, true}` a binary that is valid UTF-8 is written as a JSON string
and any other binary in the WAMP form; without it, a binary that is not valid
UTF-8 raises `{invalid_byte, Byte}` or `unexpected_end`, as it does in `json`.
`decode_opts/0`, `decode_head/2` and `decode_tail/1` read a string in the WAMP
form back to the bytes; `decode/1,2` do not, unless the caller passes the
options of `decode_opts/0`. `bondy_wamp_encoding` sets both.

Erlang has one type for text and for bytes, so bytes that are also valid UTF-8
are written as text, unless the first byte is 0.

## Floats

Floats are written as OTP `json` writes them: the shortest text that reads
back as the same double. There is no option to change it.
`prop_bondy_wamp_json:prop_a_float_survives_json/0` checks that random finite
doubles, drawn over every exponent including denormals, read back as
themselves.
""".

-include("bondy_wamp.hrl").

-define(DECODERS, #{null => undefined}).
-define(DEFAULT_DECODE_OPTS, [{decoders, ?DECODERS}]).
-define(IS_BASE64(C),
    ((C >= $A andalso C =< $Z) orelse
        (C >= $a andalso C =< $z) orelse
        (C >= $0 andalso C =< $9) orelse
        C =:= $+ orelse C =:= $/)
).
-define(WAMP_DECODE_OPTS, [
    {decoders, #{null => undefined, string => fun decode_string/1}}
]).

-type encode_opt() ::
    {check_duplicate_keys, boolean()}
    | {wamp_binary, boolean()}.

-type decode_opt() :: {decoders, json:decoders()}.

-export_type([decode_opt/0]).

-export([decode/1]).
-export([decode/2]).
-export([decode_opts/0]).
-export([decode_head/2]).
-export([decode_tail/1]).
-export([decode_tail/2]).
-export([encode/1]).
-export([encode/2]).
-export([encode_with_tail/2]).
-export([encode_with_tail/3]).
-export([kept_tail/1]).
-export([try_decode/1]).
-export([try_decode/2]).
-export([validate_opts/1]).

%% =============================================================================
%% API
%% =============================================================================

-spec encode(any()) -> binary().

encode(Term) ->
    do_encode(Term, []).

-spec encode(any(), [encode_opt()]) -> iodata() | binary().

encode(Term, Opts) ->
    do_encode(Term, Opts).

-doc """
Encodes a list of elements (WAMP message) together with a tail obtained
previously using `decode_head/2`, with no encode options.
""".
-spec encode_with_tail(Elements :: [term(), ...], Tail :: binary()) -> iodata().

encode_with_tail(Elements, TailBin) ->
    encode_with_tail(Elements, TailBin, []).

-doc """
Encodes a list of elements (WAMP message) together with a tail obtained
previously using `decode_head/2`.

The elements are encoded as `encode/2` encodes them with `Opts`, so a message
reads the same whether its payload was decoded or not.
""".
-spec encode_with_tail(
    Elements :: [term(), ...], Tail :: binary(), Opts :: [encode_opt()]
) -> iodata().

%% Returns iodata: flattening would copy the (potentially large) tail
%% payload once per subscriber, and every consumer (gen_tcp/ssl sends,
%% Cowboy frames) accepts iodata.
%%
%% The head is encoded element by element: no copy of the encoded head, and
%% no reliance on where OTP `json` puts the closing `]` in its iodata, which
%% it does not document. A head whose first element is a key-value pair is
%% refused (`json` raises `unsupported_type` on the tuple); `encode/2` would
%% write that list as an object.
encode_with_tail([First | Rest], TailBin, Opts) when is_binary(TailBin) ->
    Encode = encoder(Opts),
    Open = [
        $[,
        json:encode(First, Encode)
        | [[$,, json:encode(E, Encode)] || E <- Rest]
    ],
    with_tail(Open, TailBin).

with_tail(Open, <<",", _/binary>> = Tail) ->
    [Open, Tail];
with_tail(Open, <<"]", _/binary>> = Tail) ->
    [Open, Tail];
with_tail(Open, Tail) ->
    [Open, ",", Tail].

-doc """
Decodes one JSON value with the configured decode options.

Raises `badarg` if the input is not one JSON value.
""".
-spec decode(binary()) -> term() | no_return().

decode(Term) ->
    decode(Term, ?DEFAULT_DECODE_OPTS).

-doc """
Decodes one JSON value with `Opts`.

Raises `badarg` if the input is not one JSON value.
""".
-spec decode(binary(), [decode_opt()]) -> term() | no_return().

decode(Term, Opts) ->
    do_decode(Term, Opts).

-doc """
The options a WAMP message is decoded with. A null decodes as `undefined`,
as it does in `bondy_msgpack`, and a string in the WAMP form for binary data
decodes as the bytes.
""".
-spec decode_opts() -> [decode_opt()].

decode_opts() ->
    ?WAMP_DECODE_OPTS.

-doc """
Decodes only the first N control elements WAMP messages containing payloads,
keeping the rest as binary.

The rest must complete the frame as a JSON array whose remaining elements are
the WAMP `Arguments` list and `ArgumentsKw` object, each optional, or the call
raises `badarg`. The router sends the rest on as received, so it parses it once
here and discards the result.

An empty `Arguments` list and an empty `ArgumentsKw` object are not kept, as
WAMP recommends and as the encoder of a decoded message does: with nothing left
the call returns the elements alone, and with an empty `ArgumentsKw` the rest is
the `Arguments` list only, in the bytes it arrived in. An empty `Arguments`
list stays before an `ArgumentsKw` that is not empty.
""".
decode_head(<<"[", Rest/binary>>, NumElements) when
    is_integer(NumElements), NumElements > 0
->
    case extract_elements(Rest, NumElements, []) of
        {Elements, <<"]">>} ->
            Elements;
        {Elements, Tail} ->
            case payload(Tail) of
                none -> Elements;
                Payload -> {Elements, Payload}
            end
    end;
decode_head(Term, NumElements) ->
    error(
        bondy_connect_error:new(badarg, #{
            details => #{1 => Term, 2 => NumElements}
        })
    ).

-doc """
Returns the part of `Tail` that `decode_head/2` keeps, for a tail that arrived
without that check: a partial stored or relayed by another router.

`Tail` must pass the check `decode_head/2` applies to a frame's payload: it
completes a JSON array whose remaining elements are an `Arguments` list and an
`ArgumentsKw` object, each optional. Otherwise the call returns `error`. Empty
ones are dropped as `decode_head/2` drops them, so a tail another router kept
with them reads as one that ingress keeps here; with nothing left the call
returns `{ok, none}`. It decodes the tail once.
""".
-spec kept_tail(binary()) -> {ok, binary() | none} | error.

kept_tail(Tail) when is_binary(Tail) ->
    try payload(Tail) of
        Kept -> {ok, Kept}
    catch
        error:badarg -> error
    end.

%% @private
%% The part of `Tail` to send on, or `none`.
payload(Tail) ->
    case do_decode(iolist_to_binary(with_tail(~"[0", Tail)), []) of
        [0] ->
            none;
        [0, []] ->
            none;
        [0, Args] when is_list(Args) ->
            Tail;
        [0, [], KwArgs] when map_size(KwArgs) =:= 0 ->
            none;
        [0, Args, KwArgs] when is_list(Args), map_size(KwArgs) =:= 0 ->
            arguments(Tail);
        [0, Args, KwArgs] when is_list(Args), is_map(KwArgs) ->
            Tail;
        [0 | _] ->
            error(badarg)
    end.

%% @private
%% The first element of a tail `payload/1` has parsed, closed as the last
%% element of the frame.
arguments(Tail) ->
    Elements =
        case skip_whitespace(Tail) of
            <<",", Rest/binary>> -> skip_whitespace(Rest);
            Rest -> Rest
        end,
    {ok, Args, _} = find_element_end(Elements),
    <<Args/binary, "]">>.

-spec decode_tail(binary()) -> term() | no_return().

decode_tail(Term) ->
    decode_tail(Term, ?WAMP_DECODE_OPTS).

-doc "Decode the JSON tail binary back into Erlang terms.".
-spec decode_tail(binary(), key_value:t()) -> term() | no_return().

decode_tail(<<>>, _) ->
    [];
decode_tail(Bin0, Opts) when is_binary(Bin0) ->
    %% The tail might be one of:
    %% 1. `, elem1, elem2, ...]`  (with leading comma)
    %% 2. `]` (just closing bracket)
    %% 3. `elem1, elem2, ...]` (without comma)

    case skip_whitespace(Bin0) of
        <<>> ->
            [];
        <<",", Rest/binary>> ->
            Bin = <<"[", Rest/binary>>,
            do_decode(Bin, Opts);
        Bin ->
            case binary:part(Bin, byte_size(Bin) - 1, 1) of
                <<"]">> ->
                    do_decode(<<"[", Bin/binary>>, Opts);
                _ ->
                    do_decode(<<"[", Bin/binary, "]">>, Opts)
            end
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

-doc """
Returns `List` if every element is a valid encode option.

Raises `{removed_option, float_format}` for `float_format`, which this release
no longer reads, and `function_clause` for any other unknown option.
""".
-spec validate_opts(list()) -> [encode_opt()].

validate_opts(List) when is_list(List) ->
    lists:map(fun validate_opt/1, List).

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% A node configured for an earlier release can still pass `float_format`
%% (`sys.config`, `advanced.config`); the error names it.
validate_opt({float_format, _}) ->
    error({removed_option, float_format});
validate_opt({check_duplicate_keys, Arg} = Term) ->
    is_boolean(Arg) orelse
        error(badarg, {check_duplicate_keys, Arg}),
    Term;
validate_opt({wamp_binary, Arg} = Term) ->
    is_boolean(Arg) orelse
        error(badarg, {wamp_binary, Arg}),
    Term;
validate_opt({datetime_format, _Opts} = Term) ->
    %% TODO
    Term.

%% @private
do_encode(Term, Opts) ->
    iolist_to_binary(json:encode(Term, encoder(Opts))).

%% @private
%% The encode rules, shared by `do_encode/2` and `encode_with_tail/3`.
encoder(Opts) ->
    _ = validate_opts(Opts),
    Checked = key_value:get(check_duplicate_keys, Opts, false),
    WampBinary = key_value:get(wamp_binary, Opts, false),

    fun
        (undefined, _Encode) ->
            <<"null">>;
        ({{Y, M, D}, {H, Mi, S}}, _Encode) when
            ?IS_DATETIME(Y, M, D, H, Mi, S)
        ->
            json:encode_binary(
                bondy_wamp_encoding:format_datetime({{Y, M, D}, {H, Mi, S}})
            );
        ([{K, _} | _] = Value, Encode) when ?IS_KEY_VALUE_KEY(K) ->
            case {bondy_wamp_encoding:is_key_value_list(Value), Checked} of
                {true, true} ->
                    json:encode_key_value_list_checked(Value, Encode);
                {true, false} ->
                    json:encode_key_value_list(Value, Encode);
                {false, _} ->
                    json:encode_value(Value, Encode)
            end;
        (Bin, _Encode) when is_binary(Bin), WampBinary == true ->
            encode_binary(Bin);
        (Value, Encode) ->
            json:encode_value(Value, Encode)
    end.

%% @private
%% `json:encode_binary/1` raises one of these two on a binary that is not
%% valid UTF-8 (its doc in OTP `json.erl`). The Base64 alphabet needs no JSON
%% escape. A binary that starts with NUL is written as bytes even when it is
%% valid UTF-8, because a peer reads any string that starts with NUL as bytes.
%% `prop_bondy_wamp_json:prop_a_binary_survives_json/0` runs this on arbitrary
%% binaries.
encode_binary(<<0, _/binary>> = Bin) ->
    encode_bytes(Bin);
encode_binary(Bin) ->
    try
        json:encode_binary(Bin)
    catch
        error:{invalid_byte, _} -> encode_bytes(Bin);
        error:unexpected_end -> encode_bytes(Bin)
    end.

%% @private
encode_bytes(Bin) ->
    [<<"\"\\u0000">>, base64:encode(Bin), $"].

%% @private
%% A string that starts with NUL and is not Base64 stays the text it is: the
%% router decodes a payload in the connection process of the peer it sends to
%% (`bondy_wamp_encoding:encode/2`), which must not fail on what another peer
%% sent.
decode_string(<<0, Base64/binary>> = String) ->
    case is_base64(Base64, byte_size(Base64)) of
        true -> base64:decode(Base64);
        false -> String
    end;
decode_string(String) ->
    String.

%% @private
%% RFC 4648 section 4, with padding and with no other character.
is_base64(_, Size) when Size rem 4 =/= 0 ->
    false;
is_base64(<<>>, _) ->
    true;
is_base64(<<A, B, $=, $=>>, _) ->
    ?IS_BASE64(A) andalso ?IS_BASE64(B);
is_base64(<<A, B, C, $=>>, _) ->
    ?IS_BASE64(A) andalso ?IS_BASE64(B) andalso ?IS_BASE64(C);
is_base64(<<A, B, C, D, Rest/binary>>, Size) when
    ?IS_BASE64(A), ?IS_BASE64(B), ?IS_BASE64(C), ?IS_BASE64(D)
->
    is_base64(Rest, Size - 4);
is_base64(<<_, _, _, _, _/binary>>, _) ->
    false.

%% @private
%% `json:decode/1` raises one of these three on input that is not one JSON
%% value (OTP `json.erl`, `decode/1` doc), and `json:decode/3` raises the same
%% (`bondy_wamp_json_SUITE:test_decode_invalid_json_is_badarg`).
do_decode(Term, Opts) ->
    try
        decode_value(Term, Opts)
    catch
        error:unexpected_end -> error(badarg);
        error:{invalid_byte, _} -> error(badarg);
        error:{unexpected_sequence, _} -> error(badarg)
    end.

%% @private
decode_value(Term, []) ->
    json:decode(Term);
decode_value(Term, Opts) ->
    Decoders = key_value:get(decoders, Opts, #{}),

    case json:decode(Term, ok, Decoders) of
        {Value, ok, <<>>} ->
            Value;
        {_, ok, <<_, _/binary>>} ->
            error(badarg)
    end.

%% =============================================================================
%% PRIVATE - BORROWED FROM JSONE LIBRARY
%%
%% Copyright (c) 2013-2016, Takeru Ohta <phjgt308@gmail.com>
%%
%% The MIT License
%%
%% Permission is hereby granted, free of charge, to any person obtaining a copy
%% of this software and associated documentation files (the "Software"), to deal
%% in the Software without restriction, including without limitation the rights
%% to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
%% copies of the Software, and to permit persons to whom the Software is
%% furnished to do so, subject to the following conditions:
%%
%% The above copyright notice and this permission notice shall be included in
%% all copies or substantial portions of the Software.
%%
%% THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
%% IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
%% FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
%% AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
%% LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
%% OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
%% THE SOFTWARE.
%%
%% =============================================================================

%% =============================================================================
%% PRIVATE: PARTIAL DECODING/ENCODING
%% =============================================================================

extract_elements(Bin, 0, Acc) ->
    {lists:reverse(Acc), find_tail_position(Bin)};
extract_elements(Bin, N, Acc) ->
    Bin1 = skip_whitespace(Bin),

    case find_element_end(Bin1) of
        {ok, ElementBin, Rest} ->
            Element = do_decode(ElementBin, ?WAMP_DECODE_OPTS),

            Rest1 = skip_whitespace(Rest),
            Rest2 =
                case Rest1 of
                    <<",", R/binary>> -> R;
                    R -> R
                end,

            extract_elements(Rest2, N - 1, [Element | Acc]);
        error ->
            {lists:reverse(Acc), Bin1}
    end.

find_element_end(Bin) ->
    find_element_end(Bin, 0, 0, false, <<>>).

find_element_end(<<>>, _, _, _, _) ->
    error;
find_element_end(
    <<"\"", Rest/binary>>, BraceDepth, BracketDepth, InString, Acc
) ->
    find_element_end(
        Rest, BraceDepth, BracketDepth, not InString, <<Acc/binary, "\"">>
    );
find_element_end(<<"\\", C, Rest/binary>>, BraceDepth, BracketDepth, true, Acc) ->
    find_element_end(
        Rest, BraceDepth, BracketDepth, true, <<Acc/binary, "\\", C>>
    );
find_element_end(<<"{", Rest/binary>>, BraceDepth, BracketDepth, false, Acc) ->
    find_element_end(
        Rest, BraceDepth + 1, BracketDepth, false, <<Acc/binary, "{">>
    );
find_element_end(
    <<"}", Rest/binary>>, BraceDepth, BracketDepth, false, Acc
) when
    BraceDepth > 0
->
    NewDepth = BraceDepth - 1,
    NewAcc = <<Acc/binary, "}">>,
    case {NewDepth, BracketDepth} of
        {0, 0} ->
            {ok, NewAcc, Rest};
        _ ->
            find_element_end(Rest, NewDepth, BracketDepth, false, NewAcc)
    end;
find_element_end(<<"[", Rest/binary>>, BraceDepth, BracketDepth, false, Acc) ->
    find_element_end(
        Rest, BraceDepth, BracketDepth + 1, false, <<Acc/binary, "[">>
    );
find_element_end(
    <<"]", Rest/binary>>, BraceDepth, BracketDepth, false, Acc
) when
    BracketDepth > 0
->
    NewDepth = BracketDepth - 1,
    NewAcc = <<Acc/binary, "]">>,

    case {BraceDepth, NewDepth} of
        {0, 0} ->
            {ok, NewAcc, Rest};
        _ ->
            find_element_end(Rest, BraceDepth, NewDepth, false, NewAcc)
    end;
find_element_end(<<",", Rest/binary>>, 0, 0, false, Acc) ->
    {ok, Acc, <<",", Rest/binary>>};
find_element_end(<<"]", Rest/binary>>, 0, 0, false, Acc) ->
    {ok, Acc, <<"]", Rest/binary>>};
find_element_end(<<C, Rest/binary>>, BraceDepth, BracketDepth, InString, Acc) ->
    find_element_end(
        Rest, BraceDepth, BracketDepth, InString, <<Acc/binary, C>>
    ).

find_tail_position(Bin) ->
    Bin1 = skip_whitespace(Bin),
    case Bin1 of
        <<",", Rest/binary>> ->
            %% Include the comma in the tail for later joining
            <<",", Rest/binary>>;
        _ ->
            Bin1
    end.

skip_whitespace(<<" ", Rest/binary>>) ->
    skip_whitespace(Rest);
skip_whitespace(<<"\t", Rest/binary>>) ->
    skip_whitespace(Rest);
skip_whitespace(<<"\n", Rest/binary>>) ->
    skip_whitespace(Rest);
skip_whitespace(<<"\r", Rest/binary>>) ->
    skip_whitespace(Rest);
skip_whitespace(Bin) ->
    Bin.
