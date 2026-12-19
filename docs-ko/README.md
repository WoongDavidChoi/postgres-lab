# PostgreSQL 실습

각 단계는 **입력**(명령어), **출력**(실제 결과), **설명**으로 되어 있습니다.

| # | 시나리오 | 목표 |
|---|---|---|
| 0 | [준비](00-setup.md) | Supabase의 PostgreSQL 컨테이너를 확인하고, 실습 DB와 200만 행 테이블을 만듭니다. |
| 1 | [pg_stat_statements](01-pg-stat-statements.md) | 부하를 준 뒤 가장 많은 시간을 쓰는 쿼리를 찾습니다. |
| 2 | [EXPLAIN 읽기](02-explain.md) | 실행 계획을 읽고, 비용과 예상 행 수가 어디서 나오는지 확인합니다. |
| 3 | [인덱스](03-indexes.md) | 인덱스를 만들어 전후를 비교하고, 플래너가 인덱스를 쓰지 않는 경우를 확인합니다. |
| 4 | [행 락과 데드락](04-row-locks.md) | 두 세션이 같은 행을 수정할 때 생기는 대기를 만들고, 원인을 찾아 해결합니다. |
| 5 | [DDL 락과 운영 설정](05-ddl-locks.md) | ALTER TABLE과 CREATE INDEX가 만드는 대기를 보고, 운영에서 쓰는 보호 설정을 확인합니다. |
| 6 | [MVCC](06-mvcc.md) | UPDATE와 DELETE가 행을 어떻게 남기는지 페이지 안을 직접 봅니다. |
| 7 | [VACUUM과 블로트](07-vacuum.md) | 죽은 튜플이 쌓이는 과정과 VACUUM, autovacuum, VACUUM FULL의 차이를 봅니다. |
| 8 | [논리 백업](08-logical-backup.md) | pg_dump와 pg_restore로 테이블을 백업하고 다른 DB에 복원합니다. |
| 9 | [PITR (시점 복구)](09-pitr.md) | WAL 아카이빙과 베이스 백업으로, 실수로 지운 데이터를 사고 직전 상태로 되살립니다. |
| 10 | [스트리밍 복제 구성](10-replication.md) | 같은 이미지로 standby 컨테이너를 만들고 primary의 변경을 실시간으로 받게 합니다. |
| 11 | [복제 운영](11-replication-ops.md) | 복제 지연, 슬롯, 쿼리 충돌, 동기 복제가 실제로 어떻게 동작하는지 봅니다. |
| 12 | [페일오버와 스위치백](12-failover.md) | primary가 멈췄을 때 standby를 승격하고, 옛 primary를 다시 붙인 뒤 원래 구성으로 되돌립니다. |

## 먼저 보는 핵심

1. **느린 쿼리는 `pg_stat_statements`의 총 실행 시간으로 찾습니다.** 호출 수가 약 1,270배 많은 쿼리보다 인덱스가 없는 쿼리 하나가 전체 시간의 대부분을 차지했습니다(1-5).
2. **인덱스가 항상 이기지는 않습니다.** 테이블의 60%를 읽는 조건에서는 플래너가 Seq Scan을 골랐고, 인덱스를 강제로 쓰게 해도 빨라지지 않았습니다(3-4, 3-5). 컬럼을 함수로 감싸면 인덱스를 아예 쓰지 못합니다(3-6).
3. **락 문제의 원인은 대부분 "열어 두고 잊은 트랜잭션"입니다.** 이런 트랜잭션은 다른 세션의 UPDATE를 막고(4-1), DDL 뒤에 SELECT까지 줄을 세우고(5-1), VACUUM이 죽은 행을 지우지 못하게 합니다(7-5).
4. **VACUUM은 공간을 재사용하게 할 뿐 파일을 줄이지 않습니다.** 파일을 줄이는 VACUUM FULL은 작업하는 동안 테이블 전체를 잠급니다(7-3, 7-8).
5. **PITR은 사고 직전 시각으로 되돌리되, 그 이후의 정상 변경도 함께 버립니다.** 그래서 복구 인스턴스를 따로 띄우고 필요한 행만 가져왔습니다(9-8, 9-9).
6. **standby는 스스로 승격하지 않습니다.** 승격과 옛 primary의 재합류는 사람이나 외부 도구가 해야 합니다(12-3 ~ 12-7).

## 용어

