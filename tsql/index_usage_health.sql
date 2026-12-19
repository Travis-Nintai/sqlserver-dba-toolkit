/* ============================================================================
   index_usage_health.sql -- missing, unused, and write-heavy indexes

   Purpose:
     Answer the three index questions the fragmentation report cannot:
     which indexes the optimizer keeps wishing existed, which existing
     nonclustered indexes nobody reads, and which indexes cost far more
     writes than they earn back in reads. Disabled indexes are listed
     too, because a disabled clustered index makes its table
     inaccessible and a disabled nonclustered index is usually either a
     forgotten experiment or a drop that nobody finished.

     Run in the context of the database you want to check. The missing
     index DMVs are server scoped, so the script filters them to the
     current database; the usage counters are read for this database
     only. Repeat per database.

   Usage (sqlcmd):
     sqlcmd -S db.example.local -d <database> -E -i index_usage_health.sql

   Thresholds (DECLARE variables below):
     @TopN               Rows in the missing index list. Default 20.
     @MinObservationDays Warn when the instance has been up fewer days
                         than this, because every counter below only
                         covers the time since startup. Default 7.
     @MaxReadsUnused     A nonclustered index with at most this many
                         user reads (seeks + scans + lookups) since
                         startup is listed as unused. Default 0.
     @MinUpdates         Minimum user updates before an index can be
                         called write-heavy. Default 1000.
     @WriteHeavyRatio    Updates per read at or above this value, with
                         at least @MinUpdates updates, is write-heavy.
                         Default 10.

   Compatibility:
     SQL Server 2016 or later. Uses sys.dm_db_missing_index_details,
     sys.dm_db_missing_index_groups,
     sys.dm_db_missing_index_group_stats, sys.dm_db_index_usage_stats,
     sys.dm_db_partition_stats, sys.indexes, and sys.dm_os_sys_info.
     Reviewed against the documented catalog and DMV schemas. Not
     executed against a live SQL Server instance during development;
     see the README testing status.

   Requires:
     VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE is enough on SQL
     Server 2022 and later). The missing index and usage DMVs are
     server scoped even though this script reports one database.

   Notes:
     - Every counter here resets when the instance restarts, and usage
       rows for a database also disappear when that database is
       detached or shut down. Section 1 prints the observation window
       so the rest is never read without it. An index used only by a
       month-end job looks unused in a window that contains no
       month-end.
     - Missing index suggestions are per query shape, not per design.
       Several rows often describe overlapping indexes on one table.
       Consolidate them, check the indexes that already exist, and
       put equality columns before inequality columns in the key.
       This script deliberately does not generate CREATE INDEX
       statements, because a generated statement invites being run
       as generated. See docs/index-usage-health.md.
     - The missing index DMVs hold at most 600 groups server wide, so
       on a busy instance a missing suggestion is not proof that no
       query wanted the index.
     - Unused and write-heavy sections consider rowstore nonclustered
       indexes only, and exclude primary key and unique indexes: a
       unique index enforces correctness whether or not anyone reads
       through it. Columnstore, spatial, and memory-optimized indexes
       are out of scope; the usage DMV does not cover all of them.
     - user_updates counts update operations against the table, not
       rows changed. One statement deleting a million rows increments
       it once. Read it as maintenance events, not write volume.
     - Nothing here drops, disables, or creates an index. Every
       section is a candidate list for a change decision, ideally
       after disabling first and watching a full business cycle.

   Safety:
     Read-only.
   ============================================================================ */

SET NOCOUNT ON;

DECLARE @TopN               int   = 20;
DECLARE @MinObservationDays int   = 7;
DECLARE @MaxReadsUnused     bigint = 0;
DECLARE @MinUpdates         bigint = 1000;
DECLARE @WriteHeavyRatio    float  = 10.0;

PRINT '================================================================';
PRINT ' SQL Server index usage health';
PRINT ' Server        : ' + @@SERVERNAME;
PRINT ' Database      : ' + DB_NAME();
PRINT '================================================================';

