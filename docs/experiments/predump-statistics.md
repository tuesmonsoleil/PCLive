# pre-dump 統計資料（dirty 量估計）

> 2026-12-01｜B｜對應交接項目「pre-dump 統計資料的位置與格式」（期限 12/04）

## 1. 資料從哪來

- Source 每輪呼叫一次 `runc checkpoint`，runc 會讓 criu 讀 `/etc/criu/runc.conf`（`runc/libcontainer/criu_linux.go:168`）。
- `src_migrate.sh` 會自動在這個檔案寫入 `display-stats`。criu 每輪結束時把統計印到 `/var/tmp/pclive_work/dump.log`。
- PCLive 版另外會印出這一輪實際送到 destination 的量（`cr-dump.c:2008`）：`Sent N (KB) to destination`。
- `dump.log` 每輪都會被覆蓋，所以 `src_migrate.sh` 在每輪結束後立刻複製一份並解析。

## 2. 輸出位置（Source VM）

| 檔案 | 內容 |
|---|---|
| `/var/tmp/pclive_results/predump_stats.csv` | **一輪一列**，跨所有實驗累加 |
| `/var/tmp/pclive_results/rounds/<run_id>/dump_<i>.log` | 每輪完整的 criu log（-v4），需要其他欄位時可以自己 grep |
| `/var/tmp/pclive_results/experiments.csv` | 每次遷移一列（downtime、目的端記憶體），用 `run_id` 的時間對應 |

複製到 Windows：`scp -P 2222 student@127.0.0.1:/var/tmp/pclive_results/*.csv .`

## 3. `predump_stats.csv` 欄位

| 欄位 | 意義 | Adaptive-k 用途 |
|---|---|---|
| `run_id` | 這次遷移開始時間 `YYYYmmdd_HHMMSS` | 分組 |
| `variant`, `rp` | 版本、RP | |
| `round` | 第幾輪（1–4 是 pre-dump，5 是 final dump） | |
| `round_s` | 這輪花的時間（s） | |
| `sent_kb` | 這輪送到 destination 的總量（KB，含 metadata，**只有 PCLive 才有**） | 網路量 |
| `pages_scanned` | 掃描的頁數 ≈ container 的 working set | 分母 |
| `pages_skipped_parent` | 上一輪後沒變、不用送的頁 | |
| `pages_written` | **這輪送出的 dirty 頁數**（4KB/頁） | **分子** |
| `frozen_us` | container 被凍結的時間（μs） | pre-dump 的成本 |
| `memdump_us`, `memwrite_us` | 抓頁、寫出頁的時間 | |

**dirty 比例**：第 i 輪 = `pages_written / pages_scanned`（i ≥ 2）。第 1 輪沒有 parent，等於全部頁數。
**dirty rate**（頁/秒）：`pages_written(i) / (第 i-1 輪到第 i 輪的間隔)`。間隔約等於 `round_s(i-1) + ROUND_GAP(2 s)`，精確值可以用 `src_predump_*_begin.ts` 計算。

## 4. 目前觀察（還沒有這個 csv 前，從時間戳推得）

| 負載 | 第 1 輪 | 第 2–4 輪 | final dump |
|---|---|---|---|
| 650MB、無寫入 | 約 3.2 s | 0.3–0.4 s | 約 0.46 s |
| 650MB、背景 `redis-benchmark` 寫入 | 4.4 s | 7.4 / 6.4 / 5.2 s | 4.1 s |

→ 有寫入時，第 2 輪之後每輪的時間（也就是 dirty 量）並沒有收斂到很小，final dump 會很重。這正是 Adaptive-k 和「dirty 量不再下降就提前結束」可以發揮的情境。實際頁數等 `predump_stats.csv` 跑出來後再補上。

## 4b. 實測（12/01，650MB＋不限速寫入，hot set 100MB，9 次）

目前**只有 `sent_kb` 有值**：`display-stats` 的欄位沒有出現在 log，原因還沒查。`sent_kb` ≈ 這輪的 dirty 量，可以直接拿來算 dirty 比例。

| 輪 | sent_kb 範圍 |
|---|---|
| 1 | 約 798,000（整份） |
| 2 | 650,000–772,000 |
| 3–5 | 594,000–618,000 |

→ dirty 比例約 75–95%，每輪幾乎沒有下降，是「不收斂」的典型例子：Adaptive-k 應該判斷為寫入密集 → 用大 k，或提前結束迭代。等 C 的限速 YCSB 跑出來後，會有收斂的對照組。

> 12/10 補充：「寫入密集 → 用大 k」是論文 §5.6 的原則，**我們的限速 YCSB 實測不支持**：RP=4 的 downtime 沒有差別，目的端記憶體反而較高。見 YCSB 結果文件的 RP 比較一節。

## 5. 限制

- 只拿得到**事後**統計：RP 是 xfer-server 啟動時就固定的參數（`--rp`），沒辦法在遷移途中改變。Adaptive-k 建議的做法是先跑一次 profiling，取得 dirty 比例後決定 RP，再正式遷移（見 `src_migrate.sh` 的 TODO 註解）。
- baseline 版的 log 沒有 `Sent N (KB)`，`sent_kb` 會是 `NA`；其他欄位兩版都有。
