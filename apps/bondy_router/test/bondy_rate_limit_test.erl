%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_rate_limit_test).

-moduledoc """
The scope-aware rate-limit chain: node → listener
composition is AND with no refunds, each scope independently enabled,
and the node-only surface unchanged (`node_only_is_unchanged/0`).
Deterministic: every bucket uses `rate => 1` (refill of
1 token/second — negligible within a test) and a fresh key per test.
""".

-include_lib("eunit/include/eunit.hrl").

rate_limit_test_() ->
    {setup, fun setup/0, fun cleanup/1, [
        fun node_only_is_unchanged/0,
        fun node_switch_enables_every_class_but_message/0,
        fun a_node_class_without_a_block_is_off/0,
        fun a_budget_without_its_numbers_raises/0,
        fun a_malformed_switch_or_block_raises/0,
        fun schema_bounds_are_the_bucket_bounds/0,
        fun invalid_session_limits_raise/0,
        fun scopes_are_independently_enabled/0,
        fun composition_is_and_with_no_refunds/0,
        fun session_limiter_chains_node_and_listener/0,
        fun a_live_session_follows_a_changed_budget/0,
        fun a_refresh_with_unchanged_limits_keeps_the_tokens/0,
        fun a_session_without_a_limit_picks_one_up/0,
        fun listener_block_may_be_a_proplist/0,
        fun realm_dimension_fails_open_without_the_realm_store/0
    ]}.

