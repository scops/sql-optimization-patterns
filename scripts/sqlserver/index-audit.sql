-- =============================================================================
-- SQL Server Index Audit (L0 — read-only, heuristic review aid)
-- =============================================================================
-- Comprehensive index analysis: unused, duplicate, overlapping, unindexed
-- foreign keys, missing-index DMV suggestions, heaps, fragmentation and write
-- overhead. Run in the context of the TARGET database.
-- Requires SQL Server 2016+ or Azure SQL Database; usage and missing-index
-- DMVs need VIEW SERVER STATE (VIEW DATABASE STATE on Azure SQL Database).
--
-- IMPORTANT:
--   * Usage and missing-index DMVs are reset on instance restart, when the
--     database goes offline/is detached, and (on some builds) by index rebuild.
--     Check usage_stats_window before calling any index "unused".
--   * Missing-index suggestions are NAIVE: they ignore write cost, existing and
--     overlapping indexes, and key column order. Never apply them as-is.
--   * Duplicate/overlap sections are coarse; review uniqueness, filters,
--     included columns and constraint usage before recommending removal.
--   * candidate_ddl columns are review text only (L2/L3) — nothing is executed.
--     ONLINE = ON appears only when the edition supports online index operations.
--   * Section 10 calls sys.dm_db_index_physical_stats in LIMITED mode, which
--     still reads the upper index levels of every index: expect I/O on large
--     databases.
--
-- Batches are separated by GO (client separator, not T-SQL): an MCP tool or
-- driver must send each batch separately.
--
-- Sections:
--   1. Index Overview (per table)
--   2. Usage Statistics Window
--   3. Unused Indexes (zero reads)
--   4. Rarely Used Indexes
--   5. Duplicate Index Candidates (same key columns)
--   6. Overlapping Index Candidates (key prefix)
--   7. Foreign Keys Without a Supporting Index
--   8. Missing Index DMV Suggestions (naive)
--   9. Heaps
--  10. Fragmentation (LIMITED scan)
--  11. Write-Heavy Tables (index overhead concern)
--  12. Disabled / Hypothetical Indexes & Paused Resumable Operations
--  13. Index Definitions & Sizes
-- =============================================================================
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;                         -- required by XML methods; the classic sqlcmd defaults to OFF
SET LOCK_TIMEOUT 5000;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
GO

-- ---------------------------------------------------------------------------
-- 1. INDEX OVERVIEW (per table)
-- ---------------------------------------------------------------------------
SELECT
    'index_overview' AS section,
    SCHEMA_NAME(o.schema_id) AS schema_name,
    o.name AS table_name,
    (SELECT SUM(ps.row_count) FROM sys.dm_db_partition_stats ps
     WHERE ps.object_id = o.object_id AND ps.index_id IN (0, 1)) AS row_count,
    CAST((SELECT SUM(ps.reserved_page_count) FROM sys.dm_db_partition_stats ps
          WHERE ps.object_id = o.object_id AND ps.index_id IN (0, 1)) / 128.0 AS decimal(18,2)) AS data_mb,
    CAST(ISNULL((SELECT SUM(ps.reserved_page_count) FROM sys.dm_db_partition_stats ps
          WHERE ps.object_id = o.object_id AND ps.index_id > 1), 0) / 128.0 AS decimal(18,2)) AS nonclustered_mb,
    (SELECT COUNT(*) FROM sys.indexes i
     WHERE i.object_id = o.object_id AND i.index_id > 0 AND i.is_hypothetical = 0) AS index_count,
    CASE WHEN EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id = o.object_id AND i.index_id = 0)
         THEN 1 ELSE 0 END AS is_heap,
    (SELECT SUM(us.user_seeks) FROM sys.dm_db_index_usage_stats us
     WHERE us.database_id = DB_ID() AND us.object_id = o.object_id) AS user_seeks,
    (SELECT SUM(us.user_scans) FROM sys.dm_db_index_usage_stats us
     WHERE us.database_id = DB_ID() AND us.object_id = o.object_id) AS user_scans,
    (SELECT SUM(us.user_lookups) FROM sys.dm_db_index_usage_stats us
     WHERE us.database_id = DB_ID() AND us.object_id = o.object_id) AS user_lookups
