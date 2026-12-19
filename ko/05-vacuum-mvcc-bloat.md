# 시나리오 5: VACUUM과 MVCC, 테이블 블로트 관리

PostgreSQL의 `UPDATE`/`DELETE`는 행을 바로 지우지 않고 **옛 버전(dead tuple)을 남깁니다.** 이 시나리오에서는 행 버전을 직접 눈으로 확인하고, `orders` 테이블에 블로트를 일부러 만든 뒤 `VACUUM`, autovacuum, `VACUUM FULL`, fillfactor/HOT으로 관리하는 과정을 재현합니다. 마지막으로 XID 나이와 FREEZE, XID wraparound의 원리를 정리합니다.

## 실습 환경

| 항목 | 값 |
|---|---|
| PostgreSQL | 17.6 |
| 실행 방식 | 로컬 Docker로 띄운 Supabase PostgreSQL 컨테이너 |
| 슈퍼유저 | `supabase_admin` |
| 실습 사용자 | `postgres` (`orders` 테이블 소유자) |
| 실습 DB | `lab` |
| 테이블 | `orders` (200만 행, `orders_pkey`, `idx_orders_customer_id`) |
| 디스크 여유 | 226 GB (`df -h /var/lib/postgresql/data`) |

| 세션 | 접속 | 용도 |
|---|---|---|
| **[A]** | `psql -U postgres -d lab` | 기본 작업 세션 |
| **[B]** | `psql -U postgres -d lab` | 두 번째 세션 (스냅샷, 락 보유) |
| **[C]** | `psql -U postgres -d lab` | 7번에서만 사용 |
| **[ADMIN]** | `psql -U supabase_admin -d lab` | `pageinspect`, 확장 설치, 락 모니터링 |

> **psql 팁**
> - 결과가 화면보다 넓으면 psql이 페이저(`less`)를 띄웁니다. `q`로 빠져나오고, 끄려면 `\pset pager off`. 컬럼이 많으면 `\x`로 세로 출력.
> - `\set`으로 저장한 변수는 **psql 세션이 끝나면 사라집니다.** 다시 접속하면 다시 정의합니다.
> - `\set`은 **한 줄만** 받고, 값 안의 작은따옴표는 지워집니다. 값을 작은따옴표로 감싸고 안쪽 작은따옴표는 `''`(두 개)로 씁니다. 큰따옴표는 SQL에서 식별자(컬럼, 테이블 이름)를 뜻하므로 대신 쓸 수 없습니다.
> - 여러 줄 쿼리를 재사용하려면 `\set` 대신 **뷰**로 만드는 것이 편합니다.

---

## 0. 시작 상태 확인

**[A]**

```sql
\timing on
\d orders
```

```
Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)
    "idx_orders_customer_id" btree (customer_id)
```

- 이 시나리오의 UPDATE는 모두 `amount`를 바꿉니다. `amount`가 어떤 인덱스에도(키, `INCLUDE`, 표현식, 부분 인덱스 조건) 들어 있지 않아야 HOT 업데이트가 가능합니다. 확인 완료.

자주 쓰는 통계 조회를 변수로 저장합니다.

```sql
\set stat 'SELECT n_live_tup, n_dead_tup, n_tup_upd, n_tup_hot_upd, n_tup_newpage_upd, last_vacuum, last_autovacuum, vacuum_count, autovacuum_count, pg_size_pretty(pg_relation_size(relid)) AS heap, pg_size_pretty(pg_indexes_size(relid)) AS idx FROM pg_stat_user_tables WHERE relname = ''orders'';'

:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd |          last_vacuum          |        last_autovacuum        | vacuum_count | autovacuum_count |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-------------------------------+-------------------------------+--------------+------------------+--------+-------
    2000000 |          0 |        37 |            12 |                25 | 2026-12-12 02:57:07.936965+00 | 2026-12-12 10:03:33.758299+00 |            1 |                3 | 123 MB | 58 MB
```

| 컬럼 | 의미 |
|---|---|
| `n_live_tup` / `n_dead_tup` | 살아 있는 행 / 죽은 행 수 (추정치) |
| `n_tup_upd` | 누적 UPDATE 행 수. 롤백한 UPDATE도 포함 |
| `n_tup_hot_upd` | 그중 HOT 업데이트 |
| `n_tup_newpage_upd` | 그중 새 버전이 다른 페이지로 간 경우 (PG 16+) |
| `heap` / `idx` | 테이블 본체 / 인덱스 합계 크기 |

- `n_tup_upd` 37은 앞 시나리오에서 실습한 UPDATE의 흔적입니다.
- `last_autovacuum`이 하루 전에 찍혀 있는 것은 시나리오 4의 리스토어로 행이 대량 INSERT되면서 **INSERT 기준 autovacuum**(`autovacuum_vacuum_insert_threshold`, PG 13+)이 돈 것으로 보입니다.

autovacuum 설정을 확인합니다.

```sql
SELECT name, setting, unit
FROM pg_settings
WHERE name IN ('autovacuum', 'autovacuum_naptime',
               'autovacuum_vacuum_threshold', 'autovacuum_vacuum_scale_factor',
               'autovacuum_vacuum_insert_threshold', 'autovacuum_analyze_scale_factor',
               'autovacuum_vacuum_cost_limit', 'autovacuum_vacuum_cost_delay',
               'autovacuum_freeze_max_age', 'maintenance_work_mem')
ORDER BY name;
```

```
                name                |  setting  | unit
------------------------------------+-----------+------
 autovacuum                         | on        |
 autovacuum_analyze_scale_factor    | 0.1       |
 autovacuum_freeze_max_age          | 200000000 |
 autovacuum_naptime                 | 60        | s
 autovacuum_vacuum_cost_delay       | 2         | ms
 autovacuum_vacuum_cost_limit       | -1        |
 autovacuum_vacuum_insert_threshold | 1000      |
 autovacuum_vacuum_scale_factor     | 0.2       |
 autovacuum_vacuum_threshold        | 50        |
 maintenance_work_mem               | 65536     | kB
```

| 설정 | 의미 |
|---|---|
| `autovacuum_naptime` 60 s | 1분마다 VACUUM할 테이블을 찾음 |
| `autovacuum_vacuum_cost_limit` -1 | `vacuum_cost_limit`(기본 200)을 따름 |
| `autovacuum_vacuum_cost_delay` 2 ms | cost가 한도에 차면 2 ms 쉬어 다른 작업 부담을 줄임 |
| `autovacuum_freeze_max_age` 2억 | 이 나이를 넘으면 wraparound 방지 VACUUM이 강제로 돔 |
| `maintenance_work_mem` 64 MB | VACUUM이 쓰는 메모리 |

> **autovacuum VACUUM 임계값 공식**
> ```
> 임계값 = autovacuum_vacuum_threshold + autovacuum_vacuum_scale_factor × reltuples
>        = 50 + 0.2 × 2,000,000 = 400,050
> ```
> - `reltuples`는 `pg_class`에 저장된 행 수 추정치입니다.
> - autovacuum은 1분마다 `n_dead_tup > 임계값`인 테이블을 VACUUM합니다.
> - 비율 위주 공식이라 큰 테이블일수록 늦게 돕니다. 2억 행이면 dead tuple 4천만 개까지 기다립니다.

블로트를 관찰하기 위해 **이 테이블만** autovacuum을 끕니다. (3번에서 dead tuple 100만 개를 만들면 임계값을 넘어 1분 안에 정리되어 버립니다.)

```sql
ALTER TABLE orders SET (autovacuum_enabled = false);
SELECT relname, reloptions FROM pg_class WHERE relname = 'orders';
```

```
 relname |         reloptions
---------+----------------------------
 orders  | {autovacuum_enabled=false}
```

---

## 1. MVCC 기초: xmin, xmax, ctid

| 숨은 컬럼 | 의미 |
|---|---|
| `xmin` | 이 행 버전을 **만든** 트랜잭션 ID |
| `xmax` | 이 행 버전을 **지우거나 갱신한** 트랜잭션 ID (0이면 아직 없음) |
| `ctid` | 행 버전의 물리 위치 `(블록 번호, 블록 안 슬롯 번호)` |

**[A]**

```sql
SELECT xmin, xmax, ctid, order_id, amount
FROM orders WHERE order_id = 1;
```

```
  xmin  | xmax |   ctid    | order_id | amount
--------+------+-----------+----------+--------
 130032 |    0 | (9826,93) |        1 | 686.20
```

- `(0,1)`이 아닌 것은 앞 시나리오에서 이 행을 이미 갱신했기 때문입니다. 지금 살아 있는 버전은 그때 트랜잭션 130032가 만든 것입니다.

```sql
BEGIN;
SELECT pg_current_xact_id();
UPDATE orders SET amount = amount + 1 WHERE order_id = 1;
SELECT xmin, xmax, ctid, amount FROM orders WHERE order_id = 1;
```

```
 pg_current_xact_id
--------------------
             130738

UPDATE 1

  xmin  | xmax |    ctid     | amount
--------+------+-------------+--------
 130738 |    0 | (15729,125) | 687.20
```

**[B]** (커밋 전)

```sql
SELECT xmin, xmax, ctid, amount FROM orders WHERE order_id = 1;
```

```
  xmin  |  xmax  |   ctid    | amount
--------+--------+-----------+--------
 130032 | 130738 | (9826,93) | 686.20
```

| | [A]가 보는 버전 | [B]가 보는 버전 |
|---|---|---|
| `xmin` | 130738 | 130032 |
| `xmax` | 0 | **130738** |
| `ctid` | (15729,125) | (9826,93) |
| `amount` | 687.20 | 686.20 |

- 같은 행이 **물리적으로 두 버전** 존재하고, 각 세션은 자기 스냅샷에서 보이는 버전을 읽습니다.
- [B]는 커밋되지 않은 130738의 새 버전을 보지 못하고, 락을 기다리지 않고 옛 버전을 읽습니다. 그래서 읽기와 쓰기가 서로 막지 않습니다.
- 새 버전이 블록 9826이 아닌 15729(테이블 끝 페이지)로 갔습니다. 9826에 빈 공간이 없어 **HOT이 아니었고**, 두 인덱스 모두에 새 항목이 추가됐습니다.

**[A]** 롤백

```sql
ROLLBACK;
SELECT xmin, xmax, ctid, amount FROM orders WHERE order_id = 1;
```

```
  xmin  |  xmax  |   ctid    | amount
--------+--------+-----------+--------
 130032 | 130738 | (9826,93) | 686.20
```

- 롤백 후에도 옛 버전의 `xmax`에 130738이 **남아 있습니다.**
- 롤백은 행을 되돌리지 않고 트랜잭션 상태 기록(`pg_xact`)에 "130738 = abort"라고만 적습니다. 읽는 쪽이 `pg_xact`에서 abort를 확인하면 `xmax`를 무시하고, 행 헤더에 `HEAP_XMAX_INVALID` 힌트 비트를 남깁니다. 그래서 롤백은 행 수와 관계없이 즉시 끝납니다.
- 새 버전 `(15729,125)`는 누구에게도 보이지 않는 dead tuple로 남습니다. **커밋되지 않은 UPDATE도 블로트를 남깁니다.**
- 프롬프트 `lab=*>`는 트랜잭션 안이라는 표시입니다.

