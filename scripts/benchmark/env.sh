#!/usr/bin/env bash
# Shared settings for the PCLive Redis + YCSB experiments.
# Override any value by exporting it before running a script, e.g.
#   REDIS_HOST=192.168.152.130 RECORDS=500000 ./run_ycsb.sh run 90
#
# Paper (SoCC'24 PCLive, §5 / Table 1): Redis, 2M records, object 1024 B,
# container ~3.7GB; YCSB read:write = 90:10 80:20 50:50 20:80 10:90 (Fig. 7);
# 5 pre-copy iterations, 1 Gbps, 5 repetitions; destination CPU/mem sampled
# every 1 s (Fig. 10/11).  The paper also uses a 1M-record Redis (Fig. 11d/13a),
# so 1M is a paper-backed scale-down for our 2 vCPU / 6 GB VMs.

# ---- Redis / container -----------------------------------------------------
: "${REDIS_HOST:=192.168.152.130}"      # Source VM IP (container uses host netns)
: "${REDIS_PORT:=6379}"
: "${CONTAINER:=redis-pclive}"         # runc container id
: "${BUNDLE:=/srv/pclive/rootfs/redis}" # NFS-shared bundle (Source export path)
: "${REDIS_IMAGE:=redis:7.0-alpine}"

# ---- YCSB ------------------------------------------------------------------
: "${YCSB_VERSION:=0.17.0}"
: "${YCSB_HOME:=$HOME/ycsb-redis-binding-${YCSB_VERSION}}"
: "${RECORDS:=1000000}"       # Redis1M (paper Fig. 11d/13a); paper main = 2000000
: "${FIELDCOUNT:=1}"          # paper Table 1: object size = 1024 bytes
: "${FIELDLENGTH:=1024}"
: "${THREADS:=4}"
: "${DURATION:=120}"          # seconds of run phase (maxexecutiontime)
: "${TARGET_OPS:=0}"          # 0 = unthrottled
: "${DISTRIBUTION:=zipfian}"

# ---- Measurement -----------------------------------------------------------
: "${PING_INTERVAL_MS:=10}"   # client PING every 10 ms
: "${PING_TIMEOUT_MS:=100}"
: "${SAMPLE_SEC:=1}"          # sar / pidstat sampling interval
: "${RESULTS:=$HOME/pclive-results}"

export REDIS_HOST REDIS_PORT CONTAINER BUNDLE REDIS_IMAGE YCSB_VERSION YCSB_HOME \
       RECORDS FIELDCOUNT FIELDLENGTH THREADS DURATION TARGET_OPS DISTRIBUTION \
       PING_INTERVAL_MS PING_TIMEOUT_MS SAMPLE_SEC RESULTS

ts() { date +%s.%N; }                      # epoch seconds with ns
log() { echo "[$(date '+%F %T.%3N')] $*"; }
