//! The daemon's loops: relay, refresh, resource refresh, sweep, heartbeat, Watch and the closure check. Each sleeps
//! until it is woken (`crate::wake`) or its next piece of work is due, so an idle daemon leaves Postgres idle.

use crate::{config::Mode, project, relay, wake::sleep_or_wake, Ctx};
use futures::{stream, StreamExt};
use std::{
    sync::{atomic::Ordering, Arc},
    time::Duration,
};
use tokio::sync::watch;

fn backoff(failures: u32, base: Duration) -> Duration {
    (base * 2u32.saturating_pow(failures.min(6))).min(Duration::from_secs(10))
}

/// Relay the outbox: a pass whenever a write commits (`rebac_outbox`), passes back to back while there is work, and a
/// doubling wait after a failure.
pub async fn relay_loop(ctx: Arc<Ctx>, mut stop: watch::Receiver<bool>) {
    let first_retry = Duration::from_millis(ctx.config.relay_idle_ms);
    let mut failures = 0u32;
    while !*stop.borrow() {
        match relay::relay_once(&ctx).await {
            Ok(0) => {
                failures = 0;
                sleep_or_wake(&ctx, &ctx.wake.relay, None, &mut stop).await;
            }
            Ok(_) => failures = 0,
            Err(e) => {
                failures += 1;
                if failures == 1 {
                    tracing::error!(error = %crate::logs::kind_of(&e), "relay pass failed");
                }
                let wait = backoff(failures, first_retry);
                tokio::select! { () = tokio::time::sleep(wait) => {}, _ = stop.changed() => {} }
            }
        }
    }
    tracing::debug!("relay_loop stopped");
}

/// Work both refresh queues: passes back to back while there is work; idle, until a refresh is queued
/// (`rebac_refresh`) or the next queued row is due (`rebac.refresh_due_ms`: a retry's backoff, a dead daemon's lease).
pub async fn refresh_loop(ctx: Arc<Ctx>, mut stop: watch::Receiver<bool>) {
    let after_failure = Duration::from_millis(ctx.config.refresh_idle_ms);
    let n = ctx.config.refresh_concurrency;
    while !*stop.borrow() {
        let wait = match refresh_pass(&ctx, n).await {
            Ok(0) => match next_refresh_due(&ctx).await {
                Ok(due) => due,
                Err(e) => {
                    tracing::error!(error = %crate::logs::kind_of(&e), "could not read when the next refresh is due");
                    Some(after_failure)
                }
            },
            Ok(_) => continue,
            Err(e) => {
                tracing::error!(error = %crate::logs::kind_of(&e), "refresh pass failed");
                Some(after_failure)
            }
        };
        sleep_or_wake(&ctx, &ctx.wake.refresh, wait, &mut stop).await;
    }
    tracing::debug!("refresh_loop stopped");
}

/// How long until a queued refresh can be claimed; None when both queues are empty.
async fn next_refresh_due(ctx: &Ctx) -> anyhow::Result<Option<Duration>> {
    let due: Option<i64> = ctx
        .pool
        .get()
        .await?
        .query_one("select rebac.refresh_due_ms()", &[])
        .await?
        .get(0);
    Ok(due.map(|ms| Duration::from_millis(u64::try_from(ms).unwrap_or(0))))
}

/// One pass over both refresh queues. Returns how many items it worked.
pub async fn refresh_pass(ctx: &Ctx, concurrency: usize) -> anyhow::Result<usize> {
    // Claim a few rounds of work per pass, so the workers do not wait on the queue between principals.
    let limit = i32::try_from(concurrency.saturating_mul(4)).unwrap_or(i32::MAX);
    let client = ctx.pool.get().await?;
    let principals = client
        .query(
            "select tenant, principal, zedtoken, generation from rebac.claim_refresh($1, $2)",
            &[&limit, &ctx.config.refresh_lease_ms],
        )
        .await?;
    let resources = client
        .query(
            "select tenant, resource, zedtoken, generation from rebac.claim_refresh_resource($1, $2)",
            &[&limit, &ctx.config.refresh_lease_ms],
        )
        .await?;
    drop(client);
    let worked = principals.len() + resources.len();
    refresh_principals(ctx, principals, concurrency).await;
    refresh_resources(ctx, resources).await?;
    Ok(worked)
}

/// Re-project each claimed principal, `concurrency` at a time, and record the outcome on its queue row.
async fn refresh_principals(ctx: &Ctx, claimed: Vec<tokio_postgres::Row>, concurrency: usize) {
    stream::iter(claimed)
        .for_each_concurrent(concurrency, |row| async move {
            let (tenant, principal, token, generation): (String, String, Option<String>, i64) =
                (row.get(0), row.get(1), row.get(2), row.get(3));
            let result = project::refresh_one(
                ctx,
                &tenant,
                &principal,
                token.as_deref(),
                ctx.config.deadline(),
            )
            .await;
            let Ok(db) = ctx.pool.get().await else { return };
            let recorded = match result {
                Ok(_) => {
                    db.execute(
                        "select rebac.complete_refresh($1, $2, $3)",
                        &[&tenant, &principal, &generation],
                    )
                    .await
                }
                Err(e) => {
                    db.execute(
                        "select rebac.fail_refresh($1, $2, $3)",
                        &[&tenant, &principal, &e.to_string()],
                    )
                    .await
                }
            };
            if let Err(e) = recorded {
                tracing::error!(error = %crate::logs::kind(&e), "could not record a refresh outcome");
            }
        })
        .await;
}

