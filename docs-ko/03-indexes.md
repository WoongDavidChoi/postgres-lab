# 3. 인덱스

인덱스를 만들어 전후를 비교하고, 플래너가 인덱스를 쓰지 않는 경우를 확인합니다.

## 한눈에 보기

| 실험 | 결과 |
|---|---|
| `customer_id` 인덱스 추가 | 47ms → 0.6ms, 처리량 34 → 28,967 TPS |
| 조건이 테이블의 60%를 가져올 때 | 플래너가 Seq Scan을 선택. 인덱스를 강제로 쓰면 99.5ms → 140.3ms로 더 느려짐 |
| `date_trunc('day', created_at) = ...` | 인덱스를 못 씀 (127ms). 범위 조건으로 바꾸면 5.4ms |
| `(customer_id, created_at DESC) INCLUDE (amount)` | 정렬 단계가 사라지고, 테이블을 읽지 않는 Index Only Scan이 가능 |

## 3-1. 인덱스 만들기

**입력**

```bash
P <<'SQL'
\timing on
CREATE INDEX idx_orders_customer ON orders (customer_id);
SQL
P -c '\di+ *orders*'
```

**출력**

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

**설명**

- 200만 행 인덱스를 0.6초에 만들었습니다. 일반 `CREATE INDEX`는 만드는 동안 테이블 쓰기를 막습니다(5-4).
- `customer_id` 인덱스(15MB)가 기본 키 인덱스(43MB)보다 훨씬 작습니다. 같은 값이 평균 20번 나오므로, PostgreSQL 13부터 있는 B-tree **중복 제거(deduplication)**가 같은 키를 한 항목으로 묶어 저장하기 때문입니다.

## 3-2. 인덱스를 만든 뒤 실행 계획

**입력**

```bash
P -c "EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id = 4242"
```

**출력**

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

**설명**

- 이제 **Bitmap Index Scan**으로 해당 행의 위치를 모은 뒤 **Bitmap Heap Scan**으로 테이블 페이지를 읽습니다.
- `Heap Blocks: exact=21`: 21행이 모두 다른 페이지에 있었습니다. 2-4에서 본 `correlation`이 0에 가까운 결과입니다.
- 읽은 페이지가 15,059개에서 24개(인덱스 3 + 테이블 21)로 줄고, 실행 시간이 47ms에서 0.6ms가 됐습니다.

## 3-3. 같은 부하로 전후 비교

**입력**

```bash
X pgbench -n -U postgres -d lab -f /tmp/slow.sql -c 4 -T 15 2>&1 | grep -E 'transactions actually|latency average|tps'
```

**출력**

```text
number of transactions actually processed: 434240
latency average = 0.138 ms
tps = 28966.618680 (without initial connection time)
```

**설명**

| | 인덱스 전 (1-4) | 인덱스 후 |
|---|---|---|
| 15초 동안 처리 | 515 | 434,240 |
| 평균 지연 | 116.791ms | 0.138ms |
| 초당 처리량 | 34 | 28,967 |

같은 부하에서 처리량이 약 850배 늘었습니다.

## 3-4. 가져오는 비율에 따라 바뀌는 계획

**입력**

```bash
for n in 100 2000 30000 60000; do
  echo "== customer_id <= $n"
  P -c "EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF) SELECT sum(amount) FROM orders WHERE customer_id <= $n" | grep -E 'Scan|rows=|Execution'
done
```

**출력**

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

**설명**

| 조건 | 가져오는 행 (비율) | 선택된 계획 | 시간 |
|---|---|---|---|
| `<= 100` | 1,942 (0.1%) | Bitmap Heap Scan | 8.4ms |
| `<= 2000` | 40,161 (2%) | Bitmap Heap Scan | 34.1ms |
| `<= 30000` | 600,001 (30%) | Parallel Bitmap Heap Scan | 82.9ms |
| `<= 60000` | 1,199,366 (60%) | **Parallel Seq Scan** | 79.9ms |

가져오는 비율이 커지면 인덱스를 거쳐 여기저기 흩어진 페이지를 읽는 것보다 테이블을 처음부터 끝까지 읽는 편이 싸집니다. 이 테이블에서는 30%와 60% 사이에서 계획이 바뀌었습니다.

## 3-5. 플래너의 판단 검증하기

**입력**

```bash
P <<'SQL'
EXPLAIN (ANALYZE, COSTS OFF) SELECT sum(amount) FROM orders WHERE customer_id <= 60000;
SET enable_seqscan = off;
EXPLAIN (ANALYZE, COSTS OFF) SELECT sum(amount) FROM orders WHERE customer_id <= 60000;
SQL
```

**출력**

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

**설명**

`enable_seqscan = off`는 Seq Scan을 금지하는 것이 아니라 비용을 아주 크게 매겨서 다른 계획을 고르게 합니다. 실험이나 진단용이며 운영 설정으로 쓰면 안 됩니다.

| 계획 | 실행 시간 |
|---|---|
| 플래너가 고른 Parallel Seq Scan | 99.5ms |
| 강제로 고르게 한 Parallel Bitmap Heap Scan | 140.3ms |

**플래너의 판단이 맞았습니다.** "인덱스가 있는데 왜 안 쓰지?"라는 의문이 들면 이렇게 강제로 바꿔서 실제 시간을 비교해 봅니다.

