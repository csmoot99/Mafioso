#!/usr/bin/env bash
# Behavioral coverage for the SSH destination of bin/fm-heavy.sh (--remote),
# bin/fm-heavy-remote.sh and bin/fm-heavy-remote-runner.py. A fake ssh runs the
# "remote" command on this machine under a private HOME, so the real client, the
# real runner and a real job process group all execute, with disposable
# repositories, processes and data only. The fake can drop a connection before or
# after a command runs, or tamper with what the host holds before it is collected.
# Every failure case must leave the wrapper's status non-zero and the record's
# outcome something other than pass; a local run never happens behind a job that
# may still be running.
# shellcheck disable=SC2016,SC2029 # single-quoted scripts expand inside their own shells, and the fake ssh command is built here
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-heavy-remote)
HEAVY="$ROOT/bin/fm-heavy.sh"
RUNNER="$ROOT/bin/fm-heavy-remote-runner.py"
SUMMARY="$ROOT/bin/fm-heavy-summary.sh"

for tool in flock jq python3 git tar sha256sum; do
  command -v "$tool" >/dev/null 2>&1 || { echo "# skip: $tool is not installed"; exit 0; }
done
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.invalid
export GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.invalid
export FM_HEAVY_REMOTE_RECONNECT_SLEEP=0.1 FM_HEAVY_REMOTE_RECONNECT_TRIES=3

# The fake ssh: skips ssh's options and the host, then runs the command string in
# $FAKE_SSH_HOME, as a login would. Rules in $FAKE_SSH_CTL/rules/* misbehave:
#   line 1  drop (fail 255 without running), after (run, then fail 255), pre (run
#           the rest of the file as a script in the host's home first) or partial
#           (run that script, then fail 255 without running the command; both
#           scripts see the command string in $CMD and the runner in $RUNNER_SRC)
#   line 2  an extended regex the command string must match
#   line 3  how many matching calls still misbehave (-1 for all)
# Every command string is appended to $FAKE_SSH_CTL/log.
make_fake_ssh() {  # <fakebin>
  cat > "$1/ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do case "$1" in -o) shift 2 ;; -*) shift ;; *) break ;; esac; done
shift
cmd="$*"
printf '%s\n' "$cmd" >> "$FAKE_SSH_CTL/log"
mode=
for rule in "$FAKE_SSH_CTL"/rules/*; do
  [ -f "$rule" ] || continue
  left=$(sed -n 3p "$rule")
  [ "$left" != 0 ] || continue
  printf '%s' "$cmd" | grep -Eq "$(sed -n 2p "$rule")" || continue
  [ "$left" -lt 0 ] || sed -i "3s/.*/$((left - 1))/" "$rule"
  mode=$(sed -n 1p "$rule")
  case "$mode" in pre|partial) (cd "$FAKE_SSH_HOME" && HOME="$FAKE_SSH_HOME" CMD="$cmd" bash -c "$(sed -n '4,$p' "$rule")") ;; esac
  break
done
[ "$mode" != drop ] && [ "$mode" != partial ] || exit 255
cd "$FAKE_SSH_HOME" && HOME="$FAKE_SSH_HOME" bash -c "$cmd"
rc=$?
[ "$mode" != after ] || exit 255
exit "$rc"
SH
  chmod +x "$1/ssh"
}

make_unscoped_systemd_run() {  # <fakebin>
  cat > "$1/systemd-run" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do case "$1" in --user|--scope|-q) shift ;; -p) shift 2 ;; --unit=*) shift ;; *) break ;; esac; done
exec "$@"
SH
  chmod +x "$1/systemd-run"
}

# rule <name> <mode> <regex> <count> [script]: misbehave on matching remote calls.
rule() {
  mkdir -p "$CTL/rules"
  printf '%s\n%s\n%s\n%s\n' "$2" "$3" "$4" "${5:-}" > "$CTL/rules/$1"
}

# setup <name> <job script body> [config timeout]: a home, a clean repository
# whose committed t/job.sh is the approved command, and the fake host.
setup() {
  local name=$1 fakebin
  CASE=$TMP_ROOT/$name
  HOME_FM=$CASE/home
  REPO=$CASE/repo
  CTL=$CASE/ctl
  REMOTE_HOME=$CASE/host
  LOCK=$CASE/slot.lock
  export FM_HEAVY_HOST_LOCK=$CASE/host.lock  # the host's own slot, shared with its local jobs
  LOG=$HOME_FM/state/heavy-jobs.jsonl
  mkdir -p "$HOME_FM/state" "$HOME_FM/config" "$CTL/rules" "$REMOTE_HOME" "$REPO/t"
  fakebin=$(fm_fakebin "$CASE")
  make_fake_ssh "$fakebin"
  make_unscoped_systemd_run "$fakebin"
  FAKEBIN=$fakebin
  printf '%s\n' '# approved for these tests only' 'host fake-mac' 'command p -- bash t/job.sh' "timeout ${3:-30}" \
    > "$HOME_FM/config/heavy-remote"
  printf '%s\n' "$2" > "$REPO/t/job.sh"
  git -C "$REPO" init -q
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m candidate
  SHA=$(git -C "$REPO" rev-parse HEAD)
}

# heavy [args before --]: run the wrapper from the repository root.
heavy() {
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" \
    FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" RUNNER_SRC="$RUNNER" "$HEAVY" --class test --task t --project p "$@" -- bash t/job.sh) 3>&- 4>&-
}

last_record() { tail -1 "$LOG"; }
expect_record() {  # <jq filter> <message>
  last_record | jq -e "$1" >/dev/null || fail "$2: $(last_record)"
}
# Nothing of the job may survive on the host.
expect_host_clean() {  # <message>
  [ -z "$(ls -A "$REMOTE_HOME/.fm-heavy-remote" 2>/dev/null)" ] || fail "$1: $(ls "$REMOTE_HOME/.fm-heavy-remote")"
}
pid_alive() { kill -0 "$1" 2>/dev/null; }
wait_gone() {  # <pid>
  local n=0
  while pid_alive "$1"; do
    n=$((n + 1))
    [ "$n" -le 50 ] || return 1
    sleep 0.1
  done
}

test_pass_and_record() {
  local out
  setup pass 'git rev-parse HEAD'
  out=$(heavy --remote 2>&1) || fail "a passing remote job must exit 0: $out"
  assert_contains "$out" "$SHA" "the job ran on the exact candidate and its output reached stdout"
  expect_record ".host == \"fake-mac\" and .outcome == \"pass\" and .exit == 0 and .candidate == \"$SHA\"
    and .snapshot == false and .fallback == null and .slot == null and (.job | type) == \"string\"
    and (.prepare_s | type) == \"number\" and (.collect_s | type) == \"number\"
    and (.wait_s | type) == \"number\" and (.run_s | type) == \"number\"
    and .started_at >= .requested_at and .ended_at >= .started_at
    and .peak_memory_bytes == null and (.cpu_usec | type) == \"number\"" "remote record"
  expect_record '.command_sha256 != null and .source_sha256 != null and .source_tree != null
    and .source_head == .candidate and .source_dirty == false and .entry_kind == "execution"
    and .execution_id == .job and .command_timing == "remote-result"
    and .command_started_at != null and .command_ended_at >= .command_started_at
    and .command_started_at >= .started_at and .command_ended_at <= .ended_at
    and .command_exit == 0' "remote execution identity and verified command timing"
  expect_host_clean "scratch must be removed after a collected result"
  [ -z "$(ls -A "$HOME_FM/state/heavy-remote/unknown-fake-mac")" ] || fail "a finished job must leave no open record"
  assert_present "$HOME_FM/state/heavy-remote/$(last_record | jq -r .job)/result.json" "the result copy is kept locally"
  pass "fm-heavy --remote: the exact candidate runs on the host and the record has every stage"
}

# Fingerprint working files and Git control files, including raw index, refs,
# HEAD and stash reflogs. New objects are allowed; no existing control file is.
source_fingerprint() {
  python3 - "$REPO" <<'PYCODE'
import hashlib, os, pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1])
gitdir = pathlib.Path(subprocess.check_output(
    ["git", "-C", str(root), "rev-parse", "--absolute-git-dir"], text=True).strip())
for label, base in [("work", root), ("git", gitdir)]:
    for directory, dirs, files in os.walk(base):
        dirs[:] = sorted(d for d in dirs if d != (".git" if label == "work" else "objects"))
        for name in sorted(files):
            path = pathlib.Path(directory) / name
            data = os.readlink(path).encode() if path.is_symlink() else path.read_bytes()
            print(label, path.relative_to(base), path.lstat().st_mode, hashlib.sha256(data).hexdigest())
PYCODE
}

test_remote_comparison_refs() {
  local mode branch base candidate out job
  job=$(cat <<'JOB'
base="origin/$(cat default-branch)"
git rev-parse "$base" && git diff --exit-code "$base" -- comparison && git rev-parse HEAD || exit 1
refs=$(git bundle list-heads "$(git remote get-url origin)" | awk '$2 ~ /^refs\/remotes\// {print $2}')
test "$refs" = "refs/remotes/$base"
JOB
)
  for mode in clean dirty; do
    for branch in main trunk; do
      setup "comparison-$mode-$branch" "$job"
      # The comparison commit is outside the candidate's ancestry, so exporting
      # HEAD's history alone cannot supply either this ref or its objects.
      git -C "$REPO" checkout -qb comparison
      echo baseline > "$REPO/comparison"
      git -C "$REPO" add comparison
      git -C "$REPO" commit -qm baseline
      base=$(git -C "$REPO" rev-parse HEAD)
      git -C "$REPO" update-ref "refs/remotes/origin/$branch" "$base"
      git -C "$REPO" update-ref refs/remotes/origin/feature "$base"
      git -C "$REPO" update-ref refs/remotes/other/main "$base"
      if [ "$branch" = trunk ]; then
        git -C "$REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
        git -C "$REPO" update-ref refs/remotes/origin/main "$SHA"
      fi
      git -C "$REPO" checkout -q --detach "$SHA"
      echo baseline > "$REPO/comparison"
      echo "$branch" > "$REPO/default-branch"
      git -C "$REPO" add comparison default-branch
      git -C "$REPO" commit -qm candidate
      SHA=$(git -C "$REPO" rev-parse HEAD)
      [ "$mode" = clean ] || echo snapshot > "$REPO/untracked"
      source_fingerprint > "$CASE/before"
      out=$(heavy --remote 2>&1) || fail "comparison refs ($mode/$branch): $out"
      expect_record '.host == "fake-mac" and .outcome == "pass"' "comparison job ran remotely"
      assert_contains "$out" "$base" "the actual default-branch comparison commit is preserved"
      candidate=$(last_record | jq -r .candidate)
      assert_contains "$out" "$candidate" "the exact candidate still runs"
      source_fingerprint > "$CASE/after"
      cmp "$CASE/before" "$CASE/after" || fail "comparison export changed source state"
      expect_host_clean "comparison scratch removed"
    done
  done
  pass "fm-heavy --remote: only origin's default comparison ref and its history survive clean and dirty exports"
}

test_unexpected_comparison_ref() {
  local job out
  job=$(cat <<'JOB'
git rev-parse HEAD || exit 1
refs=$(git bundle list-heads "$(git remote get-url origin)" | awk '$2 ~ /^refs\/remotes\// {print $2}')
test -z "$refs"
JOB
)
  setup unexpected-comparison "$job"
  git -C "$REPO" update-ref refs/remotes/origin/main "$SHA"
  git -C "$REPO" update-ref refs/remotes/other/main "$SHA"
  git -C "$REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/other/main
  source_fingerprint > "$CASE/before"
  out=$(heavy --remote 2>&1) || fail "unexpected comparison target: $out"
  expect_record '.host == "fake-mac" and .outcome == "pass" and .fallback == null' "unexpected comparison target still runs remotely"
  assert_contains "$out" "$SHA" "the exact candidate runs without a comparison ref"
  source_fingerprint > "$CASE/after"
  cmp "$CASE/before" "$CASE/after" || fail "unexpected comparison export changed source state"
  expect_host_clean "unexpected comparison scratch removed"
  pass "fm-heavy --remote: unexpected origin/HEAD omits comparison refs without falling back locally"
}

test_dirty_snapshot() {
  setup snapshot 'test "$(cat tracked)" = modified && test ! -e deleted && test "$(cat new)" = untracked && test ! -e .env && git rev-parse HEAD && git rev-parse HEAD^'
  printf 'original\n' > "$REPO/tracked"
  printf 'delete me\n' > "$REPO/deleted"
  printf '.env\n' > "$REPO/.gitignore"
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm 'snapshot fixtures'
  SHA=$(git -C "$REPO" rev-parse HEAD)
  echo stash > "$REPO/tracked"
  git -C "$REPO" stash push -qm 'preserve stash'
  echo staged > "$REPO/tracked"
  git -C "$REPO" add tracked
  echo modified > "$REPO/tracked"
  rm "$REPO/deleted"
  echo untracked > "$REPO/new"
  echo secret > "$REPO/.env"
  source_fingerprint > "$CASE/before"
  local out candidate
  out=$(heavy --remote 2>&1) || fail "snapshot run: $out"
  expect_record '.host == "fake-mac" and .snapshot == true and .outcome == "pass"' "snapshot record"
  candidate=$(last_record | jq -r .candidate)
  [ "$candidate" != "$SHA" ] || fail "dirty candidate must differ from HEAD"
  assert_contains "$out" "$candidate" "snapshot candidate ran"
  assert_contains "$out" "$SHA" "snapshot parent is HEAD"
  source_fingerprint > "$CASE/after"
  cmp "$CASE/before" "$CASE/after" || fail "snapshot changed source files or Git control files"
  expect_host_clean "snapshot scratch removed"
  pass "fm-heavy --remote: snapshot contains current files, excludes ignored files and preserves source state"
}

test_hidden_untracked_snapshot() {
  setup hidden-untracked 'test "$(cat new)" = untracked && git rev-parse HEAD'
  git -C "$REPO" config status.showUntrackedFiles no
  echo untracked > "$REPO/new"
  [ -z "$(git -C "$REPO" status --porcelain)" ] || fail "fixture must hide untracked files from default status"
  source_fingerprint > "$CASE/before"
  local out candidate
  out=$(heavy --remote 2>&1) || fail "hidden untracked snapshot run: $out"
  expect_record '.host == "fake-mac" and .snapshot == true and .outcome == "pass"' "hidden untracked snapshot record"
  candidate=$(last_record | jq -r .candidate)
  [ "$candidate" != "$SHA" ] || fail "untracked candidate must differ from HEAD"
  assert_contains "$out" "$candidate" "untracked snapshot candidate ran"
  source_fingerprint > "$CASE/after"
  cmp "$CASE/before" "$CASE/after" || fail "untracked snapshot changed source state"
  expect_host_clean "untracked snapshot scratch removed"
  pass "fm-heavy --remote: untracked-only trees are snapshotted when Git status hides untracked files"
}

test_snapshot_failure() {
  local step
  export REAL_GIT
  REAL_GIT=$(command -v git)
  for step in add write-tree commit-tree; do
    setup "snapshot-fail-$step" 'echo local'
    echo dirty > "$REPO/new"
    cat > "$FAKEBIN/git" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do [ "$arg" != "$SNAPSHOT_FAIL" ] || exit 1; done
exec "$REAL_GIT" "$@"
SH
    chmod +x "$FAKEBIN/git"
    source_fingerprint > "$CASE/before"
    SNAPSHOT_FAIL=$step heavy --remote >"$CASE/out" 2>&1 || fail "$step fallback"
    expect_record '.host == "local" and .fallback == "snapshot-failed" and .candidate == null' "$step fallback record"
    [ ! -s "$CTL/log" ] || fail "$step failure must send nothing"
    source_fingerprint > "$CASE/after"
    cmp "$CASE/before" "$CASE/after" || fail "$step failure changed source state"
  done
  pass "fm-heavy --remote: snapshot failures stay local without sending content or changing source state"
}

test_snapshot_bundle_failure() {
  local mode rc
  export REAL_GIT
  REAL_GIT=$(command -v git)
  for mode in failure signal; do
    setup "snapshot-bundle-$mode" 'echo ran'
    echo dirty > "$REPO/new"
    cat > "$FAKEBIN/git" <<'SH'
#!/usr/bin/env bash
if [ "$1" = bundle ]; then
  [ "$SNAPSHOT_BUNDLE" != signal ] || kill -TERM "$PPID"
  exit 1
fi
exec "$REAL_GIT" "$@"
SH
    chmod +x "$FAKEBIN/git"
    source_fingerprint > "$CASE/before"
    SNAPSHOT_BUNDLE=$mode heavy --remote >"$CASE/out" 2>&1
    rc=$?
    if [ "$mode" = signal ]; then
      expect_code 143 "$rc" "signal during snapshot bundle"
      expect_record '.outcome == "cancelled"' "snapshot cancellation"
    else
      expect_code 0 "$rc" "bundle failure falls back locally"
      expect_record '.fallback == "bundle-failed" and .host == "local"' "snapshot bundle fallback"
    fi
    if grep -q 'runner.py start' "$CTL/log"; then fail "failed snapshot bundle must send no job"; fi
    source_fingerprint > "$CASE/after"
    cmp "$CASE/before" "$CASE/after" || fail "$mode changed source files or Git control files"
  done
  pass "fm-heavy --remote: bundle failures and signals preserve source state"
}

test_off_by_default_and_refusals() {
  setup refuse 'echo hi'
  heavy >/dev/null 2>&1 || fail "without --remote the command runs locally"
  expect_record '.host == "local" and .prepare_s == null and .collect_s == null and .outcome == null
    and .job == null and .fallback == null and .slot == 1 and .exit == 0' "local record"
  [ ! -s "$CTL/log" ] || fail "without --remote nothing may reach the host"
  : > "$LOG"
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" "$HEAVY" --class test --project p --remote -- bash other.sh) 2>/dev/null
  expect_code 2 "$?" "a command that is not the approved one"
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" "$HEAVY" --class image --project p --remote -- bash t/job.sh) 2>/dev/null
  expect_code 2 "$?" "image stays local"
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" "$HEAVY" --class build --project p --remote -- bash t/job.sh) 2>/dev/null
  expect_code 2 "$?" "build stays local"
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" "$HEAVY" --class test --remote -- bash t/job.sh) 2>/dev/null
  expect_code 2 "$?" "a job with no project has no approval"
  rm "$HOME_FM/config/heavy-remote"
  heavy --remote >/dev/null 2>&1; expect_code 2 "$?" "no config"
  local bad
  for bad in 'host a\n' 'host a\ncommand p -- bash t/job.sh\nhost b\n' 'host a b\ncommand p -- bash t/job.sh\n' \
    'host a\ncommand p -- bash t/job.sh\ncommand p -- bash t/job.sh\n' 'host a\ncommand p -- bash t/job.sh\ntimeout 0\n' \
    'host a\ncommand p -- bash t/job.sh\nsurprise 1\n' 'host a\ncommand p -- bash t/job.sh\nsurprise 1' \
    'host a\ncommand p -- bash t/job.sh\ntimeout 0'; do
    # shellcheck disable=SC2059 # the cases are printf formats
    printf "$bad" > "$HOME_FM/config/heavy-remote"
    heavy --remote >/dev/null 2>&1; expect_code 2 "$?" "malformed config: $bad"
  done
  [ ! -s "$LOG" ] || fail "a refused run must write no record"
  [ ! -s "$CTL/log" ] || fail "a refused run must not reach the host"
  pass "fm-heavy --remote: off unless asked, and only the one approved command from a valid config"
}

test_fallbacks_run_locally() {
  setup fallback "echo ran >> $TMP_ROOT/fallback/ran"
  rule down drop . -1
  heavy --remote >/dev/null 2>&1 || fail "an unreachable host must fall back to a local run"
  expect_record '.host == "local" and .fallback == "unreachable" and .exit == 0 and .slot == 1 and .outcome == null' "unreachable fallback"
  [ "$(wc -l < "$CASE/ran")" -eq 1 ] || fail "the fallback must run the command once"
  rm "$CTL/rules/down"

  # The destination takes one job at a time; a second request does not queue behind it.
  flock -o "$LOCK.remote.fake-mac" sleep 5 &
  local holder=$! n=0
  until ! flock -n "$LOCK.remote.fake-mac" true; do n=$((n + 1)); [ "$n" -le 50 ] || fail "holder never took the lock"; sleep 0.1; done
  heavy --remote >/dev/null 2>&1 || fail "a busy destination must fall back to a local run"
  expect_record '.host == "local" and .fallback == "destination-busy"' "busy fallback"
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null

  # The host cannot prepare the job (its scratch root is a file): nothing ran there.
  rule noprep pre 'runner.py start' 1 'rm -rf .fm-heavy-remote; : > .fm-heavy-remote'
  heavy --remote >/dev/null 2>&1 || fail "a host that cannot prepare the job must fall back to a local run"
  expect_record '.host == "local" and .fallback == "prepare-failed"' "prepare-failed fallback"
  pass "fm-heavy --remote: an unreachable, busy or ineligible destination runs the command locally and says why"
}

test_prelaunch_refusal_does_not_reserve_a_slot() {
  local real_git failed_dir
  setup prelaunch-refusal "echo run >> '$TMP_ROOT/prelaunch-refusal/runs'"
  printf 'host fake-mac\nproject p\nhost-slots 2\n' > "$HOME_FM/config/heavy-remote"
  real_git=$(command -v git)
  cat > "$FAKEBIN/git" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -C ] && [ "${3:-}" = checkout ]; then
  printf '%s\n' "$2" > "$FAKE_SSH_CTL/failed-checkout"
  exit 1
fi
exec "$FM_TEST_REAL_GIT" "$@"
SH
  chmod +x "$FAKEBIN/git"
  rule cleanup drop 'runner.py cleanup' -1
  hold_host
  FM_TEST_REAL_GIT="$real_git" heavy --remote >"$CASE/first.out" 2>&1 5>&- || fail "a refused checkout falls back locally"
  expect_record '.host == "local" and .fallback == "prepare-failed" and .exit == 0' "checkout refusal fallback"
  assert_present "$CTL/failed-checkout" "the remote checkout actually failed"
  failed_dir=$(cat "$CTL/failed-checkout")
  failed_dir=${failed_dir%/work}
  assert_present "$failed_dir/started" "the refused transfer remains when follow-up cleanup is unavailable"
  assert_absent "$failed_dir/owner.json" "a failed checkout launches no supervisor"
  assert_grep 'runner.py cleanup' "$CTL/log" "the client attempted the unavailable follow-up cleanup"
  [ -z "$(ls -A "$HOME_FM/state/heavy-remote/unknown-fake-mac")" ] || fail "the definite refusal leaves no client recovery record"
  HOME="$REMOTE_HOME" python3 "$RUNNER" busy 2 >/dev/null
  expect_code 0 "$?" "failed preparation leaves the extra slot available without follow-up cleanup"
  ! flock -n "$FM_HEAVY_HOST_LOCK" true || fail "the native job still occupies the original slot"
  rm "$FAKEBIN/git" "$CTL/rules/cleanup"
  heavy --remote >"$CASE/second.out" 2>&1 5>&- || fail "the next job uses the freed remote capacity"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "remote admission after checkout refusal"
  [ "$(wc -l < "$CASE/runs")" -eq 2 ] || fail "the fallback and next remote job each run once"
  ! flock -n "$FM_HEAVY_HOST_LOCK" true || fail "the native job survives the remote recovery"
  release_host
  HOME="$REMOTE_HOME" python3 "$RUNNER" cleanup "$failed_dir" >/dev/null
  expect_host_clean "the refused scratch can be removed independently"
  pass "fm-heavy: checkout refusal preserves capacity when follow-up cleanup is unavailable"
}

