//! Projecting one principal: lock it, read its pending revocations, ask SpiceDB, write what is left.

use crate::config::Mode;
use crate::{db, spicedb::is_rejected_subject, Ctx};
use std::{collections::BTreeSet, time::Duration};
use tonic::Status;

/// Why a principal could not be projected. Either way its set is unknown, never empty.
#[derive(Debug)]
pub enum ProjectError {
    /// SpiceDB could not answer.
    Unavailable(Status),
    /// Postgres could not answer, or refused a write.
    Db(anyhow::Error),
}

impl std::fmt::Display for ProjectError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ProjectError::Unavailable(s) => {
                write!(f, "spicedb unavailable: {:?} {}", s.code(), s.message())
            }
            ProjectError::Db(e) => write!(f, "database: {e}"),
        }
    }
}

impl std::error::Error for ProjectError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            ProjectError::Unavailable(s) => Some(s),
            ProjectError::Db(e) => Some(e.as_ref()),
        }
    }
}

impl From<tokio_postgres::Error> for ProjectError {
    fn from(e: tokio_postgres::Error) -> Self {
        ProjectError::Db(e.into())
    }
}

impl From<deadpool_postgres::PoolError> for ProjectError {
    fn from(e: deadpool_postgres::PoolError) -> Self {
        ProjectError::Db(e.into())
    }
}

impl From<anyhow::Error> for ProjectError {
    fn from(e: anyhow::Error) -> Self {
        ProjectError::Db(e)
    }
}

#[derive(Debug, Default, Clone, Copy)]
pub struct Projected {
    pub containers: i32,
    /// SpiceDB answered as it did when the set was last projected, and nothing changed it since: only the lookup's
    /// time moved (`rebac.confirm`).
    pub unchanged: bool,
    /// Subjects SpiceDB refused to parse: each contributes nothing (fail closed for that identity).
    pub rejected: usize,
    /// Ids SpiceDB returned under another tenant's prefix: dropped.
    pub foreign: usize,
}

/// The containers a principal's subjects hold, per SpiceDB, stripped of the tenant prefix.
///
/// # Errors
///
/// [`ProjectError::Unavailable`] when SpiceDB cannot answer for a subject it accepts; [`ProjectError::Db`] on a
/// database error.
pub async fn lookup(
    ctx: &Ctx,
    db: &impl deadpool_postgres::GenericClient,
    tenant: &str,
    principal: &str,
    token: Option<&str>,
    deadline: Duration,
) -> Result<(BTreeSet<String>, Projected), ProjectError> {
    let subjects: Vec<String> = db
        .query("select rebac.subjects_of($1, $2)", &[&tenant, &principal])
        .await?
        .iter()
        .map(|r| r.get(0))
        .collect();
    let row = db
        .query_one(
            "select rebac.prefix($1), coalesce(rebac.setting('wildcard_probe'), '__rebac_anyone__')",
            &[&tenant],
        )
        .await?;
    let (prefix, probe): (String, String) = (row.get(0), row.get(1));
    let mut out = BTreeSet::new();
    let mut stats = Projected::default();
    for s in &subjects {
        // A wildcard node ('#user:*') reads as `user:*`, which SpiceDB cannot look up: it is looked up as a stand-in
        // that holds no grant of its own, and rebac.project keeps only what the mirror grants to the wildcard.
        let subject = match s.strip_suffix(":*") {
            Some(ty) if !ty.contains('#') => format!("{ty}:{prefix}{probe}"),
            _ => s.clone(),
        };
        match ctx
            .spicedb
            .lookup_resources(
                &ctx.projection.resource_type,
                &ctx.projection.permission,
                &subject,
                token,
                deadline,
            )
            .await
        {
            Ok(ids) => {
                for id in ids {
                    match db::strip(&prefix, &id) {
                        Some(c) => {
                            out.insert(c);
                        }
                        None => stats.foreign += 1,
                    }
                }
            }
            Err(e) if is_rejected_subject(&e) => stats.rejected += 1,
            Err(e) => return Err(ProjectError::Unavailable(e)),
        }
    }
    Ok((out, stats))
}

