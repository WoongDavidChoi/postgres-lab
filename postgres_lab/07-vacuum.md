# 7. VACUUM and bloat

See how dead tuples accumulate, and the difference between VACUUM, autovacuum and VACUUM FULL.

## At a glance

| Stage | Table | Indexes | Dead tuples |
|---|---|---|---|
| Start | 118 MB | 163 MB | 0 |
| Update 1M rows | 177 MB | 326 MB | 1,000,000 |
| VACUUM | 177 MB (31% free) | 326 MB | 0 |
| Update another 1M rows | 177 MB (free space reused) | | |
| VACUUM FULL | 118 MB | 163 MB | 0 |

| Command | Removes dead tuples | File size | Locks |
|---|---|---|---|
| `VACUUM` | Yes | Unchanged (only empty pages at the end are truncated) | Reads and writes allowed |
| `VACUUM FULL` | Yes | Shrinks (rewrites the table) | **Blocks everything** |

## 7-1. Check the starting state

**Input**

```bash
P <<'SQL'
ALTER TABLE orders SET (autovacuum_enabled = off);
SELECT n_live_tup, n_dead_tup, autovacuum_count, pg_size_pretty(pg_table_size('orders')) AS table_size
FROM pg_stat_user_tables WHERE relname = 'orders';
SELECT tuple_count, dead_tuple_count, round(dead_tuple_percent::numeric, 1) AS dead_pct, round(free_percent::numeric, 1) AS free_pct
FROM pgstattuple('orders');
SQL
```

**Output**

```text
ALTER TABLE
 n_live_tup | n_dead_tup | autovacuum_count | table_size 
------------+------------+------------------+------------
    2000000 |         25 |                0 | 118 MB
(1 row)

 tuple_count | dead_tuple_count | dead_pct | free_pct 
-------------+------------------+----------+----------
     2000000 |                3 |      0.0 |      0.3
(1 row)
```

**Explanation**

- Autovacuum is turned off for this table for now so it does not disturb the results. 7-7 turns it back on.
- `pgstattuple` reads the whole table and gives exact values. `n_dead_tup` in `pg_stat_user_tables` is an estimate and can differ slightly, like the 25 here.

## 7-2. Update half the rows to create bloat

**Input**

```bash
P <<'SQL'
\timing on
UPDATE orders SET amount = amount + 0.01 WHERE order_id % 2 = 0;
SQL
P <<'SQL'
SELECT n_live_tup, n_dead_tup, pg_size_pretty(pg_table_size('orders')) AS table_size, pg_size_pretty(pg_indexes_size('orders')) AS index_size
FROM pg_stat_user_tables WHERE relname = 'orders';
SELECT tuple_count, dead_tuple_count, round(dead_tuple_percent::numeric, 1) AS dead_pct, round(free_percent::numeric, 1) AS free_pct
FROM pgstattuple('orders');
SQL
```

**Output**

```text
Timing is on.
UPDATE 1000000
Time: 19010.734 ms (00:19.011)
 n_live_tup | n_dead_tup | table_size | index_size 
------------+------------+------------+------------
    2000000 |    1000024 | 177 MB     | 326 MB
(1 row)

 tuple_count | dead_tuple_count | dead_pct | free_pct 
-------------+------------------+----------+----------
     2000000 |          1000000 |     31.0 |      0.3
(1 row)
```

**Explanation**

- Updating 1 million rows took 19 seconds.
- The table grew from 118 MB to 177 MB, and **the indexes doubled from 163 MB to 326 MB.** The pages were full (fillfactor 100), so no update could be HOT — and `amount` is an `INCLUDE` column of the composite index, so it was not eligible anyway. All three indexes got new entries.
- 1,000,000 dead tuples, 31% of the table.

## 7-3. VACUUM frees space but the size stays

**Input**

```bash
P <<'SQL'
\timing on
VACUUM (VERBOSE) orders;
SQL
P <<'SQL'
SELECT pg_size_pretty(pg_table_size('orders')) AS table_size;
SELECT tuple_count, dead_tuple_count, round(dead_tuple_percent::numeric, 1) AS dead_pct, round(free_percent::numeric, 1) AS free_pct
FROM pgstattuple('orders');
SQL
```

