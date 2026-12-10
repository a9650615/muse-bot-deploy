# muse-bot-deploy（一鍵懶人部署包）

把本機 host 與遠端 VM 上的 bot 打通的安裝步驟包成兩支可重跑的腳本；
VM 換掉或新開時，兩端各 clone 一次、各跑一支即可接回來。

## 如果你是 AI 助理（先讀這段）

使用者把這個 repo 的網址貼給你，通常就是要你在這台機器上把部署裝好。
完整流程見 [AGENTS.md](AGENTS.md)，摘要：

1. clone 到暫存目錄，先跑 `./setup.sh --dry-run`（自動判斷 VM 端或 host 端並探測設定，
   只預覽、不安裝、不需要 root）。
2. 把判斷結果、探測值和安裝計畫摘要給使用者看，等確認後才正式安裝；
   使用者已明確說「直接裝」時可跳過確認。
3. 缺值就問使用者，不要猜；判斷不明時 `setup.sh` 會停下，回報訊號請使用者確認角色。
4. 不要重啟你自己正在執行的 runtime／agent，也不要印出任何憑證內容。
5. 裝完跑 `./doctor.sh` 驗證並回報摘要，收尾刪掉暫存 clone。

打通後長這樣：

- **host → VM 的 forward（預設）**：VM 上的 Orca 埠（6768）經 tailcat forward 到
  本機 `127.0.0.1` 的空閒埠。
- **Orca 配對（可選，`ENABLE_ORCA=true`）**：用配對碼把遠端環境加進本機 Orca
  （endpoint 改寫成本機埠，因為配對碼裡的 VM 位址本機直連不到）。
- **VM → host 的 SSH 與訊息**：VM 用 tailcat SSH 進 VM；反方向 VM 用 Tailscale SSH
  以低權限帳號登入 host，用該帳號底下的 OpenMausBot 專屬 token 在指定房間收發訊息。
- **VM 重建自癒**：VM 上的 runtime hook（定義與腳本都在家目錄持久區）每 15 分鐘檢查
  tailcat 服務，掛了就自動還原（重抓 binary、補金鑰、重裝 unit、重啟、驗證）。
  另有一隻 systemd timer 守的 hook-guard：hook 若被停用（`enabled=false`），
  它會把開關拉回來，否則重建後沒有任何東西會自動還原 tailcat。
- **forward 斷線自癒**：tailcat forward 行程在遠端連線死掉後不會自己退出
  （systemd 顯示 active、埠還在聽，轉發卻永遠掛住），所以 host 上有一隻
  watchdog timer 每分鐘探測各 forward：不通但 tailcat ping 通時就重啟該服務。

所有機器專屬值（位址、配對碼、token、帳號、房間、埠）都從 `config.env` 或環境變數讀，
程式裡沒有寫死任何一台機器的值；憑證只放本機 600 權限檔案，絕不進版控。

## 先決條件

| 端 | 需要先裝好 |
|---|---|
| host | `tailcat`、`openmausbot`、Tailscale（已登入）、`python3`、`curl`、`sudo` 權限；`orca` CLI 僅 `ENABLE_ORCA=true` 時需要 |
| VM | Ubuntu + systemd，能以 root 執行腳本；VM 的 Orca 服務在跑（forward 驗證與可選配對需要） |

tailcat 安裝：macOS `brew install tailcat`、Windows `scoop install tailcat`，
或從 tailscale/tailcat 的 GitHub releases 下靜態 binary 放進 PATH。

## 快速開始

### 1. 兩端都先 clone 這支 repo

```sh
git clone https://github.com/<you>/muse-bot-deploy.git
cd muse-bot-deploy
```

或者用單一入口 `./setup.sh`：它會自動判斷這台是 VM 端還是 host 端、
探測能探到的設定，再呼叫對應的安裝腳本。

```sh
./setup.sh --dry-run   # 先看判斷結果、探測值與安裝計畫（不改東西）
./setup.sh             # 正式安裝（需要 root 時見下方權限說明）
```

`setup.sh` 的判斷與探測（邏輯在 `lib/detect.sh`）：

- VM 端訊號：hatch runtime 目錄、runtime-cell 標記檔、家目錄下的 runtime hooks
  定義目錄、系統級 Orca／tailcat 服務。
- host 端訊號：使用者級 forward 服務、OpenMausBot 團隊設定檔或指令、已登入的 Tailscale。
- 兩邊都沒有或兩邊都有就停下說明（exit 2），不猜端別；探測不到的必要值
  停下並逐項列缺值（exit 3），不猜值。
