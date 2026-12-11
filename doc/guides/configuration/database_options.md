# Database configuration reference

The configuration surface of `bondy_db`: how the two databases are sharded,
how the durable write-ahead log reaches the disk, how anti-entropy (AAE)
replicates, the authentication freshness fence that AAE feeds, and the
thresholds of the storage alarms. Each option is listed with its `bondy.conf`
key, the application-environment key it maps to, its type and its default.
Values are read at node start.

`bondy_db` has two databases. `main` is durable and lives under
`platform_data_dir`. `registry` is ephemeral: it is held in memory and rebuilt
from peers after a restart.

> **Related:** [Reclamation configuration reference](reclamation_options.md) ·
> [Clustering](clustering.md) ·
> [Storage topology](../architecture/db_topology.md)

## Sharding and topology

### `db.main.shard_count` (`bondy_db.databases`)

Integer, default `16`.

The number of shards of the `main` database. The value is recorded in the
on-disk topology manifest at first provision; see
`db.main.on_topology_mismatch` for what a later change does.

### `db.main.partition_strategy` (`bondy_db.databases`)

`aggregate | realm | entity`, default `aggregate`.

How a `(realm, key)` write maps to a `main` shard, which also sets which
records are written in one atomic batch. `aggregate` places a subject's
records on one shard and spreads subjects over every shard. `realm` places a
whole realm, or realm prefix, on one shard. `entity` hashes each record on its
own. Recorded in the manifest. The strategies are compared in
[Storage topology](../architecture/db_topology.md).

### `db.main.realm_prefix_depth` (`bondy_db.databases`)

Integer, default `1`.

Used only with `db.main.partition_strategy = realm`: the number of leading
dot-separated realm URI components that share a shard. Recorded in the
manifest.

### `db.main.on_topology_mismatch` (`bondy_db.databases`)

`warn | stop`, default `warn`.

What a node does when the configured topology differs from the manifest on
disk. The check compares, among other values, the partition strategy, shard
count, realm prefix depth, the per-table attributes, and one sample output of
the runtime's placement hash function. A runtime whose hash function places
keys differently is therefore reported as a mismatch too
(`bondy_db_manifest_test`: `hash_probe_divergence_detected`).

- `warn` logs the diverging keys and boots on the **on-disk** topology. The
  configuration you changed is not in effect
  (`bondy_db_manifest_test`: `warn_mismatch_returns_on_disk_effective`).
- `stop` logs the diverging keys at error level, and the node does not
  start.

Changing the topology of a populated node means export, empty the data
directory, and import. This option itself is not recorded in the manifest and
can be changed at any time.

### `db.registry.shard_count` (`bondy_db.databases`)

Integer, default `16`.

The number of shards of the `registry` database. `registry` has no manifest;
the value applies at each start.

## Registry history retention

