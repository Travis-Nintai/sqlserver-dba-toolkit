# SQL Server backup, restore, and recovery models

`tsql/backup_verification.sql` checks that backups are recent.
`tsql/restore_readiness.sql` checks the thing recency does not prove:
that the backups on record form a sequence that can actually be
restored, and how far that sequence reaches. This guide explains the
recovery model decisions behind both scripts, how to read the readiness
output, and the restore sequence itself, including the tail-log backup
and point-in-time restore.

The short version: a restore is a chain, not a file. It starts from a
full backup, optionally applies the newest differential based on that
full, then applies every transaction log backup after it in LSN order
with none missing. Anything that breaks a link (a differential based on
a full nobody kept, a missing log backup, a trip through SIMPLE
recovery) caps recovery at the break, no matter how recent the later
backups look.

## Recovery models decide what is possible

The recovery model is a recovery decision made in advance, not a
performance setting.

SIMPLE recovery truncates the log automatically at checkpoint and takes
no log backups. Recovery reaches the end of the last full or
differential backup and no further. That is the right answer for data
that can be rebuilt from another source, and the wrong answer for
anything where losing everything since the last full backup is a
business problem. A database in SIMPLE showing no log backups in the
readiness output is information, not an alarm, as long as somebody chose
it on purpose.

FULL recovery keeps every log record until a log backup truncates the
inactive part. With an unbroken chain of log backups, recovery can stop
at a chosen point in time, which is what makes "restore to just before
the bad update" possible. The cost is operational: log backups must
actually run, on a schedule matched to how much data loss is tolerable.
A FULL recovery database with no log backup job does not stay small and
safe; its log grows until the disk fills, and `log_reuse_wait_desc`
shows `LOG_BACKUP`. Section 1 of the readiness script flags exactly
that state.

BULK_LOGGED recovery is FULL with minimally logged bulk operations. Log
backups still work and the chain still holds, but a point-in-time
restore cannot stop inside a log backup that contains bulk-logged
operations; that backup must be restored to its end. Section 3 counts
bulk-logged log backups in the current chain so the limitation is
visible before someone promises a precise recovery point. The usual
pattern is to stay in FULL and switch to BULK_LOGGED only for a planned
bulk load, understanding that the switch itself is a recovery decision.

Switching models has chain consequences. Moving FULL to SIMPLE breaks
the log chain. Moving back to FULL does not resume it: a new chain
starts with the next full backup, and log backups before that full do
not connect to anything after it. The first log backup of a new chain
carries `begins_log_chain = 1` in msdb, and section 3 counts those
restarts inside the current chain, where more than the expected start
means a break already happened.

## How the chain links

Backups link by log sequence number (LSN), not by filename or clock.

A differential backup belongs to one specific full backup: its
`differential_base_lsn` equals that full backup `checkpoint_lsn`. Only
an ordinary full backup becomes the new differential base. A copy-only
full backup does not move the base, which is why ad hoc full backups
taken for a refresh or a support case should be copy-only; an ordinary
one silently re-bases every later differential onto a file that may be
deleted next week. Section 2 reports the case where the newest
differential is based on a different full than the latest one on
record, because restoring that differential against the wrong full is
not possible and the mismatch usually means an unplanned full backup
happened somewhere.

Each log backup covers a range of LSNs, from `first_lsn` up to but not
including `last_lsn`. The next log backup must start at or before the
point already covered and reach beyond it. A `first_lsn` above the
previous `last_lsn` is a gap, and restore stops at the gap: later log
backups cannot be applied across missing records. Section 3 walks the
chain in LSN order and lists every gap, plus the time the chain
reaches, which is the honest recovery point the recorded backups
support. Copy-only log backups are excluded from the walk because they
do not truncate the log and their range overlaps the regular chain;
counting them could mask a real gap.

Two matching details keep the walk honest. Backups are matched on
`database_guid` and recovery fork as well as name, so history from a
dropped and recreated database of the same name does not join the
chain. And msdb history has retention: if old history was purged, the
script judges what is recorded, and a chain that looks broken may only
have lost its records. The backup files are the final authority, read
with `RESTORE HEADERONLY`.

## Reading the readiness output

Section 1 is posture: recovery model, state, and what log reuse is
waiting on. `LOG_BACKUP` on a FULL recovery database means the log
cannot truncate until a log backup runs, which is either a missing job
or a failing one.

Section 2 is the base: the latest non-copy-only full backup, its age,
and the newest differential actually based on it. A damaged flag on the
base, or no base at all, is an attention item. A full backup without a
backup checksum is a review item: restore can still use it, but without
a checksum there is nothing to verify the backup stream against, so
corruption is discovered later and with fewer options.

Section 3 is the chain: how many log backups extend the base, whether
any gap exists, how many chain restarts and bulk-logged log backups sit
inside it, and the time it reaches. "Intact but ends hours ago" is a
different problem from a gap; the first is a scheduling or job failure,
the second is a break that only a new full backup repairs.

Section 4 lists damaged or checksum-free backups anywhere in the
current chain. Section 5, when `@DatabaseName` is set, lists the
ordered restore sequence with device names and file positions, which
is the list to work from during an actual restore. Striped backups
show one row per device file, and every file in the stripe is required.

## The restore sequence

Inspect before restoring. Three statements read a backup file without
restoring it:

```sql
RESTORE HEADERONLY   FROM DISK = N'<backup file>';
RESTORE FILELISTONLY FROM DISK = N'<backup file>';
RESTORE VERIFYONLY   FROM DISK = N'<backup file>' WITH CHECKSUM;
```