test_failed_command() {
  setup failed 'echo broke >&2; exit 7'
  heavy --remote >"$CASE/out" 2>&1; expect_code 7 "$?" "the command's own status passes through"
  assert_grep broke "$CASE/out" "the command's output is relayed"
  expect_record '.outcome == "failed" and .exit == 7 and .host == "fake-mac"' "failed record"
  expect_host_clean "a failed job's scratch is removed too"
  assert_grep broke "$HOME_FM/state/heavy-remote/$(last_record | jq -r .job)/run.log" "the failure log is kept locally"
  pass "fm-heavy --remote: a failing command is a failure with its own status, log kept"
}

test_timeout_cancels_only_the_jobs_processes() {
  local foreign
  setup timeout 'sleep 300 & echo $! > "$HOME/child.pid"; sleep 300' 2
  sleep 300 &
  foreign=$!
  heavy --remote >/dev/null 2>&1; expect_code 124 "$?" "a timed-out job"
  expect_record '.outcome == "timeout" and .exit == 124' "timeout record"
  wait_gone "$(cat "$REMOTE_HOME/child.pid")" || fail "the job's own process must be stopped at the timeout"
  pid_alive "$foreign" || fail "a process the job does not own must survive"
  kill "$foreign" 2>/dev/null; wait "$foreign" 2>/dev/null
  expect_host_clean "scratch after a timeout"
  pass "fm-heavy --remote: a timeout stops the job's own process group and nothing else"
}

test_owned_processes_are_cleaned() {
  setup owned 'sleep 300 & echo $! > "$HOME/child.pid"'
  heavy --remote >/dev/null 2>&1 || fail "the job itself exited 0"
  wait_gone "$(cat "$REMOTE_HOME/child.pid")" || fail "a process the job left running must be stopped"
  pass "fm-heavy --remote: a process the job leaves behind is stopped with it"
}

test_killed_job_is_never_green() {
  setup killed 'kill -9 $$'
  heavy --remote >/dev/null 2>&1; expect_code 137 "$?" "a job killed from outside"
  expect_record '.outcome == "failed" and .exit == 137' "killed job record"

  # The job kills its own supervisor, so no result is ever published.
  setup lost 'sleep 300 & echo $! > "$HOME/child.pid"; sleep 1; kill -9 $PPID; sleep 300'
  heavy --remote >/dev/null 2>&1; expect_code 70 "$?" "a supervisor that died without a result"
  expect_record '.outcome == "lost" and .exit == 70' "lost job record"
  expect_host_clean "scratch after a lost job"
  wait_gone "$(cat "$REMOTE_HOME/child.pid")" || fail "a lost job's own processes must be cleaned up"
  pass "fm-heavy --remote: a killed job or a dead supervisor is never a pass, and its processes are cleaned up"
}

test_connection_lost_is_reconciled() {
  # The wait connection drops once: the job is found again in its record and collected.
  setup reconcile 'echo run >> "$HOME/runs"; sleep 1'
  rule wait drop 'runner.py wait' 1
  heavy --remote >/dev/null 2>&1 || fail "a job found again after a dropped wait must still pass"
  expect_record '.outcome == "pass" and .entry_kind == "execution" and .execution_id == .job' "reconciled record"
  [ "$("$SUMMARY" --executions --log "$LOG" | awk 'NR == 2 {print $4}')" = 1 ] || fail "reconnect must count one execution"
  [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "a reconnect must never run the job a second time"

  # The start succeeds on the host but its answer is lost: the running job is adopted.
  setup lostack 'echo run >> "$HOME/runs"; sleep 1'
  rule start after 'runner.py start' 1
  heavy --remote >/dev/null 2>&1 || fail "a job whose start answer was lost must be adopted, not rerun"
  expect_record '.outcome == "pass"' "adopted record"
  [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "an adopted job must run exactly once"

  # The start never reached the host and the host answers again: safe to run locally.
  setup neverran "echo run >> $TMP_ROOT/neverran/runs"
  rule start drop 'runner.py start' 1
  heavy --remote >/dev/null 2>&1 || fail "a start that never arrived must fall back to a local run"
  expect_record '.host == "local" and .fallback == "transfer-failed"' "transfer-failed record"
  [ "$(wc -l < "$TMP_ROOT/neverran/runs")" -eq 1 ] || fail "the fallback runs the command once"
  pass "fm-heavy --remote: a lost connection is reconciled with the job's record, never answered with a second run"
}

test_unreachable_job_is_unknown() {
  setup unknown 'echo run >> "$HOME/runs"; sleep 1'
  rule gone drop 'runner.py (wait|status)' -1
  heavy --remote >"$CASE/out" 2>&1; expect_code 75 "$?" "a job that cannot be reached again"
  expect_record '.outcome == "unknown" and .exit == 75 and .host == "fake-mac" and (.job | type) == "string"
    and .entry_kind == "unknown" and .command_timing == "unavailable"
    and .command_started_at == null and .command_ended_at == null and .command_exit == null
    and .ended_at == null and .run_s == null' "unknown record: completion was never seen"
  assert_present "$REMOTE_HOME/.fm-heavy-remote/$(last_record | jq -r .job)" "an unknown job's scratch is kept for reconciliation"
  assert_present "$HOME_FM/state/heavy-remote/unknown-fake-mac/$(last_record | jq -r .job).json" "an unknown job's record stays open"
  [ "$(wc -l < "$LOG")" -eq 1 ] || fail "an unknown job must not be retried locally: $(cat "$LOG")"
  sleep 2.5
  pass "fm-heavy --remote: a job that cannot be reached is unknown, kept, and never retried"
}

test_bad_results_are_rejected() {
  local case_name
  # Each rule edits what the host holds just before the result is collected.
  for case_name in missing sha partial replay command bundle; do
    setup "reject-$case_name" 'echo output-line'
    case "$case_name" in
      missing) rule t pre 'tar -cf - result.json' 1 'rm -f .fm-heavy-remote/*/result.json' ;;
      sha) rule t pre 'tar -cf - result.json' 1 'f=$(ls .fm-heavy-remote/*/result.json); jq ".sha=\"0000000000000000000000000000000000000000\"" "$f" > "$f.n" && mv "$f.n" "$f"' ;;
      partial) rule t pre 'tar -cf - result.json' 1 ': > .fm-heavy-remote/*/run.log' ;;
      command) rule t pre 'tar -cf - result.json' 1 'f=$(ls .fm-heavy-remote/*/result.json); jq ".command_sha256=\"0\"" "$f" > "$f.n" && mv "$f.n" "$f"' ;;
      bundle) rule t pre 'tar -cf - result.json' 1 'f=$(ls .fm-heavy-remote/*/result.json); jq ".bundle_sha256=\"0\"" "$f" > "$f.n" && mv "$f.n" "$f"' ;;
      replay) mkdir -p "$CASE/old"; rule t pre 'tar -cf - result.json' 1 'f=$(ls .fm-heavy-remote/*/result.json); jq ".id=\"1-1-1\"" "$f" > "$f.n" && mv "$f.n" "$f"' ;;
    esac
    heavy --remote >/dev/null 2>&1
    expect_code 65 "$?" "a $case_name result"
    expect_record '.outcome == "rejected" and .exit == 65' "$case_name record"
    expect_host_clean "scratch after a rejected $case_name result"
  done
  pass "fm-heavy --remote: a missing, wrong-candidate, wrong-command, partial or replayed result is rejected, never green"
}

test_duplicate_delivery() {
  local stage=$TMP_ROOT/dupstage rdir=.fm-heavy-remote/delivered deliver
  setup dupstart 'echo run >> "$HOME/runs"'
  mkdir -p "$stage"
  git -C "$REPO" bundle create "$stage/src.bundle" HEAD >/dev/null 2>&1
  cp "$RUNNER" "$stage/runner.py"
  jq -n --arg sha "$SHA" --arg bs "$(sha256sum "$stage/src.bundle" | cut -d' ' -f1)" \
    --arg cs "$(printf 'bash\0t/job.sh\0' | sha256sum | cut -d' ' -f1)" \
    '{id: "delivered", sha: $sha, command_sha256: $cs, bundle_sha256: $bs, timeout_s: 20, argv: ["bash", "t/job.sh"]}' > "$stage/manifest.json"
  # The one stream the driver sends, delivered twice: the host's started marker refuses the second.
  deliver="mkdir -p $rdir && tar -xf - -C $rdir && python3 $rdir/runner.py start $rdir"
  [ "$(tar -cf - -C "$stage" runner.py manifest.json src.bundle | PATH="$FAKEBIN:$PATH" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" ssh fake-mac "$deliver")" = started ] \
    || fail "the first delivery must launch the job"
  HOME="$REMOTE_HOME" python3 "$RUNNER" wait "$REMOTE_HOME/$rdir" 20 >/dev/null
  tar -cf - -C "$stage" runner.py manifest.json src.bundle | PATH="$FAKEBIN:$PATH" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" ssh fake-mac "$deliver" >/dev/null 2>&1
  expect_code 10 "$?" "a second delivery of one job"
  [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "a duplicate delivery must not run the job again"
  HOME="$REMOTE_HOME" python3 "$RUNNER" cleanup "$REMOTE_HOME/$rdir"
  pass "fm-heavy --remote: a duplicate delivery is refused by the host's started marker and never runs twice"
}

# unknown_job <name> <job script> <regex of the calls that drop>: leave one job
# unknown, then restore the connection. JOB is its id, JOB_DIR its local directory.
unknown_job() {
  setup "$1" "$2"
  rule gone drop "$3" -1
  heavy --remote >/dev/null 2>&1; expect_code 75 "$?" "the job that ends unknown"
  rm "$CTL/rules/gone"
  JOB=$(last_record | jq -r .job)
  JOB_DIR=$HOME_FM/state/heavy-remote/$JOB
  OPEN=$HOME_FM/state/heavy-remote/unknown-fake-mac/$JOB.json
  assert_present "$OPEN" "an unknown job must leave a durable local record"
}
new_candidate() {  # <job script body>
  printf '%s\n' "$1" > "$REPO/t/job.sh"
  git -C "$REPO" commit -q -am next
}
remote_starts() { grep -c 'runner.py start' "$CTL/log"; }
wait_for() {  # <file>
  local n=0
  until [ -e "$1" ]; do n=$((n + 1)); [ "$n" -le 100 ] || fail "never appeared: $1"; sleep 0.1; done
}

test_summary_reconciled_executions() {
  local out first duplicate started
  unknown_job summary-reconciled 'echo run >> "$HOME/runs"; until [ -e "$HOME/release" ]; do sleep 0.1; done' 'runner.py (wait|status)'
  first=$(last_record)
  out=$("$SUMMARY" --executions --log "$LOG") || fail "unknown execution summary"
  printf '%s\n' "$out" | awk 'NR == 2 {ok = ($4 == 0 && $5 == 1)} END {exit !ok}' \
    || fail "unresolved job must be reported separately: $out"
  : > "$REMOTE_HOME/release"
  wait_for "$REMOTE_HOME/.fm-heavy-remote/$JOB/result.json"
  out=$("$SUMMARY" --executions --log "$LOG") || fail "unverified result summary"
  printf '%s\n' "$out" | awk 'NR == 2 {ok = ($4 == 0 && $5 == 1)} END {exit !ok}' \
    || fail "a result without reconciliation must remain unknown: $out"
  heavy --remote >/dev/null 2>&1 || fail "later request must reconcile and execute"
  [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 2 ] || fail "two actual commands must have run"
  [ "$(head -1 "$LOG")" = "$first" ] || fail "reconciliation must preserve the original ledger row"
  jq -e '.outcome == "pass"' "$JOB_DIR/reconciled.json" >/dev/null || fail "original result must be verified"
  duplicate=$(last_record)
  printf '%s\n%s\n' "$first" "$duplicate" >> "$LOG"
  printf '%s\n' "$duplicate" | jq '.entry_kind = "reattachment" | .execution_id = "attachment"' >> "$LOG"
  out=$("$SUMMARY" --executions --log "$LOG") || fail "reconciled execution summary"
  printf '%s\n' "$out" | awk 'NR == 2 {ok = ($4 == 2 && $5 == 0)} END {exit !(ok && NR == 2)}' \
    || fail "two actual executions must count twice, excluding duplicate observations and reattachments: $out"
  started=$(jq -r .command_started_at "$JOB_DIR/result.json")
  out=$("$SUMMARY" --executions --since "$started" --until "$((started + 1))" --log "$LOG") || fail "bounded reconciliation summary"
  printf '%s\n' "$out" | awk 'NR == 2 {ok = ($4 >= 1 && $5 == 0)} END {exit !ok}' \
    || fail "reconciled execution must use verified start time: $out"
  out=$("$SUMMARY" --executions --until "$started" --log "$LOG") || fail "excluded reconciliation summary"
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] || fail "exclusive bound must exclude verified executions: $out"
  expect_host_clean "reconciled execution summary scratch"
  pass "fm-heavy-summary: verified reconciliations count once and unresolved jobs stay visible"
}

test_unknown_job_blocks_until_reconciled() {
  local first_sha second_sha
  unknown_job longjob 'echo $$ > "$HOME/job.pid"; until [ -e "$HOME/release" ]; do sleep 0.1; done' 'runner.py (wait|status)'
  first_sha=$SHA
  wait_for "$REMOTE_HOME/job.pid"
  new_candidate "echo ran >> $TMP_ROOT/longjob/second; exit 7"
  second_sha=$(git -C "$REPO" rev-parse HEAD)

  # The connection is back and the first job still runs: no second job beside it.
  heavy --remote >/dev/null 2>&1; expect_code 7 "$?" "a request behind a running unknown job runs locally"
  expect_record '.host == "local" and .fallback == "unknown-job-running" and .slot == 1 and .exit == 7' "still-running fallback"
  [ "$(remote_starts)" -eq 1 ] || fail "no second remote job may start while the first runs: $(cat "$CTL/log")"
  [ "$(ls "$REMOTE_HOME/.fm-heavy-remote")" = "$JOB" ] || fail "only the first job may be on the host"
  pid_alive "$(cat "$REMOTE_HOME/job.pid")" || fail "reconciling must leave a running job alone"
  assert_present "$OPEN" "the record stays open while the job runs"

  # The host cannot be reached: the record stays and the request runs locally.
  rule down drop . -1
  heavy --remote >/dev/null 2>&1; expect_code 7 "$?" "a request with the host gone runs locally"
  expect_record '.host == "local" and .fallback == "unreachable"' "unreachable fallback"
  assert_present "$OPEN" "an unreachable job's record stays open"
  rm "$CTL/rules/down"

  # The first job finishes as a pass. The new candidate still fails: the old pass stands for nothing here.
  : > "$REMOTE_HOME/release"
  wait_for "$REMOTE_HOME/.fm-heavy-remote/$JOB/result.json"
  heavy --remote >/dev/null 2>&1; expect_code 7 "$?" "the new candidate's own failure, not the old job's pass"
  expect_record ".host == \"fake-mac\" and .outcome == \"failed\" and .exit == 7 and .candidate == \"$second_sha\" and .job != \"$JOB\"" "the new job's record"
  [ "$(remote_starts)" -eq 2 ] || fail "the new job starts once the first is reconciled: $(cat "$CTL/log")"
  jq -e --arg job "$JOB" --arg sha "$first_sha" '.job == $job and .candidate == $sha and .outcome == "pass"' "$JOB_DIR/reconciled.json" >/dev/null \
    || fail "the closed record must carry the first job's own outcome: $(cat "$JOB_DIR/reconciled.json")"
  jq -e '.exit_code == 0' "$JOB_DIR/result.json" >/dev/null || fail "the finished job's result is collected"
  assert_absent "$OPEN" "the record closes after reconciliation"
  expect_host_clean "a reconciled job's scratch is removed"
  pass "fm-heavy --remote: an unknown job blocks a second job while it runs, then is collected for its own record and cleaned up"
}

test_unknown_job_other_endings() {
  # Collection drops: the result is not lost and the record stays for the next request.
  unknown_job dropped 'echo run' 'runner.py (wait|status)'
  HOME="$REMOTE_HOME" python3 "$RUNNER" wait "$REMOTE_HOME/.fm-heavy-remote/$JOB" 20 >/dev/null
  new_candidate 'echo next'
  rule collect drop 'tar -cf - result.json' -1
  heavy --remote >/dev/null 2>&1 || fail "a dropped collection falls back to a local run"
  expect_record '.host == "local" and .fallback == "unreachable"' "dropped collection fallback"
  assert_present "$OPEN" "a dropped collection leaves the record open"
  assert_present "$REMOTE_HOME/.fm-heavy-remote/$JOB/result.json" "a dropped collection must keep the result on the host"
  rm "$CTL/rules/collect"
  heavy --remote >/dev/null 2>&1 || fail "the next request reconciles and passes"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "the request after a dropped collection"
  jq -e '.outcome == "pass"' "$JOB_DIR/reconciled.json" >/dev/null || fail "the retried collection closes the record: $(cat "$JOB_DIR/reconciled.json")"
  expect_host_clean "scratch after a retried collection"

  # The result fails its checks: it closes as rejected and scratch still goes.
  unknown_job tampered 'echo run' 'runner.py (wait|status)'
  HOME="$REMOTE_HOME" python3 "$RUNNER" wait "$REMOTE_HOME/.fm-heavy-remote/$JOB" 20 >/dev/null
  new_candidate 'echo next'
  rule t pre 'tar -cf - result.json' 1 'f=$(ls .fm-heavy-remote/*/result.json); jq ".sha=\"0000000000000000000000000000000000000000\"" "$f" > "$f.n" && mv "$f.n" "$f"'
  heavy --remote >/dev/null 2>&1 || fail "a rejected old result does not stop the new job"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "the job after a rejected old result"
  jq -e '.outcome == "rejected"' "$JOB_DIR/reconciled.json" >/dev/null || fail "a bad result closes as rejected: $(cat "$JOB_DIR/reconciled.json")"
  "$SUMMARY" --executions --log "$LOG" | awk 'NR > 1 {runs += $4; unknown += $5} END {exit !(runs == 1 && unknown == 1)}' \
    || fail "a rejected result must remain unknown in execution counts"
  assert_absent "$OPEN" "a rejected result closes the record"
  expect_host_clean "scratch after a rejected old result"

  # The job never reached the host: there is nothing to wait for.
  unknown_job neverarrived 'echo run' 'runner.py (start|status)'
  new_candidate 'echo next'
  heavy --remote >/dev/null 2>&1 || fail "the request after a job that never arrived"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "the job after one that never arrived"
  jq -e '.outcome == "absent"' "$JOB_DIR/reconciled.json" >/dev/null || fail "a job that never arrived closes as absent: $(cat "$JOB_DIR/reconciled.json")"
  "$SUMMARY" --executions --log "$LOG" | awk 'NR > 1 {runs += $4; unknown += $5} END {exit !(runs == 1 && unknown == 0)}' \
    || fail "a job confirmed absent must count as neither execution nor unknown"
  assert_absent "$OPEN" "a job that never arrived closes its record"

  # The supervisor died and the job's group lives on, so nothing would ever stop it.
  unknown_job orphan 'sleep 300 & echo $! > "$HOME/child.pid"; echo $PPID > "$HOME/supervisor.pid"; sleep 300' 'runner.py (wait|status)'
  wait_for "$REMOTE_HOME/supervisor.pid"
  kill -9 "$(cat "$REMOTE_HOME/supervisor.pid")"
  wait_gone "$(cat "$REMOTE_HOME/supervisor.pid")" || fail "the supervisor must be gone"
  new_candidate 'echo next'
  heavy --remote >/dev/null 2>&1 || fail "a request behind an orphaned group runs locally"
  expect_record '.host == "local" and .fallback == "unknown-job-running"' "orphaned group fallback"
  [ "$(remote_starts)" -eq 1 ] || fail "no second job may start beside an orphaned group: $(cat "$CTL/log")"
  wait_gone "$(cat "$REMOTE_HOME/child.pid")" || fail "the orphaned group must be stopped"
  heavy --remote >/dev/null 2>&1 || fail "the next request closes the record and runs remotely"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "the job after an orphaned group"
  jq -e '.outcome == "lost"' "$JOB_DIR/reconciled.json" >/dev/null || fail "an orphaned job closes as lost: $(cat "$JOB_DIR/reconciled.json")"
  expect_host_clean "scratch after an orphaned job"
  pass "fm-heavy --remote: dropped collections, bad results, jobs that never arrived and orphaned groups all reconcile safely"
}

test_live_client_with_orphaned_group_blocks_admission() {
  local first job open supervisor child
  setup liveorphan 'echo $$ > "$HOME/job.pid"; echo $PPID > "$HOME/supervisor.pid"; sleep 300'
  printf 'host fake-mac\nproject p\nhost-slots 2\n' > "$HOME_FM/config/heavy-remote"
  rule waiting pre 'runner.py wait' -1 'touch "$FAKE_SSH_CTL/waiting"; n=0; until [ -e "$FAKE_SSH_CTL/release" ]; do n=$((n + 1)); [ "$n" -le 200 ] || exit 1; sleep 0.1; done'
  hold_host
  heavy --remote >"$CASE/first.out" 2>&1 5>&- & first=$!
  wait_for "$REMOTE_HOME/supervisor.pid"
  wait_for "$CTL/waiting"
  open=$(echo "$HOME_FM/state/heavy-remote/unknown-fake-mac/"*.json)
  job=$(basename "$open" .json)
  supervisor=$(cat "$REMOTE_HOME/supervisor.pid")
  child=$(cat "$REMOTE_HOME/job.pid")
  kill -9 "$supervisor"
  wait_gone "$supervisor" || fail "the remote supervisor must be gone"
  new_candidate "echo next >> '$CASE/next-runs'"
  heavy --remote >"$CASE/second.out" 2>&1 5>&- || fail "a request behind a live client's orphan runs locally"
  expect_record '.host == "local" and .fallback == "unknown-job-running"' "live client orphan fallback"
  [ "$(remote_starts)" -eq 1 ] || fail "an orphan cannot release capacity for a third heavy job"
  assert_present "$open" "the live client retains its open record"
  assert_absent "$HOME_FM/state/heavy-remote/$job/reconciled.json" "another client cannot settle the owner's record"
  pid_alive "$(jq -r .client_pid "$open")" || fail "the collection owner must still be alive"
  pid_alive "$child" || fail "admission must leave the orphan for its collection owner"
  touch "$CTL/release"
  wait "$first"; expect_code 70 "$?" "the live owner reports its lost supervisor"
  wait_gone "$child" || fail "the owner cleans its orphaned group"
  assert_absent "$open" "the owner closes its own record"
  ! flock -n "$FM_HEAVY_HOST_LOCK" true || fail "the native job still owns its slot"
  release_host
  [ "$(wc -l < "$CASE/next-runs")" -eq 1 ] || fail "the new candidate runs exactly once"
  pass "fm-heavy: a live collection owner cannot hide orphaned work from admission"
}

