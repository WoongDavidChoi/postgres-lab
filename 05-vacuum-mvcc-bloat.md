# Scenario 5: VACUUM, MVCC, and Table Bloat Management

In PostgreSQL, `UPDATE` and `DELETE` do not remove rows immediately. They **leave old versions behind (dead tuples).** In this scenario we look at row versions directly, deliberately bloat the `orders` table, and manage it with `VACUUM`, autovacuum, `VACUUM FULL`, and fillfactor/HOT. We finish with XID age, FREEZE, and how XID wraparound works.

## Lab Environment

| Item | Value |
|---|---|
| PostgreSQL | 17.6 |
| Setup | Supabase PostgreSQL container running in local Docker |
| Superuser | `supabase_admin` |
| Lab user | `postgres` (owner of `orders`) |
| Lab DB | `lab` |
| Table | `orders` (2M rows, `orders_pkey`, `idx_orders_customer_id`) |
| Free disk | 226 GB (`df -h /var/lib/postgresql/data`) |

| Session | Connection | Purpose |
|---|---|---|
| **[A]** | `psql -U postgres -d lab` | Main working session |
| **[B]** | `psql -U postgres -d lab` | Second session (holds snapshot or lock) |
| **[C]** | `psql -U postgres -d lab` | Used only in step 7 |
| **[ADMIN]** | `psql -U supabase_admin -d lab` | `pageinspect`, extensions, lock monitoring |

> **psql tips**
> - When output is wider than the screen, psql opens a pager (`less`). Press `q` to exit, or turn it off with `\pset pager off`. Use `\x` for vertical output when there are many columns.
> - Variables saved with `\set` **disappear when the psql session ends.** Define them again after reconnecting.
> - `\set` takes **one line only**, and single quotes inside the value are stripped. Wrap the value in single quotes and write inner single quotes as `''` (two). Double quotes cannot be used instead, because in SQL they mean an identifier (column or table name).
> - To reuse a multi-line query, a **view** is easier than `\set`.

---

## 0. Starting State

**[A]**

```sql
\timing on
\d orders
```

```
Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)
    "idx_orders_customer_id" btree (customer_id)
```

- Every UPDATE in this scenario changes `amount`. HOT updates are possible only if `amount` is not part of any index (key, `INCLUDE`, expression, or partial index predicate). Confirmed.

Save a frequently used stats query as a variable.

```sql
\set stat 'SELECT n_live_tup, n_dead_tup, n_tup_upd, n_tup_hot_upd, n_tup_newpage_upd, last_vacuum, last_autovacuum, vacuum_count, autovacuum_count, pg_size_pretty(pg_relation_size(relid)) AS heap, pg_size_pretty(pg_indexes_size(relid)) AS idx FROM pg_stat_user_tables WHERE relname = ''orders'';'

:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd |          last_vacuum          |        last_autovacuum        | vacuum_count | autovacuum_count |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-------------------------------+-------------------------------+--------------+------------------+--------+-------
    2000000 |          0 |        37 |            12 |                25 | 2026-12-12 02:57:07.936965+00 | 2026-12-12 10:03:33.758299+00 |            1 |                3 | 123 MB | 58 MB
```

| Column | Meaning |
|---|---|
| `n_live_tup` / `n_dead_tup` | Live / dead rows (estimates) |
| `n_tup_upd` | Cumulative updated rows, including rolled-back UPDATEs |
| `n_tup_hot_upd` | Of those, HOT updates |
| `n_tup_newpage_upd` | Of those, updates whose new version went to another page (PG 16+) |
| `heap` / `idx` | Table size / total index size |

- `n_tup_upd` 37 is left over from UPDATEs in earlier scenarios.
- `last_autovacuum` a day earlier is most likely the **insert-triggered autovacuum** (`autovacuum_vacuum_insert_threshold`, PG 13+) after the scenario 4 restore inserted many rows.

Check the autovacuum settings.

```sql
SELECT name, setting, unit
FROM pg_settings
WHERE name IN ('autovacuum', 'autovacuum_naptime',
               'autovacuum_vacuum_threshold', 'autovacuum_vacuum_scale_factor',
               'autovacuum_vacuum_insert_threshold', 'autovacuum_analyze_scale_factor',
               'autovacuum_vacuum_cost_limit', 'autovacuum_vacuum_cost_delay',
               'autovacuum_freeze_max_age', 'maintenance_work_mem')
ORDER BY name;
```

```
                name                |  setting  | unit
------------------------------------+-----------+------
 autovacuum                         | on        |
 autovacuum_analyze_scale_factor    | 0.1       |
 autovacuum_freeze_max_age          | 200000000 |
 autovacuum_naptime                 | 60        | s
 autovacuum_vacuum_cost_delay       | 2         | ms
 autovacuum_vacuum_cost_limit       | -1        |
 autovacuum_vacuum_insert_threshold | 1000      |
 autovacuum_vacuum_scale_factor     | 0.2       |
 autovacuum_vacuum_threshold        | 50        |
 maintenance_work_mem               | 65536     | kB
```

| Setting | Meaning |
|---|---|
| `autovacuum_naptime` 60 s | Looks for tables to vacuum every minute |
| `autovacuum_vacuum_cost_limit` -1 | Uses `vacuum_cost_limit` (default 200) |
| `autovacuum_vacuum_cost_delay` 2 ms | Sleeps 2 ms when the cost limit is reached, to reduce load on other work |
| `autovacuum_freeze_max_age` 200M | Past this age, an anti-wraparound VACUUM is forced |
| `maintenance_work_mem` 64 MB | Memory used by VACUUM |

> **Autovacuum VACUUM threshold**
> ```
> threshold = autovacuum_vacuum_threshold + autovacuum_vacuum_scale_factor × reltuples
>           = 50 + 0.2 × 2,000,000 = 400,050
> ```
> - `reltuples` is the row-count estimate stored in `pg_class`.
> - Every minute, autovacuum vacuums tables where `n_dead_tup > threshold`.
> - Because the formula is mostly a ratio, large tables are vacuumed late. A 200M-row table waits for 40M dead tuples.

To observe bloat, turn off autovacuum **for this table only**. (The 1M dead tuples created in step 3 would exceed the threshold and be cleaned within a minute.)

```sql
ALTER TABLE orders SET (autovacuum_enabled = false);
SELECT relname, reloptions FROM pg_class WHERE relname = 'orders';
```

```
 relname |         reloptions
---------+----------------------------
 orders  | {autovacuum_enabled=false}
```

---

## 1. MVCC Basics: xmin, xmax, ctid

| Hidden column | Meaning |
|---|---|
| `xmin` | Transaction ID that **created** this row version |
| `xmax` | Transaction ID that **deleted or updated** this row version (0 if none) |
| `ctid` | Physical location `(block number, slot number in block)` |

**[A]**

```sql
SELECT xmin, xmax, ctid, order_id, amount
FROM orders WHERE order_id = 1;
```

```
  xmin  | xmax |   ctid    | order_id | amount
--------+------+-----------+----------+--------
 130032 |    0 | (9826,93) |        1 | 686.20
```

- It is not `(0,1)` because an earlier scenario already updated this row. The live version was created by transaction 130032 at that time.

```sql
BEGIN;
SELECT pg_current_xact_id();
UPDATE orders SET amount = amount + 1 WHERE order_id = 1;
SELECT xmin, xmax, ctid, amount FROM orders WHERE order_id = 1;
```

```
 pg_current_xact_id
--------------------
             130738

UPDATE 1

  xmin  | xmax |    ctid     | amount
--------+------+-------------+--------
 130738 |    0 | (15729,125) | 687.20
```

**[B]** (before commit)

```sql
SELECT xmin, xmax, ctid, amount FROM orders WHERE order_id = 1;
```

```
  xmin  |  xmax  |   ctid    | amount
--------+--------+-----------+--------
 130032 | 130738 | (9826,93) | 686.20
```

| | Version seen by [A] | Version seen by [B] |
|---|---|---|
| `xmin` | 130738 | 130032 |
| `xmax` | 0 | **130738** |
| `ctid` | (15729,125) | (9826,93) |
| `amount` | 687.20 | 686.20 |

- The same row exists **physically as two versions**, and each session reads the version visible in its own snapshot.
- [B] cannot see the new version from uncommitted 130738 and reads the old version without waiting for a lock. That is why reads and writes don't block each other.
- The new version went to block 15729 (the last page), not 9826. Block 9826 had no free space, so the update was **not HOT**, and both indexes got a new entry.

**[A]** Roll back

```sql
ROLLBACK;
SELECT xmin, xmax, ctid, amount FROM orders WHERE order_id = 1;
```

```
  xmin  |  xmax  |   ctid    | amount
--------+--------+-----------+--------
 130032 | 130738 | (9826,93) | 686.20
```

