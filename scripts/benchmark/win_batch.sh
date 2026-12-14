#!/usr/bin/env bash
# Run a batch of trials from the Windows host (Git Bash), driving both VMs
# over ssh, then copy every result folder back to ../results/.
#
#   ./win_batch.sh <prefix> [reps] [ratios...]
#   ./win_batch.sh base 5 90 80 50 20 10        # no-migration baselines
#   MIGRATE_CMD='...' ./win_batch.sh mig_baseline 5 90 80 50 20 10
#
# Order is round-robin (rep 1 of every ratio, then rep 2 ...) so slow drift
# in the VMs does not land on one ratio.  Tags: <prefix>_r<ratio>_<rep>.
# Env: DURATION (default 60), MIGRATE_CMD / MIGRATE_AT (passed to trial_run.sh,
# run on the Destination), SRC / DST / KEY.
set -uo pipefail
prefix=${1:?prefix}; reps=${2:-5}; shift; [ $# -gt 0 ] && shift
if [ $# -gt 0 ]; then ratios=("$@"); else ratios=(90 80 50 20 10); fi
: "${SRC:=student@192.168.152.130}"; : "${DST:=student@192.168.152.131}"
: "${KEY:=$HOME/.ssh/pclive}"; : "${DURATION:=60}"
: "${MIGRATE_CMD:=}"; : "${MIGRATE_AT:=30}"
here=$(cd "$(dirname "$0")" && pwd); res="$here/../results"; mkdir -p "$res/.logs"
S() { ssh -i "$KEY" -o LogLevel=ERROR "$SRC" "$@"; }
D() { ssh -i "$KEY" -o LogLevel=ERROR "$DST" "$@"; }
summary="$res/${prefix}_batch.txt"; : > "$summary"

for rep in $(seq "$reps"); do
  for r in "${ratios[@]}"; do
    tag=${prefix}_r${r}_${rep}
    echo "=== $tag  $(date '+%F %T')"
    S "cd scripts && ./monitor.sh start $tag" >/dev/null
    D "cd scripts && DURATION=$DURATION MIGRATE_AT=$MIGRATE_AT MIGRATE_CMD=$(printf %q "$MIGRATE_CMD") ./trial_run.sh $r $tag" > "$res/.logs/$tag.out" 2>&1
    rc=$?
    S "cd scripts && ./monitor.sh stop $tag" >/dev/null
    # both hosts write $RESULTS/<tag>/<hostname>; merge them into one folder
    rm -rf "$res/$tag"
    scp -q -r -i "$KEY" -o LogLevel=ERROR "$DST:pclive-results/$tag" "$res/"
    scp -q -r -i "$KEY" -o LogLevel=ERROR "$SRC:pclive-results/$tag/pclive-source" "$res/$tag/"
    st=$(cat "$res/$tag/STATUS" 2>/dev/null || echo "NO STATUS")
    tp=$(grep -m1 'Throughput' "$res/$tag/ycsb_run.log" 2>/dev/null | awk -F', ' '{printf "%.0f",$3}')
    echo "$tag rc=$rc ops/s=$tp $st" | tee -a "$summary"
  done
done
echo "summary -> $summary"
