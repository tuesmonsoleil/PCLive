# 對量測腳本的修改

只改了 `trial_run.sh` 一處：新增環境變數 `ALLOW_YCSB_FAIL`。設為 1 時，不要求 YCSB 結束碼為 0，也不要求有 `[OVERALL], Throughput` 摘要（遷移後連線被關，本來就不會有）。預設值不變，原行為不受影響。
其他檔案未修改。整合方式見 `docs/implementation/migration-implementation.md` 第 4.5 節。
