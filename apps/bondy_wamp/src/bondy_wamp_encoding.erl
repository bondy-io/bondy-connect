%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_encoding).
-moduledoc """
Handles the packing/unpacking and encoding/decoding of WAMP messages.
""".
-include("bondy_wamp.hrl").

-export([pack/1]).
-export([unpack/1]).
-export([encode/2]).
-export([encode/3]).
-export([try_encode/2]).
-export([has_payload/1]).
-export([for_encoding/2]).
-export([decode/2]).
-export([decode/3]).
-export([opts/2]).
-export([format_datetime/1]).
-export([is_key_value_list/1]).
-export([is_encoding/1]).

-export([message_name/1]).
-export([decode_message_name/2]).

%% The message types that carry a payload.
-type payload_message() ::
    wamp_call()
    | wamp_error()
    | wamp_event()
    | wamp_invocation()
    | wamp_publish()
    | wamp_result()
    | wamp_yield().

%% The encodings a session negotiates (the batched ones are refused).
-type session_encoding() :: json | cbor | msgpack | erl | bert.

%% =============================================================================
%% API
%% =============================================================================

-spec is_encoding(encoding()) -> boolean().

is_encoding(bert) -> true;
is_encoding(erl) -> true;
is_encoding(json) -> true;
is_encoding(cbor) -> true;
is_encoding(msgpack) -> true;
is_encoding(_) -> false.

-spec decode_message_name(subprotocol(), Data :: binary()) ->
    message_name() | no_return().

decode_message_name({_, _, Enc}, Data) ->
    do_decode_message_name(Data, Enc).

-spec decode(subprotocol(), Data :: binary()) ->
    {Messages :: [wamp_message()], Rest :: binary()} | no_return().

decode({ws, text, json = Enc}, Data) ->
    decode({ws, text, json}, Data, opts(Enc, decode));
decode({ws, text, Enc}, _) ->
    error({unsupported_encoding, Enc});
decode({ws, binary, Enc}, Data) ->
    decode_binary(Data, Enc, opts(Enc, decode), []);
decode({raw, binary, Enc}, Data) ->
    decode_binary(Data, Enc, opts(Enc, decode), []);
decode({http_sse, text, json = Enc}, Data) ->
    decode({http_sse, text, json}, Data, opts(Enc, decode));
decode({http_longpoll, text, json = Enc}, Data) ->
    decode({http_longpoll, text, json}, Data, opts(Enc, decode)).

-spec decode(subprotocol(), Data :: binary(), Opts :: list()) ->
    {Messages :: [wamp_message()], Rest :: binary()} | no_return().

decode({ws, text, json}, Data, Opts) ->
    decode_text(Data, json, Opts, []);
decode({ws, text, Enc}, _, _) ->
    error({unsupported_encoding, Enc});
decode({ws, binary, Enc}, Data, Opts) ->
    decode_binary(Data, Enc, Opts, []);
decode({raw, binary, Enc}, Data, Opts) ->
    decode_binary(Data, Enc, Opts, []);
decode({http_sse, text, json}, Data, Opts) ->
    decode_text(Data, json, Opts, []);
decode({http_longpoll, text, json}, Data, Opts) ->
    decode_text(Data, json, Opts, []).

%% The result is iodata, NOT necessarily a flat binary: the
%% partial-passthrough path returns `[Head, Tail]` so the payload bytes
%% are never copied. Callers that truly need a binary must flatten with
%% `iolist_to_binary/1`; sockets and Cowboy frames take iodata directly.
-spec encode(wamp_message() | list(), encoding()) -> iodata() | no_return().

encode(Message0, Enc) when is_tuple(Message0) ->
    case bondy_wamp_message:partial(Message0) of
        undefined ->
            encode(pack(Message0), Enc);
        {json, Tail} when Enc =:= json ->
            bondy_wamp_json:encode_with_tail(
                pack(Message0), Tail, [{wamp_binary, true} | opts(Enc, encode)]
            );
        {cbor, Tail, Count} when Enc =:= cbor ->
            bondy_wamp_cbor:encode_with_tail(
                pack(Message0), Tail, Count, opts(Enc, encode)
            );
        {json, _} when Enc =/= json ->
            encode_decoded(Message0, Enc);
        {cbor, _, _} when Enc =/= cbor ->
            encode_decoded(Message0, Enc)
    end;
encode(Message, erl = Enc) when is_list(Message) ->
    encode(Message, Enc, opts(Enc, encode));
encode(Message, json = Enc) when is_list(Message) ->
    encode(Message, Enc, opts(Enc, encode));
encode(Message, cbor = Enc) when is_list(Message) ->
    encode(Message, cbor, opts(Enc, encode));
encode(Message, msgpack = Enc) when is_list(Message) ->
    encode(Message, msgpack, opts(Enc, encode));
encode(Message, bert = Enc) when is_list(Message) ->
    encode(Message, bert, opts(Enc, encode));
encode(Message, Format) when is_list(Message) ->
    error({unsupported_encoding, Format}).

