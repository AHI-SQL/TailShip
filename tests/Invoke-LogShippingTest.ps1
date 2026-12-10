<#
.SYNOPSIS
    End-to-end test of the log shipping scripts on two test instances.

.DESCRIPTION
    Creates two test databases on the first instance, then runs the scripts as an operator would,
    and checks each result:
      - setup refused for a database in the SIMPLE recovery model, then done with -SetFullRecovery;
      - setup refused for a database already shipped;
      - rows shipped by the backup, copy and restore jobs; status healthy, exit code 0;
      - planned failover with role reversal: a row written just before is not lost, the old primary
        becomes the secondary without a full backup, and rows now flow the other way;
      - planned failback to the first instance;
      - emergency failover of one database;
      - removal of log shipping, jobs and secondary database.

    The jobs are started by the test instead of waiting for their schedules.

    THE TEST DATABASES (LsTest_Sales, LsTest_Stock) ARE DROPPED AND RECREATED ON BOTH INSTANCES.
    Use test instances only.

.PARAMETER PrimaryInstance
    First test instance, where the test databases are created.

.PARAMETER SecondaryInstance
    Second test instance.

.PARAMETER SharedPath
    UNC path writable by the SQL Server and SQL Server Agent service accounts of both instances.

.PARAMETER CopyDestinationFolder
    UNC path of the copy folder, {0} standing for the server name, shared on both instances.

.PARAMETER SqlCredential
    SQL Server login, sysadmin on both instances. Windows authentication when omitted.

.PARAMETER Cleanup
    Drops the test databases and removes the log shipping files at the end, if every check passed.

