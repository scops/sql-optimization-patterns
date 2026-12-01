# Fix Patterns

Ready-to-adapt SQL patterns for common root causes identified in Phase 2. Grab the pattern, adapt to your schema, verify semantic equivalence.

Each pattern includes: the problem signal, the fix template, and the index support it may need.

SQL Server variants state the minimum version, compatibility level and edition they need. Index DDL in this file is shown without `ONLINE = ON`: add `WITH (ONLINE = ON)` only when Phase 0 reports `engine_edition` 3, 5 or 8 — on Standard and Express index builds are offline and block writes.

## N+1 Query Elimination

**Signal:** Many identical queries with different parameter values in quick succession.

### Batch Loading (replace loop with IN)

```sql
-- Instead of N individual queries:
--   SELECT * FROM orders WHERE user_id = 1;
--   SELECT * FROM orders WHERE user_id = 2; ...

-- Single batch query:
SELECT * FROM orders WHERE user_id IN (<id_list>);

-- Application side examples:
-- PostgreSQL parameterization:
SELECT * FROM orders WHERE user_id = ANY(:user_ids);

-- MySQL parameterization:
-- Build an IN (?, ?, ...) placeholder list in application code.

-- Python example:
user_ids = [u.id for u in users]
orders = db.query(
    "SELECT * FROM orders WHERE user_id = ANY(%s)",
    [user_ids]
)
-- Group in application code
orders_by_user = {}
for order in orders:
    orders_by_user.setdefault(order.user_id, []).append(order)
```

```sql
-- SQL Server parameterization options:
-- 1. Table-valued parameter (any compatibility level; needs a table type — L2 DDL):
--      CREATE TYPE dbo.IntList AS TABLE (id int PRIMARY KEY);
--      SELECT o.* FROM dbo.Orders o JOIN @CustomerIds c ON c.id = o.CustomerID;
-- 2. JSON array (compatibility level >= 130):
SELECT o.* FROM dbo.Orders o
WHERE o.CustomerID IN (SELECT CAST(value AS int) FROM OPENJSON(@CustomerIdsJson));
-- 3. STRING_SPLIT (compatibility level >= 130; no ordering guarantee before 2022):
SELECT o.* FROM dbo.Orders o
WHERE o.CustomerID IN (SELECT CAST(value AS int) FROM STRING_SPLIT(@CustomerIdsCsv, ','));
-- Avoid building a literal IN list: every distinct list length is a new plan in the cache.
```

### JOIN Consolidation (merge into one query)

```sql
-- Fetch users and their orders in one round-trip
SELECT u.id, u.name, o.id AS order_id, o.total, o.status
FROM users u
LEFT JOIN orders o ON u.id = o.user_id
WHERE u.id IN (<id_list>);

-- Index support:
CREATE INDEX idx_orders_user_id ON orders(user_id);
```

## Cursor-Based Pagination

**Signal:** Query uses `OFFSET N` with large N, and slows as user pages deeper.

### Keyset Pagination (single sort key)

```sql
-- Instead of:
--   SELECT * FROM posts ORDER BY created_at DESC LIMIT 20 OFFSET 10000;

-- Use cursor from last seen row:
SELECT id, title, created_at
FROM posts
WHERE created_at < :last_seen_created_at
ORDER BY created_at DESC
LIMIT 20;

-- Index support:
CREATE INDEX idx_posts_created_desc ON posts(created_at DESC);
```

### Keyset Pagination (composite cursor with tie-breaker)

```sql
-- When sort key is not unique (multiple rows with same created_at):
SELECT id, title, created_at
FROM posts
WHERE (created_at, id) < (:last_seen_created_at, :last_seen_id)
ORDER BY created_at DESC, id DESC
LIMIT 20;

-- Index support:
CREATE INDEX idx_posts_cursor ON posts(created_at DESC, id DESC);
```

### SQL Server Pagination

`OFFSET ... FETCH` exists from SQL Server 2012 and, on the engine versions in scope (2016+), compiles at every supported compatibility level (verified at level 100). Like `LIMIT ... OFFSET`, it still reads and discards every row before the page.

