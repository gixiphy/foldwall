# 零資料夾靜態蒙太奇自動輪換實作計畫

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 零資料夾但相簿或網路影像可用時，排程到期仍持續寫出新的靜態蒙太奇；來源不可用時如實顯示狀態。

**Architecture:** 保留現有 `Scheduler → WallpaperCoordinator.performRefresh → SourcePool → StillPipeline` 路徑。只在零資料夾且歷史紀錄已排光可用影像時，讓靜態管線降級重用跨輪影像；每一張蒙太奇內仍無重複，正常未耗盡時仍遵守展示次數限制。來源是否「已設定」由設定判斷，是否「可用」由池與合成結果判斷。

**Tech Stack:** Swift、AppKit、PhotoKit、XCTest、Xcode `Foldwall` scheme。

**Spec:** `.coord-evidence/REQ-20261205-1-understanding.md`；`.coord-evidence/input-fi-clarify.md`。

## 全域限制與基線

- 需求：`REQ-20261205-1`。基線：`9c79fb54306fced67f6a2af5c27d237022e4fb3e`。實作從本計畫 commit 接續；若失敗，產品程式回到此基線，保留計畫 commit 與原有未追蹤 `.coord-evidence/`。
- 只修靜態蒙太奇自動輪換。影片桌布、影片輪換、新來源站台、OAuth、發佈與設定頁視覺均不在範圍內；不出設計圖。
- 權限只到本 worktree 本機 commit；不 push、不開 PR、不合併、不部署；不 sudo、不碰密鑰。
- 未在本計畫點名的舊測試，不改預期值或刪除。

## 現況與根因假說

- `WallpaperCoordinator.start` 建立 15 秒心跳；`Scheduler.handle(.tick)` 到期回傳 `.refresh`，`dispatch` 會呼叫 `refreshNow`。這條路沒有資料夾門檻。
- `performRefresh` 即使 `indexRoots` 為空，也會把 `photosPool.images`、`remotePool.images` 附加成 `SourcePool.Group`；`SourcePool.groupByRoot` 在零根目錄回空，不會丟掉後加的兩組。
- `StillPipeline.refresh` 每台螢幕用 `DisplayHistory.excludedKeys` 排掉近期已展示的圖；預設 `DisplayRepeatPolicy` 是一天內最多一次。池若有限且兩次補貨間隔 30 分鐘，幾輪後可用圖全被排除；`loadPieces` 回空、`written` 為空、`poolWasEmpty` 為真，而 Scheduler 仍如期重排。網路 API 若回傳同一批 ID，補貨也未必增加新圖。這能解釋「有來源、排程在走、畫面不換」；目前是程式路徑推論，尚無使用者機器的運行日誌，須由下列失敗測試確認。
- `Status.hasNoSources` 現以快取張數判斷相簿與網路。已設定但快取暫空時會顯示「尚未加入任何來源」，造成錯誤引導。

## 檔案

| 檔案 | 責任 |
|---|---|
| `FoldwallCore/StillPipeline.swift` | 新增零資料夾專用的歷史耗盡降級參數；先正常抽，無可用圖且池至少有兩個不同路徑時再無歷史排除重抽；重抽後須有至少兩張不同來源的可解碼圖才寫出。 |
| `Foldwall/WallpaperCoordinator.swift` | 只在 `indexRoots.isEmpty` 且相簿／網路池非空時傳入降級參數；將來源設定狀態寫入 `Status`；記錄排程到期、池數、寫出數與耗盡降級供診斷。 |
| `Foldwall/MenuBarView.swift` | 使用修正後的 `hasNoSources`，維持現有畫面結構；已設定但池空沿用「來源無可用影像」。 |
| `FoldwallCoreTests/StillPipelineTests.swift` | 新增歷史耗盡、未耗盡、真正空池、同張不重複及預設嚴格模式測試。既有 `testSuccessfulDisplayExcludesImageAcrossScreensAndRefreshes` 預期不改。 |
| `FoldwallCoreTests/SchedulerTests.swift`、`FoldwallCoreTests/SourcePoolTests.swift` | 只執行既有測試，預期不改。 |

## 步驟

### Task 1：讓零資料夾的有限快取可繼續輪換

**Interfaces:** `StillPipeline.refresh(..., repeatPolicy: DisplayRepeatPolicy = ..., allowHistoryFallback: Bool = false)`；呼叫端未傳此參數時行為完全維持。`loadPieces` 保留 `SourceRotation` 的單張無重複機制。

