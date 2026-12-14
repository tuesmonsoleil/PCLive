#!/usr/bin/env bash
# ============================================================================
# ycsb_trial.sh — 在 DESTINATION 上執行：量測腳本（YCSB/PING/monitor）＋遷移腳本
#
# 為什麼在 destination 跑：client 不能放在被遷移的主機（source）上。
# 每一次 trial：
#   1. 兩台切版本/RP
#   2. 本機（dst）啟動 dst_start_server.sh（背景）
#   3. ssh source：重啟 redis container
#   4. 本機 run_ycsb.sh load（連 source，載入 RECORDS 筆）
#   5. trial_run.sh：monitor + PING（PING_HOSTS=src,dst）+ YCSB run（限速 TARGET_OPS），
#      MIGRATE_AT 秒後呼叫 MIGRATE_CMD（= 本腳本的 --migrate 模式 → ssh source 跑 src_migrate.sh，
#      再把 source 時間戳轉成 events.txt）
#
# 用法（Destination，不要加 sudo；需要 student 對兩台 sudo 免密碼、dst→src 免密碼 ssh）：
#   cd ~/b_scripts
#   TARGET_OPS=2000 ./ycsb_trial.sh <baseline|pclive> <read%> [RP=1] [tag]
#   例：TARGET_OPS=2000 ./ycsb_trial.sh pclive 90 1 pclive_r90_rp1_1
# 重複 5 次、各讀寫比：
#   for r in 90 80 50 20 10; do for i in 1 2 3 4 5; do
#     TARGET_OPS=2000 ./ycsb_trial.sh pclive $r 1 pclive_r${r}_$i || break 2; done; done
#
# 環境變數：C_DIR（量測腳本目錄，預設 ~/pclive_scripts）、TARGET_OPS（必須 >0，見下）、
#           RECORDS（預設 400000 ≈ 400MB；1M 筆會超過 destination 的 tmpfs 3g 與 6GB RAM）、
#           MIGRATE_AT（load 完後等幾秒才遷移，預設 15）、DURATION（YCSB run 秒數，預設 90）
# ⚠️ TARGET_OPS 一定要設（建議 1000–5000），不限速的寫入不收斂（見 B_執行紀錄.md）。
# ============================================================================
set -uo pipefail
B_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$B_DIR/config.env"
C_DIR="${C_DIR:-$HOME/pclive_scripts}"
SRC="$USER@$SRC_IP"
ssh_src() { ssh -o BatchMode=yes "$SRC" "$@"; }

# ---- 內部模式：由 trial_run.sh 的 MIGRATE_CMD 呼叫，不要手動用 --------------
if [[ "${1:-}" == "--migrate" ]]; then
    # 逾時保護：restore 端 segfault 後 runc/criu 可能不退出，會讓整個批次永遠卡住
    out=$(timeout "${MIGRATE_TIMEOUT:-240}" ssh -o BatchMode=yes "$SRC" "cd ~/b_scripts && sudo rm -f $RESULT_DIR/*.ts && sudo ./src_migrate.sh" 2>&1)
    rc=$?
    if [[ $rc == 124 ]]; then
        echo "MIGRATE TIMEOUT：清理 source/destination 殘留"
        ssh_src "sudo pkill -9 -f src_migrate.sh; sudo pkill -9 -f 'criu (dump|pre-dump)'" >/dev/null 2>&1
        sudo pkill -9 -f '[r]unc restore|[c]riu swrk' 2>/dev/null
    fi
    echo "$out"
    t() { ssh_src "cat $RESULT_DIR/src_$1.ts 2>/dev/null"; }
    ds=$(t downtime_begin); up=$(t service_up)
    lb=$(t images_sent); [[ -n "$lb" ]] || lb=$(t final_dump_end)
    [[ -n "$ds" ]] && echo "iter_start 5 $ds" >> "$EVENTS"
    [[ -n "$lb" ]] && echo "last_byte_received $lb" >> "$EVENTS"
    [[ -n "$up" ]] && echo "restore_end $up rc=$rc" >> "$EVENTS"
    exit $rc
fi

