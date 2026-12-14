# 시나리오 2: EXPLAIN 분석과 인덱스로 실행 계획 개선

시나리오 1에서 찾은 느린 쿼리(`SELECT * FROM orders WHERE customer_id = $1`)의 실행 계획을 `EXPLAIN`으로 분석하고, 인덱스를 만들어 개선한 뒤 같은 워크로드로 전후를 비교합니다.
이어서 플래너가 인덱스를 쓰거나 안 쓰는 조건, 컬럼 가공, 복합 인덱스, 커버링 인덱스(Index Only Scan)와 visibility map까지 확인합니다.

## 실습 환경

| 항목 | 값 |
|---|---|
| PostgreSQL | 17.6 |
| 실행 방식 | 로컬 Docker로 띄운 Supabase PostgreSQL 컨테이너 |
| 슈퍼유저 | `supabase_admin` |
| 실습 사용자 | `postgres` (`orders` 테이블 소유자) |
| 실습 DB | `lab` |
| 테이블 | `orders` (시나리오 1에서 만든 200만 행, `customer_id` 인덱스 없음) |
| 작업 디렉터리 | 컨테이너의 `/tmp` (`fast.sql`, `slow.sql` 그대로 사용) |

> **이번 시나리오의 원칙**
> 전후 비교가 공정하도록 pgbench는 **전후 모두 `-c 4 -T 30`** 으로 같은 값을 씁니다.
> (시나리오 1에서는 `slow.sql`을 `-c 2`로 돌렸습니다.)

> **용어:** PostgreSQL에서는 옵티마이저를 보통 **플래너(planner)** 라고 부릅니다. 비용(cost)을 계산해서 가장 싼 실행 계획을 고릅니다.

---

## 0. 시작 상태 확인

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

실행 결과:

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

- 인덱스는 `orders_pkey`뿐입니다. `customer_id` 인덱스가 없는 시작 상태입니다.
- 테이블 123 MB는 8 KB 블록 약 15,700개입니다.
- 소유자가 `postgres`라서 `postgres`로 바로 인덱스를 만들 수 있습니다. (인덱스는 테이블 소유자만 만들 수 있습니다.)

> **참고: FROM 없는 SELECT**
> PostgreSQL은 `FROM` 없는 `SELECT`를 허용하며 결과는 한 행입니다.
> `pg_relation_size('orders')`는 테이블 이름을 인자로 받습니다. `'orders'`가 `regclass`(테이블 OID)로 바뀌어 함수에 전달되고, 함수는 행을 읽지 않고 파일 크기만 확인합니다.
> 실제로 행을 읽는 것은 `(SELECT count(*) FROM orders)` 스칼라 서브쿼리뿐입니다.

실행 시간을 같이 보려면 `\timing on`을 켭니다. psql을 새로 열 때마다 꺼지므로, 항상 켜두려면 `~/.psqlrc`에 넣습니다.

---

## 1. EXPLAIN: 예상 계획 읽기

`EXPLAIN`은 쿼리를 **실행하지 않고** 플래너가 고른 계획과 예상 비용만 보여줍니다.

```sql
EXPLAIN
SELECT * FROM orders WHERE customer_id = 12345;
```

실행 결과:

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

| 항목 | 의미 |
|---|---|
| `cost=A..B` | A: 첫 행을 내기까지의 비용, B: 전체 완료 비용 (상대값이며 ms가 아님) |
| `rows` | 이 노드가 내보낼 것으로 **예상한** 행 수 |
| `width` | 행 하나의 예상 평균 바이트 |
| `Gather` / `Workers Planned` | 병렬 쿼리. 워커들이 테이블을 나눠 읽고 Gather가 합침 |
| `Filter` | 읽은 뒤에 조건으로 걸러냄 (인덱스로 찾은 것이 아님) |

이번 결과의 숫자:

- 워커 노드 `rows=9`: 프로세스 하나의 예상 행 수입니다. 워커 2개에 리더도 일부를 맡아서 21 ÷ 2.4 ≈ 9가 됩니다.
- Gather `rows=21`: 전체 예상 행 수입니다. 고객당 평균 약 20행과 맞습니다.
- Gather 시작 비용 1000은 워커를 띄우는 비용(`parallel_setup_cost`)입니다.
- 전체 비용 27,147.77 = 26,145.67(스캔) + 1,000(워커 시작) + 2.1(행 21개 × `parallel_tuple_cost` 0.1)
- `Time: 1.733 ms`는 계획을 세우고 응답받기까지의 시간입니다. 쿼리는 실행되지 않았으므로 예상 실행 시간이 아닙니다.

계획은 **안쪽(들여쓰기 깊은 쪽)부터 실행**되어 바깥으로 올라옵니다.

---

## 2. EXPLAIN ANALYZE: 실제 실행 결과 보기

