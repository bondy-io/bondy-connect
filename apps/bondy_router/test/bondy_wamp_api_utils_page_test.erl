%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================
%% `bondy_wamp_api_utils:page_reply/3,4`, the one path from a CALL to a page.
%% Each case drives it with a stub pager. So a case tests the reply to the
%% CALL and what the pager receives, not the walk of a source.
-module(bondy_wamp_api_utils_page_test).

-include_lib("eunit/include/eunit.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").

-define(FP, <<"page-reply-fp">>).

%% =============================================================================
%% FIXTURE
%% =============================================================================

%% An ERROR reply validates its URI against the `uri_strictness` setting of
%% the `bondy_wamp` application. So the fixture starts that application first.
page_reply_test_() ->
    {setup, fun setup/0, fun cleanup/1, [
        ?_test(first_page_uses_the_default()),
        ?_test(limit_is_bounded()),
        ?_test(explicit_bounds()),
        ?_test(cursor_is_decoded_for_the_pager()),
        ?_test(refused_cursors_never_reach_the_pager()),
        ?_test(pager_refusal_is_an_invalid_cursor()),
        ?_test(pager_error_is_rendered()),
        ?_test(extras_ride_beside_the_page())
    ]}.

setup() ->
    {ok, Started} = application:ensure_all_started(bondy_wamp),
    Started.

cleanup(Started) ->
    lists:foreach(fun application:stop/1, lists:reverse(Started)).

