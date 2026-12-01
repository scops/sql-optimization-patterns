-- =============================================================================
-- SQL Server Health Check (L0 — read-only, environment-dependent coverage)
-- =============================================================================
-- Produces a structured diagnostic snapshot of database health.
-- Run as a monitoring/read-only role in the context of the TARGET database
-- (e.g. sqlcmd -d <db>). No writes, no DDL, no temp tables, no side effects.
-- Requires SQL Server 2016+ (Query Store sections) or Azure SQL Database.
-- Server-level DMVs need VIEW SERVER STATE (VIEW DATABASE STATE on Azure SQL
-- Database); reduced-privilege roles see partial results — treat missing
-- sections as a coverage limitation, not as proof that the system is healthy.
--
-- Batches are separated by GO so a section that fails (permissions, version,
-- Azure) does not abort the rest. GO is a client (sqlcmd/SSMS) separator, not
-- T-SQL: an MCP tool or driver must send each batch between GO lines separately.
--
-- Sections:
--   1. Engine Info & Edition Capabilities
--   2. Database Options & Query Store
--   3. Database Files & Log Space
--   4. Connections
--   5. Table Sizes & Heaps
--   6. Memory Pressure Indicators
--   7. Statistics Freshness
--   8. Long-Running Requests, Open Transactions & Blocking
--   9. Replica / High-Availability Status (if applicable)
-- =============================================================================
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;                         -- required by XML methods; the classic sqlcmd defaults to OFF
SET LOCK_TIMEOUT 5000;                            -- never queue behind in-flight DDL
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; -- point-in-time metadata, no blocking
GO

-- ---------------------------------------------------------------------------
-- 1. ENGINE INFO & EDITION CAPABILITIES
-- ---------------------------------------------------------------------------
-- engine_edition: 2 = Standard (incl. Standard Developer), 3 = Enterprise
-- (incl. Developer / Enterprise Developer / Evaluation), 4 = Express,
-- 5 = Azure SQL Database, 8 = Azure SQL Managed Instance.
-- online_index_ops drives what the protocol may propose: ONLINE = ON and
-- RESUMABLE = ON are only proposed when it is 'available'.
SELECT
    'engine_info' AS section,
    CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(32)) AS product_version,
    CAST(SERVERPROPERTY('ProductMajorVersion') AS nvarchar(8)) AS major_version,
    CAST(SERVERPROPERTY('ProductLevel') AS nvarchar(32)) AS product_level,
    CAST(SERVERPROPERTY('ProductUpdateLevel') AS nvarchar(32)) AS update_level,
    CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition,
    CAST(SERVERPROPERTY('EngineEdition') AS int) AS engine_edition,
    CASE CAST(SERVERPROPERTY('EngineEdition') AS int)
        WHEN 2 THEN 'Standard'
        WHEN 3 THEN 'Enterprise'
        WHEN 4 THEN 'Express'
        WHEN 5 THEN 'Azure SQL Database'
        WHEN 8 THEN 'Azure SQL Managed Instance'
        ELSE 'UNSUPPORTED by these scripts'
    END AS engine_edition_desc,
    CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS int) IN (3, 5, 8)
         THEN 'available'
         ELSE 'NOT AVAILABLE (do not propose ONLINE/RESUMABLE index operations)'
    END AS online_index_ops,
    DB_NAME() AS current_db,
    SUSER_SNAME() AS connected_as,
    USER_NAME() AS database_user,
    IS_SRVROLEMEMBER('sysadmin') AS is_sysadmin,
    IS_ROLEMEMBER('db_owner') AS is_db_owner,
    HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'ALTER') AS can_alter_database,
    HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'SHOWPLAN') AS can_showplan,
    HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW SERVER STATE') AS has_view_server_state,
    CAST(SERVERPROPERTY('Collation') AS nvarchar(128)) AS server_collation;

SELECT
    'server_uptime' AS section,
    sqlserver_start_time,
    DATEDIFF(HOUR, sqlserver_start_time, SYSDATETIME()) AS uptime_hours,
    'Plan cache, index usage and missing-index DMVs only cover this window' AS note
FROM sys.dm_os_sys_info;
GO

