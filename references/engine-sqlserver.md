# SQL Server — Engine Guide

Read this before running anything against SQL Server. It holds the rules of the protocol in `SKILL.md` that are specific to this engine: how to verify the environment, how to obtain a plan without side effects, how each action is classified, and what every DDL statement locks.

Covers SQL Server 2016+, Azure SQL Database and Azure SQL Managed Instance. It does not cover Azure Synapse, Microsoft Fabric or Azure SQL Edge.

**Contents:** Scripts · Phase 0 environment check · Getting a plan safely · Action classification · Reading plans · DDL locking · Pre-DDL checks · Freshness gate · Semantic equivalence · Out of scope

## Scripts

`scripts/sqlserver/{health-check,index-audit,security-audit,performance-review}.sql` — run them in the context of the target database:

```
sqlcmd -S <server> -d <db> -E -W -s"|" -i scripts/sqlserver/performance-review.sql
```

- `GO` is a client batch separator (sqlcmd, SSMS), not T-SQL. Through an MCP tool (`mssql-execute-sql`) or any driver, send each batch between `GO` lines as a separate call.
- A section that fails (permissions, version, Azure) does not abort the rest: each section is its own batch.
- They need `VIEW SERVER STATE` / `VIEW DATABASE STATE` for the DMV sections.
- `sqlcmd -C` trusts the server certificate without validating it — local development instances only.

## Phase 0: Environment Check

Run in the target database:

```sql
SELECT
    CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(32))  AS product_version,
    CAST(SERVERPROPERTY('Edition') AS nvarchar(128))        AS edition,
    CAST(SERVERPROPERTY('EngineEdition') AS int)            AS engine_edition,
    -- 2 = Standard (incl. Standard Developer), 3 = Enterprise (incl. Developer/
    -- Enterprise Developer), 4 = Express, 5 = Azure SQL Database, 8 = Managed Instance
    DB_NAME()                                               AS current_db,
    d.compatibility_level,
    CAST(DATABASEPROPERTYEX(DB_NAME(), 'Updateability') AS nvarchar(20)) AS updateability,
    -- READ_ONLY = read-only DB, readable AG secondary, log-shipping standby,
    -- Azure geo-secondary or read scale-out connection
    d.is_read_only,
    d.is_query_store_on,
    IS_SRVROLEMEMBER('sysadmin')                            AS is_sysadmin,
    HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'ALTER')       AS can_alter_database,
    HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'CREATE TABLE') AS can_create_table,
    HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'SHOWPLAN')    AS can_showplan
FROM sys.databases d
WHERE d.database_id = DB_ID();

-- Query Store state (OFF = only the volatile plan cache is available)
SELECT actual_state_desc, readonly_reason FROM sys.database_query_store_options;

-- Availability group role of this replica (empty = not in an AG; needs VIEW SERVER STATE)
SELECT is_primary_replica, synchronization_state_desc
FROM sys.dm_hadr_database_replica_states
WHERE database_id = DB_ID() AND is_local = 1;
```

Edition and compatibility level constrain every later proposal:
- **`ONLINE = ON` and `RESUMABLE = ON` may only be proposed when `engine_edition` is 3, 5 or 8.** On Standard (2, including Standard Developer) and Express (4), index creation and rebuilds are offline and block writes (see DDL Safety).
- Compatibility level < 110: no `STRING_AGG ... WITHIN GROUP`, no `TRY_CONVERT`; < 120: legacy cardinality estimator; < 130: no `STRING_SPLIT`/`OPENJSON`. Only propose rewrites that compile at the database's level.
- `engine_edition` other than 2, 3, 4, 5 or 8 (Synapse, Fabric, Edge): stop — this skill does not cover it.

If connected to production, verify the connection role cannot execute DDL (SQL Server: `can_alter_database`/`can_create_table` above, or membership in `db_owner`/`db_ddladmin`). If it can, flag this as a security concern and refuse L2+ operations regardless of user approval.

On SQL Server the "EXPLAIN ANALYZE" column of the environment table in `SKILL.md` means the actual plan (`SET STATISTICS XML ON`). In production prefer the plan already captured by Query Store or the plan cache over executing the query, because SQL Server has no server-side statement timeout.

## Getting a Plan Safely

- `SET SHOWPLAN_XML ON` (estimated plan) does not execute anything and is L0. It must be the only statement in its batch and stays active for the session, so a single-shot tool that opens a new connection per call cannot produce an estimated plan that way — retrieve the plan from Query Store or the plan cache instead (see `explain-cheatsheet.md`).
- `SET STATISTICS XML ON` (actual plan) **executes the statement**. It is the equivalent of EXPLAIN ANALYZE and the same rule applies: SELECT only.

