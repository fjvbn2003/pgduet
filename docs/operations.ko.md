# pgduet 운영 가이드

[두 VM 순차 재부팅 결과](../test/results/operations.md#rolling-reboot) · [관찰 기록](../test/results/rolling-reboot.json) · [두 VM 앱 계정 시험](../test/results/application-writer.md#한국어)

[English](operations.md) · [빠른 시작](../README.ko.md#빠른-시작) · [보안](../SECURITY.md)

## 복제가 정상인지 확인하기

빠른 시작처럼 `PGDUET_A_DSN`과 `PGDUET_B_DSN`을 설정하거나 `check` 앞에 `--config /path/to/pgduet.conf`를 붙입니다. 신뢰할 수 있는 설정과 접근이 제한된 비밀번호 파일을 사용합니다.

```sh
bin/pgduet check --json --timeout 5
bin/pgduet check --prometheus --max-lag-bytes 16777216
```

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
bin/pgduet check --app-role orders_app --writer none --json
bin/pgduet check --app-role orders_app --writer b --prometheus
```

각 명령은 계획된 전환의 **서로 다른 단계**에서 사용합니다. 검사 자체는
권한을 변경하거나 트래픽을 전환하거나 노드를 승격하지 않습니다.

1. 최초 권한과 복제 상태를 확인한 뒤 쓰기를 멈추고 진행 중인 트랜잭션과
   커넥션 풀을 비우세요. 다른 접근 경로도 격리하세요.
2. 조직의 권한 관리 절차로 A의 쓰기 권한을 회수하세요. `--writer none`을
   확인하고 실제 계정으로 양쪽 모두 쓰기가 거부되는지 시험하세요. 복제가
   따라오면 `verify --wait 60 --fk`를 실행하고 승인된 쓰기 기록과 두 사본을
   대조하세요.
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

이 검사는 각 노드의 카탈로그를 서로 다른 시점에 읽습니다. 네트워크 격리나
실제 쓰기의 성공을 보장하지 않습니다. SECURITY DEFINER 함수, 쓰기 가능한 뷰,
행 보안 정책, 시퀀스, 데이터베이스 접속 및 인증 규칙, 복제 사용자와 다른
데이터베이스, 관리 밖 테이블, 진행 중인 트랜잭션은 별도로 확인하세요. 논리
복제는 양방향으로 유지됩니다. 상대 노드를 확인할 수 없는 상태에서 이 검사로
다른 노드에 쓰기를 허용할 수 없습니다.

## 주기적으로 수집하기

이 저장소 옆에 [Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)을 받아 두고 같은 운영 계정에서 매분 아래 명령을 실행합니다. node_exporter에 미리 설정한 전용 디렉터리에 수집 계정의 쓰기 권한과 내보내기 프로세스의 읽기 권한이 필요합니다.

```sh
../duet-lab/duet-lab collect --pair west --directory /var/lib/node_exporter/textfile_collector \
  bin/pgduet --max-lag-bytes 16777216
```

[수집기 설정과 경보 규칙](https://github.com/fjvbn2003/duet-lab/tree/main/monitoring)은 점검 실패와 파일 누락, 갱신 지연을 다룹니다. 경보를 받으면 원인을 조사합니다. 이 신호만으로 역할 변경이나 복구를 자동 실행하지 마세요.

## 복구 순서

한 운영자가 두 데이터베이스의 변경 순서를 조율합니다. 작업 전 양쪽 담당자와 일정을 조율하고, 별도 백업과 두 노드의 역할, 마지막으로 확인한 애플리케이션 쓰기를 기록합니다.

1. `a_slot` 또는 `b_slot`이면 해당 송신 서버의 `pg_replication_slots`를 조회합니다. 디스크 여유 공간과 `wal_status`, `restart_lsn`, `confirmed_flush_lsn`을 확인합니다. 필요한 WAL이 없어졌다면 [노드 재구축 절차](../README.md#rebuilding-a-node)를 따릅니다. 빈 슬롯을 새로 만들어도 놓친 트랜잭션은 돌아오지 않습니다.
2. `*_subscription`이면 구독 서버 로그와 `pg_stat_subscription`을 확인합니다. `*_publication` 또는 `*_triggers`이면 쓰기를 멈추고 두 노드의 테이블 목록, 발행 설정과 트리거 활성화 모드를 비교합니다. 설정을 원복해도 발행되지 않은 변경은 다시 전송되지 않습니다.
3. 회선이 안정되면 양쪽이 따라잡기를 기다리고 충돌 이력을 확인한 후 데이터를 비교합니다. 차이 목록은 테이블별로 각 방향에서 키를 최대 20개씩 보여 줍니다. 외래 키 검사에는 시간이 걸릴 수 있습니다.
4. 삭제 대상 건수는 별도로 조회합니다. 조사용 충돌 기록을 보관하고, 최장 단절 시간과 복구 소요 시간을 더한 뒤 여유를 둬서 보존 기간을 정합니다. 미리보기는 조회 시점의 건수입니다. 실제 정리 시 복제 진행을 다시 확인합니다.

```sh
bin/pgduet wait --timeout 60
bin/pgduet conflicts --since '1 day'
bin/pgduet verify --diff --fk
bin/pgduet purge --dry-run --tombstones '30 days' --conflicts '90 days'
```

한 번에 한 운영자만 구성을 변경합니다. DDL은 한쪽만 성공할 수 있으므로 종료 코드 3이면 양쪽 스키마를 비교한 뒤 재시도합니다. 기존 설치에도 SQL 보존 기간 검사를 적용하려면 양쪽을 백업한 뒤 점검 시간에 `bin/pgduet upgrade`로 SQL 객체를 갱신합니다.

## 먼저 연습하기

[Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)에서 `./duet-lab run postgres --report report.html`로 통신 단절, 데이터 차이와 복구를 재현합니다. 임시 Docker 컨테이너를 직접 생성하므로 운영 서버 주소가 필요 없습니다.
