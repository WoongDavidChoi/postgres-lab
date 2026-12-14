# Scenario 3: Reproducing and Analyzing Lock Contention

A hands-on lab that opens several sessions at once to create lock waits on purpose, then uses `pg_stat_activity` and `pg_locks` to find **who is blocking whom** and resolve it.
It covers row lock waits, cancelling and terminating blockers, `lock_timeout`, `FOR UPDATE NOWAIT / SKIP LOCKED`, deadlocks, the lock queue created by DDL, locks taken by `CREATE INDEX`, automatic termination of `idle in transaction` sessions, and lock wait logging.

## Lab Environment

| Item | Value |
|---|---|
| PostgreSQL | 17.6 |
| Setup | Supabase PostgreSQL container running in local Docker (`supabase-db`) |
| Superuser | `supabase_admin` |
| Lab user | `postgres` (owner of the `orders` table) |
| Lab database | `lab` |
| Table | `orders` (2 million rows, including `idx_orders_customer_id` from Scenario 2) |

> **Ground rules for this scenario**
> Most experiments end with `ROLLBACK` so the data is not changed.
> All sessions connect as `postgres`. Because they share a role, `pg_cancel_backend` / `pg_terminate_backend` work without superuser privileges.

---

## 0. Terminal Setup and Monitoring Queries

| Terminal | Role | application_name |
|---|---|---|
| A | Holds the lock | `A` |
| B | Waits for the lock | `B` |
| C | Monitoring and admin commands | `C` |
| D | Used only in step 6 | `D` |

```bash
docker exec -it <container> bash
psql -U postgres -d lab
```

```sql
SET application_name = 'A';   -- A / B / C / D per terminal
```

> **Key concept: autocommit**
> psql autocommits by default, so a lock is released as soon as each statement finishes.
> To hold a lock, open a transaction with `BEGIN` and leave it without `COMMIT`/`ROLLBACK`.
> A `lab=*>` prompt means a transaction is open; `lab=!>` means the transaction was aborted by an error.

### Repeating Both Monitoring Queries Every 2 Seconds

`\watch` repeats **only the last query sent**. If you run the two queries separated by `;` and then `\watch 2`, only the second one repeats.
Ending the first query with **`\;`** makes psql send both as one request, and `\watch` repeats both. (psql 15 and later prints both result sets.)

```sql
SELECT pid,
       application_name           AS app,
       state,
       wait_event_type,
       wait_event,
       pg_blocking_pids(pid)      AS blocked_by,
       now() - xact_start         AS xact_age,
       left(query, 60)            AS query
FROM pg_stat_activity
WHERE datname = 'lab'
  AND pid <> pg_backend_pid()
ORDER BY pid \;
SELECT l.pid,
       a.application_name  AS app,
       l.locktype,
       l.relation::regclass AS rel,
       l.mode,
       l.granted,
       l.transactionid,
       l.virtualxid
FROM pg_locks l
JOIN pg_stat_activity a USING (pid)
WHERE a.datname = 'lab'
  AND l.pid <> pg_backend_pid()
ORDER BY l.pid, l.granted DESC
\watch 2
```

- Queries joined with `\;` are sent as one request and run as **a single implicit transaction** that commits at the end. They only read, so this is harmless, and both results reflect the same moment, which makes them easier to compare.
- Press `Ctrl+C` to stop.

> **Tip: avoid pasting every time**
> Save the block above, without the final `\watch 2` line, as `/tmp/mon.sql` in the container.
> Then run `\i /tmp/mon.sql` once in psql and type `\watch 2`.

| Column | Meaning |
|---|---|
| `state` | `active` (running), `idle` (waiting for a command), `idle in transaction` (transaction open but doing nothing) |
| `wait_event_type = 'Lock'` | Waiting for a lock |
| `pg_blocking_pids(pid)` | Array of pids blocking this session |
| `query` | For `idle` sessions, the **last executed** query |
| `granted` | `t` (true) lock acquired, `f` (false) requested but still waiting |

> **Practical tip:** Usually start with the first query (`blocked_by`, `xact_age`) to see who is blocking whom and for how long. Use the second query (`pg_locks`) to dig into the cause, such as whether it is a row lock or a table lock.

---

