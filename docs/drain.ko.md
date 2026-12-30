[pgduet](../README.ko.md) / [쓰기 노드 전환](operations.ko.md#애플리케이션-쓰기-노드-한-곳만-허용) / [English](drain.md)

# 쓰기 권한을 회수했는데 주문이 하나 늘었다

A와 B에 주문이 한 건씩 보입니다. 같은 주문입니다. A에서 앱이 2번을 입력한 뒤
아직 `COMMIT`을 보내지 않았습니다. 다른 연결로 조회하면 1번만 보입니다.

여기서 관리자가 A의 쓰기 권한을 회수했습니다. B에는 처음부터 권한이 없었습니다.
새 연결에서 3번을 넣으면 양쪽 모두 `42501`로 거절합니다. `--writer none`도 통과합니다.

**이때 앱이 원래 연결에서 `COMMIT`을 보내면 어떻게 될까요?**

![권한 회수 뒤에도 2번은 커밋됐다. A에 앱 연결이 남은 1·2·4단계는 보류, 3·5단계는 통과했다.](drain.ko.svg)

2번은 A에 저장됐고 B에도 복제됐습니다. 쓰기 권한을 회수하기 전에 앱이 이미
`INSERT`를 마쳤기 때문입니다. 그 연결은 커밋 뒤에도 열려 있었습니다.

그림에서 3번과 4번 줄을 비교해 보세요. 주문도 권한도 그대로입니다. 앱이 같은
계정으로 다시 접속했을 뿐입니다. 직전의 통과 기록으로 쓰기를 재개하면 안 됩니다.

## 당직 중이라면

1. 새 요청과 재접속부터 막으세요. 프록시를 거치지 않는 연결, 배치 작업,
   커넥션 풀도 확인합니다. 두 서버 중 하나라도 확인할 수 없으면 전환을 멈춥니다.
2. 앱 담당자와 진행 중인 주문을 확인합니다. 기존 거래를 어떻게 끝낼지는
   요청 기록과 결제 내역을 보고 정합니다. 권한 회수 뒤에는 앱의 **실제 로그인 이름**을
   넣어 양쪽을 다시 점검하세요. 점검용 연결에는 [별도 계정](operations.ko.md#점검-전용-계정)을 씁니다.

   ```sh
   bin/pgduet check --app-role orders_app --writer none --check-drain --json
   ```

3. 종료 코드와 JSON을 함께 확인하세요. 명령줄과 시각도 남겨 두세요.
   두 방식 모두 성공하면 `reasons`가 비어 있어 출력만 보고는 어떤 검사를 했는지 알 수 없습니다.

| 결과 | 다음에 확인할 것 |
| --- | --- |
| `a_app_sessions` | A에 해당 계정의 연결이 남았습니다. 일하지 않는 연결도 셉니다. 풀이 다시 여는지 확인하세요. |
| `b_prepared_transactions` | B의 이 DB에 2단계 커밋을 기다리는 거래가 있습니다. 다른 계정의 거래도 포함합니다. 트랜잭션 관리자와 처리 기록을 확인하세요. |
| `a_drain_check` | A에서 권한과 연결 정보를 끝까지 확인하지 못했습니다. 점검 계정의 조회 권한, 대상 DB와 노드 번호를 확인하세요. |
| 그 밖의 오류, 무응답 또는 읽을 수 없는 출력 | 경로를 닫아 두고 [점검 결과](operations.ko.md)를 확인하세요. |
| 종료 코드 0, `healthy: true` | 양쪽을 조회할 당시 조건을 만족했습니다. 재접속 차단을 유지한 채 주문을 대조하세요. |

`a_`와 `b_`는 해당 노드를 가리킵니다. 이 명령은 연결을 끊거나 거래를 끝내지 않습니다.
준비된 거래를 임의로 커밋하거나 취소하면 외부 결제 기록과 달라질 수 있습니다.

앱 계정으로 양쪽에서 쓰기가 거절되는지 확인했다면 그 시험 연결도 닫으세요.
점검을 다시 실행하고, 데이터 조회 권한이 있는 계정으로 `bin/pgduet verify --wait 60 --fk`를
실행하세요. 사본이 같아도 앱이 성공을 알린 주문이 두 곳에서 함께 빠질 수 있습니다.
[응답을 보낸 주문 번호](routing.ko.md)까지 확인한 뒤 운영자가 [다음 단계](operations.ko.md#애플리케이션-쓰기-노드-한-곳만-허용)를 결정합니다.

## 연결이 몇 개 남았는지 보려면

양쪽의 **대상 DB**에서 따로 실행합니다. `orders_app`을 실제 로그인 이름으로
바꾸세요. 새 점검용 연결에서 실행하면 이전 트랜잭션이 읽은 통계를 재사용하지 않습니다.

```sql
SELECT (SELECT count(*) FROM pg_catalog.pg_stat_activity
        WHERE datname = current_database() AND usesysid = app.oid) AS app_sessions,
       (SELECT count(*) FROM pg_catalog.pg_prepared_xacts
        WHERE database = current_database()) AS prepared_transactions
FROM pg_catalog.pg_roles AS app
WHERE app.rolname = 'orders_app' AND app.rolcanlogin
  AND EXISTS (SELECT FROM pg_catalog.pg_stat_activity
              WHERE pid = pg_backend_pid() AND datname = current_database());
```

이 예제에서 A의 첫 결과는 `1 | 0`, B는 `0 | 0`입니다. 첫 열에는 쉬고 있는
연결도 들어갑니다. 쿼리가 실패하거나 한 행도 나오지 않으면 점검할 수 없는 상태입니다.
`0 | 0`을 받아도 쓰기 권한과 복제 상태는 따로 확인해야 합니다.

## 검사에서 빠지는 것

`--check-drain`은 양쪽을 보는 `--app-role … --writer none`에만 붙일 수 있습니다.
각 DB에서 [현재 접속](https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW)과
[준비된 거래](https://www.postgresql.org/docs/current/view-pg-prepared-xacts.html)를 조회합니다.
다른 계정으로 로그인한 뒤 `SET ROLE`을 쓴 세션, 다른 DB의 작업, 조회 직후에 들어온
연결은 이 계정의 연결 수로 확인할 수 없습니다. A와 B를 읽는 시각도 다릅니다.
`serve`와 `check --node`는 이 추가 검사를 수행하지 않습니다.

## 같은 순서로 해 보기

[Duet Lab의 주문 실험](https://github.com/fjvbn2003/duet-lab/blob/main/examples/approved_route/README.ko.md#권한-회수-뒤에-커밋하기)은
로컬 Docker에서 임시 DB 두 개를 만듭니다. 1번을 복제한 뒤 2번을 입력하고,
다섯 단계마다 새 연결에서 3번을 시도합니다. [측정값](../test/results/check-drain.json)에서
`visible_orders`는 **다른 연결**에서 읽은 번호입니다. 2번을 입력한 연결에는 처음부터 1번과 2번이 모두 보였습니다.

Docker에서 실행한 두 버전의 결과를 서로 다른 물리 호스트의 KubeVirt VM 두 대에서
다시 확인했습니다. VM마다 DB 하나를 띄우고 WireGuard로 연결했습니다.
`local`은 Docker에서, `two_guests`는 두 VM에서 얻은 기록입니다. 같은 번호의
`result`와 `local`을 비교해 보세요. VM 기록의 `image`는 요청한 이미지의
다이제스트입니다. 다른 플랫폼에서는 Docker가 표시하는 로컬 ID가 다를 수 있습니다.

[회귀 시험](../test/t00_writer.sh)에서는 A의 열린 거래를 롤백하는 경우도 다룹니다.
B에서는 다른 계정으로 거래를 준비하고 접속을 끊어도 검사가 멈추는지 확인합니다.
운영 DB의 설정을 바꿀 필요는 없습니다.
