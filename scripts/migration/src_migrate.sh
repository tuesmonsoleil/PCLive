#!/usr/bin/env bash
# ============================================================================
# src_migrate.sh — 在 SOURCE 機器上執行，驅動整個 pre-copy 遷移
#
# 【這支腳本做什麼】
#   container 在 source 持續運作的同時，分 ITERATIONS 輪把狀態送到 destination：
#     第 1 輪        ：送完整記憶體
#     第 2…N-1 輪    ：只送上一輪之後被改過的頁（dirty pages）
#     第 N 輪（final）：停掉 container，送最後的 dirty pages 與其餘狀態
#   並在關鍵點記錄時間戳，之後算 downtime 與 restore time。
#
# 【原理：為什麼 pre-copy 能縮短 downtime】
#   container 在前 N-1 輪仍在服務，只有最後一輪才停機，所以 downtime 取決於
#   最後一輪的資料量（由應用的寫入量決定），而不是整個 container 的大小。
#
# 【原理：PCLive 相對 CRIU 改了什麼】
#   原版 CRIU 只在 destination 收完最後一輪才開始重建，downtime 因此包含
#   「dump+傳輸」與「restore」兩段。PCLive 讓 destination 在前面各輪就先重建，
#   所以 source 這邊的流程幾乎一樣，差別在於：
#     1. 改用 `--xfer-server` 而非 `--page-server`；
#     2. pre-dump 時要用 `--dump-info` 多送重建所需的 metadata
#        （process tree、cgroup、address space layout、file info… 論文 §3.3.1）；
#     3. destination 端用 --rp 決定什麼時候開始重建。
#
# 【時間戳定義（沿用論文 §5.2）】
#   downtime     = (final dump 開始) → (destination container 可服務)
#   restore time = (destination 收完最後一個 byte) → (container 可服務)
#
# 【用法】
#       source ./config.env && sudo -E ./src_migrate.sh
#   前提：container 已在 source 跑起來，且 dst_start_server.sh 已在 destination 啟動。
#
# 【狀態】骨架，尚未實測。標 TODO(B) 的地方需要對照實際行為修正。
# ============================================================================
set -euo pipefail
source "$(dirname "$0")/config.env"

[[ $EUID -eq 0 ]] || { echo "請用 root 執行"; exit 1; }
[[ -x "$RUNC_BIN" ]] || { echo "找不到 runc：$RUNC_BIN"; exit 1; }
[[ -x "$CRIU_BIN" ]] || { echo "找不到 criu：$CRIU_BIN"; exit 1; }
# 這版 runc 會忽略 --criu，一律從 PATH 找 criu → 確認 /usr/local/sbin/criu 是本次 VARIANT 的版本
cmp -s /usr/local/sbin/criu "$CRIU_BIN" || { echo "請先執行：sudo install -m755 $CRIU_BIN /usr/local/sbin/criu"; exit 1; }
RUNC=("$RUNC_BIN")

