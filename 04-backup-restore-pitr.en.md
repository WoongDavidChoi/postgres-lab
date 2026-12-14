# Scenario 4: Backup, Restore, and WAL Roll-Forward Recovery

This lab runs the two PostgreSQL backup methods end to end and records the actual results.

- **Part A. Logical backup**: back up the `orders` table with `pg_dump` / `pg_restore` and restore it into another database.
- **Part B. Physical backup + PITR**: enable WAL archiving and take a base backup with `pg_basebackup`. Then accidentally `DELETE` one million rows, and recover by rolling WAL forward to just before the incident. Finally, copy only the deleted rows back to the main server.

## Lab environment

| Item | Value |
|---|---|
| PostgreSQL | 17.6 |
| Setup | Supabase PostgreSQL container running in local Docker |
| Binary path | `/nix/store/...-postgresql-and-plugins-17.6/bin` (installed with Nix) |
| Superuser | `supabase_admin` |
| Server OS user | `postgres` (owner of the data directory) |
| Lab DB / table | `lab` / `orders` (the 2-million-row table from scenarios 1–3) |
| Container time zone | UTC |
| WAL archive path | `/var/lib/postgresql/wal_archive` |
| Base backup path | `/var/lib/postgresql/backup/base_01` |
| Logical backup file | `/var/lib/postgresql/backup/orders.dump` |
| Recovery instance | `/var/lib/postgresql/pitr_restore` (port 5433) |

> **Ground rule for this scenario: never stop the main instance**
> In a container, the postgres process is usually PID 1, so stopping the server stops the container too.
> Recovery is therefore done in **a second instance on port 5433 inside the same container**, and only the needed data is brought back to the main instance (5432).
> WAL is not per database: there is one WAL stream for the whole cluster, so PITR takes every database in the cluster back in time together. That is why "restore on the side and copy out only the table you need" is the safe approach.

> **Note**
> On hosted Supabase, the platform manages backups and PITR, so users do not configure any of this. The goal of this lab is to see the mechanism underneath.

## Key concepts

| Term | Meaning |
|---|---|
| WAL | Change log written before the data files. Stored in `pg_wal/` as fixed-size 16MB segment files |
| WAL file name | 24 hex digits = timeline (8) + upper part of the LSN (8) + segment number (8) |
| Archiving | Copying each completed WAL segment elsewhere with `archive_command` |
| Base backup | Online copy of the whole data directory. Changes made during the copy are fixed up by WAL |
| `backup_label` | File inside the base backup that tells recovery which WAL position to start from |
| `recovery.signal` | If this file exists, the server enters archive recovery mode at startup |
| `restore_command` | Command that fetches the WAL segments needed during recovery from the archive |
| `recovery_target_*` | How far to roll forward (`time`, `xid`, `lsn`, `name`) |
| Timeline | Promoting after PITR starts a new timeline (1 → 2): a new history branching off from a past point |

---

## 0. Preparation: connect to the container and check paths

```bash
# On the host
docker exec -it <container> bash

# Inside the container (root)
whoami
PGBIN=$(dirname "$(readlink -f "$(which pg_ctl)")"); echo $PGBIN
ls -ld /var/lib/postgresql/data
```

```
root
/nix/store/pf9qdy976vlwwr2qkm9zzhvzr8grsmca-postgresql-and-plugins-17.6/bin
drwx------   19 postgres root          4096 Dec 12 04:37 /var/lib/postgresql/data
```

- We are root in the container, so `su -s /bin/bash postgres -c ...` runs without a password.
- The Supabase image installs PostgreSQL with Nix, so the binaries live under a long path. Switching users with `su` can change PATH, so the lab uses full paths such as `$PGBIN/pg_basebackup`.
- The data directory is owned by `postgres` with mode 700. The backup and recovery directories must meet the same conditions.
- `PGBIN` is a shell variable, so **set it again after every new `docker exec`**.

```sql
-- psql -U supabase_admin -d lab
SHOW data_directory;
SHOW config_file;
SHOW hba_file;
SHOW wal_level;
SHOW max_wal_senders;
SHOW archive_mode;
SHOW archive_command;
SHOW wal_segment_size;
SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn());
```