FROM sys.objects o
WHERE o.type = 'U' AND o.is_ms_shipped = 0
ORDER BY data_mb DESC;
GO

-- ---------------------------------------------------------------------------
-- 2. USAGE STATISTICS WINDOW
-- ---------------------------------------------------------------------------
SELECT
    'usage_stats_window' AS section,
    sqlserver_start_time AS stats_since,
    DATEDIFF(DAY, sqlserver_start_time, SYSDATETIME()) AS days_of_history,
    CASE WHEN DATEDIFF(DAY, sqlserver_start_time, SYSDATETIME()) < 31
         THEN 'REVIEW: less than a full business cycle (monthly/quarterly jobs may be missing) — do not drop on this evidence alone'
         ELSE 'ok' END AS note
FROM sys.dm_os_sys_info;
GO

-- ---------------------------------------------------------------------------
-- 3. UNUSED INDEXES (zero reads since stats window start)
-- ---------------------------------------------------------------------------
-- Nonclustered indexes with no seeks/scans/lookups. Primary keys and unique
-- constraints are excluded; unique indexes are flagged (they may enforce rules).
SELECT
    'unused_indexes' AS section,
    SCHEMA_NAME(o.schema_id) AS schema_name,
    o.name AS table_name,
    i.name AS index_name,
    i.is_unique,
    ISNULL(us.user_updates, 0) AS user_updates,
    us.last_user_update,
    CAST((SELECT SUM(ps.reserved_page_count) FROM sys.dm_db_partition_stats ps
          WHERE ps.object_id = i.object_id AND ps.index_id = i.index_id) / 128.0 AS decimal(18,2)) AS index_mb,
    CASE WHEN i.is_unique = 1 THEN 'REVIEW: unique index — may enforce a business rule'
         ELSE 'candidate for removal review (L3)' END AS note
FROM sys.indexes i
JOIN sys.objects o ON o.object_id = i.object_id
LEFT JOIN sys.dm_db_index_usage_stats us
       ON us.database_id = DB_ID() AND us.object_id = i.object_id AND us.index_id = i.index_id
WHERE o.type = 'U' AND o.is_ms_shipped = 0
  AND i.type_desc = 'NONCLUSTERED'
  AND i.is_primary_key = 0
  AND i.is_unique_constraint = 0
  AND i.is_disabled = 0
  AND i.is_hypothetical = 0
  AND ISNULL(us.user_seeks, 0) + ISNULL(us.user_scans, 0) + ISNULL(us.user_lookups, 0) = 0
ORDER BY ISNULL(us.user_updates, 0) DESC;

SELECT
    'unused_index_total' AS section,
    COUNT(*) AS unused_count,
    SUM(ISNULL(us.user_updates, 0)) AS total_wasted_writes
FROM sys.indexes i
JOIN sys.objects o ON o.object_id = i.object_id
LEFT JOIN sys.dm_db_index_usage_stats us
       ON us.database_id = DB_ID() AND us.object_id = i.object_id AND us.index_id = i.index_id
WHERE o.type = 'U' AND o.is_ms_shipped = 0
  AND i.type_desc = 'NONCLUSTERED'
  AND i.is_primary_key = 0 AND i.is_unique_constraint = 0
  AND i.is_disabled = 0 AND i.is_hypothetical = 0
  AND ISNULL(us.user_seeks, 0) + ISNULL(us.user_scans, 0) + ISNULL(us.user_lookups, 0) = 0;
GO

-- ---------------------------------------------------------------------------
-- 4. RARELY USED INDEXES (1–50 reads, many more writes)
-- ---------------------------------------------------------------------------
SELECT TOP (20)
    'rarely_used_indexes' AS section,
    SCHEMA_NAME(o.schema_id) AS schema_name,
    o.name AS table_name,
    i.name AS index_name,
    us.user_seeks + us.user_scans + us.user_lookups AS total_reads,
    us.user_updates,
    us.last_user_seek,
    us.last_user_scan
