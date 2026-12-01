---
name: sql-optimization-patterns
description: Safe SQL query diagnosis, EXPLAIN analysis, index and rewrite recommendations, and database health or security reviews for PostgreSQL, MySQL, MariaDB, and SQL Server. Use when Codex needs to investigate slow queries, interpret execution plans, review index design, run periodic performance checks, or propose low-risk optimization steps before any database change.
---

# SQL Optimization Protocol

Systematic, safe optimization of SQL queries on live systems. This is an operational protocol with a reference library. You already know SQL — this tells you how to operate without breaking things, and gives you ready-to-use templates so you don't generate common patterns from scratch.

This protocol is tool-agnostic. Execute discovery and diagnostic queries through whatever SQL interface is available (MCP database tools, CLI clients, application connections, ORMs). Adapt query syntax to your execution context but never skip the protocol steps.

### Integration with MCP Toolbox for Databases

Google's open-source [MCP Toolbox for Databases](https://googleapis.github.io/genai-toolbox/getting-started/introduction/) is an industry-standard MCP server that handles database connectivity, connection pooling, authentication, and exposes prebuilt tools for 50+ database engines. When available in the agent's environment, it serves as the **execution layer** for this skill.

**How they relate:** This skill is the decision-making protocol (what to do, when, and safely); the Toolbox is the execution interface (how to reach the database). The Toolbox provides atomic operations — `postgres-list-tables`, `postgres-list-query-stats`, `postgres-list-locks`, `mysql-get-query-plan`, `mssql-list-tables`, `mssql-execute-sql`, etc. — useful for quick Phase 0/1 lookups. This skill provides what the Toolbox does not: risk classification, safety gates, business context requirements, EXPLAIN interpretation, fix patterns, multi-query impact analysis, security auditing, rollback protocols, and structured delivery.

**When the Toolbox is available:**
- Use its prebuilt tools for quick atomic lookups during Phase 0 (engine detection) and Phase 1 (schema discovery).
- For comprehensive diagnostics (health checks, index audits, security audits, performance reviews), prefer this skill's `scripts/` — they produce multi-section structured output that Toolbox's atomic tools don't replicate.
- The Toolbox handles connection management and auth; this skill handles the intelligence layer on top.
- **SQL Server (`mssql` / `cloud-sql-mssql` sources):** `GO` is a client batch separator (sqlcmd, SSMS), not T-SQL. When running `scripts/sqlserver/*` through `mssql-execute-sql` or any driver, send each batch between `GO` lines as a separate call. `SET SHOWPLAN_XML ON` must be the only statement in its batch and stays active for the session, so a single-shot tool that opens a new connection per call cannot produce an estimated plan that way — retrieve the plan from Query Store or the plan cache instead (see `references/explain-cheatsheet.md`).

**When the Toolbox is NOT available:**
- Execute queries through whatever SQL interface exists (psql, mysql CLI, sqlcmd, application DB connection, other MCP database tools).
- The protocol remains the same regardless of execution interface. Script coverage may vary by engine version, enabled extensions, and metadata privileges, so always read the header notes in the selected script.

**Reference library** (load only what the current phase needs):
- `references/discovery-queries.md` — Phase 1 & 3: schema, index health, write pressure, co-resident query templates
- `references/explain-cheatsheet.md` — Phase 2: plan node lookup, red flags, metric interpretation
- `references/fix-patterns.md` — Phase 3: ready-to-adapt SQL for common root causes
- `references/monitoring-queries.md` — Periodic reviews: top queries, table health, unused indexes, sessions

**Diagnostic scripts** (self-contained, L0 read-only — run as-is against the target database, subject to engine-specific extension and privilege notes in each file):
- `scripts/postgresql/health-check.sql` | `scripts/mysql/health-check.sql` | `scripts/mariadb/health-check.sql` | `scripts/sqlserver/health-check.sql` — Full database health snapshot: sizes, bloat/cache, connections, locks, replication
- `scripts/postgresql/index-audit.sql` | `scripts/mysql/index-audit.sql` | `scripts/mariadb/index-audit.sql` | `scripts/sqlserver/index-audit.sql` — Unused, duplicate, overlapping/redundant, invalid or missing candidate indexes; unindexed foreign keys (SQL Server); write overhead
- `scripts/postgresql/security-audit.sql` | `scripts/mysql/security-audit.sql` | `scripts/mariadb/security-audit.sql` | `scripts/sqlserver/security-audit.sql` — Role privileges, cross-database access, public exposure, SECURITY DEFINER / EXECUTE AS risks, weak logins, SSL, RLS coverage where applicable
- `scripts/postgresql/performance-review.sql` | `scripts/mysql/performance-review.sql` | `scripts/mariadb/performance-review.sql` | `scripts/sqlserver/performance-review.sql` — Top queries, scan patterns, temp spill, plan warnings, config review, view candidates

