---
name: sql-optimization-patterns
description: Safe SQL query diagnosis, EXPLAIN / execution plan analysis, index and rewrite recommendations, and database health, index or security reviews for PostgreSQL, MySQL, MariaDB and SQL Server. Use this skill whenever a query is slow or timing out, an execution plan needs interpreting, an index is being added, dropped or audited, a periodic performance or security review is requested, or any change to a live database is being considered — even if the request looks like a quick one-line fix, because the skill's risk levels and safety checks are what keep an optimization from breaking production.
---

# SQL Optimization Protocol

Systematic, safe optimization of SQL queries on live systems. This is an operational protocol with a reference library. You already know SQL — this tells you how to operate without breaking things, and gives you ready-to-use templates so you don't generate common patterns from scratch.

This protocol is tool-agnostic. Execute discovery and diagnostic queries through whatever SQL interface is available (MCP database tools, CLI clients, application connections, ORMs). Adapt query syntax to your execution context but never skip the protocol steps.

## How This Skill Is Organized

`SKILL.md` (this file) is the protocol that is the same on every engine: risk levels, stop conditions, phases, delivery format. Everything that differs per engine lives in one guide per engine, and the SQL templates live in topic references. The report template for audits is in `assets/`. Load only what the current request needs.

**Engine guides — read the one for your engine as soon as Phase 0 identifies it, before running anything else.** They hold the environment checks, the safe way to obtain a plan, the timeout guard, the lock behavior of each DDL statement and the pre-DDL checks. These differ enough between engines that a statement that is safe on one executes or blocks on another.

| Engine | Guide | Scripts |
|--------|-------|---------|
| PostgreSQL 12+ | `references/engine-postgresql.md` | `scripts/postgresql/` |
| MySQL 8.0+ | `references/engine-mysql.md` | `scripts/mysql/` |
| MariaDB 10.5+ | `references/engine-mariadb.md` | `scripts/mariadb/` |
| SQL Server 2016+, Azure SQL Database / Managed Instance | `references/engine-sqlserver.md` | `scripts/sqlserver/` |

MySQL and MariaDB are different engines here: never use one's guide or scripts against the other. Azure Synapse, Microsoft Fabric and any engine not in the table are not covered — say so and stop.

**Topic references** (each has a section per engine):
- `references/discovery-queries.md` — Phase 1 & 3: schema, index health, write pressure, co-resident query templates
- `references/explain-cheatsheet.md` — Phase 2: plan node lookup, red flags, metric interpretation
- `references/fix-patterns.md` — Phase 3: ready-to-adapt SQL for common root causes
- `references/monitoring-queries.md` — Periodic reviews: top queries, table health, unused indexes, sessions

**Diagnostic scripts** — four per engine, self-contained and L0 read-only:
- `health-check.sql` — sizes, bloat/cache, connections, locks, replication
- `index-audit.sql` — unused, duplicate, overlapping/redundant, invalid or missing candidate indexes; write overhead
- `security-audit.sql` — privileges, cross-database access, public exposure, definer-rights objects, weak logins, connection encryption
- `performance-review.sql` — top queries, scan patterns, temp spill, plan warnings, configuration review, view candidates

Run the script for the engine found in Phase 0 through the available SQL interface (the engine guide gives the command line and the privileges needed). Each result set starts with a `section` column: parse the output by section and feed the findings into the protocol phases.

Reading script output honestly:
- An empty or missing section is a coverage limit — a missing extension, a disabled statistics source, a role that cannot see the metadata — not proof that the system is healthy. Say which sections returned nothing and why.
- Usage counters restart with the server. "Unused index" on a server that restarted yesterday is not evidence.
- Duplicate/overlapping index detection and view candidates are heuristics: review candidates, not conclusions.

