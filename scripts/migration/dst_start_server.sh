#!/usr/bin/env bash
# ============================================================================
# dst_start_server.sh — 在 DESTINATION 機器上執行，先於 source 的遷移腳本啟動
#
# 【這支腳本做什麼】
#   啟動接收端，等 source 一輪一輪把 container 狀態送過來，最後把 container
#   在這台機器上還原並恢復服務。
#
# 【原理】
#   baseline（原版 CRIU）：
#       用 `criu page-server` 收記憶體頁；其他狀態（process tree、檔案…）只在
#       最後一輪才送。直到最後一個 byte 收完才開始 restore（one-shot restore），
#       restore 時要把第 N 輪倒著處理到第 1 輪，時間全部算進 downtime。
#
#   PCLive / PCLiveG：
#       用新增的 `criu xfer-server`。它每輪都會收：記憶體頁 + 重建所需的
#       process tree / address space layout 等 metadata，並在第 RP 輪之後
#       自己 fork 出 `runc restore`（page-xfer.c: __start_prestore_direct），
#       讓 destination 一邊收、一邊用 PCLive Agent 增量重建 container。
#       最後一輪只需套用最後一輪的變更，restore 時間因此大幅縮短。
#       所以 destination 端「不需要」自己再呼叫 runc restore。
#
# 【用法】
#       source ./config.env && sudo -E ./dst_start_server.sh
# ============================================================================
set -euo pipefail

# 載入共用設定（若已 source 過則不影響）
source "$(dirname "$0")/config.env"

# ----------------------------------------------------------------------------
# 步驟 0：環境檢查（缺東西就提早失敗，比跑到一半才錯好除錯）
# ----------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || { echo "請用 root 執行（criu 需要）"; exit 1; }
[[ -x "$CRIU_BIN" ]] || { echo "找不到 criu：$CRIU_BIN"; exit 1; }
[[ -d "$DST_BUNDLE_DIR" ]] || { echo "找不到 bundle：$DST_BUNDLE_DIR（NFS 掛上了嗎？）"; exit 1; }
mountpoint -q /mnt/pclive/rootfs || echo "[警告] /mnt/pclive/rootfs 不是掛載點，NFS 可能沒掛"

# xfer-server 會呼叫寫死的 /usr/local/sbin/runc（page-xfer.c:2260）。
# 若它不是本次 VARIANT 的 runc，restore 會用錯版本 → 直接比對檔案內容。
if true; then   # baseline 的 runc restore 也從 PATH 找 criu，三版都要檢查
    if ! cmp -s /usr/local/sbin/runc "$RUNC_BIN"; then
        echo "[錯誤] /usr/local/sbin/runc 與 $RUNC_BIN 不同。請先執行："
        echo "       sudo install -m755 $RUNC_BIN /usr/local/sbin/runc"
        exit 1
    fi
    # 被 fork 出來的 runc restore 沒有 --criu 參數，會從 PATH 找 criu
    if ! cmp -s /usr/local/sbin/criu "$CRIU_BIN"; then
        echo "[錯誤] /usr/local/sbin/criu 與 $CRIU_BIN 不同。請先執行："
        echo "       sudo install -m755 $CRIU_BIN /usr/local/sbin/criu"
        exit 1
    fi
fi

