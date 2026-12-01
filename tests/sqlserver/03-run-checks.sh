#!/usr/bin/env bash
# =============================================================================
# SQL Server validation harness for scripts/sqlserver/*.sql
# =============================================================================
# Creates the throwaway SkillTest database on a LOCAL instance, runs the four
# diagnostic scripts at compatibility level 100 and at the instance's native
# level, and asserts that every seeded problem is detected. Also verifies the
# documented claims (compat-level features, 4B methods, XACT_ABORT + client
# timeout, edition-dependent DDL, ONLINE/RESUMABLE gating).
#
# Usage:   tests/sqlserver/03-run-checks.sh [--keep-db] [--server <name>]
# Env:     SQLCMD=/path/to/sqlcmd (default: sqlcmd, then sqlcmd.exe for WSL)
#          SQLCMD_AUTH=authentication arguments (default: -E). For SQL
#          authentication use "-U <login>" and export SQLCMDPASSWORD.
# Auth:    Windows/integrated authentication (-E) by default, sqlcmd -C (trust
#          the local dev certificate — never use -C against a shared or
#          production server).
#
# To run against a disposable container instead of a local instance, use
# run-in-docker.sh, which starts SQL Server and then calls this script.
#
# Cleanup is guaranteed by a trap: skilltest_ logins are ALWAYS dropped, even
# when tests fail or the run is interrupted; the database is dropped too unless
# --keep-db is given. Only SkillTest is queried (CREATE/DROP DATABASE and the
# test logins necessarily run from the login's default context).
#
# Requires bash, grep, awk; python3 for the static read-only check.
# On native Windows without bash, use 03-run-checks.ps1.
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SERVER="localhost"
KEEP_DB=0
while [ $# -gt 0 ]; do
    case "$1" in
        --keep-db) KEEP_DB=1 ;;
        --server) SERVER="$2"; shift ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

if [ -z "${SQLCMD:-}" ]; then
    if command -v sqlcmd >/dev/null 2>&1; then SQLCMD=sqlcmd
    elif command -v sqlcmd.exe >/dev/null 2>&1; then SQLCMD=sqlcmd.exe
    else echo "sqlcmd not found (set SQLCMD=...)" >&2; exit 2; fi
fi

# sqlcmd.exe called from WSL needs Windows paths
winpath() {
    if [[ "$SQLCMD" == *.exe ]] && command -v wslpath >/dev/null 2>&1; then wslpath -w "$1"; else echo "$1"; fi
}

OUT="$HERE/output"
rm -rf "$OUT"; mkdir -p "$OUT"
FAILS=0
PASSES=0
INTERRUPTED=0
pass() { echo "  PASS  $*"; PASSES=$((PASSES + 1)); }
fail() { echo "  FAIL  $*"; FAILS=$((FAILS + 1)); }

# shellcheck disable=SC2086  # SQLCMD_AUTH is a list of arguments
sql()    { "$SQLCMD" -S "$SERVER" ${SQLCMD_AUTH:--E} -C "$@"; }                   # default context
# shellcheck disable=SC2086
sqldb()  { "$SQLCMD" -S "$SERVER" ${SQLCMD_AUTH:--E} -C -d SkillTest "$@"; }      # SkillTest only
scalar() { sqldb -W -h -1 -Q "SET NOCOUNT ON; $1" 2>&1 | tr -d '\r' | grep -v '^$' | head -1; }

cleanup() {
    echo "== Cleanup"
    sql -i "$(winpath "$HERE/98-drop-logins.sql")" 2>&1 | tr -d '\r' | sed 's/^/  /'
    if [ "$KEEP_DB" -eq 0 ]; then
        sql -i "$(winpath "$HERE/99-teardown.sql")" 2>&1 | tr -d '\r' | sed 's/^/  /'
    else
        echo "  --keep-db: SkillTest left in place (logins dropped)"
    fi
    local left
    left="$(sql -W -h -1 -Q "SET NOCOUNT ON; SELECT COUNT(*) FROM sys.server_principals WHERE name LIKE N'skilltest[_]%'" 2>&1 | tr -d '\r' | grep -v '^$' | head -1)"
    if [ "$left" = "0" ]; then echo "  skilltest_ logins remaining: 0"
    else echo "  WARNING: skilltest_ logins remaining: $left"; FAILS=$((FAILS + 1)); fi
    echo
    if [ "$INTERRUPTED" -eq 1 ]; then
        echo "== Result: INTERRUPTED after $PASSES passed, $FAILS failed — run incomplete"
        exit 130
    fi
    echo "== Result: $PASSES passed, $FAILS failed (outputs in tests/sqlserver/output/)"
    [ "$FAILS" -eq 0 ] && exit 0 || exit 1
}
trap cleanup EXIT
trap 'INTERRUPTED=1; exit 130' INT TERM

