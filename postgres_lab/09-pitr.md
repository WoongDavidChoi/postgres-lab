# 9. PITR (point-in-time recovery)

Use WAL archiving and a base backup to bring accidentally deleted data back to its state just before the accident.

## At a glance

```text
base backup ─ normal work ─ T (target time) ─ accident: DELETE 995,943 rows ─ more work
   04:37:41                  04:37:45.57         (about 3 s later)

recovery instance (5433) = base backup + WAL replayed up to T
   → copy only the deleted rows back to main (5432)
```

| Where | `orders` rows | `pitr_log` |
|---|---|---|
| Main, after the accident | 1,004,057 | rows 1, 2 |
| Recovery instance | 2,000,000 | row 1 only |
| Main, after the fix | 2,000,000 | rows 1, 2 |

## 9-1. Check WAL and archive settings

**Input**

```bash
A <<'SQL'
SELECT name, setting, context FROM pg_settings WHERE name IN ('wal_level','archive_mode','archive_command','wal_segment_size') ORDER BY 1;
SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn());
SQL
```

**Output**

```text
       name       |  setting   |  context   
------------------+------------+------------
 archive_command  | (disabled) | sighup
 archive_mode     | off        | postmaster
 wal_level        | logical    | postmaster
 wal_segment_size | 16777216   | internal
(4 rows)

 pg_current_wal_lsn |     pg_walfile_name      
--------------------+--------------------------
 3/D257AB38         | 0000000700000003000000D2
(1 row)
```

**Explanation**

- `wal_level = logical`, at least the `replica` that PITR needs.
- `archive_mode` is `off`, so finished WAL files are not kept anywhere. In this state you can only go back to the moment of a base backup.
- The WAL file name `00000007` `00000003` `000000D2` is timeline 7, the part of the LSN before `/` (3), and 16 MB segment D2. The timeline is 7 because this server went through several promotions and recoveries in earlier labs.

## 9-2. Turn on WAL archiving

**Input**

```bash
X sh -c 'mkdir -p /var/lib/postgresql/wal_archive && chown postgres:postgres /var/lib/postgresql/wal_archive && chmod 700 /var/lib/postgresql/wal_archive'
A -c "ALTER SYSTEM SET archive_mode = on" \
  -c "ALTER SYSTEM SET archive_command = 'test ! -f /var/lib/postgresql/wal_archive/%f && cp %p /var/lib/postgresql/wal_archive/%f'" \
  -c "SELECT pg_reload_conf()" -c "SELECT pg_stat_reset_shared('archiver')"
sleep 1
A -c "SELECT name, setting, pending_restart FROM pg_settings WHERE name IN ('archive_mode','archive_command')"
```

**Output**

```text
ALTER SYSTEM
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 pg_stat_reset_shared 
----------------------
 
(1 row)

      name       |  setting   | pending_restart 
-----------------+------------+-----------------
 archive_command | (disabled) | f
 archive_mode    | off        | t
(2 rows)
```

**Explanation**

- In `archive_command`, `%p` is the WAL file path and `%f` the file name. `test ! -f` makes it fail rather than overwrite a file with the same name.
- `archive_mode` shows `pending_restart = t`: it is not applied by reload and needs a restart.
- `archive_command` shows `(disabled)` because `archive_mode` is still off.
- `pg_stat_reset_shared('archiver')` clears the archiver statistics so the numbers that follow are easy to read.

## 9-3. Restart to apply

**Input**

```bash
docker restart supabase-db
wait_ready
A -c "SHOW archive_mode" -c "SELECT pg_switch_wal()"
sleep 3
A -c "SELECT archived_count, last_archived_wal, failed_count FROM pg_stat_archiver"
X ls /var/lib/postgresql/wal_archive
```

**Output**

```text
supabase-db
supabase-db: ready
 archive_mode 
--------------
 on
(1 row)

 pg_switch_wal 
---------------
 3/D257ABF8
(1 row)

 archived_count |    last_archived_wal     | failed_count 
----------------+--------------------------+--------------
              1 | 0000000700000003000000D2 |            0
(1 row)

0000000700000003000000D2
```

**Explanation**

- After the restart `archive_mode = on`. Closing the current WAL file with `pg_switch_wal()` copied it to the archive immediately (`archived_count = 1`, `failed_count = 0`).
- While the database restarts, other Supabase services briefly cannot connect.

## 9-4. Take a base backup

**Input**

```bash
docker exec -u postgres supabase-db pg_basebackup -U supabase_admin -D /var/lib/postgresql/backup/base_01 -Fp -X stream -c fast -v 2>&1
X cat /var/lib/postgresql/backup/base_01/backup_label
docker exec -u postgres supabase-db pg_verifybackup /var/lib/postgresql/backup/base_01
X du -sh /var/lib/postgresql/backup/base_01
```