`ANALYZE`는 쿼리를 **실제로 실행**하고 예상과 실제를 나란히 보여줍니다. `BUFFERS`는 읽은 블록 수를 보여줍니다. (PG 17까지는 `BUFFERS`를 직접 써야 나옵니다.)

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM orders WHERE customer_id = 12345;

SELECT relpages FROM pg_class WHERE relname = 'orders';
```

실행 결과:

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

| 항목 | 값 | 해석 |
|---|---|---|
| 행 수: 예상 vs 실제 | 21 vs 21 | 통계가 정확함. 플래너 판단의 문제가 아님 |
| `rows=7 loops=3` | 7 × 3 = 21 | `actual` 값은 loop 1회당 평균. 리더 + 워커 2개 |
| `Rows Removed by Filter` | 666,660 × 3 ≈ 200만 | 21행을 찾으려고 거의 200만 행을 읽고 버림 |
| `Buffers: shared hit` | 15,729 | `relpages`와 **정확히 같음**. 테이블 블록 전부를 읽음 |
| read | 없음 | 모두 공유 버퍼에서 읽음. 디스크 I/O 없이 CPU로만 114 ms |
| `actual time=17.410..` (Gather) | 17 ms | 첫 행까지의 시간. 워커를 띄우는 시간 포함 |

데이터가 전부 메모리에 있어도 느립니다. 원인은 I/O가 아니라 **읽는 양** 자체입니다.

> `EXPLAIN ANALYZE`는 노드마다 시간을 재는 오버헤드가 있고 단발 실행이라 편차도 큽니다. 공정한 비교는 3번과 6번의 `pg_stat_statements`로 합니다.

### UPDATE를 EXPLAIN ANALYZE 할 때

`EXPLAIN ANALYZE`는 진짜로 실행하므로, 데이터 변경 쿼리는 트랜잭션 안에서 하고 되돌립니다.

```sql
BEGIN;
EXPLAIN (ANALYZE, BUFFERS) UPDATE orders SET status = 'PAID' WHERE customer_id = 12345;
ROLLBACK;
```

실행 결과:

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

- **병렬이 아닙니다.** PostgreSQL은 `UPDATE`/`DELETE`에 병렬 계획을 쓰지 않습니다. 그래서 `Rows Removed by Filter`가 정확히 2,000,000 − 21 = 1,999,979로 나옵니다. 비병렬 Seq Scan의 cost는 40,729입니다.
- `Update` 노드의 `rows=0`: `RETURNING`이 없어서 위로 내보내는 행이 없다는 뜻입니다. 갱신 대상은 아래 `Seq Scan`의 21행입니다.
- Update의 Buffers가 Seq Scan보다 많습니다. 차이(hit 133, read 39, dirtied 44)는 갱신 작업분입니다. PostgreSQL의 `UPDATE`는 행을 덮어쓰지 않고 **새 버전을 쓰고** 옛 버전에 삭제 표시만 합니다. 새 버전을 쓴 블록, 인덱스 블록, free space map 등이 바뀝니다.
- `ROLLBACK`해도 새로 쓴 행 버전은 dead tuple로 남습니다. 이 흔적이 8-2에서 다시 등장합니다.

### 결과 기록 (인덱스 전)

| 항목 | 값 |
|---|---|
| 스캔 방식 | Parallel Seq Scan (워커 2개) |
| Execution Time | 114.111 ms |
| Buffers (hit + read) | 15,729 (hit 15,729 / read 0) |
| Rows Removed by Filter (× loops) | 666,660 × 3 ≈ 2,000,000 |

---

## 3. 인덱스 생성 전 기준 워크로드

```sql
SELECT pg_stat_statements_reset();   -- 시나리오 1의 GRANT 덕분에 postgres로 가능
```

```bash
cd /tmp
pgbench -U postgres -n -c 4 -T 30 -f slow.sql lab | tee slow_before.txt
```

실행 결과:

```
number of clients: 4
duration: 30 s
number of transactions actually processed: 1111
number of failed transactions: 0 (0.000%)
latency average = 108.456 ms
initial connection time = 17.715 ms
tps = 36.881324 (without initial connection time)
```

시나리오 1(`-c 2`)과 비교:

| 항목 | 시나리오 1 (`-c 2`) | 이번 (`-c 4`) |
|---|---|---|
| 처리 건수 | 993 | 1,111 |
| tps | 33.0 | 36.9 |
| 평균 지연 | 60.5 ms | 108.5 ms |

클라이언트를 2배로 늘렸는데 처리량은 약 12%만 늘고 지연은 거의 2배가 되었습니다. **이미 CPU가 한계**입니다. 쿼리 하나가 프로세스 3개(리더 + 워커 2개)를 쓰므로 클라이언트 4개면 최대 12개 프로세스가 CPU를 나눠 씁니다.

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

실행 결과:

```
 calls | mean_ms | total_ms | rows  | shared_blks_hit | shared_blks_read | read_ms |                    query                    
-------+---------+----------+-------+-----------------+------------------+---------+---------------------------------------------
  1111 |  107.40 |   119323 | 22121 |        17474919 |                0 |     0.0 | SELECT * FROM orders WHERE customer_id = $1