**SQL Server: there is no per-statement timeout on the server.** State this explicitly in Phase 0. `SET LOCK_TIMEOUT` only bounds lock waits — a query that burns CPU or I/O without waiting on locks is not stopped by it. The real time limit is the **client** timeout, which must be set before running anything that executes:
```sql
-- Client timeout first: sqlcmd -t 3 | SSMS: Query > Query Options > Execution time-out
-- | driver: CommandTimeout / queryTimeout. Without it the guard below is incomplete.
SET XACT_ABORT ON;        -- a client cancel/timeout also rolls back any open transaction
SET LOCK_TIMEOUT 3000;    -- fail fast instead of queuing behind locks (ms)
SET STATISTICS IO, TIME ON;
SET STATISTICS XML ON;    -- actual plan: EXECUTES the query
<SELECT query>;
SET STATISTICS XML OFF;
SET STATISTICS IO, TIME OFF;
```
Resource Governor could cap CPU per request, but it is server configuration and out of scope.

**SQL Server actual plan for DML (staging/local only):** allowed only where the environment table permits DML (never production), only with explicit user approval, and always inside a transaction that is rolled back:
```sql
-- sqlcmd -t <seconds> (client timeout) is mandatory here too
SET XACT_ABORT ON;
SET LOCK_TIMEOUT 3000;
BEGIN TRAN;
SET STATISTICS XML ON;
<INSERT/UPDATE/DELETE>;
SET STATISTICS XML OFF;
ROLLBACK;
SELECT @@TRANCOUNT AS open_transactions;  -- must be 0
```
State before running it that ROLLBACK does **not** undo: IDENTITY values consumed, SEQUENCE values, trigger side effects outside the database (mail, linked servers, Service Broker, CLR, file I/O), transaction log growth, and locks held on the touched rows until the rollback completes (a long rollback can block others).

## Action Classification

SQL Server-specific actions map onto the risk levels of `SKILL.md`:

| Action | Level | Notes |
|--------|-------|-------|
| `SET SHOWPLAN_XML ON`, `sys.dm_*`, `sys.query_store_*` reads | L0 | Read-only |
| `SET STATISTICS XML/IO/TIME ON` on a SELECT | L0 with the Phase 0 timeout guard | Executes the query |
| Query hints in the query text (`OPTION (RECOMPILE)`, `OPTIMIZE FOR`) | L1 | Code change; see `fix-patterns.md` → Parameter Sniffing |
| `UPDATE STATISTICS` | L1, explicit acknowledgement | Triggers recompilation: every plan on the table may change, for better or worse. `WITH FULLSCAN` on a large table reads all of it — warn about the I/O load and schedule it |
| `CREATE INDEX`, `CREATE VIEW`, indexed view | L2 | See DDL Safety for edition-dependent locking |
| Query Store plan forcing (`sp_query_store_force_plan`) | L3 | Changes behavior for every execution; rollback: `sp_query_store_unforce_plan` |
| Plan guides | L3 | Invisible to application developers; document them |
| `ALTER INDEX ... REBUILD` / `REORGANIZE` | L3 | REORGANIZE is online but generates log (AG/log-shipping traffic) |
| `sp_rename` | L3 | Breaks every reference by name (modules, views, application code) without warning |
| Enabling/configuring Query Store, changing compatibility level, `ALTER DATABASE SCOPED CONFIGURATION` | Out of scope | Database configuration — recommend to the owner (see Boundaries) |
| `DBCC FREEPROCCACHE`, `DBCC DROPCLEANBUFFERS`, `ALTER DATABASE ... SET QUERY_STORE CLEAR` | Out of scope | Destroys diagnostic evidence and affects the whole instance/database |

## Reading Plans

The five signals of Phase 2A, in SQL Server terms: (1) Table Scan / Clustered Index Scan vs Index Seek; (2) Nested Loops / Hash Match / Merge Join; (3) `EstimateRows × EstimateExecutions` vs `ActualRows`; (4) Sort/Hash with `SpillToTempDb` warnings, `Worktable` in `STATISTICS IO`; (5) `Predicate` (residual, after the read) vs `Seek Predicates`.

When comparing before and after (Phase 4A), use logical reads from `SET STATISTICS IO`: they are more stable than elapsed time, which depends on cache state. Look for Scan → Seek and for Key Lookups removed.

For a statistics refresh, remember that `UPDATE STATISTICS` causes recompilation and that `WITH FULLSCAN` on a large table is heavy I/O.

## DDL Locking

S = shared, Sch-M = schema modification. Sch-M blocks everything, including reads, and queues behind any running reader.

