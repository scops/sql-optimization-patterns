# EXPLAIN Cheatsheet

Quick-reference for reading query plans. Not a tutorial — a lookup table for Phase 2 diagnosis.

## How to Run

```sql
-- PostgreSQL: plan only (safe everywhere)
EXPLAIN <query>;

-- PostgreSQL: with execution stats (EXECUTES the query — use timeout guard)
BEGIN;
SET LOCAL statement_timeout = '3s';
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT) <query>;
ROLLBACK;

-- PostgreSQL: JSON output (useful for tooling)
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) <query>;

-- MySQL: basic plan
EXPLAIN <query>;

-- MySQL: detailed JSON (8.0+)
EXPLAIN FORMAT=JSON <query>;

-- MySQL: with execution stats (8.0.18+, EXECUTES the query)
-- WARNING: Only use on SELECT. For DML, EXPLAIN ANALYZE executes the mutation
-- and MySQL has no transaction-based guard to roll it back automatically.
EXPLAIN ANALYZE <SELECT query>;

-- SQL Server: estimated plan — does NOT execute (L0). SET SHOWPLAN_XML must be
-- the only statement in its batch, and it stays on for the session.
SET SHOWPLAN_XML ON;
GO
<query>
GO
SET SHOWPLAN_XML OFF;
GO

-- SQL Server: actual plan + I/O + time — EXECUTES the query. Use the Phase 0
-- guard (client timeout, XACT_ABORT, LOCK_TIMEOUT); DML only on staging/local,
-- with approval, inside BEGIN TRAN ... ROLLBACK (see SKILL.md).
SET STATISTICS IO, TIME ON;
SET STATISTICS XML ON;
<SELECT query>;
SET STATISTICS XML OFF;
SET STATISTICS IO, TIME OFF;

-- SQL Server: plan of something already running or recently run, without executing
-- anything (estimated plan from the cache; lost on restart / memory pressure):
SELECT qp.query_plan
FROM sys.dm_exec_query_stats qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) st
CROSS APPLY sys.dm_exec_query_plan(qs.plan_handle) qp
WHERE st.text LIKE N'%<distinctive fragment>%';

-- SQL Server: persistent plans from Query Store (stored as text; CAST to xml to open)
SELECT p.plan_id, p.query_id, p.is_forced_plan, p.last_execution_time, p.query_plan
FROM sys.query_store_plan p
JOIN sys.query_store_query q ON q.query_id = p.query_id
JOIN sys.query_store_query_text qt ON qt.query_text_id = q.query_text_id
WHERE qt.query_sql_text LIKE N'%<distinctive fragment>%';
```

Query Store stores statement text without trailing comments, so search for a fragment of the statement itself, not a `/* tag */` comment.

`SET SHOWPLAN_XML` needs the `SHOWPLAN` permission. It cannot compile statements that reference a `#temp` table created earlier in the same, unexecuted batch. Through an MCP tool or driver that runs one statement per connection, use the plan cache or Query Store queries instead.

## PostgreSQL Plan Nodes

Read bottom-up. Innermost/bottom nodes execute first.

### Scan Types

| Node | Meaning | When OK | When Bad |
|------|---------|---------|----------|
| Seq Scan | Full table scan | Small tables (<10K rows), or reading most rows | Large table + selective filter = missing index |
| Index Scan | B-Tree lookup + heap fetch | Selective queries (<10-15% of rows) | — |
| Index Only Scan | Index satisfies query, no heap | Best case for covered queries | High `Heap Fetches` = needs VACUUM |
| Bitmap Index Scan + Bitmap Heap Scan | Index builds bitmap, then batch-fetches | Medium selectivity, OR conditions | — |
| CTE Scan | Scans a WITH clause result | — | Large CTE materialized unnecessarily (PG <12) |
| Function Scan | Calls a set-returning function | — | Expensive function called per-row |

### Join Types

| Node | Meaning | When OK | When Bad |
|------|---------|---------|----------|
| Nested Loop | For each outer row, scan inner | Small outer set + indexed inner | Large outer set = O(n*m) |
| Hash Join | Build hash table on inner, probe with outer | Large-large equijoins | Hash too large for work_mem → disk spill |
| Merge Join | Both sides sorted, merge | Pre-sorted inputs (index) | Sort cost dominates if not pre-sorted |

### Sort & Aggregate

| Node | Meaning | Watch For |
|------|---------|-----------|
| Sort | Sorts rows | `Sort Method: external merge` = disk spill = slow |
| Incremental Sort | PG 13+, sorts on partial pre-order | Good — using existing index order |
| HashAggregate | Hash-based GROUP BY | Memory spill if groups exceed work_mem |
| GroupAggregate | Sort-based GROUP BY | Needs pre-sorted input |