**Output**

```text
pg_basebackup: initiating base backup, waiting for checkpoint to complete
pg_basebackup: checkpoint completed
pg_basebackup: write-ahead log start point: 3/D4000028 on timeline 7
pg_basebackup: starting background WAL receiver
pg_basebackup: created temporary replication slot "pg_basebackup_107"
pg_basebackup: write-ahead log end point: 3/D4000120
pg_basebackup: waiting for background process to finish streaming ...
pg_basebackup: syncing data to disk ...
pg_basebackup: renaming backup_manifest.tmp to backup_manifest
pg_basebackup: base backup completed
START WAL LOCATION: 3/D4000028 (file 0000000700000003000000D4)
CHECKPOINT LOCATION: 3/D4000080
BACKUP METHOD: streamed
BACKUP FROM: primary
START TIME: 2026-12-19 04:37:41 UTC
LABEL: pg_basebackup base backup
START TIMELINE: 7
backup successfully verified
359.3M	/var/lib/postgresql/backup/base_01
```

**Explanation**

- `-X stream` receives the WAL produced during the backup over a separate connection; `-c fast` runs a checkpoint immediately at the start.
- WAL must be replayed from `START WAL LOCATION` (3/D4000028) in `backup_label` for this backup to be usable. You can only recover to points after `START TIME`.
- `pg_verifybackup` checked the files against the checksums in `backup_manifest`.
- 359 MB is the whole cluster, including Supabase's other databases, not just `lab`.

## 9-5. Cause an accident

**Input**

```bash
P <<'SQL'
CREATE TABLE pitr_log (id serial PRIMARY KEY, note text, at timestamptz DEFAULT clock_timestamp());
INSERT INTO pitr_log (note) VALUES ('1. after the base backup');
SELECT count(*) AS before_count FROM orders;
SQL
sleep 2
T=$(P -Atc "SELECT clock_timestamp()")
echo "target time T = $T"
sleep 2
P <<'SQL'
\timing on
DELETE FROM orders WHERE created_at < '2026-06-01';
INSERT INTO pitr_log (note) VALUES ('2. after the accident');
SELECT count(*) AS after_count FROM orders;
SQL
A -c "SELECT pg_switch_wal()"
sleep 3
A -c "SELECT archived_count, last_archived_wal, failed_count FROM pg_stat_archiver"
```

**Output**

```text
CREATE TABLE
INSERT 0 1
 before_count 
--------------
      2000000
(1 row)

target time T = 2026-12-19 04:37:45.57398+00
Timing is on.
DELETE 995943
Time: 1083.790 ms (00:01.084)
INSERT 0 1
Time: 1.041 ms
 after_count 
-------------
     1004057
(1 row)

Time: 72.894 ms
 pg_switch_wal 
---------------
 3/E0D208B0
(1 row)

 archived_count |    last_archived_wal     | failed_count 
----------------+--------------------------+--------------
             16 | 0000000700000003000000E0 |            0
(1 row)
```

**Explanation**

- The target time T is recorded, and 2 seconds later the "accident" happens: 995,943 rows with `created_at` before June 1 are deleted.
- Normal work is assumed to continue after the accident (`pitr_log` row 2).
- **`pg_switch_wal()` matters.** Recovery reads only WAL in the archive; if the records after T are only in a WAL file that has not been closed yet, recovery cannot reach the target. In production, `archive_timeout` closes files at a regular interval.
- Before a risky operation, a superuser can also create a named point with `SELECT pg_create_restore_point('before_delete')` and recover with `recovery_target_name`.

## 9-6. Prepare the recovery directory

**Input**

```bash
R=/var/lib/postgresql/pitr_restore
X cp -a /var/lib/postgresql/backup/base_01 $R
X sh -c "cat > $R/postgresql.conf" <<'EOF'
port = 5433
listen_addresses = ''
unix_socket_directories = '/tmp'
EOF
X sh -c "echo 'local all all trust' > $R/pg_hba.conf"
X sh -c "cat >> $R/postgresql.auto.conf" <<EOF
# --- PITR restore settings ---
archive_mode = 'off'
restore_command = 'cp /var/lib/postgresql/wal_archive/%f %p'
recovery_target_time = '$T'
recovery_target_action = 'promote'
EOF
X sh -c "touch $R/recovery.signal && chown -R postgres:postgres $R && chmod 700 $R"
X cat $R/postgresql.auto.conf
```

**Output**

```text
# Do not edit this file manually!
# It will be overwritten by the ALTER SYSTEM command.
track_io_timing = 'on'
log_lock_waits = 'on'
archive_mode = 'on'
archive_command = 'test ! -f /var/lib/postgresql/wal_archive/%f && cp %p /var/lib/postgresql/wal_archive/%f'
# --- PITR restore settings ---
archive_mode = 'off'
restore_command = 'cp /var/lib/postgresql/wal_archive/%f %p'
recovery_target_time = '2026-12-19 04:37:45.57398+00'
recovery_target_action = 'promote'
```

