%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_listener_api_SUITE).

-moduledoc """
The `bondy.listener.*` WAMP surface.

Everything is driven through `bondy_wamp_api:handle_call/3`, the same entry point
the dealer uses, so the dispatcher's prefix chain is exercised rather than
assumed.

The case that matters is `suspending_normal_refuses_new_connections`: the other
cases check that a bad argument is refused, and only that one establishes that
the procedure does the thing its name claims. It binds nothing of its own — it
suspends the phase the running node's own client listeners are in, connects a
real socket before and after, and restores the node in an `after` block whatever
happens, because a suite that leaves `normal` suspended breaks every suite that
runs after it in the same VM.

**What is NOT covered.** The `early` phase is never suspended here. It carries
`/ping`, `/ready` and `/metrics`, and suspending it inside a CT run would make
the node look dead to anything watching those. That the phase argument reaches
`bondy_listener_manager:suspend/1` unchanged is covered by `all` and `normal`;
that `early` selects the early listeners is `in_phase/1`'s behaviour, which
`bondy_listener_SUITE:drain_spares_the_early_phase` covers directly.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy_uris.hrl").
-include("bondy.hrl").

-compile([export_all, nowarn_export_all]).

-define(REALM, ~"com.listener.api.test").

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [
        unknown_listener_procedure_is_reported,
        suspend_rejects_an_unknown_phase,
        resume_rejects_an_unknown_phase,
        suspend_rejects_a_non_binary_phase,
        too_many_arguments_is_reported,
        no_arguments_is_refused_rather_than_defaulted,
        a_non_master_realm_is_refused,
        suspending_normal_refuses_new_connections,
        resume_is_idempotent,
        auth_fence_get_reports_one_listener,
        auth_fence_set_changes_one_listener,
        auth_fence_set_refuses_what_it_cannot_apply,
        rotating_a_listener_without_tls_is_an_invalid_value,
        set_client_auth_refuses_an_invalid_value,
        set_client_auth_refuses_an_impossible_combination,
        set_client_auth_refuses_a_client_ca_file_it_cannot_load,
        cert_manager_procedures_look_listeners_up,
        a_disabled_tls_listener_is_not_loaded,
        a_rotation_the_listener_cannot_open_changes_nothing,
        rotate_all_names_the_listeners_that_failed,
        resume_names_a_listener_that_cannot_reopen
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    _ = bondy_realm:create(?REALM),
    ok = bondy_realm:disable_security(bondy_realm:fetch(?REALM)),
    [
        %% The master realm is the DEFAULT context here, not the exception:
        %% whether this node accepts connections is not a per-realm decision, so
        %% every case but `a_non_master_realm_is_refused` calls as an operator.
        {ctxt, bondy_context:local_context(?MASTER_REALM_URI)},
        {realm_ctxt, bondy_context:local_context(?REALM)}
        | Config
    ].

end_per_suite(_Config) ->
    %% Defensive: no case is supposed to leave a phase suspended, and each
    %% restores its own, but a listener left unable to accept would surface as an
    %% unrelated failure in whatever suite ran next.
    ok = bondy_listener_manager:resume(all),
    ok.

%% =============================================================================
%% DISPATCH
%% =============================================================================

unknown_listener_procedure_is_reported(Config) ->
    E = call_error(~"bondy.listener.does_not_exist", [], Config),
    ?assertEqual(?WAMP_NO_SUCH_PROCEDURE, E#error.error_uri).

%% =============================================================================
%% ARGUMENTS
%% =============================================================================

-doc """
A phase this node has no concept of is refused and NAMED.

`bondy_listener_manager:in_phase/1` answers `[]` for an unrecognised phase, so
without this the procedure would report success having suspended nothing — the
worst of the three possible outcomes, since the operator would believe the node
was out of rotation.
""".
suspend_rejects_an_unknown_phase(Config) ->
    E = call_error(?BONDY_LISTENER_SUSPEND, [~"bogus"], Config),
    ?assertEqual(?WAMP_INVALID_ARGUMENT, E#error.error_uri).

resume_rejects_an_unknown_phase(Config) ->
    E = call_error(?BONDY_LISTENER_RESUME, [~"bogus"], Config),
    ?assertEqual(?WAMP_INVALID_ARGUMENT, E#error.error_uri).

-doc """
A non-binary argument is refused the same way, not by raising.

