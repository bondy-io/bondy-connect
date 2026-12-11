%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(prop_bondy_connect_codec).

-include_lib("proper/include/proper.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").

-export([prop_serialize_writes_or_refuses/0]).

-define(MAX, 16#FFFFFF).

%% =============================================================================
%% Properties
%% =============================================================================

%% `bondy_connect_codec:serialize/3` runs in the connection process, which
%% serves every request on the connection, so it must not raise for a payload
%% a caller or a callee handler can supply. For a CALL, PUBLISH, YIELD and
%% ERROR whose arguments are any list, proper or not, and whose keyword
%% arguments are any map, it writes the message or refuses it as unencodable,
%% in JSON, msgpack and CBOR. Options are not generated, and neither is a
%% message over the size limit.
prop_serialize_writes_or_refuses() ->
    {ok, _} = application:ensure_all_started(bondy_wamp),
    numtests(
        3000,
        ?FORALL(
            {Args, KWArgs},
            {args(), kwargs()},
            lists:all(
                fun({Msg, Enc}) ->
                    writes_or_refuses(
                        bondy_connect_codec:serialize(Msg, Enc, ?MAX), Enc
                    )
                end,
                [
                    {Msg, Enc}
                 || Msg <- messages(Args, KWArgs),
                    Enc <- [json, msgpack, cbor]
                ]
            )
        )
    ).

%% =============================================================================
%% Helpers
%% =============================================================================

writes_or_refuses({ok, Bin}, _Enc) when is_binary(Bin) ->
    true;
writes_or_refuses({error, {unencodable, Enc}}, Enc) ->
    true.

messages(Args, KWArgs) ->
    Uri = ~"com.example.p",
    [
        bondy_wamp_message:call(1, #{}, Uri, Args, KWArgs),
        bondy_wamp_message:publish(1, #{}, Uri, Args, KWArgs),
        bondy_wamp_message:yield(1, #{}, Args, KWArgs),
        bondy_wamp_message:error(?INVOCATION, 1, #{}, Uri, Args, KWArgs)
    ].

%% =============================================================================
%% Generators
%% =============================================================================

args() ->
    oneof([list(wild()), ?LET({H, T}, {wild(), wild()}, [H | T])]).

kwargs() ->
    oneof([undefined, ?LET(L, list({key(), wild()}), maps:from_list(L))]).

%% Any term, inside and outside the WAMP data model.
wild() ->
    ?SIZED(Size, wild(Size)).

wild(0) ->
    leaf();
wild(Size) ->
    Smaller = wild(Size div 3),
    frequency([
        {6, leaf()},
        {1, list(Smaller)},
        {1, ?LET({H, T}, {Smaller, Smaller}, [H | T])},
        {1, ?LET(L, list({key(), Smaller}), maps:from_list(L))},
        {1, list({key(), Smaller})},
        {1, ?LET(L, list(Smaller), list_to_tuple(L))}
    ]).

leaf() ->
    elements([
        0,
        -1,
        1 bsl 63,
        (1 bsl 64) - 1,
        1 bsl 64,
        -(1 bsl 63) - 1,
        1 bsl 70,
        1.5,
        <<>>,
        ~"abc",
        <<255, 254>>,
        <<1:3>>,
        foo,
        true,
        false,
        null,
        undefined,
        self(),
        make_ref(),
        fun erlang:self/0,
        {},
        {a},
        {a, b},
        {a, b, c},
        "str",
        [],
        #{},
        {{2020, 1, 1}, {0, 0, 0}},
        {{2020, 1, 1}, {0, 0, foo}}
    ]).

key() ->
    elements([~"k", ~"k2", k, 1, 1.5, "k", <<255>>, {a}, [1], #{}, true]).
