-- =============================================================================
-- MariaDB harness: workload that populates performance_schema and user statistics
-- =============================================================================
-- Run as root in `skilltest` after 01-setup.sql. The runner appends the
-- repeated JOIN statements (P6) so that their digest is executed > 50 times.

-- P5: full scans on a table with no usable index
SELECT COUNT(*) FROM events WHERE payload_size > 100;
SELECT COUNT(*) FROM events WHERE payload_size > 200;
SELECT COUNT(*) FROM events WHERE payload_size > 300;
SELECT COUNT(*) FROM events WHERE payload_size > 400;
SELECT COUNT(*) FROM events WHERE payload_size > 500;
SELECT COUNT(*) FROM events WHERE payload_size > 600;
SELECT COUNT(*) FROM events WHERE payload_size > 700;
SELECT COUNT(*) FROM events WHERE payload_size > 800;
SELECT COUNT(*) FROM events WHERE payload_size > 900;
SELECT COUNT(*) FROM events WHERE payload_size > 1000;

-- Control: products is only ever read through its indexes (> 100 reads)
SELECT COUNT(*) FROM products WHERE product_id BETWEEN 1 AND 500;
SELECT product_id FROM products WHERE sku = 'SKU-10';

-- Reads through the indexes that must not be reported as unused
SELECT COUNT(*) FROM orders WHERE order_date BETWEEN '2024-01-02' AND '2024-01-03';
SELECT COUNT(*) FROM orders FORCE INDEX (idx_orders_customer_date) WHERE customer_id = 42 AND order_date > '2024-01-01';

-- P7: delete most of a table of wide rows
DELETE FROM frag_demo WHERE id > 2000;
ANALYZE TABLE frag_demo;
