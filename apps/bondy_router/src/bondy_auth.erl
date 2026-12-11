%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_auth).
-moduledoc """
This module provides the behaviour to be implemented by the authentication
methods used by Bondy. The module provides the functions required to setup an
authentication context, compute a challenge (in the case of challenge-response
methods) and authenticate a user based on the selected method out of the
available methods offered by the Realm and restricted by the access control
system and the user's password capabilities.
""".
-behaviour(bondy_sensitive).

-include_lib("partisan/include/partisan_util.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy.hrl").
-include("bondy_security.hrl").
-include("bondy_db_tables.hrl").

%% Default AE-freshness bound for the auth fence; overridable via the
%% `bondy_router` `auth_max_lag` app env (cuttlefish
%% `db.oplog.aae.fence.max_lag`).
%% AE rounds complete late on a busy node, so a bound near 1s refuses
%% authentication under transient CPU pressure with no security staleness in
%% play. 60s bounds the cross-node staleness window a node authenticates
%% against; revocation rides the per-user token_version fence and the
%% merge-reactor RBAC invalidation, not this bound.
-define(AUTH_MAX_LAG, 60000).
-define(LEGACY_COOKIE_TAB, bondy_auth_legacy_cookie_realms).

-type context() :: #{
    realm_uri := uri(),
    sso_realm_uri := uri(),
    session_id := optional(bondy_session_id:t()),
    source_ip := inet:ip_address(),
    user_id := binary(),
    user := optional(bondy_rbac_user:t()),
    admitted_methods := [binary()],
    available_methods := [binary()],
    role := optional(binary()),
    roles := optional([binary()]),
    host := optional(binary()),
    listener => atom() | binary() | undefined,
    provider => optional(binary()),
    method => binary(),
    callback_mod => module(),
    callback_mod_state => term()
}.

%% TODO change to
%% #{
%%     password => #{required => boolean(), protocols => list()},
%%     authorized_keys => #{required => boolean()},
%%     channel_binding => required => boolean(), types => list()}
%% }.
-type requirements() :: #{
    identification := boolean,
    password := {true, #{protocols := [cra | scram]}} | boolean(),
    authorized_keys := boolean(),
    any => requirements(),
    all => requirements()
}.
%% `listener` is the name of the listener the authentication arrived on. It
%% selects that listener's `auth_fence` setting (`security_fence/2`).
-type opts() :: #{
    host => binary(),
    listener => atom() | binary() | undefined,
    claims => map()
}.

-export_type([context/0]).
-export_type([requirements/0]).

%% BONDY_SENSITIVE CALLBACKS
-export([format_status/1]).
-export([admits/2]).
-export([check_credential/3]).
-export([init_tables/0]).

%% API
-export([authenticate/4]).
-export([authrealm/1]).
-export([available_methods/1]).
-export([available_methods/2]).
-export([challenge/3]).
-export([decoy/7]).
-export([fence_freshness/0]).
-export([fence_on_isolation/0]).
-export([fenced_listeners_refuse/0]).
-export([listener_fence/1]).
-export([set_listener_fence/2]).
-export([set_fence_on_isolation/1]).
-export([fence_freshness/1]).
-export([host/1]).
-export([init/5]).
-export([init/6]).
-export([issuer/1]).
-export([method/1]).
-export([method_info/0]).
-export([method_info/1]).
-export([methods/0]).
-export([provider/1]).
-export([realm_uri/1]).
-export([role/1]).
-export([roles/1]).
-export([security_fence/0]).
-export([security_fence/2]).
-export([session_id/1]).
-export([source_ip/1]).
-export([sso_realm_uri/1]).
-export([user/1]).
-export([user_id/1]).

%% =============================================================================
%% CALLBACKS
%% =============================================================================

-callback init(Ctxt :: context()) ->
    {ok, CBState :: term()}
    | {error, Reason :: any()}.

-callback requirements() -> requirements().

-callback challenge(DataIn :: map(), Ctxt :: context(), CBState :: term()) ->
    {false, CBState :: term()}
    | {true, ChallengeData :: map(), CBState :: term()}
    | {error, Reason :: any(), CBState :: term()}.

-callback authenticate(
    Signature :: binary(),
    DataIn :: map(),
    Ctxt :: context(),
    CBState :: term()
) ->
    {ok, DataOut :: map(), CBState :: term()}
    | {error, Reason :: any(), CBState :: term()}.

%% =============================================================================
%% BONDY_SENSITIVE CALLBACKS
%% =============================================================================

-spec format_status(Ctxt :: context()) -> context().

format_status(Ctxt) ->
    #{user_id := Id, user := User, callback_mod_state := CBModState} = Ctxt,

    Ctxt#{
        user_id => bondy_sensitive:wrap(Id),
        user => bondy_sensitive:wrap(User),
        callback_mod_state => bondy_sensitive:wrap(CBModState)
    }.

%% =============================================================================
%% API
%% =============================================================================

-doc """
WAMP-level authentication.
""".
-spec init(
    SessionId :: bondy_session_id:t(),
    Realm :: bondy_realm:t() | uri(),
    UserId :: binary() | anonymous | undefined,
    Roles :: all | binary() | [binary()] | undefined,
    SourceIP :: inet:ip_address()
) ->
    {ok, context()}
    | {error,
        {no_such_user, binary()}
        | {no_such_realm, binary()}
        | {no_such_groups, [bondy_rbac_group:name()]}}
    | no_return().

