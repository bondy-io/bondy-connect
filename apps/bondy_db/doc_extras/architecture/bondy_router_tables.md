# Bondy Router tables

> Audience: anyone who needs to know where Bondy Router keeps a piece of
> state, which CRDT governs it, and who reacts when a peer changes it.

This page lists every table that Bondy Router declares on `bondy_db`. For
each table it gives the CRDT, the database, the shard key and the
notification wiring, with the reason for each choice. The source of record
is `bondy_namespace_catalog`, which opens every table at boot.
[Designing tables on bondy_db](07_designing_tables.md) explains the method
behind these choices.

## Summary

Bondy sets topology, partition strategy and shard count as database options. It
has two databases: `main` (`shared_shards`, `db.main.shard_count`) and
`registry` (`memory`, `db.registry.shard_count`).

| Table | CRDT | DB | `aggregate_root` | Notes |
|---|---|---|---|---|
| `bondy_rib_registrations` | `bondy_oplog_crdt_struct` | registry | `identity` | single writer per key; `publish` |
| `bondy_rib_subscriptions` | `bondy_oplog_crdt_owned_reading` | registry | `identity` | single writer per key; `publish` |
| `bondy_realm` | `lww_register` | main | `identity` | global registry; `publish` |
| `bondy_realm_keys` | `aw_map` | main | `identity` | global registry; `kid => key bundle` |
| `security_users` | `lww_register` | main | `identity` | `publish` |
| `security_groups` | `lww_register` | main | `identity` | `publish` |
| `security_group_members` | `ew_flag` | main | `second_col` | forward and reverse bands; `publish` |
| `security_user_grants` | `lww_register` (intended: `mv_register`) | main | `leading_col` | `by_resource` index; `publish` |
| `security_group_grants` | `lww_register` (intended: `mv_register`) | main | `leading_col` | `by_resource` index; `publish` |
| `security_sources` | `lww_register` (intended: `mv_register`) | main | `leading_col` | `publish` (conflict alarm only) |
| `api_gateway` | `lww_register` | main | `identity` | `publish` (dispatch rebuild) |
| `bondy_ticket` | `lww_register` | main | `identity` | expiry in the value |
| `bondy_oauth_token` | `lww_register` | main | `leading_col` | one cell per token |
| `bondy_bridge_relay` | `lww_register` | main | `identity` | read at boot |
| `retained_messages` | `lww_register` | main | `identity` | keyed by topic |
| `bondy_interface` | `lww_register` | main | `identity` | `publish` |
| `mcp_gateway` | `lww_register` | main | `identity` | `publish` |
| `mcp_upstream` | `lww_register` | main | `identity` | |

No Bondy table uses a quantity CRDT as its table CRDT. The RIB
registration struct uses `min_register` and `max_register` as fields.
Among the causal types, `ew_flag` backs the membership table, `aw_map` backs `bondy_realm_keys`,
and the RIB registration table uses `bondy_oplog_crdt_struct`.

## Databases and fold classes

The tables divide between **two databases**: a durable `main` database (leveled,
`shared_shards`) for state that survives a restart, and an ephemeral
`registry` database (`memory`) for routing summaries.

The catalogue gives each table a *fold class*, and `fold_opts/1` maps the
class to open options:

| Fold class | `fold_module` | `crdt_module` |
|---|---|---|
| `lww` | `lww_register` | — |
| `aw` | `lww_register` | `bondy_oplog_crdt_aw_map` |
| `ew` | `lww_register` | `bondy_oplog_crdt_ew_flag` |
| `mv` | `lww_register` | `bondy_oplog_crdt_mv_register` |
| `rib_registration` | `lww_register` | `bondy_oplog_crdt_struct` |
| `rib_subscription` | `lww_register` | `bondy_oplog_crdt_owned_reading` |

No table uses the `mv` class.

The examples below are abridged from the catalogue. The `main` database
is opened once, with the defaults every table inherits:

```erlang
{ok, Sup} = bondy_db_leveled_sup:start_link(),
{ok, Main} = bondy_db:open(main, #{
    topology           => bondy_db_topology_shared_shards,
    topology_opts      => #{sup => Sup, dir => "/var/lib/bondy/bondy_db/main"},
    shard_count        => 16,
    partition_strategy => aggregate,
    fold_module        => lww_register
}).
```