---

## 2. pageinspect로 페이지 안 들여다보기

`pageinspect` 함수는 슈퍼유저 전용이므로 **[ADMIN]** 에서 합니다.

```sql
CREATE EXTENSION IF NOT EXISTS pageinspect;

CREATE TABLE mvcc_demo (id int, val text) WITH (autovacuum_enabled = false);
INSERT INTO mvcc_demo VALUES (1, 'a'), (2, 'b'), (3, 'c');

\set page 'SELECT h.lp, h.lp_flags, h.t_xmin, h.t_xmax, h.t_ctid, f.raw_flags FROM heap_page_items(get_raw_page(''mvcc_demo'', 0)) h LEFT JOIN LATERAL heap_tuple_infomask_flags(h.t_infomask, h.t_infomask2) f ON true;'

:page
```

```
 lp | lp_flags | t_xmin | t_xmax | t_ctid |              raw_flags
----+----------+--------+--------+--------+--------------------------------------
  1 |        1 | 130774 |      0 | (0,1)  | {HEAP_HASVARWIDTH,HEAP_XMAX_INVALID}
  2 |        1 | 130774 |      0 | (0,2)  | {HEAP_HASVARWIDTH,HEAP_XMAX_INVALID}
  3 |        1 | 130774 |      0 | (0,3)  | {HEAP_HASVARWIDTH,HEAP_XMAX_INVALID}
```

| `lp_flags` | 의미 |
|---|---|
| 0 | UNUSED: 빈 슬롯, 재사용 가능 |
| 1 | NORMAL: 행 데이터 있음 |
| 2 | REDIRECT: HOT 체인 입구, 다른 슬롯을 가리킴 |
| 3 | DEAD: 데이터는 없고 슬롯만 남음 (인덱스가 아직 가리킴) |

- 세 행의 `t_xmin`이 같습니다. INSERT 한 문장(트랜잭션 하나)으로 넣었습니다.
- `HEAP_HASVARWIDTH`: `text` 같은 가변 길이 컬럼이 있음. `HEAP_XMAX_INVALID`: `xmax`가 비어 있음.
- `HEAP_XMIN_COMMITTED`가 아직 없습니다. 커밋 후 이 행을 **일반 SELECT로 읽은 세션이 없기** 때문입니다. `pageinspect`는 가시성 검사 없이 읽으므로 힌트 비트를 남기지 않습니다. 첫 SELECT가 `pg_xact`를 확인하고 힌트 비트를 기록하며, 그래서 첫 SELECT가 페이지를 dirty로 만들기도 합니다.

UPDATE 1건, DELETE 1건 후:

```sql
UPDATE mvcc_demo SET val = 'b2' WHERE id = 2;
DELETE FROM mvcc_demo WHERE id = 3;
:page
```

```
 lp | lp_flags | t_xmin | t_xmax | t_ctid |                                       raw_flags
----+----------+--------+--------+--------+---------------------------------------------------------------------------------------
  1 |        1 | 130774 |      0 | (0,1)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_INVALID}
  2 |        1 | 130774 | 130796 | (0,4)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_COMMITTED,HEAP_HOT_UPDATED}
  3 |        1 | 130774 | 130797 | (0,3)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_KEYS_UPDATED}
  4 |        1 | 130796 |      0 | (0,4)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_INVALID,HEAP_UPDATED,HEAP_ONLY_TUPLE}
```

| lp | 상태 | 확인할 점 |
|---|---|---|
| 1 | id=1 그대로 | |
| 2 | id=2 옛 버전 'b' | `t_xmax=130796`, `t_ctid=(0,4)`, `HEAP_HOT_UPDATED` |
| 3 | id=3 삭제됨 | `t_xmax=130797`, `t_ctid`는 자기 자신, `HEAP_KEYS_UPDATED` |
| 4 | id=2 새 버전 'b2' | `HEAP_UPDATED`, `HEAP_ONLY_TUPLE` |

- lp 2의 `HEAP_HOT_UPDATED`와 lp 4의 `HEAP_ONLY_TUPLE`이 **HOT 업데이트** 한 쌍입니다. 새 버전이 같은 페이지에 있고 옛 버전의 `t_ctid`가 새 버전을 가리킵니다.
- 힌트 비트가 생긴 순서: UPDATE와 DELETE가 `WHERE`를 확인하며 lp 1~3에 `HEAP_XMIN_COMMITTED`를 남겼고, DELETE가 읽을 때는 UPDATE(130796)가 커밋된 뒤라 lp 2에 `HEAP_XMAX_COMMITTED`, lp 4에 `HEAP_XMIN_COMMITTED`가 붙었습니다. lp 3에는 DELETE 커밋 후 읽은 세션이 없어 `HEAP_XMAX_COMMITTED`가 없습니다.
- `HEAP_KEYS_UPDATED`: DELETE는 키가 바뀐 것으로 표시됩니다. `SELECT ... FOR KEY SHARE`(외래 키 검사가 쓰는 락)와 충돌 판단에 씁니다. lp 2의 UPDATE는 키 컬럼을 바꾸지 않아 이 비트가 없습니다.
- lp 2, 3은 dead tuple이지만 `lp_flags`는 여전히 1이고 데이터도 남아 있습니다.

### 각 lp의 실제 값과 상태를 함께 보기

`t_data`의 바이트를 `tuple_data_split`으로 컬럼별로 나누고, 헤더 정보로 상태를 판정합니다. 여러 줄이라 `\set` 대신 뷰로 만듭니다.

```sql
CREATE VIEW page_v AS
SELECT h.lp, h.lp_flags, h.t_xmin, h.t_xmax, h.t_ctid,
       CASE h.lp_flags
         WHEN 0 THEN 'UNUSED'
         WHEN 2 THEN 'REDIRECT -> lp ' || h.lp_off
         WHEN 3 THEN 'DEAD'
         ELSE CASE
           WHEN h.t_xmax::text = '0' OR 'HEAP_XMAX_INVALID' = ANY (f.raw_flags) THEN 'LIVE'
           WHEN 'HEAP_XMAX_LOCK_ONLY' = ANY (f.raw_flags) THEN 'LOCKED'
           WHEN h.t_ctid <> format('(0,%s)', h.lp)::tid THEN 'UPDATED -> ' || h.t_ctid
           ELSE 'DELETED'
         END
       END AS status,
       CASE WHEN h.t_xmax::text <> '0' THEN pg_xact_status(h.t_xmax::text::xid8) END AS xmax_status,
       get_byte(x.d[1], 0) + get_byte(x.d[1], 1) * 256 AS id,
       convert_from(substring(x.d[2] FROM 2), 'UTF8') AS val
FROM heap_page_items(get_raw_page('mvcc_demo', 0)) h
LEFT JOIN LATERAL heap_tuple_infomask_flags(h.t_infomask, h.t_infomask2) f ON true
LEFT JOIN LATERAL (SELECT tuple_data_split('mvcc_demo'::regclass, h.t_data,
                          h.t_infomask, h.t_infomask2, h.t_bits) AS d) x ON true;

SELECT * FROM page_v;
```

```
 lp | lp_flags | t_xmin | t_xmax | t_ctid |      status      | xmax_status | id | val
----+----------+--------+--------+--------+------------------+-------------+----+-----
  1 |        1 | 130774 |      0 | (0,1)  | LIVE             |             |  1 | a
  2 |        1 | 130774 | 130796 | (0,4)  | UPDATED -> (0,4) | committed   |  2 | b
  3 |        1 | 130774 | 130797 | (0,3)  | DELETED          | committed   |  3 | c
  4 |        1 | 130796 |      0 | (0,4)  | LIVE             |             |  2 | b2
```

- lp 2는 UPDATE **전** 버전('b')이고, UPDATE **후** 버전('b2')은 lp 4에 새로 들어갔습니다. lp 3은 원래 있던 id=3이 삭제된 것입니다.
- 바이트 해석: `int4`는 4바이트 리틀엔디언(`01 00 00 00` = 1). 짧은 `text`는 첫 바이트가 헤더 `(전체 길이 × 2) + 1`이고(`'a'` → `0x05 61`, `'b2'` → `0x07 62 32`) 그 뒤가 문자입니다. 이 뷰의 변환은 작은 값에서만 맞는 실습용입니다.
- `status`는 헤더만 보고 판정합니다. 롤백한 DELETE도 힌트 비트 전에는 `DELETED`로 보일 수 있으니 `xmax_status`(`committed`/`aborted`/`in progress`)를 함께 봅니다.
- `t_xmax::text::xid8` 변환은 XID가 한 바퀴도 돌지 않은 환경(epoch 0)에서만 맞습니다.

> **트러블슈팅:** 이 쿼리를 `\set`으로 여러 줄 넣었다가 `ERROR: syntax error at or near "%"`가 났습니다. `\set`이 작은따옴표를 지워 `'(0,%s)'`가 `(0,%s)`가 됐기 때문입니다. 변수 이름 오타(`paeg`)로 이전 값이 실행되기도 했습니다. 뷰로 바꿔 해결했습니다.

### VACUUM 후

```sql
VACUUM (VERBOSE) mvcc_demo;
```

```
INFO:  vacuuming "lab.public.mvcc_demo"
INFO:  finished vacuuming "lab.public.mvcc_demo": index scans: 0
pages: 0 removed, 1 remain, 1 scanned (100.00% of total)
tuples: 2 removed, 2 remain, 0 are dead but not yet removable
removable cutoff: 147263, which was 0 XIDs old when operation ended
new relfrozenxid: 130774, which is 1 XIDs ahead of previous value
frozen: 0 pages from table (0.00% of total) had 0 tuples frozen
index scan not needed: 0 pages from table (0.00% of total) had 0 dead item identifiers removed
...
WAL usage: 3 records, 3 full page images, 13610 bytes
INFO:  vacuuming "lab.pg_toast.pg_toast_18193"
...
```

```sql
:page
```

```
 lp | lp_flags | t_xmin | t_xmax | t_ctid |                                       raw_flags
----+----------+--------+--------+--------+---------------------------------------------------------------------------------------
  1 |        1 | 130774 |      0 | (0,1)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_INVALID}
  2 |        2 |        |        |        |
  3 |        0 |        |        |        |
  4 |        1 | 130796 |      0 | (0,4)  | {HEAP_HASVARWIDTH,HEAP_XMIN_COMMITTED,HEAP_XMAX_INVALID,HEAP_UPDATED,HEAP_ONLY_TUPLE}
```

