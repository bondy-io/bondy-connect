%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_registry_meta).
-moduledoc """
The distributed helper behind the **WAMP Meta API** registration/subscription
introspection procedures (`wamp.*.list|match|lookup|get|count_*` and their
paginated `bondy.*` counterparts) — the read side of the registry, as opposed
to the routing side (`bondy_registry`).

This is deliberately WAMP-meta-specific, not a general API: its values
are `wamp_meta` external maps (`bondy_registry_entry:to_external/2`), produced
on the node that owns the entry so full records never cross the wire.

Under RIB routing a node holds full entries only for its LOCAL
registrations/subscriptions; remote ones exist here only as RIB summaries. So
"list/match the entries of a realm" cannot be answered from one node — it is a
distributed query. This module runs that query:

- **`list/3` / `match/4`** — sequential **node-at-a-time** keyset pagination.
  The coordinator walks a stable-sorted node set — the local node plus only the
  nodes the RIB says hold a matching entry (realm-scoped for `list`, uri-scoped
  for `match`), so it never contacts a peer that could only answer empty —
  filling each page from one node's local registry before moving to the next;
  the opaque `bondy_pagination` cursor carries the remaining node list and the
  intra-node keyset position (the last `EntryId`). Best-effort AP: the local
  node's entries are visible at once, a peer's once its RIB stubs converge; a
  node unreachable at page time contributes nothing; membership drift between
  pages skips/omits rather than failing.

  These are **streaming enumerations**, so partiality is silent BY DESIGN: an
  unreachable node's entries are dropped and the page still reports
  `has_more => false` when the walk ends. This is deliberate and differs from
  `get/3` (below), which is a *definitive point query* and so distinguishes
  `not_found` from `unavailable`. A "here is a page" answer is understood as
  best-effort; a "the entry does not exist" answer must not lie.

- **`best_match/3`** — the registration a `CALL` would reach: the best-ranked
  group from the local entries and the RIB stubs, then that group's oldest
  entry, read locally or from the one node whose stub summary is earliest.

- **`page/4`** — the walk for a `t:scope/0`. The `{members, _}` and
  `{members_of, _}` scopes walk the same entries with a different projection.
  Each value is the `{node, session_id}` of a callee or subscriber, not the
  entry itself. `page/4` backs `bondy.registration.callee.list`,
  `bondy.registration.list_callees` and `bondy.subscription.list_subscribers`.

- **`count/3`** — answered from RIB summaries alone (local matches plus the sum
  of the per-node summary `count`s), with no fan-out.

- **`get/3`** — a bare id has no URI, so the RIB cannot target it; a *parallel*
  broadcast over all cluster nodes returns the first hit, or `unavailable`
  (never a false `not_found`) if a node holding the entry could not be reached.

The module is also a per-node `partisan_gen_server`: a coordinator pages a peer
by calling `{?MODULE, PeerNode}`, and the peer answers `handle_call({page, …})`
from its own local registry. The node-local leg reads full entries
(`bondy_registry:list_local/4` / `bondy_registry:match/4`), never the RIB.
""".

-behaviour(partisan_gen_server).

-include_lib("kernel/include/logger.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_db_tables.hrl").

%% Bumped whenever the cursor payload encoding or the node-walk order changes,
%% so a cursor minted by an older release is rejected as stale rather than
%% paged wrongly.
-define(SCHEMA_VSN, 2).
%% Per-node request timeout for the distributed legs. The overall get-by-id
%% deadline (`?GET_DEADLINE`) is a backstop above it: every worker replies
%% within `?NODE_TIMEOUT` (a partisan call always returns or times out), so the
%% backstop only fires if a worker process dies without answering.
-define(NODE_TIMEOUT, 5000).
-define(GET_DEADLINE, 10000).
%% Sentinel `Query` for `list` (whole realm) vs a URI for `match`.
-define(ALL, '$all').

%% Defaults for the page/result limits, overridable via `bondy_config`
%% `[registry, meta, *]`. The engine owns these so both WAMP adapters read one
%% source rather than each hard-coding the key and ceiling.
-define(DEFAULT_PAGE_SIZE, 100).
-define(MAX_PAGE_SIZE, 1000).
-define(MAX_RESULTS, 1000).

-type entry_type() :: bondy_registry_entry:entry_type().
-type page_opts() :: #{
    limit := pos_integer(),
    cursor => bondy_pagination:cursor() | undefined
}.
-doc """
What a paginated walk enumerates:
- `list`: the entries of the whole realm;
- `{match, Uri}`: the entries that match `Uri`;
- `{members, all}`: the members of the whole realm;
- `{members, Uri}`: the members of the entries stored under exactly
  `(Uri, exact)`;
- `{members_of, Id}`: the members of the registration or subscription `Id`,
  under the match policy it was made with.
""".
-type scope() ::
    list | {match, uri()} | {members, all | uri()} | {members_of, id()}.

%% The source-defined payload carried inside the bondy_pagination cursor is
%% `#{nodes := [node()], after_id := id() | undefined}` — the frozen remaining
%% node list (head = current) and the intra-node keyset position.

-export_type([page_opts/0]).
-export_type([scope/0]).

%% API
-export([best_match/3]).
-export([count/3]).
-export([count_members/3]).
-export([default_page_size/0]).
-export([fingerprint/3]).
-export([get/3]).
-export([list/3]).
-export([list_members/3]).
-export([lookup/4]).
-export([page/4]).
-export([match/4]).
-export([max_page_size/0]).
-export([max_results/0]).

