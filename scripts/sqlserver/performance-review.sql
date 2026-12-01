-- =============================================================================
-- SQL Server Performance Review (L0 — read-only, plan cache / Query Store)
-- =============================================================================
-- Comprehensive performance snapshot for periodic reviews. Run in the context
-- of the TARGET database.
-- Requires SQL Server 2016+ or Azure SQL Database. Plan-cache and wait sections
-- need VIEW SERVER STATE (VIEW DATABASE STATE on Azure SQL Database).
--
-- IMPORTANT:
--   * The plan cache is volatile: it is emptied on restart, under memory
--     pressure, on database option changes (including compatibility level) and
--     by DBCC FREEPROCCACHE. Query Store (if enabled) is persistent — prefer it
--     for trends and regressions.
--   * Cached plans are ESTIMATED plans: runtime warnings (spills, actual rows)
--     are not in them. Spill counters come from sys.dm_exec_query_stats
--     (SQL Server 2016 SP2+ / 2017 CU3+), gated below.
--   * Section 6 inspects plan XML for the top 50 statements by CPU only, to
--     bound its cost on large caches.
--   * Configuration rows are informational: server and database-scoped
--     configuration changes are outside this skill's scope.
--
-- Batches are separated by GO (client separator, not T-SQL): an MCP tool or
-- driver must send each batch separately.
--
-- Sections:
--   1. Query Store Availability Note
--   2. Top Statements by CPU (plan cache)
--   3. Top Statements by Mean Duration (plan cache)
--   4. Top Statements by Execution Count (plan cache)
--   5. Top Statements by Logical Reads (plan cache)
--   6. Plan Warnings: implicit conversions, missing indexes, key lookups
--      (plan cache + Query Store)
--   7. Queries Spilling to tempdb
--   8. Query Store: Top Queries & Plan Instability (parameter sniffing signal)
--   9. Deep Pagination Candidates (ROW_NUMBER / OFFSET; plan cache + Query Store)
--  10. Wait Statistics
--  11. Scan vs Seek Dominance (tables needing indexes)
--  12. Configuration Review (read-only)
--  13. Suggested View Candidates
-- =============================================================================
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;                         -- required by XML methods; the classic sqlcmd defaults to OFF
SET LOCK_TIMEOUT 5000;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
GO

-- ---------------------------------------------------------------------------
-- 1. QUERY STORE AVAILABILITY NOTE
-- ---------------------------------------------------------------------------
SELECT
    'query_store_note' AS section,
    actual_state_desc,
    CASE
        WHEN actual_state_desc IN ('READ_WRITE', 'READ_ONLY')
        THEN 'Query Store available: section 8 uses persistent history.'
        ELSE 'Query Store is OFF: only plan-cache sections (lost on restart) are available. Enabling it is a database configuration change (out of scope — recommend to the owner).'
    END AS note
FROM sys.database_query_store_options;
GO

