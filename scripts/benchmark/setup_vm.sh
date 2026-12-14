#!/usr/bin/env bash
# One-time system setup for the PCLive experiment VMs (Ubuntu 20.04).
# Idempotent: safe to run again (e.g. after a reboot or an IP change).
#
#   ./setup_vm.sh source      <SRC_IP> <DST_IP>   # on the Source VM
#   ./setup_vm.sh destination <SRC_IP> <DST_IP>   # on the Destination VM
#   ./setup_vm.sh check                           # show the current state only
#
# IPs default to env.sh (REDIS_HOST = Source) and DST_IP=192.168.152.131.
# Prerequisite: ~/PCLive built per the PCLive repo's runc_installation.md
# (baseline/ pc_live/ pc_live_g/ each with criu + runc).
#
# What it does
#   both        sysstat/YCSB deps (install_deps.sh), /etc/criu/runc.conf with
#               skip-in-flight, /usr/local/sbin/criu -> baseline criu
#               (this runc ignores --criu and runs `criu` from PATH)
#   source      docker.io + nfs-kernel-server, export $NFS_DIR to DST_IP
#   destination nfs-common, mount SRC:$NFS_DIR on the SAME path $NFS_DIR
#               (+ /etc/fstab, so it survives reboots).  Same path on both
#               hosts = the runc bundle path is identical for restore.
#   NOPASSWD=1  also add /etc/sudoers.d/pclive (passwordless sudo, so the
#               scripts can run unattended over ssh) — lab VMs only.
set -euo pipefail
cd "$(dirname "$0")"; source ./env.sh
role=${1:-check}
SRC_IP=${2:-$REDIS_HOST}
DST_IP=${3:-${DST_IP:-192.168.152.131}}
NFS_DIR=${NFS_DIR:-$(dirname "$BUNDLE")}       # /srv/pclive/rootfs
PCL=$HOME/PCLive

check() {
  echo "--- PCLive builds"
  for v in baseline pc_live pc_live_g; do
    for b in criu/criu/criu runc/runc; do
      [ -x "$PCL/$v/$b" ] && echo "ok   $v/$b" || echo "MISSING $PCL/$v/$b"
    done
  done
  echo "--- criu on PATH: $(readlink -f "$(command -v criu)" 2>/dev/null || echo none)"
  echo "--- /etc/criu/runc.conf: $(tr '\n' ' ' < /etc/criu/runc.conf 2>/dev/null || echo missing)"
  echo "--- NFS"
  grep -v '^#' /etc/exports 2>/dev/null | grep . || true
  mount | grep " $NFS_DIR " || echo "($NFS_DIR not an NFS mount here)"
  echo "--- YCSB: $([ -d "$YCSB_HOME" ] && echo "$YCSB_HOME" || echo missing)"
  echo "--- redis @ $REDIS_HOST: $(redis-cli -h "$REDIS_HOST" -p "$REDIS_PORT" ping 2>/dev/null || echo down)"
}

common() {
  ./install_deps.sh
  sudo mkdir -p /etc/criu
  grep -qx 'skip-in-flight' /etc/criu/runc.conf 2>/dev/null \
    || echo 'skip-in-flight' | sudo tee -a /etc/criu/runc.conf >/dev/null
  if [ -x "$PCL/baseline/criu/criu/criu" ]; then
    sudo ln -sfn "$PCL/baseline/criu/criu/criu" /usr/local/sbin/criu
  else
    echo "WARNING: $PCL/baseline not built yet - build PCLive first (runc_installation.md)"
  fi
  if [ "${NOPASSWD:-0}" = 1 ]; then
    echo "$USER ALL=(ALL) NOPASSWD:ALL" | sudo tee /etc/sudoers.d/pclive >/dev/null
    sudo chmod 440 /etc/sudoers.d/pclive
    sudo visudo -cf /etc/sudoers.d/pclive
  fi
}

source_vm() {
  sudo apt-get install -y docker.io nfs-kernel-server
  sudo mkdir -p "$NFS_DIR"
  line="$NFS_DIR $DST_IP(rw,sync,no_subtree_check,no_root_squash)"
  [ -f /etc/exports.bak-pclive ] || sudo cp /etc/exports /etc/exports.bak-pclive
  # replace any earlier export of this directory (e.g. for an old DST_IP)
  sudo sed -i "\#^$NFS_DIR #d" /etc/exports
  echo "$line" | sudo tee -a /etc/exports >/dev/null
  sudo exportfs -ra
  sudo systemctl enable --now nfs-kernel-server
  log "exported: $line"
  log "next: ./setup_redis_container.sh build && ./setup_redis_container.sh start"
}

destination_vm() {
  sudo apt-get install -y nfs-common
  # an older version of this setup mounted on /mnt/pclive/rootfs
  mountpoint -q /mnt/pclive/rootfs && sudo umount /mnt/pclive/rootfs || true
  sudo mkdir -p "$NFS_DIR"
  [ -f /etc/fstab.bak-pclive ] || sudo cp /etc/fstab /etc/fstab.bak-pclive
  sudo sed -i "\# $NFS_DIR nfs #d" /etc/fstab
  echo "$SRC_IP:$NFS_DIR $NFS_DIR nfs defaults,_netdev 0 0" | sudo tee -a /etc/fstab >/dev/null
  mountpoint -q "$NFS_DIR" && sudo umount "$NFS_DIR" || true
  sudo mount "$NFS_DIR"
  ls "$NFS_DIR" >/dev/null && log "mounted $SRC_IP:$NFS_DIR on $NFS_DIR"
  log "next: ./run_ycsb.sh load   (once Redis runs on the Source)"
}

case $role in
  source)      common; source_vm;      check ;;
  destination) common; destination_vm; check ;;
  check)       check ;;
  *) echo "usage: $0 source|destination|check [SRC_IP] [DST_IP]"; exit 1 ;;
esac
