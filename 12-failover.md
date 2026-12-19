# 12. Failover and switchback

Promote the standby when the primary stops, rejoin the old primary, and return to the original layout.

## At a glance

```text
Start       supabase-db (primary, TL 7) ──▶ pg-standby (standby)
Failover    supabase-db (stopped)            pg-standby (primary, TL 8)    12-3, 12-4
Rejoin      supabase-db (standby) ◀───────── pg-standby (primary, TL 8)    12-6, 12-7
Switchback  supabase-db (primary, TL 9) ──▶ pg-standby (standby)           12-8, 12-9
```

| `repl_check` rows | Inserted on | Timeline |
|---|---|---|
| 1–5 | `supabase-db` | 7 |
| 34 `after failover` | `pg-standby` | 8 |
| 67 `after switchback` | `supabase-db` | 9 |

## 12-1. A connection string that finds the writable server

**Input**

```bash
mh() { docker exec -e PGPASSWORD=$PW pg-standby psql -X "host=pg-primary,pg-standby port=5432 dbname=postgres user=replicator target_session_attrs=read-write connect_timeout=3" -Atc "SELECT inet_server_addr(), pg_is_in_recovery()"; }
mh
docker network inspect pglab -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{println}}{{end}}'
```

**Output**

```text
172.19.0.2|f
pg-standby 172.19.0.3/16
supabase-db 172.19.0.2/16
```

**Explanation**

`target_session_attrs=read-write` tries the listed hosts in order and connects **only to a writable server**. Right now the first one, `pg-primary` (172.19.0.2), is the primary, so it connects immediately. This lets applications follow a failover without changing their settings (12-5).

## 12-2. Record before the failure

**Input**

```bash
P -c "INSERT INTO repl_check (note) VALUES ('before failover')" -c "SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn())"
sleep 1
S -c "SELECT pg_last_wal_replay_lsn()" -c "SELECT id, note FROM repl_check ORDER BY id"
```

**Output**

```text
INSERT 0 1
 pg_current_wal_lsn |     pg_walfile_name      
--------------------+--------------------------
 4/2813A9C0         | 000000070000000400000028
(1 row)

 pg_last_wal_replay_lsn 
------------------------
 4/2813A9C0
(1 row)

 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
  5 | before failover
(5 rows)
```

**Explanation**

The primary's current LSN and the standby's replayed LSN are both `4/2813A9C0`. The failure happens with the standby fully caught up.

## 12-3. Simulate a primary failure

**Input**

```bash
docker stop -t 60 supabase-db
S -d postgres -c "SELECT pg_is_in_recovery()" -c "SELECT status, sender_host FROM pg_stat_wal_receiver"
mh
```

**Output**

```text
supabase-db
 pg_is_in_recovery 
-------------------
 t
(1 row)

 status | sender_host 
--------+-------------
(0 rows)

psql: error: could not translate host name "pg-primary" to address: Name or service not known
connection to server at "pg-standby" (172.19.0.3), port 5432 failed: session is read-only
```

**Explanation**

- `docker stop` shuts PostgreSQL down cleanly (fast shutdown), sending the remaining WAL to the standby before stopping. That differs from `docker kill`, which is like losing power.
- The standby **does not promote itself** when the primary disappears. It stays in recovery, and the WAL receiver shows 0 rows because there is no connection.
- The connection string failed: `pg-primary` cannot be resolved because the container stopped, and `pg-standby` is still read-only.
- Whether to promote is decided by a person or an external tool such as Patroni. Promoting without confirming the primary is really dead can produce two primaries (split brain).

## 12-4. Promote the standby

**Input**

```bash
S -d postgres -c "SELECT pg_promote()" -c "SELECT pg_is_in_recovery()" -c "SELECT pg_walfile_name(pg_current_wal_lsn())"
docker exec pg-standby sh -c 'cd /var/lib/postgresql/data/pg_wal && ls *.history && cat $(ls *.history | tail -1)'
```

**Output**

```text
 pg_promote 
------------
 t
(1 row)

 pg_is_in_recovery 
-------------------
 f
(1 row)

     pg_walfile_name      
--------------------------
 000000080000000400000029
(1 row)

00000007.history
00000008.history
1	1/1F0000A0	no recovery target specified

2	1/200000A0	no recovery target specified

3	2/340000A0	no recovery target specified

4	2/350000A0	no recovery target specified

5	3/290000A0	no recovery target specified

6	3/2A0000A0	no recovery target specified

7	4/290000A0	no recovery target specified
```

**Explanation**

