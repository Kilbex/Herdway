# Herdway

**找出修改過某個檔案的工作階段，查看剩餘額度，並交由另一個代理程式接續工作。**

Herdway 是一款專為 **Claude Code、Codex、Antigravity、Cursor、OpenCode 與 Copilot CLI** 打造的原生 macOS 應用程式。它會直接讀取這些工具原本就儲存在 Mac 上的本機紀錄，讓你無需建立 Herdway 帳號，就能跨專案搜尋對話、檢視尚未完成的變更並診斷設定問題。

[![CI](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml)
[![最新版本下載](https://img.shields.io/github/v/release/Kilbex/Herdway?label=Download&color=167963)](https://github.com/Kilbex/Herdway/releases/latest)
[![MIT 授權條款](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14.5 或更新版本](https://img.shields.io/badge/macOS-14.5%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · 繁體中文 · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

[下載](#下載) · [在 Mac 上建置](#在-mac-上建置) · [體驗工作階段交接](#體驗工作階段交接) · [探索應用程式](#探索應用程式) · [隱私權與權限](#隱私權與權限) · [命令列工具](#命令列工具)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
  <img src="docs/assets/overview-light.png" alt="Herdway 概覽畫面，顯示近期的開發工作階段、剩餘額度與一項設定問題" width="100%">
</picture>

*以上概覽使用合成資料呈現。在此範例中，Claude Code 的某個額度視窗僅剩 12%，而 Codex 的每週額度尚餘 59%。*

## 體驗工作階段交接

假設 Claude Code 在修復問題到一半時觸發了使用上限。接手的人員或下一個代理程式需要清楚掌握哪些檔案已經修改，以及還有哪些測試尚未執行。

1. 開啟**工作階段（Sessions）**並篩選**因上限結束（Ended on a limit）**。選取該對話，檢視其最後回覆、已記錄的編輯清單與目前的 Git 狀態。
2. 在**專案（Projects）→ 記憶與紀錄（Memory & notes）**中，檢查該資料夾對應的**下一個代理會收到的內容…（What the next agent gets…）**。視需要啟用工作紀錄並連接接手的代理程式。
3. 從已結束的工作階段中，選擇**在 Codex 中繼續（Continue in Codex）**。審閱建議的交接提示詞、補上剩餘的驗證項目，然後選擇**複製（Copy）**或**在終端機開啟（Open in Terminal）**。
4. 選擇在終端機開啟時，新的工作階段會在相同資料夾中啟動。請要求代理程式在開始編輯前，先對照目前工作樹核對該份紀錄。

只要本機已安裝 Claude Code、Codex 或 Antigravity 用戶端，即可對支援的工作階段使用「繼續」功能。若想回到原本的對話脈絡，請在支援的工作階段中使用**在終端機恢復（Resume in Terminal）**。

## 下載

直接從 [GitHub Releases](https://github.com/Kilbex/Herdway/releases/latest) 下載通用版 macOS 磁碟映像檔（支援 **Apple 晶片與 Intel**，需要 **macOS 14.5 或更新版本**）：

1. 從[最新發行版本](https://github.com/Kilbex/Herdway/releases/latest)下載 **`Herdway-2.3.0.dmg`** 與 **`SHA256SUMS.txt`**，並可選擇驗證雜湊值：

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. 開啟 DMG 映像檔，將 **Herdway** 拖曳至 **Applications（應用程式）**。
3. 退出磁碟映像檔，並從 **Applications** 開啟 **Herdway**。

**首次啟動（ad-hoc 簽章，未經 Apple 公證）：** SHA-256 校驗碼僅用於驗證下載位元組是否完整，而非代表 Apple 公證。首次啟動若遭 macOS 阻擋，請點選**完成（Done）**，開啟**系統設定 → 隱私權與安全性（System Settings → Privacy & Security）**，捲動至**安全性（Security）**並按一下**強制打開（Open Anyway）**（macOS 15 Sequoia 及更新版本已移除 `Control-click → 打開` 覆寫方式）。亦可在安裝後於終端機移除下載隔離屬性：

```sh
xattr -dr com.apple.quarantine /Applications/Herdway.app
```

由於 ad-hoc 簽章會隨每次建置而異，更新後 macOS 可能會再次要求桌面、文件與下載資料夾的存取權限；若想在更新之間保留權限，請參考下方步驟於本機自行建置並簽章。GitHub Release 版本不含內建更新來源，請於儲存庫使用 **Watch → Custom → Releases** 追蹤新版本。

## 在 Mac 上建置

Herdway 適用於 **macOS 14.5 或更新版本**。從原始碼建置需要 **Xcode 27.1**、Git，以及可透過 `python3` 執行的 Python 3.11 或更新版本。Xcode 專案檔已納入版本控制。

若在 Xcode 26.6 建置 arm64 Release 目標時遇到 Swift 編譯器當機，請改用 Xcode 27.1。可執行 `xcodebuild -version` 確認終端機目前使用的版本。

在欲存放原始碼的目錄下，將下列四個儲存庫**並列複製（clone）**於同一層目錄。Xcode 會透過相對路徑解析其餘三個函式庫。

```sh
git clone https://github.com/Kilbex/Herdway.git
git clone https://github.com/Kilbex/MemoPier.git
git clone https://github.com/Kilbex/MCPTare.git
git clone https://github.com/Kilbex/QuotaPier.git

cd Herdway
python3 -B ../MemoPier/tools/prepare-build.py
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -configuration Release -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- build
open build/DerivedData/Build/Products/Release/Herdway.app
```

此步驟會在簽出目錄中建立一個 ad-hoc 簽章的應用程式，無須安裝至 `/Applications` 即可試用。首次掃描前，歡迎畫面會說明本機存取範圍。

<details>
<summary>安裝、簽章或自行封裝建置版本</summary>

- 執行 `tools/install.sh --restart` 即可建置、安裝至 `/Applications` 並重新開啟 Herdway；安裝腳本可直接取代現有版本。
- 執行 `tools/signing.sh` 可檢視可用的簽章身分。如果你擁有本機開發憑證，可透過 `tools/signing.sh pin` 將選擇寫入被 Git 忽略的 `Config/Signing.local.xcconfig`。穩定的簽章身分可協助 macOS 在多次重建之間記住資料夾權限。
- 執行 `python3 -B tools/memory_release.py check` 可比對本機 MemoPier 與[鎖定的輸入版本](Config/MemoPier.lock.json)。若有差異，封裝前請先切換至紀錄中所指定的 MemoPier 修訂版本。
- `tools/make_dmg.sh` 會在 `dist/` 目錄下建立磁碟映像檔。本機 ad-hoc 建置不含 Apple 公證（notarization）。

</details>

## 探索應用程式

按下 **⌘K** 可快速跳轉至工作階段、專案、技能或命令；按下 **⌘?** 即可開啟內建使用指南。

| 檢視 | 快捷鍵 | 實用的初次檢查 |
| --- | --- | --- |
| 概覽（Overview） | `⌘1` | 開啟**額度（Quotas）**查看重設時間與資料新鮮度，或開啟**用量（Usage）**檢視每日總計與 API 費率估算。 |
| 診斷（Doctor） | `⌘2` | 找出遺失的執行檔、緩慢的掛鉤，或代理程式無法辨識的技能，並在套用修正前先檢視變更內容。 |
| 專案（Projects） | `⌘3` | 比較各代理程式記錄的啟動上下文，並對照指示檔、技能與 MCP 工具的估算消耗。 |
| 工作階段（Sessions） | `⌘4` | 輸入關鍵字依標題或專案篩選，按 Return 鍵即可搜尋對話內文；篩選**未提交的編輯（Edits uncommitted）**即可回顧未完成的工作。 |
| 即時執行階段（Live Runtime） | `⌘5` | 找出正在等待輸入的執行中代理程式，或代理結束後仍殘留的 MCP 處理程序。 |
| 清單（Inventory） | `⌘6` | 將任何技能、規則、掛鉤、外掛或 MCP 伺服器追溯回設定它的來源檔案。 |
| 代理程式（Agents） | `⌘7` | 將已安裝的版本與設定值，與過往工作階段中實際記錄的數值進行比對。 |

<details>
<summary>檢視範例專案中的「工作階段」與「診斷」畫面</summary>

**工作階段（Sessions）**彙整跨代理程式的所有對話。下方篩選條件可區分使用上限、錯誤與尚未提交的檔案變更。

![跨六個代理程式的工作階段歷史紀錄，附有錯誤、上限與未提交編輯的篩選條件](docs/assets/sessions-dark.png)

**診斷（Doctor）**會明確指出具體的設定問題。在此範例中，同一個專案同時受到遺失伺服器命令與過慢掛鉤的影響。

![診斷畫面顯示技能預算警告、遺失的 MCP 命令與掛鉤耗時](docs/assets/doctor-light.png)

</details>

功能涵蓋範圍會依代理程式與版本而有所不同。舉例來說，Cursor 桌面版歷史紀錄支援對話搜尋，但缺乏額度讀數與終端機恢復命令。Git 回報的是檔案的目前狀態，其中可能包含工作階段結束後的額外修改。部分讀取結果皆會有明確標示，而估算值則以 `≈` 標記。

## 隱私權與權限

- **資料留在你的 Mac 上。** Herdway 會將索引、工作紀錄、選用的專案記憶與編輯備份皆儲存在本機，且不含任何分析遙測。在將紀錄分享給程式設計代理之前請先檢閱內容，因為代理可能會將上下文傳送至其模型供應商。
- **安全的檔案變更。** 支援的設定編輯會先顯示差異對比（diff）、建立本機備份並偵測期間是否發生外部修改。你可以使用 **⌘Z** 復原支援的編輯，或在**設定 → 備份（Settings → Backups）**檢視已儲存的版本。Git 檢查不會向遠端儲存庫執行 fetch。
- **主動檢查說明。** MCP 測試可能會啟動已設定的處理程序或連線至端點，核准前請務必檢視不受信任專案的設定定義。Antigravity 的用量重新整理可能會透過 `agy` 聯繫其供應商。你可以在**設定 → 一般 → 掃描（Settings → General → Scans）**檢視並調整自動檢查項目。

詳細說明請參閱[安全性與本機存取](SECURITY.md)。分享任何螢幕截圖或診斷報告前，請使用隱私模式（**⇧⌘P**）並逐一檢查內容。

## 命令列工具

每個套件皆可獨立於應用程式之外運作，並內建離線示範功能。

| 專案 | 安裝後試用 | Swift 函式庫 |
| --- | --- | --- |
| [MemoPier](https://github.com/Kilbex/MemoPier) | `memopier demo` 示範一項決策與一次交接如何在三個代理程式間流轉。 | `MemoPierKit` |
| [MCPTare](https://github.com/Kilbex/MCPTare) | `mcptare demo` 比較工具數量、啟動時間與估算的 Schema Token 大小。 | `MCPTareKit` |
| [QuotaPier](https://github.com/Kilbex/QuotaPier) | `quotapier demo --compact` 預覽適合終端機的單行額度顯示。 | `QuotaPierKit` |

## Vigla 整合計畫

Herdway 將在後續更新中整合增強版 [Vigla](https://github.com/Kilbex/Vigla)。Vigla 讓多個代理程式在各自獨立的 Git 工作樹中平行開發，並在合併前審查各項變更。

## 在地化

Herdway 支援 **English (`en`)、简体中文 (`zh-Hans`)、繁體中文 (`zh-Hant`)、日本語 (`ja`)、한국어 (`ko`)、Español (`es`)、Français (`fr`) 與 Deutsch (`de`)**。預設情況下，Herdway 會遵循 macOS 系統語言偏好設定（或 `HERDWAY_LANG` 環境變數）。你隨時可在**設定 → 一般 → 工作區 → 語言（Settings → General → Workspace → Language）**中切換語言，同時也會同步 `MCPTareKit`、`QuotaPierKit` 與 `MemoPierKit` 的顯示標籤。譯文存放於標準的 Apple String Catalog [Herdway/Resources/Localizable.xcstrings](Herdway/Resources/Localizable.xcstrings) 與 [Herdway/Resources/InfoPlist.xcstrings](Herdway/Resources/InfoPlist.xcstrings)，可使用 `python3 tools/sync-l10n.py --check` 進行驗證。

## 參與貢獻

請從[建置與測試指南](CONTRIBUTING.md)開始。若想進行聚焦的貢獻，建議使用合成測試檔案重現缺少的代理紀錄或設定邊界案例。執行測試資料套件時不會觸發真實代理或即時 MCP 檢查：

```sh
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  CODE_SIGN_IDENTITY=- test \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests
```

[變更紀錄](CHANGELOG.md) · [回報問題](https://github.com/Kilbex/Herdway/issues) · [安全性](SECURITY.md) · [MIT 授權條款](LICENSE) · [第三方聲明](NOTICE)
