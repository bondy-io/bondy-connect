%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================
%% Renders `bondy.conf' fragments through cuttlefish exactly as the release's
%% pre-start hook does, and asserts on the resulting application environment.
%%
%% This is the only place the schema's behaviour can be checked: cuttlefish runs
%% as a standalone escript BEFORE the VM boots the release, so no runtime code
%% path exercises a translation.
%%
%% Every listener assertion below is on `bondy_router.listeners'. That is the
%% ONLY key the `listeners.$name.*' block renders. A cuttlefish mapping's target is
%% tokenised literally and each token is passed through `list_to_atom/1'
%% (cuttlefish_generator.erl:153 and :257-267), so a target cannot name a
%% listener whose name is only known at render time; `$name' in a target
%% produces the atom `'$name''. Each listener's option block therefore travels
%% nested inside its inventory entry. Nothing in this suite asserts on
%% `bondy_router.<name>.*', because this schema does not write it.
%% =============================================================================
-module(bondy_conf_schema_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0]).
-export([init_per_suite/1]).
-export([end_per_suite/1]).

-export([new_style_block_produces_inventory/1]).
-export([omitted_carrier_key_is_absent/1]).
-export([port_has_no_default/1]).
-export([unset_option_block_is_absent/1]).
-export([ip_is_parsed_at_spec_top_level/1]).
-export([http_and_stream_idle_timeout_are_distinct/1]).
-export([widened_datatypes_accept_raw_socket_values/1]).
-export([partial_cors_and_security_header_blocks_are_not_completed/1]).
-export([a_rendered_partial_block_does_not_defeat_the_hsts_default/1]).
-export([an_empty_security_header_value_is_a_syntax_error/1]).
-export([carrier_and_deflate_keys_reach_their_legacy_paths/1]).
-export([listeners_do_not_share_option_values/1]).
-export([malformed_ip_is_refused/1]).
-export([deflate_level_out_of_range_is_refused/1]).
-export([no_listener_configured_renders_no_inventory_key/1]).
-export([enabled_off_reaches_the_spec/1]).
-export([port_out_of_range_is_refused/1]).
-export([stream_and_http_integer_options_reject_non_positive_values/1]).
-export([http_max_header_list_size_stays_within_32_bits/1]).
-export([cors_max_age_rejects_negative/1]).
-export([rate_limit_budgets_stay_within_the_bucket_bounds/1]).
-export([a_listener_budget_states_its_numbers/1]).
-export([the_node_switch_renders_every_class_at_its_default/1]).
-export([linger_timeout_rejects_below_minus_one/1]).
-export([linger_timeout_is_in_seconds/1]).
-export([a_security_header_can_be_switched_off_on_its_own/1]).
-export([all_116_keys_reach_their_documented_paths/1]).
-export([the_generated_conf_names_no_instance/1]).
-export([oidc_provider_keys_render/1]).
-export([oidc_provider_without_issuer_is_left_out/1]).
-export([oidc_provider_with_a_non_http_issuer_is_left_out/1]).
-export([log/2]).

all() ->
    [
        new_style_block_produces_inventory,
        omitted_carrier_key_is_absent,
        auth_fence_renders_a_boolean_or_is_absent,
        port_has_no_default,
        unset_option_block_is_absent,
        ip_is_parsed_at_spec_top_level,
        http_and_stream_idle_timeout_are_distinct,
        widened_datatypes_accept_raw_socket_values,
        partial_cors_and_security_header_blocks_are_not_completed,
        a_rendered_partial_block_does_not_defeat_the_hsts_default,
        an_empty_security_header_value_is_a_syntax_error,
        carrier_and_deflate_keys_reach_their_legacy_paths,
        listeners_do_not_share_option_values,
        malformed_ip_is_refused,
        deflate_level_out_of_range_is_refused,
        no_listener_configured_renders_no_inventory_key,
        enabled_off_reaches_the_spec,
        port_out_of_range_is_refused,
        stream_and_http_integer_options_reject_non_positive_values,
        http_max_header_list_size_stays_within_32_bits,
        cors_max_age_rejects_negative,
        rate_limit_budgets_stay_within_the_bucket_bounds,
        a_listener_budget_states_its_numbers,
        the_node_switch_renders_every_class_at_its_default,
        linger_timeout_rejects_below_minus_one,
        linger_timeout_is_in_seconds,
        a_security_header_can_be_switched_off_on_its_own,
        all_116_keys_reach_their_documented_paths,
        the_generated_conf_names_no_instance,
        oidc_provider_keys_render,
        oidc_provider_without_issuer_is_left_out,
        oidc_provider_with_a_non_http_issuer_is_left_out,
        refresh_token_limit_is_a_token_count,
        peer_auth_keys_reach_partisan,
        an_unknown_peer_auth_method_is_refused,
        a_malformed_peer_auth_key_is_refused,
        a_peer_auth_key_without_methods_is_refused,
        cryptosign_keys_reach_partisan,
        an_incomplete_cryptosign_conf_is_refused,
        a_standalone_conf_needs_no_peer_auth,
        listen_addresses_reach_partisan_as_a_flat_list,
        schema_braces_are_release_variables,
        allow_insecure_is_not_a_key,
        kafka_socket_buffers_are_socket_options
    ].

init_per_suite(Config) ->
    %% cuttlefish is a rebar3 PLUGIN, not a dependency of this application, so
    %% its modules are not on the test code path by default. The plugin's ebin
    %% is the same code the release's pre-start hook runs, which is what this
    %% suite is meant to exercise, so it is added rather than a second copy
    %% being declared as a test-profile dependency.
    Root = repo_root(),
    Ebin = filename:join([
        Root, "_build", "default", "plugins", "cuttlefish", "ebin"
    ]),
    true = filelib:is_dir(Ebin),
    true = code:add_pathz(Ebin),
    %% No application needs starting: every function used here is pure.
    {module, cuttlefish_generator} = code:ensure_loaded(cuttlefish_generator),
    [{schema_dir, filename:join(Root, "schema")} | Config].

end_per_suite(Config) ->
    Config.

%% =============================================================================
%% CASES
%% =============================================================================

new_style_block_produces_inventory(Config) ->
    Inventory = inventory(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = api_gateway, wamp_ws\n",
        "listeners.pub.backlog = 512\n",
        "listeners.pub.acceptors_pool_size = 8\n",
        "listeners.pub.max_connections = 4096\n"
    ]),
    ?assertMatch([{pub, #{transport := tcp, protocol := http}}], Inventory),
    [{pub, Spec}] = Inventory,
    ?assertEqual(18080, maps:get(port, Spec)),
    ?assertEqual([api_gateway, wamp_ws], maps:get(services, Spec)),
    %% The option block travels nested inside the spec, at the path the legacy
    %% app-env layout uses, so that a later step can place it at
    %% `bondy_router.<name>.*' unchanged.
    ?assertEqual(
        512,
        key_value:get(
            [transport_opts, socket_opts, backlog], Spec, undefined
        )
    ),
    ?assertEqual(
        8, key_value:get([transport_opts, num_acceptors], Spec, undefined)
    ),
    ?assertEqual(
        4096,
        key_value:get([transport_opts, max_connections], Spec, undefined)
    ).

%% `listeners.<name>.auth_fence` renders `true` or `false` at the top level of
%% the spec, where `bondy_listener_config:resolve_one/3` reads it, and is
%% absent when unset so the default by service applies.
auth_fence_renders_a_boolean_or_is_absent(Config) ->
    Base = fun(Name) ->
        [
            "listeners." ++ Name ++ ".transport = tcp\n",
            "listeners." ++ Name ++ ".protocol = http\n",
            "listeners." ++ Name ++ ".port = 0\n",
            "listeners." ++ Name ++ ".services = wamp_ws\n"
        ]
    end,
    Inventory = inventory(
        Config,
        Base("a") ++ ["listeners.a.auth_fence = off\n"] ++
            Base("b") ++ ["listeners.b.auth_fence = on\n"] ++
            Base("c")
    ),
    ?assertEqual(
        [{a, false}, {b, true}, {c, unset}],
        lists:sort([
            {N, maps:get(auth_fence, Spec, unset)}
         || {N, Spec} <- Inventory
        ])
    ).

omitted_carrier_key_is_absent(Config) ->
    %% The guard for the default-free rule. If any
    %% `listeners.$name.*' mapping gains a `{default, ...}',
    %% `cuttlefish_generator:add_fuzzy_default/4' materialises it for EVERY
    %% listener name mentioned under the prefix, the key becomes
    %% always-present, and the global `wamp.websocket.*' fallback that
    %% `bondy_listener_config:resolve_carrier_key/5' relies on silently dies.
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = wamp_ws\n"
    ]),
    ?assertEqual(
        undefined, key_value:get([websocket, idle_timeout], Spec, undefined)
    ),
    ?assertNot(maps:is_key(websocket, Spec)).

port_has_no_default(Config) ->
    %% A default port would silently collide across listeners, so `port' must be
    %% absent when unset and rejected by the resolver rather than guessed.
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.services = wamp_ws\n"
    ]),
    ?assertNot(maps:is_key(port, Spec)).

