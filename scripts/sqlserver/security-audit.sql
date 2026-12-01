-- =============================================================================
-- SQL Server Security Audit (L0 — read-only, privileged metadata access required)
-- =============================================================================
-- Scans for common security risks: overprivileged logins, weak SQL logins,
-- disabled password policy, risky surface-area options, TRUSTWORTHY and
-- ownership chains, public/guest exposure, impersonation and encryption.
-- Run in the context of the TARGET database. Server-level sections read
-- server-scope catalog views (sys.server_principals, sys.sql_logins,
-- sys.configurations, sys.databases) — no other database is queried.
--
-- Permissions: VIEW SERVER STATE and VIEW ANY DEFINITION for full results.
-- Weak-password detection (PWDCOMPARE) needs CONTROL SERVER to read
-- password_hash; without it the section reports 'UNKNOWN', it does not pass.
-- This script is read-only, but it is not expected to succeed fully under a
-- minimal monitoring role.
--
-- Azure SQL Database: logins, server roles and sp_configure live in the
-- logical server's master database; those sections emit a note instead.
--
-- Batches are separated by GO (client separator, not T-SQL): an MCP tool or
-- driver must send each batch separately.
--
-- Sections:
--   1. Login Overview
--   2. sysadmin / Privileged Server Roles & CONTROL SERVER Grants
--   3. Weak SQL Logins (blank password, password = login name)
--   4. Password Policy Disabled (CHECK_POLICY / CHECK_EXPIRATION)
--   5. sa Account Status
--   6. Surface Area Configuration (xp_cmdshell, CLR, ...)
--   7. TRUSTWORTHY, Database Owner & Ownership Chaining
--   8. Privileged Database Role Members
--   9. Permissions Granted to public and guest
--  10. Orphaned Database Users
--  11. Impersonation (EXECUTE AS) Modules & IMPERSONATE Grants
--  12. Connection Encryption & TDE
--  13. Linked Servers
-- =============================================================================
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;                         -- required by XML methods; the classic sqlcmd defaults to OFF
SET LOCK_TIMEOUT 5000;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
GO

-- ---------------------------------------------------------------------------
-- 1. LOGIN OVERVIEW
-- ---------------------------------------------------------------------------
IF CAST(SERVERPROPERTY('EngineEdition') AS int) = 5
    SELECT 'login_overview' AS section,
           'Azure SQL Database: review logins from the logical server master database.' AS note;
ELSE
    SELECT
        'login_overview' AS section,
        sp.name AS login_name,
        sp.type_desc,
        sp.is_disabled,
        sp.create_date,
        sp.default_database_name,
        sl.is_policy_checked,
        sl.is_expiration_checked,
        CASE sp.type
            WHEN 'S' THEN 'SQL authentication — review password policy (sections 3–4)'
            WHEN 'U' THEN 'Windows login'
            WHEN 'G' THEN 'Windows group — membership managed outside SQL Server'
            WHEN 'E' THEN 'External (Microsoft Entra) login'
            WHEN 'X' THEN 'External (Microsoft Entra) group'
            ELSE sp.type_desc
        END AS auth_note
    FROM sys.server_principals sp
    LEFT JOIN sys.sql_logins sl ON sl.principal_id = sp.principal_id
    WHERE sp.type IN ('S', 'U', 'G', 'E', 'X')
      AND sp.name NOT LIKE '##%##'
    ORDER BY sp.type, sp.name;
GO

-- ---------------------------------------------------------------------------
-- 2. SYSADMIN / PRIVILEGED SERVER ROLES & CONTROL SERVER GRANTS
-- ---------------------------------------------------------------------------
-- securityadmin can grant itself sysadmin-equivalent rights: treat as sysadmin.
IF CAST(SERVERPROPERTY('EngineEdition') AS int) = 5
    SELECT 'privileged_server_roles' AS section,
           'Azure SQL Database: review server roles from the logical server master database.' AS note;