/// Ask SpiceDB who views each claimed resource now, and queue those readers (`rebac.complete_refresh_resource`).
async fn refresh_resources(ctx: &Ctx, claimed: Vec<tokio_postgres::Row>) -> anyhow::Result<()> {
    if claimed.is_empty() {
        return Ok(());
    }
    // With grant nodes on, a resource's readers include the subject sets that view it: their nodes are re-projected
    // too (an arrow tuple moving a file under a space a group reads, say).
    let sets: Vec<(String, String)> = ctx
        .pool
        .get()
        .await?
        .query(
            "select resource_type, relation from rebac.view_relation where kind = 'set' and rebac.nodes_on()
             order by 1, 2",
            &[],
        )
        .await?
        .iter()
        .map(|r| (r.get(0), r.get(1)))
        .collect();
    for row in claimed {
        let (tenant, resource, token, generation): (String, String, Option<String>, i64) =
            (row.get(0), row.get(1), row.get(2), row.get(3));
        let found = viewers(ctx, &resource, &sets, token.as_deref()).await;
        let db = ctx.pool.get().await?;
        match found {
            Ok(subjects) => {
                db.execute(
                    "select rebac.complete_refresh_resource($1, $2, $3, $4, $5)",
                    &[&tenant, &resource, &generation, &subjects, &token],
                )
                .await?;
            }
            Err(e) => {
                tracing::warn!(error = %crate::logs::kind(&e), "a resource's readers could not be looked up; retried");
                db.execute(
                    "select rebac.fail_refresh_resource($1, $2)",
                    &[&tenant, &resource],
                )
                .await?;
            }
        }
    }
    Ok(())
}

/// Who views a resource now, per SpiceDB: the subjects of each projected subject type, and the subject sets of each
/// `(type, relation)` in `sets` (`group:acme/eng#member`).
async fn viewers(
    ctx: &Ctx,
    resource: &str,
    sets: &[(String, String)],
    token: Option<&str>,
) -> Result<Vec<String>, tonic::Status> {
    let perm = &ctx.projection.permission;
    let deadline = ctx.config.deadline();
    let mut out = Vec::new();
    for ty in ctx.projection.subject_types() {
        out.extend(
            ctx.spicedb
                .lookup_subjects(resource, perm, ty, None, token, deadline)
                .await?,
        );
    }
    for (ty, rel) in sets {
        out.extend(
            ctx.spicedb
                .lookup_subjects(resource, perm, ty, Some(rel), token, deadline)
                .await?,
        );
    }
    Ok(out)
}

/// The backstop: once every `sweep_interval_ms` the leader re-projects everyone (`rebac.sweep`). It sleeps until the
/// sweep is due (`rebac.sweep_due_ms`), or until a Watch gap forces it (`rebac_sweep`); a daemon that does not lead
/// looks again every `leader_retry_ms`, without asking Postgres.
pub async fn sweep_loop(ctx: Arc<Ctx>, mut stop: watch::Receiver<bool>) {
    let not_leading = Duration::from_millis(ctx.config.leader_retry_ms.max(100));
    while !*stop.borrow() {
        let wait = if crate::leader::is_leader(&ctx) {
            match sweep_if_due(&ctx).await {
                Ok(wait) => wait,
                Err(e) => {
                    tracing::error!(error = %crate::logs::kind_of(&e), "permission sweep failed");
                    Duration::from_secs(60)
                }
            }
        } else {
            not_leading
        };
        sleep_or_wake(&ctx, &ctx.wake.sweep, Some(wait), &mut stop).await;
    }
}

/// Sweep when due; return how long until the next one.
async fn sweep_if_due(ctx: &Ctx) -> anyhow::Result<Duration> {
    let c = ctx.pool.get().await?;
    let interval = ctx.config.sweep_interval_ms;
    let due: i64 = c
        .query_one("select rebac.sweep_due_ms($1)", &[&interval])
        .await?
        .get(0);
    if due > 0 {
        return Ok(Duration::from_millis(u64::try_from(due).unwrap_or(0)));
    }
    let principals: i64 = c
        .query_one(
            "select principals from rebac.sweep($1, 0, false)",
            &[&interval],
        )
        .await?
        .get(0);
    if principals > 0 {
        tracing::info!(principals, "permission sweep");
    }
    Ok(Duration::from_millis(u64::try_from(interval).unwrap_or(0)))
}

