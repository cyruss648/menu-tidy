import AppKit
import Combine
import MenuTidyCore
import SwiftUI

@MainActor
final class TrayPanelPresentation: ObservableObject {
    @Published private(set) var detailsRequestID: UUID?

    var showsErrorDetails: Bool {
        get { detailsRequestID != nil }
        set { detailsRequestID = newValue ? UUID() : nil }
    }

    func detailsBinding(hasError: Bool) -> Binding<Bool> {
        let request = detailsRequestID
        return Binding(get: {
            hasError && request != nil && self.detailsRequestID == request
        }, set: { [weak self] visible in
            // Only the tray button can open details. AppKit may report
            // dismissal during layout, even after a different request won.
            guard !visible, let request else { return }
            Task { @MainActor in
                guard let self, self.detailsRequestID == request else { return }
                self.showsErrorDetails = false
            }
        })
    }
}

/// An independent tray whose contents are available before optional image capture.
@MainActor
final class HiddenItemsPanelController: NSObject, NSWindowDelegate {
    private weak var model: MenuTidyModel?
    private var panel: IconPanel?
    private var localMonitor: Any?
    private var presentationToken: UUID?
    private var resizeTask: Task<Void, Never>?
    private var modelObservation: AnyCancellable?
    private var preferencesObservation: AnyCancellable?
    private var isSuspendedForNativePresentation = false
    private(set) var presentation = TrayPanelPresentation()
    private var applicationObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    func show(model: MenuTidyModel, anchor: CGRect?, clickPoint: NSPoint? = nil) {
        close()
        presentation = TrayPanelPresentation()
        self.model = model
        let screens = NSScreen.screens
        let fallbackIndex = NSScreen.main.flatMap { screens.firstIndex(of: $0) } ?? 0
        guard let placement = HiddenItemsPanelPlacement.resolve(screenFrames: screens.map(\.frame),
            clickPoint: clickPoint, anchor: anchor, fallbackScreenIndex: fallbackIndex) else { return }
        let screen = screens[placement.screenIndex]
        let token = UUID()
        presentationToken = token
        let width = min(TrayPanelLayout.width, screen.visibleFrame.width - 16)
        let maxGridHeight = min(TrayPanelLayout.maximumGridHeight, max(44, screen.visibleFrame.height - 160))
        let height = TrayPanelLayout.gridHeight(itemCount: model.panelItems.count, limit: maxGridHeight)
            + TrayPanelLayout.chromeHeight
        let panel = IconPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let preferences = AppPreferences.shared
        panel.title = preferences.localized("Menu Tidy · 托盘")
        panel.appearance = preferences.theme.nsAppearanceName.flatMap(NSAppearance.init(named:))
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        self.panel = panel
        let hostingView = NSHostingView(rootView: HiddenItemsPanelView(model: model, presentation: presentation,
            width: width, maximumGridHeight: maxGridHeight) { [weak self] height in
                self?.scheduleResize(height: height, token: token, screen: screen)
            })
        // The controller owns the window size. Keep ideal-size measurement,
        // but prevent hosting's automatic min/max bounds from resizing it.
        hostingView.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hostingView
        // Finish the first SwiftUI layout before exposing the window. The
        // estimate above cannot account for empty-state or operation messages.
        hostingView.layoutSubtreeIfNeeded()
        resize(height: hostingView.fittingSize.height, token: token, screen: screen)
        let midpoint = placement.anchorX ?? (screen.visibleFrame.maxX - width / 2)
        let x = max(screen.visibleFrame.minX + 8, min(midpoint - width / 2, screen.visibleFrame.maxX - width - 8))
        let menuHeight = max(28, screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        panel.setFrameOrigin(NSPoint(x: x, y: screen.frame.maxY - menuHeight - 8 - panel.frame.height))
        hostingView.layoutSubtreeIfNeeded()
        // Ideal-size invalidation alone does not guarantee a window layout
        // pass. Measure after published changes, once their new values exist.
        modelObservation = model.objectWillChange.sink { [weak self] _ in
            self?.scheduleResize(token: token, screen: screen)
        }
        preferencesObservation = preferences.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.presentationToken == token else { return }
                self.panel?.title = preferences.localized("Menu Tidy · 托盘")
                self.panel?.appearance = preferences.theme.nsAppearanceName.flatMap(NSAppearance.init(named:))
                self.scheduleResize(token: token, screen: screen)
            }
        }
        panel.makeKeyAndOrderFront(nil)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                if event.keyCode == 53, self?.presentationToken == token {
                    // Let the popover consume Escape before closing its tray.
                    if self?.presentation.showsErrorDetails == true { return false }
                    self?.model?.closeIconPanel()
                    return true
                }
                return false
            }
            return consumed ? nil : event
        }
        applicationObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismissForFocusChange(token: token) }
            })
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.dismissForFocusChange(token: token) }
                })
        }
    }

    func contains(_ point: NSPoint) -> Bool {
        // The popover owns outside-click dismissal while it is open. Treat it
        // as tray interaction so idle collapse cannot remove readable details.
        panel?.isVisible == true && (presentation.showsErrorDetails || panel?.frame.contains(point) == true)
    }

    /// Keep this presentation's view and local state while removing its window
    /// from native hit testing. The returned token cannot restore a newer tray.
    @discardableResult
    func suspendForNativePresentation() -> UUID? {
        guard let panel, let token = presentationToken else { return nil }
        isSuspendedForNativePresentation = true
        panel.orderOut(nil)
        return token
    }

    func restoreAfterNativePresentationFailure(token: UUID) {
        guard presentationToken == token, isSuspendedForNativePresentation,
              let panel else { return }
        isSuspendedForNativePresentation = false
        panel.makeKeyAndOrderFront(nil)
    }

    private func scheduleResize(height: CGFloat, token: UUID, screen: NSScreen) {
        guard presentationToken == token, height.isFinite, height > 0 else { return }
        scheduleResize(token: token, screen: screen)
    }

    private func scheduleResize(token: UUID, screen: NSScreen) {
        guard presentationToken == token else { return }
        // Geometry preferences can emit zero while being installed, and
        // resizing a window inside a SwiftUI layout can start another layout.
        // Apply only the latest valid measurement on the next main-actor turn.
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            guard !Task.isCancelled, let self, self.presentationToken == token,
                  let content = self.panel?.contentView else { return }
            content.layoutSubtreeIfNeeded()
            self.resize(height: content.fittingSize.height, token: token, screen: screen)
        }
    }

    private func resize(height: CGFloat, token: UUID, screen: NSScreen) {
        guard presentationToken == token, let panel, height.isFinite, height > 0 else { return }
        let height = min(max(height.rounded(.up), 90), screen.visibleFrame.height - 16)
        guard abs(panel.frame.height - height) > 0.5 else { return }
        var frame = panel.frame
        frame.origin.y = max(screen.visibleFrame.minY + 8, frame.maxY - height)
        frame.size.height = height
        panel.setFrame(frame, display: true)
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    private func dismissForFocusChange(token: UUID) {
        guard presentationToken == token else { return }
        // Native menus can change focus while an activation is being verified.
        // The model decides when that presentation is safe to dismiss.
        model?.dismissIconPanelForFocusChange()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !isSuspendedForNativePresentation, !presentation.showsErrorDetails,
              let window = notification.object as? NSWindow, window === panel,
              let token = presentationToken else { return }
        dismissForFocusChange(token: token)
    }

    func close() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        applicationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        applicationObservers.removeAll()
        workspaceObservers.removeAll()
        modelObservation?.cancel()
        modelObservation = nil
        preferencesObservation?.cancel()
        preferencesObservation = nil
        resizeTask?.cancel()
        resizeTask = nil
        presentationToken = nil
        isSuspendedForNativePresentation = false
        if presentation.showsErrorDetails { presentation.showsErrorDetails = false }
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

private enum TrayPanelLayout {
    static let columns = 6
    static let cellSize: CGFloat = 44
    static let spacing: CGFloat = 6
    static let chromeHeight: CGFloat = 61
    static let width = CGFloat(columns) * cellSize + CGFloat(columns - 1) * spacing + 24
    static let maximumGridHeight = cellSize * 4 + spacing * 3

    static func gridHeight(itemCount: Int, limit: CGFloat) -> CGFloat {
        let rows = max(1, (itemCount + columns - 1) / columns)
        return min(CGFloat(rows) * cellSize + CGFloat(rows - 1) * spacing, limit)
    }
}

private final class IconPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct TrayPanelHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private enum TrayPanelAction: Equatable {
    case activation
    case application
    case nativeActivation
    case placement
}

private struct TrayPanelError {
    let itemID: String?
    let message: String
    let retryAction: TrayPanelAction?
}

private struct HiddenItemsPanelView: View {
    @ObservedObject var model: MenuTidyModel
    @ObservedObject var presentation: TrayPanelPresentation
    let width: CGFloat
    let maximumGridHeight: CGFloat
    let onHeightChange: (CGFloat) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var preferences = AppPreferences.shared
    private func copy(_ key: LocalizedMessage) -> String { preferences.localized(key) }
    private func format(_ key: StaticString, _ arguments: CVarArg...) -> String { preferences.localizedFormat(key, arguments: arguments) }
    @State private var hoveredItemID: String?
    @State private var lastInteractedItemID: String?
    @State private var lastInteraction: TrayPanelAction?

    private var surface: Color {
        MenuTidyPalette.card(for: colorScheme)
    }

    private var displayedError: TrayPanelError? {
        if let id = lastInteractedItemID {
            // Pending placement may have removed its tile optimistically.
            // Keep the operation's result tied to its identity and action.
            if model.trayPlacementIsPending(id: id) { return nil }
            if model.trayPlacementNeedsIdentification(id: id), let message = model.trayPlacementMessage(id: id).map(copy) {
                return TrayPanelError(itemID: id, message: message, retryAction: .placement)
            }
            if lastInteraction == .placement, let message = model.trayPlacementMessage(id: id).map(copy) {
                return TrayPanelError(itemID: id, message: message, retryAction: .placement)
            }
            if let lastInteraction, lastInteraction != .placement,
               let message = model.trayItemErrors[id].map(copy) ?? model.panelActivationError.map(copy) {
                return TrayPanelError(itemID: id, message: message, retryAction: lastInteraction)
            }
        }
        for item in model.panelItems {
            if model.trayPlacementNeedsIdentification(id: item.id),
               !model.trayPlacementIsPending(id: item.id), let message = model.trayPlacementMessage(id: item.id).map(copy) {
                return TrayPanelError(itemID: item.id, message: message, retryAction: .placement)
            }
            if let message = model.trayItemErrors[item.id].map(copy) {
                return TrayPanelError(itemID: item.id, message: message, retryAction: .activation)
            }
            if !model.trayPlacementIsPending(id: item.id),
               let message = model.trayPlacementMessage(id: item.id).map(copy) {
                return TrayPanelError(itemID: item.id, message: message, retryAction: .placement)
            }
        }
        if let message = model.panelError.map(copy) {
            return TrayPanelError(itemID: nil, message: message, retryAction: nil)
        }
        return nil
    }

    var body: some View {
        // Dismissal and a second request can coalesce into one render.
        // A Boolean task ID would miss the second invalid request.
        let invalidRequest = presentation.showsErrorDetails && displayedError == nil
            ? presentation.detailsRequestID : nil
        VStack(alignment: .leading, spacing: 8) {
            if model.panelItems.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                    Text(model.isRefreshing ? copy("正在读取菜单栏图标…") : copy("托盘中还没有图标"))
                        .font(.system(size: 12, weight: .medium))
                    Text(copy("在设置中选择要收进托盘的图标。"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .opacity(model.isRefreshing ? 0 : 1)
                        .accessibilityHidden(model.isRefreshing)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            } else {
                iconGrid
            }
            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                .frame(height: 1)
                .accessibilityHidden(true)
            footer
        }
        .padding(12)
        .frame(width: width, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12), lineWidth: 1))
        .background(GeometryReader { geometry in
            Color.clear.preference(key: TrayPanelHeightKey.self, value: geometry.size.height)
        })
        .onPreferenceChange(TrayPanelHeightKey.self, perform: onHeightChange)
        .task(id: invalidRequest) {
            guard let invalidRequest else { return }
            await Task.yield()
            guard !Task.isCancelled, presentation.detailsRequestID == invalidRequest, displayedError == nil else { return }
            presentation.showsErrorDetails = false
        }
        .tint(MenuTidyPalette.accent(for: colorScheme))
        .environment(\.locale, preferences.locale)
        .preferredColorScheme(preferences.resolvedColorScheme)
    }

    private var iconGrid: some View {
        let totalRows = (model.panelItems.count + TrayPanelLayout.columns - 1) / TrayPanelLayout.columns
        let totalHeight = CGFloat(totalRows) * TrayPanelLayout.cellSize
            + CGFloat(max(0, totalRows - 1)) * TrayPanelLayout.spacing
        return ScrollView(.vertical, showsIndicators: totalHeight > maximumGridHeight) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(TrayPanelLayout.cellSize),
                spacing: TrayPanelLayout.spacing), count: TrayPanelLayout.columns),
                alignment: .leading, spacing: TrayPanelLayout.spacing) {
                ForEach(model.panelItems, id: \.presentationID) { item in
                    HiddenPanelIconButton(name: item.name, applicationIcon: item.icon,
                        menuBarImage: model.panelImages[item.id],
                        isWorking: model.activePanelItemID == item.id || model.pendingPanelItemID == item.id || model.trayPlacementIsPending(id: item.id),
                        hasError: model.trayItemErrors[item.id] != nil ||
                            (!model.trayPlacementIsPending(id: item.id) && model.trayPlacementMessage(id: item.id) != nil),
                        isDisabled: model.panelItemActionsDisabled,
                        placementMessage: model.trayPlacementMessage(id: item.id).map(copy),
                        onHover: { hoveredItemID = $0 ? item.id : (hoveredItemID == item.id ? nil : hoveredItemID) }) {
                            openItem(id: item.id)
                        }
                        .contextMenu {
                            Button(copy(model.panelPrimaryActionTitle(id: item.id))) { openItem(id: item.id) }
                                .disabled(model.panelItemActionsDisabled)
                            if model.canOpenPanelApplication(id: item.id) {
                                if copy(model.panelPrimaryActionTitle(id: item.id)) != copy("打开应用") {
                                    Button(copy("打开应用")) { openItem(id: item.id, action: .application) }
                                        .disabled(model.panelItemActionsDisabled)
                                }
                                Button(copy("尝试原生图标操作")) { openItem(id: item.id, action: .nativeActivation) }
                                    .disabled(model.panelItemActionsDisabled)
                            }
                            Divider()
                            Button(copy("常驻菜单栏")) {
                                lastInteractedItemID = item.id
                                lastInteraction = .placement
                                model.requestTrayPlacement(id: item.id, inTray: false)
                            }
                            .disabled(model.panelInteractionBusy)
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: TrayPanelLayout.gridHeight(itemCount: model.panelItems.count, limit: maximumGridHeight))
    }

    private func openItem(id: String, action: TrayPanelAction = .activation) {
        lastInteractedItemID = id
        lastInteraction = action
        switch action {
        case .application: model.openPanelApplication(id: id)
        case .nativeActivation: model.activatePanelItem(id: id, useNativeAction: true)
        case .activation: model.activatePanelItem(id: id)
        case .placement: model.retryTrayPlacement(id: id)
        }
    }

    private func errorNotice(_ error: TrayPanelError) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                if let id = error.itemID, let item = model.items.first(where: { $0.id == id }) {
                    Text(item.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                }
                Text(error.message)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            if let id = error.itemID, let action = error.retryAction {
                Button(action == .placement ? copy(model.trayPlacementRetryTitle(id: id)) : copy("重试")) {
                    presentation.showsErrorDetails = false
                    switch action {
                    case .placement:
                        lastInteractedItemID = id
                        lastInteraction = .placement
                        model.retryTrayPlacement(id: id)
                    case .activation, .application, .nativeActivation:
                        openItem(id: id, action: action)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .disabled(model.panelInteractionBusy)
                .accessibilityLabel(copy("重试此图标的操作"))
            }
        }
        .font(.system(size: 11))
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(colorScheme == .dark ? 0.10 : 0.07),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .help(error.message)
    }

    private var footerProgress: String? {
        if let progress = model.panelRecoveryProgress { return copy(progress) }
        if let id = lastInteractedItemID, model.trayPlacementIsPending(id: id) {
            return model.trayPlacementMessage(id: id).map(copy) ?? copy("正在调整图标位置…")
        }
        return nil
    }

    private var footer: some View {
        let error = displayedError
        let progress = footerProgress
        return DeferredActivity(isActive: progress != nil) { showsActivity in
            HStack(spacing: 8) {
                Text(error?.message ?? (showsActivity ? progress : nil) ??
                    hoveredItemID.flatMap { id in model.panelItems.first(where: { $0.id == id })?.name }
                    ?? format("%lld 个图标", Int64(model.panelItems.count)))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(error == nil ? Color.secondary : .orange)
                    .help(error?.message ?? progress ?? "")
                Spacer(minLength: 4)
                ZStack {
                    // Keep the popover's anchor alive when an error clears.
                    // Removing a presented anchor would mutate its binding
                    // during SwiftUI's layout update.
                    Button { presentation.showsErrorDetails.toggle() } label: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copy("查看完整原因"))
                    .accessibilityIdentifier("tray.errorDetails")
                    .disabled(error == nil)
                    .opacity(error == nil ? 0 : 1)
                    .accessibilityHidden(error == nil)
                    .popover(isPresented: presentation.detailsBinding(hasError: error != nil)) {
                        ScrollView {
                            if let error = displayedError {
                                errorNotice(error).padding(12)
                            }
                        }
                        .frame(width: 320, height: 220)
                    }
                    ActivityIndicator(isVisible: error == nil && showsActivity, label: copy("操作进行中"))
                        .allowsHitTesting(false)
                }
                .frame(width: 16, height: 16)
                Text(copy("Esc 收起"))
                    .fixedSize()
                    .accessibilityHidden(true)
                Button { model.openTraySettings() } label: {
                    Image(systemName: "gearshape")
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(copy("托盘设置"))
                .accessibilityLabel(copy("托盘设置"))
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(height: 20)
        }
    }
}

private struct HiddenPanelIconButton: View {
    let name: String
    let applicationIcon: NSImage?
    let menuBarImage: NSImage?
    let isWorking: Bool
    let hasError: Bool
    let isDisabled: Bool
    let placementMessage: String?
    let onHover: (Bool) -> Void
    let action: () -> Void
    @State private var isHovered = false
    @ObservedObject private var preferences = AppPreferences.shared

    private var displayedImage: NSImage? { applicationIcon ?? menuBarImage }

    private var help: String {
        let source = applicationIcon != nil ? preferences.localized("应用图标") : (menuBarImage != nil ? preferences.localized("菜单栏快照") : preferences.localized("名称标识"))
        return preferences.localizedFormat("%@ · %@\n%@", name, source, placementMessage ?? preferences.localized("点击打开菜单，右键可设为常驻菜单栏"))
    }

    var body: some View {
        Button(action: action) {
            DeferredActivity(isActive: isWorking) { showsActivity in
                ZStack {
                    Group {
                        if let displayedImage {
                            Image(nsImage: displayedImage)
                                .renderingMode(displayedImage.isTemplate ? .template : .original)
                                .resizable()
                                .scaledToFit()
                                .foregroundStyle(.primary)
                        } else {
                            Group {
                                let initial = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
                                if initial.isEmpty {
                                    Image(systemName: "app.fill")
                                } else {
                                    Text(initial.uppercased())
                                }
                            }
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 26, height: 26)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .frame(width: displayedImage == nil ? 26 : 22, height: displayedImage == nil ? 26 : 22)
                    .opacity(showsActivity ? 0.22 : 1)
                    ActivityIndicator(isVisible: showsActivity,
                                      label: preferences.localizedFormat("正在处理 %@", name))
                }
                .frame(width: TrayPanelLayout.cellSize, height: TrayPanelLayout.cellSize)
                .background(Color.primary.opacity(isHovered ? 0.07 : 0),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if hasError, !isWorking {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                            .padding(3)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0; onHover($0) }
        .help(help)
        .accessibilityLabel(name)
        .accessibilityValue(isWorking ? AppPreferences.shared.localized("正在处理") : (hasError ? AppPreferences.shared.localized("上次操作未完成，可重试") : AppPreferences.shared.localized("托盘图标")))
    }
}
