#!/usr/bin/env bash
# =============================================================================
# MariaDB validation harness for scripts/mariadb/*.sql
# =============================================================================
# Starts a DISPOSABLE MariaDB container, seeds the `skilltest` database
# (01-setup.sql), runs a workload (02-workload.sql), then runs the four
# diagnostic scripts as an account that only holds SELECT, PROCESS and
# REPLICATION CLIENT, and asserts that every seeded problem is reported.
#
# Usage:   tests/mariadb/run-checks.sh [--image mariadb:11.4] [--keep]
# Requires bash, grep and docker. No MariaDB client is needed on the host:
# the client runs inside the container.
#
# The server is started with --performance-schema=ON --userstat=1: both are OFF
# by default in MariaDB and several sections of the scripts are empty without
# them.
#
# The container is always removed on exit unless --keep is given.
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source-path=SCRIPTDIR source=../lib/harness.sh
. "$ROOT/tests/lib/harness.sh"

IMAGE="mariadb:11.4"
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
trap 'harness_cleanup "tests/mariadb/output/$TAG/"' EXIT
trap 'INTERRUPTED=1; exit 130' INT TERM

ROOT_PW="skilltest-local-only"
MON_PW="Skilltest-monitor-1"
ERR='^ERROR [0-9]+'
# Passwords travel in MYSQL_PWD so that they never appear on a command line.
sql_admin()   { docker exec -i -e MYSQL_PWD="$ROOT_PW" "$CONTAINER" mariadb -uroot skilltest "$@"; }
# --force: keep going after an error so that one failing section is reported
# without hiding the rest. Tabs become "|" to match the other harnesses.
# --skip-ssl: the 11.4+ client encrypts by default, even over the socket; the
# plain run must be unencrypted so that both outcomes of the TLS check are seen.
sql_monitor() { docker exec -i -e MYSQL_PWD="$MON_PW" "$CONTAINER" mariadb -uskilltest_monitor --skip-ssl skilltest --batch --force "$@" 2>&1 | tr -d '\r' | tr '\t' '|'; }

# -----------------------------------------------------------------------------
echo "== Start $IMAGE"
CONTAINER="skilltest-mariadb-$$"
docker run -d --name "$CONTAINER" \
    -e MARIADB_ROOT_PASSWORD="$ROOT_PW" -e MARIADB_DATABASE=skilltest "$IMAGE" \
    --performance-schema=ON --userstat=1 >/dev/null \
    || { fail "docker run $IMAGE"; exit 1; }
# The entrypoint runs a temporary server without networking during
# initialization, so probe over TCP to wait for the real one.
READY=0
for _ in $(seq 1 120); do
    if docker exec -e MYSQL_PWD="$ROOT_PW" "$CONTAINER" mariadb -uroot -h127.0.0.1 -e "SELECT 1" >/dev/null 2>&1; then READY=1; break; fi
    sleep 1
done
[ "$READY" -eq 1 ] && pass "server ready" || { fail "server ready"; docker logs "$CONTAINER" 2>&1 | tail -5; exit 1; }
VERSION="$(sql_admin -N -e 'SELECT VERSION()' | tr -d '\r')"
echo "  MariaDB $VERSION"

# -----------------------------------------------------------------------------
echo "== Setup"
if sql_admin <"$HERE/01-setup.sql" >"$OUT/setup.out" 2>&1; then pass "01-setup"
else fail "01-setup"; tail -5 "$OUT/setup.out"; exit 1; fi

{
    cat "$HERE/02-workload.sql"
    # P6: the same JOIN shape with different literals = one digest, 60 executions
    for i in $(seq 1 60); do
        echo "SELECT o.order_id, c.email FROM orders o JOIN customers c ON c.customer_id = o.customer_id WHERE o.order_id = $i;"
    done
} | sql_admin >"$OUT/workload.out" 2>&1 && pass "02-workload" || { fail "02-workload"; tail -5 "$OUT/workload.out"; }

# P7: freed pages only show up as data_free once the purge thread has removed
# the deleted rows; refresh the cached table statistics after that.
sleep 5
sql_admin -e "ANALYZE TABLE frag_demo" >/dev/null 2>&1

# -----------------------------------------------------------------------------
echo "== Diagnostic scripts (SELECT + PROCESS account)"
for S in health-check index-audit performance-review security-audit; do
    sql_monitor <"$ROOT/scripts/mariadb/$S.sql" >"$OUT/$S.out"
    no_errors "$OUT/$S.out" "$S" "$ERR"