| Setting | Value | Meaning |
|---|---|---|
| `data_directory` | `/var/lib/postgresql/data` | |
| `config_file` | `/etc/postgresql/postgresql.conf` | **Outside** the data directory |
| `hba_file` | `/etc/postgresql/pg_hba.conf` | **Outside** the data directory |
| `wal_level` | `logical` | `replica` or higher is enough for PITR |
| `max_wal_senders` | `10` | `pg_basebackup -X stream` needs 2 |
| `archive_mode` | `off` | Turned on in step 5 |
| `archive_command` | `(disabled)` | Not used while `archive_mode` is off |
| `wal_segment_size` | `16MB` | |
| Current LSN / WAL file | `0/39ABB050` / `000000010000000000000039` | |

**How the LSN maps to the WAL file name**

- The segment size is 16MB (`0x1000000`), so dropping the last 6 hex digits of LSN `0/39ABB050` leaves `39`, the segment number.
- File name = `00000001` (timeline) + `00000000` (the LSN value before `/`) + `00000039` (segment number)
- The last 6 digits, `ABB050`, are the offset inside that file: segment 39 has been written up to about 10.7MB.

---

# Part A. Logical backup: pg_dump / pg_restore

## 1. Back up the table

```bash
mkdir -p /var/lib/postgresql/backup
chown postgres:postgres /var/lib/postgresql/backup

time pg_dump -U supabase_admin -d lab -t orders -Fc \
     -f /var/lib/postgresql/backup/orders.dump

ls -lh /var/lib/postgresql/backup/orders.dump
pg_restore -l /var/lib/postgresql/backup/orders.dump
```

```
real	0m6.190s
user	0m5.781s
sys	0m0.153s
-rw-r--r--    1 root     postgres   38.9M Dec 12 04:55 /var/lib/postgresql/backup/orders.dump
;
; Archive created at 2026-12-12 04:55:08 UTC
;     dbname: lab
;     TOC Entries: 13
;     Compression: gzip
;     Format: CUSTOM
;     Dumped from database version: 17.6
;     Dumped by pg_dump version: 17.6
;
; Selected TOC Entries:
;
221; 1259 18103 TABLE public orders postgres
220; 1259 18102 SEQUENCE public orders_order_id_seq postgres
3425; 0 0 SEQUENCE OWNED BY public orders_order_id_seq postgres
3265; 2604 18106 DEFAULT public orders order_id postgres
3417; 0 18103 TABLE DATA public orders postgres
3426; 0 0 SEQUENCE SET public orders_order_id_seq postgres
3268; 2606 18110 CONSTRAINT public orders orders_pkey postgres
3266; 1259 18112 INDEX public idx_orders_customer_id postgres
```

**Timing**: of `real 6.2s`, `user 5.8s` was client CPU, mostly gzip compression. For large databases, consider `-Z 0` (no compression) or `-Fd -j 4` (parallel dump in directory format).

**Reading a TOC line**: `entry id; catalog OID object OID type schema name owner`

| Catalog OID | Catalog | Objects |
|---|---|---|
| `1259` | `pg_class` | Tables, sequences, indexes |
| `2604` | `pg_attrdef` | Column defaults (`nextval` on `order_id`) |
| `2606` | `pg_constraint` | Primary key |

**Restore order**: empty table → sequence, ownership, default → `TABLE DATA` (the only data entry) → `SEQUENCE SET` (current sequence value) → primary key and index. Indexes are rebuilt from `CREATE INDEX` statements **after** all data is loaded.

### Compare with the original size

```sql
SELECT pg_size_pretty(pg_relation_size('orders'))       AS table_size,
       pg_size_pretty(pg_total_relation_size('orders')) AS total_size;
```

```
 table_size | total_size
------------+------------
 123 MB     | 181 MB
```

| Item | Size |
|---|---|
| Table | 123 MB |
| Table + indexes + TOAST | 181 MB |
| Dump file | 38.9 MB |

Why the dump is about 1/5 of the original:

1. The indexes (about 58MB) are stored as one `CREATE INDEX` statement each
2. No per-row tuple header (23 bytes) or line pointer (4 bytes): over 50MB for 2 million rows
3. No dead tuples or free space (bloat): the dump only stores rows visible now
4. The remaining text is gzip-compressed

## 2. Restore into another database

```sql
-- psql -U supabase_admin -d postgres
CREATE DATABASE lab_restore;
```

`pg_restore` is a **shell command**, not SQL. Running it inside psql fails with `invalid command \`.

```bash
time pg_restore -U supabase_admin -d lab_restore -j 2 -v \
     /var/lib/postgresql/backup/orders.dump
