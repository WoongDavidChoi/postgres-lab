# 1. pg_stat_statements

부하를 준 뒤 가장 많은 시간을 쓰는 쿼리를 찾습니다.

## 한눈에 보기

```text
pgbench 15초 × 2                    pg_stat_statements
 fast.sql: WHERE order_id = ?   ─┐   쿼리 모양별로 묶어서 누적
 slow.sql: WHERE customer_id = ? ─┴─▶ calls, total/mean 시간, 읽은 블록 수
```

| 쿼리 | 호출 수 | 평균 | 전체 시간 중 비율 |
|---|---|---|---|
| `WHERE customer_id = $1` (인덱스 없음) | 515 | 115.77ms | 89.7% |
| `WHERE order_id = $1` (기본 키) | 654,059 | 0.01ms | 10.3% |

## 1-1. 확장이 로드되었는지 확인

**입력**

```bash
A -c "SHOW shared_preload_libraries"
A -c "SELECT name, setting, context FROM pg_settings WHERE name IN ('pg_stat_statements.max','pg_stat_statements.track','track_io_timing') ORDER BY 1"
```

**출력**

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

**설명**

- `pg_stat_statements`가 `shared_preload_libraries`에 들어 있어서 바로 쓸 수 있습니다. 이 값은 서버 시작 때만 읽히므로, 일반 PostgreSQL에서 새로 넣었다면 재시작해야 합니다.
- `pg_stat_statements.max` = 5000: 쿼리 모양을 최대 5,000개까지 기억합니다.
- `track = top`: 함수 안에서 실행된 쿼리는 빼고 클라이언트가 보낸 쿼리만 셉니다.
- `track_io_timing`이 꺼져 있어서 디스크 읽기 시간이 기록되지 않습니다. 다음 단계에서 켭니다.

## 1-2. I/O 시간 측정 켜기

**입력**

```bash
A -c "ALTER SYSTEM SET track_io_timing = on" -c "SELECT pg_reload_conf()"
P -c "SHOW track_io_timing"
```

**출력**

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

**설명**

`context`가 `superuser`인 설정은 재시작 없이 reload(`pg_reload_conf()`)로 적용됩니다. `ALTER SYSTEM`은 데이터 디렉터리의 `postgresql.auto.conf`에 값을 씁니다.

`track_io_timing`을 켜면 시간을 잴 때마다 시스템 시계를 읽습니다. 대부분의 리눅스에서는 부담이 작지만, 운영 서버에서는 `pg_test_timing`으로 먼저 확인하는 것이 좋습니다.

## 1-3. 부하용 쿼리 파일 만들기

**입력**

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

**출력**

```text
==> /tmp/fast.sql <==
\set id random(1, 2000000)
SELECT * FROM orders WHERE order_id = :id;

==> /tmp/slow.sql <==
\set c random(1, 100000)
SELECT * FROM orders WHERE customer_id = :c;
```

**설명**

- `fast.sql`: 기본 키로 한 건을 찾습니다.
- `slow.sql`: 인덱스가 없는 `customer_id`로 찾습니다.
- `\set ... random()`은 pgbench가 실행할 때마다 새 값을 넣는 변수입니다.

## 1-4. 통계를 비우고 부하 실행

**입력**

```bash
A -c "SELECT pg_stat_statements_reset()"
X pgbench -n -U postgres -d lab -f /tmp/fast.sql -c 4 -T 15 2>&1 | grep -E 'transactions actually|latency average|tps'
X pgbench -n -U postgres -d lab -f /tmp/slow.sql -c 4 -T 15 2>&1 | grep -E 'transactions actually|latency average|tps'
```

**출력**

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

**설명**

| 부하 | 처리한 트랜잭션 | 평균 지연 | 초당 처리량 |
|---|---|---|---|
| fast (기본 키) | 654,059 | 0.092ms | 43,655 |
| slow (인덱스 없음) | 515 | 116.791ms | 34 |

같은 15초, 같은 4개 연결인데 처리량이 약 1,270배 차이 납니다. 문제가 slow 쪽이라는 것은 여기서도 보이지만, 운영에서는 이렇게 쿼리를 나눠 돌려 볼 수 없습니다. 그래서 다음 단계처럼 통계로 찾습니다.

## 1-5. 총 실행 시간이 큰 쿼리 찾기

**입력**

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

**출력**

```text
                    query                    | calls  | total_ms | mean_ms | pct  
---------------------------------------------+--------+----------+---------+------
 SELECT * FROM orders WHERE customer_id = $1 |    515 |    59624 |  115.77 | 89.7
 SELECT * FROM orders WHERE order_id = $1    | 654059 |     6838 |    0.01 | 10.3
 SELECT pg_stat_statements_reset()           |      1 |        0 |    0.49 |  0.0
(3 rows)
```

**설명**

- **총 실행 시간(`total_ms`)으로 정렬하는 것이 핵심입니다.** 호출 수로 정렬하면 `order_id` 쿼리가 맨 위에 오지만, 실제로 서버 시간의 89.7%를 쓴 것은 호출이 515번뿐인 `customer_id` 쿼리입니다.
- 쿼리의 상수는 `$1`로 바뀌어 같은 모양끼리 묶입니다. 그래서 `customer_id = 1`과 `customer_id = 2`가 한 줄로 합쳐집니다.

## 1-6. 한 번 실행할 때 읽는 양 비교

**입력**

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

**출력**

```text
                    query                    | rows_per_call | blocks_per_call | hit_pct | read_ms_total 
---------------------------------------------+---------------+-----------------+---------+---------------
 SELECT * FROM orders WHERE customer_id = $1 |            19 |           15059 |    98.4 |         804.5
 SELECT * FROM orders WHERE order_id = $1    |             1 |               4 |    92.9 |        1058.9
(2 rows)
```

**설명**

| 쿼리 | 한 번에 돌려주는 행 | 한 번에 읽는 블록 |
|---|---|---|
| `customer_id` | 19 | 15,059 |
| `order_id` | 1 | 4 |

- `customer_id` 쿼리는 행 19개(평균 20개를 정수로 나눈 값)를 얻으려고 블록 15,059개를 읽습니다. 이 숫자는 2-2에서 볼 테이블 전체 페이지 수와 같습니다. 즉 **매번 테이블 전체를 읽고 있습니다.**
- 두 쿼리 모두 `hit_pct`가 90% 이상입니다. 테이블이 메모리(OS 캐시 포함)에 거의 다 올라와 있어서, 느린 이유는 디스크가 아니라 읽는 양입니다.
- `read_ms_total`은 누적 값이라 호출이 많은 `order_id` 쪽이 더 큽니다. 한 번당 시간이 아니라는 점에 주의하세요.

---

[이전](00-setup.md) | [목차](README.md) | [다음](02-explain.md)