ELSE
BEGIN
    SELECT
        'privileged_server_roles' AS section,
        r.name AS server_role,
        m.name AS member_name,
        m.type_desc AS member_type,
        m.is_disabled,
        CASE r.name
            WHEN 'sysadmin' THEN 'Full control of the instance — minimize'
            WHEN 'securityadmin' THEN 'Can grant itself sysadmin-equivalent rights — treat as sysadmin'
            WHEN 'serveradmin' THEN 'Can change server configuration and shut down'
            ELSE 'Review'
        END AS risk_note
    FROM sys.server_role_members rm
    JOIN sys.server_principals r ON r.principal_id = rm.role_principal_id
    JOIN sys.server_principals m ON m.principal_id = rm.member_principal_id
    WHERE r.name IN ('sysadmin', 'securityadmin', 'serveradmin', 'setupadmin')
      AND m.name NOT LIKE 'NT SERVICE\%'
      AND m.name NOT LIKE '##%##'
    ORDER BY r.name, m.name;

    SELECT
        'dangerous_server_permissions' AS section,
        p.name AS grantee,
        sp.permission_name,
        sp.state_desc,
        CASE sp.permission_name
            WHEN 'CONTROL SERVER' THEN 'Equivalent to sysadmin for most purposes'
            WHEN 'IMPERSONATE ANY LOGIN' THEN 'Can become any login, including sysadmin members'
            WHEN 'ALTER ANY LOGIN' THEN 'Can reset passwords of other logins'
            WHEN 'ALTER ANY SERVER ROLE' THEN 'Can change server role membership'
            WHEN 'ALTER SERVER STATE' THEN 'Can clear caches and wait stats'
            ELSE ''
        END AS risk_note
    FROM sys.server_permissions sp
    JOIN sys.server_principals p ON p.principal_id = sp.grantee_principal_id
    WHERE sp.permission_name IN ('CONTROL SERVER', 'IMPERSONATE ANY LOGIN', 'ALTER ANY LOGIN',
                                 'ALTER ANY SERVER ROLE', 'ALTER SERVER STATE')
      AND sp.state IN ('G', 'W')
      AND p.name NOT LIKE '##%##'
      AND p.name NOT LIKE 'NT SERVICE\%'
    ORDER BY sp.permission_name, p.name;
END
GO

-- ---------------------------------------------------------------------------
-- 3. WEAK SQL LOGINS (blank password, password = login name)
-- ---------------------------------------------------------------------------
-- PWDCOMPARE only hashes the candidate and compares it — nothing is changed.
IF CAST(SERVERPROPERTY('EngineEdition') AS int) = 5
    SELECT 'weak_sql_logins' AS section,
           'Azure SQL Database: run from the logical server master database.' AS note;
ELSE
BEGIN
    SELECT
        'password_hash_visibility' AS section,
        COUNT(*) AS sql_logins,
        SUM(CASE WHEN password_hash IS NULL THEN 1 ELSE 0 END) AS hash_not_visible,
        CASE WHEN SUM(CASE WHEN password_hash IS NULL THEN 1 ELSE 0 END) > 0
             THEN 'UNKNOWN for some logins: CONTROL SERVER required to test passwords'
             ELSE 'ok: all SQL login hashes visible' END AS note
    FROM sys.sql_logins
    WHERE name NOT LIKE '##%##';

    SELECT
        'weak_sql_logins' AS section,
        name AS login_name,
        is_disabled,
        CASE
            WHEN PWDCOMPARE('', password_hash) = 1 THEN 'BLANK PASSWORD'
            WHEN PWDCOMPARE(name, password_hash) = 1 THEN 'PASSWORD = LOGIN NAME'
        END AS finding,
        is_policy_checked
    FROM sys.sql_logins
    WHERE name NOT LIKE '##%##'
      AND password_hash IS NOT NULL
      AND (PWDCOMPARE('', password_hash) = 1 OR PWDCOMPARE(name, password_hash) = 1)
    ORDER BY name;
END
GO

-- ---------------------------------------------------------------------------
-- 4. PASSWORD POLICY DISABLED
-- ---------------------------------------------------------------------------
IF CAST(SERVERPROPERTY('EngineEdition') AS int) <> 5
    SELECT
        'password_policy_disabled' AS section,
        name AS login_name,
        is_disabled,
        is_policy_checked,
        is_expiration_checked,
        CASE WHEN is_policy_checked = 0
             THEN 'REVIEW: CHECK_POLICY = OFF — no complexity/lockout enforcement'
             ELSE 'CHECK_EXPIRATION = OFF — acceptable for service accounts with rotation' END AS risk_note
    FROM sys.sql_logins
    WHERE name NOT LIKE '##%##'
      AND (is_policy_checked = 0 OR is_expiration_checked = 0)
    ORDER BY is_policy_checked, name;
