#!/usr/bin/env bash
# ============================================================================
# setup_bundle.sh — 在 SOURCE 上執行一次：建立 Redis container 的 OCI bundle
#
# 【為什麼需要】
#   原始 VM 映像中 /srv/pclive/rootfs 只有測試檔，沒有 container。runc 需要一個
#   "bundle" 目錄：config.json（container 設定）+ rootfs/（container 的檔案系統）。
#   我們直接把 NFS 匯出的 /srv/pclive/rootfs 當 bundle 目錄，
#   Destination 掛載到 /mnt/pclive/rootfs 後就看得到同一份（config.env 不用改）。
#
# 【做什麼】
#   1. 下載 Alpine minirootfs（約 3MB）當 container 的檔案系統
#   2. chroot 進去用 apk 裝 redis
#   3. 用 PCLive 的 runc 產生 config.json，改成：
#        - 執行 redis-server（不需要 terminal）
#        - 使用 host 網路（沒有獨立 network namespace），讓別台機器連得到 6379
#        - rootfs 可寫（redis 會寫 dump 檔）
#
# 【用法】  sudo ./setup_bundle.sh
# ============================================================================
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "請用 sudo 執行"; exit 1; }

BUNDLE=/srv/pclive/rootfs
RUNC="$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)/PCLive/pc_live/runc/runc"
ALPINE_VER=3.19.1
ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/v3.19/releases/x86_64/alpine-minirootfs-${ALPINE_VER}-x86_64.tar.gz"

# 0) 清掉原有的測試檔，避免混淆
rm -f "$BUNDLE/test.txt" "$BUNDLE/destination-test.txt"

# 1) container 的檔案系統
if [[ ! -x "$BUNDLE/rootfs/bin/busybox" ]]; then
    mkdir -p "$BUNDLE/rootfs"
    echo "[1] 下載 Alpine rootfs"
    curl -fL "$ALPINE_URL" | tar -xz -C "$BUNDLE/rootfs"
fi

# 2) 在 rootfs 裡裝 redis（chroot 需要 DNS，暫時借用 host 的 resolv.conf）
echo "[2] 安裝 redis 到 rootfs"
cp /etc/resolv.conf "$BUNDLE/rootfs/etc/resolv.conf"
chroot "$BUNDLE/rootfs" /sbin/apk add --no-cache redis

# 3) config.json
echo "[3] 產生 config.json"
cd "$BUNDLE"
rm -f config.json
"$RUNC" spec
python3 - <<'EOF'
import json
c = json.load(open("config.json"))
c["process"]["terminal"] = False
# 只聽 6379；關閉 protected-mode 讓別台連；不存檔避免 rootfs 寫入干擾量測
# stdin/stdout/stderr 改接 container 自己的 /dev/null：
#   不這樣做的話 redis 會繼承 host 的 SSH 終端機（/dev/pts/N），
#   CRIU dump 時找不到它的 mount → "Can't lookup mount ... /dev/pts/1"
c["process"]["args"] = ["/bin/sh", "-c",
    "exec /usr/bin/redis-server --bind 0.0.0.0 --protected-mode no "
    "--save '' --appendonly no </dev/null >/dev/null 2>&1"]
c["root"]["readonly"] = False
# 拿掉 network namespace → container 用 host 網路
c["linux"]["namespaces"] = [n for n in c["linux"]["namespaces"] if n["type"] != "network"]
json.dump(c, open("config.json", "w"), indent=2)
EOF

# 4) 備份（放在 NFS 匯出目錄之外）。rootfs 若被誤刪，可用下面指令還原：
#    sudo tar -xzf /srv/pclive/bundle-backup.tar.gz -C /srv/pclive/rootfs
tar -czf /srv/pclive/bundle-backup.tar.gz -C "$BUNDLE" config.json rootfs

echo "完成：$BUNDLE（備份：/srv/pclive/bundle-backup.tar.gz）"
ls -la "$BUNDLE"
