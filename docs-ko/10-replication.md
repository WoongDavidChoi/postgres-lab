# 10. 스트리밍 복제 구성

같은 이미지로 standby 컨테이너를 만들고 primary의 변경을 실시간으로 받게 합니다.

## 한눈에 보기

```text
Docker 네트워크 pglab
 ┌──────────────────────────┐   WAL 스트리밍   ┌──────────────────────────┐
 │ supabase-db (primary)    │ ───────────────▶ │ pg-standby (standby)     │
 │ 별칭 pg-primary          │  replicator 롤   │ 읽기 전용                │
 │ 172.19.0.2               │  슬롯 standby1   │ 172.19.0.3               │
 └──────────────────────────┘                  └──────────────────────────┘
```

| 준비물 | 단계 |
|---|---|
| `hot_standby`, `wal_log_hints` 켜기 | 10-2 |
| 복제 롤과 `pg_hba.conf` 규칙 | 10-3 |
| 복제 슬롯, 컨테이너 사이 네트워크 | 10-4 |
| `pg_basebackup -R`로 데이터 복사 | 10-5 |
| Supabase 설정 디렉터리 복사, 소유자 맞추기 | 10-6 |

## 10-1. 복제 관련 설정 확인

**입력**

```bash
source /root/pg-handson/resume.sh
A -c "SELECT name, setting, source, sourcefile FROM pg_settings WHERE name IN ('wal_level','max_wal_senders','max_replication_slots','hot_standby','wal_log_hints','max_slot_wal_keep_size') ORDER BY 1"
X grep -n 'hot_standby' /etc/postgresql-custom/wal-g.conf
```

**출력**

```text
Ready: supabase/postgres:17.6.1.136
          name          | setting |       source       |            sourcefile             
------------------------+---------+--------------------+-----------------------------------
 hot_standby            | off     | configuration file | /etc/postgresql-custom/wal-g.conf
 max_replication_slots  | 5       | configuration file | /etc/postgresql/postgresql.conf
 max_slot_wal_keep_size | 512     | configuration file | /etc/postgresql/postgresql.conf
 max_wal_senders        | 10      | configuration file | /etc/postgresql/postgresql.conf
 wal_level              | logical | configuration file | /etc/postgresql/postgresql.conf
 wal_log_hints          | off     | default            | 
(6 rows)

9:hot_standby = off
```

**설명**

- `hot_standby = off`가 Supabase의 `wal-g.conf` 9번째 줄에서 옵니다. 이대로 standby를 만들면 standby에 **읽기 접속조차 할 수 없습니다.**
- `wal_log_hints = off`이고 데이터 체크섬도 없어서 `pg_rewind`를 쓸 수 없습니다. 페일오버 뒤 옛 primary를 되감아야 할 때를 대비해 켭니다.
- `wal_level`, `max_wal_senders`, `max_replication_slots`는 이미 복제에 충분합니다.
- `max_slot_wal_keep_size = 512`(MB)는 슬롯이 붙잡을 수 있는 WAL의 상한입니다(11-3).

## 10-2. hot_standby와 wal_log_hints 켜기

**입력**

```bash
A -c "ALTER SYSTEM SET hot_standby = on" -c "ALTER SYSTEM SET wal_log_hints = on"
docker restart supabase-db
wait_ready
A -c "SHOW hot_standby" -c "SHOW wal_log_hints"
```

**출력**

```text
ALTER SYSTEM
ALTER SYSTEM
supabase-db
supabase-db: ready
 hot_standby 
-------------
 on
(1 row)

 wal_log_hints 
---------------
 on
(1 row)
```

**설명**

- 설정 파일보다 `postgresql.auto.conf`가 나중에 읽히므로 `ALTER SYSTEM` 값이 이깁니다.
- `hot_standby`는 primary에서는 효과가 없지만, `postgresql.auto.conf`가 `pg_basebackup`으로 standby에 복사되므로 여기서 켜 두면 standby에도 적용됩니다.
- 두 설정 모두 재시작이 필요합니다.

