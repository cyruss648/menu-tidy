import AppKit
import Combine
import MenuTidyCore
import Sparkle

/// One updater owns the standard update dialogs, preferences, and install lifecycle.
/// Diagnostic and demo launches never construct Sparkle or contact the update feed.
@MainActor
final class UpdateController: NSObject, ObservableObject, SPUUpdaterDelegate {
    @Published private(set) var automaticallyChecksForUpdates = true
    @Published private(set) var automaticallyDownloadsUpdates = false
    @Published private(set) var automaticallyInstallsWhenIdle = false
    @Published private(set) var hasPreparedUpdate = false
    @Published private(set) var canInstallPreparedUpdate = false
    @Published private(set) var updateCheckInterval = UpdateCheckInterval.defaultValue
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var canConfigureUpdates = false
    @Published private(set) var allowsAutomaticUpdates = false
    @Published private(set) var sessionInProgress = false
    @Published private(set) var lastUpdateCheckDate: Date?
    @Published private(set) var statusMessage = LocalizedMessage("尚未检查更新")
    @Published private(set) var issue: LocalizedMessage?
    @Published private(set) var waitingToInstall = false

    private weak var model: MenuTidyModel?
    private var controller: SPUStandardUpdaterController?
    private var subscriptions = Set<AnyCancellable>()
    private var postponedInstallation: (() -> Void)?
    private var schedulingPolicy = UpdateSchedulingPolicy()
    private var schedulingTask: Task<Void, Never>?
    private var automaticCheckTimer: Timer?
    private var preparedInstallationTimer: Timer?
    private let intervalDefaultsKey = "updateCheckInterval"
    private let automaticInstallationDefaultsKey = "automaticallyInstallUpdatesWhenIdle"
    private var automaticInstallationPaused = false
    private lazy var readyInstaller = ReadyUpdateInstaller { [weak self] in
        self?.statusMessage = LocalizedMessage("正在准备安装并重新打开 Menu Tidy…")
        self?.refreshState()
    }