.EXAMPLE
    .\tests\Invoke-LogShippingTest.ps1 -PrimaryInstance SQLTEST1 -SecondaryInstance SQLTEST2 `
        -SharedPath \\FILESERVER01\LogShippingTest -CopyDestinationFolder '\\{0}\LogShippingCopy' -Cleanup
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PrimaryInstance,
    [Parameter(Mandatory)] [string] $SecondaryInstance,
    [Parameter(Mandatory)] [string] $SharedPath,
    [Parameter(Mandatory)] [string] $CopyDestinationFolder,
    [pscredential] $SqlCredential,
    [switch] $Cleanup
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$scripts = Join-Path $root 'scripts'
Import-Module (Join-Path $scripts 'LogShipping.Common.psm1') -Force
Assert-Dbatools

$databases = 'LsTest_Sales', 'LsTest_Stock'
$cred = Get-CredentialSplat $SqlCredential
$common = @{ SqlCredential = $SqlCredential }
$failures = 0

function Check {
    param([string] $Name, [bool] $Condition, [string] $Detail = '')
    if ($Condition) { Write-Host "PASS  $Name $Detail" -ForegroundColor Green }
    else { Write-Host "FAIL  $Name $Detail" -ForegroundColor Red; $script:failures++ }
}

function Expect-Error {
    <# Runs a script block that must fail with a message matching a pattern. #>
    param([string] $Name, [scriptblock] $Block, [string] $Pattern)
    try { & $Block *> $null; Check $Name $false '(no error)' }
    catch { Check $Name ($_.Exception.Message -match $Pattern) "($($_.Exception.Message))" }
}

function Q {
    param([string] $SqlInstance, [string] $Query, [string] $Database = 'master')
    Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -Query $Query -EnableException @cred
}

function Add-Row {
    <# Inserts one row and returns its id. #>
    param([string] $SqlInstance, [string] $Database, [string] $Note)
    (Q $SqlInstance "INSERT dbo.Orders (Note) OUTPUT inserted.OrderId VALUES (N'$Note');" $Database).OrderId
}

function Get-MaxId { param([string] $SqlInstance, [string] $Database)
    (Q $SqlInstance 'SELECT MAX(OrderId) AS m FROM dbo.Orders;' $Database).m }

function Start-JobAndWait {
    <# Starts a job and waits for it; first waits for a run started by its schedule. #>
    param([string] $SqlInstance, [string] $Job)
    while (Get-DbaRunningJob -SqlInstance $SqlInstance @cred | Where-Object Name -eq $Job) { Start-Sleep -Seconds 2 }
    Start-DbaAgentJob -SqlInstance $SqlInstance -Job $Job -Wait -EnableException @cred | Out-Null
}

function Sync-Ship {
    <# Runs the backup job on the primary, then the copy and restore jobs on the secondary. #>
    param([string] $Primary, [string] $Secondary, [string] $Database)
    $state = Get-LogShippingState -Config $config -SqlCredential $SqlCredential | Where-Object Database -eq $Database
    Start-JobAndWait $Primary $state.BackupJob
    Start-JobAndWait $Secondary $state.CopyJob
    Start-JobAndWait $Secondary $state.RestoreJob
}

function Remove-TestDatabases {
    foreach ($server in $PrimaryInstance, $SecondaryInstance) {
        foreach ($name in $databases) {
            Q $server "IF DB_ID(N'$name') IS NOT NULL BEGIN
                IF DATABASEPROPERTYEX(N'$name', 'Status') = 'ONLINE' ALTER DATABASE [$name] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                DROP DATABASE [$name]; END;" | Out-Null
            Q $server "EXEC msdb.dbo.sp_delete_database_backuphistory @database_name = N'$name';" | Out-Null
        }
    }
}

function Remove-LogShippingLeftovers {
    <# Log shipping configuration and jobs of the test databases, whichever direction. #>
    foreach ($server in $PrimaryInstance, $SecondaryInstance) {
        foreach ($name in $databases) {
            Q $server "IF EXISTS (SELECT 1 FROM msdb.dbo.log_shipping_secondary_databases WHERE secondary_database = N'$name')
                           EXEC master.dbo.sp_delete_log_shipping_secondary_database @secondary_database = N'$name';
                       IF EXISTS (SELECT 1 FROM msdb.dbo.log_shipping_primary_secondaries s JOIN msdb.dbo.log_shipping_primary_databases p ON p.primary_id = s.primary_id WHERE p.primary_database = N'$name')
                       BEGIN
                           DECLARE @s sysname = (SELECT TOP (1) s.secondary_server FROM msdb.dbo.log_shipping_primary_secondaries s JOIN msdb.dbo.log_shipping_primary_databases p ON p.primary_id = s.primary_id WHERE p.primary_database = N'$name');
                           DECLARE @d sysname = (SELECT TOP (1) s.secondary_database FROM msdb.dbo.log_shipping_primary_secondaries s JOIN msdb.dbo.log_shipping_primary_databases p ON p.primary_id = s.primary_id WHERE p.primary_database = N'$name');
                           EXEC master.dbo.sp_delete_log_shipping_primary_secondary @primary_database = N'$name', @secondary_server = @s, @secondary_database = @d;
                       END;
                       IF EXISTS (SELECT 1 FROM msdb.dbo.log_shipping_primary_databases WHERE primary_database = N'$name')
                           EXEC master.dbo.sp_delete_log_shipping_primary_database @database = N'$name';" | Out-Null
        }
    }
}

function Remove-ShareFiles {
    <# Backup files of the test, through SQL Server (xp_delete_file deletes backup files only). #>
    foreach ($server in $PrimaryInstance, $SecondaryInstance) {
        foreach ($folder in $SharedPath, (Get-CopyFolder -Config $config -Instance $server)) {
            foreach ($extension in 'trn', 'bak') {
                Q $server "EXEC master.dbo.xp_delete_file 0, N'$folder', N'$extension', N'2100-01-01', 1;" | Out-Null
            }
        }
    }
}

# --- Test configuration and databases ---------------------------------------------------------

$work = Join-Path ([System.IO.Path]::GetTempPath()) "logshipping-test-$PID"
New-Item -ItemType Directory -Path $work -Force | Out-Null
$configPath = Join-Path $work 'LogShipping.test.psd1'
@"
@{
    PrimaryInstance              = '$PrimaryInstance'
    SecondaryInstance            = '$SecondaryInstance'
    Databases                    = @('$($databases -join "', '")')
    BackupSharedPath             = '$SharedPath'
    CopyDestinationFolder        = '$CopyDestinationFolder'
    BackupIntervalMinutes        = 15
    CopyIntervalMinutes          = 15
    RestoreIntervalMinutes       = 15
    RestoreDelayMinutes          = 0
    BackupRetentionMinutes       = 60
    CopyRetentionMinutes         = 60
    BackupAlertThresholdMinutes  = 60
    RestoreAlertThresholdMinutes = 45
    CompressBackup               = `$true
}
"@ | Set-Content -Path $configPath -Encoding UTF8
$config = Import-LogShippingConfig -Path $configPath

