<#
.SYNOPSIS
    Shows the health of log shipping for the databases of a configuration file.

.DESCRIPTION
    For each database: which server is primary now, the state of the database on both sides,
    and the figures of the log shipping monitor (Test-DbaDbLogShipStatus): time since the last
    log backup, copy and restore, last files, and the status computed against the alert thresholds.

    Returns one object per database and server role. A database is healthy when the monitor
    reports "All OK", the primary database is ONLINE and the secondary one RESTORING or STANDBY.
    The script ends with exit code 1 when one of them is not healthy, so it can run as a step
    of a SQL Server Agent job or of a monitoring tool.

.PARAMETER ConfigPath
    Configuration file, see config\LogShipping.example.psd1.

.PARAMETER SqlCredential
    SQL Server login used on both instances. Windows authentication when omitted.

.EXAMPLE
    .\scripts\Get-LogShippingStatus.ps1 -ConfigPath .\config\Production.psd1 | Format-Table

.EXAMPLE
    .\scripts\Get-LogShippingStatus.ps1 -ConfigPath .\config\Production.psd1 | Where-Object { -not $_.Healthy }
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigPath,
    [pscredential] $SqlCredential
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'LogShipping.Common.psm1') -Force
Assert-Dbatools

$config = Import-LogShippingConfig -Path $ConfigPath
$cred = Get-CredentialSplat $SqlCredential
$unhealthy = 0

foreach ($db in Get-LogShippingState -Config $config -SqlCredential $SqlCredential) {
    if (-not $db.Configured) {
        $unhealthy++
        [pscustomobject] @{ Database = $db.Database; Role = $null; SqlInstance = $null; State = $null
            Healthy = $false; Status = 'Not log shipped'; LastBackup = $null; LastCopy = $null; LastRestore = $null; LastFile = $null }
        continue
    }

    foreach ($role in 'Primary', 'Secondary') {
        $server = $db."${role}Instance"
        $state = $db."${role}State"
        $monitor = $null
        if ($server -and $state -notin 'UNREACHABLE', 'MISSING') {
            $monitor = Test-DbaDbLogShipStatus -SqlInstance $server -Database $db.Database -EnableException @cred |
                Where-Object InstanceType -eq "$role Instance"   # "Primary Instance" or "Secondary Instance"
        }
        $expected = if ($role -eq 'Primary') { 'ONLINE' } else { 'RESTORING', 'STANDBY' }
        $status = if (-not $server) { "No $($role.ToLower()) configured" }
                  elseif ($state -notin $expected) { "Database $state, expected $($expected -join ' or ')" }
                  elseif (-not $monitor) { 'No monitor information' }
                  else { $monitor.Status }
        $healthy = $status -eq 'All OK'
        if (-not $healthy) { $unhealthy++ }

        [pscustomobject] @{
            Database    = $db.Database
            Role        = $role
            SqlInstance = $server
            State       = $state
            Healthy     = $healthy
            Status      = $status
            LastBackup  = if ($monitor -and $role -eq 'Primary') { $monitor.TimeSinceLastBackup } else { $null }
            LastCopy    = if ($monitor -and $role -eq 'Secondary') { $monitor.TimeSinceLastCopy } else { $null }
            LastRestore = if ($monitor -and $role -eq 'Secondary') { $monitor.TimeSinceLastRestore } else { $null }
            LastFile    = if (-not $monitor) { $null }
                          elseif ($role -eq 'Primary') { Get-FileName $monitor.LastBackupFile }
                          else { Get-FileName $monitor.LastRestoredFile }
        }
    }
}

if ($unhealthy) {
    Write-Warning "$unhealthy log shipping check(s) not healthy."
    exit 1
}
exit 0
