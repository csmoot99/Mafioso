#!/usr/bin/env bash
# fm-heavy.sh - run one heavy command on this machine's shared test slot and
# record where its time went.
#
# usage: fm-heavy.sh --class test|build|e2e|image [--task <id>] [--project <name-or-path>] [--priority] [--short | --remote | --remote-only] [--output-dir <relative-dir> --output-to <absolute-dir>] [--phase <label>] [--reattach] -- <command> [args...]
#
# The command runs exactly as workers ran it by hand before this wrapper:
#   flock -o /tmp/fm-heavy.lock systemd-run --user --scope -q -p MemoryMax=6G -p MemorySwapMax=0 <command>
# The wrapper's exit status is the command's. 137 means the memory cap killed
# the command itself; when the cap kills one of its child processes, systemd
# stops the whole scope, so the status is usually 143 instead. One heavy command
# at a time per slot, under the 6 GB cap with no swap, is the standing rule for
# this PC; the wrapper never raises either.
#
# Slots: config/host-test-slots in the root Firstmate home holds one positive
# integer, the number of heavy commands this machine admits at once. Absent
# means 1, the single lock above. A larger number adds slot locks
# /tmp/fm-heavy.lock.2, /tmp/fm-heavy.lock.3, ... A malformed file refuses the run instead of
# guessing. This is the host limit only: coding agents per project are
# config/project-capacity, and workers inside one test run are each project's
# own runner flag (docs/configuration.md "Heavy commands and concurrency").
#
# Queue: every job takes a numbered ticket, <lock>.tickets/<0|1>.<number>, on
# arrival, and a free slot goes to the oldest live one; waiting jobs look every two
# seconds. --priority, only for jobs firstmate names (a worker never chooses it), takes a 0 ticket: ahead of every
# ordinary (1) ticket, first come first served among themselves. No running job is
# stopped for one. A ticket is live only while its wrapper holds the kernel lock on
# it, so a waiter that was killed, crashed or lost to a reboot never blocks anyone,
# whatever process has its pid now; the next arrival removes such files. The queue
# belongs to the lock path, so every home on the machine shares it. A ticket holds
# "<may run here><may run on the host> <host or -> <sample file>": the host's slots
# are given out in the same order among the jobs that may use them, and a job keeps
# its place while it checks the host but holds nobody up once the host has accepted
# it (wait_until in its sample). Direct users of the slot locks are outside the queue.
#
# Short lane: --short runs the job on its own slots, <lock>.short, <lock>.short.2, ...,
# with their own queue and waiting markers, so it never waits for a full slot or takes
# one. config/heavy-short-lane in the root home holds two positive integers, the
# number of short slots and the limit in seconds; --short refuses to run when the file is
# absent or malformed. A job still running at the limit is ended with its whole scope
# (SIGTERM, then SIGKILL after 10 seconds), says so on stderr and exits 124. Waiting
# does not count toward the limit. Short jobs always stay on this machine, and need
# systemd-run to enforce the limit, so macOS has no short lane.
#
# Record: each job appends one JSON line to state/heavy-jobs.jsonl in the root
# Firstmate home (shared by every local home, like the lock). Fields: task,
# project, class, cmd (the command's first word), requested_at, started_at,
# ended_at (epoch seconds), wait_s (requested to started, the time spent waiting
# for the slot), run_s, exit, slot, and peak_memory_bytes and cpu_usec read from
# the job's own systemd scope (cgroup memory.peak and cpu.stat usage_usec). Any
# value that is not available is null, never an estimate; --task and --project
# are null when not given.
# Additive identity fields: command_sha256 hashes the full NUL-terminated argv
# (SHA-256, including argument boundaries); source_head is HEAD, source_tree is
# the Git tree of tracked and non-ignored untracked working-copy contents, and
# source_dirty includes staged, unstaged and non-ignored untracked changes. A private index
# captures the tree without changing the real index; Git objects may be written.
# Ignored untracked files, submodule working contents and external inputs are not covered.
# source_sha256 hashes source_tree plus a newline; unavailable identities are null.
# Identity is sampled at launch; concurrent edits during a job are not tracked.
# phase is the optional caller label. entry_kind is execution, pipeline-drive
# (no-mistakes), reattachment (--reattach), not-started, or unknown (remote
# execution could not be verified). A reattachment still
# runs its supplied driver command; it declares that no new suite is launched.
# execution_id identifies a local invocation or remote job, including reconnects.
# command_started_at, command_ended_at and command_exit describe actual execution:
# local command boundaries, or verified remote command result times/status. Unknown remote
# results leave these null and command_timing says unavailable; legacy start/end
# keep their existing remote preparation/observation meaning.
#
# Killed jobs: TERM, INT or HUP still leaves a record; SIGKILL cannot. A running
# job is recorded once its scope ends, with exit 128+n. The command stops only if
# the signal reaches it too, as a process-group signal does; one sent to the
# wrapper alone takes effect when the command ends. A job signalled while queued
# never runs: wait_s is its wait so far, and started_at, ended_at, run_s, exit
# and slot are null.
#
# Remote destination (opt-in): config/heavy-remote approves test and e2e commands
# on one SSH host, plus explicitly requested native builds. Container builds and
# image jobs stay local. Lines (comments start #):
#   host <ssh alias>                    required, one host
#   command <project> [opt...] -- <words...>
#                                       approval for one command of one project
#   project <project>|* [opt...]        approval for every test and e2e command of
#                                       one project, or of every project (repeatable),
#                                       except no-mistakes drive calls
#   image <ref>                         optional Linux container image the host runs
#                                       each job in (see bin/fm-heavy-remote-runner.py)
#   service <name> <image> <port> <memory> [KEY=VALUE...]
#                                       a throwaway service container (lowercase name,
#                                       memory like 512m or 1g, container env) that an
#                                       approval can start beside each of its jobs
# Command-only options: native runs on the macOS host through the supervised
# execute step, skips Node dependency preparation and ignores the global image.
# It cannot be combined with image= or service=; the command manages only its own
# simulators. Native-approved test/e2e/build commands need an explicit --remote;
# without it the invocation is refused before execution, including with offload.
# Isolated VM options, for an approval whose jobs need Docker or namespaces: vm=<profile>
# runs its containers in that separate colima VM on the host (lowercase name, never
# the default profile; needs an image), allow=docker gives each job its own Docker
# daemon, allow=namespaces lets it create namespaces, and load=<ref> (repeatable,
# needs allow=docker) copies an image of that VM into the job's daemon. allow= is
# invalid without vm=. A VM that fails the runner's isolation check is never
# replaced by the default one: the job joins the local queue with
# fallback=isolation-refused and the reason on stderr.
# Approval options: image=<ref> (overrides the image line), service=<name>
# (repeatable) and env=KEY=VALUE (repeatable, job environment). The most specific
# matching approval supplies them: a command line, then project <name>, then
# project *. An approval with services needs an image and distinct service ports;
# its jobs reach every service on localhost:<port>.
#   host-slots <n>                      optional host job count (1-64), default 1
#   timeout <seconds>                   optional positive integer, default 900
#   offload                             optional presence line
# Command words must match argv exactly (whitespace separates words; no shell
# quoting or expansion). A malformed or unreadable config, including duplicate
# approvals, refuses a job that would offload (--remote, or an approved command
# with offload); every other job warns once and runs locally.
# --project accepts a name or a path resolving to a clone under the root home's
# projects/ (including symlinks), or to the current repository root. Such paths
# use the clone directory name or repository basename for approvals, records and
# remote jobs; other paths stay unmatched by named approvals. Plain names and
# project * are unchanged. A job with an empty --project is never approved.
# --remote requires an approval and requests remote first. With offload, an
# approved command automatically tries the host when all local slots are busy;
# otherwise it runs locally. Without offload or --remote the local behavior is
# unchanged for container approvals. The host's own heavy jobs count toward host-slots and
# go first: a job is sent only while capacity is free and none of the host's jobs
# waits for it, and no running job of either kind is stopped for another. Each job
# waiting for a local slot leaves a <lock>.waiting/<pid> marker for that check,
# holding the job's --task (an empty line without one). Tickets, not markers, decide
# admission order; bin/fm-bearings-snapshot.sh owns the markers' checks projection.
# An approved container job the host cannot take yet because it is busy,
# unreachable or still running an unknown job waits for a local slot while it
# keeps checking: the remote slot every two seconds, the host itself every
# FM_HEAVY_REMOTE_RECHECK seconds, and it moves to whichever frees first. Any other
# reason, such as running outside the repository root or a failed snapshot, joins
# the normal local queue. The last reason is recorded in fallback when the job runs locally. For container jobs, missing runtimes,
# incompatible versions and dependency-install errors before the project command
# starts return to the local queue with fallback=prepare-failed, preparation_step
# and preparation_log (the retained host log). Project command failures stay failed.
# A signal before starting prevents
# execution anywhere. bin/fm-heavy-remote.sh owns transfer, results and
# open-record reconciliation, including concurrent-client ownership.
# Job copies live in state/heavy-remote/<job> in the root home, and open records
# in state/heavy-remote/unknown-<host>.
# --output-dir returns regular files under that relative job work directory to
# --output-to, a new absolute directory strictly inside $FM_HOME/data/<task>/.
# Both flags require a native command approval, --remote and --task; symlinks, traversal, existing targets,
# more than 4096 files or a tar archive over 512 MiB are refused. The verified
# result records the directory, count, bytes and archive checksum. Output is
# returned after the command exits, pass or fail; output errors reject a passing
# command and only warn on a failed one, which keeps its own exit status.
# Timed-out (even mid-run), cancelled and never-started commands return no output.
# --remote-only is --remote for a job that must never run here, container jobs
# included: it waits for the host, with no admission limit, while the host is busy,
# unreachable or running an unknown job. Any other reason the host cannot take it is
# rejected (65) with the reason in fallback, instead of joining the local queue.
# Native jobs never fall back to local execution either. Busy client
# lanes, a busy host, earlier running jobs and temporary host unreachability retry
# in the same queue loop, remotely only. Without --remote-only their admission waits at most the configured
# timeout (default 900 seconds), then returns queue-timeout (76) without execution;
# the host command has its own timeout using that same setting. Other preparation
# refusals and failed evidence checks reject the attempt (65).
#
# A remote job's record has the same fields plus: host (the alias, "local" for a
# local run), prepare_s (bundle, transfer and checkout until the job started) and
# collect_s (fetching and checking the result; both null for a local run),
# outcome (pass, failed, timeout, queue-timeout, rejected, lost, unknown or cancelled; null for
# a local run), job (the remote job id), candidate (the commit run),
# snapshot (true when this remote attempt created an uncommitted-work snapshot,
# otherwise false; reset to false on local fallback),
# fallback (why an approved remote job ran locally), preparation_step (the failed
# preparation stage) and preparation_log (its retained, verified host log path).
# The preparation fields are null unless collected for a preparation fallback.
# wait_s is the time before
# preparation began; started_at is when the job started on the host and ended_at
# when its completion was seen, both read on this machine's clock; peak_memory_bytes
# is null because no whole-job peak is read remotely, cpu_usec comes from the
# host. Queue wait, preparation, run and collection add up to the job's elapsed
# time, so local and remote runs compare end to end.
#
# Test output: a class test or e2e job, other than a no-mistakes drive call, also
# keeps its combined stdout and stderr in state/heavy-logs/<job>.log in the root
# home, where <job> is the fm-heavy-<pid>-<epoch> unit name. A log holds the last
# 2 MiB, with a marker line when earlier output was dropped; the newest 200 logs
# are kept. Each stream still reaches its own destination, through a pipe rather
# than the caller's descriptor, so a command that checks for a terminal sees none.
# After a non-zero exit the job's failing tests go to the ledger that
# bin/fm-test-failure.sh owns. The ledger step never changes the exit status; a
# process that outlives the command with the output open leaves the log unwritten
# until it exits, and that job's ledger line is "(unparsed)".
#
# bin/fm-heavy-summary.sh summarizes the log. Needs flock and jq, and systemd-run
# everywhere except macOS, where the job runs on the same slot lock without a
# memory scope, so peak_memory_bytes and cpu_usec are null; otherwise the wrapper
# exits 69 without running anything.
#
# Environment: FM_HOME selects the home (the root home is used for the log and
# config); FM_HEAVY_LOCK overrides the slot lock path for tests;
# FM_HEAVY_REMOTE_RECHECK is the seconds between host checks for a queued job (30).
#
# Exit status: the command's, 128+n when the wrapper was signalled, 2 on a usage
# or configuration error, 69 when a required tool is missing, or 124 when a --short
# job reached its time limit. A remote
# job that did not pass exits with its outcome's status from bin/fm-heavy-remote.sh.
set -u

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
REMOTE="$(dirname "$SELF")/fm-heavy-remote.sh"
LEDGER="$(dirname "$SELF")/fm-test-failure.sh"
MEMORY_MAX=6G
LOG_MAX_BYTES=2097152
LOGS_KEPT=200