done
# The same audit over an encrypted TCP connection, for the TLS sections. Only
# images that ship with TLS enabled (11.4+) can be tested this way.
HAVE_SSL="$(sql_admin -N -e 'SELECT @@have_ssl' | tr -d '\r')"
if [ "$HAVE_SSL" = "YES" ]; then
    docker exec -i -e MYSQL_PWD="$MON_PW" "$CONTAINER" mariadb -uskilltest_monitor -h127.0.0.1 --ssl \
        skilltest --batch --force <"$ROOT/scripts/mariadb/security-audit.sql" 2>&1 | tr -d '\r' | tr '\t' '|' >"$OUT/security-audit.tls.out"
    no_errors "$OUT/security-audit.tls.out" "security-audit (TLS connection)" "$ERR"
else
    echo "  TLS is not enabled in this image (have_ssl=$HAVE_SSL): TLS connection checks skipped"
fi

H="$OUT/health-check.out"; I="$OUT/index-audit.out"; P="$OUT/performance-review.out"
S="$OUT/security-audit.out"; ST="$OUT/security-audit.tls.out"

echo "== Assertions"
sql_monitor -e "CREATE TABLE skilltest_should_fail (id int)" >"$OUT/readonly-probe.out"
expect "$OUT/readonly-probe.out" "ERROR 1142" "monitor account cannot write (control)"

expect "$H" "^engine_info\|$VERSION\|.*\|skilltest\|skilltest_monitor@%\|" "health: engine_info"
expect "$H" "^database_size\|skilltest\|"                                 "health: database size"
expect "$H" "^connection_status\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9.]+\|"       "health: connection status"
expect "$H" "^table_sizes\|orders\|InnoDB\|"                              "health: table sizes"
expect "$H" "^fragmented_tables\|frag_demo\|InnoDB\|"                     "health: fragmented table (P7)"
expect_not "$H" "^fragmented_tables\|(orders|customers|products)\|"       "health: compact tables not flagged (control)"
expect "$H" "^engine_distribution\|InnoDB\|"                              "health: engine distribution"
expect "$H" "^buffer_pool\|[0-9]+\|[0-9]+\|[0-9.]+\|"                     "health: buffer pool"
expect "$H" "^temp_table_activity\|[0-9]+\|[0-9]+\|"                      "health: temp table activity"
expect "$H" "^handler_stats\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+$"             "health: handler stats"
expect "$H" "^table_maintenance\|orders\|InnoDB\|"                        "health: table maintenance"
expect "$H" "^replication_status_note\|"                                  "health: replication note"

expect "$I" "^index_overview\|orders\|InnoDB\|"                           "index: overview"
expect "$I" "^unused_indexes\|orders\|idx_orders_status_unused\|0\|"      "index: unused index (P1)"
expect_not "$I" "^unused_indexes\|[a-z_]+\|PRIMARY\|"                     "index: primary keys not flagged as unused (control)"
expect_not "$I" "^unused_indexes\|orders\|idx_orders_customer_date\|"     "index: index used by the workload not flagged (control)"
expect "$I" "^duplicate_indexes\|orders\|idx_orders_date\|idx_orders_date_dup\|order_date$" "index: duplicate index (P2)"
expect "$I" "^redundant_indexes\|orders\|idx_orders_customer\|customer_id\|idx_orders_customer_date\|customer_id,order_date$" "index: redundant index (P3)"
expect_not "$I" "^(duplicate|redundant)_indexes\|products\|"              "index: unique lookup table not flagged (control)"
expect "$I" "^low_cardinality_indexes\|orders\|idx_orders_status_unused\|status\|1\|" "index: low-cardinality index (P4)"
expect "$I" "^full_scan_tables\|events\|[0-9]+\|[0-9]+$"                                 "index: full-scan table (P5)"
expect "$I" "^full_scan_queries\|SELECT COUNT \( \* \) FROM [^|]*payload_size. > \? ?\|10\|10\|" "index: full-scan query (P5)"
expect "$I" "^write_heavy_tables\|orders\|"                               "index: write-heavy tables"
expect "$I" "^index_sizes\|orders\|idx_orders_date\|order_date\|"         "index: index sizes"

expect "$P" "^top_by_total_time\|[0-9a-f]+\|"                             "perf: top queries by total time"
expect "$P" "^top_by_mean_time\|"                                         "perf: top queries by mean time"
expect "$P" "^top_by_calls\|SELECT [^|]*order_id[^|]* JOIN .customers.[^|]*\|60\|" "perf: top queries by calls"
expect "$P" "^full_scan_queries\|SELECT COUNT \( \* \) FROM [^|]*payload_size. > \? ?\|10\|10\|" "perf: full-scan query (P5)"
# The scripts' own statements must not come back as findings
if cat "$I" "$P" | grep -E '^(top_by_total_time|top_by_mean_time|top_by_calls|full_scan_queries|disk_temp_queries|view_candidates)\|' \
        | grep -qE 'AS `section`|performance_schema|information_schema'; then
    fail "digest sections exclude the audit's own statements (control)"