- After rollback, the old version's `xmax` **still shows 130738.**
- Rollback does not undo the row. It only records "130738 = aborted" in the transaction status log (`pg_xact`). A reader that finds the abort in `pg_xact` ignores `xmax` and sets the `HEAP_XMAX_INVALID` hint bit in the row header. That is why rollback finishes instantly regardless of row count.
- The new version `(15729,125)` remains as a dead tuple that nobody can see. **Even an uncommitted UPDATE leaves bloat.**
- The `lab=*>` prompt means you are inside a transaction.

---

## 2. Looking Inside a Page with pageinspect

`pageinspect` functions are superuser-only, so this step runs in **[ADMIN]**.

```sql
CREATE EXTENSION IF NOT EXISTS pageinspect;

CREATE TABLE mvcc_demo (id int, val text) WITH (autovacuum_enabled = false);
INSERT INTO mvcc_demo VALUES (1, 'a'), (2, 'b'), (3, 'c');

\set page 'SELECT h.lp, h.lp_flags, h.t_xmin, h.t_xmax, h.t_ctid, f.raw_flags FROM heap_page_items(get_raw_page(''mvcc_demo'', 0)) h LEFT JOIN LATERAL heap_tuple_infomask_flags(h.t_infomask, h.t_infomask2) f ON true;'

:page
```

```
 lp | lp_flags | t_xmin | t_xmax | t_ctid |              raw_flags
----+----------+--------+--------+--------+--------------------------------------
  1 |        1 | 130774 |      0 | (0,1)  | {HEAP_HASVARWIDTH,HEAP_XMAX_INVALID}
  2 |        1 | 130774 |      0 | (0,2)  | {HEAP_HASVARWIDTH,HEAP_XMAX_INVALID}
  3 |        1 | 130774 |      0 | (0,3)  | {HEAP_HASVARWIDTH,HEAP_XMAX_INVALID}
```

| `lp_flags` | Meaning |
|---|---|
| 0 | UNUSED: empty slot, reusable |
| 1 | NORMAL: holds row data |
| 2 | REDIRECT: entry to a HOT chain, points to another slot |
| 3 | DEAD: no data, only the slot remains (an index still points to it) |

- All three rows have the same `t_xmin`. They were inserted by one INSERT statement (one transaction).
- `HEAP_HASVARWIDTH`: has a variable-length column such as `text`. `HEAP_XMAX_INVALID`: `xmax` is empty.
- `HEAP_XMIN_COMMITTED` is missing because **no session has read these rows with a normal SELECT** since the commit. `pageinspect` reads without visibility checks and leaves no hint bits. The first SELECT checks `pg_xact` and records the hint bit, which is why a first SELECT can dirty a page.

After one UPDATE and one DELETE:

```sql
UPDATE mvcc_demo SET val = 'b2' WHERE id = 2;
DELETE FROM mvcc_demo WHERE id = 3;
:page
```

```
 lp | lp_flags | t_xmin | t_xmax | t_ctid |                                       raw_flags
----+----------+--------+--------+--------+---------------------------------------------------------------------------------------
  1 |        1 | 130774 |      0 | (0,1)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_INVALID}
  2 |        1 | 130774 | 130796 | (0,4)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_COMMITTED,HEAP_HOT_UPDATED}
  3 |        1 | 130774 | 130797 | (0,3)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_KEYS_UPDATED}
  4 |        1 | 130796 |      0 | (0,4)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_INVALID,HEAP_UPDATED,HEAP_ONLY_TUPLE}
```

| lp | State | What to check |
|---|---|---|
| 1 | id=1 unchanged | |
| 2 | id=2 old version 'b' | `t_xmax=130796`, `t_ctid=(0,4)`, `HEAP_HOT_UPDATED` |
| 3 | id=3 deleted | `t_xmax=130797`, `t_ctid` points to itself, `HEAP_KEYS_UPDATED` |
| 4 | id=2 new version 'b2' | `HEAP_UPDATED`, `HEAP_ONLY_TUPLE` |

- `HEAP_HOT_UPDATED` on lp 2 and `HEAP_ONLY_TUPLE` on lp 4 form a **HOT update** pair. The new version is on the same page, and the old version's `t_ctid` points to it.
- Order of hint bits: UPDATE and DELETE read lp 1–3 to check `WHERE` and set `HEAP_XMIN_COMMITTED`. When DELETE read the page, UPDATE (130796) had already committed, so lp 2 got `HEAP_XMAX_COMMITTED` and lp 4 got `HEAP_XMIN_COMMITTED`. No session read lp 3 after the DELETE committed, so it has no `HEAP_XMAX_COMMITTED`.
- `HEAP_KEYS_UPDATED`: a DELETE counts as changing the key. Used to decide conflicts with `SELECT ... FOR KEY SHARE` (the lock used by foreign key checks). lp 2's UPDATE did not change key columns, so it lacks this bit.
- lp 2 and 3 are dead tuples, but `lp_flags` is still 1 and the data is still there.

### Seeing each lp's actual values and status together

Split the bytes in `t_data` into columns with `tuple_data_split`, and derive the status from header info. It is multi-line, so use a view instead of `\set`.

```sql
CREATE VIEW page_v AS
SELECT h.lp, h.lp_flags, h.t_xmin, h.t_xmax, h.t_ctid,
       CASE h.lp_flags
         WHEN 0 THEN 'UNUSED'
         WHEN 2 THEN 'REDIRECT -> lp ' || h.lp_off
         WHEN 3 THEN 'DEAD'
         ELSE CASE
           WHEN h.t_xmax::text = '0' OR 'HEAP_XMAX_INVALID' = ANY (f.raw_flags) THEN 'LIVE'
           WHEN 'HEAP_XMAX_LOCK_ONLY' = ANY (f.raw_flags) THEN 'LOCKED'
           WHEN h.t_ctid <> format('(0,%s)', h.lp)::tid THEN 'UPDATED -> ' || h.t_ctid
           ELSE 'DELETED'
         END
       END AS status,
       CASE WHEN h.t_xmax::text <> '0' THEN pg_xact_status(h.t_xmax::text::xid8) END AS xmax_status,
       get_byte(x.d[1], 0) + get_byte(x.d[1], 1) * 256 AS id,
       convert_from(substring(x.d[2] FROM 2), 'UTF8') AS val
FROM heap_page_items(get_raw_page('mvcc_demo', 0)) h
LEFT JOIN LATERAL heap_tuple_infomask_flags(h.t_infomask, h.t_infomask2) f ON true
LEFT JOIN LATERAL (SELECT tuple_data_split('mvcc_demo'::regclass, h.t_data,
                          h.t_infomask, h.t_infomask2, h.t_bits) AS d) x ON true;

SELECT * FROM page_v;
```

```
 lp | lp_flags | t_xmin | t_xmax | t_ctid |      status      | xmax_status | id | val
----+----------+--------+--------+--------+------------------+-------------+----+-----
  1 |        1 | 130774 |      0 | (0,1)  | LIVE             |             |  1 | a
  2 |        1 | 130774 | 130796 | (0,4)  | UPDATED -> (0,4) | committed   |  2 | b
  3 |        1 | 130774 | 130797 | (0,3)  | DELETED          | committed   |  3 | c
  4 |        1 | 130796 |      0 | (0,4)  | LIVE             |             |  2 | b2
```

- lp 2 is the version **before** the UPDATE ('b'); the version **after** ('b2') went into lp 4. lp 3 is the original id=3, deleted.
- Decoding bytes: `int4` is 4-byte little-endian (`01 00 00 00` = 1). A short `text` value starts with a 1-byte header `(total length × 2) + 1` (`'a'` → `0x05 61`, `'b2'` → `0x07 62 32`), followed by the characters. The conversion in this view is a lab shortcut that only works for small values.
- `status` is derived from the header only. A rolled-back DELETE can look `DELETED` before hint bits are set, so check `xmax_status` (`committed`/`aborted`/`in progress`) too.
- The `t_xmax::text::xid8` cast is only correct while XIDs have not wrapped (epoch 0).

> **Troubleshooting:** Entering this query into `\set` across multiple lines produced `ERROR: syntax error at or near "%"`. `\set` stripped the single quotes, so `'(0,%s)'` became `(0,%s)`. A typo in the variable name (`paeg`) also ran the old value. Switching to a view fixed it.

### After VACUUM

```sql
VACUUM (VERBOSE) mvcc_demo;
```

```
INFO:  vacuuming "lab.public.mvcc_demo"
INFO:  finished vacuuming "lab.public.mvcc_demo": index scans: 0
pages: 0 removed, 1 remain, 1 scanned (100.00% of total)
tuples: 2 removed, 2 remain, 0 are dead but not yet removable
removable cutoff: 147263, which was 0 XIDs old when operation ended
new relfrozenxid: 130774, which is 1 XIDs ahead of previous value
frozen: 0 pages from table (0.00% of total) had 0 tuples frozen
index scan not needed: 0 pages from table (0.00% of total) had 0 dead item identifiers removed
...
WAL usage: 3 records, 3 full page images, 13610 bytes
INFO:  vacuuming "lab.pg_toast.pg_toast_18193"
...
```