%% LIFECYCLE
-export([child_spec/0]).
-export([start_link/0]).

%% PARTISAN_GEN_SERVER CALLBACKS
-export([init/1]).
-export([handle_call/3]).
-export([handle_cast/2]).
-export([handle_info/2]).
-export([terminate/2]).
-export([code_change/3]).

%% =============================================================================
%% API
%% =============================================================================

-doc """
A cluster-wide keyset page of the entries of `Type` in `RealmUri`, in
node-then-`EntryId` order. `Opts` is a `t:page_opts/0`:
- `limit` is required;
- `cursor` is the `next` of a prior page, decoded with `fingerprint/3` of
  `list`. It is absent for the first page.

Returns `{ok, bondy_pagination:result_set()}`, whose `values` are the
external entry maps (`bondy_registry_entry:to_external/2`, `wamp_meta`).
Returns `{error, stale}` for a cursor of another walk. Returns
`{error, malformed}` for a cursor whose position this walk does not mint.
""".
-spec list(
    Type :: entry_type(),
    RealmUri :: uri(),
    Opts :: page_opts()
) ->
    {ok, bondy_pagination:result_set()} | {error, stale | malformed}.

list(Type, RealmUri, Opts) ->
    page(Type, RealmUri, list, Opts).

-doc """
As `list/3`, but restricted to the entries whose registered or subscribed
pattern matches `Uri` under the entry's own match policy: the entries the
router would route `Uri` to. Same page shape and cursor discipline as
`list/3`.
""".
-spec match(
    Type :: entry_type(),
    RealmUri :: uri(),
    Uri :: uri(),
    Opts :: page_opts()
) ->
    {ok, bondy_pagination:result_set()} | {error, stale | malformed}.

match(Type, RealmUri, Uri, Opts) when is_binary(Uri) ->
    page(Type, RealmUri, {match, Uri}, Opts).

-doc """
The registration a `CALL` to `Uri` would be routed to: the oldest entry of the
best-ranked `(Pattern, Policy)` group (`bondy_registry_rib:rank_groups/2`).
Each callee of a shared registration is its own entry with its own id, so the
group's oldest entry names it.

The group's local entries are read here; a group held only by peers is
resolved by asking the node whose stub summary has the earliest entry. When
that node no longer holds one, or cannot be reached, the next candidate and
then the next group are tried. Returns `{error, unavailable}` when a candidate
could not be reached and no other answered, `{error, not_found}` otherwise.
""".
-spec best_match(registration, RealmUri :: uri(), Uri :: uri()) ->
    {ok, map()} | {error, not_found | unavailable}.

best_match(registration, RealmUri, Uri) when is_binary(Uri) ->
    Locals = local_find_matches(registration, RealmUri, Uri),
    StubGroups = bondy_registry_rib:match_stubs(RealmUri, Uri),
    Groups = bondy_registry_rib:rank_groups(Locals, StubGroups),
    oldest_in_groups(Groups, RealmUri, not_found).

-doc """
The cluster-wide number of entries of `Type` matching `Uri` in `RealmUri`,
answered from RIB summaries without any fan-out: the local match count plus the
sum of the per-node summary counts. Best-effort AP — the sum may transiently
disagree with an enumerated `match` page under churn.
""".
-spec count(
    Type :: entry_type(),
    RealmUri :: uri(),
    Uri :: uri()
) -> {ok, non_neg_integer()}.

count(Type, RealmUri, Uri) when is_binary(Uri) ->
    Local = length(local_find_matches(Type, RealmUri, Uri)),
    Remote = lists:sum([
        maps:get(count, Summary, 0)
     || {_Node, Summary} <-
            bondy_registry_rib:match_summaries(Type, RealmUri, Uri)
    ]),
    {ok, Local + Remote}.

-doc """
The number of callees (`registration`) / subscribers (`subscription`) attached
to the entry identified by `Id`, cluster-wide. `Id` is first resolved to its
`(Uri, Policy)` key (a broadcast `get/3`); the count is this node's own entries
under that key plus the stub summary counts the RIB holds for it. Entries under
another policy are other registrations/subscriptions and are not counted, even
when their pattern matches `Uri`. Best-effort AP.

Backs the WAMP `count_callees` / `count_subscribers` meta procedures. Returns
`{error, not_found}` when `Id` exists on no reachable node, or `{error,
unavailable}` when a node could not be reached to confirm the id's absence.
""".
-spec count_members(
    Type :: entry_type(),
    RealmUri :: uri(),
    Id :: id()
) -> {ok, non_neg_integer()} | {error, not_found | unavailable}.

count_members(Type, RealmUri, Id) ->
    with_resolved_key(Type, RealmUri, Id, fun(Uri, Policy) ->
        Local = length(local_key_entries(Type, RealmUri, Uri, Policy)),
        Remote = lists:sum([
            maps:get(count, Summary, 0)
         || {_, Summary} <-
                bondy_registry_rib:stub_nodes(Type, RealmUri, Policy, Uri)
        ]),
        {ok, Local + Remote}
    end).

