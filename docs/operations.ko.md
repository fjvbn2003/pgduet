# pgduet 운영 가이드

[두 VM 순차 재부팅 결과](../test/results/operations.md#rolling-reboot) · [관찰 기록](../test/results/rolling-reboot.json) · [두 VM 앱 계정 시험](../test/results/application-writer.md#한국어)

[English](operations.md) · [빠른 시작](../README.ko.md#빠른-시작) · [보안](../SECURITY.md)

## 복제가 정상인지 확인하기

빠른 시작처럼 `PGDUET_A_DSN`과 `PGDUET_B_DSN`을 설정하거나 `check` 앞에 `--config /path/to/pgduet.conf`를 붙입니다. 신뢰할 수 있는 설정과 접근이 제한된 비밀번호 파일을 사용합니다.

```sh
bin/pgduet check --json --timeout 5
bin/pgduet check --prometheus --max-lag-bytes 16777216
```

[`pgduet serve`와 HAProxy](routing.ko.md#haproxy)로 운영자가 고른 A의 상태와
복제 상태를 함께 확인하세요. 복제가 멈춰도 DB 자체는 쓰기를 받을 수 있습니다.
예제는 한쪽 검사라도 실패하면 앱의 연결을 막고 재승인을 기다립니다.

`check`는 기존 상태만 읽습니다. 실제 테스트 쓰기가 허용될 때 `status`를 사용합니다. 데이터 자체는 `verify`로 별도 비교합니다. 부하가 클 수 있으므로 쓰기가 적은 시간에 실행합니다.

| 신호 | 해석 |
| --- | --- |
| 종료 코드 0 | 지정한 기준을 통과했습니다. |
| 종료 코드 1 | 오류 원인을 확인합니다. 형식이 유효한 장애 보고서도 수집해야 합니다. |
| 그 외 코드 또는 보고서 누락·형식 오류 | 수집 실패로 처리하고 설정, 권한, 런타임을 확인합니다. |
| JSON 스키마 1 | `tool`, `healthy`, `nodes`(`a`, `b`), `reasons`, 숫자형 `metrics`가 있습니다. 빠진 측정값은 알 수 없는 상태입니다. |
| Prometheus | `duet_healthy{tool="pgduet"}`은 1 또는 0입니다. `duet_node_up`은 응답 여부를, `duet_fault`는 현재 발생한 오류만 표시합니다. 도구별 측정값은 `duet_pgduet_`로 시작합니다. |

위 임계치는 예시입니다. `--timeout`은 개별 조회마다 1~999초로 지정하며 기본은 5초입니다. 전체 명령에는 별도 시간 제한을 둡니다. 조회 권한이 부족해도 응답 실패로 표시될 수 있습니다.

두 노드의 ID, 발행 목록과 구독 설정, 적용 워커, 테이블 준비 상태, 복제 슬롯과 WAL 보존 상태를 읽습니다. 양쪽 DSN에 A를 넣으면 ID 검사에서 실패합니다.

- `lag_bytes`는 두 송신 슬롯에서 현재 WAL 위치와 수신 확인 위치의 차이 중 큰 값입니다. 서버의 다른 작업도 WAL을 만들기 때문에 복제 진행을 가늠하는 용도로 사용합니다.
- `retained_wal_bytes`는 슬롯의 재시작 LSN을 기준으로 계산합니다. 디스크 여유 공간과 슬롯 무효화도 따로 감시합니다.
- 기본 바이트 상한은 없습니다. 평소 WAL 발생량과 장애 시 확보할 수 있는 디스크 크기를 기준으로 정합니다.

시간 제한은 클라이언트의 `PGCONNECT_TIMEOUT`과 조회문의 `statement_timeout`에 적용합니다. DSN에 적은 설정이 우선할 수 있습니다. 컨테이너에서 `psql`을 실행한다면 해당 환경 변수도 전달합니다. 구독 워커의 재접속은 커널을 기다릴 수 있습니다. PostgreSQL 16 Docker 단절 실험에서는 구독에 `connect_timeout=10`이 있어도 `LibPQWalReceiverConnect` 대기가 90초 넘게 이어졌습니다.

발행 대상과 발행할 작업 설정, 테이블별 트리거 네 개의 활성화 모드도 확인합니다. 트리거 함수 본문을 분석하지는 않습니다. 카탈로그 조회 권한이 부족하면 DB가 켜져 있어도 `*_unavailable`이 나올 수 있습니다.

### 점검 전용 계정

설치가 끝나면 양쪽 데이터베이스에서 메타데이터 테이블 두 개의 조회 권한을 부여합니다. 데이터베이스 관리자가 대상 DB에 접속할 수 있는 전용 로그인에 이 그룹 역할을 부여합니다. 예약 작업에는 설치 계정을 사용하지 마세요.

```sql
CREATE ROLE pgduet_probe NOLOGIN;
GRANT USAGE ON SCHEMA pgduet TO pgduet_probe;
GRANT SELECT ON pgduet.node, pgduet.managed TO pgduet_probe;
```

Docker 테스트에서 이 역할로 점검을 실행하고 업무용 테스트 테이블 조회와 하트비트 쓰기 권한이 없음을 확인합니다. 실제 환경에서는 상속된 권한과 카탈로그 접근 정책도 확인합니다. 마이그레이션과 `verify`, `status`는 별도 계정으로 실행합니다.

## 애플리케이션 쓰기 노드 한 곳만 허용

두 데이터베이스에 애플리케이션 전용 로그인 역할을 만드세요. 애플리케이션에
복제나 관리자 자격 증명을 주지 마세요. 위에서 설명한 모니터링 계정으로
아래 검사를 실행할 수 있습니다.

```sh
bin/pgduet check --app-role orders_app --writer a --json
bin/pgduet check --app-role orders_app --writer none --check-drain --json
bin/pgduet check --app-role orders_app --writer b --prometheus
```

각 명령은 계획된 전환의 **서로 다른 단계**에서 사용합니다. 검사 자체는
권한을 변경하거나 트래픽을 전환하거나 노드를 승격하지 않습니다. 로드 밸런서가 권한을
따라가게 하려면 [`pgduet serve --app-role`](routing.ko.md#쓰기-애플리케이션이-하나일-때)을 쓰세요.

1. 최초 권한과 복제 상태를 확인한 뒤 쓰기를 멈추고 진행 중인 트랜잭션과
   커넥션 풀을 비우세요. 다른 접근 경로도 격리하세요.
2. 조직의 권한 관리 절차로 A의 쓰기 권한을 회수하세요. 실제 앱 계정으로
   양쪽 모두 쓰기가 거부되는지 시험하고 그 연결도 닫으세요. `--writer none`은
   권한을 봅니다. [`--check-drain`을 붙여](drain.ko.md) 남은 연결과 준비된 거래까지
   확인하세요. 복제가 따라오면 `verify --wait 60 --fk`를 실행하고 앱이 성공을
   알린 주문과 두 사본을 대조하세요.
3. 운영자 검토를 거쳐 B에 최소 권한을 부여하세요. `--writer b`를 확인하고
   양쪽에서 실제 애플리케이션 계정으로 롤백할 쓰기를 시험한 후 B 경로만
   여세요. 마이그레이션이나 권한 변경 뒤에도 다시 점검하세요.

양쪽 모두 응답하고 노드 ID가 맞아야 합니다. 관리 테이블이 하나 이상이며
목록이 서로 같아야 합니다. 두 곳 모두 지정 계정의 로그인이 활성화돼야 합니다.
지정한 쓰기 노드에는 모든 관리 테이블의 스키마 사용 권한과 각 테이블에서
INSERT, UPDATE, DELETE 중 하나 이상의 실효 권한이 필요합니다. 다른 쪽에서는
PUBLIC, 개별 열, 상속, `SET ROLE`을 통해서라도 이 권한이 있으면 실패합니다.
`none`은 양쪽에 이 제한을 적용합니다. 양쪽 모두 슈퍼유저, 복제, 역할 또는
데이터베이스 생성, BYPASSRLS, 전체 데이터 쓰기, 테이블 소유권, 해당 스키마의
객체 생성, TRIGGER와 TRUNCATE 권한도 거부합니다.

JSON의 `reasons`와 Prometheus의 장애 레이블에는 `a_` 또는 `b_` 뒤에
`role_unavailable`, `grant_check`, `unsafe_role`, `writer_missing`,
`unexpected_writer` 중 하나가 붙습니다. 목록이 다르면 `managed_tables_mismatch`를
표시합니다. 역할 이름은 레이블로 내보내지 않습니다.

`--check-drain`은 `--writer none`과 함께 양쪽을 검사할 때만 쓸 수 있습니다.
해당 DB에 앱 로그인 세션이 남으면 `a_app_sessions`, 2단계 커밋을 기다리는
거래가 있으면 `a_prepared_transactions`, 조회를 마치지 못하면 `a_drain_check`가
나올 수 있습니다. B에서는 `b_`로 시작합니다. [예시와 한계](drain.ko.md)를 확인하세요.

이 검사는 각 노드의 카탈로그를 서로 다른 시점에 읽습니다. 네트워크 격리나
실제 쓰기의 성공을 보장하지 않습니다. SECURITY DEFINER 함수, 쓰기 가능한 뷰,
행 보안 정책, 시퀀스, 데이터베이스 접속 및 인증 규칙, 복제 사용자와 다른
데이터베이스, 관리 밖 테이블, 진행 중인 트랜잭션은 별도로 확인하세요. 논리
복제는 양방향으로 유지됩니다. 상대 노드를 확인할 수 없는 상태에서 이 검사로
다른 노드에 쓰기를 허용할 수 없습니다.

## 필수 테이블 검증

두 노드에서 애플리케이션 쓰기와 DDL을 멈추고 진행 중인 트랜잭션을 정리합니다.
필수 테이블 이름은 배포 명세처럼 두 DB와 독립적인 기록에서 가져옵니다.
양쪽 관리 목록에서 모두 빠진 이름은 목록끼리 비교해도 찾을 수 없습니다.

```sh
bin/pgduet check --app-role orders_app --writer none --check-drain --json
bin/pgduet wait --timeout 60
bin/pgduet verify --require-table public.orders --require-table public.customers --fk
```

첫 명령의 계정과 기대 권한은 환경에 맞게 바꿉니다. `--require-table`에는
`verify`가 출력하는 대소문자 그대로 단순한 `스키마.테이블`을 하나씩 지정합니다.
다른 관리 테이블도 모두 비교합니다. 종료 코드 0은 검사한 항목이 같다는 뜻입니다.
2는 한쪽에만 등록된 경우를 포함한 차이입니다. 1은 비교를 완료할 수 없는 경우로,
양쪽에 없는 필수 테이블, 잘못된 노드 ID, 빈 관리 목록, 조회 권한 부족 등이 해당합니다.

`wait`와 `verify --wait`는 하트비트를 **씁니다**. 두 노드의 ID를 먼저 확인하고
방향별로 이번에 보낸 노드 번호, 순번, 발신 시각이 모두 맞는 수신 기록을 기다립니다.
예전의 큰 순번만으로는 통과하지 않습니다. 재시도 시간 외에 접속과 쿼리 시간이
필요합니다. 특정 테이블이 발행에서 빠져도 하트비트는 도착할 수 있으므로
복제 설정과 실제 업무 기록도 확인하세요.

`verify`는 A, B 순서로 각 노드에서 읽기 전용 반복 읽기 스냅샷을 하나씩 사용합니다.
[`row_security`](https://www.postgresql.org/docs/16/ddl-rowsecurity.html)를
`off`로 두어 조회할 때 행이 가려지면 실패합니다. 추가 권한은 생기지 않습니다.
열 이름과 타입, 배열 차원, NULL 허용 여부, 식별·생성 열 속성, 정렬 규칙 이름,
기본 키 순서, 행 수와 집계 해시를 비교합니다. `--diff`와 `--fk`는 추가로 조회합니다.
두 스냅샷은 시점이 다르고 해시 충돌도 가능합니다. 전체 DDL, 제약 조건, 승인한
쓰기 내역은 별도로 대조하세요. [재현 시험](../test/results/verify-scope.md#한국어)

## 주기적으로 수집하기

이 저장소 옆에 [Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)을 받아 두고 같은 운영 계정에서 매분 아래 명령을 실행합니다. node_exporter에 미리 설정한 전용 디렉터리에 수집 계정의 쓰기 권한과 내보내기 프로세스의 읽기 권한이 필요합니다.

```sh
../duet-lab/duet-lab collect --pair west --directory /var/lib/node_exporter/textfile_collector \
  bin/pgduet --max-lag-bytes 16777216
```

[수집기 설정과 경보 규칙](https://github.com/fjvbn2003/duet-lab/tree/main/monitoring)은 점검 실패와 파일 누락, 갱신 지연을 다룹니다. 경보를 받으면 원인을 조사합니다. 이 신호만으로 역할 변경이나 복구를 자동 실행하지 마세요.

## 복구 순서

한 운영자가 두 데이터베이스의 변경 순서를 조율합니다. 작업 전 양쪽 담당자와 일정을 조율하고, 별도 백업과 두 노드의 역할, 마지막으로 확인한 애플리케이션 쓰기를 기록합니다.

1. `a_slot` 또는 `b_slot`이면 해당 송신 서버의 `pg_replication_slots`를 조회합니다. 디스크 여유 공간과 `wal_status`, `restart_lsn`, `confirmed_flush_lsn`을 확인합니다. 필요한 WAL이 없어졌다면 [노드 재구축 절차](../README.ko.md#노드-다시-만들기)를 따릅니다. 빈 슬롯을 새로 만들어도 놓친 트랜잭션은 돌아오지 않습니다.
2. `*_subscription`이면 구독 서버 로그와 `pg_stat_subscription`을 확인합니다. `*_publication` 또는 `*_triggers`이면 쓰기를 멈추고 두 노드의 테이블 목록, 발행 설정과 트리거 활성화 모드를 비교합니다. 설정을 원복해도 발행되지 않은 변경은 다시 전송되지 않습니다.
3. 회선이 안정되면 양쪽이 따라잡기를 기다리고 충돌 이력을 확인한 후 데이터를 비교합니다. 차이 목록은 테이블별로 각 방향에서 키를 최대 20개씩 보여 줍니다. 외래 키 검사에는 시간이 걸릴 수 있습니다.
4. 삭제 대상 건수는 별도로 조회합니다. 조사용 충돌 기록을 보관하고, 최장 단절 시간과 복구 소요 시간을 더한 뒤 여유를 둬서 보존 기간을 정합니다. 미리보기는 조회 시점의 건수입니다. 실제 정리 시 복제 진행을 다시 확인합니다.

```sh
bin/pgduet wait --timeout 60
bin/pgduet conflicts --since '1 day'
bin/pgduet verify --diff --fk
bin/pgduet purge --dry-run --tombstones '30 days' --conflicts '90 days'
```

두 노드의 구성을 한 번에 한 사람만 변경합니다. 기존 설치에 SQL 보존 기간 검사를
적용할 때는 두 노드를 백업하고 점검 시간에 `bin/pgduet upgrade`를 실행합니다.

<a id="after-ddl"></a>
### 열을 추가하다가 멈췄을 때

`orders`에 `paid_at`을 추가하다가 연결이 끊겼습니다. 같은 파일을 다시 실행하기
전에 양쪽에서 해당 테이블에 쓰는 작업을 멈추세요. 우선 어느 노드까지 SQL을
보냈는지 확인하세요.

| `pgduet ddl`이 남긴 문구 | 종료 코드 | 확인할 곳 |
| --- | --- | --- |
| `rolled back there`, `node B was not touched` | 1 | A가 이 트랜잭션을 취소했습니다. 실패한 SQL부터 확인합니다. |
| `A rollback could not be confirmed` 또는 `a part` | 3 | 어느 노드에서 멈췄는지 확인합니다. A에서 멈췄다면 B에는 SQL을 보내지 않았습니다. |
| `psql exited without confirming the end of the SQL` | 3 | 파일이 끝나기 전에 종료했거나 오류를 무시했을 수 있습니다. 양쪽 상태를 먼저 대조하세요. |
| `succeeded on node A but FAILED on node B` | 3 | A에는 적용됐습니다. B에 빠진 변경만 적용할지, A를 되돌릴지 결정합니다. |
| `the triggers of the managed tables are out of date` | 1 | 양쪽에 SQL이 적용됐습니다. 오류 원인을 고치고 `bin/pgduet upgrade`를 실행하세요. 같은 SQL을 반복하지 마세요. |

`PREPARE TRANSACTION`을 썼거나 결과가 불분명하면 아래 조회부터 양쪽에서
실행하세요. 미결 트랜잭션이 잠금을 잡고 있으면 테이블 조회도 기다릴 수 있습니다.

```sql
SELECT gid, prepared, owner, database
FROM pg_prepared_xacts
WHERE database = current_database();
```

행이 있으면 트랜잭션을 관리하는 쪽의 기록과 `gid`를 대조하세요. 이 목록에는 다른
작업도 나옵니다. 기록을 확인하기 전에 임의로 확정하거나 취소하지 마세요. 결과가
비어 있어도 이미 반영된 변경은 남아 있을 수 있습니다.

이제 A와 B의 애플리케이션 데이터베이스에서 `\d+ public.orders`를 실행합니다.
실제 테이블 이름으로 바꿔서 열 이름과 자료형, 기본값, 함께 바뀐 인덱스와
제약 조건을 대조하세요. 누락된 변경을 정리한 뒤 두 스키마를 다시 비교합니다.
`bin/pgduet wait`와 `bin/pgduet verify --diff --fk` 결과를 확인한 뒤 쓰기를 재개합니다.

[명령행 시험](../test/t11_cli.sh)에는 마지막 줄이
`PREPARE TRANSACTION`인 파일도 있습니다. 이 경우 `psql`이 성공으로 끝나도
A에 미결 트랜잭션이 남습니다. `pgduet`은 종료 코드 3으로 멈추고 B에 파일을
보내지 않습니다. 도구가 남은 트랜잭션을 자동으로 처리하지도 않습니다.

`ddl`에는 SQL만 전달하세요. `BEGIN`, `COMMIT`, `ROLLBACK`, `PREPARE TRANSACTION`은
빼고 `psql`의 `\set`이나 `\o`도 쓰지 마세요. 명령이 출력하는 단서를 숨기거나
오류 처리 방식을 바꿀 수 있습니다. 연결이 끊기거나 클라이언트가 실패한 경우,
또는 역슬래시가 들어간 SQL이 실패한 경우에는 취소 여부를 단정하지 않습니다.
문자열 안의 역슬래시도 여기에 해당합니다.

<a id="when-init-was-interrupted"></a>
### init이 중간에 멈춘 경우

`init`은 테이블을 차례로 복사합니다. 도중에 멈추거나 `--sync-timeout`이 지나면
받는 노드에는 복사가 끝난 테이블과 빈 테이블이 함께 남습니다. 이 상태에서 `init`을
다시 실행하면 양쪽에 행이 있다고 거부합니다. `--assume-synced`는 아무것도 복사하지
않으므로 여기에는 맞지 않습니다.

아래는 A에서 B로 복사하던 예입니다. B에는 애플리케이션을 연결하지 마세요.

1. 끝나지 않은 설정을 제거합니다.

   ```sh
   bin/pgduet teardown --yes --purge
   ```

2. B에 복사본 말고 다른 데이터가 없는지 확인합니다. 그런 다음 **B에서** 선택한
   테이블을 한 문장으로 모두 비웁니다. 외래 키가 가리키는 테이블은 하나만 비울 수
   없습니다.

   ```sql
   TRUNCATE orders, customers;
   ```

3. B에 테이블이 이미 있으므로 `--copy-schema` 없이 다시 시작합니다. 복사에 걸릴
   시간을 초 단위로 넉넉하게 줍니다.

   ```sh
   bin/pgduet init --tables orders,customers --sync-timeout 36000
   bin/pgduet verify --wait 60
   ```

### 구독이 다른 슬롯을 가리킬 때

`teardown --purge --dry-run`에서 `unexpected slot or publication`이 나오면
표시된 노드의 대상 데이터베이스에서 다음을 조회하세요. 접속 문자열에는 비밀번호가
들어 있을 수 있습니다. 이 쿼리는 접속 문자열을 읽지 않습니다.

```sql
SELECT subenabled, subslotname, subpublications
FROM pg_catalog.pg_subscription
WHERE subdbid = (SELECT oid FROM pg_catalog.pg_database
                 WHERE datname = pg_catalog.current_database())
  AND subname = 'pgduet_sub';
```

정상적으로 복제 중이라면 `t`, `pgduet_sub`, `{pgduet_pub,pgduet_pub_meta}`가
한 줄에 나옵니다. 발행 이름 두 개는 순서가 달라도 됩니다. 슬롯 이름이 예를 들어
`inventory_reader`라면 여기서 멈추세요. 구독을 지울 때 [상대 서버의 그 슬롯도
지워질 수 있습니다](https://www.postgresql.org/docs/16/sql-dropsubscription.html).

결과가 비었거나 슬롯 이름이 없다면 이미 해제 작업을 시작했는지 확인하세요.
구독이 사라졌어도 상대 서버에 슬롯이 남아 있을 수 있습니다. 변경 기록과 양쪽
[점검 결과](../sql/check-teardown.sql)를 대조한 뒤 어떤 작업이 이 슬롯을 쓰는지 확인합니다.

## 관리 테이블 삭제

받는 노드에서 이미 지운 테이블의 변경이 도착하면 적용 워커가 멈추고 스스로 회복하지 못합니다.
따라서 삭제하는 동안 그 테이블의 변경이 전송 중이면 안 됩니다.

1. 두 노드에서 해당 테이블에 대한 쓰기를 멈추고 진행 중인 트랜잭션이 끝나기를 기다립니다.
2. CLI로 테이블을 지웁니다. pgduet의 관리 목록에서도 함께 빠집니다.

   ```sh
   bin/pgduet wait --timeout 60
   bin/pgduet ddl "DROP TABLE old_events"
   bin/pgduet wait --timeout 60
   bin/pgduet check
   ```

양쪽에서 `psql`로 직접 지웠다면 `check`에 `*_subscription`, `*_publication`, `*_triggers`가
나타납니다. `bin/pgduet upgrade`를 실행하면 정리됩니다. 이전 버전의 `pgduet ddl`로 테이블을
지운 설치도 같은 상태이며 같은 방법으로 복구합니다. 그전에는 `verify`를 실행할 수 없으므로
양쪽이 따라잡았는지는 `bin/pgduet wait`로 확인합니다.

같은 이름으로 테이블을 다시 만들었다면 새 테이블은 복제되지 않으며, `check`는 이 테이블을
모르므로 정상으로 나옵니다. 그래서 `upgrade`는 관리하지 않는 테이블의 목록을 보여 줍니다.
복제할 테이블은 양쪽의 행을 똑같이 맞춘 뒤 `bin/pgduet add-table`로 추가하세요.

한 노드의 서버 로그에 `logical replication target relation "public.old_events" does not exist`가
반복되면 삭제 뒤에 변경이 도착한 것입니다. 그 노드에서 `psql`로 테이블을 다시 만드세요.
예전 열에 `pgduet_ts timestamptz, pgduet_node smallint, pgduet_born timestamptz`를 더해야 합니다.
그러면 워커가 남은 변경을 건너뜁니다. `bin/pgduet wait`를 실행한 뒤 그 테이블을 지우고
`bin/pgduet check`로 확인합니다.

## 기존 설치 업그레이드

pgduet의 SQL 함수와 테이블별 트리거를 갱신하는 절차입니다. PostgreSQL 자체의
메이저 버전 변경에는 [별도 절차](versions.md)가 필요합니다. 기존 설치에서
[대량 삽입](../test/results/insert-plan.md#한국어)과
[대량 삭제](../test/results/tombstone-plan.md#한국어) 중에 발생하는 반복 조회 문제를
해결하려면 새 SQL을 적용해 기존 트리거도 다시 만드세요. 기본 키가 `bytea`나 `interval`,
`timestamptz` 기반 도메인이거나 열거형, 확장 타입, 실수의 큰 배열을 저장하는 경우에도
업그레이드가 필요합니다([변경 내역](../CHANGELOG.md)). 이전 버전이 다른 표기로 남긴 이런 키의
삭제 표식은 업그레이드 뒤에 일치하지 않습니다. 아래 절차대로 쓰기를 멈추고 양쪽이 따라잡은
상태라면 그 표식이 필요한 이전 삭제가 전송 중에 남아 있지 않습니다.

1. 양쪽을 독립적으로 백업하고 복원을 확인합니다. DSN이 가리키는 서버, 데이터베이스,
   권한, 노드 번호를 확인합니다. 기존 CLI와 SQL 리비전을 기록하고 새 파일을 함께
   검토합니다. 운영자 한 명이 점검 시간에 진행합니다. 두 서버 모두 쓰기를
   차단하고 진행 중인 트랜잭션을 마무리합니다.
2. 실제 애플리케이션 계정명으로 바꾸고 관리 계정이 대상 객체를 소유하는지
   확인합니다. 미리보기는 PostgreSQL 버전, 노드 번호(A는 1, B는 2), 복구 모드,
   기본 읽기 전용 설정과 관리 테이블 수를 확인합니다. SQL 파일을 실행하거나
   트리거를 다시 생성하지 않습니다. 실제 적용에 필요한 모든 권한과 데이터,
   잠금 상태까지 보장하지 않습니다.

   설치된 CLI가 `--check-drain`을 지원하지 않으면 점검을 건너뛰지 마세요.
   [연결과 준비된 거래](drain.ko.md)를 양쪽에서 직접 확인한 뒤 진행하세요.

   ```sh
   bin/pgduet check --app-role orders_app --writer none --check-drain --json
   bin/pgduet verify --wait 60 --fk
   bin/pgduet upgrade --dry-run
   ```

3. 이상이 없고 운영자가 승인한 뒤에만 `bin/pgduet upgrade`를 실행합니다.
   같은 리비전에서 검토한 CLI와 SQL을 사용하고 작업 중 파일을 수정하지 마세요.
   각 노드에서 노드 정보에 잠금을 걸고 번호를 다시 확인한 뒤 함수 설치,
   트리거 재생성, 발행 설정 갱신을 로컬 트랜잭션 하나로 처리합니다.
   두 노드의 커밋은 독립적입니다.

   | 종료 코드 | 조치 |
   | --- | --- |
   | 0 | 양쪽 설치 상태와 복제, 데이터를 확인한 뒤 한 곳에만 쓰기를 엽니다. |
   | 1 | 오류와 A의 상태를 확인합니다. 사전 점검에 실패하면 두 노드 모두 변경하지 않습니다. 첫 커밋을 확인할 수 없으면 B는 건드리지 않습니다. |
   | 3 | A는 커밋했고 B는 확인할 수 없습니다. 쓰기를 계속 차단하고 두 설치를 조사합니다. |

4. 오류 원인을 해결하고 각 노드의 스키마, 트리거, 발행 설정을 비교합니다.
   복사본으로 복구를 연습합니다. 한쪽만 임의로 내리지 마세요. 확인한 상태에서
   같은 리비전을 재적용할 수 있는지 먼저 검토합니다. 성공 후 2단계의 앞 두 검사를
   반복합니다. 트래픽을 열기 전에 실제 앱 계정으로 양쪽을 확인합니다.

트리거를 다시 만드는 도중 SQL 오류가 나면 해당 노드의 트랜잭션을 되돌립니다.
커밋 도중 연결이 끊기면 실제 반영 여부를 직접 확인해야 합니다.
[실패 시험](../test/t00_upgrade.sh)과 [두 호스트 기록](../test/results/tombstone-plan.json)을
참고하세요.

## 먼저 연습하기

[Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)에서 `./duet-lab run postgres --report report.html`로 통신 단절, 데이터 차이와 복구를 재현합니다. 임시 Docker 컨테이너를 직접 생성하므로 운영 서버 주소가 필요 없습니다.
