# 4. 행 락과 데드락

두 세션이 같은 행을 수정할 때 생기는 대기를 만들고, 원인을 찾아 해결합니다.

## 한눈에 보기

```text
세션 A: BEGIN; UPDATE ... WHERE order_id = 1;   (커밋하지 않고 쉼)
                │ 행 락을 쥐고 있음
세션 B: UPDATE ... WHERE order_id = 1;  ── 대기 (A의 트랜잭션이 끝나기를 기다림)
세션 C: mon → B의 blocked_by = {A의 pid}
```

| 상황 | 해결 방법 |
|---|---|
| 한쪽이 오래 기다림 | 기다리는 쪽 취소 `pg_cancel_backend`, 막는 쪽 종료 `pg_terminate_backend` |
| 무한정 기다리면 안 됨 | `lock_timeout` |
| 큐에서 작업을 나눠 가져가기 | `FOR UPDATE SKIP LOCKED` |
| 서로를 기다림 (데드락) | PostgreSQL이 한쪽을 자동으로 취소 |

## 4-1. 행 락 대기 만들기

**입력**

```bash
source /root/pg-handson/resume.sh
bg A <<'SQL'
BEGIN;
UPDATE orders SET amount = amount + 1 WHERE order_id = 1;
\! sleep 20
ROLLBACK;
SQL
sleep 1
bg B <<'SQL'
UPDATE orders SET amount = amount + 2 WHERE order_id = 1;
SQL
sleep 2
mon
```

**출력**

```text
Ready: supabase/postgres:17.6.1.136
 pid  | app |        state        | wait_type |  wait_event   | blocked_by |                     query                     
------+-----+---------------------+-----------+---------------+------------+-----------------------------------------------
 1167 | A   | idle in transaction | Client    | ClientRead    | {}         | UPDATE orders SET amount = amount + 1 WHERE o
 1183 | B   | active              | Lock      | transactionid | {1167}     | UPDATE orders SET amount = amount + 2 WHERE o
(2 rows)
```

**설명**

- A는 `idle in transaction`: 트랜잭션을 연 채 아무것도 하지 않고 있습니다. 쿼리 칸의 UPDATE는 **마지막으로 실행한 문장**일 뿐 지금 실행 중인 것이 아닙니다.
- B는 `Lock / transactionid`를 기다리고, `blocked_by`에 A의 pid(1167)가 있습니다.
- `pg_blocking_pids()`는 누가 막고 있는지 바로 알려 줍니다. 락 문제를 볼 때 가장 먼저 쓸 함수입니다.

## 4-2. 누가 어떤 락을 가졌나

**입력**

```bash
P <<'SQL'
SELECT a.application_name AS app, l.locktype, l.relation::regclass AS relation, l.page, l.tuple,
       l.transactionid AS xid, l.mode, l.granted
FROM pg_locks l JOIN pg_stat_activity a USING (pid)
WHERE a.application_name IN ('A','B') AND l.locktype <> 'virtualxid'
  AND (l.locktype <> 'relation' OR l.relation = 'orders'::regclass)
ORDER BY app, granted DESC, locktype;
SQL
```

**출력**

```text
 app |   locktype    | relation | page | tuple |  xid   |       mode       | granted 
-----+---------------+----------+------+-------+--------+------------------+---------
 A   | relation      | orders   |      |       |        | RowExclusiveLock | t
 A   | transactionid |          |      |       | 559428 | ExclusiveLock    | t
 B   | relation      | orders   |      |       |        | RowExclusiveLock | t
 B   | transactionid |          |      |       | 559429 | ExclusiveLock    | t
 B   | tuple         | orders   |    0 |     1 |        | ExclusiveLock    | t
 B   | transactionid |          |      |       | 559428 | ShareLock        | f
(6 rows)
```

**설명**

| 세션 | 락 | 뜻 |
|---|---|---|
| A | `transactionid 559428` ExclusiveLock | 자기 트랜잭션 번호에 대한 락. 트랜잭션이 끝날 때 풀림 |
| B | `transactionid 559428` ShareLock, **granted = f** | A의 트랜잭션이 끝나기를 기다림 |
| B | `tuple (0,1)` ExclusiveLock | 이 행을 기다리는 줄의 맨 앞자리 |

PostgreSQL은 행 락을 메모리의 락 테이블에 저장하지 않고 행 자체(`xmax`)에 기록합니다. 그래서 행을 기다리는 세션은 "그 행을 수정한 트랜잭션"이 끝나기를 기다리는 형태로 나타납니다. 두 세션이 모두 테이블에 `RowExclusiveLock`을 가진 것은 일반 UPDATE가 서로 충돌하지 않기 때문입니다.

## 4-3. 기다리는 쪽 취소하기

**입력**

```bash
P -c "SELECT application_name, pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'B'"
sleep 1
cat /tmp/pglab_B.log
mon
```

