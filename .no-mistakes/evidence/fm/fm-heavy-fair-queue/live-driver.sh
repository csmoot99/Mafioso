#!/usr/bin/env bash
# usage: drive.sh <lab> <worktree>. Real wrapper, real flock and systemd scopes, private home and lock.
L=$1; H=$2/bin/fm-heavy.sh
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
newlab() { D=$L/$1; mkdir -p $D/home/{state,config} $D/home2/{state,config}; export FM_HEAVY_LOCK=$D/lock; LOG=$D/home/state/heavy-jobs.jsonl; : >$D/order
  echo "${2:-1}" >$D/home/config/host-test-slots; export FM_HOME=$D/home; }
job() { local n=$1; shift; setsid env --default-signal=INT "$H" --class test --task "$n" "$@" -- bash -c 'echo "$1 start $(date +%s.%N)" >>"$2"; sleep "${DUR:-0.3}"; echo "$1 end $(date +%s.%N)" >>"$2"' _ "$n" "$D/order" >$D/$n.out 2>&1 & eval "PID_$n=$!"; }
queued() { for i in $(seq 100); do grep -qx "$1" $FM_HEAVY_LOCK*.waiting/* 2>/dev/null && return; sleep 0.1; done; echo "!! $1 never queued"; }
hold() { flock -o "$1" sleep 600 >/dev/null 2>&1 & HOLD=$!; sleep 0.3; }
starts() { awk '$2=="start"{print $1}' $D/order | paste -sd' '; }
maxconc() { sort -k3 -n $D/order | awk '{c+=($2=="start")?1:-1; if(c>m)m=c} END{print m}'; }
tickets() { ls $FM_HEAVY_LOCK.tickets 2>/dev/null | paste -sd' '; }

echo "=== S1 arrival order, 1 slot, 12 jobs, running job holds slot"
newlab s1; DUR=8 job run0; sleep 1
for i in $(seq -w 1 12); do job j$i; queued j$i; done
echo "tickets while waiting: $(tickets)"; wait
echo "start order: $(starts)"; echo "max concurrent: $(maxconc)"

echo "=== S2 priority jumps the queue, running job not stopped"
newlab s2; DUR=6 job running; sleep 1
for n in a b c d; do job $n; queued $n; done
for n in FIX1 FIX2; do job $n --priority; queued $n; done
echo "tickets: $(tickets)"; wait
echo "start order: $(starts)"; grep running $D/order | paste -sd' '
jq -r '[.task,.exit,.wait_s]|@tsv' $LOG

echo "=== S3 dead waiters (KILL, TERM, INT) never block; stale tickets after reboot"
newlab s3; hold $FM_HEAVY_LOCK
for n in k t i live1 live2; do job $n; queued $n; done
kill -KILL -- -$PID_k; kill -TERM -- -$PID_t; kill -INT -- -$PID_i; sleep 1
wait $PID_t; echo "TERM waiter exit $?"; wait $PID_i; echo "INT waiter exit $?"
echo "tickets after kills: $(tickets)"
kill $HOLD; wait $PID_live1 $PID_live2; echo "start order: $(starts)"
printf '10 - /tmp/gone\n' >$FM_HEAVY_LOCK.tickets/0.0000000001
SECONDS=0; job after; wait $PID_after; echo "after stale priority ticket: exit $? in ${SECONDS}s; tickets left: [$(tickets)]"

echo "=== S4 40 simultaneous arrivals from 2 homes, 2 slots"
newlab s4 2; echo 2 >$D/home2/config/host-test-slots; pids=
for i in $(seq 40); do FM_HOME=$D/home$((i%2+1)); [ $((i%2)) = 0 ] && FM_HOME=$D/home; [ $((i%2)) = 1 ] && FM_HOME=$D/home2
  if ((i%10==0)); then DUR=0.3 job p$i --priority; else DUR=0.3 job n$i; fi; done
SECONDS=0; wait; echo "finished in ${SECONDS}s; starts=$(grep -c start $D/order) distinct=$(awk '$2=="start"{print $1}' $D/order|sort -u|wc -l) max concurrent=$(maxconc)"
echo "records: home=$(wc -l <$D/home/state/heavy-jobs.jsonl) home2=$(wc -l <$D/home2/state/heavy-jobs.jsonl); tickets left: [$(tickets)]"

echo "=== S5 short lane"
newlab s5; "$H" --class test --short -- true; echo "no config: exit $?"
for c in '2' '0 5' '1 x'; do echo "$c" >$D/home/config/heavy-short-lane; "$H" --class test --short -- true 2>/dev/null; echo "config '$c': exit $?"; done
echo '1 5' >$D/home/config/heavy-short-lane
"$H" --class test --short --remote-only -- true; echo "--short --remote-only: exit $?"
hold $FM_HEAVY_LOCK; FULL=$HOLD
SECONDS=0; "$H" --class test --task quick --short -- sh -c 'exit 7'; echo "quick short job while full slot held: exit $? after ${SECONDS}s"
SECONDS=0; "$H" --class test --task hang --short -- bash -c 'trap "" TERM; setsid sleep 301 & echo $! >"$1"; sleep 302' _ $D/child; echo "TERM-ignoring job with detached child: exit $? after ${SECONDS}s"
kill -0 $(cat $D/child) 2>/dev/null && echo "!! child survives" || echo "detached child gone"
for n in s1a s1b s1c; do DUR=3 job $n --short; queued $n; done; wait $PID_s1a $PID_s1b $PID_s1c
echo "short FCFS: $(starts); max concurrent $(maxconc) (each 3s of 5s limit; waiting not counted)"
"$H" --class test --task oom --short -- python3 -c 'x=bytearray(8<<30)' 2>&1 | tail -2; echo "over memory cap: exit ${PIPESTATUS[0]}"
job sig --short; sleep 1; DUR=0.3
"$H" --class test --task own124 --short -- sh -c 'exit 124' 2>$D/own.err; echo "command's own 124: exit $? stderr=[$(cat $D/own.err)]"
wait
kill $FULL
jq -r '[.task,.exit,.wait_s,.run_s,.slot]|@tsv' $LOG

echo "=== S6 remote-only against an unreachable host (real ssh)"
newlab s6; git init -q $D/repo; cd $D/repo; mkdir t; echo 'echo ran' >t/job.sh; git add -A; git -c user.name=x -c user.email=x@example.invalid commit -qm x
printf 'host fmq-no-such-host.invalid\ncommand p -- bash t/job.sh\ntimeout 3\n' >$D/home/config/heavy-remote
ro() { local n=$1; shift; FM_HEAVY_REMOTE_RECHECK=2 setsid env --default-signal=INT "$H" --class test --task $n --project p "$@" -- bash t/job.sh >$D/$n.out 2>&1 & eval "PID_$n=$!"; }
ro only --remote-only; sleep 20
kill -0 $PID_only && echo "after 20s (timeout 3s): still waiting; records=$(cat $LOG 2>/dev/null | wc -l); tickets: $(tickets)"
SECONDS=0; job local1; wait $PID_local1; echo "ordinary job behind it: exit $? in ${SECONDS}s"
kill -TERM $PID_only; wait $PID_only; echo "cancel: exit $?"; echo "output: $(cat $D/only.out)"
jq -c '{task,host,exit,outcome,fallback,entry_kind}' $LOG
echo "--- plain --remote keeps the admission timeout"
ro plain --remote; SECONDS=0; wait $PID_plain; echo "exit $? after ${SECONDS}s: $(tail -1 $D/plain.out)"
echo "--- reason waiting cannot clear"
mkdir sub; cd sub; "$H" --class test --project p --remote-only -- bash t/job.sh; echo "exit $?"; cd ..
"$H" --class test --project p --remote-only -- bash t/other.sh; echo "unapproved command: exit $?"
tail -1 $LOG | jq -c '{host,exit,outcome,fallback}'
echo "tickets left: [$(tickets)]"