`shared_shards` requires `sup` and `dir` in `topology_opts`. Because the
database supplies `fold_module`, an `lww` table needs no CRDT option of
its own.

Each durable `main` table also receives instance options from the
catalogue:

- the pack store as its MST backend, under the data directory;
- `seed => true`, so each instance starts as a genesis replica;
- the WAL fsync and rotation settings from `db.oplog.wal.*`;
- `applier => #{drain_gated => true}`, which holds the WAL drain until
  every table has registered its bucket. The catalogue releases the gate
  with `bondy_db:start_draining/1` once all tables are open.

The `registry` tables share one set of ephemeral options: an ETS
projection, an ETS MST, an in-memory WAL and fused mode. They also carry
the optional MST retention bound, `db.registry.retention.*`, which is off
by default.

The catalogue entry of a publishing table declares what its subscriber
assumes (`missed_events`). The catalogue keeps this setting for itself and
does not pass it to `open_table/3`. The default, `must_not_miss`, means the subscriber has
no other way to correct its derived state, so the table needs a live
subscriber for its whole life. `recovered_on_attach` means the subscriber
rebuilds from the table whenever it subscribes. `bondy_interface` and
`mcp_gateway` declare `recovered_on_attach`.

## Routing summaries (RIB)

A WAMP registration or subscription entry (`#entry{}`) does not enter
`bondy_db`. It lives in `bondy_registry_store`'s partition-local ETS
tables, which back the local match tries. What `bondy_db` holds is the
**RIB** (Routing Information Base): one summary cell per
`{RealmUri, MatchPolicy, Uri, Nodestring}`. The cell tells other nodes
that this node can serve that URI. The cells live in the ephemeral
`registry` database:

```erlang
{ok, Registry} = bondy_db:open(registry, #{
    topology    => bondy_db_topology_memory,
    fold_module => lww_register
}),
Ephemeral = #{
    projection_backend  => ets,
    oplog_instance_opts => #{
        backend     => ets,
        wal_backend => mem,
        durability  => ephemeral
    },
    fused   => true,
    publish => true
},
{ok, RegsRib} = bondy_db:open_table(Registry, bondy_rib_registrations,
    Ephemeral#{
        crdt_module => bondy_oplog_crdt_struct,
        crdt_opts   => #{
            count    => {bondy_oplog_crdt_owned_reading,
                         #{stabilize_zero => 0, force_reap => true}},
            invoke   => {bondy_oplog_crdt_lww_register, #{force_reap => true}},
            earliest => {bondy_oplog_crdt_min_register, #{force_reap => true}},
            latest   => {bondy_oplog_crdt_max_register, #{force_reap => true}}
        }
    }),
{ok, SubsRib} = bondy_db:open_table(Registry, bondy_rib_subscriptions,
    Ephemeral#{crdt_module => bondy_oplog_crdt_owned_reading}).
```

Only the node named in a cell's key writes that cell
(`bondy_registry_rib`). A registration cell is a struct of per-field
CRDTs: `count` is the owner's latest reading of its live local entries,
`invoke` is a register, and `earliest` and `latest` are min and max
registers. A subscription cell is a bare `count` reading. Every field
declares `force_reap`, so a departed node's cells can be reclaimed.

Both tables are `publish => true`. When anti-entropy merges a peer's
cell, `bondy_aae_reactor` hands it to `bondy_registry_rib`, which keeps a
local stub store of remote summaries. Routing reads the local entries
and the stub store, not `bondy_db`. After every open of the `registry`
database, `bondy_registry_rib:restore/0` rewrites this node's own cells
from its local entries, because the database starts empty.

## Realms

```erlang
{ok, Realms} = bondy_db:open_table(Main, bondy_realm, #{publish => true}).
```

A realm is a single record that Bondy reads, modifies and writes as a
whole, so `lww_register` matches. At equal HLC, `lww_register` keeps the
larger value in Erlang term order, and a `clear` wins over a `set`
(`bondy_oplog_crdt_lww_register:apply_op/3`). Every node therefore picks
the same winner.