(1 row)
```

| 항목 | 값 | 해석 |
|---|---|---|
| mean_ms | 107.40 | pgbench 지연(108.46 ms)과 약 1 ms 차이. 서버 실행 시간이 거의 전부 |
| total_ms | 119,323 | 4 클라이언트 × 30초 = 120,000 ms. 30초 내내 4개 세션 모두 실행 중 |
| rows / calls | ≈ 19.9 | 고객당 평균 약 20행 |
| shared_blks_hit / calls | 17,474,919 ÷ 1,111 = **15,729** | 매번 테이블 전체를 읽음 |
| shared_blks_read | 0 | 모두 메모리에서 읽음 |

**20행을 돌려주려고 매번 15,729블록(123 MB)을 읽고 있습니다.**

---

## 4. 인덱스 생성

```sql
CREATE INDEX CONCURRENTLY idx_orders_customer_id ON orders (customer_id);
\di+ idx_orders_customer_id
SELECT indexrelid::regclass, indisvalid
FROM pg_index WHERE indrelid = 'orders'::regclass;
```

실행 결과:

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

- `CONCURRENTLY`는 테이블 쓰기를 막지 않고 인덱스를 만듭니다. 대신 더 오래 걸리고 트랜잭션 블록 안에서는 실행할 수 없습니다. 일반 `CREATE INDEX`는 빌드 중 쓰기를 막습니다. (시나리오 3에서 다룸)
- `indisvalid = f`이면 `CONCURRENTLY` 빌드가 중간에 실패한 것입니다. `DROP INDEX` 후 다시 만듭니다.
- 일반 컬럼의 B-tree 인덱스는 따로 `ANALYZE`할 필요가 없습니다. (표현식 인덱스는 예외, 7-3 참고)

### 인덱스 크기: 왜 15 MB인가

| 인덱스 | 컬럼 | 크기 |
|---|---|---|
| `orders_pkey` | `order_id` (bigint, 고유) | 43 MB |
| `idx_orders_customer_id` | `customer_id` (int, 중복 많음) | 15 MB |

int와 bigint의 차이 때문이 아닙니다. B-tree 항목은 정렬(alignment) 때문에 둘 다 16바이트입니다.
차이는 **B-tree 중복 제거(deduplication)** 때문입니다. PostgreSQL 13부터 기본으로 켜져 있으며, 같은 키 값은 한 번만 저장하고 뒤에 행 위치(TID) 목록(posting list)을 붙입니다. `customer_id`는 약 10만 종류 값이 평균 20번씩 반복되므로 크게 줄어듭니다.

---

## 5. 인덱스 생성 후 실행 계획

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM orders WHERE customer_id = 12345;
```

실행 결과:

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

1. **Bitmap Index Scan**: 인덱스에서 21행의 위치를 찾습니다. 인덱스 블록 3개(루트 → 중간 → 리프, 트리 높이 3)
2. **Bitmap Heap Scan**: 위치를 블록 순서로 정렬해서 테이블을 방문합니다.
   - `Heap Blocks: exact=21`: 21행이 모두 서로 다른 블록에 있습니다. `customer_id`를 랜덤으로 넣어서 한 고객의 주문이 흩어져 있기 때문입니다.
   - `Recheck Cond`: 비트맵이 블록 단위로 뭉개졌을(lossy) 때 조건을 다시 검사하기 위한 표시입니다. 지금은 `exact`라 실제 재검사는 없습니다.

부모 노드의 Buffers에는 자식 노드 것이 포함됩니다.

| 구분 | 블록 수 |
|---|---|
| 인덱스 (자식) | hit 3 |
| 테이블 (부모 − 자식) | hit 18 + read 3 = 21 |
| 합계 | **24** |

- `Filter`가 `Index Cond`로 바뀌었습니다. (읽고 버리기 → 찾아가기)
- 전체 cost가 86.55라서 워커를 띄우는 비용(1000)이 더 비쌉니다. 병렬 워커도 사라졌습니다.
- `Planning: Buffers`는 새 인덱스 정보를 카탈로그에서 처음 읽은 비용입니다. 다시 실행하면 줄어듭니다.

### 결과 기록

| 항목 | 인덱스 전 | 인덱스 후 | 변화 |
|---|---|---|---|
| 스캔 방식 | Parallel Seq Scan (워커 2개) | Bitmap Heap Scan + Bitmap Index Scan | |
| cost | 27,147.77 | 86.55 | 약 1/314 |
| Execution Time | 114.111 ms | 1.185 ms | 약 96배 빨라짐 |
| Buffers (합계) | 15,729 | 24 | 약 1/655 |
| Rows Removed by Filter | 약 2,000,000 | 없음 | |

---

## 6. 같은 워크로드로 전후 비교

```sql
SELECT pg_stat_statements_reset();
```

```bash
pgbench -U postgres -n -c 4 -T 30 -f slow.sql lab | tee slow_after.txt
```