mkdir -p "$SRC_IMG_DIR" "$WORK_DIR" "$RESULT_DIR"
rm -rf "${SRC_IMG_DIR:?}"/*

# 取得高精度時間（秒.奈秒）。source 與 destination 的時鐘必須同步（見腳本最下方備註）。
now() { date +%s.%N; }

# 把時間戳寫到檔案，同時印出來
stamp() {
    local name="$1"
    local t; t=$(now)
    echo "$t" > "$RESULT_DIR/src_${name}.ts"
    echo "[src] $name = $t"
}

# ----------------------------------------------------------------------------
# 每輪 dump 統計（給 D 的 Adaptive-k 用）
#   runc 會讓 criu 讀 /etc/criu/runc.conf（runc libcontainer/criu_linux.go:168），
#   在裡面放 display-stats，criu 每輪結束就把統計印進 $WORK_DIR/dump.log。
#   dump.log 每輪會被覆蓋，所以每輪結束立刻複製並解析。
#   輸出：$RESULT_DIR/predump_stats.csv（一輪一列）、$RESULT_DIR/rounds/<run>/dump_<i>.log
# ----------------------------------------------------------------------------
mkdir -p /etc/criu
grep -qx display-stats /etc/criu/runc.conf 2>/dev/null || echo display-stats >> /etc/criu/runc.conf
STATS_CSV="$RESULT_DIR/predump_stats.csv"
[[ -f "$STATS_CSV" ]] || echo "run_id,variant,rp,round,round_s,sent_kb,pages_scanned,pages_skipped_parent,pages_written,frozen_us,memdump_us,memwrite_us" > "$STATS_CSV"
RUN_ID=$(date +%Y%m%d_%H%M%S)
ROUND_DIR="$RESULT_DIR/rounds/$RUN_ID"
mkdir -p "$ROUND_DIR"
round_stats() {   # $1=輪數 $2=開始時間戳名 $3=結束時間戳名
    local i="$1" L="$ROUND_DIR/dump_$1.log"
    cp "$WORK_DIR/dump.log" "$L" 2>/dev/null || return 0
    num() { grep -o "$1: [0-9]*" "$L" | tail -1 | awk '{print $NF}' || true; }
    local dur sent
    dur=$(echo "$(cat "$RESULT_DIR/src_$3.ts") - $(cat "$RESULT_DIR/src_$2.ts")" | bc -l) || true
    sent=$(grep -o 'Sent [0-9]* (KB)' "$L" | tail -1 | awk '{print $2}') || true
    printf "%s,%s,%s,%s,%.3f,%s,%s,%s,%s,%s,%s,%s\n" "$RUN_ID" "$VARIANT" "$RP" "$i" "$dur" \
        "${sent:-NA}" "$(num 'Memory pages scanned')" "$(num 'Memory pages skipped from parent')" \
        "$(num 'Memory pages written')" "$(num 'Frozen time')" "$(num 'Memory dump time')" \
        "$(num 'Memory write time')" >> "$STATS_CSV"
}

# ----------------------------------------------------------------------------
# 共用旗標
#   --tcp-established : container 有 TCP 連線（Redis client）時要保留連線狀態
#   --leave-running   : pre-dump 之後 container 繼續跑（final dump 不加）
#   --auto-dedup      : 釋放舊輪重複的頁，省記憶體
# ----------------------------------------------------------------------------
COMMON=(--tcp-established --auto-dedup --work-path "$WORK_DIR")

# ----------------------------------------------------------------------------
# PCLive 專用：每輪 pre-dump 要額外送哪些「重建所需」的資訊
#   論文 §3.3.1：記憶體重建需要 process tree + namespace、address space layout、
#   file info（用來還原 file-mapped 記憶體區）。
#   TODO(B)：下面這份清單是依旗標名稱與論文推測的，請對照 criu/cr-dump.c 中
#            cr_dinfo_bitmap 的使用處確認「pre-dump 最少需要哪些」，
#            以及 final dump 是否預設送全部（論文 §4.4：final 送所有 sub-system）。
# ----------------------------------------------------------------------------
# 實測：少了 mountpoints，destination 的 prestore 會報
#   "No mountpoints-12.img image" → "mnt: No root found for tree"
#   少了 other-ns → "No utsns-11.img image" → "Unexpected EOF on (empty-image)"
#   （論文 §3.3.1：重建記憶體前要先建好 process tree 與 namespace）
#   可用值見 pc_live/criu/criu/crtools.c:439-458
DUMP_INFO=(pstree mm pages_and_map files fdinfo ids cgroup mountpoints other-ns fs)

# ----------------------------------------------------------------------------
# 依 VARIANT 決定「送資料」的旗標
# ----------------------------------------------------------------------------
case "$VARIANT" in
    baseline)
        # 標準 CRIU：連到 destination 的 page-server
        XFER=(--page-server "$DST_IP:$DST_PORT")
        EXTRA_PRE=()
        ;;
    pclive|pclive_g)
        # PCLive：連到 xfer-server，pre-dump 時多帶 --dump-info
        XFER=(--xfer-server "$DST_IP:$DST_PORT")
        EXTRA_PRE=()
        for i in "${DUMP_INFO[@]}"; do EXTRA_PRE+=(--dump-info "$i"); done
        ;;
    *) echo "未知的 VARIANT：$VARIANT"; exit 1 ;;
esac

# ----------------------------------------------------------------------------
# 步驟 1：pre-dump 迴圈（第 1 … N-1 輪）
#   - 第 1 輪：沒有 parent，送完整記憶體。
#   - 第 i 輪(i>=2)：用 --parent-path 指向上一輪的 image，CRIU 靠 kernel 的
#     soft-dirty 追蹤只送「這輪被改過的頁」。
#   - --parent-path 必須是「相對於 --image-path」的路徑（runc checkpoint.go:103），
#     所以第 i 輪用 ../(i-1)。
#   - 每輪 container 會被短暫凍結（論文量到 CRIU 約 140ms、PCLive 約 300ms），
#     用來注入 parasite code 建立傳輸 pipe；這段不算 downtime 的主要來源。
# ----------------------------------------------------------------------------
stamp "migration_begin"

for ((i = 1; i < ITERATIONS; i++)); do
    IMG="$SRC_IMG_DIR/$i"
    mkdir -p "$IMG"

    ARGS=(checkpoint --pre-dump --leave-running
          --image-path "$IMG"
          "${COMMON[@]}" "${XFER[@]}" "${EXTRA_PRE[@]}")

    # 第 2 輪起指定 parent
    if ((i > 1)); then
        ARGS+=(--parent-path "../$((i - 1))")
    fi

    stamp "predump_${i}_begin"
    "${RUNC[@]}" "${ARGS[@]}" "$CNAME"
    stamp "predump_${i}_end"
    round_stats "$i" "predump_${i}_begin" "predump_${i}_end" || true

    # 每輪之間留間隔：destination 的 prestore 與 xfer-server 用 FIFO
    # (/tmp/prestore_pipe_xfer_to_criu) 傳「下一輪可以開始」訊號，沒有排隊機制。
    # 輪與輪太接近（閒置的 redis 每輪只要幾 ms）時訊號會撞在一起，
    # prestore 讀到 EOF → "Reading from pipe failed"。間隔不算進 downtime。
    sleep "${ROUND_GAP:-2}"

    # TODO(B)（優化：Adaptive-k 的接入點，D 負責）：
    #   在這裡讀取本輪實際傳出的 dirty 頁數（可從 criu log 或 --display-stats 取得），
    #   算出 dirty 比例，據此決定 destination 的 RP。注意 RP 是 xfer-server 啟動時
    #   就固定的參數，所以「動態決定」需要 (a) 先用前幾輪統計預估再啟動 server，
    #   或 (b) 改 xfer-server 協定。先做 (a)：跑一次 profiling 取得 dirty rate，
    #   再填入 config.env 的 RP。
    #   另一個可在此實作的點：dirty 量不再下降就提前進入 final（自適應輪數）。
done

# ----------------------------------------------------------------------------
# 步驟 2：final dump（第 N 輪）
#   - 不加 --pre-dump、不加 --leave-running → container 在 source 被停掉，
#     downtime 從這裡開始計。
#   - final 會送：最後一批 dirty 頁 + 其餘所有 sub-system 狀態（threads、檔案…）。
#   - PCLive 不需 --dump-info：論文 §4.4 說 final 一律送全部。TODO(B) 確認。
#   - destination 的 xfer-server 收完後會自行完成 restore。
# ----------------------------------------------------------------------------
IMG="$SRC_IMG_DIR/$ITERATIONS"
mkdir -p "$IMG"

stamp "downtime_begin"                     # ← downtime 起點（論文：第 5 輪開始）
"${RUNC[@]}" checkpoint \
    --image-path "$IMG" \
    --parent-path "../$((ITERATIONS - 1))" \
    "${COMMON[@]}" "${XFER[@]}" \
    "$CNAME"
stamp "final_dump_end"                     # final dump 與傳輸結束（source 端視角）

# baseline：page-server 只收記憶體頁，其餘 image（process tree、檔案…）
# 留在 source 本地，要另外傳（論文 §2.2 用 scp）。用一般使用者的 ssh key 傳，
# 需先設好免密碼登入：ssh-keygen && ssh-copy-id $SUDO_USER@$DST_IP
if [[ "$VARIANT" == baseline ]]; then
    U="${SUDO_USER:?請用 sudo 執行}"
    chmod -R a+rX "$IMG"
    sudo -u "$U" rsync -a -e "ssh -o BatchMode=yes" "$IMG"/ "$U@$DST_IP:/var/tmp/pclive_stage/"
    sudo -u "$U" ssh -o BatchMode=yes "$U@$DST_IP" touch /var/tmp/pclive_stage/.done
    stamp "images_sent"
fi

# ----------------------------------------------------------------------------
# 步驟 3：等 destination 的 container 可以服務，記錄 downtime 終點
#   論文定義：「container is live and running at the destination」。
#   最準的做法是從 client 角度輪詢服務埠，而不是看 xfer-server 結束。
#   TODO(B)：把下面的 redis-cli 換成你的探測方式；探測本身要夠快（每 10ms 一次）。
# ----------------------------------------------------------------------------
echo "[src] 等待 destination 服務恢復…"
until redis-cli -h "$DST_IP" -p 6379 ping >/dev/null 2>&1; do
    sleep 0.01
done
stamp "service_up"                          # ← downtime 終點
round_stats "$ITERATIONS" downtime_begin final_dump_end || true   # 放在 service_up 之後，不影響 downtime 量測

# ----------------------------------------------------------------------------
# 步驟 4：算結果
#   downtime     = service_up - downtime_begin
#   restore time = service_up - (destination 收完最後一個 byte)
#                  後者需要 destination 端記錄 → 見 dst_start_server.sh 的 TODO，
#                  或從 xfer-server 的 -v4 log 讀最後一輪 "completed (timestamp: ...)"
#                  （page-xfer.c:2007 會印出每輪結束的時間戳）。
# ----------------------------------------------------------------------------
T_BEGIN=$(cat "$RESULT_DIR/src_downtime_begin.ts")
T_UP=$(cat "$RESULT_DIR/src_service_up.ts")
DOWNTIME=$(echo "$T_UP - $T_BEGIN" | bc -l) || true

printf "%s,%s,%s,%s,%.3f\n" "$VARIANT" "$ITERATIONS" "$RP" "$PRESTORE" "$DOWNTIME" \
    >> "$RESULT_DIR/summary.csv"
echo "[src] variant=$VARIANT iterations=$ITERATIONS rp=$RP downtime=${DOWNTIME}s"

# ============================================================================
# 備註
# 1. 時鐘同步：兩台機器要用 chrony 或 ntp 同步，否則跨機器的時間差沒意義。
#    若在同一台機器用兩個 VM 或 netns，時鐘天然一致。
# 2. 重複實驗：每組設定要重跑 ≥5 次（論文做法）。每次前要：
#      (a) 在 source 重新啟動 container 並預熱負載（YCSB load）
#      (b) 在 destination 清掉 image、重新啟動 server（dst_start_server.sh 會清）
#    建議外面再包一層 run_experiment.sh 做迴圈（C 負責）。
# 3. 失敗時：xfer-server 若卡住，先看 $WORK_DIR 下的 log（-v4）。
#    常見原因：兩邊 criu 版本不一致、tcp-established 需要的 kernel 設定、
#    bundle 路徑兩台不同、destination 的 tmpfs 太小。
# ============================================================================
