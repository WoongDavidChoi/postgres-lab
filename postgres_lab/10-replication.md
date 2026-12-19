# 10. Streaming replication setup

Build a standby container from the same image and have it receive the primary's changes in real time.

## At a glance

```text
Docker network pglab
 ┌──────────────────────────┐   WAL streaming   ┌──────────────────────────┐
 │ supabase-db (primary)    │ ────────────────▶ │ pg-standby (standby)     │
 │ alias pg-primary         │  role replicator  │ read-only                │
 │ 172.19.0.2               │  slot standby1    │ 172.19.0.3               │
 └──────────────────────────┘                   └──────────────────────────┘
```

| Prerequisite | Step |
|---|---|
| Turn on `hot_standby`, `wal_log_hints` | 10-2 |
| Replication role and `pg_hba.conf` rule | 10-3 |
| Replication slot, network between containers | 10-4 |
| Copy the data with `pg_basebackup -R` | 10-5 |
| Copy Supabase's config directory, fix ownership | 10-6 |

## 10-1. Check replication-related settings

**Input**

```bash
source resume.sh
A -c "SELECT name, setting, source, sourcefile FROM pg_settings WHERE name IN ('wal_level','max_wal_senders','max_replication_slots','hot_standby','wal_log_hints','max_slot_wal_keep_size') ORDER BY 1"
X grep -n 'hot_standby' /etc/postgresql-custom/wal-g.conf
```

**Output**

```text
Ready: supabase/postgres:17.6.1.136
          name          | setting |       source       |            sourcefile             
------------------------+---------+--------------------+-----------------------------------
 hot_standby            | off     | configuration file | /etc/postgresql-custom/wal-g.conf
 max_replication_slots  | 5       | configuration file | /etc/postgresql/postgresql.conf
 max_slot_wal_keep_size | 512     | configuration file | /etc/postgresql/postgresql.conf
 max_wal_senders        | 10      | configuration file | /etc/postgresql/postgresql.conf
 wal_level              | logical | configuration file | /etc/postgresql/postgresql.conf
 wal_log_hints          | off     | default            | 
(6 rows)

9:hot_standby = off
```

**Explanation**

- `hot_standby = off` comes from line 9 of Supabase's `wal-g.conf`. A standby built like this would **not accept even read connections.**
- `wal_log_hints = off` and there are no data checksums, so `pg_rewind` cannot be used. We turn it on in case the old primary needs to be rewound after a failover.
- `wal_level`, `max_wal_senders` and `max_replication_slots` are already enough for replication.
- `max_slot_wal_keep_size = 512` (MB) is the upper limit of WAL a slot can hold back (11-3).

## 10-2. Turn on hot_standby and wal_log_hints

**Input**

```bash
A -c "ALTER SYSTEM SET hot_standby = on" -c "ALTER SYSTEM SET wal_log_hints = on"
docker restart supabase-db
wait_ready
A -c "SHOW hot_standby" -c "SHOW wal_log_hints"
```

**Output**

```text
ALTER SYSTEM
ALTER SYSTEM
supabase-db
supabase-db: ready
 hot_standby 
-------------
 on
(1 row)

 wal_log_hints 
---------------
 on
(1 row)
```

**Explanation**

- `postgresql.auto.conf` is read after the config files, so `ALTER SYSTEM` values win.
- `hot_standby` has no effect on a primary, but `postgresql.auto.conf` is copied to the standby by `pg_basebackup`, so turning it on here applies it to the standby too.
- Both settings need a restart.

## 10-3. Replication role and access rule

**Input**

```bash
P -c "CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD '$PW'"
X sh -c 'echo "host replication replicator 0.0.0.0/0 scram-sha-256" >> /etc/postgresql/pg_hba.conf'
A -c "SELECT pg_reload_conf()" -c "SELECT line_number, type, database, user_name, address, auth_method FROM pg_hba_file_rules WHERE 'replication' = ANY(database)"
```

**Output**

```text
CREATE ROLE
 pg_reload_conf 
----------------
 t
(1 row)

 line_number | type  |   database    |    user_name     | address |  auth_method  
-------------+-------+---------------+------------------+---------+---------------
           1 | local | {replication} | {supabase_admin} |         | trust
          99 | host  | {replication} | {replicator}     | 0.0.0.0 | scram-sha-256
(2 rows)
```

**Explanation**

