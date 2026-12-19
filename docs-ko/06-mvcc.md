# 6. MVCC

UPDATE와 DELETE가 행을 어떻게 남기는지 페이지 안을 직접 봅니다.

## 한눈에 보기

```text
UPDATE mv SET v = 'b2' WHERE id = 2;

페이지 0:  lp2 (id=2, 'b')   xmax=559475  ──t_ctid──▶  lp4 (id=2, 'b2')  xmin=559475
           옛 버전: 지우지 않고 "559475가 바꿨다"고 표시      새 버전
```

| 숨은 컬럼 | 뜻 |
|---|---|
| `xmin` | 이 버전을 만든 트랜잭션 번호 |
| `xmax` | 이 버전을 지우거나 바꾼 트랜잭션 번호. 0이면 아직 아무도 건드리지 않음 |
| `ctid` | 행의 물리적 위치 (페이지 번호, 페이지 안의 번호) |

| `lp_flags` | 뜻 |
|---|---|
| 0 | unused: 빈 자리 |
| 1 | normal: 튜플이 있음 |
| 2 | redirect: HOT 체인의 다음 위치를 가리킴 |
| 3 | dead: 죽었지만 아직 정리되지 않음 |

## 6-1. 행마다 붙는 숨은 컬럼

**입력**

```bash
source /root/pg-handson/resume.sh
P <<'SQL'
CREATE TABLE mv (id int, v text) WITH (autovacuum_enabled = off);
INSERT INTO mv VALUES (1, 'a'), (2, 'b'), (3, 'c');
SELECT xmin, xmax, ctid, * FROM mv;
SELECT txid_current() AS next_xid;
SQL
```

**출력**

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

**설명**

- 세 행이 같은 INSERT에서 만들어져 `xmin`이 모두 559473입니다.
- `xmax = 0`: 아직 아무도 지우거나 바꾸지 않았습니다.
- `ctid (0,1)`: 0번 페이지의 1번 자리입니다.
- `autovacuum_enabled = off`로 만들어서 실습 중에 autovacuum이 페이지를 정리하지 않게 했습니다.

## 6-2. UPDATE는 새 행을 만든다

**입력**

```bash
P -c "UPDATE mv SET v = 'b2' WHERE id = 2" -c "SELECT xmin, xmax, ctid, * FROM mv"
A -c "SELECT lp, lp_flags, t_xmin, t_xmax, t_ctid, (t_infomask2 & 16384) > 0 AS hot_updated, (t_infomask2 & 32768) > 0 AS heap_only FROM heap_page_items(get_raw_page('mv', 0))"
```

**출력**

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

**설명**

- id=2가 `(0,2)`에서 `(0,4)`로 옮겨 갔습니다. **UPDATE는 행을 고치지 않고 새 버전을 추가합니다.**
- 페이지 안을 보면 옛 버전(lp 2)이 그대로 있고, `t_xmax = 559475`와 `t_ctid = (0,4)`로 새 버전을 가리킵니다.
- 이 테이블에는 인덱스가 없고 같은 페이지에 자리가 있어서 **HOT 업데이트**가 됐습니다(`hot_updated = t`, 새 버전은 `heap_only = t`). HOT 업데이트는 인덱스를 고치지 않습니다.

## 6-3. DELETE와 ROLLBACK의 흔적

**입력**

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

**출력**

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

**설명**

- DELETE한 id=3(lp 3)은 지워지지 않고 `t_xmax = 559476`만 기록됐습니다.
- ROLLBACK한 UPDATE도 흔적을 남겼습니다. lp 5에 새 버전이 생겼고, lp 1의 `xmax`에 롤백된 트랜잭션 번호 559477이 남았습니다.
- **SELECT 결과에서 id=1의 `xmax`가 559477인데도 행이 보입니다.** `xmax`가 있다고 지워진 것이 아니라, 그 트랜잭션이 커밋됐는지를 따로 확인해서 보일지 정합니다. 559477은 롤백됐으므로 옛 버전이 그대로 유효합니다.

## 6-4. 다른 트랜잭션은 옛 버전을 본다

**입력**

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

**출력**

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

**설명**

| 시점 | A(REPEATABLE READ)가 본 id=2 |
|---|---|
| 첫 SELECT | b2 |
| 다른 세션이 b3로 바꾸고 커밋한 뒤 | **b2** |
| A가 COMMIT한 뒤 | b3 |

A는 트랜잭션 안에서 처음 찍은 스냅샷으로 계속 읽어서, 다른 세션이 커밋한 변경이 보이지 않았습니다. 옛 버전이 페이지에 남아 있기 때문에 가능한 일입니다. 반대로 말하면 **이런 트랜잭션이 열려 있는 동안에는 옛 버전을 지울 수 없습니다**(7-5).

## 6-5. VACUUM이 정리한 페이지

**입력**

```bash
A -c "SELECT lp, lp_flags, t_xmin, t_xmax, t_ctid FROM heap_page_items(get_raw_page('mv', 0))"
P -c "VACUUM mv"
A -c "SELECT lp, lp_flags, lp_off, t_xmin, t_xmax, t_ctid FROM heap_page_items(get_raw_page('mv', 0))"
```

**출력**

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

**설명**

| lp | VACUUM 전 | VACUUM 후 |
|---|---|---|
| 1 | id=1 현재 버전 | 그대로 (`xmax`는 롤백된 번호라 무시됨) |
| 2 | id=2 첫 버전 | **redirect**, `lp_off = 6` → lp 6을 가리킴 |
| 3 | 삭제된 id=3 | unused |
| 4 | id=2 두 번째 버전 | unused |
| 5 | 롤백된 버전 | unused |
| 6 | id=2 현재 버전 | 그대로 |

- 죽은 튜플이 정리되고 자리가 비었습니다(`lp_flags = 0`). 다음 INSERT나 UPDATE가 이 자리를 씁니다.
- lp 2는 HOT 체인의 시작점이라 redirect로 남았습니다. 인덱스가 있다면 인덱스가 lp 2를 가리키고 있으므로, 이 표시를 따라 현재 버전(lp 6)으로 갑니다.

## 6-6. fillfactor와 HOT 업데이트

**입력**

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

**출력**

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

**설명**

| 테이블 | 처음 크기 | UPDATE 후 크기 | UPDATE 10,000건 중 HOT |
|---|---|---|---|
| `ff100` (fillfactor 100) | 8,248kB | 9,080kB | 0 |
| `ff70` (fillfactor 70) | 12MB | 12MB | **10,000** |

- **fillfactor**는 INSERT할 때 페이지를 얼마나 채울지 정합니다. 70이면 30%를 비워 둡니다.
- 꽉 찬 `ff100`은 같은 페이지에 새 버전을 넣을 자리가 없어서 모든 UPDATE가 다른 페이지로 갔고(HOT 0건), 테이블이 커졌습니다.
- `ff70`은 처음부터 크지만 남겨 둔 자리에 새 버전이 들어가서 모두 HOT이 됐고 크기도 그대로입니다.
- HOT이 아닌 UPDATE는 인덱스에도 새 항목을 추가합니다. 여기서는 인덱스 페이지의 여유 공간(B-tree 기본 fillfactor 90)에 들어가서 인덱스 크기는 바뀌지 않았습니다.
- 자주 UPDATE하는 테이블은 fillfactor를 낮추고, 바꾸는 컬럼에는 인덱스를 두지 않아야 HOT이 잘 됩니다.

---

[이전](05-ddl-locks.md) | [목차](README.md) | [다음](07-vacuum.md)