### Other

| Node | Meaning | Watch For |
|------|---------|-----------|
| Materialize | Caches subplan result | Repeated scans of expensive subplan |
| SubPlan | Correlated subquery | Executes per outer row — rewrite as JOIN |
| Limit | Stops after N rows | Good if planner can push it down |
| Append | UNION ALL or partition scan | Check partition pruning is working |

### Key Metrics in EXPLAIN ANALYZE Output

| Metric | What to Check |
|--------|--------------|
| `actual time=X..Y` | X = time to first row, Y = time to last row (ms) |
| `rows=N` | Actual rows vs. plan's estimate. 10x+ mismatch = stale stats |
| `loops=N` | Node executed N times (inside nested loop). Multiply actual time × loops for true cost |
| `Buffers: shared hit=X read=Y` | hit = from cache, read = from disk. High `read` = cold cache or table too large |
| `Sort Method: quicksort Memory: Xkb` | In-memory sort (good) |
| `Sort Method: external merge Disk: Xkb` | Disk sort (bad — increase work_mem or add index) |
| `Heap Fetches: N` | On Index Only Scan: rows that needed heap access. High = table needs VACUUM |
| `Filter: ... (rows removed=N)` | Rows fetched but discarded. High N = filter not pushed to index |

## MySQL EXPLAIN Columns

| Column | Key Values | Meaning |
|--------|-----------|---------|
| type | `ALL` | Full table scan — usually bad on large tables |
| | `index` | Full index scan — better than ALL, still reads everything |
| | `range` | Index range scan — good |
| | `ref` | Index lookup by equality — good |
| | `eq_ref` | Unique index lookup (JOIN on PK/unique) — best for joins |
| | `const` | Single row by PK/unique — optimal |
| possible_keys | | Indexes the optimizer considered |
| key | | Index actually chosen. NULL = no index used |
| key_len | | Bytes of index used. Compare to full key length — partial use means composite index not fully utilized |
| rows | | Estimated rows to examine. Compare across query alternatives |
| filtered | | % of rows that pass the WHERE. Low % + high rows = inefficient filter |
| Extra | `Using index` | Covering index — no table access needed (good) |
| | `Using where` | Filter applied after fetch (check if index could do it) |
| | `Using temporary` | Temp table created (GROUP BY, DISTINCT, UNION) |
| | `Using filesort` | Sort not using index (may be fine for small sets) |
| | `Using index condition` | Index condition pushdown (ICP) — good, filter at storage engine |

## SQL Server Plan Operators

Graphical plans read right-to-left; in the XML, the innermost `RelOp` runs first. Each operator shows estimates; actual plans add `ActualRows`, `ActualExecutions`, and runtime warnings.

### Access Operators

| Operator | Meaning | When OK | When Bad |
|----------|---------|---------|----------|
| Table Scan | Full scan of a heap (no clustered index) | Small tables | Large heap + selective filter = missing index (and consider a clustered index, L3) |
| Clustered Index Scan | Full scan of the table (clustered) | Reading most rows, small tables | Large table + selective filter = missing/unusable index |
| Index Scan (nonclustered) | Full scan of a nonclustered index | Narrow covering index read entirely | Large table: a predicate that cannot seek (function on column, implicit conversion, leading wildcard) |
| Clustered Index Seek / Index Seek | B-tree navigation by `Seek Predicates` | Selective predicates | Seek with a large range and a residual `Predicate` that discards most rows |
| Key Lookup (clustered) / RID Lookup (heap) | Fetches missing columns per row from the base table | Few rows | Many rows: one random read per row — covering index (`INCLUDE`) or narrower SELECT; the optimizer may flip to a scan at a tipping point |
| Columnstore Index Scan | Batch-mode column read | Analytics over many rows | — |

### Join Operators

| Operator | Meaning | When OK | When Bad |
|----------|---------|---------|----------|
| Nested Loops | For each outer row, probe inner | Small outer input + indexed inner | Large outer input (check outer `ActualRows` and inner `ActualExecutions`) |
| Hash Match (join) | Build hash table on one input, probe with the other | Large unsorted equijoins | Underestimated build side → spill (`HashSpillDetails`, `SpillToTempDb`) |
| Merge Join | Both inputs sorted on the join key | Pre-sorted inputs (indexes) | Explicit Sort added just to feed it; many-to-many merge uses a worktable |
| Adaptive Join (2017+) | Chooses Hash or Nested Loops at runtime by row count | Batch mode, uncertain cardinality | — |

### Sort, Aggregate & Other

