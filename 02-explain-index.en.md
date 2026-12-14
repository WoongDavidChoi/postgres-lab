# Scenario 2: Improving Execution Plans with EXPLAIN and Indexes

A hands-on lab that takes the slow query found in Scenario 1 (`SELECT * FROM orders WHERE customer_id = $1`), analyzes its execution plan with `EXPLAIN`, fixes it with an index, and compares before and after using the same workload.
It then explores when the planner does or does not use an index, the effect of transforming a column, composite indexes, and covering indexes (Index Only Scan) together with the visibility map.

## Lab Environment

| Item | Value |
|---|---|
| PostgreSQL | 17.6 |
| Setup | Supabase PostgreSQL container running in local Docker |
| Superuser | `supabase_admin` |
| Lab user | `postgres` (owner of the `orders` table) |
| Lab database | `lab` |
| Table | `orders` (2 million rows from Scenario 1, no index on `customer_id`) |
| Working directory | `/tmp` in the container (reusing `fast.sql` and `slow.sql`) |

> **Ground rule for this scenario**
> To keep the comparison fair, pgbench uses **`-c 4 -T 30` both before and after** the index.
> (Scenario 1 ran `slow.sql` with `-c 2`.)

> **Terminology:** In PostgreSQL the optimizer is usually called the **planner**. It estimates costs and picks the cheapest execution plan.

---

## 0. Check the Starting State

```bash
docker exec -it <container> bash
psql -U postgres -d lab
```

```sql
\d orders
SELECT pg_size_pretty(pg_relation_size('orders'))       AS table_size,
       pg_size_pretty(pg_indexes_size('orders'))        AS index_size,
       (SELECT count(*) FROM orders)                    AS row_count;
SELECT tableowner FROM pg_tables WHERE tablename = 'orders';
```

Output:

```
Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)

 table_size | index_size | row_count 
------------+------------+-----------
 123 MB     | 43 MB      |   2000000
(1 row)

 tableowner 
------------
 postgres
(1 row)
```

- The only index is `orders_pkey`. This is the intended starting state with no index on `customer_id`.
- 123 MB is roughly 15,700 blocks of 8 KB.
- The owner is `postgres`, so `postgres` can create indexes directly. (Only the table owner can create an index.)

> **Note: SELECT without FROM**
> PostgreSQL allows `SELECT` without `FROM`; the result is a single row.
> `pg_relation_size('orders')` takes the table name as an argument. `'orders'` is converted to `regclass` (the table OID), and the function checks the file size without reading any rows.
> Only the scalar subquery `(SELECT count(*) FROM orders)` actually reads rows.

Turn on `\timing on` to see elapsed times. It resets every time psql starts; add it to `~/.psqlrc` to keep it on.

---

## 1. EXPLAIN: Reading the Estimated Plan

`EXPLAIN` shows the plan and estimated cost **without executing** the query.

```sql
EXPLAIN
SELECT * FROM orders WHERE customer_id = 12345;
```

Output:

```
                                QUERY PLAN                                
--------------------------------------------------------------------------
 Gather  (cost=1000.00..27147.77 rows=21 width=32)
   Workers Planned: 2
   ->  Parallel Seq Scan on orders  (cost=0.00..26145.67 rows=9 width=32)
         Filter: (customer_id = 12345)
(4 rows)

Time: 1.733 ms
```

| Item | Meaning |
|---|---|
| `cost=A..B` | A: cost to return the first row, B: total cost (relative units, not ms) |
| `rows` | **Estimated** number of rows this node returns |
| `width` | Estimated average row size in bytes |
| `Gather` / `Workers Planned` | Parallel query. Workers split the table and Gather combines their results |
| `Filter` | Rows are discarded after being read (not located via an index) |

The numbers in this output:

- Worker node `rows=9`: estimated rows per process. With 2 workers plus the leader doing part of the work, 21 ÷ 2.4 ≈ 9.
- Gather `rows=21`: total estimated rows, matching the average of about 20 rows per customer.
- The Gather startup cost of 1000 is the cost of launching workers (`parallel_setup_cost`).
- Total cost 27,147.77 = 26,145.67 (scan) + 1,000 (worker startup) + 2.1 (21 rows × `parallel_tuple_cost` 0.1)
- `Time: 1.733 ms` is the time to plan and return the result. The query was not executed, so this is not an estimated execution time.

A plan **executes from the innermost (most indented) node** outward.

---

## 2. EXPLAIN ANALYZE: Seeing the Actual Execution

`ANALYZE` **actually runs** the query and shows estimates next to actuals. `BUFFERS` shows the number of blocks read. (Up to PG 17, `BUFFERS` must be specified explicitly.)

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM orders WHERE customer_id = 12345;

SELECT relpages FROM pg_class WHERE relname = 'orders';
```

Output:

```
                                                      QUERY PLAN                                                      
