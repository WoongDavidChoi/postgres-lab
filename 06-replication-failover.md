# Scenario 6: Streaming Replication and Failover

We keep the Supabase PostgreSQL container used so far as the **primary**, start a second container from the same image, and build a **standby** with `pg_basebackup`.
This document records what was actually run and observed: replication status and lag, replication slots, Hot Standby query conflicts, synchronous replication, promoting the standby when the primary fails (failover), rejoining the old primary, and returning to the original layout (switchback).

## Lab Environment

| Item | Value |
|---|---|
| PostgreSQL | 17.6 |
| Image | `supabase/postgres:17.6.1.136` |
| Setup | Supabase self-hosted (docker compose) |
| Primary | `supabase-db` (existing container), alias `pg-primary` on the `pglab` network, `172.19.0.2` |
| Standby | `pg-standby` (new container), `172.19.0.3` |
| Docker network | `pglab` (new; the existing compose network is left untouched) |
| Superuser | `supabase_admin` |
| Lab user | `postgres` |
| Replication role | `replicator` |
| Lab DB / table | `lab` / `orders` (2 million rows) |

> **Ground rules for this scenario**
> - Marker rows for checking replication were inserted into `orders` with `customer_id = -1`, following the rule of reusing the earlier scenarios' tables. In production, use a dedicated table instead. ([Appendix B](#appendix-b-use-a-dedicated-check-table-in-production))
> - The load UPDATE uses `amount = amount`, so it generates WAL without changing values.
> - Pasting several lines inside a container once let an `exit` close the host SSH session as well. From then on, commands were run as **one-line `docker exec ... -c`** calls.
> - Section 13 (cleanup) was not run. The lab is left with the primary + standby layout.

### Terminals and variables

| Terminal | Purpose |
|---|---|
| Main terminal | `docker` commands, most queries |
| Second terminal | `\watch` monitoring, long-running sessions (holding a standby snapshot, waiting on sync replication) |

```bash
PRIMARY=supabase-db
IMAGE=$(docker inspect -f '{{.Config.Image}}' $PRIMARY)
echo $IMAGE
```

```
supabase/postgres:17.6.1.136
```

Set these variables again whenever you open a new shell.

---

## 0. Pre-checks

### 0-1. Data directory mounts

```bash
docker inspect -f '{{range .Mounts}}{{.Type}}  {{.Source}} -> {{.Destination}}{{println}}{{end}}' $PRIMARY
```

```
volume  /var/lib/docker/volumes/supabase_db-config/_data -> /etc/postgresql-custom
bind  /root/supabase/docker/volumes/db/webhooks.sql -> /docker-entrypoint-initdb.d/init-scripts/98-webhooks.sql
...
bind  /root/supabase/docker/volumes/db/data -> /var/lib/postgresql/data
```

- The data directory is a bind mount of a host path. Section 11 reuses it with `--volumes-from`.
- `/etc/postgresql-custom` is the named volume `supabase_db-config`, holding Supabase's extra config and key files.
- The other bind entries are init SQL scripts, which are skipped when the data directory already exists.

> **Compose caveat:** stopping the DB makes the dependent Supabase services (auth, rest, realtime, ...) log errors. Do not use `docker compose down` or `up --force-recreate` during the lab: recreating the container drops the `pg_hba.conf` change and the `pglab` network attachment.

### 0-2. Replication-related settings

```sql
SELECT name, setting, context
FROM pg_settings
WHERE name IN ('wal_level', 'max_wal_senders', 'max_replication_slots',
               'hot_standby', 'wal_keep_size', 'max_slot_wal_keep_size',
               'synchronous_standby_names', 'synchronous_commit',
               'wal_log_hints', 'data_checksums', 'listen_addresses')
ORDER BY name;
```

```
           name            | setting |  context
---------------------------+---------+------------
 data_checksums            | off     | internal
 hot_standby               | off     | postmaster
 listen_addresses          | *       | postmaster
 max_replication_slots     | 5       | postmaster
 max_slot_wal_keep_size    | 512     | sighup
 max_wal_senders           | 10      | postmaster
 synchronous_commit        | on      | user
 synchronous_standby_names |         | sighup
 wal_keep_size             | 0       | sighup
 wal_level                 | logical | postmaster
 wal_log_hints             | off     | postmaster
```

| Setting | Value | Verdict |
|---|---|---|
| `wal_level` | `logical` | `replica` or higher, so replication works |
| `max_wal_senders` / `max_replication_slots` | 10 / 5 | Enough |
| `hot_standby` | **`off`** | A standby built now would **refuse all connections** → turned on in 0-3 |
| `wal_log_hints` / `data_checksums` | **`off` / `off`** | `pg_rewind` impossible → `wal_log_hints` turned on in 0-3 |
| `max_slot_wal_keep_size` | `512` (MB) | Cap on WAL a slot can retain. Observed in section 7 |
| `wal_keep_size` | `0` | No extra WAL kept outside of slots |

### 0-3. Turn on hot_standby and wal_log_hints (supabase_admin)

`hot_standby` has no effect on a primary; it matters **on the server that will be a standby**. Setting it on the primary with `ALTER SYSTEM` puts it in `postgresql.auto.conf`, which `pg_basebackup` copies to the standby, and it also applies when the old primary later becomes a standby.

First check where the current values come from. If `source` is `command line`, it overrides `ALTER SYSTEM` and this approach will not work.

```sql
SELECT name, setting, source, sourcefile, sourceline
FROM pg_settings
WHERE name IN ('hot_standby', 'wal_log_hints');

SELECT slot_name, slot_type, active FROM pg_replication_slots;

ALTER SYSTEM SET hot_standby = on;
ALTER SYSTEM SET wal_log_hints = on;
```

```
     name      | setting |       source       |            sourcefile             | sourceline
---------------+---------+--------------------+-----------------------------------+------------
 hot_standby   | off     | configuration file | /etc/postgresql-custom/wal-g.conf |          9
 wal_log_hints | off     | default            |                                   |

 slot_name | slot_type | active
-----------+-----------+--------
(0 rows)

ALTER SYSTEM
ALTER SYSTEM
```

- `hot_standby = off` comes from line 9 of `wal-g.conf`. Because it is a config-file value, `postgresql.auto.conf` (read last) wins.
- There are no existing replication slots.

The standby will copy this directory as-is, so `wal-g.conf` was inspected too.

```bash
docker exec $PRIMARY cat /etc/postgresql-custom/wal-g.conf
```

```
# - Archiving -
#archive_mode = on
#archive_command = '/usr/bin/admin-mgr wal-push %p >> /var/log/wal-g/wal-push.log 2>&1'
#archive_timeout = 120

# - Hot Standby -
hot_standby = off

# - Recovery Target -
#recovery_target_action = 'promote'
...
#recovery_target_timeline = 'current'

#restore_command = '/usr/bin/admin-mgr wal-fetch %f %p >> /var/log/wal-g/wal-fetch.log 2>&1'
```

- The only active line is `hot_standby = off`.
- `restore_command` is commented out, so the standby receives WAL by streaming only.
- `recovery_target_timeline = 'current'` is commented out, so the default `latest` applies. Following a new timeline after failover requires `latest`.

Restart; both settings are `postmaster`-level.

```bash
docker restart $PRIMARY
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SHOW hot_standby;" -c "SHOW wal_log_hints;"
```

```
supabase-db
psql: error: connection to server on socket "/run/postgresql/.s.PGSQL.5432" failed: No such file or directory
	Is the server running locally and accepting connections on that socket?
```

`docker restart` returns as soon as the container starts, but PostgreSQL needs more time before it creates its socket. psql ran before the server was up. From here on, check with `pg_isready` first.

