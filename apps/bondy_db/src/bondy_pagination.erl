%% =============================================================================
%% SPDX-FileCopyrightText: 2023 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_pagination).
-moduledoc """
The single end-user pagination contract shared by every paginated Bondy API.

A page is keyset (cursor) pagination: a bounded `t:result_set/0` plus an
opaque `t:cursor/0` to resume from. This module owns the **contract**:
the cursor record, the wire codec, the staleness discipline and the
external (WAMP-facing) shape. It also owns `keyset/4`, the walk for a
collection held in memory.

Every other *walk* belongs to its source. `bondy_relation` walks the shards
of a table, and `bondy_registry_meta` walks the nodes of the cluster. Every
walk mints the same `t:cursor/0`, so a client pages every source the same way.

Every source takes the resume cursor decoded. The caller decodes the wire text
once, with `decode_cursor/2` and the fingerprint that the source names. It
then passes the source a `t:cursor/0` or `undefined`.
`bondy_wamp_api_utils:page_reply/3,4` is that caller for every `bondy.*`
procedure.

The contract is a **shared type and codec**, not an Erlang behaviour. The page
functions of the sources take different arguments: a relation and a realm, an
entry type and a query, or a list of entries. No single callback fits them
all. What they share is the vocabulary below. They mint `t:cursor/0`, they
build `t:result_set/0` with `result/2`, and they externalise it with
`to_external/1`.

## The cursor

A cursor carries a `fingerprint` and a source-defined `payload`:

- `fingerprint` binds the cursor to the schema and topology that minted it.
  A source refuses a cursor of an incompatible source as `stale` and does not
  page from it. The source decides what its fingerprint covers:
  - for `bondy_relation`, the schema of the relation, the shard count of its
    table, and the realm;
  - for `bondy_registry_meta`, the entry type, the realm, the walk and the
    schema version;
  - for a caller of `keyset/4`, the procedure and its arguments.
- `payload` is opaque to this module — a shard-and-key position for one
  source, a node-walk record for another.

The cursor is opaque to clients: they receive the `encode_cursor/1` binary on
one page's `next` and echo it back as the next page's `cursor`.

## External shape

WAMP payloads round-trip through JSON, CBOR and MessagePack, so `to_external/1`
renders a page as a plain map of portable scalars, with the cursor as its wire
binary. Values pass through unchanged — the paginating source externalises them
before they reach the page (e.g. `bondy_registry_meta` produces `wamp_meta`
maps on the owning node), so they are already encoder-portable here.
""".

-record(cursor, {
    fingerprint :: binary(),
    payload :: term()
}).

-opaque cursor() :: #cursor{}.

-define(B64_OPTS, #{mode => urlsafe, padding => false}).
-define(SOURCE_FP_BYTES, 16).

-doc """
A page. `next` is `undefined` exactly when `has_more` is `false`; the
`result/2` constructor enforces this invariant.
""".
-type result_set() :: #{
    values := [term()],
    next := cursor() | undefined,
    has_more := boolean()
}.

-doc "The WAMP-facing page: a plain map of encoder-portable scalars.".
-type ext_page() :: #{
    binary() => [term()] | binary() | boolean()
}.

-export_type([cursor/0]).
-export_type([result_set/0]).
-export_type([ext_page/0]).

-export([decode_cursor/2]).
-export([encode_cursor/1]).
-export([fingerprint/1]).
-export([keyset/4]).
-export([map_values/2]).
-export([new_cursor/2]).
-export([numbered/2]).
-export([payload/1]).
-export([result/2]).
-export([source_fingerprint/1]).
-export([to_external/1]).

%% =============================================================================
%% API
%% =============================================================================

-doc """
Mint a cursor for a source `Payload` under `Fingerprint`. The source decides
what `Payload` holds (a shard-and-key position, a node-walk record, ...).
""".
-spec new_cursor(Fingerprint :: binary(), Payload :: term()) -> cursor().

new_cursor(Fingerprint, Payload) when is_binary(Fingerprint) ->
    #cursor{fingerprint = Fingerprint, payload = Payload}.

-doc "The source-defined payload of `Cursor`.".
-spec payload(Cursor :: cursor()) -> term().

