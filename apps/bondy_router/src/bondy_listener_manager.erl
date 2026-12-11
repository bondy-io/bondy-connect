%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_listener_manager).

-moduledoc """
Starts, stops, suspends, resumes and reconfigures every configured listener.

`init/0` resolves the `bondy_router.listeners` inventory once and stores the
result in `persistent_term`; every other function reads it.

The module is also a `gen_server`, a child of `bondy_router_sup`, for one
purpose: `start/1`, `stop/1`, `suspend/1`, `resume/1` and `reconfigure/2` run
in its process, one at a time. A reconfigure reads Ranch's options, writes
them and suspends and resumes the listener, and none of those steps may
interleave with another change or with an operator's suspend. The process
holds no state. The reads (`listeners/0`, `listener/1`, `connections/0,1`
and the rest) do not go through it. The boot probes run before the
supervisor starts and the application stops them after it has terminated,
so `start_probes/0` and `stop_probes/0` run in the caller. The one event-driven duty
around listeners — rebuilding dispatch tables when an API Gateway specification
changes — belongs to the `bondy_http_gateway` gen_server, which already owns
specification storage and its own debounce.

Startup is two-phase. Listeners marked `start_phase => early` are bound by
`start_probes/0` before the storage substrate opens, serving only the liveness
(`/ping`) and readiness (`/ready`) routes: opening a large store takes minutes,
and an orchestrator that cannot reach `/ping` for that long kills the node,
which then reopens the same store and is killed again. `mount_routes/0` gives
them their full route set once the services behind those routes are up.
`bondy_router_app` sets the status to `ready` only after starting the normal phase,
so `/ready` answers 503 throughout. Everything else comes up in that later
phase.

`ready` therefore means boot finished, not that no client has connected yet:
`start(normal)` binds its listeners synchronously and the status flips after it
returns, and nothing gates connection acceptance on `bondy_config:get(status)`.
The phases order the listeners against each other; they do not fence clients
out.

A configuration error raises. Boot must fail rather than continue with a node
that serves nothing the operator asked for.

One listener is not operator-defined. `admin_local` — a Unix domain socket
carrying the Admin API — is appended to every inventory by `init/0` through
`bondy_listener_config:resolve_internal/4`, and `resolve/2` rejects the name in
a configured inventory, so it cannot be redefined, disabled or removed.
""".

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-define(KEY, {?MODULE, listeners}).
-define(PROBES_ONLY_KEY, {?MODULE, probes_only}).

-type phase() :: early | normal | all.

%% A change to a listener's socket options, from `bondy_cert_manager`:
%% `socket_opts` computes them from the options the listener holds, and
%% `store` records the value they came from.
-type change() :: #{
    socket_opts := fun((list()) -> list()),
    store := fun(() -> ok)
}.

-export_type([phase/0]).
-export_type([change/0]).

-export([await_closed/2]).
-export([connections/0]).
-export([connections/1]).
-export([http_listeners/0]).
-export([init/0]).
-export([listener/1]).
-export([listeners/0]).
-export([lookup_name/1]).
-export([mount_routes/0]).
-export([names_in_phase/1]).
-export([probes_only/0]).
-export([reconfigure/2]).
-export([resume/1]).
-export([start/1]).
-export([start_link/0]).
-export([start_probes/0]).
-export([stop/1]).
-export([stop_probes/0]).
-export([suspend/1]).
-export([tls_listeners/0]).
-export([tls_listeners/1]).

%% GEN_SERVER CALLBACKS
-export([init/1]).
-export([handle_call/3]).
-export([handle_cast/2]).

%% =============================================================================
%% API
%% =============================================================================

-doc """
Resolves and caches the listener inventory, and publishes each listener's option
blocks where their consumers read them. Raises on any configuration error.
""".
-spec init() -> ok | no_return().