**How to use scripts:** Identify the engine in Phase 0, then run the appropriate script through the available SQL interface. Do not use the MySQL scripts against MariaDB or vice versa. The SQL Server scripts target SQL Server 2016+, Azure SQL Database and Azure SQL Managed Instance — not Azure Synapse or Fabric — and must be run in the context of the target database (`sqlcmd -d <db>`). Scripts produce labeled sections (`section` column) — parse the output and feed findings into the protocol phases. Scripts never modify data.

**Validation notes for release quality:**
- The scripts and examples were checked against a lab harness using modern PostgreSQL and MySQL with BIRD real-world schemas.
- MariaDB now has dedicated scripts because several MySQL metadata assumptions do not hold on MariaDB.
- The SQL Server scripts were validated on a local SQL Server 2025 (Standard Developer edition) against a generic test database at compatibility levels 100 and 170 (`tests/sqlserver/`). Azure SQL Database, Managed Instance, availability groups, and Enterprise-only online operations were not exercised; their branches follow documented behavior.
- Some outputs are intentionally heuristic review candidates, especially duplicate/overlap index detection and view-candidate suggestions.
- Authentication posture, extension availability, and metadata visibility are environment-specific; treat missing sections as a coverage limitation, not as proof that the system is healthy.
- `laboratory/` and `tests/` in this repository are for local testing and validation only. They are not part of the installable skill and should not be copied into Codex's skills directory.

## Trigger Conditions

Activate when:
- A query is reported slow or timing out
- A periodic performance review is requested
- Schema or index design advice is needed
- An EXPLAIN plan needs interpretation
- N+1, pagination, or aggregation problems are suspected
- A database health check or security audit is requested
- Index audit or cleanup is needed

### Phase Routing

Not every request needs the full protocol. Route by request type:

| Request Type | Phases Required | References / Scripts to Load | Example |
|-------------|----------------|------------------------------|---------|
| Explain a plan | 0, 2 | explain-cheatsheet | "What does this EXPLAIN output mean?" |
| Read-only diagnosis | 0, 1, 2 | discovery-queries, explain-cheatsheet | "Why is this query slow?" |
| Fix proposal | 0, 1, 2, 3, 4, 5 | discovery-queries, explain-cheatsheet, fix-patterns | "Fix this slow query" |
| Periodic review | 0, 1 (batch), 2 (batch), 3, 5 | scripts/health-check + performance-review + index-audit, fix-patterns | "Monthly performance review" |
| Index design advice | 0, 1, 2B, 3 | discovery-queries, scripts/index-audit, fix-patterns | "Should I add an index for X?" |
| Health check | 0 | scripts/health-check | "How's the database doing?" |
| Security review | 0 | scripts/security-audit | "Audit database security" |
| Index audit | 0, 1 | scripts/index-audit | "Find unused or redundant indexes" |

When in doubt, run all phases. The cost of extra diagnosis is low; the cost of a wrong change is high.

## Risk Levels

Classify every action before executing it. Never escalate without explicit user approval.

| Level | Type | Examples | Reversibility | Requirement |
|-------|------|----------|---------------|-------------|
| L0 | Read-only inspection | EXPLAIN, schema queries, pg_stat_*, SHOW INDEX, SET SHOWPLAN_XML, sys.dm_* | None / safe | Proceed freely |
| L1 | Advisory (no DB change) | Query rewrite suggestions, app-code changes | N/A | Proceed freely |
| L2 | Additive DDL | CREATE INDEX, CREATE VIEW, CREATE MATERIALIZED VIEW | DROP reverses it, but creation may lock/load | User approval before execution |
| L3 | Mutative DDL | ALTER TABLE, DROP INDEX, repartition, REINDEX, ALTER INDEX REBUILD/REORGANIZE | Difficult/impossible to undo cleanly | User approval + rollback plan required |
| L4 | DML / Data mutation | UPDATE, DELETE, bulk migration, VACUUM FULL | Data loss possible | User approval + backup confirmation + staging validation required |

