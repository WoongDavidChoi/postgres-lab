# PostgreSQL Hands-on Lab

Each step shows the **input** (command), the **output** (actual result), and an **explanation**.

| # | Scenario | Goal |
|---|---|---|
| 0 | [Setup](00-setup.md) | Check Supabase's PostgreSQL container and create the lab database and a 2-million-row table. |
| 1 | [pg_stat_statements](01-pg-stat-statements.md) | Put load on the server and find the query that uses the most time. |
| 2 | [Reading EXPLAIN](02-explain.md) | Read execution plans and see where the costs and estimated row counts come from. |
| 3 | [Indexes](03-indexes.md) | Add indexes, compare before and after, and see when the planner does not use an index. |
| 4 | [Row locks and deadlocks](04-row-locks.md) | Make two sessions wait on the same row, find the cause and resolve it. |
| 5 | [DDL locks and safety settings](05-ddl-locks.md) | Look at the waits caused by ALTER TABLE and CREATE INDEX, and the protective settings used in production. |
| 6 | [MVCC](06-mvcc.md) | Look inside a page to see what UPDATE and DELETE leave behind. |
| 7 | [VACUUM and bloat](07-vacuum.md) | See how dead tuples accumulate, and the difference between VACUUM, autovacuum and VACUUM FULL. |
| 8 | [Logical backup](08-logical-backup.md) | Back up a table with pg_dump and restore it into another database with pg_restore. |
| 9 | [PITR (point-in-time recovery)](09-pitr.md) | Use WAL archiving and a base backup to bring accidentally deleted data back to its state just before the accident. |
| 10 | [Streaming replication setup](10-replication.md) | Build a standby container from the same image and have it receive the primary's changes in real time. |
| 11 | [Replication operations](11-replication-ops.md) | See how replication lag, slots, query conflicts and synchronous replication actually behave. |
| 12 | [Failover and switchback](12-failover.md) | Promote the standby when the primary stops, rejoin the old primary, and return to the original layout. |

## Key takeaways

1. **Find slow queries by total execution time in `pg_stat_statements`.** A single query without an index used most of the server's time, more than a query that was called about 1,270 times as often (1-5).
2. **An index does not always win.** When a condition returned 60% of the table, the planner chose a Seq Scan, and forcing the index made the query slower (3-4, 3-5). Wrapping a column in a function stops the index from being used at all (3-6).
3. **Most lock problems come from a transaction that was opened and forgotten.** Such a transaction blocks other sessions' UPDATEs (4-1), makes even SELECTs queue up behind a DDL (5-1), and stops VACUUM from removing dead rows (7-5).
4. **VACUUM makes space reusable but does not shrink the file.** VACUUM FULL shrinks it, but locks the whole table while it runs (7-3, 7-8).
5. **PITR goes back to just before the accident, and throws away the good changes made after it too.** That is why we started a separate recovery instance and copied back only the rows we needed (9-8, 9-9).
6. **A standby does not promote itself.** Promotion and rejoining the old primary must be done by a person or an external tool (12-3 to 12-7).

## Terms

| Term | Meaning |
|---|---|
| Planner | PostgreSQL's optimizer, which estimates costs and picks the cheapest execution plan |
| Tuple | One stored version of a row. An UPDATE creates a new tuple |
| MVCC | Creating new row versions instead of overwriting, so readers and writers do not block each other |
| Dead tuple | An old version that no transaction can see any more. VACUUM removes it |
| Bloat | Tables and indexes larger than their live data because of dead tuples and free space |
| HOT update | An UPDATE that puts the new version on the same page and does not touch the indexes |
| Visibility map | A map recording which pages contain only rows visible to everyone. Used by Index Only Scan and VACUUM |
| WAL | The change log written before the data files. The basis of recovery and replication |
| LSN | A position in the WAL, written like `2/1B000028` |
| Timeline | A number that goes up by one each time recovery or promotion splits the WAL history |
| PITR | Recovery that replays WAL on top of a base backup up to a chosen point in time |
| Replication slot | Makes the primary keep WAL that a standby has not received yet |

## Before you start

- **Environment:** PostgreSQL 17.6 from self-hosted Supabase running under Docker Compose (`supabase/postgres:17.6.1.136`), RHEL 9.8, 4 vCPUs, 7.3 GiB of memory. Run on 2026-12-19 (UTC).
- **Where to run:** Run the steps in order, as `root`, in a single Bash session on the server. Later steps use variables, functions and tables from earlier ones.
- **Files:** Copy [resume.sh](resume.sh) and [cleanup.sh](cleanup.sh) to `/root/pg-handson/` on the server. `resume.sh` defines the shortcut functions used in this lab.

| Function | What it does |
|---|---|
| `A` | psql to the `lab` database as `supabase_admin` (superuser) |
| `P` | psql to the `lab` database as `postgres` (not a superuser in Supabase) |
| `S` | psql to the standby container (`pg-standby`) as `supabase_admin` (from chapter 10) |
| `X` | Run a command inside the `supabase-db` container |
| `bg NAME` | Run SQL as a background session. Output goes to `/tmp/pglab_NAME.log` |
| `mon` | Show what sessions A–D are waiting for and who blocks them |
| `wait_ready` | Wait until PostgreSQL accepts connections |

- **Multi-session experiments:** Instead of opening several terminals, the lock experiments start sessions with `bg` and order them with `sleep`. `\! sleep 20` in a background session leaves a transaction open and doing nothing for 20 seconds (`idle in transaction`).
- **Performance numbers:** Measured on this server. They change with hardware and cache state.
- **Masked values:** The replication password is replaced with `<PASSWORD>`.
- **Supabase services:** Steps 9-3 and 10-2 restart the database, and chapter 12 stops it and starts it again as a standby. During those times Supabase services such as auth and rest briefly cannot reach the database. The lab ends with the original layout (`supabase-db` as primary).
- **Lab objects:** database `lab`, container `pg-standby`, volume `pg-standby-data`, network `pglab`, role `replicator`. At the end the primary and standby are left replicating.
- **New terminal:** Run `source /root/pg-handson/resume.sh`. The `R5` (9-7) and `mh` (12-1) functions must be defined again in their steps.
- **Cleanup:** `bash /root/pg-handson/cleanup.sh` removes the lab objects above, the WAL archive and the backups, reverts the changed settings and restarts the database. Run it only while `supabase-db` is the primary.
