/* ============================================================================
   restore_readiness.sql -- can this database actually be restored, and to when

   Purpose:
     backup_verification.sql answers "are backups recent". This script
     answers the harder question behind it: does a usable restore sequence
     exist right now. For every database it checks the recovery model
     posture, finds the latest non-copy-only full backup and the newest
     differential actually based on it, walks the transaction log backups
     after that base looking for a gap in the LSN chain, and reports the
     latest point the recorded backups can reach.

     A recent backup is not the same as a restorable chain. A differential
     based on a full backup nobody kept, a log chain broken by a switch to
     SIMPLE recovery, or a missing log backup in the middle all leave
     recent-looking backups that cannot be restored past the break. Those
     are the failures this script exists to surface before an incident does.

   Usage (sqlcmd):
     sqlcmd -S db.example.local -E -i restore_readiness.sql

     Set @DatabaseName below to also list the ordered restore sequence
     (full, differential, then each log backup with its device) for one
     database. Leave it NULL for the instance summary only.

   Thresholds (DECLARE variables below):
     @DatabaseName     One database to list the restore sequence for,
                       or NULL. Default NULL.
     @MaxLogAgeHours   Flag FULL or BULK_LOGGED databases whose newest
                       log backup in the chain is older. Default 2.
     @MaxFullAgeHours  Flag databases whose latest full backup is older.
                       Default 48.

   Compatibility:
     SQL Server 2016 or later. Reviewed against the documented msdb
     backupset and backupmediafamily schemas and sys.databases. Not
     executed against a live SQL Server instance during development;
     see the README testing status.

   Requires:
     Read access to msdb.dbo.backupset, msdb.dbo.backupmediafamily, and
     sys.databases.

   Notes:
     - The base is the newest full backup that is not copy-only, because
       only an ordinary full backup becomes the differential base. A
       copy-only full is a valid restore starting point on its own, but
       no differential points at it, so it is not the chain base here.
     - A differential belongs to that full only when its
       differential_base_lsn equals the full backup checkpoint_lsn. A
       newer differential based on some other full is reported as a
       mismatch, not silently used.
     - Log backups link by LSN, not by clock. Each log backup must start
       at or before the point already covered (first_lsn at or below the
       previous last_lsn) and reach beyond it. A first_lsn above the
       previous last_lsn is a gap: nothing after it can be applied.
     - Copy-only log backups are excluded from the chain walk. They do
       not truncate the log and their LSN range overlaps the regular
       chain, so counting them could mask a real gap.
     - Backups are matched on database_guid and recovery fork as well as
       name, so history left behind by a dropped and recreated database
       of the same name does not join the chain.
     - msdb history is only as complete as its retention. If history was
       purged, this script judges what is recorded, and a chain that
       looks broken may only be a chain whose records were deleted. The
       backup files themselves, read with RESTORE HEADERONLY, are the
       final authority. See docs/backup-restore-recovery.md.
     - Device names in section 5 are real paths on the server that took
       the backups. Treat captured output as environment detail.

   Safety:
     Read-only. Temp tables hold the working set for this session only.
   ============================================================================ */

SET NOCOUNT ON;

DECLARE @DatabaseName    sysname = NULL;
DECLARE @MaxLogAgeHours  int = 2;
DECLARE @MaxFullAgeHours int = 48;
DECLARE @Now             datetime = GETDATE();

PRINT '================================================================';
PRINT ' SQL Server restore readiness';
PRINT ' Server        : ' + @@SERVERNAME;
PRINT ' Full older than ' + CAST(@MaxFullAgeHours AS nvarchar(10))
      + 'h, log chain ending more than '
      + CAST(@MaxLogAgeHours AS nvarchar(10)) + 'h ago are flagged';
PRINT '================================================================';

/* ----------------------------------------------------------------------------
   Working set: latest chain base per database, then the log walk.
   ---------------------------------------------------------------------------- */
IF OBJECT_ID('tempdb..#base') IS NOT NULL DROP TABLE #base;
IF OBJECT_ID('tempdb..#log_walk') IS NOT NULL DROP TABLE #log_walk;