**Explanation**

The base backup is left untouched and a copy is recovered.

| File | Content |
|---|---|
| `postgresql.conf` | Port 5433, socket only, so it does not clash with main |
| `pg_hba.conf` | Local connections only |
| End of `postgresql.auto.conf` | Archiving off, command to fetch WAL, target time, promote as soon as it is reached |
| `recovery.signal` | Starts the server in recovery mode |

`postgresql.auto.conf` still has `archive_mode = 'on'` copied from main near the top, but **for repeated settings the later line wins**, so the recovery instance writes nothing to main's archive.

A second instance is started inside the same container so that main keeps running. In a container PostgreSQL is the main process, so stopping main would stop the container.

## 9-7. Start the recovery instance

**Input**

```bash
docker exec -u postgres supabase-db pg_ctl -D $R -l /var/lib/postgresql/pitr_restore.log -w start
R5() { X psql -X -h /tmp -p 5433 -U supabase_admin -d lab -P pager=off "$@"; }
for i in $(seq 60); do [[ $(R5 -Atc "SELECT pg_is_in_recovery()" 2>/dev/null) == f ]] && break; sleep 1; done
X cat /var/lib/postgresql/pitr_restore.log
```

**Output**

```text
waiting for server to start...... done
server started
2026-12-19 04:37:53.610 GMT [250] LOG:  starting PostgreSQL 17.6 on x86_64-pc-linux-gnu, compiled by gcc (GCC) 15.2.0, 64-bit
2026-12-19 04:37:53.612 GMT [250] LOG:  listening on Unix socket "/tmp/.s.PGSQL.5433"
2026-12-19 04:37:53.619 GMT [253] LOG:  database system was interrupted; last known up at 2026-12-19 04:37:41 GMT
cp: can't stat '/var/lib/postgresql/wal_archive/00000008.history': No such file or directory
2026-12-19 04:37:55.582 GMT [253] LOG:  starting backup recovery with redo LSN 3/D4000028, checkpoint LSN 3/D4000080, on timeline ID 7
cp: can't stat '/var/lib/postgresql/wal_archive/00000007.history': No such file or directory
2026-12-19 04:37:55.615 GMT [253] LOG:  restored log file "0000000700000003000000D4" from archive
2026-12-19 04:37:55.636 GMT [253] LOG:  starting point-in-time recovery to 2026-12-19 04:37:45.57398+00
2026-12-19 04:37:55.640 GMT [253] LOG:  redo starts at 3/D4000028
2026-12-19 04:37:55.664 GMT [253] LOG:  restored log file "0000000700000003000000D5" from archive
2026-12-19 04:37:55.681 GMT [253] LOG:  completed backup recovery with redo LSN 3/D4000028 and end LSN 3/D4000120
2026-12-19 04:37:55.681 GMT [253] LOG:  consistent recovery state reached at 3/D4000120
2026-12-19 04:37:55.682 GMT [250] LOG:  database system is ready to accept read-only connections
2026-12-19 04:37:55.686 GMT [253] LOG:  recovery stopping before commit of transaction 559524, time 2026-12-19 04:37:45.917805+00
2026-12-19 04:37:55.686 GMT [253] LOG:  redo done at 3/D5029710 system usage: CPU: user: 0.00 s, system: 0.01 s, elapsed: 0.04 s
2026-12-19 04:37:55.686 GMT [253] LOG:  last completed transaction was at log time 2026-12-19 04:37:43.395169+00
cp: can't stat '/var/lib/postgresql/wal_archive/00000008.history': No such file or directory
2026-12-19 04:37:55.702 GMT [253] LOG:  selected new timeline ID: 8
cp: can't stat '/var/lib/postgresql/wal_archive/00000007.history': No such file or directory
2026-12-19 04:37:55.769 GMT [253] LOG:  archive recovery complete
2026-12-19 04:37:55.775 GMT [251] LOG:  checkpoint starting: end-of-recovery immediate wait
2026-12-19 04:37:55.808 GMT [251] LOG:  checkpoint complete: wrote 46 buffers (0.3%); 0 WAL file(s) added, 0 removed, 1 recycled; write=0.003 s, sync=0.024 s, total=0.038 s; sync files=41, longest=0.002 s, average=0.001 s; distance=16549 kB, estimate=16549 kB; lsn=3/D5029710, redo lsn=3/D5029710
2026-12-19 04:37:55.815 GMT [250] LOG:  database system is ready to accept connections
```

**Explanation**

