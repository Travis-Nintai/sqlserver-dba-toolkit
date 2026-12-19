# Index usage health: missing, unused, and write-heavy indexes

`tsql/index_usage_health.sql` answers whether the indexes a database has
are the indexes its workload uses. It is the companion to
`tsql/index_maintenance_candidates.sql`: that script reports on the
physical state of indexes (fragmentation, stale statistics), this one
reports on whether each index earns its maintenance cost, and which
indexes the optimizer keeps wishing existed. Run it in the database you
want to check:

```
sqlcmd -S db.example.local -d <database> -E -i tsql\index_usage_health.sql
```

Everything in the output is a candidate list. No section of this script
is a drop or create instruction, and the reasons are in the sections
below.

## Start with the window

Every counter the script reads resets when the instance restarts, and
the usage rows for a database also disappear when that database is
detached or shut down. Section 1 prints the instance start time and the
days since, and flags a window shorter than `@MinObservationDays`
(default 7) as provisional.

The window is the most common way this kind of report misleads. An
index that serves a month-end close, a quarterly report, or a
year-end job shows zero reads in any window that contains none of
those events, and it will look exactly like an index nobody needs.
Before acting on an unused finding, confirm the window covers a full
business cycle for that database, or keep the finding on a list and
re-check after the cycle has run. Scheduling the script monthly and
saving the output turns a snapshot into evidence: an index unused in
twelve consecutive monthly windows, including quarter and year ends,
is a much stronger finding than one unused since Tuesday's restart.

## Missing index candidates

Section 2 ranks the optimizer's missing index suggestions by an
estimated improvement score: seeks plus scans, weighted by the
average cost of the queries that wanted the index and the average
percentage improvement the optimizer expected. A suggestion with a
high impact percentage but three seeks in a month ranks below one
wanted ten thousand times at a moderate impact, which is the right
order for a DBA's attention.

Three cautions before creating anything:

- **Suggestions are per query shape, not per design.** One table
  often collects several overlapping suggestions that differ only in
  included columns. Creating all of them builds near-duplicate
  indexes that each pay full write cost. Consolidate: one index whose
  key covers the shared equality columns, with the union of included
  columns if that union stays reasonable, usually serves the group.
- **Check what already exists first.** A suggestion frequently
  duplicates an existing index except for one included column. In
  that case the cheaper change is often to rebuild the existing index
  with the extra included column, not to add a second index. The
  script does not generate `CREATE INDEX` statements on purpose:
  a generated statement invites being run as generated, and the
  consolidation step is where the judgment lives.
- **Column order matters.** Equality columns go in the key first,
  inequality columns after them, and columns the query only returns
  belong in `INCLUDE`, not the key. The DMVs already separate the
  three lists; keep that separation when designing the index.

Two limits of the source data are worth knowing. The missing index
DMVs hold at most 600 groups across the whole instance, so on a busy
server the absence of a suggestion proves nothing. And the impact
figures are optimizer estimates made at compile time, not measured
savings. After creating an index, confirm with the Query Store check
in this repo (`tsql/query_store_health.sql`) that the target queries
actually got faster, and watch section 3 of this script over the
following weeks to confirm the new index is being read.

On SQL Server 2019 and later,
`sys.dm_db_missing_index_group_stats_query` links a suggestion group
to the query hashes that produced it, which join to Query Store query
text. That is the fastest way to see the actual statement behind a
suggestion before designing for it.

## Unused indexes

Section 3 lists rowstore nonclustered indexes with no user reads
(seeks, scans, or lookups) in the window, ordered by update count and
then size, because those are the two costs an unread index still
charges: every insert, update, and delete maintains it, and it
occupies space in the database, in backups, and in the buffer pool
when its pages are touched by maintenance.

Primary key and unique indexes are excluded. A unique index enforces
correctness whether or not any query reads through it, so read counts
say nothing about whether it should exist. Filtered indexes are
flagged in the output rather than excluded: a filtered index built
for one rare status value may legitimately read rarely, and the
person who built it usually knows why.

Before dropping an index from this list:

1. Confirm the observation window covers the full business cycle, as
   above.
2. Check whether the index supports a foreign key. The script does
   not test this, and dropping the only index on a foreign key column
   makes deletes and updates on the parent table scan the child.
   The index may show few reads because parent deletes are rare,
   right up until one is not.
3. Prefer disabling over dropping as the first step, then watch a
   full cycle. A disabled nonclustered index keeps its definition,
   so re-enabling is a rebuild rather than a redesign from memory.
   Note that disabling deletes the index data, so the rebuild cost
   to bring it back is real, and plan it for a window.
4. Record the index definition before any drop, in source control,
   so the decision is reversible by script rather than by memory.

## Write-heavy indexes

Section 4 lists indexes that are read, but at a ratio of at least
`@WriteHeavyRatio` update operations per read (default 10) with at
least `@MinUpdates` updates (default 1000). These are judgment calls
rather than drop candidates. An index read twice a day by a report
that would otherwise scan a large table may be worth a heavy write
cost; an index read twice a day by a query that would seek just as
well through another index is not.

Read `user_updates` for what it is: a count of update operations
against the table, not rows changed. A single statement deleting a
million rows increments it once, and a million single-row updates
increment it a million times. It measures how often index maintenance
runs, which correlates with write cost but is not write volume. For
the same reason, compare indexes on the same table against each
other rather than treating the ratio as an absolute grade.

A write-heavy index is also a prompt to look at the table's index
count as a whole. Tables accumulate indexes one incident at a time,
each added to fix one query and never revisited. If a table carries
fifteen nonclustered indexes and half of them appear in sections 3
and 4, the fix is a consolidation pass over the table, not fifteen
separate decisions.

## Disabled indexes

Section 5 lists disabled indexes. A disabled clustered index is the
urgent row: the table's data is inaccessible for reads and writes
until the index is rebuilt or dropped, and every nonclustered index
on the table is disabled along with it. A disabled primary key or
unique index means uniqueness is not being enforced, and foreign key
constraints that reference the indexed columns are disabled too;
after rebuilding, those constraints must be re-enabled manually with
`ALTER TABLE ... CHECK CONSTRAINT`, they do not come back on their
own.

A disabled nonclustered index with no other flags is usually one of
three things: the disable-first step of a drop that nobody finished,
a load or maintenance window that ended without the rebuild, or an
experiment. All three end the same way: rebuild it because it is
needed, or drop it because it is not, and stop carrying the
definition as a question nobody owns.

## Scheduling

Monthly is a good cadence, saved with the date in the filename, run
per database that matters. The value is in the trend: missing index
suggestions that persist month after month, unused indexes that stay
unused across a full cycle, and new indexes that either earn reads
or join section 3. Run it after any index change as well, once
enough workload has passed to judge the change, and pair it with the
fragmentation report so physical maintenance and usage decisions are
made from the same month's evidence.

## Troubleshooting

| Symptom | Likely cause | What to check |
|---|---|---|
| Every index shows zero reads | Instance restarted recently, or the database was detached or shut down | Section 1 window; wait for a representative window |
| A known busy index is missing from all sections | It is clustered, unique, columnstore, spatial, or memory-optimized | Sections 3 and 4 cover rowstore nonclustered, non-unique indexes only |
| Missing index list is empty on a slow database | Suggestions capped at 600 groups instance wide, or queries are not recompiling | Query Store top queries; plan cache review |
| Unused list includes an index a job depends on | The job runs outside the observation window | Business cycle check before any drop; disable first |
| Permission error on the DMVs | Login lacks the server state permission | `VIEW SERVER STATE`, or `VIEW SERVER PERFORMANCE STATE` on 2022 and later |
