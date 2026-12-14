# 環境建置、重跑指令與實驗紀錄

> 狀態（2026-12-02）：baseline、PCLive 都可以穩定跨 VM 遷移；650MB 各跑 5 次：baseline 2.064 s vs PCLive 0.471 s。pclive_g 失敗（列為限制）。自動化實驗用 `run_experiment.sh`（見 `scripts/migration/run_experiment.sh` 檔頭說明）。

## 1. 環境

| 項目 | 設定 |
|---|---|
| 主機 | Windows 11，VirtualBox 7.2.20；**必須關閉 Hyper-V**（`bcdedit /set hypervisorlaunchtype off` 後重開機），否則 VM 極慢或卡死 |
| VM | 以 OVF 匯入；Ubuntu 20.04.6、kernel 5.15.0-139、6GB RAM、2 vCPU；登入帳號 `student`（密碼另行提供） |
| 網路 | VirtualBox「NAT 網路」`pclive`（10.0.50.0/24，DHCP）。Source 10.0.50.3、Destination 10.0.50.4 |
| SSH | 連接埠轉送：Windows `ssh -p 2222 student@127.0.0.1` → Source；`-p 2223` → Destination |
| NFS | Source 匯出 `/srv/pclive/rootfs`（`10.0.50.0/24(rw,sync,no_subtree_check,no_root_squash)`）；Destination 掛到 `/mnt/pclive/rootfs` |
| Container | `/srv/pclive/rootfs` 即 OCI bundle（Alpine 3.19 + redis，`setup_bundle.sh` 建立），host 網路，port 6379 |
| 執行檔 | `~/PCLive/{baseline,pc_live,pc_live_g}`；目前版本安裝在 `/usr/local/sbin/{runc,criu}`（用 `switch_variant.sh` 切換） |
| 時鐘 | 兩台裝 chrony 同步 |
| 腳本 | `~/b_scripts/`（從 Windows `scripts/migration/` 用 scp 複製） |

### 複製 VM 後必做
- Destination 重產 machine-id，否則兩台 DHCP 拿到同一個 IP：
  `sudo rm /etc/machine-id && sudo systemd-machine-id-setup && sudo reboot`

## 2. 同步腳本（Windows PowerShell，在 `final/scripts` 資料夾）

```powershell
foreach($p in 2222,2223){ scp -P $p *.sh config.env student@127.0.0.1:~/b_scripts/ }
```
兩台 VM 上再執行（修 Windows 換行與唯讀權限）：
```bash
cd ~/b_scripts && chmod u+w * && sed -i 's/\r$//' *.sh config.env && chmod +x *.sh
```

## 3. 一次性準備

1. Source 建 bundle：`sudo ./setup_bundle.sh`（會順便備份到 `/srv/pclive/bundle-backup.tar.gz`）
2. 兩台切換版本：`sudo ./switch_variant.sh pclive`（或 `baseline`／`pclive_g`）
3. （baseline 才需要）Source 設免密碼 SSH：`ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519; ssh-copy-id student@10.0.50.4`

## 4. 跑一次遷移（PCLive）

1. Source 啟動 redis 並寫入測試資料：
   ```bash
   cd /srv/pclive/rootfs && sudo runc delete -f redis; sudo runc run -d redis && sleep 1 && redis-cli set hello pclive
   ```
2. Destination 啟動接收端（會先自動清理上次殘留）：
   ```bash
   cd ~/b_scripts && sudo ./dst_start_server.sh
   ```
3. Source 開始遷移：
   ```bash
   cd ~/b_scripts && sudo rm -f /var/tmp/pclive_results/*.ts && sudo ./src_migrate.sh
   ```
4. 驗證：`redis-cli -h 10.0.50.4 get hello` → `"pclive"`；輸出最後一行即 downtime。結果累積在 `/var/tmp/pclive_results/summary.csv`。

### 實測輸出（2026-12-01）
```
[src] predump_1..4 每輪約 0.3 s（輪間隔 ROUND_GAP=2 s）
[src] downtime_begin → service_up
[src] variant=pclive iterations=5 rp=1 downtime=.393454744s
```

## 5. 再跑下一次前（重置）

Destination（**先確認 `sudo grep -c criu-root /proc/mounts` 為 0**）：
```bash
sudo runc kill redis KILL; sleep 1; sudo runc delete -f redis
```
然後回到第 4 節步驟 1。