## 10-3. 복제 전용 롤과 접속 허용

**입력**

```bash
P -c "CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD '$PW'"
X sh -c 'echo "host replication replicator 0.0.0.0/0 scram-sha-256" >> /etc/postgresql/pg_hba.conf'
A -c "SELECT pg_reload_conf()" -c "SELECT line_number, type, database, user_name, address, auth_method FROM pg_hba_file_rules WHERE 'replication' = ANY(database)"
```

**출력**

```text
CREATE ROLE
 pg_reload_conf 
----------------
 t
(1 row)

 line_number | type  |   database    |    user_name     | address |  auth_method  
-------------+-------+---------------+------------------+---------+---------------
           1 | local | {replication} | {supabase_admin} |         | trust
          99 | host  | {replication} | {replicator}     | 0.0.0.0 | scram-sha-256
(2 rows)
```

**설명**

- 복제 연결에는 슈퍼유저가 아니라 `REPLICATION` 속성만 있으면 됩니다. Supabase의 `postgres`는 `CREATEROLE`과 `REPLICATION`을 가지고 있어서 이 롤을 만들 수 있었습니다. 비밀번호는 출력에서 `<PASSWORD>`로 가렸습니다.
- 기존 규칙은 소켓으로 접속하는 `supabase_admin`만 복제를 허용합니다(1번 줄). 다른 컨테이너에서 TCP로 접속하려면 `host replication` 규칙이 필요해서 99번 줄을 추가했습니다.
- **`database` 칸의 `all`은 복제 연결과 맞지 않습니다.** 복제 연결은 `replication`이라고 적힌 줄만 봅니다.
- 이 파일은 데이터 디렉터리 밖에 있어서 컨테이너를 다시 만들면 사라집니다.

## 10-4. 복제 슬롯과 Docker 네트워크

**입력**

```bash
A -c "SELECT pg_create_physical_replication_slot('standby1', true)" -c "SELECT slot_name, slot_type, active, restart_lsn, wal_status FROM pg_replication_slots"
docker network create pglab
docker network connect --alias pg-primary pglab supabase-db
docker network inspect pglab -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{println}}{{end}}'
```

**출력**

```text
 pg_create_physical_replication_slot 
-------------------------------------
 (standby1,4/B000028)
(1 row)

 slot_name | slot_type | active | restart_lsn | wal_status 
-----------+-----------+--------+-------------+------------
 standby1  | physical  | f      | 4/B000028   | reserved
(1 row)

7d99ce8c8894859fe7881e2074204f77be5916d975d3ceaa67f67822b0cf3c1f
supabase-db 172.19.0.2/16
```

**설명**

- `pg_create_physical_replication_slot('standby1', true)`: 두 번째 인자 `true`로 만들자마자 WAL을 붙잡게 했습니다(`restart_lsn`이 바로 정해짐). standby가 붙기 전에 생긴 WAL도 지워지지 않습니다.
- Supabase compose 네트워크는 그대로 두고 `pglab` 네트워크를 새로 만들어 `supabase-db`를 `pg-primary`라는 별칭으로 연결했습니다.

## 10-5. pg_basebackup으로 standby 데이터 만들기

**입력**

```bash
docker volume create pg-standby-data
docker run --rm --network pglab -v pg-standby-data:/var/lib/postgresql/data -e PGPASSWORD=$PW --entrypoint bash $IMAGE -c "
  pg_basebackup -h pg-primary -U replicator -D /var/lib/postgresql/data -X stream -S standby1 -R -c fast -v &&
  chown -R postgres:postgres /var/lib/postgresql/data && chmod 700 /var/lib/postgresql/data &&
  ls -l /var/lib/postgresql/data/standby.signal && grep primary_ /var/lib/postgresql/data/postgresql.auto.conf" 2>&1
```