**Output**

```text
Timing is on.
INFO:  vacuuming "lab.public.orders"
INFO:  launched 2 parallel vacuum workers for index vacuuming (planned: 2)
INFO:  finished vacuuming "lab.public.orders": index scans: 1
pages: 0 removed, 22586 remain, 22586 scanned (100.00% of total)
tuples: 1000000 removed, 2000000 remain, 0 are dead but not yet removable
removable cutoff: 559492, which was 0 XIDs old when operation ended
frozen: 14292 pages from table (63.28% of total) had 949407 tuples frozen
index scan needed: 15059 pages from table (66.67% of total) had 1000045 dead item identifiers removed
index "orders_pkey": pages: 10970 in total, 0 newly deleted, 0 currently deleted, 0 reusable
index "idx_orders_created": pages: 10970 in total, 0 newly deleted, 0 currently deleted, 0 reusable
index "idx_orders_cust_created": pages: 19802 in total, 0 newly deleted, 0 currently deleted, 0 reusable
I/O timings: read: 122.022 ms, write: 208.319 ms
avg read rate: 448.113 MB/s, avg write rate: 449.882 MB/s
buffer usage: 38200 hits, 63867 misses, 64119 dirtied
WAL usage: 94271 records, 26141 full page images, 118635260 bytes
system usage: CPU: user: 0.37 s, system: 0.40 s, elapsed: 1.11 s
INFO:  vacuuming "lab.pg_toast.pg_toast_19008"
INFO:  finished vacuuming "lab.pg_toast.pg_toast_19008": index scans: 0
pages: 0 removed, 0 remain, 0 scanned (100.00% of total)
tuples: 0 removed, 0 remain, 0 are dead but not yet removable
removable cutoff: 559492, which was 0 XIDs old when operation ended
new relfrozenxid: 559492, which is 65 XIDs ahead of previous value
frozen: 0 pages from table (100.00% of total) had 0 tuples frozen
index scan not needed: 0 pages from table (100.00% of total) had 0 dead item identifiers removed
I/O timings: read: 0.023 ms, write: 0.000 ms
avg read rate: 63.516 MB/s, avg write rate: 0.000 MB/s
buffer usage: 21 hits, 1 misses, 0 dirtied
WAL usage: 1 records, 0 full page images, 188 bytes
system usage: CPU: user: 0.00 s, system: 0.00 s, elapsed: 0.00 s
VACUUM
Time: 1114.671 ms (00:01.115)
 table_size 
------------
 177 MB
(1 row)

 tuple_count | dead_tuple_count | dead_pct | free_pct 
-------------+------------------+----------+----------
     2000000 |                0 |      0.0 |     31.3
(1 row)
```

**Explanation**

| `VACUUM VERBOSE` line | Meaning |
|---|---|
| `tuples: 1000000 removed` | 1 million dead tuples removed |
| `0 are dead but not yet removable` | Nothing left unremoved (compare with 7-5) |
| `index scans: 1` | Each index was scanned once to delete dead entries |
| `frozen: 14292 pages` | Old rows were frozen (7-9) |
| `launched 2 parallel vacuum workers` | Index cleanup ran in parallel |

- It finished in 1.1 seconds and the table is still 177 MB, but `free_pct` is now 31.3%. **VACUUM frees space for reuse; it does not shrink the file.**
- The indexes too have empty pages but the same size.

## 7-4. Freed space is reused

**Input**

```bash
P -c "UPDATE orders SET amount = amount + 0.01 WHERE order_id % 2 = 1"
P -c "SELECT pg_size_pretty(pg_table_size('orders')) AS table_size" -c "VACUUM orders"
```

**Output**

```text
UPDATE 1000000
 table_size 
------------
 177 MB
(1 row)

VACUUM
```

**Explanation**

Updating the other half (odd `order_id`) leaves the table at 177 MB. The new versions went into the space freed in 7-3.

