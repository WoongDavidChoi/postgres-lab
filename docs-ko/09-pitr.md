# 9. PITR (시점 복구)

WAL 아카이빙과 베이스 백업으로, 실수로 지운 데이터를 사고 직전 상태로 되살립니다.

## 한눈에 보기

```text
베이스 백업 ─ 정상 작업 ─ T(목표 시각) ─ 사고: DELETE 995,943행 ─ 이후 작업
   04:37:41                 04:37:45.57        (약 3초 뒤)

복구 인스턴스(5433) = 베이스 백업 + T까지의 WAL 재생
   → 지워진 행만 골라 메인(5432)으로 가져옴
```

| 위치 | `orders` 행 수 | `pitr_log` |
|---|---|---|
| 메인, 사고 뒤 | 1,004,057 | 1, 2번 |
| 복구 인스턴스 | 2,000,000 | 1번만 |
| 메인, 되돌린 뒤 | 2,000,000 | 1, 2번 |

## 9-1. WAL과 아카이브 설정 확인

**입력**

```bash
A <<'SQL'
SELECT name, setting, context FROM pg_settings WHERE name IN ('wal_level','archive_mode','archive_command','wal_segment_size') ORDER BY 1;
SELECT pg_current_wal_lsn(), pg_walfile_name(pg_current_wal_lsn());
SQL
```

**출력**

```text
       name       |  setting   |  context   
------------------+------------+------------
 archive_command  | (disabled) | sighup
 archive_mode     | off        | postmaster
 wal_level        | logical    | postmaster
 wal_segment_size | 16777216   | internal
(4 rows)

 pg_current_wal_lsn |     pg_walfile_name      
--------------------+--------------------------
 3/D257AB38         | 0000000700000003000000D2
(1 row)
```

**설명**

- `wal_level = logical`이라 PITR에 필요한 `replica` 이상입니다.
- `archive_mode`가 `off`라서 다 쓴 WAL 파일을 따로 보관하지 않습니다. 이 상태에서는 베이스 백업 시점으로만 되돌릴 수 있습니다.
- WAL 파일 이름 `00000007` `00000003` `000000D2`는 타임라인 7, LSN의 `/` 앞 값 3, 16MB 세그먼트 번호 D2입니다. 타임라인이 7인 것은 이 서버가 이전 실습에서 승격과 복구를 여러 번 거쳤기 때문입니다.

## 9-2. WAL 아카이빙 켜기

**입력**

```bash
X sh -c 'mkdir -p /var/lib/postgresql/wal_archive && chown postgres:postgres /var/lib/postgresql/wal_archive && chmod 700 /var/lib/postgresql/wal_archive'
A -c "ALTER SYSTEM SET archive_mode = on" \
  -c "ALTER SYSTEM SET archive_command = 'test ! -f /var/lib/postgresql/wal_archive/%f && cp %p /var/lib/postgresql/wal_archive/%f'" \
  -c "SELECT pg_reload_conf()" -c "SELECT pg_stat_reset_shared('archiver')"
sleep 1
A -c "SELECT name, setting, pending_restart FROM pg_settings WHERE name IN ('archive_mode','archive_command')"
```

**출력**

```text
ALTER SYSTEM
ALTER SYSTEM
 pg_reload_conf 
----------------
 t
(1 row)

 pg_stat_reset_shared 
----------------------
 
(1 row)

      name       |  setting   | pending_restart 
-----------------+------------+-----------------
 archive_command | (disabled) | f
 archive_mode    | off        | t
(2 rows)
```

**설명**

- `archive_command`의 `%p`는 WAL 파일 경로, `%f`는 파일 이름입니다. `test ! -f`는 같은 이름의 파일이 이미 있으면 덮어쓰지 않고 실패하게 합니다.
- `archive_mode`는 `pending_restart = t`: reload로는 적용되지 않고 재시작해야 합니다.
- `archive_command`가 `(disabled)`로 보이는 것은 `archive_mode`가 아직 꺼져 있기 때문입니다.
- `pg_stat_reset_shared('archiver')`로 아카이브 통계를 비워서 이후 숫자를 읽기 쉽게 했습니다.

## 9-3. 재시작해서 적용하기

**입력**

```bash
docker restart supabase-db
wait_ready
A -c "SHOW archive_mode" -c "SELECT pg_switch_wal()"
sleep 3
A -c "SELECT archived_count, last_archived_wal, failed_count FROM pg_stat_archiver"
X ls /var/lib/postgresql/wal_archive
```