실행 결과:

```
number of clients: 4
duration: 30 s
number of transactions actually processed: 786261
number of failed transactions: 0 (0.000%)
latency average = 0.152 ms
initial connection time = 27.726 ms
tps = 26232.784319 (without initial connection time)
```

| 항목 | 인덱스 전 | 인덱스 후 | 변화 |
|---|---|---|---|
| 처리 건수 (30초) | 1,111 | 786,261 | 약 708배 |
| tps | 36.88 | 26,232.78 | 약 711배 |
| 평균 지연 | 108.456 ms | 0.152 ms | 약 1/713 |
| shared_blks_hit / calls | 15,729 | (미기록, 5번 기준 약 24 예상) | |

> 인덱스 후 `pg_stat_statements` 조회 결과는 이번 실습에서 기록하지 못했습니다.

- `EXPLAIN ANALYZE` 단발 실행에서는 약 96배였는데 워크로드로는 700배 이상입니다. 인덱스 전에는 쿼리 하나가 CPU를 프로세스 3개분씩 쓰면서 4개 클라이언트가 CPU를 두고 경쟁했는데, 그 경쟁이 사라졌기 때문입니다.
- 시나리오 1의 `fast.sql`(PK 조회, 약 43,868 tps, 0.091 ms)보다는 느립니다. PK 조회는 1행을 찾지만 이 쿼리는 20행을 찾으려고 블록 약 24개를 읽기 때문입니다.

---

## 7. 플래너는 언제 인덱스를 안 쓰는가

### 7-1. 선택도(가져오는 비율)에 따른 변화

```sql
EXPLAIN SELECT * FROM orders WHERE customer_id < 10;
EXPLAIN SELECT * FROM orders WHERE customer_id < 1000;
EXPLAIN SELECT * FROM orders WHERE customer_id < 50000;
EXPLAIN SELECT * FROM orders WHERE customer_id < 70000;
EXPLAIN SELECT * FROM orders WHERE customer_id < 90000;
```

실행 결과 (요약):

```
 Bitmap Heap Scan on orders  (cost=5.95..723.26 rows=196 width=32)              -- < 10
 Bitmap Heap Scan on orders  (cost=232.08..17036.44 rows=19568 width=32)        -- < 1000
 Bitmap Heap Scan on orders  (cost=11586.78..39751.83 rows=994884 width=32)     -- < 50000
 Seq Scan on orders  (cost=0.00..40729.00 rows=1393227 width=32)                -- < 70000
 Seq Scan on orders  (cost=0.00..40729.00 rows=1795840 width=32)                -- < 90000
```

| 조건 | 예상 rows | 비율 | 스캔 방식 | cost |
|---|---|---|---|---|
| `< 10` | 196 | 0.01% | Bitmap Heap Scan | 723 |
| `< 1000` | 19,568 | 1% | Bitmap Heap Scan | 17,036 |
| `< 50000` | 994,884 | 50% | Bitmap Heap Scan | 39,752 |
| `< 70000` | 1,393,227 | 70% | **Seq Scan** | 40,729 |
| `< 90000` | 1,795,840 | 90% | **Seq Scan** | 40,729 |

- 처음 예상은 "50%면 Seq Scan"이었지만, 실제로는 50%에서도 Bitmap Heap Scan이었습니다. **전환점은 50%와 70% 사이**입니다.
- Seq Scan의 cost는 조건과 상관없이 **항상 40,729**입니다. 블록 15,729개를 다 읽고 200만 행 전부에 조건을 검사하기 때문입니다. (2번 `UPDATE` 계획의 값과 같음)
- Bitmap Heap Scan은 가져오는 행이 많을수록 cost가 올라갑니다. 평평한 선(Seq Scan)과 올라가는 선(Bitmap)이 만나는 지점이 전환점입니다.
- Bitmap Heap Scan은 위치를 블록 순서로 정렬해서 읽으므로, 비율이 커져도 랜덤 I/O가 폭발하지 않아 꽤 높은 비율까지 버팁니다.
- 병렬 Seq Scan이 선택되지 않는 이유: 100만 행 이상을 Gather로 넘기는 비용(행당 0.1)이 병렬로 아끼는 비용보다 큽니다.

### 7-2. 플래너 판단 검증: 강제로 다른 계획을 쓰게 하기

`enable_*` 설정으로 특정 스캔 방식을 끄면 플래너가 두 번째로 싼 계획을 고릅니다. `SET`은 현재 세션에만 적용됩니다. 캐시 영향을 줄이려고 각각 두 번씩 실행하고 **두 번째 실행끼리** 비교합니다.

```sql
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id < 70000;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id < 70000;

SET enable_seqscan = off;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id < 70000;
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM orders WHERE customer_id < 70000;
RESET enable_seqscan;
```

실행 결과 (각각 두 번째 실행):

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

