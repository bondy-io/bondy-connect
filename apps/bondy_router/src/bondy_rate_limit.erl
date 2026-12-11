%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_rate_limit).
-moduledoc """
Inbound rate-limiting policy: turns per-scope configuration into
token-bucket admission decisions over `bondy_rate_limiter`.

Budgets exist at up to three SCOPES, composed as a chain:

- **node** — `[security, rate_limit]` (`security.rate_limit.*` in
  `bondy.conf`): per-source-IP / per-session buckets shared by every
  listener and realm on the node. OFF by default.
- **listener** — `[ListenerName, rate_limit]`
  (`listeners.$name.rate_limit.*`): the same classes, budgeted per
  listener. A class block's presence enables it (per-listener keys are
  default-free); `enabled = false` inside the block parks it.
- **realm** — the realm's own `rate_limit` property (managed through the
  realm admin APIs / `security_config.json`; not `bondy.conf`). A check reads
  it from the node's view of realm budgets, filled from the realm store on a
  miss. `bondy_aae_reactor` drops a realm from the view when a change to it
  reaches the node, locally or from a peer, so a changed realm budget applies
  once the node has applied the change
  (`bondy_rate_limit_SUITE:changed_realm_budget_applies_to_a_live_caller`).
  Node and listener budgets are read from configuration on every check.

A request is admitted iff EVERY configured scope in its dimensions
admits it, consumed node → listener → realm; the first refusal answers,
and tokens consumed in outer scopes are NOT refunded on an inner refusal
(hierarchical-limiter norm; the unfairness only appears while already
refusing). Composition is therefore monotone — configuration can only
narrow — which is what preserves the node-wide shared budgets (e.g. the
per-IP `auth` credential-guessing bound) whatever else is configured.
Scopes are INDEPENDENTLY enabled: a listener budget works with the node
scope off (falsifier:
`bondy_rate_limit_test:scopes_are_independently_enabled`).

Each class (`handshake`, `auth`, `connection`, `http`, `message`) has
its own buckets keyed by the caller-supplied dimension (a source IP, or
a session id for `message`). `http` is per-source-IP HTTP request
admission — the API Gateway and admin API resources (via the
`bondy_http_admission` middleware) and the MCP endpoints; requests, not
connections, so it is a separate class from `connection`. `rate` is in
tokens per second, at every scope and in the bucket alike.

The node scope's reader requires the `[security, rate_limit]` config
value to be a MAP — the shape `schema/bondy.schema`'s
`bondy_router.security.rate_limit` translation builds. A budget at any scope
states its `rate` and `capacity`; this module holds no default numbers. The
schema renders every node class with its defaults
(`bondy_conf_schema_SUITE:the_node_switch_renders_every_class_at_its_default`),
so a node class with no block in the map has no budget.

The limiter fails open when its table is missing, so that degrades to "no
limit", never to a wedged inbound path. Malformed configuration does not fail
open: it raises, on a shared check and at session open alike. Three kinds of
exception leave this module: one from a caller's `KeyFun` (`throttle_with/3`);
`badarg` from limits the token bucket rejects
(`bondy_rate_limit_test:schema_bounds_are_the_bucket_bounds`,
`bondy_rate_limit_test:invalid_session_limits_raise`); and a clause error
from an `enabled` switch other than `true`, `on`, `false` or `off`, a node
class block that is not a map, or a listener or listener class block that is
not a map, a proplist or absent
(`bondy_rate_limit_test:a_malformed_switch_or_block_raises`). `bondy.conf` and
the realm validator refuse all of these.
""".

-type class() :: handshake | auth | connection | http | message.

-doc """
`realm_total` is the realm scope's `total` budget, the tenant quota: one
bucket per realm and class on each node, shared by the realm's callers. It has
its own scope value so bucket keys and the denial metric tell a caller over
its own budget (`realm`) from an exhausted quota (`realm_total`). It is
consumed after the realm's per-caller budget, so a caller over its own cap
does not drain the shared quota.
""".
-type scope() :: node | listener | realm | realm_total.
%% The dimensions a seat knows: the listener the request arrived on and,
%% where the request addresses one, the realm. Absent dimensions simply
%% exclude their scope from the chain.
-type dims() :: #{listener => atom(), realm => binary()}.

-export_type([class/0]).
-export_type([scope/0]).
-export_type([dims/0]).