-- ---------------------------------------------------------------------------
-- 2. TOP STATEMENTS BY CPU (plan cache, current database only)
-- ---------------------------------------------------------------------------
-- sql_text.dbid is NULL for ad hoc/prepared statements, so the database is
-- taken from the plan attributes instead.
;WITH qs AS (
    SELECT q.*,
           SUBSTRING(st.text, (q.statement_start_offset / 2) + 1,
               ((CASE q.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
                 ELSE q.statement_end_offset END - q.statement_start_offset) / 2) + 1) AS statement_text
    FROM sys.dm_exec_query_stats q
    CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) st
    CROSS APPLY (SELECT CAST(pa.value AS int) AS dbid
                 FROM sys.dm_exec_plan_attributes(q.plan_handle) pa
                 WHERE pa.attribute = 'dbid') a
    WHERE a.dbid = DB_ID()
      AND st.text NOT LIKE '%''% AS section%'  -- exclude this skill's own diagnostic queries
)
SELECT TOP (20)
    'top_by_cpu' AS section,
    CONVERT(varchar(20), query_hash, 1) AS query_hash,
    REPLACE(REPLACE(LEFT(statement_text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
    execution_count AS calls,
    CAST(total_worker_time / 1000.0 AS decimal(18,1)) AS total_cpu_ms,
    CAST(total_worker_time / 1000.0 / execution_count AS decimal(18,2)) AS avg_cpu_ms,
    CAST(total_elapsed_time / 1000.0 / execution_count AS decimal(18,2)) AS avg_elapsed_ms,
    total_logical_reads / execution_count AS avg_logical_reads,
    total_rows / execution_count AS avg_rows,
    creation_time AS cached_since,
    last_execution_time
FROM qs
ORDER BY total_worker_time DESC;
GO

-- ---------------------------------------------------------------------------
-- 3. TOP STATEMENTS BY MEAN DURATION (calls > 5)
-- ---------------------------------------------------------------------------
;WITH qs AS (
    SELECT q.*,
           SUBSTRING(st.text, (q.statement_start_offset / 2) + 1,
               ((CASE q.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
                 ELSE q.statement_end_offset END - q.statement_start_offset) / 2) + 1) AS statement_text
    FROM sys.dm_exec_query_stats q
    CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) st
    CROSS APPLY (SELECT CAST(pa.value AS int) AS dbid
                 FROM sys.dm_exec_plan_attributes(q.plan_handle) pa
                 WHERE pa.attribute = 'dbid') a
    WHERE a.dbid = DB_ID()
      AND st.text NOT LIKE '%''% AS section%'  -- exclude this skill's own diagnostic queries
)
SELECT TOP (20)
    'top_by_mean_time' AS section,
    REPLACE(REPLACE(LEFT(statement_text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
    execution_count AS calls,
    CAST(total_elapsed_time / 1000.0 / execution_count AS decimal(18,2)) AS avg_elapsed_ms,
    CAST(min_elapsed_time / 1000.0 AS decimal(18,2)) AS min_elapsed_ms,
    CAST(max_elapsed_time / 1000.0 AS decimal(18,2)) AS max_elapsed_ms,
    total_logical_reads / execution_count AS avg_logical_reads,
    total_rows / execution_count AS avg_rows
FROM qs
WHERE execution_count > 5
ORDER BY total_elapsed_time / execution_count DESC;
GO

-- ---------------------------------------------------------------------------
-- 4. TOP STATEMENTS BY EXECUTION COUNT
-- ---------------------------------------------------------------------------
;WITH qs AS (
    SELECT q.*,
           SUBSTRING(st.text, (q.statement_start_offset / 2) + 1,
               ((CASE q.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
                 ELSE q.statement_end_offset END - q.statement_start_offset) / 2) + 1) AS statement_text
    FROM sys.dm_exec_query_stats q
    CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) st
    CROSS APPLY (SELECT CAST(pa.value AS int) AS dbid
                 FROM sys.dm_exec_plan_attributes(q.plan_handle) pa
                 WHERE pa.attribute = 'dbid') a
    WHERE a.dbid = DB_ID()
      AND st.text NOT LIKE '%''% AS section%'  -- exclude this skill's own diagnostic queries
)
SELECT TOP (20)
    'top_by_calls' AS section,
    REPLACE(REPLACE(LEFT(statement_text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
    execution_count AS calls,
    CAST(total_elapsed_time / 1000.0 / execution_count AS decimal(18,2)) AS avg_elapsed_ms,
    CAST(total_elapsed_time / 1000.0 AS decimal(18,1)) AS total_elapsed_ms,
    total_rows / execution_count AS avg_rows
FROM qs
ORDER BY execution_count DESC;
GO

-- ---------------------------------------------------------------------------
-- 5. TOP STATEMENTS BY LOGICAL READS
-- ---------------------------------------------------------------------------
-- High reads per returned row = scanning far more than needed.
;WITH qs AS (
    SELECT q.*,
           SUBSTRING(st.text, (q.statement_start_offset / 2) + 1,
               ((CASE q.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
                 ELSE q.statement_end_offset END - q.statement_start_offset) / 2) + 1) AS statement_text
    FROM sys.dm_exec_query_stats q
    CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) st
    CROSS APPLY (SELECT CAST(pa.value AS int) AS dbid
                 FROM sys.dm_exec_plan_attributes(q.plan_handle) pa
                 WHERE pa.attribute = 'dbid') a
    WHERE a.dbid = DB_ID()
      AND st.text NOT LIKE '%''% AS section%'  -- exclude this skill's own diagnostic queries
)
SELECT TOP (20)
    'top_by_logical_reads' AS section,
    REPLACE(REPLACE(LEFT(statement_text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
    execution_count AS calls,
    total_logical_reads,
    total_logical_reads / execution_count AS avg_logical_reads,
    total_rows / execution_count AS avg_rows,
    CAST(1.0 * total_logical_reads / CASE WHEN total_rows = 0 THEN 1 ELSE total_rows END AS decimal(18,1)) AS reads_per_row
FROM qs
ORDER BY total_logical_reads DESC;
GO

-- ---------------------------------------------------------------------------
-- 6. PLAN WARNINGS (top 50 statements by CPU)
-- ---------------------------------------------------------------------------
-- implicit_convert_seek: PlanAffectingConvert with ConvertIssue="Seek Plan" —
--   a data-type mismatch (typically nvarchar parameter vs varchar column)
--   prevents an index seek. Fix the parameter/literal type (L1).
-- missing_index: optimizer missing-index hint (naive — see index-audit).
-- key_lookup: nonclustered seek + lookup per row; may need a covering index.
-- no_join_predicate: possible accidental cross join.
;WITH top_cpu AS (
    SELECT TOP (50) q.plan_handle, q.sql_handle, q.statement_start_offset, q.statement_end_offset,
           q.execution_count, q.total_worker_time, q.total_logical_reads
    FROM sys.dm_exec_query_stats q
    CROSS APPLY (SELECT CAST(pa.value AS int) AS dbid
                 FROM sys.dm_exec_plan_attributes(q.plan_handle) pa
                 WHERE pa.attribute = 'dbid') a
    CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) st
    WHERE a.dbid = DB_ID()
      AND st.text NOT LIKE '%''% AS section%'
    ORDER BY q.total_worker_time DESC
),
flags AS (
    SELECT t.*, qp.query_plan,
        qp.query_plan.exist('declare namespace p="http://schemas.microsoft.com/sqlserver/2004/07/showplan";
            //p:PlanAffectingConvert[@ConvertIssue="Seek Plan"]') AS implicit_convert_seek,
        qp.query_plan.exist('declare namespace p="http://schemas.microsoft.com/sqlserver/2004/07/showplan";
            //p:MissingIndexGroup') AS missing_index,
        qp.query_plan.exist('declare namespace p="http://schemas.microsoft.com/sqlserver/2004/07/showplan";
            //p:IndexScan[@Lookup="1"]') AS key_lookup,
        qp.query_plan.exist('declare namespace p="http://schemas.microsoft.com/sqlserver/2004/07/showplan";
            //p:Warnings[@NoJoinPredicate="1"]') AS no_join_predicate
    FROM top_cpu t
    CROSS APPLY sys.dm_exec_query_plan(t.plan_handle) qp
    WHERE qp.query_plan IS NOT NULL
)
SELECT
    'plan_warnings' AS section,
    REPLACE(REPLACE(LEFT(SUBSTRING(st.text, (f.statement_start_offset / 2) + 1,
        ((CASE f.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
          ELSE f.statement_end_offset END - f.statement_start_offset) / 2) + 1), 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
    f.execution_count AS calls,
    f.total_logical_reads / f.execution_count AS avg_logical_reads,
    f.implicit_convert_seek,
    f.missing_index,
    f.key_lookup,
    f.no_join_predicate
FROM flags f
CROSS APPLY sys.dm_exec_sql_text(f.sql_handle) st
WHERE f.implicit_convert_seek = 1 OR f.missing_index = 1 OR f.key_lookup = 1 OR f.no_join_predicate = 1
ORDER BY f.total_worker_time DESC;
GO

-- Same warnings from Query Store plans (persistent; survives plan-cache flushes).
-- Plans are stored as text, so plain pattern matching is used (no XML cast,
-- which would fail on plans nested deeper than 128 levels).
IF EXISTS (SELECT 1 FROM sys.database_query_store_options
           WHERE actual_state_desc IN ('READ_WRITE', 'READ_ONLY'))
    SELECT TOP (25)
        'qs_plan_warnings' AS section,
        q.query_id,
        p.plan_id,
        REPLACE(REPLACE(LEFT(qt.query_sql_text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
        CASE WHEN p.query_plan LIKE '%PlanAffectingConvert%ConvertIssue="Seek Plan"%' THEN 1 ELSE 0 END AS implicit_convert_seek,
        CASE WHEN p.query_plan LIKE '%<MissingIndexGroup%' THEN 1 ELSE 0 END AS missing_index,
        CASE WHEN p.query_plan LIKE '%Lookup="1"%' THEN 1 ELSE 0 END AS key_lookup,
        CASE WHEN p.query_plan LIKE '%NoJoinPredicate="1"%' THEN 1 ELSE 0 END AS no_join_predicate,
        p.last_execution_time
    FROM sys.query_store_plan p
    JOIN sys.query_store_query q ON q.query_id = p.query_id
    JOIN sys.query_store_query_text qt ON qt.query_text_id = q.query_text_id
    WHERE qt.query_sql_text NOT LIKE '%''% AS section%'   -- exclude this skill's own queries
      AND (p.query_plan LIKE '%PlanAffectingConvert%ConvertIssue="Seek Plan"%'
           OR p.query_plan LIKE '%<MissingIndexGroup%'
           OR p.query_plan LIKE '%Lookup="1"%'
           OR p.query_plan LIKE '%NoJoinPredicate="1"%')
    ORDER BY p.last_execution_time DESC;
ELSE
    SELECT 'qs_plan_warnings' AS section, 'Query Store not available — skipped.' AS note;
GO

-- ---------------------------------------------------------------------------
-- 7. QUERIES SPILLING TO TEMPDB
-- ---------------------------------------------------------------------------
IF COL_LENGTH('sys.dm_exec_query_stats', 'total_spills') IS NOT NULL
    EXEC sys.sp_executesql N'
    SELECT TOP (15)
        ''tempdb_spills'' AS section,
        REPLACE(REPLACE(LEFT(SUBSTRING(st.text, (q.statement_start_offset / 2) + 1,
            ((CASE q.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
              ELSE q.statement_end_offset END - q.statement_start_offset) / 2) + 1), 200), CHAR(13), '' ''), CHAR(10), '' '') AS query_preview,
        q.execution_count AS calls,
        q.total_spills,
        q.total_spills / q.execution_count AS avg_spill_pages,
        q.total_grant_kb / q.execution_count AS avg_grant_kb,
        q.total_used_grant_kb / q.execution_count AS avg_used_grant_kb
    FROM sys.dm_exec_query_stats q
    CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) st
    CROSS APPLY (SELECT CAST(pa.value AS int) AS dbid
                 FROM sys.dm_exec_plan_attributes(q.plan_handle) pa
                 WHERE pa.attribute = ''dbid'') a
    WHERE a.dbid = DB_ID() AND q.total_spills > 0
      AND st.text NOT LIKE ''%''''% AS section%''
    ORDER BY q.total_spills DESC;';
ELSE
    SELECT 'tempdb_spills' AS section,
           'total_spills not available on this build (needs 2016 SP2+ / 2017 CU3+); use actual plans (SpillToTempDb warning).' AS note;
GO

-- ---------------------------------------------------------------------------
-- 8. QUERY STORE: TOP QUERIES & PLAN INSTABILITY
-- ---------------------------------------------------------------------------
-- avg_duration in Query Store is in microseconds. Several plans for one query,
-- or a large max/min duration spread, is the classic parameter-sniffing signal.
IF EXISTS (SELECT 1 FROM sys.database_query_store_options
           WHERE actual_state_desc IN ('READ_WRITE', 'READ_ONLY'))
BEGIN
    SELECT TOP (20)
        'qs_top_by_duration' AS section,
        q.query_id,
        REPLACE(REPLACE(LEFT(qt.query_sql_text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
        OBJECT_NAME(q.object_id) AS module_name,
        SUM(rs.count_executions) AS calls,
        CAST(SUM(rs.avg_duration * rs.count_executions) / 1000.0 AS decimal(18,1)) AS total_duration_ms,
        CAST(SUM(rs.avg_duration * rs.count_executions) / 1000.0
             / NULLIF(SUM(rs.count_executions), 0) AS decimal(18,2)) AS avg_duration_ms,
        CAST(SUM(rs.avg_logical_io_reads * rs.count_executions)
             / NULLIF(SUM(rs.count_executions), 0) AS decimal(18,0)) AS avg_logical_reads,
        COUNT(DISTINCT p.plan_id) AS plan_count,
        MAX(rs.last_execution_time) AS last_execution
    FROM sys.query_store_query q
    JOIN sys.query_store_query_text qt ON qt.query_text_id = q.query_text_id
    JOIN sys.query_store_plan p ON p.query_id = q.query_id
    JOIN sys.query_store_runtime_stats rs ON rs.plan_id = p.plan_id
    WHERE q.is_internal_query = 0
      AND qt.query_sql_text NOT LIKE '%''% AS section%'   -- exclude this skill's own queries
    GROUP BY q.query_id, qt.query_sql_text, q.object_id
    ORDER BY SUM(rs.avg_duration * rs.count_executions) DESC;

    SELECT TOP (20)
        'qs_plan_instability' AS section,
        q.query_id,
        REPLACE(REPLACE(LEFT(qt.query_sql_text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
        COUNT(DISTINCT p.plan_id) AS plan_count,
        SUM(CASE WHEN p.is_forced_plan = 1 THEN 1 ELSE 0 END) AS forced_plans,
        CAST(MIN(rs.min_duration) / 1000.0 AS decimal(18,2)) AS min_duration_ms,
        CAST(MAX(rs.max_duration) / 1000.0 AS decimal(18,2)) AS max_duration_ms,
        'REVIEW: possible parameter sniffing — see fix-patterns.md (RECOMPILE / OPTIMIZE FOR / plan forcing is L3)' AS note
    FROM sys.query_store_query q
    JOIN sys.query_store_query_text qt ON qt.query_text_id = q.query_text_id
    JOIN sys.query_store_plan p ON p.query_id = q.query_id
    JOIN sys.query_store_runtime_stats rs ON rs.plan_id = p.plan_id
    WHERE q.is_internal_query = 0
      AND qt.query_sql_text NOT LIKE '%''% AS section%'
      AND qt.query_sql_text NOT LIKE 'UPDATE STATISTICS%'    -- maintenance, not sniffing
      AND qt.query_sql_text NOT LIKE 'ALTER %'
      AND qt.query_sql_text NOT LIKE 'CREATE %'
    GROUP BY q.query_id, qt.query_sql_text
    HAVING COUNT(DISTINCT p.plan_id) > 1
        OR (MIN(rs.min_duration) > 0 AND MAX(rs.max_duration) > 20 * MIN(rs.min_duration)
            AND SUM(rs.count_executions) > 10 AND MAX(rs.max_duration) > 100000)
    ORDER BY COUNT(DISTINCT p.plan_id) DESC, MAX(rs.max_duration) DESC;
END
ELSE
    SELECT 'qs_top_by_duration' AS section, 'Query Store not available — skipped.' AS note;
GO

-- ---------------------------------------------------------------------------
-- 9. DEEP PAGINATION CANDIDATES
-- ---------------------------------------------------------------------------
-- Statements paginating with ROW_NUMBER ranges or OFFSET that read far more
-- than they return. Keyset pagination (fix-patterns.md) is the L1 fix.
;WITH qs AS (
    SELECT q.*,
           SUBSTRING(st.text, (q.statement_start_offset / 2) + 1,
               ((CASE q.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
                 ELSE q.statement_end_offset END - q.statement_start_offset) / 2) + 1) AS statement_text,
           st.objectid
    FROM sys.dm_exec_query_stats q
    CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) st
    CROSS APPLY (SELECT CAST(pa.value AS int) AS dbid
                 FROM sys.dm_exec_plan_attributes(q.plan_handle) pa
                 WHERE pa.attribute = 'dbid') a
    WHERE a.dbid = DB_ID()
      AND st.text NOT LIKE '%''% AS section%'  -- exclude this skill's own diagnostic queries
)
SELECT TOP (15)
    'pagination_candidates' AS section,
    OBJECT_NAME(objectid) AS module_name,
    REPLACE(REPLACE(LEFT(statement_text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
    CASE WHEN statement_text LIKE '%OFFSET%ROWS%' THEN 'OFFSET/FETCH' ELSE 'ROW_NUMBER range' END AS pattern,
    execution_count AS calls,
    total_logical_reads / execution_count AS avg_logical_reads,
    total_rows / execution_count AS avg_rows,
    CAST(1.0 * total_logical_reads / CASE WHEN total_rows = 0 THEN 1 ELSE total_rows END AS decimal(18,1)) AS reads_per_row
FROM qs
WHERE (statement_text LIKE '%ROW[_]NUMBER()%OVER%'
       AND (statement_text LIKE '%BETWEEN%' OR statement_text LIKE '%rn%>%'))
   OR statement_text LIKE '%OFFSET%ROWS%FETCH%'
ORDER BY total_logical_reads DESC;
GO

-- Same detection from Query Store (persistent).
IF EXISTS (SELECT 1 FROM sys.database_query_store_options
           WHERE actual_state_desc IN ('READ_WRITE', 'READ_ONLY'))
    SELECT TOP (15)
        'qs_pagination_candidates' AS section,
        q.query_id,
        OBJECT_NAME(q.object_id) AS module_name,
        REPLACE(REPLACE(LEFT(qt.query_sql_text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview,
        CASE WHEN qt.query_sql_text LIKE '%OFFSET%ROWS%' THEN 'OFFSET/FETCH' ELSE 'ROW_NUMBER range' END AS pattern,
        SUM(rs.count_executions) AS calls,
        CAST(SUM(rs.avg_logical_io_reads * rs.count_executions)
             / NULLIF(SUM(rs.count_executions), 0) AS decimal(18,0)) AS avg_logical_reads,
        CAST(SUM(rs.avg_rowcount * rs.count_executions)
             / NULLIF(SUM(rs.count_executions), 0) AS decimal(18,0)) AS avg_rows
    FROM sys.query_store_query q
    JOIN sys.query_store_query_text qt ON qt.query_text_id = q.query_text_id
    JOIN sys.query_store_plan p ON p.query_id = q.query_id
    JOIN sys.query_store_runtime_stats rs ON rs.plan_id = p.plan_id
    WHERE qt.query_sql_text NOT LIKE '%''% AS section%'
      AND ((qt.query_sql_text LIKE '%ROW[_]NUMBER()%OVER%'
            AND (qt.query_sql_text LIKE '%BETWEEN%' OR qt.query_sql_text LIKE '%rn%>%'))
           OR qt.query_sql_text LIKE '%OFFSET%ROWS%FETCH%')
    GROUP BY q.query_id, q.object_id, qt.query_sql_text
    ORDER BY SUM(rs.avg_logical_io_reads * rs.count_executions) DESC;
ELSE
    SELECT 'qs_pagination_candidates' AS section, 'Query Store not available — skipped.' AS note;
GO

-- ---------------------------------------------------------------------------
-- 10. WAIT STATISTICS (cumulative since restart; benign waits excluded)
-- ---------------------------------------------------------------------------
-- Azure SQL Database: per-database waits from sys.dm_db_wait_stats.
IF CAST(SERVERPROPERTY('EngineEdition') AS int) = 5
    EXEC sys.sp_executesql N'
    SELECT TOP (15) ''wait_stats'' AS section, wait_type, waiting_tasks_count,
           CAST(wait_time_ms / 1000.0 AS decimal(18,1)) AS wait_sec,
           CAST(signal_wait_time_ms / 1000.0 AS decimal(18,1)) AS signal_wait_sec
    FROM sys.dm_db_wait_stats
    WHERE wait_time_ms > 0
    ORDER BY wait_time_ms DESC;';
ELSE
    SELECT TOP (15)
        'wait_stats' AS section,
        wait_type,
        waiting_tasks_count,
        CAST(wait_time_ms / 1000.0 AS decimal(18,1)) AS wait_sec,
        CAST(signal_wait_time_ms / 1000.0 AS decimal(18,1)) AS signal_wait_sec,
        CAST(100.0 * wait_time_ms / SUM(wait_time_ms) OVER () AS decimal(5,1)) AS pct_of_waits,
        CASE
            WHEN wait_type LIKE 'LCK[_]%' THEN 'Lock waits — blocking (see health-check)'
            WHEN wait_type LIKE 'PAGEIOLATCH[_]%' THEN 'Reading pages from disk — scans or memory pressure'
            WHEN wait_type IN ('CXPACKET', 'CXCONSUMER', 'CXSYNC_PORT', 'CXSYNC_CONSUMER') THEN 'Parallelism — often large scans'
            WHEN wait_type = 'SOS_SCHEDULER_YIELD' THEN 'CPU pressure'
            WHEN wait_type = 'WRITELOG' THEN 'Transaction log writes'
            WHEN wait_type = 'RESOURCE_SEMAPHORE' THEN 'Waiting for memory grants'
            WHEN wait_type LIKE 'HADR[_]SYNC[_]COMMIT' THEN 'Synchronous AG commit latency'
            ELSE ''
        END AS hint
    FROM sys.dm_os_wait_stats
    WHERE wait_time_ms > 0
      AND wait_type NOT IN (
        'BROKER_EVENTHANDLER','BROKER_RECEIVE_WAITFOR','BROKER_TASK_STOP','BROKER_TO_FLUSH',
        'BROKER_TRANSMITTER','CHECKPOINT_QUEUE','CLR_AUTO_EVENT','CLR_MANUAL_EVENT',
        'CLR_SEMAPHORE','DIRTY_PAGE_POLL','DISPATCHER_QUEUE_SEMAPHORE','FT_IFTS_SCHEDULER_IDLE_WAIT',
        'FT_IFTSHC_MUTEX','HADR_CLUSAPI_CALL','HADR_FILESTREAM_IOMGR_IOCOMPLETION',
        'HADR_LOGCAPTURE_WAIT','HADR_NOTIFICATION_DEQUEUE','HADR_TIMER_TASK','HADR_WORK_QUEUE',
        'KSOURCE_WAKEUP','LAZYWRITER_SLEEP','LOGMGR_QUEUE','MEMORY_ALLOCATION_EXT',
        'ONDEMAND_TASK_QUEUE','PARALLEL_REDO_DRAIN_WORKER','PARALLEL_REDO_LOG_CACHE',
        'PARALLEL_REDO_TRAN_LIST','PARALLEL_REDO_WORKER_SYNC','PARALLEL_REDO_WORKER_WAIT_WORK',
        'PREEMPTIVE_OS_FLUSHFILEBUFFERS','PREEMPTIVE_XE_GETTARGETSTATE','PVS_PREALLOCATE',
        'PWAIT_ALL_COMPONENTS_INITIALIZED','PWAIT_DIRECTLOGCONSUMER_GETNEXT',
        'PWAIT_EXTENSIBILITY_CLEANUP_TASK','QDS_ASYNC_QUEUE','QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP',
        'QDS_PERSIST_TASK_MAIN_LOOP_SLEEP','QDS_SHUTDOWN_QUEUE','REDO_THREAD_PENDING_WORK',
        'REQUEST_FOR_DEADLOCK_SEARCH','RESOURCE_QUEUE','SERVER_IDLE_CHECK','SLEEP_BPOOL_FLUSH',
        'SLEEP_DBSTARTUP','SLEEP_DCOMSTARTUP','SLEEP_MASTERDBREADY','SLEEP_MASTERMDREADY',
        'SLEEP_MASTERUPGRADED','SLEEP_MSDBSTARTUP','SLEEP_SYSTEMTASK','SLEEP_TASK',
        'SLEEP_TEMPDBSTARTUP','SNI_HTTP_ACCEPT','SOS_WORK_DISPATCHER','SP_SERVER_DIAGNOSTICS_SLEEP',
        'SQLTRACE_BUFFER_FLUSH','SQLTRACE_INCREMENTAL_FLUSH_SLEEP','SQLTRACE_WAIT_ENTRIES',
        'UCS_SESSION_REGISTRATION','VDI_CLIENT_OTHER','WAIT_FOR_RESULTS','WAITFOR',
        'WAITFOR_TASKSHUTDOWN','WAIT_XTP_CKPT_CLOSE','WAIT_XTP_HOST_WAIT',
        'WAIT_XTP_OFFLINE_CKPT_NEW_LOG','WAIT_XTP_RECOVERY','XE_BUFFERMGR_ALLPROCESSED_EVENT',
        'XE_DISPATCHER_JOIN','XE_DISPATCHER_WAIT','XE_LIVE_TARGET_TVF','XE_TIMER_EVENT',
        'STARTUP_DEPENDENCY_MANAGER','SOS_WORKER_MIGRATION','BROKER_DISPATCHER',
        'AZURE_IMDS_VERSIONS','PREEMPTIVE_XE_CALLBACKEXECUTE','PREEMPTIVE_OS_QUERYREGISTRY',
        'PREEMPTIVE_HADR_LEASE_MECHANISM','PREEMPTIVE_SP_SERVER_DIAGNOSTICS','XE_FILE_TARGET_TVF',
        'SOS_WORK_DISPATCHER','QDS_ASYNC_PERSIST_TASK_START','SLEEP_PHYSMASTERDBREADY')
      AND wait_type NOT LIKE 'BACKUP%'          -- backup activity, not query workload
    ORDER BY wait_time_ms DESC;
GO

-- ---------------------------------------------------------------------------
-- 11. SCAN vs SEEK DOMINANCE (heap / clustered index, tables > 5000 rows)
-- ---------------------------------------------------------------------------
SELECT TOP (15)
    'scan_dominance' AS section,
    OBJECT_SCHEMA_NAME(us.object_id) AS schema_name,
    OBJECT_NAME(us.object_id) AS table_name,
    us.user_scans,
    us.user_seeks,
    us.user_lookups,
    CAST(100.0 * us.user_scans / NULLIF(us.user_scans + us.user_seeks, 0) AS decimal(5,1)) AS scan_pct,
    (SELECT SUM(ps.row_count) FROM sys.dm_db_partition_stats ps
     WHERE ps.object_id = us.object_id AND ps.index_id IN (0, 1)) AS row_count
FROM sys.dm_db_index_usage_stats us
JOIN sys.objects o ON o.object_id = us.object_id
WHERE us.database_id = DB_ID()
  AND o.type = 'U' AND o.is_ms_shipped = 0
  AND us.index_id IN (0, 1)
  AND us.user_scans > 0
  AND (us.user_seeks = 0 OR us.user_scans > us.user_seeks)
  AND (SELECT SUM(ps.row_count) FROM sys.dm_db_partition_stats ps
       WHERE ps.object_id = us.object_id AND ps.index_id IN (0, 1)) > 5000
ORDER BY us.user_scans DESC;
GO

-- ---------------------------------------------------------------------------
-- 12. CONFIGURATION REVIEW (read-only — changes are out of scope)
-- ---------------------------------------------------------------------------
IF CAST(SERVERPROPERTY('EngineEdition') AS int) <> 5
    SELECT
        'config_review' AS section,
        name AS setting_name,
        CAST(value_in_use AS bigint) AS value_in_use,
        CASE name
            WHEN 'max server memory (MB)' THEN 'Default 2147483647 = unlimited; leave headroom for the OS'
            WHEN 'max degree of parallelism' THEN '0 = all cores; commonly capped per NUMA node'
            WHEN 'cost threshold for parallelism' THEN 'Default 5 is low for modern hardware'
            WHEN 'optimize for ad hoc workloads' THEN '1 reduces plan cache bloat from single-use plans'
            ELSE ''
        END AS guidance,
        'Server configuration — outside this skill''s scope; report to the infrastructure owner' AS scope_note
    FROM sys.configurations
    WHERE name IN ('max server memory (MB)', 'max degree of parallelism',
                   'cost threshold for parallelism', 'optimize for ad hoc workloads')
    ORDER BY name;

SELECT
    'database_scoped_config' AS section,
    name AS setting_name,
    CAST(value AS nvarchar(100)) AS value,
    CAST(value_for_secondary AS nvarchar(100)) AS value_for_secondary,
    'Database configuration — outside this skill''s scope' AS scope_note
FROM sys.database_scoped_configurations
WHERE name IN ('MAXDOP', 'LEGACY_CARDINALITY_ESTIMATION', 'PARAMETER_SNIFFING',
               'QUERY_OPTIMIZER_HOTFIXES', 'PARAMETER_SENSITIVE_PLAN_OPTIMIZATION')
ORDER BY name;
GO

-- ---------------------------------------------------------------------------
-- 13. SUGGESTED VIEW CANDIDATES
-- ---------------------------------------------------------------------------
-- Frequently executed JOIN statements that could be abstracted into views for
-- simplicity, consistency and access control (not a performance fix by itself).
;WITH qs AS (
    SELECT q.*,
           SUBSTRING(st.text, (q.statement_start_offset / 2) + 1,
               ((CASE q.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
                 ELSE q.statement_end_offset END - q.statement_start_offset) / 2) + 1) AS statement_text
    FROM sys.dm_exec_query_stats q
    CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) st
    CROSS APPLY (SELECT CAST(pa.value AS int) AS dbid
                 FROM sys.dm_exec_plan_attributes(q.plan_handle) pa
                 WHERE pa.attribute = 'dbid') a
    WHERE a.dbid = DB_ID()
      AND st.text NOT LIKE '%''% AS section%'  -- exclude this skill's own diagnostic queries
)
SELECT TOP (10)
    'view_candidates' AS section,
    REPLACE(REPLACE(LEFT(statement_text, 300), CHAR(13), ' '), CHAR(10), ' ') AS query_pattern,
    execution_count AS calls,
    CAST(total_elapsed_time / 1000.0 / execution_count AS decimal(18,2)) AS avg_elapsed_ms,
    CAST(total_elapsed_time / 1000.0 AS decimal(18,1)) AS total_elapsed_ms
FROM qs
WHERE statement_text LIKE '%JOIN%'
  AND execution_count > 50
ORDER BY execution_count DESC;
GO