```sql
-- OFFSET/FETCH (requires ORDER BY). Cost grows with the page number.
SELECT OrderID, CustomerID, OrderDate, Total
FROM dbo.Orders
ORDER BY OrderDate DESC, OrderID DESC
OFFSET (@PageNumber - 1) * @PageSize ROWS FETCH NEXT @PageSize ROWS ONLY;

-- ROW_NUMBER range (legacy idiom, still common in older code bases): numbers every
-- row (Segment + Sequence Project) before filtering — same deep-page cost.
SELECT OrderID, CustomerID, OrderDate, Total
FROM (
    SELECT OrderID, CustomerID, OrderDate, Total,
           ROW_NUMBER() OVER (ORDER BY OrderDate DESC, OrderID DESC) AS rn
    FROM dbo.Orders
) AS paged
WHERE rn BETWEEN (@PageNumber - 1) * @PageSize + 1 AND @PageNumber * @PageSize
ORDER BY rn;

-- Keyset (L1 — the fix): T-SQL has no row-value comparison, so
-- (OrderDate, OrderID) < (@LastDate, @LastId) must be expanded.
SELECT TOP (@PageSize) OrderID, CustomerID, OrderDate, Total
FROM dbo.Orders
WHERE OrderDate < @LastOrderDate
   OR (OrderDate = @LastOrderDate AND OrderID < @LastOrderID)
ORDER BY OrderDate DESC, OrderID DESC;

-- Index support (L2). With OrderID as the clustered key it is already the
-- implicit last key column of every nonclustered index.
CREATE INDEX IX_Orders_OrderDate_OrderID ON dbo.Orders (OrderDate DESC, OrderID DESC);
```

Keyset changes the API contract (no "jump to page N"); confirm with the user that the application can pass the last-seen key. Prove equivalence for the pages that remain (Phase 4B) — ties on `OrderDate` are why `OrderID` is part of both the ORDER BY and the cursor.

## Correlated Subquery Rewrite

**Signal:** SubPlan node executing per outer row, or subquery in SELECT list.

### Scalar Subquery to JOIN

```sql
-- Instead of (correlated, runs per row):
SELECT u.name,
    (SELECT COUNT(*) FROM orders o WHERE o.user_id = u.id) AS order_count
FROM users u;

-- Rewrite as JOIN + GROUP BY:
SELECT u.name, COUNT(o.id) AS order_count
FROM users u
LEFT JOIN orders o ON o.user_id = u.id
GROUP BY u.id, u.name;
-- NOTE: Must use LEFT JOIN (not INNER JOIN) to preserve users with zero orders.
-- Must use COUNT(o.id) (not COUNT(*)) so NULLs from the LEFT JOIN produce 0, not 1.

-- Index support:
CREATE INDEX idx_orders_user_id ON orders(user_id);
```

### EXISTS Instead of COUNT for Boolean Check

```sql
-- Instead of:
SELECT * FROM users u
WHERE (SELECT COUNT(*) FROM orders o WHERE o.user_id = u.id) > 0;

-- Use EXISTS (stops at first match):
SELECT * FROM users u
WHERE EXISTS (SELECT 1 FROM orders o WHERE o.user_id = u.id);
```

### Lateral Join (PostgreSQL — when subquery needs to return multiple columns)

```sql
-- Get each user's most recent order
SELECT u.name, latest.total, latest.created_at
FROM users u
LEFT JOIN LATERAL (
    SELECT total, created_at
    FROM orders o
    WHERE o.user_id = u.id
    ORDER BY created_at DESC
    LIMIT 1
) latest ON true;

-- Index support:
CREATE INDEX idx_orders_user_created ON orders(user_id, created_at DESC);
```

### CROSS/OUTER APPLY (SQL Server — equivalent of LATERAL)

```sql
-- Each customer's most recent order (OUTER APPLY keeps customers with no orders,
-- like LEFT JOIN LATERAL ... ON true)
SELECT c.FullName, latest.Total, latest.OrderDate
FROM dbo.Customers c
OUTER APPLY (
    SELECT TOP (1) o.Total, o.OrderDate
    FROM dbo.Orders o
    WHERE o.CustomerID = c.CustomerID
    ORDER BY o.OrderDate DESC
) AS latest;

-- Index support (L2):
CREATE INDEX IX_Orders_CustomerID_OrderDate ON dbo.Orders (CustomerID, OrderDate DESC) INCLUDE (Total);
```

## Aggregation Optimization

**Signal:** GroupAggregate or HashAggregate with large input, or `Using temporary` in MySQL.

