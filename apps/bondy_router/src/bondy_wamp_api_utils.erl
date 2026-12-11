%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_wamp_api_utils).
-moduledoc """
Utility functions for the Bondy WAMP API, including validation of
administrative call arguments and the construction of WAMP error messages.

## Two families of argument validator, and which one a procedure wants

`bondy.*` procedures come in two shapes, and reading the wrong validator onto
a procedure is a silent defect rather than a compile error.

**A realm-first procedure** takes the realm it operates on as its FIRST
positional argument — `bondy.rbac.user.add(RealmUri, Data)`. Use
`validate_call_args/3,4` or `validate_admin_call_args/3,4`. They do three
things: check the arity, DEFAULT a missing realm argument to the session's own
realm, and refuse a session asking to operate on a realm that is not its own
unless it is the master realm. The defaulting is the point — a session already
in a realm should not have to name it.

The defaulting stops where it would make a call ambiguous. A procedure that
also takes an optional trailing argument (`Min < Max`) must be given the realm:
with it omitted, a call of `Min` arguments could be the realm plus the required
ones, or the required ones plus the optional one, and only the count would
decide. `bondy_wamp_api_arity_SUITE` checks the refusal for each such
procedure.

**A procedure with no realm argument** takes something else first — an id, a
name, a document, or nothing at all. Use `call_args/3,4` or
`admin_call_args/3,4`. They check the arity EXACTLY and do nothing else.

Handing a realm-first validator to a procedure of the second kind is what the
second family exists to prevent, and it goes wrong in two ways. It pads: a call
one argument short is completed with the caller's realm URI, so
`bondy.realm.create()` with no arguments reaches `bondy_realm:create/1` with
the master realm's URI as its argument instead of being refused for arity. And
it authorises by accident: the realm-matching clause compares the first
argument against the session's realm, so a procedure whose first argument is
an id is refused for every non-master session — a real refusal, but not the
one anyone wrote, and it disappears the moment the argument happens to equal a
realm URI.

`admin_call_args/3,4` is the master-realm check written as itself. The two
families are otherwise interchangeable at the call site, so migrating a
procedure is a one-line change; `bondy_wamp_api_arity_test` reads which family
each dispatch clause reaches out of the compiled abstract code and drives the
short call against every procedure in the second family.
""".
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy.hrl").

-export([decode_call/1]).
-export([entry_result/3]).
-export([error/2]).
-export([maybe_error/2]).
-export([deprecated_procedure_error/1]).
-export([no_such_procedure_error/1]).
-export([no_such_procedure_error/3]).
-export([unknown_listener_error/2]).
-export([suspended_listeners_error/2]).
-export([node_spec/0]).
-export([dry_run/1]).
-export([dry_run_result/3]).
-export([wants_progress/1]).
-export([stream_pages/3]).
-export([encodable/1]).
-export([page_limit/3]).
-export([invalid_cursor_error/2]).
-export([page_cursor/1]).
-export([page_default/0]).
-export([page_extras/1]).
-export([page_max/0]).
-export([page_reply/3]).
-export([page_reply/4]).
-export([map_pager/2]).
-export([keyset_reply/3]).
-export([deadline/1]).
-export([retry_deadline/1]).
-export([budget/2]).
-export([admin_call_args/3]).
-export([admin_call_args/4]).
-export([call_args/3]).
-export([call_args/4]).
-export([validate_admin_call_args/3]).
-export([validate_admin_call_args/4]).
-export([validate_call_args/3]).
-export([validate_call_args/4]).

-compile({no_auto_import, [error/2]}).

%% The most pages `stream_pages/3` will send before deciding the source is not
%% converging. Generous — 10k pages is far more than any bounded `bondy.*`
%% enumeration produces — because tripping it means a defective pager, not a
%% large result.
-define(STREAM_MAX_CHUNKS, 10000).
%% The page sizes of every paginated `bondy.*` procedure whose source has none
%% of its own. `bondy_registry_meta` reads its own from `bondy_config`.
-define(PAGE_DEFAULT, 100).
-define(PAGE_MAX, 1000).

-type pager() :: fun(
    (Limit :: pos_integer(), Cursor :: bondy_pagination:cursor() | undefined) ->
        {ok, bondy_pagination:result_set()} | {error, term()}
).

-export_type([pager/0]).

%% =============================================================================
%% API
%% =============================================================================

-spec node_spec() -> map().

node_spec() ->
    #{listen_addrs := Addrs0} = NodeSpec = partisan:node_spec(),

    NodeSpec#{
        name => partisan:nodestring(),
        listen_addrs => [
            Addr#{ip => list_to_binary(inet:ntoa(IP))}
         || #{ip := IP} = Addr <- Addrs0
        ]
    }.

-doc """
The CALL as a procedure Bondy implements consumes it: `{ok, Call}` with its
payload decoded, or `{error, Reply}` when the CALL is in Payload Passthru Mode,
whose payload Bondy cannot read.
""".
-spec decode_call(wamp_call()) -> {ok, wamp_call()} | {error, wamp_error()}.

