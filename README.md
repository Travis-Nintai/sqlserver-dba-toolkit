# SQL Server DBA Toolkit

Operational T-SQL for Microsoft SQL Server administration: instance health
checks, backup verification and restore readiness from backup history,
log shipping
monitoring, blocking and deadlock diagnosis, wait statistics, index and
statistics maintenance guidance, index usage health (missing,
unused, and write-heavy indexes), TempDB health, SQL Server Agent job
health, database file and capacity checks, login, user, and role
security review, Query Store health with top queries and plan
regression candidates, Always On availability group monitoring concepts,
and AWS hosting guidance (RDS versus EC2) with an inventory script
to feed that decision.
These are the checks a DBA runs
on a schedule and during an incident, written to be scheduled in SQL
Server Agent or run by hand with the same result either way.

## Who it is for

DBAs who administer SQL Server and want dependable administrative queries
with documented thresholds and no surprises. The log shipping scripts come
from hands-on log shipping administration: primary and secondary monitoring,
backup/copy/restore job health, and latency reporting against the msdb log
shipping tables.

## Layout

```
sqlserver-dba-toolkit/
├── tsql/   -- T-SQL administrative scripts (health, backups, log shipping,
│               blocking/deadlocks, waits, indexes, TempDB, Agent jobs,
│               file and capacity checks, security review, Query Store,
│               restore readiness)
└── docs/   -- script conventions, runbooks, and maintenance guidance
```

## Scripts

| Script | What it does |
|---|---|
| `tsql/db_health_check.sql` | Instance overview: version and uptime, database state and recovery model, file space usage, recent backup presence per database, long-running requests, blocking chains |
| `tsql/backup_verification.sql` | Backup currency per database from msdb backup history: last full, differential, and log backup, with age flags against configurable thresholds |
| `tsql/restore_readiness.sql` | Whether a usable restore sequence exists: recovery model posture, latest full backup and the differential based on it, log chain continuity by LSN with gap detail, damaged or checksum-free backups in the chain, and the ordered restore sequence for one database |
| `tsql/log_shipping_status.sql` | Log shipping health: primary and secondary status from the msdb log shipping monitor tables, last backup/copy/restore file and times, latency in minutes |
| `tsql/blocking_and_deadlocks.sql` | Blocking chains with head blockers, sessions holding open transactions without active requests, and recent deadlock graphs from the system_health session |
| `tsql/wait_statistics.sql` | Top wait types since startup with signal/resource split, plus sessions waiting right now; idle waits excluded |
| `tsql/index_maintenance_candidates.sql` | Fragmented index candidates with reorganize/rebuild guidance, and stale statistics with high modification counts (reports only) |
| `tsql/index_usage_health.sql` | Index usage health in one database: observation window since startup, missing index candidates ranked by estimated improvement, unused and write-heavy nonclustered indexes with size and update cost, and disabled indexes (reports only, generates no CREATE or DROP statements) |
| `tsql/tempdb_health.sql` | TempDB file layout, space usage by category, top consumers, version store transactions, and current PAGELATCH contention on TempDB pages |
| `tsql/agent_job_health.sql` | SQL Server Agent job health: recent failures, jobs with no successful run in the threshold window, currently running and long-running jobs, jobs with no schedule, disabled jobs, unresolvable owners, and jobs with no failure notification |
| `tsql/database_files_capacity.sql` | Database file and capacity check: per-database size and free space inside the files, file inventory with growth settings, volume free space, autogrowth audit, and virtual log file counts |
| `tsql/security_review.sql` | Login, user, and role security review: server login inventory, server role membership, server-scope permissions, SQL login password policy, orphaned users, privileged database roles, dangerous database grants, and guest and public access |
| `tsql/query_store_health.sql` | Query Store health per database: desired versus actual state with the read-only reason decoded, storage against the limit, capture settings, top queries by total CPU, plan regression candidates, forced plans and force failures, aborted and exception executions, and wait categories |
| `tsql/hosting_inventory.sql` | Read-only inventory for an AWS hosting decision: edition and version, database recovery models and flags, Agent job step types, linked servers, log shipping and availability group configuration, snapshots, CLR and xp_cmdshell settings |

## Docs

