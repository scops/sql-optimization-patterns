-- =============================================================================
-- Executes the SQL Server snippets documented in SKILL.md and references/
-- against SkillTest and asserts the claims made about them.
-- Every failed assertion raises severity 16; the runners use sqlcmd -b.
-- Writes happen only inside transactions that are rolled back.
-- Run:  sqlcmd -S localhost -E -C -b -d SkillTest -i 04-reference-snippets.sql
-- =============================================================================
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;   -- the classic sqlcmd defaults to OFF
SET XACT_ABORT ON;
IF DB_NAME() <> N'SkillTest'
    RAISERROR(N'04-reference-snippets.sql must run in SkillTest.', 16, 1);
GO

DECLARE @lvl int = (SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID());
SELECT 'snippets_compat_level' AS test, @lvl AS compatibility_level;
GO

-- ---------------------------------------------------------------------------
-- T1. Compatibility-level claims (SKILL.md Phase 0 / 4B, fix-patterns.md)
-- ---------------------------------------------------------------------------
DECLARE @lvl int = (SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID());
DECLARE @ok bit;

-- OFFSET/FETCH compiles at every level in scope
BEGIN TRY
    EXEC sys.sp_executesql N'DECLARE @x int; SELECT @x = OrderID FROM dbo.Orders ORDER BY OrderID OFFSET 1 ROWS FETCH NEXT 1 ROWS ONLY;';
    SET @ok = 1;
END TRY BEGIN CATCH SET @ok = 0; END CATCH;
SELECT 'T1_offset_fetch' AS test, @ok AS compiles;
IF @ok = 0 RAISERROR(N'T1: OFFSET/FETCH failed', 16, 1);

-- STRING_AGG without WITHIN GROUP compiles at level 100
BEGIN TRY
    EXEC sys.sp_executesql N'DECLARE @x varchar(100); SELECT @x = STRING_AGG(CAST(OrderID AS varchar(10)), '','') FROM (SELECT TOP (3) OrderID FROM dbo.Orders) t;';
    SET @ok = 1;
END TRY BEGIN CATCH SET @ok = 0; END CATCH;
SELECT 'T1_string_agg_plain' AS test, @ok AS compiles;
IF @ok = 0 RAISERROR(N'T1: plain STRING_AGG failed', 16, 1);

-- STRING_AGG ... WITHIN GROUP needs level >= 110
BEGIN TRY
    EXEC sys.sp_executesql N'DECLARE @x varchar(100); SELECT @x = STRING_AGG(CAST(OrderID AS varchar(10)), '','') WITHIN GROUP (ORDER BY OrderID) FROM (SELECT TOP (3) OrderID FROM dbo.Orders) t;';
    SET @ok = 1;
END TRY BEGIN CATCH SET @ok = 0; END CATCH;
SELECT 'T1_string_agg_within_group' AS test, @ok AS compiles, CASE WHEN @lvl >= 110 THEN 1 ELSE 0 END AS expected;
IF @ok <> CASE WHEN @lvl >= 110 THEN 1 ELSE 0 END RAISERROR(N'T1: STRING_AGG WITHIN GROUP claim does not hold', 16, 1);

-- TRY_CONVERT needs level >= 110
BEGIN TRY
    EXEC sys.sp_executesql N'DECLARE @x int; SELECT @x = TRY_CONVERT(int, ''x'');';
    SET @ok = 1;
END TRY BEGIN CATCH SET @ok = 0; END CATCH;
SELECT 'T1_try_convert' AS test, @ok AS compiles, CASE WHEN @lvl >= 110 THEN 1 ELSE 0 END AS expected;
IF @ok <> CASE WHEN @lvl >= 110 THEN 1 ELSE 0 END RAISERROR(N'T1: TRY_CONVERT claim does not hold', 16, 1);

-- STRING_SPLIT / OPENJSON need level >= 130
BEGIN TRY
    EXEC sys.sp_executesql N'DECLARE @x int; SELECT @x = COUNT(*) FROM STRING_SPLIT(''a,b'', '','');';
    SET @ok = 1;
END TRY BEGIN CATCH SET @ok = 0; END CATCH;
SELECT 'T1_string_split' AS test, @ok AS compiles, CASE WHEN @lvl >= 130 THEN 1 ELSE 0 END AS expected;
IF @ok <> CASE WHEN @lvl >= 130 THEN 1 ELSE 0 END RAISERROR(N'T1: STRING_SPLIT claim does not hold', 16, 1);

BEGIN TRY
    EXEC sys.sp_executesql N'DECLARE @x int; SELECT @x = COUNT(*) FROM OPENJSON(''{"a":1}'');';
    SET @ok = 1;