**출력**

```text
pg-standby-data
pg_basebackup: initiating base backup, waiting for checkpoint to complete
pg_basebackup: checkpoint completed
pg_basebackup: write-ahead log start point: 4/C000028 on timeline 7
pg_basebackup: starting background WAL receiver
pg_basebackup: write-ahead log end point: 4/C000120
pg_basebackup: waiting for background process to finish streaming ...
pg_basebackup: syncing data to disk ...
pg_basebackup: renaming backup_manifest.tmp to backup_manifest
pg_basebackup: base backup completed
-rw-------    1 postgres postgres         0 Dec 19 04:38 /var/lib/postgresql/data/standby.signal
primary_conninfo = 'user=replicator password=<PASSWORD> channel_binding=prefer host=''pg-primary'' port=5432 sslmode=prefer sslnegotiation=postgres sslcompression=0 sslcertmode=allow sslsni=1 ssl_min_protocol_version=TLSv1.2 gssencmode=prefer krbsrvname=postgres gssdelegation=0 target_session_attrs=any load_balance_hosts=disable'
primary_slot_name = 'standby1'
```

**설명**

| `pg_basebackup` 옵션 | 뜻 |
|---|---|
| `-h pg-primary -U replicator` | 네트워크를 통해 복제 롤로 접속 |
| `-X stream` | 백업 중 생긴 WAL도 함께 받음 |
| `-S standby1` | 10-4에서 만든 슬롯 사용 |
| `-R` | `standby.signal`을 만들고 접속 정보를 `postgresql.auto.conf`에 기록 |
| `-c fast` | 체크포인트를 바로 실행 |

- 일회용 컨테이너(`--rm`)로 볼륨에 백업을 받은 뒤, 데이터 디렉터리 소유자와 권한(700)을 맞췄습니다.
- `-R`이 기록한 `primary_conninfo`에는 비밀번호가 평문으로 들어갑니다. 운영에서는 `.pgpass` 파일을 씁니다. 연결 옵션이 기본값까지 모두 적혀 있어서 길고, `application_name`은 없습니다(10-7에서 붙임).

## 10-6. standby 컨테이너 시작

**입력**

```bash
docker cp supabase-db:/etc/postgresql-custom /root/pg-handson/standby-custom
ls -ln /root/pg-handson/standby-custom | grep pgsodium
chown -R 100:101 /root/pg-handson/standby-custom
docker run -d --name pg-standby --network pglab \
  -v pg-standby-data:/var/lib/postgresql/data \
  -v /root/pg-handson/standby-custom:/etc/postgresql-custom \
  -e POSTGRES_PASSWORD=unused $IMAGE
wait_ready pg-standby
docker logs pg-standby 2>&1 | grep -E 'LOG|FATAL' | grep -v 'Peer authentication' | tail -8
```

**출력**

```text
-rw-r-----  1 0 0   64 Dec  4 15:16 pgsodium_root.key
c14f61f17b0f9a095041a9c5bb714917c055b4aff8a3079d552df29831e0ec3b
pg-standby: ready
 2026-12-19 04:38:25.064 UTC [41] LOG:  database system was interrupted; last known up at 2026-12-19 04:38:22 UTC
 2026-12-19 04:38:25.278 UTC [41] LOG:  starting backup recovery with redo LSN 4/C000028, checkpoint LSN 4/C000080, on timeline ID 7
 2026-12-19 04:38:25.279 UTC [41] LOG:  entering standby mode
 2026-12-19 04:38:25.281 UTC [41] LOG:  redo starts at 4/C000028
 2026-12-19 04:38:25.282 UTC [41] LOG:  completed backup recovery with redo LSN 4/C000028 and end LSN 4/C000120
 2026-12-19 04:38:25.282 UTC [41] LOG:  consistent recovery state reached at 4/C000120
 2026-12-19 04:38:25.282 UTC [1] LOG:  database system is ready to accept read-only connections
 2026-12-19 04:38:25.300 UTC [42] LOG:  started streaming WAL from primary at 4/D000000 on timeline 7
```