Write-Step 'Preparing the test databases'
Remove-LogShippingLeftovers
Remove-TestDatabases
Get-DbaAgentJob -SqlInstance $PrimaryInstance, $SecondaryInstance @cred |
    Where-Object { $_.Name -match '^LS(Backup|Copy|Restore|Alert)?_.*LsTest_' } |
    Remove-DbaAgentJob -Confirm:$false @cred | Out-Null
Remove-ShareFiles
foreach ($name in $databases) {
    Q $PrimaryInstance "CREATE DATABASE [$name]; ALTER DATABASE [$name] SET RECOVERY SIMPLE;" | Out-Null
    Q $PrimaryInstance 'CREATE TABLE dbo.Orders (OrderId int IDENTITY PRIMARY KEY, Note nvarchar(100) NOT NULL, CreatedAt datetime2(0) NOT NULL DEFAULT SYSDATETIME());' $name | Out-Null
    1..100 | ForEach-Object { Add-Row $PrimaryInstance $name "initial $_" } | Out-Null
}

# --- Setup --------------------------------------------------------------------------------------

Expect-Error 'setup refused for a database in the SIMPLE recovery model' {
    & "$scripts\Install-LogShipping.ps1" -ConfigPath $configPath @common -Confirm:$false
} 'SIMPLE recovery model'

& "$scripts\Install-LogShipping.ps1" -ConfigPath $configPath @common -SetFullRecovery -Confirm:$false | Out-Host
$state = @(Get-LogShippingState -Config $config -SqlCredential $SqlCredential)
Check 'both databases shipped from the first instance' (
    ($state | Where-Object { $_.PrimaryInstance -eq $PrimaryInstance -and $_.PrimaryState -eq 'ONLINE' -and
        $_.SecondaryInstance -eq $SecondaryInstance -and $_.SecondaryState -eq 'RESTORING' }).Count -eq 2)
Check 'jobs created' (-not ($state | Where-Object { -not ($_.BackupJob -and $_.CopyJob -and $_.RestoreJob) })) "($($state[0].BackupJob), $($state[0].CopyJob), $($state[0].RestoreJob))"
$recovery = (Get-DbaDbRecoveryModel -SqlInstance $PrimaryInstance -Database $databases @cred).RecoveryModel | Sort-Object -Unique
Check 'recovery model switched to FULL' ($recovery -eq 'Full') "($recovery)"

Expect-Error 'setup refused for a database already shipped' {
    & "$scripts\Install-LogShipping.ps1" -ConfigPath $configPath @common -Confirm:$false
} 'already log shipped'

# --- Shipping and status -----------------------------------------------------------------------

foreach ($name in $databases) {
    1..10 | ForEach-Object { Add-Row $PrimaryInstance $name "shipped $_" } | Out-Null
    Sync-Ship $PrimaryInstance $SecondaryInstance $name
}
$status = @(& "$scripts\Get-LogShippingStatus.ps1" -ConfigPath $configPath @common)
$exit = $LASTEXITCODE
$status | Format-Table Database, Role, SqlInstance, State, Healthy, Status, LastBackup, LastRestore, LastFile -AutoSize | Out-Host
Check 'status healthy on both roles of both databases' ((@($status | Where-Object Healthy).Count -eq 4) -and $exit -eq 0) "(exit code $exit)"

