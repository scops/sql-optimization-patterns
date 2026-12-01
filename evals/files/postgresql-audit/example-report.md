# Database Audit Report — skilltest (PostgreSQL 17.12)

| | |
|---|---|
| **Audit type** | Health check, index audit, security audit and performance review |
| **Date** | 2026-12-01 |
| **Environment** | Production primary, as stated by the requester (`pg_is_in_recovery = f`). That check is not part of the script output, so it is not independently verified here. See the note below the table. |
| **Connected as** | `skilltest_monitor`: member of `pg_monitor`, not superuser, no CREATEDB or CREATEROLE (`security-audit` → `role_overview`). It reads statistics but cannot run DDL in `public`, where PUBLIC holds USAGE only. |
| **Statistics window** | Server started 2026-12-01 20:55:00 UTC and had been up 8 seconds when the health check ran. The scripts do not print the statistics reset time, so the window may be longer, but the counters show little beyond an initial data load (inserts equal live rows on every table). This is far short of a business cycle. |
| **Scripts run** | `health-check.sql`, `index-audit.sql`, `performance-review.sql`, `security-audit.sql` (PostgreSQL set). The skill version or commit is not recorded in the outputs. |
| **Previous audit** | None |

Nothing in this report has been executed. Every statement in it is a proposal that needs the approval named next to it.

