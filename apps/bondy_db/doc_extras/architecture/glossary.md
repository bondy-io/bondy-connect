# Glossary

This glossary defines the terms that the storage architecture chapters use.
Each term has one meaning in every chapter. Where two terms are easy to
confuse, the entry says how they differ. The chapters define each term in
context; this page collects the definitions for lookup.

## Packages and processes

**`bondy_db`** — The facade package. Applications open databases and tables,
write and read through it.

**`bondy_oplog`** — The write-side package. It appends events durably,
replicates them to peers and recovers them after a crash.

**`bondy_oplog_core`** — The read and notification layer inside the
`bondy_oplog` application. `bondy_db` reads through it. It addresses cells by
namespace, index, bucket and storage key.

**`bondy_log`** — The segmented log core that the WAL of an instance is built
on.

**`bondy_mst`** — The Merkle Search Tree library. *Not to be confused with*
**MST**, the data structure that the library implements.

**Storage stack** — `bondy_db`, `bondy_oplog`, `bondy_log` and `bondy_mst`
together.

**Instance** — The process group that serves one shard: an oplog instance
with its WAL, its MST, its overlay and, unless it is fused, its applier. On
the `shared_shards` and `memory` topologies all tables on a shard share one
instance. The other topologies start one instance per table and shard.
*Not to be confused with* **shard**, which is the partition of keys that
the instance serves.

**Applier** — The `bondy_oplog_applier` gen_server of a non-fused instance.
It drains the WAL, verifies local events again, writes the projection, asks
the instance to install the events in the MST, and persists the consumer
offset.

**Fused mode** — The mode of an ephemeral instance in which the instance
runs the applier's stages itself and has no applier process.

**Sync session** — A short-lived `bondy_oplog_sync_session` process that
synchronises one instance with one peer.

**Sync scheduler** — The node-wide `bondy_oplog_sync_scheduler` process.
Each tick, it starts the sync sessions and the bootstraps of every instance.

## Data model

**Database** — A set of tables that share a topology and defaults, opened
with `bondy_db:open/2`. Bondy Router opens two: `main` and `registry`.

**Table** — A namespace of cells with one CRDT module, opened with
`bondy_db:open_table/3`.

**Namespace** — The name under which `bondy_oplog_core` registers the shards
of a table. `bondy_oplog_core:subscribe/2` and the freshness fence take
namespaces.

**Cell** — The unit of materialised state. A cell is addressed by
`(Realm, Key)` within a table and holds the CRDT state and the HLC of the
latest event applied to it.

**Shard** — One partition of the keys of a database. `bondy_db:shard_for/3`
maps a cell to its shard.

**Topology** — The `bondy_db_topology_*` module that decides how the tables
of a database map onto shards and instances.

**Realm folding** — The rule of the `shared_shards` and `memory` topologies
that prefixes the storage key with the realm (`<<Realm, 0, Key>>`).

**Topology manifest** — The on-disk record of the keying configuration of a
durable database. A later open compares the running configuration against
it.

**CRDT module** — The module that implements the `bondy_oplog_crdt`
behaviour for a table. It defines what an operation means for a cell.

**Causal tier** — The causal metadata that a CRDT module declares. A
`tier_0` type orders by the HLC alone. A `tier_2` type also carries a
causal context.

**Causal context** — The per-cell metadata that a `tier_2` CRDT carries to
detect concurrent writes.

## Events and logs

**Event** — The unit that the oplog appends and replicates: an event key, an
operation, optional metadata and a signature.

**Event key** — The `#bondy_oplog_event_key{hlc, origin, seq}` record that
identifies an event. It is the sort key of the MST.

**HLC** — A 64-bit Hybrid Logical Clock value. Each instance keeps its own
clock, and the clock never runs backwards.

**Origin** — An opaque binary that identifies the replica that created an
event.

**Seq** — A per-origin counter. It increases with every event of that origin
and is never reused.

**WAL** — The append-only, segmented write-ahead log of an instance. An
append is durable once the WAL holds it.

**Overlay** — The ETS table of an instance that holds each local event
between its WAL append and its MST install.

**Projection** — The store of materialised cells: leveled for a durable
table, ETS for an ephemeral one. *Not to be confused with* the **cache**.

**Cache** — The ETS cache of decoded `{Value, Hlc}` pairs in front of the
projection. A projection write deletes the cache entry of the cell.

**Durable**, **ephemeral** — The two projection backends. A durable table
keeps its cells in leveled on disk. An ephemeral table keeps them in ETS
and recovers them from peers.

## Replication

**MST** — Merkle Search Tree: the content-addressed tree of events that peers
compare to find the events one of them lacks. It is not a key/value store.

**Anti-entropy** — The pull-only exchange by which a node compares MST roots
with a peer and pulls the pages it lacks.

**Round** — One bounded batch of page pulls within a sync session. A
completed round with a peer stamps the freshness of the shards that the
instance backs.

**Bootstrap** — The transfer by which a replica takes a peer's state as a
paginated stream of cells, instead of replaying history. Also called a
catalogue bootstrap or a snapshot transfer.

**`pre_bootstrap`**, **`live`** — The two lifecycle values of an instance.
In `pre_bootstrap`, the WAL accepts writes but the applier does not drain
them; a persistent instance starts in this state and waits for its first
bootstrap. In `live`, the applier drains normally. An ephemeral instance
starts `live`.

**Merge event** — The notification that a table opened with
`publish => true` emits when an event from a peer changes a cell. It carries
the value before the merge.

**Bootstrap event** — The notification that a bootstrap install replaced the
projection of a bucket. The install publishes one per published table.

## Convergence and compaction

**Applied frontier** — A per-instance version vector, `#{Origin => max Seq}`,
over the applied events. Peers compare applied frontiers to decide whether
they hold the same data. Compaction does not change it.

**Durable frontier** — The part of the applied frontier that a member has
made durable in its compaction checkpoint.

**Witness** — The durable frontier of a member as compaction reads it.

**Stability frontier** — The largest event key such that every witness
confirms every key up to it.

**Compaction** — The cycle that removes the stable prefix of events from the
MST, writes the compaction checkpoint and then advances the WAL watermark.

**Compaction checkpoint** — The per-instance record of the watermark and the
applied frontier. It is a file on a durable instance and an ETS table
otherwise.

**Watermark** — The event key up to which an instance has truncated its MST.

**Watermark door** — The check on an event that a peer ships at or below
the watermark. The door drops the event only when this replica already
folded it. Otherwise the instance folds it or holds it for the applier's
replay.

## Read guarantees

**Write barrier** — The rule that `bondy_db:apply/4` returns after the
projection holds the write. It gives read-your-writes on the writing node.
*Not to be confused with* the **freshness fence**, which bounds staleness
across nodes.

**Freshness fence** — The predicate `bondy_db:ensure_fresh/2`. It refuses
when a primary shard of a table has not completed a round with a peer within
a given bound.

**Fence-backer** — An instance that carries freshness targets. The sync
scheduler exempts it from the live-sync regulators. On a Bondy node every
instance is a fence-backer.

**Isolation policy** — The Bondy Router setting
`db.oplog.aae.fence.on_isolation` (`refuse`, `proceed` or `quorum`), which
decides whether an isolated node authenticates. The storage layer holds no
isolation policy.

**Commit point** — The applier's write of the consumer offset. It never
passes an event that the durable MST root lacks.
