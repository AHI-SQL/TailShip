<#
.SYNOPSIS
    Removes log shipping for the databases of a configuration file.

.DESCRIPTION
    For each database, whichever server is primary now: deletes the log shipping configuration
    and the backup, copy and restore jobs on both servers (Remove-DbaDbLogShipping).
    The primary database is left as it is. The secondary database is left RESTORING, unless
    -RemoveSecondaryDatabase is given: it is then dropped.

    After an emergency failover, when the old primary is back, run it to clear what is left
    there, before setting log shipping up again in the other direction.

.PARAMETER ConfigPath
    Configuration file, see config\LogShipping.example.psd1.

.PARAMETER SqlCredential
    SQL Server login used on both instances. Windows authentication when omitted.

.PARAMETER Database
    Only these databases of the configuration. All of them by default.

.PARAMETER RemoveSecondaryDatabase
    Also drops the database on the secondary.

.EXAMPLE
    .\scripts\Remove-LogShipping.ps1 -ConfigPath .\config\Production.psd1 -RemoveSecondaryDatabase
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)] [string] $ConfigPath,
    [pscredential] $SqlCredential,
    [string[]] $Database,
    [switch] $RemoveSecondaryDatabase
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'LogShipping.Common.psm1') -Force
Assert-Dbatools

$config = Import-LogShippingConfig -Path $ConfigPath
if ($Database) {
    $unknown = $Database | Where-Object { $_ -notin $config.Databases }
    if ($unknown) { throw "Not in the configuration: $($unknown -join ', ')" }
    $config.Databases = @($Database)
}

foreach ($db in Get-LogShippingState -Config $config -SqlCredential $SqlCredential) {
    if (-not $db.Configured) { Write-Step "$($db.Database): not log shipped, skipped"; continue }
    $primary = if ($db.PrimaryInstance) { $db.PrimaryInstance } else { $config.PrimaryInstance }
    $secondary = if ($db.SecondaryInstance) { $db.SecondaryInstance } else { @($config.PrimaryInstance, $config.SecondaryInstance) | Where-Object { $_ -ne $primary } }
    $action = if ($RemoveSecondaryDatabase) { 'Remove log shipping and drop the secondary database' } else { 'Remove log shipping' }
    if (-not $PSCmdlet.ShouldProcess("$($db.Database): $primary -> $secondary", $action)) { continue }

    $remove = @{ PrimarySqlInstance = $primary; SecondarySqlInstance = $secondary; Database = $db.Database }
    if ($SqlCredential) { $remove.PrimarySqlCredential = $SqlCredential; $remove.SecondarySqlCredential = $SqlCredential }
    Write-Step "$($db.Database): removing log shipping $primary -> $secondary"
    Remove-DbaDbLogShipping @remove -RemoveSecondaryDatabase:$RemoveSecondaryDatabase -EnableException -Confirm:$false | Out-Null
}