| Doc | What it covers |
|---|---|
| `docs/script-conventions.md` | Conventions every script follows |
| `docs/log-shipping-runbook.md` | Log shipping troubleshooting runbook |
| `docs/backup-restore-recovery.md` | Recovery models, how the backup chain links by LSN, reading the restore readiness check, the restore sequence with tail-log backup and point-in-time restore, restore testing discipline, and a troubleshooting table |
| `docs/index-maintenance.md` | Reorganize vs rebuild, statistics strategy, and how to schedule maintenance |
| `docs/index-usage-health.md` | How to read the index usage check: the observation window trap, consolidating missing index suggestions instead of creating them as generated, foreign key and business cycle checks before dropping an unused index, and what a disabled clustered or unique index actually breaks |
| `docs/always-on-availability-groups.md` | Availability group monitoring: replica state, sync queues and lag, failover readiness, what to alert on |
| `docs/agent-job-health.md` | How to read the Agent job health check: what each section means, history retention, scheduling the check, and a troubleshooting table |
| `docs/database-files-capacity.md` | How to read the file and capacity check: free space inside files versus free space on disk, autogrowth guidance, VLF counts, scheduling, and a troubleshooting table |
| `docs/security-review.md` | How to read the security review: what each section means, how to fix what it finds, scheduling, and a troubleshooting table |
| `docs/query-store.md` | How to read the Query Store check: silent read-only failure, capture modes and sizing, regression candidates versus parameter sensitivity, plan forcing discipline, scheduling, and a troubleshooting table |
| `docs/aws-hosted-sql-server.md` | RDS versus EC2 decision guide: what RDS removes or limits, backup and recovery behavior, Multi-AZ versus availability groups, migration paths, sizing and cost notes, decision checklist |

Health check with defaults:

```
sqlcmd -S db.example.local -E -i tsql\db_health_check.sql
```

Backup verification with defaults (flags databases with no full backup in
24 hours, no differential in 48, no log backup in 1 hour). Thresholds are
DECLARE variables at the top of the script; edit them there:

```
sqlcmd -S db.example.local -E -i tsql\backup_verification.sql
```

Restore readiness (recovery posture, restore base, log chain gaps, and
the ordered restore sequence when `@DatabaseName` is set in the script;
thresholds are DECLARE variables at the top, and
`docs/backup-restore-recovery.md` explains each section):

```
sqlcmd -S db.example.local -E -i tsql\restore_readiness.sql
```

Log shipping status:

```
sqlcmd -S db.example.local -E -i tsql\log_shipping_status.sql
```

Run the log shipping script on the monitor server if you have one, or on
the primary or secondary: the monitor tables live wherever log shipping was
configured to record them, and each script header says what it reads.

Blocking and deadlock report:

```
sqlcmd -S db.example.local -E -i tsql\blocking_and_deadlocks.sql
```

Wait statistics (cumulative since startup plus currently waiting sessions):

```
sqlcmd -S db.example.local -E -i tsql\wait_statistics.sql
```

Index and statistics maintenance candidates (run in the target database;
reports only, changes nothing):

```
sqlcmd -S db.example.local -d <database> -E -i tsql\index_maintenance_candidates.sql
```

Index usage health (run in the target database; missing, unused, and
write-heavy indexes plus disabled indexes, with the observation window
printed first because every counter resets at startup; thresholds are
DECLARE variables at the top of the script, and
`docs/index-usage-health.md` explains each section):

```
sqlcmd -S db.example.local -d <database> -E -i tsql\index_usage_health.sql
```

TempDB health:

```
sqlcmd -S db.example.local -E -i tsql\tempdb_health.sql
```

Agent job health (recent failures, jobs with no success in 7 days, running
and long-running jobs, unscheduled and disabled jobs, unresolvable owners,
jobs with no failure notification; thresholds are DECLARE variables at the
top of the script, and `docs/agent-job-health.md` explains each section):

```
sqlcmd -S db.example.local -E -i tsql\agent_job_health.sql
```

Database file and capacity check (per-database size and free space inside
the files, file inventory with growth settings, volume free space,
autogrowth audit, and virtual log file counts; thresholds are DECLARE
variables at the top of the script, and
`docs/database-files-capacity.md` explains each section):

```
sqlcmd -S db.example.local -E -i tsql\database_files_capacity.sql
```