Registry history is bounded by compaction, which waits for every cluster
member (see [Convergence](../database/convergence.md#the-compaction-witness-rule-and-the-truncation-cap)).
While a member is down and has not been removed from the cluster, compaction
truncates nothing and the history of every `registry` shard grows in memory.
The two retention options are the only bound on that growth. Both are off by
default.

A retention bound truncates history that peers may not have received. A peer
that lags past the truncation point recovers through a catalogue
[re-bootstrap](../database/convergence.md#re-bootstrap), which transfers the
whole shard.

Retention applies only to `registry`. `main` history is never
retention-bounded.

### `db.registry.retention.max_age_ms` (`bondy_db.databases`)

Integer (milliseconds), default `0` (off).

When compaction truncates nothing, truncate the events older than this age
(`bondy_oplog_compaction_fused_test`: `retention_age_breach_truncates`).

### `db.registry.retention.max_events` (`bondy_db.databases`)

Integer, default `0` (off).

When compaction truncates nothing and a shard holds more than this many
events, truncate its whole applied history
(`bondy_oplog_compaction_fused_test`: `retention_size_breach_truncates`).
Checked on each compaction tick, independently of
`db.registry.retention.max_age_ms`.

## Write-ahead log

These options apply to the durable WAL of every `main` shard. The `registry`
WAL is in memory and does not use them.

### `db.oplog.wal.fsync_mode` (`bondy_oplog.wal_fsync_mode`)

`per_write | batched`, default `per_write`.

- `per_write` syncs every append before the append returns.
- `batched` returns from an append **before** the frame is synced. The frame
  is synced when the unsynced bytes reach `db.oplog.wal.batched_fsync_bytes`, or
  `db.oplog.wal.batched_fsync_interval` after the first unsynced append, whichever
  comes first. A power loss or operating-system crash in that window can
  lose the unsynced appends.

### `db.oplog.wal.batched_fsync_interval` (`bondy_oplog.wal_batched_fsync_interval_ms`)

Duration, default `50ms`. Used only with `batched`.

The longest time an appended frame stays unsynced.

### `db.oplog.wal.batched_fsync_bytes` (`bondy_oplog.wal_batched_fsync_bytes`)

Byte size, default `1MB`. Used only with `batched`.

The unsynced bytes at which the writer syncs.

### `db.oplog.wal.max_segment_bytes` (`bondy_oplog.wal_max_segment_bytes`)

Byte size, default `64MB`.

The writer starts a new segment when the next frame would take the current
one past this size. A frame larger than the limit is written whole, so a
segment can exceed it.

## Pack sealing

A durable shard's Merkle search tree accumulates pages in `incoming.pack` and
periodically rewrites them into a sealed pack.

### `db.oplog.pack.seal_mode` (`bondy_oplog.pack_seal_mode`)

`async | sync`, default `async`.

`async` rewrites the pack in a separate process, off the apply path. `sync`
rewrites it inline when a page write crosses the threshold, so that write
waits for the rewrite.

### `db.oplog.pack.auto_seal_bytes` (`bondy_oplog.pack_auto_seal_bytes`)

Byte size, default `2MB`.

The size of `incoming.pack` at which it is sealed.

## Pack collection

A write never changes a sealed page. A **pack collection** rewrites a shard's
sealed packs into one, keeping only the pages that the current root or a
pinned sync root reaches, then deletes the packs it replaced. Each shard checks
on its compaction tick whether a collection is due. The first tick after a
start only records the clock and the sealed record count. Each key below
applies to every durable shard on the node and can be changed at runtime.

### `db.oplog.pack.gc.interval` (`bondy_oplog.durable_gc_interval_ms`)

Duration, default `1h`. Must be greater than zero.

The time trigger: the longest time between two collections of a shard.

### `db.oplog.pack.gc.growth_factor` (`bondy_oplog.durable_gc_growth_factor`)

Integer, default `2`. Must be at least `2`.

The volume trigger: a collection is due once the sealed packs hold this many
times the page records the last collection left. With `1`, the count a
collection leaves would make the next one due at once.

### `db.oplog.pack.gc.min_records` (`bondy_oplog.durable_gc_min_records`)

Integer, default `10000`. Must be at least `1`.

The smallest base the volume trigger multiplies, so a shard with few sealed
records does not collect on every small burst of writes.

## Anti-entropy

### `db.oplog.aae` (`bondy_oplog.aae_enabled`)

`on | off`, default `on`.

Whether shards replicate through anti-entropy. With `on` and
`cluster.enabled = on`, the sync scheduler takes its peers from the cluster
membership. With `off`, or with clustering disabled, no peer is wired and no
sync session runs.

### `db.oplog.aae.interval` (`bondy_oplog.sync_interval_ms`)

Duration, default `500ms`.

The interval between sync scheduler ticks. Each tick picks peers and starts
sync sessions.

### `db.oplog.aae.fanout` (`bondy_oplog.aae_fanout`)

Integer, default `3`.

The number of peers sampled from the cluster membership for a tick.

### `db.oplog.aae.live_sync` (`bondy_oplog.live_sync_adaptive`)

`on | off`, default `on`.

With `on`, a shard whose local tree has stopped changing syncs less often,
doubling its interval up to `db.oplog.aae.live_sync.max`, and returns to every tick
when its tree changes. With `off`, every shard syncs on every tick. Shards
that back the authentication fence always sync on every tick.

Known limitation: every shard that a Bondy node starts backs the authentication fence,
so on a Bondy node this option has no effect.

### `db.oplog.aae.live_sync.max` (`bondy_oplog.live_sync_max_ms`)

Duration, default `5s`.

The longest interval between syncs of a quiet shard under `db.oplog.aae.live_sync`.
Replication is pull-only, so this is also how long a write can take to reach
a quiet shard's peers.

Known limitation: a Bondy node does not apply this interval. See
`db.oplog.aae.live_sync`.

### `db.oplog.aae.max_concurrency` (`bondy_oplog.aae_max_concurrency`)

Integer, default `3`.

The number of live sync sessions that can run at once on this node. A shard
that backs the authentication fence starts its sessions even when the cap is
reached. Bootstrap transfers are not limited by this option; see
`db.oplog.aae.bootstrap.max_concurrency`.

Known limitation: every shard that a Bondy node starts backs the authentication fence,
so on a Bondy node this option does not limit how many live syncs run. It
only sets the size of the batch that each session pulls; see
`db.oplog.aae.max_pages_in_flight`.

### `db.oplog.aae.bootstrap.max_concurrency` (`bondy_oplog.max_inflight_bootstraps`)

Integer, default `4`.

The number of bootstrap transfers that can run at once on this node. A
bootstrap is the snapshot transfer that brings a shard to a serving state on a
new or restarted node, or on a node that fell behind what its peers still
hold. The budget is separate from `db.oplog.aae.max_concurrency`, so live syncs
do not delay a recovery. A larger value shortens recovery and puts more
snapshot work on the peers that serve it. `0` stops new bootstrap transfers.

### `db.oplog.aae.bootstrap.serve.max_concurrency` (`bondy_oplog.max_served_bootstraps`)

Integer, default `8`.

The number of bootstrap transfers this node serves to other nodes at once. A
node that asks for one more is refused and asks again after its retry
backoff. A transfer whose asking node stopped counts until it expires, 60 s
after its last request. `0` serves none. Refusals are counted in
`bondy_oplog_bootstrap_serve_refused_total`.

### `db.oplog.aae.max_pages_in_flight` (`bondy_oplog.aae_max_pages_in_flight`)

Integer, default `2048`.

The node-wide budget of tree pages that sync sessions hold in flight. Each
session pulls at most `max_pages_in_flight / max_concurrency` pages per round
(integer division, at least `1`). Raising `db.oplog.aae.max_concurrency` therefore
shrinks each session's batch and does not raise the budget. Sessions of the
shards that back the authentication fence bypass the concurrency cap, so each
of them adds one batch above the budget. A bootstrap transfer is not limited
by the cap either.

### `db.oplog.aae.load_adaptive` (`bondy_oplog.aae_load_adaptive`)

`on | off`, default `off`.

With `on`, while the node load signal is at or above
`db.oplog.aae.load_run_queue_threshold`, a tick skips the live syncs of shards
that do not back the authentication fence. Bootstrap transfers are not
skipped. Sessions already running are not stopped.

Known limitation: every shard that a Bondy node starts backs the authentication fence,
so on a Bondy node this option has no effect.

### `db.oplog.aae.load_run_queue_threshold` (`bondy_oplog.aae_load_run_queue_threshold`)

Float, default `2.0`.

The load at which `db.oplog.aae.load_adaptive` yields. The signal is the run queue
length divided by the online schedulers, smoothed across ticks.

## Storage alarm thresholds

These options set when two of the storage alarms in [Alarms](../router/alarms.md)
are raised. `0` disables the detector.

### `db.oplog.drain.stall_alarm` (`bondy_oplog.drain_stall_alarm_ms`)

Duration, default `1m`.

How long a shard's WAL drain can process frames without committing a new
position before the node raises `{bondy_oplog_drain_stalled, InstanceId}`.

### `db.oplog.frontier.hole_alarm` (`bondy_oplog.frontier_hole_alarm_ms`)

Duration, default `5m`.

How long a shard can carry a per-origin gap in its applied frontier before the
node raises `{bondy_oplog_frontier_hole, InstanceId}`. Short gaps occur in
normal operation, so the alarm measures the age of the gap. Keep the value well
above `db.oplog.aae.interval`. The gauge `bondy_oplog_instance_frontier_holes` shows
the gaps before the alarm fires.

## Authentication freshness fence

A node refuses new authentication, by any method, when its copy of the
security tables (users and grants) may be stale. A refused authentication
returns `{error, temporarily_unavailable}`, and a WAMP session is aborted with
`wamp.error.unavailable`; the client can retry.

The fence applies only when `db.oplog.aae` is `on`; with `off` it never refuses. It
does not refuse on a node with `cluster.enabled = off`, which has no peer
([Clustering](clustering.md);
`bondy_auth_oauth2_SUITE`: `aae_fence_certifies_only_with_clustering_disabled`).

The fence is switched per listener with `listeners.<name>.auth_fence = on | off`.
`on` subjects every authentication on the listener to the node's policy, and
`off` accepts every one without consulting it. A listener has no policy or
bound of its own. Without a value a listener is fenced, except one whose
services include `admin_api`: there an authentication into the master realm is
not fenced, so an operator can reach a node whose fence is closed
(`bondy_auth_password_SUITE`: `aae_fence_follows_the_listener`;
`bondy_admin_listener_SUITE`:
`token_endpoint_admits_an_operator_with_the_fence_closed`).
`bondy.listener.auth_fence.get` and `.set` read and change one listener's
setting at runtime (`bondy_auth_password_SUITE`:
`aae_fence_is_switched_per_listener_at_runtime`; `bondy_listener_api_SUITE`).

### `db.oplog.aae.fence.max_lag` (`bondy_router.auth_max_lag`)

Duration, default `60s`.

The fence refuses when any shard of the security tables has gone longer than
this without a sync round that certified it. A local write does not certify
a shard: it says nothing about changes made on other nodes.

### `db.oplog.aae.fence.on_isolation` (`bondy_router.auth_fence_on_isolation`)

`refuse | proceed | quorum`, default `refuse`.

A sync round with a peer certifies the security shards, and nothing else does
on a clustered node. The policy says what the fence adds to that when it is
read (`bondy_auth:security_fence/0`):

- `refuse` admits only while the shards are certified within the max lag. A
  node starts uncertified, so a member that has just restarted refuses until
  its first round with a peer completes. A node that reaches no peer refuses
  for as long as that lasts, however much it writes locally.
- `proceed` also admits while the node is connected to no peer. A node cut
  off from the cluster keeps authenticating against a view that may miss a
  revocation made elsewhere. When it reaches a peer again it refuses until
  its first completed round.
- `quorum` admits only while the shards are certified and this node is
  connected to a strict majority of the cluster membership, itself included.

The policy can be read and changed on a running node with
`bondy.cluster.auth_fence.get` and `bondy.cluster.auth_fence.set`, or `GET`
and `PUT /cluster/auth_fence` on the Admin API. The change applies to the
node that answers and is not written to `bondy.conf`
(`bondy_cluster_api_SUITE`; `bondy_admin_listener_SUITE`:
`auth_fence_is_read_and_set_over_http`). `proofs/quint/specs/AuthFence.qnt`
models `refuse` and `proceed`.

`bondy_auth_oauth2_SUITE`: `aae_fence_isolation_policy`.

### `db.oplog.aae.fence.alarm` (`bondy_router.auth_fence_alarm_ms`)

Duration, default `5m`. `0` disables the alarm.

How long the fence may stay closed before the node raises the
`bondy_auth_fence_closed` alarm ([Alarms](../router/alarms.md)). The alarm
clears when the fence admits again. It is not raised until the node has been
up for this long, because the fence is closed from boot until the first sync
round. A node whose every listener has the fence off raises nothing.
`bondy_auth_password_SUITE`: `aae_fence_alarm_follows_the_fence`,
`aae_fence_alarm_measures_the_refusal`.

A node that stays fenced because no peer is reachable — the first node back
after a whole-cluster outage, or the only one left — authenticates again once
a peer joins and a round completes. To authenticate before that, set the
policy to `proceed` on that node with `bondy.cluster.auth_fence.set`,
accepting that it may miss a revocation made on a node that is not stopped but
cut off, and set it back to `refuse` once a peer is back.

## See also

- [Understanding convergence in bondy_db](../database/convergence.md) — the
  sync round, compaction and re-bootstrap.
- [Storage topology](../architecture/db_topology.md) — choosing the
  partition strategy before the first start.
- [Platform directories](../deployment/platform_directories.md) — where the
  stores live and what happens when a shard stops.
