# 本機驗收指南

## 前置條件
macOS 14+、Swift 5.9+、Python 3、Git、Xcode Command Line Tools。從已確認的乾淨 Git 工作樹執行，不需要 sudo、付費服務或改動網路設定。測試工具不是安全沙箱；只在已審閱的程式碼上執行。預設不啟動正式 App、不安裝、不製造測試網路流量。Smoke 使用 fixture-only App 入口；host probes 讀取當前主機本機資訊。

```bash
git switch fix/r4-closure-integration
git status --short
make acceptance-local
```

只跑核心測試及建置（不執行 host probes）：
```bash
python3 scripts/acceptance/run_all.py --profile core
```

輸出：test-results/local-*/summary.json、environment.json、logs/*.log。每一步完成即寫入 JSON，記錄精確 SHA、乾淨工作樹、系統版本、硬體型號（若可讀取）、每步結果、耗時、exit code、log SHA256。Git 狀態只記布林值，不保存路徑。日誌可能含有本機路徑或系統資訊，只保存在 700 目錄與 600 檔案中；不應提交到 GitHub。test-results 已加入 gitignore。若目錄原本不是私有目錄，先自行檢查所有者與內容，不直接覆寫。報告為本機證據，沒有簽章或防同使用者竄改保證。

直接執行 Python 的 exit code：0 = 選定的自動步驟通過；1 = 有失敗；2 = 無法確認、未執行、工作樹不乾淨或版本改變。make 會把非零子指令結果轉為自己的失敗碼。覆蓋率程式即使成功產生報告，若清單不完整或未達 90% 仍不算通過。無論哪種結果，都不授予正式實機驗收。中止執行或測試逾時僅終止這次測試自行啟動的子程序群組，不停止使用者既有程式。

## 驗證與分享測試報告
新報告 schema v2 記錄完整預定步驟與選用項目，避免只跑部分步驟卻得到成功結果。執行：

```bash
python3 scripts/acceptance/verify_report.py test-results/local-實際目錄名稱 --expected-sha "$(git rev-parse HEAD)"
```

驗證器核對 SHA、完成時間、環境資料、步驟清單、退出碼、log SHA-256、成功標記及數值門檻。輸出只包含粗略步驟狀態，不包含原始日誌、IP、PID 或裝置資訊，可先人工檢閱再分享。舊版 v1 報告缺少完整計畫，不接受為 v2 完整驗收證據，請重新執行。雜湊可檢查本機檔案一致性，不能證明報告作者身分或防範同使用者修改整份報告。

## 可選：既有 App 效能及獨立流量證據
使用者先啟動待驗收的候選 App，確認來源/版本並由活動監視器取得它的 PID。下例 PID 必須改成自己的數值；不會啟動或終止 App。
```bash
python3 scripts/acceptance/run_all.py --pid 12345 --benchmark-seconds 300
python3 scripts/acceptance/run_all.py --traffic-evidence /path/to/redacted-evidence.json
```
效能以 process CPU-time delta、RSS 為限，不涵蓋其他子程序；空閒條件與執行檔 SHA 仍需人工核對。單次自動數值驗收至少 300 秒，預設 5 秒取樣的最大間隔不得超過 15 秒；短試或取樣缺口過大只列為不確定，即使 CPU／RSS 達標。重複測量與人工審查仍為必要。舊報告若缺少最大間隔證據，不再接受為效能通過。新 benchmark JSON 額外記錄初始／最後／最低／峰值 RSS、峰值相對時間、最大採樣間隔及約 60 秒區段的 CPU/RSS 統計，不含 PID 或程序身分。區段共用邊界採樣點，不能將區段次數相加當成總採樣次數。若仍未達標，提供這些去識別數值以定位峰值區間；峰值上升本身不是記憶體洩漏證明。流量輸入依 [獨立計量規格](../audits/CONTROLLED-TRAFFIC-ACCEPTANCE.md)，僅判斷數學誤差，不能自行證明參考來源獨立或校方計費一致。不要為測試耗盡宿網配額。

## 可選：長時間觀測
```bash
python3 scripts/acceptance/soak_test.py --pid 12345 --seconds 60 --interval 5
python3 scripts/acceptance/soak_test.py --pid 12345
```
第一行只做短試；第二行預設前景執行 168h，每 60 秒採樣。輸出 test-results/soak-*/summary.json、environment.json、samples.jsonl，僅保留統計值、不保存 PID 或程序路徑。關閉終端、程序結束、身分改變、時間倒退、超過允許採樣缺口等均不能判定通過；不嘗試自動重啟 App 或改變睡眠設定。即使完整觀測 168h，仍要審查執行檔身分、功能失效與 crash 記錄。

