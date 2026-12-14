# Demo 操作步驟與排錯

> 2026-12-03｜所有指令皆實測過。標「實測輸出」的是真實終端機內容；標「預期畫面」的是依腳本邏輯整理、尚未逐字貼上的輸出。環境細節見 `../runbook/setup-and-experiment-log.md`。

## 0. Demo 要呈現什麼

同一個 Redis container 從 **Source VM 即時遷移到 Destination VM**，比較兩種做法：

| 版本 | 做法 | 重點 |
|---|---|---|
| **baseline**（原版 CRIU） | 4 輪 pre-dump 只送記憶體頁；最後一輪才送其餘狀態，destination **收完才一次 restore** | restore 全部算進 downtime |
| **PCLive** | 每輪 destination 的 `xfer-server` 就邊收邊重建（pipelined restore） | 最後一輪只套用差異 → downtime 短 |

Demo 結尾畫面：兩版的 downtime 數字＋在 destination `get hello` 讀到遷移前寫的資料。

**Demo 分三段**（由簡到繁，可只錄 Demo 1、2）：
- Demo 1：baseline（手動 5 步）
- Demo 2：PCLive（手動 5 步）
- Demo 3：帶 YCSB 負載的自動化版本（一個指令，約 3.6 分鐘）

---

## 1. 實驗環境

| 項目 | 設定 |
|---|---|
| 主機 | Windows 11 + VirtualBox 7.2.20（**需關 Hyper-V**：`bcdedit /set hypervisorlaunchtype off` 後重開機） |
| VM ×2 | Ubuntu 20.04.6、kernel 5.15、6GB RAM、2 vCPU；帳號 `student`（密碼另行提供） |
| 網路 | NAT 網路 `pclive` 10.0.50.0/24：Source **10.0.50.3**、Destination **10.0.50.4** |
| 登入 | Windows：`ssh -p 2222 student@127.0.0.1`（Source）、`ssh -p 2223 student@127.0.0.1`（Destination） |
| 共享磁碟 | Source NFS 匯出 `/srv/pclive/rootfs` → Destination 掛在 `/mnt/pclive/rootfs` |
| Container | Alpine 3.19 + Redis（port 6379，host 網路），bundle 在 `/srv/pclive/rootfs` |
| 遷移參數 | 5 輪（4 pre-dump + 1 final dump）、輪間隔 `ROUND_GAP=2` s、PCLive `RP=1` |
| 腳本 | 兩台 `~/b_scripts/`：`config.env`、`switch_variant.sh`、`dst_start_server.sh`、`src_migrate.sh`、`ycsb_trial.sh`、`ycsb_batch.sh` |

**錄影建議版面**：左 Source 終端機、右 Destination 終端機，同時入鏡。**提示字元會告訴你在哪台**：`student@pclive-source` 是 Source，`student@pclive-destination` 是 Destination。Windows 的 `PS C:\...>` 只用來 scp 和 ssh 登入。

---

## 2. 開錄前準備（不用入鏡）

### 2-1 開機與登入
1. VirtualBox 開兩台 VM。
2. Windows PowerShell 開兩個視窗：
   ```powershell
   ssh -p 2222 student@127.0.0.1    # Source
   ssh -p 2223 student@127.0.0.1    # Destination
   ```

### 2-2 確認 NFS 有掛（Destination）
```bash
mountpoint /mnt/pclive/rootfs
```
- 預期：`/mnt/pclive/rootfs is a mountpoint`
- 沒掛：
  ```bash
  sudo mount -t nfs 10.0.50.3:/srv/pclive/rootfs /mnt/pclive/rootfs
  ```

### 2-3 同步腳本（Windows 端有更新才需要）
Windows PowerShell，在 `final\scripts` 資料夾：
```powershell
foreach($p in 2222,2223){ scp -P $p *.sh config.env student@127.0.0.1:~/b_scripts/ }
```
兩台 VM 各執行（修 Windows 換行與唯讀權限）：
```bash
cd ~/b_scripts && chmod u+w * && sed -i 's/\r$//' *.sh config.env && chmod +x *.sh
```

