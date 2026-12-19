# NCHU-NetGuard (興大宿網守護者)

[![macOS](https://img.shields.io/badge/Platform-macOS%2014.0%2B-black?style=flat&logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Language-Swift%206.0%2B-orange?style=flat&logo=swift)](https://swift.org)
[![License: CC0-1.0](https://img.shields.io/badge/License-CC0--1.0-blue.svg)](LICENSE)

專為**中興大學（NCHU）宿舍網路與校園 Wi-Fi 環境**設計的 macOS 原生常駐狀態列流量監測與網路防護工具。

> 本工具為獨立開源專案，非中興大學官方產品。所有網路操作須符合校方及網路服務提供者規範，且所有具修改性的自動化功能預設關閉（Observe-Only / Dry-Run 優先）。

---

## ✨ 目前實作能力 (Current Capabilities)

### 1. 📊 64-bit 多網卡精準計量與誠實配額對帳
- **獨立帳本與 VPN 去重**：透過 macOS `sysctl` 64-bit 計數器分網卡獨立追蹤（自動排除 `utun`／`lo0` 等虛擬介面重複計費），歷史紀錄以 SQLite 單調遞增保存。
- **查看與記帳分開**：切換查看帳本不會重新歸類流量。未辨識介面、連線切換時兩次取樣之間歸屬不明的流量會保留在「未分類」，不移入宿網或校園 Wi-Fi。所查看分區未取得可用樣本時顯示未量測；校方榜單只作查詢參考，不補成本機用量。
- **Wi-Fi 連線身分**：以本機連線事件及低頻基地台身分讀值維持證據，不送出網路探測來辨識基地台。事件不足、基地台身分因權限而不可讀或證據過期時，暫記未分類。基地台識別碼不寫入日帳或診斷。 不會在啟動時要求定位；如需啟用系統辨識，可在選單列的「網路名稱與分類」手動允許。App 不讀地理座標。
- **本機存檔會重試**：資料庫短暫無法開啟或讀寫時，尚未存檔的樣本留在本次執行中，歷史統計會顯示原因並自動重試。存檔排程按經過時間，不會因調整系統時鐘而停擺；資料仍依本地午夜分日。
- **本機清理**：手動清理日期範圍時，用量、通知紀錄和稽核保留上限會在同一次資料庫操作中完成。「清除所有本機資料」會先讓已開始的寫入完成，確認 SQLite 清除成功後才重置畫面和暫存流量；若清除失敗，保留原紀錄和未存流量。清除成功後，舊版檔案仍留在原處，但同一份帳本不再自動匯入它，即使 App 偏好被重置。仍可手動匯入一次，且不會重新啟用自動匯入。
- **日帳為已記錄量**：跨午夜但無法分日的增量保留在 CSV 的 `crossDayUnassigned` 列，日期只是收到樣本的日期；不計入當日圖表或配額。正常退出最多等待 2 秒做最後存檔；下次開啟會告知上次最後寫入未能確認的情況。
- **預測只涵蓋本機日帳**：下載門檻倒數不跨本地午夜。突波偵測需要實測速率和足夠連續樣本；沒有資料時顯示「待觀測」，不會顯示正常。
- **歷史統計的日期範圍**：圖表固定顯示近 14 個本地日曆日（含今天）。空白代表沒有可分日的已存紀錄，不是 0；有明確 0 值時以圓點顯示。CSV 只匯出近 365 個本地日曆日內實際存下的列，不替缺日補值。
- **本機用量通知（預設關閉）**：在歷史統計頁啟用，不改動網路。只使用各已辨識校園分區的本機已記錄量，分上傳／下載；單次跨多級僅送最高一級，同日同分區同方向重開不重送已由 macOS 接受的級別。系統通知是否呈現取決於 macOS 設定。強制結束若剛好在系統接收與資料庫更新之間，會比對現存系統通知，但不宣稱能涵蓋所有中斷時機。
- **保守預設門檻與來源揭露**：
  - 宿網有線預設採 **7 GB 下載 / 4 GB 上傳**作為保守提醒門檻（依據 2023 年興大計資中心全校宿網公告；現行《興大二村公約》115/6/25 修訂第 26 條記載為流入 8 GB / 流出 5 GB、超量限速於 `05:00` 恢復）。
  - 本機帳本固定依電腦**本地午夜 `00:00`** 換日；校方 `05:00` 恢復限速不等於已確認流量計數歸零，介面與契約已將兩者拆分顯示。
- **誠實新鮮度與未上榜判定**：Top 1000 與鎖卡名單全程維持嚴格系統 TLS 驗證（`NG-001`），絕不繞過憑證；「未上榜 (`notListed`)」不會偽裝成 `0 GB` 或把本機 `unknown`/`stale` 洗綠成正常狀態。 榜單的抓取時間不等於校方計量時間；鎖卡查詢超過 5 分鐘會標為過期，未列名不代表安全證明。

### 2. 📈 原生低耗能選單列監測
- 原生 AppKit `NSStatusItem`＋CoreText 預渲染位圖，支援**即時雙色鏡像波形＋雙行網速**、**波形＋網速＋配額**與**精簡配額模式**三種樣式。未取得可靠的即時速率時顯示未量測，而非 0；面板近 60 秒趨勢按實際取樣時間繪製，讀取中斷不會補 0 或跨缺口連線。
- Popover 與 6 分頁 Dashboard 採點擊懶載入、關閉即釋放記憶體，背景常駐低 CPU／低記憶體開銷。

### 3. 🛡️ 交易式自動備援與建議型防護（預設關閉）
- **自動 Wi-Fi 備援（95%）**：預設停用且鎖定 Dry-Run 預演模式；需明確開啟授權與關閉 Dry-Run 才會透過 `TransactionalRecoveryCoordinator` 執行具快照、後置條件驗證與自動回滾／Safe Mode 的服務排序切換，並支援 opt-in 保護進行中的開發／AI 工作流（Codex / Antigravity / VS Code / Git / SSH）。
- **離座／闔蓋守護（Lid & Idle Guard）**：透過 `IOKit`（`AppleClamshellState`）、`CGDisplayIsBuiltin`（辨識闔蓋外接螢幕桌面模式）、`CGEventSource` 與 `pmset` 音訊斷言偵測無人值守狀態，**目前僅提供通知／稽核建議，絕不強制暫停或終止任何程序**。
- **雙軌分流（Split Routing）與 P2P 自動終止**：新版原生面板中目前維持**停用／尚未接線**狀態（`NG-005` / `NG-009` 考量，避免寫死 CDN 網段或未授權終止程序）。

---

## 🛠️ 專案架構 (Project Structure)

```text
NCHU-NetGuard/
├── Package.swift               # SwiftPM 多模組封裝定義
├── Sources/
│   ├── NetGuardCore/           # 核心資料契約、配額門檻與安全錯誤型別
│   ├── TrafficEngine/          # 64-bit sysctl 讀取、去重計數器與配額對帳引擎
│   ├── NetworkEngine/          # 證據型網路分類器、Ping 解析與備援品質閘門
│   ├── CampusProviders/NCHU/   # 興大 Top 1000／鎖卡解析器與速率限制快取
│   ├── DataStore/              # SQLite 歷史帳本、稽核日誌與舊版遷移
│   ├── RecoveryEngine/         # 交易式快照、自動回滾與 Safe Mode 協調器
│   ├── PolicyEngine/           # 規則優先序與受保護工作流延後評估
│   ├── PowerGuard/             # 闔蓋、外接螢幕、閒置與音訊狀態評估
│   ├── WorkflowGuard/          # opt-in 工作流程序比對
│   ├── PredictionEngine/       # 耗盡預估與突波異常偵測
│   ├── AppMonitor/             # nettop 程序流量聚合（自程序啟動累計）
│   ├── Diagnostics/            # 去識別化診斷與隱私遮罩
│   └── PlatformAdapters/       # macOS networksetup 與帶超時子進程封裝
├── Apps/NetGuardApp/           # 原生 macOS 狀態列 App 與 6 分頁 SwiftUI 儀表板
├── Sources/NetGuardCLI/        # Swift CLI（`netguard-cli --json`）
├── scripts/traffic_monitor.py  # Python CLI 查詢工具
├── tests/ & Tests/             # 靜態安全測試、CLI 契約測試與 SwiftPM XCTests
├── src/                        # 已棄用的舊版單檔 App（僅供封存參考）
├── docs/                       # ROADMAP、ARCHITECTURE、THREAT_MODEL 與實機驗證報告
└── Makefile                    # 建置、安裝與測試腳本
```

---

## 🚀 編譯與安裝 (Build & Run)

### 系統需求
- macOS 14.0 (Sonoma) 或更高版本
- Apple Silicon (M1/M2/M3/M4) 或 Intel Mac
- Xcode Command Line Tools (`xcode-select --install`)

### 建置與驗證
```bash
make build        # 預設編譯原生 App -> build/NCHU-NetGuard.app
make install      # 全新安裝原生 App；已存在時不覆寫
make test         # 執行靜態安全、CLI 契約與全部 SwiftPM 單元測試
make build-legacy # 編譯已棄用的舊版單檔 App -> build/NCHUTraffic.app（僅供封存參考）
```

---

已有舊版時，`make install` 會保留它並停止。可用 `make INSTALL_DIR="$HOME/Applications/NetGuard-Review" install` 留存候選。兩份 App 仍共用同一使用者的帳本與設定，不能把不同資料夾當成隔離。含單一執行檢查的原生版本會阻止同帳號第二份 App 開始記錄，但較舊版本不會遵守檢查；換版本前請正常退出原本 App。這不是自動升級或簽署。CI 只在暫存目錄測試。若同時保留不同候選，請在「診斷與復原 → 目前執行的版本」看完整提交與建置狀態；外觀相同的版本號不能用來辨認候選。命令列的 `--build-info` 可在不啟動監測的情況下查看同一資訊。

## ✅ 試用前準備

[原生候選版驗收清單](docs/NATIVE_CANDIDATE_ACCEPTANCE.md)包含：可驗證且不覆寫的 SQLite 備份、原生 bundle 的離線自檢，以及私人網路切換、睡眠、測試通知與 30 分鐘長跑的實機步驟。日帳只代表已觀測區間，CI 沒有標成已完成的真機項目仍需實際確認。

## 📜 開發藍圖與授權

- 開發規格與安全護欄見 [docs/ROADMAP.md](docs/ROADMAP.md)、[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)、[docs/THREAT_MODEL.md](docs/THREAT_MODEL.md) 與 [docs/R5_REAL_DEVICE_VALIDATION.md](docs/R5_REAL_DEVICE_VALIDATION.md)。
- 本儲存庫採用 [CC0 1.0 Universal](LICENSE)（SPDX: `CC0-1.0`）。