```

```
pg_restore: processing item 3420 ENCODING ENCODING
pg_restore: processing item 3421 STDSTRINGS STDSTRINGS
pg_restore: processing item 3422 SEARCHPATH SEARCHPATH
pg_restore: processing item 3423 DATABASE lab
pg_restore: processing item 3424 DATABASE PROPERTIES lab
pg_restore: creating TABLE "public.orders"
pg_restore: creating SEQUENCE "public.orders_order_id_seq"
pg_restore: creating SEQUENCE OWNED BY "public.orders_order_id_seq"
pg_restore: creating DEFAULT "public.orders order_id"
pg_restore: entering main parallel loop
pg_restore: launching item 3417 TABLE DATA orders
pg_restore: launching item 3426 SEQUENCE SET orders_order_id_seq
pg_restore: finished item 3426 SEQUENCE SET orders_order_id_seq
pg_restore: finished item 3417 TABLE DATA orders
pg_restore: launching item 3266 INDEX idx_orders_customer_id
pg_restore: finished item 3266 INDEX idx_orders_customer_id
pg_restore: launching item 3268 CONSTRAINT orders orders_pkey
pg_restore: finished item 3268 CONSTRAINT orders orders_pkey
pg_restore: finished main parallel loop

real	0m3.351s
user	0m0.944s
sys	0m0.138s
```

- The first five entries (`ENCODING`, `STDSTRINGS`, `SEARCHPATH`, `DATABASE`, `DATABASE PROPERTIES`) were not in the `pg_restore -l` list. Together with the 8 listed entries they make `TOC Entries: 13`.
- The two `-j 2` workers started `TABLE DATA` and `SEQUENCE SET` at the same time.
- The index and the primary key ran one after the other. Both lock the same table, and adding a primary key needs a strong lock, so they cannot run concurrently. With a single table, `-j` helps little.
- **Timing**: of `real 3.35s`, only `user 0.94s`. Unlike the dump, the server does the `COPY` and index builds while `pg_restore` mostly waits.

```sql
-- psql -d lab_restore
SELECT count(*) FROM orders;
\d orders
```

```
  count
---------
 2000000

Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)
    "idx_orders_customer_id" btree (customer_id)
```

Row count, columns, the `nextval` default, and both indexes match the original. The owner is restored as `postgres`, as in the original.

## 3. The limit of logical backups

```sql
-- psql -U supabase_admin -d lab
INSERT INTO orders (customer_id, status, amount, created_at)
VALUES (-1, 'NEW', 1.00, now());
```

The row just inserted is **not** in the dump from step 1. A dump is a snapshot of the moment `pg_dump` started, and there is no way to roll it forward. To recover "from last night's backup up to just before today's incident", you need Part B.

```sql
-- Clean up
DELETE FROM orders WHERE customer_id = -1;
\c postgres
DROP DATABASE lab_restore;
```

---

# Part B. Physical backup and PITR (WAL roll-forward)

## 4. Check replication access

`pg_basebackup` connects with the **replication protocol**, not a normal connection. A `pg_hba.conf` line with `all` in the `database` column does not cover replication connections; a line that says `replication` is required.

```sql
SELECT line_number, type, database, user_name, address, auth_method
FROM pg_hba_file_rules
WHERE 'replication' = ANY(database);
```

```
 line_number | type | database | user_name | address | auth_method
-------------+------+----------+-----------+---------+-------------
(0 rows)
```

The Supabase config has no line that allows replication. Add one at the top.

```bash
HBA=$(psql -U supabase_admin -d postgres -Atc 'SHOW hba_file')
cp "$HBA" "$HBA.bak"
sed -i '1i local replication supabase_admin trust' "$HBA"
psql -U supabase_admin -d postgres -c 'SELECT pg_reload_conf();'
```

| Part | Meaning |
|---|---|
| `sed -i` | Edit the file itself instead of printing to the screen |
| `'1i ...'` | Insert **before** line 1 (`a` inserts after, `$a` appends at the end of the file) |
| Why at the top | `pg_hba.conf` applies **only the first matching line**, top to bottom |

`pg_reload_conf()` returning `t` does not prove the new line was accepted. Check the parsed file instead.

```bash
head -3 "$HBA"
psql -U supabase_admin -d postgres -c "SELECT line_number, type, database, user_name, auth_method, error FROM pg_hba_file_rules WHERE line_number <= 3;"
```

```
local replication supabase_admin trust
# PostgreSQL Client Authentication Configuration File
# ===================================================
 line_number | type  |   database    |    user_name     | auth_method | error
-------------+-------+---------------+------------------+-------------+-------
           1 | local | {replication} | {supabase_admin} | trust       |
