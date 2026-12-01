-- =============================================================================
-- Drop every test login created by 01-setup.sql (prefix skilltest_).
-- Idempotent. Called unconditionally by the test runners, even on failure.
-- =============================================================================
SET NOCOUNT ON;
DECLARE @name sysname, @sql nvarchar(400);
DECLARE c CURSOR LOCAL FAST_FORWARD FOR
    SELECT name FROM sys.server_principals
    WHERE name LIKE N'skilltest[_]%' AND type = 'S';
OPEN c;
FETCH NEXT FROM c INTO @name;
WHILE @@FETCH_STATUS = 0
BEGIN
    -- End any session still using the login before dropping it.
    DECLARE @spid int;
    DECLARE s CURSOR LOCAL FAST_FORWARD FOR
        SELECT session_id FROM sys.dm_exec_sessions WHERE login_name = @name;
    OPEN s;
    FETCH NEXT FROM s INTO @spid;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @sql = N'KILL ' + CAST(@spid AS nvarchar(10));
        EXEC (@sql);
        FETCH NEXT FROM s INTO @spid;
    END
    CLOSE s; DEALLOCATE s;

    SET @sql = N'DROP LOGIN ' + QUOTENAME(@name);
    EXEC (@sql);
    PRINT 'Dropped login ' + @name;
    FETCH NEXT FROM c INTO @name;
END
CLOSE c; DEALLOCATE c;

IF EXISTS (SELECT 1 FROM sys.server_principals WHERE name LIKE N'skilltest[_]%')
    RAISERROR(N'skilltest_ logins still present after teardown.', 16, 1);
GO