| 항목 | Seq Scan (플래너 선택) | Bitmap Heap Scan (강제) |
|---|---|---|
| 예상 cost | 40,729 | 49,370 (1.21배) |
| Execution Time | **173 ms** | 249 ms (1.44배) |
| 첫 행까지 시간 | 0.011 ms | 41 ms |
| Buffers 합계 | 15,729 | 17,087 (테이블 15,729 + 인덱스 1,358) |
| 그중 read | 141 | 4,676 |

- **플래너가 맞게 골랐습니다.** 예상 비율(1.21배)과 실제 비율(1.44배)의 크기는 다르지만 순서는 맞습니다. 플래너에게 필요한 것은 정확한 시간 예측이 아니라 순서를 맞게 매기는 것입니다.
- **Bitmap은 시작이 느립니다.** 인덱스를 끝까지 읽어 비트맵을 다 만든 뒤에야 테이블을 읽기 시작합니다. `LIMIT`이 붙은 쿼리에서 이 차이가 더 크게 드러납니다.
- **Bitmap은 캐시를 더 흔듭니다.** 인덱스 블록을 추가로 읽어 공유 버퍼를 놓고 경쟁하므로 read가 많습니다.

> **주의: 끄는 대상을 정확히 고를 것**
> 50% 조건에서 `enable_seqscan = off`로 실행하면 아무 변화가 없습니다. 원래부터 Seq Scan이 선택되지 않았기 때문입니다. 이때는 같은 Bitmap 계획이 두 번 실행되었고, 실행 시간(377 ms → 195 ms)의 차이는 캐시 상태 때문이었습니다.
> 50%에서 Seq Scan과 비교하려면 `enable_bitmapscan = off`를 써야 합니다.

> `enable_*` 설정은 실습과 원인 분석용입니다. 운영에서 문제 해결 수단으로 쓰지 않습니다.

### 7-3. 컬럼을 가공하면 인덱스를 못 탐

```sql
EXPLAIN SELECT * FROM orders WHERE customer_id + 0 = 12345;
EXPLAIN SELECT * FROM orders WHERE customer_id::text = '12345';
```

실행 결과:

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

인덱스는 `customer_id` 값 자체로 정렬되어 있어서, 컬럼에 연산이나 형변환을 하면 쓸 수 없습니다. 그리고 **예상 행 수도 틀어집니다.**

| 쿼리 | 예상 rows | 실제 | 전체 cost |
|---|---|---|---|
| `customer_id = 12345` | 21 | 21 | 27,147 |
| `customer_id + 0 = 12345` | **10,000** | 21 | 30,229 |
| `customer_id::text = '12345'` | **10,000** | 21 | 32,312 |

- 10,000 = 200만 × 0.5%. 표현식에는 통계가 없어서 "같다" 조건의 기본 선택도 0.5%를 적용합니다. 이런 쿼리가 조인 안에 있으면 틀린 행 수 때문에 조인 방식까지 잘못 고를 수 있습니다.
- 200만 행마다 덧셈이나 형변환을 더 하므로 cost도 올라갑니다. 형변환이 덧셈보다 비쌉니다.
- 해결: 조건은 **컬럼은 그대로 두고 상수 쪽을 맞추는** 형태로 씁니다.
- 꼭 필요하면 **표현식 인덱스(expression index)** 를 만듭니다. 표현식을 괄호로 한 번 더 감싸야 하고, WHERE절에 같은 표현식이 있어야 쓰입니다. 만든 뒤 `ANALYZE`하면 그 표현식의 통계도 수집됩니다.
  ```sql
  CREATE INDEX idx_orders_cust_text ON orders ((customer_id::text));
  ANALYZE orders;
  ```

---

## 8. 복합 인덱스와 커버링 인덱스

### 8-1. 정렬까지 인덱스로 해결 (복합 인덱스)

"고객의 최근 주문 5건" 쿼리입니다.

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, created_at, amount
FROM orders
WHERE customer_id = 12345
ORDER BY created_at DESC
LIMIT 5;
```

복합 인덱스 전 실행 결과:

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

- 5행이 필요한데 21행을 모두 읽고 정렬합니다. `Sort`는 입력을 끝까지 받아야 첫 행을 내보낼 수 있어서 `Limit`이 있어도 일찍 멈출 수 없습니다.
- `top-N heapsort`: `LIMIT`이 있어서 전체를 정렬하지 않고 상위 5개만 힙에 유지합니다. LIMIT이 없으면 `quicksort`, `work_mem`을 넘으면 `external merge`(디스크 정렬)가 됩니다.

```sql
CREATE INDEX CONCURRENTLY idx_orders_cust_created
    ON orders (customer_id, created_at DESC);