- A replication connection needs only the `REPLICATION` attribute, not superuser. Supabase's `postgres` has `CREATEROLE` and `REPLICATION`, so it could create this role. The password is masked as `<PASSWORD>` in the output.
- The existing rules allow replication only for `supabase_admin` over the socket (line 1). A TCP connection from another container needs a `host replication` rule, so line 99 was added.
- **`all` in the `database` column does not match replication connections.** They only look at lines that say `replication`.
- This file is outside the data directory and is lost if the container is recreated.

## 10-4. Replication slot and Docker network

**Input**

```bash
A -c "SELECT pg_create_physical_replication_slot('standby1', true)" -c "SELECT slot_name, slot_type, active, restart_lsn, wal_status FROM pg_replication_slots"
docker network create pglab
docker network connect --alias pg-primary pglab supabase-db
docker network inspect pglab -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{println}}{{end}}'
```

**Output**

```text
 pg_create_physical_replication_slot 
-------------------------------------
 (standby1,4/B000028)
(1 row)

 slot_name | slot_type | active | restart_lsn | wal_status 
-----------+-----------+--------+-------------+------------
 standby1  | physical  | f      | 4/B000028   | reserved
(1 row)

7d99ce8c8894859fe7881e2074204f77be5916d975d3ceaa67f67822b0cf3c1f
supabase-db 172.19.0.2/16
```

**Explanation**

- `pg_create_physical_replication_slot('standby1', true)`: the second argument `true` makes the slot hold WAL right away (`restart_lsn` is set immediately), so WAL produced before the standby attaches is not removed.
- Supabase's compose network is left alone; a new `pglab` network is created and `supabase-db` is attached to it with the alias `pg-primary`.

## 10-5. Build the standby data with pg_basebackup

**Input**

```bash
docker volume create pg-standby-data
docker run --rm --network pglab -v pg-standby-data:/var/lib/postgresql/data -e PGPASSWORD=$PW --entrypoint bash $IMAGE -c "
  pg_basebackup -h pg-primary -U replicator -D /var/lib/postgresql/data -X stream -S standby1 -R -c fast -v &&
  chown -R postgres:postgres /var/lib/postgresql/data && chmod 700 /var/lib/postgresql/data &&
  ls -l /var/lib/postgresql/data/standby.signal && grep primary_ /var/lib/postgresql/data/postgresql.auto.conf" 2>&1
```

**Output**

```text
pg-standby-data
pg_basebackup: initiating base backup, waiting for checkpoint to complete
pg_basebackup: checkpoint completed
pg_basebackup: write-ahead log start point: 4/C000028 on timeline 7
pg_basebackup: starting background WAL receiver
pg_basebackup: write-ahead log end point: 4/C000120
pg_basebackup: waiting for background process to finish streaming ...
pg_basebackup: syncing data to disk ...
pg_basebackup: renaming backup_manifest.tmp to backup_manifest
pg_basebackup: base backup completed
-rw-------    1 postgres postgres         0 Dec 19 04:38 /var/lib/postgresql/data/standby.signal
primary_conninfo = 'user=replicator password=<PASSWORD> channel_binding=prefer host=''pg-primary'' port=5432 sslmode=prefer sslnegotiation=postgres sslcompression=0 sslcertmode=allow sslsni=1 ssl_min_protocol_version=TLSv1.2 gssencmode=prefer krbsrvname=postgres gssdelegation=0 target_session_attrs=any load_balance_hosts=disable'
primary_slot_name = 'standby1'
```

**Explanation**

| `pg_basebackup` option | Meaning |
|---|---|
| `-h pg-primary -U replicator` | Connect over the network as the replication role |
| `-X stream` | Also receive WAL produced during the backup |
| `-S standby1` | Use the slot created in 10-4 |
| `-R` | Create `standby.signal` and write connection info to `postgresql.auto.conf` |
| `-c fast` | Checkpoint immediately |

- A throwaway container (`--rm`) takes the backup into the volume, then the data directory's owner and permissions (700) are fixed.
- The `primary_conninfo` written by `-R` contains the password in plain text. In production, use a `.pgpass` file. It lists every connection option including defaults, so it is long, and has no `application_name` (added in 10-7).

## 10-6. Start the standby container

**Input**

```bash
docker cp supabase-db:/etc/postgresql-custom /root/pg-handson/standby-custom
ls -ln /root/pg-handson/standby-custom | grep pgsodium
chown -R 100:101 /root/pg-handson/standby-custom
docker run -d --name pg-standby --network pglab \
  -v pg-standby-data:/var/lib/postgresql/data \
  -v /root/pg-handson/standby-custom:/etc/postgresql-custom \
  -e POSTGRES_PASSWORD=unused $IMAGE
wait_ready pg-standby
docker logs pg-standby 2>&1 | grep -E 'LOG|FATAL' | grep -v 'Peer authentication' | tail -8
```