```bash
docker ps --filter name=supabase-db --format '{{.Names}}  {{.Status}}'
docker exec $PRIMARY pg_isready
```

```
supabase-db  Up About a minute (healthy)
/run/postgresql:5432 - accepting connections
```

```
 hot_standby
-------------
 on

 wal_log_hints
---------------
 on
```

> With `wal_log_hints = on`, the first change to a page after a checkpoint writes a full-page image (FPI) even if only hint bits changed. WAL grows, but `pg_rewind` can tell which blocks changed. It only helps if it is **on before the divergence**.

---

## 1. Replication Role and pg_hba.conf

### 1-1. Replication role

```sql
-- lab=> (run as the postgres role)
CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD 'replpass';
\du replicator
```

```
CREATE ROLE
      List of roles
 Role name  | Attributes
------------+-------------
 replicator | Replication
```

A replication connection needs only the `REPLICATION` attribute, not superuser. Supabase's `postgres` role is not a superuser but has `CREATEROLE` and `REPLICATION`, so it could create this role. (Since PG 16, a role can grant `REPLICATION` only if it has it.)

### 1-2. HBA rule

`pg_hba_file_rules` is readable only by superusers by default.

```sql
SHOW hba_file;

SELECT line_number, type, database, user_name, address, auth_method, error
FROM pg_hba_file_rules
WHERE 'replication' = ANY(database);
```

```
          hba_file
-----------------------------
 /etc/postgresql/pg_hba.conf

 line_number | type  |   database    |    user_name     | address | auth_method | error
-------------+-------+---------------+------------------+---------+-------------+-------
           1 | local | {replication} | {supabase_admin} |         | trust       |
```

The existing rule only allows `supabase_admin` over the Unix socket (`local`). For `replicator` to connect over TCP from another container, a `host` rule is needed.

> **Key point:** `all` in the `database` column **does not match replication connections**. Replication connections only match lines that say `replication`.

```bash
# inside the container (root)
HBA=/etc/postgresql/pg_hba.conf
echo "host replication replicator 0.0.0.0/0 scram-sha-256" >> $HBA
tail -3 $HBA
psql -U supabase_admin -d postgres -c 'SELECT pg_reload_conf();'
```

```
# IPv6 external connections
host  all  all  ::0/0     scram-sha-256
host replication replicator 0.0.0.0/0 scram-sha-256
 pg_reload_conf
----------------
 t
```

Check again:

```
 line_number | type  |   database    |    user_name     | address |  auth_method  | error
-------------+-------+---------------+------------------+---------+---------------+-------
           1 | local | {replication} | {supabase_admin} |         | trust         |
          99 | host  | {replication} | {replicator}     | 0.0.0.0 | scram-sha-256 |
```

> `hba_file` lives outside the data directory (`/etc/postgresql/`), so `pg_basebackup` does not copy it, and it is lost if the container is recreated. (It survives `docker stop/start`.)

---

## 2. Replication Slot

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres \
  -c "SELECT pg_create_physical_replication_slot('standby1');" \
  -c "SELECT slot_name, slot_type, active, restart_lsn, wal_status FROM pg_replication_slots;"
```

```
 pg_create_physical_replication_slot
-------------------------------------
 (standby1,)

 slot_name | slot_type | active | restart_lsn | wal_status
-----------+-----------+--------+-------------+------------
 standby1  | physical  | f      |             |
```

Without the second argument (`immediately_reserve`), it defaults to `false`, so the slot **does not retain WAL yet**. `restart_lsn` is set when a standby first connects. To reserve immediately, use `pg_create_physical_replication_slot('standby1', true)` (done in section 12).

---

## 3. Docker Network

```bash
docker network create pglab
docker network connect --alias pg-primary pglab $PRIMARY
docker network inspect pglab -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{println}}{{end}}'
```

```
5d169149702543a457a151cfac57a8d71bf1328101fe03dcc7b16251e371962d
supabase-db 172.19.0.2/16
```

| Network | Range | Purpose |
|---|---|---|
| Existing compose network | `172.18.0.x` | Talking to Supabase services (unchanged) |
| `pglab` | `172.19.0.x` | Talking to the standby, alias `pg-primary` |

---

## 4. Building the Standby with pg_basebackup

### 4-1. Base backup

```bash
docker volume create pg-standby-data

docker run --rm --network pglab \
  -v pg-standby-data:/var/lib/postgresql/data \
  -e PGPASSWORD=replpass \
  --entrypoint bash $IMAGE -c "
    pg_basebackup -h pg-primary -U replicator \
      -D /var/lib/postgresql/data \
      -X stream -S standby1 -R -P &&
    chown -R postgres:postgres /var/lib/postgresql/data &&
    chmod 700 /var/lib/postgresql/data"
```

```
pg-standby-data
waiting for checkpoint
235398/434520 kB (54%), 0/1 tablespace
434531/434531 kB (100%), 0/1 tablespace
434531/434531 kB (100%), 1/1 tablespace
```

| Option | Meaning |
|---|---|
| `-X stream` | Also receive the WAL generated during the backup over a separate connection |
| `-S standby1` | Use the slot from section 2 |
| `-R` | Create `standby.signal` and write `primary_conninfo` and `primary_slot_name` into `postgresql.auto.conf` |
| `-P` | Progress |

- `waiting for checkpoint`: the backup asks the primary for a checkpoint to fix its start point. The default spread checkpoint can be slow; `-c fast` shortens it.
- About 424 MB: the whole cluster was copied, including `postgres`, `_supabase`, and others besides `lab`.

What `-R` wrote, and the slot status:

```
-rw-------    1 postgres postgres         0 Dec 14 02:25 /var/lib/postgresql/data/standby.signal
primary_conninfo = 'user=replicator password=replpass channel_binding=prefer host=''pg-primary'' port=5432 sslmode=prefer ... target_session_attrs=any load_balance_hosts=disable'
primary_slot_name = 'standby1'
```

```
 slot_name | active | restart_lsn | wal_status
-----------+--------+-------------+------------
 standby1  | f      | 0/E3000000  | reserved
```

- `primary_conninfo` is long because libpq writes out every connection option, defaults included. `host=''pg-primary''` is quote escaping.
- The password is stored in plain text. Production setups use `.pgpass`.
- There is no `application_name`; it is added in 4-5.
- The slot now has a `restart_lsn` and is `reserved`.

### 4-2. Copy the Supabase config directory

```bash
docker cp $PRIMARY:/etc/postgresql-custom ./standby-custom
ls ./standby-custom
```

```
Successfully copied 40.4kB to /root/standby-custom
conf.d  extension-custom-scripts  pgsodium_root.key  read-replica.conf  supautils.conf  wal-g.conf
```

### 4-3. Start the standby (first attempt fails)

```bash
docker run -d --name pg-standby --network pglab \
  -v pg-standby-data:/var/lib/postgresql/data \
  -v "$PWD/standby-custom":/etc/postgresql-custom \
  -e POSTGRES_PASSWORD=unused \
  $IMAGE
docker logs -f pg-standby
```

```
PostgreSQL Database directory appears to contain a database; Skipping initialization

 LOG:  pgaudit extension initialized
cat: can't open '/etc/postgresql-custom/pgsodium_root.key': Permission denied
 FATAL:  invalid secret key
 LOG:  database system is shut down
