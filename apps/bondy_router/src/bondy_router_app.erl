%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_router_app).
-moduledoc """
The `application` behaviour implementation for the Bondy OTP application.

Handles startup and shutdown: initialising configuration, starting
dependencies (`tuplespace`, Partisan, `bondy_db`), the supervision tree and the
network listeners, and tearing them down gracefully on stop.
""".
-behaviour(application).
-include_lib("kernel/include/logger.hrl").
-include("bondy.hrl").

-export([is_ready/0]).
-export([prep_stop/1]).
-export([start/2]).
-export([status/0]).
-export([stop/0]).
-export([stop/1]).
-export([vsn/0]).

-ifdef(TEST).
-export([peer_plane_gate/1]).
%% The degraded-boot branch cannot be reached through `start/2` without a
%% real storage substrate and a poisoned data directory; exposing the
%% dispatch lets the branch be pinned directly.
-export([start_services/1]).
-endif.

%% =============================================================================
%% API
%% =============================================================================

-doc """
A convenience function. Calls `init:stop/0`.
""".
stop() ->
    init:stop().

status() ->
    #{
        vsn => vsn(),
        status => bondy_config:get(status)
    }.

-doc """
Whether this node should be sent traffic.

The single readiness oracle: `bondy_admin_ready_http_handler` (`/ready`) and
the `bondy_node_ready` Prometheus gauge both answer from here, so a load
balancer and a dashboard read the same answer for a node.

Four independent conditions, each read from exactly one source:

1. **Boot finished.** `start_normal_listeners/0` sets the status to `ready`
   once the client listeners are up. On a degraded boot
   (`start_services(failed)`) that step never runs, so the status stays
   `initialising`.
2. **The durable `main` DB opened.** Read from
   `bondy_namespace_catalog:main_status/0`, NOT from the alarm that mirrors
   it: the status is `persistent_term`-backed and survives an
   `alarm_handler` crash, the alarm set does not (`bondy_event_handler_watcher`
   re-installs the handler with `[]` and `bondy_alarm_handler:init/1` then
   starts empty).
3. **Every kept shard instance is running.**
   `bondy_oplog_instance_keeper:not_running/0` is empty. An instance whose
   subtree has stopped leaves its tables unavailable on this node until the
   keeper starts it again, however many restarts that takes. Read from the
   keeper's table, not from the `bondy_oplog_instance_down` alarm that mirrors
   it, for the same reason as the second condition
   (`bondy_router_app_readiness_test:a_kept_instance_not_running_is_not_ready/0`).
4. **No alarm asks for the node to be drained.** Any active alarm carrying
   `affects_ready => true`. This is a per-alarm declaration and not a severity
   threshold — see `bondy_alarm_handler`.

A degraded boot fails the first two conditions; the second is what keeps the
answer right should boot ever be allowed to complete on a failed store.
Pinned end-to-end by `bondy_degraded_boot_SUITE` (a poisoned `main`
directory and a healthy control node).
""".
-spec is_ready() -> boolean().

is_ready() ->
    bondy_config:get(status, undefined) == ready andalso
        bondy_namespace_catalog:main_status() =/= failed andalso
        bondy_oplog_instance_keeper:not_running() =:= [] andalso
        not bondy_alarm_handler:affects_ready().

-spec vsn() -> list().
vsn() ->
    bondy_config:get(vsn, "undefined").

%% =============================================================================
%% APPLICATION BEHAVIOUR CALLBACKS
%% =============================================================================

-doc """
Application behaviour callback.
""".
start(_Type, Args) ->
    %% We initialise the Bondy config, we need to make this call before
    %% starting tuplespace, partisan and bondy_db. This is because we are
    %% modifying their application environments.
    ok = bondy_config:init(Args),
    maybe
        ok ?= start_probe_listeners(),
        start_substrate_and_services()
    end.

