# Discovery Queries

Ready-to-run templates for Phase 1 (Context Acquisition) and Phase 3 (Multi-Query Impact Analysis). Replace `<table>` with the target table name. SQL Server templates use `dbo.<table>`; adjust the schema, and run them in the context of the target database.

## Schema Discovery

### PostgreSQL

```sql
-- Table structure
SELECT column_name, data_type, is_nullable, column_default
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = '<table>'
ORDER BY ordinal_position;

-- Foreign keys (outgoing)
SELECT conname, pg_get_constraintdef(oid)
FROM pg_constraint
WHERE conrelid = '<table>'::regclass AND contype = 'f';

-- Foreign keys (incoming — other tables referencing this one)
SELECT conname, conrelid::regclass AS referencing_table, pg_get_constraintdef(oid)
FROM pg_constraint
WHERE confrelid = '<table>'::regclass AND contype = 'f';

-- Existing indexes with definitions
SELECT indexname, indexdef
FROM pg_indexes
WHERE tablename = '<table>';

-- Table size, index size, row estimate
SELECT
    pg_size_pretty(pg_relation_size('<table>')) AS table_size,
    pg_size_pretty(pg_indexes_size('<table>')) AS indexes_size,
    pg_size_pretty(pg_total_relation_size('<table>')) AS total_size,
    reltuples::bigint AS estimated_rows
FROM pg_class WHERE relname = '<table>';

-- Check constraints
SELECT conname, pg_get_constraintdef(oid)
FROM pg_constraint
WHERE conrelid = '<table>'::regclass AND contype = 'c';

-- Triggers on this table
SELECT tgname, pg_get_triggerdef(oid)
FROM pg_trigger
WHERE tgrelid = '<table>'::regclass AND NOT tgisinternal;

-- Partitioning info (if partitioned)
SELECT
    inhrelid::regclass AS partition_name,
    pg_get_expr(relpartbound, inhrelid) AS partition_bound
FROM pg_inherits
JOIN pg_class ON pg_class.oid = inhrelid
WHERE inhparent = '<table>'::regclass;
```

### MySQL

```sql
-- Full table definition (structure, indexes, FKs, engine, charset)
SHOW CREATE TABLE <table>;

-- Column details
DESCRIBE <table>;

-- All indexes
SHOW INDEX FROM <table>;

-- Table stats
SELECT table_rows, data_length, index_length,
       ROUND((data_length + index_length) / 1024 / 1024, 2) AS total_mb
FROM information_schema.tables
WHERE table_schema = DATABASE() AND table_name = '<table>';

-- Foreign keys (outgoing)
SELECT constraint_name, column_name, referenced_table_name, referenced_column_name
FROM information_schema.key_column_usage
WHERE table_schema = DATABASE() AND table_name = '<table>'
  AND referenced_table_name IS NOT NULL;

-- Foreign keys (incoming)
SELECT constraint_name, table_name, column_name
FROM information_schema.key_column_usage
WHERE table_schema = DATABASE() AND referenced_table_name = '<table>';

-- Triggers
SHOW TRIGGERS WHERE `Table` = '<table>';
```

### SQL Server

