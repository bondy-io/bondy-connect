%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_rate_limiter).
-moduledoc """
Keyed, garbage-collected token-bucket rate limiting over
`bondy_regulator_rate_limit`.

`bondy_regulator_rate_limit` provides a single token bucket with no key and
leaves holding it to the caller — ideal for a long-lived per-connection bucket,
but not for limits keyed on an UNBOUNDED, transient dimension such as a source
IP address (pre-auth connection / auth-attempt throttles). This module adds that
missing layer:

- **get-or-create** — the first `allow/2` for a key and limits mints their
  bucket; subsequent calls reuse it. The hit path is one `ets:lookup/2` plus
  the atomics-based bucket check, so it adds no process hop and no lock on the
  hot path. It writes the row's last-use time (`ets:update_element/3`) only
  when that time is over a second old. The bucket lives only in this module's
  row, so the row's `ets:insert_new/2` alone decides which of the callers
  racing to create it wins; the others draw from the winner's
  (`bondy_rate_limiter_test:concurrent_first_use_charges_every_caller`).
- **limits are part of the identity** — a bucket is identified by the caller's
  key AND the `RateOpts` it was given, so a call with changed limits draws
  from a new, full bucket made from them, and the bucket of the old limits goes
  idle and is swept. A changed limit therefore applies from the next call
  (`bondy_rate_limiter_test:changed_limits_apply_from_the_next_call`). The
  price is one burst of the new capacity per change.
- **GC** — a `gen_server` periodically sweeps buckets idle for longer than a
  TTL, deleting their rows (and with them the only reference to each bucket),
  so keyspace can't grow without bound under a churning-IP flood. The last-use time can lag by up to a second, so the TTL
  (`idle_ttl_ms`, 10 minutes by default) must be well above that.
- **lifetime** — the registry table is borrowed from
  `bondy_connect_table_manager`, not owned by the `gen_server`, so a crash of
  the `gen_server` leaves every bucket as it was
  (`bondy_regulator_SUITE:a_limiter_crash_keeps_the_rate_limits`).

`allow/2` never blocks: an out-of-tokens result is `false`. If the registry
table does not exist when a call looks its bucket up, the call FAILS OPEN
(`true`) rather than wedging the inbound path — availability of the router
outranks the rate limit. Limits that `bondy_regulator_rate_limit:new/2`
rejects raise `badarg` from the first call that uses them, and leave no row
(`bondy_rate_limiter_test:limits_the_bucket_rejects_raise`). The configuration
boundaries refuse such limits with `bondy_regulator_rate_limit:check/1` before
they reach this module.
""".

-behaviour(gen_server).

-define(TAB, ?MODULE).
-define(DEFAULT_TTL_MS, 600000).
-define(DEFAULT_SWEEP_MS, 60000).
-define(TOUCH_MS, 1000).

-record(state, {
    ttl_ms :: pos_integer(),
    sweep_ms :: pos_integer()
}).

%% API
-export([allow/2]).

-ifdef(TEST).
-export([forget/1]).
-endif.

%% gen_server
-export([start_link/0]).
-export([init/1]).
-export([handle_call/3]).
-export([handle_cast/2]).
-export([handle_info/2]).
-export([terminate/2]).
-export([code_change/3]).

%% =============================================================================
%% API
%% =============================================================================

-doc """
Consumes one token from the bucket identified by `Key` and `RateOpts`,
creating the bucket on first use. Returns `true` if allowed,
`false` when the bucket is exhausted. Fails open (`true`) if the registry
table does not exist. Fails with `badarg` on `RateOpts` that
`bondy_regulator_rate_limit:new/2` rejects.
""".
-spec allow(Key :: term(), RateOpts :: bondy_regulator_rate_limit:opts()) ->
    boolean().

allow(Key, RateOpts) when is_map(RateOpts) ->
    Id = {Key, RateOpts},
    try ets:lookup(?TAB, Id) of
        [{Id, Bucket, Last}] ->
            ok = touch(Id, Last),
            bondy_regulator_rate_limit:allow(Bucket);
        [] ->
            allow_new(Id)
    catch
        error:badarg ->
            %% Registry table not started (e.g. app not fully up) — fail open.
            true
    end.

-ifdef(TEST).
%% @private
%% Deletes every bucket of `Key`, whatever its limits, so a test starts from a
%% full bucket. Scans the whole table.
-spec forget(Key :: term()) -> ok.

forget(Key) ->
    MS = [{{{'$1', '_'}, '_', '_'}, [{'=:=', '$1', {const, Key}}], [true]}],
    _ = ets:select_delete(?TAB, MS),
    ok.
-endif.

%% =============================================================================
%% GEN_SERVER CALLBACKS
%% =============================================================================

-spec start_link() -> {ok, pid()} | {error, term()}.

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    %% Public so the hot path reads and writes without a process hop. Borrowed
    %% from the table manager, so a limiter restart keeps every bucket
    %% (`bondy_regulator_SUITE:a_limiter_crash_keeps_the_rate_limits`).
    {ok, ?TAB} = bondy_connect_table_manager:get_or_create(?TAB, [
        named_table,
        public,
        set,
        {read_concurrency, true},
        {write_concurrency, true}
    ]),
    SweepMs = cfg(sweep_interval_ms, ?DEFAULT_SWEEP_MS),
    State = #state{
        ttl_ms = cfg(idle_ttl_ms, ?DEFAULT_TTL_MS),
        sweep_ms = SweepMs
    },
    _ = erlang:send_after(SweepMs, self(), sweep),
    {ok, State}.

handle_call(_Request, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(sweep, #state{ttl_ms = Ttl, sweep_ms = SweepMs} = State) ->
    _ = sweep(Ttl),
    _ = erlang:send_after(SweepMs, self(), sweep),
    {noreply, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% Create the bucket for a new key and limits. A caller that loses the
%% `ets:insert_new/2` race drops its bucket and draws from the winner's. It runs
%% outside `allow/2`'s catch, so the `badarg` of rejected limits reaches the
%% caller.
allow_new({Key, RateOpts} = Id) ->
    {ok, Bucket} = bondy_regulator_rate_limit:new(token_bucket, RateOpts),
    case ets:insert_new(?TAB, {Id, Bucket, now_ms()}) of
        true -> bondy_regulator_rate_limit:allow(Bucket);
        false -> allow(Key, RateOpts)
    end.

%% @private
%% Rewrites the row's last-use time only when it is over `?TOUCH_MS` old. Every
%% caller of a busy key hits the same row, and concurrent writes to one row
%% serialise, while concurrent reads do not. The sweep needs the time only to
%% the precision of the idle TTL, which is far coarser
%% (`bondy_rate_limiter_test:last_use_is_rewritten_at_most_once_a_second`).
touch(Id, Last) ->
    Now = now_ms(),
    case Now - Last >= ?TOUCH_MS of
        true ->
            _ = ets:update_element(?TAB, Id, {3, Now}),
            ok;
        false ->
            ok
    end.

%% @private
sweep(Ttl) ->
    Cutoff = now_ms() - Ttl,
    ets:select_delete(?TAB, [{{'_', '_', '$1'}, [{'<', '$1', Cutoff}], [true]}]).

%% @private
%% Monotonic, so an OS clock step neither sweeps live buckets nor stops the
%% sweep (`bondy_rate_limiter_test:last_use_is_on_the_monotonic_clock`).
now_ms() ->
    erlang:monotonic_time(millisecond).

%% @private
cfg(Key, Default) ->
    application:get_env(bondy_regulator, Key, Default).