init(SessionId, Uri, UserId, Roles, SourceIP) ->
    init(SessionId, Uri, UserId, Roles, SourceIP, #{}).

-spec init(
    SessionId :: bondy_session_id:t(),
    Realm :: bondy_realm:t() | uri(),
    UserId :: binary() | anonymous | undefined,
    Roles :: all | binary() | [binary()] | undefined,
    SourceIP :: inet:ip_address(),
    Opts :: opts()
) ->
    {ok, context()}
    | {error,
        {no_such_user, binary()}
        | {no_such_realm, binary()}
        | {no_such_groups, [bondy_rbac_group:name()]}}
    | no_return().

init(SessionId, Uri, UserId, Roles, SourceIP, Opts) when
    is_binary(SessionId), is_binary(Uri), ?IS_IP(SourceIP)
->
    case bondy_realm:lookup(string:casefold(Uri)) of
        {ok, Realm} ->
            init(SessionId, Realm, UserId, Roles, SourceIP, Opts);
        {error, not_found} ->
            {error, {no_such_realm, Uri}}
    end;
init(SessionId, Realm, Username0, Roles0, SourceIP, Opts) when
    is_binary(SessionId), is_tuple(Realm), ?IS_IP(SourceIP), is_map(Opts)
->
    try
        RealmUri = bondy_realm:uri(Realm),
        SSORealmUri = bondy_realm:sso_realm_uri(Realm),

        case maps:find(claims, Opts) of
            {ok, _Claims} ->
                %% Transport-level auth with claims — tolerate missing user
                init_from_claims(
                    SessionId,
                    Realm,
                    RealmUri,
                    SSORealmUri,
                    Username0,
                    Roles0,
                    SourceIP,
                    Opts
                );
            error ->
                %% Standard WAMP auth — user lookup required
                init_from_user(
                    SessionId,
                    Realm,
                    RealmUri,
                    SSORealmUri,
                    Username0,
                    Roles0,
                    SourceIP,
                    Opts
                )
        end
    catch
        throw:Reason ->
            {error, Reason}
    end.

-doc """
Returns a context that challenges for the password method `Method` like an
existing user's, but never authenticates.

`bondy_wamp_protocol` uses it where a HELLO would otherwise be refused for a
reason that depends on the user, so the reply does not reveal whether `Authid`
exists. The salt and keys are derived from the realm's private keys and the
casefolded `Authid`, so every node of the cluster sends the same salt for the
same authid, as it does for a stored user (`bondy_wamp_protocol_SUITE`).

The decoy user holds every role in `Roles`, the roles the HELLO requested, so
its role is the one a user holding them gets. The WAMP-CRA challenge string
names that role.

`Opts` carries the `listener`, so the decoy meets the same fence as a stored
user on that listener (`security_fence/2`).
""".
-spec decoy(
    SessionId :: bondy_session_id:t(),
    Realm :: bondy_realm:t(),
    Authid :: binary(),
    Roles :: binary() | [binary()] | undefined,
    Method :: binary(),
    SourceIP :: inet:ip_address(),
    Opts :: opts()
) -> context().

decoy(SessionId, Realm, Authid0, Roles0, Method, SourceIP, Opts) when
    Method == ?WAMP_SCRAM_AUTH; Method == ?WAMP_CRA_AUTH
->
    Authid = casefold(Authid0),
    Keys = lists:sort(bondy_realm:private_keys(Realm)),
    RealmSecret = crypto:hash(sha512, term_to_binary(Keys, [deterministic])),
    Secret = crypto:mac(hmac, sha512, RealmSecret, Authid),
    %% Each field is a differently labelled HMAC of `Secret`, truncated.
    Password =
        case Method of
            ?WAMP_SCRAM_AUTH ->
                %% The same params as a stored record
                %% (`bondy_password_scram:new/3`).
                #{params := Params0} = bondy_password:default_opts(scram),
                Params = bondy_password_scram:validate_params(Params0),
                bondy_password:from_data(scram, Params, #{
                    salt => decoy_bytes(
                        Secret, ~"salt", bondy_password_scram:salt_length()
                    ),
                    stored_key => decoy_bytes(Secret, ~"stored_key", 32),
                    server_key => decoy_bytes(Secret, ~"server_key", 32)
                });
            ?WAMP_CRA_AUTH ->
                %% The same params and base64 encoding as a stored record
                %% (`bondy_password_cra:new/3`), which is what
                %% `bondy_auth_wamp_cra:challenge/3` reads.
                #{params := Params0} = bondy_password:default_opts(cra),
                Params = bondy_password_cra:validate_params(Params0),
                bondy_password:from_data(cra, Params, #{
                    salt => base64:encode(
                        decoy_bytes(
                            Secret, ~"salt", bondy_password_cra:salt_length()
                        )
                    ),
                    salted_password => base64:encode(
                        decoy_bytes(
                            Secret,
                            ~"salted_password",
                            bondy_password_cra:hash_length()
                        )
                    )
                })
        end,
    User0 = bondy_rbac_user:new(#{username => Authid}),
    User = User0#{
        password => Password,
        groups => [R || R <- lists:flatten([Roles0]), is_binary(R)]
    },
    {Role, Roles} = valid_roles(Roles0, User),
    #{
        provider => ?BONDY_AUTH_PROVIDER,
        session_id => SessionId,
        realm_uri => bondy_realm:uri(Realm),
        sso_realm_uri => bondy_realm:sso_realm_uri(Realm),
        user_id => Authid,
        user => User,
        role => Role,
        roles => Roles,
        source_ip => SourceIP,
        host => undefined,
        listener => maps:get(listener, Opts, undefined),
        admitted_methods => [Method],
        available_methods => [Method],
        decoy => true
    }.