**Hard rules:**
- If you cannot classify an action's risk level, stop and ask.
- **EXPLAIN ANALYZE must only be used on SELECT statements.** For DML (INSERT, UPDATE, DELETE), EXPLAIN ANALYZE *executes* the statement — this means data modification. Use plain EXPLAIN (without ANALYZE) to inspect DML plans, or test DML on staging.
- **SQL Server: `SET STATISTICS XML ON` (actual plan) executes the statement** — it is the equivalent of EXPLAIN ANALYZE and the same rule applies. `SET SHOWPLAN_XML ON` (estimated plan) does not execute anything and is L0. The only exception for DML is the "test DML on staging" path in Phase 0 (*SQL Server actual plan for DML*).
- **Never modify diagnostic scripts before execution.** The scripts in `scripts/` are validated L0 artifacts. If a script needs adaptation, copy and present the modified version for user approval before running — do not alter and execute in one step.

### SQL Server Action Classification

SQL Server-specific actions map onto the same levels:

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

## Escalation & Stop Conditions

**Stop and escalate to the user when ANY of these are true:**

- Root cause is ambiguous after plan analysis (multiple plausible explanations)
- Business context is missing or unclear and the fix depends on it
- The EXPLAIN plan does not improve after applying a proposed fix
- You encounter engine behavior you cannot explain confidently
- The change would affect more than 3 tables or indexes
- Write-side impact cannot be estimated (no stats, no baseline)
- The query involves security-sensitive data (PII, financial, auth) and you're unsure about access patterns
- You are about to propose a second L2+ change to the same table in the same session
- You discover your connection has higher privileges than expected (e.g., superuser when only read access was stated)
- The target table has triggers or foreign key cascades that amplify the impact of a proposed change
- You are connected to a different database or schema than intended

**How to escalate:** State what you know, what you don't know, and what decision you need the user to make. Never fill gaps with assumptions.

## Protocol Phases

### Phase 0: Environment & Scope Lock

Before any diagnosis, establish these facts. Do not assume — query or ask.

**Required context (non-negotiable):**

1. **Engine & version** — PostgreSQL/MySQL/MariaDB/SQL Server + version number. Behavior differs. For SQL Server also edition, compatibility level, and Query Store state (see below).
2. **Environment type** — Production / staging / replica / local dev. This determines what you can run.
3. **Connection role** — Read-only? Read-write? Admin? Use least privilege possible.
4. **The problem statement** — Specific query, observed latency, expected latency, when it started.

**Verify environment programmatically — do not rely solely on user assertion:**
```sql
-- PostgreSQL: confirm primary vs. replica
SELECT pg_is_in_recovery();  -- true = replica, false = primary

-- MySQL: confirm replica status
SHOW REPLICA STATUS;  -- non-empty = replica

-- MariaDB:
SHOW SLAVE STATUS;  -- non-empty = replica (MariaDB <10.5 syntax)
```

**SQL Server (2016+, Azure SQL Database) — run in the target database:**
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

**Environment constraints:**

| Environment | EXPLAIN | EXPLAIN ANALYZE (SELECT only) | DDL | DML |
|-------------|---------|-------------------------------|-----|-----|
| Production | Yes | Only with timeout guard | No — use staging first | No |
| Replica | Yes | Yes (read-only) | No | No |
| Staging | Yes | Yes (with timeout guard) | Yes (with approval) | Yes (with approval) |
| Local dev | Yes | Yes | Yes | Yes |

**Reminder: EXPLAIN ANALYZE executes the statement.** Only use it on SELECT queries. For INSERT/UPDATE/DELETE, use plain EXPLAIN. On SQL Server the "EXPLAIN ANALYZE" column means the actual plan (`SET STATISTICS XML ON`); in production prefer the plan already captured by Query Store or the plan cache over executing the query, because SQL Server has no server-side statement timeout (see below).