### 2-4 確認免密碼 SSH（baseline 與 Demo 3 需要，已設好）
Source：
```bash
ssh -o BatchMode=yes student@10.0.50.4 echo ok
```
預期：`ok`。Destination 連 Source 同理（Demo 3 用）：
```bash
ssh -o BatchMode=yes student@10.0.50.3 echo ok
```

### 2-5 確認時鐘同步（兩台，downtime 是跨機器的時間差）
```bash
chronyc tracking | grep -E "System time|Leap"
```
預期：`System time` 在毫秒等級以內。

### 2-6 確認目前裝的版本與 RP
```bash
grep -E "^(VARIANT|RP)=" ~/b_scripts/config.env
```
**Demo 前把 `RP` 改回 1**（YCSB 批次與 RP 測試會改動它）：
```bash
sed -i 's/^RP=.*/RP=1/' ~/b_scripts/config.env
```
兩台都要做。

---

## 3. Demo 1：baseline

**3-1 兩台切版本**（Source 和 Destination 各跑）
```bash
cd ~/b_scripts && sudo ./switch_variant.sh baseline
```

**3-2 Destination 清理上一次遷過來的 redis**（⚠️ 第一行必須是 `0` 才能執行第二行）
```bash
sudo grep -c criu-root /proc/mounts
```
```bash
sudo runc kill redis KILL; sleep 1; sudo runc delete -f redis
```
- 第一次跑、本來就沒有 redis：第二行會印出 `container redis does not exist` 之類的訊息，可忽略。
- 第一行不是 `0`：**不要執行第二行**，先看「7. 排錯」的 7-1。

**3-3 Source 啟動 redis 並寫入資料**
```bash
cd /srv/pclive/rootfs && sudo runc delete -f redis; sudo runc run -d redis && sleep 1 && redis-cli set hello baseline
```
預期最後一行：`OK`

**3-4 Destination 啟動接收端**（會停在「第 1 輪 page-server」等待，不要關）
```bash
cd ~/b_scripts && sudo ./dst_start_server.sh
```

**3-5 Source 開始遷移**
```bash
cd ~/b_scripts && sudo rm -f /var/tmp/pclive_results/*.ts && sudo ./src_migrate.sh
```

**3-6 驗證（Source 或 Destination 任一台）**
```bash
redis-cli -h 10.0.50.4 get hello
```
預期：`"baseline"`

### 實測輸出（2026-12-01，Source，baseline）
```
[src] migration_begin = ...
[src] predump_1_begin = 1796132731.982500258
[src] predump_1_end = 1796132732.379080879
[src] predump_2_begin = 1796132734.384305437
[src] predump_2_end = 1796132734.608394987
[src] predump_3_begin = 1796132736.611766615
[src] predump_3_end = 1796132736.852787315
[src] predump_4_begin = 1796132738.875006217
[src] predump_4_end = 1796132739.127555382
[src] downtime_begin = 1796132741.147495523
[src] final_dump_end = 1796132741.410940860
[src] 等待 destination 服務恢復…
[src] service_up = ...
[src] variant=baseline iterations=5 rp=1 downtime=1.085714470s
```
（`...` 為該次沒有保留的時間戳；其餘行是實際貼上的內容。）

### 預期畫面（Destination）
```
[dst] 第 1 輪 page-server，port=5050
...
[dst] 第 5 輪 page-server，port=5050
[dst] 記憶體頁收完，等 source 傳其餘 image…
[dst] runc restore
[dst] 完成。
```

---

## 4. Demo 2：PCLive

**4-1 兩台切版本**
```bash
cd ~/b_scripts && sudo ./switch_variant.sh pclive
```

**4-2 Destination 清理**：同 3-2（先確認 `0`）
```bash
sudo grep -c criu-root /proc/mounts
```
```bash
sudo runc kill redis KILL; sleep 1; sudo runc delete -f redis
```

