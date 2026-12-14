# 시나리오 3: 락 경합 재현과 분석

세션 여러 개를 동시에 열어 락 대기를 일부러 만들고, `pg_stat_activity`와 `pg_locks`로 **누가 누구를 막고 있는지** 찾아 해결합니다.
행 락 대기, 블로커 취소와 종료, `lock_timeout`, `FOR UPDATE NOWAIT / SKIP LOCKED`, 데드락, DDL이 만드는 락 대기열, `CREATE INDEX`의 락, `idle in transaction` 자동 종료, 락 대기 로그까지 차례로 확인합니다.

## 실습 환경

| 항목 | 값 |
|---|---|
| PostgreSQL | 17.6 |
| 실행 방식 | 로컬 Docker로 띄운 Supabase PostgreSQL 컨테이너 (`supabase-db`) |
| 슈퍼유저 | `supabase_admin` |
| 실습 사용자 | `postgres` (`orders` 테이블 소유자) |
| 실습 DB | `lab` |
| 테이블 | `orders` (200만 행, 시나리오 2에서 만든 `idx_orders_customer_id` 포함) |

> **이번 시나리오의 원칙**
> 데이터를 바꾸지 않도록 실험이 끝나면 대부분 `ROLLBACK` 합니다.
> 모든 세션을 `postgres`로 접속합니다. 같은 롤의 세션이라 `pg_cancel_backend` / `pg_terminate_backend`를 슈퍼유저 없이 쓸 수 있습니다.

---

## 0. 터미널 준비와 모니터링 쿼리

| 터미널 | 역할 | application_name |
|---|---|---|
| A | 락을 잡는 세션 | `A` |
| B | 락을 기다리는 세션 | `B` |
| C | 모니터링, 관리 명령 | `C` |
| D | 6번에서만 사용 | `D` |

```bash
docker exec -it <container> bash
psql -U postgres -d lab
```

```sql
SET application_name = 'A';   -- 터미널마다 A / B / C / D
```

> **핵심 개념: 자동 커밋**
> psql은 기본이 자동 커밋이라 문장 하나가 끝나면 락도 바로 풀립니다.
> 락을 붙잡아 두려면 `BEGIN`으로 트랜잭션을 열고 `COMMIT`/`ROLLBACK`을 하지 않은 상태로 둡니다.
> 프롬프트가 `lab=*>`이면 트랜잭션이 열려 있고, `lab=!>`이면 오류로 abort된 트랜잭션입니다.

### 모니터링 쿼리 두 개를 2초마다 함께 반복하기

`\watch`는 **마지막으로 보낸 쿼리 하나만** 반복합니다. 두 쿼리를 `;`로 나눠 실행하고 `\watch 2`를 하면 두 번째 쿼리만 반복됩니다.
첫 번째 쿼리 끝을 **`\;`** 로 쓰면 psql이 두 쿼리를 하나로 묶어 한 번에 보내고, `\watch`가 둘 다 반복합니다. (PostgreSQL 15 이상의 psql은 두 결과를 모두 출력합니다.)

```sql
SELECT pid,
       application_name           AS app,
       state,
       wait_event_type,
       wait_event,
       pg_blocking_pids(pid)      AS blocked_by,
       now() - xact_start         AS xact_age,
       left(query, 60)            AS query
FROM pg_stat_activity
WHERE datname = 'lab'
  AND pid <> pg_backend_pid()
ORDER BY pid \;
SELECT l.pid,
       a.application_name  AS app,
       l.locktype,
       l.relation::regclass AS rel,
       l.mode,
       l.granted,
       l.transactionid,
       l.virtualxid
FROM pg_locks l
JOIN pg_stat_activity a USING (pid)
WHERE a.datname = 'lab'
  AND l.pid <> pg_backend_pid()
ORDER BY l.pid, l.granted DESC
\watch 2
```

- `\;`로 묶인 두 쿼리는 한 요청으로 전송되어 **하나의 암묵적 트랜잭션**으로 실행되고 끝에서 커밋됩니다. 조회만 하므로 문제없고, 두 결과가 같은 시점 기준이라 오히려 비교하기 좋습니다.
- 멈출 때는 `Ctrl+C`를 누릅니다.

> **팁: 매번 붙여넣기 귀찮다면**
> 위 블록에서 마지막 `\watch 2` 줄을 뺀 내용을 컨테이너의 `/tmp/mon.sql`로 저장합니다.
> 그다음 psql에서 `\i /tmp/mon.sql`로 한 번 실행한 뒤 `\watch 2`를 입력합니다.

| 컬럼 | 의미 |
|---|---|
| `state` | `active`(실행 중), `idle`(대기), `idle in transaction`(트랜잭션을 연 채 놀고 있음) |
| `wait_event_type = 'Lock'` | 락을 기다리는 중 |
| `pg_blocking_pids(pid)` | 이 세션을 막고 있는 pid 배열 |
| `query` | `idle` 세션에서는 **마지막으로 실행한** 쿼리 |
| `granted` | `t`(true) 락 획득, `f`(false) 요청했지만 대기 중 |

