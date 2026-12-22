#!/usr/bin/env bash
# Behavioral coverage for bin/fm-heavy.sh and bin/fm-heavy-summary.sh: the
# wrapper runs a command on a private slot lock (never the machine's real one),
# leaves its environment and stdin alone, propagates its exit status, appends one
# record per job, including jobs killed while running or queued, records
# unavailable values as null, honours config/host-test-slots, admits waiting jobs
# in arrival order with a priority class and a time-limited short lane, and the summary
# reports queue wait against run time per project and class. Also the brief rule
# that points workers at the wrapper. The real systemd scope cases are skipped
# where systemd-run cannot create user scopes.
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-heavy)
HEAVY="$ROOT/bin/fm-heavy.sh"
SUMMARY="$ROOT/bin/fm-heavy-summary.sh"

for tool in flock jq systemd-run; do
  command -v "$tool" >/dev/null 2>&1 || { echo "# skip: $tool is not installed"; exit 0; }
done

make_home() {  # <name>
  mkdir -p "$TMP_ROOT/$1/state" "$TMP_ROOT/$1/config"
  printf '%s\n' "$TMP_ROOT/$1"
}

# A systemd-run that runs the command with no scope, so no cgroup counters exist.
make_unscoped_systemd_run() {  # <dir>
  local fakebin
  fakebin=$(fm_fakebin "$1")
  cat > "$fakebin/systemd-run" <<'SH'
#!/usr/bin/env bash
limit=()
while [ "$#" -gt 0 ]; do case "$1" in
  --user|--scope|-q|--unit=*) shift ;;
  -p) case "$2" in RuntimeMaxSec=*) limit=(timeout -k 10 "${2#*=}") ;; esac; shift 2 ;;
  *) break ;;
esac; done
exec ${limit[@]+"${limit[@]}"} "$@"
SH
  chmod +x "$fakebin/systemd-run"
  printf '%s\n' "$fakebin"
}

heavy() {  # <home> <lock> args...
  local home=$1 lock=$2
  shift 2
  FM_HOME="$home" FM_HEAVY_LOCK="$lock" "$HEAVY" "$@"
}

# Starts the wrapper in the background as its own process group; $! is the group
# id. A background job starts with SIGINT ignored, and bash cannot trap that.
heavy_group() {  # <home> <lock> args...
  local home=$1 lock=$2
  shift 2
  FM_HOME="$home" FM_HEAVY_LOCK="$lock" setsid env --default-signal=INT "$HEAVY" "$@" &
}

# Starts a slot holder in the background; $! is the flock parent. Killing that
# leaves its sleep running, which must not keep the test's output open.
hold_lock() {  # <lock> <seconds>
  flock -o "$1" sleep "$2" >/dev/null 2>&1 &
}

wait_for_lock_held() {  # <lock>
  local tries=0
  while flock -n "$1" true; do
    tries=$((tries + 1))
    [ "$tries" -le 100 ] || fail "timed out waiting for a holder of $1"
    sleep 0.1
  done
}

wait_for_file() {  # <path>
  local tries=0
  until [ -e "$1" ]; do
    tries=$((tries + 1))
    [ "$tries" -le 100 ] || fail "timed out waiting for $1"
    sleep 0.1
  done
}

test_record_and_exit_status() {
  local home fakebin log rc
  home=$(make_home record)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/record-bin")
  log="$home/state/heavy-jobs.jsonl"
  PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/record.lock" --class build --task t1 --project demo -- bash -c 'exit 7'
  rc=$?
  expect_code 7 "$rc" "the command's exit status"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "expected exactly one record, got: $(cat "$log")"
  jq -e '.task == "t1" and .project == "demo" and .class == "build" and .cmd == "bash"
    and .exit == 7 and .slot == 1 and .wait_s == (.started_at - .requested_at)
    and .run_s == (.ended_at - .started_at)' "$log" >/dev/null \
    || fail "record fields wrong: $(cat "$log")"
  pass "fm-heavy: one record per job and the command's exit status"
}

