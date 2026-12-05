/* ============================================================================
   query_store_health.sql -- SQL Server Query Store health and top queries

   Purpose:
     Report whether Query Store is actually collecting in the current
     database, and what it has collected recently: desired versus actual
     state with the read-only reason decoded, storage use against the
     configured limit, capture settings, the queries using the most CPU
     in the lookback window, queries whose plans differ enough in average
     duration to be regression candidates, forced plans and force
     failures, aborted and exception executions, and the wait categories
     attached to the workload.

     Query Store fails quietly. It can sit in READ_ONLY after hitting its
     size limit while everyone assumes it is still recording, and the
     gap is only discovered during the incident it was meant to explain.
     Section 1 exists to catch that before it matters.

   Usage (sqlcmd, run in the target database):
     sqlcmd -S db.example.local -d <database> -E -i query_store_health.sql

   Thresholds (DECLARE variables below):
     @LookbackHours      Runtime and wait window. Default 24.
     @TopN               Rows in each top list. Default 10.
     @MinExecutions      Minimum executions before a plan is compared
                         in the regression section. Default 10.
     @RegressionFactor   Worst plan average duration divided by best
                         plan average duration at or above this value
                         is listed. Default 2.0.
     @StorageWarnPct     Flag Query Store storage at or above this
                         percent of its limit. Default 80.

   Compatibility:
     SQL Server 2017 or later. The wait statistics view and the
     wait_stats_capture_mode columns arrived in 2017, so this script
     does not run on 2016. Reviewed against the documented Query Store
     catalog views (sys.database_query_store_options,
     sys.query_store_query, sys.query_store_query_text,
     sys.query_store_plan, sys.query_store_runtime_stats,
     sys.query_store_runtime_stats_interval,
     sys.query_store_wait_stats). Not executed against a live SQL
     Server instance during development; see the README testing status.

   Requires:
     VIEW DATABASE STATE in the database (VIEW DATABASE PERFORMANCE
     STATE is enough on SQL Server 2022 and later). Query Store is per
     database, so run this in each database that matters; there is no
     instance-wide Query Store to query from master.

   Notes:
     - Runtime statistics are aggregated per interval (60 minutes by
       default), and interval times are UTC. The window filter keeps
       intervals that end after the cutoff, so an interval straddling
       the cutoff is counted whole. Treat the window as approximate to
       within one interval.
     - Averages across intervals are weighted by execution count.
       Averaging the per-interval averages would let a quiet interval
       with two executions outweigh a busy hour.
     - Duration and CPU in sys.query_store_runtime_stats are stored in
       microseconds and are reported here in milliseconds. Logical
       reads are 8-KB pages.
     - Only regular executions (execution_type 0) feed the top query
       and regression sections. Aborted and exception executions get
       their own section, because a query that mostly times out should
       not look fast.
     - Query text is truncated to 500 characters for readability. Use
       query_id against sys.query_store_query_text for the full text.
       Query text can contain literal values from the application, so
       treat captured output as application data, not as safe to share.
     - This script never forces or unforces a plan. Plan forcing is a
       change decision with its own review; see docs/query-store.md.

   Safety:
     Read-only.
   ============================================================================ */

SET NOCOUNT ON;

DECLARE @LookbackHours   int   = 24;
DECLARE @TopN            int   = 10;
DECLARE @MinExecutions   int   = 10;
DECLARE @RegressionFactor float = 2.0;
DECLARE @StorageWarnPct  int   = 80;
DECLARE @CutoffUtc       datetimeoffset =
    DATEADD(HOUR, -@LookbackHours, CAST(SYSUTCDATETIME() AS datetimeoffset));

PRINT '================================================================';
PRINT ' SQL Server Query Store health';
PRINT ' Server        : ' + @@SERVERNAME;
PRINT ' Database      : ' + DB_NAME();
PRINT ' Lookback hours: ' + CAST(@LookbackHours AS nvarchar(10));
PRINT '================================================================';

