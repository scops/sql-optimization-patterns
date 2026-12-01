# Validation harnesses

One harness per engine. Each one seeds a throwaway database with known problems, runs the four diagnostic scripts of that engine, and asserts on their output. **Nothing here is part of the installable skill.**

| Engine | Entry point | Versions run in CI |
|--------|-------------|--------------------|
| PostgreSQL | `postgresql/run-checks.sh [--image postgres:17]` | 12, 13, 14, 15, 16, 17, 18 |
| MySQL | `mysql/run-checks.sh [--image mysql:8.4]` | 8.0, 8.4, 9 |
| MariaDB | `mariadb/run-checks.sh [--image mariadb:11.4]` | 10.5, 10.6, 10.11, 11.4, 11.8 |
| SQL Server | `sqlserver/run-in-docker.sh [--image ...] [--pid ...]` | 2017, 2019, 2022 (Developer and Standard), 2025 |

All of them need only `bash`, `grep` and Docker: the database client runs inside the container, which is removed on exit (pass `--keep` to inspect it). Outputs are written to `<engine>/output/` (git-ignored). The SQL Server harness can also run against a local instance; see [`sqlserver/README.md`](sqlserver/README.md).

## What every harness checks

1. **The scripts run without SQL errors** on each version, through an account that cannot write:
   - PostgreSQL: a `pg_monitor` member with `default_transaction_read_only = on`
   - MySQL / MariaDB: an account holding only `SELECT`, `PROCESS` and `REPLICATION CLIENT`
   - SQL Server: a static check that the scripts contain no DML, DDL or `EXEC` other than `sys.sp_executesql`

   A control statement confirms that the account really is rejected when it tries to write.
2. **Every seeded problem is reported**: unused, duplicate, overlapping and invalid indexes, tables read by full scans, dead rows and stale statistics, fragmentation, frequent JOIN patterns, weak or over-privileged accounts, objects exposed to everyone, definer-rights routines and views, connection encryption. The list of seeds is at the top of each `01-setup.sql`.
3. **Healthy objects are not reported** (negative controls): primary keys are not "unused", an index-only table is not a "full scan" table, private tables are not "public", and so on.

`lib/harness.sh` holds the helpers shared by the Docker-based runners.

## Not covered

- The SQL in `references/*.md` is only executed for SQL Server (`sqlserver/04-reference-snippets.sql`). The PostgreSQL, MySQL and MariaDB reference templates are not yet run by any harness.
- The agent-facing protocol in `SKILL.md` (risk levels, approval gates) is not tested here: these harnesses validate the scripts, not agent behavior. See `evals/` for that.
- Managed services (Amazon RDS / Aurora, Cloud SQL, Azure Database, Azure SQL), replicas, availability groups and clusters.
- Sections that need a live condition — blocking sessions, long-running queries, replication lag — are only checked for running without errors, not for detecting a seeded condition.
- MariaDB images older than 11.4 ship without TLS, so the encrypted-connection assertion runs on 11.4+ only.