| Operation | Lock | Blocks Writes? | Blocks Reads? | Safe Alternative / Notes |
|-----------|------|----------------|---------------|--------------------------|
| CREATE nonclustered INDEX (offline) | S on table | Yes | No | `WITH (ONLINE = ON)` — **only engine_edition 3/5/8**; add `WAIT_AT_LOW_PRIORITY` (2014+) to avoid a lock convoy; `RESUMABLE = ON` for create from 2019 |
| CREATE / REBUILD clustered index (offline) | Sch-M | Yes | Yes | `ONLINE = ON` on 3/5/8; on Standard/Express: maintenance window only |
| ALTER TABLE ADD column NULL | Sch-M, brief | Brief | Brief | Metadata-only |
| ALTER TABLE ADD column NOT NULL DEFAULT (constant) | Sch-M | Yes | Yes | Metadata-only on Enterprise/Azure (2012+). **On Standard it rewrites every row** while holding Sch-M. Non-deterministic defaults (`NEWID()`, `SYSDATETIME()`), LOB and some types always rewrite |
| ALTER TABLE ALTER COLUMN | Sch-M | Yes | Yes | Usually size-of-data. Metadata-only: widening `varchar(n)`/`nvarchar(n)` (not into `max`), NOT NULL → NULL. Blocked by dependent indexes/constraints/schemabound views. `WITH (ONLINE = ON)` (2016+) only on 3/5/8 |
| DROP INDEX | Sch-M, brief | Brief | Brief | Waits for running readers; dropping a clustered index rebuilds the table as a heap |
| ALTER INDEX REBUILD | S (nonclustered) / Sch-M (clustered) | Yes | Clustered: Yes | `ONLINE = ON` / `RESUMABLE = ON` (2017+) only on 3/5/8 |
| ALTER INDEX REORGANIZE | Short page locks | No | No | Online on every edition, interruptible without losing work; does not update statistics; generates log |
| sp_rename | Sch-M, brief | Brief | Brief | Does not update references in modules, views or application code — L3 |

## Pre-DDL Checks

An Sch-M request queues behind any reader and then blocks every new query on the table, so look before proposing a window:

  ```sql
  -- Sessions currently holding or waiting for locks on the target table
  SELECT l.request_session_id, l.request_mode, l.request_status, s.login_name, s.program_name
  FROM sys.dm_tran_locks l
  JOIN sys.dm_exec_sessions s ON s.session_id = l.request_session_id
  WHERE l.resource_database_id = DB_ID()
    AND l.resource_type = 'OBJECT'
    AND l.resource_associated_entity_id = OBJECT_ID(N'dbo.<table>');

  -- Running requests, blocking chains and open transactions in this database
  SELECT r.session_id, r.blocking_session_id, r.wait_type, r.total_elapsed_time / 1000 AS elapsed_sec,
         r.command, s.open_transaction_count
  FROM sys.dm_exec_requests r
  JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id
  WHERE r.database_id = DB_ID() AND r.session_id <> @@SPID;

  SELECT s.session_id, s.status, at.transaction_begin_time
  FROM sys.dm_tran_session_transactions st
  JOIN sys.dm_tran_active_transactions at ON at.transaction_id = st.transaction_id
  JOIN sys.dm_exec_sessions s ON s.session_id = st.session_id
  WHERE s.database_id = DB_ID();

  -- Log headroom (index builds are fully logged outside SIMPLE/BULK_LOGGED)
  SELECT used_log_space_in_percent FROM sys.dm_db_log_space_usage;
  ```

Also budget tempdb if using `SORT_IN_TEMPDB = ON`, and in availability groups check `log_send_queue_size`/`redo_queue_size` in `sys.dm_hadr_database_replica_states` — a large index build can push secondaries far behind.

**Interrupted online/resumable operations:** cancelling an `ONLINE` build rolls it back, which can take as long as the work done. A paused `RESUMABLE` operation keeps its space and blocks some DDL; check `sys.index_resumable_operations` (2017+) and either `RESUME` or `ABORT` it before retrying. Unlike PostgreSQL's `CONCURRENTLY`, these operations can run inside a transaction, but then hold their locks until COMMIT. In a rollback plan, note that rolling back a cancelled `ONLINE` build is not instantaneous.

**Backup evidence for the L3–L4 gate** (optional, L0). Reads `msdb` backup history; skip it with a note if the role cannot read `msdb`, and on Azure SQL Database, where backups are automatic and not listed there:

```sql
IF HAS_PERMS_BY_NAME('msdb.dbo.backupset', 'OBJECT', 'SELECT') = 1
    SELECT TOP (5) type AS backup_type,   -- D = full, I = differential, L = log
           backup_finish_date, is_copy_only, is_damaged, has_backup_checksums
    FROM msdb.dbo.backupset
    WHERE database_name = DB_NAME()
    ORDER BY backup_finish_date DESC;
ELSE
    SELECT 'msdb backup history not readable with this role — ask the user for backup evidence' AS note;
```