/* ----------------------------------------------------------------------------
   1. State, storage, and capture settings
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 1. State, storage, and capture settings ---';
SELECT  desired_state_desc,
        actual_state_desc,
        CASE
            WHEN actual_state_desc = 'ERROR'
                THEN 'ATTENTION: Query Store is in the ERROR state'
            WHEN actual_state_desc <> desired_state_desc
                THEN 'ATTENTION: actual state differs from desired state'
            WHEN actual_state_desc = 'OFF'
                THEN 'OFF: nothing is being collected'
            ELSE 'OK'
        END AS state_status,
        readonly_reason,
        CASE
            WHEN readonly_reason = 0 THEN 'none'
            ELSE
                CASE WHEN readonly_reason & 1 <> 0
                     THEN 'database is read-only; ' ELSE '' END
              + CASE WHEN readonly_reason & 2 <> 0
                     THEN 'database is single-user; ' ELSE '' END
              + CASE WHEN readonly_reason & 4 <> 0
                     THEN 'database is in emergency mode; ' ELSE '' END
              + CASE WHEN readonly_reason & 8 <> 0
                     THEN 'database is a secondary replica; ' ELSE '' END
              + CASE WHEN readonly_reason & 65536 <> 0
                     THEN 'Query Store size limit reached; ' ELSE '' END
              + CASE WHEN readonly_reason & 131072 <> 0
                     THEN 'statement count memory limit reached; ' ELSE '' END
              + CASE WHEN readonly_reason & 262144 <> 0
                     THEN 'in-memory items waiting to persist hit the limit; '
                     ELSE '' END
              + CASE WHEN readonly_reason & 524288 <> 0
                     THEN 'database disk size limit reached; ' ELSE '' END
        END AS readonly_reason_decoded,
        current_storage_size_mb,
        max_storage_size_mb,
        CASE WHEN max_storage_size_mb > 0
             THEN CAST(100.0 * current_storage_size_mb
                       / max_storage_size_mb AS decimal(5,1))
        END AS storage_used_pct,
        CASE
            WHEN max_storage_size_mb > 0
             AND 100.0 * current_storage_size_mb / max_storage_size_mb
                 >= @StorageWarnPct
                THEN 'WARNING: storage near the configured limit'
            ELSE 'OK'
        END AS storage_status,
        query_capture_mode_desc,
        wait_stats_capture_mode_desc,
        interval_length_minutes,
        stale_query_threshold_days,
        size_based_cleanup_mode_desc,
        max_plans_per_query,
        flush_interval_seconds
FROM sys.database_query_store_options;

/* ----------------------------------------------------------------------------
   2. What has been captured
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 2. Captured volume ---';
SELECT  (SELECT COUNT(*) FROM sys.query_store_query)      AS captured_queries,
        (SELECT COUNT(*) FROM sys.query_store_plan)       AS captured_plans,
        (SELECT COUNT(*) FROM sys.query_store_query_text) AS captured_query_texts,
        (SELECT COUNT(*) FROM sys.query_store_query
          WHERE is_internal_query = 1)                    AS internal_queries,
        (SELECT MAX(last_execution_time)
           FROM sys.query_store_query)                    AS last_execution_utc;

/* ----------------------------------------------------------------------------
   3. Top queries by total CPU in the window
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 3. Top queries by total CPU in the window ---';
WITH per_query AS
(
    SELECT  p.query_id,
            SUM(rs.count_executions) AS executions,
            COUNT(DISTINCT p.plan_id) AS plans_used,
            SUM(rs.avg_cpu_time * rs.count_executions) / 1000.0
                AS total_cpu_ms,
            SUM(rs.avg_duration * rs.count_executions)
                / NULLIF(SUM(rs.count_executions), 0) / 1000.0
                AS avg_duration_ms,
            SUM(rs.avg_logical_io_reads * rs.count_executions)
                / NULLIF(SUM(rs.count_executions), 0)
                AS avg_logical_reads,
            MAX(rs.last_execution_time) AS last_execution_utc
    FROM sys.query_store_runtime_stats AS rs
    JOIN sys.query_store_plan AS p
      ON p.plan_id = rs.plan_id
    JOIN sys.query_store_runtime_stats_interval AS rsi
      ON rsi.runtime_stats_interval_id = rs.runtime_stats_interval_id
    WHERE rs.execution_type = 0
      AND rsi.end_time > @CutoffUtc
    GROUP BY p.query_id
)
SELECT TOP (@TopN)
        pq.query_id,
        CASE WHEN q.object_id = 0 THEN '(ad hoc)'
             ELSE COALESCE(OBJECT_SCHEMA_NAME(q.object_id) + '.'
                           + OBJECT_NAME(q.object_id),
                           '(object no longer exists)')
        END AS object_name,
        pq.executions,
        pq.plans_used,
        CAST(pq.total_cpu_ms AS decimal(18,1))    AS total_cpu_ms,
        CAST(pq.avg_duration_ms AS decimal(18,2)) AS avg_duration_ms,
        CAST(pq.avg_logical_reads AS decimal(18,1)) AS avg_logical_reads,
        pq.last_execution_utc,
        LEFT(qt.query_sql_text, 500) AS query_text_truncated
FROM per_query AS pq
JOIN sys.query_store_query AS q
  ON q.query_id = pq.query_id
JOIN sys.query_store_query_text AS qt
  ON qt.query_text_id = q.query_text_id
ORDER BY pq.total_cpu_ms DESC;

/* ----------------------------------------------------------------------------
   4. Plan regression candidates
      Same query, more than one plan in the window, and the slowest plan
      averages at least @RegressionFactor times the fastest plan. This is
      a candidate list, not a verdict: parameter-sensitive queries can
      legitimately need different plans for different inputs.
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 4. Plan regression candidates ---';
WITH per_plan AS
(
    SELECT  p.query_id,
            p.plan_id,
            SUM(rs.count_executions) AS executions,
            SUM(rs.avg_duration * rs.count_executions)
                / NULLIF(SUM(rs.count_executions), 0) / 1000.0
                AS avg_duration_ms,
            MAX(rs.last_execution_time) AS last_execution_utc
    FROM sys.query_store_runtime_stats AS rs
    JOIN sys.query_store_plan AS p
      ON p.plan_id = rs.plan_id
    JOIN sys.query_store_runtime_stats_interval AS rsi
      ON rsi.runtime_stats_interval_id = rs.runtime_stats_interval_id
    WHERE rs.execution_type = 0
      AND rsi.end_time > @CutoffUtc
    GROUP BY p.query_id, p.plan_id
    HAVING SUM(rs.count_executions) >= @MinExecutions
),
per_query AS
(
    SELECT  query_id,
            COUNT(*) AS plans_compared,
            MIN(avg_duration_ms) AS best_plan_avg_ms,
            MAX(avg_duration_ms) AS worst_plan_avg_ms
    FROM per_plan
    GROUP BY query_id
    HAVING COUNT(*) >= 2
       AND MIN(avg_duration_ms) > 0
       AND MAX(avg_duration_ms) / MIN(avg_duration_ms) >= @RegressionFactor
)
SELECT TOP (@TopN)
        pq.query_id,
        CASE WHEN q.object_id = 0 THEN '(ad hoc)'
             ELSE COALESCE(OBJECT_SCHEMA_NAME(q.object_id) + '.'
                           + OBJECT_NAME(q.object_id),
                           '(object no longer exists)')
        END AS object_name,
        pq.plans_compared,
        CAST(pq.best_plan_avg_ms AS decimal(18,2))  AS best_plan_avg_ms,
        CAST(pq.worst_plan_avg_ms AS decimal(18,2)) AS worst_plan_avg_ms,
        CAST(pq.worst_plan_avg_ms / pq.best_plan_avg_ms AS decimal(10,2))
            AS worst_to_best_ratio,
        LEFT(qt.query_sql_text, 500) AS query_text_truncated
FROM per_query AS pq
JOIN sys.query_store_query AS q
  ON q.query_id = pq.query_id
JOIN sys.query_store_query_text AS qt
  ON qt.query_text_id = q.query_text_id
ORDER BY pq.worst_plan_avg_ms / pq.best_plan_avg_ms DESC;

/* ----------------------------------------------------------------------------
   5. Forced plans and force failures
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 5. Forced plans and force failures ---';
SELECT  p.query_id,
        p.plan_id,
        CASE WHEN q.object_id = 0 THEN '(ad hoc)'
             ELSE COALESCE(OBJECT_SCHEMA_NAME(q.object_id) + '.'
                           + OBJECT_NAME(q.object_id),
                           '(object no longer exists)')
        END AS object_name,
        p.force_failure_count,
        p.last_force_failure_reason_desc,
        CASE WHEN p.force_failure_count > 0
             THEN 'ATTENTION: forcing has failed; the forced plan may not be in use'
             ELSE 'OK'
        END AS force_status,
        LEFT(qt.query_sql_text, 500) AS query_text_truncated
FROM sys.query_store_plan AS p
JOIN sys.query_store_query AS q
  ON q.query_id = p.query_id
JOIN sys.query_store_query_text AS qt
  ON qt.query_text_id = q.query_text_id
WHERE p.is_forced_plan = 1
ORDER BY p.force_failure_count DESC, p.query_id;

/* ----------------------------------------------------------------------------
   6. Aborted and exception executions in the window
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 6. Aborted and exception executions in the window ---';
WITH per_query AS
(
    SELECT  p.query_id,
            rs.execution_type_desc,
            SUM(rs.count_executions) AS executions,
            MAX(rs.last_execution_time) AS last_execution_utc
    FROM sys.query_store_runtime_stats AS rs
    JOIN sys.query_store_plan AS p
      ON p.plan_id = rs.plan_id
    JOIN sys.query_store_runtime_stats_interval AS rsi
      ON rsi.runtime_stats_interval_id = rs.runtime_stats_interval_id
    WHERE rs.execution_type <> 0
      AND rsi.end_time > @CutoffUtc
    GROUP BY p.query_id, rs.execution_type_desc
)
SELECT TOP (@TopN)
        pq.query_id,
        CASE WHEN q.object_id = 0 THEN '(ad hoc)'
             ELSE COALESCE(OBJECT_SCHEMA_NAME(q.object_id) + '.'
                           + OBJECT_NAME(q.object_id),
                           '(object no longer exists)')
        END AS object_name,
        pq.execution_type_desc,
        pq.executions,
        pq.last_execution_utc,
        LEFT(qt.query_sql_text, 500) AS query_text_truncated
FROM per_query AS pq
JOIN sys.query_store_query AS q
  ON q.query_id = pq.query_id
JOIN sys.query_store_query_text AS qt
  ON qt.query_text_id = q.query_text_id
ORDER BY pq.executions DESC;

/* ----------------------------------------------------------------------------
   7. Wait categories in the window
      Categories, not individual wait types: Query Store groups waits so
      the follow-up is per category. Pair this with wait_statistics.sql
      for the instance-wide wait types behind a category.
   ---------------------------------------------------------------------------- */
PRINT '';
PRINT '--- 7. Wait categories in the window ---';
WITH per_category AS
(
    SELECT  ws.wait_category_desc,
            SUM(ws.total_query_wait_time_ms) AS total_wait_ms
    FROM sys.query_store_wait_stats AS ws
    JOIN sys.query_store_runtime_stats_interval AS rsi
      ON rsi.runtime_stats_interval_id = ws.runtime_stats_interval_id
    WHERE ws.execution_type = 0
      AND rsi.end_time > @CutoffUtc
    GROUP BY ws.wait_category_desc
)
SELECT  wait_category_desc,
        total_wait_ms,
        CAST(100.0 * total_wait_ms
             / NULLIF(SUM(total_wait_ms) OVER (), 0) AS decimal(5,1))
            AS share_of_wait_pct
FROM per_category
ORDER BY total_wait_ms DESC;

PRINT '';
PRINT 'Done. Read-only; nothing was changed.';
