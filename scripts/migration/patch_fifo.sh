#!/usr/bin/env bash
# ============================================================================
# patch_fifo.sh — 修 PCLive restore 端偶發的 "Reading from pipe failed"
#
# 【原因】cr-service.c 的 __wait_for_go_signal 每輪 open FIFO → read → close。
#   若 reader 重新 open 時上一輪的 writer（xfer-server）還沒 close，open 會立即成功，
#   接著 writer close → read 回 0（EOF）→ 被當成錯誤，整個 restore 失敗。
#   ROUND_GAP 只能降低機率，無法消除（12/01 1GB 測試第 5 輪仍發生）。
# 【修法】read 回 0 時視為「舊 writer 剛關閉」，重新 open 再讀（最多約 10 秒）。
#
# 【用法】Destination 上：sudo ./patch_fifo.sh   （會重編 pc_live 的 criu 並安裝）
# ============================================================================
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "請用 sudo 執行"; exit 1; }
U="${SUDO_USER:-root}"
SRC="$(getent passwd "$U" | cut -d: -f6)/PCLive/${1:-pc_live}/criu"
F="$SRC/criu/cr-service.c"
[[ -f "$F" ]] || { echo "找不到 $F"; exit 1; }

if grep -q "PATCH_FIFO_RETRY" "$F"; then
    echo "已套用過，跳過修改"
else
    cp "$F" "$F.orig"
    perl -0pi -e 's{    if \(read \(fd, buf, 2\) != 2\) \{\r?\n\s*pr_perror \("Error: Reading from pipe failed!!!\\n"\);\r?\n\s*ret = -1;\r?\n\s*\}\r?\n\s*close \(fd\);\r?\n\s*return ret;}{    /* PATCH_FIFO_RETRY: read()==0 表示上一輪 writer 剛關閉，重開再讀 */\n    for (int tries = 0; tries < 10000; tries++) {\n        ssize_t n = read (fd, buf, 2);\n        if (n == 2) { close (fd); return 0; }\n        close (fd);\n        if (n != 0) break;\n        usleep (1000);\n        fd = open (PRESTORE_PIPE_XFER_TO_CRIU, O_RDONLY);\n        if (fd < 0) { pr_perror ("Error: fifo pipe reopen failed!!!\\n"); return -1; }\n    }\n    pr_perror ("Error: Reading from pipe failed!!!\\n");\n    ret = -1;\n    return ret;}' "$F"
    grep -q "PATCH_FIFO_RETRY" "$F" || { echo "替換失敗（原始碼與預期不同），已保留 $F.orig"; exit 1; }
    echo "已修改 $F"
fi

cd "$SRC"
sudo -u "$U" make -j"$(nproc)" criu >/dev/null
install -m755 "$SRC/criu/criu" /usr/local/sbin/criu
echo "重編並安裝完成："; /usr/local/sbin/criu --version | head -1