/// The heartbeat the liveness bound reads, as a lease. SpiceDB is asked every `heartbeat_ms`; Postgres is written
/// only to renew the lease, every third of `max_staleness_ms`, and only while SpiceDB answers, so a daemon that is
/// down or cut off from SpiceDB lets it run out and reads fail closed. It does NOT require the Watch stream: a dropped
/// stream is judged per principal in SQL (`rebac.watch_ok`).
pub async fn heartbeat_loop(ctx: Arc<Ctx>, mut stop: watch::Receiver<bool>) {
    let every = Duration::from_millis(ctx.config.heartbeat_ms);
    let mut was_ok = true;
    let mut renew_at = tokio::time::Instant::now();
    while !*stop.borrow() {
        let mut ok = ctx
            .spicedb
            .read_schema(Duration::from_millis(ctx.config.heartbeat_ms.max(500) * 2))
            .await
            .is_ok();
        if ok && tokio::time::Instant::now() >= renew_at {
            match renew_lease(&ctx).await {
                Ok(()) => renew_at = tokio::time::Instant::now() + ctx.renew_every(),
                Err(_) => ok = false,
            }
        }
        if !ok {
            // Renewed the moment both answer again.
            renew_at = tokio::time::Instant::now();
        }
        if ok != was_ok {
            if ok {
                tracing::info!("heartbeat resumed");
            } else {
                tracing::warn!("heartbeat stopped: SpiceDB or Postgres unavailable; reads fail closed past the bound");
            }
            was_ok = ok;
        }
        tokio::select! { () = tokio::time::sleep(every) => {}, _ = stop.changed() => {} }
    }
    tracing::debug!("heartbeat_loop stopped");
}

/// One beat. It returns the lease's length, so a change to `max_staleness_ms` reaches the daemon's cadence.
async fn renew_lease(ctx: &Ctx) -> anyhow::Result<()> {
    let lease: i64 = ctx
        .pool
        .get()
        .await?
        .query_one("select rebac.heartbeat('*')", &[])
        .await?
        .get(0);
    ctx.lease_ms
        .store(u64::try_from(lease).unwrap_or(0), Ordering::Relaxed);
    Ok(())
}

/// Watch, applied. Follows SpiceDB's changes to the closure's types and applies the ones that did not come through
/// `rebac.write` (another service, the zed CLI) as if they had (`rebac.apply_watch`): a revocation is narrowed in the
/// same transaction that records the stream's position, under the commit's lock order; a grant is a refresh.
///
/// While the stream is down, or a message cannot be applied, `Ctx::watch_current` is false and
/// `watch_state.current_at` stops moving, so `rebac.watch_ok` fails closed every principal not looked up since, once
/// `watch_grace_ms` passes. A reconnect resumes from the applied position, which replays
/// what was missed. A position that cannot be resumed (none stored, refused by SpiceDB, or older than
/// `watch_resume_max_age_ms`, past which SpiceDB may have garbage-collected changes without saying so) restarts from
/// SpiceDB's head and records a gap: every set looked up before it fails closed until the sweep it forces re-projects
/// it. In shadow mode changes are only counted.
pub async fn watch_loop(ctx: Arc<Ctx>, mut stop: watch::Receiver<bool>) {
    let mut failures = 0u32;
    while !*stop.borrow() {
        if !crate::leader::is_leader(&ctx) {
            ctx.watch_current.store(false, Ordering::SeqCst);
            tokio::select! { () = tokio::time::sleep(Duration::from_millis(200)) => {}, _ = stop.changed() => {} }
            continue;
        }
        let r = watch_once(&ctx, &mut stop).await;
        ctx.watch_current.store(false, Ordering::SeqCst);
        end_currency(&ctx).await;
        if *stop.borrow() {
            return;
        }
        failures += 1;
        match r {
            Ok(Resume::Reset) => {
                failures = 0;
                continue;
            }
            Ok(Resume::Same) => {}
            Err(e) => {
                if failures == 1 {
                    tracing::warn!(error = %crate::logs::kind_of(&e), "watch stream ended; reconnecting (reads fail closed meanwhile)");
                }
            }
        }
        tokio::select! { () = tokio::time::sleep(backoff(failures, Duration::from_millis(500))) => {}, _ = stop.changed() => {} }
    }
    tracing::debug!("watch_loop stopped");
}

/// The stream is no longer current: end its lease now rather than let it run out (`rebac.watch_lost`), dating
/// currency to the last moment this daemon knew it. Fenced, so a daemon that lost the leader lock never ends its
/// successor's lease; if Postgres cannot be reached the lease runs out on its own.
async fn end_currency(ctx: &Ctx) {
    if ctx.config.mode != Mode::Live {
        return;
    }
    let since_ms: Option<f64> = ctx
        .watch_current_at
        .lock()
        .ok()
        .and_then(|mut at| at.take())
        .map(|at| at.elapsed().as_secs_f64() * 1000.0);
    if let Err(e) = crate::leader::fenced_execute(
        ctx,
        "select rebac.watch_lost(now() - $1 * interval '1 millisecond')",
        &[&since_ms],
    )
    .await
    {
        tracing::debug!(error = %crate::logs::kind_of(&e), "could not end the Watch lease; it runs out on its own");
    }
}

