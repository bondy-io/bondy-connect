# Securing the Bondy cluster peer plane (C-1)

Bondy clusters over **Partisan**, not Erlang distribution. The peer transport
(default port **18086**) is, by default, **plaintext and unauthenticated**:

- `cluster.tls.enabled = off`
- `cluster.tls.server.verify = verify_none` and `cluster.tls.client.verify =
  verify_none` (so even turning TLS *on* only encrypts — it does not authenticate
  peers; any certificate is accepted and the channel is MITM-able).

On this plane Bondy replicates security state (grants, users, tickets/tokens and
**realm signing keys**) via anti-entropy. An attacker with network reach to the
peer port, or an on-path position between nodes, can therefore read/modify
replicated credentials and realm keys, or join as a rogue peer and inject
security state. **Isolate the peer port** (private subnet / security group;
never internet- or tenant-reachable) and enable peer authentication or mutual
TLS.

## The startup safety gate

Bondy **refuses to start** a node with `cluster.enabled = on` (the default)
whose peer listener admits peers that have not authenticated, whatever
address the listener binds, loopback included.

The listener runs code for any peer it admits. Anyone who can reach the peer
port of a node that does not authenticate peers can therefore run commands on
it. The gate runs before the listener opens, and it has no override.

The listener admits only authenticated peers in these configurations:

| Configuration | What it gives |
| --- | --- |
| Peer authentication (`cluster.peer_auth.methods`) | Only holders of the cluster key connect. Traffic is not encrypted or signed. |
| Peer authentication with TLS | The same, and traffic is encrypted. |
| Mutual TLS with a private cluster CA | Only holders of a certificate of the CA connect, and traffic is encrypted. |

A node with `cluster.enabled = off` starts no peer listener and is never
gated; use that setting for a node that runs alone.

The gate reads the configuration of the node it runs on. It does not check
that the trusted CA is private, and it does not check the other nodes.

## Enabling peer authentication

Every node holds the same key. A peer proves that it holds the key before the
node reads any other frame from it.

1. Make a key:

   ```
   openssl rand -hex 32
   ```

2. On every node, set in `bondy.conf`:

   ```
   cluster.peer_auth.methods = hmac_secret
   cluster.peer_auth.secret  = <the key>
   ```

3. Stop the whole cluster and start it with the new configuration. A node
   that requires authentication and a node that does not cannot connect.

To rotate the key without changing every node at once, use the
`gossip_keyring` method and `cluster.peer_auth.keyring`.

Peer authentication does not encrypt or sign the traffic that follows it.
Someone on the network path between two nodes can read that traffic and add
frames to it. Where the network between the nodes is not private, also enable
TLS.

## Enabling mutual TLS with a private cluster CA

1. Generate a private CA and a per-node key/cert with the bootstrap helper:

   ```
   deployment/cluster-ca-bootstrap.sh ./cluster-ca \
       bondy1.internal bondy2.internal bondy3.internal
   ```

   Ship each node ONLY its own `<node>-key.pem` + `<node>-cert.pem` and the
   shared `ca.pem`. Keep `ca-key.pem` offline; never distribute it.

2. On each node, set in `bondy.conf`:

   ```
   cluster.tls.enabled           = on
   cluster.tls.server.verify     = verify_peer
   cluster.tls.client.verify     = verify_peer
   cluster.tls.server.cacertfile = /etc/bondy/tls/ca.pem
   cluster.tls.client.cacertfile = /etc/bondy/tls/ca.pem
   cluster.tls.server.certfile   = /etc/bondy/tls/<node>-cert.pem
   cluster.tls.server.keyfile    = /etc/bondy/tls/<node>-key.pem
   cluster.tls.client.certfile   = /etc/bondy/tls/<node>-cert.pem
   cluster.tls.client.keyfile    = /etc/bondy/tls/<node>-key.pem
   ```

   With `verify_peer` on both sides + a shared private CA, only nodes presenting
   a CA-signed certificate can join the peer plane, and the gate is satisfied.

3. Bind the peer plane to a private interface, never `0.0.0.0`:

   ```
   cluster.peer_ip = 10.0.0.5   # this node's private address
   ```

   Restrict TLS keys/certs to `0600`. Rotate node certs before expiry
   (`BONDY_CERT_DAYS`, default ~27 months).

mTLS is defence-in-depth; it does not replace network isolation of the peer port.