-export([init/0]).
-export([throttle/3]).
-export([throttle_with/3]).
-export([new_session_limiter/1]).
-export([allow_session/1]).
-export([forget_realm_budgets/0]).
-export([forget_realm_budgets/1]).

-ifdef(TEST).
-export([do_throttle/3]).
-export([expire_session_limiter/1]).
-export([session_scopes/1]).
-export([remembered_realms/0]).
-export([realm_budgets_ticket/0]).
-export([remember_realm_budgets/3]).
-endif.

%% How often a session re-reads its `message` budgets, in milliseconds.
-define(SESSION_REFRESH_MS, 5000).
%% The node's view of realm budgets: `{CasefoldedUri, RateLimit}` per known
%% realm, and one `{?GENERATION, N}` row that every forget advances.
-define(REALM_BUDGETS, bondy_rate_limit_realm_budgets).
-define(GENERATION, '$generation').

%% A session's `message` limiter: one entry per scope that configures
%% `message`, none when no scope does. A private entry keeps the limits its
%% bucket was made with, so a refresh keeps the bucket when they are unchanged.
%% The realm `total` budget is the realm's SHARED bucket, so its entry holds
%% the shared bucket key and limits (consulted through `bondy_rate_limiter`)
%% instead of a bucket.
-record(session_limiter, {
    dims :: dims(),
    %% Monotonic millisecond after which the next check re-reads the budgets.
    refresh_at :: integer(),
    chain :: [session_entry()]
}).

-type session_entry() ::
    {node | listener | realm, Opts :: map(), bondy_regulator_rate_limit:t()}
    | {realm_total, Key :: term(), Opts :: map()}.

-opaque session_limiter() :: #session_limiter{}.

-export_type([session_limiter/0]).

%% =============================================================================
%% API
%% =============================================================================

-doc """
Creates the table that holds the node's view of realm budgets. The router
calls it once at start, before any listener opens; a check that names a realm
fails with `badarg` without the table.
""".
-spec init() -> ok.

init() ->
    {ok, ?REALM_BUDGETS} = bondy_connect_table_manager:get_or_create(
        ?REALM_BUDGETS,
        [
            named_table,
            public,
            set,
            {read_concurrency, true},
            {write_concurrency, true}
        ]
    ),
    _ = ets:insert_new(?REALM_BUDGETS, {?GENERATION, 0}),
    ok.

-doc """
Drops the realm identified by the casefolded `Uri` from the node's view of
realm budgets, so the next check that names it reads them from the realm
store. `bondy_aae_reactor` calls it when a change to the realm reaches the
node.
""".
-spec forget_realm_budgets(Uri :: binary()) -> ok.

forget_realm_budgets(Uri) when is_binary(Uri) ->
    _ = ets:update_counter(?REALM_BUDGETS, ?GENERATION, 1),
    true = ets:delete(?REALM_BUDGETS, Uri),
    ok.

-doc """
Drops every realm from the node's view of realm budgets. `bondy_aae_reactor`
calls it when a snapshot install replaces the realm table, and when it
subscribes to the realm table's changes.
""".
-spec forget_realm_budgets() -> ok.

forget_realm_budgets() ->
    _ = ets:update_counter(?REALM_BUDGETS, ?GENERATION, 1),
    _ = ets:select_delete(?REALM_BUDGETS, [
        {{'$1', '_'}, [{is_binary, '$1'}], [true]}
    ]),
    ok.

-doc """
Consume one token from every scope the dimensions name, node first.
Returns `ok` when every configured scope admits (or none is configured)
and `throttled` on the first refusal. `Key` is a source IP (for
`handshake`/`auth`/`connection`/`http`) or a session identifier. Empty
`Dims` name the node scope alone.
""".
-spec throttle(Class :: class(), Key :: term(), Dims :: dims()) ->
    ok | throttled.

throttle(Class, Key, Dims) ->
    throttle_with(Class, fun() -> Key end, Dims).

-doc """
Like `throttle/3`, with the key computed by `KeyFun`. `KeyFun` runs only when
some scope the dimensions name configures `Class`, so a caller whose key is
costly to derive pays nothing while rate limiting is off
(`bondy_rate_limit_SUITE:http_throttle_resolves_the_source_ip_only_when_a_scope_is_on`).
An exception `KeyFun` raises reaches the caller.
""".
-spec throttle_with(
    Class :: class(), KeyFun :: fun(() -> term()), Dims :: dims()
) -> ok | throttled.