/// The stream was current at `at`, as far as this daemon knows.
fn known_current(ctx: &Ctx, at: std::time::Instant) {
    if let Ok(mut known) = ctx.watch_current_at.lock() {
        *known = Some(known.map_or(at, |k| k.max(at)));
    }
}

/// How the next stream opens.
enum Resume {
    /// From the applied position, as stored.
    Same,
    /// The position was dropped: from SpiceDB's head, with a gap, at once.
    Reset,
}

/// An error that says the position itself cannot be resumed (as opposed to SpiceDB being unreachable): restart from
/// head. SpiceDB refuses a stale or foreign revision with one of these codes; an outage is anything else.
#[must_use]
pub fn position_refused(s: &tonic::Status) -> bool {
    use tonic::Code;
    matches!(
        s.code(),
        Code::InvalidArgument | Code::OutOfRange | Code::FailedPrecondition | Code::NotFound
    )
}

/// Where this daemon keeps its Watch position: a shadow daemon never moves the live one's.
fn scope(ctx: &Ctx) -> &'static str {
    match ctx.config.mode {
        Mode::Live => "watch_applied",
        Mode::Shadow => "watch_shadow",
    }
}

/// The position to resume from, or None when it must restart from head.
async fn resume_position(ctx: &Ctx) -> anyhow::Result<Option<String>> {
    // Clamped to about 30,000 years, so the interval it makes in SQL cannot overflow.
    let max_age_ms = i64::try_from(ctx.config.watch_resume_max_age_ms)
        .unwrap_or(i64::MAX)
        .min(1_000_000_000_000_000);
    let row = ctx
        .pool
        .get()
        .await?
        .query_opt(
            "select zedtoken, coalesce(now() - watched_at <= $2::bigint * interval '1 millisecond', false)
             from rebac.watch_state where scope = $1",
            &[&scope(ctx), &max_age_ms],
        )
        .await?;
    let Some(row) = row else { return Ok(None) };
    let (token, recent): (Option<String>, bool) = (row.get(0), row.get(1));
    Ok(match token.filter(|t| !t.is_empty()) {
        Some(t) if recent => Some(t),
        Some(_) => {
            tracing::warn!(
                "the Watch position is older than watch_resume_max_age_ms: restarting from head (sets looked up before fail closed until re-projected)"
            );
            None
        }
        None => None,
    })
}

/// Every type is watched (an empty filter). `rebac.apply_watch` skips relations outside the closure, and watching all of
/// them means every revision past a stored position carries something the stream delivers, which is what lets a
/// resumed stream compare its position with the head exactly (an idle store's head is its last delivered revision).
fn types_watched() -> Vec<String> {
    Vec::new()
}

/// Make sure a Watch position is stored, restarting from head (with a gap) when none is. The backfill calls this
/// before it projects anything, so a daemon started after it resumes from there and never needs the gap.
pub async fn ensure_watch_position(ctx: &Ctx) -> anyhow::Result<()> {
    if !ctx.config.watch || ctx.config.mode != Mode::Live || resume_position(ctx).await?.is_some() {
        return Ok(());
    }
    // From SpiceDB's head revision, read directly: an idle store may send a new stream nothing to take it from.
    let token = head_token(ctx).await?;
    ctx.pool
        .get()
        .await?
        .execute("select rebac.watch_restarted($1)", &[&token])
        .await?;
    Ok(())
}

/// SpiceDB's head revision as a ZedToken, read-only (a fully consistent CheckPermission of a probe object; its answer
/// is ignored).
pub async fn head_token(ctx: &Ctx) -> anyhow::Result<String> {
    let p = &ctx.projection;
    let probe = |t: &str| format!("{t}:__rebac_head_probe");
    Ok(ctx
        .spicedb
        .head_revision(
            &probe(&p.resource_type),
            &p.permission,
            &probe(p.default_subject_type()),
            ctx.config.deadline(),
        )
        .await?)
}

/// The stream is caught up: current as of when the head was read (`opened`), not now, since what was committed after
/// it may still be in flight.
async fn mark_caught_up(ctx: &Ctx, opened: std::time::Instant) -> anyhow::Result<()> {
    ctx.watch_current.store(true, Ordering::SeqCst);
    known_current(ctx, opened);
    let since_ms = opened.elapsed().as_secs_f64() * 1000.0;
    crate::leader::fenced_execute(
        ctx,
        "select rebac.watch_alive(now() - $1 * interval '1 millisecond', true)",
        &[&since_ms],
    )
    .await?;
    Ok(())
}

/// Where a reopened stream counts as caught up: past a head revision, or at the marker's own revision.
enum CatchUp {
    Past(crate::revision::Revision),
    Marker(String),
}

impl CatchUp {
    fn reached(&self, token: Option<&str>) -> bool {
        let Some(token) = token else { return false };
        match self {
            CatchUp::Marker(m) => token == m,
            CatchUp::Past(head) => crate::revision::of_token(token)
                .and_then(|r| crate::revision::covers(&r, head))
                .unwrap_or(false),
        }
    }
}