GO

-- ---------------------------------------------------------------------------
-- 5. SA ACCOUNT STATUS
-- ---------------------------------------------------------------------------
IF CAST(SERVERPROPERTY('EngineEdition') AS int) <> 5
    SELECT
        'sa_account' AS section,
        name AS current_name,
        is_disabled,
        CASE WHEN name = 'sa' AND is_disabled = 0 THEN 'REVIEW: sa enabled under its well-known name'
             WHEN is_disabled = 0 THEN 'sa renamed but enabled'
             ELSE 'ok: disabled' END AS risk_note,
        CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS int) AS windows_auth_only
    FROM sys.server_principals
    WHERE principal_id = 1;
GO

-- ---------------------------------------------------------------------------
-- 6. SURFACE AREA CONFIGURATION
-- ---------------------------------------------------------------------------
IF CAST(SERVERPROPERTY('EngineEdition') AS int) = 5
    SELECT 'surface_area' AS section,
           'Azure SQL Database: xp_cmdshell, CLR and sp_configure options are not applicable.' AS note;
ELSE
    SELECT
        'surface_area' AS section,
        name AS option_name,
        CAST(value_in_use AS int) AS value_in_use,
        CASE
            WHEN name = 'clr strict security' AND CAST(value_in_use AS int) = 0
            THEN 'REVIEW: CLR strict security disabled — SAFE assemblies can escape the sandbox'
            WHEN name = 'clr strict security' THEN 'ok'
            WHEN name = 'remote admin connections' THEN 'Informational: DAC reachable remotely when 1'
            WHEN CAST(value_in_use AS int) = 1 THEN 'REVIEW: enabled'
            ELSE 'ok: disabled'
        END AS risk_note,
        CASE name
            WHEN 'xp_cmdshell' THEN 'Runs OS commands as the service account'
            WHEN 'clr enabled' THEN 'Allows .NET assemblies inside the engine'
            WHEN 'clr strict security' THEN 'Treats all assemblies as UNSAFE unless signed (2017+)'
            WHEN 'Ole Automation Procedures' THEN 'COM objects from T-SQL'
            WHEN 'Ad Hoc Distributed Queries' THEN 'OPENROWSET/OPENDATASOURCE to arbitrary sources'
            WHEN 'cross db ownership chaining' THEN 'Ownership chains across databases (instance-wide)'
            WHEN 'external scripts enabled' THEN 'R/Python execution via sp_execute_external_script'
            WHEN 'Database Mail XPs' THEN 'Outbound mail from the engine'
            WHEN 'scan for startup procs' THEN 'Procedures that run automatically at startup'
            ELSE ''
        END AS description
    FROM sys.configurations
    WHERE name IN ('xp_cmdshell', 'clr enabled', 'clr strict security', 'Ole Automation Procedures',
                   'Ad Hoc Distributed Queries', 'cross db ownership chaining', 'remote admin connections',
                   'external scripts enabled', 'Database Mail XPs', 'scan for startup procs')
    ORDER BY CASE WHEN CAST(value_in_use AS int) = 1 AND name NOT IN ('clr strict security', 'remote admin connections')
                  THEN 0 ELSE 1 END, name;
GO

-- ---------------------------------------------------------------------------
-- 7. TRUSTWORTHY, DATABASE OWNER & OWNERSHIP CHAINING
-- ---------------------------------------------------------------------------
-- TRUSTWORTHY ON + an owner in sysadmin lets any db_owner of that database
-- escalate to sysadmin. msdb ships with TRUSTWORTHY ON by design.
SELECT
    'database_trust_and_owner' AS section,
    d.name AS database_name,
    CASE WHEN d.database_id = DB_ID() THEN 1 ELSE 0 END AS is_current_db,
    SUSER_SNAME(d.owner_sid) AS owner_name,
    IS_SRVROLEMEMBER('sysadmin', SUSER_SNAME(d.owner_sid)) AS owner_is_sysadmin,
    d.is_trustworthy_on,
    d.is_db_chaining_on,
    CASE
        WHEN d.name = 'msdb' THEN 'expected (system default)'
        WHEN d.is_trustworthy_on = 1 AND IS_SRVROLEMEMBER('sysadmin', SUSER_SNAME(d.owner_sid)) = 1
        THEN 'HIGH: TRUSTWORTHY ON with sysadmin owner — db_owner can escalate to sysadmin'
        WHEN d.is_trustworthy_on = 1 THEN 'REVIEW: TRUSTWORTHY ON'
        WHEN d.is_db_chaining_on = 1 AND d.name NOT IN ('master', 'tempdb') THEN 'REVIEW: cross-database ownership chaining ON'
        WHEN SUSER_SNAME(d.owner_sid) IS NULL THEN 'REVIEW: owner SID does not map to a login'
        ELSE 'ok'
    END AS risk_note
