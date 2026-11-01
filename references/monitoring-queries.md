# Monitoring Queries

Templates for periodic performance reviews (Phase Routing: periodic review) and ongoing health checks. These feed into Phase 2 batch diagnosis and Phase 5 review delivery.

## Top Queries by Impact

### PostgreSQL (requires pg_stat_statements extension)

```sql
-- Enable if not already (one-time, requires superuser):
-- CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

-- Top 20 queries by total execution time
SELECT
    queryid,
    LEFT(query, 150) AS query_preview,
    calls,
    ROUND(total_exec_time::numeric, 2) AS total_ms,
    ROUND(mean_exec_time::numeric, 2) AS mean_ms,
    ROUND(stddev_exec_time::numeric, 2) AS stddev_ms,
    rows,
    ROUND(100.0 * shared_blks_hit / NULLIF(shared_blks_hit + shared_blks_read, 0), 1) AS cache_hit_pct
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 20;

-- Top queries by mean time (slowest individual executions)
SELECT
    queryid,
    LEFT(query, 150) AS query_preview,
    calls,
    ROUND(mean_exec_time::numeric, 2) AS mean_ms,
    ROUND(max_exec_time::numeric, 2) AS max_ms,
    rows
FROM pg_stat_statements
WHERE calls > 10  -- exclude one-off queries
ORDER BY mean_exec_time DESC
LIMIT 20;

-- Top queries by call count (most frequent)
SELECT
    queryid,
    LEFT(query, 150) AS query_preview,
    calls,
    ROUND(mean_exec_time::numeric, 2) AS mean_ms,
    ROUND(total_exec_time::numeric, 2) AS total_ms
FROM pg_stat_statements
ORDER BY calls DESC
LIMIT 20;

-- Queries with high temp file usage (spilling to disk)
SELECT
    queryid,
    LEFT(query, 150) AS query_preview,
    calls,
    temp_blks_read + temp_blks_written AS temp_blks_total,
    ROUND(mean_exec_time::numeric, 2) AS mean_ms
FROM pg_stat_statements
WHERE temp_blks_read + temp_blks_written > 0
ORDER BY temp_blks_read + temp_blks_written DESC
LIMIT 10;

-- ⚠ DESTRUCTIVE — irreversibly wipes ALL accumulated query statistics.
-- This is an L3 operation. Never execute without explicit user approval.
-- SELECT pg_stat_statements_reset();
```

### MySQL

```sql
-- Check slow query log settings
SHOW VARIABLES LIKE 'slow_query_log';
SHOW VARIABLES LIKE 'long_query_time';
SHOW VARIABLES LIKE 'slow_query_log_file';

-- Enable slow query log (session or global):
-- SET GLOBAL slow_query_log = 'ON';
-- SET GLOBAL long_query_time = 1;  -- seconds

-- MySQL 8.0+ with performance_schema (top queries by total time)
SELECT
    DIGEST_TEXT AS query_preview,
    COUNT_STAR AS calls,
    ROUND(SUM_TIMER_WAIT / 1e12, 2) AS total_sec,
    ROUND(AVG_TIMER_WAIT / 1e12, 4) AS avg_sec,
    SUM_ROWS_EXAMINED AS rows_examined,
    SUM_ROWS_SENT AS rows_sent
FROM performance_schema.events_statements_summary_by_digest
WHERE SCHEMA_NAME = DATABASE()
ORDER BY SUM_TIMER_WAIT DESC
LIMIT 20;

-- Queries with full table scans
SELECT
    DIGEST_TEXT AS query_preview,
    COUNT_STAR AS calls,
    SUM_NO_INDEX_USED AS full_scans
FROM performance_schema.events_statements_summary_by_digest
WHERE SUM_NO_INDEX_USED > 0 AND SCHEMA_NAME = DATABASE()
ORDER BY SUM_NO_INDEX_USED DESC
LIMIT 10;
```