test_command_runs_as_by_hand() {
  local home fakebin out
  home=$(make_home byhand)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/byhand-bin")
  PATH="$fakebin:$PATH" LC_ALL=C.UTF-8 heavy "$home" "$TMP_ROOT/byhand.lock" --class test -- \
    bash -c 'env > "$1"' _ "$TMP_ROOT/byhand.env" || fail "command failed"
  assert_grep "LC_ALL=C.UTF-8" "$TMP_ROOT/byhand.env" "the worker's LC_ALL must reach the command"
  assert_no_grep "_FMH_" "$TMP_ROOT/byhand.env" "wrapper state must not reach the command"
  (unset LC_ALL; PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/byhand.lock" --class test -- \
    bash -c 'env > "$1"' _ "$TMP_ROOT/byhand-unset.env") || fail "command failed"
  assert_no_grep "LC_ALL=" "$TMP_ROOT/byhand-unset.env" "the wrapper must not set LC_ALL"
  out=$(printf 'from stdin' | PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/byhand.lock" --class test -- cat)
  [ "$out" = "from stdin" ] || fail "the command must keep stdin, got: $out"
  PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/byhand.lock" --class test -- \
    bash -c 'sleep 5 >/dev/null 2>&1 &' || fail "command failed"
  flock -n "$TMP_ROOT/byhand.lock" true || fail "a process the command leaves running must not hold the slot"
  pass "fm-heavy: the command keeps its environment and stdin, and leftovers do not hold the slot"
}

test_killed_while_running() {
  local home fakebin log lock pid rc name number
  home=$(make_home killed)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/killed-bin")
  log="$home/state/heavy-jobs.jsonl"
  lock="$TMP_ROOT/killed.lock"
  for name in HUP:1 INT:2 TERM:15; do
    number=${name#*:}
    name=${name%:*}
    : > "$log"
    PATH="$fakebin:$PATH" heavy_group "$home" "$lock" --class test --task "run-$name" -- \
      bash -c ': > "$1"; exec sleep 30' _ "$TMP_ROOT/killed-$name.ready"
    pid=$!
    wait_for_file "$TMP_ROOT/killed-$name.ready"
    kill "-$name" -- "-$pid"
    wait "$pid"
    rc=$?
    expect_code "$((128 + number))" "$rc" "wrapper status after SIG$name"
    [ "$(wc -l < "$log")" -eq 1 ] || fail "expected one record after SIG$name, got: $(cat "$log")"
    jq -e --arg task "run-$name" --argjson rc "$((128 + number))" '
      .task == $task and .exit == $rc and .slot == 1 and (.started_at | type) == "number"
      and (.ended_at | type) == "number" and (.run_s | type) == "number"' "$log" >/dev/null \
      || fail "killed-job record wrong after SIG$name: $(cat "$log")"
  done
  pass "fm-heavy: a job killed while running is recorded with exit 128+n"
}

test_killed_while_queued() {
  local home fakebin log lock holder pid rc slots
  home=$(make_home queued)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/queued-bin")
  log="$home/state/heavy-jobs.jsonl"
  lock="$TMP_ROOT/queued.lock"
  hold_lock "$lock" 60
  holder=$!
  wait_for_lock_held "$lock"

  PATH="$fakebin:$PATH" heavy_group "$home" "$lock" --class e2e --task group --project demo -- \
    touch "$TMP_ROOT/queued-group.ran"
  pid=$!
  sleep 1.2
  [ "$(cat "$lock.waiting/$pid" 2>/dev/null)" = group ] || fail "the queued job's waiting marker does not name its task"
  kill -TERM -- "-$pid"
  wait "$pid"
  expect_code 143 "$?" "wrapper status when queued"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "expected one queued record, got: $(cat "$log")"
  jq -e '.task == "group" and .project == "demo" and .class == "e2e" and .cmd == "touch"
    and (.requested_at | type) == "number" and .wait_s >= 1 and .started_at == null
    and .ended_at == null and .run_s == null and .exit == null and .slot == null
    and .peak_memory_bytes == null and .cpu_usec == null' "$log" >/dev/null \
    || fail "queued record wrong: $(cat "$log")"

  for slots in 1 2; do
    printf '%s\n' "$slots" > "$home/config/host-test-slots"
    if [ "$slots" -eq 2 ]; then
      hold_lock "$lock.2" 60
      holder="$holder $!"
      wait_for_lock_held "$lock.2"
    fi
    : > "$log"
    PATH="$fakebin:$PATH" FM_HOME="$home" FM_HEAVY_LOCK="$lock" "$HEAVY" --class test --task "alone-$slots" -- \
      touch "$TMP_ROOT/queued-alone.ran" &
    pid=$!
    sleep 0.5
    kill -TERM "$pid"
    wait "$pid"
    rc=$?
    expect_code 143 "$rc" "wrapper status when only the wrapper is signalled ($slots slots)"
    jq -e --arg task "alone-$slots" '.task == $task and .exit == null and .started_at == null' "$log" >/dev/null \
      || fail "queued record wrong with $slots slots: $(cat "$log")"
  done

  # shellcheck disable=SC2086 # one pid per word
  kill $holder 2>/dev/null
  # shellcheck disable=SC2086 # one pid per word
  wait $holder 2>/dev/null
  flock "$lock" sleep 0.5
  [ ! -e "$TMP_ROOT/queued-group.ran" ] && [ ! -e "$TMP_ROOT/queued-alone.ran" ] \
    || fail "a job killed in the queue must never run"
  pass "fm-heavy: a job killed while queued records its wait and never runs"
}

test_real_scope_counters() {
  local home log
  home=$(make_home scope)
  log="$home/state/heavy-jobs.jsonl"
  if ! systemd-run --user --scope -q true 2>/dev/null; then
    pass "fm-heavy: skipped real scope counters (no user scopes here)"
    return
  fi
  heavy "$home" "$TMP_ROOT/scope.lock" --class test -- bash -c 'head -c 20000000 /dev/zero | tail -c 1 >/dev/null' \
    || fail "wrapped command failed"
  jq -e '(.peak_memory_bytes | type) == "number" and .peak_memory_bytes > 0
    and (.cpu_usec | type) == "number"' "$log" >/dev/null \
    || fail "scope counters missing: $(cat "$log")"
  jq -e '.task == null and .project == null' "$log" >/dev/null || fail "unset task/project must be null"
  pass "fm-heavy: peak memory and CPU come from the job's own scope"
}

# What systemd does when the cap kills a child: SIGTERM to everything in the scope.
test_scope_wide_stop_keeps_counters() {
  local home log
  home=$(make_home stop)
  log="$home/state/heavy-jobs.jsonl"
  if ! systemd-run --user --scope -q true 2>/dev/null; then
    pass "fm-heavy: skipped scope-wide stop (no user scopes here)"
    return
  fi
  printf '%s\n' '#!/usr/bin/env bash' 'kill -TERM "$PPID" "$$"' 'sleep 5' > "$TMP_ROOT/stop.sh"
  chmod +x "$TMP_ROOT/stop.sh"
  heavy "$home" "$TMP_ROOT/stop.lock" --class test -- "$TMP_ROOT/stop.sh"
  expect_code 143 "$?" "the terminated command's status"
  jq -e '.exit == 143 and (.peak_memory_bytes | type) == "number" and .peak_memory_bytes > 0
    and (.cpu_usec | type) == "number"' "$log" >/dev/null \
    || fail "a scope-wide stop must keep the counters: $(cat "$log")"
  pass "fm-heavy: a scope-wide stop still records peak memory and CPU"
}

test_unavailable_values_are_null() {
  local home fakebin log
  home=$(make_home unknown)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/unknown-bin")
  log="$home/state/heavy-jobs.jsonl"
  PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/unknown.lock" --class e2e -- true || fail "command failed"
  jq -e '.peak_memory_bytes == null and .cpu_usec == null' "$log" >/dev/null \
    || fail "an unavailable reading must be null: $(cat "$log")"
  pass "fm-heavy: a reading outside the job's own scope is recorded as null"
}

test_wait_is_measured_and_slots_setting() {
  local home fakebin log holder
  home=$(make_home wait)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/wait-bin")
  log="$home/state/heavy-jobs.jsonl"
  hold_lock "$TMP_ROOT/wait.lock" 3
  holder=$!
  sleep 0.5
  PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/wait.lock" --class test -- true || fail "queued command failed"
  wait "$holder"
  jq -e '.wait_s >= 2 and .slot == 1' "$log" >/dev/null || fail "a held slot must show as wait: $(cat "$log")"

  printf '2\n' > "$home/config/host-test-slots"
  hold_lock "$TMP_ROOT/wait.lock" 3
  holder=$!
  sleep 0.5
  PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/wait.lock" --class test -- true || fail "second-slot command failed"
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  tail -1 "$log" | jq -e '.wait_s <= 1 and .slot == 2' >/dev/null || fail "a free second slot must run at once: $(tail -1 "$log")"
  pass "fm-heavy: queue wait is measured and config/host-test-slots opens more slots"
}

test_refusals_write_no_record() {
  local home log bad
  home=$(make_home refuse)
  log="$home/state/heavy-jobs.jsonl"
  heavy "$home" "$TMP_ROOT/refuse.lock" --class nonsense -- true 2>/dev/null; expect_code 2 "$?" "bad class"
  heavy "$home" "$TMP_ROOT/refuse.lock" --class test 2>/dev/null; expect_code 2 "$?" "no command"
  for bad in 'lots\n' '00\n' '0\n' '01\n' '1\n2\n' '1 2\n' '\n'; do
    # shellcheck disable=SC2059 # the cases are printf formats
    printf "$bad" > "$home/config/host-test-slots"
    timeout 10 env FM_HOME="$home" FM_HEAVY_LOCK="$TMP_ROOT/refuse.lock" "$HEAVY" --class test -- true 2>/dev/null
    expect_code 2 "$?" "malformed host-test-slots $bad"
  done
  rm "$home/config/host-test-slots"
  timeout 10 env FM_HOME="$home" FM_HEAVY_LOCK="$TMP_ROOT/no-such-dir/refuse.lock" "$HEAVY" --class test -- true 2>/dev/null
  expect_code 2 "$?" "unopenable lock"
  [ ! -s "$log" ] || fail "a refused run must not write a record"
  pass "fm-heavy: usage and configuration errors refuse without a record"
}

test_summary() {
  local log out
  log="$TMP_ROOT/summary.jsonl"
  cat > "$log" <<'EOF'
{"task":"a","project":"alpha","class":"test","requested_at":100,"wait_s":300,"run_s":100,"exit":0,"peak_memory_bytes":2147483648}
{"task":"b","project":"alpha","class":"test","requested_at":200,"wait_s":100,"run_s":300,"exit":1,"peak_memory_bytes":null}
{"task":null,"project":null,"class":"build","requested_at":300,"wait_s":0,"run_s":60,"exit":0,"peak_memory_bytes":null}
{"task":"c","project":"beta","class":"e2e","requested_at":400,"started_at":null,"ended_at":null,"wait_s":90,"run_s":null,"exit":null,"slot":null,"peak_memory_bytes":null,"cpu_usec":null}
{"task":"d","project":"gamma","class":"test","requested_at":500,"wait_s":0,"run_s":100,"exit":0,"peak_memory_bytes":1048576}
{"task":"e","project":"gamma","class":"test","requested_at":600,"started_at":null,"ended_at":null,"wait_s":100,"run_s":null,"exit":null,"slot":null,"peak_memory_bytes":null,"cpu_usec":null}
EOF
  out=$("$SUMMARY" --log "$log") || fail "summary failed"
  printf '%s\n' "$out" | awk '$1 == "alpha" && $2 == "test" && $3 == 2 && $4 == 1 && $5 == 200 && $6 == 300 && $7 == 200 && $8 == 300 && $9 == 50 && $10 == 2048 && $11 == 1 { ok = 1 } END { exit !ok }' \
    || fail "alpha/test row wrong: $out"
  printf '%s\n' "$out" | awk '$1 == "unknown" && $2 == "build" && $10 == "unknown" { ok = 1 } END { exit !ok }' \
    || fail "unknown/build row wrong: $out"
  printf '%s\n' "$out" | awk '$1 == "beta" && $2 == "e2e" && $3 == 1 && $4 == 0 && $5 == 90 && $6 == 90 && $7 == "unknown" && $8 == "unknown" && $9 == 100 && $10 == "unknown" && $11 == 1 { ok = 1 } END { exit !ok }' \
    || fail "a job killed in the queue must count its wait and nothing else: $out"
  printf '%s\n' "$out" | awk '$1 == "gamma" && $2 == "test" && $3 == 2 && $4 == 0 && $5 == 50 && $7 == 100 && $8 == 100 && $9 == 50 { ok = 1 } END { exit !ok }' \
    || fail "null run times must stay out of the averages: $out"
  out=$("$SUMMARY" --log "$log" --since 250) || fail "summary --since failed"
  assert_not_contains "$out" alpha "--since must drop earlier jobs"
  [ "$("$SUMMARY" --log "$TMP_ROOT/none.jsonl")" = "no heavy-command records in $TMP_ROOT/none.jsonl" ] \
    || fail "an absent log must say so"
  "$SUMMARY" --since soon >/dev/null 2>&1; expect_code 2 "$?" "bad --since"
  pass "fm-heavy-summary: wait versus run time and peak memory per project and class"
}

test_brief_rule() {
  local home brief kind
  home=$(make_home brief)
  for kind in ship scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "heavy-off-$kind" some-proj --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "heavy-off-$kind" some-proj --mode no-mistakes >/dev/null 2>&1
    fi
    assert_no_grep "fm-heavy.sh" "$home/data/heavy-off-$kind/brief.md" "$kind: the rule appeared without config/heavy-commands"
  done
  : > "$home/config/heavy-commands"
  for kind in ship scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "heavy-on-$kind" some-proj --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "heavy-on-$kind" some-proj --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/heavy-on-$kind/brief.md"
    assert_grep "bin/fm-heavy.sh' --class test|build|e2e|image --task heavy-on-$kind --project 'some-proj'" "$brief" "$kind: wrapper command missing"
    assert_grep "never takes the slot again inside your hold" "$brief" "$kind: nested-hold rule missing"
    assert_grep "drive without it while the pipeline is in intent, rebase or review" "$brief" "$kind: drive-call slot rule missing"
  done
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" heavy-path "$home/projects/some-proj" --mode no-mistakes >/dev/null 2>&1
  assert_grep "--project 'some-proj' --" "$home/data/heavy-path/brief.md" "path input must render the project name"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" heavy-on-review some-proj --review >/dev/null 2>&1
  assert_no_grep "fm-heavy.sh" "$home/data/heavy-on-review/brief.md" "a read-only review must not get the rule"
  pass "fm-brief: config/heavy-commands points ship and scout workers at the wrapper"
}

# A PATH holding every tool here except systemd-run, and uname reporting <os>.
make_unscoped_path() {  # <dir> <os>
  local fakebin d f
  fakebin=$(fm_fakebin "$1")
  IFS=: read -ra dirs <<< "$PATH"
  for d in "${dirs[@]}"; do
    for f in "$d"/*; do
      [ -x "$f" ] && [ ! -e "$fakebin/${f##*/}" ] && [ "${f##*/}" != systemd-run ] && ln -s "$f" "$fakebin/${f##*/}"
    done
  done
  rm -f "$fakebin/uname"
  printf '#!/bin/sh\necho %s\n' "$2" > "$fakebin/uname"
  chmod +x "$fakebin/uname"
  printf '%s\n' "$fakebin"
}

test_macos_runs_without_systemd() {
  local home lock fakebin log
  home=$(make_home darwin)
  lock=$TMP_ROOT/darwin.lock
  log=$home/state/heavy-jobs.jsonl
  fakebin=$(make_unscoped_path "$TMP_ROOT/darwin" Darwin)
  PATH=$fakebin heavy "$home" "$lock" --class test --task mac --project demo -- sh -c 'echo out; exit 3' > "$TMP_ROOT/darwin.out"
  expect_code 3 "$?" "the job's exit status on macOS"
  [ "$(cat "$TMP_ROOT/darwin.out")" = out ] || fail "macOS job output: $(cat "$TMP_ROOT/darwin.out")"
  jq -e '.exit == 3 and .slot == 1 and .peak_memory_bytes == null and .cpu_usec == null' "$log" >/dev/null \
    || fail "macOS record: $(cat "$log")"
  [ -z "$(ls -A "$lock.waiting" 2>/dev/null)" ] || fail "no waiter marker remains"
  fakebin=$(make_unscoped_path "$TMP_ROOT/linux-nosystemd" Linux)
  PATH=$fakebin heavy "$home" "$lock" --class test --task mac --project demo -- true 2>/dev/null
  expect_code 69 "$?" "Linux without systemd-run"
  [ "$(wc -l < "$log")" -eq 1 ] || fail "the refusal writes no record"
  pass "fm-heavy: macOS runs jobs on the shared slot without systemd-run; Linux still requires it"
}

test_brief_rule_is_machine_wide() {
  local root mate
  root=$(make_home brief-root)
  mate=$(make_home brief-mate)
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  : > "$mate/config/heavy-commands"
  FM_HOME="$mate" "$ROOT/bin/fm-brief.sh" heavy-mate-off some-proj --mode no-mistakes >/dev/null 2>&1
  assert_no_grep "fm-heavy.sh" "$mate/data/heavy-mate-off/brief.md" "a secondmate's own flag must have no effect"
  rm "$mate/config/heavy-commands"
  : > "$root/config/heavy-commands"
  FM_HOME="$mate" "$ROOT/bin/fm-brief.sh" heavy-mate-on some-proj --mode no-mistakes >/dev/null 2>&1
  assert_grep "bin/fm-heavy.sh' --class test|build|e2e|image --task heavy-mate-on" "$mate/data/heavy-mate-on/brief.md" \
    "the root home's flag must reach a local secondmate's workers"
  pass "fm-brief: config/heavy-commands is read from the root home"
}

test_execution_identity() {
  local home fakebin repo log out i first
  home=$(make_home identity)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/identity-bin")
  repo=$TMP_ROOT/identity-repo
  mkdir -p "$repo"
  git -C "$repo" init -q
  printf 'one\n' > "$repo/input"
  # Pin the racy-git case: the later same-size edit keeps the stat data the index
  # recorded, so only the index's own timestamp makes git re-read the content.
  git -C "$repo" config core.trustctime false
  touch -t 200001010000 "$repo/input"
  git -C "$repo" add input
  git -C "$repo" -c user.name="Firstmate Tests" -c user.email=tests@example.invalid commit -qm initial
  touch -t 200001010000 "$repo/.git/index"
  log=$home/state/heavy-jobs.jsonl
  for i in 1 2; do
    ( cd "$repo" && PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/identity.lock" --class build --project p --phase focused -- bash -c 'exit 7' )
    expect_code 7 "$?" "failing execution $i"
  done
  ( cd "$repo" && PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/identity.lock" --class build --project p --reattach -- bash -c 'exit 7' )
  expect_code 7 "$?" "reattachment status"
  # Argument boundaries and empty arguments must participate in the hash.
  ( cd "$repo" && PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/identity.lock" --class build --project p -- true 'a b' '' )
  ( cd "$repo" && PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/identity.lock" --class build --project p -- true a b )
  printf 'two\n' > "$repo/input"
  touch -t 200001010000 "$repo/input"
  ( cd "$repo" && PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/identity.lock" --class build --project p -- bash -c 'exit 7' )
  expect_code 7 "$?" "dirty execution status"
  printf 'new\n' > "$repo/untracked"
  ( cd "$repo" && PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/identity.lock" --class build --project p -- bash -c 'exit 7' )
  expect_code 7 "$?" "untracked execution status"
  jq -se '
    .[0].command_sha256 == .[1].command_sha256 and .[0].source_sha256 == .[1].source_sha256
    and .[0].source_tree == .[1].source_tree and .[0].source_dirty == false
    and .[0].source_head != null and .[0].phase == "focused"
    and .[0].command_exit == 7 and .[0].command_ended_at >= .[0].command_started_at
    and .[0].entry_kind == "execution" and .[2].entry_kind == "reattachment"
    and .[3].command_sha256 != .[4].command_sha256
    and .[0].source_sha256 != .[5].source_sha256 and .[5].source_dirty == true
    and .[5].source_sha256 != .[6].source_sha256
    and .[0].execution_id != .[1].execution_id' "$log" >/dev/null || fail "identity fields: $(cat "$log")"
  [ -z "$(git -C "$repo" diff --cached --name-only)" ] || fail "telemetry changed real index"
  git -C "$repo" add -A
  git -C "$repo" -c user.name="Firstmate Tests" -c user.email=tests@example.invalid commit -qm changed
  ( cd "$repo" && PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/identity.lock" --class build --project p -- bash -c 'exit 7' )
  expect_code 7 "$?" "committed execution status"
  jq -se '.[7].source_dirty == false and .[7].source_head != .[0].source_head
    and .[7].source_sha256 == .[6].source_sha256 and .[7].source_tree == .[6].source_tree' "$log" >/dev/null \
    || fail "committed and dirty views of identical content must share source identity"
  printf '#!/bin/sh\nexit 0\n' > "$fakebin/no-mistakes"
  chmod +x "$fakebin/no-mistakes"
  ( cd "$repo" && PATH="$fakebin:$PATH" heavy "$home" "$TMP_ROOT/identity.lock" --class test --project p -- no-mistakes axi run )
  jq -se '.[8].entry_kind == "pipeline-drive"' "$log" >/dev/null || fail "pipeline drive counted as execution"

  # Duplicate observations and old records must not inflate execution counts.
  first=$(head -1 "$log")
  printf '%s\n' "$first" >> "$log"
  printf '{"requested_at":0}\n' >> "$log"
  out=$("$SUMMARY" --executions --log "$log") || fail "execution summary"
  printf '%s\n' "$out" | awk 'NR > 1 {n += $4} END {exit n != 7}' || fail "execution count: $out"
  out=$("$SUMMARY" --executions --since 0 --until 1 --log "$log")
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] || fail "period must exclude all executions: $out"
  "$SUMMARY" --until later --log "$log" >/dev/null 2>&1
  expect_code 2 "$?" "bad --until"
  pass "fm-heavy: full argv and tree identity, reattachment exclusion, failure timing and bounded execution counts"
}

# Queues a job that appends <name> to <order file>, and returns once it waits.
# JOB is its wrapper's process group.
queue_job() {  # <home> <lock> <order file> <name> [flags...]
  local home=$1 lock=$2 order=$3 name=$4 tries=0
  shift 4
  heavy_group "$home" "$lock" --class test --task "$name" "$@" -- bash -c 'echo "$1" >> "$2"' _ "$name" "$order" >/dev/null 2>&1
  JOB=$!
  until grep -qx "$name" "$lock.waiting/$JOB" 2>/dev/null; do
    tries=$((tries + 1))
    [ "$tries" -le 100 ] || fail "$name never queued"
    sleep 0.1
  done
}

expect_order() {  # <order file> <names> <message>
  [ "$(paste -sd' ' "$1" 2>/dev/null)" = "$2" ] || fail "$3: expected $2, got $(paste -sd' ' "$1")"
}

test_queue_is_first_come_first_served() {
  local home other fakebin lock order name pids='' first second
  home=$(make_home fair)
  other=$(make_home fair-other)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/fair-bin")
  lock=$TMP_ROOT/fair.lock
  order=$TMP_ROOT/fair.order
  printf '2\n' | tee "$home/config/host-test-slots" > "$other/config/host-test-slots"
  hold_lock "$lock" 120; first=$!
  hold_lock "$lock.2" 120; second=$!
  wait_for_lock_held "$lock"; wait_for_lock_held "$lock.2"
  # Jobs of two homes share one queue; only the second slot frees, so they run one by one.
  for name in a b c d e f; do
    case $name in b|e) PATH="$fakebin:$PATH" queue_job "$other" "$lock" "$order" "$name" ;;
      *) PATH="$fakebin:$PATH" queue_job "$home" "$lock" "$order" "$name" ;; esac
    pids="$pids $JOB"
    # A waiter that dies without cleaning up leaves its ticket and marker behind.
    [ "$name" != c ] || kill -KILL -- "-$JOB"
  done
  kill "$second"
  for name in $pids; do wait "$name"; done 2>/dev/null
  expect_order "$order" "a b d e f" "arrival order across two homes, past a killed waiter"
  jq -se 'length == 3 and all(.slot == 2)' "$home/state/heavy-jobs.jsonl" >/dev/null \
    || fail "the freed slot must take the queue: $(cat "$home/state/heavy-jobs.jsonl")"
  kill "$first"; wait "$first" "$second" 2>/dev/null
  pass "fm-heavy: a free slot goes to the longest waiting job, across homes and past a killed waiter"
}

test_every_free_slot_is_filled_in_order() {
  local home fakebin lock name pids='' first second tries=0
  home=$(make_home fill)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/fill-bin")
  lock=$TMP_ROOT/fill.lock
  printf '2\n' > "$home/config/host-test-slots"
  hold_lock "$lock" 60; first=$!
  hold_lock "$lock.2" 60; second=$!
  wait_for_lock_held "$lock"; wait_for_lock_held "$lock.2"
  for name in a b c; do
    PATH="$fakebin:$PATH" heavy_group "$home" "$lock" --class test --task "$name" -- \
      bash -c ': > "$1.$2"; until [ -e "$1.go" ]; do sleep 0.1; done' _ "$TMP_ROOT/fill" "$name"
    pids="$pids $!"
    until grep -qx "$name" "$lock.waiting/$!" 2>/dev/null; do
      tries=$((tries + 1)); [ "$tries" -le 300 ] || fail "$name never queued"; sleep 0.1
    done
  done
  kill "$first" "$second"
  wait_for_file "$TMP_ROOT/fill.a"
  wait_for_file "$TMP_ROOT/fill.b"
  sleep 2.5
  [ ! -e "$TMP_ROOT/fill.c" ] || fail "a third job ran on two slots"
  : > "$TMP_ROOT/fill.go"
  for name in $pids; do wait "$name" || fail "a queued job failed"; done
  wait "$first" "$second" 2>/dev/null
  [ -e "$TMP_ROOT/fill.c" ] || fail "the third job must run once a slot frees"
  [ -z "$(ls "$lock.tickets")$(ls "$lock.waiting")" ] || fail "finished jobs leave no ticket or marker"
  pass "fm-heavy: two free slots go to the first two waiting jobs"
}

# After a reboot the lock directory may still hold tickets, and their pids may
# belong to other processes: only the kernel lock says whether a waiter lives.
test_stale_tickets_do_not_block() {
  local home fakebin lock
  home=$(make_home stale)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/stale-bin")
  lock=$TMP_ROOT/stale.lock
  mkdir "$lock.tickets" "$lock.waiting"
  printf 'old\n' > "$lock.waiting/$$"
  printf '10 - %s\n' "$TMP_ROOT/gone" > "$lock.tickets/0.0000000001"
  : > "$lock.tickets/1.0000000009"
  PATH="$fakebin:$PATH" timeout 20 env FM_HOME="$home" FM_HEAVY_LOCK="$lock" "$HEAVY" --class test -- true \
    || fail "a stale ticket with a live process at its pid blocked the queue"
  [ -z "$(ls "$lock.tickets")" ] || fail "stale tickets must be removed: $(ls "$lock.tickets")"
  pass "fm-heavy: tickets left by a reboot block nobody, even when their pid is in use again"
}

test_priority_jobs_go_first() {
  local home fakebin lock order name pids='' holder
  home=$(make_home priority)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/priority-bin")
  lock=$TMP_ROOT/priority.lock
  order=$TMP_ROOT/priority.order
  hold_lock "$lock" 120; holder=$!
  wait_for_lock_held "$lock"
  for name in a b P1 P2; do
    case $name in P*) PATH="$fakebin:$PATH" queue_job "$home" "$lock" "$order" "$name" --priority ;;
      *) PATH="$fakebin:$PATH" queue_job "$home" "$lock" "$order" "$name" ;; esac
    pids="$pids $JOB"
  done
  kill "$holder"
  for name in $pids; do wait "$name" || fail "a queued job failed"; done
  wait "$holder" 2>/dev/null
  expect_order "$order" "P1 P2 a b" "priority jobs first, each group in arrival order"
  pass "fm-heavy: --priority jobs go ahead of ordinary ones, first come first served among themselves"
}

test_short_lane() {
  local home fakebin lock log full short bad
  home=$(make_home short)
  fakebin=$(make_unscoped_systemd_run "$TMP_ROOT/short-bin")
  lock=$TMP_ROOT/short.lock
  log=$home/state/heavy-jobs.jsonl
  for bad in '' 2 '2 0' '0 5' '2 5 1' '2 x'; do
    [ -z "$bad" ] || printf '%s\n' "$bad" > "$home/config/heavy-short-lane"
    PATH="$fakebin:$PATH" heavy "$home" "$lock" --class test --short -- true 2>"$TMP_ROOT/short.err"
    expect_code 2 "$?" "short lane config '$bad'"
    assert_grep "config/heavy-short-lane" "$TMP_ROOT/short.err" "the refusal names the file"
  done
  printf '1 3\n' > "$home/config/heavy-short-lane"
  PATH="$fakebin:$PATH" heavy "$home" "$lock" --class test --short --remote -- true 2>/dev/null
  expect_code 2 "$?" "--short with --remote"
  [ ! -s "$log" ] || fail "a refused short job must not write a record"
  # A short job never uses the host, so a bad remote config only warns.
  printf 'host fake-mac\nproject demo\noffload\nsurprise 1\n' > "$home/config/heavy-remote"
  PATH="$fakebin:$PATH" heavy "$home" "$lock" --class test --project demo --short -- true 2>"$TMP_ROOT/short.err" \
    || fail "a malformed remote config refused a short job: $(cat "$TMP_ROOT/short.err")"
  rm "$home/config/heavy-remote"
  : > "$log"

  hold_lock "$lock" 60; full=$!
  wait_for_lock_held "$lock"
  PATH="$fakebin:$PATH" heavy "$home" "$lock" --class test --task quick --short -- bash -c 'exit 7'
  expect_code 7 "$?" "a short job runs while every full slot is held and keeps its exit status"
  # The limit counts run time only, so the second job survives waiting for the first.
  PATH="$fakebin:$PATH" heavy "$home" "$lock" --class test --task long --short -- \
    bash -c ': > "$1"; trap "exit 0" TERM; sleep 60 & wait' _ "$TMP_ROOT/short.started" 2>"$TMP_ROOT/short.err" &
  short=$!
  wait_for_file "$TMP_ROOT/short.started"
  PATH="$fakebin:$PATH" heavy "$home" "$lock" --class test --task next --short -- true || fail "the next short job"
  wait "$short"
  expect_code 124 "$?" "a short job past its limit, even one that exits 0 when stopped"
  assert_grep "ended the job at the short lane's 3 second limit" "$TMP_ROOT/short.err" "the limit is explained"
  jq -se '(map({(.task): .}) | add) as $r | length == 3 and $r.long.exit == 124 and $r.long.run_s < 30
    and $r.next.exit == 0 and $r.next.wait_s >= 1 and all(.slot == 1)' "$log" >/dev/null \
    || fail "short lane records: $(cat "$log")"
  kill "$full"; wait "$full" 2>/dev/null

  if systemd-run --user --scope -q true 2>/dev/null; then
    heavy "$home" "$lock" --class test --task real --short -- \
      bash -c 'setsid sleep 61 & echo $! > "$1"; sleep 60' _ "$TMP_ROOT/short.child" 2>"$TMP_ROOT/short.err"
    expect_code 124 "$?" "the limit in a real scope"
    ! kill -0 "$(cat "$TMP_ROOT/short.child")" 2>/dev/null || fail "the limit must end every process of the job"
    tail -1 "$log" | jq -e '.exit == 124 and (.peak_memory_bytes | type) == "number"' >/dev/null \
      || fail "a limited job keeps its counters: $(tail -1 "$log")"
  fi
  pass "fm-heavy: --short has its own slots and ends a job at the configured limit"
}

test_queue_is_first_come_first_served
test_every_free_slot_is_filled_in_order
test_stale_tickets_do_not_block
test_priority_jobs_go_first
test_short_lane
test_execution_identity
test_record_and_exit_status
test_command_runs_as_by_hand
test_killed_while_running
test_killed_while_queued
test_real_scope_counters
test_scope_wide_stop_keeps_counters
test_unavailable_values_are_null
test_wait_is_measured_and_slots_setting
test_refusals_write_no_record
test_summary
test_brief_rule
test_brief_rule_is_machine_wide
test_macos_runs_without_systemd

echo '# all fm-heavy tests passed'
