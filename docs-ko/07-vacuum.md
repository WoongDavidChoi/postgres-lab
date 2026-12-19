# 7. VACUUM과 블로트

죽은 튜플이 쌓이는 과정과 VACUUM, autovacuum, VACUUM FULL의 차이를 봅니다.

## 한눈에 보기

| 단계 | 테이블 | 인덱스 | 죽은 튜플 |
|---|---|---|---|
| 시작 | 118MB | 163MB | 0 |
| 100만 행 UPDATE | 177MB | 326MB | 1,000,000 |
| VACUUM | 177MB (빈 공간 31%) | 326MB | 0 |
| 다시 100만 행 UPDATE | 177MB (빈 공간 재사용) | | |
| VACUUM FULL | 118MB | 163MB | 0 |

| 명령 | 죽은 튜플 정리 | 파일 크기 | 락 |
|---|---|---|---|
| `VACUUM` | 예 | 그대로 (끝부분의 빈 페이지만 잘라냄) | 읽기, 쓰기 모두 허용 |
| `VACUUM FULL` | 예 | 줄어듦 (테이블을 새로 씀) | **모두 막음** |

## 7-1. 시작 상태 확인

**입력**

```bash
P <<'SQL'
ALTER TABLE orders SET (autovacuum_enabled = off);
SELECT n_live_tup, n_dead_tup, autovacuum_count, pg_size_pretty(pg_table_size('orders')) AS table_size
FROM pg_stat_user_tables WHERE relname = 'orders';
SELECT tuple_count, dead_tuple_count, round(dead_tuple_percent::numeric, 1) AS dead_pct, round(free_percent::numeric, 1) AS free_pct
FROM pgstattuple('orders');
SQL
```

**출력**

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

**설명**

- 실험 결과가 흔들리지 않도록 이 테이블의 autovacuum을 잠시 껐습니다. 7-7에서 다시 켭니다.
- `pgstattuple`은 테이블 전체를 실제로 읽어서 정확한 값을 냅니다. `pg_stat_user_tables`의 `n_dead_tup`은 추정치라 25처럼 조금 다를 수 있습니다.

## 7-2. 절반을 UPDATE해서 블로트 만들기

**입력**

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

**출력**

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

**설명**

- UPDATE 100만 건에 19초가 걸렸습니다.
- 테이블이 118MB에서 177MB로, **인덱스는 163MB에서 326MB로 두 배가 됐습니다.** 페이지가 꽉 차서(fillfactor 100) HOT이 될 수 없었고, `amount`가 복합 인덱스의 `INCLUDE` 컬럼이라 어차피 HOT 대상도 아니었습니다. 그래서 인덱스 3개 모두에 새 항목이 생겼습니다.
- 죽은 튜플이 1,000,000개, 테이블의 31%입니다.

## 7-3. VACUUM은 공간을 비우지만 크기는 그대로

**입력**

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

**출력**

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

**설명**

| `VACUUM VERBOSE` 줄 | 뜻 |
|---|---|
| `tuples: 1000000 removed` | 죽은 튜플 100만 개를 정리 |
| `0 are dead but not yet removable` | 지우지 못한 것은 없음 (7-5와 비교) |
| `index scans: 1` | 인덱스에서도 죽은 항목을 지우려고 인덱스를 한 번씩 훑음 |
| `frozen: 14292 pages` | 오래된 행을 FREEZE 처리함 (7-9) |
| `launched 2 parallel vacuum workers` | 인덱스 정리를 병렬로 함 |

- 1.1초 만에 끝났고, 테이블 크기는 177MB 그대로입니다. 대신 `free_pct`가 31.3%가 됐습니다. **VACUUM은 공간을 비워서 재사용하게 할 뿐 파일을 줄이지 않습니다.**
- 인덱스도 페이지가 비었을 뿐 크기는 그대로입니다.

## 7-4. 비운 공간은 다시 쓰인다

**입력**

```bash
P -c "UPDATE orders SET amount = amount + 0.01 WHERE order_id % 2 = 1"
P -c "SELECT pg_size_pretty(pg_table_size('orders')) AS table_size" -c "VACUUM orders"
```

**출력**

```text
UPDATE 1000000
 table_size 
------------
 177 MB
(1 row)

VACUUM
```

**설명**

나머지 절반(홀수 `order_id`)을 UPDATE해도 테이블은 177MB 그대로입니다. 새 버전이 7-3에서 비운 공간에 들어갔기 때문입니다.

VACUUM이 제때 돌면 테이블은 어느 크기에서 더 커지지 않습니다. **블로트가 계속 커지는 것은 VACUUM이 못 돌거나, 돌아도 지우지 못하기 때문입니다.** 지우지 못하는 경우를 다음 단계에서 봅니다.

## 7-5. 오래 열린 트랜잭션이 VACUUM을 막는다

**입력**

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

**출력**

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

**설명**

- A는 REPEATABLE READ 트랜잭션을 열고 쉬고 있습니다. 이 사이에 10만 행을 UPDATE하고 VACUUM했습니다.
- `100000 are dead but not yet removable`: A의 스냅샷에서는 옛 버전이 아직 보일 수 있으므로 지우지 못했습니다.
- `pg_stat_activity.backend_xmin`이 원인을 알려 줍니다. A의 `backend_xmin`(559496)이 VACUUM의 `removable cutoff`와 같습니다. 이 번호보다 뒤에 죽은 튜플은 지울 수 없습니다.
- `1778023 remain`이 200만보다 적은 것은 VACUUM이 visibility map으로 건너뛴 페이지의 행을 세지 않았기 때문입니다.
- 실제로는 몇 시간짜리 배치, 끊기지 않은 `idle in transaction` 세션, 오래된 복제 슬롯이 이런 원인이 됩니다.