| Operator | Meaning | Watch For |
|----------|---------|-----------|
| Sort | Sorts rows | Large input; `SpillToTempDb` warning = memory grant too small (often bad estimates) |
| Top N Sort | Sort for `TOP`/`OFFSET` | Deep `OFFSET` sorts and discards everything before the page |
| Hash Match (aggregate) | Hash GROUP BY / DISTINCT | Spill warnings |
| Stream Aggregate | GROUP BY over sorted input | Needs sorted input (index or Sort) |
| Segment + Sequence Project | Window function (`ROW_NUMBER`) | ROW_NUMBER pagination numbers every row before filtering — see fix-patterns.md |
| Table Spool / Index Spool (Eager/Lazy) | Worktable in tempdb caching an input | Eager Index Spool = the optimizer built a temporary index each run: create a real one |
| Parallelism (Gather/Repartition/Distribute Streams) | Exchange between threads | Skewed rows per thread; large scans that parallelism is masking |
| Compute Scalar | Expression evaluation | `CONVERT_IMPLICIT` on a column in a predicate |
| Filter | Rows discarded after they were produced | Filter late in the plan over many rows — predicate not pushed down (non-SARGable) |

### Plan Warnings (XML attributes/elements)

| Warning | Meaning |
|---------|---------|
| `PlanAffectingConvert ConvertIssue="Seek Plan"` | Implicit conversion prevents a seek — typically an `nvarchar` parameter vs a `varchar` column, or a numeric/string mismatch. Fix the parameter or literal type (L1) |
| `PlanAffectingConvert ConvertIssue="Cardinality Estimate"` | Conversion degrades estimates |
| `SpillToTempDb` / `SortSpillDetails` / `HashSpillDetails` | Operator ran out of memory grant and spilled to tempdb (actual plans only) |
| `MemoryGrantWarning` | Grant far larger or smaller than used |
| `NoJoinPredicate` | Possible accidental cross join |
| `ColumnsWithNoStatistics` | Optimizer guessed (auto create stats off, or read-only database) |
| `UnmatchedIndexes` | A filtered index could not be used because the query is parameterized |
| `MissingIndexGroup` | Optimizer's missing-index hint — naive (ignores writes, overlap, column order); never apply as-is |
| `StatementOptmEarlyAbortReason="TimeOut"` | Optimizer stopped searching; plan may be far from optimal — simplify the query |

### Key Metrics

| Metric | What to Check |
|--------|---------------|
| `EstimateRows` vs `ActualRows` | `EstimateRows` is **per execution**: compare `EstimateRows × EstimateExecutions` (inner side of loops) with `ActualRows` summed over `ActualExecutions`. 10x+ gap = stale stats, skew, or parameter sniffing |
| `ActualExecutions` | How many times the operator ran (inner side of Nested Loops) |
| `Seek Predicates` vs `Predicate` | Seek = index navigation (good). Predicate = residual filter after reading (like PostgreSQL `Filter`) |
| `CardinalityEstimationModelVersion` | 70 = legacy CE (compat < 120); 120+ = new CE. Changing the compatibility level changes estimates for every query (out of scope) |
| `StatementOptmLevel` | `TRIVIAL` = no cost-based choice was made |
| `STATISTICS IO`: logical reads | Pages read from memory — the most stable before/after metric |
| `STATISTICS IO`: physical / read-ahead reads | Pages from disk — cold cache or working set larger than memory |
| `STATISTICS IO`: `Worktable` / `Workfile` | Spools, sorts, hash spills in tempdb |
| `STATISTICS TIME`: CPU vs elapsed | Elapsed ≫ CPU = waiting (I/O, locks, network); CPU ≫ elapsed = parallelism |

## Red Flags Summary

Quick scan for problems — if you see any of these, dig deeper:

1. **Seq Scan / type=ALL** on table with >10K rows and selective WHERE
2. **rows estimate** off by 10x+ from actual (stale stats)
3. **Sort Method: external merge** or **Using filesort** on large result
4. **Using temporary** with large row count
5. **Nested Loop** with large outer set (check `loops=` value)
6. **Filter: rows removed** large number (filter not at index level)
7. **Heap Fetches** high on Index Only Scan (needs VACUUM)
8. **SubPlan** inside a loop (correlated subquery)
9. **Buffers: read** much higher than **hit** (working set doesn't fit in memory)
10. **key_len** much shorter than index definition (partial index use)
11. **Key Lookup** with many rows (SQL Server) — covering index candidate
12. **Index Scan / Clustered Index Scan / Table Scan** on a large table with a selective predicate (SQL Server)
13. **CONVERT_IMPLICIT** on a column / `PlanAffectingConvert` warning (SQL Server)
14. **SpillToTempDb** on Sort or Hash Match (SQL Server, actual plans)
15. **EstimateRows × EstimateExecutions** off by 10x+ from **ActualRows** (SQL Server)
16. **Eager Index Spool** (SQL Server) — the optimizer is building a temporary index every execution
