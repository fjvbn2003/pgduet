# One application writer on two hosts

[Observed checks and CLI hashes](application-writer.json) · [Operator instructions](../../docs/operations.md#one-application-writer) · [한국어 운영 안내](../../docs/operations.ko.md)

On 2026-12-14 UTC we used two Rocky Linux 9.8 KubeVirt guests on separate
workers with SELinux enforcing, rootless Podman 5.8.2 and a WireGuard
link. Each client connected directly to its own database. We interrupted
traffic between the guests while leaving each local client connected.

| Phase | A can INSERT | B can INSERT | Matching rows on A / B |
| --- | --- | --- | --- |
| Before opening | No | No | 0 / 0 |
| First grant | Yes | No | 1 / 1 |
| Partition before freeze | A still authorized | No | 1 / 1 |
| Close A while disconnected | No | No | 1 / 1 |
| Reconnect and compare | No | No | 1 / 1 |
| Approve B | No | Yes | 2 / 2 |

The PostgreSQL 16 fixture used a dedicated LOGIN with SELECT on both
nodes and a table-level INSERT grant on one at a time. We granted and
revoked that permission explicitly and tested an actual application
connection over the local socket on each guest. Failed attempts had to
report a table permission error. We checked
`pgduet check --app-role orders_app --writer a|b|none --json` from A.
The separately tested [Docker fixture](../t00_writer.sh) checks column
grants, inherited permissions and the ability to assume another role.

Declaring the wrong expected writer reported both an unexpected writer
and a missing writer. While isolated the probe failed. No monitor
modified privileges or changed routing. After reconnection we checked
that both sides were frozen and ran `verify` before allowing B to write.
Only the two approved values were present at the end.

This was a controlled handoff with a single table, known logins and no
concurrent transactions. A successful probe cannot establish that all
users and other access paths are constrained. Test the production roles,
connectivity, procedures, pooler and transaction drain independently.

## 한국어

서로 다른 호스트에 둔 VM 두 대에서 일반 애플리케이션 계정의 INSERT 권한을
확인했습니다. A에만 쓰기를 허용한 뒤 연결을 끊었습니다. B는 쓰기를 거절했습니다.
A의 쓰기도 막고 연결을 복구한 뒤 양쪽 상태와 값을 확인했습니다. 운영자가
B만 연 후 A의 쓰기는 거절됐고 승인한 두 행만 양쪽에 남았습니다.
단일 테이블과 지정한 계정으로 진행한 시험입니다. 실제 계정과 연결 풀, 진행 중인
트랜잭션, 관리자 권한과 우회 경로는 배포 환경에서 따로 검증해야 합니다.
