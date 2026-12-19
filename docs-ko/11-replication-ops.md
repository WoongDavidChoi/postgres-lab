# 11. 복제 운영

복제 지연, 슬롯, 쿼리 충돌, 동기 복제가 실제로 어떻게 동작하는지 봅니다.

## 한눈에 보기

| 실험 | 관찰한 것 |
|---|---|
| 초당 3,176건 UPDATE | 지연 1ms 미만 |
| standby 재생 일시 정지 | 새 행이 standby에 보이지 않음. 재개하면 바로 따라잡음 |
| standby를 멈춘 채 쓰기 | 슬롯이 WAL 115MB를 붙잡음 |
| standby의 긴 쿼리 + primary의 VACUUM | 30초 뒤 standby 세션이 끊김 |
| `hot_standby_feedback = on` | 충돌은 없지만 primary의 VACUUM이 10만 행을 못 지움 |
| 동기 복제 중 standby 정지 | 커밋이 끝나지 않고 기다림 |

## 11-1. 쓰기 부하 중 복제 지연 보기

**입력**

```bash
X sh -c 'cat > /tmp/upd.sql' <<'EOF'
\set id random(1, 2000000)
UPDATE orders SET amount = amount WHERE order_id = :id;
EOF
X pgbench -n -U postgres -d lab -f /tmp/upd.sql -c 4 -T 10 > /tmp/pglab_bench.log 2>&1 &
for i in 1 2 3; do
  sleep 3
  A -c "SELECT application_name, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS replay_gap, write_lag, flush_lag, replay_lag FROM pg_stat_replication"
done
wait
grep -E 'transactions actually|tps' /tmp/pglab_bench.log
```

**출력**

```text
 application_name | replay_gap |    write_lag    |    flush_lag    |   replay_lag    
------------------+------------+-----------------+-----------------+-----------------
 standby1         | 5016 bytes | 00:00:00.000235 | 00:00:00.000659 | 00:00:00.000659
(1 row)

 application_name | replay_gap |    write_lag    |    flush_lag    |   replay_lag    
------------------+------------+-----------------+-----------------+-----------------
 standby1         | 368 bytes  | 00:00:00.000348 | 00:00:00.000853 | 00:00:00.000853
(1 row)

 application_name | replay_gap |    write_lag    |    flush_lag    |   replay_lag    
------------------+------------+-----------------+-----------------+-----------------
 standby1         | 4544 bytes | 00:00:00.000074 | 00:00:00.000074 | 00:00:00.000074
(1 row)

number of transactions actually processed: 31845
tps = 3176.237336 (without initial connection time)
```

**설명**

| 열 | 뜻 |
|---|---|
| `replay_gap` | primary의 현재 WAL 위치와 standby가 재생한 위치의 차이 |
| `write_lag` | standby가 받아서 파일에 쓰기까지 걸린 시간 |
| `flush_lag` | 디스크에 확실히 쓰기까지 걸린 시간 |
| `replay_lag` | 재생해서 조회에 보이기까지 걸린 시간 |

초당 약 3,176건의 UPDATE 중에도 차이는 수 KB, 지연은 1ms 미만입니다. 같은 서버 안의 컨테이너끼리라 네트워크 지연이 거의 없습니다. 실제 환경에서는 네트워크와 standby 디스크 성능이 이 값을 좌우합니다.

## 11-2. standby 재생을 멈추면

**입력**

```bash
S -c "SELECT pg_wal_replay_pause()"
P -c "INSERT INTO repl_check (note) VALUES ('while paused')"
sleep 2
S -c "SELECT pg_get_wal_replay_pause_state()" -c "SELECT id, note FROM repl_check ORDER BY id"
A -c "SELECT pg_wal_lsn_diff(sent_lsn, replay_lsn) AS replay_bytes_behind FROM pg_stat_replication"
S -c "SELECT pg_wal_replay_resume()"
sleep 1
S -c "SELECT id, note FROM repl_check ORDER BY id"
```

**출력**

