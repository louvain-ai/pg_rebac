---
title: Storages
description: What answers a read, how another storage plugs in beside the projection, and what it must keep.
---

A read is answered by a **storage**. pg_rebac ships one, the projection: each principal's containers, kept by
`rebacd` and narrowed at commit. `rebac.readable_set`, `readable_by`, `breadth`, `version` and the probe
`rebac.fenced_ids` uses are one-line wrappers over the storage in use, so a statement is planned against one storage's
body whole, and each wrapper stays an inlinable SQL function.

```sql
select * from rebac.storages();          -- projection, and any other installed
select rebac.use_storage('projection');  -- always allowed: the projection is kept whichever storage serves
```

Choosing a storage that is not installed is refused, naming what is:

```text
ERROR:  rebac: no storage named "other" is installed (installed: projection)
```

## Another storage

A storage this repository does not ship plugs in through the same seam, in both halves.

**Its SQL** is a file of its own, installed by the `rebac` schema's owner after `sql/rebac.sql` and again after every
upgrade of it. It:

- creates its read bodies, `rebac.readable_set_<name>(p)`, `readable_set_<name>(p, within)`,
  `readable_by_<name>(p, c)`, `breadth_<name>(p)`, `version_<name>(p)` and `fence_<name>(p)`, all owned by the schema
  owner and with the projection's signatures; `rebac.use_storage` refuses a storage missing any of them, naming it;
- defines its hook function `rebac.hook_<name>(event text) returns void`, owned by the schema owner. `rebac.storages()`
  discovers installed storages by their owner-owned `rebac.hook_<name>(text)` functions, never from a writable table,
  so no non-owner role can register or replace a hook.

**Its read contract.** Every storage's read bodies (`readable_set`, `readable_by`, `breadth`) must enforce the fence's
fail-closed checks before returning any row: call `rebac.checked(p)`, or enforce the equivalent checks for tenant
presence (`rebac.tenant()`, `RB400`), non-empty non-node principal (`RB400`), daemon liveness and closure validity
(`rebac.daemon_ok(t)`, `RB503`), Watch gap and grace (`rebac.watch_ok(t, ...)`, `RB503`), retirement (`retired` reads
nothing), and unlinked subjects (`unavailable` raises `RB503`).

**Its hook** (`rebac.hook_<name>(text)`) is told, as it happens, of everything that can leave it behind:

| Event | When |
|---|---|
| `narrow` | A transaction that queued revocations commits (`rebac.narrow_pending`), before the projection narrows |
| `watch_gap` | Watch restarted from SpiceDB's head, its position lost |
| `watch_opening` | A stream opens, before it is caught up |
| `closure_changed` | The closure was invalidated |
| `reinstall` | `sql/rebac.sql` is about to replace the functions that call hooks |
| `serve` | `rebac.use_storage` is about to switch reads to it; it raises if it may not serve |

A hook runs with the rights of whoever caused the event (the writer at commit, the daemon for Watch and the closure,
the owner running `rebac.sql` or `rebac.use_storage`), never through a `SECURITY DEFINER` dispatcher in `rebac.sql`. A
storage that must reach tables a writer cannot (to narrow its index at commit) does that, and only that, in a
`SECURITY DEFINER` function of its own with `search_path = pg_catalog, pg_temp`. A hook that raises fails the statement
that caused the event, so a revocation's commit fails rather than leave a storage wider than the projection; if the
serving storage's hook is missing, `rebac.storage_event` fails closed with `RB503`.

**Its daemon half** implements `rebacd::index::Index`: the Watch applier hands it each message, asked about before its
transaction and applied inside it, before `rebac.apply_watch` records the message; the heartbeat hands it each
checkpoint; its own loops run beside the daemon's; and `rebacd build` and `rebacd verify --index` reach it by name. A
build carries its indexes from the start, through `rebacd::cli::main`. A `rebacd` that does not carry a storage
installed in the database refuses to start, naming it ([rebacd](/docs/rebacd/#indexes)).

An index widens only from Watch, in revision order, and narrows at commit. Watch currency is then the bound on its
staleness, so a storage that keeps one should refuse to start with `watch = false`.

## Schema shapes

The closure refuses a schema the projection cannot narrow soundly, by name ([schema support](/docs/schema-support/)).
A storage that keeps more shapes narrow derives its closure with `rebac_schema::closure_with`, naming them in
`Shapes`: `nested_sets` accepts a subject set whose members are further subject sets, which only a storage that
flattens nested groups can narrow at commit.