# Scope stage: runs inside the systemd scope, so /proc/self/cgroup names the
# scope. Counters are trusted only when that cgroup is the scope created for this
# job; the file is read after the command ends and before the scope is removed.
# A stop signal for the whole scope must not end this stage before that read, and
# the command does not inherit these handlers.
if [ "${1:-}" = --stage-scoped ]; then
  unit=$2 sample=$3
  shift 3
  stopped=
  trap : HUP INT
  trap 'stopped=1' TERM
  command_started=$(date +%s)
  "$@"
  rc=$?
  command_ended=$(date +%s)
  cg=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null)
  peak=; cpu=
  case "$cg" in
    */"$unit".scope)
      peak=$(cat "/sys/fs/cgroup$cg/memory.peak" 2>/dev/null)
      cpu=$(awk '$1 == "usage_usec" { print $2 }' "/sys/fs/cgroup$cg/cpu.stat" 2>/dev/null)
      ;;
  esac
  printf 'peak=%s\ncpu=%s\ncommand_started_at=%s\ncommand_ended_at=%s\ncommand_exit=%s\nstopped=%s\n' \
    "$peak" "$cpu" "$command_started" "$command_ended" "$rc" "$stopped" > "$sample"
  exit "$rc"
fi

usage() { sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

class=; task=; project=; remote=; phase=; reattach=; output_dir=; output_to=; output_requested=
priority=; short=; wait_remote=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --class) class=${2:-}; shift 2 || break ;;
    --task) task=${2:-}; shift 2 || break ;;
    --project) project=${2:-}; shift 2 || break ;;
    --remote) remote=1; shift ;;
    --remote-only) remote=1; wait_remote=1; shift ;;
    --priority) priority=1; shift ;;
    --short) short=1; shift ;;
    --output-dir) output_requested=1; output_dir=${2:-}; shift 2 || break ;;
    --output-to) output_requested=1; output_to=${2:-}; shift 2 || break ;;
    --phase) phase=${2:-}; shift 2 || break ;;
    --reattach) reattach=1; shift ;;
    --) shift; break ;;
    *) break ;;
  esac