| lp | VACUUM 전 | VACUUM 후 | 이유 |
|---|---|---|---|
| 2 | id=2 옛 버전 | **REDIRECT (2)** | HOT 체인 입구. 인덱스가 있다면 인덱스는 lp 2를 가리키므로, 데이터만 지우고 "lp 4로 가세요" 이정표(4바이트)로 남김 |
| 3 | 삭제된 id=3 | **UNUSED (0)** | 가리키는 인덱스 항목이 없어 한 번에 회수. 인덱스가 있으면 인덱스 항목을 먼저 지워야 함 |

VERBOSE 해석:

| 줄 | 의미 |
|---|---|
| `tuples: 2 removed, 2 remain` | lp 2('b'), lp 3('c') 정리 |
| `index scans: 0` / `index scan not needed` | 인덱스가 없어 인덱스 단계 생략 |
| `pages: 0 removed` | 테이블 **끝**의 완전히 빈 페이지만 파일에서 잘라냄 |
| `removable cutoff: 147263, 0 XIDs old` | 이 XID 전에 끝난 트랜잭션의 dead tuple은 모두 제거 가능. 막는 세션 없음 |
| `new relfrozenxid: 130774`, `frozen: 0` | 행을 얼리지는 않았지만(`vacuum_freeze_min_age` 5천만 미만) "가장 오래된 XID는 130774"라는 기록을 앞당김 |
| `pg_toast_18193` | `text` 컬럼이 있는 테이블에 붙는 TOAST 테이블도 함께 처리 |
| `3 full page images` | 체크포인트 후 처음 수정하는 페이지는 페이지 전체를 WAL에 기록 (테이블, FSM, VM 페이지) |

- XID가 하룻밤 사이 130797 → 147263으로 약 16,000 늘었습니다. Supabase 컨테이너의 백그라운드 작업이 쓰기 트랜잭션을 쓴 것으로 보입니다.
- 페이지(파일) 크기는 그대로 8 KB입니다. VACUUM은 공간을 **재사용 가능**하게 만들 뿐입니다.

정리:

```sql
DROP VIEW IF EXISTS page_v;   -- 뷰가 'mvcc_demo'::regclass로 테이블을 참조하므로 먼저 삭제
DROP TABLE mvcc_demo;
```

---

## 3. orders에 블로트 만들기

**[ADMIN]**

```sql
CREATE EXTENSION IF NOT EXISTS pgstattuple;
GRANT pg_stat_scan_tables TO postgres;
```

**[A]** 블로트 전 측정 (1번 실습 직후)

```sql
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+-------
    2000000 |          1 |        38 |            12 |                26 | ... | 123 MB | 58 MB
```

- `n_tup_upd` 37 → 38, `n_tup_newpage_upd` 25 → 26, `n_dead_tup` 0 → 1: 1번에서 롤백한 UPDATE 한 건의 흔적입니다.

```sql
SELECT pg_size_pretty(table_len)            AS table_len,
       tuple_count,
       dead_tuple_count,
       round(dead_tuple_percent::numeric, 1) AS dead_pct,
       pg_size_pretty(free_space)            AS free_space,
       round(free_percent::numeric, 1)       AS free_pct
FROM pgstattuple('orders');

SELECT * FROM pgstatindex('orders_pkey');
```

```
 table_len | tuple_count | dead_tuple_count | dead_pct | free_space | free_pct
-----------+-------------+------------------+----------+------------+----------
 123 MB    |     2000000 |                1 |      0.0 | 407 kB     |      0.3

 version | tree_level | index_size | root_block_no | internal_pages | leaf_pages | empty_pages | deleted_pages | avg_leaf_density | leaf_fragmentation
---------+------------+------------+---------------+----------------+------------+-------------+---------------+------------------+--------------------
       4 |          2 |   44941312 |           412 |             20 |       5465 |           0 |             0 |            90.08 |                  0
```

- `dead_tuple_count` 1: 추정치인 `n_dead_tup`과 실제 값(`pgstattuple`은 테이블을 전부 읽어서 셈)이 일치합니다.
- `free_pct` 0.3%는 **테이블 전체** 기준입니다. 약 15,700페이지의 빈 공간을 합쳐 407 kB, 페이지당 평균 약 26바이트로 사실상 모든 페이지가 꽉 차 있습니다.
- DELETE나 UPDATE를 해도 `free_pct`는 바로 늘지 않습니다. 옛 버전은 dead tuple로 남아 `dead_pct`가 오르고, **정리된 뒤에야** `free_pct`가 늘어납니다.
- PK 인덱스: `tree_level` 2(루트 → 내부 → 리프 3단계), 리프 5,465페이지, `avg_leaf_density` 90%(B-tree 기본 fillfactor 90, 순차 증가 키라 정확히 90%씩 채움), `leaf_fragmentation` 0(리프가 물리적으로도 키 순서).

블로트 전 Seq Scan 블록 수:

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*) FROM orders WHERE amount + 0 < 0;
```

```
 Finalize Aggregate  (cost=29924.66..29924.67 rows=1 width=8) (actual time=101.594..103.699 rows=1 loops=1)
   Buffers: shared hit=64 read=15666
   I/O Timings: shared read=21.210
   ->  Gather  ...
         Workers Planned: 2
         Workers Launched: 2
         ->  Partial Aggregate  ...
               ->  Parallel Seq Scan on orders  (cost=0.00..28230.00 rows=277778 width=0) (actual time=92.375..92.375 rows=0 loops=3)
                     Filter: ((amount + '0'::numeric) < '0'::numeric)
                     Rows Removed by Filter: 666667
 Execution Time: 103.755 ms
```

- `amount`는 0~1000 사이라 결과는 0건입니다. 결과가 아니라 **테이블 전체를 읽은 블록 수**를 재려는 쿼리입니다. `+ 0`은 컬럼을 가공해 인덱스를 못 쓰게 해서 반드시 Seq Scan이 되게 합니다.
- 블록 합계 64 + 15,666 = **15,730** (원래 15,729 + 1번에서 쓰인 블록 15729).
- 대부분 `read`인 이유: 큰 테이블의 Seq Scan은 shared buffers 대신 256 KB 링 버퍼를 돌려 씁니다. 직전의 `pgstattuple`도 같은 방식이라 페이지가 캐시에 남지 않았습니다. 123 MB를 21 ms(약 5.8 GB/s)에 읽었으므로 실제로는 OS 페이지 캐시에서 온 것입니다. 비교는 hit/read 비율이 아니라 **합계 블록 수**로 합니다.

**절반(100만 행) 갱신:**

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 2 = 0;

SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+--------
    2000000 |    1000001 |   1000038 |           972 |            999066 | ... | 184 MB | 116 MB
```

```
 table_len | tuple_count | dead_tuple_count | dead_pct | free_pct
-----------+-------------+------------------+----------+----------
 184 MB    |     2000000 |          1000001 |     31.1 |      0.3

 version | tree_level | index_size | root_block_no | internal_pages | leaf_pages | empty_pages | deleted_pages | avg_leaf_density | leaf_fragmentation
---------+------------+------------+---------------+----------------+------------+-------------+---------------+------------------+--------------------
       4 |          2 |   89866240 |           412 |             40 |      10929 |           0 |             0 |            66.39 |                 50
```

```
 Finalize Aggregate  (cost=44374.01..44374.02 rows=1 width=8) (actual time=204.277..208.518 rows=1 loops=1)
   Buffers: shared hit=816 read=22772 dirtied=15259 written=13687
   I/O Timings: shared read=52.614 write=118.151
   ...
 Execution Time: 208.558 ms
```

**테이블**

| 항목 | 전 | 후 | 이유 |
|---|---|---|---|
| heap | 123 MB | **184 MB** | 빈 공간이 없어 새 버전 100만 개가 테이블 끝에 붙음 |
| `n_tup_newpage_upd` 증가 | | 999,040 | 거의 전부 다른 페이지로 감 |
| `n_tup_hot_upd` 증가 | | 960 | 남아 있던 약간의 빈 공간(407 kB)만큼만 HOT |
| `dead_pct` | 0.0 | **31.1** | 184 MB 중 약 3분의 1이 dead tuple |
| `free_pct` | 0.3 | **0.3** | dead tuple 자리는 VACUUM 전까지 빈 공간이 아님 |

**인덱스: 테이블보다 더 부풀었습니다**

| 항목 | 전 | 후 |
|---|---|---|
| idx 합계 | 58 MB | **116 MB** |
| PK `index_size` | 약 43 MB | 약 86 MB |
| `leaf_pages` | 5,465 | 10,929 |
| `avg_leaf_density` | 90.08% | **66.39%** |
| `leaf_fragmentation` | 0 | **50** |

- HOT이 아니라서 새 버전마다 **모든 인덱스**에 새 항목이 들어갔습니다.
- 짝수 `order_id`의 새 항목이 90% 찬 리프 **중간**에 끼어들어야 해서 거의 모든 리프가 반으로 쪼개졌습니다(page split). 쪼개진 두 페이지가 절반씩만 차 밀도가 66%가 됐고, 새 페이지는 파일 끝에 붙지만 키 순서로는 중간이라 단편화가 50%가 됐습니다.
- `idx_orders_customer_id`도 약 13 MB → 26 MB로 2배. `customer_id`는 바뀌지 않았지만 새 `ctid`를 가리키는 항목이 하나씩 더 생겼습니다.

**Seq Scan: 블록 1.5배, 시간 2배**

| 항목 | 전 | 후 |
|---|---|---|
| 블록 합계 | 15,730 | **23,588** |
| Execution Time | 104 ms | **209 ms** |
| `dirtied` / `written` | 없음 | **15,259 / 13,687** |

- 결과 행 수는 같아도 dead tuple까지 모두 읽어야 합니다.
- **SELECT가 페이지를 수정하고 디스크에 썼습니다.** 원인은 두 가지입니다.
  1. **힌트 비트:** UPDATE 커밋 후 처음 읽는 쿼리가 옛 버전에 `HEAP_XMAX_COMMITTED`, 새 버전에 `HEAP_XMIN_COMMITTED`를 기록합니다.
  2. **page pruning:** 거의 꽉 찬 페이지를 읽을 때, 정리 가능한 dead tuple이 있으면 그 자리에서 데이터를 지우고 슬롯을 DEAD(3)로 남깁니다. (4번의 `0 removed`로 확인)
- dirty 페이지 수(15,259)가 원래 페이지 수(15,730)와 거의 같은 것도 이 때문입니다. 링 버퍼를 다시 쓰기 전에 dirty 페이지를 먼저 디스크에 내려야 해서 `write=118 ms`가 추가됐습니다.

---

## 4. VACUUM: 공간 재사용

```sql
VACUUM (VERBOSE) orders;
```