The decode is `binary_to_existing_atom/1`-free for this reason: an integer or a
map reaching it would raise `badarg` inside the dealer's call, which reports as
an internal error rather than as the caller's mistake that it is.
""".
suspend_rejects_a_non_binary_phase(Config) ->
    E = call_error(?BONDY_LISTENER_SUSPEND, [42], Config),
    ?assertEqual(?WAMP_INVALID_ARGUMENT, E#error.error_uri).

too_many_arguments_is_reported(Config) ->
    E = call_error(?BONDY_LISTENER_SUSPEND, [~"normal", extra], Config),
    ?assertEqual(?WAMP_INVALID_ARGUMENT, E#error.error_uri).

-doc """
A call with no arguments is refused on ARITY.

The procedure uses `bondy_wamp_api_utils:admin_call_args/3`, which checks the
argument count and nothing else, so the refusal names the real fault rather
than a realm mismatch. This case does not distinguish the two refusals on the
wire: both report `?WAMP_INVALID_ARGUMENT`.
""".
no_arguments_is_refused_rather_than_defaulted(Config) ->
    E = call_error(?BONDY_LISTENER_SUSPEND, [], Config),
    ?assertEqual(?WAMP_INVALID_ARGUMENT, E#error.error_uri).

%% =============================================================================
%% AUTHORIZATION
%% =============================================================================

-doc """
A caller in an ordinary realm cannot suspend the node's listeners.

Load-bearing, and it is why the module uses
`bondy_wamp_api_utils:admin_call_args/3`. The realm-first validators read the
first positional argument as a realm URI, and the non-admin one lets a caller
through when its OWN realm URI equals that argument — so under
`validate_call_args/3` a realm named `com.example.normal` could have suspended
every listener on the node, the phase argument occupying the realm-URI slot
being what made that reachable. `admin_call_args/3` removes the coincidence
rather than relying on the phase never colliding with a realm name.
""".
a_non_master_realm_is_refused(Config) ->
    Ctxt = ?config(realm_ctxt, Config),
    E =
        try handle(?BONDY_LISTENER_SUSPEND, [~"normal"], Ctxt) of
            {reply, #error{} = Err} -> Err;
            Other -> ct:fail({expected_error, Other})
        catch
            error:#error{} = Err -> Err
        end,
    ?assertEqual(?WAMP_NOT_AUTHORIZED, E#error.error_uri),

    %% And it did not take effect anyway: the listener still accepts.
    Port = ranch:get_port(a_normal_phase_tcp_listener()),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary], 5000),
    ok = gen_tcp:close(Sock).

%% =============================================================================
%% EFFECT
%% =============================================================================

-doc """
Suspend closes the listen socket, resume reopens it, and a connection
established in between is untouched.

The established connection is the half that makes this a drain rather than a
stop: an operator taking a node out of rotation needs the in-flight work to
finish. `bondy_listener_manager:stop/1` is the other operation and this must not
behave like it.
""".
suspending_normal_refuses_new_connections(Config) ->
    Name = a_normal_phase_tcp_listener(),
    Port = ranch:get_port(Name),

    %% Accepting to begin with, so a later `econnrefused` means the suspend did
    %% it rather than the listener never having been up.
    {ok, Before} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary], 5000),

    try
        {ok, #result{}} = call_ok(?BONDY_LISTENER_SUSPEND, [~"normal"], Config),

        ?assertEqual(
            {error, econnrefused},
            gen_tcp:connect({127, 0, 0, 1}, Port, [binary], 5000)
        ),

        %% The established connection is still there. Asserted by USING it —
        %% `inet:port/1` on a closed socket answers `{error, einval}`, so this
        %% distinguishes "still open" from "closed but not yet reaped".
        ?assertMatch({ok, _}, inet:peername(Before)),

        {ok, #result{}} = call_ok(?BONDY_LISTENER_RESUME, [~"normal"], Config),

        {ok, After} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary], 5000),
        ok = gen_tcp:close(After)
    after
        ok = gen_tcp:close(Before),
        ok = bondy_listener_manager:resume(normal)
    end.

-doc """
Resuming a phase that is already accepting is not an error.