unset_option_block_is_absent(Config) ->
    %% Whole-block form of the default-free rule, asserted on the WHOLE spec
    %% rather than key by key: a listener that declared only its identity and
    %% bind target must carry nothing else at all. Any `{default, ...}' added to
    %% a `listeners.$name.*' mapping materialises for every listener name
    %% mentioned under the prefix
    %% (`cuttlefish_generator:add_fuzzy_default/4'), which would both show up
    %% here and silently kill the global `wamp.<carrier>.*' fallback.
    [{q, Spec}] = inventory(Config, [
        "listeners.q.transport = tcp\n",
        "listeners.q.protocol = http\n",
        "listeners.q.port = 18086\n",
        "listeners.q.services = api_gateway\n"
    ]),
    %% `enabled' is absent too, for the same reason: it carries no default, so
    %% `bondy_listener_config:resolve_one/3' applies its own `true'.
    ?assertEqual(
        [port, protocol, services, transport], lists:sort(maps:keys(Spec))
    ).

ip_is_parsed_at_spec_top_level(Config) ->
    %% `bondy_listener_config' reads `ip' from the spec and its own fallback
    %% is a tuple, and the value reaches ranch's `socket_opts' through
    %% `bondy_config:listener_transport_opts/2', so no later step converts a
    %% string. The address and `ip_version' AGREE here on purpose: they land at
    %% different paths, which is what this case pins, but `bondy_config'
    %% derives one socket family from the pair and an address decides its own
    %% family. `explicit_ipv6_binds_without_an_ip_version' in
    %% `bondy_listener_SUITE' binds that precedence over a real socket.
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = wamp_rawsocket\n",
        "listeners.pub.port = 18082\n",
        "listeners.pub.ip = ::1\n",
        "listeners.pub.ip_version = 6\n"
    ]),
    ?assertEqual({0, 0, 0, 0, 0, 0, 0, 1}, maps:get(ip, Spec)),
    ?assertEqual(
        undefined,
        key_value:get([transport_opts, socket_opts, ip], Spec, undefined)
    ),
    %% ip_version keeps its legacy translation, at its legacy path.
    ?assertEqual(
        inet6,
        key_value:get(
            [transport_opts, socket_opts, ip_version], Spec, undefined
        )
    ).

http_and_stream_idle_timeout_are_distinct(Config) ->
    %% The reason the 23 HTTP protocol-level keys carry an `http.' prefix: one
    %% conf key has one meaning. `idle_timeout' and `http.idle_timeout' reach
    %% different paths, and neither depends on what else the listener sets.
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = api_gateway\n",
        "listeners.pub.idle_timeout = 3s\n",
        "listeners.pub.http.idle_timeout = 45s\n",
        "listeners.pub.linger.timeout = 2s\n",
        "listeners.pub.http.linger.timeout = 4s\n"
    ]),
    ?assertEqual(3000, maps:get(idle_timeout, Spec)),
    ?assertEqual(
        45000, key_value:get([protocol_opts, idle_timeout], Spec, undefined)
    ),
    %% The linger pair makes the point more sharply than the idle_timeout pair
    %% does, because the two are in different UNITS as well as at different
    %% paths. The flat key becomes an OS `{linger, {true, N}}' whose component
    %% `inet' documents in seconds, so `2s' is 2; the `http.' one becomes
    %% Cowboy's own `linger_timeout', which is milliseconds, so `4s' is 4000.
    %% Same spelling, same suffix, two correct answers — which is exactly why
    %% one conf key may only have one meaning.
    ?assertEqual(
        2,
        key_value:get(
            [transport_opts, socket_opts, linger_timeout], Spec, undefined
        )
    ),
    ?assertEqual(
        4000, key_value:get([protocol_opts, linger_timeout], Spec, undefined)
    ).

widened_datatypes_accept_raw_socket_values(Config) ->
    %% `wamp.tcp.idle_timeout' accepts `infinity' and `wamp.tcp.linger.timeout'
    %% accepts a bare integer, where the api_gateway.http namesakes do not. The
    %% merged mapping has to take the wider of the two, or a configuration that
    %% is valid today becomes a render error.
    [{raw, Spec}] = inventory(Config, [
        "listeners.raw.transport = tcp\n",
        "listeners.raw.protocol = wamp_rawsocket\n",
        "listeners.raw.port = 18082\n",
        "listeners.raw.idle_timeout = infinity\n",
        "listeners.raw.linger.timeout = -1\n"
    ]),
    ?assertEqual(infinity, maps:get(idle_timeout, Spec)),
    ?assertEqual(
        -1,
        key_value:get(
            [transport_opts, socket_opts, linger_timeout], Spec, undefined
        )
    ).

partial_cors_and_security_header_blocks_are_not_completed(Config) ->
    %% Both consumers merge their own `default_config/0' UNDER whatever
    %% arrives (`bondy_http_cors:config_from_req/1',
    %% `bondy_http_security_headers:init/1'), so restating the values here is a
    %% second copy of a security-relevant policy — two places that must agree
    %% about what a header defaults to, with nothing keeping them in step.
    %%
    %% What a set member renders as is still this section's job: the conversions
    %% below are render-time, and only the COMPLETION is gone.
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = api_gateway\n",
        "listeners.pub.cors.allowed_origins = https://a.example.com, *.b.io\n",
        "listeners.pub.cors.max_age = 60\n",
        "listeners.pub.security_headers.hsts = max-age=31536000\n"
    ]),
    ?assertEqual(
        [allowed_origins, max_age], lists:sort(maps:keys(maps:get(cors, Spec)))
    ),
    ?assertEqual([hsts], maps:keys(maps:get(security_headers, Spec))),
    %% Each still converted: a comma list to binaries, an integer to a binary
    %% (`build_headers/2` puts `max_age` straight into a header value), a
    %% string to a binary.
    ?assertEqual(
        [<<"https://a.example.com">>, <<"*.b.io">>],
        key_value:get([cors, allowed_origins], Spec)
    ),
    ?assertEqual(<<"60">>, key_value:get([cors, max_age], Spec)),
    ?assertEqual(
        <<"max-age=31536000">>, key_value:get([security_headers, hsts], Spec)
    ),
    %% `*' and `auto' keep the atom form the consumer pattern-matches on.
    [{w, WSpec}] = inventory(Config, [
        "listeners.w.transport = tcp\n",
        "listeners.w.protocol = http\n",
        "listeners.w.port = 18080\n",
        "listeners.w.services = api_gateway\n",
        "listeners.w.cors.allowed_origins = auto\n"
    ]),
    ?assertEqual(auto, key_value:get([cors, allowed_origins], WSpec)),
    %% A listener that sets neither gets neither, so the consumers'
    %% `default_config/0' applies rather than a value invented here.
    [{n, NSpec}] = inventory(Config, [
        "listeners.n.transport = tcp\n",
        "listeners.n.protocol = http\n",
        "listeners.n.port = 18080\n",
        "listeners.n.services = api_gateway\n"
    ]),
    ?assertNot(maps:is_key(cors, NSpec)),
    ?assertNot(maps:is_key(security_headers, NSpec)).

a_rendered_partial_block_does_not_defeat_the_hsts_default(Config) ->
    %% Spans the render and the transport/protocol defaults, because neither
    %% half shows the property alone.
    %% `bondy_listener_config:option_defaults(tls, http)` supplies HSTS, and
    %% `with_option_defaults/1` merges it UNDER the operator's block. A
    %% translation that completed the block with `hsts => undefined` — an
    %% operator value, which wins — would switch HSTS off on exactly the
    %% listeners it exists for whenever one unrelated header is stated.
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tls\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18083\n",
        "listeners.pub.services = api_gateway\n",
        "listeners.pub.tls.certfile = ./etc/ssl/server/keycert.pem\n",
        "listeners.pub.tls.keyfile = ./etc/ssl/server/key.pem\n",
        "listeners.pub.security_headers.frame_options = DENY\n"
    ]),
    #{security_headers := Headers} =
        bondy_listener_config:with_option_defaults(Spec),
    ?assertEqual(<<"DENY">>, maps:get(frame_options, Headers)),
    ?assertEqual(
        <<"max-age=31536000; includeSubDomains">>,
        maps:get(hsts, Headers, undefined)
    ).

an_empty_security_header_value_is_a_syntax_error(Config) ->
    %% Pins a fact about the operator surface: no `bondy.conf' spelling reaches
    %% the `undefined' that `bondy_http_security_headers' drops to suppress a
    %% header, so no translation may map an empty value to it.
    %%
    %% Asserted against `cuttlefish_conf:file/1' rather than through `render/2':
    %% the parser answers `{errorlist, _}' and `cuttlefish_generator:map/2' has no
    %% clause for that, so a render of this file crashes with `case_clause`
    %% instead of returning a `{error, Phase, _}' tuple.
    Dir = ?config(priv_dir, Config),
    File = filename:join(Dir, "empty_" ++ os:getpid() ++ ".conf"),
    ok = file:write_file(
        File, <<"listeners.e.security_headers.frame_options = \n">>
    ),
    ?assertMatch(
        {errorlist, [{error, {conf_syntax, _}} | _]}, cuttlefish_conf:file(File)
    ),

    %% And the nearest spelling an operator might reach for renders the two
    %% quote marks literally — a header containing `""', not an absent header.
    [{q, QSpec}] = inventory(Config, [
        "listeners.q.transport = tcp\n",
        "listeners.q.protocol = http\n",
        "listeners.q.port = 18080\n",
        "listeners.q.services = api_gateway\n",
        "listeners.q.security_headers.frame_options = \"\"\n"
    ]),
    ?assertEqual(
        <<"\"\"">>, key_value:get([security_headers, frame_options], QSpec)
    ).