done
case "$class" in test|build|e2e|image) ;; *)
  echo "fm-heavy.sh: --class must be test, build, e2e or image" >&2; exit 2 ;;
esac
[ "$#" -gt 0 ] || { echo "fm-heavy.sh: no command after --" >&2; exit 2; }
[ -z "$short" ] || [ -z "$remote" ] || { echo "fm-heavy.sh: --short jobs run on this machine only" >&2; exit 2; }
for tool in flock jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "fm-heavy.sh: $tool is required" >&2; exit 69; }
done
scoped=1
if ! command -v systemd-run >/dev/null 2>&1; then
  [ "$(uname -s)" = Darwin ] || { echo "fm-heavy.sh: systemd-run is required" >&2; exit 69; }
  scoped=
fi
[ -z "$short" ] || [ -n "$scoped" ] || { echo "fm-heavy.sh: --short needs systemd-run" >&2; exit 69; }

# shellcheck source=/dev/null # Isolated in this subshell; linted as its own root.
root=$(. "$(dirname "$SELF")/fm-wake-lib.sh" && fm_firstmate_root_home) || {
  echo "fm-heavy.sh: cannot resolve the root Firstmate home" >&2; exit 2; }
# Resolve only known clone roots or the repository this command runs from.
# An arbitrary directory with an approved basename must not gain approval.
case "$project" in
  */*|.|..)
    project_path=$(CDPATH='' cd -- "$project" 2>/dev/null && pwd -P) || project_path=
    if [ -n "$project_path" ]; then
      for clone in "$root"/projects/*; do
        [ -d "$clone" ] || continue
        clone_path=$(CDPATH='' cd -- "$clone" 2>/dev/null && pwd -P) || continue
        if [ "$project_path" = "$clone_path" ]; then
          project=${clone##*/}
          break
        fi
      done
      case "$project" in
        */*|.|..)
          repo_path=$(git rev-parse --show-toplevel 2>/dev/null) || repo_path=
          repo_path=$(CDPATH='' cd -- "${repo_path:-/dev/null}" 2>/dev/null && pwd -P) || repo_path=
          [ "$project_path" != "$repo_path" ] || project=${repo_path##*/}
          ;;
      esac
    fi
    ;;
