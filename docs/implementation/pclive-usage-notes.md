# PCLive 使用方式與原始碼閱讀筆記

來源：已 clone 到 `PCLive_repo/`，以下全部從原始碼讀出，**尚未實際執行驗證**。

## 結論

README 沒寫的遷移指令其實在程式碼裡。PCLive 不是靠 `criu page-server`，而是新增了 **`criu xfer-server`** 子命令（destination 端），runC 的 `checkpoint` 加了 `--xfer-server` 把 dump 送過去。

| 項目 | 位置 |
|---|---|
| destination 的 xfer-server 子命令 | `pc_live/criu/criu/crtools.c:286-338` |
| xfer-server 自動呼叫 `runc restore` | `pc_live/criu/criu/page-xfer.c:2190-2260` |
| source 端 runc 新增旗標 | `pc_live/runc/checkpoint.go:45-50` |
| destination 端 runc restore 新增旗標 | `pc_live/runc/restore.go:99-112` |

## 關鍵旗標

**Destination：`criu xfer-server`**
- `--iterations N`：pre-copy 輪數（必填，≤ 15）
- `--rp K`：**從第 K 輪開始 pipelined restore**。這就是論文的 delayed restoration 參數 k（必填）
- `--no-prestore`：關閉 pipelined restore（等同 one-shot）
- 沒加 `--no-prestore` 時必須給 `-B|--bundle-dir`（container rootfs/bundle 路徑）與 `-C|--cname`（container 名稱）
- 另有 `--address`、`--port`、`-D`（image 目錄）、`--use-mmap`

xfer-server 收到資料後，會自己 fork 出 `/usr/local/sbin/runc restore --bundle ... --image-path <dir>/1 --iterations N --rp K --auto-dedup --tcp-established <name>`，所以 destination 不需要手動呼叫 restore。

**Source：`runc checkpoint`**
- `--xfer-server ADDR:PORT`：送往 destination 的 xfer-server
- `--dump-info INFO`（可重複）：pre-dump 時只 dump 指定資訊。可用值：`pages_and_map`、`cgroup`、`core`、`cpuinfo`、`fdinfo`、`files`、`fs`、`ids`、`mm`、`mountpoints`、`pstree`（還可能有更多，見 `crtools.c:440-`）
- `--pre-dump`、`--parent-path`、`--leave-running`、`--tcp-established`、`--auto-dedup`、`--work-path`、`--image-path`：沿用原本 runC
- `--iterations`、`--rp`：runc 原始碼也有這兩個欄位（`checkpoint.go:141-142`）

## 預期流程（推測，需實測）

1. Destination：`criu xfer-server --iterations 5 --rp 1 -D <imgdir> --address <ip> --port <p> -B <bundle> -C redis`
2. Source：連續 `runc checkpoint --pre-dump --xfer-server <ip>:<p> --dump-info ... <name>`（第 2 輪起加 `--parent-path`），共 4 輪
3. Source：最後一次 `runc checkpoint --xfer-server <ip>:<p> ...`（不加 `--pre-dump`，不加 `--leave-running`）
4. Destination 的 xfer-server 自動完成 restore；量測 container 恢復時間

**注意：** 論文算「5 輪」= 4 次 pre-dump + 1 次 final dump。

## 不要被騙的地方

- `pc_live/criu/migration_agent/` **是半成品**，不能用：client 的 `startMigration()` 只印一行字；server 的 page-server 啟動被註解掉；`mig_agent_server.c:137` 還引用了 struct 裡不存在的 `nfs_host_ip` 欄位（編不過）。不要花時間在這。
- `pc_live/criu/microbm-testsuite` 和 `microbm-tests-custom` 是記憶體／pstree 子系統的微基準測試，可作為功能驗證，不是遷移流程。

## 還沒搞清楚（B 要實測確認）

1. 各輪 pre-dump 與 final dump 實際要帶哪些 `--dump-info`（看 `cr-dump.c` 中 `cr_dinfo_bitmap` 的使用處，以及論文 §3.3.1：pre-dump 要送 process tree、namespace、cgroup、address space layout、file info）
2. PCLiveG 的 `pc_live_g/` 啟動方式是否與 `pc_live/` 相同（旗標差異用 `diff` 比較）
3. baseline 版沒有 `xfer-server`，要用標準 `criu page-server` 流程，腳本要分兩套
4. `--rp` 的語意：1 = 第一輪收完就開始（PCLive 預設）；論文 delayed restoration 的 k 是否即此值

## 建議下一步

- 先確認 A 編譯完成（`criu --help` 出現 `xfer-server`）
- 在單機兩個 network namespace 或兩台 VM 上用上面流程跑 Redis，先用 `--rp 1`，再試 `--no-prestore` 對照
- 腳本的時間戳：source 端第 5 輪開始前記錄 `t0`；destination 端收到最後 byte 與 container 可連線時各記錄一次