/// The grant nodes a principal stands for, per SpiceDB: for each subject-set relation the closure names
/// (`group#member`), the sets each of its subjects is a member of, as `#group:eng#member`. `None` when grant nodes are
/// off, for a node itself, and in shadow mode (which projects every grant per principal).
///
/// # Errors
///
/// [`ProjectError::Unavailable`] when SpiceDB cannot answer: never fewer memberships. [`ProjectError::Db`] on a
/// database error.
pub async fn memberships(
    ctx: &Ctx,
    db: &impl deadpool_postgres::GenericClient,
    tenant: &str,
    principal: &str,
    token: Option<&str>,
    deadline: Duration,
) -> Result<Option<Vec<String>>, ProjectError> {
    let on: bool = db.query_one("select rebac.nodes_on()", &[]).await?.get(0);
    if !on || principal.starts_with('#') || ctx.config.mode != Mode::Live {
        return Ok(None);
    }
    let sets: Vec<(String, String)> = db
        .query(
            "select resource_type, relation from rebac.view_relation where kind = 'set' order by 1, 2",
            &[],
        )
        .await?
        .iter()
        .map(|r| (r.get(0), r.get(1)))
        .collect();
    let mut nodes = BTreeSet::new();
    if sets.is_empty() {
        return Ok(Some(vec![]));
    }
    let subjects: Vec<String> = db
        .query("select rebac.subjects_of($1, $2)", &[&tenant, &principal])
        .await?
        .iter()
        .map(|r| r.get(0))
        .collect();
    let prefix: String = db
        .query_one("select rebac.prefix($1)", &[&tenant])
        .await?
        .get(0);
    for s in subjects.iter().filter(|s| !s.contains('#')) {
        for (ty, rel) in &sets {
            match ctx
                .spicedb
                .lookup_resources(ty, rel, s, token, deadline)
                .await
            {
                Ok(ids) => {
                    for id in ids {
                        if let Some(set) = db::strip(&prefix, &id) {
                            nodes.insert(format!("#{ty}:{set}#{rel}"));
                        }
                    }
                }
                Err(e) if is_rejected_subject(&e) => {}
                Err(e) => return Err(ProjectError::Unavailable(e)),
            }
        }
    }
    Ok(Some(nodes.into_iter().collect()))
}

/// Re-project one principal. The principal's lock is taken BEFORE SpiceDB is asked, so a lookup that began before a
/// revocation cannot finish after it and write the grant back; pending revocations are read before the lookup too.
///
/// # Errors
///
/// As [`lookup`] and [`memberships`]; nothing is written then.
pub async fn refresh_one(
    ctx: &Ctx,
    tenant: &str,
    principal: &str,
    token: Option<&str>,
    deadline: Duration,
) -> Result<Projected, ProjectError> {
    let mut client = ctx.pool.get().await?;
    let tx = client.transaction().await?;
    tx.execute(
        "select rebac.lock_principal($1, $2)",
        &[&tenant, &principal],
    )
    .await?;
    // Before the subjects are read: a subject unlinked from here on makes rebac.project store nothing.
    let subjects_seen: Option<i64> = if ctx.config.mode == Mode::Live {
        tx.query_one("select rebac.begin_refresh($1, $2)", &[&tenant, &principal])
            .await?
            .get(0)
    } else {
        None
    };
    let pending: BTreeSet<String> = tx
        .query(
            "select rebac.pending_revoked($1, $2)",
            &[&tenant, &principal],
        )
        .await?
        .iter()
        .map(|r| r.get(0))
        .collect();
    // A change seen on Watch since this refresh was claimed re-queues it FULLY CONSISTENT (zedtoken ''); it committed
    // before this lock was granted, so read it now and never look up at the older token it was claimed with.
    let requeued_full: bool = tx
        .query_one(
            "select exists (select 1 from rebac.refresh where tenant = $1 and principal = $2 and zedtoken = '')",
            &[&tenant, &principal],
        )
        .await?
        .get(0);
    let token = if requeued_full { None } else { token };
    // Memberships a pending revocation ends, read before SpiceDB is asked for the same reason as `pending`.
    let left: BTreeSet<String> = tx
        .query(
            "select rebac.pending_left_nodes($1, $2)",
            &[&tenant, &principal],
        )
        .await?
        .iter()
        .map(|r| r.get(0))
        .collect();
    // Freshness is stamped from this database's clock, just before SpiceDB is asked: the set reflects every change
    // SpiceDB held at this instant (or, at_least_as_fresh, within SpiceDB's revision quantization of it).
    let looked_up_at: std::time::SystemTime =
        tx.query_one("select clock_timestamp()", &[]).await?.get(0);
    let (found, mut stats) = lookup(ctx, &tx, tenant, principal, token, deadline).await?;
    let nodes: Option<Vec<String>> = memberships(ctx, &tx, tenant, principal, token, deadline)
        .await?
        .map(|n| n.into_iter().filter(|x| !left.contains(x)).collect());
    let containers: Vec<String> = found.into_iter().filter(|c| !pending.contains(c)).collect();
    let digest = lookup_digest(&containers, nodes.as_deref());
    let target = match ctx.config.mode {
        Mode::Live => "live",
        Mode::Shadow => "shadow",
    };
    let confirmed: Option<i32> = if ctx.config.mode == Mode::Live {
        tx.query_one(
            "select rebac.confirm($1, $2, $3, $4, $5)",
            &[&tenant, &principal, &digest, &token, &looked_up_at],
        )
        .await?
        .get(0)
    } else {
        None
    };
    if let Some(n) = confirmed {
        stats.containers = n;
        stats.unchanged = true;
    } else {
        stats.containers = tx
            .query_one(
                "select rebac.project($1, $2, $3, $4, $5, $6, $7, $8, $9)",
                &[
                    &tenant,
                    &principal,
                    &containers,
                    &token,
                    &target,
                    &looked_up_at,
                    &nodes,
                    &digest,
                    &subjects_seen,
                ],
            )
            .await?
            .get(0);
    }
    tx.commit().await?;
    if stats.rejected > 0 || stats.foreign > 0 {
        tracing::warn!(
            rejected = stats.rejected,
            foreign = stats.foreign,
            "subjects or ids skipped during a projection"
        );
    }
    Ok(stats)
}

