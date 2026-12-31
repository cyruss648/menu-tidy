import AppKit
import ApplicationServices
import Combine
import Darwin
import MenuTidyCore
import OSLog
import ServiceManagement

struct ManagedItemRow: Identifiable {
    let id: String
    let name: String
    let ownerName: String
    let bundleIdentifier: String?
    let icon: NSImage?
    let group: ItemVisibility
    let isAvailable: Bool
    let canMove: Bool
    let detail: LocalizedMessage
    let isPending: Bool
    var presentationIdentity: MenuBarItemPresentationIdentity? = nil
    var sourceIDs: [String] = []
    var hasMixedGroups = false
    var isAwaitingDiscovery = false

    var presentationID: String { presentationIdentity?.id ?? id }
    var underlyingIDs: [String] { sourceIDs.isEmpty ? [id] : sourceIDs }

    func hasSamePresentation(as other: ManagedItemRow) -> Bool {
        id == other.id && name == other.name && ownerName == other.ownerName &&
            bundleIdentifier == other.bundleIdentifier && icon === other.icon && group == other.group &&
            isAvailable == other.isAvailable && canMove == other.canMove && detail == other.detail &&
            isPending == other.isPending && presentationIdentity == other.presentationIdentity &&
            sourceIDs == other.sourceIDs && hasMixedGroups == other.hasMixedGroups &&
            isAwaitingDiscovery == other.isAwaitingDiscovery
    }

    func replacingGroup(_ group: ItemVisibility) -> ManagedItemRow {
        ManagedItemRow(id: id, name: name, ownerName: ownerName, bundleIdentifier: bundleIdentifier,
            icon: icon, group: group, isAvailable: isAvailable, canMove: canMove, detail: detail, isPending: isPending,
            presentationIdentity: presentationIdentity, sourceIDs: sourceIDs, hasMixedGroups: hasMixedGroups,
            isAwaitingDiscovery: isAwaitingDiscovery)
    }
}

private enum MenuTidyManagementError: LocalizedMessageError {
    case anchorCount(identifier: String, count: Int)
    case positionApplication(LocalizedMessage)
    case operationTimedOut

    var localizedMessage: LocalizedMessage {
        switch self {
        case .operationTimedOut:
            return LocalizedMessage("系统未能及时提供可验证的结果，已停止继续尝试。已确认的结果和未应用的选择均会保留。")
        case .positionApplication(let detail):
            return detail
        case .anchorCount(let identifier, let count):
            let name: LocalizedMessage = switch identifier {
            case "menu-tidy-toggle": LocalizedMessage("菜单栏入口")
            case "menu-tidy-divider": LocalizedMessage("收起区定位项")
            case "menu-tidy-always-divider": LocalizedMessage("常隐区定位项")
            default: LocalizedMessage("分组定位项")
            }
            return LocalizedMessage("「\(name)」匹配到 \(count) 个，无法唯一确认位置。请刷新后重试。")
        }
    }
}

@MainActor
final class MenuTidyModel: ObservableObject {
    private static let diagnosticLogger = Logger(subsystem: "dev.hdh.MenuTidy", category: "Management")
    private static let ownAnchorIdentifiers = ["menu-tidy-toggle", "menu-tidy-divider", "menu-tidy-always-divider"]

    private static func defaults(suiteName: String) -> UserDefaults {
        UserDefaults(suiteName: suiteName) ?? .standard
    }

    static func nativeStartupRecoveryShouldScan(attempt: Int,
                                                scanPending: Bool,
                                                retryCount: Int) -> Bool {
        scanPending && attempt > 0 && attempt <= retryCount
    }

    static func startupSettleRemaining(committedAt: TimeInterval, now: TimeInterval) -> TimeInterval {
        max(0, nativeStartupReleaseSettleDelay - max(0, now - committedAt))
    }

    static func startupRetryDue(now: TimeInterval, delay: TimeInterval, earlyCommit: TimeInterval?) -> TimeInterval {
        guard let earlyCommit, earlyCommit.isFinite, earlyCommit >= 0, earlyCommit <= now else { return now + delay }
        return now + min(delay, startupSettleRemaining(committedAt: earlyCommit, now: now))
    }

    @Published private(set) var isCollapsed = false { didSet { if oldValue != isCollapsed { cancelPassiveIconCapture(); requestPassiveCaptureAfterEvent() }; rescheduleMaintenanceTimer() } }
    @Published private(set) var isArranging = false { didSet { if isArranging { cancelPassiveIconCapture() }; rescheduleMaintenanceTimer() } }
    @Published var autoCollapseEnabled: Bool { didSet { defaults.set(autoCollapseEnabled, forKey: "autoCollapse"); resetIdleTime(); rescheduleMaintenanceTimer() } }
    @Published var autoCollapseDelay: Double { didSet { defaults.set(autoCollapseDelay, forKey: "autoCollapseDelay"); resetIdleTime(); rescheduleMaintenanceTimer() } }
    @Published var startCollapsed: Bool { didSet { defaults.set(startCollapsed, forKey: "startCollapsed") } }
    @Published var startupApplyPendingEnabled: Bool {
        didSet {
            defaults.set(startupApplyPendingEnabled, forKey: "startupApplyPending")
            scheduleStartupPendingApplication()
        }
    }
    @Published var periodicApplyPendingEnabled: Bool {
        didSet {
            defaults.set(periodicApplyPendingEnabled, forKey: "periodicApplyPending")
            schedulePeriodicPendingApplication()
        }
    }
    @Published var periodicApplyPendingInterval: TimeInterval {
        didSet {
            let validated = PendingApplicationInterval.validated(periodicApplyPendingInterval)
            if periodicApplyPendingInterval != validated { periodicApplyPendingInterval = validated }
            defaults.set(validated, forKey: "periodicApplyPendingInterval")
            schedulePeriodicPendingApplication()
        }
    }
    @Published var shortcutEnabled: Bool { didSet { defaults.set(shortcutEnabled, forKey: "shortcutEnabled"); configureShortcut() } }
    @Published private(set) var shortcutIssue: LocalizedMessage?
    @Published var layoutIssue: LocalizedMessage?
    @Published private(set) var environmentIssue: LocalizedMessage?
    @Published private(set) var launchAtLoginEnabled = false
    @Published private(set) var loginIssue: LocalizedMessage?
    @Published private(set) var hasCompletedSetup: Bool {
        didSet { scheduleStartupPendingApplication(); if oldValue != hasCompletedSetup { schedulePeriodicPendingApplication() } }
    }
    @Published private(set) var items: [ManagedItemRow] = [] {
        didSet { itemsByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    @Published private(set) var accessibilityGranted = false {
        didSet {
            if !accessibilityGranted {
                cancelPassiveIconCapture()
                suspendedStartupRows.removeAll()
                deniedStartupOwners.removeAll()
            }
            rescheduleMaintenanceTimer()
        }
    }
    @Published private(set) var screenCaptureGranted = false {
        didSet {
            if !screenCaptureGranted { cancelPassiveIconCapture() }
            else if !oldValue { requestPassiveCaptureAfterEvent() }
            rescheduleMaintenanceTimer()
        }
    }
    @Published private(set) var isPanelPresented = false { didSet { if isPanelPresented { cancelPassiveIconCapture() }; rescheduleMaintenanceTimer() } }
    @Published private(set) var isActivatingPanelItem = false { didSet { if isActivatingPanelItem { cancelPassiveIconCapture() }; rescheduleMaintenanceTimer() } }
    @Published private(set) var panelItemProgress: LocalizedMessage?
    @Published private(set) var panelError: LocalizedMessage?
    @Published private(set) var panelActivationError: LocalizedMessage?
    @Published private(set) var activePanelItemID: String?
    @Published private(set) var pendingPanelItemID: String?
    @Published private(set) var isResumingPanelRecovery = false
    @Published private(set) var trayItemErrors: [String: LocalizedMessage] = [:]
    @Published private var trayPlacementQueue = TrayPlacementQueue()
    @Published private var trayPlacementErrors: [String: LocalizedMessage] = [:]
    @Published private var trayOwnershipConflictIDs: Set<String> = []
    @Published private var trayReconnectIDs: Set<String> = []
    @Published private var itemsNeedingPositionKeyResolution: Set<String> = []
    /// Optional appearance diagnostics, shown only when explicitly requested.
    /// Missing original screenshots do not prevent the labelled tray from working.
    @Published private(set) var iconImageDiagnostics: LocalizedMessage?
    @Published private(set) var panelImages: [String: NSImage] = [:]
    @Published private(set) var panelUsesCachedImages = false
    @Published private(set) var panelLastCaptureDate: Date?
    @Published private(set) var permissionCheckMessage: LocalizedMessage?
    @Published private(set) var nativeVisibilityAccessAvailable = false
    @Published private(set) var nativeVisibilityAccessMessage: LocalizedMessage?
    @Published private(set) var nativeSystemVisibilityAccessNeeded = false
    private var nativeSystemVisibilityAccessKey = "AirDrop"
    @Published private(set) var nativeSystemVisibilityAccessMessage: LocalizedMessage?
    @Published private(set) var menuBarPositionAccessAvailable = false
    @Published private(set) var menuBarPositionAccessMessage: LocalizedMessage?
    @Published private(set) var positionRecoveryMessage: LocalizedMessage?
    @Published private(set) var isRecoveringPositions = false { didSet { rescheduleMaintenanceTimer() } }
    /// A transient native-assessment activation failure stays retryable in the
    /// background instead of latching a global placement block.
    @Published private(set) var nativeAssessmentActivationPending = false
    @Published private(set) var isRefreshing = false { didSet { if isRefreshing { cancelPassiveIconCapture() }; rescheduleMaintenanceTimer() } }
    @Published private var reconnectingOwner: MenuBarClientRecoveryPolicy.Owner?
    var isReconnectingMenuBarClient: Bool { reconnectingOwner != nil }
    @Published private(set) var isApplying = false { didSet { if isApplying { cancelPassiveIconCapture() }; rescheduleMaintenanceTimer() } }
    @Published private(set) var managementMessage: LocalizedMessage?
    @Published private(set) var managementError: LocalizedMessage?
    @Published private(set) var itemApplicationIssues: [String: LocalizedMessage] = [:]
    @Published private var operationState = ManagementOperationState()
    @Published private(set) var temporarilyRevealingAll = false { didSet { rescheduleMaintenanceTimer() } }
    @Published private(set) var hasPendingChanges = false
    @Published private(set) var actionablePendingCount = 0
    @Published private(set) var offlineDrafts: [PendingDraftRecord] = []
    @Published private(set) var discardedOfflineDrafts: [PendingDraftRecord] = []
    @Published private(set) var draftPersistenceIssue: LocalizedMessage?
    var settingsVisible = false { didSet { resetIdleTime(); rescheduleMaintenanceTimer() } }
    @Published var contextMenuVisible = false { didSet { resetIdleTime(); if contextMenuVisible { cancelPassiveIconCapture() }; rescheduleMaintenanceTimer() } }
    var onShowSettings: (() -> Void)?
    var onReconnectMenuBarClient: ((_ showSettings: Bool, _ stillValid: @escaping () -> Bool) -> Bool)?
    var onMemoryPressure: (() -> Void)?

    private let defaults: UserDefaults
    let testingEnvironment: MenuTidyTestEnvironment?
    private var state = VisibilityState()
    private var statusBar: StatusBarController?
    // An integration test must fail before opening any production journal.
    // UI previews likewise keep these dependencies lazy and uninitialized.
    private lazy var positionStore: MenuBarPositionStore = {
        precondition(testingEnvironment == nil, "Integration tests cannot open the production position store.")
        return MenuBarPositionStore()
    }()
    private lazy var positionAccess: MenuBarPositionAccess = {
        precondition(testingEnvironment == nil, "Integration tests cannot request production position access.")
        return MenuBarPositionAccess()
    }()
    private lazy var nativeVisibilityStore: NativeMenuBarVisibilityStore = {
        precondition(testingEnvironment == nil, "Integration tests cannot open the production native store.")
        return NativeMenuBarVisibilityStore()
    }()
    private lazy var nativeAssessmentStore: NativeMenuBarAssessmentStore = {
        let store = NativeMenuBarAssessmentStore()
        store.didRecover = { [weak self] in self?.assessmentDidRecover() }
        return store
    }()
    private lazy var nativeSystemVisibilityStore: NativeSystemMenuBarVisibilityStore = {
        precondition(testingEnvironment == nil, "Integration tests cannot open the production system store.")
        return NativeSystemMenuBarVisibilityStore()
    }()
    fileprivate enum NativeVisibilityTarget: Hashable, Sendable {
        case application(bundle: String)
        case system(key: String)
    }
    private struct NativeVisibilityEvidence {
        let identity: ObservedItemGroupHistory.Identity
        /// nil is a visible, unmanaged item; it grants no preference write access.
        let target: NativeVisibilityTarget?
        let group: ItemVisibility
    }
    private var nativeVisibilityEvidence: [String: NativeVisibilityEvidence] = [:]
    private var nativeOwnerRecoveries = NativeOwnerRecoveryQueue<NativeVisibilityTarget>()
    private var nativeTrayChoices = NativeTrayChoices()
    private var nativeChoicesLoadIssue: LocalizedMessage?
    var usesNativeVisibility: Bool {
        testingEnvironment != nil || isUIPreview || (ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 && !demoMode)
    }
    var usesIndependentTray: Bool { usesNativeVisibility || usesPositionHiding }
    var needsLegacyPositionRecovery: Bool {
        testingEnvironment == nil && !isUIPreview && (!positionStore.managedHiddenEntries.isEmpty || !positionStore.pendingTransactions.isEmpty ||
            positionStore.recoveryJournalIssue != nil || positionStore.hiddenLedgerRecoveryIssue != nil)
    }
    private var pendingPositionRecoveries: [MenuBarPositionStore.Transaction] = []
    private var positionLayoutRecoveryNeeded = false {
        didSet { defaults.set(positionLayoutRecoveryNeeded, forKey: "positionLayoutReviewNeeded.v1") }
    }
    private var positionRecoveryFrames: [String: CGRect] = [:]
    private var verifiedPositionGroups: [String: ItemVisibility] = [:]
    private struct VerifiedPositionEvidence {
        let identity: ObservedItemGroupHistory.Identity
        let key: String
        let value: Double
    }
    private var verifiedPositionEvidence: [String: VerifiedPositionEvidence] = [:]
    private struct VerifiedHostedFootprint {
        let identity: ObservedItemGroupHistory.Identity
        let width: CGFloat
    }
    private var verifiedHostedFootprints: [String: VerifiedHostedFootprint] = [:]
    private var activeBlockerReservation: (key: String, token: StatusBarController.PositionHidingBlockerReservation)?
    /// Explicit image refresh temporarily changes managed weights without
    /// changing the accepted classification or its original evidence.
    private var isRefreshingManagedIcons = false
    /// Native macOS 27 image refresh temporarily reveals application-scoped
    /// targets. Keep their prior evidence while the AX inventory is visible;
    /// the reveal is presentation-only and must not turn a confirmed hidden
    /// item into an unclassified row.
    private var isRefreshingNativeIcons = false
    private var needsPositionRevalidation = false { didSet { rescheduleMaintenanceTimer() } }
    private var positionRecoveryGeneration = 0
    var usesPositionHiding: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 && !demoMode && !usesNativeVisibility
    }
    private let shortcut = GlobalShortcut()
    private var timer: Timer?
    private var started = false
    private var startupPendingApplicationDue: TimeInterval?
    private var startupPendingApplicationNeedsRefresh = true
    private var startupPendingApplicationFinished = false
    private var nativeStartupRecoveryDue: TimeInterval?
    private var loginDiscoveryDue: TimeInterval?
    private var nativeStartupRecoveryAttempt = 0
    private var nativeStartupRecoveryScheduled = false
    private var completedStartupInventory = false
    private var nativeStartupRecoveryScanPending = false
    private var startupReadinessTask: Task<Void, Never>?
    private var startupReadiness: StartupReleaseReadiness?
    private var nativeStartupRecoveryRebindSucceeded = true
    private var nativeStartupRecoveryAssessmentReleased = false
    private var startupInputMenuAttempted = false
    /// Keep a relaunching saved application visible while its status item is
    /// being rediscovered. Reapplying the native assessment first can hide it
    /// before MenuBarAgent reports its new process identity.
    private var nativeDiscoveryRevealBundles: Set<String> = []
    private var periodicPendingApplicationDue: TimeInterval?
    private var periodicPendingApplicationGeneration = 0
    @Published private(set) var desktopSessionAvailable = true
    private let desktopSessionMonitor = DesktopSessionMonitor()
    private var desktopSessionGeneration = 0
    private var operationDesktopSessionGeneration = 0
    private var sessionResumePending = false
    private var sessionResumeNeedsRefresh = true
    private var sessionResumeDue: TimeInterval?
    private var maintenanceFireAt: TimeInterval?
    private var wasMonitoringAutoCollapse = false
    private var lastAutoCollapseCheck = ProcessInfo.processInfo.systemUptime
    private var lastRecoveryCheck = ProcessInfo.processInfo.systemUptime
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var lastInteraction = ProcessInfo.processInfo.systemUptime
    private var workspaceObservers: [NSObjectProtocol] = []
    private var runningApplicationsObservation: NSKeyValueObservation?
    private var runningApplicationKeys: Set<ScanOwnerKey>?
    private let demoMode = CommandLine.arguments.contains("--demo-items")
    let isUIPreview = CommandLine.arguments.contains("--preview-ui")
    private let access = MenuBarAccessibility()
    private var rules = ItemRuleBook()
    private var drafts = ItemRuleBook()
    private var pendingDrafts = PendingDraftStore()
    private var rowDraftIDs: [String: UUID] = [:]
    private var applicationIcons = BoundedValueCache<String, NSImage>(countLimit: 64, costLimit: 1_048_576)
    private var itemsByID: [String: ManagedItemRow] = [:]
    private var snapshots: [MenuBarItemSnapshot] = []
    private struct ScanOwnerKey: Hashable, Sendable {
        let pid: pid_t
        let bundleIdentifier: String?
        let launchTime: TimeInterval

        init(_ owner: MenuBarOwner) {
            pid = owner.pid
            bundleIdentifier = owner.bundleIdentifier
            launchTime = owner.launchTime
        }

        init(_ identity: ObservedItemGroupHistory.Identity) {
            pid = identity.pid
            bundleIdentifier = identity.bundleIdentifier
            launchTime = identity.launchTime
        }
    }
    private var snapshotOwnerKeys: [pid_t: ScanOwnerKey] = [:]
    private var suspendedStartupRows: [ScanOwnerKey: MenuBarItemSnapshot] = [:]
    private var deniedStartupOwners: Set<ScanOwnerKey> = []
    // Discovery only. Keep at most the last observed owner set per hidden
    // bundle when both workspace membership and the AX inventory go missing.
    private var missingHiddenIconOwners: Set<ScanOwnerKey> = []
    private var scanSchedule = MenuBarScanSchedule<ScanOwnerKey>()
    private var launchDiscovery = MenuBarLaunchDiscoverySchedule<ScanOwnerKey>()
    private var clientRecoveryPolicy = MenuBarClientRecoveryPolicy()
    private var disabledDiscoveryOwners: [String: MenuBarClientRecoveryPolicy.Owner] = [:]
    private var clientRecoveryTask: Task<Void, Never>?
    private var automaticHandoffRefused = false
    private var quitScheduled = false
    private static let clientRecoveryBootKey = "menuBarClientRecoveryBoot.v1"
    private var actualGroups: [String: ItemVisibility] = [:]
    private var lastKnownObservedGroups = ObservedItemGroupHistory()
    private var workTask: Task<Void, Never>?
    private var visibilityDiagnosticTask: Task<Void, Never>?
    private var visibilityDiagnosticSequence = 0
    private var visibilityDiagnosticsStopped = false
    private var lastPermissionCheck = 0.0
    private var anchorScanSequence = 0
    private var screenLayoutGeneration = 0
    private var screenLayoutRecoveryScheduled = false
    private var screenLayoutRecoveryDue: TimeInterval?
    private var screenLayoutRecoveryAttempt = 0
    private enum LayoutRecoveryPhase { case waiting, preserving, released }
    private var layoutRecoveryPhase: LayoutRecoveryPhase = .waiting
    private var deferredLayoutReassertion = false
    private static let screenLayoutRecoveryRetryDelays: [TimeInterval] = [2, 5, 12]
    private var screenLayoutAssessmentReassertionDue: TimeInterval?
    private var screenLayoutAssessmentReassertionAttempt = 0
    private static let screenLayoutAssessmentReassertionDelays: [TimeInterval] = [4, 8, 16]
    private var stopping = false
    private var arrangementSequence = 0
    private var beforeTemporaryRevealCollapsed: Bool?
    private var usesNativeAlwaysSection = false
    private let iconCapture = MenuBarIconCapture()
    private var iconPanel: HiddenItemsPanelController?
    private let controlRouter = PanelControlRouter()
    private var panelTask: Task<Void, Never>?
    private var panelIncludesAlwaysHidden = false
    private var panelActivationTask: Task<Void, Never>?
    private struct InterruptedNativePanelRecovery {
        let id: String
        let identity: ObservedItemGroupHistory.Identity
    }
    private var interruptedNativePanelRecoveries: [NativeVisibilityTarget: InterruptedNativePanelRecovery] = [:]
    private struct PendingNativePresentationRecovery {
        let id: String
        let identity: ObservedItemGroupHistory.Identity
        let target: NativeVisibilityTarget
        let baseline: MenuBarPresentationBaseline
        let warning: LocalizedMessage
        let sessionGeneration: Int
        let layoutGeneration: Int
        var startedAt: TimeInterval
        var nextCheck: Int
        var closedReadings: Int
    }
    private static let pendingNativePresentationDelays: [TimeInterval] = [1, 2, 5, 10, 20, 40]
    private var pendingNativePresentationRecovery: PendingNativePresentationRecovery?
    private var pendingNativePresentationRecoveryTask: Task<Void, Never>?
    private enum PendingPanelActionKind { case nativeItem(useNativeAction: Bool), application }
    private struct PendingPanelAction {
        let id: String
        let identity: ObservedItemGroupHistory.Identity
        let kind: PendingPanelActionKind
        let sessionGeneration: Int
    }
    private var pendingPanelAction: PendingPanelAction?
    private var trayPlacementTask: Task<Void, Never>?
    private var trayReconnectGeneration = 0
    private var panelIsPreparingNativeAction = false
    private var trayConnectionAttempts: [String: ObservedItemGroupHistory.Identity] = [:]
    private var trayDiscoveryNeeded = false { didSet { rescheduleMaintenanceTimer() } }
    private var passiveIconCaptureTask: Task<Void, Never>?
    private var passiveIconCaptureID: UUID?
    private var passiveCaptureSchedule = PassiveIconCaptureSchedule()
    private var passiveOverflowRebindAttempts = 0
    private var lastPassiveOverflowRebind = -Double.infinity
    private var passiveOverflowRebindNeedsRetry = false
    private var preparingToTerminate = false { didSet { rescheduleMaintenanceTimer() } }
    var isPanelItemOperationRunning: Bool { panelActivationTask != nil }
    var panelInteractionBusy: Bool {
        isRecoveringPositions || isApplying || isRefreshing || isArranging || isActivatingPanelItem || preparingToTerminate
    }
    var panelItemActionsDisabled: Bool { panelInteractionBusy && !isResumingPanelRecovery }
    var panelRecoveryProgress: LocalizedMessage? {
        if positionRecoveryMessage != nil { return nil }
        if pendingPanelItemID != nil { return LocalizedMessage("正在恢复图标，完成后将打开所选图标…") }
        if isResumingPanelRecovery || !interruptedNativePanelRecoveries.isEmpty {
            return LocalizedMessage("正在恢复锁屏前的图标…")
        }
        return nil
    }
    var panelItems: [ManagedItemRow] {
        presentationRows(from: items.filter { item in
            item.isAvailable && item.canMove && TrayPlacementPolicy.includesInPanel(
                group: trayPlacementGroup(id: item.id),
                verifiedGroup: actualGroups[item.id] ?? verifiedPositionGroups[item.id],
                includeAlwaysHidden: panelIncludesAlwaysHidden)
        })
    }

    /// One row per native application switch or exact system module, while
    /// retaining every underlying source in `items` for independent validation.
    var managementItems: [ManagedItemRow] {
        presentationRows(from: items.filter(\.isAvailable))
    }

    private func presentationRows(from sources: [ManagedItemRow]) -> [ManagedItemRow] {
        guard usesNativeVisibility, !isArranging else { return sources }
        var groups: [[ManagedItemRow]] = []
        var indexes: [String: Int] = [:]
        for item in sources {
            if let index = indexes[item.presentationID] { groups[index].append(item) }
            else { indexes[item.presentationID] = groups.count; groups.append([item]) }
        }
        return groups.map { members in
            @MainActor func rank(_ item: ManagedItemRow) -> Int {
                if activePanelItemID == item.id { return 0 }
                if trayPlacementQueue.activeRequests.contains(where: { $0.id == item.id }) || trayPlacementQueue.pendingIDs.contains(item.id) { return 1 }
                if trayPlacementNeedsOwnershipRepair(id: item.id) { return 2 }
                if trayPlacementFailure(id: item.id) != nil || trayItemErrors[item.id] != nil { return 3 }
                if item.isPending { return 4 }
                if actualGroups[item.id] != nil { return 5 }
                if snapshots.first(where: { $0.id == item.id })?.hasReliableGeometry == true { return 6 }
                return 7
            }
            let selected = members.sorted {
                let left = rank($0), right = rank($1)
                return left != right ? left < right : $0.id < $1.id
            }[0]
            let name: String
            if case .application? = selected.presentationIdentity, !selected.ownerName.isEmpty { name = selected.ownerName }
            else { name = selected.name }
            return ManagedItemRow(id: selected.id, name: name, ownerName: selected.ownerName,
                bundleIdentifier: selected.bundleIdentifier, icon: selected.icon, group: selected.group,
                isAvailable: true, canMove: members.allSatisfy(\.canMove),
                detail: Array(Set(members.map(\.detail).filter { !$0.isEmpty })).sorted { $0.sourceText < $1.sourceText }.joined(separator: " · "),
                isPending: members.contains(where: \.isPending), presentationIdentity: selected.presentationIdentity,
                sourceIDs: members.map(\.id).sorted(), hasMixedGroups: Set(members.map { trayPlacementGroup(id: $0.id) }).count > 1,
                isAwaitingDiscovery: members.contains(where: \.isAwaitingDiscovery))
        }
    }

    func trayPlacementIsPending(id: String) -> Bool {
        if trayPlacementQueue.desiredGroup(id: id) != nil || (isApplying && trayReconnectIDs.contains(id)) { return true }
        guard usesNativeVisibility, let bundle = itemsByID[id]?.bundleIdentifier,
              nativeTrayChoices.group(bundle: bundle) != nil else { return false }
        let queuedIDs = Set(trayPlacementQueue.pendingIDs + trayPlacementQueue.activeRequests.map(\.id))
        return items.contains { queuedIDs.contains($0.id) && $0.bundleIdentifier == bundle }
    }

    func trayPlacementGroup(id: String) -> ItemVisibility {
        // Native application choices own every current sibling, including one
        // whose earlier immutable request is still finishing.
        if usesNativeVisibility, let bundle = itemsByID[id]?.bundleIdentifier,
           let group = nativeTrayChoices.group(bundle: bundle) { return group }
        return trayPlacementQueue.desiredGroup(id: id) ??
            itemsByID[id]?.group ?? rules.rule(for: id)?.visibility ?? .visible
    }

    func trayPlacementIsInTray(id: String) -> Bool { trayPlacementGroup(id: id) != .visible }

    func trayPlacementFailure(id: String) -> LocalizedMessage? { trayPlacementErrors[id] ?? itemApplicationIssues[id] }

    func trayDiscoveryConnectionFailed(id: String) -> Bool {
        guard let item = itemsByID[id], item.isAwaitingDiscovery,
              let bundle = item.bundleIdentifier else { return false }
        return disabledDiscoveryOwners[bundle] != nil
    }

    func trayItemNeedsAttention(_ item: ManagedItemRow) -> Bool {
        trayDiscoveryConnectionFailed(id: item.id) ||
            (item.canMove && (item.isPending || trayPlacementFailure(id: item.id) != nil))
    }

    var canReconnectMenuBarClient: Bool {
        !isReconnectingMenuBarClient && trayPlacementSelectionAllowed && clientRecoveryIsSafe(userInitiated: true)
    }

    func isCheckingMenuBarClient(id: String) -> Bool {
        guard let reconnectingOwner, let bundle = itemsByID[id]?.bundleIdentifier else { return false }
        return disabledDiscoveryOwners[bundle] == reconnectingOwner
    }

    func reconnectMenuBarClient(id: String) {
        guard canReconnectMenuBarClient, let bundle = itemsByID[id]?.bundleIdentifier,
              let owner = disabledDiscoveryOwners[bundle] else { return }
        startMenuBarClientRecovery(owner: owner, userInitiated: true)
    }

    func trayPlacementMessage(id: String) -> LocalizedMessage? {
        if let error = trayPlacementFailure(id: id) { return error }
        if itemsByID[id]?.isPending == true && !trayPlacementIsPending(id: id) {
            return LocalizedMessage("此图标尚未连接到当前托盘，点击重试即可重新确认。")
        }
        return nil
    }

    /// Changing a choice may supersede work in flight. Recovery and requested
    /// cancellation must complete before accepting another operation.
    var trayPlacementBlockedReason: LocalizedMessage? {
        if stopping || preparingToTerminate { return LocalizedMessage("正在退出，暂时无法更改分类。") }
        if !desktopSessionAvailable { return LocalizedMessage("桌面暂不可用，解锁后会刷新并补偿。") }
        if !interruptedNativePanelRecoveries.isEmpty { return LocalizedMessage("正在恢复锁屏前打开的图标，请稍候。") }
        if isRecoveringPositions || positionRecoveryMessage != nil || (usesNativeVisibility && needsLegacyPositionRecovery) {
            return LocalizedMessage("请先完成图标恢复，再应用分类。")
        }
        if operationCancellationRequested { return LocalizedMessage("正在停止并恢复，请稍候。") }
        if isArranging { return LocalizedMessage("请先结束手动整理。") }
        if !accessibilityGranted { return LocalizedMessage("请先授权辅助功能，再更改图标分类。") }
        if let environmentIssue { return environmentIssue }
        if usesNativeVisibility, let nativeChoicesLoadIssue { return nativeChoicesLoadIssue }
        return nil
    }

    var trayPlacementSelectionAllowed: Bool { trayPlacementBlockedReason == nil }
    var trayPlacementBatchActionsAllowed: Bool {
        trayPlacementSelectionAllowed && !panelInteractionBusy && trayPlacementTask == nil
    }

    private var trayPlacementCandidates: [TrayPlacementPolicy.Candidate] {
        let counts = Dictionary(grouping: snapshots, by: \.id).mapValues(\.count)
        return items.map { row in
            TrayPlacementPolicy.Candidate(id: row.id, group: trayPlacementGroup(id: row.id),
                isAvailable: row.isAvailable, canMove: row.canMove,
                hasUniqueIdentity: isUIPreview || counts[row.id] == 1,
                isPending: row.isPending, hasFailure: trayPlacementFailure(id: row.id) != nil,
                needsIdentification: trayPlacementNeedsIdentification(id: row.id),
                needsOwnershipRepair: trayPlacementNeedsOwnershipRepair(id: row.id),
                isQueued: trayPlacementIsPending(id: row.id))
        }
    }

    var trayPendingApplicationCount: Int {
        trayPlacementPresentationCount(TrayPlacementPolicy.candidates(trayPlacementCandidates, for: .applyPending))
    }
    var trayRetryCount: Int {
        trayPlacementPresentationCount(TrayPlacementPolicy.candidates(trayPlacementCandidates, for: .retryFailed))
    }
    var trayPlacementOutstandingCount: Int {
        trayPlacementPresentationCount(trayPlacementCandidates.filter(\.isOutstanding)) +
            managementItems.filter { trayDiscoveryConnectionFailed(id: $0.id) }.count
    }

    private func trayPlacementPresentationCount(_ candidates: [TrayPlacementPolicy.Candidate]) -> Int {
        guard usesNativeVisibility, !isArranging else { return candidates.count }
        return Set(candidates.map { itemsByID[$0.id]?.presentationID ?? $0.id }).count
    }

    func applyPendingTrayPlacements() {
        if isUIPreview { previewApplyPending(retryOnly: false); return }
        enqueueTrayPlacements(action: .applyPending)
    }

    /// Saved intent already exists. Background verification must not create a
    /// new persistent draft merely because the desktop became unavailable.
    private func applyAutomaticPendingTrayPlacements() {
        guard ensureDesktopSessionAvailable(), trayPlacementBatchActionsAllowed else { return }
        for candidate in TrayPlacementPolicy.candidates(trayPlacementCandidates, for: .applyPending) {
            trayPlacementQueue.enqueue(id: candidate.id, group: candidate.group)
        }
        drainTrayPlacements()
    }

    func retryFailedTrayPlacements() {
        if isUIPreview { previewApplyPending(retryOnly: true); return }
        enqueueTrayPlacements(action: .retryFailed)
    }

    private func enqueueTrayPlacements(action: TrayPlacementPolicy.Action) {
        guard trayPlacementBatchActionsAllowed else { return }
        let candidates = TrayPlacementPolicy.candidates(trayPlacementCandidates, for: action)
        // The same request path preserves exact groups, persistence checks and
        // FIFO serialization. A confirmed sibling is skipped when claimed.
        for candidate in candidates {
            requestTrayPlacement(id: candidate.id, group: candidate.group)
        }
    }

    func openTraySettings() {
        closeIconPanel()
        onShowSettings?()
    }

    func trayPlacementNeedsOwnershipRepair(id: String) -> Bool { trayOwnershipConflictIDs.contains(id) }

    func trayPlacementRetryTitle(id: String) -> LocalizedMessage {
        if trayPlacementNeedsOwnershipRepair(id: id) { return LocalizedMessage("重新检查") }
        return trayPlacementNeedsIdentification(id: id) ? LocalizedMessage("识别并连接") : LocalizedMessage("重试")
    }

    func trayPlacementNeedsIdentification(id: String) -> Bool { itemsNeedingPositionKeyResolution.contains(id) }

    func retryTrayPlacement(id: String) {
        requestTrayPlacement(id: id, group: trayPlacementGroup(id: id), resolveAmbiguousKey: true)
    }

    /// User intent is saved immediately; only the newest intent for a source
    /// enters the serial native mutation path. Displaying the tray never waits
    /// for this queue, and stale completion cannot consume a newer choice.
    func requestTrayPlacement(id: String, inTray: Bool, resolveAmbiguousKey: Bool = false) {
        let group: ItemVisibility = inTray
            ? (trayPlacementGroup(id: id) == .alwaysHidden ? .alwaysHidden : .collapsible) : .visible
        requestTrayPlacement(id: id, group: group, resolveAmbiguousKey: resolveAmbiguousKey)
    }

    func requestTrayPlacement(id: String, group: ItemVisibility, resolveAmbiguousKey: Bool = false) {
        if isUIPreview { previewSetGroup(id: id, group: group); return }
        guard ensureDesktopSessionAvailable(), trayPlacementSelectionAllowed,
              let row = items.first(where: { $0.id == id && $0.canMove && $0.isAvailable }),
              snapshots.filter({ $0.id == id }).count == 1 else { return }
        var updatedChoices = nativeTrayChoices
        let observedBundles: Set<String> = switch row.presentationIdentity {
        case .application(let bundle) where bundle == row.bundleIdentifier:
            [bundle]
        default:
            []
        }
        let sharesApplicationSwitch = usesNativeVisibility && row.bundleIdentifier.map {
            updatedChoices.set(bundle: $0, group: group,
                excluding: Set([Bundle.main.bundleIdentifier].compactMap { $0 }),
                observedBundles: observedBundles)
        } == true
        let counts = Dictionary(grouping: snapshots, by: \.id).mapValues(\.count)
        let affected = sharesApplicationSwitch ? items.filter {
            $0.isAvailable && $0.canMove && $0.bundleIdentifier == row.bundleIdentifier && counts[$0.id] == 1
        } : [row]
        do {
            // Prepare sibling drafts atomically. An unbound old session record
            // rejects the request without changing the application-wide choice.
            let updatedDrafts = try TrayPlacementPolicy.replacingDrafts(in: pendingDrafts,
                targets: affected.map {
                    TrayPlacementPolicy.DraftTarget(rule: ItemRule(id: $0.id, name: $0.name,
                        bundleIdentifier: $0.bundleIdentifier, visibility: group),
                        identity: draftSessionIdentity(for: $0.id))
                }, group: group)
            try saveTrayIntent(drafts: updatedDrafts, nativeChoices: sharesApplicationSwitch ? updatedChoices : nil)
        } catch PendingDraftStore.StoreError.targetHasDraft {
            trayPlacementErrors[id] = LocalizedMessage("此应用有尚未关联的旧草稿，请先在离线草稿中明确关联或删除后重试。")
            return
        } catch {
            trayPlacementErrors[id] = LocalizedMessage("当前图标身份无法确认，选择未执行。请重新检测后再试。")
            return
        }
        for sibling in affected {
            trayPlacementErrors.removeValue(forKey: sibling.id)
            itemApplicationIssues.removeValue(forKey: sibling.id)
            if let identity = draftSessionIdentity(for: sibling.id) { trayConnectionAttempts[sibling.id] = identity }
        }
        // Keep this item's FIFO position while removing obsolete queued choices
        // for other icons controlled by the same native application switch.
        trayPlacementQueue.removePending(ids: Set(affected.map(\.id)).subtracting([id]))
        trayPlacementQueue.enqueue(id: id, group: group, resolveAmbiguousKey: resolveAmbiguousKey)
        rebuildRows()
        drainTrayPlacements()
    }

    private func drainTrayPlacements() {
        guard ensureDesktopSessionAvailable(), trayPlacementTask == nil else { return }
        trayPlacementTask = Task { [weak self] in
            guard let self else { return }
            defer { self.trayPlacementTask = nil }
            while !Task.isCancelled && !self.stopping && !self.preparingToTerminate {
                guard self.ensureDesktopSessionAvailable() else { return }
                if let blocked = self.trayPlacementBlockedReason {
                    for id in self.trayPlacementQueue.pendingIDs { self.trayPlacementErrors[id] = blocked }
                    self.trayPlacementQueue.cancelAllPending()
                    return
                }
                // Read-only discovery and an open native menu may finish
                // before the next mutation. No extra AX operation is launched.
                if self.panelInteractionBusy {
                    try? await Task.sleep(for: .milliseconds(80))
                    continue
                }
                let sessionGeneration = self.desktopSessionGeneration
                let requests = self.usesNativeVisibility ? self.trayPlacementQueue.claimNextBatch()
                    : self.trayPlacementQueue.claimNext().map { [$0] } ?? []
                guard !requests.isEmpty else { return }
                var batchGroups: [String: ItemVisibility] = [:]
                var rows: [String: ManagedItemRow] = [:]
                for request in requests {
                    guard let row = self.items.first(where: { $0.id == request.id && $0.isAvailable && $0.canMove }),
                          self.snapshots.filter({ $0.id == request.id }).count == 1,
                          self.trayPlacementGroup(id: request.id) == request.group else { continue }
                    rows[request.id] = row
                    var ids: Set<String> = [request.id]
                    if self.usesNativeVisibility, let bundle = row.bundleIdentifier,
                       self.nativeTrayChoices.group(bundle: bundle) != nil {
                        let counts = Dictionary(grouping: self.snapshots, by: \.id).mapValues(\.count)
                        ids.formUnion(self.items.filter {
                            $0.isAvailable && $0.canMove && $0.bundleIdentifier == bundle && counts[$0.id] == 1
                        }.map(\.id))
                    }
                    if ids.allSatisfy({ self.rules.rule(for: $0)?.visibility == request.group && self.actualGroups[$0] == request.group }) {
                        for confirmedRow in self.items where ids.contains(confirmedRow.id) {
                            self.pendingDrafts.removeVerified(ItemRule(id: confirmedRow.id, name: confirmedRow.name,
                                bundleIdentifier: confirmedRow.bundleIdentifier, visibility: request.group),
                                sessionIdentity: self.draftSessionIdentity(for: confirmedRow.id),
                                nativeChoices: self.usesNativeVisibility ? self.nativeTrayChoices : nil)
                            self.trayPlacementErrors.removeValue(forKey: confirmedRow.id)
                            self.itemApplicationIssues.removeValue(forKey: confirmedRow.id)
                        }
                        self.persistDrafts()
                        if self.usesNativeVisibility, let bundle = row.bundleIdentifier {
                            self.consumeConfirmedNativeApplicationDrafts(bundle: bundle, group: request.group)
                        }
                    } else {
                        for id in ids { batchGroups[id] = request.group }
                    }
                }
                if !batchGroups.isEmpty {
                    self.applyItemRules(requestedItemIDs: Set(batchGroups.keys), preservePanel: true,
                        resolveAmbiguousKeyFor: requests.first(where: \.resolveAmbiguousKey)?.id,
                        requestedGroups: batchGroups)
                    if self.isApplying { await self.workTask?.value }
                }
                for request in requests {
                    guard let row = rows[request.id] else {
                        _ = self.trayPlacementQueue.finish(token: request.token)
                        continue
                    }
                    let confirmed: Bool
                    let applicationGroup = self.usesNativeVisibility ? row.bundleIdentifier.flatMap {
                        self.nativeTrayChoices.group(bundle: $0)
                    } : nil
                    if applicationGroup != nil, let bundle = row.bundleIdentifier {
                        let current = self.items.filter { $0.isAvailable && $0.canMove && $0.bundleIdentifier == bundle }
                        if current.isEmpty,
                           (self.usesNativeAssessment ||
                            self.testingEnvironment?.nativeAssessmentAuthoritative == true),
                           self.nativeTrayChoices.group(bundle: bundle) == request.group,
                           self.itemApplicationIssues[request.id] == nil {
                            // A successful application-level assessment can
                            // remove every status item from the AX inventory.
                            // The saved bundle choice is sufficient after the
                            // operation already confirmed the live owner.
                            confirmed = true
                        } else {
                            confirmed = !current.isEmpty && current.allSatisfy {
                                self.rules.rule(for: $0.id)?.visibility == request.group && self.actualGroups[$0.id] == request.group &&
                                    self.draftSessionIdentity(for: $0.id).map { self.ownerIsCurrent($0) } == true
                            }
                        }
                    } else {
                        confirmed = self.rules.rule(for: request.id)?.visibility == request.group && self.actualGroups[request.id] == request.group
                    }
                    _ = self.trayPlacementQueue.finish(token: request.token)
                    if sessionGeneration == self.desktopSessionGeneration && self.desktopSessionAvailable &&
                        self.trayPlacementQueue.desiredGroup(id: request.id) == nil &&
                        (applicationGroup ?? self.trayPlacementGroup(id: request.id)) == request.group {
                        if confirmed {
                            self.trayPlacementErrors.removeValue(forKey: request.id)
                            self.trayItemErrors.removeValue(forKey: request.id)
                        } else {
                            self.trayPlacementErrors[request.id] = self.itemApplicationIssues[request.id] ??
                                self.positionRecoveryMessage ?? self.managementError ??
                                LocalizedMessage("未能确认此图标的显示位置。原选择已保留，可重试。")
                        }
                    }
                }
                self.rebuildRows()
            }
        }
    }

    /// Reconnect saved intent once per process lifetime or after a previously
    /// confirmed icon disappears. Refresh never restarts rejected work.
    private func reconnectDiscoveredTrayItems() {
        guard ensureDesktopSessionAvailable(), !sessionResumePending,
              !nativeStartupRecoveryScheduled,
              usesIndependentTray, hasCompletedSetup, !panelInteractionBusy, trayPlacementTask == nil,
              accessibilityGranted, (usesNativeVisibility ? nativeVisibilityAccessAvailable : menuBarPositionAccessAvailable), positionRecoveryMessage == nil,
              !stopping, !preparingToTerminate else { return }
        let ids = items.compactMap { row -> String? in
            guard row.isAvailable, row.canMove, row.isPending,
                  let identity = draftSessionIdentity(for: row.id),
                  trayConnectionAttempts[row.id] != identity else { return nil }
            trayConnectionAttempts[row.id] = identity
            return row.id
        }
        guard !ids.isEmpty else { return }
        trayReconnectIDs = Set(ids)
        Self.diagnosticLogger.notice("tray reconnectStarted=true items=\(ids.count)")
        applyItemRules(requestedItemIDs: Set(ids), preservePanel: true)
        let reconnectTask = workTask
        trayReconnectGeneration += 1
        let generation = trayReconnectGeneration
        Task { [weak self] in
            await reconnectTask?.value
            guard let self, self.trayReconnectGeneration == generation else { return }
            self.trayReconnectIDs = []
        }
    }
    var permissionSettingsName: LocalizedMessage { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? LocalizedMessage("设备控制和数据访问") : LocalizedMessage("辅助功能") }
    var applicationPath: String { Bundle.main.bundleURL.path }
    var hasAlwaysHiddenItems: Bool { usesNativeAlwaysSection || rules.rules.values.contains { $0.visibility == .alwaysHidden } }
    var operationStartedAt: Date? { operationState.active?.startedAt }
    var operationElapsedSeconds: TimeInterval { operationState.elapsed(uptime: ProcessInfo.processInfo.systemUptime) }
    var operationCancellationRequested: Bool { operationState.active?.cancellationRequested == true }
    var canCancelCurrentOperation: Bool {
        operationState.active != nil && !operationCancellationRequested && !preparingToTerminate && !isRecoveringPositions
    }
    var explicitDraftCount: Int { items.filter { $0.isPending && rowDraftIDs[$0.id] != nil }.count }
    var savedRulesNeedingVerificationCount: Int { items.filter { $0.isPending && rowDraftIDs[$0.id] == nil }.count }
    private var operationDeadline: TimeInterval? { operationState.active?.deadline }

    private func beginOperation(kind: ManagementOperationKind, itemCount: Int = 0) -> UUID {
        operationDesktopSessionGeneration = desktopSessionGeneration
        let token = operationState.begin(kind: kind, itemCount: itemCount,
            at: Date(), uptime: ProcessInfo.processInfo.systemUptime)
        Self.diagnosticLogger.notice("managementOperation started kind=\(String(describing: kind), privacy: .public) items=\(itemCount)")
        return token
    }

    private func finishOperation(token: UUID) {
        guard let active = operationState.active, active.id == token else { return }
        let elapsed = operationState.elapsed(uptime: ProcessInfo.processInfo.systemUptime)
        Self.diagnosticLogger.notice("managementOperation finished kind=\(String(describing: active.kind), privacy: .public) elapsed=\(elapsed) cancelled=\(active.cancellationRequested) failed=\(self.managementError != nil) recoveryPending=\(self.positionRecoveryMessage != nil)")
        operationState.finish(token: token)
    }

    private func checkOperationDeadline(budget: ManagementOperationBudget = .foreground) throws {
        try Task.checkCancellation()
        if budget == .foreground {
            guard ensureDesktopSessionAvailable(), !operationInterruptedBySessionChange else { throw CancellationError() }
        }
        if budget == .foreground, operationState.hasExpired(uptime: ProcessInfo.processInfo.systemUptime) {
            throw MenuTidyManagementError.operationTimedOut
        }
    }

    private func awaitPassiveCaptureBeforeOperation() async throws {
        cancelPassiveIconCapture()
        let now = ProcessInfo.processInfo.systemUptime
        let deadline = operationState.active?.deadline ?? now + 5
        while passiveIconCaptureTask != nil {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw MenuTidyManagementError.operationTimedOut
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try checkOperationDeadline()
    }

    func cancelCurrentOperation() {
        guard canCancelCurrentOperation, operationState.requestCancellation() else { return }
        trayPlacementQueue.cancelAllPending()
        managementMessage = LocalizedMessage("正在停止本次操作并完成必要的位置恢复…")
        // Keep the operation and busy gates until its awaited cleanup returns.
        // A detached cancellation message could reach the AX actor after the
        // next operation starts, so cancellation travels with the owning Task.
        workTask?.cancel()
    }

    convenience init() {
        self.init(defaults: nil, testingEnvironment: nil)
    }

    #if DEBUG
    convenience init(testing environment: MenuTidyTestEnvironment, defaults: UserDefaults) {
        self.init(defaults: defaults, testingEnvironment: environment)
    }

    func waitForTestingOperations() async {
        await workTask?.value
        await clientRecoveryTask?.value
        await trayPlacementTask?.value
        await panelActivationTask?.value
        await workTask?.value
        await pendingNativePresentationRecoveryTask?.value
        await workTask?.value
    }

    func setDesktopSessionAvailableForTesting(_ available: Bool) {
        precondition(testingEnvironment != nil)
        testingEnvironment?.desktopSessionAvailable = available
        desktopSessionAvailabilityChanged(available)
    }
    #endif

    private init(defaults suppliedDefaults: UserDefaults?, testingEnvironment: MenuTidyTestEnvironment?) {
        self.testingEnvironment = testingEnvironment
        defaults = suppliedDefaults ?? (CommandLine.arguments.contains("--preview-ui")
            ? MenuTidyModel.defaults(suiteName: "dev.hdh.MenuTidy.preview.\(UUID().uuidString)")
            : (CommandLine.arguments.contains("--demo-items")
                ? MenuTidyModel.defaults(suiteName: "dev.hdh.MenuTidy.demo")
                : .standard))
        defaults.register(defaults: ["autoCollapse": false, "autoCollapseDelay": 15.0, "startCollapsed": false,
            "startupApplyPending": true, "periodicApplyPending": true,
            "periodicApplyPendingInterval": PendingApplicationInterval.defaultValue, "shortcutEnabled": true])
        autoCollapseEnabled = defaults.bool(forKey: "autoCollapse")
        autoCollapseDelay = AutoCollapsePolicy(delay: defaults.double(forKey: "autoCollapseDelay")).delay
        startCollapsed = defaults.bool(forKey: "startCollapsed")
        startupApplyPendingEnabled = defaults.bool(forKey: "startupApplyPending")
        periodicApplyPendingEnabled = defaults.bool(forKey: "periodicApplyPending")
        periodicApplyPendingInterval = PendingApplicationInterval.validated(defaults.double(forKey: "periodicApplyPendingInterval"))
        shortcutEnabled = defaults.bool(forKey: "shortcutEnabled")
        hasCompletedSetup = defaults.bool(forKey: "hasCompletedSetup")
        if isUIPreview {
            configureUIPreview()
            return
        }
        usesNativeAlwaysSection = defaults.bool(forKey: "usesNativeAlwaysSection")
        if let data = defaults.data(forKey: "itemRules.v1") {
            do { rules = try JSONDecoder().decode(ItemRuleBook.self, from: data) }
            catch {
                defaults.set(data, forKey: "itemRules.unreadableBackup")
                managementError = LocalizedMessage("已保存的分类无法读取，原始设置已备份。请刷新图标后重新分类。")
            }
        }
        if let data = defaults.data(forKey: "nativeTrayChoices.v1") {
            do { nativeTrayChoices = try JSONDecoder().decode(NativeTrayChoices.self, from: data) }
            catch {
                defaults.set(data, forKey: "nativeTrayChoices.unreadableBackup")
                nativeChoicesLoadIssue = LocalizedMessage("托盘分类记录无法读取，原始数据已保留并备份。已停止自动隐藏，请先检查分类记录。")
                managementError = nativeChoicesLoadIssue
            }
        }
        drafts = rules
        if let data = defaults.data(forKey: "itemDrafts.v1") {
            do { pendingDrafts = try JSONDecoder().decode(PendingDraftStore.self, from: data) }
            catch {
                defaults.set(data, forKey: "itemDrafts.unreadableBackup")
                draftPersistenceIssue = LocalizedMessage("待应用草稿无法读取，原始数据已备份；已应用规则不受影响。")
            }
        }
        if nativeChoicesLoadIssue == nil && draftPersistenceIssue == nil {
            nativeTrayChoices = NativeTrayIntentPolicy.migratingSaved(saved: rules,
                drafts: pendingDrafts.records.map(\.rule), choices: nativeTrayChoices,
                excluding: Set([Bundle.main.bundleIdentifier].compactMap { $0 }))
            if let encoded = try? JSONEncoder().encode(nativeTrayChoices) {
                defaults.set(encoded, forKey: "nativeTrayChoices.v1")
            }
        }
        if let testingEnvironment {
            accessibilityGranted = testingEnvironment.accessibilityGranted
            screenCaptureGranted = testingEnvironment.screenCaptureGranted
            nativeVisibilityAccessAvailable = true
            snapshots = testingEnvironment.snapshots
            lastAutoCollapseCheck = testingEnvironment.uptime
            lastRecoveryCheck = testingEnvironment.uptime
            lastInteraction = testingEnvironment.uptime
            desktopSessionAvailable = testingEnvironment.desktopSessionAvailable
            sessionResumePending = !desktopSessionAvailable
            started = true
            rebuildRows()
            scheduleNativeStartupRecoveryIfNeeded()
            if needsLaunchRestoreWithoutAccessibility { recoverNativeVisibilityAndRefresh(afterLaunch: true) }
            if let delay = testingEnvironment.loginDiscoveryDelay { deferLoginDiscovery(by: delay) }
            scheduleStartupPendingApplication()
            schedulePeriodicPendingApplication()
            return
        }
        accessibilityGranted = AXIsProcessTrusted()
        screenCaptureGranted = CGPreflightScreenCaptureAccess()
        positionLayoutRecoveryNeeded = defaults.bool(forKey: "positionLayoutReviewNeeded.v1")
        pendingPositionRecoveries = positionStore.pendingTransactions
        if !pendingPositionRecoveries.isEmpty || positionLayoutRecoveryNeeded {
            positionRecoveryMessage = LocalizedMessage("上次排序有未结束的恢复记录。可重试恢复原位置，或保留当前布局后重新分类。")
        } else if let issue = positionStore.recoveryJournalIssue ?? positionStore.hiddenLedgerRecoveryIssue {
            positionRecoveryMessage = issue
        }
        recheckMenuBarPositionAccess()
        recheckNativeVisibilityAccess()
        if usesNativeVisibility, let issue = nativeRecoveryIssue { positionRecoveryMessage = issue }
        rebuildRows()
    }

    func start() {
        guard !started, !isUIPreview, testingEnvironment == nil else { return }
        started = true
        let initialOwners = currentRunningApplicationOwners(includeUnresolved: true)
        noteRunningApplications(initialOwners)
        desktopSessionMonitor.onChange = { [weak self] available in self?.desktopSessionAvailabilityChanged(available) }
        desktopSessionMonitor.start()
        let startupRead = beginStartupInventory(owners: initialOwners)
        controlRouter.start(model: self)
        statusBar = StatusBarController(model: self, demoMode: demoMode)
        shortcut.onPress = { [weak self] in self?.toggleVisibility() }
        configureShortcut()
        refreshLoginStatus()
        refreshEnvironment()
        scheduleNativeStartupRecoveryIfNeeded()
        if #available(macOS 27.3, *), usesNativeAssessment, hasCompletedSetup, !demoMode,
           let delay = MenuBarLoginDiscovery.initialDelay(owners: initialOwners,
               now: Date().timeIntervalSince1970, supportsTargetAccess: true) {
            deferLoginDiscovery(by: delay)
        }
        // Recover our own exact preference writes even if AX was revoked
        // while this application was stopped. Recovery never needs AX input.
        if needsLegacyPositionRecovery {
            let recoveryGeneration = beginPositionRecovery()
            workTask = Task {
                defer { finishPositionRecovery(recoveryGeneration) }
                do {
                    for transaction in positionStore.pendingTransactions {
                        let restored = try positionStore.rollback(transaction)
                        try await statusBar?.refreshPreferredPositions()
                        guard restored.isComplete else { throw MenuBarAccessError.rejected }
                    }
                    let pending = try positionStore.recoverPendingHiddenWrites()
                    try await completeHiddenLayoutRefresh(pending.requiresLayoutRefresh)
                    let restored = try positionStore.restoreAllHidden()
                    try await completeHiddenLayoutRefresh(restored.requiresLayoutRefresh)
                    guard pending.isComplete && restored.isComplete else { throw MenuBarAccessError.rejected }
                    finishPositionRecovery(recoveryGeneration)
                    if usesNativeVisibility { recoverNativeVisibilityAndRefresh(afterLaunch: true) }
                    else if accessibilityGranted { refreshMenuItems(collapseWhenFinished: startCollapsed && hasCompletedSetup) }
                } catch {
                    await refreshAfterHiddenFailure(error)
                    positionRecoveryMessage = LocalizedMessage("上次隐藏位置尚未恢复：\(error.localizedMessage)")
                }
            }
        } else if needsLaunchRestoreWithoutAccessibility ||
                    (usesNativeVisibility && hasManagedNativeTargets && !nativeStartupRecoveryScheduled) {
            recoverNativeVisibilityAndRefresh(afterLaunch: true)
        } else if accessibilityGranted && loginDiscoveryDue == nil {
            refreshMenuItems(collapseWhenFinished: startCollapsed && hasCompletedSetup && !demoMode,
                             startupRead: startupRead)
        }
        scheduleStartupPendingApplication()
        schedulePeriodicPendingApplication()
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.applicationIcons.removeAll()
                self?.onMemoryPressure?()
            }
        }
        pressure.resume()
        memoryPressureSource = pressure
        // Some accessory launches update runningApplications without sending a
        // didLaunch notification. Observe membership, not a periodic AX scan.
        runningApplicationsObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.started, !self.stopping else { return }
                self.noteRunningApplications(self.currentRunningApplicationOwners())
            }
        }
        // Close the gap between taking the baseline and installing KVO.
        noteRunningApplications(currentRunningApplicationOwners())
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated {
                    guard let self, self.started, !self.stopping else { return }
                    // Notifications and KVO often describe the same change.
                    // Use one lifetime diff, including an early launch that
                    // has not reached runningApplications yet.
                    var owners = self.currentRunningApplicationOwners()
                    if name == NSWorkspace.didLaunchApplicationNotification, let app,
                       !owners.contains(where: { $0.pid == app.processIdentifier }),
                       let epoch = MenuBarProcessIdentity.launchTime(for: app) {
                        owners.append(MenuBarOwner(pid: app.processIdentifier, bundleIdentifier: app.bundleIdentifier,
                            name: app.localizedName ?? "", launchTime: epoch))
                    }
                    self.noteRunningApplications(owners)
                }
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.requestPassiveCaptureAfterEvent()
                    self?.refreshNativeAssessmentIfNeeded(force: true)
                    self?.recoverVisibility()
                }
            })
        }
    }

    private var operationInterruptedBySessionChange: Bool {
        operationState.active != nil && operationDesktopSessionGeneration != desktopSessionGeneration
    }

    @discardableResult
    private func ensureDesktopSessionAvailable() -> Bool {
        if desktopSessionAvailable,
           !(testingEnvironment?.desktopSessionAvailable ?? desktopSessionMonitor.refreshAvailability()) {
            desktopSessionAvailabilityChanged(false)
        }
        return desktopSessionAvailable
    }

    private func requireDesktopSession(generation: Int) throws {
        guard ensureDesktopSessionAvailable(), generation == desktopSessionGeneration else { throw CancellationError() }
    }

    private func desktopSessionAvailabilityChanged(_ available: Bool) {
        guard started, !stopping, desktopSessionAvailable != available else { return }
        if preparingToTerminate {
            // Invalidate any pending handoff even if the user unlocks again
            // before cleanup completes. Cleanup retains exclusive ownership.
            desktopSessionGeneration += 1
            return
        }
        desktopSessionAvailable = available
        if usesNativeAssessment { nativeAssessmentStore.setSuspended(!available) }
        desktopSessionGeneration += 1
        sessionResumePending = true
        sessionResumeNeedsRefresh = true
        periodicPendingApplicationGeneration += 1
        periodicPendingApplicationDue = nil
        if !available {
            cancelPendingNativePresentationRecovery()
            cancelStartupReadiness()
            screenLayoutRecoveryDue = nil
            screenLayoutAssessmentReassertionDue = nil
            screenLayoutAssessmentReassertionAttempt = 0
        } else if screenLayoutRecoveryScheduled {
            screenLayoutRecoveryDue = maintenanceUptime + BackgroundMaintenanceSchedule.interactionInterval
        }
        startupPendingApplicationDue = nil
        startupPendingApplicationNeedsRefresh = true
        if available {
            let now = maintenanceUptime
            let delay = max(2, (loginDiscoveryDue ?? now) - now)
            sessionResumeDue = now + delay
            Self.diagnosticLogger.notice("desktopSession paused=false generation=\(self.desktopSessionGeneration) resumeDelaySeconds=\(delay)")
        } else {
            sessionResumeDue = nil
            cancelPassiveIconCapture()
            cancelVisibilityDiagnostics()
            workTask?.cancel()
            trayPlacementTask?.cancel()
            panelActivationTask?.cancel()
            trayPlacementQueue.cancelAllPending()
            closeIconPanel()
            Self.diagnosticLogger.notice("desktopSession paused=true generation=\(self.desktopSessionGeneration)")
        }
        rescheduleMaintenanceTimer()
    }

    private func runSessionResume(at now: TimeInterval) {
        guard let due = sessionResumeDue, now >= due, ensureDesktopSessionAvailable() else { return }
        // A tray waiting for its own interrupted reveal must not block that
        // recovery. Actual native menus and other management work still wait.
        if sessionResumeBusy {
            sessionResumeDue = now + BackgroundMaintenanceSchedule.interactionInterval
            return
        }
        refreshPermissions()
        if sessionResumeBusy {
            sessionResumeDue = now + BackgroundMaintenanceSchedule.interactionInterval
            return
        }
        guard accessibilityGranted else {
            finishSessionResumeRefresh(generation: desktopSessionGeneration, succeeded: false)
            return
        }
        if !sessionResumeNeedsRefresh {
            finishSessionResumeRefresh(generation: desktopSessionGeneration, succeeded: true)
            return
        }
        sessionResumeDue = nil
        trayDiscoveryNeeded = false
        isResumingPanelRecovery = !interruptedNativePanelRecoveries.isEmpty
        Self.diagnosticLogger.notice("desktopSession resumeRefresh=true generation=\(self.desktopSessionGeneration)")
        refreshMenuItems(sessionResumeGeneration: desktopSessionGeneration)
    }

    private func finishSessionResumeRefresh(generation: Int, succeeded: Bool) {
        guard generation == desktopSessionGeneration, desktopSessionAvailable,
              started, !stopping, !preparingToTerminate else { return }
        let shouldApply = hasCompletedSetup && (periodicApplyPendingEnabled ||
            (startupApplyPendingEnabled && !startupPendingApplicationFinished))
        if succeeded { sessionResumeNeedsRefresh = false }
        if !succeeded, !interruptedNativePanelRecoveries.isEmpty {
            positionRecoveryMessage = positionRecoveryMessage ??
                LocalizedMessage("锁屏后的图标恢复尚未完成，请在托盘设置中重试恢复图标。") +
                (managementError.map { "\n" + $0 } ?? "")
            panelError = positionRecoveryMessage
        }
        if succeeded, shouldApply, automaticPendingApplicationBusy {
            sessionResumeDue = maintenanceUptime + BackgroundMaintenanceSchedule.interactionInterval
            return
        }
        sessionResumePending = false
        sessionResumeDue = nil
        let continuing = succeeded && !nativeStartupRecoveryScheduled && canContinueNativeInventory()
        if continuing {
            Self.diagnosticLogger.notice("desktopSession preservedInventory=true")
        } else if succeeded {
            scheduleNativeStartupRecoveryIfNeeded()
        }
        if startupApplyPendingEnabled && !startupPendingApplicationFinished { finishStartupPendingApplication() }
        schedulePeriodicPendingApplication()
        if succeeded, shouldApply, trayPlacementSelectionAllowed {
            Self.diagnosticLogger.notice("desktopSession resumeApply=true generation=\(generation) items=\(self.trayPendingApplicationCount)")
            applyAutomaticPendingTrayPlacements()
        } else if continuing {
            reconnectDiscoveredTrayItems()
        }
        rescheduleMaintenanceTimer()
    }

    private var sessionResumeBusy: Bool {
        if !interruptedNativePanelRecoveries.isEmpty {
            return panelInteractionBusy || trayPlacementTask != nil || contextMenuVisible || temporarilyRevealingAll
        }
        return automaticPendingApplicationBusy
    }

    private var shouldMonitorAutoCollapse: Bool {
        desktopSessionAvailable && autoCollapseEnabled && (isPanelPresented || !isCollapsed) && !isArranging && hasCompletedSetup &&
            !(settingsVisible && !isPanelPresented) && !contextMenuVisible && !panelInteractionBusy &&
            !temporarilyRevealingAll
    }

    private func scheduleStartupPendingApplication() {
        if started, !stopping, !preparingToTerminate, !isUIPreview, !demoMode,
           desktopSessionAvailable, !sessionResumePending, hasCompletedSetup, startupApplyPendingEnabled, !startupPendingApplicationFinished {
            if startupPendingApplicationDue == nil {
                startupPendingApplicationDue = maintenanceUptime + 30
            }
        } else {
            startupPendingApplicationDue = nil
        }
        rescheduleMaintenanceTimer()
    }

    private func finishStartupPendingApplication() {
        startupPendingApplicationFinished = true
        startupPendingApplicationDue = nil
        if periodicPendingApplicationDue != nil {
            periodicPendingApplicationDue = maintenanceUptime + periodicApplyPendingInterval
        }
        rescheduleMaintenanceTimer()
    }

    private func runStartupPendingApplication(at now: TimeInterval) {
        guard ensureDesktopSessionAvailable() else { return }
        guard let due = startupPendingApplicationDue, now >= due else { return }
        guard startupApplyPendingEnabled, hasCompletedSetup else {
            finishStartupPendingApplication()
            return
        }
        // Wait for current work and explicit tray interactions to finish. This
        // postpones the one launch attempt; a failed batch never re-arms it.
        if panelInteractionBusy || trayPlacementTask != nil || isPanelPresented ||
            contextMenuVisible || temporarilyRevealingAll {
            startupPendingApplicationDue = now + BackgroundMaintenanceSchedule.interactionInterval
            return
        }
        refreshPermissions()
        refreshEnvironment()
        if panelInteractionBusy {
            startupPendingApplicationDue = now + BackgroundMaintenanceSchedule.interactionInterval
            return
        }
        guard trayPlacementSelectionAllowed else {
            Self.diagnosticLogger.notice("startupPendingApplication skipped=true blocked=true")
            finishStartupPendingApplication()
            return
        }
        if startupPendingApplicationNeedsRefresh {
            startupPendingApplicationDue = nil
            refreshMenuItems(applyStartupPendingWhenFinished: true)
        } else {
            let count = trayPendingApplicationCount
            finishStartupPendingApplication()
            Self.diagnosticLogger.notice("startupPendingApplication started=true items=\(count)")
            applyAutomaticPendingTrayPlacements()
        }
    }

    private func finishStartupPendingRefresh(succeeded: Bool, sessionGeneration: Int) {
        guard desktopSessionAvailable, sessionGeneration == desktopSessionGeneration else { return }
        guard succeeded, started, !stopping, !preparingToTerminate, startupApplyPendingEnabled else {
            finishStartupPendingApplication()
            return
        }
        startupPendingApplicationNeedsRefresh = false
        startupPendingApplicationDue = maintenanceUptime
        rescheduleMaintenanceTimer()
    }

    private func schedulePeriodicPendingApplication() {
        periodicPendingApplicationGeneration += 1
        periodicPendingApplicationDue = started && !stopping && !preparingToTerminate && !isUIPreview && !demoMode &&
            desktopSessionAvailable && !sessionResumePending && hasCompletedSetup && periodicApplyPendingEnabled
            ? maintenanceUptime + periodicApplyPendingInterval : nil
        rescheduleMaintenanceTimer()
    }

    private var automaticPendingApplicationBusy: Bool {
        panelInteractionBusy || trayPlacementTask != nil || isPanelPresented || contextMenuVisible || temporarilyRevealingAll
    }

    private func runPeriodicPendingApplication(at now: TimeInterval) {
        guard ensureDesktopSessionAvailable() else { return }
        guard let due = periodicPendingApplicationDue, now >= due else { return }
        guard periodicApplyPendingEnabled, hasCompletedSetup else { schedulePeriodicPendingApplication(); return }
        if automaticPendingApplicationBusy {
            periodicPendingApplicationDue = now + BackgroundMaintenanceSchedule.interactionInterval
            return
        }
        refreshPermissions()
        refreshEnvironment()
        guard !automaticPendingApplicationBusy, trayPlacementSelectionAllowed else {
            periodicPendingApplicationDue = now + periodicApplyPendingInterval
            return
        }
        periodicPendingApplicationDue = nil
        Self.diagnosticLogger.notice("periodicPendingApplication due=true intervalSeconds=\(self.periodicApplyPendingInterval) deadlineUptime=\(due) actualUptime=\(now)")
        refreshMenuItems(periodicPendingGeneration: periodicPendingApplicationGeneration)
    }

    private func finishPeriodicPendingRefresh(generation: Int, succeeded: Bool) {
        guard generation == periodicPendingApplicationGeneration, started, !stopping, !preparingToTerminate,
              desktopSessionAvailable, !operationInterruptedBySessionChange,
              periodicApplyPendingEnabled, hasCompletedSetup else { return }
        periodicPendingApplicationDue = maintenanceUptime + periodicApplyPendingInterval
        if succeeded {
            if automaticPendingApplicationBusy {
                periodicPendingApplicationDue = maintenanceUptime + BackgroundMaintenanceSchedule.interactionInterval
            } else if trayPlacementSelectionAllowed {
                Self.diagnosticLogger.notice("periodicPendingApplication started=true items=\(self.trayPendingApplicationCount)")
                applyAutomaticPendingTrayPlacements()
            }
        }
        rescheduleMaintenanceTimer()
    }

    // Once we have released an assessment, the recovery scan must get the
    // next idle slot. A stream of ordinary discovery scans can otherwise
    // leave every saved icon visible while one late source is being read.
    // At login the session hosts can still be invalidating per-client AX
    // decisions even though the generic trust check is already positive.
    // The assessment is active immediately. Batch workspace arrivals into
    // the first read without adding a polling timer or delaying explicit UI.
    private func deferLoginDiscovery(by delay: TimeInterval) {
        guard accessibilityGranted else { return }
        loginDiscoveryDue = maintenanceUptime + delay
        Self.diagnosticLogger.notice("loginDiscovery deferred=true delay=\(delay)")
        rescheduleMaintenanceTimer()
    }

    // Three distinct, configured applications reporting access disabled
    // justify pausing background exploration, never a relaunch by themselves.
    private var widespreadStartupDenials: Bool {
        nativeStartupRecoveryScheduled && disabledDiscoveryOwners.count >= 3
    }

    private var nativeInventoryRecoveryActive: Bool {
        loginDiscoveryDue != nil || screenLayoutRecoveryScheduled ||
            (nativeStartupRecoveryScheduled && nativeStartupRecoveryAttempt > 0) || widespreadStartupDenials
    }

    private func rescheduleMaintenanceTimer() {
        guard started, !stopping, !preparingToTerminate, desktopSessionAvailable else {
            timer?.invalidate(); timer = nil; maintenanceFireAt = nil
            testingEnvironment?.maintenanceTimer = nil
            wasMonitoringAutoCollapse = false
            return
        }
        let now = maintenanceUptime
        let monitorsAutoCollapse = shouldMonitorAutoCollapse
        if monitorsAutoCollapse && !wasMonitoringAutoCollapse {
            // Work that pauses auto-collapse is not idle time. Start a full
            // interval when its result becomes usable, including a failed
            // native action that restores the tray and its retry controls.
            lastInteraction = now
            lastAutoCollapseCheck = now
        }
        wasMonitoringAutoCollapse = monitorsAutoCollapse
        let passiveDue = !sessionResumePending && canSchedulePassiveIconCapture && passiveIconCaptureTask == nil
            ? passiveCaptureSchedule.nextAttemptAt : nil
        let canDiscover = accessibilityGranted && !panelInteractionBusy && !nativeInventoryRecoveryActive
        let canApply = !nativeStartupRecoveryScheduled && !screenLayoutRecoveryScheduled
        let recoveryDue: TimeInterval? = !sessionResumePending ? [
            loginDiscoveryDue,
            needsPositionRevalidation || (trayDiscoveryNeeded && canDiscover)
                ? lastRecoveryCheck + BackgroundMaintenanceSchedule.interactionInterval : nil,
            canDiscover ? launchDiscovery.nextAttemptAt.map {
                max($0, lastRecoveryCheck + BackgroundMaintenanceSchedule.interactionInterval)
            } : nil,
            screenLayoutRecoveryDue,
            screenLayoutAssessmentReassertionDue,
            pendingNativePresentationRecovery.map { pending in
                pending.startedAt + Self.pendingNativePresentationDelays[min(pending.nextCheck,
                    Self.pendingNativePresentationDelays.count - 1)]
            }
        ].compactMap { $0 }.min() : nil
        guard let delay = BackgroundMaintenanceSchedule.nextDelay(at: now,
            autoCollapseDue: !sessionResumePending && monitorsAutoCollapse ? lastAutoCollapseCheck + BackgroundMaintenanceSchedule.interactionInterval : nil,
            permissionDue: !sessionResumePending && (settingsVisible || isArranging) ? lastPermissionCheck + BackgroundMaintenanceSchedule.permissionInterval : nil,
            passiveCaptureDue: passiveDue, recoveryDue: recoveryDue,
            startupApplicationDue: canApply ? startupPendingApplicationDue : nil,
            periodicApplicationDue: canApply ? periodicPendingApplicationDue : nil,
            sessionResumeDue: sessionResumeDue,
            nativeStartupRecoveryDue: screenLayoutRecoveryScheduled || sessionResumePending ? nil : nativeStartupRecoveryDue) else {
            timer?.invalidate(); timer = nil; maintenanceFireAt = nil
            testingEnvironment?.maintenanceTimer = nil
            return
        }
        let fireAt = now + delay
        if let maintenanceFireAt, timer?.isValid == true, abs(maintenanceFireAt - fireAt) < 0.01 { return }
        timer?.invalidate()
        let next = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.runMaintenance() }
        }
        next.tolerance = BackgroundMaintenanceSchedule.tolerance(for: delay)
        timer = next
        testingEnvironment?.maintenanceTimer = next
        maintenanceFireAt = fireAt
        RunLoop.main.add(next, forMode: .common)
    }

    private func runMaintenance() {
        timer?.invalidate()
        timer = nil
        testingEnvironment?.maintenanceTimer = nil
        maintenanceFireAt = nil
        guard started, !stopping, !preparingToTerminate, ensureDesktopSessionAvailable() else { return }
        let now = maintenanceUptime
        if sessionResumePending {
            runSessionResume(at: now)
            rescheduleMaintenanceTimer()
            return
        }
        if runPendingNativePresentationRecoveryIfDue(at: now) {
            rescheduleMaintenanceTimer()
            return
        }
        if let due = loginDiscoveryDue, now >= due {
            refreshPermissions()
            if accessibilityGranted && !panelInteractionBusy && !screenLayoutRecoveryScheduled {
                refreshMenuItems(collapseWhenFinished: startCollapsed && hasCompletedSetup && !demoMode)
            } else {
                loginDiscoveryDue = nil
                if accessibilityGranted && !isRefreshing { trayDiscoveryNeeded = true }
            }
        }
        if runScreenLayoutRecovery(at: now) {
            rescheduleMaintenanceTimer()
            return
        }
        if runScreenLayoutAssessmentReassertion(at: now) {
            rescheduleMaintenanceTimer()
            return
        }
        if shouldMonitorAutoCollapse && now >= lastAutoCollapseCheck + BackgroundMaintenanceSchedule.interactionInterval {
            lastAutoCollapseCheck = now
            checkAutoCollapse()
        }
        if (settingsVisible || isArranging) && now >= lastPermissionCheck + BackgroundMaintenanceSchedule.permissionInterval { refreshPermissions() }
        if !screenLayoutRecoveryScheduled { runNativeStartupRecovery(at: now) }
        if now >= lastRecoveryCheck + BackgroundMaintenanceSchedule.interactionInterval {
            lastRecoveryCheck = now
            if needsPositionRevalidation { recoverVisibility() }
            if !nativeInventoryRecoveryActive && !panelInteractionBusy && accessibilityGranted {
                let launchRetryDue = launchDiscovery.consumeDue(at: now)
                if trayDiscoveryNeeded || launchRetryDue {
                    trayDiscoveryNeeded = false
                    refreshMenuItems()
                }
            }
        }
        if !nativeStartupRecoveryScheduled && !screenLayoutRecoveryScheduled {
            runStartupPendingApplication(at: now)
            runPeriodicPendingApplication(at: now)
        }
        scheduleMenuBarClientRecoveryIfNeeded()
        schedulePassiveIconCapture()
        rescheduleMaintenanceTimer()
    }

    private func nativeRecoveryRetryDue(at now: TimeInterval, forStartup: Bool) -> TimeInterval? {
        if trayPlacementTask != nil || contextMenuVisible || (forStartup && (isPanelPresented || temporarilyRevealingAll)) {
            return now + BackgroundMaintenanceSchedule.interactionInterval
        }
        // A new AX grant can start an ordinary refresh synchronously. Check
        // again before releasing the assessment or consuming a pending scan.
        if !panelInteractionBusy { refreshPermissions() }
        if panelInteractionBusy { return now + BackgroundMaintenanceSchedule.interactionInterval }
        return accessibilityGranted ? nil : now + BackgroundMaintenanceSchedule.permissionInterval
    }

    private func runScreenLayoutRecovery(at now: TimeInterval) -> Bool {
        guard let due = screenLayoutRecoveryDue, screenLayoutRecoveryScheduled, now >= due else { return false }
        if let retry = nativeRecoveryRetryDue(at: now, forStartup: false) {
            screenLayoutRecoveryDue = retry
            return false
        }
        if layoutRecoveryPhase == .waiting {
            if canContinueNativeInventory() {
                // Replace the assertion before invalidating the old one.
                // The new scan still has to rebuild all display geometry.
                layoutRecoveryPhase = .preserving
                testingEnvironment?.preserveDisplayAssessment()
                refreshNativeAssessmentIfNeeded(force: true)
                Self.diagnosticLogger.notice("screenLayoutRecovery preservedAssessment=true")
            } else {
                if testingEnvironment?.nativeAssessmentAuthoritative == true {
                    testingEnvironment?.releaseDisplayAssessment()
                } else {
                    nativeAssessmentStore.restoreAll()
                }
                layoutRecoveryPhase = .released
                trayConnectionAttempts.removeAll()
                // A display change releases only the ordinary applications.
                // It does not undo the separate input-menu preference.
                clearRestoredStartupEvidence(preservingInput: canPreserveStartupInputMenu())
                rebuildRows()
            }
        }
        screenLayoutRecoveryDue = now + BackgroundMaintenanceSchedule.interactionInterval
        refreshMenuItems()
        guard isRefreshing else { return false }
        screenLayoutRecoveryDue = nil
        Self.diagnosticLogger.notice("screenLayoutRecovery scan=true attempt=\(self.screenLayoutRecoveryAttempt + 1)")
        trayDiscoveryNeeded = false
        return true
    }

    private func completeScreenLayoutRecoveryIfPossible() {
        guard screenLayoutRecoveryScheduled, layoutRecoveryPhase != .waiting else { return }
        defer { rescheduleMaintenanceTimer() }
        let runningBundles = testingEnvironment?.runningBundles ??
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let expectedRunning = nativeTrayChoices.hiddenBundles.intersection(runningBundles)
        let observedBundles = Set(snapshots.compactMap(\.bundleIdentifier))
        let missing = expectedRunning.subtracting(observedBundles)
        if !missing.isEmpty {
            if screenLayoutRecoveryAttempt < Self.screenLayoutRecoveryRetryDelays.count {
                screenLayoutRecoveryDue = maintenanceUptime + Self.screenLayoutRecoveryRetryDelays[screenLayoutRecoveryAttempt]
                screenLayoutRecoveryAttempt += 1
                if !nativeStartupRecoveryScheduled, layoutRecoveryPhase == .preserving {
                    revealForStartupDiscovery(missing)
                } else {
                    nativeDiscoveryRevealBundles.formUnion(missing)
                    if !nativeStartupRecoveryScheduled { refreshNativeAssessmentIfNeeded() }
                }
                Self.diagnosticLogger.notice("screenLayoutRecovery inventoryIncomplete=true missing=\(missing.count) retry=\(self.screenLayoutRecoveryAttempt)")
                return
            }
            retainUnobservedRunningNativeBundles(missing)
        }
        screenLayoutRecoveryScheduled = false
        layoutRecoveryPhase = .waiting
        screenLayoutRecoveryAttempt = 0
        screenLayoutRecoveryDue = nil
        if nativeStartupRecoveryScheduled {
            deferredLayoutReassertion = true
            nativeStartupRecoveryScanPending = true
            nativeStartupRecoveryDue = maintenanceUptime + BackgroundMaintenanceSchedule.interactionInterval
            rescheduleMaintenanceTimer()
            Self.diagnosticLogger.notice("screenLayoutRecovery deferredStartup=true")
            return
        }
        if testingEnvironment?.nativeAssessmentAuthoritative == true {
            testingEnvironment?.refreshDisplayAssessment()
        }
        refreshNativeAssessmentIfNeeded()
        rebindNativeApplicationEvidenceToCurrentSnapshots()
        rebuildRows()
        reconnectDiscoveredTrayItems()
        scheduleScreenLayoutAssessmentReassertion()
        Self.diagnosticLogger.notice("screenLayoutRecovery finished=true observedBundles=\(observedBundles.count) expectedRunning=\(expectedRunning.count)")
    }

    private func retryScreenLayoutRecoveryAfterScanFailure() {
        defer { rescheduleMaintenanceTimer() }
        let released = layoutRecoveryPhase == .released
        if screenLayoutRecoveryAttempt < Self.screenLayoutRecoveryRetryDelays.count {
            let delay = Self.screenLayoutRecoveryRetryDelays[screenLayoutRecoveryAttempt]
            screenLayoutRecoveryDue = maintenanceUptime + delay
            screenLayoutRecoveryAttempt += 1
        } else {
            screenLayoutRecoveryDue = nil
            screenLayoutRecoveryScheduled = false
            layoutRecoveryPhase = .waiting
            screenLayoutRecoveryAttempt = 0
            Self.diagnosticLogger.notice("screenLayoutRecovery exhausted=true reason=scan-failed")
            if !nativeStartupRecoveryScheduled {
                testingEnvironment?.refreshDisplayAssessment()
                scheduleScreenLayoutAssessmentReassertion()
            } else {
                deferredLayoutReassertion = true
            }
        }
        // A failed AX read cannot authorize leaving the menu bar exposed.
        // Keep the previous inventory and let later scans reacquire sources.
        if released, nativeStartupRecoveryScheduled, !nativeStartupRecoveryAssessmentReleased,
           mayApplyNativeAssessment, desktopSessionAvailable, !temporarilyRevealingAll {
            // Startup waits for display recovery. A failed read must not
            // leave every healthy target visible throughout its backoff.
            let running = testingEnvironment?.runningBundles ??
                Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            let missing = nativeTrayChoices.hiddenBundles.intersection(running)
                .subtracting(snapshots.compactMap(\.bundleIdentifier))
            nativeDiscoveryRevealBundles.formUnion(missing)
            testingEnvironment?.refreshDisplayAssessment(keepingVisible: nativeDiscoveryRevealBundles)
            refreshNativeAssessmentIfNeeded()
        } else if !nativeStartupRecoveryScheduled && accessibilityGranted {
            refreshNativeAssessmentIfNeeded()
        }
    }

    private func runScreenLayoutAssessmentReassertion(at now: TimeInterval) -> Bool {
        guard let due = screenLayoutAssessmentReassertionDue, now >= due else { return false }
        screenLayoutAssessmentReassertionDue = nil
        guard mayApplyNativeAssessment, !nativeTrayChoices.hiddenBundles.isEmpty else {
            screenLayoutAssessmentReassertionAttempt = 0
            return false
        }
        guard desktopSessionAvailable, !screenLayoutRecoveryScheduled, !nativeStartupRecoveryScheduled else {
            screenLayoutAssessmentReassertionDue = now + BackgroundMaintenanceSchedule.interactionInterval
            return true
        }
        reassertNativeAssessmentIfNeeded()
        if screenLayoutAssessmentReassertionAttempt < Self.screenLayoutAssessmentReassertionDelays.count {
            let delay = Self.screenLayoutAssessmentReassertionDelays[screenLayoutAssessmentReassertionAttempt]
            screenLayoutAssessmentReassertionAttempt += 1
            screenLayoutAssessmentReassertionDue = now + delay
            Self.diagnosticLogger.notice("screenLayoutRecovery reassert=true attempt=\(self.screenLayoutAssessmentReassertionAttempt) nextDue=\(self.screenLayoutAssessmentReassertionDue ?? 0)")
        } else {
            screenLayoutAssessmentReassertionAttempt = 0
            Self.diagnosticLogger.notice("screenLayoutRecovery reassertionComplete=true")
        }
        return true
    }

    private func scheduleScreenLayoutAssessmentReassertion() {
        guard !nativeTrayChoices.hiddenBundles.isEmpty else {
            screenLayoutAssessmentReassertionDue = nil
            screenLayoutAssessmentReassertionAttempt = 0
            return
        }
        screenLayoutAssessmentReassertionAttempt = 0
        screenLayoutAssessmentReassertionDue = maintenanceUptime + Self.screenLayoutAssessmentReassertionDelays[0]
        rescheduleMaintenanceTimer()
        Self.diagnosticLogger.notice("screenLayoutRecovery reassertionScheduled=true due=\(self.screenLayoutAssessmentReassertionDue ?? 0)")
    }

    private func requestPassiveCaptureAfterEvent() {
        passiveCaptureSchedule.requestAfterEvent(at: ProcessInfo.processInfo.systemUptime)
        rescheduleMaintenanceTimer()
    }

    private func isKnownIconOwner(_ key: ScanOwnerKey) -> Bool {
        snapshotOwnerKeys[key.pid] == key || missingHiddenIconOwners.contains(key)
    }

    private func hasExistingIconOwner(for key: ScanOwnerKey) -> Bool {
        func mayStillOwnIcon(_ observed: ScanOwnerKey) -> Bool {
            guard observed.bundleIdentifier == key.bundleIdentifier else { return false }
            if observed == key { return true }
            if observed.pid == key.pid && observed.launchTime != key.launchTime { return false }
            if runningApplicationKeys?.contains(observed) == true { return true }
            // Workspace can omit an owner in the same update that adds a
            // helper. Only positive exit evidence permits a bundle reveal.
            return !nativeOwnerHasEnded(observed)
        }
        return snapshotOwnerKeys.values.contains(where: mayStillOwnIcon) ||
            missingHiddenIconOwners.contains(where: mayStillOwnIcon)
    }

    private func needsPromptDiscovery(_ key: ScanOwnerKey) -> Bool {
        if isKnownIconOwner(key) { return true }
        guard let bundle = key.bundleIdentifier else { return false }
        if bundle == "com.apple.MenuBarAgent" { return true }
        guard nativeTrayChoices.group(bundle: bundle) != nil ||
            rules.rules.values.contains(where: { $0.bundleIdentifier == bundle }) else { return false }
        // A saved bundle can also launch short-lived workers. While a known
        // icon is live, give unseen siblings the shared background window.
        return !hasExistingIconOwner(for: key)
    }

    @discardableResult
    func noteApplicationLaunch(_ owner: MenuBarOwner) -> Bool {
        guard owner.pid > 0, owner.launchTime.isFinite, owner.launchTime > 0 else { return false }
        let key = ScanOwnerKey(owner)
        guard needsPromptDiscovery(key) || owner.name == "MenuBarAgent" else {
            launchDiscovery.registerBackground(key, at: maintenanceUptime)
            rescheduleMaintenanceTimer()
            return false
        }
        if usesNativeVisibility, let bundle = owner.bundleIdentifier,
           let group = nativeTrayChoices.group(bundle: bundle), group != .visible {
            // Another process with this bundle may be a helper. Never open
            // the bundle-wide allow-list while its icon owner is still live.
            if !(startupOwnsAssessment && nativeStartupRecoveryAttempt == 0), !hasExistingIconOwner(for: key),
               !nativeTargetIsRevealed(.application(bundle: bundle)),
               nativeDiscoveryRevealBundles.insert(bundle).inserted {
                refreshNativeAssessmentIfNeeded()
            }
            launchDiscovery.registerPersistent(key, at: maintenanceUptime)
        }
        launchDiscovery.register(key, at: maintenanceUptime)
        trayDiscoveryNeeded = true
        return true
    }

    private func currentRunningApplicationOwners(includeUnresolved: Bool = false) -> [MenuBarOwner] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            let epoch = MenuBarProcessIdentity.launchTime(for: app)
            guard includeUnresolved || epoch != nil else { return nil }
            return MenuBarOwner(pid: app.processIdentifier, bundleIdentifier: app.bundleIdentifier,
                name: app.localizedName ?? "", launchTime: epoch ?? 0)
        }
    }

    private func beginStartupInventory(owners: [MenuBarOwner]) -> MenuBarAccessibility.StartupRead? {
        guard usesNativeAssessment, usesNativeVisibility, !demoMode, hasCompletedSetup,
              nativeStartupRecoveryIsEnabled, mayApplyNativeAssessment, !hasManagedNativeTargets,
              !needsLegacyPositionRecovery, positionRecoveryMessage == nil, nativeRecoveryIssue == nil,
              nativeChoicesLoadIssue == nil, desktopSessionAvailable, !sessionResumePending,
              !nativeTrayChoices.hiddenBundles.isEmpty, desktopSessionMonitor.currentAvailability(),
              MenuBarLoginDiscovery.permitsEarlyInventory(owners: owners, now: Date().timeIntervalSince1970)
        else { return nil }
        // Run concurrently with the existing control setup and assessment
        // activation. Never wait here to hide an application or start the UI.
        return MenuBarAccessibility.StartupRead(access: access, owners: owners,
            hidden: nativeTrayChoices.hiddenBundles, session: desktopSessionGeneration, layout: screenLayoutGeneration)
    }

    private func confirmedStartupHidden(_ read: MenuBarAccessibility.StartupRead) -> Set<String> {
        guard read.session == desktopSessionGeneration, read.layout == screenLayoutGeneration,
              nativeStartupRecoveryScheduled, nativeStartupRecoveryAttempt == 0,
              !nativeStartupRecoveryAssessmentReleased, !nativeAssessmentActivationPending,
              mayApplyNativeAssessment, usesNativeAssessment, nativeAssessmentStore.isActive,
              !nativeAssessmentStore.needsRecovery, nativeAssessmentStore.revealedBundles.isEmpty,
              nativeRecoveryIssue == nil, nativeChoicesLoadIssue == nil, !sessionResumePending,
              !temporarilyRevealingAll, !screenLayoutRecoveryScheduled else { return [] }
        return nativeAssessmentStore.hiddenBundles.intersection(desiredNativeAssessmentBundles)
            .filter { !nativeAssessmentStore.isAllowed(bundle: $0) }
    }

    func noteRunningApplications(_ owners: [MenuBarOwner]) {
        let valid = owners.filter { $0.pid > 0 && $0.launchTime.isFinite && $0.launchTime > 0 }
        let current = Set(valid.map(ScanOwnerKey.init))
        let previous = runningApplicationKeys
        runningApplicationKeys = current
        nativeDiscoveryRevealBundles.formIntersection(Set(valid.compactMap(\.bundleIdentifier)))
        guard let previous, previous != current else { return }
        let arrivals = valid.filter { !previous.contains(ScanOwnerKey($0)) }
        let departures = previous.subtracting(current)
        var needsRefresh = departures.contains(where: needsPromptDiscovery)
        if !needsRefresh, !suspendedStartupRows.isEmpty, !departures.isEmpty {
            needsRefresh = suspendedStartupRows.keys.contains { key in
                current.contains(key) && departures.contains { $0.bundleIdentifier == key.bundleIdentifier } &&
                    owners.lazy.filter { $0.bundleIdentifier == key.bundleIdentifier }.count == 1
            }
        }
        for owner in arrivals {
            if noteApplicationLaunch(owner) { needsRefresh = true }
        }
        // A replacement may have launched before the old icon owner left.
        // Reevaluate surviving siblings since they won't be arrivals again.
        for old in departures where isKnownIconOwner(old) {
            guard let bundle = old.bundleIdentifier, nativeTrayChoices.group(bundle: bundle) != nil else { continue }
            for owner in valid where owner.bundleIdentifier == bundle {
                let key = ScanOwnerKey(owner)
                if previous.contains(key), !isKnownIconOwner(key) { noteApplicationLaunch(owner) }
            }
        }
        launchDiscovery.reconcile(current: current, observed: [])
        Self.diagnosticLogger.notice("workspaceMembership arrivals=\(arrivals.count) departures=\(departures.count)")
        refreshEnvironment()
        // An unseen helper exiting only cancels its own pending read. Do
        // not rebuild the tray or restart capture for unrelated processes.
        guard needsRefresh else {
            // The native allow-list must admit a new app before discovery.
            // Otherwise its status item can stay hidden during the first read.
            if mayApplyNativeAssessment, usesNativeAssessment, nativeAssessmentStore.isActive,
               arrivals.contains(where: { owner in
                   guard let bundle = owner.bundleIdentifier else { return false }
                   return !nativeAssessmentStore.allowedBundles.contains(bundle) &&
                       !nativeAssessmentStore.hiddenBundles.contains(bundle)
               }), ensureDesktopSessionAvailable() {
                nativeAssessmentStore.admitArrivals(Set(arrivals.compactMap(\.bundleIdentifier)))
            }
            rescheduleMaintenanceTimer()
            return
        }
        guard ensureDesktopSessionAvailable() else { trayDiscoveryNeeded = true; return }
        registerDepartedNativeOwners()
        scheduleNativeOwnerRecoveryDiscoveryIfNeeded()
        pruneObservedGroupHistory()
        rebuildRows()
        let agentRestarted = arrivals.contains { $0.bundleIdentifier == "com.apple.MenuBarAgent" || $0.name == "MenuBarAgent" }
        refreshNativeAssessmentIfNeeded(force: agentRestarted)
        requestPassiveCaptureAfterEvent()
        trayDiscoveryNeeded = true
    }

    func assessmentDidRecover() {
        guard started, !stopping, !preparingToTerminate, desktopSessionAvailable,
              accessibilityGranted, nativeAssessmentActivationPending else { return }
        nativeAssessmentActivationPending = false
        // Rebind only current, confirmed owners. Never replay a menu action.
        rebindNativeApplicationEvidenceToCurrentSnapshots()
        rebuildRows()
        trayDiscoveryNeeded = true
        rescheduleMaintenanceTimer()
    }

    // A pending recovery records an unverified owner. A transient loss of
    // process metadata must not grant permission to show a saved application.
    // Panel reveals stay owned by the store until their explicit re-hide.
    var desiredNativeAssessmentBundles: Set<String> {
        NativeMenuBarAssessmentStore.desiredHiddenBundles(
            persisted: nativeTrayChoices.hiddenBundles,
            recovering: nativeDiscoveryRevealBundles,
            startupRecoveryInProgress: nativeStartupRecoveryScheduled,
            assessmentReleased: nativeStartupRecoveryAssessmentReleased)
    }

    var hiddenApplicationDiscoveryBundles: Set<String> {
        guard usesNativeVisibility else { return [] }
        let startupRecoveryChanged = nativeStartupRecoveryIsEnabled &&
            (nativeStartupRecoveryEnvironmentChanged || nativeStartupRecoveryReleaseChanged)
        let usesAssessment = usesNativeAssessment || testingEnvironment?.nativeAssessmentAuthoritative == true
        let persisted = (usesAssessment || nativeStartupRecoveryDue != nil || nativeStartupRecoveryAttempt > 0 ||
                         startupRecoveryChanged)
            ? nativeTrayChoices.hiddenBundles : []
        let owned: Set<String> = Set(managedNativeTargets.compactMap { target in
            guard case .application(let bundle) = target, (try? nativeAllowed(target)) == false else { return nil }
            return bundle
        })
        // Releasing an assessment can leave sources outside the menu band
        // until MenuBarAgent updates. Saved choices let the scan find those
        // live sources without granting geometry or native ownership.
        return persisted.union(owned).filter { !nativeTargetIsRevealed(.application(bundle: $0)) }
    }

    func requestAccessibility() {
        if isUIPreview { accessibilityGranted = true; permissionCheckMessage = LocalizedMessage("预览：已模拟辅助功能授权。"); return }
        // This asks macOS to guide the user; it never edits the privacy database.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        managementMessage = LocalizedMessage("请在系统设置的「\(permissionSettingsName)」中开启 Menu Tidy。回到这里后会自动检测并读取图标。")
        openAccessibilitySettings()
        refreshPermissions()
    }

    func openAccessibilitySettings() {
        if isUIPreview { managementMessage = LocalizedMessage("预览不会打开或修改系统设置。"); return }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    func revealApplication() {
        if isUIPreview { return }
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func recheckPermissions() {
        if isUIPreview { permissionCheckMessage = LocalizedMessage("预览：当前权限来自模拟数据。"); return }
        refreshPermissions()
        recheckMenuBarPositionAccess()
        permissionCheckMessage = accessibilityGranted
            ? LocalizedMessage("检测完成：macOS 已允许当前运行的 Menu Tidy 访问辅助功能。")
            : LocalizedMessage("检测完成：macOS 尚未允许当前版本访问。如果系统开关已经打开，请按下方「已开启仍未识别？」更新旧的授权记录。")
    }

    func recheckMenuBarPositionAccess() {
        if isUIPreview { return }
        do {
            _ = try positionStore.readPositions()
            menuBarPositionAccessAvailable = true
            menuBarPositionAccessMessage = LocalizedMessage("已读取系统排序记录。实际支持的图标会在应用分组时逐项验证。")
        } catch {
            menuBarPositionAccessAvailable = false
            menuBarPositionAccessMessage = LocalizedMessage("尚不能读取菜单栏排序记录，请点击「授权排序目录…」完成系统目录授权。")
        }
    }

    func requestMenuBarPositionAccess() {
        if isUIPreview { menuBarPositionAccessAvailable = true; return }
        guard !isApplying, !isRefreshing, !isActivatingPanelItem, !isRecoveringPositions else { return }
        Task {
            do {
                guard try await positionAccess.request() else { return }
                recheckMenuBarPositionAccess()
                if menuBarPositionAccessAvailable { managementError = nil }
            } catch {
                menuBarPositionAccessMessage = error.localizedMessage
            }
        }
    }

    func retryPositionRecovery() {
        if isUIPreview { positionRecoveryMessage = nil; return }
        cancelPendingNativePresentationRecovery()
        guard !isApplying, !isRefreshing, !isActivatingPanelItem, !isRecoveringPositions else { return }
        if usesNativeVisibility && !needsLegacyPositionRecovery {
            trayConnectionAttempts.removeAll()
            recoverNativeVisibilityAndRefresh(reconnect: false)
            return
        }
        cancelPassiveIconCapture()
        let recoveryGeneration = beginPositionRecovery()
        workTask = Task {
            defer { finishPositionRecovery(recoveryGeneration) }
            do {
                let hidden = try positionStore.restoreAllHidden()
                try await completeHiddenLayoutRefresh(hidden.requiresLayoutRefresh)
                guard hidden.isComplete else { throw MenuBarAccessError.rejected }
                verifiedPositionGroups.removeAll()
                verifiedPositionEvidence.removeAll()
                actualGroups.removeAll()
                rebuildRows()
                for token in positionStore.pendingTransactions {
                    let result = try positionStore.rollback(token)
                    if !result.isComplete {
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("有图标已被其他操作改变，未覆盖这些位置。可保留当前布局后重新分类。"))
                    }
                }
                pendingPositionRecoveries = positionStore.pendingTransactions
                if let statusBar { try await statusBar.refreshPreferredPositions() }
                try await scanNow()
                if positionRecoveryFrames.isEmpty {
                    // On relaunch the journal proves original preferences, not
                    // an old screen coordinate. Keep that distinction visible.
                    positionRecoveryMessage = LocalizedMessage("原排序记录已恢复；原生显示位置尚待检查。确认当前布局后，可继续分类。")
                    positionLayoutRecoveryNeeded = true
                } else {
                    try await verifyPositionRecoveryFrames()
                    positionLayoutRecoveryNeeded = false
                    positionRecoveryMessage = nil
                    positionRecoveryFrames.removeAll()
                }
            } catch {
                await refreshAfterHiddenFailure(error)
                pendingPositionRecoveries = positionStore.pendingTransactions
                positionRecoveryMessage = error.localizedMessage
            }
        }
    }

    func keepCurrentPositionLayout() {
        if isUIPreview { positionRecoveryMessage = nil; return }
        guard !isApplying, !isRefreshing, !isActivatingPanelItem, !isRecoveringPositions else { return }
        if usesNativeVisibility && !needsLegacyPositionRecovery {
            _ = reloadAllNativeRecoveryJournalsIfNeeded()
            let failed = nativeVisibilityStore.restoreAll()
            let failedSystems = nativeSystemVisibilityStore.restoreAll()
            do { for bundle in failed { try nativeVisibilityStore.forgetExternallyChanged(bundle: bundle) } }
            catch { positionRecoveryMessage = error.localizedMessage; return }
            guard failedSystems.isEmpty, nativeRecoveryIssue == nil else {
                positionRecoveryMessage = nativeRecoveryIssue ?? LocalizedMessage("系统图标的显示设置已变化，恢复记录已保留；请先重试恢复。")
                return
            }
            nativeVisibilityEvidence.removeAll()
            positionRecoveryMessage = nil
            interruptedNativePanelRecoveries.removeAll()
            for item in snapshots {
                if let identity = observedItemIdentity(item) { trayConnectionAttempts[item.id] = identity }
            }
            refreshMenuItems()
            return
        }
        cancelPassiveIconCapture()
        let recoveryGeneration = beginPositionRecovery()
        workTask = Task {
            defer { finishPositionRecovery(recoveryGeneration) }
            do {
                // Restore every position still owned by this application before
                // abandoning only the conflicting/missing records. Otherwise
                // an unrelated conflict could strand ordinary hidden icons.
                let result = try positionStore.restoreAllHidden()
                try await completeHiddenLayoutRefresh(result.requiresLayoutRefresh)
                guard result.pendingRecoveryKeys.isEmpty else { throw MenuBarAccessError.rejected }
                for token in positionStore.pendingTransactions { try positionStore.abandon(token) }
                try positionStore.abandonAllHidden()
                verifiedPositionGroups.removeAll()
                verifiedPositionEvidence.removeAll()
                actualGroups.removeAll()
                rebuildRows()
                pendingPositionRecoveries.removeAll()
                positionLayoutRecoveryNeeded = false
                positionRecoveryFrames.removeAll()
                positionRecoveryMessage = nil
                managementMessage = LocalizedMessage("已恢复本应用仍在管理的隐藏位置，并保留外部改动；未确认的分类仍待处理。")
            } catch {
                await refreshAfterHiddenFailure(error)
                positionRecoveryMessage = error.localizedMessage
            }
        }
    }

    func refreshPermissions() {
        if let testingEnvironment {
            if accessibilityGranted != testingEnvironment.accessibilityGranted {
                accessibilityGranted = testingEnvironment.accessibilityGranted
            }
            let onCheck = testingEnvironment.onNextPermissionCheck
            testingEnvironment.onNextPermissionCheck = nil
            onCheck?()
            return
        }
        guard !isUIPreview else { return }
        lastPermissionCheck = ProcessInfo.processInfo.systemUptime
        let wasGranted = accessibilityGranted
        let trusted = AXIsProcessTrusted()
        let captureGranted = CGPreflightScreenCaptureAccess()
        if accessibilityGranted != trusted { accessibilityGranted = trusted }
        if screenCaptureGranted != captureGranted { screenCaptureGranted = captureGranted }
        if !screenCaptureGranted { setPanelImages([:]) }
        if !accessibilityGranted && wasGranted {
            cancelStartupReadiness()
            permissionCheckMessage = LocalizedMessage("macOS 已撤销当前应用的辅助功能访问，请重新授权。")
            workTask?.cancel()
            panelActivationTask?.cancel()
            Task { await access.cancel() }
            if usesNativeVisibility {
                restoreNativeAfterPermissionLoss()
                return
            }
            if usesPositionHiding {
                restoreHiddenAfterPermissionLoss()
                managementError = LocalizedMessage("辅助功能权限已关闭。已停止自动整理，正在恢复本应用隐藏的位置。")
                return
            }
            if isActivatingPanelItem {
                panelError = LocalizedMessage("辅助功能权限已撤销，后台操作已停止。请重新授权后重试。")
                return
            }
            if isArranging { leaveArrangementExpanded() }
            beforeTemporaryRevealCollapsed = nil
            temporarilyRevealingAll = true
            state.expand()
            if !isApplying { applyState() }
            managementError = LocalizedMessage("辅助功能权限已关闭。已停止自动整理，请重新授权后刷新。")
        }
        if accessibilityGranted && !wasGranted {
            permissionCheckMessage = LocalizedMessage("已自动检测到授权，正在读取菜单栏图标。")
            managementError = nil
            managementMessage = LocalizedMessage("辅助功能已授权，正在读取菜单栏图标。")
            refreshMenuItems()
        }
        rescheduleMaintenanceTimer()
    }

    private func beginPositionRecovery() -> Int {
        positionRecoveryGeneration += 1
        isRecoveringPositions = true
        return positionRecoveryGeneration
    }

    private func finishPositionRecovery(_ generation: Int) {
        if positionRecoveryGeneration == generation { isRecoveringPositions = false }
    }

    private func restoreHiddenAfterPermissionLoss() {
        // Termination already owns recovery. A permission notification must not
        // replace its generation or install a new workTask while it is awaited.
        guard !preparingToTerminate, !stopping else { return }
        cancelPassiveIconCapture()
        closeIconPanel()
        let previousWork = workTask
        let previousActivation = panelActivationTask
        let recoveryGeneration = beginPositionRecovery()
        workTask = Task {
            defer { finishPositionRecovery(recoveryGeneration) }
            await previousWork?.value
            await previousActivation?.value
            do {
                let result = try positionStore.restoreAllHidden()
                try await completeHiddenLayoutRefresh(result.requiresLayoutRefresh)
                guard result.isComplete else { throw MenuBarAccessError.rejected }
                verifiedPositionGroups.removeAll()
                verifiedPositionEvidence.removeAll()
                actualGroups.removeAll()
                rebuildRows()
                temporarilyRevealingAll = false
                state.collapse()
                applyState()
                managementMessage = LocalizedMessage("本应用隐藏的位置已恢复；重新授权后可继续整理。")
            } catch {
                await refreshAfterHiddenFailure(error)
                positionRecoveryMessage = LocalizedMessage("权限变化后恢复隐藏位置未完成：\(error.localizedMessage)")
            }
        }
    }

    func requestScreenCapture() {
        if isUIPreview { screenCaptureGranted = true; return }
        _ = CGRequestScreenCaptureAccess()
        screenCaptureGranted = CGPreflightScreenCaptureAccess()
        if !screenCaptureGranted {
            panelError = LocalizedMessage("请在系统设置中允许 Menu Tidy 录制屏幕。授权后返回重新检测；若系统要求重新打开，请退出后重新打开应用。")
            openScreenCaptureSettings()
        } else { panelError = nil }
    }

    func openScreenCaptureSettings() {
        if isUIPreview { managementMessage = LocalizedMessage("预览不会打开或修改系统设置。"); return }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else { return }
        NSWorkspace.shared.open(url)
    }

    func refreshMenuItems(collapseWhenFinished: Bool = false, prepareOverflow: Bool = false,
                          discover: Bool = true, applyStartupPendingWhenFinished: Bool = false,
                          periodicPendingGeneration: Int? = nil, sessionResumeGeneration: Int? = nil,
                          nativeStartupRecoveryAttempt: Int? = nil,
                          nativeStartupRecoveryRebindSucceeded: Bool = true,
                          startupRead: MenuBarAccessibility.StartupRead? = nil) {
        if isUIPreview { managementMessage = LocalizedMessage("预览：图标列表已更新，当前选择已保留。"); return }
        guard !stopping, !preparingToTerminate, ensureDesktopSessionAvailable() else { return }
        guard !isRecoveringPositions, !isActivatingPanelItem, !isApplying, !isRefreshing, !isArranging else { return }
        guard accessibilityGranted else { managementError = LocalizedMessage("先在权限页开启辅助功能权限，再读取菜单栏图标。"); return }
        if loginDiscoveryDue != nil {
            loginDiscoveryDue = nil
            let now = maintenanceUptime
            trayDiscoveryNeeded = false
            _ = launchDiscovery.consumeDue(at: now)
            lastRecoveryCheck = now
            if screenLayoutGeneration > 0 { refreshNativeAssessmentIfNeeded(force: true) }
        }
        let refreshSessionGeneration = desktopSessionGeneration
        let refreshLayoutGeneration = screenLayoutGeneration
        requestPassiveCaptureAfterEvent()
        if prepareOverflow { closeIconPanel() }
        isRefreshing = true
        managementError = nil
        let preparesIconInventory = prepareOverflow && screenCaptureGranted
        let refreshesManagedIcons = preparesIconInventory && usesPositionHiding
        let operationToken = beginOperation(kind: preparesIconInventory ? .refreshImages : .refresh)
        managementMessage = preparesIconInventory
            ? LocalizedMessage("正在读取原始图标；仅请求系统提供的后台接口，不移动鼠标。")
            : LocalizedMessage("正在更新图标列表，保留现有分组与选择。")
        applyState()
        workTask = refreshTask(startupRead: startupRead) { [weak self] in
            guard let self else { return }
            var scanSucceeded = false
            var completedScans = 0
            var inventoryIssues: [LocalizedMessage] = []
            defer {
                self.isRefreshing = false
                self.finishOperation(token: operationToken)
                self.applyState()
                if collapseWhenFinished, scanSucceeded, !Task.isCancelled, !self.stopping,
                   !self.settingsVisible, !self.contextMenuVisible, !self.isPanelPresented {
                    self.collapseIfSafe()
                }
                if let generation = sessionResumeGeneration {
                    self.isResumingPanelRecovery = false
                    if !scanSucceeded, !Task.isCancelled, generation == self.desktopSessionGeneration,
                       refreshLayoutGeneration != self.screenLayoutGeneration {
                        self.sessionResumeDue = self.lastRecoveryCheck + BackgroundMaintenanceSchedule.interactionInterval
                        self.rescheduleMaintenanceTimer()
                    } else {
                        self.finishSessionResumeRefresh(generation: generation, succeeded: scanSucceeded && !Task.isCancelled)
                        self.resumePendingPanelAction(succeeded: scanSucceeded && !Task.isCancelled, generation: generation)
                    }
                } else if let attempt = nativeStartupRecoveryAttempt {
                    self.finishNativeStartupRecovery(attempt: attempt,
                        succeeded: nativeStartupRecoveryRebindSucceeded &&
                            scanSucceeded && !Task.isCancelled)
                } else if applyStartupPendingWhenFinished {
                    self.finishStartupPendingRefresh(succeeded: scanSucceeded && !Task.isCancelled,
                        sessionGeneration: refreshSessionGeneration)
                } else if let generation = periodicPendingGeneration {
                    self.finishPeriodicPendingRefresh(generation: generation, succeeded: scanSucceeded && !Task.isCancelled)
                } else {
                    if scanSucceeded && !Task.isCancelled && refreshLayoutGeneration == self.screenLayoutGeneration {
                        self.completeScreenLayoutRecoveryIfPossible()
                    } else if self.screenLayoutRecoveryScheduled && self.layoutRecoveryPhase != .waiting &&
                        refreshLayoutGeneration == self.screenLayoutGeneration &&
                        !self.stopping && !self.preparingToTerminate && self.desktopSessionAvailable {
                        self.retryScreenLayoutRecoveryAfterScanFailure()
                    }
                    if !self.screenLayoutRecoveryScheduled {
                        self.reconnectDiscoveredTrayItems()
                    }
                }
                self.scheduleMenuBarClientRecoveryIfNeeded()
                if scanSucceeded && !Task.isCancelled {
                    self.startPendingNativePresentationRecoveryIfDue(at: self.maintenanceUptime)
                }
            }
            do {
                try await self.awaitPassiveCaptureBeforeOperation()
                try self.checkImageRefreshCancellation()
                try self.checkOperationDeadline()
                if preparesIconInventory && !refreshesManagedIcons && !self.usesNativeVisibility {
                    do {
                        try await self.scanManagementAnchors()
                        _ = try await self.access.revealSystemOverflowForManagement(
                            requiredIDs: self.snapshots.filter(\.canMove).map(\.id), forIconInventory: true)
                    } catch {
                        try self.checkImageRefreshCancellation(error)
                        inventoryIssues.append(LocalizedMessage("准备系统溢出区：\(error.localizedMessage)"))
                    }
                }
                try self.checkImageRefreshCancellation()
                try await self.scanNow(allowNativeOwnerRecovery: true, discover: discover,
                    settlingStartupRelease: nativeStartupRecoveryAttempt != nil, startupRead: startupRead)
                completedScans += 1
                try await self.recoverInterruptedNativePanelActions()
                try self.checkOperationDeadline()
                if !prepareOverflow && nativeStartupRecoveryAttempt == nil && sessionResumeGeneration == nil {
                    await self.reconnectStartupInputMenuIfNeeded()
                    try self.checkOperationDeadline()
                }
                // Discovery can first restore our ownership for a departed
                // process. ScreenCaptureKit and temporary
                // native presentation belong only to explicit image refresh.
                if preparesIconInventory {
                    if refreshesManagedIcons {
                        let issues = try await self.refreshManagedHiddenIconImages()
                        inventoryIssues.append(contentsOf: issues)
                        // Temporary weights have been restored; resume normal
                        // evidence checks before the remaining passive capture.
                        try self.checkImageRefreshCancellation()
                        try await self.scanNow()
                        completedScans += 1
                    }
                    do {
                        let issues = try await self.refreshHiddenNativeIconImagesIfNeeded()
                        inventoryIssues.append(contentsOf: issues)
                    }
                    catch {
                        try self.checkImageRefreshCancellation(error)
                        inventoryIssues.append(LocalizedMessage("采集图标图像：\(error.localizedMessage)"))
                    }
                    try self.checkImageRefreshCancellation()
                    let coverage = self.hiddenImageCoverage()
                    var available: Set<String> = []
                    do { available = try self.iconCapture.availableCachedImageIDs(matching: self.snapshots) }
                    catch {
                        try self.checkImageRefreshCancellation(error)
                        inventoryIssues.append(LocalizedMessage("检查可用图像：\(error.localizedMessage)"))
                    }
                    try self.checkImageRefreshCancellation()
                    self.updateIconImageDiagnostics(
                        summary: ImageAvailabilitySummary(requested: coverage.requested, available: available),
                        unobservedConfiguredCount: coverage.unobservedConfiguredCount,
                        issues: inventoryIssues)
                }
                try self.checkOperationDeadline()
                try Task.checkCancellation()
                guard !self.stopping else { throw MenuBarAccessError.cancelled }
                scanSucceeded = true
                self.managementMessage = self.items.isEmpty
                    ? LocalizedMessage("没有读到菜单栏项目。请退出全屏、展开其他整理器后重试。")
                    : LocalizedMessage("列表已更新，共 \(self.managementItems.count) 个项目。") +
                        (self.savedRulesNeedingVerificationCount > 0
                            ? LocalizedMessage("有 \(self.savedRulesNeedingVerificationCount) 项已保存分组待验证，可明确应用后检查；刷新列表不会自动修改位置。")
                            : LocalizedMessage("现有分组与待应用选择已保留。"))
            } catch {
                do {
                    try self.checkImageRefreshCancellation(error)
                    self.managementError = error.localizedMessage
                    if case MenuBarAccessError.scanTimedOut = error {
                        self.managementMessage = self.snapshots.isEmpty
                            ? LocalizedMessage("本轮菜单栏扫描未完成，当前没有可用列表。")
                            : LocalizedMessage("本轮菜单栏扫描未完成，当前显示上一轮结果。")
                    }
                    let scanTimedOut: Bool
                    if case MenuBarAccessError.scanTimedOut = error {
                        scanTimedOut = true
                    } else {
                        scanTimedOut = false
                    }
                    if preparesIconInventory && (completedScans == 0 || scanTimedOut) {
                        self.markIconImageCheckSkippedAfterScanFailure()
                    }
                } catch {
                    // Cancellation is handled once here, not converted into an
                    // unsupported capability or a failed classification.
                    self.managementMessage = LocalizedMessage("本次刷新已停止，现有列表与选择已保留。")
                }
            }
            if preparesIconInventory && !refreshesManagedIcons && !self.usesNativeVisibility { await self.access.restoreSystemOverflowAfterManagement() }
        }
    }

    /// Only an explicit icon refresh calls this method. No timer/startup path
    /// reveals managed items, and no saved rule or draft is modified here.
    private func refreshManagedHiddenIconImages() async throws -> [LocalizedMessage] {
        guard usesPositionHiding, !positionStore.managedHiddenEntries.isEmpty else { return [] }
        guard !positionLayoutRecoveryNeeded, positionStore.pendingTransactions.isEmpty,
              positionStore.pendingHiddenRecoveryKeys.isEmpty,
              positionStore.hiddenLedgerRecoveryIssue == nil else {
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("仍有待恢复的位置记录，请先恢复位置，再刷新隐藏图标。"))
        }
        try checkManagedIconRefreshPermission()
        let controls = snapshots.filter { $0.ownIdentifier == "menu-tidy-toggle" }
        guard controls.count == 1, let controlID = controls.first?.id else { throw MenuBarAccessError.disappeared }
        let counts = Dictionary(grouping: snapshots, by: \.id).mapValues(\.count)
        let targets = snapshots.filter { item in
            let saved = rules.rule(for: item.id)?.visibility
            return counts[item.id] == 1 && item.canMove && item.ownIdentifier == nil &&
                (saved == .collapsible || saved == .alwaysHidden)
        }
        let deadline = min(operationDeadline ?? .infinity,
            ProcessInfo.processInfo.systemUptime + min(90, max(20, Double(targets.count) * 6)))
        var issues: [LocalizedMessage] = []
        isRefreshingManagedIcons = true
        defer { isRefreshingManagedIcons = false }
        for (index, item) in targets.enumerated() {
            try checkManagedIconRefreshPermission()
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                issues.append(LocalizedMessage("本次隐藏图标刷新已达到时限，其余项目保留原快照，可再次刷新。"))
                break
            }
            var candidates: [MenuBarPositionCandidate] = []
            var revealedKey: String?
            var itemError: Error?
            var revealVerified = false
            do {
                candidates = try await access.prepareBackgroundPositionCandidates(ids: [item.id, controlID],
                    positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
                guard let target = candidates.first(where: { $0.id == item.id }),
                      let control = candidates.first(where: { $0.id == controlID }) else { throw MenuBarAccessError.disappeared }
                if let held = positionStore.managedHiddenEntries.first(where: { $0.key == target.key }) {
                    guard held.mode == .hidden, !held.recoveryPending else {
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("该图标仍有临时显示或待恢复状态，请先恢复位置。"))
                    }
                    try checkManagedIconRefreshPermission()
                    guard ProcessInfo.processInfo.systemUptime < deadline else {
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("本次采集已达到时限，保留原快照。"))
                    }
                    managementMessage = LocalizedMessage("正在刷新隐藏图标 \(index + 1)/\(targets.count)：\(item.name)。采集后恢复隐藏，不移动鼠标。")
                    try await access.validateBackgroundPositionCandidates(candidates,
                        positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
                    // Install cleanup intent before the store call: a thrown
                    // write may already have reached the shared preferences.
                    revealedKey = target.key
                    let revealed = try await temporarilyRevealManagedItem(id: item.id, key: target.key, before: control.key)
                    try await completeHiddenLayoutRefresh(revealed.requiresLayoutRefresh)
                    guard revealed.isComplete else { throw MenuBarAccessError.rejected }
                    guard let visibleFrame = try await waitForPositionVisibility(id: item.id, visible: true,
                        candidates: candidates, until: deadline) else { throw MenuBarAccessError.invalidGeometry }
                    revealVerified = true
                    try checkManagedIconRefreshPermission()
                    guard ProcessInfo.processInfo.systemUptime < deadline else {
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("本次采集已达到时限，保留原快照。"))
                    }
                    let current = snapshots.filter { $0.id == item.id && $0.processIdentifier == target.processIdentifier }
                    guard current.count == 1, let currentItem = current.first else { throw MenuBarAccessError.disappeared }
                    let confirmed = snapshotForVerifiedIconCapture(currentItem, frame: visibleFrame)
                    _ = try await captureAndVerifyIconImages([confirmed])
                    panelLastCaptureDate = iconCapture.lastCacheDate
                    Self.diagnosticLogger.notice("managedIconRefresh captured=true ordinal=\(index + 1)")
                }
                // No ledger means no temporary mutation. The normal passive
                // capture below still considers that item's visible snapshot.
            } catch {
                await refreshAfterHiddenFailure(error)
                itemError = error
            }

            var cleanupError: Error?
            if let key = revealedKey {
                let retainedCandidates = candidates
                let hadVisibleProof = revealVerified
                let cleanup = Task { @MainActor in
                    do {
                        let restored = try self.restoreTemporaryManagedItem(key: key)
                        try await self.completeHiddenLayoutRefresh(restored.requiresLayoutRefresh)
                        guard restored.isComplete else { throw MenuBarAccessError.rejected }
                        // Cancellation of refresh never cancels restoration.
                        // Verify native hiding when AX remains available; this
                        // read-only wait has its own fixed three-second limit,
                        // independent of an expired foreground refresh budget.
                        if AXIsProcessTrusted(), self.accessibilityGranted,
                           !self.stopping, !self.preparingToTerminate {
                            _ = try await self.waitForPositionVisibility(id: item.id, visible: false,
                                candidates: retainedCandidates, hadVerifiedReveal: hadVisibleProof, budget: .cleanup)
                        }
                        Self.diagnosticLogger.notice("managedIconRefresh hiddenPositionRestored=true ordinal=\(index + 1)")
                        return Optional<Error>.none
                    } catch {
                        await self.refreshAfterHiddenFailure(error)
                        self.verifiedPositionGroups.removeValue(forKey: item.id)
                        self.verifiedPositionEvidence.removeValue(forKey: item.id)
                        self.actualGroups.removeValue(forKey: item.id)
                        self.rebuildRows()
                        self.positionLayoutRecoveryNeeded = true
                        self.positionRecoveryMessage = LocalizedMessage("刷新「\(item.name)」后恢复隐藏未完成：\(error.localizedMessage)")
                        return Optional(error)
                    }
                }
                cleanupError = await cleanup.value
            }
            await access.discardBackgroundPositionCandidates(candidates)
            if let cleanupError {
                issues.append(LocalizedMessage("「\(item.name)」恢复隐藏失败：\(cleanupError.localizedMessage)"))
                throw MenuTidyManagementError.positionApplication(issues.joined(separator: "\n"))
            }
            if let itemError {
                try checkImageRefreshCancellation(itemError)
                issues.append(LocalizedMessage("「\(item.name)」未更新，保留仍有效的原快照：\(itemError.localizedMessage)"))
            }
            try checkImageRefreshCancellation()
        }
        return issues
    }

    private func checkManagedIconRefreshPermission() throws {
        try checkImageRefreshCancellation()
        try checkOperationDeadline()
        guard accessibilityGranted, AXIsProcessTrusted() else { throw MenuBarAccessError.permission }
        guard screenCaptureGranted, CGPreflightScreenCaptureAccess() else {
            throw MenuBarIconCapture.CaptureError.permissionRequired
        }
    }

    private func checkImageRefreshCancellation(_ error: Error? = nil) throws {
        if error is CancellationError { throw CancellationError() }
        if let accessError = error as? MenuBarAccessError, case .cancelled = accessError { throw CancellationError() }
        if let overflowError = error as? MenuBarOverflowError, case .cancelled = overflowError { throw CancellationError() }
        try Task.checkCancellation()
        if stopping || preparingToTerminate { throw CancellationError() }
    }

    func hiddenImageCoverage() -> (requested: Set<String>, unobservedConfiguredCount: Int) {
        // Share the panel's accepted/observed membership; drafts are not inputs.
        let counts = Dictionary(grouping: snapshots, by: \.id).mapValues(\.count)
        let requested = Set(snapshots.filter { item in
            counts[item.id] == 1 && item.canMove && item.ownIdentifier == nil &&
                HiddenItemsPanelPolicy.includes(
                    savedVisibility: rules.rule(for: item.id)?.visibility,
                    observedVisibility: observedGroupForDisplay(id: item.id),
                    includeAlwaysHidden: true)
        }.map(\.id))
        // Offline intent is already reconciled against current application
        // switches in rebuildRows. Old source IDs of an online application do
        // not describe additional missing icons; choices without old rules do.
        let unobserved = Set(items.filter { !$0.isAvailable && $0.group != .visible }.map { item in
            if usesNativeVisibility, let bundle = item.bundleIdentifier,
               nativeTrayChoices.accepts(bundle: bundle, excluding: []) { return "native-app:" + bundle }
            return item.id
        })
        return (requested, unobserved.count)
    }

    /// Only request images that can actually be displayed. Application icons
    /// take precedence in the tray, and grouped projections share one entry.
    func missingFallbackImageIDs(summary: ImageAvailabilitySummary) -> Set<String> {
        let rows = presentationRows(from: items.filter { summary.requested.contains($0.id) })
        return Set(rows.filter { $0.icon == nil }.map(\.id)).intersection(summary.missing)
    }

    func updateIconImageDiagnostics(summary: ImageAvailabilitySummary,
                                   unobservedConfiguredCount: Int, issues: [LocalizedMessage] = []) {
        passiveCaptureSchedule.updateMissingIDs(missingFallbackImageIDs(summary: summary),
            at: ProcessInfo.processInfo.systemUptime)
        rescheduleMaintenanceTimer()
        var details: [LocalizedMessage]
        if !screenCaptureGranted {
            details = [LocalizedMessage("原始图像增强未启用；托盘继续使用应用图标或名称。")]
        } else if summary.requested.isEmpty {
            details = [LocalizedMessage("当前没有可核对原始图像的隐藏图标。")]
        } else {
            details = [LocalizedMessage("已缓存 \(summary.captured.count)/\(summary.requested.count) 个原始图标图像。")]
            if summary.hasMissingImages {
                details.append(LocalizedMessage("隐藏中的图标可能暂时无法获取原始图像；已有应用图标的项目无需补采。"))
            }
        }
        if unobservedConfiguredCount > 0 {
            details.append(LocalizedMessage("另有 \(unobservedConfiguredCount) 个已保存的隐藏图标当前未读到，不计入图像统计。"))
        }
        details.append(LocalizedMessage("托盘优先显示应用图标，没有原始图像时使用应用图标或名称；图像统计不代表分类或点击操作失败。"))
        // Preparation issues belong to this explicit attempt only. Never let a
        // later background recount retain them or clear a real operation error.
        for issue in issues where !details.contains(issue) { details.append(issue) }
        let diagnostics = details.joined(separator: "\n")
        if iconImageDiagnostics != diagnostics {
            iconImageDiagnostics = diagnostics
            Self.diagnosticLogger.notice("iconImages observed=\(summary.requested.count) cached=\(summary.captured.count) fallbackRequests=\(self.missingFallbackImageIDs(summary: summary).count) unobserved=\(unobservedConfiguredCount)")
        }
    }

    /// A failed owner census cannot establish image coverage. Keep the last
    /// successful snapshots and make the skipped check explicit instead of
    /// reporting the cached state as a new image-missing result.
    private func markIconImageCheckSkippedAfterScanFailure() {
        iconImageDiagnostics = LocalizedMessage("本轮未完成菜单栏身份读取，未重新判断隐藏图标图像；上一轮已缓存的图像和分类选择仍保留。扫描成功后再刷新图像。")
    }

    /// Derive coverage after the capture checkpoint has accepted or restored
    /// its images. A prior missing-count message is never an availability source.
    /// This read-only recount must not clear a separate panel operation error.
    func refreshIconImageDiagnostics() {
        let coverage = hiddenImageCoverage()
        let available = (try? iconCapture.availableCachedImageIDs(matching: snapshots)) ?? []
        updateIconImageDiagnostics(summary: ImageAvailabilitySummary(requested: coverage.requested, available: available),
            unobservedConfiguredCount: coverage.unobservedConfiguredCount)
        if panelLastCaptureDate != iconCapture.lastCacheDate { panelLastCaptureDate = iconCapture.lastCacheDate }
    }

    func setGroup(id: String, group: ItemVisibility) {
        if usesIndependentTray {
            requestTrayPlacement(id: id, group: group)
            return
        }
        guard !isRecoveringPositions, !isActivatingPanelItem, !isApplying, !isRefreshing, !isArranging, let row = itemsByID[id], row.canMove, row.isAvailable,
              snapshots.filter({ $0.id == id }).count == 1 else { return }
        cancelPassiveIconCapture()
        itemApplicationIssues.removeValue(forKey: id)
        managementError = nil
        let identity = draftSessionIdentity(for: id)
        do {
            if rules.rule(for: id)?.visibility == group {
                if let record = pendingDrafts.record(for: id, sessionIdentity: identity) { pendingDrafts.remove(id: record.id) }
            } else {
                try pendingDrafts.set(ItemRule(id: id, name: row.name, bundleIdentifier: row.bundleIdentifier,
                    visibility: group), sessionIdentity: identity)
            }
            persistDrafts()
        } catch PendingDraftStore.StoreError.targetHasDraft {
            managementError = LocalizedMessage("此图标已有待关联草稿。请在下方离线草稿中明确关联，或删除旧草稿后重新选择。")
        } catch {
            managementError = LocalizedMessage("暂时无法确认此图标身份，选择尚未保存为草稿。请刷新图标后重试。")
        }
        rebuildRows()
    }

    func pendingDraftID(for itemID: String) -> UUID? { rowDraftIDs[itemID] }

    func discardDraft(id: UUID) {
        if isUIPreview { offlineDrafts.removeAll { $0.id == id }; return }
        guard !isRecoveringPositions, !isActivatingPanelItem, !isApplying, !isRefreshing, !isArranging else { return }
        cancelPassiveIconCapture()
        if let itemID = rowDraftIDs.first(where: { $0.value == id })?.key {
            itemApplicationIssues.removeValue(forKey: itemID)
        }
        pendingDrafts.remove(id: id)
        persistDrafts()
        rebuildRows()
    }

    private var canEditOfflineDrafts: Bool {
        !stopping && !preparingToTerminate && !isRecoveringPositions && !isActivatingPanelItem &&
            !isApplying && !isRefreshing && !isArranging && trayPlacementTask == nil
    }

    var canDiscardOfflineDrafts: Bool { !offlineDrafts.isEmpty && canEditOfflineDrafts }
    var canUndoOfflineDraftDeletion: Bool { !discardedOfflineDrafts.isEmpty && canEditOfflineDrafts }

    func discardOfflineDrafts() {
        if isUIPreview { discardedOfflineDrafts = offlineDrafts; offlineDrafts.removeAll(); return }
        guard canDiscardOfflineDrafts else { return }
        cancelPassiveIconCapture()
        // Recompute bindings before deciding which records are still offline.
        rebuildRows()
        let removed = offlineDrafts
        let ids = Set(removed.map(\.id))
        guard !ids.isEmpty else { return }
        var updated = pendingDrafts
        updated.remove(ids: ids)
        do {
            try saveTrayIntent(drafts: updated, nativeChoices: nil)
            discardedOfflineDrafts = removed
            rebuildRows()
            managementMessage = LocalizedMessage("已删除 \(ids.count) 条待关联草稿，已保存的分类与当前图标显示不变。")
        } catch {
            managementError = LocalizedMessage("待关联草稿暂时无法删除，请重试。原草稿已保留。")
        }
    }

    func undoOfflineDraftDeletion() {
        if isUIPreview { offlineDrafts += discardedOfflineDrafts; discardedOfflineDrafts.removeAll(); return }
        guard canUndoOfflineDraftDeletion else { return }
        cancelPassiveIconCapture()
        var updated = pendingDrafts
        do {
            try updated.restoreUnassociated(discardedOfflineDrafts)
            try saveTrayIntent(drafts: updated, nativeChoices: nil)
            discardedOfflineDrafts.removeAll()
            rebuildRows()
            managementMessage = LocalizedMessage("已恢复上次删除的待关联草稿。")
        } catch PendingDraftStore.StoreError.targetHasDraft {
            managementError = LocalizedMessage("已有新的图标选择，未覆盖任何草稿；无法撤销上次删除。")
        } catch {
            managementError = LocalizedMessage("待关联草稿暂时无法恢复，请重试。")
        }
    }

    @discardableResult
    func reassociateDraft(id: UUID, to itemID: String) -> Bool {
        if isUIPreview { return false }
        guard !stopping, !preparingToTerminate, !isRecoveringPositions, !isActivatingPanelItem,
              !isApplying, !isRefreshing, !isArranging, trayPlacementTask == nil,
              (!usesNativeVisibility || nativeChoicesLoadIssue == nil),
              offlineDrafts.contains(where: { $0.id == id }),
              let row = items.first(where: { $0.id == itemID && $0.isAvailable && $0.canMove }),
              snapshots.filter({ $0.id == itemID }).count == 1 else { return false }
        cancelPassiveIconCapture()
        do {
            let counts = Dictionary(grouping: snapshots, by: \.id).mapValues(\.count)
            let observedBundles: Set<String>
            if case .application(let bundle)? = row.presentationIdentity, bundle == row.bundleIdentifier {
                observedBundles = [bundle]
            } else {
                observedBundles = []
            }
            let currentTargets = items.filter { $0.isAvailable && $0.canMove && counts[$0.id] == 1 }.map {
                TrayPlacementPolicy.DraftTarget(rule: ItemRule(id: $0.id, name: $0.name,
                    bundleIdentifier: $0.bundleIdentifier, visibility: $0.group),
                    identity: draftSessionIdentity(for: $0.id))
            }
            let target = TrayPlacementPolicy.DraftTarget(rule: ItemRule(id: row.id, name: row.name,
                bundleIdentifier: row.bundleIdentifier, visibility: row.group),
                identity: draftSessionIdentity(for: row.id))
            let prepared = try TrayPlacementPolicy.reassociatingDraft(in: pendingDrafts, id: id,
                to: target, currentTargets: currentTargets,
                nativeChoices: usesNativeVisibility ? nativeTrayChoices : nil,
                excluding: Set([Bundle.main.bundleIdentifier].compactMap { $0 }),
                observedBundles: observedBundles)
            try saveTrayIntent(drafts: prepared.drafts, nativeChoices: prepared.nativeChoices)
            for affectedID in prepared.affectedIDs {
                itemApplicationIssues.removeValue(forKey: affectedID)
                trayOwnershipConflictIDs.remove(affectedID)
                trayPlacementErrors.removeValue(forKey: affectedID)
                // Association promises to save only. A routine refresh of this
                // process must not turn it into an automatic native mutation.
                if let identity = draftSessionIdentity(for: affectedID) { trayConnectionAttempts[affectedID] = identity }
            }
            managementError = nil
            managementMessage = LocalizedMessage("草稿已关联，原分类选择已保留。点击应用后生效。")
            rebuildRows()
            return true
        } catch PendingDraftStore.StoreError.targetHasDraft {
            managementError = LocalizedMessage("此应用还有其他待关联草稿，未覆盖任何选择。请先处理对应草稿，或选择其他图标。")
        } catch {
            managementError = LocalizedMessage("图标身份已变化或草稿暂时无法保存，未关联草稿。请刷新列表后重新选择。")
        }
        return false
    }

    /// Pre-encode every changed intent store before assigning either in memory
    /// or UserDefaults. Encoding failure leaves both previous choices intact.
    private func saveTrayIntent(drafts updatedDrafts: PendingDraftStore,
                                nativeChoices updatedChoices: NativeTrayChoices?) throws {
        let encodedDrafts = try JSONEncoder().encode(updatedDrafts)
        let encodedChoices = try updatedChoices.map { try JSONEncoder().encode($0) }
        pendingDrafts = updatedDrafts
        defaults.set(encodedDrafts, forKey: "itemDrafts.v1")
        if let updatedChoices, let encodedChoices {
            nativeTrayChoices = updatedChoices
            defaults.set(encodedChoices, forKey: "nativeTrayChoices.v1")
        }
        draftPersistenceIssue = nil
    }

    func forgetItemAffectsApplication(id: String) -> Bool {
        guard usesNativeVisibility,
              let row = itemsByID[id], let bundle = row.bundleIdentifier,
              nativeTrayChoices.group(bundle: bundle) != nil ||
                rules.rule(for: id)?.bundleIdentifier == bundle || isUIPreview else { return false }
        return nativeTrayChoices.canForget(bundle: bundle, liveBundles: [],
            excluding: Set([Bundle.main.bundleIdentifier].compactMap { $0 }))
    }

    func canForgetItem(id: String) -> Bool {
        guard !stopping, !preparingToTerminate, !isRecoveringPositions, !isActivatingPanelItem,
              !isApplying, !isRefreshing, !isArranging, trayPlacementTask == nil,
              let row = items.first(where: { $0.id == id && !$0.isAvailable }),
              !items.contains(where: { $0.id == id && $0.isAvailable }) else { return false }
        guard forgetItemAffectsApplication(id: id) else { return true }
        guard nativeChoicesLoadIssue == nil, let bundle = row.bundleIdentifier else { return false }
        return nativeTrayChoices.canForget(bundle: bundle,
            liveBundles: Set(items.filter(\.isAvailable).compactMap(\.bundleIdentifier)),
            excluding: Set([Bundle.main.bundleIdentifier].compactMap { $0 }))
    }

    func forgetItem(id: String) {
        guard canForgetItem(id: id) else { return }
        if isUIPreview { items.removeAll { $0.id == id }; return }
        cancelPassiveIconCapture()
        if forgetItemAffectsApplication(id: id), let bundle = itemsByID[id]?.bundleIdentifier {
            let liveBundles = Set(items.filter(\.isAvailable).compactMap(\.bundleIdentifier))
            var updatedChoices = nativeTrayChoices
            updatedChoices.remove(bundle: bundle, liveBundles: liveBundles,
                excluding: Set([Bundle.main.bundleIdentifier].compactMap { $0 }))
            var updatedDrafts = pendingDrafts
            updatedDrafts.removeAll(bundleIdentifier: bundle)
            var updatedRules = rules
            let forgottenIDs = Set(rules.rules.values.filter { $0.bundleIdentifier == bundle }.map(\.id)).union([id])
            for forgottenID in forgottenIDs { updatedRules.remove(id: forgottenID) }
            do {
                let persistentRules = ItemRuleBook(rules: updatedRules.rules.filter { !$0.key.hasPrefix("session:") })
                let encodedRules = try JSONEncoder().encode(persistentRules)
                try saveTrayIntent(drafts: updatedDrafts, nativeChoices: updatedChoices)
                // `saveTrayIntent` commits the new application choice. Release
                // any process-owned macOS 27 assessment for the forgotten
                // bundle at the same successful commit boundary so the icon
                // cannot stay hidden until Menu Tidy restarts.
                syncNativeAssessmentIntent()
                rules = updatedRules
                defaults.set(encodedRules, forKey: "itemRules.v1")
                for forgottenID in forgottenIDs {
                    drafts.remove(id: forgottenID)
                    lastKnownObservedGroups.remove(id: forgottenID)
                    trayOwnershipConflictIDs.remove(forgottenID)
                    trayPlacementErrors.removeValue(forKey: forgottenID)
                    itemApplicationIssues.removeValue(forKey: forgottenID)
                    trayConnectionAttempts.removeValue(forKey: forgottenID)
                }
                managementMessage = LocalizedMessage("已忘记此应用的离线分类与草稿。下次出现时将重新选择；必要的恢复记录仍保留。")
            } catch {
                managementError = LocalizedMessage("暂时无法保存忘记操作，原有规则和草稿均已保留。")
                return
            }
        } else {
            rules.remove(id: id)
            drafts.remove(id: id)
            lastKnownObservedGroups.remove(id: id)
            persistRules()
        }
        rebuildRows()
        applyState()
    }

    func applyItemRules(onlySavedRules: Bool = false, requestedItemIDs: Set<String>? = nil,
                        preservePanel: Bool = false, resolveAmbiguousKeyFor resolutionID: String? = nil,
                        requestedGroups: [String: ItemVisibility]? = nil) {
        if isUIPreview { previewApplyPending(retryOnly: false); return }
        guard ensureDesktopSessionAvailable() else { return }
        guard !isRecoveringPositions, !isActivatingPanelItem, !isApplying, !isRefreshing, !isArranging else { return }
        if !preservePanel { closeIconPanel() }
        panelTask?.cancel()
        panelTask = nil
        guard accessibilityGranted else { requestAccessibility(); return }
        refreshEnvironment()
        guard environmentIssue == nil else { managementError = LocalizedMessage("请先退出其他菜单栏整理器，再应用分类，以免两个工具同时移动图标。"); return }
        let requestedIDs = items.filter {
            $0.isPending && $0.isAvailable && $0.canMove && (!onlySavedRules || rowDraftIDs[$0.id] == nil) &&
                (requestedItemIDs == nil || requestedItemIDs?.contains($0.id) == true)
        }.map(\.id)
        let requestedIDSet = Set(requestedIDs)
        guard !requestedIDs.isEmpty else { return }
        let presentationKeysByID = Dictionary(uniqueKeysWithValues: items.filter { requestedIDSet.contains($0.id) }
            .map { ($0.id, $0.presentationID) })
        let requestedPresentationKeys = Set(presentationKeysByID.values)
        let fixedRules = requestedItemIDs.map { _ in
            items.filter { requestedIDSet.contains($0.id) }.map {
                ItemRule(id: $0.id, name: $0.name, bundleIdentifier: $0.bundleIdentifier,
                    visibility: requestedGroups?[$0.id] ?? $0.group)
            }
        }
        for id in requestedIDs { itemApplicationIssues.removeValue(forKey: id) }
        let previousState = state
        let previousTemporaryReveal = temporarilyRevealingAll
        let previousBeforeTemporaryReveal = beforeTemporaryRevealCollapsed
        cancelPassiveIconCapture()
        isApplying = true
        let operationToken = beginOperation(kind: .apply, itemCount: requestedIDs.count)
        managementError = nil
        managementMessage = LocalizedMessage("正在检查全部图标和菜单栏空间…")
        workTask = Task { [weak self] in
            guard let self else { return }
            var succeeded = false
            var stage: LocalizedMessage = LocalizedMessage("检查后台分组能力")
            var failureMessage: LocalizedMessage?
            defer {
                self.isApplying = false
                self.finishOperation(token: operationToken)
                if !succeeded {
                    self.state = previousState
                    self.temporarilyRevealingAll = previousTemporaryReveal
                    self.beforeTemporaryRevealCollapsed = previousBeforeTemporaryReveal
                } else {
                    self.collapseIfSafe()
                    if self.isCollapsed {
                        let skipped = Set(self.itemApplicationIssues.keys.compactMap {
                            presentationKeysByID[$0] ?? self.itemsByID[$0]?.presentationID
                        }).intersection(requestedPresentationKeys).count
                        self.managementMessage = LocalizedMessage("已应用并确认 \(requestedPresentationKeys.count - skipped) 项分类。") +
                            (skipped > 0 ? LocalizedMessage("另有 \(skipped) 项未自动应用，选择已保留；可筛选查看原因。") : LocalizedMessage("点击菜单栏「···」可打开图标栏。")) +
                            (self.offlineDrafts.isEmpty ? "" : LocalizedMessage("另有 \(self.offlineDrafts.count) 条离线草稿保留，未参与本次应用。"))
                    }
                }
                self.rebuildRows()
                self.applyState()
                if succeeded { self.schedulePassiveIconCapture() }
            }
            do {
                await self.passiveIconCaptureTask?.value
                try self.checkOperationDeadline()
                if self.usesPositionHiding, let resolutionID, requestedIDs == [resolutionID] {
                    stage = LocalizedMessage("识别图标对应的位置记录")
                    self.managementMessage = LocalizedMessage("正在识别此图标的位置记录，完成后继续连接托盘…")
                    try await self.resolveAmbiguousPositionKeyIfNeeded(id: resolutionID)
                    try self.checkOperationDeadline()
                }
                stage = self.usesNativeVisibility ? LocalizedMessage("更新图标显示设置") : LocalizedMessage("应用后台排序")
                if !(try await self.applyStoredPositionRules(requestedIDs: requestedIDs, confirmedRules: fixedRules)) {
                    try await self.access.validateBackgroundMoveSupport(ids: requestedIDs)
                    try self.checkOperationDeadline()
                    self.applyState()
                    stage = LocalizedMessage("等待菜单栏展开")
                    try await Task.sleep(for: .milliseconds(400))
                    stage = LocalizedMessage("扫描菜单栏")
                    try await self.scanManagementAnchors()
                    stage = LocalizedMessage("展开系统溢出区域")
                    _ = try await self.access.revealSystemOverflowForManagement()
                    stage = LocalizedMessage("展开系统溢出区域后重新扫描")
                    try await self.scanNow()
                    stage = LocalizedMessage("恢复 Menu Tidy 菜单栏入口")
                    try await self.access.recoverControlFromSystemOverflow()
                    try await self.scanNow()
                    stage = LocalizedMessage("识别本应用三个定位项")
                    let anchors = try self.anchorIDs()
                    // Repair only our own boundary order, then read the settled positions.
                    if let regular = await self.access.currentFrame(id: anchors.regular), let control = await self.access.currentFrame(id: anchors.control), regular.minX >= control.minX {
                        stage = LocalizedMessage("修复收起区定位项")
                        try await self.access.move(id: anchors.regular, before: anchors.control)
                    }
                    if let always = await self.access.currentFrame(id: anchors.always), let regular = await self.access.currentFrame(id: anchors.regular), always.minX >= regular.minX {
                        stage = LocalizedMessage("修复常隐区定位项")
                        try await self.access.move(id: anchors.always, before: anchors.regular)
                    }
                    stage = LocalizedMessage("修复定位项后重新扫描")
                    try await self.scanNow()
                    let pending = self.items.filter { requestedIDSet.contains($0.id) && $0.isAvailable && $0.canMove && $0.isPending }
                        .map { row in row.replacingGroup(fixedRules?.first(where: { $0.id == row.id })?.visibility ?? row.group) }
                    guard Set(pending.map(\.id)) == requestedIDSet else { throw MenuBarAccessError.invalidGeometry }
                    for (index, row) in pending.enumerated() {
                        stage = LocalizedMessage("移动「\(row.name)」至\(row.group.title)")
                        try self.checkOperationDeadline()
                        self.managementMessage = LocalizedMessage("正在整理 \(index + 1)/\(pending.count)：将「\(row.name)」设为\(row.group.title)。不会接管鼠标。")
                        let anchor = row.group == .alwaysHidden ? anchors.always : (row.group == .collapsible ? anchors.regular : anchors.control)
                        try await self.access.move(id: row.id, before: anchor)
                        stage = LocalizedMessage("连续两次验证「\(row.name)」的\(row.group.title)分类")
                        try await self.verify(id: row.id, group: row.group, anchors: anchors)
                        // Save a rule only after the actual AX order agrees twice.
                        let verifiedRule = ItemRule(id: row.id, name: row.name, bundleIdentifier: row.bundleIdentifier, visibility: row.group)
                        self.rules.set(verifiedRule)
                        self.persistRules()
                        self.pendingDrafts.removeVerified(verifiedRule, sessionIdentity: self.draftSessionIdentity(for: row.id))
                        self.persistDrafts()
                    }
                }
            } catch {
                failureMessage = LocalizedMessage("\(stage)失败：\(error.localizedMessage)")
            }

            // Cleanup is awaited on every path, including cancellation. Access
            // restores only an overflow presentation it opened for this operation.
            if self.testingEnvironment == nil { await self.access.restoreSystemOverflowAfterManagement() }

            if !Task.isCancelled && !self.stopping {
                do {
                    stage = LocalizedMessage("恢复系统溢出区域后最终扫描")
                    try await self.scanNow()
                    if failureMessage == nil {
                        stage = LocalizedMessage("确认全部待应用分类的实际结果")
                        if self.items.contains(where: { row in
                            guard requestedIDSet.contains(row.id), self.itemApplicationIssues[row.id] == nil else { return false }
                            if let fixed = fixedRules?.first(where: { $0.id == row.id }) {
                                if !row.isAvailable,
                                   (self.usesNativeAssessment ||
                                    self.testingEnvironment?.nativeAssessmentAuthoritative == true),
                                   let bundle = row.bundleIdentifier,
                                   self.nativeTrayChoices.group(bundle: bundle) == fixed.visibility {
                                    // An application-level assessment can
                                    // intentionally remove every AX source
                                    // after a successful hide. The durable
                                    // bundle choice is the confirmation for
                                    // this offline row; a missing source here
                                    // is not an application exit or failure.
                                    return false
                                }
                                return self.actualGroups[row.id] != fixed.visibility
                            }
                            return row.isPending
                        }) {
                            throw MenuBarAccessError.rejected
                        }
                    }
                } catch {
                    let finalFailure: LocalizedMessage = LocalizedMessage("\(stage)失败：\(error.localizedMessage)")
                    failureMessage = failureMessage.map { "\($0) \(finalFailure)" } ?? finalFailure
                }
            } else if failureMessage == nil {
                failureMessage = MenuBarAccessError.cancelled.localizedMessage
            }

            if self.operationInterruptedBySessionChange {
                self.managementError = nil
                self.managementMessage = LocalizedMessage("桌面暂不可用，本次处理已暂停；解锁后会刷新并补偿，原选择已保留。")
            } else if self.operationCancellationRequested {
                self.managementError = nil
                self.managementMessage = self.positionRecoveryMessage == nil
                    ? LocalizedMessage("本次应用已停止。已确认的分类保留，其余选择仍待处理。")
                    : LocalizedMessage("本次应用已停止。仍有位置需要恢复，请使用上方恢复入口；分类选择已保留。")
            } else if let failureMessage {
                if self.screenLayoutRecoveryScheduled {
                    self.managementError = nil
                    self.managementMessage = LocalizedMessage("显示器布局已变化，正在重新读取并连接图标；已保存的选择保持不变。")
                } else {
                    self.managementError = LocalizedMessage("\(failureMessage) 本次分类尚未全部生效：已确认的项目已保存，其余选择仍待应用。不支持后台调整的图标仍保留为待应用，不会回退到模拟拖动。")
                    self.managementMessage = nil
                }
            } else if requestedIDSet.isSubset(of: Set(self.itemApplicationIssues.keys)) {
                self.managementMessage = LocalizedMessage("本次没有可自动整理的项目，未修改图标位置。选择已保留，可筛选「未自动应用」查看原因。")
            } else {
                // Screenshots are optional presentation data. Successful
                // grouping completes without waiting for another capture pass.
                self.hasCompletedSetup = true
                self.defaults.set(true, forKey: "hasCompletedSetup")
                self.temporarilyRevealingAll = false
                self.beforeTemporaryRevealCollapsed = nil
                self.state.expand()
                let hasUnknownOrder = self.items.contains {
                    $0.isAvailable && $0.canMove && self.rules.rule(for: $0.id) != nil && self.actualGroups[$0.id] == nil
                }
                self.managementMessage = hasUnknownOrder
                    ? LocalizedMessage("分组移动已确认并保存。系统尚未提供全部项目的可信顺序；隐藏／展开效果仍需实际检查。")
                    : LocalizedMessage("分组移动已确认并保存。请实际检查普通展开／收起和「始终隐藏」的显示效果。")
                succeeded = true
            }
        }
    }

    /// macOS 27 owns status-item order in a shared preference store. This path
    /// is selected before the unrelated AXPosition/overflow-action preflight.
    /// A written preference is committed only after fresh native order checks.
    private func applyStoredPositionRules(requestedIDs: [String], confirmedRules: [ItemRule]? = nil) async throws -> Bool {
        if usesNativeVisibility {
            return try await applyNativeVisibilityRules(requestedIDs: requestedIDs, confirmedRules: confirmedRules)
        }
        pendingPositionRecoveries = positionStore.pendingTransactions
        if let issue = positionStore.recoveryJournalIssue {
            positionRecoveryMessage = issue
            throw MenuTidyManagementError.positionApplication(issue)
        }
        guard pendingPositionRecoveries.isEmpty else {
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("上次排序的恢复尚未确认，已保留恢复记录，未继续修改位置。"))
        }
        if positionLayoutRecoveryNeeded {
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("上次布局恢复尚未确认，请先重试恢复或确认保留当前布局。"))
        }
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 else { return false }
        if usesPositionHiding { return try await applyPositionHidingRules(requestedIDs: requestedIDs, confirmedRules: confirmedRules) }
        let initialPositions: [String: Double]
        do { initialPositions = try positionStore.readPositions() }
        catch {
            menuBarPositionAccessAvailable = false
            Self.diagnosticLogger.error("backgroundPositionStore capabilityUnavailable=\(error.localizedDescription, privacy: .public)")
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("无法读取系统排序记录。请先点击「授权排序目录…」完成目录授权，再应用分组。分类选择已保留。"))
        }
        menuBarPositionAccessAvailable = true
        try await scanManagementAnchors()
        let anchors = try anchorIDs()
        let own = try await access.prepareBackgroundPositionCandidates(
            ids: [anchors.control, anchors.regular, anchors.always], positions: initialPositions,
            owners: menuBarScanInputs().owners)
        var leases = own
        defer {
            let tokens = leases
            Task { await access.discardBackgroundPositionCandidates(tokens) }
        }
        var prepared: [(row: ManagedItemRow, candidate: MenuBarPositionCandidate)] = []
        var failures: [LocalizedMessage] = []
        for id in requestedIDs {
            try checkOperationDeadline()
            guard let row = items.first(where: { $0.id == id && $0.isAvailable && $0.canMove }) else {
                failures.append(LocalizedMessage("有一个待应用图标已退出或身份变化"))
                continue
            }
            do {
                let result = try await access.prepareBackgroundPositionCandidates(
                    ids: [id], positions: initialPositions, owners: menuBarScanInputs().owners)
                guard let candidate = result.first else { throw MenuBarAccessError.disappeared }
                let fixedGroup = confirmedRules?.first(where: { $0.id == row.id })?.visibility ?? row.group
                prepared.append((row.replacingGroup(fixedGroup), candidate))
                leases.append(candidate)
            } catch {
                if Task.isCancelled || (error as? MenuBarPositionBindingError)?.reason == .cancelled {
                    throw MenuBarAccessError.cancelled
                }
                failures.append("「\(row.name)」：\(error.localizedMessage)")
            }
        }
        guard !prepared.isEmpty else {
            throw MenuTidyManagementError.positionApplication(failures.joined(separator: "\n"))
        }
        let byID = Dictionary(uniqueKeysWithValues: own.map { ($0.id, $0) })
        guard let control = byID[anchors.control], let regular = byID[anchors.regular],
              let always = byID[anchors.always], statusBar != nil else {
            throw MenuBarAccessError.disappeared
        }
        managementMessage = LocalizedMessage("正在通过系统排序整理图标，不移动鼠标。")
        applyState() // Shorten only our boundaries while validating real order.
        try await Task.sleep(for: .milliseconds(400))
        try await scanNow()
        // An overflowed item reports a shared placeholder rather than its true
        // position. Ask the native button once and verify its actual state;
        // never infer a successful grouping from the preference readback alone.
        // Moving a target does not require its old position to be visible. The
        // prepared source identity is checked again around the write, and the
        // resulting group still has to pass two real-position observations.
        // Only our reference boundaries need a visible starting layout.
        _ = try await access.revealSystemOverflowForManagement()
        try await scanNow()

        // Existing boundaries normally already have this order. Repair only an
        // inverted owned pair; never renumber unrelated system preference keys.
        for (left, right) in [(regular, control), (always, regular)] {
            let values = try positionStore.readPositions()
            guard let leftValue = values[left.key], let rightValue = values[right.key] else {
                throw MenuBarAccessError.disappeared
            }
            if leftValue <= rightValue {
                try await performStoredPositionMove(left, before: right, validating: own) {
                    try await self.verifyPositionPair(left.id, before: right.id)
                }
            }
        }

        for (index, entry) in prepared.enumerated() {
            try checkOperationDeadline()
            managementMessage = LocalizedMessage("正在整理 \(index + 1)/\(prepared.count)：\(entry.row.name)。不会接管鼠标。")
            let anchor = entry.row.group == .alwaysHidden ? always :
                (entry.row.group == .collapsible ? regular : control)
            do {
                try await performStoredPositionMove(entry.candidate, before: anchor,
                    validating: own + [entry.candidate]) {
                    try await self.verify(id: entry.row.id, group: entry.row.group, anchors: anchors)
                }
                let rule = ItemRule(id: entry.row.id, name: entry.row.name,
                    bundleIdentifier: entry.row.bundleIdentifier, visibility: entry.row.group)
                rules.set(rule)
                persistRules()
                pendingDrafts.removeVerified(rule, sessionIdentity: draftSessionIdentity(for: entry.row.id))
                persistDrafts()
            } catch {
                failures.append("「\(entry.row.name)」：\(error.localizedMessage)")
                if !pendingPositionRecoveries.isEmpty || positionLayoutRecoveryNeeded || Task.isCancelled { break }
            }
        }
        guard failures.isEmpty else {
            throw MenuTidyManagementError.positionApplication(failures.joined(separator: "\n"))
        }
        return true
    }

    /// The system owns overflow on macOS 27. Exact weights put hidden items
    /// behind our measured boundary; neither a weight nor a spacer by itself
    /// proves concealment. The lifetime ledger preserves every original value.
    private func applyPositionHidingRules(requestedIDs: [String], confirmedRules: [ItemRule]? = nil) async throws -> Bool {
        guard let statusBar else { throw MenuBarAccessError.disappeared }
        let recovery = try positionStore.recoverPendingHiddenWrites()
        guard recovery.isComplete else {
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("上次隐藏操作仍有待恢复记录，请先恢复位置。"))
        }
        try checkOperationDeadline()
        try await scanNow()
        let controls = snapshots.filter { $0.ownIdentifier == "menu-tidy-toggle" }
        guard controls.count == 1, let controlID = controls.first?.id else { throw MenuBarAccessError.disappeared }
        let managedKeys = Set(positionStore.managedHiddenEntries.map(\.key))
        let priorTargets = verifiedPositionGroups.compactMap { id, group -> PositionHidingBatchTarget? in
            guard group != .visible, let evidence = verifiedPositionEvidence[id],
                  managedKeys.contains(evidence.key), let rule = rules.rule(for: id),
                  rule.visibility == group else { return nil }
            return PositionHidingBatchTarget(rule: rule, identity: evidence.identity,
                key: evidence.key, hadVerifiedReveal: true)
        }
        let requested = Set(requestedIDs)
        let displayedRules = items.filter { requested.contains($0.id) && $0.isAvailable && $0.canMove }.map { row in
            ItemRule(id: row.id, name: row.name, bundleIdentifier: row.bundleIdentifier, visibility: row.group)
        }
        guard let requestedRules = ManualArrangementRules.applicationRules(requestedIDs: requestedIDs,
            displayed: displayedRules, confirmed: confirmedRules) else { throw MenuBarAccessError.disappeared }
        let scope = HiddenStagingScope(previouslyManagedKeys: managedKeys, priorTargets: priorTargets,
            requestedRules: requestedRules, bootstrap: statusBar.positionHidingBlockerWidth == nil)
        let outcome: Result<Bool, Error>
        do {
            try await preflightPositionHidingTargets(controlID: controlID, statusBar: statusBar, scope: scope)
            try checkOperationDeadline()
            if scope.requestedRules.isEmpty {
                outcome = .success(true)
            } else {
                scope.didBeginApplication = true
                outcome = .success(try await applyStagedPositionHidingRules(requestedIDs: scope.requestedRules.map(\.id),
                    controlID: controlID, statusBar: statusBar, scope: scope))
            }
        } catch {
            if scope.didBeginApplication {
                invalidateHiddenPositionEvidence()
                for id in requestedIDs {
                    verifiedPositionGroups.removeValue(forKey: id)
                    verifiedPositionEvidence.removeValue(forKey: id)
                    actualGroups.removeValue(forKey: id)
                }
            } else {
                // A rejected read-only preflight does not invalidate unrelated
                // accepted groups. Still revoke proof changed by another app.
                await reconcileVerifiedPositionEvidence()
                actualGroups = verifiedPositionGroups
            }
            rebuildRows()
            outcome = .failure(error)
        }
        let layoutChanged = await restoreUnverifiedStagedHiddenPositions(scope)
        await access.discardBackgroundPositionCandidates(scope.preparedCandidates)
        switch outcome {
        case .success(let result):
            guard !layoutChanged else {
                throw MenuTidyManagementError.positionApplication(LocalizedMessage("恢复未确认项目后菜单栏布局已改变，隐藏选择已保留为待应用，请重新应用。"))
            }
            return result
        case .failure(let error): throw error
        }
    }

    @MainActor
    private final class HiddenStagingScope {
        let previouslyManagedKeys: Set<String>
        let priorTargets: [PositionHidingBatchTarget]
        var requestedRules: [ItemRule]
        let bootstrap: Bool
        var didBeginApplication = false
        var preparedCandidates: [MenuBarPositionCandidate] = []
        var newlyStagedKeysByID: [String: String] = [:]
        var stagedTargets: [String: PositionHidingBatchTarget] = [:]
        var confirmedIDs: Set<String> = []

        init(previouslyManagedKeys: Set<String>, priorTargets: [PositionHidingBatchTarget],
            requestedRules: [ItemRule], bootstrap: Bool) {
            self.previouslyManagedKeys = previouslyManagedKeys
            self.priorTargets = priorTargets
            self.requestedRules = requestedRules
            self.bootstrap = bootstrap
        }
    }

    private struct PositionHidingBatchTarget {
        let rule: ItemRule
        let identity: ObservedItemGroupHistory.Identity
        let key: String
        var hadVerifiedReveal: Bool

        func matches(_ candidate: MenuBarPositionCandidate) -> Bool {
            candidate.id == rule.id && candidate.key == key && candidate.processIdentifier == identity.pid &&
                candidate.launchTime == identity.launchTime && candidate.bundleIdentifier == identity.bundleIdentifier
        }
    }

    /// A menu host can rebuild its child list during a layout change. Retry
    /// only an incomplete read, before any mutation or candidate is returned.
    /// Ambiguous keys, replaced objects and changed owners remain failures.
    private func prepareStablePositionCandidates(ids: [String]) async throws -> [MenuBarPositionCandidate] {
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                return try await access.prepareBackgroundPositionCandidates(ids: ids,
                    positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
            } catch let error as MenuBarPositionBindingError where error.reason == .incompleteSource && attempt < 2 {
                Self.diagnosticLogger.notice("backgroundPositionBinding incompleteReadRetry=\(attempt + 1)")
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        throw MenuBarAccessError.rejected
    }

    /// Fail before the first target write when the boundary host, a source, or
    /// an exact preference key is unavailable. Ordinary Apply never probes unknown
    /// keys by repeatedly moving an application to discover its identity.
    private func preflightPositionHidingTargets(controlID: String, statusBar: StatusBarController,
        scope: HiddenStagingScope) async throws {
        let deadline = min(operationDeadline ?? .infinity, ProcessInfo.processInfo.systemUptime + 4)
        func checkPreflight() throws {
            try checkOperationDeadline()
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw MenuTidyManagementError.positionApplication(LocalizedMessage("系统未能及时完成检查，尚未修改本次图标位置。请稍后刷新列表。"))
            }
        }
        try checkPreflight()
        scope.preparedCandidates = try await prepareStablePositionCandidates(ids: [controlID])
        let requestedRules = scope.requestedRules
        var supportedIDs: Set<String> = []
        var issues: [String: LocalizedMessage] = [:]
        for (index, rule) in requestedRules.enumerated() {
            try checkPreflight()
            managementMessage = LocalizedMessage("正在检查 \(index + 1)/\(requestedRules.count)：\(rule.name)")
            do {
                let candidate = try await prepareStablePositionCandidates(ids: [rule.id])
                scope.preparedCandidates += candidate
                if rule.visibility != .visible { try await access.validateItemActionSupport(id: rule.id) }
                try checkPreflight()
                supportedIDs.insert(rule.id)
                itemsNeedingPositionKeyResolution.remove(rule.id)
            } catch let error as MenuBarPositionBindingError {
                // Cancellation and exhausted time are operation outcomes, not
                // evidence that an application is unsupported.
                try checkPreflight()
                if error.reason == .cancelled { throw MenuBarAccessError.cancelled }
                if error.reason == .ambiguousKey { itemsNeedingPositionKeyResolution.insert(rule.id) }
                issues[rule.id] = error.reason == .ambiguousKey
                    ? LocalizedMessage("此应用有多个位置记录。点击“识别并连接”可确认当前图标对应的记录，再完成设置。")
                    : error.localizedMessage
            } catch let error as MenuBarAccessError {
                try checkPreflight()
                switch error {
                case .actionUnavailable, .actionRejected:
                    issues[rule.id] = LocalizedMessage("此图标暂未提供可用的托盘打开接口，未将它隐藏。可保留常驻菜单栏后直接使用。")
                default: throw error
                }
            }
        }
        guard let plan = BatchApplicationPlan(requestedIDs: requestedRules.map(\.id),
            supportedIDs: supportedIDs, issues: issues), plan.uninspectedIDs.isEmpty else {
            throw MenuBarAccessError.disappeared
        }
        // A one-item placement must not erase another source's diagnosis.
        for rule in requestedRules { itemApplicationIssues.removeValue(forKey: rule.id) }
        itemApplicationIssues.merge(issues) { _, current in current }
        let actionable = Set(plan.actionableIDs)
        scope.requestedRules = requestedRules.filter { actionable.contains($0.id) }
        // A skipped existing hidden item still needs final proof. Never drop
        // its recovery record merely to allow the rest of the batch through.
        let accountableKeys = Set(scope.priorTargets.map(\.key))
            .union(scope.preparedCandidates.filter { actionable.contains($0.id) }.map(\.key))
        guard scope.previouslyManagedKeys.isSubset(of: accountableKeys) else {
            let message: LocalizedMessage = LocalizedMessage("现有隐藏项中仍有无法确认身份的项目，请先恢复原排序，再应用支持的分类。选择已保留。")
            positionLayoutRecoveryNeeded = true
            positionRecoveryMessage = message
            throw MenuTidyManagementError.positionApplication(message)
        }
        guard !scope.requestedRules.isEmpty else { return }
        for prior in scope.priorTargets where !actionable.contains(prior.rule.id) {
            try checkPreflight()
            do {
                let candidates = try await prepareStablePositionCandidates(ids: [prior.rule.id])
                scope.preparedCandidates += candidates
                guard candidates.count == 1, let candidate = candidates.first,
                      prior.matches(candidate) else { throw MenuBarAccessError.disappeared }
            } catch {
                try checkPreflight()
                throw MenuTidyManagementError.positionApplication(LocalizedMessage("现有隐藏项「\(prior.rule.name)」的身份无法重新确认，尚未修改本次图标。请先恢复原排序，再重新应用。"))
            }
        }
        let visibleIDs = Set(scope.requestedRules.filter { $0.visibility == .visible }.map(\.id))
        let restoringKeys = Set(scope.preparedCandidates.filter { visibleIDs.contains($0.id) }.map(\.key))
        let needsBoundary = !scope.previouslyManagedKeys.subtracting(restoringKeys).isEmpty ||
            scope.requestedRules.contains { $0.visibility != .visible }
        // Restoring the last hidden item removes the blocker. A broken current
        // hiding boundary must not prevent that request from making it visible.
        if needsBoundary {
            try checkPreflight()
            guard let dividerID = snapshots.first(where: { $0.ownIdentifier == "menu-tidy-divider" })?.id else {
                throw MenuBarAccessError.disappeared
            }
            scope.preparedCandidates += try await prepareStablePositionCandidates(ids: [dividerID])
            let requested = statusBar.positionHidingBlockerRequestedWidth
            guard let frame = await access.currentOwnDividerHostFrame(),
                  statusBar.canPreparePositionHidingBlocker(verifiedFrame: frame, expectedRequestedWidth: requested) else {
                throw MenuTidyManagementError.positionApplication(LocalizedMessage("当前菜单栏的隐藏边界尚不可用，尚未修改图标位置。请先关闭菜单弹窗，再刷新列表。"))
            }
        }
        var keys: Set<String> = []
        for rule in scope.requestedRules {
            try checkPreflight()
            guard let target = scope.preparedCandidates.first(where: { $0.id == rule.id }),
                  let identity = draftSessionIdentity(for: rule.id), keys.insert(target.key).inserted else {
                throw MenuBarAccessError.disappeared
            }
            var expected = PositionHidingBatchTarget(rule: rule, identity: identity,
                key: target.key, hadVerifiedReveal: scope.priorTargets.contains { $0.matches(target) && $0.hadVerifiedReveal })
            guard expected.matches(target) else { throw MenuBarAccessError.disappeared }
            if rule.visibility != .visible {
                // A currently visible source already supplies the transition
                // seed and footprint. Do not hide/reveal/hide it just to take a
                // screenshot before finally applying its requested group.
                let inspection = await access.inspectVisibility(id: rule.id)
                if inspection.centerHit, let frame = await access.verifiedVisibleHostFrame(id: rule.id) {
                    expected.hadVerifiedReveal = true
                    verifiedHostedFootprints[rule.id] = VerifiedHostedFootprint(identity: identity, width: frame.width)
                }
                if expected.hadVerifiedReveal || !scope.bootstrap {
                    try await access.ensureSystemModuleContinuityBeforeHiding(id: rule.id)
                }
            }
            scope.stagedTargets[rule.id] = expected
        }
        try checkPreflight()
        try await access.validateBackgroundPositionCandidates(scope.preparedCandidates,
            positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
        try checkPreflight()
    }

    private func stageRequestedHiddenPositions(requestedIDs: [String], controlID: String,
        scope: HiddenStagingScope, failures: inout [LocalizedMessage]) async throws -> [String: String] {
        var stagedKeys: [String: String] = [:]
        for id in requestedIDs {
            try checkOperationDeadline()
            guard let expected = scope.stagedTargets[id], expected.rule.visibility != .visible else { continue }
            let candidates = scope.preparedCandidates.filter { $0.id == id || $0.id == controlID }
            do {
                guard let target = candidates.first(where: { $0.id == id }), expected.matches(target),
                      draftSessionIdentity(for: id) == expected.identity else { throw MenuBarAccessError.disappeared }
                try await access.validateBackgroundPositionCandidates(candidates,
                    positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
                try checkOperationDeadline()
                stagedKeys[id] = target.key
                if !scope.previouslyManagedKeys.contains(target.key) {
                    scope.newlyStagedKeysByID[id] = target.key
                }
                let result = try positionStore.hide(key: target.key)
                guard result.isComplete else { throw MenuBarAccessError.rejected }
            } catch {
                await refreshAfterHiddenFailure(error)
                failures.append(LocalizedMessage("「\(expected.rule.name)」暂未准备好隐藏：\(error.localizedMessage)"))
                // An unexpected runtime change stops this batch immediately.
                // The enclosing scope restores every unaccepted new write.
                break
            }
        }
        return stagedKeys
    }

    private func applyStagedPositionHidingRules(requestedIDs: [String], controlID: String,
        statusBar: StatusBarController, scope: HiddenStagingScope) async throws -> Bool {
        var failures: [LocalizedMessage] = []
        let stagedKeys = try await stageRequestedHiddenPositions(requestedIDs: requestedIDs,
            controlID: controlID, scope: scope, failures: &failures)
        guard failures.isEmpty else {
            throw MenuTidyManagementError.positionApplication(failures.joined(separator: "\n"))
        }
        if !stagedKeys.isEmpty {
            try await completeHiddenLayoutRefresh(true)
            // A bootstrap source without a measured footprint still needs a
            // narrow divider for its first reveal. Otherwise fit immediately
            // against the real staged layout, before per-item processing.
            if !scope.bootstrap || scope.stagedTargets.values.allSatisfy({
                $0.rule.visibility == .visible || $0.hadVerifiedReveal
            }) {
                try await fitPositionHidingBlocker()
            }
        }
        var completedTargets: [String: PositionHidingBatchTarget] = [:]
        for (index, rule) in scope.requestedRules.enumerated() {
            let id = rule.id
            try checkOperationDeadline()
            managementMessage = LocalizedMessage("正在应用 \(index + 1)/\(scope.requestedRules.count)：\(rule.name)")
            if rule.visibility != .visible, let expected = scope.stagedTargets[id], expected.hadVerifiedReveal {
                // The exact source was seen before staging. The final batch
                // proves its disappearance; an extra reveal and capture adds
                // no grouping evidence and needlessly disturbs native layout.
                completedTargets[id] = expected
                continue
            }
            var candidates: [MenuBarPositionCandidate] = []
            var managedKey: String? = stagedKeys[id]
            do {
                candidates = try await prepareStablePositionCandidates(ids: [id, controlID])
                guard let target = candidates.first(where: { $0.id == id }),
                      let control = candidates.first(where: { $0.id == controlID }),
                      let identity = draftSessionIdentity(for: id) else { throw MenuBarAccessError.disappeared }
                var expected = scope.stagedTargets[id] ?? PositionHidingBatchTarget(rule: rule,
                    identity: identity, key: target.key, hadVerifiedReveal: false)
                guard expected.identity == identity, expected.matches(target) else { throw MenuBarAccessError.disappeared }
                managedKey = target.key
                managementMessage = LocalizedMessage("正在整理「\(rule.name)」，不会移动鼠标。")
                if rule.visibility == .visible {
                    if positionStore.managedHiddenEntries.contains(where: { $0.key == target.key }) {
                        let result = try positionStore.restoreHidden(key: target.key)
                        guard result.isComplete else { throw MenuBarAccessError.rejected }
                        try await completeHiddenLayoutRefresh(result.requiresLayoutRefresh)
                    }
                    // A restored native position may still be in system overflow.
                    // Explicitly place a requested visible item beside our control.
                    let visible = await access.inspectVisibility(id: id)
                    if !visible.centerHit {
                        try await performStoredPositionMove(target, before: control, validating: candidates) {
                            _ = try await self.waitForPositionVisibility(id: id, visible: true, candidates: candidates)
                        }
                    }
                    // With no new move, the final two full-batch observations
                    // provide the fresh proof. Do not rescan the entire menu
                    // bar for every already-visible item here.
                } else {
                    guard scope.bootstrap || statusBar.positionHidingBlockerWidth != nil else {
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("原有隐藏边界已失效，本次操作已停止，请重新应用分组。"))
                    }
                    try await access.validateBackgroundPositionCandidates(candidates,
                        positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
                    let hidden = try positionStore.hide(key: target.key)
                    try await completeHiddenLayoutRefresh(hidden.requiresLayoutRefresh)
                    guard hidden.isComplete else { throw MenuBarAccessError.rejected }
                    // Bootstrap captures while the divider is still narrow.
                    // With an existing blocker, the helper reserves this exact
                    // item's measured footprint without clearing that blocker.
                    let revealed = try await temporarilyRevealManagedItem(id: id, key: target.key, before: control.key)
                    guard revealed.isComplete else { throw MenuBarAccessError.rejected }
                    try await completeHiddenLayoutRefresh(revealed.requiresLayoutRefresh)
                    let visibleFrame = try await waitForPositionVisibility(id: id, visible: true, candidates: candidates)
                    guard draftSessionIdentity(for: id) == expected.identity else { throw MenuBarAccessError.disappeared }
                    expected.hadVerifiedReveal = true
                    _ = visibleFrame // Actual visibility is required; screenshot availability is independent.
                    let concealed = try restoreTemporaryManagedItem(key: target.key)
                    guard concealed.isComplete else { throw MenuBarAccessError.rejected }
                    try await statusBar.refreshPreferredPositions()
                    if !scope.bootstrap {
                        _ = try await waitForPositionVisibility(id: id, visible: false, candidates: candidates,
                            hadVerifiedReveal: expected.hadVerifiedReveal)
                    }
                }
                guard draftSessionIdentity(for: id) == expected.identity else { throw MenuBarAccessError.disappeared }
                completedTargets[id] = expected
                Self.diagnosticLogger.notice("positionHiding capturePrepared=true hidden=\(rule.visibility != .visible) bootstrap=\(scope.bootstrap)")
            } catch {
                let originalError = error
                await refreshAfterHiddenFailure(error)
                // End an outstanding single-item presentation before the
                // wrapper restores every newly staged item in this batch.
                if let key = managedKey {
                    do {
                        let cleanup = Task { @MainActor in
                            guard self.positionStore.managedHiddenEntries.contains(where: { $0.key == key }) else { return }
                            let recovery = try self.restoreTemporaryManagedItem(key: key)
                            try await self.completeHiddenLayoutRefresh(recovery.requiresLayoutRefresh)
                            guard recovery.isComplete else { throw MenuBarAccessError.rejected }
                        }
                        try await cleanup.value
                    } catch {
                        await refreshAfterHiddenFailure(error)
                        positionLayoutRecoveryNeeded = true
                        positionRecoveryMessage = LocalizedMessage("位置恢复尚未完成：\(error.localizedMessage)")
                    }
                }
                await access.discardBackgroundPositionCandidates(candidates)
                throw MenuTidyManagementError.positionApplication("「\(rule.name)」：\(originalError.localizedMessage)")
            }
            await access.discardBackgroundPositionCandidates(candidates)
            try checkOperationDeadline()
            guard !positionLayoutRecoveryNeeded else { throw MenuBarAccessError.rejected }
        }
        guard Set(completedTargets.keys) == Set(requestedIDs) else { throw MenuBarAccessError.disappeared }
        // No temporary preference writes follow this final fit. Earlier
        // successful captures did not commit a rule or remove a user draft.
        managementMessage = LocalizedMessage("正在确认全部图标的最终显示结果…")
        if !positionStore.managedHiddenEntries.isEmpty { try await fitPositionHidingBlocker() }
        var expected = Dictionary(uniqueKeysWithValues: scope.priorTargets.map { ($0.rule.id, $0) })
        expected.merge(completedTargets) { _, requested in requested }
        let evidence = try await verifyFinalHiddenPositions(expected: expected)
        try Task.checkCancellation()
        try commitPositionHidingBatch(expected: expected, evidence: evidence, scope: scope)
        return true
    }

    /// Main-actor synchronous acceptance: all identities and values must still
    /// match final proof before any rule or draft is changed.
    private func commitPositionHidingBatch(expected: [String: PositionHidingBatchTarget],
        evidence: [String: VerifiedPositionEvidence], scope: HiddenStagingScope) throws {
        let positions = try positionStore.readPositions()
        guard Set(evidence.keys) == Set(expected.keys), expected.allSatisfy({ id, target in
            guard let proof = evidence[id] else { return false }
            return proof.identity == target.identity && proof.key == target.key &&
                positions[target.key] == proof.value && draftSessionIdentity(for: id) == target.identity
        }) else { throw MenuBarAccessError.disappeared }
        for (id, target) in expected {
            verifiedPositionGroups[id] = target.rule.visibility
            verifiedPositionEvidence[id] = evidence[id]
            actualGroups[id] = target.rule.visibility
        }
        for rule in scope.requestedRules {
            rules.set(rule)
            itemApplicationIssues.removeValue(forKey: rule.id)
            pendingDrafts.removeVerified(rule, sessionIdentity: expected[rule.id]?.identity)
        }
        persistRules()
        persistDrafts()
        scope.confirmedIDs = Set(scope.requestedRules.map(\.id))
        rebuildRows()
        refreshIconImageDiagnostics()
        Self.diagnosticLogger.notice("positionHiding applicationVerified=true committed=\(scope.confirmedIDs.count) bootstrap=\(scope.bootstrap)")
    }

    /// A batch can stop before reaching newly staged items, or a final check
    /// can invalidate an earlier success. Restore only this batch's unaccepted
    /// additions; an existing managed item never becomes owned by this cleanup.
    /// Run independently of cancellation so a stopped apply still restores its
    /// durable intent, and retain unresolved records instead of deleting them.
    private func restoreUnverifiedStagedHiddenPositions(_ scope: HiddenStagingScope) async -> Bool {
        let retainedKeys = Set(scope.newlyStagedKeysByID.compactMap { id, key -> String? in
            guard scope.confirmedIDs.contains(id),
                  let group = verifiedPositionGroups[id], group != .visible,
                  verifiedPositionEvidence[id]?.key == key else { return nil }
            return key
        })
        let restoring = scope.newlyStagedKeysByID.filter {
            !scope.previouslyManagedKeys.contains($0.value) && !retainedKeys.contains($0.value)
        }
        guard !restoring.isEmpty else { return false }
        let cleanup = Task { @MainActor in
            var failed = 0
            var layoutChanged = false
            for key in Set(restoring.values).sorted() {
                guard self.positionStore.managedHiddenEntries.contains(where: { $0.key == key }) else { continue }
                do {
                    let result = try self.positionStore.restoreHidden(key: key)
                    if result.requiresLayoutRefresh {
                        layoutChanged = true
                        self.invalidateHiddenPositionEvidence()
                    }
                    try await self.completeHiddenLayoutRefresh(result.requiresLayoutRefresh)
                    guard result.isComplete else { throw MenuBarAccessError.rejected }
                } catch {
                    if (error as? MenuBarPositionStore.StoreFailure)?.requiresLayoutRefresh == true {
                        layoutChanged = true
                        self.invalidateHiddenPositionEvidence()
                    }
                    await self.refreshAfterHiddenFailure(error)
                    failed += 1
                }
            }
            for id in restoring.keys {
                self.verifiedPositionGroups.removeValue(forKey: id)
                self.verifiedPositionEvidence.removeValue(forKey: id)
                self.actualGroups.removeValue(forKey: id)
            }
            if failed > 0 {
                self.positionLayoutRecoveryNeeded = true
                self.positionRecoveryMessage = LocalizedMessage("本次预隐藏中有 \(failed) 项尚未恢复，已保留位置记录；请重试恢复。")
            }
            self.rebuildRows()
            Self.diagnosticLogger.notice("positionHiding stagedCleanup attempted=\(Set(restoring.values).count) unresolved=\(failed) layoutChanged=\(layoutChanged) previouslyManagedPreserved=true")
            return layoutChanged
        }
        return await cleanup.value
    }

    /// Hidden observations belong to the layout in which they were obtained.
    /// Restoring another item or clearing the boundary invalidates that layout,
    /// while saved choices and lifetime recovery records must remain intact.
    private func invalidateHiddenPositionEvidence() {
        let hiddenIDs = Set(verifiedPositionGroups.filter { $0.value != .visible }.keys)
            .union(actualGroups.filter { $0.value != .visible }.keys)
        for id in hiddenIDs {
            verifiedPositionGroups.removeValue(forKey: id)
            verifiedPositionEvidence.removeValue(forKey: id)
            actualGroups.removeValue(forKey: id)
        }
        rebuildRows()
    }

    /// A successful per-item operation can be invalidated by a later layout.
    /// Check the entire managed set again at the final layout before accepting
    /// the batch. Stored weights and earlier observations are not visibility.
    private func verifyFinalHiddenPositions(expected: [String: PositionHidingBatchTarget]) async throws
        -> [String: VerifiedPositionEvidence] {
        guard let controlID = snapshots.first(where: { $0.ownIdentifier == "menu-tidy-toggle" })?.id else {
            throw MenuBarAccessError.disappeared
        }
        var passed = false
        defer {
            Self.diagnosticLogger.notice("positionHiding finalBatchVerified=\(passed) checked=\(expected.count)")
        }
        let hiddenKeys = Set(expected.values.filter { $0.rule.visibility != .visible }.map(\.key))
        guard !expected.isEmpty, Set(expected.values.map(\.key)).count == expected.count,
              Set(positionStore.managedHiddenEntries.map(\.key)) == hiddenKeys else {
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("受管理隐藏项尚未全部取得明确的验证目标，不能确认整批已生效。"))
        }
        // Two complete rounds share two scans. The previous implementation
        // performed a separate five-second polling loop (and boundary fit) for
        // every item before starting a final pass, multiplying batch latency.
        var evidence: [String: VerifiedPositionEvidence] = [:]
        for round in 0..<2 {
            try checkOperationDeadline()
            if round > 0 { try await Task.sleep(for: .milliseconds(120)) }
            try await scanNow()
            var currentRound: [String: VerifiedPositionEvidence] = [:]
            for id in expected.keys.sorted() {
                try checkOperationDeadline()
                guard let target = expected[id] else { throw MenuBarAccessError.disappeared }
                let current = try await verifyPositionHidingBatchTarget(target, controlID: controlID, waitForStable: false)
                if round > 0 {
                    guard let previous = evidence[id], current.identity == previous.identity,
                          current.key == previous.key, current.value == previous.value else {
                        throw MenuBarAccessError.rejected
                    }
                }
                currentRound[id] = current
            }
            evidence = currentRound
        }
        passed = true
        return evidence
    }

    private func verifyPositionHidingBatchTarget(_ expected: PositionHidingBatchTarget, controlID: String,
        waitForStable: Bool) async throws -> VerifiedPositionEvidence {
        let id = expected.rule.id
        var candidates: [MenuBarPositionCandidate] = []
        do {
            candidates = try await access.prepareBackgroundPositionCandidates(ids: [id, controlID],
                positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
            guard let target = candidates.first(where: { $0.id == id }), expected.matches(target),
                  draftSessionIdentity(for: id) == expected.identity else { throw MenuBarAccessError.disappeared }
            let visible = expected.rule.visibility == .visible
            if waitForStable {
                _ = try await waitForPositionVisibility(id: id, visible: visible, candidates: candidates,
                    hadVerifiedReveal: expected.hadVerifiedReveal)
            }
            let positions = try positionStore.readPositions()
            try await access.validateBackgroundPositionCandidates(candidates,
                positions: positions, owners: menuBarScanInputs().owners)
            guard draftSessionIdentity(for: id) == expected.identity,
                  let value = positions[target.key] else { throw MenuBarAccessError.disappeared }
            let inspection = await access.inspectVisibility(id: id)
            let reference = await access.inspectVisibility(id: controlID)
            guard reference.centerHit else { throw MenuBarAccessError.invalidGeometry }
            if visible {
                guard inspection.centerHit, let frame = inspection.frame, let controlFrame = reference.frame,
                      frame.width > 0, frame.width <= 120, sameDisplay(frame, controlFrame),
                      abs(frame.midY - controlFrame.midY) < 8 else { throw MenuBarAccessError.invalidGeometry }
            } else {
                guard let held = positionStore.managedHiddenEntries.first(where: { $0.key == target.key }),
                      held.mode == .hidden, !held.recoveryPending, value == held.hiddenValue,
                      held.lastAppWrite == held.hiddenValue, !inspection.centerHit,
                      await access.inspectPositionHidden(candidate: target,
                        allowVerifiedHostWindow: expected.hadVerifiedReveal) == true else {
                    throw MenuBarAccessError.invalidGeometry
                }
            }
            await access.discardBackgroundPositionCandidates(candidates)
            return VerifiedPositionEvidence(identity: expected.identity, key: target.key, value: value)
        } catch {
            await access.discardBackgroundPositionCandidates(candidates)
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("「\(expected.rule.name)」未通过整批最终验证：\(error.localizedMessage)"))
        }
    }

    /// A failed store operation may still have changed (or restored) a value.
    /// Refresh our own item even when the calling task was cancelled so the
    /// native host does not keep displaying a stale intermediate layout.
    private func refreshAfterHiddenFailure(_ error: Error) async {
        guard (error as? MenuBarPositionStore.StoreFailure)?.requiresLayoutRefresh == true else { return }
        do { try await completeHiddenLayoutRefresh(true) }
        catch {
            positionLayoutRecoveryNeeded = true
            positionRecoveryMessage = LocalizedMessage("系统排序已写入恢复记录，但菜单栏刷新未完成：\(error.localizedMessage)")
        }
    }

    private func completeHiddenLayoutRefresh(_ required: Bool) async throws {
        // The preference may already equal its original value (for example,
        // after an external restore), so removing the final ledger entry can
        // require no write while our now-unneeded native blocker still exists.
        let removesBlocker = positionStore.managedHiddenEntries.isEmpty &&
            (statusBar?.positionHidingBlockerWidth != nil || activeBlockerReservation != nil)
        guard required || removesBlocker else { return }
        if positionStore.managedHiddenEntries.isEmpty {
            statusBar?.clearPositionHidingBlocker()
            activeBlockerReservation = nil
        }
        let previouslyNeeded = positionLayoutRecoveryNeeded
        positionLayoutRecoveryNeeded = true
        let cleanup = Task { @MainActor in
            guard let statusBar = self.statusBar else { throw MenuBarAccessError.disappeared }
            try await statusBar.refreshPreferredPositions()
        }
        try await cleanup.value
        positionLayoutRecoveryNeeded = previouslyNeeded
    }

    /// Only our own divider changes size. Position preferences stay journaled;
    /// host geometry is re-read after every asynchronous layout refresh.
    private func fitPositionHidingBlocker(reposition: Bool = true,
                                          budget: ManagementOperationBudget = .foreground) async throws {
        guard let statusBar, usesPositionHiding, !positionStore.managedHiddenEntries.isEmpty else { return }
        var transaction: MenuBarPositionStore.Transaction?
        var candidates: [MenuBarPositionCandidate] = []
        do {
            try checkOperationDeadline(budget: budget)
            if reposition {
                guard let dividerID = snapshots.first(where: { $0.ownIdentifier == "menu-tidy-divider" })?.id,
                      let controlID = snapshots.first(where: { $0.ownIdentifier == "menu-tidy-toggle" })?.id else {
                    throw MenuBarAccessError.disappeared
                }
                candidates = try await access.prepareBackgroundPositionCandidates(ids: [dividerID, controlID],
                    positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
                transaction = try positionStore.positionOwnDividerAtHiddenBoundary()
                if transaction != nil { try await statusBar.refreshPreferredPositions() }
            }
            var fitted = false
            for _ in 0..<3 {
                try checkOperationDeadline(budget: budget)
                let requested = statusBar.positionHidingBlockerRequestedWidth
                if let frame = await access.currentOwnDividerHostFrame(),
                   let plan = statusBar.positionHidingBlockerPlan(verifiedFrame: frame,
                       expectedRequestedWidth: requested) {
                    guard statusBar.setPositionHidingBlocker(verifiedFrame: frame,
                        expectedRequestedWidth: requested) else { throw MenuBarAccessError.invalidGeometry }
                    if plan == requested {
                        // No length changed. The strict host query already
                        // re-read this exact source and physical frame twice.
                        fitted = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(120))
                    if let actual = await access.currentOwnDividerHostFrame(),
                       actual.width >= statusBar.positionHidingBlockerRequestedWidth,
                       abs(actual.maxX - frame.maxX) <= 1 {
                        fitted = true
                        break
                    }
                }
                try await Task.sleep(for: .milliseconds(80))
            }
            guard fitted else {
                throw MenuTidyManagementError.positionApplication(LocalizedMessage("菜单栏布局尚未确认稳定，未能建立可靠的隐藏边界。本次选择已保留，可重新应用。"))
            }
            if let transaction { try positionStore.commit(transaction) }
            await access.discardBackgroundPositionCandidates(candidates)
        } catch {
            let originalError = error
            // A previous width cannot be reused after staging changed the set.
            // Clear it even when the divider weight already needed no write.
            statusBar.clearPositionHidingBlocker()
            invalidateHiddenPositionEvidence()
            let token = transaction ?? (error as? MenuBarPositionStore.StoreFailure)?.recoveryTransaction
            let cleanup = Task { @MainActor in
                var recoveryError: Error?
                if let token {
                    do {
                        let result = try self.positionStore.rollback(token)
                        guard result.isComplete else { throw MenuBarAccessError.rejected }
                    } catch { recoveryError = error }
                }
                do { try await statusBar.refreshPreferredPositions() }
                catch {
                    if recoveryError == nil { recoveryError = error }
                }
                if let recoveryError { throw recoveryError }
            }
            do { try await cleanup.value }
            catch {
                positionLayoutRecoveryNeeded = true
                positionRecoveryMessage = LocalizedMessage("隐藏边界恢复未完成：\(error.localizedMessage)")
            }
            await access.discardBackgroundPositionCandidates(candidates)
            throw originalError
        }
    }

    /// Keep the enclosing boundary in place while making room for one item.
    /// The cached footprint is a previously measured width, not new proof of
    /// visibility; callers must still verify the final native layout.
    private func temporarilyRevealManagedItem(id: String, key: String, before controlKey: String) async throws
        -> MenuBarPositionStore.HiddenMutationResult {
        guard let statusBar, statusBar.positionHidingBlockerWidth != nil else {
            return try positionStore.temporarilyReveal(key: key, before: controlKey)
        }
        guard activeBlockerReservation == nil,
              let footprint = verifiedHostedFootprints[id],
              footprint.identity == draftSessionIdentity(for: id),
              self.ownerIsCurrent(footprint.identity) else {
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("尚未取得此图标的实际占用宽度，暂不能单独显示。请先完成图标分组和采集。"))
        }
        try await fitPositionHidingBlocker(reposition: false)
        let requested = statusBar.positionHidingBlockerRequestedWidth
        guard let dividerFrame = await access.currentOwnDividerHostFrame(),
              let token = statusBar.beginPositionHidingBlockerReservation(targetHostWidth: footprint.width,
                  verifiedDividerFrame: dividerFrame, expectedRequestedWidth: requested) else {
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("当前菜单栏没有足够空间临时显示此图标，保留其他项目隐藏。"))
        }
        // No await between reserving space and the exact preference write.
        // Retain the token on a failed write until conditional cleanup succeeds.
        activeBlockerReservation = (key, token)
        return try positionStore.temporarilyReveal(key: key, before: controlKey)
    }

    private func restoreTemporaryManagedItem(key: String) throws -> MenuBarPositionStore.HiddenMutationResult {
        let result = try positionStore.restoreTemporaryReveal(key: key)
        if result.isComplete, let reservation = activeBlockerReservation, reservation.key == key {
            _ = statusBar?.endPositionHidingBlockerReservation(reservation.token)
            activeBlockerReservation = nil
        }
        return result
    }

    /// Only an explicit single-item retry may enter the bounded identification
    /// path. Ordinary placement, discovery and batch work remain read-only here.
    private func resolveAmbiguousPositionKeyIfNeeded(id: String) async throws {
        try checkOperationDeadline()
        try await scanNow()
        do {
            let candidates = try await prepareStablePositionCandidates(ids: [id])
            await access.discardBackgroundPositionCandidates(candidates)
            itemsNeedingPositionKeyResolution.remove(id)
            return
        } catch let error as MenuBarPositionBindingError where error.reason == .ambiguousKey {
            itemsNeedingPositionKeyResolution.insert(id)
        }
        let controls = snapshots.filter { $0.ownIdentifier == "menu-tidy-toggle" }
        guard controls.count == 1, let controlID = controls.first?.id else { throw MenuBarAccessError.disappeared }
        try await resolvePositionKey(id: id, controlID: controlID)
        itemsNeedingPositionKeyResolution.remove(id)
    }

    /// Some applications leave multiple autosave keys behind. A candidate is
    /// accepted only when the same original AX item visibly follows it to both
    /// sides of our control, and its exact original preference is restored.
    private func resolvePositionKey(id: String, controlID: String) async throws {
        guard let statusBar else { throw MenuBarAccessError.disappeared }
        let handle = try await access.prepareBackgroundPositionKeyChallenge(id: id, controlID: controlID,
            positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
        var transaction: MenuBarPositionStore.Transaction?
        do {
            for key in handle.candidateKeys {
                try checkOperationDeadline()
                guard !preparingToTerminate, !stopping,
                      !positionStore.managedHiddenEntries.contains(where: { $0.key == key }) else {
                    throw MenuBarAccessError.cancelled
                }
                var plan = try await access.beginBackgroundPositionKeyChallenge(handle, key: key,
                    positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
                var phase = MenuBarPositionKeyResolution.Phase.left
                while phase == .left || phase == .right {
                    let observingPhase = phase
                    positionLayoutRecoveryNeeded = true
                    transaction = try plan.placement == .before
                        ? positionStore.move(key: key, before: handle.controlKey)
                        : positionStore.move(key: key, after: handle.controlKey)
                    guard transaction?.writtenValues == plan.writtenValues else { throw MenuBarAccessError.rejected }
                    try await statusBar.refreshPreferredPositions()
                    let started = ProcessInfo.processInfo.systemUptime
                    let deadline = min(handle.deadline - 0.7, started + 3)
                    var retriedLayout = false
                    while phase == observingPhase && ProcessInfo.processInfo.systemUptime < deadline {
                        try checkOperationDeadline()
                        try await scanNow()
                        phase = try await access.observeBackgroundPositionKeyChallenge(handle,
                            positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
                        if phase == observingPhase {
                            if !retriedLayout && ProcessInfo.processInfo.systemUptime - started > 1 {
                                retriedLayout = true
                                try await statusBar.refreshPreferredPositions()
                            }
                            try await Task.sleep(for: .milliseconds(120))
                        }
                    }
                    // Each side uses a separate journal beginning at the exact
                    // original value, so a crash never preserves a probe slot.
                    guard let active = transaction else { throw MenuBarAccessError.rejected }
                    let restored = try positionStore.rollback(active)
                    try await statusBar.refreshPreferredPositions()
                    guard restored.isComplete else { throw MenuBarAccessError.rejected }
                    transaction = nil
                    positionLayoutRecoveryNeeded = false
                    if phase == observingPhase {
                        try await access.finishBackgroundPositionKeyChallengeAttempt(handle)
                        phase = .restoring
                    } else if phase == .right {
                        plan = try await access.backgroundPositionKeyChallengePlan(handle,
                            positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
                    }
                }
                if try await access.confirmBackgroundPositionKeyChallengeRestoration(handle,
                    originalValueRestored: true, layoutRefreshed: true,
                    positions: positionStore.readPositions(), owners: menuBarScanInputs().owners) != nil {
                    await access.discardBackgroundPositionKeyChallenge(handle)
                    return
                }
            }
            throw MenuBarPositionBindingError(id: id, reason: .ambiguousKey)
        } catch {
            let originalError = error
            let recovery = transaction ?? (error as? MenuBarPositionStore.StoreFailure)?.recoveryTransaction
            let refreshRequired = recovery != nil || positionLayoutRecoveryNeeded ||
                (error as? MenuBarPositionStore.StoreFailure)?.requiresLayoutRefresh == true
            let cleanup = Task { @MainActor in
                do {
                    let result = try recovery.map { try self.positionStore.rollback($0) }
                    if refreshRequired { try await statusBar.refreshPreferredPositions() }
                    guard result?.isComplete != false else { throw MenuBarAccessError.rejected }
                    self.positionLayoutRecoveryNeeded = false
                } catch {
                    await self.refreshAfterHiddenFailure(error)
                    self.positionLayoutRecoveryNeeded = true
                    self.positionRecoveryMessage = LocalizedMessage("确认图标身份后恢复原位置未完成：\(error.localizedMessage)")
                }
                self.pendingPositionRecoveries = self.positionStore.pendingTransactions
            }
            await cleanup.value
            await access.discardBackgroundPositionKeyChallenge(handle)
            throw originalError
        }
    }

    /// A hidden weight alone is insufficient: validate the retained source and
    /// owner on every observation, and require it to lose a real main-bar hit.
    /// This predicate is based on the installed three-stage macOS 27 experiment.
    private func waitForPositionVisibility(id: String, visible: Bool,
                                           candidates: [MenuBarPositionCandidate],
                                           until outerDeadline: TimeInterval? = nil,
                                           hadVerifiedReveal: Bool = false,
                                           budget: ManagementOperationBudget = .foreground) async throws -> CGRect? {
        guard let target = candidates.first(where: { $0.id == id }),
              let control = candidates.first(where: { $0.id != id }) else { throw MenuBarAccessError.disappeared }
        if usesPositionHiding, statusBar?.positionHidingBlockerWidth != nil {
            try await fitPositionHidingBlocker(reposition: false, budget: budget)
        }
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = budget.deadline(startedUptime: started, timeLimit: 3,
            operationDeadline: operationDeadline, outerDeadline: outerDeadline)
        var refreshedAgain = false
        var scanned = false
        var matches = 0
        var matchedFrame: CGRect?
        while ProcessInfo.processInfo.systemUptime < deadline {
            try checkOperationDeadline(budget: budget)
            // Fresh AX geometry/identity is read below on every observation.
            // Refresh the inventory once if native layout needs another nudge,
            // instead of enumerating every running app on each 120 ms poll.
            if !scanned {
                try await scanNow()
                scanned = true
            }
            let positions = try positionStore.readPositions()
            try await access.validateBackgroundPositionCandidates(candidates,
                positions: positions, owners: menuBarScanInputs().owners)
            if let held = positionStore.managedHiddenEntries.first(where: { $0.key == target.key }) {
                guard positions[target.key] == held.lastAppWrite,
                      visible || positions[target.key] == held.hiddenValue else { throw MenuBarAccessError.rejected }
            }
            let inspection = await access.inspectVisibility(id: id)
            let reference = await access.inspectVisibility(id: control.id)
            let agrees: Bool
            if visible, let frame = inspection.frame, let controlFrame = reference.frame {
                agrees = inspection.centerHit && reference.centerHit && frame.width > 0 && frame.width <= 120 &&
                    sameDisplay(frame, controlFrame) && abs(frame.midY - controlFrame.midY) < 8 &&
                    (matchedFrame == nil || matchedFrame == frame)
            } else if !visible {
                let held = positionStore.managedHiddenEntries.first(where: { $0.key == target.key })
                let confirmedHiddenWrite = held.map {
                    $0.mode == .hidden && !$0.recoveryPending && $0.lastAppWrite == $0.hiddenValue &&
                        positions[target.key] == $0.hiddenValue
                } == true
                let hidden = await access.inspectPositionHidden(candidate: target,
                    allowVerifiedHostWindow: hadVerifiedReveal && confirmedHiddenWrite)
                // An overflow placeholder can remain occupied by a different
                // item while this source is still visible at its host position.
                agrees = !inspection.centerHit && reference.centerHit && hidden == true
            } else { agrees = false }
            Self.diagnosticLogger.notice("positionHidingObservation requestedVisible=\(visible) hasEntry=\(inspection.hasEntry) targetFrame=\(inspection.frame.map(NSStringFromRect) ?? "nil", privacy: .public) targetHit=\(inspection.centerHit) controlHit=\(reference.centerHit) agrees=\(agrees)")
            if !agrees && !refreshedAgain && ProcessInfo.processInfo.systemUptime - started > 1 {
                refreshedAgain = true
                try await statusBar?.refreshPreferredPositions()
                scanned = false
            }
            matches = agrees ? matches + 1 : 0
            matchedFrame = inspection.frame
            if matches >= 2 {
                try Task.checkCancellation()
                try await access.validateBackgroundPositionCandidates(candidates,
                    positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
                if visible {
                    if let hostFrame = await access.verifiedVisibleHostFrame(id: id),
                       let identity = draftSessionIdentity(for: id) {
                        verifiedHostedFootprints[id] = VerifiedHostedFootprint(identity: identity, width: hostFrame.width)
                    } else { verifiedHostedFootprints.removeValue(forKey: id) }
                    if activeBlockerReservation != nil {
                        for (otherID, group) in verifiedPositionGroups where otherID != id && group != .visible {
                            if await access.inspectVisibility(id: otherID).centerHit {
                                throw MenuTidyManagementError.positionApplication(LocalizedMessage("临时显示时其他隐藏图标重新出现，已停止本次打开操作并准备恢复。"))
                            }
                        }
                    }
                }
                return matchedFrame
            }
            try await Task.sleep(for: .milliseconds(120))
        }
        throw MenuTidyManagementError.positionApplication(visible
            ? LocalizedMessage("图标尚未进入可操作的菜单栏位置，已停止本次操作。")
            : LocalizedMessage("尚未确认图标从主菜单栏隐藏，已保留原选择。"))
    }

    private func performStoredPositionMove(_ target: MenuBarPositionCandidate,
                                          before anchor: MenuBarPositionCandidate,
                                          validating candidates: [MenuBarPositionCandidate],
                                          verifyOrder: () async throws -> Void) async throws {
        try Task.checkCancellation()
        try await access.validateBackgroundPositionCandidates(candidates,
            positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
        var transaction: MenuBarPositionStore.Transaction?
        let originalTargetFrame = snapshots.first(where: { $0.id == target.id && $0.hasReliableGeometry })?.frame
        let pointerBefore = CGEvent(source: nil)?.location
        defer {
            let pointerAfter = CGEvent(source: nil)?.location
            Self.diagnosticLogger.notice("backgroundPositionStore pointerAvailable=\(pointerBefore != nil && pointerAfter != nil) pointerUnchanged=\(pointerBefore != nil && pointerBefore == pointerAfter)")
        }
        do {
            try Task.checkCancellation()
            guard !stopping, !preparingToTerminate else { throw MenuBarAccessError.cancelled }
            positionLayoutRecoveryNeeded = true
            transaction = try positionStore.move(key: target.key, before: anchor.key)
            Self.diagnosticLogger.notice("backgroundPositionStore writeReadbackConfirmed=true awaitingNativeOrder=true")
            guard let statusBar else { throw MenuBarAccessError.disappeared }
            try await statusBar.refreshPreferredPositions()
            try await verifyOrder()
            try await access.validateBackgroundPositionCandidates(candidates,
                positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
            try Task.checkCancellation()
            guard !stopping, !preparingToTerminate else { throw MenuBarAccessError.cancelled }
            if let transaction { try positionStore.commit(transaction) }
            positionLayoutRecoveryNeeded = false
            Self.diagnosticLogger.notice("backgroundPositionStore nativeOrderConfirmed=true committed=true")
        } catch {
            let originalError = error
            let storeFailure = error as? MenuBarPositionStore.StoreFailure
            let recovery = transaction ?? storeFailure?.recoveryTransaction
            let needsRefresh = transaction != nil || storeFailure?.requiresLayoutRefresh == true
            if !needsRefresh && recovery == nil { positionLayoutRecoveryNeeded = false }
            var recoveryIssue: LocalizedMessage?
            if let recovery {
                do {
                    let result = try positionStore.rollback(recovery)
                    if !result.isComplete {
                        pendingPositionRecoveries.append(recovery)
                        recoveryIssue = LocalizedMessage("位置在操作中被外部更改；已保留分类草稿和恢复记录，没有覆盖外部修改。")
                    }
                } catch {
                    if !pendingPositionRecoveries.contains(where: { $0.id == recovery.id }) {
                        pendingPositionRecoveries.append(recovery)
                    }
                    recoveryIssue = LocalizedMessage("恢复状态仍需检查：\(error.localizedMessage)")
                }
            }
            if needsRefresh {
                // An independent task permits cleanup after caller cancellation.
                // Even an internally completed rollback needs a host refresh.
                positionLayoutRecoveryNeeded = true
                if let originalTargetFrame { positionRecoveryFrames[target.id] = originalTargetFrame }
                if let statusBar {
                    let refresh = Task { try await statusBar.refreshPreferredPositions() }
                    switch await refresh.result {
                    case .success:
                        if originalTargetFrame != nil {
                            let verification = Task { try await self.verifyPositionRecoveryFrames() }
                            if case .success = await verification.result {
                                positionLayoutRecoveryNeeded = false
                                positionRecoveryFrames.removeAll()
                            }
                        }
                    case .failure(let error):
                        recoveryIssue = (recoveryIssue.map { $0 + " " } ?? "") + LocalizedMessage("菜单栏布局刷新未完成：\(error.localizedMessage)")
                    }
                } else {
                    recoveryIssue = (recoveryIssue.map { $0 + " " } ?? "") + LocalizedMessage("菜单栏入口不可用，布局刷新尚未完成。")
                }
                if positionLayoutRecoveryNeeded {
                    positionRecoveryMessage = recoveryIssue ?? LocalizedMessage("已尝试恢复原排序记录，但原生位置尚未确认。请检查当前布局，再重试恢复或保留当前布局。")
                }
            }
            if let recoveryIssue {
                throw MenuTidyManagementError.positionApplication(LocalizedMessage("实际排序未确认，\(recoveryIssue)"))
            }
            throw originalError
        }
    }

    private func verifyPositionRecoveryFrames() async throws {
        guard !positionRecoveryFrames.isEmpty else { throw MenuBarAccessError.invalidGeometry }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        var matches = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            try await scanNow()
            let restored = positionRecoveryFrames.allSatisfy { id, oldFrame in
                guard let item = snapshots.first(where: { $0.id == id && $0.hasReliableGeometry }) else { return false }
                return abs(item.frame.minX - oldFrame.minX) < 1 && abs(item.frame.minY - oldFrame.minY) < 1 &&
                    abs(item.frame.width - oldFrame.width) < 1 && abs(item.frame.height - oldFrame.height) < 1
            }
            matches = restored ? matches + 1 : 0
            if matches >= 2 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw MenuBarAccessError.invalidGeometry
    }

    private func verifyPositionPair(_ id: String, before anchorID: String) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var matches = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            try await scanNow()
            if let left = snapshots.first(where: { $0.id == id }),
               let right = snapshots.first(where: { $0.id == anchorID }),
               left.hasReliableGeometry, right.hasReliableGeometry,
               left.frame.maxX <= right.frame.minX, sameDisplay(left.frame, right.frame),
               abs(left.frame.midY - right.frame.midY) < 8 {
                matches += 1
                if matches >= 2 { return }
            } else { matches = 0 }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw MenuBarAccessError.invalidGeometry
    }

    private func anchorIDs() throws -> (control: String, regular: String, always: String) {
        func identifier(_ name: String) throws -> String {
            let matches = snapshots.filter { $0.ownIdentifier == name }
            guard matches.count == 1 else {
                throw MenuTidyManagementError.anchorCount(identifier: name, count: matches.count)
            }
            return matches[0].id
        }
        return try (identifier("menu-tidy-toggle"), identifier("menu-tidy-divider"), identifier("menu-tidy-always-divider"))
    }

    private func scanManagementAnchors() async throws {
        // Remote-hosted status views can be absent for one layout snapshot.
        // Retry reads before changing section geometry; never guess an anchor.
        for attempt in 0..<3 {
            try await scanNow()
            do { _ = try anchorIDs(); return }
            catch {
                if attempt == 2 { throw error }
                try await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func verify(id: String, group: ItemVisibility, anchors: (control: String, regular: String, always: String)) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var attempt = 0
        var consecutiveMatches = 0
        var lastFailure = MenuBarAccessError.invalidGeometry
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard !Task.isCancelled, !stopping else { throw MenuBarAccessError.cancelled }
            attempt += 1
            do {
                // Refresh the actor's AX entries as well as the value snapshots;
                // MenuBarAgent may replace hosted elements after a native move.
                try await scanNow()
            } catch {
                if Task.isCancelled || stopping { throw MenuBarAccessError.cancelled }
                throw error
            }
            guard !Task.isCancelled, !stopping else { throw MenuBarAccessError.cancelled }
            let targetItems = snapshots.filter { $0.id == id }
            let alwaysItems = snapshots.filter { $0.id == anchors.always && $0.ownIdentifier == "menu-tidy-always-divider" }
            let regularItems = snapshots.filter { $0.id == anchors.regular && $0.ownIdentifier == "menu-tidy-divider" }
            let withinDeadline = ProcessInfo.processInfo.systemUptime < deadline
            var observation = "untrusted-or-missing-geometry"
            if withinDeadline, targetItems.count == 1, alwaysItems.count == 1, regularItems.count == 1,
               let item = targetItems.first, let always = alwaysItems.first, let regular = regularItems.first,
               item.hasReliableGeometry, always.hasReliableGeometry, regular.hasReliableGeometry,
               always.frame.width > 0, always.frame.width <= 44,
               regular.frame.width > 0, regular.frame.width <= 44,
               always.frame.maxX <= regular.frame.minX,
               abs(always.frame.midY - regular.frame.midY) < 8, sameDisplay(always.frame, regular.frame),
               abs(item.frame.midY - regular.frame.midY) < 8, sameDisplay(item.frame, regular.frame) {
                let observed: ItemVisibility? = item.frame.maxX <= always.frame.minX ? .alwaysHidden :
                    (item.frame.minX >= always.frame.maxX && item.frame.maxX <= regular.frame.minX ? .collapsible :
                        (item.frame.minX >= regular.frame.maxX ? .visible : nil))
                if observed == group {
                    consecutiveMatches += 1
                    observation = "trusted-match"
                } else {
                    consecutiveMatches = 0
                    lastFailure = .rejected
                    observation = "trusted-order-mismatch"
                }
            } else {
                consecutiveMatches = 0
                lastFailure = .invalidGeometry
                if !withinDeadline { observation = "deadline-exceeded" }
            }
            let itemGeometry = verificationGeometrySummary(targetItems)
            let alwaysGeometry = verificationGeometrySummary(alwaysItems)
            let regularGeometry = verificationGeometrySummary(regularItems)
            // Geometry and static outcomes only: no target labels, IDs, or rules.
            Self.diagnosticLogger.notice("groupVerification attempt=\(attempt) outcome=\(observation, privacy: .public) consecutiveMatches=\(consecutiveMatches) item=\(itemGeometry, privacy: .public) always=\(alwaysGeometry, privacy: .public) regular=\(regularGeometry, privacy: .public)")
            if consecutiveMatches == 2 { return }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            do { try await Task.sleep(for: .seconds(min(0.1, remaining))) }
            catch { throw MenuBarAccessError.cancelled }
        }
        guard !Task.isCancelled, !stopping else { throw MenuBarAccessError.cancelled }
        throw lastFailure
    }

    private func verificationGeometrySummary(_ matches: [MenuBarItemSnapshot]) -> String {
        let geometry = matches.map { "\(NSStringFromRect($0.frame)) reliable=\($0.hasReliableGeometry)" }.joined(separator: "; ")
        return "count=\(matches.count) frames=[\(geometry)]"
    }

    private func menuBarScanInputs() -> (owners: [MenuBarOwner], bands: [CGRect]) {
        if let testingEnvironment {
            let owners = testingEnvironment.identities.values.map {
                MenuBarOwner(pid: $0.pid, bundleIdentifier: $0.bundleIdentifier, name: "Fixture", launchTime: $0.launchTime)
            }
            return (owners, [])
        }
        let allOwners = NSWorkspace.shared.runningApplications.map {
            MenuBarOwner(pid: $0.processIdentifier, bundleIdentifier: $0.bundleIdentifier,
                         name: $0.localizedName ?? "PID \($0.processIdentifier)", launchTime: MenuBarProcessIdentity.launchTime(for: $0) ?? 0)
        }
        let owners = allOwners
        let bands = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let bounds = CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
            return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(28, screen.safeAreaInsets.top, NSStatusBar.system.thickness))
        }
        return (owners, bands)
    }

    /// Keep the complete identity table for remote host references; only the
    /// selected owners receive a root AX inventory query this round.
    func incrementalScanOwners(from allOwners: [MenuBarOwner], discover: Bool,
                               forStartupRecovery: Bool = false) -> [MenuBarOwner] {
        let savedBundles = Set(rules.rules.values.compactMap(\.bundleIdentifier))
            .union(nativeTrayChoices.choices.keys)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        func rank(_ owner: MenuBarOwner) -> Int {
            if owner.pid == ownPID { return 0 }
            if owner.bundleIdentifier == "com.apple.MenuBarAgent" || owner.name == "MenuBarAgent" { return 1 }
            // Only observed items earn priority. Promoting every queried
            // process would turn bounded discovery into a full scan over time.
            if snapshotOwnerKeys[owner.pid] == ScanOwnerKey(owner) { return 2 }
            if owner.bundleIdentifier.map(savedBundles.contains) == true { return 3 }
            return 4
        }
        let sorted = allOwners.sorted {
            if rank($0) != rank($1) { return rank($0) < rank($1) }
            if $0.launchTime != $1.launchTime { return $0.launchTime > $1.launchTime }
            return $0.pid < $1.pid
        }
        // Only automatic startup retries omit the next unrelated batch. Keep
        // its backlog for the next healthy scan or an explicit refresh.
        let deferBackground = forStartupRecovery && widespreadStartupDenials
        let selected = scanSchedule.plan(current: sorted.map(ScanOwnerKey.init),
            priority: Set(sorted.filter { rank($0) < 4 }.map(ScanOwnerKey.init)).union(launchDiscovery.takeScanPriority()),
            discover: discover && !deferBackground)
        let byKey = Dictionary(sorted.map { (ScanOwnerKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        return selected.compactMap { byKey[$0] }
    }

    private func refreshTask(startupRead: MenuBarAccessibility.StartupRead?,
                             operation: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> {
        guard let startupRead else { return Task { await operation() } }
        return Task {
            await withTaskCancellationHandler {
                await operation()
            } onCancel: {
                startupRead.work.cancel()
            }
        }
    }

    private func scanNow(allowNativeOwnerRecovery: Bool = false, discover: Bool = false,
                         settlingStartupRelease: Bool = false, startupRead: MenuBarAccessibility.StartupRead? = nil,
                         startupAction: UUID? = nil) async throws {
        let sessionGeneration = desktopSessionGeneration
        try requireDesktopSession(generation: sessionGeneration)
        registerDepartedNativeOwners()
        if allowNativeOwnerRecovery && isRefreshing && !isApplying && !isActivatingPanelItem &&
            !isRecoveringPositions && !isArranging && !preparingToTerminate && !stopping &&
            positionRecoveryMessage == nil {
            try await restoreDepartedNativeOwnersBeforeScan()
            // The timer covered the normal settle interval, but an asynchronous
            // replacement may only just have committed. Wait only the remainder.
            if settlingStartupRelease, usesNativeAssessment,
               let committedAt = nativeAssessmentStore.lastPartialReleaseUptime {
                let remaining = Self.startupSettleRemaining(committedAt: committedAt, now: maintenanceUptime)
                let ready = startupReadiness?.matches(committed: committedAt, now: maintenanceUptime,
                    released: nativeDiscoveryRevealBundles, owners: currentRunningApplicationOwners(includeUnresolved: true)) == true
                if !ready { startupReadiness = nil }
                if remaining > 0, !ready {
                    try await Task.sleep(for: .seconds(remaining))
                    try requireDesktopSession(generation: sessionGeneration)
                    try checkOperationDeadline()
                } else if ready {
                    Self.diagnosticLogger.notice("nativeStartupRebind sourcesReady=true savedWait=\(remaining, privacy: .public)")
                }
            }
        } else {
            scheduleNativeOwnerRecoveryDiscoveryIfNeeded()
        }
        if let startupRead {
            await startupRead.work.value
            try requireDesktopSession(generation: sessionGeneration)
            try checkOperationDeadline()
        }
        anchorScanSequence += 1
        let scanID = anchorScanSequence
        let layoutGeneration = screenLayoutGeneration
        let membershipAtStart = runningApplicationKeys
        let (owners, bands) = menuBarScanInputs()
        let scanOwners = testingEnvironment.map { $0.enumerationOwners ?? owners }
            ?? incrementalScanOwners(from: owners, discover: discover, forStartupRecovery: settlingStartupRelease)
        let previousSnapshots = snapshots
        let previousSnapshotOwnerKeys = snapshotOwnerKeys
        let newSnapshots: [MenuBarItemSnapshot]
        let ownerReadFailures: [MenuBarOwnerReadFailure]
        let retainedStartupIDs: Set<String>
        let noValuePIDs: Set<pid_t>
        do {
            if let testingEnvironment {
                try await testingEnvironment.beforeScan?()
                newSnapshots = testingEnvironment.snapshots
                ownerReadFailures = testingEnvironment.ownerReadFailures
                retainedStartupIDs = Set(previousSnapshots.filter(\.startupObservation).map(\.id))
                    .union(suspendedStartupRows.values.map(\.id))
                noValuePIDs = testingEnvironment.noValuePIDs
            } else {
                newSnapshots = try await access.scan(owners: owners, menuBands: bands,
                    operationDeadline: self.operationDeadline,
                positions: usesNativeVisibility && !needsLegacyPositionRecovery ? [:] : ((try? positionStore.readPositions()) ?? [:]),
                retainHiddenIDs: Set(nativeVisibilityEvidence.filter {
                    $0.value.group != .visible && self.ownerIsCurrent($0.value.identity)
                }.keys),
                hiddenApplicationBundles: hiddenApplicationDiscoveryBundles,
                temporarilyRevealed: usesNativeAssessment ? nativeAssessmentStore.revealedBundles : [],
                enumerationOwners: scanOwners, startupRead: startupRead,
                confirmedStartupHidden: startupRead.map(confirmedStartupHidden) ?? [], startupAction: startupAction)
                (ownerReadFailures, retainedStartupIDs, noValuePIDs) = await access.scanState()
            }
        } catch {
            logOwnAnchors(nil, scanID: scanID)
            throw error
        }
        logOwnAnchors(newSnapshots, scanID: scanID)
        try requireDesktopSession(generation: sessionGeneration)
        guard !stopping, !Task.isCancelled, scanID == anchorScanSequence,
              layoutGeneration == screenLayoutGeneration else { throw MenuBarAccessError.cancelled }
        // A process can exit while AX scanning is suspended. Retain its
        // recovery intent before reconciliation discards the old evidence.
        registerDepartedNativeOwners()
        scheduleNativeOwnerRecoveryDiscoveryIfNeeded()
        let currentOwnerKeys = Set(owners.map(ScanOwnerKey.init))
        let scannedOwnerKeys = Set(scanOwners.map(ScanOwnerKey.init))
        // A scanned host can return remote items owned by an unscanned app.
        // Those current observations replace the old rows with the same IDs.
        // Also heal duplicates retained from earlier incremental scans. The AX
        // scanner already publishes its current inventory uniquely by ID.
        let previousActualGroups = actualGroups
        let previousNativeEvidence = nativeVisibilityEvidence
        let previousMissingOwners = missingHiddenIconOwners
        var published = false
        defer {
            if !published {
                snapshots = previousSnapshots
                snapshotOwnerKeys = previousSnapshotOwnerKeys
                missingHiddenIconOwners = previousMissingOwners
                actualGroups = previousActualGroups
                nativeVisibilityEvidence = previousNativeEvidence
            }
        }
        var publishedIDs = Set(newSnapshots.map(\.id))
        // A retained source can bridge concealment, never an explicit denial.
        // An actual new source from this scan (including a sibling) still wins.
        let deniedOwners = Set(ownerReadFailures.filter { $0.error == AXError.apiDisabled.rawValue }
            .map { ScanOwnerKey($0.owner) })
        let observedBundlesThisScan = Set(newSnapshots.compactMap(\.bundleIdentifier))
        var pendingStartup = suspendedStartupRows
        for row in previousSnapshots where row.startupObservation {
            if let key = previousSnapshotOwnerKeys[row.processIdentifier] { pendingStartup[key] = row }
        }
        var nextSuspended: [ScanOwnerKey: MenuBarItemSnapshot] = [:]
        var startupRows: [MenuBarItemSnapshot] = []
        var resumedStartupRow = false
        var invalidated = deniedStartupOwners
        let hiddenChoices = nativeTrayChoices.hiddenBundles
        // A click may already have replaced the launch row with a live
        // source. A denial invalidates either representation, including
        // during a temporary reveal. Never retain its reference for reuse.
        for key in deniedOwners where currentOwnerKeys.contains(key) {
            guard let bundle = key.bundleIdentifier, hiddenChoices.contains(bundle),
                  !observedBundlesThisScan.contains(bundle), nativeTargetIsManaged(.application(bundle: bundle)),
                  pendingStartup[key] != nil || previousNativeEvidence.values.contains(where: {
                      $0.target == .application(bundle: bundle) && ScanOwnerKey($0.identity) == key
                  }) else { continue }
            invalidated.insert(key)
        }
        let uniqueTargets = pendingStartup.isEmpty && invalidated.isEmpty ? Set<ScanOwnerKey>() : Set(
            MenuBarStartupSources.targets(owners: owners,
                hiddenBundles: hiddenChoices.subtracting(observedBundlesThisScan)).map(ScanOwnerKey.init))
        for (key, row) in pendingStartup {
            guard currentOwnerKeys.contains(key), let bundle = key.bundleIdentifier, row.bundleIdentifier == bundle,
                  hiddenChoices.contains(bundle), !observedBundlesThisScan.contains(bundle),
                  !publishedIDs.contains(row.id), !deniedOwners.contains(key), retainedStartupIDs.contains(row.id),
                  nativeTargetIsManaged(.application(bundle: bundle)) else { continue }
            if nativeTargetIsRevealed(.application(bundle: bundle)) {
                // An image refresh may precede a fresh AX root. Keep no
                // selectable row or geometry while the target is visible.
                nextSuspended[key] = row
                continue
            }
            guard (try? nativeAllowed(.application(bundle: bundle))) == false else { continue }
            if uniqueTargets.contains(key) {
                resumedStartupRow = resumedStartupRow || suspendedStartupRows[key] != nil
                startupRows.append(row)
                publishedIDs.insert(row.id)
            } else if owners.lazy.filter({ $0.pid == key.pid }).count == 1,
                      owners.contains(where: { $0.bundleIdentifier == bundle && $0.pid != key.pid }) {
                // A temporary sibling must not inherit the row or make the
                // original owner inaccessible after the sibling exits.
                nextSuspended[key] = row
            }
        }
        let retainedSnapshots = previousSnapshots.filter { snapshot in
            guard let ownerKey = previousSnapshotOwnerKeys[snapshot.processIdentifier] else { return false }
            guard currentOwnerKeys.contains(ownerKey), !scannedOwnerKeys.contains(ownerKey),
                  !deniedOwners.contains(ownerKey), !snapshot.startupObservation else { return false }
            return publishedIDs.insert(snapshot.id).inserted
        }
        // Assessment owns an application, not the lifetime of its AX nodes.
        // It can remove every source as soon as hiding starts, before the
        // request has produced NativeVisibilityEvidence. Keep that observed
        // inventory for this exact process epoch, with no geometry permission.
        // Fresh sources for the bundle supersede this inventory as a whole.
        let assessmentInventory = previousSnapshots.compactMap { snapshot -> MenuBarItemSnapshot? in
            guard usesNativeAssessment || testingEnvironment?.nativeAssessmentAuthoritative == true,
                  snapshot.canMove, snapshot.ownIdentifier == nil, !snapshot.startupObservation,
                  let bundle = snapshot.bundleIdentifier,
                  !observedBundlesThisScan.contains(bundle),
                  !publishedIDs.contains(snapshot.id),
                  let key = previousSnapshotOwnerKeys[snapshot.processIdentifier],
                  currentOwnerKeys.contains(key), !deniedOwners.contains(key),
                  nativeTargetIsManaged(.application(bundle: bundle)),
                  !nativeTargetIsRevealed(.application(bundle: bundle)),
                  (try? nativeAllowed(.application(bundle: bundle))) == false else { return nil }
            publishedIDs.insert(snapshot.id)
            return MenuBarItemSnapshot(id: snapshot.id, processIdentifier: snapshot.processIdentifier,
                name: snapshot.name, ownerName: snapshot.ownerName, bundleIdentifier: bundle,
                frame: snapshot.frame, hasReliableGeometry: false, canMove: true, detail: snapshot.detail,
                persistentIdentity: snapshot.persistentIdentity, ownIdentifier: nil,
                presentationIdentity: snapshot.presentationIdentity)
        }
        snapshots = retainedSnapshots + newSnapshots + assessmentInventory + startupRows
        snapshotOwnerKeys = Dictionary(snapshots.compactMap { snapshot in
            owners.first(where: { $0.pid == snapshot.processIdentifier }).map {
                (snapshot.processIdentifier, ScanOwnerKey($0))
            }
        }, uniquingKeysWith: { first, _ in first })
        let observedOwnerKeys = Set(snapshotOwnerKeys.values)
        if usesNativeVisibility {
            // Workspace notifications can arrive during the awaits below.
            // Preserve only identities for missing hidden bundles. A fresh
            // inventory replaces the last owner set for its entire bundle.
            let missing = nativeTrayChoices.hiddenBundles.subtracting(observedOwnerKeys.compactMap(\.bundleIdentifier))
            missingHiddenIconOwners = previousMissingOwners.filter { $0.bundleIdentifier.map(missing.contains) == true }
            for key in previousSnapshotOwnerKeys.values where key.bundleIdentifier.map(missing.contains) == true {
                if key.pid > 0, key.launchTime.isFinite, key.launchTime > 0 { missingHiddenIconOwners.insert(key) }
            }
        }
        actualGroups.removeAll()
        if usesNativeVisibility && !isArranging {
            await reconcileNativeVisibilityEvidence()
            if (nativeStartupRecoveryScheduled && nativeStartupRecoveryAttempt == 0) || resumedStartupRow {
                reconnectConfirmedStartupApplications()
            }
            actualGroups = nativeVisibilityEvidence.mapValues(\.group)
        }
        if (!usesIndependentTray || isArranging), statusBar?.areGroupBoundariesExpanded == true,
           let always = snapshots.first(where: { $0.ownIdentifier == "menu-tidy-always-divider" }),
           let regular = snapshots.first(where: { $0.ownIdentifier == "menu-tidy-divider" }),
           always.hasReliableGeometry, regular.hasReliableGeometry,
           always.frame.width > 0, always.frame.width <= (isArranging ? 120 : 44),
           regular.frame.width > 0, regular.frame.width <= (isArranging ? 120 : 44),
           always.frame.maxX <= regular.frame.minX,
           abs(always.frame.midY - regular.frame.midY) < 8, sameDisplay(always.frame, regular.frame) {
            for item in snapshots where item.hasReliableGeometry && abs(item.frame.midY - regular.frame.midY) < 8 && sameDisplay(item.frame, regular.frame) {
                if item.frame.maxX <= always.frame.minX { actualGroups[item.id] = .alwaysHidden }
                else if item.frame.minX >= always.frame.maxX && item.frame.maxX <= regular.frame.minX { actualGroups[item.id] = .collapsible }
                else if item.frame.minX >= regular.frame.maxX { actualGroups[item.id] = .visible }
            }
        }
        if usesPositionHiding && !isArranging {
            if !isApplying && !isActivatingPanelItem && !isRefreshingManagedIcons {
                await reconcileVerifiedPositionEvidence()
            }
            actualGroups = verifiedPositionGroups
        }
        try requireDesktopSession(generation: sessionGeneration)
        guard layoutGeneration == screenLayoutGeneration else { throw MenuBarAccessError.cancelled }
        published = true
        suspendedStartupRows = nextSuspended
        scanSchedule.complete(scanned: scanOwners.map(ScanOwnerKey.init))
        let observedBundles = Set(snapshots.compactMap(\.bundleIdentifier))
        let returningOwners = previousMissingOwners.intersection(observedOwnerKeys)
        if !returningOwners.isEmpty, !isArranging,
           usesNativeAssessment || testingEnvironment?.nativeAssessmentAuthoritative == true {
            rebindNativeApplicationEvidenceToCurrentSnapshots(returningOwners: returningOwners)
        }
        if usesNativeVisibility && isRefreshing && !isApplying && !isActivatingPanelItem && !isRefreshingNativeIcons {
            let failedOwnerKeys = Set(ownerReadFailures.filter { $0.error != AXError.noValue.rawValue }
                .map { ScanOwnerKey($0.owner) })
            // A confirmed icon can be disabled and recreated with the same
            // source ID in the same process. Retire only its successful
            // connection attempt after an ordinary scan loses the whole app
            // inventory, so its saved choice can reconnect when it returns.
            // Failed work, unscanned owners and our own concealment stay intact.
            for (id, evidence) in previousNativeEvidence {
                guard let bundle = evidence.identity.bundleIdentifier,
                      !observedBundles.contains(bundle),
                      nativeTrayChoices.group(bundle: bundle) == evidence.group,
                      ownerIsCurrent(evidence.identity),
                      let ownerKey = previousSnapshotOwnerKeys[evidence.identity.pid],
                      scannedOwnerKeys.contains(ownerKey), !failedOwnerKeys.contains(ownerKey),
                      trayConnectionAttempts[id] == evidence.identity,
                      trayPlacementFailure(id: id) == nil else { continue }
                trayConnectionAttempts.removeValue(forKey: id)
            }
        }
        // An app may intentionally omit its icon or enable it later in the
        // same process. Preserve intent without pending work, and check only
        // at the passive interval after the bounded launch window.
        if usesNativeVisibility {
            for owner in owners where !observedOwnerKeys.contains(ScanOwnerKey(owner)) {
                guard owner.pid > 0, owner.launchTime.isFinite, owner.launchTime > 0,
                      let bundle = owner.bundleIdentifier,
                      nativeTrayChoices.group(bundle: bundle) != nil else { continue }
                launchDiscovery.registerPersistent(ScanOwnerKey(owner), at: maintenanceUptime,
                    initialDelay: launchDiscovery.persistentRetryInterval)
            }
        }
        // Workspace notifications can run while AX is suspended. Do not
        // cancel a new process's pending read using the older scan inputs.
        var liveOwnerKeys = currentOwnerKeys
        if let runningApplicationKeys, runningApplicationKeys != membershipAtStart {
            liveOwnerKeys = runningApplicationKeys
            if let membershipAtStart, !observedOwnerKeys.isDisjoint(with: membershipAtStart.subtracting(liveOwnerKeys)) {
                trayDiscoveryNeeded = true
            }
        } else if let membershipAtStart {
            // didLaunch may arrive before runningApplications includes the
            // process. A coalesced read in that gap must not consume its
            // launch retries. Never use the notification as an AX source.
            let waiting = launchDiscovery.pendingLaunches.filter {
                membershipAtStart.contains($0) && !currentOwnerKeys.contains($0)
            }
            if !waiting.isEmpty {
                let listedPIDs = Set(currentOwnerKeys.map(\.pid))
                liveOwnerKeys.formUnion(waiting.filter { !listedPIDs.contains($0.pid) })
            }
        }
        launchDiscovery.reconcile(current: liveOwnerKeys, observed: observedOwnerKeys)
        let currentBundles = Set(liveOwnerKeys.compactMap(\.bundleIdentifier))
        nativeDiscoveryRevealBundles = nativeDiscoveryRevealBundles.filter { bundle in
            !observedBundles.contains(bundle) &&
                currentBundles.contains(bundle)
        }
        reconcileMenuBarClientFailures(owners: owners, scannedOwners: scanOwners,
            observedBundles: observedBundles, failures: ownerReadFailures)
        if !invalidated.isEmpty {
            deniedStartupOwners = invalidated.filter { key in
                guard let bundle = key.bundleIdentifier else { return false }
                return liveOwnerKeys.contains(key) && !observedBundles.contains(bundle) &&
                    nativeTrayChoices.hiddenBundles.contains(bundle) && !nativeDiscoveryRevealBundles.contains(bundle)
            }
            recoverDeniedStartupOwners(eligible: uniqueTargets.intersection(scannedOwnerKeys).subtracting(deniedOwners),
                noValuePIDs: noValuePIDs, live: liveOwnerKeys)
        }
        refreshNativeAssessmentIfNeeded()
        rememberObservedGroups(scannedOwners: scanOwners)
        rebuildRows()
    }

    // An explicit denial permanently retired the source. If the exact
    // process later replies with noValue while still concealed, give only
    // that application one normal launch-discovery window. No new timer.
    private func recoverDeniedStartupOwners(eligible: Set<ScanOwnerKey>, noValuePIDs: Set<pid_t>,
                                            live: Set<ScanOwnerKey>) {
        guard !noValuePIDs.isEmpty, !deniedStartupOwners.isEmpty, isRefreshing, accessibilityGranted,
              mayApplyNativeAssessment, desktopSessionAvailable, !sessionResumePending,
              !nativeStartupRecoveryScheduled, !screenLayoutRecoveryScheduled, !isActivatingPanelItem,
              !isRefreshingNativeIcons, !isPanelPresented, !contextMenuVisible, !temporarilyRevealingAll,
              !nativeAssessmentActivationPending, nativeRecoveryIssue == nil, trayPlacementTask == nil else { return }
        let candidates = deniedStartupOwners.intersection(eligible).filter { noValuePIDs.contains($0.pid) }
        guard !candidates.isEmpty else { return }
        // AX and workspace notifications are asynchronous. Recheck the
        // actual process epochs just before changing bundle-wide visibility.
        let verified = Set(MenuBarStartupSources.targets(owners: menuBarScanInputs().owners,
            hiddenBundles: nativeTrayChoices.hiddenBundles).map(ScanOwnerKey.init))
        var missing = Set<String>()
        for key in candidates.intersection(verified) {
            guard noValuePIDs.contains(key.pid), let bundle = key.bundleIdentifier,
                  disabledDiscoveryOwners[bundle] == nil, live.lazy.filter({ $0.bundleIdentifier == bundle }).count == 1,
                  nativeTargetIsManaged(.application(bundle: bundle)), !nativeTargetIsRevealed(.application(bundle: bundle)),
                  (try? nativeAllowed(.application(bundle: bundle))) == false else { continue }
            deniedStartupOwners.remove(key)
            launchDiscovery.register(key, at: maintenanceUptime)
            missing.insert(bundle)
        }
        if !missing.isEmpty {
            revealForStartupDiscovery(missing)
            Self.diagnosticLogger.notice("startupInventory rediscoveryAfterDenial=\(missing.count)")
        }
    }

    /// Reconcile historical acceptance using read-only current evidence. This
    /// is also safe after a preflight failure that performed no layout writes.
    private func reconcileVerifiedPositionEvidence() async {
        let currentPositions = try? positionStore.readPositions()
        verifiedPositionGroups = verifiedPositionGroups.filter { id, _ in
            guard let evidence = verifiedPositionEvidence[id],
                  currentPositions?[evidence.key] == evidence.value,
                  self.ownerIsCurrent(evidence.identity),
                  let current = snapshots.first(where: { $0.id == id }),
                  observedItemIdentity(current) == evidence.identity else { return false }
            return true
        }
        // A direct hit revokes hidden proof even when weights are unchanged.
        for (id, group) in verifiedPositionGroups where group != .visible {
            let observed = await access.inspectVisibility(id: id)
            if observed.centerHit {
                verifiedPositionGroups.removeValue(forKey: id)
                Self.diagnosticLogger.notice("positionHiding historicalProofRevoked=true reason=visible-again")
            }
        }
        verifiedPositionEvidence = verifiedPositionEvidence.filter { verifiedPositionGroups[$0.key] != nil }
    }

    private static func observedOwnerIsCurrent(_ identity: ObservedItemGroupHistory.Identity) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: identity.pid), !app.isTerminated,
              app.bundleIdentifier == identity.bundleIdentifier,
              MenuBarProcessIdentity.launchTime(for: app) == identity.launchTime else { return false }
        return true
    }

    private func ownerIsCurrent(_ identity: ObservedItemGroupHistory.Identity) -> Bool {
        testingEnvironment.map { $0.isCurrent(identity) } ?? Self.observedOwnerIsCurrent(identity)
    }

    private func observedItemIdentity(_ item: MenuBarItemSnapshot) -> ObservedItemGroupHistory.Identity? {
        if let testingEnvironment { return testingEnvironment.identities[item.id] }
        guard let app = NSRunningApplication(processIdentifier: item.processIdentifier), !app.isTerminated,
              app.bundleIdentifier == item.bundleIdentifier,
              let launchTime = MenuBarProcessIdentity.launchTime(for: app),
              launchTime.isFinite, launchTime > 0 else { return nil }
        return ObservedItemGroupHistory.Identity(id: item.id, pid: item.processIdentifier,
            bundleIdentifier: item.bundleIdentifier, launchTime: launchTime)
    }

    private func pruneObservedGroupHistory() {
        // An absent AX item is not an exited owner. Keep partial-scan history
        // only while its original process lifetime can still be confirmed.
        lastKnownObservedGroups.retainOwners { self.ownerIsCurrent($0) }
    }

    private func rememberObservedGroups(scannedOwners: [MenuBarOwner]) {
        pruneObservedGroupHistory()
        // Temporary native presentation changes physical order deliberately.
        // Freeze every remembered group until that operation has recovered.
        guard !isActivatingPanelItem else { return }
        let counts = Dictionary(grouping: snapshots, by: \.id).mapValues(\.count)
        for item in snapshots where item.canMove && item.ownIdentifier == nil &&
            item.bundleIdentifier != Bundle.main.bundleIdentifier && counts[item.id] == 1 {
            guard let group = actualGroups[item.id], let identity = observedItemIdentity(item),
                  scannedOwners.contains(where: { $0.pid == identity.pid &&
                      $0.bundleIdentifier == identity.bundleIdentifier && $0.launchTime == identity.launchTime }) else { continue }
            lastKnownObservedGroups.remember(group, for: identity, frozen: false)
        }
    }

    private func observedGroupForDisplay(id: String) -> ItemVisibility? {
        if let current = actualGroups[id] { return current }
        let matches = snapshots.filter { $0.id == id }
        guard matches.count == 1, let item = matches.first,
              let identity = observedItemIdentity(item) else { return nil }
        return lastKnownObservedGroups.visibility(for: identity)
    }

    /// Only our fixed identifiers and geometry are logged, never third-party
    /// application names, identifiers, menu labels, or the requested categories.
    private func logOwnAnchors(_ scannedItems: [MenuBarItemSnapshot]?, scanID: Int) {
        for identifier in Self.ownAnchorIdentifiers {
            let summary: String
            if let scannedItems {
                let matches = scannedItems.filter { $0.ownIdentifier == identifier }
                if matches.isEmpty {
                    summary = "count=0 missing"
                } else {
                    let frames = matches.map { "\(NSStringFromRect($0.frame)) reliableGeometry=\($0.hasReliableGeometry)" }.joined(separator: "; ")
                    summary = "count=\(matches.count) frames(CG points)=[\(frames)]"
                }
            } else {
                summary = "unavailable: scan failed before producing snapshots"
            }
            Self.diagnosticLogger.notice("anchor scan=\(scanID) identifier=\(identifier, privacy: .public) \(summary, privacy: .public)")
        }
    }

    private func sameDisplay(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        NSScreen.screens.contains { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            let bounds = CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
            return bounds.contains(CGPoint(x: lhs.midX, y: lhs.midY)) && bounds.contains(CGPoint(x: rhs.midX, y: rhs.midY))
        }
    }

    private func rebuildRows() {
        pendingDrafts.retainSessionBindings { self.ownerIsCurrent($0) }
        drafts = rules
        rowDraftIDs.removeAll()
        let external = snapshots.filter { $0.ownIdentifier == nil && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
        let counts = Dictionary(grouping: external, by: \.id).mapValues(\.count)
        for item in external where item.canMove && counts[item.id] == 1 {
            if let record = pendingDrafts.record(for: item.id, sessionIdentity: observedItemIdentity(item)) {
                drafts.set(record.rule)
                rowDraftIDs[item.id] = record.id
            }
        }
        var result: [ManagedItemRow] = external.map { item in
            let draft = drafts.rule(for: item.id)
            // System recovery controls can move with the overflow presentation,
            // but never belong to a user-managed hidden section.
            let nativeChoice = usesNativeVisibility ? item.bundleIdentifier.flatMap { nativeTrayChoices.group(bundle: $0) } : nil
            let group: ItemVisibility = item.canMove ? (nativeChoice ?? draft?.visibility ?? rules.rule(for: item.id)?.visibility ?? observedGroupForDisplay(id: item.id) ?? .visible) : .visible
            // Concealed overflow items may have no usable AX order. An unknown
            // observation is not evidence that an already verified rule moved.
            let observedMismatch = actualGroups[item.id].map { $0 != group } ?? false
            var details = item.detail.isEmpty ? [] : [item.detail]
            if rowDraftIDs[item.id] != nil { details.append(LocalizedMessage("草稿已保留，尚未应用。")) }
            if item.canMove && actualGroups[item.id] == nil {
                if draft != nil || rules.rule(for: item.id) != nil {
                    details.append(LocalizedMessage("当前实际分组位置未确认；保留已保存或待应用的选择。"))
                } else if observedGroupForDisplay(id: item.id) != nil {
                    details.append(LocalizedMessage("当前实际位置未确认；暂按本次运行中最近确认的分类显示。"))
                } else {
                    details.append(LocalizedMessage("当前实际分组位置未确认；选择显示方式后应用。"))
                }
            }
            let icon = applicationIcon(for: item.bundleIdentifier)
            return ManagedItemRow(id: item.id, name: item.name, ownerName: item.ownerName, bundleIdentifier: item.bundleIdentifier,
                icon: icon, group: group, isAvailable: true, canMove: item.canMove, detail: details.joined(separator: " · "),
                isPending: item.canMove && counts[item.id] == 1 &&
                    (rowDraftIDs[item.id] != nil || ((nativeChoice != nil || rules.rule(for: item.id) != nil) &&
                        (observedMismatch || (usesIndependentTray && actualGroups[item.id] == nil)))),
                presentationIdentity: usesNativeVisibility && !isArranging ?
                    (item.presentationIdentity ?? MenuBarItemPresentationIdentity.resolve(
                        bundleIdentifier: item.bundleIdentifier, accessibilityIdentifier: nil)) : nil)
        }
        if usesNativeVisibility {
            let representedBundles = Set(result.compactMap(\.bundleIdentifier))
            let runningBundles = testingEnvironment?.runningBundles ??
                Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            for (bundle, group) in nativeTrayChoices.choices
                where runningBundles.contains(bundle) && !representedBundles.contains(bundle) {
                let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
                    .flatMap { FileManager.default.displayName(atPath: $0.path) } ?? bundle
                let connectionFailed = disabledDiscoveryOwners[bundle] != nil
                // A running process does not prove it still has a status item.
                // Ordinary absence belongs with saved records; a confirmed
                // read failure keeps its reconnect action in the main list.
                result.append(ManagedItemRow(id: "native-app:" + bundle, name: name, ownerName: name,
                    bundleIdentifier: bundle, icon: applicationIcon(for: bundle), group: group,
                    isAvailable: connectionFailed, canMove: false,
                    detail: !connectionFailed
                        ? LocalizedMessage("当前未读到菜单栏图标，可能已在应用内关闭。分类已保留，图标出现后会自动接回。")
                        : LocalizedMessage("Menu Tidy 暂时无法读取此应用的菜单栏图标。选择已保留，可重新连接后恢复。"),
                    isPending: connectionFailed, presentationIdentity: .application(bundle: bundle),
                    isAwaitingDiscovery: true))
            }
        }
        let boundDraftIDs = Set(rowDraftIDs.values)
        let nextOfflineDrafts = pendingDrafts.records.filter { !boundDraftIDs.contains($0.id) }
            .sorted { $0.rule.name.localizedStandardCompare($1.rule.name) == .orderedAscending }
        if offlineDrafts != nextOfflineDrafts { offlineDrafts = nextOfflineDrafts }
        let offlineTargetIDs = Set(offlineDrafts.map(\.rule.id))
        for rule in rules.rules.values where !result.contains(where: { $0.id == rule.id }) && !offlineTargetIDs.contains(rule.id) {
            if usesNativeVisibility, let bundle = rule.bundleIdentifier,
               nativeTrayChoices.group(bundle: bundle) != nil,
               result.contains(where: { ($0.isAvailable || $0.isAwaitingDiscovery) && $0.bundleIdentifier == bundle }) { continue }
            result.append(ManagedItemRow(id: rule.id, name: rule.name, ownerName: rule.bundleIdentifier ?? "—",
                bundleIdentifier: rule.bundleIdentifier, icon: nil,
                group: usesNativeVisibility ? (rule.bundleIdentifier.flatMap { nativeTrayChoices.group(bundle: $0) } ?? rule.visibility) : rule.visibility,
                isAvailable: false, canMove: false,
                detail: LocalizedMessage("已应用规则；当前未读到此图标。启动对应应用后刷新。"), isPending: false))
        }
        if usesNativeVisibility {
            for choice in NativeTrayIntentPolicy.offlineRules(choices: nativeTrayChoices,
                representedBundles: Set(result.compactMap(\.bundleIdentifier))) {
                result.append(ManagedItemRow(id: choice.id, name: choice.name,
                    ownerName: choice.bundleIdentifier ?? choice.name, bundleIdentifier: choice.bundleIdentifier,
                    icon: applicationIcon(for: choice.bundleIdentifier), group: choice.visibility,
                    isAvailable: false, canMove: false,
                    detail: LocalizedMessage("已保存此应用的显示选择；当前未读到图标，可忘记此应用。"), isPending: false))
            }
        }
        let nextItems = result.sorted { $0.isAvailable != $1.isAvailable ? $0.isAvailable : $0.ownerName.localizedStandardCompare($1.ownerName) == .orderedAscending }
        if items.count != nextItems.count || !zip(items, nextItems).allSatisfy({ $0.hasSamePresentation(as: $1) }) {
            items = nextItems
        }
        let pendingRows = items.filter { $0.isPending && $0.isAvailable && $0.canMove }
        let nextPendingCount = usesNativeVisibility && !isArranging
            ? Set(pendingRows.map(\.presentationID)).count : pendingRows.count
        if actionablePendingCount != nextPendingCount { actionablePendingCount = nextPendingCount }
        let nextHasPendingChanges = nextPendingCount > 0 || !offlineDrafts.isEmpty
        if hasPendingChanges != nextHasPendingChanges { hasPendingChanges = nextHasPendingChanges }
        if !demoMode && testingEnvironment == nil {
            let coverage = hiddenImageCoverage()
            let available = (try? iconCapture.availableCachedImageIDs(matching: snapshots)) ?? []
            passiveCaptureSchedule.updateMissingIDs(missingFallbackImageIDs(
                summary: ImageAvailabilitySummary(requested: coverage.requested, available: available)),
                at: ProcessInfo.processInfo.systemUptime)
            rescheduleMaintenanceTimer()
        }
    }

    /// Repeated layout observations rebuild rows frequently. App icons are
    /// display metadata; looking them up again must not lengthen each check.
    private func applicationIcon(for bundleIdentifier: String?) -> NSImage? {
        guard let bundleIdentifier else { return nil }
        if let testingEnvironment { return testingEnvironment.applicationIcons[bundleIdentifier] }
        if let cached = applicationIcons.value(for: bundleIdentifier) { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return nil }
        // Keep just the 32-point, 2x presentation bitmap, not an application's
        // multi-resolution icon archive. Rules and captured menu icons are separate.
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 256, bitsPerPixel: 32),
            let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSWorkspace.shared.icon(forFile: url.path).draw(in: NSRect(x: 0, y: 0, width: 64, height: 64),
            from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        bitmap.size = NSSize(width: 32, height: 32)
        let icon = NSImage(size: bitmap.size)
        icon.addRepresentation(bitmap)
        applicationIcons.insert(icon, for: bundleIdentifier, cost: bitmap.bytesPerRow * bitmap.pixelsHigh)
        return icon
    }

    private func draftSessionIdentity(for id: String) -> ObservedItemGroupHistory.Identity? {
        let matches = snapshots.filter { $0.id == id }
        guard matches.count == 1, let item = matches.first else { return nil }
        return observedItemIdentity(item)
    }

    private func persistDrafts() {
        do {
            defaults.set(try JSONEncoder().encode(pendingDrafts), forKey: "itemDrafts.v1")
            draftPersistenceIssue = nil
        } catch {
            draftPersistenceIssue = LocalizedMessage("待应用选择暂时无法写入设置，当前选择仍留在内存中。退出前请重试；已应用规则不受影响。")
        }
    }

    private func persistRules() {
        let persistent = ItemRuleBook(rules: rules.rules.filter { !$0.key.hasPrefix("session:") })
        if let data = try? JSONEncoder().encode(persistent) { defaults.set(data, forKey: "itemRules.v1") }
    }

    func revealAllTemporarily() {
        if isUIPreview { temporarilyRevealingAll = true; return }
        guard !isRecoveringPositions, !isActivatingPanelItem, !isApplying, !isRefreshing, !isArranging else { return }
        showIconPanel(includeAlwaysHidden: true)
    }

    func endTemporaryReveal() {
        if isUIPreview { temporarilyRevealingAll = false; return }
        guard !isRecoveringPositions, !isActivatingPanelItem, !isApplying, !isRefreshing, !isArranging, temporarilyRevealingAll else { return }
        let shouldCollapse = beforeTemporaryRevealCollapsed == true
        temporarilyRevealingAll = false
        beforeTemporaryRevealCollapsed = nil
        if shouldCollapse { state.collapse() } else { state.expand() }
        applyState()
    }

    /// This operates only our own separators. A pending automatic move or a
    /// missing screenshot must not make the existing native group unusable.
    func collapseNativeGroups() {
        if isUIPreview { isPanelPresented = false; return }
        guard !isRecoveringPositions, !isActivatingPanelItem, !isApplying, !isRefreshing, !isArranging else { return }
        closeIconPanel()
        temporarilyRevealingAll = false
        beforeTemporaryRevealCollapsed = nil
        state.collapse()
        statusBar?.restoreControlVisibility()
        applyState()
        managementMessage = usesIndependentTray
            ? LocalizedMessage("已收起图标栏；未应用的分类选择仍保留。")
            : LocalizedMessage("已收起现有菜单栏分组；未应用的分类选择仍保留，不代表这些图标已移动。")
    }

    func toggleVisibility() {
        if isUIPreview { isPanelPresented.toggle(); return }
        if isArranging { finishArrangement(); return }
        if isPanelPresented { closeIconPanel(); return }
        if temporarilyRevealingAll {
            temporarilyRevealingAll = false
            beforeTemporaryRevealCollapsed = nil
        }
        showIconPanel(includeAlwaysHidden: false)
    }

    func controlClicked(event: NSEvent?) {
        cancelPassiveIconCapture()
        if isArranging {
            if event?.type != .leftMouseDown && event?.type != .rightMouseDown { finishArrangement() }
            return
        }
        controlRouter.controlClicked(event: event)
    }

    func showIconPanelFromControl(at clickPoint: NSPoint? = nil) {
        if isUIPreview { isPanelPresented = true; return }
        guard !isArranging, !preparingToTerminate else { return }
        showIconPanel(includeAlwaysHidden: false, clickPoint: clickPoint)
    }

    func iconPanelContains(_ point: NSPoint) -> Bool { iconPanel?.contains(point) == true }

    private var canSchedulePassiveIconCapture: Bool {
        guard testingEnvironment == nil else { return false }
        guard !nativeInventoryRecoveryActive else { return false }
        if #unavailable(macOS 15.2) { return false }
        return desktopSessionAvailable && !sessionResumePending && !demoMode && !stopping && !preparingToTerminate && accessibilityGranted && screenCaptureGranted &&
            !isRecoveringPositions && !isRefreshing && !isApplying && !isArranging && !isActivatingPanelItem &&
            !isPanelPresented && !contextMenuVisible && panelActivationTask == nil
    }

    private var canPassivelyCaptureIcons: Bool {
        canSchedulePassiveIconCapture && NSEvent.pressedMouseButtons == 0 &&
            AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
    }

    private func cancelPassiveIconCapture() {
        // Keep the handle until its final read-only verification completes.
        // Normal capture paths await it before touching the same cache.
        passiveIconCaptureTask?.cancel()
    }

    private func checkPassiveIconCapture(_ id: UUID) throws {
        try Task.checkCancellation()
        guard passiveIconCaptureID == id, canPassivelyCaptureIcons else { throw CancellationError() }
    }

    private func schedulePassiveIconCapture() {
        guard canSchedulePassiveIconCapture, passiveIconCaptureTask == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard passiveCaptureSchedule.isDue(at: now) else { return }
        guard canPassivelyCaptureIcons else {
            refreshPermissions()
            passiveCaptureSchedule.finishAttempt(generation: passiveCaptureSchedule.generation,
                madeProgress: false, cancelled: true, at: now)
            return
        }
        let coverage = hiddenImageCoverage()
        let available = (try? iconCapture.availableCachedImageIDs(matching: snapshots)) ?? []
        let summary = ImageAvailabilitySummary(requested: coverage.requested, available: available)
        let missing = missingFallbackImageIDs(summary: summary)
        passiveCaptureSchedule.updateMissingIDs(missing, at: now)
        guard !missing.isEmpty else { return }
        let attemptGeneration = passiveCaptureSchedule.generation
        let id = UUID()
        passiveIconCaptureID = id
        let candidates = snapshots.filter { missing.contains($0.id) }
        passiveIconCaptureTask = Task { [weak self] in
            guard let self else { return }
            var madeProgress = false
            var cancelled = false
            defer {
                self.passiveCaptureSchedule.finishAttempt(generation: attemptGeneration,
                    madeProgress: madeProgress, cancelled: cancelled, at: ProcessInfo.processInfo.systemUptime)
                if self.passiveIconCaptureID == id {
                    self.passiveIconCaptureTask = nil
                    self.passiveIconCaptureID = nil
                }
                self.rescheduleMaintenanceTimer()
            }
            do {
                try self.checkPassiveIconCapture(id)
                let expanded = await self.access.isSystemOverflowExpandedForPassiveCapture()
                try self.checkPassiveIconCapture(id)
                if expanded == false {
                    // Only a fresh, definite closed state grants the next open
                    // a new budget. Unknown/timeout must not renew retries.
                    self.passiveOverflowRebindAttempts = 0
                    self.passiveOverflowRebindNeedsRetry = false
                }
                var inspected = try await self.inspectPassiveIconCandidates(candidates, taskID: id)
                let rebindTime = ProcessInfo.processInfo.systemUptime
                let firstRebindNeeded = self.passiveOverflowRebindAttempts == 0 && inspected.visible.count < candidates.count
                let retryRebindNeeded = self.passiveOverflowRebindAttempts == 1 && self.passiveOverflowRebindNeedsRetry
                if expanded == true, firstRebindNeeded || retryRebindNeeded,
                   rebindTime - self.lastPassiveOverflowRebind >= 2 {
                    let fresh = try await self.rebindPassiveIconCandidates(candidates, taskID: id)
                    inspected = try await self.inspectPassiveIconCandidates(fresh, taskID: id)
                    self.passiveOverflowRebindNeedsRetry = fresh.count < candidates.count || inspected.hasMissingBinding
                    Self.diagnosticLogger.notice("passiveIconRebind attempt=\(self.passiveOverflowRebindAttempts) requested=\(candidates.count) rebound=\(fresh.count) visible=\(inspected.visible.count) missingBinding=\(self.passiveOverflowRebindNeedsRetry)")
                }
                let visible = inspected.visible
                guard !visible.isEmpty else { return }
                try self.checkPassiveIconCapture(id)
                let captured = try await self.captureAndVerifyIconImages(visible)
                try self.checkPassiveIconCapture(id)
                let currentCoverage = self.hiddenImageCoverage()
                let currentAvailable = try self.iconCapture.availableCachedImageIDs(matching: self.snapshots)
                let currentSummary = ImageAvailabilitySummary(requested: currentCoverage.requested, available: currentAvailable)
                let remaining = self.missingFallbackImageIDs(summary: currentSummary)
                madeProgress = remaining.count < missing.count
                self.updateIconImageDiagnostics(summary: currentSummary,
                    unobservedConfiguredCount: currentCoverage.unobservedConfiguredCount)
                if self.panelLastCaptureDate != self.iconCapture.lastCacheDate { self.panelLastCaptureDate = self.iconCapture.lastCacheDate }
                Self.diagnosticLogger.notice("passiveIconCapture candidates=\(visible.count) captured=\(captured.count) remaining=\(remaining.count)")
            } catch is CancellationError {
                // Cancellation never removes a previously valid cached image.
                cancelled = true
            } catch {
                // A hidden or changed item is retried only while still missing.
                // Do not replace an actionable explicit-refresh message every
                // timer tick or turn absence of visibility into an app failure.
                Self.diagnosticLogger.debug("passiveIconCapture captureUnavailable=true")
            }
        }
    }

    private func inspectPassiveIconCandidates(_ candidates: [MenuBarItemSnapshot], taskID: UUID) async throws
        -> (visible: [MenuBarItemSnapshot], hasMissingBinding: Bool) {
        var visible: [MenuBarItemSnapshot] = []
        var hasMissingBinding = false
        for item in candidates {
            try checkPassiveIconCapture(taskID)
            let inspection = await access.inspectVisibility(id: item.id)
            try checkPassiveIconCapture(taskID)
            if !inspection.hasEntry || !inspection.hasFrame { hasMissingBinding = true }
            guard inspection.centerHit, let frame = inspection.frame else { continue }
            visible.append(MenuBarItemSnapshot(id: item.id, processIdentifier: item.processIdentifier,
                name: item.name, ownerName: item.ownerName, bundleIdentifier: item.bundleIdentifier,
                frame: frame, hasReliableGeometry: true, canMove: item.canMove, detail: item.detail,
                persistentIdentity: item.persistentIdentity, ownIdentifier: item.ownIdentifier,
                presentationIdentity: item.presentationIdentity))
        }
        return (visible, hasMissingBinding)
    }

    private func rebindPassiveIconCandidates(_ candidates: [MenuBarItemSnapshot], taskID: UUID) async throws -> [MenuBarItemSnapshot] {
        try checkPassiveIconCapture(taskID)
        guard passiveOverflowRebindAttempts < 2 else { return [] }
        let expected = Dictionary(uniqueKeysWithValues: candidates.compactMap { item in
            observedItemIdentity(item).map { (item.id, $0) }
        })
        let (owners, bands) = menuBarScanInputs()
        let scanOwners = incrementalScanOwners(from: owners, discover: false)
        // Charge before awaiting, so a failed/cancelled scan cannot create an
        // unbounded retry loop while the same overflow presentation stays open.
        passiveOverflowRebindAttempts += 1
        lastPassiveOverflowRebind = ProcessInfo.processInfo.systemUptime
        passiveOverflowRebindNeedsRetry = true
        let fresh = try await access.scan(owners: owners, menuBands: bands,
            positions: (try? positionStore.readPositions()) ?? [:],
            enumerationOwners: scanOwners, publishesInventory: false)
        try checkPassiveIconCapture(taskID)
        let counts = Dictionary(grouping: fresh, by: \.id).mapValues(\.count)
        // Refresh the AX actor's bindings only. Never assign model snapshots,
        // rebuild rows, infer actualGroups or touch accepted rules/drafts here.
        return fresh.filter { item in
            guard counts[item.id] == 1, item.canMove, item.ownIdentifier == nil,
                  let identity = expected[item.id] else { return false }
            return observedItemIdentity(item) == identity
        }
    }

    @discardableResult
    private func prepareIconImages(for target: NativeVisibilityTarget? = nil) async throws -> Set<String> {
        defer { refreshIconImageDiagnostics() }
        cancelPassiveIconCapture()
        try await awaitPassiveCaptureBeforeOperation()
        try Task.checkCancellation()
        // A native target is captured by direct screen-region requests after
        // its assessment assertion has been confirmed. ScreenCaptureKit's
        // independent status-item window inventory is often empty on macOS
        // 27, and it is unnecessary for the direct region path. Keep the
        // window binding refresh for ordinary visible/panel capture.
        if target == nil { try await iconCapture.refreshBindings(snapshots: snapshots) }
        var confirmed: [MenuBarItemSnapshot] = []
        for item in snapshots where item.canMove && item.ownIdentifier == nil {
            try Task.checkCancellation()
            if let target, await nativeTarget(for: item) != target { continue }
            let targetIsRevealed = target.map(nativeTargetIsRevealed) ?? false
            let canUseRevealedOrigin = targetIsRevealed && target.map {
                if case .application = $0 { return true }
                return false
            } == true
            let inspection = await access.inspectVisibility(id: item.id,
                allowUnresolvedOrigin: canUseRevealedOrigin)
            let frameMatchesSnapshot = inspection.frame == item.frame
            let candidate: MenuBarItemSnapshot
            if item.hasReliableGeometry && frameMatchesSnapshot {
                candidate = item
            } else if targetIsRevealed, let frame = inspection.frame,
                      canUseRevealedOrigin || inspection.centerHit {
                // The host mirror may still expose another application's old
                // rectangle. Use the current target origin only after the
                // native reveal has been confirmed and the live AX owner has
                // supplied a valid menu-bar frame.
                candidate = snapshotForVerifiedIconCapture(item, frame: frame)
            } else {
                let targetDescription = target.map { self.nativeTargetDescription($0) } ?? "visible"
                Self.diagnosticLogger.notice("nativeIconImageCandidate selected=false target=\(targetDescription, privacy: .public) reliable=\(item.hasReliableGeometry) hasEntry=\(inspection.hasEntry) hasFrame=\(inspection.hasFrame) centerHit=\(inspection.centerHit) frameMatches=\(frameMatchesSnapshot)")
                continue
            }
            var nativeRevealConfirmed = false
            if let target, targetIsRevealed {
                nativeRevealConfirmed = await nativeTargetHasUniqueVisibleOwner(target, item: candidate)
            }
            let centerConfirmed = inspection.centerHit && inspection.frame == candidate.frame
            let targetDescription = target.map { self.nativeTargetDescription($0) } ?? "visible"
            Self.diagnosticLogger.notice("nativeIconImageCandidate selected=\(centerConfirmed || nativeRevealConfirmed) target=\(targetDescription, privacy: .public) reliable=\(item.hasReliableGeometry) hasEntry=\(inspection.hasEntry) hasFrame=\(inspection.hasFrame) centerHit=\(inspection.centerHit) frameMatches=\(frameMatchesSnapshot) nativeReveal=\(nativeRevealConfirmed) frame=\(NSStringFromRect(candidate.frame), privacy: .public)")
            if centerConfirmed || nativeRevealConfirmed {
                confirmed.append(candidate)
            }
        }
        guard !confirmed.isEmpty else { return [] }
        let nativeRevealTargets = target.map { Set([$0]) } ?? []
        let verified = try await captureAndVerifyIconImages(confirmed,
            nativeRevealTargets: nativeRevealTargets)
        panelError = nil
        let targetDescription = target.map(nativeTargetDescription) ?? "visible"
        Self.diagnosticLogger.notice("nativeIconImageCapture target=\(targetDescription, privacy: .public) candidates=\(confirmed.count) captured=\(verified.count)")
        return verified
    }

    /// A hidden native application can leave an old AX host rectangle behind
    /// while its replacement is being revealed. A strict center hit may then
    /// identify that stale hidden sibling even though the target's assessment
    /// assertion is active. Trust the native visibility result only when the
    /// target frame is still exact and no other managed target that is allowed
    /// to be visible overlaps its center.
    private func nativeTargetHasUniqueVisibleOwner(_ target: NativeVisibilityTarget,
                                                    item: MenuBarItemSnapshot) async -> Bool {
        guard nativeTargetIsRevealed(target), (try? nativeAllowed(target)) == true,
              item.processIdentifier > 0,
              let identity = observedItemIdentity(item), ownerIsCurrent(identity) else { return false }
        if case .application(let bundle) = target, item.bundleIdentifier != bundle { return false }
        let center = CGPoint(x: item.frame.midX, y: item.frame.midY)
        for other in snapshots where other.id != item.id && other.canMove &&
            other.hasReliableGeometry && other.ownIdentifier == nil {
            let intersection = other.frame.intersection(item.frame)
            let overlaps = other.frame.contains(center) ||
                (!intersection.isNull && intersection.width * intersection.height > 0)
            guard overlaps, let otherTarget = await nativeTarget(for: other), otherTarget != target,
                  nativeTargetIsManaged(otherTarget), (try? nativeAllowed(otherTarget)) == true else { continue }
            return false
        }
        return true
    }

    private func nativeTargetDescription(_ target: NativeVisibilityTarget) -> String {
        switch target {
        case .application(let bundle): return "application:\(bundle)"
        case .system(let key): return "system:\(key)"
        }
    }

    /// Native macOS 27 hiding removes an application from the physical menu
    /// bar. A screenshot refresh therefore has to reveal the applications that
    /// Menu Tidy already owns, capture their verified visible frames, and
    /// restore the exact hidden state before returning to the normal scan.
    /// Persistent choices and recovery journals remain owned by the existing
    /// native stores throughout this operation.
    private func refreshHiddenNativeIconImagesIfNeeded() async throws -> [LocalizedMessage] {
        guard usesNativeVisibility else {
            _ = try await prepareIconImages()
            return []
        }

        let counts = Dictionary(grouping: snapshots, by: \.id).mapValues(\.count)
        var targets = Set<NativeVisibilityTarget>()
        // A native application choice can be present without a current AX
        // snapshot: the assessment backend deliberately removes a hidden app
        // from the physical menu bar. Use the persisted application-level
        // choice as the source of truth, then let the post-reveal discovery
        // scan find its fresh item identity.
        for (bundle, group) in nativeTrayChoices.choices where group == .collapsible || group == .alwaysHidden {
            let target = NativeVisibilityTarget.application(bundle: bundle)
            guard nativeTargetIsManaged(target) else { continue }
            targets.insert(target)
        }
        // Include managed system targets and any legacy item-backed target
        // whose native application choice has not yet been migrated.
        for item in snapshots where counts[item.id] == 1 && item.canMove && item.ownIdentifier == nil {
            let group = trayPlacementGroup(id: item.id)
            guard group == .collapsible || group == .alwaysHidden,
                  let target = await nativeTarget(for: item), nativeTargetIsManaged(target) else { continue }
            targets.insert(target)
        }

        var revealed: [NativeVisibilityTarget] = []
        var issues: [LocalizedMessage] = []
        var captureError: Error?
        var restoreError: Error?
        var needsFinalScan = false
        isRefreshingNativeIcons = true
        defer { isRefreshingNativeIcons = false }
        do {
            // Refresh targets that are already visible first. Hidden native
            // targets are handled one at a time below so a stale AX rectangle
            // from another hidden application cannot make their screenshot
            // identity ambiguous.
            do { _ = try await prepareIconImages() }
            catch {
                try checkImageRefreshCancellation(error)
                issues.append(LocalizedMessage("采集当前可见图标失败：\(error.localizedMessage)"))
            }
            for target in targets {
                try checkImageRefreshCancellation()
                try checkOperationDeadline()
                do {
                    try await temporarilyRevealNativeTarget(target)
                    revealed.append(target)
                    needsFinalScan = true
                    // Replacing the assessment assertion for one application
                    // at a time lets MenuBarAgent lay out a unique, hittable
                    // AX item. Revealing every hidden application together can
                    // leave stale AX rectangles overlapping a visible item;
                    // identity validation must reject that ambiguity.
                    try await Task.sleep(for: .milliseconds(300))
                    try await scanNow(discover: true)
                    let captured = try await prepareIconImages(for: target)
                    Self.diagnosticLogger.notice("nativeIconImageRefresh target=\(self.nativeTargetDescription(target), privacy: .public) targetReady=true captured=\(captured.count)")
                } catch {
                    try checkImageRefreshCancellation(error)
                    issues.append(LocalizedMessage("临时显示已管理的隐藏图标失败：\(error.localizedMessage)"))
                }

                // Rehide immediately after this target's capture so the next
                // target does not reintroduce the same overlap. The outer
                // cleanup below still covers cancellation or an interrupted
                // rehide call.
                if revealed.contains(target) {
                    do {
                        try rehideNativeTarget(target)
                        revealed.removeAll { $0 == target }
                        if usesNativeAssessment { try await nativeAssessmentStore.waitForPendingActivation() }
                        try await scanNow(discover: true)
                    } catch {
                        if restoreError == nil { restoreError = error }
                    }
                }
            }
        } catch {
            captureError = error
        }

        for target in revealed.reversed() {
            do { try rehideNativeTarget(target) }
            catch { if restoreError == nil { restoreError = error } }
        }
        if usesNativeAssessment {
            do { try await nativeAssessmentStore.waitForPendingActivation() }
            catch { if restoreError == nil { restoreError = error } }
        }
        if needsFinalScan {
            do { try await scanNow(discover: true) }
            catch { if restoreError == nil { restoreError = error } }
        }
        if let restoreError { throw restoreError }
        if let captureError { throw captureError }
        return issues
    }

    private func snapshotForVerifiedIconCapture(_ item: MenuBarItemSnapshot, frame: CGRect) -> MenuBarItemSnapshot {
        MenuBarItemSnapshot(id: item.id, processIdentifier: item.processIdentifier,
            name: item.name, ownerName: item.ownerName, bundleIdentifier: item.bundleIdentifier,
            frame: frame, hasReliableGeometry: true, canMove: item.canMove, detail: item.detail,
            persistentIdentity: item.persistentIdentity, ownIdentifier: item.ownIdentifier,
            presentationIdentity: item.presentationIdentity)
    }

    private func captureAndVerifyIconImages(_ confirmed: [MenuBarItemSnapshot],
                                            nativeRevealTargets: Set<NativeVisibilityTarget> = []) async throws -> Set<String> {
        let requested = Set(confirmed.map(\.id))
        let checkpoint = try iconCapture.beginVisibleCaptureValidation(ids: Array(requested))
        var invalid = requested
        defer {
            iconCapture.finishVisibleCaptureValidation(checkpoint, invalidIDs: invalid)
            refreshIconImageDiagnostics()
        }
        let captured = try await iconCapture.captureVisibleIcons(snapshots: confirmed)
        // Capture commits an uncancelled batch. Complete its read-only identity
        // verification before propagating a later cancellation; never discard
        // every old, valid cache entry just because a refresh was cancelled.
        for item in confirmed where captured[item.id] != nil {
            var nativeTarget: NativeVisibilityTarget?
            for target in nativeRevealTargets where await self.nativeTarget(for: item) == target {
                nativeTarget = target
                break
            }
            let allowUnresolvedOrigin = nativeTarget.map {
                if case .application = $0 { return true }
                return false
            } == true
            let inspection = await access.inspectVisibility(id: item.id,
                allowUnresolvedOrigin: allowUnresolvedOrigin)
            var nativeRevealConfirmed = false
            if let nativeTarget {
                nativeRevealConfirmed = await nativeTargetHasUniqueVisibleOwner(nativeTarget, item: item)
            }
            if (inspection.centerHit || nativeRevealConfirmed) && inspection.frame == item.frame {
                invalid.remove(item.id)
            }
        }
        let verifiedIDs = Set(captured.keys).subtracting(invalid)
        Self.diagnosticLogger.notice("iconImages postCaptureVerified=\(verifiedIDs.count) discarded=\(invalid.count)")
        try Task.checkCancellation()
        guard !verifiedIDs.isEmpty else { throw MenuBarIconCapture.CaptureError.noCapturedImages }
        iconCapture.persistVerifiedImages(ids: verifiedIDs, snapshots: confirmed)
        return verifiedIDs
    }

    private func showIconPanel(includeAlwaysHidden: Bool, clickPoint: NSPoint? = nil) {
        guard !stopping, !preparingToTerminate, ensureDesktopSessionAvailable() else { return }
        cancelPassiveIconCapture()
        refreshPermissions()
        closeIconPanel()
        panelIncludesAlwaysHidden = includeAlwaysHidden
        temporarilyRevealingAll = false
        beforeTemporaryRevealCollapsed = nil
        if !panelInteractionBusy { collapseIfSafe() }
        isPanelPresented = true
        if loginDiscoveryDue != nil && accessibilityGranted && !sessionResumePending {
            refreshMenuItems()
        }
        resetIdleTime()
        controlRouter.presentationChanged(isPresented: true)
        panelError = nil
        guard testingEnvironment == nil else { return }
        // Cache lookup never captures or enumerates windows. Without screen
        // permission the tray still opens using labelled application icons.
        let imageIDs = Set(panelItems.filter { $0.icon == nil }.map(\.id))
        setPanelImages(((try? iconCapture.cachedImages(matching: snapshots)) ?? [:])
            .filter { imageIDs.contains($0.key) })
        refreshIconImageDiagnostics()
        statusBar?.apply(collapsed: true, arranging: false)
        let controller = iconPanel ?? HiddenItemsPanelController()
        iconPanel = controller
        let anchor = NSScreen.screens.first.flatMap { primaryScreen in
            snapshots.first { $0.ownIdentifier == "menu-tidy-toggle" && $0.hasReliableGeometry }.flatMap {
                HiddenItemsPanelPlacement.appKitAnchor(fromQuartz: $0.frame, primaryScreenFrame: primaryScreen.frame)
            }
        }
        controller.show(model: self, anchor: anchor, clickPoint: clickPoint)
        Self.diagnosticLogger.notice("tray presented=true items=\(self.panelItems.count) cachedImages=\(self.panelImages.count) originalImageRequests=\(imageIDs.count)")
        guard screenCaptureGranted, !panelInteractionBusy, !imageIDs.isEmpty else { return }
        panelTask = Task { [weak self] in
            guard let self else { return }
            do {
                await self.passiveIconCaptureTask?.value
                try Task.checkCancellation()
                while self.isPanelPresented && !Task.isCancelled {
                    let ids = self.panelItems.filter { $0.icon == nil }.map(\.id)
                    guard !ids.isEmpty else { self.setPanelImages([:]); return }
                    let images = try await self.iconCapture.capture(ids: ids, snapshots: self.snapshots)
                    try Task.checkCancellation()
                    let imagesChanged = self.setPanelImages(images)
                    let cacheStateChanged = self.panelLastCaptureDate != self.iconCapture.lastCacheDate ||
                        self.panelUsesCachedImages != self.iconCapture.usesCachedImages
                    if imagesChanged || cacheStateChanged { self.refreshIconImageDiagnostics() }
                    if self.panelUsesCachedImages != self.iconCapture.usesCachedImages {
                        self.panelUsesCachedImages = self.iconCapture.usesCachedImages
                    }
                    if self.panelError != nil { self.panelError = nil }
                    try await Task.sleep(for: .milliseconds(750))
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.isPanelPresented && !Task.isCancelled else { return }
                if self.setPanelImages((try? self.iconCapture.cachedImages(matching: self.snapshots)) ?? [:]) {
                    self.refreshIconImageDiagnostics()
                }
                if self.panelError != nil { self.panelError = nil }
            }
        }
    }

    func closeIconPanel() {
        if isUIPreview { isPanelPresented = false; return }
        pendingPanelAction = nil
        pendingPanelItemID = nil
        panelTask?.cancel()
        panelTask = nil
        isPanelPresented = false
        controlRouter.presentationChanged(isPresented: false)
        setPanelImages([:])
        iconPanel?.close()
        statusBar?.apply(collapsed: isCollapsed, arranging: isArranging)
    }

    @discardableResult
    private func setPanelImages(_ images: [String: NSImage]) -> Bool {
        guard panelImages.count != images.count || !images.allSatisfy({ panelImages[$0.key] === $0.value }) else { return false }
        panelImages = images
        return true
    }

    func dismissIconPanelForFocusChange() {
        // Preparing the target may momentarily transfer focus. Keep its local
        // progress/error available until a real native presentation is known.
        guard !panelIsPreparingNativeAction else { return }
        closeIconPanel()
    }

    func panelPrimaryActionTitle(id: String) -> LocalizedMessage {
        let bundle = itemsByID[id]?.bundleIdentifier
        return TrayActivationPolicy.defaultAction(bundleIdentifier: bundle) == .application ? LocalizedMessage("打开应用") : LocalizedMessage("打开图标")
    }

    func canOpenPanelApplication(id: String) -> Bool {
        guard let source = snapshots.first(where: { $0.id == id }),
              let bundle = source.bundleIdentifier, !bundle.hasPrefix("com.apple."),
              bundle != Bundle.main.bundleIdentifier,
              let app = NSRunningApplication(processIdentifier: source.processIdentifier),
              app.bundleIdentifier == bundle, app.bundleURL?.pathExtension == "app" else { return false }
        return true
    }

    /// Shared lifecycle for application-window and native-icon operations.
    /// Keeping the busy transition here makes result presentation and idle
    /// scheduling follow the same path for both kinds of tray action.
    func beginPanelItemOperation(id: String, progress: LocalizedMessage) {
        panelTask?.cancel()
        panelTask = nil
        panelError = nil
        isActivatingPanelItem = true
        activePanelItemID = id
        panelIsPreparingNativeAction = true
        panelActivationError = nil
        trayItemErrors.removeValue(forKey: id)
        panelItemProgress = progress
    }

    func recordPanelItemFailure(id: String, message: LocalizedMessage) {
        panelActivationError = message
        trayItemErrors[id] = message
    }

    func finishPanelItemOperation(suspendedToken: UUID? = nil) {
        panelActivationTask = nil
        isActivatingPanelItem = false
        activePanelItemID = nil
        panelIsPreparingNativeAction = false
        panelItemProgress = nil
        if let suspendedToken, isPanelPresented, !preparingToTerminate, !stopping {
            iconPanel?.restoreAfterNativePresentationFailure(token: suspendedToken)
        }
    }

    func openPanelApplication(id: String) {
        if queuePanelActionForRecovery(id: id, kind: .application) { return }
        guard !isUIPreview, ensureDesktopSessionAvailable(), !panelInteractionBusy, !preparingToTerminate, isPanelPresented,
              panelItems.contains(where: { $0.id == id }), canOpenPanelApplication(id: id) else { return }
        let sessionGeneration = desktopSessionGeneration
        let requestedIdentity = snapshots.first(where: { $0.id == id }).flatMap(observedItemIdentity)
        beginPanelItemOperation(id: id, progress: LocalizedMessage("正在打开应用窗口…"))
        panelActivationTask = Task { [weak self] in
            guard let self else { return }
            var suspendedToken: UUID?
            defer {
                self.finishPanelItemOperation(suspendedToken: suspendedToken)
            }
            do {
                await self.passiveIconCaptureTask?.value
                try Task.checkCancellation()
                try await self.scanNow()
                try self.requireDesktopSession(generation: sessionGeneration)
                guard let source = self.snapshots.first(where: { $0.id == id }),
                      let identity = self.observedItemIdentity(source), self.ownerIsCurrent(identity),
                      identity == requestedIdentity,
                      self.canOpenPanelApplication(id: id),
                      let app = NSRunningApplication(processIdentifier: source.processIdentifier),
                      let url = app.bundleURL else { throw MenuBarAccessError.disappeared }
                let windowOwner = source.startupObservation ? MenuBarOwner(pid: identity.pid,
                    bundleIdentifier: identity.bundleIdentifier, name: source.ownerName, launchTime: identity.launchTime) : nil
                suspendedToken = self.iconPanel?.suspendForNativePresentation()
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                configuration.createsNewApplicationInstance = false
                let opened = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                try self.requireDesktopSession(generation: sessionGeneration)
                try Task.checkCancellation()
                guard opened.processIdentifier == source.processIdentifier,
                      self.ownerIsCurrent(identity) else { throw MenuBarAccessError.disappeared }
                let deadline = ProcessInfo.processInfo.systemUptime + 3
                var confirmed = false
                while ProcessInfo.processInfo.systemUptime < deadline {
                    try Task.checkCancellation()
                    try self.requireDesktopSession(generation: sessionGeneration)
                    guard !self.stopping, !self.preparingToTerminate, self.ownerIsCurrent(identity) else {
                        throw MenuBarAccessError.disappeared
                    }
                    if app.isActive {
                        if try await self.access.applicationWindowIsPresented(id: id, startupOwner: windowOwner) { confirmed = true; break }
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard confirmed else {
                    throw MenuTidyManagementError.positionApplication(LocalizedMessage("已请求打开应用，但尚未确认窗口出现。未补发图标点击；可将图标设为常驻后使用原生菜单。"))
                }
                Self.diagnosticLogger.notice("trayApplicationOpen windowConfirmed=true iconVisibilityUnchanged=true")
                self.closeIconPanel()
            } catch {
                guard self.ensureDesktopSessionAvailable(), sessionGeneration == self.desktopSessionGeneration else { return }
                let message = error is CancellationError ? LocalizedMessage("打开应用已取消。") : error.localizedMessage
                self.recordPanelItemFailure(id: id, message: message)
            }
        }
    }

    /// Use one native AX action. A managed item is temporarily placed beside
    /// our control, then returned to its hidden weight after its presentation closes.
    func activatePanelItem(id: String, useNativeAction: Bool = false) {
        if !useNativeAction, TrayActivationPolicy.defaultAction(bundleIdentifier: itemsByID[id]?.bundleIdentifier) == .application {
            openPanelApplication(id: id)
            return
        }
        if isUIPreview { return }
        if queuePanelActionForRecovery(id: id, kind: .nativeItem(useNativeAction: useNativeAction)) { return }
        guard ensureDesktopSessionAvailable(), positionRecoveryMessage == nil, interruptedNativePanelRecoveries.isEmpty,
              !isRecoveringPositions, !isActivatingPanelItem, !isApplying, !isRefreshing, !isArranging,
              !preparingToTerminate, isPanelPresented,
              panelItems.contains(where: { $0.id == id }) else { return }
        refreshPermissions()
        guard accessibilityGranted else { requestAccessibility(); return }
        let sessionGeneration = desktopSessionGeneration
        let requestedIdentity = snapshots.first(where: { $0.id == id }).flatMap(observedItemIdentity)
        beginPanelItemOperation(id: id, progress: LocalizedMessage("正在打开目标图标…"))
        panelActivationTask = Task { [weak self] in
            guard let self else { return }
            let actionStarted = ProcessInfo.processInfo.systemUptime
            Self.diagnosticLogger.notice("backgroundItemAction started=true")
            var candidates: [MenuBarPositionCandidate] = []
            var revealedKey: String?
            var nativeRevealedTarget: NativeVisibilityTarget?
            var nativeRevealedIdentity: ObservedItemGroupHistory.Identity?
            var actionIdentity: ObservedItemGroupHistory.Identity?
            var presentation: MenuBarItemPresentation?
            var unconfirmedBaseline: MenuBarPresentationBaseline?
            var revealVerified = false
            var pressAttempted = false
            var presentationClosed = false
            var canRestore = true
            var suspendedPanelToken: UUID?
            var startupAction: UUID?
            var dispatchID = id
            defer {
                if let startupAction {
                    Task { [access = self.access] in await access.discardStartupSelection(token: startupAction) }
                }
                self.finishPanelItemOperation(suspendedToken: suspendedPanelToken)
                self.statusBar?.apply(collapsed: self.isCollapsed, arranging: self.isArranging)
            }
            do {
                await self.passiveIconCaptureTask?.value
                try Task.checkCancellation()
                if self.testingEnvironment == nil, self.usesNativeAssessment {
                    startupAction = await self.access.selectStartupItem(id: id)
                }
                try await self.scanNow()
                guard let source = self.snapshots.first(where: { $0.id == id }),
                      let identity = self.observedItemIdentity(source), self.ownerIsCurrent(identity),
                      !source.startupObservation || startupAction != nil || self.testingEnvironment != nil,
                      requestedIdentity == identity else {
                    throw MenuBarAccessError.disappeared
                }
                actionIdentity = identity
                if self.usesNativeVisibility {
                    guard let evidence = self.nativeVisibilityEvidence[id],
                          evidence.identity == identity, self.ownerIsCurrent(evidence.identity),
                          let target = evidence.target, self.nativeTargetIsManaged(target) else {
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("此图标尚未连接到托盘，请在图标设置中重试。"))
                    }
                    nativeRevealedTarget = target
                    nativeRevealedIdentity = evidence.identity
                    try await self.temporarilyRevealNativeTarget(target)
                    try await self.waitForNativeVisibility(id: id, target: target,
                        identity: evidence.identity, visible: true)
                    if let startupAction {
                        try await self.access.waitForStartupRoot(token: startupAction)
                        try self.requireDesktopSession(generation: sessionGeneration)
                        try self.checkOperationDeadline()
                    }
                    // AirDrop's old source is removed while hidden. Bind its
                    // newly shown source before asking for actions or pressing.
                    try await self.scanNow(startupAction: startupAction)
                    if source.startupObservation, startupAction == nil {
                        guard self.snapshots.contains(where: { $0.id == id && !$0.startupObservation &&
                            self.observedItemIdentity($0) == identity }) else { throw MenuBarAccessError.disappeared }
                    }
                    if let startupAction {
                        dispatchID = try await self.access.consumeStartupSelection(token: startupAction)
                        guard let current = self.snapshots.first(where: { $0.id == dispatchID }),
                              let currentIdentity = self.observedItemIdentity(current),
                              ScanOwnerKey(currentIdentity) == ScanOwnerKey(identity),
                              self.ownerIsCurrent(currentIdentity) else { throw MenuBarAccessError.disappeared }
                        actionIdentity = currentIdentity
                    }
                    revealVerified = true
                }
                try self.requireDesktopSession(generation: sessionGeneration)
                if self.testingEnvironment == nil { try await self.access.validateItemActionSupport(id: dispatchID) }
                if self.usesPositionHiding,
                   let controlID = self.snapshots.first(where: { $0.ownIdentifier == "menu-tidy-toggle" })?.id {
                    candidates = try await self.access.prepareBackgroundPositionCandidates(ids: [id, controlID],
                        positions: self.positionStore.readPositions(), owners: self.menuBarScanInputs().owners)
                    if let target = candidates.first(where: { $0.id == id }),
                       let control = candidates.first(where: { $0.id == controlID }),
                       self.positionStore.managedHiddenEntries.contains(where: { $0.key == target.key }) {
                        revealedKey = target.key
                        let result = try await self.temporarilyRevealManagedItem(id: id, key: target.key, before: control.key)
                        try await self.completeHiddenLayoutRefresh(result.requiresLayoutRefresh)
                        guard result.isComplete else { throw MenuBarAccessError.rejected }
                        _ = try await self.waitForPositionVisibility(id: id, visible: true, candidates: candidates)
                        revealVerified = true
                    }
                }
                // Yield the popup layer before the source opens its own menu.
                // Keep the existing tray view so failures can return in place.
                suspendedPanelToken = self.iconPanel?.suspendForNativePresentation()
                let baseline = try await self.preparePanelItemPresentation(id: dispatchID)
                try self.requireDesktopSession(generation: sessionGeneration)
                pressAttempted = true
                presentation = try await self.pressPanelItem(id: dispatchID, baseline: baseline)
                if presentation == nil { unconfirmedBaseline = baseline }
                try self.requireDesktopSession(generation: sessionGeneration)
                try Task.checkCancellation()
                if let presentation {
                    self.panelIsPreparingNativeAction = false
                    self.closeIconPanel()
                    let actionElapsed = ProcessInfo.processInfo.systemUptime - actionStarted
                    Self.diagnosticLogger.notice("backgroundItemAction presentationConfirmed=true elapsedSeconds=\(actionElapsed)")
                    if revealedKey != nil || nativeRevealedTarget != nil {
                        // Popovers are often exposed as AXWindow. Moving their
                        // anchor immediately can dismiss them before interaction.
                        self.panelItemProgress = LocalizedMessage("目标界面已打开，关闭后自动恢复隐藏。")
                        var unknownSince: TimeInterval?
                        while !Task.isCancelled && !self.preparingToTerminate {
                            try self.requireDesktopSession(generation: sessionGeneration)
                            let status = await self.panelPresentationStatus(presentation, identity: actionIdentity)
                            try self.requireDesktopSession(generation: sessionGeneration)
                            switch status {
                            case .closed:
                                presentationClosed = true
                                break
                            case .open:
                                unknownSince = nil
                                try await Task.sleep(for: .milliseconds(200))
                                continue
                            case .unavailable:
                                let now = ProcessInfo.processInfo.systemUptime
                                if unknownSince == nil { unknownSince = now }
                                if now - (unknownSince ?? now) < 3 {
                                    try await Task.sleep(for: .milliseconds(200))
                                    continue
                                }
                                canRestore = false
                                if !self.usesNativeVisibility { self.positionLayoutRecoveryNeeded = true }
                                self.positionRecoveryMessage = LocalizedMessage("目标界面状态暂时无法确认。图标保留可见，关闭后可重试恢复位置。")
                            }
                            break
                        }
                    }
                } else {
                    // A status-item action can take a screenshot, toggle a
                    // setting, or intentionally show no UI. No new menu/window
                    // alone is not an error or permission to press again.
                    // The closure and hidden-state checks below still apply.
                    if let actionIdentity, self.panelItemOwnerHasEnded(actionIdentity) {
                        presentationClosed = true
                    } else {
                        Self.diagnosticLogger.notice("backgroundItemAction presentationConfirmed=false")
                    }
                }
            } catch is CancellationError {
                if self.ensureDesktopSessionAvailable(), sessionGeneration == self.desktopSessionGeneration {
                    self.panelActivationError = LocalizedMessage("后台操作已取消。")
                }
            } catch {
                if self.ensureDesktopSessionAvailable(), sessionGeneration == self.desktopSessionGeneration {
                    if case MenuBarAccessError.disappeared = error,
                       let actionIdentity, self.panelItemOwnerHasEnded(actionIdentity) {
                        presentationClosed = true
                        Self.diagnosticLogger.notice("backgroundItemAction ownerExited=true")
                    } else {
                        await self.refreshAfterHiddenFailure(error)
                        self.panelActivationError = error.localizedMessage
                        Self.diagnosticLogger.notice("backgroundItemAction failed=true")
                    }
                }
            }
            if !self.ensureDesktopSessionAvailable() || sessionGeneration != self.desktopSessionGeneration {
                canRestore = false
                if let target = nativeRevealedTarget, let identity = nativeRevealedIdentity {
                    self.deferNativePanelRecovery(id: id, target: target, identity: identity)
                }
            }
            if canRestore, (revealedKey != nil || nativeRevealedTarget != nil), pressAttempted, !presentationClosed,
               !self.preparingToTerminate, !self.stopping {
                let retainedPresentation = presentation
                let wasCancelled = Task.isCancelled
                let checkClosure = Task { @MainActor in
                    if let retainedPresentation {
                        guard self.ensureDesktopSessionAvailable(), sessionGeneration == self.desktopSessionGeneration else { return false }
                        if wasCancelled, retainedPresentation.kind == .menu {
                            if self.testingEnvironment == nil { await self.access.cancelCurrentMenuPresentation() }
                        }
                        for _ in 0..<4 {
                            guard self.ensureDesktopSessionAvailable(), sessionGeneration == self.desktopSessionGeneration else { return false }
                            let status = await self.panelPresentationStatus(retainedPresentation, identity: actionIdentity)
                            guard self.ensureDesktopSessionAvailable(), sessionGeneration == self.desktopSessionGeneration else { return false }
                            if status == .closed { return true }
                            try? await Task.sleep(for: .milliseconds(150))
                        }
                        return false
                    }
                    guard self.ensureDesktopSessionAvailable(), sessionGeneration == self.desktopSessionGeneration else { return false }
                    return await self.panelHasVisiblePresentation(id: dispatchID, identity: actionIdentity,
                        baseline: unconfirmedBaseline) == false
                }
                canRestore = await checkClosure.value
                if !canRestore, self.ensureDesktopSessionAvailable(), sessionGeneration == self.desktopSessionGeneration {
                    if !self.usesNativeVisibility { self.positionLayoutRecoveryNeeded = true }
                    let warning = LocalizedMessage("目标界面尚未确认关闭。图标保留可见，关闭后可重试恢复位置。")
                    self.positionRecoveryMessage = warning
                    if let target = nativeRevealedTarget, let identity = nativeRevealedIdentity,
                       let baseline = unconfirmedBaseline, !presentationClosed {
                        self.schedulePendingNativePresentationRecovery(id: dispatchID, identity: identity,
                            target: target, baseline: baseline, warning: warning,
                            sessionGeneration: sessionGeneration, layoutGeneration: self.screenLayoutGeneration,
                            startedAt: self.maintenanceUptime)
                    }
                }
            }
            if let presentation { await self.access.discardPresentation(presentation) }
            // Cleanup is independent of the caller's cancellation; the ledger
            // remains authoritative if conditional restoration cannot complete.
            if canRestore, let key = revealedKey {
                let retainedCandidates = candidates
                let hadVisibleProof = revealVerified
                let cleanup = Task { @MainActor in
                    var verificationCandidates: [MenuBarPositionCandidate] = []
                    var positionRestored = false
                    do {
                        let result = try self.restoreTemporaryManagedItem(key: key)
                        try await self.completeHiddenLayoutRefresh(result.requiresLayoutRefresh)
                        guard result.isComplete else { throw MenuBarAccessError.rejected }
                        positionRestored = true
                        if AXIsProcessTrusted(), self.accessibilityGranted,
                           !self.stopping, !self.preparingToTerminate,
                           actionIdentity.map({ !self.panelItemOwnerHasEnded($0) }) == true {
                            // The target window may remain open longer than
                            // a position lease. Renew proof, never its expiry.
                            try await self.scanNow()
                            verificationCandidates = try await self.access.prepareBackgroundPositionCandidates(
                                ids: retainedCandidates.map(\.id), positions: self.positionStore.readPositions(),
                                owners: self.menuBarScanInputs().owners)
                            guard verificationCandidates.count == retainedCandidates.count,
                                  verificationCandidates.allSatisfy({ fresh in
                                      retainedCandidates.contains { old in
                                          old.id == fresh.id && old.key == fresh.key &&
                                              old.processIdentifier == fresh.processIdentifier &&
                                              old.launchTime == fresh.launchTime && old.bundleIdentifier == fresh.bundleIdentifier
                                      }
                                  }) else { throw MenuBarAccessError.disappeared }
                            _ = try await self.waitForPositionVisibility(id: id, visible: false,
                                candidates: verificationCandidates, hadVerifiedReveal: hadVisibleProof, budget: .cleanup)
                        }
                        Self.diagnosticLogger.notice("backgroundItemAction hiddenPositionRestored=true")
                    } catch {
                        if case MenuBarAccessError.disappeared = error, positionRestored,
                           let actionIdentity, self.panelItemOwnerHasEnded(actionIdentity) {
                            self.verifiedPositionGroups.removeValue(forKey: id)
                            self.verifiedPositionEvidence.removeValue(forKey: id)
                            self.actualGroups.removeValue(forKey: id)
                            self.rebuildRows()
                        } else {
                            await self.refreshAfterHiddenFailure(error)
                            self.verifiedPositionGroups.removeValue(forKey: id)
                            self.verifiedPositionEvidence.removeValue(forKey: id)
                            self.actualGroups.removeValue(forKey: id)
                            self.rebuildRows()
                            self.positionLayoutRecoveryNeeded = true
                            self.positionRecoveryMessage = LocalizedMessage("临时显示位置尚未恢复：\(error.localizedMessage)")
                        }
                    }
                    await self.access.discardBackgroundPositionCandidates(verificationCandidates)
                }
                await cleanup.value
            }
            if canRestore, let target = nativeRevealedTarget, let identity = nativeRevealedIdentity {
                let cleanup = Task { @MainActor in
                    var restoreAttempted = false
                    do {
                        try self.requireDesktopSession(generation: sessionGeneration)
                        let shouldHide = !self.panelItemOwnerHasEnded(identity) &&
                            !self.stopping && !self.preparingToTerminate && (self.testingEnvironment != nil || AXIsProcessTrusted()) &&
                            self.latestNativeGroup(id: id, target: target) != .visible
                        if shouldHide { try self.rehideNativeTarget(target) }
                        else {
                            restoreAttempted = true
                            try self.restoreNativeTarget(target)
                            if self.usesNativeAssessment { try await self.nativeAssessmentStore.waitForPendingActivation() }
                            try self.requireDesktopSession(generation: sessionGeneration)
                        }
                        if shouldHide, startupAction != nil, case .application(let bundle) = target {
                            // A fresh scan may have replaced the session ID.
                            // Restore by the verified owner before allowing
                            // another explicit selection of the current row.
                            try await self.waitForNativeVisibility(id: id, target: target, identity: identity, visible: false)
                            self.reconnectConfirmedStartupApplications(revealedBundle: bundle)
                            self.rebuildRows()
                        } else if shouldHide, let evidence = self.nativeVisibilityEvidence[id] {
                            try await self.waitForNativeVisibility(id: id, target: target,
                                identity: evidence.identity, visible: false)
                        }
                        if !shouldHide {
                            self.removeNativeEvidence(target: target)
                            self.pruneObservedGroupHistory()
                            self.rebuildRows()
                        }
                        Self.diagnosticLogger.notice("backgroundItemAction nativeHiddenRestored=true")
                    } catch {
                        if !self.ensureDesktopSessionAvailable() || sessionGeneration != self.desktopSessionGeneration {
                            self.deferNativePanelRecovery(id: id, target: target, identity: identity)
                        } else if !restoreAttempted, self.panelItemOwnerHasEnded(identity) {
                            do {
                                try self.restoreNativeTarget(target)
                                if self.usesNativeAssessment { try await self.nativeAssessmentStore.waitForPendingActivation() }
                                try self.requireDesktopSession(generation: sessionGeneration)
                                self.removeNativeEvidence(target: target)
                                self.pruneObservedGroupHistory()
                                self.rebuildRows()
                            } catch {
                                if !self.ensureDesktopSessionAvailable() || sessionGeneration != self.desktopSessionGeneration {
                                    self.deferNativePanelRecovery(id: id, target: target, identity: identity)
                                } else {
                                    self.removeNativeEvidence(target: target)
                                    self.rebuildRows()
                                    self.positionRecoveryMessage = LocalizedMessage("图标显示状态尚未恢复：\(error.localizedMessage)")
                                }
                            }
                        } else {
                            if !restoreAttempted, self.deferPendingAssessmentHide(target) { return }
                            self.removeNativeEvidence(target: target)
                            self.rebuildRows()
                            self.positionRecoveryMessage = LocalizedMessage("图标显示状态尚未恢复：\(error.localizedMessage)")
                        }
                    }
                }
                await cleanup.value
            }
            if !self.ensureDesktopSessionAvailable() || sessionGeneration != self.desktopSessionGeneration {
                if let target = nativeRevealedTarget, let identity = nativeRevealedIdentity {
                    self.deferNativePanelRecovery(id: id, target: target, identity: identity)
                }
            }
            await self.access.discardBackgroundPositionCandidates(candidates)
            if let actionIdentity, self.panelItemOwnerHasEnded(actionIdentity) {
                self.retireEndedPanelOwner(actionIdentity)
            }
            if let error = self.panelActivationError ?? self.positionRecoveryMessage {
                self.trayItemErrors[id] = error
            }
        }
    }

    func cancelPanelItemActivation() {
        panelActivationTask?.cancel()
    }

    private func schedulePendingNativePresentationRecovery(id: String,
        identity: ObservedItemGroupHistory.Identity, target: NativeVisibilityTarget,
        baseline: MenuBarPresentationBaseline, warning: LocalizedMessage,
        sessionGeneration: Int, layoutGeneration: Int, startedAt: TimeInterval) {
        guard pendingNativePresentationRecovery == nil, !stopping, !preparingToTerminate else { return }
        pendingNativePresentationRecovery = PendingNativePresentationRecovery(
            id: id, identity: identity, target: target, baseline: baseline, warning: warning,
            sessionGeneration: sessionGeneration, layoutGeneration: layoutGeneration,
            startedAt: startedAt, nextCheck: 0, closedReadings: 0)
        Self.diagnosticLogger.notice("backgroundItemAction delayedRecoveryScheduled=true firstDueSeconds=1")
        rescheduleMaintenanceTimer()
        startPendingNativePresentationRecoveryIfDue(at: maintenanceUptime)
    }

    private func cancelPendingNativePresentationRecovery() {
        pendingNativePresentationRecovery = nil
        pendingNativePresentationRecoveryTask?.cancel()
        pendingNativePresentationRecoveryTask = nil
        rescheduleMaintenanceTimer()
    }

    @discardableResult
    private func runPendingNativePresentationRecoveryIfDue(at now: TimeInterval) -> Bool {
        guard pendingNativePresentationRecovery != nil else { return false }
        startPendingNativePresentationRecoveryIfDue(at: now)
        return pendingNativePresentationRecoveryTask != nil
    }

    private func startPendingNativePresentationRecoveryIfDue(at now: TimeInterval) {
        if panelInteractionBusy, var pending = pendingNativePresentationRecovery,
           now >= pending.startedAt + Self.pendingNativePresentationDelays[min(pending.nextCheck,
               Self.pendingNativePresentationDelays.count - 1)] {
            pending.startedAt = now
            pendingNativePresentationRecovery = pending
            return
        }
        guard pendingNativePresentationRecoveryTask == nil,
              var pending = pendingNativePresentationRecovery,
              pending.nextCheck < Self.pendingNativePresentationDelays.count,
              now >= pending.startedAt + Self.pendingNativePresentationDelays[pending.nextCheck],
              !panelInteractionBusy, !sessionResumePending else { return }
        pending.nextCheck += 1
        pendingNativePresentationRecovery = pending
        let token = pending.baseline.token
        pendingNativePresentationRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingNativePresentationRecoveryTask = nil; self.rescheduleMaintenanceTimer() }
            await self.performPendingNativePresentationRecovery(token: token)
        }
    }

    private func pendingNativePresentationStillValid(_ pending: PendingNativePresentationRecovery) -> Bool {
        guard ensureDesktopSessionAvailable(), !stopping, !preparingToTerminate,
              pending.sessionGeneration == desktopSessionGeneration,
              pending.layoutGeneration == screenLayoutGeneration,
              positionRecoveryMessage == pending.warning, nativeRecoveryIssue == nil,
              nativeTargetIsManaged(pending.target), nativeTargetIsRevealed(pending.target),
              latestNativeGroup(id: pending.id, target: pending.target) != .visible,
              ownerIsCurrent(pending.identity) else { return false }
        guard let source = snapshots.first(where: { observedItemIdentity($0) == pending.identity }) else { return false }
        if case .application = pending.target { return source.bundleIdentifier == pending.identity.bundleIdentifier }
        return source.id == pending.id
    }

    private func performPendingNativePresentationRecovery(token: UUID) async {
        guard let pending = pendingNativePresentationRecovery,
              pending.baseline.token == token,
              pendingNativePresentationStillValid(pending) else {
            if pendingNativePresentationRecovery?.baseline.token == token { pendingNativePresentationRecovery = nil }
            return
        }
        let observed = await panelHasVisiblePresentation(id: pending.id, identity: pending.identity,
            baseline: pending.baseline)
        guard var current = pendingNativePresentationRecovery,
              current.baseline.token == token,
              pendingNativePresentationStillValid(current) else {
            if pendingNativePresentationRecovery?.baseline.token == token { pendingNativePresentationRecovery = nil }
            return
        }
        guard observed == false else {
            current.closedReadings = 0
            pendingNativePresentationRecovery = current.nextCheck < Self.pendingNativePresentationDelays.count ? current : nil
            return
        }

        current.closedReadings += 1
        guard current.closedReadings >= 2 else {
            pendingNativePresentationRecovery = current.nextCheck < Self.pendingNativePresentationDelays.count ? current : nil
            return
        }
        do {
            try rehideNativeTarget(current.target)
            try await waitForNativeVisibility(id: current.id, target: current.target,
                identity: current.identity, visible: false)
            guard ensureDesktopSessionAvailable(), current.sessionGeneration == desktopSessionGeneration,
                  current.layoutGeneration == screenLayoutGeneration else { throw CancellationError() }
            let recoveredID = snapshots.first(where: { observedItemIdentity($0) == current.identity })?.id ?? current.id
            let group = latestNativeGroup(id: recoveredID, target: current.target)
            nativeVisibilityEvidence[recoveredID] = NativeVisibilityEvidence(identity: current.identity,
                target: current.target, group: group)
            actualGroups[recoveredID] = group
            if positionRecoveryMessage == current.warning { positionRecoveryMessage = nil }
            if trayItemErrors[recoveredID] == current.warning { trayItemErrors.removeValue(forKey: recoveredID) }
            if panelActivationError == current.warning { panelActivationError = nil }
            rebuildRows()
            pendingNativePresentationRecovery = nil
            Self.diagnosticLogger.notice("backgroundItemAction delayedRecoveryCompleted=true closedReadings=2")
        } catch is CancellationError {
            if current.sessionGeneration == desktopSessionGeneration && !stopping && !preparingToTerminate {
                pendingNativePresentationRecovery = nil
            }
        } catch {
            let message = LocalizedMessage("图标显示状态尚未恢复：\(error.localizedMessage)")
            if positionRecoveryMessage == current.warning { positionRecoveryMessage = message }
            if trayItemErrors[current.id] == current.warning { trayItemErrors[current.id] = message }
            pendingNativePresentationRecovery = nil
        }
    }

    private func deferNativePanelRecovery(id: String, target: NativeVisibilityTarget,
                                         identity: ObservedItemGroupHistory.Identity) {
        let alreadyPending = interruptedNativePanelRecoveries[target] != nil
        interruptedNativePanelRecoveries[target] = InterruptedNativePanelRecovery(id: id, identity: identity)
        if !alreadyPending { Self.diagnosticLogger.notice("backgroundItemAction recoveryDeferredUntilSessionResume=true") }
    }

    /// Retain one new user click during resume, never the pre-lock menu
    /// command. Repeated clicks replace the request; closing the tray cancels it.
    private func queuePanelActionForRecovery(id: String, kind: PendingPanelActionKind) -> Bool {
        guard ensureDesktopSessionAvailable(), isPanelPresented, sessionResumePending,
              !interruptedNativePanelRecoveries.isEmpty || isResumingPanelRecovery,
              !isActivatingPanelItem, !isApplying, !isRecoveringPositions, !isArranging,
              !stopping, !preparingToTerminate, positionRecoveryMessage == nil,
              panelItems.contains(where: { $0.id == id }),
              let source = snapshots.first(where: { $0.id == id }),
              let identity = observedItemIdentity(source), ownerIsCurrent(identity) else { return false }
        pendingPanelAction = PendingPanelAction(id: id, identity: identity, kind: kind, sessionGeneration: desktopSessionGeneration)
        pendingPanelItemID = id
        Self.diagnosticLogger.notice("backgroundItemAction newUserClickQueuedUntilRecovery=true")
        return true
    }

    private func resumePendingPanelAction(succeeded: Bool, generation: Int) {
        guard let pending = pendingPanelAction, pending.sessionGeneration == generation,
              generation == desktopSessionGeneration else { return }
        pendingPanelAction = nil
        pendingPanelItemID = nil
        guard succeeded, interruptedNativePanelRecoveries.isEmpty,
              ensureDesktopSessionAvailable(), isPanelPresented, !panelInteractionBusy,
              !stopping, !preparingToTerminate else { return }
        guard ownerIsCurrent(pending.identity),
              snapshots.first(where: { $0.id == pending.id }).flatMap(observedItemIdentity) == pending.identity,
              panelItems.contains(where: { $0.id == pending.id }) else {
            recordPanelItemFailure(id: pending.id, message: LocalizedMessage("图标身份已变化，请重新选择图标。"))
            return
        }
        Self.diagnosticLogger.notice("backgroundItemAction queuedUserClickResumed=true")
        switch pending.kind {
        case .nativeItem(let useNativeAction): activatePanelItem(id: pending.id, useNativeAction: useNativeAction)
        case .application: openPanelApplication(id: pending.id)
        }
    }

    /// The native ledger retains the exact temporary reveal across the pause.
    /// Resume uses a fresh scan and never repeats the third-party menu action.
    private func recoverInterruptedNativePanelActions() async throws {
        guard !interruptedNativePanelRecoveries.isEmpty else { return }
        for (target, recovery) in interruptedNativePanelRecoveries {
            try checkOperationDeadline()
            do {
                guard nativeTargetIsManaged(target) else {
                    interruptedNativePanelRecoveries.removeValue(forKey: target)
                    continue
                }
                guard ownerIsCurrent(recovery.identity),
                      snapshots.first(where: { $0.id == recovery.id }).flatMap(observedItemIdentity) == recovery.identity else {
                    // A changed source may not inherit the old action's proof.
                    try restoreNativeTarget(target)
                    removeNativeEvidence(target: target)
                    interruptedNativePanelRecoveries.removeValue(forKey: target)
                    continue
                }
                let group = latestNativeGroup(id: recovery.id, target: target)
                if group == .visible {
                    try restoreNativeTarget(target)
                    removeNativeEvidence(target: target)
                } else {
                    try rehideNativeTarget(target)
                    try await waitForNativeVisibility(id: recovery.id, target: target, identity: recovery.identity, visible: false)
                    confirmNativeRule(ItemRule(id: recovery.id, name: itemsByID[recovery.id]?.name ?? "",
                        bundleIdentifier: recovery.identity.bundleIdentifier, visibility: group), identity: recovery.identity, target: target)
                }
                interruptedNativePanelRecoveries.removeValue(forKey: target)
                Self.diagnosticLogger.notice("backgroundItemAction resumedHiddenRestored=true")
            } catch is CancellationError { throw CancellationError() }
            catch {
                if deferPendingAssessmentHide(target) {
                    interruptedNativePanelRecoveries.removeValue(forKey: target)
                    continue
                }
                removeNativeEvidence(target: target)
                positionRecoveryMessage = LocalizedMessage("图标显示状态尚未恢复：\(error.localizedMessage)")
                throw error
            }
        }
        rebuildRows()
    }

    private func preparePanelItemPresentation(id: String) async throws -> MenuBarPresentationBaseline {
        #if DEBUG
        if testingEnvironment != nil { return .testing() }
        #endif
        return try await access.prepareItemPresentation(id: id)
    }

    private func pressPanelItem(id: String, baseline: MenuBarPresentationBaseline) async throws -> MenuBarItemPresentation? {
        #if DEBUG
        if let testingEnvironment {
            testingEnvironment.panelPressCount += 1
            try await testingEnvironment.beforePanelPress?()
            return testingEnvironment.panelPressReturnsPresentation ? .testingMenu() : nil
        }
        #endif
        return try await access.pressItem(id: id, baseline: baseline)
    }

    private func panelHasVisiblePresentation(id: String,
                                             identity: ObservedItemGroupHistory.Identity?,
                                             baseline: MenuBarPresentationBaseline? = nil) async -> Bool? {
        if let identity, panelItemOwnerHasEnded(identity) { return false }
        let visible: Bool?
        if let testingEnvironment {
            testingEnvironment.panelVisibilityReadCount += 1
            if let check = testingEnvironment.panelHasVisiblePresentation { visible = await check() }
            else { visible = false }
        } else {
            visible = await access.hasVisiblePresentation(id: id, baseline: baseline)
        }
        if let identity, panelItemOwnerHasEnded(identity) { return false }
        return visible
    }

    private func panelItemOwnerHasEnded(_ identity: ObservedItemGroupHistory.Identity) -> Bool {
        nativeOwnerHasEnded(ScanOwnerKey(identity))
    }

    private func retireEndedPanelOwner(_ identity: ObservedItemGroupHistory.Identity) {
        let ownerKey = ScanOwnerKey(identity)
        let departedIDs = Set(snapshots.filter {
            $0.processIdentifier == identity.pid && snapshotOwnerKeys[$0.processIdentifier] == ownerKey
        }.map(\.id))
        snapshots.removeAll { departedIDs.contains($0.id) }
        if snapshotOwnerKeys[identity.pid] == ownerKey { snapshotOwnerKeys.removeValue(forKey: identity.pid) }
        for id in departedIDs {
            actualGroups.removeValue(forKey: id)
            verifiedPositionGroups.removeValue(forKey: id)
            verifiedPositionEvidence.removeValue(forKey: id)
        }
        pruneObservedGroupHistory()
        rebuildRows()
        trayDiscoveryNeeded = true
    }

    private func panelPresentationStatus(_ presentation: MenuBarItemPresentation,
                                         identity: ObservedItemGroupHistory.Identity?) async -> MenuBarPresentationStatus {
        if let identity, panelItemOwnerHasEnded(identity) { return .closed }
        let status: MenuBarPresentationStatus
        if let testingEnvironment {
            testingEnvironment.panelStatusReadCount += 1
            status = await testingEnvironment.panelPresentationStatus?() ?? .closed
        } else {
            status = await access.presentationStatus(presentation)
        }
        if let identity, panelItemOwnerHasEnded(identity) { return .closed }
        return status
    }

    func beginArrangement() {
        if isUIPreview { managementMessage = LocalizedMessage("预览不会移动真实菜单栏图标。"); return }
        guard !usesNativeVisibility else { openTraySettings(); return }
        guard !preparingToTerminate, !stopping, !isRecoveringPositions, !isActivatingPanelItem,
              !isApplying, !isRefreshing, !isArranging else { return }
        closeIconPanel()
        refreshPermissions()
        guard accessibilityGranted else { requestAccessibility(); onShowSettings?(); return }
        guard !isRefreshing, !isRecoveringPositions else { return }
        refreshEnvironment()
        guard environmentIssue == nil else {
            managementError = LocalizedMessage("请先退出其他菜单栏整理器，再使用菜单栏拖拽分组。")
            onShowSettings?()
            return
        }
        guard usesPositionHiding else { enterArrangement(); return }
        cancelPassiveIconCapture()
        let recoveryGeneration = beginPositionRecovery()
        managementError = nil
        managementMessage = LocalizedMessage("正在恢复原始位置并确认拖拽分界…")
        workTask = Task {
            defer {
                finishPositionRecovery(recoveryGeneration)
                applyState()
            }
            do {
                await passiveIconCaptureTask?.value
                try Task.checkCancellation()
                guard !stopping, !preparingToTerminate, accessibilityGranted,
                      positionStore.pendingTransactions.isEmpty,
                      positionStore.recoveryJournalIssue == nil,
                      positionStore.hiddenLedgerRecoveryIssue == nil,
                      !positionLayoutRecoveryNeeded else {
                    throw MenuTidyManagementError.positionApplication(LocalizedMessage("仍有未完成的位置恢复，请先处理恢复记录，再开始拖拽。"))
                }
                // Restore only our last written values. An external edit is a
                // conflict, not permission to replace the user's current order.
                let result = try positionStore.restoreAllHidden()
                try await completeHiddenLayoutRefresh(result.requiresLayoutRefresh)
                verifiedPositionGroups.removeAll()
                verifiedPositionEvidence.removeAll()
                actualGroups.removeAll()
                rebuildRows()
                guard result.isComplete else {
                    throw MenuTidyManagementError.positionApplication(LocalizedMessage("部分位置已被外部修改，已保留恢复记录，没有覆盖这些修改。"))
                }
                try Task.checkCancellation()
                guard !stopping, !preparingToTerminate, accessibilityGranted else { throw MenuBarAccessError.cancelled }
                try await prepareNativeArrangementBoundaries()
                try Task.checkCancellation()
                guard !stopping, !preparingToTerminate, accessibilityGranted,
                      positionRecoveryGeneration == recoveryGeneration else { throw MenuBarAccessError.cancelled }
                positionRecoveryMessage = nil
                enterArrangement()
            } catch {
                await refreshAfterHiddenFailure(error)
                guard !stopping, !preparingToTerminate,
                      positionRecoveryGeneration == recoveryGeneration else { return }
                managementMessage = nil
                positionRecoveryMessage = LocalizedMessage("拖拽前的位置或分界准备未完成：\(error.localizedMessage)")
                managementError = positionRecoveryMessage
            }
        }
    }

    private func enterArrangement() {
        arrangementSequence += 1
        temporarilyRevealingAll = false
        beforeTemporaryRevealCollapsed = nil
        managementError = nil
        managementMessage = LocalizedMessage("按住 ⌘ 拖动图标：「常隐」左侧始终隐藏；「常隐」与「收起」之间收起后隐藏；「收起」右侧常驻。拖好后点击「···」完成并收起。")
        state.beginArrangement()
        applyState()
    }

    private func prepareNativeArrangementBoundaries() async throws {
        guard let statusBar else { throw MenuBarAccessError.disappeared }
        // The recovery latch still owns this preparation. Only short, labeled
        // owned markers are shown; the user's dragging session starts later.
        statusBar.apply(collapsed: false, arranging: true)
        try await statusBar.refreshPreferredPositions()
        try await scanManagementAnchors()
        let ids = try anchorIDs()
        guard Set([ids.control, ids.regular, ids.always]).count == 3 else { throw MenuBarAccessError.disappeared }
        let candidates = try await access.prepareBackgroundPositionCandidates(
            ids: [ids.control, ids.regular, ids.always], positions: positionStore.readPositions(),
            owners: menuBarScanInputs().owners)
        defer { Task { await access.discardBackgroundPositionCandidates(candidates) } }
        let expected = [ids.control: ManualArrangementBoundaryPolicy.controlKey,
                        ids.regular: ManualArrangementBoundaryPolicy.regularKey,
                        ids.always: ManualArrangementBoundaryPolicy.alwaysKey]
        guard candidates.count == 3, Set(candidates.map(\.id)).count == 3,
              candidates.allSatisfy({ candidate in
                  expected[candidate.id] == candidate.key && candidate.processIdentifier == getpid() &&
                      candidate.bundleIdentifier == Bundle.main.bundleIdentifier
              }), let moves = ManualArrangementBoundaryPolicy.moves(positions: try positionStore.readPositions()) else {
            throw MenuBarAccessError.disappeared
        }
        let byKey = Dictionary(uniqueKeysWithValues: candidates.map { ($0.key, $0) })
        for move in moves {
            try Task.checkCancellation()
            guard let source = byKey[move.key], let anchor = byKey[move.beforeKey] else {
                throw MenuBarAccessError.disappeared
            }
            try await performStoredPositionMove(source, before: anchor, validating: candidates) {
                try await self.verifyNativeArrangementBoundaries(ids: [source.id, anchor.id])
            }
        }
        try await access.validateBackgroundPositionCandidates(candidates,
            positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
        try await verifyNativeArrangementBoundaries(ids: [ids.always, ids.regular, ids.control])
        try await access.validateBackgroundPositionCandidates(candidates,
            positions: positionStore.readPositions(), owners: menuBarScanInputs().owners)
    }

    private func verifyNativeArrangementBoundaries(ids: [String]) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var previous: [CGRect]?
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            guard !stopping, !preparingToTerminate, accessibilityGranted else { throw MenuBarAccessError.cancelled }
            try await scanNow()
            var frames: [CGRect] = []
            for id in ids {
                let matches = snapshots.filter { $0.id == id && $0.processIdentifier == getpid() &&
                    $0.ownIdentifier != nil && $0.hasReliableGeometry }
                guard matches.count == 1 else { break }
                let inspection = await access.inspectVisibility(id: id)
                guard inspection.hasEntry, inspection.centerHit, let frame = inspection.frame else { break }
                frames.append(frame)
            }
            let valid = frames.count == ids.count && ManualArrangementBoundaryPolicy.orderedFrames(frames) &&
                frames.dropFirst().allSatisfy { sameDisplay(frames[0], $0) }
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            if valid, previous == frames { return }
            previous = valid ? frames : nil
            try await Task.sleep(for: .milliseconds(120))
        }
        throw MenuTidyManagementError.positionApplication(LocalizedMessage("自有分界的实际位置尚未确认。请在主菜单栏留出空间后重试；尚未进入拖拽整理。"))
    }

    /// Native dragging belongs to macOS. We only read the settled positions;
    /// never run synthetic moves or acquire the automated overflow pointer lease.
    func finishArrangement() {
        if isUIPreview { return }
        guard !preparingToTerminate, !stopping, !isRecoveringPositions,
              isArranging, !isApplying, !isRefreshing else { return }
        refreshPermissions()
        guard isArranging, accessibilityGranted else { return }
        refreshEnvironment()
        guard environmentIssue == nil else {
            managementError = LocalizedMessage("检测到其他菜单栏整理器，请退出它后再完成拖拽。")
            applyState()
            return
        }
        guard NSEvent.pressedMouseButtons == 0 else {
            managementError = LocalizedMessage("请松开鼠标后，再点击「完成拖拽并收起」。")
            return
        }
        let sequence = arrangementSequence
        isRefreshing = true
        managementError = nil
        managementMessage = LocalizedMessage("正在确认拖拽后的分组位置…")
        applyState()
        workTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.arrangementSequence == sequence {
                    self.isRefreshing = false
                    self.applyState()
                }
            }
            var nativeGroupsConfirmed = false
            do {
                try await Task.sleep(for: .milliseconds(350))
                try await self.scanNow()
                let first = try self.manualArrangementObservation()
                try await Task.sleep(for: .milliseconds(200))
                try await self.scanNow()
                let second = try self.manualArrangementObservation()
                guard !Task.isCancelled, !self.stopping, self.isArranging,
                      self.arrangementSequence == sequence, AXIsProcessTrusted(),
                      NSEvent.pressedMouseButtons == 0 else { throw MenuBarAccessError.cancelled }
                let confirmed = second.values.filter { first[$0.id]?.visibility == $0.visibility }
                let merged = ManualArrangementRules.reconcile(saved: self.rules, drafts: self.drafts,
                                                              observed: Array(confirmed))
                self.rules = merged.saved
                self.drafts = merged.drafts
                self.persistRules()
                for rule in confirmed {
                    self.pendingDrafts.removeVerified(rule, sessionIdentity: self.draftSessionIdentity(for: rule.id))
                }
                self.persistDrafts()
                // Native placement remains authoritative for the always-hidden
                // boundary, even for unidentifiable/session-only overflow items.
                self.usesNativeAlwaysSection = true
                self.defaults.set(true, forKey: "usesNativeAlwaysSection")
                self.hasCompletedSetup = true
                self.defaults.set(true, forKey: "hasCompletedSetup")
                nativeGroupsConfirmed = true
                self.temporarilyRevealingAll = false
                self.state.finishArrangement(collapse: true)
                self.rebuildRows()
                if self.usesPositionHiding {
                    self.isArranging = false
                    self.applyState()
                    _ = try await self.applyPositionHidingRules(requestedIDs: confirmed.map(\.id),
                        confirmedRules: Array(confirmed))
                }
                if self.screenCaptureGranted {
                    do { try await self.prepareIconImages() }
                    catch { self.panelError = error.localizedMessage }
                }
                guard !Task.isCancelled, !self.stopping, self.arrangementSequence == sequence else { return }
                let available = self.items.filter { $0.isAvailable && $0.canMove }.count
                let unknown = max(0, available - confirmed.count)
                self.managementMessage = LocalizedMessage("\(confirmed.count) 个图标分类已确认并同步。") +
                    (unknown > 0 ? LocalizedMessage("另有 \(unknown) 个图标位置未确认，保留原有记录。") : "") +
                    (self.hasPendingChanges ? LocalizedMessage("界面中尚未应用的选择已保留。") : "")
            } catch {
                guard !Task.isCancelled, !self.stopping, self.arrangementSequence == sequence else { return }
                self.managementError = nativeGroupsConfirmed
                    ? LocalizedMessage("拖拽分类已确认并保存，但后台隐藏尚未完成：\(error.localizedMessage) 可在管理页重试应用；未提交的界面草稿仍保留。")
                    : LocalizedMessage("暂时无法确认拖拽结果：\(error.localizedMessage) 请确认从左到右为「常隐」「收起」「···」，空间不足时打开系统溢出区，再重试完成；也可保持全部展开退出。")
                self.managementMessage = nil
            }
        }
    }

    private func manualArrangementObservation() throws -> [String: ItemRule] {
        guard NSEvent.pressedMouseButtons == 0 else { throw MenuBarAccessError.cancelled }
        let ids = try anchorIDs()
        guard let always = snapshots.first(where: { $0.id == ids.always }),
              let regular = snapshots.first(where: { $0.id == ids.regular }),
              let control = snapshots.first(where: { $0.id == ids.control }),
              always.hasReliableGeometry, regular.hasReliableGeometry, control.hasReliableGeometry,
              always.frame.maxX <= regular.frame.minX + 1,
              regular.frame.maxX <= control.frame.minX + 1,
              abs(always.frame.midY - regular.frame.midY) < 8,
              abs(control.frame.midY - regular.frame.midY) < 8,
              sameDisplay(always.frame, regular.frame), sameDisplay(control.frame, regular.frame) else {
            throw MenuBarAccessError.invalidGeometry
        }
        var observed: [String: ItemRule] = [:]
        let counts = Dictionary(grouping: snapshots, by: \.id).mapValues(\.count)
        for item in snapshots where item.ownIdentifier == nil && item.canMove &&
            item.bundleIdentifier != Bundle.main.bundleIdentifier && counts[item.id] == 1 &&
            item.hasReliableGeometry && abs(item.frame.midY - regular.frame.midY) < 8 &&
            sameDisplay(item.frame, regular.frame) {
            guard !item.frame.intersects(always.frame), !item.frame.intersects(regular.frame),
                  !item.frame.intersects(control.frame) else { continue }
            let group: ItemVisibility = item.frame.minX < always.frame.minX ? .alwaysHidden :
                (item.frame.minX < regular.frame.minX ? .collapsible : .visible)
            observed[item.id] = ItemRule(id: item.id, name: item.name,
                                        bundleIdentifier: item.bundleIdentifier, visibility: group)
        }
        return observed
    }

    func leaveArrangementExpanded() {
        if isUIPreview { return }
        guard !preparingToTerminate, !stopping, !isRecoveringPositions, isArranging else { return }
        arrangementSequence += 1
        workTask?.cancel()
        isRefreshing = false
        state.finishArrangement(collapse: false)
        beforeTemporaryRevealCollapsed = false
        temporarilyRevealingAll = true
        managementError = nil
        managementMessage = LocalizedMessage("已退出拖拽并保持全部展开。原生拖动的位置不会撤销，未确认的分类没有写入规则。")
        applyState()
    }

    func screenLayoutDidChange() {
        guard !stopping, !preparingToTerminate else { return }
        cancelPendingNativePresentationRecovery()
        if usesNativeVisibility {
            cancelStartupReadiness()
            screenLayoutGeneration += 1
            lastRecoveryCheck = maintenanceUptime
            cancelPassiveIconCapture()
            if !sessionResumePending && !isResumingPanelRecovery && !isActivatingPanelItem {
                closeIconPanel()
            }
            if usesNativeAssessment || testingEnvironment?.nativeAssessmentAuthoritative == true {
                screenLayoutAssessmentReassertionDue = nil
                screenLayoutAssessmentReassertionAttempt = 0
                if !trayReconnectIDs.isEmpty {
                    trayReconnectGeneration += 1
                    workTask?.cancel()
                    for id in trayReconnectIDs { trayConnectionAttempts.removeValue(forKey: id) }
                    trayPlacementErrors = trayPlacementErrors.filter { !trayReconnectIDs.contains($0.key) }
                    itemApplicationIssues = itemApplicationIssues.filter { !trayReconnectIDs.contains($0.key) }
                    trayReconnectIDs.removeAll()
                    rebuildRows()
                }
                // Startup already owns a full rediscovery. Keep the assertion
                // while the first read or its follow-up uses the new geometry.
                if startupOwnsAssessment && !screenLayoutRecoveryScheduled {
                    if loginDiscoveryDue == nil && !nativeStartupRecoveryAssessmentReleased {
                        refreshNativeAssessmentIfNeeded(force: true)
                    }
                } else if !sessionResumePending && !isResumingPanelRecovery && loginDiscoveryDue == nil {
                    if layoutRecoveryPhase == .preserving { layoutRecoveryPhase = .waiting }
                    deferredLayoutReassertion = false
                    screenLayoutRecoveryScheduled = true
                    screenLayoutRecoveryAttempt = 0
                    screenLayoutRecoveryDue = maintenanceUptime + BackgroundMaintenanceSchedule.interactionInterval
                }
            }
            trayDiscoveryNeeded = true
        } else {
            recoverVisibility()
        }
        requestPassiveCaptureAfterEvent()
    }

    func recoverVisibility() {
        if isUIPreview { return }
        guard ensureDesktopSessionAvailable(), !sessionResumePending else { return }
        if usesNativeVisibility {
            guard !preparingToTerminate, !stopping else { return }
            statusBar?.restoreControlVisibility()
            trayDiscoveryNeeded = true
            return
        }
        if usesPositionHiding {
            needsPositionRevalidation = true
            guard !preparingToTerminate, !stopping, !isRecoveringPositions, !isActivatingPanelItem,
                  !isApplying, !isRefreshing, !isArranging, accessibilityGranted else { return }
            needsPositionRevalidation = false
            closeIconPanel()
            statusBar?.restoreControlVisibility()
            verifiedPositionGroups.removeAll()
            verifiedPositionEvidence.removeAll()
            actualGroups.removeAll()
            rebuildRows()
            temporarilyRevealingAll = false
            beforeTemporaryRevealCollapsed = nil
            state.collapse()
            applyState()
            refreshMenuItems()
            return
        }
        guard !isRecoveringPositions, !isActivatingPanelItem, !isApplying else { return }
        closeIconPanel()
        if isArranging { leaveArrangementExpanded() }
        if !temporarilyRevealingAll { beforeTemporaryRevealCollapsed = state.mode == .collapsed }
        temporarilyRevealingAll = true
        state.expand()
        statusBar?.restoreControlVisibility()
        applyState()
    }
    private func collapseIfSafe() {
        guard !isRecoveringPositions, !isActivatingPanelItem, !isApplying, !isRefreshing, !isArranging, (usesIndependentTray || statusBar?.validateOrder() != false) else { return }
        state.collapse()
        applyState()
    }
    private func applyState() {
        isCollapsed = state.mode == .collapsed
        isArranging = state.mode == .arranging
        statusBar?.apply(collapsed: isCollapsed, arranging: isArranging)
        resetIdleTime()
        scheduleVisibilityDiagnostics()
    }

    private func cancelVisibilityDiagnostics() {
        visibilityDiagnosticSequence += 1
        visibilityDiagnosticTask?.cancel()
        visibilityDiagnosticTask = nil
    }

    private func visibilityDiagnosticIsCurrent(_ sequence: Int) -> Bool {
        testingEnvironment == nil && !Task.isCancelled && !stopping && !visibilityDiagnosticsStopped && accessibilityGranted &&
            !isActivatingPanelItem && !isApplying && !isRefreshing && !isArranging && visibilityDiagnosticSequence == sequence
    }

    private var canCheckHiddenApplications: Bool {
        usesNativeAssessment && isCollapsed && !temporarilyRevealingAll && !isRefreshingNativeIcons &&
            desktopSessionAvailable && !sessionResumePending && !nativeStartupRecoveryScheduled &&
            !screenLayoutRecoveryScheduled && !preparingToTerminate && !isRecoveringPositions
    }

    private func scheduleVisibilityDiagnostics() {
        cancelVisibilityDiagnostics()
        let sequence = visibilityDiagnosticSequence
        guard visibilityDiagnosticIsCurrent(sequence) else { return }
        let stateDescription = "collapsed=\(isCollapsed) arranging=\(isArranging) temporaryReveal=\(temporarilyRevealingAll)"
        // Inspect only accepted rules and our fixed anchors. The anonymous rule
        // ordinal is local to this snapshot; names and identifiers are not logged.
        var targets: [(id: String?, label: String, group: String, snapshotMatches: Int)] = rules.rules.values
            .sorted { $0.id < $1.id }
            .enumerated().map { index, rule in
                (rule.id, "saved-rule-\(index + 1)", rule.visibility.rawValue,
                 snapshots.filter { $0.id == rule.id }.count)
            }
        for identifier in Self.ownAnchorIdentifiers {
            let matches = snapshots.filter { $0.ownIdentifier == identifier }
            targets.append((matches.count == 1 ? matches[0].id : nil, identifier, "anchor", matches.count))
        }
        visibilityDiagnosticTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) }
            catch { return }
            guard let self, self.visibilityDiagnosticIsCurrent(sequence) else { return }
            defer {
                if self.visibilityDiagnosticSequence == sequence { self.visibilityDiagnosticTask = nil }
            }
            var unexpected: ObservedItemGroupHistory.Identity?
            for target in targets {
                guard self.visibilityDiagnosticIsCurrent(sequence) else { return }
                let inspection: MenuBarVisibilityInspection?
                if let id = target.id { inspection = await self.access.inspectVisibility(id: id) }
                else { inspection = nil }
                // An AX read already in flight may finish after a new toggle.
                // Suppress its result rather than attributing it to the new state.
                guard self.visibilityDiagnosticIsCurrent(sequence) else { return }
                let frameDescription = inspection?.frame.map { NSStringFromRect($0) } ?? "unavailable"
                let hasEntry = inspection?.hasEntry ?? false
                let hasFrame = inspection?.hasFrame ?? false
                let centerHit = inspection?.centerHit ?? false
                if centerHit, unexpected == nil, target.snapshotMatches == 1, self.canCheckHiddenApplications,
                   let id = target.id, let snapshot = self.snapshots.first(where: { $0.id == id }),
                   let bundle = snapshot.bundleIdentifier, self.nativeTrayChoices.hiddenBundles.contains(bundle),
                   self.nativeAssessmentStore.canRepairVisibility(bundle: bundle, at: self.maintenanceUptime) {
                    unexpected = self.observedItemIdentity(snapshot)
                }
                Self.diagnosticLogger.notice("visibilityInspection sequence=\(sequence) state=[\(stateDescription, privacy: .public)] target=\(target.label, privacy: .public) group=\(target.group, privacy: .public) snapshotMatches=\(target.snapshotMatches) hasEntry=\(hasEntry) hasFrame=\(hasFrame) frame=\(frameDescription, privacy: .public) centerHit=\(centerHit)")
            }
            // Diagnostics can match a hosted mirror. Require the stricter
            // two-hit check and the same live source before reasserting.
            guard let unexpected, let bundle = unexpected.bundleIdentifier,
                  await self.access.inspectNativeVisibility(id: unexpected.id) == true,
                  self.visibilityDiagnosticIsCurrent(sequence), self.canCheckHiddenApplications,
                  self.ownerIsCurrent(unexpected), self.desiredNativeAssessmentBundles.contains(bundle),
                  let current = self.snapshots.first(where: { $0.id == unexpected.id }),
                  self.observedItemIdentity(current) == unexpected else { return }
            self.nativeAssessmentStore.repairConfirmedVisibility(bundle: bundle, at: self.maintenanceUptime)
        }
    }
    private var maintenanceUptime: TimeInterval {
        testingEnvironment?.uptime ?? ProcessInfo.processInfo.systemUptime
    }

    private func resetIdleTime() { lastInteraction = maintenanceUptime }
    private func checkAutoCollapse() {
        let pointerInMenuBar: Bool
        let buttonDown: Bool
        let pointerInPanel: Bool
        if let testingEnvironment {
            pointerInMenuBar = testingEnvironment.pointerInMenuBar
            buttonDown = testingEnvironment.pressedMouseButtons
            pointerInPanel = isPanelPresented && testingEnvironment.pointerInPanel
        } else {
            let pointer = NSEvent.mouseLocation
            pointerInMenuBar = NSScreen.screens.contains { screen in
                let menuHeight = max(28, screen.safeAreaInsets.top, NSStatusBar.system.thickness)
                return NSRect(x: screen.frame.minX, y: screen.frame.maxY - menuHeight, width: screen.frame.width, height: menuHeight).contains(pointer)
            }
            buttonDown = NSEvent.pressedMouseButtons != 0
            pointerInPanel = isPanelPresented && iconPanelContains(pointer)
        }
        let paused = (settingsVisible && !isPanelPresented) || contextMenuVisible || isApplying || isRefreshing ||
            isActivatingPanelItem ||
            pointerInPanel || temporarilyRevealingAll || !hasCompletedSetup
        if pointerInMenuBar || buttonDown || paused { resetIdleTime() }
        if AutoCollapsePolicy(delay: autoCollapseDelay).shouldCollapse(elapsed: maintenanceUptime - lastInteraction,
            isExpanded: isPanelPresented || !isCollapsed, isArranging: isArranging, isPaused: paused, pointerInMenuBar: pointerInMenuBar,
            mouseButtonDown: buttonDown, enabled: autoCollapseEnabled) {
            if isPanelPresented { closeIconPanel() }
            if !isCollapsed { collapseIfSafe() }
        }
    }
    private func configureShortcut() {
        guard !isUIPreview else { return }
        shortcutIssue = nil
        if shortcutEnabled { shortcutIssue = shortcut.register() } else { shortcut.unregister() }
    }
    private func refreshEnvironment() {
        guard testingEnvironment == nil else { return }
        let managerNames: Set<String> = ["Barbee", "Bartender", "Bartender 7", "Bartender 6", "Ice", "Hidden Bar", "Hidden", "Dozer"]
        let active = Set(NSWorkspace.shared.runningApplications.compactMap(\.localizedName)).intersection(managerNames).sorted()
        let issue: LocalizedMessage? = active.isEmpty ? nil : LocalizedMessage("检测到 \(active.joined(separator: "、")) 正在运行。应用分类前请先退出其他整理器，避免重复控制图标。")
        if issue != environmentIssue { environmentIssue = issue }
    }
    func refreshLoginStatus() {
        guard !isUIPreview else { return }
        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
        if loginIssue == LocalizedMessage("请在系统设置的登录项中允许 Menu Tidy。") { loginIssue = nil }
        if SMAppService.mainApp.status == .requiresApproval { loginIssue = LocalizedMessage("请在系统设置的登录项中允许 Menu Tidy。") }
    }
    func setLaunchAtLogin(_ enabled: Bool) {
        if isUIPreview { launchAtLoginEnabled = enabled; return }
        loginIssue = nil
        if demoMode { loginIssue = LocalizedMessage("演示模式不修改登录项。"); return }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { loginIssue = LocalizedMessage("登录项设置未生效：\(error.localizedMessage)") }
        refreshLoginStatus()
    }
    func showSystemLoginSettings() { if !isUIPreview { SMAppService.openSystemSettingsLoginItems() } }
    var requiresTerminationCleanup: Bool {
        !isUIPreview && (preparingToTerminate || isApplying || isRefreshing || isRecoveringPositions || trayPlacementTask != nil ||
            panelActivationTask != nil || passiveIconCaptureTask != nil ||
            positionLayoutRecoveryNeeded || hasTerminationJournals)
    }

    private var hasTerminationJournals: Bool {
        if let testingEnvironment { return testingEnvironment.hasManagedTargets }
        return !positionStore.managedHiddenEntries.isEmpty || !positionStore.pendingTransactions.isEmpty ||
            !nativeVisibilityStore.managedBundles.isEmpty || !nativeSystemVisibilityStore.managedKeys.isEmpty ||
            nativeRecoveryIssue != nil
    }

    func quit() {
        guard !quitScheduled, !stopping, !preparingToTerminate else { return }
        quitScheduled = true
        Self.scheduleQuitOnRunLoop { [weak self] in
            guard let self else { return }
            defer { self.quitScheduled = false }
            guard !self.stopping, !self.preparingToTerminate else { return }
            NSApp.terminate(nil)
        }
    }

    // terminate runs a nested event loop for .terminateLater. Dispatching
    // back onto the main queue (including a MainActor Task) can starve the
    // cleanup task that must reply. Enter AppKit from its own run loop.
    private static func scheduleQuitOnRunLoop(_ action: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { action() }
        }
    }

    var canAutomaticallyInstallUpdate: Bool {
        // workTask may retain a completed task; its operation flags, rather
        // than the stored reference, determine whether work is still running.
        !isUIPreview && !stopping && !quitScheduled && !preparingToTerminate && desktopSessionAvailable &&
            !sessionResumePending && !nativeStartupRecoveryScheduled && !isPanelPresented &&
            !contextMenuVisible && !temporarilyRevealingAll &&
            !isReconnectingMenuBarClient && !isApplying && !isRefreshing &&
            !isRecoveringPositions && !isArranging && !isActivatingPanelItem &&
            trayPlacementTask == nil && panelActivationTask == nil &&
            passiveIconCaptureTask == nil && nativeRecoveryIssue == nil &&
            positionRecoveryMessage == nil && !nativeAssessmentActivationPending &&
            interruptedNativePanelRecoveries.isEmpty &&
            !positionLayoutRecoveryNeeded
    }

    func prepareForTermination(commitRelaunch: (() -> Bool)? = nil) async -> Bool {
        if isUIPreview { return true }
        cancelPendingNativePresentationRecovery()
        cancelStartupReadiness()
        preparingToTerminate = true
        // Hold the shared operation gate across every suspension in cleanup.
        // An older task's defer may clear its own busy flag, but its recovery
        // generation cannot unlock this newer one and admit another mutation.
        let recoveryGeneration = beginPositionRecovery()
        let previousWork = workTask
        let previousActivation = panelActivationTask
        let previousCapture = passiveIconCaptureTask
        let previousPlacement = trayPlacementTask
        visibilityDiagnosticsStopped = true
        cancelPassiveIconCapture()
        cancelVisibilityDiagnostics()
        closeIconPanel()
        previousWork?.cancel()
        previousActivation?.cancel()
        previousPlacement?.cancel()
        trayPlacementQueue.cancelAllPending()
        if testingEnvironment == nil { await access.cancel() }
        await previousWork?.value
        await previousActivation?.value
        await previousCapture?.value
        await previousPlacement?.value
        // Native recovery is independent of the legacy position journal too.
        // Always try both native owners before any earlier recovery can throw.
        let nativeRestored = restoreAllNativeTargets()
        do {
            if testingEnvironment == nil {
                for transaction in positionStore.pendingTransactions {
                    let rollback = try positionStore.rollback(transaction)
                    try await statusBar?.refreshPreferredPositions()
                    guard rollback.isComplete else { throw MenuBarAccessError.rejected }
                }
                let result = try positionStore.restoreAllHidden()
                try await completeHiddenLayoutRefresh(result.requiresLayoutRefresh)
                guard result.isComplete else { throw MenuBarAccessError.rejected }
            }
            guard nativeRestored, nativeRecoveryIssue == nil else {
                throw MenuTidyManagementError.positionApplication(LocalizedMessage("原生显示设置尚未恢复，请保留应用并重试恢复。"))
            }
            // Permission can change while awaiting cleanup. Refresh the cached
            // grant before either handing off or reapplying the saved choices.
            if commitRelaunch != nil { refreshPermissions() }
            if let commitRelaunch, !commitRelaunch() {
                // Nothing owns the restored targets now. Retire successful
                // connections only, so failed choices still need an explicit retry.
                retireRestoredConnectionAttempts()
                nativeVisibilityEvidence = nativeVisibilityEvidence.filter { $0.value.target == nil }
                actualGroups.removeAll()
                rebuildRows()
                cancelTerminationCleanup(recoveryGeneration)
                if accessibilityGranted, desktopSessionAvailable, !sessionResumePending {
                    refreshNativeAssessmentIfNeeded(force: true)
                    refreshMenuItems()
                }
                return false
            }
            nativeVisibilityEvidence.removeAll()
            verifiedPositionGroups.removeAll()
            positionLayoutRecoveryNeeded = false
        } catch {
            await refreshAfterHiddenFailure(error)
            cancelTerminationCleanup(recoveryGeneration)
            positionRecoveryMessage = LocalizedMessage("退出前恢复图标未完成：\(error.localizedMessage)")
            onShowSettings?()
            return false
        }
        // Keep the gate held until applicationWillTerminate. Repeated quit
        // requests must continue through AppDelegate's existing terminationTask.
        return true
    }

    private func cancelTerminationCleanup(_ generation: Int) {
        preparingToTerminate = false
        visibilityDiagnosticsStopped = false
        finishPositionRecovery(generation)
        desktopSessionAvailabilityChanged(testingEnvironment?.desktopSessionAvailable ?? desktopSessionMonitor.currentAvailability())
    }

    func stop() {
        guard !isUIPreview else { return }
        cancelPendingNativePresentationRecovery()
        cancelStartupReadiness()
        closeIconPanel()
        controlRouter.stop()
        stopping = true
        started = false
        desktopSessionMonitor.stop()
        desktopSessionGeneration += 1
        sessionResumeDue = nil
        sessionResumePending = false
        startupPendingApplicationDue = nil
        periodicPendingApplicationDue = nil
        periodicPendingApplicationGeneration += 1
        startupPendingApplicationFinished = true
        loginDiscoveryDue = nil
        nativeStartupRecoveryDue = nil
        nativeStartupRecoveryAttempt = 0
        nativeStartupRecoveryScheduled = false
        completedStartupInventory = false
        nativeStartupRecoveryScanPending = false
        nativeStartupRecoveryRebindSucceeded = true
        nativeStartupRecoveryAssessmentReleased = false
        nativeDiscoveryRevealBundles.removeAll()
        missingHiddenIconOwners.removeAll()
        suspendedStartupRows.removeAll()
        deniedStartupOwners.removeAll()
        deferredLayoutReassertion = false
        screenLayoutRecoveryDue = nil
        screenLayoutRecoveryScheduled = false
        layoutRecoveryPhase = .waiting
        screenLayoutRecoveryAttempt = 0
        screenLayoutAssessmentReassertionDue = nil
        screenLayoutAssessmentReassertionAttempt = 0
        clientRecoveryTask?.cancel()
        clientRecoveryTask = nil
        reconnectingOwner = nil
        cancelPassiveIconCapture()
        arrangementSequence += 1
        visibilityDiagnosticsStopped = true
        cancelVisibilityDiagnostics()
        workTask?.cancel()
        trayPlacementTask?.cancel()
        panelActivationTask?.cancel()
        trayPlacementQueue.cancelAllPending()
        timer?.invalidate()
        timer = nil
        testingEnvironment?.maintenanceTimer = nil
        maintenanceFireAt = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        runningApplicationsObservation?.invalidate()
        runningApplicationsObservation = nil
        runningApplicationKeys = nil
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        shortcut.unregister()
        statusBar?.stop()
        statusBar = nil
    }
}

@MainActor
private extension MenuTidyModel {
    private static let nativeStartupEnvironmentKey = "nativeStartupEnvironment.v1"
    private static let nativeStartupRecoveryReleaseKey = "nativeStartupRecoveryRelease.v1"
    private static let nativeStartupInitialDelay: TimeInterval = 10
    private static let nativeStartupRetryDelays: [TimeInterval] = [2, 5, 12]
    private static let nativeStartupReleaseSettleDelay: TimeInterval = 1.25

    private var nativeStartupEnvironmentSignature: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    private var nativeStartupRecoveryReleaseSignature: String? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty else { return nil }
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }

    private var nativeStartupRecoveryEnvironmentChanged: Bool {
        defaults.string(forKey: Self.nativeStartupEnvironmentKey) != nativeStartupEnvironmentSignature
    }

    private var nativeStartupRecoveryReleaseChanged: Bool {
        guard let release = nativeStartupRecoveryReleaseSignature else { return false }
        return defaults.string(forKey: Self.nativeStartupRecoveryReleaseKey) != release
    }

    private var nativeStartupRecoveryIsEnabled: Bool {
        testingEnvironment?.nativeStartupRecoveryEnabled ?? true
    }

    // A previous process can leave a receipt when it exits abnormally.
    // Restoring our own write must not wait for a new Accessibility grant.
    private var needsLaunchRestoreWithoutAccessibility: Bool {
        usesNativeVisibility && !accessibilityGranted && hasManagedNativeTargets
    }

    private var startupOwnsAssessment: Bool {
        nativeStartupRecoveryScheduled && (usesNativeAssessment || testingEnvironment?.nativeAssessmentAuthoritative == true)
    }

    private func scheduleNativeStartupRecoveryIfNeeded() {
        guard nativeStartupRecoveryIsEnabled, usesNativeVisibility, started,
              !stopping, !preparingToTerminate, desktopSessionAvailable,
              !sessionResumePending, hasCompletedSetup, !nativeTrayChoices.choices.isEmpty else {
            nativeStartupRecoveryDue = nil
            nativeStartupRecoveryScanPending = false
            nativeStartupRecoveryRebindSucceeded = true
            nativeStartupRecoveryAssessmentReleased = false
            return
        }
        let environmentChanged = nativeStartupRecoveryEnvironmentChanged
        let releaseChanged = nativeStartupRecoveryReleaseChanged
        guard !nativeStartupRecoveryScheduled else { return }
        nativeStartupRecoveryScheduled = true
        nativeStartupRecoveryAttempt = 0
        nativeStartupRecoveryAssessmentReleased = false
        nativeStartupRecoveryDue = maintenanceUptime + Self.nativeStartupInitialDelay
        let reason = environmentChanged && releaseChanged
            ? "process-start-environment-and-release-changed"
            : (environmentChanged
                ? "process-start-environment-changed"
                : (releaseChanged ? "process-start-release-changed" : "process-start"))
        Self.diagnosticLogger.notice("nativeStartupRebind scheduled=true reason=\(reason, privacy: .public) due=\(self.nativeStartupRecoveryDue ?? 0)")
        reassertPersistedNativeAssessmentForStartup()
    }

    private func reassertPersistedNativeAssessmentForStartup() {
        guard mayApplyNativeAssessment, usesNativeAssessment, nativeStartupRecoveryScheduled,
              !nativeStartupRecoveryAssessmentReleased else { return }
        nativeAssessmentStore.syncDesiredHiddenBundles(desiredNativeAssessmentBundles)
        nativeAssessmentStore.refresh(observedBundles: Set(currentRunningApplicationOwners().compactMap(\.bundleIdentifier)))
    }

    // The input menu belongs to its own system host. It does not need a
    // third-party assessment release. Only reconnect a confirmed saved rule,
    // never a draft, inherited journal, stale snapshot or unrelated module.
    private var savedStartupInputRule: ItemRule? {
        let id = MenuItemIdentity.systemInputMenuID
        guard let rule = rules.rule(for: id), rule.visibility != .visible,
              rule.bundleIdentifier == "com.apple.TextInputMenuAgent",
              draftPersistenceIssue == nil, !pendingDrafts.records.contains(where: { $0.rule.id == id }),
              trayPlacementQueue.desiredGroup(id: id) == nil, trayPlacementFailure(id: id) == nil,
              !trayPlacementNeedsOwnershipRepair(id: id), itemsByID[id]?.group == rule.visibility else { return nil }
        return rule
    }

    private func reconnectStartupInputMenuIfNeeded() async {
        let id = MenuItemIdentity.systemInputMenuID
        let target = NativeVisibilityTarget.system(key: "TextInputMenu")
        guard nativeStartupRecoveryScheduled, nativeStartupRecoveryAttempt == 0, !startupInputMenuAttempted,
              !screenLayoutRecoveryScheduled, !sessionResumePending, !isPanelPresented, !contextMenuVisible,
              !temporarilyRevealingAll, !settingsVisible, !quitScheduled, trayPlacementSelectionAllowed,
              trayPlacementTask == nil, accessibilityGranted, nativeRecoveryIssue == nil,
              let rule = savedStartupInputRule, !nativeTargetIsManaged(target),
              testingEnvironment != nil || (nativeSystemVisibilityStore.managedKeys.isEmpty &&
                  nativeVisibilityStore.managedBundles.isEmpty && nativeSystemVisibilityStore.accessAvailable(key: "TextInputMenu")),
              let source = snapshots.first(where: { $0.id == id }), source.persistentIdentity,
              source.canMove, source.ownIdentifier == nil, source.bundleIdentifier == rule.bundleIdentifier,
              let identity = observedItemIdentity(source), snapshotOwnerKeys[source.processIdentifier] == ScanOwnerKey(identity),
              ownerIsCurrent(identity), (try? nativeAllowed(target)) == true else { return }
        startupInputMenuAttempted = true
        let layout = screenLayoutGeneration
        let session = desktopSessionGeneration
        var attemptedWrite = false
        do {
            guard await nativeTarget(for: source) == target else { return }
            if testingEnvironment == nil { try await access.validateItemActionSupport(id: id) }
            try checkOperationDeadline()
            guard session == desktopSessionGeneration, layout == screenLayoutGeneration, !quitScheduled,
                  trayPlacementSelectionAllowed, !isPanelPresented, !settingsVisible, !contextMenuVisible,
                  savedStartupInputRule == rule, ownerIsCurrent(identity), !nativeTargetIsManaged(target),
                  accessibilityGranted, testingEnvironment != nil || AXIsProcessTrusted() else { return }
            attemptedWrite = true
            guard try hideNativeTarget(target) else { return }
            try await waitForNativeVisibility(id: id, target: target, identity: identity, visible: false)
            try checkOperationDeadline()
            guard session == desktopSessionGeneration,
                  savedStartupInputRule == rule, ownerIsCurrent(identity), !stopping, !preparingToTerminate else {
                throw MenuBarAccessError.cancelled
            }
            nativeVisibilityEvidence[id] = NativeVisibilityEvidence(identity: identity, target: target, group: rule.visibility)
            actualGroups[id] = rule.visibility
            rebuildRows()
            Self.diagnosticLogger.notice("nativeStartupInput confirmed=true")
        } catch {
            if attemptedWrite { await recoverUnconfirmedNativeTarget(target) }
            Self.diagnosticLogger.notice("nativeStartupInput confirmed=false attemptedWrite=\(attemptedWrite)")
        }
    }

    private func canPreserveStartupInputMenu() -> Bool {
        let id = MenuItemIdentity.systemInputMenuID
        let target = NativeVisibilityTarget.system(key: "TextInputMenu")
        guard let evidence = nativeVisibilityEvidence[id], evidence.target == target,
              evidence.group == savedStartupInputRule?.visibility,
              ownerIsCurrent(evidence.identity), nativeTargetIsManaged(target),
              !nativeOwnerRecoveries.pendingTargets.contains(target),
              interruptedNativePanelRecoveries[target] == nil else { return false }
        if let testingEnvironment {
            guard let input = testingEnvironment.inputMenu else { return false }
            return input.receiptMatches && input.sourceVerified && !input.allowed
        }
        return nativeSystemVisibilityStore.canPreserveHiddenInputMenu()
    }

    private func clearRestoredStartupEvidence(preservingInput: Bool) {
        let id = MenuItemIdentity.systemInputMenuID
        nativeVisibilityEvidence = nativeVisibilityEvidence.filter { preservingInput && $0.key == id }
        actualGroups = nativeVisibilityEvidence.mapValues(\.group)
    }

    // An application-wide assessment can hide its own AX sources. Releasing
    // a healthy assertion just to rediscover the same live owners flashes all
    // their icons. Preserve only inventory actually published by this process.
    // Returning nil keeps the conservative journal/assessment recovery path.
    private func startupDiscoveryGaps(preservingInput: Bool) -> Set<String>? {
        guard mayApplyNativeAssessment, nativeChoicesLoadIssue == nil,
              !nativeAssessmentActivationPending, nativeRecoveryIssue == nil,
              nativeOwnerRecoveries.pendingTargets.isEmpty, interruptedNativePanelRecoveries.isEmpty,
              !nativeStartupRecoveryAssessmentReleased, !snapshotOwnerKeys.isEmpty else { return nil }
        guard testingEnvironment != nil || completedStartupInventory else { return [] }
        if let testingEnvironment {
            guard testingEnvironment.nativeAssessmentAuthoritative, testingEnvironment.revealedBundles.isEmpty,
                  preservingInput || testingEnvironment.inputMenu?.managed != true else { return nil }
        } else {
            guard usesNativeAssessment, nativeAssessmentStore.isActive, !nativeAssessmentStore.needsRecovery,
                  nativeAssessmentStore.revealedBundles.isEmpty, nativeVisibilityStore.managedBundles.isEmpty,
                  preservingInput || nativeSystemVisibilityStore.managedKeys.isEmpty else { return nil }
        }
        let running = testingEnvironment?.runningBundles ??
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let expected = nativeTrayChoices.hiddenBundles.intersection(running)
        var kept = Set<String>()
        for source in snapshots where source.canMove && source.ownIdentifier == nil {
            guard let bundle = source.bundleIdentifier, expected.contains(bundle), !kept.contains(bundle),
                  let key = snapshotOwnerKeys[source.processIdentifier], key.bundleIdentifier == bundle,
                  let current = observedItemIdentity(source), ScanOwnerKey(current) == key,
                  ownerIsCurrent(current), !nativeDiscoveryRevealBundles.contains(bundle),
                  nativeTargetIsManaged(.application(bundle: bundle)),
                  (try? nativeAllowed(.application(bundle: bundle))) == false else { continue }
            kept.insert(bundle)
        }
        guard !kept.isEmpty else { return nil }
        return expected.subtracting(kept)
    }

    // A resume or display notification after a completed launch is not a
    // second cold start. Require a live, unambiguous owner and the current
    // process's confirmed native state for every running hidden choice.
    private func canContinueNativeInventory() -> Bool {
        guard completedStartupInventory, !nativeStartupRecoveryScheduled,
              !sessionResumePending, !temporarilyRevealingAll, disabledDiscoveryOwners.isEmpty,
              nativeDiscoveryRevealBundles.isEmpty, let runningApplicationKeys,
              startupDiscoveryGaps(preservingInput: canPreserveStartupInputMenu())?.isEmpty == true else { return false }
        let owners = testingEnvironment == nil ? currentRunningApplicationOwners(includeUnresolved: true) : menuBarScanInputs().owners
        let hidden = nativeTrayChoices.hiddenBundles
        let expected = hidden.intersection(owners.compactMap(\.bundleIdentifier))
        let live = MenuBarStartupSources.targets(owners: owners, hiddenBundles: expected)
        guard !expected.isEmpty, live.count == expected.count,
              !pendingDrafts.records.contains(where: { expected.contains($0.rule.bundleIdentifier ?? "") }) else { return false }
        let confirmed = Set(nativeVisibilityEvidence.values.compactMap { evidence -> ScanOwnerKey? in
            guard case .application(let bundle) = evidence.target, expected.contains(bundle),
                  evidence.group == nativeTrayChoices.group(bundle: bundle),
                  evidence.identity.bundleIdentifier == bundle else { return nil }
            return ScanOwnerKey(evidence.identity)
        })
        return live.allSatisfy { owner in
            let key = ScanOwnerKey(owner)
            return runningApplicationKeys.contains(key) && confirmed.contains(key) && snapshotOwnerKeys[owner.pid] == key
        }
    }

    private func runNativeStartupRecovery(at now: TimeInterval) {
        guard let due = nativeStartupRecoveryDue, now >= due else { return }
        guard nativeStartupRecoveryIsEnabled, usesNativeVisibility, hasCompletedSetup,
              !stopping, !preparingToTerminate, desktopSessionAvailable, !sessionResumePending else {
            return
        }
        if let retry = nativeRecoveryRetryDue(at: now, forStartup: true) {
            nativeStartupRecoveryDue = retry
            return
        }
        if Self.nativeStartupRecoveryShouldScan(
            attempt: nativeStartupRecoveryAttempt,
            scanPending: nativeStartupRecoveryScanPending,
            retryCount: Self.nativeStartupRetryDelays.count) {
            requestStartupRecoveryScan(at: now)
            return
        }

        guard nativeStartupRecoveryAttempt < Self.nativeStartupRetryDelays.count else {
            nativeStartupRecoveryDue = nil
            Self.diagnosticLogger.notice("nativeStartupRebind exhausted=true")
            return
        }

        nativeStartupRecoveryDue = nil
        nativeStartupRecoveryAttempt += 1
        let attempt = nativeStartupRecoveryAttempt
        Self.diagnosticLogger.notice("nativeStartupRebind started=true attempt=\(attempt)")
        let preserveInput = canPreserveStartupInputMenu()
        let needsSettle: Bool
        var partialRelease = Set<String>()
        if let missing = startupDiscoveryGaps(preservingInput: preserveInput) {
            let newlyReleased = missing.subtracting(nativeDiscoveryRevealBundles)
            if !newlyReleased.isEmpty { revealForStartupDiscovery(newlyReleased) }
            partialRelease = newlyReleased
            nativeStartupRecoveryRebindSucceeded = true
            needsSettle = !newlyReleased.isEmpty
            Self.diagnosticLogger.notice("nativeStartupRebind preservedAssessment=true missing=\(missing.count) releasedCount=\(newlyReleased.count) preservedInput=\(preserveInput)")
        } else {
            let releaseAssessment = usesNativeAssessment
            nativeStartupRecoveryRebindSucceeded = restoreAllNativeTargets(
                releaseAssessment: releaseAssessment, preserveStartupInput: preserveInput)
            // An incomplete journal recovery must still leave the assertion
            // released while MenuBarAgent rebuilds its AX tree.
            if releaseAssessment { nativeStartupRecoveryAssessmentReleased = true }
            if !nativeStartupRecoveryRebindSucceeded {
                Self.diagnosticLogger.notice("nativeStartupRebind rebindSucceeded=false scanAfterFailure=true")
            } else {
                retireRestoredConnectionAttempts()
            }
            clearRestoredStartupEvidence(preservingInput: preserveInput)
            rebuildRows()
            needsSettle = true
        }
        if testingEnvironment != nil || !needsSettle {
            requestStartupRecoveryScan(at: now)
            return
        }
        // MenuBarAgent updates its AX tree asynchronously after the native
        // assessment assertion is released. Scanning in the same run loop
        // still sees the old hidden inventory and makes a successful rebind
        // look incomplete. Keep the assertion released and let the next
        // maintenance tick start the scan after the tree has settled.
        nativeStartupRecoveryScanPending = true
        nativeStartupRecoveryDue = maintenanceUptime + Self.nativeStartupReleaseSettleDelay
        checkPartialReleaseWhenReady(partialRelease)
        Self.diagnosticLogger.notice("nativeStartupRebind released=true scanDue=\(self.nativeStartupRecoveryDue ?? 0)")
    }

    private func requestStartupRecoveryScan(at now: TimeInterval) {
        // refreshMenuItems checks the live session again. If it refuses the
        // handoff (e.g. the lock notification is still in flight), no finish
        // callback will run. Preserve this attempt for the next eligible tick.
        let attempt = nativeStartupRecoveryAttempt
        nativeStartupRecoveryScanPending = true
        nativeStartupRecoveryDue = now + BackgroundMaintenanceSchedule.interactionInterval
        guard !panelInteractionBusy else { return }
        refreshMenuItems(nativeStartupRecoveryAttempt: attempt,
            nativeStartupRecoveryRebindSucceeded: nativeStartupRecoveryRebindSucceeded)
        guard isRefreshing else { return }
        nativeStartupRecoveryScanPending = false
        nativeStartupRecoveryDue = nil
        trayDiscoveryNeeded = false
        Self.diagnosticLogger.notice("nativeStartupRebind scan=true attempt=\(attempt)")
    }

    private func cancelStartupReadiness() {
        startupReadinessTask?.cancel()
        startupReadinessTask = nil
        startupReadiness = nil
    }

    private func checkPartialReleaseWhenReady(_ released: Set<String>) {
        cancelStartupReadiness()
        guard usesNativeAssessment, nativeStartupRecoveryAttempt == 1, !released.isEmpty,
              released == nativeDiscoveryRevealBundles, disabledDiscoveryOwners.isEmpty else { return }
        let layout = screenLayoutGeneration
        let session = desktopSessionGeneration
        let requestedAt = maintenanceUptime
        // Keep the original timer armed. A slow host, changed intent, failed
        // read or any interaction leaves normal recovery untouched.
        startupReadinessTask = Task { [weak self] in
            guard let self else { return }
            @MainActor func eligible() -> Bool {
                !Task.isCancelled && self.nativeStartupRecoveryScanPending && self.nativeStartupRecoveryAttempt == 1 &&
                    self.mayApplyNativeAssessment && self.desktopSessionGeneration == session &&
                    self.screenLayoutGeneration == layout && self.desktopSessionAvailable && !self.sessionResumePending &&
                    !self.screenLayoutRecoveryScheduled && !self.panelInteractionBusy && !self.isPanelPresented &&
                    !self.contextMenuVisible && !self.temporarilyRevealingAll && self.trayPlacementTask == nil &&
                    self.disabledDiscoveryOwners.isEmpty && self.nativeDiscoveryRevealBundles == released &&
                    !self.nativeAssessmentStore.needsRecovery &&
                    released.allSatisfy { self.nativeAssessmentStore.isAllowed(bundle: $0) }
            }
            do {
                try await self.nativeAssessmentStore.waitForPendingActivation()
                try await Task.sleep(for: .milliseconds(80))
            } catch { return }
            guard eligible(), self.desktopSessionMonitor.currentAvailability(),
                  let committed = self.nativeAssessmentStore.lastPartialReleaseUptime, committed >= requestedAt,
                  self.maintenanceUptime < (self.nativeStartupRecoveryDue ?? 0),
                  let result = await self.access.startupReleaseReadiness(
                    owners: self.currentRunningApplicationOwners(includeUnresolved: true), released: released,
                    committedAt: committed), eligible(), self.ensureDesktopSessionAvailable(),
                  self.nativeAssessmentStore.lastPartialReleaseUptime == committed else { return }
            let now = self.maintenanceUptime
            guard result.matches(committed: committed, now: now, released: released,
                owners: self.currentRunningApplicationOwners(includeUnresolved: true)) else { return }
            self.startupReadiness = result
            self.nativeStartupRecoveryDue = now
            self.runNativeStartupRecovery(at: now)
            self.rescheduleMaintenanceTimer()
        }
    }

    private func revealForStartupDiscovery(_ missing: Set<String>) {
        nativeDiscoveryRevealBundles.formUnion(missing)
        if let testingEnvironment {
            for bundle in testingEnvironment.managedBundles.intersection(missing) {
                testingEnvironment.managedBundles.remove(bundle)
                testingEnvironment.allowed[bundle] = true
                testingEnvironment.restoredBundles.append(bundle)
            }
        } else {
            refreshNativeAssessmentIfNeeded()
        }
    }

    private func retireRestoredConnectionAttempts() {
        // The owner and AX ID may be unchanged after releasing our assertion.
        // A later edit may have failed before its scan replaced the old
        // evidence. Only a confirmation of the latest choice can be retired.
        for (id, evidence) in nativeVisibilityEvidence {
            guard let target = evidence.target, trayPlacementFailure(id: id) == nil,
                  latestNativeGroup(id: id, target: target) == evidence.group,
                  trayConnectionAttempts[id] == evidence.identity,
                  ownerIsCurrent(evidence.identity) else { continue }
            trayConnectionAttempts.removeValue(forKey: id)
        }
    }

    private func finishNativeStartupRecovery(attempt: Int, succeeded: Bool) {
        guard nativeStartupRecoveryScheduled, attempt == nativeStartupRecoveryAttempt else { return }
        let earlyCommit = startupReadiness?.committedAt
        cancelStartupReadiness()
        defer {
            if !nativeStartupRecoveryScheduled, deferredLayoutReassertion {
                deferredLayoutReassertion = false
                if !screenLayoutRecoveryScheduled, accessibilityGranted, !stopping, !preparingToTerminate {
                    scheduleScreenLayoutAssessmentReassertion()
                }
            }
            rescheduleMaintenanceTimer()
        }
        nativeStartupRecoveryScanPending = false
        let runningBundles = testingEnvironment?.runningBundles ??
            Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let expectedRunning = nativeTrayChoices.hiddenBundles.intersection(runningBundles)
        let observedBundles = Set(snapshots.compactMap(\.bundleIdentifier))
        let inventoryComplete = expectedRunning.isSubset(of: observedBundles)
        guard succeeded else {
            let failure = "scan-failed"
            nativeStartupRecoveryAssessmentReleased = false
            if attempt < Self.nativeStartupRetryDelays.count {
                if earlyCommit != nil {
                    nativeStartupRecoveryAttempt = attempt + 1
                    nativeStartupRecoveryScanPending = true
                }
                nativeStartupRecoveryDue = Self.startupRetryDue(now: maintenanceUptime,
                    delay: Self.nativeStartupRetryDelays[attempt - 1], earlyCommit: earlyCommit)
                Self.diagnosticLogger.notice("nativeStartupRebind finished=false reason=\(failure, privacy: .public) retry=\(attempt)")
            } else {
                nativeStartupRecoveryDue = nil
                nativeStartupRecoveryScheduled = false
                nativeStartupRecoveryAttempt = 0
                nativeStartupRecoveryAssessmentReleased = false
                nativeStartupRecoveryRebindSucceeded = true
                Self.diagnosticLogger.notice("nativeStartupRebind exhausted=true reason=\(failure, privacy: .public)")
            }
            if desktopSessionAvailable, accessibilityGranted, !stopping, !preparingToTerminate {
                refreshNativeAssessmentIfNeeded()
            }
            return
        }

        if !inventoryComplete {
            let missingRunningBundles = expectedRunning.subtracting(observedBundles)
            Self.diagnosticLogger.notice("nativeStartupRebind inventoryIncomplete=true observedBundles=\(observedBundles.count) expectedRunning=\(expectedRunning.count) missing=\(missingRunningBundles.count) missingBundles=\(missingRunningBundles.sorted().joined(separator: ","), privacy: .public)")
            if attempt < Self.nativeStartupRetryDelays.count {
                // The first successful inventory is enough to re-hide its
                // confirmed owners. Subsequent attempts only need to scan the
                // missing applications, without another global release.
                if usesNativeAssessment || testingEnvironment?.nativeAssessmentAuthoritative == true {
                    nativeStartupRecoveryAssessmentReleased = false
                    nativeStartupRecoveryAttempt = attempt + 1
                    nativeStartupRecoveryScanPending = true
                    revealForStartupDiscovery(missingRunningBundles)
                }
                nativeStartupRecoveryDue = Self.startupRetryDue(now: maintenanceUptime,
                    delay: Self.nativeStartupRetryDelays[attempt - 1], earlyCommit: earlyCommit)
                Self.diagnosticLogger.notice("nativeStartupRebind retry=true reason=inventory-incomplete attempt=\(attempt) nextDue=\(self.nativeStartupRecoveryDue ?? 0)")
                return
            }
            // A running application can still be absent from AX after the
            // bounded startup retry window. Keep it visible until its status
            // item is observed or its process exits; reapplying its saved
            // hidden choice here would make the icon disappear entirely.
            retainUnobservedRunningNativeBundles(missingRunningBundles)
            Self.diagnosticLogger.notice("nativeStartupRebind holdVisible=true missingBundles=\(missingRunningBundles.sorted().joined(separator: ","), privacy: .public)")
        }
        defaults.set(nativeStartupEnvironmentSignature, forKey: Self.nativeStartupEnvironmentKey)
        completedStartupInventory = inventoryComplete
        if let release = nativeStartupRecoveryReleaseSignature {
            defaults.set(release, forKey: Self.nativeStartupRecoveryReleaseKey)
        }
        nativeStartupRecoveryDue = nil
        nativeStartupRecoveryScheduled = false
        nativeStartupRecoveryAttempt = 0
        nativeStartupRecoveryAssessmentReleased = false
        nativeStartupRecoveryRebindSucceeded = true
        Self.diagnosticLogger.notice("nativeStartupRebind finished=true observedBundles=\(observedBundles.count) expectedRunning=\(expectedRunning.count)")
        refreshNativeAssessmentIfNeeded()
        if startupApplyPendingEnabled {
            startupPendingApplicationNeedsRefresh = false
            finishStartupPendingApplication()
            applyAutomaticPendingTrayPlacements()
        } else {
            reconnectDiscoveredTrayItems()
        }
    }

    private func retainUnobservedRunningNativeBundles(_ bundles: Set<String>) {
        guard !bundles.isEmpty else { return }
        nativeDiscoveryRevealBundles.formUnion(bundles)
        let owners: [MenuBarOwner]
        if let testingEnvironment {
            owners = testingEnvironment.identities.values.map {
                MenuBarOwner(pid: $0.pid, bundleIdentifier: $0.bundleIdentifier,
                    name: "Fixture", launchTime: $0.launchTime)
            }.filter { bundles.contains($0.bundleIdentifier ?? "") }
        } else {
            owners = currentRunningApplicationOwners().filter {
                bundles.contains($0.bundleIdentifier ?? "")
            }
        }
        for owner in owners {
            let key = ScanOwnerKey(owner)
            launchDiscovery.register(key, at: maintenanceUptime)
            launchDiscovery.registerPersistent(key, at: maintenanceUptime)
        }
        trayDiscoveryNeeded = true
    }

    var usesNativeAssessment: Bool {
        testingEnvironment == nil && nativeAssessmentStore.isAvailable
    }

    // Wake, display and process notifications can arrive after permission
    // loss or during quit. Restoration must remain possible in both states.
    private var mayApplyNativeAssessment: Bool {
        accessibilityGranted && !preparingToTerminate && !stopping
    }

    /// Only a failed process-owned re-hide is retryable here. A preference
    /// conflict or an unconfirmed open menu still requires explicit recovery.
    private func deferPendingAssessmentHide(_ target: NativeVisibilityTarget) -> Bool {
        guard case .application(let bundle) = target, desiredNativeAssessmentBundles.contains(bundle),
              !nativeTargetIsRevealed(target), nativeTargetIsManaged(target) else { return false }
        if let testingEnvironment {
            guard testingEnvironment.nativeAssessmentAuthoritative,
                  testingEnvironment.allowed[bundle] == true else { return false }
        } else {
            guard usesNativeAssessment, nativeAssessmentStore.hasPendingHide(bundle: bundle) else { return false }
        }
        nativeAssessmentActivationPending = true
        removeNativeEvidence(target: target)
        rebuildRows()
        Self.diagnosticLogger.notice("nativeOwnerRecovery retryPending=true reason=assessment-rehide")
        return true
    }

    func syncNativeAssessmentIntent() {
        guard mayApplyNativeAssessment, usesNativeAssessment else { return }
        if screenLayoutRecoveryScheduled && layoutRecoveryPhase == .released && screenLayoutRecoveryAttempt == 0 {
            if !nativeStartupRecoveryScheduled { nativeAssessmentStore.syncDesiredHiddenBundles([]) }
            return
        }
        nativeAssessmentStore.syncDesiredHiddenBundles(desiredNativeAssessmentBundles)
    }

    func refreshNativeAssessmentIfNeeded(force: Bool = false) {
        guard mayApplyNativeAssessment, usesNativeAssessment else { return }
        syncNativeAssessmentIntent()
        guard !nativeAssessmentStore.hiddenBundles.isEmpty else { return }
        nativeAssessmentStore.refresh(observedBundles: Set(snapshots.compactMap(\.bundleIdentifier)), force: force)
    }

    private func reassertNativeAssessmentIfNeeded() {
        if testingEnvironment?.nativeAssessmentAuthoritative == true {
            testingEnvironment?.refreshDisplayAssessment()
            return
        }
        guard usesNativeAssessment, !nativeAssessmentStore.hiddenBundles.isEmpty else { return }
        nativeAssessmentStore.refresh(observedBundles: Set(snapshots.compactMap(\.bundleIdentifier)), force: true)
    }

    var nativeRecoveryIssue: LocalizedMessage? {
        if testingEnvironment != nil { return nil }
        return nativeVisibilityStore.pendingRecoveryIssue ?? nativeSystemVisibilityStore.pendingRecoveryIssue
    }
    var hasManagedNativeTargets: Bool {
        if let testingEnvironment { return testingEnvironment.hasManagedTargets }
        return !nativeAssessmentStore.managedBundles.isEmpty || !nativeVisibilityStore.managedBundles.isEmpty ||
            !nativeSystemVisibilityStore.managedKeys.isEmpty
    }

    var managedNativeTargets: Set<NativeVisibilityTarget> {
        if let testingEnvironment {
            var targets = Set(testingEnvironment.managedBundles.map { NativeVisibilityTarget.application(bundle: $0) })
            if testingEnvironment.inputMenu?.managed == true { targets.insert(.system(key: "TextInputMenu")) }
            return targets
        }
        return Set(nativeAssessmentStore.managedBundles.map { .application(bundle: $0) })
            .union(nativeVisibilityStore.managedBundles.map { .application(bundle: $0) })
            .union(nativeSystemVisibilityStore.managedKeys.map { .system(key: $0) })
    }

    func registerDepartedNativeOwners() {
        guard usesNativeVisibility else { return }
        let managed = managedNativeTargets
        nativeOwnerRecoveries.retainManagedTargets(managed)
        for evidence in nativeVisibilityEvidence.values {
            guard let target = evidence.target, managed.contains(target),
                  !self.ownerIsCurrent(evidence.identity) else { continue }
            nativeOwnerRecoveries.register(target: target, departedOwner: evidence.identity)
        }
    }

    func departedNativeTargetsReadyForRecovery() -> Set<NativeVisibilityTarget> {
        let liveTargets = Set(nativeVisibilityEvidence.values.compactMap { evidence in
            self.ownerIsCurrent(evidence.identity) ? evidence.target : nil
        })
        // Unknown process metadata is not evidence of an ended lifecycle.
        return nativeOwnerRecoveries.readyTargets(canRestore: true, liveTargets: liveTargets,
            ownerIsCurrent: { !self.nativeOwnerHasEnded(ScanOwnerKey($0)) })
    }

    func scheduleNativeOwnerRecoveryDiscoveryIfNeeded() {
        guard usesNativeVisibility, !preparingToTerminate, !stopping,
              positionRecoveryMessage == nil,
              !departedNativeTargetsReadyForRecovery().isEmpty else { return }
        // This Boolean is coalesced with normal application discovery. Failed
        // targets are excluded by the queue and cannot create a retry loop.
        trayDiscoveryNeeded = true
    }

    /// Runs synchronously inside the existing exclusive refresh operation.
    /// Restores only receipt-owned preferences; it never adopts the new owner.
    func restoreDepartedNativeOwnersBeforeScan() async throws {
        guard usesNativeVisibility else { return }
        var failed = false
        var failedTargets: [String] = []
        let targets = departedNativeTargetsReadyForRecovery()
        for target in targets {
            // External process lifetimes may change between two store writes.
            // Recheck immediately before each independent conditional restore.
            guard nativeTargetIsManaged(target),
                  departedNativeTargetsReadyForRecovery().contains(target) else { continue }
            do {
                try reloadNativeRecoveryJournalIfNeeded(for: target)
                try restoreNativeTarget(target)
                guard !nativeTargetIsManaged(target) else { throw MenuBarAccessError.rejected }
                nativeOwnerRecoveries.complete(target: target)
                removeNativeEvidence(target: target)
                Self.diagnosticLogger.notice("nativeOwnerRecovery restored=true target=\(self.nativeTargetDescription(target), privacy: .public)")
            } catch {
                nativeOwnerRecoveries.recordFailure(target: target)
                failed = true
                failedTargets.append(nativeTargetDescription(target))
                Self.diagnosticLogger.error("nativeOwnerRecovery restored=false target=\(self.nativeTargetDescription(target), privacy: .public) reason=\(error.localizedDescription, privacy: .public)")
            }
        }
        if testingEnvironment?.failNextNativeAssessmentActivation == true {
            testingEnvironment?.failNextNativeAssessmentActivation = false
            failed = true
            failedTargets.append("assessment-activation")
            nativeAssessmentActivationPending = true
            Self.diagnosticLogger.error("nativeOwnerRecovery restored=false target=assessment-activation reason=injected test failure")
        } else if usesNativeAssessment {
            do {
                try await nativeAssessmentStore.waitForPendingActivation()
                nativeAssessmentActivationPending = nativeAssessmentStore.needsRecovery
            } catch {
                failed = true
                failedTargets.append("assessment-activation")
                nativeAssessmentActivationPending = true
                Self.diagnosticLogger.error("nativeOwnerRecovery restored=false target=assessment-activation reason=\(error.localizedDescription, privacy: .public)")
            }
        }
        nativeOwnerRecoveries.retainManagedTargets(managedNativeTargets)
        if failed {
            let targetList = failedTargets.sorted().joined(separator: "、")
            if failedTargets.allSatisfy({ $0 == "assessment-activation" }) {
                // A transient connection failure only defers the next owner
                // scan; it never blocks already saved visibility choices.
                Self.diagnosticLogger.notice("nativeOwnerRecovery retryPending=true reason=assessment-activation")
            } else {
                positionRecoveryMessage = LocalizedMessage("应用重新启动后，\(targetList) 的原显示设置尚未恢复（\(failedTargets.count) 项）。恢复记录已保留，请点击“重试恢复”；不会自动反复重试。")
            }
            recheckNativeVisibilityAccess()
        }
    }

    private func nativeOwnerHasEnded(_ key: ScanOwnerKey) -> Bool {
        if let testingEnvironment {
            return testingEnvironment.endedOwners.contains { ScanOwnerKey($0) == key } ||
                testingEnvironment.identities.values.contains {
                    $0.pid == key.pid && $0.launchTime.isFinite && $0.launchTime > 0 && $0.launchTime != key.launchTime
                }
        }
        return MenuBarProcessIdentity.hasEnded(pid: key.pid, bundleIdentifier: key.bundleIdentifier,
            launchTime: key.launchTime)
    }

    func nativeTarget(for source: MenuBarItemSnapshot) async -> NativeVisibilityTarget? {
        if source.id == MenuItemIdentity.systemInputMenuID, testingEnvironment?.inputMenu?.sourceVerified == true {
            return .system(key: "TextInputMenu")
        }
        if testingEnvironment == nil, let key = await access.nativeSystemVisibilityKey(id: source.id) { return .system(key: key) }
        guard let bundle = source.bundleIdentifier, bundle != Bundle.main.bundleIdentifier,
              !bundle.lowercased().hasPrefix("com.apple."), bundle.lowercased() != "com.apple" else { return nil }
        return .application(bundle: bundle)
    }

    func nativeTargetIsManaged(_ target: NativeVisibilityTarget) -> Bool {
        if let testingEnvironment {
            if target == .system(key: "TextInputMenu") { return testingEnvironment.inputMenu?.managed == true }
            if case .application(let bundle) = target { return testingEnvironment.managedBundles.contains(bundle) }
            return false
        }
        return switch target {
        case .application(let bundle): nativeAssessmentStore.isManaged(bundle: bundle) ||
            nativeVisibilityStore.managedBundles.contains(bundle)
        case .system(let key): nativeSystemVisibilityStore.managedKeys.contains(key)
        }
    }
    func nativeTargetIsRevealed(_ target: NativeVisibilityTarget) -> Bool {
        if let testingEnvironment {
            guard case .application(let bundle) = target else { return false }
            return testingEnvironment.revealedBundles.contains(bundle)
        }
        return switch target {
        case .application(let bundle): nativeAssessmentStore.isTemporarilyRevealed(bundle: bundle) ||
            nativeVisibilityStore.isTemporarilyRevealed(bundle: bundle)
        case .system(let key): nativeSystemVisibilityStore.isTemporarilyRevealed(key: key)
        }
    }
    func nativeAllowed(_ target: NativeVisibilityTarget) throws -> Bool {
        if let testingEnvironment {
            if target == .system(key: "TextInputMenu"), let input = testingEnvironment.inputMenu { return input.allowed }
            guard case .application(let bundle) = target else { throw MenuBarAccessError.rejected }
            return testingEnvironment.allowed[bundle] ?? true
        }
        return switch target {
        case .application(let bundle):
            if nativeAssessmentStore.isManaged(bundle: bundle) || nativeAssessmentStore.isActive {
                nativeAssessmentStore.isAllowed(bundle: bundle)
            } else {
                try nativeVisibilityStore.readAllowed(bundle: bundle)
            }
        case .system(let key): try nativeSystemVisibilityStore.readAllowed(key: key)
        }
    }
    func hideNativeTarget(_ target: NativeVisibilityTarget) throws -> Bool {
        if let testingEnvironment {
            if target == .system(key: "TextInputMenu"), let input = testingEnvironment.inputMenu { return input.hide() }
            guard case .application(let bundle) = target else { throw MenuBarAccessError.rejected }
            guard testingEnvironment.managedBundles.contains(bundle) || testingEnvironment.allowed[bundle] != false else { return false }
            testingEnvironment.managedBundles.insert(bundle)
            testingEnvironment.allowed[bundle] = false
            testingEnvironment.hiddenBundles.append(bundle)
            return true
        }
        return switch target {
        case .application(let bundle):
            if nativeAssessmentStore.isManaged(bundle: bundle) {
                true
            } else {
                try nativeVisibilityStore.hide(bundle: bundle)
            }
        case .system(let key): try nativeSystemVisibilityStore.hide(key: key)
        }
    }
    func temporarilyRevealNativeTarget(_ target: NativeVisibilityTarget) async throws {
        if let testingEnvironment {
            guard case .application(let bundle) = target,
                  testingEnvironment.managedBundles.contains(bundle) else { throw MenuBarAccessError.rejected }
            testingEnvironment.allowed[bundle] = true
            testingEnvironment.revealedBundles.insert(bundle)
            return
        }
        switch target {
        case .application(let bundle):
            if nativeAssessmentStore.isManaged(bundle: bundle) {
                try await nativeAssessmentStore.temporarilyReveal(bundle: bundle)
            } else {
                try nativeVisibilityStore.temporarilyReveal(bundle: bundle)
            }
        case .system(let key): try nativeSystemVisibilityStore.temporarilyReveal(key: key)
        }
    }
    func rehideNativeTarget(_ target: NativeVisibilityTarget) throws {
        if let testingEnvironment {
            guard case .application(let bundle) = target else { throw MenuBarAccessError.rejected }
            try testingEnvironment.beforeRehide?()
            testingEnvironment.allowed[bundle] = false
            testingEnvironment.revealedBundles.remove(bundle)
            testingEnvironment.rehiddenBundles.append(bundle)
            return
        }
        switch target {
        case .application(let bundle):
            if nativeAssessmentStore.isManaged(bundle: bundle) {
                nativeAssessmentStore.rehide(bundle: bundle)
            } else {
                try nativeVisibilityStore.rehide(bundle: bundle)
            }
        case .system(let key): try nativeSystemVisibilityStore.rehide(key: key)
        }
    }
    func restoreNativeTarget(_ target: NativeVisibilityTarget) throws {
        if let testingEnvironment {
            if target == .system(key: "TextInputMenu"), let input = testingEnvironment.inputMenu { return input.restore() }
            guard case .application(let bundle) = target else { throw MenuBarAccessError.rejected }
            try testingEnvironment.beforeRestore?()
            if testingEnvironment.managedBundles.remove(bundle) != nil { testingEnvironment.allowed[bundle] = true }
            testingEnvironment.revealedBundles.remove(bundle)
            testingEnvironment.restoredBundles.append(bundle)
            return
        }
        switch target {
        case .application(let bundle):
            if nativeAssessmentStore.isManaged(bundle: bundle) {
                nativeAssessmentStore.restore(bundle: bundle)
            } else {
                try nativeVisibilityStore.restore(bundle: bundle)
            }
        case .system(let key): try nativeSystemVisibilityStore.restore(key: key)
        }
    }
    func reloadNativeRecoveryJournalIfNeeded(for target: NativeVisibilityTarget) throws {
        guard testingEnvironment == nil else { return }
        switch target {
        case .application:
            if nativeVisibilityStore.pendingRecoveryIssue != nil { try nativeVisibilityStore.reloadForRecovery() }
        case .system:
            if nativeSystemVisibilityStore.pendingRecoveryIssue != nil { try nativeSystemVisibilityStore.reloadForRecovery() }
        }
    }
    func reloadAllNativeRecoveryJournalsIfNeeded() -> Bool {
        // Each store retains its own reload failure. Never let one unreadable
        // journal stop restoration of the other store's verified ownership.
        var succeeded = true
        do {
            if nativeVisibilityStore.pendingRecoveryIssue != nil { try nativeVisibilityStore.reloadForRecovery() }
        } catch { succeeded = false }
        do {
            if nativeSystemVisibilityStore.pendingRecoveryIssue != nil { try nativeSystemVisibilityStore.reloadForRecovery() }
        } catch { succeeded = false }
        return succeeded
    }
    func restoreAllNativeTargets(releaseAssessment: Bool = true, preserveStartupInput: Bool = false) -> Bool {
        cancelPendingNativePresentationRecovery()
        if let testingEnvironment {
            if !preserveStartupInput { testingEnvironment.inputMenu?.restore() }
            var succeeded = true
            for bundle in testingEnvironment.managedBundles {
                do { try restoreNativeTarget(.application(bundle: bundle)) }
                catch { succeeded = false }
            }
            interruptedNativePanelRecoveries.removeAll()
            return succeeded
        }
        let reloadsSucceeded = reloadAllNativeRecoveryJournalsIfNeeded()
        if releaseAssessment {
            nativeAssessmentStore.restoreAll()
            nativeAssessmentActivationPending = false
        }
        let applications = nativeVisibilityStore.restoreAll()
        let systems = preserveStartupInput ? [] : nativeSystemVisibilityStore.restoreAll()
        if !systems.isEmpty { recheckNativeVisibilityAccess() }
        let restored = reloadsSucceeded && applications.isEmpty && systems.isEmpty && nativeRecoveryIssue == nil
        if restored {
            interruptedNativePanelRecoveries.removeAll()
            nativeOwnerRecoveries.removeAll()
        } else {
            nativeOwnerRecoveries.retainManagedTargets(managedNativeTargets)
        }
        return restored
    }
    func latestNativeGroup(id: String, target: NativeVisibilityTarget) -> ItemVisibility {
        if case .application(let bundle) = target, let group = nativeTrayChoices.group(bundle: bundle) { return group }
        return itemsByID[id]?.group ?? rules.rule(for: id)?.visibility ?? .visible
    }
    func removeNativeEvidence(target: NativeVisibilityTarget) {
        for (id, evidence) in nativeVisibilityEvidence where evidence.target == target {
            nativeVisibilityEvidence.removeValue(forKey: id)
            actualGroups.removeValue(forKey: id)
        }
        if !nativeTargetIsManaged(target) { nativeOwnerRecoveries.complete(target: target) }
    }

    func reconcileNativeVisibilityEvidence() async {
        let sessionGeneration = desktopSessionGeneration
        var confirmed: [String: NativeVisibilityEvidence] = [:]
        for (id, evidence) in nativeVisibilityEvidence {
            guard self.ownerIsCurrent(evidence.identity),
                  let snapshot = snapshots.first(where: { $0.id == id }),
                  observedItemIdentity(snapshot) == evidence.identity else { continue }
            // An unmanaged item's positive observation is not a durable
            // native preference proof. Refresh verifies it again when requested.
            guard let target = evidence.target else {
                if evidence.group == .visible, await inspectUnmanagedNativeVisibility(snapshot) == true {
                    confirmed[id] = evidence
                }
                continue
            }
            guard let allowed = try? nativeAllowed(target) else { continue }
            if nativeTargetIsRevealed(target) {
                if (isActivatingPanelItem || isRefreshingNativeIcons) && evidence.group != .visible {
                    confirmed[id] = evidence
                }
            } else if allowed == (evidence.group == .visible) { confirmed[id] = evidence }
        }
        // Positive-only checks above can suspend. Catch a departure during
        // those reads before replacing the last evidence for that owner epoch.
        guard ensureDesktopSessionAvailable(), sessionGeneration == desktopSessionGeneration else { return }
        registerDepartedNativeOwners()
        scheduleNativeOwnerRecoveryDiscoveryIfNeeded()
        nativeVisibilityEvidence = confirmed
    }

    private func reconnectConfirmedStartupApplications(revealedBundle: String? = nil) {
        guard usesNativeAssessment || testingEnvironment?.nativeAssessmentAuthoritative == true,
              nativeChoicesLoadIssue == nil, draftPersistenceIssue == nil, !nativeAssessmentActivationPending,
              nativeRecoveryIssue == nil, !sessionResumePending else { return }
        for source in snapshots where source.canMove && source.ownIdentifier == nil {
            guard let bundle = source.bundleIdentifier,
                  revealedBundle.map({ $0 == bundle }) ?? source.startupObservation,
                  let group = nativeTrayChoices.group(bundle: bundle), group != .visible,
                  !pendingDrafts.records.contains(where: { $0.rule.bundleIdentifier == bundle }),
                  trayPlacementQueue.desiredGroup(id: source.id) == nil, trayPlacementFailure(id: source.id) == nil,
                  let identity = observedItemIdentity(source), ownerIsCurrent(identity),
                  snapshotOwnerKeys[identity.pid] == ScanOwnerKey(identity) else { continue }
            let target = NativeVisibilityTarget.application(bundle: bundle)
            guard nativeTargetIsManaged(target), !nativeTargetIsRevealed(target),
                  (try? nativeAllowed(target)) == false else { continue }
            nativeVisibilityEvidence[source.id] = NativeVisibilityEvidence(identity: identity, target: target, group: group)
            actualGroups[source.id] = group
        }
    }

    private func rebindNativeApplicationEvidenceToCurrentSnapshots(returningOwners: Set<ScanOwnerKey>? = nil) {
        guard usesNativeVisibility else { return }
        var rebound = nativeVisibilityEvidence
        for snapshot in snapshots where snapshot.canMove && snapshot.ownIdentifier == nil {
            guard let bundle = snapshot.bundleIdentifier,
                  let group = nativeTrayChoices.group(bundle: bundle),
                  let identity = observedItemIdentity(snapshot),
                  ownerIsCurrent(identity) else { continue }
            let target = NativeVisibilityTarget.application(bundle: bundle)
            if let returningOwners {
                guard returningOwners.contains(ScanOwnerKey(identity)), group != .visible,
                      trayConnectionAttempts[snapshot.id] == identity, trayPlacementFailure(id: snapshot.id) == nil,
                      rules.rule(for: snapshot.id)?.visibility == group, nativeTargetIsManaged(target) else { continue }
            }
            guard !nativeTargetIsRevealed(target),
                  let allowed = try? nativeAllowed(target),
                  allowed == (group == .visible) else { continue }
            rebound[snapshot.id] = NativeVisibilityEvidence(identity: identity, target: target, group: group)
        }
        nativeVisibilityEvidence = rebound
        actualGroups.merge(rebound.mapValues(\.group)) { _, current in current }
    }

    func inspectUnmanagedNativeVisibility(_ source: MenuBarItemSnapshot) async -> Bool? {
        if let testingEnvironment { return testingEnvironment.visibility(id: source.id) }
        if source.bundleIdentifier?.hasPrefix("com.apple.") == true {
            return await access.inspectNativeVisibleSystemItem(id: source.id)
        }
        return await access.inspectNativeVisibility(id: source.id)
    }

    func applyNativeVisibilityRules(requestedIDs: [String], confirmedRules: [ItemRule]?) async throws -> Bool {
        recheckNativeVisibilityAccess()
        syncNativeAssessmentIntent()
        if let issue = nativeChoicesLoadIssue { throw MenuTidyManagementError.positionApplication(issue) }
        guard !needsLegacyPositionRecovery else {
            throw MenuTidyManagementError.positionApplication(LocalizedMessage("旧版隐藏位置仍待恢复，请先完成排序恢复再启用原生隐藏。"))
        }
        let originalRequested = Set(requestedIDs)
        let originalDisplayed = items.filter { originalRequested.contains($0.id) && $0.canMove && $0.isAvailable }.map {
            ItemRule(id: $0.id, name: $0.name, bundleIdentifier: $0.bundleIdentifier, visibility: $0.group)
        }
        guard let originalRules = ManualArrangementRules.applicationRules(requestedIDs: requestedIDs,
            displayed: originalDisplayed, confirmed: confirmedRules) else { throw MenuBarAccessError.disappeared }
        // Native application intent owns a bundle, not one transient AX node.
        // Pin its owner epochs before refreshing, then validate all fresh nodes
        // independently. A restart or an additional owner cannot inherit it.
        var applicationScopes: [String: (group: ItemVisibility, owners: Set<ScanOwnerKey>)] = [:]
        let byBundle = Dictionary(grouping: originalRules, by: \.bundleIdentifier)
        for (bundle, scopedRules) in byBundle {
            guard let bundle, nativeTrayChoices.accepts(bundle: bundle, excluding: []),
                  let group = nativeTrayChoices.group(bundle: bundle),
                  scopedRules.allSatisfy({ $0.visibility == group }) else { continue }
            var owners: Set<ScanOwnerKey> = []
            for rule in scopedRules {
                guard let source = snapshots.first(where: { $0.id == rule.id }),
                      let identity = observedItemIdentity(source), self.ownerIsCurrent(identity) else {
                    throw MenuBarAccessError.disappeared
                }
                owners.insert(ScanOwnerKey(identity))
            }
            applicationScopes[bundle] = (group, owners)
        }
        let unscopedOriginalRules = originalRules.filter { rule in
            guard let bundle = rule.bundleIdentifier else { return true }
            return applicationScopes[bundle] == nil
        }
        let unscopedIdentities = Dictionary(unscopedOriginalRules.compactMap { rule in
            snapshots.first(where: { $0.id == rule.id }).flatMap(observedItemIdentity).map { (rule.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        var appConflicts: Set<String> = []
        var systemConflicts: Set<String> = []
        // An empty unrelated backend owns nothing to recover and must not
        // require its separate file authorization before this target can run.
        if testingEnvironment == nil && (!nativeVisibilityStore.managedBundles.isEmpty || nativeVisibilityStore.pendingRecoveryIssue != nil) {
            appConflicts = try nativeVisibilityStore.recoverPendingWrites()
        }
        if testingEnvironment == nil && (!nativeSystemVisibilityStore.managedKeys.isEmpty || nativeSystemVisibilityStore.pendingRecoveryIssue != nil) {
            systemConflicts = try nativeSystemVisibilityStore.recoverPendingWrites()
        }
        guard appConflicts.isEmpty, systemConflicts.isEmpty else {
            positionRecoveryMessage = LocalizedMessage("上次图标显示设置已被其他操作改变，恢复记录已保留；请先重试恢复。")
            throw MenuBarAccessError.rejected
        }
        try await scanNow()
        // A system source may disappear or be replaced while this scan is
        // suspended. It cannot inherit a new identity, but its stale ID must
        // not reject independently pinned application owners in the batch.
        let unscopedRules = unscopedOriginalRules.filter { rule in
            guard let expected = unscopedIdentities[rule.id], ownerIsCurrent(expected),
                  let current = snapshots.first(where: { $0.id == rule.id && $0.canMove }),
                  observedItemIdentity(current) == expected else {
                recordNativeApplicationFailure(MenuBarAccessError.disappeared, ids: [rule.id])
                return false
            }
            return true
        }
        if unscopedRules.count != unscopedOriginalRules.count {
            Self.diagnosticLogger.notice("nativeVisibility staleSourceSkipped=true count=\(unscopedOriginalRules.count - unscopedRules.count)")
        }
        var effectiveIDs = unscopedRules.map(\.id)
        var effectiveRules = unscopedRules
        for (bundle, scope) in applicationScopes {
            let current = snapshots.filter { $0.canMove && $0.ownIdentifier == nil && $0.bundleIdentifier == bundle }
            let identities = current.compactMap(observedItemIdentity)
            guard !current.isEmpty, identities.count == current.count,
                  identities.allSatisfy({ self.ownerIsCurrent($0) }),
                  Set(identities.map(ScanOwnerKey.init)) == scope.owners else { throw MenuBarAccessError.disappeared }
            effectiveIDs.append(contentsOf: current.map(\.id))
            effectiveRules.append(contentsOf: current.map {
                ItemRule(id: $0.id, name: $0.name, bundleIdentifier: bundle, visibility: scope.group)
            })
        }
        let requested = Set(effectiveIDs)
        let displayed = items.filter { requested.contains($0.id) && $0.canMove && $0.isAvailable }.map {
            ItemRule(id: $0.id, name: $0.name, bundleIdentifier: $0.bundleIdentifier, visibility: $0.group)
        }
        guard let targets = ManualArrangementRules.applicationRules(requestedIDs: effectiveIDs,
            displayed: displayed, confirmed: effectiveRules) else { throw MenuBarAccessError.disappeared }
        var attempted = NativeVisibilityAttemptLedger<NativeVisibilityTarget>()
        var prepared: [PreparedNativeVisibility] = []
        for rule in targets {
            try checkOperationDeadline()
            var affectedIDs: Set<String> = [rule.id]
            do {
                guard let source = snapshots.first(where: { $0.id == rule.id }),
                      let identity = observedItemIdentity(source), self.ownerIsCurrent(identity) else {
                    throw MenuBarAccessError.disappeared
                }
                let discoveredTarget = await nativeTarget(for: source)
                if case .application(let bundle) = discoveredTarget,
                   NativeTrayIntentPolicy.hasLegacyConflict(bundle: bundle, saved: rules,
                    drafts: pendingDrafts.records.map(\.rule), choices: nativeTrayChoices) {
                    affectedIDs.formUnion(items.filter { $0.bundleIdentifier == bundle }.map(\.id))
                    throw MenuTidyManagementError.positionApplication(LocalizedMessage("同一应用保留了不同的旧分类，请明确选择一种显示方式统一这些图标。原选择均已保留。"))
                }
                if rule.visibility == .visible,
                   discoveredTarget.map({ !nativeTargetIsManaged($0) }) ?? true {
                    // Keeping an already unmanaged item visible needs no
                    // preference lookup, ownership, parent-bundle inference or
                    // authorization for a backend that will not be written.
                    guard itemsByID[rule.id]?.group == rule.visibility else { continue }
                    guard await inspectUnmanagedNativeVisibility(source) == true,
                          self.ownerIsCurrent(identity) else {
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("尚未确认此图标当前可见，未改变系统设置。"))
                    }
                    try checkOperationDeadline()
                    confirmNativeRule(rule, identity: identity, target: nil)
                    continue
                }
                guard let target = discoveredTarget else {
                    throw MenuTidyManagementError.positionApplication(LocalizedMessage("此系统图标尚无经过验证的独立隐藏方式，当前保留在菜单栏。"))
                }
                // A newer click already superseded this queued rule; its own
                // queued request owns the next mutation and draft consumption.
                guard latestNativeGroup(id: rule.id, target: target) == rule.visibility else { continue }
                // Failure owns this attempt too. Another sibling must not
                // silently repeat a rejected hide/restore within the same batch.
                guard attempted.claim(target) else { continue }
                let affected: [MenuBarItemSnapshot]
                switch target {
                case .application(let bundle):
                    affected = snapshots.filter { $0.canMove && $0.ownIdentifier == nil && $0.bundleIdentifier == bundle }
                    affectedIDs = Set(affected.map(\.id))
                    guard nativeVisibilityAccessAvailable else {
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("请先授权菜单栏显示设置文件，之后即可收进托盘。当前选择已保存。"))
                    }
                    let siblings = items.filter { $0.isAvailable && $0.canMove && $0.bundleIdentifier == bundle }
                    guard siblings.allSatisfy({ $0.group == rule.visibility }) else {
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("同一应用的多个图标共用显示开关，请统一选择常驻或托盘。"))
                    }
                case .system(let key):
                    guard testingEnvironment?.inputMenu?.sourceVerified ?? nativeSystemVisibilityStore.accessAvailable(key: key) else {
                        nativeSystemVisibilityAccessNeeded = true
                        nativeSystemVisibilityAccessKey = key
                        nativeSystemVisibilityAccessMessage = LocalizedMessage("需要允许访问此系统图标的显示设置，当前选择已保留。")
                        throw MenuTidyManagementError.positionApplication(LocalizedMessage("请先点击页面上的“授权系统图标显示设置”，然后重试此图标。"))
                    }
                    affected = [source]
                }
                affectedIDs = Set(affected.map(\.id))
                guard !affected.isEmpty, affectedIDs.count == affected.count else { throw MenuBarAccessError.disappeared }
                let identities = affected.compactMap { item -> (MenuBarItemSnapshot, ObservedItemGroupHistory.Identity)? in
                    guard let observed = observedItemIdentity(item), self.ownerIsCurrent(observed) else { return nil }
                    return (item, observed)
                }
                guard identities.count == affected.count else { throw MenuBarAccessError.disappeared }
                if rule.visibility != .visible, testingEnvironment == nil, !nativeTargetIsManaged(target) {
                    for item in affected { try await access.validateItemActionSupport(id: item.id) }
                }
                prepared.append(PreparedNativeVisibility(rule: rule, target: target, identities: identities))
            } catch {
                recordNativeApplicationFailure(error, ids: affectedIDs)
                if Task.isCancelled || positionRecoveryMessage != nil { throw error }
            }
        }
        try checkOperationDeadline()
        // A newer choice or departed owner cannot inherit preparation from an
        // earlier request while another application's AX preflight was awaited.
        prepared = prepared.filter { job in
            guard latestNativeGroup(id: job.rule.id, target: job.target) == job.rule.visibility else { return false }
            guard job.identities.allSatisfy({ self.ownerIsCurrent($0.1) }) else {
                recordNativeApplicationFailure(MenuBarAccessError.disappeared, ids: Set(job.identities.map { $0.0.id }))
                return false
            }
            return true
        }
        var applicationChanges: [String: Bool] = [:]
        for job in prepared {
            if case .application(let bundle) = job.target { applicationChanges[bundle] = job.rule.visibility != .visible }
        }
        let observedApplicationBundles: Set<String> = Set(snapshots.compactMap { snapshot in
            guard snapshot.canMove, snapshot.ownIdentifier == nil else { return nil }
            return snapshot.bundleIdentifier
        })
        let applicationResults = await changeNativeApplicationVisibility(applicationChanges,
            observedBundles: observedApplicationBundles)
        var unconfirmed = Set(prepared.compactMap { job -> NativeVisibilityTarget? in
            guard case .application(let bundle) = job.target else { return nil }
            // A rejected assessment replacement made no change. A restore
            // here would undo the last confirmed hiding of the same bundle.
            if usesNativeAssessment, case .failure? = applicationResults[bundle] { return nil }
            return job.target
        })
        do {
            for job in prepared {
                let targetStarted = ProcessInfo.processInfo.systemUptime
                var cleanupTarget: NativeVisibilityTarget? = job.target
                if case .application = job.target, !unconfirmed.contains(job.target) { cleanupTarget = nil }
                do {
                    try checkOperationDeadline()
                    managementMessage = LocalizedMessage("正在确认「\(job.rule.name)」的显示位置…")
                    switch job.target {
                    case .application(let bundle):
                        guard let result = applicationResults[bundle] else { throw MenuBarAccessError.disappeared }
                        try result.get()
                    case .system:
                        if job.rule.visibility == .visible { try restoreNativeTarget(job.target) }
                        else if try !hideNativeTarget(job.target) { throw MenuBarAccessError.rejected }
                    }
                    guard try nativeAllowed(job.target) == (job.rule.visibility == .visible) else { throw MenuBarAccessError.rejected }
                    for (item, observed) in job.identities {
                        try await waitForNativeVisibility(id: item.id, target: job.target,
                            identity: observed, visible: job.rule.visibility == .visible)
                    }
                    try checkOperationDeadline()
                    guard job.identities.allSatisfy({ self.ownerIsCurrent($0.1) }) else { throw MenuBarAccessError.disappeared }
                    let confirmationIdentities: [(MenuBarItemSnapshot, ObservedItemGroupHistory.Identity)]
                    if case .application(let bundle) = job.target,
                       usesNativeAssessment || testingEnvironment?.nativeAssessmentAuthoritative == true {
                        let originalOwners = Set(job.identities.map { ScanOwnerKey($0.1) })
                        let current = snapshots.compactMap { item -> (MenuBarItemSnapshot, ObservedItemGroupHistory.Identity)? in
                            guard item.canMove, item.ownIdentifier == nil, item.bundleIdentifier == bundle,
                                  let currentIdentity = observedItemIdentity(item),
                                  ownerIsCurrent(currentIdentity) else { return nil }
                            return (item, currentIdentity)
                        }
                        let currentOwners = Set(current.map { ScanOwnerKey($0.1) })
                        if !current.isEmpty {
                            guard currentOwners.isSubset(of: originalOwners) else {
                                throw MenuBarAccessError.disappeared
                            }
                            confirmationIdentities = current
                        } else {
                            // The application-level assessment remains valid
                            // even if MenuBarAgent has temporarily removed every
                            // source AX node. Keep the original owner epoch as
                            // the durable confirmation for this request.
                            confirmationIdentities = job.identities
                        }
                    } else {
                        confirmationIdentities = job.identities
                    }
                    for (item, observed) in confirmationIdentities {
                        confirmNativeRule(ItemRule(id: item.id, name: item.name, bundleIdentifier: item.bundleIdentifier,
                            visibility: job.rule.visibility), identity: observed, target: job.target)
                    }
                    cleanupTarget = nil
                    unconfirmed.remove(job.target)
                    let targetElapsed = ProcessInfo.processInfo.systemUptime - targetStarted
                    Self.diagnosticLogger.notice("nativeVisibility classificationConfirmed=true hidden=\(job.rule.visibility != .visible) itemCount=\(job.identities.count) elapsedSeconds=\(targetElapsed)")
                } catch {
                    if let target = cleanupTarget { await recoverUnconfirmedNativeTarget(target) }
                    unconfirmed.remove(job.target)
                    recordNativeApplicationFailure(error, ids: Set(job.identities.map { $0.0.id }))
                    if Task.isCancelled || positionRecoveryMessage != nil { throw error }
                }
            }
        } catch {
            // Batch writes may have reached peers that were not yet inspected.
            // Await their recovery even when this operation was cancelled.
            for target in unconfirmed { await recoverUnconfirmedNativeTarget(target) }
            throw error
        }
        // Bundle intent outlives individual AX sources. Only complete positive
        // confirmation may consume matching old source drafts; different old
        // categories and another application's records remain untouched.
        for (bundle, scope) in applicationScopes {
            let current = snapshots.filter { $0.canMove && $0.ownIdentifier == nil && $0.bundleIdentifier == bundle }
            guard nativeTrayChoices.group(bundle: bundle) == scope.group, !current.isEmpty,
                  current.allSatisfy({ actualGroups[$0.id] == scope.group &&
                      rules.rule(for: $0.id)?.visibility == scope.group }),
                  Set(current.compactMap(observedItemIdentity).map(ScanOwnerKey.init)) == scope.owners else { continue }
            consumeConfirmedNativeApplicationDrafts(bundle: bundle, group: scope.group)
        }
        hasCompletedSetup = true
        defaults.set(true, forKey: "hasCompletedSetup")
        return true
    }

    struct PreparedNativeVisibility {
        let rule: ItemRule
        let target: NativeVisibilityTarget
        let identities: [(MenuBarItemSnapshot, ObservedItemGroupHistory.Identity)]
    }

    func changeNativeApplicationVisibility(_ changes: [String: Bool],
                                           observedBundles: Set<String> = []) async
        -> [String: Result<Void, Error>] {
        guard !changes.isEmpty else { return [:] }
        if usesNativeAssessment {
            return await nativeAssessmentStore.changeVisibility(changes, observedBundles: observedBundles)
        }
        guard let testingEnvironment else { return nativeVisibilityStore.changeVisibility(changes) }
        if testingEnvironment.displayAssessmentReleased { testingEnvironment.refreshDisplayAssessment() }
        testingEnvironment.visibilityBatches.append(changes)
        var results: [String: Result<Void, Error>] = [:]
        for bundle in changes.keys.sorted() {
            do {
                if changes[bundle] == true {
                    guard try hideNativeTarget(.application(bundle: bundle)) else { throw MenuBarAccessError.rejected }
                } else { try restoreNativeTarget(.application(bundle: bundle)) }
                results[bundle] = .success(())
            } catch { results[bundle] = .failure(error) }
        }
        return results
    }

    func recordNativeApplicationFailure(_ error: Error, ids: Set<String>) {
        guard ensureDesktopSessionAvailable(), !operationInterruptedBySessionChange else { return }
        for id in ids {
            nativeVisibilityEvidence.removeValue(forKey: id)
            actualGroups.removeValue(forKey: id)
            if let failure = error as? NativeMenuBarVisibilityCodec.Failure, failure == .unsafeTarget {
                trayOwnershipConflictIDs.insert(id)
            } else { trayOwnershipConflictIDs.remove(id) }
            itemApplicationIssues[id] = error.localizedMessage
        }
    }

    func recoverUnconfirmedNativeTarget(_ target: NativeVisibilityTarget) async {
        let recovery = Task { @MainActor in
            do {
                try self.reloadNativeRecoveryJournalIfNeeded(for: target)
                try self.restoreNativeTarget(target)
            } catch { self.positionRecoveryMessage = LocalizedMessage("未完成的隐藏操作仍待恢复：\(error.localizedMessage)") }
        }
        await recovery.value
        removeNativeEvidence(target: target)
    }

    private func consumeConfirmedNativeApplicationDrafts(bundle: String, group: ItemVisibility) {
        guard usesNativeVisibility, nativeTrayChoices.group(bundle: bundle) == group else { return }
        let current = snapshots.filter { $0.canMove && $0.ownIdentifier == nil && $0.bundleIdentifier == bundle }
        guard !current.isEmpty, current.allSatisfy({ source in
            guard let identity = observedItemIdentity(source), ownerIsCurrent(identity),
                  let evidence = nativeVisibilityEvidence[source.id], evidence.identity == identity,
                  evidence.group == group, actualGroups[source.id] == group,
                  rules.rule(for: source.id)?.visibility == group else { return false }
            return evidence.target == .application(bundle: bundle) || (group == .visible && evidence.target == nil)
        }) else { return }
        if pendingDrafts.removeConfirmedNativeApplication(bundle: bundle, group: group, nativeChoices: nativeTrayChoices) > 0 {
            persistDrafts()
        }
    }

    func confirmNativeRule(_ rule: ItemRule, identity: ObservedItemGroupHistory.Identity, target: NativeVisibilityTarget?) {
        trayOwnershipConflictIDs.remove(rule.id)
        nativeVisibilityEvidence[rule.id] = NativeVisibilityEvidence(identity: identity, target: target, group: rule.visibility)
        actualGroups[rule.id] = rule.visibility
        rules.set(rule)
        persistRules()
        // A verified legacy/session choice may not yet have durable native
        // intent. Check all related choices before importing; newer native
        // intent and pending edits must survive an older confirmation.
        let updatedChoices = NativeTrayIntentPolicy.migratingConfirmed(rule, saved: rules,
            drafts: pendingDrafts.records.map(\.rule), choices: nativeTrayChoices,
            excluding: Set([Bundle.main.bundleIdentifier].compactMap { $0 }),
            observedBundles: Set([identity.bundleIdentifier].compactMap { $0 }))
        if updatedChoices != nativeTrayChoices, let encoded = try? JSONEncoder().encode(updatedChoices) {
            defaults.set(encoded, forKey: "nativeTrayChoices.v1")
            nativeTrayChoices = updatedChoices
        }
        pendingDrafts.removeVerified(rule, sessionIdentity: identity, nativeChoices: nativeTrayChoices)
        persistDrafts()
        if trayPlacementGroup(id: rule.id) == rule.visibility {
            itemApplicationIssues.removeValue(forKey: rule.id)
            trayPlacementErrors.removeValue(forKey: rule.id)
            trayItemErrors.removeValue(forKey: rule.id)
        }
    }

    func waitForNativeVisibility(id: String, target: NativeVisibilityTarget,
                                 identity: ObservedItemGroupHistory.Identity, visible: Bool) async throws {
        let sessionGeneration = desktopSessionGeneration
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        var consecutive = 0
        var confirmationLayout = screenLayoutGeneration
        var refreshed = false
        var observedVisibleDuringHide = false
        let applicationAssessmentAuthoritative: Bool = {
            guard case .application = target else { return false }
            if testingEnvironment?.nativeAssessmentAuthoritative == true { return true }
            return usesNativeAssessment
        }()
        while ProcessInfo.processInfo.systemUptime < deadline {
            try requireDesktopSession(generation: sessionGeneration)
            try checkOperationDeadline()
            let identityStillCurrent: Bool
            if applicationAssessmentAuthoritative,
               case .application(let bundle) = target {
                // macOS 27's assessment backend owns the application-wide
                // visibility result. MenuBarAgent may replace the source AX
                // node while applying it, so the old item ID is not required
                // here. The process epoch and exact bundle still are.
                identityStillCurrent = identity.bundleIdentifier == bundle &&
                    ownerIsCurrent(identity)
            } else {
                identityStillCurrent = ownerIsCurrent(identity) &&
                    snapshots.first(where: { $0.id == id }).flatMap(observedItemIdentity) == identity
            }
            guard !stopping, (testingEnvironment != nil || AXIsProcessTrusted()),
                  identityStillCurrent else {
                Self.diagnosticLogger.notice("nativeVisibility identityConfirmed=false applicationAssessmentAuthoritative=\(applicationAssessmentAuthoritative) ownerCurrent=\(self.ownerIsCurrent(identity)) snapshotMatches=\(self.snapshots.first(where: { $0.id == id }).flatMap(self.observedItemIdentity) == identity)")
                throw MenuBarAccessError.disappeared
            }
            let allowed: Bool
            let observed: Bool?
            if applicationAssessmentAuthoritative,
               case .application(let bundle) = target {
                if usesNativeAssessment {
                    try await nativeAssessmentStore.waitForPendingActivation()
                    allowed = nativeAssessmentStore.isAllowed(bundle: bundle)
                } else {
                    allowed = try nativeAllowed(target)
                }
                if let testingEnvironment {
                    try await testingEnvironment.beforeVisibilityReadForItem?(id)
                    try await testingEnvironment.beforeVisibilityRead?()
                }
                // The assessment assertion is the authoritative visibility
                // result for this backend. The process epoch and bundle check
                // above prevent an exited or replaced application from being
                // accepted as a successful confirmation.
                observed = allowed
            } else {
                allowed = try nativeAllowed(target)
                if let testingEnvironment {
                try await testingEnvironment.beforeVisibilityReadForItem?(id)
                try await testingEnvironment.beforeVisibilityRead?()
                observed = testingEnvironment.visibility(id: id)
                } else {
                    switch target {
                    case .application: observed = await access.inspectNativeVisibility(id: id)
                    case .system(let key): observed = await access.inspectNativeSystemVisibility(id: id, key: key)
                    }
                }
            }
            try requireDesktopSession(generation: sessionGeneration)
            try checkOperationDeadline()
            if !visible, observed == true { observedVisibleDuringHide = true }
            // A display change does not undo a system preference. Discard
            // observations spanning it and require two fresh confirmations
            // on the new layout within the same deadline.
            let layoutChanged = target == .system(key: "TextInputMenu") && confirmationLayout != screenLayoutGeneration
            confirmationLayout = screenLayoutGeneration
            let agrees = !layoutChanged && allowed == visible && observed == visible
            consecutive = agrees ? consecutive + 1 : 0
            if consecutive >= 2 { return }
            // Native showing may replace a source or host binding. Refresh at
            // most once; a transport failure never means the target is hidden.
            if visible && observed != true && !refreshed {
                try await scanNow()
                refreshed = true
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw MenuTidyManagementError.positionApplication(visible
            ? LocalizedMessage("图标尚未在菜单栏中可操作，已停止本次打开。")
            : (observedVisibleDuringHide
                ? LocalizedMessage("系统显示设置已写入，但图标仍在菜单栏中；已恢复图标，选择已保留。当前应用或 macOS 版本可能不支持原生隐藏。")
                : LocalizedMessage("系统尚未完成隐藏，已恢复图标，选择已保留；可重试。")))
    }

    func recoverNativeVisibilityAndRefresh(reconnect: Bool = true, afterLaunch: Bool = false) {
        guard restoreAllNativeTargets() else {
            positionRecoveryMessage = LocalizedMessage("上次图标显示设置尚未恢复，请重试恢复。")
            return
        }
        nativeVisibilityEvidence.removeAll()
        actualGroups.removeAll()
        positionRecoveryMessage = nil
        panelError = nil
        if !reconnect {
            for item in snapshots {
                if let identity = observedItemIdentity(item) { trayConnectionAttempts[item.id] = identity }
            }
            managementMessage = LocalizedMessage("图标已恢复显示。关闭目标菜单后，可在对应图标旁重试连接。")
        }
        if accessibilityGranted && (!afterLaunch || loginDiscoveryDue == nil) {
            refreshMenuItems(collapseWhenFinished: startCollapsed && hasCompletedSetup)
        }
    }

    func restoreNativeAfterPermissionLoss() {
        guard !preparingToTerminate, !stopping else { return }
        cancelPassiveIconCapture()
        closeIconPanel()
        let previousWork = workTask
        let previousActivation = panelActivationTask
        let generation = beginPositionRecovery()
        workTask = Task {
            defer { finishPositionRecovery(generation) }
            await previousWork?.value
            await previousActivation?.value
            let restored = restoreAllNativeTargets()
            nativeVisibilityEvidence.removeAll()
            actualGroups.removeAll()
            rebuildRows()
            if restored {
                managementError = LocalizedMessage("辅助功能权限已关闭，已恢复本应用隐藏的图标。重新授权后可继续。")
            } else {
                positionRecoveryMessage = LocalizedMessage("权限变化后仍有图标显示设置待恢复，请重试恢复。")
            }
        }
    }
}

extension MenuTidyModel {
    func requestNativeSystemVisibilityAccess() {
        if isUIPreview { nativeSystemVisibilityAccessNeeded = false; return }
        guard !panelInteractionBusy, !preparingToTerminate, !stopping else { return }
        let key = nativeSystemVisibilityAccessKey
        Task {
            do {
                guard try await nativeSystemVisibilityStore.requestAccess(key: key) else { return }
                nativeSystemVisibilityAccessNeeded = !nativeSystemVisibilityStore.accessAvailable(key: key)
                nativeSystemVisibilityAccessMessage = nativeSystemVisibilityAccessNeeded
                    ? LocalizedMessage("系统图标显示设置尚不可访问，请重新检测授权。")
                    : LocalizedMessage("系统图标显示设置已授权，可在图标旁重试连接。")
                if !nativeSystemVisibilityAccessNeeded { rebuildRows() }
            } catch {
                nativeSystemVisibilityAccessNeeded = true
                nativeSystemVisibilityAccessMessage = error.localizedMessage
            }
        }
    }

    func recheckNativeVisibilityAccess() {
        if testingEnvironment != nil { nativeVisibilityAccessAvailable = true; return }
        if isUIPreview { return }
        guard usesNativeVisibility else { return }
        if nativeAssessmentStore.isAvailable {
            nativeVisibilityAccessAvailable = true
            nativeVisibilityAccessMessage = LocalizedMessage("macOS 27 原生菜单栏显示控制可用。选择图标后由系统按应用隐藏；系统图标仍使用各自的显示设置。")
            return
        }
        nativeVisibilityAccessAvailable = nativeVisibilityStore.accessAvailable
        if let key = nativeSystemVisibilityStore.managedKeys.sorted().first(where: {
            !nativeSystemVisibilityStore.accessAvailable(key: $0)
        }) {
            nativeSystemVisibilityAccessKey = key
            nativeSystemVisibilityAccessNeeded = true
            nativeSystemVisibilityAccessMessage = LocalizedMessage("请先授权系统图标显示设置，再点击恢复图标。恢复完成前保留现有记录。")
        }
        nativeVisibilityAccessMessage = nativeVisibilityAccessAvailable
            ? LocalizedMessage("菜单栏显示设置文件可访问。选择图标后即可连接托盘。")
            : LocalizedMessage("请在系统选择窗口中确认菜单栏显示设置文件，当前分类选择会保留。")
    }

    func requestNativeVisibilityAccess() {
        if isUIPreview { nativeVisibilityAccessAvailable = true; return }
        guard !isApplying, !isRefreshing, !isActivatingPanelItem, !isRecoveringPositions else { return }
        Task {
            do {
                guard try await nativeVisibilityStore.requestAccess() else { return }
                recheckNativeVisibilityAccess()
                if nativeVisibilityAccessAvailable {
                    managementError = nil
                    trayConnectionAttempts.removeAll()
                    recoverNativeVisibilityAndRefresh()
                }
            } catch { nativeVisibilityAccessMessage = error.localizedMessage }
        }
    }
}

// This fixture uses the real SettingsView and the same published row state,
// while every system-facing entry point above returns before its live backend.
@MainActor
private extension MenuTidyModel {
    func configureUIPreview() {
        let needsPermissions = CommandLine.arguments.contains("--preview-permissions")
        accessibilityGranted = !needsPermissions
        nativeVisibilityAccessAvailable = !needsPermissions
        menuBarPositionAccessAvailable = !needsPermissions
        screenCaptureGranted = false
        hasCompletedSetup = true
        shortcutEnabled = false
        items = [
            previewRow("chat", "Chat", "Chat", "bubble.left.and.bubble.right.fill", .visible),
            previewRow("cloud", "Cloud Drive", "Cloud Drive", "icloud.fill", .collapsible),
            previewRow("timer", "Focus Timer", "Focus Timer", "timer", .alwaysHidden),
            previewRow("vpn", "Work VPN", "Work VPN", "network", .collapsible, pending: true),
            previewRow("sync", "Sync Helper", "Sync Helper", "arrow.triangle.2.circlepath", .alwaysHidden, pending: true),
            previewRow("bluetooth", "Bluetooth", "macOS", "wave.3.right", .visible, canMove: false),
            previewRow("legacy", "Legacy Helper", "Legacy Helper", "archivebox.fill", .collapsible, available: false)
        ]
        itemApplicationIssues["item:preview.sync"] = LocalizedMessage("应用暂未响应，当前显示状态尚未确认。选择已保留，可以重试。")
        for row in items where !row.isPending {
            let rule = ItemRule(id: row.id, name: row.name, bundleIdentifier: row.bundleIdentifier, visibility: row.group)
            rules.set(rule)
            actualGroups[row.id] = row.group
        }
        rowDraftIDs["item:preview.vpn"] = UUID()
        let offline = try? PendingDraftStore(unassociatedRules: [
            ItemRule(id: "item:preview.offline", name: "Archive Sync", bundleIdentifier: "preview.offline", visibility: .collapsible)
        ])
        offlineDrafts = offline?.records ?? []
        previewUpdateCounts()
    }

    func previewRow(_ key: String, _ name: String, _ owner: String, _ symbol: String,
                    _ group: ItemVisibility, pending: Bool = false, canMove: Bool = true,
                    available: Bool = true) -> ManagedItemRow {
        ManagedItemRow(id: "item:preview.\(key)", name: name, ownerName: owner,
            bundleIdentifier: "preview.\(key)", icon: NSImage(systemSymbolName: symbol, accessibilityDescription: name),
            group: group, isAvailable: available, canMove: canMove,
            detail: canMove ? "" : LocalizedMessage("由 macOS 管理，请在系统设置中调整。"), isPending: pending)
    }

    func previewUpdateCounts() {
        actionablePendingCount = items.filter { $0.isPending && $0.isAvailable && $0.canMove }.count
        hasPendingChanges = actionablePendingCount > 0 || !offlineDrafts.isEmpty
    }

    func previewReplacing(_ row: ManagedItemRow, group: ItemVisibility, pending: Bool) -> ManagedItemRow {
        ManagedItemRow(id: row.id, name: row.name, ownerName: row.ownerName, bundleIdentifier: row.bundleIdentifier,
            icon: row.icon, group: group, isAvailable: row.isAvailable, canMove: row.canMove,
            detail: row.detail, isPending: pending)
    }
}

@MainActor
extension MenuTidyModel {
    func previewSetGroup(id: String, group: ItemVisibility) {
        guard isUIPreview, accessibilityGranted, nativeVisibilityAccessAvailable,
              let index = items.firstIndex(where: { $0.id == id && $0.canMove && $0.isAvailable }) else { return }
        let row = items[index]
        items[index] = previewReplacing(row, group: group, pending: false)
        rules.set(ItemRule(id: id, name: row.name, bundleIdentifier: row.bundleIdentifier, visibility: group))
        actualGroups[id] = group
        itemApplicationIssues.removeValue(forKey: id)
        trayPlacementErrors.removeValue(forKey: id)
        rowDraftIDs.removeValue(forKey: id)
        previewUpdateCounts()
        managementMessage = LocalizedMessage("预览：已模拟确认「\(row.name)」的显示选择。")
    }

    func previewApplyPending(retryOnly: Bool) {
        guard isUIPreview, accessibilityGranted, nativeVisibilityAccessAvailable else { return }
        let targets = items.filter { $0.isPending && $0.canMove && $0.isAvailable &&
            (!retryOnly || itemApplicationIssues[$0.id] != nil || trayPlacementErrors[$0.id] != nil) }
        for row in targets { previewSetGroup(id: row.id, group: row.group) }
        managementMessage = LocalizedMessage("预览：已模拟确认 \(targets.count) 项；离线选择继续保留。")
    }
}

@MainActor
private extension MenuTidyModel {
    func clientRecoveryOwner(_ owner: MenuBarOwner) -> MenuBarClientRecoveryPolicy.Owner? {
        guard let bundle = owner.bundleIdentifier,
              owner.pid > 0, owner.launchTime.isFinite, owner.launchTime > 0,
              NativeTrayChoices.acceptsObserved(bundle: bundle),
              let group = nativeTrayChoices.group(bundle: bundle), group != .visible else { return nil }
        return .init(pid: owner.pid, bundleIdentifier: bundle, launchTime: owner.launchTime)
    }

    func reconcileMenuBarClientFailures(owners: [MenuBarOwner], scannedOwners: [MenuBarOwner],
                                       observedBundles: Set<String>, failures: [MenuBarOwnerReadFailure]) {
        let current = Set(owners.compactMap(clientRecoveryOwner))
        // A choice covers the application. If any sibling supplied its icon,
        // a denied read from another PID cannot justify a probe or a restart.
        let observed = Set(current.filter { observedBundles.contains($0.bundleIdentifier) })
        let errors = Dictionary(failures.compactMap { failure in
            clientRecoveryOwner(failure.owner).map { ($0, failure.error) }
        }, uniquingKeysWith: { first, _ in first })
        clientRecoveryPolicy.reconcile(current: current, observed: observed,
            queried: Set(scannedOwners.compactMap(clientRecoveryOwner)).union(errors.keys), errors: errors)
        disabledDiscoveryOwners = Dictionary(current.filter {
            clientRecoveryPolicy.hasDisabledConnection($0)
        }.sorted { $0.pid < $1.pid }.map { ($0.bundleIdentifier, $0) },
            uniquingKeysWith: { first, _ in first })
        // A healthy read ends the probe's episode even if the same process
        // fails again before the independent check gets a chance to return.
        if let owner = reconnectingOwner, disabledDiscoveryOwners[owner.bundleIdentifier] != owner {
            clientRecoveryTask?.cancel()
        }
        // Incremental scans retain unqueried failures in the policy. Only a
        // cleared episode can re-enable automatic handoff after a refusal.
        if disabledDiscoveryOwners.isEmpty { automaticHandoffRefused = false }
    }

    var clientRecoveryBootIdentifier: String? {
        testingEnvironment?.clientRecoveryBootIdentifier ?? MenuBarClientRecovery.bootIdentifier
    }

    func clientRecoveryIsSafe(userInitiated: Bool) -> Bool {
        started && !stopping && !quitScheduled && !preparingToTerminate && !isUIPreview && !demoMode &&
            usesNativeVisibility && accessibilityGranted && hasCompletedSetup &&
            desktopSessionAvailable && !sessionResumePending && !nativeStartupRecoveryScheduled && !screenLayoutRecoveryScheduled &&
            !automaticPendingApplicationBusy && !isArranging && positionRecoveryMessage == nil &&
            (userInitiated || !settingsVisible)
    }

    func scheduleMenuBarClientRecoveryIfNeeded() {
        guard !disabledDiscoveryOwners.isEmpty, !automaticHandoffRefused, clientRecoveryTask == nil,
              let boot = clientRecoveryBootIdentifier,
              defaults.string(forKey: Self.clientRecoveryBootKey) != boot,
              let owner = clientRecoveryPolicy.nextAutomaticCandidate else { return }
        startMenuBarClientRecovery(owner: owner, userInitiated: false)
    }

    func clientRecoveryOwnerIsCurrent(_ owner: MenuBarClientRecoveryPolicy.Owner) -> Bool {
        if let testingEnvironment {
            return testingEnvironment.identities.values.contains {
                $0.pid == owner.pid && $0.bundleIdentifier == owner.bundleIdentifier &&
                    $0.launchTime == owner.launchTime
            }
        }
        guard let app = NSRunningApplication(processIdentifier: owner.pid), !app.isTerminated else { return false }
        return app.bundleIdentifier == owner.bundleIdentifier &&
            MenuBarProcessIdentity.launchTime(for: app) == owner.launchTime
    }

    func startMenuBarClientRecovery(owner: MenuBarClientRecoveryPolicy.Owner, userInitiated: Bool) {
        guard clientRecoveryTask == nil, clientRecoveryIsSafe(userInitiated: userInitiated),
              ensureDesktopSessionAvailable(), clientRecoveryOwnerIsCurrent(owner),
              disabledDiscoveryOwners[owner.bundleIdentifier] == owner else { return }
        let generation = desktopSessionGeneration
        reconnectingOwner = owner
        clientRecoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.clientRecoveryTask = nil
                self.reconnectingOwner = nil
            }
            let authorized: Bool
            if let testingEnvironment = self.testingEnvironment {
                authorized = await testingEnvironment.ownerTrustAllowsProbe(owner)
            } else {
                authorized = await self.access.ownerTrustAllowsProbe(owner)
            }
            guard !Task.isCancelled, generation == self.desktopSessionGeneration,
                  self.ensureDesktopSessionAvailable(),
                  self.clientRecoveryIsSafe(userInitiated: userInitiated),
                  self.clientRecoveryOwnerIsCurrent(owner) else { return }
            let confirmed: Bool
            if !authorized {
                confirmed = false
            } else if let testingEnvironment = self.testingEnvironment {
                confirmed = await testingEnvironment.probeFreshMenuBarClient?(owner) ?? false
            } else {
                confirmed = await MenuBarClientRecovery.freshClientSeesItem(owner)
            }
            guard !Task.isCancelled else { return }
            // A fresh client may simply have arrived after a login-time
            // permission transition. Reproduce the failure in this client
            // before spending the one-per-boot handoff.
            let check: MenuBarDeniedOwnerCheck
            if confirmed {
                guard generation == self.desktopSessionGeneration,
                      self.ensureDesktopSessionAvailable(),
                      self.clientRecoveryIsSafe(userInitiated: userInitiated),
                      self.clientRecoveryOwnerIsCurrent(owner) else { return }
                if let environment = self.testingEnvironment {
                    check = await environment.recheckDeniedOwner(owner)
                } else {
                    check = await self.access.recheckDeniedOwner(owner)
                }
            } else {
                check = .unconfirmed
            }
            guard !Task.isCancelled else { return }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                Self.scheduleQuitOnRunLoop {
                    defer { done.resume() }
                    self.finishMenuBarClientRecovery(owner: owner, userInitiated: userInitiated,
                        generation: generation, check: check)
                }
            }
        }
    }

    private func finishMenuBarClientRecovery(owner: MenuBarClientRecoveryPolicy.Owner,
                                             userInitiated: Bool, generation: Int, check: MenuBarDeniedOwnerCheck) {
        guard clientRecoveryTask?.isCancelled == false, generation == desktopSessionGeneration,
              ensureDesktopSessionAvailable(), clientRecoveryIsSafe(userInitiated: userInitiated),
              clientRecoveryOwnerIsCurrent(owner),
              disabledDiscoveryOwners[owner.bundleIdentifier] == owner,
              !snapshots.contains(where: { $0.bundleIdentifier == owner.bundleIdentifier }) else { return }
        guard check == .stillDenied else {
            clientRecoveryPolicy.markChecked(owner)
            if check == .readable {
                Self.diagnosticLogger.notice("menuBarClientRecovery rootReadable=true refreshRequested=true")
                // This discovery also covers the immediate read queued for
                // missing startup owners. Keep their per-process retries until
                // they are observed, and let later arrivals queue new work.
                if trayDiscoveryNeeded { trayDiscoveryNeeded = false }
                refreshMenuItems()
            } else if userInitiated {
                managementMessage = LocalizedMessage("尚未取得可见图标的独立确认，已保留选择并继续发现。")
            }
            return
        }
        guard userInitiated || clientRecoveryBootIdentifier.map({
            defaults.string(forKey: Self.clientRecoveryBootKey) != $0
        }) == true else { return }
        // A successful quit never returns. Reserve the one-per-boot budget
        // before handing off so a replacement client cannot restart again.
        let previousBoot = defaults.string(forKey: Self.clientRecoveryBootKey)
        if let boot = clientRecoveryBootIdentifier {
            defaults.set(boot, forKey: Self.clientRecoveryBootKey)
            guard defaults.synchronize() || userInitiated else {
                defaults.set(previousBoot, forKey: Self.clientRecoveryBootKey)
                automaticHandoffRefused = true
                return
            }
        }
        Self.diagnosticLogger.notice("menuBarClientRecovery relaunchRequested=true freshClientConfirmed=true automatic=\(!userInitiated)")
        var stale = false
        let stillValid = { [weak self] in
            guard let self, self.started, !self.stopping, self.isReconnectingMenuBarClient,
                  generation == self.desktopSessionGeneration,
                  self.testingEnvironment?.desktopSessionAvailable ?? self.desktopSessionMonitor.currentAvailability(),
                  self.accessibilityGranted,
                  userInitiated || !self.settingsVisible, !self.contextMenuVisible,
                  self.clientRecoveryOwnerIsCurrent(owner) else {
                stale = true
                return false
            }
            return true
        }
        guard onReconnectMenuBarClient?(settingsVisible, stillValid) == true else {
            defaults.set(previousBoot, forKey: Self.clientRecoveryBootKey)
            guard !stale else { return }
            // A failed process handoff affects every denied owner. Do not
            // launch one helper per icon. An explicit retry is still allowed.
            automaticHandoffRefused = true
            managementError = LocalizedMessage("读取连接需要重新建立；请正常退出并重新打开 Menu Tidy，已保存的选择会保留。")
            return
        }
    }
}