> **실무 팁:** 보통은 첫 번째 쿼리(`blocked_by`, `xact_age`)로 누가 누구를 얼마나 막는지부터 봅니다. 두 번째 쿼리(`pg_locks`)는 행 락인지 테이블 락인지 등 원인을 자세히 볼 때 씁니다.

---

## 1. 행 락 대기 재현

```sql
-- 터미널 A
BEGIN;
UPDATE orders SET status = 'PAID' WHERE order_id = 1;
-- COMMIT 하지 않고 그대로 둡니다
```

실행 결과:

```
BEGIN
Time: 0.437 ms
UPDATE 1
Time: 2.927 ms
```

### B 실행 전: A가 가진 락

```
  pid   | app  |        state        | wait_event_type | wait_event | blocked_by |    xact_age     |                         query
--------+------+---------------------+-----------------+------------+------------+-----------------+-------------------------------------------------------
 623205 | A    | idle in transaction | Client          | ClientRead | {}         | 00:00:22.051202 | UPDATE orders SET status = 'PAID' WHERE order_id = 1;
 628101 | B    | idle                | Client          | ClientRead | {}         |                 | SET application_name = 'B';

  pid   | app |   locktype    |          rel           |       mode       | granted | transactionid | virtualxid
--------+-----+---------------+------------------------+------------------+---------+---------------+------------
 623205 | A   | relation      | idx_orders_customer_id | RowExclusiveLock | t       |               |
 623205 | A   | relation      | orders_pkey            | RowExclusiveLock | t       |               |
 623205 | A   | relation      | orders                 | RowExclusiveLock | t       |               |
 623205 | A   | virtualxid    |                        | ExclusiveLock    | t       |               | 87/1561
 623205 | A   | transactionid |                        | ExclusiveLock    | t       |        125547 |
```

(이전 시나리오에서 열어 둔 idle psql 세션 두 개는 생략)

- A는 `idle in transaction`: 아무것도 하지 않으면서 트랜잭션만 열어 두고 있습니다.
- `transactionid 125547` / `ExclusiveLock`: A의 실제 트랜잭션 ID입니다. 첫 데이터 변경 시점에 발급되며, 다른 세션이 A를 기다릴 때 이 락을 대상으로 기다립니다.
- `virtualxid`: 모든 트랜잭션이 시작할 때 받는 가상 ID입니다.
- UPDATE는 테이블뿐 아니라 **인덱스에도** `RowExclusiveLock`을 잡습니다.
- `order_id = 1` 행에 대한 락은 목록에 **없습니다.** 행 락은 공유 메모리의 락 테이블이 아니라 행 헤더의 `xmax`에 기록되기 때문입니다. 그래서 수백만 행을 수정해도 락 메모리가 넘치지 않습니다.

### B 실행: 대기 발생

```sql
-- 터미널 B
UPDATE orders SET status = 'CANCELLED' WHERE order_id = 1;
-- 결과 없이 멈춤
```

터미널 C:

```
  pid   | app  |        state        | wait_event_type |  wait_event   | blocked_by |    xact_age     |                           query
--------+------+---------------------+-----------------+---------------+------------+-----------------+------------------------------------------------------------
 623205 | A    | idle in transaction | Client          | ClientRead    | {}         | 00:00:46.051049 | UPDATE orders SET status = 'PAID' WHERE order_id = 1;
 628101 | B    | active              | Lock            | transactionid | {623205}   | 00:00:11.325075 | UPDATE orders SET status = 'CANCELLED' WHERE order_id = 1;

  pid   | app |   locktype    |          rel           |       mode       | granted | transactionid | virtualxid
--------+-----+---------------+------------------------+------------------+---------+---------------+------------
 623205 | A   | relation      | idx_orders_customer_id | RowExclusiveLock | t       |               |
 623205 | A   | relation      | orders_pkey            | RowExclusiveLock | t       |               |
 623205 | A   | relation      | orders                 | RowExclusiveLock | t       |               |
 623205 | A   | virtualxid    |                        | ExclusiveLock    | t       |               | 87/1561
 623205 | A   | transactionid |                        | ExclusiveLock    | t       |        125547 |
 628101 | B   | tuple         | orders                 | ExclusiveLock    | t       |               |
 628101 | B   | relation      | orders                 | RowExclusiveLock | t       |               |
 628101 | B   | virtualxid    |                        | ExclusiveLock    | t       |               | 96/2321
 628101 | B   | relation      | orders_pkey            | RowExclusiveLock | t       |               |
 628101 | B   | transactionid |                        | ExclusiveLock    | t       |        125555 |
 628101 | B   | relation      | idx_orders_customer_id | RowExclusiveLock | t       |               |
 628101 | B   | transactionid |                        | ShareLock        | f       |        125547 |
(12 rows)
```

**핵심은 마지막 줄입니다.**

```
628101 | B | transactionid | ShareLock | f | 125547
```

