%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_cert_manager_wamp_api).
-moduledoc """
`bondy_wamp_api` implementation exposing `bondy_cert_manager` operations
(reloading CA certs, rotating listener certificates and managing mTLS client
authentication) as WAMP procedures.

## Master realm only

Every procedure here goes through `bondy_wamp_api_utils:admin_call_args/3`.
None of them takes a realm argument — a listener reference is not a realm — and
none of them is a per-realm decision: the CA trust store and a listener's
certificate are NODE state, shared by every realm the node serves.

That asymmetry is why the check is written rather than inherited. The dealer's
`bondy_rbac:authorize(<<"wamp.call">>, Uri, Ctxt)` is the primary gate and holds
in an ordinary realm, but it returns `ok` unconditionally for a realm with
security DISABLED, and in that configuration a tenant session could otherwise
reload the CA store and swap every listener's certificate on the node. Local
authority, node-wide effect, across the tenant boundary.
""".
-behaviour(bondy_wamp_api).

-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_uris.hrl").

-export([handle_call/3]).

-ifdef(TEST).
-export([decode_mtls_opts/1]).
-export([rotate_all_error/2]).
-endif.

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

handle_call(?BONDY_CERT_RELOAD_CACERTS, #call{} = M, Ctxt) ->
    [] = bondy_wamp_api_utils:admin_call_args(M, Ctxt, 0),
    ok = bondy_cert_manager:reload_cacerts(),
    R = bondy_wamp_message:result(M#call.request_id, #{}, []),
    {reply, R};
handle_call(?BONDY_CERT_ROTATE_ALL, #call{} = M, Ctxt) ->
    [] = bondy_wamp_api_utils:admin_call_args(M, Ctxt, 0),
    case bondy_cert_manager:rotate_all_listeners() of
        ok ->
            {reply, bondy_wamp_message:result(M#call.request_id, #{}, [])};
        {error, Failed} ->
            {reply, rotate_all_error(M, Failed)}
    end;
handle_call(?BONDY_CERT_ROTATE_LISTENER, #call{} = M, Ctxt) ->
    [Arg] = bondy_wamp_api_utils:admin_call_args(M, Ctxt, 1),
    with_listener(M, Arg, fun(Name) ->
        change_reply(M, bondy_cert_manager:rotate_listener(Name))
    end);
handle_call(?BONDY_CERT_GET_SERVER_CERT_INFO, #call{} = M, Ctxt) ->
    [Arg] = bondy_wamp_api_utils:admin_call_args(M, Ctxt, 1),
    with_listener(M, Arg, fun(Name) ->
        stored_or_disabled(
            M, Name, bondy_cert_manager:get_server_cert_info(Name)
        )
    end);
handle_call(?BONDY_CERT_SET_CLIENT_AUTH, #call{} = M, Ctxt) ->
    [Arg, Opts] = bondy_wamp_api_utils:admin_call_args(M, Ctxt, 2),
    with_listener(M, Arg, fun(Name) ->
        case decode_mtls_opts(Opts) of
            {ok, Request} ->
                change_reply(
                    M, bondy_cert_manager:set_client_auth(Name, Request)
                );
            {error, _} = Error ->
                bondy_wamp_api_utils:maybe_error(Error, M)
        end
    end);
handle_call(?BONDY_CERT_GET_CLIENT_AUTH, #call{} = M, Ctxt) ->
    [Arg] = bondy_wamp_api_utils:admin_call_args(M, Ctxt, 1),
    with_listener(M, Arg, fun(Name) ->
        stored_or_disabled(M, Name, bondy_cert_manager:get_client_auth(Name))
    end);
handle_call(_, #call{} = M, _) ->
    E = bondy_wamp_api_utils:no_such_procedure_error(M),
    {reply, E}.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% A listener left suspended answers `bondy.error.unavailable`, naming it.
change_reply(#call{} = M, {error, {unavailable, Name, Reason}}) ->
    bondy_wamp_api_utils:suspended_listeners_error(M, [{Name, Reason}]);
change_reply(#call{} = M, ok) ->
    bondy_wamp_message:result(M#call.request_id, #{}, []);
change_reply(#call{} = M, {error, _} = Error) ->
    bondy_wamp_api_utils:maybe_error(Error, M).

%% @private
%% Every failed listener is listed. One left suspended is the failure an
%% operator must act on, so any decides the type; otherwise every failure is
%% a refused setting and each listener keeps its previous certificate.
rotate_all_error(#call{} = M, Failed) ->
    Names = lists:join(", ", [atom_to_binary(N) || {N, _} <- Failed]),
    Suspended = [N || {N, {unavailable, _, _}} <- Failed],
    {Type, Description} =
        case Suspended of
            [_ | _] ->
                {unavailable, <<
                    "A listener with reason unavailable holds its new "
                    "certificate but could not reopen its listening "
                    "socket, so it accepts no new connection: resolve "
                    "the reason, then call bondy.listener.resume. Every "
                    "other listener named keeps its previous certificate."
                >>};
            [] ->
                {invalid_value,
                    ~"Each listener named keeps its previous certificate."}
        end,
    Error = bondy_connect_error:new(Type, #{
        message => iolist_to_binary([
            "Listeners whose certificate was not rotated: ", Names, "."
        ]),
        description => Description,
        details => #{
            listeners => [
                #{listener => N, reason => rotate_failure(R)}
             || {N, R} <- Failed
            ]
        }
    }),
    bondy_wamp_api_utils:error(Error, M).

%% @private
rotate_failure({invalid_value, _, _, Description}) ->
    Description;
rotate_failure({invalid_value, socket_opts, Reason}) ->
    bondy_connect_error:format_term(Reason);
rotate_failure({unavailable, _, Reason}) ->
    iolist_to_binary([
        "unavailable: ", bondy_connect_error:format_term(Reason)
    ]).

%% @private
%% The listener named by `Arg`, looked up without creating an atom.
with_listener(#call{} = M, Arg, Fun) ->
    case bondy_listener_manager:lookup_name(Arg) of
        {ok, Name} ->
            {reply, Fun(Name)};
        error ->
            {reply, bondy_wamp_api_utils:unknown_listener_error(M, Arg)}
    end.

%% @private
%% Boot loads enabled listeners only, so `not_found` on a disabled one says
%% why.
stored_or_disabled(#call{} = M, Name, {error, not_found} = Result) ->
    case bondy_listener_manager:listener(Name) of
        {ok, #{enabled := false}} ->
            Error = bondy_connect_error:new(not_found, #{
                message => ~"The listener is disabled.",
                description =>
                    ~"A disabled listener's certificate material is loaded only when the listener is enabled or a call stores it.",
                details => #{listener => Name}
            }),
            bondy_wamp_api_utils:error(Error, M);
        {ok, #{enabled := true}} ->
            bondy_wamp_api_utils:maybe_error(Result, M)
    end;
stored_or_disabled(#call{} = M, _, Result) ->
    bondy_wamp_api_utils:maybe_error(Result, M).

-doc false.
%% The request replaces the listener's whole mTLS configuration, so every key
%% must be understood: an unknown key or value is refused, never dropped.
-spec decode_mtls_opts(term()) ->
    {ok, bondy_cert_manager:client_auth_request()}
    | {error, {invalid_value, term(), term(), binary()}}.

decode_mtls_opts(Map) when is_map(Map) ->
    maps:fold(
        fun
            (_, _, {error, _} = Error) ->
                Error;
            (K, V, {ok, Acc}) ->
                case decode_mtls_opt(K, V) of
                    {ok, Key, Value} -> {ok, Acc#{Key => Value}};
                    error -> {error, {invalid_value, K, V, unknown_option()}}
                end
        end,
        {ok, #{}},
        Map
    );
decode_mtls_opts(Term) ->
    {error, {invalid_value, options, Term, ~"The options must be a map."}}.

%% @private
unknown_option() ->
    ~"The options take verify (verify_peer or verify_none), fail_if_no_peer_cert (a boolean) and cacertfile (a string).".

%% @private
decode_mtls_opt(~"verify", ~"verify_peer") ->
    {ok, verify, verify_peer};
decode_mtls_opt(~"verify", ~"verify_none") ->
    {ok, verify, verify_none};
decode_mtls_opt(~"fail_if_no_peer_cert", V) when is_boolean(V) ->
    {ok, fail_if_no_peer_cert, V};
decode_mtls_opt(~"cacertfile", V) when is_binary(V) -> {ok, cacertfile, V};
decode_mtls_opt(_, _) ->
    error.