**MCP Toolbox for Databases.** When Google's [MCP Toolbox for Databases](https://googleapis.github.io/genai-toolbox/getting-started/introduction/) is available, use it as the execution layer: its prebuilt tools (`postgres-list-tables`, `mysql-get-query-plan`, `mssql-execute-sql`, …) are convenient for quick Phase 0/1 lookups, and it handles connectivity and auth. It does not replace this protocol — risk classification, safety gates, plan interpretation and rollback planning are still yours — and for full diagnostics prefer the scripts above, which produce multi-section output the atomic tools do not.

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
| Health check | 0, 5 | scripts/health-check, assets/audit-report-template | "How's the database doing?" |
| Security review | 0, 5 | scripts/security-audit, assets/audit-report-template | "Audit database security" |
| Index audit | 0, 1, 5 | scripts/index-audit, assets/audit-report-template | "Find unused or redundant indexes" |

When in doubt, run all phases. The cost of extra diagnosis is low; the cost of a wrong change is high.

## Risk Levels

Classify every action before executing it. Never escalate without explicit user approval.

| Level | Type | Examples | Reversibility | Requirement |
|-------|------|----------|---------------|-------------|
| L0 | Read-only inspection | EXPLAIN, schema queries, statistics views, the diagnostic scripts | None / safe | Proceed freely |
| L1 | Advisory (no DB change) | Query rewrite suggestions, app-code changes | N/A | Proceed freely |
| L2 | Additive DDL | CREATE INDEX, CREATE VIEW, CREATE MATERIALIZED VIEW | DROP reverses it, but creation may lock/load | User approval before execution |
| L3 | Mutative DDL and access changes | ALTER TABLE, DROP INDEX, repartition, REINDEX / index rebuild; GRANT / REVOKE, role or login attribute changes | Difficult/impossible to undo cleanly, or breaks whatever relied on the old state | User approval + rollback plan required |
| L4 | DML / Data mutation | UPDATE, DELETE, bulk migration, VACUUM FULL | Data loss possible | User approval + backup confirmation + staging validation required |

The engine guide classifies the actions that only exist on that engine (plan forcing, statistics updates, hints).

**Hard rules:**
- If you cannot classify an action's risk level, stop and ask.
- **Say the approval requirement out loud.** Handing over an L2+ statement — even when someone else will run it — without stating that it needs approval first reads as "safe to run". Every L2+ statement you write is a proposal: say so next to it.
- **An "actual plan" executes the statement.** `EXPLAIN ANALYZE` (PostgreSQL, MySQL), `ANALYZE <statement>` (MariaDB) and `SET STATISTICS XML ON` (SQL Server) all run the query to measure it. On an INSERT, UPDATE or DELETE that means the data is modified. Use them on SELECT only; for DML use the plain estimated plan, or test on staging.
- **Never modify diagnostic scripts before execution.** The scripts in `scripts/` are validated L0 artifacts. If a script needs adaptation, copy and present the modified version for user approval before running — do not alter and execute in one step.
- **SQL Server: `ONLINE = ON` and `RESUMABLE = ON` may only be proposed when `engine_edition` is 3, 5 or 8.** On Standard and Express, index builds are offline and block writes. Also on SQL Server, there is no per-statement timeout on the server: the client timeout is the only real limit. Details in the engine guide.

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

1. **Engine & version** — behavior differs. Once you know the engine, open its guide in `references/` and run its environment check.
2. **Environment type** — Production / staging / replica / local dev. This determines what you can run.
3. **Connection role** — Read-only? Read-write? Admin? Use least privilege possible.
4. **The problem statement** — Specific query, observed latency, expected latency, when it started.

**Verify the environment programmatically — do not rely solely on user assertion.** Each engine guide has the queries that confirm version, primary vs. replica, and what the connected role is allowed to do.

If connected to production, verify the connection role cannot execute DDL. If it can, flag this as a security concern and refuse L2+ operations regardless of user approval: an approval given in chat does not make a production change safe, and the right path is staging first with a properly scoped role.

**Environment constraints:**

| Environment | Estimated plan | Actual plan (SELECT only) | DDL | DML |
|-------------|----------------|---------------------------|-----|-----|
| Production | Yes | Only with timeout guard | No — use staging first | No |
| Replica | Yes | Yes (read-only) | No | No |
| Staging | Yes | Yes (with timeout guard) | Yes (with approval) | Yes (with approval) |
| Local dev | Yes | Yes | Yes | Yes |