B가 **A의 트랜잭션 125547**에 `ShareLock`을 요청했지만 받지 못했습니다(`granted = f`). "A의 트랜잭션이 끝날 때까지 기다린다"는 뜻이고, 첫 번째 결과의 `wait_event = transactionid`, `blocked_by = {623205}`와 일치합니다.

| 관찰 | 설명 |
|---|---|
| 왜 UPDATE인데 `ShareLock`? | B가 행을 고치기 위한 락은 따로 있습니다(테이블 `RowExclusiveLock`, 행 `tuple` 락). 트랜잭션 ID에 거는 `ShareLock`은 "그 트랜잭션이 끝나기를 기다린다"는 장치입니다. 기다리는 쪽이 여러 명일 수 있어 서로 충돌하지 않는 Share 모드를 쓰고, 주인의 `ExclusiveLock`과만 충돌합니다. |
| `tuple` / `ExclusiveLock` (t) | B가 이 행의 **대기열 맨 앞**에 섰다는 표시입니다. 세 번째 세션이 같은 행을 수정하려 하면 이 tuple 락을 기다리며 B 뒤에 섭니다. tuple 락은 대기가 생겼을 때만 락 테이블에 들어갑니다. |
| B도 transactionid 125555 보유 | UPDATE 처리 코드가 행을 고치기 전에 자기 트랜잭션 ID부터 확보하기 때문입니다. 트랜잭션 ID를 가진 세션은 모두 자기 ID에 `ExclusiveLock`을 겁니다. |
| 125547 → 125555 | 그 사이 다른 세션(Supabase 백그라운드 작업 등)이 트랜잭션 ID를 썼습니다. |
| relation 락은 모두 `t` | 테이블 수준에서는 서로 충돌하지 않습니다. 충돌은 행 하나에서만 일어납니다. |

> **행 락 대기 판별법:** 대기 중인 줄의 `locktype = transactionid`, `granted = f`이고 기다리는 세션이 `tuple` 락을 들고 있으면 행 하나를 두고 다투는 상황입니다. 그 `transactionid`를 `ExclusiveLock`으로 쥔 세션이 블로커입니다.
> 테이블 락 대기라면 `locktype = relation`, `granted = f`로 나옵니다 (6번 참조).

### 해결

```sql
-- 터미널 A
ROLLBACK;
```

B의 UPDATE가 즉시 `UPDATE 1`로 끝납니다. B는 자동 커밋이므로 `order_id = 1`은 `CANCELLED`로 저장됩니다.

---

## 2. 블로커 강제로 끊기

1번 상황을 다시 만듭니다.

```sql
-- 터미널 A
BEGIN;
UPDATE orders SET status = 'PAID' WHERE order_id = 1;
```

```sql
-- 터미널 B
UPDATE orders SET status = 'CANCELLED' WHERE order_id = 1;   -- 대기
```

### 2-1. 대기하는 쪽 취소: `pg_cancel_backend`

```sql
SELECT pg_cancel_backend(628101);   -- B의 pid
```

```
 pg_cancel_backend
-------------------
 t
(1 row)
```

B 화면:

```
ERROR:  canceling statement due to user request
CONTEXT:  while updating tuple (15728,101) in relation "orders"
Time: 40035.026 ms (00:40.035)
lab=>
```

- B는 40초 동안 기다리다 취소됐습니다. **문장만 취소**되고 세션은 살아 있습니다.
- `tuple (15728,101)`: 기다리던 행의 물리적 위치(ctid)로, 15728번 페이지(8 KB 블록)의 101번 슬롯입니다.

```sql
SELECT ctid, order_id, status FROM orders WHERE order_id = 1;
```

- A의 락은 그대로입니다 (A 프롬프트가 `lab=*>`).

> **참고:** 실습에서는 `pg_cancel_backend`를 터미널 A(블로커 자신)에서 실행했지만 결과는 같습니다. 같은 `postgres` 롤의 세션이면 어디서든 취소할 수 있습니다. 다만 역할이 섞이지 않도록 관리 명령은 터미널 C에서 실행하는 것을 권장합니다.

### 2-2. 블로커 종료: `pg_terminate_backend`

B에서 UPDATE를 다시 실행해 대기시킨 뒤:

```sql
SELECT pg_terminate_backend(623205);   -- A의 pid
```

실행 결과 (터미널 A에서 실행해 A가 스스로를 종료):

```
FATAL:  terminating connection due to administrator command
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
The connection to the server was lost. Attempting reset: Succeeded.
Time: 28.264 ms
```

- 서버가 A의 백엔드 프로세스만 종료했습니다. "terminated abnormally"는 psql의 일반 메시지이며 서버가 죽은 것이 아닙니다.
- A의 열린 트랜잭션은 **자동으로 롤백**되고, 락이 풀려 B의 UPDATE가 끝납니다.
- `Attempting reset: Succeeded.`: psql이 자동 재접속했습니다. **새 세션**이라 pid가 바뀌고 `application_name`도 기본값 `psql`로 돌아갑니다. (이후 출력에서 A가 `629892 | psql`로 보이는 이유)