%% @private
start_substrate_and_services() ->
    {ok, _} = application:ensure_all_started(tuplespace, permanent),

    %% The gate runs before Partisan starts, so a node that it refuses never
    %% opens the peer listener. `bondy_config:init/1` configured Partisan, so
    %% the listen addresses are already known.
    ok = guard_peer_plane(),

    ok = guard_left_data(),

    %% A standalone node never starts Partisan, so it opens no cluster port
    %% (bondy_cluster_standalone_SUITE).
    ok = maybe_start_partisan(bondy_cluster:enabled()),

    %% When oplog anti-entropy is enabled, wire the sync
    %% scheduler to Partisan BEFORE the substrate starts, so it reads the
    %% peer source / transport from app env at init.
    ok = maybe_setup_oplog_replication(),

    %% Start the bondy_db storage substrate (pulls in bondy_oplog, bondy_mst and
    %% leveled). Nothing reads from it yet: `bondy_namespace_catalog`, a child
    %% of `bondy_router_sup`, opens the databases and their tables.
    {ok, _} = application:ensure_all_started(bondy_db, permanent),

    ok = logger:update_primary_config(#{
        metadata => #{
            node => partisan:node(),
            router_vsn => vsn()
        }
    }),

    %% Load every module of every application loaded so far, BEFORE the
    %% supervisor starts anything that decodes wire bytes with
    %% `binary_to_term/2` `[safe]' (the bridge relay dials during
    %% bondy_router_sup startup). `[safe]' refuses atoms absent from the atom
    %% table, and the interactive code loader interns a module's atoms only
    %% when the module loads, so an unloaded module's atoms would bounce every
    %% decode. In a release the start.script loads all apps first. Falsifier:
    %% `bondy_bridge_relay_rpc_SUITE:boot_loads_every_app_module'.
    ok = ensure_app_modules_loaded(),

    %% Before the supervisor, whose children can open sessions on a realm.
    ok = bondy_rate_limit:init(),

    case bondy_router_sup:start_link() of
        {ok, Pid} ->
            maybe
                %% Please do not change the order of this function calls
                %% unless, of course, you know exactly what you are doing.
                ok ?= setup_commons(),
                ok ?= bondy_sysmon_handler:add_handler(),
                ok ?= bondy_router_worker:start_pool(),
                ok ?= setup_event_handlers(),
                ok ?= start_services(bondy_namespace_catalog:main_status()),
                {ok, Pid}
            else
                {error, _} = Error ->
                    Error
            end;
        Error ->
            Error
    end.

-doc """
Application behaviour callback.
""".
prep_stop(_State) ->
    ok = bondy_config:set(status, shutting_down),

    ok = suspend_listeners(),

    %% We ask the router to shutdown.
    %% This will send a goodbye to all sessions
    ?LOG_NOTICE(#{
        description => "Shutting down all existing client sessions."
    }),
    ok = bondy_router:pre_stop(),

    %% The listeners accept nothing new, so the wait ends when the last
    %% client connection closes, and at the grace period at the latest.
    Secs = bondy_config:get(shutdown_grace_period, 5),
    ?LOG_NOTICE(#{
        description => "Waiting for the client connections to close",
        grace_period_secs => Secs
    }),
    Deadline = erlang:monotonic_time(millisecond) + timer:seconds(Secs),
    case bondy_listener_manager:await_closed(normal, timer:seconds(Secs)) of
        ok ->
            await_retraction(Deadline);
        {timeout, Open} ->
            ?LOG_NOTICE(#{
                description =>
                    "The grace period ended with client connections open",
                connections => Open
            })
    end,

    %% We remove all session and their registrations and subscriptions, also
    %% broadcasting those to the other nodes.
    ok = bondy_router:stop(),

    ok = maybe_leave(),

    ok = stop_listeners().

-doc """
Application behaviour callback.
""".
stop(_State) ->
    %% The `early' listeners, which `prep_stop/1' deliberately left running so
    %% that liveness, readiness and metrics kept answering for the whole grace
    %% period. Nothing is left to drain by the time this runs, so releasing
    %% their sockets — and, for the internal admin listener, unlinking its
    %% socket file — is the last thing to do rather than the first.
    ok = bondy_listener_manager:stop_probes(),
    ?LOG_NOTICE(#{description => "Shutdown finished"}),
    ok.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% See the call site in start/2 for why. A module that fails to load
%% keeps its atoms out of the atom table, silently reinstating the
%% `[safe]'-refusal hazard for terms naming them — logged rather than
%% fatal, because an unloadable module in an otherwise working node is
%% not worth refusing to boot over.
ensure_app_modules_loaded() ->
    Modules = lists:append([
        Mods
     || {App, _, _} <- application:loaded_applications(),
        {ok, Mods} <- [application:get_key(App, modules)]
    ]),
    case code:ensure_modules_loaded(Modules) of
        ok ->
            ok;
        {error, Errors} ->
            ?LOG_WARNING(#{
                description =>
                    "Some application modules failed to load. Atoms "
                    "named only by those modules are not interned, so "
                    "peer messages carrying them will be refused by "
                    "[safe] wire decodes (e.g. the bridge relay).",
                errors => Errors
            }),
            ok
    end.

%% @private
setup_commons() ->
    ok.

%% @private
%% Peer-plane safety gate. Refuses to start a clustered node whose peer
%% listener admits a peer that has not authenticated, whatever address the
%% listener binds. The peer listener runs code for any peer it admits: it
%% decodes each frame and delivers it to a local process.
%%
%% `partisan_peer_auth:authenticates_peers/0` is the definition of an
%% authenticated peer plane: peer authentication is required, or TLS verifies
%% a certificate in both roles. It reads the configuration of this node only.
%% It does not check that the trusted certificate authority is private.
%%
%% A standalone node starts no listener and is never gated.
guard_peer_plane() ->
    Input = #{
        clustered => bondy_cluster:enabled(),
        authenticated => partisan_peer_auth:authenticates_peers()
    },
    case peer_plane_gate(Input) of
        ok ->
            ok;
        refuse ->
            ?LOG_ERROR(#{
                description =>
                    "Refusing to start: clustering is on and the cluster "
                    "peer listener admits peers that have not authenticated. "
                    "Anyone who can reach the peer port could run commands "
                    "on this node. Set cluster.peer_auth.methods "
                    "and the key of the method on every node; or set "
                    "cluster.tls.enabled = on with "
                    "cluster.tls.{server,client}.verify = verify_peer and a "
                    "private cluster CA; or set cluster.enabled = off for a "
                    "node that runs alone.",
                listen_addrs => partisan_config:listen_addrs(),
                peer_auth_methods => partisan_peer_auth:methods()
            }),
            error({insecure_cluster_peer_plane, unauthenticated_peers})
    end.

%% @private
%% The left marker means this node left the cluster and kept its data (see
%% `maybe_leave/0`). A standalone node never joins, so it may use the data; the
%% marker stays and refuses the start once clustering is on again.
guard_left_data() ->
    Path = left_marker_path(),
    case bondy_cluster:enabled() andalso filelib:is_regular(Path) of
        false ->
            ok;
        true ->
            ?LOG_ERROR(#{
                description =>
                    "Refusing to start: this node left the cluster, or stopped "
                    "while leaving, and still holds its data. The cluster may "
                    "have "
                    "reclaimed history this node has not seen, and a return "
                    "with this data can leave the node and the cluster "
                    "refusing each other's snapshots. If another member is "
                    "running, empty platform_data_dir and start this node: it "
                    "installs a snapshot from that member. If every node "
                    "refuses, the cluster stopped together: delete the marker "
                    "on the one node whose data to keep, start it, then empty "
                    "and start the others. Keep cluster.automatic_leave off "
                    "on a node that restarts with its data.",
                marker => Path
            }),
            error({left_cluster_with_data, Path})
    end.

%% @private
%% Pure verdict for the peer-plane gate. `clustered` is `cluster.enabled`;
%% `authenticated` whether the listener admits only peers that have
%% authenticated.
-spec peer_plane_gate(#{clustered := boolean(), authenticated := boolean()}) ->
    ok | refuse.

peer_plane_gate(#{clustered := false}) ->
    ok;
peer_plane_gate(#{clustered := true, authenticated := true}) ->
    ok;
peer_plane_gate(#{clustered := true, authenticated := false}) ->
    refuse.

%% @private
%% Brings up everything above the storage substrate, in one of two shapes
%% depending on whether the durable `main` DB opened.
%%
%% `failed` is the degraded boot: it mounts the early listeners' routes, which
%% serve the liveness and readiness probes, and nothing else. That is the
%% RULE for where a new boot step belongs — NOT "does it touch durable
%% tables", which is not true of every step skipped here:
%% `init_registry_indices/0` rebuilds from the
%% registry tables, which are provisioned independently of `main` and can be
%% healthy while it is not. A node serving no traffic has no use for them.
%%
%% Terminating the application instead would take down the whole diagnostic
%% surface the degraded boot exists to preserve. `bondy_config:get(status)`
%% is left at `initialising` because only `start_normal_listeners/0` promotes
%% it to `ready`, so the readiness probe reports NOT READY and no client
%% listener ever opens.
start_services(failed) ->
    ?LOG_ERROR(#{
        description =>
            "The durable main store is unavailable, so the node is booting "
            "in a degraded state: no realms are configured and no client "
            "listeners are started. Only the early-phase listeners come up, "
            "so the node stays inspectable and reports NOT READY. Resolve "
            "the main-store failure and restart.",
        main_status => failed
    }),
    bondy_listener_manager:mount_routes();
start_services(_) ->
    maybe
        ok ?= configure_services(),
        ok ?= init_registry_indices(),
        ok ?= setup_wamp_subscriptions(),
        ok ?= bondy_listener_manager:mount_routes(),
        %% Started BEFORE the normal-phase listeners bind: a listener
        %% declaring the `mcp' service must not accept a request while the
        %% application that answers it is down. And not in the early phase
        %% either — an MCP endpoint has nothing to say before the router is
        %% ready, and a degraded boot (`start_services(failed)`) never gets
        %% here.
        {ok, _} = application:ensure_all_started(bondy_mcp, permanent),
        ok ?= start_normal_listeners(),
        {ok, _} = application:ensure_all_started(
            bondy_http_connector, permanent
        ),
        %% Realm inheritance is a router concept and bondy_mail sits
        %% below the router in the dependency graph, so it is told
        %% which module resolves a realm's prototype rather than
        %% calling into one directly.
        ok = application:set_env(bondy_mail, realm_module, bondy_realm),
        ok = application:set_env(
            bondy_mail, master_realm_uri, ?MASTER_REALM_URI
        ),
        %% Dormant unless a `mail.relay.*` is configured: it starts,
        %% supervises nothing, and the bondy.mail.* procedures report
        %% that mail is not configured.
        {ok, _} = application:ensure_all_started(bondy_mail, permanent),
        %% Started here as well as by the release boot script, so that
        %% it also runs under CT and `rebar3 shell`. Every bridge
        %% defaults to disabled, so this starts a manager with no
        %% subscribers unless one is configured.
        {ok, _} = application:ensure_all_started(
            bondy_broker_bridge, permanent
        ),
        ok
    end.

%% @private
configure_services() ->
    ok = bondy_message_id:init(),
    ok = bondy_auth:init_tables(),

    %% Every step below reads and writes the durable realm tables, so it is
    %% gated on the `main` DB actually being open. When the catalogue stood
    %% up without main after a storage-open failure a raise here would return
    %% `{error, _}` from `bondy_router_app:start/2` and HALT THE VM — turning the
    %% catalogue's documented degraded posture (alarm raised, readiness
    %% probe NOT READY, ephemeral registry alive for inspection) into a
    %% crash loop. Exercised by `bondy_degraded_boot_SUITE`.
    case bondy_namespace_catalog:main_status() of
        open ->
            ?LOG_NOTICE(#{
                description =>
                    "Configuring master and user realms from configuration "
                    "file"
            }),
            %% We use bondy_realm:get/1 to force the creation of the bondy
            %% admin realm if it does not exist.
            _ = bondy_realm:get(?MASTER_REALM_URI),
            %% Idempotent one-shot hardening for installs provisioned before
            %% the master-realm hardening. No-op on fresh installs.
            ok = bondy_realm:harden_master_realm(),
            ok = bondy_realm:apply_config(),
            ok = bondy_http_gateway:apply_config();
        Status ->
            ?LOG_ERROR(#{
                description =>
                    "Skipping realm, security and API gateway "
                    "configuration; the durable main database is not open. "
                    "The node is running DEGRADED: durable operations will "
                    "fail and the readiness probe reports NOT READY.",
                main_status => Status
            }),
            ok
    end.