## 3-6. 컬럼을 가공하면 인덱스를 못 쓴다

**입력**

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

**출력**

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

**설명**

| 조건 | 계획 | 시간 |
|---|---|---|
| `date_trunc('day', created_at) = '2026-06-01'` | Parallel Seq Scan | 127.5ms |
| `created_at >= '2026-06-01' AND created_at < '2026-06-02'` | Bitmap Index Scan | 5.4ms |

- 인덱스는 `created_at` 값 자체로 정렬되어 있습니다. 컬럼을 함수로 감싸면 그 정렬을 쓸 수 없어서 모든 행에 함수를 계산해야 합니다. **같은 뜻의 범위 조건으로 바꾸면** 인덱스를 씁니다.
- 첫 계획의 `rows=1776`은 프로세스 하나당 평균이라 3을 곱하면 두 번째 결과(5,329)와 같습니다(반올림 차이).
- 마지막 줄의 오류: 함수 결과로 인덱스(표현식 인덱스)를 만들려면 함수가 `IMMUTABLE`이어야 합니다. `timestamptz`에 대한 `date_trunc`는 세션의 `TimeZone`에 따라 결과가 달라져서 만들 수 없습니다. 필요하면 `date_trunc('day', created_at AT TIME ZONE 'UTC')`처럼 시간대를 고정합니다.

## 3-7. 복합 인덱스로 정렬까지 해결

**입력**

```bash
P <<'SQL'
EXPLAIN (ANALYZE, COSTS OFF) SELECT order_id, created_at, amount FROM orders WHERE customer_id = 4242 ORDER BY created_at DESC LIMIT 5;
CREATE INDEX idx_orders_cust_created ON orders (customer_id, created_at DESC) INCLUDE (amount);
EXPLAIN (ANALYZE, COSTS OFF) SELECT order_id, created_at, amount FROM orders WHERE customer_id = 4242 ORDER BY created_at DESC LIMIT 5;
SQL
```

**출력**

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

**설명**

- 전: 고객의 21행을 모두 찾은 뒤 `Sort`로 최신 5개를 골랐습니다.
- 후: 인덱스가 `(customer_id, created_at DESC)` 순서로 정렬되어 있어서, 해당 고객의 앞쪽 5개만 읽고 끝납니다. **`Sort` 노드가 사라졌고** 0.574ms에서 0.055ms가 됐습니다.
- `INCLUDE (amount)`는 정렬에는 쓰지 않고 값만 함께 저장하는 컬럼입니다. 다음 단계의 Index Only Scan을 위해 넣었습니다.
- 여기서 Index Only Scan이 되지 않은 것은 `order_id`가 인덱스에 없기 때문입니다.

## 3-8. 테이블을 읽지 않는 Index Only Scan

**입력**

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

**출력**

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

**설명**

조회하는 컬럼(`customer_id`, `created_at`, `amount`)이 모두 인덱스에 있으면 테이블을 읽지 않는 **Index Only Scan**이 됩니다. 다만 인덱스에는 그 행이 지금 보이는 행인지 정보가 없으므로 **visibility map**을 확인합니다.

| 시점 | Heap Fetches |
|---|---|
| VACUUM 직후 | 0 |
| 21행을 UPDATE하고 ROLLBACK한 뒤 | 42 |
| 다시 VACUUM한 뒤 | 0 |

- VACUUM은 "이 페이지의 모든 행이 모두에게 보인다"는 표시를 visibility map에 남깁니다. 표시된 페이지는 테이블을 읽지 않습니다.
- UPDATE는 ROLLBACK을 해도 해당 페이지의 표시를 지웁니다. 그래서 테이블을 다시 읽어야 했습니다.
- 42 = 원래 행 21개 + ROLLBACK된 새 버전 21개입니다. 새 버전도 인덱스 항목을 만들었고, 그것이 보이지 않는 행인지 테이블에서 확인해야 했습니다.
- 자주 바뀌는 테이블에서는 Index Only Scan의 효과가 VACUUM 주기에 달려 있습니다.

## 3-9. 쓰이지 않는 인덱스 정리

**입력**

```bash
P <<'SQL'
SELECT indexrelname AS index, idx_scan, pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes WHERE relname = 'orders' ORDER BY indexrelname;
DROP INDEX idx_orders_customer;
SELECT pg_size_pretty(pg_indexes_size('orders')) AS index_size_after;
EXPLAIN (COSTS OFF) SELECT * FROM orders WHERE customer_id = 4242;
SQL
```

**출력**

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

**설명**

- `pg_stat_user_indexes.idx_scan`은 인덱스가 쓰인 횟수입니다. 한 번도 쓰이지 않은 인덱스는 쓰기만 느리게 하므로 지울 후보입니다.
- `idx_orders_customer`는 434,247번 쓰였지만 **필요 없는 인덱스**입니다. 3-7의 복합 인덱스가 `customer_id`로 시작하므로 같은 조회를 대신할 수 있습니다. 지운 뒤에도 계획이 복합 인덱스를 씁니다.
- 판단 기준은 사용 횟수만이 아니라 다른 인덱스와 겹치는지입니다. 이 통계는 서버가 시작된 뒤부터 쌓인 값이라, standby에서만 쓰는 인덱스는 primary에서 0으로 보일 수 있습니다.

---

[이전](02-explain.md) | [목차](README.md) | [다음](04-row-locks.md)