Backup history proves a backup was taken, not that it restores. A tested restore is still the user's confirmation to give.

## Freshness Gate

```sql
-- Structure, indexes, and last DDL time
SELECT c.name, TYPE_NAME(c.user_type_id) AS data_type, c.max_length, c.is_nullable, c.collation_name
FROM sys.columns c
WHERE c.object_id = OBJECT_ID(N'dbo.<table>')
ORDER BY c.column_id;

SELECT name, type_desc, is_disabled FROM sys.indexes
WHERE object_id = OBJECT_ID(N'dbo.<table>') AND index_id > 0;

-- Quick change detector: modify_date moves on any ALTER TABLE / index DDL
-- (not on statistics updates). Compare with the value recorded in Phase 1A.
SELECT modify_date FROM sys.objects WHERE object_id = OBJECT_ID(N'dbo.<table>');
```

## Semantic Equivalence

The `EXCEPT` form of Method 2 works as written (parenthesized). Two caveats:
- `EXCEPT` removes duplicates, so it cannot detect a row that appears a different number of times. Compare multisets instead when duplicates are possible:
  ```sql
  -- SQL Server multiset comparison: zero rows = identical, duplicates included
  (SELECT col1, col2, COUNT(*) AS n FROM (<original_query>) o GROUP BY col1, col2
   EXCEPT
   SELECT col1, col2, COUNT(*) FROM (<optimized_query>) p GROUP BY col1, col2)
  UNION ALL
  (SELECT col1, col2, COUNT(*) FROM (<optimized_query>) p GROUP BY col1, col2
   EXCEPT
   SELECT col1, col2, COUNT(*) FROM (<original_query>) o GROUP BY col1, col2);
  ```
- `EXCEPT` compares using the column collation: under a case-insensitive collation `'abc'` and `'ABC'` are equal, while a byte hash (Method 3) treats them as different. A mismatch between the two methods on text columns may be a collation effect — investigate before concluding.

**Method 3 — row hash:**

```sql
-- SQL Server 2017+, compatibility level >= 110 (STRING_AGG ... WITHIN GROUP):
-- convert every column with a fixed style and mark NULLs explicitly, because
-- concatenation would otherwise treat NULL and '' as the same value.
SELECT CONVERT(char(64), HASHBYTES('SHA2_256',
         STRING_AGG(CAST(row_hash AS varchar(max)), ',') WITHIN GROUP (ORDER BY row_hash)), 2) AS result_hash
FROM (SELECT CONVERT(char(64), HASHBYTES('SHA2_256',
             ISNULL(CONVERT(nvarchar(4000), col1), N'<NULL>') + N'|' +
             ISNULL(CONVERT(nvarchar(4000), col2, 126), N'<NULL>') + N'|' +   -- style 126 for dates
             ISNULL(CONVERT(nvarchar(4000), col3), N'<NULL>')), 2) AS row_hash
      FROM (<query>) q) t;

-- SQL Server 2016, or compatibility level < 110: FOR XML PATH instead of STRING_AGG
SELECT CONVERT(char(64), HASHBYTES('SHA2_256',
         (SELECT row_hash + ','
          FROM (SELECT CONVERT(char(64), HASHBYTES('SHA2_256',
                       ISNULL(CONVERT(nvarchar(4000), col1), N'<NULL>') + N'|' +
                       ISNULL(CONVERT(nvarchar(4000), col2, 126), N'<NULL>') + N'|' +
                       ISNULL(CONVERT(nvarchar(4000), col3), N'<NULL>')), 2) AS row_hash
                FROM (<query>) q) t
          ORDER BY row_hash
          FOR XML PATH(''), TYPE).value('.', 'varchar(max)')), 2) AS result_hash;
```

Run the same hash variant for both the original and optimized query and compare the two values (the two variants produce different hashes for the same data — never compare across variants). Note: `STRING_AGG` without `WITHIN GROUP` compiles at level 100, but its order is not guaranteed — never use it unordered for this check.

## Out of Scope

Report these to the owner instead of doing them: `max server memory`, `MAXDOP`, `cost threshold for parallelism`, tempdb layout and sizing, Resource Governor, trace flags, `ALTER DATABASE SCOPED CONFIGURATION`, compatibility level, and enabling or configuring Query Store. `DBCC FREEPROCCACHE`, `DBCC DROPCLEANBUFFERS` and `ALTER DATABASE ... SET QUERY_STORE CLEAR` destroy diagnostic evidence and affect the whole instance or database.
