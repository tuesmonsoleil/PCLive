# PCLive 重現實驗：量測腳本（Redis + YCSB）

重現 PCLive（SoCC'24）第 5 節 Redis 部分：用 YCSB 在不同讀寫比下對 Redis container 施加負載，
量測遷移時的 downtime、restore time、PING 中斷、CPU／記憶體，並畫出仿 Fig. 7 / 11 / 12 的圖。

## 架構

```
Windows 主機 ──ssh──> Source VM (192.168.152.130)      Redis container (runc), NFS server
   │                  Destination VM (192.168.152.131)  YCSB + PING client, NFS client
   └ win_batch.sh 批次控制、plot_results.py 畫圖
```

- Redis 跑在 Source 的 runc container 裡，使用 host 網路，bundle 放在 NFS 共享的 `/srv/pclive/rootfs/redis`。
- 兩台 VM 都把這個 NFS 目錄放在**同一個路徑** `/srv/pclive/rootfs`。
- YCSB 和 PING 目前從 Destination 發出。正式量測 Destination 的 CPU 時，建議改從 Windows 主機發出。

## 從零開始的步驟

### 0. 前置
- 兩台 Ubuntu 20.04 VM，同一個虛擬網路，使用者 `student`。
- 兩台都依 PCLive repo 的 `runc_installation.md` 編好 `~/PCLive/{baseline,pc_live,pc_live_g}`，各含 criu 和 runc。
- 把這個 `scripts/` 資料夾複製到兩台 VM 的 `~/scripts`。
- IP 不同時，修改 `env.sh` 的 `REDIS_HOST`（Source IP），以及 `win_batch.sh` 的 `SRC` / `DST`。

### 1. 系統設定（每台各跑一次，可重複執行）
```bash
# Source VM
cd ~/scripts && ./setup_vm.sh source 192.168.152.130 192.168.152.131
# Destination VM
cd ~/scripts && ./setup_vm.sh destination 192.168.152.130 192.168.152.131
# 只看目前狀態
./setup_vm.sh check
```
`setup_vm.sh` 會完成：
- 安裝相依套件和 YCSB。
- 把 `skip-in-flight` 寫進 `/etc/criu/runc.conf`。
- 建立 `/usr/local/sbin/criu` symlink。
- Source：設定 NFS export、安裝 docker。
- Destination：掛載 NFS 並寫入 fstab。

### 2. 建立並啟動 Redis container（Source）
```bash
./setup_redis_container.sh build    # 只需一次
./setup_redis_container.sh start
./setup_redis_container.sh status
```

### 3. 載入資料（Destination，約 4～5 分鐘）
```bash
redis-cli -h 192.168.152.130 flushall      # 會清空 Redis
./run_ycsb.sh load                          # RECORDS 預設 1,000,000
```
看到 `dbsize 1000001 expected 1000000` 即為成功。多出的 1 是 YCSB 自己的 key。

### 4. 跑實驗（Windows，用 Git Bash）
Windows 要有 `~/.ssh/pclive` 金鑰，能直接 ssh 進兩台 VM。
```bash
cd scripts
DURATION=60 ./win_batch.sh base 5 90 80 50 20 10          # 不遷移的基準實驗，約 30 分鐘
DURATION=20 ./win_batch.sh test 1 90                       # 快速試一次
MIGRATE_CMD='<遷移指令>' MIGRATE_AT=30 ./win_batch.sh mig_pc_live 5   # 正式實驗（等遷移腳本）
```
結果會自動複製到 `../results/<prefix>_r<讀比例>_<第幾次>/`。

### 5. 畫圖（Windows，PowerShell 或 Git Bash；需要 `pip install matplotlib`）
```bash
python plot_results.py --groups base --host pclive-source
python plot_results.py --groups mig_baseline mig_pc_live mig_pc_live_g \
       --labels baseline PCLive PCLive-G --timeline-ratio 90 --window -15 30
```
輸出到 `../results/plots/<groups>/`：圖檔（png）、`summary.csv`、`summary_by_ratio.csv`。

## 各腳本用途