```sql
-- Table structure (types, lengths, nullability, collation — collation matters
-- for implicit conversions and EXCEPT comparisons)
SELECT c.column_id, c.name, TYPE_NAME(c.user_type_id) AS data_type, c.max_length,
       c.precision, c.scale, c.is_nullable, c.collation_name,
       c.is_computed, c.is_identity, OBJECT_DEFINITION(c.default_object_id) AS default_definition
FROM sys.columns c
WHERE c.object_id = OBJECT_ID(N'dbo.<table>')
ORDER BY c.column_id;

-- Foreign keys (outgoing)
SELECT fk.name, COL_NAME(fkc.parent_object_id, fkc.parent_column_id) AS column_name,
       OBJECT_NAME(fk.referenced_object_id) AS referenced_table,
       COL_NAME(fkc.referenced_object_id, fkc.referenced_column_id) AS referenced_column,
       fk.delete_referential_action_desc, fk.update_referential_action_desc, fk.is_disabled, fk.is_not_trusted
FROM sys.foreign_keys fk
JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
WHERE fk.parent_object_id = OBJECT_ID(N'dbo.<table>');

-- Foreign keys (incoming — other tables referencing this one)
SELECT fk.name, OBJECT_NAME(fk.parent_object_id) AS referencing_table,
       COL_NAME(fkc.parent_object_id, fkc.parent_column_id) AS referencing_column,
       fk.delete_referential_action_desc
FROM sys.foreign_keys fk
JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
WHERE fk.referenced_object_id = OBJECT_ID(N'dbo.<table>');
-- SQL Server does NOT index FK columns automatically: check each referencing
-- column has an index (scripts/sqlserver/index-audit.sql, fk_without_index).

-- Existing indexes with key and included columns (FOR XML PATH works at every
-- compatibility level and on 2016, unlike STRING_AGG)
SELECT i.name, i.type_desc, i.is_unique, i.is_primary_key, i.filter_definition, i.is_disabled,
       STUFF((SELECT ',' + c.name + CASE WHEN ic.is_descending_key = 1 THEN ' DESC' ELSE '' END
              FROM sys.index_columns ic
              JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
              WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
              ORDER BY ic.key_ordinal
              FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS key_columns,
       STUFF((SELECT ',' + c.name
              FROM sys.index_columns ic
              JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
              WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1
              FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS included_columns
FROM sys.indexes i
WHERE i.object_id = OBJECT_ID(N'dbo.<table>') AND i.index_id > 0;

-- Table size, index size, row count, last DDL time (record modify_date for the
-- Context Freshness Gate)
SELECT SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END) AS row_count,
       CAST(SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.reserved_page_count ELSE 0 END) / 128.0 AS decimal(18,2)) AS data_mb,
       CAST(SUM(CASE WHEN ps.index_id > 1 THEN ps.reserved_page_count ELSE 0 END) / 128.0 AS decimal(18,2)) AS indexes_mb,
       (SELECT modify_date FROM sys.objects WHERE object_id = OBJECT_ID(N'dbo.<table>')) AS modify_date
FROM sys.dm_db_partition_stats ps
WHERE ps.object_id = OBJECT_ID(N'dbo.<table>');

-- Check constraints
SELECT name, definition, is_disabled, is_not_trusted
FROM sys.check_constraints
WHERE parent_object_id = OBJECT_ID(N'dbo.<table>');

-- Triggers on this table
SELECT name, is_disabled, is_instead_of_trigger, OBJECT_DEFINITION(object_id) AS definition
FROM sys.triggers
WHERE parent_id = OBJECT_ID(N'dbo.<table>');

-- Partitioning info (if partitioned)
SELECT p.partition_number, p.rows, prv.value AS boundary_value, pf.name AS partition_function
FROM sys.partitions p
JOIN sys.indexes i ON i.object_id = p.object_id AND i.index_id = p.index_id
LEFT JOIN sys.partition_schemes ps ON ps.data_space_id = i.data_space_id
LEFT JOIN sys.partition_functions pf ON pf.function_id = ps.function_id
LEFT JOIN sys.partition_range_values prv ON prv.function_id = pf.function_id
      AND prv.boundary_id = p.partition_number
WHERE p.object_id = OBJECT_ID(N'dbo.<table>') AND p.index_id IN (0, 1);

-- Modules that reference the table (impact of renames/type changes)
SELECT OBJECT_SCHEMA_NAME(referencing_id) AS schema_name, OBJECT_NAME(referencing_id) AS module_name
FROM sys.sql_expression_dependencies
WHERE referenced_id = OBJECT_ID(N'dbo.<table>');
```

## Index Health

### PostgreSQL

```sql
-- Index usage stats
SELECT
    indexrelname AS index_name,
    idx_scan AS times_used,
    idx_tup_read,
    idx_tup_fetch,
    pg_size_pretty(pg_relation_size(indexrelid)) AS index_size
FROM pg_stat_user_indexes
WHERE relname = '<table>'
ORDER BY idx_scan ASC;

-- Sequential scan pressure
SELECT
    seq_scan,
    seq_tup_read,
    idx_scan,
    CASE WHEN seq_scan > 0
         THEN seq_tup_read / seq_scan
         ELSE 0 END AS avg_rows_per_seq_scan
FROM pg_stat_user_tables
WHERE relname = '<table>';

-- Duplicate or overlapping indexes (heuristic only — review predicates,
-- sort order, INCLUDE columns, and expressions before treating as waste)
SELECT
    a.indexrelid::regclass AS index_a,
    b.indexrelid::regclass AS index_b,
    pg_size_pretty(pg_relation_size(a.indexrelid)) AS size_a
FROM pg_index a
JOIN pg_index b ON a.indrelid = b.indrelid
  AND a.indexrelid != b.indexrelid
  AND a.indkey::text LIKE b.indkey::text || '%'
WHERE a.indrelid = '<table>'::regclass;

-- Invalid indexes (from failed CONCURRENTLY operations)
SELECT indexrelid::regclass AS index_name
FROM pg_index
WHERE indrelid = '<table>'::regclass AND NOT indisvalid;
```

### MySQL