## 1. Reproducing a Row Lock Wait

```sql
-- Terminal A
BEGIN;
UPDATE orders SET status = 'PAID' WHERE order_id = 1;
-- leave it without COMMIT
```

Output:

```
BEGIN
Time: 0.437 ms
UPDATE 1
Time: 2.927 ms
```

### Before Running B: Locks Held by A

```
  pid   | app  |        state        | wait_event_type | wait_event | blocked_by |    xact_age     |                         query
--------+------+---------------------+-----------------+------------+------------+-----------------+-------------------------------------------------------
 623205 | A    | idle in transaction | Client          | ClientRead | {}         | 00:00:22.051202 | UPDATE orders SET status = 'PAID' WHERE order_id = 1;
 628101 | B    | idle                | Client          | ClientRead | {}         |                 | SET application_name = 'B';

  pid   | app |   locktype    |          rel           |       mode       | granted | transactionid | virtualxid
--------+-----+---------------+------------------------+------------------+---------+---------------+------------
 623205 | A   | relation      | idx_orders_customer_id | RowExclusiveLock | t       |               |
 623205 | A   | relation      | orders_pkey            | RowExclusiveLock | t       |               |
 623205 | A   | relation      | orders                 | RowExclusiveLock | t       |               |
 623205 | A   | virtualxid    |                        | ExclusiveLock    | t       |               | 87/1561
 623205 | A   | transactionid |                        | ExclusiveLock    | t       |        125547 |
```

(Two idle psql sessions left over from earlier scenarios are omitted.)

- A is `idle in transaction`: it does nothing but keeps the transaction open.
- `transactionid 125547` / `ExclusiveLock`: A's real transaction ID. It is assigned at the first data change, and other sessions that need to wait for A wait on this lock.
- `virtualxid`: a virtual ID every transaction receives when it starts.
- An UPDATE takes `RowExclusiveLock` on **the indexes too**, not just the table.
- There is **no** lock entry for the `order_id = 1` row. Row locks are recorded in the row header's `xmax`, not in the shared-memory lock table. That is why updating millions of rows does not exhaust lock memory.

### Running B: The Wait Begins

```sql
-- Terminal B
UPDATE orders SET status = 'CANCELLED' WHERE order_id = 1;
-- hangs with no result
```

Terminal C:

```
  pid   | app  |        state        | wait_event_type |  wait_event   | blocked_by |    xact_age     |                           query
--------+------+---------------------+-----------------+---------------+------------+-----------------+------------------------------------------------------------
 623205 | A    | idle in transaction | Client          | ClientRead    | {}         | 00:00:46.051049 | UPDATE orders SET status = 'PAID' WHERE order_id = 1;
 628101 | B    | active              | Lock            | transactionid | {623205}   | 00:00:11.325075 | UPDATE orders SET status = 'CANCELLED' WHERE order_id = 1;

  pid   | app |   locktype    |          rel           |       mode       | granted | transactionid | virtualxid
--------+-----+---------------+------------------------+------------------+---------+---------------+------------
 623205 | A   | relation      | idx_orders_customer_id | RowExclusiveLock | t       |               |
 623205 | A   | relation      | orders_pkey            | RowExclusiveLock | t       |               |
 623205 | A   | relation      | orders                 | RowExclusiveLock | t       |               |
 623205 | A   | virtualxid    |                        | ExclusiveLock    | t       |               | 87/1561
 623205 | A   | transactionid |                        | ExclusiveLock    | t       |        125547 |
 628101 | B   | tuple         | orders                 | ExclusiveLock    | t       |               |
 628101 | B   | relation      | orders                 | RowExclusiveLock | t       |               |
 628101 | B   | virtualxid    |                        | ExclusiveLock    | t       |               | 96/2321
 628101 | B   | relation      | orders_pkey            | RowExclusiveLock | t       |               |
 628101 | B   | transactionid |                        | ExclusiveLock    | t       |        125555 |
 628101 | B   | relation      | idx_orders_customer_id | RowExclusiveLock | t       |               |
 628101 | B   | transactionid |                        | ShareLock        | f       |        125547 |
(12 rows)
```

**The key is the last line.**

```
628101 | B | transactionid | ShareLock | f | 125547
```