%% The realm scope resolves through `bondy_realm`, which needs the
%% database — NOT running under this fixture (only bondy_regulator is).
%% A realm dimension must then degrade to "no realm budgets": never a
%% raise, never a refusal — the module's fail-open contract at the one
%% resolver that leaves config for storage.
realm_dimension_fails_open_without_the_realm_store() ->
    ok = bondy_config:set([security, rate_limit], #{enabled => false}),
    K = key(),
    Dims = #{realm => <<"com.test.no_store">>},
    ?assertEqual(ok, bondy_rate_limit:throttle(auth, K, Dims)),
    ?assertEqual(ok, bondy_rate_limit:throttle(auth, K, Dims)),
    ?assertEqual(
        [],
        bondy_rate_limit:session_scopes(
            bondy_rate_limit:new_session_limiter(Dims)
        )
    ).

%% With the node switch on, every class with a block is enforced: here `auth`,
%% in the map the schema renders for the switch alone
%% (`bondy_conf_schema_SUITE:the_node_switch_renders_every_class_at_its_default`).
%% `enabled => false` in the `handshake` block does not park it. `message`
%% stays off without its own flag.
node_switch_enables_every_class_but_message() ->
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true,
        auth => #{rate => 5, capacity => 20},
        handshake => #{enabled => false, rate => 1, capacity => 1},
        message => #{enabled => false, rate => 1000, capacity => 2000}
    }),
    try
        A = key(),
        Auth = [
            bondy_rate_limit:throttle(auth, A, #{})
         || _ <- lists:seq(1, 21)
        ],
        ?assertEqual(lists:duplicate(20, ok) ++ [throttled], Auth),
        H = key(),
        ?assertEqual(ok, bondy_rate_limit:throttle(handshake, H, #{})),
        ?assertEqual(throttled, bondy_rate_limit:throttle(handshake, H, #{})),
        ?assertEqual(
            [],
            bondy_rate_limit:session_scopes(
                bondy_rate_limit:new_session_limiter(#{})
            )
        )
    after
        ok = bondy_config:set([security, rate_limit], #{enabled => false})
    end.

%% A node class with no block has no budget: the code holds no default numbers
%% to give it. The schema renders a block for every class.
a_node_class_without_a_block_is_off() ->
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true, http => #{rate => 1, capacity => 1}
    }),
    try
        A = key(),
        ?assertEqual(
            lists:duplicate(50, ok),
            [bondy_rate_limit:throttle(auth, A, #{}) || _ <- lists:seq(1, 50)]
        )
    after
        ok = bondy_config:set([security, rate_limit], #{enabled => false})
    end.

%% A node or listener block missing `rate` or `capacity` raises `badarg`, as
%% other limits the bucket rejects do, instead of taking numbers from a table.
%% The configuration boundaries refuse such blocks.
a_budget_without_its_numbers_raises() ->
    L = listener(),
    try
        [
            begin
                ok = bondy_config:set([security, rate_limit], #{
                    enabled => true, http => Block
                }),
                ?assertError(
                    badarg, bondy_rate_limit:throttle(http, key(), #{})
                )
            end
         || Block <- [#{rate => 1}, #{capacity => 1}]
        ],
        ok = bondy_config:set([security, rate_limit], #{enabled => false}),
        ok = bondy_config:set([L, rate_limit], #{http => #{rate => 1}}),
        ?assertError(
            badarg, bondy_rate_limit:throttle(http, key(), #{listener => L})
        )
    after
        ok = bondy_config:set([security, rate_limit], #{enabled => false}),
        ok = bondy_config:set([L, rate_limit], #{})
    end.

%% A malformed switch or class block raises, as a malformed number does,
%% instead of turning the limit off without a trace. `bondy.conf` and the realm
%% validator cannot produce these values; `sys.config` can. Covers the node
%% switch, a node class block, a listener class switch, a listener class block
%% and a listener block; not the realm scope, which needs the realm store.
a_malformed_switch_or_block_raises() ->
    L = listener(),
    Http = #{rate => 1, capacity => 1},
    try
        ok = bondy_config:set([security, rate_limit], #{
            enabled => yes, http => Http
        }),
        ?assertError(
            function_clause, bondy_rate_limit:throttle(http, key(), #{})
        ),
        [
            begin
                ok = bondy_config:set([security, rate_limit], #{
                    enabled => true, http => Block
                }),
                ?assertError(
                    {case_clause, _},
                    bondy_rate_limit:throttle(http, key(), #{})
                )
            end
         || Block <- [1, [{rate, 1}, {capacity, 1}]]
        ],
        ok = bondy_config:set([security, rate_limit], #{enabled => false}),
        [
            begin
                ok = bondy_config:set([L, rate_limit], Block),
                ?assertError(
                    function_clause,
                    bondy_rate_limit:throttle(http, key(), #{listener => L})
                )
            end
         || Block <- [#{http => Http#{enabled => yes}}, #{http => 1}, 1]
        ]
    after
        ok = bondy_config:set([security, rate_limit], #{enabled => false}),
        ok = bondy_config:set([L, rate_limit], #{})
    end.

%% The bounds `bondy.schema` puts on a node or listener budget, in tokens per
%% second, are exactly those `bondy_regulator_rate_limit:new/2` accepts: each
%% bound makes a bucket and one past it raises. The realm validator asks the
%% bucket itself.
schema_bounds_are_the_bucket_bounds() ->
    Check = fun(Rate, Capacity) ->
        ok = bondy_config:set([security, rate_limit], #{
            enabled => true, http => #{rate => Rate, capacity => Capacity}
        }),
        bondy_rate_limit:throttle(http, key(), #{})
    end,
    try
        ?assertEqual(ok, Check(1_000_000, 1)),
        ?assertEqual(ok, Check(1, 4_611_686_018)),
        ?assertError(badarg, Check(1_000_001, 1)),
        ?assertError(badarg, Check(1, 4_611_686_019))
    after
        ok = bondy_config:set([security, rate_limit], #{enabled => false})
    end.

%% A session's message limiter raises on limits the bucket rejects, as a
%% shared-bucket check does, instead of leaving the session unlimited. The
%% configuration boundaries refuse such limits; this one is set directly.
invalid_session_limits_raise() ->
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true,
        message => #{enabled => true, rate => 0, capacity => 1}
    }),
    try
        ?assertError(badarg, bondy_rate_limit:new_session_limiter(#{}))
    after
        ok = bondy_config:set([security, rate_limit], #{enabled => false})
    end.

%% The listener splat publishes `bondy.conf`-declared blocks as nested
%% PROPLISTS while an app-env inventory yields maps — the reader must
%% accept both, or conf-file budgets are a silent no-op.
listener_block_may_be_a_proplist() ->
    ok = bondy_config:set([security, rate_limit], #{enabled => false}),
    L = listener(),
    ok = bondy_config:set(
        [L, rate_limit], [{http, [{rate, 1}, {capacity, 1}]}]
    ),
    K = key(),
    ?assertEqual(ok, bondy_rate_limit:throttle(http, K, #{listener => L})),
    ?assertEqual(
        throttled, bondy_rate_limit:throttle(http, K, #{listener => L})
    ).

setup() ->
    %% Under the FULL eunit battery an earlier fixture can leave
    %% bondy_regulator half-torn-down, and `ensure_all_started/1` then
    %% fails on the leftover. A stop-then-start resets the app to a known
    %% state either way.
    ok =
        case application:ensure_all_started(bondy_regulator) of
            {ok, _} ->
                ok;
            {error, _} ->
                _ = application:stop(bondy_regulator),
                {ok, _} = application:ensure_all_started(bondy_regulator),
                ok
        end,
    ok = bondy_rate_limit:init(),
    Saved = bondy_config:get([security, rate_limit], undefined),
    Saved.

cleanup(Saved) ->
    bondy_config:set([security, rate_limit], Saved).

key() ->
    {test_ip, erlang:unique_integer([positive])}.

listener() ->
    Name = integer_to_binary(erlang:unique_integer([positive])),
    <<"rl_test_listener_", Name/binary>>.

node_only_is_unchanged() ->
    ok = bondy_config:set(
        [security, rate_limit],
        #{enabled => true, http => #{rate => 1, capacity => 2}}
    ),
    K = key(),
    %% Empty dimensions are the node scope alone.
    ?assertEqual(ok, bondy_rate_limit:throttle(http, K, #{})),
    ?assertEqual(ok, bondy_rate_limit:throttle(http, K, #{})),
    ?assertEqual(throttled, bondy_rate_limit:throttle(http, K, #{})),

    %% Disabled ⇒ always ok, dims or not.
    ok = bondy_config:set([security, rate_limit], #{enabled => false}),
    ?assertEqual(ok, bondy_rate_limit:throttle(http, K, #{})),
    ?assertEqual(
        ok, bondy_rate_limit:throttle(http, K, #{listener => listener()})
    ).

%% A listener budget works with the NODE scope entirely off — each scope
%% is its own decision; the node `enabled` flag gates only the node
%% buckets.
scopes_are_independently_enabled() ->
    ok = bondy_config:set([security, rate_limit], #{enabled => false}),
    L = listener(),
    ok = bondy_config:set(
        [L, rate_limit], #{http => #{rate => 1, capacity => 1}}
    ),
    K = key(),
    ?assertEqual(ok, bondy_rate_limit:throttle(http, K, #{listener => L})),
    ?assertEqual(
        throttled, bondy_rate_limit:throttle(http, K, #{listener => L})
    ),
    %% The same key with NO listener dimension sees no budget at all.
    ?assertEqual(ok, bondy_rate_limit:throttle(http, K, #{})).

%% Node is charged BEFORE the listener verdict and not refunded on a
%% listener refusal: with node capacity 2 and listener capacity 1, the
%% second request is refused by the LISTENER yet still consumes the
%% node's last token, so the third is refused by the NODE.
composition_is_and_with_no_refunds() ->
    ok = bondy_config:set(
        [security, rate_limit],
        #{enabled => true, http => #{rate => 1, capacity => 2}}
    ),
    L = listener(),
    ok = bondy_config:set(
        [L, rate_limit], #{http => #{rate => 1, capacity => 1}}
    ),
    K = key(),
    Dims = #{listener => L},
    ?assertEqual(ok, bondy_rate_limit:throttle(http, K, Dims)),
    ?assertEqual(
        {throttled, listener}, bondy_rate_limit:do_throttle(http, K, Dims)
    ),
    ?assertEqual(
        {throttled, node}, bondy_rate_limit:do_throttle(http, K, Dims)
    ).

%% The per-session message limiter is a chain of PRIVATE buckets, one
%% per configured scope. Node and listener each bound it independently.
session_limiter_chains_node_and_listener() ->
    L = listener(),
    ok = bondy_config:set(
        [security, rate_limit],
        #{
            enabled => true,
            message => #{enabled => true, rate => 1, capacity => 1}
        }
    ),
    ok = bondy_config:set(
        [L, rate_limit], #{message => #{rate => 1, capacity => 5}}
    ),
    T1 = bondy_rate_limit:new_session_limiter(#{listener => L}),
    ?assertEqual([node, listener], bondy_rate_limit:session_scopes(T1)),
    %% The node bucket (capacity 1) is the binding constraint.
    ?assertMatch({[ok, throttled], _}, verdicts(T1, 2)),

    %% Node message limiting off, listener on: the listener bucket alone
    %% binds — scopes are independent here too.
    ok = bondy_config:set([security, rate_limit], #{enabled => false}),
    ok = bondy_config:set(
        [L, rate_limit], #{message => #{rate => 1, capacity => 1}}
    ),
    T2 = bondy_rate_limit:new_session_limiter(#{listener => L}),
    ?assertEqual([listener], bondy_rate_limit:session_scopes(T2)),
    ?assertMatch({[ok, throttled], _}, verdicts(T2, 2)),

    %% Nothing configured anywhere ⇒ no bucket at all.
    ok = bondy_config:set([L, rate_limit], undefined),
    T3 = bondy_rate_limit:new_session_limiter(#{listener => L}),
    ?assertEqual([], bondy_rate_limit:session_scopes(T3)),
    ?assertMatch({[ok, ok, ok], _}, verdicts(T3, 3)).

%% A live session follows a changed `message` budget at its next refresh, and
%% not before: raised, an exhausted session is admitted again; lowered, it is
%% refused once the new capacity is spent. Each refresh is forced, standing in
%% for the 5-second period.
a_live_session_follows_a_changed_budget() ->
    Budget = fun(Cap) ->
        ok = bondy_config:set([security, rate_limit], #{
            enabled => true,
            message => #{enabled => true, rate => 1, capacity => Cap}
        })
    end,
    try
        ok = Budget(1),
        L0 = bondy_rate_limit:new_session_limiter(#{}),
        {[ok, throttled], L1} = verdicts(L0, 2),
        ok = Budget(3),
        {[throttled], L2} = verdicts(L1, 1),
        L3 = bondy_rate_limit:expire_session_limiter(L2),
        {[ok, ok, ok, throttled], L4} = verdicts(L3, 4),
        ok = Budget(1),
        L5 = bondy_rate_limit:expire_session_limiter(L4),
        ?assertMatch({[ok, throttled], _}, verdicts(L5, 2))
    after
        ok = bondy_config:set([security, rate_limit], #{enabled => false})
    end.

%% A refresh that finds the limits unchanged keeps the bucket and its tokens:
%% an exhausted session stays refused. A refresh that made a new bucket would
%% hand a busy session a full burst every period.
a_refresh_with_unchanged_limits_keeps_the_tokens() ->
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true,
        message => #{enabled => true, rate => 1, capacity => 2}
    }),
    try
        L0 = bondy_rate_limit:new_session_limiter(#{}),
        {[ok, ok, throttled], L1} = verdicts(L0, 3),
        L2 = bondy_rate_limit:expire_session_limiter(L1),
        ?assertMatch({[throttled], _}, verdicts(L2, 1))
    after
        ok = bondy_config:set([security, rate_limit], #{enabled => false})
    end.

%% A session opened with no `message` budget anywhere picks one up at its next
%% refresh, and drops it again when the budget is switched off.
a_session_without_a_limit_picks_one_up() ->
    ok = bondy_config:set([security, rate_limit], #{enabled => false}),
    try
        L0 = bondy_rate_limit:new_session_limiter(#{}),
        ?assertEqual([], bondy_rate_limit:session_scopes(L0)),
        ok = bondy_config:set([security, rate_limit], #{
            enabled => true,
            message => #{enabled => true, rate => 1, capacity => 1}
        }),
        L1 = bondy_rate_limit:expire_session_limiter(L0),
        {[ok, throttled], L2} = verdicts(L1, 2),
        ok = bondy_config:set([security, rate_limit], #{enabled => false}),
        L3 = bondy_rate_limit:expire_session_limiter(L2),
        ?assertMatch({[ok, ok, ok], _}, verdicts(L3, 3))
    after
        ok = bondy_config:set([security, rate_limit], #{enabled => false})
    end.

%% `N` checks on a limiter, threading the limiter each returns.
verdicts(L0, N) ->
    lists:mapfoldl(
        fun(_, L) -> bondy_rate_limit:allow_session(L) end,
        L0,
        lists:seq(1, N)
    ).
