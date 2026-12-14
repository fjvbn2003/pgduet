# Branches and releases

[Contributor guide](CONTRIBUTING.md) · [한국어 안내](CONTRIBUTING.ko.md)

**Main stays releasable.** Keep one long-lived branch, `main`. External
contributors work in forks. Choose a short branch name describing one
change, such as `fix/42-timeout`, `docs/restore` or `test/partial-write`.
Automation may use `codex/`. Avoid sharing an active branch.

```sh
git clone https://github.com/YOUR-USER/pgduet.git
cd pgduet
git remote add upstream https://github.com/fjvbn2003/pgduet.git
git fetch upstream main
git switch -c fix/42-timeout upstream/main
# Make and test a small change, then stage the intended files.
git commit -m "Report timeout before attempting recovery"
git push -u origin HEAD
```

Open a PR to `main` and include a regression test and rollback path.
Merge upstream changes into a published branch without rewriting shared
history. Prefer a squash merge after relevant CI passes. Seek a second review
for changes to storage, authentication, role transitions or data formats.
Never force-push `main`, move a release tag or expose secrets to a PR job.

Release from a tested commit using `vMAJOR.MINOR.PATCH` and record upgrade,
compatibility and rollback notes. While pre-1.0, flag incompatible changes
in a minor release. For an urgent patch, reproduce the problem, fix it on
`main` and, if an older line is supported, backport the tested change to
a short-lived branch based on its last tag. Re-run that version's tests.
Document any irreversible migration before rollout.

## 한국어

장기 브랜치는 `main` 하나입니다. 포크에서 작업별로 짧은 브랜치를 만들고
테스트와 롤백 방법을 포함한 PR을 엽니다. 공개 브랜치의 이력을 덮어쓰지
않고 최신 변경을 병합합니다. 관련 검사를 통과하면 스쿼시 병합을 권장합니다.
저장 방식, 인증, 역할 전환, 데이터 형식 변경은 다른 사람의 검토를 받으세요.

검증한 커밋에 `vMAJOR.MINOR.PATCH` 태그를 붙이고 호환성 및 복구 절차를
기록합니다. 1.0 이전에 호환성이 깨지면 마이너 버전을 올립니다. 긴급 수정도
먼저 `main`에서 검증합니다. 지원하는 이전 버전이 있을 때만 해당 태그에서
수정분을 가져와 재검증합니다. 공개 태그의 대상 커밋은 바꾸지 않습니다.
