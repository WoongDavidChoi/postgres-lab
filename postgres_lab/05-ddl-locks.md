# 5. DDL locks and safety settings

Look at the waits caused by ALTER TABLE and CREATE INDEX, and the protective settings used in production.

## At a glance

```text
A: SELECT (transaction left open)  AccessShareLock         held
B: ALTER TABLE                     AccessExclusiveLock     waits ← A
C: SELECT                          AccessShareLock         waits ← B   (even though it doesn't conflict with A!)
```

| Operation | Table lock | Plain SELECT | Plain UPDATE |
|---|---|---|---|
| Most `ALTER TABLE` | AccessExclusiveLock | Blocked | Blocked |
| `CREATE INDEX` | ShareLock | Allowed | **Blocked** |
| `CREATE INDEX CONCURRENTLY` | ShareUpdateExclusiveLock | Allowed | Allowed |
| `VACUUM FULL` | AccessExclusiveLock | Blocked | Blocked |

## 5-1. The queue created by ALTER TABLE

**Input**

```bash
bg A <<'SQL'
BEGIN;
SELECT count(*) FROM orders WHERE order_id <= 10;
\! sleep 10
COMMIT;
SQL
sleep 1
bg B <<'SQL'
ALTER TABLE orders ADD COLUMN note text;
SQL
sleep 1
bg C <<'SQL'
SELECT order_id, status FROM orders WHERE order_id = 2;
SQL
sleep 2
mon
P -c "SELECT a.application_name AS app, l.mode, l.granted FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'orders'::regclass AND a.application_name IN ('A','B','C') ORDER BY app"
```

**Output**

```text
 pid  | app |        state        | wait_type | wait_event | blocked_by |                     query                     
------+-----+---------------------+-----------+------------+------------+-----------------------------------------------
 1402 | A   | idle in transaction | Client    | ClientRead | {}         | SELECT count(*) FROM orders WHERE order_id <=
 1410 | B   | active              | Lock      | relation   | {1402}     | ALTER TABLE orders ADD COLUMN note text;
 1417 | C   | active              | Lock      | relation   | {1410}     | SELECT order_id, status FROM orders WHERE ord
(3 rows)

 app |        mode         | granted 
-----+---------------------+---------
 A   | AccessShareLock     | t
 B   | AccessExclusiveLock | f
 C   | AccessShareLock     | f
(3 rows)
```

**Explanation**

- A ran one SELECT and left its transaction open, so it keeps holding `AccessShareLock`.
- B's `ALTER TABLE` needs `AccessExclusiveLock` and waits for A.
- **C is an ordinary SELECT, yet it waits behind B** (`blocked_by = {B}`). A and C do not conflict, but locks are granted in arrival order, so C cannot jump ahead of B.
- In production this shows up as "I only added a column and the whole site froze" — the most dangerous pattern here.

## 5-2. Results after the queue clears

**Input**

```bash
wait
echo '--- B'; cat /tmp/pglab_B.log
echo '--- C'; cat /tmp/pglab_C.log
```

**Output**

```text
--- B
Timing is on.
ALTER TABLE orders ADD COLUMN note text;
ALTER TABLE
Time: 9016.085 ms (00:09.016)
--- C
Timing is on.
SELECT order_id, status FROM orders WHERE order_id = 2;
 order_id | status 
----------+--------
        2 | DONE
(1 row)

Time: 7990.602 ms (00:07.991)
```

**Explanation**

- When A committed, B finished after 9 seconds and C got its result after 8.
- Adding the column itself is instant. All the time was spent waiting.

## 5-3. Put a lock_timeout on DDL

**Input**

```bash
bg A <<'SQL'
BEGIN;
SELECT count(*) FROM orders WHERE order_id <= 10;
\! sleep 8
COMMIT;
SQL
sleep 1
P <<'SQL'
\timing on
SET lock_timeout = '2s';
ALTER TABLE orders DROP COLUMN note;
SQL
P <<'SQL'
\timing on
SELECT order_id, status FROM orders WHERE order_id = 2;
SQL
wait
P -c "ALTER TABLE orders DROP COLUMN note"
```

**Output**

```text
Timing is on.
SET
Time: 0.312 ms
ERROR:  canceling statement due to lock timeout
Time: 2000.649 ms (00:02.001)
Timing is on.
 order_id | status 
----------+--------
        2 | DONE
(1 row)

Time: 1.046 ms
ALTER TABLE
```

**Explanation**

- With `lock_timeout = '2s'` on the DDL, it gives up after 2 seconds, so sessions queued behind it wait at most 2 seconds.
- The SELECT run after it gave up finished in 1 ms. A was still open, but SELECTs do not conflict with each other.
- After A ended, the retried `ALTER TABLE` succeeded. In production, apply DDL **with a short `lock_timeout` and retry until it succeeds.**

## 5-4. CREATE INDEX blocks writes

**Input**