FROM sys.databases d
WHERE d.database_id = DB_ID()
   OR d.is_trustworthy_on = 1
   OR (d.is_db_chaining_on = 1 AND d.name NOT IN ('master', 'tempdb'))
ORDER BY is_current_db DESC, d.name;
GO

-- ---------------------------------------------------------------------------
-- 8. PRIVILEGED DATABASE ROLE MEMBERS (current database)
-- ---------------------------------------------------------------------------
SELECT
    'privileged_db_roles' AS section,
    r.name AS database_role,
    m.name AS member_name,
    m.type_desc AS member_type,
    CASE r.name
        WHEN 'db_owner' THEN 'Full control of the database'
        WHEN 'db_securityadmin' THEN 'Can manage permissions and role membership'
        WHEN 'db_accessadmin' THEN 'Can add or remove database users'
        WHEN 'db_ddladmin' THEN 'Can run any DDL'
        ELSE ''
    END AS risk_note
FROM sys.database_role_members rm
JOIN sys.database_principals r ON r.principal_id = rm.role_principal_id
JOIN sys.database_principals m ON m.principal_id = rm.member_principal_id
WHERE r.name IN ('db_owner', 'db_securityadmin', 'db_accessadmin', 'db_ddladmin')
  AND m.name <> 'dbo'
ORDER BY r.name, m.name;
GO

-- ---------------------------------------------------------------------------
-- 9. PERMISSIONS GRANTED TO public AND guest
-- ---------------------------------------------------------------------------
-- Every user is a member of public. guest with CONNECT lets any login without
-- a user in this database enter it (expected only in master, tempdb, msdb).
SELECT
    'public_guest_permissions' AS section,
    pr.name AS grantee,
    pe.class_desc,
    CASE pe.class
        WHEN 0 THEN DB_NAME()
        WHEN 1 THEN OBJECT_SCHEMA_NAME(pe.major_id) + '.' + OBJECT_NAME(pe.major_id)
        WHEN 3 THEN SCHEMA_NAME(pe.major_id)
        ELSE CAST(pe.major_id AS nvarchar(20))
    END AS securable,
    pe.permission_name,
    pe.state_desc,
    CASE
        WHEN pr.name = 'guest' AND pe.permission_name = 'CONNECT' AND pe.state IN ('G', 'W')
        THEN 'REVIEW: guest enabled — any login can enter this database'
        WHEN pr.name = 'public' THEN 'REVIEW: granted to every user'
        ELSE 'REVIEW: granted to guest'
    END AS risk_note
FROM sys.database_permissions pe
JOIN sys.database_principals pr ON pr.principal_id = pe.grantee_principal_id
WHERE pr.name IN ('public', 'guest')
  AND pe.state IN ('G', 'W')
  AND NOT (pe.class = 1 AND OBJECTPROPERTY(pe.major_id, 'IsMSShipped') = 1)
  AND NOT (pe.class = 1 AND OBJECT_SCHEMA_NAME(pe.major_id) = 'sys')
  -- default grants present in every database (Always Encrypted metadata)
  AND NOT (pr.name = 'public' AND pe.class = 0
           AND pe.permission_name IN ('VIEW ANY COLUMN ENCRYPTION KEY DEFINITION',
                                      'VIEW ANY COLUMN MASTER KEY DEFINITION'))
ORDER BY pr.name, pe.class, securable;
GO

-- ---------------------------------------------------------------------------
-- 10. ORPHANED DATABASE USERS
-- ---------------------------------------------------------------------------
-- SQL users whose SID has no matching login (typical after restore to another
-- instance). Contained users and users WITHOUT LOGIN are excluded.
IF CAST(SERVERPROPERTY('EngineEdition') AS int) <> 5
    SELECT
        'orphaned_users' AS section,
        dp.name AS user_name,
        dp.type_desc,
        dp.authentication_type_desc,
        dp.create_date
    FROM sys.database_principals dp
    LEFT JOIN sys.server_principals sp ON sp.sid = dp.sid
    WHERE dp.type IN ('S', 'U', 'G')
      AND dp.authentication_type = 1           -- INSTANCE (login-mapped)
      AND dp.principal_id > 4                  -- skip dbo, guest, INFORMATION_SCHEMA, sys
      AND sp.sid IS NULL
    ORDER BY dp.name;
