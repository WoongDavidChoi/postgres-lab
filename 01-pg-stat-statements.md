# Scenario 1: Finding Slow Queries with pg_stat_statements

A hands-on lab that uses the `pg_stat_statements` extension to identify the queries putting the most load on a PostgreSQL server.
We run a mix of an indexed query (fast) and a non-indexed query (slow), then use the statistics to pinpoint what to optimize.

## Lab Environment

| Item | Value |
|---|---|
| PostgreSQL | 17.6 |
| Setup | Supabase PostgreSQL container running in local Docker |
| Superuser | `supabase_admin` |
| Lab user | `postgres` (a restricted, non-superuser role in Supabase) |
| Lab database | `lab` |

> **Supabase notes**
> In Supabase, the `postgres` role is not a superuser. A `lab=>` prompt means a regular user; `lab=#` means a superuser.
> Operations such as resetting statistics or `ALTER SYSTEM` must be run while connected as `supabase_admin`.
> `pg_stat_statements` is already loaded via `shared_preload_libraries` in Supabase by default.

---

## 0. Connect to the Container

```bash
# On the host
docker exec -it <container> bash

# Inside the container, connect as the superuser
psql -U supabase_admin -d postgres
```

## 1. Check Version and Settings

```sql
SELECT version();
SHOW shared_preload_libraries;
```

`pg_stat_statements` must appear in `shared_preload_libraries`.
On a plain PostgreSQL install where it is missing, set it as below and restart the server. (Skip this on Supabase.)

```sql
ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements';
ALTER SYSTEM SET pg_stat_statements.track = 'all';
```

## 2. Create the Lab Database and Install the Extension

Extensions are created per database.

```sql
CREATE DATABASE lab;
\c lab
CREATE EXTENSION pg_stat_statements;
\dx
```

Useful commands:

| Command | Purpose |
|---|---|
| `\l` | List databases |
| `\c lab` | Switch database |
| `\conninfo` | Show current database, user, and port |
| `SELECT current_database();` | Show current database |

## 3. Grant Privileges and Enable I/O Timing (as supabase_admin)

Grant the `postgres` role the ability to reset statistics and read all statistics.
`track_io_timing` must be on for the I/O time columns to record non-zero values. It takes effect on reload, without a restart.

```sql
-- psql -U supabase_admin -d lab
GRANT EXECUTE ON FUNCTION pg_stat_statements_reset TO postgres;
GRANT pg_read_all_stats TO postgres;

ALTER SYSTEM SET track_io_timing = on;
SELECT pg_reload_conf();
SHOW track_io_timing;
```

Output:

```
lab=# GRANT EXECUTE ON FUNCTION pg_stat_statements_reset TO postgres;
GRANT
lab=# GRANT pg_read_all_stats TO postgres;
GRANT ROLE
lab=# ALTER SYSTEM SET track_io_timing = on;
ALTER SYSTEM
lab=# SELECT pg_reload_conf();
 pg_reload_conf 
----------------
 t
(1 row)

lab=# SHOW track_io_timing;
 track_io_timing 
-----------------
 on
(1 row)
```

- `GRANT EXECUTE ...`: by default, only superusers can run `pg_stat_statements_reset()`.
- `pg_read_all_stats`: without this role, query text executed by other users is masked as `<insufficient privilege>`.

## 4. Generate Test Data

`customer_id` is **intentionally left without an index.** (`order_id` is the primary key, so it gets an index automatically.)

```sql
CREATE TABLE orders (
    order_id    bigserial PRIMARY KEY,
    customer_id int,
    status      text,
    amount      numeric(10,2),
    created_at  timestamp
);

INSERT INTO orders (customer_id, status, amount, created_at)
SELECT (random()*100000)::int,
       (ARRAY['NEW','PAID','SHIPPED','CANCELLED'])[1 + (random()*3)::int],
       round((random()*1000)::numeric, 2),
       now() - (random() * interval '365 days')
FROM generate_series(1, 2000000);

ANALYZE orders;
SELECT pg_size_pretty(pg_total_relation_size('orders'));
```

