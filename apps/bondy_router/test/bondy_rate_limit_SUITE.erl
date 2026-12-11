%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_rate_limit_SUITE).
-moduledoc """
The REALM scope of the rate-limit chain, end to end through a
real realm: the `rate_limit` realm property (validator, update,
migration, external projection) and its enforcement — per-caller
budgets, the shared `total` quota, consumption order, a changed budget
reaching a live caller, and the session-limiter chain. The node/listener
mechanics are pinned in `bondy_rate_limit_test` (eunit), except a changed
node budget reaching a live caller, which needs `bondy_config`. Buckets
refill at 1 token/second, negligible within a case.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include("bondy_db_tables.hrl").

-compile([nowarn_export_all, export_all]).

all() ->
    [
        realm_budgets_enforce_in_order,
        parked_realm_class_is_inert,
        http_throttle_resolves_the_source_ip_only_when_a_scope_is_on,
        update_clears_realm_budgets,
        changed_realm_budget_applies_to_a_live_caller,
        changed_node_budget_applies_to_a_live_caller,
        session_chain_shares_the_realm_total,
        live_session_follows_a_changed_realm_message_budget,
        session_private_bucket_enforces_its_budget,
        invalid_budget_is_refused,
        budget_at_the_bucket_bounds_makes_a_bucket,
        pre_rate_limit_realm_migrates,
        budget_past_the_bounds_migrates_to_them,
        lookup_rate_limit_answers_as_lookup_does,
        a_realm_check_reads_the_store_once_per_change,
        only_known_realms_are_remembered,
        a_merge_reaches_the_realm_budgets,
        a_merge_reaches_the_realm_budgets_without_a_reactor_worker,
        a_snapshot_install_reaches_the_realm_budgets,
        a_fill_that_races_a_change_is_discarded,
        property_is_projected_externally,
        longpoll_session_draws_from_the_listener_message_budget,
        live_session_follows_a_changed_listener_message_budget,
        sse_session_draws_from_the_listener_message_budget,
        a_refusal_is_counted_not_logged
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    Config.

end_per_suite(Config) ->
    {save_config, Config}.

init_per_testcase(_, Config) ->
    %% The realm scope must bind with the node scope entirely off —
    %% every case here isolates the realm link of the chain.
    Saved = bondy_config:get([security, rate_limit], undefined),
    ok = bondy_config:set([security, rate_limit], #{enabled => false}),
    [{saved_node_rate_limit, Saved} | Config].

end_per_testcase(_, Config) ->
    ok = bondy_config:set(
        [security, rate_limit], ?config(saved_node_rate_limit, Config)
    ),
    ok.

gen_uri() ->
    string:casefold(bondy_router_utils:generate_fragment(6)).

key() ->
    {test_ip, erlang:unique_integer([positive])}.

%% One sequence pins three properties at once. With `auth` per_caller
%% capacity 1 and total capacity 2:
%%   A ok            — consumes A's per-caller token AND one total token
%%   A {throttled, realm}
%%                   — A's per-caller bucket refuses BEFORE the total is
%%                     consulted, so the total keeps its second token...
%%   B ok            — ...which B (a fresh caller) receives
%%   C {throttled, realm_total}
%%                   — C's own per-caller bucket is fresh, so only the
%%                     exhausted SHARED total can refuse it
%% Were the total consumed before per_caller, A's refusal would have
%% drained it and B would see `{throttled, realm_total}` instead of
%% `ok` — B's admission is the order falsifier.
realm_budgets_enforce_in_order(_) ->
    Uri = gen_uri(),
    _ = bondy_realm:create(#{
        uri => Uri,
        rate_limit => #{
            auth => #{
                per_caller => #{rate => 1, capacity => 1},
                total => #{rate => 1, capacity => 2}
            }
        }
    }),
    Dims = #{realm => Uri},
    A = key(),
    B = key(),
    C = key(),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(auth, A, Dims)),
    ?assertEqual(
        {throttled, realm}, bondy_rate_limit:do_throttle(auth, A, Dims)
    ),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(auth, B, Dims)),
    ?assertEqual(
        {throttled, realm_total}, bondy_rate_limit:do_throttle(auth, C, Dims)
    ).

%% `enabled: false` inside a class block parks it — the numbers stay,
%% nothing is enforced.
parked_realm_class_is_inert(_) ->
    Uri = gen_uri(),
    _ = bondy_realm:create(#{
        uri => Uri,
        rate_limit => #{
            http => #{
                enabled => false,
                per_caller => #{rate => 1, capacity => 1}
            }
        }
    }),
    Dims = #{realm => Uri},
    K = key(),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, Dims)),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, Dims)),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, Dims)).

%% A request without `peer` raises while its source IP is resolved, so the
%% first assertion fails if the source IP is resolved while no scope
%% the dimensions name configures `http`.
http_throttle_resolves_the_source_ip_only_when_a_scope_is_on(_) ->
    Uri = gen_uri(),
    _ = bondy_realm:create(#{
        uri => Uri,
        rate_limit => #{http => #{per_caller => #{rate => 1, capacity => 1}}}
    }),
    NoPeer = #{ref => bondy_rate_limit_SUITE_listener},
    ?assertEqual(ok, bondy_http_utils:throttle(http, NoPeer, #{})),
    Req = NoPeer#{peer => {{10, 0, 0, 1}, 4000}},
    Dims = #{realm => Uri},
    ?assertEqual(ok, bondy_http_utils:throttle(http, Req, Dims)),
    ?assertEqual(throttled, bondy_http_utils:throttle(http, Req, Dims)),
    ?assertEqual(
        ok,
        bondy_http_utils:throttle(
            http, Req#{peer => {{10, 0, 0, 2}, 4000}}, Dims
        )
    ).

%% Updating `rate_limit` to `undefined` clears the property: a caller
%% the old budget already refused is admitted again, because the chain
%% does not consult the (still-existing) buckets once the property is cleared.
update_clears_realm_budgets(_) ->
    Uri = gen_uri(),
    _ = bondy_realm:create(#{
        uri => Uri,
        rate_limit => #{
            http => #{per_caller => #{rate => 1, capacity => 1}}
        }
    }),
    Dims = #{realm => Uri},
    K = key(),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, Dims)),
    ?assertEqual(
        {throttled, realm}, bondy_rate_limit:do_throttle(http, K, Dims)
    ),
    _ = bondy_realm:update(Uri, #{rate_limit => undefined}),
    ?assertEqual({ok, undefined}, bondy_realm:lookup_rate_limit(Uri)),
    ok = await_forgotten(Uri),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, Dims)).

%% A caller whose bucket already exists gets the realm's new budget once the
%% node has applied the change, which drops the realm from the node's view of
%% budgets: raised, an exhausted caller is admitted again; lowered, the caller
%% is refused once the new capacity is spent, though the bucket of the old
%% budget still holds tokens. The update goes through `bondy_realm:update/2`,
%% the path the realm admin API takes, and reaches the view as a local change
%% event.
changed_realm_budget_applies_to_a_live_caller(_) ->
    Uri = gen_uri(),
    Budget = fun(Cap) ->
        #{
            rate_limit => #{
                http => #{per_caller => #{rate => 1, capacity => Cap}}
            }
        }
    end,
    _ = bondy_realm:create((Budget(1))#{uri => Uri}),
    Dims = #{realm => Uri},
    K = key(),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, Dims)),
    ?assertEqual(
        {throttled, realm}, bondy_rate_limit:do_throttle(http, K, Dims)
    ),
    _ = bondy_realm:update(Uri, Budget(3)),
    ok = await_forgotten(Uri),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, Dims)),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, Dims)),
    K2 = key(),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K2, Dims)),
    _ = bondy_realm:update(Uri, Budget(1)),
    ok = await_forgotten(Uri),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K2, Dims)),
    ?assertEqual(
        {throttled, realm}, bondy_rate_limit:do_throttle(http, K2, Dims)
    ).

%% The node scope reads `[security, rate_limit]` on every call, so a changed
%% node budget reaches a source IP whose bucket exists. This is the case
%% probed on a running node: with `http` budgeted at capacity 1, switching the
%% configured class to `auth` leaves `http` on at its defaults, and the
%% source IP must be admitted again rather than held to capacity 1.
changed_node_budget_applies_to_a_live_caller(_) ->
    K = key(),
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true, http => #{rate => 1, capacity => 1}
    }),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, #{})),
    ?assertEqual({throttled, node}, bondy_rate_limit:do_throttle(http, K, #{})),
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true, auth => #{rate => 1, capacity => 1}
    }),
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, K, #{})).

%% Two sessions on the same realm: each gets its OWN per-caller message
%% bucket (capacity 5 here — never the binding constraint) but SHARE the
%% realm's total bucket (capacity 2), so the second session's second
%% message is refused by the quota, not by its own budget. Closing the
%% other session must not free the shared bucket.
session_chain_shares_the_realm_total(_) ->
    Uri = gen_uri(),
    _ = bondy_realm:create(#{
        uri => Uri,
        rate_limit => #{
            message => #{
                per_caller => #{rate => 1, capacity => 5},
                total => #{rate => 1, capacity => 2}
            }
        }
    }),
    Dims = #{realm => Uri},
    L1 = bondy_rate_limit:new_session_limiter(Dims),
    L2 = bondy_rate_limit:new_session_limiter(Dims),
    ?assertEqual([realm, realm_total], bondy_rate_limit:session_scopes(L1)),
    {[ok], _} = verdicts(L1, 1),
    %% Dropping a session's chain must leave the SHARED bucket alone. There is
    %% no teardown call to make: the private buckets go with the session's
    %% state, while the realm's total bucket lives in `bondy_rate_limiter`'s
    %% table and outlives every session in the realm.
    ?assertMatch({[ok, throttled, throttled], _}, verdicts(L2, 3)).

%% A live session follows a changed realm `message` budget at its next refresh
%% (forced here, standing in for the 5-second period), once the node has
%% applied the change. Its per-caller bucket is remade with the new capacity, and it moves to the realm total of the new
%% limits, which a session opened after the change also draws from.
live_session_follows_a_changed_realm_message_budget(_) ->
    Uri = gen_uri(),
    Budget = fun(PerCaller, Total) ->
        #{
            rate_limit => #{
                message => #{
                    per_caller => #{rate => 1, capacity => PerCaller},
                    total => #{rate => 1, capacity => Total}
                }
            }
        }
    end,
    _ = bondy_realm:create((Budget(1, 10))#{uri => Uri}),
    Dims = #{realm => Uri},
    Old0 = bondy_rate_limit:new_session_limiter(Dims),
    {[ok, throttled], Old1} = verdicts(Old0, 2),
    _ = bondy_realm:update(Uri, Budget(3, 3)),
    ok = await_forgotten(Uri),
    Old2 = bondy_rate_limit:expire_session_limiter(Old1),
    {[ok, ok], _} = verdicts(Old2, 2),
    New = bondy_rate_limit:new_session_limiter(Dims),
    ?assertMatch({[ok, throttled], _}, verdicts(New, 2)).

%% A session's PRIVATE bucket is held in the limiter itself and enforces its
%% budget: the listener's `message` capacity of 2 admits two and refuses the
%% third. The realm's `total` bucket is not private: it lives in
%% `bondy_rate_limiter`'s table and the chain carries its key.
session_private_bucket_enforces_its_budget(_) ->
    with_listener_message_budget(fun(_RealmUri) ->
        Limiter = bondy_rate_limit:new_session_limiter(
            #{listener => api_gateway_http}
        ),
        ?assertEqual([listener], bondy_rate_limit:session_scopes(Limiter)),
        ?assertMatch({[ok, ok, throttled], _}, verdicts(Limiter, 3))
    end).

%% `N` checks on a session limiter, threading the limiter each returns.
verdicts(L0, N) ->
    lists:mapfoldl(
        fun(_, L) -> bondy_rate_limit:allow_session(L) end,
        L0,
        lists:seq(1, N)
    ).

%% The validator refuses malformed budgets at the API boundary.
invalid_budget_is_refused(_) ->
    ?assertError(
        _,
        bondy_realm:create(#{
            uri => gen_uri(),
            rate_limit => #{
                http => #{per_caller => #{rate => 0, capacity => 1}}
            }
        })
    ),
    ?assertError(
        _,
        bondy_realm:create(#{
            uri => gen_uri(),
            rate_limit => #{
                http => #{per_caller => #{rate => <<"fast">>, capacity => 1}}
            }
        })
    ),
    %% a budget must name BOTH numbers
    ?assertError(
        _,
        bondy_realm:create(#{
            uri => gen_uri(),
            rate_limit => #{http => #{per_caller => #{rate => 1}}}
        })
    ),
    %% One past each bound the token bucket accepts, which
    %% `budget_at_the_bucket_bounds_makes_a_bucket` pins from the inside.
    [
        ?assertError(
            _,
            bondy_realm:create(#{
                uri => gen_uri(),
                rate_limit => #{http => #{Kind => Budget}}
            })
        )
     || Kind <- [per_caller, total],
        Budget <- [
            #{rate => 1_000_001, capacity => 1},
            #{rate => 1, capacity => 4_611_686_019}
        ]
    ],
    %% The refusal gives the token bucket's own reason: the validator builds a
    %% bucket rather than repeating its bounds.
    Reason =
        try
            bondy_realm:create(#{
                uri => gen_uri(),
                rate_limit => #{
                    http => #{
                        per_caller => #{rate => 1_000_001, capacity => 1}
                    }
                }
            })
        of
            Created -> ct:fail({created, Created})
        catch
            error:E -> iolist_to_binary(io_lib:format("~0p", [E]))
        end,
    ?assertNotEqual(
        nomatch,
        binary:match(
            Reason, <<"rate should be a number from 1.0e-9 to 1000000">>
        ),
        Reason
    ).

%% A realm budget at each bound the validator accepts makes a bucket: the
%% first check admits instead of raising.
budget_at_the_bucket_bounds_makes_a_bucket(_) ->
    [
        begin
            Uri = gen_uri(),
            _ = bondy_realm:create(#{
                uri => Uri,
                rate_limit => #{http => #{per_caller => Budget}}
            }),
            ?assertEqual(
                ok, bondy_rate_limit:do_throttle(http, key(), #{realm => Uri})
            )
        end
     || Budget <- [
            #{rate => 1_000_000, capacity => 1},
            #{rate => 1, capacity => 4_611_686_018}
        ]
    ].

%% A realm persisted before the `rate_limit` record field existed (the
%% 15-element record tuple) must read back with the property undefined —
%% and stay fully usable.
pre_rate_limit_realm_migrates(_) ->
    Uri = gen_uri(),
    Old =
        {realm, Uri, <<"pre rate_limit">>, false, undefined, false, undefined,
            true, [<<"anonymous">>], true, undefined, #{}, #{}, #{}, #{}},
    ?assertEqual(15, tuple_size(Old)),
    Table = bondy_namespace_catalog:table(?BONDY_DB_REALM_TAB),
    ok = bondy_db:apply(Table, <<>>, Uri, {set, Old}),

    Realm = bondy_realm:fetch(Uri),
    ?assertEqual(Uri, bondy_realm:uri(Realm)),
    ?assertEqual({ok, undefined}, bondy_realm:lookup_rate_limit(Uri)),
    ?assertEqual(
        ok, bondy_rate_limit:throttle(auth, key(), #{realm => Uri})
    ).

%% Release 1.2 accepted any positive integer for a realm budget's `rate` and
%% `capacity`, and its bucket took rates up to 10^9 a second. A realm stored
%% then, in today's record form, with a `rate` past 1,000,000 or a `capacity`
%% past 4,611,686,018 must read back at those bounds: a bucket refuses the
%% stored numbers, so every check naming the realm would raise. The realm is
%% planted bypassing the validator. Covers `lookup_rate_limit/1`, `fetch/1`, a
%% shared check, a session's limiter, the next update storing the migrated
%% budgets, and the validator accepting them; a budget within the bounds
%% reading back unchanged is `lookup_rate_limit_answers_as_lookup_does`.
budget_past_the_bounds_migrates_to_them(_) ->
    Uri = gen_uri(),
    Stored = #{
        http => #{per_caller => #{rate => 2_000_000, capacity => 100}},
        message => #{
            enabled => true,
            total => #{rate => 1_000_000_000, capacity => 1 bsl 62}
        }
    },
    Migrated = #{
        http => #{per_caller => #{rate => 1_000_000, capacity => 100}},
        message => #{
            enabled => true,
            total => #{rate => 1_000_000, capacity => 4_611_686_018}
        }
    },
    Release12 =
        {realm, Uri, <<"1.2">>, false, undefined, false, undefined, true,
            [<<"anonymous">>], true, undefined, #{}, #{}, #{}, #{}, Stored},
    Table = bondy_namespace_catalog:table(?BONDY_DB_REALM_TAB),
    ok = bondy_db:apply(Table, <<>>, Uri, {set, Release12}),

    ?assertEqual({ok, Migrated}, bondy_realm:lookup_rate_limit(Uri)),
    ?assertEqual(
        Migrated,
        maps:get(rate_limit, bondy_realm:to_external(bondy_realm:fetch(Uri)))
    ),
    Dims = #{realm => Uri},
    ?assertEqual(ok, bondy_rate_limit:do_throttle(http, key(), Dims)),
    ?assertEqual(
        [realm_total],
        bondy_rate_limit:session_scopes(
            bondy_rate_limit:new_session_limiter(Dims)
        )
    ),

    _ = bondy_realm:update(Uri, #{description => <<"updated">>}),
    {ok, {Written, _}} = bondy_db:read(Table, <<>>, Uri),
    ?assertEqual(Migrated, element(16, Written)),
    _ = bondy_realm:update(Uri, #{rate_limit => Migrated}),
    ?assertEqual({ok, Migrated}, bondy_realm:lookup_rate_limit(Uri)).

%% `bondy_realm:lookup_rate_limit/1`, which the realm scope reads on every
%% check, answers as `lookup/1` does: the budgets of a realm that sets them,
%% `undefined` for one that does not, `not_found` for an unknown realm (in any
%% case of its URI), and the migrated value for a realm stored in its older
%% form, read before anything else migrates it.
lookup_rate_limit_answers_as_lookup_does(_) ->
    Set = gen_uri(),
    RateLimit = #{http => #{per_caller => #{rate => 1, capacity => 1}}},
    _ = bondy_realm:create(#{uri => Set, rate_limit => RateLimit}),
    {ok, #{http := #{per_caller := #{rate := 1, capacity := 1}}}} =
        bondy_realm:lookup_rate_limit(Set),
    ?assertEqual(
        bondy_realm:lookup_rate_limit(Set),
        bondy_realm:lookup_rate_limit(string:uppercase(Set))
    ),
    Unset = gen_uri(),
    _ = bondy_realm:create(#{uri => Unset}),
    ?assertEqual({ok, undefined}, bondy_realm:lookup_rate_limit(Unset)),
    ?assertEqual(
        {error, not_found}, bondy_realm:lookup_rate_limit(gen_uri())
    ),
    Older = gen_uri(),
    Old =
        {realm, Older, <<"pre rate_limit">>, false, undefined, false, undefined,
            true, [<<"anonymous">>], true, undefined, #{}, #{}, #{}, #{}},
    Table = bondy_namespace_catalog:table(?BONDY_DB_REALM_TAB),
    ok = bondy_db:apply(Table, <<>>, Older, {set, Old}),
    ?assertEqual({ok, undefined}, bondy_realm:lookup_rate_limit(Older)),
    ?assertEqual(Older, bondy_realm:uri(bondy_realm:fetch(Older))).

%% Every API Gateway and MCP request names a realm, so its check must not read
%% the realm store each time, rate limited or not. Counts this process's
%% `bondy_db:read/3` calls over 100 checks after the first, for a realm without
%% budgets and one with them: none may read. Does not cover what drops a realm
%% from the view, which is `changed_realm_budget_applies_to_a_live_caller`,
%% `a_merge_reaches_the_realm_budgets` and
%% `a_snapshot_install_reaches_the_realm_budgets`.
a_realm_check_reads_the_store_once_per_change(_) ->
    Without = gen_uri(),
    _ = bondy_realm:create(#{uri => Without}),
    With = gen_uri(),
    _ = bondy_realm:create(#{
        uri => With,
        rate_limit => #{http => #{per_caller => #{rate => 1, capacity => 500}}}
    }),
    [
        begin
            Dims = #{realm => Uri},
            ok = bondy_rate_limit:throttle(http, key(), Dims),
            ?assertEqual(
                0,
                store_reads(fun() ->
                    [
                        ok = bondy_rate_limit:throttle(http, key(), Dims)
                     || _ <- lists:seq(1, 100)
                    ]
                end),
                Uri
            )
        end
     || Uri <- [Without, With]
    ].

%% The realm dimension comes from the request: a WAMP HELLO or an MCP path can
%% name any URI, in any case. Only realms that exist are remembered, once each
%% whatever the case of the URI, so requests cannot grow the node's memory.
only_known_realms_are_remembered(_) ->
    Known = gen_uri(),
    _ = bondy_realm:create(#{uri => Known}),
    ok = bondy_rate_limit:forget_realm_budgets(),
    [
        ok = bondy_rate_limit:throttle(auth, key(), #{realm => Uri})
     || Uri <-
            [Known, string:uppercase(Known)] ++
                [gen_uri() || _ <- lists:seq(1, 50)]
    ],
    ?assertEqual([Known], bondy_rate_limit:remembered_realms()).

%% A peer's change to a realm, merged by anti-entropy, drops the realm from the
%% view. The merge event is published directly, as the replay path does.
a_merge_reaches_the_realm_budgets(_) ->
    Uri = remembered_realm(),
    ok = bondy_oplog_core:publish_merge(
        realm_ns(), <<0, Uri/binary>>, 0, {set, changed}, unchanged
    ),
    ?assertEqual(ok, await_forgotten(Uri)).

%% The reactor hands a merge's other reactions to its worker pool, which drops
%% them when no worker can take them. Dropping the realm from the view must not
%% depend on a worker: every worker is suspended while the merge arrives.
a_merge_reaches_the_realm_budgets_without_a_reactor_worker(_) ->
    Uri = remembered_realm(),
    Workers = [Pid || {_, Pid} <- gproc_pool:active_workers(aae_reactor_pool)],
    [_ | _] = Workers,
    ok = lists:foreach(fun sys:suspend/1, Workers),
    try
        ok = bondy_oplog_core:publish_merge(
            realm_ns(), <<0, Uri/binary>>, 0, {set, changed}, unchanged
        ),
        ?assertEqual(ok, await_forgotten(Uri))
    after
        ok = lists:foreach(fun sys:resume/1, Workers)
    end.

%% A snapshot install replaces the realm table wholesale and names no realm,
%% so it drops every realm from the view.
a_snapshot_install_reaches_the_realm_budgets(_) ->
    A = remembered_realm(),
    B = remembered_realm(),
    ok = bondy_oplog_core:publish_bootstrap(realm_ns(), <<>>),
    ?assertEqual(ok, await_forgotten(A)),
    ?assertEqual(ok, await_forgotten(B)).

%% A check that read the budgets before a change and stores them after the
%% change dropped the realm must not leave them in the view: the change takes
%% effect for every later check. The three steps run in this order here; a
%% real check interleaves them with the change by chance.
a_fill_that_races_a_change_is_discarded(_) ->
    Uri = gen_uri(),
    _ = bondy_realm:create(#{uri => Uri}),
    Ticket = bondy_rate_limit:realm_budgets_ticket(),
    ok = bondy_rate_limit:forget_realm_budgets(Uri),
    ok = bondy_rate_limit:remember_realm_budgets(Uri, undefined, Ticket),
    ?assertNot(lists:member(Uri, bondy_rate_limit:remembered_realms())).

%% A realm in the view, after a check that names it.
remembered_realm() ->
    Uri = gen_uri(),
    _ = bondy_realm:create(#{uri => Uri}),
    ok = bondy_rate_limit:throttle(http, key(), #{realm => Uri}),
    true = lists:member(Uri, bondy_rate_limit:remembered_realms()),
    Uri.

realm_ns() ->
    bondy_db:namespace(bondy_namespace_catalog:table(?BONDY_DB_REALM_TAB)).

%% Waits until the node's view of realm budgets no longer holds `Uri`: the
%% change event has reached it.
await_forgotten(Uri) ->
    await_forgotten(Uri, 100).

await_forgotten(Uri, 0) ->
    error({still_remembered, Uri});
await_forgotten(Uri, N) ->
    case lists:member(Uri, bondy_rate_limit:remembered_realms()) of
        false ->
            ok;
        true ->
            ok = timer:sleep(50),
            await_forgotten(Uri, N - 1)
    end.

%% The number of `bondy_db:read/3` calls `Fun` makes in this process.
store_reads(Fun) ->
    MFA = {bondy_db, read, 3},
    1 = erlang:trace(self(), true, [call]),
    1 = erlang:trace_pattern(MFA, true, [call_count]),
    try
        _ = Fun(),
        {call_count, N} = erlang:trace_info(MFA, call_count),
        N
    after
        _ = erlang:trace_pattern(MFA, false, [call_count]),
        _ = erlang:trace(self(), false, [call])
    end.

%% `to_external/1` exposes the property when set and omits the key when
%% not — the shape the admin APIs project.
property_is_projected_externally(_) ->
    Uri1 = gen_uri(),
    RateLimit = #{auth => #{per_caller => #{rate => 3, capacity => 9}}},
    _ = bondy_realm:create(#{uri => Uri1, rate_limit => RateLimit}),
    ?assertEqual({ok, RateLimit}, bondy_realm:lookup_rate_limit(Uri1)),
    ?assertMatch(#{rate_limit := RateLimit}, bondy_realm:to_external(Uri1)),

    Uri2 = gen_uri(),
    _ = bondy_realm:create(#{uri => Uri2}),
    ?assertNot(maps:is_key(rate_limit, bondy_realm:to_external(Uri2))).

%% =============================================================================
%% LISTENER scope for HTTP-era WAMP sessions (longpoll / SSE)
%%
%% These two are the wire falsifiers for the listener dimension of the
%% per-session MESSAGE chain on HTTP transports: a session opened through
%% the longpoll (resp. SSE) handler on `api_gateway_http' must draw from
%% that listener's `message' budget. Node scope is off (per-testcase),
%% and no realm budget is set, so the ONLY link that can refuse the third
%% throttled verb is the listener's. A chain that resolves empty admits the
%% third SUBSCRIBE — the exact assertion below.
%% =============================================================================

longpoll_session_draws_from_the_listener_message_budget(_) ->
    with_listener_message_budget(fun(RealmUri) ->
        Base = "http://127.0.0.1:18080/wamp/longpoll",
        {ok, 200, _, OpenRef} = hackney:request(
            post,
            Base ++ "/open",
            [{<<"content-type">>, <<"application/json">>}],
            json:encode(#{<<"protocols">> => [<<"wamp.2.json">>]}),
            []
        ),
        {ok, OpenBody} = hackney:body(OpenRef),
        #{<<"transport">> := TransportId} = json:decode(OpenBody),
        Send = fun(Msg) ->
            {ok, 202, _, SRef} = hackney:request(
                post,
                Base ++ "/" ++ binary_to_list(TransportId) ++ "/send",
                [{<<"content-type">>, <<"application/json">>}],
                json:encode(Msg),
                []
            ),
            {ok, _} = hackney:body(SRef),
            ok
        end,
        Recv = fun() ->
            {ok, 200, _, RRef} = hackney:request(
                post,
                Base ++ "/" ++ binary_to_list(TransportId) ++ "/receive",
                [{<<"content-type">>, <<"application/json">>}],
                <<>>,
                []
            ),
            {ok, RBody} = hackney:body(RRef),
            json:decode(RBody)
        end,
        %% HELLO -> WELCOME
        ok = Send([1, RealmUri, #{<<"roles">> => #{<<"subscriber">> => #{}}}]),
        ?assertMatch([2 | _], Recv()),
        exhaust_message_budget(Send, Recv)
    end).

%% A live WAMP session picks up a raised listener `message` budget within the
%% 5-second refresh period. After its capacity of 2 is spent, the capacity is
%% raised to 4 and the case waits past one period: four SUBSCRIBEs are then
%% admitted and the fifth refused. A session that kept its first limits would
%% refuse the third (its bucket refills to 2), and a session that did not keep
%% the refreshed limiter would make a new bucket per message and refuse none.
live_session_follows_a_changed_listener_message_budget(_) ->
    with_listener_message_budget(fun(RealmUri) ->
        {Send, Recv} = longpoll_session(RealmUri),
        exhaust_message_budget(Send, Recv),
        ok = bondy_config:set(
            [api_gateway_http, rate_limit],
            #{message => #{rate => 1, capacity => 4}}
        ),
        ok = timer:sleep(5100),
        [
            begin
                ok = Send([
                    32,
                    Id,
                    #{},
                    <<"com.test.live.", (integer_to_binary(Id))/binary>>
                ]),
                ?assertMatch([33, Id | _], Recv())
            end
         || Id <- [10, 11, 12, 13]
        ],
        ok = Send([32, 14, #{}, <<"com.test.live.e">>]),
        ?assertMatch(
            [8, 32, 14, _, <<"wamp.error.unavailable">> | _], Recv()
        )
    end).

%% @private
%% Opens a long-poll transport, establishes a session on `RealmUri`, and
%% returns its send and receive funs.
longpoll_session(RealmUri) ->
    Base = "http://127.0.0.1:18080/wamp/longpoll",
    {ok, 200, _, OpenRef} = hackney:request(
        post,
        Base ++ "/open",
        [{<<"content-type">>, <<"application/json">>}],
        json:encode(#{<<"protocols">> => [<<"wamp.2.json">>]}),
        []
    ),
    {ok, OpenBody} = hackney:body(OpenRef),
    #{<<"transport">> := TransportId} = json:decode(OpenBody),
    Path = Base ++ "/" ++ binary_to_list(TransportId),
    Send = fun(Msg) ->
        {ok, 202, _, SRef} = hackney:request(
            post,
            Path ++ "/send",
            [{<<"content-type">>, <<"application/json">>}],
            json:encode(Msg),
            []
        ),
        {ok, _} = hackney:body(SRef),
        ok
    end,
    Recv = fun() ->
        {ok, 200, _, RRef} = hackney:request(
            post,
            Path ++ "/receive",
            [{<<"content-type">>, <<"application/json">>}],
            <<>>,
            []
        ),
        {ok, RBody} = hackney:body(RRef),
        json:decode(RBody)
    end,
    ok = Send([1, RealmUri, #{<<"roles">> => #{<<"subscriber">> => #{}}}]),
    ?assertMatch([2 | _], Recv()),
    {Send, Recv}.

sse_session_draws_from_the_listener_message_budget(_) ->
    with_listener_message_budget(fun(RealmUri) ->
        Base = "http://127.0.0.1:18080/wamp/sse",
        {ok, 200, _, OpenRef} = hackney:request(
            post,
            Base ++ "/open",
            [{<<"content-type">>, <<"application/json">>}],
            json:encode(#{<<"protocols">> => [<<"wamp.2.json.sse">>]}),
            []
        ),
        {ok, OpenBody} = hackney:body(OpenRef),
        #{<<"transport">> := TransportId} = json:decode(OpenBody),
        Send = fun(Msg) ->
            {ok, 202, _, SRef} = hackney:request(
                post,
                Base ++ "/" ++ binary_to_list(TransportId) ++ "/send",
                [{<<"content-type">>, <<"application/json">>}],
                json:encode(Msg),
                []
            ),
            {ok, _} = hackney:body(SRef),
            ok
        end,
        %% SSE replies stream over the held GET; reading them through the
        %% shared transport session instead keeps the case focused on the
        %% SSE handler's OPEN seat (the one that threads the listener).
        Pid = bondy_http_transport_session:whereis(TransportId),
        ?assert(is_pid(Pid)),
        %% The session returns a synchronous reply as bytes and a queued
        %% message as a record. SUBSCRIBED is a queued message on this
        %% transport; WELCOME and the ERROR are replies.
        Recv = fun() ->
            case bondy_http_transport_session:poll_receive(Pid, 5000) of
                {ok, {replies, [Bin | _]}} ->
                    json:decode(Bin);
                {ok, {messages, [Msg | _]}} ->
                    json:decode(
                        iolist_to_binary(bondy_wamp_encoding:encode(Msg, json))
                    )
            end
        end,
        ok = Send([1, RealmUri, #{<<"roles">> => #{<<"subscriber">> => #{}}}]),
        ?assertMatch([2 | _], Recv()),
        exhaust_message_budget(Send, Recv)
    end).

%% @private
%% Configures `message' rate 1/capacity 2 on the `api_gateway_http'
%% listener (the CT node's longpoll/SSE listener), creates a
%% security-disabled realm, runs `Fun(RealmUri)', and restores the
%% listener config whatever happens.
with_listener_message_budget(Fun) ->
    Saved = bondy_config:get([api_gateway_http, rate_limit], undefined),
    ok = bondy_config:set(
        [api_gateway_http, rate_limit],
        #{message => #{rate => 1, capacity => 2}}
    ),
    Uri = <<"com.test.", (gen_uri())/binary>>,
    _ = bondy_realm:create(Uri),
    ok = bondy_realm:disable_security(Uri),
    try
        Fun(Uri)
    after
        ok = bondy_config:set([api_gateway_http, rate_limit], Saved)
    end.

%% @private
%% With capacity 2, the first two SUBSCRIBEs are admitted and the third
%% must come back as a WAMP ERROR for SUBSCRIBE (code 8/32) with
%% `wamp.error.unavailable' — refused by the listener link, the only
%% enabled one.
exhaust_message_budget(Send, Recv) ->
    ok = Send([32, 1, #{}, <<"com.test.topic.a">>]),
    ?assertMatch([33, 1 | _], Recv()),
    ok = Send([32, 2, #{}, <<"com.test.topic.b">>]),
    ?assertMatch([33, 2 | _], Recv()),
    ok = Send([32, 3, #{}, <<"com.test.topic.c">>]),
    ?assertMatch(
        [8, 32, 3, _, <<"wamp.error.unavailable">> | _], Recv()
    ).

-doc """
A refused check adds one to `bondy_rate_limited_total` and writes no log event,
so a flood the limiter refuses costs no logging. The primary level is forced to
`all`, so the case does not depend on how the harness configured logging. It
covers a node-scope `http` refusal; the `message` path goes through
`allow_session/1`, which counts the same way.
""".
a_refusal_is_counted_not_logged(_) ->
    ok = bondy_config:set([security, rate_limit], #{
        enabled => true, http => #{rate => 1, capacity => 1}
    }),
    Labels = [http, node],
    Before = denials(Labels),
    #{level := Primary} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, all),
    ok = logger:add_handler(?FUNCTION_NAME, ?MODULE, #{
        config => #{pid => self()}
    }),
    K = key(),
    try
        ?assertEqual(ok, bondy_rate_limit:throttle(http, K, #{})),
        ?assertEqual(throttled, bondy_rate_limit:throttle(http, K, #{})),
        ?assertEqual(Before + 1, denials(Labels)),
        receive
            {rate_limit_logged, Event} -> ct:fail({logged, Event})
        after 0 -> ok
        end
    after
        ok = logger:remove_handler(?FUNCTION_NAME),
        ok = logger:set_primary_config(level, Primary)
    end.

denials(Labels) ->
    case prometheus_counter:value(bondy_rate_limited_total, Labels) of
        undefined -> 0;
        N -> N
    end.

%% logger handler callback: forwards events that `bondy_rate_limit` logs, and
%% nothing else, to the test process.
log(#{meta := #{mfa := {bondy_rate_limit, _, _}}} = Event, #{
    config := #{pid := Pid}
}) ->
    Pid ! {rate_limit_logged, Event},
    ok;
log(_Event, _Config) ->
    ok.