```
INFO:  vacuuming "lab.public.orders"
INFO:  launched 1 parallel vacuum worker for index vacuuming (planned: 1)
INFO:  finished vacuuming "lab.public.orders": index scans: 1
pages: 0 removed, 23588 remain, 23588 scanned (100.00% of total)
tuples: 0 removed, 2000000 remain, 0 are dead but not yet removable
removable cutoff: 147757, which was 0 XIDs old when operation ended
frozen: 0 pages from table (0.00% of total) had 0 tuples frozen
index scan needed: 15730 pages from table (66.69% of total) had 999041 dead item identifiers removed
index "orders_pkey": pages: 10970 in total, 0 newly deleted, 0 currently deleted, 0 reusable
index "idx_orders_customer_id": pages: 3891 in total, 0 newly deleted, 0 currently deleted, 0 reusable
I/O timings: read: 190.894 ms, write: 95.946 ms
buffer usage: 48471 hits, 29317 misses, 29077 dirtied
WAL usage: 54125 records, 2 full page images, 10419227 bytes
system usage: CPU: user: 0.42 s, system: 0.28 s, elapsed: 0.83 s
```

**`0 removed`인데 `999041 dead item identifiers removed`인 이유**

- dead tuple의 **데이터는 VACUUM 전에 이미 page pruning으로 치워져 있었습니다.** 3번의 EXPLAIN Seq Scan이 꽉 찬 원래 페이지 15,730개를 읽으면서 정리하고 슬롯만 DEAD(3)로 남겼습니다.
- DEAD 슬롯은 인덱스가 가리키고 있어 바로 회수할 수 없습니다. VACUUM이 한 일은 "인덱스 항목 삭제 → DEAD 슬롯을 UNUSED로"였습니다.
- 1,000,001 − 960(HOT 옛 버전, REDIRECT로 정리되고 인덱스 항목이 없음) = **999,041**. 정확히 맞습니다.

| 줄 | 의미 |
|---|---|
| `index scan needed: 15730 pages (66.69%)` | DEAD 슬롯은 원래 페이지에만 있음. 끝에 붙은 7,858페이지는 살아 있는 새 버전뿐 |
| `index scans: 1` | 지울 항목 목록이 `maintenance_work_mem`에 한 번에 들어가 인덱스를 한 번만 훑음 (PG 17은 이 목록을 매우 작게 저장) |
| `launched 1 parallel vacuum worker` | 인덱스 2개를 리더와 워커가 나눠 정리 |
| `0 newly deleted` | 인덱스 항목은 지웠지만 페이지는 반납하지 않음. B-tree 페이지는 완전히 비어야 삭제 가능 |
| `pages: 0 removed` | 테이블 끝에 살아 있는 행이 있어 파일도 그대로 |

```sql
SELECT pg_stat_force_next_flush();
:stat
SELECT pg_size_pretty(table_len) AS table_len, dead_tuple_count,
       round(dead_tuple_percent::numeric, 1) AS dead_pct,
       round(free_percent::numeric, 1) AS free_pct
FROM pgstattuple('orders');
SELECT * FROM pgstatindex('orders_pkey');
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd |         last_vacuum          | ... | vacuum_count | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+------------------------------+-----+--------------+-----+--------+--------
    2000000 |          0 |   1000038 |           972 |            999066 | 2026-12-13 10:37:03.51359+00 | ... |            2 | ... | 184 MB | 116 MB

 table_len | dead_tuple_count | dead_pct | free_pct
-----------+------------------+----------+----------
 184 MB    |                0 |      0.0 |     31.4

 ... | index_size | ... | leaf_pages | ... | avg_leaf_density | leaf_fragmentation
-----+------------+-----+------------+-----+------------------+--------------------
 ... |   89866240 | ... |      10929 | ... |            45.19 |                 50
```

- `dead_pct` 31.1%가 거의 그대로 `free_pct` 31.4%로 옮겨 갔습니다. 파일 크기는 같고, 공간이 "죽은 행"에서 "재사용 가능한 빈 공간"으로 바뀌었습니다. VACUUM이 이 공간을 FSM에 기록해 다음 INSERT/UPDATE가 재사용합니다.
- PK 인덱스 밀도 66.39% → 45.19%: VACUUM 전 항목 300만 개 중 옛 버전을 가리키던 100만 개(**3분의 1**)가 빠져 66.39 × 2/3 ≈ 44%. 항목 수는 처음과 같은 200만인데 크기는 2배인 **인덱스 블로트**입니다. 줄이려면 `VACUUM FULL`이나 `REINDEX`가 필요합니다.

**나머지 절반 갱신 (재사용 확인):**

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 2 = 1;
SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+--------
    2000000 |    1000000 |   2000038 |        616718 |           1383320 | ... | 184 MB | 116 MB
```

| 항목 | 증가분 |
|---|---|
| heap / idx | **0 / 0** |
| `n_tup_hot_upd` | 615,746 (약 62%) |
| `n_tup_newpage_upd` | 384,254 (약 38%) |

- 첫 UPDATE는 테이블 61 MB, 인덱스 58 MB를 키웠는데, 같은 양의 이번 UPDATE는 **아무것도 키우지 않았습니다.** **VACUUM이 제때 돌면 테이블은 더 커지지 않습니다.**
- 인덱스도 non-HOT 38만 건의 새 항목이 밀도 45%로 비어 있던 리프에 들어가 분할이 없었습니다.
- HOT이 약 100%가 아니라 62%인 이유(추정): 원래 페이지마다 VACUUM이 비운 공간(짝수 옛 버전 약 63개분)과 이번에 필요한 공간(홀수 새 버전 약 63개분)이 **거의 같아** 마지막 한두 개가 넘칩니다. 넘친 새 버전은 FSM이 찾아 준 **뒤쪽 원래 페이지**의 공간을 먼저 쓰고, 그 페이지는 자기 차례에 더 많이 넘치는 연쇄가 생깁니다. 전체 공간은 충분해 테이블은 늘지 않았지만 페이지 단위로는 여유가 없었습니다.

```sql
VACUUM orders;   -- 다음 단계를 위해 정리
```

---

## 5. 오래 열린 트랜잭션이 VACUUM을 막는 상황

**[B]** 스냅샷을 잡은 채 트랜잭션을 열어 둡니다.

```sql
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM orders WHERE order_id < 10;
-- COMMIT 하지 않고 둠
```

> `READ COMMITTED`는 문장이 끝나면 스냅샷을 놓으므로 `REPEATABLE READ`로 재현합니다. 운영에서는 애플리케이션이 트랜잭션을 연 채 방치한 `idle in transaction` 세션이 흔한 원인입니다.

**[A]**

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 10 = 0;
VACUUM (VERBOSE) orders;
```

```
UPDATE 200000
INFO:  vacuuming "lab.public.orders"
INFO:  launched 1 parallel vacuum worker for index cleanup (planned: 1)
INFO:  finished vacuuming "lab.public.orders": index scans: 0
pages: 0 removed, 23592 remain, 11957 scanned (50.68% of total)
tuples: 0 removed, 2282352 remain, 200000 are dead but not yet removable
removable cutoff: 147843, which was 3 XIDs old when operation ended
frozen: 0 pages from table (0.00% of total) had 0 tuples frozen
index scan not needed: 0 pages from table (0.00% of total) had 0 dead item identifiers removed
...
```

| 줄 | 의미 |
|---|---|
| `0 removed`, `200000 are dead but not yet removable` | 방금 만든 dead tuple 20만 개를 하나도 못 지움 |
| `removable cutoff: 147843, 3 XIDs old` | 기준선이 [B]의 스냅샷에 묶여 있음. [B]를 오래 열어 둘수록 커짐 |
| `index scans: 0`, `parallel vacuum worker for index cleanup` | 지울 게 없어 인덱스 통계 갱신만 함 |
| `11957 scanned (50.68%)` | 직전 VACUUM 이후 바뀌지 않은 페이지는 visibility map을 보고 건너뜀 |
| `2282352 remain` | 살아 있는 200만 + 못 지운 20만 + 건너뛴 페이지 추정분. 딱 떨어지지 않음 |
| `23592 remain` | 23,588 → 23,592로 4페이지만 증가. 20만 행이 거의 기존 빈 공간에 들어감 |

**범인 찾기:**

```sql
SELECT pid, usename, state,
       backend_xid, backend_xmin, age(backend_xmin) AS xmin_age,
       now() - xact_start AS xact_duration,
       left(query, 50) AS last_query
FROM pg_stat_activity
WHERE backend_xmin IS NOT NULL
ORDER BY age(backend_xmin) DESC;
```

```
  pid  | usename  |        state        | backend_xid | backend_xmin | xmin_age |  xact_duration  |                    last_query
-------+----------+---------------------+-------------+--------------+----------+-----------------+--------------------------------------------------
 39347 | postgres | idle in transaction |             |       147843 |       12 | 00:00:53.099838 | SELECT count(*) FROM orders WHERE order_id < 10;
 37769 | postgres | active              |             |       147855 |        0 | 00:00:00        | SELECT pid, usename, state, ...
```

- pid 39347이 [B]입니다. `backend_xmin` 147843이 VACUUM의 `removable cutoff`와 같습니다.
- `backend_xid`가 비어 있습니다. **읽기만 하는 세션도 스냅샷만으로 VACUUM을 막습니다.**
- `xmin_age`가 1분 사이 3 → 12. 백그라운드 작업이 XID를 쓰고 있습니다.
- `last_query`는 지금 실행 중이 아니라 **마지막으로 실행한** 쿼리입니다.
- pid 37769는 조회 중인 [A] 자신입니다.

xmin을 붙잡는 다른 원인:

```sql
SELECT slot_name, xmin, catalog_xmin FROM pg_replication_slots;
SELECT gid, prepared, owner FROM pg_prepared_xacts;
```

```
 slot_name | xmin | catalog_xmin
-----------+------+--------------
(0 rows)

 gid | prepared | owner
-----+----------+-------
(0 rows)
```

| 확인 대상 | 원인이 될 때 |
|---|---|
| `pg_stat_activity` | 오래 열린 트랜잭션 (`idle in transaction`) |
| `pg_replication_slots` | 소비자가 멈춘 복제 슬롯. 세션 종료로 안 풀리고 슬롯을 지워야 함 (시나리오 6) |
| `pg_prepared_xacts` | 끝내지 않은 2PC 트랜잭션. 재시작 후에도 남고 세션 목록에 안 보임 |
| (스탠바이) | `hot_standby_feedback = on`일 때 스탠바이의 오래된 쿼리 |

**해결:**

```sql
SELECT pg_terminate_backend(39347);
```

```
 pg_terminate_backend
----------------------
 t
```

- 같은 롤의 세션이라 슈퍼유저 없이 종료할 수 있습니다. 다른 롤은 슈퍼유저나 `pg_signal_backend` 롤이 필요합니다.
- `pg_cancel_backend`는 실행 중인 **쿼리만** 취소합니다. `idle in transaction`에는 취소할 쿼리가 없어 효과가 없으므로 세션을 끊는 `pg_terminate_backend`를 씁니다. 끊긴 세션의 트랜잭션은 롤백됩니다.

[B] 화면:

```
lab=*> commit;
FATAL:  terminating connection due to administrator command
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
The connection to the server was lost. Attempting reset: Succeeded.
```