### Filter Before Aggregation

```sql
-- Instead of aggregating everything then filtering:
SELECT user_id, COUNT(*) AS cnt
FROM orders
GROUP BY user_id
HAVING COUNT(*) > 10;

-- Filter the input first (if possible):
SELECT user_id, COUNT(*) AS cnt
FROM orders
WHERE status = 'completed'           -- reduce input rows
  AND created_at > NOW() - INTERVAL '90 days'  -- reduce further
GROUP BY user_id
HAVING COUNT(*) > 10;

-- Index support:
CREATE INDEX idx_orders_status_created ON orders(status, created_at);
```

### Approximate Count (PostgreSQL — when exact count not needed)

```sql
-- Instead of expensive exact count:
--   SELECT COUNT(*) FROM large_table;

-- Approximate from planner stats:
SELECT reltuples::bigint AS approx_rows
FROM pg_class
WHERE relname = 'large_table';

-- Or use HyperLogLog extensions for distinct counts (requires pg extension)
```

### Pre-Aggregated Materialized View (PostgreSQL — for dashboard queries)

```sql
-- Expensive query that runs frequently:
--   SELECT user_id, COUNT(*), SUM(total) FROM orders GROUP BY user_id;

-- Pre-compute (L2 — initial creation runs the full query and may block writes on
-- the source table during execution. Schedule during low-traffic or on staging first):
CREATE MATERIALIZED VIEW order_summary AS
SELECT user_id, COUNT(*) AS order_count, SUM(total) AS total_spent
FROM orders
GROUP BY user_id;

-- Required for REFRESH ... CONCURRENTLY:
CREATE UNIQUE INDEX idx_order_summary_user ON order_summary(user_id);

-- Refresh (schedule appropriately):
REFRESH MATERIALIZED VIEW CONCURRENTLY order_summary;
-- Note: CONCURRENTLY requires a unique index that covers each row uniquely
```

### Approximate Count (SQL Server)

```sql
-- Row count from metadata (no scan). Exact for committed rows in most cases,
-- but not transactionally consistent:
SELECT SUM(row_count) AS approx_rows
FROM sys.dm_db_partition_stats
WHERE object_id = OBJECT_ID(N'dbo.Orders') AND index_id IN (0, 1);

-- SQL Server 2019+ / Azure: APPROX_COUNT_DISTINCT(col) for distinct counts.
```

### Indexed View (SQL Server — equivalent of a materialized view)

```sql
-- L2: creating the clustered index materializes the view (offline build blocks
-- writes on Standard). Every INSERT/UPDATE/DELETE on dbo.Orders then also
-- maintains the view — measure write impact (Phase 4C).
CREATE VIEW dbo.vOrderSummary
WITH SCHEMABINDING
AS
SELECT CustomerID, COUNT_BIG(*) AS order_count, SUM(Total) AS total_spent
FROM dbo.Orders
GROUP BY CustomerID;
GO
CREATE UNIQUE CLUSTERED INDEX IX_vOrderSummary ON dbo.vOrderSummary (CustomerID);

-- Requirements: SCHEMABINDING, two-part names, COUNT_BIG(*) with GROUP BY,
-- SUM over non-nullable expressions, deterministic expressions, specific SET
-- options (ANSI_NULLS, QUOTED_IDENTIFIER ON, ...) in every session that writes.
-- Enterprise/Azure may match the view automatically; on Standard queries must
-- reference it WITH (NOEXPAND) to use the index:
SELECT CustomerID, order_count FROM dbo.vOrderSummary WITH (NOEXPAND) WHERE CustomerID = @CustomerID;
```

## Index Patterns

### Composite Index (column order matters)

```sql
-- For query: WHERE status = 'active' AND created_at > '2024-01-01'
-- Equality columns first, then range:
CREATE INDEX idx_orders_status_created ON orders(status, created_at);

-- For query: WHERE user_id = 123 ORDER BY created_at DESC
-- Filter column first, then sort column:
CREATE INDEX idx_orders_user_created ON orders(user_id, created_at DESC);
```

### Covering Index (PostgreSQL INCLUDE — avoids heap fetch)

```sql
-- Query only needs id, email, name — avoid going to table:
CREATE INDEX idx_users_email_covering ON users(email)
INCLUDE (name, created_at);

-- Turns Index Scan into Index Only Scan
```

