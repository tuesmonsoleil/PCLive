# 方法與優化：PCLive 原理、原始碼比較與延遲還原點 k


# 方法（Method）

## 1. 問題：CRIU 的一次性還原使 downtime 變長

容器即時遷移一般採用 iterative pre-copy：Source 在容器持續運作時先做數輪 pre-dump，把記憶體送到 Destination，最後才停止容器做 final dump，只傳送最後一輪變動的頁面與剩餘狀態。本專題與論文相同，採用 5 輪（4 次 pre-dump ＋ 1 次 final dump）。

在原版 CRIU（Baseline）中，Destination 在前四輪只負責接收並儲存映像檔，要等 final dump 到達後，才一次建立行程樹、映射所有 VMA、把全部頁面寫回記憶體。因此整段 restore 都落在容器停止之後，計入 downtime：

Baseline downtime ＝ final dump 與傳輸時間 ＋ 完整 restore 時間

本組量測中，Baseline 的 restore 中位數為 1.41–2.69 s，約占其 downtime 的一半，與論文「restore 是 downtime 主要來源」的觀察一致。

## 2. PCLive 的管線化還原（pipelined restore）

PCLive 的核心想法是把 VM 遷移「邊收邊重建」的方式移植到容器：Destination 每收到一輪映像就立即處理，而不是等到最後。

第 k 輪（k = RP，restoration point）：Destination 啟動 restore，建立行程樹並還原該輪為止的記憶體與狀態。

第 k+1 到第 4 輪：只套用該輪的差異，包括新增或變動的頁面、VMA 的新增／縮放／刪除，以及行程的新增或結束。

第 5 輪（final dump）：只需套用最後一輪的差異及剩餘狀態（檔案、socket、計時器等），然後恢復執行。

因為大部分記憶體已在容器停止前還原完畢，downtime 只剩最後一輪的處理：

PCLive downtime ≈ final dump 與傳輸時間 ＋ 最後一輪差異的還原時間

流程對照見下圖。

![CRIU one-shot vs PCLive pipelined restore](img/flow-comparison.png)

本組量測中，PCLive 的 downtime 中位數為 0.77–1.28 s，Baseline 為 2.9–5.3 s，約低 2.3–4.7 倍。採用中位數是因為 Baseline 80:20 有一次 37.9 s 的離群值；數字只包含成功的遷移。

## 3. 原始碼比較：baseline/criu 與 pc_live/criu

比較依據為 PCLive 公開原始碼（commit c15d699）。忽略空白差異後，criu/criu/ 內有數十個檔案被修改，並新增兩個原始檔。主要改動如下：


