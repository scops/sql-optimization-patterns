# MariaDB — Engine Guide

Read this before running anything against MariaDB. It holds the rules of the protocol in `SKILL.md` that are specific to this engine.

Covers MariaDB 10.5+. **Do not reuse MySQL statements or the MySQL scripts here.** The two engines have diverged: the statements for actual plans and for timeouts are different, and several metadata tables exist in only one of them.

## Scripts

`scripts/mariadb/{health-check,index-audit,security-audit,performance-review}.sql`:

```
mariadb -h <host> -u <monitoring_user> -p <db> < scripts/mariadb/index-audit.sql
```

- An account with `SELECT`, `PROCESS` and `REPLICATION CLIENT` (or `BINLOG MONITOR`/`REPLICA MONITOR` on 10.5+) is enough.
- **`performance_schema` and `userstat` are both OFF by default.** Check `SELECT @@performance_schema, @@userstat;` first. While they are off, the sections on query digests, index usage and table statistics return no rows: report that as a coverage limit, never as "no problems found". Turning them on is server configuration (`performance_schema` needs a restart) — recommend it to the owner.
- `Innodb_rows_*` status counters do not exist from 10.11; `performance-review.sql` says so in its `note` column.

## Phase 0: Environment Check

```sql
SELECT VERSION(), DATABASE(), CURRENT_USER();
SHOW REPLICA STATUS;      -- non-empty = replica (10.5+; SHOW SLAVE STATUS on older versions)
SELECT @@read_only;
SHOW GRANTS;              -- can this account run DDL or DML here?
SELECT @@performance_schema, @@userstat;
```

If connected to production with an account that can execute DDL, flag it as a security concern and refuse L2+ operations regardless of user approval.

## Getting a Plan Safely

`EXPLAIN` alone never executes. MariaDB has no `EXPLAIN ANALYZE` — it is a syntax error. The actual plan comes from **`ANALYZE <statement>`** (or `ANALYZE FORMAT=JSON <statement>`), which **executes the statement**: `ANALYZE UPDATE ...` really updates the rows. Use it for SELECT only; for INSERT/UPDATE/DELETE use plain `EXPLAIN`, or test the DML on staging.

Timeout guard (always in production and staging). MariaDB uses `max_statement_time`, in **seconds**; MySQL's `max_execution_time` does not exist here:

```sql
SET STATEMENT max_statement_time = 3 FOR
ANALYZE FORMAT=JSON <SELECT query>;
```

## DDL Locking (InnoDB)

| Operation | Online? | Blocks Writes? | Notes |
|-----------|---------|----------------|-------|
| ADD INDEX | Yes (`ALGORITHM=INPLACE, LOCK=NONE`) | Brief lock at start/end | Monitor with `SHOW PROCESSLIST` |
| DROP INDEX | Yes | Brief lock | — |
| ADD COLUMN | `ALGORITHM=INSTANT` in most cases | Brief lock | Check the version documentation for the exceptions |
| MODIFY COLUMN type | Usually requires rebuild | Yes during rebuild | Test on staging first |

## Pre-DDL Checks

- Check `SHOW PROCESSLIST` for long-running transactions before DDL: online DDL still needs a brief exclusive metadata lock at the start and at the end, and it queues behind any open transaction that touched the table.
- State the algorithm explicitly (`ALGORITHM=INPLACE, LOCK=NONE` or `ALGORITHM=INSTANT`) so that the statement fails instead of silently falling back to a table copy.
- On replicas the same DDL is replayed: assess replication lag for large tables.

## Freshness Gate

```sql
SELECT column_name, column_type, is_nullable FROM information_schema.columns
WHERE table_schema = DATABASE() AND table_name = '<table>' ORDER BY ordinal_position;

SHOW INDEX FROM <table>;
```

## Semantic Equivalence

`EXCEPT` is available on every supported version, so Method 2 works as written. It removes duplicates; `EXCEPT ALL` (10.5+) compares multisets.

## Reference Templates

The MySQL sections of `discovery-queries.md` and `monitoring-queries.md` were written for MySQL. Treat them as a starting point on MariaDB and prefer `scripts/mariadb/`, which are tested against MariaDB: `performance_schema.data_lock_waits`, `performance_schema.global_status` and some `mysql.user` columns do not exist here.

## Out of Scope

Changing `innodb_buffer_pool_size`, `max_connections`, `performance_schema`, `userstat` and similar settings is server configuration: surface the finding and leave the change to the infrastructure owner.