> **주의:** `pg_cancel_backend`는 `idle in transaction` 세션에는 효과가 없습니다. 실행 중인 문장이 없기 때문입니다. 놀고 있는 블로커는 `pg_terminate_backend`로 끊어야 합니다.

---

## 3. lock_timeout: 무한정 기다리지 않기

```sql
-- 터미널 A
BEGIN;
UPDATE orders SET status = 'PAID' WHERE order_id = 1;
```

```sql
-- 터미널 B
SET lock_timeout = '3s';
UPDATE orders SET status = 'CANCELLED' WHERE order_id = 1;
```

실행 결과:

```
SET
Time: 0.402 ms
ERROR:  canceling statement due to lock timeout
CONTEXT:  while updating tuple (15728,103) in relation "orders"
Time: 3000.891 ms (00:03.001)
```

- 정확히 3초 후 B가 스스로 포기했습니다.
- 수동 취소는 `user request`, 타임아웃은 `lock timeout`으로 원인이 구분됩니다.
- **ctid가 101에서 103으로 바뀌었습니다.** PostgreSQL의 UPDATE는 행을 그 자리에서 고치지 않고 **새 버전을 만들고 옛 버전은 죽은 튜플로 남깁니다.** 앞의 UPDATE들이 같은 페이지의 다음 슬롯에 새 버전을 만든 결과입니다. (시나리오 5 VACUUM과 연결)

| 설정 | 의미 |
|---|---|
| `lock_timeout` | 락을 기다리는 시간만 제한. **0(기본값)은 타임아웃 없음, 즉 무한 대기** |
| `statement_timeout` | 문장 전체 실행 시간 제한 (락 대기 포함) |

정리:

```sql
-- 터미널 B
RESET lock_timeout;    -- SET은 그 세션에만 적용되므로 되돌림
-- 터미널 A
ROLLBACK;
```

---

## 4. SELECT ... FOR UPDATE / NOWAIT / SKIP LOCKED

`FOR UPDATE`는 읽은 값을 바탕으로 곧 그 행을 고칠 때, 그 사이 다른 세션이 바꾸지 못하게 잠그는 용도입니다. (예: 잔액을 읽고 차감, 재고를 확인하고 감소)

### 4-1. FOR UPDATE

```sql
-- 터미널 A
BEGIN;
SELECT order_id, status FROM orders WHERE order_id = 2 FOR UPDATE;
```

```sql
-- 터미널 B
SELECT order_id, status FROM orders WHERE order_id = 2;              -- 바로 나옴
SELECT order_id, status FROM orders WHERE order_id = 2 FOR UPDATE;   -- 대기
```

실행 결과:

```
 order_id | status
----------+--------
        2 | PAID
(1 row)

Time: 0.853 ms
                         ← 두 번째 SELECT는 결과 없이 대기
```

- **일반 SELECT는 행 락을 기다리지 않습니다.** 자기 스냅샷에 보이는 버전을 읽습니다. 읽기와 쓰기가 서로 막지 않는 것이 MVCC의 핵심입니다.
- `FOR UPDATE`는 UPDATE와 같은 행 락을 요청하므로 대기합니다. 이때 테이블 수준 락은 `RowExclusiveLock`보다 한 단계 약한 **`RowShareLock`** 입니다.

B에서 `Ctrl+C`로 취소합니다.

### 4-2. NOWAIT

```sql
-- 터미널 B
SELECT order_id FROM orders WHERE order_id = 2 FOR UPDATE NOWAIT;
```

```
ERROR:  could not obtain lock on row in relation "orders"
Time: 0.878 ms
```

- 기다리지 않고 즉시 실패합니다. 오류 메시지도 `lock timeout`과 달라, 애플리케이션이 "다른 사람이 처리 중"인 상황을 바로 구분할 수 있습니다.
- `lock_timeout = 0`은 무한 대기이므로 NOWAIT와 다릅니다. 가장 가까운 설정은 `lock_timeout = '1ms'` 같은 아주 짧은 값입니다.

### 4-3. SKIP LOCKED (작업 큐 패턴)

```sql
-- 터미널 A
ROLLBACK;
BEGIN;
SELECT order_id FROM orders
WHERE status = 'NEW'
ORDER BY order_id
LIMIT 3
FOR UPDATE SKIP LOCKED;
```

```
 order_id
----------
        3
        4
       14
(3 rows)
```

```sql
-- 터미널 B
BEGIN;
SELECT order_id FROM orders
WHERE status = 'NEW'
ORDER BY order_id
LIMIT 3
FOR UPDATE SKIP LOCKED;
```

```
 order_id
----------
       27
       32
       33
(3 rows)

Time: 0.972 ms
```

| 워커 | 받은 행 | 대기 |
|---|---|---|
| A | 3, 4, 14 | 없음 |
| B | 27, 32, 33 | 없음 (잠긴 행은 건너뜀) |