**출력**

```text
supabase-db
supabase-db: ready
 archive_mode 
--------------
 on
(1 row)

 pg_switch_wal 
---------------
 3/D257ABF8
(1 row)

 archived_count |    last_archived_wal     | failed_count 
----------------+--------------------------+--------------
              1 | 0000000700000003000000D2 |            0
(1 row)

0000000700000003000000D2
```

**설명**

- 재시작 후 `archive_mode = on`입니다. `pg_switch_wal()`로 현재 WAL 파일을 닫자 바로 아카이브에 복사됐습니다(`archived_count = 1`, `failed_count = 0`).
- 재시작하는 동안 Supabase의 다른 서비스는 잠시 DB에 접속하지 못합니다.

## 9-4. 베이스 백업 받기

**입력**

```bash
docker exec -u postgres supabase-db pg_basebackup -U supabase_admin -D /var/lib/postgresql/backup/base_01 -Fp -X stream -c fast -v 2>&1
X cat /var/lib/postgresql/backup/base_01/backup_label
docker exec -u postgres supabase-db pg_verifybackup /var/lib/postgresql/backup/base_01
X du -sh /var/lib/postgresql/backup/base_01
```

**출력**

```text
pg_basebackup: initiating base backup, waiting for checkpoint to complete
pg_basebackup: checkpoint completed
pg_basebackup: write-ahead log start point: 3/D4000028 on timeline 7
pg_basebackup: starting background WAL receiver
pg_basebackup: created temporary replication slot "pg_basebackup_107"
pg_basebackup: write-ahead log end point: 3/D4000120
pg_basebackup: waiting for background process to finish streaming ...
pg_basebackup: syncing data to disk ...
pg_basebackup: renaming backup_manifest.tmp to backup_manifest
pg_basebackup: base backup completed
START WAL LOCATION: 3/D4000028 (file 0000000700000003000000D4)
CHECKPOINT LOCATION: 3/D4000080
BACKUP METHOD: streamed
BACKUP FROM: primary
START TIME: 2026-12-19 04:37:41 UTC
LABEL: pg_basebackup base backup
START TIMELINE: 7
backup successfully verified
359.3M	/var/lib/postgresql/backup/base_01
```

**설명**

- `-X stream`은 백업하는 동안 생긴 WAL을 별도 연결로 함께 받고, `-c fast`는 시작할 때 체크포인트를 바로 실행합니다.
- `backup_label`의 `START WAL LOCATION`(3/D4000028)부터 WAL을 재생해야 이 백업을 쓸 수 있습니다. `START TIME` 이후로만 되돌릴 수 있습니다.
- `pg_verifybackup`이 `backup_manifest`의 체크섬으로 파일이 온전한지 확인했습니다.
- 359MB는 `lab`뿐 아니라 Supabase의 다른 DB까지 포함한 클러스터 전체 크기입니다.

## 9-5. 사고 내기

**입력**

```bash
P <<'SQL'
CREATE TABLE pitr_log (id serial PRIMARY KEY, note text, at timestamptz DEFAULT clock_timestamp());
INSERT INTO pitr_log (note) VALUES ('1. after the base backup');
SELECT count(*) AS before_count FROM orders;
SQL
sleep 2
T=$(P -Atc "SELECT clock_timestamp()")
echo "target time T = $T"
sleep 2
P <<'SQL'
\timing on
DELETE FROM orders WHERE created_at < '2026-06-01';
INSERT INTO pitr_log (note) VALUES ('2. after the accident');
SELECT count(*) AS after_count FROM orders;
SQL
A -c "SELECT pg_switch_wal()"
sleep 3
A -c "SELECT archived_count, last_archived_wal, failed_count FROM pg_stat_archiver"
```

**출력**

```text
CREATE TABLE
INSERT 0 1
 before_count 
--------------
      2000000
(1 row)

target time T = 2026-12-19 04:37:45.57398+00
Timing is on.
DELETE 995943
Time: 1083.790 ms (00:01.084)
INSERT 0 1
Time: 1.041 ms
 after_count 
-------------
     1004057
(1 row)

Time: 72.894 ms
 pg_switch_wal 
---------------
 3/E0D208B0
(1 row)

 archived_count |    last_archived_wal     | failed_count 
----------------+--------------------------+--------------
             16 | 0000000700000003000000E0 |            0
(1 row)
```

