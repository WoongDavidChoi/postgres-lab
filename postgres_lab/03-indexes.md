# 3. Indexes

Add indexes, compare before and after, and see when the planner does not use an index.

## At a glance

| Experiment | Result |
|---|---|
| Add an index on `customer_id` | 47 ms → 0.6 ms; throughput 34 → 28,967 tps |
| A condition returning 60% of the table | Planner chooses Seq Scan. Forcing the index is slower: 99.5 ms → 140.3 ms |
| `date_trunc('day', created_at) = ...` | Cannot use the index (127 ms). Rewritten as a range: 5.4 ms |
| `(customer_id, created_at DESC) INCLUDE (amount)` | The sort step disappears, and an Index Only Scan without table reads becomes possible |

## 3-1. Create an index

**Input**

```bash
P <<'SQL'
\timing on
CREATE INDEX idx_orders_customer ON orders (customer_id);
SQL
P -c '\di+ *orders*'
```

**Output**

```text
Timing is on.
CREATE INDEX
Time: 635.282 ms
                                              List of relations
 Schema |        Name         | Type  |  Owner   | Table  | Persistence | Access method | Size  | Description 
--------+---------------------+-------+----------+--------+-------------+---------------+-------+-------------
 public | idx_orders_customer | index | postgres | orders | permanent   | btree         | 15 MB | 
 public | orders_pkey         | index | postgres | orders | permanent   | btree         | 43 MB | 
(2 rows)
```

**Explanation**

- The index on 2 million rows was built in 0.6 seconds. A plain `CREATE INDEX` blocks writes to the table while it runs (5-4).
- The `customer_id` index (15 MB) is much smaller than the primary key index (43 MB). Each value appears about 20 times, and B-tree **deduplication** (PostgreSQL 13+) stores repeated keys as a single entry.

## 3-2. The plan after creating the index

**Input**

```bash
P -c "EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id = 4242"
```

**Output**

```text
                                                          QUERY PLAN                                                          
------------------------------------------------------------------------------------------------------------------------------
 Bitmap Heap Scan on orders  (cost=4.59..86.50 rows=21 width=31) (actual time=0.126..0.390 rows=21 loops=1)
   Recheck Cond: (customer_id = 4242)
   Heap Blocks: exact=21
   Buffers: shared hit=21 read=3
   I/O Timings: shared read=0.063
   ->  Bitmap Index Scan on idx_orders_customer  (cost=0.00..4.58 rows=21 width=0) (actual time=0.093..0.094 rows=21 loops=1)
         Index Cond: (customer_id = 4242)
         Buffers: shared read=3
         I/O Timings: shared read=0.063
 Planning:
   Buffers: shared hit=90 read=1
   I/O Timings: shared read=0.038
 Planning Time: 0.771 ms
 Execution Time: 0.609 ms
(14 rows)
```

**Explanation**

- Now a **Bitmap Index Scan** collects the row locations and a **Bitmap Heap Scan** reads the table pages.
- `Heap Blocks: exact=21`: the 21 rows were each on a different page — the near-zero `correlation` seen in 2-4.
- Pages read fell from 15,059 to 24 (3 index + 21 table) and the time from 47 ms to 0.6 ms.

## 3-3. Compare with the same load

**Input**

```bash
X pgbench -n -U postgres -d lab -f /tmp/slow.sql -c 4 -T 15 2>&1 | grep -E 'transactions actually|latency average|tps'
```

**Output**

```text
number of transactions actually processed: 434240
latency average = 0.138 ms
tps = 28966.618680 (without initial connection time)
```

**Explanation**

| | Before index (1-4) | After index |
|---|---|---|
| Processed in 15 s | 515 | 434,240 |
| Mean latency | 116.791 ms | 0.138 ms |
| Throughput | 34 tps | 28,967 tps |

Throughput rose about 850× under the same load.

## 3-4. The plan changes with the fraction of rows returned

**Input**

```bash
for n in 100 2000 30000 60000; do
  echo "== customer_id <= $n"
  P -c "EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF) SELECT sum(amount) FROM orders WHERE customer_id <= $n" | grep -E 'Scan|rows=|Execution'
done
```

**Output**