----------------------------------------------------------------------------------------------------------------------
 Gather  (cost=1000.00..27147.77 rows=21 width=32) (actual time=17.410..113.893 rows=21 loops=1)
   Workers Planned: 2
   Workers Launched: 2
   Buffers: shared hit=15729
   ->  Parallel Seq Scan on orders  (cost=0.00..26145.67 rows=9 width=32) (actual time=27.949..98.326 rows=7 loops=3)
         Filter: (customer_id = 12345)
         Rows Removed by Filter: 666660
         Buffers: shared hit=15729
 Planning Time: 0.294 ms
 Execution Time: 114.111 ms
(10 rows)

 relpages 
----------
    15729
(1 row)
```

| Item | Value | Interpretation |
|---|---|---|
| Rows: estimated vs actual | 21 vs 21 | Statistics are accurate; the planner is not misjudging |
| `rows=7 loops=3` | 7 × 3 = 21 | `actual` values are per-loop averages. Leader + 2 workers |
| `Rows Removed by Filter` | 666,660 × 3 ≈ 2 million | Nearly 2 million rows read and discarded to find 21 |
| `Buffers: shared hit` | 15,729 | **Exactly** equal to `relpages`. Every block of the table was read |
| read | none | Everything came from shared buffers. 114 ms of pure CPU, no disk I/O |
| `actual time=17.410..` (Gather) | 17 ms | Time to the first row, including worker startup |

The query is slow even with all data in memory. The cause is not I/O but the **amount of data read**.

> `EXPLAIN ANALYZE` adds per-node timing overhead, and a single run varies a lot. Fair comparisons use `pg_stat_statements` in steps 3 and 6.

### EXPLAIN ANALYZE on an UPDATE

Because `EXPLAIN ANALYZE` really executes the statement, run data-modifying queries inside a transaction and roll back.

```sql
BEGIN;
EXPLAIN (ANALYZE, BUFFERS) UPDATE orders SET status = 'PAID' WHERE customer_id = 12345;
ROLLBACK;
```

Output:

```
 Update on orders  (cost=0.00..40729.00 rows=0 width=0) (actual time=105.070..105.072 rows=0 loops=1)
   Buffers: shared hit=15862 read=39 dirtied=44
   I/O Timings: shared read=1.294
   ->  Seq Scan on orders  (cost=0.00..40729.00 rows=21 width=38) (actual time=6.202..102.274 rows=21 loops=1)
         Filter: (customer_id = 12345)
         Rows Removed by Filter: 1999979
         Buffers: shared hit=15729
 Planning Time: 0.082 ms
 Execution Time: 105.312 ms
```

- **It is not parallel.** PostgreSQL does not use parallel plans for `UPDATE`/`DELETE`. That is why `Rows Removed by Filter` is exactly 2,000,000 − 21 = 1,999,979. The non-parallel Seq Scan cost is 40,729.
- `rows=0` on the `Update` node means no rows are passed up because there is no `RETURNING`. The 21 rows found by the `Seq Scan` below are the ones updated.
- The Update node reads more buffers than the Seq Scan. The difference (hit 133, read 39, dirtied 44) is the update work. A PostgreSQL `UPDATE` does not overwrite rows; it **writes a new row version** and marks the old one as deleted. Blocks receiving new versions, index blocks, the free space map, and so on are modified.
- Even after `ROLLBACK`, the new row versions remain as dead tuples. This leftover comes back in step 8-2.

### Record (before the index)

| Item | Value |
|---|---|
| Scan type | Parallel Seq Scan (2 workers) |
| Execution Time | 114.111 ms |
| Buffers (hit + read) | 15,729 (hit 15,729 / read 0) |
| Rows Removed by Filter (× loops) | 666,660 × 3 ≈ 2,000,000 |

---

## 3. Baseline Workload Before the Index

```sql
SELECT pg_stat_statements_reset();   -- works as postgres thanks to the GRANT in Scenario 1
```

```bash
cd /tmp
pgbench -U postgres -n -c 4 -T 30 -f slow.sql lab | tee slow_before.txt
```

Output:

```
number of clients: 4
duration: 30 s
number of transactions actually processed: 1111
number of failed transactions: 0 (0.000%)
latency average = 108.456 ms
initial connection time = 17.715 ms
tps = 36.881324 (without initial connection time)
```

Compared with Scenario 1 (`-c 2`):

| Item | Scenario 1 (`-c 2`) | This run (`-c 4`) |
|---|---|---|
| Transactions | 993 | 1,111 |
| tps | 33.0 | 36.9 |
| Average latency | 60.5 ms | 108.5 ms |

Doubling the clients raised throughput by only about 12% while latency nearly doubled. **The CPU is already saturated.** Each query uses 3 processes (leader + 2 workers), so 4 clients means up to 12 processes competing for CPU.

```sql
SELECT calls,
       round(mean_exec_time::numeric, 2)        AS mean_ms,
       round(total_exec_time::numeric, 0)       AS total_ms,
       rows,
       shared_blks_hit,
       shared_blks_read,
       round(shared_blk_read_time::numeric, 1)  AS read_ms,
       left(query, 60)                          AS query
FROM pg_stat_statements
WHERE query LIKE '%customer_id%'
ORDER BY total_exec_time DESC;
```

Output:

```
 calls | mean_ms | total_ms | rows  | shared_blks_hit | shared_blks_read | read_ms |                    query                    
