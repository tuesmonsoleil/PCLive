#!/usr/bin/env bash
# ycsb_batch.sh — 在 DESTINATION 上跑讀寫比 × 重複次數的 YCSB 遷移實驗
# 用法：TARGET_OPS=2000 ./ycsb_batch.sh <baseline|pclive> [RP=1] [重複=5] ["90 80 50 20 10"]
# tag：<variant>_rp<RP>_r<read>_<i>；結果在 ~/pclive-results/<tag>/（STATUS=OK 才算數）
# 已 OK 的 tag 會略過，可中斷後重跑；失敗最多重試 2 次，仍失敗就記到 failed.txt 並繼續下一個
cd "$(dirname "$0")"
V="${1:?baseline|pclive}"; RP="${2:-1}"; REPS="${3:-5}"; RATIOS="${4:-90 80 50 20 10}"
: "${TARGET_OPS:?必須設定 TARGET_OPS（建議 2000）}"
R="${RESULTS:-$HOME/pclive-results}"
for r in $RATIOS; do
  for ((i = 1; i <= REPS; i++)); do
    tag="${V}_rp${RP}_r${r}_${i}"
    [[ "$(cat "$R/$tag/STATUS" 2>/dev/null)" == OK ]] && { echo "略過 $tag（已 OK）"; continue; }
    for try in 1 2 3; do
      echo "===== $tag（第 $try 次嘗試）====="
      rm -rf "$R/$tag" "$R/${tag}_load"
      # 清理上一輪殘留（criu-root 必須先卸載）
      sudo grep criu-root /proc/mounts | awk '{print $2}' | sort -r | xargs -r -n1 sudo umount -l
      [[ "$(sudo grep -c criu-root /proc/mounts)" == 0 ]] || { echo "criu-root 仍掛載，停止"; exit 1; }
      ./ycsb_trial.sh "$V" "$r" "$RP" "$tag" && break
      [[ $try == 3 ]] && echo "$tag" >> "$R/failed.txt"
    done
  done
done
echo "完成。失敗清單：$R/failed.txt"
[[ -s "$R/failed.txt" ]] && { cat "$R/failed.txt"; exit 1; }
exit 0
