# 8. 논리 백업

pg_dump와 pg_restore로 테이블을 백업하고 다른 DB에 복원합니다.

## 한눈에 보기

```text
lab.orders ──pg_dump -Fc──▶ orders.dump (38.9MB, 압축) ──pg_restore -j 2──▶ lab_restore.orders
  테이블 118MB + 인덱스 163MB         인덱스는 정의만 저장                    인덱스를 다시 만듦
```

| | 논리 백업 (`pg_dump`) | 물리 백업 (`pg_basebackup`, 9장) |
|---|---|---|
| 단위 | DB, 스키마, 테이블 | 클러스터 전체 |
| 내용 | SQL과 데이터 | 데이터 파일 그대로 |
| 다른 버전으로 복원 | 가능 | 같은 메이저 버전만 |
| 특정 시각으로 복구 | 불가 (백업 시작 시점만) | WAL과 함께 가능 |

## 8-1. 테이블 하나를 덤프하기

**입력**

```bash
source /root/pg-handson/resume.sh
X mkdir -p /var/lib/postgresql/backup
X chown postgres:postgres /var/lib/postgresql/backup
time X pg_dump -U supabase_admin -d lab -t orders -Fc -f /var/lib/postgresql/backup/orders.dump
X ls -lh /var/lib/postgresql/backup/orders.dump
P -c "SELECT pg_size_pretty(pg_table_size('orders')) AS table_size, pg_size_pretty(pg_indexes_size('orders')) AS index_size"
```

**출력**

```text
Ready: supabase/postgres:17.6.1.136

real	0m5.944s
user	0m0.023s
sys	0m0.017s
-rw-r--r--    1 root     postgres   38.9M Dec 19 04:37 /var/lib/postgresql/backup/orders.dump
 table_size | index_size 
------------+------------
 118 MB     | 163 MB
(1 row)
```

**설명**

- 6초 만에 덤프가 끝났습니다. 데이터는 압축되고 인덱스는 `CREATE INDEX` 문장만 저장되므로, 테이블과 인덱스를 합친 281MB가 38.9MB가 됐습니다.
- `-Fc`(custom 형식)는 압축되어 있고, `pg_restore`로 원하는 객체만 골라 복원하거나 병렬로 복원할 수 있습니다.
- 덤프는 시작 시점의 스냅샷으로 읽기 때문에, 덤프하는 동안 바뀐 데이터는 들어가지 않지만 서로 맞지 않는 데이터도 생기지 않습니다.

## 8-2. 덤프 안의 목차 보기

**입력**

```bash
X pg_restore -l /var/lib/postgresql/backup/orders.dump
```

**출력**

```text
;
; Archive created at 2026-12-19 04:37:23 UTC
;     dbname: lab
;     TOC Entries: 12
;     Compression: gzip
;     Dump Version: 1.16-0
;     Format: CUSTOM
;     Integer: 4 bytes
;     Offset: 8 bytes
;     Dumped from database version: 17.6
;     Dumped by pg_dump version: 17.6
;
;
; Selected TOC Entries:
;
223; 1259 19008 TABLE public orders postgres
222; 1259 19007 SEQUENCE public orders_order_id_seq postgres
3459; 0 19008 TABLE DATA public orders postgres
3467; 0 0 SEQUENCE SET public orders_order_id_seq postgres
3310; 2606 19014 CONSTRAINT public orders orders_pkey postgres
3307; 1259 19016 INDEX public idx_orders_created postgres
3308; 1259 19017 INDEX public idx_orders_cust_created postgres
```

**설명**

덤프에 들어 있는 객체 목록(TOC)입니다. 테이블 정의, 시퀀스, 데이터(`TABLE DATA`), 시퀀스 값, 기본 키, 인덱스 두 개가 들어 있습니다.

`pg_restore -l`로 목록 파일을 만들고 필요 없는 줄을 지운 뒤 `-L`로 넘기면, 원하는 객체만 복원할 수 있습니다.

## 8-3. 다른 DB에 복원하기

**입력**

```bash
A -d postgres -c "CREATE DATABASE lab_restore OWNER postgres"
time X pg_restore -U supabase_admin -d lab_restore -j 2 /var/lib/postgresql/backup/orders.dump
A -d lab_restore -c "SELECT count(*), sum(amount) FROM orders" -c '\d orders'
P -c "SELECT count(*), sum(amount) FROM orders"
```