**설명**

- 목표 시각 T를 기록하고 2초 뒤 "사고"를 냈습니다. `created_at`이 6월 1일 이전인 995,943행이 지워졌습니다.
- 사고 뒤에도 정상 작업(`pitr_log` 2번 행)이 이어졌다고 가정했습니다.
- **`pg_switch_wal()`이 중요합니다.** 복구는 아카이브에 있는 WAL만 읽으므로, T 이후의 기록이 아직 닫히지 않은 WAL 파일에만 있으면 목표 시각까지 가지 못합니다. 운영에서는 `archive_timeout`으로 일정 시간마다 파일을 닫습니다.
- 위험한 작업 전이라면 슈퍼유저가 `SELECT pg_create_restore_point('before_delete')`로 이름 붙인 지점을 만들어 두고 `recovery_target_name`으로 복구할 수도 있습니다.

## 9-6. 복구용 디렉터리 준비

**입력**

```bash
R=/var/lib/postgresql/pitr_restore
X cp -a /var/lib/postgresql/backup/base_01 $R
X sh -c "cat > $R/postgresql.conf" <<'EOF'
port = 5433
listen_addresses = ''
unix_socket_directories = '/tmp'
EOF
X sh -c "echo 'local all all trust' > $R/pg_hba.conf"
X sh -c "cat >> $R/postgresql.auto.conf" <<EOF
# --- PITR restore settings ---
archive_mode = 'off'
restore_command = 'cp /var/lib/postgresql/wal_archive/%f %p'
recovery_target_time = '$T'
recovery_target_action = 'promote'
EOF
X sh -c "touch $R/recovery.signal && chown -R postgres:postgres $R && chmod 700 $R"
X cat $R/postgresql.auto.conf
```

**출력**

```text
# Do not edit this file manually!
# It will be overwritten by the ALTER SYSTEM command.
track_io_timing = 'on'
log_lock_waits = 'on'
archive_mode = 'on'
archive_command = 'test ! -f /var/lib/postgresql/wal_archive/%f && cp %p /var/lib/postgresql/wal_archive/%f'
# --- PITR restore settings ---
archive_mode = 'off'
restore_command = 'cp /var/lib/postgresql/wal_archive/%f %p'
recovery_target_time = '2026-12-19 04:37:45.57398+00'
recovery_target_action = 'promote'
```

**설명**

베이스 백업은 그대로 두고 복사본으로 복구합니다.

| 파일 | 내용 |
|---|---|
| `postgresql.conf` | 포트 5433, 소켓만 사용. 메인과 겹치지 않게 함 |
| `pg_hba.conf` | 로컬 접속만 허용 |
| `postgresql.auto.conf` 끝부분 | 아카이빙 끄기, WAL을 가져올 명령, 목표 시각, 도달하면 바로 승격 |
| `recovery.signal` | 이 파일이 있으면 복구 모드로 시작 |

`postgresql.auto.conf`에는 메인에서 복사된 `archive_mode = 'on'`이 위에 있지만, **같은 설정은 아래쪽 줄이 이깁니다.** 그래서 복구 인스턴스는 메인의 아카이브에 아무것도 쓰지 않습니다.

메인을 멈추지 않으려고 같은 컨테이너 안에 두 번째 인스턴스를 띄웁니다. 컨테이너에서는 PostgreSQL이 주 프로세스라 메인을 멈추면 컨테이너도 멈추기 때문입니다.

## 9-7. 복구 인스턴스 시작

**입력**

```bash
docker exec -u postgres supabase-db pg_ctl -D $R -l /var/lib/postgresql/pitr_restore.log -w start
R5() { X psql -X -h /tmp -p 5433 -U supabase_admin -d lab -P pager=off "$@"; }
for i in $(seq 60); do [[ $(R5 -Atc "SELECT pg_is_in_recovery()" 2>/dev/null) == f ]] && break; sleep 1; done
X cat /var/lib/postgresql/pitr_restore.log
```

**출력**