test_supervisor_loss_after_reconciliation_blocks_admission() {
  local first job open child probe
  setup admissionrace 'echo $$ > "$HOME/job.pid"; echo $PPID > "$HOME/supervisor.pid"; sleep 300'
  printf 'host fake-mac\nproject p\nhost-slots 2\n' > "$HOME_FM/config/heavy-remote"
  rule waiting pre 'runner.py wait' -1 'touch "$FAKE_SSH_CTL/waiting"; n=0; until [ -e "$FAKE_SSH_CTL/release" ]; do n=$((n + 1)); [ "$n" -le 200 ] || exit 1; sleep 0.1; done'
  hold_host
  heavy --remote >"$CASE/first.out" 2>&1 5>&- & first=$!
  wait_for "$REMOTE_HOME/supervisor.pid"
  wait_for "$CTL/waiting"
  open=$(echo "$HOME_FM/state/heavy-remote/unknown-fake-mac/"*.json)
  job=$(basename "$open" .json)
  child=$(cat "$REMOTE_HOME/job.pid")
  new_candidate "echo next >> '$CASE/next-runs'"
  rule reconciled pre 'runner.py reconcile' 1 'touch "$FAKE_SSH_CTL/reconciled"'
  rule dies pre 'python3 - busy 2' 1 \
    '[ -e "$FAKE_SSH_CTL/reconciled" ] || exit 1; state=$(python3 "$RUNNER_SRC" reconcile .fm-heavy-remote/*); [ "$state" = running ] || exit 1; printf "%s\n" "$state" > "$FAKE_SSH_CTL/snapshot"; pid=$(cat "$HOME/supervisor.pid"); kill -9 "$pid"; n=0; while kill -0 "$pid" 2>/dev/null; do n=$((n + 1)); [ "$n" -le 100 ] || exit 1; sleep 0.1; done'
  heavy --remote >"$CASE/second.out" 2>&1 5>&- || fail "a request whose snapshot preceded supervisor death runs locally"
  [ "$(cat "$CTL/snapshot")" = running ] || fail "reconciliation must see the live supervisor before admission"
  expect_record '.host == "local" and .fallback == "destination-busy"' "slot ownership survives the supervisor"
  [ "$(remote_starts)" -eq 1 ] || fail "a released kernel lock cannot admit a third heavy job"
  pid_alive "$(jq -r .client_pid "$open")" || fail "the original client retains collection ownership"
  pid_alive "$child" || fail "the orphan must still be running when admission is refused"
  assert_absent "$HOME_FM/state/heavy-remote/$job/reconciled.json" "admission cannot collect the live client's result"
  HOME="$REMOTE_HOME" python3 "$RUNNER" busy 2 >/dev/null
  expect_code 12 "$?" "busy counts orphaned work under its slot lock"
  probe=$REMOTE_HOME/.fm-heavy-remote/admission-probe
  mkdir -p "$probe"
  git -C "$REPO" bundle create "$probe/src.bundle" HEAD >/dev/null 2>&1
  jq -n --arg sha "$(git -C "$REPO" rev-parse HEAD)" \
    --arg bs "$(sha256sum "$probe/src.bundle" | cut -d' ' -f1)" \
    --arg cs "$(printf 'bash\0t/job.sh\0' | sha256sum | cut -d' ' -f1)" \
    '{id: "admission-probe", host_slots: 2, sha: $sha, command_sha256: $cs, bundle_sha256: $bs, timeout_s: 20, argv: ["bash", "t/job.sh"]}' > "$probe/manifest.json"
  HOME="$REMOTE_HOME" python3 "$RUNNER" start "$probe" >/dev/null 2>&1
  expect_code 12 "$?" "start independently counts orphaned work under its slot lock"
  assert_absent "$probe/started" "refused admission launches nothing"
  rm -rf "$probe"
  touch "$CTL/release"
  wait "$first"; expect_code 70 "$?" "the original client reports its lost supervisor"
  wait_gone "$child" || fail "the original client cleans its orphaned group"
  assert_absent "$open" "the original client closes its record"
  ! flock -n "$FM_HEAVY_HOST_LOCK" true || fail "the native job keeps its slot"
  heavy --remote >"$CASE/third.out" 2>&1 5>&- || fail "the orphan's slot becomes reusable after collection"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "collected slot ownership is reusable"
  ! flock -n "$FM_HEAVY_HOST_LOCK" true || fail "reusing the remote slot leaves the native job running"
  release_host
  [ "$(wc -l < "$CASE/next-runs")" -eq 2 ] || fail "both new requests run exactly once"
  expect_host_clean "collection leaves no orphan scratch"
  pass "fm-heavy: supervisor loss after reconciliation cannot free an occupied slot for remote admission"
}

test_native_admission_waits_for_an_orphaned_group() {
  local first second native supervisor child n=0
  setup nativeorphan 'echo $$ > "$HOME/first.pid"; until [ -e "$HOME/first-release" ]; do sleep 0.1; done'
  printf 'host fake-mac\nproject p\nhost-slots 2\n' > "$HOME_FM/config/heavy-remote"
  rule waiting pre 'runner.py wait' -1 \
    'mkdir -p "$FAKE_SSH_CTL/waiting"; touch "$FAKE_SSH_CTL/waiting/$$"; n=0; until [ -e "$FAKE_SSH_CTL/release" ]; do n=$((n + 1)); [ "$n" -le 300 ] || exit 1; sleep 0.1; done'
  heavy --remote >"$CASE/first.out" 2>&1 & first=$!
  wait_for "$REMOTE_HOME/first.pid"
  new_candidate "$(cat <<'SH'
echo $$ > "$HOME/second.pid"
echo $PPID > "$HOME/supervisor.pid"
python3 - <<'PY'
import os
import subprocess
import time

child = subprocess.Popen(["sleep", "300"], close_fds=True)
with open(os.path.join(os.environ["HOME"], "child.pid"), "w") as handle:
    handle.write(str(child.pid))
while not os.path.exists(os.path.join(os.environ["HOME"], "leader-release")):
    time.sleep(0.1)
PY
SH
)"
  heavy --remote >"$CASE/second.out" 2>&1 & second=$!
  wait_for "$REMOTE_HOME/child.pid"
  wait_for "$CTL/waiting"
  until [ "$(find "$CTL/waiting" -type f | wc -l)" -eq 2 ]; do
    n=$((n + 1)); [ "$n" -le 100 ] || fail "both collection clients must remain waiting"; sleep 0.1
  done
  supervisor=$(cat "$REMOTE_HOME/supervisor.pid")
  child=$(cat "$REMOTE_HOME/child.pid")
  kill -9 "$supervisor"
  wait_gone "$supervisor" || fail "the supervisor using the original lock must be gone"
  ! flock -n "$FM_HEAVY_HOST_LOCK" true || fail "native admission must stay closed while the orphan runs"
  HOME="$REMOTE_HOME" python3 "$RUNNER" busy 2 >/dev/null
  expect_code 12 "$?" "remote admission also counts the original slot's orphan"
  flock "$FM_HEAVY_HOST_LOCK" sh -c 'touch "$0"; until [ -e "$1" ]; do sleep 0.1; done' \
    "$CASE/native-started" "$CASE/native-release" >"$CASE/native.out" 2>&1 & native=$!
  touch "$REMOTE_HOME/leader-release"
  wait_gone "$(cat "$REMOTE_HOME/second.pid")" || fail "the orphaned group leader must exit"
  pid_alive "$child" || fail "a descendant with closed descriptors must still survive"
  ! flock -n "$FM_HEAVY_HOST_LOCK" true || fail "the original lock must outlive the command group's leader"
  assert_absent "$CASE/native-started" "the native caller cannot start a third job beside the descendant"
  touch "$CTL/release"
  wait "$second"; expect_code 70 "$?" "the original client reports its lost supervisor"
  wait_gone "$child" || fail "collection must stop the orphan's remaining descendant"
  wait_for "$CASE/native-started"
  pid_alive "$(cat "$REMOTE_HOME/first.pid")" || fail "the other remote job must keep running"
  HOME="$REMOTE_HOME" python3 "$RUNNER" busy 2 >/dev/null
  expect_code 12 "$?" "the native job and remaining remote job fill capacity"
  touch "$CASE/native-release"
  wait "$native" || fail "the unchanged native caller finishes normally"
  touch "$REMOTE_HOME/first-release"
  wait "$first" || fail "the other remote job completes normally: $(cat "$CASE/first.out")"
  [ "$(remote_starts)" -eq 2 ] || fail "only the two requested remote jobs may start"
  expect_host_clean "both remote jobs release their scratch and kernel locks"
  flock -n "$FM_HEAVY_HOST_LOCK" true || fail "the original kernel lock becomes reusable"
  pass "fm-heavy: native and remote admission wait for orphaned command descendants after supervisor loss"
}

test_abandoned_result_has_one_collector() {
  local first second collections
  unknown_job collectors 'echo original-output' 'runner.py (wait|status)'
  HOME="$REMOTE_HOME" python3 "$RUNNER" wait "$REMOTE_HOME/.fm-heavy-remote/$JOB" 20 >/dev/null
  new_candidate "echo next >> '$CASE/next-runs'"
  printf 'host fake-mac\nproject p\nhost-slots 2\n' > "$HOME_FM/config/heavy-remote"
  rule collecting pre "cd .fm-heavy-remote/$JOB && tar -cf - result.json" -1 \
    'if mkdir "$FAKE_SSH_CTL/collector" 2>/dev/null; then touch "$FAKE_SSH_CTL/collecting"; n=0; until [ -e "$FAKE_SSH_CTL/release" ]; do n=$((n + 1)); [ "$n" -le 200 ] || exit 1; sleep 0.1; done; fi'
  heavy --remote >"$CASE/first.out" 2>&1 & first=$!
  wait_for "$CTL/collecting"
  heavy --remote >"$CASE/second.out" 2>&1 & second=$!
  wait "$second" || fail "a competing collector runs its new candidate locally: $(cat "$CASE/second.out")"
  touch "$CTL/release"
  wait "$first" || fail "the original collector completes: $(cat "$CASE/first.out")"
  collections=$(grep -c "cd .fm-heavy-remote/$JOB && tar -cf - result.json" "$CTL/log")
  [ "$collections" -eq 1 ] || fail "an abandoned result is fetched only once, got $collections"
  jq -e '.outcome == "pass"' "$JOB_DIR/reconciled.json" >/dev/null || fail "the abandoned pass is preserved"
  [ "$(cat "$JOB_DIR/run.log")" = original-output ] || fail "the collected log retains its verified bytes"
  assert_absent "$OPEN" "the collected record closes once"
  expect_host_clean "the sole collector removes the abandoned scratch"
  [ "$(wc -l < "$CASE/next-runs")" -eq 2 ] || fail "both new candidates run exactly once"
  heavy --remote >"$CASE/third.out" 2>&1 || fail "the next request passes after reconciliation"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "reconciliation releases its lock"
  pass "fm-heavy: concurrent lanes serialize abandoned-result collection and preserve the outcome"
}

test_runner_reconcile_ages_out_a_dead_start() {
  local d
  setup deadstart 'true'
  d=$REMOTE_HOME/.fm-heavy-remote/deadstart
  mkdir -p "$d"
  printf '{"timeout_s": 60}' > "$d/manifest.json"
  : > "$d/started"
  [ "$(HOME="$REMOTE_HOME" python3 "$RUNNER" reconcile "$d")" = preparing ] || fail "a recent start may still be in flight"
  touch -d '2 minutes ago' "$d/started"
  [ "$(HOME="$REMOTE_HOME" python3 "$RUNNER" reconcile "$d")" = lost ] || fail "a start with no owner past the job's timeout is dead"
  pass "fm-heavy-remote-runner: a start that died before recording an owner cannot hold the destination for ever"
}

test_runner_refuses_bad_input() {
  local d
  setup runner 'true'
  d=$REMOTE_HOME/.fm-heavy-remote/bad
  mkdir -p "$d"
  git -C "$REPO" bundle create "$d/src.bundle" HEAD >/dev/null 2>&1
  jq -n --arg sha "$SHA" \
    '{id: "bad", sha: $sha, command_sha256: "x", bundle_sha256: "y", timeout_s: 20, argv: ["true"]}' > "$d/manifest.json"
  HOME="$REMOTE_HOME" python3 "$RUNNER" start "$d" >/dev/null 2>&1; expect_code 10 "$?" "a wrong digest"
  [ ! -e "$d/owner.json" ] && [ ! -e "$d/work" ] || fail "a refused start must launch and check out nothing"
  HOME="$REMOTE_HOME" python3 "$RUNNER" status /tmp >/dev/null 2>&1; expect_code 10 "$?" "a directory outside the job root"
  pass "fm-heavy-remote-runner: digest mismatches and foreign directories are refused before anything runs"
}

test_signalled_wrapper_stops_only_its_job() {
  local pid n=0 foreign
  setup signalled 'sleep 1; sleep 300 & echo $! > "$HOME/child.pid"; sleep 300'
  sleep 300 &
  foreign=$!
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" \
    exec setsid env --default-signal=INT "$HEAVY" --class test --project p --remote -- bash t/job.sh >/dev/null 2>&1) &
  pid=$!
  until [ -s "$REMOTE_HOME/child.pid" ]; do n=$((n + 1)); [ "$n" -le 100 ] || fail "the job never started"; sleep 0.1; done
  kill -TERM -- "-$pid"
  wait "$pid"
  expect_code 143 "$?" "a signalled wrapper"
  expect_record '.outcome == "cancelled" and .exit == 143 and .host == "fake-mac"' "cancelled record"
  wait_gone "$(cat "$REMOTE_HOME/child.pid")" || fail "the job's own process must be stopped"
  pid_alive "$foreign" || fail "a process the job does not own must survive"
  kill "$foreign" 2>/dev/null; wait "$foreign" 2>/dev/null
  expect_host_clean "scratch after a cancelled job"
  pass "fm-heavy --remote: a signalled wrapper stops its own job, records it, and leaves the rest alone"
}

test_cancelled_on_host_is_never_green() {
  local pid
  setup hostcancel 'trap "exit 0" TERM; echo $PPID > "$HOME/supervisor.pid"; sleep 300 & wait'
  heavy --remote >/dev/null 2>&1 &
  pid=$!
  wait_for "$REMOTE_HOME/supervisor.pid"
  kill -TERM "$(cat "$REMOTE_HOME/supervisor.pid")"
  wait "$pid"
  expect_code 143 "$?" "a job stopped on the host whose command traps TERM and exits 0"
  expect_record '.outcome == "cancelled" and .exit == 143 and .host == "fake-mac"' "host-cancelled record"
  expect_host_clean "scratch after a job cancelled on the host"

  # A logout signals the supervisor and the command together, so the command can
  # be gone before the supervisor next looks at it.
  setup hostcancelboth 'trap "exit 0" TERM; echo $$ > "$HOME/command.pid"; echo $PPID > "$HOME/supervisor.pid"; sleep 300 & wait'
  heavy --remote >/dev/null 2>&1 &
  pid=$!
  wait_for "$REMOTE_HOME/supervisor.pid"
  kill -TERM "$(cat "$REMOTE_HOME/supervisor.pid")" "$(cat "$REMOTE_HOME/command.pid")"
  wait "$pid"
  expect_code 143 "$?" "a job whose supervisor and command were stopped together"
  expect_record '.outcome == "cancelled" and .exit == 143 and .host == "fake-mac"' "record of a job stopped together"
  expect_host_clean "scratch after a job stopped together"
  pass "fm-heavy --remote: a job cancelled on the host is never green, even when its command exits 0"
}

test_zombie_group_eperm_keeps_the_result() {
  local shim=$TMP_ROOT/macos-killpg
  mkdir -p "$shim"
  # macOS answers EPERM for a group holding only zombies; Linux does not, so every
  # killpg after the SIGKILL answers that way here.
  cat > "$shim/sitecustomize.py" <<'PY'
import os
import signal

real_killpg = os.killpg
killed = []


def killpg(group, sig):
    if killed:
        raise PermissionError(1, "Operation not permitted")
    real_killpg(group, sig)
    if sig == signal.SIGKILL:
        killed.append(group)


os.killpg = killpg
PY
  setup eperm 'trap "" TERM; sleep 300' 1
  PYTHONPATH=$shim heavy --remote >/dev/null 2>&1
  expect_code 124 "$?" "a job that outlives TERM on a host answering EPERM for its zombie group"
  expect_record '.outcome == "timeout" and .exit == 124' "EPERM timeout record"
  expect_host_clean "scratch after an EPERM group"
  pass "fm-heavy-remote-runner: EPERM from a group of zombies means the group is gone, so the result is still published"
}

test_unterminated_config_last_line() {
  setup lastline 'sleep 4' 
  printf 'host fake-mac\ncommand p -- bash t/job.sh\ntimeout 1' > "$HOME_FM/config/heavy-remote"
  heavy --remote >/dev/null 2>&1; expect_code 124 "$?" "an unterminated timeout line must apply"
  expect_record '.outcome == "timeout"' "timeout from the last config line"
  pass "fm-heavy --remote: the last config line counts without a trailing newline"
}

test_signal_during_eligibility_never_runs_locally() {
  local pid n=0
  setup eligibility "echo ran >> $TMP_ROOT/eligibility/ran"
  rule slowprobe pre '^true$' 1 'sleep 3'
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" \
    exec setsid env --default-signal=INT "$HEAVY" --class test --project p --remote -- bash t/job.sh >/dev/null 2>&1) &
  pid=$!
  until [ -s "$CTL/log" ]; do n=$((n + 1)); [ "$n" -le 100 ] || fail "the probe never started"; sleep 0.1; done
  kill -TERM -- "-$pid"
  wait "$pid"
  expect_code 143 "$?" "a job signalled while its destination is being probed"
  expect_record '.outcome == "cancelled" and .exit == 143 and .fallback == null' "cancelled record"
  [ ! -e "$CASE/ran" ] || fail "a signalled job must not run locally"
  [ "$(wc -l < "$LOG")" -eq 1 ] || fail "one record for the one job: $(cat "$LOG")"
  expect_host_clean "nothing may reach the host"
  pass "fm-heavy --remote: a signal while the destination is probed or the bundle made cancels the job instead of running it locally"
}

test_wrapper_only_signal_never_runs_locally() {
  local pid
  setup wrapperonly "echo ran >> $TMP_ROOT/wrapperonly/ran"
  # The host is down, so the driver falls back; only the wrapper hears the signal.
  rule slowprobe partial '^true$' 1 ': > "$HOME/probing"; sleep 1'
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" \
    exec "$HEAVY" --class test --project p --remote -- bash t/job.sh >/dev/null 2>&1) &
  pid=$!
  wait_for "$REMOTE_HOME/probing"
  kill -TERM "$pid"
  wait "$pid"
  expect_code 143 "$?" "a wrapper signalled while its driver falls back"
  expect_record '.host == "local" and .started_at == null and .exit == null and .slot == null' "record of a job that never ran"
  [ ! -e "$CASE/ran" ] || fail "a signalled job must not run locally"
  [ "$(wc -l < "$LOG")" -eq 1 ] || fail "one record for the one job: $(cat "$LOG")"
  pass "fm-heavy --remote: a signal only the wrapper hears still stops a fallback from running locally"
}

# stop_group_at <file>: start the job in its own process group, then TERM the group
# once <file> appears. Returns the wrapper's status.
stop_group_at() {
  local pid
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" \
    exec setsid env --default-signal=INT "$HEAVY" --class test --project p --remote -- bash t/job.sh >/dev/null 2>&1) &
  pid=$!
  wait_for "$1"
  kill -TERM -- "-$pid"
  wait "$pid"
}
# slow_verification: checking run.log leaves $HOME_FM/verifying and takes 3 seconds.
slow_verification() {
  printf '%s\n' '#!/usr/bin/env bash' \
    'case "$*" in *run.log*) : > "$FM_HOME/verifying"; sleep 3 ;; esac' \
    "exec $(command -v sha256sum) \"\$@\"" > "$FAKEBIN/sha256sum"
  chmod +x "$FAKEBIN/sha256sum"
}

test_signal_during_collection_is_cancelled() {
  setup collectsignal 'echo output-line'
  rule slowcollect pre 'tar -cf - result.json' 1 ': > "$HOME/collecting"; sleep 3'
  stop_group_at "$REMOTE_HOME/collecting"
  expect_code 143 "$?" "a job signalled during collection"
  expect_record '.outcome == "cancelled" and .exit == 143 and .host == "fake-mac"' "record of a job signalled during collection"
  expect_host_clean "scratch after a signal during collection"

  # The transfer finished but unpacking is still running when the stop arrives.
  setup extractsignal 'echo output-line'
  printf '%s\n' '#!/usr/bin/env bash' \
    'case "$*" in *collect.tar*) case "$*" in *-xf*) : > "$FM_HOME/extracting"; sleep 3 ;; esac ;; esac' \
    "exec $(command -v tar) \"\$@\"" > "$FAKEBIN/tar"
  chmod +x "$FAKEBIN/tar"
  stop_group_at "$HOME_FM/extracting"
  expect_code 143 "$?" "a job signalled during result extraction"
  expect_record '.outcome == "cancelled" and .exit == 143' "record of a job signalled during result extraction"

  # Everything is collected and the stop arrives while the result is being checked.
  setup verifysignal 'echo output-line'
  slow_verification
  stop_group_at "$HOME_FM/verifying"
  expect_code 143 "$?" "a job signalled during result verification"
  expect_record '.outcome == "cancelled" and .exit == 143' "record of a job signalled during result verification"
  expect_host_clean "scratch after a signal during result verification"

  # Every check held and the stop arrives while the host is being cleaned.
  setup cleanupsignal 'echo output-line'
  rule slowcleanup pre 'runner.py cleanup' 1 ': > "$HOME/cleaning"; sleep 3'
  stop_group_at "$REMOTE_HOME/cleaning"
  expect_code 143 "$?" "a job signalled during the final cleanup"
  expect_record '.outcome == "cancelled" and .exit == 143' "record of a job signalled during the final cleanup"
  assert_absent "$HOME_FM/state/heavy-remote/unknown-fake-mac/$(last_record | jq -r .job).json" "the record closes after a signal during the final cleanup"
  expect_host_clean "scratch after a signal during the final cleanup"
  pass "fm-heavy --remote: a signal from collection to the final cleanup cancels the job instead of judging its result"
}

test_signal_during_reconcile_keeps_the_record() {
  unknown_job reconcilesignal 'echo run' 'runner.py (wait|status)'
  HOME="$REMOTE_HOME" python3 "$RUNNER" wait "$REMOTE_HOME/.fm-heavy-remote/$JOB" 20 >/dev/null
  new_candidate 'echo next'
  slow_verification
  stop_group_at "$HOME_FM/verifying"
  expect_code 143 "$?" "a request signalled while it checks an earlier job"
  expect_record ".outcome == \"cancelled\" and .exit == 143 and .job != \"$JOB\"" "record of a request signalled during reconciliation"
  assert_present "$OPEN" "the earlier job's record stays open"
  assert_absent "$JOB_DIR/reconciled.json" "a stopped check closes nothing"
  [ "$(remote_starts)" -eq 1 ] || fail "a signalled request must not start a new job: $(cat "$CTL/log")"
  pass "fm-heavy --remote: a signal while an earlier job is checked leaves its record open and starts nothing"
}

test_killed_check_is_never_a_pass() {
  setup killedcheck 'echo output-line'
  printf '%s\n' '#!/usr/bin/env bash' \
    'case "$*" in *"-e --arg id"*) kill -TERM "$PPID" ;; esac' \
    "exec $(command -v jq) \"\$@\"" > "$FAKEBIN/jq"
  chmod +x "$FAKEBIN/jq"
  heavy --remote >/dev/null 2>&1
  expect_code 65 "$?" "a job whose result check was killed"
  expect_record '.outcome == "rejected" and .exit == 65' "record of a job whose result check was killed"
  pass "fm-heavy --remote: a result check that dies on its own rejects the result"
}

