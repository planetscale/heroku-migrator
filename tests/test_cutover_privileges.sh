#!/usr/bin/env bash
# Exercise the actual cutover SQL on a disposable, socket-only Postgres.
# Usage: PATH=/path/to/postgres/bin:$PATH bash tests/test_cutover_privileges.sh
set -euo pipefail
server="$(cd "$(dirname "$0")/.." && pwd)/status-server/server.rb"
work="$(mktemp -d /tmp/cutover.XXXXXXXX)"
cleanup() {
  if [ -f "$work/data/postmaster.pid" ]; then
    pg_ctl -D "$work/data" -m immediate -w stop >/dev/null
  fi
  rm -rf "$work"
}
trap cleanup EXIT

initdb -D "$work/data" -U postgres -A trust --no-locale >/dev/null
pg_ctl -D "$work/data" -l "$work/server.log" -o "-k $work -c listen_addresses=''" -w start >/dev/null
export PGHOST="$work" PGUSER=postgres PGDATABASE=postgres PGPORT=5432
unset PGSERVICE PGHOSTADDR PGOPTIONS
sql() { psql -XAt -v ON_ERROR_STOP=1 -c "$1"; }
change() {
  ruby -ropen3 - "$server" "$1" <<'RUBY'
HEROKU_URL = "postgresql://migrator@/postgres"
eval(File.read(ARGV[0])[/^MIGRATED_SCHEMA_SCOPE_SQL = .*?^end$/m])
ok, output = change_write_privileges(restore: ARGV[1] == "restore")
abort output unless ok
RUBY
}

sql 'CREATE ROLE migrator LOGIN'
if change block; then echo 'Unexpected success with no tables'; exit 1; fi
sql 'CREATE SCHEMA analytics AUTHORIZATION migrator;
     SET ROLE migrator;
     CREATE TABLE analytics.events (id int PRIMARY KEY);
     CREATE TABLE analytics."Latest Orders" (id int PRIMARY KEY);
     CREATE TABLE analytics.logs (id int PRIMARY KEY) PARTITION BY RANGE (id);
     CREATE TABLE analytics.logs_default PARTITION OF analytics.logs DEFAULT;
     CREATE VIEW analytics.report AS SELECT * FROM analytics.events;
     GRANT UPDATE (id) ON analytics.logs_default TO PUBLIC;'

# The last table is writable via PUBLIC. Earlier changes must roll back.
if change block; then echo 'Unexpected success with an inherited grant'; exit 1; fi
test "$(sql "SELECT has_table_privilege('migrator','analytics.events','INSERT')")" = t
sql 'REVOKE UPDATE (id) ON analytics.logs_default FROM PUBLIC'
change block
test "$(sql "SELECT has_table_privilege('migrator','analytics.report','INSERT')")" = t
for table in events '"Latest Orders"' logs logs_default; do
  test "$(sql "SELECT has_table_privilege('migrator','analytics.$table','INSERT,UPDATE,DELETE')")" = f
done
change restore
sql 'SET ROLE migrator; INSERT INTO analytics.logs VALUES (1); UPDATE analytics.logs SET id=2; DELETE FROM analytics.logs;'
echo 'PASS: empty scope, rollback, quoted names, partitions, views, revoke and restore'