- 클라이언트는 **다음 요청을 보낼 때** 연결이 끊긴 것을 압니다. 서버가 죽은 것이 아닙니다.
- `COMMIT`은 실행되지 않았고 트랜잭션은 이미 롤백됐습니다. psql이 자동으로 새 세션(새 pid)에 다시 접속했습니다. 커넥션 풀도 끊긴 연결을 다음에 쓰는 순간 에러가 납니다.

**[A]** 다시 VACUUM

```sql
VACUUM (VERBOSE) orders;
```

```
INFO:  finished vacuuming "lab.public.orders": index scans: 1
pages: 0 removed, 23592 remain, 11957 scanned (50.68% of total)
tuples: 200000 removed, 2287116 remain, 0 are dead but not yet removable
removable cutoff: 147875, which was 0 XIDs old when operation ended
index scan needed: 7858 pages from table (33.31% of total) had 199320 dead item identifiers removed
index "orders_pkey": pages: 10970 in total, 0 newly deleted, 0 currently deleted, 0 reusable
index "idx_orders_customer_id": pages: 3891 in total, 0 newly deleted, 0 currently deleted, 0 reusable
...
system usage: CPU: user: 0.18 s, system: 0.15 s, elapsed: 0.39 s
```

- 이번에는 `200000 removed`: UPDATE 후 Seq Scan이 없어 page pruning이 미리 정리하지 않았고 VACUUM이 직접 지웠습니다. 4번의 `0 removed`가 Seq Scan 때문이었다는 확인입니다.
- 200,000 − 199,320 = **680**: HOT 옛 버전 수(REDIRECT로 정리, 인덱스 정리 대상 아님). 이번 UPDATE는 99.7%가 non-HOT이었습니다.
- dead tuple이 있는 페이지 **7,858개** = 3번에서 테이블 끝에 붙은 페이지 수. `% 10 = 0`은 모두 짝수 행이고, 짝수 행의 최신 버전은 그 꽉 찬 끝 페이지들에 있어 HOT이 불가능했습니다.

> **예방 설정:** `idle_in_transaction_session_timeout`을 설정하면 트랜잭션을 연 채 놀고 있는 세션을 서버가 자동으로 끊습니다. 예: `ALTER DATABASE lab SET idle_in_transaction_session_timeout = '5min';` (이번 실습에서는 생략)

---

## 6. autovacuum 임계값과 테이블 단위 튜닝

```sql
SELECT s.relname,
       s.n_dead_tup,
       c.reltuples::bigint,
       current_setting('autovacuum_vacuum_threshold')::int
         + current_setting('autovacuum_vacuum_scale_factor')::float * c.reltuples
         AS vacuum_threshold,
       c.reloptions,
       s.last_autovacuum
FROM pg_stat_user_tables s
JOIN pg_class c ON c.oid = s.relid
WHERE s.relname = 'orders';
```

```
 relname | n_dead_tup | reltuples | vacuum_threshold |         reloptions         |        last_autovacuum
---------+------------+-----------+------------------+----------------------------+-------------------------------
 orders  |          0 |   2287116 |         457473.2 | {autovacuum_enabled=false} | 2026-12-12 10:03:33.758299+00
```

- 임계값이 400,050이 아니라 **457,473**: `reltuples`가 실제(200만)보다 큰 2,287,116이기 때문입니다.
- 직전 VACUUM이 페이지의 50.68%만 읽고 나머지는 visibility map으로 건너뛰었습니다. 읽은 페이지는 새 버전이 몰린 페이지라 행 밀도가 높았고, 그 밀도로 전체를 추정해 부풀었습니다. 다음 ANALYZE나 전체를 읽는 VACUUM이 바로잡습니다.

이 테이블만 autovacuum을 켜고 scale factor를 1%로 낮춥니다.

```sql
ALTER TABLE orders SET (autovacuum_enabled = true,
                        autovacuum_vacuum_scale_factor = 0.01);
```

새 임계값 = 50 + 0.01 × 2,287,116 ≈ **22,921** (위 계산 쿼리는 전역 설정만 보므로 직접 계산).

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 40 = 0;
SELECT pg_stat_force_next_flush();
:stat
```

**[B]** 진행 상황 관찰 (빨리 끝나 못 볼 수도 있음):

```sql
SELECT pid, relid::regclass, phase, heap_blks_total, heap_blks_scanned, heap_blks_vacuumed,
       index_vacuum_count, dead_tuple_bytes
FROM pg_stat_progress_vacuum
\watch 2
```

약 1분 후 **[A]**:

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd |          last_vacuum          |        last_autovacuum        | vacuum_count | autovacuum_count |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-------------------------------+-------------------------------+--------------+------------------+--------+--------
    2121985 |          0 |   2250038 |        617763 |           1632275 | 2026-12-13 10:46:46.166034+00 | 2026-12-14 01:20:34.872383+00 |            5 |                4 | 184 MB | 116 MB
```

- `last_autovacuum` UTC 01:20:34 = 시드니 12:20:34, `autovacuum_count` 3 → 4. UPDATE 후 1분 안에 돌았습니다.
- `vacuum_count` 5: 4번에서 2번, 5번에서 3번 직접 실행한 VACUUM.
- heap/idx 그대로: 5번 VACUUM이 비운 공간에 새 버전이 들어갔습니다.
- 증가분: upd 50,000 = hot 365 + newpage 49,635. `% 40 = 0`도 짝수 행이라 5번과 같은 이유로 HOT이 거의 없었습니다.
- **기본값(임계값 약 45만)이었다면** dead tuple 5만 개로는 autovacuum이 돌지 않았습니다.

> **운영 팁**
> - 쓰기가 많은 큰 테이블은 `autovacuum_vacuum_scale_factor`를 0.01~0.05로 낮추는 것이 일반적입니다.
> - autovacuum이 너무 느리면 `autovacuum_vacuum_cost_limit`을 올립니다.
> - PG 17부터 VACUUM이 dead tuple ID를 저장하는 구조가 바뀌어 메모리를 훨씬 적게 쓰고, `maintenance_work_mem`의 1 GB 제한도 없어졌습니다.

---

## 7. VACUUM FULL: 공간 회수와 락

```sql
SELECT pg_relation_filenode('orders') AS filenode,
       pg_relation_filepath('orders') AS filepath;
```

```
 filenode |     filepath
----------+------------------
    18103 | base/18055/18103
```

- `filepath`는 데이터 디렉터리 기준 경로이고, `18055`는 `lab` DB의 OID입니다.
- 지금은 `filenode`가 테이블 OID와 같은 18103입니다. 한 번도 파일을 새로 쓰지 않았기 때문입니다. TOAST 테이블 이름 `pg_toast_18103`은 원래 테이블의 **OID**를 따릅니다.
- 컨테이너에서 `ls -l /var/lib/postgresql/data/base/18055/18103*`로 본체, `_fsm`(빈 공간 맵), `_vm`(visibility map) 파일을 볼 수 있습니다.

**락 줄서기 재현:**

```sql
-- [B]
BEGIN;
SELECT count(*) FROM orders WHERE order_id < 10;

-- [A]
VACUUM (FULL, VERBOSE) orders;      -- 대기

-- [C]
SELECT * FROM orders WHERE order_id = 1;   -- 대기
```

**[ADMIN]**

```sql
SELECT pid, state, wait_event_type, wait_event,
       pg_blocking_pids(pid) AS blocked_by,
       left(query, 40) AS query
FROM pg_stat_activity
WHERE datname = 'lab' AND pid <> pg_backend_pid()
ORDER BY pid;

SELECT pid, mode, granted
FROM pg_locks
WHERE relation = 'orders'::regclass
ORDER BY granted DESC, pid;
```

```
  pid   |        state        | wait_event_type | wait_event | blocked_by |                  query
--------+---------------------+-----------------+------------+------------+------------------------------------------
  34925 | idle                | Client          | ClientRead | {}         | GRANT pg_stat_scan_tables TO postgres;
  37769 | idle                | Client          | ClientRead | {}         | VACUUM (VERBOSE) orders;
  39564 | idle                | Client          | ClientRead | {}         |
 115824 | active              | Lock            | relation   | {115860}   | VACUUM (FULL, VERBOSE) orders;
 115860 | idle in transaction | Client          | ClientRead | {}         | SELECT count(*) FROM orders WHERE order_
 115869 | active              | Lock            | relation   | {115824}   | SELECT * FROM orders WHERE order_id = 1;

  pid   |        mode         | granted
--------+---------------------+---------
 115860 | AccessShareLock     | t
 115824 | AccessExclusiveLock | f
 115869 | AccessShareLock     | f
```

```
[B] 115860  AccessShareLock      보유
      ↑ 막힘
[A] 115824  AccessExclusiveLock  대기 (blocked_by = [B])
      ↑ 막힘
[C] 115869  AccessShareLock      대기 (blocked_by = [A])
```

- [C]가 원하는 `AccessShareLock`은 [B]와 충돌하지 않지만, 앞에 줄 선 [A] 때문에 기다립니다. PostgreSQL 락은 **줄 선 순서대로** 주며, 새치기를 허용하면 강한 락이 영원히 못 받을 수 있기 때문입니다.
- 트랜잭션 하나를 열어 둔 세션 + `VACUUM FULL`/`ALTER TABLE`이 겹치면 **그 테이블의 모든 조회가 멈춥니다.** VACUUM FULL은 시작도 못 했는데 서비스 장애가 나는 패턴입니다. (시나리오 3과 연결)
- `pg_blocking_pids()`는 줄서기까지 반영해 [C]를 막는 세션으로 바로 앞의 [A]를 보여줍니다.
- 나머지 idle 세션(34925, 37769, 39564)은 앞 단계에서 쓰던 세션으로 락을 잡고 있지 않습니다.

**[B]** `COMMIT;` 후 [A]:

```
INFO:  vacuuming "public.orders"
INFO:  "public.orders": found 0 removable, 2000000 nonremovable row versions in 23592 pages
DETAIL:  0 dead row versions cannot be removed yet.
CPU: user: 0.44 s, system: 0.41 s, elapsed: 0.94 s.
VACUUM
```

- 출력 형식이 다른 것은 VACUUM FULL이 내부적으로 `CLUSTER`와 같은 코드로 테이블을 새로 쓰기 때문입니다.
- `0 removable`: 6번의 autovacuum이 이미 정리했습니다.
- `2000000 nonremovable`: 행을 하나하나 복사하므로 추정치가 아닌 **정확한 값**입니다.
- 주의: 오래 열린 트랜잭션이 볼 수 있는 dead tuple은 지우지 못하고 **그대로 새 파일에 복사**합니다. 공간도 못 줄이고 락만 오래 잡게 되므로 실행 전에 5번의 조회를 먼저 합니다.

```sql
:stat
SELECT pg_relation_filenode('orders') AS filenode;
SELECT pg_size_pretty(table_len) AS table_len, round(free_percent::numeric, 1) AS free_pct
FROM pgstattuple('orders');
```

