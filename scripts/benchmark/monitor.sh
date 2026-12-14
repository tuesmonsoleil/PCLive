#!/usr/bin/env bash
# Per-second CPU / memory sampling (paper Fig. 10/11/13: destination memory & CPU).
#   ./monitor.sh start <tag>   # background: sar (system) + pidstat (criu/runc/redis)
#   ./monitor.sh stop  <tag>   # stop samplers and write CSV summaries
# Files in $RESULTS/<tag>/:
#   sar_cpu.txt sar_mem.txt       system-wide (sar -u / -r)
#   pidstat.txt                   per-process %CPU, RSS (pidstat -u -r -h)
#   procs.csv                     ts,pid,comm,cpu_pct,rss_kb for criu|runc|redis-server
#   meminfo.csv                   ts,MemTotal,MemFree,MemAvailable,Cached,Shmem (kB)
#   cpu.csv                       ts + raw /proc/stat cpu jiffies (epoch-aligned)
# Shmem matters for PCLive: its restore metadata lives in shared memory.
set -euo pipefail
cd "$(dirname "$0")"; source ./env.sh
cmd=${1:?start|stop}; tag=${2:?tag}
out="$RESULTS/$tag/$(hostname)"; mkdir -p "$out"
PIDF="$out/.monitor.pids"

case $cmd in
start)
  # Every sampler gets stdin/stdout/stderr redirected: otherwise `ssh host
  # monitor.sh start` never returns because ssh waits for the inherited fds.
  LC_ALL=C sar -u "$SAMPLE_SEC" > "$out/sar_cpu.txt" 2>&1 </dev/null & echo $! >  "$PIDF"
  LC_ALL=C sar -r "$SAMPLE_SEC" > "$out/sar_mem.txt" 2>&1 </dev/null & echo $! >> "$PIDF"
  LC_ALL=C pidstat -u -r -h -l "$SAMPLE_SEC" > "$out/pidstat.txt" 2>&1 </dev/null & echo $! >> "$PIDF"
  ( echo "ts,MemTotal,MemFree,MemAvailable,Cached,Shmem"
    while :; do
      awk -v ts="$(date +%s.%N)" '
        /^(MemTotal|MemFree|MemAvailable|Cached|Shmem):/ {v[$1]=$2}
        END {printf "%s,%s,%s,%s,%s,%s\n", ts, v["MemTotal:"], v["MemFree:"],
             v["MemAvailable:"], v["Cached:"], v["Shmem:"]}' /proc/meminfo
      sleep "$SAMPLE_SEC"
    done ) > "$out/meminfo.csv" 2>/dev/null </dev/null & echo $! >> "$PIDF"
  # Raw /proc/stat "cpu" jiffies with an epoch ts (sar only prints HH:MM:SS);
  # busy% = 1 - d(idle+iowait)/d(total) is computed by the plotting script.
  ( echo "ts,user,nice,system,idle,iowait,irq,softirq,steal"
    while :; do
      awk -v ts="$(date +%s.%N)" '$1=="cpu"{printf "%s,%s,%s,%s,%s,%s,%s,%s,%s\n",ts,$2,$3,$4,$5,$6,$7,$8,$9; exit}' /proc/stat
      sleep "$SAMPLE_SEC"
    done ) > "$out/cpu.csv" 2>/dev/null </dev/null & echo $! >> "$PIDF"
  log "monitor started on $(hostname) -> $out"
  ;;
stop)
  [ -f "$PIDF" ] && xargs -r kill < "$PIDF" 2>/dev/null || true
  rm -f "$PIDF"; sleep 0.5
  # Columns are located by name from pidstat's own "# Time ..." header, so a
  # sysstat version with extra/missing columns (e.g. %wait) still parses right.
  awk 'BEGIN{print "ts,pid,comm,cpu_pct,rss_kb"}
       /^#/ && /PID/ && /RSS/ {
         for(i=2;i<=NF;i++) col[$i]=i-1; ok=("Command" in col); next }
       ok && NF>=col["Command"] {
         c=col["Command"]; exe=$c; sub(/.*\//,"",exe)   # basename of the executable only,
         if (exe !~ /^(criu|runc|redis-server)$/) next   # not "runc" inside some bash -c line
         cmdl=$c; for(i=c+1;i<=NF;i++) cmdl=cmdl" "$i;
         gsub(/"/,"",cmdl)
         printf "%s,%s,\"%s\",%s,%s\n",$col["Time"],$col["PID"],cmdl,$col["%CPU"],$col["RSS"] }
       END{ if(!ok) print "monitor.sh: no pidstat header found" > "/dev/stderr" }' \
       "$out/pidstat.txt" > "$out/procs.csv"
  head -3 "$out/procs.csv"   # eyeball against pidstat.txt on the first run
  python3 - "$out" <<'PY'
import csv, sys, collections
d = sys.argv[1]
m = list(csv.DictReader(open(f"{d}/meminfo.csv")))
if m:
    used = [(int(r["MemTotal"]) - int(r["MemAvailable"])) / 1024 for r in m if r["MemAvailable"]]
    print(f"system used MB: min {min(used):.0f}  peak {max(used):.0f}  (samples {len(used)})")
    print(f"Shmem peak MB : {max(int(r['Shmem']) for r in m if r['Shmem'])/1024:.0f}")
peak = collections.defaultdict(lambda: [0.0, 0])
for r in csv.DictReader(open(f"{d}/procs.csv")):
    k = r["comm"].split()[0].split("/")[-1]
    peak[k][0] = max(peak[k][0], float(r["cpu_pct"])); peak[k][1] = max(peak[k][1], int(r["rss_kb"]))
for k, (c, rss) in peak.items():
    print(f"{k:14s} peak CPU {c:6.1f}%  peak RSS {rss/1024:8.1f} MB")
PY
  log "monitor stopped -> $out"
  ;;
esac
