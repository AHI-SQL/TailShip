<#
.SYNOPSIS
    Brings the secondary databases online: planned role reversal, or emergency failover.

.DESCRIPTION
    The direction is read from msdb: the script works whichever server is primary now.

    -Mode Planned (default), both servers up, application stopped. For each database:
      1. disables the log backup job on the primary and waits for a running backup to end;
      2. closes the remaining sessions on the database and backs up the tail of the log
         WITH NORECOVERY: the primary database becomes RESTORING and can no longer change;
      3. on the secondary, runs the copy and restore jobs, and checks that the tail backup
         was restored: no transaction is lost;
      4. disables the copy and restore jobs and brings the secondary database online;
      5. unless -SkipRoleReversal is given, removes the old configuration and sets up log shipping
         in the other direction. The old primary database, already RESTORING and up to date,
         becomes the new secondary without any full backup.

    -Mode Emergency, primary lost. For each database: copies and restores what can still be
    reached (failures are reported, not fatal), disables the copy and restore jobs and brings
    the secondary database online. The transactions not yet restored are lost; the script prints
    the last file restored. Log shipping is not reversed: set it up again once the old primary
    is back (Remove-LogShipping.ps1 on it, then Install-LogShipping.ps1 in the other direction).

.PARAMETER ConfigPath
    Configuration file, see config\LogShipping.example.psd1.

.PARAMETER SqlCredential
    SQL Server login used on both instances. Windows authentication when omitted.

.PARAMETER Mode
    Planned or Emergency.

.PARAMETER Database
    Only these databases of the configuration. All of them by default.

.PARAMETER SkipRoleReversal
    Planned mode: leave the old primary database RESTORING, without log shipping back to it.

.EXAMPLE
    .\scripts\Invoke-LogShippingFailover.ps1 -ConfigPath .\config\Production.psd1
    Planned role reversal of every database; asks for confirmation.

.EXAMPLE
    .\scripts\Invoke-LogShippingFailover.ps1 -ConfigPath .\config\Production.psd1 -Mode Emergency -Confirm:$false
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)] [string] $ConfigPath,
    [pscredential] $SqlCredential,
    [ValidateSet('Planned', 'Emergency')] [string] $Mode = 'Planned',
    [string[]] $Database,
    [switch] $SkipRoleReversal
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'LogShipping.Common.psm1') -Force
Assert-Dbatools

$config = Import-LogShippingConfig -Path $ConfigPath
$cred = Get-CredentialSplat $SqlCredential
if ($Database) {
    $unknown = $Database | Where-Object { $_ -notin $config.Databases }
    if ($unknown) { throw "Not in the configuration: $($unknown -join ', ')" }
    $config.Databases = @($Database)
}

function Start-JobAndWait {
    <#
        Starts a SQL Server Agent job, waits for it to end and returns its outcome. If the job is
        already running (its schedule started it), waits for that run first: Agent refuses to start
        a running job, and the run in progress may not include the last file.
    #>
    param([string] $SqlInstance, [string] $Job)
    while (Get-DbaRunningJob -SqlInstance $SqlInstance @cred | Where-Object Name -eq $Job) { Start-Sleep -Seconds 2 }
    Start-DbaAgentJob -SqlInstance $SqlInstance -Job $Job -Wait -EnableException @cred | Out-Null
    $last = Get-DbaAgentJobHistory -SqlInstance $SqlInstance -Job $Job -ExcludeJobSteps -EnableException @cred |
        Sort-Object RunDate -Descending | Select-Object -First 1
    return $last.Status
}

function Get-LastRestoredFile {
    param([string] $SqlInstance, [string] $Name)
    (Invoke-LsQuery -SqlInstance $SqlInstance -SqlCredential $SqlCredential -Database msdb `
        -Query 'SELECT last_restored_file FROM dbo.log_shipping_monitor_secondary WHERE secondary_database = @db;' `
        -Parameters @{ db = $Name }).last_restored_file
}

$states = @(Get-LogShippingState -Config $config -SqlCredential $SqlCredential)
foreach ($db in $states) {
    $name = $db.Database
    if (-not $db.Configured) { throw "$name is not log shipped." }
    if ($db.SecondaryState -notin 'RESTORING', 'STANDBY') { throw "$name is $($db.SecondaryState) on $($db.SecondaryInstance), not RESTORING: nothing to fail over." }
    if ($Mode -eq 'Planned' -and $db.PrimaryState -ne 'ONLINE') {
        throw "$name is $($db.PrimaryState) on $($db.PrimaryInstance): a planned failover needs both servers. Use -Mode Emergency."
    }
}

