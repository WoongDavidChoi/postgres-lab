# 시나리오 4: 백업, 리스토어, WAL 롤포워드 복구

PostgreSQL의 두 가지 백업 방식을 실제로 실행하고 결과를 정리했습니다.

- **Part A. 논리 백업**: `pg_dump` / `pg_restore`로 `orders` 테이블을 백업하고 다른 DB에 복원합니다.
- **Part B. 물리 백업 + PITR**: WAL 아카이빙을 켜고 `pg_basebackup`으로 베이스 백업을 받습니다. 그다음 실수로 100만 행을 `DELETE`하고, 사고 직전 시각까지 WAL을 롤포워드해서 복구합니다. 마지막으로 지워진 행만 메인 서버로 되돌립니다.

## 실습 환경

| 항목 | 값 |
|---|---|
| PostgreSQL | 17.6 |
| 실행 방식 | 로컬 Docker로 띄운 Supabase PostgreSQL 컨테이너 |
| 바이너리 경로 | `/nix/store/...-postgresql-and-plugins-17.6/bin` (Nix로 설치됨) |
| 슈퍼유저 | `supabase_admin` |
| 서버 OS 사용자 | `postgres` (데이터 디렉터리 소유자) |
| 실습 DB / 테이블 | `lab` / `orders` (시나리오 1~3에서 쓰던 200만 행) |
| 컨테이너 타임존 | UTC |
| WAL 아카이브 경로 | `/var/lib/postgresql/wal_archive` |
| 베이스 백업 경로 | `/var/lib/postgresql/backup/base_01` |
| 논리 백업 파일 | `/var/lib/postgresql/backup/orders.dump` |
| 복구용 인스턴스 | `/var/lib/postgresql/pitr_restore` (포트 5433) |

> **이번 시나리오의 원칙: 메인 인스턴스는 멈추지 않는다**
> 컨테이너에서는 보통 postgres 프로세스가 PID 1이라서 서버를 내리면 컨테이너도 같이 종료됩니다.
> 그래서 복구는 **같은 컨테이너 안에 포트 5433으로 두 번째 인스턴스를 띄워서** 하고, 필요한 데이터만 메인(5432)으로 가져옵니다.
> WAL은 DB 단위가 아니라 클러스터 전체에 하나라서, PITR을 하면 클러스터의 모든 DB가 함께 과거로 돌아갑니다. "옆에 복구해서 필요한 테이블만 꺼내 오기"가 안전한 이유입니다.

> **참고**
> Supabase 호스팅 환경에서는 백업과 PITR을 플랫폼이 관리하므로 사용자가 이 설정을 직접 하지 않습니다. 이 실습은 그 아래에서 일어나는 메커니즘을 직접 확인하는 것이 목적입니다.

## 핵심 개념

| 용어 | 의미 |
|---|---|
| WAL | 데이터 파일보다 먼저 기록되는 변경 로그. 16MB 고정 크기 세그먼트 파일 단위로 `pg_wal/`에 쌓임 |
| WAL 파일 이름 | 24자리 16진수 = 타임라인(8) + LSN 상위 값(8) + 세그먼트 번호(8) |
| 아카이빙 | 다 쓴 WAL 세그먼트를 `archive_command`로 다른 곳에 복사해 보관하는 것 |
| 베이스 백업 | 온라인 상태로 복사한 데이터 디렉터리 전체. 복사 도중의 변경은 WAL로 맞춤 |
| `backup_label` | 베이스 백업에 들어 있는 파일. 복구를 어느 WAL 위치에서 시작할지 알려줌 |
| `recovery.signal` | 이 파일이 있으면 서버가 시작할 때 아카이브 복구 모드로 들어감 |
| `restore_command` | 복구 중 필요한 WAL 세그먼트를 아카이브에서 가져오는 명령 |
| `recovery_target_*` | 어디까지 롤포워드할지 지정 (`time`, `xid`, `lsn`, `name`) |
| 타임라인 | PITR 후 promote하면 새 타임라인(1 → 2)이 시작됨. 과거 시점에서 갈라진 새로운 역사 |

---

## 0. 준비: 컨테이너 접속과 경로 확인

```bash
# 호스트에서
docker exec -it <container> bash

# 컨테이너 안 (root)
whoami
PGBIN=$(dirname "$(readlink -f "$(which pg_ctl)")"); echo $PGBIN
ls -ld /var/lib/postgresql/data
```

```
root
/nix/store/pf9qdy976vlwwr2qkm9zzhvzr8grsmca-postgresql-and-plugins-17.6/bin
drwx------   19 postgres root          4096 Dec 12 04:37 /var/lib/postgresql/data
```

- 컨테이너에 root로 들어와 있어서 `su -s /bin/bash postgres -c ...`가 비밀번호 없이 실행됩니다.
- Supabase 이미지는 Nix로 PostgreSQL을 설치해서 바이너리가 긴 경로에 있습니다. `su`로 사용자를 바꾸면 PATH가 달라질 수 있어서 `$PGBIN/pg_basebackup`처럼 전체 경로를 씁니다.
- 데이터 디렉터리 소유자가 `postgres`이고 권한이 700입니다. 백업과 복구 디렉터리도 같은 조건이어야 합니다.
- `PGBIN`은 쉘 변수라서 **새로 `docker exec`할 때마다 다시 설정**해야 합니다.