$restoreJob = ($state | Where-Object Database -eq 'LsTest_Stock').RestoreJob
Q $SecondaryInstance "UPDATE msdb.dbo.log_shipping_monitor_secondary SET restore_threshold = 1, last_restored_date = DATEADD(MINUTE, -5, last_restored_date), last_restored_date_utc = DATEADD(MINUTE, -5, last_restored_date_utc) WHERE secondary_database = N'LsTest_Stock';" | Out-Null
$status = @(& "$scripts\Get-LogShippingStatus.ps1" -ConfigPath $configPath @common 3>$null)
$exit = $LASTEXITCODE
$late = $status | Where-Object { $_.Database -eq 'LsTest_Stock' -and $_.Role -eq 'Secondary' }
Check 'late restore reported, exit code 1' ((-not $late.Healthy) -and $exit -eq 1) "($($late.Status); exit code $exit)"
Q $SecondaryInstance "UPDATE msdb.dbo.log_shipping_monitor_secondary SET restore_threshold = 45 WHERE secondary_database = N'LsTest_Stock';" | Out-Null
Start-JobAndWait $SecondaryInstance $restoreJob

# --- Planned failover with role reversal ------------------------------------------------------

$lastIds = @{}
foreach ($name in $databases) {
    # Written after the last log backup: only the tail-log backup can carry it.
    $lastIds[$name] = Add-Row $PrimaryInstance $name 'just before the failover'
}
# An application session left open on a database: the failover must close it.
$session = Connect-DbaInstance -SqlInstance $PrimaryInstance -Database LsTest_Sales -NonPooledConnection @cred

Expect-Error 'unknown database refused' {
    & "$scripts\Invoke-LogShippingFailover.ps1" -ConfigPath $configPath @common -Database Nope -Confirm:$false
} 'Not in the configuration'

& "$scripts\Invoke-LogShippingFailover.ps1" -ConfigPath $configPath @common -Confirm:$false | Out-Host
$state = @(Get-LogShippingState -Config $config -SqlCredential $SqlCredential)
Check 'roles reversed for both databases' (
    ($state | Where-Object { $_.PrimaryInstance -eq $SecondaryInstance -and $_.PrimaryState -eq 'ONLINE' -and
        $_.SecondaryInstance -eq $PrimaryInstance -and $_.SecondaryState -eq 'RESTORING' }).Count -eq 2)
foreach ($name in $databases) {
    $max = Get-MaxId $SecondaryInstance $name
    Check "$name`: no transaction lost" ($max -eq $lastIds[$name]) "(last id $max, expected $($lastIds[$name]))"
}
$full = Q $PrimaryInstance "SELECT COUNT(*) AS n FROM msdb.dbo.restorehistory WHERE destination_database_name LIKE N'LsTest[_]%' AND restore_type = 'D' AND restore_date > DATEADD(MINUTE, -10, GETDATE());"
Check 'old primary reused without a full restore' ($full.n -eq 0) "($($full.n) full restore(s))"

foreach ($name in $databases) {
    $lastIds[$name] = Add-Row $SecondaryInstance $name 'written on the new primary'
    Sync-Ship $SecondaryInstance $PrimaryInstance $name
}
$status = @(& "$scripts\Get-LogShippingStatus.ps1" -ConfigPath $configPath @common)
Check 'status healthy after the role reversal' ((@($status | Where-Object Healthy).Count -eq 4) -and $LASTEXITCODE -eq 0) "($(($status | Where-Object { -not $_.Healthy }).Status -join '; '))"

# --- Planned failback --------------------------------------------------------------------------

& "$scripts\Invoke-LogShippingFailover.ps1" -ConfigPath $configPath @common -Confirm:$false | Out-Host
$state = @(Get-LogShippingState -Config $config -SqlCredential $SqlCredential)
Check 'failback: first instance primary again' (
    ($state | Where-Object { $_.PrimaryInstance -eq $PrimaryInstance -and $_.SecondaryState -eq 'RESTORING' }).Count -eq 2)