-------+---------+----------+-------+-----------------+------------------+---------+---------------------------------------------
  1111 |  107.40 |   119323 | 22121 |        17474919 |                0 |     0.0 | SELECT * FROM orders WHERE customer_id = $1
(1 row)
```

| Item | Value | Interpretation |
|---|---|---|
| mean_ms | 107.40 | About 1 ms below pgbench latency (108.46 ms). Server execution is almost all of it |
| total_ms | 119,323 | 4 clients × 30 s = 120,000 ms. All 4 sessions were executing the whole time |
| rows / calls | ≈ 19.9 | About 20 rows per customer |
| shared_blks_hit / calls | 17,474,919 ÷ 1,111 = **15,729** | The whole table was read on every call |
| shared_blks_read | 0 | Everything was read from memory |

**Every call reads 15,729 blocks (123 MB) to return 20 rows.**

---

## 4. Create the Index

```sql
CREATE INDEX CONCURRENTLY idx_orders_customer_id ON orders (customer_id);
\di+ idx_orders_customer_id
SELECT indexrelid::regclass, indisvalid
FROM pg_index WHERE indrelid = 'orders'::regclass;
```

Output:

```
CREATE INDEX

 Schema |          Name          | Type  |  Owner   | Table  | Persistence | Access method | Size  | Description 
--------+------------------------+-------+----------+--------+-------------+---------------+-------+-------------
 public | idx_orders_customer_id | index | postgres | orders | permanent   | btree         | 15 MB | 

       indexrelid       | indisvalid 
------------------------+------------
 orders_pkey            | t
 idx_orders_customer_id | t
```

- `CONCURRENTLY` builds the index without blocking writes to the table. It takes longer and cannot run inside a transaction block. A plain `CREATE INDEX` blocks writes during the build. (Covered in Scenario 3.)
- If `indisvalid = f`, a `CONCURRENTLY` build failed partway. Drop the index and recreate it.
- A B-tree index on a plain column needs no separate `ANALYZE`. (Expression indexes are the exception; see 7-3.)

### Index size: why only 15 MB?

| Index | Column | Size |
|---|---|---|
| `orders_pkey` | `order_id` (bigint, unique) | 43 MB |
| `idx_orders_customer_id` | `customer_id` (int, many duplicates) | 15 MB |

It is not because int is smaller than bigint. Due to alignment, a B-tree entry takes 16 bytes either way.
The difference comes from **B-tree deduplication**, enabled by default since PostgreSQL 13. Each key value is stored once, followed by a list of row locations (TIDs) called a posting list. `customer_id` has about 100,000 distinct values, each repeated about 20 times, so the index shrinks a lot.

---

## 5. Execution Plan After the Index

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM orders WHERE customer_id = 12345;
```

Output:

```
                                                           QUERY PLAN                                                            
---------------------------------------------------------------------------------------------------------------------------------
 Bitmap Heap Scan on orders  (cost=4.59..86.55 rows=21 width=32) (actual time=0.191..1.055 rows=21 loops=1)
   Recheck Cond: (customer_id = 12345)
   Heap Blocks: exact=21
   Buffers: shared hit=21 read=3
   I/O Timings: shared read=0.181
   ->  Bitmap Index Scan on idx_orders_customer_id  (cost=0.00..4.58 rows=21 width=0) (actual time=0.120..0.121 rows=21 loops=1)
         Index Cond: (customer_id = 12345)
         Buffers: shared hit=3
 Planning:
   Buffers: shared hit=40 read=1
   I/O Timings: shared read=0.066
 Planning Time: 1.225 ms
 Execution Time: 1.185 ms
(13 rows)
```

1. **Bitmap Index Scan**: finds the locations of the 21 rows in the index. 3 index blocks (root → internal → leaf; tree height 3).
2. **Bitmap Heap Scan**: sorts those locations by block number and visits the table.
   - `Heap Blocks: exact=21`: all 21 rows are in different blocks, because `customer_id` was generated randomly and each customer's orders are scattered.
   - `Recheck Cond`: shown so conditions can be rechecked if the bitmap becomes lossy (block-level). Here it is `exact`, so no actual recheck happens.

A parent node's Buffers include those of its children.

| Part | Blocks |
|---|---|
| Index (child) | hit 3 |
| Table (parent − child) | hit 18 + read 3 = 21 |
| Total | **24** |

- `Filter` became `Index Cond`. (Read and discard → go straight to the rows.)
- The total cost is 86.55, cheaper than launching workers (1000), so the parallel workers are gone too.
- `Planning: Buffers` is the cost of reading the new index's catalog entries for the first time. It shrinks on the next run.

### Record

| Item | Before index | After index | Change |
|---|---|---|---|
| Scan type | Parallel Seq Scan (2 workers) | Bitmap Heap Scan + Bitmap Index Scan | |
| cost | 27,147.77 | 86.55 | ~1/314 |
| Execution Time | 114.111 ms | 1.185 ms | ~96× faster |
| Buffers (total) | 15,729 | 24 | ~1/655 |
| Rows Removed by Filter | ~2,000,000 | none | |