test_dropped_collection_is_reconciled() {
  setup collectdrop 'echo output-line'
  # One dropped collection: the finished job is collected on the next attempt.
  rule c drop 'tar -cf - result.json' 1
  heavy --remote >"$CASE/out" 2>&1 || fail "a finished job must survive one dropped collection: $(cat "$CASE/out")"
  assert_contains "$(cat "$CASE/out")" output-line "the log is relayed"
  expect_record '.outcome == "pass" and .exit == 0' "collected after a reconnect"
  assert_present "$HOME_FM/state/heavy-remote/$(last_record | jq -r .job)/result.json" "the result is kept locally"
  expect_host_clean "scratch is removed only after the collection"

  # The host stays unreachable for the collection: the result is kept there, the job unknown.
  setup collectgone 'echo output-line'
  rule c drop 'tar -cf - result.json' -1
  heavy --remote >/dev/null 2>&1; expect_code 75 "$?" "a result that cannot be fetched"
  expect_record '.outcome == "unknown" and .exit == 75' "unknown record"
  assert_present "$REMOTE_HOME/.fm-heavy-remote/$(last_record | jq -r .job)/result.json" "the only copy of the result is kept on the host"
  assert_present "$HOME_FM/state/heavy-remote/unknown-fake-mac/$(last_record | jq -r .job).json" "the record stays open"
  # Back again: the next request collects it for its own record, cleans up and runs.
  rm "$CTL/rules/c"
  heavy --remote >/dev/null 2>&1 || fail "the next request must reconcile and pass"
  expect_record '.outcome == "pass"' "the next job"
  jq -e '.outcome == "pass"' "$HOME_FM/state/heavy-remote/$(jq -r .job "$LOG" | head -1)/reconciled.json" >/dev/null     || fail "the earlier job's result must be collected for its own record"
  expect_host_clean "the earlier job's scratch after reconciliation"
  pass "fm-heavy --remote: a dropped collection is retried, and an unreachable one keeps the result for reconciliation"
}

test_partial_transfer_is_cleaned() {
  local case_name cut
  # The connection dropped mid-transfer, so what reached the host never started.
  for case_name in junk-bundle truncated-runner no-runner; do
    case "$case_name" in
      junk-bundle) cut='cp "$RUNNER_SRC" "$d/runner.py"; echo junk > "$d/src.bundle"' ;;
      truncated-runner) cut='head -c 100 "$RUNNER_SRC" > "$d/runner.py"' ;;
      no-runner) cut=': > "$d/started"' ;;
    esac
    setup "partial-$case_name" "echo ran >> $TMP_ROOT/partial-$case_name/ran"
    rule p partial 'tar -xf' 1 'd=$(printf "%s" "$CMD" | sed -n "s/.*mkdir -p \([^ ]*\) .*/\1/p"); mkdir -p "$d"; '"$cut"
    heavy --remote >/dev/null 2>&1 || fail "$case_name: a transfer that never started falls back to a local run"
    expect_record '.host == "local" and .fallback == "transfer-failed"' "$case_name: transfer-failed fallback"
    [ "$(wc -l < "$CASE/ran")" -eq 1 ] || fail "$case_name: the fallback runs the command once"
    expect_host_clean "$case_name: the partial job directory must be removed"
    [ -z "$(ls -A "$HOME_FM/state/heavy-remote/unknown-fake-mac")" ] || fail "$case_name: no record is left open"
    heavy --remote >/dev/null 2>&1 || fail "$case_name: the next request must run on the host"
    expect_record '.host == "fake-mac" and .outcome == "pass"' "$case_name: the destination stays usable"
  done
  pass "fm-heavy --remote: a transfer cut short leaves nothing on the host and the destination usable"
}

test_summary_compares_hosts() {
  local log=$TMP_ROOT/summary.jsonl out
  cat > "$log" <<'EOF'
{"task":"a","project":"p","class":"test","requested_at":100,"wait_s":1900,"run_s":25,"exit":0,"peak_memory_bytes":null}
{"task":"b","project":"p","class":"test","requested_at":200,"wait_s":0,"run_s":22,"exit":0,"peak_memory_bytes":null,"host":"fm-mac","prepare_s":6,"collect_s":1,"outcome":"pass"}
{"task":"c","project":"p","class":"test","requested_at":300,"wait_s":0,"run_s":24,"exit":0,"peak_memory_bytes":null,"host":"fm-mac","prepare_s":8,"collect_s":1,"outcome":"pass"}
EOF
  out=$("$SUMMARY" --log "$log") || fail "summary failed"
  printf '%s\n' "$out" | awk '$1 == "p" && $2 == "test" && $3 == 1 && $5 == 1900 && $7 == 25 && $12 == "local" && $13 == "unknown" && $14 == "unknown" { ok = 1 } END { exit !ok }' \
    || fail "the local row is wrong: $out"
  printf '%s\n' "$out" | awk '$1 == "p" && $2 == "test" && $3 == 2 && $5 == 0 && $7 == 23 && $12 == "fm-mac" && $13 == 7 && $14 == 1 { ok = 1 } END { exit !ok }' \
    || fail "the remote row is wrong: $out"
  pass "fm-heavy-summary: local and remote jobs get their own rows with preparation and collection time"
}

# Hold a fake local slot only until the calling test releases its descriptor.
hold_local() {
  exec 4>>"$LOCK"
  flock 4
}
release_local() { exec 4>&-; }

observe_local_queue() {
  # Report each try for a local slot without relying on scheduler timing.
  cat > "$FAKEBIN/flock" <<'SH'
#!/usr/bin/env bash
[ "$*" != "-n 9" ] || touch "$FAKE_SSH_CTL/local-waiting"
SH
  printf 'exec %q "$@"\n' "$(command -v flock)" >> "$FAKEBIN/flock"
  chmod +x "$FAKEBIN/flock"
}

test_scoped_offload() {
  local bad out pid
  setup offload 'echo remote-or-local'
  printf 'host fake-mac\ncommand p -- bash t/job.sh\ncommand other -- bash t/other.sh\noffload\n' > "$HOME_FM/config/heavy-remote"
  heavy >/dev/null 2>&1 || fail "a free local slot stays local"
  expect_record '.host == "local" and .fallback == null' "free local slot"
  hold_local
  heavy >/dev/null 2>&1 || fail "a busy local slot offloads an approved project"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "automatic offload"
  release_local
  heavy --class e2e --remote >/dev/null 2>&1 || fail "approved e2e"
  expect_record '.class == "e2e" and .host == "fake-mac"' "e2e record"
  for bad in 'slots 1' 'offload yes' 'offload\noffload' 'command p --' 'command p -- bash t/job.sh' 'command bash t/job.sh'; do
    printf 'host fake-mac\ncommand p -- bash t/job.sh\noffload\n%b\n' "$bad" > "$HOME_FM/config/heavy-remote"
    heavy >/dev/null 2>&1; expect_code 2 "$?" "malformed scoped config $bad"
  done
  # Unapproved commands stay in the local queue without ever contacting SSH.
  setup otherproject 'echo local'
  observe_local_queue
  printf 'host fake-mac\ncommand other -- bash t/job.sh\noffload\n' > "$HOME_FM/config/heavy-remote"
  hold_local
  heavy >"$CASE/out" 2>&1 4>&- & pid=$!
  wait_for "$CTL/local-waiting"
  [ ! -s "$CTL/log" ] || fail "another project's approval may not contact the host"
  [ ! -s "$LOG" ] || fail "the unapproved job must wait for the local slot"
  release_local
  wait "$pid" || fail "other project local run"
  expect_record '.host == "local" and .fallback == null' "approval scoped to another project"
  # A build's output has to exist here, so a busy local slot never offloads one.
  setup buildstays 'echo local'
  observe_local_queue
  printf 'host fake-mac\ncommand p -- bash t/job.sh\noffload\n' > "$HOME_FM/config/heavy-remote"
  hold_local
  heavy --class build >"$CASE/out" 2>&1 4>&- & pid=$!
  wait_for "$CTL/local-waiting"
  [ ! -s "$CTL/log" ] || fail "a build may not contact the host"
  release_local
  wait "$pid" || fail "local build"
  expect_record '.class == "build" and .host == "local" and .fallback == null' "build stays local"
  # A down host records its fallback when the local slot frees first.
  setup autodown 'echo local'
  printf 'host fake-mac\ncommand p -- bash t/job.sh\noffload\n' > "$HOME_FM/config/heavy-remote"
  rule down drop . -1
  hold_local
  heavy >"$CASE/out" 2>&1 4>&- & pid=$!
  wait_for "$CTL/log"
  release_local
  wait "$pid" || fail "down-host fallback"
  expect_record '.host == "local" and .fallback == "unreachable" and .exit == 0' "automatic unreachable fallback"
  pass "fm-heavy: scoped approvals, automatic offload, classes and malformed refusal"
}

test_bad_config_refuses_only_offload() {
  local err conf conf_body
  setup badconf 'echo local-ran'
  conf=$HOME_FM/config/heavy-remote
  printf 'host fake-mac\ncommand p -- bash t/job.sh\noffload\nsurprise 1\n' > "$conf"
  heavy 2>"$CASE/err" >/dev/null; expect_code 2 "$?" "an approved offload command with a malformed config"
  err=$(cat "$CASE/err")
  assert_contains "$err" "malformed $conf: invalid line 4" "the refusal names the file and the bad line"
  [ ! -s "$LOG" ] || fail "a refused offload must write no record"
  for conf_body in 'host fake-mac\ncommand p -- bash t/job.sh\nsurprise 1\n' \
    'host fake-mac\ncommand other -- bash t/job.sh\noffload\nsurprise 1\n'; do
    # shellcheck disable=SC2059 # the cases are printf formats
    printf "$conf_body" > "$conf"
    heavy >"$CASE/out" 2>"$CASE/err" || fail "a job that would not offload runs locally: $(cat "$CASE/err")"
    assert_contains "$(cat "$CASE/out")" local-ran "the local job ran"
    [ "$(grep -c 'fm-heavy.sh: warning' "$CASE/err")" = 1 ] || fail "one warning expected: $(cat "$CASE/err")"
    assert_contains "$(cat "$CASE/err")" "malformed $conf: invalid line" "the warning names the file and problem"
    expect_record '.host == "local" and .exit == 0 and .slot == 1' "local run beside a malformed config"
  done
  heavy --class build >/dev/null 2>&1 || fail "a build runs locally beside a malformed config"
  if [ "$(id -u)" != 0 ]; then
    printf 'host fake-mac\ncommand p -- bash t/job.sh\noffload\n' > "$conf"
    chmod 000 "$conf"
    heavy >/dev/null 2>"$CASE/err" || fail "an unreadable config must not stop local jobs: $(cat "$CASE/err")"
    err=$(cat "$CASE/err")
    assert_contains "$err" "warning: cannot read $conf" "the warning names the unreadable file"
    case "$err" in *--remote*) fail "the warning must not mention --remote when it was not passed: $err" ;; esac
    heavy --remote >/dev/null 2>"$CASE/err"; expect_code 2 "$?" "--remote with an unreadable config"
    assert_contains "$(cat "$CASE/err")" "cannot read $conf" "the --remote refusal names the unreadable file"
    chmod 600 "$conf"
  fi
  [ ! -s "$CTL/log" ] || fail "a bad config must never reach the host"
  pass "fm-heavy: a bad config refuses only offloading jobs; other jobs warn once and run locally"
}

# Report each check of the remote slot, so a test can see a queued job re-check it.
observe_remote_checks() {
  cat > "$FAKEBIN/flock" <<'SH'
#!/usr/bin/env bash
[ "$*" != "-n 8" ] || touch "$FAKE_SSH_CTL/remote-checked"
SH
  printf 'exec %q "$@"\n' "$(command -v flock)" >> "$FAKEBIN/flock"
  chmod +x "$FAKEBIN/flock"
}
hold_remote() {
  exec 3>>"$LOCK.remote.fake-mac"
  flock 3
}
release_remote() { exec 3>&-; }
# Wait until the job has checked the remote slot again after its first look.
wait_for_recheck() {
  wait_for "$CTL/remote-checked"
  rm "$CTL/remote-checked"
  wait_for "$CTL/remote-checked"
}

test_queued_job_moves_to_the_freed_host() {
  local pid
  setup drain 'echo ran >> "$HOME/runs"'
  observe_remote_checks
  printf 'host fake-mac\ncommand p -- bash t/job.sh\noffload\n' > "$HOME_FM/config/heavy-remote"
  hold_local
  hold_remote
  heavy >"$CASE/out" 2>&1 3>&- 4>&- & pid=$!
  wait_for_recheck
  [ ! -s "$LOG" ] || fail "the job must still be queued: $(cat "$LOG")"
  release_remote
  wait_for "$LOG"
  wait "$pid" || fail "a queued job must pass on the freed host: $(cat "$CASE/out")"
  release_local
  expect_record '.host == "fake-mac" and .outcome == "pass" and .fallback == null and .wait_s >= 0' "drained job"
  [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "the moved job runs once"

  # A host that was unreachable at admission is tried again while the job queues.
  setup recovered 'echo ran >> "$HOME/runs"'
  printf 'host fake-mac\ncommand p -- bash t/job.sh\noffload\n' > "$HOME_FM/config/heavy-remote"
  rule blip drop '^true$' 1
  hold_local
  FM_HEAVY_REMOTE_RECHECK=0 heavy >"$CASE/out" 2>&1 3>&- 4>&- & pid=$!
  wait_for "$LOG"
  wait "$pid" || fail "a recovered host must take the queued job: $(cat "$CASE/out")"
  release_local
  expect_record '.host == "fake-mac" and .outcome == "pass" and .fallback == null' "recovered host"

  # Dirty work can also leave the local queue through automatic offload.
  setup stilldirty 'test -f untracked-change'
  printf 'host fake-mac\ncommand p -- bash t/job.sh\noffload\n' > "$HOME_FM/config/heavy-remote"
  echo dirty > "$REPO/untracked-change"
  hold_local
  heavy >"$CASE/out" 2>&1 3>&- 4>&- & pid=$!
  wait_for "$LOG"
  wait "$pid" || fail "dirty tree offload: $(cat "$CASE/out")"
  release_local
  expect_record '.host == "fake-mac" and .snapshot == true and .outcome == "pass"' "dirty tree offloads"
  pass "fm-heavy: queued approved jobs, including dirty work, move to the free host"
}

test_queued_job_signal_runs_nowhere() {
  setup queuedstop "echo ran >> $TMP_ROOT/queuedstop/ran"
  observe_remote_checks
  hold_local
  hold_remote
  stop_group_at "$CTL/remote-checked"
  expect_code 143 "$?" "a job signalled while checking both queues"
  release_remote
  release_local
  expect_record '.host == "local" and .started_at == null and .exit == null' "queued record"
  [ ! -e "$CASE/ran" ] || fail "a signalled job must not run"
  [ ! -s "$CTL/log" ] || fail "a signalled job must not reach the host"
  pass "fm-heavy: a signal while a job checks both queues stops it before it runs anywhere"
}

# Queues a job in the background once it holds a ticket; $! is the wrapper's subshell.
queue_heavy() {  # <tickets expected> [args before --]
  local n=0 want=$1
  shift
  heavy "$@" >"$CASE/out.$want" 2>&1 3>&- 4>&- 5>&- &
  until [ "$(find "$LOCK.tickets" -name '[01].*' 2>/dev/null | wc -l)" -eq "$want" ]; do
    n=$((n + 1)); [ "$n" -le 100 ] || fail "job $want never took a ticket"; sleep 0.1
  done
}

test_queue_order_with_remote_jobs() {
  local a b c pid
  # The oldest waiter gets the local slot even though the host could take it too,
  # and jobs waiting for the host go in arrival order.
  setup mixedorder 'echo "$HOME" >> "$ORDER"; sleep 0.5'
  export ORDER=$CASE/order
  hold_local; hold_remote
  queue_heavy 1 --remote --task both; a=$!
  queue_heavy 2 --task here; b=$!
  queue_heavy 3 --remote-only --task there; c=$!
  sleep 2.5
  [ ! -s "$LOG" ] || fail "nothing may run while both are held: $(cat "$LOG")"
  release_local
  wait "$a" || fail "oldest job: $(cat "$CASE/out.1")"
  wait "$b" || fail "second job: $(cat "$CASE/out.2")"
  jq -se 'map(.task) == ["both", "here"] and all(.host == "local")' "$LOG" >/dev/null || fail "local order: $(cat "$LOG")"
  queue_heavy 2 --remote-only --task last; b=$!
  queue_heavy 3 --remote-only --priority --task urgent; a=$!
  release_remote
  for pid in "$a" "$b" "$c"; do wait "$pid" || fail "remote jobs: $(cat "$CASE"/out.*)"; done
  jq -se '.[2:] | map(.task) == ["urgent", "there", "last"] and all(.host == "fake-mac")' "$LOG" >/dev/null \
    || fail "remote order: $(cat "$LOG")"
  unset ORDER

  # A job the host is already running keeps its ticket but holds up nobody here.
  setup remoterunning 'if [ "$HOME" = "$FAKE_SSH_HOME" ]; then touch "$HOME/started"; until [ -e "$HOME/release" ]; do sleep 0.1; done; fi'
  queue_heavy 1 --remote; a=$!
  wait_for "$REMOTE_HOME/started"
  timeout 20 env PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" "$HEAVY" --class test -- true \
    || fail "a job running on the host must not block the local slot"
  : > "$REMOTE_HOME/release"
  wait "$a" || fail "remote job: $(cat "$CASE/out.1")"
  pass "fm-heavy: local and remote slots each go to the oldest job that can use them"
}

test_remote_only_container_jobs() {
  local obstacle pid
  for obstacle in client host unreachable; do
    # The configured timeout does not limit the wait for the host.
    setup "remote-only-$obstacle" 'if [ "$HOME" != "$FAKE_SSH_HOME" ]; then touch "$LOCAL_RAN"; fi' 3
    export LOCAL_RAN=$CASE/local-ran
    observe_remote_checks
    case "$obstacle" in
      client) hold_remote ;;
      host) hold_host ;;
      unreachable) rule down drop '^true$' -1 ;;
    esac
    FM_HEAVY_REMOTE_RECHECK=0 heavy --remote-only > "$CASE/out" 2>&1 3>&- 4>&- 5>&- & pid=$!
    wait_for_recheck
    sleep 4
    [ ! -s "$LOG" ] || fail "a remote-only job must keep waiting ($obstacle): $(cat "$LOG")"
    case "$obstacle" in
      client) release_remote ;;
      host) release_host ;;
      unreachable) rm "$CTL/rules/down" ;;
    esac
    wait "$pid" || fail "remote-only after $obstacle: $(cat "$CASE/out")"
    expect_record '.host == "fake-mac" and .outcome == "pass" and .wait_s >= 3' "remote-only after $obstacle"
    assert_absent "$LOCAL_RAN" "a remote-only job never runs here"
  done
  # A reason that waiting cannot clear ends the job instead of running it here.
  setup remote-only-refused 'touch "$LOCAL_RAN"'
  mkdir "$REPO/sub"
  (cd "$REPO/sub" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" \
    FAKE_SSH_HOME="$REMOTE_HOME" "$HEAVY" --class test --project p --remote-only -- bash t/job.sh) >"$CASE/out" 2>&1
  expect_code 65 "$?" "a remote-only job the host cannot take"
  assert_grep "cannot take this remote-only job (not-repository-root)" "$CASE/out" "the refusal gives the reason"
  expect_record '.host == "fake-mac" and .outcome == "rejected" and .entry_kind == "not-started" and .fallback == "not-repository-root"' "refused remote-only record"
  heavy --remote-only --class build >"$CASE/out" 2>&1; expect_code 2 "$?" "an unapproved remote-only build"
  unset LOCAL_RAN
  pass "fm-heavy --remote-only: a container job waits for the host and never runs here"
}

make_node_project() {
  # Local fallback is observable and does not need this fixture's host-only modules.
  { printf '%s\n' 'if [ "$HOME" != "$FAKE_SSH_HOME" ]; then echo local >> "$FAKE_SSH_CTL/local-runs"; exit 0; fi'; cat "$REPO/t/job.sh"; } > "$CASE/job"
  mv "$CASE/job" "$REPO/t/job.sh"
  cat > "$REPO/package.json" <<'JSON'
{"engines":{"node":">=20 <23","pnpm":"^9.0.0"},"packageManager":"pnpm@9.1.0","scripts":{"e2e":"playwright test"}}
JSON
  printf 'lockfileVersion: 9\n' > "$REPO/pnpm-lock.yaml"
  printf '22\n' > "$REPO/.nvmrc"
  cat > "$FAKEBIN/node" <<'SH'
#!/usr/bin/env bash
[ "${FAKE_NODE_MISSING:-}" != 1 ] || exit 127
echo "${FAKE_NODE_VERSION:-v22.1.0}"
SH
  cat > "$FAKEBIN/pnpm" <<'SH'
#!/usr/bin/env bash
[ "${FAKE_PNPM_MISSING:-}" != 1 ] || exit 127
if [ "$1" = --version ]; then echo "${FAKE_MANAGER_VERSION:-9.1.0}"; exit; fi
printf '%s\n' "$*" >> "$HOME/install.log"
[ "${FAKE_INSTALL_FAIL:-}" != 1 ] || exit 42
[ "${FAKE_INSTALL_HANG:-}" != 1 ] || sleep 300
if [ "$1" = install ] || [ "$1" = ci ]; then mkdir -p node_modules; echo ready > node_modules/proof; fi
SH
  chmod +x "$FAKEBIN/node" "$FAKEBIN/pnpm"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m dependencies
}

test_precommand_cancellation_classification() {
  local mode pid job jdir out duplicate first
  for mode in direct reconciled; do
    setup "precommand-cancel-$mode" 'echo ran >> "$HOME/ran"'
    make_node_project
    if [ "$mode" = reconciled ]; then rule gone drop 'runner.py (wait|status)' -1; fi
    FAKE_INSTALL_HANG=1 heavy --remote >"$CASE/out" 2>&1 &
    pid=$!
    wait_for "$REMOTE_HOME/install.log"
    job=$(basename "$HOME_FM/state/heavy-remote/unknown-fake-mac/"*.json .json)
    jdir=$HOME_FM/state/heavy-remote/$job
    if [ "$mode" = reconciled ]; then
      wait "$pid"
      expect_code 75 "$?" "unreachable preparation cancellation"
      expect_record '.entry_kind == "unknown" and .outcome == "unknown"' "unverified preparation record"
      first=$(last_record)
      out=$("$SUMMARY" --executions --log "$LOG") || fail "unresolved preparation summary"
      printf '%s\n' "$out" | awk 'NR == 2 {ok = ($4 == 0 && $5 == 1)} END {exit !ok}' \
        || fail "unverified preparation must remain unknown: $out"
      rm "$CTL/rules/gone"
    fi
    HOME="$REMOTE_HOME" python3 "$RUNNER" cancel "$REMOTE_HOME/.fm-heavy-remote/$job" >/dev/null \
      || fail "cancel dependency preparation"
    if [ "$mode" = direct ]; then
      wait "$pid"
      expect_code 143 "$?" "verified preparation cancellation"
      expect_record '.outcome == "cancelled" and .entry_kind == "not-started"
        and .command_started_at == null and .command_exit == null and .fallback == null' "verified pre-command cancellation record"
    else
      [ ! -e "$REMOTE_HOME/ran" ] || fail "cancelled preparation must never launch the command"
      heavy --remote >"$CASE/next-out" 2>&1 || fail "reconcile cancellation and run next command"
      jq -e '.outcome == "cancelled"' "$jdir/reconciled.json" >/dev/null || fail "cancelled result must be reconciled"
      [ "$(head -1 "$LOG")" = "$first" ] || fail "reconciliation must preserve the original ledger row"
      [ "$(wc -l < "$REMOTE_HOME/ran")" -eq 1 ] || fail "only the subsequent command may run"
      duplicate=$(last_record)
      printf '%s\n' "$duplicate" >> "$LOG"
      printf '%s\n' "$duplicate" | jq -c '.entry_kind = "reattachment" | .execution_id = "attachment"' >> "$LOG"
    fi
    jq -e '.outcome == "cancelled" and .preparation_step == "dependencies" and .command_started_at == null' \
      "$jdir/result.json" >/dev/null || fail "cancellation must occur during dependency preparation"
    [ ! -e "$CTL/local-runs" ] || fail "pre-command cancellation must not fall back locally"
    out=$("$SUMMARY" --executions --log "$LOG") || fail "verified preparation cancellation summary"
    if [ "$mode" = direct ]; then
      [ ! -e "$REMOTE_HOME/ran" ] || fail "cancelled preparation must not run the command"
      [ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] || fail "not-started jobs must be excluded: $out"
    else
      printf '%s\n' "$out" | awk 'NR == 2 {ok = ($4 == 1 && $5 == 0)} END {exit !(ok && NR == 2)}' \
        || fail "reconciled pre-command cancellation must not count as execution or unknown: $out"
    fi
    assert_absent "$REMOTE_HOME/.fm-heavy-remote/$job" "pre-command cancellation scratch"
    assert_absent "$REMOTE_HOME/.fm-heavy-remote/$(last_record | jq -r .job)" "subsequent command scratch"
    [ -z "$(ls -A "$HOME_FM/state/heavy-remote/unknown-fake-mac")" ] || fail "verified cancellation must close the open record"
  done
  pass "fm-heavy: verified pre-command cancellations are not-started directly and after reconciliation"
}