```

> **Caution: the `pg_hba.conf` inside the data directory is not used**
> `/var/lib/postgresql/data/pg_hba.conf` already contains lines such as `local replication all trust`, but it is just the default file created by `initdb`; the server does not read it.
>
> ```
> /etc/postgresql/pg_hba.conf:1:local replication supabase_admin trust
> /var/lib/postgresql/data/pg_hba.conf:124:local   replication     all     trust
> ```
>
> Check which file the server uses with `SHOW hba_file`.

## 5. Enable WAL archiving

```bash
mkdir -p /var/lib/postgresql/wal_archive
chown postgres:postgres /var/lib/postgresql/wal_archive
chmod 700 /var/lib/postgresql/wal_archive
```

```sql
-- psql -U supabase_admin -d postgres
ALTER SYSTEM SET archive_mode = 'on';
ALTER SYSTEM SET archive_command =
  'test ! -f /var/lib/postgresql/wal_archive/%f && cp %p /var/lib/postgresql/wal_archive/%f';
```

### ALTER SYSTEM → reload → restart, step by step

`ALTER SYSTEM` only **writes** the value to `postgresql.auto.conf`. Right after it, `pg_settings` shows no change.

```
      name       |  setting   | pending_restart
-----------------+------------+-----------------
 archive_command | (disabled) | f
 archive_mode    | off        | f
```

`pg_file_settings` shows the config files rather than memory, and `applied` tells you **whether a reload now could apply the value**.

```sql
SELECT name, setting, applied, error
FROM pg_file_settings WHERE name LIKE 'archive%';
```

```
      name       | setting                      | applied |            error
-----------------+------------------------------+---------+------------------------------
 archive_mode    | on                           | f       | setting could not be applied
 archive_command | test ! -f ... && cp %p ...   | t       |
```

After reload:

```sql
SELECT pg_reload_conf();
SELECT name, setting, pending_restart FROM pg_settings
WHERE name IN ('archive_mode', 'archive_command');
```

```
      name       |  setting   | pending_restart
-----------------+------------+-----------------
 archive_command | (disabled) | f
 archive_mode    | off        | t
```

- `archive_command` is now in memory, but it still shows `(disabled)` because `archive_mode` is off.
- `archive_mode` shows `pending_restart = t`. The archiver process and WAL retention are decided at server start.

```bash
# On the host
docker restart <container>
```

### Check after restart

```sql
SHOW archive_mode;            -- on
SELECT pg_switch_wal();       -- 0/429F9FB0
SELECT archived_count, last_archived_wal, failed_count FROM pg_stat_archiver;
```

```
 archived_count | last_archived_wal | failed_count
----------------+-------------------+--------------
              0 |                   |            0
```

Querying immediately shows 0, because the archiver process copies files **asynchronously**. Three seconds later:

```
 archived_count |    last_archived_wal     |      last_archived_time       | failed_count
----------------+--------------------------+-------------------------------+--------------
              1 | 000000010000000000000042 | 2026-12-12 06:15:15.755581+00 |            0
```

```bash
ls -l /var/lib/postgresql/wal_archive
ls -alrt /var/lib/postgresql/data/pg_wal/archive_status
```

```
-rw-------    1 postgres postgres  16777216 Dec 12 06:15 000000010000000000000042
-rw-------    1 postgres postgres         0 Dec 12 06:15 000000010000000000000042.done
```

- `%p` is the path of the file to archive and `%f` is its file name.
- `test ! -f ... &&` makes sure a file with the same name is **never overwritten**. If the command fails, PostgreSQL keeps the segment and retries.
- In `archive_status/`, `.ready` means waiting to be archived and `.done` means archived. They are zero-byte marker files.
- `pg_switch_wal()` closed `...42` at about 10MB (`0x9F9FB0`), but archived segments are always 16MB.
- Segments `...39` to `...41` were closed while `archive_mode` was off, so they were never archived. This is why **PITR can only start from a base backup taken after archiving was enabled**.

## 6. Take a base backup

```bash
su -s /bin/bash postgres -c "$PGBIN/pg_basebackup -U supabase_admin \
   -D /var/lib/postgresql/backup/base_01 -Fp -X stream -c fast -P -v"