expect()     { if grep -qE "$2" "$1"; then pass "$3"; else fail "$3"; fi; }
expect_not() { if grep -qE "$2" "$1"; then fail "$3"; else pass "$3"; fi; }
no_errors()  {
    local n; n=$(grep -cE '^Msg [0-9]+, Level (1[1-9]|2[0-5])|Sqlcmd: Error' "$1")
    grep -q '^section|' "$1" || n=$((n + 1))   # a script that produced no result sets did not run
    if [ "$n" -eq 0 ]; then pass "$2: no SQL errors"; else fail "$2: $n SQL error(s)"; grep -E -A1 '^Msg ' "$1" | head -6 | sed 's/^/        /'; fi
}

# -----------------------------------------------------------------------------
echo "== Static read-only check (scripts/sqlserver)"
if command -v python3 >/dev/null 2>&1; then
    if python3 -I "$HERE/check_readonly.py" "$ROOT"/scripts/sqlserver/*.sql | sed 's/^/  /'; then
        pass "no INSERT/UPDATE/DELETE/DDL/EXEC (other than sp_executesql) in any script"
    else
        fail "read-only check"
    fi
else
    fail "python3 not available for the static read-only check"
fi

# -----------------------------------------------------------------------------
echo "== Setup"
EXISTS="$(sql -W -h -1 -Q "SET NOCOUNT ON; SELECT CASE WHEN DB_ID(N'SkillTest') IS NULL THEN 0 ELSE 1 END" 2>&1 | tr -d '\r' | grep -v '^$' | head -1)"
if [ "$EXISTS" = "1" ]; then
    echo "  SkillTest exists — tearing it down first (only if it carries the marker)"
    sql -b -i "$(winpath "$HERE/98-drop-logins.sql")" -i "$(winpath "$HERE/99-teardown.sql")" >"$OUT/pre-teardown.out" 2>&1 \
        || { echo "  refusing to continue: see $OUT/pre-teardown.out"; exit 1; }
fi
if sql -b -i "$(winpath "$HERE/01-setup.sql")" >"$OUT/setup.out" 2>&1; then pass "01-setup"; else fail "01-setup"; cat "$OUT/setup.out"; exit 1; fi

EE="$(scalar "SELECT CAST(SERVERPROPERTY('EngineEdition') AS int)")"
EDITION="$(scalar "SELECT CAST(SERVERPROPERTY('Edition') AS nvarchar(128))")"
VERSION="$(scalar "SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(32))")"
NATIVE="$(scalar "SELECT CAST(SERVERPROPERTY('ProductMajorVersion') AS int) * 10")"
echo "  Instance: $EDITION, version $VERSION, EngineEdition=$EE, native compatibility level=$NATIVE"

# -----------------------------------------------------------------------------
for LVL in 100 "$NATIVE"; do
    D="$OUT/compat-$LVL"; mkdir -p "$D"
    echo "== Compatibility level $LVL"
    sqldb -b -Q "ALTER DATABASE SkillTest SET COMPATIBILITY_LEVEL = $LVL" >/dev/null 2>&1 \
        || { fail "set compatibility level $LVL"; continue; }
    [ "$(scalar "SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID()")" = "$LVL" ] \
        && pass "compatibility level is $LVL" || fail "compatibility level is $LVL"

    sqldb -b -i "$(winpath "$HERE/02-workload.sql")" >"$D/workload.out" 2>&1 && pass "02-workload" || fail "02-workload"

    # performance-review right after the workload: the plan cache is volatile
    for S in performance-review health-check index-audit security-audit; do
        sqldb -W -s "|" -i "$(winpath "$ROOT/scripts/sqlserver/$S.sql")" 2>&1 | tr -d '\r' >"$D/$S.out"
        no_errors "$D/$S.out" "$S"
    done

    H="$D/health-check.out"; I="$D/index-audit.out"; P="$D/performance-review.out"; S="$D/security-audit.out"
    expect "$H" "^engine_info\|.*\|SkillTest\|"                         "health: engine_info for SkillTest"
    expect "$H" "^database_options\|SkillTest\|$LVL\|"                   "health: reports compatibility level $LVL"
    expect "$H" "^query_store_status\|READ_WRITE\|"                      "health: Query Store state"

    expect "$I" "^unused_indexes\|dbo\|Orders\|IX_Orders_Status_Unused\|" "index: unused index (P5)"
    expect "$I" "^duplicate_indexes\|dbo\|Orders\|IX_Orders_OrderDate\|IX_Orders_OrderDate_Dup\|" "index: duplicate index (P4)"
    expect "$I" "^fk_without_index\|dbo\|Orders\|FK_Orders_Customers\|CustomerID\|" "index: FK without index (P1)"
    expect_not "$I" "^fk_without_index\|dbo\|(OrderLines|CustomerStats)\|"  "index: indexed FKs not flagged (control)"
    expect "$I" "^fk_without_index\|dbo\|OrderNotes\|.*\(\[Order ID\]\)" "index: candidate DDL quotes column names"
    expect "$I" "^missing_index_suggestions\|dbo\|Orders\|\[CustomerID\]"  "index: missing-index DMV suggestion with NAIVE warning"

    if awk -F'|' '$1 ~ /^(qs_)?plan_warnings$/ && /Email = @Email/ && $5 == 1 {f=1} END {exit !f}' "$P"; then
        pass "perf: implicit conversion detected (P2)"
    else fail "perf: implicit conversion detected (P2)"; fi
    expect "$P" "^(qs_)?pagination_candidates\|.*usp_GetOrdersPage"        "perf: ROW_NUMBER pagination detected (P3)"
    expect "$P" "^scan_dominance\|dbo\|Orders\|"                          "perf: scan dominance on Orders"

    expect "$S" "^weak_sql_logins\|skilltest_blank\|.*BLANK PASSWORD"      "security: blank password (S5)"
    expect "$S" "^weak_sql_logins\|skilltest_samename\|.*PASSWORD = LOGIN NAME" "security: password = name (S4)"
    expect "$S" "^password_policy_disabled\|skilltest_samename\|.*CHECK_POLICY = OFF" "security: CHECK_POLICY off"
    expect "$S" "^database_trust_and_owner\|SkillTest\|1\|.*TRUSTWORTHY ON" "security: TRUSTWORTHY (S1)"
    expect "$S" "^public_guest_permissions\|guest\|DATABASE\|SkillTest\|CONNECT\|" "security: guest enabled (S3)"
    expect "$S" "^public_guest_permissions\|public\|OBJECT_OR_COLUMN\|dbo.Customers\|SELECT\|" "security: SELECT to public (S2)"
    expect "$S" "^surface_area\|xp_cmdshell\|"                             "security: xp_cmdshell reported"
    expect "$S" "^surface_area\|clr enabled\|"                             "security: CLR reported"
    expect "$S" "^privileged_server_roles\|sysadmin\|"                      "security: sysadmin members reported"

    # --- Edition gating: ONLINE / RESUMABLE ---------------------------------
    case "$EE" in
        3|5|8)
            expect "$H" "^engine_info\|.*\|available\|" "edition $EE: online index ops reported available"
            expect "$I" "^fk_without_index\|.*WITH \(ONLINE = ON\)" "edition $EE: candidate DDL uses ONLINE = ON" ;;
        *)
            expect "$H" "^engine_info\|.*NOT AVAILABLE" "edition $EE: online index ops reported NOT AVAILABLE"
            if cat "$D"/*.out | grep -qE "ONLINE = ON|RESUMABLE = ON"; then
                fail "edition $EE: no script output proposes ONLINE = ON / RESUMABLE = ON"
            else
                pass "edition $EE: no script output proposes ONLINE = ON / RESUMABLE = ON"
            fi
            expect "$I" "^fk_without_index\|.*offline build" "edition $EE: candidate DDL flagged as offline build" ;;
    esac

    # --- Documented snippets and claims ------------------------------------
    if sqldb -b -W -s "|" -i "$(winpath "$HERE/04-reference-snippets.sql")" 2>&1 | tr -d '\r' >"$D/snippets.out" \
       && grep -q "^snippets_result|ALL PASSED" "$D/snippets.out"; then
        pass "04-reference-snippets (compat claims, pagination, 4B, implicit conversion, upsert)"
    else
        fail "04-reference-snippets"; grep -E "^(T[0-9]|Msg)" "$D/snippets.out" | tail -4 | sed 's/^/        /'
    fi

    sqldb -t 2 -W -s "|" -i "$(winpath "$HERE/05-xact-abort-timeout.sql")" 2>&1 | tr -d '\r' >"$D/xact.out"
    expect "$D/xact.out" "^xact_abort_off\|1$" "client timeout leaves transaction open with XACT_ABORT OFF"
    expect "$D/xact.out" "^xact_abort_on\|0$"  "client timeout rolls back with XACT_ABORT ON"

    if sqldb -b -W -s "|" -i "$(winpath "$HERE/06-ddl-edition-probe.sql")" 2>&1 | tr -d '\r' >"$D/ddl.out"; then
        pass "06: ADD COLUMN NOT NULL DEFAULT matches edition $EE ($(grep '^ddl_add' "$D/ddl.out" | cut -d'|' -f5))"
    else fail "06-ddl-edition-probe"; tail -3 "$D/ddl.out" | sed 's/^/        /'; fi
done

# -----------------------------------------------------------------------------
echo "== Documentation gate"
expect "$ROOT/SKILL.md" 'ONLINE = ON` and `RESUMABLE = ON` may only be proposed when `engine_edition` is 3, 5 or 8' \
    "SKILL.md: ONLINE/RESUMABLE gated on engine_edition"
expect "$ROOT/SKILL.md" "there is no per-statement timeout on the server" "SKILL.md: timeout limitation stated"
