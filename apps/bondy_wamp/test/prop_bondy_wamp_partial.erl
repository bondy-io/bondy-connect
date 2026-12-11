%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

%% Property-based tests for partial (deferred) payload decoding. A JSON or CBOR
%% message decoded off the wire keeps its payload encoded in `partial`;
%% decoding the partial must yield exactly the payload the message was built
%% with, for every message type that is decoded partially, in normal and in
%% Payload Passthru Mode. Encoding the message again while its payload is
%% still encoded must yield the bytes it was decoded from.
-module(prop_bondy_wamp_partial).

-include_lib("proper/include/proper.hrl").
-include("bondy_wamp.hrl").

-export([prop_partial_round_trip/0]).
-export([prop_for_encoding_tail/0]).
-export([prop_for_encoding_keeps_a_target_partial/0]).
-export([prop_for_encoding_decodes_for_other_serializers/0]).

%% =============================================================================
%% Properties
%% =============================================================================

prop_partial_round_trip() ->
    {ok, _} = application:ensure_all_started(bondy_wamp),
    ?FORALL(
        {Type, {Enc, {Opts, Args, KWArgs}}},
        {message_type(), ?LET(E, encoding(), {E, payload(E)})},
        begin
            M = build(Type, Opts, Args, KWArgs),
            Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, Enc)),
            {[Decoded], <<>>} = bondy_wamp_encoding:decode(
                subprotocol(Enc), Bin
            ),
            Full = bondy_wamp_message:decode_partial(Decoded),
            ?WHENFAIL(
                io:format("~p~n~p~n~p~n", [M, Decoded, Full]),
                conjunction([
                    {partial_kept, element(1, partial(Decoded)) =:= Enc},
                    {partial_cleared, partial(Full) =:= undefined},
                    {same_bytes,
                        iolist_to_binary(
                            bondy_wamp_encoding:encode(Decoded, Enc)
                        ) =:= Bin},
                    {payload, payload_of(Full) =:= payload_of(M)}
                ])
            )
        end
    ).

%% `bondy_wamp_encoding:for_encoding/2` to json or cbor, from a decoded
%% payload or a partial in the other encoding: the result holds no decoded
%% payload, its partial is the one ingress keeps for the full encode of the
%% decoded EVENT, and the EVENT built from it encodes to those bytes.
%% Mutations it fails: a JSON tail built without `{wamp_binary, true}` (a
%% binary that is not UTF-8), `set_partial/2` writing only the partial (the
%% decoded payload stays).
prop_for_encoding_tail() ->
    {ok, _} = application:ensure_all_started(bondy_wamp),
    ?FORALL(
        {Target, Source, {Opts, Args, KWArgs}},
        ?LET(
            T,
            encoding(),
            {T, oneof([decoded, other(T)]), payload(T)}
        ),
        begin
            P = source(
                Source,
                bondy_wamp_message:publish(
                    1, Opts, <<"com.example.t">>, Args, KWArgs
                )
            ),
            Decoded = bondy_wamp_message:decode_partial(P),
            {ok, P1} = bondy_wamp_encoding:for_encoding(P, Target),
            Full = iolist_to_binary(
                bondy_wamp_encoding:encode(event(Decoded), Target)
            ),
            {[Ingress], <<>>} = bondy_wamp_encoding:decode(
                subprotocol(Target), Full
            ),
            ?WHENFAIL(
                io:format("~p~n~p~n~p~n", [P, P1, Ingress]),
                conjunction([
                    {no_decoded_payload,
                        payload_of(P1) =:= {undefined, undefined}},
                    {ingress_partial, partial(event(P1)) =:= partial(Ingress)},
                    {same_bytes,
                        iolist_to_binary(
                            bondy_wamp_encoding:encode(event(P1), Target)
                        ) =:= Full}
                ])
            )
        end
    ).

%% A partial already in the target encoding, with bytes a re-encode would
%% change (JSON whitespace, an escaped character and `1.0e2`; CBOR
%% non-minimal integers and lengths), is returned as it is. Mutation it
%% fails: re-encoding in this row.
prop_for_encoding_keeps_a_target_partial() ->
    {ok, _} = application:ensure_all_started(bondy_wamp),
    ?FORALL(
        {Target, Frame},
        oneof([
            {exactly(json), ?LET(A, list(value(1)), json_frame(A))},
            {exactly(cbor), oneof([exactly(F) || F <- cbor_frames()])}
        ]),
        begin
            {[P], <<>>} = bondy_wamp_encoding:decode(
                subprotocol(Target), Frame
            ),
            {ok, P1} = bondy_wamp_encoding:for_encoding(P, Target),
            ?WHENFAIL(io:format("~p~n~p~n", [P, P1]), P1 =:= P)
        end
    ).

