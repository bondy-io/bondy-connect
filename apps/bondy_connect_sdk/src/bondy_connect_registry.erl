%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_connect_registry).

-moduledoc """
Per-connection registry of the client's **registrations** (callee) and
**subscriptions** (subscriber).

It separates two views:

- **declared** — the user's *desired* state (procedure/topic URI + handler +
  options). The registry records a registration or a subscription here
  when the router first confirms it. The entry survives a reconnect, and a
  reconnect replays it.
- **established** — the *server-confirmed* state, keyed by the id the router
  assigned (`registration_id`/`subscription_id`). This is what inbound
  `INVOCATION`/`EVENT` records are routed against.

A pure data structure — no process, no I/O. The connection process owns one
instance in its `gen_statem` data.
""".

-record(registry, {
    decl_regs = #{} :: #{uri() => entry()},
    decl_subs = #{} :: #{uri() => entry()},
    regs = #{} :: #{id() => established()},
    subs = #{} :: #{id() => established()},
    reg_uri = #{} :: #{uri() => id()},
    sub_uri = #{} :: #{uri() => id()}
}).

-type uri() :: binary().
-type id() :: integer().
-type handler() :: term().
-type entry() :: #{handler := handler(), options := map()}.
-type established() :: #{uri := uri(), handler := handler(), options := map()}.
-type t() :: #registry{}.

-export_type([t/0]).

-export([new/0]).
-export([confirm_registration/5]).
-export([confirm_subscription/5]).
-export([registration/2]).
-export([subscription/2]).
-export([registration_id/2]).
-export([subscription_id/2]).
-export([forget_registration/2]).
-export([forget_subscription/2]).
-export([undeclare_registration/2]).
-export([undeclare_subscription/2]).
-export([declared_registrations/1]).
-export([declared_subscriptions/1]).
-export([clear_established/1]).

%% =============================================================================
%% API
%% =============================================================================

-doc "An empty registry.".
-spec new() -> t().
new() ->
    #registry{}.