test_dependency_cache_and_failures() {
  local out
  setup dependencies 'test -f node_modules/proof && echo tested >> "$HOME/tested"'
  make_node_project
  heavy --remote >"$CASE/out" 2>&1 || fail "first dependency install: $(cat "$CASE/out")"
  heavy --remote >/dev/null 2>&1 || fail "cached dependency install"
  [ "$(wc -l < "$REMOTE_HOME/install.log")" -eq 1 ] || fail "unchanged lockfile must reuse installed dependencies"
  [ "$(wc -l < "$REMOTE_HOME/tested")" -eq 2 ] || fail "both candidates must run with modules"
  echo '# changed' >> "$REPO/pnpm-lock.yaml"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m lockchange
  heavy --remote >/dev/null 2>&1 || fail "changed lockfile install"
  [ "$(wc -l < "$REMOTE_HOME/install.log")" -eq 2 ] || fail "changed lockfile must reinstall"
  FAKE_NODE_MISSING=1 heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "missing runtime"
  assert_grep 'missing runtime node' "$CASE/out" "missing runtime reason"
  FAKE_MANAGER_VERSION=8.0.0 heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "incompatible pnpm"
  FAKE_NODE_VERSION=v18.0.0 heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "incompatible runtime"
  assert_grep 'does not satisfy' "$CASE/out" "version failure reason"
  expect_record '.host == "local" and .fallback == "prepare-failed" and .preparation_step == "runtime"' "runtime failure returns locally"
  echo '# changed again' >> "$REPO/pnpm-lock.yaml"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m failedinstall
  FAKE_INSTALL_FAIL=1 heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "install error"
  expect_record '.host == "local" and .fallback == "prepare-failed" and .preparation_step == "dependencies"' "install failure returns locally"
  assert_grep 'exit status 42' "$(last_record | jq -r .preparation_log)" "retained install failure log"
  [ "$(wc -l < "$CTL/local-runs")" -eq 4 ] || fail "every preparation failure runs locally once"
  [ "$(wc -l < "$REMOTE_HOME/tested")" -eq 3 ] || fail "no candidate runs after runtime/install failure"
  setup preparetimeout 'echo tested >> "$HOME/tested"' 2
  make_node_project
  FAKE_INSTALL_HANG=1 heavy --remote >"$CASE/out" 2>&1 || fail "preparation timeout returns locally"
  expect_record '.host == "local" and .fallback == "prepare-failed" and .preparation_step == "dependencies"' "preparation timeout fallback"
  [ ! -e "$REMOTE_HOME/tested" ] || fail "remote test never starts after preparation timeout"
  [ "$(wc -l < "$CTL/local-runs")" -eq 1 ] || fail "preparation timeout runs locally once"
  pass "fm-heavy: cached dependencies refresh on lockfile change; runtime/install failures and preparation timeout return locally with evidence"
}

# host_tool <bin dir> <tool> <version>: one installed version of a tool on the host.
host_tool() {
  mkdir -p "$1"
  cat > "$1/$2" <<SH
#!/usr/bin/env bash
if [ "\$1" = --version ]; then echo $3; exit; fi
printf '%s\n' "$2 $3 \$*" >> "\$HOME/install.log"
mkdir -p node_modules; echo ready > node_modules/proof
SH
  chmod +x "$1/$2"
}

test_each_project_runs_on_its_pinned_runtimes() {
  local out
  setup runtimes 'test -f node_modules/proof && node --version && pnpm --version'
  make_node_project
  host_tool "$REMOTE_HOME/.nvm/versions/node/v22.4.0/bin" node v22.4.0
  host_tool "$REMOTE_HOME/.nvm/versions/node/v24.9.0/bin" node v24.9.0
  host_tool "$REMOTE_HOME/.nvm/versions/node/v24.10.0/bin" node v24.10.0
  host_tool "$REMOTE_HOME/.fm-heavy-remote/runtimes/pnpm/9.2.0/bin" pnpm 9.2.0
  # This project's pins are the host's defaults.
  out=$(heavy --remote 2>&1) || fail "default runtimes: $out"
  assert_contains "$out" "v22.1.0" "the SSH PATH node meets this project's pin"
  # The same host, pinned elsewhere: neither default can run this one.
  printf '{"engines":{"node":">=24.0.0"},"packageManager":"pnpm@9.2.0"}\n' > "$REPO/package.json"
  printf '24\n' > "$REPO/.nvmrc"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m pins
  out=$(heavy --remote 2>&1) || fail "pinned runtimes: $out"
  assert_contains "$out" "v24.10.0" "the newest installed node meeting the pins runs the job"
  assert_contains "$out" "9.2.0" "the pinned pnpm runs the job"
  grep -F 'pnpm 9.2.0 install' "$REMOTE_HOME/install.log" >/dev/null || fail "the pinned pnpm installs dependencies"
  printf '{"engines":{"node":">=26.0.0"},"packageManager":"pnpm@9.2.0"}\n' > "$REPO/package.json"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m missingnode
  heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "a pinned node that is not installed"
  assert_grep 'does not satisfy >=26.0.0' "$CASE/out" "the refusal names the node pin"
  printf '{"packageManager":"pnpm@9.9.0"}\n' > "$REPO/package.json"
  rm "$REPO/.nvmrc"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m missingpnpm
  heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "a pnpm that cannot provide the pin"
  assert_grep 'does not satisfy 9.9.0' "$CASE/out" "the refusal names the pnpm pin"
  # A real pnpm reports the pin once it has fetched that version for itself.
  out=$(FAKE_MANAGER_VERSION=9.9.0 heavy --remote 2>&1) || fail "self-fetched pnpm: $out"
  assert_contains "$out" "9.9.0" "a pnpm providing its own pin runs the job"
  rm -rf "$REMOTE_HOME/.fm-heavy-remote/runtimes"
  FAKE_PNPM_MISSING=1 heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "no pnpm reachable"
  assert_grep 'missing runtime pnpm' "$CASE/out" "the refusal says no pnpm was found"
  expect_record '.host == "local" and .fallback == "prepare-failed"' "a missing runtime returns locally"
  pass "fm-heavy: each project runs on the node and pnpm it pins; a missing node or no pnpm is a clear refusal"
}

test_project_without_dependencies_needs_no_lockfile() {
  local out
  setup nodeps 'node --version'
  make_node_project
  host_tool "$REMOTE_HOME/.nvm/versions/node/v24.7.0/bin" node v24.7.0
  printf '{"engines":{"node":">=24.7"},"scripts":{"test":"node --test"}}\n' > "$REPO/package.json"
  git -C "$REPO" rm -q pnpm-lock.yaml .nvmrc
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m nodeps
  out=$(heavy --remote 2>&1) || fail "a project with nothing to lock must run: $out"
  assert_contains "$out" "v24.7.0" "the job still runs on the project's pinned node"
  [ ! -e "$REMOTE_HOME/install.log" ] || fail "nothing may be installed: $(cat "$REMOTE_HOME/install.log")"
  printf '{"engines":{"node":">=26.0.0"}}\n' > "$REPO/package.json"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m missingnode
  heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "a pinned node that is not installed"
  assert_grep 'does not satisfy >=26.0.0' "$CASE/out" "the refusal names the node pin"
  printf '{"devDependencies":{"left-pad":"1.3.0"}}\n' > "$REPO/package.json"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m unlocked
  heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "declared dependencies with no lockfile"
  assert_grep 'no supported lockfile' "$CASE/out" "the refusal names the lockfile"
  pass "fm-heavy: a project with no dependencies needs no lockfile; a pinned node and declared dependencies still refuse"
}

test_command_missing_on_host_cannot_run() {
  setup nocommand 'echo unused'
  printf 'host fake-mac\ncommand p -- fm-no-such-command\n' > "$HOME_FM/config/heavy-remote"
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" \
    "$HEAVY" --class test --project p --remote -- fm-no-such-command) >"$CASE/out" 2>&1
  expect_code 127 "$?" "an approved command the host does not have"
  assert_grep 'cannot run fm-no-such-command' "$CASE/out" "the failure names the command"
  expect_record '.host == "fake-mac" and .outcome == "failed" and .exit == 127' "cannot-run record"
  pass "fm-heavy --remote: a command missing on the host is a cannot-run failure, not a preparation failure"
}

test_npm_dependency_cache() {
  setup npmdeps 'test -f node_modules/proof'
  make_node_project
  mv "$FAKEBIN/pnpm" "$FAKEBIN/npm"
  rm "$REPO/pnpm-lock.yaml"
  printf '{}\n' > "$REPO/package-lock.json"
  printf '{"engines":{"node":"^22.0.0","npm":">=9"},"packageManager":"npm@9.1.0"}\n' > "$REPO/package.json"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m npm
  heavy --remote >"$CASE/out" 2>&1 || fail "npm dependencies: $(cat "$CASE/out")"
  heavy --remote >/dev/null 2>&1 || fail "npm cached dependencies"
  grep -Fx 'ci --include=dev' "$REMOTE_HOME/install.log" >/dev/null || fail "npm uses locked dev dependencies"
  [ "$(wc -l < "$REMOTE_HOME/install.log")" -eq 1 ] || fail "npm lock cache must avoid reinstall"
  printf '24\n' > "$REPO/.nvmrc"
  git -C "$REPO" add -A; git -C "$REPO" commit -q -m nvmrc
  heavy --remote >"$CASE/out" 2>&1; expect_code 0 "$?" "nvmrc mismatch"
  assert_grep 'does not satisfy ^22.0.0 and 24' "$CASE/out" "nvmrc selects runtime"
  pass "fm-heavy: npm lock caching and nvmrc compatibility are enforced"
}

test_e2e_browser_preparation() {
  setup browsers 'echo ran'
  make_node_project
  printf 'host fake-mac\ncommand p -- pnpm run e2e\n' > "$HOME_FM/config/heavy-remote"
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" \
    "$HEAVY" --class e2e --project p --remote -- pnpm run e2e) >"$CASE/out" 2>&1 || fail "e2e preparation: $(cat "$CASE/out")"
  grep -Fx 'exec playwright install' "$REMOTE_HOME/install.log" >/dev/null || fail "e2e script installs browsers"
  [ "$(tail -1 "$REMOTE_HOME/install.log")" = 'run e2e' ] || fail "browsers must be installed before the approved command"
  pass "fm-heavy: approved Playwright e2e commands prepare browsers before execution"
}

test_project_approvals() {
  local bad pid
  setup projectwide 'echo ran >> "$HOME/runs"'
  printf 'host fake-mac\nproject p\n' > "$HOME_FM/config/heavy-remote"
  heavy --remote >/dev/null 2>&1 || fail "a project approval covers the project's test command"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "project approval"
  printf 'host fake-mac\nproject *\n' > "$HOME_FM/config/heavy-remote"
  heavy --class e2e --remote >/dev/null 2>&1 || fail "an every-project approval covers e2e"
  expect_record '.class == "e2e" and .host == "fake-mac" and .outcome == "pass"' "every-project approval"
  printf 'host fake-mac\nproject other\n' > "$HOME_FM/config/heavy-remote"
  heavy --remote >/dev/null 2>&1; expect_code 2 "$?" "another project's approval"
  printf 'host fake-mac\nproject *\n' > "$HOME_FM/config/heavy-remote"
  heavy --project '' --remote >/dev/null 2>&1; expect_code 2 "$?" "a job with no project never leaves"
  [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 2 ] || fail "only the approved jobs ran on the host"
  for bad in 'project p\nproject p' 'project a b' 'project' 'nofile 65536' 'nofile 8192' 'image bad image!' 'image a\nimage b' \
    'image i\nproject q service=nope' 'service db pg 5432 1g\nproject q service=db' 'project q bogus=1' 'project q env=nokey' \
    'image i\nservice a x 5432 1g\nservice b y 5432 1g\nproject q service=a service=b' 'service DB pg 5432 1g' \
    'service db pg port 1g' 'service db pg 5432 1t' 'service db pg 5432 1g\nservice db pg 5433 1g' 'service db pg 5432 1g bad'; do
    printf 'host fake-mac\nproject p\noffload\n%b\n' "$bad" > "$HOME_FM/config/heavy-remote"
    heavy >/dev/null 2>&1; expect_code 2 "$?" "malformed approval $bad"
  done
  # Builds stay here even under an every-project approval.
  setup buildstays2 'echo local'
  observe_local_queue
  printf 'host fake-mac\nproject *\noffload\n' > "$HOME_FM/config/heavy-remote"
  hold_local
  heavy --class build >"$CASE/out" 2>&1 4>&- & pid=$!
  wait_for "$CTL/local-waiting"
  [ ! -s "$CTL/log" ] || fail "a build may not contact the host"
  release_local
  wait "$pid" || fail "local build"
  expect_record '.class == "build" and .host == "local"' "build stays local under project *"
  # A no-mistakes drive call needs this machine's gate, so a project approval never offloads it.
  setup drivestays 'echo local'
  observe_local_queue
  printf '#!/bin/sh\necho drove >> "$FAKE_SSH_CTL/drives"\n' > "$FAKEBIN/no-mistakes"
  chmod +x "$FAKEBIN/no-mistakes"
  printf 'host fake-mac\nproject *\noffload\n' > "$HOME_FM/config/heavy-remote"
  hold_local
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" \
    FAKE_SSH_HOME="$REMOTE_HOME" RUNNER_SRC="$RUNNER" "$HEAVY" --class test --task t --project p -- no-mistakes axi run) \
    >"$CASE/out" 2>&1 3>&- 4>&- & pid=$!
  wait_for "$CTL/local-waiting"
  [ ! -s "$CTL/log" ] || fail "a drive call may not contact the host"
  release_local
  wait "$pid" || fail "local drive call: $(cat "$CASE/out")"
  expect_record '.cmd == "no-mistakes" and .host == "local" and .fallback == null' "drive call stays local under project *"
  [ "$(cat "$CTL/drives")" = drove ] || fail "the drive call ran here once"
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" \
    FAKE_SSH_HOME="$REMOTE_HOME" RUNNER_SRC="$RUNNER" "$HEAVY" --class test --task t --project p --remote -- no-mistakes axi run) \
    >/dev/null 2>&1 3>&- 4>&-
  expect_code 2 "$?" "a project approval does not cover --remote drive calls"
  pass "fm-heavy: project and every-project approvals cover tests and e2e only, with a project, never drive calls"
}

hold_host() { exec 5>>"$FM_HEAVY_HOST_LOCK"; flock 5; }
release_host() { exec 5>&-; }

test_host_jobs_go_first_and_none_is_stopped() {
  local pid dead
  setup hostfirst 'echo ran >> "$HOME/runs"'
  printf 'host fake-mac\nproject p\n' > "$HOME_FM/config/heavy-remote"
  FM_HEAVY_HOST_LOCK=$FM_HEAVY_HOST_LOCK python3 "$RUNNER" busy >/dev/null; expect_code 0 "$?" "a free host slot"
  hold_host
  FM_HEAVY_HOST_LOCK=$FM_HEAVY_HOST_LOCK python3 "$RUNNER" busy >/dev/null; expect_code 12 "$?" "a held host slot"
  heavy --remote >/dev/null 2>&1 5>&- || fail "a busy host leaves the job here"
  expect_record '.host == "local" and .fallback == "destination-busy"' "held host slot"
  release_host
  # A host job waiting for its own slot goes before a sent job.
  mkdir "$FM_HEAVY_HOST_LOCK.waiting"
  : > "$FM_HEAVY_HOST_LOCK.waiting/$$"
  heavy --remote >/dev/null 2>&1 || fail "an awaited host slot leaves the job here"
  expect_record '.host == "local" and .fallback == "destination-busy"' "awaited host slot"
  rm "$FM_HEAVY_HOST_LOCK.waiting/$$"
  sh -c 'exit 0' & dead=$!; wait "$dead"
  : > "$FM_HEAVY_HOST_LOCK.waiting/$dead"
  heavy --remote >/dev/null 2>&1 || fail "a dead waiter does not hold the host"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "dead waiter ignored"
  [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "busy jobs never ran on the host"
  # A sent job holds the host slot to the end; a host job then waits instead of stopping it.
  setup nopreempt 'touch "$HOME/started"; sleep 1; echo ran >> "$HOME/runs"'
  printf 'host fake-mac\nproject p\n' > "$HOME_FM/config/heavy-remote"
  heavy --remote >"$CASE/out" 2>&1 & pid=$!
  wait_for "$REMOTE_HOME/started"
  ! flock -n "$FM_HEAVY_HOST_LOCK" true || fail "a running sent job holds the host slot"
  flock "$FM_HEAVY_HOST_LOCK" true
  [ "$(wc -l < "$REMOTE_HOME/runs" 2>/dev/null)" = 1 ] || fail "the host job waited for the sent job to finish"
  wait "$pid" || fail "the sent job passes: $(cat "$CASE/out")"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "sent job not preempted"
  # A running host job is never stopped for a sent one.
  ( flock "$FM_HEAVY_HOST_LOCK" sh -c 'sleep 1; echo done > "$0"' "$CASE/hostjob" ) & pid=$!
  until ! flock -n "$FM_HEAVY_HOST_LOCK" true; do sleep 0.1; done
  heavy --remote >/dev/null 2>&1 || fail "a sent job beside a running host job"
  expect_record '.host == "local" and .fallback == "destination-busy"' "running host job keeps the slot"
  wait "$pid" || fail "the host job finishes"
  [ "$(cat "$CASE/hostjob")" = "done" ] || fail "the host job ran to its end"
  pass "fm-heavy: the host's own jobs go first, and no running job is stopped for another"
}

test_two_host_slots() {
  local pid first second n bad
  setup twoslots 'touch "$HOME/started"; while [ ! -e "$HOME/release" ]; do sleep 0.1; done'
  printf 'host fake-mac\nproject p\nhost-slots 2\n' > "$HOME_FM/config/heavy-remote"
  hold_host
  heavy --remote >"$CASE/out" 2>&1 5>&- & first=$!
  wait_for "$REMOTE_HOME/started"
  python3 "$RUNNER" busy 2 >/dev/null
  expect_code 12 "$?" "an own job and a sent job fill two slots"
  touch "$REMOTE_HOME/release"
  wait "$first" || fail "a sent job runs beside the unchanged own lock: $(cat "$CASE/out")"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "two-slot admission"
  # A queued raw flock user has no Firstmate marker, and must still go first.
  rm "$REMOTE_HOME/started" "$REMOTE_HOME/release"
  flock "$FM_HEAVY_HOST_LOCK" sh -c 'echo own > "$0"' "$CASE/own" 5>&- & pid=$!
  n=0
  until [ "$(ps -o comm= -p "$pid" | xargs basename)" = flock ]; do
    n=$((n + 1)); [ "$n" -le 50 ] || fail "native waiter never reached flock"; sleep 0.1
  done
  python3 "$RUNNER" busy 2 >/dev/null
  expect_code 12 "$?" "a native flock waiter prevents admission into the extra slot"
  [ ! -e "$CASE/own" ] || fail "the waiting own job has not acquired its lock"
  release_host
  wait "$pid" || fail "the native job completes after release"
  [ "$(cat "$CASE/own")" = own ] || fail "the native job was never stopped"
  hold_host
  ( exec 6>>"$FM_HEAVY_HOST_LOCK"; exec flock 6 ) 5>&- & pid=$!
  n=0
  until [ "$(ps -o comm= -p "$pid" | xargs basename)" = flock ]; do
    n=$((n + 1)); [ "$n" -le 50 ] || fail "descriptor waiter never reached flock"; sleep 0.1
  done
  python3 "$RUNNER" busy 2 >/dev/null
  expect_code 12 "$?" "descriptor-form native flock also reserves the extra slot"
  release_host
  wait "$pid" || fail "the descriptor waiter finishes after release"
  # Firstmate's explicit waiter markers also reserve capacity with two slots.
  mkdir -p "$FM_HEAVY_HOST_LOCK.waiting"
  : > "$FM_HEAVY_HOST_LOCK.waiting/$$"
  python3 "$RUNNER" busy 2 >/dev/null
  expect_code 12 "$?" "a marked own waiter prevents two-slot admission"
  rm "$FM_HEAVY_HOST_LOCK.waiting/$$"
  # Priority is checked again at start, after a successful busy probe.
  setup twostart 'exit 0'
  printf 'host fake-mac\nproject p\nhost-slots 2\n' > "$HOME_FM/config/heavy-remote"
  rule ownwait pre 'runner.py start' 1 "mkdir -p \"\$FM_HEAVY_HOST_LOCK.waiting\"; touch \"\$FM_HEAVY_HOST_LOCK.waiting/$$\""
  heavy --remote >"$CASE/out" 2>&1 || fail "a new own waiter leaves the sent job local: $(cat "$CASE/out")"
  expect_record '.host == "local" and .fallback == "destination-busy"' "priority rechecked at start"
  # Two drivers from the same client can run remotely, with no mistaken
  # reconciliation of the other live driver's completion record.
  setup twosent 'mkdir -p "$HOME/started"; touch "$HOME/started/$$"; while [ ! -e "$HOME/release" ]; do sleep 0.1; done'
  printf 'host fake-mac\nproject p\nhost-slots 2\n' > "$HOME_FM/config/heavy-remote"
  heavy --remote >"$CASE/first.out" 2>&1 & first=$!
  wait_for "$REMOTE_HOME/started"
  heavy --remote >"$CASE/second.out" 2>&1 & second=$!
  n=0
  until [ "$(find "$REMOTE_HOME/started" -type f | wc -l)" -eq 2 ]; do
    n=$((n + 1)); [ "$n" -le 200 ] || fail "two sent jobs never overlapped: $(cat "$CASE/first.out" "$CASE/second.out")"; sleep 0.1
  done
  python3 "$RUNNER" busy 2 >/dev/null
  expect_code 12 "$?" "two sent jobs refuse a third"
  touch "$REMOTE_HOME/release"
  wait "$first" || fail "first remote driver: $(cat "$CASE/first.out")"
  wait "$second" || fail "second remote driver: $(cat "$CASE/second.out")"
  [ "$(jq -s '[.[] | select(.host == "fake-mac" and .outcome == "pass")] | length' "$LOG")" -eq 2 ] || fail "both sent jobs completed remotely"
  # Explicit one-slot settings retain the default's held-lock refusal.
  hold_host
  python3 "$RUNNER" busy 1 >/dev/null
  expect_code 12 "$?" "explicit one slot retains legacy admission"
  release_host
  for bad in '0' '-1' '02' '65' '2 extra' '2\nhost-slots 2'; do
    printf 'host fake-mac\nproject p\nhost-slots %b\n' "$bad" > "$HOME_FM/config/heavy-remote"
    heavy --remote >/dev/null 2>&1
    expect_code 2 "$?" "invalid host-slots: $bad"
  done
  pass "fm-heavy: two host slots include native jobs, preserve native priority and admit two sent jobs"
}

make_fake_docker() {  # <fakebin>: runs the container's command on the host, logging its argv
  cat > "$1/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_SSH_CTL/docker.log"
[ "$1" != -H ] || shift 2
case "$1 ${2:-}" in
  "info "*) echo "${FAKE_DOCKER_MEM:-20928077824}"; exit 0 ;;
  "rm -f") name=${!#}; [ ! -e "$FAKE_SSH_CTL/$name.pid" ] || { kill "$(cat "$FAKE_SSH_CTL/$name.pid")"; rm -f "$FAKE_SSH_CTL/$name.pid"; }; exit 0 ;;
  "save "*) echo "image $2"; exit 0 ;;
  "exec "*) case "$*" in *" load") cat >> "$FAKE_SSH_CTL/loaded" ;; *) [ -S "$FAKE_DOCKER_SOCKETS/$2" ] ;; esac; exit ;;
  "run -d")  # a service: a detached listener on its declared PORT, owned by "the daemon"
    shift 2
    while [ "$#" -gt 1 ]; do case "$1" in --privileged) shift ;; --name) name=$2; shift 2 ;; -e) export "${2?}"; shift 2 ;; *) shift 2 ;; esac; done
    case "$name" in *.docker)  # a job's own Docker daemon: a listener on its own socket
      setsid python3 -c 'import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); time.sleep(600)' "$FAKE_DOCKER_SOCKETS/$name" </dev/null >/dev/null 2>&1 &
      echo $! > "$FAKE_SSH_CTL/$name.pid"
      exit 0 ;;
    esac
    setsid python3 -c 'import os, socket, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(os.environ["PORT"]))); s.listen(); time.sleep(600)' </dev/null >/dev/null 2>&1 &
    echo $! > "$FAKE_SSH_CTL/$name.pid"
    exit 0 ;;