throttle_with(Class, KeyFun, Dims) ->
    case admit(Class, KeyFun, Dims) of
        ok -> ok;
        {throttled, _Scope} -> throttled
    end.

-doc """
Creates the CURRENT session's `message`-class limiter: one dedicated token
bucket per scope that configures `message`, and none when no scope does. Held
in the session's own state, with NO teardown to run: the private buckets have
no table row and go when that state goes.

The limiter re-reads the budgets at most every 5 seconds, on the first
`allow_session/1` after that time, so a changed budget reaches a live session
within one period plus the time to its next message. A scope whose limits are
unchanged keeps its bucket and the tokens in it. Between refreshes a check
reads no configuration. Fails with `badarg` on limits the token bucket
rejects, here and at a refresh.
""".
-spec new_session_limiter(Dims :: dims()) -> session_limiter().

new_session_limiter(Dims) ->
    build_session_limiter(Dims, [], now_ms()).

-doc """
Consumes one token from each bucket of a limiter created by
`new_session_limiter/1`, node scope first, stopping at the first refusal, and
returns the limiter to keep in place of the one given. A limiter with no
bucket admits everything. When the refresh time has passed, the limiter
re-reads the budgets before it consumes
(`bondy_rate_limit_test:a_live_session_follows_a_changed_budget`,
`bondy_rate_limit_test:a_refresh_with_unchanged_limits_keeps_the_tokens`).
""".
-spec allow_session(session_limiter()) ->
    {ok | throttled, session_limiter()}.