```

복합 인덱스 후 실행 결과:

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

| 항목 | 복합 인덱스 전 | 복합 인덱스 후 |
|---|---|---|
| 계획 | Limit → Sort → Bitmap Heap Scan → Bitmap Index Scan | Limit → Index Scan |
| Sort 노드 | top-N heapsort | **없음** |
| 테이블에서 읽은 행 | 21 | **5** |
| Buffers | 27 | 8 (인덱스 3 + 테이블 5) |
| Execution Time | 0.521 ms | 0.068 ms (약 7.7배) |

- 인덱스 안에서 같은 `customer_id` 항목들이 이미 `created_at DESC` 순서라 정렬이 필요 없습니다.
- Index Scan은 행을 하나씩 위로 넘기므로, `Limit`이 5개를 받으면 멈춥니다.
- Bitmap이 아니라 Index Scan을 골랐습니다. Bitmap은 블록 순서로 재정렬해서 인덱스의 정렬 순서를 잃기 때문입니다.
- Limit의 cost: 0.43 + (88.79 − 0.43) × 5/21 ≈ **21.47**. 플래너가 "앞에서 일찍 멈출 수 있다"는 것을 비용에 반영합니다.
- 고객당 약 20행이라 차이가 작지만, 고객당 행이 수만 건이면 차이가 크게 벌어집니다.

**복합 인덱스는 앞 컬럼부터 써야 합니다.**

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

| 조건 | 복합 인덱스 `(customer_id, created_at)` 사용 |
|---|---|
| `customer_id = ?` | 가능 (앞 컬럼) |
| `customer_id = ? AND created_at > ?` | 가능 |
| `customer_id = ? ORDER BY created_at` | 가능 |
| `created_at > ?` 만 | 불가 |

복합 인덱스는 전화번호부처럼 `customer_id`로 먼저 정렬되고, 같은 `customer_id` 안에서만 `created_at` 순서입니다. "성은 모르고 이름만 아는 사람을 전화번호부에서 찾는" 것과 같습니다.
(PostgreSQL 18의 B-tree skip scan은 앞 컬럼 값의 종류가 적을 때 이를 일부 해결하지만, 17.6에는 없고 `customer_id`처럼 10만 종류면 이득도 없습니다.)

### 8-2. 테이블을 안 보는 Index Only Scan (커버링 인덱스)

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*), sum(amount)
FROM orders
WHERE customer_id = 12345;
```

커버링 인덱스 전 실행 결과:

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

- `amount`가 인덱스에 없어서 테이블 21블록을 읽습니다.
- 플래너가 `idx_orders_customer_id` 대신 복합 인덱스 `idx_orders_cust_created`를 골랐습니다. 앞 컬럼이 `customer_id`라서 같은 일을 할 수 있기 때문입니다. **복합 인덱스가 있으면 같은 앞 컬럼의 단일 인덱스는 중복**입니다.

```sql
CREATE INDEX CONCURRENTLY idx_orders_cust_incl_amount
    ON orders (customer_id) INCLUDE (amount);
```

커버링 인덱스 후 실행 결과:

```
 Aggregate  (cost=8.90..8.91 rows=1 width=40) (actual time=0.117..0.118 rows=1 loops=1)
   Buffers: shared hit=24 read=1
   ->  Index Only Scan using idx_orders_cust_incl_amount on orders  (cost=0.43..8.79 rows=21 width=6) (actual time=0.020..0.106 rows=21 loops=1)
         Index Cond: (customer_id = 12345)
         Heap Fetches: 21
         Buffers: shared hit=24 read=1
 Execution Time: 0.160 ms
```

`Index Only Scan`인데 `Heap Fetches: 21`입니다. 21행 모두 결국 테이블을 확인하러 갔습니다.

#### visibility map

인덱스 항목에는 키 값과 행 위치(TID)만 있고, 행이 보이는지(가시성) 정보는 테이블의 행 헤더(`xmin`, `xmax`)에만 있습니다. 그래서 원래는 인덱스로 찾아도 매번 테이블에서 가시성을 확인해야 합니다. **visibility map**은 이 확인을 건너뛰게 해주는 지름길입니다.

| 항목 | 내용 |
|---|---|
| 위치 | 테이블마다 별도 파일 (`<테이블 파일>_vm`) |
| 단위 | 테이블 블록 1개당 2비트 |
| all-visible 비트 | 블록의 모든 행이 커밋됐고 모든 트랜잭션에 보임 |
| all-frozen 비트 | 블록의 모든 행이 freeze됨 (시나리오 5) |
| 비트를 켜는 것 | `VACUUM`만 |
| 비트를 끄는 것 | 블록 안의 `INSERT`/`UPDATE`/`DELETE`. `ROLLBACK`해도 다시 켜지지 않음 |
| 쓰는 곳 | Index Only Scan, VACUUM(all-visible 블록 건너뜀), 플래너(`pg_class.relallvisible`로 비용 계산) |

```sql
SELECT pg_relation_size('orders', 'vm') AS vm_bytes,
       pg_relation_filepath('orders')   AS heap_file;
```

```
 vm_bytes |    heap_file     
----------+------------------
     8192 | base/18055/18103
```

