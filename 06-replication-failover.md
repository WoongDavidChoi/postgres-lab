# 시나리오 6: 스트리밍 복제와 페일오버

지금까지 쓴 Supabase PostgreSQL 컨테이너를 **primary**로 두고, 같은 이미지로 컨테이너를 하나 더 띄워 `pg_basebackup`으로 **standby**를 만듭니다.
복제 상태와 지연을 관찰하고, 복제 슬롯, Hot Standby 쿼리 충돌, 동기 복제, primary 장애 시 standby 승격(페일오버), 옛 primary 재합류, 원래 구성으로 되돌리기(스위치백)까지 실제로 실행한 결과를 정리합니다.

## 실습 환경

| 항목 | 값 |
|---|---|
| PostgreSQL | 17.6 |
| 이미지 | `supabase/postgres:17.6.1.136` |
| 구성 | Supabase self-hosted (docker compose) |
| primary | `supabase-db` (기존 컨테이너), `pglab` 네트워크 별칭 `pg-primary`, `172.19.0.2` |
| standby | `pg-standby` (새로 만든 컨테이너), `172.19.0.3` |
| Docker 네트워크 | `pglab` (새로 만듦, 기존 compose 네트워크는 그대로 유지) |
| 슈퍼유저 | `supabase_admin` |
| 실습 사용자 | `postgres` |
| 복제 전용 롤 | `replicator` |
| 실습 DB / 테이블 | `lab` / `orders` (200만 행) |