## 6. 常見錯誤

| 現象 | 原因／處理 |
|---|---|
| `criu not in PATH` / `--criu ignored` | runc 只從 PATH 找 criu → 用 `switch_variant.sh` 裝到 `/usr/local/sbin` |
| `Can't lookup mount ... /dev/pts/N` | redis 繼承了 SSH 終端機；bundle 已改成 stdio 接 `/dev/null`（`setup_bundle.sh`） |
| `No mountpoints-12.img` / `No utsns-11.img` | pre-dump 的 `--dump-info` 不夠；目前清單：`pstree mm pages_and_map files fdinfo ids cgroup mountpoints other-ns fs` |
| `Can't bind xfer server: Address already in use` | 上次的 xfer-server／runc restore 還活著；新版 `dst_start_server.sh` 會自動清 |
| `Reading from pipe failed` / 卡在某輪 | 輪與輪太快，destination 的 FIFO 訊號相撞 → `config.env` 的 `ROUND_GAP=2` |
| pre-dump 卡住、有 `memfd:CRIUMFD` | 之前中斷過 dump；重啟 source 的 redis container |
| ⚠️ Source rootfs 只剩 `dev proc sys` | Destination 在 `/run/runc/redis/criu-root` 還掛著時執行了 `runc delete`，穿過 NFS 刪光 rootfs。**絕不要手動在 destination `runc delete` 前不檢查掛載**。還原：`sudo tar -xzf /srv/pclive/bundle-backup.tar.gz -C /srv/pclive/rootfs` |
| `mountpoint: Permission denied` | `/run/runc` 只有 root 可讀，加 sudo |

## 7. 待補
- [x] baseline 實測結果（2026-12-01）：downtime 1.086 s（final dump 0.26 s、傳 image 0.67 s、restore＋恢復 0.15 s），`get hello` → `"baseline"`；同條件 PCLive 0.39 s（約 2.8×）
- [x] pclive_g 實測結果（2026-12-01）：**失敗**。4 輪 pre-dump 成功；final dump 送出不合法 iov `p 0x2000042000000000 [1107296256]`，source 卡在 splice，destination restore 報 `Page entry address ... outside of VMA ffffffffff600000`。推測為作者在 `cr-dump.c:2334` 的 `dump_aio_ring_flag` 暫時解法（final dump 以 pre-dump 模式送頁）造成。列為報告限制，不再投入。失敗後 destination 的 criu-root 會殘留掛載，路徑不一定是 `/run/runc/redis/criu-root`，用 `sudo grep criu-root /proc/mounts | awk '{print $2}' | sort -r | xargs -r -n1 sudo umount -l` 卸載
- [x] 650MB 資料（`redis-benchmark -t set -n 1000000 -r 1000000 -d 1000 -P 16`，632,267 keys）PCLive（2026-12-01）：predump_1 9.15 s，第 2–4 輪 0.42–0.52 s，**downtime 0.348 s**（閒置時 0.39 s，資料量增加 downtime 幾乎不變）
- [x] 同資料量 baseline（632,182 keys）：predump_1 2.82 s，**downtime 1.761 s**＝final dump 0.30 s＋傳 image 0.64 s＋restore 到服務恢復 **0.83 s**（閒置時 0.15 s）。restore 隨記憶體變大而變長，PCLive 不受影響 → 650MB 下 PCLive 快約 **5.1×**
- [x] `run_experiment.sh pclive 5 1 fill`（2026-12-01 07:29）：downtime 0.477 / 0.466 / 0.471 / 0.473 / 0.670 s，**中位數 0.471 s、平均 0.511 s**；5 次資料皆完整；destination 記憶體增加約 770–790 MB。第 5 次較慢是因為 final dump 花了 0.65 s（第 4 輪 pre-dump 也異常慢，推測是 VM 抖動）
- [x] `run_experiment.sh baseline 5 1 fill`（07:33）：downtime 1.964 / 5.389 / 1.936 / 2.064 / 2.101 s，**中位數 2.064 s、平均 2.691 s**；其中 restore（images_sent→service_up）0.99 / 3.16 / 0.87 / 1.01 / 1.06 s；5 次資料皆完整；destination 記憶體增加約 760–800 MB（與 PCLive 相近，無寫入時沒有重複頁）。第 2 次的傳輸（1.84 s）和 restore（3.16 s）都異常，推測是 VM 抖動
- **小結（650MB、無寫入、各 5 次）：PCLive 中位數 0.471 s vs baseline 2.064 s → 約 4.4×**
- [x] RP 1/2/4 × 背景寫入（`redis-benchmark -c 4`，key 範圍＝全部 100 萬，每組 3 次，12/01 07:56–08:07）：9/9 遷移成功、`hello` 都保留（restore 用 `tcp-close` 關閉 client 連線）
  | RP | downtime（3 次） | 中位數 | 目的端記憶體峰值 |
  |---|---|---|---|
  | 1 | 7.31 / 6.97 / 8.33 s | 7.31 s | 2224–2246 MB |
  | 2 | 6.19 / 11.59 / 9.60 s | 9.60 s | 2230–2253 MB |
  | 4 | 9.19 / 7.59 / 9.52 s | 9.19 s | 2238–2269 MB |
  - 寫入速度太快、hot set 是整份資料 → 每輪 pre-dump 7–11 s，dirty 量**不收斂**，final dump 本身就要 5–10 s，downtime 由 final dump 主導，RP 的差異被雜訊蓋過。不能當作 RP 效果的結論
  - 目的端記憶體比無寫入時多約 700 MB（含遷移中新寫入的約 11 萬 keys）