-- ---------------------------------------------------------------------------
-- 2. DATABASE OPTIONS & QUERY STORE
-- ---------------------------------------------------------------------------
SELECT
    'database_options' AS section,
    d.name AS database_name,
    d.compatibility_level,
    CAST(DATABASEPROPERTYEX(d.name, 'Updateability') AS nvarchar(20)) AS updateability,
    d.is_read_only,
    d.state_desc,
    d.user_access_desc,
    d.recovery_model_desc,
    d.collation_name,
    d.is_read_committed_snapshot_on,
    d.snapshot_isolation_state_desc,
    d.is_auto_create_stats_on,
    d.is_auto_update_stats_on,
    d.is_auto_update_stats_async_on,
    d.page_verify_option_desc,
    d.is_query_store_on,
    d.log_reuse_wait_desc,
    CASE WHEN d.compatibility_level < 110
         THEN 'REVIEW: compat < 110 — STRING_AGG ... WITHIN GROUP, TRY_CONVERT unavailable; legacy CE (70)'
         WHEN d.compatibility_level < 120
         THEN 'REVIEW: legacy cardinality estimator (CE 70)'
         WHEN d.compatibility_level < 130
         THEN 'REVIEW: STRING_SPLIT/OPENJSON unavailable (need 130)'
         ELSE 'ok'
    END AS compat_note
FROM sys.databases d
WHERE d.database_id = DB_ID();

SELECT
    'query_store_status' AS section,
    actual_state_desc,
    desired_state_desc,
    readonly_reason,
    current_storage_size_mb,
    max_storage_size_mb,
    query_capture_mode_desc,
    stale_query_threshold_days,
    CASE
        WHEN actual_state_desc = 'OFF' THEN 'Query Store off: only the plan cache (lost on restart) is available'
        WHEN actual_state_desc = 'READ_ONLY' THEN 'REVIEW: Query Store is read-only (see readonly_reason) — no new data captured'
        ELSE 'ok'
    END AS note
FROM sys.database_query_store_options;
GO

-- ---------------------------------------------------------------------------
-- 3. DATABASE FILES & LOG SPACE
-- ---------------------------------------------------------------------------
SELECT
    'database_files' AS section,
    name AS logical_name,
    type_desc,
    CAST(size / 128.0 AS decimal(18,2)) AS size_mb,
    CAST(FILEPROPERTY(name, 'SpaceUsed') / 128.0 AS decimal(18,2)) AS used_mb,
    CAST((size - FILEPROPERTY(name, 'SpaceUsed')) / 128.0 AS decimal(18,2)) AS free_mb,
    CASE WHEN is_percent_growth = 1
         THEN CAST(growth AS varchar(10)) + '%'
         ELSE CAST(CAST(growth / 128.0 AS decimal(18,2)) AS varchar(20)) + ' MB' END AS growth,
    CASE WHEN max_size = -1 THEN 'unlimited'
         ELSE CAST(CAST(max_size / 128.0 AS decimal(18,2)) AS varchar(20)) + ' MB' END AS max_size,
    CASE WHEN is_percent_growth = 1 THEN 'REVIEW: percent growth — prefer fixed MB growth'
         ELSE 'ok' END AS note
FROM sys.database_files;

SELECT
    'log_space' AS section,
    CAST(total_log_size_in_bytes / 1048576.0 AS decimal(18,2)) AS log_size_mb,
    CAST(used_log_space_in_bytes / 1048576.0 AS decimal(18,2)) AS used_log_mb,
    CAST(used_log_space_in_percent AS decimal(5,2)) AS used_log_pct,
    (SELECT log_reuse_wait_desc FROM sys.databases WHERE database_id = DB_ID()) AS log_reuse_wait
FROM sys.dm_db_log_space_usage;
GO

-- ---------------------------------------------------------------------------
-- 4. CONNECTIONS
-- ---------------------------------------------------------------------------
SELECT
    'connection_status' AS section,
    COUNT(*) AS sessions_in_db,
    SUM(CASE WHEN s.status = 'running' THEN 1 ELSE 0 END) AS running,
    SUM(CASE WHEN s.status = 'sleeping' THEN 1 ELSE 0 END) AS sleeping,
    SUM(CASE WHEN s.open_transaction_count > 0 THEN 1 ELSE 0 END) AS with_open_tran,
    (SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE is_user_process = 1) AS user_sessions_instance,
    @@MAX_CONNECTIONS AS max_connections