foreach ($db in $states) {
    $name = $db.Database
    $primary = $db.PrimaryInstance
    $secondary = $db.SecondaryInstance
    if (-not $PSCmdlet.ShouldProcess("$name`: $primary -> $secondary", "$Mode failover")) { continue }

    if ($Mode -eq 'Planned') {
        # 1. No new log backup from the job: the tail backup must be the last file.
        Write-Step "$name`: disabling $($db.BackupJob) on $primary"
        Set-DbaAgentJob -SqlInstance $primary -Job $db.BackupJob -Disabled -EnableException @cred | Out-Null
        while (Get-DbaRunningJob -SqlInstance $primary @cred | Where-Object Name -eq $db.BackupJob) { Start-Sleep -Seconds 2 }

        # 2. Tail of the log, WITH NORECOVERY. The file follows the naming of sqllogship.exe
        #    (<database>_<UTC yyyyMMddHHmmss>.trn) so that the copy and restore jobs take it.
        $folder = (Invoke-LsQuery -SqlInstance $primary -SqlCredential $SqlCredential -Database msdb `
            -Query 'SELECT backup_directory FROM dbo.log_shipping_primary_databases WHERE primary_database = @db;' `
            -Parameters @{ db = $name }).backup_directory
        $tail = '{0}_{1:yyyyMMddHHmmss}.trn' -f $name, (Get-Date).ToUniversalTime()
        $file = '{0}\{1}' -f $folder.TrimEnd('\'), $tail
        Write-Step "$name`: closing sessions, tail-log backup to $file"
        Stop-DbaProcess -SqlInstance $primary -Database $name @cred -WarningAction SilentlyContinue | Out-Null
        $compression = if ($config.CompressBackup) { 'COMPRESSION' } else { 'NO_COMPRESSION' }
        $query = 'BACKUP LOG [{0}] TO DISK = @file WITH NORECOVERY, CHECKSUM, {1};' -f $name.Replace(']', ']]'), $compression
        Invoke-LsQuery -SqlInstance $primary -SqlCredential $SqlCredential -Query $query -Parameters @{ file = $file } | Out-Null

        # 3. Last copy and restore. A restore delay would hold the tail back: set it to 0.
        Invoke-LsQuery -SqlInstance $secondary -SqlCredential $SqlCredential -Database master `
            -Query 'EXEC master.dbo.sp_change_log_shipping_secondary_database @secondary_database = @db, @restore_delay = 0;' `
            -Parameters @{ db = $name } | Out-Null
        Write-Step "$name`: last copy and restore on $secondary"
        $copy = Start-JobAndWait -SqlInstance $secondary -Job $db.CopyJob
        $restore = Start-JobAndWait -SqlInstance $secondary -Job $db.RestoreJob
        $restored = Get-FileName (Get-LastRestoredFile -SqlInstance $secondary -Name $name)
        if ($restored -ne $tail) {
            throw "$name`: the tail backup $tail was not restored on $secondary (copy job: $copy, restore job: $restore, last restored: $restored). $primary is RESTORING: restore $file there WITH RECOVERY to go back, or fix the cause and run this script again."
        }
    } else {
        foreach ($job in $db.CopyJob, $db.RestoreJob) {
            Write-Step "$name`: running $job on $secondary"
            try { $outcome = Start-JobAndWait -SqlInstance $secondary -Job $job; Write-Step "$name`: $job $outcome" }
            catch { Write-Warning "$name`: $job failed: $($_.Exception.Message)" }
        }
        Write-Step "$name`: last file restored: $(Get-LastRestoredFile -SqlInstance $secondary -Name $name)"
    }

    # 4. Secondary online.
    foreach ($job in $db.CopyJob, $db.RestoreJob) {
        Set-DbaAgentJob -SqlInstance $secondary -Job $job -Disabled -EnableException @cred | Out-Null
    }
    Write-Step "$name`: RESTORE WITH RECOVERY on $secondary"
    Invoke-LsQuery -SqlInstance $secondary -SqlCredential $SqlCredential -Query (
        'RESTORE DATABASE [{0}] WITH RECOVERY;' -f $name.Replace(']', ']]')) | Out-Null

    # 5. Log shipping in the other direction.
    if ($Mode -eq 'Planned' -and -not $SkipRoleReversal) {
        Write-Step "$name`: reversing roles, $secondary -> $primary"
        $remove = @{ PrimarySqlInstance = $primary; SecondarySqlInstance = $secondary; Database = $name }
        if ($SqlCredential) { $remove.PrimarySqlCredential = $SqlCredential; $remove.SecondarySqlCredential = $SqlCredential }
        Remove-DbaDbLogShipping @remove -EnableException -Confirm:$false | Out-Null
        $parameters = New-LogShippingParameters -Config $config -SourceInstance $secondary -DestinationInstance $primary -SqlCredential $SqlCredential
        New-LogShippingFolders -Config $config -SourceInstance $secondary -DestinationInstance $primary -Database $name -SqlCredential $SqlCredential
        $parameters.NoInitialization = $true   # the old primary is RESTORING at the tail of the log
        $result = Invoke-DbaDbLogShipping @parameters -Database $name
        $failed = @($result | Where-Object Result -ne 'Success')
        if ($failed) { throw "$name`: role reversal failed: $($failed.Comment -join '; '). $secondary is online; $primary is RESTORING." }
    }
    Write-Step "$name`: online on $secondary"
}

if (-not $WhatIfPreference) {
    Get-LogShippingState -Config $config -SqlCredential $SqlCredential |
        Format-Table Database, PrimaryInstance, PrimaryState, SecondaryInstance, SecondaryState -AutoSize
}