esac
slots=1
if [ -e "$root/config/host-test-slots" ]; then
  read -r -d '' -a tokens < "$root/config/host-test-slots"
  slots=${tokens[*]:-}
  case "$slots" in ''|*[!0-9]*|0*|?????*)
    echo "fm-heavy.sh: config/host-test-slots must hold one positive integer" >&2; exit 2 ;; esac
fi
short_limit=
if [ -n "$short" ]; then
  tokens=()
  [ ! -r "$root/config/heavy-short-lane" ] || read -r -d '' -a tokens < "$root/config/heavy-short-lane"
  [[ ${tokens[*]-} =~ ^([1-9][0-9]{0,3})\ ([1-9][0-9]{0,4})$ ]] || {
    echo "fm-heavy.sh: --short needs config/heavy-short-lane holding two positive integers: slots and seconds" >&2; exit 2; }
  slots=${BASH_REMATCH[1]}; short_limit=${BASH_REMATCH[2]}
fi

rhost=; rslots=; rtimeout=; rimage=; offload=; approved=; rconf=$root/config/heavy-remote; rproblem=
remote_opts=()
# Exact command, named project, wildcard project, in that order.
select_approval() {
  [ "$1" -gt "$level" ] || return 0
  level=$1; sel_native=$o_native
  sel_vm=$o_vm; sel_allow=${o_allow[*]-}; sel_load=${o_load[*]-}
  sel_image=$o_image; sel_services=${o_services[*]-}; sel_env=${o_env[*]-}
}
# The declared service line's words after the name, or status 1 when undeclared.
service_spec() {
  local j
  for ((j=0; j<${#svc_names[@]}; j++)); do
    [ "${svc_names[j]}" != "$1" ] || { echo "${svc_specs[j]#* }"; return 0; }
  done
  return 1
}
# Approval options into the o_ variables; returns 1 on an invalid option.
approval_opts() {
  o_image=; o_services=(); o_env=(); o_native=; o_vm=; o_allow=(); o_load=()
  local o
  for o; do
    case $o in
      native) [ -z "$o_native" ] || return 1; o_native=1 ;;
      image=*) [ -z "$o_image" ] && [[ ${o#image=} =~ ^[A-Za-z0-9._/:@-]+$ ]] && o_image=${o#image=} || return 1 ;;
      # colima reads colima and colima-<name> as aliases, so they could name the default VM.
      vm=default|vm=colima*) return 1 ;;
      vm=*) [ -z "$o_vm" ] && [[ ${o#vm=} =~ ^[a-z0-9][a-z0-9-]*$ ]] && o_vm=${o#vm=} || return 1 ;;
      allow=docker|allow=namespaces) o_allow+=("${o#allow=}") ;;
      load=*) [[ ${o#load=} =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]] || return 1; o_load+=("${o#load=}") ;;
      service=*) [[ ${o#service=} =~ ^[a-z0-9][a-z0-9-]*$ ]] || return 1; o_services+=("${o#service=}") ;;
      env=*) [[ ${o#env=} =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*$ ]] || return 1; o_env+=("${o#env=}") ;;
      *) return 1 ;;
    esac
  done
  [ -n "$o_vm" ] || [ "${#o_allow[@]}" -eq 0 ] || return 1
  [ "${#o_load[@]}" -eq 0 ] || [[ " ${o_allow[*]-} " == *" docker "* ]] || return 1
  [ -z "$o_native" ] || { [ -z "$o_image$o_vm" ] && [ "${#o_services[@]}" -eq 0 ]; }
}
if [ -n "$remote" ] && [ ! -e "$rconf" ]; then
  echo "fm-heavy.sh: --remote needs $rconf" >&2; exit 2
elif [ -e "$rconf" ] && [ ! -r "$rconf" ]; then
  rproblem="cannot read $rconf"
elif [ -e "$rconf" ]; then
  bad=; approvals=(); request=("$@"); n=0
  svc_names=(); svc_specs=(); checks=(); level=0; sel_native=; sel_image=; sel_services=; sel_env=; sel_vm=; sel_allow=; sel_load=
  while read -r key rest || [ -n "$key" ]; do
    n=$((n + 1))
    case "$key" in
      ''|'#'*) ;;
      host) [ -z "$rhost" ] && [[ $rest =~ ^[A-Za-z0-9._-]+$ ]] && rhost=$rest || bad=${bad:-$n} ;;
      command)
        words=(); read -r -a words <<< "$rest"
        scope=${words[0]:-}; d=1
        while [ "$d" -lt "${#words[@]}" ] && [ "${words[d]}" != -- ]; do d=$((d + 1)); done
        approval_opts ${words[@]+"${words[@]:1:d-1}"} || bad=${bad:-$n}
        checks+=("$n|$o_image|$o_vm|${o_services[*]-}")
        [[ $scope =~ ^[A-Za-z0-9._-]+$ ]] && [ "${words[d]:-}" = -- ] && [ "${#words[@]}" -gt $((d + 1)) ] || bad=${bad:-$n}
        signature="$scope:"
        match=1
        [ "$scope" = "$project" ] || match=
        [ "$((${#words[@]} - d - 1))" -eq "${#request[@]}" ] || match=
        for ((j=d+1; j<${#words[@]}; j++)); do
          signature+=" ${words[j]}"
          [ "${words[j]}" = "${request[j-d-1]:-}" ] || match=
        done
        for prior in ${approvals[@]+"${approvals[@]}"}; do [ "$prior" != "$signature" ] || bad=${bad:-$n}; done
        approvals+=("$signature")
        [ -z "$match" ] || approved=1
        [ -z "$match" ] || select_approval 3
        ;;
      project)
        words=(); read -r -a words <<< "$rest"
        scope=${words[0]:-}
        approval_opts ${words[@]+"${words[@]:1}"} || bad=${bad:-$n}
        [ -z "$o_native" ] || bad=${bad:-$n}
        checks+=("$n|$o_image|$o_vm|${o_services[*]-}")
        [[ $scope =~ ^([A-Za-z0-9._-]+|\*)$ ]] || bad=${bad:-$n}
        signature=" project $scope"
        for prior in ${approvals[@]+"${approvals[@]}"}; do [ "$prior" != "$signature" ] || bad=${bad:-$n}; done
        approvals+=("$signature")
        if [ -n "$project" ] && { [ "$scope" = '*' ] || [ "$scope" = "$project" ]; } \
          && [ "$(basename -- "${1:-}")" != no-mistakes ]; then
          approved=1
          if [ "$scope" = '*' ]; then select_approval 1; else select_approval 2; fi
        fi
        ;;
      service)
        words=(); read -r -a words <<< "$rest"
        [[ ${words[0]:-} =~ ^[a-z0-9][a-z0-9-]*$ ]] && [[ ${words[1]:-} =~ ^[A-Za-z0-9._/:@-]+$ ]] \
          && [[ ${words[2]:-} =~ ^[1-9][0-9]{0,4}$ ]] && [ "${words[2]}" -le 65535 ] \
          && [[ ${words[3]:-} =~ ^[1-9][0-9]{0,5}[mg]$ ]] || bad=${bad:-$n}
        for ((j=4; j<${#words[@]}; j++)); do
          [[ ${words[j]} =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*$ ]] || bad=${bad:-$n}
        done
        for prior in ${svc_names[@]+"${svc_names[@]}"}; do [ "$prior" != "${words[0]:-}" ] || bad=${bad:-$n}; done
        svc_names+=("${words[0]:-}"); svc_specs+=("${words[*]-}")
        ;;
      image) [ -z "$rimage" ] && [[ $rest =~ ^[A-Za-z0-9._/:@-]+$ ]] && rimage=$rest || bad=${bad:-$n} ;;
      host-slots) [ -z "$rslots" ] && [[ $rest =~ ^[1-9][0-9]?$ ]] && [ "$rest" -le 64 ] && rslots=$rest || bad=${bad:-$n} ;;
      timeout) [ -z "$rtimeout" ] && [[ $rest =~ ^[1-9][0-9]{0,5}$ ]] && rtimeout=$rest || bad=${bad:-$n} ;;
      offload) [ -z "$offload" ] && [ -z "$rest" ] && offload=1 || bad=${bad:-$n} ;;
      *) bad=${bad:-$n} ;;
    esac
  done < "$rconf"
  # Each approval's isolated VM needs an image. Its services must be declared, have an image to run beside and distinct ports.
  for check in ${checks[@]+"${checks[@]}"}; do
    IFS='|' read -r cline cimage cvm cservices <<< "$check"
    [ -z "$cvm" ] || [ -n "$cimage$rimage" ] || bad=${bad:-$cline}
    ports=" "
    for name in $cservices; do
      spec=$(service_spec "$name") || { bad=${bad:-$cline}; continue; }
      [ -n "$cimage$rimage" ] || bad=${bad:-$cline}
      read -r _ port _ <<< "$spec"
      case $ports in *" $port "*) bad=${bad:-$cline} ;; esac
      ports+="$port "
    done
  done
  if [ -z "$bad" ] && [ -n "$sel_image" ]; then rimage=$sel_image; fi
  if [ -z "$bad" ]; then
    if [ -n "$sel_native" ]; then rimage=; remote_opts+=(--native); fi
    for name in $sel_services; do remote_opts+=(--service "$name $(service_spec "$name")"); done
    [ -z "$sel_vm" ] || remote_opts+=(--vm "$sel_vm")
    for name in $sel_allow; do remote_opts+=(--allow "$name"); done
    for name in $sel_load; do remote_opts+=(--load "$name"); done
    for kv in $sel_env; do remote_opts+=(--env "$kv"); done
  fi
  if [ -n "$bad" ]; then rproblem="malformed $rconf: invalid line $bad (see --help)"
  elif [ -z "$rhost" ]; then rproblem="malformed $rconf: no host line (see --help)"
  elif [ "${#approvals[@]}" -eq 0 ]; then rproblem="malformed $rconf: no approval line (see --help)"
  fi
  case "$class" in
    build) [ -n "$sel_native" ] || approved= ;;
    image) approved= ;;
  esac
fi
if [ -n "$output_requested" ]; then
  [ -n "${sel_native:-}" ] || {
    echo "fm-heavy.sh: output return requires a native command approval" >&2; exit 2; }
  if [ -z "$output_dir" ] || [ -z "$output_to" ] || [ -z "$remote" ] || ! [[ $task =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "fm-heavy.sh: output return needs --remote, --task, --output-dir and --output-to" >&2; exit 2
  fi
  output_root=${FM_HOME:-$root}/data/$task
  python3 "$(dirname "$SELF")/fm-heavy-remote-runner.py" validate-output "$output_dir" "$output_to" "$output_root" || exit 2
  remote_opts+=(--output-dir "$output_dir" --output-to "$output_to" --output-root "$output_root")
fi
[ -z "${sel_native:-}" ] || [ -z "$approved" ] || [ -n "$remote" ] || {
  echo "fm-heavy.sh: native-approved command needs --remote" >&2; exit 2; }
[ -z "$short" ] || offload=
if [ -n "$rproblem" ]; then
  if [ -n "$remote" ] || { [ -n "$offload" ] && [ -n "$approved" ]; }; then
    echo "fm-heavy.sh: $rproblem" >&2; exit 2
  fi
  echo "fm-heavy.sh: warning: $rproblem; running locally" >&2
  offload=; approved=
elif [ -e "$rconf" ]; then
  if [ -n "$remote" ] && [ -z "$approved" ]; then
    echo "fm-heavy.sh: --remote command/class is not approved for this project" >&2; exit 2
  fi
  rtimeout=${rtimeout:-900}
  rslots=${rslots:-1}
fi

remote_only=$output_requested$wait_remote
[ -z "$approved" ] || remote_only+=${sel_native:-}

# Keep argv boundaries and empty arguments; use the platform's SHA-256 tool.
sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  else shasum -a 256 | cut -d' ' -f1; fi
}
command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || {
  echo "fm-heavy.sh: sha256sum or shasum is required" >&2; exit 69; }
command_sha=$(printf '%s\0' "$@" | sha256)
source_identity() {
  source_head=$(git rev-parse --verify HEAD 2>/dev/null) || source_head=
  source_dirty=; source_tree=; source_sha=
  if [ -n "$source_head" ]; then
    if source_status=$(GIT_OPTIONAL_LOCKS=0 git status --porcelain --untracked-files=all 2>/dev/null); then
      source_dirty=false
      [ -z "$source_status" ] || source_dirty=true
      if [ "$source_dirty" = false ]; then
        source_tree=$(git rev-parse 'HEAD^{tree}' 2>/dev/null) || source_tree=
      else
        source_tree=$( {
          scratch=$(mktemp -d) || exit 1
          trap 'rm -rf "$scratch"' EXIT
          top=$(git rev-parse --show-toplevel) || exit 1
          index=$(git rev-parse --git-path index) || exit 1
          # -p: git re-reads same-timestamp files only if the index keeps its mtime.
          cp -p "$index" "$scratch/index" || exit 1
          export GIT_INDEX_FILE=$scratch/index
          git -C "$top" add -A && git write-tree
        } 2>/dev/null) || source_tree=
      fi
      [ -z "$source_tree" ] || source_sha=$(printf '%s\n' "$source_tree" | sha256)
    fi
  fi
}
source_head=; source_tree=; source_dirty=; source_sha=

lock=${FM_HEAVY_LOCK:-/tmp/fm-heavy.lock}${short:+.short}
tickets=$lock.tickets; ticket=
here=1; [ -z "$remote_only" ] || here=0
log="$root/state/heavy-jobs.jsonl"
cmd=$(basename -- "$1")
requested=$(date +%s)
unit="fm-heavy-$$-$requested"
sample=$(mktemp)
trap 'rm -f "$sample" "$lock.waiting/$$" ${ticket:+"$ticket"}' EXIT
mkdir -p "$root/state"
preparation_step=; preparation_log=; slot=; started=; signal=; waiter=; host=; fallback=
sget() { sed -n "s/^$1=//p" "$sample" 2>/dev/null | tail -1; }
command_line=$*
logs="$root/state/heavy-logs"
joblog=
case "$class:$cmd" in
  test:no-mistakes) ;;  # a pipeline drive call, not a test run
  test:*|e2e:*) mkdir -p "$logs" && joblog="$logs/$unit.log" ;;
esac

record() {  # <exit status, empty when the command never started>
  local kind timing cstart cend crc execution_id
  local now peak cpu ended='' run_s='' wait_s began
  now=$(date +%s)
  if [ -n "$host" ]; then  # a remote job: the stage times come from its driver
    source_head=$(sget source_head); source_tree=$(sget source_tree); source_dirty=$(sget source_dirty)
    source_sha=
    [ -z "$source_tree" ] || source_sha=$(printf '%s\n' "$source_tree" | sha256)
    started=$(sget started)
    ended=$(sget ended)
    began=$(sget wait_until)
    wait_s=$((${began:-$now} - requested))
    [ -z "$started" ] || [ -z "$ended" ] || run_s=$((ended - started))
  else
    wait_s=$((${started:-$now} - requested))
    if [ -n "$started" ]; then
      ended=$now
      run_s=$((now - started))
    fi
  fi
  kind=not-started; timing=unavailable; cstart=; cend=; crc=; execution_id=
  if [ -n "$host" ]; then
    cstart=$(sget command_started_at); cend=$(sget command_ended_at); crc=$(sget command_exit)
    execution_id=$(sget job)
    kind=unknown
    [ "$(sget command_not_started)" != true ] || kind=not-started
    [ -z "$cstart" ] || timing="remote-result"
  elif [ -n "$started" ]; then
    execution_id=$unit
    if [ -n "$scoped" ]; then
      cstart=$(sget command_started_at); cend=$(sget command_ended_at); crc=$(sget command_exit)
    else
      cstart=$started; cend=$ended; crc=$1
    fi
    [ -z "$cstart" ] || timing="local-command"
  fi
  if [ -n "$cstart" ]; then kind=execution; fi
  [ "$cmd" != no-mistakes ] || kind=pipeline-drive
  [ -z "$reattach" ] || kind=reattachment
  peak=$(sget peak)
  cpu=$(sget cpu)
  jq -nc --arg task "$task" --arg project "$project" --arg class "$class" --arg cmd "$cmd" \
    --arg command_sha "$command_sha" --arg head "$source_head" --arg tree "$source_tree" \
    --arg dirty "$source_dirty" --arg source_sha "$source_sha" --arg phase "$phase" --arg kind "$kind" \
    --arg execution_id "$execution_id" --arg timing "$timing" --arg cstart "$cstart" --arg cend "$cend" --arg crc "$crc" \
    --arg req "$requested" --arg start "$started" --arg end "$ended" --arg wait "$wait_s" \
    --arg run "$run_s" --arg rc "$1" --arg slot "${started:+$slot}" --arg peak "$peak" --arg cpu "$cpu" \
    --arg host "${host:-local}" --arg prep "$(sget prepare_s)" --arg coll "$(sget collect_s)" \
    --arg outcome "$(sget outcome)" --arg job "$(sget job)" --arg cand "$(sget candidate)" \
    --arg snapshot "$(sget snapshot)" --arg preparation_step "$preparation_step" --arg preparation_log "$preparation_log" --arg fallback "$fallback" '
    def num: if test("^[0-9]+$") then tonumber else null end;
    def str: if . == "" then null else . end;
    {task: ($task | str), project: ($project | str), class: $class, cmd: $cmd,
     command_sha256: $command_sha, source_head: ($head | str), source_tree: ($tree | str),
     source_dirty: (if $dirty == "" then null else $dirty == "true" end), source_sha256: ($source_sha | str),
     phase: ($phase | str), entry_kind: $kind, execution_id: ($execution_id | str), command_timing: $timing,
     command_started_at: ($cstart | num), command_ended_at: ($cend | num), command_exit: ($crc | num),
     requested_at: ($req | num), started_at: ($start | num), ended_at: ($end | num),
     wait_s: ($wait | num), run_s: ($run | num), exit: ($rc | num), slot: ($slot | num),
     peak_memory_bytes: ($peak | num), cpu_usec: ($cpu | num),
     host: $host, prepare_s: ($prep | num), collect_s: ($coll | num), outcome: ($outcome | str),
     job: ($job | str), candidate: ($cand | str), snapshot: ($snapshot == "true"),
     preparation_step: ($preparation_step | str), preparation_log: ($preparation_log | str),
     fallback: ($fallback | str)}' >> "$log"
}

# A foreground command would hold a trap back until it returned, so the steps of
# the queue run in the background and this shell waits on them.
interruptible() {
  local rc
  "$@" 19>&- &
  waiter=$!
  wait "$waiter"
  rc=$?
  waiter=
  return "$rc"
}

# Runs a job keeping its output in the job log. The readers are started before the
# scope exists, so they stay out of its memory record and survive it being stopped;
# they ignore stop signals so the command's last output still gets through. The
# wait covers the normal case, where they finish with the command, and gives up on
# a process that keeps the output open.
run_captured() {  # <command> [args...]
  local keeper rc tries=0
  [ -n "$joblog" ] || { "$@" 8>&- 9>&-; return; }
  exec 7> >(
    exec 2>/dev/null 8>&- 9>&-
    trap '' HUP INT TERM
    tail -c "$LOG_MAX_BYTES" > "$joblog" || exec cat > /dev/null
    [ "$(wc -c < "$joblog")" -lt "$LOG_MAX_BYTES" ] || {
      { echo '[fm-heavy: earlier output dropped]'; tail -n +2 "$joblog"; } > "$joblog.cut" && mv -f "$joblog.cut" "$joblog"
    }
  )
  keeper=$!
  exec 5> >(trap '' HUP INT TERM; exec tee /dev/fd/7 8>&- 9>&-)
  exec 6> >(trap '' HUP INT TERM; exec tee /dev/fd/7 >&2 5>&- 8>&- 9>&-)
  "$@" >&5 2>&6 5>&- 6>&- 7>&- 8>&- 9>&-
  rc=$?
  exec 5>&- 6>&- 7>&-
  while kill -0 "$keeper" 2>/dev/null && [ "$tries" -lt 100 ]; do
    sleep 0.02
    tries=$((tries + 1))
  done
  return "$rc"
}

finish() {  # <exit status>
  record "$1"
  if [ -n "$joblog" ]; then
    limit=(); command -v timeout >/dev/null 2>&1 && limit=(timeout 10)
    [ "$1" = 0 ] || ${limit[@]+"${limit[@]}"} "$LEDGER" capture --log "$joblog" --job "$unit" --task "$task" \
      --project "$project" --class "$class" --command "$command_line" </dev/null >/dev/null 2>&1
    # shellcheck disable=SC2012 # Job log names are generated and contain no newlines.
    ls -t "$logs"/*.log 2>/dev/null | tail -n "+$((LOGS_KEPT + 1))" | while IFS= read -r old; do rm -f "$old"; done
  fi
  exit "$1"
}

# While the command runs, bash holds this handler until the scope ends, and the
# main flow below records the job.
on_signal() {  # <signal number>
  signal=$1
  [ -z "$started" ] || return
  trap '' HUP INT TERM
  [ -z "$waiter" ] || kill "$waiter" 2>/dev/null
  record ""
  exit $((128 + signal))
}
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM

# The queue; the header owns the ticket contract. Descriptor 19 holds this job's
# ticket, and no child inherits it, so the ticket dies with this shell.
ticket_live() {  # <ticket>
  { ! flock -n -s 3; } 3<"$1"
} 2>/dev/null

# One in-place write of a fixed width, so a reader never sees half a ticket.
mark_ticket() {  # <may run here: 0|1> <may run on the host: 0|1>
  printf '%s%s %s %s\n' "$1" "$2" "${rhost:--}" "$sample" 1<>"$ticket"
}

join_queue() {
  local t number next=1
  [ -d "$tickets" ] || mkdir "$tickets" 2>/dev/null
  exec 9>>"$tickets/.lock" || { echo "fm-heavy.sh: cannot open $tickets" >&2; exit 2; }
  interruptible flock 9 || { echo "fm-heavy.sh: cannot lock $tickets" >&2; exit 2; }
  for t in "$tickets"/[01].*; do
    [ -e "$t" ] || continue
    if ticket_live "$t"; then
      number=$((10#${t##*.}))
      [ "$number" -lt "$next" ] || next=$((number + 1))
    else
      rm -f "$t"
    fi
  done
  ticket=$tickets/$([ -n "$priority" ] && echo 0 || echo 1).$(printf '%010d' "$next")
  { exec 19>"$ticket" && flock 19 && mark_ticket "$here" 0; } || {
    echo "fm-heavy.sh: cannot take a ticket in $tickets" >&2; exit 2; }
  exec 9>&-
}

leave_queue() {
  rm -f "$ticket"
  exec 19>&-
  ticket=
}

first_in_line() {  # local|remote
  local t roles dest their_sample
  for t in "$tickets"/[01].*; do
    [[ $t < $ticket ]] || return 0
    { read -r roles dest their_sample; } 2>/dev/null <"$t" || continue
    case "$1:$roles:$dest" in
      local:1?:*|remote:?1:"$rhost") ;;
      *) continue ;;
    esac
    ! grep -q '^wait_until=' "$their_sample" 2>/dev/null || continue
    ! ticket_live "$t" || return 1
  done
}

# Try local slots without waiting before automatic offload. Keep the acquired
# descriptor through execution so another caller cannot steal the free slot.
try_local() {
  local i=1 slot_lock
  first_in_line local || return 1
  while [ "$i" -le "$slots" ]; do
    slot_lock=$lock; [ "$i" -gt 1 ] && slot_lock=$lock.$i
    exec 9>>"$slot_lock" || { echo "fm-heavy.sh: cannot open $slot_lock" >&2; exit 2; }
    if interruptible flock -n 9; then slot=$i; return 0; fi
    exec 9>&-
    i=$((i + 1))
  done
  return 1
}

# Each client lane keeps its legacy lock through collection; the host runner
# enforces the global count across clients and native host jobs.
remote_recheck=0
queue_deadline=$((SECONDS + ${rtimeout:-900}))
try_remote() {
  local lane lane_lock
  first_in_line remote || { fallback=${fallback:-destination-busy}; return; }
  lane=1
  while [ "$lane" -le "$rslots" ]; do
    lane_lock=$lock.remote.$rhost
    [ "$lane" -eq 1 ] || lane_lock=$lane_lock.$lane
    exec 8>>"$lane_lock" || { echo "fm-heavy.sh: cannot open $lane_lock" >&2; exit 2; }
    if flock -n 8; then
      started=$(date +%s)  # signals now belong to the driver
      run_captured "$REMOTE" --host "$rhost" --host-slots "$rslots" --timeout "$rtimeout" --sample "$sample" \
        --project "$project" --class "$class" ${rimage:+--image "$rimage"} ${remote_opts[@]+"${remote_opts[@]}"} \
        --state-dir "$root/state/heavy-remote" -- "$@" 19>&-
      rc=$?
      preparation_step=$(sget preparation_step)
      preparation_log=$(sget preparation_log)
      fallback=$(sget fallback)
      # An upload cut off by a lost connection; the driver proved the job absent.
      [ "$wait_remote:$fallback" != 1:transfer-failed ] || fallback=unreachable
      if [ -z "$fallback" ]; then
        host=$rhost
        [ -z "$signal" ] || rc=$((128 + signal))
        finish "$rc"
      fi
      started=; : > "$sample"
      [ -z "$signal" ] || on_signal "$signal"
      remote_recheck=$((SECONDS + ${FM_HEAVY_REMOTE_RECHECK:-30}))
      exec 8>&-
      return
    fi
    exec 8>&-
    lane=$((lane + 1))
  done
  fallback=destination-busy
}

join_queue
if [ -z "$remote" ] && [ -n "$offload" ] && [ -n "$approved" ]; then
  try_local || remote=1
fi
if [ -n "$remote" ]; then
  mark_ticket "$here" 1
  try_remote "$@"
fi

# A job the host may still take polls both destinations; every other job polls the
# local slots.
# A waiting job leaves a marker beside the lock, so a remote job offered to this
# machine (bin/fm-heavy-remote-runner.py) yields to it.
if [ -z "$slot" ] && [ -z "$remote_only" ]; then
  { [ -d "$lock.waiting" ] || mkdir "$lock.waiting" 2>/dev/null; } && printf '%s\n' "$task" > "$lock.waiting/$$"
fi
while [ -z "$slot" ]; do
  if [ -n "$remote_only" ] && [ -z "$wait_remote" ] && [ "$SECONDS" -ge "$queue_deadline" ]; then
    echo "fm-heavy.sh: remote admission timed out waiting for $rhost ($fallback)" >&2
    host=$rhost
    printf 'command_not_started=true\noutcome=queue-timeout\n' >> "$sample"
    finish 76
  fi
  case "$remote:$fallback" in
    1:destination-busy|1:unreachable|1:unknown-job-running)
      if [ -z "$remote_only" ]; then try_local && break; fi
      [ "$SECONDS" -lt "$remote_recheck" ] || try_remote "$@"
      interruptible sleep 2
      ;;
    *)
      if [ -n "$remote_only" ]; then
        echo "fm-heavy.sh: $rhost cannot take this remote-only job ($fallback)" >&2
        host=$rhost
        printf 'command_not_started=true\noutcome=rejected\n' >> "$sample"
        finish 65
      fi
      [ -z "$remote" ] || { remote=; mark_ticket 1 0; }
      try_local || interruptible sleep 2
      ;;
  esac
done
rm -f "$lock.waiting/$$"
leave_queue

# The command stays in the foreground so it keeps stdin and default signal
# handling. run_captured closes the lock descriptor in the command, so a process
# it leaves running (a daemon it auto-starts) cannot keep the slot held after it exits.
source_identity
started=$(date +%s)
if [ -n "$scoped" ]; then
  limit_opts=()
  [ -z "$short" ] || limit_opts=(-p "RuntimeMaxSec=$short_limit" -p TimeoutStopSec=10 -p CollectMode=inactive-or-failed)
  run_captured systemd-run --user --scope -q -p "MemoryMax=$MEMORY_MAX" -p MemorySwapMax=0 \
    ${limit_opts[@]+"${limit_opts[@]}"} --unit="$unit" "$SELF" --stage-scoped "$unit" "$sample" "$@"
else
  run_captured "$@"
fi
rc=$?
# Stopped at the limit: the scope stage saw the stop, or was killed before it could say.
if [ -n "$short" ] && [ $(($(date +%s) - started)) -ge "$short_limit" ] \
  && { [ -n "$(sget stopped)" ] || [ -z "$(sget command_exit)" ]; }; then
  echo "fm-heavy.sh: ended the job at the short lane's $short_limit second limit (config/heavy-short-lane); run a longer job without --short" >&2
  rc=124
fi
[ -z "$signal" ] || rc=$((128 + signal))
finish "$rc"
