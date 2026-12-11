%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_encoding_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("bondy_wamp.hrl").
-compile(export_all).

all() ->
    common:all().

groups() ->
    [{main, [parallel], common:tests(?MODULE)}].

%% =============================================================================
%% JSON
%% =============================================================================

init_per_suite(Config) ->
    _ = application:ensure_all_started(bondy_wamp),
    ok = bondy_wamp_config:init(),
    Config.

end_per_suite(_) ->
    ok.

hello_json_test(_) ->
    M = bondy_wamp_message:hello(<<"realm1">>, #{
        <<"roles">> => #{
            <<"caller">> => #{}
        }
    }),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),

    ?assertEqual(
        hello,
        bondy_wamp_encoding:decode_message_name({ws, text, json}, Bin)
    ),
    ?assertMatch(
        {[M], <<>>},
        bondy_wamp_encoding:decode({ws, text, json}, Bin)
    ).

welcome_json_test(_) ->
    M = bondy_wamp_message:welcome(1, #{
        <<"realm">> => <<"realm1">>,
        <<"authid">> => <<"foo">>,
        <<"authrole">> => <<"default">>,
        <<"roles">> => #{
            <<"dealer">> => #{},
            <<"broker">> => #{}
        }
    }),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    welcome = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

abort_json_test(_) ->
    M = bondy_wamp_message:abort(
        #{<<"message">> => <<"foo">>}, <<"wamp.error.foo">>
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    abort = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

challenge_json_test(_) ->
    M = bondy_wamp_message:challenge(<<"foo">>, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    challenge = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

authenticate_json_test(_) ->
    M = bondy_wamp_message:authenticate(<<"foo">>, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    authenticate = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

goodbye_json_test(_) ->
    M = bondy_wamp_message:goodbye(
        #{<<"message">> => <<"The host is shutting down now.">>},
        <<"wamp.error.system_shutdown">>
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    ?assertEqual(
        goodbye,
        bondy_wamp_encoding:decode_message_name(
            {ws, text, json}, Bin
        )
    ),
    ?assertMatch(
        {[M], <<>>},
        bondy_wamp_encoding:decode({ws, text, json}, Bin)
    ).

error_json_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    error = bondy_wamp_encoding:decode_message_name({ws, text, json}, Bin),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

error_json_2_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    error = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

error_json_3_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    error = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

publish_json_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    publish = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

publish_json_2_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    publish = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

publish_json_3_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    publish = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

published_json_test(_) ->
    M = bondy_wamp_message:published(1, 2),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    published = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

subscribe_json_test(_) ->
    M = bondy_wamp_message:subscribe(1, #{}, <<"com.leapsight.topic1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    subscribe = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

subscribed_json_test(_) ->
    M = bondy_wamp_message:subscribed(1, 3),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    subscribed = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

unsubscribe_json_test(_) ->
    M = bondy_wamp_message:unsubscribe(1, 3),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    unsubscribe = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

unsubscribed_json_test(_) ->
    M = bondy_wamp_message:unsubscribed(1),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    unsubscribed = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

event_json_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    event = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

event_json_2_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    event = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

event_json_3_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    event = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

call_json_test(_) ->
    M = bondy_wamp_message:call(1, #{}, <<"com.leapsight.myprocedure1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

call_json_2_test(_) ->
    M = bondy_wamp_message:call(1, #{}, <<"com.leapsight.myprocedure1">>, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

call_json_3_test(_) ->
    M = bondy_wamp_message:call(
        1, #{}, <<"com.leapsight.myprocedure1">>, [], #{}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

call_json_4_test(_) ->
    M0 = bondy_wamp_message:call(
        1,
        #{},
        <<"foo">>,
        [#{bar => pid_to_list(self())}],
        #{baz => [#{1 => 2}]}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M0, json)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M1], <<>>} = bondy_wamp_encoding:decode(
        {ws, text, json}, Bin, #{partial_decode => false}
    ),
    ?assertMatch(
        {call, 1, _, <<"foo">>, [#{<<"bar">> := _}],
            #{<<"baz">> := [#{<<"1">> := 2}]}, undefined},
        M1
    ),
    {[M2], <<>>} = bondy_wamp_encoding:decode(
        {ws, text, json}, Bin, #{partial_decode => true}
    ),
    ?assertMatch(
        {call, 1, _, <<"foo">>, undefined, undefined, {json, _}},
        M2
    ),
    ?assertEqual(
        iolist_to_binary(bondy_wamp_encoding:encode(M1, json)),
        iolist_to_binary(bondy_wamp_encoding:encode(M2, json))
    ).

cancel_json_test(_) ->
    M = bondy_wamp_message:cancel(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    cancel = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

result_json_test(_) ->
    M = bondy_wamp_message:result(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    result = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

result_json_2_test(_) ->
    M = bondy_wamp_message:result(1, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    result = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

result_json_3_test(_) ->
    M = bondy_wamp_message:result(1, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    result = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

register_json_test(_) ->
    M = bondy_wamp_message:register(1, #{}, <<"com.leapsight.myprocedure1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    register = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

registered_json_2_test(_) ->
    M = bondy_wamp_message:registered(1, 4),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    registered = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

unregister_json_3_test(_) ->
    M = bondy_wamp_message:unregister(1, 4),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    unregister = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

unregistered_json_test(_) ->
    M = bondy_wamp_message:unregistered(1),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    unregistered = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

invocation_json_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    invocation = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

invocation_json_2_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    invocation = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

invocation_json_3_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    invocation = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

interrupt_json_test(_) ->
    M = bondy_wamp_message:interrupt(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    interrupt = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

yield_json_test(_) ->
    M = bondy_wamp_message:yield(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    yield = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

yield_json_2_test(_) ->
    M = bondy_wamp_message:yield(1, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    yield = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

yield_json_3_test(_) ->
    M = bondy_wamp_message:yield(1, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),
    yield = bondy_wamp_encoding:decode_message_name(
        {ws, text, json}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin).

%% =============================================================================
%% MSGPACK
%% =============================================================================

hello_msgpack_test(_) ->
    M = bondy_wamp_message:hello(<<"realm1">>, #{
        <<"roles">> => #{
            <<"caller">> => #{}
        }
    }),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    hello = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, msgpack}, Bin
    ).

welcome_msgpack_test(_) ->
    M = bondy_wamp_message:welcome(1, #{
        <<"realm">> => <<"realm1">>,
        <<"authid">> => <<"foo">>,
        <<"authrole">> => <<"default">>,
        <<"roles">> => #{
            <<"dealer">> => #{},
            <<"broker">> => #{}
        }
    }),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    welcome = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

abort_msgpack_test(_) ->
    M = bondy_wamp_message:abort(
        #{<<"message">> => <<"foo">>}, <<"wamp.error.foo">>
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    abort = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

challenge_msgpack_test(_) ->
    M = bondy_wamp_message:challenge(<<"foo">>, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    challenge = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

authenticate_msgpack_test(_) ->
    M = bondy_wamp_message:authenticate(<<"foo">>, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    authenticate = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

goodbye_msgpack_test(_) ->
    M = bondy_wamp_message:goodbye(
        #{<<"message">> => <<"The host is shutting down now.">>},
        <<"wamp.error.system_shutdown">>
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    goodbye = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

error_msgpack_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    error = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

error_msgpack_2_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    error = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

error_msgpack_3_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    error = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

publish_msgpack_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    publish = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

publish_msgpack_2_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    publish = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

publish_msgpack_3_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    publish = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

published_msgpack_test(_) ->
    M = bondy_wamp_message:published(1, 2),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    published = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

subscribe_msgpack_test(_) ->
    M = bondy_wamp_message:subscribe(1, #{}, <<"com.leapsight.topic1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    subscribe = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

subscribed_msgpack_test(_) ->
    M = bondy_wamp_message:subscribed(1, 3),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    subscribed = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

unsubscribe_msgpack_test(_) ->
    M = bondy_wamp_message:unsubscribe(1, 3),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    unsubscribe = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

unsubscribed_msgpack_test(_) ->
    M = bondy_wamp_message:unsubscribed(1),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    unsubscribed = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

event_msgpack_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    event = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

event_msgpack_2_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    event = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

event_msgpack_3_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    event = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

call_msgpack_test(_) ->
    M = bondy_wamp_message:call(1, #{}, <<"com.leapsight.myprocedure1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

call_msgpack_2_test(_) ->
    M = bondy_wamp_message:call(1, #{}, <<"com.leapsight.myprocedure1">>, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

call_msgpack_3_test(_) ->
    M = bondy_wamp_message:call(
        1, #{}, <<"com.leapsight.myprocedure1">>, [], #{}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

cancel_msgpack_test(_) ->
    M = bondy_wamp_message:cancel(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    cancel = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

result_msgpack_test(_) ->
    M = bondy_wamp_message:result(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    result = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

result_msgpack_2_test(_) ->
    M = bondy_wamp_message:result(1, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    result = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

result_msgpack_3_test(_) ->
    M = bondy_wamp_message:result(1, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    result = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

register_msgpack_test(_) ->
    M = bondy_wamp_message:register(1, #{}, <<"com.leapsight.myprocedure1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    register = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

registered_msgpack_2_test(_) ->
    M = bondy_wamp_message:registered(1, 4),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    registered = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

unregister_msgpack_3_test(_) ->
    M = bondy_wamp_message:unregister(1, 4),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    unregister = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

unregistered_msgpack_test(_) ->
    M = bondy_wamp_message:unregistered(1),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    unregistered = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

invocation_msgpack_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    invocation = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

invocation_msgpack_2_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    invocation = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

invocation_msgpack_3_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    invocation = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

interrupt_msgpack_test(_) ->
    M = bondy_wamp_message:interrupt(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    interrupt = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

yield_msgpack_test(_) ->
    M = bondy_wamp_message:yield(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    yield = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

yield_msgpack_2_test(_) ->
    M = bondy_wamp_message:yield(1, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    yield = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

yield_msgpack_3_test(_) ->
    M = bondy_wamp_message:yield(1, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    yield = bondy_wamp_encoding:decode_message_name(
        {ws, binary, msgpack}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin).

%% =============================================================================
%% BERT
%% =============================================================================

hello_bert_test(_) ->
    M = bondy_wamp_message:hello(<<"realm1">>, #{
        <<"roles">> => #{
            <<"caller">> => #{}
        }
    }),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

welcome_bert_test(_) ->
    M = bondy_wamp_message:welcome(1, #{
        <<"realm">> => <<"realm1">>,
        <<"authid">> => <<"foo">>,
        <<"authrole">> => <<"default">>,
        <<"roles">> => #{
            <<"dealer">> => #{},
            <<"broker">> => #{}
        }
    }),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

abort_bert_test(_) ->
    M = bondy_wamp_message:abort(
        #{<<"message">> => <<"foo">>}, <<"wamp.error.foo">>
    ),
    ?assertMatch(
        {[M], <<>>},
        bondy_wamp_encoding:decode(
            {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
        )
    ).

challenge_bert_test(_) ->
    M = bondy_wamp_message:challenge(<<"foo">>, #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

authenticate_bert_test(_) ->
    M = bondy_wamp_message:authenticate(<<"foo">>, #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

goodbye_bert_test(_) ->
    M = bondy_wamp_message:goodbye(
        #{<<"message">> => <<"The host is shutting down now.">>},
        <<"wamp.error.system_shutdown">>
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

error_bert_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

error_bert_2_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>, []),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

error_bert_3_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>, [], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

publish_bert_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

publish_bert_2_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>, []),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

publish_bert_3_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>, [], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

published_bert_test(_) ->
    M = bondy_wamp_message:published(1, 2),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

subscribe_bert_test(_) ->
    M = bondy_wamp_message:subscribe(1, #{}, <<"com.leapsight.topic1">>),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

subscribed_bert_test(_) ->
    M = bondy_wamp_message:subscribed(1, 3),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

unsubscribe_bert_test(_) ->
    M = bondy_wamp_message:unsubscribe(1, 3),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

unsubscribed_bert_test(_) ->
    M = bondy_wamp_message:unsubscribed(1),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

event_bert_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

event_bert_2_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}, []),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

event_bert_3_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}, [], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

call_bert_test(_) ->
    M = bondy_wamp_message:call(1, #{}, <<"com.leapsight.myprocedure1">>),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

call_bert_2_test(_) ->
    M = bondy_wamp_message:call(1, #{}, <<"com.leapsight.myprocedure1">>, []),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

call_bert_3_test(_) ->
    M = bondy_wamp_message:call(
        1, #{}, <<"com.leapsight.myprocedure1">>, [], #{}
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

cancel_bert_test(_) ->
    M = bondy_wamp_message:cancel(1, #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

result_bert_test(_) ->
    M = bondy_wamp_message:result(1, #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

result_bert_2_test(_) ->
    M = bondy_wamp_message:result(1, #{}, []),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

result_bert_3_test(_) ->
    M = bondy_wamp_message:result(1, #{}, [], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

result_bert_4_test(_) ->
    M = bondy_wamp_message:result(1, #{}, [true], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

result_bert_5_test(_) ->
    M = bondy_wamp_message:result(1, #{}, [false], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

result_bert_6_test(_) ->
    M = bondy_wamp_message:result(1, #{}, [undefined], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

result_bert_7_test(_) ->
    M = bondy_wamp_message:result(1, #{}, [#{foo => true, bar => baz}], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

register_bert_test(_) ->
    M = bondy_wamp_message:register(1, #{}, <<"com.leapsight.myprocedure1">>),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

registered_bert_2_test(_) ->
    M = bondy_wamp_message:registered(1, 4),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

unregister_bert_3_test(_) ->
    M = bondy_wamp_message:unregister(1, 4),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

unregistered_bert_test(_) ->
    M = bondy_wamp_message:unregistered(1),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

invocation_bert_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

invocation_bert_2_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}, []),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

invocation_bert_3_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}, [], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

interrupt_bert_test(_) ->
    M = bondy_wamp_message:interrupt(1, #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

yield_bert_test(_) ->
    M = bondy_wamp_message:yield(1, #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

yield_bert_2_test(_) ->
    M = bondy_wamp_message:yield(1, #{}, []),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

yield_bert_3_test(_) ->
    M = bondy_wamp_message:yield(1, #{}, [], #{}),
    {[M], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, bondy_wamp_encoding:encode(M, bert)
    ).

%% =============================================================================
%% ERL
%% =============================================================================

hello_erl_test(_) ->
    M = bondy_wamp_message:hello(<<"realm1">>, #{
        <<"roles">> => #{
            <<"caller">> => #{}
        }
    }),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    hello = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

welcome_erl_test(_) ->
    M = bondy_wamp_message:welcome(1, #{
        <<"realm">> => <<"realm1">>,
        <<"authid">> => <<"foo">>,
        <<"authrole">> => <<"default">>,
        <<"roles">> => #{
            <<"dealer">> => #{},
            <<"broker">> => #{}
        }
    }),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    welcome = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

welcome_erl_test_2(_) ->
    M = bondy_wamp_message:welcome(1, #{
        roles => #{
            dealer => #{},
            broker => #{}
        }
    }),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    welcome = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

abort_erl_test(_) ->
    M = bondy_wamp_message:abort(
        #{<<"message">> => <<"foo">>}, <<"wamp.error.foo">>
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    abort = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

challenge_erl_test(_) ->
    M = bondy_wamp_message:challenge(<<"foo">>, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    challenge = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

authenticate_erl_test(_) ->
    M = bondy_wamp_message:authenticate(<<"foo">>, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    authenticate = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

goodbye_erl_test(_) ->
    M = bondy_wamp_message:goodbye(
        #{<<"message">> => <<"The host is shutting down now.">>},
        <<"wamp.error.system_shutdown">>
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    goodbye = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

error_erl_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    error = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

error_erl_2_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    error = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

error_erl_3_test(_) ->
    M = bondy_wamp_message:error(0, 1, #{}, <<"wamp.error.foo">>, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    error = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

publish_erl_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    publish = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

publish_erl_2_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    publish = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

publish_erl_3_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, <<"com.leapsight.topic1">>, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    publish = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

published_erl_test(_) ->
    M = bondy_wamp_message:published(1, 2),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    published = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

subscribe_erl_test(_) ->
    M = bondy_wamp_message:subscribe(1, #{}, <<"com.leapsight.topic1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    subscribe = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

subscribed_erl_test(_) ->
    M = bondy_wamp_message:subscribed(1, 3),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    subscribed = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

unsubscribe_erl_test(_) ->
    M = bondy_wamp_message:unsubscribe(1, 3),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    unsubscribe = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

unsubscribed_erl_test(_) ->
    M = bondy_wamp_message:unsubscribed(1),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    unsubscribed = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

event_erl_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    event = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

event_erl_2_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    event = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

event_erl_3_test(_) ->
    M = bondy_wamp_message:event(3, 2, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    event = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

call_erl_test(_) ->
    M = bondy_wamp_message:call(1, #{}, <<"com.leapsight.myprocedure1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

call_erl_2_test(_) ->
    M = bondy_wamp_message:call(1, #{}, <<"com.leapsight.myprocedure1">>, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

call_erl_3_test(_) ->
    M = bondy_wamp_message:call(
        1, #{}, <<"com.leapsight.myprocedure1">>, [], #{}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

call_erl_4_test(_) ->
    Args = [
        [{bar, self()}]
    ],
    M0 = bondy_wamp_message:call(1, #{}, <<"foo">>, Args, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M0, erl)),
    call = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M1], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin),
    ?assertMatch(
        {call, 1, _, <<"foo">>, [[[<<"bar">>, _]]], undefined, undefined},
        M1
    ).

cancel_erl_test(_) ->
    M = bondy_wamp_message:cancel(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    cancel = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

result_erl_test(_) ->
    M = bondy_wamp_message:result(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    result = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

result_erl_2_test(_) ->
    M = bondy_wamp_message:result(1, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    result = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

result_erl_3_test(_) ->
    M = bondy_wamp_message:result(1, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    result = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

result_erl_4_test(_) ->
    Arg = #{
        a => undefined,
        b => true,
        c => false,
        d => hello,
        e => #{
            a => undefined,
            b => true,
            c => false,
            d => hello,
            e => #{
                a => undefined,
                b => true,
                c => false,
                d => hello
            }
        }
    },
    M = bondy_wamp_message:result(1, #{}, [Arg], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    ExpectedArg = #{
        <<"a">> => undefined,
        <<"b">> => true,
        <<"c">> => false,
        <<"d">> => <<"hello">>,
        <<"e">> => #{
            <<"a">> => undefined,
            <<"b">> => true,
            <<"c">> => false,
            <<"d">> => <<"hello">>,
            <<"e">> => #{
                <<"a">> => undefined,
                <<"b">> => true,
                <<"c">> => false,
                <<"d">> => <<"hello">>
            }
        }
    },
    {[{result, 1, #{}, [ResultArg], undefined, undefined}], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, erl}, Bin
    ),

    ?assertEqual(
        ExpectedArg,
        ResultArg
    ).

register_erl_test(_) ->
    M = bondy_wamp_message:register(1, #{}, <<"com.leapsight.myprocedure1">>),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    register = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

registered_erl_2_test(_) ->
    M = bondy_wamp_message:registered(1, 4),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    registered = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

unregister_erl_3_test(_) ->
    M = bondy_wamp_message:unregister(1, 4),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    unregister = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

unregistered_erl_test(_) ->
    M = bondy_wamp_message:unregistered(1),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    unregistered = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

invocation_erl_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    invocation = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

invocation_erl_2_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    invocation = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

invocation_erl_3_test(_) ->
    M = bondy_wamp_message:invocation(1, 4, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    invocation = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

interrupt_erl_test(_) ->
    M = bondy_wamp_message:interrupt(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    interrupt = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

yield_erl_test(_) ->
    M = bondy_wamp_message:yield(1, #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    yield = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

yield_erl_2_test(_) ->
    M = bondy_wamp_message:yield(1, #{}, []),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    yield = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

yield_erl_3_test(_) ->
    M = bondy_wamp_message:yield(1, #{}, [], #{}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    yield = bondy_wamp_encoding:decode_message_name(
        {ws, binary, erl}, Bin
    ),
    {[M], <<>>} = bondy_wamp_encoding:decode({ws, binary, erl}, Bin).

%% =============================================================================
%% EXTENSION KEYS VALIDATION
%% =============================================================================

validate_extension_key_1_test(_) ->
    Keys = [
        '_xyz1',
        '_xyz2',
        '_xyz3',
        %% This should be ignored
        '_foo',
        'bar'
    ],
    Allowed = [{yield, Keys}],
    ok = app_config:set(wamp, extended_options, Allowed),
    Keys = app_config:get(wamp, [extended_options, yield]),

    Expected = #{
        '_xyz1' => 1,
        '_xyz2' => 2,
        '_xyz3' => 3
    },
    Opts = #{
        <<"_xyz1">> => 1,
        <<"_xyz2">> => 2,
        <<"_xyz3">> => 3,
        %% This should be removed
        <<"foo">> => 1,
        <<"_bar">> => 1,
        <<"_x">> => 1
    },

    M1 = bondy_wamp_message:yield(1, Opts),
    ?assertEqual(Expected, bondy_wamp_message:options(M1)),

    M2 = bondy_wamp_message:cancel(1, Opts),
    ?assertEqual(maps:new(), bondy_wamp_message:options(M2)).

%% =============================================================================
%% is_encoding/1 TESTS
%% =============================================================================

is_encoding_test(_) ->
    ?assert(bondy_wamp_encoding:is_encoding(bert)),
    ?assert(bondy_wamp_encoding:is_encoding(erl)),
    ?assert(bondy_wamp_encoding:is_encoding(json)),
    ?assert(bondy_wamp_encoding:is_encoding(msgpack)),

    ?assertNot(bondy_wamp_encoding:is_encoding(xml)),
    ?assertNot(bondy_wamp_encoding:is_encoding(foo)),
    ?assertNot(bondy_wamp_encoding:is_encoding(undefined)),
    ?assertNot(bondy_wamp_encoding:is_encoding(<<>>)),
    ?assertNot(bondy_wamp_encoding:is_encoding(123)).

%% =============================================================================
%% pack/unpack TESTS
%% =============================================================================

pack_unpack_optionals_test(_) ->
    %% Test with undefined args and kwargs (should omit both)
    M1 = bondy_wamp_message:call(1, #{}, <<"proc">>),
    Packed1 = bondy_wamp_encoding:pack(M1),
    %% [TYPE, ReqId, Options, ProcUri]
    ?assertEqual(4, length(Packed1)),
    ?assertEqual(M1, bondy_wamp_encoding:unpack(Packed1)),

    %% Test with empty args list (should omit both)
    M2 = bondy_wamp_message:call(1, #{}, <<"proc">>, []),
    Packed2 = bondy_wamp_encoding:pack(M2),
    ?assertEqual(4, length(Packed2)),
    Unpacked2 = bondy_wamp_encoding:unpack(Packed2),
    ?assertEqual(undefined, Unpacked2#call.args),

    %% Test with empty kwargs map (should omit both)
    M3 = bondy_wamp_message:call(1, #{}, <<"proc">>, [1, 2], #{}),
    Packed3 = bondy_wamp_encoding:pack(M3),
    %% [TYPE, ReqId, Options, ProcUri, Args]
    ?assertEqual(5, length(Packed3)),
    Unpacked3 = bondy_wamp_encoding:unpack(Packed3),
    ?assertEqual([1, 2], Unpacked3#call.args),
    ?assertEqual(undefined, Unpacked3#call.kwargs),

    %% Test with only kwargs (should include empty args list)
    M4 = bondy_wamp_message:call(1, #{}, <<"proc">>, undefined, #{
        <<"key">> => <<"val">>
    }),
    Packed4 = bondy_wamp_encoding:pack(M4),
    ?assertEqual(
        6,
        length(Packed4)
        %% [TYPE, ReqId, Options, ProcUri, [], KWArgs]
    ),
    Unpacked4 = bondy_wamp_encoding:unpack(Packed4),
    %% When kwargs is present, args defaults to empty list
    ?assert(
        Unpacked4#call.args =:= [] orelse Unpacked4#call.args =:= undefined
    ),
    ?assertEqual(#{<<"key">> => <<"val">>}, Unpacked4#call.kwargs),

    %% Test with both args and kwargs
    M5 = bondy_wamp_message:call(1, #{}, <<"proc">>, [1], #{
        <<"key">> => <<"val">>
    }),
    Packed5 = bondy_wamp_encoding:pack(M5),
    ?assertEqual(
        6,
        length(Packed5)
        %% [TYPE, ReqId, Options, ProcUri, Args, KWArgs]
    ),
    ?assertEqual(M5, bondy_wamp_encoding:unpack(Packed5)).

unpack_invalid_message_test(_) ->
    ?assertError(
        {invalid_message, _}, bondy_wamp_encoding:unpack([999, 1, #{}])
    ),
    ?assertError({invalid_message, _}, bondy_wamp_encoding:unpack(invalid)),
    ?assertError({invalid_message, _}, bondy_wamp_encoding:unpack([])).

unregistered_with_details_test(_) ->
    M1 = bondy_wamp_message:unregistered(123),
    Packed1 = bondy_wamp_encoding:pack(M1),
    %% [TYPE, ReqId]
    ?assertEqual(2, length(Packed1)),
    ?assertEqual(M1, bondy_wamp_encoding:unpack(Packed1)),

    M2 = bondy_wamp_message:unregistered(123, #{<<"reason">> => <<"test">>}),
    Packed2 = bondy_wamp_encoding:pack(M2),
    %% [TYPE, ReqId, Details]
    ?assertEqual(3, length(Packed2)),
    ?assertEqual(M2, bondy_wamp_encoding:unpack(Packed2)).

%% =============================================================================
%% message_name/1 TESTS
%% =============================================================================

message_name_test(_) ->
    %% Test all message types
    ?assertEqual(hello, bondy_wamp_encoding:message_name(1)),
    ?assertEqual(welcome, bondy_wamp_encoding:message_name(2)),
    ?assertEqual(abort, bondy_wamp_encoding:message_name(3)),
    ?assertEqual(challenge, bondy_wamp_encoding:message_name(4)),
    ?assertEqual(authenticate, bondy_wamp_encoding:message_name(5)),
    ?assertEqual(goodbye, bondy_wamp_encoding:message_name(6)),
    ?assertEqual(error, bondy_wamp_encoding:message_name(8)),
    ?assertEqual(publish, bondy_wamp_encoding:message_name(16)),
    ?assertEqual(published, bondy_wamp_encoding:message_name(17)),
    ?assertEqual(subscribe, bondy_wamp_encoding:message_name(32)),
    ?assertEqual(subscribed, bondy_wamp_encoding:message_name(33)),
    ?assertEqual(unsubscribe, bondy_wamp_encoding:message_name(34)),
    ?assertEqual(unsubscribed, bondy_wamp_encoding:message_name(35)),
    ?assertEqual(event, bondy_wamp_encoding:message_name(36)),
    ?assertEqual(call, bondy_wamp_encoding:message_name(48)),
    ?assertEqual(cancel, bondy_wamp_encoding:message_name(49)),
    ?assertEqual(result, bondy_wamp_encoding:message_name(50)),
    ?assertEqual(register, bondy_wamp_encoding:message_name(64)),
    ?assertEqual(registered, bondy_wamp_encoding:message_name(65)),
    ?assertEqual(unregister, bondy_wamp_encoding:message_name(66)),
    ?assertEqual(unregistered, bondy_wamp_encoding:message_name(67)),
    ?assertEqual(invocation, bondy_wamp_encoding:message_name(68)),
    ?assertEqual(interrupt, bondy_wamp_encoding:message_name(69)),
    ?assertEqual(yield, bondy_wamp_encoding:message_name(70)).

%% =============================================================================
%% decode_message_name/2 ERROR HANDLING TESTS
%% =============================================================================

decode_message_name_json_invalid_test(_) ->
    ?assertError(
        badarg,
        bondy_wamp_encoding:decode_message_name({ws, text, json}, <<"{}">>)
    ),
    ?assertError(
        badarg,
        bondy_wamp_encoding:decode_message_name({ws, text, json}, <<"[1">>)
    ),
    ?assertError(
        badarg,
        bondy_wamp_encoding:decode_message_name({ws, text, json}, <<"invalid">>)
    ).

decode_message_name_erl_invalid_test(_) ->
    ?assertError(
        badarg,
        bondy_wamp_encoding:decode_message_name(
            {ws, binary, erl}, term_to_binary(#{})
        )
    ),
    ?assertError(
        badarg,
        bondy_wamp_encoding:decode_message_name(
            {ws, binary, erl}, <<"invalid">>
        )
    ).

decode_message_name_msgpack_invalid_test(_) ->
    ?assertError(
        badarg,
        bondy_wamp_encoding:decode_message_name(
            {ws, binary, msgpack}, <<"invalid">>
        )
    ).

%% =============================================================================
%% ERROR HANDLING TESTS
%% =============================================================================

encode_unsupported_encoding_test(_) ->
    %% hello requires roles in details with at least one role
    M = bondy_wamp_message:hello(<<"realm">>, #{
        <<"roles">> => #{<<"caller">> => #{}}
    }),
    ?assertError({unsupported_encoding, _}, bondy_wamp_encoding:encode(M, xml)),
    ?assertError({unsupported_encoding, _}, bondy_wamp_encoding:encode(M, foo)).

decode_unsupported_encoding_test(_) ->
    ?assertError(
        {unsupported_encoding, _},
        bondy_wamp_encoding:decode({ws, text, xml}, <<"data">>)
    ),
    ?assertError(
        {unsupported_encoding, _},
        bondy_wamp_encoding:decode({ws, text, msgpack}, <<"data">>)
    ).

%% =============================================================================
%% PARTIAL ENCODING/DECODING TESTS
%% =============================================================================

partial_decode_publish_test(_) ->
    M = bondy_wamp_message:publish(
        1, #{}, <<"topic">>, [1, 2, 3], #{<<"key">> => <<"value">>}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),

    %% Decode with partial_decode enabled (default)
    {[Decoded], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin),
    ?assertEqual(1, bondy_wamp_message:request_id(Decoded)),
    ?assertEqual(<<"topic">>, Decoded#publish.topic_uri),
    ?assertEqual(undefined, Decoded#publish.args),
    ?assertEqual(undefined, Decoded#publish.kwargs),
    ?assertMatch({json, _}, bondy_wamp_message:partial(Decoded)),

    ReEncoded = iolist_to_binary(bondy_wamp_encoding:encode(Decoded, json)),
    ?assertEqual(Bin, ReEncoded),

    %% Decode with partial_decode disabled
    {[FullDecoded], <<>>} = bondy_wamp_encoding:decode(
        {ws, text, json}, Bin, #{partial_decode => false}
    ),
    ?assertEqual([1, 2, 3], FullDecoded#publish.args),
    ?assertEqual(#{<<"key">> => <<"value">>}, FullDecoded#publish.kwargs),
    ?assertEqual(undefined, bondy_wamp_message:partial(FullDecoded)).

%% decode_partial/1 must leave a CALL fully decoded: args/kwargs set AND the
%% partial cleared. A CALL that keeps its partial has two copies of its
%% arguments, and the raw one wins the next time anything decodes it.
partial_decode_call_test(_) ->
    M = bondy_wamp_message:call(
        1, #{}, <<"com.example.proc">>, [1, 2], #{<<"key">> => <<"value">>}
    ),
    lists:foreach(
        fun({Enc, Subprotocol}) ->
            Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, Enc)),
            {[Decoded], <<>>} = bondy_wamp_encoding:decode(Subprotocol, Bin),
            ?assertEqual(Enc, element(1, bondy_wamp_message:partial(Decoded))),

            Full = bondy_wamp_message:decode_partial(Decoded),
            ?assertEqual([1, 2], Full#call.args),
            ?assertEqual(#{<<"key">> => <<"value">>}, Full#call.kwargs),
            ?assertEqual(undefined, bondy_wamp_message:partial(Full)),

            %% Arguments set after decoding are the ones that survive.
            Rewritten = bondy_wamp_message:decode_partial(Full#call{args = [3]}),
            ?assertEqual([3], Rewritten#call.args)
        end,
        [{json, {ws, text, json}}, {cbor, {ws, binary, cbor}}]
    ).

%% A Payload Passthru Mode message decoded off the wire keeps its single opaque
%% payload in `partial`, and decoding the partial yields it. A passthru message
%% whose payload breaks the passthru rule (more than one argument) is still
%% refused, once the payload is decoded.
partial_decode_ppt_test(_) ->
    Opts = #{ppt_scheme => <<"x_custom">>},
    Payload = [<<"opaque">>],
    Ms = [
        bondy_wamp_message:call(1, Opts, <<"com.example.p">>, Payload),
        bondy_wamp_message:publish(1, Opts, <<"com.example.t">>, Payload),
        bondy_wamp_message:event(1, 2, Opts, Payload),
        bondy_wamp_message:result(1, Opts, Payload),
        bondy_wamp_message:yield(1, Opts, Payload),
        bondy_wamp_message:invocation(1, 2, Opts, Payload),
        bondy_wamp_message:error(48, 1, Opts, <<"com.example.e">>, Payload)
    ],
    lists:foreach(
        fun({M, {Enc, Subprotocol}}) ->
            Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, Enc)),
            {[Decoded], <<>>} = bondy_wamp_encoding:decode(Subprotocol, Bin),
            ?assertEqual(Enc, element(1, bondy_wamp_message:partial(Decoded))),
            Full = bondy_wamp_message:decode_partial(Decoded),
            ?assertEqual(Payload, args_of(Full)),
            ?assertEqual(undefined, bondy_wamp_message:partial(Full))
        end,
        [
            {M, EncSub}
         || M <- Ms,
            EncSub <- [{json, {ws, text, json}}, {cbor, {ws, binary, cbor}}]
        ]
    ),
    Bad = bondy_wamp_message:call(1, #{}, <<"com.example.p">>, [<<"a">>, 1]),
    lists:foreach(
        fun({Enc, Subprotocol}) ->
            Bin = iolist_to_binary(bondy_wamp_encoding:encode(Bad, Enc)),
            {[Decoded0], <<>>} = bondy_wamp_encoding:decode(Subprotocol, Bin),
            Decoded = Decoded0#call{options = Opts},
            ?assertError(
                badarg, bondy_wamp_message:decode_partial(Decoded)
            )
        end,
        [{json, {ws, text, json}}, {cbor, {ws, binary, cbor}}]
    ).

%% Each message type whose options or details carry `ppt_scheme`, with a
%% payload that is not one binary argument (two integers, two binaries, one
%% binary and an ArgumentsKw), raises `badarg` from `decode/2` in every
%% encoding. Before the check, the JSON and CBOR frames decoded to a partial,
%% and the raise came at a receiver's encode. One binary argument decodes, and
%% in JSON and CBOR so does one with an empty ArgumentsKw, which ingress drops.
a_ppt_payload_that_is_not_one_binary_is_refused_at_ingress_test(_) ->
    Opts = #{ppt_scheme => ~"x"},
    Heads = [
        [?PUBLISH, 1, Opts, ~"com.example.t"],
        [?CALL, 1, Opts, ~"com.example.p"],
        [?YIELD, 1, Opts],
        [?EVENT, 1, 2, Opts],
        [?INVOCATION, 1, 2, Opts],
        [?RESULT, 1, Opts],
        [?ERROR, ?CALL, 1, Opts, ~"com.example.e"]
    ],
    Encodings = [
        {json, {ws, text, json}},
        {cbor, {ws, binary, cbor}},
        {msgpack, {ws, binary, msgpack}}
    ],
    Decode = fun(Frame, {Enc, Subprotocol}) ->
        Bin = iolist_to_binary(bondy_wamp_encoding:encode(Frame, Enc)),
        bondy_wamp_encoding:decode(Subprotocol, Bin)
    end,
    _ = [
        ?assertError(badarg, Decode(Head ++ Payload, EncSub))
     || Head <- Heads,
        Payload <- [
            [[1, 2]], [[~"a", ~"b"]], [[~"a"], #{~"k" => 1}]
        ],
        EncSub <- Encodings
    ],
    _ = [
        ?assertMatch(
            {[_], <<>>}, Decode(Head ++ [[~"a"]], EncSub)
        )
     || Head <- Heads, EncSub <- Encodings
    ],
    _ = [
        begin
            {[M], <<>>} = Decode(Head ++ [[~"a"], #{}], EncSub),
            ?assertEqual(
                [~"a"], args_of(bondy_wamp_message:decode_partial(M))
            )
        end
     || Head <- Heads, EncSub <- lists:droplast(Encodings)
    ],
    ok.

args_of(#call{args = A}) -> A;
args_of(#publish{args = A}) -> A;
args_of(#event{args = A}) -> A;
args_of(#result{args = A}) -> A;
args_of(#yield{args = A}) -> A;
args_of(#invocation{args = A}) -> A;
args_of(#error{args = A}) -> A.

partial_decode_error_test(_) ->
    M = bondy_wamp_message:error(
        16,
        1,
        #{},
        <<"error.uri">>,
        [<<"arg1">>, <<"arg2">>],
        #{<<"k">> => <<"v">>}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),

    %% Decode with partial_decode enabled
    {[Decoded], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin),
    ?assertEqual(undefined, Decoded#error.args),
    ?assertEqual(undefined, Decoded#error.kwargs),
    ?assertMatch({json, _}, bondy_wamp_message:partial(Decoded)),

    ReEncoded = iolist_to_binary(bondy_wamp_encoding:encode(Decoded, json)),
    ?assertEqual(Bin, ReEncoded).

partial_decode_event_test(_) ->
    %% Note: Event messages may not fully support partial decoding
    %% This test just verifies that decoding works
    M = bondy_wamp_message:event(
        1, 2, #{}, [<<"data1">>, <<"data2">>], #{<<"meta">> => true}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),

    %% Decode with partial disabled to avoid set_partial badarg
    {[Decoded], <<>>} = bondy_wamp_encoding:decode(
        {ws, text, json}, Bin, #{partial_decode => false}
    ),

    ?assertEqual([<<"data1">>, <<"data2">>], Decoded#event.args),
    ?assertEqual(#{<<"meta">> => true}, Decoded#event.kwargs).

partial_decode_result_test(_) ->
    M = bondy_wamp_message:result(1, #{}, [42, 43], #{<<"status">> => <<"ok">>}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),

    {[Decoded], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin),
    ?assertMatch({json, _}, bondy_wamp_message:partial(Decoded)),

    ReEncoded = iolist_to_binary(bondy_wamp_encoding:encode(Decoded, json)),
    ?assertEqual(Bin, ReEncoded).

partial_decode_invocation_test(_) ->
    M = bondy_wamp_message:invocation(
        1, 2, #{}, [<<"a">>, <<"b">>], #{<<"opt">> => 1}
    ),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),

    {[Decoded], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin),
    ?assertMatch({json, _}, bondy_wamp_message:partial(Decoded)),

    ReEncoded = iolist_to_binary(bondy_wamp_encoding:encode(Decoded, json)),
    ?assertEqual(Bin, ReEncoded).

partial_decode_yield_test(_) ->
    M = bondy_wamp_message:yield(1, #{}, [1, 2, 3], #{<<"done">> => true}),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),

    {[Decoded], <<>>} = bondy_wamp_encoding:decode({ws, text, json}, Bin),
    ?assertMatch({json, _}, bondy_wamp_message:partial(Decoded)),

    ReEncoded = iolist_to_binary(bondy_wamp_encoding:encode(Decoded, json)),
    ?assertEqual(Bin, ReEncoded).

partial_to_other_encoding_test(_) ->
    %% Test that partial JSON messages can be re-encoded
    M = bondy_wamp_message:call(
        1, #{}, <<"proc">>, [1, 2, 3], #{<<"key">> => <<"val">>}
    ),
    JsonBin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),

    {[PartialMsg], <<>>} = bondy_wamp_encoding:decode(
        {ws, text, json}, JsonBin
    ),
    ?assertMatch({json, _}, bondy_wamp_message:partial(PartialMsg)),

    JsonBin2 = iolist_to_binary(bondy_wamp_encoding:encode(PartialMsg, json)),
    ?assert(is_binary(JsonBin2)),

    %% Verify by decoding fully
    {[FullyDecoded], <<>>} = bondy_wamp_encoding:decode(
        {ws, text, json}, JsonBin2, #{partial_decode => false}
    ),
    ?assertEqual([1, 2, 3], FullyDecoded#call.args),
    ?assertEqual(#{<<"key">> => <<"val">>}, FullyDecoded#call.kwargs).

%% =============================================================================
%% SUBPROTOCOL VARIATIONS
%% =============================================================================

raw_binary_subprotocol_test(_) ->
    %% Use a valid welcome message with all required fields
    M = bondy_wamp_message:welcome(
        1,
        #{
            <<"realm">> => <<"test">>,
            <<"roles">> => #{<<"broker">> => #{}},
            <<"authid">> => <<"user">>,
            <<"authrole">> => <<"default">>
        }
    ),

    %% Test with msgpack over raw binary
    MsgpackBin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),
    {[Decoded1], <<>>} = bondy_wamp_encoding:decode(
        {raw, binary, msgpack}, MsgpackBin
    ),
    ?assertEqual(M, Decoded1),

    %% Test with erl over raw binary
    ErlBin = iolist_to_binary(bondy_wamp_encoding:encode(M, erl)),
    {[Decoded2], <<>>} = bondy_wamp_encoding:decode({raw, binary, erl}, ErlBin),
    ?assertEqual(M, Decoded2),

    %% Test with bert over raw binary
    BertBin = iolist_to_binary(bondy_wamp_encoding:encode(M, bert)),
    {[Decoded3], <<>>} = bondy_wamp_encoding:decode(
        {raw, binary, bert}, BertBin
    ),
    ?assertEqual(M, Decoded3).

%% =============================================================================
%% ERROR MESSAGE WITH BINARY PAYLOAD
%% =============================================================================

error_with_args_only_test(_) ->
    M = bondy_wamp_message:error(16, 1, #{}, <<"error.uri">>, [
        <<"error message">>
    ]),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, json)),

    error = bondy_wamp_encoding:decode_message_name({ws, text, json}, Bin),
    {[Decoded], <<>>} = bondy_wamp_encoding:decode(
        {ws, text, json}, Bin, #{partial_decode => false}
    ),

    ?assertEqual(M, Decoded).

error_with_args_msgpack_test(_) ->
    M = bondy_wamp_message:error(16, 1, #{}, <<"error.uri">>, [<<"error">>]),
    Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, msgpack)),

    {[Decoded], <<>>} = bondy_wamp_encoding:decode({ws, binary, msgpack}, Bin),
    ?assertEqual(M, Decoded).

%% =============================================================================
%% ROUNDTRIP TESTS
%% =============================================================================

roundtrip_all_encodings_test(_) ->
    %% Test basic roundtrip for each encoding separately
    %% Note: Different encodings handle binary/string conversion differently,
    %% so we test encodings individually

    JSONMsg = bondy_wamp_message:result(1, #{}, [42], #{<<"done">> => true}),
    JSONBin = iolist_to_binary(bondy_wamp_encoding:encode(JSONMsg, json)),
    {[JSONDecoded], <<>>} = bondy_wamp_encoding:decode(
        {ws, text, json}, JSONBin, #{partial_decode => false}
    ),
    ?assertEqual(JSONMsg, JSONDecoded),

    MPMsg = bondy_wamp_message:invocation(1, 2, #{}, [1, 2], #{}),
    MPBin = iolist_to_binary(bondy_wamp_encoding:encode(MPMsg, msgpack)),
    {[MPDecoded], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, msgpack}, MPBin
    ),
    ?assertEqual(MPMsg, MPDecoded),

    ERLMsg = bondy_wamp_message:yield(1, #{}, [<<"result">>], #{}),
    ERLBin = iolist_to_binary(bondy_wamp_encoding:encode(ERLMsg, erl)),
    {[ERLDecoded], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, erl}, ERLBin
    ),
    ?assertEqual(ERLMsg, ERLDecoded),

    BERTMsg = bondy_wamp_message:result(1, #{}, [99], #{}),
    BERTBin = iolist_to_binary(bondy_wamp_encoding:encode(BERTMsg, bert)),
    {[BERTDecoded], <<>>} = bondy_wamp_encoding:decode(
        {ws, binary, bert}, BERTBin
    ),
    ?assertEqual(BERTMsg, BERTDecoded).

%% =============================================================================
%% EDGE CASES
%% =============================================================================

empty_details_options_test(_) ->
    %% Messages with minimal valid details/options
    %% hello requires roles in details with at least one role
    M1 = bondy_wamp_message:hello(
        <<"realm">>, #{<<"roles">> => #{<<"caller">> => #{}}}
    ),
    ?assertEqual(M1, bondy_wamp_encoding:unpack(bondy_wamp_encoding:pack(M1))),

    M2 = bondy_wamp_message:call(1, #{}, <<"proc">>),
    ?assertEqual(M2, bondy_wamp_encoding:unpack(bondy_wamp_encoding:pack(M2))),

    M3 = bondy_wamp_message:result(1, #{}),
    ?assertEqual(M3, bondy_wamp_encoding:unpack(bondy_wamp_encoding:pack(M3))).

pack_badarg_test(_) ->
    ?assertError(badarg, bondy_wamp_encoding:pack(invalid)),
    ?assertError(badarg, bondy_wamp_encoding:pack({not_a_wamp_message})),
    ?assertError(badarg, bondy_wamp_encoding:pack(undefined)).

%% A WAMP null is `undefined` in Erlang whichever encoding carried it, so a
%% value crossing between JSON, CBOR and MessagePack peers keeps it.
null_maps_alike_across_encodings_test(_) ->
    Term = [undefined, null, #{<<"k">> => undefined}],
    Json = bondy_wamp_json:decode(
        iolist_to_binary(bondy_wamp_json:encode(Term))
    ),
    Cbor = bondy_wamp_cbor:decode(
        iolist_to_binary(bondy_wamp_cbor:encode(Term))
    ),
    Msgpack = bondy_msgpack:decode(
        iolist_to_binary(bondy_msgpack:encode(Term))
    ),
    ?assertEqual(Json, Msgpack),
    ?assertEqual(Cbor, Msgpack).

%% A nil option means the option is absent, so the router accepts a nil
%% `timeout` from every encoding.
null_decodes_alike_in_wamp_messages_test(_) ->
    Call = [48, 1, #{~"timeout" => null}, ~"a.b", [null], #{~"k" => null}],
    Hello = [
        1,
        ~"realm1",
        #{~"roles" => #{~"caller" => #{}}, ~"authextra" => #{~"k" => null}}
    ],
    lists:foreach(
        fun({Sub, Encode}) ->
            Enc = element(3, Sub),
            Full = [
                {partial_decode, false} | bondy_wamp_encoding:opts(Enc, decode)
            ],
            {[C], <<>>} = bondy_wamp_encoding:decode(Sub, Encode(Call), Full),
            ?assertEqual(
                {#{}, [undefined], #{~"k" => undefined}},
                {C#call.options, C#call.args, C#call.kwargs},
                Enc
            ),
            {[RC], <<>>} = bondy_wamp_encoding:decode(Sub, Encode(Call)),
            ?assertEqual(#{}, RC#call.options, Enc),
            {[H], <<>>} = bondy_wamp_encoding:decode(Sub, Encode(Hello)),
            ?assertEqual(
                #{~"k" => undefined}, maps:get(authextra, H#hello.details), Enc
            )
        end,
        [
            {{ws, text, json}, fun(T) -> iolist_to_binary(json:encode(T)) end},
            {{ws, binary, msgpack}, fun(T) ->
                iolist_to_binary(bondy_msgpack:encode(T))
            end},
            {{ws, binary, cbor}, fun(T) ->
                iolist_to_binary(bondy_cbor:encode(T))
            end}
        ]
    ).

%% A datetime and a key-value list in a payload reach a peer as the same
%% string and object, whether it negotiated JSON, CBOR or MessagePack.
in_vm_terms_encode_alike_test(_) ->
    DT = {{2026, 10, 29}, {1, 2, 3}},
    Args = [
        #{~"at" => DT, ~"atf" => {{2026, 10, 29}, {1, 2, 3.5}}},
        [{a, 1}],
        #{~"m" => [{~"b", DT}]}
    ],
    M = bondy_wamp_message:result(1, #{}, Args),
    Expected = [
        #{
            ~"at" => ~"2026-10-29T01:02:03Z",
            ~"atf" => ~"2026-10-29T01:02:03.500Z"
        },
        #{~"a" => 1},
        #{~"m" => #{~"b" => ~"2026-10-29T01:02:03Z"}}
    ],
    lists:foreach(
        fun({Sub, Enc}) ->
            Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, Enc)),
            Opts = [
                {partial_decode, false} | bondy_wamp_encoding:opts(Enc, decode)
            ],
            {[R], <<>>} = bondy_wamp_encoding:decode(Sub, Bin, Opts),
            ?assertEqual(Expected, R#result.args, Enc)
        end,
        [
            {{ws, text, json}, json},
            {{ws, binary, cbor}, cbor},
            {{ws, binary, msgpack}, msgpack}
        ]
    ).

%% A list whose first element is a datetime reaches a peer as a list of
%% strings, not an object. Lists that mix shapes are not covered.
datetime_list_encodes_as_strings_test(_) ->
    DT = {{2026, 10, 29}, {1, 2, 3}},
    DTf = {{2026, 10, 29}, {1, 2, 3.5}},
    M = bondy_wamp_message:result(1, #{}, [[DT, DTf], #{~"l" => [DT]}]),
    Expected = [
        [~"2026-10-29T01:02:03Z", ~"2026-10-29T01:02:03.500Z"],
        #{~"l" => [~"2026-10-29T01:02:03Z"]}
    ],
    lists:foreach(
        fun({Sub, Enc}) ->
            Bin = iolist_to_binary(bondy_wamp_encoding:encode(M, Enc)),
            Opts = [
                {partial_decode, false} | bondy_wamp_encoding:opts(Enc, decode)
            ],
            {[R], <<>>} = bondy_wamp_encoding:decode(Sub, Bin, Opts),
            ?assertEqual(Expected, R#result.args, Enc)
        end,
        [
            {{ws, text, json}, json},
            {{ws, binary, cbor}, cbor},
            {{ws, binary, msgpack}, msgpack}
        ]
    ).

%% `is_key_value_list/1` accepts a proper, non-empty list of pairs whose keys
%% are binaries, atoms, integers or floats, and nothing else. The rows that
%% return `false` are the ones a head-only check would accept.
is_key_value_list_test(_) ->
    Rows = [
        {true, [{a, 1}]},
        {true, [{~"k", 1}, {a, 2}, {3, 4}, {1.5, 6}]},
        {false, []},
        {false, [{a, 1}, 2]},
        {false, [{a, 1}, {b, 2, 3}]},
        {false, [{a, 1}, {{x}, 2}]},
        {false, [{a, 1} | 2]},
        {false, [{a, 1} | {b, 2}]},
        {false, [{{x}, 1}]},
        {false, [1, {a, 1}]},
        {false, {a, 1}},
        {false, #{a => 1}}
    ],
    [
        ?assertEqual(
            {T, Expected}, {T, bondy_wamp_encoding:is_key_value_list(T)}
        )
     || {Expected, T} <- Rows
    ],
    ok.

%% Each serializer writes a list of pairs as a map. It writes a list that only
%% starts with a pair as a list, so it refuses the pair as it refuses any
%% tuple. It refuses an improper list that starts with a pair as it refuses any
%% improper list. A serializer that checked only the first element would drop
%% the other elements or raise `function_clause`. Decoding is not covered.
a_list_that_only_starts_with_a_pair_is_not_a_map_test(_) ->
    Encode = fun(T, Enc) ->
        M = bondy_wamp_message:result(1, #{}, [T]),
        iolist_to_binary(bondy_wamp_encoding:encode(M, Enc))
    end,
    Pairs = [{a, ~"b"}, {~"c", 1}],
    lists:foreach(
        fun({Sub, Enc}) ->
            Opts = [
                {partial_decode, false} | bondy_wamp_encoding:opts(Enc, decode)
            ],
            {[R], <<>>} = bondy_wamp_encoding:decode(
                Sub, Encode(Pairs, Enc), Opts
            ),
            ?assertEqual([#{~"a" => ~"b", ~"c" => 1}], R#result.args, Enc)
        end,
        [
            {{ws, text, json}, json},
            {{ws, binary, cbor}, cbor},
            {{ws, binary, msgpack}, msgpack}
        ]
    ),
    Mixed = [{a, b}, 1],
    ?assertError({unsupported_type, {a, b}}, Encode(Mixed, json)),
    ?assertError({badarg, {a, b}}, Encode(Mixed, msgpack)),
    ?assertError({badarg, {a, b}}, Encode(Mixed, cbor)),
    Improper = [{a, b} | 1],
    ?assertError({unsupported_type, {a, b}}, Encode(Improper, json)),
    ?assertError(badarg, Encode(Improper, msgpack)),
    ?assertError(badarg, Encode(Improper, cbor)).

%% A CBOR PUBLISH whose payload is kept as it arrived still names its request
%% when its URI is invalid, so the session answers ERROR and goes on. Without
%% the clause for the CBOR partial shape in `request_info/1` the decode raises
%% `function_clause`. The JSON frame is the control.
a_partial_publish_with_an_invalid_uri_names_its_request_test(_) ->
    Uri = <<"com..example">>,
    Frame = [?PUBLISH, 7, #{}, Uri, [1], #{~"k" => 2}],
    lists:foreach(
        fun({Enc, Subprotocol}) ->
            Bin = iolist_to_binary(bondy_wamp_encoding:encode(Frame, Enc)),
            ?assertError(
                {invalid_uri, Uri, #{request_type := ?PUBLISH, request_id := 7}},
                bondy_wamp_encoding:decode(Subprotocol, Bin)
            )
        end,
        [{cbor, {ws, binary, cbor}}, {json, {ws, text, json}}]
    ).

%% =============================================================================
%% try_encode/2
%% =============================================================================

%% Each term a serializer cannot write is refused as unencodable, never
%% raised, and each term it writes is written. The rows reach every clause of
%% the rule: json's `unsupported_type` and `function_clause`; msgpack's and
%% cbor's `{badarg, _}`, and `badarg` from `erlang:length/1` for an improper
%% list. `erl` writes every row but an improper list, on which
%% `bondy_wamp_erl` raises bare `badarg`; no decoder builds an improper list,
%% so only router code can, and the raise propagates.
try_encode_refuses_what_the_serializer_cannot_write_test(_) ->
    %% {Name, Term, Serializers that refuse it}
    Rows = [
        {pid, self(), [json, msgpack, cbor]},
        {ref, make_ref(), [json, msgpack, cbor]},
        {local_fun, fun() -> ok end, [json, msgpack, cbor]},
        {external_fun, fun lists:reverse/1, [json, msgpack, cbor]},
        {tuple3, {a, b, c}, [json, msgpack, cbor]},
        {bitstring, <<1:3>>, [json, msgpack, cbor]},
        {non_utf8, <<255, 254>>, []},
        {improper_list, [a | b], [json, msgpack, cbor]},
        {pair_then_scalar, [{a, b}, 1], [json, msgpack, cbor]},
        {improper_pair_head, [{a, b} | 1], [json, msgpack, cbor]},
        {tuple_key, #{{a} => 1}, [json, msgpack, cbor]},
        {integer_over_64_bits, 1 bsl 70, [msgpack]},
        {nested_pid, #{~"k" => [self()]}, [json, msgpack, cbor]}
    ],
    [
        begin
            M = bondy_wamp_message:call(1, #{}, ~"com.example.p", [T]),
            Expected =
                case lists:member(S, Refusing) of
                    true -> refused;
                    false -> written
                end,
            Got =
                case bondy_wamp_encoding:try_encode(M, S) of
                    {error, {unencodable, S}} ->
                        refused;
                    {ok, IOData} when is_list(IOData); is_binary(IOData) ->
                        written
                end,
            ?assertEqual({Name, S, Expected}, {Name, S, Got})
        end
     || {Name, T, Refusing} <- Rows, S <- [json, msgpack, cbor]
    ],
    [
        case Name of
            improper_list ->
                ?assertError(badarg, bondy_wamp_encoding:try_encode(M, erl));
            improper_pair_head ->
                ?assertError(badarg, bondy_wamp_encoding:try_encode(M, erl));
            _ ->
                ?assertMatch({ok, _}, bondy_wamp_encoding:try_encode(M, erl))
        end
     || {Name, T, _} <- Rows,
        M <- [bondy_wamp_message:call(1, #{}, ~"com.example.p", [T])]
    ].

%% What only a router defect can produce raises outside the rule, so
%% `try_encode/2` lets it propagate instead of refusing it: a term that is not
%% a WAMP record, and partials built by hand past the ingress checks. A
%% malformed JSON tail for a msgpack receiver, a truncated CBOR tail for a JSON
%% receiver, and a PPT partial whose payload is `[1, 2]` for a msgpack
%% receiver each raise bare `badarg`.
try_encode_propagates_what_no_peer_can_send_test(_) ->
    Event = bondy_wamp_message:event(1, 2, #{}),
    {_, PptTail} = bondy_wamp_json:decode_head(
        bondy_wamp_json:encode([36, 1, 2, #{}, [1, 2]]), 4
    ),
    Ppt = bondy_wamp_message:event(1, 2, #{ppt_scheme => ~"x"}),
    ?assertError(
        badarg, bondy_wamp_encoding:try_encode({not_a_wamp_record}, json)
    ),
    ?assertError(
        badarg,
        bondy_wamp_encoding:try_encode(
            Event#event{partial = {json, <<",[1,">>}}, msgpack
        )
    ),
    ?assertError(
        badarg,
        bondy_wamp_encoding:try_encode(
            Event#event{partial = {cbor, <<16#59, 0>>, 1}}, json
        )
    ),
    ?assertError(
        badarg,
        bondy_wamp_encoding:try_encode(
            Ppt#event{partial = {json, PptTail}}, msgpack
        )
    ).

%% =============================================================================
%% for_encoding/2 and has_payload/1
%% =============================================================================

%% A message whose payload packs to `[]` (`args = []`, `kwargs = #{}`, as a
%% raw record can hold) has no payload and is returned unchanged for every
%% target; a partial and `args = [1]` are payloads.
for_encoding_leaves_a_message_without_payload_unchanged_test(_) ->
    Empty = #event{
        subscription_id = 1,
        publication_id = 2,
        details = #{},
        args = [],
        kwargs = #{}
    },
    ?assertNot(bondy_wamp_encoding:has_payload(Empty)),
    [
        ?assertEqual({ok, Empty}, bondy_wamp_encoding:for_encoding(Empty, Enc))
     || Enc <- [json, cbor, msgpack, erl, bert]
    ],
    WithArgs = bondy_wamp_message:event(1, 2, #{}, [1]),
    WithPartial = Empty#event{
        args = undefined, kwargs = undefined, partial = {json, <<"[1]]">>}
    },
    ?assert(bondy_wamp_encoding:has_payload(WithArgs)),
    ?assert(bondy_wamp_encoding:has_payload(WithPartial)).

%% A 3-tuple cannot be written by json or cbor, nor an improper list by cbor:
%% `{error, {unencodable, Enc}}`. The improper list is refused through the
%% classifier's `erlang:length/1` rule. (A 2-tuple with a key reads as a
%% key-value list and encodes.)
for_encoding_refuses_an_unencodable_payload_test(_) ->
    M = bondy_wamp_message:publish(1, #{}, ~"com.t", [{a, b, c}]),
    ?assertEqual(
        {error, {unencodable, json}}, bondy_wamp_encoding:for_encoding(M, json)
    ),
    ?assertEqual(
        {error, {unencodable, cbor}}, bondy_wamp_encoding:for_encoding(M, cbor)
    ),
    Improper = bondy_wamp_message:publish(1, #{}, ~"com.t", [[a | b]]),
    ?assertEqual(
        {error, {unencodable, cbor}},
        bondy_wamp_encoding:for_encoding(Improper, cbor)
    ),
    KV = bondy_wamp_message:publish(1, #{}, ~"com.t", [[{k, 1}]]),
    ?assertMatch({ok, _}, bondy_wamp_encoding:for_encoding(KV, json)).

%% A hand-built partial that does not decode raises bare `badarg` from the
%% decode that precedes the encode: a decode failure propagates, it signals a
%% router defect. (The classifier's re-raise is covered through `try_encode/2`,
%% which shares it: `try_encode_propagates_what_no_peer_can_send_test`.)
for_encoding_propagates_a_partial_that_does_not_decode_test(_) ->
    M = bondy_wamp_message:set_partial(
        bondy_wamp_message:publish(1, #{}, ~"com.t"), {cbor, <<16#59, 0>>, 1}
    ),
    ?assertError(badarg, bondy_wamp_encoding:for_encoding(M, json)).

%% A PPT message with decoded `args` gets its tail without the tail being
%% decoded: the PPT check reads the decoded payload. Counts the calls made by
%% one worker process, so the suite's parallel cases do not add to it.
%% Mutation: keep the tail decode in the check; the count is 1.
a_ppt_tail_is_stored_without_decoding_it_test(_) ->
    M = bondy_wamp_message:publish(
        1, #{ppt_scheme => ~"x"}, ~"com.t", [binary:copy(~"z", 4096)]
    ),
    [
        begin
            {{ok, M1}, Count} = count_calls(
                [
                    {bondy_wamp_json, decode_tail, 2},
                    {bondy_wamp_cbor, decode_tail, 2}
                ],
                fun() -> bondy_wamp_encoding:for_encoding(M, Enc) end
            ),
            ?assertEqual(0, Count),
            ?assertNotEqual(undefined, bondy_wamp_message:partial(M1))
        end
     || Enc <- [json, cbor]
    ].

%% A decoded PPT payload that breaks the PPT rule (built with `set_args/2`,
%% which skips the check) is refused by `set_partial/2`. Mutation: pass every
%% message that holds decoded arguments; no raise.
set_partial_refuses_a_decoded_payload_that_breaks_the_ppt_rule_test(_) ->
    M0 = bondy_wamp_message:publish(1, #{ppt_scheme => ~"x"}, ~"com.t", [~"b"]),
    M = bondy_wamp_message:set_args(M0, [a, b]),
    ?assertError(
        badarg, bondy_wamp_message:set_partial(M, {json, <<"[\"b\"]]">>})
    ).

%% `{Result, N}`: the result of `Fun`, run in a new process, and the number
%% of calls that process made to `MFAs`.
count_calls(MFAs, Fun) ->
    Self = self(),
    [erlang:trace_pattern(MFA, true, [local]) || MFA <- MFAs],
    Worker = spawn(fun() ->
        receive
            go -> Self ! {self(), result, Fun()}
        end
    end),
    1 = erlang:trace(Worker, true, [call, {tracer, Self}]),
    Worker ! go,
    Result =
        receive
            {Worker, result, R} -> R
        after 5000 -> error(timeout)
        end,
    N = drain_calls(Worker, MFAs, 0),
    [erlang:trace_pattern(MFA, false, [local]) || MFA <- MFAs],
    {Result, N}.

drain_calls(Worker, MFAs, N) ->
    receive
        {trace, Worker, call, {M, F, A}} ->
            case lists:member({M, F, length(A)}, MFAs) of
                true -> drain_calls(Worker, MFAs, N + 1);
                false -> drain_calls(Worker, MFAs, N)
            end
    after 200 ->
        N
    end.