SQL Server supports `INCLUDE` with the same syntax (`CREATE INDEX ... ON dbo.Users (Email) INCLUDE (Name, CreatedAt);`) and it removes Key Lookups from the plan.

### Partial Index (PostgreSQL — index only relevant rows)

```sql
-- Only 5% of users are active, and most queries filter by active:
CREATE INDEX idx_active_users ON users(email)
WHERE status = 'active';
-- Smaller index, faster lookups, less write overhead

-- Only index non-null values:
CREATE INDEX idx_orders_shipped ON orders(shipped_at)
WHERE shipped_at IS NOT NULL;
```

**SQL Server filtered index (equivalent of a partial index):**
```sql
CREATE INDEX IX_Orders_Pending ON dbo.Orders (OrderDate) WHERE Status = 'pending';
```
Caveats: a parameterized predicate (`WHERE Status = @Status`) cannot use it — the plan shows an `UnmatchedIndexes` warning — unless the query uses a literal or `OPTION (RECOMPILE)`. Sessions that write to the table need `ANSI_NULLS`, `QUOTED_IDENTIFIER` and related SET options ON, or their INSERT/UPDATE fails. Filtered statistics can go stale faster than the table's.

### Expression Index (index on computed value)

```sql
-- PostgreSQL:
CREATE INDEX idx_users_email_lower ON users(LOWER(email));
-- Query must match: WHERE LOWER(email) = 'user@example.com'

-- MySQL 8.0+:
CREATE INDEX idx_users_email_lower ON users((LOWER(email)));

-- MySQL <8.0 (generated column workaround):
ALTER TABLE users
  ADD COLUMN email_lower VARCHAR(255) GENERATED ALWAYS AS (LOWER(email)) STORED;
CREATE INDEX idx_users_email_lower ON users(email_lower);
```

**SQL Server (computed column + index — no expression indexes):**
```sql
-- L3 (ALTER TABLE) + L2 (CREATE INDEX). A non-persisted deterministic computed
-- column is metadata-only; the index stores the computed values.
ALTER TABLE dbo.Customers ADD EmailLower AS LOWER(Email);
CREATE INDEX IX_Customers_EmailLower ON dbo.Customers (EmailLower);
-- The optimizer can match WHERE LOWER(Email) = @e to the computed column if the
-- expression is identical. With a case-insensitive collation (the default) LOWER()
-- is usually unnecessary in the first place — check collation before adding it.
```

### GIN Index (PostgreSQL — JSONB, arrays, full-text)

```sql
-- JSONB containment queries:
CREATE INDEX idx_events_metadata ON events USING GIN(metadata);
-- Supports: WHERE metadata @> '{"type": "click"}'

-- Array containment:
CREATE INDEX idx_posts_tags ON posts USING GIN(tags);
-- Supports: WHERE tags @> ARRAY['sql']

-- Full-text search:
CREATE INDEX idx_posts_search ON posts
USING GIN(to_tsvector('english', title || ' ' || body));
-- Supports: WHERE to_tsvector('english', title || ' ' || body) @@ to_tsquery('optimization')
```

## Batch Operations

### Batch INSERT

```sql
-- Instead of N individual INSERTs, use multi-value:
INSERT INTO users (name, email) VALUES
    ('Alice', 'alice@example.com'),
    ('Bob', 'bob@example.com'),
    ('Carol', 'carol@example.com');

-- PostgreSQL bulk: COPY (fastest for large loads)
COPY users (name, email) FROM '/tmp/users.csv' CSV HEADER;

-- PostgreSQL: UNNEST for parameterized batch from application
INSERT INTO users (name, email)
SELECT * FROM UNNEST(
    ARRAY['Alice', 'Bob', 'Carol'],
    ARRAY['alice@example.com', 'bob@example.com', 'carol@example.com']
);
```

### Batch UPDATE (from values list)

```sql
-- PostgreSQL: UPDATE from VALUES
UPDATE orders o
SET status = v.new_status
FROM (VALUES (1, 'shipped'), (2, 'delivered'), (3, 'cancelled')) AS v(id, new_status)
WHERE o.id = v.id;

-- MySQL: CASE-based batch update
-- WARNING: The WHERE IN clause is mandatory. Without it, the CASE's implicit
-- ELSE NULL sets status=NULL on every row not listed in the WHEN clauses.
UPDATE orders
SET status = CASE id
    WHEN 1 THEN 'shipped'
    WHEN 2 THEN 'delivered'
    WHEN 3 THEN 'cancelled'
END
WHERE id IN (1, 2, 3);
```