```text
== customer_id <= 100
 Aggregate (actual rows=1 loops=1)
   ->  Bitmap Heap Scan on orders (actual rows=1942 loops=1)
         ->  Bitmap Index Scan on idx_orders_customer (actual rows=1942 loops=1)
 Execution Time: 8.384 ms
== customer_id <= 2000
 Aggregate (actual rows=1 loops=1)
   ->  Bitmap Heap Scan on orders (actual rows=40161 loops=1)
         ->  Bitmap Index Scan on idx_orders_customer (actual rows=40161 loops=1)
 Execution Time: 34.109 ms
== customer_id <= 30000
 Finalize Aggregate (actual rows=1 loops=1)
   ->  Gather (actual rows=3 loops=1)
         ->  Partial Aggregate (actual rows=1 loops=3)
               ->  Parallel Bitmap Heap Scan on orders (actual rows=200000 loops=3)
                     ->  Bitmap Index Scan on idx_orders_customer (actual rows=600001 loops=1)
 Execution Time: 82.888 ms
== customer_id <= 60000
 Finalize Aggregate (actual rows=1 loops=1)
   ->  Gather (actual rows=3 loops=1)
         ->  Partial Aggregate (actual rows=1 loops=3)
               ->  Parallel Seq Scan on orders (actual rows=399789 loops=3)
 Execution Time: 79.918 ms
```

**Explanation**

| Condition | Rows returned (share) | Plan | Time |
|---|---|---|---|
| `<= 100` | 1,942 (0.1%) | Bitmap Heap Scan | 8.4 ms |
| `<= 2000` | 40,161 (2%) | Bitmap Heap Scan | 34.1 ms |
| `<= 30000` | 600,001 (30%) | Parallel Bitmap Heap Scan | 82.9 ms |
| `<= 60000` | 1,199,366 (60%) | **Parallel Seq Scan** | 79.9 ms |

As the share grows, reading the table from start to end becomes cheaper than going through the index to pages scattered everywhere. For this table the plan switched somewhere between 30% and 60%.

## 3-5. Check the planner's decision

**Input**

```bash
P <<'SQL'
EXPLAIN (ANALYZE, COSTS OFF) SELECT sum(amount) FROM orders WHERE customer_id <= 60000;
SET enable_seqscan = off;
EXPLAIN (ANALYZE, COSTS OFF) SELECT sum(amount) FROM orders WHERE customer_id <= 60000;
SQL
```

**Output**

```text
                                          QUERY PLAN                                           
-----------------------------------------------------------------------------------------------
 Finalize Aggregate (actual time=93.634..99.252 rows=1 loops=1)
   ->  Gather (actual time=93.470..99.242 rows=3 loops=1)
         Workers Planned: 2
         Workers Launched: 2
         ->  Partial Aggregate (actual time=89.398..89.400 rows=1 loops=3)
               ->  Parallel Seq Scan on orders (actual time=0.023..58.916 rows=399789 loops=3)
                     Filter: (customer_id <= 60000)
                     Rows Removed by Filter: 266878
 Planning Time: 0.926 ms
 Execution Time: 99.548 ms
(10 rows)

SET
                                                     QUERY PLAN                                                     
--------------------------------------------------------------------------------------------------------------------
 Finalize Aggregate (actual time=134.551..140.266 rows=1 loops=1)
   ->  Gather (actual time=134.337..140.255 rows=3 loops=1)
         Workers Planned: 2
         Workers Launched: 2
         ->  Partial Aggregate (actual time=130.509..130.510 rows=1 loops=3)
               ->  Parallel Bitmap Heap Scan on orders (actual time=31.316..97.921 rows=399789 loops=3)
                     Recheck Cond: (customer_id <= 60000)
                     Heap Blocks: exact=5468
                     ->  Bitmap Index Scan on idx_orders_customer (actual time=32.996..32.997 rows=1199366 loops=1)
                           Index Cond: (customer_id <= 60000)
 Planning Time: 0.080 ms
 Execution Time: 140.348 ms
(12 rows)
```

**Explanation**

`enable_seqscan = off` does not forbid a Seq Scan; it gives it a huge cost so another plan is chosen. It is for experiments and diagnosis, never a production setting.

| Plan | Time |
|---|---|
| Parallel Seq Scan chosen by the planner | 99.5 ms |
| Forced Parallel Bitmap Heap Scan | 140.3 ms |

**The planner was right.** When you wonder "why isn't it using the index?", force the other plan like this and compare the real times.

## 3-6. Transforming the column defeats the index

**Input**

```bash
P <<'SQL'
\timing on
CREATE INDEX idx_orders_created ON orders (created_at);
\timing off
EXPLAIN (ANALYZE, COSTS OFF) SELECT count(*) FROM orders WHERE date_trunc('day', created_at) = '2026-06-01';
EXPLAIN (ANALYZE, COSTS OFF) SELECT count(*) FROM orders WHERE created_at >= '2026-06-01' AND created_at < '2026-06-02';
CREATE INDEX idx_orders_created_day ON orders (date_trunc('day', created_at));
SQL
```

**Output**