Security review (login, user, and role findings across the instance;
thresholds are DECLARE variables at the top of the script, and
`docs/security-review.md` explains each section and how to fix what
it finds):

```
sqlcmd -S db.example.local -E -i tsql\security_review.sql
```

Query Store health (run in the target database; state and storage,
top queries by CPU, plan regression candidates, forced plans, aborted
executions, and wait categories; thresholds are DECLARE variables at
the top of the script, and `docs/query-store.md` explains each section):

```
sqlcmd -S db.example.local -d <database> -E -i tsql\query_store_health.sql
```

AWS hosting inventory (run on the current instance before migration
planning; read the output alongside `docs/aws-hosted-sql-server.md`):

```
sqlcmd -S db.example.local -E -i tsql\hosting_inventory.sql
```

## Assumptions

- SQL Server 2016 or later, except the Query Store check, which needs
  2017 or later for the wait statistics views. The scripts use DMVs
  and catalog views available since then (`sys.dm_exec_requests`, `sys.dm_os_sys_info`,
  `msdb.dbo.backupset`, the `msdb.dbo.log_shipping_monitor_*` tables).
- Run as a login that can read the DMVs (`VIEW SERVER STATE`) and msdb
  backup and log shipping history. A sysadmin works; a dedicated monitoring
  login with those grants is the better production answer.
- Log shipping monitoring assumes log shipping was configured through the
  standard SQL Server tooling, which is what populates the monitor tables.
- Server and database names in examples are fictional.

## Testing status

These scripts were syntax and logic reviewed against the documented SQL
Server catalog and DMV schemas. They were not executed against a live SQL
Server instance during development, because no SQL Server engine is
available in the development environment. Headers in each script say the
same thing. Treat first use on a real instance the way you would any new
administrative script: run it, read the output against what you know about
the instance, and confirm it agrees.

## Safety notes

- Everything here is read-only. The scripts query DMVs, catalog views, and
  msdb history tables; they change nothing.
- Backup and log shipping findings are prompts to investigate, not
  instructions to act. A database with no log backups may be in SIMPLE
  recovery by design; the script flags the absence, the DBA judges it.
- Never commit credentials, server names, or environment-specific details
  alongside these scripts.

## What this demonstrates

SQL Server operations as practiced: backup verification from msdb history
rather than job success alone (a backup job can succeed and still write
nothing useful), restore readiness checked as a chain rather than a
recent file (the differential must be based on the full backup that is
actually kept, and the log backups must link by LSN with no gap, or
recovery stops at the break no matter how recent the later backups
look), log shipping monitored from the monitor tables with
latency in minutes so a drifting secondary is visible before it matters,
index usage judged against the observation window that produced the
counters, so an index serving a month-end job is not dropped for
looking unused since Tuesday's restart, and missing index suggestions
consolidated into a design instead of created as generated, blocking
diagnosed as chains with the head blocker identified rather
than as isolated blocked sessions, waits reported with the signal and
resource split so CPU pressure and resource pressure are not confused,
and instance health checks that separate configuration facts from current
activity. Agent job health is checked from the msdb job tables rather
than from job success alone, because a job can be enabled and scheduled
and still never succeed, and a job with no failure notification can be
broken for a week before anyone notices. Capacity is checked the same
way: free space inside the files and free space on the disk are reported
as separate facts, because each one fails differently, and the VLF count
is reported next to the autogrowth settings that produced it, so a slow
recovery traces back to the growth history that caused it. Security is
reviewed the same way: logins are checked as principals with roles and
grants rather than as a user list, orphaned users are found by comparing
database user SIDs against server logins, and dangerous grants are
reported with the grant option called out, because a permission that can
be passed on spreads further than the person it was given to. Query
Store is checked for silent failure first (actual versus desired
state, storage against its limit) before its data is trusted, and
plan regressions are reported as candidates with the
parameter-sensitivity caveat attached, because forcing a plan on a
candidate list alone trades one incident for another. The AWS
hosting material applies the same discipline to a platform decision:
inventory the blockers first (log shipping, CLR, Agent step types, recovery models), then choose RDS or
EC2 on evidence rather than on the assumption that a managed instance runs
everything an on-premises instance runs.

## Background

Independent portfolio project. Scripts were written from standard SQL
Server administration practice, not taken from any production system or
employer environment.