allow_session(#session_limiter{refresh_at = At, dims = Dims} = L0) ->
    Now = now_ms(),
    L =
        case Now >= At of
            true -> build_session_limiter(Dims, L0#session_limiter.chain, Now);
            false -> L0
        end,
    {consume_session(L#session_limiter.chain), L}.

%% =============================================================================
%% PRIVATE
%% =============================================================================

-ifdef(TEST).
%% @private
%% `admit/3` with a plain key, exported under TEST so the falsifiers can pin
%% WHICH scope refused (`{throttled, node | listener}` — the observable that
%% proves consumption order and no-refund).
-spec do_throttle(class(), term(), dims()) -> ok | {throttled, scope()}.

do_throttle(Class, Key, Dims) ->
    admit(Class, fun() -> Key end, Dims).

%% @private
%% Makes the limiter's next check re-read the budgets, so tests need not wait
%% out the refresh period.
expire_session_limiter(#session_limiter{} = L) ->
    L#session_limiter{refresh_at = now_ms()}.

%% @private
session_scopes(#session_limiter{chain = Chain}) ->
    [element(1, E) || E <- Chain].

%% @private
remembered_realms() ->
    ets:select(?REALM_BUDGETS, [{{'$1', '_'}, [{is_binary, '$1'}], ['$1']}]).
-endif.

%% @private
build_session_limiter(Dims, Old, Now) ->
    Chain = [
        session_entry(Scope, Opts, Dims, Old)
     || {Scope, Opts} <- scope_opts(message, Dims)
    ],
    #session_limiter{
        dims = Dims,
        refresh_at = Now + ?SESSION_REFRESH_MS,
        chain = Chain
    }.

%% @private
session_entry(realm_total, Opts, Dims, _Old) ->
    %% Shared, not private: the key and limits find the realm's bucket in
    %% `bondy_rate_limiter`, and new limits find a new one there.
    {realm_total, bucket_key(realm_total, message, undefined, Dims), Opts};
session_entry(Scope, Opts, _Dims, Old) ->
    case [E || {S, O, _} = E <- Old, S =:= Scope, O =:= Opts] of
        [Kept] ->
            Kept;
        [] ->
            %% Private to this session and held in its state. It has no table
            %% row, so a connection killed without running its teardown leaves
            %% nothing behind.
            {ok, T} = bondy_regulator_rate_limit:new(token_bucket, Opts),
            {Scope, Opts, T}
    end.

%% @private
consume_session([]) ->
    ok;
consume_session([{realm_total, Key, Opts} | Rest]) ->
    case bondy_rate_limiter:allow(Key, Opts) of
        true ->
            consume_session(Rest);
        false ->
            ok = count_denial(message, realm_total),
            throttled
    end;
consume_session([{Scope, _Opts, T} | Rest]) ->
    case bondy_regulator_rate_limit:allow(T) of
        true ->
            consume_session(Rest);
        false ->
            ok = count_denial(message, Scope),
            throttled
    end.

%% @private
now_ms() ->
    erlang:monotonic_time(millisecond).

%% @private
admit(Class, KeyFun, Dims) ->
    case scope_opts(Class, Dims) of
        [] -> ok;
        [_ | _] = Chain -> consume(Chain, Class, KeyFun(), Dims)
    end.

%% @private
consume([], _, _, _) ->
    ok;
consume([{Scope, Opts} | Rest], Class, Key, Dims) ->
    case bondy_rate_limiter:allow(bucket_key(Scope, Class, Key, Dims), Opts) of
        true ->
            consume(Rest, Class, Key, Dims);
        false ->
            %% The counter is the only signal: a log event per refusal would
            %% make a refused flood cost more than an admitted request
            %% (`bondy_rate_limit_SUITE:a_refusal_is_counted_not_logged`).
            ok = count_denial(Class, Scope),
            {throttled, Scope}
    end.

%% @private
%% The node bucket key keeps its pre-scopes shape so the change is
%% invisible to a node-only configuration. The realm `total` key drops
%% the caller `Key` — ONE bucket per realm+class, shared by every
%% caller (the tenant quota, per-node in v1).
bucket_key(node, Class, Key, _) ->
    {bondy_rate_limit, Class, Key};
bucket_key(listener, Class, Key, #{listener := Name}) ->
    {bondy_rate_limit, listener, Name, Class, Key};
bucket_key(realm, Class, Key, #{realm := Uri}) ->
    {bondy_rate_limit, realm, Uri, Class, Key};
bucket_key(realm_total, Class, _Key, #{realm := Uri}) ->
    {bondy_rate_limit, realm_total, Uri, Class}.

%% @private
%% The budgets in force that the dimensions name, in consumption order: node,
%% then listener, then realm per-caller, then realm total.
scope_opts(Class, Dims) ->
    Node = [{node, node_opts(Class)}],
    Listener =
        case Dims of
            #{listener := undefined} -> [];
            #{listener := Name} -> [{listener, listener_opts(Name, Class)}];
            #{} -> []
        end,
    Realm =
        case Dims of
            #{realm := undefined} -> [];
            #{realm := Uri} when is_binary(Uri) -> realm_scope_opts(Uri, Class);
            #{} -> []
        end,
    [
        {Scope, Opts}
     || {Scope, Opts} <- Node ++ Listener ++ Realm, Opts =/= disabled
    ].

%% @private
%% The realm's budgets for `Class`, from its `rate_limit` property —
%% up to two entries (`realm` = per_caller, `realm_total` = total), only
%% the configured, un-parked ones. Fails open like every other resolver:
%% an unknown realm, or a realm table not yet provisioned
%% (`bondy_realm_table_unavailable`), is "no realm budgets".
realm_scope_opts(Uri, Class) ->
    try realm_rate_limit(string:casefold(Uri)) of
        {ok, RateLimit} ->
            case realm_class_cfg(RateLimit, Class) of
                disabled ->
                    [];
                #{} = ClassCfg ->
                    realm_budget(realm, per_caller, ClassCfg) ++
                        realm_budget(realm_total, total, ClassCfg)
            end;
        {error, not_found} ->
            []
    catch
        error:bondy_realm_table_unavailable ->
            []
    end.

%% @private
%% Every API Gateway and MCP request names a realm, so its check reads the
%% node's view of realm budgets, and the realm store only on a miss
%% (`bondy_rate_limit_SUITE:a_realm_check_reads_the_store_once_per_change`).
%% Only realms that exist are remembered, keyed by their casefolded URI, so
%% requests naming other URIs add nothing
%% (`bondy_rate_limit_SUITE:only_known_realms_are_remembered`).
realm_rate_limit(Key) ->
    case ets:lookup(?REALM_BUDGETS, Key) of
        [{Key, RateLimit}] ->
            {ok, RateLimit};
        [] ->
            Ticket = realm_budgets_ticket(),
            case bondy_realm:lookup_rate_limit(Key) of
                {ok, RateLimit} = Found ->
                    ok = remember_realm_budgets(Key, RateLimit, Ticket),
                    Found;
                {error, not_found} = NotFound ->
                    NotFound
            end
    end.

%% @private
%% The generation, taken before the realm store is read.
realm_budgets_ticket() ->
    ets:lookup_element(?REALM_BUDGETS, ?GENERATION, 2).

%% @private
%% A forget that ran since `Ticket` was taken may have dropped what this read
%% stored, so the row is removed again; the next check reads the realm store
%% (`bondy_rate_limit_SUITE:a_fill_that_races_a_change_is_discarded`). The
%% same protocol as `bondy_oplog_cache_ets:fill/5`.
remember_realm_budgets(Key, RateLimit, Ticket) ->
    Row = {Key, RateLimit},
    true = ets:insert(?REALM_BUDGETS, Row),
    case realm_budgets_ticket() of
        Ticket ->
            ok;
        _ ->
            true = ets:delete_object(?REALM_BUDGETS, Row),
            ok
    end.

%% @private
realm_class_cfg(#{} = RateLimit, Class) ->
    in_force(maps:get(Class, RateLimit, undefined));
realm_class_cfg(undefined, _) ->
    disabled.

%% @private
realm_budget(Scope, Kind, ClassCfg) ->
    case maps:get(Kind, ClassCfg, undefined) of
        #{} = Budget -> [{Scope, bucket_opts(Budget)}];
        undefined -> []
    end.

%% @private
%% The throttling verdict must never depend on the metrics subsystem
%% being up. `inc/3` raises `unknown_metric` before `bondy_prometheus` declares
%% the counter, and `badarg` without the prometheus tables.
count_denial(Class, Scope) ->
    _ =
        try
            prometheus_counter:inc(
                bondy_rate_limited_total, [Class, Scope], 1
            )
        catch
            error:{unknown_metric, _, _} -> ok;
            error:badarg -> ok
        end,
    ok.

%% @private
%% Resolve the NODE-scope token-bucket opts for `Class`, or `disabled`.
%% Reads the whole `[security, rate_limit]` map once (a 2-level get,
%% never traversing into a non-container) and extracts in-memory.
node_opts(Class) ->
    case bondy_config:get([security, rate_limit], undefined) of
        undefined ->
            disabled;
        #{Class := #{} = ClassCfg} = Cfg ->
            case node_enabled(Class, ClassCfg, Cfg) of
                true -> bucket_opts(ClassCfg);
                false -> disabled
            end;
        #{} = Cfg when not is_map_key(Class, Cfg) ->
            disabled
    end.

%% @private
%% Resolve the LISTENER-scope opts for `Class`, or `disabled`. The
%% listener block is default-free per the listener configuration rules,
%% so a class block's PRESENCE enables it; `enabled => false` inside the
%% block parks it without deleting the numbers.
listener_opts(Name, Class) ->
    %% The published block can be a MAP (an inventory supplied through
    %% app env / `sys.config`) or a nested PROPLIST (the listener splat's
    %% shape for `bondy.conf`-declared blocks). Normalize before
    %% reading, or conf-file budgets would be a silent no-op.
    case as_map(bondy_config:get([Name, rate_limit], undefined)) of
        undefined ->
            disabled;
        #{} = Cfg ->
            %% `key_value:to_map/1` is SHALLOW, so the class sub-block
            %% needs its own conversion.
            case in_force(as_map(maps:get(Class, Cfg, undefined))) of
                disabled -> disabled;
                #{} = ClassCfg -> bucket_opts(ClassCfg)
            end
    end.

%% @private
%% The listener and realm rule for a class block: present means in force,
%% unless it says `enabled => false`, which parks it.
in_force(#{} = ClassCfg) ->
    case on(maps:get(enabled, ClassCfg, true)) of
        true -> ClassCfg;
        false -> disabled
    end;
in_force(undefined) ->
    disabled.

%% @private
as_map(#{} = M) -> M;
as_map(L) when is_list(L) -> key_value:to_map(L);
as_map(undefined) -> undefined.

%% @private
%% A block missing a number gives the bucket a map it refuses with `badarg`
%% (`bondy_rate_limit_test:a_budget_without_its_numbers_raises`).
bucket_opts(ClassCfg) ->
    maps:with([rate, capacity], ClassCfg).

%% @private
%% The node feature-wide flag must be on; `message` additionally has its
%% own opt-in flag (it is on the hot per-message path).
node_enabled(message, ClassCfg, Cfg) ->
    on(maps:get(enabled, Cfg, false)) andalso
        on(maps:get(enabled, ClassCfg, false));
node_enabled(_, _, Cfg) ->
    on(maps:get(enabled, Cfg, false)).

%% @private
on(true) -> true;
on(on) -> true;
on(false) -> false;
on(off) -> false.
