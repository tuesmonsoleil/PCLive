#!/usr/bin/env bash
# Same-host checkpoint -> restore of the Redis container (no network transfer).
# Exercises CRIU + the measurement pipeline before the two-host migration
# script (B) is ready; also the basis of the single-host + tc setup (§5.7).
# Run on the Source VM:
#   ./cr_local.sh [baseline|pc_live|pc_live_g] [tag]
# Writes <ts> lines to $RESULTS/<tag>/events.txt:
#   checkpoint_start / checkpoint_end rc= / restore_end rc=
# Exits non-zero if either step fails.
#
# Notes
# * This runc ignores `--criu PATH` and always runs `criu` from $PATH, so the
#   chosen version is selected by pointing /usr/local/sbin/criu at it.
# * runc has no flag for --skip-in-flight; CRIU reads /etc/criu/runc.conf for
#   runc-driven dumps, so the option is placed there.  Without it a dump that
#   coincides with a client's half-open TCP connection aborts.
set -uo pipefail
cd "$(dirname "$0")"; source ./env.sh
ver=${1:-baseline}; tag=${2:-cr_${ver}_$(date +%Y%m%d_%H%M%S)}
P=$HOME/PCLive/$ver
R=$P/runc/runc; C=$P/criu/criu/criu
[ -x "$R" ] && [ -x "$C" ] || { echo "missing $R or $C"; exit 1; }
out="$RESULTS/$tag"; mkdir -p "$out"; E="$out/events.txt"
I=/var/tmp/ckpt_$tag

sudo ln -sfn "$C" /usr/local/sbin/criu
sudo mkdir -p /etc/criu
grep -qx 'skip-in-flight' /etc/criu/runc.conf 2>/dev/null || echo 'skip-in-flight' | sudo tee -a /etc/criu/runc.conf >/dev/null
sudo rm -rf "$I" "$I.work" "$I.rwork"
cd "$BUNDLE"

echo "version $ver $(criu --version | head -1)" >> "$E"
echo "checkpoint_start $(ts)" >> "$E"
sudo "$R" checkpoint --tcp-established --image-path "$I" --work-path "$I.work" "$CONTAINER"
rc=$?; echo "checkpoint_end $(ts) rc=$rc" >> "$E"
if [ $rc -ne 0 ]; then
  sudo tail -15 "$I.work/dump.log"; echo "checkpoint FAILED"; exit 2
fi
echo "image_size_kb $(sudo du -sk "$I" | cut -f1)" >> "$E"

sudo "$R" restore -d --tcp-established --image-path "$I" --work-path "$I.rwork" "$CONTAINER" </dev/null >/dev/null 2>&1
rc=$?; echo "restore_end $(ts) rc=$rc" >> "$E"
if [ $rc -ne 0 ]; then
  sudo tail -20 "$I.rwork/restore.log"; echo "restore FAILED"; exit 3
fi
awk '{print}' "$E"
sudo rm -rf "$I" "$I.work" "$I.rwork"