```
 n_live_tup | n_dead_tup | n_tup_upd | ... |          last_vacuum          | ... | vacuum_count | ... |  heap  |  idx
------------+------------+-----------+-----+-------------------------------+-----+--------------+-----+--------+-------
    2121985 |          0 |   2250038 | ... | 2026-12-13 10:46:46.166034+00 | ... |            5 | ... | 123 MB | 58 MB

 filenode
----------
    18281

 table_len | free_pct
-----------+----------
 123 MB    |      0.3
```

| 항목 | 전 | 후 |
|---|---|---|
| heap | 184 MB | **123 MB** |
| idx | 116 MB | **58 MB** (인덱스도 다시 만들어 블로트 제거) |
| `filenode` | 18103 | **18281** (OID는 그대로, 데이터 파일만 교체) |
| `free_pct` | 31.4 | **0.3** (시작 상태와 같음) |

- VACUUM FULL은 새 파일에 살아 있는 행만 꽉 채워 쓰고, 커밋 시 `relfilenode`를 바꾼 뒤 옛 파일을 지웁니다. 작업 중에는 두 파일이 동시에 있어 **테이블 크기만큼 디스크가 더 필요**합니다.
- `last_vacuum`, `vacuum_count`, `n_live_tup`은 바뀌지 않았습니다. VACUUM FULL은 통계상 VACUUM으로 집계되지 않고 `pg_stat_user_tables`의 추정치도 갱신하지 않습니다(`pg_class.reltuples`는 갱신). **`last_vacuum`만 보고 VACUUM FULL 이력을 판단하면 틀릴 수 있습니다.**

> **실무 대안**
> - `SET lock_timeout = '3s';` 후 실행해 오래 막히면 포기하게 합니다. 뒤에 줄 선 조회도 풀립니다.
> - 서비스를 멈출 수 없으면 `pg_repack` 확장을 씁니다. (Supabase에서 사용 가능)
> - 인덱스만 부풀었으면 `REINDEX INDEX CONCURRENTLY <인덱스명>;`

---

## 8. fillfactor와 HOT 업데이트

### HOT 업데이트란

**HOT(Heap-Only Tuple) 업데이트**는 UPDATE로 만든 새 행 버전을 **테이블(heap)에만** 쓰고, **인덱스에는 새 항목을 추가하지 않는** 업데이트입니다. 새 버전이 인덱스 없이 heap에만 있는 튜플이라 "Heap-Only Tuple"이라고 부릅니다.

| | 일반(non-HOT) UPDATE | HOT UPDATE |
|---|---|---|
| 새 버전 위치 | 아무 페이지 (빈 공간이 있는 곳) | 옛 버전과 **같은 페이지** |
| 인덱스 | **모든 인덱스**에 새 `ctid` 항목 추가 | 그대로 (옛 버전을 가리키는 항목 계속 사용) |
| 새 버전 찾는 법 | 인덱스 항목이 바로 가리킴 | 인덱스 → 옛 버전 → `t_ctid`를 따라 새 버전 (HOT 체인) |
| 통계 카운터 | `n_tup_newpage_upd` 등 | `n_tup_hot_upd` |

**HOT이 되는 조건 (둘 다 만족)**

1. **인덱스가 참조하는 컬럼의 값이 하나도 바뀌지 않는다.** 키 컬럼, `INCLUDE` 컬럼, 표현식 인덱스의 컬럼, 부분 인덱스 조건의 컬럼이 모두 해당합니다. (PG 16부터 BRIN 같은 요약형 인덱스 컬럼은 HOT을 막지 않음)
2. **같은 페이지에** 새 버전이 들어갈 빈 공간이 있다.

- 조건 1은 SQL 문장이 아니라 **실제 값**으로 판단합니다. `SET customer_id = customer_id`처럼 같은 값을 넣으면 HOT이 될 수 있습니다.
- 조건 1만으로는 부족합니다. 이 실습의 `amount`는 어떤 인덱스에도 없지만, 8-1(ff100)에서는 페이지에 자리가 없어 HOT이 0.3%였습니다.

**같은 페이지의 빈 공간은 어디서 생기나 (네 가지 경우)**

| # | 경우 | 빈 공간 | HOT 가능 | 실습에서 본 곳 |
|---|---|---|---|---|
| 1 | fillfactor로 비워 둔 공간 | 처음부터 페이지마다 일정 비율을 남김 | 가능 | 8-2: 흩어진 행 갱신 HOT 99.99% |
| 2 | VACUUM이 정리한 공간 | dead tuple을 지우고 FSM에 등록 | 가능 | 4번: VACUUM 후 홀수 행 UPDATE HOT 약 62% |
| 3 | page pruning이 정리한 공간 | 꽉 찬 페이지를 읽을 때 그 자리에서 정리 | 가능 | 4번: Seq Scan이 미리 정리해 VACUUM이 `0 removed` |
| 4 | 정리되기 전의 dead tuple | 지워진 행이지만 아직 자리를 차지 | **불가** | 3번: `dead_pct` 31%인데 `free_pct` 0.3% |

4번 경우가 생기는 이유: VACUUM이나 page pruning이 아직 돌지 않았거나, 그 dead tuple을 볼 수 있는 오래 열린 트랜잭션이 있어 정리할 수 없습니다(5번).

> **요약:** 지운 행은 **정리된 뒤에야** 빈 공간이 되고, 그 공간이나 fillfactor로 남긴 공간이 같은 페이지에 있어야 HOT이 됩니다.

**페이지 안에서 보이는 모습** (2번 실습)

```
UPDATE 직후                     VACUUM 또는 page pruning 후
lp 2: 옛 버전  ──┐               lp 2: REDIRECT → lp 4   (인덱스가 가리키는 체인 입구)
  HEAP_HOT_UPDATED │
lp 4: 새 버전  ◀──┘               lp 4: 새 버전
  HEAP_ONLY_TUPLE
```

**HOT의 이점**

- **인덱스 블로트가 없습니다.** 인덱스에 항목을 추가하지 않아 페이지 분할도 없습니다. (3번에서 non-HOT으로 인덱스가 2배가 된 것과 비교)
- **UPDATE가 빠르고 WAL이 적습니다.**
- **VACUUM 없이도 공간이 회수됩니다.** HOT 버전은 page pruning만으로 정리되고 그 자리를 바로 재사용합니다. non-HOT 버전은 인덱스 항목을 지워야 하므로 VACUUM이 필요합니다.

**HOT 비율 높이는 법**

- 자주 바뀌는 컬럼(상태값, 카운터, 수정 시각)에는 꼭 필요하지 않으면 인덱스를 만들지 않습니다.
- `fillfactor`를 낮춰 페이지마다 여유 공간을 남깁니다.
- VACUUM이 제때 돌게 해서 페이지 안의 dead tuple 공간을 계속 비워 줍니다.
- 모니터링: `n_tup_hot_upd / n_tup_upd` 비율이 낮은 테이블이 튜닝 대상입니다.

### 8-1. fillfactor 100 (VACUUM FULL 직후, 꽉 찬 페이지)

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 20 = 0;
SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+-------
    2121985 |     100000 |   2350038 |        618034 |           1732004 | ... | 129 MB | 58 MB
```

| 항목 | 증가분 |
|---|---|
| hot / newpage | **271 (0.3%) / 99,729** |
| heap | 123 → **129 MB** |
| idx | 58 → **58 MB** |

- 인덱스가 커지지 않은 이유: VACUUM FULL이 인덱스를 다시 만들며 B-tree 기본 fillfactor 90에 따라 리프마다 10%를 비워 뒀습니다. 리프당 약 360항목 중 약 18개(20개 중 1개)가 추가되어 비워 둔 공간(약 50항목분)에 들어갔습니다. 3번(2개 중 1개, 리프당 약 180개)은 이 여유를 넘어 모든 리프가 쪼개졌습니다. **인덱스는 이미 fillfactor로 블로트를 막고 있었습니다.**

> **실행 중 실수:** 처음에 UPDATE 전 `:stat`을 붙여 카운터가 그대로였습니다. 정상이면 `UPDATE 100000`이 출력됩니다. `pg_stat_force_next_flush()`는 **실행한 세션 자신**의 통계만 바로 내보내므로 UPDATE와 같은 세션에서 실행합니다.

### 8-2. fillfactor 90

```sql
ALTER TABLE orders SET (fillfactor = 90);
VACUUM FULL orders;
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |        last_autovacuum        | ... | autovacuum_count |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+-------------------------------+-----+------------------+--------+-------
    2000000 |          0 |   2350038 |        618034 |           1732004 | ... | 2026-12-14 01:27:35.843763+00 | ... |                5 | 137 MB | 58 MB
```

- heap 137 MB ≈ 123 MB ÷ 0.9. 페이지마다 10%를 비웠습니다.
- 그 사이 autovacuum이 돌았습니다(시드니 12:27:35). 6번에서 낮춘 scale factor 설정이 남아 있어 8-1의 dead tuple 10만 개(임계값 약 2만 초과)를 1분 안에 정리했습니다. 테이블 전체를 읽어 `n_live_tup`도 200만으로 바로잡혔습니다.

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 20 = 0;
SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+--------+-------
    2000000 |     100000 |   2450038 |        629547 |           1820491 | ... | 143 MB | 58 MB
```

- 예상(HOT 거의 100%)과 달리 **hot 11,513 (11.5%) / newpage 88,487**, heap +6 MB.

### 8-3. 원인: 갱신 대상이 한쪽에 몰려 있었다

```sql
SELECT count(*)                                   AS rows,
       count(DISTINCT (ctid::text::point)[0]::int) AS pages,
       min((ctid::text::point)[0]::int)            AS first_blk,
       max((ctid::text::point)[0]::int)            AS last_blk
FROM orders WHERE order_id % 20 = 0;
```

```
  rows  | pages | first_blk | last_blk
--------+-------+-----------+----------
 100000 |  1916 |         5 |    18263
```

- 고르게 퍼져 있다면 거의 모든 페이지(약 18,300개)에 5~6개씩 있어야 하는데, 약 10%의 페이지에 몰려 있습니다.
- 과정:
  1. 8-1에서 `% 20 = 0` 10만 행의 새 버전이 전부 테이블 끝 새 페이지로 갔습니다. 그 페이지들에는 **`% 20 = 0` 행만** 있었습니다.
  2. VACUUM FULL은 행을 `order_id` 순서가 아니라 **원래 파일의 물리 순서대로** 복사하므로, 새 파일의 마지막 약 7 MB도 그 행들만으로 채워졌습니다.
  3. 8-2의 UPDATE는 그 페이지의 행을 **모두** 갱신하려 했고, 비워 둔 10%(약 800바이트)에는 약 114행 중 12개 정도만 들어갑니다. 12 ÷ 114 ≈ 10.5% ≈ 실제 11.5%.