**설명**

- `docker cp`로 복사한 `pgsodium_root.key`의 소유자가 root(`0 0`)입니다. 이 키 파일은 권한이 640이라 컨테이너 안의 `postgres`(uid 100)가 읽지 못하고, 그러면 서버가 `FATAL: invalid secret key`로 바로 종료됩니다. 그래서 `chown -R 100:101`로 소유자를 맞춘 뒤 시작했습니다.
- standby 로그에서 진행 순서를 볼 수 있습니다.

| 로그 | 뜻 |
|---|---|
| `entering standby mode` | `standby.signal`이 있어 복구를 끝내지 않고 standby로 동작 |
| `consistent recovery state reached` | 데이터가 일관된 상태가 됨 |
| `ready to accept read-only connections` | `hot_standby = on`이라 읽기 접속 허용 |
| `started streaming WAL from primary at 4/D000000 on timeline 7` | 이후 WAL을 스트리밍으로 받음 |

## 10-7. 복제 상태 확인

**입력**

```bash
S -d postgres -c "ALTER SYSTEM SET primary_conninfo = 'host=pg-primary port=5432 user=replicator password=$PW application_name=standby1'" -c "SELECT pg_reload_conf()"
sleep 2
A -c "SELECT application_name, client_addr, state, sync_state FROM pg_stat_replication" -c "SELECT slot_name, active, wal_status FROM pg_replication_slots"
S -c "SELECT pg_is_in_recovery()" -c "SELECT status, sender_host, slot_name FROM pg_stat_wal_receiver"
```

**출력**

```text
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 application_name | client_addr |   state   | sync_state 
------------------+-------------+-----------+------------
 standby1         | 172.19.0.3  | streaming | async
(1 row)

 slot_name | active | wal_status 
-----------+--------+------------
 standby1  | t      | reserved
(1 row)

 pg_is_in_recovery 
-------------------
 t
(1 row)

  status   | sender_host | slot_name 
-----------+-------------+-----------
 streaming | pg-primary  | standby1
(1 row)
```

**설명**

- standby에서 `primary_conninfo`에 `application_name=standby1`을 붙였습니다. PostgreSQL 13부터는 reload만으로 다시 접속합니다. 이 이름은 동기 복제(11-6) 설정에 씁니다.
- primary의 `pg_stat_replication`에 `standby1`이 `streaming`, `async`로 보이고, 슬롯이 `active`입니다.
- standby는 `pg_is_in_recovery() = t`이고, WAL 수신 프로세스가 `pg-primary`에서 `standby1` 슬롯으로 받고 있습니다.
- `ALTER SYSTEM`은 WAL에 기록되지 않으므로 standby에서도 실행되고, primary로 전달되지도 않습니다.

## 10-8. primary에 쓰고 standby에서 읽기

**입력**

```bash
P -c "CREATE TABLE repl_check (id serial PRIMARY KEY, note text, at timestamptz DEFAULT now())" -c "INSERT INTO repl_check (note) VALUES ('first row')"
sleep 1
S -c "SELECT id, note FROM repl_check"
S -c "INSERT INTO repl_check (note) VALUES ('from standby')"
```

**출력**

```text
CREATE TABLE
INSERT 0 1
 id |   note    
----+-----------
  1 | first row
(1 row)

ERROR:  cannot execute INSERT in a read-only transaction
```

**설명**

- primary에서 만든 테이블과 행이 1초 뒤 standby에서 보입니다.
- standby에서 쓰기는 `read-only transaction` 오류로 거부됩니다. standby는 읽기 부하를 나눌 때 씁니다.

---

[이전](09-pitr.md) | [목차](README.md) | [다음](11-replication-ops.md)
