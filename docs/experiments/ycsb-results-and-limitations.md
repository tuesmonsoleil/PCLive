# YCSB 遷移實驗結果、RP 比較與限制

> 整理：B｜2026-12-03｜50 個 trial 全部 `STATUS=OK`（2 版 × 5 讀寫比 × 5 次）。原始資料 `results/raw/migration-trials/`，圖表與表格 `results/ycsb/`。

## 實驗條件
- 資料：Redis 400,000 筆（約 400MB）；YCSB 4 執行緒、限速 `TARGET_OPS=2000`、持續 90 s，開始後 15 s 觸發遷移
- 環境：兩台 VirtualBox VM（6GB RAM、2 vCPU），client（YCSB／PING／monitor）在 Destination，連 Source
- 遷移：5 輪（4 pre-dump＋1 final dump）、輪間隔 2 s、PCLive `RP=1`
- downtime ＝ `restore_end − iter_start 5`（Source final dump 開始 → Destination 可服務）

## downtime（秒，每格 5 次）
| 讀:寫 | baseline 中位數 | PCLive 中位數 | 倍數 | baseline 範圍 | PCLive 範圍 |
|---|---|---|---|---|---|
| 90:10 | 3.648 | 0.775 | **4.7×** | 2.75–4.05 | 0.61–1.17 |
| 80:20 | 3.319 | 0.772 | **4.3×** | 2.97–37.9（離群） | 0.64–1.38 |
| 50:50 | 3.360 | 0.918 | **3.7×** | 2.51–4.90 | 0.82–1.44 |
| 20:80 | 2.900 | 1.278 | **2.3×** | 2.79–4.03 | 0.93–1.51 |
| 10:90 | 5.255 | 1.118 | **4.7×** | 2.83–7.04 | 0.46–1.50 |

- 用**中位數**：baseline 80:20 有一次 37.9 s 的離群值（平均會被拉到 10.2 s），原因未查。
- PCLive 的 downtime 隨寫入比例上升而略增（0.78 → 1.1–1.3 s），符合「final dump 要處理的 dirty 頁變多」；baseline 的變動主要來自 restore 與傳輸的抖動，趨勢不明顯。
- 單次實測（12/02）baseline 2.747 s、PCLive 0.775 s 與批次中的最小值／中位數一致。

## 其他欄位（`summary_by_ratio.csv`）
| 項目 | baseline | PCLive |
|---|---|---|
| PING 最長中斷中位範圍 | 3.2–5.0 s（80:20 被離群值拉高） | 0.72–1.16 s |
| 目的端記憶體峰值（used） | 約 2280 MB | 約 1800–1850 MB |
| 目的端 shmem 峰值 | 約 619 MB | 約 24–32 MB |

> 目的端 shmem 差異大的原因還沒查：推測 baseline 的 restore 需要在 tmpfs 保留完整 image 並同時載入，PCLive 邊收邊重建並釋放。**寫進報告前要先驗證**。

## RP（delayed restoration 的 k）比較（12/03，PCLive，限速 YCSB）
條件同上；RP=2、4 各 3 次（RP=1 用批次中的 5 次）。12/12 OK，共 6 次逾時重試（12 個 tag 的首次嘗試之後）。

| 讀:寫 | RP | n | downtime 中位數 | 範圍 | PING 最長中斷中位數 | 目的端記憶體峰值（used） | shmem 峰值 |
|---|---|---|---|---|---|---|---|
| 50:50 | 1 | 5 | 0.918 s | 0.82–1.44 | 892 ms | 1845 MB | 31 MB |
| 50:50 | 2 | 3 | 0.915 s | 0.91–0.98 | 881 ms | 1849 MB | 28 MB |
| 50:50 | 4 | 3 | 0.940 s | 0.88–1.35 | 912 ms | 1939 MB | 736 MB |
| 10:90 | 1 | 5 | 1.118 s | 0.46–1.50 | 1083 ms | 1801 MB | 31 MB |
| 10:90 | 2 | 3 | 1.014 s | 0.85–1.35 | 986 ms | 1880 MB | 48 MB |
| 10:90 | 4 | 3 | 1.040 s | 0.88–1.22 | 987 ms | 1967 MB | 766 MB |

