%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(prop_bondy_registry_wildcard_rank).

-include_lib("proper/include/proper.hrl").

-export([prop_wildcard_degree_ranks_as_wamp_does/0]).

%% =============================================================================
%% Properties
%% =============================================================================

%% WAMP ranks the wildcard registrations a call matches by "the longest
%% portion of URI components matched before each wildcard": the first portions
%% are compared, then the second, and so on. Two wildcard patterns that match
%% one URI have its number of components and differ only in which components
%% are wildcards. For any two such patterns, `wildcard_degree/1` orders them
%% as the list of their portion lengths does, and is equal only for the same
%% pattern. The oracle is the list of portion lengths, compared as Erlang
%% compares lists.
prop_wildcard_degree_ranks_as_wamp_does() ->
    ?FORALL(
        {Components, MaskA, MaskB},
        ?LET(
            N,
            range(1, 12),
            {vector(N, component()), vector(N, boolean()), vector(N, boolean())}
        ),
        begin
            A = pattern(Components, MaskA),
            B = pattern(Components, MaskB),
            DegreeA = bondy_registry_entry:wildcard_degree(A),
            DegreeB = bondy_registry_entry:wildcard_degree(B),
            compare(DegreeA, DegreeB) =:=
                compare(portions(MaskA), portions(MaskB))
        end
    ).

%% =============================================================================
%% Generators and helpers
%% =============================================================================

component() ->
    ?LET(L, non_empty(list(range($a, $z))), list_to_binary(L)).

%% The pattern that keeps the components `Mask` marks `true` and replaces the
%% others with the wildcard, an empty component.
pattern(Components, Mask) ->
    iolist_to_binary(
        lists:join(
            $.,
            [
                case Keep of
                    true -> C;
                    false -> <<>>
                end
             || {C, Keep} <- lists:zip(Components, Mask)
            ]
        )
    ).

%% The number of components before the first wildcard, then between each
%% wildcard and the next, then after the last.
portions(Mask) ->
    portions(Mask, 0, []).

portions([], N, Acc) ->
    lists:reverse([N | Acc]);
portions([true | Rest], N, Acc) ->
    portions(Rest, N + 1, Acc);
portions([false | Rest], N, Acc) ->
    portions(Rest, 0, [N | Acc]).

compare(X, X) -> equal;
compare(X, Y) when X > Y -> greater;
compare(_, _) -> less.