    var currentVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version)（\(build)）"
    }

    var operationInProgress: Bool {
        guard let model else { return false }
        return model.isApplying || model.isRefreshing || model.isRecoveringPositions ||
            model.isArranging || model.isActivatingPanelItem
    }

    init(model: MenuTidyModel, enabled: Bool) {
        self.model = model
        super.init()
        automaticallyInstallsWhenIdle = UserDefaults.standard.bool(forKey: automaticInstallationDefaultsKey)
        guard enabled else {
            statusMessage = LocalizedMessage("演示模式不检查或安装更新")
            return
        }
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: feed), url.scheme?.lowercased() == "https", url.host != nil,
              let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: publicKey)?.count == 32 else {
            statusMessage = LocalizedMessage("此安装版本尚未启用应用内更新")
            issue = LocalizedMessage("更新服务尚未配置完成，暂时无法检查新版本。")
            return
        }

        let controller = SPUStandardUpdaterController(startingUpdater: false,
                                                      updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        let updater = controller.updater
        // Initial values come from Info.plist. Sparkle persists subsequent choices
        // made here or in its own UI; never overwrite them during app launch.
        updater.sendsSystemProfile = false
        updateCheckInterval = UpdateCheckInterval.validated(UserDefaults.standard.double(forKey: intervalDefaultsKey))
        updater.updateCheckInterval = updateCheckInterval
        observe(updater)
        model.objectWillChange.sink { [weak self] in
            // ObservableObject sends before its properties change.
            Task { @MainActor [weak self] in
                self?.refreshState()
                self?.resumeInstallationIfReady()
                self?.schedulePreparedInstallation()
                self?.scheduleUpdaterWork()
            }
        }.store(in: &subscriptions)
        // Main starts the model immediately after this initializer. Defer to the
        // next main-actor turn so its initial scan can finish before Sparkle runs.
        scheduleUpdaterWork()
    }

    func checkForUpdates() {
        guard canCheckForUpdates, let controller else { return }
        schedulingPolicy.manualCheckWasRequested()
        issue = nil
        statusMessage = LocalizedMessage("正在检查新版本…")
        controller.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        guard canConfigureUpdates, let updater = controller?.updater else { return }
        if !enabled { schedulingPolicy.automaticChecksWereDisabled() }
        updater.automaticallyChecksForUpdates = enabled
        refreshState()
        schedulePreparedInstallation()
        scheduleAutomaticCheckTimer(from: updater.lastUpdateCheckDate)
    }

    func setUpdateCheckInterval(_ interval: TimeInterval) {
        let validated = UpdateCheckInterval.validated(interval)
        updateCheckInterval = validated
        UserDefaults.standard.set(validated, forKey: intervalDefaultsKey)
        controller?.updater.updateCheckInterval = validated
        scheduleAutomaticCheckTimer(from: controller?.updater.lastUpdateCheckDate)
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        guard canConfigureUpdates, let updater = controller?.updater,
              !enabled || updater.allowsAutomaticUpdates else { return }
        updater.automaticallyDownloadsUpdates = enabled
        refreshState()
        schedulePreparedInstallation()
    }

    func setAutomaticallyInstallsWhenIdle(_ enabled: Bool) {
        guard canConfigureUpdates,
              !enabled || (automaticallyChecksForUpdates && automaticallyDownloadsUpdates) else { return }
        automaticallyInstallsWhenIdle = enabled
        UserDefaults.standard.set(enabled, forKey: automaticInstallationDefaultsKey)
        if readyInstaller.hasUpdate, !readyInstaller.isInstalling, !automaticInstallationPaused {
            statusMessage = enabled
                ? LocalizedMessage("更新已准备好，解锁并空闲后将自动安装并重新打开")
                : LocalizedMessage("更新已准备好，将在退出时安装")
        }
        schedulePreparedInstallation()
        // A download already scheduled for quit belongs to Sparkle's installer.
        // A later background check uses its scheduled driver, which does not
        // offer willInstallUpdateOnQuit again. Do not promise to reclaim it.
    }

    func installPreparedUpdate() {
        guard installationIsSafe, readyInstaller.hasUpdate else { return }
        issue = nil
        readyInstaller.install()
    }

    func installationTerminationWasCancelled() {
        let recoveryFailed = model?.positionRecoveryMessage != nil
        guard readyInstaller.terminationWasCancelled(recoveryFailed: recoveryFailed) else { return }
        automaticInstallationPaused = true
        if recoveryFailed {
            issue = LocalizedMessage("退出前恢复尚未完成，自动安装已暂停。请完成图标恢复后点击“安装并重新打开”。")
        }
        statusMessage = LocalizedMessage("更新已准备好，安装已暂停")
        refreshState()
    }

    private var installationIsSafe: Bool {
        !operationInProgress && model?.canAutomaticallyInstallUpdate == true
    }

    private var automaticInstallationEnabled: Bool {
        automaticallyInstallsWhenIdle && automaticallyChecksForUpdates &&
            automaticallyDownloadsUpdates && !automaticInstallationPaused
    }

    private func schedulePreparedInstallation() {
        readyInstaller.updateAutomaticInstallation(enabled: automaticInstallationEnabled) { [weak self] in
            self?.automaticInstallationEnabled == true && self?.installationIsSafe == true
        }
        refreshState()
    }

    private func observePreparedInstallation() {
        preparedInstallationTimer?.invalidate()
        // Some cleanup task references are not published. Keep checking while
        // Sparkle's update cycle is held so their completion cannot strand it.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resumeInstallationIfReady()
                self?.schedulePreparedInstallation()
            }
        }
        preparedInstallationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func observe(_ updater: SPUUpdater) {
        updater.publisher(for: \.automaticallyChecksForUpdates).sink { [weak self] _ in self?.updaterStateDidChange() }
            .store(in: &subscriptions)
        updater.publisher(for: \.automaticallyDownloadsUpdates).sink { [weak self] _ in self?.updaterStateDidChange() }
            .store(in: &subscriptions)
        updater.publisher(for: \.allowsAutomaticUpdates).sink { [weak self] _ in self?.updaterStateDidChange() }
            .store(in: &subscriptions)
        updater.publisher(for: \.canCheckForUpdates).sink { [weak self] _ in self?.updaterStateDidChange() }
            .store(in: &subscriptions)
        updater.publisher(for: \.sessionInProgress).sink { [weak self] _ in self?.updaterStateDidChange() }
            .store(in: &subscriptions)
        updater.publisher(for: \.lastUpdateCheckDate).sink { [weak self] _ in self?.updaterStateDidChange() }
            .store(in: &subscriptions)
    }

    private func updaterStateDidChange() {
        refreshState()
        if !automaticallyChecksForUpdates { schedulingPolicy.automaticChecksWereDisabled() }
        schedulePreparedInstallation()
        scheduleUpdaterWork()
    }

    private func scheduleUpdaterWork() {
        guard schedulingTask == nil else { return }
        schedulingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.schedulingTask = nil
            self.performScheduledUpdaterWork()
        }
    }

    private func performScheduledUpdaterWork() {
        guard let updater = controller?.updater else { return }
        switch schedulingPolicy.nextAction(
            operationInProgress: operationInProgress || waitingToInstall,
            automaticChecksEnabled: updater.automaticallyChecksForUpdates,
            updateSessionInProgress: updater.sessionInProgress,
            canCheckForUpdates: updater.canCheckForUpdates
        ) {
        case .startUpdater:
            do {
                try updater.start()
                schedulingPolicy.didStartUpdater(successfully: true)
                canConfigureUpdates = true
                refreshState()
                scheduleAutomaticCheckTimer(from: updater.lastUpdateCheckDate)
            } catch {
                schedulingPolicy.didStartUpdater(successfully: false)
                issue = LocalizedMessage("更新服务无法启动：\(error.localizedMessage)")
                statusMessage = LocalizedMessage("暂时无法检查更新")
            }
        case .checkInBackground:
            // Never dispatch in a KVO/delegate callback. One pending request is
            // consumed here; if new work starts, its later idle event may retry.
            updater.checkForUpdatesInBackground()
        case nil:
            break
        }
    }

    private func refreshState() {
        guard let updater = controller?.updater else { return }
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        allowsAutomaticUpdates = updater.allowsAutomaticUpdates
        sessionInProgress = updater.sessionInProgress
        lastUpdateCheckDate = updater.lastUpdateCheckDate
        hasPreparedUpdate = readyInstaller.hasUpdate
        canInstallPreparedUpdate = readyInstaller.hasUpdate && !readyInstaller.isInstalling && installationIsSafe
        canCheckForUpdates = canConfigureUpdates && updater.canCheckForUpdates &&
            !operationInProgress && !waitingToInstall
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard !operationInProgress, !waitingToInstall else {
            if operationInProgress {
                schedulingPolicy.checkWasDeferred(isBackgroundCheck: updateCheck == .updatesInBackground,
                                                 automaticChecksEnabled: updater.automaticallyChecksForUpdates)
            }
            throw NSError(domain: "dev.hdh.MenuTidy.Update", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: AppPreferences.shared.localized("菜单栏操作结束后可检查更新。")])
        }
        issue = nil
        statusMessage = LocalizedMessage("正在检查新版本…")
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        statusMessage = LocalizedMessage("发现新版本 \(item.displayVersionString)")
        issue = nil
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        statusMessage = LocalizedMessage("当前没有可安装的新版本")
        issue = nil
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        statusMessage = LocalizedMessage("正在下载 \(item.displayVersionString)…")
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        statusMessage = LocalizedMessage("已下载 \(item.displayVersionString)，正在验证更新…")
    }

    func userDidCancelDownload(_ updater: SPUUpdater) {
        statusMessage = LocalizedMessage("已取消下载，可随时重新检查更新")
        issue = nil
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        refreshState()
        if automaticInstallationEnabled {
            readyInstaller.stage(immediateInstallHandler)
            observePreparedInstallation()
            statusMessage = LocalizedMessage("\(item.displayVersionString) 已准备好，解锁并空闲后将自动安装并重新打开")
            schedulePreparedInstallation()
            // The handler is only valid when this delegate returns true.
            // The idle delay ensures it is never invoked inside this callback.
            return true
        }
        statusMessage = LocalizedMessage("\(item.displayVersionString) 已准备好，将在退出时安装")
        // Opting in to automatic downloads also opts in to installation on quit.
        // Returning false leaves scheduling with Sparkle; it does not veto install.
        return false
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard !installationIsSafe else { return false }
        postponedInstallation = installHandler
        observePreparedInstallation()
        waitingToInstall = true
        statusMessage = LocalizedMessage("更新已准备好，等待当前菜单栏操作结束…")
        refreshState()
        return true
    }

    private func resumeInstallationIfReady() {
        guard installationIsSafe, let installation = postponedInstallation else { return }
        postponedInstallation = nil
        waitingToInstall = false
        statusMessage = LocalizedMessage("正在准备安装并重新打开 Menu Tidy…")
        // Sparkle sends an Apple quit event. AppDelegate.applicationShouldTerminate
        // remains responsible for awaiting transactional cleanup, including races
        // after this check. Do not prepare for termination before that quit event.
        installation()
        refreshState()
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        readyInstaller.clear()
        automaticInstallationPaused = false
        preparedInstallationTimer?.invalidate()
        preparedInstallationTimer = nil
        postponedInstallation = nil
        waitingToInstall = false
        if let error = error as NSError? {
            if error.domain == "dev.hdh.MenuTidy.Update" && error.code == 1 {
                statusMessage = schedulingPolicy.hasDeferredBackgroundCheck
                    ? LocalizedMessage("等待当前菜单栏操作结束后检查更新…")
                    : LocalizedMessage("当前菜单栏操作结束后可重新检查更新")
                issue = nil
            } else if error.domain == SUSparkleErrorDomain && error.code == SUError.noUpdateError.rawValue {
                statusMessage = LocalizedMessage("当前没有可安装的新版本")
                issue = nil
            } else {
                statusMessage = LocalizedMessage("本次更新检查未完成")
                issue = error.localizedMessage
            }
        }
        refreshState()
        scheduleUpdaterWork()
        scheduleAutomaticCheckTimer(from: Date())
    }

    /// Sparkle refuses to schedule any automatic check sooner than one hour.
    /// This timer preserves the shorter intervals selected in Settings.
    private func scheduleAutomaticCheckTimer(from reference: Date?) {
        automaticCheckTimer?.invalidate()
        automaticCheckTimer = nil
        guard canConfigureUpdates, let updater = controller?.updater,
              updater.automaticallyChecksForUpdates else { return }
        let delay = UpdateCheckInterval.delay(since: reference, interval: updateCheckInterval, now: Date())
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.performDueAutomaticUpdateCheck() }
        }
        timer.tolerance = min(30, max(1, delay * 0.1))
        automaticCheckTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func performDueAutomaticUpdateCheck() {
        automaticCheckTimer = nil
        guard let updater = controller?.updater, updater.automaticallyChecksForUpdates else { return }
        if operationInProgress || waitingToInstall || updater.sessionInProgress || !updater.canCheckForUpdates {
            scheduleAutomaticCheckTimer(from: Date().addingTimeInterval(30 - updateCheckInterval))
            return
        }
        updater.checkForUpdatesInBackground()
    }
}
