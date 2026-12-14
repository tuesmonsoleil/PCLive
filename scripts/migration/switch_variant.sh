#!/usr/bin/env bash
# ============================================================================
# switch_variant.sh — 切換 baseline / pclive / pclive_g（兩台 VM 都要執行）
#
# 【為什麼需要】
#   runc 會忽略 --criu、一律從 PATH 找 criu；PCLive 的 xfer-server 也寫死呼叫
#   /usr/local/sbin/runc。所以換版本 = 把 /usr/local/sbin/{runc,criu} 換成該版，
#   並改 config.env 的 VARIANT。
#
# 【用法】  sudo ./switch_variant.sh baseline|pclive|pclive_g
#   換完後 source 上的 container 要用新版 runc 重新啟動：
#     cd /srv/pclive/rootfs && sudo runc delete -f redis; sudo runc run -d redis
# ============================================================================
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "請用 sudo 執行"; exit 1; }

V="${1:-}"
case "$V" in
    baseline) VDIR=baseline ;;
    pclive)   VDIR=pc_live ;;
    pclive_g) VDIR=pc_live_g ;;
    *) echo "用法：sudo $0 baseline|pclive|pclive_g"; exit 1 ;;
esac

ROOT="$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)/PCLive/$VDIR"
for b in "$ROOT/runc/runc" "$ROOT/criu/criu/criu"; do
    [[ -x "$b" ]] || { echo "找不到 $b"; exit 1; }
done

install -m755 "$ROOT/runc/runc"      /usr/local/sbin/runc
install -m755 "$ROOT/criu/criu/criu" /usr/local/sbin/criu
sed -i "s/^VARIANT=.*/VARIANT=$V/" "$(dirname "$0")/config.env"

echo "已切換到 $V"
grep '^VARIANT=' "$(dirname "$0")/config.env"
/usr/local/sbin/criu --version | head -1
