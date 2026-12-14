#!/usr/bin/env bash
# ============================================================================
# run_experiment.sh — 在 SOURCE 上執行，一個指令自動跑 N 次遷移並記錄結果
#
# 每一次（run）做的事：
#   1. 透過 ssh 在 destination 啟動 dst_start_server.sh（它會自己清理上一次殘留）
#   2. source 重啟 redis container、寫入資料（LOAD）
#   3. destination 每 0.2 s 取樣一次記憶體用量（量目的端記憶體峰值）
#   4. （可選）背景寫入負載 WRITE=bench，遷移期間持續寫
#   5. 執行 src_migrate.sh，取得 downtime
#   6. 驗證 destination 的 `get hello` 與 dbsize
#   7. 結果追加到 $RESULT_DIR/experiments.csv
#
# 【用法】
#   sudo ./run_experiment.sh <variant> [次數] [RP] [LOAD] [WRITE]
#     variant : baseline | pclive
#     次數    : 預設 5
#     RP      : 預設 1（baseline 忽略）
#     LOAD    : idle（只寫 hello）| fill（預設，redis-benchmark 寫約 650MB）
#     WRITE   : none（預設）| bench（遷移期間背景 redis-benchmark 持續寫入）
#   例：sudo ./run_experiment.sh pclive 5 1 fill none
#       sudo ./run_experiment.sh baseline 5
#       sudo ./run_experiment.sh pclive 3 4 fill bench
#
# 【一次性準備】
#   (1) Source → Destination 免密碼 ssh（baseline 時已設好）
#   (2) Destination 讓 student 的 sudo 免密碼（腳本要遠端 sudo）：
#       echo "student ALL=(ALL) NOPASSWD: ALL" | sudo tee /etc/sudoers.d/pclive
#   (3) 兩台的 ~/b_scripts 腳本版本一致
#
# 【給 C】要換成 YCSB：改 load_data()（YCSB load）與 start_write_load()（YCSB run）即可。
# ============================================================================
set -uo pipefail
[[ $EUID -eq 0 ]] || { echo "請用 sudo 執行"; exit 1; }
cd "$(dirname "$0")"
HERE="$PWD"

V="${1:?用法：sudo $0 baseline|pclive [次數] [RP] [idle|fill] [none|bench]}"
N="${2:-5}"
RP_ARG="${3:-1}"
LOAD="${4:-fill}"
WRITE="${5:-none}"

# 資料量參數（fill 用）：100 萬次隨機 key SET、每筆 1000 bytes → 約 63 萬 keys、650MB
FILL_N="${FILL_N:-1000000}"
FILL_SIZE="${FILL_SIZE:-1000}"
# 背景寫入的 key 範圍（hot set）：預設與 FILL_N 相同＝整份資料都會被改寫；
#   設小一點（如 WRITE_RANGE=100000 → 約 100MB）才會讓每輪 dirty 量收斂
WRITE_RANGE="${WRITE_RANGE:-$FILL_N}"

U="${SUDO_USER:?請用 sudo 執行（需要 SUDO_USER 的 ssh key）}"
source ./config.env
SSH=(sudo -u "$U" ssh -o BatchMode=yes "$U@$DST_IP")
rssh() { "${SSH[@]}" "$@"; }
# 背景啟動遠端程式：-f -n 讓 ssh 認證後即返回，不等遠端 sudo 子程序（不加會卡住）
rssh_bg() { sudo -u "$U" ssh -f -n -o BatchMode=yes "$U@$DST_IP" "$@"; }
CSV="$RESULT_DIR/experiments.csv"
mkdir -p "$RESULT_DIR"
[[ -f "$CSV" ]] || echo "time,variant,rp,load,write,run,downtime_s,predump1_s,final_dump_s,dbsize_src,dbsize_dst,hello_ok,dst_mem_base_mb,dst_mem_peak_mb" > "$CSV"

log() { echo "[exp $(date +%T)] $*"; }

# ---------------------------------------------------------------------------
# 前置檢查
# ---------------------------------------------------------------------------
rssh true || { echo "ssh 到 $DST_IP 失敗，先設免密碼 ssh"; exit 1; }
rssh sudo -n true || { echo "destination 的 sudo 需要密碼，見檔頭【一次性準備】(2)"; exit 1; }
if rssh "sudo grep -q criu-root /proc/mounts"; then
    log "destination 仍有 criu-root 掛載，dst_start_server.sh 會先卸載"
fi

# ---------------------------------------------------------------------------
# 切版本與 RP（兩台都改）
# ---------------------------------------------------------------------------
log "切換到 $V、RP=$RP_ARG"
./switch_variant.sh "$V" >/dev/null || exit 1
rssh "cd ~/b_scripts && sudo ./switch_variant.sh $V >/dev/null" || exit 1
sed -i "s/^RP=.*/RP=$RP_ARG/" config.env
rssh "sed -i 's/^RP=.*/RP=$RP_ARG/' ~/b_scripts/config.env"
source ./config.env

load_data() {
    redis-cli set hello "$V-run$1" >/dev/null
    if [[ "$LOAD" == fill ]]; then
        redis-benchmark -t set -n "$FILL_N" -r "$FILL_N" -d "$FILL_SIZE" -P 16 -q >/dev/null 2>&1
    fi
}

