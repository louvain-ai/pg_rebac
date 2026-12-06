# Idle traffic

What an idle `rebacd` costs Postgres. `idle.sh` starts the daemon on a fresh database, writes 20 relationships, lets
it settle, then counts transactions, rows written and WAL over a window in which nothing changes.

```sh
docker compose up -d --wait
cargo build --release -p rebacd
examples/idle-traffic/idle.sh target/release/rebacd sql/rebac.sql 90 120
```

Measured with the test stack (SpiceDB 1.56.2 in memory), over 120 idle seconds:

| | Transactions | Rows written | WAL |
|---|---|---|---|
| 0.3.1: polls every 200 and 250 ms, a heartbeat every second | 2,873 | 227 | 42.5 kB |
| This version: woken by NOTIFY, leases renewed every 20 s | 47 | 24 | 8.8 kB |

Twelve of the 47 are the two leases' renewals (the heartbeat and Watch currency, every 20 s). The daemon's log shows
the Watch stream reopening every 30 s, when SpiceDB ends the connection at its maximum age, and the rest are
attributed to those reopens (each ends the lease on currency, reads the stored position and renews the lease once
caught up); they were not counted one by one.