### SQL Server (Query Store preferred; plan cache as fallback)

The plan cache is volatile — emptied on restart, under memory pressure (including OS low-memory notifications on shared hosts), on database option changes such as compatibility level, and by `DBCC FREEPROCCACHE`. A plan-cache "top 20" only covers whatever survived. Query Store is persistent per database (2016+; on by default for new databases from SQL Server 2022 and in Azure SQL Database).

```sql
-- Query Store: top 20 by total duration over the last 7 days (durations in µs)
SELECT TOP (20) q.query_id, LEFT(qt.query_sql_text, 150) AS query_preview,
       OBJECT_NAME(q.object_id) AS module_name,
       SUM(rs.count_executions) AS calls,
       CAST(SUM(rs.avg_duration * rs.count_executions) / 1000.0 AS decimal(18,1)) AS total_ms,
       CAST(SUM(rs.avg_duration * rs.count_executions) / 1000.0 / NULLIF(SUM(rs.count_executions), 0) AS decimal(18,2)) AS mean_ms,
       CAST(MAX(rs.max_duration) / 1000.0 AS decimal(18,2)) AS max_ms,
       CAST(SUM(rs.avg_logical_io_reads * rs.count_executions) / NULLIF(SUM(rs.count_executions), 0) AS decimal(18,0)) AS avg_reads,
       COUNT(DISTINCT p.plan_id) AS plans
FROM sys.query_store_query q
JOIN sys.query_store_query_text qt ON qt.query_text_id = q.query_text_id
JOIN sys.query_store_plan p ON p.query_id = q.query_id
JOIN sys.query_store_runtime_stats rs ON rs.plan_id = p.plan_id
JOIN sys.query_store_runtime_stats_interval i ON i.runtime_stats_interval_id = rs.runtime_stats_interval_id
WHERE i.start_time >= DATEADD(DAY, -7, SYSUTCDATETIME())
GROUP BY q.query_id, qt.query_sql_text, q.object_id
ORDER BY total_ms DESC;

-- Regressions: queries with more than one plan (compare plans' avg duration)
SELECT q.query_id, p.plan_id, p.is_forced_plan, p.last_execution_time,
       CAST(AVG(rs.avg_duration) / 1000.0 AS decimal(18,2)) AS avg_ms,
       SUM(rs.count_executions) AS calls
FROM sys.query_store_query q
JOIN sys.query_store_plan p ON p.query_id = q.query_id
JOIN sys.query_store_runtime_stats rs ON rs.plan_id = p.plan_id
WHERE q.query_id IN (SELECT query_id FROM sys.query_store_plan GROUP BY query_id HAVING COUNT(*) > 1)
GROUP BY q.query_id, p.plan_id, p.is_forced_plan, p.last_execution_time
ORDER BY q.query_id, avg_ms DESC;

-- Plan cache fallback: top 20 by CPU, current database only
SELECT TOP (20)
    LEFT(SUBSTRING(st.text, (qs.statement_start_offset / 2) + 1,
        ((CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
          ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2) + 1), 150) AS query_preview,
    qs.execution_count AS calls,
    qs.total_worker_time / 1000 AS total_cpu_ms,
    qs.total_elapsed_time / 1000 / qs.execution_count AS mean_ms,
    qs.total_logical_reads / qs.execution_count AS avg_reads,
    qs.creation_time AS cached_since
FROM sys.dm_exec_query_stats qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) st
CROSS APPLY (SELECT CAST(value AS int) AS dbid FROM sys.dm_exec_plan_attributes(qs.plan_handle)
             WHERE attribute = 'dbid') a
WHERE a.dbid = DB_ID()
ORDER BY qs.total_worker_time DESC;

-- ⚠ DESTRUCTIVE — irreversibly wipe accumulated statistics and plans.
-- Out of scope for this skill (see SKILL.md → SQL Server Action Classification).
-- Never execute without explicit owner approval:
-- DBCC FREEPROCCACHE;                          -- whole instance: every query recompiles
-- DBCC DROPCLEANBUFFERS;                       -- cold cache for the whole instance
-- ALTER DATABASE CURRENT SET QUERY_STORE CLEAR; -- erases Query Store history
```

