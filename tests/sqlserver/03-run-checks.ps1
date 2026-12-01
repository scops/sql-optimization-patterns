# =============================================================================
# SQL Server validation harness for scripts/sqlserver/*.sql (PowerShell port)
# =============================================================================
# Same checks as 03-run-checks.sh, for native Windows without bash.
# Creates the throwaway SkillTest database on a LOCAL instance, runs the four
# diagnostic scripts at compatibility level 100 and at the native level, and
# asserts that every seeded problem is detected, plus the documented claims.
#
# Usage:   powershell -ExecutionPolicy Bypass -File tests\sqlserver\03-run-checks.ps1 [-KeepDb] [-Server localhost]
# Auth:    Windows authentication (-E) and sqlcmd -C (trust the local dev
#          certificate - never use -C against a shared or production server).
#
# Cleanup is guaranteed by try/finally: skilltest_ logins are ALWAYS dropped,
# even when tests fail or the run is interrupted with Ctrl+C; the database is
# dropped too unless -KeepDb is given.
# Windows PowerShell 5.1 or PowerShell 7+. This file is ASCII-only on purpose.
# =============================================================================
param(
    [switch]$KeepDb,
    [string]$Server = 'localhost',
    [string]$Sqlcmd = 'sqlcmd'
)
$ErrorActionPreference = 'Continue'
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = (Resolve-Path (Join-Path $Here '..\..')).ProviderPath   # ProviderPath: plain path also for UNC (e.g. \\wsl.localhost\...)
$Out  = Join-Path $Here 'output'
if (Test-Path $Out) { Remove-Item -Recurse -Force $Out }
New-Item -ItemType Directory -Path $Out | Out-Null

$script:Passes = 0
$script:Fails = 0
$script:Completed = $false
function Pass([string]$m) { Write-Host "  PASS  $m"; $script:Passes++ }
function Fail([string]$m) { Write-Host "  FAIL  $m" -ForegroundColor Red; $script:Fails++ }

function Invoke-Sql([string[]]$SqlArgs) {
    # Returns output lines (CR stripped) and sets $script:LastExit
    $lines = & $Sqlcmd -S $Server -E -C @SqlArgs 2>&1 | ForEach-Object { "$_".TrimEnd("`r") }
    $script:LastExit = $LASTEXITCODE
    return ,$lines
}
function Invoke-Db([string[]]$SqlArgs) { return Invoke-Sql (@('-d', 'SkillTest') + $SqlArgs) }
function Get-Scalar([string]$q, [switch]$Default) {
    $a = @('-W', '-h', '-1', '-Q', "SET NOCOUNT ON; $q")
    $r = if ($Default) { Invoke-Sql $a } else { Invoke-Db $a }
    return ($r | Where-Object { $_ -ne '' } | Select-Object -First 1)
}
function Save([string[]]$lines, [string]$path) { Set-Content -Path $path -Value $lines -Encoding UTF8; return ,$lines }
function Expect($lines, [string]$re, [string]$m)    { if (@($lines | Where-Object { $_ -match $re }).Count -gt 0) { Pass $m } else { Fail $m } }
function ExpectNot($lines, [string]$re, [string]$m) { if (@($lines | Where-Object { $_ -match $re }).Count -gt 0) { Fail $m } else { Pass $m } }
function NoErrors($lines, [string]$name) {
    $errs = @($lines | Where-Object { $_ -match '^Msg \d+, Level (1[1-9]|2[0-5])' -or $_ -match 'Sqlcmd: Error' })
    if (@($lines | Where-Object { $_ -match '^section\|' }).Count -eq 0) { $errs += 'no section rows in output' }
    if ($errs.Count -eq 0) { Pass "${name}: no SQL errors" } else { Fail "${name}: $($errs.Count) SQL error(s)"; $errs | Select-Object -First 3 | ForEach-Object { Write-Host "        $_" } }
}

# --- Static read-only check (same rules as check_readonly.py) ----------------
$Forbidden = @('INSERT','UPDATE','DELETE','MERGE','CREATE','ALTER','DROP','TRUNCATE','GRANT','REVOKE','DENY',
               'DBCC','BACKUP','RESTORE','KILL','SHUTDOWN','RECONFIGURE','INTO','BULK','OPENROWSET',
               'OPENDATASOURCE','OPENQUERY','WRITETEXT','UPDATETEXT','USE','WAITFOR')
