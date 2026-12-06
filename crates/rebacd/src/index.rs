//! An index kept beside the projection: the daemon's half of a storage that `sql/rebac.sql` does not ship.
//!
//! The projection is kept whichever storage serves, so a storage's daemon half is an index beside it, not in its
//! place. An index widens only from Watch, in revision order: the applier hands it each message, before
//! `rebac.apply_watch` records it, in the same transaction. Its removals reach it at commit, in SQL, through its hook
//! (`rebac.storage_event('narrow')`). A build carries its indexes from the start (`crate::cli::main`); this repository's carries
//! none, and refuses to run beside a storage it does not carry (`check_carried`).

use crate::authzed::api::v1::WatchResponse;
use crate::loops::WatchRows;
use crate::Ctx;
use futures::future::BoxFuture;
use std::any::Any;
use std::sync::Arc;
use tokio::{sync::watch, task::JoinHandle};
use tokio_postgres::Transaction;

/// What an index asked SpiceDB about one message before its transaction opened, handed back to it inside.
pub type Asked = Box<dyn Any + Send>;

/// One Watch message, as the applier has it.
pub struct Change<'a> {
    pub message: &'a WatchResponse,
    pub rows: &'a WatchRows,
    /// The position the message brings the stream to.
    pub token: Option<&'a str>,
}

/// A verify's verdict: what it found, printed as one JSON line, and whether it found nothing extra.
pub struct Verdict {
    pub report: serde_json::Value,
    pub ok: bool,
}

pub trait Index: Send + Sync {
    /// Its storage's name in `rebac.storages()` (`rebac.hook_<name>(text)`), and its table in `rebac.toml` (`[index.<name>]`).
    fn name(&self) -> &'static str;

    /// Refuses a configuration it cannot be kept current under. `rebacd run` asks before any loop starts.
    fn check_start<'a>(&'a self, ctx: &'a Ctx) -> BoxFuture<'a, anyhow::Result<()>>;

    /// What only SpiceDB can decide about a message, asked before its transaction opens, so that no lock is held
    /// across the call.
    fn ask<'a>(
        &'a self,
        ctx: &'a Ctx,
        change: &'a Change<'a>,
    ) -> BoxFuture<'a, anyhow::Result<Asked>>;

    /// The message applied, inside its transaction, before `rebac.apply_watch` records it: the outbox is read as it
    /// stood before this message.
    fn apply<'a>(
        &'a self,
        ctx: &'a Ctx,
        tx: &'a Transaction<'_>,
        change: &'a Change<'a>,
        asked: Asked,
    ) -> BoxFuture<'a, anyhow::Result<()>>;

    /// A checkpoint that carried no change, in the heartbeat's transaction, before the stream's position moves to it.
    fn checkpoint<'a>(
        &'a self,
        tx: &'a Transaction<'_>,
        position: &'a str,
    ) -> BoxFuture<'a, anyhow::Result<()>>;

    /// Its own loops, started by `rebacd run` beside the daemon's and stopped with them.
    fn loops(
        &self,
        ctx: Arc<Ctx>,
        stop: watch::Receiver<bool>,
    ) -> Vec<(&'static str, JoinHandle<()>)>;

    /// `rebacd build --index <name> --tenant <t>`: builds the tenant, or rebuilds one a verify closed.
    fn build<'a>(&'a self, ctx: &'a Ctx, tenant: &'a str) -> BoxFuture<'a, anyhow::Result<()>>;

    /// `rebacd verify --index <name> --tenant <t>`: the tenant against SpiceDB.
    fn verify<'a>(
        &'a self,
        ctx: &'a Ctx,
        tenant: &'a str,
        sample: Option<i64>,
    ) -> BoxFuture<'a, anyhow::Result<Verdict>>;
}

/// The index this daemon carries by that name, or a refusal that names the ones it does.
pub fn carried<'a>(ctx: &'a Ctx, name: &str) -> anyhow::Result<&'a dyn Index> {
    ctx.indexes
        .iter()
        .find(|i| i.name() == name)
        .map(AsRef::as_ref)
        .ok_or_else(|| {
            anyhow::anyhow!(
                "this rebacd carries no index named {name:?} (it carries: {})",
                names(ctx)
            )
        })
}

/// A storage installed in the database (`rebac.storages()`) or configured in `rebac.toml` (`[index.<name>]`) that this
/// daemon does not carry would not be kept: its index would fall behind while it served. So `rebacd run` refuses,
/// naming it, before anything else; then each index it carries checks its own configuration.
pub async fn check_carried(ctx: &Ctx) -> anyhow::Result<()> {
    let installed: Vec<String> = ctx
        .pool
        .get()
        .await?
        .query(
            "select x from rebac.storages() x where x <> 'projection' order by x collate \"C\"",
            &[],
        )
        .await?
        .iter()
        .map(|r| r.get(0))
        .collect();
    let lacking = |name: &str| !ctx.indexes.iter().any(|i| i.name() == name);
    if let Some(name) = installed.iter().find(|n| lacking(n)) {
        anyhow::bail!(
            "storage {name:?} is installed in this database (rebac.storages()), and this rebacd does not carry its index \
             (it carries: {}): run the rebacd built with it",
            names(ctx)
        );
    }
    if let Some(name) = ctx.config.index.keys().find(|n| lacking(n)) {
        anyhow::bail!(
            "rebac.toml configures [index.{name}], and this rebacd does not carry that index (it carries: {})",
            names(ctx)
        );
    }
    for index in &ctx.indexes {
        index.check_start(ctx).await?;
    }
    Ok(())
}

fn names(ctx: &Ctx) -> String {
    if ctx.indexes.is_empty() {
        return "none".into();
    }
    ctx.indexes
        .iter()
        .map(|i| i.name())
        .collect::<Vec<_>>()
        .join(", ")
}