**출력**

```text
 application_name | pg_cancel_backend 
------------------+-------------------
 B                | t
(1 row)

Timing is on.
UPDATE orders SET amount = amount + 2 WHERE order_id = 1;
ERROR:  canceling statement due to user request
CONTEXT:  while updating tuple (0,1) in relation "orders"
Time: 2215.939 ms (00:02.216)
 pid  | app |        state        | wait_type | wait_event | blocked_by |                     query                     
------+-----+---------------------+-----------+------------+------------+-----------------------------------------------
 1167 | A   | idle in transaction | Client    | ClientRead | {}         | UPDATE orders SET amount = amount + 1 WHERE o
(1 row)
```

**설명**

- `pg_cancel_backend`는 **실행 중인 문장만** 취소합니다. B는 2.2초 기다리다 `canceling statement due to user request` 오류를 받고 세션은 살아 있습니다.
- 원인인 A는 그대로 남아 있습니다. 다른 세션이 오면 또 막힙니다.
- 같은 롤의 세션이거나 `pg_signal_backend` 권한이 있으면 슈퍼유저가 아니어도 실행할 수 있습니다. Supabase의 `postgres`는 이 권한이 있습니다.

## 4-4. 락을 쥔 쪽 끊기

**입력**

```bash
P -c "SELECT application_name, pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'A'"
mon
wait
cat /tmp/pglab_A.log
```

**출력**

```text
 application_name | pg_terminate_backend 
------------------+----------------------
 A                | t
(1 row)

 pid | app | state | wait_type | wait_event | blocked_by | query 
-----+-----+-------+-----------+------------+------------+-------
(0 rows)

Timing is on.
BEGIN;
BEGIN
Time: 0.273 ms
UPDATE orders SET amount = amount + 1 WHERE order_id = 1;
UPDATE 1
Time: 1.637 ms
ROLLBACK;
FATAL:  terminating connection due to administrator command
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
connection to server was lost
```

**설명**

- `pg_terminate_backend`는 **세션을 끊습니다.** A의 트랜잭션은 자동으로 롤백되고 락이 풀립니다.
- A의 psql은 쉬고 있었으므로 끊긴 것을 바로 알지 못하고, 다음 명령(`ROLLBACK`)을 보낼 때 `FATAL`을 받았습니다.
- 운영에서는 끊기 전에 그 세션이 무엇을 하던 중인지(`pg_stat_activity`의 `application_name`, `client_addr`, `xact_start`) 먼저 확인합니다. 커밋하지 않은 작업은 모두 사라집니다.

## 4-5. lock_timeout으로 오래 기다리지 않기

**입력**

```bash
bg A <<'SQL'
BEGIN;
UPDATE orders SET amount = amount + 1 WHERE order_id = 1;
\! sleep 6
ROLLBACK;
SQL
sleep 1
P <<'SQL'
\timing on
SET lock_timeout = '2s';
UPDATE orders SET amount = amount + 2 WHERE order_id = 1;
SQL
wait
```

**출력**

```text
Timing is on.
SET
Time: 0.392 ms
ERROR:  canceling statement due to lock timeout
CONTEXT:  while updating tuple (0,1) in relation "orders"
Time: 2001.650 ms (00:02.002)
```

**설명**

`lock_timeout = '2s'`이면 락을 2초 넘게 기다리지 않고 오류를 냅니다. 실행 시간이 정확히 2,001ms입니다.

애플리케이션이 락을 무한정 기다리면 연결이 쌓여 전체가 멈출 수 있습니다. 세션이나 트랜잭션 단위로 `lock_timeout`을 두고, 오류가 나면 다시 시도하게 만드는 편이 안전합니다.

## 4-6. 작업 큐: NOWAIT와 SKIP LOCKED

**입력**

```bash
P <<'SQL'
CREATE TABLE jobs (id int PRIMARY KEY, status text NOT NULL DEFAULT 'ready');
INSERT INTO jobs SELECT g FROM generate_series(1, 10) g;
SQL
bg A <<'SQL'
BEGIN;
SELECT id FROM jobs WHERE status = 'ready' ORDER BY id LIMIT 3 FOR UPDATE SKIP LOCKED;
\! sleep 5
COMMIT;
SQL
sleep 1
P <<'SQL'
SELECT id FROM jobs WHERE id = 1 FOR UPDATE NOWAIT;
SELECT id FROM jobs WHERE status = 'ready' ORDER BY id LIMIT 3 FOR UPDATE SKIP LOCKED;
SQL
wait
cat /tmp/pglab_A.log
```

**출력**

