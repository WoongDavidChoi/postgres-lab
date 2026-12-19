# 11. Replication operations

See how replication lag, slots, query conflicts and synchronous replication actually behave.

## At a glance

| Experiment | What we saw |
|---|---|
| 3,176 UPDATEs per second | Lag under 1 ms |
| Pause replay on the standby | New rows not visible on the standby; catches up immediately on resume |
| Write while the standby is stopped | The slot holds 115 MB of WAL |
| Long standby query + VACUUM on the primary | Standby session terminated after 30 s |
| `hot_standby_feedback = on` | No conflict, but the primary's VACUUM cannot remove 100,000 rows |
| Stop the standby under sync replication | Commits do not finish; they wait |

## 11-1. Replication lag under write load

**Input**

```bash
X sh -c 'cat > /tmp/upd.sql' <<'EOF'
\set id random(1, 2000000)
UPDATE orders SET amount = amount WHERE order_id = :id;
EOF
X pgbench -n -U postgres -d lab -f /tmp/upd.sql -c 4 -T 10 > /tmp/pglab_bench.log 2>&1 &
for i in 1 2 3; do
  sleep 3
  A -c "SELECT application_name, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS replay_gap, write_lag, flush_lag, replay_lag FROM pg_stat_replication"
done
wait
grep -E 'transactions actually|tps' /tmp/pglab_bench.log
```

**Output**

```text
 application_name | replay_gap |    write_lag    |    flush_lag    |   replay_lag    
------------------+------------+-----------------+-----------------+-----------------
 standby1         | 5016 bytes | 00:00:00.000235 | 00:00:00.000659 | 00:00:00.000659
(1 row)

 application_name | replay_gap |    write_lag    |    flush_lag    |   replay_lag    
------------------+------------+-----------------+-----------------+-----------------
 standby1         | 368 bytes  | 00:00:00.000348 | 00:00:00.000853 | 00:00:00.000853
(1 row)

 application_name | replay_gap |    write_lag    |    flush_lag    |   replay_lag    
------------------+------------+-----------------+-----------------+-----------------
 standby1         | 4544 bytes | 00:00:00.000074 | 00:00:00.000074 | 00:00:00.000074
(1 row)

number of transactions actually processed: 31845
tps = 3176.237336 (without initial connection time)
```

**Explanation**

| Column | Meaning |
|---|---|
| `replay_gap` | Difference between the primary's current WAL position and what the standby has replayed |
| `write_lag` | Time until the standby received and wrote it to file |
| `flush_lag` | Time until it was safely on disk |
| `replay_lag` | Time until it was replayed and visible to queries |

Even with about 3,176 UPDATEs per second, the gap is a few kB and lag is under 1 ms. These are containers on the same server, so there is almost no network latency. In real setups, the network and the standby's disk performance decide these values.

## 11-2. Pausing replay on the standby

**Input**

```bash
S -c "SELECT pg_wal_replay_pause()"
P -c "INSERT INTO repl_check (note) VALUES ('while paused')"
sleep 2
S -c "SELECT pg_get_wal_replay_pause_state()" -c "SELECT id, note FROM repl_check ORDER BY id"
A -c "SELECT pg_wal_lsn_diff(sent_lsn, replay_lsn) AS replay_bytes_behind FROM pg_stat_replication"
S -c "SELECT pg_wal_replay_resume()"
sleep 1
S -c "SELECT id, note FROM repl_check ORDER BY id"
```

**Output**

```text
 pg_wal_replay_pause 
---------------------
 
(1 row)

INSERT 0 1
 pg_get_wal_replay_pause_state 
-------------------------------
 paused
(1 row)

 id |   note    
----+-----------
  1 | first row
(1 row)

 replay_bytes_behind 
---------------------
            24233536
(1 row)

 pg_wal_replay_resume 
----------------------
 
(1 row)

 id |     note     
----+--------------
  1 | first row
  2 | while paused
(2 rows)
```

**Explanation**

- `pg_wal_replay_pause()` keeps receiving WAL but stops **replay** only. So the `while paused` row is not visible on the standby.
- `replay_bytes_behind` is WAL received but not yet replayed. About 23 MB, far more than one INSERT, apparently because other WAL produced at the same time (e.g. autovacuum after the UPDATEs in 11-1) was queued too.
- It caught up immediately on resume. Pausing replay is used to pull accidentally deleted data from a standby, or to freeze the standby at a point in time for investigation.

## 11-3. A stopped standby makes the slot hold WAL

**Input**