```bash
bg B <<'SQL'
SET maintenance_work_mem = '1MB';
SET max_parallel_maintenance_workers = 0;
CREATE INDEX idx_orders_md5 ON orders (md5(order_id::text));
SQL
sleep 1
P -c "SELECT a.application_name AS app, l.mode, l.granted FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'orders'::regclass AND a.application_name = 'B'"
P <<'SQL'
\timing on
UPDATE orders SET status = status WHERE order_id = 3;
SQL
wait
cat /tmp/pglab_B.log
```

**Output**

```text
 app |   mode    | granted 
-----+-----------+---------
 B   | ShareLock | t
(1 row)

Timing is on.
UPDATE 1
Time: 3638.347 ms (00:03.638)
Timing is on.
SET maintenance_work_mem = '1MB';
SET
Time: 0.293 ms
SET max_parallel_maintenance_workers = 0;
SET
Time: 0.142 ms
CREATE INDEX idx_orders_md5 ON orders (md5(order_id::text));
CREATE INDEX
Time: 4728.790 ms (00:04.729)
```

**Explanation**

- To make the comparison visible, the index uses an expensive expression (`md5(order_id::text)`) with less memory and fewer parallel workers. The build took 4.7 seconds.
- `CREATE INDEX` holds `ShareLock`: it allows SELECT but blocks INSERT, UPDATE and DELETE.
- A single-row UPDATE waited 3.6 seconds — all writes stop until the index is done.

## 5-5. CREATE INDEX CONCURRENTLY does not block writes

**Input**

```bash
P -c "DROP INDEX idx_orders_md5"
bg B <<'SQL'
SET maintenance_work_mem = '1MB';
SET max_parallel_maintenance_workers = 0;
CREATE INDEX CONCURRENTLY idx_orders_md5 ON orders (md5(order_id::text));
SQL
sleep 1
P -c "SELECT a.application_name AS app, l.mode, l.granted FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'orders'::regclass AND a.application_name = 'B'"
P <<'SQL'
\timing on
UPDATE orders SET status = status WHERE order_id = 3;
SQL
wait
cat /tmp/pglab_B.log
```

**Output**

```text
DROP INDEX
 app |           mode           | granted 
-----+--------------------------+---------
 B   | ShareUpdateExclusiveLock | t
(1 row)

Timing is on.
UPDATE 1
Time: 2.166 ms
Timing is on.
SET maintenance_work_mem = '1MB';
SET
Time: 0.606 ms
SET max_parallel_maintenance_workers = 0;
SET
Time: 0.281 ms
CREATE INDEX CONCURRENTLY idx_orders_md5 ON orders (md5(order_id::text));
CREATE INDEX
Time: 5105.857 ms (00:05.106)
```

**Explanation**

- `CONCURRENTLY` holds `ShareUpdateExclusiveLock`. The same UPDATE finished in 2.2 ms.
- In exchange it scans the table twice and waits for running transactions, so it takes longer (5.1 s vs 4.7 s).
- It cannot run inside a transaction block (`BEGIN ... COMMIT`). If it fails midway it leaves an `INVALID` index that must be dropped and rebuilt.
- Use `CREATE INDEX CONCURRENTLY` on tables in service.

## 5-6. Terminate sessions idle in a transaction

**Input**

```bash
P <<'SQL'
SET idle_in_transaction_session_timeout = '3s';
BEGIN;
SELECT count(*) FROM jobs;
\! sleep 5
SELECT count(*) FROM jobs;
SQL
docker logs --since 30s supabase-db 2>&1 | grep -i 'idle-in-transaction'
```

**Output**

```text
SET
BEGIN
 count 
-------
    10
(1 row)

FATAL:  terminating connection due to idle-in-transaction timeout
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
connection to server was lost
[local] 2026-12-19 04:36:14.186 UTC [1558] postgres@lab FATAL:  terminating connection due to idle-in-transaction timeout
```

**Explanation**

- With `idle_in_transaction_session_timeout = '3s'`, the server terminates a session that sits idle in a transaction for more than 3 seconds. The second SELECT, sent after 5 seconds of idling, failed.
- It is FATAL level, so it was written to the server log even with the logging setup from 4-8.
- Most problems in chapters 4 and 5 were caused by sessions like this. Setting this to a few minutes on production databases is recommended. Supabase itself sets it to 60 seconds for the `supabase_auth_admin` role.

## 5-7. Clean up

**Input**

```bash
P -c "DROP TABLE jobs" -c "DROP INDEX idx_orders_md5" -c "SELECT order_id, amount FROM orders WHERE order_id = 1"
```

**Output**

```text
DROP TABLE
DROP INDEX
 order_id | amount 
----------+--------
        1 | 936.60
(1 row)
```

**Explanation**

The lab table and index are dropped. Every UPDATE in chapter 4 was rolled back or canceled, so `amount` for `order_id = 1` still has its original value.

---

[Previous](04-row-locks.md) | [Index](README.md) | [Next](06-mvcc.md)