FROM sys.dm_exec_sessions s
WHERE s.is_user_process = 1
  AND s.database_id = DB_ID();
GO

-- ---------------------------------------------------------------------------
-- 5. TABLE SIZES & HEAPS
-- ---------------------------------------------------------------------------
-- Top 20 tables by reserved space (data + indexes).
SELECT TOP (20)
    'table_sizes' AS section,
    SCHEMA_NAME(o.schema_id) AS schema_name,
    o.name AS table_name,
    SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END) AS row_count,
    CAST(SUM(ps.reserved_page_count) / 128.0 AS decimal(18,2)) AS reserved_mb,
    CAST(SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.reserved_page_count ELSE 0 END) / 128.0 AS decimal(18,2)) AS data_mb,
    CAST(SUM(CASE WHEN ps.index_id > 1 THEN ps.reserved_page_count ELSE 0 END) / 128.0 AS decimal(18,2)) AS nonclustered_mb,
    MAX(CASE WHEN ps.index_id = 0 THEN 1 ELSE 0 END) AS is_heap
FROM sys.dm_db_partition_stats ps
JOIN sys.objects o ON o.object_id = ps.object_id
WHERE o.type = 'U' AND o.is_ms_shipped = 0
GROUP BY o.schema_id, o.name
ORDER BY SUM(ps.reserved_page_count) DESC;
GO

-- ---------------------------------------------------------------------------
-- 6. MEMORY PRESSURE INDICATORS
-- ---------------------------------------------------------------------------
-- Instance-wide counters (max server memory itself is out of this skill's scope).
SELECT
    'memory_counters' AS section,
    RTRIM(object_name) AS counter_object,
    RTRIM(counter_name) AS counter_name,
    cntr_value,
    CASE
        WHEN counter_name LIKE 'Page life expectancy%' AND cntr_value < 300
        THEN 'REVIEW: low page life expectancy — buffer pool churn'
        WHEN counter_name LIKE 'Memory Grants Pending%' AND cntr_value > 0
        THEN 'REVIEW: queries waiting for workspace memory'
        ELSE 'ok'
    END AS note
FROM sys.dm_os_performance_counters
WHERE (object_name LIKE '%Buffer Manager%' AND counter_name LIKE 'Page life expectancy%')
   OR (object_name LIKE '%Memory Manager%' AND counter_name IN ('Memory Grants Pending', 'Memory Grants Outstanding'));
GO

-- ---------------------------------------------------------------------------
-- 7. STATISTICS FRESHNESS
-- ---------------------------------------------------------------------------
-- Statistics with many modifications since last update (>20% of rows, >1000 mods)
-- or never updated on a table with more than 1000 rows (statistics that were
-- never built on tiny tables are noise). UPDATE STATISTICS is NOT L0 (see SKILL.md).
SELECT
    'stale_stats' AS section,
    SCHEMA_NAME(o.schema_id) AS schema_name,
    o.name AS table_name,
    s.name AS stats_name,
    s.auto_created,
    sp.last_updated,
    sp.rows,
    sp.rows_sampled,
    sp.modification_counter,
    CASE WHEN sp.rows > 0
         THEN CAST(100.0 * sp.modification_counter / sp.rows AS decimal(9,1))
         ELSE NULL END AS mod_pct
FROM sys.stats s
JOIN sys.objects o ON o.object_id = s.object_id
OUTER APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
WHERE o.type = 'U' AND o.is_ms_shipped = 0
  AND ((sp.last_updated IS NULL
        AND (SELECT SUM(ps.row_count) FROM sys.dm_db_partition_stats ps
             WHERE ps.object_id = o.object_id AND ps.index_id IN (0, 1)) > 1000)
       OR (sp.modification_counter > 1000
           AND sp.modification_counter > 0.2 * sp.rows))
ORDER BY sp.modification_counter DESC;
GO

-- ---------------------------------------------------------------------------
-- 8. LONG-RUNNING REQUESTS, OPEN TRANSACTIONS & BLOCKING
-- ---------------------------------------------------------------------------
-- Requests running > 30 seconds in this database
SELECT
    'long_running_requests' AS section,
    r.session_id,
    s.login_name,
    s.host_name,
    s.program_name,
    r.status,
    r.command,
    r.total_elapsed_time / 1000 AS elapsed_sec,
    r.wait_type,
    r.blocking_session_id,
    REPLACE(REPLACE(LEFT(t.text, 200), CHAR(13), ' '), CHAR(10), ' ') AS query_preview
FROM sys.dm_exec_requests r
JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t
WHERE s.is_user_process = 1
  AND r.session_id <> @@SPID
  AND r.database_id = DB_ID()
  AND r.total_elapsed_time > 30000
ORDER BY r.total_elapsed_time DESC;

-- Sleeping sessions holding an open transaction > 1 minute ("idle in transaction")
SELECT
    'idle_open_transactions' AS section,
    s.session_id,
    s.login_name,
    s.host_name,
    s.program_name,
    at.transaction_begin_time,
    DATEDIFF(SECOND, at.transaction_begin_time, SYSDATETIME()) AS open_sec,
    REPLACE(REPLACE(LEFT(t.text, 200), CHAR(13), ' '), CHAR(10), ' ') AS last_query
FROM sys.dm_exec_sessions s
JOIN sys.dm_tran_session_transactions st ON st.session_id = s.session_id
JOIN sys.dm_tran_active_transactions at ON at.transaction_id = st.transaction_id
LEFT JOIN sys.dm_exec_connections c ON c.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) t
WHERE s.is_user_process = 1
  AND s.status = 'sleeping'
  AND s.session_id <> @@SPID
  AND s.database_id = DB_ID()
  AND at.transaction_begin_time < DATEADD(MINUTE, -1, SYSDATETIME())