- 1,916페이지 구성: VACUUM FULL 직후 `% 20 = 0`만 있던 약 880페이지(HOT 11,513개가 남음) + 이번에 다른 페이지로 간 88,487개가 채운 끝 페이지 약 780개(새 페이지도 fillfactor 90 준수) + FSM이 찾아 준 앞쪽 페이지에 흩어진 일부(`first_blk` 5).

**고르게 흩어진 행으로 다시 비교:**

홀수 행은 3번 이후 한 번도 옮겨지지 않아 앞쪽 페이지에 고르게 퍼져 있습니다.

```sql
UPDATE orders SET amount = amount + 1 WHERE order_id % 40 = 1;
SELECT pg_stat_force_next_flush();
:stat
```

```
 n_live_tup | n_dead_tup | n_tup_upd | n_tup_hot_upd | n_tup_newpage_upd | ... |        last_autovacuum        | ... | autovacuum_count |  heap  |  idx
------------+------------+-----------+---------------+-------------------+-----+-------------------------------+-----+------------------+--------+-------
    2000000 |      50000 |   2500038 |        679544 |           1820494 | ... | 2026-12-14 01:29:36.909076+00 | ... |                6 | 143 MB | 58 MB
```

- **hot 49,997 (99.99%) / newpage 3**, heap과 idx 변화 없음.
- autovacuum(시드니 12:29:36)이 이 UPDATE 전에 직전 dead tuple 10만 개를 정리했습니다.

| 경우 | HOT 비율 | heap 증가 |
|---|---|---|
| ff100, `% 20 = 0` | 0.3% | +6 MB |
| ff90, `% 20 = 0` (쏠린 행) | 11.5% | +6 MB |
| ff90, `% 40 = 1` (흩어진 행) | **99.99%** | **0** |

> - fillfactor는 갱신 대상이 페이지마다 조금씩 **흩어져 있을 때** 효과가 큽니다.
> - 같은 행 집합을 반복 갱신하면 그 행들이 테이블 끝으로 모여 효과가 떨어집니다. fillfactor를 더 낮추거나(70~80) VACUUM으로 빈 공간을 계속 만들어 줘야 합니다.
> - **트레이드오프:** fillfactor를 낮추면 테이블이 처음부터 커지고 Seq Scan 비용도 늘어납니다. 같은 행을 자주 UPDATE하는 테이블에 70~90, INSERT 위주 테이블은 100.

---

## 9. XID 나이와 FREEZE

```sql
SELECT relname, age(relfrozenxid) AS xid_age,
       current_setting('autovacuum_freeze_max_age') AS freeze_max_age
FROM pg_class WHERE relname = 'orders';

SELECT datname, age(datfrozenxid) AS xid_age
FROM pg_database ORDER BY 2 DESC;
```

```
 relname | xid_age | freeze_max_age
---------+---------+----------------
 orders  |     117 | 200000000

   datname   | xid_age
-------------+---------
 template1   |  157855
 template0   |  157855
 postgres    |  157855
 _supabase   |  157855
 lab         |  157855
 lab_restore |  157855
```

- `orders` 117: VACUUM FULL과 이후 autovacuum이 `relfrozenxid`를 거의 현재로 앞당겼습니다.
- 모든 DB가 157,855: `datfrozenxid`는 DB 안 모든 테이블(시스템 카탈로그 포함) 중 가장 오래된 `relfrozenxid`입니다. 아직 어느 DB도 이 값을 앞당긴 적이 없어 클러스터 생성 시점 값에 머물러 있으므로, 사실상 **이 클러스터가 지금까지 쓴 XID 총량**입니다. 2억의 약 0.08%.
- 하루 사이 약 1만 개(147,875 → 157,855)를 썼고 대부분 Supabase 백그라운드 작업입니다. 운영 DB는 초당 수천 개씩 써서 며칠 만에 2억에 닿기도 해 이 값을 모니터링합니다.
- `lab_restore`는 시나리오 4에서 만든 DB입니다. `template0`은 접속 불가 DB라 autovacuum이 관리합니다.

```sql
VACUUM (FREEZE, VERBOSE) orders;
SELECT relname, age(relfrozenxid) FROM pg_class WHERE relname = 'orders';
```

```
INFO:  aggressively vacuuming "lab.public.orders"
INFO:  launched 1 parallel vacuum worker for index cleanup (planned: 1)
INFO:  finished vacuuming "lab.public.orders": index scans: 0
pages: 0 removed, 18264 remain, 11294 scanned (61.84% of total)
tuples: 0 removed, 1984067 remain, 0 are dead but not yet removable
removable cutoff: 158592, which was 0 XIDs old when operation ended
new relfrozenxid: 158592, which is 123 XIDs ahead of previous value
frozen: 11264 pages from table (61.67% of total) had 150000 tuples frozen
index scan bypassed: 2 pages from table (0.01% of total) have 3 dead item identifiers
I/O timings: read: 53.062 ms, write: 24.095 ms
buffer usage: 19356 hits, 3248 misses, 11266 dirtied
WAL usage: 22527 records, 11266 full page images, 78957144 bytes
system usage: CPU: user: 0.11 s, system: 0.19 s, elapsed: 0.39 s
...
 relname | age
---------+-----
 orders  |   0
```

| 줄 | 의미 |
|---|---|
| `aggressively vacuuming` | FREEZE 옵션은 aggressive 모드. "모두 보임"만 표시된 페이지도 읽고 "모두 얼려짐(all-frozen)" 페이지만 건너뜀. wraparound 방지 autovacuum도 이 모드 |
| `150000 tuples frozen` | 8-2의 UPDATE 10만 + 5만 = 15만. VACUUM FULL은 행을 나이와 관계없이 얼리며, 그 뒤 autovacuum이 VM에 all-frozen을 표시해 약 38% 페이지를 건너뜀. 이번에 얼린 것은 VACUUM FULL 이후 새로 생긴 버전뿐 |
| `index scan bypassed: 3 dead item identifiers` | 정리할 인덱스 항목이 너무 적어 인덱스 전체를 훑지 않고 미룸 (PG 14+) |
| `11266 full page images, 78957144 bytes` | 행 15만 개를 얼리는 데 WAL 약 **79 MB**. 체크포인트 후 처음 수정하는 페이지는 8 KB 전체를 기록(11,266 × 8 KB ≈ 88 MB) |
| `age = 0` | 모든 행이 얼었거나 기준선 이후에 생김 |

> 큰 테이블에 wraparound 방지 VACUUM이 돌면 테이블 크기만큼 WAL이 쏟아져 디스크, 아카이빙, 복제 지연에 영향을 줍니다. 평소 autovacuum이 조금씩 얼려 두도록 하는 것이 중요합니다. (시나리오 4, 6과 연결)

얼린 행의 플래그 확인 (선택, **[ADMIN]**):

```sql
SELECT h.lp, h.t_xmin, f.raw_flags, f.combined_flags
FROM heap_page_items(get_raw_page('orders', 0)) h,
     heap_tuple_infomask_flags(h.t_infomask, h.t_infomask2) f
LIMIT 3;
```

`raw_flags`에 `HEAP_XMIN_COMMITTED`와 `HEAP_XMIN_INVALID`가 함께, `combined_flags`에 `HEAP_XMIN_FROZEN`이 보이고, `t_xmin`에는 원래 XID가 남아 있습니다.

### 9-1. XID wraparound의 원리

**XID는 순환 번호입니다.** 행 헤더에 `xmin`, `xmax`를 32비트(4바이트)로 저장하므로 약 42억 개를 다 쓰면 다시 처음(3)으로 돌아옵니다. 0, 1, 2는 예약값(무효, 초기화용, 옛 frozen 표시)입니다. 숫자만 보고는 앞뒤를 알 수 없어서 **현재 XID 기준으로 뒤쪽 약 21억은 과거, 앞쪽 약 21억은 미래**로 해석합니다. 실제로 미래 XID를 가진 행이 있는 것이 아니라, 원 위에서 앞뒤를 정하기 위한 해석 규칙입니다.

**작은 숫자로 본 예:** XID가 0~99, 현재 기준 뒤로 50개는 과거, 앞으로 49개는 미래. 행은 XID 10이 만들었습니다.

현재 XID = 30 (행이 보임):

```
          과거 50개                     현재           미래 49개
[ 80 … 99, 0 … 10 … 29 ]  ─  30  ─  [ 31 … 79 ]
              ↑
          행 생성(10)
```

- 현재(30)는 행을 만든 시점(10)보다 20만큼 후, 즉 XID 10은 현재보다 20만큼 **과거**입니다. 과거에 커밋된 트랜잭션이 만든 행이므로 보입니다.

현재 XID = 61 (행이 사라짐):

```
     과거 50개            현재           미래 49개
[ 11 … 60 ]  ─  61  ─  [ 62 … 99, 0 … 10 ]
                                       ↑
                                   행 생성(10)
```

- 61에서 뒤로 50칸은 11까지라 10은 과거 범위를 벗어납니다. 앞으로 세면 62 … 99, 0 … 10으로 49칸이라 **미래**로 판단됩니다.

```
현재 60:  과거 [ 10 … 59 ]   → 10은 과거 맨 끝       → 보임
현재 61:  과거 [ 11 … 60 ]   → 10이 밀려나 미래로    → 안 보임
```

**61이 되어도 행 자체는 바뀌지 않습니다.**

```
행 헤더 (디스크)         현재 XID    비교 결과        조회
t_xmin = 10              60          10은 과거        보임
t_xmin = 10 (그대로)     61          10은 미래        안 보임
```

**"사라진다"의 의미:** `SELECT`, `UPDATE`, `DELETE`는 행 버전을 하나씩 읽을 때마다 가시성 검사(`xmin`이 과거이고 커밋됐나, `xmax`가 비었거나 아직 안 지워졌나)를 합니다. 61에서는 이 검사에서 건너뛰는 행이 됩니다. 데이터는 디스크에 있지만 "아직 생기지 않은 행"으로 취급됩니다.

| SQL | 현재 60 | 현재 61 |
|---|---|---|
| `SELECT * FROM orders WHERE order_id = 1` | 1행 | **0행** |
| `SELECT count(*) FROM orders` | 2,000,000 | **1,999,999** |
| `UPDATE orders ... WHERE order_id = 1` | `UPDATE 1` | **`UPDATE 0`** |
| `pageinspect`로 페이지 보기 | 행 있음 | **행 있음** |

1번 실습에서 [B]가 커밋되지 않은 130738의 새 버전을 못 본 것과 같은 검사입니다. wraparound는 이 검사가 **오래된 행에 잘못된 답**을 내는 경우입니다.

**행에는 몇 바퀴째 번호인지 적혀 있지 않습니다.** 그래서 "지난 바퀴의 행이니 따로 검사한다"는 불가능하고, 설계를 거꾸로 합니다.

```
규칙: 얼리지 않은 행의 xmin은 현재에서 21억 이상 멀어지면 안 된다
방법: 그 전에 VACUUM이 FREEZE해서 숫자 비교 대상에서 뺀다
```

