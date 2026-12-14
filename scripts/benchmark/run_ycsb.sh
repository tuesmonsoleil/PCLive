#!/usr/bin/env bash
# YCSB against Redis with a given read ratio.
#   ./run_ycsb.sh load                 # insert RECORDS records (1 KB each)
#   ./run_ycsb.sh run <read%> [tag]    # e.g. run 90  -> read:update = 90:10
# Paper ratios (Fig. 7): 90, 80, 50, 20, 10 (% reads; rest are updates).
# Output: $RESULTS/<tag>/ycsb_<phase>.log (+ 1 s throughput timeline)
set -euo pipefail
cd "$(dirname "$0")"; source ./env.sh

phase=${1:?load|run}
read_pct=${2:-90}
tag=${3:-ycsb_$(date +%Y%m%d_%H%M%S)}
out="$RESULTS/$tag"; mkdir -p "$out"

update_prop=$(echo "scale=2; (100-$read_pct)/100" | bc)
read_prop=$(echo "scale=2; $read_pct/100" | bc)

wl="$out/workload.properties"
cat > "$wl" <<EOF
workload=site.ycsb.workloads.CoreWorkload
recordcount=$RECORDS
operationcount=2000000000
$( [ "$phase" = run ] && echo "maxexecutiontime=$DURATION" )
fieldcount=$FIELDCOUNT
fieldlength=$FIELDLENGTH
readallfields=true
readproportion=$read_prop
updateproportion=$update_prop
scanproportion=0
insertproportion=0
requestdistribution=$DISTRIBUTION
redis.host=$REDIS_HOST
redis.port=$REDIS_PORT
status.interval=1
EOF

args=(-db site.ycsb.db.RedisClient -P "$wl" -threads "$THREADS" -s)
[ "$phase" = load ] && args=(-load "${args[@]}") || args=(-t "${args[@]}")
[ "$TARGET_OPS" != 0 ] && args+=(-target "$TARGET_OPS")

log "YCSB $phase  records=$RECORDS read:update=${read_pct}:$((100-read_pct)) -> $out"
echo "start $(ts)" > "$out/ycsb_${phase}.time"
java -cp "$YCSB_HOME/conf:$YCSB_HOME/lib/*:$YCSB_HOME/redis-binding/lib/*" \
     site.ycsb.Client "${args[@]}" \
     > "$out/ycsb_${phase}.log" 2> "$out/ycsb_${phase}.status"
echo "end $(ts)" >> "$out/ycsb_${phase}.time"
grep -E '^\[OVERALL\]|\[(READ|UPDATE|INSERT)\], (Operations|AverageLatency|99thPercentile)' "$out/ycsb_${phase}.log" || true

if [ "$phase" = load ]; then
  # maxexecutiontime is not set for load, but still verify every record landed
  n=$(redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" dbsize)
  echo "dbsize $n expected $RECORDS" | tee "$out/dbsize.txt"
  if [ "$n" -lt "$RECORDS" ]; then
    log "LOAD INCOMPLETE: dbsize=$n < RECORDS=$RECORDS"; exit 3
  fi
fi