| 檔案 | 改動 | 作用 |
|---|---|---|
| crtools.c、config.c、include/cr_options.h | 新增 xfer-server 與 migrate 子命令，以及 --iterations、--rp、--no-prestore、--bundle、--cname、--use-mmap、--dump-info 等選項 | 讓 Destination 知道總輪數與從第幾輪開始還原。xfer-server 要求必須提供 --iterations（≤ 15）與 --rp |
| page-xfer.c | 新增 xfer-server（cr_xfer_server、xfer_server_serve）及 Source 端傳送函式（send_to_xfer_server_buf/fd） | 與原本只傳頁面的 page-server 不同，xfer-server 接收所有映像檔，並依輪次存成不同目錄。收完第 RP 輪時以 runc restore --rp … 啟動還原；之後每收完一輪就寫入 FIFO（/tmp/prestore_pipe_xfer_to_criu）通知還原端 |
| cr-service.c | restore_using_req 改為迴圈：從第 RP 輪到最後一輪，依序切換映像目錄、呼叫 cr_pre_restore_tasks，再等待 FIFO 的「下一輪」訊號 | 逐輪還原的控制中心。本組唯一修改的 PCLive 原始碼在此：__wait_for_go_signal 每輪重新開啟 FIFO，若上一輪 writer 尚未關閉會讀到 EOF 而失敗（Reading from pipe failed），B 以 patch_fifo.sh 改為讀到 0 時重新開啟再讀 |
| prestore.c（新增） | 以 futex 向每個已建立的行程送出命令：切換映像目錄、套用更新、結束已消失的行程 | 讓還原中的行程樹跨輪次存活並逐輪更新 |
| cr-restore.c | 新增 prst_update_task_with_children、create_children_and_session(new_task) 等；初始化工作只在第一輪做，部分全域資訊只在最後一輪處理 | 把一次性的 restore 拆成「首輪建立＋後續更新」 |
| mem.c | 新增 VMA 跨輪比對（__vma_is_present、reset_vmas、clean_vmas）與頁面搬移（prst_read_pages、__prst_remap_pages） | 處理 VMA 在兩輪之間被縮放、分割、刪除或改權限的情況。程式註解列出 12 種情況，作者也註明部分情況尚未處理 |
| rst-fmalloc.c（新增） | 配置 1 GB 共享記憶體區域，供跨輪保存還原用的中繼資料 | 原版 CRIU 在單次 restore 內使用的暫存空間，改成能跨輪保留 |
| cr-dump.c | 新增 pre_dump_one_task_general 等，讓 pre-dump 依 --dump-info 也輸出行程樹、檔案、core 等非頁面資訊 | Destination 需要這些資訊才能提早建立行程。原版 pre-dump 只輸出記憶體頁面 |

另外，pc_live/criu/migration_agent/ 提供遷移代理程式，runc 也配合加入 --iterations、--rp 等參數。

與實驗失敗的關聯： B 的重現實驗中，連續 7 次 PCLive 遷移有 3 次失敗，restore.log 都是同一個錯誤：BUG at criu/mem.c:1568，接著 segfault。失敗發生在 Destination 的 restore，5 輪資料都已收完。該處位於 prst_read_pages 的 BUG_ON(!src_vma->e->is_deleted)，假設還原後續輪的頁時，鄰近 VMA 是「已刪除」的佔位。推測 Redis 在輪與輪之間改變了記憶體配置（VMA 合併／分裂），與作者註明「部分 VMA 變動情況尚未處理」相符，但尚未比對各輪的 VMA 資訊，屬推測。

# 優化（Optimization）：延遲還原點 k 的選擇

## 1. 動機

論文讓管理者自行指定從第 k 輪開始還原（delayed restoration，本組腳本中 k 即 RP）。論文的理由是：寫入密集的工作負載中，同一頁面可能在多輪間反覆變動，太早還原會重複寫入，而延遲還原可降低 Destination 的記憶體負擔。

本組原本計畫實作 Adaptive-k：以 profiling 遷移量測各輪的 dirty 資料量（predump_stats.csv 的 sent_kb），讀取密集時用 k = 1，寫入密集時延後還原。由於 xfer-server 啟動時就必須固定 --rp，流程須為「先跑一次 profiling 遷移 → 選 RP → 再跑正式遷移」，只改控制腳本，不改 CRIU 核心。

## 2. 實驗結果：固定 k 掃描

條件：PCLive、Redis 約 400 MB（400,000 筆 × 1 KB）、YCSB 限速 2,000 ops/s、5 輪遷移。RP = 1 每格 5 次，RP = 2、4 每格 3 次，數值為中位數（C 重新整理的 results/rp-sweep/summary_by_ratio.csv）。


| 讀:寫 | k (RP) | 次數 | Downtime | Destination 記憶體峰值 | Destination shmem 峰值 |
|---|---|---|---|---|---|
| 50:50 | 1 | 5 | 0.918 s | 1,848 MB | 40 MB |
| 50:50 | 2 | 3 | 0.915 s | 1,855 MB | 30 MB |
| 50:50 | 4 | 3 | 0.940 s | 1,944 MB | 736 MB |
| 10:90 | 1 | 5 | 1.118 s | 1,821 MB | 38 MB |
| 10:90 | 2 | 3 | 1.014 s | 1,879 MB | 53 MB |
| 10:90 | 4 | 3 | 1.040 s | 1,974 MB | 765 MB |

