-- =============================================================================
-- SkillTest workload (LOCAL TEST INSTANCE ONLY)
-- =============================================================================
-- Exercises the seeded problems so that usage DMVs, missing-index DMVs, the
-- plan cache and Query Store contain evidence for the diagnostic scripts.
-- IX_Orders_Status_Unused is deliberately written (INSERT/UPDATE) but never read.
-- Run:  sqlcmd -S localhost -E -C -b -d SkillTest -i 02-workload.sql
-- =============================================================================
SET NOCOUNT ON;
IF DB_NAME() <> N'SkillTest'
    RAISERROR(N'02-workload.sql must run in SkillTest.', 16, 1);
GO

DECLARE @i int = 1, @email nvarchar(200), @cust int, @page int, @d datetime2(0), @rows int;

WHILE @i <= 40
BEGIN
    -- P2: nvarchar parameter against a varchar/SQL-collation column
    SET @email = N'customer' + CAST(@i * 37 AS nvarchar(10)) + N'@example.com';
    EXEC sys.sp_executesql
        N'SELECT CustomerID, FullName FROM dbo.Customers WHERE Email = @Email',
        N'@Email nvarchar(200)', @Email = @email;

    -- P1: join/filter on the unindexed FK column
    SET @cust = (@i * 131) % 20000 + 1;
    EXEC sys.sp_executesql
        N'SELECT o.OrderID, o.OrderDate, o.Total
          FROM dbo.Orders o
          WHERE o.CustomerID = @CustomerID',
        N'@CustomerID int', @CustomerID = @cust;

    -- P3: deep ROW_NUMBER pagination
    SET @page = 1000 + @i * 10;
    EXEC dbo.usp_GetOrdersPage @PageNumber = @page, @PageSize = 50;

    -- Control: indexed range on OrderDate (reads IX_Orders_OrderDate or its duplicate)
    SET @d = DATEADD(DAY, -@i, '2026-01-01');
    EXEC sys.sp_executesql
        N'SELECT OrderID, OrderDate FROM dbo.Orders WHERE OrderDate >= @From AND OrderDate < DATEADD(HOUR, 6, @From)',
        N'@From datetime2(0)', @From = @d;

    -- Control: indexed FK join
    EXEC sys.sp_executesql
        N'SELECT ol.ProductCode, ol.Quantity FROM dbo.OrderLines ol WHERE ol.OrderID = @OrderID',
        N'@OrderID int', @OrderID = @i;

    SET @i += 1;
END;

-- Writes that maintain every Orders index, including IX_Orders_Status_Unused (P5)
BEGIN TRAN;
INSERT INTO dbo.Orders (CustomerID, OrderDate, Status, Total)
SELECT TOP (500) CustomerID, '2026-01-02', 'pending', 10.00
FROM dbo.Customers ORDER BY CustomerID;
UPDATE dbo.Orders SET Status = 'shipped' WHERE OrderID BETWEEN 1 AND 300;
COMMIT;
GO

PRINT 'Workload complete.';
GO