`HEADERONLY` shows what each backup set on the device is, including its
type, times, LSNs, and position; use `WITH FILE = <position>` in later
commands when a device holds more than one set. `FILELISTONLY` gives
the logical file names needed for `MOVE` clauses when the target paths
differ. `VERIFYONLY` confirms the backup set is complete and readable
and checks checksums when present. It does not check the structure of
the data inside, so a passing `VERIFYONLY` is not a tested restore;
only restoring the backup somewhere and running `DBCC CHECKDB` against
the result proves that.

Before overwriting a database that still exists, take a tail-log
backup if the log is accessible. It captures everything since the last
log backup, including the mistake, so no later work is lost while the
recovery point is investigated:

```sql
BACKUP LOG [<database>]
TO DISK = N'<tail log file>'
WITH NORECOVERY, CHECKSUM, STATS = 10;
```

`NORECOVERY` leaves the source database in the restoring state, which
is usually intended when it is about to be overwritten. When the
database is damaged, the documented tail-log scenarios add options such
as `NO_TRUNCATE` or `CONTINUE_AFTER_ERROR`; follow the scenario that
matches the damage rather than adding options by habit. If the plan is
to restore a copy under a new name and leave the source running, which
is the safer default when the target point is not yet certain, do not
take the tail-log backup with `NORECOVERY` against the live database.

The sequence itself, with fictional names:

```sql
-- 1. Full backup, left ready for more restores
RESTORE DATABASE [<database>_recovered]
FROM DISK = N'<full backup file>'
WITH NORECOVERY, STATS = 10,
     MOVE N'<logical data name>' TO N'<target data path>',
     MOVE N'<logical log name>'  TO N'<target log path>';

-- 2. Newest differential based on that full, if one exists
RESTORE DATABASE [<database>_recovered]
FROM DISK = N'<differential backup file>'
WITH NORECOVERY, STATS = 10;

-- 3. Every log backup after the base, in order, none skipped
RESTORE LOG [<database>_recovered]
FROM DISK = N'<log backup file>'
WITH NORECOVERY, STATS = 10;

-- 4. Final log backup: stop at the target point and recover
RESTORE LOG [<database>_recovered]
FROM DISK = N'<final log backup file>'
WITH STOPAT = '<yyyy-mm-dd hh:mm:ss>', RECOVERY, STATS = 10;
```

`NORECOVERY` keeps the database in the restoring state so the next
backup can be applied; `RECOVERY` rolls back uncommitted transactions
and brings it online, and no further backups can be applied after it.
Recovering in the middle of the sequence is the classic self-inflicted
wound: the remaining log backups no longer apply and the restore starts
over. `STOPAT` names the point in time inside the final log backup,
just before the event being undone; confirm which clock the target time
was recorded on before trusting it. Without a point in time, the final
step is the last log backup (or the tail-log backup) with `RECOVERY`
and no `STOPAT`.

Cautions that belong in the runbook, not in memory. `REPLACE`
overwrites an existing database and should never be in a pasted
template by default. Restoring a TDE-encrypted database needs the
certificate and private key on the target instance, backed up
separately from the database backup. A restore into an availability
group or log shipping secondary is a coordinated operation, not a
standalone restore; see `docs/always-on-availability-groups.md` and
`docs/log-shipping-runbook.md`. On RDS, automated backups and
point-in-time restore are platform features and native backup and
restore runs through S3; see `docs/aws-hosted-sql-server.md`.

## Proving it, on a schedule

Backup success is a claim. A restore test is evidence. The discipline
that holds up in an incident:

- Run `restore_readiness.sql` on a schedule alongside
  `backup_verification.sql`, and alert on gaps and damaged bases, not
  only on stale backups.
- Restore the current chain to an isolated instance or a recovered-name
  database on a regular cadence, run `DBCC CHECKDB`, and record how
  long it took. That measured time, not the backup size, is the
  recovery time estimate.
- Keep the full backup that the current differentials are based on for
  as long as those differentials are kept. Retention that deletes the
  base and keeps the differentials keeps nothing restorable.
- Take ad hoc full and log backups as copy-only, so a one-off request
  cannot re-base differentials or disturb the log chain.
- Back up with `CHECKSUM` so corruption has a chance to be caught at
  backup or verify time instead of restore time.

## Troubleshooting

| Symptom | Likely cause | First check |
|---|---|---|
| Newest differential based on a different full | An ordinary ad hoc full backup re-based differentials | Section 2; find who took the full, switch ad hoc backups to copy-only |
| Gap in the log chain | Missing log backup file, a SIMPLE recovery interval, or purged msdb history | Gap detail in section 3; `begins_log_chain` restarts; check the files with `HEADERONLY` before declaring the chain broken |
| Chain intact but ends hours ago | Log backup job failing, disabled, or writing somewhere retention already cleaned | Agent job health (`tsql/agent_job_health.sql`) and the job history for the log backup job |
| Log growing, reuse waiting on `LOG_BACKUP` | FULL recovery with no working log backup schedule | Section 1; fix the schedule before shrinking anything |
| Restore stops at a log backup and will not apply the next | Wrong order, a gap, or the database was recovered mid-sequence | Compare LSNs in section 5 order; if `RECOVERY` ran early, restart the sequence |
| `STOPAT` point not reachable | Target inside a bulk-logged log backup, or before the base backup end | Bulk-logged count in section 3; choose the end of that backup or an earlier base |
| Backup file will not verify | Corrupt media, truncated copy, or a stripe file missing | `VERIFYONLY` per device; confirm every stripe file is present; fall back to the previous chain |
