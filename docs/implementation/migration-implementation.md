# 跨 VM 遷移實作

> 作者：B｜2026-12-03｜範圍：在兩台 VirtualBox VM 之間，用 PCLive 與原版 CRIU 即時遷移 Redis container 的實作、遇到的問題與限制。數據見 `../experiments/ycsb-results-and-limitations.md`，逐步重跑見 `../runbook/setup-and-experiment-log.md`、`../runbook/demo-and-troubleshooting.md`。
> 標「推測」的是尚未用實驗驗證的原因，寫進報告時請保留這個語氣。

## 1. 實作範圍
作者釋出的 PCLive 是修改過的 CRIU（`pc_live/criu`）與 runc（`pc_live/runc`）。我們的工作是在不改 PCLive 核心演算法的前提下，把它在我們的環境跑起來並量測：
- 建立可重複的環境（兩台 VM、NFS 共享 rootfs、Redis container）
- 寫遷移驅動腳本（Source 端 pre-dump 迴圈與 final dump、Destination 端接收端、版本切換）
- 修補一個會讓 restore 失敗的競態條件
- 接上 C 的 YCSB／PING／monitor 量測腳本，跑完整批次實驗

沒有修改的部分：PCLive 的 pipelined restore 邏輯、`xfer-server` 協定。唯一改動的 PCLive 原始碼是 `cr-service.c` 的 FIFO 等待邏輯（見 4.2）。

## 2. 系統架構
```
Source VM 10.0.50.3                      Destination VM 10.0.50.4
 runc container (Redis, host 網路)        criu xfer-server（PCLive）／page-server（baseline）
 /srv/pclive/rootfs ──NFS──────────────▶  /mnt/pclive/rootfs（只讀掛載點）
 src_migrate.sh：4 輪 pre-dump + final     /mnt/pclive_img（tmpfs 3g）：各輪 image
        └──────── 記憶體頁／metadata ───▶  xfer-server 每輪收到後 fork runc restore（RP 輪起）
 Destination 同時跑 client：YCSB、PING、monitor（連 Source；PING 遷移後改連 Destination）
```
- **共享 rootfs**：container 的檔案系統在 NFS 上，遷移只需搬記憶體與行程狀態，不搬檔案。
- **Destination 用 tmpfs 存 image**（論文 §2.2 的做法），避免磁碟 I/O；VM 只有 6GB RAM，所以 image 區 3g，也限制了資料量（見 7）。
- **client 放在 Destination**：被遷移的主機不能同時當 client。遷移後 client 對 Source 的 TCP 連線被關閉（`tcp-close`），YCSB 因此斷線；PING 探測會自動改連 Destination，用來量服務中斷時間。
- **時鐘**：兩台用 chrony 同步，Source 的時間戳可直接與 Destination 的比對。

## 3. 遷移流程與腳本
| 腳本 | 位置 | 作用 |
|---|---|---|
| `config.env` | 兩台 | IP、輪數（5）、RP、ROUND_GAP、路徑 |
| `switch_variant.sh` | 兩台 | 安裝指定版本（baseline／pclive／pclive_g）的 runc、criu 到 `/usr/local/sbin` |
| `dst_start_server.sh` | Destination | 清理殘留、確認版本一致、掛 tmpfs、啟動接收端 |
| `src_migrate.sh` | Source | 4 輪 pre-dump → final dump → 輪詢目的端服務 → 記錄時間戳與統計 |
| `patch_fifo.sh` | Destination（一次） | 修補 FIFO 競態並重編 criu |
| `ycsb_trial.sh`／`ycsb_batch.sh` | Destination | 單次／批次，接上 C 的量測 |

**一次遷移的時序**
1. Destination 啟動接收端；Source 重啟 Redis container 並載入資料。
2. Source 做第 1–4 輪 `runc checkpoint --pre-dump --leave-running`，每輪後等 `ROUND_GAP=2` 秒；第 2 輪起用 `--parent-path ../<上一輪>` 只送被改過的頁（soft-dirty）。
3. 第 5 輪是 final dump：不加 `--pre-dump`、不加 `--leave-running`，container 在 Source 被停掉，**downtime 從這裡開始計**。
4. Source 每 10 ms 對 Destination 做 `redis-cli ping`，第一次成功即為 downtime 終點。
5. baseline：只送記憶體頁，其餘 image 由 Source 用 rsync 傳到 Destination，傳完才一次 `runc restore`，所以傳輸與 restore 都落在 downtime 內。
   PCLive：Destination 的 `xfer-server` 從第 `RP` 輪起就 fork `runc restore`，邊收邊重建，final dump 後只需套用最後一輪差異。