GO

-- ---------------------------------------------------------------------------
-- 11. IMPERSONATION (EXECUTE AS) MODULES & IMPERSONATE GRANTS
-- ---------------------------------------------------------------------------
-- Equivalent of SECURITY DEFINER: modules that run as another principal.
SELECT
    'execute_as_modules' AS section,
    OBJECT_SCHEMA_NAME(m.object_id) AS schema_name,
    OBJECT_NAME(m.object_id) AS module_name,
    o.type_desc,
    CASE WHEN m.execute_as_principal_id = -2 THEN 'OWNER'
         ELSE USER_NAME(m.execute_as_principal_id) END AS executes_as,
    'REVIEW: runs with another principal''s permissions' AS risk_note
FROM sys.sql_modules m
JOIN sys.objects o ON o.object_id = m.object_id
WHERE m.execute_as_principal_id IS NOT NULL
  AND o.is_ms_shipped = 0
ORDER BY schema_name, module_name;

SELECT
    'impersonate_grants' AS section,
    grantee.name AS grantee,
    target.name AS can_impersonate,
    pe.state_desc
FROM sys.database_permissions pe
JOIN sys.database_principals grantee ON grantee.principal_id = pe.grantee_principal_id
JOIN sys.database_principals target ON target.principal_id = pe.major_id
WHERE pe.permission_name = 'IMPERSONATE'
  AND pe.class = 4
  AND pe.state IN ('G', 'W')
ORDER BY grantee.name;
GO

-- ---------------------------------------------------------------------------
-- 12. CONNECTION ENCRYPTION & TDE
-- ---------------------------------------------------------------------------
SELECT
    'connection_encryption' AS section,
    c.session_id,
    s.login_name,
    c.net_transport,
    c.auth_scheme,
    c.encrypt_option,
    CASE WHEN c.encrypt_option = 'TRUE' THEN 'encrypted'
         WHEN c.net_transport = 'Shared memory' THEN 'local shared memory'
         ELSE 'UNENCRYPTED' END AS status
FROM sys.dm_exec_connections c
JOIN sys.dm_exec_sessions s ON s.session_id = c.session_id
WHERE s.is_user_process = 1
  AND s.database_id = DB_ID()
ORDER BY c.encrypt_option, c.session_id;

SELECT
    'tde_status' AS section,
    d.name AS database_name,
    d.is_encrypted,
    k.encryption_state,
    k.key_algorithm,
    k.key_length,
    CASE WHEN d.is_encrypted = 1 THEN 'encrypted at rest (TDE)'
         ELSE 'REVIEW: not encrypted at rest (TDE off) — confirm storage-level encryption' END AS note
FROM sys.databases d
LEFT JOIN sys.dm_database_encryption_keys k ON k.database_id = d.database_id
WHERE d.database_id = DB_ID();
GO

-- ---------------------------------------------------------------------------
-- 13. LINKED SERVERS
-- ---------------------------------------------------------------------------
-- Linked servers mapped with fixed credentials let local users act remotely
-- with someone else's identity.
IF CAST(SERVERPROPERTY('EngineEdition') AS int) <> 5
    SELECT
        'linked_servers' AS section,
        s.name AS linked_server,
        s.product,
        s.provider,
        s.data_source,
        SUSER_SNAME(ll.local_principal_id) AS local_login,
        ll.uses_self_credential,
        ll.remote_name,
        CASE WHEN ll.uses_self_credential = 0 AND ll.remote_name IS NOT NULL
                  AND ll.local_principal_id = 0
             THEN 'HIGH: every local login maps to a fixed remote credential'
             WHEN ll.uses_self_credential = 0 AND ll.remote_name IS NOT NULL
             THEN 'REVIEW: fixed remote credential'
             ELSE 'ok' END AS risk_note
    FROM sys.servers s
    LEFT JOIN sys.linked_logins ll ON ll.server_id = s.server_id
    WHERE s.is_linked = 1
    ORDER BY s.name;
GO
