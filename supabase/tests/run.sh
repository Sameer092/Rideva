#!/usr/bin/env bash
# =============================================================================
# Applies every migration to a THROWAWAY Postgres database and runs the
# behaviour tests in behaviour.sql against it.
#
#   supabase/tests/run.sh                 # start a temporary local cluster
#   PGHOST=… PGUSER=… PGPASSWORD=… supabase/tests/run.sh   # use a running server (CI)
#
# It creates and drops the database named by TEST_DB (default rideva_test).
# Never point this at a real Supabase project.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MIGRATIONS="$HERE/../migrations"
TEST_DB="${TEST_DB:-rideva_test}"
TMP_CLUSTER=""

cleanup() {
  if [ -n "$TMP_CLUSTER" ]; then
    pg_ctl -D "$TMP_CLUSTER/data" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$TMP_CLUSTER"
  fi
}
trap cleanup EXIT

if [ -z "${PGHOST:-}" ]; then
  TMP_CLUSTER="$(mktemp -d "${TMPDIR:-/tmp}/rideva-pg.XXXXXX")"
  initdb -D "$TMP_CLUSTER/data" -U postgres --auth=trust >/dev/null
  export PGHOST="$TMP_CLUSTER" PGPORT="${PGPORT:-54329}" PGUSER=postgres
  pg_ctl -D "$TMP_CLUSTER/data" -o "-c listen_addresses='' -k $TMP_CLUSTER -p $PGPORT" -w start >/dev/null
fi

psql_q() { psql -X -q -v ON_ERROR_STOP=1 "$@"; }

psql_q -d postgres -c "drop database if exists $TEST_DB" -c "create database $TEST_DB"
export PGDATABASE="$TEST_DB"

psql_q -f "$HERE/00_platform_stubs.sql"

HAS_POSTGIS="$(psql -X -At -c "select count(*) from pg_available_extensions where name = 'postgis'")"
if [ "$HAS_POSTGIS" = "0" ]; then
  echo "note: PostGIS is not installed here, using the point-based shim"
  psql_q -f "$HERE/01_postgis_shim.sql"
fi

apply() {
  if [ "$HAS_POSTGIS" = "0" ]; then
    sed -E -e 's/geography\(Point, *4326\)/geography/g' \
           -e '/create extension if not exists "postgis"/d' "$1" | psql_q
  else
    psql_q -f "$1"
  fi
}

LAST=""
for f in "$MIGRATIONS"/*.sql; do
  echo "apply $(basename "$f")"
  apply "$f"
  LAST="$f"
done

# Every migration from 0013 on must be safe to run twice.
for f in "$MIGRATIONS"/*.sql; do
  n="$(basename "$f" | cut -c1-4)"
  if [ "$n" -ge 13 ]; then
    echo "re-apply $(basename "$f")"
    apply "$f"
  fi
done

psql_q -o /dev/null -f "$HERE/behaviour.sql"

FAILED="$(psql -X -At -c "select count(*) from t.results where not pass")"
TOTAL="$(psql -X -At -c "select count(*) from t.results")"
psql -X -At -F ' | ' -c "select case when pass then 'ok  ' else 'FAIL' end, expect, name, coalesce(detail, '') from t.results order by id"
echo
echo "$((TOTAL - FAILED)) of $TOTAL behaviour tests passed"
[ "$FAILED" = "0" ]