- 블록 15,729개 × 2비트 ≈ 3.9 KB라서 visibility map은 페이지 1개(8 KB)입니다.
- `base/18055/18103`: `18055`는 `lab` DB의 OID, `18103`은 `orders`의 파일 번호(relfilenode)입니다. 데이터 디렉터리에 `18103`(본체), `18103_fsm`(free space map), `18103_vm`(visibility map)이 나란히 있습니다.

#### 원인 확인: 2번의 UPDATE + ROLLBACK

```sql
-- 건드리지 않은 다른 고객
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

- 건드리지 않은 고객 12346은 `Heap Fetches: 0`, Buffers 4입니다.
- all-visible이 아닌 블록은 **22개**: 옛 버전 21행이 있던 블록 21개 + 롤백된 새 버전을 쓴 블록 1개
- `n_dead_tup = 21`: 롤백된 `UPDATE`가 남긴 새 행 버전입니다.
- 200만 행을 넣은 직후 autovacuum이 테이블 전체를 all-visible로 만들어 두었고(PostgreSQL 13부터 `INSERT`만으로도 autovacuum이 동작), 그 뒤 2번의 `UPDATE` + `ROLLBACK`이 고객 12345 주변의 비트만 지웠습니다.
- 플래너는 테이블 전체 비율(15,707/15,729)로 비용을 계산하므로, 특정 블록 21개의 상태는 모르고 cost를 8.79로 낮게 잡았습니다.

#### VACUUM 후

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

| 단계 | 계획 | Heap Fetches | Buffers | Execution Time |
|---|---|---|---|---|
| 커버링 인덱스 전 | Bitmap Heap Scan | (테이블 21블록) | 24 | 0.980 ms |
| 커버링 인덱스 후, VACUUM 전 | Index Only Scan | 21 | 25 | 0.160 ms |
| VACUUM 후 | Index Only Scan | **0** | **4** | 0.131 ms |

**Index Only Scan이라는 이름만으로 판단하지 말고 `Heap Fetches`가 0인지 확인해야** 실제로 테이블을 안 읽는지 알 수 있습니다.

VACUUM 후 상태:

```
 relpages | relallvisible 
----------+---------------
    15729 |         15728

 n_dead_tup |          last_vacuum          
------------+-------------------------------
          0 | 2026-12-12 02:57:07.936965+00
```

dead tuple은 정리됐지만 블록 1개가 아직 all-visible이 아닙니다. VACUUM 시점에 열려 있던 다른 트랜잭션(Supabase 백그라운드 연결 등) 때문일 수 있으며, `pg_visibility` 확장으로 확인할 수 있습니다. 시나리오 5에서 다룹니다.

---

## 9. 정리: 인덱스 사용 현황 확인과 삭제

```sql
SELECT indexrelname,
       idx_scan,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes
WHERE relname = 'orders'
ORDER BY idx_scan DESC;
```

실행 결과:

```
        indexrelname         | idx_scan | size  
-----------------------------+----------+-------
 orders_pkey                 |  1314874 | 43 MB
 idx_orders_customer_id      |   786269 | 15 MB
 idx_orders_cust_incl_amount |        3 | 60 MB
 idx_orders_cust_created     |        2 | 60 MB