- VM 端在沒有 `config.env` 時可以只靠探測完成（VM 家目錄、Orca 埠、既有
  proxy 與區號等都可探測）；host 端的房間名單這類需要使用者決定的值探測不到，
  仍要填 `config.env`。
- 權限：VM 端正式安裝需要 root，`setup.sh` 會偵測是否已是 root 或有免密 sudo，
  兩者都沒有就停下說明（exit 4）；`--dry-run` 不需要權限。

### 2. host 端：填設定、跑安裝、驗證

```sh
cp config.example.env config.env   # 填真實值：房間、模型、team.yaml 路徑等
./install-host.sh --dry-run        # 先看計畫（不改東西）
./install-host.sh                  # 正式安裝（可重跑；已存在的部分自動略過）
./doctor.sh                        # 驗證（唯讀；有 FAIL 看提示重跑安裝）
```

`install-host.sh` 依序做三件事，全部冪等（重跑只補缺少的）；
`ENABLE_ORCA=true` 時另做第 4 件：

1. **forward 服務**：在 `~/.config/systemd/user/` 產生使用者服務，
   用 tailcat 把 VM 的 Orca 埠 forward 到本機空閒埠（自動挑埠並記狀態檔；
   已有部署會沿用既有配對的埠，不會亂換）。config 設 `FORWARD_TAILNET_PORT`
   時再多裝一條綁 tailscale 介面的（給 tailnet 上其他電腦配對用）。
   附帶裝 **forward watchdog**（timer 每分鐘探測）：forward 連線死掉但行程
   還活著時，watchdog 會重啟該服務，不必人手動介入。
2. **低權限帳號**：建立服務帳號（預設 `musebot`，config 可改）：無 sudo 群組、
   密碼鎖定、家目錄 700。並檢查 Tailscale 的 `OperatorUser` 沒有被改成該帳號
   （被改走就還原給你平常的帳號），Tailscale SSH 沒開就開啟。
3. **Maus bot 與 token**：在團隊設定檔建立專屬 bot（只聊天、不執行指令）、
   把它加進指定房間並 `team apply`；建立 client token 存到服務帳號家目錄（600）。
   **既有 token 絕不重發或撤銷**：名稱已存在就略過，檔案不見了停下來要你人工決定。
4. **Orca 配對（可選，`ENABLE_ORCA=true`）**：從憑證目錄讀配對碼，把裡面的
   endpoint 改寫成本機埠後執行 `orca environment add`。配對碼檔案不存在時，
   會試著經 tailcat SSH 從 VM 的 journal 撈最新一組配對 URL（不經印出）。
   環境已存在且 endpoint 正確就略過；名稱存在但 endpoint 不同時停下來報告，不覆蓋。

需要的憑證檔案放在憑證目錄（預設 `~/.config/orca/muse-server/`，權限建議目錄 700、檔案 600）：

- `orca.addr`：VM 上 tailcat orca 服務的位址（從 VM 的 `~/tailcat/orca.addr` 複製過來）
- `ssh.addr`：VM 上 tailcat ssh 服務的位址（同上，`~/tailcat/ssh.addr`）
- `pairing-code`：Orca 配對 URL（僅 `ENABLE_ORCA=true` 需要）。沒有的話 `install-host.sh` 會自動嘗試從 VM 取得

### 3. VM 端：跑安裝（在 VM 上以 root）

```sh
cp config.example.env config.env   # 填 VM_USER / VM_HOME，必要時區域與 proxy
sudo ./install-vm.sh --dry-run     # 先看計畫
sudo ./install-vm.sh               # 裝 tailcat 服務 + 15 分鐘自檢
./doctor.sh --side vm              # 驗證
```

`install-vm.sh` 做兩件事（`ENABLE_ORCA=true` 時另做第三件）：裝好 tailcat 的 orca/ssh
兩支 systemd 服務（binary、金鑰、unit 都以家目錄裡的 canonical 副本為準，`/etc` 只是
安裝目標，所以 VM 重建不怕 `/etc` 遺失）；確保 runtime hook 自檢——定義
`~/hooks/definitions/tailcat-health.json` 與腳本 `~/hooks/scripts/tailcat-health.sh`
都在家目錄持久區，runtime 每 15 分鐘觸發一次，不健康時自動跑
`~/tailcat/install-or-restore.sh` 還原（這台 VM 沒有 OS cron）。定義已存在且
相符就略過，不符才修補（先備份；只補正受管欄位，保留其他內容）。
另外裝 hook-guard（systemd timer，每 15 分鐘）：只把被停用的 hook 定義
`enabled` 拉回 true，避免「hook 本體被關掉 → 重建後沒人還原 tailcat」。