> **이번 시나리오의 원칙**
> - 복제 확인용 행은 `orders`에 `customer_id = -1`로 넣었습니다. 앞 시나리오의 테이블을 그대로 쓴다는 원칙 때문이며, 운영에서는 별도 테이블을 권장합니다. ([부록 B](#부록-b-운영에서는-별도의-확인용-테이블을-쓴다))
> - 부하용 UPDATE는 `amount = amount`로 값을 바꾸지 않고 WAL만 만듭니다.
> - 컨테이너 안에서 여러 줄을 붙여 넣다가 `exit`이 호스트 SSH 세션까지 끊은 일이 있었습니다. 이후로는 **`docker exec ... -c` 한 줄 형태**로 실행했습니다.
> - 이 문서의 13번(정리)은 실행하지 않았습니다. 실습 환경은 primary + standby 구성으로 남겨 두었습니다.

### 터미널과 변수

| 터미널 | 용도 |
|---|---|
| 원래 터미널 | `docker` 명령, 대부분의 조회 |
| 두 번째 터미널 | `\watch` 모니터링, 오래 실행되는 세션 (standby 스냅샷 유지, 동기 복제 대기) |

```bash
PRIMARY=supabase-db
IMAGE=$(docker inspect -f '{{.Config.Image}}' $PRIMARY)
echo $IMAGE
```

```
supabase/postgres:17.6.1.136
```

새 쉘을 열면 이 변수들을 다시 잡아야 합니다.

---

## 0. 사전 확인

### 0-1. 데이터 디렉터리 마운트 확인

```bash
docker inspect -f '{{range .Mounts}}{{.Type}}  {{.Source}} -> {{.Destination}}{{println}}{{end}}' $PRIMARY
```

```
volume  /var/lib/docker/volumes/supabase_db-config/_data -> /etc/postgresql-custom
bind  /root/supabase/docker/volumes/db/webhooks.sql -> /docker-entrypoint-initdb.d/init-scripts/98-webhooks.sql
...
bind  /root/supabase/docker/volumes/db/data -> /var/lib/postgresql/data
```

- 데이터 디렉터리는 호스트 경로를 바인드 마운트한 것입니다. 11번에서 `--volumes-from`으로 그대로 씁니다.
- `/etc/postgresql-custom`은 이름 있는 볼륨 `supabase_db-config`입니다. Supabase 추가 설정과 키 파일이 있습니다.
- 나머지 bind 항목은 초기화 SQL이라 데이터 디렉터리가 이미 있으면 실행되지 않습니다.

> **compose 환경 주의:** DB를 멈추면 의존하는 Supabase 서비스(auth, rest, realtime 등)가 에러를 냅니다. `docker compose down`이나 `up --force-recreate`는 실습 중 쓰지 않습니다. 컨테이너가 다시 만들어지면 `pg_hba.conf` 수정과 `pglab` 네트워크 연결이 사라집니다.

### 0-2. 복제 관련 설정 확인

```sql
SELECT name, setting, context
FROM pg_settings
WHERE name IN ('wal_level', 'max_wal_senders', 'max_replication_slots',
               'hot_standby', 'wal_keep_size', 'max_slot_wal_keep_size',
               'synchronous_standby_names', 'synchronous_commit',
               'wal_log_hints', 'data_checksums', 'listen_addresses')
ORDER BY name;
```

```
           name            | setting |  context
---------------------------+---------+------------
 data_checksums            | off     | internal
 hot_standby               | off     | postmaster
 listen_addresses          | *       | postmaster
 max_replication_slots     | 5       | postmaster
 max_slot_wal_keep_size    | 512     | sighup
 max_wal_senders           | 10      | postmaster
 synchronous_commit        | on      | user
 synchronous_standby_names |         | sighup
 wal_keep_size             | 0       | sighup
 wal_level                 | logical | postmaster
 wal_log_hints             | off     | postmaster
```

| 설정 | 값 | 판단 |
|---|---|---|
| `wal_level` | `logical` | `replica` 이상이라 복제 가능 |
| `max_wal_senders` / `max_replication_slots` | 10 / 5 | 충분 |
| `hot_standby` | **`off`** | 이대로 standby를 만들면 standby에 **접속 자체가 안 됨** → 0-3에서 켬 |
| `wal_log_hints` / `data_checksums` | **`off` / `off`** | `pg_rewind` 불가 → 0-3에서 `wal_log_hints` 켬 |
| `max_slot_wal_keep_size` | `512` (MB) | 슬롯이 붙잡을 수 있는 WAL 상한. 7번에서 관찰 |
| `wal_keep_size` | `0` | 슬롯 없이 따로 남기는 WAL 없음 |

### 0-3. hot_standby, wal_log_hints 켜기 (supabase_admin)

`hot_standby`는 primary에서는 효과가 없고 **standby가 될 서버에서** 의미가 있습니다. primary에 `ALTER SYSTEM`으로 넣으면 `postgresql.auto.conf`가 `pg_basebackup`으로 standby에 복사되고, 나중에 옛 primary가 standby가 될 때도 적용됩니다.

먼저 현재 값의 출처를 확인합니다. `source`가 `command line`이면 `ALTER SYSTEM`보다 우선해서 이 방법이 통하지 않습니다.

```sql
SELECT name, setting, source, sourcefile, sourceline
FROM pg_settings
WHERE name IN ('hot_standby', 'wal_log_hints');

SELECT slot_name, slot_type, active FROM pg_replication_slots;

ALTER SYSTEM SET hot_standby = on;
ALTER SYSTEM SET wal_log_hints = on;
```

```
     name      | setting |       source       |            sourcefile             | sourceline
---------------+---------+--------------------+-----------------------------------+------------
 hot_standby   | off     | configuration file | /etc/postgresql-custom/wal-g.conf |          9
 wal_log_hints | off     | default            |                                   |

 slot_name | slot_type | active
-----------+-----------+--------
(0 rows)

ALTER SYSTEM
ALTER SYSTEM
```

- `hot_standby = off`는 `wal-g.conf` 9번째 줄에서 왔습니다. 설정 파일 값이라 `postgresql.auto.conf`(가장 마지막에 읽힘)가 이깁니다.
- 기존 복제 슬롯은 없습니다.

`wal-g.conf` 내용도 확인했습니다. standby가 이 디렉터리를 그대로 복사해 가기 때문입니다.

```bash
docker exec $PRIMARY cat /etc/postgresql-custom/wal-g.conf
```

```
# - Archiving -
#archive_mode = on
#archive_command = '/usr/bin/admin-mgr wal-push %p >> /var/log/wal-g/wal-push.log 2>&1'
#archive_timeout = 120

# - Hot Standby -
hot_standby = off

# - Recovery Target -
#recovery_target_action = 'promote'
...
#recovery_target_timeline = 'current'

#restore_command = '/usr/bin/admin-mgr wal-fetch %f %p >> /var/log/wal-g/wal-fetch.log 2>&1'
```

- 실제로 적용되는 줄은 `hot_standby = off` 하나입니다.
- `restore_command`가 주석이라 standby는 스트리밍으로만 WAL을 받습니다.
- `recovery_target_timeline = 'current'`가 주석이라 기본값 `latest`가 쓰입니다. 페일오버 후 새 타임라인을 따라가려면 `latest`여야 합니다.

재시작합니다. 두 설정 모두 `postmaster` 설정입니다.

```bash
docker restart $PRIMARY
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SHOW hot_standby;" -c "SHOW wal_log_hints;"
```

```
supabase-db
psql: error: connection to server on socket "/run/postgresql/.s.PGSQL.5432" failed: No such file or directory
	Is the server running locally and accepting connections on that socket?
```

`docker restart`는 컨테이너가 시작되면 바로 끝나지만, PostgreSQL이 소켓을 만들기까지는 시간이 더 걸립니다. 서버가 뜨기 전에 psql을 실행해서 난 에러입니다. 이후로는 `pg_isready`로 먼저 확인합니다.

```bash
docker ps --filter name=supabase-db --format '{{.Names}}  {{.Status}}'
docker exec $PRIMARY pg_isready
```

```
supabase-db  Up About a minute (healthy)
/run/postgresql:5432 - accepting connections
```

```
 hot_standby
-------------
 on

 wal_log_hints
---------------
 on
```

> `wal_log_hints = on`이면 체크포인트 후 힌트 비트만 바뀌어도 전체 페이지 이미지(FPI)를 WAL에 남깁니다. WAL은 늘지만 `pg_rewind`가 바뀐 블록을 알 수 있습니다. **분기 전에 켜져 있어야** 의미가 있습니다.

---

## 1. 복제 전용 롤과 pg_hba.conf

### 1-1. 복제 롤

```sql
-- lab=> (postgres 롤로 실행)
CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD 'replpass';
\du replicator
```

```
CREATE ROLE
      List of roles
 Role name  | Attributes
------------+-------------
 replicator | Replication
```

복제 연결에는 슈퍼유저가 아니라 `REPLICATION` 속성만 있으면 됩니다. Supabase의 `postgres` 롤은 슈퍼유저가 아니지만 `CREATEROLE`과 `REPLICATION`을 가지고 있어서 이 롤을 만들 수 있었습니다. (PG 16부터는 자기가 가진 `REPLICATION` 속성만 다른 롤에 줄 수 있습니다.)

### 1-2. HBA 규칙

`pg_hba_file_rules`는 기본적으로 슈퍼유저만 조회할 수 있습니다.

```sql
SHOW hba_file;

SELECT line_number, type, database, user_name, address, auth_method, error
FROM pg_hba_file_rules
WHERE 'replication' = ANY(database);
```

```
          hba_file
-----------------------------
 /etc/postgresql/pg_hba.conf

 line_number | type  |   database    |    user_name     | address | auth_method | error
-------------+-------+---------------+------------------+---------+-------------+-------
           1 | local | {replication} | {supabase_admin} |         | trust       |
```

기존 규칙은 유닉스 소켓(`local`)의 `supabase_admin`만 허용합니다. 다른 컨테이너에서 TCP로 `replicator`가 접속하려면 `host` 규칙이 필요합니다.

> **포인트:** `database` 칸의 `all`은 **복제 연결과 매칭되지 않습니다.** 복제 연결은 `replication`이라고 적힌 줄만 봅니다.

```bash
# 컨테이너 안 (root)
HBA=/etc/postgresql/pg_hba.conf
echo "host replication replicator 0.0.0.0/0 scram-sha-256" >> $HBA
tail -3 $HBA
psql -U supabase_admin -d postgres -c 'SELECT pg_reload_conf();'
```

```
# IPv6 external connections
host  all  all  ::0/0     scram-sha-256
host replication replicator 0.0.0.0/0 scram-sha-256
 pg_reload_conf
----------------
 t
```

다시 확인합니다.

```
 line_number | type  |   database    |    user_name     | address |  auth_method  | error
-------------+-------+---------------+------------------+---------+---------------+-------
           1 | local | {replication} | {supabase_admin} |         | trust         |
          99 | host  | {replication} | {replicator}     | 0.0.0.0 | scram-sha-256 |
```

> `hba_file`은 데이터 디렉터리 밖(`/etc/postgresql/`)에 있어서 `pg_basebackup`으로 복사되지 않고, 컨테이너를 다시 만들면 사라집니다. (`docker stop/start`로는 유지)

---

## 2. 복제 슬롯

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres \
  -c "SELECT pg_create_physical_replication_slot('standby1');" \
  -c "SELECT slot_name, slot_type, active, restart_lsn, wal_status FROM pg_replication_slots;"
```

```
 pg_create_physical_replication_slot
-------------------------------------
 (standby1,)

 slot_name | slot_type | active | restart_lsn | wal_status
-----------+-----------+--------+-------------+------------
 standby1  | physical  | f      |             |
```

두 번째 인자(`immediately_reserve`)를 생략하면 `false`라서 **아직 WAL을 붙잡지 않습니다.** `restart_lsn`은 standby가 처음 접속할 때 정해집니다. 바로 예약하려면 `pg_create_physical_replication_slot('standby1', true)`로 만듭니다. (12번에서 이렇게 함)

---

## 3. Docker 네트워크

```bash
docker network create pglab
docker network connect --alias pg-primary pglab $PRIMARY
docker network inspect pglab -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{println}}{{end}}'
```

```
5d169149702543a457a151cfac57a8d71bf1328101fe03dcc7b16251e371962d
supabase-db 172.19.0.2/16
```

| 네트워크 | 대역 | 용도 |
|---|---|---|
| 기존 compose 네트워크 | `172.18.0.x` | Supabase 서비스들과 통신 (유지) |
| `pglab` | `172.19.0.x` | standby와 통신, 별칭 `pg-primary` |

---

## 4. pg_basebackup으로 standby 만들기

### 4-1. 베이스 백업

```bash
docker volume create pg-standby-data

docker run --rm --network pglab \
  -v pg-standby-data:/var/lib/postgresql/data \
  -e PGPASSWORD=replpass \
  --entrypoint bash $IMAGE -c "
    pg_basebackup -h pg-primary -U replicator \
      -D /var/lib/postgresql/data \
      -X stream -S standby1 -R -P &&
    chown -R postgres:postgres /var/lib/postgresql/data &&
    chmod 700 /var/lib/postgresql/data"
```

```
pg-standby-data
waiting for checkpoint
235398/434520 kB (54%), 0/1 tablespace
434531/434531 kB (100%), 0/1 tablespace
434531/434531 kB (100%), 1/1 tablespace
```

| 옵션 | 의미 |
|---|---|
| `-X stream` | 백업 중 생긴 WAL을 별도 연결로 같이 받음 |
| `-S standby1` | 2번의 슬롯 사용 |
| `-R` | `standby.signal` 생성, `primary_conninfo`와 `primary_slot_name`을 `postgresql.auto.conf`에 기록 |
| `-P` | 진행률 |

- `waiting for checkpoint`: 백업 시작 지점을 정하려고 primary에 체크포인트를 요청한 것입니다. 기본은 spread 체크포인트라 오래 걸릴 수 있고, `-c fast`로 줄일 수 있습니다.
- 약 424MB: `lab` 외에 `postgres`, `_supabase` 등 클러스터 전체가 복사되었습니다.

`-R`이 써 넣은 내용과 슬롯 상태:

```
-rw-------    1 postgres postgres         0 Dec 14 02:25 /var/lib/postgresql/data/standby.signal
primary_conninfo = 'user=replicator password=replpass channel_binding=prefer host=''pg-primary'' port=5432 sslmode=prefer ... target_session_attrs=any load_balance_hosts=disable'
primary_slot_name = 'standby1'
```

```
 slot_name | active | restart_lsn | wal_status
-----------+--------+-------------+------------
 standby1  | f      | 0/E3000000  | reserved
```

- `primary_conninfo`가 긴 것은 libpq 연결 옵션을 기본값까지 모두 적었기 때문입니다. `host=''pg-primary''`는 따옴표 이스케이프입니다.
- 비밀번호가 평문으로 저장됩니다. 운영에서는 `.pgpass`를 씁니다.
- `application_name`이 없어서 4-4에서 붙입니다.
- 슬롯은 이제 `restart_lsn`이 정해지고 `reserved`입니다.

### 4-2. Supabase 설정 디렉터리 복사

```bash
docker cp $PRIMARY:/etc/postgresql-custom ./standby-custom
ls ./standby-custom
```

```
Successfully copied 40.4kB to /root/standby-custom
conf.d  extension-custom-scripts  pgsodium_root.key  read-replica.conf  supautils.conf  wal-g.conf
```

### 4-3. standby 시작 (첫 시도 실패)

```bash
docker run -d --name pg-standby --network pglab \
  -v pg-standby-data:/var/lib/postgresql/data \
  -v "$PWD/standby-custom":/etc/postgresql-custom \
  -e POSTGRES_PASSWORD=unused \
  $IMAGE
docker logs -f pg-standby
```

```
PostgreSQL Database directory appears to contain a database; Skipping initialization

 LOG:  pgaudit extension initialized
cat: can't open '/etc/postgresql-custom/pgsodium_root.key': Permission denied
 FATAL:  invalid secret key
 LOG:  database system is shut down
```

> **트러블슈팅: `pgsodium_root.key: Permission denied` → `FATAL: invalid secret key`**
> `docker cp`는 파일을 호스트의 root 소유로 복사합니다. Supabase는 `pgsodium`을 `shared_preload_libraries`로 로드하고, 서버 시작 때 키 파일(권한 `640`)을 읽습니다. 컨테이너 안의 `postgres`가 읽지 못해 서버가 바로 종료됐습니다.

원본과 복사본의 소유자를 비교합니다. `docker cp -a`로 다시 복사해도 이 환경에서는 소유자가 유지되지 않았습니다.

```bash
docker exec $PRIMARY ls -ln /etc/postgresql-custom
rm -rf ./standby-custom
docker cp -a $PRIMARY:/etc/postgresql-custom ./standby-custom
ls -ln ./standby-custom
```

```
-rw-r-----    1 100      101             64 Dec  4 23:16 pgsodium_root.key      ← 원본 (100:101 = postgres)
-rw-r-----  1 0 0   64 Dec  4 15:16 pgsodium_root.key                          ← 복사본 (root)
```

직접 소유자를 바꿉니다.

```bash
chown -R 100:101 ./standby-custom
ls -ln ./standby-custom
```

```
drwxr-xr-x  2 100 101  132 Dec  4 15:16 conf.d
drwxr-xr-x 11 100 101  191 Dec  4 15:16 extension-custom-scripts
-rw-r-----  1 100 101   64 Dec  4 15:16 pgsodium_root.key
-rw-r--r--  1 100 101  218 Jun 15 05:47 read-replica.conf
-rw-r--r--  1 100 101 4947 Jun 15 05:49 supautils.conf
-rw-r--r--  1 100 101  463 Jun 15 05:47 wal-g.conf
```

### 4-4. standby 시작 (성공)

컨테이너가 바로 죽으면 루프가 멈추도록 확인합니다.

```bash
docker start pg-standby
for i in $(seq 1 30); do
  docker exec pg-standby pg_isready -q 2>/dev/null && { echo ready; break; }
  [ "$(docker inspect -f '{{.State.Running}}' pg-standby)" = "false" ] && { echo "container exited"; break; }
  sleep 1
done
docker logs --tail 10 pg-standby
```

```
pg-standby
ready
 LOG:  starting backup recovery with redo LSN 0/E3000058, checkpoint LSN 0/E30000B0, on timeline ID 1
 LOG:  entering standby mode
 LOG:  redo starts at 0/E3000058
 LOG:  completed backup recovery with redo LSN 0/E3000058 and end LSN 0/E3000150
 LOG:  consistent recovery state reached at 0/E3000150
 LOG:  database system is ready to accept read-only connections
 LOG:  started streaming WAL from primary at 0/E4000000 on timeline 1
 root@root FATAL:  Peer authentication failed for user "root"
```

| 로그 | 의미 |
|---|---|
| `starting backup recovery with redo LSN 0/E3000058` | 백업 시작 때의 체크포인트부터 WAL 재생 |
| `entering standby mode` | `standby.signal`이 있어 복구를 끝내지 않고 standby로 동작 |
| `completed backup recovery ... end LSN 0/E3000150` | 백업 중 바뀐 부분까지 재생 완료 |
| `consistent recovery state reached` | 데이터가 일관된 상태. 이때부터 읽기 가능 |
| `ready to accept read-only connections` | `hot_standby = on`이라 읽기 접속 허용 (0-3을 안 했으면 이 줄이 없음) |
| `started streaming WAL from primary at 0/E4000000` | 이후 WAL을 스트리밍으로 수신. 슬롯의 `restart_lsn`(`0/E3000000`) 다음 세그먼트부터 |
| `Peer authentication failed for user "root"` | `pg_isready`가 root로 접속 시도한 것. 서버가 응답했으므로 `pg_isready`는 성공으로 판단. 무시 |

### 4-5. standby 상태 확인과 이름 붙이기

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres \
  -c "SELECT pg_is_in_recovery();" \
  -c "SELECT status, sender_host, slot_name FROM pg_stat_wal_receiver;"

docker exec -it pg-standby psql -U supabase_admin -d postgres \
  -c "ALTER SYSTEM SET primary_conninfo = 'host=pg-primary port=5432 user=replicator password=replpass application_name=standby1';" \
  -c "SELECT pg_reload_conf();"
```

```
 pg_is_in_recovery
-------------------
 t

  status   | sender_host | slot_name
-----------+-------------+-----------
 streaming | pg-primary  | standby1

ALTER SYSTEM
 pg_reload_conf
----------------
 t
```

- `ALTER SYSTEM`은 WAL에 기록되지 않고 그 서버의 `postgresql.auto.conf`만 고치므로 standby에서도 실행됩니다. 반대로 primary의 `ALTER SYSTEM`도 standby로 복제되지 않습니다.
- PG 13부터 `primary_conninfo`는 reload로 바뀌고, WAL 수신 프로세스가 새 설정으로 다시 접속합니다.

---

## 5. 복제 상태 확인

### 5-1. primary에서

```sql
SELECT pid, application_name, client_addr, state, sync_state FROM pg_stat_replication;
SELECT slot_name, active, active_pid, restart_lsn, wal_status FROM pg_replication_slots;
```

```
 pid  | application_name | client_addr |   state   | sync_state
------+------------------+-------------+-----------+------------
 1388 | standby1         | 172.19.0.3  | streaming | async

 slot_name | active | active_pid | restart_lsn | wal_status
-----------+--------+------------+-------------+------------
 standby1  | t      |       1388 | 0/E4001A28  | reserved
```

| 컬럼 | 의미 |
|---|---|
| `state` | `streaming`이면 정상. 따라잡는 중이면 `catchup` |
| `sync_state` | `async` / `sync` / `potential` / `quorum` |
| `sent_lsn` / `write_lsn` / `flush_lsn` / `replay_lsn` | 보낸 위치 / standby가 OS에 쓴 위치 / 디스크에 flush한 위치 / 재생한 위치 |
| `*_lag` | 각 단계까지 걸린 시간. 쓰기가 없으면 잠시 후 NULL |

슬롯의 `active_pid`가 `pg_stat_replication.pid`와 같고, `restart_lsn`이 standby가 받은 만큼 앞으로 이동했습니다.

### 5-2. 데이터 비교

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "SELECT count(*), max(order_id) FROM orders;"
docker exec -it pg-standby psql -U postgres -d lab -c "SELECT count(*), max(order_id) FROM orders;"
```

```
  count  |   max
---------+---------
 2000000 | 2000000      ← primary

  count  |   max
---------+---------
 2000000 | 2000000      ← standby
```

---

## 6. 복제 동작 확인

### 6-1. primary에 쓰고 standby에서 읽기

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'REPL_TEST', 0, now()) RETURNING order_id;"
docker exec -it pg-standby psql -U postgres -d lab -c "SELECT * FROM orders WHERE customer_id = -1;"
```

```
 order_id
----------
  2000001
INSERT 0 1

 order_id | customer_id |  status   | amount |         created_at
----------+-------------+-----------+--------+----------------------------
  2000001 |          -1 | REPL_TEST |   0.00 | 2026-12-14 02:35:19.054219
```

### 6-2. standby에서 쓰기 시도

```bash
docker exec -it pg-standby psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status) VALUES (-1, 'FAIL');"
```

```
ERROR:  cannot execute INSERT in a read-only transaction
```

standby는 복구 중인 서버라 모든 트랜잭션이 읽기 전용입니다. 데이터는 primary의 WAL로만 바뀝니다. ([부록 A-3](#a-3-hot-standby))

### 6-3. 쓰기 부하 중 지연 관찰

부하 스크립트:

```bash
docker exec $PRIMARY sh -c 'printf "%s\n" "\\set id random(1, 2000000)" "UPDATE orders SET amount = amount WHERE order_id = :id;" > /tmp/write.sql && cat /tmp/write.sql'
```

```
\set id random(1, 2000000)
UPDATE orders SET amount = amount WHERE order_id = :id;
```

두 번째 터미널에서 모니터링합니다.

> **주의:** `psql -c "SELECT ..." -c '\watch 1'`은 `\watch cannot be used with an empty query`로 실패합니다. 첫 `-c`가 실행 후 버퍼를 비우기 때문입니다. psql에 접속해서 쿼리 뒤에 `\watch 1`을 붙입니다.

```sql
-- docker exec -it supabase-db psql -U supabase_admin -d postgres
SELECT application_name, state, pg_current_wal_lsn() AS current_lsn, replay_lsn,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS replay_gap,
       write_lag, flush_lag, replay_lag
FROM pg_stat_replication
\watch 1
```

부하 전:

```
 application_name |   state   | current_lsn | replay_lsn | replay_gap |    write_lag    |    flush_lag    |   replay_lag
------------------+-----------+-------------+------------+------------+-----------------+-----------------+-----------------
 standby1         | streaming | 0/E40072C0  | 0/E40072C0 | 0 bytes    | 00:00:00.000404 | 00:00:00.001155 | 00:00:00.001391
```

원래 터미널에서 60초 부하:

```bash
docker exec $PRIMARY pgbench -U postgres -n -c 4 -T 60 -f /tmp/write.sql lab
```

부하 중:

```
 current_lsn | replay_lsn | replay_gap |    write_lag    |    flush_lag    |   replay_lag
-------------+------------+------------+-----------------+-----------------+-----------------
 0/EFAE5B98  | 0/EFAE59E0 | 440 bytes  | 00:00:00.000071 | 00:00:00.000549 | 00:00:00.000567
 0/EFC883A8  | 0/EFC882D0 | 216 bytes  | 00:00:00.000208 | 00:00:00.000684 | 00:00:00.000684
 0/EFDC4EF0  | 0/EFDC48D0 | 1568 bytes | 00:00:00.000275 | 00:00:00.000951 | 00:00:00.000951
```

pgbench 결과:

```
number of transactions actually processed: 219160
latency average = 1.095 ms
tps = 3653.789781 (without initial connection time)
```

| 관찰 | 해석 |
|---|---|
| `replay_gap` 수백~1,500 bytes | 초당 MB 단위로 써도 standby가 거의 실시간으로 따라옴 |
| `write ≤ flush ≤ replay` | WAL이 그 순서로 처리됨. 같은 호스트라 모두 1ms 미만 |
| LSN `0/E40072C0` → `0/EFDC4EF0` (약 30초) | 값은 안 바꿨는데 WAL 약 190MB. 체크포인트 후 첫 수정마다 전체 페이지 이미지(FPI)를 기록하기 때문 (`wal_log_hints`도 영향) |
| 부하 없을 때도 LSN이 조금씩 증가 | Supabase 백그라운드 작업(pg_cron 등)의 WAL |
| 3,654 tps, 1.1ms | 시나리오 1의 PK 읽기(약 43,868 tps)보다 약 12배 느림. 커밋마다 WAL fsync 대기. 비동기 복제라 복제 비용은 거의 없음 |

### 6-4. 재생 일시 정지로 지연 만들기

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_wal_replay_pause();" -c "SELECT pg_get_wal_replay_pause_state();"
```

```
 pg_wal_replay_pause
---------------------


 pg_get_wal_replay_pause_state
-------------------------------
 paused
```

| 상태 | 의미 |
|---|---|
| `not paused` | 정상 재생 |
| `pause requested` | 요청은 받았고 진행 중인 레코드를 끝내는 중 |
| `paused` | 완전히 멈춤. WAL은 계속 받음 |

primary에 쓰고 standby에서 봅니다.

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'WHILE_PAUSED', 0, now());"
docker exec -it pg-standby psql -U postgres -d lab \
  -c "SELECT status FROM orders WHERE customer_id = -1;" \
  -c "SELECT pg_last_wal_receive_lsn() AS receive_lsn, pg_last_wal_replay_lsn() AS replay_lsn, pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()) AS not_applied_bytes;"
```

```
  status
-----------
 REPL_TEST

 receive_lsn | replay_lsn | not_applied_bytes
-------------+------------+-------------------
 0/F2187D40  | 0/F2184378 |             14792
```

primary에서 본 모습:

```
  sent_lsn  | write_lsn  | flush_lsn  | replay_lsn |   replay_lag
------------+------------+------------+------------+-----------------
 0/F2188170 | 0/F2188170 | 0/F2188170 | 0/F2184378 | 00:02:45.076504
```

재개:

```bash
docker exec -it pg-standby psql -U supabase_admin -d lab -c "SELECT pg_wal_replay_resume();" -c "SELECT status FROM orders WHERE customer_id = -1;"
```

```
    status
--------------
 REPL_TEST
 WHILE_PAUSED
```

> **포인트:** "받은 것"(write/flush)과 "적용한 것"(replay)은 다릅니다. 데이터 손실 관점에서는 `flush_lsn`이 중요합니다. 지금 primary가 죽어도 standby 디스크에 WAL이 있으니 승격하면 복구됩니다. standby에서 읽는 데이터가 얼마나 최신인지는 `replay_lsn`과 `replay_lag`로 봅니다. 위 상태에서 standby를 읽으면 2분 45초 전 데이터입니다.

---

## 7. 복제 슬롯이 WAL을 붙잡는 모습

standby를 멈추고 기준값을 봅니다.

```bash
docker stop pg-standby
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT slot_name, active, wal_status, pg_size_pretty(safe_wal_size) AS safe_wal_size, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal FROM pg_replication_slots;"
```

```
 slot_name | active | wal_status | safe_wal_size | retained_wal
-----------+--------+------------+---------------+--------------
 standby1  | f      | reserved   | 526 MB        | 96 bytes
```

`safe_wal_size`는 슬롯이 위험해지기 전까지 더 쓸 수 있는 WAL 양입니다. 계산이 16MB 세그먼트 경계 기준이라 한도(512MB)보다 조금 크게 나옵니다.

6-3에서 30초에 약 190MB가 생겼으므로 한도를 넘지 않게 **10초**만 부하를 줍니다.

```bash
docker exec $PRIMARY pgbench -U postgres -n -c 4 -T 10 -f /tmp/write.sql lab
```

```
number of transactions actually processed: 32215
latency average = 1.239 ms
tps = 3228.866336 (without initial connection time)
```

```
 slot_name | active | wal_status | safe_wal_size | retained_wal
-----------+--------+------------+---------------+--------------
 standby1  | f      | reserved   | 390 MB        | 136 MB
```

| 항목 | 부하 전 | 10초 부하 후 |
|---|---|---|
| `retained_wal` | 96 bytes | **136 MB** |
| `safe_wal_size` | 526 MB | **390 MB** |

| `wal_status` | 의미 |
|---|---|
| `reserved` | `max_wal_size` 범위 안 |
| `extended` | 그 범위를 넘었지만 슬롯 때문에 보존 |
| `unreserved` | `max_slot_wal_keep_size` 초과. 다음 체크포인트에 지워질 수 있음 |
| `lost` | 이미 지워짐. 이 standby는 다시 만들어야 함 |

같은 부하를 40초 정도 더 줬다면 512MB 한도를 넘었을 것입니다. 한도가 `-1`(무제한)이면 standby가 돌아오지 않는 동안 primary 디스크가 계속 찹니다.

standby를 다시 켭니다.

```bash
docker start pg-standby
docker exec -it $PRIMARY psql -U supabase_admin -d postgres \
  -c "SELECT application_name, state, replay_lag FROM pg_stat_replication;" \
  -c "SELECT slot_name, active, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal FROM pg_replication_slots;"
```

```
 application_name |   state   |   replay_lag
------------------+-----------+-----------------
 standby1         | streaming | 00:00:00.004414

 slot_name | active | retained_wal
-----------+--------+--------------
 standby1  | t      | 0 bytes
```

몇 초 만에 136MB를 따라잡았고 슬롯이 WAL을 놓아줬습니다. 슬롯이 없었다면 standby가 돌아왔을 때 `requested WAL segment ... has already been removed`로 실패했을 수 있습니다. ([부록 A-1](#a-1-복제-슬롯))

---

## 8. Hot Standby 쿼리 충돌

### 8-1. 충돌 재현 (`hot_standby_feedback = off`)

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SHOW max_standby_streaming_delay;" -c "SHOW hot_standby_feedback;"
```

```
 max_standby_streaming_delay
-----------------------------
 30s

 hot_standby_feedback
----------------------
 off
```

두 번째 터미널에서 standby에 스냅샷을 잡고 기다립니다.

```sql
-- docker exec -it pg-standby psql -U postgres -d lab
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM orders;
SELECT pg_sleep(120);
```

원래 터미널에서 primary에 dead tuple을 만들고 VACUUM합니다.

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "UPDATE orders SET amount = amount WHERE order_id <= 200000;" -c "VACUUM orders;"
```

```
UPDATE 200000
VACUUM
```

약 30초 후 standby:

```
BEGIN
  count
---------
 2000002

ERROR:  canceling statement due to conflict with recovery
DETAIL:  User query might have needed to see row versions that must be removed.
```

```sql
ROLLBACK;
SELECT datname, confl_snapshot, confl_lock FROM pg_stat_database_conflicts WHERE datname = 'lab';
```

```
 datname | confl_snapshot | confl_lock
---------+----------------+------------
 lab     |              1 |          0
```

| 순서 | 일어난 일 |
|---|---|
| 1 | standby 세션이 UPDATE 이전 시점의 스냅샷을 잡음 → 옛 행 버전을 봐야 함 |
| 2 | primary의 VACUUM이 옛 버전을 지우고, 그 정리 WAL이 standby에 도착 |
| 3 | 재생하면 세션이 볼 행이 사라지므로 standby가 재생을 미루고 기다림 |
| 4 | `max_standby_streaming_delay`(30초) 초과 → 재생을 우선해서 쿼리 취소 |

- 취소된 쿼리는 `count(*)`가 아니라 같은 스냅샷을 쓰던 `pg_sleep`입니다.
- 프롬프트 `lab=!>`는 트랜잭션이 에러로 중단된 상태입니다. `ROLLBACK` 외에는 실행되지 않습니다.
- `confl_snapshot`은 스냅샷 충돌 횟수, `confl_lock`은 primary의 강한 락(예: `ALTER TABLE`)과 부딪혀 취소된 횟수입니다.

### 8-2. hot_standby_feedback으로 막기

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "ALTER SYSTEM SET hot_standby_feedback = on;" -c "SELECT pg_reload_conf();" -c "SHOW hot_standby_feedback;"
```

```
ALTER SYSTEM
 pg_reload_conf
----------------
 t

 hot_standby_feedback
----------------------
 off
```

> `pg_reload_conf()`는 SIGHUP만 보내고 바로 돌아옵니다. 각 세션은 다음 명령을 시작할 때 설정을 다시 읽기 때문에 같은 세션에서 곧바로 실행한 `SHOW`는 옛 값을 보일 수 있습니다. 새 세션으로 확인하면 `on`입니다.

8-1을 다시 합니다. standby 세션이 `pg_sleep(120)` 중일 때 primary에서 봅니다.

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT application_name, backend_xmin FROM pg_stat_replication;" -c "SELECT slot_name, xmin FROM pg_replication_slots;"
```

```
 application_name | backend_xmin
------------------+--------------
 standby1         |

 slot_name |  xmin
-----------+--------
 standby1  | 412303
```

슬롯을 쓰는 복제에서는 standby가 보낸 xmin이 walsender가 아니라 **슬롯에** 기록됩니다. 그래서 `backend_xmin`은 비어 있고 슬롯의 `xmin`에 값이 있습니다.

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "UPDATE orders SET amount = amount WHERE order_id <= 200000;" -c "VACUUM (VERBOSE) orders;"
```

```
UPDATE 200000
INFO:  finished vacuuming "lab.public.orders": index scans: 0
pages: 0 removed, 17513 remain, 17252 scanned (98.51% of total)
tuples: 0 removed, 2197132 remain, 200000 are dead but not yet removable
removable cutoff: 412303, which was 7 XIDs old when operation ended
...
WAL usage: 3 records, 3 full page images, 21107 bytes
```

standby 세션은 120초를 다 채우고 끝났습니다.

```
 pg_sleep
----------


lab=*> COMMIT;
```

`COMMIT`으로 스냅샷을 풀고 VACUUM을 다시 합니다.

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "VACUUM (VERBOSE) orders;" 2>&1 | grep -E "tuples:|removable cutoff" | head -2
```

```
tuples: 200000 removed, 1997132 remain, 0 are dead but not yet removable
removable cutoff: 412340, which was 2 XIDs old when operation ended
```

| | `feedback = off` (8-1) | `on`, 스냅샷 유지 중 | `on`, `COMMIT` 후 |
|---|---|---|---|
| `removable cutoff` | - | 412303 (= 슬롯 `xmin`) | 412340 |
| 삭제된 dead tuple | 200,000 | **0** | 200,000 |
| 보류된 dead tuple | 0 | **200,000** | 0 |
| standby 쿼리 | 30초 후 취소 | 끝까지 실행 | - |

> **트레이드오프:** `hot_standby_feedback = on`이면 standby 쿼리는 안전하지만 **standby의 긴 쿼리가 primary의 블로트를 만듭니다.** 시나리오 5의 `idle in transaction`과 같은 원리인데 원인이 다른 서버에 있습니다. primary의 VACUUM이 이유 없이 안 지워지면 `pg_replication_slots.xmin`을 확인합니다.
> `1997132 remain`은 VACUUM이 건너뛴 페이지를 추정한 값이라 실제 행 수와 조금 다릅니다.

`hot_standby_feedback`은 켠 채로 진행했습니다.

---

## 9. 동기 복제

### 9-1. 동기 복제 켜기

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "ALTER SYSTEM SET synchronous_standby_names = 'standby1';" -c "SELECT pg_reload_conf();"
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT application_name, state, sync_state FROM pg_stat_replication;"
```

```
 application_name |   state   | sync_state
------------------+-----------+------------
 standby1         | streaming | sync
```

`synchronous_standby_names`에 적는 이름은 standby의 `primary_conninfo`에 있는 `application_name`입니다. 4-5에서 이름을 붙이지 않았다면 기본값 `walreceiver`로 접속해서 `'standby1'`과 맞지 않습니다. 슬롯 이름과는 관계없습니다. ([부록 A-5](#a-5-동기-복제와-synchronous_standby_names))

### 9-2. standby가 죽으면 커밋이 멈춤

```bash
docker stop pg-standby
```

두 번째 터미널:

```bash
docker exec -it supabase-db psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'SYNC_WAIT', 0, now());"
# 끝나지 않고 멈춤
```

원래 터미널:

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "SELECT pid, state, wait_event_type, wait_event, left(query, 50) AS query FROM pg_stat_activity WHERE wait_event = 'SyncRep';"
docker exec -it $PRIMARY psql -U postgres -d lab -c "SELECT status FROM orders WHERE customer_id = -1;"
```

```
  pid  | state  | wait_event_type | wait_event |                       query
-------+--------+-----------------+------------+----------------------------------------------------
 14704 | active | IPC             | SyncRep    | INSERT INTO orders (customer_id, status, amount, c

    status
--------------
 REPL_TEST
 WHILE_PAUSED
```

- 기다리는 세션은 `IPC` / `SyncRep` 대기입니다. 락(`Lock`)이나 I/O(`IO`) 대기가 아닙니다. 운영에서 쓰기가 전부 멈췄는데 `SyncRep`가 쌓여 있으면 원인은 동기 standby입니다.
- 커밋 레코드는 이미 primary WAL에 있지만, 기다리는 동안은 **다른 세션에 보이지 않습니다.**

두 번째 터미널에서 `Ctrl+C`:

```
^CCancel request sent
WARNING:  canceling wait for synchronous replication due to user request
DETAIL:  The transaction has already committed locally, but might not have been replicated to the standby.
INSERT 0 1
```

```
    status
--------------
 SYNC_WAIT
 REPL_TEST
 WHILE_PAUSED
```

| 시점 | primary 디스크 | 다른 세션 | standby |
|---|---|---|---|
| 기다리는 중 | 커밋됨 | 안 보임 | 없음 |
| 취소 후 | 커밋됨 | **보임** | 여전히 없음 |

> **포인트:** 취소해도 **롤백되지 않습니다.** 결과는 ERROR가 아니라 `INSERT 0 1`입니다. 이 순간 primary가 죽고 standby를 승격하면 이 행은 사라집니다. 애플리케이션은 이 WARNING을 무시하면 안 됩니다. standby가 1대뿐인 동기 복제에서는 standby 장애가 곧 쓰기 장애이므로, 운영에서는 `ANY 1 (s1, s2)`처럼 여러 대를 둡니다.

### 9-3. 비동기로 되돌리기

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "ALTER SYSTEM RESET synchronous_standby_names;" -c "SELECT pg_reload_conf();"
docker start pg-standby
```

```
 application_name |   state   | sync_state
------------------+-----------+------------
 standby1         | streaming | async

    status          ← standby
--------------
 SYNC_WAIT
 REPL_TEST
 WHILE_PAUSED
```

standby가 꺼진 동안 슬롯이 WAL을 붙잡아 두었으므로 `SYNC_WAIT`도 standby에 넘어왔습니다.

---

## 10. 다중 호스트 접속 문자열

`postgres` 롤 비밀번호는 Supabase self-hosted의 `.env`에 있는 `POSTGRES_PASSWORD`입니다. 화면에 출력하지 않고 변수로 읽습니다.

```bash
PGPW=$(grep '^POSTGRES_PASSWORD=' /root/supabase/docker/.env | cut -d= -f2-)
docker exec -it -e PGPASSWORD="$PGPW" pg-standby psql "host=pg-primary,pg-standby port=5432 dbname=lab user=postgres target_session_attrs=read-write" -c "SELECT inet_server_addr(), pg_is_in_recovery();"
```

```
 inet_server_addr | pg_is_in_recovery
------------------+-------------------
 172.19.0.2       | f
```

두 서버에 동시에 접속하는 것이 아니라, **목록을 순서대로 시도해서 조건에 맞는 한 곳에만** 접속합니다. 첫 번째 `pg-primary`가 쓰기 가능하므로 거기서 멈췄습니다. ([부록 A-6](#a-6-다중-호스트-접속))

---

## 11. 페일오버

### 11-1. 장애 전 기록

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'BEFORE_FAILOVER', 0, now());" -c "SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn());"
```

```
INSERT 0 1
 pg_current_wal_lsn |     pg_walfile_name
--------------------+--------------------------
 1/1E152908         | 00000001000000010000001E
```

| WAL 파일 이름 부분 | 값 | 의미 |
|---|---|---|
| 앞 8자리 | `00000001` | **타임라인 1** |
| 가운데 8자리 | `00000001` | LSN의 `/` 앞부분 |
| 뒤 8자리 | `0000001E` | 16MB 세그먼트 번호 (LSN `1E152908`의 앞 두 자리) |

```bash
docker exec -it pg-standby psql -U postgres -d lab -c "SELECT pg_last_wal_replay_lsn();" -c "SELECT status FROM orders WHERE customer_id = -1 ORDER BY order_id;"
```

```
 pg_last_wal_replay_lsn
------------------------
 1/1E152A38

     status
-----------------
 REPL_TEST
 WHILE_PAUSED
 SYNC_WAIT
 BEFORE_FAILOVER
```

### 11-2. primary 장애 흉내

```bash
docker stop -t 60 $PRIMARY
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT status, sender_host FROM pg_stat_wal_receiver;"
```

```
 pg_is_in_recovery
-------------------
 t

 status | sender_host
--------+-------------
(0 rows)
```

- standby는 primary가 죽어도 **스스로 승격하지 않습니다.** 판단은 사람이나 외부 도구가 합니다. ([부록 A-7](#a-7-외부-ha-도구))
- WAL 수신 프로세스는 연결이 없어서 0행이고, `wal_retrieve_retry_interval`(기본 5초)마다 재접속을 시도합니다.

> **`docker stop`과 `docker kill`:** `docker stop`은 fast shutdown이라 남은 WAL을 standby에 다 보내고 종료합니다. `docker kill`은 전원이 나간 것과 같아서 최근 커밋이 사라지거나 재합류 때 `pg_rewind`가 필요할 수 있습니다. 원래 컨테이너를 되돌려야 하므로 `docker stop`을 썼습니다.

### 11-3. standby 승격

```bash
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_promote();"
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT pg_walfile_name(pg_current_wal_lsn());"
docker exec pg-standby cat /var/lib/postgresql/data/pg_wal/00000002.history
```

```
 pg_promote
------------
 t

 pg_is_in_recovery
-------------------
 f

     pg_walfile_name
--------------------------
 00000002000000010000001F

1	1/1F0000A0	no recovery target specified
```

- `pg_promote()`는 기본적으로 승격이 끝날 때까지(최대 60초) 기다립니다.
- 타임라인이 **1 → 2**로 바뀌었습니다.
- history 파일: 부모 타임라인 `1`, 분기점 `1/1F0000A0`, 이유 `no recovery target specified`. 옛 primary의 shutdown 체크포인트가 `1F` 세그먼트 앞부분에 있었고, standby가 그것까지 받은 뒤 갈라졌습니다. 그래서 새 WAL 파일도 같은 세그먼트 번호 `1F`를 이어 씁니다.
- `standby.signal`은 승격할 때 자동으로 지워집니다.

### 11-4. 새 primary에 쓰기와 클라이언트 전환

```bash
docker exec -it pg-standby psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'AFTER_FAILOVER', 0, now());" -c "SELECT status FROM orders WHERE customer_id = -1 ORDER BY order_id;"
```

```
INSERT 0 1
     status
-----------------
 REPL_TEST
 WHILE_PAUSED
 SYNC_WAIT
 BEFORE_FAILOVER
 AFTER_FAILOVER
```

10번의 접속 문자열을 그대로 다시 실행합니다.

```
 inet_server_addr | pg_is_in_recovery
------------------+-------------------
 172.19.0.3       | f
```

`pg-primary`는 접속에 실패해서 건너뛰고, 쓰기 가능한 `pg-standby`에 붙었습니다. 애플리케이션 설정을 바꾸지 않고 새 primary로 갔습니다.

> 승격된 서버의 시퀀스는 WAL에 미리 기록된 값(32개 단위) 다음부터 쓰므로 `order_id`가 건너뛸 수 있습니다. 중복은 생기지 않습니다.

### 11-5. 새 primary에 복제 허용 규칙

`pg-standby`의 `pg_hba.conf`는 이미지 기본값이라 복제 규칙이 없습니다.

```bash
docker exec pg-standby sh -c 'echo "host replication replicator 0.0.0.0/0 scram-sha-256" >> /etc/postgresql/pg_hba.conf && tail -2 /etc/postgresql/pg_hba.conf'
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_reload_conf();"
```

```
host  all  all  ::0/0     scram-sha-256
host replication replicator 0.0.0.0/0 scram-sha-256
 pg_reload_conf
----------------
 t
```

### 11-6. 옛 primary를 standby로 재합류

`standby.signal`과 `primary_conninfo`는 **서버가 시작하기 전에** 있어야 합니다. 그냥 `docker start` 하면 primary로 떠서 타임라인 1에서 쓰기를 받아 역사가 갈라집니다. 꺼진 컨테이너에는 `docker exec`를 쓸 수 없으므로, 같은 볼륨을 붙인 일회용 컨테이너(`--rm`)로 파일만 고칩니다. 그 안에서 PostgreSQL은 실행되지 않습니다.

```bash
docker run --rm --user postgres --volumes-from $PRIMARY --entrypoint bash $IMAGE -c "
  cd /var/lib/postgresql/data &&
  touch standby.signal &&
  echo \"primary_conninfo = 'host=pg-standby port=5432 user=replicator password=replpass application_name=node1'\" >> postgresql.auto.conf &&
  echo \"primary_slot_name = ''\" >> postgresql.auto.conf &&
  ls -l standby.signal && tail -3 postgresql.auto.conf"
```

```
-rw-r--r--    1 postgres postgres         0 Dec 14 05:11 standby.signal
wal_log_hints = 'on'
primary_conninfo = 'host=pg-standby port=5432 user=replicator password=replpass application_name=node1'
primary_slot_name = ''
```

- `postgresql.auto.conf`는 같은 설정이 여러 번 있으면 마지막 줄이 이깁니다.
- 새 primary에 이 서버용 슬롯은 만들지 않았으므로 `primary_slot_name`은 빈 값입니다.

```bash
docker start $PRIMARY
for i in $(seq 1 30); do
  docker exec $PRIMARY pg_isready -q 2>/dev/null && { echo ready; break; }
  [ "$(docker inspect -f '{{.State.Running}}' $PRIMARY)" = "false" ] && { echo "container exited"; break; }
  sleep 1
done
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT status, sender_host, received_tli FROM pg_stat_wal_receiver;"
```

```
supabase-db
ready

 pg_is_in_recovery
-------------------
 t

  status   | sender_host | received_tli
-----------+-------------+--------------
 streaming | pg-standby  |            2
```

`pg_rewind` 없이 붙었습니다. `docker stop`으로 정상 종료해서 옛 primary의 마지막 WAL 위치가 분기점 `1/1F0000A0`과 같았고, 분기점 뒤에 타임라인 1의 WAL이 더 없었기 때문입니다.

> **트러블슈팅: 옛 primary가 붙지 않을 때**
> `requested timeline 2 is not a child of this server's history` 같은 메시지가 나오면 옛 primary에 새 primary가 모르는 WAL이 있는 것입니다 (`docker kill` 등). `pg_rewind`로 되감습니다. `wal_log_hints` 또는 `data_checksums`가 분기 전에 `on`이어야 합니다.
>
> ```bash
> docker stop -t 60 $PRIMARY
> docker run --rm --user postgres --network pglab --volumes-from $PRIMARY --entrypoint bash $IMAGE -c "
>   pg_rewind --target-pgdata=/var/lib/postgresql/data \
>     --source-server='host=pg-standby port=5432 user=supabase_admin dbname=postgres password=<supabase_admin_password>' \
>     --progress"
> ```
>
> `pg_rewind`는 새 primary의 설정 파일까지 복사해 오므로 위의 `standby.signal`/`primary_conninfo` 명령을 다시 실행한 뒤 시작합니다. `pg_rewind`도 안 되면 4번처럼 다시 베이스 백업을 받습니다.

### 11-7. 바뀐 구성 확인

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "SELECT status FROM orders WHERE customer_id = -1 ORDER BY order_id;"
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT application_name, client_addr, state, sync_state FROM pg_stat_replication;"
```

```
     status
-----------------
 REPL_TEST
 WHILE_PAUSED
 SYNC_WAIT
 BEFORE_FAILOVER
 AFTER_FAILOVER

 application_name | client_addr |   state   | sync_state
------------------+-------------+-----------+------------
 node1            | 172.19.0.2  | streaming | async
```

| 컨테이너 | 실습 전 | 페일오버 후 |
|---|---|---|
| `supabase-db` | primary (TL 1) | standby (TL 2를 따라감) |
| `pg-standby` | standby | primary (TL 2) |

---

## 12. 스위치백: 원래 컨테이너를 다시 primary로

계획된 역할 교대는 **현재 primary를 정상 종료 → standby 승격** 순서로 하면 손실이 없습니다. 둘 다 primary로 떠 있으면 스플릿 브레인이 됩니다.

### 12-1. 현재 primary 종료, 원래 컨테이너 승격

```bash
docker stop -t 60 pg-standby
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT pg_promote();"
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT pg_walfile_name(pg_current_wal_lsn());"
```

```
 pg_promote
------------
 t

 pg_is_in_recovery
-------------------
 f

     pg_walfile_name
--------------------------
 000000030000000100000020
```

타임라인 3이 되었습니다.

### 12-2. 원래 컨테이너 정리

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres \
  -c "ALTER SYSTEM RESET primary_conninfo;" \
  -c "ALTER SYSTEM RESET primary_slot_name;" \
  -c "SELECT pg_reload_conf();" \
  -c "SELECT pg_drop_replication_slot('standby1');" \
  -c "SELECT pg_create_physical_replication_slot('standby1', true);"
```

```
ALTER SYSTEM
ALTER SYSTEM
 pg_reload_conf
----------------
 t

 pg_drop_replication_slot
--------------------------


 pg_create_physical_replication_slot
-------------------------------------
 (standby1,1/200000D8)
```

- `ALTER SYSTEM RESET`은 11-6에서 `echo`로 덧붙인 줄까지 해당 설정을 모두 지웁니다.
- 페일오버 전의 오래된 슬롯을 지우고 `immediately_reserve = true`로 다시 만들었습니다. 2번의 `(standby1,)`와 달리 바로 `restart_lsn`이 정해져서, standby가 다시 붙기 전에 생긴 WAL도 보존됩니다.

```bash
docker exec -it $PRIMARY psql -U postgres -d lab -c "INSERT INTO orders (customer_id, status, amount, created_at) VALUES (-1, 'AFTER_SWITCHBACK', 0, now());"
```

```
INSERT 0 1
```

### 12-3. pg-standby를 다시 standby로

```bash
docker run --rm --user postgres -v pg-standby-data:/var/lib/postgresql/data --entrypoint bash $IMAGE -c "
  touch /var/lib/postgresql/data/standby.signal &&
  ls -l /var/lib/postgresql/data/standby.signal &&
  grep -E 'primary_(conninfo|slot_name)|hot_standby_feedback' /var/lib/postgresql/data/postgresql.auto.conf"
```

```
-rw-r--r--    1 postgres postgres         0 Dec 14 05:26 /var/lib/postgresql/data/standby.signal
primary_slot_name = 'standby1'
primary_conninfo = 'host=pg-primary port=5432 user=replicator password=replpass application_name=standby1'
hot_standby_feedback = 'on'
```

4-5에서 넣은 `primary_conninfo`, `-R`이 넣은 `primary_slot_name`, 8-2의 `hot_standby_feedback`이 남아 있습니다. primary로 쓰이는 동안 무시되던 설정이 standby로 시작하면 다시 쓰입니다.

```bash
docker start pg-standby
# (pg_isready 루프 → ready)
docker exec -it pg-standby psql -U supabase_admin -d postgres -c "SELECT pg_is_in_recovery();" -c "SELECT status, sender_host, slot_name, received_tli FROM pg_stat_wal_receiver;"
```

```
 pg_is_in_recovery
-------------------
 t

  status   | sender_host | slot_name | received_tli
-----------+-------------+-----------+--------------
 streaming | pg-primary  | standby1  |            3
```

### 12-4. 최종 확인

```bash
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c "SELECT application_name, state, sync_state FROM pg_stat_replication;" -c "SELECT slot_name, active FROM pg_replication_slots;"
docker exec -it pg-standby psql -U postgres -d lab -c "SELECT status FROM orders WHERE customer_id = -1 ORDER BY order_id;"
```

```
 application_name |   state   | sync_state
------------------+-----------+------------
 standby1         | streaming | async

 slot_name | active
-----------+--------
 standby1  | t

      status
------------------
 REPL_TEST
 WHILE_PAUSED
 SYNC_WAIT
 BEFORE_FAILOVER
 AFTER_FAILOVER
 AFTER_SWITCHBACK
```

| 단계 | 타임라인 | primary | 이때 넣은 행 |
|---|---|---|---|
| 시작 ~ 페일오버 전 | 1 | `supabase-db` | `REPL_TEST` ~ `BEFORE_FAILOVER` |
| 페일오버 후 | 2 | `pg-standby` | `AFTER_FAILOVER` |
| 스위치백 후 | 3 | `supabase-db` | `AFTER_SWITCHBACK` |

페일오버와 스위치백을 거치는 동안 데이터 손실이 없었고, 실습 시작 때와 같은 구성(primary `supabase-db`, standby `pg-standby`)으로 돌아왔습니다.

---

## 13. 정리 (실행하지 않음)

실습 환경은 복제 구성으로 남겨 두었습니다. 정리할 때는 아래 순서로 합니다. **standby가 붙어 있으면 슬롯이 `active`라서 지울 수 없으므로** 컨테이너부터 지웁니다.

```bash
# 1. 컨테이너, 볼륨, 네트워크
docker rm -f pg-standby
docker volume rm pg-standby-data
docker network disconnect pglab $PRIMARY
docker network rm pglab
rm -rf ./standby-custom
```

```sql
-- 2. supabase_admin: 슬롯과 롤 (standby를 없앴으면 슬롯은 반드시 삭제)
SELECT pg_drop_replication_slot('standby1');
DROP ROLE replicator;

-- 3. postgres, lab: 실습 데이터
DELETE FROM orders WHERE customer_id = -1;

-- 4. supabase_admin: 실습 중 바꾼 설정 (필요하면)
ALTER SYSTEM RESET hot_standby;
ALTER SYSTEM RESET wal_log_hints;      -- 둘 다 재시작 필요
```

```bash
# 5. pg_hba.conf 복제 규칙 제거 (선택)
docker exec $PRIMARY sed -i '/^host replication replicator 0.0.0.0\/0 scram-sha-256$/d' /etc/postgresql/pg_hba.conf
docker exec -it $PRIMARY psql -U supabase_admin -d postgres -c 'SELECT pg_reload_conf();'
```

---

## 핵심 요약

| 배운 것 | 한 줄 정리 |
|---|---|
| standby 만들기 | `pg_basebackup -X stream -S <slot> -R` 한 번으로 백업, 슬롯 연결, `standby.signal`까지 준비 |
| Supabase 특이사항 | `hot_standby = off`(wal-g.conf), `pgsodium` 키 파일 소유자(100:101), `pg_hba.conf`가 데이터 디렉터리 밖 |
| 복제 연결 권한 | `REPLICATION` 롤 + `pg_hba.conf`의 `replication` 줄 (`all`은 매칭 안 됨) |
| 상태 확인 | primary는 `pg_stat_replication`, standby는 `pg_stat_wal_receiver`, `pg_is_in_recovery()` |
| 지연 | 양은 `pg_wal_lsn_diff(현재, replay_lsn)`, 시간은 `replay_lag`. 받은 것(flush)과 적용한 것(replay)은 다름 |
| 복제 슬롯 | standby가 끊겨도 WAL 보존 (10초 부하에 136MB). 상한은 `max_slot_wal_keep_size` (이 환경 512MB) |
| Hot Standby 충돌 | VACUUM 재생 vs standby 스냅샷. 30초 후 취소 (`confl_snapshot`) |
| `hot_standby_feedback` | 충돌은 막지만 primary VACUUM이 슬롯 `xmin`에 막혀 블로트 발생 |
| 동기 복제 | standby 응답 전까지 커밋 완료를 돌려주지 않음. 대기 중엔 다른 세션에도 안 보임. 취소해도 로컬 커밋은 유지 |
| 페일오버 | `pg_promote()` → 타임라인 증가, `.history`에 분기점 기록 |
| 옛 primary 재합류 | 시작 전에 `standby.signal` + `primary_conninfo`. 정상 종료였으면 `pg_rewind` 불필요 |
| 클라이언트 전환 | `host=a,b target_session_attrs=read-write`. 접속할 때 하나를 고름 |
| 스위치오버 | 현재 primary 정상 종료 → 반대쪽 승격 → 정상 종료한 쪽 재합류 |

---

## 부록 A. 개념 정리

### A-1. 복제 슬롯

슬롯은 **primary가 소비자(standby)별로 들고 있는 책갈피**입니다. "이 standby는 WAL을 여기까지 받아 갔다"는 위치를 primary 쪽에 기록하고, 그 이후의 WAL은 지우지 않습니다. `pg_replslot/`에 파일로 저장되어 재시작해도 남습니다.

| 항목 | 의미 |
|---|---|
| `restart_lsn` | 다시 접속할 때 필요한 가장 오래된 WAL 위치. 이후 WAL은 삭제 안 됨 |
| `xmin` | `hot_standby_feedback = on`일 때 standby 스냅샷의 xmin. primary VACUUM이 이보다 새로운 dead tuple을 지우지 않음 |
| `active`, `active_pid` | 지금 이 슬롯을 쓰는 연결 |

- 체크포인트 때 primary는 모든 슬롯의 `restart_lsn` 중 가장 오래된 위치보다 앞의 WAL만 지웁니다.
- 슬롯이 없으면 standby가 오래 끊겼을 때 `requested WAL segment ... has already been removed`로 다시 만들어야 합니다. 대안인 `wal_keep_size`는 고정된 양만 남깁니다.
- 슬롯은 소비자가 돌아올 때까지 무조건 기다리므로, standby를 없앨 때 슬롯도 지워야 합니다.

| 종류 | 용도 |
|---|---|
| 물리(physical) | 이번 실습. WAL을 바이트 그대로 보내는 스트리밍 복제 |
| 논리(logical) | 테이블 단위 변경으로 풀어서 보냄. 논리 복제, CDC (Debezium, Supabase Realtime 등) |

### A-2. 스냅샷

> **스냅샷은 특정 순간에 "이미 커밋된 트랜잭션들의 집합"을 고정한 기준입니다. 이 집합에 든 트랜잭션의 변경만 보입니다.**

데이터를 복사해 두는 것이 아니라 트랜잭션 상태를 기록한 것이고, 보이는 데이터는 이 기준을 각 행 버전에 적용해서 그때그때 계산됩니다. 그래서 옛 행 버전이 디스크에 남아 있어야 합니다.

```sql
SELECT pg_current_snapshot();   -- 예: 1000:1005:1002,1003
SELECT pg_snapshot_xmin(pg_current_snapshot()),
       pg_snapshot_xmax(pg_current_snapshot()),
       array(SELECT pg_snapshot_xip(pg_current_snapshot()));
```

| 부분 | 예 | 의미 |
|---|---|---|
| `xmin` | 1000 | 진행 중인 트랜잭션 중 가장 작은 XID. 이보다 작은 XID는 모두 끝남 |
| `xmax` | 1005 | 지금까지 발급된 최대 XID + 1. 이후 XID는 스냅샷 이후 시작 → 안 보임 |
| 진행 중 목록 | 1002,1003 | 범위 안에서 아직 안 끝난 XID → 안 보임 |

스냅샷은 경계선 하나가 아니라 **경계선 + 예외 목록**입니다. 트랜잭션은 번호 순서대로 끝나지 않으므로, 1002가 나중에 커밋돼도 이 스냅샷에서는 계속 안 보입니다.

- C 소스: `src/include/utils/snapshot.h`의 `SnapshotData` (`xmin`, `xmax`, `xip[]`, `subxip[]`, `curcid`). 판단은 `heapam_visibility.c`의 `HeapTupleSatisfiesMVCC()`가 행 헤더의 `t_xmin`, `t_xmax`와 비교해서 합니다.
- `READ COMMITTED`는 문장마다, `REPEATABLE READ`/`SERIALIZABLE`은 트랜잭션의 첫 쿼리에서 스냅샷을 잡아 끝까지 유지합니다. 8번에서 `count(*)`는 스냅샷이 **만들어진 순간**이고, 같은 스냅샷을 쓰던 `pg_sleep`이 취소되었습니다.
- 충돌을 일으키는 것은 SQL 종류가 아니라 **스냅샷이 살아 있는 시간**입니다.
- XID는 쓰기를 할 때만 발급됩니다. 읽기만 하는 트랜잭션은 가상 트랜잭션 ID(`virtualxid`)만 가집니다. `pg_current_xact_id()`는 내 트랜잭션의 XID(64비트 `xid8`, epoch 포함)를 돌려주며, 없으면 이 호출로 발급합니다. 발급 없이 확인만 하려면 `pg_current_xact_id_if_assigned()`를 씁니다.

### A-3. Hot Standby

| 구분 | `hot_standby` | 접속 |
|---|---|---|
| Hot Standby | `on` | 읽기 쿼리 가능 |
| Warm Standby | `off` | 접속 불가 (`the database system is not accepting connections`) |

- Hot의 의미는 "켜져 있어 바로 쓸 수 있는"입니다. 인덱스 컬럼이 안 바뀐 UPDATE 최적화인 **HOT**(Heap-Only Tuple)와는 다른 말입니다.
- 일관된 상태에 도달한 뒤부터 읽기가 가능합니다.
- WAL을 남기는 작업은 모두 안 됩니다: DML, DDL, `CREATE TEMP TABLE`, `nextval()`, `SELECT ... FOR UPDATE/SHARE`, `VACUUM`, `ANALYZE`.
- 복구 충돌로 쿼리가 취소될 수 있고, `replay_lag`만큼 과거 데이터를 읽습니다. 그래서 늦어도 되고 재실행 가능한 읽기(리포트, 대시보드)에 씁니다.

### A-4. 재생 일시 정지

`pg_wal_replay_pause()`는 WAL 수신은 계속하고 적용만 멈춥니다. 데이터 손실 관점(`flush`)과 읽기 신선도 관점(`replay`)을 분리해서 볼 수 있습니다.

### A-5. 동기 복제와 synchronous_standby_names

> **동기 복제 = primary가 로컬 커밋을 끝낸 뒤, 지정한 standby가 그 WAL을 (기본: 디스크에) 저장했다고 응답할 때까지 클라이언트에 커밋 완료를 돌려주지 않는 것.**

1. primary가 커밋 레코드를 자기 WAL에 쓰고 flush합니다. 이 시점에 primary에서는 커밋이 확정됩니다.
2. standby 응답을 기다립니다. 이 동안 다른 세션에는 보이지 않습니다.
3. 응답이 오면 클라이언트에 완료를 돌려주고 다른 세션에도 보입니다.

| `synchronous_commit` | standby가 어디까지 했을 때 응답 | standby에서 바로 보이나 |
|---|---|---|
| `remote_write` | OS에 씀 | 아님 |
| `on` (기본) | 디스크에 flush | 아님 |
| `remote_apply` | 재생까지 | 보임 |

| `synchronous_standby_names` | 의미 |
|---|---|
| `''` (기본) | 비동기 |
| `'standby1'` | `FIRST 1 (standby1)`과 같음 |
| `'FIRST 1 (s1, s2)'` | 우선순위. 접속 중인 앞 순위 1대를 기다림 |
| `'ANY 2 (s1, s2, s3)'` | 쿼럼. 아무 2대가 응답하면 완료 |
| `'*'` | 아무 standby나 |

| `sync_state` | 의미 |
|---|---|
| `sync` | 지금 기다리는 standby |
| `potential` | `FIRST` 목록의 대기 후보 |
| `quorum` | `ANY` 방식 후보 |
| `async` | 기다리지 않음 |

### A-6. 다중 호스트 접속

libpq가 목록을 순서대로 시도해서 접속되고 조건을 만족하는 **첫 서버 하나**에 접속합니다. 동시에 여러 서버에 접속하지 않습니다.

| `target_session_attrs` | 접속 대상 |
|---|---|
| `any` (기본) | 처음 접속되는 서버 |
| `read-write` / `primary` | 쓰기 가능한 서버 |
| `standby` | standby만 |
| `prefer-standby` | standby 우선, 없으면 아무거나 |

- **접속할 때만 고릅니다.** 기존 연결이 새 primary로 옮겨 가지 않으므로 애플리케이션이 재접속해야 합니다.
- **승격은 해 주지 않습니다.** 승격이 끝난 뒤 새 primary를 찾아가는 역할만 합니다.
- `load_balance_hosts=random`과 `target_session_attrs=standby`를 함께 쓰면 읽기를 여러 standby에 나눌 수 있습니다.

### A-7. 외부 HA 도구

PostgreSQL 엔진에는 "누가 primary인지" 판단하는 로직이 없습니다. 역할은 `standby.signal` 파일 유무로만 정해지므로, 옛 primary를 그냥 시작하면 primary로 떠서 스플릿 브레인이 될 수 있습니다. 그래서 운영에서는 엔진 밖의 도구가 이 판단을 맡습니다.

- **Patroni**: 각 노드에서 PostgreSQL 옆에 따로 도는 Python 데몬입니다. 확장(extension)이 아닙니다. etcd/Consul/ZooKeeper/Kubernetes에 리더 잠금을 두고, 잠금을 가진 노드만 primary로 띄웁니다. PostgreSQL 시작, `standby.signal`/`primary_conninfo` 작성, 자동 페일오버, 재합류 때 `pg_rewind`까지 처리합니다. `patronictl switchover/failover/list` 명령을 제공합니다.
- **Kubernetes 오퍼레이터**: Zalando postgres-operator, Crunchy PGO는 Patroni 기반이고, CloudNativePG는 Patroni 없이 Kubernetes 자체의 리더 선출을 씁니다.
- **Supabase**: 기본 프로젝트는 primary 하나에 쓰는 구조이고 Patroni를 쓰지 않습니다. 2026년 10월 Vitess 팀이 만든 Multigres를 private alpha로 공개했습니다. 3개 노드에 자동 페일오버와 커넥션 풀링을 제공하며, HA를 합의(consensus) 문제로 다룹니다. self-hosted docker compose 환경에는 HA 기능이 없어 이번 실습처럼 수동으로 구성합니다.

---

## 부록 B. 운영에서는 별도의 확인용 테이블을 쓴다

이번 실습은 `orders`에 `customer_id = -1` 행을 넣어 복제를 확인했습니다. 운영에서는 다음 문제가 있습니다.

- 업무 데이터 오염: 집계, 리포트에 테스트 행이 섞임
- 부수 효과: 트리거, 외래 키, 감사 로그, CDC가 반응
- 시퀀스 번호 소비
- 모니터링 계정에 업무 테이블 쓰기 권한 필요

별도 스키마에 하트비트 테이블을 둡니다.

```sql
CREATE SCHEMA ops;

CREATE TABLE ops.repl_check (
    id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    label      text        NOT NULL,
    written_at timestamptz NOT NULL DEFAULT now(),
    written_on text        NOT NULL DEFAULT inet_server_addr()::text,
    timeline   int         NOT NULL DEFAULT (SELECT timeline_id FROM pg_control_checkpoint())
);

-- primary
INSERT INTO ops.repl_check (label) VALUES ('BEFORE_FAILOVER');

-- standby
SELECT label, written_on, timeline, now() - written_at AS age
FROM ops.repl_check ORDER BY id DESC LIMIT 5;
```

- 몇 초마다 쓰면 primary가 조용할 때도 "standby 데이터가 몇 초 전 것인지"를 항상 잴 수 있습니다. (`pg_last_xact_replay_timestamp()`는 쓰기가 없으면 멈춰 보임)
- `written_on`, `timeline`으로 페일오버 전후 어느 서버, 어느 타임라인에서 쓴 행인지 남습니다.
- Supabase는 `public` 스키마를 REST API로 노출하므로 `ops` 같은 별도 스키마에 둡니다.
- 물리 복제는 클러스터 전체를 복제하므로 어느 DB에 두어도 됩니다.

이것으로 여섯 개 시나리오를 모두 마칩니다.
