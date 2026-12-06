---
title: Revocations and consistency
description: What is in force at commit, what is eventually consistent, the liveness and freshness bounds, and the guarantees with their limits.
---

## Revocations are in force at commit

Write relationships with `rebac.write` in your own transaction:

```sql
begin;
set local rebac.tenant = 'acme';
select rebac.write('delete', 'container:acme/space-7', 'member', 'user:acme/priya');
-- ... the rest of your transaction ...
commit;   -- priya no longer reads space-7, whether or not SpiceDB or rebacd is up
```

`rebac.write(op, resource, relation, subject)` takes `touch` or `delete` and queues the write in `rebac.outbox`. A
deferred constraint trigger narrows the projection before the transaction commits, so no caller can forget to.

What the trigger does, in order:

1. It takes the net operation per relationship this transaction queued (revoke then grant nets to nothing).
2. It skips a delete whose subject still holds view through another relation, by the outbox's net state. A
   demotion from editor to member is not a revocation.
3. It resolves subjects to principals and follows mirrored arrow edges, so a container's children go with it.
4. It takes the locks in a fixed order, bounded by `narrow_lock_timeout_ms` (5,000 by default): the tenant
   exclusively when the removal names no principal (below), then each principal in sorted order. If a lock cannot
   be taken in time, the COMMIT fails. It never commits an unnarrowed revocation.
5. It deletes the rows and bumps each principal's `rebac.version`.

Functions registered in `rebac.narrow_hook` run inside the same transaction with the tenant and the containers that
were narrowed.

### Exactly what is covered

At commit, exactly, for:

- direct relations (`container#member`);
- relations reached through an arrow (`workspace->admin`);
- memberships of subject sets (`group#member@user:…`).

Two removals narrow everyone who holds a container: an arrow tuple (a file leaving its folder) and a grant to a
subject set. They name no principal, so the trigger holds the tenant exclusively and only then reads who the holders
are. Every refresh holds its tenant shared from before its SpiceDB call until it commits. A refresh already in
flight therefore commits first and is narrowed; one that starts later waits and then subtracts the revocation as
pending. Such a revocation waits for the tenant's refreshes in flight, within `narrow_lock_timeout_ms`.

### READ COMMITTED only

The commit-time delete must see a refresh that committed a moment earlier. Under REPEATABLE READ or SERIALIZABLE it
reads the transaction's first snapshot and cannot, so `rebac.write` refuses a view revocation in such a transaction
with `RB422`. Grants are accepted at any isolation level. READ COMMITTED is the Postgres default.

Arrow, via and set narrowing needs the local edge and set-grant tables to be complete: every such write goes
through `rebac.write`, or the tenant has been backfilled.

## Grants are eventually consistent

A grant shows up after the relay delivers it to SpiceDB and the principal is refreshed. Until then the reader is
briefly narrower, which is the one direction a fence may err.

An application that must not read before its grant is in SpiceDB waits on the ids `rebac.write` answered:
`rebac.relayed(ids)` is false while one of them waits in this tenant's outbox and true once none does. An id with no
row of this tenant's waits for nothing (a write delivered and since pruned, or one that never committed), so `true` is
"nothing of mine still waits", not "this id was written". A write SpiceDB refused is `RB422` with its reason, and so is
a NULL id: neither is a `false` that never turns `true`.

## Consistency of a lookup

By default each refresh asks SpiceDB `at_least_as_fresh` the token SpiceDB returned for the delivery that queued
it. A first read, and anything without a token, is looked up fully consistent. Set `consistency =
"fully_consistent"` in `rebac.toml` to use full consistency for every lookup.

A refresh holds the principal's lock from before its SpiceDB call to its write, and subtracts revocations still
pending in the outbox. So a lookup that began before a revocation cannot write the grant back.

## Two bounds: liveness and freshness

Both fail a read closed with `RB503`. They answer different questions.

**Liveness** (`max_staleness_ms`, 60,000 by default). A heartbeat is a lease: the daemon writes one every third of
the bound, only while it can reach both SpiceDB and Postgres, and once the newest beat is older than the bound, every
read fails closed. A beat proves the daemon is up. It does not prove that any set is current. A longer lease means
fewer writes (three a minute, against one a second before 0.5) and a longer wait before a dead daemon fails reads
closed; revocations through `rebac.write` never wait on it.