%% Without `limit` or `cursor` the pager gets the default and `undefined`, and
%% the RESULT's only argument is the external page.
first_page_uses_the_default() ->
    Self = self(),
    Pager = fun(Limit, Cursor) ->
        Self ! {pager, Limit, Cursor},
        {ok, bondy_pagination:result([<<"a">>], undefined)}
    end,
    {reply, #result{args = Args}} =
        bondy_wamp_api_utils:page_reply(call(#{}), ?FP, Pager),
    ?assertEqual(
        [#{<<"values">> => [<<"a">>], <<"has_more">> => false}], Args
    ),
    ?assertEqual(
        {pager, bondy_wamp_api_utils:page_default(), undefined}, received()
    ).

%% `page_reply/3` honours a `limit` within the bounds, under either key
%% spelling, as an integer or as its decimal text. Outside the bounds, or as
%% other text, `limit` falls back to the default.
limit_is_bounded() ->
    Max = bondy_wamp_api_utils:page_max(),
    Default = bondy_wamp_api_utils:page_default(),
    [
        ?assertEqual(Want, limit_seen(KWArgs))
     || {KWArgs, Want} <- [
            {#{<<"limit">> => 7}, 7},
            {#{limit => 7}, 7},
            {#{<<"limit">> => Max}, Max},
            {#{<<"limit">> => Max + 1}, Default},
            {#{<<"limit">> => 0}, Default},
            %% Decimal text, as an HTTP query parameter arrives.
            {#{<<"limit">> => <<"50">>}, 50},
            {#{<<"limit">> => <<"5x">>}, Default},
            {#{<<"limit">> => <<"-5">>}, Default},
            {#{<<"limit">> => <<"0">>}, Default},
            {#{<<"limit">> => <<>>}, Default},
            {#{<<"limit">> => <<"99999999">>}, Default},
            {#{<<"limit">> => integer_to_binary(Max + 1)}, Default},
            {#{<<"limit">> => 5.0}, Default}
        ]
    ].

%% Explicit bounds replace the shared ones.
explicit_bounds() ->
    Self = self(),
    Pager = fun(Limit, _) ->
        Self ! {limit, Limit},
        {ok, bondy_pagination:result([], undefined)}
    end,
    {reply, #result{}} = bondy_wamp_api_utils:page_reply(
        call(#{<<"limit">> => 9}), {3, 5}, ?FP, Pager
    ),
    ?assertEqual({limit, 3}, received()).

%% A cursor minted under the fingerprint reaches the pager decoded, and the
%% next page's cursor goes out as wire text.
cursor_is_decoded_for_the_pager() ->
    Cursor = bondy_pagination:new_cursor(?FP, {key, 1}),
    Next = bondy_pagination:new_cursor(?FP, {key, 2}),
    Self = self(),
    Pager = fun(_, C) ->
        Self ! {cursor, C},
        {ok, bondy_pagination:result([1], Next)}
    end,
    {reply, #result{args = [Page]}} = bondy_wamp_api_utils:page_reply(
        call(#{<<"cursor">> => bondy_pagination:encode_cursor(Cursor)}),
        ?FP,
        Pager
    ),
    ?assertEqual({cursor, Cursor}, received()),
    ?assertEqual(
        bondy_pagination:encode_cursor(Next), maps:get(<<"cursor">>, Page)
    ),
    ?assertEqual(true, maps:get(<<"has_more">>, Page)).

%% Each of these cursors answers `invalid_argument` and never reaches the
%% pager:
%% - a cursor that the fingerprint refuses;
%% - a binary that is not a cursor;
%% - a term that is not a binary.
refused_cursors_never_reach_the_pager() ->
    Foreign = bondy_pagination:encode_cursor(
        bondy_pagination:new_cursor(<<"other">>, x)
    ),
    Pager = fun(_, _) -> error(pager_called) end,
    [
        ?assertEqual(
            {Reason, ~"wamp.error.invalid_argument"},
            refused(bondy_wamp_api_utils:page_reply(call(KWArgs), ?FP, Pager))
        )
     || {KWArgs, Reason} <- [
            {#{<<"cursor">> => Foreign}, stale},
            {#{<<"cursor">> => <<"not a cursor">>}, malformed},
            {#{<<"cursor">> => 42}, malformed},
            {#{<<"cursor">> => null}, malformed}
        ]
    ].

%% A pager may refuse a cursor itself; that answers the same way.
pager_refusal_is_an_invalid_cursor() ->
    Pager = fun(_, _) -> {error, stale} end,
    ?assertEqual(
        {stale, ~"wamp.error.invalid_argument"},
        refused(bondy_wamp_api_utils:page_reply(call(#{}), ?FP, Pager))
    ).

%% Any other pager error is the source's, rendered by `error/2`.
pager_error_is_rendered() ->
    Pager = fun(_, _) -> {error, not_found} end,
    {reply, #error{error_uri = Uri}} =
        bondy_wamp_api_utils:page_reply(call(#{}), ?FP, Pager),
    ?assertNotEqual(~"wamp.error.invalid_argument", Uri).

%% Binary-keyed entries a pager adds to its page ride beside the page's own.
extras_ride_beside_the_page() ->
    Pager = fun(_, _) ->
        Page = bondy_pagination:result([1], undefined),
        {ok, Page#{<<"nodes">> => #{<<"silent">> => []}}}
    end,
    {reply, #result{args = [Page]}} =
        bondy_wamp_api_utils:page_reply(call(#{}), ?FP, Pager),
    ?assertEqual(
        #{
            <<"values">> => [1],
            <<"has_more">> => false,
            <<"nodes">> => #{<<"silent">> => []}
        },
        Page
    ).

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% The record rather than `bondy_wamp_message:call/5`, which validates the URI
%% against configuration this module does not start.
call(KWArgs) ->
    #call{
        request_id = 1,
        options = #{},
        procedure_uri = <<"bondy.test.list">>,
        args = [],
        kwargs = KWArgs
    }.

limit_seen(KWArgs) ->
    Self = self(),
    Pager = fun(Limit, _) ->
        Self ! {limit, Limit},
        {ok, bondy_pagination:result([], undefined)}
    end,
    {reply, #result{}} = bondy_wamp_api_utils:page_reply(
        call(KWArgs), ?FP, Pager
    ),
    {limit, Limit} = received(),
    Limit.

refused({reply, #error{error_uri = Uri, kwargs = KWArgs}}) ->
    {details_reason(KWArgs), Uri}.

details_reason(#{<<"details">> := #{<<"reason">> := R}}) -> reason_atom(R);
details_reason(#{<<"details">> := #{reason := R}}) -> reason_atom(R);
details_reason(#{details := #{reason := R}}) -> reason_atom(R).

reason_atom(R) when is_atom(R) -> R;
reason_atom(R) when is_binary(R) -> binary_to_existing_atom(R).

%% The one message a stub pager sent, by the tags this module's pagers use.
received() ->
    receive
        {pager, _, _} = Msg -> Msg;
        {limit, _} = Msg -> Msg;
        {cursor, _} = Msg -> Msg
    after 0 -> error(no_message)
    end.