;WITH latest_full AS
(
    SELECT  bs.*,
            ROW_NUMBER() OVER (PARTITION BY bs.database_name
                               ORDER BY bs.backup_finish_date DESC,
                                        bs.backup_set_id DESC) AS rn
    FROM msdb.dbo.backupset AS bs
    INNER JOIN sys.databases AS d
        ON d.name = bs.database_name
       AND bs.backup_finish_date >= d.create_date
    WHERE bs.type = 'D'
      AND bs.is_copy_only = 0
),
latest_diff AS
(
    SELECT  bs.*,
            ROW_NUMBER() OVER (PARTITION BY bs.database_name
                               ORDER BY bs.backup_finish_date DESC,
                                        bs.backup_set_id DESC) AS rn
    FROM msdb.dbo.backupset AS bs
    INNER JOIN latest_full AS f
        ON  f.database_name = bs.database_name
        AND f.rn = 1
        AND bs.differential_base_lsn = f.checkpoint_lsn
        AND bs.database_guid = f.database_guid
        AND bs.last_recovery_fork_guid = f.last_recovery_fork_guid
    WHERE bs.type = 'I'
),
newest_diff_any_base AS
(
    SELECT  bs.database_name,
            bs.backup_finish_date,
            bs.differential_base_lsn,
            ROW_NUMBER() OVER (PARTITION BY bs.database_name
                               ORDER BY bs.backup_finish_date DESC,
                                        bs.backup_set_id DESC) AS rn
    FROM msdb.dbo.backupset AS bs
    WHERE bs.type = 'I'
)
SELECT  d.name                    AS database_name,
        d.recovery_model_desc,
        d.state_desc,
        d.log_reuse_wait_desc,
        f.backup_set_id           AS full_set_id,
        f.backup_finish_date      AS full_finish,
        f.checkpoint_lsn          AS full_checkpoint_lsn,
        f.last_lsn                AS full_last_lsn,
        f.has_backup_checksums    AS full_has_checksums,
        f.is_damaged              AS full_is_damaged,
        f.database_guid,
        f.last_recovery_fork_guid,
        df.backup_set_id          AS diff_set_id,
        df.backup_finish_date     AS diff_finish,
        df.last_lsn               AS diff_last_lsn,
        df.has_backup_checksums   AS diff_has_checksums,
        df.is_damaged             AS diff_is_damaged,
        nd.backup_finish_date     AS newest_diff_finish,
        nd.differential_base_lsn  AS newest_diff_base_lsn,
        COALESCE(df.last_lsn, f.last_lsn) AS covered_lsn,
        COALESCE(df.backup_finish_date, f.backup_finish_date)
                                  AS base_finish
INTO #base
FROM sys.databases AS d
LEFT JOIN latest_full AS f
    ON f.database_name = d.name AND f.rn = 1
LEFT JOIN latest_diff AS df
    ON df.database_name = d.name AND df.rn = 1
LEFT JOIN newest_diff_any_base AS nd
    ON nd.database_name = d.name AND nd.rn = 1
WHERE d.name <> 'tempdb';

/* Log backups that extend the base, in LSN order, with the previous
   covered point beside each one so a gap is visible in one pass. */
