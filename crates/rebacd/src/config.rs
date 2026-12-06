//! The daemon's configuration: how to reach SpiceDB and Postgres, and how hard to run. What is projected (the
//! resource type, the permission, the tenant separator) is NOT here: it lives in `rebac.config`, the one table the SQL
//! and the daemon both read, so the two cannot disagree.

use serde::Deserialize;
use std::{path::Path, time::Duration};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Consistency {
    /// Each lookup is at least as fresh as the write that queued it (its zedtoken); fully consistent without one.
    AtLeastAsFresh,
    FullyConsistent,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    /// Relay the outbox and keep `rebac.readable`.
    Live,
    /// Write only `rebac.readable_shadow`, relay nothing, re-send nothing: for proving a projection before it is used.
    Shadow,
}

// Each bool is a setting of its own in rebac.toml.
#[allow(clippy::struct_excessive_bools)]
#[derive(Debug, Clone, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Config {
    pub database_url_env: String,
    pub spicedb_endpoint: String,
    /// The NAME of the environment variable holding the SpiceDB token, never the token.
    pub spicedb_token_env: String,
    /// A PEM file of the CA that signed SpiceDB's certificate, for an `https://` endpoint with a private CA. Without
    /// one, the public roots.
    pub spicedb_ca_file: Option<std::path::PathBuf>,
    /// Allow a plaintext `http://` endpoint at a public address. Plaintext to a loopback or private address is
    /// allowed without it.
    pub spicedb_insecure: bool,
    pub consistency: Consistency,
    pub mode: Mode,
    pub listen: String,
    /// The NAME of the environment variable holding a bearer token for `POST /lookup`, `GET /status` and `GET /metrics`, never the
    /// token. Set, each such request must carry `Authorization: Bearer <token>` (compared in constant time) or gets 401.
    /// Unset, they are open to whoever can reach `listen`, which is why `listen` defaults to loopback.
    pub lookup_token_env: Option<String>,
    pub deadline_ms: u64,
    pub read_deadline_ms: u64,
    /// How often the daemon checks that SpiceDB answers. It writes to Postgres far less often: the heartbeat and the
    /// Watch currency are leases of `max_staleness_ms` (in `rebac.config`), renewed every third of it.
    pub heartbeat_ms: u64,
    pub relay_batch: i32,
    pub relay_per_tenant: i32,
    pub relay_window: i32,
    /// The first wait after a failed relay pass; failures double it, to 10 s. An idle relay waits for NOTIFY instead.
    pub relay_idle_ms: u64,
    pub relay_lock_timeout_ms: u64,
    pub relay_statement_timeout_ms: u64,
    pub refresh_concurrency: usize,
    pub refresh_lease_ms: i32,
    /// The wait after a failed refresh pass. An idle refresh worker waits for NOTIFY, or for the next row's due time.
    pub refresh_idle_ms: u64,
    /// The longest any loop sleeps without being woken: a backstop for a notification lost in a way nothing
    /// noticed. Every (re)connection of the LISTEN session already wakes every loop once.
    pub wake_fallback_ms: u64,
    /// How often the sweep re-projects everyone. A backstop: revocations through
    /// `rebac.write` are in force at commit, Watch applies the rest as delivered, and a refresh whose lookup is
    /// unchanged writes nothing. Must be below `max_projection_age_ms`.
    pub sweep_interval_ms: i64,
    /// Ignored since 0.5, when the blind re-send of recent revocations it timed was removed; still accepted so that
    /// existing configuration files load.
    pub sweep_settle_ms: i64,
    /// Follow SpiceDB's Watch and apply changes made outside `rebac.write` (revocations narrowed at once). On, reads
    /// also depend on the stream, per principal (`rebac.watch_ok`, `watch_grace_ms`): a store that cannot serve Watch
    /// fails reads closed, so turn it off there, and such changes then wait for the sweep (G7).
    pub watch: bool,
    /// The oldest applied Watch position the daemon resumes from. Older, it restarts from head with a gap (sets looked
    /// up before fail closed until re-projected), because SpiceDB may have garbage-collected the changes in between
    /// without an error. Keep it below SpiceDB's `--datastore-gc-window` (24 h by default).
    pub watch_resume_max_age_ms: u64,
    /// How a reopened Watch stream learns its replay is done. false (the default): it reads SpiceDB's head revision
    /// (read-only) and waits until the stream is past it. true: it TOUCHES a marker relationship
    /// (`<resource_type>:__rebac_watch_marker`) and waits for its revision; for a datastore whose revisions the daemon
    /// cannot compare. Needs a write-capable token and a direct relation that accepts the subject type.
    pub watch_marker: bool,
    /// Run Watch, the closure check and the sweep only in the daemon holding the leader lock (`crate::leader`), so
    /// several daemons can share a database. Off, every daemon runs them (one daemon per database, as before 0.3).
    pub leader_election: bool,
    /// How often a daemon that is not the leader tries the lock.
    pub leader_retry_ms: u64,
    /// How often the live schema is re-read to re-derive the closure (besides Watch's schema notices).
    pub closure_check_ms: u64,
    /// Each index's own settings, `[index.<name>]`, read by the index this daemon carries by that name. A table for an
    /// index it does not carry is refused at start.
    pub index: std::collections::BTreeMap<String, toml::Table>,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            database_url_env: "DATABASE_URL".into(),
            spicedb_endpoint: "http://127.0.0.1:50051".into(),
            spicedb_token_env: "SPICEDB_TOKEN".into(),
            spicedb_ca_file: None,
            spicedb_insecure: false,
            consistency: Consistency::AtLeastAsFresh,
            mode: Mode::Live,
            listen: "127.0.0.1:7341".into(),
            lookup_token_env: None,
            deadline_ms: 5_000,
            read_deadline_ms: 3_000,
            heartbeat_ms: 1_000,
            relay_batch: 200,
            relay_per_tenant: 50,
            relay_window: 5_000,
            relay_idle_ms: 200,
            relay_lock_timeout_ms: 15_000,
            relay_statement_timeout_ms: 60_000,
            refresh_concurrency: 4,
            refresh_lease_ms: 60_000,
            refresh_idle_ms: 250,
            wake_fallback_ms: 10 * 60_000,
            sweep_interval_ms: 24 * 60 * 60_000,
            sweep_settle_ms: 5 * 60_000,
            watch: true,
            watch_resume_max_age_ms: 60 * 60_000,
            watch_marker: false,
            leader_election: true,
            leader_retry_ms: 2_000,
            closure_check_ms: 10_000,
            index: std::collections::BTreeMap::new(),
        }
    }
}

