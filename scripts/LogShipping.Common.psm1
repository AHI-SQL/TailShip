<#
    Functions shared by the log shipping scripts: configuration, connections, current state.
#>

Set-StrictMode -Version Latest

$RequiredSettings = @(
    'PrimaryInstance', 'SecondaryInstance', 'Databases', 'BackupSharedPath', 'CopyDestinationFolder',
    'BackupIntervalMinutes', 'CopyIntervalMinutes', 'RestoreIntervalMinutes', 'RestoreDelayMinutes',
    'BackupRetentionMinutes', 'CopyRetentionMinutes', 'BackupAlertThresholdMinutes',
    'RestoreAlertThresholdMinutes', 'CompressBackup'
)

function Import-LogShippingConfig {
    <# Reads a .psd1 configuration file and checks that every setting is present. #>
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path)) { throw "Configuration file not found: $Path" }
    $config = Import-PowerShellDataFile -LiteralPath $Path

    $missing = $RequiredSettings | Where-Object { -not $config.ContainsKey($_) }
    if ($missing) { throw "Missing settings in ${Path}: $($missing -join ', ')" }
    if (@($config.Databases).Count -eq 0) { throw "No database listed in $Path" }
    if ($config.BackupSharedPath -notmatch '^\\\\') { throw "BackupSharedPath must be a UNC path (\\server\share): $($config.BackupSharedPath)" }
    if ($config.CopyDestinationFolder -notmatch '^\\\\') { throw "CopyDestinationFolder must be a UNC path (\\{0}\share): $($config.CopyDestinationFolder)" }
    if ($config.PrimaryInstance -eq $config.SecondaryInstance) { throw 'PrimaryInstance and SecondaryInstance must differ.' }

    $config.Databases = @($config.Databases)
    return $config
}

function Get-CopyFolder {
    <#
        Copy folder of the server that receives the logs: CopyDestinationFolder with {0} replaced
        by the computer name of that server (SQLDR01 for SQLDR01\INST1 or SQLDR01,1433).
    #>
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] [string] $Instance)
    $computer = ($Instance -replace '^tcp:', '' -split '[\\,]')[0]
    return ($Config.CopyDestinationFolder -f $computer).TrimEnd('\')
}

function Assert-Dbatools {
    <# Loads dbatools 2.0 or later and accepts self-signed certificates for this session only. #>
    $module = Get-Module -ListAvailable -Name dbatools | Sort-Object Version -Descending | Select-Object -First 1
    if (-not $module) { throw 'The PowerShell module dbatools is missing: Install-Module dbatools -Scope CurrentUser' }
    if ($module.Version -lt [version] '2.0') { throw "dbatools $($module.Version) is too old: 2.0 or later is needed." }
    Import-Module dbatools -MinimumVersion 2.0
    # dbatools 2 encrypts connections and validates certificates; lab and internal instances often
    # use the self-signed certificate of SQL Server. Applies to the current session only.
    Set-DbatoolsInsecureConnection -SessionOnly | Out-Null
}

function Get-CredentialSplat {
    <# @{ SqlCredential = ... } when a SQL credential is given, otherwise Windows authentication. #>
    param([pscredential] $SqlCredential)
    if ($SqlCredential) { return @{ SqlCredential = $SqlCredential } }
    return @{}
}

function Write-Step {
    <# Progress message, with the time. #>
    param([Parameter(Mandatory)] [string] $Message)
    Write-Host ('{0:HH:mm:ss}  {1}' -f (Get-Date), $Message)
}

function Get-FileName {
    <# File name of a Windows path, also when the script runs on Linux (Split-Path would not split it). #>
    param([AllowNull()] [AllowEmptyString()] [string] $Path)
    if (-not $Path) { return $null }
    return ($Path -split '[\\/]')[-1]
}

