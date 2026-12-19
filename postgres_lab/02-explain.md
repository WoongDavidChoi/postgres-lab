# 2. Reading EXPLAIN

Read execution plans and see where the costs and estimated row counts come from.

## At a glance

```text
Gather  (cost=1000.00..26477.77 rows=21 width=31)
  │       startup..total cost     est. rows  row width (bytes)
  └─ Parallel Seq Scan on orders  ← the lowest node runs first
        Filter: (customer_id = 4242)
```

| Option | Actually runs the query | Shows |
|---|---|---|
| `EXPLAIN` | No | Estimated plan and cost |
| `EXPLAIN ANALYZE` | **Yes** | Actual time and row counts |
| `EXPLAIN (ANALYZE, BUFFERS)` | **Yes** | The above plus pages read |

## 2-1. View the estimated plan

**Input**

```bash
P -c "EXPLAIN SELECT * FROM orders WHERE customer_id = 4242"
```

**Output**

```text
                                QUERY PLAN                                
--------------------------------------------------------------------------
 Gather  (cost=1000.00..26477.77 rows=21 width=31)
   Workers Planned: 2
   ->  Parallel Seq Scan on orders  (cost=0.00..25475.67 rows=9 width=31)
         Filter: (customer_id = 4242)
(4 rows)
```

**Explanation**

- With no index, this is a **Seq Scan** that reads the whole table. Three processes (one leader and two workers) share the scan in parallel.
- `rows=9` is what each process is expected to return; `Gather` combines them into 21 rows.
- `cost` is not time but a relative unit used by the planner. The baseline is "reading one page sequentially = 1.0".

## 2-2. Follow the cost calculation

**Input**

```bash
P <<'SQL'
SET max_parallel_workers_per_gather = 0;
EXPLAIN SELECT * FROM orders WHERE customer_id = 4242;
SELECT relpages, reltuples,
       relpages * current_setting('seq_page_cost')::float
     + reltuples * (current_setting('cpu_tuple_cost')::float + current_setting('cpu_operator_cost')::float) AS total_cost
FROM pg_class WHERE relname = 'orders';
SQL
```

**Output**

```text
SET
                         QUERY PLAN                         
------------------------------------------------------------
 Seq Scan on orders  (cost=0.00..40059.00 rows=21 width=31)
   Filter: (customer_id = 4242)
(2 rows)

 relpages | reltuples | total_cost 
----------+-----------+------------
    15059 |     2e+06 |      40059
(1 row)
```

**Explanation**

With parallelism off, the arithmetic is simple.

```text
total cost = pages × seq_page_cost + rows × (cpu_tuple_cost + cpu_operator_cost)
           = 15,059 × 1.0 + 2,000,000 × (0.01 + 0.0025)
           = 15,059 + 25,000 = 40,059
```

This matches `40059.00` in the plan exactly. `cpu_operator_cost` is the cost of evaluating `customer_id = 4242` once. The parallel plan (26,477) is cheaper, which is why it was chosen in 2-1.

## 2-3. Run it for real

**Input**

```bash
P -c "EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id = 4242"
```

**Output**

```text
                                                     QUERY PLAN                                                      
---------------------------------------------------------------------------------------------------------------------
 Gather  (cost=1000.00..26477.77 rows=21 width=31) (actual time=1.300..47.020 rows=21 loops=1)
   Workers Planned: 2
   Workers Launched: 2
   Buffers: shared hit=15059
   ->  Parallel Seq Scan on orders  (cost=0.00..25475.67 rows=9 width=31) (actual time=1.202..37.026 rows=7 loops=3)
         Filter: (customer_id = 4242)
         Rows Removed by Filter: 666660
         Buffers: shared hit=15059
 Planning:
   Buffers: shared hit=69
 Planning Time: 0.256 ms
 Execution Time: 47.112 ms
(12 rows)
```

**Explanation**

- `actual time=1.300..47.020`: 1.3 ms to the first row, 47 ms to the end.
- On a node with `loops=3`, `rows=7` and `Rows Removed by Filter: 666660` are **averages per process**. Multiply by 3: about 2 million rows were discarded to find 21.
- `Buffers: shared hit=15059`: every page of the table was read from memory (shared buffers).
- The estimate (`rows=21`) matches the actual (`rows=21`), so the statistics are accurate. If the two differ by 10× or more, suspect `ANALYZE` first.

## 2-4. Where the row estimate comes from

**Input**

```bash
P <<'SQL'
SELECT attname, n_distinct, null_frac, correlation
FROM pg_stats WHERE tablename = 'orders' AND attname IN ('customer_id','status','created_at') ORDER BY attname;
SELECT c.reltuples / CASE WHEN s.n_distinct < 0 THEN -s.n_distinct * c.reltuples ELSE s.n_distinct END AS rows_per_customer
FROM pg_class c JOIN pg_stats s ON s.tablename = c.relname AND s.attname = 'customer_id' WHERE c.relname = 'orders';
SQL
```

**Output**

```text
   attname   | n_distinct | null_frac | correlation 
-------------+------------+-----------+-------------
 created_at  |         -1 |         0 |   0.0146403
 customer_id |      95321 |         0 | 0.000592694
 status      |          5 |         0 |    0.522872
(3 rows)

 rows_per_customer 
-------------------
           20.9817
(1 row)
```