**解讀**
- **downtime 看不出 RP 的差異**：各 RP 的中位數都在 0.9–1.1 s，差距小於各組內的範圍（例如 RP=1 的 10:90 是 0.46–1.50 s），n=3 也不足以做統計判斷。
- **目的端記憶體隨 RP 增加而上升**：RP=4 的 used 峰值比 RP=1 高約 100–170 MB，shmem 峰值從約 30 MB 升到約 740–770 MB。**方向與論文相反**：論文 §5.6 指出寫入密集負載延後 restore 可以**降低** PCLive 的記憶體額外負擔（用量接近 CRIU），我們則是 RP=4 較高；baseline 的 shmem 約 619 MB。（12/10 更正：先前版本誤寫為「與論文一致」。）
- **推測（未驗證）**：RP=4 要到第 4 輪才開始重建，之前各輪的 image 都留在 tmpfs（計入 shmem），所以 shmem 高；RP=1 邊收邊重建並釋放。RP 對 downtime 沒有明顯影響，可能因為我們的 Redis 在 2000 ops/s 下每輪 dirty 量很小，final dump 本來就短，k 不同時最後一輪要處理的差異差不多。
- 結論可寫成：「在限速 2000 ops/s、400MB 的環境下，RP=1 的 downtime 不比 RP=2、4 長，但目的端 shmem 明顯較低，因此 RP=1 是較有數據支持的選擇」。downtime 不受 RP 影響這點與論文 §5.6 相符（論文的寫入密集 Redis 延到第 4 輪也不影響 downtime）；記憶體方向不同的原因未驗證，可能與資料量小、寫入限速有關。
- **對 Adaptive-k 的影響**：這批數據不支持「調高 k 可省記憶體」，沒有新量測前不要這樣寫。建議改用分工計畫的備案：固定 k 參數掃描＋選擇準則分析，並討論與論文的差異。

圖表：`results/rp-sweep/`（`fig_downtime.png`、`fig_ping_outage.png`、`fig_timeline_r50.png`，group 為 `pclive_rp1/2/4`）。

## 圖表（`results/ycsb/`）
`fig_downtime.png`、`fig_ping_outage.png`、`fig_throughput.png`、`fig_restore.png`、`fig_timeline_r90.png`；逐 trial 數據 `summary.csv`，各格彙總 `summary_by_ratio.csv`。

## ⚠️ 解讀與限制（報告必讀）
1. **`fig_restore.png` 與 `restore_s` 欄位對 PCLive 沒有意義**：PCLive 的 `last_byte_received` 用的是 Source 的 `final_dump_end`，restore 只剩 0.01 s，不是論文定義的「收完最後一個 byte → 服務可用」。**只有 downtime 與 PING 中斷可以跨版本比較**。baseline 的 restore 約 1.6–2.6 s 是正確的。
2. **吞吐量欄位幾乎是空的**：遷移後 YCSB 連線被關閉，YCSB 沒有產生 summary（`ycsb_run.log` 無 `[OVERALL]`），只有 `ops_per_s` 在兩格有值。不能用 `fig_throughput.png` 比較兩版吞吐。若需要，要另外用 timeline（`fig_timeline_r90.png`）或 YCSB 即時輸出。
3. **PCLive 的 restore 不穩定**：重啟後的批次中，共 48 個 tag 的首次嘗試，之後有 16 次重試（PCLive 14 次、baseline 2 次），其中 15 次是遷移逾時（`rc=124`，restore 端 segfault 或卡住）。所有 tag 最終都在 3 次內成功，成功的 trial 才有計入上表。**表中的 PCLive downtime 是「成功遷移」的條件結果，沒有包含失敗**；報告需要同時說明失敗率，寫入比例高時較常發生（已用重現實驗驗證：3 次失敗都是同一個 `mem.c:1568` BUG，見 `../implementation/restore-failure-analysis.md`；寫入比例是否影響失敗率仍未驗證）。
4. 資料量只有 400MB（原定 1M 筆會超過 Destination tmpfs 3g 與 6GB RAM），論文是 GB 級；PCLive 優勢在資料更大時預期更明顯，但我們沒量。
5. RP 比較只用兩個讀寫比（50:50、10:90），RP=2、4 各 3 次，樣本小（見上節）。
6. 單一台實體電腦上的兩台 VM，網路是 VirtualBox NAT，**不是**論文的實體機＋高速網路，絕對數值不可與論文直接比。

## 重現
```bash
# Destination
cd ~/b_scripts && nohup bash -c 'export TARGET_OPS=2000 RECORDS=400000; ./ycsb_batch.sh pclive 1 5; ./ycsb_batch.sh baseline 1 5' > ~/batch.log 2>&1 &
```
```powershell
# Windows（final 資料夾）
scp -r -P 2223 student@127.0.0.1:~/pclive-results results/
cd 643194405595382169_pclive_scripts
python plot_results.py --results ../results/pclive-results --groups baseline_rp1 pclive_rp1 --labels baseline PCLive --out ../results/plots --timeline-ratio 90
```