```sql
-- psql -U supabase_admin -d lab
SHOW data_directory;
SHOW config_file;
SHOW hba_file;
SHOW wal_level;
SHOW max_wal_senders;
SHOW archive_mode;
SHOW archive_command;
SHOW wal_segment_size;
SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn());
```

| 설정 | 값 | 의미 |
|---|---|---|
| `data_directory` | `/var/lib/postgresql/data` | |
| `config_file` | `/etc/postgresql/postgresql.conf` | 데이터 디렉터리 **밖**에 있음 |
| `hba_file` | `/etc/postgresql/pg_hba.conf` | 데이터 디렉터리 **밖**에 있음 |
| `wal_level` | `logical` | `replica` 이상이면 PITR 가능 |
| `max_wal_senders` | `10` | `pg_basebackup -X stream`에는 2개 필요 |
| `archive_mode` | `off` | 5번에서 켬 |
| `archive_command` | `(disabled)` | `archive_mode`가 꺼져 있어서 사용되지 않음 |
| `wal_segment_size` | `16MB` | |
| 현재 LSN / WAL 파일 | `0/39ABB050` / `000000010000000000000039` | |

**LSN과 WAL 파일 이름의 관계**

- 세그먼트 크기가 16MB(`0x1000000`)라서, LSN `0/39ABB050`에서 16진수 끝 6자리를 뺀 `39`가 세그먼트 번호입니다.
- 파일 이름 = `00000001`(타임라인) + `00000000`(LSN의 `/` 앞 값) + `00000039`(세그먼트 번호)
- 끝 6자리 `ABB050`은 그 파일 안에서의 위치입니다. 39번 파일을 약 10.7MB까지 썼다는 뜻입니다.

---

# Part A. 논리 백업: pg_dump / pg_restore

## 1. 테이블 백업

```bash
mkdir -p /var/lib/postgresql/backup
chown postgres:postgres /var/lib/postgresql/backup

time pg_dump -U supabase_admin -d lab -t orders -Fc \
     -f /var/lib/postgresql/backup/orders.dump

ls -lh /var/lib/postgresql/backup/orders.dump
pg_restore -l /var/lib/postgresql/backup/orders.dump
```

```
real	0m6.190s
user	0m5.781s
sys	0m0.153s
-rw-r--r--    1 root     postgres   38.9M Dec 12 04:55 /var/lib/postgresql/backup/orders.dump
;
; Archive created at 2026-12-12 04:55:08 UTC
;     dbname: lab
;     TOC Entries: 13
;     Compression: gzip
;     Format: CUSTOM
;     Dumped from database version: 17.6
;     Dumped by pg_dump version: 17.6
;
; Selected TOC Entries:
;
221; 1259 18103 TABLE public orders postgres
220; 1259 18102 SEQUENCE public orders_order_id_seq postgres
3425; 0 0 SEQUENCE OWNED BY public orders_order_id_seq postgres
3265; 2604 18106 DEFAULT public orders order_id postgres
3417; 0 18103 TABLE DATA public orders postgres
3426; 0 0 SEQUENCE SET public orders_order_id_seq postgres
3268; 2606 18110 CONSTRAINT public orders orders_pkey postgres
3266; 1259 18112 INDEX public idx_orders_customer_id postgres
```

**시간**: `real 6.2s` 중 `user 5.8s`. 대부분 클라이언트의 gzip 압축에 쓰인 CPU 시간입니다. 큰 DB에서는 `-Z 0`(압축 안 함)이나 `-Fd -j 4`(디렉터리 포맷 병렬 덤프)를 고려합니다.

**TOC 한 줄 읽는 법**: `항목 번호; 카탈로그 OID 객체 OID 종류 스키마 이름 소유자`

| 카탈로그 OID | 카탈로그 | 객체 |
|---|---|---|
| `1259` | `pg_class` | 테이블, 시퀀스, 인덱스 |
| `2604` | `pg_attrdef` | 컬럼 기본값 (`order_id`의 `nextval`) |
| `2606` | `pg_constraint` | 기본 키 |

**복원 순서**: 빈 테이블 → 시퀀스, 소유 관계, 기본값 → `TABLE DATA`(데이터는 이 항목 하나) → `SEQUENCE SET`(시퀀스 현재 값) → 기본 키와 인덱스. 인덱스는 데이터를 다 넣은 **뒤에** `CREATE INDEX` 문장으로 다시 만들어집니다.

### 원본 크기와 비교

```sql
SELECT pg_size_pretty(pg_relation_size('orders'))       AS table_size,
       pg_size_pretty(pg_total_relation_size('orders')) AS total_size;
```

```
 table_size | total_size
------------+------------
 123 MB     | 181 MB
```

| 항목 | 크기 |
|---|---|
| 테이블 | 123 MB |
| 테이블 + 인덱스 + TOAST | 181 MB |
| 덤프 파일 | 38.9 MB |

덤프가 원본 전체의 약 1/5인 이유:

1. 인덱스 약 58MB는 `CREATE INDEX` 문장 한 줄로만 저장됨
2. 행마다 붙는 튜플 헤더(23바이트)와 행 포인터(4바이트)가 없음. 200만 행이면 이것만 50MB 이상
3. 죽은 튜플과 빈 공간(블로트)은 저장되지 않음. 덤프는 현재 보이는 행만 저장
4. 남은 텍스트를 gzip으로 압축

## 2. 다른 DB에 리스토어

```sql
-- psql -U supabase_admin -d postgres
CREATE DATABASE lab_restore;
```