payload(#cursor{payload = Payload}) ->
    Payload.

-doc "The fingerprint `Cursor` was minted under.".
-spec fingerprint(Cursor :: cursor()) -> binary().

fingerprint(#cursor{fingerprint = Fingerprint}) ->
    Fingerprint.

-doc """
Build a `t:result_set/0` from `Values` and the next cursor, computing
`has_more`. Pass `undefined` as `Next` for the final page.
""".
-spec result(Values :: [term()], Next :: cursor() | undefined) ->
    result_set().

result(Values, undefined) when is_list(Values) ->
    #{values => Values, next => undefined, has_more => false};
result(Values, #cursor{} = Next) when is_list(Values) ->
    #{values => Values, next => Next, has_more => true}.

-doc """
Returns the fingerprint of the source that `Identity` describes. The
fingerprint is a truncated SHA-256 of the deterministic external term of
`Identity`.

`Identity` holds what a cursor has to stay bound to:
- the procedure;
- the arguments that scope its collection, such as a realm or a user;
- a version that the source bumps when the encoding of its keys changes.

Two identities that differ in any of these give different fingerprints. So a
cursor minted for one identity is `stale` for the other.
""".
-spec source_fingerprint(Identity :: term()) -> binary().

source_fingerprint(Identity) ->
    Full = crypto:hash(sha256, term_to_binary(Identity, [deterministic])),
    binary:part(Full, 0, ?SOURCE_FP_BYTES).

-doc """
Returns one page, by key, of a collection that is held in memory.

The caller is a source that is small by construction and that it reads whole
on every call: configuration, the members of the cluster, or a static
catalogue. `Entries` are `{Key, Value}` pairs with unique keys, in any order.
The page holds the values of up to `Limit` entries in ascending key order. It
starts after the key that `Cursor` names. The next cursor names the last key
on the page.

The walk resumes by key, not by position. So a page does not repeat or skip an
entry when the collection changes between calls
(`bondy_pagination_proper_test:prop_keyset_walk_under_mutation`):
- the walk does not see an entry added before the key of the cursor;
- the walk sees an entry added after that key;
- a deleted key still marks where the walk stands.

A cursor is wire input, and a client can mint one with a known fingerprint.
So `keyset/4` returns errors for cursors it did not mint:
- `{error, stale}` for a cursor minted under another fingerprint;
- `{error, malformed}` for a cursor under this fingerprint with a payload that
  `keyset/4` does not mint.

Raises `{duplicate_key, Key}` when two entries share a key. A page boundary
between them would skip one, so a duplicate key is a defect in the source.
""".
-spec keyset(
    Fingerprint :: binary(),
    Entries :: [{Key :: term(), Value :: term()}],
    Limit :: pos_integer(),
    Cursor :: cursor() | undefined
) -> {ok, result_set()} | {error, stale | malformed}.

keyset(Fingerprint, Entries, Limit, Cursor) when
    is_binary(Fingerprint), is_list(Entries), is_integer(Limit), Limit > 0
->
    Sorted = lists:keysort(1, Entries),
    ok = assert_unique_keys(Sorted),
    case after_cursor(Fingerprint, Cursor, Sorted) of
        {ok, Rest} when length(Rest) > Limit ->
            {Page, _} = lists:split(Limit, Rest),
            {LastKey, _} = lists:last(Page),
            {ok,
                result(
                    [V || {_, V} <- Page],
                    new_cursor(Fingerprint, {key, LastKey})
                )};
        {ok, Rest} ->
            {ok, result([V || {_, V} <- Rest], undefined)};
        {error, _} = Error ->
            Error
    end.

-doc """
Returns `Entries` keyed for `keyset/4`, for entries whose natural keys can
repeat. Each `{Key, Value}` becomes `{{Key, Hash, N}, Value}`:
- `Hash` is a hash of `Identity(Value)`;
- `N` counts from 1 among the entries with the same `Key` and `Hash`.

Some collections hold entries that share a natural key. Several peer
connections on one channel render alike, and two alarm IDs can render to one
wire ID. `Identity` returns what tells such entries apart. It has to return
the same term for as long as the entry exists, so that the key of the entry
does not move between two pages. A connection uses its whole value, because
nothing updates it. An alarm uses only `raised_at`, because an update rewrites
its details.

Entries with different identities get different keys. So an entry that leaves
between two pages does not move another entry below the cursor
(`bondy_pagination_test:numbered_survivor_is_not_skipped_test`). Only entries
with equal identities share an ordinal sequence, and a client cannot tell
those entries apart. A page can then be wrong only about how many of them it
shows. Two identities whose hashes collide share a sequence too, with a chance
of 2^-32 per pair. In that case, an entry that leaves can cause the walk to
skip the other entry once.
""".
-spec numbered(
    Identity :: fun((Value :: term()) -> term()),
    [{Key :: term(), Value :: term()}]
) ->
    [
        {
            {Key :: term(), Hash :: non_neg_integer(), pos_integer()},
            Value :: term()
        }
    ].

numbered(Identity, Entries) when is_function(Identity, 1), is_list(Entries) ->
    Hashed = lists:sort([
        {{K, erlang:phash2(Identity(V), 1 bsl 32)}, V}
     || {K, V} <- Entries
    ]),
    {Numbered, _} = lists:mapfoldl(
        fun
            ({{K, H} = Id, V}, {Id, N}) -> {{{K, H, N + 1}, V}, {Id, N + 1}};
            ({{K, H} = Id, V}, {_, _}) -> {{{K, H, 1}, V}, {Id, 1}}
        end,
        {make_ref(), 0},
        Hashed
    ),
    Numbered.

-doc """
Returns `ResultSet` with `Fun` applied to each of its values. The cursor and
any other entries of `ResultSet` do not change.

A source uses `map_values/2` to turn a page of internal records into a page of
their external form.
""".
-spec map_values(Fun :: fun((term()) -> term()), ResultSet :: result_set()) ->
    result_set().

map_values(Fun, #{values := Values} = ResultSet) when is_function(Fun, 1) ->
    ResultSet#{values := [Fun(V) || V <- Values]}.

-doc """
Encode `Cursor` to an opaque wire binary. The inverse is `decode_cursor/2`.

The binary is base64url with no padding, so it holds only `[A-Za-z0-9_-]`.
It is the same ASCII text in JSON, CBOR, MessagePack and an HTTP query string.
In a query string, a `+` from the standard alphabet would decode as a space.
""".
-spec encode_cursor(Cursor :: cursor()) -> binary().

encode_cursor(#cursor{} = Cursor) ->
    base64:encode(term_to_binary(Cursor), ?B64_OPTS).

-doc """
Decode a wire cursor produced by `encode_cursor/1`, validating that it was
minted under `Fingerprint`.

Returns `{ok, Cursor}`, `{error, stale}` when the cursor's fingerprint does
not match (the source was re-keyed / re-sharded, or the cursor belongs to a
different source — the caller should restart from the first page), or
`{error, malformed}` when the binary is not a decodable cursor.
""".
-spec decode_cursor(Fingerprint :: binary(), Bin :: binary()) ->
    {ok, cursor()} | {error, stale | malformed}.

decode_cursor(Fingerprint, Bin) when is_binary(Fingerprint), is_binary(Bin) ->
    case is_wire_text(Bin) of
        true ->
            %% `is_wire_text/1` admits only text that `base64:decode/2`
            %% accepts (`bondy_pagination_proper_test:prop_wire_text_decodes`).
            %% The one error left is `badarg` from `[safe]`. It comes from
            %% bytes that are not a term, or that name an unknown atom.
            try binary_to_term(base64:decode(Bin, ?B64_OPTS), [safe]) of
                #cursor{fingerprint = Fingerprint} = Cursor ->
                    {ok, Cursor};
                #cursor{} ->
                    {error, stale};
                Term when not is_record(Term, cursor) ->
                    {error, malformed}
            catch
                error:badarg ->
                    {error, malformed}
            end;
        false ->
            {error, malformed}
    end.

-doc """
Render `ResultSet` as a WAMP-facing map of encoder-portable scalars. The
`next` cursor becomes its `encode_cursor/1` binary under `<<"cursor">>`, absent
on the final page. Values pass through unchanged — the paginating source
externalises them (e.g. `bondy_registry_meta` produces `wamp_meta` maps on the
owning node), so they are already encoder-portable here.
""".
-spec to_external(ResultSet :: result_set()) -> ext_page().

to_external(#{values := Values, next := Next, has_more := HasMore}) ->
    Base = #{
        <<"values">> => Values,
        <<"has_more">> => HasMore
    },
    case Next of
        undefined ->
            Base;
        #cursor{} ->
            Base#{<<"cursor">> => encode_cursor(Next)}
    end.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% `Sorted` is sorted by key, so equal keys are adjacent. The check uses `==`,
%% not `=:=`, because `keyset/4` compares with `<` and `=<`. Those operators
%% treat `1` and `1.0` as one key.
assert_unique_keys([{K1, _}, {K2, _} | _]) when K1 == K2 ->
    error({duplicate_key, K1});
assert_unique_keys([_, Next | Rest]) ->
    assert_unique_keys([Next | Rest]);
assert_unique_keys([_]) ->
    ok;
assert_unique_keys([]) ->
    ok.

%% @private
after_cursor(_, undefined, Sorted) ->
    {ok, Sorted};
after_cursor(Fingerprint, #cursor{fingerprint = Fingerprint} = C, Sorted) ->
    case C#cursor.payload of
        {key, Last} ->
            {ok, lists:dropwhile(fun({Key, _}) -> Key =< Last end, Sorted)};
        Payload when not is_tuple(Payload); tuple_size(Payload) =/= 2 ->
            {error, malformed};
        {Tag, _} when Tag =/= key ->
            {error, malformed}
    end;
after_cursor(_, #cursor{fingerprint = Other}, _) when is_binary(Other) ->
    {error, stale}.

%% @private
%% Whether `encode_cursor/1` could have produced `Bin`. The text has to use the
%% base64url alphabet, with no padding, at a length that unpadded base64 can
%% have. No byte string encodes to a length of `4k + 1`. One leftover
%% character holds 6 bits, which is less than a byte.
is_wire_text(Bin) ->
    byte_size(Bin) rem 4 =/= 1 andalso is_b64url(Bin).

%% @private
is_b64url(<<C, Rest/binary>>) when
    (C >= $A andalso C =< $Z) orelse
        (C >= $a andalso C =< $z) orelse
        (C >= $0 andalso C =< $9) orelse
        C =:= $- orelse
        C =:= $_
->
    is_b64url(Rest);
is_b64url(<<>>) ->
    true;
is_b64url(<<_, _/binary>>) ->
    false.
