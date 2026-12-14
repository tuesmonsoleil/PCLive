# 實驗圖表說明

整理：C｜2026-12-06｜數據：B 交付包 `results/raw/pclive-results`（12/02–12/03 跑的 62 個 trial：50 個 baseline/PCLive＋12 個 RP=2、4）

這些圖都由 C 的 `scripts/plot_results.py` 從 B 的原始數據重新畫出。和 B 交付包裡的圖相比，改了三件事：
1. **長條改畫中位數**，鬚線為最小～最大值，每個點是一次 trial。baseline 80:20 有一次 37.9 秒的離群值，平均會被拉到 10.2 秒；圖中把它畫在上緣並標出數值。
2. **拿掉 `fig_throughput.png`**：遷移後 YCSB 連線被關閉，大部分 trial 沒有吞吐量摘要。吞吐量改看 timeline 圖。
3. **restore time 只畫 baseline**：PCLive 沒有「收到最後一個 byte」的對應事件，算出來只有 0.01 秒，沒有意義。

另外新增兩張 Destination 記憶體圖，因為 RP 比較的主要差異在記憶體，不在 downtime。

## 條件（報告「實驗設定」用）
- Redis 400,000 筆、每筆 1 KB（約 400 MB）；YCSB 4 執行緒、限速 2,000 ops/s、zipfian
- 5 輪遷移（4 次 pre-dump＋final dump），YCSB 開始 15 秒後觸發
- 兩台 VirtualBox VM（2 vCPU、6 GB），同一台實體電腦
- downtime ＝ Source 第 5 輪開始 → Destination container 恢復服務（論文 §5 定義）

## `results/ycsb/`：baseline vs PCLive（RP=1），5 種讀寫比 × 5 次

| 圖 | 對應論文 | 重點 |
|---|---|---|
| `fig_downtime.png` | Fig. 7a | PCLive 中位數 0.77–1.28 s，baseline 2.90–5.25 s，約 2.3–4.7 倍 |
| `fig_ping_outage.png` | （交叉驗證） | 用戶端每 10 ms PING 量到的最長中斷，和 downtime 只差 0.03–0.05 s |
| `fig_restore.png` | Fig. 7b | 只有 baseline：1.41–2.69 s，約佔 baseline downtime 的一半 |
| `fig_mem_peak.png` | Fig. 13 | Destination 記憶體峰值：baseline 約 2,280 MB，PCLive 約 1,810–1,850 MB |
| `fig_shmem_peak.png` | — | Destination shmem 峰值：baseline 約 619 MB，PCLive 27–41 MB |
| `fig_timeline_r90.png` | Fig. 11、12 | 90:10 第 1 次：吞吐量、Destination CPU、記憶體隨時間變化 |

## `results/rp-sweep/`：PCLive 的 RP（論文的 k）= 1、2、4，讀寫比 50:50 與 10:90

| 圖 | 重點 |
|---|---|
| `fig_downtime.png` | 三種 RP 的中位數都在 0.92–1.12 s，差距小於組內的範圍，看不出差異 |
| `fig_shmem_peak.png` | **RP=4 的 shmem 峰值約 735–765 MB，RP=1、2 只有 30–53 MB**（最明顯的差異） |
| `fig_mem_peak.png` | RP=4 的記憶體峰值比 RP=1 高約 100–150 MB |
| `fig_ping_outage.png`、`fig_timeline_r50.png` | 交叉驗證與時間軸 |

`summary.csv` 是每個 trial 一列；`summary_by_ratio.csv` 是每格的 mean、std、median、min、max，可直接做成報告表格。

## 報告要寫的限制
1. **樣本小**：RP=2、4 各只有 3 次。
2. **只量到成功的遷移**：PCLive restore 偶爾 segfault（`mem.c:1568`），48 個 tag 有 16 次重試（PCLive 14、baseline 2），表中只含成功的 trial，失敗率要另外寫。
3. **沒有 pclive_g**：pclive_g 的 final dump 有作者實作的缺陷，無法比較三版。
4. **Destination 的 CPU 包含 YCSB／PING client**，因為 client 跑在 Destination，所以 CPU 圖只能看趨勢。
5. **量測在 restore 後約 1 秒就停止**：YCSB 連線斷掉後就結束，`trial_run.sh` 隨即停止取樣，所以看不到遷移後吞吐量恢復的那一段。
6. **記憶體峰值的計算範圍**：取 downtime 開始前 5 秒到量測結束之間的峰值，所以 shmem 數字和 B 的表格略有差異（例如 RP=1 50:50：C 40 MB、B 31 MB），趨勢相同。
7. 400 MB、限速 2,000 ops/s、同一台電腦上的 VM：規模比論文（3.7 GB、1 Gbps 實體網路）小很多，只能比較趨勢，不能直接比較絕對數值。

## 重畫指令（Windows PowerShell）
在本包的 `scripts` 資料夾執行；`$R` 指向 B 交付包裡的原始數據（依你解壓縮的位置調整）。
```powershell
cd scripts
$R = "<B交付包>\數據_原始結果\pclive-results"
python plot_results.py --results $R --groups baseline_rp1 pclive_rp1 --labels baseline PCLive --skip-restore pclive_rp1 --out ..\charts_ycsb --timeline-ratio 90 --window -20 5
python plot_results.py --results $R --groups pclive_rp1 pclive_rp2 pclive_rp4 --labels RP=1 RP=2 RP=4 --ratios 50 10 --skip-restore pclive_rp1 pclive_rp2 pclive_rp4 --out ..\charts_rp --timeline-ratio 50 --window -20 5
```