;WITH chain_logs AS
(
    SELECT  b.database_name,
            bs.backup_set_id,
            bs.backup_start_date,
            bs.backup_finish_date,
            bs.first_lsn,
            bs.last_lsn,
            bs.begins_log_chain,
            bs.has_backup_checksums,
            bs.is_damaged,
            bs.has_bulk_logged_data,
            MAX(bs.last_lsn) OVER (PARTITION BY b.database_name
                                   ORDER BY bs.first_lsn,
                                            bs.backup_set_id
                                   ROWS BETWEEN UNBOUNDED PRECEDING
                                            AND 1 PRECEDING)
                                  AS prev_last_lsn,
            ROW_NUMBER() OVER (PARTITION BY b.database_name
                               ORDER BY bs.first_lsn,
                                        bs.backup_set_id) AS seq
    FROM #base AS b
    INNER JOIN msdb.dbo.backupset AS bs
        ON  bs.database_name = b.database_name
        AND bs.database_guid = b.database_guid
        AND bs.last_recovery_fork_guid = b.last_recovery_fork_guid
        AND bs.type = 'L'
        AND bs.is_copy_only = 0
        AND bs.last_lsn > b.covered_lsn
)
SELECT  *,
        CASE
            WHEN seq = 1 AND first_lsn > (SELECT covered_lsn FROM #base AS b
                                          WHERE b.database_name
                                                = chain_logs.database_name)
                THEN 'GAP BEFORE FIRST LOG'
            WHEN seq > 1 AND first_lsn > prev_last_lsn
                THEN 'GAP'
            ELSE 'LINKED'
        END AS link_status
INTO #log_walk
FROM chain_logs;