**Explanation**

- The planner uses statistics that `ANALYZE` built from a sample of 30,000 rows. It estimated 95,321 distinct `customer_id` values (about 100,000 in reality).
- So estimated rows = 2,000,000 ÷ 95,321 ≈ 21, matching `rows=21` in 2-1.
- `n_distinct = -1` means "every row is different" (negative values are a fraction of the row count).
- `correlation` shows how closely the value order follows the physical row order on disk. For `created_at` and `customer_id` it is close to 0, so rows found by a range on these values are scattered across many pages. The planner takes this into account when deciding whether to use an index in 3-4.

## 2-5. EXPLAIN ANALYZE an UPDATE safely

**Input**

```bash
P <<'SQL'
SELECT count(*), sum(amount) FROM orders WHERE customer_id = 4242;
BEGIN;
EXPLAIN (ANALYZE, COSTS OFF) UPDATE orders SET amount = amount + 1 WHERE customer_id = 4242;
ROLLBACK;
SELECT count(*), sum(amount) FROM orders WHERE customer_id = 4242;
SQL
```

**Output**

```text
 count |   sum    
-------+----------
    21 | 10951.69
(1 row)

BEGIN
                              QUERY PLAN                              
----------------------------------------------------------------------
 Update on orders (actual time=89.060..89.061 rows=0 loops=1)
   ->  Seq Scan on orders (actual time=0.550..88.545 rows=21 loops=1)
         Filter: (customer_id = 4242)
         Rows Removed by Filter: 1999979
 Planning Time: 0.071 ms
 Execution Time: 89.173 ms
(6 rows)

ROLLBACK
 count |   sum    
-------+----------
    21 | 10951.69
(1 row)
```

**Explanation**

- `EXPLAIN ANALYZE` **really executes the statement.** Run UPDATE or DELETE between `BEGIN` and `ROLLBACK` so the data does not change.
- `Seq Scan ... rows=21` in the plan means 21 rows were actually updated; the unchanged `sum` (10,951.69) after ROLLBACK confirms they were rolled back.
- Even after ROLLBACK, the new row versions (tuples) created by the update stay in the table. We see these traces in 3-8 and 6-3.

## 2-6. When a sort overflows memory

**Input**

```bash
P <<'SQL'
SHOW work_mem;
EXPLAIN (ANALYZE, COSTS OFF) SELECT * FROM orders ORDER BY created_at DESC LIMIT 10;
EXPLAIN (ANALYZE, COSTS OFF) SELECT * FROM (SELECT * FROM orders ORDER BY amount) s OFFSET 1999999;
SQL
```

**Output**

```text
 work_mem 
----------
 4MB
(1 row)

                                          QUERY PLAN                                           
-----------------------------------------------------------------------------------------------
 Limit (actual time=87.747..93.805 rows=10 loops=1)
   ->  Gather Merge (actual time=87.745..93.801 rows=10 loops=1)
         Workers Planned: 2
         Workers Launched: 2
         ->  Sort (actual time=84.128..84.130 rows=8 loops=3)
               Sort Key: created_at DESC
               Sort Method: top-N heapsort  Memory: 26kB
               Worker 0:  Sort Method: top-N heapsort  Memory: 26kB
               Worker 1:  Sort Method: top-N heapsort  Memory: 26kB
               ->  Parallel Seq Scan on orders (actual time=0.024..47.008 rows=666667 loops=3)
 Planning Time: 0.322 ms
 Execution Time: 93.881 ms
(12 rows)

                                          QUERY PLAN                                           
-----------------------------------------------------------------------------------------------
 Limit (actual time=878.709..889.573 rows=1 loops=1)
   ->  Gather Merge (actual time=284.680..824.969 rows=2000000 loops=1)
         Workers Planned: 2
         Workers Launched: 2
         ->  Sort (actual time=276.422..457.701 rows=666667 loops=3)
               Sort Key: orders.amount
               Sort Method: external merge  Disk: 26272kB
               Worker 0:  Sort Method: external merge  Disk: 27584kB
               Worker 1:  Sort Method: external merge  Disk: 30912kB
               ->  Parallel Seq Scan on orders (actual time=0.014..51.081 rows=666667 loops=3)
 Planning Time: 0.114 ms
 Execution Time: 893.333 ms
(12 rows)
```

**Explanation**

| Query | Sort method | Space used | Time |
|---|---|---|---|
| `ORDER BY created_at DESC LIMIT 10` | top-N heapsort | 26 kB memory | 93.9 ms |
| Sort all 2M rows by `amount` | external merge | about 26–31 MB disk × 3 | 893.3 ms |

- With `LIMIT`, only the top 10 need to be kept, so almost no memory is used.
- Sorting everything exceeds `work_mem` (4 MB), so the data is written to temporary files in pieces and merged (`external merge`). The limit applies per sort and per process, so raising it carelessly can run the server out of memory.

---

[Previous](01-pg-stat-statements.md) | [Index](README.md) | [Next](03-indexes.md)
