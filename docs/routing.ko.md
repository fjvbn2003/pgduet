# 클라이언트를 한 노드로 보내기

[English](routing.md) · [쓰기 노드 한 곳만 허용](operations.ko.md#애플리케이션-쓰기-노드-한-곳만-허용) · [모니터링](operations.ko.md) · [처음으로](../README.ko.md)

pgduet의 두 노드는 모두 쓰기를 받습니다. 그래도 애플리케이션은 한 번에 한 노드만
쓰는 편이 안전합니다. 두 세션이 양쪽 노드에서 같은 행을 바꾸면 한쪽 변경이 사라지기
때문입니다. `pgduet serve`는 노드 한 대의 상태를 HTTP로 알려 줍니다. 로드 밸런서는
이 응답을 보고 모든 클라이언트를 한 노드에 두었다가, 그 노드를 쓸 수 없을 때만 다른
노드로 옮깁니다. `serve`는 읽기만 합니다. 권한, 설정, 행을 바꾸지 않습니다.

## 사용하기 전에

> - **라우팅은 격리가 아닙니다.** 503은 로드 밸런서가 새 연결을 보내지 않게 할
>   뿐입니다. 서버 주소를 아는 클라이언트는 여전히 직접 쓸 수 있고, 두 노드는 계속
>   쓰기를 받습니다.
> - **평소에는 두 노드가 모두 200을 답합니다.** 오류가 아닙니다. 어느 노드를 쓸지는
>   로드 밸런서가 정하고 유지해야 합니다. [HAProxy 예제](#haproxy)가 그렇게 합니다.
>   라운드 로빈은 쓰지 마세요.
> - **노드를 옮기면 데이터를 잃을 수 있습니다.** [옮길 때 잃을 수 있는
>   것](#옮길-때-잃을-수-있는-것)을 먼저 읽으세요. 받아들일 수 없다면
>   [`--app-role`](#쓰기-애플리케이션이-하나일-때)을 사용해 사람이 직접 옮기세요.
> - 로드 밸런서가 두 대면 각자 판단합니다. 한 대만 첫 번째 노드에 닿지 못하면
>   클라이언트가 두 노드에 동시에 쓰게 됩니다.

## 실행하기

노드마다 하나씩, 그 노드의 서버에서 실행합니다. 이 서버에는 Python 3이
필요합니다. 3.6 이상을 대상으로 만들었고 3.9와 3.12에서 실행해 보았습니다. pgduet의 다른
명령에는 Python이 필요하지 않습니다.

```sh
bin/pgduet --config pgduet.conf serve --node a                              # 127.0.0.1:8432 에서 응답
bin/pgduet --config pgduet.conf serve --node a --listen 192.0.2.11:8432     # 로드 밸런서가 다른 장비에 있을 때
curl -i http://127.0.0.1:8432/writer
```

로그인과 TLS가 없습니다. 이 포트에 닿는 사람은 누구나 상태를 볼 수 있습니다. 루프백이나
사설 주소를 쓰고 방화벽에서 로드 밸런서만 허용하세요. 다른 누군가가 연결 64개를 계속 열어
두면 로드 밸런서의 검사가 들어오지 못해서 그 노드는 실패로 판정됩니다. IPv6 주소는
`--listen '[::1]:8432'`처럼 대괄호로 묶습니다.

| 경로 | 200을 답하는 조건 | 그 밖에는 |
| --- | --- | --- |
| `/writer` | 최근에 응답했고, `--node`로 지정한 노드가 맞으며, 복구 중이거나 기본 읽기 전용이 아니고, 데이터 복사가 끝난 노드입니다. `--app-role`을 지정하면 그 계정이 이 노드에 쓸 수 있어야 합니다. | 503 |
| `/health` | 두 노드가 `pgduet check`와 같은 검사를 통과합니다. 경보용이며 라우팅에는 쓰지 않습니다. | 503 |
| `/state` | 항상 답합니다. 두 결과, 모든 원인, 응답이 지난 시간, 지연을 담은 JSON입니다. | |

`GET`, `HEAD`, `OPTIONS`의 상태 코드는 같습니다. 다른 경로는 404, 다른 메서드는 405, 8 KiB를
넘는 요청은 431, 5초 넘게 걸리는 요청은 408입니다. 동시에 64개까지 연결을 받고, 넘는 연결은
바로 닫습니다.

**복제가 고장 나도 `/writer`는 바뀌지 않습니다.** 링크가 끊기면 두 노드가 모두 그 사실을
봅니다. 이때 양쪽이 503을 답하면, 이중화만 잃은 상태가 서비스 중단으로 커집니다. 복제
고장은 `/health`나 [`check`](operations.ko.md#복제가-정상인지-확인하기)로 경보를 받으세요.

503의 원인은 본문과 `/state`에 나옵니다.

| 원인 | 의미 |
| --- | --- |
| `local_unavailable` | 이 노드에 대한 마지막 조회가 실패했습니다. 실패한 조회는 곧바로 한 번 다시 합니다. |
| `local_stale` | `--stale-after` 안에 끝난 조회가 없습니다. |
| `in_recovery` | 서버가 스탠바이이거나 아직 복구 중입니다. |
| `read_only` | 조회 계정에 `default_transaction_read_only`가 켜져 있습니다. 켜져 있는 동안에는 상대의 변경도 적용하지 못하므로, 클라이언트를 내보내는 용도로 쓰지 마세요. |
| `node_identity` | 연결 문자열이 상대 노드로 이어집니다. |
| `not_set_up` | 데이터베이스에 pgduet 스키마나 구독이 없습니다. [다시 만드는](#노드-다시-만들기) 중인 빈 노드가 이렇게 보입니다. |
| `copying` | 상대에게서 아직 복사 중인 테이블이 있습니다. |
| `writer_missing` | `--app-role`을 지정했을 때, 이 노드의 관리 대상 테이블 가운데 그 계정이 쓸 수 없는 것이 있습니다. |
| `role_unavailable` | `--app-role`을 지정했을 때, 그 계정이 이 노드에 없거나 로그인할 수 없습니다. |

`/health`는 `check`의 원인 이름을 그대로 씁니다. 최근 결과가 없으면 `check_failed`나
`check_stale`입니다.

| 옵션 | 기본값 | |
| --- | --- | --- |
| `--node a\|b` | 필수 | 어느 노드에 대해 답할지 정합니다. |
| `--listen HOST:PORT` | `127.0.0.1:8432` | |
| `--interval S` | 2 | 조회 간격(초)입니다. |
| `--stale-after S` | 10 | 이보다 오래된 응답은 없는 것으로 봅니다. `--interval`의 두 배 이상이면서 `--interval`보다 1초 이상 길어야 하고, 최대 300입니다. 조회는 연결에 5초, 쿼리마다 5초까지 걸릴 수 있고 `/health`용 조회는 3초까지입니다. 값을 줄이면 이 제한도 짧아집니다. |
| `--app-role NAME` | 사용 안 함 | [쓰기 애플리케이션이 하나일 때](#쓰기-애플리케이션이-하나일-때)를 보세요. |
| `--max-lag-bytes N` | 제한 없음 | `/health`에만 적용합니다. |

HTTP 요청은 마지막 결과만 읽고 새 조회를 시작하지 않습니다. `/writer`가 쓰는 조회는
`pgduet check --node a` 명령으로도 실행할 수 있습니다. 종료 코드는 0 또는 1입니다.

### 조회에 쓰는 계정

`serve`에는 pgduet을 설치한 계정이 아니라 [점검 전용
계정](operations.ko.md#점검-전용-계정)을 주세요. 애플리케이션이 연결을 모두 차지하면 일반
계정으로는 조회도 연결할 수 없어서, 멀쩡한 노드가 503을 답합니다. 이 계정이 쓸 연결을 따로
남겨 두세요. PostgreSQL 16 이상에서 가능하고, `reserved_connections`는 재시작해야
적용됩니다.

```sql
ALTER SYSTEM SET reserved_connections = 3;
GRANT pg_use_reserved_connections TO orders_monitor;   -- serve 가 로그인하는 계정
```

`PGDUET_PSQL`이 컨테이너 안에서 `psql`을 실행한다면, 멈춘 클라이언트는 `serve`가 포기한 뒤에도
컨테이너에 남습니다. 안쪽에도 제한 시간을 두세요.
`docker exec -i -e PGCONNECT_TIMEOUT db timeout 12 psql`처럼 씁니다.

### 알아채지 못하는 것

- 디스크가 가득 찬 상태, `--app-role` 없이 실행했을 때의 권한 부족, `synchronous_commit`이
  스탠바이를 기다리는 상태, 잠금은 알 수 없습니다. 조회는 아무것도 쓰지 않기 때문입니다.
- 애플리케이션 계정에만 적용한 읽기 전용 설정도 보이지 않습니다.
- `serve`의 계정이 쓸 연결을 따로 남겨 두었다면, 애플리케이션이 쓸 연결이 바닥난 것은 알 수
  없습니다.
- 서로 다르거나 아직 도착하지 않은 행은 확인하지 않습니다. 돌아온 노드는 데이터베이스가
  연결을 받으면 밀린 변경을 다 받기 전에도 200을 답합니다.
- `serve`가 도는 서버 자체가 일시 정지되었다면 그 사이 시계가 멈출 수 있습니다. 다음 조회가
  끝날 때까지 오래된 응답이 최근 응답처럼 보입니다. 이 경우는 시험하지 않았습니다.

## 옮길 때 잃을 수 있는 것

A를 쓸 수 없어서 클라이언트가 B로 옮겨 간 경우입니다.

- **A가 커밋했지만 보내지 못한 쓰기는 B에 없습니다.** A가 데이터를 가지고 돌아오면
  도착합니다. A를 잃으면 함께 사라집니다. 복제가 이미 고장 나 있었다면 고장 난 뒤의 모든
  쓰기가 여기에 해당하고, 그래도 로드 밸런서는 클라이언트를 옮깁니다. 이를 원하지 않으면
  `/health`가 고장을 알리는 동안 B를 점검 상태로 두세요([명령](#계획해서-옮기기)).
- **양쪽에서 바뀐 행은 한 버전만 남습니다.** A의 마지막 변경이 도착하지 않은 행을 B가
  바꾸면, A가 돌아왔을 때 더 새로운 버전이 이깁니다. 나머지는 [충돌
  로그](../README.ko.md#충돌-규칙)에 남습니다. 카운터나 잔액은 오류 없이 틀린 값이 될 수
  있습니다.
- **한쪽에서 지우고 다른 쪽에서 바꾼 행은 지워집니다.**
- **기본 키가 아닌 UNIQUE 제약에 양쪽이 같은 값을 넣었다면 복제가 멈출 수 있습니다.**
- 진행 중이던 커밋은 결과를 알 수 없습니다. 클라이언트가 확인해야 합니다.
- 너무 일찍 되돌아가면 같은 일이 반대 방향으로 반복되고, A에 연결한 세션은 오래된 행을
  읽습니다. 그래서 아래 예제는 스스로 되돌아가지 않습니다.

옮긴 뒤에는 복제가 정상으로 돌아왔을 때 `pgduet conflicts --since '1 day'`를 확인하세요.

## systemd 사용자 유닛으로 실행하기

[pgduet-serve.service](../examples/routing/pgduet-serve.service)를
`~/.config/systemd/user/`에 복사하고 실제 경로, 노드, 주소로 고칩니다. 설정 파일에는 두
노드의 연결 문자열을 넣습니다. 비밀번호는 `~/.pgpass`에 두세요.

```ini
[Unit]
Description=pgduet checks of node A for a load balancer
StartLimitIntervalSec=0

[Service]
ExecStart=/bin/bash %h/pgduet/bin/pgduet --config %h/.config/pgduet.conf serve --node a --listen 192.0.2.11:8432
Restart=on-failure
RestartSec=1

[Install]
WantedBy=default.target
```

```sh
systemctl --user daemon-reload
systemctl --user enable --now pgduet-serve
loginctl enable-linger "$USER"
journalctl --user -u pgduet-serve     # 응답이 바뀔 때마다 한 줄
```

## HAProxy

파일은 [haproxy.cfg](../examples/routing/haproxy.cfg)에 있습니다.

```text
global
    maxconn 4096
    stats socket /run/haproxy/pgduet.sock mode 600 level admin

defaults
    mode tcp
    timeout connect 3s
    timeout check 3s
    timeout client 1h
    timeout server 1h

frontend pgduet
    bind 127.0.0.1:6432
    default_backend pgduet_writer

# All clients use one node. They move when it fails and stay there when it returns.
backend pgduet_writer
    # One entry: the node in use. The size is above maxconn, so that it is never dropped.
    stick-table type integer size 10k
    stick on int(1)
    option httpchk GET /writer
    http-check expect status 200
    default-server check port 8432 inter 2s downinter 1s fall 2 rise 2 on-marked-down shutdown-sessions
    server pgduet_a 192.0.2.11:5432
    server pgduet_b 192.0.2.12:5432 backup
```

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

`pgduet teardown`은 두 노드의 구독을 모두 지웁니다. 그래서 `init`이 끝날 때까지 **두 노드가
모두 503을 답합니다.** [B를 다시 만들기](../README.ko.md#노드-다시-만들기) 전에, 검사 결과와
상관없이 클라이언트를 A에 두라고 HAProxy에 알리세요.

```sh
echo "set server pgduet_writer/pgduet_b state maint" | sudo socat stdio /run/haproxy/pgduet.sock
echo "disable health pgduet_writer/pgduet_a" | sudo socat stdio /run/haproxy/pgduet.sock
# README 의 절차대로 teardown, B 비우기, init, verify 를 실행합니다
# 두 노드에서 점검 계정에 pgduet 스키마 권한을 다시 줍니다
curl http://192.0.2.11:8432/writer      # 둘 다 yes 일 때만 다음으로 넘어갑니다
curl http://192.0.2.12:8432/writer
echo "enable health pgduet_writer/pgduet_a" | sudo socat stdio /run/haproxy/pgduet.sock
echo "set server pgduet_writer/pgduet_b state ready" | sudo socat stdio /run/haproxy/pgduet.sock
```

검사를 끈 동안에는 A가 멈춰도 HAProxy가 알아채지 못합니다. `teardown --purge`는 [점검
계정](operations.ko.md#점검-전용-계정)의 권한도 지웁니다. 권한을 다시 주지 않으면 두 노드의
`/writer`가 계속 503(`local_unavailable`)이고, 그 상태에서 `enable health`를 보내면 A가 빠집니다.

## 쓰기 애플리케이션이 하나일 때

[한쪽 노드에만 쓰기 권한을 주는 구성](operations.ko.md#애플리케이션-쓰기-노드-한-곳만-허용)에서는 두 `serve`를 `--app-role`과
애플리케이션의 로그인 계정으로 시작합니다.

```sh
bin/pgduet --config pgduet.conf serve --node a --app-role orders_app
```

이때 `/writer`는 그 계정이 모든 관리 대상 테이블에 쓸 수 있는 노드에서만 200입니다.
클라이언트는 권한을 따라갑니다. A에서 권한을 회수하고, 기다렸다가, B에 권한을 주면 됩니다.
A가 멈추면 사람이 B에 권한을 줄 때까지 어느 노드도 200을 답하지 않습니다. 옮길 때도 되돌아갈
때도 저절로 일어나는 일은 없습니다. `/writer`는 권한이 지나치게 넓은지는 보지 않습니다. 그
검사는 `check --app-role orders_app --writer a`로 하세요.

**새 관리 대상 테이블에 권한이 없으면 그 노드가 503이 되고** 열려 있던 세션도 끊깁니다. 새
테이블이 처음부터 권한을 갖게 하세요. 애플리케이션이 쓰는 노드에서 `pgduet ddl`을 실행하는
계정으로 아래 문장을 실행하고, 다른 권한을 옮길 때 함께 옮기세요.

```sql
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO orders_app;
```

## 시험한 범위

`test/routing.sh`는 PostgreSQL 컨테이너 두 개와 기본 간격으로 실행한 `serve` 두 개를 띄웁니다.
클라이언트용 네트워크와 복제용 네트워크는 따로 둡니다. 정상 상태, 끊긴 링크, 정지한 노드와
멈춘 노드, 두 경우의 복귀, 읽기 전용 노드, 남은 연결이 없는 노드, 권한 변경, 노드 다시 만들기,
스탠바이를 확인합니다. 아래 표는 arm64 장비 한 대의 Docker 29.7.2에서 PostgreSQL 16.16과
19.0으로 한 번씩 실행한 결과입니다
([로그](../test/results/routing-arm64-docker.log),
[19 로그](../test/results/routing-arm64-docker-pg19.log)).

| 사건 | `/writer`가 바뀌기까지, 16 | 19 |
| --- | --- | --- |
| 복제 링크를 끊음 | 바뀌지 않음(`/health`는 8.7초 뒤 503) | 바뀌지 않음(8.8초) |
| A를 정지, `docker stop`이 끝난 때부터 | 0.4초 | 0.5초 |
| `docker pause`로 A를 멈춤 | 5.6초 | 5.6초 |

- 변화는 다음 조회 때 드러나므로, 걸린 시간은 사건이 조회 간격의 어디에서 일어났는지에 따라
  달라집니다. 기본 옵션에서 응답 없이 멈춘 서버를 알아채는 데는 최대 7초가 걸립니다. 다음
  조회까지 2초, 연결 제한 시간 5초입니다. 조회 도중에 멈췄다면 마지막 응답이 만료되기까지
  최대 10초(`--stale-after`)가 걸립니다. 로드 밸런서가 판정하는 시간은 여기에 더해집니다.
- `/health`는 PostgreSQL이 연결을 포기한 뒤에야 끊긴 링크를 알아챕니다. 시험에서는
  `wal_sender_timeout`과 `wal_receiver_timeout`을 10초로 두었습니다. 기본값은 60초입니다.
- `test/t00_writable.sh`는 16, 18, 19에서 `copying`, `node_identity`, 권한, 새로 만들거나 지운
  테이블을 확인합니다.
- `test/test_serve.py`는 HTTP 응답, 오래된 응답, 실패한 조회, 응답 없이 멈춘 클라이언트를
  컨테이너 없이 확인합니다.
- systemd 유닛은 컨테이너 안의 systemd 257 사용자 세션에서 실행했습니다. `psql` 자리에는 대역
  스크립트를 썼습니다([로그](../test/results/routing-systemd257.log)). SIGKILL을 보내고 1.1초
  뒤에 `/writer`가 다시 200이 되었습니다.

이 설정 파일은 CI에서 HAProxy 2.8.30으로 실행했습니다. 환경은 Ubuntu 24.04, Docker 28.0.4,
PostgreSQL 16.16입니다([로그](../test/results/routing-x86_64-ci-docker.log)). 클라이언트는 쓰기마다
새로 연결했습니다.

| 상황 | 쓰기가 받아들여지지 않은 시간 | 그 뒤의 클라이언트 |
| --- | --- | --- |
| A를 멈춤(`docker stop`을 시작한 때부터) | 4.3초 | A가 돌아와도 B에 남음 |
| `docker pause`로 A를 일시 정지 | 8.1초 | A가 다시 동작해도 B에 남음 |
| 계획에 따라 B에서 A로 되돌림 | 0.06초 | A에 남음 |

각각 한 번씩 시험한 결과입니다. 시험이 끝났을 때 두 노드의 행은 서로 같았고, 행 수는 클라이언트가
성공으로 확인한 쓰기 1564건보다 적지 않았습니다. 같은 CI 작업에서 systemd 255로 유닛도 실행했습니다. 고친 파일은
`haproxy -c -f haproxy.cfg`로 검사하고, 사용하기 전에 양쪽 방향으로 옮기는 연습을 하세요.

실제 서버 두 대, 로드 밸런서 두 대, Podman, `socat`은 시험하지 않았습니다. 소켓 명령은 시험
스크립트가 `socat` 없이 직접 보냅니다.

```sh
test/routing.sh                  # 두 부분 모두
test/routing.sh haproxy          # 한 부분만
```

필요한 프로그램이 없는 부분은 건너뛰고, 이때 종료 상태는 77입니다. HAProxy가 없어도 첫 부분은
단계마다 `serve`가 로드 밸런서에 무엇을 답하는지 검사합니다.