**4-3 Source 啟動 redis**（注意這次寫 `pclive`）
```bash
cd /srv/pclive/rootfs && sudo runc delete -f redis; sudo runc run -d redis && sleep 1 && redis-cli set hello pclive
```

**4-4 Destination 啟動接收端**（顯示「啟動 xfer-server …」後等待）
```bash
cd ~/b_scripts && sudo ./dst_start_server.sh
```

**4-5 Source 開始遷移**
```bash
cd ~/b_scripts && sudo rm -f /var/tmp/pclive_results/*.ts && sudo ./src_migrate.sh
```

**4-6 驗證**
```bash
redis-cli -h 10.0.50.4 get hello
```
預期：`"pclive"`

### 實測輸出（2026-12-01，Source，PCLive）
```
[src] predump_1..4 每輪約 0.3 s（輪間隔 ROUND_GAP=2 s）
[src] downtime_begin → service_up
[src] variant=pclive iterations=5 rp=1 downtime=.393454744s
```
（這是當時整理過的摘要，不是逐行輸出；實際會像 3-5 一樣印出每個 `[src] xxx = 時間戳`，最後一行格式相同。）

---

## 5. Demo 3：YCSB 負載下的遷移（自動化，Destination 執行）

client（YCSB、PING 探測、monitor）放在 **Destination**，連 Source `10.0.50.3`；遷移後 YCSB 連線被關閉是預期行為，PING 會自動改連 Destination。

### 5-1 一次性準備（Destination，只做一次）
```bash
~/pclive_scripts/install_deps.sh
```
作用：安裝 YCSB 0.17.0 等依賴。再確認免密碼 sudo（兩台）：
```bash
echo 'student ALL=(ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/pclive
```

### 5-2 單次（約 3.6 分鐘：load 約 1.8 分鐘＋YCSB 90 s＋收尾）
Destination，**不要加 sudo**：
```bash
cd ~/b_scripts && sudo grep -c criu-root /proc/mounts
```
確認 `0` 後：
```bash
cd ~/b_scripts && TARGET_OPS=2000 ./ycsb_trial.sh pclive 90 1 demo_pclive
```
再跑 baseline 對照：
```bash
cd ~/b_scripts && TARGET_OPS=2000 ./ycsb_trial.sh baseline 90 1 demo_baseline
```
參數：`<版本> <讀取%> <RP> <tag>`；`TARGET_OPS=2000` 是 YCSB 限速（必須設）。

### 5-3 看結果
```bash
cat ~/pclive-results/demo_pclive/STATUS
cat ~/pclive-results/demo_pclive/events.txt
head -20 ~/pclive-results/demo_pclive/ping_summary.txt
```
- `STATUS` 要是 `OK`。
- `events.txt` 有 `iter_start 5`、`last_byte_received`、`restore_end` 三行；downtime = `restore_end − iter_start 5`。
- `ping_summary.txt` 的最長中斷應與 downtime 接近。