```sql
-- Index cardinality (selectivity indicator)
SHOW INDEX FROM <table>;
-- Look at Cardinality column: higher = more selective = more useful

-- Index usage (MySQL 8.0+ with performance_schema)
SELECT
    object_name AS table_name,
    index_name,
    count_read,
    count_write
FROM performance_schema.table_io_waits_summary_by_index_usage
WHERE object_schema = DATABASE() AND object_name = '<table>'
ORDER BY count_read ASC;
```

### SQL Server

```sql
-- Index usage since instance start (reset on restart / database offline;
-- check sys.dm_os_sys_info.sqlserver_start_time before calling an index unused)
SELECT i.name AS index_name, i.type_desc,
       ISNULL(us.user_seeks, 0) AS seeks, ISNULL(us.user_scans, 0) AS scans,
       ISNULL(us.user_lookups, 0) AS lookups, ISNULL(us.user_updates, 0) AS updates,
       us.last_user_seek, us.last_user_scan
FROM sys.indexes i
LEFT JOIN sys.dm_db_index_usage_stats us
       ON us.database_id = DB_ID() AND us.object_id = i.object_id AND us.index_id = i.index_id
WHERE i.object_id = OBJECT_ID(N'dbo.<table>') AND i.index_id > 0
ORDER BY seeks + scans + lookups;

-- Missing-index DMV hints for this table — NAIVE: they ignore write cost,
-- existing/overlapping indexes and key column order. Never apply as-is.
SELECT d.equality_columns, d.inequality_columns, d.included_columns,
       s.user_seeks, s.avg_user_impact, s.avg_total_user_cost
FROM sys.dm_db_missing_index_details d
JOIN sys.dm_db_missing_index_groups g ON g.index_handle = d.index_handle
JOIN sys.dm_db_missing_index_group_stats s ON s.group_handle = g.index_group_handle
WHERE d.database_id = DB_ID() AND d.object_id = OBJECT_ID(N'dbo.<table>');

-- Physical state (LIMITED reads the upper index levels only; still I/O on big tables)
SELECT i.name, ips.index_type_desc, ips.page_count,
       CAST(ips.avg_fragmentation_in_percent AS decimal(5,1)) AS fragmentation_pct
FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.<table>'), NULL, NULL, 'LIMITED') ips
JOIN sys.indexes i ON i.object_id = ips.object_id AND i.index_id = ips.index_id;
```

## Write Pressure Analysis

### PostgreSQL

```sql
-- Write activity on target table
SELECT
    n_tup_ins AS inserts,
    n_tup_upd AS updates,
    n_tup_del AS deletes,
    n_tup_ins + n_tup_upd + n_tup_del AS total_writes,
    n_tup_hot_upd AS hot_updates,
    CASE WHEN n_tup_upd > 0
         THEN ROUND(100.0 * n_tup_hot_upd / n_tup_upd, 1)
         ELSE 0 END AS hot_update_pct
FROM pg_stat_user_tables
WHERE relname = '<table>';
```

### MySQL

```sql
-- Table handler stats (session-level, run before and after a workload sample)
SHOW SESSION STATUS LIKE 'Handler_write';
SHOW SESSION STATUS LIKE 'Handler_update';
SHOW SESSION STATUS LIKE 'Handler_delete';
```

### SQL Server

```sql
-- Leaf-level writes and lock/latch waits per index since the metadata was cached
SELECT i.name AS index_name,
       os.leaf_insert_count, os.leaf_update_count, os.leaf_delete_count,
       os.row_lock_wait_count, os.page_latch_wait_count, os.page_io_latch_wait_count
FROM sys.dm_db_index_operational_stats(DB_ID(), OBJECT_ID(N'dbo.<table>'), NULL, NULL) os
JOIN sys.indexes i ON i.object_id = os.object_id AND i.index_id = os.index_id;
-- Every nonclustered index adds its own leaf writes to each INSERT/DELETE and
-- to each UPDATE that touches its key or included columns.
```

## Co-Resident Query Detection

### PostgreSQL (requires pg_stat_statements)

```sql
-- Top queries touching this table by total time
SELECT
    queryid,
    LEFT(query, 120) AS query_preview,
    calls,
    ROUND(mean_exec_time::numeric, 2) AS mean_ms,
    ROUND(total_exec_time::numeric, 2) AS total_ms,
    rows
FROM pg_stat_statements
WHERE query ILIKE '%<table>%'
ORDER BY total_exec_time DESC
LIMIT 20;

-- Write-heavy queries on this table
SELECT
    queryid,
    LEFT(query, 120) AS query_preview,
    calls,
    ROUND(mean_exec_time::numeric, 2) AS mean_ms
FROM pg_stat_statements
WHERE query ILIKE '%<table>%'
  AND (query ILIKE 'INSERT%' OR query ILIKE 'UPDATE%' OR query ILIKE 'DELETE%')
ORDER BY calls DESC
LIMIT 10;
```

