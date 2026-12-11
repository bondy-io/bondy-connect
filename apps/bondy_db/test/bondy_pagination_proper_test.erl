%% =============================================================================
%% SPDX-FileCopyrightText: 2023 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

%% PropEr properties for the shared pagination cursor codec: the wire format
%% round-trips for any fingerprint/payload, a foreign fingerprint is rejected
%% as `stale`, and the `result/2` invariant (`next` undefined iff not
%% `has_more`) holds.

-module(bondy_pagination_proper_test).

-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").

-define(DEFAULT_NUMTESTS, 300).

-export([prop_codec_roundtrip/0]).
-export([prop_foreign_fingerprint_is_stale/0]).
-export([prop_result_invariant/0]).
-export([prop_wire_text_is_urlsafe/0]).
-export([prop_wire_text_decodes/0]).
-export([prop_arbitrary_bytes_never_raise/0]).
-export([prop_keyset_walk_under_mutation/0]).

%% =============================================================================
%% GENERATORS
%% =============================================================================

%% A `[safe]`-decodable payload: no funs/pids/refs, only data and atoms that
%% already exist (proper mints them in this VM, so they do).
payload() ->
    ?SIZED(
        Size,
        payload(Size)
    ).

payload(0) ->
    oneof([integer(), binary(), boolean(), atom(), <<>>]);
payload(Size) ->
    Smaller = payload(Size div 3),
    oneof([
        integer(),
        binary(),
        atom(),
        list(Smaller),
        {Smaller, Smaller},
        map(binary(), Smaller)
    ]).

fingerprint() ->
    ?LET(B, non_empty(binary()), B).

%% =============================================================================
%% PROPERTIES
%% =============================================================================

prop_codec_roundtrip() ->
    ?FORALL(
        {FP, Payload},
        {fingerprint(), payload()},
        begin
            C = bondy_pagination:new_cursor(FP, Payload),
            Bin = bondy_pagination:encode_cursor(C),
            {ok, C} =:= bondy_pagination:decode_cursor(FP, Bin)
        end
    ).

prop_foreign_fingerprint_is_stale() ->
    ?FORALL(
        {FP1, FP2, Payload},
        {fingerprint(), fingerprint(), payload()},
        ?IMPLIES(
            FP1 =/= FP2,
            begin
                C = bondy_pagination:new_cursor(FP1, Payload),
                Bin = bondy_pagination:encode_cursor(C),
                {error, stale} =:= bondy_pagination:decode_cursor(FP2, Bin)
            end
        )
    ).

%% Every encoded cursor is base64url text with no padding. So a query string
%% needs no escaping for it, and every WAMP serializer carries the same text.
prop_wire_text_is_urlsafe() ->
    ?FORALL(
        {FP, Payload},
        {fingerprint(), payload()},
        begin
            Bin = bondy_pagination:encode_cursor(
                bondy_pagination:new_cursor(FP, Payload)
            ),
            nomatch =/= re:run(Bin, "^[A-Za-z0-9_-]+\\z")
        end
    ).

%% The text check of the decoder is narrower than `base64:decode/2`. Every text
%% that it admits decodes without raising. So `decode_cursor/2` needs to catch
%% only the `badarg` of `[safe]`.
prop_wire_text_decodes() ->
    ?FORALL(
        Text,
        ?SUCHTHAT(T, b64url_text(), byte_size(T) rem 4 =/= 1),
        is_binary(base64:decode(Text, #{mode => urlsafe, padding => false}))
    ).

%% Any bytes at all answer `{ok, _}` or `{error, stale | malformed}` and never
%% raise: the cursor is wire input.
prop_arbitrary_bytes_never_raise() ->
    ?FORALL(
        Bin,
        oneof([binary(), b64url_text(), std_b64_text()]),
        case bondy_pagination:decode_cursor(<<"fp">>, Bin) of
            {ok, _} -> true;
            {error, stale} -> true;
            {error, malformed} -> true
        end
    ).

%% A walk of `keyset/4` to the end, with entries deleted and added between
%% every two pages:
%% - sees every key that was present for the whole walk exactly once;
%% - sees no key twice;
%% - sees keys in ascending order.
%% An offset pager fails this property, because a delete before the offset
%% skips an entry.
prop_keyset_walk_under_mutation() ->
    ?FORALL(
        {Initial, Limit, Mutations},
        {
            unique_keys(),
            range(1, 6),
            list({list(integer(0, 40)), list(integer(0, 40))})
        },
        begin
            {Seen, Survivors} = walk_keyset(Initial, Limit, Mutations),
            Keys = [K || {K, _} <- Seen],
            lists:sort(Keys) =:= Keys andalso
                lists:usort(Keys) =:= Keys andalso
                (Survivors -- Keys) =:= []
        end
    ).

unique_keys() ->
    ?LET(Ks, list(integer(0, 40)), [{K, K} || K <- lists:usort(Ks)]).

%% Pages to the end, applying the next `{Deletes, Adds}` before each page
%% after the first. Returns every entry seen, and the keys present on every
%% page's read.
walk_keyset(Entries, Limit, Mutations) ->
    walk_keyset(
        Entries, Limit, Mutations, undefined, [], [K || {K, _} <- Entries]
    ).

walk_keyset(Entries, Limit, Mutations, Cursor, Seen, Survivors0) ->
    Survivors = [K || K <- Survivors0, lists:keymember(K, 1, Entries)],
    {ok, #{values := Values, next := Next, has_more := HasMore}} =
        bondy_pagination:keyset(<<"fp">>, Entries, Limit, Cursor),
    Seen1 = Seen ++ [{V, V} || V <- Values],
    case HasMore of
        false ->
            {Seen1, Survivors};
        true ->
            {{Deletes, Adds}, Rest} =
                case Mutations of
                    [M | Ms] -> {M, Ms};
                    [] -> {{[], []}, []}
                end,
            Kept = [E || {K, _} = E <- Entries, not lists:member(K, Deletes)],
            Added = [
                {K, K}
             || K <- lists:usort(Adds), not lists:keymember(K, 1, Kept)
            ],
            walk_keyset(Kept ++ Added, Limit, Rest, Next, Seen1, Survivors)
    end.

b64url_text() ->
    ?LET(
        Cs,
        list(oneof([range($A, $Z), range($a, $z), range($0, $9), $-, $_])),
        list_to_binary(Cs)
    ).

%% The standard alphabet, padded, as an old-release cursor was.
std_b64_text() ->
    ?LET(B, binary(), base64:encode(B)).

prop_result_invariant() ->
    ?FORALL(
        {Values, MaybeNext},
        {list(integer()), oneof([undefined, {cursor}])},
        begin
            Next =
                case MaybeNext of
                    undefined -> undefined;
                    {cursor} -> bondy_pagination:new_cursor(<<"fp">>, pos)
                end,
            #{next := N, has_more := More} =
                bondy_pagination:result(Values, Next),
            (N =:= undefined) =:= (not More)
        end
    ).

properties_test_() ->
    {timeout, 120, fun() ->
        Opts = [{to_file, user}, {numtests, ?DEFAULT_NUMTESTS}],
        Props = [
            prop_codec_roundtrip(),
            prop_foreign_fingerprint_is_stale(),
            prop_wire_text_is_urlsafe(),
            prop_wire_text_decodes(),
            prop_arbitrary_bytes_never_raise(),
            prop_keyset_walk_under_mutation(),
            prop_result_invariant()
        ],
        lists:foreach(
            fun(Prop) -> ?assert(proper:quickcheck(Prop, Opts)) end,
            Props
        )
    end}.
