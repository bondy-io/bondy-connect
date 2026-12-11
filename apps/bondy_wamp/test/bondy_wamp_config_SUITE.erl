%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_config_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("bondy_wamp.hrl").

-export([all/0]).
-export([init_per_suite/1]).
-export([end_per_suite/1]).
-export([end_per_testcase/2]).
-export([a_configured_json_encode_option_reaches_the_encoder/1]).
-export([a_removed_json_encode_option_stops_the_start/1]).

%% Serial: each case changes the `wamp` app env and the config built from it,
%% which every encode reads.
all() ->
    [
        a_configured_json_encode_option_reaches_the_encoder,
        a_removed_json_encode_option_stops_the_start
    ].

init_per_suite(Config) ->
    _ = application:ensure_all_started(bondy_wamp),
    [
        {env, application:get_env(wamp, serialization)},
        {stored, bondy_wamp_config:get(serialization)}
        | Config
    ].

end_per_suite(_) ->
    ok.

%% `init/0` stores only the keys the app env has, so the stored value is put
%% back by hand.
end_per_testcase(_, Config) ->
    ok =
        case ?config(env, Config) of
            {ok, Value} -> application:set_env(wamp, serialization, Value);
            undefined -> application:unset_env(wamp, serialization)
        end,
    ok = bondy_wamp_config:set(serialization, ?config(stored, Config)),
    Config.

%% `{wamp_binary, true}` set in the `wamp` app env survives `init/0`, and a
%% WAMP JSON encode applies it: bytes that are not UTF-8 travel in the WAMP
%% form. Before, `init/0` stored the option compacted to the bare atom
%% `wamp_binary`, and every WAMP JSON encode raised `function_clause`.
a_configured_json_encode_option_reaches_the_encoder(_) ->
    ok = application:set_env(
        wamp, serialization, [{json, [{encode, [{wamp_binary, true}]}]}]
    ),
    ok = bondy_wamp_config:init(),
    ?assertEqual(
        [{wamp_binary, true}],
        bondy_wamp_config:get([serialization, json, encode])
    ),
    Bytes = <<255, 0, 1>>,
    Event = bondy_wamp_message:event(1, 2, #{}, [Bytes]),
    ?assertEqual(
        iolist_to_binary([
            ~"[36,1,2,{},[\"\\u0000",
            base64:encode(Bytes),
            ~"\"]]"
        ]),
        iolist_to_binary(bondy_wamp_encoding:encode(Event, json))
    ).

%% A `float_format` left in the `wamp` app env by an earlier release stops
%% `init/0`, which runs when the app starts, and the error names the option.
a_removed_json_encode_option_stops_the_start(_) ->
    ok = application:set_env(
        wamp,
        serialization,
        [{json, [{encode, [{float_format, [{decimals, 16}]}]}]}]
    ),
    ?assertError({removed_option, float_format}, bondy_wamp_config:init()).
