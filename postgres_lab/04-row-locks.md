# 4. Row locks and deadlocks

Make two sessions wait on the same row, find the cause and resolve it.

## At a glance

```text
Session A: BEGIN; UPDATE ... WHERE order_id = 1;   (does not commit, sits idle)
                │ holds the row lock
Session B: UPDATE ... WHERE order_id = 1;  ── waits (for A's transaction to end)
Session C: mon → B's blocked_by = {A's pid}
```

| Situation | Remedy |
|---|---|
| One side waits a long time | Cancel the waiter `pg_cancel_backend`, terminate the blocker `pg_terminate_backend` |
| Must not wait forever | `lock_timeout` |
| Workers taking jobs from a queue | `FOR UPDATE SKIP LOCKED` |
| Waiting on each other (deadlock) | PostgreSQL cancels one side automatically |

## 4-1. Create a row lock wait

**Input**

```bash
source resume.sh
bg A <<'SQL'
BEGIN;
UPDATE orders SET amount = amount + 1 WHERE order_id = 1;
\! sleep 20
ROLLBACK;
SQL
sleep 1
bg B <<'SQL'
UPDATE orders SET amount = amount + 2 WHERE order_id = 1;
SQL
sleep 2
mon
```

**Output**

```text
Ready: supabase/postgres:17.6.1.136
 pid  | app |        state        | wait_type |  wait_event   | blocked_by |                     query                     
------+-----+---------------------+-----------+---------------+------------+-----------------------------------------------
 1167 | A   | idle in transaction | Client    | ClientRead    | {}         | UPDATE orders SET amount = amount + 1 WHERE o
 1183 | B   | active              | Lock      | transactionid | {1167}     | UPDATE orders SET amount = amount + 2 WHERE o
(2 rows)
```

**Explanation**

- A is `idle in transaction`: it has an open transaction and is doing nothing. The UPDATE in the query column is just the **last statement it ran**, not something running now.
- B waits on `Lock / transactionid`, and `blocked_by` shows A's pid (1167).
- `pg_blocking_pids()` tells you directly who is blocking. It is the first function to reach for with lock problems.

## 4-2. Who holds which lock

**Input**

```bash
P <<'SQL'
SELECT a.application_name AS app, l.locktype, l.relation::regclass AS relation, l.page, l.tuple,
       l.transactionid AS xid, l.mode, l.granted
FROM pg_locks l JOIN pg_stat_activity a USING (pid)
WHERE a.application_name IN ('A','B') AND l.locktype <> 'virtualxid'
  AND (l.locktype <> 'relation' OR l.relation = 'orders'::regclass)
ORDER BY app, granted DESC, locktype;
SQL
```

**Output**

```text
 app |   locktype    | relation | page | tuple |  xid   |       mode       | granted 
-----+---------------+----------+------+-------+--------+------------------+---------
 A   | relation      | orders   |      |       |        | RowExclusiveLock | t
 A   | transactionid |          |      |       | 559428 | ExclusiveLock    | t
 B   | relation      | orders   |      |       |        | RowExclusiveLock | t
 B   | transactionid |          |      |       | 559429 | ExclusiveLock    | t
 B   | tuple         | orders   |    0 |     1 |        | ExclusiveLock    | t
 B   | transactionid |          |      |       | 559428 | ShareLock        | f
(6 rows)
```

**Explanation**

| Session | Lock | Meaning |
|---|---|---|
| A | `transactionid 559428` ExclusiveLock | Lock on its own transaction ID, released when the transaction ends |
| B | `transactionid 559428` ShareLock, **granted = f** | Waiting for A's transaction to end |
| B | `tuple (0,1)` ExclusiveLock | First place in the queue for this row |

PostgreSQL does not store row locks in the in-memory lock table; it records them on the row itself (`xmax`). So a session waiting for a row shows up as waiting for "the transaction that modified that row" to end. Both sessions hold `RowExclusiveLock` on the table because ordinary UPDATEs do not conflict with each other at table level.

## 4-3. Cancel the waiting side

**Input**

```bash
P -c "SELECT application_name, pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'B'"
sleep 1
cat /tmp/pglab_B.log
mon
```

**Output**