decode_call(#call{options = #{ppt_scheme := _}} = M) ->
    Reason = bondy_connect_error:new(invalid_argument, #{
        message => ~"Payload Passthru Mode is not supported on Bondy Meta API."
    }),
    {error,
        bondy_wamp_error:to_wamp(
            Reason,
            ?CALL,
            M#call.request_id,
            maps:without(?WAMP_PPT_ATTRS, M#call.options)
        )};
decode_call(#call{} = M) ->
    {ok, bondy_wamp_message:decode_partial(M)}.

-doc """
Whether this CALL asks for a DRY RUN: `dry_run` in its `KWArgs`.

A dry run performs every check the real call performs and then stops before
the first act that changes anything, replying with what it WOULD have done.
It is opt-in per procedure — `bondy_task_catalogue` says which ones — and a
procedure that does not read this simply acts, which is why the marker on the
reply (`dry_run_result/3`) matters as much as this does.

KWArgs rather than a CALL option: this is an argument to the procedure, and
for a `bondy.*` procedure Bondy is the callee. A `_`-prefixed option would say
the opposite — that the router should treat the call differently — which is
not what happens.

**An unrecognised value THROWS rather than defaulting.** Both defaults are
wrong: reading it as `false` runs for real a call that asked not to, and
reading it as `true` refuses to do work that was asked for. Only `true`,
`false` and their string spellings are accepted, and absence is `false`.
""".
-spec dry_run(bondy_wamp_message:call()) -> boolean() | no_return().

dry_run(#call{} = M) ->
    case kwarg(M, dry_run, ~"dry_run", false) of
        V when V == true; V == ~"true" ->
            true;
        V when V == false; V == ~"false" ->
            false;
        Other ->
            error(bad_dry_run_error(M, Other))
    end.

-doc """
The reply to a dry run: `Would`, a sentence naming what the real call would
have done, and `Detail`, whatever the procedure can say about it.

Every such reply carries `dry_run => true`, and the convention depends on it.
A caller that sent `dry_run` and got back a plain success cannot tell
"validated, nothing written" from "done". The caller most likely to make that
mistake is the one this convention exists for.
""".
-spec dry_run_result(
    bondy_wamp_message:call(), binary(), map()
) -> wamp_result().

dry_run_result(#call{request_id = ReqId}, Would, Detail) when
    is_binary(Would), is_map(Detail)
->
    bondy_wamp_message:result(ReqId, #{}, [
        Detail#{~"dry_run" => true, ~"would" => Would}
    ]).

-doc """
A `bondy_registry_meta` read of the registration or subscription `Id`, with
`not_found` replaced by the WAMP error the meta API specification names for it:
`wamp.error.no_such_registration` or `wamp.error.no_such_subscription`.
`unavailable` is kept: a node that may hold the entry could not be reached, so
its absence is not confirmed.
""".
-spec entry_result(
    Type :: registration | subscription,
    Id :: id(),
    Result :: {ok, term()} | {error, not_found | unavailable}
) -> {ok, term()} | {error, bondy_connect_error:t() | unavailable}.

entry_result(_, _, {ok, _} = OK) ->
    OK;
entry_result(registration, Id, {error, not_found}) ->
    {error,
        bondy_connect_error:new(no_such_registration, #{
            details => #{registration_id => Id}
        })};
entry_result(subscription, Id, {error, not_found}) ->
    {error,
        bondy_connect_error:new(no_such_subscription, #{
            details => #{subscription_id => Id}
        })};
entry_result(_, _, {error, unavailable} = Error) ->
    Error.

-doc """
The `N` positional arguments of a call that takes NO realm argument.

Exactly `N`: neither fewer nor more. Nothing is defaulted and nothing is
prepended, so argument `1` is the argument the caller sent — which is the whole
difference from `validate_call_args/3`, and the reason a procedure whose first
argument is an id must use this one.

No authorisation of its own. The operation is on the session's own realm, so
the `wamp.call` permission the dealer already applies is the authority; use
`admin_call_args/3` where the procedure is master-realm-only.

Throws a `bondy_wamp_message:error()`.
""".
-spec call_args(wamp_call(), bondy_context:t(), non_neg_integer()) ->
    Args :: list() | no_return().

call_args(Msg, Ctxt, N) ->
    call_args(Msg, Ctxt, N, N).

-doc """
As `call_args/3`, for a procedure accepting between `Min` and `Max` positional
arguments.

Throws a `bondy_wamp_message:error()`.
""".
-spec call_args(
    wamp_call(), bondy_context:t(), non_neg_integer(), non_neg_integer()
) -> Args :: list() | no_return().

call_args(Msg, _Ctxt, Min, Max) ->
    exact_args(Msg, Min, Max).

-doc """
The `N` positional arguments of a master-realm-only call that takes NO realm
argument.

As `call_args/3`, plus the check `validate_admin_call_args/3` only reaches when
the call arrives with no arguments at all: the session must be in the master
realm. Written as itself rather than falling out of a realm comparison, so the
refusal does not depend on how many arguments the caller happened to send.

Throws a `bondy_wamp_message:error()`.
""".
-spec admin_call_args(wamp_call(), bondy_context:t(), non_neg_integer()) ->
    Args :: list() | no_return().

admin_call_args(Msg, Ctxt, N) ->
    admin_call_args(Msg, Ctxt, N, N).

-doc """
As `admin_call_args/3`, for a procedure accepting between `Min` and `Max`
positional arguments.

Throws a `bondy_wamp_message:error()`.
""".
-spec admin_call_args(
    wamp_call(), bondy_context:t(), non_neg_integer(), non_neg_integer()
) -> Args :: list() | no_return().

admin_call_args(Msg, Ctxt, Min, Max) ->
    %% Arity BEFORE authority, matching `do_validate_call_args/6`: a caller in
    %% the wrong realm sending the wrong number of arguments has always been
    %% told about the arity, and a suite asserting the refusal has to send the
    %% right count to reach it.
    Args = exact_args(Msg, Min, Max),
    case bondy_context:realm_uri(Ctxt) of
        ?MASTER_REALM_URI -> Args;
        _ -> error(unauthorized(Msg, Ctxt))
    end.

-doc """
The `limit` KWArg of a paginated `bondy.*` procedure: the caller's page size,
clamped to `Max` and falling back to `Default`.

KWArgs rather than a CALL option, for the reason `dry_run/1` gives: a page
size is an argument to the procedure, and for a `bondy.*` procedure Bondy is
the callee. A CALL option would never reach a callee, because `bondy_dealer`
builds INVOCATION.Details from `?WAMP_PPT_ATTRS ++ ?WAMP_TRACE_ATTRS` only, so
no procedure outside the static `bondy.*` table could implement it.

The limit is an integer or its decimal text. The Admin API forwards the HTTP
query parameter `_limit` as text, as it arrived (`bondy_admin_api.json`). If
this function read `"50"` as junk, the page size would silently become
`Default`.

**Deliberately tolerant.** A junk or out-of-range limit falls back to
`Default` rather than erroring, because a page size has a sane default and
refusing the call would be a worse answer than bounding it. `page_cursor/1` is
strict for the opposite reason.
""".
-spec page_limit(
    bondy_wamp_message:call(), Default :: pos_integer(), Max :: pos_integer()
) -> pos_integer().

page_limit(#call{} = M, Default, Max) when
    is_integer(Default), Default > 0, is_integer(Max), Max >= Default
->
    case integer_text(kwarg(M, limit, ~"limit", Default)) of
        N when is_integer(N), N > 0, N =< Max ->
            N;
        _ ->
            Default
    end.

-doc "Returns the page size of a paginated `bondy.*` procedure called without `limit`.".
-spec page_default() -> pos_integer().

page_default() ->
    ?PAGE_DEFAULT.

-doc "Returns the largest `limit` that a paginated `bondy.*` procedure honours.".
-spec page_max() -> pos_integer().

page_max() ->
    ?PAGE_MAX.

-doc """
Returns what `page_reply/4` returns with the shared bounds, `page_default/0`
and `page_max/0`.
""".
-spec page_reply(wamp_call(), Fingerprint :: binary(), pager()) ->
    {reply, wamp_result() | wamp_error()}.

page_reply(M, Fingerprint, Pager) ->
    page_reply(M, {?PAGE_DEFAULT, ?PAGE_MAX}, Fingerprint, Pager).

-doc """
Returns the reply of a paginated `bondy.*` procedure: one page of the
collection that `Pager` walks.

Every paginated procedure replies through this function. So every procedure
reads `limit` and `cursor` the same way and answers with the same shape:

- `page_limit/3` reads `limit` within `{Default, Max}`.
- This function decodes `cursor` with `Fingerprint`, the fingerprint of the
  source that minted it. It passes the decoded cursor to `Pager`.
- A cursor that is not a binary, or that `bondy_pagination:decode_cursor/2`
  refuses, never reaches `Pager`. The reply is `invalid_cursor_error/2`.
- The only argument of the RESULT is `bondy_pagination:to_external/1` of the
  page. The binary-keyed entries of the page (`page_extras/1`) sit beside it.

`Pager` can refuse a cursor itself with `{error, stale | malformed}`. The
reply is then `invalid_cursor_error/2` too. Any other `{error, Reason}` from
`Pager` replies with `error/2`.
""".
-spec page_reply(
    wamp_call(),
    {Default :: pos_integer(), Max :: pos_integer()},
    Fingerprint :: binary(),
    pager()
) -> {reply, wamp_result() | wamp_error()}.

page_reply(#call{} = M, {Default, Max}, Fingerprint, Pager) when
    is_binary(Fingerprint), is_function(Pager, 2)
->
    Limit = page_limit(M, Default, Max),
    Reply =
        case decode_page_cursor(Fingerprint, page_cursor(M)) of
            {ok, Cursor} ->
                case Pager(Limit, Cursor) of
                    {ok, Page} ->
                        %% The keys of the page merge last, so an extra cannot
                        %% replace them. `send_chunk/5` follows the same rule.
                        Ext = maps:merge(
                            page_extras(Page),
                            bondy_pagination:to_external(Page)
                        ),
                        bondy_wamp_message:result(
                            M#call.request_id, #{}, [Ext]
                        );
                    {error, Reason} when
                        Reason == stale; Reason == malformed
                    ->
                        invalid_cursor_error(Reason, M);
                    {error, Reason} ->
                        error(Reason, M)
                end;
            {error, Reason} ->
                invalid_cursor_error(Reason, M)
        end,
    {reply, Reply}.

-doc """
Returns the reply of a paginated `bondy.*` procedure that reads its collection
whole on every call. Such a collection is configuration, the members of the
cluster, a static catalogue, or a join made in memory.

`Source` returns the collection and the extras:
- the collection is a list of `{Key, Value}` pairs with unique keys, and each
  value is already in its external form;
- the extras are binary-keyed entries to send beside the page
  (`page_extras/1`).

`Source` runs only after this function accepts the cursor.
`bondy_pagination:keyset/4` pages the collection by key, under the fingerprint
of `Identity`. `Identity` names the procedure and the arguments that scope its
collection. So a cursor of one procedure, or of one user, is `stale` for
another.
""".
-spec keyset_reply(
    wamp_call(),
    Identity :: term(),
    Source :: fun(() -> {[{Key :: term(), Value :: term()}], Extras :: map()})
) -> {reply, wamp_result() | wamp_error()}.

keyset_reply(M, Identity, Source) when is_function(Source, 0) ->
    Fingerprint = bondy_pagination:source_fingerprint(Identity),
    page_reply(M, Fingerprint, fun(Limit, Cursor) ->
        {Entries, Extras} = Source(),
        case bondy_pagination:keyset(Fingerprint, Entries, Limit, Cursor) of
            {ok, Page} -> {ok, maps:merge(Extras, Page)};
            {error, _} = Error -> Error
        end
    end).

-doc """
Returns `Pager` with `Fun` applied to each value of the pages it returns.

A handler uses it when its source pages internal records. The result pages
their external form, for `page_reply/3,4`.
""".
-spec map_pager(fun((term()) -> term()), pager()) -> pager().

map_pager(Fun, Pager) when is_function(Fun, 1), is_function(Pager, 2) ->
    fun(Limit, Cursor) ->
        case Pager(Limit, Cursor) of
            {ok, Page} -> {ok, bondy_pagination:map_values(Fun, Page)};
            {error, _} = Error -> Error
        end
    end.

-doc """
The `cursor` KWArg of a paginated `bondy.*` procedure, or `undefined`.

Returned RAW: the caller decodes it, because the fingerprint a cursor must
carry belongs to the source that minted it. A non-binary value is returned as
it stands so the caller can refuse it — a resume position cannot be guessed,
which is why this has no tolerant fallback where `page_limit/3` does.
""".
-spec page_cursor(bondy_wamp_message:call()) -> term().

page_cursor(#call{} = M) ->
    kwarg(M, cursor, ~"cursor", undefined).

-doc """
The ERROR for a `cursor` that `bondy_pagination:decode_cursor/2` refused. A
bad cursor is the caller's, not the node's.
""".
-spec invalid_cursor_error(stale | malformed, wamp_call()) -> wamp_error().

invalid_cursor_error(Reason, M) when Reason == stale; Reason == malformed ->
    Error = bondy_connect_error:new(invalid_argument, #{
        message => ~"Invalid pagination cursor.",
        description =>
            <<
                "The `cursor` argument is not a cursor this procedure minted, "
                "or was minted by an incompatible release. Restart from the "
                "first page by omitting it."
            >>,
        details => #{reason => Reason}
    }),
    bondy_wamp_error:to_wamp(
        Error, ?CALL, bondy_wamp_message:request_id(M), #{}
    ).

-doc """
The wire keys a pager put on its own result set.

`bondy_pagination:result/2` builds the three keys pagination itself owns
(`values`, `next`, `has_more`). A pager may add BINARY-keyed entries of its own
to that map, and this is what carries them onto every reply — the single-page
one and each progressive chunk alike. `bondy.alarm.history` uses it for
`not_reached`, which a caller must see BOTH ways: a page that is short because
a node could not be reached is not the same answer as a page that is short.
""".
-spec page_extras(bondy_pagination:result_set()) -> map().

page_extras(Page) when is_map(Page) ->
    maps:without([values, next, has_more], Page).

-doc """
The instant a CALL's `_deadline` option names, in `erlang:system_time`
milliseconds, or `infinity`.

`_deadline` is stated as a duration FROM NOW and read here as the instant it
means, because that is the only form a multi-step operation can keep comparing
against as it proceeds. Extension options pass WAMP validation UNTYPED, so
anything but a usable positive integer means no deadline rather than an error.

Shared with `bondy_dealer:promise_deadline/1`: a routed call and a static
`bondy.*` handler must not read the same option two ways.
""".
-spec deadline(map()) -> integer() | infinity.

deadline(Opts) when is_map(Opts) ->
    case maps:get('_deadline', Opts, undefined) of
        D when is_integer(D), D > 0 ->
            erlang:system_time(millisecond) + D;
        _ ->
            infinity
    end.

-doc """
The instant after which a CALL that asked for `_retries` gets no further
attempt, in `erlang:system_time` milliseconds, or `infinity` when it asked for
none.

It is the call's `_deadline` when it set one, and otherwise `_retries + 1`
call timeouts from now. `bondy_dealer:retry/1` starts no attempt after it, and
`bondy_router_peer:call/5` waits for the reply until it.
""".
-spec retry_deadline(map()) -> integer() | infinity.

retry_deadline(#{'_retries' := N} = Opts) when is_integer(N), N > 0 ->
    case deadline(Opts) of
        infinity ->
            erlang:system_time(millisecond) +
                (N + 1) * bondy_router_utils:timeout(Opts);
        Deadline ->
            Deadline
    end;
retry_deadline(Opts) when is_map(Opts) ->
    infinity.

-doc """
How long a `bondy.*` handler may wait RIGHT NOW: what is left of `Deadline`,
never more than `Ceiling` and never less than zero.

The one rule for turning a caller's `_deadline` into a timeout, so a fan-out's
budget cannot be spelled two ways. `Ceiling` is the handler's own bound for the
wait — what it would have waited without a deadline — and the caller can only
ever shorten it. A caller cannot lengthen a wait the handler chose, because a
`_deadline` is a caller saying when to give up, not a caller granting patience.

Zero is a real answer and means DO NOT WAIT. A caller whose budget is gone must
get the fail-closed reading of whatever the wait was for — for
`bondy_cluster_api:survey/2` that is "this member is silent, so the leave is
unsafe", never "it answered".

Measured on `erlang:system_time/1` because that is the clock `deadline/1`
returns an instant on, and the clock `bondy_rpc_promise` stores its expiry on
(the expiry is part of the promise's ETS key). The three have to agree.
""".
-spec budget(Deadline :: integer() | infinity, Ceiling :: pos_integer()) ->
    non_neg_integer().

budget(infinity, Ceiling) when is_integer(Ceiling), Ceiling > 0 ->
    Ceiling;
budget(Deadline, Ceiling) when
    is_integer(Deadline), is_integer(Ceiling), Ceiling > 0
->
    min(Ceiling, max(0, Deadline - erlang:system_time(millisecond))).

-doc """
Whether this CALL asked for PROGRESSIVE RESULTS.

`receive_progress` reaches a static `bondy.*` handler only when this build
implements `progressive_call_results` AND the caller announced it in HELLO:
`bondy_dealer:maybe_strip_receive_progress/2` removes the option otherwise, and
it runs in `do_forward/2` BEFORE the `bondy.*` dispatch. So this is a plain
read of an already-gated option and needs no check of its own.
""".
-spec wants_progress(bondy_wamp_message:call()) -> boolean().

wants_progress(#call{options = Opts}) when is_map(Opts) ->
    maps:get(receive_progress, Opts, false) == true;
wants_progress(#call{}) ->
    false.

-doc """
Stream a paginated source to the caller as PROGRESSIVE RESULTS, one WAMP
RESULT per page.

`Fun` is the source's own pager: it takes `undefined` for the first page and a
`t:bondy_pagination:cursor/0` thereafter, and answers a
`t:bondy_pagination:result_set/0`. That is the SAME function the single-page
reply calls, so the two modes cannot answer differently — progressive is a
different delivery of one result, not a second implementation of it.

Each chunk carries `values` and `has_more`, the same keys
`bondy_pagination:to_external/1` produces, so a client parses one shape either
way. No `cursor`: there is nothing to resume, which is the whole point of
asking for progress instead of paging.

The last chunk is a FINAL result and every earlier one carries
`progress => true`, so the call settles exactly once. An error part-way through
is returned to the caller of this function to send as a WAMP ERROR, which also
settles the call — a caller that has already received chunks learns the
enumeration did not finish rather than waiting on a result that will not come.

Returns `ok` once the final result is sent; the calling `handle_call/3` then
returns `ok` so `bondy_dealer:apply_static_callback/3` does not send a second
reply.

**Bounded in TIME by the caller's `CALL.Options._deadline`.** That is what the
option is for: the WAMP call timeout is, for a progressive call, an inactivity
window that every chunk restarts, so a slowly-dripping stream is otherwise
unbounded (`bondy_dealer:promise_deadline/1` says the same thing about the
routed path). The FIRST page always runs — a stream that sent nothing would be
a worse answer than a truncated one — and the deadline is consulted only after
a chunk has gone out, so it can shorten a stream and never empty one.

Running out of deadline, and a source that never reports `has_more => false`
exhausting the chunk budget, both settle the call with an ERROR rather than a
final result. The asymmetry between them is in whose fault it is, and the two
are rendered differently by the caller: a spent deadline is the CALLER's own
bound and answers `wamp.error.timeout`; an exhausted chunk budget is a broken
pager and answers as an internal fault.

**Runs SYNCHRONOUSLY in the calling router process**, so it is for BOUNDED
enumerations — the alarm history ring is capped per node, which is why it is
the first user. A source that can answer an unbounded number of pages should
stay paginated, or move this loop to a worker, rather than hold that process
for the length of the stream.
""".
-spec stream_pages(
    bondy_wamp_message:call(),
    bondy_context:t(),
    fun(
        (bondy_pagination:cursor() | undefined) ->
            {ok, bondy_pagination:result_set()} | {error, term()}
    )
) -> ok | {error, term()}.

stream_pages(#call{} = M, Ctxt, Fun) when is_function(Fun, 1) ->
    stream_pages(
        M, Ctxt, Fun, undefined, ?STREAM_MAX_CHUNKS, deadline(M#call.options)
    ).

-doc """
A term as a WAMP-encodable one: the rendering a `bondy.*` read API puts
between its own terms and the encoder.

**Total.** Every term has an image, and that is the whole contract: a value
shape nobody anticipated renders with `~p` rather than reaching the encoder,
where a raise would kill the session of the caller who asked what is wrong —
usually while it reports on a fault somewhere else. Atoms become binaries; map
KEYS are rendered by the same rule, so a non-atom key cannot escape a
`maps:fold/3` as a `function_clause`; numbers and booleans stay themselves, so
a consumer can still compare them.

A binary that is valid UTF-8 stays itself. Any other binary renders as its
lowercase hexadecimal digits, as a value and as a map key: JSON carries text
only, and the OTP `json` encoder raises on other bytes. The image of such a
binary is therefore not distinguishable from the text of the same digits. A
producer that reports an identifier made of arbitrary bytes renders it itself,
so that the form does not depend on whether the bytes happen to be valid
UTF-8 (`bondy_oplog_sync_scheduler` does for an origin).

A non-empty list of characters renders as a STRING. That ambiguity is inherent
to Erlang and unresolvable in general; this resolves it the way a reader
expects, and a list of small integers that was NOT text is the price. `[]`
stays a list, because it far more often means "no elements" than "empty
string".

Every clause is pinned by `bondy_alarm_api_test` — including the charlist and
empty-list cases, which is why the alarm reading is the one that survived when
this was two copies — and by `bondy_task_api_test`.
""".
-spec encodable(term()) ->
    binary() | number() | boolean() | list() | map().

encodable(V) when is_binary(V) -> text(V);
encodable(V) when is_number(V) -> V;
encodable(V) when is_boolean(V) -> V;
encodable(V) when is_atom(V) -> atom_to_binary(V, utf8);
encodable(V) when is_map(V) ->
    maps:fold(fun(K, X, Acc) -> Acc#{key(K) => encodable(X)} end, #{}, V);
encodable(V) when is_list(V) ->
    case is_string(V) andalso unicode:characters_to_binary(V) of
        B when is_binary(B) -> B;
        _ -> [encodable(E) || E <- V]
    end;
encodable(V) ->
    printed(V).

-doc """
Throws a `bondy_wamp_message:error()`.
""".
-spec validate_call_args(wamp_call(), bondy_context:t(), non_neg_integer()) ->
    Args :: list() | no_return().

validate_call_args(Msg, Ctxt, Min) ->
    validate_call_args(Msg, Ctxt, Min, Min).

-doc """
Throws a `bondy_wamp_message:error()`.
""".
-spec validate_call_args(
    wamp_call(), bondy_context:t(), non_neg_integer(), non_neg_integer()
) -> Args :: list() | no_return().

validate_call_args(Msg, Ctxt, Min, Max) ->
    Len = args_len(args(Msg)),
    do_validate_call_args(Msg, Ctxt, Min, Max, Len, false).

-doc """
Throws a `bondy_wamp_message:error()`.
""".
-spec validate_admin_call_args(
    wamp_call(), bondy_context:t(), non_neg_integer()
) ->
    Args :: list() | no_return().

validate_admin_call_args(Msg, Ctxt, Min) ->
    validate_admin_call_args(Msg, Ctxt, Min, Min).

-doc """
Throws a `bondy_wamp_message:error()`.
""".
-spec validate_admin_call_args(
    wamp_call(), bondy_context:t(), non_neg_integer(), non_neg_integer()
) -> Args :: list() | no_return().

validate_admin_call_args(Msg, Ctxt, Min, Max) ->
    Len = args_len(args(Msg)),
    do_validate_call_args(Msg, Ctxt, Min, Max, Len, true).

-doc """
Returns a CALL RESULT or ERROR based on the first Argument.
""".
maybe_error(ok, M) ->
    bondy_wamp_message:result(bondy_wamp_message:request_id(M), #{});
maybe_error({ok, Val}, M) ->
    bondy_wamp_message:result(bondy_wamp_message:request_id(M), #{}, [Val]);
maybe_error({'EXIT', {Reason, _}}, M) ->
    maybe_error({error, Reason}, M);
maybe_error(#error{} = Error, _) ->
    Error;
maybe_error({error, #error{} = Error}, _) ->
    Error;
maybe_error({error, Reason}, M) ->
    error(Reason, M);
maybe_error(Val, M) ->
    bondy_wamp_message:result(bondy_wamp_message:request_id(M), #{}, [Val]).

error({not_authorized, Reason}, M) when is_binary(Reason) ->
    %% `Reason` is the sentence that says why (`bondy_rbac:authorize/3`,
    %% `bondy_ticket`), so it is the message of the catalogue's
    %% `not_authorized` entry.
    Map = bondy_connect_error:to_map(
        bondy_connect_error:new(not_authorized, #{message => Reason})
    ),

    %% This clause has always put the error map in Args rather than a message,
    %% unlike every other error reply. The shape is kept so existing clients
    %% keep reading Args[0], and the standard payload is added in KWArgs.
    bondy_wamp_message:error_from(
        M,
        #{},
        ?WAMP_NOT_AUTHORIZED,
        [Map],
        Map
    );
error(Reason, #call{} = M) ->
    bondy_wamp_error:to_wamp(Reason, M).

deprecated_procedure_error(#call{procedure_uri = Uri} = M) ->
    do_deprecated_procedure_error(M, Uri);
deprecated_procedure_error(#invocation{details = #{procedure := Uri}} = M) ->
    do_deprecated_procedure_error(M, Uri).

-doc """
The `bondy.error.not_found` reply to a call naming `Value` as a listener when
it is not the name of a listener of this node.
""".
-spec unknown_listener_error(wamp_call(), term()) -> wamp_error().

unknown_listener_error(#call{} = M, Value) ->
    Error = bondy_connect_error:new(not_found, #{
        message => ~"Unknown listener.",
        description => ~"The name is not a listener of this node.",
        details => #{listener => Value}
    }),
    error(Error, M).

-doc """
The `bondy.error.unavailable` reply to a call that left listeners suspended:
each listener in `Failed` holds its settings but could not reopen its
listening socket, and accepts nothing until `bondy.listener.resume`.
""".
-spec suspended_listeners_error(wamp_call(), [{atom(), term()}]) ->
    wamp_error().

suspended_listeners_error(#call{} = M, [_ | _] = Failed) ->
    Names = lists:join(", ", [atom_to_binary(N) || {N, _} <- Failed]),
    Error = bondy_connect_error:new(unavailable, #{
        message => iolist_to_binary([
            "Suspended listeners that could not reopen: ", Names, "."
        ]),
        description =>
            <<
                "Each listener named holds its settings but could not reopen "
                "its listening socket, so it accepts no new connection. "
                "Resolve the reason in details, then call "
                "bondy.listener.resume."
            >>,
        details => #{
            listeners => [
                #{
                    listener => N,
                    reason => bondy_connect_error:format_term(R)
                }
             || {N, R} <- Failed
            ]
        }
    }),
    error(Error, M).

-doc """
Creates a `wamp_error()` based on a `wamp_call()`.
""".
no_such_procedure_error(#call{procedure_uri = Uri} = M) ->
    no_such_procedure_error(Uri, ?CALL, M#call.request_id);
no_such_procedure_error(#invocation{details = #{procedure := Uri}} = M) ->
    no_such_procedure_error(Uri, ?CALL, M#invocation.request_id).

no_such_procedure_error(ProcUri, MType, ReqId) ->
    Error = bondy_connect_error:new(no_such_procedure, #{
        details => #{procedure_uri => ProcUri}
    }),
    bondy_wamp_error:to_wamp(Error, MType, ReqId, #{}).

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% A map key, rendered. Total for the same reason `encodable/1` is, and it has
%% to be: a key that is neither an atom nor a binary raises INSIDE
%% `maps:fold/3`, where no `encodable/1` clause can catch it. `bondy_task_api`
%% shipped this partial and `bondy_task_api_test` was written for that defect.
key(K) when is_atom(K) -> atom_to_binary(K, utf8);
key(K) when is_binary(K) -> text(K);
key(K) -> printed(K).

%% @private
%% A binary as text: itself when it is valid UTF-8, its lowercase hexadecimal
%% digits otherwise.
text(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Bin -> Bin;
        {error, _, _} -> binary:encode_hex(Bin, lowercase);
        {incomplete, _, _} -> binary:encode_hex(Bin, lowercase)
    end.

%% @private
is_string([]) ->
    false;
is_string(L) ->
    lists:all(fun is_char/1, L).

%% @private
is_char(C) when is_integer(C) ->
    C == 9 orelse C == 10 orelse C == 13 orelse
        (C >= 32 andalso C < 16#D800) orelse
        (C > 16#DFFF andalso C < 16#110000);
is_char(_) ->
    false.

%% @private
printed(V) ->
    iolist_to_binary(io_lib:format("~p", [V])).

%% @private
%% One KWArg, read under BOTH spellings.
%%
%% KWArgs arrive from the wire with BINARY keys and from an internal caller
%% with ATOM keys, and a `bondy.*` handler is reached both ways. `dry_run/1`
%% reads its own the same way; this is that rule with the key names as
%% parameters, so the next KWArg does not add a third copy of it.
kwarg(#call{kwargs = KWArgs}, Atom, Bin, Default) when is_map(KWArgs) ->
    maps:get(Atom, KWArgs, maps:get(Bin, KWArgs, Default));
kwarg(#call{}, _, _, Default) ->
    Default.

%% @private
%% Returns a decimal text as its integer, and any other term unchanged. The
%% digit check keeps `binary_to_integer/1` from raising. More than 7 digits
%% can only exceed every page size.
integer_text(<<_, _/binary>> = Text) when byte_size(Text) =< 7 ->
    case
        lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(Text))
    of
        true -> binary_to_integer(Text);
        false -> Text
    end;
integer_text(Term) ->
    Term.

%% @private
%% A resume position cannot be guessed. So a `cursor` that is neither absent
%% nor a binary gets the refusal of a binary that does not decode.
decode_page_cursor(_, undefined) ->
    {ok, undefined};
decode_page_cursor(Fingerprint, Bin) when is_binary(Bin) ->
    bondy_pagination:decode_cursor(Fingerprint, Bin);
decode_page_cursor(_, Term) when not is_binary(Term) ->
    {error, malformed}.

%% @private
%% The arity half of `do_validate_call_args/6`, with neither the realm
%% defaulting nor the realm matching — and comparing `Len` against `Min`
%% directly rather than `Len + 1`, which is where the padding comes from.
exact_args(Msg, Min, Max) ->
    Args = to_list(args(Msg)),
    Len = length(Args),
    Len >= Min orelse
        error(
            arity_error(
                Msg,
                <<"The procedure requires at least ",
                    (integer_to_binary(Min))/binary, " positional arguments.">>,
                #{minimum_arity => Min}
            )
        ),
    Len =< Max orelse
        error(
            arity_error(
                Msg,
                <<"The procedure accepts at most ",
                    (integer_to_binary(Max))/binary, " positional arguments.">>,
                #{maximum_arity => Max}
            )
        ),
    Args.

%% @private
-doc """
Validates that the first argument of the call is a RealmUri, defaulting to
use the session Realm's uri if one is not provided and the procedure takes no
optional argument. It uses the MinArity to determine whether the RealmUri
argument is present or not.
Once the Realm is established it validates it is is equal to the
session's Realm or any other in case the session's realm is the root realm.
""".
-spec do_validate_call_args(
    wamp_call(),
    bondy_context:t(),
    %% `0` is a real value for all three: `bondy.alarm.list` and its siblings
    %% take no arguments, and the `Min == 0` / `Len == 0` clauses below are
    %% what admit a master-realm caller with an empty argument list.
    MinArity :: non_neg_integer(),
    MaxArity :: non_neg_integer(),
    Len :: non_neg_integer(),
    AdminOnly :: boolean()
) -> Args :: list() | no_return().

do_validate_call_args(Msg, _, Min, _, Len, _) when Len + 1 < Min ->
    E = arity_error(
        Msg,
        <<"The procedure requires at least ", (integer_to_binary(Min))/binary,
            " positional arguments.">>,
        #{minimum_arity => Min}
    ),
    error(E);
do_validate_call_args(Msg, _, _, Max, Len, _) when Len > Max ->
    E = arity_error(
        Msg,
        <<"The procedure accepts at most ", (integer_to_binary(Max))/binary,
            " positional arguments.">>,
        #{maximum_arity => Max}
    ),
    error(E);
do_validate_call_args(Msg, _, Min, Max, Len, _) when Min < Max, Len < Min ->
    E = arity_error(
        Msg,
        <<"The procedure requires at least ", (integer_to_binary(Min))/binary,
            " positional arguments, the realm included.">>,
        #{minimum_arity => Min}
    ),
    error(E);
do_validate_call_args(Msg, Ctxt, Min, _, Len, AdminOnly) when Len == 0 ->
    %% We are missing the RealmUri argument, we default to the session's Realm
    case bondy_context:realm_uri(Ctxt) of
        Uri when AdminOnly == false ->
            [Uri];
        ?MASTER_REALM_URI when AdminOnly == true andalso Min == 0 ->
            [];
        ?MASTER_REALM_URI when AdminOnly == true ->
            [?MASTER_REALM_URI];
        _ ->
            error(unauthorized(Msg, Ctxt))
    end;
do_validate_call_args(
    #call{args = [Uri | _]} = Msg, Ctxt, Min, _, Len, AdminOnly
) when
    Len >= Min
->
    %% A call can only proceed if the session's Realm matches the one passed in
    %% the arguments, unless the session's Realm is the Root Realm which allows
    %% operations on other realms
    case bondy_context:realm_uri(Ctxt) of
        Uri when AdminOnly == false ->
            %% Matches arg URI
            to_list(args(Msg));
        ?MASTER_REALM_URI ->
            %% Users logged in root realm can operate on any realm
            to_list(args(Msg));
        _ when AdminOnly ->
            error(unauthorized(Msg, Ctxt));
        _ ->
            error(realm_mismatch(Msg, Ctxt, Uri))
    end;
do_validate_call_args(Msg, Ctxt, Min, _, Len, AdminOnly) when Len + 1 >= Min ->
    %% We are missing the RealmUri argument, we default to the session's Realm
    %% A call can only proceed if the session's Realm matches the one passed in
    %% the arguments, unless the session's Realm is the Root Realm which allows
    %% operations on other realms
    case {AdminOnly, bondy_context:realm_uri(Ctxt)} of
        {false, Uri} ->
            [Uri | to_list(args(Msg))];
        {_, ?MASTER_REALM_URI} ->
            [?MASTER_REALM_URI | to_list(args(Msg))];
        {_, _} ->
            error(unauthorized(Msg, Ctxt))
    end.

%% @private
%% `Budget` is what makes this loop TOTAL for a pager it cannot verify.
%%
%% Measured 2026-09-01: a pager whose keyset filter was broken answered the
%% same page with `has_more => true` forever, and this loop spun the router
%% process until the test run was killed. The loop cannot prove an arbitrary
%% `Fun` terminates, so the alternative to a budget is trusting every future
%% caller to be correct — and the failure mode is a wedged router process, not
%% a wrong answer.
%%
%% Exhausting the budget is an ERROR, never a final result. A truncated page
%% marked `has_more => false` would tell the caller it had seen everything,
%% which is the one thing a bounded enumeration must not do; an error settles
%% the call and says the enumeration did not finish.
stream_pages(_M, _Ctxt, _Fun, _Cursor, 0, _Deadline) ->
    {error, stream_budget_exhausted};
stream_pages(M, Ctxt, Fun, Cursor, Budget, Deadline) ->
    case Fun(Cursor) of
        {ok, #{values := Values, has_more := false} = Page} ->
            send_chunk(M, Ctxt, Values, false, page_extras(Page));
        {ok, #{values := Values, has_more := true, next := Next} = Page} ->
            ok = send_chunk(M, Ctxt, Values, true, page_extras(Page)),
            case expired(Deadline) of
                true ->
                    %% The caller's own bound, and reported the same way the
                    %% chunk budget is: an ERROR, never a final result. The
                    %% chunk just sent said `has_more`, so settling with a
                    %% final one marked `has_more => false` would take it back
                    %% and claim the stream had finished.
                    {error, stream_deadline_exceeded};
                false ->
                    stream_pages(M, Ctxt, Fun, Next, Budget - 1, Deadline)
            end;
        {error, _} = Error ->
            Error
    end.

%% @private
%% Whether a deadline has passed. `budget/2` with a ceiling of one millisecond
%% asks the same question — "is there any time left" — and keeps the clock in
%% one function.
expired(Deadline) ->
    budget(Deadline, 1) == 0.

%% @private
%% `progress => true` on every chunk but the last. The caller is always local
%% for a `bondy.*` procedure — `bondy_dealer:apply_static_callback/3` sends its
%% own reply the same way — so the result goes straight to the caller's ref.
send_chunk(#call{request_id = ReqId}, Ctxt, Values, HasMore, Extras) ->
    Details =
        case HasMore of
            true -> #{progress => true};
            false -> #{}
        end,
    %% `values` and `has_more` are written LAST, so a pager's own keys cannot
    %% displace the two this function is responsible for.
    Payload = Extras#{~"values" => Values, ~"has_more" => HasMore},
    Result = bondy_wamp_message:result(ReqId, Details, [Payload]),
    bondy_router_peer:send(
        bondy_context:realm_uri(Ctxt), bondy_context:ref(Ctxt), Result
    ).

%% @private
%% The procedure is master-only and the session is on another realm.
unauthorized(#call{request_id = ReqId}, Ctxt) ->
    Uri = bondy_context:realm_uri(Ctxt),
    Message = <<
        "You have no authorisation to perform this operation on this realm."
    >>,
    Description = <<
        "The operation is only supported when performed by a session on the "
        "Bondy Master Realm (\"",
        (?MASTER_REALM_URI)/binary,
        "\"). Your session is on realm \"",
        Uri/binary,
        "\"."
    >>,
    Error = bondy_connect_error:new(not_authorized, #{
        message => Message,
        description => Description,
        details => #{
            realm_uri => Uri,
            master_realm_uri => ?MASTER_REALM_URI
        }
    }),
    bondy_wamp_error:to_wamp(Error, ?CALL, ReqId, #{}).

%% @private
%% The realm argument is not the session's realm. `Requested` is the caller's
%% term, shown as an Erlang term so its type is visible (a charlist prints as
%% "...", a binary as <<"...">>) and cut by `chars_limit`, which a depth limit
%% does not do for a charlist.
realm_mismatch(#call{request_id = ReqId}, Ctxt, Requested) ->
    Uri = bondy_context:realm_uri(Ctxt),
    Shown = unicode:characters_to_binary(
        io_lib:format("~0tp", [Requested], [{chars_limit, 100}])
    ),
    Message = <<
        "You have no authorisation to perform this operation on this realm."
    >>,
    Description = <<
        "The operation targets realm ",
        Shown/binary,
        ", which is not your session's realm \"",
        Uri/binary,
        "\". The realm argument must be the binary URI of your session's "
        "realm, unless your session is on the Bondy Master Realm (\"",
        (?MASTER_REALM_URI)/binary,
        "\")."
    >>,
    Error = bondy_connect_error:new(not_authorized, #{
        message => Message,
        description => Description,
        details => #{
            realm_uri => Uri,
            requested_realm_uri => Shown,
            master_realm_uri => ?MASTER_REALM_URI
        }
    }),
    bondy_wamp_error:to_wamp(Error, ?CALL, ReqId, #{}).

%% @private
arity_error(Msg, Description, Details) ->
    Error = bondy_connect_error:new(invalid_argument, #{
        message => ~"Invalid number of positional arguments.",
        description => Description,
        details => Details
    }),
    bondy_wamp_error:to_wamp(
        Error, ?CALL, bondy_wamp_message:request_id(Msg), #{}
    ).

%% @private
bad_dry_run_error(Msg, Value) ->
    Error = bondy_connect_error:new(invalid_argument, #{
        message => ~"Invalid value for `dry_run`.",
        description =>
            <<
                "`dry_run` must be a boolean. The call was neither performed "
                "nor simulated, because either reading would have been a "
                "guess about which one was meant."
            >>,
        details => #{
            value => iolist_to_binary(io_lib:format("~p", [Value]))
        }
    }),
    bondy_wamp_error:to_wamp(
        Error, ?CALL, bondy_wamp_message:request_id(Msg), #{}
    ).

%% @private
args(#call{args = Args}) -> Args.

%% @private
args_len(undefined) -> 0;
args_len(L) when is_list(L) -> length(L).

%% @private
to_list(undefined) -> [];
to_list(L) when is_list(L) -> L.

do_deprecated_procedure_error(M, Uri) ->
    Error = bondy_connect_error:new(deprecated_procedure, #{
        details => #{procedure_uri => Uri}
    }),
    bondy_wamp_error:to_wamp(Error, M).
