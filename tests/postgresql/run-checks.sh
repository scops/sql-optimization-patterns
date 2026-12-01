#!/usr/bin/env bash
# =============================================================================
# PostgreSQL validation harness for scripts/postgresql/*.sql
# =============================================================================
# Starts a DISPOSABLE PostgreSQL container, seeds the `skilltest` database
# (01-setup.sql), runs a workload (02-workload.sql), then runs the four
# diagnostic scripts as a pg_monitor role inside read-only transactions and
# asserts that every seeded problem is reported.
#
# Usage:   tests/postgresql/run-checks.sh [--image postgres:17] [--keep]
# Requires bash, grep and docker. No PostgreSQL client is needed on the host:
# psql runs inside the container.
#
# The container is always removed on exit unless --keep is given.
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source-path=SCRIPTDIR source=../lib/harness.sh
. "$ROOT/tests/lib/harness.sh"

IMAGE="postgres:17"
while [ $# -gt 0 ]; do
    case "$1" in
        --image) IMAGE="$2"; shift ;;
        --keep) KEEP=1 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

require_docker
TAG="$(echo "$IMAGE" | tr -c 'A-Za-z0-9._-' '-' | sed 's/-*$//')"
OUT="$HERE/output/$TAG"
rm -rf "$OUT"; mkdir -p "$OUT"
trap 'harness_cleanup "tests/postgresql/output/$TAG/"' EXIT
trap 'INTERRUPTED=1; exit 130' INT TERM

ERR='(ERROR|FATAL|PANIC):'
# Superuser session (setup, workload) and read-only monitoring session (scripts)
psql_admin()   { docker exec -i "$CONTAINER" psql -X -q -U postgres -d skilltest "$@"; }
psql_monitor() {
    docker exec -i -e PGOPTIONS='-c default_transaction_read_only=on' "$CONTAINER" \
        psql -X -q -U skilltest_monitor -d skilltest -A -F '|' -P footer=off "$@"
}

# -----------------------------------------------------------------------------
echo "== Start $IMAGE"
CONTAINER="skilltest-pg-$$"
docker run -d --name "$CONTAINER" \
    -e POSTGRES_PASSWORD=skilltest-local-only -e POSTGRES_DB=skilltest \
    -v "$ROOT:/repo:ro" "$IMAGE" \
    -c shared_preload_libraries=pg_stat_statements >/dev/null \
    || { fail "docker run $IMAGE"; exit 1; }
# The entrypoint restarts the server after initialization; it only listens on
# TCP once it is really up, so probe over TCP.
READY=0
for _ in $(seq 1 60); do
    if docker exec "$CONTAINER" pg_isready -q -h 127.0.0.1 -U postgres -d skilltest 2>/dev/null; then READY=1; break; fi
    sleep 1
done
[ "$READY" -eq 1 ] && pass "server ready" || { fail "server ready"; docker logs "$CONTAINER" 2>&1 | tail -5; exit 1; }
VERSION="$(psql_admin -At -c 'SHOW server_version' | tr -d '\r')"
MAJOR="$(psql_admin -At -c "SELECT current_setting('server_version_num')::int / 10000" | tr -d '\r')"
echo "  PostgreSQL $VERSION (major $MAJOR)"

# -----------------------------------------------------------------------------
echo "== Setup"
if psql_admin -v ON_ERROR_STOP=1 -f /repo/tests/postgresql/01-setup.sql >"$OUT/setup.out" 2>&1; then pass "01-setup"
else fail "01-setup"; tail -5 "$OUT/setup.out"; exit 1; fi

# Fresh statistics everywhere, so that only the workload makes stale_demo stale.
# Run in its own session after the setup session has flushed its counters:
# otherwise the late flush re-adds the inserts on top of the ANALYZE reset.
sleep 2
psql_admin -c "VACUUM ANALYZE" >"$OUT/analyze.out" 2>&1 && pass "VACUUM ANALYZE" || fail "VACUUM ANALYZE"