esac
[ "$1" = run ] || exit 0
shift
dir=.; volume=; isolated=
ulimit -Sn 256
while [ "$#" -gt 0 ]; do
  case "$1" in --rm|--init) shift ;; --ulimit) limits=${2#nofile=}; ulimit -Sn "${limits%%:*}"; ulimit -Hn "${limits##*:}"; shift 2 ;; -w) dir=$2; shift 2 ;; -e) export "${2?}"; shift 2 ;; -v) case "$2" in *:/run/fm-docker) volume=${2%%:*} ;; */.fm-heavy-remote/isolated/cache:*) isolated=1 ;; esac; shift 2 ;; -*) shift 2 ;; *) break ;; esac
done
shift
if [ -n "$isolated" ]; then  # the container's ~/.fm-heavy-remote holds only what is mounted from isolated/
  root=$FAKE_SSH_HOME/.fm-heavy-remote
  export HOME="$FAKE_SSH_CTL/container"
  mkdir -p "$HOME"; ln -sfn "$root/isolated" "$HOME/.fm-heavy-remote"
  dir=${dir/#$root/$HOME/.fm-heavy-remote}
  set -- "${@/#$root/$HOME/.fm-heavy-remote}"
fi
[ -z "$volume" ] || export DOCKER_HOST="unix://$FAKE_DOCKER_SOCKETS/$volume"  # where that volume is on this machine
cd "$dir" && exec "$@"
SH
  chmod +x "$1/docker"
}

test_image_runs_in_a_container() {
  local id
  setup container 'echo ran >> "$HOME/runs"; { printf "%s\n" "$PLAYWRIGHT_BROWSERS_PATH" "$npm_config_store_dir" "$npm_config_cache"; pnpm store path; } | grep . > "$HOME/tool-caches"'
  make_fake_docker "$FAKEBIN"
  # pnpm 11 resolves its store from pnpm_config_store_dir only; npm_config_store_dir serves older pinned pnpm.
  cat > "$FAKEBIN/pnpm" <<'SH'
#!/usr/bin/env bash
[ "$*" = "store path" ] && echo "${pnpm_config_store_dir:-$HOME/.local/share/pnpm/store}/v11"
SH
  chmod +x "$FAKEBIN/pnpm"
  printf 'host fake-mac\nproject p\nimage fm-heavy-linux:1\n' > "$HOME_FM/config/heavy-remote"
  heavy --remote >"$CASE/out" 2>&1 || fail "a job in the image: $(cat "$CASE/out")"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "container job"
  id=$(grep -o 'fm-heavy-[^ ]*' "$CTL/docker.log" | head -1)
  grep -E "^run --rm --init --name $id --memory 6g --memory-swap 6g .* fm-heavy-linux:1 python3 " "$CTL/docker.log" >/dev/null \
    || fail "docker run argv: $(cat "$CTL/docker.log")"
  grep -F "/.fm-heavy-remote/linux/runtimes:" "$CTL/docker.log" >/dev/null || fail "linux runtimes are mounted"
  grep -F -- "-v $REMOTE_HOME/.fm-heavy-remote/linux/cache:$REMOTE_HOME/.fm-heavy-remote/cache " "$CTL/docker.log" >/dev/null \
    || fail "linux cache is mounted: $(cat "$CTL/docker.log")"
  [ "$(wc -l < "$REMOTE_HOME/tool-caches")" -eq 4 ] || fail "four tool cache paths: $(cat "$REMOTE_HOME/tool-caches")"
  while read -r dir; do
    case "$dir" in "$REMOTE_HOME/.fm-heavy-remote/cache/"?*) ;; *) fail "tool cache outside the mounted cache: $dir" ;; esac
  done < "$REMOTE_HOME/tool-caches"
  grep -Fx "rm -f $id" "$CTL/docker.log" >/dev/null || fail "the container is removed: $(cat "$CTL/docker.log")"
  [ "$(ls "$REMOTE_HOME/.fm-heavy-remote")" = linux ] || fail "only the linux cache remains: $(ls "$REMOTE_HOME/.fm-heavy-remote")"
  pass "fm-heavy: an image line runs the job inside that container and removes it"
}

test_container_many_file_install() {
  setup manyfiles 'test -f node_modules/proof && test "$(ulimit -Sn)" = 65536 && test "$(ulimit -Hn)" = 65536'
  make_node_project
  make_fake_docker "$FAKEBIN"
  # Exercise real simultaneous descriptors, as a parallel pnpm install does.
  python3 - "$FAKEBIN/pnpm" <<'PYTHON'
import sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(p.read_text().replace('if [ "$1" = install ]', """python3 - <<'OPENFILES'
files = [open('/dev/null') for _ in range(4096)]
OPENFILES
[ "$?" = 0 ] || exit 42
if [ "$1" = install ]"""))
PYTHON
  printf 'image fm-heavy-linux:2\n' >> "$HOME_FM/config/heavy-remote"
  heavy --remote >"$CASE/out" 2>&1 || fail "many-file install: $(cat "$CASE/out")"
  expect_record '.host == "fake-mac" and .outcome == "pass" and .fallback == null' "many-file install passes on host"
  [ ! -e "$CTL/local-runs" ] || fail "no fallback for many-file install"
  setup command78 'exit 78'
  heavy --remote >/dev/null 2>&1; expect_code 78 "$?" "project command exiting 78"
  expect_record '.host == "fake-mac" and .outcome == "failed" and .fallback == null' "exit 78 after command starts remains failed"
  pass "fm-heavy: fixed container limits permit many-file installs; command exit 78 stays failed"
}

free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

# setup_services <name> <job body> [timeout]: a job approved with two services.
setup_services() {
  setup "$1" "$2" "${3:-30}"
  make_fake_docker "$FAKEBIN"
  P1=$(free_port); P2=$(free_port)
  printf '%s\n' 'host fake-mac' 'image fm-heavy-linux:1' "timeout ${3:-30}" \
    "service db postgres:16 $P1 512m PORT=$P1 POSTGRES_DB=t" "service cache redis:7 $P2 256m PORT=$P2" \
    "project p service=db service=cache env=DATABASE_URL=postgres://localhost:$P1/t" > "$HOME_FM/config/heavy-remote"
}

# Every service, the job container and the network are removed by name, and nothing else.
expect_services_removed() {  # <message>
  local id name line pids
  id=$(sed -n 's/^network create //p' "$CTL/docker.log" | head -1)
  [ -n "$id" ] || fail "$1: no network was created: $(cat "$CTL/docker.log")"
  for name in "$id" "$id-cache" "$id-db"; do
    grep -Fx "rm -f $name" "$CTL/docker.log" >/dev/null || fail "$1: $name is not removed: $(cat "$CTL/docker.log")"
  done
  grep -Fx "network rm $id" "$CTL/docker.log" >/dev/null || fail "$1: the network is not removed"
  while read -r line; do
    case "$line" in "rm -f $id"|"rm -f $id-db"|"rm -f $id-cache"|"network rm $id") ;; *) fail "$1: touched something else: $line" ;; esac
  done < <(grep -E '^(rm|network rm|stop|kill|volume|image|system)' "$CTL/docker.log")
  pids=$(cat "$CTL"/*.pid 2>/dev/null)
  [ -z "$pids" ] || fail "$1: a service is still running"
}

test_services_start_with_the_job_and_are_removed() {
  local id pid n=0
  setup_services svcpass 'echo "$DATABASE_URL" > "$HOME/url"'
  heavy --remote >"$CASE/out" 2>&1 || fail "a job with services: $(cat "$CASE/out")"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "services job"
  id=$(sed -n 's/^network create //p' "$CTL/docker.log")
  [ "$(grep -E '^(network create|run )' "$CTL/docker.log" | cut -c1-60 | sed "s/$id/ID/g" | awk '{print $1, $2, $3, $4}')" = \
"network create ID 
run -d --name ID-db
run -d --name ID-cache
run --rm --init --name" ] || fail "services start before the job: $(cat "$CTL/docker.log")"
  grep -Fx "run -d --name $id-db --memory 512m --memory-swap 512m --network $id -e PORT=$P1 -e POSTGRES_DB=t postgres:16" "$CTL/docker.log" >/dev/null \
    || fail "the first service's settings: $(cat "$CTL/docker.log")"
  grep -Fx "run -d --name $id-cache --memory 256m --memory-swap 256m --network container:$id-db -e PORT=$P2 redis:7" "$CTL/docker.log" >/dev/null \
    || fail "a later service shares the first one's network: $(cat "$CTL/docker.log")"
  grep -E "^run --rm --init --name $id --memory 6g --memory-swap 6g --network container:$id-db " "$CTL/docker.log" >/dev/null \
    || fail "the job joins the services' network: $(cat "$CTL/docker.log")"
  [ "$(cat "$REMOTE_HOME/url")" = "postgres://localhost:$P1/t" ] || fail "the job sees its env"
  expect_services_removed "after a pass"

  setup_services svcspaced 'echo "$DATABASE_URL" > "$HOME/url"'
  printf '%b\n' 'host fake-mac' 'image fm-heavy-linux:1' 'timeout 30' \
    "service  db\tpostgres:16   $P1  512m\tPORT=$P1  POSTGRES_DB=t" "service cache redis:7 $P2 256m PORT=$P2" \
    "project p  service=db\tservice=cache   env=DATABASE_URL=postgres://localhost:$P1/t" > "$HOME_FM/config/heavy-remote"
  heavy --remote >"$CASE/out" 2>&1 || fail "a service line with repeated spaces and tabs: $(cat "$CASE/out")"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "a service line with repeated spaces and tabs"
  id=$(sed -n 's/^network create //p' "$CTL/docker.log")
  grep -Fx "run -d --name $id-db --memory 512m --memory-swap 512m --network $id -e PORT=$P1 -e POSTGRES_DB=t postgres:16" "$CTL/docker.log" >/dev/null \
    || fail "a spaced service line keeps its settings: $(cat "$CTL/docker.log")"
  [ "$(cat "$REMOTE_HOME/url")" = "postgres://localhost:$P1/t" ] || fail "the job sees its env with a spaced approval"
  expect_services_removed "after a spaced service line"

  setup_services svcfail 'exit 3'
  heavy --remote >/dev/null 2>&1; expect_code 3 "$?" "a failing job with services"
  expect_record '.outcome == "failed"' "failed services job"
  expect_services_removed "after a failure"

  setup_services svctimeout 'sleep 300' 2
  heavy --remote >/dev/null 2>&1; expect_code 124 "$?" "a timed-out job with services"
  expect_record '.outcome == "timeout"' "timed-out services job"
  expect_services_removed "after a timeout"

  setup_services svccancel 'touch "$HOME/started"; sleep 300'
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" \
    exec setsid env --default-signal=INT "$HEAVY" --class test --project p --remote -- bash t/job.sh >/dev/null 2>&1) &
  pid=$!
  until [ -e "$REMOTE_HOME/started" ]; do n=$((n + 1)); [ "$n" -le 100 ] || fail "the job never started"; sleep 0.1; done
  kill -TERM -- "-$pid"
  wait "$pid"
  expect_code 143 "$?" "a cancelled job with services"
  expect_services_removed "after a cancel"

  setup_services svclost 'sleep 1'
  rule wait drop 'runner.py wait' 1
  heavy --remote >/dev/null 2>&1 || fail "a services job found again after a dropped wait"
  expect_services_removed "after lost-connection reconciliation"

  setup_services svcfit 'echo ran >> "'"$TMP_ROOT"'/svcfit-runs"'
  FAKE_DOCKER_MEM=$((6 << 30)) heavy --remote >/dev/null 2>&1 || fail "a job whose services do not fit runs here"
  expect_record '.host == "local" and .fallback == "services-do-not-fit"' "services-do-not-fit record"
  ! grep -E '^(run|network create)' "$CTL/docker.log" >/dev/null || fail "nothing starts on the host when services do not fit"
  pass "fm-heavy --remote: services start before the job with their settings and are removed on pass, failure, timeout, cancel and reconciliation, whatever the spacing of their lines"
}

# A colima whose profile is running when $CTL/vm/<profile> holds its VM's mount table.
make_fake_colima() {  # <fakebin>
  cat > "$1/colima" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_SSH_CTL/colima.log"
[ -e "$FAKE_SSH_CTL/vm/$3" ] || { echo "level=fatal msg=\"colima [profile=$3] is not running\"" >&2; exit 1; }
case "$1 ${5:-}" in
  "status "*) printf '{"docker_socket":"unix://%s/.colima/%s/docker.sock"}\n' "$HOME" "$3" ;;
  "ssh cat") cat "$FAKE_SSH_CTL/vm/$3" ;;
esac
SH
  cat > "$1/limactl" <<'SH'
#!/usr/bin/env bash
[ "$LIMA_HOME" = "$HOME/.colima/_lima" ] && [ "$*" = "list --json colima-iso" ] || exit 1
jq -nc --slurpfile mounts "$FAKE_SSH_CTL/lima-mounts" '{config: {mounts: $mounts}}'
SH
  chmod +x "$1/colima" "$1/limactl"
}

# setup_isolated <name> <job body> [timeout]: a job approved for Docker and
# namespaces in the running VM profile iso, which shares only isolated/ and the Linux runtimes.
setup_isolated() {
  setup "$1" "$2" "${3:-30}"
  make_fake_docker "$FAKEBIN"
  make_fake_colima "$FAKEBIN"
  printf '#!/usr/bin/env bash\n[ -z "${FAKE_NO_NAMESPACES:-}" ] || { echo "unshare: Operation not permitted" >&2; exit 1; }\n' > "$FAKEBIN/unshare"
  chmod +x "$FAKEBIN/unshare"
  mkdir -p "$CTL/vm"
  local root=$REMOTE_HOME/.fm-heavy-remote
  mkdir -p "$root/isolated" "$root/linux/runtimes"
  printf '%s\n' '/dev/vda1 / ext4 rw 0 0' 'tmpfs /run tmpfs rw 0 0' "mount0 $root/isolated virtiofs rw 0 0" \
    "mount1 $root/linux/runtimes virtiofs ro 0 0" > "$CTL/vm/iso"
  printf '{"location":"%s/","writable":true}\n{"location":"%s/","writable":false}\n' "$root/isolated" "$root/linux/runtimes" > "$CTL/lima-mounts"
  ISO="-H unix://$REMOTE_HOME/.colima/iso/docker.sock"
  printf '%s\n' 'host fake-mac' "timeout ${3:-30}" \
    'project p image=img:1 vm=iso allow=docker allow=namespaces load=edge:local' > "$HOME_FM/config/heavy-remote"
}

# Only the isolated VM's engine was used, and nothing of the job is left in it.
expect_isolated_removed() {  # <message>
  local id args
  ! grep -vF -- "$ISO " "$CTL/docker.log" || fail "$1: another docker engine was used"
  id=$(sed -n "s|^$ISO network create ||p" "$CTL/docker.log" | tail -1)
  [ -n "$id" ] || fail "$1: no network was created: $(cat "$CTL/docker.log")"
  for args in "rm -f -v $id" "rm -f -v $id.docker" "volume rm $id.docker" "network rm $id"; do
    grep -Fx -- "$ISO $args" "$CTL/docker.log" >/dev/null || fail "$1: no $args: $(cat "$CTL/docker.log")"
  done
  ! ls "$CTL"/*.pid >/dev/null 2>&1 || fail "$1: a daemon is still running"
  [ "$(cd "$REMOTE_HOME/.fm-heavy-remote" && echo * isolated/*)" = "isolated linux isolated/cache" ] || fail "$1: job files remain: $(ls "$REMOTE_HOME/.fm-heavy-remote" "$REMOTE_HOME/.fm-heavy-remote/isolated")"
}

test_isolated_vm_jobs() {
  local id pid other n=0
  # Unix socket paths are short, so the fake daemons' sockets need a short directory.
  FAKE_DOCKER_SOCKETS=$(fm_test_tmproot fmhs)
  export FAKE_DOCKER_SOCKETS
  setup_isolated isopass 'echo "$DOCKER_HOST" > "$FAKE_SSH_HOME/docker-host"'
  heavy --remote >"$CASE/out" 2>&1 || fail "an isolated job: $(cat "$CASE/out")"
  expect_record '.host == "fake-mac" and .outcome == "pass" and .fallback == null' "isolated job"
  id=$(sed -n "s|^$ISO network create ||p" "$CTL/docker.log")
  grep -E -- "^$ISO run -d --name $id.docker --privileged --memory 1g --memory-swap 1g --network $id .*docker:[^ ]*@sha256:" "$CTL/docker.log" >/dev/null \
    || fail "the job's own daemon: $(cat "$CTL/docker.log")"
  grep -E -- "^$ISO run --rm --init --name $id --memory 6g --memory-swap 6g --network container:$id.docker .*--security-opt seccomp=unconfined .* img:1 python3 " "$CTL/docker.log" >/dev/null \
    || fail "the job joins its daemon with namespaces allowed: $(cat "$CTL/docker.log")"
  ! grep -E -- "run --rm .*--privileged" "$CTL/docker.log" >/dev/null || fail "the job container itself is not privileged"
  [ "$(cat "$REMOTE_HOME/docker-host")" = "unix://$FAKE_DOCKER_SOCKETS/$id.docker" ] || fail "the job uses its own daemon"
  [ "$(cat "$CTL/loaded")" = "image edge:local" ] || fail "the promised image is copied into the job's daemon"
  expect_isolated_removed "after a pass"

  setup_isolated isofail 'exit 3'
  heavy --remote >/dev/null 2>&1; expect_code 3 "$?" "a failing isolated job"
  expect_isolated_removed "after a failure"

  setup_isolated isotimeout 'sleep 300' 3
  heavy --remote >/dev/null 2>&1; expect_code 124 "$?" "a timed-out isolated job"
  expect_isolated_removed "after a timeout"

  setup_isolated isocancel 'touch "$FAKE_SSH_HOME/started"; sleep 300'
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" \
    exec setsid env --default-signal=INT "$HEAVY" --class test --project p --remote -- bash t/job.sh >/dev/null 2>&1) &
  pid=$!
  until [ -e "$REMOTE_HOME/started" ]; do n=$((n + 1)); [ "$n" -le 100 ] || fail "the isolated job never started"; sleep 0.1; done
  kill -TERM -- "-$pid"
  wait "$pid"
  expect_code 143 "$?" "a cancelled isolated job"
  expect_isolated_removed "after a cancel"

  # The supervisor is killed outright, so only the client's cleanup can remove the daemon.
  setup_isolated isokilled 'touch "$FAKE_SSH_HOME/started"; sleep 300'
  heavy --remote >/dev/null 2>&1 & pid=$!
  wait_for "$REMOTE_HOME/started"
  kill -9 "$(jq .supervisor_pid "$REMOTE_HOME"/.fm-heavy-remote/*/owner.json)"
  wait "$pid"; expect_code 70 "$?" "an isolated job whose supervisor was killed"
  expect_isolated_removed "after its supervisor was killed"

  # Two at once: each job reaches a daemon the other one does not have.
  setup_isolated isopair 'echo "$DOCKER_HOST" >> "$FAKE_SSH_HOME/hosts"; while [ "$(wc -l < "$FAKE_SSH_HOME/hosts")" -lt 2 ]; do sleep 0.1; done'
  echo 'host-slots 2' >> "$HOME_FM/config/heavy-remote"
  heavy --remote >"$CASE/out1" 2>&1 & pid=$!
  heavy --remote >"$CASE/out2" 2>&1 & other=$!
  wait "$pid" || fail "the first isolated job of two: $(cat "$CASE/out1")"
  wait "$other" || fail "the second isolated job of two: $(cat "$CASE/out2")"
  [ "$(sort -u "$REMOTE_HOME/hosts" | wc -l)" -eq 2 ] || fail "two jobs shared a daemon: $(cat "$REMOTE_HOME/hosts")"
  expect_isolated_removed "after two at once"

  # What the VM or image cannot give fails preparation, before the project's tests.
  setup_isolated isonons 'echo ran >> "'"$TMP_ROOT"'/isonons-runs"'
  FAKE_NO_NAMESPACES=1 heavy --remote >"$CASE/out" 2>&1 || fail "the job runs here instead: $(cat "$CASE/out")"
  expect_record '.host == "local" and .fallback == "prepare-failed"' "namespaces unavailable"
  assert_grep 'cannot create namespaces: unshare: Operation not permitted' "$(last_record | jq -r .preparation_log)" "the log says why"
  expect_isolated_removed "after a failed preparation"

  # A project without the option stays on today's engine and never asks colima.
  setup_isolated isooff 'true'
  printf 'host fake-mac\nproject p image=img:1\nproject q image=img:1 vm=iso allow=docker\n' > "$HOME_FM/config/heavy-remote"
  heavy --remote >"$CASE/out" 2>&1 || fail "a job without the option: $(cat "$CASE/out")"
  expect_record '.host == "fake-mac" and .outcome == "pass"' "job without the option"
  ! grep -E -- '-H|--security-opt|--group-add|privileged|network|volume| -v fm-' "$CTL/docker.log" || fail "a job without the option gained permissions"
  [ ! -e "$CTL/colima.log" ] || fail "a job without the option asked colima"
  pass "fm-heavy --remote: an isolated VM job gets its own Docker daemon and namespaces there, and all of it is removed on pass, failure, timeout, cancel and a killed supervisor"
}