## 人工驗收

用量視覺化、雙介面分類與隔離通知驗收見 [宿網與校園用量實機紀錄](CAMPUS-USAGE-DEVICE-EVIDENCE.md)。

宿舍 Wi-Fi、手機熱點與個別預算的實測結果見 [Network Profiles 2.0 實機驗收紀錄](NETWORK-PROFILES-DEVICE-EVIDENCE.md)。
首次開啟、定位授權與視窗尺寸的實機結果見 [首次使用引導實機驗收](FIRST-RUN-ONBOARDING-DEVICE-EVIDENCE.md)。

可直接建立及記錄私有實機驗收工作階段，不必手動計算雜湊或編輯 JSON。先於乾淨 macOS checkout 執行：

```bash
python3 scripts/acceptance/manual_session.py init
```

將輸出的 test-results/manual-* 目錄代入下例，並使用自己事先去識別的實際觀察紀錄（不是樣板）：

```bash
python3 scripts/acceptance/manual_session.py record test-results/manual-實際目錄名稱 sleep_wake --outcome inconclusive --evidence /path/to/redacted-observation.txt
python3 scripts/acceptance/manual_session.py verify test-results/manual-實際目錄名稱
```

工具會複製明確指定的檔案至私有 evidence/，以 SHA-256 命名，不保存來源檔名。每個 gate 僅記錄一次，重新測試請開新工作階段；禁止執行 blocked gate。verify 會實際檢查已引用檔案內容與雜湊，不代表驗證證據真實性。請勿輸入未去識別的資料，勿提交整個目錄。所有結果都仍需獨立審查。

依 [驗收矩陣](ACCEPTANCE-MATRIX.md) 逐項在有權限且不影響重要工作之環境測試。複製 MANUAL-RESULT.template.json 到私有 test-results 目錄，填寫實際結果及去識別證據；使用 record_manual.py 驗證紀錄結構（例如：python3 scripts/acceptance/record_manual.py test-results/manual.json）。不可把樣板當作測試結果，也不可執行仍被禁用的真實復原、擴充、升級/解除安裝。正式核准需整合負責人審查。原始紀錄留本地，分享前只提供去識別摘要。

## CI 與本機驗收的區別
整合 PR 的 Foundation CI 檢查 PR head SHA 而非合併模擬 SHA，並將實際驗證的 SHA 記錄於 Actions 摘要。Foundation CI 強制完整核心原始碼覆蓋率清單及至少 90% 行覆蓋率，並對兩種建置產物執行私有暫存目錄內的安裝、內容比對及拒絕覆寫驗證；不啟動 App、不安裝至使用者 Applications。Hosted macOS CI 不替代你的 Mac 實機結果，也不代表合併後的內容已驗證。若整合 PR 關閉，需重新開 PR 或手動執行 workflow。手動工作階段只計算 ledger 引用的證據；磁碟寫入中斷可能留下未引用私有檔案，不代表新增有效觀察。

## 隔離生命週期演練

`python3 scripts/verify_lifecycle_candidate.py --app build/NCHUTraffic.app` 使用工具自行建立的私有暫存目錄，對實際建置 App 的副本與合成舊版執行 Darwin 原子交換、失敗後回滾、身分衝突拒絕與非破壞性隔離移動，並比對合成歷史資料與來源內容。它不接受實際安裝目的地、不啟動程式、不修改登入項目或使用者資料。CI 閘門不等於真實跨版本遷移、斷電復原、授權升級或解除安裝驗收。

## 候選產物身分紀錄

雙版本建置後執行 `python3 scripts/candidate_inventory.py --expected-sha "$(git rev-parse HEAD)"`。需要乾淨、精確的 checkout；兩種 App 版本欄位必須一致，輸出分別為其 SHA-256 內容指紋及實際 plist 版本。這是內容比對證據，非簽章、建置因果證明、實機驗收或發布授權；輸出一律不宣告 release_authorized。既有 plist 3.0 未擅自改名或發行。

## 一次設定後的無人值守驗收