**Output**

```text
-rw-r-----  1 0 0   64 Dec  4 15:16 pgsodium_root.key
c14f61f17b0f9a095041a9c5bb714917c055b4aff8a3079d552df29831e0ec3b
pg-standby: ready
 2026-12-19 04:38:25.064 UTC [41] LOG:  database system was interrupted; last known up at 2026-12-19 04:38:22 UTC
 2026-12-19 04:38:25.278 UTC [41] LOG:  starting backup recovery with redo LSN 4/C000028, checkpoint LSN 4/C000080, on timeline ID 7
 2026-12-19 04:38:25.279 UTC [41] LOG:  entering standby mode
 2026-12-19 04:38:25.281 UTC [41] LOG:  redo starts at 4/C000028
 2026-12-19 04:38:25.282 UTC [41] LOG:  completed backup recovery with redo LSN 4/C000028 and end LSN 4/C000120
 2026-12-19 04:38:25.282 UTC [41] LOG:  consistent recovery state reached at 4/C000120
 2026-12-19 04:38:25.282 UTC [1] LOG:  database system is ready to accept read-only connections
 2026-12-19 04:38:25.300 UTC [42] LOG:  started streaming WAL from primary at 4/D000000 on timeline 7
```

**Explanation**

- `pgsodium_root.key` copied with `docker cp` is owned by root (`0 0`). With mode 640, `postgres` in the container (uid 100) cannot read it, and the server exits right away with `FATAL: invalid secret key`. So the ownership is fixed with `chown -R 100:101` before starting.
- The standby log shows the sequence.

| Log line | Meaning |
|---|---|
| `entering standby mode` | `standby.signal` exists, so it acts as a standby instead of finishing recovery |
| `consistent recovery state reached` | The data is consistent |
| `ready to accept read-only connections` | `hot_standby = on`, so read connections are accepted |
| `started streaming WAL from primary at 4/D000000 on timeline 7` | Further WAL is received by streaming |

## 10-7. Check replication status

**Input**

```bash
S -d postgres -c "ALTER SYSTEM SET primary_conninfo = 'host=pg-primary port=5432 user=replicator password=$PW application_name=standby1'" -c "SELECT pg_reload_conf()"
sleep 2
A -c "SELECT application_name, client_addr, state, sync_state FROM pg_stat_replication" -c "SELECT slot_name, active, wal_status FROM pg_replication_slots"
S -c "SELECT pg_is_in_recovery()" -c "SELECT status, sender_host, slot_name FROM pg_stat_wal_receiver"
```

**Output**

```text
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 application_name | client_addr |   state   | sync_state 
------------------+-------------+-----------+------------
 standby1         | 172.19.0.3  | streaming | async
(1 row)

 slot_name | active | wal_status 
-----------+--------+------------
 standby1  | t      | reserved
(1 row)

 pg_is_in_recovery 
-------------------
 t
(1 row)

  status   | sender_host | slot_name 
-----------+-------------+-----------
 streaming | pg-primary  | standby1
(1 row)
```

**Explanation**

- On the standby, `application_name=standby1` is added to `primary_conninfo`. Since PostgreSQL 13 a reload is enough to reconnect. This name is used for synchronous replication (11-6).
- The primary's `pg_stat_replication` shows `standby1` as `streaming`, `async`, and the slot is `active`.
- The standby has `pg_is_in_recovery() = t`, and its WAL receiver is receiving from `pg-primary` through slot `standby1`.
- `ALTER SYSTEM` is not WAL-logged, so it runs on the standby and is not sent to the primary.

## 10-8. Write on the primary, read on the standby

**Input**

```bash
P -c "CREATE TABLE repl_check (id serial PRIMARY KEY, note text, at timestamptz DEFAULT now())" -c "INSERT INTO repl_check (note) VALUES ('first row')"
sleep 1
S -c "SELECT id, note FROM repl_check"
S -c "INSERT INTO repl_check (note) VALUES ('from standby')"
```

**Output**

```text
CREATE TABLE
INSERT 0 1
 id |   note    
----+-----------
  1 | first row
(1 row)

ERROR:  cannot execute INSERT in a read-only transaction
```

**Explanation**

- The table and row created on the primary are visible on the standby a second later.
- Writes on the standby are rejected with a `read-only transaction` error. A standby is used to spread read load.

---

[Previous](09-pitr.md) | [Index](README.md) | [Next](11-replication-ops.md)