### 實測輸出（2026-12-03，Destination，PCLive，`ycsb_trial.sh pclive 90 1 demo_pclive`）
```
[ycsb_trial 05:31:23] 切換 pclive、RP=1
[ycsb_trial 05:31:26] YCSB load RECORDS=400000
[2026-12-03 05:31:26.383] YCSB load  records=400000 read:update=90:10 -> /home/student/pclive-results/demo_pclive_load
[OVERALL], RunTime(ms), 116660
[OVERALL], Throughput(ops/sec), 3428.7673581347503
[INSERT], Operations, 400000
dbsize 400002 expected 400000
[ycsb_trial 05:33:23] trial：read=90% TARGET_OPS=2000 MIGRATE_AT=15
[2026-12-03 05:33:23.323] monitor started on pclive-destination -> /home/student/pclive-results/demo_pclive/pclive-destination
[2026-12-03 05:33:23.347] YCSB run  records=400000 read:update=90:10 -> /home/student/pclive-results/demo_pclive
ping log -> /home/student/pclive-results/demo_pclive/ping.csv
system used MB: min 1067  peak 1850  (samples 32)
Shmem peak MB : 619
criu           peak CPU   72.0%  peak RSS    616.0 MB
redis-server   peak CPU    3.0%  peak RSS    612.4 MB
[2026-12-03 05:33:55.297] OK -> /home/student/pclive-results/demo_pclive
[ycsb_trial 05:33:55] destination hello=demo_pclive（預期 demo_pclive）dbsize=400002（至少 400000）
```
`events.txt`：
```
migrate_start 1796304818.327059216
iter_start 5 1796304832.607021692
last_byte_received 1796304833.240973143
restore_end 1796304833.250606670 rc=0
migrate_end 1796304834.687127830 rc=0
```
downtime ＝ 1796304833.250606670 − 1796304832.607021692 ＝ **0.644 s**（`migrate.log` 的 `[src] variant=pclive iterations=5 rp=1 downtime=.643584978s`）。

PING 中斷（`ping_summary.json`，ms）：`[427.7, 271.5, 156.6, 243.2, 611.4, 73.4, 111.2, 52.6, 148.4, 70.8]`。其中最後的幾筆是 final dump 之後的服務切換；前面約 150–600 ms 的中斷是**每輪 pre-dump 會短暫凍結 container**（PCLive 的 pre-dump 約 0.3 s），不是 downtime。

> 注意：這次是第 2 次嘗試才成功。第 1 次 PCLive 的 restore 逾時（`FAILED: migration rc=124`、`redis did not recover`、`hello 不符`），見第 7-5 節。

### 實測輸出（2026-12-03，Destination，baseline，`ycsb_trial.sh baseline 90 1 demo_baseline`）
```
[ycsb_trial 05:34:04] 切換 baseline、RP=1
[ycsb_trial 05:34:07] YCSB load RECORDS=400000
[ycsb_trial 05:35:57] trial：read=90% TARGET_OPS=2000 MIGRATE_AT=15
[2026-12-03 05:35:57.929] YCSB run  records=400000 read:update=90:10 -> /home/student/pclive-results/demo_baseline
[OVERALL], RunTime(ms), 90019
[OVERALL], Throughput(ops/sec), 1998.4336640042657
[READ], Operations, 161833
[READ], AverageLatency(us), 514.2639202140479
[UPDATE], Operations, 18064
system used MB: min 1083  peak 2341  (samples 192)
Shmem peak MB : 619
criu           peak CPU   46.0%  peak RSS    592.3 MB
```
`events.txt`：
```
migrate_start 1796304972.905857153
iter_start 5 1796305147.726228611
last_byte_received 1796305148.841021914
restore_end 1796305149.570271285 rc=0
migrate_end 1796305150.684186590 rc=0
```
downtime ＝ **1.844 s**（`[src] variant=baseline iterations=5 rp=1 downtime=1.844042674s`）；PING 最長中斷 **1833 ms**，與 downtime 吻合。

> 這次 baseline 從 `migrate_start` 到第 5 輪開始花了約 175 秒（pre-dump 輪很慢，原因未查），所以 PING 取樣數是 PCLive 的 5 倍多；downtime 本身（final dump 開始之後）不受影響。YCSB 這次有跑完 90 s 並產生摘要，但其他 trial 多半沒有（見 `../experiments/ycsb-results-and-limitations.md` 限制第 2 點）。單次數字波動大（這次 baseline 1.844 s、PCLive 0.644 s），報告請用批次的中位數。

完整原始輸出已存成 `results/raw/demo_pclive_output.txt`、`results/raw/demo_baseline_output.txt`。

### 實測數據（400MB、90% 讀、2000 ops/s、單次）
| 版本 | downtime | PING 最長中斷 |
|---|---|---|
| baseline | 2.747 s | 2.73 s |
| PCLive | 0.775 s | 0.74 s |