```sql
:page
```

```
 lp | lp_flags | t_xmin | t_xmax | t_ctid |                                       raw_flags
----+----------+--------+--------+--------+---------------------------------------------------------------------------------------
  1 |        1 | 130774 |      0 | (0,1)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_INVALID}
  2 |        2 |        |        |        |
  3 |        0 |        |        |        |
  4 |        1 | 130796 |      0 | (0,4)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_INVALID,HEAP_UPDATED,HEAP_ONLY_TUPLE}
```

| lp | Before VACUUM | After VACUUM | Why |
|---|---|---|---|
| 2 | id=2 old version | **REDIRECT (2)** | Entry to the HOT chain. If there were an index, it would point at lp 2, so only the data is removed and the slot stays as a 4-byte signpost to lp 4 |
| 3 | deleted id=3 | **UNUSED (0)** | No index entry points to it, so it is reclaimed at once. With an index, the index entry must be removed first |

Reading VERBOSE:

| Line | Meaning |
|---|---|
| `tuples: 2 removed, 2 remain` | lp 2 ('b') and lp 3 ('c') cleaned |
| `index scans: 0` / `index scan not needed` | No indexes, so the index phase was skipped |
| `pages: 0 removed` | Only completely empty pages at the **end** of the table are truncated |
| `removable cutoff: 147263, 0 XIDs old` | Dead tuples from transactions that ended before this XID can be removed. Nothing is blocking |
| `new relfrozenxid: 130774`, `frozen: 0` | No rows frozen (younger than `vacuum_freeze_min_age` 50M), but the "oldest XID is 130774" record moved forward |
| `pg_toast_18193` | The TOAST table attached to tables with `text` columns is processed too |
| `3 full page images` | The first change to a page after a checkpoint logs the whole page to WAL (table, FSM, VM pages) |

- XID went from 130797 to 147263 overnight, about 16,000. Background jobs in the Supabase container appear to be using write transactions.
- The page (file) size is still 8 KB. VACUUM only makes space **reusable**.

Cleanup:

```sql
DROP VIEW IF EXISTS page_v;   -- the view references the table via 'mvcc_demo'::regclass, so drop it first
DROP TABLE mvcc_demo;
```

---

## 3. Bloating orders

**[ADMIN]**

```sql
CREATE EXTENSION IF NOT EXISTS pgstattuple;
GRANT pg_stat_scan_tables TO postgres;
```

**[A]** Before bloat (right after step 1)

```sql
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+-------
    2000000 |          1 |        38 |            12 |                26 | ... | 123 MB | 58 MB
```

- `n_tup_upd` 37 → 38, `n_tup_newpage_upd` 25 → 26, `n_dead_tup` 0 → 1: traces of the single rolled-back UPDATE from step 1.

```sql
SELECT pg_size_pretty(table_len)            AS table_len,
       tuple_count,
       dead_tuple_count,
       round(dead_tuple_percent::numeric, 1) AS dead_pct,
       pg_size_pretty(free_space)            AS free_space,
       round(free_percent::numeric, 1)       AS free_pct
FROM pgstattuple('orders');

SELECT * FROM pgstatindex('orders_pkey');
```

```
 table_len | tuple_count | dead_tuple_count | dead_pct | free_space | free_pct
-----------+-------------+------------------+----------+------------+----------
 123 MB    |     2000000 |                1 |      0.0 | 407 kB     |      0.3

 version | tree_level | index_size | root_block_no | internal_pages | leaf_pages | empty_pages | deleted_pages | avg_leaf_density | leaf_fragmentation
---------+------------+------------+---------------+----------------+------------+-------------+---------------+------------------+--------------------
       4 |          2 |   44941312 |           412 |             20 |       5465 |           0 |             0 |            90.08 |                  0
```

- `dead_tuple_count` 1: the `n_dead_tup` estimate matches the real value (`pgstattuple` reads the whole table and counts).
- `free_pct` 0.3% is for the **whole table**. Free space across about 15,700 pages adds up to 407 kB, about 26 bytes per page, so practically every page is full.
- DELETE or UPDATE does not raise `free_pct` right away. Old versions remain as dead tuples and raise `dead_pct`; `free_pct` rises only **after they are cleaned up**.
- PK index: `tree_level` 2 (root → internal → leaf, 3 levels), 5,465 leaf pages, `avg_leaf_density` 90% (B-tree default fillfactor 90; an ever-increasing key fills each leaf to exactly 90%), `leaf_fragmentation` 0 (leaves are physically in key order).

Seq Scan block count before bloat:

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*) FROM orders WHERE amount + 0 < 0;
```

```
 Finalize Aggregate  (cost=29924.66..29924.67 rows=1 width=8) (actual time=101.594..103.699 rows=1 loops=1)
   Buffers: shared hit=64 read=15666
   I/O Timings: shared read=21.210
   ->  Gather  ...
         Workers Planned: 2
         Workers Launched: 2
         ->  Partial Aggregate  ...
               ->  Parallel Seq Scan on orders  (cost=0.00..28230.00 rows=277778 width=0) (actual time=92.375..92.375 rows=0 loops=3)
                     Filter: ((amount + '0'::numeric) < '0'::numeric)
                     Rows Removed by Filter: 666667
 Execution Time: 103.755 ms
```

- `amount` is between 0 and 1000, so the result is 0 rows. The point is to measure **blocks read for a full table scan**, not the result. `+ 0` transforms the column so no index can be used, forcing a Seq Scan.
- Total blocks 64 + 15,666 = **15,730** (original 15,729 + block 15729 written in step 1).
- Why mostly `read`: a Seq Scan on a large table cycles through a 256 KB ring buffer instead of using all of shared buffers. The `pgstattuple` call just before used the same strategy, so pages were not left in the cache. Reading 123 MB in 21 ms (about 5.8 GB/s) means it actually came from the OS page cache. Compare **total blocks**, not the hit/read ratio.

**Update half the rows (1M):**

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 2 = 0;

SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+--------
    2000000 |    1000001 |   1000038 |           972 |            999066 | ... | 184 MB | 116 MB
```

```
 table_len | tuple_count | dead_tuple_count | dead_pct | free_pct
-----------+-------------+------------------+----------+----------
 184 MB    |     2000000 |          1000001 |     31.1 |      0.3

 version | tree_level | index_size | root_block_no | internal_pages | leaf_pages | empty_pages | deleted_pages | avg_leaf_density | leaf_fragmentation
---------+------------+------------+---------------+----------------+------------+-------------+---------------+------------------+--------------------
       4 |          2 |   89866240 |           412 |             40 |      10929 |           0 |             0 |            66.39 |                 50
```

```
 Finalize Aggregate  (cost=44374.01..44374.02 rows=1 width=8) (actual time=204.277..208.518 rows=1 loops=1)
   Buffers: shared hit=816 read=22772 dirtied=15259 written=13687
   I/O Timings: shared read=52.614 write=118.151
   ...
 Execution Time: 208.558 ms
```

**Table**

| Item | Before | After | Why |
|---|---|---|---|
| heap | 123 MB | **184 MB** | No free space, so 1M new versions were appended at the end |
| `n_tup_newpage_upd` increase | | 999,040 | Almost all went to other pages |
| `n_tup_hot_upd` increase | | 960 | HOT only as far as the little remaining free space (407 kB) allowed |
| `dead_pct` | 0.0 | **31.1** | About a third of 184 MB is dead tuples |
| `free_pct` | 0.3 | **0.3** | Dead tuple space is not free space until VACUUM |

**Indexes: bloated more than the table**

| Item | Before | After |
|---|---|---|
| Total idx | 58 MB | **116 MB** |
| PK `index_size` | about 43 MB | about 86 MB |
| `leaf_pages` | 5,465 | 10,929 |
| `avg_leaf_density` | 90.08% | **66.39%** |
| `leaf_fragmentation` | 0 | **50** |

- Not HOT, so each new version added a new entry to **every index**.
- New entries for even `order_id`s had to be inserted into the **middle** of 90%-full leaves, so nearly every leaf split in half (page split). Each split left two half-full pages, dropping density to 66%, and new pages are appended at the end of the file but belong in the middle by key order, giving 50% fragmentation.
- `idx_orders_customer_id` also doubled, about 13 MB → 26 MB. `customer_id` did not change, but each row got an extra entry pointing to the new `ctid`.

**Seq Scan: 1.5× blocks, 2× time**

| Item | Before | After |
|---|---|---|
| Total blocks | 15,730 | **23,588** |
| Execution Time | 104 ms | **209 ms** |
| `dirtied` / `written` | none | **15,259 / 13,687** |