- [ ] 在 `StillPipelineTests.swift` 加 `testHistoryExhaustionFallbackRotatesFinitePhotoPool`：用 3 張不同色、可解碼的圖片與 `DisplayHistory`，兩輪都傳 `pieceCountOverride: 3`，選首輪 `drawnPieceCount(ceiling: 3, seed: ...) == 3` 的 nonce，並確認首輪歷史已記錄池內全部 3 張；第二輪換另一 nonce。重現階段核心尚無 `allowHistoryFallback` 參數，先用既有簽名呼叫；也可先只加預設 `false` 參數但不實作降級分支。先跑此單測，預期第二輪 `written` 為空。完成降級後兩輪才傳 `allowHistoryFallback: true`，斷言第二輪 `written == [displayA.id]`、`poolWasEmpty == false`、桌面寫入 URL 不同。測試中以 recording composer 或讀合成結果斷言每次傳入的影像來源不重複。
- [ ] 加 `testHistoryFallbackDoesNotBypassAvailableFreshImage`：預先只記錄池中一張，剩下兩張新圖；傳 `allowHistoryFallback: true`，斷言合成使用未被歷史排除的圖，沒有提早重用。先跑，記下結果。
- [ ] 加 `testHistoryFallbackKeepsEmptyAndSingleImageHonest`：真正空池、只有一張已用圖，以及一張可解碼圖混一張壞檔或過小圖，都不寫新桌布且 `poolWasEmpty == true`；一張圖無法保證視覺變換，不用同圖覆寫冒充輪換。
- [ ] 在 `StillPipeline.refresh` 加 `allowHistoryFallback` 預設 `false`；每台螢幕先沿用現有 `excludedKeys` 抽圖。只有結果為空、原池至少有兩個不同標準化路徑、且 `allowHistoryFallback` 為真時，使用同一 seed、空的歷史排除集合再抽一次；壞檔／過小圖仍由 `ImageLoader` 篩掉。降級重抽後檢查成功解碼的不同來源 key 至少 2 個，否則 `written` 不增加、`poolWasEmpty` 設為 `true` 並保留原桌布。只在成功 `setDesktopImageURL` 後記錄歷史。
- [ ] 跑三個新增單測與既有 `testSuccessfulDisplayExcludesImageAcrossScreensAndRefreshes`、`testEmptyPoolWritesNothing`、`testAllUndecodablePoolWritesNothing`；全部 PASS。不要改舊測試預期。
- [ ] `git add` 僅本 Task 的程式與測試，commit `fix(still): rotate after finite source history exhausts`。

### Task 2：接回排程並修正來源狀態

**Interfaces:** `Status.hasNoSources` 仍回傳 `Bool`；另有明確的已設定相簿／已啟用網路圖片來源旗標。`performRefresh` 依 `indexRoots.isEmpty && (!fromPhotos.isEmpty || !fromRemote.isEmpty)` 傳 `allowHistoryFallback`。影片來源不計入靜態圖池。

- [ ] 在 `WallpaperCoordinator.Status` 增加相簿／網路圖片「已設定」旗標，於 `performRefresh` 的暫停規則前從 `settings.photoAlbums` 與 `settings.remoteSources` 更新。`hasNoSources` 使用資料夾、離線資料夾與這兩個旗標判斷；快取張數只代表可用性。`MenuBarView` 不改版面或樣式，確認已設定但快取空時走「來源無可用影像」。
- [ ] 在 `performRefresh` 對零資料夾且至少一個非空相簿／網路池傳 `allowHistoryFallback: true`。不改 `Scheduler.handle`、來源公平輪抽、補貨節流、影片 `skipIDs` 或設定頁。
- [ ] 在既有 `Log.pipeline` 診斷輸出中加入排程到期與每輪 `pool.count`、`outcome.written.count`、`outcome.poolWasEmpty`、是否啟用歷史降級；不新增持續記錄圖片路徑或 API key。若有失敗，保留錯誤資訊供驗收分辨「有排程但寫入失敗」。
- [ ] 建置 app，跑 `SchedulerTests`、`SourcePoolTests`、`StillPipelineTests`；這些 `FoldwallCoreTests` 不連結 app target，無法驗證 `hasNoSources` 或 `performRefresh` 的 `allowHistoryFallback` 接線。實作與驗收須人工核對已設定但池空、完全未設定，以及有資料夾時不啟用降級的 app 行為；未能實機覆蓋的項目明列「已實作但未實機驗證／要 Fi 看」，不可只憑 Core 單測通過宣稱接線已驗證。只把本 Task 的程式檔 commit 為 `fix(still): enable no-folder rotation and correct source status`。

## 測試

