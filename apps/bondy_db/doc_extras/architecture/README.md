# Bondy storage — Architecture

These chapters explain how Bondy's storage stack works and why it is built
the way it is. After reading them you can predict what a write costs, which
guarantees a read gets, how replicas converge without a leader, and why the
log stays bounded.

The storage stack is four packages: `bondy_db`, `bondy_oplog`, `bondy_log`
and `bondy_mst`. These chapters describe the stack itself, not the
applications built on it. Bondy Router appears only as the worked example
and as the consumer of the freshness fence.

## What kind of document this is

The chapters are **explanation**: each one builds the mental model of one
part of the stack and gives the reasons for its design. They are not the
contract. The module docs (`-moduledoc` and `-doc`) state the contract of
each module: options, return values, invariants. Where a chapter needs the
detail, it names the module and function.

Three pages serve other purposes:

- [Designing tables on bondy_db](07_designing_tables.md) is guidance for
  application developers: how to choose a CRDT, a database and a topology
  for a table, with the patterns and anti-patterns.
- [Bondy Router tables](bondy_router_tables.md) is reference. It lists
  every table that Bondy Router declares, with its CRDT, database, shard
  key and subscribers.
- The [Glossary](glossary.md) is reference. It defines every storage term
  that the chapters use.

Operator configuration is documented in the configuration guides
(`doc/guides/configuration/database_options.md`), not here. A chapter names
a `bondy.conf` key only where the key explains a mechanism.

## Reading order

Read the chapters in order. Each one assumes the ones before it.

| Order | Chapter | What you will understand |
|---|---|---|
| 1 | [The storage packages](00_overview.md) | The packages, how they layer, and how a write becomes a read. |
| 2 | [bondy_oplog: the write side](01_bondy_oplog.md) | Instances, the WAL, fused mode, leaderless anti-entropy, recovery, back pressure and how the oplog truncates itself. |
| 3 | *bondy_mst: the Merkle Search Tree* | The tree, its page stores, the durable pack store, and how two peers find the pages they disagree on. |
| 4 | [bondy_db: the read side](03_bondy_db.md) | The cache and the projection, the write barrier, the freshness fence, change notification, secondary indexes and topologies. |
| 5 | [The applier](04_applier.md) | The reconciler that ties the WAL, the MST and the projection together, and its commit point. |
| 6 | [The CRDT model](05_crdt_model.md) | The pure operation-based CRDT contract, causal tiers and the native catalogue. |
| 7 | [Causal stability, compaction and bootstrap](06_compaction_and_bootstrap.md) | Why the MST empties, how convergence is judged once it has, how a replica joins by snapshot, and how anti-entropy yields to routing. |
| 8 | [Designing tables on bondy_db](07_designing_tables.md) | How to choose a CRDT, a database and a topology for a table, and how Bondy Router keeps security decisions correct across nodes. |

Two chapters belong to the `bondy_mst` package and are published with its
documentation:

- *bondy_mst: the Merkle Search Tree*
  (`apps/bondy_mst/doc_extras/architecture/02_bondy_mst.md`).
- *Backup and restore* (`apps/bondy_mst/doc_extras/architecture/08_backup_and_restore.md`):
  what `bondy_mst_admin:backup/2`, `verify/1` and `restore/2` cover, and
  what they do not.

### Shorter paths

- **To design tables on `bondy_db`:** read
  [The storage packages](00_overview.md), then
  [The CRDT model](05_crdt_model.md), then
  [Designing tables on bondy_db](07_designing_tables.md). Use
  [Bondy Router tables](bondy_router_tables.md) as worked examples.
- **To find out why a write is not visible:** read
  [The applier](04_applier.md), then the read path in
  [bondy_db: the read side](03_bondy_db.md).
- **To understand why authentication refuses on an isolated node:** read
  [The freshness fence](03_bondy_db.md#the-freshness-fence).

## Conventions

- The [Glossary](glossary.md) holds one meaning for each term. A chapter
  that uses a term in another sense is wrong.
- **`bondy_mst`** (code font) is the library. **MST** is the data structure
  that it implements.
- **Substrate** means the layers below the package under discussion. From
  `bondy_db` it is `bondy_oplog` and what that builds on. From `bondy_oplog`
  it is `bondy_log` and `bondy_mst`.
- A claim about a safety property names its evidence: a test, a Quint model
  under `proofs/quint/`, or a proof. A claim without evidence states an
  intention, not a guarantee.
- Diagrams are mermaid.