async fn catch_up_target(ctx: &Ctx) -> anyhow::Result<CatchUp> {
    if ctx.config.watch_marker {
        return Ok(CatchUp::Marker(write_marker(ctx).await?));
    }
    let head = head_token(ctx).await?;
    match crate::revision::of_token(&head) {
        Some(r) => Ok(CatchUp::Past(r)),
        None => anyhow::bail!(
            "cannot read a revision from SpiceDB's ZedToken, so a resumed Watch stream cannot tell when its replay is done; \
             set watch_marker = true (reads stay closed meanwhile)"
        ),
    }
}

/// The object id of the marker relationship the Watch loop touches (`watch_marker = true`) to learn where a replay ends. It carries no tenant
/// prefix, so it maps to nobody (G5); the loop also drops it before `rebac.apply_watch` sees it.
pub const WATCH_MARKER: &str = "__rebac_watch_marker";

/// Write `<resource_type>:__rebac_watch_marker#<a direct relation>@<default subject type>:__rebac_watch_marker` and
/// return the token SpiceDB wrote it at, a revision the Watch stream delivers. It is deleted first: SpiceDB reports no
/// update for a TOUCH of a relationship it already holds (v1.56.2, both datastores), so only a touch that creates it is
/// an event.
pub async fn write_marker(ctx: &Ctx) -> anyhow::Result<String> {
    let p = &ctx.projection;
    let rel: Option<String> = ctx
        .pool
        .get()
        .await?
        .query_opt(
            "select relation from rebac.view_relation where resource_type = $1 and kind = 'direct' order by relation limit 1",
            &[&p.resource_type],
        )
        .await?
        .map(|r| r.get(0));
    let rel = rel.ok_or_else(|| {
        anyhow::anyhow!(
            "the closure names no direct relation on {} for the Watch marker",
            p.resource_type
        )
    })?;
    let mut op = crate::spicedb::TupleOp {
        touch: false,
        resource: format!("{}:{WATCH_MARKER}", p.resource_type),
        relation: rel.clone(),
        subject: format!("{}:{WATCH_MARKER}", p.default_subject_type()),
    };
    ctx.spicedb
        .write(&[op.clone()], ctx.config.deadline())
        .await?;
    op.touch = true;
    ctx.spicedb
        .write(&[op], ctx.config.deadline())
        .await
        .map_err(|e| {
            anyhow::anyhow!(
                "SpiceDB refused the Watch marker {}:{WATCH_MARKER}#{rel}@{}:{WATCH_MARKER} ({:?}); the relation must accept {} directly",
                p.resource_type, p.default_subject_type(), e.code(), p.default_subject_type()
            )
        })?
        .ok_or_else(|| anyhow::anyhow!("SpiceDB wrote the Watch marker at no token"))
}

/// One Watch message as `rebac.apply_watch`'s parallel arrays.
#[derive(Debug, Default)]
pub struct WatchRows {
    pub ops: Vec<&'static str>,
    pub resources: Vec<String>,
    pub relations: Vec<String>,
    pub subjects: Vec<String>,
}

/// One Watch message as `rebac.apply_watch`'s arrays. A TOUCH carrying a caveat or an expiry is applied as a removal
/// (fail closed, then refreshed): the closure refuses both, so only a schema the daemon has not re-checked yet can
/// produce one.
fn watch_rows(msg: &crate::authzed::api::v1::WatchResponse) -> WatchRows {
    use crate::authzed::api::v1::relationship_update::Operation;
    let mut rows = WatchRows::default();
    for update in &msg.updates {
        let Some(rel) = &update.relationship else {
            continue;
        };
        let (Some(resource), Some(subject)) = (&rel.resource, &rel.subject) else {
            continue;
        };
        let Some(object) = &subject.object else {
            continue;
        };
        if resource.object_id == WATCH_MARKER {
            continue;
        }
        let narrows = update.operation == Operation::Delete as i32
            || rel.optional_caveat.is_some()
            || rel.optional_expires_at.is_some();
        rows.ops.push(if narrows { "delete" } else { "touch" });
        rows.resources
            .push(format!("{}:{}", resource.object_type, resource.object_id));
        rows.relations.push(rel.relation.clone());
        rows.subjects.push(if subject.optional_relation.is_empty() {
            format!("{}:{}", object.object_type, object.object_id)
        } else {
            format!(
                "{}:{}#{}",
                object.object_type, object.object_id, subject.optional_relation
            )
        });
    }
    rows
}

/// The position the next stream opens from. A live daemon with none to resume restarts from SpiceDB's head revision,
/// read directly, and records the gap before anything is applied, so the stream it opens is an ordinary resumed one
/// (an idle store may send a stream opened at "now" nothing at all, not even the reply that completes the open). A
/// shadow daemon with none opens at "now".
async fn start_position(ctx: &Ctx, apply: bool) -> anyhow::Result<Option<String>> {
    let from = resume_position(ctx).await?;
    if from.is_some() || !apply {
        return Ok(from);
    }
    let head = head_token(ctx).await?;
    crate::leader::fenced_execute(ctx, "select rebac.watch_restarted($1)", &[&head]).await?;
    tracing::warn!("Watch restarted from SpiceDB's head: sets looked up before now fail closed until the forced sweep re-projects them");
    Ok(Some(head))
}