function Split-Sql([string]$sql) {
    $code = New-Object System.Text.StringBuilder
    $dyn = New-Object System.Collections.Generic.List[string]
    $i = 0; $n = $sql.Length
    while ($i -lt $n) {
        if ($i + 1 -lt $n -and $sql[$i] -eq '-' -and $sql[$i + 1] -eq '-') {
            $j = $sql.IndexOf("`n", $i); if ($j -lt 0) { $i = $n } else { $i = $j }
        } elseif ($i + 1 -lt $n -and $sql[$i] -eq '/' -and $sql[$i + 1] -eq '*') {
            $j = $sql.IndexOf('*/', $i + 2); if ($j -lt 0) { $i = $n } else { $i = $j + 2 }
        } elseif ($sql[$i] -eq "'") {
            $j = $i + 1; $buf = New-Object System.Text.StringBuilder
            while ($j -lt $n) {
                if ($sql[$j] -eq "'") {
                    if ($j + 1 -lt $n -and $sql[$j + 1] -eq "'") { [void]$buf.Append("'"); $j += 2; continue }
                    break
                }
                [void]$buf.Append($sql[$j]); $j++
            }
            $c = $code.ToString(); $tail = if ($c.Length -gt 40) { $c.Substring($c.Length - 40) } else { $c }
            if ($tail -match '(?i)sp_executesql\s*N?$') { $dyn.Add($buf.ToString()) }
            [void]$code.Append("''"); $i = $j + 1
        } else { [void]$code.Append($sql[$i]); $i++ }
    }
    return @{ Code = $code.ToString(); Dynamic = $dyn }
}
function Get-Violations([string]$code) {
    $v = @()
    foreach ($m in [regex]::Matches($code, '[A-Za-z_][A-Za-z_0-9]*')) { if ($Forbidden -contains $m.Value.ToUpper()) { $v += $m.Value.ToUpper() } }
    foreach ($m in [regex]::Matches($code, '(?i)\bEXEC(UTE)?\b\s*([\w.\[\]]+)')) {
        if (($m.Groups[2].Value -replace '[\[\]]', '').ToLower() -ne 'sys.sp_executesql') { $v += "EXEC $($m.Groups[2].Value)" }
    }
    foreach ($m in [regex]::Matches($code, '(?i)\bSET\b')) {
        $rest = $code.Substring($m.Index)
        if ($rest -notmatch '^(?i)SET\s+(NOCOUNT\s+ON|LOCK_TIMEOUT\s+\d+|TRANSACTION\s+ISOLATION\s+LEVEL\s+READ\s+UNCOMMITTED)\b') { $v += 'SET ...' }
    }
    if ($code -match '#\w') { $v += 'temp table' }
    if ($code -match '(?i)DECLARE\s+@\w+\s+TABLE') { $v += 'table variable' }
    return $v
}

