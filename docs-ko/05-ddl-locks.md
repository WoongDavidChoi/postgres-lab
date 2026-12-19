# 5. DDL 락과 운영 설정

ALTER TABLE과 CREATE INDEX가 만드는 대기를 보고, 운영에서 쓰는 보호 설정을 확인합니다.

## 한눈에 보기

```text
A: SELECT (트랜잭션을 연 채 쉼)  AccessShareLock         보유
B: ALTER TABLE                    AccessExclusiveLock     대기 ← A
C: SELECT                         AccessShareLock         대기 ← B   (A와는 충돌하지 않는데도!)
```

| 작업 | 테이블에 거는 락 | 일반 SELECT | 일반 UPDATE |
|---|---|---|---|
| 대부분의 `ALTER TABLE` | AccessExclusiveLock | 막음 | 막음 |
| `CREATE INDEX` | ShareLock | 허용 | **막음** |
| `CREATE INDEX CONCURRENTLY` | ShareUpdateExclusiveLock | 허용 | 허용 |
| `VACUUM FULL` | AccessExclusiveLock | 막음 | 막음 |

## 5-1. ALTER TABLE이 만드는 대기열

**입력**

```bash
bg A <<'SQL'
BEGIN;
SELECT count(*) FROM orders WHERE order_id <= 10;
\! sleep 10
COMMIT;
SQL
sleep 1
bg B <<'SQL'
ALTER TABLE orders ADD COLUMN note text;
SQL
sleep 1
bg C <<'SQL'
SELECT order_id, status FROM orders WHERE order_id = 2;
SQL
sleep 2
mon
P -c "SELECT a.application_name AS app, l.mode, l.granted FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'orders'::regclass AND a.application_name IN ('A','B','C') ORDER BY app"
```

**출력**

```text
 pid  | app |        state        | wait_type | wait_event | blocked_by |                     query                     
------+-----+---------------------+-----------+------------+------------+-----------------------------------------------
 1402 | A   | idle in transaction | Client    | ClientRead | {}         | SELECT count(*) FROM orders WHERE order_id <=
 1410 | B   | active              | Lock      | relation   | {1402}     | ALTER TABLE orders ADD COLUMN note text;
 1417 | C   | active              | Lock      | relation   | {1410}     | SELECT order_id, status FROM orders WHERE ord
(3 rows)

 app |        mode         | granted 
-----+---------------------+---------
 A   | AccessShareLock     | t
 B   | AccessExclusiveLock | f
 C   | AccessShareLock     | f
(3 rows)
```

**설명**

- A는 SELECT 한 번 뒤 트랜잭션을 연 채 쉬고 있어서 `AccessShareLock`을 계속 쥐고 있습니다.
- B의 `ALTER TABLE`은 `AccessExclusiveLock`이 필요해서 A를 기다립니다.
- **C는 평범한 SELECT인데 B 뒤에서 기다립니다**(`blocked_by = {B}`). A와 C는 서로 충돌하지 않지만, 락은 들어온 순서대로 주기 때문에 B를 앞질러 갈 수 없습니다.
- 운영에서는 "컬럼 하나 추가했을 뿐인데 사이트 전체가 멈췄다"는 형태로 나타나는, 가장 위험한 패턴입니다.

## 5-2. 대기열이 풀린 뒤 결과

**입력**

```bash
wait
echo '--- B'; cat /tmp/pglab_B.log
echo '--- C'; cat /tmp/pglab_C.log
```

**출력**

```text
--- B
Timing is on.
ALTER TABLE orders ADD COLUMN note text;
ALTER TABLE
Time: 9016.085 ms (00:09.016)
--- C
Timing is on.
SELECT order_id, status FROM orders WHERE order_id = 2;
 order_id | status 
----------+--------
        2 | DONE
(1 row)

Time: 7990.602 ms (00:07.991)
```

**설명**

- A가 커밋하자 B가 9초 만에 끝났고, C도 8초 만에 결과를 받았습니다.
- 컬럼 추가 자체는 순식간에 끝나는 작업입니다. 시간은 모두 기다리는 데 썼습니다.

## 5-3. DDL에 lock_timeout 걸기

**입력**

```bash
bg A <<'SQL'
BEGIN;
SELECT count(*) FROM orders WHERE order_id <= 10;
\! sleep 8
COMMIT;
SQL
sleep 1
P <<'SQL'
\timing on
SET lock_timeout = '2s';
ALTER TABLE orders DROP COLUMN note;
SQL
P <<'SQL'
\timing on
SELECT order_id, status FROM orders WHERE order_id = 2;
SQL
wait
P -c "ALTER TABLE orders DROP COLUMN note"
```

**출력**

```text
Timing is on.
SET
Time: 0.312 ms
ERROR:  canceling statement due to lock timeout
Time: 2000.649 ms (00:02.001)
Timing is on.
 order_id | status 
----------+--------
        2 | DONE
(1 row)

Time: 1.046 ms
ALTER TABLE
```

**설명**

- DDL에 `lock_timeout = '2s'`를 걸면 2초 뒤 포기합니다. 그동안 뒤에 줄을 선 세션도 2초만 기다리면 됩니다.
- 포기한 뒤 실행한 SELECT는 1ms 만에 끝났습니다. A가 아직 열려 있었지만 SELECT끼리는 충돌하지 않습니다.
- A가 끝난 뒤 다시 실행한 `ALTER TABLE`은 성공했습니다. 운영에서는 **짧은 `lock_timeout`을 걸고 성공할 때까지 몇 번 다시 시도**하는 방식으로 DDL을 적용합니다.

## 5-4. CREATE INDEX는 쓰기를 막는다

**입력**