```text
CREATE TABLE
INSERT 0 10
ERROR:  could not obtain lock on row in relation "jobs"
 id 
----
  4
  5
  6
(3 rows)

Timing is on.
BEGIN;
BEGIN
Time: 0.116 ms
SELECT id FROM jobs WHERE status = 'ready' ORDER BY id LIMIT 3 FOR UPDATE SKIP LOCKED;
 id 
----
  1
  2
  3
(3 rows)

Time: 1.187 ms
COMMIT;
COMMIT
Time: 22.419 ms
```

**설명**

| 문장 | A가 1~3번 행을 잡고 있을 때 |
|---|---|
| `FOR UPDATE NOWAIT` (1번 행) | 기다리지 않고 바로 오류 |
| `FOR UPDATE SKIP LOCKED LIMIT 3` | 잠긴 1~3번을 건너뛰고 4, 5, 6번을 가져옴 |

**SKIP LOCKED는 작업 큐를 테이블로 만들 때 쓰는 방법입니다.** 여러 작업자가 동시에 같은 쿼리를 실행해도 서로 기다리지 않고 다른 행을 나눠 가져갑니다.

## 4-7. 데드락 만들기

**입력**

```bash
bg A <<'SQL'
BEGIN;
UPDATE jobs SET status = 'A' WHERE id = 1;
\! sleep 2
UPDATE jobs SET status = 'A' WHERE id = 2;
COMMIT;
SQL
sleep 1
bg B <<'SQL'
BEGIN;
UPDATE jobs SET status = 'B' WHERE id = 2;
\! sleep 3
UPDATE jobs SET status = 'B' WHERE id = 1;
COMMIT;
SQL
wait
echo '--- A'; cat /tmp/pglab_A.log
echo '--- B'; cat /tmp/pglab_B.log
P -c "SELECT * FROM jobs WHERE id <= 2 ORDER BY id"
```

**출력**

```text
--- A
Timing is on.
BEGIN;
BEGIN
Time: 0.205 ms
UPDATE jobs SET status = 'A' WHERE id = 1;
UPDATE 1
Time: 0.975 ms
UPDATE jobs SET status = 'A' WHERE id = 2;
UPDATE 1
Time: 3038.538 ms (00:03.039)
COMMIT;
COMMIT
Time: 3.200 ms
--- B
Timing is on.
BEGIN;
BEGIN
Time: 0.285 ms
UPDATE jobs SET status = 'B' WHERE id = 2;
UPDATE 1
Time: 1.913 ms
UPDATE jobs SET status = 'B' WHERE id = 1;
ERROR:  deadlock detected
DETAIL:  Process 1323 waits for ShareLock on transaction 559443; blocked by process 1314.
Process 1314 waits for ShareLock on transaction 559445; blocked by process 1323.
HINT:  See server log for query details.
CONTEXT:  while updating tuple (0,1) in relation "jobs"
Time: 1001.066 ms (00:01.001)
COMMIT;
ROLLBACK
Time: 0.349 ms
 id | status 
----+--------
  1 | A
  2 | A
(2 rows)
```

**설명**

```text
A: id=1 잠금 ──(2초)── id=2 요청 → B를 기다림
B:     id=2 잠금 ──(3초)── id=1 요청 → A를 기다림 → 1초 뒤 데드락 감지
```

- B가 기다리기 시작하고 `deadlock_timeout`(1초)이 지나자 PostgreSQL이 서로 기다리는 고리를 찾아 **B의 문장을 취소**했습니다. B의 트랜잭션은 실패 상태가 되어 `COMMIT`이 `ROLLBACK`으로 끝났습니다.
- A는 B가 롤백된 뒤 진행해 3.04초 만에 끝났고, 두 행 모두 `A`가 됐습니다.
- 데드락은 PostgreSQL이 자동으로 풀지만 한쪽 작업은 실패합니다. 여러 행을 수정할 때 **항상 같은 순서(예: id 오름차순)로** 잠그면 예방할 수 있습니다.

## 4-8. 서버 로그에 데드락이 없는 이유

**입력**

```bash
docker logs --since 2m supabase-db 2>&1 | grep -c 'deadlock detected'
A -c "SELECT name, setting, source FROM pg_settings WHERE name IN ('log_min_messages', 'log_min_error_statement')"
docker inspect -f '{{join .Args " "}}' supabase-db
```

**출력**

```text
0
          name           | setting |    source    
-------------------------+---------+--------------
 log_min_error_statement | error   | default
 log_min_messages        | fatal   | command line
(2 rows)

postgres -c config_file=/etc/postgresql/postgresql.conf -c log_min_messages=fatal
```

**설명**

- 오류 메시지는 "서버 로그에서 자세한 내용을 보라"고 했지만, 로그에 `deadlock detected`가 0줄입니다.
- 원인은 `log_min_messages = fatal`입니다. 출처가 `command line`이고, 컨테이너 실행 인자에 `-c log_min_messages=fatal`이 있습니다. Supabase는 FATAL보다 낮은 수준의 메시지를 서버 로그에 남기지 않도록 설정되어 있습니다.
- 명령줄 설정은 `ALTER SYSTEM`(`postgresql.auto.conf`)보다 우선해서, `ALTER SYSTEM`으로는 바꿀 수 없습니다.

