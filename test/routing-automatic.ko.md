# 시험 기록에서 A 대신 B가 응답한 이유

[English](routing-automatic.md) · [운영자 승인 경로](../docs/routing.ko.md#haproxy)

> **격리된 재현 시험 전용입니다.** [이전 설정](routing-automatic.cfg)은 사람이 확인하기 전에
> 다른 서버로 요청을 옮깁니다. 아래 내용은 `test/routing.sh haproxy`의 동작과 당시의
> 소켓 명령을 설명합니다. 운영 서비스에 적용하지 마세요.

- 처음에는 `pgduet_a`가 클라이언트를 받습니다. A가 실패하면 `pgduet_b`가 받습니다. 어느
  노드를 쓰는지는 stick table에 남으므로 **A가 돌아와도 클라이언트는 B에 머뭅니다.** 이 표
  없이 `backup`만 쓰면 A가 돌아오는 즉시 새 클라이언트가 A로 가고, 그때 B에는 아직 세션이
  열려 있습니다.
- **HAProxy를 다시 시작하거나 설정을 다시 읽으면 이 표가 사라집니다.** 그때 클라이언트가
  B에 있다면 먼저 B 줄의 `backup`을 A 줄로 옮기세요. 그러지 않으면 새 클라이언트가 A로
  갑니다.
- `on-marked-down shutdown-sessions`는 실패한 노드로 열린 세션을 끊어서, 그 노드에 계속 쓰는
  클라이언트가 남지 않게 합니다.
- `fall`은 2 이상으로 두세요. 조회 하나가 실패하면 잠깐 503이 나옵니다. `fall 1`이면
  그것만으로 모든 클라이언트가 옮겨 갑니다.
- 데이터베이스가 정상이어도 `serve`가 응답하지 않으면 HAProxy는 그 노드를 뺍니다. systemd
  유닛은 `serve`가 비정상 종료하면 1초 뒤에 다시 시작하므로 다음 검사 전에 돌아옵니다. 더
  오래 멈춰야 한다면 먼저 [노드 다시 만들기](#노드-다시-만들기)처럼 그 노드에
  `disable health`를 보내세요.
- `option redispatch`를 넣지 마세요. 첫 번째 노드가 실패로 판정되기 전에 클라이언트를 다른
  노드로 보냅니다.
- 두 노드가 모두 200이 아니면 새 연결은 거부됩니다.
- PostgreSQL에는 로드 밸런서의 주소가 클라이언트 주소로 보입니다. `pg_hba.conf`에서 이
  주소를 허용하세요.
- 애플리케이션이 있는 장비나, 애플리케이션만 닿을 수 있는 주소에서 받으세요.

다른 로드 밸런서를 쓴다면 세 가지를 똑같이 해야 합니다. 한 노드만 쓰고, 다른 노드가 돌아와도
쓰던 노드를 유지하고, 실패한 노드로 열린 세션을 끊어야 합니다.

### 계획해서 옮기기

장애 뒤에 A로 되돌아갈 때도 이 절차를 씁니다. 복제가 정상인지 확인하고, 두 노드가 서로의
변경을 모두 받을 때까지 기다립니다. 충돌 없이 옮기려면 `wait` 전에 애플리케이션의 쓰기를
멈추세요.

```sh
bin/pgduet check
bin/pgduet wait --timeout 60
echo "set server pgduet_writer/pgduet_b state maint" | sudo socat stdio /run/haproxy/pgduet.sock
echo "set server pgduet_writer/pgduet_b state ready" | sudo socat stdio /run/haproxy/pgduet.sock
```

`maint` 명령은 B로 열린 세션을 끊고 클라이언트를 A로 보냅니다. 클라이언트가 A에 도착한 뒤에
`ready` 명령을 보내세요. 그 뒤에도 클라이언트는 A에 머뭅니다.

### 노드 다시 만들기

이 예시는 A를 원본으로 남기고 B를 다시 만드는 경우입니다. A가 최신인지 확실하지
않으면 두 노드의 쓰기를 막고 먼저 앱이 성공으로 응답한 주문부터 대조하세요.

**B로 가는 연결을 끊습니다.** A에서 새 연결과 쓰기가 되는지 확인한 뒤 아래
명령을 한 줄씩 실행하세요. 두 번째 명령을 실행하면 HAProxy가 A의 장애를 감지하지
못합니다. 작업이 끝날 때까지 별도로 A를 지켜봐야 합니다.

```sh
echo "set server pgduet_writer/pgduet_b state maint" | sudo socat stdio /run/haproxy/pgduet.sock
echo "disable health pgduet_writer/pgduet_a" | sudo socat stdio /run/haproxy/pgduet.sock
```

이제 [B를 다시 만듭니다](../README.ko.md#노드-다시-만들기). `teardown --yes --purge`가
실패하거나 [check-teardown.sql](../sql/check-teardown.sql) 결과에 `f`가 하나라도
있으면 B를 비우지 마세요. 구독이 사라진 동안 양쪽 `/writer`가 503을 반환합니다.

**데이터와 접근 권한을 따로 확인합니다.** 복사가 끝나면 `verify`로 두 사본을
비교하세요. `--purge`로 사라진 [점검 계정 권한](../docs/operations.ko.md#점검-전용-계정)도
두 노드에서 복구합니다. 다음은 두 노드 모두 앱 쓰기를 허용하는 예제의 확인 명령입니다.
각 요청에서 `yes`가 나오는지 보세요.

```sh
curl -fsS http://192.0.2.11:8432/writer
curl -fsS http://192.0.2.12:8432/writer
```

`local_unavailable`이면 점검 계정의 접속과 조회 권한부터 확인하세요.
[A에만 쓰는 구성](../docs/routing.ko.md#쓰기-애플리케이션이-하나일-때)에서는 B의 `503`과 `writer_missing`이
정상일 수 있습니다. 두 노드에서 `yes`를 받으려고 B에 쓰기 권한을 주지 마세요.
`check --app-role orders_app --writer a`와 실제 앱 계정으로 확인하고 B는 `maint`로 둡니다.

**A의 상태 검사를 다시 켭니다.** 실행한 뒤 HAProxy에서 A가 `UP`인지 확인하세요.

```sh
echo "enable health pgduet_writer/pgduet_a" | sudo socat stdio /run/haproxy/pgduet.sock
```

다음 명령은 두 노드에 쓰기를 허용하고 운영자가 B로 연결해도 된다고 판단했을 때만
실행합니다. A에만 쓰는 경우에는 이 줄을 건너뛰세요.

```sh
echo "set server pgduet_writer/pgduet_b state ready" | sudo socat stdio /run/haproxy/pgduet.sock
```
