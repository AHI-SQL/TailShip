# TailShip

**SQL Server log shipping with dbatools, from setup to a failover that loses no transaction.**

TailShip is a set of PowerShell scripts, built on [dbatools](https://dbatools.io), that set up, monitor, fail over and remove SQL Server log shipping for a list of databases, from one configuration file.

## Contents

- [How log shipping works](#how-log-shipping-works)
- [Repository layout](#repository-layout)
- [Requirements](#requirements)
- [Configuration](#configuration)
- [Setting up](#setting-up)
- [Monitoring](#monitoring)
- [Planned failover and role reversal](#planned-failover-and-role-reversal)
- [Emergency failover](#emergency-failover)
- [Removing log shipping](#removing-log-shipping)
- [Tests](#tests)
- [Changes from the first version](#changes-from-the-first-version)

## How log shipping works

```text
   primary                         share                          secondary
 ┌──────────┐   LSBackup job    ┌──────────────┐   LSCopy job    ┌──────────┐
 │ database │ ── BACKUP LOG ──▶ │ \\srv\share  │ ──── copy ────▶ │ local    │
 │  ONLINE  │   every N min     │  <db>\*.trn  │   every N min   │ share    │
 └──────────┘                   └──────────────┘                 └────┬─────┘
                                                      LSRestore job   │ RESTORE LOG
                                                      every N min     ▼ WITH NORECOVERY
                                                                 ┌──────────┐
                                                                 │ database │
                                                                 │RESTORING │
                                                                 └──────────┘
```

Three SQL Server Agent jobs per database: the primary backs up its log to a share; the secondary copies the files to a share of its own and restores them. The secondary database stays `RESTORING`, a few minutes behind. A failover restores the last logs and brings it online.

Log shipping works in the Standard, Web and Enterprise editions (not Express, which has no SQL Server Agent), across any distance, and with several secondaries. It is often used for disaster recovery and for migrations to a new server with a downtime of a few minutes. It does not fail over automatically: an operator decides, which these scripts make quick and safe.

## Repository layout

```text
config\
    LogShipping.example.psd1       Configuration: servers, databases, share, schedules, thresholds
scripts\
    LogShipping.Common.psm1        Shared functions: configuration, current state read from msdb
    Install-LogShipping.ps1        Checks the prerequisites, sets up log shipping
    Get-LogShippingStatus.ps1      Health of every database; exit code 1 if one is not healthy
    Invoke-LogShippingFailover.ps1 Planned failover with role reversal, or emergency failover
    Remove-LogShipping.ps1         Removes the configuration and jobs (and the secondary database)
tests\
    Invoke-TailShipTest.ps1        End-to-end test on two test instances
```

Every script takes `-ConfigPath`, and `-SqlCredential` for a SQL Server login (Windows authentication otherwise). The scripts that change something support `-WhatIf` and `-Confirm`.

## Requirements

- **A Windows machine to run the scripts**, with PowerShell 5.1 or 7 and **dbatools 2.0 or later** (`Install-Module dbatools -Scope CurrentUser`). The account running them must be able to read the backup share and the copy folders: `Invoke-DbaDbLogShipping` checks them from that machine, not only from SQL Server. From a remote PowerShell session (WinRM), network shares are not reachable (second hop): work in an RDP session, or from a scheduled task.
- Two SQL Server instances with SQL Server Agent running. The secondary must be the same version as the primary, or later (after a role reversal, the other way round too: use the same version on both).
- A network share for the log backups, with read and write access for the SQL Server and SQL Server Agent service accounts of both servers.
- On each server, a shared copy folder, under the same share name (see `CopyDestinationFolder`).
- sysadmin on both instances for the account running the scripts.

The scripts call `Set-DbatoolsInsecureConnection -SessionOnly`: dbatools 2 validates the server certificate by default, and many internal instances use the self-signed certificate of SQL Server. The setting applies to the PowerShell session only. Remove the call if your instances have trusted certificates.

## Configuration

Copy `config\LogShipping.example.psd1`, then adapt it. The comments in the file describe every setting.

| Setting | Example | Note |
|---|---|---|
| `PrimaryInstance`, `SecondaryInstance` | `SQLPRD01`, `SQLDR01` | roles at setup time; later, the scripts read the direction from msdb |
| `Databases` | `@('Sales', 'Stock')` | user databases |
| `BackupSharedPath` | `\\FILESERVER01\LogShipping` | UNC path; one subfolder per database is created |
| `CopyDestinationFolder` | `\\{0}\LogShippingCopy` | UNC path; `{0}` is replaced by the name of the server receiving the logs, so the setting works in both directions |
| `BackupIntervalMinutes`, `CopyIntervalMinutes`, `RestoreIntervalMinutes` | `5` | the data lost in a disaster is at most about backup + copy interval |
| `RestoreDelayMinutes` | `0` | a delay keeps time to stop the restores before a mistake reaches the secondary |
| `BackupRetentionMinutes`, `CopyRetentionMinutes` | `4320` | files older than this are deleted |
| `BackupAlertThresholdMinutes`, `RestoreAlertThresholdMinutes` | `60`, `45` | beyond them, the alert jobs raise errors 14420 and 14421 |
| `CompressBackup` | `$true` | |

Keep one file per pair of servers, for example `config\Production.psd1`: `.gitignore` keeps these files out of the repository, only the example is versioned. The configuration holds no password.

## Setting up

```powershell
.\scripts\Install-LogShipping.ps1 -ConfigPath .\config\Production.psd1 -WhatIf
.\scripts\Install-LogShipping.ps1 -ConfigPath .\config\Production.psd1
```

Before changing anything, the script checks that both Agents run, that both instances see the share, that the secondary sees its copy folder, that this machine sees both, and, for each database, that it exists and is online on the primary, is not already shipped, and does not exist on the secondary. A database in the `SIMPLE` or `BULK_LOGGED` recovery model stops the script, unless `-SetFullRecovery` is given.

Then, for each database: its folders on the share and in the copy folder, created by SQL Server with the rights of its service accounts; a full backup to the share, restored on the secondary `WITH NORECOVERY`, and the three jobs, created with the schedules, retention and thresholds of the configuration. For a large database, the full backup and its restore take as long as usual: plan them.

Job names: `LSBackup_<database>` on the primary, `LSCopy_<primary>_<database>` and `LSRestore_<primary>_<database>` on the secondary.

## Monitoring

```powershell
.\scripts\Get-LogShippingStatus.ps1 -ConfigPath .\config\Production.psd1 | Format-Table
```

```text
Database Role      SqlInstance State     Healthy Status LastBackup LastCopy LastRestore LastFile
-------- ----      ----------- -----     ------- ------ ---------- -------- ----------- --------
Sales    Primary   SQLPRD01    ONLINE    True    All OK 3                               Sales_20261210142500.trn
Sales    Secondary SQLDR01     RESTORING True    All OK            2        1           Sales_20261210142500.trn
```

The `Last*` columns are minutes since the last backup, copy and restore, from the log shipping monitor tables of msdb (`Test-DbaDbLogShipStatus`). A row is healthy when the monitor says `All OK` and the database is `ONLINE` on the primary, `RESTORING` or `STANDBY` on the secondary. When one row is not healthy, the script writes a warning and ends with exit code 1: it can run as a SQL Server Agent job step or from a monitoring tool.

The alert jobs created by the setup (`LSAlert_<server>`) also raise errors 14420 (no backup for too long) and 14421 (no restore for too long). Create SQL Server Agent alerts on these two errors to be notified.

## Planned failover and role reversal

For maintenance of the primary, a migration, or a disaster recovery test. Both servers are up; **stop the application first**.

```powershell
.\scripts\Invoke-LogShippingFailover.ps1 -ConfigPath .\config\Production.psd1
```

For each database:

1. The backup job of the primary is disabled; a running backup is waited for.
2. The remaining sessions on the database are closed, and the tail of the log is backed up `WITH NORECOVERY`. The primary database becomes `RESTORING`: nothing can change it any more. The file follows the naming of the log shipping jobs (`<database>_<UTC yyyyMMddHHmmss>.trn`), so the jobs carry it like any other file.
3. On the secondary, the restore delay is set to 0, the copy and restore jobs run, and the script checks that the tail backup is the last file restored. **No transaction is lost.** If it is not, the script stops: the secondary is untouched, and the message says how to bring the primary back.
4. The copy and restore jobs are disabled and the secondary database is restored `WITH RECOVERY`: it is online.
5. The old configuration is removed and log shipping is set up the other way (`-NoInitialization`). The old primary database, `RESTORING` at exactly the same point, becomes the new secondary: **no full backup, no full restore**.

Point the application at the new primary (or switch a DNS alias), and restart it. Running the same command again fails back.

`-SkipRoleReversal` stops after step 4 and leaves the old primary `RESTORING`, without log shipping back to it. `-Database` limits the failover to some databases of the configuration. The script asks for confirmation; `-Confirm:$false` skips it.

## Emergency failover

The primary is lost.

```powershell
.\scripts\Invoke-LogShippingFailover.ps1 -ConfigPath .\config\Production.psd1 -Mode Emergency
```

For each database, the copy and restore jobs run one last time, to restore whatever reached the share; their failures are reported, not fatal. Then the jobs are disabled and the database is brought online. The transactions not yet backed up, or not yet copied, are lost: the script prints the last file restored.

When the old primary is back, its databases are still `ONLINE` and have diverged: they cannot become secondaries as they are. Run `Remove-LogShipping.ps1` to clear the old configuration, keep or drop the old databases, then set log shipping up again from the new primary, with a configuration file whose `PrimaryInstance` is the new primary.

## Removing log shipping

```powershell
.\scripts\Remove-LogShipping.ps1 -ConfigPath .\config\Production.psd1
.\scripts\Remove-LogShipping.ps1 -ConfigPath .\config\Production.psd1 -Database Sales -RemoveSecondaryDatabase
```

Deletes the log shipping configuration and the jobs on both servers, whichever is primary now. The primary database is left as it is; the secondary database is left `RESTORING`, or dropped with `-RemoveSecondaryDatabase`. The files on the share and in the copy folder are left; delete them once they are no longer needed.

## Tests

`tests\Invoke-TailShipTest.ps1` runs the scripts on two **test** instances, as an operator would, and checks each result. It creates and drops the databases `LsTest_Sales` and `LsTest_Stock` on both instances, and starts the jobs itself instead of waiting for their schedules.

```powershell
.\tests\Invoke-TailShipTest.ps1 -PrimaryInstance SQLTEST1 -SecondaryInstance SQLTEST2 `
    -SharedPath \\FILESERVER01\LogShippingTest -CopyDestinationFolder '\\{0}\LogShippingCopy' -Cleanup
```

What it checks:

- setup refused for a database in the `SIMPLE` recovery model, then done with `-SetFullRecovery`; refused for a database already shipped;
- rows shipped; status healthy, exit code 0; a late restore reported, exit code 1;
- planned failover with an application session still open: roles reversed, the row written after the last log backup is on the new primary, the old primary reused without a full restore, rows shipped the other way;
- planned failback;
- emergency failover of one database: online with the rows shipped, the other database untouched, a second failover refused;
- removal: configuration and jobs gone, secondary database dropped with `-RemoveSecondaryDatabase`, primary left online.

Last run, 2026-12-10: two SQL Server 2022 CU12 Developer instances on Windows Server 2025, dbatools 2.9.2, Windows PowerShell 5.1, SQL Server authentication. All 24 checks passed, in 5 minutes.

## Changes from the first version

The first version had three scripts with hard-coded server, database and share names. This version:

- reads everything from a configuration file, and the current direction from msdb;
- checks the prerequisites before changing anything, instead of failing halfway;
- no longer backs up every user database of every listed instance before the setup (the setup takes the full backups it needs), and no longer switches every `SIMPLE` database to `FULL` without being asked;
- replaces the recovery-only failover, which lost the transactions after the last log backup and left the old primary writable, by a planned failover with a tail-log backup and role reversal, and an explicit emergency mode;
- sets retention and alert thresholds, and reports the status with an exit code;
- adds the removal of log shipping and an end-to-end test.