B requested a `ShareLock` on **A's transaction 125547** but has not received it (`granted = f`). This means "wait until A's transaction ends," and it matches `wait_event = transactionid` and `blocked_by = {623205}` in the first result.

| Observation | Explanation |
|---|---|
| Why `ShareLock` for an UPDATE? | B's locks for modifying the row are separate (table `RowExclusiveLock`, row `tuple` lock). The `ShareLock` on a transaction ID is a mechanism for "wait until that transaction ends." Several sessions may wait at once, so it uses Share mode, which does not conflict with other waiters and conflicts only with the owner's `ExclusiveLock`. |
| `tuple` / `ExclusiveLock` (t) | Shows that B is **first in the queue** for this row. A third session trying to modify the same row would wait on this tuple lock behind B. Tuple locks enter the lock table only when a wait occurs. |
| B also holds transactionid 125555 | The UPDATE code secures its own transaction ID before modifying the row. Every session with a transaction ID holds an `ExclusiveLock` on its own ID. |
| 125547 → 125555 | Other sessions (such as Supabase background jobs) used transaction IDs in between. |
| All relation locks are `t` | There is no conflict at the table level. The conflict is only on one row. |

> **How to identify a row lock wait:** If the waiting entry has `locktype = transactionid`, `granted = f`, and the waiting session holds a `tuple` lock, sessions are fighting over a single row. The session holding that `transactionid` with `ExclusiveLock` is the blocker.
> A table lock wait shows `locktype = relation`, `granted = f` instead (see step 6).

### Resolution

```sql
-- Terminal A
ROLLBACK;
```

B's UPDATE finishes immediately with `UPDATE 1`. B autocommits, so `order_id = 1` is saved as `CANCELLED`.

---

## 2. Forcibly Removing the Blocker

Recreate the situation from step 1.

```sql
-- Terminal A
BEGIN;
UPDATE orders SET status = 'PAID' WHERE order_id = 1;
```

```sql
-- Terminal B
UPDATE orders SET status = 'CANCELLED' WHERE order_id = 1;   -- waits
```

### 2-1. Cancel the Waiter: `pg_cancel_backend`

```sql
SELECT pg_cancel_backend(628101);   -- B's pid
```

```
 pg_cancel_backend
-------------------
 t
(1 row)
```

Terminal B:

```
ERROR:  canceling statement due to user request
CONTEXT:  while updating tuple (15728,101) in relation "orders"
Time: 40035.026 ms (00:40.035)
lab=>
```

- B waited 40 seconds before being cancelled. **Only the statement is cancelled**; the session stays alive.
- `tuple (15728,101)`: the physical location (ctid) of the row it was waiting for, slot 101 on page 15728 (an 8 KB block).

```sql
SELECT ctid, order_id, status FROM orders WHERE order_id = 1;
```

- A's lock is unchanged (A's prompt is `lab=*>`).

> **Note:** In this lab, `pg_cancel_backend` was run from terminal A (the blocker itself), with the same result. Any session of the same `postgres` role can cancel. Still, run admin commands from terminal C so the roles do not get mixed up.

### 2-2. Terminate the Blocker: `pg_terminate_backend`

Run B's UPDATE again so it waits, then:

```sql
SELECT pg_terminate_backend(623205);   -- A's pid
```

Output (run from terminal A, so A terminated itself):

```
FATAL:  terminating connection due to administrator command
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
The connection to the server was lost. Attempting reset: Succeeded.
Time: 28.264 ms
```

- The server terminated only A's backend process. "Terminated abnormally" is a generic psql message; the server did not crash.
- A's open transaction is **rolled back automatically**, the lock is released, and B's UPDATE completes.
- `Attempting reset: Succeeded.`: psql reconnected automatically. It is a **new session**, so the pid changes and `application_name` reverts to the default `psql`. (This is why A appears as `629892 | psql` in later output.)

> **Caution:** `pg_cancel_backend` has no effect on an `idle in transaction` session, because no statement is running. An idle blocker must be removed with `pg_terminate_backend`.

---

## 3. lock_timeout: Not Waiting Forever

```sql
-- Terminal A
BEGIN;
UPDATE orders SET status = 'PAID' WHERE order_id = 1;
```