```

| 인덱스 | idx_scan | 어디서 나왔나 | 크기 | 크기 이유 |
|---|---|---|---|---|
| `orders_pkey` | 1,314,874 | 시나리오 1 `fast.sql` 처리 건수와 정확히 같음 | 43 MB | 고유값, 중복 제거 없음 |
| `idx_orders_customer_id` | 786,269 | 6번 pgbench 786,261 + EXPLAIN 등 | 15 MB | 중복 제거 |
| `idx_orders_cust_incl_amount` | 3 | 8-2 실행 3번 | 60 MB | `INCLUDE`가 있는 인덱스는 중복 제거를 쓰지 않음 |
| `idx_orders_cust_created` | 2 | 8-1, 8-2 | 60 MB | `(customer_id, created_at)` 조합이 거의 고유 |

- `idx_scan`은 통계 초기화 이후의 누적값입니다. 2나 3은 "쓸모없다"가 아니라 "만든 지 얼마 안 됐다"는 뜻입니다. 운영에서는 몇 주 이상 쌓인 값을 봅니다.
- 인덱스 4개 합계 178 MB로 **테이블(123 MB)보다 큽니다.** 인덱스는 `INSERT`/`UPDATE` 때마다 함께 갱신되므로 효과만큼 비용이 있습니다.

다음 시나리오를 위해 실험용 인덱스를 지웁니다.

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

## 부록: 실행 계획 노드 정리

### 테이블을 읽는 방식

**Seq Scan (순차 스캔)**
테이블의 첫 블록부터 마지막 블록까지 전부 읽고 행마다 조건을 검사합니다. 조건과 상관없이 비용이 같습니다(이번 실습에서 항상 40,729). `Filter`, `Rows Removed by Filter`가 나오면 "읽고 나서 버렸다"는 뜻입니다. 가져오는 비율이 높을 때 가장 효율적입니다.

**Parallel Seq Scan + Gather**
Seq Scan을 여러 프로세스가 나눠서 하고 `Gather`가 결과를 모읍니다. 워커 시작 비용(1000)과 행 전달 비용(행당 0.1)이 있어서 결과 행이 적을 때만 이득입니다. `UPDATE`/`DELETE`에는 쓰이지 않습니다.

**Index Scan**
인덱스를 키 순서대로 따라가며 항목마다 바로 테이블의 행을 읽으러 갑니다. 결과가 인덱스 순서로 나와서 정렬이나 `LIMIT`에 유리하고, 필요한 만큼만 읽고 멈출 수 있습니다. 행마다 랜덤 I/O라서 행이 많으면 급격히 비싸집니다.

**Bitmap Index Scan + Bitmap Heap Scan**
1. `Bitmap Index Scan`: 인덱스에서 조건에 맞는 행 위치를 모두 모아 비트맵을 만듭니다.
2. `Bitmap Heap Scan`: 위치를 블록 순서로 정렬해서 테이블을 읽습니다. 같은 블록은 한 번만 읽습니다.

Index Scan과 Seq Scan의 중간입니다. 행이 많아도 랜덤 I/O가 폭발하지 않습니다. 단점은 비트맵을 다 만든 뒤에야 첫 행이 나와 시작이 늦고, 인덱스의 정렬 순서를 잃는다는 것입니다. `Heap Blocks: exact=N`은 방문한 테이블 블록 수, `Recheck Cond`는 비트맵이 lossy일 때 조건을 다시 검사하기 위한 표시입니다.

**Index Only Scan**
필요한 컬럼이 모두 인덱스에 있으면 인덱스만으로 답합니다. visibility map에서 all-visible이 아닌 블록은 테이블을 확인하며, 그 횟수가 `Heap Fetches`입니다.

### 결과를 가공하는 노드

| 노드 | 하는 일 |
|---|---|
| `Sort` | 입력을 끝까지 받아서 정렬. 끝나야 첫 행을 내보냄. `top-N heapsort` / `quicksort` / `external merge` |
| `Limit` | N행을 받으면 아래 노드에 더 요청하지 않음 |
| `Aggregate` | `count`, `sum` 등 집계를 계산 |
| `Update` | 아래 노드가 찾은 행을 갱신 |

### 한눈에 비교

| 방식 | 테이블 읽는 순서 | 결과 순서 | 잘 맞는 경우 | 이번 실습 |
|---|---|---|---|---|
| Seq Scan | 블록 순서, 전부 | 물리적 순서 | 많은 비율 | 70% 이상, UPDATE |
| Parallel Seq Scan | 블록을 나눠서 전부 | 보장 안 됨 | 큰 테이블에서 소수 행, 인덱스 없음 | 인덱스 전, 컬럼 가공 |
| Index Scan | 인덱스 순서, 랜덤 | 인덱스 순서 | 소수 행, 정렬이나 LIMIT | 복합 인덱스 + LIMIT 5 |
| Bitmap Heap Scan | 블록 순서, 필요한 블록만 | 물리적 순서 | 중간 비율, 흩어진 행 | 0.01% ~ 50% |
| Index Only Scan | 테이블 거의 안 읽음 | 인덱스 순서 | 필요한 컬럼이 다 인덱스에 있을 때 | 커버링 인덱스 + VACUUM 후 |

---

## 핵심 요약

| 배운 것 | 한 줄 정리 |
|---|---|
| `EXPLAIN` | 실행하지 않고 예상 계획과 비용만 봄. cost는 ms가 아님 |
| `EXPLAIN (ANALYZE, BUFFERS)` | 실제 실행. 예상 vs 실제 행 수, 시간, 블록 수 비교. DML은 `BEGIN ... ROLLBACK` 안에서 |
| Filter vs Index Cond | Filter는 읽고 버림, Index Cond는 찾아감 |
| 인덱스 효과 | 블록 15,729 → 24, 워크로드 tps 약 711배 |
| 플래너의 선택 | 이 테이블에서는 50~70% 사이에서 Bitmap → Seq Scan 전환. 강제 실행으로 판단이 맞음을 확인 |
| 컬럼 가공 | 인덱스를 못 쓰고 행 수 추정도 틀어짐 (기본 선택도 0.5%) |
| 복합 인덱스 | 앞 컬럼부터 사용. 정렬 순서까지 맞추면 Sort 제거, LIMIT에서 일찍 멈춤 |
| 커버링 인덱스 | `INCLUDE`로 Index Only Scan. `Heap Fetches`는 visibility map(VACUUM)에 좌우됨 |
| 인덱스 비용 | 중복 제거 여부로 크기가 4배 차이. 인덱스 합계가 테이블보다 커질 수 있음 |
| 전후 비교 | 같은 pgbench 옵션으로 돌리고, `EXPLAIN ANALYZE`는 두 번째 실행끼리 비교 |
