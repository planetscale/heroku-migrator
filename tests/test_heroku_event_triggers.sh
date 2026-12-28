#!/usr/bin/env bash
# Run the real schema copy on a private Postgres cluster. No Bucardo required.
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d /tmp/heroku-events.XXXXXXXX)"
cleanup() {
  if [ -f "$work/data/postmaster.pid" ]; then
    pg_ctl -D "$work/data" -m immediate -w stop >/dev/null
  fi
  rm -rf "$work"
}
trap cleanup EXIT
initdb -D "$work/data" -U postgres -A trust --no-locale >/dev/null
pg_ctl -D "$work/data" -l "$work/log" -o "-k $work -c listen_addresses=''" -w start >/dev/null
export PGHOST="$work" PGUSER=postgres PGDATABASE=postgres PGPORT=5432
unset PGSERVICE PGHOSTADDR PGOPTIONS
createdb src
createdb dst
psql -Xq -v ON_ERROR_STOP=1 src <<'SQL'
CREATE TABLE public.orders(id int PRIMARY KEY);
CREATE SCHEMA _heroku;
CREATE FUNCTION _heroku.guard() RETURNS event_trigger LANGUAGE plpgsql AS $$ BEGIN RETURN; END; $$;
CREATE EVENT TRIGGER "00_validate_before_start" ON ddl_command_start EXECUTE FUNCTION _heroku.guard();
ALTER EVENT TRIGGER "00_validate_before_start" DISABLE;
COMMENT ON EVENT TRIGGER "00_validate_before_start" IS 'Heroku
management';
CREATE EVENT TRIGGER "other provider name" ON ddl_command_start EXECUTE FUNCTION _heroku.guard();
CREATE FUNCTION public.guard() RETURNS event_trigger LANGUAGE plpgsql AS $$ BEGIN RETURN; END; $$;
CREATE EVENT TRIGGER "01_configure_extension_drop" ON ddl_command_start EXECUTE FUNCTION public.guard();
COMMENT ON EVENT TRIGGER "01_configure_extension_drop" IS 'keep me';
SQL

# Stop at the first Bucardo call after the schema has been restored.
printf '#!/bin/sh\nexit 42\n' > "$work/bucardo"
chmod +x "$work/bucardo"
copy_schema() {
  local rc=0
  PATH="$work:$PATH" DISABLE_INDEX_DEFERRAL=true sh "$project/scripts/mk-bucardo-repl.sh" \
    --primary postgresql:///src --replica "$1" >"$work/setup" 2>&1 || rc=$?
  if [ "$rc" -ne 42 ]; then cat "$work/setup"; exit 1; fi
}
copy_schema postgresql:///dst
test "$(psql -XAt src -c 'SELECT count(*) FROM pg_event_trigger')" = 3
test "$(psql -XAt dst -c "SELECT to_regclass('public.orders')")" = orders
test "$(psql -XAt dst -c "SELECT evtname, obj_description(oid, 'pg_event_trigger') FROM pg_event_trigger")" = '01_configure_extension_drop|keep me'
echo 'PASS: excluded only Heroku event triggers and preserved the app trigger, comment and table'

# With only provider triggers, a non-superuser should be able to restore the
# schema, transfer its objects and retire the temporary migration role.
psql -Xq -v ON_ERROR_STOP=1 src <<'SQL'
DROP EVENT TRIGGER "01_configure_extension_drop";
CREATE ROLE temp_migrator LOGIN;
CREATE ROLE app_owner;
CREATE DATABASE handoff OWNER temp_migrator;
SQL
copy_schema postgresql://temp_migrator@/handoff
psql -Xq -v ON_ERROR_STOP=1 handoff <<'SQL'
REASSIGN OWNED BY temp_migrator TO app_owner;
DROP ROLE temp_migrator;
SQL
test "$(psql -XAt handoff -c "SELECT tableowner FROM pg_tables WHERE schemaname='public' AND tablename='orders'")" = app_owner
echo 'PASS: transferred ownership and dropped the temporary migration role'
