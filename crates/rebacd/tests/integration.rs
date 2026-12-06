//! The daemon against a real SpiceDB and a real Postgres (`docker compose up -d --wait` at the repo root).
//! Runs only with `REBAC_IT=1`, and says SKIPPED loudly otherwise: a fence test that silently passes is worse than none.

use futures::future::BoxFuture;
use rebacd::index::{Asked, Change, Verdict};
use rebacd::{
    backfill, closure,
    config::{Config, Mode},
    loops, project, relay,
    spicedb::{SpiceDb, TupleOp},
    verify, Ctx,
};
use std::time::Duration;

const SCHEMA: &str = r"
definition user {}
definition key {}
definition workspace {
  relation member: user
  relation admin: user
}
definition group {
  relation member: user
}
definition container {
  relation workspace: workspace
  relation parent: container
  relation member: user | group#member | user:* | key
  relation editor: user
  permission view = member + editor + workspace->admin + parent->view
}
";

fn enabled() -> bool {
    if std::env::var("REBAC_IT").as_deref() == Ok("1") {
        return true;
    }
    eprintln!("!!!!!!!! SKIPPED: the rebacd integration test needs REBAC_IT=1 and `docker compose up -d --wait`");
    false
}

/// The test Postgres (`docker compose`'s by default; `REBAC_IT_PG` points elsewhere).
fn pg() -> String {
    std::env::var("REBAC_IT_PG")
        .unwrap_or_else(|_| "postgres://postgres:rebac@127.0.0.1:55433".into())
}
const KEY: &str = "rebac-test-key";

async fn fresh_db(name: &str) -> String {
    let (admin, conn) =
        tokio_postgres::connect(&format!("{}/postgres", pg()), tokio_postgres::NoTls)
            .await
            .unwrap();
    tokio::spawn(conn);
    admin
        .batch_execute(&format!("drop database if exists {name} with (force)"))
        .await
        .unwrap();
    admin
        .batch_execute(&format!("create database {name}"))
        .await
        .unwrap();
    let url = format!("{}/{name}", pg());
    let (db, conn) = tokio_postgres::connect(&url, tokio_postgres::NoTls)
        .await
        .unwrap();
    tokio::spawn(conn);
    let sql = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../../sql/rebac.sql"))
        .unwrap();
    db.batch_execute(&format!("set client_min_messages = warning; {sql}"))
        .await
        .unwrap();
    url
}

fn config(url_env: &str, endpoint: &str, mode: Mode) -> Config {
    Config {
        database_url_env: url_env.into(),
        spicedb_endpoint: endpoint.into(),
        spicedb_token_env: "REBAC_IT_TOKEN".into(),
        mode,
        deadline_ms: 2_000,
        read_deadline_ms: 2_000,
        // The loops below are driven one by one; the leader test turns it on.
        leader_election: false,
        ..Config::default()
    }
}

/// An index that keeps nothing and records what the applier hands it: the seam, seen from an index's side.
#[derive(Default)]
struct Recorder {
    seen: std::sync::Mutex<Vec<String>>,
}

impl Recorder {
    fn note(&self, what: String) {
        self.seen.lock().unwrap().push(what);
    }

    /// Every message was asked about before its transaction and applied inside it, with the answer it was asked for,
    /// and one of them was the change named.
    fn handed_each_message_its_own_answer(&self, change: &str) {
        let all = self.seen.lock().unwrap();
        let seen: Vec<&String> = all
            .iter()
            .filter(|s| !s.starts_with("checkpoint "))
            .collect();
        assert!(!seen.is_empty(), "{change} reached the index");
        for pair in seen.chunks(2) {
            let [ask, apply] = pair else {
                panic!("an ask without its apply: {seen:?}");
            };
            assert_eq!(
                apply.strip_prefix("apply "),
                ask.strip_prefix("ask "),
                "{seen:?}"
            );
        }
        assert!(
            seen.iter().any(|s| s.starts_with("apply delete ")),
            "{change} was one of them: {seen:?}"
        );
    }
}

impl rebacd::index::Index for Recorder {
    fn name(&self) -> &'static str {
        "recorder"
    }

    fn check_start<'a>(&'a self, _: &'a Ctx) -> BoxFuture<'a, anyhow::Result<()>> {
        Box::pin(async { Ok(()) })
    }

    fn ask<'a>(
        &'a self,
        _: &'a Ctx,
        change: &'a Change<'a>,
    ) -> BoxFuture<'a, anyhow::Result<Asked>> {
        let what = format!(
            "{} {}",
            change.rows.ops.join(","),
            change.token.unwrap_or("-")
        );
        self.note(format!("ask {what}"));
        Box::pin(async move { Ok(Box::new(what) as Asked) })
    }

    fn apply<'a>(
        &'a self,
        _: &'a Ctx,
        tx: &'a tokio_postgres::Transaction<'_>,
        _: &'a Change<'a>,
        asked: Asked,
    ) -> BoxFuture<'a, anyhow::Result<()>> {
        Box::pin(async move {
            tx.query_one("select 1", &[]).await?;
            let asked = asked.downcast::<String>().expect("its own answer");
            self.note(format!("apply {asked}"));
            Ok(())
        })
    }

    fn checkpoint<'a>(
        &'a self,
        _: &'a tokio_postgres::Transaction<'_>,
        position: &'a str,
    ) -> BoxFuture<'a, anyhow::Result<()>> {
        self.note(format!("checkpoint {position}"));
        Box::pin(async { Ok(()) })
    }

    fn loops(
        &self,
        _: std::sync::Arc<Ctx>,
        _: tokio::sync::watch::Receiver<bool>,
    ) -> Vec<(&'static str, tokio::task::JoinHandle<()>)> {
        Vec::new()
    }

    fn build<'a>(&'a self, _: &'a Ctx, _: &'a str) -> BoxFuture<'a, anyhow::Result<()>> {
        Box::pin(async { Ok(()) })
    }

    fn verify<'a>(
        &'a self,
        _: &'a Ctx,
        _: &'a str,
        _: Option<i64>,
    ) -> BoxFuture<'a, anyhow::Result<Verdict>> {
        Box::pin(async {
            Ok(Verdict {
                report: serde_json::Value::Null,
                ok: true,
            })
        })
    }
}

fn op(touch: bool, resource: &str, relation: &str, subject: &str) -> TupleOp {
    TupleOp {
        touch,
        resource: resource.into(),
        relation: relation.into(),
        subject: subject.into(),
    }
}

async fn set_of(ctx: &Ctx, tenant: &str, p: &str) -> Vec<String> {
    let c = ctx.pool.get().await.unwrap();
    c.query(
        "select c from rebac.expanded($1, $2) c order by 1",
        &[&tenant, &p],
    )
    .await
    .unwrap()
    .iter()
    .map(|r| r.get(0))
    .collect()
}

/// Refused by `rebac.assert_leader` (its RB503 message), or by a connection that is gone.
fn fenced(e: &anyhow::Error) -> bool {
    let m = format!("{e:#}");
    m.contains("no longer holds the leader lock") || m.contains("closed")
}

