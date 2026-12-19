# 12. 페일오버와 스위치백

primary가 멈췄을 때 standby를 승격하고, 옛 primary를 다시 붙인 뒤 원래 구성으로 되돌립니다.

## 한눈에 보기

```text
시작        supabase-db (primary, TL 7) ──▶ pg-standby (standby)
페일오버    supabase-db (정지)               pg-standby (primary, TL 8)    12-3, 12-4
재합류      supabase-db (standby) ◀───────── pg-standby (primary, TL 8)    12-6, 12-7
스위치백    supabase-db (primary, TL 9) ──▶ pg-standby (standby)           12-8, 12-9
```

| `repl_check` 행 | 넣은 곳 | 타임라인 |
|---|---|---|
| 1~5 | `supabase-db` | 7 |
| 34 `after failover` | `pg-standby` | 8 |
| 67 `after switchback` | `supabase-db` | 9 |

## 12-1. 쓰기 가능한 서버를 찾아가는 접속 문자열

**입력**

```bash
mh() { docker exec -e PGPASSWORD=$PW pg-standby psql -X "host=pg-primary,pg-standby port=5432 dbname=postgres user=replicator target_session_attrs=read-write connect_timeout=3" -Atc "SELECT inet_server_addr(), pg_is_in_recovery()"; }
mh
docker network inspect pglab -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{println}}{{end}}'
```

**출력**

```text
172.19.0.2|f
pg-standby 172.19.0.3/16
supabase-db 172.19.0.2/16
```

**설명**

`target_session_attrs=read-write`는 나열한 호스트를 차례로 시도해서 **쓰기 가능한 서버에만** 붙습니다. 지금은 첫 번째인 `pg-primary`(172.19.0.2)가 primary라 바로 붙었습니다. 애플리케이션 설정을 바꾸지 않고 페일오버를 따라가는 방법입니다(12-5).

## 12-2. 장애 전 기록

**입력**

```bash
P -c "INSERT INTO repl_check (note) VALUES ('before failover')" -c "SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn())"
sleep 1
S -c "SELECT pg_last_wal_replay_lsn()" -c "SELECT id, note FROM repl_check ORDER BY id"
```

**출력**

```text
INSERT 0 1
 pg_current_wal_lsn |     pg_walfile_name      
--------------------+--------------------------
 4/2813A9C0         | 000000070000000400000028
(1 row)

 pg_last_wal_replay_lsn 
------------------------
 4/2813A9C0
(1 row)

 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
  5 | before failover
(5 rows)
```

**설명**

primary의 현재 LSN과 standby가 재생한 LSN이 `4/2813A9C0`로 같습니다. standby가 모두 따라잡은 상태에서 장애를 냅니다.

## 12-3. primary 장애 흉내

**입력**

```bash
docker stop -t 60 supabase-db
S -d postgres -c "SELECT pg_is_in_recovery()" -c "SELECT status, sender_host FROM pg_stat_wal_receiver"
mh
```

**출력**

```text
supabase-db
 pg_is_in_recovery 
-------------------
 t
(1 row)

 status | sender_host 
--------+-------------
(0 rows)

psql: error: could not translate host name "pg-primary" to address: Name or service not known
connection to server at "pg-standby" (172.19.0.3), port 5432 failed: session is read-only
```

**설명**

- `docker stop`은 PostgreSQL을 정상 종료(fast shutdown)해서 남은 WAL을 standby에 다 보낸 뒤 멈춥니다. 전원이 나간 것과 같은 `docker kill`과 다릅니다.
- standby는 primary가 사라져도 **스스로 승격하지 않습니다.** 계속 복구 모드이고, WAL 수신 프로세스는 연결이 없어 0행입니다.
- 접속 문자열은 실패했습니다. `pg-primary`는 컨테이너가 멈춰서 이름을 찾을 수 없고, `pg-standby`는 아직 읽기 전용이기 때문입니다.
- 승격 여부는 사람이나 Patroni 같은 외부 도구가 판단합니다. primary가 정말 죽었는지 확인하지 않고 승격하면 primary가 두 개가 되는 스플릿 브레인이 생깁니다.