## Table Health Overview

### PostgreSQL

```sql
-- All tables: size, row count, scan patterns, maintenance dates
SELECT
    relname AS table_name,
    pg_size_pretty(pg_total_relation_size(relid)) AS total_size,
    n_live_tup AS live_rows,
    n_dead_tup AS dead_rows,
    CASE WHEN n_live_tup > 0
         THEN ROUND(100.0 * n_dead_tup / n_live_tup, 1)
         ELSE 0 END AS dead_pct,
    seq_scan,
    idx_scan,
    CASE WHEN seq_scan + idx_scan > 0
         THEN ROUND(100.0 * idx_scan / (seq_scan + idx_scan), 1)
         ELSE 0 END AS idx_scan_pct,
    last_autovacuum,
    last_autoanalyze
FROM pg_stat_user_tables
ORDER BY pg_total_relation_size(relid) DESC;
```

### MySQL

```sql
-- All tables: size, rows, engine
SELECT
    table_name,
    engine,
    table_rows,
    ROUND(data_length / 1024 / 1024, 2) AS data_mb,
    ROUND(index_length / 1024 / 1024, 2) AS index_mb,
    ROUND((data_length + index_length) / 1024 / 1024, 2) AS total_mb
FROM information_schema.tables
WHERE table_schema = DATABASE()
ORDER BY data_length + index_length DESC;
```

### SQL Server

```sql
-- All tables: rows, size, scan vs seek, last stats update
SELECT SCHEMA_NAME(o.schema_id) AS schema_name, o.name AS table_name,
       SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END) AS row_count,
       CAST(SUM(ps.reserved_page_count) / 128.0 AS decimal(18,2)) AS total_mb,
       MAX(CASE WHEN ps.index_id = 0 THEN 1 ELSE 0 END) AS is_heap,
       (SELECT SUM(us.user_scans) FROM sys.dm_db_index_usage_stats us
        WHERE us.database_id = DB_ID() AND us.object_id = o.object_id) AS scans,
       (SELECT SUM(us.user_seeks) FROM sys.dm_db_index_usage_stats us
        WHERE us.database_id = DB_ID() AND us.object_id = o.object_id) AS seeks,
       (SELECT MAX(STATS_DATE(s.object_id, s.stats_id)) FROM sys.stats s
        WHERE s.object_id = o.object_id) AS last_stats_update
FROM sys.objects o
JOIN sys.dm_db_partition_stats ps ON ps.object_id = o.object_id
WHERE o.type = 'U' AND o.is_ms_shipped = 0
GROUP BY o.object_id, o.schema_id, o.name
ORDER BY total_mb DESC;
```

## Unused & Redundant Indexes

### PostgreSQL

```sql
-- Indexes never used (candidates for removal)
SELECT
    schemaname,
    relname AS table_name,
    indexrelname AS index_name,
    idx_scan AS times_used,
    pg_size_pretty(pg_relation_size(indexrelid)) AS index_size
FROM pg_stat_user_indexes
WHERE idx_scan = 0
ORDER BY pg_relation_size(indexrelid) DESC;

-- Total wasted space from unused indexes
SELECT
    pg_size_pretty(SUM(pg_relation_size(indexrelid))) AS total_unused_index_size
FROM pg_stat_user_indexes
WHERE idx_scan = 0;
```

### MySQL (8.0+ with performance_schema)

```sql
-- Indexes with zero reads
SELECT
    object_schema,
    object_name AS table_name,
    index_name,
    count_read,
    count_write
FROM performance_schema.table_io_waits_summary_by_index_usage
WHERE object_schema = DATABASE()
  AND index_name IS NOT NULL
  AND count_read = 0
ORDER BY count_write DESC;
```