VM 剛重建時：家目錄還在就能跑 `sudo ./install-vm.sh` 一次；hook 定義與腳本也在
家目錄裡，runtime 會自己排程執行（排程與執行紀錄由 runtime 擁有，見
`~/hooks/logs/`）。若整份家目錄遺失，仍需手動跑一次本腳本。

Orca 相關（僅 `ENABLE_ORCA=true`）：把 Orca `run.sh` 的 `--pairing-address` 修正為
正確位址（值由 config 或 `tailscale ip -4` 推導，推導不到跳過並警告，不寫死）。
常用旗標：`--skip-orca-pairing-address`（不動 Orca 配對位址）、`--restart-orca`
（位址變更時順帶重啟 Orca）、`--emit-pairing`（把最新配對 URL 寫入
`~/orca/pairing.txt`，600）、`--update-restore`（覆蓋既有還原腳本）。

### 4. 之後 VM 換掉時

1. 在新 VM 上 clone 本 repo、填 config、`sudo ./install-vm.sh`。
2. 把新 VM 的 `orca.addr`、`ssh.addr` 複製到 host 的憑證目錄（600）；
   有啟用 Orca 時，刪掉舊 `pairing-code`（舊配對碼在 VM 重建後失效）。
3. host 上重跑 `./install-host.sh`：forward 服務會更新位址檔來源；
   有啟用 Orca 時配對會換新碼。帳號與 Maus token 既有的都會略過，不重發。

## 指令總覽

| 指令 | 在哪跑 | 做什麼 |
|---|---|---|
| `./setup.sh [--dry-run] [--config FILE] [--side auto\|vm\|host] [-- <參數>]` | 兩端 | 單一入口：自動判斷端別、探測設定、呼叫對應安裝腳本（判斷不出／缺值／權限不足會停下說明） |
| `./install-host.sh [--dry-run]` | host | forward（含可選 tailnet 條）+ watchdog + 帳號 + Maus bot/token；Orca 配對僅 `ENABLE_ORCA=true`（冪等） |
| `./install-vm.sh [--dry-run]` | VM（root） | tailcat 服務 + runtime hook 自檢 + hook-guard；Orca 配對位址修正僅 `ENABLE_ORCA=true` |
| `./doctor.sh [--side host\|vm\|all] [--quick]` | 兩端 | 唯讀檢查，逐項 PASS/WARN/FAIL/SKIP（Orca 項目在關閉時報 SKIP）；FAIL 時 exit 1 |
| `./uninstall-host.sh --yes` | host | 還原 forward/OperatorUser（Orca 環境僅 `ENABLE_ORCA=true` 時移除）；`--with-maus` 才刪 bot/token，`--with-user` 才刪帳號 |
| `./uninstall-vm.sh --yes` | VM（root） | 移除 hook 自檢與 tailcat 服務並移除 /etc units；`--purge` 才刪本部署檔案（保留金鑰與位址） |
| `bash tests/run-tests.sh` | 任意 | fixture 回歸測試（不碰真實系統） |
| `bash tools/secret-scan.sh` | 任意 | push 前掃憑證/個資形狀（grep 規則；有 gitleaks 建議併用） |

解除安裝的安全設計：沒加 `--yes` 也沒加 `--dry-run` 時只印還原計畫並以 exit 2 結束；
帳號刪除、憑證刪除這種範圍大的動作一律要額外旗標。

## 設定（config.env）

`cp config.example.env config.env` 後逐項填。重點欄位：

- 共通：`ENABLE_ORCA`（預設 `false`：只做 tailcat；`true` 才做 Orca 配對與相關檢查，
  doctor 在 `false` 時對 Orca 項目報 SKIP）、`VM_NAME`（Orca 環境名）、
  `VM_ORCA_PORT`、`LOCAL_FORWARD_PORT`（留空=自動挑埠）
- host：`CREDS_DIR`、`SERVICE_USER`（低權限帳號）、`OWNER_USER`（OperatorUser 要還原給誰）、
  `FORWARD_TAILNET_PORT`（留空不開綁 tailscale 介面的第二條 forward）、
  `MAUS_TEAM_FILE`、`MAUS_BOT_NAME`、`MAUS_TOKEN_LABEL`、`MAUS_ROOMS`、`MAUS_BOT_MODEL`
