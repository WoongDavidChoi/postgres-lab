# 1. pg_stat_statements

Put load on the server and find the query that uses the most time.

## At a glance

```text
pgbench 15s × 2                       pg_stat_statements
 fast.sql: WHERE order_id = ?    ─┐   groups by query shape and accumulates
 slow.sql: WHERE customer_id = ? ─┴─▶ calls, total/mean time, blocks read
```

| Query | Calls | Mean | Share of total time |
|---|---|---|---|
| `WHERE customer_id = $1` (no index) | 515 | 115.77 ms | 89.7% |
| `WHERE order_id = $1` (primary key) | 654,059 | 0.01 ms | 10.3% |

## 1-1. Check that the extension is loaded

**Input**

```bash
A -c "SHOW shared_preload_libraries"
A -c "SELECT name, setting, context FROM pg_settings WHERE name IN ('pg_stat_statements.max','pg_stat_statements.track','track_io_timing') ORDER BY 1"
```

**Output**

```text
                                                     shared_preload_libraries                                                      
-----------------------------------------------------------------------------------------------------------------------------------
 pg_stat_statements, pgaudit, plpgsql, plpgsql_check, pg_cron, pg_net, pgsodium, auto_explain, pg_tle, plan_filter, supabase_vault
(1 row)

           name           | setting |  context   
--------------------------+---------+------------
 pg_stat_statements.max   | 5000    | postmaster
 pg_stat_statements.track | top     | superuser
 track_io_timing          | off     | superuser
(3 rows)
```

**Explanation**

- `pg_stat_statements` is in `shared_preload_libraries`, so it is ready to use. That setting is read only at server start; on a plain PostgreSQL you would have to restart after adding it.
- `pg_stat_statements.max` = 5000: up to 5,000 query shapes are remembered.
- `track = top`: counts only statements sent by clients, not those run inside functions.
- `track_io_timing` is off, so disk read time is not recorded. The next step turns it on.

## 1-2. Turn on I/O timing

**Input**

```bash
A -c "ALTER SYSTEM SET track_io_timing = on" -c "SELECT pg_reload_conf()"
P -c "SHOW track_io_timing"
```

**Output**

```text
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 track_io_timing 
-----------------
 on
(1 row)
```

**Explanation**

Settings whose `context` is `superuser` take effect on reload (`pg_reload_conf()`) without a restart. `ALTER SYSTEM` writes the value to `postgresql.auto.conf` in the data directory.

With `track_io_timing` on, the system clock is read for every timed I/O. On most Linux systems the cost is small, but on a production server check it first with `pg_test_timing`.

## 1-3. Create the load query files

**Input**

```bash
X sh -c 'cat > /tmp/fast.sql' <<'EOF'
\set id random(1, 2000000)
SELECT * FROM orders WHERE order_id = :id;
EOF
X sh -c 'cat > /tmp/slow.sql' <<'EOF'
\set c random(1, 100000)
SELECT * FROM orders WHERE customer_id = :c;
EOF
X head /tmp/fast.sql /tmp/slow.sql
```

**Output**

```text
==> /tmp/fast.sql <==
\set id random(1, 2000000)
SELECT * FROM orders WHERE order_id = :id;

==> /tmp/slow.sql <==
\set c random(1, 100000)
SELECT * FROM orders WHERE customer_id = :c;
```

**Explanation**

- `fast.sql`: looks up one row by primary key.
- `slow.sql`: looks up by `customer_id`, which has no index.
- `\set ... random()` is a pgbench variable that gets a new value on every run.

## 1-4. Reset the statistics and run the load

**Input**

```bash
A -c "SELECT pg_stat_statements_reset()"
X pgbench -n -U postgres -d lab -f /tmp/fast.sql -c 4 -T 15 2>&1 | grep -E 'transactions actually|latency average|tps'
X pgbench -n -U postgres -d lab -f /tmp/slow.sql -c 4 -T 15 2>&1 | grep -E 'transactions actually|latency average|tps'
```

