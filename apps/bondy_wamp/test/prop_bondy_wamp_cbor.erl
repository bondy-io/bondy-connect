%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(prop_bondy_wamp_cbor).

-include_lib("proper/include/proper.hrl").

-export([prop_decode_raises_only_badarg/0]).
-export([prop_external_partial_round_trips/0]).
-export([prop_kept_tail_is_the_kept_payload/0]).

%% =============================================================================
%% Properties
%% =============================================================================

%% Prefixes of an encoded WAMP-shaped message, the message with one byte
%% replaced or one byte appended, and random bytes either decode or raise
%% `badarg`, through every decoding entry point of `bondy_wamp_cbor`.
prop_decode_raises_only_badarg() ->
    ?FORALL(
        {Message, Edits, Random},
        {message(), list({nat(), byte()}), binary()},
        begin
            Bin = iolist_to_binary(bondy_cbor:encode(Message)),
            Size = byte_size(Bin),
            Inputs =
                [Random] ++
                    [binary:part(Bin, 0, Pos rem Size) || {Pos, _} <- Edits] ++
                    [replace(Bin, Pos rem Size, Byte) || {Pos, Byte} <- Edits] ++
                    [<<Bin/binary, Byte>> || {_, Byte} <- Edits],
            lists:all(fun decodes_or_raises_badarg/1, Inputs)
        end
    ).

%% The count `decode_head/2` returns is the number of payload elements the
%% frame keeps (an empty `ArgumentsKw`, and an empty `Arguments` with it, are
%% dropped), and `decode_tail/2` with it gives those elements back.
%% `kept_tail/1` keeps what `decode_head/2` keeps from the same payload, both
%% from the tail `decode_head/2` returns and from the payload items as another
%% router may have kept them, empty ones included.
prop_kept_tail_is_the_kept_payload() ->
    ?FORALL(
        Message,
        message(),
        begin
            Bin = iolist_to_binary(bondy_cbor:encode(Message)),
            [_, _, _, _ | Payload] = bondy_wamp_cbor:decode(Bin),
            %% The frame's payload items as encoded, before any decode.
            [_, _, _, _ | Items] = Message,
            Raw = iolist_to_binary([bondy_cbor:encode(X) || X <- Items]),
            Kept = kept(Payload),
            case bondy_wamp_cbor:decode_head(Bin, 4) of
                [_, _, _, _] ->
                    Kept =:= [] andalso
                        (Payload =:= [] orelse
                            bondy_wamp_cbor:kept_tail(Raw) =:= {ok, none});
                {[_, _, _, _], Tail, Count} ->
                    KeptTail = {ok, {Tail, Count}},
                    Count =:= length(Kept) andalso
                        bondy_wamp_cbor:kept_tail(Tail) =:= KeptTail andalso
                        bondy_wamp_cbor:kept_tail(Raw) =:= KeptTail andalso
                        bondy_wamp_cbor:decode_tail(Tail, Count) =:= Kept
            end
        end
    ).

%% A CBOR partial taken out of the node's memory (bridge frame, store) and read
%% back is the same partial.
prop_external_partial_round_trips() ->
    ?FORALL(
        Message,
        message(),
        begin
            Bin = iolist_to_binary(bondy_cbor:encode(Message)),
            case bondy_wamp_cbor:decode_head(Bin, 4) of
                [_, _, _, _] ->
                    true;
                {_, Tail, Count} ->
                    P = {cbor, Tail, Count},
                    External = bondy_wamp_message:external_partial(P),
                    External =:= {cbor, Tail} andalso
                        bondy_wamp_message:from_external_partial(External) =:=
                            {ok, P}
            end
        end
    ).

%% =============================================================================
%% Generators
%% =============================================================================

message() ->
    ?LET(
        {Type, Id, Details, Uri, Payload},
        {
            oneof([1, 8, 16, 36, 48, 50, 68, 70]),
            non_neg_integer(),
            map(binary(), value()),
            binary(),
            oneof([[], [list(value())], [list(value()), map(binary(), value())]])
        },
        [Type, Id, Details, Uri | Payload]
    ).

value() ->
    oneof([integer(), float(), binary(), boolean(), null, list(integer())]).

%% =============================================================================
%% Helpers
%% =============================================================================

kept([]) -> [];
kept([[]]) -> [];
kept([[], Kw]) when map_size(Kw) =:= 0 -> [];
kept([Args, Kw]) when map_size(Kw) =:= 0 -> [Args];
kept([Args]) -> [Args];
kept([Args, Kw]) -> [Args, Kw].

replace(Bin, Pos, Byte) ->
    <<Prefix:Pos/binary, _, Suffix/binary>> = Bin,
    <<Prefix/binary, Byte, Suffix/binary>>.

decodes_or_raises_badarg(Bin) ->
    lists:all(
        fun(Decode) -> raises_badarg(fun() -> Decode(Bin) end) end,
        [
            fun(B) -> bondy_wamp_cbor:decode(B, []) end,
            fun(B) -> bondy_wamp_cbor:decode(B, [{decoders, #{}}]) end,
            fun(B) -> bondy_wamp_cbor:decode_head(B, 2) end,
            fun(B) -> bondy_wamp_cbor:decode_head(B, 4) end
        ]
    ).

raises_badarg(Decode) ->
    try Decode() of
        _ -> true
    catch
        error:badarg -> true
    end.