END TRY BEGIN CATCH SET @ok = 0; END CATCH;
SELECT 'T1_openjson' AS test, @ok AS compiles, CASE WHEN @lvl >= 130 THEN 1 ELSE 0 END AS expected;
IF @ok <> CASE WHEN @lvl >= 130 THEN 1 ELSE 0 END RAISERROR(N'T1: OPENJSON claim does not hold', 16, 1);
GO

-- ---------------------------------------------------------------------------
-- T2. Pagination: OFFSET, ROW_NUMBER and keyset return the same page
-- ---------------------------------------------------------------------------
DECLARE @PageNumber int = 50, @PageSize int = 20, @diff int, @n int;
DECLARE @LastOrderDate datetime2(0), @LastOrderID int;

-- last row of the previous page (what the application would remember)
SELECT @LastOrderDate = OrderDate, @LastOrderID = OrderID
FROM dbo.Orders
ORDER BY OrderDate DESC, OrderID DESC
OFFSET (@PageNumber - 1) * @PageSize - 1 ROWS FETCH NEXT 1 ROWS ONLY;

SELECT @diff = COUNT(*) FROM (
    (SELECT OrderID FROM (SELECT OrderID FROM dbo.Orders ORDER BY OrderDate DESC, OrderID DESC
                          OFFSET (@PageNumber - 1) * @PageSize ROWS FETCH NEXT @PageSize ROWS ONLY) f
     EXCEPT
     SELECT OrderID FROM (SELECT OrderID, ROW_NUMBER() OVER (ORDER BY OrderDate DESC, OrderID DESC) AS rn
                          FROM dbo.Orders) p
     WHERE rn BETWEEN (@PageNumber - 1) * @PageSize + 1 AND @PageNumber * @PageSize)
    UNION ALL
    (SELECT OrderID FROM (SELECT TOP (@PageSize) OrderID FROM dbo.Orders
                          WHERE OrderDate < @LastOrderDate
                             OR (OrderDate = @LastOrderDate AND OrderID < @LastOrderID)
                          ORDER BY OrderDate DESC, OrderID DESC) k
     EXCEPT
     SELECT OrderID FROM (SELECT OrderID FROM dbo.Orders ORDER BY OrderDate DESC, OrderID DESC
                          OFFSET (@PageNumber - 1) * @PageSize ROWS FETCH NEXT @PageSize ROWS ONLY) f)
) d;
SELECT @n = COUNT(*) FROM (SELECT TOP (@PageSize) OrderID FROM dbo.Orders
                           WHERE OrderDate < @LastOrderDate
                              OR (OrderDate = @LastOrderDate AND OrderID < @LastOrderID)
                           ORDER BY OrderDate DESC, OrderID DESC) k;
SELECT 'T2_pagination_equivalence' AS test, @diff AS differing_rows, @n AS keyset_rows;
IF @diff <> 0 OR @n <> @PageSize RAISERROR(N'T2: pagination variants differ', 16, 1);
GO

-- ---------------------------------------------------------------------------
-- T3. SARGable rewrite is equivalent (YEAR() vs range) — 4B methods
-- ---------------------------------------------------------------------------
DECLARE @lvl int = (SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID());
DECLARE @c1 int, @c2 int, @diff int, @h1x char(64), @h2x char(64);
DECLARE @h1s char(64), @h2s char(64);

-- Method 1: counts
SELECT @c1 = COUNT(*) FROM (SELECT OrderID, OrderDate, Total FROM dbo.Orders WHERE YEAR(OrderDate) = 2025) o;
SELECT @c2 = COUNT(*) FROM (SELECT OrderID, OrderDate, Total FROM dbo.Orders
                            WHERE OrderDate >= '2025-01-01' AND OrderDate < '2026-01-01') p;

-- Method 2: multiset EXCEPT both ways
SELECT @diff = COUNT(*) FROM (
    (SELECT OrderID, OrderDate, Total, COUNT(*) AS n
     FROM (SELECT OrderID, OrderDate, Total FROM dbo.Orders WHERE YEAR(OrderDate) = 2025) o
     GROUP BY OrderID, OrderDate, Total
     EXCEPT
     SELECT OrderID, OrderDate, Total, COUNT(*)
     FROM (SELECT OrderID, OrderDate, Total FROM dbo.Orders
           WHERE OrderDate >= '2025-01-01' AND OrderDate < '2026-01-01') p
     GROUP BY OrderID, OrderDate, Total)
    UNION ALL
    (SELECT OrderID, OrderDate, Total, COUNT(*)
     FROM (SELECT OrderID, OrderDate, Total FROM dbo.Orders
           WHERE OrderDate >= '2025-01-01' AND OrderDate < '2026-01-01') p
     GROUP BY OrderID, OrderDate, Total
     EXCEPT
     SELECT OrderID, OrderDate, Total, COUNT(*)
     FROM (SELECT OrderID, OrderDate, Total FROM dbo.Orders WHERE YEAR(OrderDate) = 2025) o
     GROUP BY OrderID, OrderDate, Total)
) d;