init() ->
    %% Read through `bondy_config` rather than `application:get_env/3`: the
    %% per-listener option blocks are reachable only through its cache, which
    %% `bondy_config:init/1` populates before calling this. An absent key
    %% means the operator declared no listeners: cuttlefish drops the
    %% inventory translation unless some default-free `listeners.$name.*'
    %% mapping is set, so the built-in defaults apply.
    {Inventory0, Provenance} =
        case bondy_config:get(listeners, undefined) of
            undefined -> {bondy_listener_config:default_inventory(), default};
            Configured -> {Configured, configured}
        end,
    %% The effective inventory: the operator's listeners plus the reserved
    %% ones, each with its transport- and protocol-implied defaults. Read this,
    %% not `bondy_config:get(listeners, _)`: the `default`, `admin` and
    %% `admin_local` listeners also have consumers reading `[Name, Key]`.
    Inventory = [
        {Name, bondy_listener_config:with_option_defaults(Spec)}
     || {Name, Spec} <- with_reserved(Inventory0)
    ],
    InternalSpec = bondy_listener_config:with_option_defaults(
        admin_local_spec()
    ),

    %% Publishes every listener's option blocks at `bondy_router.<name>.<key>'.
    %% Must precede the resolution below — `resolve/2''s `GetFun' reads
    %% `[Name, tls, ...]' for the TLS-material check, and a certificate nested
    %% inside an inventory entry is invisible until it has been copied out.
    ok = bondy_config:splat_listener_blocks([
        {admin_local, InternalSpec} | Inventory
    ]),

    ok = log_provenance(Provenance, Inventory),
    Get = fun bondy_config:get/2,
    Result =
        maybe
            {ok, Configured1} ?=
                bondy_listener_config:resolve(Inventory, Get),
            {ok, Internal} ?=
                bondy_listener_config:resolve_internal(
                    admin_local, InternalSpec, Configured1, Get
                ),
            {ok, Configured1 ++ [Internal]}
        end,
    case Result of
        {ok, Listeners} ->
            _ = persistent_term:put(?KEY, Listeners),
            ok = log_inventory(Listeners);
        {error, Reason} ->
            ?LOG_ERROR(#{
                description => "Invalid listener configuration",
                reason => Reason
            }),
            error(Reason)
    end.

-doc """
Starts the manager's process, registered locally. `bondy_router_sup` starts
it.
""".
-spec start_link() -> {ok, pid()} | {error, term()}.

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc """
Starts the listeners in `Phase` (`early`, `normal`, or `all`), in the
manager's process.
""".
-spec start(phase()) -> ok | {error, term()}.

start(Phase) ->
    call({start, Phase}).

-doc """
Binds the `early` listeners with only the liveness (`/ping`) and readiness
(`/ready`) routes mounted, until `mount_routes/0` is called.

For use before anything those listeners' other routes depend on is running,
the manager's process included: it runs in the caller.
`bondy_boot_probes_SUITE` holds a boot inside the `main` open and asserts
`/ping` 204, `/ready` 503, and `/ws` and `/metrics` 404.
""".
-spec start_probes() -> ok | {error, term()}.

start_probes() ->
    _ = persistent_term:put(?PROBES_ONLY_KEY, true),
    do_start(early).

-doc """
Stops the `early` listeners, in the caller. `bondy_router_app:stop/1` calls
it after the supervision tree, the manager's process included, has
terminated.
""".
-spec stop_probes() -> ok.

stop_probes() ->
    do_stop(early).

-doc """
Mounts the full route set on the running `early` HTTP listeners bound by
`start_probes/0`, by recompiling their dispatch tables in place.
""".
-spec mount_routes() -> ok.

mount_routes() ->
    _ = persistent_term:erase(?PROBES_ONLY_KEY),
    _ = [
        bondy_listener_ranch:recompile_dispatch(L)
     || #{protocol := http, enabled := true} = L <- in_phase(early)
    ],
    ok.

-doc """
Whether HTTP dispatch tables are restricted to the probe routes: `true` from
`start_probes/0` until `mount_routes/0` or `stop/1` of the `early` phase.
""".
-spec probes_only() -> boolean().

probes_only() ->
    persistent_term:get(?PROBES_ONLY_KEY, false).

-doc """
Stops the listeners in `Phase`, terminating their connections.

Takes a phase for the same reason `suspend/1` does: `early` is what carries the
liveness, readiness and metrics paths, and shutting those down is a separate
decision from shutting down the listeners that serve clients.
""".
-spec stop(phase()) -> ok.

stop(Phase) ->
    call({stop, Phase}).

-doc """
Stops accepting new connections on the listeners in `Phase`. Established
connections are unaffected.

Phase-selective rather than global because suspending `early` would take the
liveness (`/ping`) and readiness (`/ready`) paths down with it: those answer on
an `early` listener, so an orchestrator draining the node would read
`econnrefused` as a dead node and hard-kill it instead of letting the drain
finish — the opposite of what a grace period is for. `bondy_router_app:prep_stop/1`
therefore suspends `normal` only.
""".
-spec suspend(phase()) -> ok.

suspend(Phase) ->
    call({suspend, Phase}).

-doc """
Resumes accepting new connections on the listeners in `Phase`, undoing
`suspend/1`.

Called by `bondy_listener_wamp_api` for the `bondy.listener.resume` procedure,
which is the pairing this exists for: nothing in Bondy suspends a phase it
intends to resume — `bondy_router_app:prep_stop/1` suspends `normal` on the way to
stopping it — so taking a phase out of rotation and putting it back is an
operator's action. It takes a phase for the same reason `suspend/1` does.

Idempotent: resuming a phase that is already accepting is not an error, because
`ranch:resume_listener/1` answers `ok` for a listener that was never suspended.
`bondy_listener_api_SUITE:resume_is_idempotent` covers that, and
`suspending_normal_refuses_new_connections` covers the round trip against a real
socket.

A listener whose listening socket cannot reopen stays suspended; every other
listener in the phase is still resumed, and the answer names each one that
failed with its reason.
""".
-spec resume(phase()) -> ok | {error, [{atom(), term()}]}.

resume(Phase) ->
    call({resume, Phase}).

-doc """
Applies `Change` to the TLS listener `Name`, in the manager's process.
`bondy_cert_manager:set_client_auth/2` and `rotate_listener/1` call it once
their checks pass.

A running listener is checked with the new options on a spare port, then
takes them and reopens its listening socket: open connections are kept, and
new connections are refused while it reopens. A suspended listener takes
them and stays suspended. A listener that is not running starts with them.

Answers `{error, {invalid_value, socket_opts, Reason}}` when the listener
cannot open with the options; nothing changes. Answers
`{error, {unavailable, Name, Reason}}` when the listener holds the new
options but its socket could not reopen; it stays suspended until
`resume/1`.
""".
-spec reconfigure(atom(), change()) ->
    ok
    | {error,
        {invalid_value, socket_opts, term()} | {unavailable, atom(), term()}}.

reconfigure(Name, Change) ->
    call({reconfigure, Name, Change}).

-doc """
Waits until every connection the listeners in `Phase` hold at the time of the
call has closed, for at most `Timeout` milliseconds. Returns `ok` when they
all closed and `{timeout, N}` when `N` of them were still open.

A connection accepted after the call is not waited for, so the caller
suspends the phase first (`suspend/1`).
""".
-spec await_closed(phase(), Timeout :: non_neg_integer()) ->
    ok | {timeout, pos_integer()}.

await_closed(Phase, Timeout) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    Refs =
        #{
            erlang:monitor(process, Pid) => Pid
         || L <- in_phase(Phase), Pid <- bondy_listener:connections(L)
        },
    await_down(Refs, Deadline).

-spec listeners() -> [bondy_listener_config:t()].

listeners() ->
    persistent_term:get(?KEY, []).

-spec listener(atom()) -> {ok, bondy_listener_config:t()} | {error, not_found}.

listener(Name) ->
    %% A single match, not the first of several: every entry passes
    %% `bondy_listener_config:assert_unique_name/2`, the injected one included
    %% (`resolve_internal/4` checks it against the resolved inventory), so a
    %% second entry here means that check was bypassed — fail rather than pick
    %% one.
    case [L || #{name := N} = L <- listeners(), N =:= Name] of
        [L] -> {ok, L};
        [] -> {error, not_found}
    end.

-spec connections() -> [pid()].

connections() ->
    lists:append([bondy_listener:connections(L) || L <- listeners()]).

-doc """
Connections of one listener. Distinct from `connections/0` because a caller
that wants the connections of a *named* listener cannot filter the aggregate:
the pids carry no listener identity. Returns `[]` for an unknown name, matching
`bondy_listener:connections/1` on a listener that is not running.
""".
-spec connections(atom()) -> [pid()].

connections(Name) ->
    case listener(Name) of
        {ok, L} -> bondy_listener:connections(L);
        {error, not_found} -> []
    end.

-doc """
Names of the listeners that terminate TLS. Replaces the hardcoded list
`bondy_cert_manager` carried, so a new TLS listener needs no code change.
""".
-spec tls_listeners() -> [atom()].

tls_listeners() ->
    [Name || #{name := Name, transport := tls} <- listeners()].

-doc """
Names of the enabled listeners that terminate TLS: the ones that bind, so the
ones whose certificate material boot checks.
""".
-spec tls_listeners(enabled) -> [atom()].

tls_listeners(enabled) ->
    [
        Name
     || #{name := Name, transport := tls, enabled := true} <- listeners()
    ].

-doc """
The name of a listener of this node given as a binary, without creating an
atom. Any term that is not the name of one answers `error`.
""".
-spec lookup_name(term()) -> {ok, atom()} | error.

lookup_name(Arg) ->
    case [N || #{name := N} <- listeners(), atom_to_binary(N) =:= Arg] of
        [Name] -> {ok, Name};
        [] -> error
    end.

-doc "Names of the listeners serving HTTP.".
-spec http_listeners() -> [atom()].

http_listeners() ->
    [Name || #{name := Name, protocol := http} <- listeners()].

%% =============================================================================
%% GEN_SERVER CALLBACKS
%% =============================================================================

-doc false.
init([]) ->
    {ok, undefined}.

-doc false.
handle_call({start, Phase}, _From, State) ->
    {reply, do_start(Phase), State};
handle_call({stop, Phase}, _From, State) ->
    {reply, do_stop(Phase), State};
handle_call({suspend, Phase}, _From, State) ->
    _ = [bondy_listener:suspend(L) || L <- in_phase(Phase)],
    {reply, ok, State};
handle_call({resume, Phase}, _From, State) ->
    Failed = [
        {Name, Reason}
     || #{name := Name} = L <- in_phase(Phase),
        {error, Reason} <- [bondy_listener:resume(L)]
    ],
    Reply =
        case Failed of
            [] -> ok;
            [_ | _] -> {error, Failed}
        end,
    {reply, Reply, State};
handle_call({reconfigure, Name, Change}, _From, State) ->
    {reply, do_reconfigure(Name, Change), State}.

-doc false.
%% Nothing casts to the manager.
handle_cast(Msg, State) ->
    {stop, {unexpected_cast, Msg}, State}.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% `infinity`: a caller that timed out while its change went on would report
%% an error for a change that happened. The work is Ranch's start, stop,
%% suspend and resume, and one preflight listen.
call(Request) ->
    gen_server:call(?MODULE, Request, infinity).

%% @private
%% The value is stored when the listener holds the options, whatever the
%% reopen answered, and when it is not running, where its start reads it
%% (`bondy_cert_manager:listener_socket_opts/2`); it is not stored when the
%% options are refused. So the stored value matches the options Ranch holds
%% (`bondy_listener_api_SUITE:a_rotation_the_listener_cannot_open_changes_nothing`,
%% `bondy_listener_SUITE:a_change_before_start_applies_at_start`), except
%% after Ranch restarts the listener with its start-time options once its
%% supervisor gives up.
do_reconfigure(Name, #{socket_opts := SocketOptsFun, store := Store}) ->
    {ok, L} = listener(Name),
    case bondy_listener:base_opts(L) of
        not_running ->
            ok = Store();
        {ok, TransOpts} ->
            SocketOpts = SocketOptsFun(maps:get(socket_opts, TransOpts)),
            case
                bondy_listener:reconfigure(
                    L, TransOpts#{socket_opts => SocketOpts}
                )
            of
                {held, Result} ->
                    ok = Store(),
                    Result;
                {error, {invalid_value, socket_opts, _}} = Error ->
                    Error
            end
    end.

%% @private
do_start(Phase) ->
    fold_until_error(fun start_one/1, in_phase(Phase)).

%% @private
do_stop(Phase) ->
    _ = [bondy_listener:stop(L) || L <- in_phase(Phase)],
    Phase =/= normal andalso persistent_term:erase(?PROBES_ONLY_KEY),
    ok.

%% @private
%% The internal listener appended to every inventory.
%%
%% An inventory an operator writes can omit every administrable endpoint, and
%% one that names an endpoint can still fail to bind it: `transport = tls` with
%% an unresolvable `certfile` is accepted by the resolver and then locks the
%% operator out at bind time. A Unix domain socket involves no certificate, no
%% DNS name and no port, so none of the TLS, name-resolution or port-conflict
%% failures that motivate this listener can affect it, and
%% `bondy_listener_config` rejects the name in a configured inventory, so there
%% is no operator block to merge and nothing to override.
%%
%% It is NOT true that no configuration can stop it binding. Its path derives
%% from `platform_runtime_dir`, an ordinary cuttlefish mapping, and three values
%% of that key make the bind fail:
%%
%%   * a directory long enough to push the path past `sun_path` (104 bytes,
%%     measured on Darwin; 108 per the Linux headers, not measured) yields
%%     `{error, einval}`
%%   * a directory this process cannot write yields `{error, eacces}` (measured
%%     on Darwin with a listen on `{ip, {local, Path}}`)
%%   * a directory on a filesystem with no AF_UNIX socket inodes yields
%%     `{error, enotsup}`, from `bind/2` and from the `file:delete/1` that
%%     precedes it. Observed in a user's Kubernetes and local Docker boot logs
%%     on a mounted directory; the specific filesystem was not identified.
%%     Candidates are NFS, SMB/CIFS, 9p (a Windows drive under WSL2), some
%%     FUSE-backed CSI drivers and gVisor's gofer. NOT every mount: a macOS
%%     VirtioFS bind mount, overlay2, tmpfs and an anonymous Docker volume all
%%     accepted the bind, measured on Docker 29.7.2.
%%
%% Any of the three aborts boot, because `admin_local` is `early` and
%% `bondy_router_app`'s `ok ?= start_probe_listeners()` propagates the error. That is
%% deliberate: a node that refuses to boot is loud and fixable, whereas one that
%% boots without its administrable endpoint is discovered when someone is
%% already locked out. `start_one/1` reports the diagnosis those errors need.
%%
%% Built here rather than in the resolver because the socket path comes from
%% configuration and the resolver is pure.
admin_local_spec() ->
    %% `platform_runtime_dir`, not `platform_tmp_dir` and not
    %% `platform_data_dir`: a socket file is ephemeral and must not sit
    %% anywhere an operator is invited to mount. `platform_tmp_dir` is a
    %% Docker VOLUME, and a mount without AF_UNIX socket inodes is the
    %% `enotsup` case above; `deployment/Dockerfile` leaves
    %% `platform_runtime_dir` out of `VOLUME`. Read without a default: the
    %% schema carries one, so an absent value means a wrongly rendered release.
    Dir = bondy_config:get(platform_runtime_dir),
    %% The filename is NOT scoped to this node and cannot be from here: this
    %% runs inside `bondy_config:init/1` before Partisan's configuration is
    %% re-read, so there is no final node name yet, and `nodestring/0` and
    %% `node_hash/0` CACHE. Two nodes sharing one `platform_runtime_dir`
    %% therefore collide on this path: `bondy_listener_ranch` unlinks whatever
    %% it finds before binding, so the second node takes the path
    %% (`bondy_admin_listener_SUITE:admin_local_socket_is_bound_and_serves`;
    %% `bondy_ct:node_env/2` uses a per-peer directory).
    #{
        transport => uds,
        protocol => http,
        path => filename:join(Dir, "bondy_admin.sock"),
        start_phase => early,
        services => [admin_api, admin, wamp_ws, metrics]
    }.

%% @private
%% `admin_local`'s bind failures are the only ones an operator cannot diagnose
%% from the error alone. The POSIX reason arrives wrapped in the supervisor's
%% start error — `{{shutdown, {failed_to_start_child, ranch_acceptors_sup,
%% {listen_error, admin_local, Posix}}}, _}` — and none of `einval`, `eacces`
%% or `enotsup` names the setting it came from. Every other listener names its
%% own bind target in `bondy.conf`; this one does not exist there at all.
%%
%% Every candidate cause is reported rather than the one matching `Posix`:
%% reaching `Posix` means parsing that nested tuple, and a parser that stops
%% matching after a Ranch or OTP change would silently drop the diagnosis at
%% the moment it is needed. `path_byte_size` is enough to rule the first one in
%% or out at a glance.
%%
%% The error is returned unchanged, so the node still fails to boot.
start_one(#{name := admin_local, bind := {path, Path}} = Listener) ->
    case bondy_listener:start(Listener) of
        ok ->
            ok;
        {error, Reason} = Error ->
            ?LOG_ERROR(#{
                description =>
                    "The internal admin listener could not bind its socket, "
                    "so the node will not start. This socket is the endpoint "
                    "that stays reachable when no other listener binds; its "
                    "path is derived from the platform_runtime_dir setting.",
                listener => admin_local,
                reason => Reason,
                path => Path,
                path_byte_size => path_byte_size(Path),
                setting => platform_runtime_dir,
                platform_runtime_dir =>
                    bondy_config:get(platform_runtime_dir),
                bind_failure_causes => #{
                    einval =>
                        "path longer than sun_path — 104 bytes on Darwin, "
                        "108 on Linux; compare path_byte_size above",
                    eacces =>
                        "platform_runtime_dir is not writable by this process",
                    enotsup =>
                        "the filesystem at platform_runtime_dir has no "
                        "AF_UNIX socket inodes. Do not mount a volume there: "
                        "NFS, SMB/CIFS, 9p, some FUSE CSI drivers and gVisor "
                        "reject the bind. Under a read-only root filesystem "
                        "mount an emptyDir or tmpfs there instead"
                }
            }),
            Error
    end;
start_one(Listener) ->
    bondy_listener:start(Listener).

%% @private
%% The `sun_path` limit is on BYTES, so a multibyte directory name costs more
%% than its character count suggests.
path_byte_size(Path) ->
    byte_size(unicode:characters_to_binary(Path)).

%% @private
%% Reserved names an operator did not write are added, so declaring an inventory
%% cannot silently remove the administrable endpoint. An operator who DID write
%% one keeps it: reserved means it cannot be removed or disabled, not that it
%% cannot be configured — `bondy_listener_config:assert_reserved/2` enforces that
%% half.
%%
%% Applied to the default inventory as well as a configured one, and that is
%% safe rather than merely harmless: the default inventory names the admin
%% listener `admin` too, so this is a no-op there. It would NOT be if that
%% inventory named it anything else — injecting `admin` beside it would put two
%% listeners on 18081 and `bondy_listener_config:assert_bind_free/2` would refuse
%% the boot. `reserved_spec/1` reads the name out of `default_inventory/0` for
%% exactly that reason.
with_reserved(Inventory) ->
    lists:foldl(
        fun(Name, Acc) ->
            case lists:keymember(Name, 1, Acc) of
                true -> Acc;
                false -> Acc ++ [{Name, reserved_spec(Name)}]
            end
        end,
        Inventory,
        [admin]
    ).

%% @private
%% Read from `default_inventory/0` rather than restated here. The two were
%% identical field for field and a comment said so, which is a duplication
%% waiting to drift; there is now one definition of what the admin listener is.
%%
%% The absent `ip` is deliberate and part of that definition:
%% `bondy_listener_config:resolve_ip/3` defaults a listener carrying `admin` or
%% `metrics` to loopback, which is where the admin API binds.
%%
%% A hard match, so removing `admin` from the default inventory fails loudly here
%% instead of silently skipping the reserved injection.
reserved_spec(Name) ->
    {Name, Spec} = lists:keyfind(
        Name, 1, bondy_listener_config:default_inventory()
    ),
    Spec.

-doc """
The names of the listeners a `suspend/1` or `resume/1` of `Phase` would touch.

Exists for the `dry_run` convention (`bondy.listener.{suspend,resume}`): it
reads the SAME `in_phase/1` those two do, so it cannot report a set they would
not act on. A phase with no listeners answers `[]`, which is the answer worth
having — it is what tells an operator the phase name they typed matches
nothing.
""".
-spec names_in_phase(phase()) -> [atom()].

names_in_phase(Phase) ->
    [Name || #{name := Name} <- in_phase(Phase)].

%% @private
in_phase(all) ->
    listeners();
in_phase(Phase) ->
    [L || #{start_phase := P} = L <- listeners(), P =:= Phase].

%% @private
await_down(Refs, _Deadline) when map_size(Refs) =:= 0 ->
    ok;
await_down(Refs, Deadline) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {'DOWN', Ref, process, _Pid, _Reason} when is_map_key(Ref, Refs) ->
            await_down(maps:remove(Ref, Refs), Deadline)
    after Left ->
        ok = maps:foreach(
            fun(Ref, _Pid) -> true = erlang:demonitor(Ref, [flush]) end,
            Refs
        ),
        {timeout, map_size(Refs)}
    end.

%% @private
fold_until_error(_Fun, []) ->
    ok;
fold_until_error(Fun, [H | T]) ->
    case Fun(H) of
        ok -> fold_until_error(Fun, T);
        {error, _} = Error -> Error
    end.

%% @private
%% One line per listener at boot. What an operator writes in `bondy.conf` and
%% what this node ends up listening on are separated by cuttlefish rendering,
%% the inventory and this resolution step; printing the resolved set is what
%% makes the outcome of all three visible without attaching to the node.
log_inventory(Listeners) ->
    _ = [
        ?LOG_NOTICE(#{
            description => "Listener configured",
            listener => maps:get(name, L),
            transport => maps:get(transport, L),
            protocol => maps:get(protocol, L),
            bind => maps:get(bind, L),
            services => maps:get(services, L),
            start_phase => maps:get(start_phase, L),
            enabled => maps:get(enabled, L)
        })
     || L <- Listeners
    ],
    ok.

%% @private
%% Which inventory a node booted from. Silence here would make the default case
%% indistinguishable from a declared one, and they behave differently: a declared
%% inventory starts exactly what it names, while the default starts the three
%% built-in listeners. An operator whose `listeners.*' block failed to render sees
%% `default' and knows immediately.
log_provenance(default, Inventory) ->
    ?LOG_NOTICE(#{
        description =>
            "No listeners.* configuration found; using the built-in default "
            "listeners. Declare listeners.<name>.* to define your own.",
        listeners => [N || {N, _} <- Inventory]
    }),
    ok;
log_provenance(configured, Inventory) ->
    ?LOG_INFO(#{
        description => "Listener inventory read from configuration",
        listeners => [N || {N, _} <- Inventory]
    }),
    ok.
