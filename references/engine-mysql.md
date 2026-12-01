# MySQL — Engine Guide

Read this before running anything against MySQL. It holds the rules of the protocol in `SKILL.md` that are specific to this engine.

Covers MySQL 8.0+. **MariaDB is a different engine for this skill** — use `engine-mariadb.md` and `scripts/mariadb/` there; several statements and metadata tables below do not exist on MariaDB.

## Scripts

`scripts/mysql/{health-check,index-audit,security-audit,performance-review}.sql`:

```
mysql -h <host> -u <monitoring_user> -p <db> < scripts/mysql/index-audit.sql
```

- An account with `SELECT`, `PROCESS` and `REPLICATION CLIENT` is enough.
- Usage, digest and full-scan sections read `performance_schema` (enabled by default). Its counters restart with the server: check the uptime before treating an index as unused.
- Add `--force` so that one failing section does not hide the rest.

## Phase 0: Environment Check

```sql
SELECT VERSION(), DATABASE(), CURRENT_USER();
SHOW REPLICA STATUS;      -- non-empty = replica (SHOW SLAVE STATUS before 8.0.22)
SELECT @@read_only, @@super_read_only;
SHOW GRANTS;              -- can this account run DDL or DML here?
```

If connected to production with an account that can execute DDL, flag it as a security concern and refuse L2+ operations regardless of user approval.

## Getting a Plan Safely

`EXPLAIN` alone never executes. `EXPLAIN ANALYZE` (8.0.18+) **executes the statement**, so it is for SELECT only. MySQL has no transaction-based guard for it: to inspect a DML plan use plain `EXPLAIN`, or test the DML on staging.

Timeout guard (always in production and staging):

```sql
SET SESSION max_execution_time = 3000;   -- milliseconds; applies to SELECT only
EXPLAIN ANALYZE <SELECT query>;
```

## DDL Locking (InnoDB)

| Operation | Online DDL? (8.0+) | Blocks Writes? | Notes |
|-----------|-------------------|----------------|-------|
| ADD INDEX | Yes (ALGORITHM=INPLACE) | Brief lock at start/end | Monitor with `SHOW PROCESSLIST` |
| DROP INDEX | Yes | Brief lock | — |
| ADD COLUMN | Depends on position and type | Check version docs | ALGORITHM=INSTANT for trailing nullable columns (8.0.12+) |
| MODIFY COLUMN type | Usually requires rebuild | Yes during rebuild | Test on staging first |

## Pre-DDL Checks

- Check `SHOW PROCESSLIST` for long-running transactions before DDL: online DDL still needs a brief exclusive metadata lock at the start and at the end, and it queues behind any open transaction that touched the table.
- State the algorithm explicitly (`ALGORITHM=INPLACE, LOCK=NONE` or `ALGORITHM=INSTANT`) so that the statement fails instead of silently falling back to a table copy.
- On replicas the same DDL is replayed: assess replication lag for large tables.

## Testing an Index Removal

Before dropping an index, make it invisible: the optimizer stops using it, but it is still maintained, so putting it back is instant and needs no rebuild.

```sql
ALTER TABLE <table> ALTER INDEX <index> INVISIBLE;   -- rollback: ... ALTER INDEX <index> VISIBLE
```

It is still a change to how production queries run — treat it as L3 with approval — but it turns "we think this index is unused" into something observed over a full business cycle before the `DROP INDEX`.

## Freshness Gate

```sql
SELECT column_name, column_type, is_nullable FROM information_schema.columns
WHERE table_schema = DATABASE() AND table_name = '<table>' ORDER BY ordinal_position;

SHOW INDEX FROM <table>;
```

## Semantic Equivalence

`EXCEPT` exists from MySQL 8.0.31. Before that, use Method 1 (row counts) together with an anti-join in both directions on the key columns.

## Out of Scope

Changing `innodb_buffer_pool_size`, `max_connections` and similar settings is server configuration: surface the finding and leave the change to the infrastructure owner.
