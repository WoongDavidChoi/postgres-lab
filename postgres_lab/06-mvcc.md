# 6. MVCC

Look inside a page to see what UPDATE and DELETE leave behind.

## At a glance

```text
UPDATE mv SET v = 'b2' WHERE id = 2;

page 0:  lp2 (id=2, 'b')   xmax=559475  ──t_ctid──▶  lp4 (id=2, 'b2')  xmin=559475
         old version: not erased, marked "changed by 559475"       new version
```

| Hidden column | Meaning |
|---|---|
| `xmin` | Transaction ID that created this version |
| `xmax` | Transaction ID that deleted or replaced this version. 0 if untouched |
| `ctid` | Physical location of the row (page number, item number in the page) |

| `lp_flags` | Meaning |
|---|---|
| 0 | unused: empty slot |
| 1 | normal: holds a tuple |
| 2 | redirect: points to the next item of a HOT chain |
| 3 | dead: dead but not yet cleaned up |

## 6-1. Hidden columns on every row

**Input**

```bash
source resume.sh
P <<'SQL'
CREATE TABLE mv (id int, v text) WITH (autovacuum_enabled = off);
INSERT INTO mv VALUES (1, 'a'), (2, 'b'), (3, 'c');
SELECT xmin, xmax, ctid, * FROM mv;
SELECT txid_current() AS next_xid;
SQL
```

**Output**

```text
Ready: supabase/postgres:17.6.1.136
CREATE TABLE
INSERT 0 3
  xmin  | xmax | ctid  | id | v 
--------+------+-------+----+---
 559473 |    0 | (0,1) |  1 | a
 559473 |    0 | (0,2) |  2 | b
 559473 |    0 | (0,3) |  3 | c
(3 rows)

 next_xid 
----------
   559474
(1 row)
```

**Explanation**

- The three rows were created by the same INSERT, so all have `xmin` 559473.
- `xmax = 0`: nobody has deleted or changed them yet.
- `ctid (0,1)`: page 0, item 1.
- The table is created with `autovacuum_enabled = off` so autovacuum does not clean the page during the experiment.

## 6-2. UPDATE creates a new row

**Input**

```bash
P -c "UPDATE mv SET v = 'b2' WHERE id = 2" -c "SELECT xmin, xmax, ctid, * FROM mv"
A -c "SELECT lp, lp_flags, t_xmin, t_xmax, t_ctid, (t_infomask2 & 16384) > 0 AS hot_updated, (t_infomask2 & 32768) > 0 AS heap_only FROM heap_page_items(get_raw_page('mv', 0))"
```

**Output**

```text
UPDATE 1
  xmin  | xmax | ctid  | id | v  
--------+------+-------+----+----
 559473 |    0 | (0,1) |  1 | a
 559473 |    0 | (0,3) |  3 | c
 559475 |    0 | (0,4) |  2 | b2
(3 rows)

 lp | lp_flags | t_xmin | t_xmax | t_ctid | hot_updated | heap_only 
----+----------+--------+--------+--------+-------------+-----------
  1 |        1 | 559473 |      0 | (0,1)  | f           | f
  2 |        1 | 559473 | 559475 | (0,4)  | t           | f
  3 |        1 | 559473 |      0 | (0,3)  | f           | f
  4 |        1 | 559475 |      0 | (0,4)  | f           | t
(4 rows)
```

**Explanation**

- id=2 moved from `(0,2)` to `(0,4)`. **An UPDATE does not modify the row; it adds a new version.**
- Inside the page the old version (lp 2) is still there, with `t_xmax = 559475` and `t_ctid = (0,4)` pointing to the new version.
- The table has no index and the page had room, so this was a **HOT update** (`hot_updated = t`, new version `heap_only = t`). A HOT update does not touch the indexes.

## 6-3. Traces of DELETE and ROLLBACK

**Input**

```bash
P <<'SQL'
DELETE FROM mv WHERE id = 3;
BEGIN;
UPDATE mv SET v = 'a2' WHERE id = 1;
ROLLBACK;
SELECT xmin, xmax, ctid, * FROM mv;
SQL
A -c "SELECT lp, lp_flags, t_xmin, t_xmax, t_ctid FROM heap_page_items(get_raw_page('mv', 0))"
```

