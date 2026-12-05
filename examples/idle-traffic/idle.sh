#!/usr/bin/env bash
# What an idle rebacd costs Postgres: transactions, rows written and WAL over a window in which nothing changes.
#   examples/idle-traffic/idle.sh <rebacd binary> <rebac.sql> [warm-up s] [window s]
# Needs the test stack (docker compose up -d --wait: Postgres on :55433, SpiceDB on :50061), psql and docker (for zed).
# Each run creates database idle_<pid>, writes the schema to SpiceDB, starts the daemon, writes 20 relationships, waits
# out the warm-up, and counts the window. WAL is the cluster's, so run nothing else against that Postgres meanwhile.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
bin=$1 sqlf=$2 warm=${3:-90} win=${4:-120}
base=${REBAC_IDLE_PG:-postgres://postgres:rebac@127.0.0.1:55433}
db=idle_$$
work=$(mktemp -d)
trap 'kill $pid 2>/dev/null || true; psql "$base/postgres" -qAt -c "drop database if exists $db with (force)" >/dev/null; rm -rf "$work"' EXIT
psql "$base/postgres" -qAt -c "create database $db" >/dev/null
psql -v ON_ERROR_STOP=1 -qAt "$base/$db" -f "$sqlf" >/dev/null 2>&1
docker run --rm --user "$(id -u)" --network host -v "$here:/schema:ro" authzed/zed:v0.30.2 schema write \
  --endpoint 127.0.0.1:50061 --insecure --token rebac-test-key /schema/schema.zed >/dev/null
printf 'spicedb_endpoint = "http://127.0.0.1:50061"\nlisten = "127.0.0.1:0"\n' > "$work/rebac.toml"
DATABASE_URL=$base/$db SPICEDB_TOKEN=rebac-test-key "$bin" --config "$work/rebac.toml" run --accept-schema \
  > "$work/rebacd.log" 2>&1 &
pid=$!
sleep 3
for i in $(seq 1 20); do
  psql "$base/$db" -qAt -c "set rebac.tenant = 'acme'" \
    -c "select rebac.write('touch', 'container:acme/doc$i', 'member', 'user:acme/p$i')" >/dev/null
done
sleep "$warm"
snap() {
  psql "$base/$db" -qAt -F' ' -c "select xact_commit + xact_rollback, tup_inserted + tup_updated + tup_deleted,
    pg_current_wal_insert_lsn() from pg_stat_database where datname = current_database()"
}
read -r x1 t1 l1 <<<"$(snap)"
sleep "$win"
read -r x2 t2 l2 <<<"$(snap)"
wal=$(psql "$base/$db" -qAt -c "select pg_wal_lsn_diff('$l2', '$l1')")
echo "over ${win} s idle: $((x2 - x1 - 1)) transactions, $((t2 - t1)) rows written, $wal bytes of WAL"