If VACUUM runs in time, a table stops growing at some size. **Bloat that keeps growing means VACUUM is not running, or runs but cannot remove anything.** The next step shows the latter.

## 7-5. A long-open transaction blocks VACUUM

**Input**

```bash
bg A <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM orders WHERE order_id = 1;
\! sleep 20
COMMIT;
SQL
sleep 1
P -c "UPDATE orders SET amount = amount + 0.01 WHERE order_id <= 100000"
P -c "VACUUM (VERBOSE) orders" 2>&1 | grep -E '^INFO|tuples:|removable cutoff'
P -c "SELECT application_name AS app, state, backend_xmin, age(backend_xmin) AS xmin_age, date_trunc('second', now() - xact_start) AS xact_age FROM pg_stat_activity WHERE datname = 'lab' AND backend_xmin IS NOT NULL AND pid <> pg_backend_pid()"
```

**Output**

```text
UPDATE 100000
INFO:  vacuuming "lab.public.orders"
INFO:  launched 2 parallel vacuum workers for index cleanup (planned: 2)
INFO:  finished vacuuming "lab.public.orders": index scans: 0
tuples: 0 removed, 1778023 remain, 100000 are dead but not yet removable
removable cutoff: 559496, which was 2 XIDs old when operation ended
INFO:  vacuuming "lab.pg_toast.pg_toast_19008"
INFO:  finished vacuuming "lab.pg_toast.pg_toast_19008": index scans: 0
tuples: 0 removed, 0 remain, 0 are dead but not yet removable
removable cutoff: 559496, which was 2 XIDs old when operation ended
 app |        state        | backend_xmin | xmin_age | xact_age 
-----+---------------------+--------------+----------+----------
 A   | idle in transaction |       559496 |        2 | 00:00:03
(1 row)
```

**Explanation**

- A opened a REPEATABLE READ transaction and is idle. Meanwhile 100,000 rows were updated and VACUUM ran.
- `100000 are dead but not yet removable`: the old versions might still be visible to A's snapshot, so they could not be removed.
- `pg_stat_activity.backend_xmin` shows the cause. A's `backend_xmin` (559496) equals VACUUM's `removable cutoff`; tuples that died after this ID cannot be removed.
- `1778023 remain` is less than 2 million because VACUUM does not count rows on pages it skipped via the visibility map.
- In real life, hours-long batch jobs, `idle in transaction` sessions that never end, and stale replication slots cause this.

## 7-6. Terminate the culprit and VACUUM again

**Input**

```bash
P -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'A'"
P -c "VACUUM (VERBOSE) orders" 2>&1 | grep -E '^INFO|tuples:|removable cutoff'
```

**Output**

```text
 pg_terminate_backend 
----------------------
 t
(1 row)

INFO:  vacuuming "lab.public.orders"
INFO:  launched 2 parallel vacuum workers for index vacuuming (planned: 2)
INFO:  finished vacuuming "lab.public.orders": index scans: 1
tuples: 100000 removed, 1688244 remain, 0 are dead but not yet removable
removable cutoff: 559498, which was 0 XIDs old when operation ended
INFO:  vacuuming "lab.pg_toast.pg_toast_19008"
INFO:  finished vacuuming "lab.pg_toast.pg_toast_19008": index scans: 0
tuples: 0 removed, 0 remain, 0 are dead but not yet removable
removable cutoff: 559498, which was 0 XIDs old when operation ended
```

**Explanation**

After terminating A and running VACUUM again, all 100,000 were removed (`100000 removed`).

If bloat does not go down, before tuning VACUUM settings check sessions with an old `backend_xmin`, the `xmin` of replication slots, and prepared transactions (`pg_prepared_xacts`).

## 7-7. When autovacuum runs

**Input**