## 12-4. standby 승격

**입력**

```bash
S -d postgres -c "SELECT pg_promote()" -c "SELECT pg_is_in_recovery()" -c "SELECT pg_walfile_name(pg_current_wal_lsn())"
docker exec pg-standby sh -c 'cd /var/lib/postgresql/data/pg_wal && ls *.history && cat $(ls *.history | tail -1)'
```

**출력**

```text
 pg_promote 
------------
 t
(1 row)

 pg_is_in_recovery 
-------------------
 f
(1 row)

     pg_walfile_name      
--------------------------
 000000080000000400000029
(1 row)

00000007.history
00000008.history
1	1/1F0000A0	no recovery target specified

2	1/200000A0	no recovery target specified

3	2/340000A0	no recovery target specified

4	2/350000A0	no recovery target specified

5	3/290000A0	no recovery target specified

6	3/2A0000A0	no recovery target specified

7	4/290000A0	no recovery target specified
```

**설명**

- `pg_promote()`는 기본적으로 승격이 끝날 때까지(최대 60초) 기다립니다. 이제 `pg_is_in_recovery() = f`입니다.
- 새 WAL 파일 이름이 `00000008...`로 **타임라인이 7에서 8로** 바뀌었습니다.
- `00000008.history`에는 지금까지 갈라진 지점이 모두 들어 있습니다. 1~6번 줄은 이 서버가 이전 실습에서 거친 승격과 복구이고, 마지막 줄 `7 4/290000A0`이 이번 페일오버입니다. "타임라인 7은 `4/290000A0`에서 끝나고 8로 이어진다"는 뜻입니다.

## 12-5. 새 primary에 쓰기

**입력**

```bash
S -c "INSERT INTO repl_check (note) VALUES ('after failover')" -c "SELECT id, note FROM repl_check ORDER BY id"
mh
```

**출력**

```text
INSERT 0 1
 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
  5 | before failover
 34 | after failover
(6 rows)

172.19.0.3|f
```

**설명**

- 새 primary에서 쓰기가 됩니다.
- id가 5에서 34로 건너뛰었습니다. 시퀀스는 성능을 위해 32개씩 미리 WAL에 기록하므로, 승격한 서버는 기록된 값 다음부터 씁니다. 번호가 비지만 중복은 생기지 않습니다.
- 12-1의 접속 문자열을 그대로 실행하자 이번에는 `pg-standby`(172.19.0.3)에 붙었습니다.

## 12-6. 옛 primary를 standby로 준비

**입력**

```bash
docker exec pg-standby sh -c 'echo "host replication replicator 0.0.0.0/0 scram-sha-256" >> /etc/postgresql/pg_hba.conf'
S -d postgres -c "SELECT pg_reload_conf()" -c "SELECT pg_create_physical_replication_slot('node1', true)"
docker run --rm --user postgres --volumes-from supabase-db --entrypoint bash $IMAGE -c "
  cd /var/lib/postgresql/data && touch standby.signal &&
  echo \"primary_conninfo = 'host=pg-standby port=5432 user=replicator password=$PW application_name=node1'\" >> postgresql.auto.conf &&
  echo \"primary_slot_name = 'node1'\" >> postgresql.auto.conf &&
  ls -l standby.signal && tail -3 postgresql.auto.conf"
```

**출력**

```text
 pg_reload_conf 
----------------
 t
(1 row)

 pg_create_physical_replication_slot 
-------------------------------------
 (node1,4/290000D8)
(1 row)

-rw-r--r--    1 postgres postgres         0 Dec 19 04:39 standby.signal
wal_log_hints = 'on'
primary_conninfo = 'host=pg-standby port=5432 user=replicator password=<PASSWORD> application_name=node1'
primary_slot_name = 'node1'
```

**설명**