### SQL Server (Query Store — persistent; plan cache as fallback)

```sql
-- Queries touching this table, by total duration (avg_duration is in microseconds)
SELECT TOP (20) q.query_id, LEFT(qt.query_sql_text, 120) AS query_preview,
       SUM(rs.count_executions) AS calls,
       CAST(SUM(rs.avg_duration * rs.count_executions) / 1000.0 AS decimal(18,1)) AS total_ms,
       COUNT(DISTINCT p.plan_id) AS plans
FROM sys.query_store_query_text qt
JOIN sys.query_store_query q ON q.query_text_id = qt.query_text_id
JOIN sys.query_store_plan p ON p.query_id = q.query_id
JOIN sys.query_store_runtime_stats rs ON rs.plan_id = p.plan_id
WHERE qt.query_sql_text LIKE N'%<table>%'
GROUP BY q.query_id, qt.query_sql_text
ORDER BY total_ms DESC;

-- Plan-cache fallback when Query Store is off (lost on restart / memory pressure)
SELECT TOP (20) LEFT(st.text, 120) AS query_preview, qs.execution_count,
       qs.total_elapsed_time / 1000 AS total_ms, qs.total_logical_reads
FROM sys.dm_exec_query_stats qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) st
WHERE st.text LIKE N'%<table>%'
ORDER BY qs.total_elapsed_time DESC;

-- Modules (procedures, functions, views, triggers) that reference the table
SELECT OBJECT_SCHEMA_NAME(referencing_id) AS schema_name, OBJECT_NAME(referencing_id) AS module_name
FROM sys.sql_expression_dependencies
WHERE referenced_id = OBJECT_ID(N'dbo.<table>');
```

## Table Bloat Estimation

### PostgreSQL

```sql
-- Dead tuple ratio (indicates need for VACUUM)
SELECT
    relname,
    n_live_tup,
    n_dead_tup,
    CASE WHEN n_live_tup > 0
         THEN ROUND(100.0 * n_dead_tup / n_live_tup, 1)
         ELSE 0 END AS dead_pct,
    last_vacuum,
    last_autovacuum,
    last_analyze,
    last_autoanalyze
FROM pg_stat_user_tables
WHERE relname = '<table>';
```

### SQL Server

SQL Server has no dead tuples to vacuum (ghost records are cleaned up in the background). The closest signals are low page density and, on heaps, forwarded records:

```sql
-- SAMPLED mode reads a sample of leaf pages: heavier than LIMITED, run on one table only
SELECT i.name, ips.index_type_desc, ips.page_count,
       CAST(ips.avg_page_space_used_in_percent AS decimal(5,1)) AS page_density_pct,
       ips.forwarded_record_count            -- heaps only; high = row moves, extra I/O
FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.<table>'), NULL, NULL, 'SAMPLED') ips
JOIN sys.indexes i ON i.object_id = ips.object_id AND i.index_id = ips.index_id;
```

## Statistics Freshness

### PostgreSQL

```sql
-- When were stats last updated?
SELECT
    relname,
    last_analyze,
    last_autoanalyze,
    n_mod_since_analyze
FROM pg_stat_user_tables
WHERE relname = '<table>';
-- If n_mod_since_analyze is high relative to row count, stats may be stale
```

### MySQL

```sql
-- Table stats update time
SELECT table_name, update_time
FROM information_schema.tables
WHERE table_schema = DATABASE() AND table_name = '<table>';

-- ⚠ ANALYZE TABLE is NOT L0 — it updates optimizer statistics and acquires metadata locks.
-- Do NOT include in copy-paste discovery blocks. Treat as a separate L1 maintenance action
-- that requires explicit user acknowledgement before execution.
-- ANALYZE TABLE <table>;
```

### SQL Server

```sql
-- Last update, sampling and modifications per statistic
SELECT s.name AS stats_name, s.auto_created, sp.last_updated, sp.rows, sp.rows_sampled,
       sp.modification_counter
FROM sys.stats s
CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
WHERE s.object_id = OBJECT_ID(N'dbo.<table>')
ORDER BY sp.modification_counter DESC;
-- High modification_counter relative to rows, or rows_sampled far below rows on
-- skewed data, can explain bad estimates.

-- ⚠ UPDATE STATISTICS is NOT L0 — it triggers recompilation of every plan on
-- the table (plans may change for better or worse). WITH FULLSCAN reads the
-- whole table: on large tables warn about the I/O load and schedule it.
-- Treat as an L1 maintenance action that requires explicit user acknowledgement.
-- UPDATE STATISTICS dbo.<table>;
```