```bash
bg B <<'SQL'
SET maintenance_work_mem = '1MB';
SET max_parallel_maintenance_workers = 0;
CREATE INDEX idx_orders_md5 ON orders (md5(order_id::text));
SQL
sleep 1
P -c "SELECT a.application_name AS app, l.mode, l.granted FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'orders'::regclass AND a.application_name = 'B'"
P <<'SQL'
\timing on
UPDATE orders SET status = status WHERE order_id = 3;
SQL
wait
cat /tmp/pglab_B.log
```

**출력**

```text
 app |   mode    | granted 
-----+-----------+---------
 B   | ShareLock | t
(1 row)

Timing is on.
UPDATE 1
Time: 3638.347 ms (00:03.638)
Timing is on.
SET maintenance_work_mem = '1MB';
SET
Time: 0.293 ms
SET max_parallel_maintenance_workers = 0;
SET
Time: 0.142 ms
CREATE INDEX idx_orders_md5 ON orders (md5(order_id::text));
CREATE INDEX
Time: 4728.790 ms (00:04.729)
```

**설명**

- 비교를 위해 인덱스 생성이 오래 걸리도록 계산이 무거운 표현식(`md5(order_id::text)`)을 쓰고 메모리와 병렬 작업자를 줄였습니다. 생성에 4.7초가 걸렸습니다.
- `CREATE INDEX`는 `ShareLock`을 쥡니다. SELECT는 허용하지만 INSERT, UPDATE, DELETE를 막습니다.
- 한 건짜리 UPDATE가 3.6초 동안 기다렸습니다. 인덱스가 끝날 때까지 쓰기가 모두 멈춘다는 뜻입니다.

## 5-5. CREATE INDEX CONCURRENTLY는 쓰기를 막지 않는다

**입력**

```bash
P -c "DROP INDEX idx_orders_md5"
bg B <<'SQL'
SET maintenance_work_mem = '1MB';
SET max_parallel_maintenance_workers = 0;
CREATE INDEX CONCURRENTLY idx_orders_md5 ON orders (md5(order_id::text));
SQL
sleep 1
P -c "SELECT a.application_name AS app, l.mode, l.granted FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'orders'::regclass AND a.application_name = 'B'"
P <<'SQL'
\timing on
UPDATE orders SET status = status WHERE order_id = 3;
SQL
wait
cat /tmp/pglab_B.log
```

**출력**

```text
DROP INDEX
 app |           mode           | granted 
-----+--------------------------+---------
 B   | ShareUpdateExclusiveLock | t
(1 row)

Timing is on.
UPDATE 1
Time: 2.166 ms
Timing is on.
SET maintenance_work_mem = '1MB';
SET
Time: 0.606 ms
SET max_parallel_maintenance_workers = 0;
SET
Time: 0.281 ms
CREATE INDEX CONCURRENTLY idx_orders_md5 ON orders (md5(order_id::text));
CREATE INDEX
Time: 5105.857 ms (00:05.106)
```

**설명**

- `CONCURRENTLY`는 `ShareUpdateExclusiveLock`을 쥡니다. 같은 UPDATE가 2.2ms 만에 끝났습니다.
- 대신 테이블을 두 번 훑고 진행 중인 트랜잭션이 끝나기를 기다리므로 더 오래 걸립니다(5.1초 대 4.7초).
- 트랜잭션 블록(`BEGIN ... COMMIT`) 안에서는 실행할 수 없습니다. 중간에 실패하면 `INVALID` 상태의 인덱스가 남으므로 지우고 다시 만들어야 합니다.
- 운영 중인 테이블에는 `CREATE INDEX CONCURRENTLY`를 씁니다.

## 5-6. 트랜잭션을 열어 둔 채 쉬는 세션 끊기

**입력**

```bash
P <<'SQL'
SET idle_in_transaction_session_timeout = '3s';
BEGIN;
SELECT count(*) FROM jobs;
\! sleep 5
SELECT count(*) FROM jobs;
SQL
docker logs --since 30s supabase-db 2>&1 | grep -i 'idle-in-transaction'
```

**출력**

```text
SET
BEGIN
 count 
-------
    10
(1 row)

FATAL:  terminating connection due to idle-in-transaction timeout
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
connection to server was lost
[local] 2026-12-19 04:36:14.186 UTC [1558] postgres@lab FATAL:  terminating connection due to idle-in-transaction timeout
```

**설명**

- `idle_in_transaction_session_timeout = '3s'`이면 트랜잭션을 연 채 3초 넘게 쉬는 세션을 서버가 끊습니다. 5초를 쉰 뒤 보낸 두 번째 SELECT가 실패했습니다.
- FATAL 수준이라 4-8의 로그 설정에서도 서버 로그에 남았습니다.
- 4장과 5장의 문제는 대부분 이런 세션이 원인이었습니다. 운영 DB에는 이 값을 수 분 단위로 걸어 두는 것을 권장합니다. Supabase도 `supabase_auth_admin` 롤에 60초로 걸어 두었습니다.

## 5-7. 정리

**입력**

```bash
P -c "DROP TABLE jobs" -c "DROP INDEX idx_orders_md5" -c "SELECT order_id, amount FROM orders WHERE order_id = 1"
```

**출력**

```text
DROP TABLE
DROP INDEX
 order_id | amount 
----------+--------
        1 | 936.60
(1 row)
```

**설명**

실습용 테이블과 인덱스를 지웠습니다. 4장의 UPDATE는 모두 롤백되거나 취소돼서 `order_id = 1`의 `amount`는 처음 값 그대로입니다.

---

[이전](04-row-locks.md) | [목차](README.md) | [다음](06-mvcc.md)