**Output**

```text
   pg_stat_statements_reset    
-------------------------------
 2026-12-19 04:34:07.107539+00
(1 row)

number of transactions actually processed: 654059
latency average = 0.092 ms
tps = 43654.881490 (without initial connection time)
number of transactions actually processed: 515
latency average = 116.791 ms
tps = 34.249185 (without initial connection time)
```

**Explanation**

| Load | Transactions | Mean latency | Throughput |
|---|---|---|---|
| fast (primary key) | 654,059 | 0.092 ms | 43,655 tps |
| slow (no index) | 515 | 116.791 ms | 34 tps |

Same 15 seconds, same 4 connections, yet throughput differs by about 1,270×. Here it is obvious that slow is the problem, but in production you cannot split queries out and run them like this. So the next step finds it from statistics.

## 1-5. Find the queries with the largest total time

**Input**

```bash
P <<'SQL'
SELECT left(query, 45) AS query, calls,
       round(total_exec_time::numeric) AS total_ms,
       round(mean_exec_time::numeric, 2) AS mean_ms,
       round((100 * total_exec_time / sum(total_exec_time) OVER ())::numeric, 1) AS pct
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = 'lab')
ORDER BY total_exec_time DESC LIMIT 5;
SQL
```

**Output**

```text
                    query                    | calls  | total_ms | mean_ms | pct  
---------------------------------------------+--------+----------+---------+------
 SELECT * FROM orders WHERE customer_id = $1 |    515 |    59624 |  115.77 | 89.7
 SELECT * FROM orders WHERE order_id = $1    | 654059 |     6838 |    0.01 | 10.3
 SELECT pg_stat_statements_reset()           |      1 |        0 |    0.49 |  0.0
(3 rows)
```

**Explanation**

- **Sorting by total execution time (`total_ms`) is the key.** Sorted by calls, the `order_id` query comes first, but the one that used 89.7% of server time is the `customer_id` query with only 515 calls.
- Constants are replaced with `$1`, so queries of the same shape are grouped. `customer_id = 1` and `customer_id = 2` become one row.

## 1-6. Compare how much one execution reads

**Input**

```bash
P <<'SQL'
SELECT left(query, 45) AS query,
       rows / calls AS rows_per_call,
       (shared_blks_hit + shared_blks_read) / calls AS blocks_per_call,
       round(100.0 * shared_blks_hit / nullif(shared_blks_hit + shared_blks_read, 0), 1) AS hit_pct,
       round(shared_blk_read_time::numeric, 1) AS read_ms_total
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = 'lab') AND query LIKE 'SELECT * FROM orders%'
ORDER BY mean_exec_time DESC;
SQL
```

**Output**

```text
                    query                    | rows_per_call | blocks_per_call | hit_pct | read_ms_total 
---------------------------------------------+---------------+-----------------+---------+---------------
 SELECT * FROM orders WHERE customer_id = $1 |            19 |           15059 |    98.4 |         804.5
 SELECT * FROM orders WHERE order_id = $1    |             1 |               4 |    92.9 |        1058.9
(2 rows)
```

**Explanation**

| Query | Rows returned per call | Blocks read per call |
|---|---|---|
| `customer_id` | 19 | 15,059 |
| `order_id` | 1 | 4 |

- The `customer_id` query reads 15,059 blocks to return 19 rows (the average of about 20, truncated to an integer). That is exactly the table's page count, which we will see in 2-2. In other words, **it reads the whole table every time.**
- Both queries have a `hit_pct` above 90%. The table is almost entirely in memory (including the OS cache), so the slowness comes from how much is read, not from the disk.
- `read_ms_total` is cumulative, so the frequently called `order_id` query has the larger value. It is not time per call.

---

[Previous](00-setup.md) | [Index](README.md) | [Next](02-explain.md)