在乾淨、已審閱的候選 checkout 中執行 `caffeinate -i python3 scripts/acceptance/unattended.py`（或 `make acceptance-unattended`，但後者不抑制閒置睡眠）。先執行自動核心與 host 驗收、兩種 App 建置、隔離安裝/生命週期測試與候選指紋。依提示只需一次自行開啟候選 App、關閉 App 面板（專屬心跳自動提供 PID，不必手動輸入）；新版必須用工具顯示的 `open -a … --args --netguard-qa-health-dir …` 指令明確開啟候選 App；先正常退出舊 App，不接受普通已啟動的程序。必須可取得絕對執行檔路徑，且在磁碟上的整份 bundle 指紋吻合兩個建置產物之一；ps 路徑／啟動時間與磁碟內容比對並非已載入執行檔的簽章或密碼學證明。執行期間每次採樣核對 Git 版本、乾淨狀態及 bundle 內容；此會增加少量測試程序 CPU/I/O，效能數值只計目標程序。

若需同時保留正在使用的 NetGuard，可用 `caffeinate -i python3 scripts/acceptance/unattended.py --isolated`。這個模式會從已驗證的 legacy 產物建立隔離副本，只變更 App 的偏好設定識別碼，驗證執行檔內容一致，並提供含私有家目錄的啟動指令。等待隔離家目錄有有效日帳與專屬心跳後才開始。關閉隔離版的首次使用引導及其他面板即可開始閒置量測。隔離模式的摘要與日誌留在同一個私有 run 目錄，單獨審查時也會核對隔離套件內容。

三輪各 300 秒的閒置 CPU/RSS 採樣完成後，連續觀測 168 小時，每 60 秒記錄 CPU 累積時間、RSS、相對單調與牆鐘時間，逐次 fsync 私有日誌並原子更新檢查點。任何版本、程序身分、時間或採樣缺口異常均停止，不自動重啟或補寫資料。`--trial-seconds 60` 只做短時 soak 演練（仍執行三輪效能）；不可能替代 168h。每項觀測於完成後重算日誌雜湊、時間、缺口及數值摘要。總報告 `test-results/unattended-*/summary.json`，內含獨立核心驗證摘要；尚未完成的觀測仍有自己的 JSON/JSONL。保持電源、上蓋開啟及終端執行，不更新 checkout 或候選 App。退出碼 0 僅表示完整長時間觀測及效能數值達標、仍需審查，2 為短試、未達門檻或不確定。Host 不確定項目保留，不視為通過。關閉程式後不能自動接續中斷區間。

必須人工或外部驗證：校方政策及同邊界獨立流量參考、VPN/多網卡與 IPv4/IPv6 切換、睡眠/喚醒、VoiceOver 與新手操作、正式復原/升級授權及獨立安全審查。工具不擅自製造宿網流量、修改設定、執行系統網路操作或自動上傳日誌。`full_device_acceptance` 與 `release_authorized` 永遠為 false；無人值守數值與日誌只構成待審查證據。

完成後可獨立重新驗證：`python3 scripts/acceptance/unattended.py --verify test-results/unattended-實際目錄 --expected-sha <實際驗收SHA>`（將角括號整段換成 40 位 SHA）。會核對核心報告、隔離測試 marker 與日誌雜湊、完整三輪效能及 soak 取樣、時距與摘要。輸出為可人工審查的摘要，不包含原始 PID、IP、程序路徑或原始日誌；不驗證已載入二進位簽章或外部證據真實性。

### 內部功能健康閘門

候選 App 僅在明確 QA 參數下於私有 health/heartbeat.json 每約 5 秒更新一次，內含 PID（僅即時比對，採樣日誌移除 PID）、主迴圈完成次數/最大間隔/耗時、計量週期、實際量測週期、成功儲存次數/時間、方向總帳與日期、三類背景探測持續時間和安全狀態。外部觀測拒絕心跳逾 15 秒、主迴圈間隔或耗時逾 15 秒、採樣逾 5 秒、成功儲存逾 30 秒、背景探測持續逾 60 秒及帳本倒退；睡眠、日期倒退保護與資料失敗均停止此連續 awake 驗收。這些是保守 QA 診斷門檻，並非正式功能效能規格。每輪及 soak 重算完整健康樣本、進度與跨日事件；零有效量測只記待審查，不證明流量精度。健康記錄本身會帶來少量 I/O，CPU/RSS 仍須另行驗證普通模式。歷史健康旗標不是完整 SQLite 檢查；真正跨日資料保存尚需比對歷史庫。

### 每五分鐘資源觀測與每小時資料快照

