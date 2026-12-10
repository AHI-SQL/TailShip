# Log shipping configuration: copy this file, adapt it, and pass it to the scripts with -ConfigPath.
#
# The two servers are named by role at setup time. After a role reversal the scripts read the
# current direction from msdb, so the same file keeps working whichever server is primary.
@{
    # SQL Server instances: primary (source) and secondary (destination) at setup time.
    PrimaryInstance        = 'SQLPRD01'
    SecondaryInstance      = 'SQLDR01'

    # User databases to ship. They must be in the FULL recovery model (see -SetFullRecovery).
    Databases              = @('Sales', 'Stock')

    # Network share where the primary writes its log backups and the secondary reads them.
    # The SQL Server and SQL Server Agent service accounts of both servers need read and write
    # access, on the share and on the folder.
    BackupSharedPath       = '\\FILESERVER01\LogShipping'

    # Folder where the copy job of the server that receives the logs puts them before restoring.
    # A UNC path, in which {0} stands for the name of that server: the same setting then works
    # in both directions after a role reversal. Share a local folder of each server, for example
    # D:\LogShipping\Copy, under the same share name, with read and write access for the service
    # accounts of that server. (dbatools checks the folder from the machine running the scripts,
    # so a local path such as D:\LogShipping\Copy would only work when they run on the secondary.)
    CopyDestinationFolder  = '\\{0}\LogShippingCopy'

    # Frequency of the three SQL Server Agent jobs, in minutes. The data loss after a disaster
    # (RPO) is at most about the backup interval plus the copy interval.
    BackupIntervalMinutes  = 5
    CopyIntervalMinutes    = 5
    RestoreIntervalMinutes = 5

    # Delay before a log is restored on the secondary, in minutes: 0 restores at once; a delay
    # gives time to stop the restores before a mistake on the primary (a dropped table) reaches
    # the secondary.
    RestoreDelayMinutes    = 0

    # Retention of the log backups on the share and of the copies on the secondary, in minutes.
    BackupRetentionMinutes = 4320   # 3 days
    CopyRetentionMinutes   = 4320

    # Alert thresholds of the log shipping monitor, in minutes: no log backup, or no log restored,
    # for longer than this raises error 14420 or 14421 in the SQL Server error log.
    BackupAlertThresholdMinutes  = 60
    RestoreAlertThresholdMinutes = 45

    # Compress the log backups (less network traffic and disk space, a little more CPU).
    CompressBackup         = $true
}