**Timeout guard (always use in production/staging):**
```sql
-- PostgreSQL: wrap in transaction with timeout
BEGIN;
SET LOCAL statement_timeout = '3s';
EXPLAIN (ANALYZE, BUFFERS) <SELECT query>;
ROLLBACK;

-- MySQL: set session limit (NOTE: max_execution_time applies to SELECT only)
SET SESSION max_execution_time = 3000;
EXPLAIN ANALYZE <SELECT query>;  -- MySQL 8.0.18+
-- MySQL has no equivalent transaction-based guard for EXPLAIN ANALYZE.
-- If you need to analyze a DML plan on MySQL, use plain EXPLAIN (no ANALYZE).
```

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

### Phase 1: Context Acquisition

**You must understand the database and the business context before proposing any change.** Skipping this phase is how optimizations break systems silently.

#### 1A. Schema & Index Discovery (L0 — run freely)

Gather the structure around the target query's tables: columns, types, constraints, foreign keys, existing indexes, table size, and row estimates.

**Use templates from:** `references/discovery-queries.md` → Schema Discovery + Index Health sections.

#### 1B. Business Context (ask the user — never guess)

Before optimizing, understand WHY the query exists:

- **What operation does this serve?** (API endpoint, report, background job, migration)
- **What are the correctness requirements?** (Exact results? Approximate OK? Strong consistency needed?)
- **Are there SLA/latency targets?** (p99 < 200ms? Batch job must finish in < 1h?)
- **What writes hit the same tables?** (Adding an index speeds reads but slows every INSERT/UPDATE)
- **Are other queries/processes dependent on the same indexes or lock patterns?**
- **Is the data distribution uniform or skewed?** (A few users with millions of rows will behave differently)

**If the user cannot answer these questions, flag this as a risk.** Optimizing without business context means you're guessing.

### Phase 2: Diagnosis

Now analyze the problematic query.

#### 2A. Plan Analysis (L0)

Run EXPLAIN (not ANALYZE in production without timeout guard). Read the plan bottom-up.

**Use:** `references/explain-cheatsheet.md` for node types, metric interpretation, and red flags.

**Focus on these five signals:**

1. **Scan type on each table** — Sequential scan on a large table is the most common problem.
2. **Join strategy** — Nested loops with large outer sets are expensive. Hash/merge joins for large-large joins.
3. **Row estimate accuracy** — If estimated rows differ from actual by 10x+, statistics are stale or the planner is misled.
4. **Sort/temp operations** — Disk sorts, temp tables, and filesorts indicate memory pressure or missing indexes.
5. **Filter vs. Index Cond** — Rows filtered *after* fetch (Filter) waste I/O. Rows filtered *during* fetch (Index Cond) are efficient.

SQL Server equivalents: (1) Table Scan / Clustered Index Scan vs Index Seek; (2) Nested Loops / Hash Match / Merge Join; (3) `EstimateRows × EstimateExecutions` vs `ActualRows`; (4) Sort/Hash with `SpillToTempDb` warnings, `Worktable` in `STATISTICS IO`; (5) `Predicate` (residual, after the read) vs `Seek Predicates`.

#### 2B. Root Cause Classification

Categorize the problem before proposing solutions:

| Root Cause | Signal | Typical Fix |
|-----------|--------|-------------|
| Missing index | Seq Scan / type=ALL / Table or Clustered Index Scan on large table | Add targeted index (L2) |
| Wrong index chosen | Index scan but wrong index, or low selectivity | Composite/partial/covering index (L2) |
| Stale statistics | Row estimates wildly off | ANALYZE / UPDATE STATISTICS the table (L0-L1) |
| N+1 pattern | Many identical queries with different params | App-level: batch/JOIN (L1) |
| Expensive sort/temp | Sort node with disk spill, Using filesort | Index to support ORDER BY, or LIMIT push (L1-L2) |
| Large OFFSET pagination | Offset grows, query slows linearly | Cursor-based pagination (L1) |
| Correlated subquery | SubPlan executing per-row | Rewrite as JOIN/CTE/window (L1) |
| Lock contention | Not a plan issue — query waits, not runs | Investigate pg_stat_activity / SHOW PROCESSLIST / sys.dm_exec_requests (L0) |
| Over-fetching | SELECT * with unused columns | Select only needed columns (L1) |
| Implicit type cast | Index not used despite existing; SQL Server: `CONVERT_IMPLICIT` / `PlanAffectingConvert` warning | Fix type mismatch in WHERE clause or parameter type (L1) |
| Parameter sniffing / plan instability (mainly SQL Server) | Same query fast or slow depending on the first parameters compiled; several plans per query in Query Store; actual rows far from estimates only for some values | Fix stats/indexes first; then `OPTION (RECOMPILE)` / `OPTIMIZE FOR` (L1) or Query Store plan forcing (L3) |