# A job in the VM can write everything under isolated/ and nothing this host runs or
# reports from: not the runner, the runtimes, the result or a file a link names.
test_isolated_vm_job_cannot_reach_the_host() {
  local root src bind binds
  setup_isolated isoreach 'id=$(basename "$(dirname "$PWD")"); job=$HOME/.fm-heavy-remote/$id; host=$FAKE_SSH_HOME/.fm-heavy-remote
sha256sum < "$host/$id/runner.py" > "$FAKE_SSH_HOME/before"
echo "raise SystemExit(99)" > "$job/runner.py"; echo "{}" > "$job/manifest.json"; echo forged > "$job/result.json"; echo forged > "$job/run.log"
sha256sum < "$host/$id/runner.py" > "$FAKE_SSH_HOME/after"
git -c user.name=x -c user.email=x@example.invalid commit -q --allow-empty -m other
mkdir "$FAKE_SSH_HOME/precious"; echo keep > "$FAKE_SSH_HOME/precious/file"; cp "$job/preparation.json" "$FAKE_SSH_HOME/precious/"
echo real output
cd /; mv "$host/isolated/$id" "$host/isolated/moved"; ln -s "$FAKE_SSH_HOME/precious" "$host/isolated/$id"'
  root=$REMOTE_HOME/.fm-heavy-remote
  heavy --remote >"$CASE/out" 2>&1
  # The swapped directory is not followed, so the command's start cannot be read back; the result itself is still the host's.
  expect_record '.host == "fake-mac" and .outcome == "pass" and .candidate == "'"$SHA"'"' "a job that rewrites its own copies"
  assert_grep 'real output' "$CASE/out" "the host's own log is returned"
  cmp "$REMOTE_HOME/before" "$REMOTE_HOME/after" || fail "the job changed the runner this host runs"
  [ "$(cat "$REMOTE_HOME/precious/file")" = keep ] || fail "cleanup followed a link the job made"
  last_record | jq -e '.command_started_at == null' >/dev/null || fail "the host read a file through a link the job made"
  [ ! -e "$root/isolated/$(last_record | jq -r .job)" ] || fail "the job's link remains"
  # Every directory of this host given to a container is a job copy, that VM's cache or the read-only runtimes.
  binds=$(grep -o -- ' -v /[^ ]*' "$CTL/docker.log" | sed 's/^ -v //')
  [ -n "$binds" ] || fail "no mounts were recorded"
  while read -r bind; do
    src=${bind%%:*}
    case "$src" in "$root/isolated/"?*) ;; "$root/linux/runtimes") case "$bind" in *:ro) ;; *) fail "writable runtimes: $bind" ;; esac ;; *) fail "the job can reach $src" ;; esac
  done <<< "$binds"
  pass "fm-heavy --remote: an isolated VM job cannot reach the runner, runtimes, result or log this host uses, nor lead it through a link"
}

test_isolated_vm_refusals() {
  local why root options want
  for why in stopped home extra whole runtimes-writable renamed rosetta nothing runs-inside linked no-colima; do
    setup_isolated "isoref-$why" 'echo ran >> "'"$TMP_ROOT/isoref-$why-runs"'"'
    root=$REMOTE_HOME/.fm-heavy-remote
    case "$why" in
      stopped) rm "$CTL/vm/iso"; touch "$CTL/vm/default"; want='profile iso: .*is not running' ;;
      home) printf '{"location":"%s","writable":true}' "$REMOTE_HOME" > "$CTL/lima-mounts"; want="shares $REMOTE_HOME .writable.; it must share only" ;;
      extra) echo '{"location":"/Volumes/data","writable":false}' >> "$CTL/lima-mounts"; want='shares /Volumes/data .read-only.,' ;;
      whole) printf '{"location":"%s","writable":true}' "$root" > "$CTL/lima-mounts"; want="shares $root .writable.; it must share only" ;;
      runtimes-writable) sed -i 's/false/true/' "$CTL/lima-mounts"; want="$root/linux/runtimes .writable.; it must share only" ;;
      renamed) sed -i "1s|.*|{\"location\":\"$REMOTE_HOME\",\"mountPoint\":\"$root/isolated\",\"writable\":true}|" "$CTL/lima-mounts"
        want="shares $REMOTE_HOME as $root/isolated .writable." ;;
      rosetta) echo 'vz-rosetta /mnt/lima-rosetta virtiofs rw 0 0' >> "$CTL/vm/iso"; want='/mnt/lima-rosetta mounted from this host|has .*/mnt/lima-rosetta.* mounted' ;;
      nothing) echo '/dev/vda1 / ext4 rw 0 0' > "$CTL/vm/iso"; want='has nothing mounted from this host' ;;
      runs-inside) mkdir -p "$root/isolated/node" "$root/runtimes/node"; ln -s "$root/isolated/node" "$root/runtimes/node/1.0.0"; want="this host runs $root/isolated/node, which" ;;
      linked) rm -r "$root/isolated"; mkdir "$root/elsewhere"; ln -s "$root/elsewhere" "$root/isolated"; want='isolated is not a plain directory' ;;
      no-colima)
        rm "$FAKEBIN/colima"
        ! PATH="$PATH:/opt/homebrew/bin:/usr/local/bin" command -v colima >/dev/null || continue
        want='colima is not installed' ;;
    esac
    heavy --remote >"$CASE/out" 2>&1 || fail "$why: the job stays in the local queue: $(cat "$CASE/out")"
    expect_record '.host == "local" and .fallback == "isolation-refused"' "$why: refused"
    grep -E "isolated VM refused: .*($want)" "$CASE/out" >/dev/null || fail "$why: concrete reason: $(cat "$CASE/out")"
    [ ! -e "$CTL/docker.log" ] || fail "$why: docker was used: $(cat "$CTL/docker.log")"
    [ "$(wc -l < "$TMP_ROOT/isoref-$why-runs")" -eq 1 ] || fail "$why: the job ran exactly once, here"
    ! ls -d "$root"/[0-9]* "$root"/isolated/[0-9]* >/dev/null 2>&1 || fail "$why: job files remain: $(ls "$root" "$root/isolated")"
  done
  setup_isolated isobad true
  for options in 'allow=docker' 'allow=namespaces' 'load=edge:local' 'vm=default' 'vm=colima' 'vm=colima-default' 'vm=Iso' 'vm=a vm=b' \
    'vm=iso allow=everything' 'vm=iso allow=namespaces load=edge:local'; do
    printf 'host fake-mac\nproject p image=img:1 %s\n' "$options" > "$HOME_FM/config/heavy-remote"
    heavy --remote >/dev/null 2>"$CASE/err"; expect_code 2 "$?" "invalid options: $options"
    assert_grep 'invalid line 2' "$CASE/err" "the refusal names the line for: $options"
  done
  printf 'host fake-mac\nproject p vm=iso\n' > "$HOME_FM/config/heavy-remote"
  heavy --remote >/dev/null 2>&1; expect_code 2 "$?" "an isolated VM without an image"
  printf 'host fake-mac\ncommand p native vm=iso -- bash t/job.sh\n' > "$HOME_FM/config/heavy-remote"
  heavy --remote >/dev/null 2>&1; expect_code 2 "$?" "a native command with an isolated VM"
  # The runner itself refuses the default profile and permissions without a VM.
  touch "$CTL/vm/default"
  for options in '{"vm":"default","image":"i"}' '{"vm":"colima-default","image":"i"}' '{"allow":["docker"],"image":"i"}' '{"vm":"iso","allow":["docker"]}'; do
    mkdir -p "$REMOTE_HOME/.fm-heavy-remote/j"
    printf '%s\n' "$options" | jq '. + {id: "j"}' > "$REMOTE_HOME/.fm-heavy-remote/j/manifest.json"
    PATH="$FAKEBIN:$PATH" HOME="$REMOTE_HOME" FAKE_SSH_CTL="$CTL" python3 "$RUNNER" start "$REMOTE_HOME/.fm-heavy-remote/j" >/dev/null 2>&1
    expect_code 15 "$?" "the runner refuses $options"
    [ ! -e "$REMOTE_HOME/.fm-heavy-remote/j/started" ] || fail "a refused job must not be started: $options"
  done
  pass "fm-heavy --remote: an isolated VM that is stopped, missing, shares anything else or could write what this host runs refuses with the reason and never uses another VM"
}

# Path callers must select the same approval and remote options as name callers.
test_project_paths() {
  local input
  setup_services pathservices 'echo "$DATABASE_URL" > "$HOME/url"'
  mkdir -p "$HOME_FM/projects"
  ln -s "$REPO" "$HOME_FM/projects/p"
  # Select an approval-specific image, rather than the global default.
  sed -i 's/project p service=/project p image=project-linux:1 service=/' "$HOME_FM/config/heavy-remote"
  for input in "$HOME_FM/projects/p/" "$REPO"; do
    heavy --project "$input" --remote >"$CASE/out" 2>&1 || fail "approved clone path: $(cat "$CASE/out")"
    expect_record '.project == "p" and .host == "fake-mac" and .outcome == "pass"' "clone name record"
    assert_grep ' project-linux:1 python3 ' "$CTL/docker.log" "approval image must reach the remote job"
    [ "$(cat "$REMOTE_HOME/url")" = "postgres://localhost:$P1/t" ] || fail "approval environment must reach the job"
    expect_services_removed "path services"
    : > "$CTL/docker.log"
  done

  setup pathroot 'echo ran'
  printf 'host fake-mac\nproject repo\n' > "$HOME_FM/config/heavy-remote"
  heavy --project "$REPO" --remote >/dev/null 2>&1 || fail "current repository root path"
  expect_record '.project == "repo" and .host == "fake-mac"' "repository basename record"
  heavy --project . --remote >/dev/null 2>&1 || fail "relative repository root"

  setup pathunapproved 'echo local'
  mkdir -p "$HOME_FM/projects/session-kit" "$CASE/elsewhere/p"
  printf 'host fake-mac\nproject p\noffload\n' > "$HOME_FM/config/heavy-remote"
  heavy --project "$HOME_FM/projects/session-kit" --remote >/dev/null 2>&1
  expect_code 2 "$?" "unapproved clone path refuses remote"
  heavy --project "$HOME_FM/projects/session-kit" >/dev/null 2>&1 || fail "unapproved clone stays local"
  expect_record '.project == "session-kit" and .host == "local"' "unapproved clone record"
  heavy --project "$CASE/elsewhere/p" --remote >/dev/null 2>&1
  expect_code 2 "$?" "an arbitrary path cannot borrow an approved basename"
  [ ! -s "$CTL/log" ] || fail "unapproved paths must never contact the host"
  printf 'host fake-mac\nproject *\n' > "$HOME_FM/config/heavy-remote"
  heavy --project "$HOME_FM/projects/session-kit" --remote >/dev/null 2>&1 || fail "wildcard retains its meaning"
  expect_record '.project == "session-kit" and .host == "fake-mac"' "wildcard path record"
  pass "fm-heavy: clone and repository paths use named approvals, options and records without approving other projects"
}

# Exercise macOS admission portably without changing the runner under test.
mock_host_platform() {
  local python
  python=$(command -v python3)
  cat > "$FAKEBIN/python3" <<SH
#!/usr/bin/env bash
if [ "\$HOME" = "\$FAKE_SSH_HOME" ] && [ "\${2:-}" = start ]; then
  exec '$python' -c 'import runpy, sys; sys.platform = "$1"; sys.argv = sys.argv[1:]; runpy.run_path(sys.argv[0], run_name="__main__")' "\$@"
fi
exec '$python' "\$@"
SH
  chmod +x "$FAKEBIN/python3"
}

heavy_command() {
  (cd "$REPO" && PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_FM" FM_HEAVY_LOCK="$LOCK" \
    FAKE_SSH_CTL="$CTL" FAKE_SSH_HOME="$REMOTE_HOME" RUNNER_SRC="$RUNNER" "$HEAVY" --class test --task t --project p --remote "$@") 3>&- 4>&- 5>&-
}

native_approval() {
  mock_host_platform darwin
  sed -i 's/^command p --/command p native --/' "$HOME_FM/config/heavy-remote"
}

test_exact_native_approvals() {
  setup native-exact 'printf "%s\n" "$CHOICE:$*"'
  mock_host_platform darwin
  printf '%s\n' 'host fake-mac' 'command p native env=CHOICE=exact -- bash t/job.sh --task lane --feature receipt' > "$HOME_FM/config/heavy-remote"
  heavy_command -- bash t/job.sh --task lane --feature receipt > "$CASE/out" 2>&1 || fail "exact native command"
  assert_grep 'exact:--task lane --feature receipt' "$CASE/out" "task arguments require exact native approval"
  heavy_command -- bash t/job.sh --task lane --feature other >/dev/null 2>&1; expect_code 2 "$?" "changed native arguments are unapproved"
  heavy_command -- bash t/job.sh --task lane --feature receipt --extra >/dev/null 2>&1; expect_code 2 "$?" "additional native arguments are unapproved"
  heavy_command -- bash t/job.sh --task lane >/dev/null 2>&1; expect_code 2 "$?" "shorter native argv is unapproved"
  pass "fm-heavy: native approvals match every command word and task-specific argument exactly"
}

test_native_jobs() {
  local bad
  setup native 'echo "native:$NATIVE_ENV" >> "$HOME/runs"; mkdir pictures; echo native-picture > pictures/receipt.png'
  mock_host_platform darwin
  make_fake_docker "$FAKEBIN"
  # Native Swift/Xcode work in a monorepo must not depend on its Node package.
  printf 'invalid package' > "$REPO/package.json"
  printf '%s\n' 'host fake-mac' 'image global-linux:1' 'host-slots 2' \
    'command p native env=NATIVE_ENV=yes -- bash t/job.sh --task lane' > "$HOME_FM/config/heavy-remote"
  hold_host
  heavy_command --output-dir pictures --output-to "$HOME_FM/data/t/native-pictures" -- bash t/job.sh --task lane \
    > "$CASE/out" 2>&1 || fail "native second slot: $(cat "$CASE/out")"
  release_host
  [ "$(cat "$REMOTE_HOME/runs")" = native:yes ] || fail "native command and env ran directly"
  [ ! -s "$CTL/docker.log" ] || fail "native may not invoke docker even with global image"
  assert_grep native-picture "$HOME_FM/data/t/native-pictures/receipt.png" "native pictures return through the entry point"
  expect_record '.outcome == "pass" and .host == "fake-mac"' "native record"
  printf '%s\n' 'host fake-mac' 'command p native -- bash t/job.sh' > "$HOME_FM/config/heavy-remote"
  mock_host_platform linux
  heavy --remote > "$CASE/out" 2>&1; expect_code 65 "$?" "native refuses Linux"
  assert_grep 'require macOS' "$CASE/out" "native host refusal explains requirement"
  for bad in 'command p native image=linux:1 -- bash t/job.sh' \
    'service db pg 5432 1g\ncommand p native service=db -- bash t/job.sh' \
    'command p native native -- bash t/job.sh' 'project p native'; do
    printf 'host fake-mac\nimage global:1\n%b\n' "$bad" > "$HOME_FM/config/heavy-remote"
    heavy --remote >/dev/null 2>&1; expect_code 2 "$?" "invalid native approval $bad"
  done
  [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "only the admitted native command ran"
  pass "fm-heavy: native bypasses global image and Node preparation, shares slots, and refuses incompatible options and Linux"
}

test_native_build_class() {
  setup native-build 'echo build >> "$FAKE_SSH_CTL/runs"'
  mock_host_platform darwin
  printf '%s\n' 'host fake-mac' 'image global-linux:1' 'command p native -- bash t/job.sh' > "$HOME_FM/config/heavy-remote"
  heavy --class build --remote > "$CASE/out" 2>&1 || fail "approved native build: $(cat "$CASE/out")"
  expect_record '.class == "build" and .host == "fake-mac" and .outcome == "pass" and .entry_kind == "execution"' "native build is filed as a build"
  heavy --class build > "$CASE/out" 2>&1; expect_code 2 "$?" "native build requires explicit --remote"
  [ "$(wc -l < "$CTL/runs")" -eq 1 ] || fail "only explicit native build runs"
  printf '%s\n' 'host fake-mac' 'image global-linux:1' 'command p -- bash t/job.sh' 'offload' > "$HOME_FM/config/heavy-remote"
  : > "$CTL/log"
  heavy --class build > "$CASE/out" 2>&1 || fail "container build remains local"
  expect_record '.class == "build" and .host == "local" and .outcome == null' "container build remains local with offload"
  heavy --class build --remote >/dev/null 2>&1; expect_code 2 "$?" "container builds remain ineligible for remote"
  [ ! -s "$CTL/log" ] || fail "container build never contacts host"
  pass "fm-heavy: native builds use explicit remote approval and build records; container builds remain local"
}

test_remote_only_transfer_retry() {
  local mode opts
  for mode in native output container; do
    setup "remote-transfer-$mode" 'if [ "$HOME" != "$FAKE_SSH_HOME" ]; then echo local > "$FAKE_SSH_CTL/local-ran"; exit 99; fi; echo ran >> "$HOME/runs"; mkdir pictures; echo picture > pictures/receipt.png' 20
    opts=(--remote)
    if [ "$mode" = native ]; then
      mock_host_platform darwin
      sed -i 's/command p --/command p native --/' "$HOME_FM/config/heavy-remote"
    elif [ "$mode" = container ]; then
      opts=(--remote-only)
    else
      native_approval
      opts=(--remote --output-dir pictures --output-to "$HOME_FM/data/t/pictures")
    fi
    rule partial partial 'tar -xf' 1 'd=$(printf "%s" "$CMD" | sed -n "s/.*mkdir -p \([^ ]*\) .*/\1/p"); mkdir -p "$d"; head -c 100 "$RUNNER_SRC" > "$d/runner.py"'
    FM_HEAVY_REMOTE_RECHECK=0 heavy "${opts[@]}" > "$CASE/out" 2>&1 || fail "remote-only retry after interrupted upload: $(cat "$CASE/out")"
    expect_record '.host == "fake-mac" and .outcome == "pass"' "upload retry succeeds remotely"
    [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "interrupted upload never duplicates command"
    assert_absent "$CTL/local-ran" "interrupted upload never runs locally"
    expect_host_clean "partial upload and completed scratch cleaned"
    if [ "$mode" = output ]; then assert_grep picture "$HOME_FM/data/t/pictures/receipt.png" "pictures return after upload retry"; fi
  done
  pass "fm-heavy: native, output and --remote-only container jobs retry a verified absent interrupted upload remotely without duplicate execution"
}

test_output_rejection_keeps_execution_evidence() {
  local job summary
  setup output-rejected-evidence true
  native_approval
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
  expect_code 65 "$?" "a passed command with absent output still rejects"
  expect_record '.outcome == "rejected" and .entry_kind == "execution" and .command_exit == 0 and .command_started_at != null and .command_ended_at != null' "output-only rejection preserves verified execution"
  summary=$("$SUMMARY" --executions --log "$LOG")
  printf '%s\n' "$summary" | awk 'NR > 1 {e += $4; u += $5} END {exit !(e == 1 && u == 0)}' || fail "verified rejected-output command counts as an execution: $summary"

  setup output-rejected-reconcile true
  native_approval
  rule gone drop 'runner.py (wait|status)' -1
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
  expect_code 75 "$?" "unknown output job awaits reconciliation"
  job=$(last_record | jq -r .job)
  HOME="$REMOTE_HOME" python3 "$RUNNER" wait "$REMOTE_HOME/.fm-heavy-remote/$job" 20 >/dev/null
  rm "$CTL/rules/gone"
  new_candidate 'echo next'
  heavy --remote > "$CASE/out" 2>&1 || fail "reconcile output-only rejection and execute next candidate"
  jq -e '.outcome == "rejected" and .command_verified == true' "$HOME_FM/state/heavy-remote/$job/reconciled.json" >/dev/null || fail "rejected receipt distinguishes verified command evidence"
  summary=$("$SUMMARY" --executions --log "$LOG")
  printf '%s\n' "$summary" | awk 'NR > 1 {e += $4; u += $5} END {exit !(e == 2 && u == 0)}' || fail "reconciled rejected-output command counts as an execution: $summary"
  pass "fm-heavy: output-only rejection preserves verified command evidence and execution counts directly and after recovery"
}

test_native_requires_remote() {
  local offload
  for offload in '' offload; do
    setup "native-explicit-$offload" 'test "${NATIVE_ENV:-}" = host || exit 99; echo native >> "$HOME/runs"'
    mock_host_platform darwin
    printf '%s\n' 'host fake-mac' 'command p native env=NATIVE_ENV=host -- bash t/job.sh' "$offload" > "$HOME_FM/config/heavy-remote"
    heavy > "$CASE/out" 2>&1; expect_code 2 "$?" "native approval requires an explicit remote request"
    assert_grep 'needs --remote' "$CASE/out" "native refusal names the required flag"
    [ ! -s "$CTL/log" ] || fail "native approval alone never contacts host"
    hold_local
    heavy > "$CASE/out" 2>&1; expect_code 2 "$?" "native approval cannot implicitly offload"
    release_local
    heavy --remote > "$CASE/out" 2>&1 || fail "explicit native request: $(cat "$CASE/out")"
    expect_record '.host == "fake-mac" and .outcome == "pass"' "explicit native request uses host"
    [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "only the explicit request executes"
  done
  pass "fm-heavy: native approvals require --remote, with or without offload and independent of local occupancy"
}

test_remote_only_queue() {
  local mode obstacle pid opts job entries
  for mode in native output; do
    for obstacle in client host unreachable unknown; do
      setup "remote-queue-$mode-$obstacle" 'echo old > "$HOME/old"; until [ -e "$HOME/release" ]; do sleep 0.1; done' 20
      if [ "$obstacle" = unknown ]; then
        rule gone drop 'runner.py (wait|status)' -1
        heavy --remote > "$CASE/out" 2>&1; expect_code 75 "$?" "create unknown running job"
        job=$(last_record | jq -r .job)
        rm "$CTL/rules/gone"
      fi
      new_candidate 'if [ "$HOME" != "$FAKE_SSH_HOME" ]; then echo local > "$FAKE_SSH_CTL/local-ran"; exit 99; fi; echo ran >> "$HOME/runs"; mkdir pictures; echo picture > pictures/receipt.png'
      opts=()
      if [ "$mode" = native ]; then
        mock_host_platform darwin
        printf '%s\n' 'command p native -- bash t/job.sh' > "$CASE/approval"
        sed -i '/^command /d' "$HOME_FM/config/heavy-remote"
        cat "$CASE/approval" >> "$HOME_FM/config/heavy-remote"
      else
        native_approval
        opts=(--output-dir pictures --output-to "$HOME_FM/data/t/pictures")
      fi
      observe_remote_checks
      case "$obstacle" in
        client) hold_remote ;;
        host) hold_host ;;
        unreachable) rule blip drop '^true$' -1 ;;
      esac
      entries=0; [ ! -f "$LOG" ] || entries=$(wc -l < "$LOG")
      FM_HEAVY_REMOTE_RECHECK=0 heavy --remote "${opts[@]}" > "$CASE/out" 2>&1 3>&- 4>&- 5>&- & pid=$!
      wait_for_recheck
      if [ -f "$LOG" ]; then [ "$(wc -l < "$LOG")" -eq "$entries" ] || fail "queued request must not finish early"; fi
      assert_absent "$CTL/local-ran" "remote-only request never runs locally while queued"
      case "$obstacle" in
        client) release_remote ;;
        host) release_host ;;
        unreachable) rm "$CTL/rules/blip" ;;
        unknown) : > "$REMOTE_HOME/release" ;;
      esac
      wait "$pid" || fail "remote-only $mode resumes after $obstacle: $(cat "$CASE/out")"
      expect_record '.host == "fake-mac" and .outcome == "pass" and .wait_s >= 0' "remote-only job waits then uses host"
      [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "queued command runs once"
      assert_absent "$CTL/local-ran" "remote-only request never falls back locally"
      if [ "$mode" = output ]; then assert_grep picture "$HOME_FM/data/t/pictures/receipt.png" "queued pictures return"; fi
      if [ "$obstacle" = unknown ]; then
        jq -e '.outcome == "pass"' "$HOME_FM/state/heavy-remote/$job/reconciled.json" >/dev/null || fail "old running job reconciles before new command"
      fi
    done
  done
  pass "fm-heavy: native and output jobs wait remotely for client/host capacity, connectivity and earlier jobs, then run once"
}

