# CHANGELOG
## 1.3.0

### Action required
* Bondy Connect now uses Cowboy 2.21.0 and Cowlib 2.22.0, which bring security and bug fixes. Two changes can refuse a request that 1.2 accepted. Over HTTP/2, a request whose header list exceeds 32768 bytes is refused: Cowboy resets the stream with `ENHANCE_YOUR_CALM`, so the client gets no HTTP response. Each field counts as its name length plus its value length plus 32. Over HTTP/1.1, Cowboy parses header fields and chunked request bodies more strictly, and refuses some malformed requests it accepted before. If clients send large bearer tokens or cookies over HTTP/2, raise the limit for their listener with the new `listeners.$name.http.max_header_list_size`, an integer from 1 to 4294967295. Bondy Connect advertises it to the client in `SETTINGS_MAX_HEADER_LIST_SIZE`.
* **WARNING. Security: a grant with `match` set to `prefix` now covers more URIs.** Review every such grant whose URI does not end with a dot before you upgrade. The grant now matches as WAMP defines prefix matching, the rule that `prefix` registrations and subscriptions follow: it covers every URI that starts with its pattern, and the match does not stop at a URI component. A grant on `com.app.order` covered `com.app.order.create`, and now also covers `com.app.orders_admin.delete`. Bondy reports nothing when a grant widens. To keep a grant on the URIs below one component, end its URI with a dot (`com.app.order.`); a grant whose URI ends with a dot covers the same URIs as before, and the empty URI still covers every URI. From 1.0.0 to 1.2.1 such a grant matched on a URI component boundary.
* Security: a grant on the resource `any` is refused with `bondy.error.invalid_value`. Such a grant was accepted but authorized nothing; the empty URI with `match` set to `prefix` is the grant that covers every URI. A realm configuration file that grants on `any` stops the node at start: replace the resource with `{"uri": "", "match": "prefix"}` only if the role should get every URI. Grants on `any` already stored stay without effect and are no longer listed; to find them, run `bondy.realm.grants` before upgrading and look for `"match": "any"`.
* An API Gateway specification loaded on 1.2 before its realm existed left the groups `resource_owners` and `api_clients` under that realm's URI, and `bondy.realm.create` for it now answers `bondy.error.conflict`. Delete both with `bondy.group.delete` on that URI first; every realm has them built in. To give either group parents or metadata, add it with `bondy.group.add`; `bondy.group.update` answers `unknown_group` until then. A copy stored in a child realm at 1.2 still hides the prototype's group. Deleting it removes every user's membership in it and removes it from the parents of any group in that realm, so add the memberships and parent links back afterwards.
* Security: a node with `cluster.enabled = on`, the default, refuses to start when its cluster peer listener admits peers that have not authenticated, whatever address the listener binds, loopback included. The peer listener accepted a connection from anyone who could reach the port, and such a connection could run commands on the node and join the cluster. Before, the node refused to start only when `cluster.peer_discovery.enabled` was on and cluster TLS did not verify peers. A node started on the default `bondy.conf` therefore refuses to start until you choose one, on every node:
  * Peer authentication, new in this release: set `cluster.peer_auth.methods = hmac_secret` and the same `cluster.peer_auth.secret` (for example the output of `openssl rand -hex 32`). A peer proves that it holds the key before the node reads any other frame from it. It does not encrypt or sign the traffic that follows: someone on the network path between two nodes can read that traffic and add frames to it. Use it alone only on a private network, and add `cluster.tls.enabled = on` elsewhere. A key is at least 16 printable ASCII characters with no whitespace; a `bondy.conf` with a shorter key, or with a key and no `cluster.peer_auth.methods`, stops the start.
  * Peer authentication with a key per node: set `cluster.peer_auth.methods = cryptosign`, the node's own Ed25519 key in `cluster.peer_auth.cryptosign.private_key`, and the name and public key of each node it admits in `cluster.peer_auth.cryptosign.trusted_peers.$id.node` and `.public_key`, all keys as 64 hexadecimal characters. Like `hmac_secret`, it does not encrypt or sign the traffic that follows. To make a key pair, see the `cluster.peer_auth.cryptosign.private_key` reference.
  * Mutual TLS: `cluster.tls.enabled = on` with `cluster.tls.server.verify = verify_peer` and `cluster.tls.client.verify = verify_peer` and a private cluster CA (see `deployment/CLUSTER_MTLS.md`).
  * `cluster.enabled = off` on a node that runs alone, which starts no peer listener.

  Stop the whole cluster and start it with the new configuration: a node that requires authentication and a node that does not cannot connect. The check now runs before the listener opens, where before it ran after.

  See [GHSA-4qv2-fp5r-6q6p](https://github.com/bondy-io/bondy-connect/security/advisories/GHSA-4qv2-fp5r-6q6p), and the Partisan advisory it follows from, [GHSA-38p4-3gp9-mfx9](https://github.com/lasp-lang/partisan/security/advisories/GHSA-38p4-3gp9-mfx9). Reported by Ozgun Kultekin (Wakefield, [wakefield.co](https://wakefield.co)).
* A node that left the cluster under `cluster.automatic_leave = on` now refuses to start with the data it left with. After the leave the other members reclaim history without the node, and a return with its old data could leave the node and the cluster refusing each other's snapshots (`source_behind_truncation`) for good. Before it leaves, a node that has another member writes the file `left_cluster` in `platform_data_dir`; while the file is there and `cluster.enabled` is on, the node logs "Refusing to start: this node left the cluster" and stops. To bring it back, empty its `platform_data_dir` while another member runs: it installs a snapshot from that member. If every node refuses because the whole cluster stopped together, delete `left_cluster` on the node whose data to keep, start it, then empty and start the others. The last member of a cluster writes no file. Keep `cluster.automatic_leave` off on a node that restarts with its data directory, such as a Kubernetes pod with a kept volume. See [Clustering](doc/guides/configuration/clustering.md#restarting-a-member).
* A node whose `bondy.conf` sets the `rate` or `capacity` of a `security.rate_limit.*` or `listeners.$name.rate_limit.*` class to a value outside its range now refuses to start, even when that limit is off. A `rate` is an integer from 1 to 1,000,000 and a `capacity` an integer from 1 to 4,611,686,018. Before, such a value was accepted, and once the limit was on its check raised an error on every request it covered. Check these keys before you upgrade.
* `bondy_regulator_rate_limit:new/2` now takes `rate` in tokens per second, the unit of every rate-limit setting in `bondy.conf`, the realm API and the mail relays. It took tokens per millisecond, and each caller converted. This also changes the `rate` of a `bondy_connect_sdk` connection's `handler.rate` option: a value written in tokens per millisecond now allows 1000 times fewer invocations. Multiply it by 1000. A `handler.rate` without `rate` keeps its default of 5 a second.
* A `listeners.$name.rate_limit.<class>` block in force must now set both `rate` and `capacity`, or the node refuses to start. A block that set one number or none took the missing ones from the node defaults, which were written a second time in the code, where they could differ from `bondy.conf`'s. A block with `enabled = off` needs no numbers. A `security.rate_limit` map supplied through `sys.config` instead of `bondy.conf` now enforces only the classes it has a block for; `bondy.conf` renders a block for every class, so a node configured there is unaffected. `bondy_regulator_rate_limit:new/2` now requires both `rate` and `capacity`; a `bondy_connect_sdk` `handler.rate` keeps its defaults of 5 a second and a burst of 20.
* Security: with `security.rate_limit` enabled, the credential verification endpoints (`/oauth/verify`, `/oidc/verify`) and the OIDC endpoints (`/oidc/login`, the provider callback, `/oidc/logout`) were not throttled. A client could make Bondy verify credentials, or call the identity provider for a code exchange, without limit. The verification endpoints now draw from the `http` class, because a proxy calls them once per request it serves. The OIDC endpoints draw from the `auth` class, as the OAuth2 endpoints do. A CORS preflight (`OPTIONS`) authenticates nothing, so it now draws from `http` on every route, including the OAuth2 endpoints. A throttled request gets `429` with a `retry-after` header. NGINX `auth_request` shows a `429` from a verification endpoint to the end user as a `500`. If NGINX calls these endpoints, configure the listener to trust NGINX's forwarded client address, or every user behind NGINX shares one bucket. See [Verifying credentials over HTTP](doc/guides/security/verifying_credentials_over_http.md).
* A node now refuses to start when an enabled TLS listener has certificate material it cannot serve: a certificate and key that do not belong together, a key of a type other than RSA, RSA-PSS, EC or EdDSA (for example DSA, ML-DSA or SLH-DSA), an encrypted key (a passphrase given through `advanced.config`), or, with `tls.verify` set, a client CA file that holds a certificate that cannot be decoded. The node logs the listener, the file and the reason. Before, such a listener started and failed every handshake, an encrypted key was served, and an undecodable client CA certificate was skipped. Check these files before you upgrade.
* A node refuses to start, and `bondy.cert_manager.rotate_listener` refuses, a TLS listener with an RSA key whose `ciphers` (set through `advanced.config`) include an RSA key-exchange suite, such as `AES128-SHA`, or are given as binary suite codes. Bondy now holds the key in a form ssl cannot decrypt RSA key exchange with; such suites have no forward secrecy and are not among ssl's defaults. Remove them from `ciphers` before you upgrade.
* `bondy.cert_manager.rotate_listener`, `get_server_cert_info` and `get_client_auth` answer `bondy.error.invalid_value` for a listener that is not TLS; `rotate_listener` answered an internal error and the other two `bondy.error.not_found`. `get_server_cert_info` and `get_client_auth` answer `bondy.error.not_found` for a disabled TLS listener, whose certificate material is no longer loaded at boot.
* A TLS listener serves the certificate loaded at boot or by `bondy.cert_manager.rotate_listener` to every client. Clients that send no server name (SNI) no longer pick up replaced certificate files within about two minutes: call `rotate_listener` after you replace them. A TLS listener that allows only TLS 1.2 and has an Ed25519 key no longer starts; it started and failed every handshake. `bondy.cert_manager.rotate_all` and `bondy.listener.resume` answer an error that names the listeners that failed, instead of ok.
* `cluster.tls.allow_insecure` is removed. A node whose `bondy.conf` sets it refuses to start. A cluster that used it to run a plaintext peer plane on a private network sets `cluster.peer_auth.methods` and `cluster.peer_auth.secret` instead.
* `serializers.json.float_format` is removed; a node that sets it refuses to start. `scripts/migrate_conf.escript` drops it. In `sys.config` or `advanced.config` it fails with `{removed_option, float_format}`.
* Security: no release sets the Erlang distribution cookie to a fixed value any more. The Docker images set it to `bondy`, and so did the `prod_named` release; the `prod` release started without `RELX_REPLACE_OS_VARS` used the text `${BONDY_ERL_DISTRIBUTED_COOKIE}` itself as the cookie. A node now reads its cookie from `$HOME/.erlang.cookie` (`/bondy/.erlang.cookie` in the images). At each start, a node that sets `BONDY_ERL_DISTRIBUTED_COOKIE` writes that value to the file, replacing what the file held. A node that does not set it writes a random cookie when the file is missing or empty, and otherwise leaves the file alone. The home directory of the user that runs Bondy must therefore be writable at the first start, or already hold a cookie file that only that user can read: a container with a read-only root filesystem needs one of the two for `/bondy`. On a host, other Erlang nodes of the same user account read the same file: set `BONDY_ERL_DISTRIBUTED_COOKIE` only where the account runs Bondy alone, or leave it unset and let Bondy use the cookie the account already has. Bondy uses the cookie for one thing only: the `bondy-connect` commands that attach to the running node, `remote_console` and the `ping` and `stop` commands that work the same way. Bondy nodes do not use Erlang distribution to talk to each other, so a cluster needs no shared cookie. The cookie is still the only credential of the Erlang distribution port (`ERL_DIST_PORT`, `27780` in the images), and whoever holds it can run commands on the node. The commands read the same file and work as before when the same user runs them on the node's host or inside its container. A tool that connects from elsewhere with the cookie `bondy` no longer connects: set `BONDY_ERL_DISTRIBUTED_COOKIE` to a secret value of your own on the node and use that value in the tool. If you set the cookie yourself, use a long random value, for example the output of `openssl rand -hex 32`. The port still listens on every interface: do not publish it (`docker run -p`) and do not route it to a network that other tenants or the internet can reach. The start-up output no longer prints the cookie.
* Every Bondy extension key that started with `x_` is removed. WAMP requires an implementation-specific key to start with an underscore, and Bondy now uses that form only. A key in the old form is ignored, with no error. Change every client that sends or reads one:

  | Removed | Use | Where |
  |---|---|---|
  | `x_authroles` | `_authroles` | `HELLO.Details`, sent by the client to name the groups the session takes |
  | `x_disclose_session_info` | `_disclose_session_info` | `REGISTER.Options`, sent by the client |
  | `x_session_info` | `_session_info` | `INVOCATION.Details`, read by the callee |
  | `x_authroles`, `x_meta` | `_authroles`, `_meta` | inside the session info of an INVOCATION, and in the result of `bondy.session.self` |
  | `x_publisher_guid` | `_publisher_guid` | `EVENT.Details`, read by the subscriber |
  | `x_concurrency` | `_concurrency` | `REGISTER.Options`; Bondy accepts the option and does not act on it |

  Take care with `x_authroles` in `HELLO`. Bondy read only that form before this release, and `_authroles` had no effect. A client that still sends `x_authroles` now opens a session with all the groups its user is a member of, not the subset it asked for. `_session_info` now also carries `_authroles` and `_meta`, which only `x_session_info` carried.
* SDK: a malformed request now raises in the calling process. `call/*`, `call_async/*`, `call_stream/*`, `publish/*`, `publish_ack/*`, `register/*` and `subscribe/*` build their WAMP message before it reaches the connection, so an option of the wrong type raises `{validation_failed, _}`, an invalid URI raises `{invalid_uri, _}`, and arguments that are not a list raise `function_clause`. Before, these took the connection down (see Fixes). `send_input/4` and `finish_input/4` raise `function_clause` for arguments that are not a list or keyword arguments that are not a map.

* Security: the authentication freshness fence no longer refuses an operator on a listener that serves the Admin API. Until now a node that could not confirm its users and grants with a peer refused every new authentication, the operator's included, so the node could be reached only through the local admin socket. The fence is now set per listener with `listeners.<name>.auth_fence = on | off`: `on` fences every authentication on the listener and `off` fences none. The listener setting is a gate in front of the node's policy: a listener has no isolation policy or freshness bound of its own. Without a value a listener is fenced, except one whose services include `admin_api` (port 18081 in the default configuration): there an authentication into the master realm is not fenced, and every other one still is. Where the fence does not apply, such a node authenticates against a view that may miss a credential or permission change made on another node, so an administrator whose access was revoked elsewhere can still log in there until the nodes synchronise. Set `listeners.admin.auth_fence = on` to keep the previous behaviour.

* The authentication freshness fence can be read and changed on a running node. For the node's isolation policy (`db.oplog.aae.fence.on_isolation`): `bondy.cluster.auth_fence.get` and `bondy.cluster.auth_fence.set` over WAMP, and `GET` and `PUT /cluster/auth_fence` on the Admin API; `get` also reports whether the fence admits and the settings of each listener. For one listener (whether the fence applies there): `bondy.listener.auth_fence.get` and `bondy.listener.auth_fence.set`, and `GET` and `PUT /listeners/:name/auth_fence`. A change applies to the node that answers, takes effect on the next authentication, and is not written to `bondy.conf`, so a restart returns the node to its configured values.
* `db.oplog.aae.fence.on_isolation = proceed` now admits only while the node is connected to no peer. Before, a node kept authenticating for up to `db.oplog.aae.fence.max_lag` after it reached a peer again, without having synchronised; now it refuses from the moment it reconnects until its first completed round. `quorum` now requires the majority at the time of each authentication. The policy is applied where the fence is read, and the storage layer records completed synchronisation rounds only.
* The `bondy_auth_fence_closed` alarm now measures how long the fence has refused, and is no longer raised by a node whose every listener has the fence off. Under `quorum` it is also raised for a node that refuses while its view is fresh; its `namespaces` detail is then empty.

* **BREAKING. Every `bondy.*` procedure that returns a collection now returns one page of it**, and so does the Admin API route that calls it. A call without `limit` gets the first page, never the whole collection. The rules for every such procedure are:
  * The RESULT has one argument, the page. The page holds `values` (the entries) and `has_more`, and it holds `cursor` when `has_more` is true.
  * To read the next page, call the procedure again with the same arguments, and set the `cursor` KWArg to the `cursor` you received.
  * `limit` sets the page size. It defaults to 100 and is at most 1000. A value outside that range gives the default. `limit` can be an integer or its decimal text (`"50"`).
  * A cursor is valid only for the procedure and the arguments that returned it. Bondy Connect refuses any other cursor, and a cursor that is not a string, with `wamp.error.invalid_argument`. The client then starts again from the first page.
  * Pages are not a snapshot. An entry that is added or removed between two calls can be missing from the pages or can appear in them. An entry that is present for the whole walk appears exactly once, unless a procedure below says otherwise.

  The procedures that change are:
  * `bondy.user.list`, `bondy.group.list`, `bondy.source.list` and `bondy.source.match`. Users, groups and sources are no longer in name order. A page follows the order of the storage shards, so it reads each entry once. `bondy.group.list` puts the `anonymous` group on the first page only, where it counts against `limit`. `bondy.source.match` lists each source once. Before, it listed the `all` sources of the prototype realm twice for a named user.
  * `bondy.user.grants`, `bondy.group.grants` and `bondy.realm.grants`.
  * `bondy.realm.list`, in the order of the storage shards.
  * `bondy.registration.list_callees` and `bondy.subscription.list_subscribers`. Each value was a session ID, and is now `{node, session_id}`, as in `bondy.registration.callee.list`. These two procedures and `bondy.registration.callee.list` page the entries of the registry and report their sessions. So a session can appear on more than one page. A page can also hold fewer than `limit` values, or none, while `has_more` is true.
  * `bondy.http_gateway.api.list`, `bondy.interface.list`, `bondy.mcp.overlay.list`, `bondy.router.bridge.list`, `bondy.mail.relay.list`, `bondy.cluster.members` and `bondy.alarm.catalogue`. Each is ordered by ID or by name. `bondy.alarm.catalogue` returned its list under `entries`, which is now `values`.
  * `bondy.cluster.connections`, `bondy.alarm.list` and `bondy.task.catalogue`. Each returned a map that held a list. The list is now `values`, and every page carries the rest of the map beside it:
    * `node` for `bondy.cluster.connections`;
    * `nodes` (`answered` and `silent`) for `bondy.alarm.list`, which reads the alarms again from every node for each page;
    * `vocabularies` and `out_of_scope` for `bondy.task.catalogue`.
  * `bondy.registration.list`, `.match` and `.callee.list`, and `bondy.subscription.list` and `.match`, were already paged. Their page sizes do not change: 100 by default and at most 1000.

  The legacy names of these procedures answer the same way: `bondy.security.list_users`, `bondy.security.list_groups`, `bondy.security.list_sources`, `bondy.security.list_realms`, `bondy.callee.list`, `bondy.registry.list` and `bondy.registry.match`.

  On the Admin API, the page is the response body. The query parameters are `_limit` and `_cursor`. For example, send `GET /realms/:realm_uri/users?_limit=50`. Then send the same request with `&_cursor=` followed by the `cursor` of the last page, as you received it. Before, these routes sent no parameters. So `/registrations` and `/subscriptions` answered the first page only, and a client could not ask for the next one. A refused cursor answers `400`. The routes are:
  * `GET /api_specs` and `GET /realms`;
  * under `/realms/:realm_uri`: `/users`, `/groups`, `/sources`, `/grants`, `/callees`, `/registrations`, `/registrations/:id/callees`, `/subscriptions`, `/users/:id/grants`, `/users/:id/sources` and `/groups/:id/grants`.

  `bondy.mcp.overlay.suggested` now returns version 1.1.0 of the `bondy_sre_read` document. In version 1.1.0, the `bondy.alarm.list`, `bondy.alarm.catalogue` and `bondy.task.catalogue` tools declare `limit` and `cursor`. A node that loaded version 1.0.0 serves those tools without them, so an agent can read only their first page. Load the new version on that node.
* A pagination cursor is now base64url text with no padding: `A-Z`, `a-z`, `0-9`, `-` and `_`. A client can put it in an HTTP query string without escaping it. Before, the cursor used the standard alphabet, and an HTTP server reads its `+` as a space. Bondy Connect refuses a cursor from an earlier release that holds `+`, `/` or `=`, with `invalid_argument`. Start again from the first page.

### Added
* API Gateway specifications: the new `rename(Old, New)` operator moves the value under the key `Old` of a map to the key `New`. It leaves a map that has no `Old` unchanged. With `with([Keys])`, it forwards optional query parameters as KWArgs under other names. For example, `{{request.query_params |> with([_limit]) |> rename(_limit, limit)}}` sends no `limit` when the request has no `_limit`.
* A cluster that runs 1.2 or 1.3 can roll back to 1.0.0-rc.65 with the data it holds now. `scripts/export_to_legacy.escript` converts a file written by `bondy.export.create` into a backup that `bondy.backup.restore` restores on a new rc.65 cluster. Realms and their keys, users, aliases, groups and membership, grants, sources, API Gateway specifications, bridge relays, retained messages and unexpired OAuth2 refresh tokens come back, so clients keep their sessions. rc.65 keeps a restored refresh token valid after use and after revocation until it expires, and keeps one session per user through refresh: a user's other clients log in again at their second refresh. The ticket store does not come back. rc.65 accepts a correctly signed ticket it holds no copy of while `security.ticket.allow_not_found` is `on`, its default, so tickets issued before the rollback keep working there, revoked ones included; the guide says how to refuse them. The converter writes the backup only when the conversion completes, and makes it readable by its owner only, because it holds private keys, password hashes and refresh tokens. An entry it does not know how to convert stops it with no backup written. See `doc/guides/deployment/rollback_to_rc65.md`. Before, the only way back was a backup taken on rc.65 before the upgrade, which holds nothing written since.

### Fixes
* A restart of the process that delivers storage change notifications (`bondy_oplog_core_dispatcher`) left the node deaf to changes until the node restarted. The process held every subscription and lost them when it restarted, and no subscriber subscribed again. After such a restart, a realm deleted on another node no longer closed this node's sessions on it, a grant changed on another node no longer refreshed the permissions of this node's sessions, this node no longer learned the registrations and subscriptions that other nodes announced, and an API Gateway specification changed on another node no longer reached this node's gateway. An MCP gateway change reached this node only when its cached manifest expired (`mcp.manifest.cache_ttl`, 60 seconds by default). A write applied while the process was restarting also raised an error in the process applying it. The subscriptions now outlive a restart of the process, and changes reach the subscribers while it restarts.
* Security: requests that arrived together from a client with no rate-limit bucket yet could pass without being counted. Each one tried to create the bucket; those that lost the race were let through uncharged, and Bondy logged "Could not create rate-limit bucket; failing open" for each. A client whose limit was 5 got up to 8 requests through in testing. This applied to every node, listener and realm rate limit, and to the mail relay limit, and happened again each time a limit changed. The requests that lose the race are now charged to the bucket that won. The `bondy_rate_limiter_buckets` series with `table="bondy_regulator_rate_limit"` is removed: no bucket is recorded in that table any more, and the series with `table="bondy_rate_limiter"` counts every bucket. A query that selects the removed series returns nothing.
* Security: a changed rate limit did not apply to a client that already had a bucket. A bucket kept the rate and capacity it was made with until it had been idle for 10 minutes, so a client that kept calling kept its old limit. This held for `security.rate_limit` and for a realm's `rate_limit` property changed through the realm API: a lowered limit was not enforced, and a raised one went on refusing. A changed limit now applies from the client's next request, which draws from a new, full bucket; a changed realm `rate_limit` property applies on a node once the node has applied the change. A WAMP session's `message` limit, which was fixed when the session opened, now follows a change within about 5 seconds: the session re-reads its budgets at most every 5 seconds, on its next message after that time. A budget that did not change keeps its bucket and the tokens in it.
* Security: a rate limit that the token bucket cannot represent was accepted, and its check then raised an error on every request it covered. `bondy.conf` accepted any integer for the `rate` and `capacity` of `security.rate_limit.*` and `listeners.$name.rate_limit.*`, including 0 and negative numbers, and a realm's `rate_limit` property accepted any positive integer. Bondy now refuses a `rate` outside 1 to 1,000,000 and a `capacity` outside 1 to 4,611,686,018 when it reads `bondy.conf` and when a realm is created or updated. See Action required for `bondy.conf`.
* Security: a realm `rate_limit` budget written by 1.2 with a `rate` over 1,000,000 a second, which 1.2 accepted up to 1,000,000,000, or a `capacity` over 4,611,686,018, would have made every request that named the realm and drew from that budget fail after the upgrade: an API Gateway or MCP request got `500`, and a WAMP session failed to authenticate or to open. Bondy now reads such a number as the bound, 1,000,000 or 4,611,686,018, and the next update of the realm stores the bound. A budget within the bounds is read unchanged.
* `bondy_regulator`: `bondy_regulator_rate_limit` no longer keeps buckets under a key. `new/3`, `delete/1` and the forms of `allow/2`, `wait/2`, `peek/1` and `reset/1` that take a key are removed, with the process and ETS table that held keyed buckets; nothing in Bondy used them. Create a bucket with `new/2` and keep the returned term, or use `bondy_rate_limiter` for buckets found by key.
* Rate limiting: every rate-limit check on a request that names a realm (every API Gateway and MCP request, and WAMP `AUTHENTICATE`) read the whole realm from storage, including its keys, which it decrypts when they are encrypted at rest, to find the realm's budgets. It did so even when no rate limit was on, so the read was most of the cost of such a check. A check now reads the node's own record of the realm's budgets. The node reads the realm once, on the first check that names it, and forgets the budgets when a change to the realm reaches the node, whether written on that node or replicated from another. A node records budgets only for a realm that exists, so requests that name other realms add nothing to its memory.
* Rate limiting: a check on a bucket that many processes use at once, such as a realm's `total` budget or a busy source IP, no longer slows down as callers are added. Each check wrote the bucket's last-use time to the shared table, and those writes to one row ran one at a time. The time is now written only when it is over a second old. On a 14-core machine with 16 processes checking one bucket, a check went from about 130 µs to about 5 µs. A bucket unused for the idle TTL (10 minutes by default) is still removed.
* Mail: a relay's rate limit admitted 1000 times the configured rate. `mail.relay.$name.rate_limit.rate` is documented in messages per second, and Bondy applied it as messages per millisecond, so a relay limited to 20 messages a second accepted up to 20,000. The burst was applied as configured. The rate is now applied in messages per second. A relay whose rate and burst the limiter cannot hold, a rate over 1,000,000 messages a second or a burst that takes more than 2^62 nanoseconds to refill, is now disabled at startup and logged ("Invalid mail relay rate limit, relay disabled"), as other invalid relays are. Before, every send through it raised an error.
* Kafka bridge: a client that set `broker_bridge.kafka.clients.$name.socket.sndbuf` could not connect. The key was passed to the socket as `sndbuff`, an option the socket does not know, so every connection attempt raised `badarg`. It is now passed as `sndbuf`.
* Docker images: the images no longer set `BONDY_LOG_CONSOLE` and `BONDY_LOG_LEVEL`. Nothing read them, so setting them never changed the logging.
* Rate limiting: every refused API Gateway, MCP, connection, handshake or authentication request wrote an INFO log line ("Inbound request throttled (rate limit)"), and INFO is the default log level. Under a flood the limiter refuses, each refusal then cost a log line. Refusals are no longer logged; `bondy_rate_limited_total` counts them, labelled by class and scope, as it did before.
* Security: a step of the system clock could refill every shared rate-limit bucket. Bondy recorded when each bucket was last used from the system clock, which the default `vm.time_correction.warp_mode = multi_time_warp` lets jump. A step forward of 10 minutes or more made the next sweep delete every bucket in use, so each client started again with a full burst; a step back stopped the sweep until the clock caught up. Bondy now uses the monotonic clock, which a clock step does not move.
* Security: a crash of the node's load or memory sampler refilled every shared rate-limit bucket. The `bondy_regulator` supervisor restarted all of its children when one failed, so it restarted the rate limiter too, which dropped its table: every source IP started again with a full burst, including against the `auth` limit, and checks made during the restart were not limited. Each child is now restarted alone. A crash of the rate limiter itself had the same effect, because the limiter owned the table. `bondy_connect_table_manager` now holds the table, so the buckets outlive the limiter.
* Realm API: a realm `rate_limit` budget that a token bucket cannot hold is refused with the bucket's own reason, for example "rate should be a positive number of at most 1000000", where it said "Value is too big". The realm validator now applies the bucket's own rule, so it accepts exactly what the bucket accepts.
* Rate limiting: a `rate` above 1,000,000 a second could be enforced far from its configured value. A bucket stores a token's refill as a whole number of nanoseconds, so a rate of 700,000,000 a second was enforced as 1,000,000,000, admitting 43% more than configured, and 600,000,000 as 500,000,000. A `rate` is now at most 1,000,000 a second, in `bondy.conf`, the realm API, the mail relays and the `bondy_connect_sdk` `handler.rate` option, and every accepted rate is enforced within 0.05% of its value.
* `bondy_regulator`: `bondy_regulator_rate_limit:check/1` returns `ok`, or `{error, Reason}` for a budget a token bucket cannot hold, and `new/2` refuses exactly what it refuses. A `rate` below 1.0e-9 a second (one token in about 32 years) is refused for its rate; before, it was reported as a `capacity` error. The realm API, the mail relay configuration and the `bondy_connect_sdk` `handler.rate` option check budgets with it, where each built and discarded a bucket. A mail relay disabled for its rate limit now logs the reason. `bondy_regulator_rate_limit:opts()` is exported and replaces `bondy_rate_limiter:rate_opts()`, which is removed.
* Security: a malformed rate-limit switch or block turned the limit off without a trace. An `enabled` value other than `true`, `on`, `false` or `off` (for example `yes`) read as off, and a class or listener block that was neither a map nor a proplist read as absent. `bondy.conf` and the realm API cannot produce these values; `sys.config` can. Such a value now raises an error on every check it covers, as a malformed `rate` or `capacity` already did.
* Internal: `bondy_rate_limit` states once the rule for when a listener or realm class budget is in force (present, unless `enabled` is false), and drops parked budgets in one place for the shared checks and the session limiter. No behaviour changes. The rate-limit modules also match each shape a configuration value or result can take, where a catch-all clause would have hidden an unexpected one.
* Rate-limit functions that nothing in Bondy called are removed, so each check has one entry point: `bondy_regulator_rate_limit:wait/2` and `peek/1` (`reset/1` is now internal to `new/2`), `bondy_rate_limiter:allow/3` (`allow/2` consumes one token) and `forget/1` (test builds only), `bondy_rate_limit:throttle/2`, `enabled/1` and `new_session_limiter/0` (pass an empty dimension map to `throttle/3` and `new_session_limiter/1`), `bondy_http_utils:throttle/2` (use `throttle/3`), and `bondy_realm:rate_limit/1` (use `lookup_rate_limit/1`). The test-build export of `bondy_wamp_protocol:throttle/2` is removed too; its tests now send HELLO. `bondy_regulator_rate_limit:allow/2` is replaced by `allow/1`, which takes one token and returns a boolean: every caller took one token and ignored the `remaining` and `resets_in` it returned, whose type also said `resets_in` was never 0 when it could be.
* `bondy_connect_sdk`: a connection's `handler.rate` option is checked when the client is configured. `bondy_connect_config:validate/1` checked only that it was a map, so a rate the token bucket cannot hold raised `badarg` in the connection process when it started. It is now refused with `{invalid_option, handler, rate, Value}`.
* Tests: `bondy_oplog_compaction_checkpoint_file_test:compaction_does_not_continue_past_an_unsynced_checkpoint_test` failed now and then in a full run with `noproc`. Its injected directory-fsync fault hit every write in the instance directory, so a background write could stop the instance before the compaction reached it. The fault now fires only under the compaction, and the test makes such a write while the fault is installed.
* A `message` rate limit that the token bucket cannot represent no longer leaves a session without a message limit. The session's limiter silently skipped such a limit, while every other rate-limit check raised an error on it. Opening the session now fails with the same error. `bondy.conf` and the realm API refuse such limits (see above), so only a value set in `advanced.config` can reach this. SDK: the documentation of the handler `rate` option said an invalid bucket specification disables the rate limit; the connection in fact fails to start, as before. The documentation now says so.
* Documentation: the rate-limiting guide said that a session whose rate-limit bucket cannot be created runs unthrottled with a warning. Opening such a session fails; the guide now says so, and that `bondy.conf` and the realm API refuse such limits.
* Documentation: the rate-limiting guide did not say that `security.rate_limit.enabled = on` enforces every class except `message` at the node scope, each at its default budget unless configured. Configuring one class does not turn the others off, and only `message` has its own switch. The guide now says so. Behaviour is unchanged.
* A CORS preflight (`OPTIONS`) to `/oidc/login`, the provider callback or `/oidc/logout` crashed the request process after the `200` reply, and Bondy logged two error reports for each preflight. The client got its reply. Bondy now answers the preflight without the crash.
* Replication: a node that asked a peer for a fresh copy of a table (a catalogue re-bootstrap) forgot the request when the session ended without installing a copy. That happened when the peer answered that it had no snapshot to serve, or refused with an error such as `tables_not_registered`; only `busy` kept the request. The gap that caused the request stayed open until the detectors found it again. The node now keeps the request until an install answers it. An install counts even when the sync round that follows it fails; that round's events arrive with the next live sync. A peer that has no snapshot is still asked for its events, and the node now waits for the retry backoff before it asks for a copy again; before, it asked again on every scheduler tick.
* Replication: a node that needed a copy of a table asked the same peer for it every time when `bootstrap_peer_strategy` is `first`, the default. A peer that kept refusing, for example one with no snapshot to serve, held up the copy indefinitely, and a table that was waiting for a re-bootstrap or for an interrupted copy ran no live sync meanwhile. Under `first`, after a refusal the node now asks the next peer in its peer list, in turn, for a new table, a re-bootstrap and an interrupted copy alike. `round_robin` and `random` already moved on and are unchanged.
* Replication: stopping a table's oplog instance left its sync-scheduler state behind: retry backoff, round-robin position, gap strikes and any pending re-bootstrap request. An instance started again under the same id inherited them. The scheduler now drops that state when the instance stops.
* Replication: the sync scheduler could lose the exit reason of a session that ended at once, for example on a peer's immediate refusal. It started the session and only then watched it, so a session that had already ended reported `noproc`. The scheduler then applied the wrong retry rule, and could drop a re-bootstrap request that a `busy` refusal should have kept. Each session is now watched from the moment it starts.
* Replication: one table's oplog instance that was busy for more than 5 seconds could stop replication of every table on the node. On each tick the sync scheduler asked every instance, one after another, whether it owed a fresh copy of its table, and asked some instances for their tree root, waiting up to 5 seconds for each answer. A busy instance delayed every instance after it, and a timeout stopped the scheduler, which can lose its pending re-bootstrap requests, its retry backoff and its record of the sessions in flight when it restarts. The scheduler now reads both answers from the table in which each instance publishes its state, without waiting for any instance.
* A client that announced several authentication methods in `HELLO.Details.authmethods` got a `CHALLENGE` for the method that sorted first by name among those it could use, not for the first one in its list. For example, a client that announced `["wampcra", "ticket"]` got a `ticket` challenge. Bondy Connect now challenges the first method in the client's list that the user can use, as the "skip forward" rule of the WAMP authentication methods assumes.
* Bondy Connect now ranks the sources that match a user connecting from an address as documented: the sources of the user come before the sources that name `all`, and within each group the narrowest CIDR comes first. Before, the mask alone decided, so a narrow `all` source ranked before a wider source of the user. The ranking orders the authentication methods that Bondy Connect computes for the user. It does not change which methods a user can use: every matching source still counts.
* Admin API: `GET /realms/:realm_uri/callees` called `bondy.wamp.callee.list`, which does not exist, and answered `500`. The route now calls `bondy.registration.callee.list` and lists the callees of the realm, a page at a time. `GET /realms/:realm_uri/callees/:session_id` also called a procedure that does not exist. That route is removed.
* Security: a WAMP client could keep a connection without a session open for as long as it answered the router's pings: a client that sent HELLO and never answered the CHALLENGE, or that never sent HELLO, was dropped only by the idle timeout, 8 hours by default. `listeners.$name.auth_timeout`, which only `bridge_relay` listeners read until now, now applies to every WAMP listener (WebSocket, RawSocket, HTTP SSE and long-poll): a connection that has no session when it runs out gets ABORT `wamp.error.timeout` (transient) and is closed. The time starts when a RawSocket connection is ready (after the TLS handshake and the PROXY header, which have their own limits), when a WebSocket is upgraded, and when an HTTP SSE or long-poll transport is opened; a RawSocket client that never sends its 4-octet handshake is closed with no ABORT, since no serializer is agreed yet. The default for a WAMP listener is `30s`; set `infinity` to keep the old behaviour.
* HTTP long-poll and SSE: the ABORT or GOODBYE with which the router ends a session (a HELLO it refuses, its answer to the client's GOODBYE, the `auth_timeout` above) was lost when the client had no receive request or SSE stream open at that moment, which is the case between two polls or while a stream reconnects. The transport ended at once, and the client's next request answered `404` with `transport_not_found` instead of the reason. The transport now stays until the next receive request or stream has delivered that last message, after anything queued before it, and then ends. Nothing queued after the last message is delivered. A client that does not come back within 10 seconds loses the message, as before. A `/send` while the message waits answers `400` with `message_error`.
* Security: a session can always remove its own subscriptions and registrations. Before, UNSUBSCRIBE and UNREGISTER needed the `wamp.unsubscribe` or `wamp.unregister` grant. Revoking a grant does not remove the subscriptions and registrations a session already has, so after a revocation the session kept them and could not remove them: it got `wamp.error.not_authorized`. A session still cannot remove another session's subscription or registration. Bondy no longer checks `wamp.unsubscribe` and `wamp.unregister`; grants that name them are still valid.
* A callee now gets at most one INTERRUPT for an invocation. With mode `kill`, the call stays open until the callee answers, so the caller can send CANCEL again. Before, each of these CANCELs sent the callee another INTERRUPT, and a `killnowait` CANCEL after a `kill` one also sent one. The caller still gets one ERROR.
* WELCOME no longer lists `acknowledge_event_received` and `acknowledge_subscriber_received` in the broker features. Their value was always `false`: they are not WAMP features and Bondy does not implement them. A client that lists them in HELLO still connects, and the features stay off.
* `bondy.alarm.list` and `bondy.alarm.get` no longer close the caller's connection while a `bondy_oplog_frontier_hole` or `bondy_oplog_frontier_receipt_derived` alarm is active, and a subscriber to `bondy.alarm.*` is no longer dropped when such an alarm is raised or cleared. The `origins` detail of the first and the `claimed` detail of the second were keyed by the raw 16 bytes of each origin id, which a JSON client cannot receive: the router failed while it encoded the reply and closed the WebSocket with code 1011. Both alarms now name each origin by its 32 lowercase hexadecimal digits. The alarm, task and catalogue procedures also render any other binary that is not valid UTF-8 as its lowercase hexadecimal digits, so no detail of an alarm can close a connection this way.
* A node whose `cluster.listen_addresses` named more than one address did not start. The addresses reached the cluster layer as one nested list, and with three or more addresses the list was also split at the first comma only. Every form the option documents now works: one address or several, with or without the surrounding brackets. An address left empty by a stray comma stops the start with a message that names the option. The option also takes IPv6 addresses now, written as `[address]:port` (for example `[fd00::1]:18086`); before, no IPv6 form worked. An IPv6 address written without brackets or without a port stops the start with the same kind of message.
* A listener that offers HTTP/2 (`listeners.$name.http.versions` contains `2`) refused a WebSocket on an HTTP/2 connection: the stream was reset with a protocol error, and WAMP over WebSocket worked only on HTTP/1.1 unless the operator set Cowboy's `enable_connect_protocol` for the listener in `advanced.config`. A listener that offers HTTP/2 and has a WebSocket service now serves it on both HTTP versions with no further setting. A value set for `enable_connect_protocol` in `advanced.config` is kept. One HTTP/2 connection can carry up to `listeners.$name.http.max_concurrent_streams` WebSockets (default `100`), each a WAMP session of its own, so on such a listener `listeners.$name.max_connections` limits connections and not sessions. A request to open a WebSocket on a path that is not a WebSocket path gets `405`.
* Partisan 6.4.0, from 6.3.3. It adds peer authentication and the definition of an authenticated peer plane that the start check uses.
* `scripts/migrate_conf.escript` explains two more WAMP feature keys. It reported `wamp.broker.subscription_meta_api` as a feature that Bondy does not implement, which it does, and it reported `wamp.dealer.progressive_call_invocations` with no rule. Its `selftest` command failed on both.
* Security: a HELLO with the `wampcra` method for an authid that does not exist never got a reply, and the connection kept one scheduler (CPU core) busy until the node stopped. A client that had not authenticated could do this, on any realm that enables `wampcra`. The same happened for a user that exists but is disabled, does not hold the requested `authrole`, or has no source for the method. Such a HELLO now gets a CHALLENGE with the fields a stored user gets, and the AUTHENTICATE that follows gets the ABORT a wrong password gets.
* Security: the challenge string of a `wampcra` CHALLENGE names the `authrole`. It now names the role the HELLO requested whether or not the user holds it or exists, so it does not show which roles a user holds.
* Security: a session could remove the subscription of another session of the same realm. An UNSUBSCRIBE that named the id of that subscription was accepted when the session had the `wamp.unsubscribe` grant on the topic, and the other session stopped receiving events with no notice. An UNSUBSCRIBE now removes only a subscription the session owns; for any other id the reply is ERROR `wamp.error.no_such_subscription`.
* An UNREGISTER that named the id of a registration another session owns got UNREGISTERED, although the registration was not removed. The reply is now ERROR `wamp.error.no_such_registration`.
* A HELLO whose realm is not a valid URI (for example an empty realm, or one with a space or an empty component) closed the connection with no ABORT. The same happened for an ABORT, GOODBYE or ERROR whose reason or error URI is not valid. Bondy now replies ABORT `wamp.error.protocol_violation` and closes the session. The ABORT does not repeat the URI, because the session can be unauthenticated.
* A client that sent a message only a router sends (WELCOME, CHALLENGE, PUBLISHED, SUBSCRIBED, UNSUBSCRIBED, EVENT, RESULT, REGISTERED, UNREGISTERED, INVOCATION or INTERRUPT) on an established session closed the connection with no ABORT. Bondy now replies ABORT `wamp.error.protocol_violation`.
* A URI must now be valid UTF-8, as WAMP requires. MessagePack and CBOR can carry a URI as a byte string, and Bondy accepted one that was not UTF-8 under the default (loose) URI rule; the strict rule already accepted ASCII only. A HELLO whose realm was such a URI closed the connection with no ABORT. A request whose URI is not UTF-8 now gets ERROR `wamp.error.invalid_uri`, and a message without a request id, such as HELLO, gets ABORT `wamp.error.protocol_violation`. A JSON frame could not carry such a URI.
* A callee that answered a call with a progressive YIELD when the call had not asked for progressive results was sent GOODBYE. WAMP makes this a protocol violation, which ends the session with ABORT. Bondy now sends ABORT `wamp.error.protocol_violation` and closes the connection. As before, the caller gets an ERROR for the call.
* A user that is a member of no group opened a session whose role was reported as the string `undefined`: in `WELCOME.Details.authrole`, and in `caller_authrole` and `publisher_authrole` when the session called or published. A client could take it for a role of that name. Such a session now reports no role: the key is absent from the WELCOME, the INVOCATION and the EVENT, and it is null in the session information that `bondy.session.self` and the session meta events return.
* An empty arguments list or an empty keyword-arguments dictionary reached the receiver only when the sender and the receiver used the same serializer (JSON to JSON, CBOR to CBOR), because Bondy then forwards the payload without decoding it. With different serializers, or with MessagePack, Bondy left them out, as WAMP recommends. Bondy now leaves them out in every case: a message with empty arguments and no keyword arguments is delivered with no payload, and one with arguments and an empty dictionary is delivered with the arguments alone, in the bytes the sender sent. An empty arguments list is kept only before a dictionary that is not empty. A client that told "no arguments" from "an empty list" on such a connection no longer can.
* A `prefix` pattern matched in three ways: by string on the node of the callee or subscriber, on a URI component boundary for a callee or subscriber on another cluster node, and on a component boundary for a grant. A call or an event could therefore match on one node and not on another: a call to `com.app.orders_admin.delete` reached a callee registered on the prefix `com.app.order` from a caller on the callee's node, and failed with `wamp.error.no_such_procedure` from a caller on another node. All three now follow the WAMP rule: a URI matches when it starts with the pattern. The change to grants needs action; see above.
* A call that matched several wildcard registrations did not always go to the one WAMP names. Bondy chose the longest pattern in bytes, and between patterns of the same length the choice had no meaning. It now chooses as the WAMP specification does: the pattern with the longest portion of URI components matched before each wildcard, comparing the first portion, then the second, and so on. For a call to `a1.b2.c88.d4.e5.f6.g7`, the registration `a1.b2..d4.e5..g7` now wins over `a1.b2..d4..f6.g7`. `wamp.registration.match` answers with the same registration. Exact and prefix registrations are ranked as before.
* A subscriber could receive an EVENT of a new subscription before its SUBSCRIBED, and a callee an INVOCATION of a new registration before its REGISTERED, when another session published or called at the same moment. WAMP promises the acknowledgement first. On a TCP, TLS, Unix socket or WebSocket connection, and for a client in the same VM, the acknowledgement is now the reply the connection writes before anything else it has received for the client. On HTTP long-poll and Server-Sent Events it is written to the transport's output queue before a publication or a call can match; a session on those transports now writes its own replies to the same ordered queue as every other sender.
* An INVOCATION did not carry the caller's cluster-wide session id: Bondy added it and then removed it when it checked the details. It is now sent as `_caller_guid`, beside `caller`, `caller_authid` and `caller_authrole`.
* When a `bondy.*` procedure refused a call for lack of authorisation and gave a reason (for example `bondy.ticket.issue` from a session whose authentication method may not issue tickets), the error payload described an unknown, transient error: `uri` was `bondy.error.unknown_error`, `nature` was `transient`, and the reason was in `code`. The payload is now the `wamp.error.not_authorized` error, with `nature` `permanent` and the reason in `message`. The `ERROR` URI was already `wamp.error.not_authorized`, and the payload is still in both `Args[0]` and `KWArgs`.
* After a successful `wamp-scram` authentication the `WELCOME` did not carry the server signature, so a client could not authenticate the router. Bondy now sends it in `WELCOME.Details.authextra.verifier`, as `v=` followed by the Base64 text of the signature, the form of the example in the WAMP specification.
* A retained event ignored the `exclude`, `eligible` and `exclude_me` options of its publication: a client that subscribed with `get_retained` received it even when the publication excluded that session, did not list it as eligible, or was its own. The retained event is now delivered only to a session the publication itself would have reached. The `eligible_authid`, `eligible_authrole`, `exclude_authid` and `exclude_authrole` options were already applied.
* A payload that carried bytes that are not UTF-8, sent by a CBOR or MessagePack client, raised an error in the connection process of every JSON client it was routed to: the event, call or result could not be written as JSON. Bondy now implements the WAMP conversion of binary data for JSON, in both directions. A binary that is not valid UTF-8 is written to a JSON client as a string that starts with `\u0000` followed by the Base64 text of the bytes, and a string of that form received from a JSON client is read as those bytes, so a CBOR or MessagePack client receives a byte string. Bytes that are also valid UTF-8 are still delivered as text, unless the first byte is 0. A string that starts with `\u0000` and is not Base64 is left as it is.
* Security: a `HELLO` whose `authid` or `authrole` was a byte string that is not UTF-8, sent to a realm with security enabled, raised an error in the connection process before authentication. Bondy now answers with an `ABORT` (`wamp.error.protocol_violation`). A CBOR or MessagePack client could send such a value; with the change above a JSON client can too.
* When Bondy forwarded a CBOR payload without decoding it, it wrote the strings of the message that carries it (the topic or procedure URI and the string values of the details) as CBOR byte strings instead of text strings, so the same message arrived in two forms depending on whether its payload had been decoded. The message is now written the same way in both cases, in CBOR and in JSON.
* A RawSocket frame whose header had one of its five reserved bits set stopped the connection from being read: Bondy stored that frame and everything the client sent after it, with no limit, and replied to nothing until the ping timeout closed the connection. Bondy now sends the RawSocket error for use of reserved bits (`0x7F 0x30 0x00 0x00`) and closes the connection. Bondy now also closes the connection after a frame of a reserved type (3 to 7), with the same error. Before, it sent the error, ignored the frame and kept the connection open.
* An UNSUBSCRIBE or UNREGISTER for an id that does not exist closed the connection in place of the ERROR reply, for every id above 255. For a lower id the ERROR message showed one character or byte where the id should be. The reply is now ERROR `wamp.error.no_such_subscription` or `wamp.error.no_such_registration` with the id in its message.
* A REGISTER was refused with `wamp.error.not_authorized` when the procedure URI only started with the letters of a reserved namespace, for example `wampire.x` or `bondyx.foo`. A namespace is now reserved by URI component: Bondy refuses a URI that is `wamp`, `bondy`, `com.bondy` or `com.leapsight.bondy`, or that continues one of them with a dot. `com.bondy` is new in this list. Bondy answers every call under `com.bondy.` itself, as an alias of `bondy.`, so a procedure a client registered there was never called. The `prefix` of an MCP upstream follows the same rule: a node refuses to start on a prefix such as `bondy` or `com.bondy.tools`, which it accepted before and whose tools could not be called.
* SDK: a request with an option of the wrong type or an invalid URI crashed the connection process. Every call in flight on the connection failed with `disconnected`, and on a callee its registrations were lost. The request now raises in the process that made it, and the connection is not involved.
* SDK: a call or publication whose arguments were not a list was sent as written, a malformed message that the router answered by ending the session. The SDK now raises `function_clause` in the caller (see Action required).
* `bondy_wamp`: the message constructors (`bondy_wamp_message`) now refuse arguments that are neither a list nor `undefined`, with `function_clause`. Before, they built a message the encoder wrote as malformed. This also applies in the router: an HTTP gateway action whose `args` template evaluates to something other than a list now gets an error response, where before the gateway sent the malformed CALL or PUBLISH on. Wire decoding is not affected; it already refused such messages.
* SDK: a request holding a term the session's serializer cannot write (for example a pid, a reference or an improper list) crashed the connection process, with the effects above. The request is now refused with `{unencodable, Serializer}` (tagged `#{kind => client, reason => {unencodable, Serializer}}` where the function tags its errors), nothing is sent, and the connection is not affected. This covers CALL options and arguments, PUBLISH, REGISTER, SUBSCRIBE, and progressive-call chunks, on every transport.
* SDK: a callee reply or progressive result that the serializer cannot write crashed the callee's connection. The invocation is now answered with the SDK's internal error, and for a progressive result the handler's worker is stopped. A reply or progressive result too large for the transport is handled the same way; before, it was dropped and the caller waited for its timeout.
* SDK: a `register/*` or `subscribe/*` that returned an error could still be declared, and was sent again on every reconnect. This happened when the transport refused the message, the router answered with an error, the request timed out, or the link dropped before the answer. A registration or subscription is now recorded only when the router confirms it, so an error means nothing was declared. If the router confirms one after the request timed out, the SDK unregisters or unsubscribes it; before, the router kept a registration whose calls the SDK answered with `wamp.error.no_such_registration`. A failed `register/*` of a URI the connection already holds also no longer replaces the handler that a reconnect uses.
* SDK: `register/*`, `unregister/*`, `subscribe/*`, `unsubscribe/*` and `publish_ack/*` could return `timeout` a moment before the connection stopped waiting for the answer. An answer that arrived in between was accepted, so a caller told `timeout` could end up with a live registration or subscription, declared and replayed on reconnect. The connection's timer now decides the timeout: the caller waits 5 seconds longer than it, as `call/*` already did. The timeout still occurs after 15 seconds.
* SDK: a `call_async/*` or `call_stream/*` whose CALL the transport could not send delivered `{error, Reason}` with the bare reason. It now delivers `{error, #{kind => client, reason => Reason}}`, as documented.
* SDK: a callee reply that the YIELD or ERROR constructor would refuse (arguments that are not a list, keyword arguments that are not a map, or an error URI that is not valid) crashed the callee's connection; its callers got `wamp.error.canceled` and its registrations were lost. Such a reply is now an invalid handler return, and the caller gets the SDK's internal error.
* `bondy_wamp`: a list that started with a key-value pair was written as a map whatever followed. JSON and msgpack dropped the elements that were not pairs, msgpack under a map header that still counted them, and CBOR raised `function_clause`, which in the SDK took the connection down. Only a list in which every element is a pair is now written as a map. Any other list is written as a list, so one that holds a pair is refused as any tuple is: the SDK returns `{unencodable, Serializer}`, and in the router the encoder raises as it does for any term outside the WAMP data model.
* SDK: `call_stream/*`, `send_input/4` and `finish_input/4` on a connection whose session is not yet established returned `badcall`. They now return `not_established`, as `call/*` does.
* SDK: the warning for a callee handler that returns an invalid value no longer includes the value, which holds the reply's payload.
* Several refusals of the administration API answered `bondy.error.internal_error` with a trace id and no cause. They now name their cause. `wamp.error.no_such_role`: a group or a role that a user or a grant refers to and that does not exist (the names are in `details.groups` or `details.roles`). `wamp.error.no_such_principal`: a user that does not exist, named in a source (`details.usernames`). `bondy.error.invalid_value`: an SSO realm that the realm does not allow, `bondy.cert_manager.rotate_listener` on a TLS listener that has no certificate file or no key file (`details.key`), a grant to a name that is both a user and a group (`details.roles`), and a value of the wrong datatype, which was `bondy.error.unknown_error` marked as transient. `bondy.error.invalid_credentials`: a wrong current password in `bondy.user.change_password`. `bondy.error.conflict`: an export or import requested while another one runs. `bondy.error.not_found`: an update or a removal of a group that does not exist, and `bondy.cluster.leave` for a node that is not a member. `bondy.error.unavailable`: `bondy.cluster.leave` refused because a remaining member did not answer or is not ready (`details.reason`, `details.members`); the error is transient. `wamp.error.invalid_argument`: a pagination cursor that the registry procedures (`bondy.registration.*`, `bondy.subscription.*`) refuse, as `bondy.alarm.history` already answered.
* `rebar3 dialyzer` no longer reports calls from `bondy_wamp` into `bondy_cbor` as unknown.
* Forwarding a CBOR payload to a CBOR peer no longer re-reads the payload for each receiver.
* A JSON or CBOR payload from a bridge or a retained message is checked as WAMP ingress checks one. A malformed one is dropped with a warning; before, a malformed relayed PUBLISH closed the bridge connection.
* JSON floats are written in the shortest exact form, as OTP `json` does. Before, floats of 1.0e238 or more raised an error, closing the receiving JSON peer's connection, and small floats became `0.0`. Applies to all JSON Bondy Connect writes, including the SDK, HTTP connector, MCP and signed JWTs.
* `bondy_wamp`: `{wamp_binary, true}` in the `wamp` app env no longer makes every JSON encode raise `function_clause`.
* A Payload Passthru Mode message whose payload is not one binary argument is refused at ingress in every serializer, as it was for msgpack; before, a JSON or CBOR one disconnected receivers using another serializer. The same check applies to bridge and retained messages. An INVOCATION or EVENT takes its `ppt_*` attributes only from its CALL or PUBLISH, not from an earlier progressive-input chunk or a bridge frame's internal fields.
* A message holding a term the receiver's serializer cannot write (for example an integer outside 64 bits for msgpack, or a pid from an `erl` peer) no longer closes the receiver's WebSocket or RawSocket connection. It is refused like an oversized message, with ERROR `wamp.error.invalid_payload` for the caller, and counted in `bondy_wamp_dropped_total{reason="unencodable"}`.
* A publication's payload was converted once per subscriber whose serializer differs from the publisher's. When ten or more subscribers on a node share a serializer, the payload is now converted once for all of them.
* `bondy.cert_manager.set_client_auth` accepted an invalid `verify` or `fail_if_no_peer_cert` (for example `"VERIFY_PEER"`), dropped it, and answered ok, which could turn client-certificate checking off. It now refuses an unknown key or value, `fail_if_no_peer_cert` without `verify_peer`, `verify_peer` without a client CA, a `cacertfile` that cannot be read or decoded, and a listener that is not TLS, and keeps the previous settings. `bondy.cert_manager.rotate_listener` now refuses a certificate and key that do not belong together, or that cannot be decoded, instead of installing them. Every `bondy.cert_manager` procedure that takes a listener answers `bondy.error.not_found` for an unknown name, instead of an internal error.
* `bondy.cert_manager.set_client_auth` answered ok, but new connections kept the listener's previous client-certificate settings, and after `bondy.cert_manager.rotate_listener` clients that send no server name (SNI) kept the previous certificate. Both now apply to new connections when the call returns: the listener reopens its listening socket, keeps open connections, and refuses new ones for that moment. Settings the listener cannot open with are refused before anything changes. If the socket cannot reopen for another reason, the call answers `bondy.error.unavailable`, keeps the new settings, and the listener stays suspended until `bondy.listener.resume`. A change to a listener that is not running applies when it starts. A change lasts until the node restarts, or until the listener's supervisor gives up and restarts it.
* `bondy.realm.grants`, `bondy.group.grants` and `bondy.user.grants` list every grant the same way, with its role in the realm listing, and revoking a listed grant removes that grant. The grant on the empty URI was listed as `"any"` and a grant on `any` as the empty URI, so revoking one removed the other. The empty URI is now listed as `""`, also in the grants an OAuth2 token carries. A refused grant or revoke request names its reason instead of answering `bondy.error.missing_required_value`.
* `bondy.grant.create` and `bondy.grant.revoke` accept `all` in a `roles` list, alone or with other roles, as the reference describes; it was refused with `bondy.error.invalid_data`. The roles `group/all` and `group/anonymous`, as `bondy.realm.grants` lists them, now name those groups: `group/all` was refused with `bondy.error.internal_error`, and a grant or revoke on `group/anonymous` answered ok but changed nothing.
* Deleting a group wrote every other group of the realm again and announced each with `bondy.group.updated`, the deleted group included, and failed halfway if any group had a parent that no longer existed. It now writes and announces only the groups whose parents change, and only those can still fail on a parent that no longer exists. `bondy.group.add_group(s)` and `bondy.group.remove_group(s)` that leave a group's parents as they were write and announce nothing.
* `bondy.group.add`, and `bondy.source.add` for `all` or `anonymous`, stored data under a realm that did not exist, which a realm created later with that URI inherited; they and `bondy.user.add` now answer `wamp.error.no_such_realm`. A refused `bondy.realm.create` still created the realm, without the data after the refusal; it now leaves nothing. A create on a URI that still holds groups, users, sources or grants answers `bondy.error.conflict`; `bondy.grant.revoke` and `bondy.source.delete` now work on such a URI, so they can be removed.
* The `bondy.export.*` topics published the file path as a list of integers; they now publish it as a string.
* `bondy.export.create`, `bondy.export.import` and `bondy.export.status` accepted a path that is not text, which could crash the export server (`bondy.error.internal_error`) and stop any export or import in progress; they now answer `bondy.error.invalid_value`.
* `bondy.export.status` and `bondy.backup.status` for a file that does not exist answered `bondy.error.internal_error`; they now answer `bondy.error.not_found`.
* `bondy.export.status` and `bondy.backup.status` on a file that is not an export answered `bondy.error.internal_error`; they now answer the file with `status` `invalid_format`. A file whose header has no version, or an export version this node cannot import, now answers `invalid_format` too (it answered `ok`, and import refused it). On a directory they answer `bondy.error.invalid_value`.
* Every realm now has the groups `resource_owners` and `api_clients`, and loading an API Gateway specification no longer writes them. They were written only where the specification was loaded, so `bondy.oauth2.client.add` and `bondy.oauth2.resource_owner.add` answered a refusal in other realms, and a specification loaded into a child realm hid its prototype's group of that name. A group stored with either name takes precedence.
* `bondy.group.add_group(s)`, `bondy.group.remove_group(s)`, `bondy.user.add_group(s)` and `bondy.user.remove_group(s)` that were refused logged a warning with a stack trace; they now answer the error without it. `bondy.group.delete` when a member of the group can no longer be updated answered `bondy.error.internal_error`; it now answers `wamp.error.no_such_role`.
* Security: on a TLS listener whose certificate file holds a chain, client certificates were checked against the server's own chain instead of the configured client CAs on handshakes with a server name (SNI). The configured client CAs are now the only trust store for client certificates.
* `bondy_wamp_dropped_total{reason="payload_size_exceeded"}` now also counts refused RESULT, ERROR and INVOCATION messages, not only EVENTs.


## 1.2.1

### Fixes
* `bondy_rpc_promise_timeouts_total` counted every expiry of a pending call, including an expiry that Bondy answers with a new attempt for a call that set `_retries`, and each wait of such a call that found no callee. On a workload that uses `_retries` the counter was higher than the number of timeouts callers received. It now counts only the calls that Bondy ends with `wamp.error.timeout`.
* `bondy_oplog_sync_scheduler_load` read `0` while `db.oplog.aae.load_adaptive` was off, which is the default, so the gauge could not show how close a node runs to `db.oplog.aae.load_run_queue_threshold` before the setting is turned on. The anti-entropy scheduler now samples the load on every tick. The setting still decides alone whether the scheduler yields to load.
* A node that restarted while its peers were busy could take minutes to rebuild its routing table, and for that time it reported ready and answered calls to procedures registered on other nodes with `wamp.error.no_such_procedure`. The snapshot transfers (bootstraps) that rebuild the table had to fit under `db.oplog.aae.max_concurrency`, and the live sync sessions of the shards exempt from that limit kept it full. Bootstraps now have their own limit, the new option `db.oplog.aae.bootstrap.max_concurrency` (default `4`, `0` stops new bootstraps), and `db.oplog.aae.max_concurrency` no longer applies to them. A node can therefore run up to that many sync sessions above `db.oplog.aae.max_concurrency` while it recovers. The `[bondy_oplog, sync_scheduler, bootstrap_capped]` telemetry event no longer carries the `node_current` and `node_cap` measurements.
* A node that restarted rebuilt its cross-node routing table once for every batch of 64 entries it received from a peer, where one pass per shard was needed, and on each pass it wrote again every routing entry it owns. With about 30,000 entries in a 3-node cluster, a restarted node did 469 passes over 9 minutes and 4.5 million writes that were replicated to the other nodes, and for that time it applied routing changes from its peers late. A snapshot transfer now announces each table once, when the whole transfer for a shard has been written. A transfer that fails part-way still announces, because the entries written before the failure were replaced.
* With `db.oplog.aae.load_adaptive` on (it is off by default), a node whose load was at or above `db.oplog.aae.load_run_queue_threshold` did not start snapshot transfers (bootstraps), so a node that restarted while busy rebuilt no routing table for as long as the load lasted. Bootstraps are no longer deferred by this setting. Known limitation: every shard that a Bondy node starts backs the authentication fence, and the scheduler does not throttle, defer or cap the live syncs of such a shard. On a Bondy node `db.oplog.aae.live_sync`, `db.oplog.aae.live_sync.max` and `db.oplog.aae.load_adaptive` therefore have no effect, and `db.oplog.aae.max_concurrency` does not limit how many live syncs run; it only sets the size of the batch each session pulls. The `[bondy_oplog, sync_scheduler, bootstrap_load_deferred]` telemetry event is no longer emitted, and its counter is no longer exported.
* A node served every snapshot transfer (bootstrap) its peers asked for, with no limit, so many nodes recovering at once could all load the same node. A node now serves at most `db.oplog.aae.bootstrap.serve.max_concurrency` transfers at a time (new option, default `8`, `0` serves none). A node that asks for one more is refused and asks again after its retry backoff; refusals are counted in the new metric `bondy_oplog_bootstrap_serve_refused_total`. A transfer whose asking node stopped counts until it expires, 60 s after its last request. A node whose transfer fails now tells the serving node at once, so the serving node no longer keeps that transfer open for those 60 s.
* A graceful stop waited for the whole of `shutdown.grace_period` (default `30s`) before the node went down, also when it had no client connected or every client had already disconnected. The stop now ends the wait when the last client connection closes and, in a cluster, the nodes it is connected to hold the removal of its registrations and subscriptions. `shutdown.grace_period` is the longest it waits: connections still open at that time are closed, as before.

## 1.2.0

### Action required
* A node that runs 1.2 cannot go back to an earlier release. 1.2 upgrades the storage engine (leveled), and from its first start a node writes stored data in a format that earlier releases cannot read. Before you upgrade, take a logical export (`bondy.export.create`). To go back, deploy a new cluster on the earlier release and import the export; it holds nothing written after you took it.

### Fixes
* A `bondy.*` call whose realm argument was not the session's realm got `wamp.error.not_authorized` with a description that showed the session's realm as the realm the call targeted, and never the realm the caller sent. A realm sent as an Erlang charlist (`"com.example"`) instead of a binary (`<<"com.example">>`) looked the same as a correct call. The description now shows the realm received, as an Erlang term so its type is visible, and the error's `details` carry it as `requested_realm_uri`. A call to a procedure that only the master realm may use now says only that, instead of describing both refusals in one sentence.
* A request to the Admin API or to an API Gateway `oauth2` path with no `Authorization: Bearer` header, or with a bearer value that is not a JWT, got `401` with an `internal_error` body and a `trace_id` that matched no log entry. The body now names the refusal as `bondy.error.token_invalid`.
* The `WWW-Authenticate: Bearer` challenge of a `401` follows RFC 6750 on the Admin API, API Gateway `oauth2` paths, the credential-verification endpoints and the MCP endpoint. A request that presented no bearer token gets `Bearer realm="<realm>"` with no error. A presented token that is refused gets `error="invalid_token"`. Before, the gateway sent Bondy's own error code (for example `error="invalid_credentials"`) together with non-standard `message` and `description` parameters, the verification endpoints sent `invalid_token` also when no credential was presented, and MCP sent a bare `Bearer` with no parameters. A gateway `401` caused by a token for a realm that does not exist now carries the challenge; before, it had none. The `Cookie`, `Basic` and `ApiKey` challenges do not change.
* Bondy ignored the maximum message length a RawSocket client announces in its handshake (TCP, TLS and Unix socket listeners), and sent it messages of any size. The WAMP specification forbids this, and a client that enforces its limit closes the connection. Bondy now never sends such a client a message larger than its limit:
  * An EVENT is dropped for that subscriber only, and counted in `bondy_wamp_dropped_total{reason="payload_size_exceeded", family="event"}`. Other subscribers still get it.
  * A RESULT, or a callee's ERROR, gets to the caller as ERROR `wamp.error.payload_size_exceeded` instead.
  * A progressive RESULT ends the call: the caller gets the results before it, then ERROR `wamp.error.payload_size_exceeded` and nothing more, and the callee is interrupted.
  * An INVOCATION is not sent to the callee, and the caller gets ERROR `wamp.error.payload_size_exceeded`. For a progressive call whose callee already has earlier input, the callee is interrupted and gets none of the later input.

  WebSocket and HTTP clients announce no limit, so nothing changes for them.
* A URI that ended in a newline (`com.example.thing\n`) passed validation under every rule, `strict` included, so a topic, procedure, realm or grant could carry one and differ from the same URI without it. Such a URI is now refused, like one with any other control character, and a message that carries it gets the reply any invalid URI gets. URI validation is also several times faster.

## 1.1.0

### Action required
* A node refuses to start when `bondy.conf` sets a key that this release does not read: a renamed key, a removed key or a typo. The error names each such key and the closest key the release knows. Earlier releases ignored such a key without a word, so its setting silently stayed at the default. Check your `bondy.conf` with `scripts/migrate_conf.escript check` before you upgrade.
* The `db.*` keys of `bondy.conf` are grouped by the component they configure, so most of them have a new name. A node refuses to start on a `bondy.conf` that still uses an old name, and the error names the new key. Before you upgrade, run `scripts/migrate_conf.escript check <path>/bondy.conf` from this repository: it lists every old key with its new name, and `migrate` writes the converted file. The renames:
  * `db.aae`, `db.aae.*` → `db.oplog.aae`, `db.oplog.aae.*`
  * `db.wal.*` → `db.oplog.wal.*`
  * `db.pack_auto_seal_bytes` → `db.oplog.pack.auto_seal_bytes`
  * `db.pack_seal_mode` → `db.oplog.pack.seal_mode`
  * `db.gc_interval` → `db.oplog.heap_gc.interval`
  * `db.gc_heap_delta` → `db.oplog.heap_gc.delta`
  * `db.gc_max_concurrency` → `db.oplog.compaction.max_concurrency`
  * `db.frontier.hole_alarm` → `db.oplog.frontier.hole_alarm`
  * `db.drain.stall_alarm` → `db.oplog.drain.stall_alarm`
  * `db.reclaim`, `db.reclaim.*` → `db.oplog.reclaim`, `db.oplog.reclaim.*`
  * `db.origin_retirement`, `db.origin_retirement.*` → `db.oplog.origin_retirement`, `db.oplog.origin_retirement.*`
  * `db.journal_trim_interval` → `db.leveled.journal.trim_interval`
  * `db.primary_scan_limit` → `db.index.primary_scan_limit`

  The keys under `db.main.*`, `db.registry.*` and `db.leveled.*` keep their names. Values, units and defaults do not change.

### Changes
* New `bondy.conf` keys tune the reclamation of a durable table's anti-entropy tree, which 1.0.2 could set only in the application environment: `db.oplog.pack.gc.interval` (default `1h`), `db.oplog.pack.gc.growth_factor` (default `2`, at least 2) and `db.oplog.pack.gc.min_records` (default `10000`). See `doc/guides/configuration/database_options.md`.

## 1.0.2

### Fixes
* The pages a durable table's anti-entropy tree no longer used were reclaimed at most once an hour, and never in a node's first hour after boot, while they grow with every write. A burst of writes, such as a restore or a re-sync, could fill the data volume under `bondy_db/mst` before the first reclamation, and a node that then restarted onto the full volume could not open its storage. Reclamation now also runs once a shard's tree has doubled since the last one, so the space it holds follows the write volume instead of the clock.

## 1.0.1

### Action required
* `oauth2.refresh_token.limit` is a whole number of tokens, 1 or more. It used to accept a size, so `25KB` meant 25600 tokens and `0` was accepted. A `bondy.conf` that writes the key with a unit suffix, or as `0`, now stops configuration generation at boot with an error naming the key; write the number of tokens instead. The default, 25, is unchanged.
* The Admin API needs an OAuth2 bearer token from the master realm on every listener that carries `admin_api` (port 18081 by default), and answers `401` without one. Since the master-realm hardening it answered `403` to every request; a deployment that granted `anonymous` again on the master realm to use it served administration without credentials. To use it over the network, add `oauth2` to the master realm's `authmethods` and an `oauth2` source for your administrators' network, then get tokens from `/oauth/token` on the same listener. The internal socket `<platform_runtime_dir>/bondy_admin.sock` needs no token. See [Authenticating to the Admin API](doc/guides/configuration/listeners.md#authenticating-to-the-admin-api).
* `bondy.user.update` (`PUT /realms/:realm_uri/users/:id`), `bondy.oauth2.client.update` (`PUT /realms/:realm_uri/clients/:id`) and `bondy.oauth2.resource_owner.update` (`PUT /realms/:realm_uri/resource_owners/:id`) reject a `password` or `client_secret` with `wamp.error.invalid_argument` (HTTP 400). They used to return success, leave the credential unchanged and close the user's sessions. Set a password or client secret with `bondy.user.change_password` (`POST /realms/:realm_uri/users/:id/change_password`).
* On a realm with security enabled, sources now apply to an OIDC user Bondy holds no user record for, which is the case when the provider does not set `auto_provision`. This covers a WAMP session opened with the ticket cookie, an API Gateway `oidc` path and the Admin API's cookie path. Such a user used to be admitted from any address, whatever the realm's sources said. Add sources that allow `oidcrp` and `cookie` to `all` from the networks your OIDC users connect from, for example `{"usernames": "all", "authmethod": "oidcrp", "cidr": "0.0.0.0/0"}` and the same with `cookie`. Without them, the WAMP session is refused and the HTTP request gets `401`. A source that names users cannot cover such a user, because it requires the users to exist. See *Source* on developer.bondy.io.
* The credential verification route (`<base_path>/oidc/verify`, `<base_path>/oauth/verify`) now applies the realm's `authmethods` and sources, as a WAMP session does. Each credential is checked under its own method: `oidcrp` for a ticket the OIDC login flow issued, `ticket` for any other ticket, `oauth2` for an access token. A credential sent in the ticket cookie also needs `cookie`. A realm whose verify route answered `200` needs those methods among its `authmethods` and sources allowing them. The route sees the reverse proxy's address unless the listener trusts the proxy's forwarding headers (`proxy_protocol.trusted_proxies`), so either forward the client's address from a trusted proxy or write the source for the proxy's address. See [Verifying Credentials over HTTP](doc/guides/security/verifying_credentials_over_http.md#what-is-verified).

* `cookie` in a realm's `authmethods` and sources now means what it means in the WAMP specification: a credential may arrive in a cookie. The OIDC credential has its own method, `oidcrp`, which Bondy did not check before. A ticket the OIDC login flow issued needs `oidcrp`, a ticket from `bondy.ticket.issue` needs `ticket`, and either one sent in the ticket cookie also needs `cookie`, each with a source that allows it. This applies to WAMP sessions opened with the cookie, API Gateway `oidc` paths, the Admin API and the verify route. A ticket from `bondy.ticket.issue` sent in the cookie used to be admitted under `cookie` alone. For now, `cookie` still admits an OIDC ticket that `oidcrp` does not, and Bondy logs the warning "The realm admitted an OIDC credential through the 'cookie' method" once per realm on each node; a later release removes this. Add `oidcrp` to the realm's `authmethods` and a source that allows it, for example `{"usernames": "all", "authmethod": "oidcrp", "cidr": "0.0.0.0/0"}`.
* The OIDC login applies the same check before it issues the ticket cookie: the realm must admit `oidcrp` (or, for now, `cookie`) for the user from the client's address. Otherwise the callback (`<base_path>/oidc/<provider>/callback`) answers `403` with `no_authmethod`, and `auto_provision` creates no user. It used to issue the ticket whatever the realm's methods and sources said.

* `security.oidc.providers.enabled`, `security.oidc.providers.<id>.login_path` and `security.oidc.providers.<id>.redirect_path` are removed. Nothing read them: OIDC providers are configured on the realm, in `info.oidc_providers`, and the login and callback routes come from the API Gateway specification. A node that still sets them boots and ignores them; `scripts/migrate_conf.escript check` lists them. Delete them from `bondy.conf`.
* MCP requests to a realm with security enabled matched the realm's sources against the socket peer, ignoring the listener's `proxy_protocol` settings. Behind a trusted proxy (`proxy_protocol.trusted_proxies`), sources now match the client address the proxy forwards, as on the API Gateway and Admin API. With `proxy_protocol.mode = strict`, a request from a trusted proxy that forwards no client address is answered `403`, as on the API Gateway. A realm whose sources admitted the proxy's address for MCP callers needs sources for the clients' networks instead.

### New Features
* The Admin API also accepts the master realm's OIDC ticket cookie, from a request without an `Authorization` header, when the master realm's `authmethods` include `cookie` and a source allows it from the client's address. Requests other than `GET`, `HEAD` and `OPTIONS` need the CSRF token in `x-csrf-token`. The login endpoints come from an API Gateway specification bound to the master realm with the `oidc` scheme. See [Authenticating to the Admin API](doc/guides/configuration/listeners.md#authenticating-to-the-admin-api).
* An API Gateway path whose specification declares the `oidc` security scheme now authenticates with the realm's OIDC ticket cookie (`bondy_ticket_<realm_uri>`), the way a WAMP session opened with that cookie does: the realm's `authmethods` must include `cookie`, and the ticket's scope and issuer must match the realm. A request other than `GET`, `HEAD` or `OPTIONS` must also send the `bondy_csrf_<realm_uri>` cookie's value in `x-csrf-token`, or gets `403`. Such paths used to answer `500` to every request.
* The `bondy_auth_fence_closed` alarm (critical) is raised when the authentication freshness fence has refused every new authentication for longer than `db.aae.fence.alarm` (default `5m`, `0` disables), and cleared when it admits again. It does not affect readiness. See [Database options](doc/guides/configuration/database_options.md).
* `bondy.export.import` (and its alias `bondy.backup.restore`) takes `dry_run`: with `{"filename": ..., "dry_run": true}` it reads the whole file as an import does, converts each record as the import would, and writes nothing. `bondy.export.status` with the filename of the file being imported, or of the last one imported, now adds an `import` report: the outcome, the records read, the records written per table (for a dry run, those it would write), the records skipped per reason, and the unreadable bytes. The report is updated after every write, so after a failed import it shows what was written. See *Export & Backup* on developer.bondy.io.
* Alpine Linux images are published again, for `linux/amd64` and `linux/arm64`, as `<version>-alpine` (`leapsight/bondy-connect:1.0.1-alpine`, `ghcr.io/bondy-io/bondy-connect:1.0.1-alpine`). The image without a suffix, and `latest`, stay on Debian.

### Fixes
* On an API Gateway `oidc` path of a realm with no OIDC providers configured, including one whose providers were removed by a realm update, `/oidc/login` answered `500`; it now answers `404` with `unknown_provider`. `/oidc/logout` with an OIDC ticket cookie from such a realm also answered `500`; it now clears the cookies and redirects. `/oidc/login` and the `/oidc/<provider>/callback` path of a realm deleted while its route was still mounted answered `500`; they now answer `404` with `no_such_realm` (`wamp.error.no_such_realm`).
* `bondy.user.enable` and `bondy.user.disable` answered `bondy.error.internal_error` for a username the realm does not hold. They now answer `wamp.error.no_such_principal`, as `bondy.user.update` does. `bondy.user.is_enabled`, `bondy.user.add_alias` and `bondy.user.remove_alias` already answered `wamp.error.no_such_principal` for such a name, but each call also logged a warning with a stack trace. They no longer log it, and neither does `bondy.user.add_alias` for a user linked to an SSO realm that no longer holds the user.
* A reserved user or group name, such as `all` or `anonymous`, got `bondy.error.internal_error` from `bondy.user.update`, `bondy.user.delete`, `bondy.user.enable`, `bondy.user.disable`, `bondy.group.update`, `bondy.group.delete`, `bondy.oauth2.client.update`, `bondy.oauth2.client.delete`, `bondy.oauth2.resource_owner.update` and `bondy.oauth2.resource_owner.delete`, and `anonymous` got it from `bondy.user.add_alias`. These calls now answer `bondy.error.invalid_value`, as `bondy.user.add` and `bondy.group.add` already did.
* An OIDC provider kept the realm's first `issuer` and `allow_unsafe_http` until the node restarted. After a change to the realm's `oidc_providers`, or after the realm was deleted and created again with the same URI, logins on that node still went to the old issuer. Each node also kept fetching the provider's metadata after the realm was deleted. A change now takes effect at the provider's next use on each node, and deleting a realm stops its providers' work on every node.
* `bondy.user.remove_alias` (`DELETE /realms/:realm_uri/users/:id/aliases/:alias`) deleted the name it was given even when the user did not hold it, and answered success. Naming another user's alias removed that alias from its owner; naming another user's username deleted that user's record. A name the user does not hold is now left with its holder, and deleting a user clears only the aliases it holds. If this call was ever made with a name the user did not hold, check that the aliases and users it named still exist.
* With `security.rate_limit` enabled, requests that authentication refused were not throttled: a flood of missing or invalid bearer tokens on API Gateway and Admin API routes, or of bad client credentials on `/oauth/token`, got `401` without limit. The `http` class (API Gateway and Admin API routes) and the `auth` class (the OAuth2 endpoints) are now charged before authentication, so these requests count and get `429` once the budget is spent. Authenticated requests are charged once, as before.
* `bondy.user.remove_group`, `bondy.group.add_group`, `bondy.group.add_groups` and `bondy.group.remove_group` stored the change and then answered `bondy.error.internal_error`. They now answer an empty result, as the other membership procedures do. A client that treated the error as a failed call and retried, or reported it, can stop.
* A source naming a user, and a permission granted to the user by name, did not apply to the user's OIDC ticket cookie when the IdP's spelling of the authid differed in case from the stored, casefolded username. This affected WAMP sessions opened with the cookie, API Gateway `oidc` paths and the Admin API. The stored username is now the caller's authid.
* Setting `security.oidc.providers.<id>.issuer` made configuration generation fail: cuttlefish stopped with an error in the `security.oidc.providers` translation and wrote no configuration for any key. The key now generates. A `security.oidc.providers.<id>` entry without `issuer`, an http or https URL with a host, or without `client_id` is left out, and the configuration generator prints a warning naming it when the node starts. These keys are reserved for a node registry of OIDC providers and this release does not use them.
* An API Gateway path whose specification declares the `basic` or `api_key` security scheme answered `500` to every request. Bondy does not enforce these schemes, so such a path now answers `401` with `wamp.error.authentication_failed`, and still never serves the request.
* An `Authorization: Bearer` value that is not a JWT got `400` and an error report with a stack trace, on API Gateway `oauth2` paths and on the Admin API. It now gets `401`. WAMP `oauth2` authentication with such a token logged an error report and failed with `internal_error`; it now fails as an invalid grant, without the report.
* On an API Gateway `oidc` path and on the Admin API, the CSRF token was checked against the CSRF cookie paired with the first ticket cookie the browser sent, which could belong to another realm. A browser signed in to several realms could therefore get `403` on a valid request. The token is now checked against the pair of the realm whose ticket cookie authenticated the request.
* A user whose password was stored before the 1.2 password format (`1.0` or `1.1` records, as a legacy backup import carries them) was offered WAMP-CRA, and the challenge crashed the connection. Such a password now serves the `password` method and the OAuth2 password grant only; changing it stores the current format, which WAMP-CRA and WAMP-SCRAM accept.
* A refused WAMP authentication is logged at `info` as "WAMP authentication failed", with the reason, the authid, the method being answered and the requested methods; the realm and source IP are in the log metadata. The client still receives the generic `wamp.error.authentication_failed`.
* Partisan 6.3.2. A node that crashed and returned on a new address, such as a Kubernetes StatefulSet pod recreated with a new IP, left its previous address in the cluster membership, and every node kept retrying it. The previous address is now pruned, and the returning node is not reported down when it is. See the [Partisan changelog](https://github.com/lasp-lang/partisan/blob/v6.3.2/CHANGELOG.md).
* The master-realm hardening warnings and the default admin password warning no longer contain internal review identifiers ("(D-1)", "(D-2)"). A log alert that matched them needs updating.
* The warning that the master realm `admin` user still has the legacy password `bondy-admin` said to rotate it with `security.admin_user.password`. That key only sets the password when the master realm is created, so it has no effect on an existing install. The warning now says to call `bondy.user.change_password`.
* The Admin API on the internal `admin_local` Unix socket ran every request as `anonymous`, which a hardened master realm refuses, so it answered 403 to everything. Requests on that socket now act as the local operator (authid `<admin_local>`) and are not subject to RBAC: only the node's Unix user and root can open the socket (mode 0600). It stays usable after every master-realm administrator is deleted or loses their grants. No other listener, including an operator-defined Unix socket listener, gets this mode.
* Importing a backup whose last record was cut short, for example by an interrupted copy, failed with `function_clause` after reading the whole file. The records before the cut were written, but the legacy OAuth2 refresh tokens were not, because they are written at the end. The import now skips the unreadable bytes, counts them in `bad_bytes` in the import report and the `Import finished` log, and imports every complete record, refresh tokens included. A node that ran such an import can import the same file again.
* `bondy.export.status` with the filename of one file while an import of another ran answered `{error, {name_already_open, log}}`. It now reads the file's header.
* An import of the current export format counted an entry for a table the node does not provision, and a term that is not an entry, as read only. Both now count as skipped, under `{table_not_provisioned,<table>}` and `unknown_term`.
* An HTTP request resolves the client's source IP for rate limiting only when a rate limit applies to it (`security.rate_limit`, the listener's `rate_limit` or the realm's `rate_limit`). With rate limiting off, the throttle check skips the proxy-protocol lookup.

## 1.0.0

### Action required
* The release and its start script are named `bondy-connect`: run `bin/bondy-connect` in place of `bin/bondy`, and the tarball is `bondy-connect-1.0.0.tar.gz`. The Docker images start `bondy-connect foreground`. The `/bondy` paths, node names, `BONDY_*` environment variables and `etc/bondy.conf` are unchanged.
* Images are published as `leapsight/bondy-connect` on Docker Hub and `ghcr.io/bondy-io/bondy-connect` on GHCR, and the repository is `github.com/bondy-io/bondy-connect`. Update image references and git remotes. The `leapsight/bondy` and `ghcr.io/bondy-io/bondy` images stay pullable but receive no new tags.
* Upgrading from `1.0.0-rc.65` (or previous versions) requires a new cluster: PlumDB data is not readable by this release. See the [migration guide](doc/guides/configuration/migrating_from_1.0.0-rc.65.md).
* A single-node deployment must set `cluster.enabled = off`; with `on` and no other member, compaction, reclamation, origin retirement and the authentication freshness fence hold. See [Clustering](doc/guides/configuration/clustering.md#running-a-single-node).
* Listeners are declared under `listeners.$name.*`; the fixed per-scheme listener keys are removed, and every enabled `tls` listener must state its certificate. See [Listeners](doc/guides/configuration/listeners.md#migrating-from-the-pre-10-keys).
* `listeners.$name.linger.timeout` is in seconds; a value written with a unit suffix changes meaning (`scripts/migrate_conf.escript check` reports it). See [Listeners](doc/guides/configuration/listeners.md).
* Renamed or removed `bondy.conf` keys: `wamp.transport_queue.*` → `wamp.http_transport.*`; the global `wamp.{websocket,sse,longpoll}.*` blocks, the thirty `wamp.broker.*`/`wamp.dealer.*` feature keys, `wamp.dealer.pattern_based_registration`, `wamp.broker.pattern_based_subscription`, `store.*`, `oplog.core.scan_max_concurrency` and `db.compaction.peer_timeout` are removed; `rpc_gateway.*` is `http_connector.*`. `scripts/migrate_conf.escript` reports and rewrites them.
* `advanced.config` stanzas for the router move from `{bondy, …}` to `{bondy_router, …}`, and remote-console module names changed. See the [migration guide](doc/guides/configuration/migrating_from_1.0.0-rc.65.md).
* A custom `bondy_oplog_cache_adapter` must implement `ticket/1` and `fill/5` in place of `put/4`.
* An API Gateway specification with a key the parser does not know is refused, at the host, version, path, method, action and response levels, in `defaults` and in a security scheme; a misspelt key used to be dropped and its default applied. A security scheme's `scopes` is refused: the gateway checks no OAuth2 scope.
* The `wamp.registration.*`, `wamp.subscription.*`, `wamp.session.get` and `wamp.reflection.*` procedures take the arguments the WAMP specification gives and read the caller's realm; none takes a realm argument. A client that named the realm as the first argument drops it, and a master-realm session that read another realm calls the realm-first `bondy.*` procedure instead: `bondy.registration.get`, `bondy.registration.list_callees`, `bondy.registration.count_callees`, `bondy.subscription.get`, `bondy.subscription.list_subscribers` and `bondy.subscription.count_subscribers` are new for this. `wamp.registration.match` returns one id; `wamp.registration.get` and `wamp.subscription.get` take no `details` argument.
* `bondy.registration.callee.list`, `bondy.user.change_password` and `bondy.source.match` require the realm as their first argument: each also takes an optional trailing argument, so an omitted realm made a call readable two ways.
* The Admin API's `/realms/:realm_uri/registrations_summary` and `/realms/:realm_uri/subscriptions_summary` are removed; `/realms/:realm_uri/registrations` and `/realms/:realm_uri/subscriptions` list every id with its match policy.
* The `wamp_call` action's `retry_timeout` is removed. Its `retries` becomes the CALL option `_retries` when the action's `options` set none, so the dealer retries only a registration that set `_idempotent`.
* `REGISTER.Options.invoke` takes only the WAMP invocation policies (`single`, `roundrobin`, `random`, `first`, `last`): `jump_consistent_hash`, `queue_least_loaded`, `queue_least_loaded_sample` and their short names `jch`, `qll` and `qlls` are refused. The `_routing_key` option of CALL, CANCEL and PUBLISH is removed; a partitioned CALL names its key with `rkey`.

### New Features
* New storage and replication stack replacing PlumDB/RocksDB: `bondy_db` on `bondy_oplog` and the vendored `bondy_mst`. See [Database architecture](doc/guides/architecture/db_architecture.md) and [Database options](doc/guides/configuration/database_options.md).
* Op-based CRDT convergence per table, with per-cell hybrid logical clocks. See [Convergence](doc/guides/database/convergence.md).
* Deletion with causal-stability tombstone reclamation and origin retirement, both on by default. See [Deletion and reclamation](doc/guides/database/deletion_and_reclamation.md) and [Reclamation options](doc/guides/configuration/reclamation_options.md).
* Authentication freshness fence (`db.aae.fence.*`). See [Database options](doc/guides/configuration/database_options.md).
* Replicated security reactions: a credential change or user deletion on one node closes the user's sessions on every node; the `[bondy, aae, merge_conflict]` event. See [Replicated security state](doc/guides/security/replicated_security_state.md).
* Group membership stored as one replicated fact per (user, group).
* Summary-based registry routing (RIB). See [Registry routing](doc/guides/router/registry_routing.md).
* Progressive Call Results and Progressive Call Invocations, including across cluster nodes. See [Progressive call results](doc/guides/router/progressive_call_results.md) and [Progressive call invocations](doc/guides/router/progressive_calls.md).
* `CALL.Options._deadline` caps a whole call. See [WAMP features](doc/guides/router/wamp_features.md).
* Optional encryption at rest of realm private keys (`security.master_key.*`, off by default). See [Realm key encryption](doc/guides/security/realm_key_encryption.md).
* HTTP/2 on every `http` listener. See [Listeners](doc/guides/configuration/listeners.md#http-versions).
* Operator-defined listeners (`listeners.$name.*`), validated at boot. See [Listeners](doc/guides/configuration/listeners.md).
* `bondy.listener.suspend` and `bondy.listener.resume` take a node out of rotation and back. See [Listeners](doc/guides/configuration/listeners.md#taking-a-node-out-of-rotation).
* `scripts/migrate_conf.escript` checks and rewrites a `bondy.conf`. See [Checking your configuration](doc/guides/configuration/checking_your_configuration.md).
* One error payload for every transport. See the [error catalogue](doc/guides/reference/error_catalogue.md).
* `cluster.enabled = off` runs a node without clustering; it compacts and reclaims on its own frontier. New error `bondy.error.cluster_disabled` (`K004`). See [Clustering](doc/guides/configuration/clustering.md).
* `CALL.Options._retries` asks the dealer to retry a call that got no answer, when the registration is `_idempotent`, until the call's `_deadline` or `_retries + 1` timeouts. `bondy_connect_sdk` waits for the whole window.
* The API Gateway `forward` action retries a request that got no response when its method is idempotent.

### Security
* Inbound rate limiting (`security.rate_limit.*`, off by default). See [Load regulation and rate limiting](doc/guides/configuration/load_regulation_and_rate_limiting.md).
* Forwarding headers are honoured only from a trusted proxy. See [Listeners](doc/guides/configuration/listeners.md#proxy-protocol-and-forwarded-headers).
* A node with peer discovery enabled refuses to start on an insecure cluster peer plane unless `cluster.tls.allow_insecure = on`. See [Cluster peer plane](doc/guides/security/cluster_peer_plane.md).
* Fixed ticket scope normalisation on decode, so stored tickets are found by lookup.
* A revoked ticket kept authenticating under the default `security.ticket.allow_not_found = on`. Revocation now replicates to every node, and `bondy.ticket.revoke` revokes a ticket. See [Authorization](doc/guides/security/authorization.md#ticket-revocation).
* `security.master_key.id` accepts only 0 to 65535.
* Fixed: a claim-restricted (for example OIDC) session received the grants of the user's locally stored group memberships. See [Authorization](doc/guides/security/authorization.md).
* WAMP URI validation rejects control characters, and realm URIs with NUL bytes are refused.
* Cowboy 2.18.0 and cowlib 2.19.0. See [Listeners](doc/guides/configuration/listeners.md#request-validation).
* Bridge relay full sync shipped users' password hashes; it no longer ships passwords.
* `HELLO` revealed whether a user exists; password methods now get a decoy challenge, and other methods a generic `ABORT`.
* `PUBLISH` ignored `eligible_authid`, `eligible_authrole`, `exclude_authid` and `exclude_authrole` for live and retained events.
* A realm could switch its SSO realm while its users still linked to the old one, so a token issued for one user was accepted as another. The switch is refused while linked users exist.
* An SSO user that other realms link to, and a realm that other realms use as prototype or SSO realm, can no longer be removed.

### Improvements
* Built and shipped on Erlang/OTP 29, which is now the minimum version to build. See [Runtime requirements](doc/guides/deployment/runtime_requirements.md).
* New `listeners.$name.http.*` options: `max_authorization_header_value_length`, `max_cookie_header_value_length`, `max_authority_length`, `invalid_response_headers`, `max_concurrent_streams` and `max_cookies`. See [Listeners](doc/guides/configuration/listeners.md#request-limits).
* Prometheus metrics for the storage stack, the router and the BEAM, and a bundled Prometheus and Grafana stack under `monitoring/`. See [Metrics](doc/guides/reference/metrics.md).
* `bondy_http_connector` metrics, dashboard and per-service liveness probe. See [HTTP connector](doc/guides/configuration/http_connector.md).
* `bondy_export` import writes in batches.
* `rebar3 ex_doc` builds the reference documentation again.
* Reading the cluster membership no longer blocks on Partisan's peer-service manager.
* Compaction held back by a member is reported as a trigger outcome and a "GC stalled" warning; `bondy_oplog_gc_scheduler_events_total` gains a `scheduler` label. See [Reclamation options](doc/guides/configuration/reclamation_options.md) and [Log messages](doc/guides/reference/log_messages.md).
* A refused snapshot install (`source_behind_truncation`) logs what to do. See [Clustering](doc/guides/configuration/clustering.md).
* New metric `bondy_oplog_core_range_pages_total`. See [Metrics](doc/guides/reference/metrics.md).

### Performance
* A database's shards open concurrently, and write-ahead-log recovery reads in larger chunks.
* Durable pack sealing runs off the apply path (`db.pack_seal_mode = async`, default), with a smaller seal threshold (`db.pack_auto_seal_bytes`). See [Database options](doc/guides/configuration/database_options.md).
* The in-memory registry's cell sweep resumes from its cursor instead of re-reading the whole cell directory on every batch.

### Fixes
* The bundled CA stores (certifi 2.18.0, and tls_certificate_check 1.36.0 for OTLP export) no longer trust the emSign roots Mozilla distrusted in October 2026. Bondy also trusts the OS store, so update the host's CA certificates as well.
* The Debian Docker image had no OS CA store, so an SMTP relay or SDK TLS connection without its own `cacertfile` could not verify a server. The image now installs `ca-certificates` without the emSign roots Mozilla distrusted, and the Alpine image upgrades its CA bundle.
* A grant to `all` did not reach open sessions until their cached authorization context expired (up to 5 minutes).
* Over HTTP long-poll, a router `ABORT` or `GOODBYE` never reached the client.
* A WAMP session over HTTP long-poll or SSE could receive messages out of order. See [Listeners](doc/guides/configuration/listeners.md#node-wide-http-transport-queue).
* An outbound bridge relay with no `ping` block crashed, and one with no `reconnect` block never reconnected. See [Bridge relay](doc/guides/configuration/bridge_relay.md).
* The error formatter could crash on some reasons.
* A malformed WAMP `ABORT` reason crashed the connection handler.
* Building `WWW-Authenticate` raised `badarg` for atom error codes.
* The HTTP API Gateway put raw `hackney` reasons and unrendered upstream errors into response bodies.
* HTTP long-poll errors had an empty body.
* Two WAMP-error-to-HTTP-status tables disagreed; there is one.
* `bondy_regulator` dropped its error details.
* `format_error/2` in `bondy_mst` and `bondy_registry` crashed when `error_info` had no `cause`.
* `bondy_connect_humanized:join/1` mishandled two items and a single non-iodata item.
* `?WAMP_FEATURE_NOT_SUPPORTED` expanded to `wamp.error.no_available_callee`.
* `rebar3 dialyzer` failed on a removed warning option.
* `CANCEL` was dropped when the callee was on another node. See [WAMP features](doc/guides/router/wamp_features.md).
* Cross-node calls lost their per-procedure latency metrics and checked `CANCEL` authorisation against no procedure.
* Invocations whose caller session died kept running until their timeout.
* `bondy_session_duration_seconds` and `bondy_socket_duration_seconds` recorded every observation in the lowest bucket.
* Cold boot after an unclean shutdown could lose the tail of a shared write-ahead log.
* Stopping a node destroyed its durable MST history.
* The MST pack store could persist a root before its pages.
* A freshly bootstrapped node reported divergence indefinitely.
* Re-applying the same `security` configuration at boot generated replicated writes.
* Every boot regenerated and re-replicated realm signing keys.
* Setting `listeners.$name.http.buffer.min/max` disabled dynamic buffering.
* A ping block without `ping.enabled` killed every connection on the listener.
* A TLS listener that set one security header lost its default HSTS header.
* An API Gateway specification's `host` was ignored.
* Bondy's own HTTP paths were unreachable on hosts a specification named.
* A stored specification reusing a built-in path aborted the dispatch rebuild.
* A listener naming an unimplemented carrier failed late, without naming the listener.
* `listeners.$name.linger.timeout` written with a unit suffix was read as milliseconds.
* Raw-socket and bridge-relay listeners sent no keepalive probes; a dead peer is now dropped after three unanswered probes on every protocol.
* Idle raw-socket and bridge-relay connections were never reaped.
* The raw-socket keepalive fired on the idle-reap timer and closed connections instead of probing them.
* HTTP listeners other than `admin` ran on Cowboy's `active_n` and idle-timeout defaults instead of Bondy's.
* TLS HTTP listeners sent no HSTS header.
* Bondy's own procedures and subscribers could not read JSON or CBOR payloads.
* A Payload Passthru call to one of Bondy's own procedures crashed instead of failing.
* Over CBOR, every string was sent as a byte string. See [Serialisation](doc/guides/introduction/wamp.md#serialisation).
* `bondy_connect_sdk` gave up after a router `GOODBYE`, and retried failed connections without backoff.
* An outbound bridge relay crashed on a socket error while sending its `HELLO`.
* The Kafka bridge's `encoding = erl` raised `badarg` on every message.
* The Kafka bridge's `required_acks` alias `"all"` waited for the partition leader only, and `"leader"` for every in-sync replica. `"all"` is `-1` and `"leader"` is `1`, as brod defines them.
* A write that re-created a reclaimed projection cell failed with `context_regression`.
* A member partitioned or down for longer than 30 s could lose writes to compaction. See [Convergence](doc/guides/database/convergence.md).
* A re-bootstrapping node could lose events it had compacted away.
* A re-bootstrap could leave a node missing events, or holding deleted values, while it reported itself in sync. See [Convergence](doc/guides/database/convergence.md#re-bootstrap).
* A re-bootstrapping or just-restarted replica could serve data that did not match the frontier it advertised.
* A removed set or map entry, or a disabled flag, could come back after a re-fold.
* An event held for a sequence gap could stay unapplied after a compaction.
* Two causes of needless full re-bootstraps.
* The oplog could commit `consumer.offset` past an MST root that was not durable.
* Paging through a table could stop early after a run of deleted entries.
* Reopening after a crash during a pack seal could delete the sealing file on a transient error.
* A write whose WAL writer died mid-append was reported as not written.
* `bondy_db:close_table/1` could lose index updates.
* The log line listing loaded realms printed `a, b` instead of their URIs.
* A raw-socket listener's `idle_timeout` never closed an idle connection, and a bridge-relay listener's closed live ones; both now close a connection whose peer has sent nothing for `idle_timeout`. See [Listeners](doc/guides/configuration/listeners.md).
* A bridge relay's reconnect budget ended 30 seconds after the first failure, whatever `reconnect.max_retries` said, and a send failure while forwarding or pinging stopped the client instead of reconnecting. See [Bridge relay](doc/guides/configuration/bridge_relay.md).
* Removing a running bridge relay failed and left it running.
* A bridge relay with `reconnect = off`, or one whose connect error is not retried, was restarted at once by its supervisor after every failure; about 20 failures within a minute stopped every bridge relay on the node. Such a bridge now stops and stays stopped until `bondy.router.bridge.start`. See [Bridge relay](doc/guides/configuration/bridge_relay.md#what-happens-when-the-connection-is-lost).
* A bridge relay client that the remote router refused with an ABORT restarted at once, with no backoff; about 20 refusals within a minute stopped every bridge relay on the node. A refusal now waits the next reconnect backoff in the same client. See [Bridge relay](doc/guides/configuration/bridge_relay.md#what-happens-when-the-connection-is-lost).
* An outbound bridge relay with `ping = off` crashed as soon as it connected, so its client restarted until its supervisor gave up and stopped every bridge client on the node.
* An outbound bridge relay dropped a silent connection `ping.idle_timeout` after its `idle_timeout`, and crashed on a silent connection when `idle_timeout = infinity`. See [Bridge relay](doc/guides/configuration/bridge_relay.md#idle-connections).
* A CALL whose options the load balancer refused was answered `wamp.error.no_such_procedure` instead of `wamp.error.invalid_argument`, and an ERROR the router raised for a Payload Passthru CALL copied its `ppt_*` options.
* A CANCEL in `kill` or `killnowait` mode sent INTERRUPT to a callee that had not announced `call_canceling`. Such a cancel now acts as `skip`, on the callee's node as well as locally. See [WAMP features](doc/guides/router/wamp_features.md).
* A client `ERROR` for anything other than an `INVOCATION` ends the session with `wamp.error.protocol_violation`, as the WAMP specification requires. The dealer used to answer a callee's `ERROR` for an `INTERRUPT` with an `ERROR` for the `CANCEL`, which WAMP does not define, and kept the call pending until it timed out.
* A `CANCEL` the caller may not make gets no reply and the call runs on. It used to get an `ERROR` for the `CANCEL`, which WAMP does not define, and which a client could take as the call's own result. See [WAMP features](doc/guides/router/wamp_features.md).
* A callee's `YIELD` or `ERROR` that arrived while the dealer extended the call's timeout, on a progressive call chunk or a progressive result, found no pending call and was dropped.
* A `CALL` that reused a progressive call's request id after its final chunk reached the callee as another `INVOCATION` while the callee was still working; the dealer now discards it.
* Revoking a grant from `anonymous`, or granting to `anonymous` after another role, failed with `duplicate_roles`. Master-realm hardening therefore left the anonymous `wamp.*` grant of a legacy master realm in place; it now revokes it.
* Reading the alarm list before the alarm handler was installed, or while it was being re-installed, returned an error instead of an empty list. At boot this logged "Error while reconciling retention limit alarms".
* A Kafka broker bridge action whose `partitioner.value` was neither a string nor a number passed validation and then failed in the producer for every event; validation now rejects it.
* A call from one node of a cluster to a callee bridged into another node never reached the callee: that node sent the CALL to the bridge relay without addressing the callee behind it, and the caller timed out.
* In the same case, a progressive call lost every chunk after the first, so the callee never got the final chunk and the caller timed out, and a CANCEL, or the caller leaving, never interrupted the callee. The node holding the bridge now keeps the call, as the caller's node does, and passes later chunks and the CANCEL on.
* A call could be settled twice when two settlements raced, such as a final `YIELD` and a `CANCEL` in mode `skip` or `killnowait`, so the caller received two replies to one `CALL`.
* `bondy_cluster_channel_connections` was exported by two collectors in one scrape, which a strict Prometheus parser rejects. See [Metrics](doc/guides/reference/metrics.md).
* A `registry` shard staged a catalogue install under `/tmp` rather than `platform_tmp_dir`. See [Platform directories](doc/guides/deployment/platform_directories.md#install-spool).
* `scripts/migrate_conf.escript` called four WAMP features unimplemented or implemented contrary to what the build advertises; its self-test now checks every reason against the build.
* A departed node's registrations and subscriptions were never reclaimed on a cluster with two or more surviving members.
* A departed node's registrations and subscriptions survived retirement once the survivors had compacted their registry history.
* A node or index writer that stopped between a durable write and its index updates lost those updates.
* Reading a durable cell while its first write landed could crash the reader with `badarg`: the projection's HEAD read fell back from the value column to the state column between two store calls. It now reads the one column the cell's fold writes.
* A bridge relay server crashed on a malformed `HELLO` or `AUTHENTICATE`; it answers a `protocol_violation` `ABORT`.
* Registrations and subscriptions made after a bridge relay session opened never reached the core, and their removals matched nothing.
* Two concurrent `single` registrations of one procedure could both succeed.
* `exclude`, `eligible` and `exclude_me` did not apply to exact-match subscriptions, and an empty `eligible` list delivered to every subscriber; it now delivers to none.
* A retained event was delivered twice to a new subscriber.
* Deleting a realm left its HTTP API Gateway routes installed.
* An HTTP API Gateway specification without a top-level `defaults` object failed to load with `missing_required_value`; it now loads with the built-in defaults, as one with an empty `defaults` does.
* A route with a binding, in the path or the host, could shadow a literal one; routes and hosts are matched most specific first.
* An API Gateway specification with an unknown action key crashed the gateway on load.
* A gateway response that set no status and had a non-map body lost the action's status; `bondy.error.bad_gateway` answered 503 instead of 502. A `forward` to an upstream that never answers gets `bondy.error.gateway_timeout` (504).
* The `forward` action garbled upstream bodies: JSON was decoded and re-encoded, text was quoted, and every body was labelled `application/json`. The upstream's bytes and content type are sent as received.
* The HTTP connector reported pending credentials and a failed token fetch as `bondy.error.bad_gateway` (502) instead of `bondy.error.unavailable` (503), and its own crashes as `bad_gateway` instead of `bondy.error.internal_error` (500).
* `bondy_connect_sdk` failed a call that asked for `_retries` after its first timeout.
* A MessagePack client that called `wamp.registration.get` or `wamp.subscription.get` lost its connection. `created` is sent as an ISO 8601 string to every client, as the WAMP specification defines it.
* A `null` in a WAMP payload reached HTTP connector upstreams and MCP clients as the string `"undefined"`. The HTTP connector request body and every MCP response use the WAMP JSON encoder, so `null` stays `null`. Floats are written with 16 decimals, as WAMP JSON clients receive them.
* A JSON or CBOR `null` reached the router as a different term from a MessagePack nil, so the same message got a different outcome per serializer. A nil option such as `timeout` was rejected from MessagePack and CBOR clients, and a JSON client using `bondy_connect_sdk` received `null` in payloads where MessagePack gave `undefined`. Every serializer now decodes nil as `undefined`, and a nil option is treated as absent.
* A datetime or a key-value list in a payload from an in-VM callee ended a MessagePack client's connection. MessagePack sends them as the RFC 3339 string and the object that JSON and CBOR send.
* A list of datetimes in a payload from an in-VM callee failed to encode for JSON, CBOR and MessagePack clients alike. It goes out as a list of RFC 3339 strings.
* `serializers.json.float_format` in `bondy.conf` had no effect: WAMP JSON always used `[{decimals, 16}]`. The configured format reaches the encoder.
* An HTTP connector `auth.fetch.error_path` that found JSON `null` in a token response failed the token fetch with `Unknown error`. A `null` there is no error.
* An HTTP connector secret field whose value was JSON `null` was sent as the literal string `null`. It is reported as `secret_field_not_found`, as a missing field is.
* An AWS Secrets Manager secret that was not a JSON object failed with an internal reason (`badmap`, `case_clause`, `invalid_byte`). It fails with `secret_not_json` or `secret_not_json_object`, and a field that is not a string with `secret_field_not_string`.
* With no AWS credentials, the `aws_sm` secret provider failed with `{aws_sm, {badmatch, undefined}}`. It fails with `aws_credentials_not_found`. Any other failure inside `erlcloud` now raises to the caller instead of coming back as `{error, {aws_sm, _}}`, whose reason could carry the secret's bytes.
* An exception raised inside `erlcloud` while fetching an `aws_sm` secret kept its arguments in the top stack frame, so a crash report could print the secret. The frame carries their arity instead.
* `sys:get_status/1` and crash reports of an HTTP connector callee or of the connector manager printed each service's `auth_conf`, including resolved secrets and credentials written in `bondy.conf`. They show the atom `sensitive` in its place.
* The WebSocket listener accepted the batched subprotocols (`wamp.2.json.batched`, `wamp.2.cbor.batched`, `wamp.2.msgpack.batched`, `wamp.2.erl.batched`) and then closed the connection on the first message, because Bondy cannot decode them. They are no longer negotiated: the listener picks the client's next offer, or refuses the handshake.
* A user whose RBAC sources included `tls` or `oidcrp` could not open a WAMP session with any method: `bondy_auth:init/5` failed with `unsupported_method`. Methods that have no WAMP authentication are now skipped when Bondy computes the methods a HELLO may use.
* The `oidc` authmethod named a module that does not exist. It is removed: a realm or source that lists it fails validation, and so does `security.ticket.authmethods`. OIDC sign-in issues tickets with `oidcrp`, which is unchanged.
* An invalid value for `security.ticket.authmethods` crashed config generation with `badarg` instead of naming the invalid method.
* A CALL with `runmode = "partition"` was routed by the registration's invocation policy, ignoring its `rkey`. It is now routed by a consistent hash of `rkey`, and without `rkey` it fails with `wamp.error.invalid_argument`.
* `sys:get_status/1` on a RawSocket (TCP or TLS) connection, and any crash report for one, showed `format_status/1 crashed` in place of the connection's state.
* Session-scoped ids wrapped to 0, and a session without a counter created one on demand.
* An `erl`-encoded improper list or tuple crashed the connection instead of being answered with a `protocol_violation` `ABORT`.
* Mops dropped spaces inside quoted literals, so `get('first name')` read `firstname`.
* Updating a user whose SSO user was missing returned an undeclared error.
* A WAMP JSON or CBOR frame with a truncated, trailing or ill-shaped payload was forwarded as received, so receivers got an invalid frame or lost their connection. The router decodes the payload on arrival and aborts the sender.
* Invalid JSON or CBOR, a frame that is not a WAMP array, a request or session id outside [0, 2^53], a field of the wrong WAMP type, and a `HELLO` with no roles aborted the session as an internal error. They get a protocol-violation `ABORT`.
* A partially decoded message whose options, details or URI were invalid crashed the decoder, so the session was aborted as an internal error. It gets a protocol-violation `ABORT`, or an `ERROR` for an invalid URI.
* `bondy_cbor` let malformed input escape as `function_clause`, `badmatch` or `badarith`, decoded an indefinite-length integer or tag as the atom `indefinite`, and crashed on single- and double-precision NaN and Infinity. It raises a documented error.
* A CALL from another node to a callback that raised got no answer; it gets `bondy.error.internal_error` with a trace id, as a local call does.
* A send failure on a reset bridge relay connection could stop the client without backoff; enough of them shut down every bridge relay on the node.
* Mops split a quoted argument on a comma, a bracket or `|>`, and a deferred `without([...])` kept the keys it named instead of dropping them.
* An HTTP connector request that outlasted the procedure's `timeout` was answered `bondy.error.bad_gateway` (502); it is `bondy.error.gateway_timeout` (504).
* An HTTP connector call retried a request that had timed out, and its retries could run past the procedure's `timeout`. The timeout bounds the whole call, retries included.
* A call to an HTTP connector service whose pool was down was answered `bondy.error.bad_gateway` (502); it is `wamp.error.unavailable` (503). See [HTTP connector](doc/guides/configuration/http_connector.md).

### Changes
* A progressive call streams to a callee behind a bridge relay, and a cancellation or the caller leaving interrupts that callee. See [Progressive call invocations](doc/guides/router/progressive_calls.md).
* A progressive call is authorized once, by its first chunk, whose options apply to the whole stream; a chunk that names a procedure other than the stream's is discarded. See [Progressive call invocations](doc/guides/router/progressive_calls.md).
* A call whose callee leaves before answering fails at once with `wamp.error.canceled`, as the WAMP specification requires, unless it is routed again under `CALL.Options._retries`. See [Progressive call invocations](doc/guides/router/progressive_calls.md).
* MessagePack is encoded and decoded by Bondy's own `bondy_msgpack`; four behaviours change for MessagePack clients. See [Serialisation](doc/guides/introduction/wamp.md#serialisation).
* WAMP broker and dealer features are build capabilities, not configuration; `payload_passthru_mode`, `progressive_call_invocations` and `progressive_call_results` are advertised, `call_reroute` is not. See [WAMP features](doc/guides/router/wamp_features.md).
* Pattern-based registration and subscription are always on.
* A single security header can be switched off with `off`. See [HTTP security headers](doc/guides/configuration/http_security_headers.md).
* Changed listener log records: connection-threshold alarms, the drain notice, and the WebSocket idle close. See [Log messages](doc/guides/reference/log_messages.md).
* Two listeners may share a port when they bind different addresses.
* An HTTP listener with an empty `services` list is refused at boot.
* `api_gateway` and `admin_api` are separate carriers; registering an external carrier takes `bondy_router.http_services` and `bondy_router.http_carriers`.
* `wamp.error.not_authorized` maps to HTTP 403 and `wamp.error.authorization_failed` to 500.
* An API Gateway specification's `status_codes` map overrides the built-in defaults at the host and version levels. A response status changes only through an `on_error` expression that reads it.
* `bondy_connect_sdk` reports a crashed callee handler as `bondy.error.internal_error`.
* The meta API reports inconsistencies as `bondy.error.inconsistency_error`.
* API Gateway request ids and error trace ids are W3C trace-ids. See the [error catalogue](doc/guides/reference/error_catalogue.md).
* The router application is `bondy_router`, and the RPC Gateway is `bondy_http_connector`.
* Requests with more than 100 query-string parameters or form fields are rejected.
* `listeners.$name.ip` takes a literal IP address.
* Compaction and reclamation wait for every member, on every database, to apply an event and checkpoint its frontier. See [Deletion and reclamation](doc/guides/database/deletion_and_reclamation.md#when-history-may-be-removed).
* The write-ahead log is its own application, `bondy_log`; `bondy_stdlib` is `bondy_connect_lib`.
* Renamed log messages: "Prefix-closure hold" is "Causal hold", and "Reclamation stalled" is "GC stalled".
* Removed metric `bondy_oplog_peer_exclusions_total`.
* `bondy_oplog_core:subscribe/2` accepts `all`, `{prefix, P}` and `{exact, K}` patterns; the `{match, F}` pattern is removed. A consumer `verify_event`, `refresh` or `publish_fun` callback that raises now crashes its caller instead of being logged.
* A peer must announce `call_canceling` in `HELLO` to obtain it; an omitted feature is no longer inherited from the router's advertised set.
* `bondy_cluster_channel_connections` is labelled by `peer` and `channel`.
* The authentication freshness fence counts only sync rounds; a local write no longer defers its refusal.
* Partisan 6.3.1, from 5.0.3.
* The `on_create` and `on_delete` registration and subscription meta events are not published: a cluster cannot tell a URI's first and last registration without coordinating its nodes.
* Over the `erl` serialisation, a property list in a payload is sent as a list of two-element lists, not as a map; a repeated key lost an element and a mixed list crashed the encoder.
* `bondy.oauth2.token.get`, `bondy.oauth2.token.refresh` and `bondy.telemetry.metrics` are removed; no release implemented them, and calls answer `wamp.error.no_such_procedure`. `bondy.security.find_source` answers `bondy.error.deprecated_procedure`.
* An API Gateway specification's version and method `info` maps are free-form: the parser checks only that each is a map and keeps its keys.

## 1.0.0-rc.65
* Fix bug in decoding of Error messages when using partial JSON encoding

## 1.0.0-rc.64
### Fixes
* Dockerfile security fixes to reduce CVE surface in runtime image

## 1.0.0-rc.63
### Performance
* Registry pattern matching (prefix and wildcard) rewritten as a lock-free persistent Adaptive Radix Trie (`bondy_registry_ptrie`), replacing the `art` library and its serialising gen_server. Match latency drops from ~133µs to ~1µs and reads scale with cores instead of being capped at ~5k ops/s. Per-handle QSBR reclamation is driven by `bondy_registry_ptrie_janitor` processes managed by each registry partition.
* RPC dealer: removed expensive defensive liveness checks from the call hot path; in-flight promises are now flushed when a Callee dies.

### Improvements
* RPC Gateway: significant refactor of callee lifecycle, HTTP pool management, and token cache; added `bondy_rpc_gateway_callee_lifecycle_SUITE` for coverage.
* `bondy_table_manager` supports anonymous ETS tables to avoid creating atoms from runtime-generated names; broader protections added across the codebase against atom-table exhaustion.

### Fixes
* `bondy_rpc_gateway.schema`: corrected duration unit on `pool.checkout_timeout`, `pool.connect_timeout`, `pool.idle_timeout`, and `pool.recv_timeout` (`s` → `ms`) so sub-second values round-trip correctly.
* Fixed a raise that prevented ETS table cleanup in `bondy_transport_queue` / `bondy_http_transport_session`.

## 1.0.0-rc.62
### Fixes
* Race condition in longpolling connection (between longpoll timeout and idle timeout, now separate configs)

## 1.0.0-rc.61
### Fixes
- `cookie_same_site` validation was using atoms as opposed to strings (binaries)

## 1.0.0-rc.60
### Added
- Configurable `cookie_same_site` option for OIDC providers (`lax`, `strict`, `none`; default `lax`). Required for cross-subdomain deployments where Safari refuses to send cookies on SSE/fetch requests. Both `cookie_domain` and `cookie_same_site` can be overridden via query parameters on `/oidc/logout`.

## 1.0.0-rc.59
### Added
- bondy_http_cors.erl — Centralised CORS logic with 3 origin modes (`*, auto, explicit allowlist`). Never combines credentials: true with origin: `*`. Adds Vary: Origin for non-wildcard origins.
- bondy_http_security_headers.erl — Static security headers (HSTS, X-Frame-Options, X-Content-Type-Options, CSP) cached in
  persistent_term per-listener. Configurable server header (suppress/customise).
- CORS + security headers schema keys to `bondy.schema` for all 4 listeners (admin_api http/https, api_gateway
  http/https)
- HSTS defaults to enabled for HTTPS listeners, disabled for HTTP
- X-Frame-Options defaults to SAMEORIGIN, X-Content-Type-Options to nosniff
- Removed duplicated cors_headers/1 from 4 handlers (OIDC, SSE, SSE stream, long-poll)
- Replaced ?HEADERS/?OPTIONS_HEADERS macros in OAuth2 handler
- Added CORS fallback in API Gateway REST handler (uses spec headers when present, falls back to listener config)
- Updated admin ping/ready handlers to use set_all_headers/1
- Removed ?CORS_HEADERS macro from http_api.hrl
- Removed hardcoded CORS from bondy_admin_api.json and example specs

### Fixes
- Fixed config defaults with wrong types

## 1.0.0-rc.58
### Changes
* Change user auto provisioning in OIDC to `false`
### Added
* RBAC property-based tests

## 1.0.0-rc.57
### Fixes
* Fixes an issue with OIDC tokens containing roles unknown to Bondy

## 1.0.0-rc.56
### Fixes
* Fix set comparison on authroles calculation
* Add error logs for failed OIDC connections

## 1.0.0-rc.55
### Fixes
* Fixed issues with role mapping and metadata merging in OIDC/Cookies

## 1.0.0-rc.54
### New Features
* new `bondy_cert_manager` used for validation of outgoing TLS certificates and other features like live certificate rotation

## 1.0.0-rc.53
## Fixes
* Fixes to OIDC Handler

## 1.0.0-rc.52
## Fixes
* SSL verification fixes for OIDC HTTP connections

## 1.0.0-rc.51
### New Features
* Experimental implementation of 2 additional WAMP Transports:
    * HTTP Longpoll according to the WAMP Spec.
    * HTTP SSE, a variation on Longpoll that uses Server Sent Events (SSE) for `receive` (This only works with JSON encoding only at the moment)
* Support for Cookie-based authentication in combination with OpenID Connect, where Bondy acts as OIDC Relaying Party (`oidcrp` authentication method). Configuration done at the realm level. This requires the definition of an HTTP API using Bondy API Gateway.
* RP-Initiated Logout for OIDC sessions. The `/oidc/logout` endpoint now performs a two-step logout: revokes the Bondy ticket and clears cookies, then redirects to the IdP's `end_session_endpoint` (with `id_token_hint` and `post_logout_redirect_uri`) to terminate the IdP session as well. Falls back to a direct SPA redirect if the IdP does not support `end_session_endpoint`. The `post_logout_redirect_uri` must be registered in the IdP's client configuration.
* Experimental implementation of RPC Gateway that allows for the definition of WAMP to HTTP routing, taking care of Secret Management and Token flows and caching. This is entirely configured on the `bondy.conf` file.
* Cookies now have the realm as suffix e.g. `bondy_ticket_my_realm`
* New `bondy.session.self` RPC that returns the caller's session information (useful when using cookie-based authentication as the cookie cannot be read by the client code).

### Fixes
* Fixed CORS headers missing from OIDC handler endpoints (`/oidc/login`, `/oidc/callback`, `/oidc/logout`). Cross-origin requests from SPAs were blocked by the browser. The handler now sets CORS headers on all responses and handles `OPTIONS` preflight requests.
* Fixed `bondy_csrf` cookie never being set during the OIDC callback. The cookie used `SameSite=Strict` which prevented the browser from accepting it on the cross-site redirect from the IdP. Changed to `SameSite=Lax` to match `bondy_ticket`.
* Fixed `/oidc/logout` not clearing the `bondy_ticket` cookie in cross-site deployments. The endpoint now accepts `GET` requests (in addition to `POST`) so the SPA can use a top-level navigation, which allows the browser to both send and clear `SameSite=Lax` cookies. The response is a `302` redirect instead of `200 OK`.

### Changes
* Session `authextra.meta` map now collects metadata from the User object as well as all the groups this user belongs to directly or indirectly (transitive closure). As a result both keys in `HELLO.Details.authextra.meta` and `Details._session_info.meta` can return lists (arrays) when 2 or more values have been collected for that key or when any of the values was originally a list.

## 1.0.0-rc.50
* Upgraded PlumDB with:
    * Fixes to configuration of shared write buffer and block cache
    * Latest version of RocksDB (10.7.5)
* set option `store.use_direct_io_for_flush_and_compaction` default to `false`

## 1.0.0-rc.49
* Fix dockerfile mistake

## 1.0.0-rc.48
- Upgraded to latest PlumDB which contains fixes to the RocksDB defaults (the previous values might cause issues due to excessive compaction)
- RocksDB can be configured via `bondy.conf` using `store.*` options.

## 1.0.0-rc.47
### Changes
- Implementation of JSON partial decoding/encoding for WAMP messages.
    - Bondy now decodes/encodes only the control message data (head of the WAMP message) preserving the payload (tail) in JSON format. This improves performance as the payload is never decoded unless a destination peer requires a different encoding. For networks using JSON end-to-end you should see important performance improvements.

## 1.0.0-rc.46
### Fixes
- Fixes a bug in the OAUTH2 rest handler which would prevent the `client_device_id` option to be considered when obtaining a new token. This was introduced with the new token subsystem. This issue limites the token scope to {realm, client} as opposed to {realm, client, device_id}.

## 1.0.0-rc.45
### Fixes
- Fix bug in calculation of prometheus metrics preventing /metrics to complete

## 1.0.0-rc.44
### Changes
- Make wamp router features configurable and prevent using pattern matching when not enabled
- Define a sensible default of 4MB for max_frame_size

## 1.0.0-rc.43
* Fixed TLS support for Rawsocket listener

## 1.0.0-rc.42
### Changes
- **Partial Registry concurrency improvement** - As we prepare to formalize our battle-tested platform with a `1.0.0` release, we've enhanced the registry with a more scalable and concurrent solution for EXACT matching registrations and subscriptions. PREFIX and WILDCARD matching support retain their existing concurrency limitations. In the next release candidate, we'll implement a more scalable solution for these features alongside a new replication mechanism - the final step to complete the implementation.
- `bondy.ping` added to be used as connection heartbeats where the client doesn't
support transport level heartbeats e.g. Web Browser Websocket pings. The RPC replies a single positional argument `"pong"` and it is always authorised to be called by all sessions.

## 1.0.0-rc.41
- Minor fix to new listener `liner.timeout` option to avoid confusion between protocol and socket options.

## 1.0.0-rc.40
- Major HTTP API Gateway bottleneck removed and memory usage reduced
    - Avoid Cowboy to close over the dispatch table when compiling the routing
    logic and passing it into the request handling process.
    - Uses new `persistent_term` capability from Cowboy to store the dispatch
    table
- Major refactoring of protocol/transport options for better reuse
- Added almost all options to configuration schemas

## 1.0.0-rc.39
* Completely redesigned the OAUTH2 token storage.
    * Tokens are now bounded by {User, Client, Device} (idem WAMP Tickets)
    * Tokens are sharded across all partitions, allowing for more scalability
      (idem WAMP Tickets)
    * This is part of a roadmap to completely redesign and complete the OAuth2
    and OIDC capabilities in Bondy
* OTP/Partisan compatibiliey issue fixes in PlumDB
* Refactoring of WAMP APIs (Modules renamed and consolidated)
* New WAMP APIs
    * `bondy.registry.list`
* New standard `CALL.Options`
    * `_disclose_session` - The callee will receive and the session information
    in  `INVOCATION.Details._session_info`
- Drop x_ prefix for RPC experimental options

## 1.0.0-rc.38
- Failed tag

## 1.0.0-rc.37
* Added bounded queues for job worker pool and their configuration
    * `load_regulation.job_manager.queue.size`
    * `load_regulation.job_manager.queue.ttl`
* Configure HTTP dynamic buffers via `bondy.conf` options
    * `bondy.api_gateway_http.socket_opts.buffer.[min | max]`
    * `bondy.api_gateway_https.socket_opts.buffer.[min | max]`
    * `bondy.admin_api_http.socket_opts.buffer.[min | max]`
    * `bondy.admin_api_https.socket_opts.buffer.[min | max]`
* Minor fixes and Log improvements

## 1.0.0-rc.36
* Migration to Erlang OTP 27 (latest)
* Move `wamp` library as part of the umbrella as `bondy_wamp`
* New version of plum_db with solution to map key ordering encoding issue
  (using `deterministic` option in call to `term_to_binary/2`)
* WS dynamic buffers via `bondy.conf` options
    * `wamp.websocket.buffer.[min | max]`

## 1.0.0-rc.35
* No changes from previous version

## 1.0.0-rc.34
## Changes
* It is now an error to open a session to a Realm when security is disabled and using an `authmethod` other than anonymous.

## Fixes
* #42 - error when authentication using anonymous when realm's security is disabled (additional case)

## 1.0.0-rc.33
## Fixes
* #41 - error when authentication using anonymous when realm's security is disabled

## 1.0.0-rc.32
* Updated Dockerfile
    * Removed deprecated libraries
    * Upgraded OS and Erlang/OTP versions
    * New multi-arch Github action

## 1.0.0-rc.31
* Removed support for OTP25
* Updated Github Actions

## 1.0.0-rc.30
## Fixes
* Fixed a memory leak caused by the uncleaned `bondy_session_counter` table, which was used for session-scoped WAMP ID generation in the HTTP API Gateway. The new implementation uses random numbers for HTTP API Gateway requests instead of maintaining a counter. All logic related to WAMP message ID generation has been consolidated in the bondy_message_id module. Counters are not only used for WAMP sessions.


## 1.0.0-rc.29
## Changes
* Changed the `bondy_session_manager` pool worker selection to use the Session
 Id as opposed to the realm to distribute load evenly when a single realm is
 used

## Fixes
* Fixed sending a GOODBYE message only when session is close by the Router.


## 1.0.0-rc.28
## Fixes
* Upgraded `plum_db` with a fix to a bug causing a partition a crash when
  forcing a partition hashtree reset
* Upgraded `observer_cli` and `prometheus` dependencies
* Remove unused `bear` dependency

## 1.0.0-rc.27
## Changes
* Moved json encoding to `bondy_json` module which now uses the new `json` moduled instead of `jsone` when running on OTP27. In addition, float and date formatting has been implemented to mirror those existing in `jsone`. Also the default float format respects the deprecated `jsx` lib format for backwards compatibility.
* A new option `serializers.json.float_format` has been added to `bondy.conf` that takes a string representation of the options supported by `erlang:float_to_binary/2`.
* **NOTICE**: This only affects HTTP Gateway JSON encoding at the moment and not WAMP. This will be addressed in the next release.

## 1.0.0-rc.26
### Fixes
* Fixed bug in password hash comparison for version 1.0 passwords (PR #40)

## 1.0.0-rc.25
### Changes
* Removed `enacl` and `pbkdf2` libraries, replacing its functionality with
  Erlang's `public_key` and `crypto` applications for password hashing and WAMP
  Cryptosign.
* Upgraded several dependencies
**BREAKING CHANGE NOTICE**
* As a result of `enacl` removal we have temporarily retired support for the `argon2` algorithm until we finish an implementation via Rustler.

### Fixes
* Fixes a bug in `bondy_rbac:conca_role` function that affected the RBAC APIs.

## 1.0.0-rc.24
* Upgraded PlumDB and Partisan with fix to avoid partisan_plumree_brodcast to crash when the behaviour implementors raise an exception
* Fixes to Debian dockerfile
## 1.0.0-rc.23
### Changes
**BREAKING CHANGE NOTICE**
* This version replaces Leveldb with Rocksdb - Rocksdb storage is incompatible with Leveldb so if you rely on Bondy storing real information (realms, users, groups, grants, etc), you will need to export/import them using the `bondy.backup.create` and `bondy.backup.restore` WAMP procedures.
* Bug fix in bondy_registry_entry:dirty_delete/1

## 1.0.0-rc.22
* Fix CI for OTP26 docker variant

## 1.0.0-rc.21
### Fixed
* Fix checking user credentials changes in `on_merge` (#31)
* Fixes several bugs reported in #30:
    * Missing `authroles` in WAMP context for Oauth2 flow
    * Pattern matching exception in Bondy Dealer where the atom `no_proc` was wrongly used instead of `noproc`
    * Fix in bondy Oauth2 un be able to handle undefined as a "token_type" in the  `revoke_token` operation

## 1.0.0-rc.20
* Drop Min OTP version to OTP25 and CI workflow to publish Bondy build with OTP25 and OTP26

## 1.0.0-rc.19
* Upgrade Dockerfile to OTP 26.2.5 to avoid memory-related bugs in BEAM

## 1.0.0-rc.18
* Downgrade to OTP 26.2.2 to avoid issue with cgroups cpu_quota bug in 26.2.4 and avoid memory crash issue with 26.2.3 until 26.2.5 is released.

## 1.0.0-rc.17
### Fixed
* Fixes a bug when synchronising legacy formatted data

## 1.0.0-rc.16
### Fixed
* Bug introduced `1.0.0-rc.15` on JWT parsing

## 1.0.0-rc.15

### Added
- Partisan forwarding guarantees configuration.
   - `router.forward.ack`
   - `router.forward.retransmission`
   - `bridge.forward.ack`
   - `bridge.forward.retransmission`

### Changed
- Until Partisan guarantees are provided by a more scalable backend we are disabling them by default by removing the previously hardcoded configuration and defining the following `bondy.conf` options defaults
   - `router.forward.ack = on|off`
   - `router.forward.retransmission = on|off`
   - `bridge.forward.ack = on|off`
   - `bridge.forward.retransmission = on|off`
   -

### Fixed
- Fixed a bug that occurred in `bondy_rpc_laod_balancer` when entries are empty

## 1.0.0-rc.14

### Added
* Support for TCP/TLS proxy protocol and HTTP equivalent via headers
  `forwarded`, `x-real-ip`, `x-forwarded-for`. The algorithm searches for
  the presence of headers in that order and chooses the first Private IP found,
  returning the first IP Address if none are private.
    * New config options to enable/disable it
        * `wamp.tcp.proxy_protocol`
        * `wamp.tls.proxy_protocol`
        * `admin_api.http.proxy_protocol`
        * `admin_api.https.proxy_protocol`
        * `api_gateway.http.proxy_protocol`
        * `api_gateway.https.proxy_protocol`
        * `bridge.listener.tcp.proxy_protocol`
        * `bridge.listener.tls.proxy_protocol`
        * Default: `off`
    * New config options to define whether to reject connections when a
    `source_ip` address cannot be obtained from the proxy (`strict`) or
    fallback to the local IP address (`relaxed`).
        * `wamp.tcp.proxy_protocol.mode`
        * `wamp.tls.proxy_protocol.mode`
        * `admin_api.http.proxy_protocol.mode`
        * `admin_api.https.proxy_protocol.mode`
        * `api_gateway.http.proxy_protocol.mode`
        * `api_gateway.https.proxy_protocol.mode`
        * `bridge.listener.tcp.proxy_protocol.mode`
        * `bridge.listener.tls.proxy_protocol.mode`
        * Default: `relaxed`



### Fixes
* Fix bug in WAMP procedure `bondy.oauth2.token.revoke`
* Re-establish support for HTTP `x-forwarded-for` and `x-real-ip` headers
* Fixed logger formatter so that metadata values for keys not included in the
  template are included as part of the message.

## 1.0.0-rc.13
* Fixes #28 - default configuration value for Bridge Relay produces a crash. This happened because some of the Bridge Relay options in the schema were using `default` as opposed to `commented`. The result was an invalid configuration for a Bridge relayed called `name` when this should be empty.

## 1.0.0-rc.12

### Fixes
* Fixes #24 - missing command in Makefile target

### Changes
* Upgrades PlumDB to latest

## 1.0.0-rc.11

### Changes
* Upgrades Partisan to latest
* Upgrades OTP to latest

## 1.0.0-rc.10

### Fixes
* Fixes trying to restore non expired OAUTH2 refresh tokens based on its expiration time (issued at + expires in) from an old backup (tested case `0.41.6` version).

## 1.0.0-rc.9

### Fixes
* Fixes bug in enacl dependency via a fork

## 1.0.0-rc.8

### Fixes
* Fixes bug in authentication when migrating from Bondy version =< 0.8
* Change in Backup restore to avoid restoring and migrating expired OAUTH2 refresh tokens

## 1.0.0-rc.7
* Updated Docker image base OS version to match those of the new OTP26 images

## 1.0.0-rc.6
#### Fixes
* Upgrade Partisan with fixes to fast forward which was not working

## 1.0.0-rc.5
#### Fixes
* Upgrade PlumDB with fixes to hashtree encoding on OTP26
* PlumDB no creates a manifest will be used in the near future to enable database migration

## 1.0.0-rc.4
### Changes
* New config params `cluter.peer_ip` and `cluster.listen_addresses` based on updated Partisan

## 1.0.0-rc.3

### Changes
* Added support for IPv6 across all listeners
* Fixed port validaros accepting full port range (as opposed to previous rule which prescribed system ports)
* Added marketplace demo realm for testing
* Added Fly deployment
* Added dnsutils to Dockerimage
* Upgraded Partisan with support for IPv6 in DNS discovery.

```erlang
cluster.peer_discovery.type = dns
cluster.peer_discovery.config.record_type = aaaa
cluster.peer_discovery.config.nameservers.1 = fdaa::3
cluster.peer_discovery.config.query = bondy.internal
cluster.peer_discovery.config.node_basename = bondy
```

## 1.0.0-rc.2

### Changes
* The peer discovery capabilities was moved from bondy to Partisan. The interface remains very similar. The following two examples show how to configure the `list` and `dns` strategies in `bondy.conf`

```erlang
cluster.peer_discovery.enabled = on
cluster.peer_discovery.initial_delay = 10s
cluster.peer_discovery.polling_interval = 10s
cluster.peer_discovery.timeout = 5s
cluster.peer_discovery.type = list
cluster.peer_discovery.config.addresses = [127.0.0.1:18086]
```

```erlang
cluster.peer_discovery.enabled = on
cluster.peer_discovery.initial_delay = 10s
cluster.peer_discovery.polling_interval = 10s
cluster.peer_discovery.timeout = 5s
cluster.peer_discovery.type = dns
cluster.peer_discovery.config.record_type = fqdns
cluster.peer_discovery.config.query = bondy.internal
cluster.peer_discovery.config.node_basename = bondy
```

#### Fixes
* This revision addresses an issue in the Active Anti-Entropy (AAE) implementation of PlumDB and the latest version of Erlang/OTP. In the latest version of Erlang, the binary serialization of terms is not deterministic by default, causing the AAE merkle tree to compute different values for the same object in different nodes. As a result, the AAE sync continuously exchanges terms that are actually the same.


## 1.0.0-beta

### Added
 * Pattern matching now supports wildcards
 * Pattern-based Registration

#### General
* Upgraded to OTP 24

#### Security
* WAMP Cryptosign authentication
* WAMP Ticket-based authentication
* Same Sign-on and Single Sign-on (SSO Realms)
* Realm Prototypes
* Added libsodium (enacl lib)

#### Bondy Edge (EXPERIMENTAL)

* New Bridge Relay connection allows to link an edge router to a core/remote router. This syncs (at the moment) a single realm and forwards procedures and subscriptions to the remote.

### Fixed
* Fixes group ordering issue in processing of security (realm) configuration files.
    - bondy_realm topological ordering of groups within each realm according to their group membership relationship. If any cycles are found amongst groups, an error is raised.
    - Existing groups referred by name in the group's 'group' property are not fetched, so cycles might still be created once the new groups are stored on the database.
* Fixes a concurrency issue with busy clients, in particular when they end up calling themselves. This was produced by an unnecessary used of internal acknowledgments which have been removed
* Fixes the following issues: #6, #7, #8

### WAMP
* Erlang encoding now enforces WAMP-compatible data structures and tries to convert certain types e.g. pids while it fails with others.

### Changed
* Realm database representation
* User database representation
* Error types and description improvements
* Logging improvements
* Removed high cardinality labels in prometheus metrics (before we would tag each WAMP message stats with realm, session, message type etc. this is not good for stats databases like Prometheus).
* Added RBAC context caching to avoid computing the user grants on every request.
* Tickets database location: The location of the tickets changes on beta.64 onwards

## Known Issues

#### Security
* The RBAC context cache is not evicted or refreshed when a user is assigned to new realms or granted new permissions.

## 0.9.0
### Added

* `bondy.subscription.list` procedure
* First verstion of Retained messages
* Added a non-standard WAMP Authentication method `oauth2` based on OAuth2 JWT Tokens
    - Is equivalent to WAMP-Ticket authentication method but expects the secret to be a JWT produced by Bondy OAuth2
    - `authid` property value needs to be present and needs to match the JWT’s `sub` property value
* Added Bondy specific load balancing strategies through the standard  `REGISTER.Options.invoke` option:
    - queue_least_loaded
    - quede_least_loaded_sample
    - jump_consistent_hash (MUST not be used as this is experimental and the implementation will change with upcoming definitions from WAMP Specification)
* Added support for WS compression
    - now supports permessage-deflate websocket extension and enabled by default
    - added configuration option `wamp.websocket.compression_enabled`
    - added configuration option `wamp.websocket.deflate.level`
    - added configuration option `wamp.websocket.deflate.mem_level`
    - added configuration option `wamp.websocket.deflate.strategy`
    - added configuration option `wamp.websocket.deflate.server_context_takeover`
    - added configuration option `wamp.websocket.deflate.client_max_window_bits`
    - added configuration option `wamp.websocket.idle_timeout`
    - added configuration option `bondy.wamp_websocket.max_frame_size`
    - Not working with Mozilla as it seems to be sending a corrupted PING message

### Fixed

* Minor WAMP protocol fixes
* Several bug fixes during removal of an API Specification
    - Removal did not rebuilt the web server dispatch tables and thus the API removed was still active until reboot.
* Cleanup of session data when web server processes crash abnormally

### Changed
* Upgraded to Erlang 23
* Security data structures
* Security methods (more methods added and a clear distinction between 'anontmous' and 'trust')

## 0.8.8
### Added

* API Gateway
    * The API specification body object now supports any external-friendly data type e.g. erlang tuples, pids, references excluded.
    * Fixes a bug in the validation of the response body which failed in case the body was not a MOPS expression, a binary or map. Now all external-friendly types are allows e.g. numbers, booleans, strings, binaries, maps, lists and MOPS expressions. This allows to return static content i.e. not a result of evaluating a MOPS expression in any given type of action.
    * Upgraded MOPS which has better error reporting and support for a new function `random(N)` which returns N random members from a list. If the value random is applied is static, this will yield the same results on every request.

### Fixed

* API Gateway
    * Minor fixes to enhance error handling and logging
    * Fixed a case where an invalid API Specification can crash the gateway process during startup
* Configuration
    * Fixed an error in which private/default lager configuration would override user configuration (bondy.conf)
    * OAuth2
        * Fixed a bug on the removal of refresh token indices during refresh token revocation.
* Clustering
    * Fixed missing handler for WAMP ERROR(CALL) messages forwarded by a peer node

### Changed

* Configuration
    * The WAMP raw socket serialiser slot assignment is now configurable. Bondy provides Erlang (erl) and BERT serialisers in addition to JSON and Messagepack. This change allows the user to configure to which of the 13 available slots (3..15) are those serialisers mapped to.



## 0.8.7

### Added

- Added a controlled phased startup process
  - Bondy now starts in phases allowing to block on several steps using configuration parameters. The main benefit is to avoid starting up the WAMP client socket listeners before several subsystems have finish initialisation and/or some processes have been completed.
    - `startup.wait_for_store_partitions` - controls whether to block further stages until all db partitions have been initialised, this includes loading all data into those entities stored in ram and disk. Default is `on`.
    - `startup.wait_for_store_hashtrees` - defines whether Bondy will wait for the db hashtrees to be built before continuing with initialisation. Default is `on`.
    - `startup.wait_for_store_aae_exchange` - Defines whether Bondy will wait for the first active anti-entropy exchange to be finished before continuing with initialisation. These only works if Bondy is part of a cluster i.e. when Peer Discovery and Automatic Cluster join is enabled.
  - The Bondy Admin HTTP API listeners are started as soon as the store partitions and other subsystems are initialised. This allows for liveness probes to be able to check on Bondy and/or admin users to inspect and/or operate while the other phases are running.

### Fixed

- Several fixes to Security Configuration file format
  - `sources.usernames` now takes a string "any" of a list of usernames, including "anonymous"
  - `grants.roles` now takes a string "any" of a list of rolenames, including "anonymous"

## 0.8.6

- First implementation of Peer Discovery and Automatic Cluster join.
  - Implementation of DNS srv based discovery tested to work with Kubernetes DNS
- Finished Bondy Broker schema specification
- Added authorization controls for all WAMP verbs (register, unregister, call, cancel, publish, subscribe and unsubscribe). Authorization is managed by the existing Security subsystem which now can be configured using JSON files defined in the bondy.conf file (in addition to the WAMP and HTTP/REST APIs).
- Fixed WAMPRA (with salted password) authentication method.
  - This requires a rehash of the existing passwords. If you are migrating from an existing Bondy installation, the migration occurs lazily on the new user login (as we need the user to provide the password for Bondy to be able to rehash, as Bondy never stores clear text passwords).
- Refactoring of configuration via bondy.conf
  - Removed legacy config options,
  - Renamed a few a config options and introduced new ones to support static configuration via JSON files and new features like Peer Discovery and Automatic Cluster join.

## 0.8.2

- Migration to OTP 21.3 or higher.
- Upgraded all dependencies to support OTP 21

## 0.8.1

This version includes a complete redesign of event management and instrumentation.
The new `bondy_event_manager` is now the way for the different subsystems to asynchronously publish events (notifications) and offload all instrumentation to event handlers:

- `bondy_promethues` is an event handler that implements all prometheus instrumentation
- `bondy_wamp_meta_events` is an event handler that selectively re-published bondy events to WAMP Meta events.

### New Modules

- `bondy_event_manager` implements a form of supervised handlers similar to lager (logging library), by spawning a "watcher" processes per handler (module) under a supervision tree and restarting it when it crashes.

- `bondy_alarm_handler` replaces sasl’s default alarm_handler.

### Deprecated Modules

`bondy_stats` containing legacy exometer instrumentation was removed.

## 0.8.0

This version introduces an incompatibility with previous versions data storage. If you want to upgrade an existing installation you will need to use the bondy_backup module's functions or the Admin Backup API.

- Upgrade to plum_db 0.2.0 which introduces prefix types to determine which storage type to use with the following types supported: ram (ets-based storage), disk (leveledb) and ram_disk(ets and leveldb).
    - Registry uses `ram` storage type
    - All security resources use `ram_disk` storage type
    - Api Gateway (specs) and OAuth2 tokens use `disk` storage type
- Handling of migration in bondy_backup. To migrate from v0.7.1 perform a backup on Bondy v0.7.1 and then restore it on Bondy v0.7.2.

## 0.7.1
- New Trie data structure for bondy_registry
    - Bondy now uses Leapsight's `art` library to implement the registry index structure use to match RPC calls and PubSub subscriptions. `art`  provides a single-writter, multi-reader Radix Trie following the Adaptive Radix Tree algorithm. The implementation uses one gen_server and one ets table per trie and currently supports WAMP `exact` and `prefix` matching strategies. `wildcard` matching support is on its way.
- Internal wamp subscriptions
    - We have implemented a first version of an internal WAMP subscription so that Bondy internally can subscribe to WAMP events. This is done through new functions in bondy_broker and the new module bondy_broker_events
- OAuth 2 Security
    - Major changes to security subsystem including harmonisation of APIs, deduplication and bug fixes.
    - Use new internal wamp subscriptions to avoid coupling Bondy Security with Bondy API Gateway & OAuth.
        - Bondy Security modules publishe wamp events on entity actions e.g. user creation, deletion, etc.
        - Bondy API Gateway modules and bondy_api_gateway_client subscribe to the user delete events to cleanup OAuth tokens
    - Fixed a bug where internal security operations will not trigger token revocation.
        - Bondy API Gateway modules, i.e. are now implemented by calling Bondy Security modules e.g. bondy_security_user instead of calling bondy_security (former Basho Riak Core Security) directly. This will help in the refactoring of bondy_security and in addition all event publishing is centralised in bondy_security_user.
        - Implemented additional index for tokens to enable deletion of all users’ tokens
        - Added two db maintenance functions to (i) remove dangling tokens and (ii) rebuild the indices on an existing db
    - Added additional Internal wamp events to subsystems e.g. bondy_realm and bondy_backup

## 0.7.0

- Clustering
    - Completion of clustering implementation using partisan library (at the moment supporting the default peer service only, hyparview to be considered in the future)
    - bondy_router can now route WAMP messages across nodes. The internal load balancer prefers local callees by default, only when a local callee is not found for a procedure the invocation is routed to another node. Load balancer state is local and not replicated. Future global load balancing strategies based on ant-colony optimisation to be considered in the future.
    - `bondy-admin` (bondy_cli) implementation of cluster management commands (join, leave, kick-out and members)
- Storage and Replication
    - new storage based on plum_db which
        - uses lasp-lang/plumtree and lasp-lang/partisan to support data replication
        - provides more concurrency than plumtree and removes the capacity limitation imposed by the use of dets
- API Gateway
    - API Specs are replicated using plum_db. A single bondy_api_gateway gen_server process rebuilds the Cowboy dispatch table when API Spec updates are received from other nodes in the cluster (using plum_db pubsub capabilities)
- Registry
    - The registry entries are replicated using plum_db. This is not ideal as we are using disk for transient data but it is a temporary solution for replication and AAE, as we are planning to change the registry by a new implementation of a trie data structure at which point we might use plumtree and partisan directly avoiding storing to disk.
    - A single bondy_registry gen_server process rebuilds the in-memory indices when entry updates are received from other nodes in the cluster (using plum_db pubsub capabilities)
- bondy_backup
    - A new module that allows to backup the contents of the database to a file, and restore it.
    - Allows to migrate from previous versions that use plumtree (dets) to plum_db

## 0.6.6

- General
    - Removed unused modules
    - Minor error description fixes
    - Code tidy up
- Dependencies
    - cowboy, hackney, jsx, sidejob, promethus, lager and other dependencies upgraded
- Oauth2
    - Revoke refresh_token
    - Added client_device_id optional parameter for token request which will generate an inde mapping a Username/ClientDeviceId to a refresh_token to enabled revoking token by Username/ClientDeviceId.
    - JWT.iat property using unix erlang:system_time/1 instead of erlang:monotonic_time/1 (as users might want to use this property)
    - Token expiration is now configured via cuttlefish
- API Gateway
    - JSON errors no longer include the status_code property (this was redundant with HTTP Status Code and were sometimes inconsistent)
    - Added http_method in forward actions to enable transforming the upstream HTTP request method e.g. a GET can be transformed to a POST
    - API Gateway Spec now allows to use a mop expression for WAMP procedure URIs
    - New mops functions: min, max and nth on lists (equivalent to the lists module functions)
- Testing
    - Fixed mops suite bugs
    - Added oauth2 refresh_token CRUD test case, covering creation, refresh and revoke by token and by user/client_device_id

## 0.6.3

* Upgraded Cowboy dependency to 2.1.0
* Upgraded promethues_cowboy to latest and added cowboy metrics to prometheus endpoint
* Minor changes in function naming for enhanced understanding
* Minor fixes in options and defaults