-- Method 3: row hash, FOR XML PATH variant (any level, 2016+)
SELECT @h1x = CONVERT(char(64), HASHBYTES('SHA2_256',
         (SELECT row_hash + ','
          FROM (SELECT CONVERT(char(64), HASHBYTES('SHA2_256',
                       ISNULL(CONVERT(nvarchar(4000), OrderID), N'<NULL>') + N'|' +
                       ISNULL(CONVERT(nvarchar(4000), OrderDate, 126), N'<NULL>') + N'|' +
                       ISNULL(CONVERT(nvarchar(4000), Total), N'<NULL>')), 2) AS row_hash
                FROM (SELECT OrderID, OrderDate, Total FROM dbo.Orders WHERE YEAR(OrderDate) = 2025) q) t
          ORDER BY row_hash
          FOR XML PATH(''), TYPE).value('.', 'varchar(max)')), 2);
SELECT @h2x = CONVERT(char(64), HASHBYTES('SHA2_256',
         (SELECT row_hash + ','
          FROM (SELECT CONVERT(char(64), HASHBYTES('SHA2_256',
                       ISNULL(CONVERT(nvarchar(4000), OrderID), N'<NULL>') + N'|' +
                       ISNULL(CONVERT(nvarchar(4000), OrderDate, 126), N'<NULL>') + N'|' +
                       ISNULL(CONVERT(nvarchar(4000), Total), N'<NULL>')), 2) AS row_hash
                FROM (SELECT OrderID, OrderDate, Total FROM dbo.Orders
                      WHERE OrderDate >= '2025-01-01' AND OrderDate < '2026-01-01') q) t
          ORDER BY row_hash
          FOR XML PATH(''), TYPE).value('.', 'varchar(max)')), 2);

-- Method 3: STRING_AGG variant (level >= 110 only; dynamic so level 100 still compiles the batch)
IF @lvl >= 110
BEGIN
    DECLARE @sql nvarchar(max) = N'
    SELECT @h = CONVERT(char(64), HASHBYTES(''SHA2_256'',
             STRING_AGG(CAST(row_hash AS varchar(max)), '','') WITHIN GROUP (ORDER BY row_hash)), 2)
    FROM (SELECT CONVERT(char(64), HASHBYTES(''SHA2_256'',
                 ISNULL(CONVERT(nvarchar(4000), OrderID), N''<NULL>'') + N''|'' +
                 ISNULL(CONVERT(nvarchar(4000), OrderDate, 126), N''<NULL>'') + N''|'' +
                 ISNULL(CONVERT(nvarchar(4000), Total), N''<NULL>'')), 2) AS row_hash
          FROM (<QUERY>) q) t;';
    DECLARE @q1 nvarchar(max) = REPLACE(@sql, N'<QUERY>', N'SELECT OrderID, OrderDate, Total FROM dbo.Orders WHERE YEAR(OrderDate) = 2025');
    DECLARE @q2 nvarchar(max) = REPLACE(@sql, N'<QUERY>', N'SELECT OrderID, OrderDate, Total FROM dbo.Orders WHERE OrderDate >= ''2025-01-01'' AND OrderDate < ''2026-01-01''');
    EXEC sys.sp_executesql @q1, N'@h char(64) OUTPUT', @h = @h1s OUTPUT;
    EXEC sys.sp_executesql @q2, N'@h char(64) OUTPUT', @h = @h2s OUTPUT;
END

SELECT 'T3_semantic_equivalence' AS test, @c1 AS count_orig, @c2 AS count_opt, @diff AS multiset_diff,
       CASE WHEN @h1x = @h2x THEN 1 ELSE 0 END AS forxml_hash_match,
       CASE WHEN @lvl < 110 THEN NULL WHEN @h1s = @h2s THEN 1 ELSE 0 END AS string_agg_hash_match;
IF @c1 <> @c2 OR @c1 = 0 OR @diff <> 0 OR @h1x <> @h2x OR @h1x IS NULL
   OR (@lvl >= 110 AND (@h1s IS NULL OR @h1s <> @h2s))
    RAISERROR(N'T3: 4B verification methods disagree', 16, 1);

