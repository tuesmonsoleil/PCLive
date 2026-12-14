# PCLive restore 失敗原因驗證

> 作者：B｜2026-12-03｜目的：驗證批次實驗中 PCLive「遷移逾時」是否都是同一個 restore 錯誤。原始證據在 `results/raw/failure-evidence/`（`results/failure_evidence/`）。

## 結論（只含證據支持的部分）
1. **重現到的 3 次失敗，`restore.log` 都是同一個錯誤**：`Error (criu/mem.c:1568): BUG at criu/mem.c:1568`，緊接著 `Error (criu/cr-restore.c:1537): <pid> killed by signal 11: Segmentation fault`。
2. **失敗發生在 Destination 的 restore，不是傳輸**：三次的 Source 都已完成 final dump（`migrate.log` 有 `final_dump_end`，最後停在 `等待 destination 服務恢復…`），`dst_pclive.log` 也記錄 `xfer-server: 5th iteration completed`，表示 5 輪的資料都收完了。
3. **失敗之後 `runc restore` 與 `criu swrk` 不會退出**，Source 的 `src_migrate.sh` 一直輪詢目的端的 Redis，所以必須靠逾時（`MIGRATE_TIMEOUT=240`）收尾。這一點在第 7 次又觀察到（見下）。

## 實驗設計
- 連續執行 `ycsb_trial.sh pclive 50 1 ev_r50_<i>`（400MB、限速 2000 ops/s、讀寫比 50:50、RP=1），每次失敗就保存 `restore.log`、`dst_pclive.log` 末段與 `migrate.log`；最多 8 次或蒐集到 3 次失敗。
- 腳本：VM 上的 `~/repro_fail.sh`。因為每次 trial 的 `restore.log` 會被下一次覆蓋，所以**批次實驗中的失敗無法回頭驗證**，只能重現。

## 結果
| trial | STATUS | `restore.log` 的錯誤 | 失敗時正在處理的輪 |
|---|---|---|---|
| ev_r50_1–4 | OK | — | — |
| ev_r50_5 | 失敗（逾時） | `mem.c:1568` BUG → segfault | 第 4 輪的頁（`pr1-4`） |
| ev_r50_6 | 失敗（逾時） | `mem.c:1568` BUG → segfault | 第 4 輪的頁（`pr1-4`） |
| ev_r50_7 | 失敗（外層 480 s 逾時） | `mem.c:1568` BUG → segfault | 第 5 輪（final）的頁（`pr1-5`） |

- 7 次連續 trial：4 成功、3 失敗（43%）。**這比批次中的失敗率（48 個 tag 的首次嘗試後有 14 次 PCLive 重試）高**，樣本小（n=7），而且是連續執行、讀寫比固定在 50:50，**不能當成一般失敗率**。
- 三次 BUG 之前的 log 都是一長串 `iterative premap 0x… -> 0x…`（逐段預先映射位址），然後在讀頁的過程中觸發 BUG。
- ev_r50_7 的 `migrate.log` 是空的（`ycsb_trial.sh` 的 240 秒逾時沒有先觸發，是外層我設的 480 秒 `timeout` 殺掉了整個 trial），並且留下 `runc restore`、`criu swrk` 與 Source 的 `src_migrate.sh` 殘留；重現腳本也在這之後中斷，沒有寫入結束標記。已手動清除殘留，兩台 VM 恢復：criu-root 掛載數 0、Source rootfs 完整、`VARIANT=pclive`、`RP=1`。

## 對應的原始碼
`criu/mem.c:1568` 是 `prst_read_pages` 內的 `BUG_ON(!src_vma->e->is_deleted)`（先前在 VM 上用 `sed -n 1540,1575p` 讀過）。它假設還原後續輪的頁時，目標 VMA 的鄰居是「已刪除的 VMA」佔位。

## 尚未驗證（寫報告時請保留「推測」）
- **為什麼假設不成立**：推測是 Redis 在輪與輪之間改變了記憶體配置（VMA 合併／分裂），但我們沒有比對失敗與成功之間各輪的 `/proc/<pid>/maps` 或 `vmas-*.img`，所以只是推測。
- **為什麼失敗有時發生在第 4 輪、有時在第 5 輪**：未查。
- **寫入比例是否影響失敗率**：批次中失敗集中在 80:20 以後只是觀察，這次只測了 50:50，無法比較。
- **baseline 的 2 次重試**：沒有保存 log，原因未知，不能假設與 PCLive 相同。
- **失敗率的真實大小**：需要更多次、涵蓋各讀寫比的重現才能估計。
- **是否能修補**：未嘗試。若要修，應從 `prst_read_pages` 對鄰居 VMA 的假設著手，不在本專案範圍。

## 對報告的建議寫法
> 在我們的環境中，PCLive 的 pipelined restore 偶發 segfault（`criu/mem.c:1568` 的 `BUG_ON`），發生在 Destination 的 restore，資料傳輸本身已完成。重現實驗中連續 7 次 trial 有 3 次出現完全相同的錯誤。我們推測與 Redis 在各輪之間改變記憶體配置有關，但尚未驗證。報告中的 PCLive downtime 是「成功遷移」的條件結果，並以最多 3 次重試自動收尾。