- 새 primary(`pg-standby`)의 `pg_hba.conf`는 이미지 기본값이라 복제 규칙을 추가했고, 옛 primary용 슬롯 `node1`을 만들었습니다.
- 옛 primary는 **시작하기 전에** `standby.signal`과 `primary_conninfo`가 있어야 합니다. 그냥 시작하면 primary로 떠서 타임라인 7에서 쓰기를 받고, 역사가 갈라집니다.
- 멈춘 컨테이너에는 `docker exec`를 쓸 수 없어서, 같은 볼륨을 붙인 일회용 컨테이너로 파일만 고쳤습니다. 그 안에서 PostgreSQL은 실행되지 않습니다.
- `postgresql.auto.conf`에 같은 설정이 여러 번 있으면 마지막 줄이 이깁니다.

## 12-7. 옛 primary를 standby로 시작

**입력**

```bash
docker start supabase-db
wait_ready
A -d postgres -c "SELECT pg_is_in_recovery()" -c "SELECT status, sender_host, received_tli FROM pg_stat_wal_receiver"
S -d postgres -c "SELECT application_name, client_addr, state FROM pg_stat_replication"
A -c "SELECT id, note FROM repl_check ORDER BY id"
```

**출력**

```text
supabase-db
supabase-db: ready
 pg_is_in_recovery 
-------------------
 t
(1 row)

  status   | sender_host | received_tli 
-----------+-------------+--------------
 streaming | pg-standby  |            8
(1 row)

 application_name | client_addr |   state   
------------------+-------------+-----------
 node1            | 172.19.0.2  | streaming
(1 row)

 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
  5 | before failover
 34 | after failover
(6 rows)
```

**설명**

- 옛 primary가 standby로 떠서 `pg-standby`의 타임라인 8을 따라갑니다(`received_tli = 8`). 새 primary에서는 `node1`으로 보입니다.
- `pg_rewind` 없이 붙은 것은 12-3에서 정상 종료해서, 옛 primary에 갈라진 지점 뒤의 WAL이 없었기 때문입니다. `docker kill`처럼 비정상 종료했다면 `pg_rewind`로 되감거나 베이스 백업부터 다시 받아야 할 수 있습니다. `wal_log_hints`(10-2)는 그때를 위한 준비입니다.
- 이 상태에서는 `supabase-db`가 읽기 전용이라 Supabase 서비스(auth, storage 등)가 쓰기를 할 수 없습니다. 실제로 Supabase를 이렇게 운영하려면 서비스들이 새 primary를 바라보게 해야 합니다.

## 12-8. 스위치백: 원래 컨테이너를 다시 primary로

**입력**

```bash
docker stop -t 60 pg-standby
A -d postgres -c "SELECT pg_promote()" -c "SELECT pg_is_in_recovery()" -c "SELECT pg_walfile_name(pg_current_wal_lsn())"
A -d postgres -c "ALTER SYSTEM RESET primary_conninfo" -c "ALTER SYSTEM RESET primary_slot_name" -c "SELECT pg_reload_conf()" \
  -c "SELECT pg_drop_replication_slot('standby1')" -c "SELECT pg_create_physical_replication_slot('standby1', true)"
P -c "INSERT INTO repl_check (note) VALUES ('after switchback')"
```

**출력**

```text
pg-standby
 pg_promote 
------------
 t
(1 row)

 pg_is_in_recovery 
-------------------
 f
(1 row)

     pg_walfile_name      
--------------------------
 00000009000000040000002A
(1 row)

ALTER SYSTEM
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 pg_drop_replication_slot 
--------------------------
 
(1 row)

 pg_create_physical_replication_slot 
-------------------------------------
 (standby1,4/2A0000D8)
(1 row)

INSERT 0 1
```

**설명**