```bash
P <<'SQL'
SELECT name, setting FROM pg_settings
WHERE name IN ('autovacuum_naptime','autovacuum_vacuum_threshold','autovacuum_vacuum_scale_factor') ORDER BY 1;
SELECT reltuples::bigint AS reltuples, 50 + 0.2 * reltuples AS default_trigger, 50 + 0.01 * reltuples AS trigger_at_1pct
FROM pg_class WHERE relname = 'orders';
SQL
before=$(P -Atc "SELECT autovacuum_count FROM pg_stat_user_tables WHERE relname = 'orders'")
P -c "ALTER TABLE orders SET (autovacuum_enabled = on, autovacuum_vacuum_scale_factor = 0.01)" -c "UPDATE orders SET amount = amount + 0.01 WHERE order_id <= 30000"
start=$(date +%s)
for i in $(seq 90); do
  [[ $(P -Atc "SELECT autovacuum_count FROM pg_stat_user_tables WHERE relname = 'orders'") -gt $before ]] && break
  sleep 2
done
echo "autovacuum ran after about $(( $(date +%s) - start )) seconds"
P -c "SELECT n_dead_tup, autovacuum_count, last_autovacuum FROM pg_stat_user_tables WHERE relname = 'orders'"
```

**Output**

```text
              name              | setting 
--------------------------------+---------
 autovacuum_naptime             | 60
 autovacuum_vacuum_scale_factor | 0.2
 autovacuum_vacuum_threshold    | 50
(3 rows)

 reltuples | default_trigger | trigger_at_1pct 
-----------+-----------------+-----------------
   1688244 |        337698.8 |        16932.44
(1 row)

ALTER TABLE
UPDATE 30000
autovacuum ran after about 13 seconds
 n_dead_tup | autovacuum_count |        last_autovacuum        
------------+------------------+-------------------------------
          0 |                1 | 2026-12-19 04:37:16.326424+00
(1 row)
```

**Explanation**

Autovacuum checks each table every `autovacuum_naptime` (60 seconds) and vacuums it when dead tuples exceed:

```text
threshold = autovacuum_vacuum_threshold + autovacuum_vacuum_scale_factor × reltuples
default   = 50 + 0.2  × 1,688,244 = 337,699
at 0.01   = 50 + 0.01 × 1,688,244 =  16,932
```

- With the defaults, this table needs about 340,000 dead tuples before autovacuum runs. The threshold grows with table size, so large tables get a lower per-table `scale_factor`.
- After updating 30,000 rows, autovacuum ran 13 seconds later. When exactly depends on where in the 60-second cycle the threshold was crossed.
- `reltuples` is 1,688,244 rather than 2 million because the VACUUM in 7-6 read only some pages and estimated the total.

## 7-8. VACUUM FULL shrinks the table but locks it

**Input**

```bash
wait
P -c "SELECT pg_size_pretty(pg_table_size('orders')) AS table_before, pg_size_pretty(pg_indexes_size('orders')) AS index_before"
bg B <<'SQL'
VACUUM FULL orders;
SQL
sleep 1
P -c "SELECT a.application_name AS app, l.mode, l.granted FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'orders'::regclass"
P <<'SQL'
\timing on
SET lock_timeout = '1s';
SELECT count(*) FROM orders WHERE order_id = 1;
SQL
wait
cat /tmp/pglab_B.log
P -c "SELECT pg_size_pretty(pg_table_size('orders')) AS table_after, pg_size_pretty(pg_indexes_size('orders')) AS index_after"
```

**Output**

```text
 table_before | index_before 
--------------+--------------
 177 MB       | 326 MB
(1 row)

 app |        mode         | granted 
-----+---------------------+---------
 B   | AccessExclusiveLock | t
 B   | ShareLock           | t
 B   | ShareLock           | t
(3 rows)

Timing is on.
SET
Time: 0.367 ms
ERROR:  canceling statement due to lock timeout
LINE 1: SELECT count(*) FROM orders WHERE order_id = 1;
                             ^
Time: 1000.637 ms (00:01.001)
Timing is on.
VACUUM FULL orders;
VACUUM
Time: 3308.587 ms (00:03.309)
 table_after | index_after 
-------------+-------------
 118 MB      | 163 MB
(1 row)
```

**Explanation**