**量測定義**：downtime ＝ final dump 開始 → 目的端 Redis 回應 PING（YCSB 版本寫入 `events.txt`：`iter_start 5` → `restore_end`）。

## 4. 實作中遇到的問題與處理
### 4.1 `--dump-info` 的清單（PCLive 專用）
PCLive 的 pre-dump 必須額外送「重建所需的 metadata」，否則目的端 pre-restore 失敗：
- 少 `mountpoints`：`No mountpoints-12.img image` → `mnt: No root found for tree`
- 少 `other-ns`：`No utsns-11.img image` → `Unexpected EOF on (empty-image)`

最後採用的清單：`pstree mm pages_and_map files fdinfo ids cgroup mountpoints other-ns fs`（`src_migrate.sh` 的 `DUMP_INFO`）。這份是依錯誤訊息與論文 §3.3.1 逐項補出來的，**不保證是最小集合**；可用值見 `pc_live/criu/criu/crtools.c`。

### 4.2 FIFO 競態：`Reading from pipe failed`
- **現象**：PCLive restore 偶爾在中間某輪失敗。
- **原因**：`cr-service.c` 的 `__wait_for_go_signal` 每輪「open FIFO → read → close」。若 reader 重新 open 時，上一輪的 writer（xfer-server）還沒 close，open 會立即成功，接著 writer close，`read` 回傳 0（EOF），被當成錯誤。輪與輪太近（閒置的 Redis 每輪只要幾 ms）時更常發生。
- **處理**：(a) `ROUND_GAP=2` 讓輪與輪隔開，降低機率但無法消除（1GB 測試第 5 輪仍出現）；(b) `patch_fifo.sh`：`read` 回 0 時視為舊 writer 剛關閉，重新 open 再讀（最多約 10 秒）。
- **狀態**：套用後沒有再看到這個錯誤，但**沒有做有／無修補的對照統計**。

### 4.3 ⚠️ criu-root 殘留掛載導致 Source rootfs 被刪光
- **現象**：Source 的 `/srv/pclive/rootfs` 只剩 `dev proc sys`。
- **原因**：restore 失敗後，Destination 的 `/run/runc/redis/criu-root` 仍掛著 NFS rootfs；此時 `runc delete` 會遞迴刪除，穿過掛載點把 Source 上的檔案刪光。
- **處理**：從備份 `/srv/pclive/bundle-backup.tar.gz` 還原（`setup_bundle.sh` 建立 bundle 時自動備份）；所有清理流程一律「先卸載、確認 `grep -c criu-root /proc/mounts` 為 0、再 `runc delete`」，`dst_start_server.sh` 與 `ycsb_batch.sh` 都內建這個檢查。pclive_g 失敗後殘留的掛載路徑不固定，所以一律掃描 `/proc/mounts` 全部卸載。

### 4.4 其他環境問題（摘要）
| 現象 | 原因／處理 |
|---|---|
| `criu not in PATH` | 這版 runc 忽略 `--criu`，只從 PATH 找；用 `switch_variant.sh` 安裝到 `/usr/local/sbin` |
| `xfer-server` 用錯 runc | `page-xfer.c` 寫死 `/usr/local/sbin/runc`；`dst_start_server.sh` 啟動前用 `cmp` 檢查版本一致 |
| `Can't lookup mount ... /dev/pts/N` | Redis 繼承了 SSH 終端機；bundle 改成 stdio 接 `/dev/null` |
| `Can't bind inet socket back` | restore 時 TCP 連線的 IP 在目的端不存在；用 `tcp-close` 關閉連線 |
| 複製 VM 後兩台拿到同一 IP | 重產 machine-id |
| VM 極慢 | 關 Windows 的 Hyper-V |

### 4.5 YCSB 整合（C 的腳本 ↔ B 的遷移）
- 在 Destination 跑 client，`ycsb_trial.sh --migrate` 透過 ssh 讓 Source 跑 `src_migrate.sh`，再把時間戳轉成 C 的 `events.txt` 格式（`iter_start 5`、`last_byte_received`、`restore_end`）。
- 對 C 的 `trial_run.sh` 只改一處：`ALLOW_YCSB_FAIL=1` 時不要求 YCSB 有摘要（遷移後連線被關，本來就不會有）。
- **必須限速**（`TARGET_OPS=2000`）：不限速的寫入約 100 MB/s，與傳輸速度相當，每輪 580–750 MB 都是 dirty 頁，pre-copy 不收斂（VM 遷移的經典情況），downtime 由 final dump 主導（5–10 s），RP 的差異完全被雜訊蓋過。
- 資料量縮為 400MB：C 原本的 100 萬筆會超過 tmpfs 3g。
- **批次自動化**：`ycsb_batch.sh` 對每個 tag 最多嘗試 3 次，已 OK 的略過；每次嘗試前先卸載 criu-root；`ycsb_trial.sh --migrate` 加 240 秒逾時（4.6）。