/* ----------------------------------------------------------------------------
   1. Observation window
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 1. Observation window (counters cover this window only) ---';
SELECT  sqlserver_start_time,
        DATEDIFF(DAY, sqlserver_start_time, GETDATE()) AS days_since_startup,
        CASE
            WHEN DATEDIFF(DAY, sqlserver_start_time, GETDATE())
                     < @MinObservationDays
                THEN 'SHORT WINDOW: treat unused findings as provisional'
            ELSE 'OK'
        END AS window_status,
        (SELECT COUNT(*)
         FROM sys.indexes AS i
         JOIN sys.tables AS t
           ON t.object_id = i.object_id
         WHERE i.index_id > 0) AS indexes_in_database
FROM sys.dm_os_sys_info;

/* ----------------------------------------------------------------------------
   2. Missing index candidates, ranked by estimated improvement
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 2. Missing index candidates (consolidate before creating) ---';
PRINT 'Improvement is seeks and scans weighted by average cost and impact.';
SELECT TOP (@TopN)
        OBJECT_SCHEMA_NAME(d.object_id) AS schema_name,
        OBJECT_NAME(d.object_id)        AS table_name,
        CAST((s.user_seeks + s.user_scans)
             * s.avg_total_user_cost
             * (s.avg_user_impact / 100.0) AS decimal(18,2))
                                        AS estimated_improvement,
        s.user_seeks,
        s.user_scans,
        s.unique_compiles,
        CAST(s.avg_total_user_cost AS decimal(18,2)) AS avg_query_cost,
        CAST(s.avg_user_impact AS decimal(5,1))     AS avg_impact_pct,
        (SELECT MAX(v.wanted_at)
         FROM (VALUES (s.last_user_seek), (s.last_user_scan))
              AS v(wanted_at))          AS last_wanted,
        d.equality_columns,
        d.inequality_columns,
        d.included_columns
FROM sys.dm_db_missing_index_details AS d
JOIN sys.dm_db_missing_index_groups AS g
  ON g.index_handle = d.index_handle
JOIN sys.dm_db_missing_index_group_stats AS s
  ON s.group_handle = g.index_group_handle
WHERE d.database_id = DB_ID()
ORDER BY estimated_improvement DESC;

/* ----------------------------------------------------------------------------
   3. Unused nonclustered indexes
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 3. Unused nonclustered indexes (drop candidates, not verdicts) ---';
PRINT 'Primary key and unique indexes are excluded. Check the window first.';
WITH index_size AS
(
    SELECT  object_id,
            index_id,
            CAST(SUM(reserved_page_count) * 8.0 / 1024 AS decimal(18,1)) AS reserved_mb
    FROM sys.dm_db_partition_stats
    GROUP BY object_id, index_id
)
SELECT  OBJECT_SCHEMA_NAME(i.object_id) AS schema_name,
        OBJECT_NAME(i.object_id)        AS table_name,
        i.name                          AS index_name,
        COALESCE(sz.reserved_mb, 0)     AS reserved_mb,
        COALESCE(u.user_seeks, 0)       AS user_seeks,
        COALESCE(u.user_scans, 0)       AS user_scans,
        COALESCE(u.user_lookups, 0)     AS user_lookups,
        COALESCE(u.user_updates, 0)     AS user_updates,
        u.last_user_update,
        CASE WHEN i.has_filter = 1
             THEN 'filtered index: check the filter predicate use case'
             ELSE ''
        END                             AS note
FROM sys.indexes AS i
JOIN sys.tables AS t
  ON t.object_id = i.object_id
LEFT JOIN sys.dm_db_index_usage_stats AS u
  ON u.database_id = DB_ID()
 AND u.object_id   = i.object_id
 AND u.index_id    = i.index_id
LEFT JOIN index_size AS sz
  ON sz.object_id = i.object_id
 AND sz.index_id  = i.index_id
WHERE i.type = 2                        -- rowstore nonclustered only
  AND i.is_primary_key = 0
  AND i.is_unique = 0
  AND i.is_disabled = 0
  AND COALESCE(u.user_seeks, 0)
    + COALESCE(u.user_scans, 0)
    + COALESCE(u.user_lookups, 0) <= @MaxReadsUnused
ORDER BY COALESCE(u.user_updates, 0) DESC,
         COALESCE(sz.reserved_mb, 0) DESC;

/* ----------------------------------------------------------------------------
   4. Write-heavy nonclustered indexes
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 4. Write-heavy nonclustered indexes ---';
PRINT 'Many maintenance events, few reads to show for them.';
WITH index_size AS
(
    SELECT  object_id,
            index_id,
            CAST(SUM(reserved_page_count) * 8.0 / 1024 AS decimal(18,1)) AS reserved_mb
    FROM sys.dm_db_partition_stats
    GROUP BY object_id, index_id
)
SELECT  OBJECT_SCHEMA_NAME(i.object_id) AS schema_name,
        OBJECT_NAME(i.object_id)        AS table_name,
        i.name                          AS index_name,
        COALESCE(sz.reserved_mb, 0)     AS reserved_mb,
        u.user_seeks + u.user_scans + u.user_lookups AS user_reads,
        u.user_updates,
        CAST(1.0 * u.user_updates
             / NULLIF(u.user_seeks + u.user_scans + u.user_lookups, 0)
             AS decimal(18,1))          AS updates_per_read,
        (SELECT MAX(v.read_at)
         FROM (VALUES (u.last_user_seek), (u.last_user_scan),
                      (u.last_user_lookup)) AS v(read_at))
                                        AS last_read,
        u.last_user_update
FROM sys.indexes AS i
JOIN sys.tables AS t
  ON t.object_id = i.object_id
JOIN sys.dm_db_index_usage_stats AS u
  ON u.database_id = DB_ID()
 AND u.object_id   = i.object_id
 AND u.index_id    = i.index_id
LEFT JOIN index_size AS sz
  ON sz.object_id = i.object_id
 AND sz.index_id  = i.index_id
WHERE i.type = 2
  AND i.is_primary_key = 0
  AND i.is_unique = 0
  AND i.is_disabled = 0
  AND u.user_seeks + u.user_scans + u.user_lookups > @MaxReadsUnused
  AND u.user_updates >= @MinUpdates
  AND 1.0 * u.user_updates
      / NULLIF(u.user_seeks + u.user_scans + u.user_lookups, 0)
      >= @WriteHeavyRatio
ORDER BY updates_per_read DESC,
         u.user_updates DESC;

/* ----------------------------------------------------------------------------
   5. Disabled indexes
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 5. Disabled indexes ---';
PRINT 'A disabled clustered index makes its table inaccessible.';
SELECT  OBJECT_SCHEMA_NAME(i.object_id) AS schema_name,
        OBJECT_NAME(i.object_id)        AS table_name,
        i.name                          AS index_name,
        i.type_desc                     AS index_type,
        i.is_primary_key,
        i.is_unique,
        CASE
            WHEN i.type = 1
                THEN 'ATTENTION: table data is inaccessible until rebuilt or dropped'
            WHEN i.is_primary_key = 1 OR i.is_unique = 1
                THEN 'constraint index disabled: uniqueness is not enforced'
            ELSE 'rebuild to re-enable, or drop if the experiment is over'
        END                             AS note
FROM sys.indexes AS i
JOIN sys.tables AS t
  ON t.object_id = i.object_id
WHERE i.is_disabled = 1
ORDER BY i.type, schema_name, table_name, index_name;
