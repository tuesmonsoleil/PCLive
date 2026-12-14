#!/usr/bin/env bash
# One experiment run: monitor + PING probe + YCSB run phase, with an optional
# migration hook in the middle.  Run from the client side (Destination VM or a
# third machine) — the client must NOT live on the host being migrated.
#
#   ./trial_run.sh <read%> [tag]
#   MIGRATE_CMD="ssh src ~/migrate.sh pc_live" MIGRATE_AT=30 ./trial_run.sh 90 pclive_r90_1
#
# Without MIGRATE_CMD it is just a workload/measurement smoke test.
# REMOTE_MON="user@host ..." also starts monitor.sh on those hosts via ssh
# (scripts must be at the same path there).
# PING_HOSTS="src_ip,dst_ip" lets the PING probe fall back to the destination
# if the service address does not move with the container (YCSB cannot do
# this — agree on how the address moves before the real experiments).
#
# Result: $RESULTS/<tag>/STATUS is "OK" or "FAILED: <reason>".  Only OK trials
# count toward the 5 repetitions; the script exits non-zero otherwise.
set -uo pipefail
cd "$(dirname "$0")"; source ./env.sh
read_pct=${1:-90}
tag=${2:-trial_r${read_pct}_$(date +%Y%m%d_%H%M%S)}
: "${MIGRATE_CMD:=}"; : "${MIGRATE_AT:=30}"; : "${REMOTE_MON:=}"
: "${PING_HOSTS:=$REDIS_HOST}"
out="$RESULTS/$tag"; mkdir -p "$out"
here=$(pwd)
# Handed to MIGRATE_CMD: append "<event> <epoch> [rc=N]" lines to $EVENTS
# (iter_start 5 / last_byte_received / restore_end) for plot_results.py.
export TAG="$tag" EVENTS="$out/events.txt"
fail=()

mon() { ./monitor.sh "$1" "$tag" || fail+=("monitor $1 on $(hostname)")
        for h in $REMOTE_MON; do
          ssh "$h" "cd $here && ./monitor.sh $1 $tag" || fail+=("monitor $1 on $h")
        done; }

mon start
python3 ping_probe.py --host "$PING_HOSTS" --port "$REDIS_PORT" \
        --interval-ms "$PING_INTERVAL_MS" --timeout-ms "$PING_TIMEOUT_MS" \
        --out "$out/ping.csv" & PING_PID=$!

./run_ycsb.sh run "$read_pct" "$tag" & YCSB_PID=$!

if [ -n "$MIGRATE_CMD" ]; then
  sleep "$MIGRATE_AT"
  echo "migrate_start $(ts)" >> "$out/events.txt"
  bash -c "$MIGRATE_CMD" > "$out/migrate.log" 2>&1
  rc=$?
  echo "migrate_end $(ts) rc=$rc" >> "$out/events.txt"
  [ $rc -ne 0 ] && fail+=("migration rc=$rc (see migrate.log)")
fi

# ALLOW_YCSB_FAIL=1 (B's VMs): YCSB loses its connection when the container moves, so no summary is expected
wait "$YCSB_PID" || { [ "${ALLOW_YCSB_FAIL:-0}" = 1 ] || fail+=("ycsb rc=$?"); }
kill "$PING_PID" 2>/dev/null; wait "$PING_PID" 2>/dev/null
mon stop

python3 analyze_ping.py "$out/ping.csv" --json "$out/ping_summary.json" > "$out/ping_summary.txt"
prc=$?
head -40 "$out/ping_summary.txt"
[ $prc -ne 0 ] && fail+=("redis did not recover (ping rc=$prc)")
[ "${ALLOW_YCSB_FAIL:-0}" = 1 ] || grep -q '^\[OVERALL\], Throughput' "$out/ycsb_run.log" 2>/dev/null || fail+=("ycsb produced no summary")

if [ ${#fail[@]} -eq 0 ]; then
  echo OK > "$out/STATUS"; log "OK -> $out"
else
  printf 'FAILED: %s\n' "${fail[@]}" > "$out/STATUS"; cat "$out/STATUS"; log "results in $out"
  exit 1
fi