WPID=""
start_write_load() {
    [[ "$WRITE" == bench ]] || return 0
    # 持續隨機寫入；遷移後 source 的 redis 消失，benchmark 會自己出錯結束
    redis-benchmark -h "$SRC_IP" -t set -n 100000000 -r "${WRITE_RANGE:-$FILL_N}" -d "$FILL_SIZE" -c 4 -q >/dev/null 2>&1 &
    WPID=$!
}
stop_write_load() { [[ -n "$WPID" ]] && kill "$WPID" 2>/dev/null; WPID=""; }

ts() { cat "$RESULT_DIR/src_$1.ts" 2>/dev/null; }

for ((r = 1; r <= N; r++)); do
    log "===== $V rp=$RP load=$LOAD write=$WRITE 第 $r/$N 次 ====="

    # 1. destination 接收端（背景），等它 listen
    #    上一次留下的 criu swrk / runc restore 可能還佔著 port（繼承了 listen socket），
    #    先全部清掉並等 port 釋放，否則會誤判「已 listen」或新 server bind 失敗
    rssh "sudo pkill -f '[d]st_start_server.sh'; sudo pkill -9 -f '[c]riu xfer-server|[c]riu page-server|[r]unc restore|[c]riu swrk'; true"
    for ((w = 0; w < 50; w++)); do
        rssh "ss -ltn | grep -q ':$DST_PORT '" || break
        sleep 0.2
    done
    rssh "rm -f /tmp/dst_run.log"
    rssh_bg "cd ~/b_scripts && nohup sudo ./dst_start_server.sh > /tmp/dst_run.log 2>&1 < /dev/null &"
    READY=0
    for ((w = 0; w < 100; w++)); do
        rssh "grep -q -e '啟動 xfer-server' -e '第 1 輪' /tmp/dst_run.log 2>/dev/null && ss -ltn | grep -q ':$DST_PORT '" && { READY=1; break; }
        rssh "grep -q -e '錯誤' -e 'Error' /tmp/dst_run.log 2>/dev/null" && break
        sleep 0.2
    done
    ((READY)) || { log "destination 沒有 listen，看 /tmp/dst_run.log"; rssh "tail -20 /tmp/dst_run.log"; exit 1; }

    # 2. source 重啟 redis 並寫資料
    ( cd "$SRC_BUNDLE_DIR" && "$RUNC_BIN" delete -f "$CNAME" >/dev/null 2>&1; "$RUNC_BIN" run -d "$CNAME" ) || { log "source redis 啟動失敗"; exit 1; }
    until redis-cli ping >/dev/null 2>&1; do sleep 0.1; done
    load_data "$r"
    DB_SRC=$(redis-cli dbsize)
    log "source dbsize=$DB_SRC"

    # 3. destination 記憶體取樣
    rssh_bg "rm -f /tmp/mem.txt; nohup bash -c 'while true; do free -m | awk \"NR==2{print \\\$3}\"; sleep 0.2; done' > /tmp/mem.txt 2>&1 < /dev/null &"
    sleep 0.5
    MEM_BASE=$(rssh "head -1 /tmp/mem.txt")

    # 4. 背景寫入負載
    start_write_load

    # 5. 遷移
    rm -f "$RESULT_DIR"/*.ts
    OUT=$("$HERE/src_migrate.sh" 2>&1 | tee /dev/stderr)
    stop_write_load
    DT=$(grep -o 'downtime=[0-9.]*' <<<"$OUT" | cut -d= -f2)
    P1=$(echo "$(ts predump_1_end) - $(ts predump_1_begin)" | bc -l 2>/dev/null)
    FD=$(echo "$(ts final_dump_end) - $(ts downtime_begin)" | bc -l 2>/dev/null)

    # 6. 驗證
    sleep 1
    HELLO=$(redis-cli -h "$DST_IP" get hello 2>/dev/null)
    DB_DST=$(redis-cli -h "$DST_IP" dbsize 2>/dev/null)
    [[ "$HELLO" == "$V-run$r" ]] && OK=1 || OK=0
    rssh "pkill -f '[f]ree -m' ; true"
    MEM_PEAK=$(rssh "sort -n /tmp/mem.txt | tail -1")

    printf "%s,%s,%s,%s,%s,%d,%s,%.3f,%.3f,%s,%s,%d,%s,%s\n" \
        "$(date +%F_%T)" "$V" "$RP" "$LOAD" "$WRITE" "$r" "${DT:-NA}" "${P1:-0}" "${FD:-0}" \
        "$DB_SRC" "${DB_DST:-NA}" "$OK" "$MEM_BASE" "$MEM_PEAK" >> "$CSV"
    log "downtime=${DT:-失敗} hello_ok=$OK dbsize src/dst=$DB_SRC/${DB_DST:-NA} dst記憶體 ${MEM_BASE}→${MEM_PEAK} MB"

    if [[ -z "$DT" || "$OK" != 1 ]]; then
        log "這次失敗，停止。destination log：/tmp/dst_run.log、$WORK_DIR/"
        exit 1
    fi
    # 等 destination 腳本結束再進下一輪（遷移過來的 redis 由下一輪的 dst_start_server.sh 清理）
    for ((w = 0; w < 300; w++)); do rssh "pgrep -f '[d]st_start_server.sh' >/dev/null" || break; sleep 0.2; done
done

log "完成。結果：$CSV"
{ column -s, -t || cat; } < "$CSV" | tail -n $((N + 1))