With 2 million rows and 100,000 distinct customer IDs, each customer has about 20 rows on average.

## 5. Reset Statistics

Clear the statistics so only the lab queries are visible.

```sql
SELECT pg_stat_statements_reset();
```

### Troubleshooting: Permission Error

Running it as a regular user (`postgres`) fails:

```
lab=> SELECT pg_stat_statements_reset();
ERROR:  permission denied for function pg_stat_statements_reset
```

Connecting as the superuser succeeds. (After the GRANT in step 3, `postgres` can run it too.)

```
f61155471a6a:/# psql -U supabase_admin -d lab
psql (17.6)
Type "help" for help.

lab=# SELECT pg_stat_statements_reset();
   pg_stat_statements_reset    
-------------------------------
 2026-12-11 02:48:37.362373+00
(1 row)
```

## 6. Run the Workload

Create two pgbench scripts in the container shell. Any directory with write permission works.

```bash
cd /tmp

cat > fast.sql <<'EOF'
\set id random(1, 2000000)
SELECT * FROM orders WHERE order_id = :id;
EOF

cat > slow.sql <<'EOF'
\set cid random(1, 100000)
SELECT * FROM orders WHERE customer_id = :cid;
EOF

pgbench -U postgres -n -c 4 -T 30 -f fast.sql lab
pgbench -U postgres -n -c 2 -T 30 -f slow.sql lab
```

pgbench options:

| Option | Meaning |
|---|---|
| `-U postgres` | Connection user |
| `-n` | Skip the pre-run VACUUM (we are not using the default pgbench tables) |
| `-c 4` | Number of concurrent clients (not a repeat count) |
| `-T 30` | Run repeatedly for 30 seconds (for a fixed count use `-t 100` = 100 transactions per client) |
| `-f` | Custom script file |