- `pg_promote()` waits for promotion to finish (up to 60 seconds) by default. Now `pg_is_in_recovery() = f`.
- The new WAL file name starts with `00000008...`: **the timeline went from 7 to 8.**
- `00000008.history` lists every branch point so far. Lines 1–6 are promotions and recoveries this server went through in earlier labs; the last line `7 4/290000A0` is this failover: "timeline 7 ends at `4/290000A0` and continues as 8".

## 12-5. Write to the new primary

**Input**

```bash
S -c "INSERT INTO repl_check (note) VALUES ('after failover')" -c "SELECT id, note FROM repl_check ORDER BY id"
mh
```

**Output**

```text
INSERT 0 1
 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
  5 | before failover
 34 | after failover
(6 rows)

172.19.0.3|f
```

**Explanation**

- Writes work on the new primary.
- The id jumped from 5 to 34. For performance, sequences log 32 values ahead in WAL, so a promoted server continues after the logged value. There is a gap but never a duplicate.
- Running the connection string from 12-1 unchanged now connects to `pg-standby` (172.19.0.3).

## 12-6. Prepare the old primary as a standby

**Input**

```bash
docker exec pg-standby sh -c 'echo "host replication replicator 0.0.0.0/0 scram-sha-256" >> /etc/postgresql/pg_hba.conf'
S -d postgres -c "SELECT pg_reload_conf()" -c "SELECT pg_create_physical_replication_slot('node1', true)"
docker run --rm --user postgres --volumes-from supabase-db --entrypoint bash $IMAGE -c "
  cd /var/lib/postgresql/data && touch standby.signal &&
  echo \"primary_conninfo = 'host=pg-standby port=5432 user=replicator password=$PW application_name=node1'\" >> postgresql.auto.conf &&
  echo \"primary_slot_name = 'node1'\" >> postgresql.auto.conf &&
  ls -l standby.signal && tail -3 postgresql.auto.conf"
```

**Output**

```text
 pg_reload_conf 
----------------
 t
(1 row)

 pg_create_physical_replication_slot 
-------------------------------------
 (node1,4/290000D8)
(1 row)

-rw-r--r--    1 postgres postgres         0 Dec 19 04:39 standby.signal
wal_log_hints = 'on'
primary_conninfo = 'host=pg-standby port=5432 user=replicator password=<PASSWORD> application_name=node1'
primary_slot_name = 'node1'
```

**Explanation**

- The new primary's (`pg-standby`) `pg_hba.conf` is the image default, so a replication rule is added, and slot `node1` is created for the old primary.
- The old primary needs `standby.signal` and `primary_conninfo` **before it starts**. Started as is, it would come up as a primary, accept writes on timeline 7, and the histories would diverge.
- `docker exec` does not work on a stopped container, so a throwaway container with the same volume edits the files. PostgreSQL does not run in it.
- If `postgresql.auto.conf` has the same setting more than once, the last line wins.

## 12-7. Start the old primary as a standby

**Input**

```bash
docker start supabase-db
wait_ready
A -d postgres -c "SELECT pg_is_in_recovery()" -c "SELECT status, sender_host, received_tli FROM pg_stat_wal_receiver"
S -d postgres -c "SELECT application_name, client_addr, state FROM pg_stat_replication"
A -c "SELECT id, note FROM repl_check ORDER BY id"
```

**Output**

```text
supabase-db
supabase-db: ready
 pg_is_in_recovery 
-------------------
 t
(1 row)

  status   | sender_host | received_tli 
-----------+-------------+--------------
 streaming | pg-standby  |            8
(1 row)

 application_name | client_addr |   state   
------------------+-------------+-----------
 node1            | 172.19.0.2  | streaming
(1 row)

 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
  5 | before failover
 34 | after failover
(6 rows)
```

**Explanation**

- The old primary comes up as a standby and follows `pg-standby`'s timeline 8 (`received_tli = 8`). On the new primary it shows as `node1`.
- It could attach without `pg_rewind` because it shut down cleanly in 12-3, so it had no WAL past the branch point. After an unclean stop like `docker kill`, it might need `pg_rewind` or a fresh base backup. `wal_log_hints` (10-2) is preparation for that case.
- In this state `supabase-db` is read-only, so Supabase services (auth, storage, etc.) cannot write. Running Supabase like this for real would require pointing the services at the new primary.

## 12-8. Switchback: make the original container primary again

**Input**