### 4.6 PCLive restore 偶發 segfault 與卡死（未解決）
- **現象**：Destination `restore.log` 出現 `BUG at criu/mem.c:1568`（`BUG_ON(!src_vma->e->is_deleted)`，位於 `prst_read_pages`），接著 `Error (criu/cr-restore.c:1537): ... killed by signal 11`。**`runc restore` 之後不會退出**，Source 的 ssh 一直等，整個批次卡住（實際空等約 2 小時）。
- **已驗證的部分**：12/03 重現 7 次連續 trial（50:50），3 次失敗，`restore.log` 三次都是同一個 `mem.c:1568` BUG → segfault，且 Source 與 xfer-server 都已完成 5 輪傳輸，失敗在 Destination restore。詳見 `../implementation/restore-failure-analysis.md`。
- **推測原因（未驗證）**：pipelined restore 在還原後續輪的頁時，假設目標 VMA 的鄰居是「已刪除的 VMA」佔位；但 Redis 在輪與輪之間改變了記憶體配置（VMA 合併／分裂），假設不成立。**尚未用逐一比對各次失敗的 `restore.log` 驗證**。
- **處理**：給遷移加逾時（`MIGRATE_TIMEOUT=240`），逾時就清殘留並標失敗，由批次自動重試。
- **頻率**：重啟後的批次中，48 個 tag 的首次嘗試之後有 16 次重試（PCLive 14、baseline 2），其中 15 次是逾時；寫入比例較高的組別較常發生（推測）。所有 tag 最終都在 3 次內成功。報告的 PCLive 數據是「成功遷移」的條件結果，需要同時寫失敗率。
- **另一個未查出的現象**：單次 downtime 22.4 s，`restore.log` 在 `mnt: Switching to new ns to clean ghosts` 與 `Unlock network` 之間靜默 21.8 s；以及 baseline 80:20 有一次 37.9 s 離群值。兩者都沒有重現與查明。

## 5. 版本與限制
- **pclive_g**：**失敗，列為限制**。4 輪 pre-dump 成功，但 final dump 送出不合法的 iov（`p 0x2000042000000000 [1107296256]`），Source 卡在 splice，Destination 報 `Page entry address ... outside of VMA ffffffffff600000`。推測是作者在 `cr-dump.c` 的 `dump_aio_ring_flag` 暫時解法（final dump 以 pre-dump 模式送頁）造成。不再投入。
- **`display-stats`**：欄位（`pages_written` 等）沒有出現在 criu log，目前只有每輪 `Sent N (KB)` 可用，已足夠估算 dirty 量（給 D 的 Adaptive-k 用，見 `../experiments/predump-statistics.md`）。

## 6. 重現
```bash
# Destination（一次性）：安裝 YCSB 等
~/pclive_scripts/install_deps.sh
# 單次實驗
cd ~/b_scripts && TARGET_OPS=2000 ./ycsb_trial.sh pclive 90 1 demo_pclive
# 完整批次
cd ~/b_scripts && nohup bash -c 'export TARGET_OPS=2000 RECORDS=400000; ./ycsb_batch.sh pclive 1 5; ./ycsb_batch.sh baseline 1 5' > ~/batch.log 2>&1 &
```
其餘步驟與排錯見 `../runbook/demo-and-troubleshooting.md` 第 7 節。

## 7. 與論文環境的差異（寫報告時要說明）
| 項目 | 論文 | 我們 |
|---|---|---|
| 硬體 | 實體機、高速網路 | 一台 Windows 上的兩台 VirtualBox VM，NAT 網路 |
| 記憶體 | GB 級資料 | 400MB（650MB 無負載測試）；VM 6GB、tmpfs 3g |
| 負載 | YCSB | YCSB 限速 2000 ops/s（不限速時不收斂） |
| 重複次數 | 5 | 每格 5 次（RP 重測 3 次） |
| 絕對數值 | — | 不能與論文直接比，只比較同環境下兩版的相對差異 |