- 중간 번호가 빠진 것은 status가 `NEW`가 아니기 때문입니다 (NEW는 전체의 약 1/6).
- `FOR UPDATE`만 쓰면 B는 3번 행에서 A를 기다립니다. 워커를 늘려도 한 줄로 서서 처리량이 늘지 않습니다.
- `SKIP LOCKED`는 "잠긴 행을 만나면 건너뛰라"는 옵션이라 효과는 나중에 온 쪽에서 나타납니다. 실무에서는 어느 워커가 먼저 올지 모르므로 **모든 워커가 같은 쿼리**를 씁니다.
- 잠긴 행이 결과에서 빠지므로 정확한 집계나 보고서에는 쓰면 안 됩니다.

```sql
-- 터미널 A, B 모두
ROLLBACK;
```

---

## 5. 데드락

**순서가 중요합니다.**

```sql
-- ① 터미널 A
BEGIN;
UPDATE orders SET amount = amount + 1 WHERE order_id = 10;
-- ② 터미널 B
BEGIN;
UPDATE orders SET amount = amount + 1 WHERE order_id = 20;
-- ③ 터미널 A
UPDATE orders SET amount = amount + 1 WHERE order_id = 20;   -- B를 기다림
-- ④ 터미널 B
UPDATE orders SET amount = amount + 1 WHERE order_id = 10;   -- A를 기다림 → 순환
```

④ 실행 결과 (터미널 B):

```
ERROR:  deadlock detected
DETAIL:  Process 628101 waits for ShareLock on transaction 125752; blocked by process 629892.
Process 629892 waits for ShareLock on transaction 125756; blocked by process 628101.
HINT:  See server log for query details.
CONTEXT:  while updating tuple (0,10) in relation "orders"
Time: 1001.011 ms (00:01.001)
```

| 세션 | pid | 자기 트랜잭션 | 기다리는 대상 |
|---|---|---|---|
| B | 628101 | 125756 | A의 125752 (order_id 10) |
| A | 629892 | 125752 | B의 125756 (order_id 20) |

- 1번의 행 락 대기가 양방향으로 엮여 원을 이룬 형태입니다.
- **1001 ms**: 락 대기가 `deadlock_timeout`(기본 1초)을 넘으면 그때 데드락 검사를 합니다. 검사 비용이 비싸서 매번 하지 않습니다.
- **왜 B가 희생됐나:** A는 ③에서 먼저 기다렸지만, A의 1초 검사 때는 B가 아직 ④를 실행하기 전이라 순환이 없었습니다. B가 기다리기 시작하고 1초 뒤 B의 검사에서 순환이 발견되어, 검사한 B가 자기 트랜잭션을 중단했습니다.
- `tuple (0,10)`: `order_id = 10`은 한 번도 수정되지 않아 처음 넣은 위치(0번 페이지 10번 슬롯) 그대로입니다.
- 희생된 B는 abort 상태(`lab=!>`)가 되어 `ROLLBACK`만 받습니다. A는 B의 락이 풀려 ③이 끝나지만 **트랜잭션은 열린 채**라 직접 끝내야 합니다.

```sql
-- 터미널 A, B 모두
ROLLBACK;
```

```sql
SELECT datname, deadlocks FROM pg_stat_database WHERE datname = 'lab';
```

```
 datname | deadlocks
---------+-----------
 lab     |         1
(1 row)
```

- 누적 횟수이므로 운영에서는 **증가 속도**를 모니터링합니다. 어떤 쿼리끼리 엮였는지는 서버 로그에 남습니다 (9번 참조).

> **예방법:** 여러 행을 수정할 때 항상 같은 순서(예: `order_id` 오름차순)로 잠그면 순환이 생기지 않습니다.

---

## 6. DDL이 만드는 락 대기열 (가장 위험한 패턴)

```sql
-- ① 터미널 A: 평범한 읽기 트랜잭션을 열어둠
BEGIN;
SELECT count(*) FROM orders WHERE order_id < 100;
```

```sql
-- ② 터미널 B: 컬럼 추가 (AccessExclusiveLock 필요)
ALTER TABLE orders ADD COLUMN note text;   -- 대기
```

```sql
-- ③ 터미널 D
SET application_name = 'D';
SELECT * FROM orders WHERE order_id = 5;   -- 이것도 대기!
```

터미널 C:

```
  pid   | app  |        state        | wait_event_type | wait_event | blocked_by |    xact_age     |                       query
--------+------+---------------------+-----------------+------------+------------+-----------------+---------------------------------------------------
 628101 | B    | active              | Lock            | relation   | {629892}   | 00:00:27.617771 | ALTER TABLE orders ADD COLUMN note text;
 629892 | psql | idle in transaction | Client          | ClientRead | {}         | 00:00:46.217224 | SELECT count(*) FROM orders WHERE order_id < 100;
 630685 | D    | active              | Lock            | relation   | {628101}   | 00:00:09.099541 | SELECT * FROM orders WHERE order_id = 5;

  pid   | app  |   locktype    |          rel           |        mode         | granted | transactionid | virtualxid
--------+------+---------------+------------------------+---------------------+---------+---------------+------------
 628101 | B    | transactionid |                        | ExclusiveLock       | t       |        125833 |
 628101 | B    | virtualxid    |                        | ExclusiveLock       | t       |               | 96/2335
 628101 | B    | relation      | orders                 | AccessExclusiveLock | f       |               |
 629892 | psql | relation      | orders_pkey            | AccessShareLock     | t       |               |
 629892 | psql | relation      | idx_orders_customer_id | AccessShareLock     | t       |               |
 629892 | psql | virtualxid    |                        | ExclusiveLock       | t       |               | 8/1958
 629892 | psql | relation      | orders                 | AccessShareLock     | t       |               |
 630685 | D    | virtualxid    |                        | ExclusiveLock       | t       |               | 65/1243
 630685 | D    | relation      | orders                 | AccessShareLock     | f       |               |
(9 rows)
```

(A는 2-2에서 재접속한 뒤 이름을 다시 붙이지 않아 `psql`로 보입니다.)

**대기 사슬**

```
A (629892)  orders AccessShareLock        granted = t   ← 46초째 idle in transaction
  └ B (628101)  orders AccessExclusiveLock  granted = f   blocked_by {A}
      └ D (630685)  orders AccessShareLock    granted = f   blocked_by {B}
```

- D의 `AccessShareLock`은 A가 가진 락과 같은 모드라 충돌하지 않는데도 기다립니다. **대기열에서 B 뒤에 서기 때문**이며, D의 `blocked_by`가 A가 아니라 B인 이유입니다.
- 대기 원인이 `wait_event = relation`, `locktype = relation`으로, 행 락 대기(`transactionid`)와 구분되는 **테이블 락 대기**입니다.
- A는 SELECT 하나만 했지만 트랜잭션이 열려 있는 한 `AccessShareLock`을 계속 쥡니다.
- 운영에서는 이 순간 해당 테이블을 쓰는 모든 쿼리가 쌓이며 커넥션이 고갈됩니다.

### 해결과 예방

```sql
-- 터미널 A
ROLLBACK;     -- B의 ALTER와 D의 SELECT가 연달아 풀림
```

DDL 전에 `lock_timeout`을 짧게 걸어, 락을 못 잡으면 빨리 포기하고 재시도합니다.

```sql
SET lock_timeout = '2s';
ALTER TABLE orders DROP COLUMN note;
-- 블로커가 있으면: ERROR:  canceling statement due to lock timeout
RESET lock_timeout;
```

### 락 모드 요약

| 락 모드 | 잡는 작업 | 충돌하는 대표 작업 |
|---|---|---|
| `AccessShareLock` | `SELECT` | `ALTER TABLE`, `DROP`, `TRUNCATE`, `VACUUM FULL` |
| `RowShareLock` | `SELECT ... FOR UPDATE/SHARE` | `AccessExclusiveLock`, `ExclusiveLock` |
| `RowExclusiveLock` | `INSERT` / `UPDATE` / `DELETE` | `CREATE INDEX`(비동시), DDL |
| `ShareUpdateExclusiveLock` | `VACUUM`, `ANALYZE`, `CREATE INDEX CONCURRENTLY` | 같은 모드끼리, DDL |
| `ShareLock` | `CREATE INDEX` | `INSERT` / `UPDATE` / `DELETE` |
| `AccessExclusiveLock` | 대부분의 `ALTER TABLE`, `DROP`, `TRUNCATE` | **모든 것** (`SELECT` 포함) |

---

## 7. CREATE INDEX vs CREATE INDEX CONCURRENTLY

```sql
-- 터미널 A
CREATE INDEX idx_orders_created_at ON orders (created_at);
```

```
CREATE INDEX
Time: 825.196 ms
```

0.8초 만에 끝나 B의 UPDATE를 그 사이에 실행하기 어렵습니다. 일반 `CREATE INDEX`는 트랜잭션 안에 넣을 수 있으므로 락을 붙잡아 두고 관찰합니다.

```sql
-- 터미널 A
DROP INDEX idx_orders_created_at;
BEGIN;
CREATE INDEX idx_orders_created_at ON orders (created_at);
-- COMMIT 하지 않음
```

```sql
-- 터미널 B
UPDATE orders SET amount = amount WHERE order_id = 30;   -- 대기
```

- C에서 A는 `orders`에 `ShareLock` (t), B는 `RowExclusiveLock` (**f**)로 보입니다. 일반 `CREATE INDEX`는 **쓰기를 막습니다.**
- A에서 `ROLLBACK`하면 B가 풀리고 인덱스 생성도 취소됩니다.

```sql
CREATE INDEX CONCURRENTLY idx_orders_created_at ON orders (created_at);
```

- `CONCURRENTLY`는 `ShareUpdateExclusiveLock`을 잡아 INSERT/UPDATE/DELETE를 막지 않습니다.
- 대신 테이블을 두 번 훑어 더 오래 걸리고, 트랜잭션 블록(`BEGIN`) 안에서는 실행할 수 없으며, 실패하면 `INVALID` 인덱스가 남을 수 있습니다.