```

> **Troubleshooting: `pgsodium_root.key: Permission denied` → `FATAL: invalid secret key`**
> `docker cp` copies files as root on the host. Supabase loads `pgsodium` through `shared_preload_libraries`, and it reads this key file (mode `640`) at startup. The `postgres` user inside the container could not read it, so the server stopped immediately.

Compare owners of the original and the copy. Re-copying with `docker cp -a` did not preserve ownership in this environment.

```bash
docker exec $PRIMARY ls -ln /etc/postgresql-custom
rm -rf ./standby-custom
docker cp -a $PRIMARY:/etc/postgresql-custom ./standby-custom
ls -ln ./standby-custom
```

```
-rw-r-----    1 100      101             64 Dec  4 23:16 pgsodium_root.key      ← original (100:101 = postgres)
-rw-r-----  1 0 0   64 Dec  4 15:16 pgsodium_root.key                          ← copy (root)
```

Change the owner directly:

```bash
chown -R 100:101 ./standby-custom
ls -ln ./standby-custom
```

```
drwxr-xr-x  2 100 101  132 Dec  4 15:16 conf.d
drwxr-xr-x 11 100 101  191 Dec  4 15:16 extension-custom-scripts
-rw-r-----  1 100 101   64 Dec  4 15:16 pgsodium_root.key
-rw-r--r--  1 100 101  218 Jun 15 05:47 read-replica.conf
-rw-r--r--  1 100 101 4947 Jun 15 05:49 supautils.conf
-rw-r--r--  1 100 101  463 Jun 15 05:47 wal-g.conf
```

### 4-4. Start the standby (success)

The loop stops early if the container dies.

```bash
docker start pg-standby
for i in $(seq 1 30); do
  docker exec pg-standby pg_isready -q 2>/dev/null && { echo ready; break; }
  [ "$(docker inspect -f '{{.State.Running}}' pg-standby)" = "false" ] && { echo "container exited"; break; }
  sleep 1
done
docker logs --tail 10 pg-standby
```

```
pg-standby
ready
 LOG:  starting backup recovery with redo LSN 0/E3000058, checkpoint LSN 0/E30000B0, on timeline ID 1
 LOG:  entering standby mode
 LOG:  redo starts at 0/E3000058
 LOG:  completed backup recovery with redo LSN 0/E3000058 and end LSN 0/E3000150
 LOG:  consistent recovery state reached at 0/E3000150
 LOG:  database system is ready to accept read-only connections
 LOG:  started streaming WAL from primary at 0/E4000000 on timeline 1
 root@root FATAL:  Peer authentication failed for user "root"
```

| Log line | Meaning |
|---|---|
| `starting backup recovery with redo LSN 0/E3000058` | Replay WAL from the checkpoint taken at backup start |
| `entering standby mode` | `standby.signal` exists, so recovery never ends; the server runs as a standby |
| `completed backup recovery ... end LSN 0/E3000150` | Replayed the changes made during the backup |
| `consistent recovery state reached` | Data is consistent; reads are possible from here |
| `ready to accept read-only connections` | Reads are allowed because `hot_standby = on` (this line would be missing without 0-3) |
| `started streaming WAL from primary at 0/E4000000` | Now streaming WAL. Starts at the segment after the slot's `restart_lsn` (`0/E3000000`) |
| `Peer authentication failed for user "root"` | `pg_isready` tried to connect as root. The server responded, so `pg_isready` counts it as up. Ignore |

### 4-5. Check the standby and give it a name

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres \
  -c "SELECT pg_is_in_recovery();" \
  -c "SELECT status, sender_host, slot_name FROM pg_stat_wal_receiver;"

docker exec -it pg-standby psql -U supabase_admin -d postgres \
  -c "ALTER SYSTEM SET primary_conninfo = 'host=pg-primary port=5432 user=replicator password=replpass application_name=standby1';" \
  -c "SELECT pg_reload_conf();"
```

```
 pg_is_in_recovery
-------------------
 t

  status   | sender_host | slot_name
-----------+-------------+-----------
 streaming | pg-primary  | standby1

ALTER SYSTEM
 pg_reload_conf
----------------
 t
```

- `ALTER SYSTEM` works on a standby because it is not WAL-logged; it only edits that server's `postgresql.auto.conf`. Likewise, `ALTER SYSTEM` on the primary is not replicated to the standby.
- Since PG 13, `primary_conninfo` changes on reload, and the WAL receiver reconnects with the new settings.

---

## 5. Checking Replication Status

### 5-1. On the primary

```sql
SELECT pid, application_name, client_addr, state, sync_state FROM pg_stat_replication;
SELECT slot_name, active, active_pid, restart_lsn, wal_status FROM pg_replication_slots;
```

```
 pid  | application_name | client_addr |   state   | sync_state
------+------------------+-------------+-----------+------------
 1388 | standby1         | 172.19.0.3  | streaming | async

 slot_name | active | active_pid | restart_lsn | wal_status
-----------+--------+------------+-------------+------------
 standby1  | t      |       1388 | 0/E4001A28  | reserved
```

| Column | Meaning |
|---|---|
| `state` | `streaming` is normal; `catchup` while catching up |
| `sync_state` | `async` / `sync` / `potential` / `quorum` |
| `sent_lsn` / `write_lsn` / `flush_lsn` / `replay_lsn` | Sent / written to OS on the standby / flushed to disk / replayed |
| `*_lag` | Time taken to reach each stage. Becomes NULL shortly after writes stop |

The slot's `active_pid` matches `pg_stat_replication.pid`, and `restart_lsn` has moved forward as the standby received WAL.

### 5-2. Compare data

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "SELECT count(*), max(order_id) FROM orders;"
docker exec -it pg-standby psql -U postgres -d lab -c "SELECT count(*), max(order_id) FROM orders;"
```

```
  count  |   max
---------+---------
 2000000 | 2000000      ← primary

  count  |   max
---------+---------
 2000000 | 2000000      ← standby
```

---

## 6. Replication in Action

### 6-1. Write on the primary, read on the standby

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'REPL_TEST', 0, now()) RETURNING order_id;"
docker exec -it pg-standby psql -U postgres -d lab -c "SELECT * FROM orders WHERE customer_id = -1;"
```

```
 order_id
----------
  2000001
INSERT 0 1

 order_id | customer_id |  status   | amount |         created_at
----------+-------------+-----------+--------+----------------------------
  2000001 |          -1 | REPL_TEST |   0.00 | 2026-12-14 02:35:19.054219
```

### 6-2. Try to write on the standby

```bash
docker exec -it pg-standby psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status) VALUES (-1, 'FAIL');"
```

```
ERROR:  cannot execute INSERT in a read-only transaction
```

