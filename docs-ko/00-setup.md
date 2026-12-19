# 0. 준비

Supabase의 PostgreSQL 컨테이너를 확인하고, 실습 DB와 200만 행 테이블을 만듭니다.

## 한눈에 보기

```text
호스트 (RHEL 9.8, root)
 └─ docker: supabase-db  ← Supabase가 쓰는 PostgreSQL 17.6
      ├─ 설정 파일  /etc/postgresql/          (데이터 디렉터리 밖)
      ├─ 데이터     /var/lib/postgresql/data  (호스트 경로를 바인드 마운트)
      └─ lab DB의 orders 테이블 (200만 행)    ← 이 실습 전체에서 사용
```

| 롤 | 슈퍼유저 | 이 실습에서의 용도 |
|---|---|---|
| `supabase_admin` | 예 | 설정 변경, 재시작이 필요한 작업, 페이지 내부 보기 (`A`) |
| `postgres` | 아니요 | 테이블 소유자. 일반 작업 대부분 (`P`) |

## 0-1. 서버 사양 확인

**입력**

```bash
grep PRETTY_NAME /etc/os-release; nproc; free -h; df -h /
```

**출력**

```text
PRETTY_NAME="Red Hat Enterprise Linux 9.8 (Plow)"
4
               total        used        free      shared  buff/cache   available
Mem:           7.3Gi       2.7Gi       2.4Gi       124Mi       2.7Gi       4.6Gi
Swap:          2.0Gi       0.0Ki       2.0Gi
Filesystem             Size  Used Avail Use% Mounted on
/dev/mapper/rhel-root  247G   20G  228G   8% /
```

**설명**

4 vCPU, 메모리 7.3GiB 서버입니다. 뒤에 나오는 실행 시간과 처리량은 이 사양에서 잰 값입니다.

## 0-2. Supabase DB 컨테이너 확인

**입력**

```bash
docker ps --filter name=supabase-db --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
docker inspect -f '{{range .Mounts}}{{.Type}}  {{.Source}} -> {{.Destination}}{{println}}{{end}}' supabase-db | grep -E 'data|custom'
```

**출력**

```text
NAMES         IMAGE                          STATUS
supabase-db   supabase/postgres:17.6.1.136   Up 1 second (health: starting)
volume  /var/lib/docker/volumes/supabase_db-config/_data -> /etc/postgresql-custom
bind  /root/supabase/docker/volumes/db/data -> /var/lib/postgresql/data
```

**설명**

- `Up 1 second`는 바로 전에 정리 스크립트(`cleanup.sh`)가 DB를 재시작했기 때문입니다.
- 데이터 디렉터리는 호스트의 `/root/supabase/docker/volumes/db/data`를 바인드 마운트한 것이라 컨테이너를 다시 만들어도 데이터가 남습니다.
- `/etc/postgresql-custom`은 Supabase가 추가 설정과 암호화 키를 두는 볼륨입니다. 10장에서 standby를 만들 때 이 디렉터리를 복사합니다.

## 0-3. 실습용 단축 함수 만들기

**입력**

```bash
source /root/pg-handson/resume.sh
A -d postgres -c "SELECT version()"
```

**출력**

```text
Ready: supabase/postgres:17.6.1.136
                                   version                                    
------------------------------------------------------------------------------
 PostgreSQL 17.6 on x86_64-pc-linux-gnu, compiled by gcc (GCC) 15.2.0, 64-bit
(1 row)
```

**설명**

`resume.sh`가 `A`, `P`, `X` 같은 단축 함수를 만듭니다. 함수마다 하는 일은 [README](README.md)의 표에 정리했습니다.

컨테이너 안의 psql로 접속하므로 호스트에 PostgreSQL 클라이언트를 설치하지 않아도 됩니다.

## 0-4. 설정 파일 위치와 롤 확인

**입력**

```bash
A -d postgres -c "SELECT name, setting FROM pg_settings WHERE name IN ('config_file','hba_file','data_directory','shared_buffers','work_mem','max_connections') ORDER BY name"
A -d postgres -c "SELECT rolname, rolsuper AS super, rolcreaterole AS createrole, rolreplication AS replication, rolbypassrls AS bypassrls FROM pg_roles WHERE rolname IN ('postgres','supabase_admin') ORDER BY 1"
```

**출력**

```text
      name       |             setting             
-----------------+---------------------------------
 config_file     | /etc/postgresql/postgresql.conf
 data_directory  | /var/lib/postgresql/data
 hba_file        | /etc/postgresql/pg_hba.conf
 max_connections | 100
 shared_buffers  | 16384
 work_mem        | 4096
(6 rows)

    rolname     | super | createrole | replication | bypassrls 
----------------+-------+------------+-------------+-----------
 postgres       | f     | t          | t           | t
 supabase_admin | t     | t          | t           | t
(2 rows)
```

