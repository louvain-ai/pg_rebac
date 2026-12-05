//! Waking on change. The daemon's loops sleep until Postgres tells them there is work, rather than polling for it:
//! `rebac.sql` notifies `rebac_outbox` when a write commits, `rebac_refresh` when a refresh is queued, `rebac_sweep`
//! when a Watch gap forces the sweep, and `rebac_closure` when the closure is invalidated. One connection of its own
//! LISTENs to all four and wakes the loop each one names.
//!
//! A notification is delivered only to a session listening when it commits, so whenever the connection is (re)made
//! every loop is woken once: whatever committed while nobody listened is found by the pass that follows. Each loop
//! also keeps a timer for work that becomes due without a commit (a retry's backoff, a lease that runs out, the next
//! sweep), and `wake_fallback_ms` bounds any wait.
//!
//! Like the leader lock, LISTEN needs a real session: through a pooler in transaction mode it is lost between
//! transactions. Point `DATABASE_URL` at Postgres, or at a pooler in session mode.

use crate::Ctx;
use futures::StreamExt;
use std::{sync::Arc, time::Duration};
use tokio::sync::{mpsc, watch, Notify};
use tokio_postgres::AsyncMessage;

/// One waiter per loop. `Notify` keeps a single permit, so a wake that arrives while a loop is busy is not lost, and
/// many arrive as one.
#[derive(Default)]
pub struct Wake {
    pub relay: Notify,
    pub refresh: Notify,
    pub sweep: Notify,
}

impl Wake {
    /// Every loop at once: after (re)connecting, when notifications may have been missed.
    pub fn all(&self, closure: &Notify) {
        self.relay.notify_one();
        self.refresh.notify_one();
        self.sweep.notify_one();
        closure.notify_one();
    }
}

const LISTEN: &str =
    "listen rebac_outbox; listen rebac_refresh; listen rebac_sweep; listen rebac_closure";

/// Hold the LISTEN connection while the daemon runs, reconnecting with a backoff when it drops.
pub async fn listen_loop(ctx: Arc<Ctx>, mut stop: watch::Receiver<bool>) {
    let mut failures = 0u32;
    while !*stop.borrow() {
        match listen_once(&ctx, &mut stop, &mut failures).await {
            Ok(()) => break,
            Err(e) => {
                failures += 1;
                if failures == 1 {
                    tracing::warn!(error = %crate::logs::kind_of(&e), "LISTEN connection lost; reconnecting (loops fall back to their timers)");
                }
            }
        }
        // Anything that committed while nobody listened.
        ctx.wake.all(&ctx.closure_kick);
        let wait = Duration::from_millis(250 * 2u64.saturating_pow(failures.min(6)))
            .min(Duration::from_secs(10));
        tokio::select! { () = tokio::time::sleep(wait) => {}, _ = stop.changed() => {} }
    }
    tracing::debug!("listen_loop stopped");
}

/// One connection's life: LISTEN, wake everyone once, then forward each notification until the connection fails
/// (an error) or the daemon stops (Ok). Listening clears `failures`, so the next loss is logged again.
async fn listen_once(
    ctx: &Ctx,
    stop: &mut watch::Receiver<bool>,
    failures: &mut u32,
) -> anyhow::Result<()> {
    let (mut pg, tls) = crate::tls::configure(&ctx.config.database_url()?)?;
    // A dead network is noticed within about 25 s, not at the operating system's two hours.
    pg.application_name(crate::db::LISTEN_APPLICATION)
        .keepalives(true)
        .keepalives_idle(Duration::from_secs(10))
        .keepalives_interval(Duration::from_secs(5))
        .keepalives_retries(3);
    let (client, mut conn) = pg.connect(tls).await?;
    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let driver = tokio::spawn(async move {
        let mut messages = futures::stream::poll_fn(move |cx| conn.poll_message(cx));
        while let Some(message) = messages.next().await {
            match message {
                Ok(AsyncMessage::Notification(n)) => {
                    if tx.send(n.channel().to_owned()).is_err() {
                        break;
                    }
                }
                Ok(_) => {}
                Err(e) => return Err(e),
            }
        }
        Ok(())
    });
    client.batch_execute(LISTEN).await?;
    *failures = 0;
    ctx.wake.all(&ctx.closure_kick);
    loop {
        tokio::select! {
            channel = rx.recv() => {
                let Some(channel) = channel else {
                    driver.await??;
                    anyhow::bail!("the LISTEN connection closed");
                };
                wake_for(ctx, &channel);
            }
            _ = stop.changed() => {
                driver.abort();
                return Ok(());
            }
        }
    }
}

fn wake_for(ctx: &Ctx, channel: &str) {
    match channel {
        "rebac_outbox" => ctx.wake.relay.notify_one(),
        "rebac_refresh" => ctx.wake.refresh.notify_one(),
        "rebac_sweep" => ctx.wake.sweep.notify_one(),
        "rebac_closure" => ctx.closure_kick.notify_one(),
        _ => {}
    }
}

/// Sleep for `wait` (at most `wake_fallback_ms`), or until `notify` fires, or until the daemon stops.
pub async fn sleep_or_wake(
    ctx: &Ctx,
    notify: &Notify,
    wait: Option<Duration>,
    stop: &mut watch::Receiver<bool>,
) {
    let fallback = Duration::from_millis(ctx.config.wake_fallback_ms);
    let wait = wait.map_or(fallback, |w| w.min(fallback));
    tokio::select! {
        () = tokio::time::sleep(wait) => {},
        () = notify.notified() => {},
        _ = stop.changed() => {},
    }
}

/// How often a lease is renewed: a third of `max_staleness_ms`, so two renewals can be missed before it runs out, and
/// never more often than `heartbeat_ms`. With liveness off (0), once a minute, for `rebac.status()`.
#[must_use]
pub fn renew_every(lease_ms: u64, heartbeat_ms: u64) -> Duration {
    let every = if lease_ms == 0 { 60_000 } else { lease_ms / 3 };
    Duration::from_millis(every.max(heartbeat_ms).max(100))
}

#[cfg(test)]
mod tests {
    use super::renew_every;
    use std::time::Duration;

    #[test]
    fn a_lease_is_renewed_at_a_third_of_its_length() {
        assert_eq!(renew_every(60_000, 1_000), Duration::from_secs(20));
        assert_eq!(
            renew_every(1_500, 1_000),
            Duration::from_secs(1),
            "never faster than heartbeat_ms"
        );
        assert_eq!(
            renew_every(0, 1_000),
            Duration::from_secs(60),
            "liveness off: once a minute"
        );
        assert_eq!(
            renew_every(30, 0),
            Duration::from_millis(100),
            "and never a busy loop"
        );
    }
}