```text
 pg_wal_replay_pause 
---------------------
 
(1 row)

INSERT 0 1
 pg_get_wal_replay_pause_state 
-------------------------------
 paused
(1 row)

 id |   note    
----+-----------
  1 | first row
(1 row)

 replay_bytes_behind 
---------------------
            24233536
(1 row)

 pg_wal_replay_resume 
----------------------
 
(1 row)

 id |     note     
----+--------------
  1 | first row
  2 | while paused
(2 rows)
```

**설명**

- `pg_wal_replay_pause()`는 WAL을 계속 받되 **재생만** 멈춥니다. 그래서 `while paused` 행이 standby에 보이지 않습니다.
- `replay_bytes_behind`는 받았지만 재생하지 못한 WAL 양입니다. INSERT 하나보다 훨씬 큰 약 23MB인 것은, 같은 시간에 생긴 다른 WAL(예: 11-1의 UPDATE 뒤 실행된 autovacuum)도 함께 밀려 있었기 때문으로 보입니다.
- 재개하자 바로 따라잡았습니다. 재생을 멈추는 기능은 실수로 지운 데이터를 standby에서 꺼내거나, standby의 시점을 고정해 두고 조사할 때 씁니다.

## 11-3. standby가 멈추면 슬롯이 WAL을 붙잡는다

**입력**

```bash
docker stop pg-standby
P -c "UPDATE orders SET amount = amount WHERE order_id <= 300000"
A -c "SELECT slot_name, active, wal_status, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained, pg_size_pretty(safe_wal_size) AS safe_wal_size FROM pg_replication_slots"
docker start pg-standby
wait_ready pg-standby
sleep 3
A -c "SELECT slot_name, active, wal_status, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained, pg_size_pretty(safe_wal_size) AS safe_wal_size FROM pg_replication_slots"
```

**출력**

```text
pg-standby
UPDATE 300000
 slot_name | active | wal_status | retained | safe_wal_size 
-----------+--------+------------+----------+---------------
 standby1  | f      | reserved   | 115 MB   | 411 MB
(1 row)

pg-standby
pg-standby: ready
 slot_name | active | wal_status | retained | safe_wal_size 
-----------+--------+------------+----------+---------------
 standby1  | t      | reserved   | 0 bytes  | 519 MB
(1 row)
```

**설명**

| 시점 | 슬롯 | 붙잡은 WAL | 앞으로 더 쌓을 수 있는 양 |
|---|---|---|---|
| standby 정지 + 30만 행 UPDATE | inactive | 115MB | 411MB |
| standby 재시작 뒤 | active | 0 | 519MB |

- standby가 멈춰 있어도 슬롯이 WAL을 지우지 못하게 붙잡아서, standby가 돌아오자 빠진 부분을 받아 따라잡았습니다.
- 대신 standby가 오래 돌아오지 않으면 primary의 디스크에 WAL이 계속 쌓입니다. `max_slot_wal_keep_size`(512MB)를 넘으면 슬롯이 무효(`lost`)가 되어 primary는 보호되지만, standby는 처음부터 다시 만들어야 합니다.
- **쓰지 않는 슬롯은 반드시 지워야 합니다.** 7-5처럼 VACUUM을 막는 원인도 됩니다.

## 11-4. standby 쿼리가 취소되는 충돌

**입력**

```bash
S -c "SHOW max_standby_streaming_delay" -c "SHOW hot_standby_feedback"
bg D pg-standby <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM orders;
\! sleep 40
SELECT count(*) FROM orders;
COMMIT;
SQL
sleep 2
P -c "UPDATE orders SET amount = amount WHERE order_id <= 100000" -c "VACUUM orders"
wait
cat /tmp/pglab_D.log
S -c "SELECT datname, confl_snapshot FROM pg_stat_database_conflicts WHERE datname = 'lab'"
```

**출력**