```sql
-- SQL Server: UPDATE from VALUES (2008+)
UPDATE o
SET Status = v.NewStatus
FROM dbo.Orders o
JOIN (VALUES (1, 'shipped'), (2, 'delivered'), (3, 'cancelled')) AS v (OrderID, NewStatus)
  ON v.OrderID = o.OrderID;
-- Multi-row INSERT ... VALUES is limited to 1000 rows per statement; for larger
-- batches use a table-valued parameter or BULK INSERT / bcp / SqlBulkCopy.
```

### Chunked Large Updates (L4 — avoid long locks, wrap each chunk in a transaction)

```sql
-- Instead of one massive UPDATE that locks the table:
--   UPDATE orders SET archived = true WHERE created_at < '2023-01-01';

-- Process in chunks (each chunk is its own transaction for safe rollback):
-- PostgreSQL:
BEGIN;
WITH batch AS (
    SELECT id FROM orders
    WHERE created_at < '2023-01-01' AND archived = false
    LIMIT 1000
    FOR UPDATE SKIP LOCKED
)
UPDATE orders SET archived = true
WHERE id IN (SELECT id FROM batch);
COMMIT;
-- Repeat until 0 rows affected. If a chunk fails, only that chunk rolls back.

-- MySQL:
START TRANSACTION;
UPDATE orders SET archived = true
WHERE created_at < '2023-01-01' AND archived = false
LIMIT 1000;
COMMIT;
-- Repeat until 0 rows affected.
```

```sql
-- SQL Server: chunks of TOP (n). Keep n below ~5000 so a chunk does not trigger
-- lock escalation to a table lock. Each statement auto-commits.
DECLARE @rows int = 1;
WHILE @rows > 0
BEGIN
    UPDATE TOP (1000) dbo.Orders
    SET Archived = 1
    WHERE OrderDate < '2023-01-01' AND Archived = 0;
    SET @rows = @@ROWCOUNT;
END;
-- Needs an index on the filter columns, or every chunk rescans the table.
```

## UPSERT (Insert or Update)

```sql
-- PostgreSQL:
INSERT INTO user_stats (user_id, login_count, last_login)
VALUES (123, 1, NOW())
ON CONFLICT (user_id) DO UPDATE
SET login_count = user_stats.login_count + 1,
    last_login = EXCLUDED.last_login;

-- MySQL:
INSERT INTO user_stats (user_id, login_count, last_login)
VALUES (123, 1, NOW())
ON DUPLICATE KEY UPDATE
    login_count = login_count + 1,
    last_login = VALUES(last_login);
```

### SQL Server: MERGE vs UPDATE + INSERT

`MERGE` is not atomic against concurrent sessions by default: two sessions can both see "no match" and both INSERT (duplicate-key error or duplicate rows without a unique constraint). It has also had a long history of product bugs (notably with filtered indexes, indexed views and triggers), and triggers fire once per action type, not per row. Prefer the explicit pattern:

```sql
-- Recommended upsert (L4 — data mutation)
SET XACT_ABORT ON;
BEGIN TRAN;
UPDATE dbo.CustomerStats WITH (UPDLOCK, SERIALIZABLE)
SET LoginCount = LoginCount + 1, LastLogin = SYSDATETIME()
WHERE CustomerID = @CustomerID;

IF @@ROWCOUNT = 0
    INSERT INTO dbo.CustomerStats (CustomerID, LoginCount, LastLogin)
    VALUES (@CustomerID, 1, SYSDATETIME());
COMMIT;
-- UPDLOCK + SERIALIZABLE holds a key-range lock when the row does not exist,
-- so a concurrent session waits instead of inserting the same key.
```

If `MERGE` is kept, it needs the same protection and a unique constraint on the key:

```sql
MERGE dbo.CustomerStats WITH (HOLDLOCK) AS t
USING (SELECT @CustomerID AS CustomerID) AS s
   ON t.CustomerID = s.CustomerID
WHEN MATCHED THEN
    UPDATE SET LoginCount = t.LoginCount + 1, LastLogin = SYSDATETIME()
WHEN NOT MATCHED THEN
    INSERT (CustomerID, LoginCount, LastLogin) VALUES (s.CustomerID, 1, SYSDATETIME());
```

