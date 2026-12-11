# Designing tables on bondy_db

> Audience: anyone designing a schema on top of `bondy_db`.
> Time to read: ~15 min.

This chapter turns a piece of state you want to replicate into a
`bondy_db` table. By the end you can map a domain onto a small set of
tables, with a CRDT per table and a topology per database. The earlier
chapters describe the substrate from the inside; this one works from your
side of the API. The examples come from Bondy Router, whose tables are
listed in [Bondy Router tables](bondy_router_tables.md).

## The model in one picture

```mermaid
flowchart TB
    DB["DB · bondy_db:open/2<br/>name, topology, defaults"]
    TBL["Table · bondy_db:open_table/3<br/>EntityType, fold_module / crdt_module"]
    SH["Shard · bondy_db:shard_for/3<br/>chosen by the partition strategy"]
    INST["Oplog instance<br/>WAL + MST + applier + projection"]
    CELL["Cell · (Realm, Key)<br/>CRDT state + HLC"]

    DB --> TBL --> SH --> INST --> CELL
```

A table is a namespace of cells. A cell is addressed by `(Realm, Key)`,
both binaries. `bondy_db:shard_for/3` maps the cell to one of the
database's shards, and each shard is served by an oplog instance. On
`bondy_db_topology_shared_shards` and `bondy_db_topology_memory` every
table on a shard shares that shard's instance; the other topologies start
one instance per table and shard.

Two API surfaces sit above this:

- **`bondy_db`** is the consumer facade. You open a database with
  `open/2` and a table with `open_table/3`. You then write with
  `apply/4`, `apply_batch/4`, `map_update/4` or `counter_inc/4`, read with
  `read/3`, and enumerate with `list/2`, `range/5`, `range_all/5` or
  `fold/6`. Every call takes the table handle that `open_table/3`
  returns. `bondy_db:ensure_fresh/2` is the freshness fence over table
  handles.
- **`bondy_oplog_core`** is the substrate read and notification layer
  ([bondy_db: the read side](03_bondy_db.md)). It addresses cells by namespace, index,
  bucket and storage key. You meet it for change notification
  (`subscribe/2`) and for fenced multi-cell reads (`read_batch/2`).

The rule this chapter keeps returning to:

> **The CRDT attaches to the table.** Two pieces of data that need
> different merge semantics belong in two tables.

## Choosing a CRDT