| 행 상태 | 검사 방식 |
|---|---|
| 얼리지 않은 행 | `xmin`을 현재 XID와 순환 비교 (21억 안쪽이라는 보장이 있어 항상 맞음) |
| 얼린 행 | 숫자 비교를 하지 않고 무조건 과거로 처리 |

**FREEZE는 행에 플래그를 답니다.**

```
FREEZE 전:  t_xmin = 10,  플래그: HEAP_XMIN_COMMITTED
FREEZE 후:  t_xmin = 10,  플래그: HEAP_XMIN_COMMITTED + HEAP_XMIN_INVALID
                                  = HEAP_XMIN_FROZEN
```

- 원래 함께 성립할 수 없는 "커밋됨 + 무효" 조합을 frozen 표시로 씁니다.
- `t_xmin` 값은 추적용으로 남깁니다. (PG 9.4 전에는 특수값 2로 덮어씀)
- 얼린 행은 **언제 얼려졌는지 모릅니다.** 행에는 플래그 비트만 바뀌고 시각이나 XID를 따로 적지 않습니다. 테이블 단위로는 `relfrozenxid`(이 XID보다 오래된 행은 모두 얼려짐)와 `last_vacuum`/`last_autovacuum`이 단서입니다. 생성 시각은 `track_commit_timestamp`를 켜야 XID별로 남고, 이것도 오래된 기록은 지워집니다.

**실제로는 61까지 가지 않습니다.** 얼리지 않은 행이 한계에 가까워지면 경고를 내고, 한계 약 300만 XID 전에는 **새 쓰기 트랜잭션을 거부**합니다. 행이 사라지는 대신 쓰기를 멈추는 쪽을 택합니다. 그 전에 `autovacuum_freeze_max_age`(2억)에서 강제 FREEZE가 먼저 돌기 때문에 정상 운영에서는 거기까지 가지 않습니다.

### 9-2. 왜 4바이트 + FREEZE인가

- **xid8:** PostgreSQL 내부에는 64비트 XID도 있습니다. **상위 32비트가 바퀴 수(epoch), 하위 32비트가 XID**입니다. `pg_current_xact_id()`가 반환하는 값이며, 아직 한 바퀴도 안 돌아 130738처럼 보였습니다. 행 헤더에는 32비트만 들어갑니다.
- **8바이트로 늘리면:** `xmin`, `xmax` 둘 다라 행마다 8바이트 증가.

| 행 수 | 늘어나는 크기 |
|---|---|
| 100만 | 약 7.6 MB |
| 200만 (`orders`) | 약 15 MB |
| 10억 | 약 7.5 GB |

  `orders`처럼 행이 약 64바이트면 약 13% 증가입니다. 인덱스 항목에는 XID가 없어 인덱스 크기는 늘지 않습니다.

- **FREEZE의 비용:** 공간을 아끼는 대신 VACUUM이 결국 거의 모든 페이지를 한 번은 읽고 고쳐야 하고, 9번처럼 WAL이 많이 생깁니다. **공간은 아끼고 유지보수 I/O로 비용을 치르는 설계**입니다.

**다른 설계들**

1. **페이지 단위 기준값:** 페이지 헤더에 64비트 `xid_base`를 페이지당 한 번 저장하고, 행에는 기준값과의 차이만 32비트로 적습니다(건물 번호 + 호수 비유).

```
페이지 헤더:  xid_base = 10,000,000,000   (64비트, 페이지당 1번)

행 1:  t_xmin = 5      → 실제 XID = 10,000,000,005
행 2:  t_xmin = 120    → 실제 XID = 10,000,000,120
```

   - 행 크기는 그대로, 64비트로 비교하니 순환 애매함이 없습니다. 페이지당 8바이트(약 0.1%)만 늘어납니다.
   - 행을 읽을 때 헤더와 행을 함께 보지만, 행은 항상 페이지 단위로 메모리에 올라오고 헤더 뒤의 line pointer 배열도 이미 읽으므로 **추가 I/O 없이 덧셈 한 번**입니다. 진짜 어려움은 코드가 행 XID를 다룰 때마다 페이지 정보를 함께 알아야 하는 구현 복잡도와 기존 파일 형식 호환입니다.
   - **rebase:** 새로 쓸 XID(새 버전의 `xmin`, 옛 버전의 `xmax`)가 `기준값 ~ 기준값 + 약 42억`을 넘으면 기준값을 옮깁니다. 베이스만 바꾸면 모든 행의 실제 XID가 달라지므로(예: +100 하면 …005가 …105로) 각 행 값에서 옮긴 만큼 빼야 합니다. 새 기준값보다 오래된 행은 차이가 음수라 적을 수 없어 먼저 FREEZE하거나 정리합니다. 고치는 범위는 **그 페이지 하나**입니다.

```
xid_base +100
행 2: 120 − 100 = 20   → 실제 10,000,000,120  ✓
행 1:   5 − 100 = −95  → 저장 불가 → 먼저 FREEZE/정리
```

   | rebase 계기 | 필요 여부 |
   |---|---|
   | 쓸 XID가 범위를 벗어남 | 반드시 |
   | VACUUM이 미리 정리 | 설계에 따라 선택 |
   | 읽기만 함 | 불필요 |
   | FREEZE 자체 | 아님 (rebase를 위한 준비 단계) |

   - FREEZE가 완전히 없어지지는 않지만 "21억 전에 전부 얼려야 하는" 서버 전체 마감이 사라집니다. PostgreSQL 커뮤니티의 64비트 XID 패치 방향이며, 일부 상용 파생 제품이 사용합니다. 공식 버전에는 아직 없습니다.

2. **undo 기반 MVCC:** Oracle, MySQL(InnoDB)은 옛 버전을 테이블 밖 undo 영역에 두고 더 큰 번호 공간(InnoDB 트랜잭션 ID 6바이트)을 써서 FREEZE가 필요 없습니다. 대신 undo 관리 비용이 있습니다.

> **정리:** 행 헤더의 XID를 4바이트로 유지하는 PostgreSQL 설계에서 오래된 행과 새 행을 구별하는 장치가 FREEZE입니다. 다른 설계도 있지만 각각 다른 비용이 있습니다.

---

## 10. 정리 (원래 상태로 되돌리기)

```sql
ALTER TABLE orders RESET (autovacuum_enabled, autovacuum_vacuum_scale_factor, fillfactor);
VACUUM FULL orders;
ANALYZE orders;

SELECT relname, reloptions FROM pg_class WHERE relname = 'orders';
:stat
```

- `reloptions`가 NULL, heap 약 123 MB, idx 약 58 MB면 완료입니다. `amount` 값은 여러 번 +1 되었지만 이후 시나리오에는 영향이 없습니다.
- 남은 idle 세션([B], [C], 예전 [ADMIN] 등)은 `\q`로 닫습니다.
- `pageinspect`, `pgstattuple` 확장과 `pg_stat_scan_tables` 권한은 이후 분석에 쓸 수 있도록 유지합니다.

> 실행 결과는 기록하지 않았습니다.

---

## 기록표

| 단계 | heap | idx | n_dead_tup | 기타 |
|---|---|---|---|---|
| 0. 시작 | 123 MB | 58 MB | 0 | upd 37 / hot 12 / newpage 25 |
| 3. 블로트 전 | 123 MB | 58 MB | 1 | Seq Scan 15,730블록, 104 ms, dead_pct 0.0, free_pct 0.3 |
| 3. 50% UPDATE 후 | 184 MB | 116 MB | 1,000,001 | Seq Scan 23,588블록, 209 ms, dead_pct 31.1, free_pct 0.3, PK 밀도 66.39 / 단편화 50 |
| 4. VACUUM 후 | 184 MB | 116 MB | 0 | free_pct 31.4, PK 밀도 45.19, `0 removed` / 999,041 dead items |
| 4. 나머지 50% UPDATE 후 | 184 MB | 116 MB | 1,000,000 | hot 615,746 / newpage 384,254 |
| 5. 트랜잭션 열린 채 VACUUM | 184 MB | 116 MB | | not yet removable 200,000 → 종료 후 200,000 removed |
| 6. autovacuum 후 | 184 MB | 116 MB | 0 | 시드니 12:20:34, autovacuum_count 4 |
| 7. VACUUM FULL 후 | 123 MB | 58 MB | 0 | filenode 18103 → 18281, free_pct 0.3 |
| 8-1. ff100 UPDATE | 129 MB | 58 MB | 100,000 | hot 271 / newpage 99,729 |
| 8-2. ff90 + VACUUM FULL | 137 MB | 58 MB | 0 | |
| 8-2. ff90 쏠린 행 | 143 MB | 58 MB | 100,000 | hot 11,513 / newpage 88,487 |
| 8-3. ff90 흩어진 행 | 143 MB | 58 MB | 50,000 | hot 49,997 / newpage 3 |
| 9. FREEZE 전/후 | | | | xid_age 117 → 0, 15만 행 동결, WAL 79 MB |

## 핵심 정리

| 개념 | 한 줄 요약 |
|---|---|
| MVCC | UPDATE/DELETE는 옛 버전을 남기고, 각 세션은 스냅샷에 맞는 버전을 본다. 롤백은 행을 되돌리지 않는다 |
| dead tuple | 아무도 볼 수 없게 된 옛 버전. 정리 전까지 공간을 차지하고 커밋 안 된 UPDATE도 남긴다 |
| 힌트 비트 | 커밋 후 처음 읽는 쿼리가 기록. SELECT도 페이지를 dirty로 만들 수 있다 |
| page pruning | 꽉 찬 페이지를 읽을 때 dead tuple 데이터를 즉석 정리. 슬롯은 DEAD로 남는다 |
| VACUUM | 인덱스 항목을 지우고 슬롯을 회수해 공간을 재사용 가능하게 만든다. 파일 크기는 줄지 않는다 |
| 인덱스 블로트 | non-HOT UPDATE가 페이지 분할을 일으킨다. VACUUM 후에도 크기는 그대로 |
| 오래 열린 트랜잭션 | 읽기만 해도 스냅샷으로 VACUUM을 막는다. 슬롯과 2PC도 확인 |
| autovacuum | `threshold + scale_factor × reltuples`. 큰 테이블은 scale_factor를 낮춘다 |
| VACUUM FULL | 테이블과 인덱스를 새로 써서 줄인다. AccessExclusiveLock 줄서기와 추가 디스크 주의 |
| HOT | 인덱스 컬럼 값이 그대로이고 같은 페이지에 공간이 있으면 인덱스 갱신 없이 업데이트 |
| fillfactor | 흩어진 갱신에 효과가 크다. 같은 행 집합의 반복 갱신은 쏠림으로 효과가 떨어진다 |
| FREEZE | 32비트 순환 XID에서 오래된 행을 숫자 비교에서 빼는 플래그. 대신 WAL과 I/O 비용 |