| Log line | Meaning |
|---|---|
| `last known up at 04:37:41` | Base backup start time |
| `cp: can't stat '...history'` | Looking for other timelines. Normal |
| `starting point-in-time recovery to 04:37:45.57398` | Target time T recognized |
| `consistent recovery state reached at 3/D4000120` | Replayed to the end of the backup; the data is consistent from here |
| `recovery stopping before commit of transaction 559524, time 04:37:45.917805` | Stopped just before the first transaction committed after T |
| `last completed transaction ... 04:37:43.395169` | Last transaction committed before T (the INSERT of `pitr_log` row 1) |
| `selected new timeline ID: 8` | New timeline started on promotion |

- **Recovery compares commit times only.** It stopped not at the accidental DELETE but at another transaction that committed 0.34 seconds after T; the DELETE came about 3 seconds after that. There is one WAL for the whole cluster, so commits from other databases, such as Supabase background jobs, are mixed in.
- `ready to accept read-only connections` means it is still recovering, so we waited for promotion to finish before reading the log.

## 9-8. Compare the recovered data

**Input**

```bash
echo '--- restored instance (port 5433)'
R5 -c "SELECT count(*) FROM orders" -c "SELECT id, note FROM pitr_log" -c "SELECT timeline_id FROM pg_control_checkpoint()"
echo '--- main instance (port 5432)'
P -c "SELECT count(*) FROM orders" -c "SELECT id, note FROM pitr_log"
```

**Output**

```text
--- restored instance (port 5433)
  count  
---------
 2000000
(1 row)

 id |           note           
----+--------------------------
  1 | 1. after the base backup
(1 row)

 timeline_id 
-------------
           8
(1 row)

--- main instance (port 5432)
  count  
---------
 1004057
(1 row)

 id |           note           
----+--------------------------
  1 | 1. after the base backup
  2 | 2. after the accident
(2 rows)
```

**Explanation**

- The recovery instance has all 2 million rows, and `pitr_log` has only row 1. **Not only the accident but every change after T is missing.**
- So rolling the whole cluster back to this point would also lose the normal work after the accident (row 2). That is why only the needed data is copied to main.
- The recovery instance branched off onto timeline 8, a different history from main (timeline 7).

## 9-9. Copy only the deleted rows back to main

**Input**

```bash
R5 -c "CREATE TABLE orders_recovered AS SELECT * FROM orders WHERE created_at < '2026-06-01'"
X sh -c "pg_dump -h /tmp -p 5433 -U supabase_admin -d lab -t orders_recovered | psql -X -q -U supabase_admin -d lab"
A <<'SQL'
BEGIN;
INSERT INTO orders OVERRIDING SYSTEM VALUE
SELECT r.* FROM orders_recovered r
WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = r.order_id);
SELECT count(*) FROM orders;
COMMIT;
DROP TABLE orders_recovered;
ANALYZE orders;
SQL
```

**Output**

```text
SELECT 995943
 set_config 
------------
 
(1 row)

BEGIN
INSERT 0 995943
  count  
---------
 2000000
(1 row)

COMMIT
DROP TABLE
ANALYZE
```

**Explanation**

1. On the recovery instance, create `orders_recovered` with only the deleted range (995,943 rows).
2. Move it to main with `pg_dump | psql`. No intermediate file; it loads quickly via `COPY`.
3. On main, insert **only rows not already there**, by primary key. Rows added after the accident are not touched.

- `order_id` is `GENERATED ALWAYS AS IDENTITY`, so `OVERRIDING SYSTEM VALUE` is needed to insert explicit values.
- It is wrapped in `BEGIN`, so a wrong count could have been rolled back. The 995,943 reinserted rows equal the number deleted, and the total is back to 2 million.
- In a real incident some rows may also have been **modified** after the accident, so which values to keep is a business decision.

## 9-10. Clean up the recovery instance

**Input**

```bash
docker exec -u postgres supabase-db pg_ctl -D $R stop
X rm -rf $R /var/lib/postgresql/pitr_restore.log
P -c "DROP TABLE pitr_log"
X du -sh /var/lib/postgresql/backup /var/lib/postgresql/wal_archive
```

**Output**

```text
waiting for server to shut down.... done
server stopped
DROP TABLE
398.2M	/var/lib/postgresql/backup
896.0M	/var/lib/postgresql/wal_archive
```

**Explanation**

- The recovery instance is stopped and removed.
- The 398 MB of backups are the base backup (359 MB) plus the dump from chapter 8 (39 MB). The WAL archive has grown to 896 MB. In production, old base backups and the WAL older than them must be deleted regularly so the disk does not fill.
- WAL archiving stays on for the next chapter. `cleanup.sh` turns it off at the end.

---

[Previous](08-logical-backup.md) | [Index](README.md) | [Next](10-replication.md)