test_remote_only_queue_timeout() {
  local mode obstacle opts
  for mode in native output; do
    for obstacle in client host unreachable; do
      setup "remote-queue-timeout-$mode-$obstacle" 'echo unexpected > "$FAKE_SSH_CTL/ran"' 2
      opts=()
      if [ "$mode" = native ]; then
        mock_host_platform darwin
        sed -i 's/command p --/command p native --/' "$HOME_FM/config/heavy-remote"
      else
        native_approval
        opts=(--output-dir pictures --output-to "$HOME_FM/data/t/pictures")
      fi
      case "$obstacle" in
        client) hold_remote ;;
        host) hold_host ;;
        unreachable) rule down drop '^true$' -1 ;;
      esac
      FM_HEAVY_REMOTE_RECHECK=0 heavy --remote "${opts[@]}" > "$CASE/out" 2>&1 5>&-
      expect_code 76 "$?" "remote-only queue timeout differs from evidence rejection and command timeout"
      case "$obstacle" in client) release_remote ;; host) release_host ;; esac
      expect_record '.host == "fake-mac" and .outcome == "queue-timeout" and .entry_kind == "not-started" and .command_exit == null and .wait_s >= 2' "queue timeout records no execution"
      assert_absent "$CTL/ran" "queue timeout never executes locally or remotely"
      assert_absent "$HOME_FM/data/t/pictures" "queue timeout never creates output destination"
    done
  done
  pass "fm-heavy: remote-only admission timeout is bounded and distinguishable from rejection or command timeout"
}

test_failed_command_output() {
  local scenario body code outcome result job returned
  for scenario in failed invalid missing timeout; do
    returned=
    case "$scenario" in
      failed) body='mkdir pictures; echo failed > pictures/error.png; exit 9'; code=9; outcome=failed; returned=1 ;;
      invalid) body='mkdir pictures; ln -s /etc/passwd pictures/link; exit 9'; code=9; outcome=failed ;;
      missing) body='exit 9'; code=9; outcome=failed ;;
      timeout) body='mkdir pictures; echo timeout > pictures/error.png; sleep 30'; code=124; outcome=timeout ;;
    esac
    setup "output-error-$scenario" "$body" 1
    native_approval
    heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
    expect_code "$code" "$?" "failed command keeps its $scenario result"
    expect_record ".outcome == \"$outcome\" and .exit == $code and .entry_kind == \"execution\" and .command_exit != null" "failure retains command evidence"
    result=$HOME_FM/state/heavy-remote/$(last_record | jq -r .job)/result.json
    if [ -n "$returned" ]; then
      assert_grep failed "$HOME_FM/data/t/result/error.png" "failed command returns its pictures"
      jq -e '.output == {directory: "pictures", files: 1, bytes: 7, error: null}' "$result" >/dev/null || fail "failed command output record"
      expect_host_clean "returned failed output scratch removed"
    else
      [ "$scenario" != invalid ] || jq -e '.output.error != null and .artifacts["output.tar"] == null' "$result" >/dev/null || fail "unsafe failed output never packs"
      [ "$scenario" != timeout ] || jq -e '.output == null and .artifacts["output.tar"] == null' "$result" >/dev/null || fail "timed-out command never packs output"
      assert_absent "$HOME_FM/data/t/result" "$scenario command returns no pictures"
    fi

    setup "output-reconcile-error-$scenario" "$body" 1
    native_approval
    rule gone drop 'runner.py (wait|status)' -1
    heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
    expect_code 75 "$?" "lost failed job remains unknown until collection"
    job=$(last_record | jq -r .job)
    HOME="$REMOTE_HOME" python3 "$RUNNER" wait "$REMOTE_HOME/.fm-heavy-remote/$job" 20 >/dev/null
    rm "$CTL/rules/gone"
    new_candidate 'echo next'
    heavy --remote > "$CASE/out" 2>&1 || fail "new job after failure reconciliation: $(cat "$CASE/out")"
    result=$HOME_FM/state/heavy-remote/$job
    jq -e --arg outcome "$outcome" '.outcome == $outcome' "$result/reconciled.json" >/dev/null || fail "reconciliation retains $scenario outcome"
    if [ -n "$returned" ]; then
      assert_grep failed "$HOME_FM/data/t/result/error.png" "reconciled failure returns its pictures"
    else
      assert_absent "$HOME_FM/data/t/result" "reconciled $scenario returns no pictures"
    fi
  done
  # An unreachable host while the pictures are fetched still keeps the failure.
  setup output-error-unreachable 'mkdir pictures; echo failed > pictures/error.png; exit 9' 1
  native_approval
  rule archive drop 'head -c' -1
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
  expect_code 9 "$?" "unreachable output fetch keeps the failed exit code"
  expect_record '.outcome == "failed" and .exit == 9 and .entry_kind == "execution"' "unreachable output fetch keeps the failure"
  assert_grep 'no output returned for the failed command' "$CASE/out" "unreachable output fetch warns"
  assert_absent "$HOME_FM/data/t/result" "unreachable output fetch returns no pictures"
  expect_host_clean "failed run scratch removed after unreachable output fetch"
  # Runs that never start return nothing: an unapproved command and a host refusal.
  setup output-refused 'echo ran > "$HOME/runs"; mkdir pictures; echo refused > pictures/error.png; exit 9'
  native_approval
  sed -i 's/-- bash t\/job.sh$/-- bash t\/other.sh/' "$HOME_FM/config/heavy-remote"
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
  expect_code 2 "$?" "unapproved output command refuses"
  sed -i 's/-- bash t\/other.sh$/-- bash t\/job.sh/' "$HOME_FM/config/heavy-remote"
  mock_host_platform linux
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
  expect_code 65 "$?" "host refusal rejects the native job"
  expect_record '.outcome == "rejected" and .entry_kind == "not-started"' "refused job never starts"
  assert_absent "$REMOTE_HOME/runs" "refused jobs never execute"
  assert_absent "$HOME_FM/data/t/result" "refused jobs return no pictures"
  pass "fm-heavy: failed commands return their output and keep their status; timed-out and refused runs return none, directly and after reconciliation"
}

# A real file-size limit interrupts extraction after data has already been written.
test_output_extraction_recovery() {
  setup output-extraction true
  mkdir -p "$HOME_FM/data/t"
  python3 - "$CASE" <<'PYARCHIVE'
import hashlib, io, json, sys, tarfile
from pathlib import Path
root = Path(sys.argv[1])
with tarfile.open(root / "output.tar", "w") as archive:
    data = b"picture" * 10000
    member = tarfile.TarInfo("nested/receipt.png")
    member.size = len(data)
    archive.addfile(member, io.BytesIO(data))
path = root / "output.tar"
(root / "result.json").write_text(json.dumps({"artifacts": {"output.tar": {"bytes": path.stat().st_size, "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}}}))
PYARCHIVE
  (ulimit -f 8; python3 "$RUNNER" receive-output "$CASE/output.tar" "$HOME_FM/data/t/result" "$HOME_FM/data/t" "$CASE/result.json") > "$CASE/out" 2>&1
  expect_code 10 "$?" "partial extraction refuses"
  assert_absent "$HOME_FM/data/t/result" "partial extraction leaves no final directory"
  [ -z "$(find "$HOME_FM/data/t" -mindepth 1 -print -quit)" ] || fail "failed extraction cleans staging files"
  python3 "$RUNNER" receive-output "$CASE/output.tar" "$HOME_FM/data/t/result" "$HOME_FM/data/t" "$CASE/result.json" || fail "retry returns full pictures"
  [ "$(wc -c < "$HOME_FM/data/t/result/nested/receipt.png")" -eq 70000 ] || fail "retry preserves complete pictures"
  # A target appearing after preflight must survive publication untouched.
  local kind
  for kind in directory file symlink; do
    python3 - "$RUNNER" "$CASE/output.tar" "$HOME_FM/data/t/$kind" "$HOME_FM/data/t" "$CASE/result.json" "$kind" "$CASE" <<'PYCOLLISION' > "$CASE/collision" 2>&1
import os, runpy, shutil, sys
runner, archive, destination, root, result, kind, case = sys.argv[1:]
copy = shutil.copyfileobj
def create_target(source, target):
    copy(source, target)
    if kind == "directory":
        os.mkdir(destination)
    elif kind == "file":
        with open(destination, "w") as handle:
            handle.write("untouched")
    else:
        os.symlink(case, destination)
shutil.copyfileobj = create_target
sys.argv = [runner, "receive-output", archive, destination, root, result]
runpy.run_path(runner, run_name="__main__")
PYCOLLISION
    expect_code 10 "$?" "publication refuses new $kind target"
    case "$kind" in
      directory) [ -d "$HOME_FM/data/t/$kind" ] && [ -z "$(ls -A "$HOME_FM/data/t/$kind")" ] || fail "existing directory remains empty" ;;
      file) [ "$(cat "$HOME_FM/data/t/$kind")" = untouched ] || fail "existing file remains untouched" ;;
      symlink) [ "$(readlink "$HOME_FM/data/t/$kind")" = "$CASE" ] || fail "existing symlink remains untouched" ;;
    esac
    [ -z "$(find "$HOME_FM/data/t" -name '.fm-heavy-output-*' -print -quit)" ] || fail "publication refusal cleans staging"
  done
  pass "fm-heavy: extraction retries completely, cleans partial files and never replaces a destination that appears during extraction"
}

test_output_return() {
  local destination result
  setup output 'mkdir -p pictures/nested; printf picture > "pictures/nested/receipt one.png"; printf proof > pictures/build.txt'
  native_approval
  destination=$HOME_FM/data/t/pictures
  heavy --remote --output-dir pictures --output-to "$destination" > "$CASE/out" 2>&1 || fail "picture return: $(cat "$CASE/out")"
  [ "$(cat "$destination/nested/receipt one.png")" = picture ] || fail "picture contents"
  [ "$(cat "$destination/build.txt")" = proof ] || fail "other regular output"
  result=$HOME_FM/state/heavy-remote/$(last_record | jq -r .job)/result.json
  jq -e '.output == {directory: "pictures", files: 2, bytes: 12, error: null}
    and .artifacts["output.tar"].bytes <= 536870912 and (.artifacts["output.tar"].sha256 | length) == 64' "$result" >/dev/null || fail "output result record"
  expect_host_clean "returned output scratch removed"
  new_candidate 'mkdir pictures; python3 -c "from pathlib import Path; p=Path(\"pictures\")/(\"d\"*180)/(\"e\"*180); p.mkdir(parents=True); (p/(\"n\"*140+\".png\")).write_text(\"long-picture\")"'
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/long" > "$CASE/out" 2>&1 || fail "long output names: $(cat "$CASE/out")"
  if ! python3 - "$HOME_FM/data/t/long" <<'PYLONG'
import sys
from pathlib import Path
assert (Path(sys.argv[1])/('d'*180)/('e'*180)/('n'*140+'.png')).read_text() == 'long-picture'
PYLONG
  then fail "long regular output paths retain names and contents"; fi
  new_candidate 'mkdir pictures; python3 -c "open(\"pictures/large.png\", \"wb\").truncate(70 * 1024 * 1024)"'
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/large" > "$CASE/out" 2>&1 || fail "pictures above the old cap return: $(cat "$CASE/out")"
  [ "$(wc -c < "$HOME_FM/data/t/large/large.png")" -eq 73400320 ] || fail "large picture retained completely"
  pass "fm-heavy: nested regular pictures and large pictures return into task data and are recorded"
}

test_output_requires_native() {
  setup container-output 'echo unexpected > "$FAKE_SSH_CTL/ran"'
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
  expect_code 2 "$?" "container output return refuses"
  assert_grep 'output return requires a native command approval' "$CASE/out" "native-only output refusal explains policy"
  [ ! -s "$CTL/log" ] || fail "container output refusal happens before transfer"
  assert_absent "$CTL/ran" "container output refusal never executes"
  pass "fm-heavy: output return requires a native command approval before any host contact"
}

test_output_destination_after_reconcile() {
  local job
  setup output-same-destination 'echo ran >> "$HOME/runs"; mkdir pictures; echo recovered > pictures/receipt.png'
  native_approval
  rule archive drop 'head -c' -1
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
  expect_code 75 "$?" "unreachable archive keeps first output job unknown"
  job=$(last_record | jq -r .job)
  rm "$CTL/rules/archive"
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
  expect_code 65 "$?" "reconciled destination refuses before launching replacement"
  assert_grep recovered "$HOME_FM/data/t/result/receipt.png" "reconciliation returns original pictures"
  expect_record '.outcome == "rejected" and .entry_kind == "not-started" and .command_exit == null' "replacement is never executed"
  [ "$(wc -l < "$REMOTE_HOME/runs")" -eq 1 ] || fail "destination filled during reconciliation never launches another command"
  jq -e '.outcome == "pass"' "$HOME_FM/state/heavy-remote/$job/reconciled.json" >/dev/null || fail "original command remains passed"
  pass "fm-heavy: reconciliation rechecks the destination before a replacement can consume a host slot"
}

test_output_refusals() {
  local source destination mode
  setup outputpaths 'mkdir pictures; echo picture > pictures/receipt.png'
  native_approval
  mkdir -p "$HOME_FM/data/t" "$CASE/outside"
  ln -s "$CASE/outside" "$HOME_FM/data/t/link"
  for source in ../pictures /pictures pictures/../pictures pictures//nested; do
    heavy --remote --output-dir "$source" --output-to "$HOME_FM/data/t/result" >/dev/null 2>&1
    expect_code 2 "$?" "source path escape $source"
  done
  for destination in "$CASE/outside/result" "$HOME_FM/data/t/../result" "$HOME_FM/data/t/link/result" "$HOME_FM/data/t"; do
    heavy --remote --output-dir pictures --output-to "$destination" >/dev/null 2>&1
    expect_code 2 "$?" "destination escape $destination"
  done
  heavy --remote --output-dir pictures >/dev/null 2>&1; expect_code 2 "$?" "both output flags required"
  heavy --remote --output-dir '' --output-to '' >/dev/null 2>&1; expect_code 2 "$?" "empty output arguments refuse"
  heavy --output-dir pictures --output-to "$HOME_FM/data/t/result" >/dev/null 2>&1; expect_code 2 "$?" "output requires explicit remote request"
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" --task ../other >/dev/null 2>&1
  expect_code 2 "$?" "task path traversal"
  [ ! -s "$CTL/log" ] || fail "invalid output paths must refuse before contacting host"
  for mode in symlink-file symlink-dir symlink-root fifo oversized too-many missing; do
    case $mode in
      symlink-file) source='mkdir pictures; ln -s /etc/passwd pictures/secret' ;;
      symlink-dir) source='mkdir pictures; ln -s /tmp pictures/escape' ;;
      symlink-root) source='ln -s /tmp pictures' ;;
      fifo) source='mkdir pictures; mkfifo pictures/pipe' ;;
      oversized) source="mkdir pictures; python3 -c 'open(\"pictures/large\", \"wb\").truncate(536870913)'" ;;
      too-many) source="mkdir pictures; python3 -c '[open(\"pictures/%d\" % n, \"w\").close() for n in range(4097)]'" ;;
      missing) source='true' ;;
    esac
    new_candidate "$source"
    heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/$mode" > "$CASE/out" 2>&1
    expect_code 65 "$?" "unsafe output $mode"
    [ "$mode" != oversized ] || assert_grep '512 MiB' "$CASE/out" "size refusal names the fixed cap"
    expect_record '.outcome == "rejected"' "unsafe output never passes"
    assert_absent "$HOME_FM/data/t/$mode" "unsafe output is never extracted"
  done
  pass "fm-heavy: output paths, symlinks, special files, missing output and size overflow refuse safely"
}

test_output_archive_tampering() {
  local mode script
  for mode in checksum traversal absolute symlink hardlink oversized duplicate conflict; do
    setup "archive-$mode" 'mkdir pictures; echo picture > pictures/receipt.png'
    native_approval
    # Change the archive just before its separate collection; except for checksum,
    # update the envelope too, so extraction must independently reject its paths.
    script='d=$(find .fm-heavy-remote -mindepth 1 -maxdepth 1 -type d | head -1)'
    script+=$'\n'"python3 - \"\$d\" '$mode' <<'PY'
import hashlib, io, json, os, sys, tarfile
d, mode = sys.argv[1:]
p = d + '/output.tar'
if mode == 'checksum':
    with open(p, 'ab') as f: f.write(b'bad')
else:
    with tarfile.open(p, 'w') as t:
        m = tarfile.TarInfo('../escaped' if mode == 'traversal' else '/escaped' if mode == 'absolute' else 'link')
        if mode in ('symlink', 'hardlink'):
            m.type = tarfile.SYMTYPE if mode == 'symlink' else tarfile.LNKTYPE
            m.linkname = '/tmp/escaped'
        t.addfile(m)
        if mode == 'duplicate': t.addfile(m)
        if mode == 'conflict': t.addfile(tarfile.TarInfo('link/child'))
    if mode == 'oversized':
        with open(p, 'ab') as f: f.truncate(536870913)
    with open(d + '/result.json') as f: r = json.load(f)
    with open(p, 'rb') as f: digest = hashlib.sha256(f.read()).hexdigest()
    r['artifacts']['output.tar'] = {'bytes': os.path.getsize(p), 'sha256': digest}
    with open(d + '/result.json', 'w') as f: json.dump(r, f)
PY"
    rule tamper pre 'tar -cf - result.json run.log' 1 "$script"
    heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/result" > "$CASE/out" 2>&1
    expect_code 65 "$?" "tampered archive $mode"
    expect_record '.outcome == "rejected"' "tampered output never passes"
    assert_absent "$HOME_FM/data/t/result" "tampered output never extracted"
    assert_absent "$HOME_FM/data/t/escaped" "archive cannot escape"
  done
  pass "fm-heavy: the receiver checks archive integrity, size, traversal, symlinks and hardlinks independently"
}

test_output_recovery() {
  local job result destination
  setup outputrecovery 'mkdir pictures; echo recovered > pictures/receipt.png'
  native_approval
  destination=$HOME_FM/data/t/recovered
  rule gone drop 'runner.py (wait|status)' -1
  heavy --remote --output-dir pictures --output-to "$destination" > "$CASE/out" 2>&1
  expect_code 75 "$?" "connection loss keeps output job unknown"
  job=$(last_record | jq -r .job)
  HOME="$REMOTE_HOME" python3 "$RUNNER" wait "$REMOTE_HOME/.fm-heavy-remote/$job" 20 >/dev/null
  rm "$CTL/rules/gone"
  # Exhausted output reconnects must also preserve the finished job and record.
  rule archive drop 'head -c' -1
  sed -i 's/command p native --/command p --/' "$HOME_FM/config/heavy-remote"
  new_candidate 'echo next'
  heavy --remote > "$CASE/out" 2>&1 || fail "new job may fall back while old output remains unreachable"
  assert_present "$HOME_FM/state/heavy-remote/unknown-fake-mac/$job.json" "old output record stays open"
  assert_present "$REMOTE_HOME/.fm-heavy-remote/$job/output.tar" "old archive stays on host"
  rm "$CTL/rules/archive"
  heavy --remote > "$CASE/out" 2>&1 || fail "new request returns old output: $(cat "$CASE/out")"
  assert_grep recovered "$destination/receipt.png" "old job pictures return to their original task destination"
  result=$HOME_FM/state/heavy-remote/$job/reconciled.json
  jq -e '.outcome == "pass"' "$result" >/dev/null || fail "old output job closes as passed"
  # A successful output return whose cleanup fails must not re-extract over it.
  setup outputcleanup 'mkdir pictures; echo once > pictures/receipt.png'
  native_approval
  rule cleanup drop 'runner.py cleanup' -1
  heavy --remote --output-dir pictures --output-to "$HOME_FM/data/t/once" > "$CASE/out" 2>&1 || fail "output before cleanup failure"
  job=$(last_record | jq -r .job)
  rm "$CTL/rules/cleanup"
  new_candidate 'echo next'
  heavy --remote > "$CASE/out" 2>&1 || fail "recorded output collection is idempotent"
  jq -e '.outcome == "pass"' "$HOME_FM/state/heavy-remote/$job/reconciled.json" >/dev/null || fail "already returned output still passes"
  [ "$(cat "$HOME_FM/data/t/once/receipt.png")" = once ] || fail "returned pictures unchanged"
  pass "fm-heavy: lost connections preserve pictures, original destinations and completed collection across recovery"
}

test_exact_native_approvals
test_native_jobs
test_native_build_class
test_remote_only_transfer_retry
test_output_rejection_keeps_execution_evidence
test_native_requires_remote
test_remote_only_queue
test_remote_only_queue_timeout
test_failed_command_output
test_output_extraction_recovery
test_output_return
test_output_requires_native
test_output_destination_after_reconcile
test_output_refusals
test_output_archive_tampering
test_output_recovery
test_project_paths
test_pass_and_record
test_remote_comparison_refs
test_unexpected_comparison_ref
test_dirty_snapshot
test_hidden_untracked_snapshot
test_snapshot_failure
test_snapshot_bundle_failure
test_off_by_default_and_refusals
test_fallbacks_run_locally
test_prelaunch_refusal_does_not_reserve_a_slot
test_failed_command
test_timeout_cancels_only_the_jobs_processes
test_owned_processes_are_cleaned
test_killed_job_is_never_green
test_connection_lost_is_reconciled
test_unreachable_job_is_unknown
test_bad_results_are_rejected
test_duplicate_delivery
test_summary_reconciled_executions
test_unknown_job_blocks_until_reconciled
test_unknown_job_other_endings
test_live_client_with_orphaned_group_blocks_admission
test_supervisor_loss_after_reconciliation_blocks_admission
test_native_admission_waits_for_an_orphaned_group
test_abandoned_result_has_one_collector
test_runner_reconcile_ages_out_a_dead_start
test_signalled_wrapper_stops_only_its_job
test_unterminated_config_last_line
test_signal_during_eligibility_never_runs_locally
test_wrapper_only_signal_never_runs_locally
test_signal_during_collection_is_cancelled
test_signal_during_reconcile_keeps_the_record
test_killed_check_is_never_a_pass
test_dropped_collection_is_reconciled
test_partial_transfer_is_cleaned
test_cancelled_on_host_is_never_green
test_zombie_group_eperm_keeps_the_result
test_runner_refuses_bad_input
test_summary_compares_hosts
test_scoped_offload
test_bad_config_refuses_only_offload
test_queued_job_moves_to_the_freed_host
test_queued_job_signal_runs_nowhere
test_queue_order_with_remote_jobs
test_remote_only_container_jobs
test_precommand_cancellation_classification
test_dependency_cache_and_failures
test_each_project_runs_on_its_pinned_runtimes
test_project_without_dependencies_needs_no_lockfile
test_command_missing_on_host_cannot_run
test_e2e_browser_preparation
test_npm_dependency_cache
test_project_approvals
test_host_jobs_go_first_and_none_is_stopped
test_two_host_slots
test_image_runs_in_a_container
test_container_many_file_install
test_services_start_with_the_job_and_are_removed
test_isolated_vm_jobs
test_isolated_vm_job_cannot_reach_the_host
test_isolated_vm_refusals

echo '# all fm-heavy-remote tests passed'