```bash
docker stop pg-standby
P -c "UPDATE orders SET amount = amount WHERE order_id <= 300000"
A -c "SELECT slot_name, active, wal_status, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained, pg_size_pretty(safe_wal_size) AS safe_wal_size FROM pg_replication_slots"
docker start pg-standby
wait_ready pg-standby
sleep 3
A -c "SELECT slot_name, active, wal_status, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained, pg_size_pretty(safe_wal_size) AS safe_wal_size FROM pg_replication_slots"
```

**Output**

```text
pg-standby
UPDATE 300000
 slot_name | active | wal_status | retained | safe_wal_size 
-----------+--------+------------+----------+---------------
 standby1  | f      | reserved   | 115 MB   | 411 MB
(1 row)

pg-standby
pg-standby: ready
 slot_name | active | wal_status | retained | safe_wal_size 
-----------+--------+------------+----------+---------------
 standby1  | t      | reserved   | 0 bytes  | 519 MB
(1 row)
```

**Explanation**

| When | Slot | WAL held | Room left |
|---|---|---|---|
| Standby stopped + 300,000 rows updated | inactive | 115 MB | 411 MB |
| After restarting the standby | active | 0 | 519 MB |

- While the standby was down, the slot kept the WAL from being removed, so when the standby returned it received what it missed and caught up.
- But if the standby stays away a long time, WAL keeps piling up on the primary's disk. Beyond `max_slot_wal_keep_size` (512 MB) the slot becomes invalid (`lost`): the primary is protected, but the standby must be rebuilt from scratch.
- **Always drop slots that are no longer used.** They can also block VACUUM, as in 7-5.

## 11-4. Conflict that cancels standby queries

**Input**

```bash
S -c "SHOW max_standby_streaming_delay" -c "SHOW hot_standby_feedback"
bg D pg-standby <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM orders;
\! sleep 40
SELECT count(*) FROM orders;
COMMIT;
SQL
sleep 2
P -c "UPDATE orders SET amount = amount WHERE order_id <= 100000" -c "VACUUM orders"
wait
cat /tmp/pglab_D.log
S -c "SELECT datname, confl_snapshot FROM pg_stat_database_conflicts WHERE datname = 'lab'"
```

**Output**

```text
 max_standby_streaming_delay 
-----------------------------
 30s
(1 row)

 hot_standby_feedback 
----------------------
 off
(1 row)

UPDATE 100000
VACUUM
Timing is on.
BEGIN ISOLATION LEVEL REPEATABLE READ;
BEGIN
Time: 0.199 ms
SELECT count(*) FROM orders;
  count  
---------
 2000000
(1 row)

Time: 89.910 ms
SELECT count(*) FROM orders;
FATAL:  terminating connection due to conflict with recovery
DETAIL:  User query might have needed to see row versions that must be removed.
HINT:  In a moment you should be able to reconnect to the database and repeat your command.
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
connection to server was lost
 datname | confl_snapshot 
---------+----------------
 lab     |              1
(1 row)
```

**Explanation**

1. On the standby, D reads `orders` in a REPEATABLE READ transaction and goes idle.
2. On the primary, 100,000 rows are updated and VACUUM runs. The primary does not know the standby's snapshot, so it removes the old versions.
3. Replaying that cleanup would remove rows D can see, so the standby waits up to `max_standby_streaming_delay` (30 seconds).
4. After 30 seconds it terminated D's session and continued replay.

- D was idle in a transaction, so its connection was terminated with `FATAL ... conflict with recovery`. Had it been running a query, only that query would have been canceled with `ERROR`.
- `pg_stat_database_conflicts.confl_snapshot = 1` records this conflict.
- Running long report queries on a standby causes these cancellations often.

## 11-5. Preventing it with hot_standby_feedback

**Input**

```bash
S -d postgres -c "ALTER SYSTEM SET hot_standby_feedback = on" -c "SELECT pg_reload_conf()"
bg D pg-standby <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM orders;
\! sleep 10
SELECT count(*) FROM orders;
COMMIT;
SQL
sleep 2
P -c "UPDATE orders SET amount = amount WHERE order_id <= 100000"
A -c "SELECT application_name, backend_xmin FROM pg_stat_replication"
P -c "VACUUM (VERBOSE) orders" 2>&1 | grep -E 'tuples:|removable cutoff' | head -2
wait
cat /tmp/pglab_D.log
```

**Output**

