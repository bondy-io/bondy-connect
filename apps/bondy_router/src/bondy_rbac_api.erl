%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_rbac_api).
-moduledoc """
Implements the `bondy_wamp_api` behaviour for the RBAC administrative API,
dispatching the `bondy.user.*`, `bondy.group.*`, `bondy.grant.*` and
`bondy.source.*` WAMP procedures to the corresponding RBAC modules.
""".
-behaviour(bondy_wamp_api).

-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_uris.hrl").

-export([handle_call/3]).
-export([handle_event/2]).

%% Shared with `bondy_realm_api` for `bondy.realm.grants`.
-export([grants_reply/3]).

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
%% bondy.user.*
%% -----------------------------------------------------------------------------
handle_call(?BONDY_USER_ADD, #call{} = M, Ctxt) ->
    [Uri, Data] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_user:add(Uri, bondy_rbac_user:new(Data)) of
        {ok, User} ->
            Ext = bondy_rbac_user:to_external(User),
            R = bondy_wamp_message:result(M#call.request_id, #{}, [Ext]),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_DELETE, #call{} = M, Ctxt) ->
    [Uri, Username] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_user:remove(Uri, Username) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, {in_use, Uris}} ->
            Error = bondy_connect_error:new(conflict, #{
                message =>
                    ~"Users in other realms sign on through this user.",
                description =>
                    ~"Delete the user from the realms listed in details.realms first.",
                details => #{realms => Uris}
            }),
            {reply, bondy_wamp_api_utils:error(Error, M)};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_GET, #call{} = M, Ctxt) ->
    [Uri, Username] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_user:lookup(Uri, Username) of
        {ok, User} ->
            Ext = bondy_rbac_user:to_external(User),
            R = bondy_wamp_message:result(M#call.request_id, #{}, [Ext]),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_IS_ENABLED, #call{} = M, Ctxt) ->
    [Uri, Username] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_user:lookup(Uri, Username) of
        {ok, User} ->
            Res = bondy_rbac_user:is_enabled(User),
            R = bondy_wamp_message:result(M#call.request_id, #{}, [Res]),
            {reply, R};
        {error, not_found} ->
            E = bondy_wamp_api_utils:error({no_such_user, Username}, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_ENABLE, #call{} = M, Ctxt) ->
    [Uri, Username] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_user:enable(Uri, Username) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_DISABLE, #call{} = M, Ctxt) ->
    [Uri, Username] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_user:disable(Uri, Username) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_LIST, #call{} = M, Ctxt) ->
    [Uri] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 1),
    bondy_wamp_api_utils:page_reply(
        M,
        bondy_rbac_user:page_fingerprint(Uri),
        bondy_wamp_api_utils:map_pager(
            fun bondy_rbac_user:to_external/1,
            fun(Limit, Cursor) -> bondy_rbac_user:page(Uri, Limit, Cursor) end
        )
    );
handle_call(?BONDY_USER_UPDATE, #call{} = M, Ctxt) ->
    [Uri, Username, Info] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3),

    case bondy_rbac_user:update(Uri, Username, Info) of
        {ok, User} ->
            Ext = bondy_rbac_user:to_external(User),
            R = bondy_wamp_message:result(M#call.request_id, #{}, [Ext]),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_CHANGE_PASSWORD, #call{} = M, Ctxt) ->
    %% L is either [Uri, Username, New] or [Uri, Username, New, Old]
    L = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3, 4),

    case erlang:apply(bondy_rbac_user, change_password, L) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_ADD_ALIAS, #call{} = M, Ctxt) ->
    [Uri, Name, Alias] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3),

    case bondy_rbac_user:add_alias(Uri, Name, Alias) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_REMOVE_ALIAS, #call{} = M, Ctxt) ->
    [Uri, Name, Alias] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3),

    case bondy_rbac_user:remove_alias(Uri, Name, Alias) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_ADD_GROUP, #call{} = M, Ctxt) ->
    [Uri, Name, Group] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3),

    case bondy_rbac_user:add_group(Uri, Name, Group) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_ADD_GROUPS, #call{} = M, Ctxt) ->
    [Uri, Name, Groups] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3),

    case bondy_rbac_user:add_groups(Uri, Name, Groups) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_REMOVE_GROUP, #call{} = M, Ctxt) ->
    [Uri, Name, Groupname] = bondy_wamp_api_utils:validate_call_args(
        M, Ctxt, 3
    ),

    case bondy_rbac_user:remove_group(Uri, Name, Groupname) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_REMOVE_GROUPS, #call{} = M, Ctxt) ->
    [Uri, Name, Groupnames] = bondy_wamp_api_utils:validate_call_args(
        M, Ctxt, 3
    ),

    case bondy_rbac_user:remove_groups(Uri, Name, Groupnames) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_USER_GRANTS, #call{} = M, Ctxt) ->
    [Uri, Username] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    grants_reply(
        M,
        {?BONDY_USER_GRANTS, Uri, Username},
        fun() -> bondy_rbac:user_grants(Uri, Username) end
    );