carrier_and_deflate_keys_reach_their_legacy_paths(Config) ->
    %% The carrier paths are the ones `bondy_listener_config:?CARRIER_DEFAULTS'
    %% enumerates, and two of them are NOT the conf key's own name:
    %% `compression_enabled' targets `compress', and `deflate.level' targets
    %% `deflate_opts.level'.
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = wamp_ws, wamp_sse, wamp_longpoll\n",
        "listeners.pub.websocket.compression_enabled = on\n",
        "listeners.pub.websocket.deflate.level = 9\n",
        "listeners.pub.websocket.max_frame_size = 8MB\n",
        "listeners.pub.websocket.ping.max_attempts = 4\n",
        "listeners.pub.sse.ping.interval = 25s\n",
        "listeners.pub.longpoll.poll_timeout = 40s\n"
    ]),
    ?assertEqual(true, key_value:get([websocket, compress], Spec)),
    ?assertEqual(9, key_value:get([websocket, deflate_opts, level], Spec)),
    ?assertEqual(
        8388608, key_value:get([websocket, max_frame_size], Spec)
    ),
    ?assertEqual(4, key_value:get([websocket, ping, max_attempts], Spec)),
    ?assertEqual(25000, key_value:get([sse, ping, interval], Spec)),
    ?assertEqual(40000, key_value:get([longpoll, poll_timeout], Spec)).

listeners_do_not_share_option_values(Config) ->
    %% Two listeners each setting the same key must keep their own value. A
    %% target that named the fuzzy variable instead of collecting per name
    %% collapsed both into one entry, which is the failure this guards.
    Inventory = inventory(Config, [
        "listeners.a.transport = tcp\n",
        "listeners.a.protocol = wamp_rawsocket\n",
        "listeners.a.port = 18082\n",
        "listeners.a.backlog = 512\n",
        "listeners.b.transport = tcp\n",
        "listeners.b.protocol = wamp_rawsocket\n",
        "listeners.b.port = 18083\n",
        "listeners.b.backlog = 256\n"
    ]),
    ?assertEqual([a, b], lists:sort([N || {N, _} <- Inventory])),
    {a, A} = lists:keyfind(a, 1, Inventory),
    {b, B} = lists:keyfind(b, 1, Inventory),
    ?assertEqual(512, key_value:get([transport_opts, socket_opts, backlog], A)),
    ?assertEqual(256, key_value:get([transport_opts, socket_opts, backlog], B)),
    ?assertEqual(18082, maps:get(port, A)),
    ?assertEqual(18083, maps:get(port, B)).

malformed_ip_is_refused(Config) ->
    %% An unparseable address must fail the render. Passing the string through
    %% would put a value ranch rejects into `socket_opts' with nothing left to
    %% catch it.
    Result = render(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = wamp_rawsocket\n",
        "listeners.pub.port = 18082\n",
        "listeners.pub.ip = not.an.address\n"
    ]),
    ?assertMatch({error, apply_translations, _}, Result).

deflate_level_out_of_range_is_refused(Config) ->
    %% The legacy `{mapping, "wamp.websocket.deflate.level"}' translation
    %% range-checks 0..9. Folding it into the single listeners translation
    %% must keep the check.
    Result = render(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = wamp_ws\n",
        "listeners.pub.websocket.deflate.level = 12\n"
    ]),
    ?assertMatch({error, apply_translations, _}, Result).

no_listener_configured_renders_no_inventory_key(Config) ->
    %% A `bondy.conf' that names no listener must leave `bondy_router.listeners'
    %% ABSENT, not render an empty list: `bondy_listener_manager:init/0'
    %% distinguishes the two, and `[]' would start no listeners at all.
    %% This holds because the section is default-free:
    %% `cuttlefish_generator:apply_mappings/2' keeps a translation only when at
    %% least one of its mappings has a default or appears in the conf
    %% (:144-167), so with neither, `bondy_router.listeners' lands in
    %% `TranslationsToDrop'.
    AppEnv = render(Config, ["registry.rib.check_interval = 5m\n"]),
    ?assertMatch(L when is_list(L), AppEnv),
    Router = proplists:get_value(bondy_router, AppEnv, []),
    ?assertNot(proplists:is_defined(listeners, Router)),
    %% The literal `'$name'' key is the failure a per-listener target produces.
    %% Nothing in this schema writes it.
    ?assertNot(proplists:is_defined('$name', Router)).

enabled_off_reaches_the_spec(Config) ->
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = wamp_rawsocket\n",
        "listeners.pub.port = 18082\n",
        "listeners.pub.enabled = off\n"
    ]),
    ?assertEqual(false, maps:get(enabled, Spec)).

port_out_of_range_is_refused(Config) ->
    %% The legacy `port_number' validator's predicate,
    %% `(Port band bnot 16#ffff) =:= 0', rejects any value outside 0..65535.
    %% A `$name' mapping cannot run a `{validators, ...}', so without an
    %% equivalent check in the translation this renders cleanly today and
    %% only fails later, inside ranch.
    Result = render(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = wamp_rawsocket\n",
        "listeners.pub.port = 99999\n"
    ]),
    ?assertMatch({error, apply_translations, _}, Result).

stream_and_http_integer_options_reject_non_positive_values(Config) ->
    %% None of the datatypes of the keys below admit an atom, so checking the
    %% raw conf value cannot reject a legitimate default.
    %%
    %% `http.max_cookies' is checked as a positive integer with the rest:
    %% cowlib's
    %% own type for it is `non_neg_integer()', and zero there means every
    %% request
    %% carrying a Cookie header at all is answered with a 400 — which would
    %% break the OIDC and CSRF flows on the listener.
    Base = [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = wamp_ws\n"
    ],
    BadLines = [
        "listeners.pub.acceptors_pool_size = 0\n",
        "listeners.pub.backlog = 0\n",
        "listeners.pub.ping.max_attempts = 0\n",
        "listeners.pub.websocket.ping.max_attempts = 0\n",
        "listeners.pub.http.max_headers = 0\n",
        "listeners.pub.http.max_cookies = 0\n"
    ],
    [
        ?assertMatch(
            {error, apply_translations, _}, render(Config, Base ++ [Line])
        )
     || Line <- BadLines
    ],
    %% The lower bound itself is a legitimate value, not a rejected one.
    [{pub, Spec}] = inventory(Config, Base ++ ["listeners.pub.backlog = 1\n"]),
    ?assertEqual(
        1, key_value:get([transport_opts, socket_opts, backlog], Spec)
    ).

