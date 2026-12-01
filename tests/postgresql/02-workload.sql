-- =============================================================================
-- PostgreSQL harness: workload that populates the statistics views
-- =============================================================================
-- Run as a superuser in `skilltest` after 01-setup.sql.

-- P6: sequential scans on a table with no usable index (seq_scan > 10)
SELECT count(*) FROM events WHERE payload_size > 100;
SELECT count(*) FROM events WHERE payload_size > 200;
SELECT count(*) FROM events WHERE payload_size > 300;
SELECT count(*) FROM events WHERE payload_size > 400;
SELECT count(*) FROM events WHERE payload_size > 500;
SELECT count(*) FROM events WHERE payload_size > 600;
SELECT count(*) FROM events WHERE payload_size > 700;
SELECT count(*) FROM events WHERE payload_size > 800;
SELECT count(*) FROM events WHERE payload_size > 900;
SELECT count(*) FROM events WHERE payload_size > 1000;
SELECT count(*) FROM events WHERE payload_size > 1100;
SELECT count(*) FROM events WHERE payload_size > 1200;
SELECT count(*) FROM events WHERE payload_size > 1300;
SELECT count(*) FROM events WHERE payload_size > 1400;
SELECT count(*) FROM events WHERE payload_size > 1500;

-- P5: a handful of lookups through idx_customers_email (1–50 scans)
SET enable_seqscan = off;
SELECT customer_id FROM customers WHERE email = 'user10@example.com';
SELECT customer_id FROM customers WHERE email = 'user20@example.com';
SELECT customer_id FROM customers WHERE email = 'user30@example.com';

-- Control: products is read through its unique index only
SELECT product_id FROM products WHERE sku = 'SKU-10';
SELECT product_id FROM products WHERE sku = 'SKU-20';
RESET enable_seqscan;

-- P7: dead rows that autovacuum will not clean (disabled on this table)
UPDATE bloat_demo SET counter = counter + 1 WHERE id <= 5000;

-- P8: modifications since the last ANALYZE (> 20% of the table)
UPDATE stale_demo SET counter = counter + 1 WHERE id <= 4000;

-- Sort spill to a temporary file
SET work_mem = '64kB';
SELECT order_id FROM orders ORDER BY total, order_date OFFSET 59999 LIMIT 1;
RESET work_mem;
