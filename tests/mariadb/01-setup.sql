-- =============================================================================
-- MariaDB harness: seeded schema for scripts/mariadb/*.sql
-- =============================================================================
-- Run as root inside the throwaway `skilltest` database of a DISPOSABLE
-- container. Creates deliberately weak accounts — never run on a shared server.
--
-- Seeded problems (asserted by run-checks.sh):
--   P1 unused index            idx_orders_status_unused
--   P2 duplicate index         idx_orders_date / idx_orders_date_dup
--   P3 redundant index         idx_orders_customer ⊂ idx_orders_customer_date
--   P4 low-cardinality index   idx_orders_status_unused (4 values / 60000 rows)
--   P5 full-scan table/queries events (filter on an unindexed column)
--   P6 frequent JOIN pattern   orders ⋈ customers (view candidate)
--   P7 fragmentation           frag_demo (most rows deleted)
--   S1 account without password, open to all hosts  skilltest_nopass@%
--   S2 global ALL PRIVILEGES WITH GRANT OPTION      skilltest_admin@%
--   S3 wildcard database grant                      skilltest_wild@localhost
--   S4 schema-level grant WITH GRANT OPTION         skilltest_owner@localhost
--   S5 table-level grant                            skilltest_reader@localhost
--   S6 expired password                             skilltest_expired@localhost
--   S7 SQL SECURITY DEFINER routine and view
--   S8 account that requires TLS (control for ssl_required_users)
-- =============================================================================

CREATE TABLE digits (d int NOT NULL PRIMARY KEY);
INSERT INTO digits VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9);

CREATE TABLE customers (
    customer_id int NOT NULL AUTO_INCREMENT PRIMARY KEY,
    email       varchar(120) NOT NULL,
    full_name   varchar(120) NOT NULL,
    created_at  datetime NOT NULL,
    UNIQUE KEY uq_customers_email (email)
) ENGINE=InnoDB;

CREATE TABLE orders (
    order_id    int NOT NULL AUTO_INCREMENT PRIMARY KEY,
    customer_id int NOT NULL,
    order_date  datetime NOT NULL,
    status      varchar(20) NOT NULL,
    total       decimal(12,2) NOT NULL,
    KEY idx_orders_date (order_date),                                   -- P2
    KEY idx_orders_date_dup (order_date),                               -- P2
    KEY idx_orders_customer (customer_id),                              -- P3
    KEY idx_orders_customer_date (customer_id, order_date),             -- P3
    KEY idx_orders_status_unused (status),                              -- P1, P4
    CONSTRAINT fk_orders_customers FOREIGN KEY (customer_id) REFERENCES customers (customer_id)
) ENGINE=InnoDB;

-- P5: no usable index for the workload's filter
CREATE TABLE events (
    event_id     int NOT NULL AUTO_INCREMENT PRIMARY KEY,
    kind         varchar(20) NOT NULL,
    payload_size int NOT NULL,
    created_at   datetime NOT NULL
) ENGINE=InnoDB;

-- Control: read through indexes only, must not be reported as a problem
CREATE TABLE products (
    product_id int NOT NULL AUTO_INCREMENT PRIMARY KEY,
    sku        varchar(20) NOT NULL,
    UNIQUE KEY uq_products_sku (sku)
) ENGINE=InnoDB;

-- P7: wide rows, most of them deleted by the workload
CREATE TABLE frag_demo (
    id     int NOT NULL AUTO_INCREMENT PRIMARY KEY,
    filler varchar(400) NOT NULL
) ENGINE=InnoDB;

INSERT INTO customers (email, full_name, created_at)
SELECT CONCAT('user', n, '@example.com'), CONCAT('Customer ', n), TIMESTAMPADD(MINUTE, n, '2024-01-01')
FROM (SELECT 1 + a.d + 10 * b.d + 100 * c.d + 1000 * d.d + 10000 * e.d AS n
      FROM digits a, digits b, digits c, digits d, digits e WHERE e.d < 2) x;

INSERT INTO orders (customer_id, order_date, status, total)
SELECT 1 + (n % 20000), TIMESTAMPADD(MINUTE, n, '2024-01-01'),
       ELT(1 + n % 4, 'new', 'paid', 'shipped', 'cancelled'), (n % 5000) / 7.0
FROM (SELECT 1 + a.d + 10 * b.d + 100 * c.d + 1000 * d.d + 10000 * e.d AS n
      FROM digits a, digits b, digits c, digits d, digits e WHERE e.d < 6) x;

INSERT INTO events (kind, payload_size, created_at)
SELECT ELT(1 + n % 3, 'click', 'view', 'purchase'), n % 10000, TIMESTAMPADD(SECOND, n, '2024-01-01')
FROM (SELECT 1 + a.d + 10 * b.d + 100 * c.d + 1000 * d.d + 10000 * e.d AS n
      FROM digits a, digits b, digits c, digits d, digits e WHERE e.d < 3) x;

INSERT INTO products (sku)
SELECT CONCAT('SKU-', n)
FROM (SELECT 1 + a.d + 10 * b.d + 100 * c.d + 1000 * d.d + 10000 * e.d AS n
      FROM digits a, digits b, digits c, digits d, digits e WHERE e.d < 2) x;

INSERT INTO frag_demo (filler)
SELECT REPEAT('x', 400)
FROM (SELECT 1 + a.d + 10 * b.d + 100 * c.d + 1000 * d.d + 10000 * e.d AS n
      FROM digits a, digits b, digits c, digits d, digits e WHERE e.d < 4) x;

-- ---------------------------------------------------------------------------
-- Security seeds
-- ---------------------------------------------------------------------------
CREATE USER 'skilltest_nopass'@'%';                                              -- S1
CREATE USER 'skilltest_admin'@'%' IDENTIFIED BY 'Skilltest-admin-1';             -- S2
GRANT ALL PRIVILEGES ON *.* TO 'skilltest_admin'@'%' WITH GRANT OPTION;
CREATE USER 'skilltest_wild'@'localhost' IDENTIFIED BY 'Skilltest-wild-1';       -- S3
GRANT SELECT ON `skill%`.* TO 'skilltest_wild'@'localhost';
CREATE USER 'skilltest_owner'@'localhost' IDENTIFIED BY 'Skilltest-owner-1';     -- S4
GRANT ALL PRIVILEGES ON skilltest.* TO 'skilltest_owner'@'localhost' WITH GRANT OPTION;
CREATE USER 'skilltest_reader'@'localhost' IDENTIFIED BY 'Skilltest-reader-1';   -- S5
GRANT SELECT ON skilltest.customers TO 'skilltest_reader'@'localhost';
CREATE USER 'skilltest_expired'@'localhost' IDENTIFIED BY 'Skilltest-expired-1' PASSWORD EXPIRE; -- S6
CREATE USER 'skilltest_tls'@'localhost' IDENTIFIED BY 'Skilltest-tls-1' REQUIRE SSL;             -- S8

-- Read-only account the diagnostic scripts run as
CREATE USER 'skilltest_monitor'@'%' IDENTIFIED BY 'Skilltest-monitor-1';
GRANT SELECT, PROCESS, REPLICATION CLIENT ON *.* TO 'skilltest_monitor'@'%';

CREATE PROCEDURE skilltest_definer_proc() SQL SECURITY DEFINER SELECT 1;         -- S7
CREATE PROCEDURE skilltest_invoker_proc() SQL SECURITY INVOKER SELECT 1;         -- control
CREATE SQL SECURITY DEFINER VIEW v_definer AS SELECT customer_id, email FROM customers; -- S7
CREATE SQL SECURITY INVOKER VIEW v_invoker AS SELECT customer_id, email FROM customers; -- control

ANALYZE TABLE customers, orders, events, products, frag_demo;