-doc """
The WAMP session ids of the callees (`registration`) / subscribers
(`subscription`) attached to the entry identified by `Id`, cluster-wide. `Id` is
resolved to its `(Uri, Policy)` key (a broadcast `get/3`); then every node the
RIB says holds an entry under that key is asked for its LOCAL member session ids
and the union is returned. The
session ids themselves are never replicated (only summary counts are), so they
are gathered from each owner on demand. Best-effort AP: an unreachable node's
members are silently omitted.

Backs the WAMP `list_callees` / `list_subscribers` meta procedures. Returns
`{error, not_found}` / `{error, unavailable}` from the resolving `get/3` as for
`count_members/3`.
""".
-spec list_members(
    Type :: entry_type(),
    RealmUri :: uri(),
    Id :: id()
) -> {ok, [id()]} | {error, not_found | unavailable}.

list_members(Type, RealmUri, Id) ->
    with_resolved_key(Type, RealmUri, Id, fun(Uri, Policy) ->
        {ok, gather_members(Type, RealmUri, Uri, Policy)}
    end).

-doc """
The entry managing `Uri` under `Policy`: of the entries stored under exactly
that `(Uri, Policy)` key, cluster-wide, the oldest. Each callee or subscriber
holds its own entry, so the oldest names the key. The local entries are read
here and peers holding the key are asked in stub-summary age order.

Backs the WAMP `lookup` meta procedures. Returns `{error, unavailable}` when a
peer holding the key could not be reached and no other answered,
`{error, not_found}` otherwise.
""".
-spec lookup(
    Type :: entry_type(),
    RealmUri :: uri(),
    Uri :: uri(),
    Policy :: binary()
) -> {ok, map()} | {error, not_found | unavailable}.

lookup(Type, RealmUri, Uri, Policy) when is_binary(Uri) ->
    Locals = local_key_entries(Type, RealmUri, Uri, Policy),
    Stubs = bondy_registry_rib:stub_nodes(Type, RealmUri, Policy, Uri),
    oldest_candidate(
        candidates(Locals, Stubs), Type, RealmUri, Uri, Policy, not_found
    ).

-doc """
Returns one cluster-wide keyset page of the walk `Scope`. The scope `list`
pages as `list/3` does, and `{match, Uri}` pages as `match/4` does. The
`{members, _}` and `{members_of, _}` scopes page members, not entries. Each
member is a session ID paired with the node that holds it.

For `{members, Query}`, `Query` is a procedure or topic URI, or the atom
`all`. A URI selects the members of the entries stored under exactly
`(Uri, exact)`. A pattern entry that would route `Uri` is not one of its
members. `all` selects every member in the realm.

For `{members_of, Id}`, `page/4` resolves `Id` to its `(Uri, Policy)` key on
every page, with `get/3`. It returns `{error, not_found}` or
`{error, unavailable}` as `get/3` does, including when the entry goes away
between two pages.

A member walk is the same keyset walk as `list/3`, with a different
projection. Its cursors carry a different fingerprint, so the cursor of one
walk is `stale` for the other.

Values are `#{node => Nodestring, session_id => Id}`. The node is the point:
`list_members/3` returns a bare union of session ids because its caller (the
spec-frozen WAMP `list_callees`) takes ids alone, whereas
`bondy.registration.callee.list` reports where each callee lives. Under
write-only RIB the ids are not replicated — only summary counts are — so each
owner is asked for its own.

Two consequences of paging an ENTRY-keyed walk, both deliberate:

- **A page may hold fewer than `limit` values.** Entries with no session (a
  callback or internal registration) have no callee to report and are dropped
  from the projection. They still consume their place in the walk, so the
  cursor stays correct; only the page is shorter.
- **Dedup is per page, not global.** A session holding several matching
  registrations appears once per page it lands in, and can recur across pages.
  Deduplicating globally would need a session-keyed cursor, which the
  registry's id-ordered enumeration cannot provide. For a de-duplicated set
  scoped to ONE registration, use `list_members/3`.
""".
-spec page(
    Type :: entry_type(),
    RealmUri :: uri(),
    Scope :: scope(),
    Opts :: page_opts()
) ->
    {ok, bondy_pagination:result_set()}
    | {error, stale | malformed | not_found | unavailable}.

page(Type, RealmUri, {members_of, Id} = Scope, Opts) ->
    %% The id is the stable name, so this clause resolves its key on every
    %% page.
    with_resolved_key(Type, RealmUri, Id, fun(Uri, Policy) ->
        walk(Type, RealmUri, {Uri, Policy}, callee, Scope, Opts)
    end);
page(Type, RealmUri, Scope, Opts) ->
    {Query, Kind} = scope(Scope),
    walk(Type, RealmUri, Query, Kind, Scope, Opts).

-doc """
Returns the fingerprint of every cursor of the walk `Scope` over `Type` in
`RealmUri`. A caller decodes a wire cursor with it
(`bondy_pagination:decode_cursor/2`). It then passes the decoded cursor to
`list/3`, `match/4` or `page/4`. A cursor of another walk, realm or release is
`stale`.
""".
-spec fingerprint(Type :: entry_type(), RealmUri :: uri(), Scope :: scope()) ->
    binary().

fingerprint(Type, RealmUri, Scope) ->
    %% The scope names the projection as well as the query. So the entry walk
    %% refuses a cursor of the member walk for the same realm
    %% (`bondy_registry_meta_cluster_SUITE:cluster_member_cursor_is_not_interchangeable`).
    bondy_pagination:source_fingerprint(
        {?MODULE, ?SCHEMA_VSN, Type, RealmUri, Scope}
    ).

-doc "Default page size for the `bondy.*` paginated procedures.".
-spec default_page_size() -> pos_integer().