%% `for_encoding/2` to msgpack, erl or bert: the result holds no partial and
%% the EVENT built from it encodes to the bytes of the decoded EVENT.
%% Mutation it fails: returning a partial unchanged in these rows.
prop_for_encoding_decodes_for_other_serializers() ->
    {ok, _} = application:ensure_all_started(bondy_wamp),
    ?FORALL(
        {Target, Source, {Opts, Args, KWArgs}},
        {
            oneof([msgpack, erl, bert]),
            oneof([decoded, json, cbor]),
            payload(json)
        },
        begin
            P = source(
                Source,
                bondy_wamp_message:publish(
                    1, Opts, <<"com.example.t">>, Args, KWArgs
                )
            ),
            Decoded = bondy_wamp_message:decode_partial(P),
            {ok, P1} = bondy_wamp_encoding:for_encoding(P, Target),
            ?WHENFAIL(
                io:format("~p~n~p~n", [P, P1]),
                conjunction([
                    {no_partial, partial(P1) =:= undefined},
                    {same_bytes,
                        iolist_to_binary(
                            bondy_wamp_encoding:encode(event(P1), Target)
                        ) =:=
                            iolist_to_binary(
                                bondy_wamp_encoding:encode(
                                    event(Decoded), Target
                                )
                            )}
                ])
            )
        end
    ).

%% =============================================================================
%% Generators
%% =============================================================================

message_type() ->
    oneof([call, publish, event, result, yield, invocation, error]).

encoding() ->
    oneof([json, cbor]).

%% `{Opts, Args, KWArgs}`: a Payload Passthru payload is a single binary of
%% any bytes and no KWArgs; a normal one is any list and map of values, which
%% include binaries that are not UTF-8.
payload(_Enc) ->
    oneof([
        {
            exactly(#{ppt_scheme => <<"x_custom">>}),
            ?LET(B, binary(), [B]),
            exactly(undefined)
        },
        {
            exactly(#{}),
            non_empty(list(value(2))),
            oneof([exactly(undefined), non_empty(map(key(), value(2)))])
        },
        {
            exactly(#{}),
            exactly([]),
            ?LET({K, V, M}, {key(), value(2), map(key(), value(2))}, M#{K => V})
        }
    ]).

other(json) -> cbor;
other(cbor) -> json.

key() ->
    non_empty(utf8()).

value(0) ->
    oneof([
        integer(),
        boolean(),
        utf8(),
        binary(),
        float(),
        exactly(5.0e-324),
        exactly(1.7976931348623157e308),
        exactly(-1.5e-300)
    ]);
value(N) ->
    oneof([
        value(0),
        list(value(N - 1)),
        map(key(), value(N - 1))
    ]).

%% =============================================================================
%% Helpers
%% =============================================================================

build(call, O, A, K) ->
    bondy_wamp_message:call(1, O, <<"com.example.p">>, A, K);
build(publish, O, A, K) ->
    bondy_wamp_message:publish(1, O, <<"com.example.t">>, A, K);
build(event, O, A, K) ->
    bondy_wamp_message:event(1, 2, O, A, K);
build(result, O, A, K) ->
    bondy_wamp_message:result(1, O, A, K);
build(yield, O, A, K) ->
    bondy_wamp_message:yield(1, O, A, K);
build(invocation, O, A, K) ->
    bondy_wamp_message:invocation(1, 2, O, A, K);
build(error, O, A, K) ->
    bondy_wamp_message:error(?CALL, 1, O, <<"com.example.e">>, A, K).

partial(M) ->
    case bondy_wamp_message:partial(M) of
        undefined -> undefined;
        {json, _} = P -> P;
        {cbor, _, _} = P -> P
    end.

payload_of(#call{args = A, kwargs = K}) -> {A, K};
payload_of(#publish{args = A, kwargs = K}) -> {A, K};
payload_of(#event{args = A, kwargs = K}) -> {A, K};
payload_of(#result{args = A, kwargs = K}) -> {A, K};
payload_of(#yield{args = A, kwargs = K}) -> {A, K};
payload_of(#invocation{args = A, kwargs = K}) -> {A, K};
payload_of(#error{args = A, kwargs = K}) -> {A, K}.

%% The PUBLISH as ingress keeps it from `Source`: decoded, or a partial.
source(decoded, P) ->
    P;
source(Enc, P) ->
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(P, Enc)),
    {[Kept], <<>>} = bondy_wamp_encoding:decode(subprotocol(Enc), Bin),
    Kept.

event(P) ->
    bondy_wamp_message:event_from(P, 7, 8, #{}).

%% A JSON PUBLISH frame whose arguments are `Args` and two fixed elements,
%% written with spaces around the separators, `"\u00fc"` escaped and
%% `1.0e2`: bytes a re-encode would change.
json_frame(Args) ->
    Elements =
        [
            iolist_to_binary(bondy_wamp_json:encode(A, [{wamp_binary, true}]))
         || A <- Args
        ] ++ [<<"\"\\u00fc\"">>, <<"1.0e2">>],
    iolist_to_binary([
        <<"[16,1,{},\"com.example.t\", [ ">>,
        lists:join(<<" , ">>, Elements),
        <<" ] ]">>
    ]).

%% CBOR PUBLISH frames whose payload uses non-minimal integers and lengths.
cbor_frames() ->
    Head = <<16#85, 16#10, 1, 16#A0, 16#6D, "com.example.t">>,
    [
        <<Head/binary, 16#81, 16#18, 1>>,
        <<Head/binary, 16#98, 1, 16#19, 0, 5>>,
        <<16#86, 16#10, 1, 16#A0, 16#6D, "com.example.t", 16#81, 16#18, 2,
            16#A1, 16#61, $k, 16#18, 3>>
    ].

subprotocol(json) -> {ws, text, json};
subprotocol(cbor) -> {ws, binary, cbor}.