%% -----------------------------------------------------------------------------
%% bondy.group.*
%% -----------------------------------------------------------------------------
handle_call(?BONDY_GROUP_ADD, #call{} = M, Ctxt) ->
    [Uri, Data] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_group:add(Uri, bondy_rbac_group:new(Data)) of
        {ok, Group} ->
            Ext = bondy_rbac_group:to_external(Group),
            R = bondy_wamp_message:result(M#call.request_id, #{}, [Ext]),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_GROUP_DELETE, #call{} = M, Ctxt) ->
    [Uri, Name] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_group:remove(Uri, Name) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_GROUP_GET, #call{} = M, Ctxt) ->
    [Uri, Name] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_group:lookup(Uri, Name) of
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E};
        Group ->
            Ext = bondy_rbac_group:to_external(Group),
            R = bondy_wamp_message:result(M#call.request_id, #{}, [Ext]),
            {reply, R}
    end;
handle_call(?BONDY_GROUP_LIST, #call{} = M, Ctxt) ->
    [Uri] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 1),
    bondy_wamp_api_utils:page_reply(
        M,
        bondy_rbac_group:page_fingerprint(Uri),
        bondy_wamp_api_utils:map_pager(
            fun bondy_rbac_group:to_external/1,
            fun(Limit, Cursor) -> bondy_rbac_group:page(Uri, Limit, Cursor) end
        )
    );
handle_call(?BONDY_GROUP_UPDATE, #call{} = M, Ctxt) ->
    [Uri, Name, Info] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3),

    case bondy_rbac_group:update(Uri, Name, Info) of
        {ok, Group} ->
            Ext = bondy_rbac_group:to_external(Group),
            R = bondy_wamp_message:result(M#call.request_id, #{}, [Ext]),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_GROUP_ADD_GROUP, #call{} = M, Ctxt) ->
    [Uri, Name, Group] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3),

    case bondy_rbac_group:add_group(Uri, Name, Group) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_GROUP_ADD_GROUPS, #call{} = M, Ctxt) ->
    [Uri, Name, Groups] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3),

    case bondy_rbac_group:add_groups(Uri, Name, Groups) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_GROUP_REMOVE_GROUP, #call{} = M, Ctxt) ->
    [Uri, Name, Groupname] = bondy_wamp_api_utils:validate_call_args(
        M, Ctxt, 3
    ),

    case bondy_rbac_group:remove_group(Uri, Name, Groupname) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_GROUP_REMOVE_GROUPS, #call{} = M, Ctxt) ->
    [Uri, Name, Groupnames] = bondy_wamp_api_utils:validate_call_args(
        M, Ctxt, 3
    ),

    case bondy_rbac_group:remove_groups(Uri, Name, Groupnames) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_GROUP_GRANTS, #call{} = M, Ctxt) ->
    [Uri, GroupName] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    grants_reply(
        M,
        {?BONDY_GROUP_GRANTS, Uri, GroupName},
        fun() -> bondy_rbac:group_grants(Uri, GroupName) end
    );
%% -----------------------------------------------------------------------------
%% bondy.grant.*
%% -----------------------------------------------------------------------------
handle_call(?BONDY_GRANT_CREATE, #call{} = M, Ctxt) ->
    [Uri, Data] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    case bondy_rbac:grant(Uri, Data) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_GRANT_REVOKE, #call{} = M, Ctxt) ->
    [Uri, Data] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),
    case bondy_rbac:revoke(Uri, Data) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
%% -----------------------------------------------------------------------------
%% bondy.source.*
%% -----------------------------------------------------------------------------
handle_call(?BONDY_SOURCE_ADD, #call{} = M, Ctxt) ->
    [Uri, Data] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2),

    case bondy_rbac_source:add(Uri, bondy_rbac_source:new_assignment(Data)) of
        {ok, Source} ->
            Ext = bondy_rbac_source:to_external(Source),
            R = bondy_wamp_message:result(M#call.request_id, #{}, [Ext]),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_SOURCE_DELETE, #call{} = M, Ctxt) ->
    [Uri, Username, CIDR] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 3),

    case bondy_rbac_source:remove(Uri, Username, CIDR) of
        ok ->
            R = bondy_wamp_message:result(M#call.request_id, #{}),
            {reply, R};
        {error, Reason} ->
            E = bondy_wamp_api_utils:error(Reason, M),
            {reply, E}
    end;
handle_call(?BONDY_SOURCE_GET, #call{} = M, _) ->
    E = bondy_wamp_api_utils:deprecated_procedure_error(M),
    {reply, E};
handle_call(?BONDY_SOURCE_LIST, #call{} = M, Ctxt) ->
    [Uri] = bondy_wamp_api_utils:validate_call_args(M, Ctxt, 1),
    bondy_wamp_api_utils:page_reply(
        M,
        bondy_rbac_source:page_fingerprint(Uri),
        bondy_wamp_api_utils:map_pager(
            fun bondy_rbac_source:to_external/1,
            fun(Limit, Cursor) -> bondy_rbac_source:page(Uri, Limit, Cursor) end
        )
    );
handle_call(?BONDY_SOURCE_MATCH, #call{} = M, Ctxt) ->
    {Uri, Username, ConnIP} =
        case bondy_wamp_api_utils:validate_call_args(M, Ctxt, 2, 3) of
            [U, Name] -> {U, Name, undefined};
            [U, Name, IP] -> {U, Name, IP}
        end,
    bondy_wamp_api_utils:keyset_reply(
        M,
        {?BONDY_SOURCE_MATCH, Uri, Username, ConnIP},
        fun() ->
            {
                [
                    {K, bondy_rbac_source:to_external(S)}
                 || {K, S} <- bondy_rbac_source:match_entries(
                        Uri, Username, ConnIP
                    )
                ],
                #{}
            }
        end
    );
%% -----------------------------------------------------------------------------
%% bondy.grant.*
%% -----------------------------------------------------------------------------

handle_call(?BONDY_RBAC_AUTHORIZE, #call{} = M, Ctxt) ->
    %% Realm-FIRST, like every other procedure in this module: a session in
    %% an ordinary realm may only name its own realm
    %% (`validate_call_args/3` refuses any other) and a master-realm session
    %% may name any; both need `wamp.call` on this URI. The realm argument
    %% is OPTIONAL: with one argument missing the validator prepends the
    %% caller's own realm.
    [RealmUri, AuthId, Permission, Resource] =
        bondy_wamp_api_utils:validate_call_args(M, Ctxt, 4),
    RBACCtxt = bondy_rbac:get_context(RealmUri, AuthId),
    R =
        try bondy_rbac:authorize(Permission, Resource, RBACCtxt) of
            ok ->
                bondy_wamp_message:result(M#call.request_id, #{}, [true])
        catch
            error:{not_authorized, Msg} ->
                bondy_wamp_message:result(
                    M#call.request_id, #{}, [false], #{message => Msg}
                )
        end,

    {reply, R};
handle_call(_, #call{} = M, _) ->
    E = bondy_wamp_api_utils:no_such_procedure_error(M),
    {reply, E}.

handle_event(_, _) ->
    ok.

-doc """
Returns the reply of a grants procedure: one page of the grants that `Grants`
reads. Each grant is keyed by what it applies to:
- a resource, for the grants of a user or a group;
- a role and a resource, for the grants of a realm.

The key is unique within the list, because `bondy_rbac` merges the
permissions of one key into one grant.
""".
-spec grants_reply(wamp_call(), Identity :: term(), fun(() -> [term()])) ->
    {reply, wamp_result() | wamp_error()}.

grants_reply(M, Identity, Grants) ->
    bondy_wamp_api_utils:keyset_reply(M, Identity, fun() ->
        {
            [
                {element(1, G), bondy_rbac:externalize_grant(G)}
             || G <- Grants()
            ],
            #{}
        }
    end).

%% =============================================================================
%% PRIVATE
%% =============================================================================