foreach ($name in $databases) {
    $max = Get-MaxId $PrimaryInstance $name
    Check "$name`: rows written on the other side are back" ($max -ge $lastIds[$name]) "(last id $max)"
}
foreach ($name in $databases) { Add-Row $PrimaryInstance $name 'after the failback' | Out-Null; Sync-Ship $PrimaryInstance $SecondaryInstance $name }
$status = @(& "$scripts\Get-LogShippingStatus.ps1" -ConfigPath $configPath @common)
Check 'status healthy after the failback' ((@($status | Where-Object Healthy).Count -eq 4) -and $LASTEXITCODE -eq 0)

# --- Emergency failover -------------------------------------------------------------------------

$shipped = Add-Row $PrimaryInstance 'LsTest_Stock' 'shipped before the disaster'
Sync-Ship $PrimaryInstance $SecondaryInstance 'LsTest_Stock'
Add-Row $PrimaryInstance 'LsTest_Stock' 'never backed up: lost' | Out-Null
& "$scripts\Invoke-LogShippingFailover.ps1" -ConfigPath $configPath @common -Mode Emergency -Database LsTest_Stock -Confirm:$false | Out-Host
$online = Q $SecondaryInstance "SELECT state_desc FROM sys.databases WHERE name = N'LsTest_Stock';"
$max = Get-MaxId $SecondaryInstance 'LsTest_Stock'
Check 'emergency failover: secondary online with the rows shipped' ($online.state_desc -eq 'ONLINE' -and $max -eq $shipped) "($($online.state_desc), last id $max)"
$sales = Get-LogShippingState -Config $config -SqlCredential $SqlCredential | Where-Object Database -eq 'LsTest_Sales'
Check 'other database untouched' ($sales.PrimaryInstance -eq $PrimaryInstance -and $sales.SecondaryState -eq 'RESTORING')
Expect-Error 'second failover of an online database refused' {
    & "$scripts\Invoke-LogShippingFailover.ps1" -ConfigPath $configPath @common -Mode Emergency -Database LsTest_Stock -Confirm:$false
} 'nothing to fail over'

# --- Removal -----------------------------------------------------------------------------------

& "$scripts\Remove-LogShipping.ps1" -ConfigPath $configPath @common -Database LsTest_Sales -RemoveSecondaryDatabase -Confirm:$false | Out-Host
& "$scripts\Remove-LogShipping.ps1" -ConfigPath $configPath @common -Database LsTest_Stock -Confirm:$false | Out-Host
$state = @(Get-LogShippingState -Config $config -SqlCredential $SqlCredential)
Check 'log shipping removed' (-not ($state | Where-Object Configured))
$jobs = @(Get-DbaAgentJob -SqlInstance $PrimaryInstance, $SecondaryInstance @cred | Where-Object Name -match 'LsTest_')
Check 'jobs removed' ($jobs.Count -eq 0) "($($jobs.Name -join ', '))"
$secondaryDb = Q $SecondaryInstance "SELECT name FROM sys.databases WHERE name = N'LsTest_Sales';"
Check 'secondary database dropped with -RemoveSecondaryDatabase' (-not $secondaryDb)
$primaryDb = Q $PrimaryInstance "SELECT state_desc FROM sys.databases WHERE name = N'LsTest_Sales';"
Check 'primary database left online' ($primaryDb.state_desc -eq 'ONLINE')

# --- Result ------------------------------------------------------------------------------------

if ($session) { $session.ConnectionContext.Disconnect() }
if ($failures) {
    Write-Host "$failures CHECK(S) FAILED: the test databases are kept for analysis." -ForegroundColor Red
    exit 1
}
if ($Cleanup) {
    Write-Step 'Cleanup'
    Remove-LogShippingLeftovers
    Remove-TestDatabases
    Remove-ShareFiles
    Remove-Item -Recurse -Force $work
}
Write-Host 'ALL CHECKS PASSED' -ForegroundColor Green