/// When a stream is current. A resumed stream first replays what happened while it was down, and nothing in a Watch
/// message says where that replay ends (SpiceDB sends a checkpoint after every revision it delivers, replayed or not).
/// So the daemon reads SpiceDB's head revision first (a fully consistent CheckPermission, read-only) and counts the
/// stream current only once a message's position is at or past it (`crate::revision`): Watch delivers in revision
/// order, so by then every change committed before the stream opened has been delivered and, in order, applied.
/// Until then `watch_state.current_at` does not move, so the replay is never taken for currency. `watch_marker =
/// true` instead touches a marker relationship once the stream is open and waits for its revision, for a datastore
/// whose revisions `crate::revision` cannot compare.
///
/// An idle store sends a resumed stream nothing at all, not even the reply that completes the open (SpiceDB's
/// in-memory datastore sends no idle checkpoint). Its head is then the stored position itself, so the stream is
/// current at once, before the open completes. Every type is watched (`rebac.apply_watch` skips relations outside the
/// closure), so any revision past the stored position carries a change the stream delivers: a head past the position
/// always means a replay to wait for, never a quiet store.
struct Currency {
    apply: bool,
    caught_up: bool,
    /// When the head was read: a caught-up stream is current as of then.
    opened: std::time::Instant,
    target: Option<CatchUp>,
}

impl Currency {
    async fn open(ctx: &Ctx, apply: bool, from: Option<&str>) -> anyhow::Result<Self> {
        let mut currency = Self {
            apply,
            caught_up: false,
            opened: std::time::Instant::now(),
            target: None,
        };
        if apply {
            // Not caught up yet: no lease stands for this stream, whatever an earlier leader left.
            crate::leader::fenced_execute(ctx, "select rebac.watch_opening()", &[]).await?;
        }
        if apply && !ctx.config.watch_marker {
            currency.target = Some(catch_up_target(ctx).await?);
        }
        currency.observe(ctx, from).await?;
        Ok(currency)
    }

    /// With `watch_marker`, the marker is touched once the stream is open, so its revision is one the stream delivers.
    async fn stream_opened(&mut self, ctx: &Ctx) -> anyhow::Result<()> {
        if self.apply && self.target.is_none() {
            self.target = Some(catch_up_target(ctx).await?);
        }
        Ok(())
    }

    /// Caught up and applying: `rebac.watch_alive` is told on every tick.
    fn beating(&self) -> bool {
        self.apply && self.caught_up
    }

    /// Still replaying: the catch-up deadline applies.
    fn replaying(&self) -> bool {
        self.apply && !self.caught_up
    }

    /// The stream has applied everything through `token`.
    async fn observe(&mut self, ctx: &Ctx, token: Option<&str>) -> anyhow::Result<()> {
        if !self.caught_up && self.target.as_ref().is_some_and(|t| t.reached(token)) {
            self.caught_up = true;
            mark_caught_up(ctx, self.opened).await?;
            tracing::debug!(
                "Watch caught up: the stream is at or past the revision read when it opened"
            );
        }
        Ok(())
    }
}

/// Connected, and everything delivered is applied: the position is current as of now, and the lease on it renewed.
/// A checkpoint delivered since the last beat (`checkpoint`) is stored as the applied position in the same
/// transaction: it carried no change, so it is not worth a transaction of its own. Each index is handed it first.
async fn beat(ctx: &Ctx, checkpoint: Option<String>) -> anyhow::Result<()> {
    if !crate::leader::is_leader(ctx) {
        anyhow::bail!("no longer the leader: stopping the Watch stream");
    }
    let mut db = ctx.pool.get().await?;
    let tx = db.transaction().await?;
    crate::leader::assert_leader(ctx, &tx).await?;
    tx.execute("select rebac.watch_alive(null, true)", &[])
        .await?;
    known_current(ctx, std::time::Instant::now());
    if let Some(position) = checkpoint {
        for index in &ctx.indexes {
            index.checkpoint(&tx, &position).await?;
        }
        tx.execute(
            "update rebac.watch_state set zedtoken = $1 where scope = 'watch_applied'",
            &[&position],
        )
        .await?;
    }
    tx.commit().await?;
    Ok(())
}