# ----------------------------------------------------------------------------
# 清理上一次失敗留下的殘留（★ 重要：避免刪到 NFS 上的 rootfs）
#   失敗的 runc restore 會留下 /run/runc/<name>/criu-root 這個「NFS rootfs 的掛載」。
#   若此時執行 `runc delete`，runc 會遞迴刪除 /run/runc/<name>，
#   穿過掛載點把 Source 上的整個 rootfs 刪光（實測發生過）。
#   所以一定要「先卸載、再刪」。
# ----------------------------------------------------------------------------
pkill -f "criu xfer-server" 2>/dev/null || true
pkill -f "runc restore" 2>/dev/null || true
pkill -f "criu swrk" 2>/dev/null || true      # runc 死掉後會留下孤兒 swrk
sleep 0.5
# 卡在 futex 等待的 restore 不理 SIGTERM（pclive_g 失敗後實測），補 SIGKILL
pkill -9 -f "criu xfer-server|runc restore|criu swrk" 2>/dev/null || true
sleep 0.5
rm -f /tmp/prestore_pipe_xfer_to_criu          # 上次留下的 FIFO（cr-service.c:887）
# criu-root 掛載點路徑不固定，全部卸載
grep criu-root /proc/mounts | awk '{print $2}' | sort -r | xargs -r -n1 umount -l || true
if grep -q criu-root /proc/mounts; then
    echo "[錯誤] criu-root 仍掛載，為避免 runc delete 刪到 NFS rootfs，停止"; exit 1
fi
grep -o "$WORK_DIR/\.criu\.cgyard\.[^ ]*" /proc/mounts | sort -r | xargs -r -n1 umount -l 2>/dev/null || true
"$RUNC_BIN" delete -f "$CNAME" 2>/dev/null || true

mkdir -p "$DST_IMG_DIR" "$WORK_DIR" "$RESULT_DIR"

# restore 時把「已建立的 TCP 連線」直接關閉（criu --tcp-close，sk-tcp.c:504）。
#   遷移期間若有 client 連到 source 的 10.0.50.3:6379，destination 沒有這個 IP，
#   原樣還原會失敗："Can't bind inet socket back: Cannot assign requested address"。
#   關閉後 client 會重新連到 destination（同一般 live migration 換 IP 的情況）。
#   runc 讓 criu 讀 /etc/criu/runc.conf（runc criu_linux.go:168），xfer-server fork 的 restore 也一樣。
mkdir -p /etc/criu
grep -qx tcp-close /etc/criu/runc.conf 2>/dev/null || echo tcp-close >> /etc/criu/runc.conf

# ----------------------------------------------------------------------------
# 步驟 1：準備 image 目錄
#   論文 §2.2：destination 用 tmpfs 存 pre-dump 狀態以避免 disk I/O。
#   這裡若尚未掛載就掛一個 tmpfs（大小視 container 記憶體調整，需 >= 容器大小）。
# ----------------------------------------------------------------------------
if ! mountpoint -q "$DST_IMG_DIR"; then
    mount -t tmpfs -o size=${DST_TMPFS_SIZE} tmpfs "$DST_IMG_DIR"