impl Config {
    pub fn load(path: Option<&Path>) -> anyhow::Result<Self> {
        match path {
            None => Ok(Self::default()),
            Some(p) => Ok(toml::from_str(&std::fs::read_to_string(p)?)?),
        }
    }
    #[must_use]
    pub fn deadline(&self) -> Duration {
        Duration::from_millis(self.deadline_ms)
    }
    #[must_use]
    pub fn read_deadline(&self) -> Duration {
        Duration::from_millis(self.read_deadline_ms)
    }
    pub fn database_url(&self) -> anyhow::Result<String> {
        std::env::var(&self.database_url_env).map_err(|_| {
            anyhow::anyhow!(
                "set {} to the Postgres connection string",
                self.database_url_env
            )
        })
    }
    /// The bearer token `POST /lookup`, `GET /status` and `GET /metrics` require, when `lookup_token_env` names one.
    pub fn lookup_token(&self) -> anyhow::Result<Option<String>> {
        match &self.lookup_token_env {
            None => Ok(None),
            Some(name) => match std::env::var(name) {
                Ok(t) if !t.is_empty() => Ok(Some(t)),
                _ => Err(anyhow::anyhow!(
                    "lookup_token_env names {name}, which is unset or empty: set it to the bearer token callers send"
                )),
            },
        }
    }
    pub fn spicedb_token(&self) -> anyhow::Result<String> {
        std::env::var(&self.spicedb_token_env).map_err(|_| {
            anyhow::anyhow!(
                "set {} to the SpiceDB preshared key",
                self.spicedb_token_env
            )
        })
    }
}

#[cfg(test)]
mod tests {
    use super::Config;

    #[test]
    fn defaults_match_documented_daily_sweep() {
        assert_eq!(Config::default().sweep_interval_ms, 86_400_000);
    }
}
