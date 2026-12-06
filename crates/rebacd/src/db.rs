//! Postgres access. Every step the daemon takes is a `rebac.*` SQL function; this module only calls them.

use deadpool_postgres::{Manager, ManagerConfig, Pool, RecyclingMethod};

/// A pool over the connection string, with TLS as its `sslmode` says (`tls.rs`).
pub fn pool(url: &str, size: usize) -> anyhow::Result<Pool> {
    let (pg, tls) = crate::tls::configure(url)?;
    let mgr = Manager::from_config(
        pg,
        tls,
        ManagerConfig {
            recycling_method: RecyclingMethod::Fast,
        },
    );
    Ok(Pool::builder(mgr).max_size(size).build()?)
}

/// The connections one daemon opens at most: its pool (`refresh_concurrency` lookups and six for the loops), the leader
/// lock's connection and the LISTEN connection.
#[must_use]
pub fn connections_per_daemon(refresh_concurrency: usize) -> usize {
    refresh_concurrency + 6 + 2
}

/// What a `rebacd build` or `verify` run beside the daemons opens at once, at most.
pub const CLI_CONNECTIONS: usize = 4;

/// The LISTEN connection's `application_name`: one per running daemon, which is how a starting daemon counts the
/// others.
pub const LISTEN_APPLICATION: &str = "rebacd-listen";

/// Refuse to start under a role whose connection limit cannot hold every daemon's connections (those already running,
/// counted by their LISTEN connection, and this one) and a build or verify beside them. A limit too small does not fail
/// at once: it fails later, when a pool grows or a verify cannot connect, so it is refused here. A superuser, or a role
/// with no limit, is not limited.
pub async fn check_connection_limit(
    db: &impl deadpool_postgres::GenericClient,
    per_daemon: usize,
) -> anyhow::Result<()> {
    let row = db
        .query_one(
            "select r.rolname::text, r.rolconnlimit, r.rolsuper,
                    (select count(*) from pg_stat_activity a where a.usename = r.rolname and a.application_name = $1)
             from pg_roles r where r.rolname = current_user",
            &[&LISTEN_APPLICATION],
        )
        .await?;
    let (role, limit, superuser, others): (String, i32, bool, i64) =
        (row.get(0), row.get(1), row.get(2), row.get(3));
    let daemons = usize::try_from(others).unwrap_or(0) + 1;
    let need = daemons * per_daemon + CLI_CONNECTIONS;
    if !superuser && limit >= 0 && usize::try_from(limit).unwrap_or(0) < need {
        anyhow::bail!(
            "role {role}'s connection limit is {limit}: {daemons} daemon(s) open up to {per_daemon} connections each, \
             and a build or verify beside them up to {CLI_CONNECTIONS}; raise it to at least {need} \
             (alter role {role} connection limit {need})"
        );
    }
    Ok(())
}

/// What is projected, read from `rebac.config`. `subject_type` is a comma-separated list; the first is the default,
/// the type a principal named without one reads as.
#[derive(Debug, Clone)]
pub struct Projection {
    pub resource_type: String,
    pub permission: String,
    /// Never empty: `load` refuses a list that names no type.
    subject_types: Vec<String>,
}

impl Projection {
    pub async fn load(db: &impl deadpool_postgres::GenericClient) -> anyhow::Result<Self> {
        let get = |k: &'static str| async move {
            let row = db.query_one("select rebac.setting($1)", &[&k]).await?;
            row.get::<_, Option<String>>(0)
                .ok_or_else(|| anyhow::anyhow!("rebac.config has no `{k}`"))
        };
        Ok(Self {
            resource_type: get("resource_type").await?,
            permission: get("permission").await?,
            subject_types: subject_types(&get("subject_type").await?)?,
        })
    }

    /// The projected subject types, the default first.
    pub fn subject_types(&self) -> &[String] {
        &self.subject_types
    }

    /// The type a principal named without one reads as: the first subject type.
    pub fn default_subject_type(&self) -> &str {
        &self.subject_types[0]
    }
}

/// `rebac.config`'s `subject_type`, a comma-separated list, as `rebac.subject_types()` reads it.
pub fn subject_types(list: &str) -> anyhow::Result<Vec<String>> {
    let types: Vec<String> = list
        .split(',')
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .map(str::to_string)
        .collect();
    anyhow::ensure!(
        !types.is_empty(),
        "rebac.config's `subject_type` names no type"
    );
    Ok(types)
}

/// An object id with this tenant's prefix removed, or None when it carries another prefix: never a tenant to trust.
pub fn strip(prefix: &str, id: &str) -> Option<String> {
    if prefix.is_empty() {
        Some(id.to_string())
    } else {
        id.strip_prefix(prefix).map(str::to_string)
    }
}

#[cfg(test)]
mod tests {
    use super::subject_types;

    #[test]
    fn a_list_is_trimmed_and_its_empty_entries_dropped() {
        assert_eq!(subject_types(" user ,\tkey,, ").unwrap(), ["user", "key"]);
    }

    #[test]
    fn a_list_that_names_no_type_is_refused() {
        assert!(subject_types("").is_err());
        assert!(subject_types(" , ,").is_err());
    }
}