-- Negative control: a rewrite that silently drops rows must be caught by the hash
DECLARE @h3x char(64) = CONVERT(char(64), HASHBYTES('SHA2_256',
         (SELECT row_hash + ','
          FROM (SELECT CONVERT(char(64), HASHBYTES('SHA2_256',
                       ISNULL(CONVERT(nvarchar(4000), OrderID), N'<NULL>') + N'|' +
                       ISNULL(CONVERT(nvarchar(4000), OrderDate, 126), N'<NULL>') + N'|' +
                       ISNULL(CONVERT(nvarchar(4000), Total), N'<NULL>')), 2) AS row_hash
                FROM (SELECT OrderID, OrderDate, Total FROM dbo.Orders
                      WHERE YEAR(OrderDate) = 2025 AND OrderID % 1000 <> 0) q) t
          ORDER BY row_hash
          FOR XML PATH(''), TYPE).value('.', 'varchar(max)')), 2);
SELECT 'T3_negative_control' AS test, CASE WHEN @h3x <> @h1x THEN 1 ELSE 0 END AS difference_detected;
IF @h3x = @h1x RAISERROR(N'T3: hash failed to detect a boundary change', 16, 1);
GO

-- ---------------------------------------------------------------------------
-- T4. Implicit conversion: varchar parameter removes PlanAffectingConvert
-- (Query Store drops trailing comments from statement text, so the statements
--  are tagged with a column alias instead of a comment.)
-- ---------------------------------------------------------------------------
EXEC sys.sp_executesql
    N'SELECT CustomerID AS t4_customer FROM dbo.Customers WHERE Email = @Email',
    N'@Email nvarchar(200)', @Email = N'customer42@example.com';
EXEC sys.sp_executesql
    N'SELECT CustomerID AS t4_customer FROM dbo.Customers WHERE Email = @Email',
    N'@Email varchar(200)', @Email = 'customer42@example.com';

-- Query Store captures plans asynchronously: wait (up to 10 s) for both statements
DECLARE @tries int = 0;
WHILE @tries < 20 AND (
    SELECT COUNT(DISTINCT qt.query_text_id)
    FROM sys.query_store_query_text qt
    JOIN sys.query_store_query q ON q.query_text_id = qt.query_text_id
    JOIN sys.query_store_plan p ON p.query_id = q.query_id
    WHERE qt.query_sql_text LIKE '(@Email %varchar(200))%t4[_]customer%') < 2
BEGIN
    WAITFOR DELAY '00:00:00.500';
    SET @tries += 1;
END;

DECLARE @bad int, @good int;
SELECT @bad = MAX(CASE WHEN p.query_plan LIKE '%PlanAffectingConvert%ConvertIssue="Seek Plan"%' THEN 1 ELSE 0 END)
FROM sys.query_store_query_text qt
JOIN sys.query_store_query q ON q.query_text_id = qt.query_text_id
JOIN sys.query_store_plan p ON p.query_id = q.query_id
WHERE qt.query_sql_text LIKE '(@Email nvarchar(200))%t4[_]customer%';
SELECT @good = MAX(CASE WHEN p.query_plan LIKE '%PlanAffectingConvert%ConvertIssue="Seek Plan"%' THEN 1 ELSE 0 END)
FROM sys.query_store_query_text qt
JOIN sys.query_store_query q ON q.query_text_id = qt.query_text_id
JOIN sys.query_store_plan p ON p.query_id = q.query_id
WHERE qt.query_sql_text LIKE '(@Email varchar(200))%t4[_]customer%';
SELECT 'T4_implicit_conversion' AS test, @bad AS nvarchar_param_warning, @good AS varchar_param_warning;
IF ISNULL(@bad, 0) <> 1 OR ISNULL(@good, 1) <> 0
    RAISERROR(N'T4: implicit conversion claim does not hold (or Query Store did not capture)', 16, 1);
GO

-- ---------------------------------------------------------------------------
-- T5. Correlated subquery rewrites and OUTER APPLY
-- ---------------------------------------------------------------------------
DECLARE @diff int;
SELECT @diff = COUNT(*) FROM (
    (SELECT c.CustomerID, (SELECT COUNT(*) FROM dbo.Orders o WHERE o.CustomerID = c.CustomerID) AS n
     FROM dbo.Customers c WHERE c.CustomerID <= 200
     EXCEPT
     SELECT c.CustomerID, COUNT(o.OrderID)
     FROM dbo.Customers c LEFT JOIN dbo.Orders o ON o.CustomerID = c.CustomerID
     WHERE c.CustomerID <= 200 GROUP BY c.CustomerID)
    UNION ALL
    (SELECT c.CustomerID, COUNT(o.OrderID)
     FROM dbo.Customers c LEFT JOIN dbo.Orders o ON o.CustomerID = c.CustomerID
     WHERE c.CustomerID <= 200 GROUP BY c.CustomerID
     EXCEPT
     SELECT c.CustomerID, (SELECT COUNT(*) FROM dbo.Orders o WHERE o.CustomerID = c.CustomerID)
     FROM dbo.Customers c WHERE c.CustomerID <= 200)
) d;