**Output**

```text
DELETE 1
BEGIN
UPDATE 1
ROLLBACK
  xmin  |  xmax  | ctid  | id | v  
--------+--------+-------+----+----
 559473 | 559477 | (0,1) |  1 | a
 559475 |      0 | (0,4) |  2 | b2
(2 rows)

 lp | lp_flags | t_xmin | t_xmax | t_ctid 
----+----------+--------+--------+--------
  1 |        1 | 559473 | 559477 | (0,5)
  2 |        1 | 559473 | 559475 | (0,4)
  3 |        1 | 559473 | 559476 | (0,3)
  4 |        1 | 559475 |      0 | (0,4)
  5 |        1 | 559477 |      0 | (0,5)
(5 rows)
```

**Explanation**

- The deleted id=3 (lp 3) is not erased; only `t_xmax = 559476` is recorded.
- The rolled-back UPDATE left traces too: a new version at lp 5, and the rolled-back transaction ID 559477 in lp 1's `xmax`.
- **In the SELECT result, id=1 has `xmax` 559477 but is still visible.** An `xmax` does not mean deleted; whether that transaction committed is checked separately. 559477 rolled back, so the old version is still valid.

## 6-4. Other transactions see old versions

**Input**

```bash
bg A <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT * FROM mv ORDER BY id;
\! sleep 3
SELECT * FROM mv ORDER BY id;
COMMIT;
SELECT * FROM mv ORDER BY id;
SQL
sleep 1
P -c "UPDATE mv SET v = 'b3' WHERE id = 2"
wait
cat /tmp/pglab_A.log
```

**Output**

```text
UPDATE 1
Timing is on.
BEGIN ISOLATION LEVEL REPEATABLE READ;
BEGIN
Time: 0.184 ms
SELECT * FROM mv ORDER BY id;
 id | v  
----+----
  1 | a
  2 | b2
(2 rows)

Time: 0.802 ms
SELECT * FROM mv ORDER BY id;
 id | v  
----+----
  1 | a
  2 | b2
(2 rows)

Time: 0.473 ms
COMMIT;
COMMIT
Time: 0.273 ms
SELECT * FROM mv ORDER BY id;
 id | v  
----+----
  1 | a
  2 | b3
(2 rows)

Time: 0.245 ms
```

**Explanation**

| When | id=2 as seen by A (REPEATABLE READ) |
|---|---|
| First SELECT | b2 |
| After another session changed it to b3 and committed | **b2** |
| After A committed | b3 |

A kept reading with the snapshot taken at the start of its transaction, so it did not see the change another session committed. This works because the old version is still on the page. Conversely, **old versions cannot be removed while such a transaction is open** (7-5).

## 6-5. The page after VACUUM

**Input**

```bash
A -c "SELECT lp, lp_flags, t_xmin, t_xmax, t_ctid FROM heap_page_items(get_raw_page('mv', 0))"
P -c "VACUUM mv"
A -c "SELECT lp, lp_flags, lp_off, t_xmin, t_xmax, t_ctid FROM heap_page_items(get_raw_page('mv', 0))"
```

**Output**

```text
 lp | lp_flags | t_xmin | t_xmax | t_ctid 
----+----------+--------+--------+--------
  1 |        1 | 559473 | 559477 | (0,5)
  2 |        1 | 559473 | 559475 | (0,4)
  3 |        1 | 559473 | 559476 | (0,3)
  4 |        1 | 559475 | 559478 | (0,6)
  5 |        1 | 559477 |      0 | (0,5)
  6 |        1 | 559478 |      0 | (0,6)
(6 rows)

VACUUM
 lp | lp_flags | lp_off | t_xmin | t_xmax | t_ctid 
----+----------+--------+--------+--------+--------
  1 |        1 |   8160 | 559473 | 559477 | (0,5)
  2 |        2 |      6 |        |        | 
  3 |        0 |      0 |        |        | 
  4 |        0 |      0 |        |        | 
  5 |        0 |      0 |        |        | 
  6 |        1 |   8128 | 559478 |      0 | (0,6)
(6 rows)
```