```sql
-- Terminal B
SET lock_timeout = '3s';
UPDATE orders SET status = 'CANCELLED' WHERE order_id = 1;
```

Output:

```
SET
Time: 0.402 ms
ERROR:  canceling statement due to lock timeout
CONTEXT:  while updating tuple (15728,103) in relation "orders"
Time: 3000.891 ms (00:03.001)
```

- B gave up on its own after exactly 3 seconds.
- A manual cancel reports `user request`; a timeout reports `lock timeout`, so the cause is distinguishable.
- **The ctid changed from 101 to 103.** A PostgreSQL UPDATE does not modify a row in place; it **creates a new version and leaves the old one as a dead tuple.** The earlier UPDATEs placed new versions in later slots of the same page. (Connects to Scenario 5, VACUUM.)

| Setting | Meaning |
|---|---|
| `lock_timeout` | Limits only the time spent waiting for a lock. **0 (the default) means no timeout, i.e., wait forever** |
| `statement_timeout` | Limits the total statement run time (including lock waits) |

Cleanup:

```sql
-- Terminal B
RESET lock_timeout;    -- SET applies only to this session, so revert it
-- Terminal A
ROLLBACK;
```

---

## 4. SELECT ... FOR UPDATE / NOWAIT / SKIP LOCKED

`FOR UPDATE` locks rows you are about to modify based on what you read, so other sessions cannot change them in between (for example, reading a balance and deducting from it, or checking stock and decreasing it).

### 4-1. FOR UPDATE

```sql
-- Terminal A
BEGIN;
SELECT order_id, status FROM orders WHERE order_id = 2 FOR UPDATE;
```

```sql
-- Terminal B
SELECT order_id, status FROM orders WHERE order_id = 2;              -- returns immediately
SELECT order_id, status FROM orders WHERE order_id = 2 FOR UPDATE;   -- waits
```

Output:

```
 order_id | status
----------+--------
        2 | PAID
(1 row)

Time: 0.853 ms
                         ← the second SELECT waits with no result
```

- **A plain SELECT does not wait for row locks.** It reads the version visible in its snapshot. Readers and writers not blocking each other is the core of MVCC.
- `FOR UPDATE` requests the same row lock as an UPDATE, so it waits. Its table-level lock is **`RowShareLock`**, one step weaker than `RowExclusiveLock`.

Cancel B with `Ctrl+C`.

### 4-2. NOWAIT

```sql
-- Terminal B
SELECT order_id FROM orders WHERE order_id = 2 FOR UPDATE NOWAIT;
```

```
ERROR:  could not obtain lock on row in relation "orders"
Time: 0.878 ms
```

- It fails immediately without waiting. The error message also differs from `lock timeout`, so an application can tell right away that "someone else is working on it."
- `lock_timeout = 0` means wait forever, so it is not the same as NOWAIT. The closest setting is a very short value such as `lock_timeout = '1ms'`.

### 4-3. SKIP LOCKED (Work Queue Pattern)

```sql
-- Terminal A
ROLLBACK;
BEGIN;
SELECT order_id FROM orders
WHERE status = 'NEW'
ORDER BY order_id
LIMIT 3
FOR UPDATE SKIP LOCKED;
```

```
 order_id
----------
        3
        4
       14
(3 rows)
```

```sql
-- Terminal B
BEGIN;
SELECT order_id FROM orders
WHERE status = 'NEW'
ORDER BY order_id
LIMIT 3
FOR UPDATE SKIP LOCKED;
```

```
 order_id
----------
       27
       32
       33
(3 rows)

Time: 0.972 ms
```

| Worker | Rows received | Wait |
|---|---|---|
| A | 3, 4, 14 | None |
| B | 27, 32, 33 | None (locked rows skipped) |

- The gaps in the numbers are rows whose status is not `NEW` (about 1/6 of rows are NEW).
- With plain `FOR UPDATE`, B would wait for A at row 3. Adding workers would not raise throughput because they would queue in a single line.
- `SKIP LOCKED` means "skip rows that are locked," so its effect shows up in the later session. In practice you cannot know which worker arrives first, so **every worker uses the same query**.
- Locked rows are omitted from the result, so do not use it for exact counts or reports.

