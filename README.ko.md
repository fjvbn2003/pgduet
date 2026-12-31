# pgduet

[English](README.md) · [그림으로 보기](#커밋-직후의-조회-경로) · [빠른 시작](#빠른-시작) · [모니터링과 복구](docs/operations.ko.md) · [로드 밸런서](docs/routing.ko.md) · [Wiki](https://github.com/fjvbn2003/pgduet/wiki) · [기여 안내](CONTRIBUTING.ko.md) · [보안 제보](SECURITY.md) · [![CI](https://github.com/fjvbn2003/pgduet/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/fjvbn2003/pgduet/actions/workflows/ci.yml)

**PostgreSQL 두 곳을 양방향으로 복제하고 연결이 돌아오면 행 단위로 충돌을 처리합니다.**
연결이 끊긴 동안에도 양쪽에서 쓸 수 있습니다. PostgreSQL 16 이상에서 Bash와 SQL로 동작합니다.

[A에 `v2`를 커밋했는데 B에서 `v1`이 읽힌 이유](https://fjvbn2003.github.io/duet-lab/cases/ko/pgduet.html). 기본 구성에서는 양쪽 변경이 같은 행에서 충돌하면 하나만 남습니다. 한 곳에서만 쓴다면 요청을 보내기 전에 [양쪽 앱 권한](docs/operations.ko.md#애플리케이션-쓰기-노드-한-곳만-허용)을 확인하세요. [설치 없이 재생](https://fjvbn2003.github.io/duet-lab/?engine=postgres&lang=ko).

## 복제가 끊긴 동안 같은 행 읽기

`main`에서 **Code → Download ZIP**을 선택하고 압축을 푼 `pgduet-main` 폴더에서 실행하세요. Git으로 받았다면 저장소 최상위 폴더를 사용하세요.

[별도 시험](test/results/two-guest.json)에서 두 VM 사이의 연결을 끊고 A에 `v2`를 썼습니다. Python 3.9 이상으로 양쪽에서 PostgreSQL 행 하나를 읽은 기록을 재생합니다. 서버 접속이나 설정 변경은 없습니다.

```sh
python3 -I -B test/replay.py --lang ko
```

예상 출력

```text
pgduet  기록 재생
연결  A=v1  B=v1  검사 통과
단절  A=v2  B=v1  b_unavailable
재연결  A=v2  B=v2  검사 통과
```

A에서 `v2`를 커밋한 직후에도 B의 같은 행은 `v1`이었습니다. 연결이 돌아온 뒤 확인한 건 이 행 하나입니다. 쓰기 경로를 바꾸려면 다른 변경분까지 대조하고 앱이 어느 쪽에 쓸 수 있는지 확인하세요.

### 커밋 직후의 조회 경로

[![복제 연결이 끊겨 A에서는 v2, B에서는 v1이 읽힙니다.](docs/recovery.ko.svg)](https://fjvbn2003.github.io/duet-lab/flow.html?tool=pgduet&lang=ko&step=1)

이 실험에서 앱은 A에만 씁니다. 같은 세션에서 방금 쓴 값을 읽으려면 조회도 A로 보내세요. 기본 구성처럼 B에서도 쓸 수 있고 양쪽에서 같은 행을 고쳤다면 `pgduet.conflict_log`와 실제 행을 함께 확인하세요.

[직접 조작하기](https://fjvbn2003.github.io/duet-lab/flow.html?tool=pgduet&lang=ko&step=1) · [짧은 GIF 보기](https://fjvbn2003.github.io/duet-lab/animations/pgduet.ko.gif) · [복구 전 확인 순서](https://github.com/fjvbn2003/duet-lab/wiki/Recovery-decisions-KO)

## 배포 전 확인 사항

> **같은 행을 양쪽에서 고치면 변경 하나가 사라집니다.**
> 기본 설정에서는 두 서버가 서로 연결되지 않아도 각각 쓰기를 받습니다.
> 예를 들어 같은 주문의 주소를 A에서, 전화번호를 B에서 바꿔도 충돌을 행 단위로 처리합니다.
> 다시 연결된 뒤 한쪽 행만 남습니다. `pgduet.conflict_log`에서 밀려난 행을 확인하고
> 앱의 변경 기록과 대조하세요. 두 변경을 모두 반영해야 한다면 이 구성으로 주문을 받지 마세요.

pgduet 0.1.0은 실험 단계입니다. Docker에서는 [PostgreSQL 16~19](docs/versions.md)를,
서로 다른 호스트에 설치한 Rocky Linux 9 VM 두 대에서는 PostgreSQL 16을 시험했습니다.
[성능 측정](docs/benchmarks.md) · [장애 실험](docs/scenarios.md) · [라이선스](LICENSE)

## 하는 일

- 두 노드가 같은 테이블에 대해 `INSERT`, `UPDATE`, `DELETE`를 모두 받게 합니다.
- 같은 기본 키를 양쪽에서 삽입하거나, 같은 행에 갱신과 삭제가 겹치거나,
  삭제한 행을 다시 삽입하면 양쪽이 같은 [충돌 규칙](#충돌-규칙)을 적용합니다.
  선택되지 않은 행은 각 노드의 충돌 기록에서 확인할 수 있습니다.
- 일련번호가 겹치지 않도록 serial 열과 identity 열에 쓰는 시퀀스를 나눕니다.
  노드 1은 홀수, 노드 2는 짝수를 발급합니다.
- 명령줄에서 설치와 제거, 상태 확인, 테이블별 행 수와 해시 비교, 양쪽 DDL 실행을 지원합니다.

## 하지 않는 일

- 세 대 이상의 노드, 동기 복제, 정족수는 지원하지 않습니다.
- 서로 다른 열을 고쳐도 열별로 합치지 않습니다. 한쪽 행 전체를 선택합니다.
- DDL을 스스로 복제하지 않습니다(`pgduet ddl`을 써야 합니다). TRUNCATE와 기본 키 값 변경은 거부합니다.
- `pgduet verify`는 차이를 보고합니다. 수정할 행과 값은 운영자가 판단합니다.

## 쓰면 안 되는 경우

- **잔액, 카운터, 재고처럼 모든 쓰기가 반영되어야 하는 자료에는 쓰면 안 됩니다.** 단절된 동안 두 노드에서 각각 `UPDATE account SET balance = balance - 10`을 실행하면, 두 번이 아니라 한 번만 차감된 결과가 남습니다. 주 서버 한 대와 대기 서버 한 대를 사용하세요. 성공한 쓰기가 대기 서버에도 남아야 한다면 [동기식 스트리밍 복제](https://www.postgresql.org/docs/16/warm-standby.html#SYNCHRONOUS-REPLICATION)와 망 단절 시의 커밋 대기를 검토하세요. 실제 앱 거래에서 커밋 설정을 확인하세요. 전환 전에 기존 서버를 외부에서 격리하고 운영자 승인을 받으세요.
- 기본 키가 아닌 UNIQUE 제약이 있는 테이블을 두 노드가 동시에 쓰는 경우에도 맞지 않습니다(알려진 한계를 보십시오).
- 두 노드의 시계를 NTP로 맞춰 둘 수 없는 환경에도 맞지 않습니다.

## 빠른 시작

처음에는 실제 계정과 데이터가 없는 시험용 노드 두 대를 사용하세요. [설치와 롤백](https://github.com/fjvbn2003/duet-lab/blob/main/docs/deployment.ko.md)에서 검증한 클라이언트를 준비하는 방법을 확인하세요. 도구를 이전 버전으로 돌려도 엔진 데이터는 복원되지 않습니다.

두 노드 모두 PostgreSQL 16 이상이어야 하고([지원 버전](#postgresql-버전)) `wal_level = logical`이어야 합니다. 설치에는 슈퍼유저가 필요하고, 각 노드는 상대 노드에 접속할 수 있어야 합니다. 명령줄 도구를 실행하는 곳에는 `psql`이 있어야 하며, `--copy-schema`를 쓰려면 `pg_dump`도 있어야 합니다.

```sh
# 두 노드의 postgresql.conf (wal_level 을 바꾸면 재시작이 필요합니다)
#   wal_level = logical
#   max_slot_wal_keep_size = 10GB     # 연결이 끊긴 상대를 위해 쌓아 두는 WAL 의 상한

export PGDUET_A_DSN="host=db-a dbname=app user=postgres"
export PGDUET_B_DSN="host=db-b dbname=app user=postgres"
# 비밀번호는 명령줄이 아니라 ~/.pgpass 에 둡니다

bin/pgduet init --tables orders,customers --copy-schema   # 노드 A 에 자료가 있고, B 는 스키마와 복사본을 받습니다
#   또는: bin/pgduet init --all --copy-schema
bin/pgduet status
bin/pgduet verify --wait 60 --require-table public.orders --require-table public.customers
bin/pgduet ddl "ALTER TABLE orders ADD COLUMN note text"
bin/pgduet conflicts --since '1 day'
bin/pgduet purge --dry-run --tombstones '7 days'
bin/pgduet upgrade --dry-run
```

`init`은 먼저 두 노드를 점검합니다(판, `wal_level`, 권한, 남은 슬롯과 작업자 수, 기존 구독). 점검 하나라도 실패하거나 고른 테이블에 기본 키가 없으면 아무것도 바꾸지 않고 멈춥니다. 관리 대상 테이블마다 `pgduet_ts`, `pgduet_node`, `pgduet_born` 세 열과 트리거 네 개가 추가됩니다([설계 노트](docs/design.md)).

애플리케이션이 사용하는 필수 테이블은 별도 목록에서 가져와 `--require-table`로
하나씩 지정합니다. 나머지 관리 테이블도 모두 비교합니다.
[판정 기준](docs/operations.ko.md#필수-테이블-검증)과
[재현 시험](test/results/verify-scope.md#한국어)을 참고하세요.

pgduet은 관리 대상으로 등록한 테이블만 복제합니다. 마이그레이션 도구가 DB에 직접 접속해
테이블을 만들면 양쪽에 테이블은 있어도 행은 쓴 노드에만 남습니다. `status`와 `verify`가
이런 테이블의 이름을 보여 줍니다. 마이그레이션은 `pgduet ddl`로 실행하고, 이미 만든 테이블은
`pgduet add-table`로 등록하세요([관리하지 않는 테이블](docs/operations.ko.md#관리하지-않는-테이블)).

## 운영 상태 확인

설정이 끝나면 주기적인 점검에는 읽기 전용 `check`를 사용합니다.
WAL 지연과 슬롯 상태, 구독 워커를 확인합니다. `status`는 기본적으로 실제 쓰기를 시도합니다.

```sh
bin/pgduet check --json
bin/pgduet check --prometheus --max-lag-bytes 16777216
```

A만 주문을 받는다면 `bin/pgduet check --app-role orders_app --writer a --json`으로
양쪽 권한을 확인하세요. 전환을 앞두고 쓰기 권한을 모두 회수해도 이미 입력한 주문은
나중에 확정될 수 있습니다. [2번 주문이 뒤늦게 나타난 이유](docs/drain.ko.md)를 그림으로 볼 수 있습니다.

새 연결을 막고 권한을 회수한 뒤에는 [점검 전용 계정](docs/operations.ko.md#점검-전용-계정)으로
앱 연결과 2단계 커밋을 기다리는 거래도 확인하세요.

```sh
bin/pgduet check --app-role orders_app --writer none --check-drain --json
```

정상은 종료 코드 0, 이상 감지는 1입니다. 위 기준값은 예시입니다.
관리하지 않는 테이블이 있어도 `check`는 실패하지 않습니다. 이 경우에도 경보가 필요하면
`verify --all-managed`를 주기적으로 실행하세요.
삭제 표식 보존 기간은 예상 가능한 최장 단절 시간과 복제가 따라잡는 시간을 합한 것보다 길게 잡고, `purge --dry-run`으로 먼저 건수를 확인합니다.

기존 설치를 갱신할 때는 [두 노드의 사전 점검과 부분 실패 처리](docs/operations.ko.md#기존-설치-업그레이드)를
먼저 확인하세요. [대량 삭제 시험](test/results/tombstone-plan.md#한국어)에서는
삭제 9천 건을 처리하며 순차 조회로 읽은 행이 40,900,500건에서 0건으로 줄었습니다.

[`pgduet serve`와 HAProxy 예제](docs/routing.ko.md)는 A만 목적지로 둡니다.
한쪽 검사라도 실패하면 경로를 닫습니다. 두 서버가 다시 응답해도 운영자가 승인해야 열립니다.

[운영 가이드](docs/operations.ko.md)에서 지표와 복구 순서를 확인하거나
[Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)에서
`./duet-lab run postgres --report replay.html`로 임시 노드 두 대의 통신 단절을 재현할 수 있습니다.

## PostgreSQL 버전

| PostgreSQL | 판정 | 비고 |
|---|---|---|
| 19 | 지원 | 이 버전부터는 `wal_level = replica`로도 됩니다 |
| 18 | 지원 | pgduet가 구독을 `streaming = off`로 고정합니다(18에서 기본값이 `parallel`로 바뀌었습니다). `status`가 서버 자체의 충돌 카운터도 보여 줍니다 |
| 17 | 지원 | `status`가 슬롯이 언제부터 쉬고 있는지, 왜 무효가 되었는지도 보여 줍니다 |
| 16 | 지원 | 동작하는 가장 낮은 버전입니다. `origin = none`이 처음 들어온 버전입니다 |
| 서로 다른 두 버전(둘 다 16 이상) | 제한적 지원 | 업그레이드하는 동안만 쓰는 상태입니다. `--copy-schema`는 낮은 버전 노드에서 높은 버전 노드로만 되고, 높은 버전의 `psql`·`pg_dump`로 실행해야 합니다 |
| 15 이하 | 지원 불가 | `init`이 거부하고 아무것도 바꾸지 않습니다. `origin = none`이 없으면 각 노드가 상대에게서 받은 변경을 되돌려 보내고, publication 행 필터로는 이를 대신할 수 없습니다 |

2026-12-10에 GitHub Actions에서 공식 `postgres` 이미지(15.20, 16.16, 17.12, 18.7, 19.0)로 확인했습니다. 16·17·18·19 각각에서 검사 346~354개가 통과했고 실패는 없었습니다. 서로 다른 버전 네 쌍(16과 17, 17과 18, 18과 19, 16과 19)에서는 353~358개가 통과했고 실패는 없었습니다. 15에서는 거부를 확인하는 검사 23개가 통과했습니다. 가상 머신 두 대에서의 실측과 아래 비용 수치는 16에서만 잰 것이고, 17·18·19에서는 미실측입니다.

버전별 차이와 그 근거, 15에서의 실측, 업그레이드 경로, 미실측 항목은 [docs/versions.md](docs/versions.md)(영어)에 있습니다.

## 충돌 규칙

모든 행은 `(pgduet_ts, pgduet_node)`라는 판을 가집니다. 로컬 쓰기는 `greatest(clock_timestamp(), 이전 pgduet_ts + 1µs)`를 찍습니다. 그래서 다른 판을 본 뒤에 일어난 쓰기는 그 노드의 시계가 늦더라도 언제나 본 판보다 새롭습니다. 응용 프로그램이 이 열들에 넣은 값은 무시됩니다.

| 충돌 | 두 노드에서의 결과 |
|---|---|
| 두 노드가 같은 행을 갱신함 | 판이 높은 쪽이 행 전체로 이기고, 다른 쪽 갱신은 기록됩니다(`update_stale`) |
| 두 노드가 같은 키를 삽입함 | 판이 높은 쪽이 모든 열과 함께 이깁니다(`insert_exists`) |
| 한 노드는 삭제하고 다른 노드는 같은 행을 갱신함 | 갱신이 더 나중이라도 삭제가 이깁니다(`delete_over_update`) |
| 삭제보다 오래된 같은 키의 삽입이 도착함 | 그 삽입은 버려집니다(`insert_dead`) |
| 키를 삭제한 뒤 다시 삽입함(새 생애) | 새 행이 남고, 삭제된 생애를 겨냥한 변경은 버려집니다(`update_dead`, `delete_stale`) |
| 서로를 보지 못한 쓰기가 부딪히고 한쪽 시계가 늦음 | 시계가 늦은 노드가 지며, 두 노드의 결과는 같습니다 |

삭제는 삭제 표식(`pgduet.tombstone`)을 남기고, 이 표식은 삭제와 함께 복제됩니다. 규칙마다의 자세한 이유는 [docs/design.md](docs/design.md)에 적어 두었습니다.

## 노드 다시 만들기

B를 잃었거나 복제 슬롯이 무효가 됐을 때 쓰는 절차입니다. 여기서는 **A를 원본으로
남기고 B를 새로 만듭니다.** B에만 있는 주문 한 건도 새 사본에는 들어가지 않습니다.

1. B로 들어가는 쓰기를 막고 기존 세션을 비웁니다. 두 서버의 주소와 데이터베이스
   이름을 대조하고, 남은 데이터와 충돌 기록을 따로 백업하세요. B에서 A로 복제가
   된다면 먼저 따라잡게 합니다. 앱이 성공으로 응답한 마지막 주문까지 A에 있는지
   확인하세요. B에만 있는 쓰기가 남았거나 어느 쪽이 원본인지 모르면 여기서 멈춥니다.

   [HAProxy를 쓴다면](docs/routing.ko.md#노드-다시-만들기) `duet hold`로 경로를 닫으세요.
   앱의 쓰기와 직접 접속도 차단합니다. 복제를 해제하면 두 노드의 `/writer`가
   일시적으로 503을 반환할 수 있습니다. 재구성 중에는 검사를 끄지 마세요.

2. B가 새 서버라면 빈 데이터베이스를 준비합니다. 먼저 **작업 대상을 조회**하세요.
   이 명령은 복제를 끊지 않습니다.

   ```sh
   bin/pgduet teardown --purge --dry-run
   ```

   기존 노드라면 A에 `ID 1`, B에 `ID 2`가 표시돼야 합니다. 새 B에는
   `pgduet is absent`가 나올 수 있습니다. pgduet이 없다는 뜻입니다. 다른 데이터가
   있는지는 검사하지 않으므로 서버 주소와 데이터베이스 이름, 안에 든 테이블을 직접
   확인하세요. 다른 pgduet 쌍에도 똑같은 번호가 붙습니다. 기존 구독이 접속하는
   서버가 맞는지도 대조하세요. [다른 슬롯이나 발행 목록이 보인다면](docs/operations.ko.md#구독이-다른-슬롯을-가리킬-때)
   어느 작업이 쓰는지 확인할 때까지 그대로 둡니다.

   [Duet Lab RC2](https://github.com/fjvbn2003/duet-lab/blob/v0.1.0-rc.2/clients.lock.json)의
   pgduet은 `--version`에 똑같이 `0.1.0`을 표시하지만 이 검사가 없습니다.
   `unknown option --dry-run`이 나오면 옵션을 빼고 실행하지 마세요. 이 절차가
   포함된 소스에서 실행 파일과 SQL을 함께 준비해 격리 환경에서 먼저 시험하세요.

   양쪽이 맞고 운영자가 승인했을 때만 다음 명령을 실행합니다. 구독을 끊고
   pgduet 열과 충돌 기록을 지웁니다.

   ```sh
   bin/pgduet teardown --yes --purge
   ```

   **오류가 나면 B를 비우지 마세요.** 구독은 이미 끊겼을 수 있습니다. 상태 조회가
   `pgduet.node`나 `pgduet.managed`를 읽고 있으면 잠금을 얻기 위해 약 5초까지
   기다립니다. 시간이 지나도 잠금을 얻지 못하면 그 세션이 어떤 작업을 하는지 확인하세요.

   명령이 성공하면 A와 B의 해당 데이터베이스에서 [확인용 SQL](sql/check-teardown.sql)을
   각각 실행합니다. 양쪽 모두 `no_schema`, `no_subscription`, `no_publications`, `no_slot`이
   전부 `t`여야 합니다. `no_slot`이 `f`라면 같은 서버의 다른 데이터베이스가
   `pgduet_sub`를 쓰는지 먼저 확인하세요. 이 조회로 주문이 모두 남았는지는 알 수 없습니다.

3. 원본이 A인지 다시 확인한 뒤 **B의 대상 데이터베이스만** 비웁니다. A에서 B로
   스키마와 데이터를 복사합니다. 처음에 일부 테이블만 등록했다면 같은 `--tables` 목록을 쓰세요.

   ```sh
   bin/pgduet init --all --copy-schema
   ```

4. 전환을 검토하는 동안 앱 쓰기를 잠시 멈추고 `bin/pgduet verify --wait 60 --fk`로
   두 사본을 비교합니다. [성공 응답을 받은 요청 번호](docs/routing.ko.md#같은-두-건인데-왜-한-건이-빠졌을까)도 대조하세요. 결과가 다르면 B를 계속 격리합니다.
   [A에만 쓰는 구성](docs/operations.ko.md#애플리케이션-쓰기-노드-한-곳만-허용)이라면
   B에 쓰기 권한을 주지 않고 점검 계정의 조회 권한만 복구합니다.

가상 머신 두 대에서 재 보았습니다([docs/scenarios.md](docs/scenarios.md)). 다른 부하가 없을 때
400,000 행으로 2~4단계에 12~16초가 걸렸습니다(s3b). 노드 A가 초당 약 1,300 건의 쓰기를
계속 받는 동안 205,000 행으로 하면, 노드 B를 지운 때부터 두 노드가 같아질 때까지 140초가
걸렸습니다(s8).

## 알려진 한계

- **단절 중의 쓰기 손실**은 맨 위에 적은 대로 일어납니다.
- **TRUNCATE**는 관리 대상 테이블에서 거부됩니다. TRUNCATE는 삭제 표식을 남기지 않기 때문입니다.
- **기본 키 값 변경**은 거부됩니다. 대신 삭제한 뒤 새로 삽입해야 합니다.
- **기본 키가 아닌 UNIQUE 제약**에서 두 노드가 서로 다른 행을 넣어 부딪히면, 적용 작업자가 멈춥니다. 사람이 한쪽 행을 지우고 멈춘 노드에서 `pgduet.discard_key`를 실행해야 다시 움직입니다. `pgduet status`와 `verify`가 이 상태를 보여 주고, `add-table`은 등록할 때 경고합니다.
- **외래 키**는 복제된 변경을 적용할 때 검사되지 않습니다. 이것은 논리 복제 자체의 성질입니다. 한 노드가 부모를 지우는 동안 다른 노드가 자식을 넣으면 두 노드 모두에 부모 없는 자식이 남습니다. `pgduet verify --fk`가 이를 찾아냅니다.
- **증가 연산은 더해지지 않습니다.** 두 노드에서 각각 `n = n + 1`을 실행해도 한 번만 반영됩니다.
- **큰 값**(약 2kB를 넘어 행 밖에 저장되는 값)은 그 행이 갱신될 때마다 다시 쓰입니다. 그렇게 하지 않으면 충돌 뒤에 두 노드가 어긋날 수 있기 때문입니다. 이 때문에 WAL과 입출력이 늘어납니다. 시험에서는 큰 값을 약 90kB 가진 행을 한 번 갱신할 때 WAL이 97kB 쓰였습니다.
- **삭제 표식의 보존 기간**은 두 노드가 떨어져 있을 수 있는 가장 긴 시간보다 길어야 합니다.
- **적용 재시도**가 일어납니다. 같은 키에 대한 로컬 삽입과 들어온 삽입이 같은 순간에 만나면 적용 작업자가 실패하고, `wal_retrieve_retry_interval`(기본값 5초)만큼 기다린 뒤 다시 시작해서 충돌을 해소합니다. 자료는 수렴하지만, 그동안 복제는 멈춥니다.
- 테이블에는 기본 제공 스칼라 형이나 열거형으로 된 기본 키가 있어야 합니다. 분할 테이블, 상속, UNLOGGED 테이블, DEFERRABLE 키는 거부됩니다.
- 관리 대상 테이블의 열이 소유하지 않은 시퀀스는 나누지 않습니다.
- DDL은 반드시 `pgduet ddl`로 실행해야 합니다. 두 번째 노드에서 실패하면 명령은 종료 코드 3으로 끝나고, 사람이 고칠 때까지 두 노드의 스키마는 서로 다릅니다. SQL에는 `BEGIN`, `COMMIT`, `ROLLBACK`을 넣지 마십시오. 넣으면 첫 번째 노드에서도 실패한 뒤에 일부가 남을 수 있습니다.
- **쓰기가 계속 들어오는 테이블을 지우면 복제가 멈춥니다.** 두 노드에서 그 테이블에 대한 쓰기를 멈추고 `pgduet wait`를 실행한 다음 `pgduet ddl "DROP TABLE ..."`로 지우십시오([절차](docs/operations.ko.md#관리-테이블-삭제)).
- **서버 한 쌍에 pgduet 설정은 하나뿐입니다.** 복제 슬롯 이름이 `pgduet_sub`이고, 슬롯 이름은 데이터베이스가 아니라 서버 단위로 유일합니다. 그래서 같은 두 서버의 두 번째 데이터베이스는 설정할 수 없고, 슬롯이 남아 있는 동안 `init`은 시작을 거부합니다.
- **상대의 삭제에 앞질린 삽입은 그 문장이 끝날 때 사라집니다.** 로컬 INSERT가 진행되는 사이에 상대 노드가 같은 키를 넣었다가 지운 변경이 들어와 적용되면, 그 삭제는 로컬 행이 태어난 시각보다 나중입니다. 상대 노드는 이 삽입을 버리므로 이 노드도 행을 지우고 기록합니다(`insert_dead`, `discarded_local`). 클라이언트에게는 INSERT가 성공한 것으로 보입니다(docs/design.md, 7.13).
- `READ COMMITTED`에서만, 리눅스 컨테이너(PostgreSQL 16~19)와 Rocky Linux 9 VM(PostgreSQL 16만)에서 시험했습니다. [PostgreSQL 버전](#postgresql-버전)을 보십시오.

## 다른 도구와의 비교

각 프로젝트의 공식 문서나 저장소에서 확인한 사실만 적었습니다. 「확인 못 함」은 읽은 자료에 그 내용이 없었다는 뜻입니다.

| | 라이선스 | 서버 확장 필요 여부 | 충돌 처리 |
|---|---|---|---|
| **pgduet** | [MIT-0](LICENSE) | 필요 없음(SQL, PL/pgSQL, bash) | `(시각, 노드)`로 행 단위 최종 쓰기 우선, 갱신보다 삭제 우선, 삭제 표식 사용, 진 쪽은 기록 |
| [pgEdge Spock](https://github.com/pgEdge/spock) | PostgreSQL License | 필요함(`shared_preload_libraries = 'spock'`, `CREATE EXTENSION`) | `spock.conflict_resolution`으로 설정합니다. 예를 들어 `last_update_wins`는 커밋 시각을 씁니다. 이미 있는 행에 대한 INSERT는 기본적으로 UPDATE로 바뀝니다 |
| [AWS pgactive](https://github.com/aws/pgactive) | Apache-2.0 | 필요함(PostgreSQL 확장) | 최종 갱신 우선 또는 사용자 처리기를 씁니다. DELETE 뒤에 도착한 UPDATE는 버립니다. 충돌 이력 테이블이 있습니다([AWS 문서](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.PostgreSQL.CommonDBATasks.pgactive.actact.replication.html)) |
| [EDB Postgres Distributed](https://www.enterprisedb.com/docs/pgd/latest/) | EDB 구독으로 쓰는 상용 제품입니다(EDB 라이선스 안내를 읽고 판단한 것이며, 정확한 조건은 확인하지 못했습니다) | 필요함(`shared_preload_libraries`에 `bdr`) | 기본값은 `update_if_newer`이며, 커밋 시각 기준 최종 갱신 우선입니다 |
| [Bucardo](https://bucardo.org/Bucardo/) | BSD | 확인 못 함. 트리거로 변경을 기록하고 바깥의 Perl 상주 프로그램이 복제합니다 | 테이블마다 정하는 표준 처리기 또는 사용자 처리기를 씁니다 |
| [SymmetricDS](https://www.symmetricds.org/) | 3.16 브랜치 README는 GPL v3, 기본 브랜치는 AGPL v3로 표시합니다 | 필요 없음. 데이터베이스 트리거로 변경을 잡고 별도의 Java 서비스로 동작합니다 | 기본값은 탐지 `USE_CHANGED_DATA`, 해소 `NEWER_WINS`입니다. `FALLBACK`, `IGNORE`, `MANUAL`도 있습니다 |

## 비용 실측

[세 환경의 결과와 회차별 원자료](test/results/paired-benchmark.md#한국어)에서
arm64와 amd64 Docker, 서로 다른 물리 호스트의 Rocky Linux VM 한 쌍을 비교하세요.
완료 건수와 복제본의 데이터를 모두 검사했습니다.
`BENCH_ORDER`로 세 방식을 여섯 가지 순서로 실행한 뒤
[test/bench-series.sh](test/bench-series.sh)로 각 순서에서 처리량 중앙값과 차이를 계산합니다.
[업그레이드 후 대량 삽입](test/results/insert-plan.md#한국어)과
[양쪽이 일치해도 놓칠 수 있는 문제](test/results/verify-scope.md#한국어)도 확인하세요.

### 이전 컨테이너 실험

부하는 `pgbench -N`(단순 갱신, 트랜잭션마다 `pgbench_accounts` 갱신 한 번, 조회 한 번, `pgbench_history` 삽입 한 번)이며, 배율 10, 클라이언트 8, 스레드 4, 한 번에 30초씩 노드 A에만 걸었습니다. 세 방식이 같은 일을 하도록 모든 방식에서 `pgbench_history`에 `bigserial` 기본 키를 붙였습니다. 회차마다 첫 실행은 예열로 버리고 나머지 실행의 중앙값을 적었습니다. 실행 스크립트는 `test/bench.sh`입니다.

| 방식 | 1회차 TPS(3번) | 2회차 TPS(5번) | 두 회차 합친 TPS(8번) | 두 회차 지연 | 실행 뒤 B가 따라잡은 시간 |
|---|---|---|---|---|---|
| (가) 복제 없음 | 4701 (4070~4918) | 4184 (3587~4676) | 4282 | 1.86ms | 해당 없음 |
| (나) 기본 논리 복제, 양방향 | 3832 (3454~3910) | 4551 (3815~5015) | 4139 | 1.93ms | 0.3초 이하 |
| (다) pgduet | 3721 (3268~4114) | 3950 (3285~4178) | 3836 | 2.08ms | 0.3초 이하 |

읽는 법은 다음과 같습니다. 합친 중앙값으로 보면 pgduet는 복제 없음보다 약 10%, 기본 논리 복제보다 약 7% 낮았습니다. **그러나 같은 방식 안에서도 실행마다 최대 1400 TPS가 벌어졌고, 이 폭은 방식 사이의 차이보다 큽니다.** 2회차에서는 기본 논리 복제가 복제 없음보다 높게 나오기까지 했으므로, 이 숫자는 대략적인 값으로만 보아야 합니다. pgduet 회차가 끝날 때마다 `pgduet verify`로 확인한 결과, 두 노드의 내용은 같았습니다(계좌 1,000,000 행과 모든 이력 행).

큰 값이 있는 행은 비용이 훨씬 큽니다. 노드 한 대에서 22kB 짜리 행 밖 저장 텍스트를 가진 행 100개를 두고, 100행 전체에 `UPDATE ... SET small = ...`를 세 번씩 실행했습니다.

| | 문장 하나당 WAL | 문장 하나당 시간 |
|---|---|---|
| pgduet가 없는 테이블 | 16~19kB | 1.1~1.5ms |
| pgduet가 관리하는 테이블 | 2.5MB | 51~53ms |

이것은 갱신할 때마다 큰 값을 다시 쓰는 대가입니다(docs/design.md의 7.4를 보십시오).

환경은 다음과 같습니다. 호스트는 Apple M1 Max(10코어, 64GB), macOS 26.5.2입니다. Docker Desktop 29.7.2의 리눅스 가상 머신에는 CPU 10개와 메모리 7.7GiB가 할당되어 있습니다. 이미지는 `postgres:16`(PostgreSQL 16.16, Debian 빌드)이고, 컨테이너마다 메모리를 1GB로 제한했습니다(`--memory 1g`). 두 컨테이너는 같은 호스트의 같은 Docker 브리지 네트워크에 있으므로 실제 네트워크 지연은 없습니다. PostgreSQL 설정은 `wal_level = logical`, `max_slot_wal_keep_size = 1GB`, `wal_retrieve_retry_interval = 1s`, `max_wal_senders = 12`, `max_replication_slots = 12` 외에는 기본값입니다. 같은 기계에서 관련 없는 PostgreSQL 컨테이너 하나가 함께 돌고 있었습니다.

### 가상 머신 두 대에서

서로 다른 물리 기계 두 대에 KubeVirt 가상 머신을 하나씩 두었습니다. 각각 2 vCPU, 4GiB, Rocky Linux 9.8, PGDG의 PostgreSQL 16.16이고, ping 중앙값은 0.685ms입니다. 커밋마다 디스크 flush를 기다리는데 이것이 노드 1에서 4.9ms, 노드 2에서 8.8ms 걸리고, 여기 나오는 모든 숫자의 상한을 정합니다. 자세한 내용, 원자료, 재지 않은 것은 [docs/benchmarks.md](docs/benchmarks.md)에 있습니다.

위와 같은 `pgbench -N` 부하입니다(노드 1에만, 클라이언트 8, 방식마다 6번 실행하고 첫 번째를 버린 5번의 중앙값).

| 방식 | TPS 중앙값(범위) | 지연 | 실행 뒤 노드 2가 따라잡은 시간 |
|---|---|---|---|
| (가) 복제 없음 | 1,362 (1,355~1,380) | 5.81ms | 해당 없음 |
| (나) 기본 논리 복제, 양방향 | 1,348 (1,326~1,357) | 5.89ms | 0.9초 |
| (다) pgduet | 1,242 (1,196~1,278) | 6.37ms | 1.3초 |

컨테이너와 나란히 놓으면 다음과 같습니다.

| | 컨테이너, 노트북 한 대 | 가상 머신, 기계 두 대 |
|---|---|---|
| 복제 없음 | 4,282 TPS | 1,362 TPS |
| pgduet | 3,836 TPS (-10%) | 1,242 TPS (-9%) |
| 같은 방식 안에서 실행마다 벌어진 폭 | 최대 30% | 2~7% |

- **두 노드에 동시에 건 부하**(`test/load.sh`, 한 행 UPDATE, 노드마다 클라이언트 4~32): 서로 다른 키를 쓸 때 pgduet는 복제 없음보다 3~5%, 기본 논리 복제보다 2~6% 낮았습니다. 두 노드가 같은 키를 쓸 때는 복제 없음과 같은 속도였습니다. 복제 밀림은 3MB를 넘지 않았고 약 0.5초 안에 따라잡았으며, 실패한 트랜잭션은 없었습니다.
- **65분, 5분짜리 단절 두 번**(`test/soak.sh`, 노드마다 초당 200 트랜잭션, 같은 키 20,000개): 메모리, 디스크, `pg_wal`은 늘지 않았습니다. 상대를 위해 붙잡은 WAL은 단절마다 약 29MiB까지 늘었다가 1분 안에 돌아왔습니다. 삭제 표식은 정리할 때까지 늘어납니다.
- **장애**([docs/scenarios.md](docs/scenarios.md)): PostgreSQL 강제 종료, 가상 머신 재부팅, 30분 단절, 슬롯 상실, 대량 충돌, 부하 중 DDL, 길거나 큰 트랜잭션, 40초 시계 어긋남, 노드 삭제를 재현했습니다. 살아 있는 노드는 언제나 쓰기를 받았고, 단절 중에는 두 노드 모두 쓰기를 받았으며, 모든 시나리오가 두 노드가 같은 상태로 끝났습니다.

실측하지 않은 것은 다음과 같습니다. 더 큰 자료, flush가 빠른 디스크, 2 vCPU보다 큰 노드, 한 데이터센터보다 느린 네트워크는 재지 않았습니다. 위의 비용 수치는 PostgreSQL 16에서 잰 것이고, 17·18·19에서는 시험 묶음만 돌렸을 뿐 성능은 미실측입니다([docs/versions.md](docs/versions.md)).

## 시험

**HAProxy를 닫아도 주문이 들어올 수 있을까요?** 앱이 쓰기 권한을 가진 채 DB에
직접 연결할 수 있으면 가능합니다. [VM 두 대에서 주문을 넣어 본 기록](test/results/ubuntu/approved-route.json)을
보세요. PostgreSQL 16.16과 19.0에서 한 번씩 시험했습니다. 두 시험 모두 경로를 닫은 동안
프록시가 새 연결 175건을 거절했습니다. 그런데 쓰기 권한이 있는 서버에 직접 접속하면
행이 들어갔습니다. A와 B에서 직접 쓴 행은 각각 롤백했습니다. 마지막에 두 서버에서
확인한 주문 번호는 1, 2, 3이었습니다. 전환 전에 [프록시를 거치지 않는 경로](docs/routing.ko.md)도 확인하세요.

**쓰기 권한도 회수하면 끝일까요?** [별도의 주문 실험](docs/drain.ko.md)에서는
권한을 회수하기 전에 입력한 2번이 뒤늦게 커밋됐습니다. 새로 넣는 3번은
양쪽에서 모두 거절됐습니다. [다섯 번의 조회 기록](test/results/check-drain.json)에
그때마다 남아 있던 연결 수가 있습니다.

별도로 PostgreSQL 16.16에서 [통신 단절](test/results/ubuntu/two-guest.json)과
[순차 재부팅](test/results/ubuntu/rolling-reboot.json)을 시험했습니다.
재부팅할 때마다 두 서버에서 직전 값을 읽었습니다. PostgreSQL 서비스 유닛은 시험용으로 만들었습니다.

`test/run.sh`는 `postgres:16` 컨테이너 두 개를 띄우고(이미지를 내려받지는 않습니다) 아래 시나리오를 실행합니다. 시나리오마다 마지막에 두 노드의 모든 관리 대상 테이블의 내용 해시를 비교합니다. `PGDUET_PG_VERSION=18 test/run.sh`는 `postgres:18`을 쓰고, `PGDUET_PG_VERSION_B`로 노드 B의 버전을 따로 줄 수 있습니다. 해당 버전에서 성립하지 않는 검사는 이유와 함께 건너뛴 것으로 보고합니다. CI는 지원하는 모든 버전과 서로 다른 버전 네 쌍에서 이 묶음을 돌립니다([docs/versions.md](docs/versions.md)).

| 시험 | 시나리오 |
|---|---|
| t00 | init: 사전 점검, 기본 키 없는 테이블 거부, 스키마와 자료 복사, 시퀀스 나누기, 쓰기 권한과 업그레이드 중단·부분 반영, 관리하지 않는 테이블, 노드가 쓰기를 받을 수 있는지 묻는 검사 |
| t01 | 노드마다 다른 행을 씀, 되돌이 없음(유휴 상태에서 튜플 카운터와 WAL이 움직이지 않음) |
| t02 | 단절 중 양쪽에서 같은 행을 갱신함 |
| t03 | 단절 중 양쪽에서 같은 키를 삽입함, 적용 작업자가 한 번도 실패하지 않음 |
| t04 | 삭제 대 갱신 |
| t04b | 충돌 속의 큰(TOAST) 값, 열거형·실수·날짜의 큰 배열 |
| t04c | 같은 키의 삭제(로컬 또는 상대 노드)와 경합하는 로컬 삽입, 한 트랜잭션에 삽입 150,000 건과 삭제 75,000 건 |
| t05 | 삭제 대 삽입, 삭제 뒤 재삽입, 생애, 시간대와 그 밖의 출력 설정, 표식 정리 |
| t06 | 시퀀스: 동시 삽입 4000 건, 중복 번호 없음 |
| t07 | 한 노드의 시계가 한 시간 늦음 |
| t08 | 두 노드에서 같은 키 범위에 무작위 부하, 중간에 단절과 복구, 씨앗을 바꿔 여러 번 |
| t09 | 같은 충돌을 pgduet 없이 기본 논리 복제에서 재현함(어긋나거나 멈춤) |
| t10 | 거부하거나 찾아내는 경우: 키 변경, TRUNCATE, 판 위조, 권한, UNIQUE 충돌과 외래 키 충돌 |
| t11 | 명령줄: status, conflicts, 주입 시도, 한 노드에서만 성공한 ddl, 삭제된 테이블, upgrade, teardown, URI 형식 연결 문자열 |
| t13 | 노드 다시 만들기: 노드 B가 데이터베이스를 잃고, teardown이 주인 잃은 슬롯을 지우고, init이 A에서 B를 다시 설정함 |
| t14 | PostgreSQL 버전: 17·18·19에서 `status`와 사전 점검이 읽는 것, 19의 `wal_level = replica`, 두 버전 사이의 `--copy-schema`, 15에서의 거부와 행 필터가 대안이 못 되는 이유 |

마지막 전체 실행(`RANDOM_RUNS=6 RANDOM_SECS=40 test/run.sh`)에서 **검사 318개가 모두 통과했고 실패는 0개였습니다.** 무작위 부하 시험은 모든 실행에서 수렴했습니다. 40초짜리 6번(씨앗 1001~1006, 노드마다 클라이언트 4, 키 200개, 실행마다 노드당 약 60,000~90,000 트랜잭션)과, 경합을 늘린 40초짜리 5번(씨앗 2001~2005, 노드마다 클라이언트 8, 키 50개, 실행마다 노드당 약 117,000~149,000 트랜잭션)을 돌렸고, 모든 실행의 중간에 단절과 복구를 넣었습니다. 큰 값 처리를 끈 상태에서는 같은 시험이 2번 중 2번 어긋났습니다.

무작위 부하 동안 적용 작업자는 첫 묶음에서 A 115번, B 132번, 둘째 묶음에서 66~68번 실패한 뒤 다시 시작했습니다. 같은 키에 대한 로컬 삽입과 들어온 삽입이 같은 순간에 만나면, 들어온 삽입이 고유 색인에 걸려 작업자가 다시 시도하기 때문입니다. 시험에서는 `wal_retrieve_retry_interval = 1s`로 두었습니다. 기본값인 5초에서는 이런 재시도 한 번마다 복제가 약 5초 늦어집니다.

**실서버 대상 시험은 데이터를 지울 수 있습니다.** 폐기 가능한 테스트 서버 두 대만 사용하세요.
여러 데이터베이스와 복제 슬롯을 삭제하거나 서버 설정과 통신을 바꿀 수 있고,
[일부 시나리오](docs/scenarios.md)는 서버를 재부팅하거나 재구축합니다.
대상과 백업을 확인한 후 해당 시험 명령에만 `PGDUET_MODE=dsn PGDUET_TEST_DISPOSABLE=yes`를
지정합니다(`test/lib.sh` 참고). 운영 CLI에는 이 설정이 필요 없습니다.

이전 버전에서는 "비용 실측"의 가상 머신 두 대에서 구독 비활성화와 방화벽 규칙(`PGDUET_PARTITION=firewall`)으로 각각 단절을 만들어 시험했습니다. 두 방식 모두 **검사 277개가 통과했고 실패는 0개였습니다**(`RANDOM_RUNS=6 RANDOM_SECS=40 SKEW_RUNS=10`. t12는 Docker가 필요해 건너뛰었습니다). 무작위 부하 시험은 각각 6번 모두 수렴했습니다(실행마다 노드 1 약 33,000, 노드 2 약 11,000 트랜잭션). 위의 컨테이너 결과는 가상 머신 실행에서 비롯된 수정(7.13 수정, 구독 연결 타임아웃) 전의 것입니다.

실제 서버 두 대에서만 도는 스크립트는 다음과 같습니다.

| 스크립트 | 하는 일 |
|---|---|
| `test/bench.sh` | 노드 A에 `pgbench -N`: 복제 없음, 기본 논리 복제, pgduet |
| `test/load.sh` | 두 노드에 동시에 부하: 클라이언트 4~32, 쓰기 조합 두 가지, TPS, 지연 백분위, 복제 밀림 |
| `test/soak.sh` | 긴 실행(기본 65분)과 단절 두 번, 매분 메모리·디스크·WAL·삭제 표식 기록 |
| `test/scenarios.sh` | 장애: PostgreSQL 강제 종료, 기계 재부팅, 긴 단절, 슬롯 상실, 대량 충돌, 부하 중 DDL, 크고 긴 트랜잭션, 시계 어긋남, 노드 삭제([docs/scenarios.md](docs/scenarios.md)) |

## root 권한 없이 쓰기

pgduet은 데이터베이스 슈퍼유저 없이, 그리고 호스트와 컨테이너의 root 없이 동작합니다. 자세한 내용과 근거는 [docs/unprivileged.md](docs/unprivileged.md)에 있습니다.

**데이터베이스 역할.** 슈퍼유저가 각 노드에서 [`sql/grants.sql`](sql/grants.sql)을 한 번 실행합니다. 그 뒤에는 슈퍼유저가 아닌 역할이 `init`부터 `teardown`까지 모든 일을 할 수 있습니다. 이 역할에는 다음 권한이 필요합니다.

- `LOGIN`과 `REPLICATION` 속성이 필요합니다. 상대 노드가 이 역할로 접속해 변경을 받아 가기 때문입니다.
- `pg_create_subscription`의 권한과 데이터베이스에 대한 `CREATE` 권한이 필요합니다.
- 관리할 테이블을 이 역할이 소유하거나, 테이블을 소유한 역할의 구성원이어야 합니다.

`pgduet init`은 이 조건을 먼저 점검합니다. 빠진 것이 있으면 실행해야 할 `GRANT`, `ALTER ROLE`, `ALTER TABLE ... OWNER TO` 문장을 그대로 보여 주고, 아무것도 바꾸지 않은 채 멈춥니다. PostgreSQL 16은 슈퍼유저가 아닌 역할이 소유한 구독에 대해 비밀번호를 **연결 문자열 안에** 넣도록 요구합니다. 그러므로 `PGDUET_A_PEER_DSN`과 `PGDUET_B_PEER_DSN`에는 `password=...`가 들어가야 하고(본인만 읽을 수 있는 `pgduet.conf`에 두십시오), 상대 노드는 그 연결을 비밀번호로 인증해야 합니다(`trust`가 아니라 `scram-sha-256`). 슈퍼유저가 여전히 맡아야 하는 일은 `wal_level` 같은 서버 설정, `pg_hba.conf`, 역할 생성, 그리고 노드 사이의 비밀번호 없는 인증서 인증입니다.

**컨테이너.** 서버는 이미지의 `postgres` 사용자(UID 999)로 실행되고, `--cap-drop ALL`과 `no-new-privileges`가 걸리며, 데이터는 이름 있는 볼륨에 두고, 포트는 1024 이상을 씁니다. CLI에도 root가 필요하지 않습니다. 같은 이미지에 이미 `psql`이 있으므로 일회용 컨테이너 안에서 CLI를 실행할 수 있습니다.

- [examples/compose](examples/compose/)는 Docker Compose 예입니다. rootless Docker에서도 동작하도록 만들었고, 두 노드를 한 호스트에 두는 경우와 노드마다 호스트를 따로 두는 경우를 담았습니다. Docker로 시험했습니다.
- [examples/podman](examples/podman/)은 Quadlet(systemd 사용자 단위)을 쓰는 rootless Podman 예이며, rootless에서 생기는 함정(UID 매핑, `:z`/`:U`, 1024 미만 포트, `loginctl enable-linger`, 컨테이너 사이 통신)을 정리했습니다. Podman에서는 아직 실행하지 않았고, 검증 절차는 [VERIFY.md](examples/podman/VERIFY.md)에 있습니다.

`test/t12_unprivileged.sh`가 이 조건(UID 999, capability 없음, 슈퍼유저가 아닌 역할)으로 전체 과정을 시험합니다.

## 보안

[SECURITY.md](SECURITY.md)를 보십시오. 요약하면, 식별자는 `format('%I')`로, 값은 `%L`이나 psql 변수로 SQL에 들어갑니다. 응용 프로그램 역할은 판이나 삭제 표식을 위조할 수 없습니다. 충돌 기록은 행 전체를 보관하며 복제되지 않습니다.

## 기여

[CONTRIBUTING.md](CONTRIBUTING.md)를 보십시오.

## 관련 프로젝트

서비스 노드는 두 대입니다. 자동 승격은 없습니다. 쓰기 역할을 바꿀 때는 기존 쓰기 경로가 차단됐는지 먼저 확인하세요.

[두 VM 시험 결과](test/results/operations.md) · [두 VM에서 앱 쓰기 권한 전환](test/results/application-writer.md#한국어)

[백업 복원 실험](https://fjvbn2003.github.io/duet-lab/recovery.html?engine=postgres&lang=ko) · [기존 방식과 비교](https://fjvbn2003.github.io/duet-lab/compare.html?tool=pgduet&lang=ko) · [도구 안내](https://fjvbn2003.github.io/duet-lab/tools.html?tool=pgduet&lang=ko) · [복구 사례 12개](https://fjvbn2003.github.io/duet-lab/cases/ko/)

같은 시리즈의 두 노드 도구: [mariaduet](https://github.com/fjvbn2003/mariaduet/blob/main/README.ko.md) (MariaDB) · [valkeyduet](https://github.com/fjvbn2003/valkeyduet/blob/main/README.ko.md) (Valkey) · [clickduet](https://github.com/fjvbn2003/clickduet/blob/main/README.ko.md) (ClickHouse) · [etcdduet](https://github.com/fjvbn2003/etcdduet/blob/main/README.ko.md) (etcd) · [weedduet](https://github.com/fjvbn2003/weedduet/blob/main/README.ko.md) (SeaweedFS) · [sqliteduet](https://github.com/fjvbn2003/sqliteduet/blob/main/README.ko.md) (SQLite) · [couchduet](https://github.com/fjvbn2003/couchduet/blob/main/README.ko.md) (CouchDB) · [natsduet](https://github.com/fjvbn2003/natsduet/blob/main/README.ko.md) (NATS JetStream) · [s3duet](https://github.com/fjvbn2003/s3duet/blob/main/README.ko.md) (S3) · [ociduet](https://github.com/fjvbn2003/ociduet/blob/main/README.ko.md) (OCI 이미지) · [gitduet](https://github.com/fjvbn2003/gitduet/blob/main/README.ko.md) (Git). [Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)에서 전체 도구를 비교하고 오프라인 묶음을 받을 수 있습니다.

[문제 제보와 시험 결과 공유](https://github.com/fjvbn2003/pgduet/issues/new/choose) · [브랜치 전략](BRANCHING.md#한국어) · [비공개 보안 제보](SECURITY.md)
