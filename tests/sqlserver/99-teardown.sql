-- =============================================================================
-- Full teardown: drops skilltest_ logins and the SkillTest database.
-- The database is dropped ONLY if it carries the skilltest.owner marker set by
-- 01-setup.sql, so a foreign database that happens to be named SkillTest is
-- never touched.
-- Run:  sqlcmd -S localhost -E -C -i 98-drop-logins.sql -i 99-teardown.sql
-- =============================================================================
SET NOCOUNT ON;
GO
IF DB_ID(N'SkillTest') IS NOT NULL
BEGIN
    IF EXISTS (SELECT 1 FROM SkillTest.sys.extended_properties
               WHERE class = 0 AND name = N'skilltest.owner'
                 AND CAST(value AS nvarchar(100)) = N'sql-optimization-patterns')
    BEGIN
        ALTER DATABASE SkillTest SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
        DROP DATABASE SkillTest;
        PRINT 'Dropped database SkillTest';
    END
    ELSE
        RAISERROR(N'SkillTest exists but was not created by 01-setup.sql; not dropping it.', 16, 1);
END
ELSE
    PRINT 'SkillTest not present';
GO