```text
Timing is on.
CREATE INDEX
Time: 760.743 ms
Timing is off.
                                                       QUERY PLAN                                                       
------------------------------------------------------------------------------------------------------------------------
 Finalize Aggregate (actual time=121.705..127.369 rows=1 loops=1)
   ->  Gather (actual time=121.553..127.356 rows=3 loops=1)
         Workers Planned: 2
         Workers Launched: 2
         ->  Partial Aggregate (actual time=114.787..114.789 rows=1 loops=3)
               ->  Parallel Seq Scan on orders (actual time=0.213..114.631 rows=1776 loops=3)
                     Filter: (date_trunc('day'::text, created_at) = '2026-06-01 00:00:00+00'::timestamp with time zone)
                     Rows Removed by Filter: 664890
 Planning Time: 0.347 ms
 Execution Time: 127.451 ms
(10 rows)

                                                                              QUERY PLAN                                                                              
----------------------------------------------------------------------------------------------------------------------------------------------------------------------
 Aggregate (actual time=5.394..5.394 rows=1 loops=1)
   ->  Bitmap Heap Scan on orders (actual time=0.940..5.197 rows=5329 loops=1)
         Recheck Cond: ((created_at >= '2026-06-01 00:00:00+00'::timestamp with time zone) AND (created_at < '2026-06-02 00:00:00+00'::timestamp with time zone))
         Heap Blocks: exact=4483
         ->  Bitmap Index Scan on idx_orders_created (actual time=0.490..0.490 rows=5329 loops=1)
               Index Cond: ((created_at >= '2026-06-01 00:00:00+00'::timestamp with time zone) AND (created_at < '2026-06-02 00:00:00+00'::timestamp with time zone))
 Planning Time: 0.094 ms
 Execution Time: 5.421 ms
(8 rows)

ERROR:  functions in index expression must be marked IMMUTABLE
```

**Explanation**

| Condition | Plan | Time |
|---|---|---|
| `date_trunc('day', created_at) = '2026-06-01'` | Parallel Seq Scan | 127.5 ms |
| `created_at >= '2026-06-01' AND created_at < '2026-06-02'` | Bitmap Index Scan | 5.4 ms |

- The index is ordered by the `created_at` value itself. Wrapping the column in a function means that order cannot be used, and the function must be computed for every row. **Rewrite it as an equivalent range** and the index is used.
- `rows=1776` in the first plan is per process; times 3 it matches the second result (5,329), give or take rounding.
- The error at the end: to build an index on a function result (an expression index), the function must be `IMMUTABLE`. `date_trunc` on `timestamptz` depends on the session `TimeZone`, so it is not allowed. If needed, fix the time zone, e.g. `date_trunc('day', created_at AT TIME ZONE 'UTC')`.

## 3-7. A composite index also handles the sort

**Input**

```bash
P <<'SQL'
EXPLAIN (ANALYZE, COSTS OFF) SELECT order_id, created_at, amount FROM orders WHERE customer_id = 4242 ORDER BY created_at DESC LIMIT 5;
CREATE INDEX idx_orders_cust_created ON orders (customer_id, created_at DESC) INCLUDE (amount);
EXPLAIN (ANALYZE, COSTS OFF) SELECT order_id, created_at, amount FROM orders WHERE customer_id = 4242 ORDER BY created_at DESC LIMIT 5;
SQL
```

**Output**

```text
                                              QUERY PLAN                                               
-------------------------------------------------------------------------------------------------------
 Limit (actual time=0.447..0.450 rows=5 loops=1)
   ->  Sort (actual time=0.445..0.447 rows=5 loops=1)
         Sort Key: created_at DESC
         Sort Method: top-N heapsort  Memory: 25kB
         ->  Bitmap Heap Scan on orders (actual time=0.089..0.386 rows=21 loops=1)
               Recheck Cond: (customer_id = 4242)
               Heap Blocks: exact=21
               ->  Bitmap Index Scan on idx_orders_customer (actual time=0.070..0.070 rows=21 loops=1)
                     Index Cond: (customer_id = 4242)
 Planning Time: 0.954 ms
 Execution Time: 0.574 ms
(11 rows)

CREATE INDEX
                                             QUERY PLAN                                             
----------------------------------------------------------------------------------------------------
 Limit (actual time=0.028..0.037 rows=5 loops=1)
   ->  Index Scan using idx_orders_cust_created on orders (actual time=0.027..0.035 rows=5 loops=1)
         Index Cond: (customer_id = 4242)
 Planning Time: 0.233 ms
 Execution Time: 0.055 ms
(5 rows)
```

**Explanation**

