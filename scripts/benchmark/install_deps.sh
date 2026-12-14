#!/usr/bin/env bash
# Install measurement + workload dependencies on a VM (Ubuntu 20.04).
# Run on BOTH VMs (Source needs sysstat/docker; client side needs YCSB/Java).
set -euo pipefail
cd "$(dirname "$0")"; source ./env.sh

sudo apt-get update
sudo apt-get install -y sysstat jq python3 redis-tools openjdk-11-jre-headless \
                        curl iproute2 bc

# sysstat: enable so `sar` works without the cron collector too
sudo sed -i 's/^ENABLED="false"/ENABLED="true"/' /etc/default/sysstat || true

# YCSB redis binding (Java only; we call the Client class directly, so no python2 needed)
if [ ! -d "$YCSB_HOME" ]; then
  log "Downloading YCSB ${YCSB_VERSION} redis binding"
  curl -fL -o /tmp/ycsb-redis.tgz \
    "https://github.com/brianfrankcooper/YCSB/releases/download/${YCSB_VERSION}/ycsb-redis-binding-${YCSB_VERSION}.tar.gz"
  tar -C "$(dirname "$YCSB_HOME")" -xzf /tmp/ycsb-redis.tgz
fi
ls "$YCSB_HOME"/lib | head
log "deps OK (java: $(java -version 2>&1 | head -1))"