# P4: a failed CREATE UNIQUE INDEX CONCURRENTLY leaves an INVALID index behind
psql_admin -c "CREATE UNIQUE INDEX CONCURRENTLY idx_events_kind_invalid ON events (kind)" >"$OUT/invalid-index.out" 2>&1
if [ "$(psql_admin -At -c "SELECT count(*) FROM pg_index WHERE NOT indisvalid AND indexrelid = 'idx_events_kind_invalid'::regclass" | tr -d '\r')" = "1" ]; then
    pass "seeded invalid index (P4)"
else fail "seeded invalid index (P4)"; fi

if psql_admin -v ON_ERROR_STOP=1 -f /repo/tests/postgresql/02-workload.sql >"$OUT/workload.out" 2>&1; then pass "02-workload"
else fail "02-workload"; tail -5 "$OUT/workload.out"; fi
sleep 3   # cumulative statistics are flushed asynchronously

# -----------------------------------------------------------------------------
echo "== Diagnostic scripts (pg_monitor role, read-only transactions)"
for S in health-check index-audit performance-review security-audit; do
    psql_monitor -f "/repo/scripts/postgresql/$S.sql" 2>&1 | tr -d '\r' >"$OUT/$S.out"
    no_errors "$OUT/$S.out" "$S" "$ERR"
done
# Some catalog views only show grants that involve the current role: run the
# security audit as a superuser too for those sections.
docker exec -i -e PGOPTIONS='-c default_transaction_read_only=on' "$CONTAINER" \
    psql -X -q -U postgres -d skilltest -A -F '|' -P footer=off \
    -f /repo/scripts/postgresql/security-audit.sql 2>&1 | tr -d '\r' >"$OUT/security-audit.superuser.out"
no_errors "$OUT/security-audit.superuser.out" "security-audit (superuser)" "$ERR"

H="$OUT/health-check.out"; I="$OUT/index-audit.out"; P="$OUT/performance-review.out"
S="$OUT/security-audit.out"; SS="$OUT/security-audit.superuser.out"

echo "== Assertions"
# A write attempted through the same session settings must be rejected
psql_monitor -c "CREATE TABLE skilltest_should_fail (id int)" >"$OUT/readonly-probe.out" 2>&1
expect "$OUT/readonly-probe.out" "read-only transaction|permission denied" "monitor session cannot write (control)"

expect "$H" "^engine_info\|PostgreSQL ${MAJOR}[. ].*\|skilltest\|skilltest_monitor\|" "health: engine_info"
expect "$H" "^database_size\|skilltest\|"                                   "health: database size"
expect "$H" "^connection_usage\|[0-9]+\|"                                   "health: connection usage"
expect "$H" "^table_sizes\|public\|orders\|"                                "health: table sizes"
expect "$H" "^bloat_candidates\|public\|bloat_demo\|10000\|5000\|50\.0\|"    "health: dead rows without vacuum (P7)"
expect "$H" "^vacuum_status\|public\|bloat_demo\|5000\|.*\|OVERDUE$"        "health: vacuum overdue (P7)"
expect "$H" "^stale_stats\|public\|stale_demo\|10000\|4000\|40\.0\|"        "health: stale statistics (P8)"
expect_not "$H" "^stale_stats\|public\|(orders|customers|products)\|"       "health: freshly analyzed tables not flagged (control)"
expect "$H" "^cache_overall\|[0-9]+\|[0-9]+\|[0-9.]+$"                      "health: cache hit ratio"
expect "$H" "^temp_files\|skilltest\|[1-9]"                                 "health: temp file spill"

