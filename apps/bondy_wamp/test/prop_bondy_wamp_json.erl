%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(prop_bondy_wamp_json).

-include_lib("proper/include/proper.hrl").

-export([prop_a_binary_survives_json/0]).
-export([prop_a_float_survives_json/0]).
-export([prop_a_string_that_starts_with_nul_decodes/0]).
-export([prop_kept_tail_is_the_kept_payload/0]).

%% =============================================================================
%% Properties
%% =============================================================================

%% Any binary, as an element, as a map value and as a map key, encodes with
%% the WAMP conversion of binary data to JSON that the OTP decoder accepts, and decodes with the WAMP options to the
%% same binary. Covers text, bytes that are not UTF-8, and binaries that start
%% with NUL.
prop_a_binary_survives_json() ->
    ?FORALL(
        Bin,
        any_binary(),
        begin
            Term = [Bin, #{~"k" => Bin}, #{Bin => 1}],
            JSON = bondy_wamp_json:encode(Term, [{wamp_binary, true}]),
            _ = json:decode(JSON),
            Term =:= bondy_wamp_json:decode(JSON, bondy_wamp_json:decode_opts())
        end
    ).

%% Any finite double encodes through `encode/1` (the path of the callers that
%% are not WAMP) and through a WAMP EVENT encoded for a JSON peer, and the OTP
%% decoder reads each back as the same double. The generator draws the sign,
%% exponent and mantissa bits, so denormals and the largest exponents are as
%% likely as any other; exponent 2047 is infinity or NaN, which Erlang floats
%% cannot hold.
prop_a_float_survives_json() ->
    {ok, _} = application:ensure_all_started(bondy_wamp),
    ?FORALL(
        F,
        finite_double(),
        begin
            Event = bondy_wamp_message:event(1, 2, #{}, [F]),
            F =:= json:decode(bondy_wamp_json:encode(F)) andalso
                [36, 1, 2, #{}, [F]] =:=
                    json:decode(
                        iolist_to_binary(
                            bondy_wamp_encoding:encode(Event, json)
                        )
                    )
        end
    ).

%% `kept_tail/1` keeps what `decode_head/2` keeps from the same payload, both
%% from the tail `decode_head/2` returns and from the payload as another
%% router may have kept it, with an empty `Arguments` or `ArgumentsKw`. Both
%% share the trim, so `kept/1` is the oracle: the tail decodes to the payload
%% without its empty items. Keys never start with NUL: the decoder reads such
%% a string as Base64 bytes, so the oracle would not hold
%% (`prop_a_string_that_starts_with_nul_decodes/0` covers them).
prop_kept_tail_is_the_kept_payload() ->
    Key = ?SUCHTHAT(K, utf8(), K =:= <<>> orelse binary:first(K) =/= 0),
    ?FORALL(
        Payload,
        oneof([
            [],
            [list(integer())],
            [list(integer()), map(Key, integer())]
        ]),
        begin
            Bin = bondy_wamp_json:encode([36, 1, 2, #{} | Payload]),
            %% The payload items after the frame's 4th element, as kept
            %% verbatim: `[` dropped from the encoded payload list.
            <<"[", Raw/binary>> = bondy_wamp_json:encode(Payload),
            case bondy_wamp_json:decode_head(Bin, 4) of
                [_, _, _, _] ->
                    kept(Payload) =:= [] andalso
                        (Payload =:= [] orelse
                            bondy_wamp_json:kept_tail(Raw) =:= {ok, none});
                {[_, _, _, _], Tail} ->
                    bondy_wamp_json:decode_tail(Tail) =:= kept(Payload) andalso
                        bondy_wamp_json:kept_tail(Tail) =:= {ok, Tail} andalso
                        bondy_wamp_json:kept_tail(Raw) =:= {ok, Tail}
            end
        end
    ).

%% A JSON string that starts with NUL decodes, whatever follows: to the bytes
%% when the rest is Base64 with padding (RFC 4648 section 4), and to the string
%% itself otherwise. It does not raise. The regular expression is the oracle
%% for "is Base64".
prop_a_string_that_starts_with_nul_decodes() ->
    {ok, Base64} = re:compile(
        ~B"^([A-Za-z0-9+/]{4})*([A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$",
        [dollar_endonly]
    ),
    ?FORALL(
        Rest,
        oneof([base64_like(), utf8()]),
        begin
            String = <<0, Rest/binary>>,
            JSON = iolist_to_binary(json:encode([String])),
            [Decoded] = bondy_wamp_json:decode(
                JSON, bondy_wamp_json:decode_opts()
            ),
            case re:run(Rest, Base64, [{capture, none}]) of
                match -> Decoded =:= base64:decode(Rest);
                nomatch -> Decoded =:= String
            end
        end
    ).

%% =============================================================================
%% Generators
%% =============================================================================

finite_double() ->
    ?LET(
        {Sign, Exponent, Mantissa},
        {range(0, 1), range(0, 2046), range(0, (1 bsl 52) - 1)},
        begin
            <<F:64/float>> = <<Sign:1, Exponent:11, Mantissa:52>>,
            F
        end
    ).

any_binary() ->
    oneof([
        binary(),
        utf8(),
        ?LET(B, binary(), <<0, B/binary>>),
        ?LET(B, utf8(), <<0, B/binary>>),
        ?LET(B, binary(), <<0, (base64:encode(B))/binary>>)
    ]).

%% Text over the Base64 alphabet and `=`, of any length: some of it is Base64
%% and most of it is not.
base64_like() ->
    ?LET(
        L,
        list(oneof([range($A, $Z), range($a, $z), range($0, $9), $+, $/, $=])),
        list_to_binary(L)
    ).

%% The payload elements a frame keeps: an empty `ArgumentsKw` is dropped, and
%% an empty `Arguments` with it.
kept([]) -> [];
kept([[]]) -> [];
kept([[], Kw]) when map_size(Kw) =:= 0 -> [];
kept([Args, Kw]) when map_size(Kw) =:= 0 -> [Args];
kept([Args]) -> [Args];
kept([Args, Kw]) -> [Args, Kw].