async fn sql(ctx: &Ctx, q: &str) {
    ctx.pool
        .get()
        .await
        .unwrap()
        .batch_execute(q)
        .await
        .unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn the_daemon_end_to_end() {
    if !enabled() {
        return;
    }
    std::env::set_var("REBAC_IT_TOKEN", KEY);
    let url = fresh_db("rebacd_it").await;
    std::env::set_var("REBAC_IT_DB", &url);
    // Two subject types: a principal named `key:<id>` reads as SpiceDB's `key:<tenant>/<id>` (`keys_are_principals`).
    let (db, conn) = tokio_postgres::connect(&url, tokio_postgres::NoTls)
        .await
        .unwrap();
    tokio::spawn(conn);
    db.batch_execute("update rebac.config set value = 'user,key' where key = 'subject_type'")
        .await
        .unwrap();
    let endpoint =
        std::env::var("REBAC_IT_SPICEDB").unwrap_or_else(|_| "http://127.0.0.1:50061".into());

    // A fresh SpiceDB: the schema, and relationships written by "someone else" before pg_rebac existed.
    let s = SpiceDb::connect(&endpoint, KEY, rebacd::config::Consistency::FullyConsistent)
        .await
        .unwrap();
    // A store left by an earlier run may hold tuples the schema below drops: clear them first (best effort).
    for ty in ["container", "workspace", "group"] {
        let _ = s.delete_all(ty, Duration::from_secs(5)).await;
    }
    s.write_schema(SCHEMA, Duration::from_secs(5))
        .await
        .unwrap();
    for ty in ["container", "workspace", "group"] {
        s.delete_all(ty, Duration::from_secs(5)).await.unwrap();
    }
    s.write(
        &[
            op(true, "container:acme/space", "member", "user:acme/ana"),
            op(
                true,
                "container:acme/file",
                "parent",
                "container:acme/space",
            ),
            op(
                true,
                "container:acme/w1doc",
                "workspace",
                "workspace:acme/w1",
            ),
            op(true, "workspace:acme/w1", "admin", "user:acme/adm"),
            op(true, "container:acme/other", "editor", "user:acme/bo"),
            // The same principal id in another tenant reads that tenant's containers only.
            op(true, "container:globex/g1", "member", "user:globex/ana"),
            // A grant to a group, and one member of it.
            op(
                true,
                "container:acme/team",
                "member",
                "group:acme/eng#member",
            ),
            op(true, "group:acme/eng", "member", "user:acme/dee"),
        ],
        Duration::from_secs(5),
    )
    .await
    .unwrap();

    let ctx = Ctx::connect(config("REBAC_IT_DB", &endpoint, Mode::Live))
        .await
        .unwrap();

    // Closure: derived from the live schema at start, and a stored list that disagrees refuses the next start.
    closure::check_at_start(&ctx, false).await.unwrap();
    let n: i64 = ctx
        .pool
        .get()
        .await
        .unwrap()
        .query_one("select count(*) from rebac.view_relation", &[])
        .await
        .unwrap()
        .get(0);
    assert_eq!(
        n, 6,
        "member, editor, parent, workspace, workspace#admin, group#member"
    );
    sql(
        &ctx,
        "delete from rebac.view_relation where relation = 'editor'",
    )
    .await;
    assert!(
        closure::check_at_start(&ctx, false).await.is_err(),
        "a closure missing a view relation refuses the start"
    );
    closure::check_at_start(&ctx, true).await.unwrap();

    // Backfill: edges mirrored, every named principal projected through arrows and the via relation.
    let b = backfill::backfill(&ctx, "acme").await.unwrap();
    assert_eq!(b.failed, 0);
    assert!(b.edges >= 2, "parent and workspace edges mirrored: {b:?}");
    assert_eq!(set_of(&ctx, "acme", "ana").await, vec!["file", "space"]);
    assert_eq!(set_of(&ctx, "acme", "adm").await, vec!["w1doc"]);
    assert_eq!(set_of(&ctx, "acme", "bo").await, vec!["other"]);
    assert_eq!(
        set_of(&ctx, "acme", "dee").await,
        vec!["team"],
        "read through a group"
    );
    let set_grants: i64 = ctx
        .pool
        .get()
        .await
        .unwrap()
        .query_one(
            "select count(*) from rebac.set_grant where tenant = 'acme'",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    assert_eq!(
        set_grants, 1,
        "the grant to the group is mirrored by backfill"
    );
    backfill::backfill(&ctx, "globex").await.unwrap();
    assert_eq!(
        set_of(&ctx, "globex", "ana").await,
        vec!["g1"],
        "tenants stay apart"
    );
    let d = verify::diff(&ctx, "acme", None, verify::Against::SpiceDb)
        .await
        .unwrap();
    assert_eq!(
        (d.extra_rows, d.missing_rows, d.unavailable),
        (0, 0, 0),
        "{d:?}"
    );
    let iso = verify::isolation(&ctx).await.unwrap();
    assert_eq!(iso.extra_rows, 0);

    // A grant through rebac.write: relayed, then refreshed at least as fresh as its own write.
    sql(&ctx, "set rebac.tenant = 'acme'; select rebac.write('touch', 'container:acme/new', 'member', 'user:acme/ana')").await;
    assert_eq!(relay::relay_once(&ctx).await.unwrap(), 1);
    let tok: Option<String> = ctx
        .pool
        .get()
        .await
        .unwrap()
        .query_one(
            "select zedtoken from rebac.refresh where tenant = 'acme' and principal = 'ana'",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    assert!(tok.is_some(), "the refresh carries the delivery's zedtoken");
    loops::refresh_pass(&ctx, 2).await.unwrap();
    assert_eq!(
        set_of(&ctx, "acme", "ana").await,
        vec!["file", "new", "space"]
    );

    // A revocation is in force at COMMIT, before the relay has run, and SpiceDB follows when it does.
    sql(&ctx, "begin; set local rebac.tenant = 'acme'; select rebac.write('delete', 'container:acme/space', 'member', 'user:acme/ana'); commit").await;
    assert_eq!(
        set_of(&ctx, "acme", "ana").await,
        vec!["new"],
        "the space and its file are gone at commit"
    );
    // A refresh before delivery cannot restore it: the pending delete is subtracted.
    project::refresh_one(&ctx, "acme", "ana", None, Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(
        set_of(&ctx, "acme", "ana").await,
        vec!["new"],
        "no regrowth from a pending revocation"
    );
    relay::relay_once(&ctx).await.unwrap();
    loops::refresh_pass(&ctx, 2).await.unwrap();
    assert_eq!(set_of(&ctx, "acme", "ana").await, vec!["new"]);
    let d = verify::diff(&ctx, "acme", None, verify::Against::SpiceDb)
        .await
        .unwrap();
    assert_eq!(d.extra_rows, 0, "{d:?}");

    // An arrow touch names no reader: LookupSubjects finds who can now see the file.
    sql(&ctx, "set rebac.tenant = 'acme'; select rebac.write('touch', 'container:acme/file2', 'parent', 'container:acme/other')").await;
    relay::relay_once(&ctx).await.unwrap();
    loops::refresh_pass(&ctx, 2).await.unwrap(); // the resource queue: LookupSubjects, enqueue bo
    loops::refresh_pass(&ctx, 2).await.unwrap(); // bo refreshed
    assert_eq!(set_of(&ctx, "acme", "bo").await, vec!["file2", "other"]);

    // Subject sets: a new member reads what the group was granted after delivery; removed, it is gone at commit.
    sql(&ctx, "set rebac.tenant = 'acme'; select rebac.write('touch', 'group:acme/eng', 'member', 'user:acme/eve')").await;
    relay::relay_once(&ctx).await.unwrap();
    loops::refresh_pass(&ctx, 2).await.unwrap();
    assert_eq!(set_of(&ctx, "acme", "eve").await, vec!["team"]);
    sql(&ctx, "set rebac.tenant = 'acme'; select rebac.write('delete', 'group:acme/eng', 'member', 'user:acme/dee')").await;
    assert!(
        set_of(&ctx, "acme", "dee").await.is_empty(),
        "a membership removed narrows at commit"
    );
    project::refresh_one(&ctx, "acme", "dee", None, Duration::from_secs(2))
        .await
        .unwrap();
    assert!(
        set_of(&ctx, "acme", "dee").await.is_empty(),
        "and no refresh regrows it while pending"
    );
    relay::relay_once(&ctx).await.unwrap();
    loops::refresh_pass(&ctx, 2).await.unwrap();
    assert!(set_of(&ctx, "acme", "dee").await.is_empty());
    assert_eq!(set_of(&ctx, "acme", "eve").await, vec!["team"]);

    // The workspace admin revoked: narrowed through the edge at commit.
    sql(&ctx, "set rebac.tenant = 'acme'; select rebac.write('delete', 'workspace:acme/w1', 'admin', 'user:acme/adm')").await;
    assert!(set_of(&ctx, "acme", "adm").await.is_empty());
    relay::relay_once(&ctx).await.unwrap();

    // SpiceDB down: a revocation is still in force at commit; the relay fails and marks nothing delivered.
    let down = Ctx::connect(config("REBAC_IT_DB", "http://127.0.0.1:1", Mode::Live))
        .await
        .unwrap();
    sql(&down, "set rebac.tenant = 'acme'; select rebac.write('delete', 'container:acme/other', 'editor', 'user:acme/bo')").await;
    assert!(
        set_of(&down, "acme", "bo").await.is_empty(),
        "narrowed with SpiceDB unreachable"
    );
    assert!(relay::relay_once(&down).await.is_err());
    let unsynced: i64 = down
        .pool
        .get()
        .await
        .unwrap()
        .query_one(
            "select count(*) from rebac.outbox where synced_at is null",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    assert_eq!(unsynced, 1, "an outage marks nothing delivered");
    // A first read with SpiceDB down is unavailable, never empty.
    assert!(
        project::refresh_one(&down, "acme", "newcomer", None, Duration::from_millis(300))
            .await
            .is_err()
    );
    drop(down);
    relay::relay_once(&ctx).await.unwrap();

    // A quarantined row: SpiceDB refuses it on its own; the rest of the batch is delivered.
    sql(
        &ctx,
        "set rebac.tenant = 'acme';
               select rebac.write('touch', 'container:acme/fine', 'member', 'user:acme/cy');
               select rebac.write('touch', 'container:acme/bad', 'nosuchrelation', 'user:acme/cy')",
    )
    .await;
    // An unknown relation is SpiceDB's FAILED_PRECONDITION: possibly a schema that lags a deploy, so while young the
    // row is DEFERRED (undelivered, no error, the rest delivered, the pass not counting it), and quarantined once settled.
    let counts = |c: deadpool_postgres::Object| async move {
        let r = c
            .query_one("select count(*) filter (where error is not null), count(*) filter (where synced_at is null) from rebac.outbox", &[])
            .await.unwrap();
        (r.get::<_, i64>(0), r.get::<_, i64>(1))
    };
    assert_eq!(
        relay::relay_once(&ctx).await.unwrap(),
        1,
        "only the delivered row counts"
    );
    assert_eq!(
        counts(ctx.pool.get().await.unwrap()).await,
        (0, 1),
        "deferred: undelivered, not quarantined"
    );
    assert_eq!(
        relay::relay_once(&ctx).await.unwrap(),
        0,
        "a pass holding only a deferred row idles"
    );
    sql(&ctx, "update rebac.outbox set created_at = now() - interval '11 minutes' where synced_at is null").await;
    relay::relay_once(&ctx).await.unwrap();
    assert_eq!(
        counts(ctx.pool.get().await.unwrap()).await,
        (1, 0),
        "quarantined once past the settle window"
    );

    // Shadow: a shadow daemon writes only readable_shadow, and the compare is clean.
    let shadow = Ctx::connect(config("REBAC_IT_DB", &endpoint, Mode::Shadow))
        .await
        .unwrap();
    loops::refresh_pass(&ctx, 2).await.unwrap();
    let before = set_of(&ctx, "acme", "cy").await;
    for p in ["ana", "adm", "bo", "cy", "dee", "eve"] {
        project::refresh_one(&shadow, "acme", p, None, Duration::from_secs(2))
            .await
            .unwrap();
    }
    assert_eq!(
        set_of(&ctx, "acme", "cy").await,
        before,
        "shadow leaves the live projection alone"
    );
    project::refresh_one(&shadow, "globex", "ana", None, Duration::from_secs(2))
        .await
        .unwrap();
    let (tenants, all) = verify::all_tenants(&shadow, None, verify::Against::Shadow)
        .await
        .unwrap();
    assert_eq!(
        (tenants, all.extra_rows, all.missing_rows),
        (2, 0, 0),
        "{all:?}"
    );
    let d = verify::diff(&shadow, "acme", None, verify::Against::Shadow)
        .await
        .unwrap();
    assert_eq!((d.extra_rows, d.missing_rows), (0, 0), "{d:?}");

    // Heartbeat: a lease, beaten while SpiceDB answers, Watch stream or not; reads are fresh, and back-dated past the
    // lease (max_staleness_ms, a minute) they fail closed.
    watch_grace_is_per_principal(&ctx, &endpoint).await;
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    let hb = tokio::spawn(loops::heartbeat_loop(
        std::sync::Arc::new(
            Ctx::connect(Config {
                watch: false,
                ..config("REBAC_IT_DB", &endpoint, Mode::Live)
            })
            .await
            .unwrap(),
        ),
        stop.clone(),
    ));
    let mut fresh = false;
    for _ in 0..50 {
        let n: i64 = ctx.pool.get().await.unwrap()
            .query_one("select count(*) from rebac.watch_state where scope = '*' and heartbeat_at > now() - interval '3 seconds'", &[])
            .await.unwrap().get(0);
        if n == 1 {
            fresh = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(fresh, "the daemon beats the heartbeat");
    stop_tx.send(true).unwrap();
    hb.await.unwrap();
    {
        let c = ctx.pool.get().await.unwrap();
        c.batch_execute("set rebac.tenant = 'acme'").await.unwrap();
        assert!(c
            .query("select * from rebac.readable_set('ana')", &[])
            .await
            .is_ok());
        c.batch_execute(
            "update rebac.watch_state set heartbeat_at = now() - interval '61 seconds'",
        )
        .await
        .unwrap();
        let err = c
            .query("select * from rebac.readable_set('ana')", &[])
            .await
            .unwrap_err();
        assert_eq!(
            err.code().map(tokio_postgres::error::SqlState::code),
            Some("RB503")
        );
    }

    // Watch, applied: a revocation written straight to SpiceDB (not through rebac.write) is in force within seconds,
    // with nothing but the Watch loop running: no relay, no refresh, no sweep.
    sql(&ctx, "select rebac.heartbeat('*')").await;
    s.write(
        &[op(
            true,
            "container:acme/ext-doc",
            "member",
            "user:acme/ext",
        )],
        Duration::from_secs(2),
    )
    .await
    .unwrap();
    project::refresh_one(&ctx, "acme", "ext", None, ctx.config.deadline())
        .await
        .unwrap();
    assert_eq!(set_of(&ctx, "acme", "ext").await, vec!["ext-doc"]);
    // The applier hands every message to each index it carries: here one that records what it is handed.
    let recorder = std::sync::Arc::new(Recorder::default());
    let wctx = std::sync::Arc::new(
        Ctx::connect_with(
            config("REBAC_IT_DB", &endpoint, Mode::Live),
            vec![recorder.clone()],
        )
        .await
        .unwrap(),
    );
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    let w = tokio::spawn(loops::watch_loop(wctx.clone(), stop));
    // Up to 15 s: the Postgres datastore reports its head through an idle checkpoint about every 5 s.
    for _ in 0..300 {
        if wctx.watch_current.load(std::sync::atomic::Ordering::SeqCst) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(
        wctx.watch_current.load(std::sync::atomic::Ordering::SeqCst),
        "the Watch stream is applying"
    );
    let revoked_at = std::time::Instant::now();
    s.write(
        &[op(
            false,
            "container:acme/ext-doc",
            "member",
            "user:acme/ext",
        )],
        Duration::from_secs(2),
    )
    .await
    .unwrap();
    let mut gone = None;
    for _ in 0..100 {
        if set_of(&ctx, "acme", "ext").await.is_empty() {
            gone = Some(revoked_at.elapsed());
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let gone = gone.expect("an external revocation is narrowed from Watch within 2 s");
    eprintln!("external revocation narrowed after {gone:?}");
    {
        let c = ctx.pool.get().await.unwrap();
        c.batch_execute("set rebac.tenant = 'acme'").await.unwrap();
        assert!(
            c.query("select * from rebac.readable_set('ext')", &[])
                .await
                .unwrap()
                .is_empty(),
            "the reader has lost it"
        );
        let n: i64 = c
            .query_one(
                "select count(*) from rebac.outbox where origin = 'watch' and op = 'delete'
                   and resource = 'container:acme/ext-doc'",
                &[],
            )
            .await
            .unwrap()
            .get(0);
        assert_eq!(n, 1, "recorded once, as applied from Watch");
    }
    recorder.handed_each_message_its_own_answer("the external revocation");

    // A relayed write is ours: its echo on Watch is skipped, not applied twice.
    let before: i64 = ctx
        .pool
        .get()
        .await
        .unwrap()
        .query_one(
            "select count(*) from rebac.outbox where origin = 'watch'",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    sql(
        &ctx,
        "set rebac.tenant = 'acme'; select rebac.write('touch', 'container:acme/ours', 'member', 'user:acme/ext')",
    )
    .await;
    relay::relay_once(&ctx).await.unwrap();
    // Its echo has been delivered once the applied position reaches the revision the relay wrote it at.
    let written: String = ctx
        .pool
        .get()
        .await
        .unwrap()
        .query_one(
            "select zedtoken from rebac.outbox where resource = 'container:acme/ours' order by seq desc limit 1",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    let written = rebacd::revision::of_token(&written).unwrap();
    let mut echoed = false;
    for _ in 0..500 {
        let pos: Option<String> = ctx
            .pool
            .get()
            .await
            .unwrap()
            .query_one(
                "select zedtoken from rebac.watch_state where scope = 'watch_applied'",
                &[],
            )
            .await
            .unwrap()
            .get(0);
        if pos
            .as_deref()
            .and_then(rebacd::revision::of_token)
            .and_then(|p| rebacd::revision::covers(&p, &written))
            == Some(true)
        {
            echoed = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(echoed, "Watch delivers the relayed write");
    let after: i64 = ctx
        .pool
        .get()
        .await
        .unwrap()
        .query_one(
            "select count(*) from rebac.outbox where origin = 'watch'",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    assert_eq!(
        before, after,
        "the relay's own write is not taken for an external one"
    );

    // Withdraw ours only. A relay's grant that SpiceDB commits late, after our revocation of it, is ours (signed with
    // this deployment's id) and is withdrawn; the same grant made by anyone else after the revocation stands.
    sql(
        &ctx,
        "set rebac.tenant = 'acme'; select rebac.write('delete', 'container:acme/ours', 'member', 'user:acme/ext')",
    )
    .await;
    relay::relay_once(&ctx).await.unwrap();
    let late = [op(true, "container:acme/ours", "member", "user:acme/ext")];
    ctx.spicedb
        .write(&late, Duration::from_secs(2))
        .await
        .unwrap();
    assert!(
        until(
            &ctx,
            "select exists (select 1 from rebac.outbox where resource = 'container:acme/ours'
               and op = 'delete' and origin = 'write' and synced_at is null)"
        )
        .await,
        "Watch sees our late grant and writes our revocation again"
    );
    relay::relay_once(&ctx).await.unwrap();
    project::refresh_one(&ctx, "acme", "ext", None, ctx.config.deadline())
        .await
        .unwrap();
    assert!(
        !set_of(&ctx, "acme", "ext")
            .await
            .contains(&"ours".to_string()),
        "our late grant is withdrawn from SpiceDB"
    );
    s.write(&late, Duration::from_secs(2)).await.unwrap();
    assert!(
        until(
            &ctx,
            "select exists (select 1 from rebac.outbox where resource = 'container:acme/ours'
               and op = 'touch' and origin = 'watch')"
        )
        .await,
        "Watch applies the outside grant as theirs"
    );
    relay::relay_once(&ctx).await.unwrap();
    project::refresh_one(&ctx, "acme", "ext", None, ctx.config.deadline())
        .await
        .unwrap();
    assert!(
        set_of(&ctx, "acme", "ext")
            .await
            .contains(&"ours".to_string()),
        "a grant made directly in SpiceDB after our revocation stands"
    );

    // A disconnect: the stream stops (the daemon restarts), a revocation is made meanwhile, and the next stream resumes
    // from the applied position and narrows it.
    stop_tx.send(true).unwrap();
    w.await.unwrap();
    assert!(!wctx.watch_current.load(std::sync::atomic::Ordering::SeqCst));
    // Several revocations, each its own revision, so the resumed stream replays them as several messages.
    let backlog: Vec<String> = (2..8).map(|i| format!("ext-{i}")).collect();
    for d in &backlog {
        s.write(
            &[op(
                true,
                &format!("container:acme/{d}"),
                "member",
                "user:acme/ext",
            )],
            Duration::from_secs(2),
        )
        .await
        .unwrap();
    }
    project::refresh_one(&ctx, "acme", "ext", None, ctx.config.deadline())
        .await
        .unwrap();
    assert!(set_of(&ctx, "acme", "ext")
        .await
        .contains(&"ext-2".to_string()));
    for d in &backlog {
        s.write(
            &[op(
                false,
                &format!("container:acme/{d}"),
                "member",
                "user:acme/ext",
            )],
            Duration::from_secs(2),
        )
        .await
        .unwrap();
    }
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    let w = tokio::spawn(loops::watch_loop(wctx.clone(), stop));
    // The replay is not current: the stream is current (and the heartbeat may beat) only once SpiceDB's checkpoint says
    // every change through it was delivered, so at the first instant it is current, the whole backlog is narrowed.
    let mut current = false;
    for _ in 0..3000 {
        if wctx.watch_current.load(std::sync::atomic::Ordering::SeqCst) {
            current = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(current, "the resumed stream catches up");
    let left: Vec<String> = set_of(&ctx, "acme", "ext")
        .await
        .into_iter()
        .filter(|c| backlog.contains(c))
        .collect();
    assert!(
        left.is_empty(),
        "every revocation made while Watch was down is applied before the stream counts as current: {left:?}"
    );

    // An idle store: the stream stops and reopens with nothing changed meanwhile. The stored position is at the head,
    // so the stream is current at once, with no change to wait for (an idle in-memory store sends nothing at all).
    stop_tx.send(true).unwrap();
    w.await.unwrap();
    assert!(!wctx.watch_current.load(std::sync::atomic::Ordering::SeqCst));
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    let w = tokio::spawn(loops::watch_loop(wctx.clone(), stop));
    let reopened = std::time::Instant::now();
    let mut idle_current = false;
    for _ in 0..500 {
        if wctx.watch_current.load(std::sync::atomic::Ordering::SeqCst) {
            idle_current = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(
        idle_current,
        "a stream reopened on an idle store is current at once: its stored position is the head"
    );
    eprintln!("idle reopen current after {:?}", reopened.elapsed());
    // Current because the stored position reached the head, not because time passed: they are the same revision. On the
    // Postgres datastore a revision moves with every transaction on its server, so no store there is idle.
    if std::env::var("REBAC_IT_SPICEDB_DB").is_err() {
        let c = ctx.pool.get().await.unwrap();
        let pos: String = c
            .query_one(
                "select zedtoken from rebac.watch_state where scope = 'watch_applied'",
                &[],
            )
            .await
            .unwrap()
            .get(0);
        let head = s
            .head_revision(
                "container:__rebac_head_probe",
                "view",
                "user:__rebac_head_probe",
                Duration::from_secs(2),
            )
            .await
            .unwrap();
        let (pos, head) = (
            rebacd::revision::of_token(&pos).unwrap(),
            rebacd::revision::of_token(&head).unwrap(),
        );
        assert_eq!(
            rebacd::revision::covers(&pos, &head),
            Some(true),
            "idle: position {pos:?} is the head {head:?}"
        );
    }

    // WATCH_MARKER: a reopened stream that waits for a marker relationship it touches, not for the head revision.
    // A revocation made while it was down is applied before it counts as current, and the marker grants nobody.
    stop_tx.send(true).unwrap();
    w.await.unwrap();
    s.write(
        &[op(true, "container:acme/marked", "member", "user:acme/ext")],
        Duration::from_secs(2),
    )
    .await
    .unwrap();
    project::refresh_one(&ctx, "acme", "ext", None, ctx.config.deadline())
        .await
        .unwrap();
    assert!(set_of(&ctx, "acme", "ext")
        .await
        .contains(&"marked".to_string()));
    s.write(
        &[op(
            false,
            "container:acme/marked",
            "member",
            "user:acme/ext",
        )],
        Duration::from_secs(2),
    )
    .await
    .unwrap();
    let mctx = std::sync::Arc::new(
        Ctx::connect(Config {
            watch_marker: true,
            ..config("REBAC_IT_DB", &endpoint, Mode::Live)
        })
        .await
        .unwrap(),
    );
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    let w = tokio::spawn(loops::watch_loop(mctx.clone(), stop));
    let mut marked_current = false;
    for _ in 0..500 {
        if mctx.watch_current.load(std::sync::atomic::Ordering::SeqCst) {
            marked_current = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        marked_current,
        "with watch_marker, the stream is current once its marker is delivered"
    );
    assert!(
        !set_of(&ctx, "acme", "ext")
            .await
            .contains(&"marked".to_string()),
        "the revocation made while the stream was down is applied before it counts as current"
    );
    let marker_rows: i64 = ctx
        .pool
        .get()
        .await
        .unwrap()
        .query_one(
            "select (select count(*) from rebac.outbox where resource like '%__rebac_watch_marker%')
                  + (select count(*) from rebac.principal_state where principal like '%__rebac_watch_marker%')",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    assert_eq!(marker_rows, 0, "the marker never reaches rebac.apply_watch");
    // And it was the marker that the stream waited for: the default path writes nothing to SpiceDB.
    let markers = s
        .read_relationships(
            "container",
            rebacd::loops::WATCH_MARKER,
            Duration::from_secs(2),
        )
        .await
        .unwrap();
    assert!(
        !markers.is_empty(),
        "watch_marker touched its marker relationship"
    );

    // A position SpiceDB refuses restarts from head with a gap: sets looked up before fail closed, the sweep is forced.
    stop_tx.send(true).unwrap();
    w.await.unwrap();
    sql(
        &ctx,
        "update rebac.watch_state set zedtoken = 'not-a-zedtoken' where scope = 'watch_applied';
         insert into rebac.sweep_claim (id, last_at) values (true, now()) on conflict (id) do update set last_at = now()",
    )
    .await;
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    let w = tokio::spawn(loops::watch_loop(wctx.clone(), stop));
    let mut gapped = false;
    for _ in 0..300 {
        let g: bool = ctx.pool.get().await.unwrap()
            .query_one("select coalesce((select gap_at > now() - interval '10 seconds' and zedtoken <> 'not-a-zedtoken'
                        from rebac.watch_state where scope = 'watch_applied'), false)", &[])
            .await.unwrap().get(0);
        if g && wctx.watch_current.load(std::sync::atomic::Ordering::SeqCst) {
            gapped = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    stop_tx.send(true).unwrap();
    w.await.unwrap();
    assert!(
        gapped,
        "a refused position restarts from head and records the gap"
    );
    {
        let c = ctx.pool.get().await.unwrap();
        c.batch_execute("set rebac.tenant = 'acme'").await.unwrap();
        let err = c
            .query("select * from rebac.readable_set('ext')", &[])
            .await
            .unwrap_err();
        assert_eq!(
            err.code().map(tokio_postgres::error::SqlState::code),
            Some("RB503"),
            "looked up before the gap"
        );
        let forced: bool = c
            .query_one(
                "select last_at < now() - interval '1 day' from rebac.sweep_claim",
                &[],
            )
            .await
            .unwrap()
            .get(0);
        assert!(forced, "the sweep is forced");
    }
    // Everyone the test reads below is re-projected after the gap (what the forced sweep does).
    sql(&ctx, "select rebac.sweep(0, 0, false)").await;
    while loops::refresh_pass(&ctx, 4).await.unwrap() > 0 {}

    // Freshness: every set the daemon projected carries when its lookup began, and Watch reports its own position.
    let c = ctx.pool.get().await.unwrap();
    let unknown: i64 = c
        .query_one(
            "select count(*) from rebac.principal_state where state = 'projected' and looked_up_at is null",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    assert_eq!(unknown, 0, "the daemon stamps every lookup");
    let watched: bool = c
        .query_one(
            "select watched_at is not null from rebac.watch_state where scope = 'watch_applied'",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    assert!(watched, "Watch records when it last heard from SpiceDB");
    drop(c);

    // Wildcards: a grant to user:* reaches every projected principal; its revocation is in force at commit for all.
    sql(
        &ctx,
        "set rebac.tenant = 'acme'; select rebac.write('touch', 'container:acme/public', 'member', 'user:*')",
    )
    .await;
    relay::relay_once(&ctx).await.unwrap();
    while loops::refresh_pass(&ctx, 4).await.unwrap() > 0 {}
    assert!(
        set_of(&ctx, "acme", "adm")
            .await
            .contains(&"public".to_string()),
        "a wildcard grant reaches everyone"
    );
    assert!(set_of(&ctx, "acme", "dee")
        .await
        .contains(&"public".to_string()));
    assert!(
        !set_of(&ctx, "globex", "ana")
            .await
            .contains(&"public".to_string()),
        "within its tenant only"
    );
    sql(
        &ctx,
        "set rebac.tenant = 'acme'; select rebac.write('delete', 'container:acme/public', 'member', 'user:*')",
    )
    .await;
    assert!(
        !set_of(&ctx, "acme", "adm")
            .await
            .contains(&"public".to_string()),
        "removed at commit"
    );
    assert!(!set_of(&ctx, "acme", "dee")
        .await
        .contains(&"public".to_string()));
    relay::relay_once(&ctx).await.unwrap();
    while loops::refresh_pass(&ctx, 4).await.unwrap() > 0 {}
    assert!(
        !set_of(&ctx, "acme", "adm")
            .await
            .contains(&"public".to_string()),
        "and stays removed"
    );

    // Live schema changes. A new relation that grants view: the closure is re-derived, every tenant rebuilt, and the
    // grant it carries is projected.
    let with_viewer = SCHEMA.replace(
        "relation editor: user\n  permission view = member + editor",
        "relation editor: user\n  relation viewer: user\n  permission view = member + editor + viewer",
    );
    assert_ne!(with_viewer, SCHEMA);
    s.write_schema(&with_viewer, Duration::from_secs(5))
        .await
        .unwrap();
    s.write(
        &[op(true, "container:acme/vdoc", "viewer", "user:acme/ana")],
        Duration::from_secs(5),
    )
    .await
    .unwrap();
    assert_eq!(
        closure::recheck(&ctx).await.unwrap(),
        closure::Recheck::Rebuilt
    );
    let c = ctx.pool.get().await.unwrap();
    let row = c
        .query_one(
            "select state, (select count(*) from rebac.view_relation where relation = 'viewer') from rebac.closure_state",
            &[],
        )
        .await
        .unwrap();
    assert_eq!(row.get::<_, String>(0), "valid", "rebuilt, valid again");
    assert_eq!(
        row.get::<_, i64>(1),
        1,
        "the new relation is in the closure"
    );
    assert!(
        set_of(&ctx, "acme", "ana")
            .await
            .contains(&"vdoc".to_string()),
        "the rebuild projected the new relation's grant"
    );
    assert_eq!(
        closure::recheck(&ctx).await.unwrap(),
        closure::Recheck::Unchanged
    );

    // An unsupported schema (exclusion: removing a tuple can grant) fails every read closed until it is fixed.
    let excluding = with_viewer
        .replace(
            "relation viewer: user\n",
            "relation viewer: user\n  relation banned: user\n",
        )
        .replace("+ parent->view", "+ parent->view - banned");
    s.write_schema(&excluding, Duration::from_secs(5))
        .await
        .unwrap();
    assert_eq!(
        closure::recheck(&ctx).await.unwrap(),
        closure::Recheck::Unsupported
    );
    c.batch_execute("select rebac.heartbeat('*')")
        .await
        .unwrap();
    let err = c
        .batch_execute("set rebac.tenant = 'acme'; select * from rebac.readable_set('ana')")
        .await
        .unwrap_err();
    assert_eq!(
        err.code().map(tokio_postgres::error::SqlState::code),
        Some("RB503"),
        "an unsupported closure is RB503"
    );

    // The closure loop notices on its own (no Watch here), and rebuilds once the schema is supported again.
    let loop_ctx = std::sync::Arc::new(
        Ctx::connect(Config {
            closure_check_ms: 200,
            ..config("REBAC_IT_DB", &endpoint, Mode::Live)
        })
        .await
        .unwrap(),
    );
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    let cl = tokio::spawn(loops::closure_loop(loop_ctx.clone(), stop));
    // SpiceDB refuses to drop a relation that still has tuples.
    s.write(
        &[op(false, "container:acme/vdoc", "viewer", "user:acme/ana")],
        Duration::from_secs(5),
    )
    .await
    .unwrap();
    s.write_schema(SCHEMA, Duration::from_secs(5))
        .await
        .unwrap();
    let mut valid = false;
    for _ in 0..200 {
        let st: String = c
            .query_one("select state from rebac.closure_state", &[])
            .await
            .unwrap()
            .get(0);
        let viewer: i64 = c
            .query_one(
                "select count(*) from rebac.view_relation where relation = 'viewer'",
                &[],
            )
            .await
            .unwrap()
            .get(0);
        if st == "valid" && viewer == 0 {
            valid = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    stop_tx.send(true).unwrap();
    cl.await.unwrap();
    assert!(
        valid,
        "the closure loop re-derived and rebuilt after the schema was fixed"
    );
    assert!(
        !set_of(&ctx, "acme", "ana")
            .await
            .contains(&"vdoc".to_string()),
        "the relation that left the closure no longer grants"
    );

    // Shadow mode (how a shadow deployment runs): a closure change rebuilds the shadow projection, and never touches
    // the live closure state, the live projection or the mirrors.
    let shadow = Ctx::connect(config("REBAC_IT_DB", &endpoint, Mode::Shadow))
        .await
        .unwrap();
    let snapshot = "select (select state || '@' || changed_at::text from rebac.closure_state),
                (select count(*) from rebac.readable), (select count(*) from rebac.edge),
                (select count(*) from rebac.set_grant)";
    let before = c.query_one(snapshot, &[]).await.unwrap();
    let before: (String, i64, i64, i64) =
        (before.get(0), before.get(1), before.get(2), before.get(3));
    s.write_schema(&with_viewer, Duration::from_secs(5))
        .await
        .unwrap();
    s.write(
        &[op(true, "container:acme/vdoc", "viewer", "user:acme/ana")],
        Duration::from_secs(5),
    )
    .await
    .unwrap();
    assert_eq!(
        closure::recheck(&shadow).await.unwrap(),
        closure::Recheck::Rebuilt
    );
    let after = c.query_one(snapshot, &[]).await.unwrap();
    let after: (String, i64, i64, i64) = (after.get(0), after.get(1), after.get(2), after.get(3));
    assert_eq!(
        before, after,
        "shadow mode leaves the live closure state, projection and mirrors alone"
    );
    let shadow_ana: Vec<String> = c
        .query(
            "select container from rebac.readable_shadow where tenant = 'acme' and principal = 'ana'",
            &[],
        )
        .await
        .unwrap()
        .iter()
        .map(|r| r.get(0))
        .collect();
    assert!(
        shadow_ana.contains(&"vdoc".to_string()),
        "shadow mode rebuilt the shadow under the new closure"
    );
    // Put the store and the live closure back.
    s.write(
        &[op(false, "container:acme/vdoc", "viewer", "user:acme/ana")],
        Duration::from_secs(5),
    )
    .await
    .unwrap();
    s.write_schema(SCHEMA, Duration::from_secs(5))
        .await
        .unwrap();
    assert_eq!(
        closure::recheck(&ctx).await.unwrap(),
        closure::Recheck::Rebuilt
    );

    keys_are_principals(&ctx).await;
    one_subject_type(&endpoint).await;

    one_leader(&ctx, &endpoint).await;
    woken_by_a_commit(&ctx, &endpoint).await;

    the_lookup_endpoint(ctx).await;
}

/// One subject type, on a database of its own: the daemon projects users exactly as before, a key SpiceDB holds names
/// no principal, and a listed type the schema does not define refuses the start.
async fn one_subject_type(endpoint: &str) {
    let url = fresh_db("rebacd_it_single").await;
    std::env::set_var("REBAC_IT_SINGLE_DB", &url);
    let ctx = Ctx::connect(config("REBAC_IT_SINGLE_DB", endpoint, Mode::Live))
        .await
        .unwrap();
    closure::check_at_start(&ctx, true).await.unwrap();
    let vault = op(true, "container:acme/vault", "member", "key:acme/k2");
    ctx.spicedb
        .write(std::slice::from_ref(&vault), Duration::from_secs(5))
        .await
        .unwrap();
    backfill::backfill(&ctx, "acme").await.unwrap();
    let d = verify::diff(&ctx, "acme", None, verify::Against::SpiceDb)
        .await
        .unwrap();
    assert_eq!(
        (d.extra_rows, d.missing_rows, d.unavailable),
        (0, 0, 0),
        "with one type, every user reads as SpiceDB says: {d:?}"
    );
    let keys: i64 = ctx
        .pool
        .get()
        .await
        .unwrap()
        .query_one(
            "select count(*) from rebac.principal_state where principal like 'key:%'",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    assert_eq!(
        keys, 0,
        "with one type, a key SpiceDB holds names no principal"
    );
    ctx.spicedb
        .write(
            &[TupleOp {
                touch: false,
                ..vault
            }],
            Duration::from_secs(5),
        )
        .await
        .unwrap();

    sql(
        &ctx,
        "update rebac.config set value = 'user,robot' where key = 'subject_type'",
    )
    .await;
    let undefined = Ctx::connect(config("REBAC_IT_SINGLE_DB", endpoint, Mode::Live))
        .await
        .unwrap();
    let refused = closure::check_at_start(&undefined, true).await.unwrap_err();
    assert!(
        format!("{refused:#}").contains("does not define: robot"),
        "a listed type the schema does not define refuses the start: {refused:#}"
    );
}

/// A second subject type: a key is granted, looked up, revoked at commit and checked against SpiceDB as a user is,
/// and a user with the same id is someone else.
async fn keys_are_principals(ctx: &Ctx) {
    sql(ctx, "set rebac.tenant = 'acme'; select rebac.write('touch', 'container:acme/vault', 'member', 'key:acme/k1')").await;
    relay::relay_once(ctx).await.unwrap();
    project::refresh_one(ctx, "acme", "key:k1", None, Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(set_of(ctx, "acme", "key:k1").await, vec!["vault"]);
    project::refresh_one(ctx, "acme", "k1", None, Duration::from_secs(2))
        .await
        .unwrap();
    assert!(
        set_of(ctx, "acme", "k1").await.is_empty(),
        "the user k1 is not the key k1"
    );
    sql(ctx, "begin; set local rebac.tenant = 'acme'; select rebac.write('delete', 'container:acme/vault', 'member', 'key:acme/k1'); commit").await;
    assert!(
        set_of(ctx, "acme", "key:k1").await.is_empty(),
        "a key's revocation is in force at commit"
    );
    relay::relay_once(ctx).await.unwrap();
    let d = verify::diff(ctx, "acme", None, verify::Against::SpiceDb)
        .await
        .unwrap();
    assert_eq!(
        (d.extra_rows, d.missing_rows, d.unavailable),
        (0, 0, 0),
        "{d:?}"
    );
}

/// With Watch on but its stream not current, the daemon still beats: the stream is judged PER PRINCIPAL
/// (`rebac.watch_ok`), so a principal looked up before the stream was last current fails closed after
/// `watch_grace_ms`, and one looked up since reads on.
async fn watch_grace_is_per_principal(ctx: &Ctx, endpoint: &str) {
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    sql(ctx, "delete from rebac.watch_state where scope = '*'").await;
    sql(ctx, "select rebac.watch_required(true); update rebac.watch_state set current_at = now() - interval '1 hour' where scope = 'watch_applied'").await;
    let hb = tokio::spawn(loops::heartbeat_loop(
        std::sync::Arc::new(
            Ctx::connect(config("REBAC_IT_DB", endpoint, Mode::Live))
                .await
                .unwrap(),
        ),
        stop,
    ));
    let c = ctx.pool.get().await.unwrap();
    let mut beats = 0i64;
    for _ in 0..250 {
        beats = c
            .query_one(
                "select count(*) from rebac.watch_state where scope = '*'",
                &[],
            )
            .await
            .unwrap()
            .get(0);
        if beats == 1 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(beats, 1, "the daemon beats with its Watch stream down");
    sql(ctx, "update rebac.principal_state set looked_up_at = now() - interval '1 minute' where tenant = 'acme' and principal = 'ana'").await;
    let err = c
        .batch_execute("set rebac.tenant = 'acme'; select * from rebac.readable_set('ana')")
        .await
        .unwrap_err();
    assert_eq!(
        err.code().map(tokio_postgres::error::SqlState::code),
        Some("RB503"),
        "looked up before Watch was last current: closed"
    );
    project::refresh_one(ctx, "acme", "ana", None, ctx.config.deadline())
        .await
        .unwrap();
    assert!(
        c.batch_execute("set rebac.tenant = 'acme'; select * from rebac.readable_set('ana')")
            .await
            .is_ok(),
        "re-projected (POST /lookup does this): reads again, though Watch is still down"
    );
    stop_tx.send(true).unwrap();
    hb.await.unwrap();
    sql(ctx, "select rebac.watch_required(false)").await;
}

/// Woken by a commit, not by a timer. With every fallback an hour away, a write committed while the loops sleep is
/// relayed, and the refresh its delivery queues is projected, within seconds: NOTIFY woke them.
async fn woken_by_a_commit(ctx: &Ctx, endpoint: &str) {
    let daemon = std::sync::Arc::new(
        Ctx::connect(Config {
            watch: false,
            wake_fallback_ms: 3_600_000,
            ..config("REBAC_IT_DB", endpoint, Mode::Live)
        })
        .await
        .unwrap(),
    );
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    let loops = [
        tokio::spawn(rebacd::wake::listen_loop(daemon.clone(), stop.clone())),
        tokio::spawn(loops::relay_loop(daemon.clone(), stop.clone())),
        tokio::spawn(loops::refresh_loop(daemon.clone(), stop.clone())),
    ];
    let listening = || async {
        ctx.pool
            .get()
            .await
            .unwrap()
            .query_one(
                "select count(*) from pg_stat_activity where query like 'listen rebac_outbox%'",
                &[],
            )
            .await
            .unwrap()
            .get::<_, i64>(0)
            == 1
    };
    for _ in 0..100 {
        if listening().await {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(listening().await, "the daemon listens");
    // Let the passes the connection itself triggers finish, so what follows can only be woken by the commit.
    tokio::time::sleep(Duration::from_millis(500)).await;
    sql(
        ctx,
        "select rebac.heartbeat('*'); set rebac.tenant = 'acme';
         select rebac.write('touch', 'container:acme/woken', 'member', 'user:acme/wren')",
    )
    .await;
    let mut seen = vec![];
    for _ in 0..150 {
        seen = set_of(ctx, "acme", "wren").await;
        if seen == ["woken"] {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(seen, ["woken"], "relayed and projected without a timer");
    stop_tx.send(true).unwrap();
    for l in loops {
        l.await.unwrap();
    }
}

/// One leader. Two daemons on one database: exactly one holds the lock; the other's Watch writes are refused by the
/// fence. The leader's lock connection is killed: before it even notices, its own Watch writes are refused (a
/// deposed leader cannot commit one more), and the other takes over.
async fn one_leader(ctx: &Ctx, endpoint: &str) {
    let lc = || Config {
        leader_election: true,
        leader_retry_ms: 100,
        heartbeat_ms: 100,
        ..config("REBAC_IT_DB", endpoint, Mode::Live)
    };
    let a = std::sync::Arc::new(Ctx::connect(lc()).await.unwrap());
    let b = std::sync::Arc::new(Ctx::connect(lc()).await.unwrap());
    let (stop_tx, stop) = tokio::sync::watch::channel(false);
    let la = tokio::spawn(rebacd::leader::leader_loop(a.clone(), stop.clone()));
    let lb = tokio::spawn(rebacd::leader::leader_loop(b.clone(), stop.clone()));
    let leaders = || {
        [&a, &b]
            .iter()
            .filter(|c| rebacd::leader::is_leader(c))
            .count()
    };
    for _ in 0..100 {
        if leaders() == 1 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    // A hold, not a wait: four retry intervals in which the other daemon never takes the lock as well.
    only_one_leads_for([&a, &b], Duration::from_millis(400)).await;
    let (lead, follow) = if rebacd::leader::is_leader(&a) {
        (a.clone(), b.clone())
    } else {
        (b.clone(), a.clone())
    };
    rebacd::leader::fenced_execute(&lead, "select rebac.watch_alive()", &[])
        .await
        .expect("the leader's Watch write passes the fence");
    // The follower, forced to try (as a daemon that wrongly believed it led would): refused.
    follow.leader_pid.store(
        lead.leader_pid.load(std::sync::atomic::Ordering::SeqCst) + 100_000,
        std::sync::atomic::Ordering::SeqCst,
    );
    let e = rebacd::leader::fenced_execute(&follow, "select rebac.watch_alive()", &[])
        .await
        .unwrap_err();
    assert!(fenced(&e), "a pid that holds no lock is fenced off: {e:#}");
    follow
        .leader_pid
        .store(0, std::sync::atomic::Ordering::SeqCst);
    // And as what it is, a daemon that does not lead (pid 0): refused too, never "no check".
    let e = rebacd::leader::fenced_execute(&follow, "select rebac.watch_alive()", &[])
        .await
        .unwrap_err();
    assert!(
        fenced(&e),
        "a daemon that does not lead is fenced off: {e:#}"
    );
    // Kill the leader's lock connection. Its pid is still set (it has not noticed): the fence refuses it anyway.
    let pid = lead.leader_pid.load(std::sync::atomic::Ordering::SeqCst);
    sql(ctx, &format!("select pg_terminate_backend({pid})")).await;
    tokio::time::sleep(Duration::from_millis(20)).await;
    if lead.leader_pid.load(std::sync::atomic::Ordering::SeqCst) == pid {
        let e = rebacd::leader::fenced_execute(&lead, "select rebac.watch_alive()", &[])
            .await
            .unwrap_err();
        assert!(fenced(&e), "a deposed leader cannot commit: {e:#}");
    }
    let mut took_over = false;
    for _ in 0..200 {
        if rebacd::leader::is_leader(&follow) {
            took_over = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(took_over, "the other daemon takes over");
    only_one_leads_for([&a, &b], Duration::from_millis(400)).await;
    rebacd::leader::fenced_execute(&follow, "select rebac.watch_alive()", &[])
        .await
        .expect("the new leader's write passes");
    stop_tx.send(true).unwrap();
    la.await.unwrap();
    lb.await.unwrap();
    // A shadow daemon takes its own lock, so it never displaces the live leader.
    assert_eq!(
        rebacd::leader::lock_key(
            &Ctx::connect(config("REBAC_IT_DB", endpoint, Mode::Shadow))
                .await
                .unwrap()
        ),
        2
    );
}

/// The lookup endpoint behind a bearer token: no token or a wrong one is 401 and asks SpiceDB nothing; the right one
/// projects. /healthz stays open.
async fn the_lookup_endpoint(ctx: Ctx) {
    use tower::ServiceExt;
    let ctx = std::sync::Arc::new(ctx);
    let app = rebacd::http::router(ctx.clone(), Some("lookup-secret".into()));
    let req = |auth: Option<&str>, path: &str| {
        let mut b = axum::http::Request::builder()
            .method(if path == "/lookup" { "POST" } else { "GET" })
            .uri(path)
            .header("content-type", "application/json");
        if let Some(a) = auth {
            b = b.header("authorization", a);
        }
        b.body(axum::body::Body::from(
            r#"{"tenant":"acme","principal":"tok-probe"}"#,
        ))
        .unwrap()
    };
    for (auth, path) in [
        (None, "/lookup"),
        (Some("Bearer wrong"), "/lookup"),
        (Some("lookup-secret"), "/lookup"),
        (None, "/status"),
    ] {
        let r = app.clone().oneshot(req(auth, path)).await.unwrap();
        assert_eq!(r.status(), 401, "{path} with {auth:?} is refused");
    }
    let n: i64 = ctx
        .pool
        .get()
        .await
        .unwrap()
        .query_one(
            "select count(*) from rebac.principal_state where principal = 'tok-probe'",
            &[],
        )
        .await
        .unwrap()
        .get(0);
    assert_eq!(n, 0, "a refused lookup projects nothing");
    let r = app
        .clone()
        .oneshot(req(Some("Bearer lookup-secret"), "/lookup"))
        .await
        .unwrap();
    assert_eq!(r.status(), 200, "the right token is served");
    let r = app.clone().oneshot(req(None, "/healthz")).await.unwrap();
    assert_eq!(r.status(), 200, "/healthz needs no token");
    let r = app.clone().oneshot(req(None, "/metrics")).await.unwrap();
    assert_eq!(r.status(), 401, "/metrics is behind the token");
    let r = app
        .clone()
        .oneshot(req(Some("Bearer lookup-secret"), "/metrics"))
        .await
        .unwrap();
    assert_eq!(r.status(), 200);
    let body = axum::body::to_bytes(r.into_body(), 1 << 20).await.unwrap();
    let text = String::from_utf8(body.to_vec()).unwrap();
    assert!(text.contains("\nrebac_up 1\n"), "metrics: {text}");
    assert!(text.contains("rebac_pending_outbox "), "metrics: {text}");
    assert!(!text.contains("acme"), "no tenant id is ever a label");
}

/// Exactly one of two daemons leads at every check for `hold`: the other never takes the lock as well.
async fn only_one_leads_for(daemons: [&Ctx; 2], hold: Duration) {
    let until = tokio::time::Instant::now() + hold;
    while tokio::time::Instant::now() < until {
        let leading = daemons
            .iter()
            .filter(|c| rebacd::leader::is_leader(c))
            .count();
        assert_eq!(leading, 1, "exactly one of two daemons leads");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// Wait up to 10 s for `q`, a boolean query, to hold.
async fn until(ctx: &Ctx, q: &str) -> bool {
    for _ in 0..500 {
        let c = ctx.pool.get().await.unwrap();
        if c.query_one(q, &[]).await.unwrap().get::<_, bool>(0) {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    false
}

/// `rebacd <args>` with a rebac.toml that names `db` and the test SpiceDB (plus `extra` lines), as `role` with `password`
/// when one is given. It must exit at once: what it exited with, and what it said.
async fn refused_at_start(
    db: &str,
    login: Option<(&str, &str)>,
    extra: &str,
    args: &[&str],
) -> (bool, String) {
    let mut url = url::Url::parse(db).unwrap();
    if let Some((role, password)) = login {
        url.set_username(role).unwrap();
        url.set_password(Some(password)).unwrap();
    }
    let endpoint =
        std::env::var("REBAC_IT_SPICEDB").unwrap_or_else(|_| "http://127.0.0.1:50061".into());
    static RUNS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    let run = RUNS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!("rebacd-refused-{}-{run}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let toml = dir.join("rebac.toml");
    std::fs::write(
        &toml,
        format!(
            "database_url_env = \"REBAC_REFUSED_DB\"\nspicedb_endpoint = \"{endpoint}\"\n\
             spicedb_token_env = \"REBAC_IT_TOKEN\"\nlisten = \"127.0.0.1:0\"\n{extra}"
        ),
    )
    .unwrap();
    let mut child = std::process::Command::new(env!("CARGO_BIN_EXE_rebacd"))
        .arg("--config")
        .arg(&toml)
        .args(args)
        .env("REBAC_REFUSED_DB", url.as_str())
        .env("REBAC_IT_TOKEN", KEY)
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let mut exited = None;
    for _ in 0..300 {
        if let Some(status) = child.try_wait().unwrap() {
            exited = Some(status);
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    if exited.is_none() {
        child.kill().unwrap();
    }
    let out = child.wait_with_output().unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    (
        exited.is_some_and(|s| !s.success()),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

/// A role whose connection limit cannot hold this daemon's connections, those of the daemons already running and a
/// build or verify beside them: the daemon refuses to start, saying so, rather than leave a verify unable to connect.
#[tokio::test(flavor = "multi_thread")]
async fn a_daemon_refuses_a_role_whose_connection_limit_is_too_small() {
    if !enabled() {
        return;
    }
    let url = fresh_db("rebac_it_connlimit").await;
    let (db, conn) = tokio_postgres::connect(&url, tokio_postgres::NoTls)
        .await
        .unwrap();
    tokio::spawn(conn);
    db.batch_execute(
        "do $$ begin if not exists (select 1 from pg_roles where rolname = 'rebacd_small') then
           create role rebacd_small login password 'small'; end if; end $$;
         alter role rebacd_small connection limit 6;
         grant usage on schema rebac to rebacd_small;
         grant select, insert, update, delete on all tables in schema rebac to rebacd_small;
         grant usage, select on all sequences in schema rebac to rebacd_small;
         grant execute on all functions in schema rebac to rebacd_small",
    )
    .await
    .unwrap();
    let (refused, said) =
        refused_at_start(&url, Some(("rebacd_small", "small")), "", &["run"]).await;
    assert!(refused, "it refuses to run, at once");
    assert!(said.contains("connection limit"), "and says why: {said}");
}

/// This build carries no index. A storage installed in the database, or an index configured in rebac.toml, would not
/// be kept by it, so it refuses to run, naming it; and a build or verify of an index it does not carry is refused.
#[tokio::test(flavor = "multi_thread")]
async fn a_daemon_refuses_what_it_does_not_carry() {
    if !enabled() {
        return;
    }
    let url = fresh_db("rebac_it_uncarried").await;
    let (refused, said) = refused_at_start(&url, None, "[index.other]\n", &["run"]).await;
    assert!(refused, "an index configured and not carried");
    assert!(
        said.contains("[index.other]") && said.contains("carries: none"),
        "says which: {said}"
    );
    for args in [
        &["build", "--index", "other", "--tenant", "acme"][..],
        &["verify", "--index", "other", "--tenant", "acme"][..],
    ] {
        let (refused, said) = refused_at_start(&url, None, "", args).await;
        assert!(refused, "{} of an index not carried", args[0]);
        assert!(
            said.contains("carries no index named \"other\" (it carries: none)"),
            "says so: {said}"
        );
    }
    let (db, conn) = tokio_postgres::connect(&url, tokio_postgres::NoTls)
        .await
        .unwrap();
    tokio::spawn(conn);
    db.batch_execute(
        "create function rebac.hook_other(event text) returns void language sql as $$ $$",
    )
    .await
    .unwrap();
    let (refused, said) = refused_at_start(&url, None, "", &["run"]).await;
    assert!(refused, "a storage installed and not carried");
    assert!(
        said.contains("storage \"other\" is installed"),
        "says which: {said}"
    );
}

/// An upgraded install keeps its previous max_projection_age_ms (0.4's default: 1 hour = 3,600,000 ms). The new
/// daily sweep default (86,400,000 ms) is above that bound, so rebacd refuses to start until the operator either
/// raises the bound or shortens sweep_interval_ms.
#[tokio::test(flavor = "multi_thread")]
async fn a_daemon_refuses_a_sweep_interval_at_or_above_freshness_bound() {
    if !enabled() {
        return;
    }
    let url = fresh_db("rebac_it_sweep_bound").await;
    let (db, conn) = tokio_postgres::connect(&url, tokio_postgres::NoTls)
        .await
        .unwrap();
    tokio::spawn(conn);
    db.batch_execute(
        "update rebac.config set value = '3600000' where key = 'max_projection_age_ms'",
    )
    .await
    .unwrap();
    let (refused, said) = refused_at_start(&url, None, "", &["run"]).await;
    assert!(
        refused,
        "refuses daily sweep against a 1-hour freshness bound"
    );
    assert!(
        said.contains("sweep_interval_ms (86400000)")
            && said.contains("max_projection_age_ms (3600000)"),
        "names both values: {said}"
    );
}