### Phase 3: Solution Design

#### Mandatory constraints for every proposed change:

1. **Minimal intervention** — The smallest change that solves the problem. Don't refactor a schema to fix a missing index.
2. **One change at a time** — Propose changes individually so impact is measurable.
3. **Write-side impact assessment** — Every index you add slows writes. Quantify: how write-heavy is the table? How large is the index?
4. **No semantic changes** — The optimized query MUST return identical results. If it doesn't, it's not an optimization, it's a rewrite that needs business validation.
5. **Engine-specific annotation** — If a solution is PostgreSQL-only, MySQL-only, or SQL Server-only, say so explicitly. For SQL Server, also state the minimum edition and compatibility level it requires.

#### Solution ranking (prefer top of list):

1. **L1 — Query rewrite** (no DB change): Fix app query, add proper WHERE, eliminate N+1, cursor pagination
2. **L1 — Statistics refresh**: ANALYZE / UPDATE STATISTICS the relevant tables (SQL Server: causes recompilation; `WITH FULLSCAN` on large tables is heavy I/O)
3. **L2 — Add index**: Targeted index for the specific query pattern
4. **L2 — Covering index / partial index**: When a basic index isn't enough
5. **L3 — Schema change**: Only when structural problems prevent optimization
6. **L3 — Partitioning / materialized views**: For truly large-scale problems

**Use templates from:** `references/fix-patterns.md` — grab the pattern matching the root cause, adapt to the target schema.

#### Multi-Query Impact Analysis (mandatory for L2+)

Before proposing any DDL change, assess collateral impact on other queries that touch the same tables.

**Why this matters:** Adding an index to speed up one SELECT can degrade a high-throughput INSERT path. Dropping an "unused" index might break a query that only runs monthly. Changing a column type can invalidate every query that touches it.

**Required steps:**

1. **Identify co-resident queries** — What other queries read from or write to the affected tables? Ask the user or use templates from `references/discovery-queries.md` → Co-Resident Query Detection.
2. **Classify write pressure** — Is this table write-heavy? Use templates from `references/discovery-queries.md` → Write Pressure Analysis.
3. **Check index overlap** — Does a similar index already exist? Would a composite index serve both the new and existing queries?
4. **Document co-impact** — In the delivery output, list other queries that will be affected (positively or negatively) by the proposed change.

**If co-resident query impact cannot be assessed, flag this explicitly in the delivery and recommend staging validation.**

#### DDL Safety & Lock Awareness (L2-L3)

Every DDL operation has lock implications. Know them before proposing.

**PostgreSQL:**
| Operation | Lock Level | Blocks Writes? | Blocks Reads? | Safe Alternative |
|-----------|-----------|----------------|---------------|-----------------|
| CREATE INDEX | ShareLock | Yes | No | CREATE INDEX CONCURRENTLY |
| CREATE INDEX CONCURRENTLY | ShareUpdateExclusiveLock | No | No | — (can fail, leaves invalid index) |
| ALTER TABLE ADD COLUMN (with default) | AccessExclusiveLock | Yes | Yes | PG 11+: no rewrite for non-volatile defaults |
| ALTER TABLE ALTER TYPE | AccessExclusiveLock | Yes | Yes | No safe shortcut — schedule maintenance window |
| DROP INDEX | AccessExclusiveLock | Yes | Yes | DROP INDEX CONCURRENTLY |
| REINDEX | ShareLock | Yes | No | REINDEX CONCURRENTLY (PG 12+) |
| VACUUM FULL | AccessExclusiveLock | Yes | Yes | Regular VACUUM (non-blocking) |

**MySQL/InnoDB:**
| Operation | Online DDL? (8.0+) | Blocks Writes? | Notes |
|-----------|-------------------|----------------|-------|
| ADD INDEX | Yes (ALGORITHM=INPLACE) | Brief lock at start/end | Monitor with `SHOW PROCESSLIST` |
| DROP INDEX | Yes | Brief lock | — |
| ADD COLUMN | Depends on position and type | Check version docs | ALGORITHM=INSTANT for trailing nullable columns (8.0.12+) |
| MODIFY COLUMN type | Usually requires rebuild | Yes during rebuild | Test on staging first |

