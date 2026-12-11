%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_listener).

-moduledoc """
Lifecycle operations on one listener, dispatched to the driver its transport
selects.

The driver is chosen once, by `bondy_listener_config` while it resolves the
inventory, and carried in the resolved listener map under `driver`, so nothing
here branches on transport. `tcp`, `tls` and
`uds` are all ranch stream listeners, which is why there is one driver
(`bondy_listener_ranch`) today; the indirection is the seam for a transport
whose lifecycle primitives are not ranch's — one that spawns its own listen
process and accepts a different option set — since such a transport shares
none of `ranch:suspend_listener/1`, `resume_listener/1` or `procs/2`.
""".

-export([start/1]).
-export([stop/1]).
-export([suspend/1]).
-export([resume/1]).
-export([connections/1]).
-export([base_opts/1]).
-export([reconfigure/2]).

%% =============================================================================
%% CALLBACKS
%% =============================================================================

-callback start(bondy_listener_config:t()) -> ok | {error, term()}.
-callback stop(bondy_listener_config:t()) -> ok.
-callback suspend(bondy_listener_config:t()) -> ok.
-callback resume(bondy_listener_config:t()) -> ok | {error, term()}.
-callback connections(bondy_listener_config:t()) -> [pid()].
%% The options the running listener holds, or `not_running`.
-callback base_opts(bondy_listener_config:t()) -> {ok, map()} | not_running.
%% Applies `TransOpts` to the running listener. `{error, _}` means the
%% listener and its options are unchanged; `{held, Result}` means the listener
%% holds the options, and `Result` says whether it accepts with them.
-callback reconfigure(bondy_listener_config:t(), TransOpts :: map()) ->
    {held, ok | {error, {unavailable, atom(), term()}}}
    | {error, {invalid_value, socket_opts, term()}}.

%% =============================================================================
%% API
%% =============================================================================

-spec start(bondy_listener_config:t()) -> ok | {error, term()}.
start(Listener) -> (driver(Listener)):start(Listener).

-spec stop(bondy_listener_config:t()) -> ok.
stop(Listener) -> (driver(Listener)):stop(Listener).

-spec suspend(bondy_listener_config:t()) -> ok.
suspend(Listener) -> (driver(Listener)):suspend(Listener).

-spec resume(bondy_listener_config:t()) -> ok | {error, term()}.
resume(Listener) -> (driver(Listener)):resume(Listener).

-spec connections(bondy_listener_config:t()) -> [pid()].
connections(Listener) -> (driver(Listener)):connections(Listener).

-spec base_opts(bondy_listener_config:t()) -> {ok, map()} | not_running.
base_opts(Listener) -> (driver(Listener)):base_opts(Listener).

-spec reconfigure(bondy_listener_config:t(), map()) ->
    {held, ok | {error, {unavailable, atom(), term()}}}
    | {error, {invalid_value, socket_opts, term()}}.
reconfigure(Listener, TransOpts) ->
    (driver(Listener)):reconfigure(Listener, TransOpts).

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
driver(#{driver := Driver}) -> Driver.