function Invoke-LsQuery {
    <# Runs a query and stops on error. #>
    param(
        [Parameter(Mandatory)] [string] $SqlInstance,
        [Parameter(Mandatory)] [string] $Query,
        [string] $Database = 'master',
        [hashtable] $Parameters,
        [pscredential] $SqlCredential
    )
    $splat = Get-CredentialSplat $SqlCredential
    if ($Parameters) { $splat.SqlParameter = $Parameters }
    Invoke-DbaQuery -SqlInstance $SqlInstance -Database $Database -Query $Query -EnableException @splat
}

function New-LogShippingParameters {
    <#
        Parameters of Invoke-DbaDbLogShipping from the configuration, for one direction.
        Every job runs daily, every N minutes, from midnight to 23:59:59. Alerts are raised by the
        log shipping alert jobs of each instance (error 14420 on the primary, 14421 on the secondary).
    #>
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] [string] $SourceInstance,
        [Parameter(Mandatory)] [string] $DestinationInstance,
        [pscredential] $SqlCredential
    )
    $parameters = @{
        SourceSqlInstance                      = $SourceInstance
        DestinationSqlInstance                 = $DestinationInstance
        SharedPath                             = $Config.BackupSharedPath
        CopyDestinationFolder                  = Get-CopyFolder -Config $Config -Instance $DestinationInstance

        BackupScheduleFrequencyType            = 'Daily'
        BackupScheduleFrequencyInterval        = 1
        BackupScheduleFrequencySubdayType      = 'Minutes'
        BackupScheduleFrequencySubdayInterval  = $Config.BackupIntervalMinutes
        CopyScheduleFrequencyType              = 'Daily'
        CopyScheduleFrequencyInterval          = 1
        CopyScheduleFrequencySubdayType        = 'Minutes'
        CopyScheduleFrequencySubdayInterval    = $Config.CopyIntervalMinutes
        RestoreScheduleFrequencyType           = 'Daily'
        RestoreScheduleFrequencyInterval       = 1
        RestoreScheduleFrequencySubdayType     = 'Minutes'
        RestoreScheduleFrequencySubdayInterval = $Config.RestoreIntervalMinutes

        BackupRetention                        = $Config.BackupRetentionMinutes
        CopyRetention                          = $Config.CopyRetentionMinutes
        RestoreDelay                           = $Config.RestoreDelayMinutes
        BackupThreshold                        = $Config.BackupAlertThresholdMinutes
        RestoreThreshold                       = $Config.RestoreAlertThresholdMinutes
        PrimaryThresholdAlertEnabled           = $true
        SecondaryThresholdAlertEnabled         = $true
        CompressBackup                         = [bool] $Config.CompressBackup

        NoRecovery                             = $true   # secondary databases stay RESTORING
        Force                                  = $true   # no prompt; defaults for the settings not given
        EnableException                        = $true
    }
    if ($SqlCredential) {
        $parameters.SourceSqlCredential = $SqlCredential
        $parameters.DestinationSqlCredential = $SqlCredential
    }
    return $parameters
}