### 5-4 批次（5 種讀寫比 × 5 次 × 2 版，約 3.5 小時）
```bash
cd ~/b_scripts && nohup bash -c 'export TARGET_OPS=2000 RECORDS=400000; ./ycsb_batch.sh pclive 1 5; ./ycsb_batch.sh baseline 1 5' > ~/batch.log 2>&1 &
```
查進度：
```bash
date; grep -E "=====|OK ->|FAILED|TIMEOUT" ~/batch.log | tail -3; cat ~/pclive-results/failed.txt 2>/dev/null
```
- 已 `OK` 的 tag 會略過，中斷後可重跑同一行；失敗自動重試最多 3 次，仍失敗記到 `failed.txt`。
- 批次期間**不要**在兩台 VM 上手動做遷移，也不要讓 Windows 睡眠。

---

## 6. 實測數據（閒置與大資料量）

### downtime 比較（2026-12-01，閒置 Redis）
| 版本 | downtime | 資料保留 |
|---|---|---|
| baseline | **1.086 s** | ✅ |
| PCLive（RP=1） | **0.33–0.39 s**（多次） | ✅ |
| 改善 | 約 **2.8×** | |

### baseline 各階段時間（由 source 時間戳計算）
| 階段 | 時間 |
|---|---|
| pre-dump 第 1–4 輪 | 0.40 / 0.22 / 0.24 / 0.25 s（每輪間隔 2 s） |
| final dump（container 凍結開始 = downtime 起點） | 0.26 s |
| 傳送其餘 image（rsync） | 0.67 s |
| destination restore → Redis 回應 PING | 0.15 s |
| **downtime 合計** | **1.09 s** |

> 解讀：baseline 必須等全部狀態傳完才開始 restore，傳輸＋restore 都卡在 downtime 裡；PCLive 在前幾輪已把 container 重建好，最後只需套用最後一輪差異。

### 650MB 資料（632K keys × 1KB，2026-12-01）
寫入：
```bash
redis-benchmark -t set -n 1000000 -r 1000000 -d 1000 -P 16 -q; redis-cli set hello big
```
| 版本 | 第 1 輪 pre-dump | downtime | 其中 restore | 資料保留 |
|---|---|---|---|---|
| baseline | 2.82 s | **1.761 s** | 0.83 s | ✅ |
| PCLive | 9.15 s | **0.348 s** | — | ✅（dbsize 632267、`get hello`=big） |
| 改善 | | 約 **5.1×** | | |

> 重點：資料量從閒置變成 650MB，baseline 的 restore 從 0.15 s 增加到 0.83 s；PCLive 維持約 0.35 s。PCLive 第一輪較慢，是因為它在 pre-dump 階段就送 metadata 並開始重建，但這段不算 downtime。

### 正式數據：`run_experiment.sh` 各 5 次（650MB、無寫入負載，2026-12-01）
| 版本 | downtime 中位數 | 平均 | 範圍 | restore 中位數 | 目的端記憶體增加 |
|---|---|---|---|---|---|
| baseline | **2.064 s** | 2.691 s | 1.936–5.389 s | 1.01 s | 約 780 MB |
| PCLive | **0.471 s** | 0.511 s | 0.466–0.670 s | — | 約 780 MB |
| 改善 | **約 4.4×** | | | | |

重跑（Source，先確認 Destination 已清理）：
```bash
cd ~/b_scripts && sudo ./run_experiment.sh pclive 5 1 fill
```
```bash
cd ~/b_scripts && sudo ./run_experiment.sh baseline 5 1 fill
```
結果在 Source `/var/tmp/pclive_results/experiments.csv`。

### 量測定義
- **downtime**：Source final dump 開始（container 凍結）→ Source 每 10 ms `redis-cli -h 10.0.50.4 ping` 第一次成功
- 時間戳存在 Source `/var/tmp/pclive_results/*.ts`，每次結果累加到 `summary.csv`
- YCSB 版本（Demo 3）：downtime = `events.txt` 的 `restore_end − iter_start 5`

