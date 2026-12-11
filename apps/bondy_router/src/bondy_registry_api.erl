%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_registry_api).
-moduledoc """
The `bondy.*` registry introspection procedures. Each takes the realm it reads
as its first argument, so a master-realm session can read any realm; the
`wamp.*` meta procedures in `bondy_wamp_meta_api` read the caller's own realm
only.

The enumerations are **paginated** (`bondy.registration.list|match`,
`bondy.subscription.list|match`, `bondy.registration.callee.list`). Each one
runs a `bondy_registry_meta:page/4` walk through
`bondy_wamp_api_utils:page_reply/4`. The page sizes are
`bondy_registry_meta:{default,max}_page_size/0`.

`bondy.registration.list_callees` and `bondy.subscription.list_subscribers`
page the members of one entry through the same walk. Each member is a
`#{node, session_id}`.

The other procedures addressed by an id (`bondy.registration.get|
count_callees`, `bondy.subscription.get|count_subscribers`) return what their
`wamp.*` namesakes return for the caller's realm.
""".
-behaviour(bondy_wamp_api).

-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy.hrl").
-include("bondy_uris.hrl").

-export([handle_call/3]).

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

%% -----------------------------------------------------------------------------
%% bondy.registration.*
%% -----------------------------------------------------------------------------
handle_call(?BONDY_REGISTRATION_LIST, M, Ctxt) ->
    [RealmUri] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 1),
    page(M, registration, RealmUri, list);
handle_call(?BONDY_REGISTRATION_MATCH, M, Ctxt) ->
    [RealmUri, Uri] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    page(M, registration, RealmUri, {match, Uri});
handle_call(?BONDY_REGISTRATION_CALLEE_LIST, M, Ctxt) ->
    %% The callees of a realm (1 argument) or of a procedure (2 arguments).
    %% `bondy_dealer:callees/1,2` is not used: under write-only RIB, it
    %% answers with the entries of the serving node only.
    case bondy_wamp_api_utils:validate_call_args(M, Ctxt, 1, 2) of
        [RealmUri] ->
            page(M, registration, RealmUri, {members, all});
        [RealmUri, ProcedureUri] ->
            page(M, registration, RealmUri, {members, ProcedureUri})
    end;
handle_call(?BONDY_REGISTRATION_GET, M, Ctxt) ->
    [RealmUri, Id] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    reply_value(
        M,
        registration,
        Id,
        bondy_registry_meta:get(
            registration, RealmUri, Id
        )
    );
handle_call(?BONDY_REGISTRATION_LIST_CALLEES, M, Ctxt) ->
    [RealmUri, Id] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    page(M, registration, RealmUri, {members_of, Id});
handle_call(?BONDY_REGISTRATION_COUNT_CALLEES, M, Ctxt) ->
    [RealmUri, Id] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    reply_value(
        M,
        registration,
        Id,
        bondy_registry_meta:count_members(
            registration, RealmUri, Id
        )
    );
%% -----------------------------------------------------------------------------
%% bondy.subscription.*
%% -----------------------------------------------------------------------------
handle_call(?BONDY_SUBSCRIPTION_LIST, M, Ctxt) ->
    [RealmUri] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 1),
    page(M, subscription, RealmUri, list);
handle_call(?BONDY_SUBSCRIPTION_MATCH, M, Ctxt) ->
    [RealmUri, Uri] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    page(M, subscription, RealmUri, {match, Uri});
handle_call(?BONDY_SUBSCRIPTION_GET, M, Ctxt) ->
    [RealmUri, Id] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    reply_value(
        M,
        subscription,
        Id,
        bondy_registry_meta:get(
            subscription, RealmUri, Id
        )
    );
handle_call(?BONDY_SUBSCRIPTION_LIST_SUBSCRIBERS, M, Ctxt) ->
    [RealmUri, Id] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    page(M, subscription, RealmUri, {members_of, Id});
handle_call(?BONDY_SUBSCRIPTION_COUNT_SUBSCRIBERS, M, Ctxt) ->
    [RealmUri, Id] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    reply_value(
        M,
        subscription,
        Id,
        bondy_registry_meta:count_members(
            subscription, RealmUri, Id
        )
    );
handle_call(_, M, _) ->
    E = bondy_wamp_api_utils:no_such_procedure_error(M),
    {reply, E}.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
reply_value(M, Type, Id, Result) ->
    case bondy_wamp_api_utils:entry_result(Type, Id, Result) of
        {ok, Value} ->
            {reply, bondy_wamp_message:result(M#call.request_id, #{}, [Value])};
        {error, Reason} ->
            {reply, bondy_wamp_api_utils:error(Reason, M)}
    end.

%% @private
%% One cluster-wide keyset page of the walk `Scope`. The page sizes are the
%% ones `bondy_registry_meta` configures, not the shared ones.
page(M, Type, RealmUri, Scope) ->
    bondy_wamp_api_utils:page_reply(
        M,
        {
            bondy_registry_meta:default_page_size(),
            bondy_registry_meta:max_page_size()
        },
        bondy_registry_meta:fingerprint(Type, RealmUri, Scope),
        fun(Limit, Cursor) ->
            Opts = #{limit => Limit, cursor => Cursor},
            case bondy_registry_meta:page(Type, RealmUri, Scope, Opts) of
                {ok, _} = OK ->
                    OK;
                {error, Reason} = Error when
                    Reason == stale; Reason == malformed
                ->
                    Error;
                {error, Reason} when
                    Reason == not_found; Reason == unavailable
                ->
                    %% Only the `{members_of, Id}` walk resolves an id.
                    {members_of, Id} = Scope,
                    bondy_wamp_api_utils:entry_result(
                        Type, Id, {error, Reason}
                    )
            end
        end
    ).
