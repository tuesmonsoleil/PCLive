# 實驗環境重現（VM、原始碼版本、NFS）

**專案：** PCLive期末專題  
**更新日期：** 2026/12/02  
**狀態：** 雙VM建置、三版程式編譯、NFS基本讀寫、OVF匯入驗證及CRIU基本檢查已完成；完整容器Checkpoint/Restore及跨VM遷移須由B組後續驗證。

## 1. 實驗目的與範圍

本文件記錄PCLive重現實驗所使用的虛擬機、軟體版本、原始碼、NFS設定及驗證方法，使其他人能匯入既有環境並繼續進行遷移與效能測試。此文件同時提供既有環境的檢查步驟；「從空白Ubuntu逐步重新編譯」的確切相依套件安裝紀錄尚須依建置紀錄補齊，不能視為已完整驗證的一鍵重建流程。

## 2. 實驗架構

使用VMware Workstation建立兩台Linux虛擬機：

| 項目 | Source | Destination |
|---|---|---|
| Hostname | `pclive-source` | `pclive-destination` |
| 系統 | Ubuntu 20.04.6 LTS | Ubuntu 20.04.6 LTS |
| Kernel | `5.15.0-139-generic` | `5.15.0-139-generic` |
| 資源配置 | 2 vCPU、約6GB RAM、40GB虛擬磁碟 | 由相同Base VM複製，配置相同 |
| 網路 | VMware NAT | VMware NAT |
| NFS角色 | NFS Server | NFS Client |
| 共享路徑 | `/srv/pclive/rootfs` | `/mnt/pclive/rootfs` |

原始環境曾取得Source `192.168.49.131`及Destination `192.168.49.132`；重新匯入OVF的測試環境分別取得`192.168.49.134`及`192.168.49.133`。這些IP為當時觀察值，**不能假設在別人的電腦上保持不變**。



## 3. 原始碼與工具版本

- Repository：`https://github.com/shivbt/PCLive`
- Git commit：`c15d6998092ebaefebf5056610f2aa86843ce560`
- Go：`go1.22.12 linux/amd64`
- GCC：`9.4.0`
- Protobuf compiler：`libprotoc 3.6.1`
- CRIU：`3.15`
- runC：`1.1.0+dev`

原始碼位於`/home/student/PCLive`，其中包含`baseline`、`pc_live`與`pc_live_g`三個版本。各版本的CRIU/runC執行檔分別為：

```text
~/PCLive/baseline/criu/criu/criu
~/PCLive/baseline/runc/runc
~/PCLive/pc_live/criu/criu/criu
~/PCLive/pc_live/runc/runc
~/PCLive/pc_live_g/criu/criu/criu
~/PCLive/pc_live_g/runc/runc
```

六個執行檔已在Source與Destination確認存在且具備執行權限，未透過`make install`覆蓋系統預設版本。若要從全新Ubuntu重建，應先依專案各版本的建置說明安裝相依套件，再在各自的CRIU與runC目錄編譯。

## 4. 網路與NFS設定

在兩台VM確認目前IP：

```bash
hostname
ip -4 -br addr
```

先測試雙向連線：

```bash
ping -c 4 DESTINATION_IP  # Source執行
ping -c 4 SOURCE_IP       # Destination執行
```

Source已安裝`nfs-kernel-server`，原始匯出設定如下（`DESTINATION_IP`須改成目前實際位址）：

```text
/srv/pclive/rootfs DESTINATION_IP(rw,sync,no_subtree_check,root_squash)
```

更新`/etc/exports`後在Source套用、確認：

```bash
sudo exportfs -ra
sudo exportfs -v
sudo systemctl is-active nfs-kernel-server
```

Destination已安裝`nfs-common`。在Destination執行：

```bash
sudo mkdir -p /mnt/pclive/rootfs
sudo mount -t nfs SOURCE_IP:/srv/pclive/rootfs /mnt/pclive/rootfs
findmnt /mnt/pclive/rootfs
```

基本讀寫測試：在Source建立測試檔，於Destination讀取；在Destination用`student`帳號建立檔案，再回Source確認。兩台的`student`均為UID/GID 1000，Source共享目錄已調整為`student:student`擁有，以便執行一般使用者的寫入測試。

**重要限制：** `root_squash`保留啟用。一般檔案讀寫測試成功不代表rootful runC可以直接在共享rootfs上完成所有容器操作；需要B依實際遷移腳本驗證。其他腳本若打算更改NFS路徑、`/etc/fstab`或使用`no_root_squash`，應先檢查安全性與變更範圍，避免直接改動原始VM。

## 5. 環境驗證

### 5.1 執行檔檢查（兩台VM皆適用）

```bash
cd ~/PCLive
for v in baseline pc_live pc_live_g; do
  echo "===== $v ====="
  ls -lh "$v/criu/criu/criu" "$v/runc/runc"
done
```

### 5.2 CRIU基本檢查（兩台VM皆適用）

```bash
cd ~/PCLive
for v in baseline pc_live pc_live_g; do
  echo "===== $v ====="
  sudo "./$v/criu/criu/criu" check
done
```

驗證結果：Source及Destination各三版CRIU共六次檢查皆顯示`Looks good.`。兩台均曾出現：

```text
Warn: Stale /run/criu.kdat file
Warn: CRIU was built without libnftables support
Looks good.
```

上述警告沒有使基本檢查失敗；但不表示容器Checkpoint/Restore及Migration已經驗證成功。

### 5.3 OVF匯出與匯入驗證

Source及Destination皆已匯出完整OVF組合（`.ovf`、`.vmdk`、`.mf`），並重新匯入VMware測試，確認能開機、系統與Kernel版本正確、六個執行檔存在。匯入後測試環境的NFS匯出允許名單已依新IP調整，Source曾確認可看到Destination建立的`import-test.txt`。

## 6. 操作注意事項

1. 每台VM的`.ovf`、`.vmdk`、`.mf`必須一起交付；不能只傳`.ovf`。
2. 匯入後先確認兩台VM的IP，重新調整Source的`/etc/exports`和Destination的mount指令。
3. 避免原始VM與其複製/匯入版本同時上線，以免hostname、IP或機器識別資訊衝突。
4. NFS目前為手動掛載，Destination重新啟動後應以`findmnt`確認，必要時重新mount。
5. 本文件撰寫時尚未完成跨VM容器遷移；遷移腳本與驗證見 `docs/implementation/`。
6. `pclive_scripts.zip`中的網路與NFS路徑、權限設定與本環境可能不同，使用前須先核對，勿直接執行會修改設定的腳本。

## 7. 與原論文環境的差異及限制

分工計畫記錄原論文採兩台Ubuntu 22.04、kernel 5.14.7、16核CPU、16GB RAM、1Gbps連線及NFS共享容器磁碟；本組則採VMware Workstation上的較小規模Ubuntu 20.04.6雙VM，CPU、RAM與網路環境均不等同。後續Redis/YCSB實驗依計畫縮小資料規模，重點在比較不同方法的**相對趨勢**