default_page_size() ->
    bondy_config:get([registry, meta, default_page_size], ?DEFAULT_PAGE_SIZE).

-doc "Ceiling page size for the `bondy.*` paginated procedures.".
-spec max_page_size() -> pos_integer().

max_page_size() ->
    bondy_config:get([registry, meta, max_page_size], ?MAX_PAGE_SIZE).

-doc """
Ceiling for the bounded (non-paginated) `wamp.*` enumerations: beyond it a
`wamp.*` list/match returns `{error, too_many_results}` and the caller is
steered to the paginated `bondy.*` family.
""".
-spec max_results() -> pos_integer().

max_results() ->
    bondy_config:get([registry, meta, max_results], ?MAX_RESULTS).

-doc """
The external form of the entry of `Type` with `Id` in `RealmUri`, resolved
cluster-wide. A bare id carries no owner and the RIB is keyed by URI, so the id
cannot be targeted; this is a **parallel** broadcast over the cluster node set
that returns the first node's hit — a not-found (or a slow node) costs one
round-trip, not the sum. Best-effort AP: an unreachable node is skipped.

Ids are drawn independently per node from a 53-bit uniform range, so a
cross-node collision is possible (astronomically unlikely); under one, the
first responder wins. Making ids cluster-unique (node-tagged) would remove both
the ambiguity and the broadcast.

`{error, not_found}` is returned only when **every** targeted node answered
definitively absent. If any node was unreachable or timed out — so its absence
could not be confirmed — the result is `{error, unavailable}` rather than a
false "not found": the entry may exist on the node we could not reach.
""".
-spec get(
    Type :: entry_type(),
    RealmUri :: uri(),
    Id :: id()
) -> {ok, map()} | {error, not_found} | {error, unavailable}.

get(Type, RealmUri, Id) ->
    scatter_get(Type, RealmUri, Id, all_nodes()).

%% =============================================================================
%% LIFECYCLE
%% =============================================================================

-spec start_link() -> {ok, pid()} | {error, term()}.

start_link() ->
    partisan_gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec child_spec() -> supervisor:child_spec().

child_spec() ->
    #{
        id => ?MODULE,
        start => {?MODULE, start_link, []},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [?MODULE]
    }.

%% =============================================================================
%% PARTISAN_GEN_SERVER CALLBACKS
%% =============================================================================