- Same result rows, but dead tuples must be read too.
- **The SELECT modified pages and wrote them to disk.** Two causes:
  1. **Hint bits:** the first query after the UPDATE commit sets `HEAP_XMAX_COMMITTED` on old versions and `HEAP_XMIN_COMMITTED` on new versions.
  2. **Page pruning:** when reading a nearly full page that has removable dead tuples, PostgreSQL removes their data on the spot and leaves the slots as DEAD (3). (Confirmed by step 4's `0 removed`.)
- This is also why the dirtied page count (15,259) is close to the original page count (15,730). Dirty pages had to be flushed before the ring buffer could reuse them, adding `write=118 ms`.

---

## 4. VACUUM: Reusing Space

```sql
VACUUM (VERBOSE) orders;
```

```
INFO:  vacuuming "lab.public.orders"
INFO:  launched 1 parallel vacuum worker for index vacuuming (planned: 1)
INFO:  finished vacuuming "lab.public.orders": index scans: 1
pages: 0 removed, 23588 remain, 23588 scanned (100.00% of total)
tuples: 0 removed, 2000000 remain, 0 are dead but not yet removable
removable cutoff: 147757, which was 0 XIDs old when operation ended
frozen: 0 pages from table (0.00% of total) had 0 tuples frozen
index scan needed: 15730 pages from table (66.69% of total) had 999041 dead item identifiers removed
index "orders_pkey": pages: 10970 in total, 0 newly deleted, 0 currently deleted, 0 reusable
index "idx_orders_customer_id": pages: 3891 in total, 0 newly deleted, 0 currently deleted, 0 reusable
I/O timings: read: 190.894 ms, write: 95.946 ms
buffer usage: 48471 hits, 29317 misses, 29077 dirtied
WAL usage: 54125 records, 2 full page images, 10419227 bytes
system usage: CPU: user: 0.42 s, system: 0.28 s, elapsed: 0.83 s
```

**Why `0 removed` but `999041 dead item identifiers removed`**

- The dead tuple **data had already been cleared by page pruning before VACUUM.** Step 3's EXPLAIN Seq Scan read the 15,730 full original pages, pruned them, and left only DEAD (3) slots.
- DEAD slots cannot be reclaimed while indexes point to them. VACUUM's job was "delete index entries → turn DEAD slots into UNUSED".
- 1,000,001 − 960 (HOT old versions, cleaned to REDIRECT, no index entries) = **999,041**. Exact match.

| Line | Meaning |
|---|---|
| `index scan needed: 15730 pages (66.69%)` | DEAD slots are only in the original pages. The 7,858 appended pages hold only live new versions |
| `index scans: 1` | The list of entries to delete fit in `maintenance_work_mem` at once, so each index was scanned once (PG 17 stores this list very compactly) |
| `launched 1 parallel vacuum worker` | The leader and one worker split the 2 indexes |
| `0 newly deleted` | Index entries were deleted but no pages were released. A B-tree page can be deleted only when completely empty |
| `pages: 0 removed` | Live rows at the end of the table, so the file stays the same |

```sql
SELECT pg_stat_force_next_flush();
:stat
SELECT pg_size_pretty(table_len) AS table_len, dead_tuple_count,
       round(dead_tuple_percent::numeric, 1) AS dead_pct,
       round(free_percent::numeric, 1) AS free_pct
FROM pgstattuple('orders');
SELECT * FROM pgstatindex('orders_pkey');
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd |         last_vacuum          | ... | vacuum_count | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+------------------------------+-----+--------------+-----+--------+--------
    2000000 |          0 |   1000038 |           972 |            999066 | 2026-12-13 10:37:03.51359+00 | ... |            2 | ... | 184 MB | 116 MB

 table_len | dead_tuple_count | dead_pct | free_pct
-----------+------------------+----------+----------
 184 MB    |                0 |      0.0 |     31.4

 ... | index_size | ... | leaf_pages | ... | avg_leaf_density | leaf_fragmentation
-----+------------+-----+------------+-----+------------------+--------------------
 ... |   89866240 | ... |      10929 | ... |            45.19 |                 50
```

- `dead_pct` 31.1% moved almost exactly into `free_pct` 31.4%. The file size is the same; the space changed from "dead rows" to "reusable free space". VACUUM records it in the FSM so the next INSERT/UPDATE reuses it.
- PK index density 66.39% → 45.19%: of the 3M entries before VACUUM, the 1M pointing to old versions (**one third**) were removed, so 66.39 × 2/3 ≈ 44%. Same 2M entries as at the start, but twice the size: **index bloat**. Shrinking it needs `VACUUM FULL` or `REINDEX`.

**Update the other half (confirm reuse):**

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 2 = 1;
SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+--------
    2000000 |    1000000 |   2000038 |        616718 |           1383320 | ... | 184 MB | 116 MB
```

| Item | Increase |
|---|---|
| heap / idx | **0 / 0** |
| `n_tup_hot_upd` | 615,746 (about 62%) |
| `n_tup_newpage_upd` | 384,254 (about 38%) |

- The first UPDATE grew the table by 61 MB and the indexes by 58 MB; the same-sized UPDATE this time **grew nothing.** **If VACUUM runs in time, the table stops growing.**
- The 384K new index entries from non-HOT updates went into leaves left 45% full, so there were no splits.
- Why 62% HOT instead of about 100% (likely cause): the space VACUUM freed in each original page (about 63 old even versions) is **almost exactly** the space needed this time (about 63 new odd versions), so the last one or two overflow. An overflowing version goes to space the FSM finds, usually in a **later original page**, which then overflows even more when its turn comes. The overflow cascades. Total free space was enough, so the table did not grow, but there was no slack per page.

```sql
VACUUM orders;   -- clean up for the next step
```

---

## 5. A Long-Open Transaction Blocking VACUUM

**[B]** Open a transaction holding a snapshot.

```sql
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM orders WHERE order_id < 10;
-- leave it without COMMIT
```

> `READ COMMITTED` releases its snapshot when each statement ends, so we use `REPEATABLE READ`. In production the usual culprit is an `idle in transaction` session that an application left open.

**[A]**

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 10 = 0;
VACUUM (VERBOSE) orders;
```

```
UPDATE 200000
INFO:  vacuuming "lab.public.orders"
INFO:  launched 1 parallel vacuum worker for index cleanup (planned: 1)
INFO:  finished vacuuming "lab.public.orders": index scans: 0
pages: 0 removed, 23592 remain, 11957 scanned (50.68% of total)
tuples: 0 removed, 2282352 remain, 200000 are dead but not yet removable
removable cutoff: 147843, which was 3 XIDs old when operation ended
frozen: 0 pages from table (0.00% of total) had 0 tuples frozen
index scan not needed: 0 pages from table (0.00% of total) had 0 dead item identifiers removed
...
```

| Line | Meaning |
|---|---|
| `0 removed`, `200000 are dead but not yet removable` | None of the 200K new dead tuples could be removed |
| `removable cutoff: 147843, 3 XIDs old` | The cutoff is pinned to [B]'s snapshot. It grows the longer [B] stays open |
| `index scans: 0`, `parallel vacuum worker for index cleanup` | Nothing to delete, only index statistics updated |
| `11957 scanned (50.68%)` | Pages unchanged since the last VACUUM were skipped using the visibility map |
| `2282352 remain` | 2M live + 200K unremovable + an estimate for skipped pages. Not an exact number |
| `23592 remain` | Up only 4 pages from 23,588. Most of the 200K rows went into existing free space |

**Finding the culprit:**

```sql
SELECT pid, usename, state,
       backend_xid, backend_xmin, age(backend_xmin) AS xmin_age,
       now() - xact_start AS xact_duration,
       left(query, 50) AS last_query
FROM pg_stat_activity
WHERE backend_xmin IS NOT NULL
ORDER BY age(backend_xmin) DESC;
```

```
  pid  | usename  |        state        | backend_xid | backend_xmin | xmin_age |  xact_duration  |                    last_query
-------+----------+---------------------+-------------+--------------+----------+-----------------+--------------------------------------------------
 39347 | postgres | idle in transaction |             |       147843 |       12 | 00:00:53.099838 | SELECT count(*) FROM orders WHERE order_id < 10;
 37769 | postgres | active              |             |       147855 |        0 | 00:00:00        | SELECT pid, usename, state, ...
```

- pid 39347 is [B]. Its `backend_xmin` 147843 equals VACUUM's `removable cutoff`.
- `backend_xid` is empty. **A read-only session can block VACUUM with its snapshot alone.**
- `xmin_age` went from 3 to 12 in a minute. Background jobs are consuming XIDs.
- `last_query` is the **last executed** query, not one running now.
- pid 37769 is [A] itself, running this query.

Other things that hold xmin back:

```sql
SELECT slot_name, xmin, catalog_xmin FROM pg_replication_slots;
SELECT gid, prepared, owner FROM pg_prepared_xacts;
```

```
 slot_name | xmin | catalog_xmin
-----------+------+--------------
(0 rows)

 gid | prepared | owner
-----+----------+-------
(0 rows)
```

| Check | When it is the cause |
|---|---|
| `pg_stat_activity` | Long-open transaction (`idle in transaction`) |
| `pg_replication_slots` | A slot whose consumer stopped. Not released by killing sessions; the slot must be dropped (scenario 6) |
| `pg_prepared_xacts` | Unfinished 2PC transactions. Survive restarts and don't appear in the session list |
| (standby) | Old queries on a standby with `hot_standby_feedback = on` |

**Fix:**

```sql
SELECT pg_terminate_backend(39347);
```

```
 pg_terminate_backend
----------------------
 t
```

- Same role, so no superuser needed. Other roles need superuser or the `pg_signal_backend` role.
- `pg_cancel_backend` cancels only the **running query**. An `idle in transaction` session has nothing to cancel, so use `pg_terminate_backend` to end the session. Its transaction is rolled back.

[B] screen:

```
lab=*> commit;
FATAL:  terminating connection due to administrator command
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
The connection to the server was lost. Attempting reset: Succeeded.
```

- The client learns the connection is gone **only when it sends the next request.** The server did not crash.
- `COMMIT` did not run; the transaction was already rolled back. psql automatically reconnected with a new session (new pid). Connection pools likewise error the next time a dead connection is used.

**[A]** VACUUM again

```sql
VACUUM (VERBOSE) orders;
```

```
INFO:  finished vacuuming "lab.public.orders": index scans: 1
pages: 0 removed, 23592 remain, 11957 scanned (50.68% of total)
tuples: 200000 removed, 2287116 remain, 0 are dead but not yet removable
removable cutoff: 147875, which was 0 XIDs old when operation ended
index scan needed: 7858 pages from table (33.31% of total) had 199320 dead item identifiers removed
index "orders_pkey": pages: 10970 in total, 0 newly deleted, 0 currently deleted, 0 reusable
index "idx_orders_customer_id": pages: 3891 in total, 0 newly deleted, 0 currently deleted, 0 reusable
...
system usage: CPU: user: 0.18 s, system: 0.15 s, elapsed: 0.39 s
```

- This time `200000 removed`: no Seq Scan ran after the UPDATE, so page pruning had not cleaned up first and VACUUM removed the data itself. Confirms that step 4's `0 removed` was due to the Seq Scan.
- 200,000 − 199,320 = **680**: HOT old versions (cleaned to REDIRECT, not part of index cleanup). This UPDATE was 99.7% non-HOT.
- **7,858** pages with dead tuples = the pages appended in step 3. `% 10 = 0` rows are all even, and the latest even versions lived in those full end pages, so HOT was impossible.

> **Prevention:** `idle_in_transaction_session_timeout` makes the server end sessions that sit idle inside a transaction. Example: `ALTER DATABASE lab SET idle_in_transaction_session_timeout = '5min';` (skipped in this lab)

---

## 6. Autovacuum Threshold and Per-Table Tuning

```sql
SELECT s.relname,
       s.n_dead_tup,
       c.reltuples::bigint,
       current_setting('autovacuum_vacuum_threshold')::int
         + current_setting('autovacuum_vacuum_scale_factor')::float * c.reltuples
         AS vacuum_threshold,
       c.reloptions,
       s.last_autovacuum
FROM pg_stat_user_tables s
JOIN pg_class c ON c.oid = s.relid
WHERE s.relname = 'orders';
```

```
 relname | n_dead_tup | reltuples | vacuum_threshold |         reloptions         |        last_autovacuum
---------+------------+-----------+------------------+----------------------------+-------------------------------
 orders  |          0 |   2287116 |         457473.2 | {autovacuum_enabled=false} | 2026-12-12 10:03:33.758299+00
```

- The threshold is **457,473**, not 400,050, because `reltuples` is 2,287,116, larger than the real 2M.
- The last VACUUM read only 50.68% of pages and skipped the rest via the visibility map. The pages it read were dense with new versions, and extrapolating from that density inflated the estimate. The next ANALYZE or full-table VACUUM corrects it.

Turn autovacuum back on for this table only, and lower the scale factor to 1%.

```sql
ALTER TABLE orders SET (autovacuum_enabled = true,
                        autovacuum_vacuum_scale_factor = 0.01);
```

New threshold = 50 + 0.01 × 2,287,116 ≈ **22,921** (calculate it yourself; the query above only uses global settings).

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 40 = 0;
SELECT pg_stat_force_next_flush();
:stat
```

**[B]** Watch progress (it may finish too fast to see):

```sql
SELECT pid, relid::regclass, phase, heap_blks_total, heap_blks_scanned, heap_blks_vacuumed,
       index_vacuum_count, dead_tuple_bytes
FROM pg_stat_progress_vacuum
\watch 2
```

About a minute later, **[A]**:

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd |          last_vacuum          |        last_autovacuum        | vacuum_count | autovacuum_count |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-------------------------------+-------------------------------+--------------+------------------+--------+--------
    2121985 |          0 |   2250038 |        617763 |           1632275 | 2026-12-13 10:46:46.166034+00 | 2026-12-14 01:20:34.872383+00 |            5 |                4 | 184 MB | 116 MB
```

- `last_autovacuum` 01:20:34 UTC = 12:20:34 Sydney, `autovacuum_count` 3 → 4. It ran within a minute of the UPDATE.
- `vacuum_count` 5: 2 manual VACUUMs in step 4 and 3 in step 5.
- heap/idx unchanged: new versions went into space freed by step 5's VACUUM.
- Increase: upd 50,000 = hot 365 + newpage 49,635. `% 40 = 0` rows are even too, so for the same reason as step 5 there was almost no HOT.
- **With the default (threshold about 450K)**, 50K dead tuples would not have triggered autovacuum.

> **Ops tips**
> - For large, write-heavy tables, lowering `autovacuum_vacuum_scale_factor` to 0.01–0.05 is common.
> - If autovacuum is too slow, raise `autovacuum_vacuum_cost_limit`.
> - From PG 17, VACUUM stores dead tuple IDs in a new structure that uses much less memory, and the 1 GB cap on `maintenance_work_mem` for this purpose is gone.

---

## 7. VACUUM FULL: Reclaiming Space and Locks

```sql
SELECT pg_relation_filenode('orders') AS filenode,
       pg_relation_filepath('orders') AS filepath;
```

```
 filenode |     filepath
----------+------------------
    18103 | base/18055/18103
```

- `filepath` is relative to the data directory; `18055` is the OID of the `lab` DB.
- `filenode` currently equals the table OID, 18103, because the file has never been rewritten. The TOAST table name `pg_toast_18103` follows the original table's **OID**.
- In the container, `ls -l /var/lib/postgresql/data/base/18055/18103*` shows the main file, `_fsm` (free space map), and `_vm` (visibility map).

**Reproducing the lock queue:**

```sql
-- [B]
BEGIN;
SELECT count(*) FROM orders WHERE order_id < 10;

-- [A]
VACUUM (FULL, VERBOSE) orders;      -- waits

-- [C]
SELECT * FROM orders WHERE order_id = 1;   -- waits
```

**[ADMIN]**

```sql
SELECT pid, state, wait_event_type, wait_event,
       pg_blocking_pids(pid) AS blocked_by,
       left(query, 40) AS query
FROM pg_stat_activity
WHERE datname = 'lab' AND pid <> pg_backend_pid()
ORDER BY pid;

SELECT pid, mode, granted
FROM pg_locks
WHERE relation = 'orders'::regclass
ORDER BY granted DESC, pid;
```

```
  pid   |        state        | wait_event_type | wait_event | blocked_by |                  query
--------+---------------------+-----------------+------------+------------+------------------------------------------
  34925 | idle                | Client          | ClientRead | {}         | GRANT pg_stat_scan_tables TO postgres;
  37769 | idle                | Client          | ClientRead | {}         | VACUUM (VERBOSE) orders;
  39564 | idle                | Client          | ClientRead | {}         |
 115824 | active              | Lock            | relation   | {115860}   | VACUUM (FULL, VERBOSE) orders;
 115860 | idle in transaction | Client          | ClientRead | {}         | SELECT count(*) FROM orders WHERE order_
 115869 | active              | Lock            | relation   | {115824}   | SELECT * FROM orders WHERE order_id = 1;

  pid   |        mode         | granted
--------+---------------------+---------
 115860 | AccessShareLock     | t
 115824 | AccessExclusiveLock | f
 115869 | AccessShareLock     | f
```

```
[B] 115860  AccessShareLock      held
      ↑ blocked
[A] 115824  AccessExclusiveLock  waiting (blocked_by = [B])
      ↑ blocked
[C] 115869  AccessShareLock      waiting (blocked_by = [A])
```

- The `AccessShareLock` [C] wants does not conflict with [B], yet it waits behind [A] in the queue. PostgreSQL grants locks **in queue order**; letting requests jump the queue could starve a strong lock forever.
- One session holding a transaction open + `VACUUM FULL`/`ALTER TABLE` = **every query on that table stops.** VACUUM FULL has not even started, yet the service is down. (Links to scenario 3.)
- `pg_blocking_pids()` accounts for the queue and reports [A], directly ahead, as the session blocking [C].
- The other idle sessions (34925, 37769, 39564) are from earlier steps and hold no locks.

After **[B]** runs `COMMIT;`, [A] shows:

```
INFO:  vacuuming "public.orders"
INFO:  "public.orders": found 0 removable, 2000000 nonremovable row versions in 23592 pages
DETAIL:  0 dead row versions cannot be removed yet.
CPU: user: 0.44 s, system: 0.41 s, elapsed: 0.94 s.
VACUUM
```

- The output format differs because VACUUM FULL rewrites the table with the same code as `CLUSTER`.
- `0 removable`: step 6's autovacuum had already cleaned up.
- `2000000 nonremovable`: it copies rows one by one, so this is an **exact count**, not an estimate.
- Caution: dead tuples still visible to a long-open transaction cannot be removed and are **copied into the new file as-is.** You hold the lock without reclaiming space, so run the step 5 check first.

```sql
:stat
SELECT pg_relation_filenode('orders') AS filenode;
SELECT pg_size_pretty(table_len) AS table_len, round(free_percent::numeric, 1) AS free_pct
FROM pgstattuple('orders');
```

```
 n_live_tup | n_dead_tup | n_tup_upd | ... |          last_vacuum          | ... | vacuum_count | ... |  heap  |  idx
------------+------------+-----------+-----+-------------------------------+-----+--------------+-----+--------+-------
    2121985 |          0 |   2250038 | ... | 2026-12-13 10:46:46.166034+00 | ... |            5 | ... | 123 MB | 58 MB

 filenode
----------
    18281

 table_len | free_pct
-----------+----------
 123 MB    |      0.3
```

| Item | Before | After |
|---|---|---|
| heap | 184 MB | **123 MB** |
| idx | 116 MB | **58 MB** (indexes rebuilt, bloat gone) |
| `filenode` | 18103 | **18281** (same OID, new data file) |
| `free_pct` | 31.4 | **0.3** (same as the start) |

- VACUUM FULL writes only live rows, tightly packed, into a new file, switches `relfilenode` at commit, then removes the old file. Both files exist during the operation, so you need **extra disk equal to the table size**.
- `last_vacuum`, `vacuum_count`, and `n_live_tup` did not change. VACUUM FULL is not counted as a VACUUM in the stats and does not update the `pg_stat_user_tables` estimates (it does update `pg_class.reltuples`). **Judging VACUUM FULL history from `last_vacuum` alone can be wrong.**

> **Practical alternatives**
> - Run it after `SET lock_timeout = '3s';` so it gives up if blocked too long, releasing the queries queued behind it.
> - If the service cannot stop, use the `pg_repack` extension (available in Supabase).
> - If only indexes are bloated, `REINDEX INDEX CONCURRENTLY <index_name>;`

---

## 8. fillfactor and HOT Updates

### What is a HOT update

A **HOT (Heap-Only Tuple) update** writes the new row version **only to the table (heap)** and **adds no new entries to indexes.** The new version exists only in the heap with no index entry, hence "Heap-Only Tuple".

| | Normal (non-HOT) UPDATE | HOT UPDATE |
|---|---|---|
| New version location | Any page with free space | **Same page** as the old version |
| Indexes | New `ctid` entry added to **every index** | Unchanged (entries pointing to the old version keep being used) |
| How the new version is found | Index entry points to it directly | Index → old version → follow `t_ctid` to the new version (HOT chain) |
| Stats counter | `n_tup_newpage_upd`, etc. | `n_tup_hot_upd` |

**Conditions for HOT (both required)**

1. **No column referenced by any index changes value.** This covers key columns, `INCLUDE` columns, columns used in expression indexes, and columns in partial index predicates. (From PG 16, columns in summarizing indexes like BRIN do not block HOT.)
2. **The same page** has room for the new version.

- Condition 1 is judged by the **actual value**, not the SQL text. `SET customer_id = customer_id` writes the same value and can still be HOT.
- Condition 1 alone is not enough. `amount` in this lab is in no index, yet in 8-1 (ff100) only 0.3% were HOT because the pages had no room.

**Where free space on the same page comes from (four cases)**

| # | Case | Free space | HOT possible | Seen in the lab |
|---|---|---|---|---|
| 1 | Reserved by fillfactor | A fixed share of each page left empty from the start | Yes | 8-2: scattered rows, 99.99% HOT |
| 2 | Freed by VACUUM | Dead tuples removed and registered in the FSM | Yes | Step 4: odd-row UPDATE after VACUUM, about 62% HOT |
| 3 | Freed by page pruning | Cleaned on the spot when reading a full page | Yes | Step 4: Seq Scan cleaned first, so VACUUM showed `0 removed` |
| 4 | Dead tuples not yet cleaned | Deleted rows still occupying space | **No** | Step 3: `dead_pct` 31% but `free_pct` 0.3% |

Case 4 happens when VACUUM or page pruning has not run yet, or when a long-open transaction can still see those dead tuples so they cannot be cleaned (step 5).

> **Summary:** Deleted rows become free space **only after they are cleaned up**, and HOT requires that space, or space reserved by fillfactor, on the same page.

**What it looks like inside a page** (step 2)

```
Right after UPDATE                After VACUUM or page pruning
lp 2: old version ──┐              lp 2: REDIRECT → lp 4   (chain entry the index points to)
  HEAP_HOT_UPDATED  │
lp 4: new version ◀─┘              lp 4: new version
  HEAP_ONLY_TUPLE
```

**Benefits of HOT**

- **No index bloat.** No index entries are added, so no page splits. (Compare step 3, where non-HOT updates doubled the indexes.)
- **Faster UPDATEs and less WAL.**
- **Space is reclaimed even without VACUUM.** HOT versions are cleaned by page pruning alone and their space is reused immediately. Non-HOT versions need VACUUM because index entries must be removed.

**How to raise the HOT ratio**

- Avoid indexing frequently changing columns (status, counters, modified timestamps) unless necessary.
- Lower `fillfactor` to leave room in each page.
- Make sure VACUUM runs in time to keep freeing dead tuple space within pages.
- Monitoring: tables with a low `n_tup_hot_upd / n_tup_upd` ratio are tuning candidates.

### 8-1. fillfactor 100 (right after VACUUM FULL, full pages)

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 20 = 0;
SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+-------
    2121985 |     100000 |   2350038 |        618034 |           1732004 | ... | 129 MB | 58 MB
```

| Item | Increase |
|---|---|
| hot / newpage | **271 (0.3%) / 99,729** |
| heap | 123 → **129 MB** |
| idx | 58 → **58 MB** |

- Why the indexes did not grow: VACUUM FULL rebuilt them with the B-tree default fillfactor 90, leaving 10% free in each leaf. About 18 of the ~360 entries per leaf (1 in 20) were added, fitting in the reserved space (room for about 50 entries). In step 3 (1 in 2, about 180 per leaf) this slack was exceeded and every leaf split. **The indexes were already protected from bloat by their fillfactor.**

> **Mistake during the run:** At first the `:stat` from before the UPDATE was pasted, so the counters had not changed. A successful run prints `UPDATE 100000`. `pg_stat_force_next_flush()` flushes only **the calling session's** stats, so run it in the same session as the UPDATE.

### 8-2. fillfactor 90

```sql
ALTER TABLE orders SET (fillfactor = 90);
VACUUM FULL orders;
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |        last_autovacuum        | ... | autovacuum_count |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+-------------------------------+-----+------------------+--------+-------
    2000000 |          0 |   2350038 |        618034 |           1732004 | ... | 2026-12-14 01:27:35.843763+00 | ... |                5 | 137 MB | 58 MB
```

- heap 137 MB ≈ 123 MB ÷ 0.9. Each page has 10% left empty.
- Autovacuum ran in between (12:27:35 Sydney). The lowered scale factor from step 6 was still set, so the 100K dead tuples from 8-1 (over the ~20K threshold) were cleaned within a minute. It read the whole table, correcting `n_live_tup` to 2M.

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 20 = 0;
SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+-------
    2000000 |     100000 |   2450038 |        629547 |           1820491 | ... | 143 MB | 58 MB
```

- Unlike the expected ~100% HOT: **hot 11,513 (11.5%) / newpage 88,487**, heap +6 MB.

### 8-3. Cause: the target rows were clustered together

```sql
SELECT count(*)                                   AS rows,
       count(DISTINCT (ctid::text::point)[0]::int) AS pages,
       min((ctid::text::point)[0]::int)            AS first_blk,
       max((ctid::text::point)[0]::int)            AS last_blk
FROM orders WHERE order_id % 20 = 0;
```

```
  rows  | pages | first_blk | last_blk
--------+-------+-----------+----------
 100000 |  1916 |         5 |    18263
```

- If spread evenly, there would be 5–6 per page across almost all ~18,300 pages. Instead they sit in about 10% of the pages.
- How it happened:
  1. In 8-1, the new versions of all 100K `% 20 = 0` rows went to new pages at the end. Those pages held **only `% 20 = 0` rows**.
  2. VACUUM FULL copies rows in **the old file's physical order**, not `order_id` order, so the last ~7 MB of the new file was filled with only those rows.
  3. 8-2's UPDATE tried to update **every** row on those pages, but the reserved 10% (about 800 bytes) fits only about 12 of ~114 rows. 12 ÷ 114 ≈ 10.5% ≈ the observed 11.5%.
- The 1,916 pages: about 880 pages that held only `% 20 = 0` rows right after VACUUM FULL (the 11,513 HOT versions stayed here) + about 780 end pages filled by the 88,487 versions that moved (new pages also respect fillfactor 90) + a few scattered into earlier pages found via the FSM (`first_blk` 5).

**Compare again with evenly scattered rows:**

Odd rows have not moved since step 3, so they are spread evenly over the front pages.

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 40 = 1;
SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |        last_autovacuum        | ... | autovacuum_count |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+-------------------------------+-----+------------------+--------+-------
    2000000 |      50000 |   2500038 |        679544 |           1820494 | ... | 2026-12-14 01:29:36.909076+00 | ... |                6 | 143 MB | 58 MB
```

- **hot 49,997 (99.99%) / newpage 3**, no change in heap or idx.
- Autovacuum (12:29:36 Sydney) cleaned the previous 100K dead tuples before this UPDATE.

| Case | HOT ratio | heap growth |
|---|---|---|
| ff100, `% 20 = 0` | 0.3% | +6 MB |
| ff90, `% 20 = 0` (clustered rows) | 11.5% | +6 MB |
| ff90, `% 40 = 1` (scattered rows) | **99.99%** | **0** |

> - fillfactor works best when updates are **scattered** a few per page.
> - Repeatedly updating the same set of rows gathers them at the end of the table and weakens the effect. Lower fillfactor further (70–80) or keep freeing space with VACUUM.
> - **Trade-off:** a lower fillfactor makes the table bigger from the start and raises Seq Scan cost. Use 70–90 for tables whose rows are updated often, 100 for insert-mostly tables.

---

## 9. XID Age and FREEZE

```sql
SELECT relname, age(relfrozenxid) AS xid_age,
       current_setting('autovacuum_freeze_max_age') AS freeze_max_age
FROM pg_class WHERE relname = 'orders';

SELECT datname, age(datfrozenxid) AS xid_age
FROM pg_database ORDER BY 2 DESC;
```

```
 relname | xid_age | freeze_max_age
---------+---------+----------------
 orders  |     117 | 200000000

   datname   | xid_age
-------------+---------
 template1   |  157855
 template0   |  157855
 postgres    |  157855
 _supabase   |  157855
 lab         |  157855
 lab_restore |  157855
```

- `orders` 117: VACUUM FULL and the autovacuums after it moved `relfrozenxid` to almost the current XID.
- All DBs at 157,855: `datfrozenxid` is the oldest `relfrozenxid` among all tables in the DB, including system catalogs. No DB has advanced it yet, so it is still the value from cluster creation, effectively **the total XIDs this cluster has used**. About 0.08% of 200M.
- About 10,000 used in one day (147,875 → 157,855), mostly Supabase background jobs. Production DBs can use thousands per second and reach 200M in days, which is why this is monitored.
- `lab_restore` was created in scenario 4. `template0` does not accept connections; autovacuum manages it.

```sql
VACUUM (FREEZE, VERBOSE) orders;
SELECT relname, age(relfrozenxid) FROM pg_class WHERE relname = 'orders';
```

```
INFO:  aggressively vacuuming "lab.public.orders"
INFO:  launched 1 parallel vacuum worker for index cleanup (planned: 1)
INFO:  finished vacuuming "lab.public.orders": index scans: 0
pages: 0 removed, 18264 remain, 11294 scanned (61.84% of total)
tuples: 0 removed, 1984067 remain, 0 are dead but not yet removable
removable cutoff: 158592, which was 0 XIDs old when operation ended
new relfrozenxid: 158592, which is 123 XIDs ahead of previous value
frozen: 11264 pages from table (61.67% of total) had 150000 tuples frozen
index scan bypassed: 2 pages from table (0.01% of total) have 3 dead item identifiers
I/O timings: read: 53.062 ms, write: 24.095 ms
buffer usage: 19356 hits, 3248 misses, 11266 dirtied
WAL usage: 22527 records, 11266 full page images, 78957144 bytes
system usage: CPU: user: 0.11 s, system: 0.19 s, elapsed: 0.39 s
...
 relname | age
---------+-----
 orders  |   0
```

| Line | Meaning |
|---|---|
| `aggressively vacuuming` | FREEZE runs in aggressive mode: pages marked only "all-visible" are read too; only "all-frozen" pages are skipped. Anti-wraparound autovacuum uses this mode |
| `150000 tuples frozen` | 100K + 50K from the 8-2 UPDATEs = 150K. VACUUM FULL freezes rows regardless of age, then autovacuum marked pages all-frozen in the VM, letting this run skip about 38% of pages. Only versions created after VACUUM FULL were frozen now |
| `index scan bypassed: 3 dead item identifiers` | Too few index entries to justify scanning whole indexes, so cleanup was deferred (PG 14+) |
| `11266 full page images, 78957144 bytes` | Freezing 150K rows produced about **79 MB** of WAL. The first change after a checkpoint logs the whole 8 KB page (11,266 × 8 KB ≈ 88 MB) |
| `age = 0` | Every row is frozen or newer than the cutoff |

> An anti-wraparound VACUUM on a large table can produce WAL roughly the size of the table, affecting disk, archiving, and replication lag. It matters that autovacuum freezes a little at a time in normal operation. (Links to scenarios 4 and 6.)

Checking frozen flags (optional, **[ADMIN]**):

```sql
SELECT h.lp, h.t_xmin, f.raw_flags, f.combined_flags
FROM heap_page_items(get_raw_page('orders', 0)) h,
     heap_tuple_infomask_flags(h.t_infomask, h.t_infomask2) f
LIMIT 3;
```

`raw_flags` shows `HEAP_XMIN_COMMITTED` and `HEAP_XMIN_INVALID` together, `combined_flags` shows `HEAP_XMIN_FROZEN`, and `t_xmin` still holds the original XID.

### 9-1. How XID Wraparound Works

**XIDs are circular numbers.** The row header stores `xmin` and `xmax` as 32 bits (4 bytes), so after about 4.2 billion they start over (from 3). 0, 1, and 2 are reserved (invalid, bootstrap, old frozen marker). A number alone cannot tell you order, so **relative to the current XID, the ~2.1 billion behind are the past and the ~2.1 billion ahead are the future.** No row actually holds a future XID; it is an interpretation rule for ordering points on a circle.

**Small-number example:** XIDs are 0–99, 50 behind the current XID are past, 49 ahead are future. The row was created by XID 10.

Current XID = 30 (row visible):

```
          past (50)                     current        future (49)
[ 80 … 99, 0 … 10 … 29 ]  ─  30  ─  [ 31 … 79 ]
              ↑
        row created (10)
```

- The current XID (30) is 20 after the row's creation (10); that is, XID 10 is 20 in the **past** relative to now. A row created by a committed past transaction is visible.

Current XID = 61 (row disappears):

```
     past (50)            current        future (49)
[ 11 … 60 ]  ─  61  ─  [ 62 … 99, 0 … 10 ]
                                       ↑
                                 row created (10)
```

- 50 steps back from 61 reaches 11, so 10 is outside the past window. Counting forward, 62 … 99, 0 … 10 is 49 steps, so it is judged to be in the **future**.

```
current 60:  past [ 10 … 59 ]   → 10 at the far end of the past  → visible
current 61:  past [ 11 … 60 ]   → 10 pushed out into the future  → not visible
```

**At 61 the row itself does not change.**

```
row header (disk)        current XID   comparison       query
t_xmin = 10              60            10 is past       visible
t_xmin = 10 (same)       61            10 is future     not visible
```

**What "disappears" means:** `SELECT`, `UPDATE`, and `DELETE` run a visibility check on each row version they read (is `xmin` in the past and committed; is `xmax` empty or not yet effective). At 61 the row fails this check and is skipped. The data is on disk but treated as a "row that does not exist yet".

| SQL | current 60 | current 61 |
|---|---|---|
| `SELECT * FROM orders WHERE order_id = 1` | 1 row | **0 rows** |
| `SELECT count(*) FROM orders` | 2,000,000 | **1,999,999** |
| `UPDATE orders ... WHERE order_id = 1` | `UPDATE 1` | **`UPDATE 0`** |
| Looking at the page with `pageinspect` | row present | **row present** |

It is the same check that kept [B] from seeing uncommitted 130738's new version in step 1. Wraparound is when this check gives **the wrong answer for an old row.**

**A row does not record which lap its number is from.** So "check it specially because it is from the last lap" is impossible, and the design works the other way around.

```
Rule:   an unfrozen row's xmin must never be more than 2.1 billion behind the current XID
Method: before that, VACUUM freezes it, removing it from numeric comparison
```

| Row state | How it is checked |
|---|---|
| Not frozen | `xmin` compared circularly to the current XID (guaranteed within 2.1 billion, so always correct) |
| Frozen | No numeric comparison; always treated as past |

**FREEZE sets a flag on the row.**

```
before FREEZE:  t_xmin = 10,  flags: HEAP_XMIN_COMMITTED
after FREEZE:   t_xmin = 10,  flags: HEAP_XMIN_COMMITTED + HEAP_XMIN_INVALID
                                     = HEAP_XMIN_FROZEN
```

- The "committed + invalid" combination, which cannot otherwise occur together, is used as the frozen marker.
- The `t_xmin` value is kept for forensics. (Before PG 9.4 it was overwritten with the special value 2.)
- A frozen row **does not know when it was frozen.** Only flag bits change; no time or XID is recorded. At the table level, `relfrozenxid` (all rows older than this XID are frozen) and `last_vacuum`/`last_autovacuum` are the only clues. Creation time is kept per XID only with `track_commit_timestamp` on, and old entries are removed.

**In practice it never reaches 61.** As unfrozen rows approach the limit, PostgreSQL issues warnings, and about 3 million XIDs before the limit it **refuses new write transactions**, choosing to stop writes rather than let rows disappear. Forced FREEZE at `autovacuum_freeze_max_age` (200M) kicks in long before that, so normal operation never gets there.

### 9-2. Why 4 Bytes + FREEZE

- **xid8:** PostgreSQL also has a 64-bit XID internally: **the upper 32 bits are the lap count (epoch), the lower 32 bits are the XID.** `pg_current_xact_id()` returns it; it looked like 130738 because no lap has completed yet. Only 32 bits go into the row header.
- **If widened to 8 bytes:** both `xmin` and `xmax`, so 8 more bytes per row.

| Rows | Added size |
|---|---|
| 1 million | about 7.6 MB |
| 2 million (`orders`) | about 15 MB |
| 1 billion | about 7.5 GB |

  With rows of about 64 bytes like `orders`, that is about 13% more. Index entries do not contain XIDs, so indexes do not grow.

- **Cost of FREEZE:** saving space means VACUUM must eventually read and modify almost every page once, and as in step 9 it generates a lot of WAL. It is **a design that saves space and pays in maintenance I/O.**

**Other designs**

1. **Per-page base value:** store a 64-bit `xid_base` once per page in the page header, and only the 32-bit difference from it in each row (like a building number plus unit numbers).

```
page header:  xid_base = 10,000,000,000   (64-bit, once per page)

row 1:  t_xmin = 5      → real XID = 10,000,000,005
row 2:  t_xmin = 120    → real XID = 10,000,000,120
```

   - Row size stays the same, comparisons are 64-bit so there is no circular ambiguity, and each page grows by only 8 bytes (about 0.1%).
   - Reading a row involves both the header and the row, but rows are always loaded a page at a time and the line pointer array right after the header is read anyway, so it is **one addition with no extra I/O.** The real difficulty is implementation complexity (code handling a row's XID must always know its page) and compatibility with the existing file format.
   - **Rebase:** when an XID to be written (a new version's `xmin`, an old version's `xmax`) falls outside `base … base + ~4.2 billion`, the base must move. Changing only the base would shift every row's real XID (e.g. +100 turns …005 into …105), so the moved amount must be subtracted from each row. Rows older than the new base would go negative and cannot be stored, so they must be frozen or cleaned first. Only **that one page** is rewritten.

```
xid_base +100
row 2: 120 − 100 = 20   → real 10,000,000,120  ✓
row 1:   5 − 100 = −95  → cannot store → FREEZE/clean first
```

   | Rebase trigger | Needed? |
   |---|---|
   | XID to write is out of range | Always |
   | VACUUM doing it ahead of time | Optional, depends on design |
   | Reads only | No |
   | FREEZE itself | No (it is a preparation step for rebase) |

   - FREEZE does not disappear entirely, but the server-wide deadline of "freeze everything within 2.1 billion" goes away. This is the direction of the PostgreSQL community's 64-bit XID patch, and some commercial PostgreSQL derivatives use it. It is not in the official release yet.

2. **Undo-based MVCC:** Oracle and MySQL (InnoDB) keep old versions in a separate undo area and use a larger ID space (InnoDB transaction IDs are 6 bytes), so they need no FREEZE. Instead they pay the cost of undo management.

> **Summary:** In PostgreSQL's design, which keeps the row-header XID at 4 bytes, FREEZE is the mechanism that tells old rows from new ones. Other designs exist, each with its own costs.

---

## 10. Cleanup (Restore the Original State)

```sql
ALTER TABLE orders RESET (autovacuum_enabled, autovacuum_vacuum_scale_factor, fillfactor);
VACUUM FULL orders;
ANALYZE orders;

SELECT relname, reloptions FROM pg_class WHERE relname = 'orders';
:stat
```

- Done when `reloptions` is NULL, heap is about 123 MB, and idx is about 58 MB. `amount` was incremented several times, which does not affect later scenarios.
- Close leftover idle sessions ([B], [C], old [ADMIN], etc.) with `\q`.
- Keep the `pageinspect` and `pgstattuple` extensions and the `pg_stat_scan_tables` grant for later analysis.

> Output not recorded.

---

## Results Log

| Step | heap | idx | n_dead_tup | Other |
|---|---|---|---|---|
| 0. Start | 123 MB | 58 MB | 0 | upd 37 / hot 12 / newpage 25 |
| 3. Before bloat | 123 MB | 58 MB | 1 | Seq Scan 15,730 blocks, 104 ms, dead_pct 0.0, free_pct 0.3 |
| 3. After 50% UPDATE | 184 MB | 116 MB | 1,000,001 | Seq Scan 23,588 blocks, 209 ms, dead_pct 31.1, free_pct 0.3, PK density 66.39 / fragmentation 50 |
| 4. After VACUUM | 184 MB | 116 MB | 0 | free_pct 31.4, PK density 45.19, `0 removed` / 999,041 dead items |
| 4. After other 50% UPDATE | 184 MB | 116 MB | 1,000,000 | hot 615,746 / newpage 384,254 |
| 5. VACUUM with open transaction | 184 MB | 116 MB | | not yet removable 200,000 → 200,000 removed after kill |
| 6. After autovacuum | 184 MB | 116 MB | 0 | 12:20:34 Sydney, autovacuum_count 4 |
| 7. After VACUUM FULL | 123 MB | 58 MB | 0 | filenode 18103 → 18281, free_pct 0.3 |
| 8-1. ff100 UPDATE | 129 MB | 58 MB | 100,000 | hot 271 / newpage 99,729 |
| 8-2. ff90 + VACUUM FULL | 137 MB | 58 MB | 0 | |
| 8-2. ff90 clustered rows | 143 MB | 58 MB | 100,000 | hot 11,513 / newpage 88,487 |
| 8-3. ff90 scattered rows | 143 MB | 58 MB | 50,000 | hot 49,997 / newpage 3 |
| 9. Before/after FREEZE | | | | xid_age 117 → 0, 150K rows frozen, 79 MB WAL |

## Key Takeaways

| Concept | One-line summary |
|---|---|
| MVCC | UPDATE/DELETE leave old versions; each session sees the version matching its snapshot. Rollback does not undo rows |
| Dead tuple | An old version nobody can see. Takes space until cleaned; uncommitted UPDATEs leave them too |
| Hint bits | Set by the first query after commit. A SELECT can dirty pages |
| Page pruning | Cleans dead tuple data on the fly when reading a full page. Slots remain as DEAD |
| VACUUM | Removes index entries and reclaims slots so space is reusable. File size does not shrink |
| Index bloat | Non-HOT UPDATEs cause page splits. Size stays after VACUUM |
| Long-open transaction | Even read-only, its snapshot blocks VACUUM. Check slots and 2PC too |
| Autovacuum | `threshold + scale_factor × reltuples`. Lower scale_factor for large tables |
| VACUUM FULL | Rewrites table and indexes to shrink them. Watch the AccessExclusiveLock queue and extra disk |
| HOT | If no indexed column value changes and the same page has room, update without touching indexes |
| fillfactor | Works best for scattered updates. Repeated updates to the same row set cluster them and weaken the effect |
| FREEZE | A flag that removes old rows from numeric comparison in the 32-bit circular XID space, paid for in WAL and I/O |