/* ----------------------------------------------------------------------------
   1. Recovery posture
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 1. Recovery posture ---';
SELECT  database_name,
        recovery_model_desc AS recovery_model,
        state_desc,
        log_reuse_wait_desc,
        CASE
            WHEN recovery_model_desc = 'SIMPLE'
                THEN 'SIMPLE: restore reaches the last full or '
                   + 'differential only, no point in time'
            WHEN log_reuse_wait_desc = 'LOG_BACKUP'
                THEN 'ATTENTION: log reuse is waiting on a log backup'
            WHEN state_desc <> 'ONLINE'
                THEN 'REVIEW: database is not ONLINE'
            ELSE 'OK'
        END AS posture
FROM #base
ORDER BY database_name;

/* ----------------------------------------------------------------------------
   2. Restore base: latest full and the differential based on it
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 2. Restore base (latest full, newest differential based on it) ---';
SELECT  database_name,
        full_finish,
        DATEDIFF(HOUR, full_finish, @Now) AS full_age_hours,
        diff_finish,
        CASE
            WHEN full_set_id IS NULL
                THEN 'ATTENTION: no non-copy-only full backup on record'
            WHEN full_is_damaged = 1
                THEN 'ATTENTION: latest full backup is flagged damaged'
            WHEN DATEDIFF(HOUR, full_finish, @Now) > @MaxFullAgeHours
                THEN 'REVIEW: full backup is older than the threshold'
            WHEN newest_diff_finish IS NOT NULL
                 AND (diff_finish IS NULL
                      OR newest_diff_finish > diff_finish)
                THEN 'REVIEW: newest differential is based on a '
                   + 'different full backup'
            WHEN full_has_checksums = 0
                THEN 'REVIEW: full backup has no backup checksum'
            ELSE 'OK'
        END AS base_status
FROM #base
ORDER BY CASE WHEN full_set_id IS NULL THEN 0 ELSE 1 END,
         full_age_hours DESC;

/* ----------------------------------------------------------------------------
   3. Log chain continuity after the base
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 3. Log chain after the base ---';
SELECT  b.database_name,
        b.recovery_model_desc AS recovery_model,
        COUNT(l.backup_set_id) AS log_backups_in_chain,
        COALESCE(SUM(CASE WHEN l.link_status <> 'LINKED'
                          THEN 1 ELSE 0 END), 0) AS gaps,
        COALESCE(SUM(CASE WHEN l.begins_log_chain = 1
                          THEN 1 ELSE 0 END), 0) AS chain_restarts,
        COALESCE(SUM(CASE WHEN l.has_bulk_logged_data = 1
                          THEN 1 ELSE 0 END), 0) AS bulk_logged_logs,
        MAX(l.backup_finish_date) AS chain_reaches,
        CASE
            WHEN b.full_set_id IS NULL
                THEN 'ATTENTION: no base to extend'
            WHEN b.recovery_model_desc = 'SIMPLE'
                THEN 'N/A: SIMPLE recovery has no log chain'
            WHEN COUNT(l.backup_set_id) = 0
                THEN 'ATTENTION: no log backups after the base'
            WHEN SUM(CASE WHEN l.link_status <> 'LINKED'
                          THEN 1 ELSE 0 END) > 0
                THEN 'ATTENTION: gap in the log chain, restore stops '
                   + 'at the break'
            WHEN DATEDIFF(HOUR, MAX(l.backup_finish_date), @Now)
                     > @MaxLogAgeHours
                THEN 'REVIEW: chain is intact but ends hours ago'
            ELSE 'OK'
        END AS chain_status
FROM #base AS b
LEFT JOIN #log_walk AS l
    ON l.database_name = b.database_name
GROUP BY b.database_name, b.recovery_model_desc, b.full_set_id
ORDER BY b.database_name;

PRINT '';
PRINT 'Gap detail (empty is the healthy result):';
SELECT  database_name,
        seq,
        backup_finish_date,
        first_lsn,
        prev_last_lsn,
        link_status
FROM #log_walk
WHERE link_status <> 'LINKED'
ORDER BY database_name, seq;

/* ----------------------------------------------------------------------------
   4. Backup quality flags in the current chain
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 4. Damaged or checksum-free backups in the current chain ---';
SELECT  database_name,
        'Full' AS backup_kind,
        full_finish AS backup_finish,
        CASE WHEN full_is_damaged = 1 THEN 'damaged'
             ELSE 'no backup checksum' END AS finding
FROM #base
WHERE full_is_damaged = 1 OR full_has_checksums = 0
UNION ALL
SELECT  database_name,
        'Differential',
        diff_finish,
        CASE WHEN diff_is_damaged = 1 THEN 'damaged'
             ELSE 'no backup checksum' END
FROM #base
WHERE diff_set_id IS NOT NULL
  AND (diff_is_damaged = 1 OR diff_has_checksums = 0)
UNION ALL
SELECT  database_name,
        'Log',
        backup_finish_date,
        CASE WHEN is_damaged = 1 THEN 'damaged'
             ELSE 'no backup checksum' END
FROM #log_walk
WHERE is_damaged = 1 OR has_backup_checksums = 0
ORDER BY database_name, backup_finish;

/* ----------------------------------------------------------------------------
   5. Ordered restore sequence for one database (set @DatabaseName)
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 5. Restore sequence for @DatabaseName (NULL lists nothing) ---';
;WITH sequence AS
(
    SELECT  1 AS step, 'Full' AS backup_kind, b.full_set_id AS backup_set_id,
            b.full_finish AS backup_finish
    FROM #base AS b
    WHERE b.database_name = @DatabaseName AND b.full_set_id IS NOT NULL
    UNION ALL
    SELECT  2, 'Differential', b.diff_set_id, b.diff_finish
    FROM #base AS b
    WHERE b.database_name = @DatabaseName AND b.diff_set_id IS NOT NULL
    UNION ALL
    SELECT  2 + l.seq, 'Log', l.backup_set_id, l.backup_finish_date
    FROM #log_walk AS l
    WHERE l.database_name = @DatabaseName
)
SELECT  s.step,
        s.backup_kind,
        s.backup_finish,
        bs.position AS file_position,
        bmf.physical_device_name,
        CASE WHEN s.step = (SELECT MAX(step) FROM sequence)
             THEN 'restore last, WITH RECOVERY (or STOPAT for a point '
                + 'in time inside this backup)'
             ELSE 'restore WITH NORECOVERY' END AS restore_note
FROM sequence AS s
INNER JOIN msdb.dbo.backupset AS bs
    ON bs.backup_set_id = s.backup_set_id
INNER JOIN msdb.dbo.backupmediafamily AS bmf
    ON bmf.media_set_id = bs.media_set_id
ORDER BY s.step, bmf.family_sequence_number;

PRINT '';
PRINT 'Striped backups list one row per device file; every file in the';
PRINT 'stripe is required. This script reads msdb history only: confirm';
PRINT 'the files exist and read their headers before relying on them.';
