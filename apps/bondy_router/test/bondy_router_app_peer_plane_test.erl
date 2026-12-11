%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_router_app_peer_plane_test).
-moduledoc """
the pure peer-plane safety-gate decision
(`bondy_router_app:peer_plane_gate/1`).
""".

-include_lib("eunit/include/eunit.hrl").

gate(Clustered, Authenticated) ->
    bondy_router_app:peer_plane_gate(#{
        clustered => Clustered,
        authenticated => Authenticated
    }).

%% A standalone node starts no peer listener and is not gated.
a_standalone_node_is_not_gated_test() ->
    ?assertEqual(ok, gate(false, false)),
    ?assertEqual(ok, gate(false, true)).

%% A clustered node starts only when its listener authenticates peers,
%% whatever address the listener binds. There is no override.
a_clustered_node_starts_only_when_it_authenticates_peers_test() ->
    ?assertEqual(refuse, gate(true, false)),
    ?assertEqual(ok, gate(true, true)).