- Before: all 21 rows of the customer were found, then a `Sort` picked the latest 5.
- After: the index is ordered by `(customer_id, created_at DESC)`, so only the first 5 entries for the customer are read. **The `Sort` node is gone** and the time went from 0.574 ms to 0.055 ms.
- `INCLUDE (amount)` is a column stored alongside the key but not used for ordering. It is there for the Index Only Scan in the next step.
- This is not an Index Only Scan yet because `order_id` is not in the index.

## 3-8. Index Only Scan without reading the table

**Input**

```bash
P <<'SQL'
VACUUM orders;
EXPLAIN (ANALYZE, COSTS OFF) SELECT created_at, amount FROM orders WHERE customer_id = 4242 ORDER BY created_at DESC;
BEGIN;
UPDATE orders SET amount = amount WHERE customer_id = 4242;
ROLLBACK;
EXPLAIN (ANALYZE, COSTS OFF) SELECT created_at, amount FROM orders WHERE customer_id = 4242 ORDER BY created_at DESC;
VACUUM orders;
EXPLAIN (ANALYZE, COSTS OFF) SELECT created_at, amount FROM orders WHERE customer_id = 4242 ORDER BY created_at DESC;
SQL
```

**Output**

```text
VACUUM
                                             QUERY PLAN                                             
----------------------------------------------------------------------------------------------------
 Index Only Scan using idx_orders_cust_created on orders (actual time=0.026..0.029 rows=21 loops=1)
   Index Cond: (customer_id = 4242)
   Heap Fetches: 0
 Planning Time: 0.234 ms
 Execution Time: 0.115 ms
(5 rows)

BEGIN
UPDATE 21
ROLLBACK
                                             QUERY PLAN                                             
----------------------------------------------------------------------------------------------------
 Index Only Scan using idx_orders_cust_created on orders (actual time=0.010..0.069 rows=21 loops=1)
   Index Cond: (customer_id = 4242)
   Heap Fetches: 42
 Planning Time: 0.050 ms
 Execution Time: 0.079 ms
(5 rows)

VACUUM
                                             QUERY PLAN                                             
----------------------------------------------------------------------------------------------------
 Index Only Scan using idx_orders_cust_created on orders (actual time=0.006..0.008 rows=21 loops=1)
   Index Cond: (customer_id = 4242)
   Heap Fetches: 0
 Planning Time: 0.040 ms
 Execution Time: 0.019 ms
(5 rows)
```

**Explanation**

When every column the query needs (`customer_id`, `created_at`, `amount`) is in the index, an **Index Only Scan** skips the table. But the index does not know whether a row is currently visible, so the **visibility map** is checked.

| When | Heap Fetches |
|---|---|
| Right after VACUUM | 0 |
| After updating 21 rows and rolling back | 42 |
| After another VACUUM | 0 |

- VACUUM marks pages in the visibility map as "all rows visible to everyone". Marked pages are not read from the table.
- An UPDATE clears the mark on its page even if it rolls back, so the table had to be read again.
- 42 = the 21 original rows + the 21 rolled-back new versions. The new versions also created index entries, and the table had to be checked to see that they are invisible.
- On frequently changing tables, the benefit of Index Only Scan depends on how often VACUUM runs.

## 3-9. Clean up unneeded indexes

**Input**

```bash
P <<'SQL'
SELECT indexrelname AS index, idx_scan, pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes WHERE relname = 'orders' ORDER BY indexrelname;
DROP INDEX idx_orders_customer;
SELECT pg_size_pretty(pg_indexes_size('orders')) AS index_size_after;
EXPLAIN (COSTS OFF) SELECT * FROM orders WHERE customer_id = 4242;
SQL
```

**Output**

```text
          index          | idx_scan | size  
-------------------------+----------+-------
 idx_orders_created      |        1 | 43 MB
 idx_orders_cust_created |        5 | 77 MB
 idx_orders_customer     |   434247 | 15 MB
 orders_pkey             |   654059 | 43 MB
(4 rows)

DROP INDEX
 index_size_after 
------------------
 163 MB
(1 row)

                     QUERY PLAN                     
----------------------------------------------------
 Bitmap Heap Scan on orders
   Recheck Cond: (customer_id = 4242)
   ->  Bitmap Index Scan on idx_orders_cust_created
         Index Cond: (customer_id = 4242)
(4 rows)
```

**Explanation**

- `pg_stat_user_indexes.idx_scan` is how many times an index was used. An index that is never used only slows writes and is a candidate for removal.
- `idx_orders_customer` was used 434,247 times but is **not needed**: the composite index from 3-7 starts with `customer_id` and can serve the same lookups. After dropping it, the plan uses the composite index.
- The criterion is not just usage count but overlap with other indexes. These statistics accumulate since server start, and an index used only on a standby can show 0 on the primary.

---

[Previous](02-explain.md) | [Index](README.md) | [Next](04-row-locks.md)