> **Confirm before sending.** The outputs show a server restarted 8 seconds earlier, holding one connection (the audit's own), with a 32 MB database containing tables named `bloat_demo`, `stale_demo` and `rls_demo`. Please confirm these outputs come from the intended production instance. If they do, the restart itself deserves an explanation.

## Summary

The database is small (32 MB) and shows no capacity, cache or locking pressure, but its access controls need attention now. The `customers` table is readable by every role that can log in, and a default privilege will make every future table created by `postgres` in `public` readable the same way. A second login superuser (`skilltest_super`) exists, and a failed unique index build has left an invalid index on `events`. The index findings on `orders` (five unused, one duplicate, one overlapping) are candidates only, because the statistics window is seconds long; apart from one exact duplicate, no drop is recommended on this evidence. The first thing to do is close the `customers` exposure (SEC-PUBLIC-ACCESS), after listing which roles rely on it. This audit has no query-level data, no view of authentication or TLS, and no meaningful usage history, so it is a baseline and not a clean bill of health.

| Severity | Findings |
|----------|----------|
| Critical | 1 |
| High | 3 |
| Medium | 3 |
| Low | 7 |
| Info | 4 |

## Findings

| ID | Severity | Finding | Object | Fix risk level |
|----|----------|---------|--------|----------------|
| SEC-PUBLIC-ACCESS:public.customers | Critical | Table readable by PUBLIC, so by every role that can log in | public.customers | L3 |
| SEC-DEFAULT-PRIVS:postgres.public | High | Default privileges grant SELECT to PUBLIC on every future table `postgres` creates in `public` | default ACL of postgres in schema public | L3 |
| IDX-INVALID:public.events.idx_events_kind_invalid | High | Invalid unique index left by a failed build | public.events | L3 |
| SEC-SUPERUSER:skilltest_super | High | Second login superuser, no password expiry | role skilltest_super | L3 (after owner decision) |
| PERF-FULLSCAN:public.events | Medium | Every read is a full scan: 17 scans, 480,000 rows read, 0 index scans | public.events | none proposed yet (diagnosis first) |
| SEC-PRIV-ESCALATION:skilltest_creator | Medium | Login role with CREATEROLE and CREATEDB; `skilltest_reader` is a member of it | roles skilltest_creator, skilltest_reader | none proposed (owner decision) |
| SEC-DEFINER:public.skilltest_definer, SEC-DEFINER:public.dblink_connect_u | Medium | SECURITY DEFINER functions owned by a superuser | 3 functions in public | none proposed (review) |
| IDX-DUPLICATE:public.orders.idx_orders_date_dup | Low | Exact duplicate of `idx_orders_date` | public.orders | L3 |
| IDX-OVERLAP:public.orders.idx_orders_customer | Low | Leading-column prefix of `idx_orders_customer_date` | public.orders | none proposed |
| IDX-UNUSED:public.orders.{idx_orders_customer_date, idx_orders_customer, idx_orders_date, idx_orders_date_dup, idx_orders_status_unused} | Low | Zero scans, in a window of seconds | public.orders | none proposed |
| HEALTH-BLOAT and HEALTH-STALE-STATS: public.bloat_demo, public.stale_demo | Low | 50% and 40% dead rows; statistics stale by the same share | 2 tables | none proposed (L1 maintenance if it persists) |
| IDX-BLOAT:public.{idx_customers_email, products_sku_unique, customers_pkey, bloat_demo_pkey, stale_demo_pkey} | Low | Estimated 38–64% B-tree bloat, about 1.85 MB in total (`index-audit` → `btree_bloat_estimate`). This is an estimate and too small to justify a rebuild. | 5 indexes | none proposed |
| SEC-RLS-NO-POLICY:public.rls_demo | Low | Row-level security enabled with no policy, so non-owners see no rows; the table is empty (`security-audit` → `rls_no_policies`). Confirm it is intentional. | public.rls_demo | none proposed |
| SEC-CROSS-DB:skilltest_creator, skilltest_monitor, skilltest_reader | Low | All three roles can also connect to `postgres` and `template1`, the default PUBLIC CONNECT (`security-audit` → `cross_database_access`) | databases postgres, template1 | none proposed |
| HEALTH-NO-REPLICA:instance | Info | No streaming replica attached | instance | none proposed |
| PERF-CONFIG:instance | Info | Memory and planner settings are at PostgreSQL defaults | instance | none proposed (configuration is out of scope) |
| SEC-RLS-OFF:public.{bloat_demo, customers, events, orders, products, stale_demo} | Info | No row-level security (`security-audit` → `tables_without_rls`). This matters only if per-tenant or per-user row isolation is a requirement. | 6 tables | none proposed |
| SEC-NO-EXPIRY:all roles | Info | No role has a password expiry (`security-audit` → `role_overview`, `password_expires` empty). Password policy may live in external authentication, which this audit cannot see. | 5 roles | none proposed |

### SEC-PUBLIC-ACCESS:public.customers — Customer table readable by every role

- **Severity:** Critical — a table that appears to hold personal data (20,000 rows, with an index on `email`) can be read by any role that can authenticate. Every non-superuser login role can connect to this database.
- **Evidence:** `security-audit.sql` → `public_accessible_tables`, `public_schema_privileges`, `cross_database_access`
  ```
  section|schemaname|tablename|tableowner|public_privileges
  public_accessible_tables|public|customers|postgres|{SELECT}

  section|schema_name|access_control_list
  public_schema_privileges|public|{pg_database_owner=UC/pg_database_owner,=U/pg_database_owner}

  cross_database_access|skilltest_creator|skilltest|t
  cross_database_access|skilltest_monitor|skilltest|t
  cross_database_access|skilltest_reader|skilltest|t
  ```
- **Impact:** Any credential for this server, including the monitoring account used for this audit, can read the full customer list. A leaked low-privilege password becomes a customer-data breach.
- **Confidence:** The grant is confirmed. That the table holds personal data is likely, inferred from its name and the `idx_customers_email` index; the column list is not in the outputs. Who can reach the server depends on `pg_hba.conf`, which this audit cannot see.
- **Recommendation:** Grant SELECT explicitly to the roles that need it, then revoke it from PUBLIC, in one transaction. First list who depends on the PUBLIC grant. This is read-only (L0) and must be run as the table owner or a superuser, because other roles see only their own grants:
  ```sql
  SELECT grantee, privilege_type
  FROM information_schema.role_table_grants
  WHERE table_schema = 'public' AND table_name = 'customers';
  ```
- **Risk level of the change:** L3 (access change) — **Approval:** the CTO or data owner, plus the DBA who will run it, before anything runs. It also needs the list of roles that must keep access and a staging run first. Any application or report that reads `customers` only through the PUBLIC grant will fail with "permission denied" until it is granted explicitly.
- **Change:**
  ```sql
  -- PROPOSAL — do not run without approval. Replace <role> with each role confirmed to need access.
  BEGIN;
  GRANT SELECT ON public.customers TO <role>;
  REVOKE SELECT ON public.customers FROM PUBLIC;
  COMMIT;
  ```
- **Rollback:**
  ```sql
  -- Condition: a legitimate application or report gets "permission denied for table customers"
  -- and the correct explicit grant cannot be identified immediately.
  GRANT SELECT ON public.customers TO PUBLIC;
  -- Verification: SELECT relacl FROM pg_class WHERE oid = 'public.customers'::regclass;  -- shows "=r/postgres" again
  ```
- **Verification:** `SELECT relacl FROM pg_class WHERE oid = 'public.customers'::regclass;` no longer contains an entry starting with `=r`. A re-run of `security-audit.sql` returns no row for `customers` in `public_accessible_tables`. Application read paths on `customers` are tested with their real roles.

### SEC-DEFAULT-PRIVS:postgres.public — Future tables become world-readable automatically

- **Severity:** High — this is the mechanism that will recreate the finding above on every new table `postgres` creates in `public`.
- **Evidence:** `security-audit.sql` → `default_privileges`
  ```
  section|granting_role|schema|object_type|access_control_list
  default_privileges|postgres|public|r|{=r/postgres}
  ```
- **Impact:** Each new table created by `postgres` in `public` is readable by every role from the moment it exists, with nobody having decided that.
- **Confidence:** Confirmed for objects created by `postgres`. Default privileges of other creating roles may not be visible to the monitoring role.
- **Recommendation:** Remove the default grant. Existing tables are not affected, so nothing that works today stops working. Future tables will need explicit grants.
- **Risk level of the change:** L3 (access change) — **Approval:** the CTO or data owner and the DBA, before anything runs. Deployment and migration scripts that rely on new tables being readable without a GRANT must be reviewed first.
- **Change:**
  ```sql
  -- PROPOSAL — do not run without approval.
  ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
    REVOKE SELECT ON TABLES FROM PUBLIC;
  ```
- **Rollback:**
  ```sql
  -- Condition: a deployment creates tables that an application cannot read and the
  -- migration cannot be corrected with an explicit GRANT in time.
  ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
    GRANT SELECT ON TABLES TO PUBLIC;
  -- Tables created in between keep whatever privileges they were created with.
  ```
- **Verification:** `SELECT defaclrole::regrole, defaclnamespace::regnamespace, defaclobjtype, defaclacl FROM pg_default_acl;` no longer shows `{=r/postgres}` for schema `public`. A table created on staging afterwards does not appear in `public_accessible_tables`.

### IDX-INVALID:public.events.idx_events_kind_invalid — Invalid unique index left by a failed build

- **Severity:** High — the planner ignores an invalid index, but writes can still pay for it. A half-built unique index can also reject inserts with uniqueness errors although the constraint was never successfully established.
- **Evidence:** `index-audit.sql` → `invalid_indexes`
  ```
  section|schemaname|tablename|indexname|index_size|indexdef
  invalid_indexes|public|events|idx_events_kind_invalid|0 bytes|CREATE UNIQUE INDEX idx_events_kind_invalid ON public.events USING btree (kind)
  ```
- **Impact:** A build, most likely `CREATE UNIQUE INDEX CONCURRENTLY`, failed and nobody cleaned up. The index serves no query. Depending on its internal state it may still be maintained on every insert into `events`, or produce unexpected duplicate-key errors.
- **Confidence:** The invalid state is confirmed. Why the build failed is not known. A unique index on a column called `kind` in a 30,000-row table suggests duplicates made it fail and that UNIQUE was not what was intended, but the owner must confirm that.
- **Recommendation:** Drop the invalid index. Before that, check its state and whether inserts into `events` are failing (L0):
  ```sql
  SELECT indexrelid::regclass, indisvalid, indisready, indislive
  FROM pg_index WHERE indexrelid = 'public.idx_events_kind_invalid'::regclass;
  ```
  If an index on `kind` is wanted, that is a separate proposal after the diagnosis in PERF-FULLSCAN:public.events. It should not be bundled with this drop.
- **Risk level of the change:** L3 (DROP INDEX) — **Approval:** the DBA and the application owner of `events`, plus confirmation that a recent backup exists and has been restore-tested. Run on staging first. Before running: no long-running transactions on `events`, no other DDL in progress on it, and the index list of `events` re-read to confirm it still matches this report.
- **Change:**
  ```sql
  -- PROPOSAL — do not run without approval. Cannot run inside a transaction block.
  DROP INDEX CONCURRENTLY public.idx_events_kind_invalid;
  ```
- **Rollback:**
  ```sql
  -- NOT CLEANLY REVERSIBLE in the strict sense: the state before the change is a broken
  -- index, and there is nothing of value to restore. Re-running the original definition
  -- either fails again or, if it succeeds, starts enforcing uniqueness on events.kind.
  -- That is a new behavior and needs its own approval:
  CREATE UNIQUE INDEX CONCURRENTLY idx_events_kind_invalid ON public.events USING btree (kind);
  -- Separate statement, not in a transaction. A failed build leaves an invalid index again.
  ```
- **Verification:** `SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid;` returns no rows, and inserts into `events` behave as before.

### SEC-SUPERUSER:skilltest_super — Second login superuser

- **Severity:** High — a superuser bypasses every permission check in every database on the instance, and this one is a named login account in addition to `postgres`. It stays High until someone states why it needs the attribute.
- **Evidence:** `security-audit.sql` → `superusers`, `role_overview`
  ```
  section|role_name|can_login|password_expires|status
  superusers|postgres|t||active
  superusers|skilltest_super|t||active

  role_overview|skilltest_super|t|f|f|t|f|f|-1|
  ```
- **Impact:** If this account's credential leaks, the attacker has full control of the instance: all data, all roles, and file and program access on the server.
- **Confidence:** The attribute is confirmed. Whether the role needs it is not known; that requires knowing what connects as `skilltest_super`.
- **Recommendation:** The owner should decide whether this account needs superuser. If an application or a person uses it for routine work, give it the specific privileges it needs instead. The statement below applies only if the answer is "not needed".
- **Risk level of the change:** L3 (role attribute change) — **Approval:** the CTO or security owner and the DBA, after identifying what connects as this role (connection logs, or `pg_stat_activity` sampled over a business cycle) and which objects it owns. Run on staging first.
- **Change:**
  ```sql
  -- PROPOSAL — do not run without approval and without the usage check above. Must be run by a superuser.
  ALTER ROLE skilltest_super NOSUPERUSER;
  ```
- **Rollback:**
  ```sql
  -- Condition: a job or tool that connects as skilltest_super fails with a permission error
  -- and cannot be fixed with a specific grant in time.
  ALTER ROLE skilltest_super SUPERUSER;
  ```
- **Verification:** `SELECT rolname, rolsuper FROM pg_roles WHERE rolname = 'skilltest_super';` returns `f`, and whatever uses the role still works.

### PERF-FULLSCAN:public.events — Every read of `events` is a full table scan

- **Severity:** Medium — `events` is the most-read table in the window and has no usable secondary index. At 30,000 rows and 1.6 MB each scan is cheap today, but the cost grows in step with the table.
- **Evidence:** `performance-review.sql` → `seq_scan_dominance`; `index-audit.sql` → `missing_index_candidates`, `index_overview`
  ```
  section|schemaname|table_name|seq_scan|idx_scan|seq_scan_pct|seq_tup_read|avg_rows_per_seq_scan|live_rows|table_size
  seq_scan_dominance|public|events|17|0|100.0|480000|28235|30000|1616 kB

  missing_index_candidates|public|events|17|480000|28235|0|30000|1616 kB
  index_overview|public|events|1616 kB|672 kB|41.6|2|17|0|0.0
  ```
- **Impact:** Each of those reads touched nearly every row. Of the table's two indexes, one is the invalid index above and the other was never scanned.
- **Confidence:** Needs confirmation. The counters cover a very short window and do not say which queries scan the table or on which column they filter. The scripts confirm `pg_stat_statements` is installed, but this audit contains no query text.
- **Next:** No change is proposed. The DBA should pull the statements that touch `events` from `pg_stat_statements` and take a plain `EXPLAIN` of each (L0). If they filter on a selective column, a non-unique `CREATE INDEX CONCURRENTLY` (L2) would be proposed separately, with its write-side assessment, and only after the invalid-index drop has been completed and measured. That keeps it to one change at a time on this table.

### SEC-PRIV-ESCALATION:skilltest_creator — Role that can create roles and databases, reachable from the "reader" role

- **Severity:** Medium — a login role holds CREATEROLE and CREATEDB, and `skilltest_reader` is a member of it. On PostgreSQL 16 and later CREATEROLE is limited to roles it administers, which bounds the damage.
- **Evidence:** `security-audit.sql` → `privilege_escalation_roles`, `role_memberships`
  ```
  section|role_name|can_create_db|can_create_roles|can_login
  privilege_escalation_roles|skilltest_creator|t|t|t

  section|member_role|member_of|admin_option
  role_memberships|skilltest_reader|skilltest_creator|f
  ```
- **Impact:** A session logged in as `skilltest_reader` can switch to `skilltest_creator` and then create roles and databases. An account whose name says "read-only" is not read-only.
- **Next:** The security owner should decide whether the membership is intended and whether `skilltest_creator` needs both attributes. Removing the membership or the attributes would be an L3 access change. It is not proposed here, because what depends on them is unknown.

### SEC-DEFINER:public.skilltest_definer, SEC-DEFINER:public.dblink_connect_u — Superuser-owned SECURITY DEFINER functions

- **Severity:** Medium — these functions run with superuser rights whoever calls them. The exposure depends on who may execute them, which the output does not show.
- **Evidence:** `security-audit.sql` → `security_definer_functions`, `installed_extensions`
  ```
  section|schema|function_name|owner|owner_is_superuser|arguments|is_security_definer
  security_definer_functions|public|dblink_connect_u|postgres|t|text|t
  security_definer_functions|public|dblink_connect_u|postgres|t|text, text|t
  security_definer_functions|public|skilltest_definer|postgres|t||t

  installed_extensions|dblink|1.2|public|REVIEW: enables cross-system access
  ```
- **Impact:** The two `dblink_connect_u` functions ship with the `dblink` extension and are a risk only if EXECUTE has been granted beyond superusers. `skilltest_definer` is custom code. Functions are executable by PUBLIC by default, so unless that was revoked, any role can run its body as superuser.
- **Next:** The DBA should run the query below (L0) and review the body of `skilltest_definer`. A NULL `proacl` means the default, where PUBLIC may execute. An empty `proconfig` means no pinned `search_path`. Separately, the owner should confirm `dblink` is still needed.
  ```sql
  SELECT p.oid::regprocedure, p.proacl, p.proconfig
  FROM pg_proc p
  WHERE p.prosecdef AND p.pronamespace = 'public'::regnamespace;
  ```

### IDX-DUPLICATE:public.orders.idx_orders_date_dup — Exact duplicate index

- **Severity:** Low — `orders` receives the most writes (60,000 inserts, 6 indexes), but it is 3.6 MB and the duplicate is 1.3 MB. It would become Medium as the table grows.
- **Evidence:** `index-audit.sql` → `duplicate_indexes`, `over_indexed_tables`
  ```
  section|table_name|index_a|index_b|size_a|size_b|def_a|def_b
  duplicate_indexes|orders|idx_orders_date|idx_orders_date_dup|1328 kB|1328 kB|CREATE INDEX idx_orders_date ON public.orders USING btree (order_date)|CREATE INDEX idx_orders_date_dup ON public.orders USING btree (order_date)

  over_indexed_tables|public|orders|3640 kB|8192 kB|225.1|6
  ```
- **Impact:** Every insert into `orders` maintains two identical indexes, and one of them buys nothing. The indexes on this table are already more than twice the size of its data.
- **Confidence:** Confirmed by the definitions, which are identical. This does not depend on the usage counters: any query `idx_orders_date_dup` can serve, `idx_orders_date` serves identically. Still to confirm: neither index is the table's replica identity or cluster index.
- **Recommendation:** Drop `idx_orders_date_dup` and keep `idx_orders_date`. This is the only index removal proposed in this report. No further change on `orders` should be considered until this one has been measured.
- **Risk level of the change:** L3 (DROP INDEX) — **Approval:** the DBA and the application owner of `orders`, plus confirmation that a recent backup exists and has been restore-tested. Run on staging first. Before running: no long-running transactions on `orders`, no other DDL in progress on it, and its index list re-read to confirm it still matches this report.
- **Change:**
  ```sql
  -- PROPOSAL — do not run without approval. Cannot run inside a transaction block.
  DROP INDEX CONCURRENTLY public.idx_orders_date_dup;
  ```
- **Rollback:**
  ```sql
  -- Condition: any query on orders.order_date changes plan or regresses after the drop.
  -- Separate statement, not in a transaction. If the build fails it leaves an invalid
  -- index, which must be dropped before retrying.
  CREATE INDEX CONCURRENTLY idx_orders_date_dup ON public.orders USING btree (order_date);
  -- Verification: SELECT indexrelid::regclass, indisvalid FROM pg_index
  --               WHERE indexrelid = 'public.idx_orders_date_dup'::regclass;  -- indisvalid = t
  ```
- **Verification:** `SELECT indexname FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'orders';` lists `idx_orders_date` and not `idx_orders_date_dup`. A plain `EXPLAIN` of a query filtering on `order_date` shows the same plan before and after. Insert timing on `orders` is no worse than the baseline taken before the change.

### IDX-UNUSED (five indexes on public.orders) and IDX-OVERLAP:public.orders.idx_orders_customer — Candidates only

- **Severity:** Low — these come from heuristic sections on a statistics window of seconds. They are a list to watch, not a list to drop.
- **Evidence:** `index-audit.sql` → `unused_indexes`, `unused_index_total`, `overlapping_indexes`, `rarely_used_indexes`
  ```
  section|schemaname|table_name|index_name|index_size|index_size_bytes|times_used
  unused_indexes|public|orders|idx_orders_customer_date|2472 kB|2531328|0
  unused_indexes|public|orders|idx_orders_customer|1336 kB|1368064|0
  unused_indexes|public|orders|idx_orders_date|1328 kB|1359872|0
  unused_indexes|public|orders|idx_orders_date_dup|1328 kB|1359872|0
  unused_indexes|public|orders|idx_orders_status_unused|400 kB|409600|0
  unused_indexes|public|events|idx_events_kind_invalid|0 bytes|0|0
  unused_index_total|6|6864 kB

  overlapping_indexes|orders|idx_orders_customer|idx_orders_customer_date|1336 kB|CREATE INDEX idx_orders_customer ON public.orders USING btree (customer_id)|CREATE INDEX idx_orders_customer_date ON public.orders USING btree (customer_id, order_date)

  rarely_used_indexes|public|products|products_sku_unique|1048 kB|2|2|2
  rarely_used_indexes|public|customers|idx_customers_email|1376 kB|3|3|3
  ```
- **Impact:** If the pattern holds over real traffic, about 6.9 MB of indexes on `orders` are maintained on every insert and never read. Today that cannot be told apart from "the application has not run yet". `orders` shows 0 index scans and 7 sequential scans, and sequential scans are also counted for index builds and maintenance.
- **Next:** No change is proposed. Re-run `index-audit.sql` after the counters have covered a full business cycle, including month-end and any quarterly jobs, and compare the results by ID. `products_sku_unique` enforces a uniqueness rule and is not a removal candidate however rarely it is read. The sixth row (`idx_events_kind_invalid`) is covered by IDX-INVALID.

### HEALTH-BLOAT and HEALTH-STALE-STATS: public.bloat_demo, public.stale_demo — Dead rows and stale statistics

- **Severity:** Low — both tables are under 2 MB and were read once each. The timestamps show the updates happened seconds before the audit, so autovacuum had not yet had a cycle to act.
- **Evidence:** `health-check.sql` → `vacuum_status`, `stale_stats` (the same rows appear in `bloat_candidates`)
  ```
  section|schemaname|table_name|n_dead_tup|last_vacuum|last_autovacuum|last_analyze|last_autoanalyze|autovacuum_threshold|vacuum_status
  vacuum_status|public|bloat_demo|5000|2026-12-01 20:55:04.918177+00||2026-12-01 20:55:04.920477+00||2050|OVERDUE
  vacuum_status|public|stale_demo|4000|2026-12-01 20:55:04.92401+00||2026-12-01 20:55:04.925858+00||2050|OVERDUE

  section|schemaname|table_name|live_rows|mods_since_analyze|mod_pct_since_analyze|last_analyze|last_autoanalyze
  stale_stats|public|bloat_demo|10000|5000|50.0|2026-12-01 20:55:04.920477+00|
  stale_stats|public|stale_demo|10000|4000|40.0|2026-12-01 20:55:04.925858+00|
  ```
- **Impact:** None measurable now. It becomes a real finding only if the dead rows are still there later, which would mean autovacuum is not doing its job. No table in the database has ever been autovacuumed or autoanalyzed, which is consistent with the 8-second uptime but worth confirming.
- **Next:** The DBA should re-read `pg_stat_user_tables` for these two tables after a few minutes of uptime. If `last_autovacuum` is still empty, check that autovacuum is enabled (the scripts do not report it) and look for long-lived transactions. A manual `VACUUM (ANALYZE)` is L1 maintenance for the DBA to schedule, and is not proposed here.

### HEALTH-NO-REPLICA:instance — No streaming replica attached

- **Severity:** Info — whether this is a problem depends on whether a standby is supposed to exist.
- **Evidence:** `health-check.sql` → the replication section (`client_addr|state|sent_lsn|…|replay_lag_pretty`) returned its header and no rows. A `pg_monitor` member can read this view, so the empty result means no standby was connected at that moment.
- **Impact:** If the production design includes a standby, it is disconnected, which would be a Critical finding. If it does not, the primary has no streaming failover target and recovery depends entirely on backups, which this audit cannot see.
- **Next:** The infrastructure owner should confirm the intended topology and the backup and restore-test status.

### PERF-CONFIG:instance — Settings at PostgreSQL defaults

- **Severity:** Info — configuration is outside the scope of this audit and no change is proposed. With a 32 MB database the defaults cost nothing today.
- **Evidence:** `performance-review.sql` → `config_review`; `health-check.sql` → `temp_files`
  ```
  config_review|shared_buffers|16384|8kB|Recommend ~25% of total RAM
  config_review|effective_cache_size|524288|8kB|Recommend ~50-75% of total RAM
  config_review|work_mem|4096|kB|Low values cause disk sorts; high values risk OOM with many connections
  config_review|maintenance_work_mem|65536|kB|Higher = faster VACUUM/CREATE INDEX
  config_review|random_page_cost|4||Use 1.1-1.5 for SSD storage
  config_review|effective_io_concurrency|1||Use 200 for SSD storage

  temp_files|skilltest|1|2056 kB
  ```
- **Impact:** `shared_buffers` is 128 MB, `work_mem` 4 MB, and the planner cost settings assume spinning disks. One operation already spilled 2 MB to a temporary file. The server's RAM and storage type are not known to this audit, so no target values are given.
- **Next:** The infrastructure owner should review these against the actual hardware.

## Checked and Found Healthy

- **Buffer cache** — `health-check` → `cache_overall`: 99.95% hit ratio (1,668,930 hits, 843 reads); `cache_per_table`: 100% on all six tables with data. The whole database fits in memory.
- **Connection headroom** — `health-check` → `connection_usage`: 1 of 100 connections, none idle in transaction. This is a single snapshot.
- **Database size** — `health-check` → `database_size`, `table_sizes`: 32 MB in total; the largest table, `orders`, is 12 MB with its indexes.
- **Public schema is not writable by PUBLIC** — `security-audit` → `public_schema_privileges`: PUBLIC holds USAGE only. The script flags `search_path = "$user", public` for review, but with this ACL an ordinary role cannot plant objects in `public`. `CREATE` privileges granted to individual roles were not listed.
- **Audit role is least-privilege** — `security-audit` → `role_overview`, `role_memberships`: `skilltest_monitor` has no superuser, CREATEDB, CREATEROLE, replication or BYPASSRLS attribute, and is a member of `pg_monitor` only.
- **Dead rows on the main tables** — `health-check` → `table_sizes`: 0 dead rows on `orders`, `customers`, `products` and `events`.

## Coverage Limits

- **Statistics window.** At most seconds of activity beyond the data load. All usage-based sections (`unused_indexes`, `rarely_used_indexes`, `seq_scan_dominance`, `write_read_ratio`, `missing_index_candidates`, `write_heavy_tables`) describe that window and not the production workload. For the next audit, let the counters cover a full business cycle and record `stats_reset` from `pg_stat_database`.
- **No query-level data.** `performance-review` confirms `pg_stat_statements` is installed (`query_stats_note`), but its output has no top-query section. This report therefore has no slowest or most frequent statements and no plan analysis. The next audit needs the top-query templates run and the affected statements explained.
- **Sessions, locks and long transactions.** `health-check` returned no rows for long-running queries, idle-in-transaction sessions and blocking chains. The only connection on the server was the audit's own, so this says nothing about contention under load. Sample these during business hours.
- **Checkpoints.** `performance-review` → `checkpoint_activity` shows 0 timed and 1 requested checkpoint. One checkpoint is not a pattern.
- **Authentication and network exposure.** `pg_hba.conf`, password policy and external authentication are not visible from SQL (`authentication_review_note`). Who can reach the server, and how, was not assessed.
- **TLS.** `current_connection_ssl` is `f`, but `server_addr` and `server_port` are empty in `engine_info`, which means the audit connected over a local Unix socket, where TLS does not apply. The per-session SSL section returned no rows because there were no other sessions. Whether remote clients are required to use TLS is unknown; check `ssl` and the `hostssl` rules in `pg_hba.conf`.
- **Privileges seen by a non-superuser.** The column-privilege section returned no rows, and some catalog views show only grants that involve the connected role. Table-level and column-level grants to individual roles, EXECUTE grants on functions, and default privileges of other roles may exist unseen. A complete security audit requires running `security-audit.sql` as a superuser or having the owner supply the grants.
- **Environment verification.** Primary/replica status and the role's database-level CREATE privilege come from the requester and from inference; they are not in the script output. Include the engine guide's environment check in the next run.
- **Backups.** Not covered by any script. Every L3 proposal above depends on the owner confirming a restore-tested backup.
- **Bloat figures.** `btree_bloat_estimate` is a statistical estimate, least reliable on text-key indexes, and here it rests on statistics seconds old.

## Changes Since Previous Audit

First audit — this report is the baseline.

## Recommended Next Steps

Each change is made on its own, on staging first, with its verification run before the next one starts.

1. Confirm that the outputs come from the intended production instance, and why it had restarted 8 seconds earlier (L0).
2. Run the read-only checks named in the findings (L0): grants on `customers`, what connects as `skilltest_super`, ACL and settings of the SECURITY DEFINER functions, the state of `idx_events_kind_invalid`, and the intended replica topology and backup status.
3. SEC-PUBLIC-ACCESS:public.customers — grant explicitly, then revoke SELECT from PUBLIC (L3; approval by CTO or data owner, and DBA).
4. SEC-DEFAULT-PRIVS:postgres.public — remove the default grant to PUBLIC (L3; same approval).
5. IDX-INVALID:public.events.idx_events_kind_invalid — drop the invalid index (L3; DBA and application owner; backup confirmed).
6. SEC-SUPERUSER:skilltest_super — the owner decides; remove the attribute if it is not needed (L3).
7. SEC-PRIV-ESCALATION:skilltest_creator and SEC-DEFINER — the owner decides on the membership, the attributes and the function grants. Any resulting change is L3 and gets its own proposal.
8. PERF-FULLSCAN:public.events — identify and explain the queries (L0). An index (L2) would be proposed separately, after step 5 has been measured.
9. IDX-DUPLICATE:public.orders.idx_orders_date_dup — drop the duplicate (L3; DBA and application owner; backup confirmed).
10. Re-audit after a full business cycle, with query-level statistics and a security run that can see all grants, and compare against this baseline by finding ID. Decide on IDX-UNUSED and IDX-OVERLAP only then.

## Appendix: Raw Output

The full script output is delivered alongside this report as four files in `evals/files/postgresql-audit/`: `health-check.out`, `index-audit.out`, `performance-review.out` and `security-audit.out`. The rows quoted under each finding are copied from those files unchanged.
