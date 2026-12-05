//  WallpaperCoordinator.swift
//  把書籤、索引、排程、電源、管線接起來。Timer 與系統通知在這裡翻譯成 Scheduler.Event。

import AppKit
import Foundation
import IOKit.ps
import Observation
import FoldwallCore

@MainActor
@Observable
final class WallpaperCoordinator {

    struct Status: Equatable {
        var sourceCount = 0
        var poolCount = 0
        /// 這一輪的池涵蓋幾個不同來源。蒙太奇是輪流從各來源抽的，
        /// 這個數字就是「一張圖最多能有幾種來源」。
        var sourceGroupCount = 0
        var offlineCount = 0
        var isPaused = false
        var poolWasEmpty = false
        var videoCount = 0
        var remoteCount = 0
        var photosCount = 0
        /// 使用者已勾選至少一個照片相簿（與快取張數無關）。
        var photosConfigured = false
        /// 已啟用至少一個網路**圖片**來源（影片來源不算；與快取張數無關）。
        var remoteImagesConfigured = false
        var sourceError: String?
        var nextDue: Date?
        /// 背景還在走資料夾。池數會邊掃邊長，UI 據此說明。
        var isIndexing = false
        /// 被 VideoBudget 上限擋下的影片支數。
        var videosOverBudget = 0
        /// 已經拷進 extension container 的支數。
        /// 由這裡公布而不是讓設定視窗自己去數目錄：那份 UI 開著的時候
        /// 背景還在拷，自己數一次就永遠停在開窗那一刻的數字。
        var deployedVideoCount = 0
        /// 正在把影片拷進 container。走 SMB 一批可能要好幾分鐘，
        /// 「強制更換片源」按下去若沒有這個旗標，UI 會整段時間看起來沒反應。
        var isDeployingVideos = false
        /// 網路影片來源（Pexels 影片）目前快取到幾支。
        var remoteVideoCount = 0
        /// 目前生效中的狀態規則效果，以及觸發它的原因（給選單顯示）。
        var activeEffects = RuleEffect()
        var activeRuleReason: String?
        /// 影片是否真的備妥（開關開著、規則沒暫停、container 裡有東西）。
        /// 沒備妥時靜態管線會接管那些螢幕，不留無人管的畫面。
        var videoReady = false
        /// 能不能清系統圖片桌布留下的 BMP 快取（見 SystemWallpaperAccess）。
        /// nil＝還沒查過；denied 時跳過清理，UI 帶使用者去開「完全取用磁碟」。
        var systemCleanupAccess: SystemWallpaperAccess?
        /// 正在背景下載的下一支，檔名。選單列用來解釋「按了下一片為什麼沒換」。
        var downloadingNext: String?

        /// 尚未設定任何來源（資料夾／離線資料夾／相簿／網路圖片）才算「還沒設定」。
        /// 快取張數只代表可用性，不參與此判斷——已設定但池空應走「來源無可用影像」。
        var hasNoSources: Bool {
            sourceCount == 0 && offlineCount == 0
                && !photosConfigured && !remoteImagesConfigured
        }
    }

    private(set) var status = Status()
    private(set) var folders: [URL] = []
    /// 解析得出路徑、但這一刻讀不到的根。
    ///
    /// 跟 `folders` 分開：池不吃它們（讀不到的檔抽中也只會物化失敗），
    /// 但索引要知道它們還在——當成「使用者移除了」會把那顆碟的整份索引刪掉，
    /// 掛回來得再付一次全量重掃的錢。
    private(set) var offlineFolders: [URL] = []
    /// 照片圖庫裡有內容的相簿。設定視窗要用它列勾選項，所以放在這裡而不是各自去抓。
    private(set) var albums: [PhotoAlbum] = []

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let bookmarks: BookmarkStore
    @ObservationIgnored private let pipeline: StillPipeline
    /// 系統圖片桌布 extension 替我們產的 BMP 快取（見 WallpaperImageCache）。
    /// 每輪合成後順手清，否則它每輪長 37 MB、從不回收。
    @ObservationIgnored private let wallpaperImageCache = WallpaperImageCache.standard()
    @ObservationIgnored private var folderIndex: FolderIndex!
    /// 本機與外接磁碟的來源用 FSEvents 即時盯著；SMB 看不到別台電腦的修改，
    /// 只靠 FolderIndex 定期的增量檢查（見 DirectoryChangeMonitor）。
    @ObservationIgnored private var changeMonitor: DirectoryChangeMonitor?
    @ObservationIgnored private var watchedRoots: [String] = []
    @ObservationIgnored private let videoLibrary = VideoLibrary()
    @ObservationIgnored private let remotePool = RemoteSourcePool()
    @ObservationIgnored private let remoteVideoPool = RemoteVideoPool()
    @ObservationIgnored private let photosPool = PhotosPool()
    @ObservationIgnored private let focus = FocusModeMonitor()
    @ObservationIgnored private let aggregate = AggregateFolder()
    @ObservationIgnored private let desktopVideo = DesktopVideoEngine()
    @ObservationIgnored private let playlists = PlaylistService()
    var playlistService: PlaylistService { playlists }
    /// libmpv 的偵測與版本提示（見 MPVService）。設定頁讀它。
    @ObservationIgnored let mpvService = MPVService()
    /// 桌面視窗現在用的是哪個核心、為什麼。引擎決定，這裡只是給設定頁看。
    private(set) var playbackCoreStatus: DesktopPlaybackCoreStatus?
    /// 螢幕睡著／鎖定／螢保中。影片暫不暫停只看這個加電源分級（見 syncVideoPause）。
    @ObservationIgnored private var screensAsleep = false
    @ObservationIgnored private var aggregateTask: Task<Void, Never>?
    @ObservationIgnored private var albumsTask: Task<Void, Never>?
    @ObservationIgnored let backup = SettingsBackup()
    /// 播不動的影片先冷卻，不要每輪重新選中同一支。
    @ObservationIgnored private let displayHistory = DisplayHistory(
        fileURL: VideoLibrary.documentsURL.appending(path: "display-history.json"))
    @ObservationIgnored private var playbackCooldown = PlaybackCooldown()

    @ObservationIgnored private var scheduler: Scheduler
    @ObservationIgnored private var heartbeat: Timer?
    @ObservationIgnored private var screenDebounce: Task<Void, Never>?
    /// 一次系統喚醒會連發好幾個通知，合併成一輪 refresh（見 screenDidWake）。
    @ObservationIgnored private var wakeDebounce: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var refreshDebounce: Task<Void, Never>?
    @ObservationIgnored private var videoSyncTask: Task<Void, Never>?
    /// 世代編號：被取代的舊同步工作結束時，不准去動已經換人的把手。
    @ObservationIgnored private var videoSyncID = 0
    @ObservationIgnored private var lastVideoSync: Date?
    /// 本機設定變更比對的節流（見 syncSettingsTick）。
    @ObservationIgnored private var lastLocalSyncCheck: Date?
    /// 已經解析過一次資料夾了。啟動當下 `indexRoots` 是空的，
    /// 這時把目錄推上去就是替別台把來源刪光（見 syncSettingsTick）。
    @ObservationIgnored private var hasLoadedFolders = false
    /// 共用目錄裡有、但這台建不出 bookmark 的路徑（那顆碟沒接在這台上）。
    /// 推目錄時要帶上，理由見 sourceCatalog。
    @ObservationIgnored private var unreachableCatalogFolders: [String] = []
    /// 使用者動作（改來源、切開關）要跳過節流，立刻同步一次。
    @ObservationIgnored private var forceVideoSync = false
    /// 螢幕剛亮起，這輪 refresh 要順便換一批影片。
    @ObservationIgnored private var rotateVideosOnNextRefresh = false
    /// 這些螢幕該往前一支了：影片播完，或使用者按了「下一片」。
    /// 存螢幕 UUID 而不是直接換片，是因為換哪一支要看整批的計畫（避開別台正在播的）。
    @ObservationIgnored private var pendingVideoAdvance: Set<String> = []
    /// 隨機模式的 seed 來源。從時間起跳，否則每次重開都從同一支開始隨機。
    @ObservationIgnored private var videoAdvanceNonce = UInt64(Date().timeIntervalSince1970)
    /// 最近一次 refresh 算出來的影片候選。換片不必重跑整條蒙太奇管線——
    /// 影片可能每幾分鐘就播完一支，每次都重合成一輪是白花的。
    ///
    /// **只留影片清單，不留整份索引快照。** 快照裡還有 69 萬筆的圖片陣列，
    /// 掛在這裡等於在索引重掃之後多釘一份幾十 MB 的舊清單。
    @ObservationIgnored private var lastVideoCandidates: [URL]?
    /// 已經讀得到的影片。雲端路徑才 stat，其餘直接算讀得到。
    /// 抓完或釋放時增刪，不必等下一輪全量重掃。
    @ObservationIgnored private var readyVideos: Set<URL> = []
    /// 診斷正在跑。它會把幾支影片各讀一遍，不該被連按兩次而跑兩輪。
    @ObservationIgnored private var isDiagnosing = false
    @ObservationIgnored private var cycleNonce = UInt64(Date().timeIntervalSince1970)

    init(settings: AppSettings, bookmarks: BookmarkStore = BookmarkStore()) {
        self.settings = settings
        self.bookmarks = bookmarks
        self.scheduler = Scheduler(intervalMinutes: settings.intervalMinutes, now: .now)
        let paths = AppPaths.standard()
        self.pipeline = StillPipeline(
            desktop: WorkspaceDesktopSetting(),
            paths: paths,
            preparer: Materializer(cacheDirectory: paths.smbCache),
            // 網路來源的授權要求標註作者；本機與相簿沒有出處要標，查不到就是 nil
            credits: CombinedCreditLookup([
                CreditStore(directory: paths.remoteCache),
                CreditStore(directory: paths.remoteVideoCache),
            ]), history: displayHistory
        )
        // 背景掃描落地時立刻補一輪，不必乾等到下一個間隔。
        // store：上次的索引落地在磁碟上，冷啟動直接接手，不必重掃一次全量才有圖。
        self.folderIndex = FolderIndex(
            scanner: TreeScanner(),
            store: FolderIndexStore(paths: paths),
            onScanCompleted: { [weak self] in
                Task { @MainActor in self?.refreshSoon("資料夾索引掃完") }
            }
        )
    }

    // MARK: - 生命週期