- [x] 同上但 `WRITE_RANGE=100000`（hot set 約 100MB，08:09–08:18）：9/9 成功
  | RP | downtime（3 次） | 中位數 | 目的端記憶體峰值中位數 |
  |---|---|---|---|
  | 1 | 6.09 / 4.37 / 9.21 s | 6.09 s | 2095 MB |
  | 2 | 8.73 / 6.06 / 5.10 s | 6.06 s | 2098 MB |
  | 4 | 4.09 / 4.46 / 6.88 s | 4.46 s | 2079 MB |
  - 縮小 hot set 後 downtime 略降（中位數 7–9 s → 4.5–6 s），但每輪 pre-dump 仍要 4–9 s，dirty 量還是沒收斂；3 次之間差異大於 RP 之間的差異，**看不出 RP 效果**
  - **原因（predump_stats.csv 的 sent_kb）**：第 1 輪約 780 MB，第 2–5 輪每輪仍有 **580–750 MB**，等於每輪幾乎整份記憶體都是 dirty。redis-benchmark 不限速（約 10 萬 ops/s × 1KB ≈ 100 MB/s 寫入），而且 Redis 覆寫 value 時會配置新的記憶體、碰到新的頁，所以寫入速度 ≈ 傳輸速度，pre-copy 無法收斂（VM 遷移經典的不收斂情況）
  - 結論：要看 RP 效果，寫入必須**限速**。改用 YCSB 的 `-target <ops/s>`，建議 1000–5000 ops/s
  - `display-stats` 的欄位（pages_written 等）沒有出現在 log，目前只有 `sent_kb` 可用，已足夠估 dirty 量