`pg_restore`는 SQL이 아니라 **쉘 명령**입니다. psql 안에서 실행하면 `invalid command \` 오류가 납니다.

```bash
time pg_restore -U supabase_admin -d lab_restore -j 2 -v \
     /var/lib/postgresql/backup/orders.dump
```

```
pg_restore: processing item 3420 ENCODING ENCODING
pg_restore: processing item 3421 STDSTRINGS STDSTRINGS
pg_restore: processing item 3422 SEARCHPATH SEARCHPATH
pg_restore: processing item 3423 DATABASE lab
pg_restore: processing item 3424 DATABASE PROPERTIES lab
pg_restore: creating TABLE "public.orders"
pg_restore: creating SEQUENCE "public.orders_order_id_seq"
pg_restore: creating SEQUENCE OWNED BY "public.orders_order_id_seq"
pg_restore: creating DEFAULT "public.orders order_id"
pg_restore: entering main parallel loop
pg_restore: launching item 3417 TABLE DATA orders
pg_restore: launching item 3426 SEQUENCE SET orders_order_id_seq
pg_restore: finished item 3426 SEQUENCE SET orders_order_id_seq
pg_restore: finished item 3417 TABLE DATA orders
pg_restore: launching item 3266 INDEX idx_orders_customer_id
pg_restore: finished item 3266 INDEX idx_orders_customer_id
pg_restore: launching item 3268 CONSTRAINT orders orders_pkey
pg_restore: finished item 3268 CONSTRAINT orders orders_pkey
pg_restore: finished main parallel loop

real	0m3.351s
user	0m0.944s
sys	0m0.138s
```

- 맨 앞의 `ENCODING`, `STDSTRINGS`, `SEARCHPATH`, `DATABASE`, `DATABASE PROPERTIES` 5개는 `pg_restore -l` 목록에 없던 항목입니다. 목록의 8개와 합쳐서 `TOC Entries: 13`입니다.
- `-j 2`의 두 작업자가 `TABLE DATA`와 `SEQUENCE SET`을 동시에 시작했습니다.
- 인덱스와 기본 키는 하나씩 차례로 실행됐습니다. 둘 다 같은 테이블에 락을 잡고, 기본 키 추가는 강한 락이 필요해서 동시에 실행될 수 없습니다. 테이블이 하나면 `-j`의 효과가 작습니다.
- **시간**: `real 3.35s` 중 `user 0.94s`. 덤프와 반대로, `COPY`와 인덱스 생성은 서버가 하고 `pg_restore`는 대부분 기다립니다.

```sql
-- psql -d lab_restore
SELECT count(*) FROM orders;
\d orders
```

```
  count
---------
 2000000

Indexes:
    "orders_pkey" PRIMARY KEY, btree (order_id)
    "idx_orders_customer_id" btree (customer_id)
```

행 수, 컬럼, `nextval` 기본값, 인덱스 두 개가 원본과 같습니다. 소유자도 원본처럼 `postgres`로 복원됩니다.

## 3. 논리 백업의 한계

```sql
-- psql -U supabase_admin -d lab
INSERT INTO orders (customer_id, status, amount, created_at)
VALUES (-1, 'NEW', 1.00, now());
```

방금 넣은 행은 1번의 덤프에 **없습니다**. 덤프는 `pg_dump`가 시작된 순간의 스냅샷이고, 그 이후로 롤포워드할 방법이 없습니다. "어젯밤 백업 이후 오늘 사고 직전까지"를 살리려면 Part B가 필요합니다.

```sql
-- 정리
DELETE FROM orders WHERE customer_id = -1;
\c postgres
DROP DATABASE lab_restore;
```

---

# Part B. 물리 백업과 PITR (WAL 롤포워드)

## 4. 복제(replication) 접속 권한 확인

`pg_basebackup`은 일반 접속이 아니라 **복제 프로토콜**로 접속합니다. `pg_hba.conf`의 `database` 칸이 `all`인 줄은 복제 접속에 적용되지 않고, `replication`이라고 따로 적힌 줄이 필요합니다.

```sql
SELECT line_number, type, database, user_name, address, auth_method
FROM pg_hba_file_rules
WHERE 'replication' = ANY(database);
```

```
 line_number | type | database | user_name | address | auth_method
-------------+------+----------+-----------+---------+-------------
(0 rows)
```

Supabase 설정 파일에는 복제 접속을 허용하는 줄이 없습니다. 맨 앞에 한 줄을 넣습니다.

```bash
HBA=$(psql -U supabase_admin -d postgres -Atc 'SHOW hba_file')
cp "$HBA" "$HBA.bak"
sed -i '1i local replication supabase_admin trust' "$HBA"
psql -U supabase_admin -d postgres -c 'SELECT pg_reload_conf();'
```

| 부분 | 의미 |
|---|---|
| `sed -i` | 화면에 출력하지 않고 파일 자체를 수정 |
| `'1i ...'` | 1번 줄 **앞에** 끼워 넣기 (`a`는 뒤에, `$a`는 파일 끝에) |
| 맨 앞에 넣는 이유 | `pg_hba.conf`는 위에서부터 **처음 맞는 줄 하나만** 적용 |

`pg_reload_conf()`가 `t`를 반환해도 새 줄이 맞게 반영됐다는 보장은 없습니다. 파일 파싱 결과로 확인합니다.

```bash
head -3 "$HBA"
psql -U supabase_admin -d postgres -c "SELECT line_number, type, database, user_name, auth_method, error FROM pg_hba_file_rules WHERE line_number <= 3;"
```

```
local replication supabase_admin trust
# PostgreSQL Client Authentication Configuration File
# ===================================================
 line_number | type  |   database    |    user_name     | auth_method | error