```text
 max_standby_streaming_delay 
-----------------------------
 30s
(1 row)

 hot_standby_feedback 
----------------------
 off
(1 row)

UPDATE 100000
VACUUM
Timing is on.
BEGIN ISOLATION LEVEL REPEATABLE READ;
BEGIN
Time: 0.199 ms
SELECT count(*) FROM orders;
  count  
---------
 2000000
(1 row)

Time: 89.910 ms
SELECT count(*) FROM orders;
FATAL:  terminating connection due to conflict with recovery
DETAIL:  User query might have needed to see row versions that must be removed.
HINT:  In a moment you should be able to reconnect to the database and repeat your command.
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
connection to server was lost
 datname | confl_snapshot 
---------+----------------
 lab     |              1
(1 row)
```

**설명**

1. standby에서 D가 REPEATABLE READ 트랜잭션으로 `orders`를 읽고 쉽니다.
2. primary에서 10만 행을 UPDATE하고 VACUUM합니다. primary는 standby의 스냅샷을 모르므로 옛 버전을 지웁니다.
3. standby는 그 정리 기록을 재생하면 D가 볼 행이 사라지므로 `max_standby_streaming_delay`(30초)만큼 기다립니다.
4. 30초가 지나자 D의 세션을 끊고 재생을 계속했습니다.

- D는 트랜잭션을 연 채 쉬고 있었으므로 `FATAL ... conflict with recovery`로 연결이 끊겼습니다. 쿼리를 실행하던 중이었다면 그 쿼리만 `ERROR`로 취소됩니다.
- `pg_stat_database_conflicts.confl_snapshot = 1`로 이 충돌이 기록됐습니다.
- standby에서 긴 리포트 쿼리를 돌리면 이런 취소가 자주 생깁니다.

## 11-5. hot_standby_feedback으로 막기

**입력**

```bash
S -d postgres -c "ALTER SYSTEM SET hot_standby_feedback = on" -c "SELECT pg_reload_conf()"
bg D pg-standby <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FROM orders;
\! sleep 10
SELECT count(*) FROM orders;
COMMIT;
SQL
sleep 2
P -c "UPDATE orders SET amount = amount WHERE order_id <= 100000"
A -c "SELECT application_name, backend_xmin FROM pg_stat_replication"
P -c "VACUUM (VERBOSE) orders" 2>&1 | grep -E 'tuples:|removable cutoff' | head -2
wait
cat /tmp/pglab_D.log
```

**출력**

```text
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

UPDATE 100000
 application_name | backend_xmin 
------------------+--------------
 standby1         |             
(1 row)

tuples: 0 removed, 2051224 remain, 100000 are dead but not yet removable
removable cutoff: 591407, which was 2 XIDs old when operation ended
Timing is on.
BEGIN ISOLATION LEVEL REPEATABLE READ;
BEGIN
Time: 0.143 ms
SELECT count(*) FROM orders;
  count  
---------
 2000000
(1 row)

Time: 65.593 ms
SELECT count(*) FROM orders;
  count  
---------
 2000000
(1 row)

Time: 87.263 ms
COMMIT;
COMMIT
Time: 0.283 ms
```

**설명**

- `hot_standby_feedback = on`이면 standby가 자기 쿼리에 필요한 가장 오래된 XID를 primary에 알려 줍니다.
- primary의 VACUUM이 `100000 are dead but not yet removable`로 행을 남겼고, D는 두 번째 SELECT까지 성공했습니다.
- `pg_stat_replication.backend_xmin`이 비어 있는 것은 슬롯을 쓰고 있기 때문입니다. 슬롯을 쓰면 standby가 알려 준 xmin이 슬롯(`pg_replication_slots.xmin`)에 기록됩니다.
- 대가는 **primary의 블로트**입니다. standby의 긴 쿼리가 primary의 VACUUM을 막습니다(7-5와 같은 현상). 충돌을 막을지 블로트를 막을지는 standby의 용도에 따라 고릅니다.

## 11-6. 동기 복제 켜기

**입력**

```bash
A -c "ALTER SYSTEM SET synchronous_standby_names = 'standby1'" -c "SELECT pg_reload_conf()"
sleep 1
A -c "SELECT application_name, sync_state FROM pg_stat_replication"
P <<'SQL'
\timing on
INSERT INTO repl_check (note) VALUES ('sync commit');
SQL
```

