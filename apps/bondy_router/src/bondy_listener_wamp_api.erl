%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_listener_wamp_api).
-moduledoc """
`bondy_wamp_api` implementation exposing listener suspend and resume as WAMP
procedures, so a node can be taken out of rotation and put back without
restarting it or editing its configuration.

Suspending stops a listener accepting new connections and leaves established
ones alone, which is what makes this a drain rather than a stop: use
`bondy.listener.suspend`, wait for the sessions to finish, and the node has left
rotation without dropping work. Nothing here stops a listener — that is
`bondy_router_app`'s shutdown path.

Both procedures take a PHASE rather than a listener name, because that is the
grain `bondy_listener_manager` suspends at and the grain the distinction matters
at: `early` carries `/ping`, `/ready` and `/metrics`. Suspending `all` therefore
takes liveness and readiness down with everything else, and an orchestrator
watching those will read the node as dead and hard-kill it. It is accepted
because an operator may legitimately want it, and logged for the same reason.

## The authentication fence of a listener

`bondy.listener.auth_fence.get` and `.set` take a listener NAME. They read and
change whether the authentication freshness fence applies on that listener
(`bondy_auth:listener_fence/1`, `bondy_auth:set_listener_fence/2`). A listener
has no policy of its own: with the fence on, the node's policy decides. A
change acts on the node that answers, is read by the next authentication on
the listener, and is not written to `bondy.conf`.
""".
-behaviour(bondy_wamp_api).

-include_lib("kernel/include/logger.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_uris.hrl").

-export([handle_call/3]).

%% The reply of `auth_fence.get`, also used by `bondy_cluster_api`.
-export([auth_fence/1]).

%% =============================================================================
%% API
%% =============================================================================

-spec handle_call(
    Proc :: uri(), M :: bondy_wamp_message:call(), Ctxt :: bondy_context:t()
) ->
    ok
    | continue
    | {continue, uri() | wamp_call()}
    | {continue, uri() | wamp_call(), fun(
        (Reason :: any()) -> wamp_error() | undefined
    )}
    | {reply, wamp_result() | wamp_error()}.