## Window Function Patterns

### Row Number for Deduplication (L4 — data deletion, requires backup)

**WARNING: This pattern permanently deletes data. A wrong PARTITION BY or ORDER BY silently deletes the wrong rows with no recovery path.**

```sql
-- Step 1: DRY RUN — verify which rows would be deleted (L0, safe)
SELECT id, user_id, created_at FROM (
    SELECT id, user_id, created_at, ROW_NUMBER() OVER (
        PARTITION BY user_id
        ORDER BY created_at DESC
    ) AS rn
    FROM user_events
) ranked
WHERE rn > 1
ORDER BY user_id, created_at DESC;
-- Review the output carefully. Verify row count matches expectations.

-- Step 2: EXECUTE — only after backup confirmation and dry-run review
BEGIN;
DELETE FROM user_events
WHERE id IN (
    SELECT id FROM (
        SELECT id, ROW_NUMBER() OVER (
            PARTITION BY user_id
            ORDER BY created_at DESC
        ) AS rn
        FROM user_events
    ) ranked
    WHERE rn > 1
);
-- Verify row count matches dry run before committing:
-- COMMIT;   -- uncomment only after verification
-- ROLLBACK; -- use this if counts don't match
```

```sql
-- SQL Server: delete through the CTE (same dry-run first; L4)
BEGIN TRAN;
WITH ranked AS (
    SELECT ROW_NUMBER() OVER (PARTITION BY CustomerID ORDER BY CreatedAt DESC, EventID DESC) AS rn
    FROM dbo.CustomerEvents
)
DELETE FROM ranked WHERE rn > 1;
SELECT @@ROWCOUNT AS deleted_rows;  -- must match the dry run
-- COMMIT;   -- only after verification
-- ROLLBACK;
```

### Running Totals Without Self-Join

```sql
-- Instead of correlated subquery for running total:
SELECT
    id, amount,
    SUM(amount) OVER (ORDER BY created_at ROWS UNBOUNDED PRECEDING) AS running_total
FROM transactions
WHERE user_id = 123;
```

```sql
-- SQL Server (2012+): always specify ROWS. The default frame with ORDER BY is
-- RANGE UNBOUNDED PRECEDING, which uses an on-disk worktable spool and can be
-- many times slower — and RANGE also returns the same total for ties.
SELECT OrderID, Total,
       SUM(Total) OVER (ORDER BY OrderDate, OrderID ROWS UNBOUNDED PRECEDING) AS running_total
FROM dbo.Orders
WHERE CustomerID = @CustomerID;
```

## SARGability (SQL Server focus)

**Signal:** Index exists on the filtered column but the plan scans it (Index Scan / Clustered Index Scan), often with a `Compute Scalar` or `CONVERT_IMPLICIT` on the column, or a `PlanAffectingConvert` warning.

A predicate is SARGable when the optimizer can turn it into a seek range. Wrapping the **column** in a function or conversion prevents that; transforming the **parameter** does not. All rewrites below are L1 and must pass Phase 4B (edge cases: NULLs, time components, collation).

### Functions on Columns

```sql
-- Instead of:
SELECT OrderID FROM dbo.Orders WHERE YEAR(OrderDate) = 2025;
SELECT OrderID FROM dbo.Orders WHERE CONVERT(date, OrderDate) = '2025-03-01';
SELECT CustomerID FROM dbo.Customers WHERE LEFT(Email, 8) = 'customer';
SELECT OrderID FROM dbo.Orders WHERE ISNULL(Status, 'pending') = 'pending';

-- Use ranges / patterns on the bare column:
SELECT OrderID FROM dbo.Orders WHERE OrderDate >= '2025-01-01' AND OrderDate < '2026-01-01';
SELECT OrderID FROM dbo.Orders WHERE OrderDate >= '2025-03-01' AND OrderDate < '2025-03-02';
SELECT CustomerID FROM dbo.Customers WHERE Email LIKE 'customer%';   -- leading literal: seekable
SELECT OrderID FROM dbo.Orders WHERE Status = 'pending' OR Status IS NULL;
```
Note: `CONVERT(date, datetime_col) = @d` is a special case that SQL Server can still seek (dynamic range), but with worse estimates — prefer the explicit range.