-doc """
Encode a WAMP record with `encode/2`, or refuse it with
`{error, {unencodable, Enc}}` when it holds a term `Enc` cannot write.

The function recognises such a term by the exception the serializer raises
for it:

- json raises `{unsupported_type, _}` or `function_clause` in module
  `json`. A binary that is not valid UTF-8 is not such a term: json writes it
  in the WAMP form for binary data (`bondy_wamp_json`);
- msgpack and cbor raise `{badarg, _}`;
- msgpack and cbor raise `badarg` from `erlang:length/1` for an improper
  list.

Any other exception propagates: the `badarg` raised for a term that is not a
WAMP record, the bare `badarg` raised when a hand-built partial does not
decode, and the bare `badarg` `erl` raises for an improper list, which no
decoder builds. `bondy_wamp_encoding_SUITE` measures both sides on OTP 29.
""".
-spec try_encode(wamp_message(), encoding()) ->
    {ok, iodata()} | {error, {unencodable, encoding()}}.

try_encode(Message, Enc) ->
    classified(fun() -> encode(Message, Enc) end, Enc).

-doc """
Returns `true` if `Message` carries a payload: a partial, or decoded
arguments for which `pack/1` writes at least one element (`[]` and an empty
map count as none). Takes constant time.

A partial always holds a payload: ingress keeps none for a frame without
arguments, and `bondy_wamp_message:from_external/1` drops an empty one.
""".
-spec has_payload(payload_message()) -> boolean().