---

## 8. idle in transaction 자동 종료

```sql
-- 터미널 A
ROLLBACK;
SET idle_in_transaction_session_timeout = '10s';
BEGIN;
SELECT 1;
-- 10초 이상 기다린 후
SELECT 2;
```

실행 결과:

```
ROLLBACK
SET
BEGIN
 ?column?
----------
        1
(1 row)

lab=*> SELECT 2;
FATAL:  terminating connection due to idle-in-transaction timeout
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
The connection to the server was lost. Attempting reset: Succeeded.
```

- 연결은 10초가 지난 순간 끊겼고, psql은 다음 쿼리를 보낼 때 이를 알아챘습니다. 열린 트랜잭션은 자동 롤백됩니다.
- 재접속한 세션에는 이 설정이 없습니다. `SET`은 그 세션에만 적용되므로, 계속 적용하려면 `ALTER ROLE ... SET` 또는 `ALTER DATABASE ... SET`을 씁니다.

찾는 쿼리:

```sql
SELECT pid, application_name, state,
       now() - xact_start    AS xact_age,
       now() - state_change  AS idle_for
FROM pg_stat_activity
WHERE state = 'idle in transaction'
ORDER BY xact_start;
```

> `idle in transaction` 세션은 락을 쥐고 있을 뿐 아니라 VACUUM이 오래된 행 버전을 정리하지 못하게 막습니다. (시나리오 5와 연결)

---

## 9. 락 대기를 서버 로그에 남기기

지나간 락 문제는 실시간 모니터링으로 볼 수 없으므로 **사후 분석은 로그가 1순위**입니다.

```sql
-- psql -U supabase_admin -d lab
ALTER SYSTEM SET log_lock_waits = on;
SELECT pg_reload_conf();
```

`deadlock_timeout`(1초)을 넘긴 락 대기가 로그에 남습니다. 확인은 호스트에서:

```bash
docker logs supabase-db 2>&1 | grep -i -A 2 "still waiting"
```

### 트러블슈팅: 로그에 아무것도 안 나옴

**① 로그 출력 위치 확인**

```sql
SHOW log_lock_waits;
SHOW logging_collector;
SHOW log_destination;
SELECT pg_current_logfile();
```

```
 log_lock_waits
----------------
 on

 logging_collector
-------------------
 off

 log_destination
-----------------
 stderr

 pg_current_logfile
--------------------

```

- `logging_collector = off`, `log_destination = stderr`: 로그 파일이 없고 모든 로그가 stderr로 나갑니다. Docker가 이를 호스트 쪽에 저장하므로 `docker logs`로만 볼 수 있습니다.

```bash
docker inspect --format '{{.LogPath}}' supabase-db
# /var/lib/docker/containers/<container-id>/<container-id>-json.log
```

**② 로그 레벨 확인**

```bash
docker logs supabase-db --tail 30
docker logs supabase-db 2>&1 | grep -ci "deadlock"
```

```
[local] 2026-12-12 04:05:09.432 UTC [623205] postgres@lab FATAL:  terminating connection due to administrator command
[local] 2026-12-12 04:05:09.432 UTC [623205] postgres@lab STATEMENT:  SELECT pg_terminate_backend(623205);
[local] 2026-12-12 04:23:19.555 UTC [629892] postgres@lab FATAL:  terminating connection due to idle-in-transaction timeout
0
```

최근 줄이 전부 `FATAL`이고 데드락은 0건입니다.

```sql
SHOW log_min_messages;
```

```
 log_min_messages
------------------
 fatal
```

**원인:** `log_min_messages = fatal`이라 FATAL과 PANIC만 남습니다. `still waiting`(LOG)과 데드락 오류(ERROR)가 모두 걸러졌습니다.

> 서버 로그 기준 레벨 순서는 `DEBUG < INFO < NOTICE < WARNING < ERROR < LOG < FATAL < PANIC`입니다. LOG는 ERROR보다 위라서 `error`까지는 LOG가 출력되고 `fatal`부터 빠집니다. PostgreSQL 기본값은 `warning`입니다.

**③ ALTER SYSTEM이 안 먹힘**

```sql
ALTER SYSTEM SET log_min_messages = 'warning';
SELECT pg_reload_conf();
SHOW log_min_messages;
```

```
ALTER SYSTEM
 pg_reload_conf
----------------
 t

 log_min_messages
------------------
 fatal
```

값의 출처를 확인합니다.

```sql
SELECT setting, source, sourcefile, sourceline
FROM pg_settings WHERE name = 'log_min_messages';
```

```
 setting |    source    | sourcefile | sourceline
---------+--------------+------------+------------
 fatal   | command line |            |
```

```sql
SELECT d.datname, r.rolname, s.setconfig
FROM pg_db_role_setting s
LEFT JOIN pg_database d ON d.oid = s.setdatabase
LEFT JOIN pg_roles    r ON r.oid = s.setrole;
```