V="${1:?用法：TARGET_OPS=2000 $0 baseline|pclive <read%> [RP] [tag]}"
READ="${2:?read%}"
RP_ARG="${3:-1}"
TAG="${4:-${V}_r${READ}_rp${RP_ARG}_$(date +%H%M%S)}"
: "${TARGET_OPS:?必須設定 TARGET_OPS（建議 1000–5000）}"
export TARGET_OPS RECORDS="${RECORDS:-400000}" DURATION="${DURATION:-90}"
export MIGRATE_AT="${MIGRATE_AT:-15}"
export REDIS_HOST="$SRC_IP" CONTAINER="$CNAME"
export RESULTS="${RESULTS:-$HOME/pclive-results}"
log() { echo "[ycsb_trial $(date +%T)] $*"; }

ssh_src true || { echo "dst→src 免密碼 ssh 未設（ssh-copy-id $SRC）"; exit 1; }
ssh_src "sudo -n true" || { echo "source 的 sudo 需免密碼：echo '$USER ALL=(ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/pclive"; exit 1; }
[[ -x "$C_DIR/trial_run.sh" ]] || { echo "找不到 $C_DIR/trial_run.sh（把 scripts/benchmark 複製到 destination，設 C_DIR）"; exit 1; }

# 1. 版本與 RP（兩台）
log "切換 $V、RP=$RP_ARG"
sudo "$B_DIR/switch_variant.sh" "$V" >/dev/null || exit 1
ssh_src "cd ~/b_scripts && sudo ./switch_variant.sh $V >/dev/null" || exit 1
sed -i "s/^RP=.*/RP=$RP_ARG/" "$B_DIR/config.env"
ssh_src "sed -i 's/^RP=.*/RP=$RP_ARG/' ~/b_scripts/config.env"
# source 的 criu 設定：display-stats 由 src_migrate.sh 加；skip-in-flight 避免 YCSB 連線卡 dump
ssh_src "sudo mkdir -p /etc/criu; grep -qx skip-in-flight /etc/criu/runc.conf 2>/dev/null || echo skip-in-flight | sudo tee -a /etc/criu/runc.conf >/dev/null"

# 2. destination 接收端（背景）
sudo pkill -f '[d]st_start_server.sh'; sudo pkill -9 -f '[c]riu xfer-server|[c]riu page-server|[r]unc restore|[c]riu swrk'
for ((w = 0; w < 50; w++)); do ss -ltn | grep -q ":$DST_PORT " || break; sleep 0.2; done
rm -f /tmp/dst_run.log
( cd "$B_DIR" && nohup sudo ./dst_start_server.sh > /tmp/dst_run.log 2>&1 < /dev/null & )
READY=0
for ((w = 0; w < 100; w++)); do
    grep -q -e '啟動 xfer-server' -e '第 1 輪' /tmp/dst_run.log 2>/dev/null && ss -ltn | grep -q ":$DST_PORT " && { READY=1; break; }
    sleep 0.2
done
((READY)) || { log "destination 沒有 listen"; tail -20 /tmp/dst_run.log; exit 1; }

# 3. source 重啟 redis
ssh_src "cd $SRC_BUNDLE_DIR && sudo $RUNC_BIN delete -f $CNAME >/dev/null 2>&1; sudo $RUNC_BIN run -d $CNAME" || { log "source redis 啟動失敗"; exit 1; }
for ((w = 0; w < 100; w++)); do redis-cli -h "$SRC_IP" ping >/dev/null 2>&1 && break; sleep 0.1; done
redis-cli -h "$SRC_IP" set hello "$TAG" >/dev/null

# 4. YCSB load
log "YCSB load RECORDS=$RECORDS"
( cd "$C_DIR" && TARGET_OPS=0 ./run_ycsb.sh load "$READ" "${TAG}_load" ) || { log "load 失敗"; exit 1; }

# 5. trial（PING 先連 source，遷移後自動改連 destination）
log "trial：read=$READ% TARGET_OPS=$TARGET_OPS MIGRATE_AT=$MIGRATE_AT"
cd "$C_DIR"
ALLOW_YCSB_FAIL=1 MIGRATE_CMD="$B_DIR/ycsb_trial.sh --migrate" PING_HOSTS="$SRC_IP,$DST_IP" ./trial_run.sh "$READ" "$TAG"
RC=$?

# 6. 驗證資料
HELLO=$(redis-cli -h "$DST_IP" get hello 2>/dev/null)
DB=$(redis-cli -h "$DST_IP" dbsize 2>/dev/null)
log "destination hello=$HELLO（預期 $TAG）dbsize=$DB（至少 $RECORDS）"
[[ "$HELLO" == "$TAG" ]] || { echo "FAILED: hello 不符" >> "$RESULTS/$TAG/STATUS"; RC=1; }
exit $RC