-------------+-------+---------------+------------------+-------------+-------
           1 | local | {replication} | {supabase_admin} | trust       |
```

> **주의: 데이터 디렉터리 안의 `pg_hba.conf`는 사용되지 않는다**
> `/var/lib/postgresql/data/pg_hba.conf`에는 `local replication all trust` 같은 줄이 이미 있지만, `initdb`가 만든 기본 파일일 뿐 서버는 읽지 않습니다.
>
> ```
> /etc/postgresql/pg_hba.conf:1:local replication supabase_admin trust
> /var/lib/postgresql/data/pg_hba.conf:124:local   replication     all     trust
> ```
>
> 서버가 쓰는 파일은 `SHOW hba_file`로 확인합니다.

## 5. WAL 아카이빙 켜기

```bash
mkdir -p /var/lib/postgresql/wal_archive
chown postgres:postgres /var/lib/postgresql/wal_archive
chmod 700 /var/lib/postgresql/wal_archive
```

```sql
-- psql -U supabase_admin -d postgres
ALTER SYSTEM SET archive_mode = 'on';
ALTER SYSTEM SET archive_command =
  'test ! -f /var/lib/postgresql/wal_archive/%f && cp %p /var/lib/postgresql/wal_archive/%f';
```

### ALTER SYSTEM → reload → restart 단계별 확인

`ALTER SYSTEM`은 `postgresql.auto.conf`에 값을 **적기만** 합니다. 이 직후 `pg_settings`는 아무것도 바뀌지 않은 것으로 보입니다.

```
      name       |  setting   | pending_restart
-----------------+------------+-----------------
 archive_command | (disabled) | f
 archive_mode    | off        | f
```

`pg_file_settings`는 메모리가 아니라 설정 파일 내용을 보여주고, `applied`는 **지금 reload하면 적용 가능한지**를 알려줍니다.

```sql
SELECT name, setting, applied, error
FROM pg_file_settings WHERE name LIKE 'archive%';
```

```
      name       | setting                      | applied |            error
-----------------+------------------------------+---------+------------------------------
 archive_mode    | on                           | f       | setting could not be applied
 archive_command | test ! -f ... && cp %p ...   | t       |
```

reload 후:

```sql
SELECT pg_reload_conf();
SELECT name, setting, pending_restart FROM pg_settings
WHERE name IN ('archive_mode', 'archive_command');
```

```
      name       |  setting   | pending_restart
-----------------+------------+-----------------
 archive_command | (disabled) | f
 archive_mode    | off        | t
```

- `archive_command`는 reload로 메모리에 반영됐지만, `archive_mode`가 꺼져 있어서 `(disabled)`로 표시됩니다.
- `archive_mode`는 `pending_restart = t`입니다. archiver 프로세스와 WAL 보관 방식이 서버 시작 시점에 정해지기 때문입니다.

```bash
# 호스트에서
docker restart <container>
```

### 재시작 후 확인

```sql
SHOW archive_mode;            -- on
SELECT pg_switch_wal();       -- 0/429F9FB0
SELECT archived_count, last_archived_wal, failed_count FROM pg_stat_archiver;
```

```
 archived_count | last_archived_wal | failed_count
----------------+-------------------+--------------
              0 |                   |            0
```

바로 조회하면 0입니다. 복사는 archiver 프로세스가 **비동기로** 하기 때문입니다. 3초 뒤:

```
 archived_count |    last_archived_wal     |      last_archived_time       | failed_count
----------------+--------------------------+-------------------------------+--------------
              1 | 000000010000000000000042 | 2026-12-12 06:15:15.755581+00 |            0
```

```bash
ls -l /var/lib/postgresql/wal_archive
ls -alrt /var/lib/postgresql/data/pg_wal/archive_status
```

```
-rw-------    1 postgres postgres  16777216 Dec 12 06:15 000000010000000000000042
-rw-------    1 postgres postgres         0 Dec 12 06:15 000000010000000000000042.done
```

- `%p`는 아카이브할 파일의 경로, `%f`는 파일 이름입니다.
- `test ! -f ... &&`는 같은 이름의 파일을 **절대 덮어쓰지 않기** 위한 장치입니다. 실패하면 PostgreSQL은 그 세그먼트를 지우지 않고 재시도합니다.
- `archive_status/`의 `.ready`는 아카이브 대기, `.done`은 완료를 뜻하는 0바이트 표시 파일입니다.
- `pg_switch_wal()`은 `...42`의 약 10MB 지점(`0x9F9FB0`)에서 파일을 닫았지만, 아카이브된 파일은 항상 16MB입니다.
- `...39`부터 `...41`까지는 `archive_mode`가 꺼져 있을 때 닫혀서 아카이브되지 않았습니다. 그래서 **PITR은 아카이빙을 켠 뒤에 받은 베이스 백업에서만** 시작할 수 있습니다.

## 6. 베이스 백업 받기

```bash
su -s /bin/bash postgres -c "$PGBIN/pg_basebackup -U supabase_admin \
   -D /var/lib/postgresql/backup/base_01 -Fp -X stream -c fast -P -v"