has_payload(Message) ->
    case bondy_wamp_message:partial(Message) of
        undefined ->
            {Args, KWArgs} = decoded_args(Message),
            pack_optionals(Args, KWArgs, #{}) =/= [];
        _ ->
            true
    end.

-doc """
Returns `Message` with its payload in the form `Enc` writes cheapest, for a
message sent to many peers that use `Enc`:

- json, cbor: a partial in `Enc` (the argument when it already is one; the
  payload encoded once otherwise, decoded first when it is a partial in the
  other encoding);
- msgpack, erl, bert: the payload decoded.

A message without a payload (`has_payload/1`) is returned unchanged.
Encoding the EVENT built from the result gives the bytes of encoding the
EVENT built from the decoded message, except when `Message` already holds a
partial in `Enc`: its bytes are kept as they arrived.

For json and cbor, returns `{error, {unencodable, Enc}}` when the payload
holds a term `Enc` cannot write, by the rule of `try_encode/2`. Other
exceptions propagate, as from `try_encode/2`.
""".
-spec for_encoding(payload_message(), session_encoding()) ->
    {ok, payload_message()} | {error, {unencodable, json | cbor}}.

for_encoding(Message, Enc) ->
    case has_payload(Message) of
        true -> payload_for(bondy_wamp_message:partial(Message), Message, Enc);
        false -> {ok, Message}
    end.

%% @private
payload_for({json, _}, Message, json) ->
    {ok, Message};
payload_for({cbor, _, _}, Message, cbor) ->
    {ok, Message};
payload_for(_, Message, Enc) when Enc =:= json; Enc =:= cbor ->
    Decoded = bondy_wamp_message:decode_partial(Message),
    {Args, KWArgs} = decoded_args(Decoded),
    Items = pack_optionals(Args, KWArgs, #{}),
    case classified(fun() -> tail(Items, Enc) end, Enc) of
        {ok, Partial} ->
            {ok, bondy_wamp_message:set_partial(Decoded, Partial)};
        {error, _} = Error ->
            Error
    end;
payload_for(undefined, Message, Enc) when
    Enc =:= msgpack; Enc =:= erl; Enc =:= bert
->
    {ok, Message};
payload_for(_, Message, Enc) when
    Enc =:= msgpack; Enc =:= erl; Enc =:= bert
->
    {ok, bondy_wamp_message:decode_partial(Message)}.

%% @private
%% The tail in the shape ingress keeps for the same bytes: for JSON, the
%% encoded list without its opening `[`; for CBOR, the items without the
%% array header, with their count.
tail(Items, json) ->
    <<"[", Tail/binary>> = iolist_to_binary(
        encode(Items, json, opts(json, encode))
    ),
    {json, Tail};
tail(Items, cbor) ->
    Count = length(Items),
    Header = 16#80 + Count,
    <<Header, Tail/binary>> = iolist_to_binary(
        encode(Items, cbor, opts(cbor, encode))
    ),
    {cbor, Tail, Count}.

%% @private
decoded_args(#call{args = A, kwargs = K}) -> {A, K};
decoded_args(#error{args = A, kwargs = K}) -> {A, K};
decoded_args(#event{args = A, kwargs = K}) -> {A, K};
decoded_args(#invocation{args = A, kwargs = K}) -> {A, K};
decoded_args(#publish{args = A, kwargs = K}) -> {A, K};
decoded_args(#result{args = A, kwargs = K}) -> {A, K};
decoded_args(#yield{args = A, kwargs = K}) -> {A, K}.

%% @private
%% The rule of `try_encode/2`, applied to the encode `Encode` runs.
classified(Encode, Enc) ->
    try Encode() of
        IOData ->
            {ok, IOData}
    catch
        error:{unsupported_type, _} ->
            {error, {unencodable, Enc}};
        error:function_clause:Stacktrace ->
            [{Mod, _, _, _} | _] = Stacktrace,
            case Mod =:= json of
                true -> {error, {unencodable, Enc}};
                false -> erlang:raise(error, function_clause, Stacktrace)
            end;
        error:{badarg, _} ->
            {error, {unencodable, Enc}};
        error:badarg:Stacktrace ->
            [{Mod, Name, _, _} | _] = Stacktrace,
            case {Mod, Name} =:= {erlang, length} of
                true -> {error, {unencodable, Enc}};
                false -> erlang:raise(error, badarg, Stacktrace)
            end
    end.

-spec encode(wamp_message() | list(), encoding(), Opts :: list()) ->
    iodata() | no_return().

encode(Message, Encoding, Opts) when is_tuple(Message) ->
    encode(pack(Message), Encoding, Opts);
encode(Message, erl, Opts) when is_list(Message) ->
    term_to_binary(bondy_wamp_erl:encode(Message, Opts));
encode(Message, bert, _) when is_list(Message) ->
    bert:encode(Message);
encode(Message, json, Opts) when is_list(Message) ->
    bondy_wamp_json:encode(Message, [{wamp_binary, true} | Opts]);
encode(Message, cbor, Opts) when is_list(Message) ->
    bondy_wamp_cbor:encode(Message, Opts);
encode(Message, msgpack, _) when is_list(Message) ->
    bondy_msgpack:encode(Message, fun msgpack_encode/2);
encode(Message, Format, _) when is_list(Message) ->
    error({unsupported_encoding, Format}).

-doc """
Returns `true` if `Term` is a key-value list.

A key-value list is a proper, non-empty list in which every element is a pair.
The key of each pair is a binary, an atom, an integer or a float. The
serializers write a key-value list as a map. A list that only starts with such
a pair is not a key-value list, and the serializers write it as a list.
""".
-spec is_key_value_list(term()) -> boolean().

is_key_value_list([{K, _}]) when ?IS_KEY_VALUE_KEY(K) ->
    true;
is_key_value_list([{K, _} | Rest]) when ?IS_KEY_VALUE_KEY(K) ->
    is_key_value_list(Rest);
is_key_value_list(_) ->
    false.

-doc """
Formats a `calendar:datetime()` as the RFC 3339 UTC string a WAMP peer
receives for it, with three decimals when the seconds are a float.
""".
-spec format_datetime(calendar:datetime()) -> binary().

format_datetime({{Y, M, D}, {H, Mi, S}}) ->
    iolist_to_binary([
        format_year(Y),
        $-,
        format2digit(M),
        $-,
        format2digit(D),
        $T,
        format2digit(H),
        $:,
        format2digit(Mi),
        $:,
        format_seconds(S),
        $Z
    ]).

-doc """
Returns a message in WAMP list format.
""".
-spec pack(wamp_message()) -> list() | no_return().

pack(#error{} = M) ->
    #error{
        request_type = ReqType,
        request_id = ReqId,
        details = Details,
        error_uri = ErrorUri,
        args = Args,
        kwargs = KWArgs
    } = M,
    T = pack_optionals(Args, KWArgs, Details),
    [?ERROR, ReqType, ReqId, Details, ErrorUri | T];
pack(#publish{} = M) ->
    #publish{
        request_id = ReqId,
        options = Options,
        topic_uri = TopicUri,
        args = Args,
        kwargs = KWArgs
    } = M,
    T = pack_optionals(Args, KWArgs, Options),
    [?PUBLISH, ReqId, Options, TopicUri | T];
pack(#event{} = M) ->
    #event{
        subscription_id = SubsId,
        publication_id = PubId,
        details = Details,
        args = Args,
        kwargs = KWArgs
    } = M,
    T = pack_optionals(Args, KWArgs, Details),
    [?EVENT, SubsId, PubId, Details | T];
pack(#call{} = M) ->
    #call{
        request_id = ReqId,
        options = Options,
        procedure_uri = ProcedureUri,
        args = Args,
        kwargs = KWArgs
    } = M,
    T = pack_optionals(Args, KWArgs, Options),
    [?CALL, ReqId, Options, ProcedureUri | T];
pack(#result{} = M) ->
    #result{
        request_id = ReqId,
        details = Details,
        args = Args,
        kwargs = KWArgs
    } = M,
    T = pack_optionals(Args, KWArgs, Details),
    [?RESULT, ReqId, Details | T];
pack(#invocation{} = M) ->
    #invocation{
        request_id = ReqId,
        registration_id = RegId,
        details = Details,
        args = Args,
        kwargs = KWArgs
    } = M,
    T = pack_optionals(Args, KWArgs, Details),
    [?INVOCATION, ReqId, RegId, Details | T];
pack(#yield{} = M) ->
    #yield{
        request_id = ReqId,
        options = Options,
        args = Args,
        kwargs = KWArgs
    } = M,
    T = pack_optionals(Args, KWArgs, Options),
    [?YIELD, ReqId, Options | T];
pack(#unregistered{request_id = ReqId, details = undefined}) ->
    [?UNREGISTERED, ReqId];
pack(#unregistered{request_id = ReqId, details = Details}) ->
    [?UNREGISTERED, ReqId, Details];
pack(#hello{} = M) ->
    pack_generic(?HELLO, M);
pack(#welcome{} = M) ->
    pack_generic(?WELCOME, M);
pack(#abort{} = M) ->
    pack_generic(?ABORT, M);
pack(#challenge{} = M) ->
    pack_generic(?CHALLENGE, M);
pack(#authenticate{} = M) ->
    pack_generic(?AUTHENTICATE, M);
pack(#goodbye{} = M) ->
    pack_generic(?GOODBYE, M);
pack(#published{} = M) ->
    pack_generic(?PUBLISHED, M);
pack(#subscribe{} = M) ->
    pack_generic(?SUBSCRIBE, M);
pack(#subscribed{} = M) ->
    pack_generic(?SUBSCRIBED, M);
pack(#unsubscribe{} = M) ->
    pack_generic(?UNSUBSCRIBE, M);
pack(#unsubscribed{} = M) ->
    pack_generic(?UNSUBSCRIBED, M);
pack(#event_received{} = M) ->
    pack_generic(?EVENT_RECEIVED, M);
pack(#subscriber_received{} = M) ->
    pack_generic(?SUBSCRIBER_RECEIVED, M);
pack(#cancel{} = M) ->
    pack_generic(?CANCEL, M);
pack(#register{} = M) ->
    pack_generic(?REGISTER, M);
pack(#registered{} = M) ->
    pack_generic(?REGISTERED, M);
pack(#unregister{} = M) ->
    pack_generic(?UNREGISTER, M);
pack(#interrupt{} = M) ->
    pack_generic(?INTERRUPT, M);
pack(_) ->
    error(badarg).

pack_generic(Type, M) when is_tuple(M) ->
    [_H | T] = tuple_to_list(M),
    [Type | T].

-doc """
Converts a message from a WAMP list external format to
an internal format (erlang record).
See `bondy_wamp_message` for all message types.

A list that is not one of the WAMP message shapes raises
`{invalid_message, M}`. That covers a field without its WAMP type:
a dictionary for details, options and extra, a list for arguments, a
string for a URI, an authentication method or a signature, and an
integer for an ERROR's request type.
""".
-spec unpack(list()) -> wamp_message() | no_return().

unpack([?HELLO, RealmUri, Details]) when is_binary(RealmUri), is_map(Details) ->
    bondy_wamp_message:hello(RealmUri, Details);
unpack([?WELCOME, SessionId, Details]) when is_map(Details) ->
    bondy_wamp_message:welcome(SessionId, Details);
unpack([?CHALLENGE, AuthMethod, Extra]) when
    is_binary(AuthMethod), is_map(Extra)
->
    bondy_wamp_message:challenge(AuthMethod, Extra);
unpack([?AUTHENTICATE, Signature, Extra]) when
    is_binary(Signature), is_map(Extra)
->
    bondy_wamp_message:authenticate(Signature, Extra);
unpack([?ABORT, Details, ReasonUri]) when
    is_map(Details), is_binary(ReasonUri)
->
    bondy_wamp_message:abort(Details, ReasonUri);
unpack([?GOODBYE, Details, ReasonUri]) when
    is_map(Details), is_binary(ReasonUri)
->
    bondy_wamp_message:goodbye(Details, ReasonUri);
unpack([?ERROR, ReqType, ReqId, Details, ErrorUri]) when
    is_integer(ReqType), is_map(Details), is_binary(ErrorUri)
->
    bondy_wamp_message:error(
        ReqType,
        ReqId,
        Details,
        ErrorUri
    );
unpack([?ERROR, ReqType, ReqId, Details, ErrorUri, Args]) when
    is_integer(ReqType), is_map(Details), is_binary(ErrorUri), is_list(Args)
->
    bondy_wamp_message:error(
        ReqType,
        ReqId,
        Details,
        ErrorUri,
        Args
    );
unpack([?ERROR, ReqType, ReqId, Details, ErrorUri, Args, KWArgs]) when
    is_integer(ReqType),
    is_map(Details),
    is_binary(ErrorUri),
    is_list(Args),
    is_map(KWArgs)
->
    bondy_wamp_message:error(
        ReqType,
        ReqId,
        Details,
        ErrorUri,
        Args,
        KWArgs
    );
unpack([?PUBLISH, ReqId, Options, TopicUri]) when
    is_map(Options), is_binary(TopicUri)
->
    bondy_wamp_message:publish(ReqId, Options, TopicUri);
unpack([?PUBLISH, ReqId, Options, TopicUri, Args]) when
    is_map(Options), is_binary(TopicUri), is_list(Args)
->
    bondy_wamp_message:publish(
        ReqId,
        Options,
        TopicUri,
        Args
    );
unpack([?PUBLISH, ReqId, Options, TopicUri, Args, KWArgs]) when
    is_map(Options), is_binary(TopicUri), is_list(Args), is_map(KWArgs)
->
    bondy_wamp_message:publish(
        ReqId,
        Options,
        TopicUri,
        Args,
        KWArgs
    );
unpack([?PUBLISHED, ReqId, PubId]) ->
    bondy_wamp_message:published(ReqId, PubId);
unpack([?SUBSCRIBE, ReqId, Options, TopicUri]) when
    is_map(Options), is_binary(TopicUri)
->
    bondy_wamp_message:subscribe(ReqId, Options, TopicUri);
unpack([?SUBSCRIBED, ReqId, SubsId]) ->
    bondy_wamp_message:subscribed(ReqId, SubsId);
unpack([?UNSUBSCRIBE, ReqId, SubsId]) ->
    bondy_wamp_message:unsubscribe(ReqId, SubsId);
unpack([?UNSUBSCRIBED, ReqId]) ->
    bondy_wamp_message:unsubscribed(ReqId);
unpack([?EVENT, SubsId, PubId, Details]) when is_map(Details) ->
    bondy_wamp_message:event(
        SubsId,
        PubId,
        Details
    );
unpack([?EVENT, SubsId, PubId, Details, Args]) when
    is_map(Details), is_list(Args)
->
    bondy_wamp_message:event(
        SubsId,
        PubId,
        Details,
        Args
    );
unpack([?EVENT, SubsId, PubId, Details, Args, KWArgs]) when
    is_map(Details), is_list(Args), is_map(KWArgs)
->
    bondy_wamp_message:event(
        SubsId,
        PubId,
        Details,
        Args,
        KWArgs
    );
unpack([?CALL, ReqId, Options, ProcedureUri]) when
    is_map(Options), is_binary(ProcedureUri)
->
    bondy_wamp_message:call(
        ReqId,
        Options,
        ProcedureUri
    );
unpack([?CALL, ReqId, Options, ProcedureUri, Args]) when
    is_map(Options), is_binary(ProcedureUri), is_list(Args)
->
    bondy_wamp_message:call(
        ReqId,
        Options,
        ProcedureUri,
        Args
    );
unpack([?CALL, ReqId, Options, ProcedureUri, Args, KWArgs]) when
    is_map(Options), is_binary(ProcedureUri), is_list(Args), is_map(KWArgs)
->
    bondy_wamp_message:call(
        ReqId,
        Options,
        ProcedureUri,
        Args,
        KWArgs
    );
unpack([?CANCEL, ReqId, Options]) when is_map(Options) ->
    bondy_wamp_message:cancel(ReqId, Options);
unpack([?INTERRUPT, ReqId, Options]) when is_map(Options) ->
    bondy_wamp_message:interrupt(ReqId, Options);
unpack([?RESULT, ReqId, Details]) when is_map(Details) ->
    bondy_wamp_message:result(ReqId, Details);
unpack([?RESULT, ReqId, Details, Args]) when is_map(Details), is_list(Args) ->
    bondy_wamp_message:result(ReqId, Details, Args);
unpack([?RESULT, ReqId, Details, Args, KWArgs]) when
    is_map(Details), is_list(Args), is_map(KWArgs)
->
    bondy_wamp_message:result(ReqId, Details, Args, KWArgs);
unpack([?REGISTER, ReqId, Options, ProcedureUri]) when
    is_map(Options), is_binary(ProcedureUri)
->
    bondy_wamp_message:register(ReqId, Options, ProcedureUri);
unpack([?REGISTERED, ReqId, RegId]) ->
    bondy_wamp_message:registered(ReqId, RegId);
unpack([?UNREGISTER, ReqId, RegId]) ->
    bondy_wamp_message:unregister(ReqId, RegId);
unpack([?UNREGISTERED, ReqId]) ->
    bondy_wamp_message:unregistered(ReqId);
unpack([?UNREGISTERED, ReqId, Details]) when is_map(Details) ->
    bondy_wamp_message:unregistered(ReqId, Details);
unpack([?INVOCATION, ReqId, RegId, Details]) when is_map(Details) ->
    bondy_wamp_message:invocation(
        ReqId,
        RegId,
        Details
    );
unpack([?INVOCATION, ReqId, RegId, Details, Args]) when
    is_map(Details), is_list(Args)
->
    bondy_wamp_message:invocation(
        ReqId,
        RegId,
        Details,
        Args
    );
unpack([?INVOCATION, ReqId, RegId, Details, Args, KWArgs]) when
    is_map(Details), is_list(Args), is_map(KWArgs)
->
    bondy_wamp_message:invocation(
        ReqId,
        RegId,
        Details,
        Args,
        KWArgs
    );
unpack([?YIELD, ReqId, Options]) when is_map(Options) ->
    bondy_wamp_message:yield(
        ReqId,
        Options
    );
unpack([?YIELD, ReqId, Options, Args]) when is_map(Options), is_list(Args) ->
    bondy_wamp_message:yield(
        ReqId,
        Options,
        Args
    );
unpack([?YIELD, ReqId, Options, Args, KWArgs]) when
    is_map(Options), is_list(Args), is_map(KWArgs)
->
    bondy_wamp_message:yield(
        ReqId,
        Options,
        Args,
        KWArgs
    );
unpack({Head, {json, _} = Partial}) ->
    M = unpack(Head),
    bondy_wamp_message:set_partial(M, Partial);
unpack({Head, {cbor, _, _} = Partial}) ->
    M = unpack(Head),
    bondy_wamp_message:set_partial(M, Partial);
unpack(M) ->
    error({invalid_message, M}).

%% =============================================================================
%% PRIVATE: DECODING
%% =============================================================================

-doc """
Returns the default serializer options for a given `Encoding` and
direction (`encode` | `decode`). Exposed so callers can derive a base set of
serializer-correct options and override individual entries — e.g. a client
prepending `{partial_decode, false}` to fully decode payloads (partial
decoding is a router-side passthrough optimisation, not a client concern)
while preserving each serializer's required options.
""".
-spec opts(Encoding :: encoding(), Direction :: encode | decode) -> list().

opts(erl, encode) ->
    bondy_wamp_config:get([serialization, erl, encode], []);
opts(erl, decode) ->
    bondy_wamp_config:get([serialization, erl, decode], []);
opts(bert, _) ->
    [];
opts(json, encode) ->
    bondy_wamp_config:get([serialization, json, encode]);
opts(json, decode) ->
    bondy_wamp_json:decode_opts();
opts(msgpack, _) ->
    [];
opts(cbor, encode) ->
    [];
opts(cbor, decode) ->
    bondy_wamp_cbor:decode_opts().

%% @private
do_decode_message_name(<<131, 108, _:32, 97, Type, _/binary>>, erl) ->
    message_name(Type);
do_decode_message_name(<<131, 107, _Len:16, Type, _/binary>>, erl) ->
    %% When all elements in the list are integers, erlang encodes it
    %% with 107 :: string type
    message_name(Type);
do_decode_message_name(_, erl) ->
    error(badarg);
do_decode_message_name(Data, bert) ->
    do_decode_message_name(Data, erl);
do_decode_message_name(<<"[", Rest/binary>>, json) ->
    case binary:match(Rest, [<<$,>>], []) of
        nomatch ->
            error(badarg);
        {Pos, 1} ->
            Type = binary:part(Rest, {0, Pos}),
            message_name(binary_to_integer(Type))
    end;
do_decode_message_name(_, json) ->
    error(badarg);
do_decode_message_name(_, cbor) ->
    %% TODO using bondy_wamp_cbor?
    error(badarg);
do_decode_message_name(<<2#101:3, _:5, 0:1, V:7, _/binary>>, msgpack) ->
    message_name(V);
do_decode_message_name(<<2#101:3, _:5, 16#CD, V:8, _/binary>>, msgpack) ->
    message_name(V);
do_decode_message_name(<<2#1001:4, _:4, 0:1, V:7, _/binary>>, msgpack) ->
    message_name(V);
do_decode_message_name(
    <<2#1001:4, _:4, 16#CD, V:8/unsigned-integer, _/binary>>, msgpack
) ->
    %% We use msgpack list with len < 16
    message_name(V);
do_decode_message_name(_, msgpack) ->
    error(badarg);
do_decode_message_name(_, Enc) ->
    error({unsupported_encoding, Enc}).

%% @private
-spec decode_text(
    binary(), encoding(), Opts :: list(), Acc0 :: [wamp_message()]
) ->
    {Acc1 :: [wamp_message()], Buffer :: binary()} | no_return().

decode_text(Data, json, Opts, Acc) ->
    {decode_message(Data, json, Opts, Acc), <<>>}.

%% @private
-spec decode_binary(
    binary(), encoding(), Opts :: list(), Acc0 :: [wamp_message()]
) ->
    {Acc1 :: [wamp_message()], Buffer :: binary()} | no_return().

decode_binary(Data, Enc, Opts, Acc) ->
    %% At the moment we do not support batched encoding
    %% so Data is a single message
    {decode_message(Data, Enc, Opts, Acc), <<>>}.

%% @private
-spec decode_message(binary(), encoding(), Opts :: list(), [wamp_message()]) ->
    [wamp_message()] | no_return().

decode_message(Data, json, Opts, Acc) ->
    %% Decode might failed with badarg exception if not a proper JSON
    M = json_decode(Data, Opts),
    unpack(M, Acc);
decode_message(Data, cbor, Opts, Acc) ->
    M = cbor_decode(Data, Opts),
    unpack(M, Acc);
decode_message(Data, msgpack, _, Acc) ->
    unpack(bondy_msgpack:decode(Data), Acc);
decode_message(Data, bert, _, Acc) ->
    %% SECURITY: bert is de-listed as a WIRE serializer (see
    %% bondy_wamp_subprotocol:from_binary/1 and
    %% bondy_wamp_tcp_connection_handler:validate_encoding/1) because
    %% bert:decode/1 => binary_to_term/1 WITHOUT [safe] is a pre-auth atom-table
    %% exhaustion DoS. This codec is retained for internal/test use only and MUST
    %% NOT be re-exposed to untrusted input.
    M = bert:decode(Data),
    unpack(M, Acc);
decode_message(Bin, erl, Opts, Acc) ->
    %% We use the safe option to avoid atom exhaustion
    %% Check Preventing atom exhaustion guide https://bit.ly/3X2QygH
    Term = binary_to_term(Bin, [safe]),
    M = bondy_wamp_erl:decode(Term, Opts),
    unpack(M, Acc);
decode_message(_Data, Enc, _, _Acc) ->
    error({unsupported_encoding, Enc}).

%% @private
unpack(M, Acc) ->
    try
        [unpack(M) | Acc]
    catch
        error:{validation_failed, Reason} ->
            error({validation_failed, Reason, request_info(M)});
        error:{invalid_uri, Uri} ->
            error({invalid_uri, Uri, request_info(M)});
        error:{invalid_id, _} ->
            error({invalid_message, M})
    end.

%% @private
request_info([?HELLO, _, _]) ->
    #{request_type => ?HELLO, request_id => undefined};
request_info([?WELCOME, _, _]) ->
    #{request_type => ?WELCOME, request_id => undefined};
request_info([?CHALLENGE, _, _]) ->
    #{request_type => ?CHALLENGE, request_id => undefined};
request_info([?AUTHENTICATE, _, _]) ->
    #{request_type => ?AUTHENTICATE, request_id => undefined};
request_info([?ABORT, _, _]) ->
    #{request_type => ?ABORT, request_id => undefined};
request_info([?GOODBYE, _, _]) ->
    #{request_type => ?GOODBYE, request_id => undefined};
request_info([?ERROR | _]) ->
    #{request_type => ?ERROR, request_id => undefined};
request_info([?PUBLISH, ReqId | _]) ->
    #{request_type => ?PUBLISH, request_id => ReqId};
request_info([?PUBLISHED, ReqId | _]) ->
    #{request_type => ?PUBLISHED, request_id => ReqId};
request_info([?SUBSCRIBE, ReqId | _]) ->
    #{request_type => ?SUBSCRIBE, request_id => ReqId};
request_info([?SUBSCRIBED, ReqId | _]) ->
    #{request_type => ?SUBSCRIBED, request_id => ReqId};
request_info([?UNSUBSCRIBE, ReqId | _]) ->
    #{request_type => ?UNSUBSCRIBE, request_id => ReqId};
request_info([?UNSUBSCRIBED, ReqId]) ->
    #{request_type => ?UNSUBSCRIBED, request_id => ReqId};
request_info([?EVENT | _]) ->
    #{request_type => ?EVENT, request_id => undefined};
request_info([?EVENT_RECEIVED | _]) ->
    #{request_type => ?EVENT_RECEIVED, request_id => undefined};
request_info([?SUBSCRIBER_RECEIVED | _]) ->
    #{request_type => ?SUBSCRIBER_RECEIVED, request_id => undefined};
request_info([?CALL, ReqId | _]) ->
    #{request_type => ?CALL, request_id => ReqId};
request_info([?CANCEL, ReqId | _]) ->
    #{request_type => ?CANCEL, request_id => ReqId};
request_info([?INTERRUPT, ReqId | _]) ->
    #{request_type => ?INTERRUPT, request_id => ReqId};
request_info([?RESULT, ReqId | _]) ->
    #{request_type => ?RESULT, request_id => ReqId};
request_info([?REGISTER, ReqId | _]) ->
    #{request_type => ?REGISTER, request_id => ReqId};
request_info([?REGISTERED, ReqId | _]) ->
    #{request_type => ?REGISTERED, request_id => ReqId};
request_info([?UNREGISTER, ReqId | _]) ->
    #{request_type => ?UNREGISTER, request_id => ReqId};
request_info([?UNREGISTERED, ReqId]) ->
    #{request_type => ?UNREGISTERED, request_id => ReqId};
request_info([?INVOCATION, ReqId | _]) ->
    #{request_type => ?INVOCATION, request_id => ReqId};
request_info([?YIELD, ReqId | _]) ->
    #{request_type => ?YIELD, request_id => ReqId};
request_info({Head, {json, Tail}}) when is_binary(Tail) ->
    request_info(Head);
request_info({Head, {cbor, Tail, _}}) when is_binary(Tail) ->
    request_info(Head).

%% =============================================================================
%% PRIVATE: UTILS
%% =============================================================================

%% @private
%% A partial message to a peer of another encoding: the payload is decoded
%% (what partial decoding avoided) and the whole message encoded in `Enc`.
encode_decoded(Message0, Enc) ->
    encode(pack(bondy_wamp_message:decode_partial(Message0)), Enc).

%% @private
msgpack_encode({{Y, M, D}, {H, Mi, S}}, _Encode) when
    ?IS_DATETIME(Y, M, D, H, Mi, S)
->
    bondy_msgpack:encode_string(format_datetime({{Y, M, D}, {H, Mi, S}}));
msgpack_encode([{K, _} | _] = Value, Encode) when ?IS_KEY_VALUE_KEY(K) ->
    case is_key_value_list(Value) of
        true -> bondy_msgpack:encode_key_value_list(Value, Encode);
        false -> bondy_msgpack:encode_value(Value, Encode)
    end;
msgpack_encode(Value, Encode) ->
    bondy_msgpack:encode_value(Value, Encode).

%% @private
format_year(Y) when Y > 999 ->
    integer_to_binary(Y);
format_year(Y) ->
    B = integer_to_binary(Y),
    [lists:duplicate(4 - byte_size(B), $0) | B].

%% @private
format2digit(X) when X >= 0, X < 10 ->
    [$0, $0 + X];
format2digit(X) ->
    integer_to_list(X).

%% @private
format_seconds(S) when is_integer(S) ->
    format2digit(S);
format_seconds(S) when is_float(S) ->
    io_lib:format("~6.3.0f", [S]).

%% @private
-doc """
RFC: https://wamp-proto.org/wamp_latest_ietf.html#name-empty-arguments-and-keyword

- Implementations SHOULD avoid sending empty Arguments lists.
- Implementations SHOULD avoid sending empty ArgumentsKw dictionaries.
""".
pack_optionals(undefined, undefined, _) ->
    [];
pack_optionals([], KWArgs, Details) ->
    pack_optionals(undefined, KWArgs, Details);
pack_optionals(Args, KWArgs, Details) when map_size(KWArgs) =:= 0 ->
    pack_optionals(Args, undefined, Details);
pack_optionals(undefined, KWArgs, _) ->
    [[], KWArgs];
pack_optionals(Args, undefined, _) ->
    [Args];
pack_optionals(Args, KWArgs, _) ->
    [Args, KWArgs].

%% @private
-spec message_name(1..255) -> atom().

message_name(?HELLO) -> hello;
message_name(?WELCOME) -> welcome;
message_name(?ABORT) -> abort;
message_name(?CHALLENGE) -> challenge;
message_name(?AUTHENTICATE) -> authenticate;
message_name(?GOODBYE) -> goodbye;
message_name(?ERROR) -> error;
message_name(?PUBLISH) -> publish;
message_name(?PUBLISHED) -> published;
message_name(?SUBSCRIBE) -> subscribe;
message_name(?SUBSCRIBED) -> subscribed;
message_name(?UNSUBSCRIBE) -> unsubscribe;
message_name(?UNSUBSCRIBED) -> unsubscribed;
message_name(?EVENT) -> event;
message_name(?EVENT_RECEIVED) -> event_received;
message_name(?SUBSCRIBER_RECEIVED) -> subscriber_received;
message_name(?CALL) -> call;
message_name(?CANCEL) -> cancel;
message_name(?RESULT) -> result;
message_name(?REGISTER) -> register;
message_name(?REGISTERED) -> registered;
message_name(?UNREGISTER) -> unregister;
message_name(?UNREGISTERED) -> unregistered;
message_name(?INVOCATION) -> invocation;
message_name(?INTERRUPT) -> interrupt;
message_name(?YIELD) -> yield.

%% @private
-spec json_decode(binary(), [bondy_wamp_json:decode_opt()]) ->
    term()
    | {Head :: list(), {json, Tail :: binary()}}
    | no_return().

json_decode(Term, Opts) ->
    case key_value:get(partial_decode, Opts, true) of
        true ->
            maybe_partial_json_decode(Term, Opts);
        false ->
            bondy_wamp_json:decode(Term, Opts)
    end.

%% @private
maybe_partial_json_decode(<<"[", ?ERROR_CODE_CHARS, _/binary>> = Bin, _) ->
    partial(json, bondy_wamp_json:decode_head(Bin, #error.args - 1));
maybe_partial_json_decode(<<"[", ?PUBLISH_CODE_CHARS, _/binary>> = Bin, _) ->
    partial(json, bondy_wamp_json:decode_head(Bin, #publish.args - 1));
maybe_partial_json_decode(<<"[", ?EVENT_CODE_CHARS, _/binary>> = Bin, _) ->
    partial(json, bondy_wamp_json:decode_head(Bin, #event.args - 1));
maybe_partial_json_decode(<<"[", ?CALL_CODE_CHARS, _/binary>> = Bin, _) ->
    partial(json, bondy_wamp_json:decode_head(Bin, #call.args - 1));
maybe_partial_json_decode(<<"[", ?RESULT_CODE_CHARS, _/binary>> = Bin, _) ->
    partial(json, bondy_wamp_json:decode_head(Bin, #result.args - 1));
maybe_partial_json_decode(<<"[", ?INVOCATION_CODE_CHARS, _/binary>> = Bin, _) ->
    partial(json, bondy_wamp_json:decode_head(Bin, #invocation.args - 1));
maybe_partial_json_decode(<<"[", ?YIELD_CODE_CHARS, _/binary>> = Bin, _) ->
    partial(json, bondy_wamp_json:decode_head(Bin, #yield.args - 1));
maybe_partial_json_decode(Bin, Opts) when is_binary(Bin) ->
    bondy_wamp_json:decode(Bin, Opts).

%% @private
partial(json, {Head, Tail}) ->
    {Head, {json, Tail}};
partial(cbor, {Head, Tail, Count}) ->
    {Head, {cbor, Tail, Count}};
partial(_, Message) when is_list(Message) ->
    Message.

%% @private
-spec cbor_decode(binary(), [bondy_wamp_json:decode_opt()]) ->
    term()
    | {Head :: list(), {cbor, Tail :: binary(), Count :: 1..2}}
    | no_return().

cbor_decode(Term, Opts) ->
    case key_value:get(partial_decode, Opts, true) of
        true ->
            maybe_partial_cbor_decode(Term, Opts);
        false ->
            bondy_wamp_cbor:decode(Term, Opts)
    end.

%% @private
%% Match CBOR binary format: array header (major type 4, length < 24)
%% followed by the message type as a CBOR unsigned integer.
%% Message types < 24 are encoded as a single byte.
maybe_partial_cbor_decode(<<4:3, Len:5, ?ERROR, _/binary>> = Bin, _) when
    Len < 24
->
    partial(cbor, bondy_wamp_cbor:decode_head(Bin, #error.args - 1));
maybe_partial_cbor_decode(<<4:3, Len:5, ?PUBLISH, _/binary>> = Bin, _) when
    Len < 24
->
    partial(cbor, bondy_wamp_cbor:decode_head(Bin, #publish.args - 1));
%% Message types >= 24 are encoded as two bytes: <<24, Value>>.
maybe_partial_cbor_decode(<<4:3, Len:5, 24, ?EVENT, _/binary>> = Bin, _) when
    Len < 24
->
    partial(cbor, bondy_wamp_cbor:decode_head(Bin, #event.args - 1));
maybe_partial_cbor_decode(<<4:3, Len:5, 24, ?CALL, _/binary>> = Bin, _) when
    Len < 24
->
    partial(cbor, bondy_wamp_cbor:decode_head(Bin, #call.args - 1));
maybe_partial_cbor_decode(<<4:3, Len:5, 24, ?RESULT, _/binary>> = Bin, _) when
    Len < 24
->
    partial(cbor, bondy_wamp_cbor:decode_head(Bin, #result.args - 1));
maybe_partial_cbor_decode(
    <<4:3, Len:5, 24, ?INVOCATION, _/binary>> = Bin, _
) when
    Len < 24
->
    partial(cbor, bondy_wamp_cbor:decode_head(Bin, #invocation.args - 1));
maybe_partial_cbor_decode(<<4:3, Len:5, 24, ?YIELD, _/binary>> = Bin, _) when
    Len < 24
->
    partial(cbor, bondy_wamp_cbor:decode_head(Bin, #yield.args - 1));
maybe_partial_cbor_decode(Bin, Opts) when is_binary(Bin) ->
    bondy_wamp_cbor:decode(Bin, Opts).