**Explanation**

| lp | Before VACUUM | After VACUUM |
|---|---|---|
| 1 | Current version of id=1 | Unchanged (`xmax` is a rolled-back ID and ignored) |
| 2 | First version of id=2 | **redirect**, `lp_off = 6` → points to lp 6 |
| 3 | Deleted id=3 | unused |
| 4 | Second version of id=2 | unused |
| 5 | Rolled-back version | unused |
| 6 | Current version of id=2 | Unchanged |

- Dead tuples were removed and their slots freed (`lp_flags = 0`). The next INSERT or UPDATE reuses them.
- lp 2 is the start of the HOT chain, so it stays as a redirect. If there were an index, it would point at lp 2 and follow this redirect to the current version (lp 6).

## 6-6. fillfactor and HOT updates

**Input**

```bash
P <<'SQL'
CREATE TABLE ff100 (id int PRIMARY KEY, v text) WITH (autovacuum_enabled = off);
CREATE TABLE ff70  (id int PRIMARY KEY, v text) WITH (fillfactor = 70, autovacuum_enabled = off);
INSERT INTO ff100 SELECT g, repeat('x', 50) FROM generate_series(1, 100000) g;
INSERT INTO ff70  SELECT g, repeat('x', 50) FROM generate_series(1, 100000) g;
SELECT 'before' AS at, pg_size_pretty(pg_relation_size('ff100')) AS ff100_table, pg_size_pretty(pg_indexes_size('ff100')) AS ff100_index,
       pg_size_pretty(pg_relation_size('ff70')) AS ff70_table, pg_size_pretty(pg_indexes_size('ff70')) AS ff70_index;
UPDATE ff100 SET v = repeat('y', 50) WHERE id % 10 = 0;
UPDATE ff70  SET v = repeat('y', 50) WHERE id % 10 = 0;
SELECT 'after' AS at, pg_size_pretty(pg_relation_size('ff100')) AS ff100_table, pg_size_pretty(pg_indexes_size('ff100')) AS ff100_index,
       pg_size_pretty(pg_relation_size('ff70')) AS ff70_table, pg_size_pretty(pg_indexes_size('ff70')) AS ff70_index;
SQL
P -c "SELECT relname, n_tup_upd, n_tup_hot_upd FROM pg_stat_user_tables WHERE relname IN ('ff100','ff70') ORDER BY 1"
```

**Output**

```text
CREATE TABLE
CREATE TABLE
INSERT 0 100000
INSERT 0 100000
   at   | ff100_table | ff100_index | ff70_table | ff70_index 
--------+-------------+-------------+------------+------------
 before | 8248 kB     | 2208 kB     | 12 MB      | 2208 kB
(1 row)

UPDATE 10000
UPDATE 10000
  at   | ff100_table | ff100_index | ff70_table | ff70_index 
-------+-------------+-------------+------------+------------
 after | 9080 kB     | 2208 kB     | 12 MB      | 2208 kB
(1 row)

 relname | n_tup_upd | n_tup_hot_upd 
---------+-----------+---------------
 ff100   |     10000 |             0
 ff70    |     10000 |         10000
(2 rows)
```

**Explanation**

| Table | Initial size | Size after UPDATE | HOT among 10,000 UPDATEs |
|---|---|---|---|
| `ff100` (fillfactor 100) | 8,248 kB | 9,080 kB | 0 |
| `ff70` (fillfactor 70) | 12 MB | 12 MB | **10,000** |

- **fillfactor** sets how full INSERT packs a page. At 70, 30% is left free.
- The full `ff100` had no room on the same page for new versions, so every UPDATE went to another page (0 HOT) and the table grew.
- `ff70` is larger from the start, but new versions fit into the reserved space, so all were HOT and the size did not change.
- A non-HOT UPDATE also adds new index entries. Here they fit into the free space in index pages (B-tree default fillfactor 90), so index size did not change.
- For tables updated often, lower the fillfactor and keep indexes off the updated columns so updates can be HOT.

---

[Previous](05-ddl-locks.md) | [Index](README.md) | [Next](07-vacuum.md)