```text
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

UPDATE 100000
 application_name | backend_xmin 
------------------+--------------
 standby1         |             
(1 row)

tuples: 0 removed, 2051224 remain, 100000 are dead but not yet removable
removable cutoff: 591407, which was 2 XIDs old when operation ended
Timing is on.
BEGIN ISOLATION LEVEL REPEATABLE READ;
BEGIN
Time: 0.143 ms
SELECT count(*) FROM orders;
  count  
---------
 2000000
(1 row)

Time: 65.593 ms
SELECT count(*) FROM orders;
  count  
---------
 2000000
(1 row)

Time: 87.263 ms
COMMIT;
COMMIT
Time: 0.283 ms
```

**Explanation**

- With `hot_standby_feedback = on`, the standby tells the primary the oldest XID its queries need.
- The primary's VACUUM left the rows (`100000 are dead but not yet removable`), and D's second SELECT succeeded.
- `pg_stat_replication.backend_xmin` is empty because a slot is in use: with a slot, the xmin reported by the standby is recorded in the slot (`pg_replication_slots.xmin`).
- The price is **bloat on the primary**: long standby queries block the primary's VACUUM (the same effect as 7-5). Whether to prevent conflicts or bloat depends on what the standby is for.

## 11-6. Turn on synchronous replication

**Input**

```bash
A -c "ALTER SYSTEM SET synchronous_standby_names = 'standby1'" -c "SELECT pg_reload_conf()"
sleep 1
A -c "SELECT application_name, sync_state FROM pg_stat_replication"
P <<'SQL'
\timing on
INSERT INTO repl_check (note) VALUES ('sync commit');
SQL
```

**Output**

```text
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 application_name | sync_state 
------------------+------------
 standby1         | sync
(1 row)

Timing is on.
INSERT 0 1
Time: 8.400 ms
```

**Explanation**

- With `synchronous_standby_names = 'standby1'`, a commit waits until `standby1` reports the WAL is on its disk. `sync_state` changed to `sync`.
- The INSERT took 8.4 ms: commits get slower by one network round trip.
- Benefit: if the primary disappears suddenly, committed data is on the standby.

## 11-7. Commits wait when the sync standby stops

**Input**

```bash
docker stop pg-standby
bg C <<'SQL'
INSERT INTO repl_check (note) VALUES ('waiting for standby');
SQL
sleep 3
mon
P -c "SELECT id, note FROM repl_check ORDER BY id"
P -c "SELECT application_name, pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'C'"
wait
cat /tmp/pglab_C.log
P -c "SELECT id, note FROM repl_check ORDER BY id"
```

**Output**

```text
pg-standby
 pid | app | state  | wait_type | wait_event | blocked_by |                     query                     
-----+-----+--------+-----------+------------+------------+-----------------------------------------------
 408 | C   | active | IPC       | SyncRep    | {}         | INSERT INTO repl_check (note) VALUES ('waitin
(1 row)

 id |     note     
----+--------------
  1 | first row
  2 | while paused
  3 | sync commit
(3 rows)

 application_name | pg_cancel_backend 
------------------+-------------------
 C                | t
(1 row)

Timing is on.
INSERT INTO repl_check (note) VALUES ('waiting for standby');
WARNING:  canceling wait for synchronous replication due to user request
DETAIL:  The transaction has already committed locally, but might not have been replicated to the standby.
INSERT 0 1
Time: 3233.507 ms (00:03.234)
 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
(4 rows)
```

**Explanation**

- With the synchronous standby stopped, C's INSERT waits in `IPC / SyncRep`. **With only one synchronous standby, a standby failure becomes a write outage on the primary.**
- While it waits, row 4 is not visible to other sessions. The commit record is already in WAL, but it is not shown to others until replication is confirmed.
- Canceling C printed `WARNING: ... already committed locally` and the INSERT finished as successful. Canceling does **not roll it back**: the row is committed on the primary only and may not be on the standby.
- In production, run two or more standbys with something like `ANY 1 (s1, s2)`, or prepare a procedure to switch to async during a failure.

## 11-8. Back to asynchronous

**Input**

```bash
A -c "ALTER SYSTEM RESET synchronous_standby_names" -c "SELECT pg_reload_conf()"
docker start pg-standby
wait_ready pg-standby
sleep 2
A -c "SELECT application_name, state, sync_state FROM pg_stat_replication"
S -c "SELECT id, note FROM repl_check ORDER BY id"
```

**Output**

```text
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

pg-standby
pg-standby: ready
 application_name |   state   | sync_state 
------------------+-----------+------------
 standby1         | streaming | async
(1 row)

 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
(4 rows)
```

**Explanation**

Clearing `synchronous_standby_names` returned to async. After restarting the standby it caught up through row 4.

---

[Previous](10-replication.md) | [Index](README.md) | [Next](12-failover.md)
