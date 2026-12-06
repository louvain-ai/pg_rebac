# Changelog

## Unreleased

### Changed

- **rebacd waits for change instead of polling.** One connection LISTENs to `rebac_outbox` (already notified on every
  write), `rebac_refresh` (new: a refresh queued, or queued again), `rebac_sweep` (new: a Watch gap forcing the sweep)
  and `rebac_closure` (new: the closure invalidated). The relay and the refresh workers no longer poll every 200 ms
  and 250 ms; the refresh workers sleep until the next queued row is due (`rebac.refresh_due_ms`, new), the leader
  until the sweep is due (`rebac.sweep_due_ms`, new), and the closure check asks Postgres only when the schema text
  changed or something woke it. `wake_fallback_ms` (10 minutes) bounds any sleep. LISTEN, like the leader lock, needs
  a session, not a transaction-mode pooler. Over two idle minutes against SpiceDB in memory, 47 transactions, 24 rows written and
  8.8 kB of WAL, where 0.3.1 (and 0.4.0, which polled the same way) took 2,873, 227 and 42.5 kB (`examples/idle-traffic`, new).
- **The heartbeat is a lease.** `rebac.heartbeat` returns `max_staleness_ms`, and the daemon renews it every third
  of that while SpiceDB and Postgres answer, instead of writing every second. `max_staleness_ms` defaults to 60,000
  on a new install (was 5,000; an existing install keeps its own, see Upgrading). Watch currency is a lease too (`watch_state.current_until`, new): a caught-up stream that passes `leased => true` to `rebac.watch_alive` renews it at the
  same cadence and ends it the moment it stops being current (`rebac.watch_lost`, new); while it runs, every set
  reads. Calling `rebac.watch_alive` without `leased => true` (as 0.4 and earlier daemons do) sets no lease, so Watch
  grace stays strict during a rolling upgrade. A daemon that dies without ending its leases now fails reads closed within `max_staleness_ms`, where a beat
  a second made that 5 s; a stream that drops still fails its principals closed after `watch_grace_ms`. The leader
  watches its lock connection's task instead of querying it, and an idle store's Watch checkpoints are stored with
  the next renewal instead of one transaction each.
- **The sweep runs daily** (`sweep_interval_ms` 86,400,000, was 900,000), and `max_projection_age_ms` defaults to
  93,600,000, 26 hours, on a new install (was one hour; an existing install keeps its own, see Upgrading). The daemon refuses to start with a sweep interval at or above the bound. With
  `watch = false` the sweep is the only bound on changes made outside `rebac.write`, which it says at start.
- **An unchanged lookup writes nothing.** A refresh hashes its lookup (SHA-256, in the daemon) and, when the hash
  matches the one the set was projected from and no holder's version has moved since, `rebac.confirm` (new) moves only
  the lookup's time and token: no projection row, and the version stays, so caches keyed on it stay warm.
  `rebac.project` takes the hash as an optional last argument; `principal_state.digest` and `digest_holders` are new.
  On `sweep_bench`'s 2,000 principals (one run each), a sweep over unchanged sets ran 22% faster with grant nodes on
  and 28% faster with them off, and wrote 68% fewer rows with them off; `sweep_bench` now reports what a sweep writes.

### Added