-doc """
Record the registration of `Uri` that the router confirms with `RegId`.

The function writes two entries: the *declared* entry, which a reconnect
replays, and the *established* entry, which routes inbound `INVOCATION`s. The
registry declares nothing before the router confirms, so a REGISTER that fails
leaves nothing to replay.
""".
-spec confirm_registration(uri(), handler(), map(), id(), t()) -> t().
confirm_registration(Uri, Handler, Opts, RegId, #registry{} = R) ->
    R#registry{
        decl_regs = maps:put(Uri, entry(Handler, Opts), R#registry.decl_regs),
        regs = maps:put(
            RegId,
            #{uri => Uri, handler => Handler, options => Opts},
            R#registry.regs
        ),
        reg_uri = maps:put(Uri, RegId, R#registry.reg_uri)
    }.

-doc "As `confirm_registration/5`, for a subscription.".
-spec confirm_subscription(uri(), handler(), map(), id(), t()) -> t().
confirm_subscription(Uri, Handler, Opts, SubId, #registry{} = R) ->
    R#registry{
        decl_subs = maps:put(Uri, entry(Handler, Opts), R#registry.decl_subs),
        subs = maps:put(
            SubId,
            #{uri => Uri, handler => Handler, options => Opts},
            R#registry.subs
        ),
        sub_uri = maps:put(Uri, SubId, R#registry.sub_uri)
    }.

-doc "Look up an established registration by its id (for `INVOCATION` routing).".
-spec registration(id(), t()) -> {ok, established()} | error.
registration(RegId, #registry{regs = Regs}) ->
    maps:find(RegId, Regs).

-doc "Look up an established subscription by its id (for `EVENT` routing).".
-spec subscription(id(), t()) -> {ok, established()} | error.
subscription(SubId, #registry{subs = Subs}) ->
    maps:find(SubId, Subs).

-doc "Resolve a procedure URI to its established registration id.".
-spec registration_id(uri(), t()) -> {ok, id()} | error.
registration_id(Uri, #registry{reg_uri = Index}) ->
    maps:find(Uri, Index).

-doc "Resolve a topic URI to its established subscription id.".
-spec subscription_id(uri(), t()) -> {ok, id()} | error.
subscription_id(Uri, #registry{sub_uri = Index}) ->
    maps:find(Uri, Index).

-doc """
Drop the *established* state of a registration by its server-assigned id,
**keeping** the *declared* entry so a reconnect can replay it.

Used for a router-driven `registration_revocation` (advanced profile): the
revocation is scoped to the current session — Bondy has no durable sessions —
so the declared/desired registration is retained and re-established on the next
reconnect. For a permanent, client-driven removal use `undeclare_registration/2`
instead. A no-op if `RegId` is unknown.
""".
-spec forget_registration(id(), t()) -> t().
forget_registration(RegId, #registry{regs = Regs} = R) ->
    case maps:find(RegId, Regs) of
        {ok, #{uri := Uri}} ->
            R#registry{
                regs = maps:remove(RegId, Regs),
                reg_uri = maps:remove(Uri, R#registry.reg_uri)
            };
        error ->
            R
    end.

-doc """
As `forget_registration/2` (established-only), for a subscription. For a
router-driven `subscription_revocation` whose effect is session-scoped.
""".
-spec forget_subscription(id(), t()) -> t().
forget_subscription(SubId, #registry{subs = Subs} = R) ->
    case maps:find(SubId, Subs) of
        {ok, #{uri := Uri}} ->
            R#registry{
                subs = maps:remove(SubId, Subs),
                sub_uri = maps:remove(Uri, R#registry.sub_uri)
            };
        error ->
            R
    end.

-doc """
Drop a registration entirely — both the *declared* (desired) entry and the
*established* (server-confirmed) state — by its server-assigned id.

Used for a client-driven `unregister`, a permanent removal: a reconnect must
**not** replay it. Contrast `forget_registration/2`, which keeps the declared
entry for a session-scoped router revocation. A no-op if `RegId` is unknown.
""".
-spec undeclare_registration(id(), t()) -> t().
undeclare_registration(RegId, #registry{regs = Regs} = R) ->
    case maps:find(RegId, Regs) of
        {ok, #{uri := Uri}} ->
            R#registry{
                regs = maps:remove(RegId, Regs),
                reg_uri = maps:remove(Uri, R#registry.reg_uri),
                decl_regs = maps:remove(Uri, R#registry.decl_regs)
            };
        error ->
            R
    end.

-doc "As `undeclare_registration/2` (declared + established), for a subscription.".
-spec undeclare_subscription(id(), t()) -> t().
undeclare_subscription(SubId, #registry{subs = Subs} = R) ->
    case maps:find(SubId, Subs) of
        {ok, #{uri := Uri}} ->
            R#registry{
                subs = maps:remove(SubId, Subs),
                sub_uri = maps:remove(Uri, R#registry.sub_uri),
                decl_subs = maps:remove(Uri, R#registry.decl_subs)
            };
        error ->
            R
    end.

-doc "The declared registrations as `{Uri, Handler, Options}` (for replay).".
-spec declared_registrations(t()) -> [{uri(), handler(), map()}].
declared_registrations(#registry{decl_regs = D}) ->
    declared(D).

-doc "The declared subscriptions as `{Uri, Handler, Options}` (for replay).".
-spec declared_subscriptions(t()) -> [{uri(), handler(), map()}].
declared_subscriptions(#registry{decl_subs = D}) ->
    declared(D).

-doc """
Drop all *established* state (the router-assigned ids), keeping the *declared*
set intact. Called on a disconnect so a reconnect can replay the declared
registrations/subscriptions against fresh server-assigned ids.
""".
-spec clear_established(t()) -> t().
clear_established(#registry{} = R) ->
    R#registry{regs = #{}, subs = #{}, reg_uri = #{}, sub_uri = #{}}.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
entry(Handler, Opts) ->
    #{handler => Handler, options => Opts}.

%% @private
declared(Map) ->
    [{Uri, H, O} || {Uri, #{handler := H, options := O}} <- maps:to_list(Map)].
