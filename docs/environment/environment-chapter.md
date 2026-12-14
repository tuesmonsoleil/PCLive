# 實驗環境

本專題以VMware Workstation建立雙虛擬機環境，分別作為容器遷移來源端（Source）與目的端（Destination）。兩台虛擬機皆使用Ubuntu 20.04.6 LTS與Linux kernel 5.15.0-139-generic，配置約2 vCPU、6GB RAM及40GB虛擬磁碟，並透過VMware NAT網路互相通訊。Source作為NFS Server，將`/srv/pclive/rootfs`匯出給Destination；Destination透過NFS掛載到`/mnt/pclive/rootfs`，以支援共享容器檔案系統的實驗架構。由於IP由虛擬網路動態指派，重新匯入VM後需重新確認位址及NFS允許名單。

實作部分採用PCLive公開原始碼（Git commit：`c15d6998092ebaefebf5056610f2aa86843ce560`），分別保留`baseline`、`pc_live`與`pc_live_g`三個版本的CRIU與runC。建置環境使用Go 1.22.12、GCC 9.4.0與Protobuf compiler 3.6.1；編譯後CRIU為3.15、runC為1.1.0+dev。六個執行檔均保留於各版本的目錄內，避免相互覆蓋。

環境驗證包含雙VM網路連通性、NFS基本讀寫及重新掛載、OVF匯出後重新匯入啟動，以及CRIU核心相容性檢查。Source與Destination各自對三個CRIU版本執行`criu check`，共六次均顯示`Looks good.`。檢查期間有舊Kernel資訊快取及未編入libnftables支援的警告，但未造成基本檢查失敗。需要強調的是，上述結果僅證明基本環境檢查通過，完整容器Checkpoint/Restore及跨VM Migration仍須由後續遷移實驗驗證。

與論文採用的雙實體機環境（Ubuntu 22.04、kernel 5.14.7、16核CPU、16GB RAM與1Gbps連線）相比，本專題使用資源較少的雙VM，且系統版本與網路條件不同。因此後續Redis/YCSB實驗依分工計畫縮小工作負載規模，主要比較Baseline、PCLive與PCLiveG的相對效能趨勢，避免將本機量測結果直接視為原論文絕對效能的等價重現。

> 報告編輯註：請依B、C的最終執行環境，確認共享rootfs路徑、IP配置、Redis資料量及遷移驗證狀態，再提交定稿。
