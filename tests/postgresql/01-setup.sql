-- =============================================================================
-- PostgreSQL harness: seeded schema for scripts/postgresql/*.sql
-- =============================================================================
-- Run as a superuser inside the throwaway `skilltest` database of a DISPOSABLE
-- container. Creates deliberately weak roles — never run on a shared server.
--
-- Seeded problems (asserted by run-checks.sh):
--   P1 unused index            idx_orders_status_unused
--   P2 duplicate index         idx_orders_date / idx_orders_date_dup
--   P3 overlapping index       idx_orders_customer ⊂ idx_orders_customer_date
--   P4 invalid index           idx_events_kind_invalid (created by the runner)
--   P5 rarely used index       idx_customers_email
--   P6 seq-scan-only table     events
--   P7 dead rows, no vacuum    bloat_demo
--   P8 stale statistics        stale_demo
--   S1 extra superuser         skilltest_super
--   S2 CREATEDB / CREATEROLE   skilltest_creator
--   S3 table readable by PUBLIC            customers
--   S4 SECURITY DEFINER owned by superuser skilltest_definer()
--   S5 RLS enabled without policies        rls_demo
--   S6 column-level grant      customers.email -> skilltest_reader
--   S7 default privileges granting SELECT to PUBLIC
--   S8 extension with cross-system access  dblink
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS dblink;                                    -- S8

CREATE TABLE customers (
    customer_id serial PRIMARY KEY,
    email       varchar(120) NOT NULL,
    full_name   varchar(120) NOT NULL,
    created_at  timestamp NOT NULL
);
CREATE INDEX idx_customers_email ON customers (email);                    -- P5

CREATE TABLE orders (
    order_id    serial PRIMARY KEY,
    customer_id int NOT NULL REFERENCES customers (customer_id),
    order_date  timestamp NOT NULL,
    status      varchar(20) NOT NULL,
    total       numeric(12,2) NOT NULL
);
CREATE INDEX idx_orders_date            ON orders (order_date);           -- P2
CREATE INDEX idx_orders_date_dup        ON orders (order_date);           -- P2
CREATE INDEX idx_orders_customer        ON orders (customer_id);          -- P3
CREATE INDEX idx_orders_customer_date   ON orders (customer_id, order_date); -- P3
CREATE INDEX idx_orders_status_unused   ON orders (status);               -- P1

-- P6: no usable index for the workload's filter, never referenced by a FK
CREATE TABLE events (
    event_id     serial PRIMARY KEY,
    kind         varchar(20) NOT NULL,
    payload_size int NOT NULL,
    created_at   timestamp NOT NULL
);

-- P7 / P8: autovacuum disabled so the seeded state is deterministic
CREATE TABLE bloat_demo (
    id      serial PRIMARY KEY,
    counter int NOT NULL,
    filler  varchar(100) NOT NULL
) WITH (autovacuum_enabled = false);

CREATE TABLE stale_demo (
    id      serial PRIMARY KEY,
    counter int NOT NULL,
    filler  varchar(100) NOT NULL
) WITH (autovacuum_enabled = false);

-- Control: well-indexed lookup table, must not be reported as a problem
CREATE TABLE products (
    product_id serial PRIMARY KEY,
    sku        varchar(20) NOT NULL,
    CONSTRAINT products_sku_unique UNIQUE (sku)
);

INSERT INTO customers (email, full_name, created_at)
SELECT 'user' || g || '@example.com', 'Customer ' || g, timestamp '2024-01-01' + (g || ' minutes')::interval
FROM generate_series(1, 20000) g;

INSERT INTO orders (customer_id, order_date, status, total)
SELECT 1 + (g % 20000),
       timestamp '2024-01-01' + (g || ' minutes')::interval,
       (ARRAY['new', 'paid', 'shipped', 'cancelled'])[1 + g % 4],
       (g % 5000) / 7.0
FROM generate_series(1, 60000) g;

INSERT INTO events (kind, payload_size, created_at)
SELECT (ARRAY['click', 'view', 'purchase'])[1 + g % 3], g % 10000, timestamp '2024-01-01' + (g || ' seconds')::interval
FROM generate_series(1, 30000) g;

INSERT INTO bloat_demo (counter, filler) SELECT 0, repeat('x', 80) FROM generate_series(1, 10000);
INSERT INTO stale_demo (counter, filler) SELECT 0, repeat('x', 80) FROM generate_series(1, 10000);
INSERT INTO products (sku) SELECT 'SKU-' || g FROM generate_series(1, 20000) g;

-- ---------------------------------------------------------------------------
-- Security seeds
-- ---------------------------------------------------------------------------
CREATE ROLE skilltest_super   LOGIN SUPERUSER;                             -- S1
CREATE ROLE skilltest_creator LOGIN CREATEDB CREATEROLE;                   -- S2
CREATE ROLE skilltest_reader  LOGIN;
GRANT skilltest_creator TO skilltest_reader;

-- Read-only role the diagnostic scripts run as
CREATE ROLE skilltest_monitor LOGIN;
GRANT pg_monitor TO skilltest_monitor;

GRANT SELECT ON customers TO PUBLIC;                                       -- S3
GRANT SELECT (email) ON customers TO skilltest_reader;                     -- S6

CREATE FUNCTION skilltest_definer() RETURNS int                            -- S4
LANGUAGE sql SECURITY DEFINER AS 'SELECT 1';

CREATE TABLE rls_demo (id int PRIMARY KEY, tenant_id int NOT NULL);        -- S5
ALTER TABLE rls_demo ENABLE ROW LEVEL SECURITY;

ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO PUBLIC; -- S7