---

## 6. Before/After Comparison with the Same Workload

```sql
SELECT pg_stat_statements_reset();
```

```bash
pgbench -U postgres -n -c 4 -T 30 -f slow.sql lab | tee slow_after.txt
```

Output:

```
number of clients: 4
duration: 30 s
number of transactions actually processed: 786261
number of failed transactions: 0 (0.000%)
latency average = 0.152 ms
initial connection time = 27.726 ms
tps = 26232.784319 (without initial connection time)
```

| Item | Before index | After index | Change |
|---|---|---|---|
| Transactions (30 s) | 1,111 | 786,261 | ~708× |
| tps | 36.88 | 26,232.78 | ~711× |
| Average latency | 108.456 ms | 0.152 ms | ~1/713 |
| shared_blks_hit / calls | 15,729 | (not recorded; ~24 expected from step 5) | |

> The `pg_stat_statements` output after the index was not recorded in this lab run.

- A single `EXPLAIN ANALYZE` run showed about 96×, but the workload shows over 700×. Before the index, each query used 3 processes' worth of CPU and the 4 clients competed for CPU; that contention is gone.
- It is still slower than Scenario 1's `fast.sql` (PK lookup, ~43,868 tps, 0.091 ms). A PK lookup finds 1 row, while this query reads about 24 blocks to find 20 rows.

---

## 7. When Does the Planner Not Use an Index?

### 7-1. Effect of selectivity (fraction of rows returned)

```sql
EXPLAIN SELECT * FROM orders WHERE customer_id < 10;
EXPLAIN SELECT * FROM orders WHERE customer_id < 1000;
EXPLAIN SELECT * FROM orders WHERE customer_id < 50000;
EXPLAIN SELECT * FROM orders WHERE customer_id < 70000;
EXPLAIN SELECT * FROM orders WHERE customer_id < 90000;
```

Output (summary):

```
 Bitmap Heap Scan on orders  (cost=5.95..723.26 rows=196 width=32)              -- < 10
 Bitmap Heap Scan on orders  (cost=232.08..17036.44 rows=19568 width=32)        -- < 1000
 Bitmap Heap Scan on orders  (cost=11586.78..39751.83 rows=994884 width=32)     -- < 50000
 Seq Scan on orders  (cost=0.00..40729.00 rows=1393227 width=32)                -- < 70000
 Seq Scan on orders  (cost=0.00..40729.00 rows=1795840 width=32)                -- < 90000
```

| Condition | Estimated rows | Fraction | Scan type | cost |
|---|---|---|---|---|
| `< 10` | 196 | 0.01% | Bitmap Heap Scan | 723 |
| `< 1000` | 19,568 | 1% | Bitmap Heap Scan | 17,036 |
| `< 50000` | 994,884 | 50% | Bitmap Heap Scan | 39,752 |
| `< 70000` | 1,393,227 | 70% | **Seq Scan** | 40,729 |
| `< 90000` | 1,795,840 | 90% | **Seq Scan** | 40,729 |

- The initial expectation was "Seq Scan at 50%", but the planner still chose a Bitmap Heap Scan at 50%. **The switch-over point is between 50% and 70%.**
- The Seq Scan cost is **always 40,729** regardless of the condition. It reads all 15,729 blocks and checks the condition on all 2 million rows. (Same value as the `UPDATE` plan in step 2.)
- The Bitmap Heap Scan cost rises as more rows are returned. The point where the flat line (Seq Scan) meets the rising line (Bitmap) is the switch-over.
- Because a Bitmap Heap Scan reads blocks in physical order, random I/O does not explode as the fraction grows, so it holds up to a fairly high fraction.
- Why no Parallel Seq Scan: passing over a million rows through Gather (0.1 per row) costs more than parallelism saves.

### 7-2. Verifying the planner: forcing a different plan

Turning off a scan type with `enable_*` makes the planner pick the next-cheapest plan. `SET` applies to the current session only. To reduce cache effects, run each twice and **compare the second runs**.

```sql
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id < 70000;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id < 70000;

SET enable_seqscan = off;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id < 70000;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id < 70000;
RESET enable_seqscan;
```

Output (second run of each):

```
 Seq Scan on orders  (cost=0.00..40729.00 rows=1393227 width=32) (actual time=0.011..124.633 rows=1399817 loops=1)
   Filter: (customer_id < 70000)
   Rows Removed by Filter: 600183
   Buffers: shared hit=15588 read=141
   I/O Timings: shared read=0.638
 Planning Time: 0.285 ms
 Execution Time: 172.969 ms

 Bitmap Heap Scan on orders  (cost=16225.94..49370.27 rows=1393227 width=32) (actual time=41.073..199.608 rows=1399817 loops=1)
   Recheck Cond: (customer_id < 70000)
   Heap Blocks: exact=15729
   Buffers: shared hit=12411 read=4676
   I/O Timings: shared read=46.271
   ->  Bitmap Index Scan on idx_orders_customer_id  (cost=0.00..15877.63 rows=1393227 width=0) (actual time=39.348..39.349 rows=1399817 loops=1)
         Index Cond: (customer_id < 70000)
         Buffers: shared hit=1045 read=313
         I/O Timings: shared read=3.287
 Planning Time: 0.105 ms
 Execution Time: 249.475 ms
```