| 용어 | 뜻 |
|---|---|
| 플래너 (planner) | 비용을 계산해 가장 싼 실행 계획을 고르는 PostgreSQL의 옵티마이저 |
| 튜플 (tuple) | 테이블에 저장된 행 하나의 버전. UPDATE를 하면 새 튜플이 생김 |
| MVCC | 행을 덮어쓰지 않고 새 버전을 만들어, 읽기와 쓰기가 서로 막지 않게 하는 방식 |
| 죽은 튜플 (dead tuple) | 어떤 트랜잭션에도 더 이상 보이지 않는 옛 버전. VACUUM이 정리함 |
| 블로트 (bloat) | 죽은 튜플과 빈 공간 때문에 테이블과 인덱스가 실제 데이터보다 커진 상태 |
| HOT 업데이트 | 같은 페이지 안에 새 버전을 넣어 인덱스를 고치지 않는 UPDATE |
| visibility map | 페이지의 모든 행이 모두에게 보이는지 기록한 지도. Index Only Scan과 VACUUM이 사용 |
| WAL | 데이터 파일보다 먼저 기록하는 변경 로그. 복구와 복제의 기반 |
| LSN | WAL 안의 위치. `2/1B000028` 같은 형식 |
| 타임라인 (timeline) | 복구나 승격으로 WAL의 역사가 갈라질 때마다 1씩 늘어나는 번호 |
| PITR | 베이스 백업에 WAL을 재생해 원하는 시각까지 되돌리는 복구 |
| 복제 슬롯 (replication slot) | standby가 아직 받지 못한 WAL을 primary가 지우지 않게 붙잡아 두는 장치 |

## 시작하기 전에

- **환경:** Docker Compose로 띄운 self-hosted Supabase의 PostgreSQL 17.6(`supabase/postgres:17.6.1.136`), RHEL 9.8, 4 vCPU, 메모리 7.3GiB. 2026-12-19(UTC)에 실행했습니다.
- **실행 위치:** 서버의 Bash 세션 하나에서 `root`로 순서대로 실행합니다. 뒤 단계에서 앞 단계의 변수, 함수, 테이블을 사용합니다.
- **파일:** [resume.sh](../postgres_lab/resume.sh)와 [cleanup.sh](../postgres_lab/cleanup.sh)를 서버의 `/root/pg-handson/`에 복사해 둡니다. `resume.sh`는 이 실습에서 쓰는 단축 함수를 만듭니다.

| 함수 | 하는 일 |
|---|---|
| `A` | `supabase_admin`(슈퍼유저)으로 `lab` DB에 psql 접속 |
| `P` | `postgres`(Supabase에서는 슈퍼유저가 아님)로 `lab` DB에 psql 접속 |
| `S` | standby 컨테이너(`pg-standby`)에 `supabase_admin`으로 psql 접속 (10장부터) |
| `X` | `supabase-db` 컨테이너 안에서 명령 실행 |
| `bg 이름` | SQL을 백그라운드 세션으로 실행. 결과는 `/tmp/pglab_이름.log` |
| `mon` | 세션 A~D가 무엇을 기다리고 누구에게 막혔는지 조회 |
| `wait_ready` | PostgreSQL이 접속을 받을 때까지 대기 |

- **여러 세션 실험:** 락 실험은 터미널을 여러 개 여는 대신 `bg`로 세션을 띄우고 `sleep`으로 순서를 맞췄습니다. 백그라운드 세션의 `\! sleep 20`은 트랜잭션을 연 채 20초 동안 아무것도 하지 않는 상태(`idle in transaction`)를 만듭니다.
- **성능 수치:** 이 서버에서 잰 값입니다. 사양과 캐시 상태에 따라 달라집니다.
- **가린 값:** 복제용 비밀번호는 `<PASSWORD>`로 바꿨습니다.
- **Supabase 서비스:** 9-3, 10-2에서 DB를 재시작하고, 12장에서는 DB를 멈췄다가 standby로 다시 띄웁니다. 그동안 auth, rest 같은 Supabase 서비스가 잠시 DB에 접속하지 못합니다. 실습이 끝나면 원래 구성(primary는 `supabase-db`)으로 돌아옵니다.
- **실습 객체:** DB `lab`, 컨테이너 `pg-standby`, 볼륨 `pg-standby-data`, 네트워크 `pglab`, 롤 `replicator`. 마지막에는 primary와 standby가 복제 중인 상태로 남습니다.
- **새 터미널:** `source /root/pg-handson/resume.sh`를 실행합니다. `R5`(9-7)와 `mh`(12-1) 함수는 해당 단계에서 다시 정의해야 합니다.
- **정리:** `bash /root/pg-handson/cleanup.sh`는 위 실습 객체, WAL 아카이브, 백업을 지우고, 바꾼 설정을 되돌린 뒤 DB를 재시작합니다. `supabase-db`가 primary일 때만 실행하세요.