```

```
pg_basebackup: initiating base backup, waiting for checkpoint to complete
pg_basebackup: checkpoint completed
pg_basebackup: write-ahead log start point: 0/44000028 on timeline 1
pg_basebackup: starting background WAL receiver
pg_basebackup: created temporary replication slot "pg_basebackup_506"
434510/434510 kB (100%), 1/1 tablespace
pg_basebackup: write-ahead log end point: 0/44000120
pg_basebackup: waiting for background process to finish streaming ...
pg_basebackup: syncing data to disk ...
pg_basebackup: renaming backup_manifest.tmp to backup_manifest
pg_basebackup: base backup completed
```

| 옵션 / 로그 | 의미 |
|---|---|
| `-Fp` | plain 포맷. 데이터 디렉터리와 같은 구조로 복사 |
| `-X stream` | 백업하는 동안 생기는 WAL을 별도 연결로 같이 받음 |
| `-c fast` | 시작할 때 체크포인트를 즉시 수행 |
| `start point: 0/44000028` | 복구를 시작할 WAL 위치. 백업 시작 시 WAL을 강제로 넘겨서 `...44`의 맨 앞(헤더 40바이트 뒤)에서 시작 |
| `temporary replication slot` | 백업 중 필요한 WAL이 지워지지 않게 잡아 둠. 연결이 끝나면 자동 삭제 |
| `434510 kB` | 클러스터 전체(약 424MB). `lab` 외 다른 DB와 Supabase 시스템 스키마 포함 |
| `end point: 0/44000120` | 복구는 최소한 여기까지 재생해야 일관된 상태가 됨. 쓰기가 없어서 시작과 248바이트 차이 |

```bash
B=/var/lib/postgresql/backup/base_01
cat $B/backup_label
ls $B/*.conf
du -sh $B
su -s /bin/bash postgres -c "$PGBIN/pg_verifybackup $B"
ls -l /var/lib/postgresql/wal_archive | tail -5
```

```
START WAL LOCATION: 0/44000028 (file 000000010000000000000044)
CHECKPOINT LOCATION: 0/44000080
BACKUP METHOD: streamed
BACKUP FROM: primary
START TIME: 2026-12-12 06:19:01 UTC
LABEL: pg_basebackup base backup
START TIMELINE: 1

base_01/pg_hba.conf   base_01/pg_ident.conf   base_01/postgresql.auto.conf   base_01/postgresql.conf
439.7M	/var/lib/postgresql/backup/base_01
backup successfully verified

-rw-------  16777216 Dec 12 06:15 000000010000000000000042
-rw-------  16777216 Dec 12 06:19 000000010000000000000043
-rw-------  16777216 Dec 12 06:19 000000010000000000000044
-rw-------       341 Dec 12 06:19 000000010000000000000044.00000028.backup
```

- `CHECKPOINT LOCATION`(`0x80`)은 체크포인트 레코드의 위치이고, 재생은 그 레코드에 적힌 시작 위치(`0x28`)부터 합니다.
- `START TIME`보다 뒤의 시각으로만 PITR할 수 있습니다.
- 백업 안의 `postgresql.conf`와 `pg_hba.conf`는 `initdb` 기본 파일입니다. Supabase가 실제로 쓰는 `/etc/postgresql/` 설정은 백업에 들어가지 않습니다.
- 백업 크기(439.7M)가 진행률(424MB)보다 큰 것은 `-X stream`으로 받은 WAL 세그먼트 한 개(16MB) 때문입니다.
- `...43`은 백업 시작 때, `...44`는 백업 종료 때 WAL을 넘기면서 아카이브됐습니다. `.backup` 파일은 백업 시작과 끝 위치를 기록한 히스토리 파일입니다.
- `pg_verifybackup`은 `backup_manifest`의 체크섬으로 파일이 온전한지 검증합니다.

## 7. 백업 이후 작업과 "사고"

```sql
-- psql -U supabase_admin -d lab
CREATE TABLE pitr_log (
    id   serial PRIMARY KEY,
    note text,
    at   timestamptz DEFAULT clock_timestamp()
);
INSERT INTO pitr_log (note) VALUES ('1. 백업 후 정상 작업');

SELECT count(*) FROM orders;                 -- A
SELECT pg_sleep(2);
SELECT clock_timestamp() AS target_time;     -- T
SELECT pg_sleep(2);

-- 사고: 아카이브 테이블에 실행하려던 DELETE를 orders에 실행
DELETE FROM orders WHERE created_at < now() - interval '180 days';

INSERT INTO pitr_log (note) VALUES ('2. 사고 이후 작업');
SELECT count(*) FROM orders;                 -- B

SELECT pg_switch_wal();
SELECT last_archived_wal, last_archived_time FROM pg_stat_archiver;
```

| 항목 | 값 |
|---|---|
| A (사고 전 행 수) | 2,000,000 |
| T (복구 목표 시각) | `2026-12-12 06:23:10.663267+00` |
| 사고 | `DELETE 1020047` |
| B (사고 후 행 수) | 979,953 |
| `pg_switch_wal()` | `0/51417100` (`...51`을 닫음) |

잠시 뒤 아카이브 상태:

```
    last_archived_wal     |      last_archived_time       | failed_count
--------------------------+-------------------------------+--------------
 000000010000000000000056 | 2026-12-12 06:24:12.441094+00 |            0
```

- **`pg_switch_wal()`을 하는 이유**: 복구는 아카이브에 있는 WAL만 읽습니다. 사고 기록이 아직 닫히지 않은 현재 세그먼트에만 있으면, 목표 시각에 도달하기 전에 WAL이 끝나서 복구가 실패합니다. 실무에서는 `archive_timeout`이나 `pg_receivewal`로 이 공백을 줄입니다.
- DELETE는 WAL을 `...45`부터 약 100MB 만들었습니다.
- 그 뒤에도 `...56`까지 늘어난 것은 autovacuum이 100만 개의 죽은 튜플을 정리하면서 남긴 WAL 때문으로 보입니다. T 이후의 기록이라 복구할 때는 읽지 않습니다.

> **다른 복구 목표 지정 방법**
> 위험한 작업 전에 `SELECT pg_create_restore_point('before_delete');`를 실행해 두면, `recovery_target_name = 'before_delete'`로 정확히 그 지점까지 복구할 수 있습니다.

## 8. 복구용 인스턴스 준비

베이스 백업은 원본 그대로 보존하고 **복사본**으로 복구합니다.

```bash
R=/var/lib/postgresql/pitr_restore
T='2026-12-12 06:23:10.663267+00'

cp -a /var/lib/postgresql/backup/base_01 $R

# 백업에 들어 있는 initdb 기본 설정 파일을 복구용 최소 설정으로 덮어쓰기
cat > $R/postgresql.conf <<'EOF'
port = 5433
listen_addresses = ''
unix_socket_directories = '/tmp'
EOF

cat > $R/pg_hba.conf <<'EOF'
local all all trust
EOF

cat >> $R/postgresql.auto.conf <<EOF
# --- PITR restore settings ---
port = 5433
listen_addresses = ''
unix_socket_directories = '/tmp'
archive_mode = 'off'
restore_command = 'cp /var/lib/postgresql/wal_archive/%f %p'
recovery_target_time = '$T'
recovery_target_action = 'promote'
EOF

touch $R/recovery.signal
chown -R postgres:postgres $R
chmod 700 $R

cat $R/postgresql.auto.conf
```

```
# Do not edit this file manually!
# It will be overwritten by the ALTER SYSTEM command.
track_io_timing = 'on'
log_lock_waits = 'on'
archive_mode = 'on'
archive_command = 'test ! -f /var/lib/postgresql/wal_archive/%f && cp %p /var/lib/postgresql/wal_archive/%f'
# --- PITR restore settings ---
port = 5433
listen_addresses = ''
unix_socket_directories = '/tmp'
archive_mode = 'off'
restore_command = 'cp /var/lib/postgresql/wal_archive/%f %p'
recovery_target_time = '2026-12-12 06:23:10.663267+00'
recovery_target_action = 'promote'
```

- 위쪽은 메인에서 복사된 설정입니다. 시나리오 1의 `track_io_timing`, 시나리오 3의 `log_lock_waits`, 5번의 `archive_mode = 'on'`이 들어 있습니다.
- `postgresql.auto.conf`는 가장 나중에 읽히고, 같은 이름의 설정은 **아래쪽 줄이 이깁니다**. 그래서 끝에 추가한 `archive_mode = 'off'`가 최종 값이 되어, 복구 인스턴스는 메인의 아카이브에 아무것도 쓰지 않습니다.
- `recovery_target_action = 'promote'`는 목표에 도달하면 바로 읽기/쓰기 서버가 되게 합니다. `'pause'`로 하면 읽기 전용으로 멈춰서 확인한 뒤 `SELECT pg_wal_replay_resume();`으로 진행할 수 있습니다.

## 9. 복구 시작과 로그 읽기

```bash
ls $R/recovery.signal
su -s /bin/bash postgres -c "$PGBIN/pg_ctl -D $R -l /var/lib/postgresql/pitr_restore.log start"
tail -n 40 /var/lib/postgresql/pitr_restore.log
```

`pg_ctl`이 끝난 직후의 로그:

```
LOG:  database system was interrupted; last known up at 2026-12-12 06:19:01 GMT
cp: can't stat '/var/lib/postgresql/wal_archive/00000002.history': No such file or directory
LOG:  starting backup recovery with redo LSN 0/44000028, checkpoint LSN 0/44000080, on timeline ID 1
LOG:  restored log file "000000010000000000000044" from archive
LOG:  starting point-in-time recovery to 2026-12-12 06:23:10.663267+00
LOG:  redo starts at 0/44000028
LOG:  restored log file "000000010000000000000045" from archive
LOG:  completed backup recovery with redo LSN 0/44000028 and end LSN 0/44000120
LOG:  consistent recovery state reached at 0/44000120
LOG:  database system is ready to accept read-only connections
```

마지막 줄은 **아직 복구 중**이라는 뜻입니다. `hot_standby`(기본값 on) 덕분에 복구 중에도 읽기 전용 접속을 받을 수 있어서, `pg_ctl`이 재생이 끝나기 전에 `server started`를 출력했습니다. 5초 뒤:

```
LOG:  restored log file "000000010000000000000047" from archive
...
LOG:  restored log file "000000010000000000000050" from archive
LOG:  recovery stopping before commit of transaction 127402, time 2026-12-12 06:23:14.280802+00
LOG:  redo done at 0/5055ACB8 system usage: CPU: user: 0.38 s, system: 0.43 s, elapsed: 1.60 s
LOG:  last completed transaction was at log time 2026-12-12 06:23:09.279015+00
cp: can't stat '/var/lib/postgresql/wal_archive/00000002.history': No such file or directory
LOG:  selected new timeline ID: 2
cp: can't stat '/var/lib/postgresql/wal_archive/00000001.history': No such file or directory
LOG:  archive recovery complete
LOG:  checkpoint starting: end-of-recovery immediate wait
LOG:  checkpoint complete: wrote 14803 buffers (90.4%); ... lsn=0/5055ACB8, redo lsn=0/5055ACB8
LOG:  database system is ready to accept connections
```

| 로그 | 의미 |
|---|---|
| `last known up at 06:19:01` | `backup_label`의 `START TIME`. 서버 입장에서는 이 시점에 갑자기 멈춘 DB |
| `cp: can't stat '...history'` | 정상. 다른 타임라인이 있는지 확인하려고 없는 파일을 찾아본 것 |
| `starting backup recovery with redo LSN ...` | `backup_label`의 두 위치 그대로 |
| `starting point-in-time recovery to ...` | T를 인식함 |
| `consistent recovery state reached at 0/44000120` | 6번의 백업 `end point`. 여기서부터 데이터가 일관됨 |
| `recovery stopping before commit of transaction 127402` | **사고 DELETE의 커밋 직전에서 멈춤**. 커밋 시각 06:23:14.28이 T보다 뒤 |
| `redo done at 0/5055ACB8` | 멈춘 지점은 `...50` 안. 약 200MB의 WAL을 1.6초에 재생 |
| `last completed transaction ... 06:23:09.279` | T 이전에 마지막으로 커밋된 트랜잭션 |
| `selected new timeline ID: 2` | promote 후 새 타임라인 시작 |
| `wrote 14803 buffers (90.4%)` | 복구 종료 체크포인트. 최소 설정이라 `shared_buffers`가 기본값 128MB |

**복구는 커밋 시각만 비교합니다.** WAL에 시각이 남는 것은 커밋과 롤백 레코드뿐입니다. 그래서 복구는 "T 이후에 시작된 작업"이 아니라 **"T 이후에 커밋된 트랜잭션"**부터 버립니다. 커밋되지 않은 DELETE의 변경 기록은 WAL에 있어도 반영되지 않습니다.

**`last completed transaction`은 `lab`의 INSERT가 아닙니다.** `pitr_log` 1번 행의 시각은 06:23:08.47이고 로그의 시각은 06:23:09.28입니다. WAL은 클러스터 전체에 하나라서, 다른 DB나 Supabase 백그라운드 작업의 커밋도 같은 WAL에 섞여 기록됩니다.

## 10. 복구 결과 확인

```bash
psql -h /tmp -p 5433 -U supabase_admin -d lab
```

```sql
SELECT pg_is_in_recovery();
SELECT count(*) FROM orders;
SELECT * FROM pitr_log;
SELECT timeline_id FROM pg_control_checkpoint();
```

```
 pg_is_in_recovery
-------------------
 f

  count
---------
 2000000

 id |         note         |              at
----+----------------------+-------------------------------
  1 | 1. 백업 후 정상 작업 | 2026-12-12 06:23:08.467975+00

 timeline_id
-------------
           2
```

| 위치 | `orders` 행 수 | `pitr_log` | 타임라인 |
|---|---|---|---|
| 메인 (5432) | 979,953 | 1, 2번 | 1 |
| 복구 인스턴스 (5433) | **2,000,000** | **1번만** | **2** |

`pitr_log`에 2번 행이 없습니다. 사고만 빠지는 것이 아니라 **T 이후의 모든 변경**이 빠집니다. 그래서 클러스터 전체를 되돌리지 않고 필요한 데이터만 메인으로 가져옵니다.

## 11. 지워진 행을 메인으로 되돌리기

복구 인스턴스(5433)에서:

```sql
CREATE TABLE orders_recovered AS SELECT * FROM orders;
-- SELECT 2000000
```

메인으로 옮기기:

```bash
pg_dump -h /tmp -p 5433 -U supabase_admin -d lab -t orders_recovered \
  | psql -U supabase_admin -d lab
```

```
SET
...
 set_config
------------

SET
...
CREATE TABLE
ALTER TABLE
COPY 2000000
```

- `pg_dump`가 5433에서 plain SQL을 출력하고, 파이프로 `psql`이 메인에서 그대로 실행합니다. 중간 파일은 없습니다.
- 데이터는 행마다 INSERT가 아니라 `COPY ... FROM stdin` 한 문장으로 들어가서 빠릅니다. (`--inserts`를 주면 INSERT 문으로 출력)
- `set_config`는 `search_path`를 비우는 설정이고, `ALTER TABLE`은 소유자 지정입니다.

메인(5432)에서 없는 행만 넣기:

```sql
-- psql -U supabase_admin -d lab
BEGIN;
INSERT INTO orders
SELECT r.*
FROM orders_recovered r
WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = r.order_id);
-- INSERT 0 1020047

SELECT count(*) FROM orders;
-- 2000000

COMMIT;
DROP TABLE orders_recovered;
ANALYZE orders;
```

- 다시 넣은 행 수 1,020,047이 7번에서 지운 행 수와 같고, 전체가 A(2,000,000)로 돌아왔습니다.
- `BEGIN`으로 묶었기 때문에 개수가 틀렸다면 `ROLLBACK`으로 흔적 없이 되돌릴 수 있었습니다.
- 기본 키로 "메인에 없는 행"만 골라 넣기 때문에, 사고 이후 메인에 새로 들어온 행은 그대로 유지됩니다. 실제 상황에서는 사고 이후 **수정**된 행도 있을 수 있어서 업무 판단이 필요합니다.
- 100만 행을 지우고 다시 넣은 흔적은 블로트로 남습니다. 시나리오 5에서 이어서 봅니다.

## 12. 정리

```sql
-- psql -U supabase_admin -d lab
DROP TABLE pitr_log;
```

```bash
su -s /bin/bash postgres -c "$PGBIN/pg_ctl -D $R stop"
rm -rf /var/lib/postgresql/pitr_restore /var/lib/postgresql/pitr_restore.log
du -sh /var/lib/postgresql/backup /var/lib/postgresql/wal_archive
```

```
478.6M	/var/lib/postgresql/backup
736.0M	/var/lib/postgresql/wal_archive
```

남겨 두는 것 (시나리오 6에서 사용):

- `/etc/postgresql/pg_hba.conf`의 `local replication` 줄
- 베이스 백업 `base_01`과 WAL 아카이브 (16MB 파일 약 46개)

실습이 모두 끝나면 아카이빙을 끄고 컨테이너를 재시작한 뒤 아카이브를 지웁니다.

```sql
ALTER SYSTEM RESET archive_mode;
ALTER SYSTEM RESET archive_command;
```

---

## 트러블슈팅

| 증상 | 원인과 조치 |
|---|---|
| psql에서 `invalid command \` | `pg_restore`, `pg_dump` 같은 쉘 명령을 psql 안에서 실행함. `\q`로 나와서 실행 |
| `pg_basebackup: no pg_hba.conf entry for replication connection` | 4번의 `local replication` 줄이 없거나 다른 줄보다 아래에 있음 |
| hba를 고쳤는데 반영이 안 됨 | 데이터 디렉터리 안의 `pg_hba.conf`를 고친 경우. `SHOW hba_file`의 파일을 수정 |
| `ALTER SYSTEM` 후 `pending_restart = f` | 아직 reload 전. `SELECT pg_reload_conf();` 후 다시 확인 |
| `pg_switch_wal()` 직후 `archived_count = 0` | archiver가 비동기로 동작. 몇 초 뒤 다시 조회 |
| `failed_count`가 증가 | 아카이브 경로가 없거나 `postgres` 사용자가 쓸 권한이 없음. `docker logs`로 확인 |
| `could not access the server configuration file` | 복구 디렉터리에 `postgresql.conf`가 없음 (설정 파일이 데이터 디렉터리 밖에만 있는 환경) |
| `data directory ... has invalid permissions` | `chmod 700 $R`, 소유자는 `postgres` |
| `recovery ended before configured recovery target was reached` | 목표 시각 이후의 WAL이 아카이브에 없음. `pg_switch_wal()` 누락 |
| `requested recovery stop point is before consistent recovery point` | T가 베이스 백업 종료 시점보다 이름 |
| 로그가 `ready to accept read-only connections`에서 끝남 | 아직 복구 중. 몇 초 뒤 로그를 다시 확인 |
| `could not load library ...` | 복사된 `postgresql.auto.conf`에 라이브러리 설정이 있음. 끝에 `shared_preload_libraries = ''` 추가 |

---

## 결과 요약

| 항목 | 값 |
|---|---|
| `orders.dump` 크기 / `orders` 전체 크기 | 38.9 MB / 181 MB (테이블 123 MB) |
| `pg_dump` / `pg_restore -j 2` 소요 시간 | 6.2초 / 3.4초 |
| 베이스 백업 크기 | 439.7 MB (데이터 424 MB + WAL 16 MB) |
| `backup_label` START WAL LOCATION | `0/44000028` (`...44`) |
| A / B | 2,000,000 / 979,953 (`DELETE 1020047`) |
| T (목표 시각) | `2026-12-12 06:23:10.663267+00` |
| 복구 정지 지점 | 트랜잭션 127402 커밋 직전, `0/5055ACB8` |
| WAL 재생 시간 | 1.6초 (`...44` ~ `...50`) |
| 복구 인스턴스 행 수 / 타임라인 | 2,000,000 / 2 |
| 메인에 다시 넣은 행 수 | 1,020,047 → 최종 2,000,000 |

## 핵심 요약

| 배운 것 | 한 줄 정리 |
|---|---|
| `pg_dump -Fc` | 테이블 단위 논리 백업. 인덱스는 문장만, 데이터는 압축. 시작 시점 스냅샷이라 롤포워드 불가 |
| `pg_restore -j` | 병렬 복원. 같은 테이블의 인덱스와 제약 조건은 락 때문에 순서대로 실행 |
| 복제 접속 hba | `all`은 `replication`과 일치하지 않음. 서버가 쓰는 파일은 `SHOW hba_file`로 확인 |
| 설정 적용 단계 | `ALTER SYSTEM`(파일) → reload(메모리) → 일부 설정은 restart 필요 |
| WAL 아카이빙 | `archive_mode` + `archive_command`. 비동기, 덮어쓰기 방지, 켜기 전의 WAL은 없음 |
| `pg_basebackup` | 온라인 물리 백업. `backup_label`이 복구 시작 위치를 알려줌 |
| PITR | 베이스 백업 + `recovery.signal` + `restore_command` + `recovery_target_*` |
| 커밋 시각 기준 | 복구는 T 이후에 **커밋된** 트랜잭션부터 버림 |
| 클러스터 단위 | WAL은 클러스터에 하나. PITR하면 모든 DB가 함께 과거로 돌아감 |
| 옆에 복구 | 별도 인스턴스로 복구한 뒤 필요한 데이터만 가져오는 것이 안전 |
| 타임라인 | promote하면 새 타임라인. 같은 백업에서 여러 번 복구해도 역사가 섞이지 않음 |