DECLARE @apply_rows int;
SELECT @apply_rows = COUNT(*)
FROM dbo.Customers c
OUTER APPLY (SELECT TOP (1) o.Total, o.OrderDate FROM dbo.Orders o
             WHERE o.CustomerID = c.CustomerID ORDER BY o.OrderDate DESC) latest
WHERE c.CustomerID <= 200;
SELECT 'T5_subquery_rewrite' AS test, @diff AS differing_rows, @apply_rows AS outer_apply_rows;
IF @diff <> 0 OR @apply_rows <> 200 RAISERROR(N'T5: subquery rewrite differs', 16, 1);
GO

-- ---------------------------------------------------------------------------
-- T6. Upsert pattern (UPDLOCK, SERIALIZABLE) — inside a rolled-back transaction
-- ---------------------------------------------------------------------------
DECLARE @CustomerID int = 7, @count int;
BEGIN TRAN;
    UPDATE dbo.CustomerStats WITH (UPDLOCK, SERIALIZABLE)
    SET LoginCount = LoginCount + 1, LastLogin = SYSDATETIME()
    WHERE CustomerID = @CustomerID;
    IF @@ROWCOUNT = 0
        INSERT INTO dbo.CustomerStats (CustomerID, LoginCount, LastLogin)
        VALUES (@CustomerID, 1, SYSDATETIME());

    UPDATE dbo.CustomerStats WITH (UPDLOCK, SERIALIZABLE)
    SET LoginCount = LoginCount + 1, LastLogin = SYSDATETIME()
    WHERE CustomerID = @CustomerID;
    IF @@ROWCOUNT = 0
        INSERT INTO dbo.CustomerStats (CustomerID, LoginCount, LastLogin)
        VALUES (@CustomerID, 1, SYSDATETIME());

    SELECT @count = LoginCount FROM dbo.CustomerStats WHERE CustomerID = @CustomerID;
ROLLBACK;
SELECT 'T6_upsert' AS test, @count AS login_count_after_two_calls,
       (SELECT COUNT(*) FROM dbo.CustomerStats) AS rows_after_rollback, @@TRANCOUNT AS trancount;
IF @count <> 2 OR EXISTS (SELECT 1 FROM dbo.CustomerStats) OR @@TRANCOUNT <> 0
    RAISERROR(N'T6: upsert pattern failed', 16, 1);
GO

-- ---------------------------------------------------------------------------
-- T7. Approximate count from metadata matches COUNT(*) on a quiet table
-- ---------------------------------------------------------------------------
DECLARE @approx bigint, @exact bigint;
SELECT @approx = SUM(row_count) FROM sys.dm_db_partition_stats
WHERE object_id = OBJECT_ID(N'dbo.Orders') AND index_id IN (0, 1);
SELECT @exact = COUNT_BIG(*) FROM dbo.Orders;
SELECT 'T7_approx_count' AS test, @approx AS approx_rows, @exact AS exact_rows;
IF @approx <> @exact RAISERROR(N'T7: approximate count differs on a quiet table', 16, 1);
GO

-- ---------------------------------------------------------------------------
-- T8. Discovery / freshness templates compile and return the seeded schema
-- ---------------------------------------------------------------------------
DECLARE @cols int, @idx int, @fk_in int;
SELECT @cols = COUNT(*) FROM sys.columns c WHERE c.object_id = OBJECT_ID(N'dbo.Orders');
SELECT @idx = COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.Orders') AND index_id > 0;
SELECT @fk_in = COUNT(*) FROM sys.foreign_keys WHERE referenced_object_id = OBJECT_ID(N'dbo.Orders');
SELECT 'T8_discovery' AS test, @cols AS order_columns, @idx AS order_indexes, @fk_in AS incoming_fks,
       (SELECT modify_date FROM sys.objects WHERE object_id = OBJECT_ID(N'dbo.Orders')) AS modify_date;
IF @cols <> 5 OR @idx <> 4 OR @fk_in <> 2 RAISERROR(N'T8: discovery results unexpected', 16, 1);
GO

SELECT 'snippets_result' AS test, 'ALL PASSED' AS result;
GO