## 7-6. 원인 세션을 끊고 다시 VACUUM

**입력**

```bash
P -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'A'"
P -c "VACUUM (VERBOSE) orders" 2>&1 | grep -E '^INFO|tuples:|removable cutoff'
```

**출력**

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

**설명**

A를 끊고 다시 VACUUM하자 10만 개가 모두 정리됐습니다(`100000 removed`).

블로트가 줄지 않으면 VACUUM 설정을 바꾸기 전에 `backend_xmin`이 오래된 세션, 복제 슬롯의 `xmin`, 준비된 트랜잭션(`pg_prepared_xacts`)부터 확인하세요.

## 7-7. autovacuum이 도는 기준

**입력**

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

**출력**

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

**설명**

autovacuum은 `autovacuum_naptime`(60초)마다 각 테이블을 확인하고, 죽은 튜플이 아래 값을 넘으면 VACUUM합니다.

```text
기준 = autovacuum_vacuum_threshold + autovacuum_vacuum_scale_factor × reltuples
기본값  = 50 + 0.2  × 1,688,244 = 337,699
0.01일 때 = 50 + 0.01 × 1,688,244 =  16,932
```

- 기본값이면 이 테이블은 죽은 튜플이 약 34만 개 쌓여야 autovacuum이 돕니다. 큰 테이블일수록 기준이 커지므로, 큰 테이블은 테이블 단위로 `scale_factor`를 낮춥니다.
- 3만 행을 UPDATE하자 13초 뒤 autovacuum이 돌았습니다. 언제 도는지는 60초 주기 중 어디쯤에서 기준을 넘었는지에 달려 있습니다.
- `reltuples`가 200만이 아니라 1,688,244인 것은 7-6의 VACUUM이 일부 페이지만 읽고 전체 행 수를 추정했기 때문입니다.

## 7-8. VACUUM FULL은 크기를 줄이지만 테이블을 잠근다

**입력**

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

**출력**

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

**설명**

- VACUUM FULL은 테이블을 새 파일로 다시 쓰므로 177MB → 118MB, 326MB → 163MB로 처음 크기가 됐습니다.
- 실행 중에는 **AccessExclusiveLock**을 쥡니다. 한 건짜리 SELECT도 1초 `lock_timeout`에 걸려 실패했습니다. `ShareLock` 두 줄은 인덱스를 다시 만들면서 잡은 락입니다.
- 3.3초였지만 큰 테이블에서는 수십 분이 걸릴 수 있습니다. 운영 중에는 `pg_repack` 같은 도구나, 블로트가 생기지 않게 autovacuum을 조정하는 방법을 먼저 검토합니다.
- 새로 쓰는 동안 원본과 새 파일이 함께 있어야 하므로 테이블 크기만큼 디스크 여유가 필요합니다.

## 7-9. 트랜잭션 ID 나이와 FREEZE

**입력**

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

**출력**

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

**설명**

- 트랜잭션 번호(XID)는 32비트라 약 21억 개마다 한 바퀴 돕니다. 오래된 행을 그대로 두면 번호가 돌아왔을 때 "미래에 만든 행"처럼 보여 사라질 수 있습니다(XID wraparound).
- 그래서 VACUUM은 충분히 오래된 행을 **FREEZE**합니다. "모두에게 보이는 행"이라고 표시해서 XID 비교에서 빼는 작업입니다.
- `age(relfrozenxid)`는 테이블에서 FREEZE되지 않은 가장 오래된 XID가 몇 트랜잭션 전 것인지를 나타냅니다. `autovacuum_freeze_max_age`(2억)를 넘으면 autovacuum을 꺼 두었어도 강제로 VACUUM이 돕니다.
- `orders`는 방금 VACUUM FULL로 새로 써서 나이가 2입니다. `mv`는 33이었는데, `VACUUM (FREEZE)` 뒤 0이 되고 두 행 모두 `frozen = t`가 됐습니다.
- DB 전체의 나이(558,775)는 2억에 비해 아주 작습니다. 운영에서는 이 값이 계속 커지는지 모니터링합니다.

## 7-10. 정리

**입력**

```bash
P -c "ALTER TABLE orders RESET (autovacuum_enabled, autovacuum_vacuum_scale_factor)" -c "DROP TABLE mv, ff100, ff70" -c '\d+ orders' | grep -E 'Table|Options|^ [a-z_]+ ' | head
```

**출력**

```text
                                                               Table "public.orders"
 order_id    | bigint                   |           | not null | generated always as identity | plain    |             |              | 
 customer_id | integer                  |           | not null |                              | plain    |             |              | 
 status      | text                     |           | not null |                              | extended |             |              | 
 amount      | numeric(10,2)            |           | not null |                              | main     |             |              | 
 created_at  | timestamp with time zone |           | not null |                              | plain    |             |              | 
```

**설명**

`orders`의 autovacuum 설정을 기본값으로 되돌려서 `Options` 줄이 없어졌습니다. 6장에서 만든 테이블은 지웠습니다.

---

[이전](06-mvcc.md) | [목차](README.md) | [다음](08-logical-backup.md)
