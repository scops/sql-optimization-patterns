#!/usr/bin/env bash
# =============================================================================
# Run the SQL Server harness against a DISPOSABLE SQL Server container
# =============================================================================
# Starts SQL Server on Linux in Docker, then runs 03-run-checks.sh against it
# using the sqlcmd that ships inside the image (no client needed on the host).
#
# Usage:   tests/sqlserver/run-in-docker.sh [--image <image>] [--pid <edition>] [--keep]
#   --image  default mcr.microsoft.com/mssql/server:2022-latest
#   --pid    MSSQL_PID: Developer (default; EngineEdition 3, online index
#            operations available), Standard or Express (EngineEdition 2/4)
#
# By passing --image you accept the license terms of that SQL Server image
# (ACCEPT_EULA=Y is set for the container). Requires bash and docker; about
# 2 GB of memory must be available to the container.
#
# The container is always removed on exit unless --keep is given.
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

IMAGE="mcr.microsoft.com/mssql/server:2022-latest"
PID_EDITION="Developer"
KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --image) IMAGE="$2"; shift ;;
        --pid) PID_EDITION="$2"; shift ;;
        --keep) KEEP=1 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

command -v docker >/dev/null 2>&1 || { echo "docker not found" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker daemon not reachable" >&2; exit 2; }

CONTAINER="skilltest-mssql-$$"
SA_PW="Skilltest-Local-0nly!"
WRAPPER="$(mktemp)"
cleanup() {
    rm -f "$WRAPPER"
    if [ "$KEEP" -eq 1 ]; then echo "--keep: container $CONTAINER left running (remove with: docker rm -f $CONTAINER)"
    else docker rm -f -v "$CONTAINER" >/dev/null 2>&1 && echo "Removed container $CONTAINER"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

echo "== Start $IMAGE (MSSQL_PID=$PID_EDITION)"
# The repository is mounted at the same path so that the -i <file> arguments
# built by 03-run-checks.sh resolve inside the container.
docker run -d --name "$CONTAINER" \
    -e ACCEPT_EULA=Y -e MSSQL_PID="$PID_EDITION" -e MSSQL_SA_PASSWORD="$SA_PW" \
    -v "$ROOT:$ROOT:ro" "$IMAGE" >/dev/null || { echo "docker run failed" >&2; exit 1; }

TOOL=""
for T in /opt/mssql-tools18/bin/sqlcmd /opt/mssql-tools/bin/sqlcmd; do
    if docker exec "$CONTAINER" test -x "$T"; then TOOL="$T"; break; fi
done
[ -n "$TOOL" ] || { echo "sqlcmd not found inside $IMAGE" >&2; exit 1; }

# sqlcmd wrapper: the password travels in SQLCMDPASSWORD, never on a command line
cat >"$WRAPPER" <<WRAP
#!/usr/bin/env bash
exec docker exec -i -e SQLCMDPASSWORD='$SA_PW' '$CONTAINER' '$TOOL' "\$@"
WRAP
chmod +x "$WRAPPER"

READY=0
for _ in $(seq 1 90); do
    if "$WRAPPER" -S localhost -U sa -C -l 2 -Q "SELECT 1" >/dev/null 2>&1; then READY=1; break; fi
    sleep 2
done
[ "$READY" -eq 1 ] || { echo "SQL Server did not become ready" >&2; docker logs "$CONTAINER" 2>&1 | tail -10; exit 1; }
echo "  server ready"

SQLCMD="$WRAPPER" SQLCMD_AUTH="-U sa" "$HERE/03-run-checks.sh" --server localhost