    func start() {
        observeSystem()
        desktopVideo.ambientGlow = settings.ambientGlow
        // 桌面視窗播不動就冷卻那支、立刻改播別的。桌布沒人看著，
        // 少了這條就是停在黑畫面直到有人發現。
        desktopVideo.onPlaybackFailed = { [weak self] url, reason in
            guard let self else { return }
            self.playbackCooldown.recordFailure(url, now: .now)
            let name = url.lastPathComponent
            self.status.sourceError = String(localized: "影片播放失敗：\(name)－\(reason)")
            self.refreshNow("影片播放失敗")
        }
        // 一支播完了。有預載的話引擎已經自己接上去了，這裡只是更新帳；
        // 沒有預載（provider 回 nil，例如池空了）才需要重排一輪。
        // 單片循環不會走到這裡（那條路無縫接回開頭）。
        desktopVideo.onVideoDisplayed = { [weak self] url in
            guard let self else { return }
            self.displayHistory.record([DisplayHistory.key(for: url)])
            self.desktopVideo.revalidatePreloads()
        }
        desktopVideo.canReplayVideo = { [weak self] url in
            guard let self else { return false }
            return !self.excludedVideoKeys().contains(DisplayHistory.key(for: url))
        }
        desktopVideo.onVideoEnded = { [weak self] uuid, url in
            self?.videoDidEnd(screen: uuid, url: url)
        }
        // **引擎在一支開始播的時候就問下一支是哪一支**，好提前把它排進佇列。
        // 挑片的規則仍然在這裡：播放模式、避開別台正在播的、冷卻名單。
        desktopVideo.nextVideoProvider = { [weak self] uuid, current in
            self?.nextVideo(for: uuid, after: current)
        }
        desktopVideo.shouldReleaseFetchedVideos = { [weak self] in
            self?.settings.releaseFetchedVideos ?? false
        }
        desktopVideo.onDownloadActivityChanged = { [weak self] in
            self?.publishDownloading()
        }
        desktopVideo.onPrefetchChanged = { [weak self] url, ready in
            guard let self else { return }
            if ready { self.readyVideos.insert(url) }
            else { self.readyVideos.remove(url) }
            self.publishDownloading()
        }
        desktopVideo.onCoreStatusChanged = { [weak self] status in
            self?.playbackCoreStatus = status
        }
        // 三個池補到貨就補一輪合成：它們不再擋著 refresh，抓完得有人來收。
        let refill: () -> Void = { [weak self] in self?.refreshSoon("網路／相簿補貨落地") }
        remotePool.onRefilled = refill
        photosPool.onRefilled = refill
        remoteVideoPool.onRefilled = refill
        // 片單解析回來、或按需下載落地 → 池變了，補一輪
        playlists.onChanged = { [weak self] in self?.refreshSoon("片單內容更新") }
        heartbeat = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // 專注模式沒有公開的變更通知，跟著心跳輪詢（檔案只有幾 KB）
                if self.focus.refresh() { self.refreshNow("專注模式改變") }
                self.syncSettingsTick()
                self.dispatch(.tick(now: .now))
                if self.settings.videoPlaybackMode == .shuffle,
                   self.settings.displayRepeatPolicy.isEnabled,
                   self.desktopVideo.endedScreens.contains(where: { uuid in
                       guard let current = self.desktopVideo.playingURLs[uuid] else { return false }
                       return self.nextVideo(for: uuid, after: current) != nil
                   }) {
                    self.applyDesktopVideoNow("顯示限制到期")
                }
            }
        }
        // 心跳只是輪詢，不必準點：給系統餘裕合併喚醒，省電（尤其電池上）。
        heartbeat?.tolerance = 5
        // extension 讀的是它自己 container 裡那個檔，不是 UserDefaults：
        // 啟動時推一次，換版或還原備份之後它才會收斂到現在的設定。
        pushExtensionPrefs()
        Task.detached(priority: .utility) { Self.migrateLegacyDownloads() }
        reloadAlbums()
        refreshNow("啟動")   // performRefresh 自己會先解析資料夾

        // 開關關著＝container 應該是空的。這裡順手把上次跑到一半留下的孤兒清掉，
        // 否則沒人會呼叫 sync，那些目錄會永遠佔著磁碟（實測留過 17GB）。
        // 桌面視窗引擎不需要 container 裡的拷貝；關著開關也不需要。
        // 兩種情況都清掉，否則舊版留下的幾百 MB 會一直佔著磁碟。
        if !settings.videoWallpaperEnabled || !settings.videoEngine.needsDeployment {
            runVideoSync(videos: [])
        } else {
            // 啟動也算一次「螢幕亮起」：否則 container 會一直停在上次那批，
            // 換版或改設定後也不會收斂到新的上限。
            rotateVideosOnNextRefresh = true
        }
    }

    private func observeSystem() {
        let center = NotificationCenter.default

        // 一次插拔會連發多次通知：debounce 後只跑一輪
        center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.screensChangedDebounced() }
        }

        // 影片在**螢幕睡著時**預先換好下一批，亮起時只負責顯示。
        // 拷貝走 SMB 一次可能是好幾百 MB（實測 470MB），放在「使用者剛回到電腦前」
        // 那一刻做就是明顯卡頓；改在沒人用的時候做，看到的結果一樣是「回來就換了一批」。
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.screenDidSleep() }
            }
        }
        for name in ["com.apple.screensaver.didstart", "com.apple.screenIsLocked"] {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.screenDidSleep() }
            }
        }
        // 亮起只重跑靜態；影片除非手上一支都沒有，否則不在這時候拷。
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.screenDidWake() }
            }
        }
        for name in ["com.apple.screensaver.didstop", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.screenDidWake() }
            }
        }

        // Space 切換：setDesktopImageURL 只寫得到**目前的** Space，所以剛切過來的
        // 桌面可能還停在舊狀態——最要緊的是關掉影片桌布之後，背景 Space 的桌布
        // 選擇還指著 extension，殭屍影片會一直播下去（前景那個在關閉當下就被
        // 蒙太奇蓋掉了）。切換的那一刻補設最新那張，兩種情況都會收斂。
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.activeSpaceDidChange() }
        }

        // 磁碟掛上／卸下。NAS 掛回來要是只等下一輪 refresh 的可讀性檢查發現，
        // 最慢是一個換圖間隔（設「每天」就是一天），而重掃本身還要幾分鐘——
        // 早一步知道就早一步開始。
        //
        // 只有 `/Volumes/` 的磁碟區會發這個通知。雲端硬碟登出（File Provider、
        // `~/Library/CloudStorage/*`）不會，那條路仍然靠每輪 refresh 的可讀性檢查。
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] note in
                let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                Task { @MainActor in self?.volumeDidChange(volume) }
            }
        }

        center.addObserver(forName: BookmarkStore.didChangeNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.reloadFolders()
                await self.folderIndex.invalidate(
                    roots: self.indexRoots, offline: self.offlineFolders)
                // 移除資料夾要立刻把該來源的影片清掉，不等 30 分鐘節流
                self.forceVideoSync = true
                self.refreshNow("來源資料夾變動")
            }
        }
    }

    /// 磁碟掛上或卸下。
    ///
    /// **只有動到我們的來源才做事**——插一顆隨身碟、Time Machine 自己掛上備份磁碟區，
    /// 都不該讓幾十萬檔的來源陪著重掃一遍。
    ///
    /// 這裡不必自己叫 `folderIndex.invalidate`：refresh 會重新解析書籤，
    /// 索引看到離線集合變了就自己補掃（見 FolderIndex.applyOfflineChange）。
    /// 卸下時更不能 invalidate——那顆碟本來就掃不動，強制重掃只是讓其他根陪跑。
    private func volumeDidChange(_ volume: URL?) {
        // 拿不到磁碟區路徑就保守處理，照樣跑一輪：漏掉一顆掛回來的 NAS
        // 比多解析一次書籤貴得多。
        if let volume, !affectsSources(volume) { return }
        refreshSoon("磁碟掛載變動")
    }

    /// 這顆磁碟區底下有沒有我們的來源。
    ///
    /// 用 RootMatcher 是為了那條路徑邊界規則：`/Volumes/Arch` 不該吃掉
    /// `/Volumes/Archive`。這裡把它反過來用——「根」是磁碟區，被比對的是來源。
    private func affectsSources(_ volume: URL) -> Bool {
        let matcher = RootMatcher([volume])
        return indexRoots.contains { matcher.root(of: $0) != nil }
    }

    /// 螢幕睡著 → 趁沒人用，把下一批影片拷好。節流仍在（最少 30 分鐘），
    /// 否則螢保停停開開一小時就重拷十輪，走 SMB 會很痛。
    private func screenDidSleep() {
        screensAsleep = true
        syncVideoPause()   // 沒人看的時候不必解碼
        guard settings.videoWallpaperEnabled else { return }
        rotateVideosOnNextRefresh = true
        refreshNow("螢幕睡著")
    }

    /// 螢幕亮起 → 只重跑靜態。
    /// **不在這時候拷影片**：那是使用者剛回到電腦前的那一刻，470MB 的 SMB 拷貝
    /// 會直接卡在他臉上。唯一例外是手上一支都沒有——那時不拷就什麼都播不了。
    ///
    /// **一次喚醒只跑一輪。** 系統醒來會連發好幾個通知（didWake、screensDidWake、
    /// 解鎖），以前其中兩條各自 refresh，等於每次睡醒都把整條合成管線跑兩遍。
    /// 這裡合併成一個短暫的時間窗；排程的 catch-up（`.wake` 事件）也一併在窗內做，
    /// 不再另掛一個觀察者。
    private func screenDidWake() {
        screensAsleep = false
        syncVideoPause()   // 恢復解碼要立刻，不等合併窗
        if settings.videoEngine.needsDeployment,
           settings.videoWallpaperEnabled, videoLibrary.deployedCount == 0 {
            rotateVideosOnNextRefresh = true
        }
        guard wakeDebounce == nil else { return }   // 這波喚醒已經有人排了
        wakeDebounce = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            self.wakeDebounce = nil
            // 只為了 catch-up 重排 nextDue（「每天」不被睡醒打斷）；
            // 該不該立刻重跑靜態不看它的回覆——亮起本來就要補一張。
            self.scheduler.handle(.wake(now: .now))
            self.status.nextDue = self.scheduler.isPaused ? nil : self.scheduler.nextDue
            self.refreshNow("螢幕喚醒")
        }
    }

    private func screensChangedDebounced() {
        screenDebounce?.cancel()
        screenDebounce = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            dispatch(.screensChanged(now: .now))
        }
    }

    /// 剛切到另一個 Space：把最新那張合成結果補設到它上面（見 observeSystem 的註解）。
    ///
    /// **extension 引擎下，掛著影片桌布的螢幕不碰**（跟 refresh 的 skipIDs 同一套
    /// 判斷）：從這裡寫圖等於每切一次 Space 就把使用者選的影片桌布擠掉一次。
    /// 門只有影片桌布總開關——規則暫停影片、或正在換一批影片（container 短暫空著）
    /// 都不該去搶桌布。關掉開關後 container 清空、選擇失效，這裡就會把背景 Space
    /// 殘留的 extension 選擇換回蒙太奇。
    /// 桌面視窗引擎沒有這個衝突——影片是壓在桌面上的視窗，底下的靜態桌布本來就是我們的。
    private func activeSpaceDidChange() {
        var displays = ScreenBridge.currentDisplays()
        if settings.videoEngine.needsDeployment, settings.videoWallpaperEnabled {
            let presence = Self.extensionPresence()
            displays = displays.filter { !presence.covers($0.uuid) }
        }
        guard !displays.isEmpty else { return }
        Task { [pipeline] in
            for display in displays {
                await pipeline.reapplyLatestStill(display: display)
            }
        }
    }

    /// 系統設定裡把桌布選成我們 extension 的螢幕（見 WallpaperStoreProbe）。
    private static func extensionPresence() -> WallpaperStoreProbe.ExtensionPresence {
        WallpaperStoreProbe.extensionPresence(marker: VideoLibrary.extensionBundleID)
    }

    // MARK: - 使用者動作

    func next() { dispatch(.userNext(now: .now)) }

    /// 手動下一片：所有正在播影片的螢幕都立刻換下一支。
    ///
    /// **跟「下一張」是兩件事。** 那個換的是蒙太奇，這個換的是影片；
    /// 兩條管線節奏不同（見 VideoPlaybackPlan.keeping），共用一個按鈕會互相打斷。
    func nextVideo() {
        guard settings.videoWallpaperEnabled else { return }
        guard !settings.videoEngine.needsDeployment else {
            // 系統 extension 那條的當前片由 extension 自己持有，app 這邊指揮不動。
            // 發個 Darwin 通知請它跳下一支（只有選 Shuffle All 時它才有得跳）。
            VideoLibrary.requestExtensionSkip()
            return
        }
        let marked = ScreenBridge.currentDisplays()
            .filter { settings.videoScreens.contains($0.uuid) }
            .map(\.uuid)
        guard !marked.isEmpty else { return }
        pendingVideoAdvance.formUnion(marked)
        applyDesktopVideoNow("使用者按下一片")
    }

    /// 強制換片源：把**池本身**換掉，不是在現有的池裡往前走。
    ///
    /// **跟「下一片影片」是兩件事。** 那個是在當下這份池裡往前一支；
    /// 這個是先讓池重新生成，再整批重抽。兩條引擎「池」的意思不同，做法也不同：
    ///
    /// - **系統 extension**：池就是 container 裡這一輪的那幾支。想看片庫裡其他的片，
    ///   非得重跑一輪輪替把它們拷進去不可。平時只在螢幕睡著時做（最少隔 30 分鐘，
    ///   見 VideoSyncPolicy），因為走 SMB 一批是好幾百 MB——使用者明講「我現在就要換」，
    ///   那道節流就讓開。
    /// - **桌面視窗**：不拷貝，池就是資料夾索引。索引有自己的重掃週期，
    ///   所以剛丟進來源資料夾的新片、剛掛回來的 NAS 不一定在池裡。
    ///   強制重掃一次再整批重抽，那些才會出現。
    ///
    /// 兩邊都**不強制網路來源補貨**：那會打免費 API 的額度，而使用者要的是換片，
    /// 不是刷新那幾支網路影片。網路池照它自己的節奏補（見 RemoteVideoPool）。
    func forceVideoRotation() {
        guard settings.videoWallpaperEnabled else { return }

        guard settings.videoEngine.needsDeployment else {
            // rotateVideosOnNextRefresh 讓 applyDesktopVideo 改走 assign 而不是 keeping——
            // 少了它，重掃完正在播的那支只要還在池裡就會繼續播，等於什麼都沒換。
            rotateVideosOnNextRefresh = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.reloadFolders()
                await self.folderIndex.invalidate(
                    roots: self.indexRoots, offline: self.offlineFolders)
                self.refreshNow("使用者強制換片源")
            }
            return
        }

        forceVideoSync = true
        refreshNow("使用者強制換片源")
    }

    /// 改了播放核心（AVPlayer ↔ mpv）。只動影片視窗，不重跑蒙太奇；
    /// 引擎會盡量讓同一支從同一秒接著播。上次回退的紀錄也清掉：使用者剛
    /// `brew install` 完再選一次，要重新試而不是被舊原因擋住。
    func desktopPlaybackCoreDidChange() {
        desktopVideo.resetCoreFallback()
        if settings.desktopPlaybackCore == .mpv { mpvService.refresh() }
        guard settings.videoWallpaperEnabled, !settings.videoEngine.needsDeployment else { return }
        applyDesktopVideoNow("改播放核心")
    }

    /// 改了播放模式。循環方式是建 player 當下決定的，得讓引擎重建一次才會生效。
    func videoPlaybackModeDidChange() {
        guard settings.videoWallpaperEnabled, !settings.videoEngine.needsDeployment else { return }
        applyDesktopVideoNow("改播放模式")
    }

    /// 改了縮放（填滿／符合／擴充／隨機）。兩條引擎都要收到：
    /// 桌面視窗直接改正在播的那個 layer 的 gravity，系統 extension 走 prefs 檔＋通知。
    func videoScaleModeDidChange() {
        pushExtensionPrefs()
        guard settings.videoWallpaperEnabled, !settings.videoEngine.needsDeployment else { return }
        applyDesktopVideoNow("改影片縮放")
    }

    /// 改了環境光。**直接套到正在播的那幾台**，不重建、不重播：
    /// 使用者拖強度滑桿時畫面要立刻跟著變，影片不能因此跳回開頭。
    func ambientGlowDidChange() {
        desktopVideo.ambientGlow = settings.ambientGlow
    }

    /// 釋放開關。開了就把已經不在播的、自己抓的那些還回去；關了什麼都不做。
    func releaseFetchedVideosDidChange() {
        guard settings.releaseFetchedVideos else { return }
        guard settings.videoWallpaperEnabled, !settings.videoEngine.needsDeployment else { return }
        desktopVideo.releaseFinishedFetches()
    }

    private func publishDownloading() {
        let names = desktopVideo.downloadingNames
        let text = names.isEmpty ? nil : names.joined(separator: "、")
        if status.downloadingNext != text { status.downloadingNext = text }
    }

    /// 把 extension 那條路吃得到的設定寫進它的 container。
    /// extension 是沙盒的、也不連 FoldwallCore，只能靠這個檔＋Darwin 通知。
    /// 改了重複顯示限制。**不重跑整條靜態管線**：每按一下 stepper 就重合成一張圖
    /// 太重，而且換設定不該把現桌布換掉——圖片等下一次排程再套新規則。
    /// 只有被限制卡住、停在最後一格等片的影片螢幕需要立刻重排（放寬或關閉時才有片可接）。
    func displayRepeatPolicyDidChange() {
        pushExtensionPrefs()
        desktopVideo.revalidatePreloads()
        if !desktopVideo.endedScreens.isEmpty { applyDesktopVideoNow("改重複顯示限制") }
    }

    private func excludedVideoKeys() -> Set<String> {
        guard settings.videoPlaybackMode == .shuffle else { return [] }
        return displayHistory.excludedKeys(policy: settings.displayRepeatPolicy)
    }

    private func pushExtensionPrefs() {
        ExtensionPrefs.write(videoScaleMode: settings.videoScaleMode,
                             displayRepeatPolicy: settings.displayRepeatPolicy)
    }

    /// 一支播完了。
    ///
    /// **有預載的時候不要在這裡再排一次片。** 引擎已經接上預載的那支了，
    /// 這裡再算一次計畫並套用，等於剛換完馬上又換一次——使用者看到的是
    /// 一支只播了一瞬間就被跳過。只有引擎停在最後一格（`playingURLs` 沒動）
    /// 才代表沒有下一支可接，那時才需要重排。
    private func videoDidEnd(screen uuid: String, url: URL) {
        guard desktopVideo.playingURLs[uuid] == url else {
            Log.video.info("播畢，已接上預載：\(url.lastPathComponent, privacy: .public)")
            return
        }
        Log.video.info("播畢且沒有預載，排下一支：\(url.lastPathComponent, privacy: .public)")
        pendingVideoAdvance.insert(uuid)
        applyDesktopVideoNow("影片播畢")
    }

    /// 這台螢幕接下來播哪一支。引擎提前問，好把它排進佇列預載。
    ///
    /// 跟 `applyDesktopVideo` 用同一套規則：冷卻名單濾過、避開別台正在播的、
    /// 依播放模式往前一步。**純查詢，不改任何狀態**——它會被問很多次
    /// （每支開始播、每次接上預載），改狀態的話輪替游標會被問爆。
    private func nextVideo(for uuid: String, after current: URL) -> URL? {
        guard settings.videoWallpaperEnabled, !settings.videoEngine.needsDeployment,
              !status.activeEffects.contains(.pauseVideo) else { return nil }
        guard let candidates = lastVideoCandidates else { return nil }

        var seen = Set<URL>()
        let pool = playbackCooldown.filter(
            (candidates + remoteVideoPool.videos(configs: settings.remoteSources)
             + playlists.candidates(for: settings.playlistSources))
                .filter { seen.insert($0).inserted },
            now: .now)
        guard !pool.isEmpty else { return nil }

        // 避開別台正在播的**以及別台已經預載的**——只看正在播的話，兩台會
        // 各自預載到同一支，接上去之後就變成兩台播一樣的。
        let busy = desktopVideo.reservedURLs(excluding: uuid)
        // nonce 用螢幕與目前這支導出，不動 `videoAdvanceNonce`：那顆是給
        // 使用者按「下一片」用的，被預載查詢推著跑的話按鈕就不隨機了。
        let nonce = SeededGenerator.seed(cycleNonce: 0,
                                         displayUUID: uuid + "\u{0}" + current.absoluteString)
        let excluded = excludedVideoKeys()
        let eligible = pool.filter {
            !excluded.contains(DisplayHistory.key(for: $0))
                && (settings.videoPlaybackMode != .shuffle || !settings.displayRepeatPolicy.isEnabled
                    || (($0 != current || desktopVideo.endedScreens.contains(uuid)) && !busy.contains($0)))
        }
        return VideoPlaybackPlan.next(
            after: current, screen: uuid, videos: eligible, busy: busy,
            mode: settings.videoPlaybackMode, nonce: nonce)
    }

    /// 「診斷播放不順」：產生一份可匯出的報告並在 Finder 顯示。
    ///
    /// 這會**把正在播的那幾支影片各讀一遍**（走時間戳），走 NAS 的話要一點時間，
    /// 所以只跑正在播的、而且有上限（見 `VideoDiagnostics.maxDeepAnalysis`）。
    @discardableResult
    func diagnosePlayback() async -> URL? {
        guard !isDiagnosing else { return nil }
        isDiagnosing = true
        defer { isDiagnosing = false }

        // 選了 extension 那條的話桌面視窗沒有東西在播，改分析部署過去的那批的**來源**。
        let subjects: [String: URL] = if settings.videoEngine.needsDeployment {
            Dictionary(uniqueKeysWithValues: videoLibrary.deployedSourceURLs
                .prefix(VideoDiagnostics.maxDeepAnalysis)
                .enumerated()
                .map { ("部署 #\($0.offset + 1)", $0.element) })
        } else {
            desktopVideo.playingURLs
        }

        let report = await VideoDiagnostics.report(
            engine: settings.videoEngine,
            playing: subjects,
            desktopReport: desktopVideo.diagnosticsReport(),
            openedAs: desktopVideo.playbackLocations)
        return VideoDiagnostics.write(report)
    }

    /// 只重排影片，**不重跑蒙太奇**。
    ///
    /// 走 refreshNow 的話，每播完一支就要重抽、重合成、重寫每一台螢幕的桌布——
    /// 一支三十秒的影片會把靜態桌布的間隔設定整個蓋掉。
    /// 手上沒有候選清單（還沒跑過第一輪 refresh）時才退回完整那條。
    private func applyDesktopVideoNow(_ reason: StaticString) {
        guard let candidates = lastVideoCandidates else {
            refreshNow(reason)
            return
        }
        Log.video.info("重排影片（\(reason, privacy: .public)）")
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.applyDesktopVideo(candidates: candidates, effects: self.status.activeEffects)
        }
    }

    func togglePause() {
        dispatch(status.isPaused ? .resume(now: .now) : .pause)
    }

    func setInterval(_ minutes: Int) {
        settings.intervalMinutes = minutes
        dispatch(.intervalChanged(minutes: minutes, now: .now))
    }

    func setEffect(_ effect: PostProcess) {
        settings.effect = effect
        refreshNow("改後製")
    }

    /// nil＝自動（依螢幕長邊）。改了立刻重抽，不然要等到下一輪才看得出差別。
    func setPieceCount(_ count: Int?) {
        settings.montagePieceCount = count
        refreshNow("改抽取張數")
    }

    /// 改了立刻重抽：這是看得見的改動，等下一輪才生效會以為沒作用。
    func setShowCredits(_ show: Bool) {
        settings.showCredits = show
        refreshNow("改標註顯示")
    }

    func addFolders() async {
        do {
            _ = try await bookmarks.addFolders()
        } catch {
            Log.sources.error("加入資料夾失敗：\(error.localizedDescription, privacy: .public)")
        }
    }

    func removeFolder(_ url: URL) {
        do {
            try bookmarks.removeFolder(url)
        } catch {
            Log.sources.error("移除資料夾失敗：\(error.localizedDescription, privacy: .public)")
        }
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// 桌面視窗的螢幕選擇。系統 extension 的指定由系統設定管理。
    func toggleVideo(for display: DisplayTarget) {
        guard !settings.videoEngine.needsDeployment else { return }
        if settings.videoScreens.contains(display.uuid) {
            settings.videoScreens.remove(display.uuid)
            refreshNow("取消此螢用影片")   // 取消後立刻補一張蒙太奇回去
        } else {
            settings.videoScreens.insert(display.uuid)
            refreshNow("指定此螢用影片")
        }
    }

    func isVideoScreen(_ display: DisplayTarget) -> Bool {
        settings.videoScreens.contains(display.uuid)
    }

    var displays: [DisplayTarget] { ScreenBridge.currentDisplays() }

    /// 設定視窗改了來源就立刻重跑一輪。
    ///
    /// 順便把播放失敗的冷卻紀錄清掉：使用者剛動過手，這時候還壓著上次的失敗不放，
    /// 會讓「我明明改好了」看起來沒反應。
    func sourcesDidChange() {
        playbackCooldown = PlaybackCooldown()
        refreshNow("來源清單改變")
    }

    // MARK: - 排程

    private func dispatch(_ event: Scheduler.Event) {
        let action = scheduler.handle(event)
        // 只在真的變了才寫回：@Observable 不比對新舊值，無條件指派會讓
        // 每 15 秒的空心跳都通知一次 UI 重繪（選單、設定視窗全跟著跑一遍 body）。
        if status.isPaused != scheduler.isPaused { status.isPaused = scheduler.isPaused }
        let due = scheduler.isPaused ? nil : scheduler.nextDue
        if status.nextDue != due { status.nextDue = due }
        if action == .refresh { refreshNow("排程到期") }
    }

    /// **要 await。** 書籤解析會對每個根做可讀性檢查（SMB＝一次網路往返），
    /// 所以實際工作在背景執行緒上做，主執行緒在這段期間是放開的。
    ///
    /// 但呼叫端不能改成「射後不理」：`folders` 還是空的就往下走，
    /// FolderIndex 會收到 `roots: []`，把整份索引當成「完整的空」清掉——
    /// 連帶把 extension container 裡的影片一起刪了。
    private func reloadFolders() async {
        folders = await bookmarks.resolvedFoldersInBackground()
        offlineFolders = bookmarks.offlineFolders
        hasLoadedFolders = true
        status.sourceCount = folders.count
        status.offlineCount = bookmarks.offlineCount
        await updateChangeMonitor()
    }

    /// 只盯本機卷上的根。根沒變就沿用現有的 stream，不要每輪 refresh 重建一次。
    private func updateChangeMonitor() async {
        let candidates = folders
        // volumeIsLocal 要問檔案系統，不放在主執行緒上（NAS 卡住時會一起卡）
        let local = await Task.detached(priority: .utility) {
            candidates
                .filter { (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true }
                .map(DirectoryTree.key(for:))
                .sorted()
        }.value
        guard local != watchedRoots else { return }
        watchedRoots = local
        guard !local.isEmpty else {
            changeMonitor = nil
            return
        }
        let index: FolderIndex = folderIndex
        changeMonitor = DirectoryChangeMonitor(roots: local) { paths in
            Task { await index.directoriesChanged(paths) }
        }
        Log.app.info("FSEvents 監看 \(local.count) 個本機來源")
    }

    /// 給索引看的根：**含離線的那些**。池只吃 `folders`，索引要吃全部——
    /// 離線的根從清單裡消失，索引會當成使用者移除了它（見 offlineFolders）。
    private var indexRoots: [URL] { folders + offlineFolders }

    /// 背景事件專用的合併版本。
    ///
    /// 補貨落地與索引掃完常常在幾十秒內接連發生——三個池（網路圖／網路影片／相簿）
    /// 各補各的，每個補完都叫一輪合成，等於把「從 SMB 拷 10 張原圖 ＋ 寫一張桌布」
    /// 的成本乘上來源數量。實測啟動後 85 秒內合成 4 次就是這樣來的。
    ///
    /// 使用者動作**不走這裡**：按「下一張」要立刻有反應。
    private func refreshSoon(_ reason: StaticString) {
        guard refreshDebounce == nil else { return }   // 這批已經有人排隊了
        refreshDebounce = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.refreshCoalesceWindow))
            guard let self else { return }
            self.refreshDebounce = nil
            self.refreshNow(reason)
        }
    }

    /// 背景事件合併的時間窗。取 20 秒是因為三個池補貨的間隔實測在這個量級。
    private static let refreshCoalesceWindow: TimeInterval = 20

    /// - Parameter reason: 是誰要求的。這條管線有二十幾個觸發點，出問題時
    ///   「為什麼又跑了一輪」是第一個要回答的問題，光看合成 log 看不出來。
    private func refreshNow(_ reason: StaticString = "未標示") {
        // 上一輪還在跑就別疊上去，但要記著補一次——背景索引剛好在這時落地的話，
        // 直接丟掉這次請求會讓新掃到的圖等到下一個間隔（間隔設「每天」就是等一天）。
        guard refreshTask == nil else {
            refreshPending = true
            Log.pipeline.info("refresh 排隊（\(reason, privacy: .public)）——上一輪還在跑")
            return
        }
        Log.pipeline.info("refresh 開始（\(reason, privacy: .public)）")
        refreshTask = Task { @MainActor in
            defer {
                refreshTask = nil
                if refreshPending {
                    refreshPending = false
                    refreshNow("補跑排隊的那次")
                }
            }
            await performRefresh()
        }
    }

    private func performRefresh() async {
        await reloadFolders()

        // 來源「已設定」與快取是否有圖分開：暫停規則前就更新，選單才不會把空快取誤報成未設定。
        status.photosConfigured = !settings.photoAlbums.isEmpty
        status.remoteImagesConfigured = settings.remoteSources.contains {
            $0.isEnabled && $0.kind.media == .image
        }

        focus.refresh()
        let context = RuleContext(onBattery: Self.isOnBattery, activeFocusModeID: focus.activeModeID)
        let effects = SourceRuleEngine.effects(rules: settings.sourceRules, context: context)
        status.activeEffects = effects
        status.activeRuleReason = Self.reason(for: context, effects: effects, focusName: focus.activeModeName)

        guard !effects.contains(.pauseRotation) else {
            Log.pipeline.info("狀態規則要求暫停輪換，保留現桌布")
            return
        }

        // **不等掃描**：拿當下快取到的清單就走，背景掃完會自己回呼補一輪。
        let index = await folderIndex.current(roots: indexRoots, offline: offlineFolders)
        status.isIndexing = index.isScanning
        // 逐資料夾的用途勾選：只餵給有標記「蒙太奇」的
        let montageRoots = effects.contains(.disableFolders) ? [] : SourceUsageMap.allowedRoots(
            folders, usage: settings.folderUsage, needing: .montage)

        // 照片相簿與網路來源各自有節流，不會每輪都去打 API
        let fromPhotos = effects.contains(.disablePhotos)
            ? [] : photosPool.images(albums: settings.photoAlbums)
        let fromRemote = effects.contains(.disableRemote)
            ? [] : remotePool.images(configs: settings.remoteSources)

        // **依來源分組**送進管線，不攤平。攤平的話張數多的來源會吃掉整張圖：
        // 實測資料夾 693,210 張對網路 538 張，隨機抽 10 張抽到網路的機率是 0.16%。
        //
        // 一定走背景執行緒，而且**分組與過濾合成一趟**：groupByRoot 會丟掉不屬於
        // 任何指定根目錄的檔案，所以不需要先 SourceUsageMap.filter 再 group。
        // 之前是主執行緒上先走一趟 68 萬筆（實測 4.4 秒）再走第二趟——
        // 兩個資料夾用途不同時 filter 的捷徑會失效，App 就每輪卡 4.4 秒。
        let images = index.images
        var groups: [SourcePool.Group] = await Task.detached(priority: .userInitiated) {
            SourcePool.groupByRoot(images, roots: montageRoots)
        }.value
        // 相簿與網路各自的快取是同一個目錄，分不出是哪個相簿／哪個站，各算一組。
        if !fromPhotos.isEmpty { groups.append(.init(id: "照片相簿", urls: fromPhotos)) }
        if !fromRemote.isEmpty { groups.append(.init(id: "網路", urls: fromRemote)) }
        let pool = SourcePool(groups: groups)

        status.photosCount = fromPhotos.count
        status.remoteCount = fromRemote.count
        status.sourceError = remotePool.lastError
        status.poolCount = pool.count
        status.sourceGroupCount = pool.groups.count

        // 影片清單小得多（實測 4,658 對 68 萬），但同一條路徑上保持一致：
        // 也不在主執行緒上走。
        // 影片才在這裡組 URL：後面要拷貝、要餵 AVPlayer，本來就得是 URL，
        // 而數量小得多（實測 5,114 對 70 萬）。圖那條路整路都走路徑字串。
        let allVideos = index.videos
        let videoRoots = folders
        let usage = settings.folderUsage
        let videos = await Task.detached(priority: .userInitiated) {
            let urls = allVideos.map { URL(filePath: $0, directoryHint: .notDirectory) }
            let filtered = SourceUsageMap.filter(urls, roots: videoRoots, usage: usage, needing: .video)
            // 只對雲端路徑 stat。其餘讀得到，不必每支都問 File Provider。
            var ready = Set<URL>()
            for url in filtered {
                if VideoBufferPolicy.isCloudStoragePath(url.path) {
                    let fresh = URL(fileURLWithPath: url.path)
                    if VideoBufferPolicy.location(for: fresh) != .cloudDataless {
                        ready.insert(url)
                    }
                } else {
                    ready.insert(url)
                }
            }
            return (filtered, ready)
        }.value
        status.videoCount = videos.0.count
        lastVideoCandidates = videos.0
        readyVideos = videos.1

        // 片單**在分岔之前**做：兩條引擎都要吃。
        //
        // 這兩行本來寫在 applyDesktopVideo 裡，於是選了「系統桌布 extension」的人
        // 片單永遠不解析、也永遠不會被抓下來——設定裡看得到「N 支」（那是打開設定列
        // 時 onAppear 順手解析的），但一支都進不了 container。
        //
        // 下好的檔案落在 remoteVideoCache，跟網址下載的影片同一個目錄，
        // 兩條路的池都是從那裡撈（見 RemoteVideoPool.cachedFiles），所以只要
        // 「解析」與「按需下載」有跑，播放端不必各接一次。
        if !effects.contains(.pauseVideo) {
            playlists.refreshIfNeeded(settings.playlistSources,
                                      cookies: settings.videoCookieSource)
            requestPlaylistDownloadIfNeeded(wanted: videoScreenCount())
        }

        if settings.videoEngine.needsDeployment {
            // extension 那條是實體拷貝：來源檔在拷完之前不能被快取淘汰砍掉，
            // 否則這一輪的部署會少幾支，而且是靜悄悄地少。
            remoteVideoPool.protectedFiles.update(Set(videoLibrary.deployedSourceURLs))
            if !effects.contains(.pauseVideo) {
                syncVideosInBackground(videos: videos.0, isComplete: index.isComplete)
            }
        } else {
            // 桌面視窗：**不拷貝**，AVPlayer 直接吃來源 URL
            await applyDesktopVideo(candidates: videos.0, effects: effects)
        }

        let displays = ScreenBridge.currentDisplays()
        // 只有在**影片真的備妥**時才跳過那些螢幕。
        //
        // 少了 deployedCount 這個條件會出現「無人管的螢幕」：關掉影片總開關後
        // container 被清空，但 videoScreens 標記還在，靜態管線照樣跳過那台螢幕——
        // 沒有影片可播、也沒有蒙太奇蓋上去。再開啟時兩者就疊在一起。
        // 判斷條件跟畫面上實際有什麼綁在一起，就沒有中間狀態。
        let deployed = videoLibrary.deployedCount
        status.deployedVideoCount = deployed
        let videoReady = settings.videoWallpaperEnabled
            && !effects.contains(.pauseVideo)
            && (settings.videoEngine.needsDeployment
                ? deployed > 0
                : desktopVideo.activeCount > 0)
        let skipIDs: Set<CGDirectDisplayID>
        if settings.videoEngine.needsDeployment {
            // extension 引擎：哪台螢幕播影片是使用者在**系統設定**裡選的，
            // videoScreens 是空的——改問系統桌布 Store。桌布選擇指著我們
            // extension 的螢幕不准寫蒙太奇：setDesktopImageURL 會改寫前景
            // Space 的桌布選擇，等於每輪 refresh 把使用者選的影片桌布擠掉一次。
            //
            // **這條不看 videoReady。** 換一批影片時帳本會先清空再重填，
            // deployedCount 有好幾分鐘是 0（同一輪 refresh 才剛把 sync 丟出去），
            // 用 videoReady 當門就會在那個空窗裡把選擇擠掉——這正是 0.6.6
            // 那次「系統桌布 extension 不見了」的成因。判斷交給 extensionSkipIDs。
            skipIDs = WallpaperStoreProbe.extensionSkipIDs(
                displays: displays,
                videoWallpaperEnabled: settings.videoWallpaperEnabled,
                presence: Self.extensionPresence(),
            )
        } else if !videoReady {
            skipIDs = []
        } else {
            skipIDs = Set(displays.filter { settings.videoScreens.contains($0.uuid) }.map(\.id))
        }
        status.videoReady = videoReady
        let tier = currentTier()

        guard tier != .paused else {
            Log.pipeline.info("電源分級 paused，跳過這輪")
            return
        }

        cycleNonce &+= 1
        // 只在零資料夾且相簿／網路池實際有圖時降級；有資料夾時維持嚴格展示歷史。
        let allowHistoryFallback = indexRoots.isEmpty
            && (!fromPhotos.isEmpty || !fromRemote.isEmpty)
        do {
            let outcome = try await pipeline.refresh(
                displays: displays, skipIDs: skipIDs, pool: pool,
                effect: settings.effect, tier: tier, cycleNonce: cycleNonce,
                pieceCountOverride: settings.montagePieceCount,
                showCredits: settings.showCredits, repeatPolicy: settings.displayRepeatPolicy,
                allowHistoryFallback: allowHistoryFallback
            )
            status.poolWasEmpty = outcome.poolWasEmpty
            // os.Logger 的字串是 OSLogMessage 字面量，不能用 + 串
            Log.pipeline.info("已更新 \(outcome.written.count) 螢，跳過 \(outcome.skipped.count) 螢，池 \(pool.count) 張／\(pool.groups.count) 個來源，空池=\(outcome.poolWasEmpty)，歷史降級=\(allowHistoryFallback)")
            syncAggregateFolder()
            pruneWallpaperImageCache(written: outcome.written, displays: displays)
        } catch {
            // 失敗保留現桌布，不黑屏
            Log.pipeline.error("合成失敗：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 影片同步**絕不能**放在合成路徑上：一支影片走 SMB 要拷好幾分鐘，
    /// await 它就等於把靜態桌布也一起卡死（0.2.4 踩過這個）。
    ///
    /// 另外兩道閘：
    /// - 總開關關著就一支都不碰。使用者只要靜態蒙太奇時，沒有理由拷任何東西。
    /// - 清單不完整時不同步，否則會把還在來源裡的影片當成「已移除」清掉。
    private func syncVideosInBackground(videos: [URL], isComplete: Bool) {
        guard settings.videoWallpaperEnabled else { return }
        guard isComplete else { return }
        // 上一輪還在拷就別疊上去。**不取消它**——走 SMB 拷一支要好幾分鐘，
        // 每 5 分鐘一輪 refresh 若都打斷重來，就永遠拷不完。
        guard videoSyncTask == nil else { return }

        // 影片**不跟著桌布輪換**：只有螢幕重新亮起（或使用者動作）才換一批。
        let force = forceVideoSync
        guard force || rotateVideosOnNextRefresh else { return }
        // 節流仍在：螢保一小時停十次也不該拷十輪。
        guard VideoSyncPolicy.shouldSync(lastSync: lastVideoSync, now: .now, force: force) else {
            rotateVideosOnNextRefresh = false
            return
        }
        forceVideoSync = false
        rotateVideosOnNextRefresh = false
        lastVideoSync = .now

        // 網址下載的影片現在就存在 remoteVideoPool 的快取目錄裡，
        // 由 runVideoRotation 那邊的 remote 一起帶進來，不必也不能在這裡再列一次。
        runVideoRotation(folderVideos: videos)
    }

    /// 跟 performRefresh 分開的一條 Task：網路影片一支幾十 MB，
    /// 放進合成路徑就等於又把靜態管線擋住了。
    ///
    /// **但這條 Task 本身是 main actor**（`videoSyncID`、`settings`、`status` 都在上面）。
    /// 「另開一個 Task」不等於「到背景」——真正會阻塞的兩段（排片的 stat、拷貝）
    /// 各自用 `Task.detached` 丟出去，見 VideoLibrary.copyOffMainActor。
    private func runVideoRotation(folderVideos: [URL]) {
        videoSyncID += 1
        let generation = videoSyncID
        status.isDeployingVideos = true
        videoSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }

            let allRemote = self.remoteVideoPool.videos(configs: self.settings.remoteSources)
            self.status.remoteVideoCount = allRemote.count
            if let error = self.remoteVideoPool.lastError { self.status.sourceError = error }
            guard self.videoSyncID == generation else { return }

            // 驗過解不動的先剔掉。留著的話它們每輪照樣佔一個名額，
            // 拷不進去，卻擠掉了本來排得進來的影片——container 就一直長不滿，
            // 系統設定那邊的清單也一直是殘的。（AVFoundation 不吃 hev1 封裝的
            // HEVC，而那種檔在 loadTracks 這一層看起來完全正常，見 isDecodable。）
            let rejected = self.videoLibrary.rejectedSourcePaths
            let playable: ([URL]) -> [URL] = { urls in
                rejected.isEmpty
                    ? urls
                    : urls.filter { !rejected.contains($0.standardizedFileURL.path) }
            }
            let folderVideos = playable(folderVideos)
            let remote = playable(allRemote)

            // 兩邊分開輪：資料夾可能有幾千支、網路只有幾支，混在一起排序的話
            // 網路那幾支要繞完全庫才輪得到＝永遠不會播。
            let remoteBytes = VideoBudget.remoteBytes(
                remoteCount: remote.count, folderCount: folderVideos.count
            )
            // 排片本身是純函式，但 `size:` 要一支一支 stat：來源是 NAS 的話
            // 每一支都是一趟網路往返，幾千支就是主執行緒上幾千次等待。
            // 跟拷貝同一個理由——這條 Task 標了 @MainActor，不丟出去就是卡在 UI 上。
            let remoteCursor = self.settings.videoRemoteCursor
            let folderCursor = self.settings.videoRotationCursor
            let (remoteRotation, folderRotation) = await Task.detached(priority: .utility) {
                let remoteRotation = VideoBudget.rotate(
                    remote, cursor: remoteCursor,
                    totalBytes: remoteBytes, size: Self.fileSize
                )
                let folderRotation = VideoBudget.rotate(
                    folderVideos, cursor: folderCursor,
                    totalBytes: VideoBudget.rotationBytes - remoteRotation.usedBytes,
                    size: Self.fileSize
                )
                return (remoteRotation, folderRotation)
            }.value
            // 排片中間讓出過，這輪可能已經被新的取代——別把游標寫回去。
            guard self.videoSyncID == generation else { return }

            self.settings.videoRemoteCursor = remoteRotation.nextCursor
            self.settings.videoRotationCursor = folderRotation.nextCursor

            let selected = remoteRotation.selected + folderRotation.selected
            let total = folderVideos.count + remote.count
            self.status.videosOverBudget = max(0, total - selected.count)
            Log.video.info("這輪帶 \(selected.count, privacy: .public) 支（資料夾 \(folderRotation.selected.count, privacy: .public)／\(folderVideos.count, privacy: .public)、網路 \(remoteRotation.selected.count, privacy: .public)／\(remote.count, privacy: .public)），游標 \(folderRotation.nextCursor, privacy: .public)・\(remoteRotation.nextCursor, privacy: .public)")

            await self.videoLibrary.sync(videos: selected)
            guard self.videoSyncID == generation else { return }
            self.videoSyncTask = nil
            self.status.isDeployingVideos = false
            // container 內容變了 → 重評哪些螢幕該由蒙太奇接管
            self.refreshNow("影片同步完成")
        }
    }

    nonisolated private static func fileSize(_ url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize
        else { return nil }
        return Int64(size)
    }

    /// 總開關關掉時把 container 清空，別讓幾十 GB 留在磁碟上。
    func videoWallpaperEnabledDidChange() {
        guard !settings.videoWallpaperEnabled else {
            forceVideoSync = true   // 剛打開就別讓使用者等 30 分鐘
            refreshNow("影片開關打開")
            return
        }
        lastVideoSync = nil
        let inFlight = videoSyncTask
        inFlight?.cancel()
        runVideoSync(videos: [], after: inFlight)
    }

    private func runVideoSync(videos: [URL], after previous: Task<Void, Never>? = nil) {
        videoSyncID += 1
        let generation = videoSyncID
        status.isDeployingVideos = true
        videoSyncTask = Task { @MainActor [weak self] in
            await previous?.value   // 等前一輪收手，別兩邊同時動 container
            guard let self else { return }
            await self.videoLibrary.sync(videos: videos)
            guard self.videoSyncID == generation else { return }   // 已被新的取代
            if videos.isEmpty { self.status.videosOverBudget = 0 }
            self.videoSyncTask = nil
            self.status.isDeployingVideos = false
            // 清空 container 之後，那些螢幕要立刻由蒙太奇接管，不能留白
            self.refreshNow("影片同步完成")
        }
    }

    /// 桌面視窗引擎：算出哪台螢幕播哪一支，然後讓畫面符合它。
    private func applyDesktopVideo(candidates folderVideos: [URL], effects: RuleEffect) async {
        guard settings.videoWallpaperEnabled, !effects.contains(.pauseVideo) else {
            desktopVideo.stopAll()
            return
        }

        let displays = ScreenBridge.currentDisplays()
        let marked = displays.filter { settings.videoScreens.contains($0.uuid) }
        guard !marked.isEmpty else {
            desktopVideo.stopAll()
            return
        }

        // 網路影片一併納入：AVPlayer 播得動本機檔，也播得動已下載的快取
        let remote = remoteVideoPool.videos(configs: settings.remoteSources)
        // 片單：解析清單不下載，**抽到哪支才抓哪支**。這裡只放已經在磁碟上的；
        // 抽不到就代表還沒抓過，下面會挑一支去抓，抓好下一輪自然會被選中。
        // 解析與按需下載已經在 refresh 裡做過了（兩條引擎共用），這裡只讀結果。
        // remote 已經涵蓋網址下載的那些（同一個快取目錄），不要再加一次。
        // playlists 的檔案也在那個目錄裡，所以用 Set 去重。
        var seen = Set<URL>()
        let candidates = (folderVideos + remote
                          + playlists.candidates(for: settings.playlistSources))
            .filter { seen.insert($0).inserted }
        // 播不動的先擱著。全部都在冷卻中時 filter 會原樣放行——
        // 一支會壞的影片好過空池換來的黑畫面。
        let pool = playbackCooldown.filter(candidates, now: .now)
        guard !pool.isEmpty else {
            desktopVideo.stopAll()
            return
        }

        // 影片**不跟著蒙太奇換**。只有螢幕重新亮起（或使用者動作）才換一批；
        // 其餘時候正在播的那支只要還在池裡就繼續播。
        // 少了這道，池一有風吹草動（下載落地、快取淘汰、重掃）影片就被換掉重播。
        let screens = marked.map(\.uuid)
        var plan: [String: URL]
        let limited = settings.videoPlaybackMode == .shuffle && settings.displayRepeatPolicy.isEnabled
        let excluded = excludedVideoKeys()
        let eligible = pool.filter { !excluded.contains(DisplayHistory.key(for: $0)) }
        if limited {
            let current = desktopVideo.currentOrPendingURLs
            plan = current.filter { screens.contains($0.key) && pool.contains($0.value) }
            for uuid in screens.sorted() where rotateVideosOnNextRefresh || plan[uuid] == nil {
                let busy = Set(plan.filter { $0.key != uuid }.map(\.value))
                let available = eligible.filter { !busy.contains($0) && $0 != current[uuid] }
                if let next = VideoPlaybackPlan.next(after: current[uuid], screen: uuid,
                    videos: available, mode: .shuffle, nonce: videoAdvanceNonce) {
                    plan[uuid] = next
                    videoAdvanceNonce &+= 1
                }
            }
            rotateVideosOnNextRefresh = false
        } else if rotateVideosOnNextRefresh {
            rotateVideosOnNextRefresh = false
            settings.videoRotationCursor &+= 1
            plan = VideoPlaybackPlan.assign(
                screens: screens, videos: pool, cycle: settings.videoRotationCursor,
                ready: readyVideos)
        } else {
            plan = VideoPlaybackPlan.keeping(
                current: desktopVideo.playingURLs, screens: screens,
                videos: pool, cycle: settings.videoRotationCursor, ready: readyVideos)
        }

        // 播完了、或使用者按了「下一片」的那幾台，在這裡才往前一步。
        // 放在 keeping 之後：先讓沒事的螢幕定下來，換片的那台才知道要避開哪幾支。
        let advancing = pendingVideoAdvance.union(desktopVideo.endedScreens).intersection(screens)
        var fetches: [(uuid: String, url: URL, switchWhenReady: Bool)] = []
        if !advancing.isEmpty {
            // 整個清空而不只扣掉這批：沒被勾影片的螢幕（拔掉的、取消勾選的）
            // 留在裡面也永遠等不到，只會一直佔著。
            pendingVideoAdvance = []
            for uuid in advancing.sorted() {
                videoAdvanceNonce &+= 1
                let busy = Set(plan.filter { $0.key != uuid }.map(\.value))
                let decision = VideoPlaybackPlan.advance(
                    after: desktopVideo.playingURLs[uuid], screen: uuid,
                    videos: limited ? eligible.filter { !busy.contains($0) } : pool,
                    busy: busy, mode: settings.videoPlaybackMode, nonce: videoAdvanceNonce,
                    ready: readyVideos,
                    isReady: Self.isReadyNow)
                if let fetch = decision.fetch {
                    // 沒有墊檔就抓完直接切；有墊檔就排成再下一支，畫面先切到墊檔。
                    fetches.append((uuid, fetch, decision.play == nil))
                }
                if let play = decision.play {
                    plan[uuid] = play
                }
            }
        }

        desktopVideo.apply(plan: plan, layer: settings.desktopVideoLayer, screens: displays,
                           mode: settings.videoPlaybackMode, scale: settings.videoScaleMode,
                           core: settings.desktopPlaybackCore)
        for fetch in fetches {
            desktopVideo.queueNext(fetch.uuid, url: fetch.url, switchWhenReady: fetch.switchWhenReady)
        }
        publishDownloading()
        syncVideoPause()
        // 快取淘汰不可以砍正在用的檔。純 LRU 會刪掉正在播的那支，
        // 下一輪排片找不到它就換片，而磁碟空間在檔案句柄關掉前根本沒釋放。
        remoteVideoPool.protectedFiles.update(desktopVideo.reservedURLs())
    }

    /// 目標那支現查一次。快取只拿來篩墊檔；這裡錯了就會把沒抓完的交給播放器。
    private static func isReadyNow(_ url: URL) -> Bool {
        guard VideoBufferPolicy.isCloudStoragePath(url.path) else { return true }
        return VideoBufferPolicy.location(for: URL(fileURLWithPath: url.path)) != .cloudDataless
    }

    /// 有幾台螢幕被標記成播影片。片單的按需下載拿它當「要幾支」。
    private func videoScreenCount() -> Int {
        let marked = ScreenBridge.currentDisplays()
            .filter { settings.videoScreens.contains($0.uuid) }
        return marked.count
    }

    /// 片單有東西可播了嗎；不夠就抓一支。
    ///
    /// **一次只抓一支**（PlaylistService 自己也有同時下載上限）：桌布不急，
    /// 而片單可能有幾百支、幾十 GB。抓好的那支下一輪就會被選中，
    /// 不夠再抓下一支——磁碟用量跟「真的播過幾支」成正比。
    ///
    /// 「夠了沒」兩條引擎的算法不同，因為消費的單位不同：
    ///
    /// - **桌面視窗**：每台被標記的螢幕各播一支，螢幕數就是需求量。
    /// - **系統 extension**：螢幕的選擇在系統設定裡做，`videoScreens` 是空的。
    ///   拿它當需求量的話 `max(1, 0)` 永遠是 1——抓到第一支之後就再也不抓了，
    ///   片單在這條路上等於只有一支。這裡真正的消費者是輪替批次，所以改看
    ///   「網路那份額度填滿了沒」，跟資料夾影片同一套尺度。
    private func requestPlaylistDownloadIfNeeded(wanted: Int) {
        let sources = settings.playlistSources.filter(\.isEnabled)
        guard !sources.isEmpty else { return }

        let candidates = playlists.candidates(for: sources)
        if settings.videoEngine.needsDeployment {
            let share = VideoBudget.rotationBytes / VideoBudget.remoteShareDivisor
            let onDisk = candidates.reduce(Int64(0)) { $0 + (Self.fileSize($1) ?? 0) }
            guard onDisk < share else { return }
        } else {
            guard candidates.count < max(1, wanted) else { return }
        }

        guard let next = playlists.pending(for: sources).first else { return }
        playlists.requestDownload(next, quality: settings.videoDownloadQuality,
                                  cookies: settings.videoCookieSource)
    }

    /// 把 0.5.1 以前存在 `~/Movies/Foldwall` 的下載影片搬進影片快取。
    ///
    /// 只搬不刪：同名就加序號。搬完把空目錄收掉，免得使用者在 Finder 裡
    /// 看到一個永遠不會再更新的資料夾。
    nonisolated private static func migrateLegacyDownloads() {
        let fm = FileManager.default
        let old = AppPaths.standard().legacyDownloadedVideos
        let new = AppPaths.standard().remoteVideoCache
        guard let entries = try? fm.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)
        else { return }

        let videos = entries.filter {
            MediaIndexer.videoExtensions.contains($0.pathExtension.lowercased())
        }
        guard !videos.isEmpty else {
            try? fm.removeItem(at: old)   // 空的就收掉
            return
        }
        try? fm.createDirectory(at: new, withIntermediateDirectories: true)

        var moved = 0
        for video in videos {
            var destination = new.appending(path: video.lastPathComponent)
            var suffix = 1
            while fm.fileExists(atPath: destination.path(percentEncoded: false)) {
                let stem = video.deletingPathExtension().lastPathComponent
                destination = new.appending(path: "\(stem)-\(suffix).\(video.pathExtension)")
                suffix += 1
            }
            if (try? fm.moveItem(at: video, to: destination)) != nil { moved += 1 }
        }
        if moved > 0 {
            Log.video.notice("已把 \(moved, privacy: .public) 支下載影片搬進影片快取")
        }
        // 只有真的全搬完才收掉目錄——removeItem 對非空目錄會失敗，剛好當保險
        try? fm.removeItem(at: old)
    }

    /// 切換引擎：把另一條路留下的東西收乾淨，不要兩套同時在畫面上。
    func videoEngineDidChange() {
        desktopVideo.stopAll()
        if settings.videoEngine.needsDeployment {
            forceVideoSync = true
            rotateVideosOnNextRefresh = true
        } else {
            // 換到桌面視窗就不需要 container 裡那幾份拷貝了
            runVideoSync(videos: [])
        }
        refreshNow("改影片引擎")
    }

    /// 把三個快取的圖彙整成一個實體資料夾，讓系統的螢幕保護程式指得到。
    /// 全程在背景：要走三個目錄、建連結、清斷鏈，不能擋著主執行緒。
    /// 把系統圖片桌布 extension 替**這一輪寫過的螢幕**產的舊 BMP 清到只剩兩代。
    ///
    /// 只傳真的寫了的那幾塊：跳過的螢幕（在播影片、或使用者自己選了圖）那塊快取
    /// 不是我們的，一張都不能碰。背景執行緒做——列目錄加刪檔幾十毫秒，
    /// 不必卡著主執行緒，也不影響這輪已經掛上去的桌布。
    private func pruneWallpaperImageCache(written: [CGDirectDisplayID], displays: [DisplayTarget]) {
        let ids = Set(written)
        let targets = displays.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        let cache = wallpaperImageCache
        Task.detached(priority: .utility) {
            let access = SystemWallpaperAccess.check()
            await self.noteSystemCleanupAccess(access)
            guard access != .denied else { return }
            let outcome = cache.prune(displays: targets)
            guard outcome.deletedCount > 0 else { return }
            let mb = Double(outcome.deletedBytes) / 1_048_576
            Log.pipeline.info("系統桌布快取：清掉 \(outcome.deletedCount, privacy: .public) 張 BMP／\(mb, format: .fixed(precision: 1), privacy: .public) MB")
        }
    }

    /// 設定頁打開或 app 回到前景時重查，開完權限切回來 UI 就會更新。
    /// 清理本身留給下一輪：要知道這輪寫了哪幾塊螢幕才清得了。
    func recheckSystemCleanupAccess() {
        Task.detached(priority: .utility) {
            let access = SystemWallpaperAccess.check()
            await self.noteSystemCleanupAccess(access)
        }
    }

    private func noteSystemCleanupAccess(_ access: SystemWallpaperAccess) {
        guard status.systemCleanupAccess != access else { return }
        status.systemCleanupAccess = access
        if access == .denied {
            Log.pipeline.notice("系統桌布快取：沒有「完全取用磁碟」，跳過清理")
        }
    }

    private func syncAggregateFolder() {
        guard aggregateTask == nil else { return }
        let paths = AppPaths.standard()
        let aggregate = self.aggregate
        aggregateTask = Task { @MainActor [weak self] in
            defer { self?.aggregateTask = nil }
            let outcome = await Task.detached(priority: .utility) {
                try? aggregate.sync(sources: paths.aggregateSources, into: paths.aggregateFolder)
            }.value
            guard let outcome, outcome.linked > 0 || outcome.pruned > 0 else { return }
            Log.sources.info("彙整資料夾：新增 \(outcome.linked, privacy: .public) 個連結，清掉 \(outcome.pruned, privacy: .public) 個")
        }
    }

    /// 選單要說得出「為什麼現在停著」。
    private static func reason(
        for context: RuleContext, effects: RuleEffect, focusName: String?
    ) -> String? {
        guard !effects.isEmpty else { return nil }
        var causes: [String] = []
        if context.onBattery { causes.append(String(localized: "電池")) }
        if let focusName { causes.append(String(localized: "專注：\(focusName)")) }
        return causes.isEmpty ? nil : causes.joined(separator: String(localized: "・"))
    }

    /// 清除某個快取目錄。
    ///
    /// 兩個目錄不能直接砍：
    /// - **合成輸出**砍掉等於把目前掛在桌面上的檔案刪了，畫面會停在舊圖或變空，
    ///   所以刪完立刻重合成一張。
    /// - **影片 container** 要連帳本一起清，否則下次同步會把它們當成孤兒——
    ///   雖然啟動時的 sweepOrphans 會收拾，但沒必要製造那個中間狀態。
    /// **清完不會立刻重新下載。** 使用者按「清除」的意思是「現在把它清空」，
    /// 若馬上補貨，數字幾秒後就跳回去，看起來像沒清掉——而且會突然打一輪 API
    /// 與 SMB 拷貝。等下一個排程輪次自然補回來就好，桌面上現有的桌布不受影響。
    func clearCache(_ location: CacheLocation) throws {
        guard location.id == "videos" else {
            try location.clearContents()
            // 連結指向的原檔沒了 → 立刻收掉，否則硬連結會讓那些 inode 一直活著，
            // 磁碟空間根本沒釋放。
            syncAggregateFolder()
            return
        }
        // container 要連帳本一起清，否則下次同步會把它們當成孤兒。
        // 下載快取則等 sync 收手後再清，免得兩邊同時動同一批檔案。
        let previous = videoSyncTask
        previous?.cancel()
        videoSyncID += 1
        let generation = videoSyncID
        videoSyncTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.videoSyncID == generation else { return }
            await self.videoLibrary.sync(videos: [])
            try? location.clearContents()
            self.status.videosOverBudget = 0
            self.videoSyncTask = nil
            self.refreshNow("影片快取清空")   // 影片沒了 → 那些螢幕改由蒙太奇接管
        }
    }

    /// 改了資料夾用途就立刻重跑：勾掉影片時要讓那些影片從 container 消失。
    func folderUsageDidChange() {
        forceVideoSync = true
        rotateVideosOnNextRefresh = true
        refreshNow("改資料夾用途")
    }

    /// 相簿清單要授權後才拿得到；設定視窗按了「請求授權」之後會回頭叫這個。
    ///
    /// **在背景列舉。** 這份清單只有設定視窗的勾選欄要用，卻要走遍整個照片圖庫
    /// （實測十萬張的圖庫是好幾秒）。放在啟動路徑上同步跑，那幾秒選單列是點不開的。
    func reloadAlbums() {
        guard PhotosAlbumSource.authorizationStatus == .authorized
                || PhotosAlbumSource.authorizationStatus == .limited else {
            albums = []
            return
        }
        guard albumsTask == nil else { return }   // 上一輪還在列就別疊上去
        albumsTask = Task { @MainActor [weak self] in
            let found = await Task.detached(priority: .utility) {
                PhotosAlbumSource.albums()
            }.value
            guard let self else { return }
            self.albums = found
            self.albumsTask = nil
        }
    }

    // MARK: - 設定備份／iCloud 同步

    /// 三台共用的來源目錄。
    ///
    /// 資料夾清單有兩個地方容易寫少，寫少了就是把別台的來源刪掉：
    ///
    /// 1. 用 `indexRoots` 而不是 `folders`——後者只有這一刻**讀得到**的根。
    ///    NAS 沒掛時 `folders` 少一項，推上去就等於替使用者刪了它。
    /// 2. 加上 `unreachableCatalogFolders`——目錄裡有、但這台**建不出 bookmark**
    ///    的路徑（那顆碟根本沒接在這台上）。它們進不了 `indexRoots`，
    ///    少了這一步，這台每次推目錄都在替別台做減法。
    ///
    /// 排序過：三台各自的加入順序不同，不排的話同一份內容會被判成不一樣，
    /// 於是互相覆寫個不停。
    func sourceCatalog() -> SourceCatalog {
        let local = indexRoots.map(Self.plainPath)
        let folders = Set(local).union(unreachableCatalogFolders).sorted()
        return SourceCatalog(
            savedAt: .now,
            deviceName: backup.deviceName,
            folders: folders,
            remoteSources: settings.remoteSources.map(SourceCatalog.Remote.init),
            playlistSources: settings.playlistSources.map(SourceCatalog.Playlist.init)
        )
    }

    /// 這台自己的設定：開哪些來源，以及桌布怎麼播。
    func deviceSettings() -> DeviceSettings {
        let albumsByID = Dictionary(uniqueKeysWithValues: albums.map { ($0.id, $0.title) })
        return DeviceSettings(
            savedAt: .now,
            deviceName: backup.deviceName,
            deviceID: backup.deviceID,
            folderUsage: settings.folderUsage,
            // 相簿清單是背景列舉的，還沒回來時查不到名稱——那就只帶 id，
            // 至少同機還原是對的。
            albums: settings.photoAlbums.sorted().map {
                DeviceSettings.Album(id: $0, title: albumsByID[$0] ?? "")
            },
            disabledRemoteSources: settings.remoteSources.filter { !$0.isEnabled }.map(\.id),
            disabledPlaylists: settings.playlistSources.filter { !$0.isEnabled }.map(\.id),
            sourceRules: settings.sourceRules,
            intervalMinutes: settings.intervalMinutes,
            effect: settings.effect.rawValue,
            montagePieceCount: settings.montagePieceCount,
            showCredits: settings.showCredits,
            videoWallpaperEnabled: settings.videoWallpaperEnabled,
            videoEngine: settings.videoEngine,
            desktopVideoLayer: settings.desktopVideoLayer,
            desktopPlaybackCore: settings.desktopPlaybackCore,
            videoPlaybackMode: settings.videoPlaybackMode,
            videoScaleMode: settings.videoScaleMode,
            displayRepeatPolicy: settings.displayRepeatPolicy,
            releaseFetchedVideos: settings.releaseFetchedVideos,
            videoDownloadQuality: settings.videoDownloadQuality,
            videoCookieSource: settings.videoCookieSource,
            ambientGlow: settings.ambientGlow,
            videoScreens: settings.videoScreens.sorted(),
            launchAtLogin: settings.launchAtLogin
        )
    }

    /// 目錄 URL 的 `path(percentEncoded:)` 會帶結尾斜線，兩邊表示法不一致就會
    /// 判成不同的資料夾（FolderIndex 踩過同一個坑）。統一剝掉。
    private static func plainPath(_ url: URL) -> String {
        SourceMerge.normalized(url.path(percentEncoded: false))
    }

    // MARK: 手動

    /// 兩層一起寫上去。
    @discardableResult
    func backupSettingsToICloud() -> Bool {
        let catalogOK = backup.exportCatalog(sourceCatalog())
        let deviceOK = backup.exportDevice(deviceSettings())
        return catalogOK && deviceOK
    }

    /// 從 iCloud 拉來源目錄下來。**不碰桌布設定**——那要在 UI 上明確挑哪一台。
    @discardableResult
    func restoreSettingsFromICloud() -> Bool {
        guard let catalog = backup.loadCatalog() else { return false }
        applyCatalog(catalog, joining: !backup.hasCatalogBaseline)
        backup.didApplyCatalog(sourceCatalog())
        return true
    }

    /// 匯入某一台的裝置設定。同一台（換過機器、重灌）才會連顯示器與瀏覽器一起套。
    @discardableResult
    func importDeviceSettings(from file: SettingsBackup.DeviceFile) -> Bool {
        guard let device = backup.loadDevice(file) else { return false }
        apply(device, sameMachine: file.isSelf)
        return true
    }

    // MARK: 套用

    /// 把共用目錄併回本機。**開關全部留著**：合併規則見 SourceMerge。
    ///
    /// - Parameter joining: 這台第一次跟目錄對帳。此時一律**不做減法**——
    ///   這台手上的來源還沒進過目錄，照減法套下去，打開自動同步的當下就被清光了。
    private func applyCatalog(_ catalog: SourceCatalog, joining: Bool) {
        let localPaths = indexRoots.map(Self.plainPath)
        let delta = SourceMerge.folderDelta(
            catalog: catalog.folders, local: localPaths, keepingExtras: joining)
        let added = Set(bookmarks.addFolders(paths: delta.add).map(Self.plainPath))
        for path in delta.remove {
            let url = URL(filePath: path, directoryHint: .isDirectory)
            do { try bookmarks.removeFolder(url) } catch {
                Log.sources.error("同步時移除資料夾失敗：\(path, privacy: .public)")
            }
        }

        // 目錄裡有、這台加不進來的（碟沒接在這台上）。記著，下次推目錄時要帶上——
        // 不然這台每一次推都在替別台刪來源。每次對帳都重算，
        // 所以別台真的刪掉某個路徑時，它自然就從這裡消失了。
        let reachable = Set(localPaths).union(added)
        unreachableCatalogFolders = catalog.folders
            .map(SourceMerge.normalized)
            .filter { !reachable.contains($0) }

        settings.remoteSources = SourceMerge.apply(
            catalog.remoteSources, to: settings.remoteSources, keepingExtras: joining)
        settings.playlistSources = SourceMerge.apply(
            catalog.playlistSources, to: settings.playlistSources, keepingExtras: joining)

        forceVideoSync = true
        Task { @MainActor in
            await self.reloadFolders()
            await self.folderIndex.invalidate(
                roots: self.indexRoots, offline: self.offlineFolders)
            self.refreshNow("同步來源")
        }
    }

    /// 套用一份裝置設定。
    ///
    /// - Parameter sameMachine: 這份是不是這台自己寫的。`false` 時**跳過
    ///   `videoScreens` 與 `videoCookieSource`**：前者存顯示器 UUID，內建螢幕的
    ///   UUID 每台不同，套下去只會把這台的勾清掉；後者是「借哪個瀏覽器的登入狀態」，
    ///   而這台不見得裝了那個瀏覽器，就算裝了 TCC 與鑰匙串的授權也得重來一次。
    ///   兩個都是「看起來搬過去了，其實是搬了個空殼」。
    private func apply(_ device: DeviceSettings, sameMachine: Bool) {
        settings.folderUsage = device.folderUsage
        settings.sourceRules = device.sourceRules
        settings.intervalMinutes = device.intervalMinutes
        settings.effect = PostProcess(rawValue: device.effect) ?? settings.effect
        settings.montagePieceCount = device.montagePieceCount
        settings.showCredits = device.showCredits
        settings.videoEngine = device.videoEngine
        settings.desktopVideoLayer = device.desktopVideoLayer
        settings.desktopPlaybackCore = device.desktopPlaybackCore
        settings.videoPlaybackMode = device.videoPlaybackMode
        settings.videoScaleMode = device.videoScaleMode
        settings.displayRepeatPolicy = device.displayRepeatPolicy
        settings.ambientGlow = device.ambientGlow
        ambientGlowDidChange()
        pushExtensionPrefs()
        desktopVideo.revalidatePreloads()
        settings.releaseFetchedVideos = device.releaseFetchedVideos
        settings.videoDownloadQuality = device.videoDownloadQuality
        settings.launchAtLogin = device.launchAtLogin
        if sameMachine {
            settings.videoScreens = Set(device.videoScreens)
            settings.videoCookieSource = device.videoCookieSource
        }

        // 相簿清單是背景列舉的。還沒回來（或沒授權）時 `albums` 是空的，
        // 這時去比對只會比出空集合，把使用者選好的相簿清掉。寧可不動。
        if !albums.isEmpty {
            settings.photoAlbums = Self.matchAlbums(device.albums, against: albums)
        }

        let disabledRemote = Set(device.disabledRemoteSources)
        settings.remoteSources = settings.remoteSources.map {
            var config = $0
            config.isEnabled = !disabledRemote.contains(config.id)
            return config
        }
        let disabledPlaylists = Set(device.disabledPlaylists)
        settings.playlistSources = settings.playlistSources.map {
            var source = $0
            source.isEnabled = !disabledPlaylists.contains(source.id)
            return source
        }

        // 這個開關會動到 extension container（幾十 GB 的拷貝），走它自己那條路。
        if settings.videoWallpaperEnabled != device.videoWallpaperEnabled {
            settings.videoWallpaperEnabled = device.videoWallpaperEnabled
            videoWallpaperEnabledDidChange()
        }

        scheduler = Scheduler(intervalMinutes: settings.intervalMinutes, now: .now)
        forceVideoSync = true
        refreshNow("匯入裝置設定")
    }

    /// id 優先（同機還原），比不到再比名稱（跨機——localIdentifier 每台不同）。
    /// 兩邊都比不到就丟掉：那台機器根本沒有這個相簿。
    static func matchAlbums(
        _ wanted: [DeviceSettings.Album], against available: [PhotoAlbum]
    ) -> Set<String> {
        let ids = Set(available.map(\.id))
        var byTitle: [String: String] = [:]
        for album in available where byTitle[album.title] == nil {
            byTitle[album.title] = album.id
        }

        var result: Set<String> = []
        for album in wanted {
            if ids.contains(album.id) {
                result.insert(album.id)
            } else if !album.title.isEmpty, let matched = byTitle[album.title] {
                result.insert(matched)
            }
        }
        return result
    }

    // MARK: 自動同步

    /// 心跳上的一拍。兩層的規則不一樣：
    ///
    /// - **來源目錄雙向。遠端優先**：同一拍裡兩邊都變了就以遠端為準，
    ///   套用完本機目錄就等於遠端那份，也就不會再寫回去。
    /// - **裝置設定只寫**。這台的真相在 UserDefaults，iCloud 上那份是備份；
    ///   理由見 SettingsBackup 檔頭。
    private func syncSettingsTick() {
        guard settings.iCloudSyncEnabled, backup.isAvailable else { return }
        // **資料夾還沒解析完就什麼都別做。** 啟動當下 `indexRoots` 是空的，
        // 這時推上去就是一份空目錄，別台照著它把來源全刪了。
        guard hasLoadedFolders else { return }
        migrateLegacyBackupIfNeeded()

        // 先問便宜的：hasNewerCatalog 只比檔案 mtime。沒有遠端更新時，
        // 本機變更的比對（要把整份設定組成快照）節流到每分鐘一次就夠——
        // 心跳 15 秒一拍，沒必要每拍都重組兩份快照。
        if !backup.hasNewerCatalog() {
            let sinceLast = lastLocalSyncCheck.map { Date.now.timeIntervalSince($0) } ?? .infinity
            guard sinceLast > 60 else { return }
            lastLocalSyncCheck = .now
            pushLocalChanges()
            return
        }

        // 遠端有更新。每次啟動的第一拍一定會走到這裡（還沒有比較基準）。
        // 內容一樣就只是記下基準，不要真的套用——套用會連帶重跑一輪合成，
        // 而什麼都沒變。
        let catalog = sourceCatalog()
        if let remote = backup.peekCatalog(), remote.hasSameContent(as: catalog) {
            backup.didApplyCatalog(catalog, quietly: true)
            return
        }
        _ = restoreSettingsFromICloud()
    }

    /// 本機兩層各自有變就各自寫上去。
    private func pushLocalChanges() {
        let catalog = sourceCatalog()
        if backup.catalogHasLocalChanges(comparedTo: catalog) {
            backup.exportCatalog(catalog)
        }
        let device = deviceSettings()
        if backup.deviceHasLocalChanges(comparedTo: device) {
            backup.exportDevice(device)
        }
    }

    /// iCloud 上還是 0.6.x 那份單層 `settings.json`：拆成兩層，一次就好。
    ///
    /// 拆出來的**裝置設定丟掉不用**——這台當下的 UserDefaults 才是真相，
    /// 而那份舊備份可能是別台寫的。裝置層直接寫這台現在的狀態。
    ///
    /// 來源那層走「第一次加入」那條路（聯集），推上去的才會是舊備份與這台的**union**。
    /// 直接把拆出來的目錄推上去是不行的：這台有、舊備份沒有的來源會就此消失，
    /// 而舊備份有、這台掛不到的路徑下一拍又會被這台減掉。
    ///
    /// 舊檔留著不刪：還沒更新的機器仍在讀它，而它終究是使用者的檔案。
    private func migrateLegacyBackupIfNeeded() {
        guard backup.needsLegacyMigration, let legacy = backup.loadLegacy() else { return }
        applyCatalog(legacy.split().catalog, joining: true)
        backup.exportCatalog(sourceCatalog())
        backup.exportDevice(deviceSettings())
        Log.app.info("已把 0.6.x 的 settings.json 拆成 sources.json ＋ devices/")
    }

    /// 使用者剛把自動同步打開：立刻推一份上去當基準，
    /// 不然要等到下一次設定變動才會有東西。
    func iCloudSyncDidChange() {
        guard settings.iCloudSyncEnabled else { return }
        migrateLegacyBackupIfNeeded()
        // 目錄上已經有別台的來源了：先聯集再推，否則這一按就把別台的來源刪光。
        if !backup.hasCatalogBaseline, let remote = backup.peekCatalog() {
            applyCatalog(remote, joining: true)
        }
        backupSettingsToICloud()
    }

    /// 設定視窗改了規則就立刻重評一次。
    func sourceRulesDidChange() {
        forceVideoSync = true
        refreshNow("改狀態規則")
    }

    var focusModes: [FocusMode] { focus.availableModes }
    var activeFocusModeName: String? { focus.activeModeName }

    /// 影片該不該暫停，**只有這一個地方決定**：螢幕睡著／鎖定／螢保中，或電源分級說停。
    ///
    /// 以前睡醒直接 setPaused、排片時又依 tier 再 setPaused 一次，兩條各講各的：
    /// 螢幕睡著那一輪的 refresh 會把剛暫停的影片又放回去播。現在每個來源只改自己的
    /// 旗標、然後都走這裡；引擎那邊 setPaused 是冪等的，多叫幾次沒關係。
    private func syncVideoPause() {
        desktopVideo.setPaused(screensAsleep || currentTier() == .paused)
    }

    private func currentTier() -> PowerTier {
        PowerPolicy.tier(
            thermal: ProcessInfo.processInfo.thermalState,
            onBattery: Self.isOnBattery,
            // v1 沒有乾淨的公開偵測；影片端由 extension 自管
            occluded: false,
            gameMode: false
        )
    }

    private static var isOnBattery: Bool {
        IOPSGetTimeRemainingEstimate() != kIOPSTimeRemainingUnlimited
    }
}