**Freshness** (`max_projection_age_ms`, 26 hours by default). Each principal's set carries `looked_up_at`, the
database's clock just before its SpiceDB lookup began. A set older than the bound, or with no lookup time at all, is
not read.

- A `fully_consistent` lookup reflects everything SpiceDB held at that instant.
- An `at_least_as_fresh` lookup may be served from a revision up to SpiceDB's revision quantization older (5 s by
  default).
- Narrowing only removes rows, so it never moves the time.

Freshness bounds what reaches SpiceDB without `rebac.write` (another service, or the `zed` CLI) when Watch is not
applying it (`watch = false`). Those changes are then picked up only by a re-projection, and the
sweep re-projects everyone every `sweep_interval_ms` (a day). Keep the bound above the sweep interval plus the
time a sweep takes to drain; the daemon refuses to start with a sweep interval at or above it. With Watch on, G10
bounds them instead. With `watch = false`, shorten the sweep to the bound you need for such changes.

`rebac.freshness()` reports, per tenant, the oldest lookup among its principals. That is the time through which the
whole tenant reflects SpiceDB, which is in effect the last sweep's completion. `rebac.status()` reports relay lag and
the Watch stream's age beside it. Neither feeds the freshness bound: a slow relay only delays grants, and a Watch
stream that is down fails reads closed per principal, after `watch_grace_ms` (G10).

Set either bound to `0` to turn it off, for a deployment that projects from a static source. Rows written before
an upgrade have no lookup time, and read as `RB503` until the sweep re-projects them.

## Guarantees

| | Guarantee |
|---|---|
| G1 | Every row a query fenced by `rebac.readable_set` returns lies in a container the projection holds for that tenant and principal, at the query's snapshot. No row is returned unless the principal's check passed. |
| G2 | A view revocation written through `rebac.write` in a READ COMMITTED transaction is absent from the projection when that transaction commits, as scoped above, including against a refresh that races it. |
| G3 | No refresh can restore a container whose revocation is pending in the outbox, or anything for a retired principal. Once delivered, an arrow or set-grant removal can be regrown by an `at_least_as_fresh` refresh with an older token served inside SpiceDB's quantization window, until the refresh its delivery queues at the delete's token; `fully_consistent` closes this (reasoned, not observed). |
| G4 | A refresh queued by a delivery is looked up at least as fresh as the token that delivery was written at. |
| G5 | Every key carries the tenant. A reference with another tenant's prefix is refused by `rebac.write`, maps to nobody, and is dropped from a lookup. |
| G6 | An unknown principal, a missing tenant, a daemon that is not live, a set too old or of unknown age, an unavailable lookup and an over-cap set each raise. None is an empty set, or a wider one. |
| G7 | A set is read only while the SpiceDB lookup behind it began within `max_projection_age_ms`. Liveness is a separate bound. |
| G8 | A change to what grants view in the live schema fails every read closed until every tenant is rebuilt under the new closure, and each principal looked up before it until it is re-projected. Noticed within `closure_check_ms` (10 s). |
| G10 | A revocation made directly in SpiceDB leaves the projection within Watch's delivery plus one transaction (26 to 50 ms in one integration test, SpiceDB in memory on the same host), or reads fail closed per principal: with the stream down or a message unapplied, a principal is `RB503` once both its own lookup and the last time the stream was current are older than `watch_grace_ms` (5 s), a reconnected stream counts as current only once it reaches the head revision read when it opened, and an unresumable position fails the principals looked up before it until re-projected. A daemon ends its lease on currency when the stream drops; one that dies without doing so leaves it standing at most `max_staleness_ms`. |

## Not guaranteed

- **Writes not made through `rebac.write`**, by another service or the `zed` CLI, are not in force at commit: G2 does
  not cover them. G10 narrows them from Watch; with `watch = false`, only the
  sweep and the freshness bound (G7) do.
- **The still-held rule** reads the outbox's net state, so it is exact only when every view relation is written
  through `rebac.write`.
- **Caveats, expiring relationships and exclusion** are refused when the daemon starts, not evaluated.
- **A read replica** holds G2 only once its replay has passed the commit.