**출력**

```text
CREATE DATABASE

real	0m3.590s
user	0m0.022s
sys	0m0.034s
  count  |     sum      
---------+--------------
 2000000 | 999888983.82
(1 row)

                                    Table "public.orders"
   Column    |           Type           | Collation | Nullable |           Default            
-------------+--------------------------+-----------+----------+------------------------------
 order_id    | bigint                   |           | not null | generated always as identity
 customer_id | integer                  |           | not null | 
 status      | text                     |           | not null | 
 amount      | numeric(10,2)            |           | not null | 
 created_at  | timestamp with time zone |           | not null | 
Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)
    "idx_orders_created" btree (created_at)
    "idx_orders_cust_created" btree (customer_id, created_at DESC) INCLUDE (amount)

  count  |     sum      
---------+--------------
 2000000 | 999888983.82
(1 row)
```

**설명**

- 병렬 2개로 복원하는 데 3.6초 걸렸습니다. 데이터를 넣고 인덱스와 기본 키를 다시 만드는 시간이 포함됩니다.
- 행 수와 `amount` 합계가 원본과 같습니다.
- 소유자(`postgres`)와 인덱스 정의도 그대로 복원됐습니다.

## 8-4. 구조만 SQL로 보기

**입력**

```bash
X pg_dump -U supabase_admin -d lab -t orders --schema-only | grep -vE '^(--|SET |SELECT pg_catalog|$)'
```

**출력**

```text
\restrict C8sw53D1ltaubJLln2KqtaJwnJadI9yRh06h7XfkVdrsLkXQgusDaUKXjUwuf2e
CREATE TABLE public.orders (
    order_id bigint NOT NULL,
    customer_id integer NOT NULL,
    status text NOT NULL,
    amount numeric(10,2) NOT NULL,
    created_at timestamp with time zone NOT NULL
);
ALTER TABLE public.orders OWNER TO postgres;
ALTER TABLE public.orders ALTER COLUMN order_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.orders_order_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);
ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_pkey PRIMARY KEY (order_id);
CREATE INDEX idx_orders_created ON public.orders USING btree (created_at);
CREATE INDEX idx_orders_cust_created ON public.orders USING btree (customer_id, created_at DESC) INCLUDE (amount);
\unrestrict C8sw53D1ltaubJLln2KqtaJwnJadI9yRh06h7XfkVdrsLkXQgusDaUKXjUwuf2e
```

**설명**

- `--schema-only`로 구조만 SQL로 볼 수 있습니다. 테이블을 다른 곳에 똑같이 만들 때 유용합니다.
- 맨 위와 아래의 `\restrict`, `\unrestrict`는 최근 pg_dump가 넣는 줄입니다. 덤프 파일에 악의적인 psql 메타 명령이 끼어들지 못하게 하는 장치이고, 키는 덤프마다 무작위로 만들어집니다.
- 기본 키는 `ALTER TABLE ... ADD CONSTRAINT`로, 인덱스는 데이터를 넣은 뒤 만들도록 뒤쪽에 있습니다. 데이터를 다 넣고 한 번에 만드는 편이 빠르기 때문입니다.

## 8-5. pg_dump에 들어가지 않는 것

**입력**

```bash
X pg_restore -f - /var/lib/postgresql/backup/orders.dump | grep -cE 'CREATE ROLE|GRANT' || true
X pg_dumpall -U supabase_admin --globals-only 2>/dev/null | grep -E '^CREATE ROLE' | head -5
A -d postgres -c "DROP DATABASE lab_restore"
```

**출력**

```text
0
CREATE ROLE anon;
CREATE ROLE authenticated;
CREATE ROLE authenticator;
CREATE ROLE dashboard_user;
CREATE ROLE pgbouncer;
DROP DATABASE
```

**설명**

- 테이블 덤프에는 롤(`CREATE ROLE`)이 들어 있지 않습니다(0줄). **롤은 DB가 아니라 클러스터에 속한 객체**라 `pg_dump`가 다루지 않습니다.
- 롤과 테이블스페이스는 `pg_dumpall --globals-only`로 따로 백업합니다. 새 서버에 복원할 때는 롤을 먼저 만들어야 소유자와 권한이 제대로 붙습니다.

---

[이전](07-vacuum.md) | [목차](README.md) | [다음](09-pitr.md)
