# SQL Server Query Store health

`tsql/query_store_health.sql` answers two questions in one run: is Query
Store actually collecting in this database, and what has it collected
recently. Query Store is the per-database flight recorder for query
text, plans, and runtime statistics, and its most common failure is
quiet: it fills its size limit, switches itself to read-only, and stops
recording while everyone assumes the history is still there. The gap
surfaces during the incident the history was meant to explain.

Run it in each database that matters. Query Store is per database, so
there is no instance-wide view to query from master. It needs VIEW
DATABASE STATE in the database, or VIEW DATABASE PERFORMANCE STATE on
SQL Server 2022 and later, and SQL Server 2017 or later because the
wait statistics section uses views that arrived in 2017. The script is
read-only; it never forces or unforces a plan.

## What each section means

### 1. State, storage, and capture settings

Desired state is what someone configured. Actual state is what Query
Store is doing. When they differ, something changed the mode without
asking, and `readonly_reason_decoded` says why: the size limit
(65536) is the usual one, followed by the database being read-only or
a secondary replica. An ERROR actual state means internal errors;
Microsoft documents `sp_query_store_consistency_check` as the recovery
step on 2017 and later, with clearing Query Store as the fallback.
Clearing deletes the history, so it is a decision, not a reflex.

Storage is reported against the configured maximum, with a warning at
80 percent by default. The default maximum was 100 MB before SQL
Server 2019 and 1000 MB from 2019, which is small for a busy database
capturing everything. Size-based cleanup set to AUTO starts removing
the oldest, cheapest queries at 90 percent of the limit, so a store
that hovers near full is quietly discarding the history you may want
for a regression that started last week.

Capture mode decides what gets recorded. ALL records every query,
which on a workload with unparameterized ad hoc SQL means a flood of
one-off texts and plans. AUTO records queries based on execution count
and resource use, and is the sane default for most production
databases. NONE stops capturing new queries while still collecting
statistics for known ones; it has legitimate uses during a storage
emergency and no place as a permanent setting nobody remembers
choosing. Wait stats capture should be on; without it, section 7 is
empty and per-query wait analysis is unavailable.

### 2. Captured volume

Counts of captured queries, plans, and query texts, plus the most
recent execution time Query Store knows about. A last execution time
well behind the current time, on a database that is plainly busy,
means collection stopped even if section 1 looks calm. A query count
growing far faster than the plan count, or the reverse, is worth a
look at capture mode and parameterization.

### 3. Top queries by total CPU in the window

The workload's CPU bill, by query, over the lookback window (24 hours
by default). Total CPU ranks what to tune first; average duration and
average logical reads say whether a query is expensive per execution
or simply executed constantly. Averages are weighted by execution
count across the aggregation intervals, because averaging the
per-interval averages would let a quiet interval outweigh a busy hour.

Only regular executions count here. A query that mostly times out
would otherwise look fast, so aborted and exception executions are
reported separately in section 6.

### 4. Plan regression candidates

Queries that used more than one plan in the window, where the slowest
plan's average duration is at least twice the fastest plan's (the
factor and the minimum execution count are DECLARE variables). This is
the plan-change regression shape: same query, new plan, worse
duration.

It is a candidate list, not a verdict. Parameter-sensitive queries can
legitimately need different plans for different inputs, and a plan
that is slower on average may be the right plan for the large input it
was compiled for. Before acting, compare the plans, check when the
slow plan first appeared, and look at what changed around then:
statistics updates, index changes, a deployment, a compatibility level
change. Forcing the old plan is a bridge while the cause is fixed, not
the fix.

### 5. Forced plans and force failures

Every plan currently marked forced, with its force failure count. A
forced plan with failures may not be the plan actually running:
forcing works by recompiling toward the forced plan, and when that
fails the optimizer falls back and records the reason here. A forced
plan nobody remembers forcing is also a finding. Forcing is done with
`sys.sp_query_store_force_plan` and undone with
`sys.sp_query_store_unforce_plan`; both are changes to production
behavior and belong in a change record with a review date, because a
plan forced for last year's data distribution can be the wrong plan
after the data grows.

### 6. Aborted and exception executions in the window

Queries whose executions were aborted by the client or ended in an
exception, ranked by count. Client aborts at volume usually mean
timeouts in the application. Exceptions mean errors reaching users.
Either way, these executions are excluded from the averages in
sections 3 and 4, so a query can look healthy there and be failing
here.

### 7. Wait categories in the window

Wait time grouped by Query Store wait category: CPU, Lock, Buffer IO,
Parallelism, and the rest. Categories point at the kind of follow-up,
not the exact wait type. Pair a dominant category with
`tsql/wait_statistics.sql` for the instance-wide wait types behind it,
and with `tsql/blocking_and_deadlocks.sql` when Lock dominates.

## Turning Query Store on, and sizing it

On SQL Server 2022 and later, Query Store is on by default for new
databases. On older versions, and for databases restored or upgraded
from them, it may be off. Enabling it is a database change:

```sql
ALTER DATABASE <database>
SET QUERY_STORE = ON
(
    OPERATION_MODE = READ_WRITE,
    QUERY_CAPTURE_MODE = AUTO,
    WAIT_STATS_CAPTURE_MODE = ON,
    MAX_STORAGE_SIZE_MB = 1024,
    INTERVAL_LENGTH_MINUTES = 60,
    STALE_QUERY_THRESHOLD_DAYS = 30,
    SIZE_BASED_CLEANUP_MODE = AUTO
);
```

Treat the size as a starting point to watch, not a standard. Check
section 1 weekly after enabling: if storage climbs toward the limit
inside the retention window, raise the limit or shorten retention
before cleanup starts discarding history. On RDS SQL Server, Query
Store is available and the same catalog views work; the database
change above is made the same way, subject to the master user's
permissions.

## Scheduling the check

Schedule the script as a SQL Server Agent job step per database, or
loop over databases in a wrapper, with output to a file. Daily is
enough for state and storage; the point is to learn about a read-only
store from the report rather than from an incident. Keep the captured
output somewhere access-controlled: query text can contain literal
values from the application.

## Troubleshooting

| Symptom | Likely cause | First check |
|---|---|---|
| Actual READ_ONLY, desired READ_WRITE, reason 65536 | Size limit reached | Raise MAX_STORAGE_SIZE_MB or shorten retention, then set OPERATION_MODE = READ_WRITE |
| Actual OFF on a busy database | Never enabled, or disabled and forgotten | Section 1 desired state; enable with the settings above |
| Sections 3 to 7 empty, state READ_WRITE | Capture mode NONE, or a quiet database, or a window shorter than the interval | Capture mode in section 1; widen @LookbackHours |
| Section 7 empty, other sections populated | Wait stats capture off | WAIT_STATS_CAPTURE_MODE in section 1 |
| Forced plan listed with force failures | Schema or index change made the forced plan unusable | last_force_failure_reason_desc; unforce or force a current plan |
| Regression candidate with two good plans | Parameter sensitivity, not regression | Compare plans and inputs before forcing anything |
| Storage warning every run | Limit too small for capture mode and retention | AUTO capture, larger limit, or shorter stale threshold |

## Testing status

The script was syntax and logic reviewed against the documented Query
Store catalog views, and its statements were checked with a T-SQL
parser. It was not executed against a live SQL Server instance during
development, because no SQL Server engine is available in the
development environment. Run it first against a database where you
know the workload and confirm the output agrees.
