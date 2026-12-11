%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_partial_test).

-include_lib("eunit/include/eunit.hrl").
-include("bondy_wamp.hrl").

%% Each tail fails one part of the ingress check: truncated, three items, one
%% item then garbage (a walk that only counts would accept it, count 1), and
%% the well-formed non-WAMP tails `1`, `#{}`, `[], 1` and the empty tail.
-define(MALFORMED_CBOR_TAILS, [
    <<16#59, 0>>,
    <<16#81, 1, 16#81, 2, 16#81, 3>>,
    <<16#81, 1, 16#FF>>,
    <<1>>,
    <<16#A0>>,
    <<16#80, 1>>,
    <<>>
]).

%% =============================================================================
%% kept_tail/1
%% =============================================================================

a_cbor_tail_that_fails_the_ingress_check_is_not_kept_test() ->
    [
        ?assertEqual(error, bondy_wamp_cbor:kept_tail(T))
     || T <- ?MALFORMED_CBOR_TAILS
    ].

%% A tail is kept as `decode_head/2` keeps the same payload: whole, with its
%% item count, or without an empty `ArgumentsKw`, or not at all when only
%% empty items are left. The empty forms are the ones another router may have
%% kept.
a_cbor_tail_is_kept_as_ingress_keeps_it_test() ->
    %% [1]
    ?assertEqual(
        {ok, {<<16#81, 1>>, 1}}, bondy_wamp_cbor:kept_tail(<<16#81, 1>>)
    ),
    %% [1], #{"k" => 2}
    KwArgs = <<16#81, 1, 16#A1, 16#61, $k, 2>>,
    ?assertEqual({ok, {KwArgs, 2}}, bondy_wamp_cbor:kept_tail(KwArgs)),
    %% [1], #{}
    ?assertEqual(
        {ok, {<<16#81, 1>>, 1}}, bondy_wamp_cbor:kept_tail(<<16#81, 1, 16#A0>>)
    ),
    %% [] and [], #{}
    ?assertEqual({ok, none}, bondy_wamp_cbor:kept_tail(<<16#80>>)),
    ?assertEqual({ok, none}, bondy_wamp_cbor:kept_tail(<<16#80, 16#A0>>)).

a_json_tail_from_decode_head_is_kept_whole_test() ->
    [
        ?assertEqual({ok, T}, bondy_wamp_json:kept_tail(T))
     || Payload <- [[[1]], [[1], #{~"k" => 2}], [[], #{~"k" => 2}]],
        T <- [json_tail(Payload)]
    ].

%% The empty forms another router may have kept, with and without the leading
%% comma, are kept as `decode_head/2` keeps the same payload.
a_json_tail_with_empty_items_is_kept_as_ingress_keeps_it_test() ->
    ?assertEqual({ok, <<"[1]]">>}, bondy_wamp_json:kept_tail(<<",[1],{}]">>)),
    ?assertEqual({ok, <<"[1]]">>}, bondy_wamp_json:kept_tail(<<"[1],{}]">>)),
    ?assertEqual({ok, none}, bondy_wamp_json:kept_tail(<<",[]]">>)),
    ?assertEqual({ok, none}, bondy_wamp_json:kept_tail(<<",[],{}]">>)).

a_json_tail_that_fails_the_ingress_check_is_not_kept_test() ->
    [
        ?assertEqual(error, bondy_wamp_json:kept_tail(T))
     || T <- [<<",1]">>, <<",[1],2]">>, <<",[1]">>, <<",[1],{},[2]]">>, <<>>]
    ].

%% =============================================================================
%% external_partial/1, from_external_partial/1
%% =============================================================================

a_partial_read_back_from_its_external_shape_is_the_same_test() ->
    {_, CborTail, Count} = bondy_wamp_cbor:decode_head(
        bondy_wamp_cbor:encode([36, 1, 2, #{}, [1], #{~"k" => 2}]), 4
    ),
    Cbor = {cbor, CborTail, Count},
    Json = {json, json_tail([[1], #{~"k" => 2}])},
    ?assertEqual({cbor, CborTail}, bondy_wamp_message:external_partial(Cbor)),
    ?assertEqual(Json, bondy_wamp_message:external_partial(Json)),
    [
        ?assertEqual(
            {ok, P},
            bondy_wamp_message:from_external_partial(
                bondy_wamp_message:external_partial(P)
            )
        )
     || P <- [Cbor, Json, undefined]
    ].

an_external_partial_that_fails_the_ingress_check_is_malformed_test() ->
    [
        ?assertEqual(
            {error, malformed},
            bondy_wamp_message:from_external_partial({cbor, T})
        )
     || T <- ?MALFORMED_CBOR_TAILS
    ],
    ?assertEqual(
        {error, malformed},
        bondy_wamp_message:from_external_partial({json, <<",1]">>})
    ).

%% A missed or doubled conversion fails where it happens.
each_conversion_refuses_the_other_cbor_shape_test() ->
    ?assertError(
        function_clause,
        bondy_wamp_message:external_partial({cbor, <<16#81, 1>>})
    ),
    ?assertError(
        function_clause,
        bondy_wamp_message:from_external_partial({cbor, <<16#81, 1>>, 1})
    ),
    %% Built directly: `publish/3` validates the URI against the app config.
    M = #publish{request_id = 1, options = #{}, topic_uri = ~"com.example.t"},
    ?assertError(
        badarg, bondy_wamp_message:set_partial(M, {cbor, <<16#81, 1>>})
    ),
    ?assertError(
        function_clause,
        bondy_wamp_message:decode_partial(M#publish{
            partial = {cbor, <<16#81, 1>>}
        })
    ).

%% =============================================================================
%% The PPT rule for a partial
%% =============================================================================

%% A partial whose message carries `ppt_scheme` and whose payload is not one
%% binary argument is refused where it enters the node: `set_partial/2`
%% raises `badarg`, as building a decoded message does, and
%% `from_external/1` returns `{error, malformed}`. One binary argument, and
%% any payload without `ppt_scheme`, pass both.
a_ppt_partial_that_is_not_one_binary_is_refused_test() ->
    Ppt = #publish{
        request_id = 1, options = #{ppt_scheme => ~"x"}, topic_uri = ~"t"
    },
    Plain = Ppt#publish{options = #{}},
    Bad = [[[1, 2]], [[~"a", ~"b"]], [[~"a"], #{~"k" => 1}]],
    _ = [
        begin
            ?assertError(badarg, bondy_wamp_message:set_partial(Ppt, P)),
            ?assertEqual(
                {error, malformed},
                bondy_wamp_message:from_external(
                    Ppt#publish{
                        partial = bondy_wamp_message:external_partial(P)
                    }
                )
            ),
            ?assertEqual(
                P,
                bondy_wamp_message:partial(
                    bondy_wamp_message:set_partial(Plain, P)
                )
            )
        end
     || Payload <- Bad, P <- partials(Payload)
    ],
    _ = [
        begin
            M = bondy_wamp_message:set_partial(Ppt, P),
            ?assertEqual(P, bondy_wamp_message:partial(M)),
            ?assertEqual(
                {ok, M},
                bondy_wamp_message:from_external(
                    Ppt#publish{
                        partial = bondy_wamp_message:external_partial(P)
                    }
                )
            )
        end
     || P <- partials([[~"a"]])
    ],
    ok.

%% A record read from a bridge frame with decoded arguments is held to the same
%% rule: `ppt_scheme` with `[1, 2]`, two binaries, or one binary and an
%% ArgumentsKw, is `{error, malformed}`; one binary argument, no payload, and
%% any payload without `ppt_scheme` pass. Before, `from_external/1` checked
%% only partials.
a_decoded_ppt_payload_that_is_not_one_binary_is_refused_on_receipt_test() ->
    Ppt = #call{
        request_id = 1, options = #{ppt_scheme => ~"x"}, procedure_uri = ~"p"
    },
    _ = [
        ?assertEqual(
            {error, malformed},
            bondy_wamp_message:from_external(Ppt#call{args = A, kwargs = K})
        )
     || {A, K} <- [
            {[1, 2], undefined},
            {[~"a", ~"b"], undefined},
            {[~"a"], #{~"k" => 1}}
        ]
    ],
    _ = [
        ?assertEqual({ok, M}, bondy_wamp_message:from_external(M))
     || M <- [
            Ppt#call{args = [~"a"]},
            Ppt,
            Ppt#call{options = #{}, args = [1, 2], kwargs = #{~"k" => 1}}
        ]
    ],
    ok.

%% Records WAMP ingress never builds are refused on receipt: a partial with
%% decoded arguments or ArgumentsKw beside it, with or without `ppt_scheme`
%% (with an empty tail, the arguments became the payload once the partial
%% was dropped), and options that are not a map (a `case_clause` before).
a_record_ingress_never_builds_is_refused_on_receipt_test() ->
    Ppt = #publish{
        request_id = 1, options = #{ppt_scheme => ~"x"}, topic_uri = ~"t"
    },
    _ = [
        ?assertEqual({error, malformed}, bondy_wamp_message:from_external(M))
     || Base <- [Ppt, Ppt#publish{options = #{}}],
        Partial <- [{json, <<",[]]">>}, {json, <<",[\"a\"]]">>}],
        M <- [
            Base#publish{partial = Partial, args = [1, 2]},
            Base#publish{partial = Partial, kwargs = #{~"k" => 1}}
        ]
    ],
    ?assertEqual(
        {error, malformed},
        bondy_wamp_message:from_external(Ppt#publish{options = undefined})
    ).

%% A PPT partial that another router kept with an empty `ArgumentsKw`, or with
%% only an empty `Arguments`, passes `from_external/1`, as the same frame
%% passes WAMP ingress, and the message holds what ingress keeps: one binary
%% argument, or no payload. Before, the check read the tail as stored and
%% refused `[Bin], {}` and `[]`.
a_ppt_partial_kept_with_empty_items_reads_as_ingress_keeps_it_test() ->
    Ppt = #publish{
        request_id = 1, options = #{ppt_scheme => ~"x"}, topic_uri = ~"t"
    },
    Cases = [
        {{json, <<",[\"a\"],{}]">>}, {json, <<"[\"a\"]]">>}},
        {{json, <<",[]]">>}, undefined},
        {{json, <<",[],{}]">>}, undefined},
        {{cbor, <<16#81, 16#41, $a, 16#A0>>}, {cbor, <<16#81, 16#41, $a>>, 1}},
        {{cbor, <<16#80>>}, undefined}
    ],
    _ = [
        ?assertEqual(
            {ok, Ppt#publish{partial = Kept}},
            bondy_wamp_message:from_external(Ppt#publish{partial = External})
        )
     || {External, Kept} <- Cases
    ],
    ok.

%% =============================================================================
%% PPT attributes of the messages the router builds
%% =============================================================================

%% `event_from/4` and `invocation_from/4` take the PPT attributes of the
%% PUBLISH or CALL they carry, whatever the details they are given hold: the
%% given ones are dropped when the source has none, and the source's are
%% added when the given details have none. Other details are kept.
an_event_takes_its_ppt_attributes_from_its_publish_test() ->
    Ppt = #{ppt_scheme => ~"x", ppt_serializer => ~"cbor"},
    Given = maps:merge(Ppt, #{topic => ~"t"}),
    Publish = #publish{request_id = 1, options = #{}, topic_uri = ~"t"},
    #event{details = D1} = bondy_wamp_message:event_from(Publish, 1, 2, Given),
    ?assertEqual(#{topic => ~"t"}, D1),
    #event{details = D2} = bondy_wamp_message:event_from(
        Publish#publish{options = Ppt}, 1, 2, #{topic => ~"t"}
    ),
    ?assertEqual(Given, D2).

an_invocation_takes_its_ppt_attributes_from_its_call_test() ->
    Ppt = #{ppt_scheme => ~"x", ppt_serializer => ~"cbor"},
    Given = maps:merge(Ppt, #{procedure => ~"p"}),
    Call = #call{request_id = 1, options = #{}, procedure_uri = ~"p"},
    #invocation{details = D1} = bondy_wamp_message:invocation_from(
        Call, 1, 2, Given
    ),
    ?assertEqual(#{procedure => ~"p"}, D1),
    #invocation{details = D2} = bondy_wamp_message:invocation_from(
        Call#call{options = Ppt}, 1, 2, #{procedure => ~"p"}
    ),
    ?assertEqual(Given, D2).

%% =============================================================================
%% Helpers
%% =============================================================================

%% The JSON and the CBOR partial of an EVENT with `Payload`, as ingress keeps
%% them.
partials(Payload) ->
    {_, CborTail, Count} = bondy_wamp_cbor:decode_head(
        bondy_wamp_cbor:encode([36, 1, 2, #{} | Payload]), 4
    ),
    [{json, json_tail(Payload)}, {cbor, CborTail, Count}].

json_tail(Payload) ->
    Bin = bondy_wamp_json:encode([36, 1, 2, #{} | Payload]),
    {_, Tail} = bondy_wamp_json:decode_head(Bin, 4),
    Tail.