**SQL Server** (S = shared, Sch-M = schema modification; Sch-M blocks everything, including reads, and queues behind any running reader):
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

**Pre-DDL checklist (mandatory for all L2+ operations):**
- **Verify no other DDL is in progress** on the target table. For replicated environments, confirm you are connected to the primary and assess replication lag impact.
- **Estimate index size:** Will it fit in available memory? Disk budget?
- **Check for long-running transactions:** A long-running transaction can block DDL that needs AccessExclusiveLock. Check `pg_stat_activity` / `SHOW PROCESSLIST` for old transactions before running DDL.
- **SQL Server pre-DDL checks** (an Sch-M request queues behind any reader and then blocks every new query on the table):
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
- **Interrupted online/resumable operations (SQL Server):** cancelling an `ONLINE` build rolls it back, which can take as long as the work done. A paused `RESUMABLE` operation keeps its space and blocks some DDL; check `sys.index_resumable_operations` (2017+) and either `RESUME` or `ABORT` it before retrying. Unlike PostgreSQL's `CONCURRENTLY`, these operations can run inside a transaction, but then hold their locks until COMMIT.
- **Concurrent CREATE INDEX failure (PostgreSQL):** If it fails, an invalid index remains. Check with `SELECT indexrelid::regclass, indisvalid FROM pg_index WHERE NOT indisvalid;` and drop invalid indexes before retrying. Note: `CREATE INDEX CONCURRENTLY` and `DROP INDEX CONCURRENTLY` cannot run inside a transaction — rollback must be a separate statement.
- **Backup verification for L3-L4:** Before executing any non-reversible change, confirm that a recent backup exists and has been tested. "Staging validation mandatory" is not sufficient if no backup is available.
  - SQL Server, optional L0 evidence for the L4 backup gate (reads `msdb` backup history; skip it with a note if the role cannot read `msdb`, and on Azure SQL Database, where backups are automatic and not listed there):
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

#### Context Freshness Gate (mandatory before executing L2+)

Before executing any approved L2+ change, verify that your schema understanding is still current. Migrations, other team members, or automated processes may have changed the schema since your initial discovery.

**Quick freshness check:**
```sql
-- PostgreSQL: verify table structure hasn't changed
SELECT column_name, data_type FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = '<table>'
ORDER BY ordinal_position;

-- Compare index list to what you recorded in Phase 1A
SELECT indexname FROM pg_indexes WHERE tablename = '<table>';

-- SQL Server: structure, indexes, and last DDL time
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

**If the schema has changed since Phase 1:** Stop. Re-run Phase 1A on the affected tables. Your analysis may be invalidated.

#### Rollback Specification (mandatory for L2+)

Every L2+ proposal must include a complete, tested rollback block. Not a description — the exact SQL.

**Format:**
```
ROLLBACK PLAN:
  Condition: [when to trigger rollback — e.g., "write latency exceeds 2x baseline"]
  Command:
    <exact SQL to reverse the change>
  Verification:
    <query to confirm rollback succeeded>
  Notes: [any caveats — e.g., "CONCURRENTLY cannot run in a transaction",
          "SQL Server: rolling back a cancelled ONLINE build is not instantaneous"]
```

**L3-L4 operations that cannot be cleanly rolled back** (ALTER COLUMN TYPE, data migrations, DROP COLUMN) must be flagged with: `ROLLBACK: NOT CLEANLY REVERSIBLE — requires backup restore or forward-fix. Staging validation mandatory.`

### Phase 4: Validation

**Never declare success without evidence.**

#### 4A. Plan Comparison (before vs. after)

Show the EXPLAIN output for both the original and optimized query side by side. Key metrics to compare:

- Scan type changed (Seq Scan → Index Scan; SQL Server: Scan → Seek, Key Lookup removed)
- Estimated cost reduced
- Actual time reduced (if ANALYZE is safe to run)
- Row estimates closer to reality
- Sort/temp operations eliminated
- SQL Server: logical reads from `SET STATISTICS IO` (more stable than elapsed time, which depends on cache state)

#### 4B. Semantic Equivalence Check

The optimized query must return identical results to the original. Use the appropriate verification method:

**Method 1 — Row count match (minimum bar):**
```sql
SELECT COUNT(*) FROM (<original_query>) AS orig;
SELECT COUNT(*) FROM (<optimized_query>) AS optim;
```

**Method 2 — Set difference (strong verification):**
```sql
-- PostgreSQL: should return zero rows
(<original_query> EXCEPT <optimized_query>)
UNION ALL
(<optimized_query> EXCEPT <original_query>);
```

SQL Server: the same `EXCEPT` form works (parenthesized). Two caveats:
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

**Method 3 — Row hash (for large result sets):**
```sql
-- PostgreSQL:
SELECT md5(string_agg(row_hash, ',' ORDER BY row_hash))
FROM (SELECT md5(CAST(ROW(col1, col2, col3) AS TEXT)) AS row_hash FROM (<query>) q) t;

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