## 4-9. 로그 설정을 바꾸고 다시 재현

**입력**

```bash
A -c "ALTER DATABASE lab SET log_min_messages = 'log'" -c "ALTER SYSTEM SET log_lock_waits = on" -c "SELECT pg_reload_conf()"
P -c "SHOW log_min_messages" -c "SHOW log_lock_waits"
P -c "UPDATE jobs SET status = 'ready' WHERE id <= 2"
since=$(date -u +%FT%TZ)
bg A <<'SQL'
BEGIN;
UPDATE jobs SET status = 'A' WHERE id = 1;
\! sleep 2
UPDATE jobs SET status = 'A' WHERE id = 2;
COMMIT;
SQL
sleep 1
bg B <<'SQL'
BEGIN;
UPDATE jobs SET status = 'B' WHERE id = 2;
\! sleep 3
UPDATE jobs SET status = 'B' WHERE id = 1;
COMMIT;
SQL
wait
grep ERROR /tmp/pglab_B.log
P -c "SELECT 1/0"
sleep 1
docker logs --since $since supabase-db 2>&1
```

**출력**

```text
ALTER DATABASE
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 log_min_messages 
------------------
 log
(1 row)

 log_lock_waits 
----------------
 on
(1 row)

UPDATE 2
ERROR:  deadlock detected
ERROR:  division by zero
[local] 2026-12-19 04:35:39.074 UTC [1372] postgres@lab LOG:  process 1372 still waiting for ShareLock on transaction 559450 after 1000.239 ms
[local] 2026-12-19 04:35:39.074 UTC [1372] postgres@lab DETAIL:  Process holding the lock: 1380. Wait queue: 1372.
[local] 2026-12-19 04:35:39.074 UTC [1372] postgres@lab CONTEXT:  while updating tuple (0,15) in relation "jobs"
[local] 2026-12-19 04:35:39.074 UTC [1372] postgres@lab STATEMENT:  UPDATE jobs SET status = 'A' WHERE id = 2;
[local] 2026-12-19 04:35:41.113 UTC [1380] postgres@lab LOG:  process 1380 detected deadlock while waiting for ShareLock on transaction 559449 after 1000.173 ms
[local] 2026-12-19 04:35:41.113 UTC [1380] postgres@lab DETAIL:  Process holding the lock: 1372. Wait queue: .
[local] 2026-12-19 04:35:41.113 UTC [1380] postgres@lab CONTEXT:  while updating tuple (0,14) in relation "jobs"
[local] 2026-12-19 04:35:41.113 UTC [1380] postgres@lab STATEMENT:  UPDATE jobs SET status = 'B' WHERE id = 1;
[local] 2026-12-19 04:35:41.113 UTC [1372] postgres@lab LOG:  process 1372 acquired ShareLock on transaction 559450 after 3039.992 ms
[local] 2026-12-19 04:35:41.113 UTC [1372] postgres@lab CONTEXT:  while updating tuple (0,15) in relation "jobs"
[local] 2026-12-19 04:35:41.113 UTC [1372] postgres@lab STATEMENT:  UPDATE jobs SET status = 'A' WHERE id = 2;
```

**설명**

- **`ALTER DATABASE ... SET`은 명령줄 설정보다 우선합니다.** 설정 우선순위가 "명령줄 < DB별 < 롤별 < 세션"이기 때문입니다. 그래서 `lab`에 새로 접속한 세션은 `log_min_messages = log`가 됩니다.
- `log_lock_waits = on`이면 락을 `deadlock_timeout`(1초) 넘게 기다릴 때 로그를 남깁니다. 로그에 세 가지가 기록됐습니다.

| 로그 | 뜻 |
|---|---|
| `still waiting for ShareLock ... after 1000 ms` | A(1372)가 1초 넘게 기다리는 중. 막고 있는 프로세스와 대기열도 나옴 |
| `detected deadlock while waiting ...` | B(1380)가 데드락을 감지함 |
| `acquired ShareLock ... after 3039 ms` | A가 3초 만에 락을 얻음 |

- 그런데 클라이언트가 받은 `ERROR: deadlock detected`와 `ERROR: division by zero`는 로그 수준을 낮춘 뒤에도 서버 로그에 나오지 않았습니다. 이 이미지에서는 ERROR 수준 메시지가 서버 로그로 나가지 않았고, 원인은 확인하지 못했습니다. **이 환경에서 락 문제를 로그로 추적하려면 `log_lock_waits`의 LOG 줄을 봐야 합니다.**

---

[이전](03-indexes.md) | [목차](README.md) | [다음](05-ddl-locks.md)
