-- =============================================================================
-- Verifies the Phase 0 timeout-guard claim: after a CLIENT timeout, an open
-- transaction stays open unless SET XACT_ABORT ON.
-- MUST be run with a short client timeout (the runners use sqlcmd -t 2) and
-- WITHOUT -b, so sqlcmd continues with the next batch after the timeout.
-- Expected output lines:  xact_abort_off|1   and   xact_abort_on|0
-- The UPDATE is a no-op (Total = Total) and is rolled back in every path.
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT OFF;
BEGIN TRAN;
UPDATE dbo.Orders SET Total = Total WHERE OrderID = 1;
WAITFOR DELAY '00:00:05';   -- exceeds the 2 s client timeout
COMMIT;
GO
SELECT 'xact_abort_off' AS test, @@TRANCOUNT AS trancount_after_timeout;
IF @@TRANCOUNT > 0 ROLLBACK;
GO
SET XACT_ABORT ON;
BEGIN TRAN;
UPDATE dbo.Orders SET Total = Total WHERE OrderID = 1;
WAITFOR DELAY '00:00:05';
COMMIT;
GO
SELECT 'xact_abort_on' AS test, @@TRANCOUNT AS trancount_after_timeout;
IF @@TRANCOUNT > 0 ROLLBACK;
GO