| Item | Seq Scan (planner's choice) | Bitmap Heap Scan (forced) |
|---|---|---|
| Estimated cost | 40,729 | 49,370 (1.21×) |
| Execution Time | **173 ms** | 249 ms (1.44×) |
| Time to first row | 0.011 ms | 41 ms |
| Total buffers | 15,729 | 17,087 (table 15,729 + index 1,358) |
| Of which read | 141 | 4,676 |

- **The planner chose correctly.** The estimated ratio (1.21×) and actual ratio (1.44×) differ in size but agree in order. The planner does not need accurate time predictions, only the right ranking.
- **Bitmap scans start slowly.** The whole index range must be read to build the bitmap before the table is touched. This matters more for queries with `LIMIT`.
- **Bitmap scans disturb the cache more.** Reading extra index blocks competes for shared buffers, so there are more reads.

> **Caution: turn off the right thing**
> Running the 50% condition with `enable_seqscan = off` changes nothing, because a Seq Scan was not chosen in the first place. The same Bitmap plan simply ran twice, and the difference in execution time (377 ms → 195 ms) was due to cache state.
> To compare against a Seq Scan at 50%, use `enable_bitmapscan = off`.

> `enable_*` settings are for experiments and root-cause analysis. Do not use them as a fix in production.

### 7-3. Transforming the column prevents index use

```sql
EXPLAIN SELECT * FROM orders WHERE customer_id + 0 = 12345;
EXPLAIN SELECT * FROM orders WHERE customer_id::text = '12345';
```

Output:

```
 Gather  (cost=1000.00..30229.00 rows=10000 width=32)
   Workers Planned: 2
   ->  Parallel Seq Scan on orders  (cost=0.00..28229.00 rows=4167 width=32)
         Filter: ((customer_id + 0) = 12345)

 Gather  (cost=1000.00..32312.33 rows=10000 width=32)
   Workers Planned: 2
   ->  Parallel Seq Scan on orders  (cost=0.00..30312.33 rows=4167 width=32)
         Filter: ((customer_id)::text = '12345'::text)
```

The index is ordered by the raw `customer_id` value, so any arithmetic or cast on the column makes it unusable. **The row estimate also goes wrong.**

| Query | Estimated rows | Actual | Total cost |
|---|---|---|---|
| `customer_id = 12345` | 21 | 21 | 27,147 |
| `customer_id + 0 = 12345` | **10,000** | 21 | 30,229 |
| `customer_id::text = '12345'` | **10,000** | 21 | 32,312 |

- 10,000 = 2 million × 0.5%. There are no statistics for the expression, so the default equality selectivity of 0.5% is used. Inside a join, a wrong row estimate like this can lead to the wrong join method.
- The extra addition or cast on 2 million rows raises the cost. A cast is more expensive than an addition.
- Fix: **leave the column as is and adjust the constant side** of the condition.
- If unavoidable, create an **expression index**. The expression must be wrapped in an extra pair of parentheses, and the WHERE clause must use the same expression. Running `ANALYZE` afterwards also collects statistics for the expression.
  ```sql
  CREATE INDEX idx_orders_cust_text ON orders ((customer_id::text));
  ANALYZE orders;
  ```

---

## 8. Composite and Covering Indexes

### 8-1. Letting the index handle sorting (composite index)

A "customer's 5 most recent orders" query:

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, created_at, amount
FROM orders
WHERE customer_id = 12345
ORDER BY created_at DESC
LIMIT 5;
```

Output before the composite index:

```
 Limit  (cost=86.90..86.91 rows=5 width=22) (actual time=0.457..0.460 rows=5 loops=1)
   Buffers: shared hit=27
   ->  Sort  (cost=86.90..86.95 rows=21 width=22) (actual time=0.456..0.457 rows=5 loops=1)
         Sort Key: created_at DESC
         Sort Method: top-N heapsort  Memory: 25kB
         Buffers: shared hit=27
         ->  Bitmap Heap Scan on orders  (cost=4.59..86.55 rows=21 width=22) (actual time=0.102..0.377 rows=21 loops=1)
               Recheck Cond: (customer_id = 12345)
               Heap Blocks: exact=21
               Buffers: shared hit=24
               ->  Bitmap Index Scan on idx_orders_customer_id  (cost=0.00..4.58 rows=21 width=0) (actual time=0.062..0.063 rows=21 loops=1)
                     Index Cond: (customer_id = 12345)
                     Buffers: shared hit=3
 Planning Time: 0.412 ms
 Execution Time: 0.521 ms
```

- Only 5 rows are needed, but all 21 are read and sorted. A `Sort` must consume its entire input before emitting the first row, so `Limit` cannot stop early.
- `top-N heapsort`: because of `LIMIT`, only the top 5 are kept in a heap instead of sorting everything. Without LIMIT it would be `quicksort`; exceeding `work_mem` would give `external merge` (on-disk sort).

```sql
CREATE INDEX CONCURRENTLY idx_orders_cust_created
    ON orders (customer_id, created_at DESC);
```

Output after the composite index:

```
 Limit  (cost=0.43..21.47 rows=5 width=22) (actual time=0.017..0.022 rows=5 loops=1)
   Buffers: shared hit=7 read=1
   I/O Timings: shared read=0.005
   ->  Index Scan using idx_orders_cust_created on orders  (cost=0.43..88.79 rows=21 width=22) (actual time=0.016..0.020 rows=5 loops=1)
         Index Cond: (customer_id = 12345)
         Buffers: shared hit=7 read=1
         I/O Timings: shared read=0.005
 Planning:
   Buffers: shared hit=81 read=7
   I/O Timings: shared read=0.142
 Planning Time: 0.473 ms
 Execution Time: 0.068 ms
```

| Item | Before composite index | After composite index |
|---|---|---|
| Plan | Limit → Sort → Bitmap Heap Scan → Bitmap Index Scan | Limit → Index Scan |
| Sort node | top-N heapsort | **none** |
| Rows read from table | 21 | **5** |
| Buffers | 27 | 8 (index 3 + table 5) |
| Execution Time | 0.521 ms | 0.068 ms (~7.7×) |

- Within the index, entries for the same `customer_id` are already in `created_at DESC` order, so no sort is needed.
- An Index Scan passes rows up one at a time, so it stops once `Limit` has received 5.
- The planner chose an Index Scan, not a Bitmap scan, because a Bitmap scan reorders by block and loses the index order.
- Limit cost: 0.43 + (88.79 − 0.43) × 5/21 ≈ **21.47**. The planner accounts for stopping early.
- With about 20 rows per customer the gain is small; with tens of thousands of rows per customer it becomes large.

**A composite index must be used from its leading column.**

```sql
EXPLAIN SELECT * FROM orders
WHERE created_at > now() - interval '1 day';
```

```
 Gather  (cost=1000.00..31332.33 rows=200 width=32)
   Workers Planned: 2
   ->  Parallel Seq Scan on orders  (cost=0.00..30312.33 rows=83 width=32)
         Filter: (created_at > (now() - '1 day'::interval))
```

| Condition | Uses composite index `(customer_id, created_at)` |
|---|---|
| `customer_id = ?` | Yes (leading column) |
| `customer_id = ? AND created_at > ?` | Yes |
| `customer_id = ? ORDER BY created_at` | Yes |
| `created_at > ?` only | No |

Like a phone book, the composite index is sorted by `customer_id` first, and by `created_at` only within each `customer_id`. It is like looking up someone in a phone book knowing only their first name.
(PostgreSQL 18's B-tree skip scan partly addresses this when the leading column has few distinct values, but it is not in 17.6, and with ~100,000 distinct `customer_id` values it would not help.)

### 8-2. Index Only Scan without touching the table (covering index)

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*), sum(amount)
FROM orders
WHERE customer_id = 12345;
```

Output before the covering index:

```
 Aggregate  (cost=86.66..86.67 rows=1 width=40) (actual time=0.843..0.845 rows=1 loops=1)
   Buffers: shared hit=17 read=7
   ->  Bitmap Heap Scan on orders  (cost=4.59..86.55 rows=21 width=6) (actual time=0.136..0.785 rows=21 loops=1)
         Recheck Cond: (customer_id = 12345)
         Heap Blocks: exact=21
         Buffers: shared hit=17 read=7
         ->  Bitmap Index Scan on idx_orders_cust_created  (cost=0.00..4.58 rows=21 width=0) (actual time=0.110..0.110 rows=21 loops=1)
               Index Cond: (customer_id = 12345)
               Buffers: shared hit=3
 Execution Time: 0.980 ms
```

- `amount` is not in the index, so 21 table blocks are read.
- The planner chose the composite index `idx_orders_cust_created` instead of `idx_orders_customer_id`. Its leading column is `customer_id`, so it can do the same job. **With the composite index in place, a single-column index on the same leading column is redundant.**

```sql
CREATE INDEX CONCURRENTLY idx_orders_cust_incl_amount
    ON orders (customer_id) INCLUDE (amount);
```

Output after the covering index:

```
 Aggregate  (cost=8.90..8.91 rows=1 width=40) (actual time=0.117..0.118 rows=1 loops=1)
   Buffers: shared hit=24 read=1
   ->  Index Only Scan using idx_orders_cust_incl_amount on orders  (cost=0.43..8.79 rows=21 width=6) (actual time=0.020..0.106 rows=21 loops=1)
         Index Cond: (customer_id = 12345)
         Heap Fetches: 21
         Buffers: shared hit=24 read=1
 Execution Time: 0.160 ms
```

It is an `Index Only Scan`, yet `Heap Fetches: 21`. All 21 rows still went to the table.

#### The visibility map

An index entry holds only the key and the row location (TID). Visibility information lives only in the row header in the table (`xmin`, `xmax`). So normally, even after finding a row via the index, the table must be checked for visibility. The **visibility map** is the shortcut that lets this check be skipped.

| Item | Details |
|---|---|
| Location | A separate file per table (`<table file>_vm`) |
| Granularity | 2 bits per table block |
| all-visible bit | Every row in the block is committed and visible to all transactions |
| all-frozen bit | Every row in the block is frozen (Scenario 5) |
| Set by | `VACUUM` only |
| Cleared by | Any `INSERT`/`UPDATE`/`DELETE` in the block. `ROLLBACK` does not set it again |
| Used by | Index Only Scan, VACUUM (skips all-visible blocks), planner (costs via `pg_class.relallvisible`) |

```sql
SELECT pg_relation_size('orders', 'vm') AS vm_bytes,
       pg_relation_filepath('orders')   AS heap_file;
```

```
 vm_bytes |    heap_file     
----------+------------------
     8192 | base/18055/18103
```

- 15,729 blocks × 2 bits ≈ 3.9 KB, so the visibility map is a single 8 KB page.
- `base/18055/18103`: `18055` is the OID of the `lab` database and `18103` is the file number (relfilenode) of `orders`. The data directory holds `18103` (main), `18103_fsm` (free space map), and `18103_vm` (visibility map) side by side.

#### Finding the cause: the UPDATE + ROLLBACK from step 2

```sql
-- a different customer that was never touched
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*), sum(amount) FROM orders WHERE customer_id = 12346;

SELECT relpages, relallvisible FROM pg_class WHERE relname = 'orders';
SELECT n_dead_tup, last_vacuum, last_autovacuum
FROM pg_stat_user_tables WHERE relname = 'orders';
```

```
   ->  Index Only Scan using idx_orders_cust_incl_amount on orders  (...) (actual time=0.196..0.201 rows=13 loops=1)
         Index Cond: (customer_id = 12346)
         Heap Fetches: 0
         Buffers: shared hit=4

 relpages | relallvisible 
----------+---------------
    15729 |         15707

 n_dead_tup | last_vacuum |        last_autovacuum        
------------+-------------+-------------------------------
         21 |             | 2026-12-11 02:42:50.180482+00
```

- Customer 12346, never touched, shows `Heap Fetches: 0` and 4 buffers.
- **22 blocks** are not all-visible: the 21 blocks that held the old row versions + 1 block that received the rolled-back new versions.
- `n_dead_tup = 21`: the new row versions left behind by the rolled-back `UPDATE`.
- Autovacuum ran right after the 2 million rows were inserted and marked the whole table all-visible (since PostgreSQL 13, inserts alone can trigger autovacuum). The `UPDATE` + `ROLLBACK` in step 2 then cleared the bits around customer 12345 only.
- The planner costs Index Only Scans from the table-wide ratio (15,707/15,729). It does not know the state of those specific 21 blocks, so it estimated a low cost of 8.79.

#### After VACUUM

```sql
VACUUM orders;

EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*), sum(amount) FROM orders WHERE customer_id = 12345;
```

```
 Aggregate  (cost=8.90..8.91 rows=1 width=40) (actual time=0.056..0.057 rows=1 loops=1)
   Buffers: shared hit=4
   ->  Index Only Scan using idx_orders_cust_incl_amount on orders  (cost=0.43..8.79 rows=21 width=6) (actual time=0.035..0.039 rows=21 loops=1)
         Index Cond: (customer_id = 12345)
         Heap Fetches: 0
         Buffers: shared hit=4
 Execution Time: 0.131 ms
```

| Stage | Plan | Heap Fetches | Buffers | Execution Time |
|---|---|---|---|---|
| Before covering index | Bitmap Heap Scan | (21 table blocks) | 24 | 0.980 ms |
| Covering index, before VACUUM | Index Only Scan | 21 | 25 | 0.160 ms |
| After VACUUM | Index Only Scan | **0** | **4** | 0.131 ms |

**Do not judge by the name "Index Only Scan" alone; check that `Heap Fetches` is 0** to know the table is really being skipped.

State after VACUUM:

```
 relpages | relallvisible 
----------+---------------
    15729 |         15728

 n_dead_tup |          last_vacuum          
------------+-------------------------------
          0 | 2026-12-12 02:57:07.936965+00
```

The dead tuples are gone, but one block is still not all-visible. This may be due to another transaction open at VACUUM time (such as Supabase background connections); the `pg_visibility` extension can show which block. Covered in Scenario 5.

---

## 9. Cleanup: Check Index Usage and Drop

```sql
SELECT indexrelname,
       idx_scan,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes
WHERE relname = 'orders'
ORDER BY idx_scan DESC;
```

Output:

```
        indexrelname         | idx_scan | size  
-----------------------------+----------+-------
 orders_pkey                 |  1314874 | 43 MB
 idx_orders_customer_id      |   786269 | 15 MB
 idx_orders_cust_incl_amount |        3 | 60 MB
 idx_orders_cust_created     |        2 | 60 MB
```

| Index | idx_scan | Where it came from | Size | Why that size |
|---|---|---|---|---|
| `orders_pkey` | 1,314,874 | Exactly Scenario 1's `fast.sql` transaction count | 43 MB | Unique values, no deduplication |
| `idx_orders_customer_id` | 786,269 | Step 6 pgbench 786,261 + EXPLAIN runs | 15 MB | Deduplication |
| `idx_orders_cust_incl_amount` | 3 | 3 runs in 8-2 | 60 MB | Indexes with `INCLUDE` do not use deduplication |
| `idx_orders_cust_created` | 2 | 8-1, 8-2 | 60 MB | `(customer_id, created_at)` pairs are nearly unique |

- `idx_scan` accumulates since the last stats reset. 2 or 3 does not mean "useless", only "recently created". In production, look at values accumulated over weeks.
- The four indexes total 178 MB, **larger than the table (123 MB)**. Every index is updated on each `INSERT`/`UPDATE`, so the benefit comes with a cost.

Drop the experimental indexes for the next scenarios.

```sql
DROP INDEX CONCURRENTLY idx_orders_cust_created;
DROP INDEX CONCURRENTLY idx_orders_cust_incl_amount;
\d orders
```

```
Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)
    "idx_orders_customer_id" btree (customer_id)
```

---

## Appendix: Plan Node Reference

### How the table is read

**Seq Scan**
Reads every block from first to last and checks the condition on each row. The cost is the same regardless of the condition (always 40,729 in this lab). `Filter` and `Rows Removed by Filter` mean rows were read and then discarded. Most efficient when a large fraction of rows is returned.

**Parallel Seq Scan + Gather**
Several processes split the Seq Scan, and `Gather` collects the results. Because of worker startup cost (1000) and per-row transfer cost (0.1), it pays off only when few rows are returned. Not used for `UPDATE`/`DELETE`.

**Index Scan**
Walks the index in key order and visits the table row for each entry immediately. Results come out in index order, which helps with sorting and `LIMIT`, and it can stop after reading only what is needed. Each row is a random I/O, so it gets expensive quickly as rows increase.

**Bitmap Index Scan + Bitmap Heap Scan**
1. `Bitmap Index Scan`: collects all matching row locations from the index into a bitmap.
2. `Bitmap Heap Scan`: sorts the locations by block and reads the table, visiting each block once.

A middle ground between Index Scan and Seq Scan. Random I/O does not explode even with many rows. Downsides: the first row comes only after the bitmap is complete, and the index order is lost. `Heap Blocks: exact=N` is the number of table blocks visited; `Recheck Cond` is shown so conditions can be rechecked if the bitmap becomes lossy.

**Index Only Scan**
Answers from the index alone when all needed columns are in it. For blocks not marked all-visible in the visibility map it still checks the table; that count is `Heap Fetches`.

### Nodes that process results

| Node | What it does |
|---|---|
| `Sort` | Consumes all input, then sorts; emits the first row only when done. `top-N heapsort` / `quicksort` / `external merge` |
| `Limit` | Stops requesting rows from below once it has N |
| `Aggregate` | Computes aggregates such as `count` and `sum` |
| `Update` | Updates the rows found by the node below |

### At a glance

| Method | Table read order | Result order | Best for | In this lab |
|---|---|---|---|---|
| Seq Scan | Block order, everything | Physical order | Large fractions | 70%+, UPDATE |
| Parallel Seq Scan | Blocks split, everything | Not guaranteed | Few rows from a big table, no index | Before index, transformed column |
| Index Scan | Index order, random | Index order | Few rows, ordering or LIMIT | Composite index + LIMIT 5 |
| Bitmap Heap Scan | Block order, needed blocks only | Physical order | Medium fractions, scattered rows | 0.01% – 50% |
| Index Only Scan | Table mostly untouched | Index order | All needed columns in the index | Covering index + after VACUUM |

---

## Key Takeaways

| Topic | Summary |
|---|---|
| `EXPLAIN` | Shows the estimated plan and cost without executing. Cost is not ms |
| `EXPLAIN (ANALYZE, BUFFERS)` | Real execution. Compare estimated vs actual rows, time, blocks. Wrap DML in `BEGIN ... ROLLBACK` |
| Filter vs Index Cond | Filter reads and discards; Index Cond goes straight to the rows |
| Index impact | Blocks 15,729 → 24, workload tps ~711× |
| Planner choice | On this table, Bitmap → Seq Scan switches between 50% and 70%. Forced runs confirmed the planner was right |
| Transformed columns | Index unusable and row estimates go wrong (default 0.5% selectivity) |
| Composite index | Used from the leading column. Matching sort order removes the Sort and lets LIMIT stop early |
| Covering index | `INCLUDE` enables Index Only Scan. `Heap Fetches` depends on the visibility map (VACUUM) |
| Index cost | Deduplication can make a 4× size difference; total index size can exceed the table |
| Fair comparison | Same pgbench options; compare second runs of `EXPLAIN ANALYZE` |