A standby is a server in recovery, so every transaction is read-only. Data changes only through WAL from the primary. ([Appendix A-3](#a-3-hot-standby))

### 6-3. Watching lag under write load

Load script:

```bash
docker exec $PRIMARY sh -c 'printf "%s\n" "\\set id random(1, 2000000)" "UPDATE orders SET amount = amount WHERE order_id = :id;" > /tmp/write.sql && cat /tmp/write.sql'
```

```
\set id random(1, 2000000)
UPDATE orders SET amount = amount WHERE order_id = :id;
```

Monitor from the second terminal.

> **Note:** `psql -c "SELECT ..." -c '\watch 1'` fails with `\watch cannot be used with an empty query`, because the first `-c` clears the buffer after running. Connect with psql and append `\watch 1` to the query instead.

```sql
-- docker exec -it supabase-db psql -U supabase_admin -d postgres
SELECT application_name, state, pg_current_wal_lsn() AS current_lsn, replay_lsn,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS replay_gap,
       write_lag, flush_lag, replay_lag
FROM pg_stat_replication
\watch 1
```

Before load:

```
 application_name |   state   | current_lsn | replay_lsn | replay_gap |    write_lag    |    flush_lag    |   replay_lag
------------------+-----------+-------------+------------+------------+-----------------+-----------------+-----------------
 standby1         | streaming | 0/E40072C0  | 0/E40072C0 | 0 bytes    | 00:00:00.000404 | 00:00:00.001155 | 00:00:00.001391
```

60 seconds of load from the main terminal:

```bash
docker exec $PRIMARY pgbench -U postgres -n -c 4 -T 60 -f /tmp/write.sql lab
```

During load:

```
 current_lsn | replay_lsn | replay_gap |    write_lag    |    flush_lag    |   replay_lag
-------------+------------+------------+-----------------+-----------------+-----------------
 0/EFAE5B98  | 0/EFAE59E0 | 440 bytes  | 00:00:00.000071 | 00:00:00.000549 | 00:00:00.000567
 0/EFC883A8  | 0/EFC882D0 | 216 bytes  | 00:00:00.000208 | 00:00:00.000684 | 00:00:00.000684
 0/EFDC4EF0  | 0/EFDC48D0 | 1568 bytes | 00:00:00.000275 | 00:00:00.000951 | 00:00:00.000951
```

pgbench result:

```
number of transactions actually processed: 219160
latency average = 1.095 ms
tps = 3653.789781 (without initial connection time)
```

| Observation | Interpretation |
|---|---|
| `replay_gap` a few hundred to ~1,500 bytes | Even at MB/s write rates, the standby keeps up almost in real time |
| `write ≤ flush ≤ replay` | WAL is processed in that order. Same host, so all under 1 ms |
| LSN `0/E40072C0` → `0/EFDC4EF0` (~30 s) | About 190 MB of WAL with no value changes, because the first change to each page after a checkpoint writes a full-page image (FPI); `wal_log_hints` adds to it |
| LSN creeps up even with no load | WAL from Supabase background jobs (pg_cron, etc.) |
| 3,654 tps, 1.1 ms | About 12× slower than scenario 1's PK reads (~43,868 tps). Each commit waits for a WAL fsync. Async replication adds almost no cost |

### 6-4. Pausing replay to create lag

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_wal_replay_pause();" -c "SELECT pg_get_wal_replay_pause_state();"
```

```
 pg_wal_replay_pause
---------------------


 pg_get_wal_replay_pause_state
-------------------------------
 paused
```

| State | Meaning |
|---|---|
| `not paused` | Replaying normally |
| `pause requested` | Request received; finishing the record in progress |
| `paused` | Fully paused. WAL is still received |

Write on the primary and look at the standby:

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'WHILE_PAUSED', 0, now());"
docker exec -it pg-standby psql -U postgres -d lab \
  -c "SELECT status FROM orders WHERE customer_id = -1;" \
  -c "SELECT pg_last_wal_receive_lsn() AS receive_lsn, pg_last_wal_replay_lsn() AS replay_lsn, pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()) AS not_applied_bytes;"
```

```
  status
-----------
 REPL_TEST

 receive_lsn | replay_lsn | not_applied_bytes
-------------+------------+-------------------
 0/F2187D40  | 0/F2184378 |             14792
```

As seen from the primary:

```
  sent_lsn  | write_lsn  | flush_lsn  | replay_lsn |   replay_lag
------------+------------+------------+------------+-----------------
 0/F2188170 | 0/F2188170 | 0/F2188170 | 0/F2184378 | 00:02:45.076504
```

Resume:

```bash
docker exec -it pg-standby psql -U supabase_admin -d lab -c "SELECT pg_wal_replay_resume();" -c "SELECT status FROM orders WHERE customer_id = -1;"
```

```
    status
--------------
 REPL_TEST
 WHILE_PAUSED
```

> **Key point:** "received" (write/flush) and "applied" (replay) are different. For data loss, `flush_lsn` matters: if the primary died now, the WAL is on the standby's disk and promotion would recover it. For how fresh standby reads are, look at `replay_lsn` and `replay_lag`. In the state above, reading the standby would show data from 2 minutes 45 seconds ago.

---

## 7. A Replication Slot Holding WAL

Stop the standby and take a baseline:

```bash
docker stop pg-standby
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT slot_name, active, wal_status, pg_size_pretty(safe_wal_size) AS safe_wal_size, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal FROM pg_replication_slots;"
```

```
 slot_name | active | wal_status | safe_wal_size | retained_wal
-----------+--------+------------+---------------+--------------
 standby1  | f      | reserved   | 526 MB        | 96 bytes
```

`safe_wal_size` is how much more WAL can be written before the slot is at risk. It is computed on 16 MB segment boundaries, so it shows slightly more than the 512 MB cap.

Section 6-3 produced about 190 MB in 30 seconds, so the load runs for only **10 seconds** to stay under the cap.

```bash
docker exec $PRIMARY pgbench -U postgres -n -c 4 -T 10 -f /tmp/write.sql lab
```

```
number of transactions actually processed: 32215
latency average = 1.239 ms
tps = 3228.866336 (without initial connection time)
```

```
 slot_name | active | wal_status | safe_wal_size | retained_wal
-----------+--------+------------+---------------+--------------
 standby1  | f      | reserved   | 390 MB        | 136 MB
```

| Item | Before load | After 10 s of load |
|---|---|---|
| `retained_wal` | 96 bytes | **136 MB** |
| `safe_wal_size` | 526 MB | **390 MB** |

| `wal_status` | Meaning |
|---|---|
| `reserved` | Within `max_wal_size` |
| `extended` | Beyond that, but kept because of the slot |
| `unreserved` | Over `max_slot_wal_keep_size`; may be removed at the next checkpoint |
| `lost` | Already removed. This standby must be rebuilt |

About 40 more seconds of the same load would have exceeded the 512 MB cap. With the cap at `-1` (unlimited), the primary's disk would keep filling while the standby is gone.

Start the standby again:

```bash
docker start pg-standby
docker exec -it $PRIMARY psql -U supabase_admin -d postgres \
  -c "SELECT application_name, state, replay_lag FROM pg_stat_replication;" \
  -c "SELECT slot_name, active, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal FROM pg_replication_slots;"
```

```
 application_name |   state   |   replay_lag
------------------+-----------+-----------------
 standby1         | streaming | 00:00:00.004414

 slot_name | active | retained_wal
-----------+--------+--------------
 standby1  | t      | 0 bytes
```

The standby caught up on 136 MB within seconds and the slot released the WAL. Without the slot, the returning standby could have failed with `requested WAL segment ... has already been removed`. ([Appendix A-1](#a-1-replication-slots))

---

## 8. Hot Standby Query Conflicts

### 8-1. Reproducing a conflict (`hot_standby_feedback = off`)

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SHOW max_standby_streaming_delay;" -c "SHOW hot_standby_feedback;"
```

```
 max_standby_streaming_delay
-----------------------------
 30s

 hot_standby_feedback
----------------------
 off
```

In the second terminal, take a snapshot on the standby and hold it:

```sql
-- docker exec -it pg-standby psql -U postgres -d lab
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM orders;
SELECT pg_sleep(120);
```

In the main terminal, create dead tuples on the primary and VACUUM:

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "UPDATE orders SET amount = amount WHERE order_id <= 200000;" -c "VACUUM orders;"
```

```
UPDATE 200000
VACUUM
```

About 30 seconds later on the standby:

```
BEGIN
  count
---------
 2000002

ERROR:  canceling statement due to conflict with recovery
DETAIL:  User query might have needed to see row versions that must be removed.
```

```sql
ROLLBACK;
SELECT datname, confl_snapshot, confl_lock FROM pg_stat_database_conflicts WHERE datname = 'lab';
```

```
 datname | confl_snapshot | confl_lock
---------+----------------+------------
 lab     |              1 |          0
```

| Step | What happened |
|---|---|
| 1 | The standby session took a snapshot from before the UPDATE, so it must see the old row versions |
| 2 | VACUUM on the primary removed those old versions, and the cleanup WAL reached the standby |
| 3 | Replaying it would remove rows the session needs, so the standby delayed replay and waited |
| 4 | After `max_standby_streaming_delay` (30 s), replay won and the query was canceled |

- The canceled query was not `count(*)` but `pg_sleep`, which used the same snapshot.
- The `lab=!>` prompt means the transaction was aborted by an error; nothing but `ROLLBACK` will run.
- `confl_snapshot` counts snapshot conflicts; `confl_lock` counts cancellations caused by strong locks on the primary (e.g., `ALTER TABLE`).

### 8-2. Preventing it with hot_standby_feedback

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "ALTER SYSTEM SET hot_standby_feedback = on;" -c "SELECT pg_reload_conf();" -c "SHOW hot_standby_feedback;"
```

```
ALTER SYSTEM
 pg_reload_conf
----------------
 t

 hot_standby_feedback
----------------------
 off
```

> `pg_reload_conf()` only sends SIGHUP and returns immediately. Each session rereads the config when it starts its next command, so a `SHOW` right after it in the same session can still show the old value. A new session shows `on`.

Repeat 8-1. While the standby session is in `pg_sleep(120)`, look at the primary:

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT application_name, backend_xmin FROM pg_stat_replication;" -c "SELECT slot_name, xmin FROM pg_replication_slots;"
```

```
 application_name | backend_xmin
------------------+--------------
 standby1         |

 slot_name |  xmin
-----------+--------
 standby1  | 412303
```

With slot-based replication, the xmin sent by the standby is recorded **in the slot**, not on the walsender. That is why `backend_xmin` is empty and the slot's `xmin` has the value.

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "UPDATE orders SET amount = amount WHERE order_id <= 200000;" -c "VACUUM (VERBOSE) orders;"
```

```
UPDATE 200000
INFO:  finished vacuuming "lab.public.orders": index scans: 0
pages: 0 removed, 17513 remain, 17252 scanned (98.51% of total)
tuples: 0 removed, 2197132 remain, 200000 are dead but not yet removable
removable cutoff: 412303, which was 7 XIDs old when operation ended
...
WAL usage: 3 records, 3 full page images, 21107 bytes
```

The standby session ran the full 120 seconds:

```
 pg_sleep
----------


lab=*> COMMIT;
```

After `COMMIT` released the snapshot, VACUUM again:

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "VACUUM (VERBOSE) orders;" 2>&1 | grep -E "tuples:|removable cutoff" | head -2
```

```
tuples: 200000 removed, 1997132 remain, 0 are dead but not yet removable
removable cutoff: 412340, which was 2 XIDs old when operation ended
```

| | `feedback = off` (8-1) | `on`, snapshot held | `on`, after `COMMIT` |
|---|---|---|---|
| `removable cutoff` | - | 412303 (= slot `xmin`) | 412340 |
| Dead tuples removed | 200,000 | **0** | 200,000 |
| Dead tuples kept | 0 | **200,000** | 0 |
| Standby query | Canceled after 30 s | Ran to completion | - |

> **Trade-off:** with `hot_standby_feedback = on`, standby queries are safe, but **long standby queries cause bloat on the primary**. It is the same mechanism as `idle in transaction` in scenario 5, except the cause sits on another server. If VACUUM on the primary mysteriously removes nothing, check `pg_replication_slots.xmin`.
> `1997132 remain` is an estimate covering pages VACUUM skipped, so it differs slightly from the real row count.

`hot_standby_feedback` was left on for the rest of the lab.

---

## 9. Synchronous Replication

### 9-1. Turn on synchronous replication

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "ALTER SYSTEM SET synchronous_standby_names = 'standby1';" -c "SELECT pg_reload_conf();"
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT application_name, state, sync_state FROM pg_stat_replication;"
```

```
 application_name |   state   | sync_state
------------------+-----------+------------
 standby1         | streaming | sync
```

The name in `synchronous_standby_names` is the `application_name` in the standby's `primary_conninfo`. Without the name added in 4-5, the standby would connect as the default `walreceiver` and not match `'standby1'`. It is unrelated to the slot name. ([Appendix A-5](#a-5-synchronous-replication-and-synchronous_standby_names))

### 9-2. Commits stall when the standby dies

```bash
docker stop pg-standby
```

Second terminal:

```bash
docker exec -it supabase-db psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'SYNC_WAIT', 0, now());"
# hangs
```

Main terminal:

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "SELECT pid, state, wait_event_type, wait_event, left(query, 50) AS query FROM pg_stat_activity WHERE wait_event = 'SyncRep';"
docker exec -it $PRIMARY psql -U postgres -d lab -c "SELECT status FROM orders WHERE customer_id = -1;"
```

```
  pid  | state  | wait_event_type | wait_event |                       query
-------+--------+-----------------+------------+----------------------------------------------------
 14704 | active | IPC             | SyncRep    | INSERT INTO orders (customer_id, status, amount, c

    status
--------------
 REPL_TEST
 WHILE_PAUSED
```

- The waiting session is in an `IPC` / `SyncRep` wait, not a lock (`Lock`) or I/O (`IO`) wait. If all writes stall in production and `SyncRep` waits pile up, the sync standby is the cause.
- The commit record is already in the primary's WAL, but **other sessions cannot see the row** while it waits.

`Ctrl+C` in the second terminal:

```
^CCancel request sent
WARNING:  canceling wait for synchronous replication due to user request
DETAIL:  The transaction has already committed locally, but might not have been replicated to the standby.
INSERT 0 1
```

```
    status
--------------
 SYNC_WAIT
 REPL_TEST
 WHILE_PAUSED
```

| Moment | Primary disk | Other sessions | Standby |
|---|---|---|---|
| While waiting | Committed | Not visible | Missing |
| After cancel | Committed | **Visible** | Still missing |

> **Key point:** canceling **does not roll back**. The result is `INSERT 0 1`, not an ERROR. If the primary died at this moment and the standby were promoted, this row would be lost. Applications must not ignore this WARNING. With a single sync standby, a standby failure is a write outage, so production setups use several standbys, e.g., `ANY 1 (s1, s2)`.

### 9-3. Back to asynchronous

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "ALTER SYSTEM RESET synchronous_standby_names;" -c "SELECT pg_reload_conf();"
docker start pg-standby
```

```
 application_name |   state   | sync_state
------------------+-----------+------------
 standby1         | streaming | async

    status          ← standby
--------------
 SYNC_WAIT
 REPL_TEST
 WHILE_PAUSED
```

The slot held the WAL while the standby was down, so `SYNC_WAIT` reached the standby as well.

---

## 10. Multi-Host Connection Strings

The `postgres` role password in Supabase self-hosted is `POSTGRES_PASSWORD` from `.env`. It is read into a variable without printing it.

```bash
PGPW=$(grep '^POSTGRES_PASSWORD=' /root/supabase/docker/.env | cut -d= -f2-)
docker exec -it -e PGPASSWORD="$PGPW" pg-standby psql "host=pg-primary,pg-standby port=5432 dbname=lab user=postgres target_session_attrs=read-write" -c "SELECT inet_server_addr(), pg_is_in_recovery();"
```

```
 inet_server_addr | pg_is_in_recovery
------------------+-------------------
 172.19.0.2       | f
```

This does not connect to both servers at once. It **tries the list in order and connects to the first one that meets the condition**. The first host `pg-primary` is writable, so it stopped there. ([Appendix A-6](#a-6-multi-host-connections))

---

## 11. Failover

### 11-1. Record the state before failure

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'BEFORE_FAILOVER', 0, now());" -c "SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn());"
```

```
INSERT 0 1
 pg_current_wal_lsn |     pg_walfile_name
--------------------+--------------------------
 1/1E152908         | 00000001000000010000001E
```

| WAL file name part | Value | Meaning |
|---|---|---|
| First 8 digits | `00000001` | **Timeline 1** |
| Middle 8 digits | `00000001` | The part of the LSN before `/` |
| Last 8 digits | `0000001E` | 16 MB segment number (first two hex digits of `1E152908`) |

```bash
docker exec -it pg-standby psql -U postgres -d lab -c "SELECT pg_last_wal_replay_lsn();" -c "SELECT status FROM orders WHERE customer_id = -1 ORDER BY order_id;"
```

```
 pg_last_wal_replay_lsn
------------------------
 1/1E152A38

     status
-----------------
 REPL_TEST
 WHILE_PAUSED
 SYNC_WAIT
 BEFORE_FAILOVER
```

### 11-2. Simulate a primary failure

```bash
docker stop -t 60 $PRIMARY
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT status, sender_host FROM pg_stat_wal_receiver;"
```

```
 pg_is_in_recovery
-------------------
 t

 status | sender_host
--------+-------------
(0 rows)
```

- The standby **does not promote itself** when the primary dies. A person or an external tool decides. ([Appendix A-7](#a-7-external-ha-tools))
- The WAL receiver has no connection (0 rows) and retries every `wal_retrieve_retry_interval` (5 s by default).

> **`docker stop` vs `docker kill`:** `docker stop` triggers a fast shutdown that sends all remaining WAL to the standby before exiting. `docker kill` is like pulling the plug: recent commits may be lost, and rejoining may need `pg_rewind`. Since the original container had to be restored afterward, `docker stop` was used.

### 11-3. Promote the standby

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_promote();"
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT pg_walfile_name(pg_current_wal_lsn());"
docker exec pg-standby cat /var/lib/postgresql/data/pg_wal/00000002.history
```

```
 pg_promote
------------
 t

 pg_is_in_recovery
-------------------
 f

     pg_walfile_name
--------------------------
 00000002000000010000001F

1	1/1F0000A0	no recovery target specified
```

- `pg_promote()` waits by default (up to 60 s) until promotion completes.
- The timeline changed **1 → 2**.
- History file: parent timeline `1`, switch point `1/1F0000A0`, reason `no recovery target specified`. The old primary's shutdown checkpoint sat at the start of segment `1F`; the standby received it and then forked. So the new WAL file continues with the same segment number `1F`.
- `standby.signal` is removed automatically on promotion.

### 11-4. Writing to the new primary and client switchover

```bash
docker exec -it pg-standby psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'AFTER_FAILOVER', 0, now());" -c "SELECT status FROM orders WHERE customer_id = -1 ORDER BY order_id;"
```

```
INSERT 0 1
     status
-----------------
 REPL_TEST
 WHILE_PAUSED
 SYNC_WAIT
 BEFORE_FAILOVER
 AFTER_FAILOVER
```

Run the connection string from section 10 again:

```
 inet_server_addr | pg_is_in_recovery
------------------+-------------------
 172.19.0.3       | f
```

`pg-primary` failed to connect and was skipped; the writable `pg-standby` was chosen. The client reached the new primary without any config change.

> A promoted server continues sequences after the values pre-logged to WAL (in batches of 32), so `order_id` may jump. No duplicates occur.

### 11-5. Replication rule on the new primary

`pg-standby`'s `pg_hba.conf` is the image default and has no replication rule.

```bash
docker exec pg-standby sh -c 'echo "host replication replicator 0.0.0.0/0 scram-sha-256" >> /etc/postgresql/pg_hba.conf && tail -2 /etc/postgresql/pg_hba.conf'
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_reload_conf();"
```

```
host  all  all  ::0/0     scram-sha-256
host replication replicator 0.0.0.0/0 scram-sha-256
 pg_reload_conf
----------------
 t
```

### 11-6. Rejoin the old primary as a standby

`standby.signal` and `primary_conninfo` must exist **before the server starts**. A plain `docker start` would bring it up as a primary that accepts writes on timeline 1, and history would diverge. `docker exec` does not work on a stopped container, so a throwaway container (`--rm`) with the same volumes only edits the files; PostgreSQL does not run inside it.

```bash
docker run --rm --user postgres --volumes-from $PRIMARY --entrypoint bash $IMAGE -c "
  cd /var/lib/postgresql/data &&
  touch standby.signal &&
  echo \"primary_conninfo = 'host=pg-standby port=5432 user=replicator password=replpass application_name=node1'\" >> postgresql.auto.conf &&
  echo \"primary_slot_name = ''\" >> postgresql.auto.conf &&
  ls -l standby.signal && tail -3 postgresql.auto.conf"
```

```
-rw-r--r--    1 postgres postgres         0 Dec 14 05:11 standby.signal
wal_log_hints = 'on'
primary_conninfo = 'host=pg-standby port=5432 user=replicator password=replpass application_name=node1'
primary_slot_name = ''
```

- When a setting appears more than once in `postgresql.auto.conf`, the last line wins.
- No slot was created for this server on the new primary, so `primary_slot_name` is empty.

```bash
docker start $PRIMARY
for i in $(seq 1 30); do
  docker exec $PRIMARY pg_isready -q 2>/dev/null && { echo ready; break; }
  [ "$(docker inspect -f '{{.State.Running}}' $PRIMARY)" = "false" ] && { echo "container exited"; break; }
  sleep 1
done
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT status, sender_host, received_tli FROM pg_stat_wal_receiver;"
```

```
supabase-db
ready

 pg_is_in_recovery
-------------------
 t

  status   | sender_host | received_tli
-----------+-------------+--------------
 streaming | pg-standby  |            2
```

It rejoined without `pg_rewind`. The clean `docker stop` left the old primary's last WAL position at the switch point `1/1F0000A0`, with no timeline-1 WAL beyond it.

> **Troubleshooting: the old primary will not rejoin**
> A message like `requested timeline 2 is not a child of this server's history` means the old primary has WAL the new primary does not know about (e.g., after `docker kill`). Rewind it with `pg_rewind`. `wal_log_hints` or `data_checksums` must have been `on` before the divergence.
>
> ```bash
> docker stop -t 60 $PRIMARY
> docker run --rm --user postgres --network pglab --volumes-from $PRIMARY --entrypoint bash $IMAGE -c "
>   pg_rewind --target-pgdata=/var/lib/postgresql/data \
>     --source-server='host=pg-standby port=5432 user=supabase_admin dbname=postgres password=<supabase_admin_password>' \
>     --progress"
> ```
>
> `pg_rewind` also copies the new primary's config files, so rerun the `standby.signal`/`primary_conninfo` command above before starting. If `pg_rewind` is not possible either, take a fresh base backup as in section 4.

### 11-7. Check the new layout

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "SELECT status FROM orders WHERE customer_id = -1 ORDER BY order_id;"
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT application_name, client_addr, state, sync_state FROM pg_stat_replication;"
```

```
     status
-----------------
 REPL_TEST
 WHILE_PAUSED
 SYNC_WAIT
 BEFORE_FAILOVER
 AFTER_FAILOVER

 application_name | client_addr |   state   | sync_state
------------------+-------------+-----------+------------
 node1            | 172.19.0.2  | streaming | async
```

| Container | Before the lab | After failover |
|---|---|---|
| `supabase-db` | Primary (TL 1) | Standby (following TL 2) |
| `pg-standby` | Standby | Primary (TL 2) |

---

## 12. Switchback: Making the Original Container Primary Again

A planned role swap loses nothing if done in the order **cleanly stop the current primary → promote the standby**. If both run as primaries at once, you get split brain.

### 12-1. Stop the current primary, promote the original container

```bash
docker stop -t 60 pg-standby
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT pg_promote();"
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT pg_walfile_name(pg_current_wal_lsn());"
```

```
 pg_promote
------------
 t

 pg_is_in_recovery
-------------------
 f

     pg_walfile_name
--------------------------
 000000030000000100000020
```

Now on timeline 3.

### 12-2. Clean up the original container

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres \
  -c "ALTER SYSTEM RESET primary_conninfo;" \
  -c "ALTER SYSTEM RESET primary_slot_name;" \
  -c "SELECT pg_reload_conf();" \
  -c "SELECT pg_drop_replication_slot('standby1');" \
  -c "SELECT pg_create_physical_replication_slot('standby1', true);"
```

```
ALTER SYSTEM
ALTER SYSTEM
 pg_reload_conf
----------------
 t

 pg_drop_replication_slot
--------------------------


 pg_create_physical_replication_slot
-------------------------------------
 (standby1,1/200000D8)
```

- `ALTER SYSTEM RESET` removes every line for the setting, including those appended with `echo` in 11-6.
- The stale pre-failover slot was dropped and recreated with `immediately_reserve = true`. Unlike `(standby1,)` in section 2, `restart_lsn` is set right away, so WAL generated before the standby reconnects is also kept.

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'AFTER_SWITCHBACK', 0, now());"
```

```
INSERT 0 1
```

### 12-3. Turn pg-standby back into a standby

```bash
docker run --rm --user postgres -v pg-standby-data:/var/lib/postgresql/data --entrypoint bash $IMAGE -c "
  touch /var/lib/postgresql/data/standby.signal &&
  ls -l /var/lib/postgresql/data/standby.signal &&
  grep -E 'primary_(conninfo|slot_name)|hot_standby_feedback' /var/lib/postgresql/data/postgresql.auto.conf"
```

```
-rw-r--r--    1 postgres postgres         0 Dec 14 05:26 /var/lib/postgresql/data/standby.signal
primary_slot_name = 'standby1'
primary_conninfo = 'host=pg-primary port=5432 user=replicator password=replpass application_name=standby1'
hot_standby_feedback = 'on'
```

The `primary_conninfo` from 4-5, the `primary_slot_name` written by `-R`, and `hot_standby_feedback` from 8-2 are all still there. They were ignored while the server ran as a primary and take effect again when it starts as a standby.

```bash
docker start pg-standby
# (pg_isready loop → ready)
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT status, sender_host, slot_name, received_tli FROM pg_stat_wal_receiver;"
```

```
 pg_is_in_recovery
-------------------
 t

  status   | sender_host | slot_name | received_tli
-----------+-------------+-----------+--------------
 streaming | pg-primary  | standby1  |            3
```

### 12-4. Final check

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT application_name, state, sync_state FROM pg_stat_replication;" -c "SELECT slot_name, active FROM pg_replication_slots;"
docker exec -it pg-standby psql -U postgres -d lab -c "SELECT status FROM orders WHERE customer_id = -1 ORDER BY order_id;"
```

```
 application_name |   state   | sync_state
------------------+-----------+------------
 standby1         | streaming | async

 slot_name | active
-----------+--------
 standby1  | t

      status
------------------
 REPL_TEST
 WHILE_PAUSED
 SYNC_WAIT
 BEFORE_FAILOVER
 AFTER_FAILOVER
 AFTER_SWITCHBACK
```

| Stage | Timeline | Primary | Rows inserted |
|---|---|---|---|
| Start until before failover | 1 | `supabase-db` | `REPL_TEST` – `BEFORE_FAILOVER` |
| After failover | 2 | `pg-standby` | `AFTER_FAILOVER` |
| After switchback | 3 | `supabase-db` | `AFTER_SWITCHBACK` |

No data was lost through failover and switchback, and the setup is back to how it started (primary `supabase-db`, standby `pg-standby`).

---

## 13. Cleanup (not run)

The lab was left in the replication layout. To clean up, follow this order. **While the standby is connected the slot is `active` and cannot be dropped**, so remove the container first.

```bash
# 1. Container, volume, network
docker rm -f pg-standby
docker volume rm pg-standby-data
docker network disconnect pglab $PRIMARY
docker network rm pglab
rm -rf ./standby-custom
```

```sql
-- 2. supabase_admin: slot and role (always drop the slot once the standby is gone)
SELECT pg_drop_replication_slot('standby1');
DROP ROLE replicator;

-- 3. postgres, lab: lab data
DELETE FROM orders WHERE customer_id = -1;

-- 4. supabase_admin: settings changed during the lab (if wanted)
ALTER SYSTEM RESET hot_standby;
ALTER SYSTEM RESET wal_log_hints;      -- both need a restart
```

```bash
# 5. Remove the pg_hba.conf replication rule (optional)
docker exec $PRIMARY sed -i '/^host replication replicator 0.0.0.0\/0 scram-sha-256$/d' /etc/postgresql/pg_hba.conf
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c 'SELECT pg_reload_conf();'
```

---

## Key Takeaways

| Topic | Summary |
|---|---|
| Building a standby | One `pg_basebackup -X stream -S <slot> -R` does the backup, slot hookup, and `standby.signal` |
| Supabase specifics | `hot_standby = off` (wal-g.conf), `pgsodium` key file owner (100:101), `pg_hba.conf` outside the data directory |
| Replication access | `REPLICATION` role + a `replication` line in `pg_hba.conf` (`all` does not match) |
| Status | Primary: `pg_stat_replication`; standby: `pg_stat_wal_receiver`, `pg_is_in_recovery()` |
| Lag | Volume: `pg_wal_lsn_diff(current, replay_lsn)`; time: `replay_lag`. Received (flush) ≠ applied (replay) |
| Replication slots | Keep WAL while the standby is away (136 MB from 10 s of load). Capped by `max_slot_wal_keep_size` (512 MB here) |
| Hot Standby conflicts | VACUUM replay vs a standby snapshot. Canceled after 30 s (`confl_snapshot`) |
| `hot_standby_feedback` | Prevents conflicts, but primary VACUUM is held back by the slot `xmin` → bloat |
| Synchronous replication | Commit completion is withheld until the standby acks; invisible to other sessions meanwhile; canceling keeps the local commit |
| Failover | `pg_promote()` → new timeline, switch point recorded in `.history` |
| Rejoining the old primary | `standby.signal` + `primary_conninfo` before starting. No `pg_rewind` needed after a clean shutdown |
| Client switchover | `host=a,b target_session_attrs=read-write`. Picks one server at connect time |
| Switchover | Cleanly stop the current primary → promote the other → rejoin the stopped one |

---

## Appendix A. Concepts

### A-1. Replication slots

A slot is **a bookmark the primary keeps per consumer (standby)**. It records on the primary side "this standby has received WAL up to here" and does not remove WAL after that point. Slots are stored as files under `pg_replslot/` and survive restarts.

| Field | Meaning |
|---|---|
| `restart_lsn` | Oldest WAL position needed on reconnect. WAL after it is not removed |
| `xmin` | With `hot_standby_feedback = on`, the standby snapshot's xmin. Primary VACUUM keeps dead tuples newer than it |
| `active`, `active_pid` | Connection currently using the slot |

- At checkpoint time, the primary removes only WAL older than the oldest `restart_lsn` among all slots.
- Without a slot, a standby disconnected for long may fail with `requested WAL segment ... has already been removed` and need rebuilding. The alternative, `wal_keep_size`, keeps only a fixed amount.
- A slot waits unconditionally for its consumer, so drop the slot when you remove the standby.

| Kind | Use |
|---|---|
| Physical | This lab. Streaming replication of raw WAL bytes |
| Logical | Decoded per-table changes. Logical replication, CDC (Debezium, Supabase Realtime, ...) |

### A-2. Snapshots

> **A snapshot fixes, at a specific moment, "the set of transactions that had already committed". Only changes by transactions in that set are visible.**

It is not a copy of data but a record of transaction states. Visible data is computed on the fly by applying this rule to each row version, which is why old row versions must stay on disk.

```sql
SELECT pg_current_snapshot();   -- e.g. 1000:1005:1002,1003
SELECT pg_snapshot_xmin(pg_current_snapshot()),
       pg_snapshot_xmax(pg_current_snapshot()),
       array(SELECT pg_snapshot_xip(pg_current_snapshot()));
```

| Part | Example | Meaning |
|---|---|---|
| `xmin` | 1000 | Smallest in-progress XID. Every XID below it has finished |
| `xmax` | 1005 | Highest assigned XID + 1. XIDs from here started after the snapshot → invisible |
| In-progress list | 1002,1003 | XIDs in range that had not finished → invisible |

A snapshot is not a single cutoff line but **a cutoff plus a list of exceptions**. Transactions do not finish in XID order, so even if 1002 commits later, it stays invisible to this snapshot.

- C source: `SnapshotData` in `src/include/utils/snapshot.h` (`xmin`, `xmax`, `xip[]`, `subxip[]`, `curcid`). `HeapTupleSatisfiesMVCC()` in `heapam_visibility.c` decides visibility by comparing with the tuple header's `t_xmin` and `t_xmax`.
- `READ COMMITTED` takes a snapshot per statement; `REPEATABLE READ`/`SERIALIZABLE` take it at the transaction's first query and keep it. In section 8, `count(*)` was **the moment the snapshot was created**, and `pg_sleep`, using the same snapshot, was canceled.
- What causes conflicts is not the kind of SQL but **how long a snapshot lives**.
- XIDs are assigned only on the first write. Read-only transactions have only a virtual transaction ID (`virtualxid`). `pg_current_xact_id()` returns the current transaction's XID (64-bit `xid8` including epoch), assigning one if needed. To check without assigning, use `pg_current_xact_id_if_assigned()`.

### A-3. Hot Standby

| Type | `hot_standby` | Connections |
|---|---|---|
| Hot Standby | `on` | Read queries allowed |
| Warm Standby | `off` | Refused (`the database system is not accepting connections`) |

- "Hot" means "running and ready to use". It is unrelated to **HOT** (Heap-Only Tuple), the UPDATE optimization for unchanged indexed columns.
- Reads are allowed only after a consistent state is reached.
- Anything that writes WAL is refused: DML, DDL, `CREATE TEMP TABLE`, `nextval()`, `SELECT ... FOR UPDATE/SHARE`, `VACUUM`, `ANALYZE`.
- Queries can be canceled by recovery conflicts, and reads lag by `replay_lag`. Use it for reads that tolerate staleness and can be retried (reports, dashboards).

### A-4. Pausing replay

`pg_wal_replay_pause()` keeps receiving WAL but stops applying it. It separates the data-loss view (`flush`) from the read-freshness view (`replay`).

### A-5. Synchronous replication and synchronous_standby_names

> **Synchronous replication = after the primary finishes its local commit, it withholds commit completion from the client until the named standby confirms it has stored that WAL (by default, on disk).**

1. The primary writes and flushes the commit record to its own WAL. The commit is now durable on the primary.
2. It waits for the standby's reply. Meanwhile, other sessions cannot see the change.
3. On reply, completion is returned to the client and the change becomes visible.

| `synchronous_commit` | Standby replies after | Visible on standby right away |
|---|---|---|
| `remote_write` | Writing to the OS | No |
| `on` (default) | Flushing to disk | No |
| `remote_apply` | Replaying | Yes |

| `synchronous_standby_names` | Meaning |
|---|---|
| `''` (default) | Asynchronous |
| `'standby1'` | Same as `FIRST 1 (standby1)` |
| `'FIRST 1 (s1, s2)'` | Priority: wait for the highest-ranked connected standby |
| `'ANY 2 (s1, s2, s3)'` | Quorum: done when any two reply |
| `'*'` | Any standby |

| `sync_state` | Meaning |
|---|---|
| `sync` | The standby commits are waiting on |
| `potential` | Next candidate in a `FIRST` list |
| `quorum` | Candidate in an `ANY` list |
| `async` | Not waited on |

### A-6. Multi-host connections

libpq tries the hosts in order and connects to **the first one** that accepts the connection and meets the condition. It never connects to several servers at once.

| `target_session_attrs` | Connects to |
|---|---|
| `any` (default) | First server that accepts |
| `read-write` / `primary` | A writable server |
| `standby` | Standbys only |
| `prefer-standby` | A standby if available, otherwise any |

- **The choice happens only at connect time.** Existing connections do not move to the new primary; the application must reconnect.
- **It does not promote anything.** It only finds the new primary after promotion.
- `load_balance_hosts=random` with `target_session_attrs=standby` spreads reads across standbys.

### A-7. External HA tools

The PostgreSQL engine has no logic to decide who the primary is. A server's role depends only on whether `standby.signal` exists, so simply starting an old primary brings it up as a primary and risks split brain. In production, a tool outside the engine makes this decision.

- **Patroni**: a Python daemon that runs alongside PostgreSQL on each node. It is not an extension. It keeps a leader lock in etcd/Consul/ZooKeeper/Kubernetes and only lets the lock holder run as primary. It starts PostgreSQL, writes `standby.signal`/`primary_conninfo`, performs automatic failover, and runs `pg_rewind` on rejoin. It provides `patronictl switchover/failover/list`.
- **Kubernetes operators**: Zalando postgres-operator and Crunchy PGO are Patroni-based; CloudNativePG uses Kubernetes' own leader election without Patroni.
- **Supabase**: standard projects write to a single primary and do not use Patroni. In October 2026, Supabase opened a private alpha of Multigres, built by the Vitess team: three nodes with automatic failover and connection pooling, treating HA as a consensus problem. The self-hosted docker compose setup has no HA, so it has to be built by hand as in this lab.

---

## Appendix B. Use a dedicated check table in production

This lab checked replication by inserting `customer_id = -1` rows into `orders`. In production this causes problems:

- Business data pollution: test rows leak into aggregates and reports
- Side effects: triggers, foreign keys, audit logs, and CDC all react
- Sequence numbers get consumed
- The monitoring account needs write access to business tables

Use a heartbeat table in its own schema:

```sql
CREATE SCHEMA ops;

CREATE TABLE ops.repl_check (
    id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    label      text        NOT NULL,
    written_at timestamptz NOT NULL DEFAULT now(),
    written_on text        NOT NULL DEFAULT inet_server_addr()::text,
    timeline   int         NOT NULL DEFAULT (SELECT timeline_id FROM pg_control_checkpoint())
);

-- primary
INSERT INTO ops.repl_check (label) VALUES ('BEFORE_FAILOVER');

-- standby
SELECT label, written_on, timeline, now() - written_at AS age
FROM ops.repl_check ORDER BY id DESC LIMIT 5;
```

- Writing every few seconds lets you always measure how stale the standby is, even when the primary is idle. (`pg_last_xact_replay_timestamp()` appears frozen when there are no writes.)
- `written_on` and `timeline` record which server and timeline wrote each row across failovers.
- Supabase exposes the `public` schema through its REST API, so keep this in a separate schema such as `ops`.
- Physical replication copies the whole cluster, so any database works.

This completes all six scenarios.