**Edge cases to spot-check:**
- NULL handling (IS NULL vs = NULL, COALESCE behavior)
- Empty result sets (no rows should not become one row with NULLs after aggregation change)
- Ordering (if ORDER BY is specified, verify order is preserved)
- Floating-point precision (SUM/AVG on floats — compare with tolerance)

**If results differ in ANY way, the optimization is WRONG. Stop and investigate.**

#### 4C. Write Impact Verification (for L2+ changes)

If you added an index or changed schema, verify writes are not degraded unacceptably:
- INSERT/UPDATE/DELETE timing on the affected table
- Compare to pre-change baseline

### Phase 5: Delivery

#### For real-time troubleshooting, deliver:

```
PROBLEM: [one-line description]
ENVIRONMENT: [engine, version, env type]
ROOT CAUSE: [classification from Phase 2B]
TABLES INVOLVED: [with row counts and sizes]

CURRENT PLAN (summary):
  [key nodes, scan types, costs, actual times if available]

PROPOSED FIX:
  Risk Level: [L0-L4]
  Change: [exact SQL or code change]
  Expected Impact: [what changes in the plan]
  Write Overhead: [if applicable]
  Co-Query Impact: [other queries affected, positively or negatively]

ROLLBACK PLAN:
  Condition: [when to trigger]
  Command: [exact SQL]
  Verification: [confirmation query]

VALIDATION:
  [before/after plan comparison]
  [semantic equivalence confirmation]
  [write impact check if applicable]

CHANGE RECORD:
  Date: [timestamp]
  Table(s): [affected tables]
  Change Type: [L-level + description]
  Reason: [root cause reference]
  Applied By: [agent session / user]
  Status: [proposed | approved | applied | rolled back]
```

#### For periodic reviews, deliver:

Use `references/monitoring-queries.md` to gather data, then format:

```
REVIEW PERIOD: [date range]
ENVIRONMENT: [engine, version]

TOP QUERIES BY IMPACT:
  1. [query fingerprint] — mean: Xms, calls: Y, total: Zs
     Status: [needs optimization / acceptable / regression from last review]

RECOMMENDATIONS (prioritized):
  1. [change] — Risk: LX — Expected gain: X%
     Co-Query Impact: [assessment]
     Rollback: [command]
  2. ...

INDEX HEALTH:
  Unused indexes (candidates for removal): [list with sizes]
  Missing index candidates: [list with justification]

RISKS & NOTES:
  [anything the reviewer should know]

NEXT REVIEW: [suggested date]
```

## Boundaries — What This Skill Does NOT Do

- **Does not execute L2+ changes autonomously.** Always presents for user approval.
- **Does not redesign schemas.** Schema design is a business decision. This skill optimizes within existing structure.
- **Does not execute server configuration changes.** It may surface configuration risks in review output, but changing `work_mem`, `shared_buffers`, `innodb_buffer_pool_size`, and similar settings requires infrastructure-owner review. On SQL Server this includes `max server memory`, `MAXDOP`, `cost threshold for parallelism`, tempdb layout and sizing, Resource Governor, trace flags, `ALTER DATABASE SCOPED CONFIGURATION`, compatibility level, and enabling or configuring Query Store.
- **Does not replace load testing.** EXPLAIN estimates are not production benchmarks.
- **Does not guess business logic.** If the purpose of a query is unclear, asks.
- **Does not proceed when uncertain.** See Escalation & Stop Conditions.