`ranch:resume_listener/1` on a running listener answers `ok`, so an operator
retrying a resume — the obvious thing to do after a failed suspend — does not
get an error telling them something is wrong when nothing is.
""".
resume_is_idempotent(Config) ->
    {ok, #result{}} = call_ok(?BONDY_LISTENER_RESUME, [~"normal"], Config),
    {ok, #result{}} = call_ok(?BONDY_LISTENER_RESUME, [~"normal"], Config).

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% Discovered rather than hardcoded: this suite asserts on the API, not on
%% `bondy_ct`'s inventory, and a port written here would go stale silently the
%% next time that inventory changes.
a_normal_phase_tcp_listener() ->
    Candidates = [
        Name
     || #{name := Name, start_phase := normal, bind := {port, _}} <-
            bondy_listener_manager:listeners()
    ],
    case Candidates of
        [Name | _] -> Name;
        [] -> ct:fail(no_normal_phase_tcp_listener)
    end.

%% The reply names the listener, how the fence applies on it and whether it
%% admits now. `admin` serves the Admin API and states no value, so it exempts
%% the master realm only.
auth_fence_get_reports_one_listener(Config) ->
    {ok, #result{args = [Reply]}} = call_ok(
        ?BONDY_LISTENER_AUTH_FENCE_GET, [~"api_gateway_http"], Config
    ),
    ?assertEqual(
        #{
            ~"listener" => ~"api_gateway_http",
            ~"mode" => ~"on",
            ~"admits" => true
        },
        Reply
    ),
    {ok, #result{args = [Admin]}} = call_ok(
        ?BONDY_LISTENER_AUTH_FENCE_GET, [~"admin"], Config
    ),
    ?assertEqual(~"master_realm", maps:get(~"mode", Admin)).

%% `set` turns the fence off or on on the named listener and on no other,
%% answers with the new state, and gives the same answer when repeated, which
%% is the catalogue's `idempotent` claim. The JSON null, in either spelling,
%% returns the listener to its configured setting.
auth_fence_set_changes_one_listener(Config) ->
    Get = fun(Name) ->
        {ok, #result{args = [Reply]}} = call_ok(
            ?BONDY_LISTENER_AUTH_FENCE_GET, [Name], Config
        ),
        Reply
    end,
    Set = fun(Name, Enabled) ->
        {ok, #result{args = [Reply]}} = call_ok(
            ?BONDY_LISTENER_AUTH_FENCE_SET, [Name, Enabled], Config
        ),
        Reply
    end,
    Before = Get(~"api_gateway_http"),
    Other = Get(~"wamp_tcp"),
    try
        Off = Set(~"api_gateway_http", false),
        ?assertEqual(Before#{~"mode" => ~"off"}, Off),
        ?assertEqual({ok, off}, bondy_auth:listener_fence(api_gateway_http)),
        ?assertEqual(Off, Set(~"api_gateway_http", false)),
        ?assertEqual(Other, Get(~"wamp_tcp")),

        ?assertEqual(Before, Set(~"api_gateway_http", null)),
        ?assertEqual(~"off", maps:get(~"mode", Set(~"admin", false))),
        ?assertEqual(~"on", maps:get(~"mode", Set(~"admin", true))),
        ?assertEqual(
            ~"master_realm", maps:get(~"mode", Set(~"admin", undefined))
        )
    after
        ok = application:unset_env(bondy_router, auth_fence_listeners)
    end.

%% An unknown listener is refused with `bondy.error.not_found`, and a value
%% that is not a boolean or null with `bondy.error.invalid_value`. Neither
%% changes anything or creates an atom.
auth_fence_set_refuses_what_it_cannot_apply(Config) ->
    Bogus = ~"bondy_listener_api_suite_never_a_name",
    lists:foreach(
        fun({Uri, Args}) ->
            E = call_error(?BONDY_LISTENER_AUTH_FENCE_SET, Args, Config),
            ?assertEqual(Uri, E#error.error_uri, Args),
            ?assertEqual({ok, on}, bondy_auth:listener_fence(api_gateway_http)),
            ?assertEqual(
                undefined,
                application:get_env(bondy_router, auth_fence_listeners)
            )
        end,
        [
            {~"bondy.error.not_found", [Bogus, false]},
            {~"bondy.error.not_found", [1, false]},
            {~"bondy.error.invalid_value", [~"api_gateway_http", ~"off"]},
            {~"bondy.error.invalid_value", [~"api_gateway_http", 0]},
            {~"bondy.error.invalid_value", [
                ~"api_gateway_http", #{~"enabled" => false}
            ]}
        ]
    ),
    E = call_error(?BONDY_LISTENER_AUTH_FENCE_GET, [Bogus], Config),
    ?assertEqual(~"bondy.error.not_found", E#error.error_uri),
    ?assertError(badarg, binary_to_existing_atom(Bogus, utf8)).

%% `bondy.cert_manager.rotate_listener` on a listener that does not terminate
%% TLS is the caller's mistake.
rotating_a_listener_without_tls_is_an_invalid_value(Config) ->
    E = call_error(
        ?BONDY_CERT_ROTATE_LISTENER, [atom_to_binary(tcp_listener())], Config
    ),
    ?assertEqual(~"bondy.error.invalid_value", E#error.error_uri).

-doc """
`set_client_auth` replaces a listener's whole mTLS configuration, so a value it
does not understand is refused rather than dropped (`"VERIFY_PEER"` used to be
dropped and answered ok, leaving the listener at `verify_none`), and the
previous configuration stays.
""".
set_client_auth_refuses_an_invalid_value(Config) ->
    Name = tls_listener(),
    Saved = stored_client_auth(Name),
    try
        ok = set_client_auth(Name, #{~"verify" => ~"verify_none"}, Config),
        {ok, Before} = bondy_cert_manager:get_client_auth(Name),
        lists:foreach(
            fun(Opts) ->
                E = set_client_auth_error(Name, Opts, Config),
                ?assertEqual(
                    ~"bondy.error.invalid_value", E#error.error_uri, Opts
                ),
                ?assertEqual(
                    {ok, Before}, bondy_cert_manager:get_client_auth(Name)
                )
            end,
            [
                #{~"verify" => ~"VERIFY_PEER"},
                #{~"verify" => ~"verify_peer", ~"unknown" => true},
                #{~"fail_if_no_peer_cert" => ~"yes"},
                [~"not", ~"a", ~"map"]
            ]
        )
    after
        restore_client_auth(Name, Saved)
    end.

-doc """
Combinations a listener cannot use are refused before anything is stored: OTP
refuses `fail_if_no_peer_cert` without `verify_peer` at listen, and a
`verify_peer` that trusts no CA refuses every client. The second is reached by
the replace semantics: a request naming only `verify` drops the CA file of the
configuration it replaces.
""".
set_client_auth_refuses_an_impossible_combination(Config) ->
    Name = tls_listener(),
    Saved = stored_client_auth(Name),
    try
        ok = set_client_auth(
            Name,
            #{~"verify" => ~"verify_none", ~"cacertfile" => client_ca_file()},
            Config
        ),
        {ok, #{cacerts := [_ | _]} = Before} =
            bondy_cert_manager:get_client_auth(Name),
        lists:foreach(
            fun(Opts) ->
                E = set_client_auth_error(Name, Opts, Config),
                ?assertEqual(
                    ~"bondy.error.inconsistency_error", E#error.error_uri, Opts
                ),
                ?assertEqual(
                    {ok, Before}, bondy_cert_manager:get_client_auth(Name)
                )
            end,
            [
                #{~"fail_if_no_peer_cert" => true},
                #{~"verify" => ~"verify_peer"}
            ]
        )
    after
        restore_client_auth(Name, Saved)
    end.

set_client_auth_refuses_a_client_ca_file_it_cannot_load(Config) ->
    Name = tls_listener(),
    Saved = stored_client_auth(Name),
    Empty = filename:join(?config(priv_dir, Config), "no_certificate.pem"),
    ok = file:write_file(Empty, ~"not a certificate\n"),
    try
        ok = set_client_auth(Name, #{~"verify" => ~"verify_none"}, Config),
        {ok, Before} = bondy_cert_manager:get_client_auth(Name),
        lists:foreach(
            fun(Path) ->
                E = set_client_auth_error(
                    Name, #{~"cacertfile" => Path}, Config
                ),
                ?assertEqual(
                    ~"bondy.error.invalid_value", E#error.error_uri, Path
                ),
                ?assertEqual(
                    {ok, Before}, bondy_cert_manager:get_client_auth(Name)
                )
            end,
            [~"/nonexistent/bondy/ca.pem", list_to_binary(Empty)]
        )
    after
        restore_client_auth(Name, Saved)
    end.

-doc """
Every cert-manager procedure looks the listener up among the configured ones
without creating an atom: an unknown name is `not_found` (it used to raise
`badarg`, an internal error), and a listener that does not terminate TLS is
`invalid_value` (its socket would otherwise be handed ssl options).
""".
cert_manager_procedures_look_listeners_up(Config) ->
    Bogus = ~"bondy_listener_api_suite_never_a_listener",
    Tcp = atom_to_binary(tcp_listener()),
    Opts = #{~"verify" => ~"verify_none"},
    lists:foreach(
        fun({Proc, Args, Uri}) ->
            E = call_error(Proc, Args, Config),
            ?assertEqual(Uri, E#error.error_uri, {Proc, Args})
        end,
        [
            {?BONDY_CERT_SET_CLIENT_AUTH, [Bogus, Opts],
                ~"bondy.error.not_found"},
            {?BONDY_CERT_ROTATE_LISTENER, [Bogus], ~"bondy.error.not_found"},
            {?BONDY_CERT_GET_SERVER_CERT_INFO, [Bogus],
                ~"bondy.error.not_found"},
            {?BONDY_CERT_GET_CLIENT_AUTH, [Bogus], ~"bondy.error.not_found"},
            {?BONDY_CERT_SET_CLIENT_AUTH, [Tcp, Opts],
                ~"bondy.error.invalid_value"},
            {?BONDY_CERT_ROTATE_LISTENER, [Tcp], ~"bondy.error.invalid_value"},
            {?BONDY_CERT_GET_SERVER_CERT_INFO, [Tcp],
                ~"bondy.error.invalid_value"},
            {?BONDY_CERT_GET_CLIENT_AUTH, [Tcp], ~"bondy.error.invalid_value"}
        ]
    ),
    ?assertError(badarg, binary_to_existing_atom(Bogus, utf8)).

-doc """
Boot loads the certificate material of enabled listeners only, so the getters
answer `not_found` for a disabled TLS listener, and say why.
""".
a_disabled_tls_listener_is_not_loaded(Config) ->
    %% The booted node has no disabled TLS listener, so the case adds one to
    %% the inventory for its duration; `bondy_listener_manager:init/0` only
    %% re-resolves the cached inventory, it binds nothing.
    Original = bondy_config:get(listeners, []),
    Disabled =
        {ct_disabled_tls, #{
            transport => tls,
            protocol => wamp_rawsocket,
            port => 0,
            enabled => false,
            tls => #{
                certfile => "./etc/ssl/server/keycert.pem",
                keyfile => "./etc/ssl/server/key.pem"
            }
        }},
    ok = bondy_config:set(listeners, Original ++ [Disabled]),
    ok = bondy_listener_manager:init(),
    try
        lists:foreach(
            fun(Proc) ->
                E = call_error(Proc, [~"ct_disabled_tls"], Config),
                ?assertEqual(~"bondy.error.not_found", E#error.error_uri, Proc),
                ?assertEqual([~"The listener is disabled."], E#error.args, Proc)
            end,
            [?BONDY_CERT_GET_SERVER_CERT_INFO, ?BONDY_CERT_GET_CLIENT_AUTH]
        )
    after
        ok = bondy_config:set(listeners, Original),
        ok = bondy_listener_manager:init()
    end.

-doc """
A rotation whose options the listener cannot open with is refused before
anything changes: the listener's configured client CA file (no `tls.verify`,
so the file stays in its options) is deleted after boot, and the rotation
answers `bondy.error.invalid_value`, the listener still accepts on its port,
and the stored certificate is the boot one.
""".
a_rotation_the_listener_cannot_open_changes_nothing(Config) ->
    Dir = ?config(priv_dir, Config),
    Cert = filename:join(Dir, "preflight_cert.pem"),
    Key = filename:join(Dir, "preflight_key.pem"),
    CA = filename:join(Dir, "preflight_ca.pem"),
    {ok, _} = file:copy("./etc/ssl/server/keycert.pem", Cert),
    {ok, _} = file:copy("./etc/ssl/server/key.pem", Key),
    {ok, _} = file:copy("./etc/ssl/server/cacert.pem", CA),
    with_extra_listener(
        {ct_preflight, #{
            transport => tls,
            protocol => wamp_rawsocket,
            port => 0,
            tls => #{certfile => Cert, keyfile => Key, cacertfile => CA}
        }},
        fun(L) ->
            %% On a listener that is not running, a rotation stores the
            %% certificate the listener then starts with.
            ok = bondy_cert_manager:rotate_listener(ct_preflight),
            ok = bondy_listener:start(L),
            Port = ranch:get_port(ct_preflight),
            {ok, Before} = bondy_cert_manager:get_server_cert_info(
                ct_preflight
            ),
            %% ssl checks a listener's `cacertfile` at listen and reads it
            %% again at its first handshake: deleted before that, every
            %% handshake fails (probed, OTP 29.1.2). So the listener serves
            %% once first.
            ok = ssl_handshake_ok(Port),
            {ok, _} = file:copy(cert_fixture("ec.crt"), Cert),
            {ok, _} = file:copy(cert_fixture("ec.pem"), Key),
            ok = file:delete(CA),
            E = call_error(
                ?BONDY_CERT_ROTATE_LISTENER, [~"ct_preflight"], Config
            ),
            ?assertEqual(~"bondy.error.invalid_value", E#error.error_uri),
            ?assertEqual(Port, ranch:get_port(ct_preflight)),
            ?assertEqual(ok, ssl_handshake_ok(Port)),
            ?assertEqual(
                {ok, Before},
                bondy_cert_manager:get_server_cert_info(ct_preflight)
            )
        end
    ).

-doc """
`rotate_all` rotates every enabled TLS listener and answers an error naming
the ones that failed: a listener whose files are gone is named, a disabled TLS
listener with no certificate configured beside it is not, and with only the
disabled one added the call answers ok.
""".
rotate_all_names_the_listeners_that_failed(Config) ->
    Gone =
        {ct_files_gone, #{
            transport => tls,
            protocol => wamp_rawsocket,
            port => 0,
            tls => #{
                certfile => "/nonexistent/bondy/cert.pem",
                keyfile => "/nonexistent/bondy/key.pem"
            }
        }},
    Off =
        {ct_off_no_cert, #{
            transport => tls,
            protocol => wamp_rawsocket,
            port => 0,
            enabled => false
        }},
    Original = bondy_config:get(listeners, []),
    try
        ok = bondy_config:set(listeners, Original ++ [Gone, Off]),
        ok = bondy_listener_manager:init(),
        E = call_error(?BONDY_CERT_ROTATE_ALL, [], Config),
        ?assertEqual(~"bondy.error.invalid_value", E#error.error_uri),
        ?assertMatch(
            #{
                ~"details" := #{
                    ~"listeners" := [#{~"listener" := ~"ct_files_gone"}]
                }
            },
            E#error.kwargs
        ),

        ok = bondy_config:set(listeners, Original ++ [Off]),
        ok = bondy_listener_manager:init(),
        {ok, _} = call_ok(?BONDY_CERT_ROTATE_ALL, [], Config)
    after
        ok = bondy_config:set(listeners, Original),
        ok = bondy_listener_manager:init()
    end.

-doc """
`bondy.listener.resume` answers `bondy.error.unavailable` naming a listener
whose listening socket cannot reopen (another socket holds its port), and
the listener stays suspended.
""".
resume_names_a_listener_that_cannot_reopen(Config) ->
    {ok, Probe} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Probe),
    ok = gen_tcp:close(Probe),
    with_extra_listener(
        {ct_resume_fails, #{
            transport => tcp,
            protocol => wamp_rawsocket,
            ip => {127, 0, 0, 1},
            port => Port
        }},
        fun(L) ->
            ok = bondy_listener:start(L),
            ok = bondy_listener:suspend(L),
            {ok, Holder} = gen_tcp:listen(Port, [{ip, {127, 0, 0, 1}}]),
            try
                E = call_error(?BONDY_LISTENER_RESUME, [~"normal"], Config),
                ?assertEqual(~"bondy.error.unavailable", E#error.error_uri),
                ?assertMatch(
                    #{
                        ~"details" := #{
                            ~"listeners" := [
                                #{~"listener" := ~"ct_resume_fails"}
                            ]
                        }
                    },
                    E#error.kwargs
                ),
                ?assertEqual(suspended, ranch:get_status(ct_resume_fails))
            after
                ok = gen_tcp:close(Holder)
            end,
            ?assertEqual(ok, bondy_listener_manager:resume(normal))
        end
    ).

%% @private
%% Runs `Fun` with `Spec` added to the booted node's inventory, and removes it
%% after, stopping it if `Fun` started it.
with_extra_listener({Name, _} = Spec, Fun) ->
    Original = bondy_config:get(listeners, []),
    ok = bondy_config:set(listeners, Original ++ [Spec]),
    ok = bondy_listener_manager:init(),
    {ok, L} = bondy_listener_manager:listener(Name),
    try
        Fun(L)
    after
        ok = bondy_listener:stop(L),
        ok = bondy_config:set(listeners, Original),
        ok = bondy_listener_manager:init()
    end.

%% @private
ssl_handshake_ok(Port) ->
    {ok, S} = ssl:connect(
        "localhost", Port, [{verify, verify_none}, {active, false}], 5000
    ),
    ssl:close(S).

%% @private
cert_fixture(File) ->
    filename:join([filename:dirname(?FILE), "cert_fixtures", File]).

%% @private
%% An enabled TLS listener of the booted node.
tls_listener() ->
    [Name | _] = [
        N
     || #{name := N, transport := tls, enabled := true} <-
            bondy_listener_manager:listeners()
    ],
    Name.

%% @private
tcp_listener() ->
    [Name | _] = [
        N
     || #{name := N, transport := T} <- bondy_listener_manager:listeners(),
        T =/= tls
    ],
    Name.

%% @private
client_ca_file() ->
    Path = filename:absname("./etc/ssl/server/cacert.pem"),
    true = filelib:is_regular(Path),
    list_to_binary(Path).

%% @private
set_client_auth(Name, Opts, Config) ->
    {ok, _} = call_ok(
        ?BONDY_CERT_SET_CLIENT_AUTH, [atom_to_binary(Name), Opts], Config
    ),
    ok.

%% @private
set_client_auth_error(Name, Opts, Config) ->
    call_error(
        ?BONDY_CERT_SET_CLIENT_AUTH, [atom_to_binary(Name), Opts], Config
    ).

%% @private
stored_client_auth(Name) ->
    persistent_term:get({bondy_cert_manager, client_auth, Name}, undefined).

%% @private
%% Puts back the stored client auth the listener had before the case. The case's
%% accepted requests also reopened the listener with `verify_none` and no client
%% CA, which enforces what the booted listener enforced (it configures no
%% `tls.verify`), so its socket is left as it is.
restore_client_auth(Name, undefined) ->
    _ = persistent_term:erase({bondy_cert_manager, client_auth, Name}),
    ok;
restore_client_auth(Name, #{} = Saved) ->
    persistent_term:put({bondy_cert_manager, client_auth, Name}, Saved).

%% @private
%% Through the dispatcher rather than straight to `bondy_listener_wamp_api`, so
%% the prefix clause in `bondy_wamp_api` is covered by every case here.
handle(Proc, Args, Ctxt) ->
    M = bondy_wamp_message:call(1, #{}, Proc, Args),
    bondy_wamp_api:handle_call(M, Ctxt).

%% @private
call_ok(Proc, Args, Config) ->
    case handle(Proc, Args, ?config(ctxt, Config)) of
        {reply, #result{} = R} -> {ok, R};
        Other -> ct:fail({expected_result, Other})
    end.

%% @private
%% An arity or authorization failure is thrown rather than returned, because
%% `bondy_wamp_api_utils` reports those by raising. Both shapes are accepted so
%% a case does not have to know which one its procedure produces.
call_error(Proc, Args, Config) ->
    Ctxt = ?config(ctxt, Config),
    try handle(Proc, Args, Ctxt) of
        {reply, #error{} = E} -> E;
        Other -> ct:fail({expected_error, Other})
    catch
        error:#error{} = E -> E
    end.
