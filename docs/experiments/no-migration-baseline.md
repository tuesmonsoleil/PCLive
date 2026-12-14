# 無遷移基準與單機 checkpoint/restore

> 2026-11-29｜C｜在 C 的兩台 VMware VM（Source 192.168.152.130、Destination 192.168.152.131，各 2 vCPU、5.8 GB）。原始數據在 `results/raw/no-migration/`，圖在 `results/no-migration/`。

這些實驗不含遷移，用途是：確認量測腳本正確、提供「沒有遷移時」的對照值，以及驗證 CRIU 在有負載時需要哪些設定。正式的遷移結果以 B 的 50＋12 個 trial 為準。

## 1. 無遷移基準：5 種讀寫比 × 5 次（`base_r<讀%>_<次>`）

條件：Redis 100 萬筆、每筆 1 KB（約 1.5 GB）；YCSB 4 執行緒、**不限速**、zipfian、每次 60 秒；client 在 Destination。25 次全部 `STATUS=OK`。

| 讀:寫 | 吞吐量中位數（ops/s） | 範圍 | 讀取平均延遲中位數 | Source CPU 峰值中位數 | Source 記憶體峰值 |
|---|---|---|---|---|---|
| 90:10 | 8,272 | 8,003–8,461 | 480 µs | 28.8% | 2,887 MB |
| 80:20 | 8,187 | 8,004–8,537 | 484 µs | 28.5% | 2,885 MB |
| 50:50 | 8,187 | 8,012–8,433 | 484 µs | 28.5% | 2,887 MB |
| 20:80 | 8,153 | 8,024–8,241 | 486 µs | 27.8% | 2,893 MB |
| 10:90 | 8,227 | 7,979–8,361 | 487 µs | 29.0% | 2,894 MB |

- PING（每 10 ms）：25 次 × 約 6,000 個探測全部成功（0 次失敗），RTT 中位數約 0.28 ms。
- **吞吐量不隨讀寫比變化**：Source CPU 只用到約 28%，瓶頸在 client（4 執行緒 × 每次約 0.48 ms ≈ 8,300 ops/s）。
- 這也說明 B 為何要限速：不限速時寫入量大，pre-copy 每輪都要重送大量 dirty 頁而不收斂；B 改用 2,000 ops/s。

圖：`fig_throughput.png`（各讀寫比吞吐量）、`fig_mem_peak.png`（Source 記憶體峰值）、`fig_timeline_r90.png`（90:10 第 1 次的時間軸）。

## 2. 單機 checkpoint → restore（`cr_local_r90_1`、`cr_local_r90_2`）

條件：Source 單機、baseline CRIU 3.15、Redis 10 萬筆、YCSB 90:10 持續負載，第 20 秒做一次完整 checkpoint 後立即 restore（`cr_local.sh`）。

| 項目 | 數值 |
|---|---|
| checkpoint（凍結＋dump） | 1.06 s，映像 156 MB |
| restore | 0.26 s |
| 中斷（時間戳：checkpoint 開始 → restore 完成） | 1.32 s |
| 中斷（PING 量測） | 1.28 s |
| YCSB | 450,521 次讀＋50,356 次寫全部成功，第 21 秒吞吐量為 0，第 22 秒恢復 |

- 兩種量法只差約 40 ms，表示 PING 量測可以當作 downtime 的交叉驗證。
- `cr_local_r90_1` 是先前失敗的那次（`In-flight connection`），加上 `skip-in-flight` 後才有 `_2` 的成功結果；`_1` 的 `events.txt` 因當時紀錄的 bug 誤寫為 `rc=0`。

## 3. 試跑時確認的設定（B 的腳本也採用）

| 問題 | 解法 |
|---|---|
| runc 忽略 `--criu PATH`，一律執行 PATH 裡的 `criu` | 用 symlink 切換版本：`/usr/local/sbin/criu` |
| 有負載時 dump 失敗：`In-flight connection` | `skip-in-flight` 寫進 `/etc/criu/runc.conf` |
| CRIU 預設不 dump 已建立的 TCP 連線 | checkpoint 與 restore 都加 `--tcp-established` |
| Redis 啟動即停：`Permission denied` | rootfs 的 `/data` 改為 `chown 0:0` |

## 4. 原始數據檔案說明（每個資料夾）

| 檔案 | 內容 |
|---|---|
| `STATUS` | `OK` 或 `FAILED: 原因` |
| `events.txt` | 時間戳事件（只有 `cr_local_*` 有） |
| `ycsb_run.log`／`.status`／`.time` | YCSB 總結、每秒吞吐量、開始結束時間 |
| `ping.csv`、`ping_summary.json` | 每 10 ms 的 PING 紀錄與中斷統計 |
| `pclive-source/`、`pclive-destination/` | 每秒 CPU（`cpu.csv`）、記憶體（`meminfo.csv`）、各程序（`procs.csv`）與 sar／pidstat 原始輸出 |
| `base_batch.txt` | 25 次批次的總覽 |

`trial_r90_nomig` 是最早的 10 萬筆無遷移試跑（約 8,150 ops/s，PING 全部成功）；`cr_local_*` 和 `trial_r90_nomig` 沒有 `cpu.csv`（那時 `monitor.sh` 還沒加），CPU 請看 `sar_cpu.txt`。