/// Apply one message in one transaction with its position, fenced (`rebac.apply_watch`), each index first
/// (`crate::index`). Returns the position.
async fn apply_message(
    ctx: &Ctx,
    msg: &crate::authzed::api::v1::WatchResponse,
    apply: bool,
) -> anyhow::Result<Option<String>> {
    let token = msg.changes_through.as_ref().map(|t| t.token.clone());
    let rows = watch_rows(msg);
    let change = crate::index::Change {
        message: msg,
        rows: &rows,
        token: token.as_deref(),
    };
    let indexes = if apply { ctx.indexes.as_slice() } else { &[] };
    let mut asked = Vec::with_capacity(indexes.len());
    for index in indexes {
        asked.push(index.ask(ctx, &change).await?);
    }
    let mut db = ctx.pool.get().await?;
    let tx = db.transaction().await?;
    crate::leader::assert_leader(ctx, &tx).await?;
    for (index, asked) in indexes.iter().zip(asked) {
        index.apply(ctx, &tx, &change, asked).await?;
    }
    let row = tx
        .query_one(
            "select external, narrowed from rebac.apply_watch($1, $2, $3, $4, $5, $6, $7)",
            &[
                &rows.ops,
                &rows.resources,
                &rows.relations,
                &rows.subjects,
                &token,
                &apply,
                &ctx.spicedb.wrote(msg),
            ],
        )
        .await?;
    tx.commit().await?;
    if ctx.watch_current.load(Ordering::SeqCst) {
        known_current(ctx, std::time::Instant::now());
    }
    let (external, narrowed): (i32, i32) = (row.get(0), row.get(1));
    if external > 0 {
        tracing::info!(
            external,
            narrowed,
            "applied relationship changes not made through rebac.write"
        );
    }
    Ok(token)
}

async fn watch_once(ctx: &Ctx, stop: &mut watch::Receiver<bool>) -> anyhow::Result<Resume> {
    let apply = ctx.config.mode == Mode::Live;
    let from = start_position(ctx, apply).await?;
    // Only a stream resumed from a stored position can have that position refused.
    let resumed = from.is_some();
    let mut currency = Currency::open(ctx, apply, from.as_deref()).await?;
    // A caught-up stream renews its lease on currency at the heartbeat's cadence, not every second.
    let mut alive = tokio::time::interval(ctx.renew_every());
    let open = ctx.spicedb.watch(types_watched(), from);
    tokio::pin!(open);
    let opened = loop {
        tokio::select! {
            s = &mut open => break s,
            _ = alive.tick(), if currency.beating() => beat(ctx, None).await?,
            _ = stop.changed() => return Ok(Resume::Same),
        }
    };
    let mut stream = match opened {
        Ok(s) => s,
        Err(e) if resumed && position_refused(&e) => return drop_position(ctx, &e).await,
        Err(e) => return Err(e.into()),
    };
    currency.stream_opened(ctx).await?;
    let catch_up_within = 6 * ctx.config.deadline();
    let catch_up_by = tokio::time::Instant::now() + catch_up_within;
    let mut first = true;
    let mut checkpoint: Option<String> = None;
    loop {
        let msg = tokio::select! {
            m = stream.message() => m,
            _ = alive.tick(), if currency.beating() => {
                beat(ctx, checkpoint.take()).await?;
                continue;
            }
            () = tokio::time::sleep_until(catch_up_by), if currency.replaying() => {
                anyhow::bail!("Watch did not reach the revision read when it opened within {catch_up_within:?}; reopening (reads stay closed)");
            }
            _ = stop.changed() => return Ok(Resume::Same),
        };
        let msg = match msg {
            Ok(Some(m)) => m,
            Ok(None) => return Ok(Resume::Same),
            // A stale position may only be refused on the stream's first message.
            Err(e) if first && resumed && position_refused(&e) => {
                return drop_position(ctx, &e).await
            }
            Err(e) => return Err(e.into()),
        };
        first = false;
        // A live stream's checkpoint (no change; the Postgres datastore sends one about every 5 s when idle) is applied
        // by remembering its position until the next beat: an idle store costs Postgres nothing per checkpoint.
        let token = if apply && msg.updates.is_empty() && !msg.schema_updated {
            let position = msg.changes_through.as_ref().map(|t| t.token.clone());
            checkpoint = position.clone().or(checkpoint);
            position
        } else {
            checkpoint = None;
            apply_message(ctx, &msg, apply).await?
        };
        currency.observe(ctx, token.as_deref()).await?;
        if msg.schema_updated {
            // The closure loop re-derives it; this stream ends so it reopens on the types the new closure names.
            tracing::warn!("the SpiceDB schema changed: re-checking the closure");
            ctx.closure_kick.notify_one();
            return Ok(Resume::Same);
        }
    }
}

/// SpiceDB refused the stored position: forget it, so the next stream starts from head and records the gap.
async fn drop_position(ctx: &Ctx, e: &tonic::Status) -> anyhow::Result<Resume> {
    tracing::warn!(code = ?e.code(), "SpiceDB refused the Watch position: restarting from head");
    crate::leader::fenced_execute(
        ctx,
        "update rebac.watch_state set zedtoken = null where scope = $1",
        &[&scope(ctx)],
    )
    .await?;
    Ok(Resume::Reset)
}