1. **先重現再修**：在基線或 Task 1 未實作降級分支時，以既有 `refresh` 簽名（或僅先新增預設 `false` 參數）執行歷史耗盡單測。固定 `pieceCountOverride: 3`，並選擇首輪實際抽取 3 片、歷史記滿 3 張的 nonce（或預先記滿 3 張歷史），必須看到第二輪 `written` 為空；保留測試輸出與執行命令。若無法重現，先檢查 `pauseRotation`、`PowerTier.paused`、`skipIDs`、快取是否真的可解碼及 `setDesktopImageURL` 是否拋錯，再調整根因，不把假說當已證實。
2. **單元測試**（本機，一次一個 `xcodebuild`）：`xcodebuild -project Foldwall.xcodeproj -scheme Foldwall -configuration Debug -destination 'platform=macOS' -derivedDataPath /tmp/foldwall-no-folder-derived test -only-testing:FoldwallCoreTests/StillPipelineTests -only-testing:FoldwallCoreTests/SchedulerTests -only-testing:FoldwallCoreTests/SourcePoolTests`。結果需 exit 0；記錄執行 commit、機器、通過／失敗數與 log 路徑。若環境要求 test-gate，先依協調者指定入口執行，不繞過。
3. **建置**：`xcodebuild -project Foldwall.xcodeproj -scheme Foldwall -configuration Debug -destination 'platform=macOS' -derivedDataPath /tmp/foldwall-no-folder-derived build`，exit 0；M5 同時只跑一個 xcodebuild，負載或空間過門檻則排隊。
4. **整合／失敗情境**：在獲准的本機測試環境，零資料夾分別設相簿、網路、相簿+網路，每種至少兩張不同的可解碼影像，以最短既有 5 分鐘間隔觀察跨兩次到期的桌布檔名與內容變化、log 的 pool/written 數。另驗暫停、規則暫停、斷網／相簿授權不可用、零圖、僅一張、一張好圖混一張壞檔或過小圖、螢幕跳過及重啟後歷史仍存在的情況；人工核對 `hasNoSources` 兩種選單分支與有資料夾時不啟用 `allowHistoryFallback`。不自動點 TCC，不讀真實 API key，需 Fi 帳號／權限的項目明列「需人工」。若無法實機覆蓋 app target 接線，回報標「已實作但未實機驗證／要 Fi 看」。

## 驗收條件

| 情境 | 可查證結果 |
|---|---|
| 零資料夾＋相簿正常（至少兩張） | 排程到期後 `written > 0`，第二次到期仍有新桌布檔案與不同內容；相簿補貨不阻塞排程。 |
| 零資料夾＋網路圖片正常（至少兩張） | 同上；即使 API 再回同一批 ID、歷史耗盡，仍能輪換；不把影片來源算進靜態池。 |
| 零資料夾＋相簿和網路 | 兩組都在池內，至少一次新鮮圖片可用時優先遵守展示歷史；單張蒙太奇內沒有重複來源檔。 |
| 已設定但無可解碼圖 | `written == 0`，保留現桌布；選單狀態為「來源無可用影像」，不顯示「尚未加入任何來源」或只提示加資料夾。 |
| 僅一張可解碼圖，另有壞檔或過小圖 | 歷史耗盡後降級重抽仍不足兩個不同可解碼來源；`written == 0`、`poolWasEmpty == true`，保留現桌布。 |
| 完全未設定來源 | 選單仍顯示「尚未加入任何來源」與來源設定入口。 |
| 有資料夾／暫停／影片螢幕 | 既有排程和靜態合成測試通過；有資料夾時不啟用歷史降級，暫停不換，影片螢幕不被靜態管線覆寫。 |

實作與驗收依 `10-report-format.md` §10.1、§10.2 回報精確候選 commit、命令、exit code、證據路徑與 SHA256；`FoldwallCoreTests` 全綠只證明 Core 行為，不能單憑它宣稱 app target 的 `hasNoSources`／`allowHistoryFallback` 接線已驗證。未實機覆蓋的功能點照實列「已實作但未實機驗證／要 Fi 看」。本計畫本身只做文件檢查與本機 commit，沒有聲稱產品測試已通過。

## 假設與理由

- Fi 的「自動桌布都沒有變換」優先於有限快取已耗盡時的跨輪絕對不重複；因此只有零資料夾、至少兩張不同來源圖且歷史排光時才降級。單張內絕不重複，未耗盡時不放寬。若 Fi 要求展示次數限制絕對不能降級，必須另定「快取不足時停止輪換」的產品語意，兩者不可同時保證。
- 目前沒有 Fi 機器運行日誌；根因是假說。實作者必須先跑失敗測試與診斷，若不是歷史耗盡，回報具體證據並修訂計畫後再動產品程式。
- 不改相簿匯出批次、網路 API 頻率或多來源平均輪抽；這些路徑沒有發現零資料夾專屬門檻，擴大它們會改動成本或授權行為。