expect "$I" "^index_overview\|public\|orders\|"                             "index: overview"
expect "$I" "^unused_indexes\|public\|orders\|idx_orders_status_unused\|"   "index: unused index (P1)"
expect_not "$I" "^unused_indexes\|public\|[a-z_]+\|[a-z_]+_pkey\|"          "index: primary keys not flagged as unused (control)"
expect "$I" "^duplicate_indexes\|orders\|idx_orders_date\|idx_orders_date_dup\|" "index: duplicate index (P2)"
expect "$I" "^overlapping_indexes\|orders\|idx_orders_customer\|idx_orders_customer_date\|" "index: overlapping index (P3)"
expect_not "$I" "^(duplicate|overlapping)_indexes\|products\|"              "index: unique lookup table not flagged (control)"
expect "$I" "^invalid_indexes\|public\|events\|idx_events_kind_invalid\|"   "index: invalid index (P4)"
expect "$I" "^rarely_used_indexes\|public\|customers\|idx_customers_email\|[^|]+\|3\|" "index: rarely used index (P5)"
expect "$I" "^missing_index_candidates\|public\|events\|(1[5-9]|[2-9][0-9])\|"               "index: seq-scan-only table (P6)"
expect_not "$I" "^missing_index_candidates\|public\|products\|"             "index: indexed table not flagged (control)"
expect "$I" "^write_heavy_tables\|public\|orders\|60000\|"                  "index: write-heavy tables"

expect "$P" "^query_stats_note\|pg_stat_statements is installed"            "perf: pg_stat_statements detected"
expect "$P" "^seq_scan_dominance\|public\|events\|(1[5-9]|[2-9][0-9])\|0\|100\.0\|"          "perf: sequential scan dominance (P6)"
expect_not "$P" "^seq_scan_dominance\|public\|products\|"                   "perf: indexed table not flagged (control)"
expect "$P" "^write_read_ratio\|public\|orders\|"                           "perf: write/read ratio"
expect "$P" "^config_review\|shared_buffers\|"                              "perf: configuration review"
expect "$P" "^checkpoint_activity\|[0-9]+\|[0-9]+\|"                        "perf: checkpoint activity"

expect "$S" "^role_overview\|skilltest_super\|t\|"                          "security: role overview"
expect "$S" "^role_memberships\|skilltest_reader\|skilltest_creator\|"      "security: role memberships"
expect "$S" "^superusers\|skilltest_super\|t\|"                             "security: extra superuser (S1)"
expect "$S" "^privilege_escalation_roles\|skilltest_creator\|t\|t\|t$"      "security: CREATEDB/CREATEROLE role (S2)"
expect_not "$S" "^privilege_escalation_roles\|skilltest_(reader|monitor)\|" "security: plain roles not flagged (control)"
expect "$S" "^cross_database_access\|skilltest_reader\|skilltest\|t$"       "security: cross-database access"
expect "$S" "^public_schema_privileges\|public\|"                           "security: public schema privileges"
expect "$S" "^default_privileges\|postgres\|public\|r\|.*=r/postgres"       "security: default privileges to PUBLIC (S7)"
expect "$S" "^public_accessible_tables\|public\|customers\|postgres\|\{SELECT\}$" "security: table readable by PUBLIC (S3)"
expect_not "$S" "^public_accessible_tables\|public\|orders\|"               "security: private table not flagged (control)"
expect "$SS" "^column_grants\|public\|customers\|email\|skilltest_reader\|SELECT$" "security: column-level grant (S6, superuser run)"
expect "$S" "^security_definer_functions\|public\|skilltest_definer\|postgres\|t\|" "security: SECURITY DEFINER owned by superuser (S4)"
expect "$S" "^current_connection_ssl\|f$"                                   "security: current connection encryption"
expect "$S" "^rls_no_policies\|public\|rls_demo$"                           "security: RLS without policies (S5)"
expect "$S" "^tables_without_rls\|public\|orders\|f\|f$"                    "security: tables without RLS listed"
expect_not "$S" "^tables_without_rls\|public\|rls_demo\|"                   "security: RLS table not listed as missing RLS (control)"
expect "$S" "^installed_extensions\|dblink\|.*REVIEW: enables cross-system access$" "security: risky extension (S8)"
expect "$S" "^installed_extensions\|pg_stat_statements\|.*\|ok$"            "security: benign extension marked ok (control)"
expect "$S" "^search_path_config\|search_path\|.*REVIEW"                    "security: search_path review"