try {
    Write-Host '== Static read-only check (scripts/sqlserver)'
    $ro = $true
    foreach ($f in Get-ChildItem (Join-Path $Root 'scripts\sqlserver\*.sql')) {
        $parts = Split-Sql ([IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8))
        $v = @(Get-Violations $parts.Code)
        foreach ($d in $parts.Dynamic) { $v += @(Get-Violations (Split-Sql $d).Code) }
        if ($v.Count -gt 0) { $ro = $false; Write-Host "  FAIL $($f.Name): $(($v | Sort-Object -Unique) -join ', ')" } else { Write-Host "  ok   $($f.Name)" }
    }
    if ($ro) { Pass 'no INSERT/UPDATE/DELETE/DDL/EXEC (other than sp_executesql) in any script' } else { Fail 'read-only check' }

    Write-Host '== Setup'
    if ((Get-Scalar "SELECT CASE WHEN DB_ID(N'SkillTest') IS NULL THEN 0 ELSE 1 END" -Default) -eq '1') {
        Write-Host '  SkillTest exists - tearing it down first (only if it carries the marker)'
        $r = Save (Invoke-Sql @('-b', '-i', (Join-Path $Here '98-drop-logins.sql'), '-i', (Join-Path $Here '99-teardown.sql'))) (Join-Path $Out 'pre-teardown.out')
        if ($script:LastExit -ne 0) { throw 'pre-teardown refused: see output\pre-teardown.out' }
    }
    $r = Save (Invoke-Sql @('-b', '-i', (Join-Path $Here '01-setup.sql'))) (Join-Path $Out 'setup.out')
    if ($script:LastExit -eq 0) { Pass '01-setup' } else { Fail '01-setup'; throw 'setup failed' }

    $EE      = Get-Scalar "SELECT CAST(SERVERPROPERTY('EngineEdition') AS int)"
    $Edition = Get-Scalar "SELECT CAST(SERVERPROPERTY('Edition') AS nvarchar(128))"
    $Version = Get-Scalar "SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(32))"
    $Native  = Get-Scalar "SELECT CAST(SERVERPROPERTY('ProductMajorVersion') AS int) * 10"
    Write-Host "  Instance: $Edition, version $Version, EngineEdition=$EE, native compatibility level=$Native"

    foreach ($Lvl in @('100', $Native)) {
        $D = Join-Path $Out "compat-$Lvl"; New-Item -ItemType Directory -Path $D | Out-Null
        Write-Host "== Compatibility level $Lvl"
        $null = Invoke-Db @('-b', '-Q', "ALTER DATABASE SkillTest SET COMPATIBILITY_LEVEL = $Lvl")
        if ((Get-Scalar 'SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID()') -eq $Lvl) { Pass "compatibility level is $Lvl" } else { Fail "compatibility level is $Lvl"; continue }

        $null = Save (Invoke-Db @('-b', '-i', (Join-Path $Here '02-workload.sql'))) (Join-Path $D 'workload.out')
        if ($script:LastExit -eq 0) { Pass '02-workload' } else { Fail '02-workload' }

        $res = @{}
        foreach ($S in @('performance-review', 'health-check', 'index-audit', 'security-audit')) {
            $res[$S] = Save (Invoke-Db @('-W', '-s', '|', '-i', (Join-Path $Root "scripts\sqlserver\$S.sql"))) (Join-Path $D "$S.out")
            NoErrors $res[$S] $S
        }
        $H = $res['health-check']; $I = $res['index-audit']; $P = $res['performance-review']; $Sa = $res['security-audit']

        Expect $H '^engine_info\|.*\|SkillTest\|' 'health: engine_info for SkillTest'
        Expect $H "^database_options\|SkillTest\|$Lvl\|" "health: reports compatibility level $Lvl"
        Expect $H '^query_store_status\|READ_WRITE\|' 'health: Query Store state'

        Expect $I '^unused_indexes\|dbo\|Orders\|IX_Orders_Status_Unused\|' 'index: unused index (P5)'
        Expect $I '^duplicate_indexes\|dbo\|Orders\|IX_Orders_OrderDate\|IX_Orders_OrderDate_Dup\|' 'index: duplicate index (P4)'
        Expect $I '^fk_without_index\|dbo\|Orders\|FK_Orders_Customers\|CustomerID\|' 'index: FK without index (P1)'
        ExpectNot $I '^fk_without_index\|dbo\|(OrderLines|CustomerStats)\|' 'index: indexed FKs not flagged (control)'
        Expect $I '^fk_without_index\|dbo\|OrderNotes\|.*\(\[Order ID\]\)' 'index: candidate DDL quotes column names'
        Expect $I '^missing_index_suggestions\|dbo\|Orders\|\[CustomerID\]' 'index: missing-index DMV suggestion with NAIVE warning'

        $conv = @($P | Where-Object { $_ -match '^(qs_)?plan_warnings\|' -and $_ -match 'Email = @Email' -and ($_.Split('|')[4] -eq '1') })
        if ($conv.Count -gt 0) { Pass 'perf: implicit conversion detected (P2)' } else { Fail 'perf: implicit conversion detected (P2)' }
        Expect $P '^(qs_)?pagination_candidates\|.*usp_GetOrdersPage' 'perf: ROW_NUMBER pagination detected (P3)'
        Expect $P '^scan_dominance\|dbo\|Orders\|' 'perf: scan dominance on Orders'

        Expect $Sa '^weak_sql_logins\|skilltest_blank\|.*BLANK PASSWORD' 'security: blank password (S5)'
        Expect $Sa '^weak_sql_logins\|skilltest_samename\|.*PASSWORD = LOGIN NAME' 'security: password = name (S4)'
        Expect $Sa '^password_policy_disabled\|skilltest_samename\|.*CHECK_POLICY = OFF' 'security: CHECK_POLICY off'
        Expect $Sa '^database_trust_and_owner\|SkillTest\|1\|.*TRUSTWORTHY ON' 'security: TRUSTWORTHY (S1)'
        Expect $Sa '^public_guest_permissions\|guest\|DATABASE\|SkillTest\|CONNECT\|' 'security: guest enabled (S3)'
        Expect $Sa '^public_guest_permissions\|public\|OBJECT_OR_COLUMN\|dbo.Customers\|SELECT\|' 'security: SELECT to public (S2)'
        Expect $Sa '^surface_area\|xp_cmdshell\|' 'security: xp_cmdshell reported'
        Expect $Sa '^surface_area\|clr enabled\|' 'security: CLR reported'
        Expect $Sa '^privileged_server_roles\|sysadmin\|' 'security: sysadmin members reported'

        if (@('3', '5', '8') -contains $EE) {
            Expect $H '^engine_info\|.*\|available\|' "edition ${EE}: online index ops reported available"
            Expect $I '^fk_without_index\|.*WITH \(ONLINE = ON\)' "edition ${EE}: candidate DDL uses ONLINE = ON"
        } else {
            Expect $H '^engine_info\|.*NOT AVAILABLE' "edition ${EE}: online index ops reported NOT AVAILABLE"
            $all = @($H + $I + $P + $Sa)
            ExpectNot $all 'ONLINE = ON|RESUMABLE = ON' "edition ${EE}: no script output proposes ONLINE = ON / RESUMABLE = ON"
            Expect $I '^fk_without_index\|.*offline build' "edition ${EE}: candidate DDL flagged as offline build"
        }

        $sn = Save (Invoke-Db @('-b', '-W', '-s', '|', '-i', (Join-Path $Here '04-reference-snippets.sql'))) (Join-Path $D 'snippets.out')
        if ($script:LastExit -eq 0 -and @($sn | Where-Object { $_ -match '^snippets_result\|ALL PASSED' }).Count -gt 0) {
            Pass '04-reference-snippets (compat claims, pagination, 4B, implicit conversion, upsert)'
        } else { Fail '04-reference-snippets'; $sn | Where-Object { $_ -match '^(T\d|Msg)' } | Select-Object -Last 4 | ForEach-Object { Write-Host "        $_" } }

        $xa = Save (Invoke-Db @('-t', '2', '-W', '-s', '|', '-i', (Join-Path $Here '05-xact-abort-timeout.sql'))) (Join-Path $D 'xact.out')
        Expect $xa '^xact_abort_off\|1$' 'client timeout leaves transaction open with XACT_ABORT OFF'
        Expect $xa '^xact_abort_on\|0$' 'client timeout rolls back with XACT_ABORT ON'

        $dd = Save (Invoke-Db @('-b', '-W', '-s', '|', '-i', (Join-Path $Here '06-ddl-edition-probe.sql'))) (Join-Path $D 'ddl.out')
        if ($script:LastExit -eq 0) {
            $obs = (@($dd | Where-Object { $_ -match '^ddl_add' })[0]).Split('|')[4]
            Pass "06: ADD COLUMN NOT NULL DEFAULT matches edition $EE ($obs)"
        } else { Fail '06-ddl-edition-probe' }
    }

    Write-Host '== Documentation gate'
    $skill = [IO.File]::ReadAllLines((Join-Path $Root 'SKILL.md'), [Text.Encoding]::UTF8)
    Expect $skill ([regex]::Escape('ONLINE = ON` and `RESUMABLE = ON` may only be proposed when `engine_edition` is 3, 5 or 8')) 'SKILL.md: ONLINE/RESUMABLE gated on engine_edition'
    Expect $skill 'there is no per-statement timeout on the server' 'SKILL.md: timeout limitation stated'
    $script:Completed = $true
}
catch {
    Fail "aborted: $_"
}
finally {
    Write-Host '== Cleanup'
    Invoke-Sql @('-i', (Join-Path $Here '98-drop-logins.sql')) | ForEach-Object { Write-Host "  $_" }
    if (-not $KeepDb) { Invoke-Sql @('-i', (Join-Path $Here '99-teardown.sql')) | ForEach-Object { Write-Host "  $_" } }
    else { Write-Host '  -KeepDb: SkillTest left in place (logins dropped)' }
    $left = Get-Scalar "SELECT COUNT(*) FROM sys.server_principals WHERE name LIKE N'skilltest[_]%'" -Default
    if ($left -eq '0') { Write-Host '  skilltest_ logins remaining: 0' } else { Write-Host "  WARNING: skilltest_ logins remaining: $left"; $script:Fails++ }
    Write-Host ''
    if (-not $script:Completed) {
        Write-Host "== Result: INTERRUPTED/ABORTED after $($script:Passes) passed, $($script:Fails) failed - run incomplete"
        exit 130
    }
    Write-Host "== Result: $($script:Passes) passed, $($script:Fails) failed (outputs in tests\sqlserver\output\)"
    if ($script:Fails -eq 0) { exit 0 } else { exit 1 }
}