`bondy_db` ships a catalogue of native operation-based CRDTs. The
decision tree in
[Choosing a CRDT for a table](05_crdt_model.md#choosing-a-crdt-for-a-table)
picks one from what the data looks like: whether it counts, whether it
only grows, whether it is a set, a map or a fixed record, and whether
concurrent writes have to stay visible.

[The CRDT model](05_crdt_model.md) describes each type in the catalogue.

A table names its CRDT in one of two ways:

- **`fold_module`** takes a short label. `bondy_oplog_cell_kernel`
  resolves these labels: `lww_register`, `g_counter`, `pn_counter`,
  `g_set`, `max_register`, `min_register`, `two_p_set`, `aw_set`,
  `rw_set`, `ew_flag` and `dw_flag`. `open_table/3` returns
  `{error, {missing_required_opt, fold_module}}` when neither the table
  nor the database supplies a `fold_module`.
- **`crdt_module`** takes the full module name, for example
  `bondy_oplog_crdt_aw_map`, and overrides the CRDT that `fold_module`
  selects. The types without a short label (`aw_map`, `mv_register`,
  `rw_map`, `bondy_oplog_crdt_struct`,
  `bondy_oplog_crdt_owned_reading`) are always named this way.

A few practical notes:

- **`lww_register` covers the common case.** If your code
  reads, modifies and writes the whole record, `lww_register` matches
  that shape. Its operations are `{set, Value}` and `clear`. Do not reach
  for `aw_map` until concurrent per-key edits are an actual problem.
- **Conflict-surfacing is for invariants, not for performance.**
  Where two concurrent writes mean someone broke a rule, `mv_register`
  keeps both: a read returns the list of siblings, and your code decides
  what to do. Two events with the same event key but different contents
  are a different matter. The MST merger raises
  `{divergent_value, Key, V1, V2}` for them (`bondy_oplog_instance`), because
  event keys are meant to be unique.
- **Sets and maps with removal belong in their own table.** A set kept
  inside an `lww_register` record is the "members-in-record"
  anti-pattern: a whole-record write from one node replaces the members
  another node added.
- **`mv_register` is for when losing a concurrent write is worse than
  seeing two.** It is tier_2, so each cell carries a causal context.
- **Quantity CRDTs are for quantities, not records.** `pn_counter`,
  `g_counter`, `max_register`, `min_register` and `g_set` each model one
  value per cell. Use a separate cell key per quantity.
- **Counters use `bondy_db:counter_inc/4`.** It calls `apply/4` with an
  `{inc, Delta}` operation, and a negative `Delta` decrements.
  `bondy_oplog_crdt_pn_counter` ignores an event whose per-origin
  sequence number it has already seen, so substrate redelivery does not
  count twice. A retry by your code after `{error, timeout}` is a new
  event, and it counts again if the first one was durable.

### Using a counter

Bondy does not ship a counter table. The quantity CRDTs are domain-neutral
and available to any consumer:

```erlang
{ok, Counters} = bondy_db:open_table(Main, app_counters, #{
    fold_module => pn_counter
}),

ok = bondy_db:counter_inc(Counters, ~"com.example", ~"page:home", 1),
ok = bondy_db:counter_inc(Counters, ~"com.example", ~"page:home", 1),
ok = bondy_db:counter_inc(Counters, ~"com.example", ~"page:home", -1),

{ok, {1, _Hlc}} = bondy_db:read(Counters, ~"com.example", ~"page:home").
```

`counter_inc/4` returns after the projection write commits, so the read
on the same node sees all three increments.

When the shape fits:

- **Quantities that add up across replicas**: page views, click counts,
  retry counts. Every contribution is summed and the order does not
  matter.
- **Redelivery is absorbed.** `bondy_oplog_crdt_pn_counter` keeps, per
  origin, a positive sum, a negative sum and the highest sequence number
  applied. An event at or below that number changes nothing, so WAL
  replay and anti-entropy re-shipping do not count twice. Your own
  retries are not covered (see the notes above).
- **Negative deltas decrement.** The converged value is the sum over
  origins of positive minus negative.

When *not* to use it:

- **You need an upper bound.** `pn_counter` cannot express "stop at
  100", or at zero; that needs coordination above the CRDT.
- **You need to know who contributed what.** The state keeps one sum per
  origin, not individual increments. For provenance, use a `g_set` of
  audit records.
- **You are counting unique members.** That is set cardinality. Use
  `g_set` (or `aw_set` if removals are needed) and read the set size.

#### Adjacent shapes

- **`max_register` / `min_register`** keep the largest or smallest integer
  any replica has written (operation `{set, N}`). Use `max_register` for
  high-water marks and `min_register` for "earliest deadline" across
  competing writers. The value never moves the other way.
- **`g_set`** is a grow-only set of binaries (operation `{add, Elem}`).
  It suits append-only catalogues and "members ever seen". If membership
  has to retract, use `aw_set` or a cell-per-fact `ew_flag` table.

## Choosing a topology, a partition strategy and a shard count

The topology decides where a database keeps its projection and how
realms are separated. The partition strategy decides which shard a cell
routes to.

```mermaid
flowchart LR
    TOPO["bondy_db topology<br/>(per DB)"]
    SHARED["shared_shards<br/>N Bookies shared by every table"]
    MEM["memory<br/>ETS projection, no disk"]
    PERE["per_entity<br/>one Bookie per (EntityType, Shard)"]
    SINGLE["single_bookie<br/>one Bookie for the whole DB"]

    PART["partition_strategy<br/>(per table; DB options give the default)"]
    AGG["aggregate<br/>hash(Realm, aggregate root)"]
    REALM["realm<br/>hash(realm prefix)"]
    ENT["entity<br/>hash(Bucket, storage key)"]

    TOPO --> SHARED
    TOPO --> MEM
    TOPO --> PERE
    TOPO --> SINGLE
    PART --> AGG
    PART --> REALM
    PART --> ENT
```

For app developers the recommendation is short:

- **Use `bondy_db_topology_shared_shards` for durable state.** The
  topology starts one Bookie per shard and every table shares them, so
  the footprint does not grow with the number of tables. Bondy's `main`
  database uses it. The facade folds the realm into the storage key
  (`<<Realm/binary, 0, Key/binary>>`, see
  [bondy_db: the read side](03_bondy_db.md#realm-folding)), so tenants share shards
  without colliding.
- **Use `bondy_db_topology_memory` for ephemeral state.** Bondy's
  `registry` database uses it: the projection is in ETS and nothing is
  written to disk ([bondy_db: the read side](03_bondy_db.md#projection-backend-durable-or-ephemeral)).
- **`bondy_db_topology_per_entity` gives each table its own Bookies**, one
  per `(EntityType, Shard)`, with the realm as the bucket. Bondy does not
  use it.
- **`bondy_db_topology_single_bookie` is for tests and very small
  deployments.** Every write in the database goes through one Bookie.

The partition strategy (`partition_strategy`) is a table option, and the
database options supply the default for every table (`entity` when neither
sets it). Bondy sets it once for the `main` database from
`db.main.partition_strategy`, whose default is `aggregate`:

- `aggregate` routes on `{Realm, AggregateRoot}`. The table option
  `aggregate_root` picks the root from the key: `identity` (the whole
  key, the default), `leading_col` (the first column of a composite key)
  or `second_col` (the second column). This co-locates a subject's
  record with the facts keyed by that subject.
- `realm` routes on the realm, or on its first `realm_prefix_depth`
  dotted components. A single realm then lands on one shard.
- `entity` routes on the bucket and storage key. `aggregate_root` has no
  effect under it.

**`shard_count` is effectively a per-database choice.** On
`shared_shards` the first table fixes the count, and a later table that
asks for a different one gets `{error, {shard_count_mismatch, _}}`. The
other topologies accept a per-table `shard_count`. Bondy sizes `main`
with `db.main.shard_count` and `registry` with `db.registry.shard_count`;
both default to 16.

Each oplog instance runs its own anti-entropy sessions, so more shards
means more sessions. On a node where shards do not back the
authentication fence, the cap `db.oplog.aae.max_concurrency` (default 3)
bounds how many live sessions run at once, so extra shards take turns. On
a Bondy node every shard backs the fence, so live sessions are not capped:
each shard syncs every tick, and `max_concurrency` only sets the page
batch of each round (`db.oplog.aae.max_pages_in_flight ÷ max_concurrency`).
Bootstraps have their own budget, `db.oplog.aae.bootstrap.max_concurrency`
([Keeping anti-entropy subordinate to routing](06_compaction_and_bootstrap.md#keeping-anti-entropy-subordinate-to-routing)).

Start small. A durable database freezes its shard count, partition
strategy, realm prefix depth and each table's `aggregate_root` in its
topology manifest
([The topology manifest](03_bondy_db.md#the-topology-manifest)).
Changing them on a database that holds data needs a re-key: export, wipe
and import.

## Keeping security decisions correct across nodes

A security decision has to stay correct across nodes without waiting for
consensus. Bondy Router's security tables
([Identity and access](bondy_router_tables.md#identity-and-access)) show
how to get there with two substrate facilities: the
[freshness fence](03_bondy_db.md#the-freshness-fence) and
[change notification](03_bondy_db.md#change-notification). Bondy combines
three measures: **fence the read, version the token, react to the
merge.**

**Fence the read.** Before authentication, `bondy_auth` first reads the
listener's `auth_fence` setting; a listener set to `off` is not fenced.
On a fenced listener, when `db.oplog.aae` is on, `bondy_auth` calls
`bondy_db:ensure_fresh/2` with the `security_users`,
`security_user_grants` and `security_group_grants` tables and the bound
`db.oplog.aae.fence.max_lag` (default `60s`). It then applies the node's
isolation policy, `db.oplog.aae.fence.on_isolation`. Under the default,
`refuse`, a primary shard that has not completed an anti-entropy round
within the bound makes authentication fail with
`temporarily_unavailable`. The check reads one atomic counter per primary
shard. [How Bondy Router uses the fence](03_bondy_db.md#how-bondy-router-uses-the-fence)
gives the full rule.

**Version the token.** A user's `token_version` is the HLC of the user's
cell (`bondy_rbac_user:token_version/2`). Every write to the user cell
advances it, including a membership change. A token carries the version
it was issued under, and authentication refuses a token whose version is
older than the cell's. Grant and source changes do not touch the user
cell; the freshness fence bounds their staleness instead.

**React to the merge.** Some changes cannot wait for the next
authentication. The security and realm tables feed merge events to one
node-local subscriber, `bondy_aae_reactor`. Other publishing tables have
their own subscribers: `api_gateway` feeds the HTTP gateway, and
`bondy_interface` and `mcp_gateway` feed the MCP manifest cache.
`bondy_aae_reactor` acts only on the merge tag: a node's own writes already
ran the same side effects at the write site.

| A peer… | Table | This node… |
|---|---|---|
| deletes a user | `security_users` | **closes** that user's sessions (`bondy.user.deleted`) |
| changes a user's credentials | `security_users` | **closes** that user's sessions (`bondy.user.credentials_changed`) |
| deletes a realm | `bondy_realm` | runs `bondy_realm:teardown/1`, which **closes** the realm's sessions |
| grants or revokes a permission | `security_*_grants` | **invalidates** the realm's cached authorization contexts and raises the conflict alarm |
| changes a membership | `security_group_members` | **invalidates** the realm's cached authorization contexts |
| changes a group's parents | `security_groups` | **invalidates** cached authorization contexts |
| changes a source | `security_sources` | raises the conflict alarm only |

The split follows authentication versus authorization. An
authentication-level change (a delete or a credential change) closes the
session. An authorization change invalidates the session's cached
context, the session stays open, and its next authorization reads the
current grants.

## Patterns

- **New table when the CRDT differs.** Do not merge two tables that need
  different merge semantics. A table costs little; a wrong CRDT causes
  silent data loss.
- **Relations as cell-per-fact tables.** When the data shape is "X has
  many Y", store each `(X, Y)` fact as its own cell (an `ew_flag` as in
  `security_group_members`, or an `aw_set`) rather than a list inside X's
  record. A list inside a record forces a read-modify-write, and its `lww`
  merge drops concurrent additions. When the relation has to answer in
  both directions, write each fact under two keys, a forward band and a
  reverse band, so each direction is a range scan of one shard
  ([Groups and group memberships](bondy_router_tables.md#groups-and-group-memberships)).
- **Expiry lives in the value.** Store the deadline in the cell value and
  treat an expired value as absent on read. Count caps also stay in
  application code.
- **Read-your-writes on the same node.** `bondy_db:apply/4` returns after
  this event's projection write commits, so a following
  `bondy_db:read/3` on the same node sees it
  ([bondy_db: the read side](03_bondy_db.md#read-your-writes-and-the-write-barrier)).
- **Cross-node freshness needs `ensure_fresh/2`.** Call
  `bondy_db:ensure_fresh(Tables, MaxLagMs)` before a read whose staleness
  must be bounded. It returns `ok` or `{stale, Namespaces}`. A shard is
  fresh within `MaxLagMs` of its last completed anti-entropy round. A
  local commit does not refresh it, so with anti-entropy off every primary
  shard reads as stale. Gate the call on `db.oplog.aae`, as `bondy_auth` does.
- **`bondy_oplog_core:read_batch/2` for an explicitly fenced multi-cell
  read.** It reads several cells as of one HLC fence, with optional
  freshness and skew checks. It takes `{Namespace, Index, Bucket, Key}`
  tuples, so the caller supplies storage keys, not `(Realm, Key)`. The
  authentication path does not use it.

## Anti-patterns

- **`aw_map` for whole-record-update workloads.** Each cell pays for a
  tier_2 causal context. If your application already reads, modifies and
  writes the whole record, you pay the cost without the benefit. Start
  with `lww_register`.
- **Over-sharding.** Each oplog instance runs its own anti-entropy
  sessions, and on `shared_shards` the shard count is fixed when the
  first table opens. Start small.
- **Eager cluster-wide TTL sweepers.** A background job on every node
  that deletes expired entries generates delete traffic for cells every
  replica can already judge as expired. Put the deadline in the value,
  treat expired as absent on read, and sweep from one writer, as
  `bondy_oauth_token:cleanup/0` does per owned realm.
- **Splitting tables that share CRDT and lifecycle.** Two tables that are
  always written together with the same CRDT can usually be one table
  with a composite key (`bondy_oplog_index_key:encode_tuple/1`).
- **Conflating realms with shards.** Realms are an application concept.
  Depending on the topology, the realm is folded into the storage key or
  used as the bucket (`Topology:bucket_for/3`). Under the default
  `aggregate` strategy one realm spreads across every shard. Physical
  isolation per table is a topology question, not a schema question.
- **Records inside a quantity CRDT.** `pn_counter`, `max_register`,
  `min_register` and `g_set` each model one value per cell. An
  `{inc, Delta}` operation carries an integer; there is nowhere to put
  metadata. If the data has shape, it belongs in an `lww_register`, an
  `aw_map`, or its own table.
- **Counters used for set cardinality.** Two origins that each add `1`
  for the same logical member sum to `2`. Per-origin deduplication
  removes duplicate events, not duplicate members. Use a set and read its
  size.

## Pointers

- [bondy_db: the read side](03_bondy_db.md): the freshness fence,
  `read_batch/2`, change notification, secondary indexes.
- [The CRDT model](05_crdt_model.md): the CRDT contract, the full native
  catalogue and the tier model.
- [Causal stability, compaction and bootstrap](06_compaction_and_bootstrap.md): what happens to your
  events once peers have them.
- `bondy_db`: the consumer facade (`open/2`, `open_table/3`, `apply/4`,
  `apply_batch/4`, `map_update/4`, `counter_inc/4`, `read/3`, `list/2`,
  `range/5`, `fold/6`, `ensure_fresh/2`, `shard_for/3`).
- `bondy_oplog_core`: substrate primitives (`read/3`, `read_batch/2`,
  `range/4`, `ensure_fresh/2`, `subscribe/2`).
- `bondy_oplog_config` (in `bondy_oplog`): the layer-wide tuning surface
  (sync and GC intervals, the live-sync throttle, the anti-entropy caps,
  the bootstrap budgets), separate from the per-table options of
  `open_table/3`. The fence isolation policy belongs to `bondy_auth`.
- [Bondy Router tables](bondy_router_tables.md): every table Bondy Router
  declares, with its CRDT, database, shard key and subscribers.
- `bondy_aae_reactor` (in `bondy_router`): the subscriber that turns
  merge events into session closes, authorization invalidation and the
  conflict alarm.
- `bondy_db_topology_shared_shards`, `bondy_db_topology_per_entity`,
  `bondy_db_topology_single_bookie` (durable, sharing
  `bondy_db_topology_leveled_common`) and `bondy_db_topology_memory`
  (ephemeral): the topologies.
