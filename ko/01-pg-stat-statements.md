# 시나리오 1: pg_stat_statements로 느린 쿼리 찾기

PostgreSQL에서 `pg_stat_statements` 확장을 사용해 부하가 큰 쿼리를 찾아내는 실습입니다.
인덱스가 있는 쿼리(빠름)와 없는 쿼리(느림)를 섞어 실행한 뒤, 통계에서 개선 대상을 특정합니다.

## 실습 환경

| 항목 | 값 |
|---|---|
| PostgreSQL | 17.6 |
| 실행 방식 | 로컬 Docker로 띄운 Supabase PostgreSQL 컨테이너 |
| 슈퍼유저 | `supabase_admin` |
| 실습 사용자 | `postgres` (Supabase에서는 슈퍼유저가 아닌 제한된 롤) |
| 실습 DB | `lab` |

> **Supabase 주의사항**
> Supabase에서 `postgres` 롤은 슈퍼유저가 아닙니다. 프롬프트가 `lab=>`이면 일반 사용자, `lab=#`이면 슈퍼유저입니다.
> 통계 초기화나 `ALTER SYSTEM` 같은 작업은 `supabase_admin`으로 접속해서 해야 합니다.
> `pg_stat_statements`는 Supabase에서 기본으로 `shared_preload_libraries`에 로딩되어 있습니다.

---

## 0. 컨테이너 접속

```bash
# 호스트에서
docker exec -it <container> bash

# 컨테이너 안에서 슈퍼유저로 접속
psql -U supabase_admin -d postgres
```

## 1. 버전과 설정 확인

```sql
SELECT version();
SHOW shared_preload_libraries;
```

`shared_preload_libraries`에 `pg_stat_statements`가 있어야 합니다.
일반 PostgreSQL에서 없다면 아래처럼 설정한 뒤 서버를 재시작합니다. (Supabase는 생략)

```sql
ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements';
ALTER SYSTEM SET pg_stat_statements.track = 'all';
```

## 2. 실습 DB 생성과 확장 설치

확장은 DB 단위로 생성합니다.

```sql
CREATE DATABASE lab;
\c lab
CREATE EXTENSION pg_stat_statements;
\dx
```

유용한 명령:

| 명령 | 용도 |
|---|---|
| `\l` | DB 목록 |
| `\c lab` | DB 전환 |
| `\conninfo` | 현재 접속 DB, 사용자, 포트 |
| `SELECT current_database();` | 현재 DB |

## 3. 권한 부여와 I/O 타이밍 활성화 (supabase_admin)

`postgres` 롤로 통계 초기화와 전체 통계 조회를 할 수 있도록 권한을 줍니다.
`track_io_timing`을 켜야 I/O 시간 컬럼이 0이 아닌 값으로 기록됩니다. 재시작 없이 reload로 적용됩니다.

```sql
-- psql -U supabase_admin -d lab
GRANT EXECUTE ON FUNCTION pg_stat_statements_reset TO postgres;
GRANT pg_read_all_stats TO postgres;

ALTER SYSTEM SET track_io_timing = on;
SELECT pg_reload_conf();
SHOW track_io_timing;
```

실행 결과:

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

- `GRANT EXECUTE ...`: `pg_stat_statements_reset()`은 기본적으로 슈퍼유저만 실행할 수 있습니다.
- `pg_read_all_stats`: 이 롤이 없으면 다른 사용자가 실행한 쿼리 텍스트가 `<insufficient privilege>`로 가려집니다.

## 4. 테스트 데이터 생성

`customer_id`에는 **일부러 인덱스를 만들지 않습니다.** (`order_id`는 PK라 자동으로 인덱스가 생깁니다.)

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

200만 행, customer_id 10만 종류이므로 고객당 평균 약 20행입니다.

## 5. 통계 초기화

실습에서 실행한 쿼리만 보이도록 통계를 비웁니다.

```sql
SELECT pg_stat_statements_reset();
```

### 트러블슈팅: 권한 오류

일반 사용자(`postgres`)로 실행하면 다음 오류가 납니다.

```
lab=> SELECT pg_stat_statements_reset();
ERROR:  permission denied for function pg_stat_statements_reset
```

슈퍼유저로 접속해서 실행하면 성공합니다. (3번의 GRANT 이후에는 `postgres`로도 가능)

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

## 6. 워크로드 실행

컨테이너 쉘에서 pgbench 스크립트 두 개를 만듭니다. 쓰기 권한만 있으면 어느 디렉터리든 괜찮습니다.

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

pgbench 옵션:

| 옵션 | 의미 |
|---|---|
| `-U postgres` | 접속 사용자 |
| `-n` | 실행 전 VACUUM 생략 (pgbench 기본 테이블을 쓰지 않으므로) |
| `-c 4` | 동시 접속 클라이언트 수 (반복 횟수가 아님) |
| `-T 30` | 30초 동안 반복 실행 (횟수로 하려면 `-t 100` = 클라이언트당 100회) |
| `-f` | 커스텀 스크립트 파일 |

- `\set` 줄이 매 트랜잭션마다 새 랜덤 ID를 뽑습니다.
- `BEGIN`이 없으므로 각 SELECT가 자동 커밋 모드로 하나의 트랜잭션이 됩니다.
- 두 명령은 순차 실행되지만, `pg_stat_statements`는 누적 통계라 결과에 영향이 없습니다. 동시에 돌리려면 첫 명령 끝에 `&`를 붙입니다.
- 결과를 파일로 남기려면 `| tee fast_result.txt` 또는 `> fast_result.txt 2>&1`을 사용합니다.

