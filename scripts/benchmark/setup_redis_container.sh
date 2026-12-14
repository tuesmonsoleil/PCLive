#!/usr/bin/env bash
# Build a runc bundle with Redis inside, on the NFS-shared path, and start it.
# Run on the Source VM.  Usage:
#   ./setup_redis_container.sh build   # create rootfs + config.json (once)
#   ./setup_redis_container.sh start   # runc run -d
#   ./setup_redis_container.sh stop    # runc kill + delete
#   ./setup_redis_container.sh status
#
# Notes
# * The container shares the host network namespace, so Redis listens on the
#   VM IP:6379 and the client keeps the same address (for a real migration
#   the IP must move to the destination, or run on one host + tc as §5.7).
# * RDB/AOF persistence is disabled so no fork() snapshot happens mid-migration.
# * stdio goes to /dev/null and logs into the rootfs, which keeps CRIU happy.
# * RUNC selects which build to use (baseline / pc_live / pc_live_g).
set -euo pipefail
cd "$(dirname "$0")"; source ./env.sh
: "${RUNC:=$HOME/PCLive/baseline/runc/runc}"
[ -x "$RUNC" ] || RUNC=$(command -v runc)

build() {
  sudo mkdir -p "$BUNDLE/rootfs"
  if [ -z "$(ls -A "$BUNDLE/rootfs" 2>/dev/null)" ]; then
    log "Exporting $REDIS_IMAGE into $BUNDLE/rootfs"
    cid=$(sudo docker create "$REDIS_IMAGE")
    sudo docker export "$cid" | sudo tar -C "$BUNDLE/rootfs" -x
    sudo docker rm "$cid" >/dev/null
  fi
  sudo mkdir -p "$BUNDLE/rootfs/data"
  # The image's /data belongs to the redis user (999); runc's default spec
  # drops CAP_DAC_OVERRIDE, so root in the container could not write there.
  sudo chown 0:0 "$BUNDLE/rootfs/data"
  cd "$BUNDLE"
  sudo rm -f config.json
  sudo "$RUNC" spec
  # process: redis-server in foreground, host netns, writable rootfs, no tty
  sudo jq --arg port "$REDIS_PORT" '
    .process.terminal = false
    | .process.args = ["/usr/local/bin/redis-server",
        "--bind","0.0.0.0","--port",$port,"--protected-mode","no",
        "--save","","--appendonly","no",
        "--maxmemory","0","--logfile","/data/redis.log","--dir","/data"]
    | .process.cwd = "/data"
    | .root.readonly = false
    | .linux.namespaces |= map(select(.type != "network"))
  ' config.json | sudo tee config.json.new >/dev/null
  sudo mv config.json.new config.json
  log "bundle ready: $BUNDLE"
}

start() {
  cd "$BUNDLE"
  sudo "$RUNC" run -d "$CONTAINER" </dev/null >/dev/null 2>&1
  for _ in $(seq 50); do
    redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" ping 2>/dev/null | grep -q PONG && break
    sleep 0.1
  done
  sudo "$RUNC" list
  redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" ping
}

stop()   { sudo "$RUNC" kill "$CONTAINER" KILL 2>/dev/null || true; sleep 1
           sudo "$RUNC" delete -f "$CONTAINER" 2>/dev/null || true; }
status() { sudo "$RUNC" list; sudo "$RUNC" ps "$CONTAINER" || true
           redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" info memory | grep -E 'used_memory_human|used_memory_rss_human' || true
           redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" dbsize || true; }

"${1:-status}"