```sql
-- Terminals A and B
ROLLBACK;
```

---

## 5. Deadlock

**The order matters.**

```sql
-- ① Terminal A
BEGIN;
UPDATE orders SET amount = amount + 1 WHERE order_id = 10;
-- ② Terminal B
BEGIN;
UPDATE orders SET amount = amount + 1 WHERE order_id = 20;
-- ③ Terminal A
UPDATE orders SET amount = amount + 1 WHERE order_id = 20;   -- waits for B
-- ④ Terminal B
UPDATE orders SET amount = amount + 1 WHERE order_id = 10;   -- waits for A → cycle
```

Output of ④ (terminal B):

```
ERROR:  deadlock detected
DETAIL:  Process 628101 waits for ShareLock on transaction 125752; blocked by process 629892.
Process 629892 waits for ShareLock on transaction 125756; blocked by process 628101.
HINT:  See server log for query details.
CONTEXT:  while updating tuple (0,10) in relation "orders"
Time: 1001.011 ms (00:01.001)
```

| Session | pid | Own transaction | Waiting for |
|---|---|---|---|
| B | 628101 | 125756 | A's 125752 (order_id 10) |
| A | 629892 | 125752 | B's 125756 (order_id 20) |

- This is the row lock wait from step 1 running in both directions and forming a cycle.
- **1001 ms**: deadlock detection runs only once a lock wait exceeds `deadlock_timeout` (default 1 second). The check is expensive, so it does not run on every wait.
- **Why B was the victim:** A started waiting first at ③, but when A's 1-second check ran, B had not yet run ④, so there was no cycle. One second after B began waiting, B's check found the completed cycle, and B aborted its own transaction.
- `tuple (0,10)`: `order_id = 10` had never been modified, so it is still in its original location (page 0, slot 10).
- The victim B is in an aborted state (`lab=!>`) and accepts only `ROLLBACK`. A's ③ completes once B's lock is released, but **A's transaction is still open**, so it must be ended explicitly.

```sql
-- Terminals A and B
ROLLBACK;
```

```sql
SELECT datname, deadlocks FROM pg_stat_database WHERE datname = 'lab';
```

```
 datname | deadlocks
---------+-----------
 lab     |         1
(1 row)
```

- This is a cumulative count, so in production you monitor its **rate of increase**. Which queries were involved is recorded in the server log (see step 9).

> **Prevention:** When modifying multiple rows, always lock them in the same order (for example, ascending `order_id`) and no cycle can form.

---

## 6. The Lock Queue Created by DDL (The Most Dangerous Pattern)

```sql
-- ① Terminal A: keep an ordinary read transaction open
BEGIN;
SELECT count(*) FROM orders WHERE order_id < 100;
```

```sql
-- ② Terminal B: add a column (needs AccessExclusiveLock)
ALTER TABLE orders ADD COLUMN note text;   -- waits
```

```sql
-- ③ Terminal D
SET application_name = 'D';
SELECT * FROM orders WHERE order_id = 5;   -- this waits too!
```

Terminal C:

```
  pid   | app  |        state        | wait_event_type | wait_event | blocked_by |    xact_age     |                       query
--------+------+---------------------+-----------------+------------+------------+-----------------+---------------------------------------------------
 628101 | B    | active              | Lock            | relation   | {629892}   | 00:00:27.617771 | ALTER TABLE orders ADD COLUMN note text;
 629892 | psql | idle in transaction | Client          | ClientRead | {}         | 00:00:46.217224 | SELECT count(*) FROM orders WHERE order_id < 100;
 630685 | D    | active              | Lock            | relation   | {628101}   | 00:00:09.099541 | SELECT * FROM orders WHERE order_id = 5;

  pid   | app  |   locktype    |          rel           |        mode         | granted | transactionid | virtualxid
--------+------+---------------+------------------------+---------------------+---------+---------------+------------
 628101 | B    | transactionid |                        | ExclusiveLock       | t       |        125833 |
 628101 | B    | virtualxid    |                        | ExclusiveLock       | t       |               | 96/2335
 628101 | B    | relation      | orders                 | AccessExclusiveLock | f       |               |
 629892 | psql | relation      | orders_pkey            | AccessShareLock     | t       |               |
 629892 | psql | relation      | idx_orders_customer_id | AccessShareLock     | t       |               |
 629892 | psql | virtualxid    |                        | ExclusiveLock       | t       |               | 8/1958
 629892 | psql | relation      | orders                 | AccessShareLock     | t       |               |
 630685 | D    | virtualxid    |                        | ExclusiveLock       | t       |               | 65/1243
 630685 | D    | relation      | orders                 | AccessShareLock     | f       |               |
(9 rows)
```