**설명**

- **설정 파일이 데이터 디렉터리 밖에 있습니다.** `pg_basebackup`은 데이터 디렉터리만 복사하므로 `pg_hba.conf` 같은 설정은 백업에 들어가지 않습니다(9장, 10장).
- `shared_buffers`의 단위는 8kB 페이지라서 16384는 128MB이고, `work_mem` 4096은 4MB입니다.
- **Supabase의 `postgres` 롤은 슈퍼유저가 아닙니다.** 롤 생성(`createrole`)과 복제(`replication`) 권한은 있지만, 서버 설정을 바꾸는 `ALTER SYSTEM`은 `supabase_admin`으로 실행해야 합니다.

## 0-5. 실습 DB와 확장 만들기

**입력**

```bash
A -d postgres -c "CREATE DATABASE lab OWNER postgres"
A -c "CREATE EXTENSION pg_stat_statements" -c "CREATE EXTENSION pgstattuple" -c "CREATE EXTENSION pageinspect" -c '\dx'
```

**출력**

```text
CREATE DATABASE
CREATE EXTENSION
CREATE EXTENSION
CREATE EXTENSION
                                            List of installed extensions
        Name        | Version |   Schema   |                              Description                               
--------------------+---------+------------+------------------------------------------------------------------------
 pageinspect        | 1.12    | public     | inspect the contents of database pages at a low level
 pg_stat_statements | 1.11    | public     | track planning and execution statistics of all SQL statements executed
 pgstattuple        | 1.5     | public     | show tuple-level statistics
 plpgsql            | 1.0     | pg_catalog | PL/pgSQL procedural language
(4 rows)
```

**설명**

확장은 DB마다 따로 만듭니다.

| 확장 | 용도 | 사용하는 곳 |
|---|---|---|
| `pg_stat_statements` | 쿼리별 실행 통계 | 1장 |
| `pgstattuple` | 테이블 안의 죽은 튜플과 빈 공간 비율 | 7장 |
| `pageinspect` | 데이터 페이지 내부를 그대로 보기 | 6장 |

## 0-6. 200만 행 테이블 만들기

**입력**

```bash
P <<'SQL'
\timing on
CREATE TABLE orders (
    order_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id int           NOT NULL,
    status      text          NOT NULL,
    amount      numeric(10,2) NOT NULL,
    created_at  timestamptz   NOT NULL
);
SELECT setseed(0.42);
INSERT INTO orders (customer_id, status, amount, created_at)
SELECT 1 + floor(random() * 100000)::int,
       CASE WHEN r < 0.70 THEN 'DONE' WHEN r < 0.85 THEN 'SHIPPED' WHEN r < 0.95 THEN 'PAID'
            WHEN r < 0.99 THEN 'NEW' ELSE 'CANCEL' END,
       round((random() * 1000)::numeric, 2),
       timestamptz '2026-12-01 00:00:00+00' - random() * interval '365 days'
FROM (SELECT random() AS r FROM generate_series(1, 2000000)) s;
ANALYZE orders;
SELECT status, count(*), round(100.0 * count(*) / sum(count(*)) OVER (), 1) AS pct FROM orders GROUP BY status ORDER BY 2 DESC;
SELECT pg_size_pretty(pg_table_size('orders')) AS table_size, pg_size_pretty(pg_indexes_size('orders')) AS index_size;
SQL
```

**출력**

```text
Timing is on.
CREATE TABLE
Time: 4.699 ms
 setseed 
---------
 
(1 row)

Time: 0.451 ms
INSERT 0 2000000
Time: 6476.454 ms (00:06.476)
ANALYZE
Time: 151.115 ms
 status  |  count  | pct  
---------+---------+------
 DONE    | 1399006 | 70.0
 SHIPPED |  300406 | 15.0
 PAID    |  200537 | 10.0
 NEW     |   80279 |  4.0
 CANCEL  |   19772 |  1.0
(5 rows)

Time: 110.269 ms
 table_size | index_size 
------------+------------
 118 MB     | 43 MB
(1 row)

Time: 1.383 ms
```

**설명**

- 200만 행을 넣는 데 6.5초 걸렸습니다. `setseed(0.42)`를 먼저 실행해서 다시 실행해도 같은 데이터가 만들어집니다.
- `customer_id`는 1~100,000이라 고객 한 명당 평균 20건입니다.
- `status`는 일부러 한쪽으로 치우치게 만들었습니다(`DONE` 70%, `CANCEL` 1%).
- 테이블은 118MB이고, 기본 키 인덱스(`orders_pkey`)만 있어서 인덱스는 43MB입니다. **`customer_id`에는 인덱스가 없습니다.** 1장에서 이것 때문에 느려지는 쿼리를 찾습니다.

---

[목차](README.md) | [다음](01-pg-stat-statements.md)
