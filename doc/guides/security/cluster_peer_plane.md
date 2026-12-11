# Securing the Cluster Peer Plane

Cluster nodes talk to each other over the peer plane. Its listener runs code
for any peer it admits, and it carries replicated security state: users and
their credentials, grants, and realm signing keys. Anyone who can connect to a
listener that does not authenticate peers can run commands on the node.

Bondy refuses to start a clustered node whose peer listener admits peers
that have not authenticated.

## When the check applies

The check runs at node start, before the listener opens. It applies to every
node with `cluster.enabled = on` (the default), whatever address its peer
listener binds, loopback included. A node started on the default `bondy.conf`
therefore refuses to start until one of the settings below is in place.

A node with `cluster.enabled = off` has no peer plane and is not checked (see
[Clustering](../configuration/clustering.md)).

The check is in `bondy_router_app:peer_plane_gate/1`
(`bondy_router_app_peer_plane_test`,
`bondy_cluster_standalone_SUITE`, group `gate`).

## Settings that satisfy it

Either of these, or both:

**Peer authentication.** Every node holds the same key, and a peer proves that
it holds the key before the node reads any other frame from it.

```
cluster.peer_auth.methods = hmac_secret
cluster.peer_auth.secret = <64 hexadecimal characters>
```

| Key | Default |
| --- | --- |
| `cluster.peer_auth.methods` | not set: no authentication |
| `cluster.peer_auth.secret` | not set |
| `cluster.peer_auth.keyring` | not set |

`cluster.peer_auth.methods` is a comma-separated list of `hmac_secret`,
`gossip_keyring`, `cryptosign` and `anonymous`. A list that contains
`anonymous` admits every peer and does not satisfy the check.

Peer authentication does not encrypt or sign the traffic that follows it.
Someone on the network path between two nodes can read that traffic and add
frames to it. Use it alone only on a private network; elsewhere, also turn
cluster TLS on.

**Mutual TLS.** TLS is on and both sides verify the peer:

```
cluster.tls.enabled = on
cluster.tls.server.verify = verify_peer
cluster.tls.client.verify = verify_peer
```

| Key | Default |
| --- | --- |
| `cluster.tls.enabled` | `off` |
| `cluster.tls.server.verify` | `verify_none` |
| `cluster.tls.client.verify` | `verify_none` |

Point `cluster.tls.server.{certfile,keyfile,cacertfile}` and
`cluster.tls.client.{certfile,keyfile,cacertfile}` at certificates issued by
a private cluster CA, so that only your own nodes pass verification. The check
does not verify that the CA is private. `cluster.tls.server.versions` and
`cluster.tls.client.versions` default to `1.3`.

The check reads the configuration of the node it runs on. Set the same
methods and keys on every node.

## What happens otherwise

The node logs an error and the `bondy_router` application fails to start
with:

```erlang
{insecure_cluster_peer_plane, unauthenticated_peers}
```

There is no setting that turns the refusal into a warning.

## The Erlang distribution port

The Erlang distribution port is not part of the cluster peer plane. Bondy
nodes do not use it to talk to each other. Bondy uses it only for the
`bondy-connect` commands that attach to a running node: `remote_console`, and
`ping` and `stop`, which connect the same way.

The port is `ERL_DIST_PORT` (`27780` in the Docker images) and it listens on
every interface. Its only credential is the Erlang cookie, and whoever holds
the cookie can run commands on the node.

- A node reads its cookie from `$HOME/.erlang.cookie`. A node that does not
  set `BONDY_ERL_DISTRIBUTED_COOKIE` writes a random cookie to that file when
  the file is missing or empty.
- When you set `BONDY_ERL_DISTRIBUTED_COOKIE`, use a long random value, for
  example the output of `openssl rand -hex 32`.
- Do not publish the port, and do not route it to a network that other
  tenants or the internet can reach. To attach a tool from another host, use
  an SSH tunnel.