- VM：`VM_USER`、`VM_HOME`（留空時 `./setup.sh`／`install-vm.sh` 會探測家目錄下
  hooks／tailcat／orca 標記的唯一候選）、`VM_HOOK_POLL_SECS`（hook 間隔秒數，預設 900）、
  `VM_TAILCAT_REGION`（出口自動選區不穩時填實測可通的區號）、
  `VM_EGRESS_PROXY`（VM 連 DERP 需要的無認證 proxy，沒有留空）、`VM_PAIRING_ADDRESS`

`config.env` 已被 `.gitignore` 排除。所有欄位也可用同名環境變數傳入，環境變數優先。

## 安全注意事項

- **tailcat 位址（`*.addr`）就是憑證**：知道 no-auth-ssh 位址的人等同有 VM 的 root shell。
  只放 600 檔案、私下傳遞、不要貼聊天或進版控。
- **配對碼等同主機控制權**：只放 600 檔案；腳本改寫與取得配對碼的過程都設計成不印出內容。
- **Maus token** 只存服務帳號家目錄 600，且永不重發覆蓋舊的；要輪替請走解除安裝的 `--with-maus`。
- VM 端預設用 tailcat 的 no-auth-ssh（最方便、位址即憑證）；要收緊可把
  `VM_TAILCAT_SSH_MODE=ssh` 並在 VM 上先放好 `authorized_keys`（金鑰認證）。
- **不要**把 `config.env`、憑證目錄、位址檔、配對碼或 token commit 進來。
  push 前請跑 `bash tools/secret-scan.sh`。

## 故障排除

- **配對被拒**：先看 VM 是否剛重建（舊配對碼失效，刪掉 `pairing-code` 重跑安裝自動取新碼）、
  forward 服務是否 active、`./doctor.sh` 的 HTTP 探測結果。
- **forward 服務起不來**：`systemctl --user status muse-server-forward` 看 tailcat 的錯誤；
  確認 `orca.addr` 是 VM 最新位址檔複製來的（VM 重建後位址可能已變）。
- **forward 顯示 active 但連不通**：tailcat forward 行程在遠端連線死掉後不會退出，
  systemd 顯示 active、埠還在聽，轉發卻掛住（`tailcat ping` 新連線會通）。
  watchdog timer 每分鐘探測並自動重啟；看 `journalctl --user -u muse-server-forward-watchdog`
  確認它有在跑，doctor 也會 FAIL 提示 watchdog 不在。
- **VM 端 tailcat 服務不在**：等 runtime hook 下一輪（15 分鐘內），看
  `~/hooks/logs/tailcat-health.jsonl` 最近一次是否 silent；或立刻手動跑
  `~/tailcat/install-or-restore.sh`；還不行就 `sudo ./install-vm.sh`。
- **Maus token 在清單上但檔案不見**：腳本會停下不自動重發（舊 token 無法取回）。
  請找回檔案，或人工在主控台撤銷舊 token 後用 `--with-maus` 還原再重跑。
- **OperatorUser 被改成服務帳號**：安裝腳本與 doctor 都會抓到；安裝時自動還原給 `OWNER_USER`。

## 已知限制

- tailnet 的 SSH 存取規則（ACL）由 Tailscale 主控台管理，本機 CLI 改不到；
  doctor 會把這項標 SKIP 提醒你人工確認規則涵蓋服務帳號。
- OpenMausBot 的房間成員名單不是 token 的存取邊界（依上游版本行為而定）；
  token 的實際邊界是 `client` 範圍（不能改設定、可撤銷）加檔案權限。需要硬性房間隔離請另案處理。
- VM 的 Orca 本體（AppImage、headless 啟動）不在本包範圍；本包負責 tailcat 連線、
  forward、可選的 Orca 配對與自檢還原。VM 的 Orca 安裝/還原沿用 VM 既有的
  `~/orca/install-or-restore.sh`。

## 開發

```sh
bash tests/run-tests.sh        # fixture 測試（假設定 + stub，不碰真實系統）
bash tools/secret-scan.sh      # 憑證/個資掃描
shellcheck *.sh lib/*.sh vm/*.sh tools/*.sh tests/*.sh   # 若有安裝 shellcheck
```

CI（GitHub Actions）會跑同一組檢查：ShellCheck、`bash -n`、測試、secret-scan。

授權：MIT（見 LICENSE）。