```text
waiting for server to start...... done
server started
2026-12-19 04:37:53.610 GMT [250] LOG:  starting PostgreSQL 17.6 on x86_64-pc-linux-gnu, compiled by gcc (GCC) 15.2.0, 64-bit
2026-12-19 04:37:53.612 GMT [250] LOG:  listening on Unix socket "/tmp/.s.PGSQL.5433"
2026-12-19 04:37:53.619 GMT [253] LOG:  database system was interrupted; last known up at 2026-12-19 04:37:41 GMT
cp: can't stat '/var/lib/postgresql/wal_archive/00000008.history': No such file or directory
2026-12-19 04:37:55.582 GMT [253] LOG:  starting backup recovery with redo LSN 3/D4000028, checkpoint LSN 3/D4000080, on timeline ID 7
cp: can't stat '/var/lib/postgresql/wal_archive/00000007.history': No such file or directory
2026-12-19 04:37:55.615 GMT [253] LOG:  restored log file "0000000700000003000000D4" from archive
2026-12-19 04:37:55.636 GMT [253] LOG:  starting point-in-time recovery to 2026-12-19 04:37:45.57398+00
2026-12-19 04:37:55.640 GMT [253] LOG:  redo starts at 3/D4000028
2026-12-19 04:37:55.664 GMT [253] LOG:  restored log file "0000000700000003000000D5" from archive
2026-12-19 04:37:55.681 GMT [253] LOG:  completed backup recovery with redo LSN 3/D4000028 and end LSN 3/D4000120
2026-12-19 04:37:55.681 GMT [253] LOG:  consistent recovery state reached at 3/D4000120
2026-12-19 04:37:55.682 GMT [250] LOG:  database system is ready to accept read-only connections
2026-12-19 04:37:55.686 GMT [253] LOG:  recovery stopping before commit of transaction 559524, time 2026-12-19 04:37:45.917805+00
2026-12-19 04:37:55.686 GMT [253] LOG:  redo done at 3/D5029710 system usage: CPU: user: 0.00 s, system: 0.01 s, elapsed: 0.04 s
2026-12-19 04:37:55.686 GMT [253] LOG:  last completed transaction was at log time 2026-12-19 04:37:43.395169+00
cp: can't stat '/var/lib/postgresql/wal_archive/00000008.history': No such file or directory
2026-12-19 04:37:55.702 GMT [253] LOG:  selected new timeline ID: 8
cp: can't stat '/var/lib/postgresql/wal_archive/00000007.history': No such file or directory
2026-12-19 04:37:55.769 GMT [253] LOG:  archive recovery complete
2026-12-19 04:37:55.775 GMT [251] LOG:  checkpoint starting: end-of-recovery immediate wait
2026-12-19 04:37:55.808 GMT [251] LOG:  checkpoint complete: wrote 46 buffers (0.3%); 0 WAL file(s) added, 0 removed, 1 recycled; write=0.003 s, sync=0.024 s, total=0.038 s; sync files=41, longest=0.002 s, average=0.001 s; distance=16549 kB, estimate=16549 kB; lsn=3/D5029710, redo lsn=3/D5029710
2026-12-19 04:37:55.815 GMT [250] LOG:  database system is ready to accept connections
```

**설명**

| 로그 | 뜻 |
|---|---|
| `last known up at 04:37:41` | 베이스 백업 시작 시각 |
| `cp: can't stat '...history'` | 다른 타임라인이 있는지 찾아본 것. 정상 |
| `starting point-in-time recovery to 04:37:45.57398` | 목표 시각 T를 인식 |
| `consistent recovery state reached at 3/D4000120` | 백업 끝 지점까지 재생. 여기부터 데이터가 일관됨 |
| `recovery stopping before commit of transaction 559524, time 04:37:45.917805` | T 뒤에 처음 커밋된 트랜잭션 직전에서 멈춤 |
| `last completed transaction ... 04:37:43.395169` | T 전에 마지막으로 커밋된 트랜잭션 (`pitr_log` 1번 행 INSERT) |
| `selected new timeline ID: 8` | 승격하면서 새 타임라인 시작 |

- **복구는 커밋 시각만 비교합니다.** 그리고 멈춘 지점은 사고 DELETE가 아니라, T보다 0.34초 뒤에 커밋된 다른 트랜잭션이었습니다. DELETE는 그보다 약 3초 뒤였습니다. WAL은 클러스터 전체에 하나라서 Supabase의 백그라운드 작업 같은 다른 DB의 커밋도 섞여 있습니다.
- `ready to accept read-only connections`는 아직 복구 중이라는 뜻이라, 승격이 끝날 때까지 기다린 뒤 로그를 봤습니다.

## 9-8. 복구 결과 비교

**입력**