- [x] **YCSB 整合（12/02）**：YCSB/PING/monitor 量測腳本接到遷移腳本，client 放在 **Destination**（不能放在被遷移的 Source），連 Source `10.0.50.3`；PING 用 `PING_HOSTS=src,dst`，遷移後自動改連 Destination。入口 `scripts/migration/ycsb_trial.sh`（單次）、`scripts/migration/ycsb_batch.sh`（批次，已 OK 的 tag 略過、失敗重試 2 次）；說明見 `docs/implementation/migration-implementation.md` 第 4.5 節。`ycsb_trial.sh --migrate` 會 ssh 到 Source 跑 `src_migrate.sh`，再把時間戳轉成 `events.txt`（`iter_start 5`＝`downtime_begin`、`last_byte_received`＝`images_sent`（PCLive 用 `final_dump_end`）、`restore_end`＝`service_up`）。對 `trial_run.sh` 只改一處：`ALLOW_YCSB_FAIL=1` 時不要求 YCSB 有 summary（遷移後連線被關，YCSB 本來就會出錯）
  - 參數：`RECORDS=400000`（約 400MB；原本規劃的 100 萬筆會超過 destination tmpfs 3g）、`TARGET_OPS=2000`、`THREADS=4`、`DURATION=90`、遷移在 YCSB 開始後 15 s 觸發。每個 trial 約 3.6 分鐘（load 約 1.8 分鐘）
  - 單次結果（400MB、90% 讀）：baseline downtime 2.747 s（PING 最長中斷 2.73 s）vs PCLive 0.775 s（0.74 s）→ 約 3.5×，資料完整。smoke（100MB）PCLive 0.54 s（4 執行緒）、1.0 s（1 執行緒）
  - **已知偶發問題**（各 1 次，重跑未重現）：① PCLive restore 在第 3 輪 segfault，`criu/mem.c:1568` 的 `BUG_ON(!src_vma->e->is_deleted)`（`prst_read_pages`）：還原後續輪的頁時，目標 VMA 的鄰居不是「已刪除的 VMA」，推測是 Redis 在輪與輪之間改變了 VMA 配置，PCLive 只處理特定情況；② 一次 downtime 22.4 s：`restore.log` 在 `mnt: Switching to new ns to clean ghosts` 到 `Unlock network` 之間靜默 21.8 s，原因未查出。批次腳本遇到失敗會重試，仍失敗的記到 `failed.txt`
  - 清理注意：criu-root 殘留掛載時 `pkill -f` 可能比對到自己的 shell（顯示 `Killed`），可忽略；仍須確認 `grep -c criu-root /proc/mounts` 為 0
- [x] **YCSB 批次完成（12/02 VM 時間 03:35 開跑，12/02 23:53 結束；台灣時間 12/02 19:35 – 12/03 15:53）**：5 讀寫比 × 5 次 × baseline／PCLive，**50/50 OK**。downtime 中位數（baseline／PCLive）：90:10 3.65／0.78 s（4.7×）、80:20 3.32／0.77 s（4.3×）、50:50 3.36／0.92 s（3.7×）、20:80 2.90／1.28 s（2.3×）、10:90 5.26／1.12 s（4.7×）。完整表、限制與圖表見 `../experiments/ycsb-results-and-limitations.md`、`results/ycsb/`
  - **批次中途卡死並修正**：第一次執行時，`pclive_rp1_r90_3` 的 restore segfault（`mem.c:1568`），但 `runc restore` 不退出，source 的 ssh 一直等，批次空等約 2 小時（同時 Windows 睡眠讓 VM 時鐘跳了 14 小時，一度難判斷）。對策：`ycsb_trial.sh --migrate` 加 `timeout 240`（`MIGRATE_TIMEOUT`），逾時就清 source／destination 殘留並標失敗，由 `ycsb_batch.sh` 重試。
  - **失敗率**：重啟後的批次，48 個 tag 的首次嘗試之後有 16 次重試（PCLive 14、baseline 2），15 次是逾時；集中在寫入比例較高的組別（推測，未逐一驗證 `restore.log`）。`pclive_rp1_r10_1` 三次都失敗（逾時＋`hello 不符`），批次結束後補跑一次就成功。所有 tag 最終都 OK
  - **解讀限制**：PCLive 的 `restore_s` 無意義（`last_byte_received` 取 `final_dump_end`）；YCSB 遷移後斷線，無吞吐摘要；baseline 80:20 有一次 37.9 s 離群值，原因未查；資料量 400MB，非論文的 GB 級；網路是 VirtualBox NAT，不能與論文的絕對數值比
  - 監控過程：用 ssh 金鑰免密碼唯讀查詢 `~/batch.log`（比對 log 修改時間與 VM 時鐘判斷有沒有卡住）。VM 時鐘為 PST，台灣時間＝PST＋16 小時
- [x] RP 重測完成（12/03，`pclive` RP=2、4 × 50:50、10:90 × 3 次，12/12 OK）：downtime 中位數 0.9–1.1 s，看不出 RP 差異；目的端 shmem 峰值 RP=1 約 30 MB、RP=4 約 740–770 MB。詳見 `../experiments/ycsb-results-and-limitations.md`
- 註：restore 端 FIFO 競態（`Reading from pipe failed`）在 ROUND_GAP=2 下仍偶發，`scripts/migration/patch_fifo.sh` 修改 `cr-service.c` 的 `__wait_for_go_signal`（read 回 0 時重開 FIFO 再等），需在 Destination 執行一次