**출력**

```text
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 application_name | sync_state 
------------------+------------
 standby1         | sync
(1 row)

Timing is on.
INSERT 0 1
Time: 8.400 ms
```

**설명**

- `synchronous_standby_names = 'standby1'`이면 커밋할 때 `standby1`이 WAL을 디스크에 썼다고 응답할 때까지 기다립니다. `sync_state`가 `sync`로 바뀌었습니다.
- INSERT가 8.4ms 걸렸습니다. 네트워크를 한 번 왕복하는 만큼 커밋이 느려집니다.
- 장점: primary가 갑자기 사라져도 커밋된 데이터는 standby에 있습니다.

## 11-7. 동기 standby가 멈추면 커밋이 기다린다

**입력**

```bash
docker stop pg-standby
bg C <<'SQL'
INSERT INTO repl_check (note) VALUES ('waiting for standby');
SQL
sleep 3
mon
P -c "SELECT id, note FROM repl_check ORDER BY id"
P -c "SELECT application_name, pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'C'"
wait
cat /tmp/pglab_C.log
P -c "SELECT id, note FROM repl_check ORDER BY id"
```

**출력**

```text
pg-standby
 pid | app | state  | wait_type | wait_event | blocked_by |                     query                     
-----+-----+--------+-----------+------------+------------+-----------------------------------------------
 408 | C   | active | IPC       | SyncRep    | {}         | INSERT INTO repl_check (note) VALUES ('waitin
(1 row)

 id |     note     
----+--------------
  1 | first row
  2 | while paused
  3 | sync commit
(3 rows)

 application_name | pg_cancel_backend 
------------------+-------------------
 C                | t
(1 row)

Timing is on.
INSERT INTO repl_check (note) VALUES ('waiting for standby');
WARNING:  canceling wait for synchronous replication due to user request
DETAIL:  The transaction has already committed locally, but might not have been replicated to the standby.
INSERT 0 1
Time: 3233.507 ms (00:03.234)
 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
(4 rows)
```

**설명**

- 동기 standby가 멈추자 C의 INSERT가 `IPC / SyncRep`에서 기다립니다. **standby가 하나뿐인 동기 복제에서는 standby 장애가 primary의 쓰기 장애가 됩니다.**
- 기다리는 동안 다른 세션에서 4번 행이 보이지 않습니다. 커밋 기록은 이미 WAL에 있지만, 복제 확인을 받기 전에는 다른 세션에 보이지 않습니다.
- C를 취소하자 `WARNING: ... already committed locally`가 나오고 INSERT가 성공으로 끝났습니다. 취소해도 **되돌려지지 않습니다.** 이 행은 standby에 없을 수 있는 상태로 primary에만 커밋되었습니다.
- 운영에서는 standby를 두 대 이상 두고 `ANY 1 (s1, s2)`처럼 설정하거나, 장애 때 비동기로 바꾸는 절차를 준비합니다.

## 11-8. 비동기로 되돌리기

**입력**

```bash
A -c "ALTER SYSTEM RESET synchronous_standby_names" -c "SELECT pg_reload_conf()"
docker start pg-standby
wait_ready pg-standby
sleep 2
A -c "SELECT application_name, state, sync_state FROM pg_stat_replication"
S -c "SELECT id, note FROM repl_check ORDER BY id"
```

**출력**

```text
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

pg-standby
pg-standby: ready
 application_name |   state   | sync_state 
------------------+-----------+------------
 standby1         | streaming | async
(1 row)

 id |        note         
----+---------------------
  1 | first row
  2 | while paused
  3 | sync commit
  4 | waiting for standby
(4 rows)
```

**설명**

`synchronous_standby_names`를 비우자 비동기로 돌아왔습니다. standby를 다시 시작하자 4번 행까지 따라잡았습니다.

---

[이전](10-replication.md) | [목차](README.md) | [다음](12-failover.md)