Unlike the per-realm security tables, this table is a **global
registry**: every realm is stored under one constant realm band and keyed
by its URI, so `bondy_db:list/2` over that band enumerates all realms.
It is `publish => true`: when a peer deletes a realm, this node's reactor
runs `bondy_realm:teardown/1`, which closes the local sessions on that
realm ([Keeping security decisions correct across nodes](07_designing_tables.md#keeping-security-decisions-correct-across-nodes)).

The realm's signing and encryption keys live in a separate table,
`bondy_realm_keys`, an `aw_map` of `kid => key bundle`. Key rotation mints
a new `kid`, so concurrent rotations on two nodes add two entries rather
than overwrite each other.

## Identity and access

### Users

```erlang
{ok, Users} = bondy_db:open_table(Main, security_users, #{publish => true}).
```

A user record is replaced as a whole on every write, so `lww_register`
is the right shape. The table is `publish => true`: when a peer deletes a
user or changes the user's credentials, this node's reactor closes that
user's local sessions ([Keeping security decisions correct across nodes](07_designing_tables.md#keeping-security-decisions-correct-across-nodes)).

Group membership is not stored on the user record. It lives in its own
relation, `security_group_members` ([Groups and group memberships](#groups-and-group-memberships)).

### Groups and group memberships

```erlang
{ok, Groups} = bondy_db:open_table(Main, security_groups, #{publish => true}),
{ok, Members} = bondy_db:open_table(Main, security_group_members, #{
    crdt_module    => bondy_oplog_crdt_ew_flag,
    aggregate_root => second_col,
    publish        => true
}).
```

The group record (name, parent groups, metadata) is an `lww_register`
cell in `security_groups`. It is `publish => true` so that a peer's
change to a group's parent groups invalidates this node's cached
authorization contexts.

Each `(user, group)` membership is one cell in `security_group_members`,
and its CRDT is an **enable-wins flag** (`ew_flag`, operations `enable`
and `disable`): a concurrent enable survives a disable that did not
observe it. A cell per fact lets two nodes that add the same user to two
different groups keep both additions. A `groups` list inside the user
record would let one whole-record write replace the other.

The relation answers both directions without a secondary index, using a
*permutation index*: every fact is written under two keys. A forward
band holds `[f, User, Group]` and a reverse band holds
`[r, Group, User]`, each encoded as an order-preserving composite
(`bondy_oplog_index_key:encode_tuple/1`). "Which groups is this user
in?" is a range scan of the forward band, and "who is in this group?" a
range scan of the reverse band. `aggregate_root => second_col` routes
each fact by its second column, so a forward fact lands on the user's
shard and a reverse fact on the group's. Each direction is then a scan of
one shard. The read and write functions live in `bondy_rbac_user`.

The table is `publish => true`: when anti-entropy merges a peer's
membership change, this node's reactor invalidates the realm's cached
authorization contexts. A membership change also writes the user cell,
so it advances the user's `token_version` ([Keeping security decisions correct across nodes](07_designing_tables.md#keeping-security-decisions-correct-across-nodes)).

```mermaid
flowchart LR
    FACT["(user, group)<br/>ew_flag cells"]
    F["forward band<br/>[f, User, Group]<br/>on the user's shard<br/>→ groups of a user"]
    R["reverse band<br/>[r, Group, User]<br/>on the group's shard<br/>→ members of a group"]

    FACT --> F
    FACT --> R
```

### Grants (user and group)

```erlang
GrantIndexes = [#{name => by_resource, extract => [resource], normalize => canonical}],
{ok, UserGrants} = bondy_db:open_table(Main, security_user_grants, #{
    aggregate_root => leading_col,
    publish        => true,
    indexes        => GrantIndexes
}),
{ok, GroupGrants} = bondy_db:open_table(Main, security_group_grants, #{
    aggregate_root => leading_col,
    publish        => true,
    indexes        => GrantIndexes
}).
```

Grants run as `lww_register`. Their data model is the
conflict-surfacing case: two concurrent grants to the same
`(Realm, Role, Resource)` mean two operators edited the same fact. Under
`lww` the later write wins and the other is lost. To make that loss
visible, `bondy_aae_reactor` emits a `[bondy, aae, merge_conflict]`
telemetry event and a warning log whenever a merged remote value
replaces a different local value. The reactor cannot tell a concurrent
edit from an ordinary later update, so the alarm also fires for the
latter. `mv_register` is the intended CRDT if grants are ever to keep
both writes as siblings.

Two details apply whatever the CRDT:

- **The key is an order-preserving composite** of `{Rolename, Resource}`
  (`bondy_rbac:encode_key/1`), and `aggregate_root => leading_col` routes
  on the role. A role's grants share a shard with the role's own record,
  and "grants for role R" is a bounded range scan.
- **The `by_resource` secondary index** answers the reverse question,
  "which roles hold a grant on resource R". The table is
  `publish => true`: a peer's grant or revoke makes this node's reactor
  invalidate the realm's cached authorization contexts. The session
  stays open, and its next authorization reads the new grants ([Keeping security decisions correct across nodes](07_designing_tables.md#keeping-security-decisions-correct-across-nodes)).

### Sources

```erlang
{ok, Sources} = bondy_db:open_table(Main, security_sources, #{
    aggregate_root => leading_col,
    publish        => true
}).
```

An auth source binds a username and a CIDR mask to an authentication
method. Sources follow the grants pattern: they run as `lww_register`,
`mv_register` is the intended CRDT, and `publish => true` wires the same
merge-conflict alarm. Sources only gate new connections, so a merged
change has no effect on live sessions.

The key is the composite `{Username, AddressMask, Authmethod}` with
`aggregate_root => leading_col`, so "sources for user U", the lookup the
auth path makes on every login, is a bounded range scan on the user's
shard. There is no reverse index: matching a client address against a
stored CIDR is containment, not equality, so an equality index cannot
serve it.

## Gateways

### API Gateway

```erlang
{ok, Gateway} = bondy_db:open_table(Main, api_gateway, #{publish => true}).
```

API specifications change rarely and usually from one operator at a
time, so `lww_register` is enough. The table is `publish => true` for a
different reason than the security tables: the Cowboy dispatch table is
derived from these specifications, and a subscriber rebuilds it when a
specification changes, including when a peer's edit arrives through
anti-entropy.

The MCP tables (`bondy_interface`, `mcp_gateway`, `mcp_upstream`) follow
the same whole-entry `lww` pattern.

## Session artefacts

### Tickets

```erlang
{ok, Tickets} = bondy_db:open_table(Main, bondy_ticket, #{}).
```

Tickets are short-lived authentication artefacts with an expiry time.
The substrate has no expiring CRDT: an `lww_register` cell holds the
ticket, the expiry lives in the value, and `bondy_ticket` refuses an
expired ticket with `{error, expired}` when it verifies it. Nothing
subscribes to ticket changes, so the table does not publish.

### OAuth tokens

```erlang
{ok, Tokens} = bondy_db:open_table(Main, bondy_oauth_token, #{
    aggregate_root => leading_col
}).
```

Each token is its own `lww_register` cell, keyed by the composite
`[UserHash, Realm, ClientId, DeviceId]` (`bondy_oauth_token`). Two things
follow from that design:

- **Every write touches one cell.** An issue or a refresh sets its own
  cell and a revocation clears it. Re-issuing for the same device
  replaces that device's token. A `clear` in `lww_register` is not
  terminal, so a later `set` on the same key writes a new token.
- **The per-user bound is application logic.** No CRDT can express
  "keep the N latest" without coordination.
  `oauth2.max_tokens_per_user` is enforced by the issuer and by
  `bondy_oauth_token:cleanup/0`, which evict the soonest-expiring tokens
  in the user's band. `leading_col` keeps that band on the user's shard.
  Expiry is checked by `is_expired/2` on use, not by deletion.

## Bridge relays

```erlang
{ok, Bridges} = bondy_db:open_table(Main, bondy_bridge_relay, #{}).
```

Bridge configuration: whole-record updates and rare writes, so `lww`
fits. `bondy_bridge_relay_manager` reads it at boot and runs only its own
node's bridges, so the table does not publish.