---

## 7. 排錯

### 7-1 ⚠️ 最重要：criu-root 殘留掛載（絕對不要略過）
**風險**：Destination 的 `/run/runc/redis/criu-root` 仍掛載時執行 `runc delete`，會穿過 NFS 把 **Source 的 rootfs 刪光**（症狀：Source `/srv/pclive/rootfs` 只剩 `dev proc sys`）。

每次清理前的檢查（Destination）：
```bash
sudo grep -c criu-root /proc/mounts
```
- `0`：可以繼續。
- 不是 `0`：先卸載，再確認變 `0`：
  ```bash
  sudo grep criu-root /proc/mounts | awk '{print $2}' | sort -r | xargs -r -n1 sudo umount -l
  ```
  ```bash
  sudo grep -c criu-root /proc/mounts
  ```

**已經被刪光時還原**（Source）：
```bash
sudo tar -xzf /srv/pclive/bundle-backup.tar.gz -C /srv/pclive/rootfs
```
```bash
ls /srv/pclive/rootfs
```
預期看到 `bin dev etc ... config.json` 等完整內容，不只 `dev proc sys`。

### 7-2 錯誤對照表
| 現象 | 原因／處理 |
|---|---|
| `criu not in PATH` / `--criu ignored` | runc 只從 PATH 找 criu → 重跑 `sudo ./switch_variant.sh <版本>`（兩台） |
| `請先執行：sudo install -m755 ... /usr/local/sbin/criu` | 版本沒切換成功 → 同上 |
| `Can't lookup mount ... /dev/pts/N` | redis 繼承了 SSH 終端機；用 `setup_bundle.sh` 建的 bundle（stdio 接 `/dev/null`） |
| `No mountpoints-12.img` / `No utsns-11.img` | pre-dump 的 `--dump-info` 不夠；清單為 `pstree mm pages_and_map files fdinfo ids cgroup mountpoints other-ns fs`（`src_migrate.sh` 已設好） |
| `Can't bind xfer server: Address already in use` | 上次的 xfer-server／runc restore 還活著；`dst_start_server.sh` 會自動清，仍出現時手動清（見 7-3） |
| `Reading from pipe failed` / 卡在某輪 | 輪與輪太快，destination 的 FIFO 訊號相撞 → `config.env` 的 `ROUND_GAP=2`；仍偶發就在 Destination 執行一次 `./patch_fifo.sh`（修補後重編 criu） |
| pre-dump 卡住、有 `memfd:CRIUMFD` | 之前中斷過 dump → 重啟 Source 的 redis（3-3 那行） |
| `mountpoint: Permission denied` | `/run/runc` 只有 root 可讀 → 加 `sudo` |
| `Host key verification failed` / `dst→src 免密碼 ssh 未設` | 該方向沒連過或沒設 key → 在出問題的那台執行 `ssh student@<對方IP>` 輸入 yes 一次，再 `ssh-copy-id student@<對方IP>`。**不要重新產生已存在的 key**（`ssh-keygen` 問 Overwrite 要回 `n`） |
| `load 失敗`（Demo 3） | YCSB 沒裝 → 執行 `~/pclive_scripts/install_deps.sh` |
| `STATUS` 為 `FAILED: ycsb produced no summary` | 舊版 `trial_run.sh`；用有 `ALLOW_YCSB_FAIL` 的版本（`ycsb_trial.sh` 已自動設） |
| Demo 3 的 `destination 沒有 listen` | Destination 接收端沒起來 → `tail -20 /tmp/dst_run.log` |