```text
 application_name | pg_cancel_backend 
------------------+-------------------
 B                | t
(1 row)

Timing is on.
UPDATE orders SET amount = amount + 2 WHERE order_id = 1;
ERROR:  canceling statement due to user request
CONTEXT:  while updating tuple (0,1) in relation "orders"
Time: 2215.939 ms (00:02.216)
 pid  | app |        state        | wait_type | wait_event | blocked_by |                     query                     
------+-----+---------------------+-----------+------------+------------+-----------------------------------------------
 1167 | A   | idle in transaction | Client    | ClientRead | {}         | UPDATE orders SET amount = amount + 1 WHERE o
(1 row)
```

**Explanation**

- `pg_cancel_backend` cancels **only the running statement**. B waited 2.2 seconds, got `canceling statement due to user request`, and its session stays alive.
- The cause, A, is still there. The next session will be blocked again.
- It can be run without superuser for sessions of the same role or with the `pg_signal_backend` privilege. Supabase's `postgres` has it.

## 4-4. Terminate the lock holder

**Input**

```bash
P -c "SELECT application_name, pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'A'"
mon
wait
cat /tmp/pglab_A.log
```

**Output**

```text
 application_name | pg_terminate_backend 
------------------+----------------------
 A                | t
(1 row)

 pid | app | state | wait_type | wait_event | blocked_by | query 
-----+-----+-------+-----------+------------+------------+-------
(0 rows)

Timing is on.
BEGIN;
BEGIN
Time: 0.273 ms
UPDATE orders SET amount = amount + 1 WHERE order_id = 1;
UPDATE 1
Time: 1.637 ms
ROLLBACK;
FATAL:  terminating connection due to administrator command
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
connection to server was lost
```

**Explanation**

- `pg_terminate_backend` **ends the session.** A's transaction is rolled back automatically and its locks are released.
- A's psql was idle, so it did not notice right away; it got `FATAL` when it sent the next command (`ROLLBACK`).
- In production, check what the session was doing (`application_name`, `client_addr`, `xact_start` in `pg_stat_activity`) before terminating it. All its uncommitted work is lost.

## 4-5. Don't wait long: lock_timeout

**Input**

```bash
bg A <<'SQL'
BEGIN;
UPDATE orders SET amount = amount + 1 WHERE order_id = 1;
\! sleep 6
ROLLBACK;
SQL
sleep 1
P <<'SQL'
\timing on
SET lock_timeout = '2s';
UPDATE orders SET amount = amount + 2 WHERE order_id = 1;
SQL
wait
```

**Output**

```text
Timing is on.
SET
Time: 0.392 ms
ERROR:  canceling statement due to lock timeout
CONTEXT:  while updating tuple (0,1) in relation "orders"
Time: 2001.650 ms (00:02.002)
```

**Explanation**

With `lock_timeout = '2s'`, the session gives up with an error instead of waiting more than 2 seconds for a lock. The run time is exactly 2,001 ms.

If applications wait for locks indefinitely, connections pile up and everything can stall. It is safer to set `lock_timeout` per session or transaction and retry on error.

## 4-6. Job queue: NOWAIT and SKIP LOCKED

**Input**

```bash
P <<'SQL'
CREATE TABLE jobs (id int PRIMARY KEY, status text NOT NULL DEFAULT 'ready');
INSERT INTO jobs SELECT g FROM generate_series(1, 10) g;
SQL
bg A <<'SQL'
BEGIN;
SELECT id FROM jobs WHERE status = 'ready' ORDER BY id LIMIT 3 FOR UPDATE SKIP LOCKED;
\! sleep 5
COMMIT;
SQL
sleep 1
P <<'SQL'
SELECT id FROM jobs WHERE id = 1 FOR UPDATE NOWAIT;
SELECT id FROM jobs WHERE status = 'ready' ORDER BY id LIMIT 3 FOR UPDATE SKIP LOCKED;
SQL
wait
cat /tmp/pglab_A.log
```

**Output**

```text
CREATE TABLE
INSERT 0 10
ERROR:  could not obtain lock on row in relation "jobs"
 id 
----
  4
  5
  6
(3 rows)

Timing is on.
BEGIN;
BEGIN
Time: 0.116 ms
SELECT id FROM jobs WHERE status = 'ready' ORDER BY id LIMIT 3 FOR UPDATE SKIP LOCKED;
 id 
----
  1
  2
  3
(3 rows)

Time: 1.187 ms
COMMIT;
COMMIT
Time: 22.419 ms
```