(A shows as `psql` because its name was not set again after reconnecting in step 2-2.)

**Wait chain**

```
A (629892)  orders AccessShareLock        granted = t   ← idle in transaction for 46 s
  └ B (628101)  orders AccessExclusiveLock  granted = f   blocked_by {A}
      └ D (630685)  orders AccessShareLock    granted = f   blocked_by {B}
```

- D's `AccessShareLock` is the same mode as A's and does not conflict with it, yet D waits. **It is queued behind B**, which is why D's `blocked_by` is B, not A.
- The wait shows `wait_event = relation`, `locktype = relation`: a **table lock wait**, distinct from a row lock wait (`transactionid`).
- A ran only one SELECT, but it keeps holding `AccessShareLock` as long as the transaction stays open.
- In production, every query on that table piles up at this point and connections run out.

### Resolution and Prevention

```sql
-- Terminal A
ROLLBACK;     -- B's ALTER and D's SELECT are released in turn
```

Set a short `lock_timeout` before DDL so it gives up quickly and can be retried if it cannot get the lock.

```sql
SET lock_timeout = '2s';
ALTER TABLE orders DROP COLUMN note;
-- with a blocker: ERROR:  canceling statement due to lock timeout
RESET lock_timeout;
```

### Lock Mode Summary

| Lock mode | Taken by | Typical conflicts |
|---|---|---|
| `AccessShareLock` | `SELECT` | `ALTER TABLE`, `DROP`, `TRUNCATE`, `VACUUM FULL` |
| `RowShareLock` | `SELECT ... FOR UPDATE/SHARE` | `AccessExclusiveLock`, `ExclusiveLock` |
| `RowExclusiveLock` | `INSERT` / `UPDATE` / `DELETE` | `CREATE INDEX` (non-concurrent), DDL |
| `ShareUpdateExclusiveLock` | `VACUUM`, `ANALYZE`, `CREATE INDEX CONCURRENTLY` | Itself, DDL |
| `ShareLock` | `CREATE INDEX` | `INSERT` / `UPDATE` / `DELETE` |
| `AccessExclusiveLock` | Most `ALTER TABLE`, `DROP`, `TRUNCATE` | **Everything** (including `SELECT`) |

---

## 7. CREATE INDEX vs CREATE INDEX CONCURRENTLY

```sql
-- Terminal A
CREATE INDEX idx_orders_created_at ON orders (created_at);
```

```
CREATE INDEX
Time: 825.196 ms
```

It finished in 0.8 seconds, too fast to run B's UPDATE in between. A plain `CREATE INDEX` can run inside a transaction, so hold the lock that way to observe it.

```sql
-- Terminal A
DROP INDEX idx_orders_created_at;
BEGIN;
CREATE INDEX idx_orders_created_at ON orders (created_at);
-- do not COMMIT
```

```sql
-- Terminal B
UPDATE orders SET amount = amount WHERE order_id = 30;   -- waits
```

- In terminal C, A holds `ShareLock` on `orders` (t) and B's `RowExclusiveLock` is (**f**). A plain `CREATE INDEX` **blocks writes.**
- `ROLLBACK` in A releases B and cancels the index build.

```sql
CREATE INDEX CONCURRENTLY idx_orders_created_at ON orders (created_at);
```

- `CONCURRENTLY` takes `ShareUpdateExclusiveLock` and does not block INSERT/UPDATE/DELETE.
- In exchange, it scans the table twice and takes longer, cannot run inside a transaction block (`BEGIN`), and can leave an `INVALID` index if it fails.

---

## 8. Automatically Ending idle in transaction Sessions

```sql
-- Terminal A
ROLLBACK;
SET idle_in_transaction_session_timeout = '10s';
BEGIN;
SELECT 1;
-- wait more than 10 seconds
SELECT 2;
```