### 7-3 完整重置（卡住、不知道狀態時）
Destination：
```bash
pkill -f ycsb_batch.sh; pkill -f ycsb_trial.sh; sudo pkill -9 -f '[r]unc restore|[c]riu swrk|[c]riu xfer-server'
```
```bash
sudo grep criu-root /proc/mounts | awk '{print $2}' | sort -r | xargs -r -n1 sudo umount -l
```
```bash
sudo grep -c criu-root /proc/mounts
```
必須是 `0`。Source：
```bash
sudo pkill -9 -f src_migrate.sh; sudo pkill -9 -f 'criu dump'; echo done
```
> `pkill -f` 有時會比對到自己的 shell 而印出 `Killed`，無害，可忽略。

### 7-4 看 log
- Destination 接收端：`sudo tail -30 /var/tmp/pclive_work/dst_*.log`
- restore 失敗細節：
  ```bash
  sudo tail -20 $(sudo find /var/tmp/pclive_work /mnt/pclive_img -name restore.log | head -1)
  ```
- Demo 3 單次 trial：`cat ~/pclive-results/<tag>/migrate.log`、`cat ~/pclive-results/<tag>/STATUS`
- pre-dump 每輪傳送量：Source `cat /var/tmp/pclive_results/predump_stats.csv`

### 7-5 已知的偶發失敗（PCLive，重跑通常可過）
| 現象 | 判斷 | 處理 |
|---|---|---|
| Destination `restore.log` 末行 `Error (criu/cr-restore.c:1537): ... killed by signal 11` 且前面有 `BUG at criu/mem.c:1568` | PCLive 的 pipelined restore 假設目標 VMA 的鄰居是已刪除的 VMA，但 Redis 在輪與輪之間改變了記憶體配置 → 約每數十次遷移出現 1 次。**Demo 時遇到：用 7-3 重置後重跑即可** | 7-3 → 重做 4-3 起 |
| 遷移卡住不結束（Source 的 `src_migrate.sh` 不動、Destination 有 `runc restore` 在跑） | 上一列的 segfault 後 runc 不退出。批次腳本有 240 秒逾時自動處理；手動 Demo 要自己重置 | 7-3 |
| downtime 異常大（約 20 s），`restore.log` 在 `Switching to new ns to clean ghosts` 與 `Unlock network` 之間靜默 | 原因未查出（出現 1 次，未重現） | 重跑；錄影時若遇到就重錄 |
| pclive_g 的 final dump 失敗 | 作者實作缺陷（`cr-dump.c` 的 `dump_aio_ring_flag` 暫時解法），**Demo 不放 pclive_g** | 不處理 |

---

## 8. 錄影時的注意事項

- 每次跑之前都要清 `.ts`（3-5／4-5 已包含），否則會讀到舊時間戳。
- 切版本後 Source 的 redis **一定要重啟**（3-3／4-3），用該版 runc 啟動。
- Windows 不要睡眠、VirtualBox 不要暫停 VM：曾因此讓一個遷移卡住 2 小時。
- 錄 Demo 前把 `RP` 設回 1（2-6）。
- 也可以不手動操作，改用 `sudo ./run_experiment.sh pclive 1 1 fill`，一個指令跑完一次並驗證（見 `scripts/migration/run_experiment.sh` 檔頭說明）。
- 建議錄影順序：先錄 Demo 1、B（各約 1 分鐘）；Demo 3 約 3.6 分鐘，建議只錄 `STATUS`／`events.txt`／`ping_summary.txt` 的結果與 trial 開頭，中間等待剪掉。

## 9. 待補
- [x] pclive_g：final dump 失敗（詳見 `../runbook/setup-and-experiment-log.md` 第 7 節），Demo 不放
- [x] YCSB 整合（單次與批次腳本，12/02）
- [x] YCSB 批次完整數據（50/50 OK）與圖表：見 `../experiments/ycsb-results-and-limitations.md`、`results/ycsb/`
- [x] RP = 1 / 2 / 4 比較（限速 YCSB）：見 `../experiments/ycsb-results-and-limitations.md` 的 RP 一節，downtime 無明顯差異，shmem 隨 RP 上升
- [x] Demo 3 的完整終端機輸出（12/03，已貼在第 5 節；原始檔在 `results/raw/`）