**Explanation**

| Statement | While A holds rows 1–3 |
|---|---|
| `FOR UPDATE NOWAIT` (row 1) | Errors immediately instead of waiting |
| `FOR UPDATE SKIP LOCKED LIMIT 3` | Skips locked rows 1–3 and takes rows 4, 5, 6 |

**SKIP LOCKED is how you build a job queue on a table.** Several workers can run the same query at once and take different rows without waiting on each other.

## 4-7. Create a deadlock

**Input**

```bash
bg A <<'SQL'
BEGIN;
UPDATE jobs SET status = 'A' WHERE id = 1;
\! sleep 2
UPDATE jobs SET status = 'A' WHERE id = 2;
COMMIT;
SQL
sleep 1
bg B <<'SQL'
BEGIN;
UPDATE jobs SET status = 'B' WHERE id = 2;
\! sleep 3
UPDATE jobs SET status = 'B' WHERE id = 1;
COMMIT;
SQL
wait
echo '--- A'; cat /tmp/pglab_A.log
echo '--- B'; cat /tmp/pglab_B.log
P -c "SELECT * FROM jobs WHERE id <= 2 ORDER BY id"
```

**Output**

```text
--- A
Timing is on.
BEGIN;
BEGIN
Time: 0.205 ms
UPDATE jobs SET status = 'A' WHERE id = 1;
UPDATE 1
Time: 0.975 ms
UPDATE jobs SET status = 'A' WHERE id = 2;
UPDATE 1
Time: 3038.538 ms (00:03.039)
COMMIT;
COMMIT
Time: 3.200 ms
--- B
Timing is on.
BEGIN;
BEGIN
Time: 0.285 ms
UPDATE jobs SET status = 'B' WHERE id = 2;
UPDATE 1
Time: 1.913 ms
UPDATE jobs SET status = 'B' WHERE id = 1;
ERROR:  deadlock detected
DETAIL:  Process 1323 waits for ShareLock on transaction 559443; blocked by process 1314.
Process 1314 waits for ShareLock on transaction 559445; blocked by process 1323.
HINT:  See server log for query details.
CONTEXT:  while updating tuple (0,1) in relation "jobs"
Time: 1001.066 ms (00:01.001)
COMMIT;
ROLLBACK
Time: 0.349 ms
 id | status 
----+--------
  1 | A
  2 | A
(2 rows)
```

**Explanation**

```text
A: lock id=1 ──(2s)── request id=2 → waits for B
B:     lock id=2 ──(3s)── request id=1 → waits for A → deadlock detected 1s later
```

- One `deadlock_timeout` (1 second) after B started waiting, PostgreSQL found the cycle of waits and **canceled B's statement**. B's transaction was in a failed state, so its `COMMIT` ended as `ROLLBACK`.
- A continued after B rolled back and finished in 3.04 seconds; both rows became `A`.
- PostgreSQL resolves deadlocks itself, but one side's work fails. Locking rows **always in the same order (e.g. ascending id)** prevents them.

## 4-8. Why the deadlock is not in the server log

**Input**

```bash
docker logs --since 2m supabase-db 2>&1 | grep -c 'deadlock detected'
A -c "SELECT name, setting, source FROM pg_settings WHERE name IN ('log_min_messages', 'log_min_error_statement')"
docker inspect -f '{{join .Args " "}}' supabase-db
```

**Output**

```text
0
          name           | setting |    source    
-------------------------+---------+--------------
 log_min_error_statement | error   | default
 log_min_messages        | fatal   | command line
(2 rows)

postgres -c config_file=/etc/postgresql/postgresql.conf -c log_min_messages=fatal
```

**Explanation**

- The error message says to "see server log for query details", but the log has 0 lines with `deadlock detected`.
- The cause is `log_min_messages = fatal`. Its source is `command line`: the container starts PostgreSQL with `-c log_min_messages=fatal`. Supabase is configured not to write messages below FATAL to the server log.
- Command-line settings override `ALTER SYSTEM` (`postgresql.auto.conf`), so `ALTER SYSTEM` cannot change it.