/// The SHA-256 of one lookup: its containers and, when grant nodes are on, its memberships, both in order. Each id is
/// length-prefixed, so no two lookups encode alike. `rebac.confirm` skips a projection only when this matches the
/// digest stored by the last one, so it is a cryptographic hash, never a checksum.
#[must_use]
pub fn lookup_digest(containers: &[String], nodes: Option<&[String]>) -> Vec<u8> {
    fn list(hash: &mut ring::digest::Context, ids: &[String]) {
        hash.update(&(ids.len() as u64).to_be_bytes());
        for id in ids {
            hash.update(&(id.len() as u64).to_be_bytes());
            hash.update(id.as_bytes());
        }
    }
    let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
    list(&mut hash, containers);
    if let Some(nodes) = nodes {
        hash.update(b"nodes");
        list(&mut hash, nodes);
    }
    hash.finish().as_ref().to_vec()
}

#[cfg(test)]
mod tests {
    use super::lookup_digest;

    fn ids(xs: &[&str]) -> Vec<String> {
        xs.iter().map(|x| (*x).to_string()).collect()
    }

    /// The digest's bytes, pinned: SHA-256 over the count, then each id's length and bytes (lengths as 64-bit
    /// big-endian), for ids in byte order. `rebac.confirm` compares a digest stored by one release with one computed
    /// by the next, so the encoding may never drift.
    #[test]
    fn a_lookup_digest_is_the_canonical_set_digest() {
        let hex = |d: Vec<u8>| d.iter().map(|b| format!("{b:02x}")).collect::<String>();
        assert_eq!(
            hex(lookup_digest(&ids(&["B", "a", "é"]), None)),
            "c9b977b8cda4abd38dbdcf7785f64326d22ab7b22e111b24cb22f1a680391b83"
        );
        assert_eq!(
            hex(lookup_digest(&[], None)),
            "af5570f5a1810b7af78caf4bc70a660f0df51e42baf91d4de5b2328de0e83dfc"
        );
    }

    #[test]
    fn a_lookup_digest_tells_apart_what_a_projection_would() {
        let base = lookup_digest(&ids(&["a", "b"]), Some(&ids(&["#group:eng#member"])));
        assert_eq!(base.len(), 32);
        assert_eq!(
            base,
            lookup_digest(&ids(&["a", "b"]), Some(&ids(&["#group:eng#member"])))
        );
        assert_ne!(
            base,
            lookup_digest(&ids(&["a"]), Some(&ids(&["#group:eng#member"]))),
            "a container fewer"
        );
        assert_ne!(
            base,
            lookup_digest(&ids(&["a", "b"]), Some(&[])),
            "a membership fewer"
        );
        assert_ne!(
            base,
            lookup_digest(&ids(&["a", "b"]), None),
            "memberships not looked up"
        );
        assert_ne!(
            lookup_digest(&ids(&["ab"]), None),
            lookup_digest(&ids(&["a", "b"]), None),
            "ids are delimited"
        );
        assert_ne!(
            lookup_digest(&ids(&["a"]), Some(&ids(&["b"]))),
            lookup_digest(&ids(&["a", "b"]), Some(&[])),
            "containers and memberships are delimited"
        );
    }
}
