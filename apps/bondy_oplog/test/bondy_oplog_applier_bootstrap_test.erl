%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================
%%
%% The catalogue-snapshot install path writes cell frames straight into the
%% projection and emits no per-cell merge event, so a table whose reactor
%% DERIVES state from that projection would never be told it arrived. It is
%% announced once per install instead
%% (`bondy_oplog_core:publish_bootstrap/2`).
%%
%% These pin that an install reaches a subscriber, and that a table which did
%% not opt in stays silent. When and how often an install announces is pinned
%% on real nodes by
%% `bondy_registry_rib_restart_SUITE:bootstrap_announces_once_per_install/1`.

-module(bondy_oplog_applier_bootstrap_test).

-include_lib("eunit/include/eunit.hrl").

-define(BUCKET, <<"announced_table">>).

%% =============================================================================
%% The wiring: a snapshot install actually reaches a subscriber
%% =============================================================================
%%
%% End to end, from `bondy_oplog_applier:rederive_projection_sync/2` through
%% `commit_stage/4` and the dispatcher to a live subscriber.
%%
%% WHY HERE RATHER THAN IN THE CLUSTER SUITE. `bondy_registry_rib_restart_SUITE`
%% asserts this for the EPHEMERAL registry tables, but its durable half is only
%% an obligation check: a wiped node acquires `main` through the pre-existing
%% op-based path, which published before any of this existed, so that assertion
%% would pass on unfixed code. Compacting the survivor to force the snapshot
%% path was tried and did not move it. Driving the install directly is
%% table-agnostic — it holds for durable and ephemeral alike by construction —
%% so the guard no longer depends on which recovery path a cluster happens to
%% take.

install_wiring_test_() ->
    {setup, fun setup/0, fun cleanup/1, [
        {timeout, 60, fun install_announces_to_subscribers/0},
        {timeout, 60, fun install_without_publish_ns_is_silent/0}
    ]}.

setup() ->
    {ok, _} = application:ensure_all_started(bondy_db),
    bondy_oplog_sync_scheduler:set_dispatch(undefined),
    bondy_oplog_gc_scheduler:set_trigger(undefined),
    ok.

cleanup(_) ->
    _ = [bondy_oplog:stop_instance(I) || I <- bondy_oplog:list_instances()],
    ok.

install_announces_to_subscribers() ->
    {_SrcId, Cells} = seeded_snapshot(),
    {TgtNs, TgtApplier} = target(#{publish_ns_opt => true}),

    {ok, _Ref} = bondy_oplog_core:subscribe(TgtNs, all),
    {ok, Counts} = bondy_oplog_test_helpers:applier_install(TgtApplier, Cells),
    ?assert(maps:get(installed, Counts) > 0),

    receive
        {bondy_oplog_core_bootstrap_event, TgtNs, ?BUCKET} ->
            ok
    after 5000 ->
        error(
            {no_bootstrap_event,
                "a snapshot install of a publish => true table must announce "
                "itself; nothing else on that path emits an event"}
        )
    end.

%% A table that did not opt in has no subscribers to tell, and must not
%% manufacture traffic for them.
install_without_publish_ns_is_silent() ->
    {_SrcId, Cells} = seeded_snapshot(),
    {TgtNs, TgtApplier} = target(#{publish_ns_opt => false}),

    {ok, _Ref} = bondy_oplog_core:subscribe(TgtNs, all),
    {ok, Counts} = bondy_oplog_test_helpers:applier_install(TgtApplier, Cells),
    ?assert(maps:get(installed, Counts) > 0),

    receive
        {bondy_oplog_core_bootstrap_event, _, _} = M ->
            error({unexpected_bootstrap_event, M})
    after 500 ->
        ok
    end.

%% @private
%% A source instance holding two cells, and the whole-shard snapshot of it —
%% the same shape a peer ships during a bootstrap.
seeded_snapshot() ->
    Id = mk_id(<<"src">>),
    Ns = binary_to_atom(<<"bootsrc_", Id/binary>>, utf8),
    _ = register_shard(Ns, Id, #{}),
    {ok, _} = bondy_oplog:start_instance(Id, #{
        applier => #{
            cell_apply_target => {Ns, primary, 0},
            cell_apply_bucket => ?BUCKET
        }
    }),
    _ = bondy_oplog:append(
        Id, {cell_apply, ?BUCKET, <<"k1">>, {set, 5, <<"v1">>}}
    ),
    _ = bondy_oplog:append(
        Id, {cell_apply, ?BUCKET, <<"k2">>, {set, 6, <<"v2">>}}
    ),
    ok = bondy_oplog_test_projection:drain(Id),
    {Id, pull_snapshot(Id)}.

%% @private
%% A fresh instance to install onto, with or without the `publish => true`
%% opt-in expressed as the shard entry's `publish_ns`.
target(#{publish_ns_opt := WantPublish}) ->
    Id = mk_id(<<"tgt">>),
    Ns = binary_to_atom(<<"boottgt_", Id/binary>>, utf8),
    Extra =
        case WantPublish of
            true -> #{publish_ns => Ns};
            false -> #{}
        end,
    _ = register_shard(Ns, Id, Extra),
    {ok, _} = bondy_oplog:start_instance(Id, #{
        applier => #{
            cell_apply_target => {Ns, primary, 0},
            cell_apply_bucket => ?BUCKET
        }
    }),
    {Ns, bondy_oplog_registry:applier_pid(Id)}.

%% @private
register_shard(NS, Id, Extra) ->
    {ok, Cache} = bondy_oplog_cache_ets:init(NS, primary, 0, #{}),
    {ok, Proj} = bondy_oplog_projection_ets:open(NS, primary, 0, #{}),
    Config = maps:merge(
        #{
            shard_count => 1,
            cache_adapter => bondy_oplog_cache_ets,
            cache_handle => Cache,
            projection_adapter => bondy_oplog_projection_ets,
            projection_handle => Proj,
            fold_module => lww_register,
            overlay => disabled,
            instance_id => Id,
            cell_apply_bucket => ?BUCKET
        },
        Extra
    ),
    ok = bondy_oplog_core_registry:register(NS, primary, 0, Config),
    {Cache, Proj}.

%% @private
pull_snapshot(Id) ->
    {ok, {_W, Cursor, _}} = bondy_oplog_catalogue_snapshot:init(Id),
    pull_snapshot_loop(Id, Cursor, []).

%% @private
pull_snapshot_loop(Id, Cursor, Acc) ->
    case bondy_oplog_catalogue_snapshot:next(Id, Cursor) of
        {ok, {batch, {NextCursor, Cells}}} ->
            pull_snapshot_loop(Id, NextCursor, Acc ++ Cells);
        {ok, {done, Cells}} ->
            Acc ++ Cells
    end.

%% @private
mk_id(Prefix) ->
    N = integer_to_binary(erlang:unique_integer([positive, monotonic])),
    <<Prefix/binary, "_", N/binary>>.