### Implicit Conversions (varchar vs nvarchar)

`nvarchar` has higher data type precedence than `varchar`. Comparing a `varchar` column with an `nvarchar` parameter or `N'...'` literal converts the **column**:
- **SQL collation** on the column (e.g. `SQL_Latin1_General_CP1_CI_AS`): the index cannot be sought — full Index Scan + `PlanAffectingConvert ConvertIssue="Seek Plan"`.
- **Windows collation**: SQL Server can still seek via a computed range (`GetRangeThroughConvert`), but estimates degrade and CPU is higher.

The usual source is the client: many drivers send strings as `nvarchar` by default (ADO.NET `AddWithValue`, JDBC `sendStringParametersAsUnicode=true`).

```sql
-- Instead of (parameter typed nvarchar against a varchar column):
EXEC sys.sp_executesql
    N'SELECT CustomerID FROM dbo.Customers WHERE Email = @Email',
    N'@Email nvarchar(200)', @Email = N'customer42@example.com';

-- Type the parameter like the column (L1 — application/driver change):
EXEC sys.sp_executesql
    N'SELECT CustomerID FROM dbo.Customers WHERE Email = @Email',
    N'@Email varchar(200)', @Email = 'customer42@example.com';
```
Do not "fix" it by changing the column to `nvarchar` (L3, size-of-data on Standard, affects every query) unless the data actually needs Unicode. Converting the parameter explicitly (`WHERE Email = CAST(@Email AS varchar(200))`) also restores the seek but can silently lose characters outside the column's code page — confirm with the user. Other common mismatches: `int` column vs `varchar` literal (converts the literal — fine) and `varchar` column vs `int` literal (converts the **column** — scan, and conversion errors on non-numeric rows).

## Parameter Sniffing (mainly SQL Server)

**Signal:** The same query/procedure is fast for some parameter values and slow for others; it "fixes itself" after a restart, statistics update or recompilation; Query Store shows several plans for one `query_id` (performance-review section `qs_plan_instability`); actual rows far from estimates only for some values.

The plan is compiled for the first parameter values seen and reused for all later ones. With skewed data (one customer with 1M orders, most with 10) a plan that is ideal for one value can be disastrous for another.

**Before any hint (L1):** confirm statistics are current and that a good index exists — sniffing is often a missing-index or stale-statistics problem in disguise. On compatibility level 160+ (SQL Server 2022 / Azure), Parameter Sensitive Plan optimization may already keep several plans per query.

```sql
-- Option 1: recompile on every execution — a plan for the actual values each time.
SELECT OrderID, OrderDate, Total
FROM dbo.Orders
WHERE CustomerID = @CustomerID
OPTION (RECOMPILE);
-- Costs a compilation (CPU) per execution; also lets the optimizer embed the
-- parameter values. Do NOT use on statements executed hundreds of times per
-- second, or on very complex queries whose compilation is itself expensive.

-- Option 2: optimize for a representative value.
SELECT OrderID, OrderDate, Total
FROM dbo.Orders
WHERE CustomerID = @CustomerID
OPTION (OPTIMIZE FOR (@CustomerID = 42));
-- Only when the business confirms which value is "typical"; becomes wrong
-- silently when the data distribution changes.

-- Option 3: optimize for the average (density vector) — a stable, mediocre plan.
SELECT OrderID, OrderDate, Total
FROM dbo.Orders
WHERE CustomerID = @CustomerID
OPTION (OPTIMIZE FOR UNKNOWN);
-- Removes the good plan for the common case along with the bad one.
```

When **not** to use them:
- The root cause is a missing index or stale statistics (fix that instead).
- High-frequency OLTP statements (RECOMPILE CPU cost).
- To mask a non-SARGable predicate or an implicit conversion.
- Copying parameters into local variables "to avoid sniffing" — it is OPTIMIZE FOR UNKNOWN in disguise, undocumented in the code; avoid.

Query Store plan forcing (`sys.sp_query_store_force_plan @query_id, @plan_id`) fixes the plan without touching code, but it is **L3**: it changes behavior for every execution, can fail silently after schema changes (check `force_failure_count` in `sys.query_store_plan`), and needs the rollback `sys.sp_query_store_unforce_plan @query_id, @plan_id`.