```

```
pg_basebackup: initiating base backup, waiting for checkpoint to complete
pg_basebackup: checkpoint completed
pg_basebackup: write-ahead log start point: 0/44000028 on timeline 1
pg_basebackup: starting background WAL receiver
pg_basebackup: created temporary replication slot "pg_basebackup_506"
434510/434510 kB (100%), 1/1 tablespace
pg_basebackup: write-ahead log end point: 0/44000120
pg_basebackup: waiting for background process to finish streaming ...
pg_basebackup: syncing data to disk ...
pg_basebackup: renaming backup_manifest.tmp to backup_manifest
pg_basebackup: base backup completed
```

| Option / log | Meaning |
|---|---|
| `-Fp` | Plain format: same layout as a data directory |
| `-X stream` | Receive the WAL generated during the backup over a separate connection |
| `-c fast` | Run the starting checkpoint immediately |
| `start point: 0/44000028` | WAL position where recovery starts. The server switched WAL files at backup start, so it begins right after the 40-byte header of `...44` |
| `temporary replication slot` | Keeps needed WAL from being removed during the backup. Dropped automatically when the connection ends |
| `434510 kB` | The whole cluster (about 424MB), including other databases and Supabase system schemas |
| `end point: 0/44000120` | Recovery must replay at least to here to be consistent. Only 248 bytes after the start because there were no writes |

```bash
B=/var/lib/postgresql/backup/base_01
cat $B/backup_label
ls $B/*.conf
du -sh $B
su -s /bin/bash postgres -c "$PGBIN/pg_verifybackup $B"
ls -l /var/lib/postgresql/wal_archive | tail -5
```

```
START WAL LOCATION: 0/44000028 (file 000000010000000000000044)
CHECKPOINT LOCATION: 0/44000080
BACKUP METHOD: streamed
BACKUP FROM: primary
START TIME: 2026-12-12 06:19:01 UTC
LABEL: pg_basebackup base backup
START TIMELINE: 1

base_01/pg_hba.conf   base_01/pg_ident.conf   base_01/postgresql.auto.conf   base_01/postgresql.conf
439.7M	/var/lib/postgresql/backup/base_01
backup successfully verified

-rw-------  16777216 Dec 12 06:15 000000010000000000000042
-rw-------  16777216 Dec 12 06:19 000000010000000000000043
-rw-------  16777216 Dec 12 06:19 000000010000000000000044
-rw-------       341 Dec 12 06:19 000000010000000000000044.00000028.backup
```

- `CHECKPOINT LOCATION` (`0x80`) is where the checkpoint record is. Replay starts from the position written in that record (`0x28`).
- PITR can only target a time after `START TIME`.
- The `postgresql.conf` and `pg_hba.conf` in the backup are the `initdb` defaults. The settings Supabase actually uses live in `/etc/postgresql/` and are not in the backup.
- The backup size (439.7M) is larger than the progress figure (424MB) because of one WAL segment (16MB) received with `-X stream`.
- `...43` was archived by the WAL switch at backup start and `...44` by the switch at backup end. The `.backup` file is a history file with the backup start and end positions.
- `pg_verifybackup` checks every file against the checksums in `backup_manifest`.

## 7. Work after the backup, and the "incident"

```sql
-- psql -U supabase_admin -d lab
CREATE TABLE pitr_log (
    id   serial PRIMARY KEY,
    note text,
    at   timestamptz DEFAULT clock_timestamp()
);
INSERT INTO pitr_log (note) VALUES ('1. normal work after backup');

SELECT count(*) FROM orders;                 -- A
SELECT pg_sleep(2);
SELECT clock_timestamp() AS target_time;     -- T
SELECT pg_sleep(2);

-- Incident: a DELETE meant for an archive table runs against orders
DELETE FROM orders WHERE created_at < now() - interval '180 days';

INSERT INTO pitr_log (note) VALUES ('2. work after the incident');
SELECT count(*) FROM orders;                 -- B

SELECT pg_switch_wal();
SELECT last_archived_wal, last_archived_time FROM pg_stat_archiver;
```

| Item | Value |
|---|---|
| A (rows before incident) | 2,000,000 |
| T (recovery target time) | `2026-12-12 06:23:10.663267+00` |
| Incident | `DELETE 1020047` |
| B (rows after incident) | 979,953 |
| `pg_switch_wal()` | `0/51417100` (closes `...51`) |

Archive status a little later:

```
    last_archived_wal     |      last_archived_time       | failed_count
--------------------------+-------------------------------+--------------
 000000010000000000000056 | 2026-12-12 06:24:12.441094+00 |            0
```

- **Why `pg_switch_wal()`**: recovery can only read WAL that is in the archive. If the incident is only in the current, still-open segment, WAL runs out before the target time and recovery fails. In production, `archive_timeout` or `pg_receivewal` narrows this gap.
- The DELETE generated about 100MB of WAL starting at `...45`.
- WAL kept growing to `...56` afterwards, most likely from autovacuum cleaning up a million dead tuples. It is after T, so recovery does not read it.

> **Another way to set the recovery target**
> Run `SELECT pg_create_restore_point('before_delete');` before a risky operation, then recover exactly to that point with `recovery_target_name = 'before_delete'`.

## 8. Prepare the recovery instance

Keep the base backup untouched and recover from a **copy**.

```bash
R=/var/lib/postgresql/pitr_restore
T='2026-12-12 06:23:10.663267+00'

cp -a /var/lib/postgresql/backup/base_01 $R

# Overwrite the initdb default config files in the backup with a minimal recovery config
cat > $R/postgresql.conf <<'EOF'
port = 5433
listen_addresses = ''
unix_socket_directories = '/tmp'
EOF

cat > $R/pg_hba.conf <<'EOF'
local all all trust
EOF

cat >> $R/postgresql.auto.conf <<EOF
# --- PITR restore settings ---
port = 5433
listen_addresses = ''
unix_socket_directories = '/tmp'
archive_mode = 'off'
restore_command = 'cp /var/lib/postgresql/wal_archive/%f %p'
recovery_target_time = '$T'
recovery_target_action = 'promote'
EOF

touch $R/recovery.signal
chown -R postgres:postgres $R
chmod 700 $R

cat $R/postgresql.auto.conf
```

```
# Do not edit this file manually!
# It will be overwritten by the ALTER SYSTEM command.
track_io_timing = 'on'
log_lock_waits = 'on'
archive_mode = 'on'
archive_command = 'test ! -f /var/lib/postgresql/wal_archive/%f && cp %p /var/lib/postgresql/wal_archive/%f'
# --- PITR restore settings ---
port = 5433
listen_addresses = ''
unix_socket_directories = '/tmp'
archive_mode = 'off'
restore_command = 'cp /var/lib/postgresql/wal_archive/%f %p'
recovery_target_time = '2026-12-12 06:23:10.663267+00'
recovery_target_action = 'promote'
```

- The top part was copied from the main instance: `track_io_timing` from scenario 1, `log_lock_waits` from scenario 3, and `archive_mode = 'on'` from step 5.
- `postgresql.auto.conf` is read last, and for duplicate settings **the lower line wins**. So the appended `archive_mode = 'off'` is the final value, and the recovery instance writes nothing to the main archive.
- `recovery_target_action = 'promote'` makes the server read-write as soon as the target is reached. With `'pause'`, it stops read-only so you can check, then continue with `SELECT pg_wal_replay_resume();`.

## 9. Start recovery and read the log

```bash
ls $R/recovery.signal
su -s /bin/bash postgres -c "$PGBIN/pg_ctl -D $R -l /var/lib/postgresql/pitr_restore.log start"
tail -n 40 /var/lib/postgresql/pitr_restore.log
```

The log right after `pg_ctl` returned:

```
LOG:  database system was interrupted; last known up at 2026-12-12 06:19:01 GMT
cp: can't stat '/var/lib/postgresql/wal_archive/00000002.history': No such file or directory
LOG:  starting backup recovery with redo LSN 0/44000028, checkpoint LSN 0/44000080, on timeline ID 1
LOG:  restored log file "000000010000000000000044" from archive
LOG:  starting point-in-time recovery to 2026-12-12 06:23:10.663267+00
LOG:  redo starts at 0/44000028
LOG:  restored log file "000000010000000000000045" from archive
LOG:  completed backup recovery with redo LSN 0/44000028 and end LSN 0/44000120
LOG:  consistent recovery state reached at 0/44000120
LOG:  database system is ready to accept read-only connections
```

The last line means recovery is **still in progress**. Thanks to `hot_standby` (on by default), the server accepts read-only connections during recovery, so `pg_ctl` printed `server started` before replay finished. Five seconds later:

```
LOG:  restored log file "000000010000000000000047" from archive
...
LOG:  restored log file "000000010000000000000050" from archive
LOG:  recovery stopping before commit of transaction 127402, time 2026-12-12 06:23:14.280802+00
LOG:  redo done at 0/5055ACB8 system usage: CPU: user: 0.38 s, system: 0.43 s, elapsed: 1.60 s
LOG:  last completed transaction was at log time 2026-12-12 06:23:09.279015+00
cp: can't stat '/var/lib/postgresql/wal_archive/00000002.history': No such file or directory
LOG:  selected new timeline ID: 2
cp: can't stat '/var/lib/postgresql/wal_archive/00000001.history': No such file or directory
LOG:  archive recovery complete
LOG:  checkpoint starting: end-of-recovery immediate wait
LOG:  checkpoint complete: wrote 14803 buffers (90.4%); ... lsn=0/5055ACB8, redo lsn=0/5055ACB8
LOG:  database system is ready to accept connections
```

| Log | Meaning |
|---|---|
| `last known up at 06:19:01` | `START TIME` from `backup_label`. To the server, it looks like a crash at that moment |
| `cp: can't stat '...history'` | Normal. Recovery probes for other timelines by asking for files that do not exist |
| `starting backup recovery with redo LSN ...` | The two positions from `backup_label` |
| `starting point-in-time recovery to ...` | T was picked up |
| `consistent recovery state reached at 0/44000120` | The backup `end point` from step 6. Data is consistent from here on |
| `recovery stopping before commit of transaction 127402` | **Stopped just before the commit of the incident DELETE**. Its commit time, 06:23:14.28, is after T |
| `redo done at 0/5055ACB8` | The stop point is inside `...50`. About 200MB of WAL replayed in 1.6 seconds |
| `last completed transaction ... 06:23:09.279` | The last transaction committed before T |
| `selected new timeline ID: 2` | A new timeline starts after promotion |
| `wrote 14803 buffers (90.4%)` | End-of-recovery checkpoint. The minimal config leaves `shared_buffers` at the 128MB default |

**Recovery compares commit times only.** The only WAL records with timestamps are commit and abort records. So recovery discards transactions **committed after T**, not work that started after T. The uncommitted DELETE's changes are in the WAL but are never applied.

**`last completed transaction` is not the INSERT in `lab`.** Row 1 of `pitr_log` has 06:23:08.47, but the log says 06:23:09.28. There is one WAL for the whole cluster, so commits from other databases or Supabase background jobs are mixed into the same WAL.

## 10. Check the recovery result

```bash
psql -h /tmp -p 5433 -U supabase_admin -d lab
```

```sql
SELECT pg_is_in_recovery();
SELECT count(*) FROM orders;
SELECT * FROM pitr_log;
SELECT timeline_id FROM pg_control_checkpoint();
```

```
 pg_is_in_recovery
-------------------
 f

  count
---------
 2000000

 id |            note             |              at
----+-----------------------------+-------------------------------
  1 | 1. normal work after backup | 2026-12-12 06:23:08.467975+00

 timeline_id
-------------
           2
```

| Location | `orders` rows | `pitr_log` | Timeline |
|---|---|---|---|
| Main (5432) | 979,953 | rows 1, 2 | 1 |
| Recovery instance (5433) | **2,000,000** | **row 1 only** | **2** |

Row 2 of `pitr_log` is missing. It is not just the incident that disappears: **every change after T** is gone. That is why we do not rewind the whole cluster and instead copy only the needed data back to the main instance.

## 11. Copy the deleted rows back to the main instance

On the recovery instance (5433):

```sql
CREATE TABLE orders_recovered AS SELECT * FROM orders;
-- SELECT 2000000
```

Move it to the main instance:

```bash
pg_dump -h /tmp -p 5433 -U supabase_admin -d lab -t orders_recovered \
  | psql -U supabase_admin -d lab
```

```
SET
...
 set_config
------------

SET
...
CREATE TABLE
ALTER TABLE
COPY 2000000
```

- `pg_dump` writes plain SQL from 5433 and `psql` runs it on the main instance through the pipe. No intermediate file.
- The data goes in with a single `COPY ... FROM stdin` statement rather than one INSERT per row, which is much faster. (`--inserts` outputs INSERT statements instead.)
- `set_config` clears `search_path`, and `ALTER TABLE` sets the owner.

On the main instance (5432), insert only the missing rows:

```sql
-- psql -U supabase_admin -d lab
BEGIN;
INSERT INTO orders
SELECT r.*
FROM orders_recovered r
WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = r.order_id);
-- INSERT 0 1020047

SELECT count(*) FROM orders;
-- 2000000

COMMIT;
DROP TABLE orders_recovered;
ANALYZE orders;
```

- 1,020,047 rows were inserted, the same number deleted in step 7, and the total is back to A (2,000,000).
- Because of `BEGIN`, a wrong count could have been undone with `ROLLBACK` without a trace.
- Selecting only "rows missing from main" by primary key keeps any rows added to main after the incident. In a real case, some rows may also have been **updated** after the incident, which needs a business decision.
- Deleting and re-inserting a million rows leaves bloat behind. Scenario 5 continues from here.

## 12. Clean up

```sql
-- psql -U supabase_admin -d lab
DROP TABLE pitr_log;
```

```bash
su -s /bin/bash postgres -c "$PGBIN/pg_ctl -D $R stop"
rm -rf /var/lib/postgresql/pitr_restore /var/lib/postgresql/pitr_restore.log
du -sh /var/lib/postgresql/backup /var/lib/postgresql/wal_archive
```

```
478.6M	/var/lib/postgresql/backup
736.0M	/var/lib/postgresql/wal_archive
```

Kept for scenario 6:

- The `local replication` line in `/etc/postgresql/pg_hba.conf`
- The base backup `base_01` and the WAL archive (about 46 files of 16MB)

When all labs are done, turn archiving off, restart the container, and delete the archive.

```sql
ALTER SYSTEM RESET archive_mode;
ALTER SYSTEM RESET archive_command;
```

---

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `invalid command \` in psql | A shell command such as `pg_restore` or `pg_dump` was run inside psql. Quit with `\q` and run it in the shell |
| `pg_basebackup: no pg_hba.conf entry for replication connection` | The `local replication` line from step 4 is missing or below another matching line |
| hba change has no effect | You edited the `pg_hba.conf` inside the data directory. Edit the file from `SHOW hba_file` |
| `pending_restart = f` after `ALTER SYSTEM` | Not reloaded yet. Run `SELECT pg_reload_conf();` and check again |
| `archived_count = 0` right after `pg_switch_wal()` | The archiver is asynchronous. Query again a few seconds later |
| `failed_count` keeps increasing | Archive path missing, or the `postgres` user cannot write to it. Check `docker logs` |
| `could not access the server configuration file` | No `postgresql.conf` in the recovery directory (environments where config files live only outside the data directory) |
| `data directory ... has invalid permissions` | `chmod 700 $R`, owned by `postgres` |
| `recovery ended before configured recovery target was reached` | WAL after the target time is not in the archive. `pg_switch_wal()` was skipped |
| `requested recovery stop point is before consistent recovery point` | T is earlier than the end of the base backup |
| Log ends at `ready to accept read-only connections` | Recovery is still running. Check the log again a few seconds later |
| `could not load library ...` | The copied `postgresql.auto.conf` loads a library. Append `shared_preload_libraries = ''` |

---

## Results

| Item | Value |
|---|---|
| `orders.dump` size / `orders` total size | 38.9 MB / 181 MB (table 123 MB) |
| `pg_dump` / `pg_restore -j 2` time | 6.2 s / 3.4 s |
| Base backup size | 439.7 MB (424 MB data + 16 MB WAL) |
| `backup_label` START WAL LOCATION | `0/44000028` (`...44`) |
| A / B | 2,000,000 / 979,953 (`DELETE 1020047`) |
| T (target time) | `2026-12-12 06:23:10.663267+00` |
| Recovery stop point | Before commit of transaction 127402, `0/5055ACB8` |
| WAL replay time | 1.6 s (`...44` to `...50`) |
| Recovery instance rows / timeline | 2,000,000 / 2 |
| Rows inserted back into main | 1,020,047 → total 2,000,000 |

## Key takeaways

| Topic | Summary |
|---|---|
| `pg_dump -Fc` | Table-level logical backup. Indexes as statements only, data compressed. A start-time snapshot that cannot be rolled forward |
| `pg_restore -j` | Parallel restore. Indexes and constraints on the same table run one at a time because of locks |
| Replication hba | `all` does not match `replication`. Find the file the server uses with `SHOW hba_file` |
| Applying settings | `ALTER SYSTEM` (file) → reload (memory) → some settings need a restart |
| WAL archiving | `archive_mode` + `archive_command`. Asynchronous, no overwrites, nothing from before it was enabled |
| `pg_basebackup` | Online physical backup. `backup_label` gives the recovery start position |
| PITR | Base backup + `recovery.signal` + `restore_command` + `recovery_target_*` |
| Commit time | Recovery discards transactions **committed** after T |
| Cluster-wide | One WAL per cluster. PITR takes every database back in time together |
| Restore on the side | Recover into a separate instance and copy out only the data you need |
| Timeline | Promotion starts a new timeline, so repeated recoveries from the same backup never mix histories |
