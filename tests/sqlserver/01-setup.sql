-- =============================================================================
-- SkillTest setup (LOCAL TEST INSTANCE ONLY — creates a database and logins)
-- =============================================================================
-- Creates the SkillTest database with a generic schema (Customers, Orders,
-- OrderLines) and a set of KNOWN, DELIBERATE problems that the diagnostic
-- scripts in scripts/sqlserver/ must detect:
--
--   Schema / performance
--     P1. FK without supporting index ........ Orders.CustomerID
--     P2. Implicit conversion ................ Customers.Email is varchar with a
--                                              SQL collation; workload queries it
--                                              with an nvarchar parameter
--     P3. ROW_NUMBER pagination .............. dbo.usp_GetOrdersPage
--     P4. Duplicate index .................... IX_Orders_OrderDate / IX_Orders_OrderDate_Dup
--     P5. Unused index ....................... IX_Orders_Status_Unused (written, never read)
--
--   Security (database level, inside SkillTest only)
--     S1. TRUSTWORTHY ON
--     S2. SELECT granted to public ........... dbo.Customers
--     S3. guest user enabled (CONNECT) ....... SkillTest
--
--   Security (instance level — removed by 99-teardown.sql)
--     S4. SQL login with password = login name, CHECK_POLICY = OFF
--     S5. SQL login with blank password,        CHECK_POLICY = OFF
--
-- Run:  sqlcmd -S localhost -E -C -b -i 01-setup.sql
-- Never run this against a shared or production instance.
-- =============================================================================
SET NOCOUNT ON;
GO

-- Refuse to touch a pre-existing SkillTest that was not created by this script.
IF DB_ID(N'SkillTest') IS NOT NULL
    RAISERROR(N'SkillTest already exists. Run 99-teardown.sql first (it only drops a database carrying the skilltest.owner marker).', 16, 1);
GO