FROM sys.dm_db_index_usage_stats us
JOIN sys.indexes i ON i.object_id = us.object_id AND i.index_id = us.index_id
JOIN sys.objects o ON o.object_id = i.object_id
WHERE us.database_id = DB_ID()
  AND o.type = 'U' AND o.is_ms_shipped = 0
  AND i.type_desc = 'NONCLUSTERED'
  AND i.is_primary_key = 0
  AND us.user_seeks + us.user_scans + us.user_lookups BETWEEN 1 AND 50
  AND us.user_updates > 10 * (us.user_seeks + us.user_scans + us.user_lookups)
ORDER BY us.user_updates DESC;
GO

-- ---------------------------------------------------------------------------
-- 5. DUPLICATE INDEX CANDIDATES (heuristic only)
-- ---------------------------------------------------------------------------
-- Same ordered key columns (including sort direction). Included columns,
-- filters and uniqueness are shown so the reviewer can tell true duplicates
-- from indexes that only share keys.
;WITH idx AS (
    SELECT
        i.object_id, i.index_id, i.name, i.is_unique, i.is_primary_key, i.filter_definition,
        STUFF((SELECT ',' + c.name + CASE WHEN ic.is_descending_key = 1 THEN ' DESC' ELSE '' END
               FROM sys.index_columns ic
               JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
               WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
               ORDER BY ic.key_ordinal
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS key_cols,
        ISNULL(STUFF((SELECT ',' + c.name
               FROM sys.index_columns ic
               JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
               WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1
               ORDER BY c.name
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, ''), '') AS include_cols
    FROM sys.indexes i
    JOIN sys.objects o ON o.object_id = i.object_id
    WHERE o.type = 'U' AND o.is_ms_shipped = 0
      AND i.type IN (1, 2) AND i.is_hypothetical = 0
)
SELECT
    'duplicate_indexes' AS section,
    OBJECT_SCHEMA_NAME(a.object_id) AS schema_name,
    OBJECT_NAME(a.object_id) AS table_name,
    a.name AS index_a,
    b.name AS index_b,
    a.key_cols,
    a.include_cols AS include_a,
    b.include_cols AS include_b,
    a.filter_definition AS filter_a,
    b.filter_definition AS filter_b,
    CASE
        WHEN a.include_cols = b.include_cols
             AND ISNULL(a.filter_definition, '') = ISNULL(b.filter_definition, '')
             AND a.is_unique = b.is_unique
        THEN 'EXACT duplicate (keys, includes, filter, uniqueness)'
        ELSE 'same keys — review includes/filter/uniqueness'
    END AS match_type
FROM idx a
JOIN idx b ON a.object_id = b.object_id
          AND a.index_id < b.index_id
          AND a.key_cols = b.key_cols
ORDER BY table_name, index_a;
GO

-- ---------------------------------------------------------------------------
-- 6. OVERLAPPING INDEX CANDIDATES (heuristic only)
-- ---------------------------------------------------------------------------
-- Example: IX(a) may be redundant if IX(a, b) exists — confirm filters,
-- includes and workload before recommending removal.
;WITH idx AS (
    SELECT
        i.object_id, i.index_id, i.name, i.is_unique, i.is_primary_key,
        STUFF((SELECT ',' + c.name + CASE WHEN ic.is_descending_key = 1 THEN ' DESC' ELSE '' END
               FROM sys.index_columns ic
               JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
               WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
               ORDER BY ic.key_ordinal
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS key_cols
    FROM sys.indexes i
    JOIN sys.objects o ON o.object_id = i.object_id
    WHERE o.type = 'U' AND o.is_ms_shipped = 0
      AND i.type IN (1, 2) AND i.is_hypothetical = 0
)
SELECT
    'overlapping_indexes' AS section,
    OBJECT_SCHEMA_NAME(a.object_id) AS schema_name,
    OBJECT_NAME(a.object_id) AS table_name,
    a.name AS shorter_index,
    a.key_cols AS shorter_keys,
    b.name AS longer_index,
    b.key_cols AS longer_keys
FROM idx a
JOIN idx b ON a.object_id = b.object_id
          AND a.index_id <> b.index_id
          AND b.key_cols LIKE a.key_cols + ',%'
WHERE a.is_unique = 0 AND a.is_primary_key = 0
ORDER BY table_name, shorter_index;
GO

-- ---------------------------------------------------------------------------
-- 7. FOREIGN KEYS WITHOUT A SUPPORTING INDEX
-- ---------------------------------------------------------------------------
-- SQL Server does not index FK columns automatically. Without an index whose
-- leading key columns match the FK, joins on the FK scan the child table and
-- every DELETE/UPDATE of a parent key scans it too (and may escalate locks).
;WITH fk AS (
    SELECT
        f.object_id AS fk_id, f.name AS fk_name, f.parent_object_id, f.referenced_object_id,
        STUFF((SELECT ',' + c.name
               FROM sys.foreign_key_columns fc
               JOIN sys.columns c ON c.object_id = fc.parent_object_id AND c.column_id = fc.parent_column_id
               WHERE fc.constraint_object_id = f.object_id
               ORDER BY fc.constraint_column_id
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS fk_cols,
        -- Same list with each name quoted, for the generated DDL
        STUFF((SELECT ', ' + QUOTENAME(c.name)
               FROM sys.foreign_key_columns fc
               JOIN sys.columns c ON c.object_id = fc.parent_object_id AND c.column_id = fc.parent_column_id
               WHERE fc.constraint_object_id = f.object_id
               ORDER BY fc.constraint_column_id
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, '') AS fk_cols_quoted
    FROM sys.foreign_keys f
    WHERE f.is_ms_shipped = 0
),
idx AS (
    SELECT
        i.object_id,
        STUFF((SELECT ',' + c.name
               FROM sys.index_columns ic
               JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
               WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
               ORDER BY ic.key_ordinal
               FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS key_cols
    FROM sys.indexes i
    WHERE i.type IN (1, 2) AND i.is_disabled = 0 AND i.is_hypothetical = 0
      AND i.has_filter = 0
)
SELECT
    'fk_without_index' AS section,
    OBJECT_SCHEMA_NAME(fk.parent_object_id) AS schema_name,
    OBJECT_NAME(fk.parent_object_id) AS table_name,
    fk.fk_name,
    fk.fk_cols,
    OBJECT_NAME(fk.referenced_object_id) AS referenced_table,
    (SELECT SUM(ps.row_count) FROM sys.dm_db_partition_stats ps
     WHERE ps.object_id = fk.parent_object_id AND ps.index_id IN (0, 1)) AS child_rows,
    'CREATE INDEX ' + QUOTENAME('IX_' + OBJECT_NAME(fk.parent_object_id) + '_' + REPLACE(fk.fk_cols, ',', '_'))
        + ' ON ' + QUOTENAME(OBJECT_SCHEMA_NAME(fk.parent_object_id)) + '.' + QUOTENAME(OBJECT_NAME(fk.parent_object_id))
        + ' (' + fk.fk_cols_quoted + ')'
        + CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS int) IN (3, 5, 8)
               THEN ' WITH (ONLINE = ON)'
               ELSE ' -- offline build: blocks writes on this edition, schedule a window'
          END AS candidate_ddl,
    'L2 review candidate — check write pressure and overlap first' AS note
FROM fk
WHERE NOT EXISTS (
    SELECT 1 FROM idx
    WHERE idx.object_id = fk.parent_object_id
      AND (idx.key_cols = fk.fk_cols OR idx.key_cols LIKE fk.fk_cols + ',%')
)
ORDER BY child_rows DESC;
GO

-- ---------------------------------------------------------------------------
-- 8. MISSING INDEX DMV SUGGESTIONS (NAIVE — never apply as-is)
-- ---------------------------------------------------------------------------
-- The optimizer records these per query compilation. They ignore write cost,
-- existing/overlapping indexes and the best key column order (equality columns
-- are listed in table column order, not by selectivity). Use them only as a
-- hint for Phase 2/3 analysis.
SELECT TOP (25)
    'missing_index_suggestions' AS section,
    OBJECT_SCHEMA_NAME(d.object_id) AS schema_name,
    OBJECT_NAME(d.object_id) AS table_name,
    d.equality_columns,
    d.inequality_columns,
    d.included_columns,
    s.user_seeks,
    s.user_scans,
    CAST(s.avg_total_user_cost AS decimal(18,2)) AS avg_query_cost,
    CAST(s.avg_user_impact AS decimal(5,1)) AS avg_impact_pct,
    CAST(s.avg_total_user_cost * s.avg_user_impact * (s.user_seeks + s.user_scans) AS decimal(18,0)) AS improvement_score,
    s.last_user_seek,
    'NAIVE: ignores writes, overlap and column order — never apply as-is' AS warning
FROM sys.dm_db_missing_index_details d
JOIN sys.dm_db_missing_index_groups g ON g.index_handle = d.index_handle
JOIN sys.dm_db_missing_index_group_stats s ON s.group_handle = g.index_group_handle
WHERE d.database_id = DB_ID()
ORDER BY improvement_score DESC;
GO

-- ---------------------------------------------------------------------------
-- 9. HEAPS (tables without a clustered index)
-- ---------------------------------------------------------------------------
-- Empty heaps (for example staging tables between loads) are not listed.
SELECT
    'heaps' AS section,
    SCHEMA_NAME(o.schema_id) AS schema_name,
    o.name AS table_name,
    (SELECT SUM(ps.row_count) FROM sys.dm_db_partition_stats ps
     WHERE ps.object_id = o.object_id AND ps.index_id = 0) AS row_count,
    CAST((SELECT SUM(ps.reserved_page_count) FROM sys.dm_db_partition_stats ps
          WHERE ps.object_id = o.object_id AND ps.index_id = 0) / 128.0 AS decimal(18,2)) AS heap_mb,
    us.user_scans,
    us.user_updates,
    'REVIEW: heaps suffer forwarded records and full scans; a clustered index is L3 (rebuilds the table)' AS note
FROM sys.objects o
JOIN sys.indexes i ON i.object_id = o.object_id AND i.index_id = 0
LEFT JOIN sys.dm_db_index_usage_stats us
       ON us.database_id = DB_ID() AND us.object_id = o.object_id AND us.index_id = 0
WHERE o.type = 'U' AND o.is_ms_shipped = 0
  AND EXISTS (SELECT 1 FROM sys.dm_db_partition_stats ps
              WHERE ps.object_id = o.object_id AND ps.index_id = 0 AND ps.row_count > 0)
ORDER BY row_count DESC;
GO

-- ---------------------------------------------------------------------------
-- 10. FRAGMENTATION (LIMITED scan, indexes >= 1000 pages)
-- ---------------------------------------------------------------------------
-- On modern storage, logical fragmentation rarely explains a slow query; fix
-- plans and statistics first. Any maintenance is L3.
SELECT
    'fragmentation' AS section,
    OBJECT_SCHEMA_NAME(ips.object_id) AS schema_name,
    OBJECT_NAME(ips.object_id) AS table_name,
    i.name AS index_name,
    ips.index_type_desc,
    ips.page_count,
    CAST(ips.avg_fragmentation_in_percent AS decimal(5,1)) AS fragmentation_pct,
    CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS int) IN (3, 5, 8)
         THEN 'If justified (L3): ALTER INDEX ... REORGANIZE, or REBUILD WITH (ONLINE = ON)'
         ELSE 'If justified (L3): ALTER INDEX ... REORGANIZE (online), or offline REBUILD in a maintenance window'
    END AS candidate_action
FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') ips
JOIN sys.indexes i ON i.object_id = ips.object_id AND i.index_id = ips.index_id
WHERE ips.page_count >= 1000
  AND ips.avg_fragmentation_in_percent > 30
  AND ips.index_id > 0
ORDER BY ips.page_count DESC;
GO

-- ---------------------------------------------------------------------------
-- 11. WRITE-HEAVY TABLES (index overhead is most costly here)
-- ---------------------------------------------------------------------------
-- Leaf-level row changes on the base table (heap or clustered index) since the
-- metadata was last cached. Every nonclustered index multiplies this cost.
SELECT TOP (15)
    'write_heavy_tables' AS section,
    OBJECT_SCHEMA_NAME(os.object_id) AS schema_name,
    OBJECT_NAME(os.object_id) AS table_name,
    SUM(os.leaf_insert_count) AS inserts,
    SUM(os.leaf_update_count) AS updates,
    SUM(os.leaf_delete_count) AS deletes,
    SUM(os.leaf_insert_count + os.leaf_update_count + os.leaf_delete_count) AS total_writes,
    (SELECT COUNT(*) FROM sys.indexes i
     WHERE i.object_id = os.object_id AND i.index_id > 1 AND i.is_hypothetical = 0) AS nonclustered_count
FROM sys.dm_db_index_operational_stats(DB_ID(), NULL, NULL, NULL) os
JOIN sys.objects o ON o.object_id = os.object_id
WHERE o.type = 'U' AND o.is_ms_shipped = 0
  AND os.index_id IN (0, 1)
GROUP BY os.object_id
HAVING SUM(os.leaf_insert_count + os.leaf_update_count + os.leaf_delete_count) > 1000
ORDER BY total_writes DESC;
GO

-- ---------------------------------------------------------------------------
-- 12. DISABLED / HYPOTHETICAL INDEXES & PAUSED RESUMABLE OPERATIONS
-- ---------------------------------------------------------------------------
SELECT
    'disabled_or_hypothetical_indexes' AS section,
    OBJECT_SCHEMA_NAME(i.object_id) AS schema_name,
    OBJECT_NAME(i.object_id) AS table_name,
    i.name AS index_name,
    i.is_disabled,
    i.is_hypothetical,
    CASE WHEN i.is_hypothetical = 1 THEN 'Leftover from tuning tools — metadata only'
         WHEN i.type = 1 THEN 'REVIEW: disabled CLUSTERED index makes the table unreadable'
         ELSE 'Disabled: not maintained, not used' END AS note
FROM sys.indexes i
JOIN sys.objects o ON o.object_id = i.object_id
WHERE o.is_ms_shipped = 0
  AND (i.is_disabled = 1 OR i.is_hypothetical = 1);

-- sys.index_resumable_operations exists from SQL Server 2017. A PAUSED
-- operation keeps holding space and blocks some DDL on the table.
IF OBJECT_ID('sys.index_resumable_operations') IS NOT NULL
    EXEC sys.sp_executesql N'
    SELECT ''resumable_operations'' AS section,
           OBJECT_SCHEMA_NAME(object_id) AS schema_name,
           OBJECT_NAME(object_id) AS table_name,
           name AS index_name, state_desc, percent_complete,
           start_time, last_pause_time, page_count
    FROM sys.index_resumable_operations;';
ELSE
    SELECT 'resumable_operations' AS section,
           'sys.index_resumable_operations not available (SQL Server 2016)' AS note;
GO

-- ---------------------------------------------------------------------------
-- 13. INDEX DEFINITIONS & SIZES
-- ---------------------------------------------------------------------------
SELECT
    'index_sizes' AS section,
    OBJECT_SCHEMA_NAME(i.object_id) AS schema_name,
    OBJECT_NAME(i.object_id) AS table_name,
    i.name AS index_name,
    i.type_desc,
    CASE WHEN i.is_primary_key = 1 THEN 'PRIMARY KEY'
         WHEN i.is_unique_constraint = 1 THEN 'UNIQUE CONSTRAINT'
         WHEN i.is_unique = 1 THEN 'UNIQUE'
         ELSE 'NON-UNIQUE' END AS uniqueness,
    STUFF((SELECT ',' + c.name + CASE WHEN ic.is_descending_key = 1 THEN ' DESC' ELSE '' END
           FROM sys.index_columns ic
           JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
           WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
           ORDER BY ic.key_ordinal
           FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS key_cols,
    STUFF((SELECT ',' + c.name
           FROM sys.index_columns ic
           JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
           WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1
           ORDER BY c.name
           FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS include_cols,
    i.filter_definition,
    i.fill_factor,
    CAST((SELECT SUM(ps.reserved_page_count) FROM sys.dm_db_partition_stats ps
          WHERE ps.object_id = i.object_id AND ps.index_id = i.index_id) / 128.0 AS decimal(18,2)) AS index_mb
FROM sys.indexes i
JOIN sys.objects o ON o.object_id = i.object_id
WHERE o.type = 'U' AND o.is_ms_shipped = 0
  AND i.index_id > 0 AND i.is_hypothetical = 0
ORDER BY table_name, i.index_id;
GO