http_max_header_list_size_stays_within_32_bits(Config) ->
    %% HTTP/2 SETTINGS carries the value in 32 bits, and cow_http2 truncates a
    %% wider one without error. Both bounds are accepted; one past each is
    %% refused.
    Base = [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = wamp_ws\n"
    ],
    Line = fun(V) ->
        "listeners.pub.http.max_header_list_size = " ++
            integer_to_list(V) ++ "\n"
    end,
    [
        ?assertMatch(
            {error, apply_translations, _}, render(Config, Base ++ [Line(V)])
        )
     || V <- [0, 16#100000000]
    ],
    [
        begin
            [{pub, Spec}] = inventory(Config, Base ++ [Line(V)]),
            ?assertEqual(
                V, key_value:get([protocol_opts, max_header_list_size], Spec)
            )
        end
     || V <- [1, 16#ffffffff]
    ].

cors_max_age_rejects_negative(Config) ->
    %% `api_gateway.http.cors.max_age' carried
    %% `{validators, ["non_neg_integer"]}'. `wamp.tcp.*' has no `cors', so
    %% this key has exactly one legacy origin.
    BadResult = render(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = api_gateway\n",
        "listeners.pub.cors.max_age = -1\n"
    ]),
    ?assertMatch({error, apply_translations, _}, BadResult),
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = api_gateway\n",
        "listeners.pub.cors.max_age = 0\n"
    ]),
    ?assertEqual(<<"0">>, key_value:get([cors, max_age], Spec)).

%% A node or listener budget outside the bounds the token bucket accepts
%% (`bondy_rate_limit_test:schema_bounds_are_the_bucket_bounds`) is refused
%% here, so it never reaches a check that would raise. Each bound renders; one
%% past it does not.
rate_limit_budgets_stay_within_the_bucket_bounds(Config) ->
    Listener = [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = api_gateway\n"
    ],
    %% The key under test, and its sibling at 1: a listener budget states both
    %% numbers (`a_listener_budget_states_its_numbers/1`).
    Line = fun(Prefix, Key, V) ->
        Sibling =
            case Key of
                "rate" -> "capacity";
                "capacity" -> "rate"
            end,
        Prefix ++ Key ++ " = " ++ integer_to_list(V) ++ "\n" ++ Prefix ++
            Sibling ++ " = 1\n"
    end,
    Cases = [
        {Prefix, Key, V}
     || Prefix <- [
            "security.rate_limit.http.", "listeners.pub.rate_limit.http."
        ],
        {Key, V} <- [
            {"rate", 0},
            {"rate", -1},
            {"rate", 1_000_001},
            {"capacity", 0},
            {"capacity", 4_611_686_019}
        ]
    ],
    [
        ?assertMatch(
            {error, _, _},
            render(Config, Listener ++ [Line(Prefix, Key, V)]),
            {Prefix, Key, V}
        )
     || {Prefix, Key, V} <- Cases
    ],
    Accepted = [
        {Prefix, Key, V}
     || Prefix <- [
            "security.rate_limit.http.", "listeners.pub.rate_limit.http."
        ],
        {Key, V} <- [
            {"rate", 1},
            {"rate", 1_000_000},
            {"capacity", 1},
            {"capacity", 4_611_686_018}
        ]
    ],
    [
        ?assert(
            is_list(render(Config, Listener ++ [Line(Prefix, Key, V)]))
        )
     || {Prefix, Key, V} <- Accepted
    ].

%% Listener keys have no defaults, so a listener class block in force states its
%% `rate` and `capacity`; a block missing either is refused, where it used to
%% take numbers from a table in the code. A parked block (`enabled = off`) may
%% omit them.
a_listener_budget_states_its_numbers(Config) ->
    Base = [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.services = api_gateway\n"
    ],
    Block = "listeners.pub.rate_limit.http.",
    Refused = [
        [Block ++ "enabled = on\n"],
        [Block ++ "rate = 5\n"],
        [Block ++ "capacity = 5\n"],
        [Block ++ "enabled = on\n", Block ++ "rate = 5\n"]
    ],
    [
        ?assertMatch({error, _, _}, render(Config, Base ++ Lines), Lines)
     || Lines <- Refused
    ],
    [{pub, Parked}] = inventory(Config, Base ++ [Block ++ "enabled = off\n"]),
    ?assertEqual(
        #{http => #{enabled => false}}, maps:get(rate_limit, Parked)
    ),
    [{pub, Stated}] = inventory(
        Config, Base ++ [Block ++ "rate = 5\n", Block ++ "capacity = 7\n"]
    ),
    ?assertEqual(
        #{http => #{rate => 5, capacity => 7}}, maps:get(rate_limit, Stated)
    ).

%% The node switch alone renders every class with the schema's default numbers,
%% and `message` off. The schema is where those defaults live: the code has no
%% table of its own.
the_node_switch_renders_every_class_at_its_default(Config) ->
    AppEnv = render(Config, ["security.rate_limit.enabled = on\n"]),
    Router = proplists:get_value(bondy_router, AppEnv, []),
    ?assertEqual(
        #{
            enabled => true,
            handshake => #{rate => 10, capacity => 50},
            auth => #{rate => 5, capacity => 20},
            connection => #{rate => 20, capacity => 100},
            http => #{rate => 100, capacity => 500},
            message => #{enabled => false, rate => 1000, capacity => 2000}
        },
        key_value:get([security, rate_limit], Router)
    ).

linger_timeout_rejects_below_minus_one(Config) ->
    %% `wamp.tcp.linger.timeout' carried
    %% `{validators, ["duration or -1..0"]}', whose actual predicate is
    %% `N >= -1' with no upper bound. Its `http.' sibling,
    %% `api_gateway.http.linger.timeout', carried no validator at all, so
    %% the check applies to the flat key only — see
    %% `http_and_stream_idle_timeout_are_distinct' for the `http.' one still
    %% rendering.
    Result = render(Config, [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = wamp_rawsocket\n",
        "listeners.pub.port = 18080\n",
        "listeners.pub.linger.timeout = -2\n"
    ]),
    ?assertMatch({error, apply_translations, _}, Result).

linger_timeout_is_in_seconds(Config) ->
    %% `bondy_config' passes this value straight into `{linger, {true, N}}',
    %% and `inet' documents that component as SECONDS
    %% (`kernel/src/inet.erl:1124', OTP 28.5). A `{duration, ms}' datatype
    %% would render `1s' as 1000 and ask the kernel for a 1000-SECOND blocking
    %% close. The assertion is `1'.
    Linger = fun(Value) ->
        [{raw, Spec}] = inventory(Config, [
            "listeners.raw.transport = tcp\n",
            "listeners.raw.protocol = wamp_rawsocket\n",
            "listeners.raw.port = 18082\n",
            "listeners.raw.linger.timeout = " ++ Value ++ "\n"
        ]),
        key_value:get(
            [transport_opts, socket_opts, linger_timeout], Spec, undefined
        )
    end,

    ?assertEqual(1, Linger("1s")),
    ?assertEqual(30, Linger("30s")),
    ?assertEqual(60, Linger("1m")),

    %% A sub-second value rounds UP, so it can never reach the socket as `0'.
    %% That matters more than the rounding does: `{linger, {true, 0}}' is not
    %% "linger briefly", it is abort on close — discard the send buffer, send
    %% RST — so a `500ms' that floored to zero would silently turn a graceful
    %% close into a reset. `cuttlefish_duration:parse/2' uses
    %% `cuttlefish_util:ceiling/1'.
    ?assertEqual(1, Linger("500ms")),
    ?assertEqual(1, Linger("1ms")),
    ?assertEqual(2, Linger("1500ms")),

    %% A bare integer is NOT unit-converted by cuttlefish, so it means
    %% seconds. It is also the form the `-1' sentinel arrives in — `"-1"' as a
    %% duration STRING is a parse error — which is why the datatype keeps its
    %% `integer' alternative.
    ?assertEqual(1, Linger("1")),
    ?assertEqual(-1, Linger("-1")).

a_security_header_can_be_switched_off_on_its_own(Config) ->
    %% `security_headers.enabled = off' is all-or-nothing, so a per-header
    %% value meaning "off" is the only way to keep two headers and drop the
    %% third. It matters most for `hsts', which a TLS listener sends by
    %% default.
    [{pub, Spec}] = inventory(Config, [
        "listeners.pub.transport = tls\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18083\n",
        "listeners.pub.services = api_gateway\n",
        "listeners.pub.tls.certfile = /tmp/c.pem\n",
        "listeners.pub.tls.keyfile = /tmp/k.pem\n",
        "listeners.pub.security_headers.hsts = off\n",
        "listeners.pub.security_headers.frame_options = SAMEORIGIN\n"
    ]),
    Headers = key_value:get([security_headers], Spec, #{}),

    %% `off' renders as `undefined', which is what
    %% `bondy_http_security_headers:build_headers/2' drops, and what beats the
    %% TLS listener's HSTS default in `with_option_defaults/1' — the merge fills
    %% only ABSENT keys, so a present `undefined' wins.
    ?assertEqual(undefined, key_value:get(hsts, Headers, missing)),

    %% The sibling is unaffected: this is per-header, not another `enabled'.
    ?assertEqual(
        ~"SAMEORIGIN", key_value:get(frame_options, Headers, missing)
    ),

    %% And a real value is still a binary rather than an atom, so the extended
    %% datatype falls through to `string' for everything that is not literally
    %% `off'. `office' is a value, not a typo.
    [{pub2, Spec2}] = inventory(Config, [
        "listeners.pub2.transport = tcp\n",
        "listeners.pub2.protocol = http\n",
        "listeners.pub2.port = 18080\n",
        "listeners.pub2.services = api_gateway\n",
        "listeners.pub2.security_headers.frame_options = office\n"
    ]),
    ?assertEqual(
        ~"office",
        key_value:get([security_headers, frame_options], Spec2, missing)
    ).

all_116_keys_reach_their_documented_paths(Config) ->
    %% Pins the hand-written route table: renders every one of the 116
    %% `listeners.$name.*' keys in a single listener and asserts the whole
    %% resulting spec, so a wrong path silently relocating an operator's
    %% setting shows up as a map mismatch rather than passing unnoticed.
    Lines = [
        "listeners.pub.transport = tcp\n",
        "listeners.pub.protocol = http\n",
        "listeners.pub.port = 18099\n",
        "listeners.pub.path = /tmp/bondy-pub.sock\n",
        "listeners.pub.services = api_gateway, wamp_ws\n",
        "listeners.pub.enabled = on\n",
        "listeners.pub.start_phase = early\n",
        "listeners.pub.ip = 127.0.0.1\n",
        "listeners.pub.ip_version = 4\n",
        "listeners.pub.acceptors_pool_size = 16\n",
        "listeners.pub.max_connections = 4096\n",
        "listeners.pub.backlog = 1024\n",
        "listeners.pub.keepalive = on\n",
        "listeners.pub.nodelay = on\n",
        "listeners.pub.reuseport = on\n",
        "listeners.pub.sndbuf = 64KB\n",
        "listeners.pub.recbuf = 64KB\n",
        "listeners.pub.buffer = 128KB\n",
        "listeners.pub.handshake_timeout = 5s\n",
        "listeners.pub.linger.timeout = 2s\n",
        "listeners.pub.idle_timeout = 30s\n",
        "listeners.pub.auth_timeout = 7s\n",
        "listeners.pub.hibernate = idle\n",
        "listeners.pub.proxy_protocol = on\n",
        "listeners.pub.proxy_protocol.mode = strict\n",
        "listeners.pub.proxy_protocol.trusted_proxies = 10.0.0.0/8\n",
        "listeners.pub.ping.enabled = on\n",
        "listeners.pub.ping.idle_timeout = 10s\n",
        "listeners.pub.ping.timeout = 5s\n",
        "listeners.pub.ping.max_attempts = 3\n",
        "listeners.pub.http.active_n = 5\n",
        "listeners.pub.http.buffer.min = 1KB\n",
        "listeners.pub.http.buffer.max = 128KB\n",
        "listeners.pub.http.idle_timeout = 45s\n",
        "listeners.pub.http.inactivity_timeout = 60s\n",
        "listeners.pub.http.initial_stream_flow_size = 64KB\n",
        "listeners.pub.http.invalid_response_headers = error_terminate\n",
        "listeners.pub.http.linger.timeout = 4s\n",
        "listeners.pub.http.max_authority_length = 255\n",
        "listeners.pub.http.max_authorization_header_value_length = 8192\n",
        "listeners.pub.http.max_concurrent_streams = 128\n",
        "listeners.pub.http.max_cookie_header_value_length = 4096\n",
        "listeners.pub.http.max_cookies = 50\n",
        "listeners.pub.http.max_empty_lines = 5\n",
        "listeners.pub.http.max_header_list_size = 65536\n",
        "listeners.pub.http.max_header_name_length = 64\n",
        "listeners.pub.http.max_header_value_length = 4096\n",
        "listeners.pub.http.max_headers = 100\n",
        "listeners.pub.http.max_keepalive = 1000\n",
        "listeners.pub.http.max_method_length = 32\n",
        "listeners.pub.http.max_request_line_length = 8000\n",
        "listeners.pub.http.max_skip_body_length = 1000000\n",
        "listeners.pub.http.request_timeout = 5s\n",
        "listeners.pub.http.reset_idle_timeout_on_send = on\n",
        "listeners.pub.http.sendfile = on\n",
        "listeners.pub.http.versions = 2, 1.1\n",
        "listeners.pub.cors.enabled = on\n",
        "listeners.pub.cors.allowed_origins = https://a.example.com\n",
        "listeners.pub.cors.allowed_methods = GET,POST\n",
        "listeners.pub.cors.allowed_headers = content-type\n",
        "listeners.pub.cors.max_age = 3600\n",
        "listeners.pub.security_headers.enabled = on\n",
        "listeners.pub.security_headers.hsts = max-age=31536000\n",
        "listeners.pub.security_headers.frame_options = DENY\n",
        "listeners.pub.security_headers.content_type_options = nosniff\n",
        "listeners.pub.security_headers.content_security_policy = "
        "default-src 'self'\n",
        "listeners.pub.server_header = bondy-test\n",
        "listeners.pub.websocket.ping.enabled = on\n",
        "listeners.pub.websocket.ping.idle_timeout = 15s\n",
        "listeners.pub.websocket.ping.timeout = 5s\n",
        "listeners.pub.websocket.ping.max_attempts = 4\n",
        "listeners.pub.websocket.idle_timeout = 60s\n",
        "listeners.pub.websocket.max_frame_size = 8MB\n",
        "listeners.pub.websocket.hibernate = idle\n",
        "listeners.pub.websocket.compression_enabled = on\n",
        "listeners.pub.websocket.deflate.level = 6\n",
        "listeners.pub.websocket.deflate.mem_level = 8\n",
        "listeners.pub.websocket.deflate.strategy = default\n",
        "listeners.pub.websocket.deflate.server_context_takeover = takeover\n",
        "listeners.pub.websocket.deflate.client_context_takeover = "
        "no_takeover\n",
        "listeners.pub.websocket.deflate.server_max_window_bits = 12\n",
        "listeners.pub.websocket.deflate.client_max_window_bits = 10\n",
        "listeners.pub.sse.ping.enabled = on\n",
        "listeners.pub.sse.ping.interval = 20s\n",
        "listeners.pub.sse.idle_timeout = 90s\n",
        "listeners.pub.longpoll.poll_timeout = 25s\n",
        "listeners.pub.longpoll.idle_timeout = 30s\n",
        "listeners.pub.mcp.protocol_versions = 2026-07-28, 2025-11-25\n",
        "listeners.pub.mcp.public_base_uri = https://mcp.example.com\n",
        "listeners.pub.mcp.max_body_size = 2MB\n",
        "listeners.pub.mcp.max_inflight = 32\n",
        "listeners.pub.mcp.idle_timeout = 5m\n",
        "listeners.pub.mcp.list.default_page_size = 100\n",
        "listeners.pub.mcp.schema.max_depth = 16\n",
        "listeners.pub.mcp.schema.max_validation_ms = 100ms\n",
        "listeners.pub.rate_limit.connection.enabled = on\n",
        "listeners.pub.rate_limit.connection.rate = 30\n",
        "listeners.pub.rate_limit.connection.capacity = 60\n",
        "listeners.pub.rate_limit.handshake.enabled = on\n",
        "listeners.pub.rate_limit.handshake.rate = 10\n",
        "listeners.pub.rate_limit.handshake.capacity = 20\n",
        "listeners.pub.rate_limit.auth.enabled = on\n",
        "listeners.pub.rate_limit.auth.rate = 5\n",
        "listeners.pub.rate_limit.auth.capacity = 10\n",
        "listeners.pub.rate_limit.http.enabled = on\n",
        "listeners.pub.rate_limit.http.rate = 50\n",
        "listeners.pub.rate_limit.http.capacity = 100\n",
        "listeners.pub.rate_limit.message.enabled = on\n",
        "listeners.pub.rate_limit.message.rate = 500\n",
        "listeners.pub.rate_limit.message.capacity = 1000\n",
        "listeners.pub.tls.certfile = /tmp/certs/cert.pem\n",
        "listeners.pub.tls.keyfile = /tmp/certs/key.pem\n",
        "listeners.pub.tls.cacertfile = /tmp/certs/ca.pem\n",
        "listeners.pub.tls.versions = 1.2, 1.3\n",
        "listeners.pub.tls.verify = verify_peer\n",
        "listeners.pub.tls.fail_if_no_peer_cert = on\n"
    ],
    [{pub, Spec}] = inventory(Config, Lines),
    Expected = #{
        transport => tcp,
        protocol => http,
        port => 18099,
        path => "/tmp/bondy-pub.sock",
        services => [api_gateway, wamp_ws],
        enabled => true,
        start_phase => early,
        ip => {127, 0, 0, 1},
        server_header => "bondy-test",
        transport_opts => #{
            num_acceptors => 16,
            max_connections => 4096,
            handshake_timeout => 5000,
            socket_opts => #{
                ip_version => inet,
                backlog => 1024,
                keepalive => true,
                nodelay => true,
                reuseport => true,
                sndbuf => 65536,
                recbuf => 65536,
                buffer => 131072,
                %% Seconds, from `linger.timeout = 2s'. The `http.' sibling
                %% below is milliseconds; see
                %% `http_and_stream_idle_timeout_are_distinct'.
                linger_timeout => 2
            }
        },
        idle_timeout => 30000,
        auth_timeout => 7000,
        hibernate => idle,
        proxy_protocol => #{
            enabled => true,
            mode => strict,
            trusted_proxies => "10.0.0.0/8"
        },
        ping => #{
            enabled => true,
            idle_timeout => 10000,
            timeout => 5000,
            max_attempts => 3
        },
        rate_limit => #{
            connection => #{enabled => true, rate => 30, capacity => 60},
            handshake => #{enabled => true, rate => 10, capacity => 20},
            auth => #{enabled => true, rate => 5, capacity => 10},
            http => #{enabled => true, rate => 50, capacity => 100},
            message => #{enabled => true, rate => 500, capacity => 1000}
        },
        protocol_opts => #{
            active_n => 5,
            dynamic_buffer => #{min => 1024, max => 131072},
            idle_timeout => 45000,
            inactivity_timeout => 60000,
            initial_stream_flow_size => 65536,
            invalid_response_headers => error_terminate,
            linger_timeout => 4000,
            max_authority_length => 255,
            max_authorization_header_value_length => 8192,
            max_concurrent_streams => 128,
            max_cookie_header_value_length => 4096,
            %% Rendered into `protocol_opts' with the rest of the
            %% `listeners.$name.http.*' block although Cowboy's protocol loop
            %% does not read it: cowlib takes it per call, and
            %% `bondy_http_utils:parse_cookies/1' reads it back from here.
            max_cookies => 50,
            max_empty_lines => 5,
            max_header_list_size => 65536,
            max_header_name_length => 64,
            max_header_value_length => 4096,
            max_headers => 100,
            max_keepalive => 1000,
            max_method_length => 32,
            max_request_line_length => 8000,
            max_skip_body_length => 1000000,
            request_timeout => 5000,
            reset_idle_timeout_on_send => true,
            sendfile => true
        },
        %% NOT inside `protocol_opts': `bondy_listener_ranch' consumes it to
        %% derive ALPN and Cowboy's `protocols'; Cowboy itself never reads a
        %% `versions' key. The h2-first order also proves rendering preserves
        %% the operator's order rather than normalising it.
        http_versions => [http2, http],
        cors => #{
            enabled => true,
            allowed_origins => [<<"https://a.example.com">>],
            allowed_methods => <<"GET,POST">>,
            allowed_headers => <<"content-type">>,
            max_age => <<"3600">>
        },
        security_headers => #{
            enabled => true,
            hsts => <<"max-age=31536000">>,
            frame_options => <<"DENY">>,
            content_type_options => <<"nosniff">>,
            content_security_policy => <<"default-src 'self'">>
        },
        websocket => #{
            ping => #{
                enabled => true,
                idle_timeout => 15000,
                timeout => 5000,
                max_attempts => 4
            },
            idle_timeout => 60000,
            max_frame_size => 8388608,
            hibernate => idle,
            compress => true,
            deflate_opts => #{
                level => 6,
                mem_level => 8,
                strategy => default,
                server_context_takeover => takeover,
                client_context_takeover => no_takeover,
                server_max_window_bits => 12,
                client_max_window_bits => 10
            }
        },
        sse => #{
            ping => #{enabled => true, interval => 20000},
            idle_timeout => 90000
        },
        longpoll => #{
            poll_timeout => 25000,
            idle_timeout => 30000
        },
        mcp => #{
            protocol_versions => [<<"2026-07-28">>, <<"2025-11-25">>],
            public_base_uri => <<"https://mcp.example.com">>,
            max_body_size => 2097152,
            max_inflight => 32,
            idle_timeout => 300000,
            list => #{default_page_size => 100},
            schema => #{max_depth => 16, max_validation_ms => 100}
        },
        tls => #{
            certfile => "/tmp/certs/cert.pem",
            keyfile => "/tmp/certs/key.pem",
            cacertfile => "/tmp/certs/ca.pem",
            versions => ['tlsv1.2', 'tlsv1.3'],
            verify => verify_peer,
            fail_if_no_peer_cert => true
        }
    },
    ?assertEqual(Expected, Spec).

%% The release ships the conf cuttlefish generates from the schemas. A live
%% line for a `$name` key declares an instance named after the variable, which
%% the translation then validates as a real one.
the_generated_conf_names_no_instance(Config) ->
    Schema = cuttlefish_schema:files(
        filelib:wildcard(filename:join(?config(schema_dir, Config), "*.schema"))
    ),
    {_, Mappings, _} = Schema,
    Generated = cuttlefish_conf:generate(Mappings),
    Live = [
        hd(string:split(Line, " = "))
     || Line <- Generated, Line =/= "", not lists:prefix("##", Line)
    ],
    Phantoms = [
        cuttlefish_variable:format(
            cuttlefish_variable:replace_match(Var, undefined)
        )
     || M <- Mappings,
        Var <- [cuttlefish_mapping:variable(M)],
        lists:any(fun(Token) -> hd(Token) =:= $$ end, Var),
        cuttlefish_mapping:include_default(M) =:= undefined
    ],
    ?assertEqual([], [Key || Key <- Live, lists:member(Key, Phantoms)]),
    File = filename:join(?config(priv_dir, Config), "generated.conf"),
    ok = file:write_file(File, [[Line, $\n] || Line <- Generated]),
    ?assertMatch(
        [_ | _],
        cuttlefish_generator:map(Schema, cuttlefish_conf:file(File))
    ).

oidc_provider_keys_render(Config) ->
    Providers = oidc_providers(Config, [
        "security.oidc.providers.okta.issuer = https://example.okta.com\n",
        "security.oidc.providers.okta.client_id = bondy\n",
        "security.oidc.providers.okta.client_secret = s3cret\n",
        "security.oidc.providers.dev.issuer = http://localhost:8080/realms/dev\n",
        "security.oidc.providers.dev.client_id = bondy-dev\n",
        "security.oidc.providers.dev.allow_unsafe_http = on\n"
    ]),
    ?assertEqual(
        #{
            ~"okta" => #{
                issuer => ~"https://example.okta.com",
                client_id => ~"bondy",
                client_secret => ~"s3cret",
                allow_unsafe_http => false
            },
            ~"dev" => #{
                issuer => ~"http://localhost:8080/realms/dev",
                client_id => ~"bondy-dev",
                allow_unsafe_http => true
            }
        },
        Providers
    ).

oidc_provider_without_issuer_is_left_out(Config) ->
    {Providers, Warnings} = oidc_providers_and_warnings(Config, [
        "security.oidc.providers.okta.client_id = bondy\n",
        "security.oidc.providers.corp.issuer = https://id.example.com\n",
        "security.oidc.providers.corp.client_id = bondy\n"
    ]),
    ?assertEqual([~"corp"], maps:keys(Providers)),
    ?assertMatch(["security.oidc.providers.okta is left out" ++ _], Warnings).

oidc_provider_with_a_non_http_issuer_is_left_out(Config) ->
    {Providers, Warnings} = oidc_providers_and_warnings(Config, [
        "security.oidc.providers.okta.issuer = example.okta.com\n",
        "security.oidc.providers.okta.client_id = bondy\n",
        "security.oidc.providers.corp.issuer = https://id.example.com\n",
        "security.oidc.providers.corp.client_id = bondy\n"
    ]),
    ?assertEqual([~"corp"], maps:keys(Providers)),
    ?assertMatch(["security.oidc.providers.okta is left out" ++ _], Warnings).

%% =============================================================================
%% HELPERS
%% =============================================================================

%% Renders `Lines' (a bondy.conf fragment) and returns the generated app env,
%% or cuttlefish's `{error, Phase, Errors}'.
render(Config, Lines) ->
    Dir = ?config(priv_dir, Config),
    File = filename:join(Dir, "bondy_" ++ os:getpid() ++ ".conf"),
    ok = file:write_file(File, iolist_to_binary(Lines)),
    Schema = cuttlefish_schema:files(
        filelib:wildcard(filename:join(?config(schema_dir, Config), "*.schema"))
    ),
    Conf = cuttlefish_conf:file(File),
    cuttlefish_generator:map(Schema, Conf).

%% `oauth2.refresh_token.limit' is the number of tokens a user may hold
%% (`bondy_oauth_token_store_SUITE' sets the same application key as a count).
refresh_token_limit_is_a_token_count(Config) ->
    Observed = [
        {Line, max_tokens_per_user(Config, Line)}
     || Line <- [
            [],
            ["oauth2.refresh_token.limit = 40\n"],
            ["oauth2.refresh_token.limit = 25KB\n"],
            ["oauth2.refresh_token.limit = 0\n"]
        ]
    ],
    ?assertMatch(
        [
            {[], {ok, 25}},
            {_, {ok, 40}},
            {_, {refused, _}},
            {_, {refused, _}}
        ],
        Observed
    ).

%% Renders and returns `bondy_router.listeners', failing the case if the render
%% itself failed.
inventory(Config, Lines) ->
    case render(Config, Lines) of
        {error, _, _} = Error ->
            ct:fail({render_failed, Error});
        AppEnv ->
            proplists:get_value(
                listeners,
                proplists:get_value(bondy_router, AppEnv, []),
                undefined
            )
    end.

%% Renders and returns `bondy_router.security.oidc.providers', failing the case
%% if the render itself failed.
oidc_providers(Config, Lines) ->
    case render(Config, Lines) of
        {error, _, _} = Error ->
            ct:fail({render_failed, Error});
        AppEnv ->
            Router = proplists:get_value(bondy_router, AppEnv, []),
            key_value:get([security, oidc, providers], Router, undefined)
    end.

%% Renders `Lines' and returns `bondy_router.security.oidc.providers' with the
%% warnings logged while rendering.
oidc_providers_and_warnings(Config, Lines) ->
    Id = conf_schema_suite_warnings,
    ok = logger:add_handler(Id, ?MODULE, #{
        level => warning, config => #{pid => self()}
    }),
    try
        Providers = oidc_providers(Config, Lines),
        {Providers, warnings([])}
    after
        ok = logger:remove_handler(Id)
    end.