else
    pass "digest sections exclude the audit's own statements (control)"
fi
expect "$P" "^table_io\|orders\|"                                         "perf: table I/O"
expect "$P" "^slow_query_config\|"                                        "perf: slow query log status"
expect "$P" "^config_review\|INNODB_BUFFER_POOL_SIZE\|[0-9]+\|Recommend"                   "perf: configuration review"
expect "$P" "^innodb_row_ops\|([0-9]+\|){4}$|^innodb_row_ops\|(NULL\|){4}Innodb_rows_\* counters do not exist" "perf: InnoDB row operations (value or explicit note)"
expect "$P" "^innodb_log_waits\|[0-9]+\|[0-9]+\|"                         "perf: InnoDB log waits"
expect "$P" "^view_candidates\|SELECT [^|]*order_id[^|]* JOIN .customers.[^|]*\|60\|" "perf: frequent JOIN pattern (P6)"

expect "$S" "^user_overview\|skilltest_admin\|%\|N\|"                  "security: user overview"
expect "$S" "^superuser_accounts\|'skilltest_admin'@'%'\|SUPER\|YES$"     "security: global ALL PRIVILEGES (S2)"
expect_not "$S" "^superuser_accounts\|'skilltest_(reader|monitor)'"       "security: plain accounts not flagged as superuser (control)"
expect "$S" "^cross_database_access\|'skilltest_owner'@'localhost'\|skilltest\|" "security: cross-database access"
expect "$S" "^wildcard_database_grants\|skilltest_wild\|localhost\|skill%$" "security: wildcard database grant (S3)"
expect "$S" "^no_password_accounts\|skilltest_nopass\|%\|.*\|NO PASSWORD SET$" "security: account without password (S1)"
expect_not "$S" "^no_password_accounts\|skilltest_(admin|reader)\|"       "security: accounts with a password not flagged (control)"
expect "$S" "^expired_passwords\|skilltest_expired\|localhost\|Y$"       "security: expired password (S6)"
expect "$S" "^permissive_host_access\|skilltest_nopass\|%\|OPEN TO ALL HOSTS" "security: open host pattern (S1)"
expect "$S" "^permissive_host_access\|skilltest_reader\|localhost\|ok: local only$" "security: local-only account marked ok (control)"
expect "$S" "^grant_option_accounts\|'skilltest_owner'@'localhost'\|skilltest\|[A-Z ]+\|YES$" "security: schema grant WITH GRANT OPTION (S4)"
expect "$S" "^grant_option_global\|'skilltest_admin'@'%'\|"               "security: global GRANT OPTION (S2)"
expect "$S" "^dangerous_global_privileges\|'skilltest_admin'@'%'\|FILE\|" "security: dangerous global privilege (S2)"
expect "$S" "^dangerous_global_privileges\|'skilltest_monitor'@'%'\|PROCESS\|" "security: PROCESS on the monitor account reported"
expect "$S" "^security_definer_routines\|skilltest\|skilltest_definer_proc\|PROCEDURE\|root@localhost\|DEFINER\|REVIEW" "security: DEFINER routine (S7)"
expect_not "$S" "^security_definer_routines\|skilltest\|skilltest_invoker_proc\|" "security: INVOKER routine not flagged (control)"
expect "$S" "^security_definer_views\|skilltest\|v_definer\|root@localhost\|DEFINER\|REVIEW" "security: DEFINER view (S7)"
expect_not "$S" "^security_definer_views\|skilltest\|v_invoker\|"         "security: INVOKER view not flagged (control)"
expect "$S" "^current_connection_ssl\|\|UNENCRYPTED$"                   "security: plain connection reported unencrypted"
[ "$HAVE_SSL" = "YES" ] && expect "$ST" "^current_connection_ssl\|[A-Z0-9_-]+\|encrypted$"           "security: TLS connection reported encrypted"
expect "$S" "^ssl_config\|"                                               "security: TLS configuration"
expect "$S" "^ssl_required_users\|skilltest_tls\|localhost\|ANY\|any SSL$" "security: account requiring TLS (S8)"
expect "$S" "^ssl_required_users\|skilltest_nopass\|%\|\|NO SSL REQUIRED$" "security: account without TLS requirement"
expect "$S" "^table_exposure\|customers\|'skilltest_reader'@'localhost'\|SELECT$" "security: table-level grant (S5)"
expect "$S" "^schema_level_grants\|'skilltest_owner'@'localhost'\|"       "security: schema-level grants (S4)"
