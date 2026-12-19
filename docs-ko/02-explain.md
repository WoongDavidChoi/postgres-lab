# 2. EXPLAIN 읽기

실행 계획을 읽고, 비용과 예상 행 수가 어디서 나오는지 확인합니다.

## 한눈에 보기

```text
Gather  (cost=1000.00..26477.77 rows=21 width=31)
  │       시작 비용..전체 비용   예상 행  행 크기(바이트)
  └─ Parallel Seq Scan on orders  ← 아래쪽 노드부터 실행됨
        Filter: (customer_id = 4242)
```

| 옵션 | 쿼리를 실제로 실행하는가 | 보여 주는 것 |
|---|---|---|
| `EXPLAIN` | 아니요 | 예상 계획과 비용 |
| `EXPLAIN ANALYZE` | **예** | 실제 시간, 실제 행 수 |
| `EXPLAIN (ANALYZE, BUFFERS)` | **예** | 위에 더해 읽은 페이지 수 |

## 2-1. 예상 실행 계획 보기

**입력**

```bash
P -c "EXPLAIN SELECT * FROM orders WHERE customer_id = 4242"
```

**출력**

```text
                                QUERY PLAN                                
--------------------------------------------------------------------------
 Gather  (cost=1000.00..26477.77 rows=21 width=31)
   Workers Planned: 2
   ->  Parallel Seq Scan on orders  (cost=0.00..25475.67 rows=9 width=31)
         Filter: (customer_id = 4242)
(4 rows)
```

**설명**

- 인덱스가 없어서 테이블 전체를 읽는 **Seq Scan**입니다. 프로세스 3개(리더 1 + 워커 2)가 나눠 읽는 병렬 스캔입니다.
- `rows=9`는 프로세스 하나가 돌려줄 것으로 예상한 행 수이고, `Gather`가 합쳐서 21행이 됩니다.
- `cost`는 시간이 아니라 플래너가 쓰는 상대적인 단위입니다. 기준은 "페이지 하나를 순서대로 읽는 비용 = 1.0"입니다.

## 2-2. 비용 계산 따라가기

**입력**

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

**출력**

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

**설명**

병렬을 끄면 계산이 단순해집니다.

```text
전체 비용 = 페이지 수 × seq_page_cost + 행 수 × (cpu_tuple_cost + cpu_operator_cost)
         = 15,059 × 1.0 + 2,000,000 × (0.01 + 0.0025)
         = 15,059 + 25,000 = 40,059
```

계획의 `40059.00`과 정확히 같습니다. `cpu_operator_cost`는 `customer_id = 4242` 비교를 한 번 하는 비용입니다. 병렬 계획(26,477)이 더 싸게 계산되어 2-1에서 병렬이 선택됐습니다.

## 2-3. 실제로 실행해서 보기

**입력**

```bash
P -c "EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id = 4242"
```

**출력**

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

**설명**

- `actual time=1.300..47.020`: 첫 행이 나오기까지 1.3ms, 끝까지 47ms 걸렸습니다.
- `loops=3`인 노드의 `rows=7`과 `Rows Removed by Filter: 666660`은 **프로세스 하나당 평균**입니다. 3을 곱하면 21행을 찾으려고 약 200만 행을 버렸습니다.
- `Buffers: shared hit=15059`: 테이블 전체 페이지를 모두 메모리(shared buffers)에서 읽었습니다.
- 예상(`rows=21`)과 실제(`rows=21`)가 같아서 통계가 정확한 상태입니다. 둘이 10배 이상 차이 나면 `ANALYZE`부터 의심합니다.

## 2-4. 예상 행 수는 어디서 오나

**입력**

```bash
P <<'SQL'
SELECT attname, n_distinct, null_frac, correlation
FROM pg_stats WHERE tablename = 'orders' AND attname IN ('customer_id','status','created_at') ORDER BY attname;
SELECT c.reltuples / CASE WHEN s.n_distinct < 0 THEN -s.n_distinct * c.reltuples ELSE s.n_distinct END AS rows_per_customer
FROM pg_class c JOIN pg_stats s ON s.tablename = c.relname AND s.attname = 'customer_id' WHERE c.relname = 'orders';
SQL
```

**출력**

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

**설명**

- 플래너는 `ANALYZE`가 표본 30,000행으로 만든 통계를 봅니다. `customer_id`의 서로 다른 값 수를 95,321로 추정했습니다(실제로는 약 100,000).
- 그래서 예상 행 수 = 2,000,000 ÷ 95,321 ≈ 21이 되어 2-1의 `rows=21`과 맞습니다.
- `n_distinct = -1`은 "모든 행이 서로 다르다"는 뜻입니다(음수는 전체 행 수에 대한 비율).
- `correlation`은 값의 순서와 디스크의 행 순서가 얼마나 비슷한지 나타냅니다. `created_at`과 `customer_id`는 0에 가까워서, 이 값들로 범위를 찾으면 행이 여러 페이지에 흩어져 있습니다. 3-4에서 플래너가 인덱스를 언제 쓸지 정할 때 이 값을 반영합니다.

## 2-5. UPDATE를 안전하게 EXPLAIN ANALYZE 하기

**입력**

```bash
P <<'SQL'
SELECT count(*), sum(amount) FROM orders WHERE customer_id = 4242;
BEGIN;
EXPLAIN (ANALYZE, COSTS OFF) UPDATE orders SET amount = amount + 1 WHERE customer_id = 4242;
ROLLBACK;
SELECT count(*), sum(amount) FROM orders WHERE customer_id = 4242;
SQL
```

**출력**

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

**설명**

- `EXPLAIN ANALYZE`는 **문장을 실제로 실행합니다.** UPDATE나 DELETE는 `BEGIN`과 `ROLLBACK` 사이에서 실행해야 데이터가 바뀌지 않습니다.
- 계획 안의 `Seq Scan ... rows=21`이 실제로 21행을 수정했다는 뜻이고, ROLLBACK 뒤 `sum`이 그대로(10,951.69)여서 되돌려진 것을 확인했습니다.
- ROLLBACK을 해도 수정하면서 만든 새 행 버전(튜플)은 테이블에 남습니다. 3-8과 6-3에서 이 흔적을 봅니다.

## 2-6. 정렬이 메모리를 넘칠 때

**입력**

```bash
P <<'SQL'
SHOW work_mem;
EXPLAIN (ANALYZE, COSTS OFF) SELECT * FROM orders ORDER BY created_at DESC LIMIT 10;
EXPLAIN (ANALYZE, COSTS OFF) SELECT * FROM (SELECT * FROM orders ORDER BY amount) s OFFSET 1999999;
SQL
```

**출력**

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

**설명**

| 쿼리 | 정렬 방법 | 사용 공간 | 실행 시간 |
|---|---|---|---|
| `ORDER BY created_at DESC LIMIT 10` | top-N heapsort | 메모리 26kB | 93.9ms |
| 200만 행 전체를 `amount`로 정렬 | external merge | 디스크 약 26~31MB × 3 | 893.3ms |

- `LIMIT`이 있으면 상위 10개만 들고 있으면 되므로 메모리를 거의 쓰지 않습니다.
- 전체를 정렬하면 `work_mem`(4MB)을 넘어서 임시 파일에 나눠 쓰고 합칩니다(`external merge`). 이 값은 정렬 하나마다, 프로세스마다 적용되므로 무작정 키우면 메모리가 부족해질 수 있습니다.

---

[이전](01-pg-stat-statements.md) | [목차](README.md) | [다음](03-indexes.md)