CREATE DATABASE SkillTest;
GO
USE SkillTest;
GO
EXEC sys.sp_addextendedproperty @name = N'skilltest.owner', @value = N'sql-optimization-patterns';
GO
ALTER DATABASE SkillTest SET RECOVERY SIMPLE;
ALTER DATABASE SkillTest SET QUERY_STORE = ON;
ALTER DATABASE SkillTest SET QUERY_STORE (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
GO

-- ---------------------------------------------------------------------------
-- Schema
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.Customers (
    CustomerID  int IDENTITY(1,1) NOT NULL CONSTRAINT PK_Customers PRIMARY KEY,
    -- P2: varchar + SQL collation => an nvarchar comparison forces CONVERT_IMPLICIT
    --     on the column and turns the seek into a scan.
    Email       varchar(200) COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
    FullName    nvarchar(100) NOT NULL,
    CountryCode char(2) NOT NULL,
    CreatedAt   datetime2(0) NOT NULL
);
CREATE INDEX IX_Customers_Email ON dbo.Customers (Email);

CREATE TABLE dbo.Orders (
    OrderID     int IDENTITY(1,1) NOT NULL CONSTRAINT PK_Orders PRIMARY KEY,
    CustomerID  int NOT NULL
        CONSTRAINT FK_Orders_Customers REFERENCES dbo.Customers (CustomerID),  -- P1: no index
    OrderDate   datetime2(0) NOT NULL,
    Status      varchar(20) NOT NULL,
    Total       decimal(12,2) NOT NULL
);
CREATE INDEX IX_Orders_OrderDate      ON dbo.Orders (OrderDate);   -- P4
CREATE INDEX IX_Orders_OrderDate_Dup  ON dbo.Orders (OrderDate);   -- P4
CREATE INDEX IX_Orders_Status_Unused  ON dbo.Orders (Status);      -- P5

CREATE TABLE dbo.OrderLines (
    OrderLineID int IDENTITY(1,1) NOT NULL CONSTRAINT PK_OrderLines PRIMARY KEY,
    OrderID     int NOT NULL
        CONSTRAINT FK_OrderLines_Orders REFERENCES dbo.Orders (OrderID),       -- control: indexed FK
    ProductCode varchar(20) NOT NULL,
    Quantity    int NOT NULL,
    UnitPrice   decimal(10,2) NOT NULL
);
CREATE INDEX IX_OrderLines_OrderID ON dbo.OrderLines (OrderID);

-- Used by 04-reference-snippets.sql (upsert pattern)
CREATE TABLE dbo.CustomerStats (
    CustomerID int NOT NULL CONSTRAINT PK_CustomerStats PRIMARY KEY
        CONSTRAINT FK_CustomerStats_Customers REFERENCES dbo.Customers (CustomerID),
    LoginCount int NOT NULL,
    LastLogin  datetime2(0) NOT NULL
);

-- FK column whose name needs quoting: the candidate DDL must quote it
CREATE TABLE dbo.OrderNotes (
    OrderNoteID int IDENTITY(1,1) NOT NULL CONSTRAINT PK_OrderNotes PRIMARY KEY,
    [Order ID]  int NOT NULL
        CONSTRAINT FK_OrderNotes_Orders REFERENCES dbo.Orders (OrderID),
    Note        varchar(200) NOT NULL
);
GO

-- P3: deep pagination with ROW_NUMBER (the pre-OFFSET idiom)
CREATE PROCEDURE dbo.usp_GetOrdersPage
    @PageNumber int,
    @PageSize   int
AS
BEGIN
    SET NOCOUNT ON;
    SELECT OrderID, CustomerID, OrderDate, Status, Total
    FROM (
        SELECT OrderID, CustomerID, OrderDate, Status, Total,
               ROW_NUMBER() OVER (ORDER BY OrderDate DESC, OrderID DESC) AS rn
        FROM dbo.Orders
    ) AS paged
    WHERE rn BETWEEN (@PageNumber - 1) * @PageSize + 1 AND @PageNumber * @PageSize
    ORDER BY rn;
END;
GO

-- ---------------------------------------------------------------------------
-- Data (deterministic, generic)
-- ---------------------------------------------------------------------------
;WITH n AS (
    SELECT TOP (20000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i
    FROM sys.all_objects a CROSS JOIN sys.all_objects b
)
INSERT INTO dbo.Customers (Email, FullName, CountryCode, CreatedAt)
SELECT 'customer' + CAST(i AS varchar(10)) + '@example.com',
       N'Customer ' + CAST(i AS nvarchar(10)),
       CASE i % 4 WHEN 0 THEN 'ES' WHEN 1 THEN 'FR' WHEN 2 THEN 'DE' ELSE 'IT' END,
       DATEADD(DAY, -(i % 1000), '2026-01-01')
FROM n;

;WITH n AS (
    SELECT TOP (200000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i
    FROM sys.all_objects a CROSS JOIN sys.all_objects b
)
INSERT INTO dbo.Orders (CustomerID, OrderDate, Status, Total)
SELECT (i % 20000) + 1,
       DATEADD(MINUTE, -(i * 7), '2026-01-01'),
       CASE i % 5 WHEN 0 THEN 'pending' WHEN 1 THEN 'shipped' WHEN 2 THEN 'delivered'
                  WHEN 3 THEN 'cancelled' ELSE 'completed' END,
       CAST((i % 500) + 9.99 AS decimal(12,2))
FROM n;

;WITH n AS (
    SELECT TOP (400000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i
    FROM sys.all_objects a CROSS JOIN sys.all_objects b
)
INSERT INTO dbo.OrderLines (OrderID, ProductCode, Quantity, UnitPrice)
SELECT (i % 200000) + 1, 'SKU-' + CAST(i % 300 AS varchar(10)), (i % 5) + 1,
       CAST((i % 100) + 0.5 AS decimal(10,2))
FROM n;
GO

UPDATE STATISTICS dbo.Customers WITH FULLSCAN;
UPDATE STATISTICS dbo.Orders WITH FULLSCAN;
UPDATE STATISTICS dbo.OrderLines WITH FULLSCAN;
GO

-- ---------------------------------------------------------------------------
-- Database-level security findings (S1–S3)
-- ---------------------------------------------------------------------------
ALTER DATABASE SkillTest SET TRUSTWORTHY ON;      -- S1
GO
GRANT SELECT ON dbo.Customers TO public;          -- S2
GRANT CONNECT TO guest;                           -- S3
GO

-- ---------------------------------------------------------------------------
-- Instance-level security findings (S4–S5) — prefix skilltest_, dropped in teardown
-- ---------------------------------------------------------------------------
IF SUSER_ID(N'skilltest_samename') IS NULL
    CREATE LOGIN skilltest_samename WITH PASSWORD = N'skilltest_samename',
        CHECK_POLICY = OFF, CHECK_EXPIRATION = OFF, DEFAULT_DATABASE = SkillTest;  -- S4
IF SUSER_ID(N'skilltest_blank') IS NULL
    CREATE LOGIN skilltest_blank WITH PASSWORD = N'',
        CHECK_POLICY = OFF, CHECK_EXPIRATION = OFF, DEFAULT_DATABASE = SkillTest;  -- S5
GO

PRINT 'SkillTest ready.';
GO