- 계획된 역할 교대는 **현재 primary를 정상 종료한 뒤 standby를 승격**하면 데이터 손실이 없습니다.
- `supabase-db`가 다시 primary가 되면서 타임라인 9가 시작됐습니다.
- standby로 쓰던 접속 설정을 `ALTER SYSTEM RESET`으로 지웠습니다. 12-6에서 직접 덧붙인 줄까지 모두 지워집니다.
- 페일오버 전의 오래된 슬롯 `standby1`을 지우고 즉시 WAL을 붙잡도록 다시 만들었습니다.

## 12-9. pg-standby를 다시 standby로

**입력**

```bash
docker run --rm --user postgres -v pg-standby-data:/var/lib/postgresql/data --entrypoint bash $IMAGE -c "
  touch /var/lib/postgresql/data/standby.signal &&
  grep -E 'primary_(conninfo|slot_name)|hot_standby_feedback' /var/lib/postgresql/data/postgresql.auto.conf"
docker start pg-standby
wait_ready pg-standby
sleep 2
S -d postgres -c "SELECT pg_is_in_recovery()" -c "SELECT status, sender_host, slot_name, received_tli FROM pg_stat_wal_receiver"
S -d postgres -c "SELECT pg_drop_replication_slot('node1')" -c "SELECT slot_name FROM pg_replication_slots"
```

**출력**

```text
primary_slot_name = 'standby1'
primary_conninfo = 'host=pg-primary port=5432 user=replicator password=<PASSWORD> application_name=standby1'
hot_standby_feedback = 'on'
pg-standby
pg-standby: ready
 pg_is_in_recovery 
-------------------
 t
(1 row)

  status   | sender_host | slot_name | received_tli 
-----------+-------------+-----------+--------------
 streaming | pg-primary  | standby1  |            9
(1 row)

 pg_drop_replication_slot 
--------------------------
 
(1 row)

 slot_name 
-----------
(0 rows)
```

**설명**

- `pg-standby`의 `postgresql.auto.conf`에는 10장에서 넣은 standby 설정이 남아 있습니다. primary로 쓰이는 동안 무시되던 설정이, `standby.signal`을 만들고 시작하자 다시 쓰입니다.
- 타임라인 9를 따라 `standby1` 슬롯으로 스트리밍합니다.
- primary였던 동안 만든 `node1` 슬롯은 지웠습니다. 남겨 두면 standby에서도 WAL을 붙잡습니다.

## 12-10. 최종 확인

**입력**

```bash
A -c "SELECT application_name, state, sync_state FROM pg_stat_replication" -c "SELECT slot_name, active FROM pg_replication_slots"
S -c "SELECT id, note FROM repl_check ORDER BY id"
cd /root/supabase/docker && docker compose ps --format 'table {{.Service}}\t{{.Status}}'
```

**출력**

```text
 application_name |   state   | sync_state 
------------------+-----------+------------
 standby1         | streaming | async
(1 row)

 slot_name | active 
-----------+--------
 standby1  | t
(1 row)

 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
  5 | before failover
 34 | after failover
 67 | after switchback
(7 rows)

SERVICE     STATUS
realtime    Up 6 days (healthy)
auth        Up 6 days (healthy)
db          Up 9 seconds (healthy)
functions   Up 6 days (healthy)
api-gw      Up 6 days (healthy)
imgproxy    Up 6 days (healthy)
meta        Up 6 days (healthy)
supavisor   Up 6 days (healthy)
rest        Up 2 days (healthy)
storage     Up 6 days (healthy)
studio      Up 6 days (healthy)
```

**설명**

- 처음과 같은 구성(primary `supabase-db`, standby `pg-standby`)으로 돌아왔고, 페일오버와 스위치백 중에 넣은 행이 모두 있습니다.
- Supabase의 모든 서비스가 `healthy`입니다. `db`만 `Up 9 seconds`인 것은 12-7에서 다시 시작했기 때문입니다.
- 이 상태로 실습이 끝납니다. 정리하려면 `bash /root/pg-handson/cleanup.sh`를 실행합니다.

---

[이전](11-replication-ops.md) | [목차](README.md)