handle_call(?BONDY_LISTENER_SUSPEND, #call{} = M, Ctxt) ->
    apply_to_phase(M, Ctxt, suspend);
handle_call(?BONDY_LISTENER_RESUME, #call{} = M, Ctxt) ->
    apply_to_phase(M, Ctxt, resume);
handle_call(?BONDY_LISTENER_AUTH_FENCE_GET, #call{} = M, Ctxt) ->
    [Arg] = bondy_wamp_api_utils:admin_call_args(M, Ctxt, 1),
    case bondy_listener_manager:lookup_name(Arg) of
        {ok, Name} ->
            R = bondy_wamp_message:result(M#call.request_id, #{}, [
                auth_fence(Name)
            ]),
            {reply, R};
        error ->
            {reply, bondy_wamp_api_utils:unknown_listener_error(M, Arg)}
    end;
handle_call(?BONDY_LISTENER_AUTH_FENCE_SET, #call{} = M, Ctxt) ->
    [Arg, Enabled] = bondy_wamp_api_utils:admin_call_args(M, Ctxt, 2),
    {reply,
        set_auth_fence(
            M, bondy_listener_manager:lookup_name(Arg), Arg, Enabled
        )};
handle_call(_, #call{} = M, _) ->
    E = bondy_wamp_api_utils:no_such_procedure_error(M),
    {reply, E}.

-doc """
How the fence applies on listener `Name`, as `auth_fence.get` replies:
`listener`, `mode` (`on`, `off` or `master_realm`) and `admits`. `admits` says
whether an authentication that the fence applies to is admitted on the
listener now; with mode `off` it is `true`.
""".
-spec auth_fence(Name :: atom()) -> map().

auth_fence(Name) ->
    {ok, Mode} = bondy_auth:listener_fence(Name),
    #{
        ~"listener" => atom_to_binary(Name),
        ~"mode" => atom_to_binary(Mode),
        %% The empty URI is no realm, so every mode but `off` fences it.
        ~"admits" => bondy_auth:security_fence(Name, <<>>) =:= ok
    }.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% `Enabled` is `true`, `false`, or the JSON null, which returns the listener
%% to its configured setting and arrives as `null` or `undefined` depending on
%% the serializer.
set_auth_fence(#call{} = M, error, Arg, _Enabled) ->
    bondy_wamp_api_utils:unknown_listener_error(M, Arg);
set_auth_fence(#call{} = M, {ok, Name}, _Arg, Enabled) ->
    Modes = #{true => on, false => off, null => default, undefined => default},
    case maps:find(Enabled, Modes) of
        {ok, Mode} ->
            ok = bondy_auth:set_listener_fence(Name, Mode),
            ?LOG_NOTICE(#{
                description =>
                    "Listener authentication fence changed through the API",
                listener => Name,
                auth_fence => Mode
            }),
            bondy_wamp_message:result(M#call.request_id, #{}, [
                auth_fence(Name)
            ]);
        error ->
            bondy_wamp_api_utils:error({invalid_value, ~"enabled", Enabled}, M)
    end.

%% @private
%% The two procedures differ only in which manager function runs, so the argument
%% decoding, the error reply and the log record are shared rather than written
%% twice.
apply_to_phase(#call{} = M, Ctxt, Op) ->
    %% `admin_call_args/3`: the argument is a listener PHASE, not a realm, so
    %% neither realm-first validator fits — one would complete a zero-argument
    %% call with the caller's realm URI and read it as a phase name. Whether
    %% this node accepts connections is not a per-realm decision either, so the
    %% master realm is the only place it can be made.
    [Arg] = bondy_wamp_api_utils:admin_call_args(M, Ctxt, 1),
    case phase(Arg) of
        error ->
            {reply, invalid_phase_error(M, Arg)};
        Phase ->
            case bondy_wamp_api_utils:dry_run(M) of
                true -> {reply, phase_dry_run(M, Op, Phase)};
                false -> {reply, do_apply_to_phase(M, Op, Phase)}
            end
    end.

%% @private
%% Whether this node accepts connections is invisible from the WAMP API — no
%% procedure reports listener state — so the dry run is the ONLY way to see
%% which listeners a phase names before acting on it. That is also why the
%% phase decode above matters: `bondy_listener_manager:in_phase/1` answers the
%% empty list for a name it does not know, and reporting success for having
%% suspended nothing is the failure this pair guards against.
phase_dry_run(#call{} = M, Op, Phase) ->
    Names = bondy_listener_manager:names_in_phase(Phase),
    Would =
        case Op of
            suspend ->
                <<
                    "Stop accepting new connections on these listeners. "
                    "Established connections would be unaffected."
                >>;
            resume ->
                ~"Resume accepting new connections on these listeners."
        end,
    bondy_wamp_api_utils:dry_run_result(M, Would, #{
        ~"phase" => atom_to_binary(Phase, utf8),
        ~"listeners" => [atom_to_binary(N, utf8) || N <- Names]
    }).

%% @private
do_apply_to_phase(#call{} = M, Op, Phase) ->
    Result = bondy_listener_manager:Op(Phase),
    %% An operator changing whether this node accepts connections leaves
    %% no other trace: the manager does not log, and a suspended
    %% listener looks identical to one that was never started.
    ?LOG_NOTICE(#{
        description =>
            "Listener phase suspended or resumed through the admin API",
        operation => Op,
        phase => Phase,
        result => Result
    }),
    case Result of
        ok ->
            bondy_wamp_message:result(M#call.request_id, #{}, []);
        {error, Failed} ->
            bondy_wamp_api_utils:suspended_listeners_error(M, Failed)
    end.

%% @private
%% Total, and the only binary-to-phase decode there is.
%%
%% NOT `binary_to_existing_atom/1`, which the neighbouring API modules use for a
%% listener name: it raises `badarg` for a name no atom table entry matches, and a
%% raise here reports to the caller as an internal error rather than as the bad
%% argument it is. It would also admit any atom that happens to exist in the VM —
%% `listeners`, say — which `bondy_listener_manager:in_phase/1` then answers with
%% the empty list, reporting success for having suspended nothing.
%%
%% These three names are the members of `bondy_listener_manager:phase()`. Erlang
%% cannot derive one from the other, so a phase added there has to be added here.
phase(~"early") -> early;
phase(~"normal") -> normal;
phase(~"all") -> all;
phase(_) -> error.

%% @private
invalid_phase_error(#call{} = M, Value) ->
    Error = bondy_connect_error:new(invalid_argument, #{
        message => ~"Unknown listener phase.",
        description =>
            ~"The phase must be one of \"early\", \"normal\" or \"all\".",
        details => #{phase => Value}
    }),
    bondy_wamp_api_utils:error(Error, M).
