<#
.SYNOPSIS
    Sets up log shipping for the databases of a configuration file.

.DESCRIPTION
    Checks the prerequisites, then, for each database:
      1. takes a full backup on the primary and restores it on the secondary WITH NORECOVERY;
      2. creates the three SQL Server Agent jobs: log backup on the primary, copy and restore
         on the secondary, with the schedules, retention and alert thresholds of the configuration.

    Prerequisites checked before anything is changed:
      - both instances answer and their SQL Server Agent runs;
      - each database exists on the primary, is online, in the FULL recovery model
        (or -SetFullRecovery is given) and is not already shipped;
      - no database of the same name exists on the secondary;
      - the share is visible from both instances, the copy folder from the secondary, and both
        from the machine running the script.

    The script stops at the first database that fails; the databases already set up stay set up.

.PARAMETER ConfigPath
    Configuration file, see config\LogShipping.example.psd1.

.PARAMETER SqlCredential
    SQL Server login used on both instances. Windows authentication when omitted.

.PARAMETER SetFullRecovery
    Switches databases in the SIMPLE or BULK_LOGGED recovery model to FULL. Without it, such a
    database stops the script.

.EXAMPLE
    .\scripts\Install-LogShipping.ps1 -ConfigPath .\config\Production.psd1 -WhatIf
    Shows what would be done.

.EXAMPLE
    .\scripts\Install-LogShipping.ps1 -ConfigPath .\config\Production.psd1 -SetFullRecovery
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)] [string] $ConfigPath,
    [pscredential] $SqlCredential,
    [switch] $SetFullRecovery
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'LogShipping.Common.psm1') -Force
Assert-Dbatools

$config = Import-LogShippingConfig -Path $ConfigPath
$primary = $config.PrimaryInstance
$secondary = $config.SecondaryInstance
$cred = Get-CredentialSplat $SqlCredential

# --- Prerequisites ----------------------------------------------------------------------------

Write-Step "Checking $primary and $secondary"
$agentQuery = "SELECT status_desc FROM sys.dm_server_services WHERE servicename LIKE 'SQL Server Agent%';"
foreach ($server in $primary, $secondary) {
    $agent = Invoke-LsQuery -SqlInstance $server -SqlCredential $SqlCredential -Query $agentQuery
    if (-not $agent -or $agent.status_desc -ne 'Running') { throw "SQL Server Agent is not running on $server." }
    if (-not (Test-DbaPath -SqlInstance $server -Path $config.BackupSharedPath @cred)) {
        throw "$server cannot see $($config.BackupSharedPath): check the share and folder permissions of its service accounts."
    }
}
$copyFolder = Get-CopyFolder -Config $config -Instance $secondary
if (-not (Test-DbaPath -SqlInstance $secondary -Path $copyFolder @cred)) { throw "$secondary cannot see its copy folder $copyFolder." }
$reverseFolder = Get-CopyFolder -Config $config -Instance $primary
if (-not (Test-DbaPath -SqlInstance $primary -Path $reverseFolder @cred)) {
    Write-Warning "$primary cannot see its copy folder ${reverseFolder}: create it before a role reversal."
}
# Invoke-DbaDbLogShipping also checks both paths from this machine.
foreach ($path in $config.BackupSharedPath, $copyFolder) {
    if (-not (Test-Path -LiteralPath $path)) { throw "$path cannot be reached from this machine ($env:COMPUTERNAME): run the script from a Windows machine, with an account that can read it." }
}

$state = @(Get-LogShippingState -Config $config -SqlCredential $SqlCredential)
$sourceDatabases = @(Get-DbaDatabase -SqlInstance $primary -Database $config.Databases @cred)
$targetDatabases = @(Get-DbaDatabase -SqlInstance $secondary -Database $config.Databases @cred)

foreach ($name in $config.Databases) {
    $db = $sourceDatabases | Where-Object Name -eq $name
    if (-not $db) { throw "Database $name does not exist on $primary." }
    if ($db.Status -notmatch 'Normal') { throw "Database $name is not online on $primary (status: $($db.Status))." }
    if (($state | Where-Object Database -eq $name).Configured) { throw "Database $name is already log shipped." }
    if ($targetDatabases | Where-Object Name -eq $name) {
        throw "Database $name already exists on ${secondary}: drop it, or rename it, first."
    }
    if ($db.RecoveryModel -ne 'Full') {
        if (-not $SetFullRecovery) { throw "Database $name is in the $($db.RecoveryModel) recovery model: use -SetFullRecovery to switch it to FULL." }
        if ($PSCmdlet.ShouldProcess("$primary.$name", 'Set the recovery model to FULL')) {
            Write-Step "${name}: recovery model $($db.RecoveryModel) -> FULL"
            Set-DbaDbRecoveryModel -SqlInstance $primary -Database $name -RecoveryModel Full -Confirm:$false -EnableException @cred | Out-Null
        }
    }
}

# --- Log shipping -----------------------------------------------------------------------------

$parameters = New-LogShippingParameters -Config $config -SourceInstance $primary -DestinationInstance $secondary -SqlCredential $SqlCredential
$parameters.GenerateFullBackup = $true   # full backup on the share, restored on the secondary WITH NORECOVERY

foreach ($name in $config.Databases) {
    if (-not $PSCmdlet.ShouldProcess("$name`: $primary -> $secondary", 'Set up log shipping')) { continue }
    Write-Step "$name`: full backup, restore on $secondary, jobs"
    New-LogShippingFolders -Config $config -SourceInstance $primary -DestinationInstance $secondary -Database $name -SqlCredential $SqlCredential
    $result = Invoke-DbaDbLogShipping @parameters -Database $name
    $failed = @($result | Where-Object Result -ne 'Success')
    if ($failed) { throw "$name`: log shipping setup failed: $($failed.Comment -join '; ')" }
    Write-Step "$name`: log shipping set up"
}

if (-not $WhatIfPreference) {
    Get-LogShippingState -Config $config -SqlCredential $SqlCredential |
        Format-Table Database, PrimaryInstance, PrimaryState, SecondaryInstance, SecondaryState, BackupJob, RestoreJob -AutoSize
}