## 4-9. Change the log settings and reproduce again

**Input**

```bash
A -c "ALTER DATABASE lab SET log_min_messages = 'log'" -c "ALTER SYSTEM SET log_lock_waits = on" -c "SELECT pg_reload_conf()"
P -c "SHOW log_min_messages" -c "SHOW log_lock_waits"
P -c "UPDATE jobs SET status = 'ready' WHERE id <= 2"
since=$(date -u +%FT%TZ)
bg A <<'SQL'
BEGIN;
UPDATE jobs SET status = 'A' WHERE id = 1;
\! sleep 2
UPDATE jobs SET status = 'A' WHERE id = 2;
COMMIT;
SQL
sleep 1
bg B <<'SQL'
BEGIN;
UPDATE jobs SET status = 'B' WHERE id = 2;
\! sleep 3
UPDATE jobs SET status = 'B' WHERE id = 1;
COMMIT;
SQL
wait
grep ERROR /tmp/pglab_B.log
P -c "SELECT 1/0"
sleep 1
docker logs --since $since supabase-db 2>&1
```

**Output**

```text
ALTER DATABASE
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 log_min_messages 
------------------
 log
(1 row)

 log_lock_waits 
----------------
 on
(1 row)

UPDATE 2
ERROR:  deadlock detected
ERROR:  division by zero
[local] 2026-12-19 04:35:39.074 UTC [1372] postgres@lab LOG:  process 1372 still waiting for ShareLock on transaction 559450 after 1000.239 ms
[local] 2026-12-19 04:35:39.074 UTC [1372] postgres@lab DETAIL:  Process holding the lock: 1380. Wait queue: 1372.
[local] 2026-12-19 04:35:39.074 UTC [1372] postgres@lab CONTEXT:  while updating tuple (0,15) in relation "jobs"
[local] 2026-12-19 04:35:39.074 UTC [1372] postgres@lab STATEMENT:  UPDATE jobs SET status = 'A' WHERE id = 2;
[local] 2026-12-19 04:35:41.113 UTC [1380] postgres@lab LOG:  process 1380 detected deadlock while waiting for ShareLock on transaction 559449 after 1000.173 ms
[local] 2026-12-19 04:35:41.113 UTC [1380] postgres@lab DETAIL:  Process holding the lock: 1372. Wait queue: .
[local] 2026-12-19 04:35:41.113 UTC [1380] postgres@lab CONTEXT:  while updating tuple (0,14) in relation "jobs"
[local] 2026-12-19 04:35:41.113 UTC [1380] postgres@lab STATEMENT:  UPDATE jobs SET status = 'B' WHERE id = 1;
[local] 2026-12-19 04:35:41.113 UTC [1372] postgres@lab LOG:  process 1372 acquired ShareLock on transaction 559450 after 3039.992 ms
[local] 2026-12-19 04:35:41.113 UTC [1372] postgres@lab CONTEXT:  while updating tuple (0,15) in relation "jobs"
[local] 2026-12-19 04:35:41.113 UTC [1372] postgres@lab STATEMENT:  UPDATE jobs SET status = 'A' WHERE id = 2;
```

**Explanation**

- **`ALTER DATABASE ... SET` overrides command-line settings**, because the precedence is "command line < per database < per role < session". New sessions to `lab` therefore get `log_min_messages = log`.
- With `log_lock_waits = on`, waiting for a lock longer than `deadlock_timeout` (1 second) is logged. Three lines appeared.

| Log line | Meaning |
|---|---|
| `still waiting for ShareLock ... after 1000 ms` | A (1372) has waited more than 1 second. The blocking process and queue are listed too |
| `detected deadlock while waiting ...` | B (1380) detected the deadlock |
| `acquired ShareLock ... after 3039 ms` | A got the lock after 3 seconds |

- However, the `ERROR: deadlock detected` and `ERROR: division by zero` that the clients received did not appear in the server log even after lowering the level. In this image, ERROR-level messages did not reach the server log, and we did not find out why. **To trace lock problems from the log in this environment, rely on the LOG lines from `log_lock_waits`.**

---

[Previous](03-indexes.md) | [Index](README.md) | [Next](05-ddl-locks.md)