-spec methods() -> [binary()].

methods() ->
    maps:keys(?BONDY_AUTHMETHODS_INFO).

-spec method_info() -> map().

method_info() ->
    ?BONDY_AUTHMETHODS_INFO.

-spec method_info(Method :: binary()) -> map() | no_return().

method_info(Method) ->
    maps:get(Method, ?BONDY_AUTHMETHODS_INFO).

-spec session_id(context()) -> bondy_session_id:t().

session_id(#{session_id := Value}) ->
    Value.

-spec user_id(context()) -> binary() | undefined.

user_id(#{user_id := Value}) ->
    Value.

-spec method(context()) -> [binary()].

method(#{method := Value}) ->
    Value.

-spec available_methods(context()) -> [binary()].

available_methods(#{available_methods := Value}) ->
    Value.

-doc """
Returns the sublist of `List` that holds only the authentication methods
available to the user of `Ctxt` from the current IP address.

The sublist keeps the order of `List`, and holds each method once. `List` is
`HELLO.Details.authmethods`, and the router challenges the head of the
sublist. So the router tries the methods in the order that the client
announced them, as the "skip forward" rule of the WAMP authentication
methods assumes.
""".
-spec available_methods(List :: [binary()], Ctxt :: context()) -> [binary()].

available_methods(List, #{available_methods := Available}) when is_list(List) ->
    Sublist = lists:foldl(
        fun(Method, Acc) ->
            case
                lists:member(Method, Available) andalso
                    not lists:member(Method, Acc)
            of
                true -> [Method | Acc];
                false -> Acc
            end
        end,
        [],
        List
    ),
    lists:reverse(Sublist).

-doc """
Returns `true` when the realm admits `Method` for the context's user from its
source IP address: the realm lists it, a source allows it, and the user meets
its requirements. Unlike `available_methods/1`, this includes methods that are
not offered in a WAMP HELLO, such as `oidcrp`.
""".
-spec admits(Method :: binary(), Ctxt :: context()) -> boolean().

admits(Method, #{admitted_methods := Admitted}) when is_binary(Method) ->
    lists:member(Method, Admitted).

-doc """
Checks that the realm admits a credential presented outside a WAMP HELLO, a
Bondy ticket, an OAuth2 access token or the identity an OIDC login
established, given its verified claims.

The credential is checked under its own method, read from its `authmethod`
claim: `oidcrp` for an identity from the OIDC login flow, `oauth2` for an
access token, and `ticket` for any other ticket. `Carrier` is `cookie` for a
credential that arrived in a cookie, which also needs `cookie`, the WAMP
transport-level method, and `direct` for one that reached Bondy any other
way: a request header, or the OIDC login's exchange with the provider.

`cookie` also admits an OIDC credential the realm does not admit under
`oidcrp`. That use is deprecated: Bondy logs a warning the first time it
happens for a realm on a node.
""".
-spec check_credential(
    Carrier :: cookie | direct, Claims :: map(), Ctxt :: context()
) -> ok | {error, no_authmethod}.

check_credential(Carrier, #{authmethod := Authmethod}, Ctxt) when
    (Carrier == cookie orelse Carrier == direct) andalso is_binary(Authmethod)
->
    Method = credential_method(Authmethod),
    Carried = Carrier == direct orelse admits(?WAMP_COOKIE_AUTH, Ctxt),

    case Carried andalso admits_credential(Method, Ctxt) of
        true -> ok;
        false -> {error, no_authmethod}
    end.

-doc """
Creates the table that records which realms have admitted an OIDC credential
through the deprecated use of `cookie`. Called once at application start.
""".
-spec init_tables() -> ok.

init_tables() ->
    Opts = [set, named_table, public, {read_concurrency, true}],
    {ok, ?LEGACY_COOKIE_TAB} = bondy_connect_table_manager:add_or_claim(
        ?LEGACY_COOKIE_TAB, Opts
    ),
    ok.

-spec provider(context()) -> [binary()].

provider(#{provider := Value}) ->
    Value.

-spec role(context()) -> binary().

role(#{role := Value}) ->
    Value.

-spec roles(context()) -> [binary()].

roles(#{roles := Value}) ->
    Value.

-spec user(context()) -> bondy_rbac_user:t() | undefined.

user(#{user := Value}) ->
    Value;
user(_) ->
    undefined.

-spec realm_uri(context()) -> uri().

realm_uri(#{realm_uri := Value}) ->
    Value.

-spec sso_realm_uri(context()) -> uri().

sso_realm_uri(#{sso_realm_uri := Value}) ->
    Value.

-spec authrealm(context()) -> uri().

authrealm(#{sso_realm_uri := undefined, realm_uri := Value}) ->
    Value;
authrealm(#{sso_realm_uri := Value}) ->
    Value.

-spec source_ip(context()) -> inet:ip_address().

source_ip(#{source_ip := Value}) ->
    Value.

-spec host(context()) -> optional(binary()).

host(#{host := Value}) ->
    Value.

-spec issuer(context()) -> binary().

issuer(#{host := undefined} = T) ->
    authrealm(T);
issuer(#{host := Host} = T) ->
    Uri = authrealm(T),
    <<Host/binary, "/", Uri/binary>>.

-spec challenge(Method :: binary(), DataIn :: map(), Ctxt :: context()) ->
    {false, NewCtxt :: context()}
    | {true, ChallengeData :: map(), NewCtxt :: context()}
    | {error, Reason :: any()}.

challenge(Method, DataIn, #{method := Method} = Ctxt0) ->
    #{
        callback_mod := CBMod,
        callback_mod_state := CBModState0
    } = Ctxt0,

    try CBMod:challenge(DataIn, Ctxt0, CBModState0) of
        {false, CBModState1} ->
            Ctxt = maps:put(callback_mod_state, CBModState1, Ctxt0),
            {false, Ctxt};
        {true, ChallengeData, CBModState1} ->
            Ctxt = maps:put(callback_mod_state, CBModState1, Ctxt0),
            {true, ChallengeData, Ctxt};
        {error, Reason, _} ->
            {error, Reason}
    catch
        throw:EReason ->
            {error, EReason}
    end;
challenge(_, _, #{method := _}) ->
    %% This might happen when you init and call challenge twice with a
    %% different Method. The first call sets the context 'method',
    %% the second call in principle should never happen. We allow IFF the value
    %% for Method matches the context 'method'.
    {error, invalid_method};
challenge(Method, DataIn, Ctxt0) ->
    try
        %% We check Method is one of the available methods and set it as the
        %% selected one for the authentication process.
        %% This can fail with an exception in case the requested method was not
        %% in the 'available_methods' set.
        Ctxt = maybe_set_method(Method, Ctxt0),
        challenge(Method, DataIn, Ctxt)
    catch
        throw:Reason ->
            {error, Reason}
    end.

-spec authenticate(
    Method :: binary(),
    Signature :: binary(),
    DataIn :: map(),
    Ctxt :: context()
) ->
    {ok, ReturnExtra :: map(), NewCtxt :: context()}
    | {error, Reason :: any()}.

authenticate(Method, Signature, DataIn, #{method := Method} = Ctxt0) ->
    try
        #{
            callback_mod := CBMod,
            callback_mod_state := CBModState0
        } = Ctxt0,

        %% The AE auth fence applies to every method: a node whose security
        %% view is stale or isolated refuses all new authentication, except on
        %% a listener that has the fence off.
        case
            security_fence(
                maps:get(listener, Ctxt0, undefined),
                maps:get(realm_uri, Ctxt0)
            )
        of
            ok ->
                case
                    CBMod:authenticate(Signature, DataIn, Ctxt0, CBModState0)
                of
                    {ok, DataOut, CBModState1} ->
                        Ctxt = maps:put(callback_mod_state, CBModState1, Ctxt0),
                        case maps:get(decoy, Ctxt, false) of
                            true -> {error, authentication_failed};
                            false -> apply_authroles_cap(DataOut, Ctxt)
                        end;
                    {error, Reason, _} ->
                        {error, Reason}
                end;
            {error, _} = Error ->
                Error
        end
    catch
        throw:EReason ->
            {error, EReason}
    end;
authenticate(_, _, _, #{method := _}) ->
    %% This might happen when you init and call challenge and authenticate with
    %% different Method values (or called authenticate twice).
    {error, invalid_method};
authenticate(Method, Signature, DataIn, Ctxt) ->
    try
        %% No context 'method' defined yet as challenge was never called (not
        %% every method operates with challenge-response) so we try to set it.
        authenticate(
            Method, Signature, DataIn, maybe_set_method(Method, Ctxt)
        )
    catch
        throw:Reason ->
            {error, Reason}
    end.

-doc """
The authentication freshness fence. On a node whose view of the security
tables (users and grants) is staler than `db.oplog.aae.fence.max_lag` — a
lagging or partitioned node — every new authentication is refused, whatever the
method: such a node must not authenticate against a view that may predate a
credential or permission change made elsewhere.

Admits everything unless anti-entropy is enabled (`db.oplog.aae`): with it off,
local writes are synchronous and there is no cross-node staleness window. It
also admits on a node with clustering disabled (`bondy_cluster:enabled/0`),
which has no peer for its view to lag behind.

On a clustered node the freshness signal records completed anti-entropy rounds
with a peer and nothing else (`bondy_oplog_sync_session`). The fence applies
the `db.oplog.aae.fence.on_isolation` policy to it here:

- `refuse` admits while the view is fresh;
- `proceed` admits while the view is fresh, and also while this node is
  connected to no peer;
- `quorum` admits while the view is fresh and this node is connected to a
  strict majority of the expected membership, itself included.

It refuses under every policy while the catalogue has not provisioned the
security tables. `proofs/quint/specs/AuthFence.qnt` models `refuse` and
`proceed`; `quorum` is not modelled.
""".
-spec security_fence() -> ok | {error, temporarily_unavailable}.

security_fence() ->
    case fence_freshness() of
        disabled ->
            ok;
        {stale, []} ->
            {error, temporarily_unavailable};
        Freshness ->
            case bondy_cluster:enabled() of
                false ->
                    ok;
                true ->
                    Connected = partisan:nodes(),
                    Admits =
                        case {fence_on_isolation(), Freshness} of
                            {refuse, ok} ->
                                true;
                            {refuse, {stale, [_ | _]}} ->
                                false;
                            {proceed, ok} ->
                                true;
                            {proceed, {stale, [_ | _]}} ->
                                Connected =:= [];
                            {quorum, ok} ->
                                %% A strict majority of the expected
                                %% membership, this node included, counting
                                %% only members among the connected nodes. A
                                %% membership this node cannot read is not a
                                %% majority.
                                case
                                    bondy_oplog_instance:reclamation_members()
                                of
                                    {ok, Others} ->
                                        Reached = [
                                            N
                                         || N <- Others,
                                            lists:member(N, Connected)
                                        ],
                                        (length(Reached) + 1) * 2 >
                                            length(Others) + 1;
                                    {error, _} ->
                                        false
                                end;
                            {quorum, {stale, [_ | _]}} ->
                                false
                        end,
                    case Admits of
                        true -> ok;
                        false -> {error, temporarily_unavailable}
                    end
            end
    end.

-doc """
The fence as it applies to an authentication into realm `RealmUri` that
arrived on `Listener`.

The listener's setting (`listener_fence/1`) is a gate in front of the node's
policy:

- `off`: admits, and the policy is not consulted;
- `master_realm`: admits an authentication into the master realm, and
  answers as `security_fence/0` for any other realm;
- `on`: answers as `security_fence/0`.

`undefined`, a binary, and a name that is not a listener of this node answer
as `security_fence/0`, so a caller that names no listener is fenced.
""".
-spec security_fence(
    Listener :: atom() | binary() | undefined, RealmUri :: uri()
) -> ok | {error, temporarily_unavailable}.

security_fence(undefined, _RealmUri) ->
    security_fence();
security_fence(Listener, _RealmUri) when is_binary(Listener) ->
    security_fence();
security_fence(Listener, RealmUri) when is_atom(Listener) ->
    case listener_fence(Listener) of
        {ok, off} ->
            ok;
        {ok, master_realm} when RealmUri =:= ?MASTER_REALM_URI ->
            ok;
        {ok, Mode} when Mode =:= on; Mode =:= master_realm ->
            security_fence();
        {error, not_found} ->
            security_fence()
    end.

-doc """
Whether the fence refuses now on some enabled listener that it applies to.
`false` on a node whose every enabled listener has the fence off.
""".
-spec fenced_listeners_refuse() -> boolean().

fenced_listeners_refuse() ->
    Fenced = lists:any(
        fun(Name) -> listener_fence(Name) =/= {ok, off} end,
        [
            N
         || #{name := N, enabled := true} <-
                bondy_listener_manager:listeners()
        ]
    ),
    Fenced andalso security_fence() =/= ok.

-doc """
How the fence applies on listener `Name`: a value set at runtime with
`set_listener_fence/2`, or else the listener's configured one
(`bondy_listener_config`).
""".
-spec listener_fence(Name :: atom()) ->
    {ok, on | off | master_realm} | {error, not_found}.

listener_fence(Name) when is_atom(Name) ->
    case bondy_listener_manager:listener(Name) of
        {ok, #{auth_fence := Configured}} ->
            {ok, maps:get(Name, listener_fence_overrides(), Configured)};
        {error, not_found} ->
            {error, not_found}
    end.

-doc """
Turns the fence `on` or `off` on listener `Name` of this node. `default`
returns the listener to its configured setting. The next authentication on the
listener reads the change.

The change is local to this node and is not written to `bondy.conf`, so a
restart returns the listener to its configured setting.
""".
-spec set_listener_fence(Name :: atom(), on | off | default) ->
    ok | {error, not_found}.

set_listener_fence(Name, Mode) when
    is_atom(Name), (Mode =:= on orelse Mode =:= off orelse Mode =:= default)
->
    case bondy_listener_manager:listener(Name) of
        {ok, _} ->
            %% One key holds every listener's value, so the read and the write
            %% run under a node-local lock: two concurrent calls for different
            %% listeners both take effect.
            global:trans(
                {{?MODULE, auth_fence_listeners}, self()},
                fun() ->
                    All = listener_fence_overrides(),
                    application:set_env(
                        bondy_router,
                        auth_fence_listeners,
                        case Mode of
                            default -> maps:remove(Name, All);
                            on -> All#{Name => on};
                            off -> All#{Name => off}
                        end
                    )
                end,
                [node()]
            );
        {error, not_found} ->
            {error, not_found}
    end.

-doc """
The isolation policy the fence applies on this node
(`db.oplog.aae.fence.on_isolation`).
""".
-spec fence_on_isolation() -> refuse | proceed | quorum.

fence_on_isolation() ->
    application:get_env(bondy_router, auth_fence_on_isolation, refuse).

-doc """
Sets the isolation policy on this node. The next authentication reads it.

The change is local to this node and is not written to `bondy.conf`, so a
restart returns the node to the configured value.
""".
-spec set_fence_on_isolation(refuse | proceed | quorum) -> ok.

set_fence_on_isolation(Policy) when
    Policy =:= refuse; Policy =:= proceed; Policy =:= quorum
->
    application:set_env(bondy_router, auth_fence_on_isolation, Policy).

-doc "As `fence_freshness/1`, at `db.oplog.aae.fence.max_lag`.".
-spec fence_freshness() -> disabled | ok | {stale, [atom()]}.

fence_freshness() ->
    fence_freshness(auth_max_lag()).

-doc """
Evaluates the authentication freshness fence against `MaxLag` milliseconds.

Returns `disabled` when anti-entropy is off, `ok` when every primary shard of
the user, user-grant and group-grant tables completed an anti-entropy round
within `MaxLag`, and `{stale, Namespaces}` otherwise. `Namespaces` is empty
when the catalogue has not provisioned those tables. Authentication is refused
while this returns `{stale, _}` at `db.oplog.aae.fence.max_lag`.
""".
-spec fence_freshness(MaxLag :: non_neg_integer() | infinity) ->
    disabled | ok | {stale, [atom()]}.

fence_freshness(MaxLag) ->
    case aae_enabled() of
        false ->
            disabled;
        true ->
            case fence_tables() of
                [] -> {stale, []};
                Tables -> bondy_db:ensure_fresh(Tables, MaxLag)
            end
    end.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% The security tables the fence checks for freshness. Fails closed (empty list
%% → refuse) if the catalogue has not provisioned them.
fence_tables() ->
    lists:filtermap(
        fun(Tab) ->
            case bondy_namespace_catalog:table(Tab) of
                undefined -> false;
                Table -> {true, Table}
            end
        end,
        [
            ?BONDY_DB_USER_TAB,
            ?BONDY_DB_USER_GRANT_TAB,
            ?BONDY_DB_GROUP_GRANT_TAB
        ]
    ).

%% @private
auth_max_lag() ->
    application:get_env(bondy_router, auth_max_lag, ?AUTH_MAX_LAG).

%% @private
%% The values `set_listener_fence/2` holds, by listener name.
listener_fence_overrides() ->
    application:get_env(bondy_router, auth_fence_listeners, #{}).

%% @private
aae_enabled() ->
    application:get_env(bondy_oplog, aae_enabled, false) =:= true.

-doc """
Returns the requested role `Role` if user `User` is a member of that role,
otherwise throws a `{no_such_groups, [Name]}` exception. In case the requested
role is the atom `undefined` it returns the first group in the user's groups or
undefined if the user is not a member of any group.
""".
-spec valid_roles(
    Role :: binary() | [binary()] | undefined,
    User :: bondy_rbac_user:t()
) ->
    {Role :: binary() | undefined, Roles :: [binary()]}.

valid_roles(_, undefined) ->
    {undefined, []};
valid_roles([], _) ->
    {undefined, []};
valid_roles(undefined, User) ->
    valid_roles(all, User);
valid_roles(_, #{username := anonymous}) ->
    %% If anonymous (user) the only valid role (group) is anonymous
    %% so we drop the requested ones.
    %% We turn it to binary even though the group internally (in the db) is
    %% called 'anonymous', but the bondy_rbac_group accepts both for lookups.
    {<<"anonymous">>, [<<"anonymous">>]};
valid_roles(<<"default">>, User) ->
    %% Clients might send "default" as opposed to NULL as WAMP does
    %% not actually support NULL.
    valid_roles(all, User);
valid_roles(<<"all">>, User) ->
    valid_roles(all, User);
valid_roles(all, User) ->
    {undefined, bondy_rbac_user:groups(User)};
valid_roles(Role, User) when is_binary(Role) ->
    All = bondy_rbac_user:groups(User),
    case lists:member(Role, All) of
        true ->
            %% The session is restricted to the specific role
            {Role, [Role]};
        false ->
            throw({no_such_groups, [Role]})
    end;
valid_roles(Roles, User) when is_list(Roles) ->
    RolesSet = sets:from_list(Roles),
    AllSet = sets:from_list(bondy_rbac_user:groups(User)),

    case sets:is_subset(RolesSet, AllSet) of
        true ->
            {undefined, Roles};
        false ->
            Unknown = sets:to_list(sets:subtract(RolesSet, AllSet)),
            throw({no_such_groups, Unknown})
    end.

%% @private
casefold(anonymous) ->
    anonymous;
casefold(Bin) when is_binary(Bin) ->
    string:casefold(Bin).

%% @private
callback_mod(Method) ->
    callback_mod(Method, fun(X) -> X end).

callback_mod(Method, Fun) when is_function(Fun, 1) ->
    case maps:get(Method, ?BONDY_AUTHMETHODS_INFO, undefined) of
        undefined ->
            throw(invalid_method);
        #{callback_mod := undefined} ->
            throw(unsupported_method);
        #{callback_mod := Mod} ->
            Fun(Mod)
    end.

%% @private
compute_methods(Realm, Ctxt) ->
    RealmAllowed = bondy_realm:authmethods(Realm),

    case bondy_realm:is_security_enabled(Realm) of
        true ->
            Admitted = admitted_methods(Ctxt, RealmAllowed),
            {Admitted, [M || M <- Admitted, has_wamp_auth(M)]};
        false ->
            {RealmAllowed, RealmAllowed}
    end.

%% @private
admitted_methods(#{user_id := UserId} = Ctxt, RealmAllowed) ->
    #{
        realm_uri := RealmUri,
        source_ip := IPAddress
    } = Ctxt,

    R1 = leap_relation:relation({{var, method}}, [{X} || X <- RealmAllowed]),

    %% The allowed methods for this AuthID when connecting from IPAddress,
    %% we keep the order as the sources are already sorted from most specific
    %% to most general
    Sources = bondy_rbac_source:match(RealmUri, UserId, IPAddress),
    {_, UserAllowed} = lists:foldl(
        fun(Source, {N, Acc}) ->
            {N + 1, [{N, bondy_rbac_source:authmethod(Source)} | Acc]}
        end,
        {1, []},
        Sources
    ),
    R2 = leap_relation:relation({{var, order}, {var, method}}, UserAllowed),

    %% We compute the join of the two relations and we filter to return
    %% only those methods that are satisfied by the user record based on the
    %% method requirements
    Allowed = leap_relation:tuples(
        leap_relation:project(
            leap_relation:join(R1, R2, #{}),
            [{var, order}, {var, method}]
        )
    ),

    Filter = fun
        ({_, ?WAMP_ANON_AUTH = Method}) ->
            %% Anonymous is gated by the security.allow_anonymous_user policy
            %% (off | local | on); `local` (the default) permits it only from a
            %% loopback source.
            bondy_rbac:anonymous_allowed(source_ip(Ctxt)) andalso
                matches_requirements(Method, Ctxt);
        ({_Order, Method}) ->
            not has_wamp_auth(Method) orelse
                matches_requirements(Method, Ctxt)
    end,

    Available = lists:usort(lists:filtermap(Filter, Allowed)),

    [Method || {_, Method} <- Available].

%% @private
credential_method(?OIDCRP_AUTH) -> ?OIDCRP_AUTH;
credential_method(?OAUTH2_AUTH) -> ?OAUTH2_AUTH;
credential_method(Authmethod) when is_binary(Authmethod) -> ?WAMP_TICKET_AUTH.

%% @private
admits_credential(?OIDCRP_AUTH = Method, Ctxt) ->
    admits(Method, Ctxt) orelse
        (admits(?WAMP_COOKIE_AUTH, Ctxt) andalso legacy_cookie(Ctxt));
admits_credential(Method, Ctxt) ->
    admits(Method, Ctxt).

%% @private
legacy_cookie(#{realm_uri := RealmUri}) ->
    case ets:insert_new(?LEGACY_COOKIE_TAB, {RealmUri}) of
        true ->
            ?LOG_WARNING(#{
                description =>
                    "The realm admitted an OIDC credential through the "
                    "'cookie' method, which is deprecated for this use. "
                    "Add 'oidcrp' to the realm's authmethods and a source "
                    "for it.",
                realm_uri => RealmUri
            });
        false ->
            ok
    end,
    true.

%% @private
%% `tls` and `oidcrp` name how a user may authenticate outside a WAMP HELLO, so
%% they have no callback module, no requirements on the user record, and are
%% never offered to a session.
has_wamp_auth(Method) ->
    case maps:get(Method, ?BONDY_AUTHMETHODS_INFO) of
        #{callback_mod := undefined} -> false;
        #{callback_mod := _} -> true
    end.

%% @private
matches_requirements(Method, #{user_id := UserId, user := User}) ->
    %% `undefined` is an identity the ticket claims carry and Bondy holds no
    %% record for, so a requirement on the record is unmet.
    Password =
        case User of
            undefined -> undefined;
            _ -> bondy_rbac_user:password(User)
        end,

    Requirements = maps:to_list((callback_mod(Method)):requirements()),

    lists:all(
        fun
            Match({identification, false}) ->
                %% The special case. If the client provided an auth_id /=
                %% anonymous then the anonymous method is not allowed.
                UserId == anonymous;
            Match({identification, true}) ->
                UserId =/= anonymous;
            Match({authorized_keys, true}) ->
                User =/= undefined andalso
                    bondy_rbac_user:has_authorized_keys(User);
            Match({password, true}) ->
                Password =/= undefined;
            Match({password, {true, #{protocols := Ps}}}) ->
                Password =/= undefined andalso
                    lists:member(bondy_password:protocol(Password), Ps);
            Match({any, Any}) ->
                lists:any(Match, maps:to_list(Any));
            Match({all, All}) ->
                lists:any(Match, maps:to_list(All));
            Match({_, false}) ->
                true
        end,
        Requirements
    ).

%% @private
decoy_bytes(Secret, Label, Len) when Len =< 64 ->
    binary:part(crypto:mac(hmac, sha512, Secret, Label), 0, Len).

%% @private
get_user(_, _, undefined) ->
    undefined;
get_user(RealmUri, SSORealmUri, UsernameOrAlias0) ->
    UsernameOrAlias = casefold(UsernameOrAlias0),

    %% Resolution lives in bondy_rbac_user so that credential verification
    %% outside a handshake (`bondy_http_verify_handler`) resolves a name to a
    %% user exactly the way this path does. Two things differ downstream of it:
    %% callers here expect a throw, and `no_such_user` is fatal on this path but
    %% tolerated by both the handler and `init_from_claims/8` below when the
    %% identity is externally managed.
    case bondy_rbac_user:lookup(RealmUri, SSORealmUri, UsernameOrAlias) of
        {ok, User} ->
            User;
        {error, user_disabled} ->
            throw(user_disabled);
        {error, not_found} ->
            throw({no_such_user, UsernameOrAlias})
    end.

%% @private
init_from_claims(
    SessionId,
    Realm,
    RealmUri,
    SSORealmUri,
    Username,
    Roles,
    SourceIP,
    Opts
) ->
    User =
        try
            get_user(RealmUri, SSORealmUri, Username)
        catch
            throw:{no_such_user, _} -> undefined
        end,

    %% A stored user is named by its casefolded username, the key of its named
    %% sources; the claims carry the IdP's spelling. Evidence:
    %% `named_source_matches_an_authid_in_any_case`, admin listener suite.
    {UserId, Role, ValidRoles} =
        case User of
            undefined ->
                {Username, undefined, Roles};
            _ ->
                {UserRole, UserRoles} = valid_roles(Roles, User),
                {bondy_rbac_user:username(User), UserRole, UserRoles}
        end,

    Ctxt = #{
        provider => ?BONDY_AUTH_PROVIDER,
        session_id => SessionId,
        realm_uri => RealmUri,
        sso_realm_uri => SSORealmUri,
        user_id => UserId,
        user => User,
        role => Role,
        roles => ValidRoles,
        source_ip => SourceIP,
        host => maps:get(host, Opts, undefined),
        listener => maps:get(listener, Opts, undefined)
    },
    {Admitted, Available} = compute_methods(Realm, Ctxt),
    {ok, Ctxt#{admitted_methods => Admitted, available_methods => Available}}.

%% @private
init_from_user(
    SessionId,
    Realm,
    RealmUri,
    SSORealmUri,
    Username0,
    Roles0,
    SourceIP,
    Opts
) ->
    %% Username0 can be an alias, undefined or anonymous
    User = get_user(RealmUri, SSORealmUri, Username0),
    Username = bondy_rbac_user:username(User),
    {Role, Roles} = valid_roles(Roles0, User),

    Ctxt = #{
        provider => ?BONDY_AUTH_PROVIDER,
        session_id => SessionId,
        realm_uri => RealmUri,
        sso_realm_uri => SSORealmUri,
        user_id => Username,
        user => User,
        role => Role,
        roles => Roles,
        source_ip => SourceIP,
        host => maps:get(host, Opts, undefined),
        listener => maps:get(listener, Opts, undefined)
    },
    {Admitted, Available} = compute_methods(Realm, Ctxt),
    {ok, Ctxt#{admitted_methods => Admitted, available_methods => Available}}.

%% @private
maybe_set_method(Method, #{method := Method} = Ctxt) ->
    Ctxt;
maybe_set_method(_, #{method := _}) ->
    %% Method was already set and does not match the one requested
    throw(invalid_method);
maybe_set_method(Method, Ctxt) ->
    Allowed = [Method] =:= available_methods([Method], Ctxt),

    Mod = callback_mod(
        Method,
        fun
            (Mod) when Allowed -> Mod;
            (_Mod) -> throw(method_not_allowed)
        end
    ),

    case Mod:init(Ctxt) of
        {ok, CBState} ->
            Ctxt#{
                provider => ?BONDY_AUTH_PROVIDER,
                method => Method,
                callback_mod => Mod,
                callback_mod_state => CBState
            };
        {error, Reason} ->
            throw(Reason)
    end.

%% @private
%% MCP-D31 delegation: a method whose credential carries a role
%% restriction (today `bondy_auth_ticket`, via `authroles_cap` in its
%% result) has the restriction applied HERE — the one seam both the WAMP
%% session open and the MCP edge read their roles from — so the bearer
%% may narrow the roles it requested at establishment but never widen
%% past the credential. An empty intersection refuses the authentication
%% rather than falling back to anything wider. A context whose `roles`
%% is not a list (a security-disabled realm) is passed through: nothing
%% authorizes there, so there is nothing to cap. Falsifier:
%% `bondy_auth_ticket_SUITE:restricted_ticket_caps_session_roles`.
apply_authroles_cap(DataOut0, Ctxt0) ->
    case maps:take(authroles_cap, DataOut0) of
        error ->
            {ok, DataOut0, Ctxt0};
        {Cap, DataOut} when is_list(Cap) ->
            case maps:get(roles, Ctxt0) of
                Roles0 when is_list(Roles0) ->
                    case [R || R <- Roles0, lists:member(R, Cap)] of
                        [] ->
                            {error, no_authorized_role};
                        Roles ->
                            Role =
                                case
                                    lists:member(maps:get(role, Ctxt0), Roles)
                                of
                                    true -> maps:get(role, Ctxt0);
                                    false -> hd(Roles)
                                end,
                            Ctxt = Ctxt0#{role => Role, roles => Roles},
                            {ok, DataOut, Ctxt}
                    end;
                _ ->
                    {ok, DataOut, Ctxt0}
            end
    end.