warnings(Acc) ->
    receive
        {cuttlefish_warning, Text} -> warnings([Text | Acc])
    after 200 ->
        lists:reverse(Acc)
    end.

log(#{level := warning, msg := {Format, Args}}, #{config := #{pid := Pid}}) when
    is_list(Format), is_list(Args)
->
    Text = lists:flatten(io_lib:format(Format, Args)),
    Pid ! {cuttlefish_warning, Text};
log(#{}, #{config := #{pid := _}}) ->
    ok.

%% Walks up from this module's beam and from the current directory looking for
%% the directory that holds `schema/bondy.schema'. CT runs with its own working
%% directory, so neither a relative path nor the cwd alone locates the schema.
repo_root() ->
    Candidates = [filename:dirname(code:which(?MODULE)), cwd()],
    case lists:filtermap(fun walk_up/1, Candidates) of
        [Root | _] -> Root;
        [] -> ct:fail({schema_dir_not_found, Candidates})
    end.

cwd() ->
    {ok, Dir} = file:get_cwd(),
    Dir.

walk_up(Dir) -> walk_up(Dir, 10).

walk_up(_Dir, 0) ->
    false;
walk_up(Dir, N) ->
    case filelib:is_regular(filename:join([Dir, "schema", "bondy.schema"])) of
        true ->
            {true, Dir};
        false ->
            case filename:dirname(Dir) of
                Dir -> false;
                Parent -> walk_up(Parent, N - 1)
            end
    end.

max_tokens_per_user(Config, Lines) ->
    case render(Config, Lines) of
        {error, Phase, _} ->
            {refused, Phase};
        AppEnv when is_list(AppEnv) ->
            Router = proplists:get_value(bondy_router, AppEnv, []),
            {ok, key_value:get([oauth2, max_tokens_per_user], Router)}
    end.

%% The `cluster.peer_auth.*` keys render the values Partisan reads: methods as
%% atoms in the order written, keys as binaries. With the keys unset the
%% options are absent, so Partisan's defaults apply.
peer_auth_keys_reach_partisan(Config) ->
    Partisan = fun(Lines) ->
        proplists:get_value(partisan, render(Config, Lines), [])
    end,
    Set = Partisan([
        "cluster.peer_auth.methods = gossip_keyring, hmac_secret\n",
        "cluster.peer_auth.secret = 0123456789abcdef0123456789abcdef\n",
        "cluster.peer_auth.keyring = first-key-of-the-ring, second-key-of-ring\n"
    ]),
    ?assertEqual(
        [gossip_keyring, hmac_secret],
        proplists:get_value(peer_auth_methods, Set)
    ),
    ?assertEqual(
        ~"0123456789abcdef0123456789abcdef",
        proplists:get_value(peer_auth_secret, Set)
    ),
    ?assertEqual(
        [~"first-key-of-the-ring", ~"second-key-of-ring"],
        proplists:get_value(peer_auth_keyring, Set)
    ),
    Unset = Partisan([]),
    [
        ?assertNot(proplists:is_defined(Key, Unset), Key)
     || Key <- [peer_auth_methods, peer_auth_secret, peer_auth_keyring]
    ],
    ok.

an_unknown_peer_auth_method_is_refused(Config) ->
    ?assertMatch(
        {error, apply_translations, _},
        render(Config, ["cluster.peer_auth.methods = hmac_secret, cookie\n"])
    ).

%% Every form the option documents gives Partisan one flat list of addresses.
%% An address left empty by a stray comma is refused, and so is an IPv6
%% address that is not written as `[address]:port`.
listen_addresses_reach_partisan_as_a_flat_list(Config) ->
    Addrs = fun(Value) ->
        Rendered = render(Config, ["cluster.listen_addresses = ", Value, "\n"]),
        proplists:get_value(
            listen_addrs, proplists:get_value(partisan, Rendered, [])
        )
    end,
    A = ~"192.168.50.174:18086",
    B = ~"192.168.50.180:18086",
    C = ~"192.168.50.181:18086",
    ?assertEqual([A], Addrs("192.168.50.174:18086")),
    ?assertEqual([A], Addrs("[192.168.50.174:18086]")),
    ?assertEqual(
        [A, B], Addrs("192.168.50.174:18086, 192.168.50.180:18086")
    ),
    ?assertEqual(
        [A, B, C],
        Addrs(
            "[192.168.50.174:18086, 192.168.50.180:18086,"
            " 192.168.50.181:18086]"
        )
    ),
    %% An IPv6 address reaches Partisan as a tuple, in a list with or without
    %% the list brackets, and next to an IPv4 address.
    V6 = {{16#fd00, 0, 0, 0, 0, 0, 0, 1}, 18086},
    Loopback = {{0, 0, 0, 0, 0, 0, 0, 1}, 18087},
    ?assertEqual([V6], Addrs("[fd00::1]:18086")),
    ?assertEqual([V6], Addrs("[[fd00::1]:18086]")),
    ?assertEqual([V6, Loopback], Addrs("[fd00::1]:18086, [::1]:18087")),
    ?assertEqual([V6, Loopback], Addrs("[[fd00::1]:18086, [::1]:18087]")),
    ?assertEqual([A, V6], Addrs("192.168.50.174:18086, [fd00::1]:18086")),
    [
        ?assertMatch(
            {error, apply_translations, _},
            render(Config, ["cluster.listen_addresses = ", Bad, "\n"]),
            Bad
        )
     || Bad <- [
            "192.168.50.174:18086,",
            "fd00::1",
            "[fd00::1]",
            "[fd00::1]:0",
            "[fd00::1]:port",
            "[192.168.50.174]:18086"
        ]
    ],
    ok.

%% The release build reads every schema file as a template: two opening
%% braces start a tag, and a tag that names no release variable is replaced
%% with nothing. Outside a comment, every such pair must therefore be a tag
%% that names a variable of `config/prod/vars.config`. Erlang code with a
%% tuple nested in a tuple breaks this, and the schema then fails to parse in
%% the release build only.
%%
%% Not covered: the release build itself, and tags inside comments.
schema_braces_are_release_variables(Config) ->
    SchemaDir = ?config(schema_dir, Config),
    {ok, Vars} = file:consult(
        filename:join([repo_root(), "config", "prod", "vars.config"])
    ),
    Known = [atom_to_binary(Name) || {Name, _} <- Vars],
    Files =
        filelib:wildcard(filename:join(SchemaDir, "*.schema")) ++
            filelib:wildcard(filename:join([SchemaDir, "hidden", "*.schema"])),
    ?assertNotEqual([], Files),
    Offending = [
        {filename:basename(File), LineNo, Line}
     || File <- Files,
        {LineNo, Line} <- lists:enumerate(
            binary:split(element(2, file:read_file(File)), ~"\n", [global])
        ),
        re:run(Line, ~"^\\s*%") =:= nomatch,
        Pairs <- [length(binary:matches(Line, ~"{{"))],
        Pairs > 0,
        Tags <- [
            case
                re:run(Line, ~"{{([a-z_]+)}}", [global, {capture, [1], binary}])
            of
                {match, Matches} -> lists:append(Matches);
                nomatch -> []
            end
        ],
        length(Tags) =/= Pairs orelse Tags -- Known =/= []
    ],
    ?assertEqual([], Offending).

%% `cluster.tls.allow_insecure` was removed: the schema refuses a
%% configuration that sets it.
allow_insecure_is_not_a_key(Config) ->
    ?assertMatch(
        {error, transform_datatypes, _},
        render(Config, ["cluster.tls.allow_insecure = on\n"])
    ).

%% A key shorter than 16 characters, or with whitespace in it, is refused
%% where the configuration is read. The keyring
%% case has an empty key between two commas.
a_malformed_peer_auth_key_is_refused(Config) ->
    Methods = "cluster.peer_auth.methods = hmac_secret, gossip_keyring\n",
    [
        ?assertMatch(
            {error, apply_translations, _},
            render(Config, [Methods, Line]),
            Line
        )
     || Line <- [
            "cluster.peer_auth.secret = 0123456789abcde\n",
            "cluster.peer_auth.secret = 0123456789abcdef\tghij\n",
            "cluster.peer_auth.keyring = first-key-of-the-ring, short\n",
            "cluster.peer_auth.keyring = first-key-of-the-ring, , second-key-of-ring\n"
        ]
    ],
    ok.

%% A configuration with `cluster.enabled = off` and no `cluster.peer_auth.*`
%% key renders: clustering is off and no peer authentication option is set.
%% `bondy_cluster_standalone_SUITE` starts a node with these settings. The
%% control is the default, which renders clustering on.
a_standalone_conf_needs_no_peer_auth(Config) ->
    Enabled = fun(Rendered) ->
        proplists:get_value(
            enabled, proplists:get_value(bondy_cluster, Rendered, [])
        )
    end,
    Rendered = render(Config, ["cluster.enabled = off\n"]),
    ?assertEqual(false, Enabled(Rendered)),
    ?assertEqual(true, Enabled(render(Config, []))),
    Partisan = proplists:get_value(partisan, Rendered, []),
    [
        ?assertNot(proplists:is_defined(Key, Partisan), Key)
     || Key <- [peer_auth_methods, peer_auth_secret, peer_auth_keyring]
    ],
    ok.

%% A key with no method would be read by nothing: the node would start with
%% no peer authentication.
a_peer_auth_key_without_methods_is_refused(Config) ->
    [
        ?assertMatch(
            {error, apply_translations, _},
            render(Config, [Line]),
            Line
        )
     || Line <- [
            "cluster.peer_auth.secret = 0123456789abcdef0123456789abcdef\n",
            "cluster.peer_auth.keyring = first-key-of-the-ring\n"
        ]
    ],
    ok.

-define(CS_PRIVATE,
    "0101010101010101010101010101010101010101010101010101010101010101"
).
-define(CS_PUBLIC_2,
    "0202020202020202020202020202020202020202020202020202020202020202"
).
-define(CS_PUBLIC_3,
    "03030303030303030303030303030303030303030303030303030303030303AB"
).

%% `socket.sndbuf` and `socket.recbuf` of a Kafka client render the
%% `extra_sock_opts` that brod hands to `gen_tcp:connect/4`. The connect is
%% the check: it raises `badarg` on an option name inet does not know.
kafka_socket_buffers_are_socket_options(Config) ->
    Env = render(Config, [
        "broker_bridge.kafka.clients.default.socket.sndbuf = 1MB\n",
        "broker_bridge.kafka.clients.default.socket.recbuf = 2MB\n"
    ]),
    Bridges = proplists:get_value(
        bridges, proplists:get_value(bondy_broker_bridge, Env)
    ),
    Clients = proplists:get_value(
        clients, proplists:get_value(bondy_kafka_bridge, Bridges)
    ),
    SockOpts = proplists:get_value(
        extra_sock_opts, proplists:get_value(default, Clients)
    ),
    ?assertEqual(
        [{recbuf, 2097152}, {sndbuf, 1048576}], lists:sort(SockOpts)
    ),
    {ok, Listen} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    {ok, Socket} = gen_tcp:connect(
        {127, 0, 0, 1}, Port, [binary | SockOpts], 5000
    ),
    ok = gen_tcp:close(Socket),
    ok = gen_tcp:close(Listen).

%% The `cluster.peer_auth.cryptosign.*` keys render the map
%% `partisan_peer_auth_cryptosign:validate/1` reads: the private key and one
%% trusted key per node name, as hexadecimal binaries. Without the keys the
%% option is absent.
cryptosign_keys_reach_partisan(Config) ->
    Partisan = fun(Lines) ->
        proplists:get_value(partisan, render(Config, Lines), [])
    end,
    Set = Partisan([
        "cluster.peer_auth.methods = cryptosign\n",
        "cluster.peer_auth.cryptosign.private_key = " ?CS_PRIVATE "\n",
        "cluster.peer_auth.cryptosign.trusted_peers.1.node = "
        "bondy@node2.internal\n",
        "cluster.peer_auth.cryptosign.trusted_peers.1.public_key = "
        ?CS_PUBLIC_2
        "\n",
        "cluster.peer_auth.cryptosign.trusted_peers.b.node = bondy@10.0.0.3\n",
        "cluster.peer_auth.cryptosign.trusted_peers.b.public_key = "
        ?CS_PUBLIC_3
        "\n"
    ]),
    Expected = #{
        private_key => list_to_binary(?CS_PRIVATE),
        trusted_peers => #{
            ~"bondy@node2.internal" => list_to_binary(?CS_PUBLIC_2),
            ~"bondy@10.0.0.3" => list_to_binary(?CS_PUBLIC_3)
        }
    },
    ?assertEqual([cryptosign], proplists:get_value(peer_auth_methods, Set)),
    ?assertEqual(Expected, proplists:get_value(peer_auth_cryptosign, Set)),
    ?assertMatch(
        #{private_key := <<_:32/binary>>, trusted_peers := #{}},
        partisan_peer_auth_cryptosign:validate(Expected)
    ),
    ?assertNot(proplists:is_defined(peer_auth_cryptosign, Partisan([]))),
    ok.

%% A `cryptosign` configuration that would leave a node without a key, or
%% without a peer to admit, or keys that no method reads, or a key that is
%% not 64 hexadecimal characters, or two keys for one node name, is refused
%% where the configuration is read, with a message that names the key. The
%% control is the last render, which has every key.
an_incomplete_cryptosign_conf_is_refused(Config) ->
    Methods = "cluster.peer_auth.methods = cryptosign\n",
    Private = "cluster.peer_auth.cryptosign.private_key = " ?CS_PRIVATE "\n",
    Node = "cluster.peer_auth.cryptosign.trusted_peers.1.node = bondy@n2\n",
    Public =
        "cluster.peer_auth.cryptosign.trusted_peers.1.public_key = "
        ?CS_PUBLIC_2
        "\n",
    Hmac = [
        "cluster.peer_auth.methods = hmac_secret\n",
        "cluster.peer_auth.secret = 0123456789abcdef0123456789abcdef\n"
    ],
    Again = [
        "cluster.peer_auth.cryptosign.trusted_peers.2.node = bondy@n2\n",
        "cluster.peer_auth.cryptosign.trusted_peers.2.public_key = "
        ?CS_PUBLIC_3
        "\n"
    ],
    Short = "cluster.peer_auth.cryptosign.private_key = 0102\n",
    NotHex =
        "cluster.peer_auth.cryptosign.trusted_peers.1.public_key = "
        "zz02020202020202020202020202020202020202020202020202020202020202\n",
    Refusal = fun(Lines) ->
        {error, apply_translations, Detail} = render(Config, Lines),
        lists:flatten(io_lib:print(Detail, 1, 1000000, -1))
    end,
    [
        ?assertNotEqual(nomatch, string:find(Refusal(Lines), Why), Why)
     || {Lines, Why} <- [
            {[Methods, Node, Public], "private_key is not set"},
            {[Methods, Private], "trusted_peers is empty"},
            {[Methods, Private, Node], "1 has no public_key"},
            {[Methods, Private, Public], "1 has no node"},
            {[Private, Node, Public], "does not list cryptosign"},
            {Hmac ++ [Private, Node, Public], "does not list cryptosign"},
            {[Methods, Short, Node, Public], "private_key must be 64"},
            {[Methods, Private, Node, NotHex], "public_key must be 64"},
            {[Methods, Private, Node, Public | Again], "more than once"}
        ]
    ],
    ?assertMatch([_ | _], render(Config, [Methods, Private, Node, Public])),
    ok.