- **Storages.** A read is answered by a storage, and the projection is the one this repository ships. The read
  functions (`rebac.readable_set` in both forms, `readable_by`, `breadth`, `version`, and `rebac.fence`, which
  `rebac.fenced_ids` probes through) are one-line wrappers over the storage in use, re-created by
  `rebac.use_storage(s)` and re-applied at the end of `rebac.sql`. Another storage is a file of its own installed by
  the schema owner, discovered via its hook function `rebac.hook_<name>(text)` (`rebac.storages()`), and told of each
  revocation at commit (`narrow`), a Watch gap, a stream opening, a closure change, a re-run of `rebac.sql` and a
  switch to it (`rebac.storage_event`, running with the caller's rights). Choosing a storage
  that is not installed, or one missing a read body, is refused in a sentence naming what is. Under the projection,
  nothing a read returns changes. See [Storages](https://pgrebac.com/docs/storages/).
- **`rebacd::index::Index`**, the daemon's half of a storage: the Watch applier hands each index every message (asked
  about before its transaction, applied inside it), the heartbeat each checkpoint, and `rebacd build --index` and
  `rebacd verify --index` reach it by name. The CLI is `rebacd::cli::main`, which a build hands its indexes. This
  repository's build carries none, and `rebacd run` refuses a storage installed in the database, or an
  `[index.<name>]` configured, that it does not carry.
- **`rebac_schema::closure_with`** derives the closure for a storage that keeps more shapes narrow than the projection
  (`Shapes::nested_sets`). `closure` still refuses nested groups, naming the relation.
- **SpiceDB reads at a chosen revision** (`spicedb::At`: the configured consistency, exactly a token's revision, or
  the latest), through `lookup_resources_at` and `read_matching`.
- **`rebacd run` refuses a daemon role whose connection limit is too small** for every running daemon
  (`refresh_concurrency + 8` connections each) and a build or verify beside them (4), and names the limit it needs.
  Too small, the limit failed later and quietly: a pool could not grow, or a scheduled verify could not connect.

### Fixed

- **Postgres datastore revisions are compared as SpiceDB compares them**, by what each snapshot has seen settle, so a
  transaction left open in SpiceDB's database (a backup, a report) no longer makes the Watch catch-up wait for it to
  end. The Watch marker is deleted before it is touched: SpiceDB reports no update for a touch of a relationship it
  already holds. The test stack gains a SpiceDB on the Postgres datastore (`docker compose --profile
  postgres-datastore`), and the integration and oracle tests run against both.

- **A Watch lease no longer outlives its stream's currency.** A new leader, or a daemon restarted, ends any lease still
  standing as its stream opens (`rebac.watch_opening`, new), so reads are judged by the grace during the replay, as
  documented. `rebac.watch_lost` takes the last moment the daemon knew the stream was current and dates currency to
  it, not to when the drop was noticed; called with no argument, it moves nothing. `rebac.watch_alive` creates a lease
  only when `leased => true` is passed, so a 0.4 or earlier daemon keeps strict Watch grace.

- **`rebac.confirm` could keep a set narrower than SpiceDB.** A grant node refreshed between a member's subtraction
  against it and the member's stored versions, or a wildcard node cut to a mirror that later grew, left a digest that
  confirmed the narrower set until a holder's version moved. `rebac.project` now reads the nodes' versions in the
  statement that subtracts their rows, and keeps a digest only for a projection that filtered nothing out of its
  lookup. Never an over-grant.
- **Unlinking a subject fails its principal closed at once.** Deleting or untrusting a `rebac.subject` row left what
  that subject was granted among the principal's rows until its next lookup, which the daily sweep made up to a day.
  A trigger (`rebac.subject_unlinked`) now marks the principal unavailable (`RB503`, `subject_unlinked`, whatever
  the freshness settings) and queues its refresh first, fully consistent. A refresh already in flight, which read the
  old subjects, stores nothing: `rebac.begin_refresh` (new) returns the principal's `subjects_version` (new), the
  unlink moves it, and `rebac.project` (new last argument) writes only while it is unchanged. The trigger is SECURITY
  DEFINER and revoked from `PUBLIC`, so no other role can attach it to a table of its own.
- **Withdraw ours only.** A grant the relay sent and SpiceDB committed late, after the relay's own revocation of it
  had been delivered (a relay that froze mid-write while another delivered both), stood. rebacd now signs every write
  with the deployment's id (`rebac.config` `deployment_id`, new, as SpiceDB transaction metadata), and `rebac.apply_watch`
  (new last argument `ours`) writes the revocation again when Watch reports a signed change that no outbox row
  recorded and our latest write of that relationship says otherwise. This needs Watch on. A change anyone else makes
  is never undone, before or after our revocation.

### Removed

- **The blind re-send of revocations.** The sweep re-sent every recently delivered revocation once, which could
  delete a grant made directly in SpiceDB after it, and did not help with Watch on, where the late grant was recorded
  as a change made elsewhere. `rebac.sweep` keeps its signature and returns `requeued = 0`; `sweep_settle_ms` is
  accepted and ignored. With `watch = false` a grant a frozen relay landed late now stands, as SpiceDB holds it.

### Upgrading

- **An upgrade never changes a safety bound.** Re-running the SQL leaves `max_staleness_ms` and
  `max_projection_age_ms` exactly as the install has them, the old defaults (5,000 and 3,600,000) included; the new
  defaults apply to new installs only. To adopt them, an operator sets them:
  `update rebac.config set value = '60000' where key = 'max_staleness_ms';` and
  `update rebac.config set value = '93600000' where key = 'max_projection_age_ms';`.
- Kept at one hour, `max_projection_age_ms` is below the new daily sweep, so `rebacd` refuses to start until either
  the bound is raised as above or `sweep_interval_ms` in `rebac.toml` is set below it (the 0.4 default, 900,000). A 0.4
  (or 0.3) daemon keeps working against the SQL during a rolling upgrade: its beat each second is a lease renewed early,
  its `watch_alive` calls create no Watch lease so Watch grace stays strict, and its `invalidate_closure` and
  `watch_restarted` calls keep failing reads closed without requiring new grants first.
- `rebac.narrow_hook` is now revoked from `PUBLIC`, and `rebac.narrow_seqs` executes only `(text, text[])` hook
  functions owned by schema `rebac`'s owner. Tighten the daemon role's grants as shown in
  [Getting started](https://pgrebac.com/docs/getting-started/#install-the-sql).

## 0.3.0

### Security

- **Also in 0.2.1: a set granted through a via relation is narrowed at commit.** In 0.1.0 to 0.2.0 a
  member who left `group:ops`, or everyone when `workspace#admin@group:ops#member` itself was removed, kept what it
  granted until a refresh. Grants to a set through a via relation are now mirrored in `rebac.set_grant` with their
  object typed (`workspace:w1`); the membership's removal narrows what is under the object, and the grant's removal
  narrows every holder of it, as a grant to a set on the projected type already did. Found by the SpiceDB oracle test
  below.
- **TLS to SpiceDB.** `rebacd` was built without TLS, so an `https://` `spicedb_endpoint` sent the preshared key in
  the clear. It now speaks TLS for `https://`, verified against the public roots or `spicedb_ca_file`, and refuses a
  plaintext `http://` endpoint at a public address unless `spicedb_insecure = true` (loopback and private addresses
  are allowed, a private one with a warning).
- **A grant SpiceDB refused no longer keeps a revoked container.** Narrowing keeps a container the outbox shows
  another direct relation still grants (a demotion is not a revocation), and counted a grant the relay had
  quarantined, which SpiceDB never held: revoking the relation that did grant left the container readable at commit.
- **A tenant name containing the tenant separator is refused** (`RB422`): `acme/eu` and tenant `acme` with id `eu/x`
  named the same objects, and Watch attributed such a change to `acme`.

### Added

- **Grant nodes: a grant to a group or to everyone is stored once.** A grant to a subject set
  (`container#member@group:eng#member`) or a wildcard (`user:*`) is held by its grant node (`#group:eng#member`,
  `#user:*`) in `rebac.readable`, looked up once with the set itself as the subject, and read by every member through
  `rebac.holders_of` at query time. A principal records its memberships from its own lookup (`rebac.node_member`, new)
  and stores only what none of its nodes holds. The fence is still one table and one index (`principal = ANY(holders)`):
  a plan with the HNSW scan outside probes it once per candidate, as in 0.2. A set grant or a wildcard grant refreshes
  one node instead of every member. On the benchmark's tenant (`examples/projection-scale/`) the projection for 100,000
  people is 0.30 GB where 0.2 needed 26.9 GB, and 2.7 GB at a million people. `node_grants = 'off'` keeps 0.2's
  per-principal expansion.
- **Every removal narrows grant nodes at commit:** a membership (its `node_member` row and the member's own copies), a
  grant to a set, an arrow, a wildcard. A stale, unavailable or over-cap node (`max_containers_per_node`, new, one
  million) fails its members closed (`RB503`). A principal's set is as fresh as the oldest lookup behind it, its own
  or a node's; the Watch gap and grace and the closure check use that lookup too. Reading as a node name (`#…`) is
  `RB400`.
- **Several daemons on one database, safely: leader election.** Only the daemon holding a session advisory lock
  (`1919050596, 1`; shadow `1919050596, 2`) runs Watch, the closure check and the sweep; every daemon relays,
  refreshes and serves `/lookup`. Every Watch write is fenced by `rebac.assert_leader(pid, lock_key)` (new), so a
  deposed leader cannot commit another. `leader_election` (on) and `leader_retry_ms` (2 s) are new settings.
- **`POST /lookup` and `GET /status` can require a bearer token** (`lookup_token_env`, the NAME of the variable that
  holds it). A lookup's reply names how many containers a principal reads, and any caller could make the daemon ask
  SpiceDB; with a token set, anything else is a 401. A non-loopback `listen` without a token logs a warning.
- **`GET /metrics`**: `rebac.status()` as Prometheus gauges, plus `rebacd_leader` and `rebacd_watch_current`. No id is
  ever a label; behind the lookup token when one is set.
- **`rebac.rls_bypasses(tbl)`: who reads a fenced table without the fence** (superusers, `BYPASSRLS` roles, an owner
  without FORCE, views without `security_invoker`, materialized views). `rebac.enable_rls` warns about each.
- **SQL:** `rebac.node_member`, `rebac.holders_of`, `rebac.is_node`, `rebac.expanded` (what a principal reads,
  unchecked, for operators), `rebac.stale_nodes`, `rebac.pending_left_nodes`, `rebac.wildcard_closure`,
  `rebac.via_children`, `rebac.set_grant_containers`; `rebac.outbox.narrowed` and `narrowed_containers`; settings
  `node_grants`, `max_containers_per_node`, `wildcard_probe`. `rebac.project` takes the principal's memberships as an
  optional last argument. `rebac.breadth` sums the rows of the principal's holders, so a container held two ways
  counts twice. `rebac.version` changes with a node's rows and with the principal's memberships (with nodes it is a hash
  of every holder's counter, not one counter).
- **Tests.** `crates/rebacd/tests/oracle.rs` compares every principal's set with SpiceDB's LookupResources over
  randomised schemas and relationships: after a backfill, at each revocation's commit, after changes applied from
  Watch, and after the queues drain. `tests/sql/18_grant_nodes.sql` and `19_node_races.sql` (dblink, both orders)
  cover nodes; `tests/upgrade/run.sh` installs 0.2.0 or 0.2.1 (their SQL kept in `tests/upgrade/releases/`), projects,
  applies this SQL twice and checks reads and revocations.
- **CI: through PgBouncer in transaction mode** (`tests/pooler/run.sh`): a session `SET` leaks to the next client and
  `SET LOCAL` does not; a fenced read, a revocation at commit and `set_principal` work through it. **And as on hosted
  Postgres**: the install beside the usual extensions, re-run over itself, and the daemon's calls as a role with
  privileges on schema `rebac` only. Getting started documents both.
- **Docs.** The FAQ answers outages, freshness and zedtokens, RLS bypasses, open transactions after a revocation,
  upgrades and maintenance; NOTICE names the vendored protos' copyright holders.
- **`rebac.prune_outbox(older_than, lim)`** deletes delivered outbox rows a later row of the same relationship
  superseded (7 days by default), keeping what narrowing reads.

### Changed

- **A dropped Watch stream fails closed per principal, not everyone.** In 0.2.0 the heartbeat required the stream, so
  one Watch hiccup made every read in every tenant `RB503` within 5 s. Now the heartbeat is liveness only, and
  `rebac.checked` calls `rebac.watch_ok` (new): a set is read while its own lookup, or the last time the caught-up
  stream was current (`watch_state.current_at`, new), is within `watch_grace_ms` (new `rebac.config` key, 5000).
  Principals looked up since keep reading; `POST /lookup` re-projects any other at once. A live daemon records
  whether Watch is on (`watch_state.watch_required`, `rebac.watch_required`).
- **A revocation that names nobody re-projects whom it narrowed.** An arrow, a set grant or a wildcard removed
  records the holders and node containers it narrowed (`rebac.outbox.narrowed`, `narrowed_containers`), and its
  delivery re-projects them at the delete's token, so a principal who also reads the container another way gets it
  back without waiting for the sweep.
- **`rebac.fenced_ids`' ANN leg probes per candidate.** The planner cannot see what a node holds, so the `in` form may
  plan a reader who is broad through a node as an exact sort; `fenced_ids` now writes its HNSW leg as a probe per
  candidate row, which keeps the HNSW scan outside. Its candidate array is sorted, which made the count three times
  faster for a reader of 21,000 containers.
- **Every schema refusal states its reason** (the closure's messages said "not supported").
- **The quickstart searches through `rebac.fenced_ids`**, and prints the same rows.
- **A relay pass is bounded as a whole** by `relay_statement_timeout_ms`, and its transaction sets
  `idle_in_transaction_session_timeout`, so a hung daemon does not hold the claimed rows' locks.
- **Rust 1.88 or later** builds `rebacd` and `rebac-schema` (the locked dependencies need it); CI builds on it.

### Fixed

- **Reads stay closed through a Watch replay.** In 0.2.0 a reconnected Watch stream counted as current, and
  the heartbeat resumed, after its first replayed message, so reads reopened while revocations made during the outage
  were still being applied. The daemon now reads SpiceDB's head revision when the stream opens (a fully consistent
  CheckPermission, read-only) and counts the stream current only once its position reaches it. `watch_marker` (new,
  off) waits for a marker relationship instead, for a datastore whose revisions cannot be compared.
- **A Watch stream on an idle store goes current.** In 0.2.0 a live daemon with Watch on, restarted against an
  idle in-memory SpiceDB, never heartbeated until the next change, so every read was refused. A first start now
  restarts from the head revision read directly, and a resumed stream whose stored position is the head is current
  at once. Watch now follows every type (relations outside the closure are skipped), so a head past the position
  always means changes the stream delivers.
- **A schema with non-ASCII text outside a comment or string is a parse error.** `rebac_schema::parse`
  panicked on it (a byte index inside a character). SpiceDB refuses such a schema, so `rebacd` reading a live one
  never met it.
- **A relay outage is logged as `grpc:<code>`**, not `other`: the SpiceDB status stayed out of the error.
- **`rebac.fenced_ids` never returns fewer than k rows from an HNSW scan that stopped short** at pgvector's scan
  limit; it answers from the exact path instead.
- **`make dist` names the release**, not the Postgres version PGXS sets as `VERSION`.

### Upgrading from 0.2

Re-run `sql/rebac.sql`. 0.2's rows stay and read as before. The first install forces a sweep, which records memberships
and moves group grants under their nodes, and marks `remirror_pending`: rebacd 0.3 re-reads every tenant's relationships
once at its first start to mirror what 0.2 did not (grants to sets through a via relation, wildcard grants). Until it
has, leaving such a set waits for a refresh, as in 0.2. `rebacd` 0.3 must run with this SQL; while a 0.2 daemon still
runs, set `node_grants = 'off'`. `rebac.node_member` is new: re-run the daemon role's grants.

## 0.2.1

- **Security fix: leaving a subject set granted through a via relation is in force at commit.** With a schema where a
  relation reached through an arrow accepts a subject set (`workspace#admin: user | group#member`, with
  `view = ... + workspace->admin`), two revocations through `rebac.write`, or seen on Watch, did not narrow at commit:
  - a member leaving the set (`group:ops#member@user:ana` deleted): ana kept every container under the workspace;
  - the grant to the set removed (`workspace:w1#admin@group:ops#member` deleted): every member kept them.

  They stayed readable until the member was next re-projected: a refresh queued by the delivery, the sweep (15
  minutes by default) or the freshness bound (one hour). G2 promises both are gone at commit. Grants to a set on the
  projected type itself (`container#member@group:ops#member`) were narrowed correctly and are unaffected, as are
  schemas whose via relations accept no subject set. 0.1.0 and 0.1.1 have the same flaw.

  The fix mirrors a grant to a set through a via relation into `rebac.set_grant`, its object typed (`workspace:w1`),
  so a membership's removal narrows the containers under it; and narrows every holder of those containers when the
  grant itself is removed, under the tenant lock, as a grant to a set on the projected type already did. Their delivery
  now queues those containers for LookupSubjects, so a new grant of this kind reaches members without waiting for the
  sweep. `tests/sql/16_via_sets.sql` covers both.

  **Upgrade:** re-run `sql/rebac.sql` and restart `rebacd` 0.2.1, then backfill each tenant (`rebacd backfill --tenant
  <t>`) to mirror existing grants of this kind; until then their removal still waits for a refresh.

## 0.2.0

- **Benchmarks: the alternatives.** `examples/hybrid-pgvector-768-skewed/alternatives.py` measures row-level security
  (the fence in a policy, a naive `exists` policy, a per-row check function) and filtering after retrieval (fetch the
  unfenced top N, filter, keep 20) on the 768-dimension data. Results and method are in `docs/planner.md`.
- **Revocations made outside `rebac.write` are applied from Watch (G10).** Watch was observe-only; a delete written
  straight to SpiceDB (another service, the `zed` CLI) waited for the sweep (15 minutes) or the freshness bound
  (one hour). `rebacd` now applies each Watch message in one transaction with its position (`rebac.apply_watch`):
  revocations are narrowed at once under the commit's lock order, arrow tuples and set grants are mirrored, and
  everyone affected is refreshed fully consistent. Its own relayed writes are recognised by token and skipped.
- **With Watch on, the heartbeat requires the stream.** While Watch is down or a message cannot be applied, reads fail
  closed (`RB503`) after `max_staleness_ms`. A store that cannot serve Watch needs `watch = false`.
- **A Watch position that cannot be resumed records a gap.** None stored, refused by SpiceDB, or older than
  `watch_resume_max_age_ms` (new, one hour): the stream restarts from head, sets looked up before it are `RB503`
  until re-projected, and the sweep is forced. **Upgrading from 0.1 records one gap on the first start** (0.1's
  position applied nothing): reads are `RB503` until the forced sweep re-projects each principal.
- **`rebac.fenced_ids(p, tbl, q, k, …)`: breadth-routed nearest neighbours.** It counts the reader's candidate rows
  up to `exact_below_rows` (new setting, 5,000) and sorts them exactly below it, or runs the fenced HNSW scan with
  `relaxed_order` above it, so a narrow reader no longer trades recall by accident. Measured crossover: 4,000 to
  5,000 candidate rows.
- **Wildcards on the projected type** (`relation member: user | user:*`). A wildcard grant refreshes every principal
  the tenant knows; its removal narrows every holder of the container at commit (and from Watch), like an arrow's. A
  wildcard on a relation reached through an arrow, or inside a subject set, is still refused.
- **SQL:** `rebac.outbox.origin` (`write` or `watch`), `rebac.watch_state.gap_at`, `rebac.apply_watch`,
  `rebac.watch_restarted`, `rebac.watch_alive`, `rebac.mirror`, `rebac.queue_refreshes`. A refresh queued fully
  consistent (`zedtoken = ''`) stays so when a later enqueue carries a token. The sweep no longer re-sends a
  revocation that a later change seen on Watch superseded.

## 0.1.1

- **The relay's re-narrowing takes no tenant lock.** In 0.1.0 it held the tenant lock shared across its SpiceDB
  writes. A slow SpiceDB could therefore delay an arrow or set-grant revocation past `narrow_lock_timeout_ms` and fail
  its commit.
- **npm: the package is `pg-rebac`** (`npm i pg-rebac`), unscoped.
- **RLS: binding a principal is refused read-only.** `rebac.set_principal` raises `25006` in a read-only transaction
  or on a replica. This is now documented and tested.
- **Benchmarks.** The 128-dimension study's limits are stated beside its numbers. A second run,
  `examples/hybrid-pgvector-768-skewed/`, uses 768 dimensions with skewed containers and reports p50, p95 and p99
  over 1 to 32 clients.
- **Docs.** Removing an arrow or a set grant, once delivered, is scoped under G3 for `at_least_as_fresh`. The cover
  and README carry the 768-dimension numbers with their recall.

## 0.1.0

The first release. Against the pre-release, it:

- **closes the arrow and set-grant revocation race** with a tenant lock. Every projection writer takes it shared;
  such a revocation takes it exclusively before it reads the holders. Revocations through `rebac.write` must commit
  under READ COMMITTED (`RB422` otherwise);
- **adds a freshness bound.** Each set carries `looked_up_at`, and `max_projection_age_ms` (one hour) fails closed
  on an old or unknown one. The heartbeat is liveness only. It also adds `rebac.freshness()` and more columns in
  `rebac.status()`;
- **re-derives the closure on a live schema change.** A change to what grants view fails reads closed (`RB503`)
  until every tenant is rebuilt (`rebac.closure_state`, `closure_check_ms`);
- **makes the RLS policy `RESTRICTIVE`.** `principal_source => 'session'` with `rebac.set_principal` keeps an
  untrusted role from choosing the principal;
- **makes `rebac.project` write a diff.** In a churn test, WAL per round fell from 395 MB to 8.8 MB;
- **adds CI**: Rust, the SQL suite on Postgres 14 to 17, the race tests and the SpiceDB integration test.