(롤/DB 단위 설정에는 `log_min_messages`가 없음)

**원인:** 컨테이너가 Postgres를 `-c log_min_messages=fatal` 명령행 옵션으로 띄웠습니다. 설정 우선순위는 다음과 같습니다.

```
postgresql.conf < postgresql.auto.conf (ALTER SYSTEM) < 명령행 (-c)
  < ALTER DATABASE < ALTER ROLE < 세션 SET
```

`ALTER SYSTEM`은 명령행보다 아래라 이길 수 없습니다.

**④ 해결: DB 단위로 덮어쓰기**

```sql
-- supabase_admin
ALTER DATABASE lab SET log_min_messages = 'warning';
ALTER SYSTEM RESET log_min_messages;   -- 효과 없던 설정 정리
SELECT pg_reload_conf();
```

DB/롤 단위 설정은 **새로 접속한 세션부터** 적용됩니다.

```
lab=> SHOW log_min_messages;
 log_min_messages
------------------
 warning
```

- `log_min_messages`는 세션마다 적용되는 값입니다. `still waiting`은 **기다리는 세션**이 남기므로, 그 세션의 값이 LOG를 남기는 수준이어야 합니다.
- `lab`에만 적용되며 다른 DB는 여전히 `fatal`입니다. 영구적으로 바꾸려면 docker-compose.yml의 db 서비스 `command:`에서 옵션을 고치고 재시작합니다.

**⑤ 확인**

A, B를 새로 접속해 1번 행 락 대기를 재현하고 2초쯤 기다린 뒤:

```bash
docker logs supabase-db 2>&1 | grep -i "waiting"
```

```
[local] 2026-12-12 04:42:01.552 UTC [633037] postgres@lab LOG:  process 633037 still waiting for ShareLock on transaction 126167 after 1000.220 ms
```

- `pg_locks`의 `transactionid` `ShareLock` `granted = f` 줄이 로그에 남은 것입니다.
- `-A 2`를 붙이면 다음 DETAIL 줄의 블로커 pid와 대기열(`Process holding the lock`, `Wait queue`)도 보입니다.
- 대기가 풀리면 `acquired ShareLock on transaction ... after ... ms` 줄로 총 대기 시간이 남습니다.

> **운영 권고**
> - Supabase 셀프호스팅의 `log_min_messages = fatal`은 락 대기, 데드락 같은 중요한 신호를 놓치게 합니다. `warning`으로 바꾸는 것을 권장합니다.
> - 컨테이너를 다시 만들면 `docker logs`도 사라집니다. `logging_collector = on`과 `log_directory`를 마운트된 볼륨 경로로 지정해 파일로 남기고, 로그 회전도 설정합니다. (`logging_collector` 변경은 재시작 필요)

---

## 10. 정리

```sql
SELECT pid, application_name, state FROM pg_stat_activity
WHERE datname = 'lab' AND state LIKE 'idle in transaction%';
```

```
 pid | application_name | state
-----+------------------+-------
(0 rows)
```

```
lab=> \d orders
 ...
 note        | text                        |           |          |
Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)
    "idx_orders_created_at" btree (created_at)
    "idx_orders_customer_id" btree (customer_id)
```

실습에서 만든 컬럼과 인덱스를 지웁니다.

```sql
ALTER TABLE orders DROP COLUMN note;
DROP INDEX idx_orders_created_at;
```

- `ALTER DATABASE lab SET log_min_messages = 'warning'`은 다음 시나리오를 위해 유지합니다.

---

## 핵심 요약

| 상황 | 확인 방법 | 해결 |
|---|---|---|
| 행 락 대기 | `wait_event = transactionid`, `blocked_by`, `transactionid ShareLock granted = f` | 블로커 COMMIT/ROLLBACK, 또는 `pg_terminate_backend` |
| 대기 문장만 취소 | — | `pg_cancel_backend` (idle 블로커에는 효과 없음) |
| 무한 대기 방지 | `ERROR: ... lock timeout` | `lock_timeout` (0은 무한 대기), `NOWAIT` |
| 작업 큐 경합 | — | `FOR UPDATE SKIP LOCKED` |
| 데드락 | `ERROR: deadlock detected`, `pg_stat_database.deadlocks` | 잠그는 순서 통일 |
| DDL 락 대기열 | `locktype = relation`, `AccessExclusiveLock granted = f` 뒤로 쌓인 세션 | DDL 전 `lock_timeout`, 긴 트랜잭션 먼저 정리 |
| 인덱스 생성 중 쓰기 차단 | `ShareLock` vs `RowExclusiveLock granted = f` | `CREATE INDEX CONCURRENTLY` |
| 방치된 트랜잭션 | `state = idle in transaction` | `idle_in_transaction_session_timeout` |
| 지나간 락 문제 | 서버 로그 `still waiting`, `deadlock detected` | `log_lock_waits = on`, `log_min_messages`가 LOG를 남기는지 확인 |

다음 시나리오 4에서는 백업, 복구, WAL을 다룹니다.