Downtime： 三種 k 的中位數都在 0.92–1.12 s，差距小於同組內的變動範圍，看不出差異。這與論文 §5.6「在寫入密集的 Redis 測試中延遲到第 4 輪不影響 downtime」一致。

記憶體： k = 4 的記憶體峰值比 k = 1 高約 100–150 MB，shmem 峰值從約 40 MB 升到約 750 MB。這與論文「延遲可降低記憶體負擔」的結果相反。

## 3. 討論：為什麼與論文不同

成因尚未驗證，可能因素如下：

寫入量太小： YCSB 限速 2,000 ops/s，即使 90% 為更新、每筆 1 KB，每秒最多也只改寫約 1.8 MB，相對於約 400 MB 的資料集很小。每輪重複變動的頁面不多，延遲還原能省下的重複寫入有限。

延遲需要暫存映像： k > 1 時，前 k − 1 輪的映像必須先留在 Destination 的 tmpfs（計入 shmem），等第 k 輪才被還原端讀取；k = 1 則邊收邊重建並釋放。RP = 4 的 shmem 峰值約 736–765 MB，接近 baseline 存放整份映像時的 619 MB，與此推測相符（未驗證）。

規模差異： 論文使用約 3.7 GB 資料與 1 Gbps 實體網路；本組為 400 MB、同一台電腦上的兩台 VM，只能比較趨勢。

對照：不限速寫入時 pre-copy 不收斂。 B 另以 650 MB、背景不限速寫入（熱點 100 MB）測試 9 次：第 1 輪 sent_kb 約 798,000 KB（整份），第 2 輪 650,000–772,000，第 3–5 輪 594,000–618,000，dirty 比例約 75–95%，每輪幾乎不下降。這才是論文所說「寫入密集」的情況；但此時 RP 的效果也看不出來，因為 final dump 本身就很重。

## 4. 結論與 k 的選擇建議

在本組環境中，延遲還原既沒有降低 downtime，也沒有節省記憶體，因此 k = 1 是有數據支持的選擇。本組不宣稱 Adaptive-k 能透過提高 k 節省記憶體。

依結果整理的選擇原則：

預設 k = 1：立即開始管線化還原，downtime 與記憶體都不比其他 k 差。

只有在每輪 dirty 資料量接近整份記憶體時才考慮提高 k：也就是大部分頁面每輪都被改寫，此時早期還原的工作會被後續輪次覆蓋。判斷方式是以 profiling 遷移計算 dirty 比例 ≈ 第 i 輪 sent_kb ÷ 第 1 輪 sent_kb（i = 2–4）。本組限速 YCSB 屬低 dirty 比例；B 的不限速測試約 75–95%，但該情況下 pre-copy 本身不收斂，應優先考慮減少迭代或限速，而不是單靠調整 k。

提高 k 前需確認 Destination 有足夠空間暫存 k − 1 輪的映像：本組量到暫存成本約 700 MB 以上。

## 5. 限制

RP = 2、4 各只有 3 次，樣本小。

只統計成功的遷移。B 的重現測試中 PCLive restore 連續 7 次有 3 次失敗（樣本小，且固定 50:50，不能當成一般失敗率）；全部批次中 48 個 tag 有 16 次重試（PCLive 14、baseline 2），RP 比較另有 6 次逾時重試。

未能測試 PCLiveG：其 final dump 在本組環境中失敗。

未取得可靠的逐輪 dirty 頁數：predump_stats.csv 的 pages_written、pages_scanned 欄位為空（display-stats 未輸出到 log，原因未查），只能以 sent_kb（含 metadata）估計。因此 Adaptive-k 規則未實際執行，改以固定 k 掃描呈現。

不使用 PCLive 的 restore time 與吞吐量圖，因為這兩項量測不具比較意義。