function New-LogShippingFolders {
    <#
        Creates the folder of a database on the share (by the source instance) and in the copy
        folder (by the destination instance), through SQL Server, with the rights of their service
        accounts. Invoke-DbaDbLogShipping would otherwise create them with the rights of the
        account running the script.
    #>
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] [string] $SourceInstance,
        [Parameter(Mandatory)] [string] $DestinationInstance,
        [Parameter(Mandatory)] [string] $Database,
        [pscredential] $SqlCredential
    )
    $folders = @(
        @{ Server = $SourceInstance; Path = '{0}\{1}' -f $Config.BackupSharedPath.TrimEnd('\'), $Database }
        @{ Server = $DestinationInstance; Path = '{0}\{1}' -f (Get-CopyFolder -Config $Config -Instance $DestinationInstance), $Database }
    )
    foreach ($folder in $folders) {
        Invoke-LsQuery -SqlInstance $folder.Server -SqlCredential $SqlCredential -Query 'EXEC master.dbo.xp_create_subdir @path;' `
            -Parameters @{ path = $folder.Path } | Out-Null
    }
}

function Get-LogShippingState {
    <#
        Current state of each database of the configuration, read from msdb on both servers:
        which server is primary now, the state of the database on each side, the job names.
        A server that cannot be reached is reported as such (unplanned failover).
    #>
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [pscredential] $SqlCredential
    )

    $servers = @($Config.PrimaryInstance, $Config.SecondaryInstance)
    $info = @{}
    foreach ($server in $servers) {
        try {
            $info[$server] = @{
                Reachable = $true
                Databases = @(Invoke-LsQuery -SqlInstance $server -SqlCredential $SqlCredential -Query 'SELECT name, state_desc, is_in_standby FROM sys.databases;')
                Primary   = @(Invoke-LsQuery -SqlInstance $server -SqlCredential $SqlCredential -Database msdb -Query @'
SELECT pd.primary_database, ps.secondary_server, j.name AS backup_job, j.enabled AS backup_job_enabled
FROM dbo.log_shipping_primary_databases AS pd
    LEFT JOIN dbo.log_shipping_primary_secondaries AS ps ON ps.primary_id = pd.primary_id
    LEFT JOIN dbo.sysjobs AS j ON j.job_id = pd.backup_job_id;
'@)
                Secondary = @(Invoke-LsQuery -SqlInstance $server -SqlCredential $SqlCredential -Database msdb -Query @'
SELECT sd.secondary_database, s.primary_server, cj.name AS copy_job, rj.name AS restore_job,
       cj.enabled AS copy_job_enabled, rj.enabled AS restore_job_enabled
FROM dbo.log_shipping_secondary_databases AS sd
    JOIN dbo.log_shipping_secondary AS s ON s.secondary_id = sd.secondary_id
    LEFT JOIN dbo.sysjobs AS cj ON cj.job_id = s.copy_job_id
    LEFT JOIN dbo.sysjobs AS rj ON rj.job_id = s.restore_job_id;
'@)
            }
        } catch {
            Write-Warning "$server cannot be reached: $($_.Exception.Message)"
            $info[$server] = @{ Reachable = $false; Databases = @(); Primary = @(); Secondary = @() }
        }
    }

    foreach ($database in $Config.Databases) {
        $primary = $servers | Where-Object { $info[$_].Primary | Where-Object primary_database -eq $database } | Select-Object -First 1
        $secondary = $servers | Where-Object { $info[$_].Secondary | Where-Object secondary_database -eq $database } | Select-Object -First 1
        # The primary may be down: the secondary still knows its name.
        if (-not $primary -and $secondary) {
            $primary = ($info[$secondary].Secondary | Where-Object secondary_database -eq $database).primary_server
        }
        $stateOf = {
            param($server)
            if (-not $server -or -not $info.ContainsKey($server)) { return $null }
            if (-not $info[$server].Reachable) { return 'UNREACHABLE' }
            $db = $info[$server].Databases | Where-Object name -eq $database
            if (-not $db) { return 'MISSING' }
            if ($db.is_in_standby) { return 'STANDBY' }
            return $db.state_desc
        }
        $primaryRow = if ($primary -and $info.ContainsKey($primary)) { $info[$primary].Primary | Where-Object primary_database -eq $database }
        $secondaryRow = if ($secondary) { $info[$secondary].Secondary | Where-Object secondary_database -eq $database }

        [pscustomobject] @{
            Database          = $database
            Configured        = [bool] ($primaryRow -or $secondaryRow)
            PrimaryInstance   = $primary
            SecondaryInstance = $secondary
            PrimaryState      = & $stateOf $primary
            SecondaryState    = & $stateOf $secondary
            BackupJob         = if ($primaryRow) { $primaryRow.backup_job } else { $null }
            CopyJob           = if ($secondaryRow) { $secondaryRow.copy_job } else { $null }
            RestoreJob        = if ($secondaryRow) { $secondaryRow.restore_job } else { $null }
        }
    }
}

Export-ModuleMember -Function Get-FileName, Get-CopyFolder, Import-LogShippingConfig, New-LogShippingParameters, New-LogShippingFolders, Assert-Dbatools, Get-CredentialSplat, Write-Step, Invoke-LsQuery, Get-LogShippingState