```bash
echo '--- restored instance (port 5433)'
R5 -c "SELECT count(*) FROM orders" -c "SELECT id, note FROM pitr_log" -c "SELECT timeline_id FROM pg_control_checkpoint()"
echo '--- main instance (port 5432)'
P -c "SELECT count(*) FROM orders" -c "SELECT id, note FROM pitr_log"
```

**출력**

```text
--- restored instance (port 5433)
  count  
---------
 2000000
(1 row)

 id |           note           
----+--------------------------
  1 | 1. after the base backup
(1 row)

 timeline_id 
-------------
           8
(1 row)

--- main instance (port 5432)
  count  
---------
 1004057
(1 row)

 id |           note           
----+--------------------------
  1 | 1. after the base backup
  2 | 2. after the accident
(2 rows)
```

**설명**

- 복구 인스턴스에는 200만 행이 그대로 있고, `pitr_log`에는 1번 행만 있습니다. **사고만이 아니라 T 이후의 모든 변경이 빠졌습니다.**
- 그래서 클러스터 전체를 이 시점으로 되돌리면 사고 뒤의 정상 작업(2번 행)도 잃습니다. 필요한 데이터만 메인으로 가져오는 이유입니다.
- 복구 인스턴스는 타임라인 8로 갈라져서, 메인(타임라인 7)과 다른 역사를 갖습니다.

## 9-9. 지워진 행만 메인으로 가져오기

**입력**

```bash
R5 -c "CREATE TABLE orders_recovered AS SELECT * FROM orders WHERE created_at < '2026-06-01'"
X sh -c "pg_dump -h /tmp -p 5433 -U supabase_admin -d lab -t orders_recovered | psql -X -q -U supabase_admin -d lab"
A <<'SQL'
BEGIN;
INSERT INTO orders OVERRIDING SYSTEM VALUE
SELECT r.* FROM orders_recovered r
WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = r.order_id);
SELECT count(*) FROM orders;
COMMIT;
DROP TABLE orders_recovered;
ANALYZE orders;
SQL
```

**출력**

```text
SELECT 995943
 set_config 
------------
 
(1 row)

BEGIN
INSERT 0 995943
  count  
---------
 2000000
(1 row)

COMMIT
DROP TABLE
ANALYZE
```

**설명**

1. 복구 인스턴스에서 지워진 범위의 행만 `orders_recovered`로 만들었습니다(995,943행).
2. `pg_dump | psql`로 메인에 옮겼습니다. 중간 파일 없이 `COPY`로 빠르게 들어갑니다.
3. 메인에서 기본 키로 **메인에 없는 행만** 넣었습니다. 사고 뒤 새로 들어온 행이 있어도 건드리지 않습니다.

- `order_id`가 `GENERATED ALWAYS AS IDENTITY`라서 값을 직접 넣으려면 `OVERRIDING SYSTEM VALUE`가 필요합니다.
- `BEGIN`으로 묶었기 때문에 개수가 틀렸다면 `ROLLBACK`할 수 있었습니다. 다시 넣은 995,943행이 지운 행 수와 같고, 전체가 200만으로 돌아왔습니다.
- 실제 사고에서는 사고 뒤 **수정된** 행도 있을 수 있으므로, 어떤 값을 살릴지는 업무 기준으로 판단해야 합니다.

## 9-10. 복구 인스턴스 정리

**입력**

```bash
docker exec -u postgres supabase-db pg_ctl -D $R stop
X rm -rf $R /var/lib/postgresql/pitr_restore.log
P -c "DROP TABLE pitr_log"
X du -sh /var/lib/postgresql/backup /var/lib/postgresql/wal_archive
```

**출력**

```text
waiting for server to shut down.... done
server stopped
DROP TABLE
398.2M	/var/lib/postgresql/backup
896.0M	/var/lib/postgresql/wal_archive
```

**설명**

- 복구 인스턴스를 멈추고 지웠습니다.
- 백업 398MB는 베이스 백업(359MB)과 8장의 덤프(39MB)입니다. WAL 아카이브는 지금까지 896MB가 쌓였습니다. 실제 운영에서는 오래된 베이스 백업과 그보다 오래된 WAL을 주기적으로 지워야 디스크가 차지 않습니다.
- WAL 아카이빙은 켜 둔 채 다음 장으로 갑니다. `cleanup.sh`가 마지막에 끕니다.

---

[이전](08-logical-backup.md) | [목차](README.md) | [다음](10-replication.md)