```bash
docker stop -t 60 pg-standby
A -d postgres -c "SELECT pg_promote()" -c "SELECT pg_is_in_recovery()" -c "SELECT pg_walfile_name(pg_current_wal_lsn())"
A -d postgres -c "ALTER SYSTEM RESET primary_conninfo" -c "ALTER SYSTEM RESET primary_slot_name" -c "SELECT pg_reload_conf()" \
  -c "SELECT pg_drop_replication_slot('standby1')" -c "SELECT pg_create_physical_replication_slot('standby1', true)"
P -c "INSERT INTO repl_check (note) VALUES ('after switchback')"
```

**Output**

```text
pg-standby
 pg_promote 
------------
 t
(1 row)

 pg_is_in_recovery 
-------------------
 f
(1 row)

     pg_walfile_name      
--------------------------
 00000009000000040000002A
(1 row)

ALTER SYSTEM
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 pg_drop_replication_slot 
--------------------------
 
(1 row)

 pg_create_physical_replication_slot 
-------------------------------------
 (standby1,4/2A0000D8)
(1 row)

INSERT 0 1
```

**Explanation**

- A planned role swap loses no data if you **cleanly stop the current primary, then promote the standby.**
- `supabase-db` became primary again, starting timeline 9.
- The standby connection settings are removed with `ALTER SYSTEM RESET`, including the lines appended by hand in 12-6.
- The stale pre-failover slot `standby1` is dropped and recreated to hold WAL immediately.

## 12-9. Make pg-standby a standby again

**Input**

```bash
docker run --rm --user postgres -v pg-standby-data:/var/lib/postgresql/data --entrypoint bash $IMAGE -c "
  touch /var/lib/postgresql/data/standby.signal &&
  grep -E 'primary_(conninfo|slot_name)|hot_standby_feedback' /var/lib/postgresql/data/postgresql.auto.conf"
docker start pg-standby
wait_ready pg-standby
sleep 2
S -d postgres -c "SELECT pg_is_in_recovery()" -c "SELECT status, sender_host, slot_name, received_tli FROM pg_stat_wal_receiver"
S -d postgres -c "SELECT pg_drop_replication_slot('node1')" -c "SELECT slot_name FROM pg_replication_slots"
```

**Output**

```text
primary_slot_name = 'standby1'
primary_conninfo = 'host=pg-primary port=5432 user=replicator password=<PASSWORD> application_name=standby1'
hot_standby_feedback = 'on'
pg-standby
pg-standby: ready
 pg_is_in_recovery 
-------------------
 t
(1 row)

  status   | sender_host | slot_name | received_tli 
-----------+-------------+-----------+--------------
 streaming | pg-primary  | standby1  |            9
(1 row)

 pg_drop_replication_slot 
--------------------------
 
(1 row)

 slot_name 
-----------
(0 rows)
```

**Explanation**

- `pg-standby`'s `postgresql.auto.conf` still has the standby settings from chapter 10. Ignored while it was primary, they apply again once `standby.signal` is created and it starts.
- It follows timeline 9 and streams through slot `standby1`.
- The `node1` slot created while it was primary is dropped; left behind, it would hold WAL even on a standby.

## 12-10. Final check

**Input**

```bash
A -c "SELECT application_name, state, sync_state FROM pg_stat_replication" -c "SELECT slot_name, active FROM pg_replication_slots"
S -c "SELECT id, note FROM repl_check ORDER BY id"
cd /root/supabase/docker && docker compose ps --format 'table {{.Service}}\t{{.Status}}'
```

**Output**

```text
 application_name |   state   | sync_state 
------------------+-----------+------------
 standby1         | streaming | async
(1 row)

 slot_name | active 
-----------+--------
 standby1  | t
(1 row)

 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
  5 | before failover
 34 | after failover
 67 | after switchback
(7 rows)

SERVICE     STATUS
realtime    Up 6 days (healthy)
auth        Up 6 days (healthy)
db          Up 9 seconds (healthy)
functions   Up 6 days (healthy)
api-gw      Up 6 days (healthy)
imgproxy    Up 6 days (healthy)
meta        Up 6 days (healthy)
supavisor   Up 6 days (healthy)
rest        Up 2 days (healthy)
storage     Up 6 days (healthy)
studio      Up 6 days (healthy)
```

**Explanation**

- Back to the original layout (primary `supabase-db`, standby `pg-standby`), with all rows inserted during failover and switchback present.
- All Supabase services are `healthy`. Only `db` shows `Up 9 seconds` because it was restarted in 12-7.
- The lab ends in this state. To clean up, run `bash /root/pg-handson/cleanup.sh`.

---

[Previous](11-replication-ops.md) | [Index](README.md)