> **참고:** 이번 실습은 "빠른 쿼리는 자주, 느린 쿼리는 가끔"인 실제 서비스를 흉내 내려고 `-c 4`와 `-c 2`를 다르게 줬습니다.
> 두 쿼리를 공정하게 비교하려면 같은 `-c` 값을 쓰는 것이 좋습니다. 시나리오 2의 인덱스 전후 비교는 같은 값으로 진행합니다.

실행 결과:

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

pgbench 출력에서 볼 곳:

| 줄 | 의미 | fast | slow |
|---|---|---|---|
| number of transactions actually processed | 30초 동안 처리한 총 건수 | 1,314,874 | 993 |
| number of failed transactions | 실패 건수 (0이면 정상) | 0 | 0 |
| latency average | 건당 평균 응답 시간 (클라이언트 기준) | 0.091 ms | 60.525 ms |
| tps | 초당 처리 건수 | 약 43,868 | 약 33 |

## 7. 총 실행 시간 기준 Top 쿼리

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

실행 결과:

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

## 8. 평균 실행 시간과 I/O 기준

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

### 트러블슈팅: PostgreSQL 17 컬럼 이름 변경

PostgreSQL 16 이하의 `blk_read_time`은 17부터 `shared_blk_read_time`으로 바뀌었습니다.

```
ERROR:  column "blk_read_time" does not exist
LINE 6:        round(blk_read_time::numeric, 1) AS read_ms,
```

실행 결과:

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

### (선택) 실습 쿼리만 걸러 보기

Supabase 내부 서비스가 주기적으로 실행하는 카탈로그 조회(calls 108, 118인 줄들)를 제외하고 보려면:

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

## 9. 결과 분석

### 요약

| | slow (`customer_id`) | fast (`order_id`) |
|---|---|---|
| 인덱스 | 없음 | PK (B-tree) |
| calls | 993 | 1,314,874 |
| total_exec_time | 59,673 ms (약 60초) | 14,319 ms (약 14초) |
| mean_exec_time | 60.09 ms | 0.01 ms |
| rows / call | 약 19.9 | 1 |
| 블록 / call | 약 15,700 | 수 블록 |

### 왜 차이가 나는가

`order_id`는 PK라 B-tree 인덱스가 있어 트리를 몇 단계 내려가 해당 행을 바로 찾습니다.
`customer_id`는 인덱스가 없어 매번 200만 행 전체를 읽으며 비교합니다(Seq Scan).

### 관찰 포인트

1. **호출 수와 부하는 비례하지 않는다.**
   slow는 호출 수가 fast의 0.08%지만 총 실행 시간은 4배 이상입니다. 서버 부하 관점에서 가장 먼저 고칠 대상은 `total_exec_time` 1위 쿼리입니다.

2. **20행을 찾으려고 테이블 전체를 읽는다.**
   (15,481,612 + 137,285) / 993 ≈ 건당 약 15,700 블록 × 8KB ≈ 123MB로, orders 테이블 전체 크기와 같습니다.
   반면 rows는 19,762 / 993 ≈ 19.9행으로 데이터 분포(200만 / 10만 = 20)와 일치합니다.

3. **hit_pct 99.1%는 "빠르다"는 뜻이 아니다.**
   대부분 shared buffers(메모리)에서 읽었다는 뜻일 뿐입니다. 읽는 블록 수 자체가 너무 많아서 느립니다. hit 비율보다 **호출당 읽은 블록 수**를 봐야 합니다.

4. **shared_blks_read는 "디스크 읽기"가 아니다.**
   137,285 블록에 717 ms, 블록당 약 5 µs입니다. 실제 디스크보다 훨씬 빠르므로 OS 페이지 캐시에서 온 것입니다.
   `shared_blks_read`는 "PostgreSQL 버퍼 밖에서 가져옴"을 의미합니다. 이 시간 측정은 `track_io_timing = on` 덕분에 가능합니다.

5. **서버 실행 시간과 클라이언트 응답 시간은 다르다.**
   fast는 서버 실행 0.01 ms인데 pgbench latency는 0.091 ms입니다. 응답 시간의 약 90%가 통신, 파싱 같은 실행 외 오버헤드입니다.
   slow는 60.09 ms 대 60.5 ms로 거의 전부가 실행 시간입니다.
   앱에서 느린데 `pg_stat_statements` 시간이 작다면 DB 밖(네트워크, 커넥션, 애플리케이션)을 의심해야 합니다.

6. **정렬 기준의 쓰임새**
   - `ORDER BY total_exec_time`: 서버 전체 부하를 가장 많이 차지하는 쿼리
   - `ORDER BY mean_exec_time`: 사용자가 체감하는 개별 느린 쿼리

## 결론

개선 대상은 queryid `4297686100477161709`입니다.

```sql
SELECT * FROM orders WHERE customer_id = $1
```

시나리오 2에서 `EXPLAIN`으로 Seq Scan을 확인하고, `customer_id`에 인덱스를 만든 뒤 같은 워크로드를 다시 실행해 이 수치들이 어떻게 바뀌는지 비교합니다.