- The `\set` line picks a new random ID for every transaction.
- There is no `BEGIN`, so each SELECT runs as its own transaction in autocommit mode (PostgreSQL's default).
- The two commands run sequentially, but `pg_stat_statements` is cumulative, so the results are unaffected. To run them concurrently, append `&` to the first command.
- To save results to a file, use `| tee fast_result.txt` or `> fast_result.txt 2>&1`.

> **Note:** This lab used different values, `-c 4` and `-c 2`, to mimic a real service where fast queries are frequent and slow queries are occasional.
> For a fair comparison between the two queries, use the same `-c` value. The before/after index comparison in Scenario 2 will use matching values.

Output:

```
pgbench (17.6)
transaction type: fast.sql
scaling factor: 1
query mode: simple
number of clients: 4
number of threads: 1
maximum number of tries: 1
duration: 30 s
number of transactions actually processed: 1314874
number of failed transactions: 0 (0.000%)
latency average = 0.091 ms
initial connection time = 26.503 ms
tps = 43867.720843 (without initial connection time)
pgbench (17.6)
transaction type: slow.sql
scaling factor: 1
query mode: simple
number of clients: 2
number of threads: 1
maximum number of tries: 1
duration: 30 s
number of transactions actually processed: 993
number of failed transactions: 0 (0.000%)
latency average = 60.525 ms
initial connection time = 7.335 ms
tps = 33.044260 (without initial connection time)
```

How to read the pgbench output:

| Line | Meaning | fast | slow |
|---|---|---|---|
| number of transactions actually processed | Total transactions completed in 30 seconds | 1,314,874 | 993 |
| number of failed transactions | Failures (0 means clean run) | 0 | 0 |
| latency average | Average response time per transaction (client side) | 0.091 ms | 60.525 ms |
| tps | Transactions per second | ~43,868 | ~33 |

## 7. Top Queries by Total Execution Time

```sql
SELECT queryid,
       calls,
       round(total_exec_time::numeric, 1) AS total_ms,
       round(mean_exec_time::numeric, 2)  AS mean_ms,
       rows,
       left(query, 60) AS query
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 10;
```

Output:

```
       queryid        |  calls  | total_ms | mean_ms |  rows   |                            query                             
----------------------+---------+----------+---------+---------+--------------------------------------------------------------
  4297686100477161709 |     993 |  59673.3 |   60.09 |   19762 | SELECT * FROM orders WHERE customer_id = $1
  8355896748550963763 | 1314874 |  14319.2 |    0.01 | 1314874 | SELECT * FROM orders WHERE order_id = $1
 -1523633682828245113 |     108 |     37.4 |    0.35 |       0 | WITH                                                        +
                      |         |          |         |         | base_types AS (                                             +
                      |         |          |         |         |   WITH RECURSIVE                                            +
                      |         |          |         |         |   recurse AS (                                              +
                      |         |          |         |         |     SEL
 -6475819598641688648 |     108 |     30.2 |    0.28 |     108 | SELECT pg_catalog.obj_description($1::regnamespace, 'pg_name
 -7670432349448921581 |     108 |     17.7 |    0.16 |     108 | SELECT                                                      +
                      |         |          |         |         |   n.nspname AS table_schema,                                +
                      |         |          |         |         |   c.relname AS table_nam
  1061789016636581695 |     108 |      5.2 |    0.05 |     108 | select set_config('search_path', $1, true), set_config($2, $
 -4932758714076188976 |       1 |      2.6 |    2.58 |       0 | GRANT EXECUTE ON FUNCTION pg_stat_statements_reset TO postgr
  -790737977892215988 |       1 |      2.5 |    2.49 |       0 | ALTER SYSTEM SET track_io_timing = on
 -7960924539679745840 |      18 |      2.4 |    0.13 |      18 | SELECT t0."id", t0."name", t0."external_id", t0."jwt_secret"
  6698503010847756279 |       1 |      2.3 |    2.27 |       0 | GRANT pg_read_all_stats TO postgres
(10 rows)
```

## 8. Top Queries by Mean Execution Time and I/O

```sql
SELECT calls,
       round(mean_exec_time::numeric, 2) AS mean_ms,
       shared_blks_hit,
       shared_blks_read,
       round(100.0 * shared_blks_hit / nullif(shared_blks_hit + shared_blks_read, 0), 1) AS hit_pct,
       round(shared_blk_read_time::numeric, 1) AS read_ms,
       left(query, 60) AS query
FROM pg_stat_statements
ORDER BY mean_exec_time DESC
LIMIT 10;
```

### Troubleshooting: Column Renamed in PostgreSQL 17

`blk_read_time` in PostgreSQL 16 and earlier was renamed to `shared_blk_read_time` in 17.

```
ERROR:  column "blk_read_time" does not exist
LINE 6:        round(blk_read_time::numeric, 1) AS read_ms,
```

Output:

```
 calls | mean_ms | shared_blks_hit | shared_blks_read | hit_pct | read_ms |                            query                             
-------+---------+-----------------+------------------+---------+---------+--------------------------------------------------------------
   993 |   60.09 |        15481612 |           137285 |    99.1 |   717.2 | SELECT * FROM orders WHERE customer_id = $1
     1 |    2.58 |              66 |               11 |    85.7 |     0.0 | GRANT EXECUTE ON FUNCTION pg_stat_statements_reset TO postgr
     1 |    2.49 |               0 |                0 |         |     0.0 | ALTER SYSTEM SET track_io_timing = on
     1 |    2.27 |              30 |               13 |    69.8 |     0.0 | GRANT pg_read_all_stats TO postgres
     1 |    2.15 |               0 |                0 |         |     0.0 | SELECT pg_stat_statements_reset()
     1 |    0.69 |              19 |                3 |    86.4 |     0.2 | SELECT queryid,                                             +
       |         |                 |                  |         |         |        calls,                                               +
       |         |                 |                  |         |         |        round(total_exec_time::
   118 |    0.34 |            3996 |              252 |    94.1 |     2.1 | WITH                                                        +
       |         |                 |                  |         |         | base_types AS (                                             +
       |         |                 |                  |         |         |   WITH RECURSIVE                                            +
       |         |                 |                  |         |         |   recurse AS (                                              +
       |         |                 |                  |         |         |     SEL
   118 |    0.28 |             687 |               21 |    97.0 |     0.2 | SELECT pg_catalog.obj_description($1::regnamespace, 'pg_name
     2 |    0.21 |               1 |                1 |    50.0 |     0.1 | SELECT f0."id", f0."name", f0."enabled", f0."rollout_percent
   118 |    0.16 |            1110 |               70 |    94.1 |     0.8 | SELECT                                                      +
       |         |                 |                  |         |         |   n.nspname AS table_schema,                                +
       |         |                 |                  |         |         |   c.relname AS table_nam
(10 rows)
```

### (Optional) Filter to Lab Queries Only

To exclude the catalog queries that Supabase's internal services run periodically (the rows with 108 or 118 calls):

```sql
SELECT calls,
       round(total_exec_time::numeric, 1) AS total_ms,
       round(mean_exec_time::numeric, 3)  AS mean_ms,
       rows,
       round(rows::numeric / calls, 1)    AS rows_per_call,
       (shared_blks_hit + shared_blks_read) / calls AS blks_per_call,
       left(query, 50) AS query
FROM pg_stat_statements
WHERE query ILIKE '%orders%'
  AND query NOT ILIKE '%pg_stat_statements%'
ORDER BY total_exec_time DESC;
```

---

## 9. Analysis

### Summary

| | slow (`customer_id`) | fast (`order_id`) |
|---|---|---|
| Index | None | Primary key (B-tree) |
| calls | 993 | 1,314,874 |
| total_exec_time | 59,673 ms (~60 s) | 14,319 ms (~14 s) |
| mean_exec_time | 60.09 ms | 0.01 ms |
| rows / call | ~19.9 | 1 |
| blocks / call | ~15,700 | a few |

### Why the Difference

`order_id` is the primary key, so its B-tree index lets PostgreSQL descend a few levels and go straight to the row.
`customer_id` has no index, so every call reads all 2 million rows and compares each one (Seq Scan).

### Key Observations

1. **Call count does not equal load.**
   The slow query has only 0.08% of the fast query's calls, yet more than 4x its total execution time. From a server-load perspective, the query to fix first is the one at the top of `total_exec_time`.

2. **It reads the whole table to find 20 rows.**
   (15,481,612 + 137,285) / 993 ≈ ~15,700 blocks per call × 8 KB ≈ 123 MB, which matches the full size of the orders table.
   Meanwhile, rows = 19,762 / 993 ≈ 19.9 per call, matching the data distribution (2,000,000 / 100,000 = 20).

3. **A 99.1% hit_pct does not mean "fast."**
   It only means most blocks came from shared buffers (memory). The query is slow because it reads far too many blocks. Look at **blocks read per call**, not the hit ratio.

4. **shared_blks_read does not mean "disk read."**
   137,285 blocks in 717 ms is about 5 µs per block, much faster than a real disk, so these came from the OS page cache.
   `shared_blks_read` means "fetched from outside PostgreSQL's buffer pool." Measuring this time is only possible with `track_io_timing = on`.

5. **Server execution time differs from client response time.**
   The fast query takes 0.01 ms on the server, but pgbench reports 0.091 ms latency. About 90% of its response time is non-execution overhead such as network round trips and parsing.
   For the slow query, 60.09 ms vs 60.5 ms means almost all of it is execution time.
   If an application feels slow but `pg_stat_statements` shows small times, suspect something outside the database (network, connections, application).

6. **When to use each sort order**
   - `ORDER BY total_exec_time`: queries consuming the most total server load
   - `ORDER BY mean_exec_time`: individual queries that users perceive as slow

## Conclusion

The optimization target is queryid `4297686100477161709`:

```sql
SELECT * FROM orders WHERE customer_id = $1
```

In Scenario 2, we will confirm the Seq Scan with `EXPLAIN`, create an index on `customer_id`, rerun the same workload, and compare how these numbers change.