### SQL Server

```sql
-- Nonclustered indexes with no reads since instance start (check uptime first:
-- SELECT sqlserver_start_time FROM sys.dm_os_sys_info)
SELECT OBJECT_NAME(i.object_id) AS table_name, i.name AS index_name, i.is_unique,
       ISNULL(us.user_updates, 0) AS writes,
       CAST((SELECT SUM(reserved_page_count) FROM sys.dm_db_partition_stats ps
             WHERE ps.object_id = i.object_id AND ps.index_id = i.index_id) / 128.0 AS decimal(18,2)) AS index_mb
FROM sys.indexes i
JOIN sys.objects o ON o.object_id = i.object_id
LEFT JOIN sys.dm_db_index_usage_stats us
       ON us.database_id = DB_ID() AND us.object_id = i.object_id AND us.index_id = i.index_id
WHERE o.type = 'U' AND o.is_ms_shipped = 0
  AND i.type_desc = 'NONCLUSTERED' AND i.is_primary_key = 0 AND i.is_unique_constraint = 0
  AND ISNULL(us.user_seeks, 0) + ISNULL(us.user_scans, 0) + ISNULL(us.user_lookups, 0) = 0
ORDER BY writes DESC;
-- Full duplicate/overlap/unindexed-FK analysis: scripts/sqlserver/index-audit.sql
```

## Active Session Analysis

### PostgreSQL

```sql
-- Currently running queries (check for long-runners before DDL)
SELECT
    pid,
    now() - query_start AS duration,
    state,
    wait_event_type,
    wait_event,
    LEFT(query, 100) AS query_preview
FROM pg_stat_activity
WHERE state != 'idle'
  AND pid != pg_backend_pid()
ORDER BY query_start ASC;

-- Blocked queries (lock contention)
SELECT
    blocked.pid AS blocked_pid,
    blocked.query AS blocked_query,
    blocking.pid AS blocking_pid,
    blocking.query AS blocking_query
FROM pg_stat_activity blocked
JOIN pg_locks bl ON bl.pid = blocked.pid AND NOT bl.granted
JOIN pg_locks gl ON gl.locktype = bl.locktype
    AND gl.database IS NOT DISTINCT FROM bl.database
    AND gl.relation IS NOT DISTINCT FROM bl.relation
    AND gl.page IS NOT DISTINCT FROM bl.page
    AND gl.tuple IS NOT DISTINCT FROM bl.tuple
    AND gl.pid != bl.pid
    AND gl.granted
JOIN pg_stat_activity blocking ON blocking.pid = gl.pid;
```

### MySQL

```sql
-- Currently running queries
SHOW FULL PROCESSLIST;

-- Long-running queries (> 5 seconds)
SELECT id, user, host, db, command, time, state, LEFT(info, 100) AS query_preview
FROM information_schema.processlist
WHERE command != 'Sleep' AND time > 5
ORDER BY time DESC;

-- Lock waits (InnoDB)
SELECT * FROM information_schema.innodb_lock_waits;
```

### SQL Server

```sql
-- Currently running requests (check for long-runners before DDL)
SELECT r.session_id, r.status, r.command, r.total_elapsed_time / 1000 AS elapsed_sec,
       r.wait_type, r.wait_time, r.blocking_session_id, s.login_name, s.program_name,
       LEFT(t.text, 100) AS query_preview
FROM sys.dm_exec_requests r
JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t
WHERE s.is_user_process = 1 AND r.session_id <> @@SPID
ORDER BY r.total_elapsed_time DESC;

-- Blocking chains: who blocks whom, and what the blocker last ran
SELECT r.session_id AS blocked_session, r.blocking_session_id AS blocking_session,
       r.wait_type, r.wait_resource, r.wait_time / 1000 AS wait_sec,
       LEFT(bt.text, 100) AS blocked_query, LEFT(kt.text, 100) AS blocking_last_query
FROM sys.dm_exec_requests r
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) bt
LEFT JOIN sys.dm_exec_connections c ON c.session_id = r.blocking_session_id
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) kt
WHERE r.blocking_session_id <> 0;

-- Locks held or requested on one table
SELECT request_session_id, request_mode, request_status, resource_type
FROM sys.dm_tran_locks
WHERE resource_database_id = DB_ID()
  AND resource_associated_entity_id = OBJECT_ID(N'dbo.<table>');
```