/// The closure, kept. Re-reads the live schema every `closure_check_ms`, and at once when Watch reports a schema
/// change; when its text differs from the last one checked (or the closure is invalid from before), it re-derives
/// the closure (`closure::recheck`): unsupported, reads fail closed; changed, every tenant is rebuilt while reads fail
/// closed. Not tied to Watch, so a deployment with `watch = false`, or a dropped stream, still notices.
pub async fn closure_loop(ctx: Arc<Ctx>, mut stop: watch::Receiver<bool>) {
    let every = Duration::from_millis(ctx.config.closure_check_ms.max(500));
    // None: the first pass re-derives once (cheap when nothing changed), so a change between the start's check and
    // this loop is not missed.
    let mut last: Option<String> = None;
    let mut unsupported = false;
    let mut failures = 0u32;
    while !*stop.borrow() {
        let kicked = tokio::select! {
            () = tokio::time::sleep(every) => false,
            () = ctx.closure_kick.notified() => true,
            _ = stop.changed() => false,
        };
        if *stop.borrow() {
            break;
        }
        if !crate::leader::is_leader(&ctx) {
            continue;
        }
        let r = async {
            let text = ctx.spicedb.read_schema(ctx.config.deadline()).await?;
            // Unchanged text and no kick: nothing to do, and nothing to ask Postgres. A kick (Watch's schema notice,
            // or `rebac_closure` when the closure was invalidated) re-reads its state: an invalid closure is rebuilt,
            // but an unsupported schema stays invalid until its text changes.
            if last.as_deref() == Some(text.as_str()) {
                if !kicked {
                    return anyhow::Ok(());
                }
                let invalid = ctx.config.mode == Mode::Live
                    && crate::closure::closure_invalid(&ctx.pool.get().await?).await?;
                if !invalid || unsupported {
                    return anyhow::Ok(());
                }
            }
            // Clear `last` before rechecking so a failed rebuild retries on the next tick without waiting for a kick.
            last = None;
            let outcome = crate::closure::recheck(&ctx).await?;
            tracing::info!(?outcome, "closure re-checked");
            unsupported = outcome == crate::closure::Recheck::Unsupported;
            last = Some(text);
            anyhow::Ok(())
        }
        .await;
        match r {
            Ok(()) => failures = 0,
            Err(e) => {
                failures += 1;
                if failures == 1 {
                    tracing::error!(error = %crate::logs::kind_of(&e), "closure re-check failed; retrying");
                }
            }
        }
    }
    tracing::debug!("closure_loop stopped");
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::authzed::api::v1 as pb;

    fn update(op: pb::relationship_update::Operation, caveat: bool) -> pb::RelationshipUpdate {
        pb::RelationshipUpdate {
            operation: op as i32,
            relationship: Some(pb::Relationship {
                resource: Some(pb::ObjectReference {
                    object_type: "container".into(),
                    object_id: "acme/a".into(),
                }),
                relation: "member".into(),
                subject: Some(pb::SubjectReference {
                    object: Some(pb::ObjectReference {
                        object_type: "group".into(),
                        object_id: "acme/eng".into(),
                    }),
                    optional_relation: "member".into(),
                }),
                optional_caveat: caveat.then(|| pb::ContextualizedCaveat {
                    caveat_name: "ip".into(),
                    context: None,
                }),
                optional_expires_at: None,
            }),
        }
    }

    #[test]
    fn watch_rows_map_operations_and_fail_closed_on_conditions() {
        use pb::relationship_update::Operation;
        let msg = pb::WatchResponse {
            updates: vec![
                update(Operation::Touch, false),
                update(Operation::Delete, false),
                update(Operation::Create, false),
                update(Operation::Touch, true),
            ],
            ..Default::default()
        };
        let rows = watch_rows(&msg);
        assert_eq!(rows.ops, ["touch", "delete", "touch", "delete"]);
        assert_eq!(rows.resources[0], "container:acme/a");
        assert_eq!(rows.relations[0], "member");
        assert_eq!(rows.subjects[0], "group:acme/eng#member");
    }

    #[test]
    fn the_watch_marker_never_reaches_apply_watch() {
        use pb::relationship_update::Operation;
        let mut marker = update(Operation::Touch, false);
        if let Some(r) = marker.relationship.as_mut() {
            r.resource.as_mut().unwrap().object_id = WATCH_MARKER.into();
        }
        let msg = pb::WatchResponse {
            updates: vec![marker, update(Operation::Delete, false)],
            ..Default::default()
        };
        let rows = watch_rows(&msg);
        assert_eq!(rows.ops, ["delete"]);
        assert_eq!(rows.resources, ["container:acme/a"]);
    }

    #[test]
    fn a_refused_position_is_told_from_an_outage() {
        use tonic::{Code, Status};
        for c in [
            Code::InvalidArgument,
            Code::OutOfRange,
            Code::FailedPrecondition,
            Code::NotFound,
        ] {
            assert!(position_refused(&Status::new(c, "x")), "{c:?}");
        }
        for c in [
            Code::Unavailable,
            Code::DeadlineExceeded,
            Code::Internal,
            Code::Unknown,
            Code::Cancelled,
        ] {
            assert!(!position_refused(&Status::new(c, "x")), "{c:?}");
        }
    }
}