僅 soak 階段（不混入三輪閒置測量）每隔至少 300 秒使用唯讀 ps/lsof 取得目標程序的 descriptor、執行緒列數、子孫程序數/RSS 與殭屍狀態；不保存程序名稱、指令列或原始輸出。平台不支援的欄位為 null，趨勢只供審查，不推論洩漏。每隔至少 3600 秒及觀測到換日時檢查私有日帳本 JSON、SQLite 唯讀單一快照的 quick_check、foreign_key_check、資料表與所有日期/方向/分帳合計；遇到 live sidecar 或忙碌保留不確定，不強行開啟/修復。換日時以已觀測前日方向流量為下限檢查歷史紀錄，無證據保留待審查；發現矛盾停止。此項不證明完整歷史、真實流量精度或同時跨庫原子性。資料快照每次有限時限，若造成採樣缺口則不得完成驗收。原始局部日帳本數值仍留於私有目錄，不自動上傳。

### 合成壓力、原生 fixture 耗時、定期回歸

Swift 新增七天共 604,800 個合成計量週期的壓力測試：連續兩個計量來源、零流量、超過 4 GiB、遺失/重複樣本、世代重置、歸屬切換與跨日；以明確輸入推導期望值，不生成實際網路流量。雙 App fixture smoke 現在額外記錄四個原生介面的建構與排版耗時（不等於正式面板點擊至可操作的 300ms 指標）。Soak 自開始及每六小時重跑一次 Python 與已建置 Swift fixture 測試，以單一有限時 worker 執行；不在閒置 benchmark 執行，不重建 App 或啟動 production delegate。主採樣仍持續，任一回歸失敗、缺少預定輪次或證據不符不得完成驗收；中止時已開始的有限時測試命令可能先結束。完整 168h 預定 28 輪。報告提升為 schema v2，舊無心跳報告不能作為此新版完成證據。

### 原生資源計數與崩潰索引

每五分鐘嘗試 macOS 公開 `proc_pid_rusage(RUSAGE_INFO_V2)` 讀取選定程序磁碟實際讀寫累積位元組、physical footprint、package idle/interrupt wakeups（參考 Apple sys/resource.h），不取得 UUID、不用 sudo；不支援則 null，喚醒數不是能耗焦耳。保存區間 CPU 峰值（60 秒平均，不是瞬時峰值）。僅計數使用者 DiagnosticReports 中符合程式檔名前綴且在觀測開始後修改的常見崩潰/卡死報告，不讀內容或留名稱；不證明歸屬與完整性。背景心跳包含 provider/DNS busy 監控。資料庫檢查加上精確欄位及物件清單。

QA 心跳另外保存自啟動累積的最大採樣年齡、成功儲存間隔、背景探測最大持續時間與安全停寫/休眠/日期保護 tick 次數，避免兩次外部觀測之間已恢復的異常被抹去。失敗檢查點包含去識別錯誤分類與觀測時間。完成或中止後請正常退出 QA App；普通啟動不會繼續 QA 心跳寫入。

### 驗收引擎自我測試（schema v3）

CI 與無人值守前置流程均強制對兩個實際建置執行檔執行 `qa_preflight.py`：不建立正式 delegate，使用私有暫存心跳、合成四次 tick，驗證已恢復的安全停寫仍被拒絕，且原心跳不得被第二程序覆寫。另用 loopback ephemeral socket 做 IPv4/IPv6 TCP/UDP 雙向各 8192 bytes 的逐位元組比對；不產生宿網流量，不是實體網卡或 App 流量計量證據。IPv6 不支援明確保留不確定。完整報告新增 evidence_gaps，列出未取得的資源/歷史/外部證據；不等於正式驗收通過。修正指紋第二次目錄遍歷錯誤與不安全目的地預覽、雙時鐘差異和報告 wall timestamp 交叉檢查。

整份 schema v3 報告另有完整合成 168h 證據回歸：10,081 點、28 輪回歸、三輪效能及所有前置證據；檢查錯 SHA、遺失缺口清單、缺回歸輪次及竄改日誌必須被拒絕。這些測試只在私有暫存建立合成資料，絕不可當成實機證據。前置 loopback/心跳 JSON 也獨立核對，不只看成功 marker。Soak 每小時輸出進度；最終審查短試與效能未達標的完整報告也會重算。

新版啟動流程不再要求手動輸入 PID：候選 App 必須由使用者依指令開啟，等待專屬私有心跳（最多五分鐘）並核對執行檔內容、關閉面板。閒置區間保留 App 視窗可見 tick 次數，若面板曾被開啟不得通過該區間；不證明全系統閒置。報告額外核對三輪及 soak 的牆鐘區間順序、整體開始/完成範圍與兩個候選的完整指紋、版本欄位。仍不自動啟動、關閉、重新啟動實際 App。