fi
# 清掉上一次實驗的殘留，避免舊 image 混進這次的重建
rm -rf "${DST_IMG_DIR:?}"/*

LOG="$WORK_DIR/dst_${VARIANT}.log"

# ----------------------------------------------------------------------------
# 步驟 2：依版本啟動接收端
# ----------------------------------------------------------------------------
case "$VARIANT" in

baseline)
    # 原版 CRIU（one-shot restore，論文 §2.2）：
    #   1. 每一輪啟動一次 page-server（處理完一個連線就結束），只收「記憶體頁」，
    #      存到 $DST_IMG_DIR/<輪數>/；第 i 輪的 parent 指向 ../(i-1)，
    #      --auto-dedup 會把舊輪重複的頁打洞釋放（論文 §2.2.1）。
    #   2. 其餘狀態（process tree、檔案、namespace…）只在 final dump 後由 source
    #      用 rsync 傳到 $STAGE，傳完放一個 .done 標記。
    #   3. 收到 .done 才開始 runc restore → 整段 restore 都算進 downtime。
    STAGE=/var/tmp/pclive_stage
    rm -rf "$STAGE"; mkdir -p "$STAGE"
    chown "${SUDO_USER:-root}" "$STAGE"      # source 以一般使用者 rsync 進來
    date +%s.%N > "$RESULT_DIR/dst_server_start.ts"

    for ((i = 1; i <= ITERATIONS; i++)); do
        mkdir -p "$DST_IMG_DIR/$i"
        if ((i > 1)); then ln -sfn "../$((i - 1))" "$DST_IMG_DIR/$i/parent"; fi
        echo "[dst] 第 $i 輪 page-server，port=$DST_PORT"
        "$CRIU_BIN" page-server -D "$DST_IMG_DIR/$i" \
            --address 0.0.0.0 --port "$DST_PORT" \
            --auto-dedup -v4 -o "$WORK_DIR/dst_baseline_ps$i.log"
    done

    echo "[dst] 記憶體頁收完，等 source 傳其餘 image…"
    until [[ -f "$STAGE/.done" ]]; do sleep 0.01; done
    # 時間戳 t_last_byte：收完最後一個 byte（restore time 的起點）
    date +%s.%N > "$RESULT_DIR/dst_last_byte.ts"

    rm -f "$STAGE/.done" "$STAGE/parent"     # parent 連結上面已建好，避免 cp 蓋到目錄
    cp -a "$STAGE"/. "$DST_IMG_DIR/$ITERATIONS/"

    echo "[dst] runc restore"
    "$RUNC_BIN" restore -d \
        --bundle "$DST_BUNDLE_DIR" \
        --image-path "$DST_IMG_DIR/$ITERATIONS" \
        --work-path "$WORK_DIR" \
        --tcp-established "$CNAME"
    date +%s.%N > "$RESULT_DIR/dst_restore_done.ts"
    ;;

pclive|pclive_g)
    # 組出 xfer-server 的參數。
    #   --iterations : 總輪數，server 會迴圈接受 ITERATIONS 次連線（每輪一次，
    #                  page-xfer.c 第 2456 行附近），收完最後一輪後結束。
    #   --rp         : 第幾輪開始 pipelined restore（delayed restoration 的 k）。
    #   -B / -C      : bundle 與 container 名稱，xfer-server 會拿它們去呼叫
    #                  `runc restore --bundle <B> ... <C>`。
    #   -D           : image 根目錄；server 會在底下自動建 1/ 2/ ... N/ 每輪一個資料夾，
    #                  第 i 輪的 parent 指向 ../(i-1)/（page-xfer.c: setup_images_dir）。
    ARGS=(xfer-server
          -D "$DST_IMG_DIR"
          --address 0.0.0.0 --port "$DST_PORT"
          --iterations "$ITERATIONS"
          --rp "$RP"
          -B "$DST_BUNDLE_DIR" -C "$CNAME"
          --work-dir "$WORK_DIR"   # criu 的 -W；xfer-server 會把它當 runc restore 的 --work-path（page-xfer.c:2212）
          -v4 -o "$LOG")

    # PRESTORE=0 時加 --no-prestore，等於只收資料、最後才一次 restore（對照組）。
    # 此時 -B / -C 不是必須的（crtools.c:312 的檢查只在啟用 prestore 時要求）。
    if [[ "$PRESTORE" -eq 0 ]]; then
        ARGS+=(--no-prestore)
    fi

    echo "[dst] 啟動 xfer-server：${ARGS[*]}"
    # 時間戳 t_server_start：server 啟動時間，只用來確認 log 對時
    date +%s.%N > "$RESULT_DIR/dst_server_start.ts"

    "$CRIU_BIN" "${ARGS[@]}"

    # 走到這裡表示 xfer-server 已收完所有輪並啟動了 restore。
    # 時間戳 t_restore_done：container 在 destination 恢復的時間。
    # TODO(B)：xfer-server 結束 ≠ container 已可服務。請改成輪詢 container 的服務埠
    #          （例如 redis-cli -p 6379 ping 成功）後才記錄時間，這才是論文定義的
    #          「container is live and running」。
    date +%s.%N > "$RESULT_DIR/dst_restore_done.ts"
    ;;

*)
    echo "未知的 VARIANT：$VARIANT"; exit 1 ;;
esac

echo "[dst] 完成。log：$LOG"
