# PostgreSQL — Engine Guide

Read this before running anything against PostgreSQL. It holds the rules of the protocol in `SKILL.md` that are specific to this engine.

Covers PostgreSQL 12+.

## Scripts

`scripts/postgresql/{health-check,index-audit,security-audit,performance-review}.sql`:

```
psql -h <host> -U <monitoring_role> -d <db> -f scripts/postgresql/health-check.sql
```

- A member of `pg_monitor` is enough for most sections. Some catalog views only show grants that involve the current role, so the security audit is more complete as a superuser; a missing row there is a coverage limit, not a clean result.
- Query-level statistics need the `pg_stat_statements` extension; `performance-review.sql` says whether it is installed.
- To be certain nothing can write, run with `PGOPTIONS='-c default_transaction_read_only=on'`.

## Phase 0: Environment Check

```sql
SELECT version(), current_database(), current_user;
SELECT pg_is_in_recovery();                                  -- true = replica, false = primary
SELECT rolsuper, rolcreatedb, rolcreaterole FROM pg_roles WHERE rolname = current_user;
SELECT has_database_privilege(current_database(), 'CREATE'); -- can this role run DDL here?
```

If connected to production with a role that can execute DDL, flag it as a security concern and refuse L2+ operations regardless of user approval.

## Getting a Plan Safely

`EXPLAIN` alone never executes. `EXPLAIN ANALYZE` **executes the statement**, so it is for SELECT only; for INSERT/UPDATE/DELETE use plain `EXPLAIN`, or test the DML on staging.

Timeout guard (always in production and staging):

```sql
BEGIN;
SET LOCAL statement_timeout = '3s';
EXPLAIN (ANALYZE, BUFFERS) <SELECT query>;
ROLLBACK;
```

## DDL Locking

| Operation | Lock Level | Blocks Writes? | Blocks Reads? | Safe Alternative |
|-----------|-----------|----------------|---------------|-----------------|
| CREATE INDEX | ShareLock | Yes | No | CREATE INDEX CONCURRENTLY |
| CREATE INDEX CONCURRENTLY | ShareUpdateExclusiveLock | No | No | — (can fail, leaves invalid index) |
| ALTER TABLE ADD COLUMN (with default) | AccessExclusiveLock | Yes | Yes | PG 11+: no rewrite for non-volatile defaults |
| ALTER TABLE ALTER TYPE | AccessExclusiveLock | Yes | Yes | No safe shortcut — schedule maintenance window |
| DROP INDEX | AccessExclusiveLock | Yes | Yes | DROP INDEX CONCURRENTLY |
| REINDEX | ShareLock | Yes | No | REINDEX CONCURRENTLY (PG 12+) |
| VACUUM FULL | AccessExclusiveLock | Yes | Yes | Regular VACUUM (non-blocking) |

`VACUUM FULL` rewrites the table under an exclusive lock and is L4. Plain `VACUUM` and `ANALYZE <table>` change no data and take no blocking lock: they are L1 maintenance, but they cost I/O and plans may change after an `ANALYZE`, so on production they are for the DBA to run, not something to do in passing.

## Pre-DDL Checks

- Long-running transactions block any DDL that needs `AccessExclusiveLock`, and the waiting DDL then blocks everyone else. Check `pg_stat_activity` for old transactions first.
- **`CREATE INDEX CONCURRENTLY` can fail and leave an invalid index behind.** Check with `SELECT indexrelid::regclass, indisvalid FROM pg_index WHERE NOT indisvalid;` and drop invalid indexes before retrying.
- `CREATE INDEX CONCURRENTLY` and `DROP INDEX CONCURRENTLY` cannot run inside a transaction — a rollback must be a separate statement, and the rollback plan must say so.

## Freshness Gate

```sql
-- PostgreSQL: verify table structure hasn't changed
SELECT column_name, data_type FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = '<table>'
ORDER BY ordinal_position;

-- Compare index list to what you recorded in Phase 1A
SELECT indexname FROM pg_indexes WHERE tablename = '<table>';
```

## Semantic Equivalence

Method 2 (`EXCEPT` in both directions) works as written. `EXCEPT` removes duplicates; use `EXCEPT ALL` when the queries can return the same row more than once.

**Method 3 — row hash:**

```sql
SELECT md5(string_agg(row_hash, ',' ORDER BY row_hash))
FROM (SELECT md5(CAST(ROW(col1, col2, col3) AS TEXT)) AS row_hash FROM (<query>) q) t;
```

## Out of Scope

Changing `work_mem`, `shared_buffers`, `max_connections` and similar settings is server configuration: surface the finding and leave the change to the infrastructure owner.