## Cache & Buffer Efficiency

### PostgreSQL

```sql
-- Overall cache hit ratio (should be >99% for OLTP)
SELECT
    ROUND(100.0 * sum(blks_hit) / NULLIF(sum(blks_hit) + sum(blks_read), 0), 2) AS cache_hit_pct
FROM pg_stat_database;

-- Per-table cache hit ratio
SELECT
    relname,
    ROUND(100.0 * heap_blks_hit / NULLIF(heap_blks_hit + heap_blks_read, 0), 2) AS table_cache_hit_pct,
    ROUND(100.0 * idx_blks_hit / NULLIF(idx_blks_hit + idx_blks_read, 0), 2) AS index_cache_hit_pct
FROM pg_statio_user_tables
WHERE heap_blks_hit + heap_blks_read > 0
ORDER BY heap_blks_read DESC
LIMIT 10;
```

### MySQL

```sql
-- InnoDB buffer pool hit ratio
SHOW GLOBAL STATUS LIKE 'Innodb_buffer_pool_read_requests';  -- logical reads
SHOW GLOBAL STATUS LIKE 'Innodb_buffer_pool_reads';          -- disk reads
-- Hit ratio = 1 - (reads / read_requests). Should be >99%

-- Buffer pool usage
SHOW GLOBAL STATUS LIKE 'Innodb_buffer_pool_pages%';
```

### SQL Server

```sql
-- Page life expectancy and pending memory grants (instance-wide)
SELECT RTRIM(object_name) AS object_name, RTRIM(counter_name) AS counter_name, cntr_value
FROM sys.dm_os_performance_counters
WHERE (object_name LIKE '%Buffer Manager%' AND counter_name LIKE 'Page life expectancy%')
   OR (object_name LIKE '%Memory Manager%' AND counter_name = 'Memory Grants Pending');
-- "Buffer cache hit ratio" stays near 100% even under pressure because of
-- read-ahead; PLE trends and PAGEIOLATCH waits are more informative.

-- Buffer pool usage of the current database. Scans one row per buffer page:
-- slow on servers with very large memory — run off-peak.
SELECT COUNT(*) * 8 / 1024 AS buffer_mb
FROM sys.dm_os_buffer_descriptors
WHERE database_id = DB_ID();
```

## Connection Health

### PostgreSQL

```sql
-- Connection count by state
SELECT state, COUNT(*)
FROM pg_stat_activity
GROUP BY state;

-- Connection limit
SHOW max_connections;
```

### MySQL

```sql
SHOW GLOBAL STATUS LIKE 'Threads_connected';
SHOW GLOBAL STATUS LIKE 'Max_used_connections';
SHOW VARIABLES LIKE 'max_connections';
```

### SQL Server

```sql
SELECT s.status, COUNT(*) AS sessions,
       SUM(CASE WHEN s.open_transaction_count > 0 THEN 1 ELSE 0 END) AS with_open_tran
FROM sys.dm_exec_sessions s
WHERE s.is_user_process = 1
GROUP BY s.status;

SELECT @@MAX_CONNECTIONS AS max_connections;  -- 32767 unless configured
-- Worker threads, not connections, are usually the limit: THREADPOOL waits
-- in scripts/sqlserver/performance-review.sql signal exhaustion.
```