%% @private
init_registry_indices() ->
    %% The rebuild sweeps stale per-realm entries out of the EPHEMERAL
    %% registry store and needs the durable realm table to enumerate the
    %% realms. With `main` not open there is nothing durable to reconcile —
    %% the ephemeral store is fresh on this boot — and the exit below would
    %% halt the VM, so the degraded node skips it (same posture as
    %% `configure_services/0`; exercised by `bondy_degraded_boot_SUITE`).
    case bondy_namespace_catalog:main_status() of
        open ->
            case bondy_registry:init_indices() of
                ok ->
                    ok;
                {error, Reason} ->
                    exit(Reason)
            end;
        Status ->
            ?LOG_ERROR(#{
                description =>
                    "Skipping registry index initialisation; the durable "
                    "main database is not open.",
                main_status => Status
            }),
            ok
    end.

%% @private
%% Before the storage substrate: the liveness probe must answer for however
%% long the stores take to open. See `bondy_listener_manager`.
start_probe_listeners() ->
    %% The inventory was resolved during `bondy_config:init/1', which had to
    %% happen there because `bondy_cert_manager:init/0' and `setup_wamp/0' both
    %% consume it.
    ?LOG_NOTICE(#{description => "Starting early-phase listeners"}),
    bondy_listener_manager:start_probes().

%% @private
start_normal_listeners() ->
    ?LOG_NOTICE(#{description => "Starting listeners"}),

    %% WAMP in-VM (local) transport: register the router-side adapter so a
    %% co-located bondy_connect_sdk client can use `transport => local'. On a peer
    %% node (no bondy app) no handler is registered and local is unavailable.
    ok = bondy_connect_local:register_handler(bondy_connect_local_handler),

    ok = bondy_listener_manager:start(normal),

    %% We flag the status, the HTTP /ready path will now return true.
    ok = bondy_config:set(status, ready),

    bondy_bridge_relay_manager:start_bridges().

%% @private
setup_event_handlers() ->
    %% We replace the default OTP signal handler with ours
    _ = gen_event:swap_handler(
        erl_signal_server,
        {erl_signal_handler, []},
        {bondy_signal_handler, []}
    ),

    %% We replace the default OTP alarm handler with ours. The old handler's
    %% terminate argument must be `swap`: that is the clause of
    %% `sasl/src/alarm_handler.erl:terminate/2` that returns
    %% `{alarm_handler, Alarms}` for the new handler's `init/1` to adopt.
    %% `normal` returns `ok`, silently dropping every alarm raised before
    %% this point in the boot — `bondy_db_main_unavailable` among them, which
    %% the namespace catalogue raises from its own `init/1` under `bondy_router_sup`.
    _ = bondy_event_manager:swap_watched_handler(
        alarm_handler, {alarm_handler, swap}, {bondy_alarm_handler, []}
    ),

    %% An event handler that republishes some internal events to WAMP
    _ = bondy_event_manager:add_watched_handler(
        bondy_event_wamp_publisher, []
    ),

    %% bondy_prometheus (in bondy_telemetry_exporter, whose start runs its
    %% setup) declares families, attaches telemetry sinks and registers the
    %% Prometheus collectors. It starts here, as well as from the release boot
    %% script, so it also runs under CT and `rebar3 shell`. The sinks must
    %% attach before any listener binds: the socket/session gauges pair
    %% open/close deltas, so an open missed while its close is counted would
    %% drift them negative.
    {ok, _} = application:ensure_all_started(
        bondy_telemetry_exporter, permanent
    ),

    %% Eagerly allocate the meta-event shed-warning cell off the shed path.
    ok = bondy_meta_events:setup(),

    %% We subscribe to partisan up and down events and republish them
    _ = bondy_cluster:on_up(fun(Node) ->
        bondy_event_manager:notify({[bondy, cluster, connection, up], Node})
    end),

    _ = bondy_cluster:on_down(fun(Node) ->
        bondy_event_manager:notify({[bondy, cluster, connection, down], Node})
    end),

    ok.

%% @private
-doc """
Sets up some internal WAMP subscribers. These are processes supervised
by `bondy_subsribers_sup`.
""".
setup_wamp_subscriptions() ->
    ok.

%% @private
maybe_start_partisan(true) ->
    {ok, _} = application:ensure_all_started(partisan, permanent),
    ok;
maybe_start_partisan(false) ->
    ?LOG_NOTICE(#{
        description =>
            "Clustering is disabled (cluster.enabled = off); this node runs "
            "standalone and starts no cluster peer service."
    }),
    ok.

%% @private
%% Wires the bondy_oplog sync scheduler to the Partisan cluster when the node
%% is clustered and oplog anti-entropy is enabled (`db.oplog.aae`). Sets the
%% env the scheduler reads at init: peers from live Partisan membership
%% (`bondy_oplog_peer_source_partisan`) and sessions over the Partisan
%% transport on the dedicated AE channel. Otherwise the scheduler keeps its
%% defaults (static no-peer source + inline transport); with no peers its tick
%% still certifies a standalone node's freshness
%% (`bondy_cluster_standalone_SUITE`).
maybe_setup_oplog_replication() ->
    case
        bondy_cluster:enabled() andalso
            application:get_env(bondy_oplog, aae_enabled, false)
    of
        true ->
            Fanout = application:get_env(bondy_oplog, aae_fanout, 3),
            Channel = bondy_config:get(aae_channel),
            ok = application:set_env(
                bondy_oplog, peer_source, bondy_oplog_peer_source_partisan
            ),
            ok = application:set_env(
                bondy_oplog, peer_source_opts, #{count => Fanout}
            ),
            ok = application:set_env(
                bondy_oplog,
                sync_session_opts,
                #{
                    transport => bondy_oplog_transport_partisan,
                    transport_opts => #{channel => Channel}
                }
            ),
            ?LOG_NOTICE(#{
                description =>
                    "Oplog anti-entropy enabled; sync scheduler wired to "
                    "the Partisan transport and membership peer source",
                channel => Channel,
                fanout => Fanout
            }),
            ok;
        false ->
            ok
    end.

%% A connection removes its session's registrations and subscriptions as it
%% closes; the routing cells that tell the other nodes are written
%% asynchronously and reach them by anti-entropy. Waits, for what is left of
%% the grace period, until the members connected at each check hold them. A
%% node that stops with no client leaves no routing entry of its own on its
%% peers (`bondy_graceful_stop_SUITE:stop_retracts_registrations_on_peers`),
%% and a member that goes down is no longer waited for
%% (`bondy_graceful_stop_SUITE:stop_does_not_wait_for_a_peer_that_went_down`).
await_retraction(Deadline) ->
    Peers =
        case bondy_cluster:enabled() of
            true -> fun bondy_oplog_peer_source_partisan:connected/0;
            false -> fun() -> [] end
        end,
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    case
        bondy_oplog:await_replicated(
            bondy_namespace_catalog:registry_db_name(), Peers, Left
        )
    of
        ok ->
            ok;
        timeout ->
            ?LOG_NOTICE(#{
                description =>
                    "The grace period ended before every connected node "
                    "confirmed this node's routing table changes"
            })
    end.

suspend_listeners() ->
    %% The NORMAL phase only. `early' carries `/ping', `/ready' and
    %% `/metrics', and this runs at the START of a drain that can last the
    %% grace period: suspending those paths would make an orchestrator
    %% read the draining node as dead and hard-kill it. `stop/1' takes them
    %% down once the drain is over. Existing connections are unaffected.
    ?LOG_NOTICE(#{
        description =>
            "Suspending the normal-phase listeners. No new connections will be "
            "accepted from now on; the readiness and metrics endpoints stay up "
            "for the duration of the drain."
    }),
    bondy_listener_manager:suspend(normal).

stop_listeners() ->
    %% We force the client-facing listeners to stop.
    %% All existing connections will be terminated.
    ?LOG_NOTICE(#{description => "Terminating all client connections."}),
    ok = bondy_listener_manager:stop(normal),
    bondy_connect_local:unregister_handler().

%% @private
%% After a leave the other members reclaim history without this node, so the
%% data it keeps cannot rejoin safely
%% (`JoinInstall_Truncation_CompactMembers_Leave_JoinAny` violates
%% `noStrandedRecord`). The node writes the left marker before it leaves, and
%% stays a member when the write fails; `guard_left_data/0` refuses the next
%% boot. A node with no other member writes no marker: it leaves nobody's
%% count and may hold the only copy of the data.
maybe_leave() ->
    case bondy_config:get(automatic_leave, false) of
        true ->
            leave(other_members());
        false ->
            ok
    end.

%% @private
leave([]) ->
    ?LOG_NOTICE(#{
        description => "Leaving Bondy cluster.",
        automatic_leave => true
    }),
    bondy_cluster:leave();
leave([_ | _] = Members) ->
    Path = left_marker_path(),
    case write_left_marker(Path) of
        ok ->
            ?LOG_NOTICE(#{
                description =>
                    "Leaving Bondy cluster. This node will refuse to start "
                    "with its current data.",
                automatic_leave => true,
                members => Members,
                marker => Path
            }),
            bondy_cluster:leave();
        {error, Reason} ->
            ?LOG_ERROR(#{
                description =>
                    "Not leaving the cluster: the left marker could not be "
                    "written. The node stays a member.",
                automatic_leave => true,
                marker => Path,
                reason => Reason
            }),
            ok
    end.

%% @private
other_members() ->
    try bondy_cluster:members() of
        Members -> Members -- [partisan:node()]
    catch
        %% No membership was ever set: this node never joined anybody.
        error:membership_unavailable -> []
    end.

%% @private
%% A marker whose directory entry may not be durable is deleted, so the node
%% does not leave on a marker a power loss could take away.
write_left_marker(Path) ->
    Bytes = io_lib:format("~ts left the cluster at ~ts.~n", [
        partisan:node(),
        calendar:system_time_to_rfc3339(erlang:system_time(second))
    ]),
    try bondy_mst_io:write_file_atomic(Path, Bytes) of
        ok -> ok;
        {error, _} = Error -> Error
    catch
        error:{dir_fsync_failed, _, Reason} ->
            _ = file:delete(Path),
            {error, {dir_fsync_failed, Reason}}
    end.

%% @private
%% Inside `platform_data_dir`, so emptying the directory removes it.
left_marker_path() ->
    DataDir = application:get_env(bondy_router, platform_data_dir, "data"),
    filename:join(DataDir, "left_cluster").