- VACUUM FULL rewrites the table into a new file: 177 MB → 118 MB and 326 MB → 163 MB, back to the original sizes.
- It holds **AccessExclusiveLock** while running. Even a single-row SELECT failed on its 1-second `lock_timeout`. The two `ShareLock` rows are from rebuilding the indexes.
- It took 3.3 seconds here, but on large tables it can take tens of minutes. In service, consider tools like `pg_repack`, or tune autovacuum so bloat does not build up in the first place.
- The original and the new file exist together during the rewrite, so you need free disk equal to the table size.

## 7-9. Transaction ID age and FREEZE

**Input**

```bash
P <<'SQL'
SHOW autovacuum_freeze_max_age;
SELECT datname, age(datfrozenxid) AS xid_age FROM pg_database WHERE datname IN ('lab', 'postgres') ORDER BY 1;
SELECT relname, age(relfrozenxid) AS xid_age FROM pg_class WHERE relname IN ('orders', 'mv', 'ff100') ORDER BY 1;
SQL
A -c "SELECT lp, t_xmin, (t_infomask & 768) = 768 AS frozen FROM heap_page_items(get_raw_page('mv', 0)) WHERE t_xmin IS NOT NULL"
P -c "VACUUM (FREEZE) mv" -c "SELECT relname, age(relfrozenxid) AS xid_age FROM pg_class WHERE relname = 'mv'"
A -c "SELECT lp, t_xmin, (t_infomask & 768) = 768 AS frozen FROM heap_page_items(get_raw_page('mv', 0)) WHERE t_xmin IS NOT NULL"
```

**Output**

```text
 autovacuum_freeze_max_age 
---------------------------
 200000000
(1 row)

 datname  | xid_age 
----------+---------
 lab      |  558775
 postgres |  558775
(2 rows)

 relname | xid_age 
---------+---------
 ff100   |      27
 mv      |      33
 orders  |       2
(3 rows)

 lp | t_xmin | frozen 
----+--------+--------
  1 | 559473 | f
  6 | 559478 | f
(2 rows)

VACUUM
 relname | xid_age 
---------+---------
 mv      |       0
(1 row)

 lp | t_xmin | frozen 
----+--------+--------
  1 | 559473 | t
  6 | 559478 | t
(2 rows)
```

**Explanation**

- Transaction IDs (XIDs) are 32 bits and wrap around about every 2.1 billion. Old rows left as they are could look like "created in the future" when the counter wraps, and disappear (XID wraparound).
- So VACUUM **freezes** rows that are old enough: it marks them "visible to everyone" so they are excluded from XID comparisons.
- `age(relfrozenxid)` is how many transactions ago the oldest unfrozen XID in the table was. Above `autovacuum_freeze_max_age` (200 million), VACUUM is forced even if autovacuum is off.
- `orders` was just rewritten by VACUUM FULL, so its age is 2. `mv` was 33; after `VACUUM (FREEZE)` it is 0 and both rows are `frozen = t`.
- The database age (558,775) is tiny compared to 200 million. In production, monitor whether this keeps growing.

## 7-10. Clean up

**Input**

```bash
P -c "ALTER TABLE orders RESET (autovacuum_enabled, autovacuum_vacuum_scale_factor)" -c "DROP TABLE mv, ff100, ff70" -c '\d+ orders' | grep -E 'Table|Options|^ [a-z_]+ ' | head
```

**Output**

```text
                                                               Table "public.orders"
 order_id    | bigint                   |           | not null | generated always as identity | plain    |             |              | 
 customer_id | integer                  |           | not null |                              | plain    |             |              | 
 status      | text                     |           | not null |                              | extended |             |              | 
 amount      | numeric(10,2)            |           | not null |                              | main     |             |              | 
 created_at  | timestamp with time zone |           | not null |                              | plain    |             |              | 
```

**Explanation**

The autovacuum settings on `orders` are reset to the defaults, so the `Options` line is gone. The tables from chapter 6 are dropped.

---

[Previous](06-mvcc.md) | [Index](README.md) | [Next](08-logical-backup.md)