ORDER BY at.transaction_begin_time;

-- Blocked requests and their blockers
SELECT
    'blocked_requests' AS section,
    r.session_id AS blocked_session,
    r.wait_type,
    r.wait_time / 1000 AS wait_sec,
    r.wait_resource,
    REPLACE(REPLACE(LEFT(bt.text, 150), CHAR(13), ' '), CHAR(10), ' ') AS blocked_query,
    r.blocking_session_id AS blocking_session,
    bs.status AS blocking_status,
    REPLACE(REPLACE(LEFT(kt.text, 150), CHAR(13), ' '), CHAR(10), ' ') AS blocking_last_query
FROM sys.dm_exec_requests r
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) bt
LEFT JOIN sys.dm_exec_sessions bs ON bs.session_id = r.blocking_session_id
LEFT JOIN sys.dm_exec_connections bc ON bc.session_id = r.blocking_session_id
OUTER APPLY sys.dm_exec_sql_text(bc.most_recent_sql_handle) kt
WHERE r.blocking_session_id <> 0
  AND r.session_id <> @@SPID
ORDER BY r.wait_time DESC;
GO

-- ---------------------------------------------------------------------------
-- 9. REPLICA / HIGH-AVAILABILITY STATUS (if applicable)
-- ---------------------------------------------------------------------------
-- updateability = READ_ONLY (section 2) also covers readable AG secondaries,
-- log-shipping standby, Azure geo-secondaries and read scale-out connections.
IF EXISTS (SELECT 1 FROM sys.dm_hadr_database_replica_states
           WHERE database_id = DB_ID() AND is_local = 1)
    SELECT
        'availability_group' AS section,
        ag.name AS ag_name,
        drs.is_primary_replica,
        drs.synchronization_state_desc,
        drs.synchronization_health_desc,
        drs.is_suspended,
        drs.log_send_queue_size AS log_send_queue_kb,
        drs.redo_queue_size AS redo_queue_kb,
        drs.last_commit_time
    FROM sys.dm_hadr_database_replica_states drs
    LEFT JOIN sys.availability_groups ag ON ag.group_id = drs.group_id
    WHERE drs.database_id = DB_ID() AND drs.is_local = 1;
ELSE
    SELECT
        'availability_group' AS section,
        'Database is not part of an availability group on this replica (or VIEW SERVER STATE is missing).' AS note;

IF CAST(SERVERPROPERTY('EngineEdition') AS int) = 5
    EXEC sys.sp_executesql N'
    SELECT ''geo_replication'' AS section, partner_server, partner_database,
           role_desc, replication_state_desc, replication_lag_sec, last_replication
    FROM sys.dm_geo_replication_link_status;';
GO