Output:

```
ROLLBACK
SET
BEGIN
 ?column?
----------
        1
(1 row)

lab=*> SELECT 2;
FATAL:  terminating connection due to idle-in-transaction timeout
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
The connection to the server was lost. Attempting reset: Succeeded.
```

- The connection was closed the moment 10 seconds passed; psql noticed when it sent the next query. The open transaction is rolled back automatically.
- The reconnected session does not have this setting. `SET` applies only to that session; to keep it in effect, use `ALTER ROLE ... SET` or `ALTER DATABASE ... SET`.

Query to find such sessions:

```sql
SELECT pid, application_name, state,
       now() - xact_start    AS xact_age,
       now() - state_change  AS idle_for
FROM pg_stat_activity
WHERE state = 'idle in transaction'
ORDER BY xact_start;
```

> `idle in transaction` sessions not only hold locks but also prevent VACUUM from cleaning up old row versions. (Connects to Scenario 5.)

---

## 9. Logging Lock Waits to the Server Log

Past lock problems cannot be seen with real-time monitoring, so **the log is the first place to look in post-incident analysis.**

```sql
-- psql -U supabase_admin -d lab
ALTER SYSTEM SET log_lock_waits = on;
SELECT pg_reload_conf();
```

Lock waits longer than `deadlock_timeout` (1 second) are logged. Check from the host:

```bash
docker logs supabase-db 2>&1 | grep -i -A 2 "still waiting"
```

### Troubleshooting: Nothing in the Log

**① Check where logs go**

```sql
SHOW log_lock_waits;
SHOW logging_collector;
SHOW log_destination;
SELECT pg_current_logfile();
```

```
 log_lock_waits
----------------
 on

 logging_collector
-------------------
 off

 log_destination
-----------------
 stderr

 pg_current_logfile
--------------------

```

- `logging_collector = off`, `log_destination = stderr`: there is no log file, and all logs go to stderr. Docker stores them on the host, so they can only be read with `docker logs`.

```bash
docker inspect --format '{{.LogPath}}' supabase-db
# /var/lib/docker/containers/<container-id>/<container-id>-json.log
```

**② Check the log level**

```bash
docker logs supabase-db --tail 30
docker logs supabase-db 2>&1 | grep -ci "deadlock"
```

```
[local] 2026-12-12 04:05:09.432 UTC [623205] postgres@lab FATAL:  terminating connection due to administrator command
[local] 2026-12-12 04:05:09.432 UTC [623205] postgres@lab STATEMENT:  SELECT pg_terminate_backend(623205);
[local] 2026-12-12 04:23:19.555 UTC [629892] postgres@lab FATAL:  terminating connection due to idle-in-transaction timeout
0
```

The recent lines are all `FATAL`, and there are zero deadlock entries.

```sql
SHOW log_min_messages;
```

```
 log_min_messages
------------------
 fatal
```

**Cause:** With `log_min_messages = fatal`, only FATAL and PANIC are logged. Both `still waiting` (LOG) and the deadlock error (ERROR) were filtered out.

> For the server log, the level order is `DEBUG < INFO < NOTICE < WARNING < ERROR < LOG < FATAL < PANIC`. LOG ranks above ERROR, so LOG messages are still written up to `error` and are dropped only from `fatal`. The PostgreSQL default is `warning`.

**③ ALTER SYSTEM has no effect**

```sql
ALTER SYSTEM SET log_min_messages = 'warning';
SELECT pg_reload_conf();
SHOW log_min_messages;
```

```
ALTER SYSTEM
 pg_reload_conf
----------------
 t

 log_min_messages
------------------
 fatal
```

Check where the value comes from.

```sql
SELECT setting, source, sourcefile, sourceline
FROM pg_settings WHERE name = 'log_min_messages';
```

```
 setting |    source    | sourcefile | sourceline
---------+--------------+------------+------------
 fatal   | command line |            |
```

```sql
SELECT d.datname, r.rolname, s.setconfig
FROM pg_db_role_setting s
LEFT JOIN pg_database d ON d.oid = s.setdatabase
LEFT JOIN pg_roles    r ON r.oid = s.setrole;
```