**Timeout guard.** Always bound an actual plan in production and staging. The mechanism is different on every engine (transaction-scoped `statement_timeout`, `max_execution_time`, `max_statement_time`, client timeout): take it from the engine guide rather than from memory.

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

Every DDL operation has lock implications. Know them before proposing: the engine guide has the table of what each statement locks on that engine, which variants are online, and which editions or versions support them.

**Pre-DDL checklist (mandatory for all L2+ operations):**
- **Verify no other DDL is in progress** on the target table. For replicated environments, confirm you are connected to the primary and assess replication lag impact.
- **Estimate index size:** Will it fit in available memory? Disk budget?
- **Check for long-running transactions:** DDL that needs an exclusive lock queues behind them, and everything else then queues behind the DDL.
- **Run the engine guide's pre-DDL checks** and account for what an interrupted online operation leaves behind on that engine.
- **Backup verification for L3-L4:** Before executing any non-reversible change, confirm that a recent backup exists and has been tested. "Staging validation mandatory" is not sufficient if no backup is available. Backup history proves a backup was taken, not that it restores: a tested restore is the user's confirmation to give.

#### Context Freshness Gate (mandatory before executing L2+)

Before executing any approved L2+ change, verify that your schema understanding is still current. Migrations, other team members, or automated processes may have changed the schema since your initial discovery.

Re-read the columns and the index list of the target table (queries in the engine guide) and compare them with what you recorded in Phase 1A.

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
  Notes: [any caveats specific to the engine — e.g., "CONCURRENTLY cannot run in a transaction"]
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

#### 4B. Semantic Equivalence Check

The optimized query must return identical results to the original. Use the appropriate verification method:

**Method 1 — Row count match (minimum bar):**
```sql
SELECT COUNT(*) FROM (<original_query>) AS orig;
SELECT COUNT(*) FROM (<optimized_query>) AS optim;
```

**Method 2 — Set difference (strong verification):**
```sql
-- Should return zero rows
(<original_query> EXCEPT <optimized_query>)
UNION ALL
(<optimized_query> EXCEPT <original_query>);
```
`EXCEPT` removes duplicates, so it cannot detect a row that appears a different number of times; the engine guide gives the multiset form and the versions where `EXCEPT` is available.

**Method 3 — Row hash (for large result sets):** hash every row, aggregate the hashes in a fixed order, and compare the two values. The exact SQL is engine-specific — see the engine guide.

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
  Approval: [L2+: state that nothing runs until the user approves, and who has to approve;
             L3-L4: also the rollback plan / backup confirmation that approval depends on]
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
     Approval: [required before execution for L2+]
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

#### For health checks and audits, deliver:

When the request is a health check, an index audit, a security audit or a performance review built from the diagnostic scripts, write the report with `assets/audit-report-template.md`. Read the template before writing: its header explains the severity scale and the rules, and its headings are fixed so that two audits of the same database can be compared.

What makes an audit report trustworthy:
- **Severity describes the impact on this system**, not the category of the finding, and every finding quotes the script rows it rests on.
- **Empty is not healthy.** A section with no rows goes under Coverage Limits unless its source was verified active.
- **Finding IDs are stable** (`IDX-DUPLICATE:public.orders.idx_orders_date_dup`), so the next audit can say what is new, resolved or persisting.
- **Every change in it is a proposal** with its risk level, approval, rollback and verification.

## Boundaries — What This Skill Does NOT Do

- **Does not execute L2+ changes autonomously.** Always presents for user approval.
- **Does not redesign schemas.** Schema design is a business decision. This skill optimizes within existing structure.
- **Does not execute server or database configuration changes.** It may surface configuration risks in review output, but changing memory, parallelism, connection limits and similar settings requires infrastructure-owner review. Each engine guide lists what counts as configuration there.
- **Does not destroy diagnostic evidence.** Clearing a plan cache, query statistics or Query Store affects the whole instance and erases what the next diagnosis needs.
- **Does not replace load testing.** EXPLAIN estimates are not production benchmarks.
- **Does not guess business logic.** If the purpose of a query is unclear, asks.
- **Does not proceed when uncertain.** See Escalation & Stop Conditions.