init([]) ->
    {ok, #{}}.

-doc """
The peer leg of the distributed walk. **Spawn-and-go**: the local read runs in a
short-lived worker that answers via `partisan_gen_server:reply/2`, so this
responder's mailbox frees immediately and requests from every coordinator run
concurrently — a serial responder would funnel the node's whole incoming
introspection rate through one process. The coordinator side is functional (it
runs in the calling request process); only this peer receiver is a process,
because with disterl off a cross-node request must reach a REGISTERED name.
""".
handle_call({page, Type, RealmUri, Query, AfterId, Need}, From, State) ->
    %% The pre-projection message, still sent by every `list`/`match` walk and
    %% by peers running an older release.
    _ = spawn(fun() ->
        partisan_gen_server:reply(
            From,
            peer_reply(fun() ->
                local_page(Type, RealmUri, Query, entry, AfterId, Need)
            end)
        )
    end),
    {noreply, State};
handle_call({page, Type, RealmUri, Query, Kind, AfterId, Need}, From, State) ->
    _ = spawn(fun() ->
        partisan_gen_server:reply(
            From,
            peer_reply(fun() ->
                local_page(Type, RealmUri, Query, Kind, AfterId, Need)
            end)
        )
    end),
    {noreply, State};
handle_call({get, Type, RealmUri, Id}, From, State) ->
    _ = spawn(fun() ->
        partisan_gen_server:reply(
            From, peer_reply(fun() -> local_get(Type, RealmUri, Id) end)
        )
    end),
    {noreply, State};
handle_call({oldest, Type, RealmUri, Pattern, Policy}, From, State) ->
    _ = spawn(fun() ->
        partisan_gen_server:reply(
            From,
            peer_reply(fun() ->
                local_oldest(Type, RealmUri, Pattern, Policy)
            end)
        )
    end),
    {noreply, State};
handle_call({members, Type, RealmUri, Uri, Policy}, From, State) ->
    _ = spawn(fun() ->
        partisan_gen_server:reply(
            From,
            peer_reply(fun() ->
                local_members(Type, RealmUri, Uri, Policy)
            end)
        )
    end),
    {noreply, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

%% @private
%% Wrap a peer-side read as the `{ok, _}` a coordinator expects. A read that
%% raises crashes the spawned replier; the coordinator then waits out its
%% `?NODE_TIMEOUT` and counts the peer as an empty page or `unavailable`.
peer_reply(Fun) ->
    {ok, Fun()}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% One keyset page of the walk over `Query`, with the projection `Kind`. The
%% cursors of the page carry the fingerprint of `Scope`.
walk(Type, RealmUri, Query, Kind, Scope, #{limit := Limit} = Opts) when
    is_integer(Limit) andalso Limit > 0
->
    Fingerprint = fingerprint(Type, RealmUri, Scope),
    Cursor = maps:get(cursor, Opts, undefined),
    case resume(Fingerprint, Type, RealmUri, Query, Cursor) of
        {ok, Nodes, AfterId} ->
            %% Over-fetch one past the page so `has_more` needs no count.
            Tagged = collect(
                Type, RealmUri, Query, Kind, Nodes, AfterId, Limit + 1, []
            ),
            {ok, finalize(Fingerprint, Kind, Nodes, Tagged, Limit)};
        {error, _} = Error ->
            Error
    end.

%% @private
%% Maps a `t:scope/0` that needs no lookup to the internal `Query` and the
%% projection of its walk. `Query` is `?ALL`, a URI to match, or an exact
%% `{Uri, Policy}` key.
scope(list) -> {?ALL, entry};
scope({match, Uri}) when is_binary(Uri) -> {Uri, entry};
scope({members, all}) -> {?ALL, callee};
scope({members, Uri}) when is_binary(Uri) -> {{Uri, ?EXACT_MATCH}, callee}.

%% @private
%% First page: freeze the node set. Resume: read back the frozen remaining
%% node list and the intra-node keyset position from the decoded cursor.
resume(_Fingerprint, Type, RealmUri, Query, undefined) ->
    {ok, node_set(Type, RealmUri, Query), undefined};
resume(Fingerprint, _Type, _RealmUri, _Query, Cursor) ->
    case bondy_pagination:fingerprint(Cursor) of
        Fingerprint ->
            walk_position(bondy_pagination:payload(Cursor));
        Other when is_binary(Other) ->
            {error, stale}
    end.

%% @private
%% A cursor is wire input, and its fingerprint is not a secret. So this
%% function refuses a payload that `finalize/5` does not mint.
%% It keeps the walk to the nodes that this node knows. A forged list then
%% cannot make the walk call an arbitrary node, or call one node twice.
%% The walk drops a node that left after the cursor was minted, as it drops
%% an unreachable node. `AfterId` is a position in the entries of the head
%% node, so it goes with that node.
walk_position(#{nodes := Nodes, after_id := AfterId} = Payload) when
    map_size(Payload) == 2,
    is_list(Nodes),
    (AfterId == undefined orelse is_integer(AfterId))
->
    Distinct = length(lists:usort(Nodes)) == length(Nodes),
    case Distinct andalso lists:all(fun erlang:is_atom/1, Nodes) of
        true ->
            Known = all_nodes(),
            case [N || N <- Nodes, lists:member(N, Known)] of
                [Head | _] = Kept when Head == hd(Nodes) ->
                    {ok, Kept, AfterId};
                Kept ->
                    {ok, Kept, undefined}
            end;
        false ->
            {error, malformed}
    end;
walk_position(#{}) ->
    {error, malformed};
walk_position(Payload) when not is_map(Payload) ->
    {error, malformed}.

%% @private
%% Walk `Nodes` in order, pulling up to the remaining `Need` items from each,
%% tagging every item with its source node, until `Need` items are gathered or
%% the nodes run out. A node returning fewer than asked is exhausted, so the
%% walk advances to the next node from its start. Result is newest-first while
%% building (reversed on return) so it ends in node-then-id order.
collect(_Type, _RealmUri, _Query, _Kind, _Nodes, _AfterId, Need, Acc) when
    Need =< 0
->
    lists:reverse(Acc);
collect(_Type, _RealmUri, _Query, _Kind, [], _AfterId, _Need, Acc) ->
    lists:reverse(Acc);
collect(Type, RealmUri, Query, Kind, [Node | Rest], AfterId, Need, Acc) ->
    Items = node_page(Type, RealmUri, Query, Kind, Node, AfterId, Need),
    Acc1 = lists:foldl(fun(Item, A) -> [{Node, Item} | A] end, Acc, Items),
    case length(Items) < Need of
        true ->
            collect(
                Type,
                RealmUri,
                Query,
                Kind,
                Rest,
                undefined,
                Need - length(Items),
                Acc1
            );
        false ->
            lists:reverse(Acc1)
    end.

%% @private
node_page(Type, RealmUri, Query, Kind, Node, AfterId, Need) ->
    case Node =:= partisan:node() of
        true ->
            local_page(Type, RealmUri, Query, Kind, AfterId, Need);
        false ->
            remote_page(Type, RealmUri, Query, Kind, Node, AfterId, Need)
    end.

%% @private
%% Best-effort: an unreachable or erroring peer contributes an empty page rather
%% than failing the whole query.
%%
%% `entry` keeps the original 6-element message so a peer running an older
%% release still answers the pre-existing `list`/`match` procedures; only the
%% new `callee` projection uses the wider tag, and only it degrades (to an
%% empty contribution) against a peer that does not know it.
remote_page(Type, RealmUri, Query, Kind, Node, AfterId, Need) ->
    Target = {?MODULE, Node},
    Msg =
        case Kind of
            entry -> {page, Type, RealmUri, Query, AfterId, Need};
            _ -> {page, Type, RealmUri, Query, Kind, AfterId, Need}
        end,
    try partisan_gen_server:call(Target, Msg, [{timeout, ?NODE_TIMEOUT}]) of
        {ok, Items} when is_list(Items) ->
            Items;
        _ ->
            []
    catch
        exit:_ ->
            []
    end.

%% @private
%% This node's leg: `{Id, External}` pairs of `Type` in `RealmUri`, ascending by
%% `EntryId`, up to `Need`, strictly past `AfterId`. `list` (Query = `?ALL`) is a
%% bounded ordered-ETS keyset select; a URI query (routing direction) or a
%% `{Uri, Policy}` query (key direction) materialises the (small) local set and
%% slices it by id.
local_page(Type, RealmUri, ?ALL, Kind, AfterId, Need) ->
    Entries = bondy_registry:list_local(Type, RealmUri, AfterId, Need),
    [external_pair(E, Kind) || E <- Entries];
local_page(Type, RealmUri, {Uri, Policy}, Kind, AfterId, Need) ->
    Entries = local_key_entries(Type, RealmUri, Uri, Policy),
    page_slice(Entries, Kind, AfterId, Need);
local_page(Type, RealmUri, Uri, Kind, AfterId, Need) when is_binary(Uri) ->
    page_slice(local_find_matches(Type, RealmUri, Uri), Kind, AfterId, Need).

%% @private
%% Neither query direction has an id-ordered index, so each page re-reads and
%% sorts the set for ONE uri: one entry per callee or subscriber. Filtering by
%% the keyset bound before sorting lets later pages sort a smaller set.
page_slice(Entries, Kind, AfterId, Need) ->
    Seeked =
        case AfterId of
            undefined ->
                Entries;
            _ ->
                [E || E <- Entries, bondy_registry_entry:id(E) > AfterId]
        end,
    Sorted = lists:sort(
        fun(A, B) ->
            bondy_registry_entry:id(A) =< bondy_registry_entry:id(B)
        end,
        Seeked
    ),
    [external_pair(E, Kind) || E <- lists:sublist(Sorted, Need)].

%% @private
%% The `callee` projection carries the session id only; the NODE is added by
%% `values/2` from the walk's own tag, which is where it is known. Sessionless
%% entries (callback / internal registrations) project to `undefined` rather
%% than being filtered here: dropping them would shorten this leg, and `collect`
%% reads a short leg as "node exhausted" and would skip the rest of its entries.
external_pair(Entry, entry) ->
    {
        bondy_registry_entry:id(Entry),
        bondy_registry_entry:to_external(Entry, wamp_meta)
    };
external_pair(Entry, callee) ->
    Member =
        case bondy_registry_entry:session_id(Entry) of
            SessionId when is_binary(SessionId) ->
                bondy_session_id:to_external(SessionId);
            _ ->
                undefined
        end,
    {bondy_registry_entry:id(Entry), Member}.

%% @private
%% This node's own entries stored under exactly `(Uri, Policy)`: the key
%% direction, one registration or subscription.
local_key_entries(Type, RealmUri, Uri, Policy) ->
    Matches = bondy_registry:match(Type, RealmUri, Uri, #{match => Policy}),
    [E || E <- extract_entries(Matches), bondy_registry_entry:is_local(E)].

%% @private
%% This node's own entries whose pattern matches `Uri`: the routing direction.
%% The store can also hold replicated full entries owned by peers; those are
%% answered by their owners, so they are left out here.
local_find_matches(Type, RealmUri, Uri) ->
    Matches = bondy_registry:find_matches(Type, RealmUri, Uri, #{}),
    [E || E <- extract_entries(Matches), bondy_registry_entry:is_local(E)].

%% @private
oldest_in_groups([], _RealmUri, Reason) ->
    {error, Reason};
oldest_in_groups(
    [{{Pattern, Policy}, {_, Locals, Stubs}} | Rest], RealmUri, Reason0
) ->
    Candidates = candidates(Locals, Stubs),
    case
        oldest_candidate(
            Candidates, registration, RealmUri, Pattern, Policy, Reason0
        )
    of
        {ok, _} = OK ->
            OK;
        {error, Reason} ->
            oldest_in_groups(Rest, RealmUri, Reason)
    end.

%% @private
%% A key's holders in age order: each local entry by its creation time, each
%% peer by the earliest creation time its stub summary reports.
candidates(Locals, Stubs) ->
    Self = bondy_config:nodestring(),
    lists:sort(
        [{bondy_registry_entry:created(E), Self, {local, E}} || E <- Locals] ++
            [{maps:get(earliest, S, 0), N, {remote, N}} || {N, S} <- Stubs]
    ).

%% @private
oldest_candidate([], _, _, _, _, Reason) ->
    {error, Reason};
oldest_candidate([{_, _, {local, Entry}} | _], _, _, _, _, _) ->
    {ok, bondy_registry_entry:to_external(Entry, wamp_meta)};
oldest_candidate(
    [{_, _, {remote, Nodestring}} | Rest],
    Type,
    RealmUri,
    Pattern,
    Policy,
    Reason
) ->
    case remote_oldest(Type, RealmUri, Pattern, Policy, Nodestring) of
        {ok, _} = OK ->
            OK;
        {error, not_found} ->
            oldest_candidate(Rest, Type, RealmUri, Pattern, Policy, Reason);
        {error, unavailable} ->
            oldest_candidate(
                Rest, Type, RealmUri, Pattern, Policy, unavailable
            )
    end.

%% @private
remote_oldest(Type, RealmUri, Pattern, Policy, Nodestring) ->
    case rib_nodes([Nodestring]) of
        [] ->
            {error, not_found};
        [Node] ->
            Msg = {oldest, Type, RealmUri, Pattern, Policy},
            Opts = [{timeout, ?NODE_TIMEOUT}],
            try partisan_gen_server:call({?MODULE, Node}, Msg, Opts) of
                {ok, {found, External}} ->
                    {ok, External};
                {ok, not_found} ->
                    {error, not_found};
                {error, unknown_request} ->
                    {error, unavailable}
            catch
                exit:_ ->
                    {error, unavailable}
            end
    end.

%% @private
%% This node's oldest own entry stored under exactly `(Pattern, Policy)`.
local_oldest(Type, RealmUri, Pattern, Policy) ->
    Entries = [
        {bondy_registry_entry:created(E), bondy_registry_entry:id(E), E}
     || E <- local_key_entries(Type, RealmUri, Pattern, Policy)
    ],
    case lists:sort(Entries) of
        [] ->
            not_found;
        [{_, _, Oldest} | _] ->
            {found, bondy_registry_entry:to_external(Oldest, wamp_meta)}
    end.

%% @private
%% Normalise every documented shape of the routing match return to an entry
%% list: subscription `{[entry()], [node()]}` (bare) or `{{[entry()], [node()]},
%% cont}` (paged); registration `[entry()]` (bare) or `{[entry()], cont}`
%% (paged); `?EOT`. The nested-tuple clause MUST precede the `{Entries, _}` one
%% (a paged subscription's outer element is a tuple, not a list).
extract_entries(?EOT) ->
    [];
extract_entries({{Entries, Nodes}, _Cont}) when
    is_list(Entries) andalso is_list(Nodes)
->
    Entries;
extract_entries({Entries, _}) when is_list(Entries) ->
    Entries;
extract_entries(Entries) when is_list(Entries) ->
    Entries.

%% @private
%% Resolve `Id` to its `(Uri, Policy)` key via the broadcast `get/3`, then apply
%% `Fun(Uri, Policy)`. `get/3`'s `not_found` / `unavailable` are propagated
%% unchanged.
with_resolved_key(Type, RealmUri, Id, Fun) ->
    case get(Type, RealmUri, Id) of
        {ok, #{uri := Uri, match := Policy}} ->
            Fun(Uri, Policy);
        {error, _} = Error ->
            Error
    end.

%% @private
%% The union of the LOCAL member session ids of this node and of every node the
%% RIB says holds an entry under `(Uri, Policy)`. Best-effort: an unreachable
%% node contributes none.
gather_members(Type, RealmUri, Uri, Policy) ->
    Stubs = bondy_registry_rib:stub_nodes(Type, RealmUri, Policy, Uri),
    Nodes = with_local(rib_nodes([N || {N, _} <- Stubs])),
    PerNode = [
        node_members(Type, RealmUri, Uri, Policy, Node)
     || Node <- Nodes
    ],
    lists:usort(lists:append(PerNode)).

%% @private
node_members(Type, RealmUri, Uri, Policy, Node) ->
    case Node =:= partisan:node() of
        true ->
            local_members(Type, RealmUri, Uri, Policy);
        false ->
            remote_members(Type, RealmUri, Uri, Policy, Node)
    end.

%% @private
%% Best-effort: an unreachable or erroring peer contributes an empty member list.
remote_members(Type, RealmUri, Uri, Policy, Node) ->
    Target = {?MODULE, Node},
    Msg = {members, Type, RealmUri, Uri, Policy},
    try partisan_gen_server:call(Target, Msg, [{timeout, ?NODE_TIMEOUT}]) of
        {ok, Members} when is_list(Members) ->
            Members;
        _ ->
            []
    catch
        exit:_ ->
            []
    end.

%% @private
%% This node's local member session ids under `(Uri, Policy)`: the WAMP session
%% id of each local entry under that key that has a session. Internal /
%% callback entries have no session and are skipped.
local_members(Type, RealmUri, Uri, Policy) ->
    lists:filtermap(
        fun(Entry) ->
            case bondy_registry_entry:session_id(Entry) of
                SessionId when is_binary(SessionId) ->
                    {true, bondy_session_id:to_external(SessionId)};
                _ ->
                    false
            end
        end,
        local_key_entries(Type, RealmUri, Uri, Policy)
    ).

%% @private
%% Parallel broadcast: query every node at once and take the first hit, so a
%% not-found (or one slow node) costs a single round-trip's latency, not the
%% sum. The work runs in a throwaway middleman — stray late replies land in its
%% mailbox and die with it, never polluting the caller's. The caller only spawns
%% (never links) the middleman, so a worker/middleman crash can never kill the
%% caller (the WAMP request process); it just times out to `unavailable`.
scatter_get(Type, RealmUri, Id, Nodes) ->
    Caller = self(),
    Mid = spawn(fun() -> get_middleman(Caller, Type, RealmUri, Id, Nodes) end),
    receive
        {Mid, Result} ->
            Result
    after ?GET_DEADLINE ->
        {error, unavailable}
    end.

%% @private
%% Fan the per-node queries out as LINKED workers and collect the first hit.
%% Linking means a worker crash fails the get fast (the caller times out to
%% `unavailable`) instead of hanging a pending slot to the deadline, and dead
%% workers can't outlive the middleman. The middleman MONITORS the caller: if it
%% goes away (client disconnect / cancel), the middleman exits abnormally, which
%% reaps its linked workers — no orphaned partisan calls linger under load.
get_middleman(Caller, Type, RealmUri, Id, Nodes) ->
    MonRef = erlang:monitor(process, Caller),
    Ref = make_ref(),
    Self = self(),
    _ = [
        spawn_link(fun() ->
            Self ! {Ref, node_get(Type, RealmUri, Id, Node)}
        end)
     || Node <- Nodes
    ],
    Caller ! {Self, await_get(Ref, MonRef, length(Nodes), false)}.

%% @private
%% Return `not_found` only when EVERY node answered definitively absent; if any
%% node could not confirm (unreachable / timeout / unexpected), the entry may
%% exist where we could not look, so the honest answer is `unavailable`.
await_get(_Ref, _Mon, 0, false) ->
    {error, not_found};
await_get(_Ref, _Mon, 0, true) ->
    {error, unavailable};
await_get(Ref, Mon, Pending, AnyUnavailable) ->
    receive
        {Ref, {found, External}} ->
            {ok, External};
        {Ref, not_found} ->
            await_get(Ref, Mon, Pending - 1, AnyUnavailable);
        {Ref, unavailable} ->
            await_get(Ref, Mon, Pending - 1, true);
        {'DOWN', Mon, process, _Pid, _Reason} ->
            %% The caller is gone; abandon so the linked workers are reaped.
            exit(caller_gone)
    after ?GET_DEADLINE ->
        %% A node never answered — treat as unconfirmed, not absent.
        {error, unavailable}
    end.

%% @private
node_get(Type, RealmUri, Id, Node) ->
    case Node =:= partisan:node() of
        true ->
            local_get(Type, RealmUri, Id);
        false ->
            remote_get(Type, RealmUri, Id, Node)
    end.

%% @private
local_get(Type, RealmUri, Id) ->
    case bondy_registry:lookup(Type, RealmUri, Id) of
        {ok, Entry} ->
            {found, bondy_registry_entry:to_external(Entry, wamp_meta)};
        {error, not_found} ->
            not_found
    end.

%% @private
%% `{found, _}` / `not_found` are definitive answers from the peer; a peer we
%% could not reach (exit) or an unexpected reply is `unavailable` — its absence
%% is unconfirmed, so it must not read as a definitive `not_found`.
remote_get(Type, RealmUri, Id, Node) ->
    Target = {?MODULE, Node},
    Msg = {get, Type, RealmUri, Id},
    try partisan_gen_server:call(Target, Msg, [{timeout, ?NODE_TIMEOUT}]) of
        {ok, {found, _} = Found} ->
            Found;
        {ok, not_found} ->
            not_found;
        _ ->
            unavailable
    catch
        exit:_ ->
            unavailable
    end.

%% @private
%% Take the page and, when more remain, mint the resume cursor from the last
%% in-page item: its node (and the frozen node suffix from there) plus its id.
finalize(_Fingerprint, Kind, _Nodes, Tagged, Limit) when
    length(Tagged) =< Limit
->
    bondy_pagination:result(values(Kind, Tagged), undefined);
finalize(Fingerprint, Kind, Nodes, Tagged, Limit) ->
    Page = lists:sublist(Tagged, Limit),
    {ResumeNode, {ResumeId, _External}} = lists:nth(Limit, Tagged),
    Remaining = lists:dropwhile(fun(N) -> N =/= ResumeNode end, Nodes),
    Payload = #{nodes => Remaining, after_id => ResumeId},
    Next = bondy_pagination:new_cursor(Fingerprint, Payload),
    bondy_pagination:result(values(Kind, Page), Next).

%% @private
%% The `callee` projection is where the walk's node tag is finally used, and
%% where sessionless entries are dropped — so a page can be shorter than
%% `limit` while `has_more` stays true. `usort` deduplicates a session holding
%% several matching registrations WITHIN the page; across pages it can recur
%% (see `page/4`).
values(entry, Tagged) ->
    [External || {_Node, {_Id, External}} <- Tagged];
values(callee, Tagged) ->
    lists:usort([
        #{node => atom_to_binary(Node, utf8), session_id => SessionId}
     || {Node, {_Id, SessionId}} <- Tagged, SessionId =/= undefined
    ]).

%% @private
%% The node set for a list/match walk: the local node plus ONLY the nodes the
%% RIB says hold a matching entry (realm-scoped for `list`, uri-scoped for
%% `match`, key-scoped for a `{Uri, Policy}` query), so the walk skips peers
%% that could only answer empty. A node never
%% stubs itself, so unioning the local node in is exactly the full owner set.
node_set(Type, RealmUri, ?ALL) ->
    with_local(rib_nodes(bondy_registry_rib:realm_nodestrings(Type, RealmUri)));
node_set(Type, RealmUri, {Uri, Policy}) ->
    Stubs = bondy_registry_rib:stub_nodes(Type, RealmUri, Policy, Uri),
    with_local(rib_nodes([Nodestring || {Nodestring, _} <- Stubs]));
node_set(Type, RealmUri, Uri) when is_binary(Uri) ->
    Nodestrings = [
        Nodestring
     || {Nodestring, _Summary} <-
            bondy_registry_rib:match_summaries(Type, RealmUri, Uri)
    ],
    with_local(rib_nodes(Nodestrings)).

%% @private
%% All connected cluster nodes — the target set for get-by-id, which the RIB
%% cannot narrow (a bare id has no URI to look up).
all_nodes() ->
    lists:usort([partisan:node() | partisan:nodes()]).

%% @private
with_local(Nodes) ->
    lists:usort([partisan:node() | Nodes]).

%% @private
%% Nodestrings (the RIB stub identity) -> node atoms. A cluster node's atom
%% always exists (it is or was connected), so a nodestring that fails to resolve
%% names a node this VM has never seen and is safely dropped (best-effort).
rib_nodes(Nodestrings) ->
    lists:foldl(
        fun(Nodestring, Acc) ->
            try binary_to_existing_atom(Nodestring, utf8) of
                Node -> [Node | Acc]
            catch
                error:badarg -> Acc
            end
        end,
        [],
        Nodestrings
    ).