| 腳本 | 在哪跑 | 用途 |
|---|---|---|
| `env.sh` | — | 共用參數：IP、資料量、讀寫比、執行時間、取樣間隔 |
| `setup_vm.sh` | 兩台 VM | 系統設定（見步驟 1） |
| `install_deps.sh` | 兩台 VM | 相依套件和 YCSB（`setup_vm.sh` 會呼叫） |
| `setup_redis_container.sh` | Source | 建立、啟動、停止 Redis container |
| `run_ycsb.sh` | Destination | `load`（含筆數檢查）／`run <讀%>` |
| `ping_probe.py` | Destination | 每 10 ms 送一次 Redis PING，記錄 RTT 和失敗 |
| `analyze_ping.py` | Destination | 從 ping.csv 算出中斷時間，標出沒恢復的情況 |
| `monitor.sh` | 兩台 VM | 每秒記錄 CPU、記憶體、Shmem，以及 criu/runc/redis 各自的 CPU/RSS |
| `trial_run.sh` | Destination | 一次實驗：監控 + PING + YCSB，可在中途插入遷移指令 |
| `cr_local.sh` | Source | 單機 checkpoint → restore（量測流程的驗證、§5.7 單機實驗的基礎） |
| `win_batch.sh` | Windows | 批次跑多次實驗，讀寫比交錯執行，並把結果收回 |
| `plot_results.py` | Windows | 彙整統計並畫圖 |

## 給遷移腳本的約定：`events.txt`

每次實驗的結果資料夾裡有一個 `events.txt`，一行一個事件：`<名稱> <epoch 秒> [rc=N]`。
畫圖腳本用它算出論文定義的兩個指標。遷移腳本請在以下時間點寫入（用 `$(date +%s.%N)`）：

| 寫法 | 在哪台 | 時間點 |
|---|---|---|
| `iter_start <N> <ts>` | Source | 第 N 輪開始（必須有 `iter_start 5`） |
| `iter_end <N> <ts>` | Source | 第 N 輪結束（選填） |
| `last_byte_received <ts>` | Destination | 收到最後一個 byte |
| `restore_end <ts> rc=<N>` | Destination | container 恢復運作 |

- **Downtime** = `restore_end` − `iter_start 5`
- **Restore time** = `restore_end` − `last_byte_received`
- 任一行的 `rc` 不是 0 時，該次實驗會被判為失敗、不計入。
- 兩台 VM 的時鐘有 NTP 同步，兩邊的時間戳可以直接相減。

遷移腳本由 `trial_run.sh` 在 Destination 上呼叫（`MIGRATE_CMD`）。它的 stdout/stderr 會存進 `migrate.log`，回傳值不是 0 時，該次實驗會被標為 FAILED。

## 已知的注意事項

- **這個 runc 會忽略 `--criu PATH`**，一律執行 PATH 裡的 `criu`。切換版本要改 `/usr/local/sbin/criu` 這個 symlink（`cr_local.sh` 會自動切換）。
- **有負載時 dump 會因為 `In-flight connection` 失敗**：`/etc/criu/runc.conf` 要有 `skip-in-flight`。runc 沒有對應的參數。
- **加上 `--tcp-established`**，YCSB 原有的連線在還原後可以直接沿用。
- **跨機遷移時，container 的 IP 不會跟著搬**（container 用的是 host 網路）。遷移後服務位址怎麼切換，仍待決定。
- 吞吐量在各讀寫比下都約 8,200 ops/s，瓶頸在 client 端：4 threads × 約 0.48 ms 延遲。要更高的吞吐量，請調高 `THREADS`。
- `procs.csv` 的時間只有時:分:秒。要和其他資料對齊時，請用 `cpu.csv` 和 `meminfo.csv`，這兩個是 epoch 時間。

## 目前結果（`../results/`）

- `base_r*_*`：100 萬筆、5 種讀寫比 × 5 次、不遷移。全部 OK，吞吐量約 8,200 ops/s，PING 中斷為 0。
- `cr_local_r90_2`：baseline CRIU 單機 checkpoint/restore（10 萬筆）。時間戳算出的 downtime 是 1.32 秒，PING 量到 1.28 秒，YCSB 請求全部成功。
- 圖表放在 `plots/base/`。