(No `log_min_messages` in any role- or database-level setting.)

**Cause:** The container starts Postgres with the command-line option `-c log_min_messages=fatal`. Setting precedence is:

```
postgresql.conf < postgresql.auto.conf (ALTER SYSTEM) < command line (-c)
  < ALTER DATABASE < ALTER ROLE < session SET
```

`ALTER SYSTEM` ranks below the command line, so it cannot win.

**④ Fix: override at the database level**

```sql
-- supabase_admin
ALTER DATABASE lab SET log_min_messages = 'warning';
ALTER SYSTEM RESET log_min_messages;   -- remove the ineffective setting
SELECT pg_reload_conf();
```

Database- and role-level settings apply **only to newly connected sessions**.

```
lab=> SHOW log_min_messages;
 log_min_messages
------------------
 warning
```

- `log_min_messages` is applied per session. The **waiting session** writes `still waiting`, so that session's value must be low enough to keep LOG messages.
- This applies only to `lab`; other databases are still `fatal`. To change it permanently, edit the option in the db service's `command:` in docker-compose.yml and restart.

**⑤ Verify**

Reconnect A and B, reproduce the row lock wait from step 1, wait about 2 seconds, then:

```bash
docker logs supabase-db 2>&1 | grep -i "waiting"
```

```
[local] 2026-12-12 04:42:01.552 UTC [633037] postgres@lab LOG:  process 633037 still waiting for ShareLock on transaction 126167 after 1000.220 ms
```

- This is the `transactionid` `ShareLock` `granted = f` entry from `pg_locks`, recorded in the log.
- Adding `-A 2` also shows the following DETAIL line with the blocker pid and wait queue (`Process holding the lock`, `Wait queue`).
- When the wait ends, an `acquired ShareLock on transaction ... after ... ms` line records the total wait time.

> **Production recommendations**
> - Self-hosted Supabase's `log_min_messages = fatal` hides important signals such as lock waits and deadlocks. Changing it to `warning` is recommended.
> - Recreating the container also discards `docker logs`. Set `logging_collector = on` and point `log_directory` at a mounted volume so logs are kept as files, and configure log rotation. (Changing `logging_collector` requires a restart.)

---

## 10. Cleanup

```sql
SELECT pid, application_name, state FROM pg_stat_activity
WHERE datname = 'lab' AND state LIKE 'idle in transaction%';
```

```
 pid | application_name | state
-----+------------------+-------
(0 rows)
```

```
lab=> \d orders
 ...
 note        | text                        |           |          |
Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)
    "idx_orders_created_at" btree (created_at)
    "idx_orders_customer_id" btree (customer_id)
```

Remove the column and index created during the lab.

```sql
ALTER TABLE orders DROP COLUMN note;
DROP INDEX idx_orders_created_at;
```

- Keep `ALTER DATABASE lab SET log_min_messages = 'warning'` for the next scenarios.

---

## Key Takeaways

| Situation | How to detect | Fix |
|---|---|---|
| Row lock wait | `wait_event = transactionid`, `blocked_by`, `transactionid ShareLock granted = f` | Blocker COMMIT/ROLLBACK, or `pg_terminate_backend` |
| Cancel only the waiting statement | — | `pg_cancel_backend` (no effect on idle blockers) |
| Avoid waiting forever | `ERROR: ... lock timeout` | `lock_timeout` (0 means wait forever), `NOWAIT` |
| Work queue contention | — | `FOR UPDATE SKIP LOCKED` |
| Deadlock | `ERROR: deadlock detected`, `pg_stat_database.deadlocks` | Lock rows in a consistent order |
| DDL lock queue | `locktype = relation`, sessions piled up behind `AccessExclusiveLock granted = f` | `lock_timeout` before DDL; clear long transactions first |
| Writes blocked during index build | `ShareLock` vs `RowExclusiveLock granted = f` | `CREATE INDEX CONCURRENTLY` |
| Abandoned transactions | `state = idle in transaction` | `idle_in_transaction_session_timeout` |
| Past lock problems | Server log `still waiting`, `deadlock detected` | `log_lock_waits = on`, and confirm `log_min_messages` keeps LOG messages |

Scenario 4 covers backup, restore, and WAL.
