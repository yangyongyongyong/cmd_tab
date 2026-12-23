import Cocoa
import Combine
import os

private let switchLog = Logger(subsystem: "com.luca.cmdtab", category: "Switcher")

/// 切换会话核心控制器，协调 EventTapManager、MRUTracker、WindowService 与 SwitcherPanelController。
final class SwitcherController: ObservableObject, EventTapDelegate, SwitcherPanelDelegate {
    static let shared = SwitcherController()

    private let displayDelay: TimeInterval = 0.3
    private let panelController = SwitcherPanelController()
    private let settings = AppSettings.shared

    @Published private(set) var tapMode: EventTapManager.TapMode = .disabled
    @Published private(set) var accessibilityTrusted: Bool = AXIsProcessTrusted()
    @Published private(set) var secureInputActive: Bool = false
    @Published private(set) var connectedScreens: [ConnectedScreenInfo] = []
    @Published private(set) var detectedDockScreenName: String = ""

    private var active = false
    private var commandSession = false
    private var switchKeyReleased = false
    private var lastSwitchEventAt: TimeInterval = 0
    private var activeScreen: NSScreen?
    private var candidates: [SwitcherCandidate] = []
    private var candidatesIncludeMinimized = false
    private var screenGroups: [ScreenGroup]?
    private var selectedIndex: Int = 0
    private var visibleStartIndex: Int = 0
    private var visibleEndIndex: Int = -1

    private var displayTimer: Timer?
    private var releaseWatcherTimer: Timer?
    private var statusPollTimer: Timer?
    private var iconWarmupTimer: Timer?
    private var screenChangeObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    var isSwitcherSessionActive: Bool {
        return active
    }

    var isSwitcherOverlayVisible: Bool {
        return panelController.isAnyOverlayVisible
    }

    private init() {
        panelController.delegate = self
        EventTapManager.shared.delegate = self
    }

    /// 启动核心服务：绑定配置开关、开启 MRU 与新 App 屏幕安置监听、同步 CGEventTap 与状态轮询。
    func start() {
        MRUTracker.shared.start()
        NewAppPlacementService.shared.start()
        refreshScreenListAndDock()

        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshScreenListAndDock()
        }

        settings.$newAppScreenMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                guard let self = self else { return }
                if mode == .fixedScreen && self.settings.newAppTargetScreenKey.isEmpty,
                   let first = self.connectedScreens.first {
                    self.settings.newAppTargetScreenKey = first.key
                    self.settings.newAppTargetScreenName = first.name
                }
                self.refreshScreenListAndDock()
            }
            .store(in: &cancellables)

        settings.$serviceEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                self?.applyServiceEnabled(enabled)
            }
            .store(in: &cancellables)

        applyServiceEnabled(settings.serviceEnabled)

        iconWarmupTimer?.invalidate()
        iconWarmupTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { _ in
            WindowService.shared.warmupIconsInBackground()
        }

        statusPollTimer?.invalidate()
        statusPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refreshRuntimeStatus()
        }
    }

    /// 停止全部后台服务并还原系统原生按键行为。
    func stop() {
        if let observer = screenChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            screenChangeObserver = nil
        }
        statusPollTimer?.invalidate()
        statusPollTimer = nil
        iconWarmupTimer?.invalidate()
        iconWarmupTimer = nil
        dismissSession()
        EventTapManager.shared.stop()
        NewAppPlacementService.shared.stop()
        MRUTracker.shared.stop()
    }

    /// 刷新权限、Secure Input 与 EventTap 实际运行状态（若新授予了权限则自动恢复开启）。
    func refreshRuntimeStatus() {
        let trusted = WindowService.shared.isAccessibilityTrusted(prompt: false)
        let wasTrusted = accessibilityTrusted
        accessibilityTrusted = trusted
        secureInputActive = EventTapManager.shared.isSecureInputEnabled

        if trusted && !wasTrusted {
            MRUTracker.shared.refreshObserversAndInitialFocus()
        }
        refreshScreenListAndDock()

        if settings.serviceEnabled {
            if trusted && !EventTapManager.shared.isTapEnabled {
                tapMode = EventTapManager.shared.syncWithServiceEnabled(true)
            } else if !trusted {
                tapMode = .missingPermission
            } else {
                tapMode = EventTapManager.shared.currentMode
            }
        } else {
            tapMode = .disabled
        }
    }

    /// 刷新已连接显示器清单及当前检测到的 Dock 所在屏幕名称。
    func refreshScreenListAndDock() {
        let screens = ScreenLayout.connectedScreenInfos()
        if connectedScreens != screens {
            connectedScreens = screens
        }

        let dockName = ScreenLayout.dockScreen()?.localizedName ?? "未检测到"
        if detectedDockScreenName != dockName {
            detectedDockScreenName = dockName
        }

        if !settings.newAppTargetScreenKey.isEmpty,
           let matched = screens.first(where: { $0.key == settings.newAppTargetScreenKey }),
           settings.newAppTargetScreenName != matched.name {
            settings.newAppTargetScreenName = matched.name
        }
    }

    /// 根据服务开关同步底层拦截器与当前悬浮层状态。
    private func applyServiceEnabled(_ enabled: Bool) {
        if !enabled {
            dismissSession()
        }
        accessibilityTrusted = WindowService.shared.isAccessibilityTrusted(prompt: false)
        tapMode = EventTapManager.shared.syncWithServiceEnabled(enabled)
        switchLog.notice("applyServiceEnabled(\(enabled)) -> tapMode=\(self.tapMode.rawValue, privacy: .public), trusted=\(self.accessibilityTrusted)")
    }

    // MARK: - 切换状态机

    /// 触发一次正向或反向切换（由 Cmd+Tab / Cmd+Shift+Tab 调用）。
    func triggerSwitch(reverse: Bool) {
        guard settings.serviceEnabled else { return }

        lastSwitchEventAt = Date.timeIntervalSinceReferenceDate
        switchKeyReleased = false

        if active {
            selectedIndex = nextIndex(current: selectedIndex, count: candidates.count, reverse: reverse)
            requestPanelUpdate(immediate: false)
            return
        }

        guard let screen = MRUTracker.shared.currentScreen(preferMouseScreen: settings.preferMouseScreen) else {
            return
        }

        let focused = WindowService.shared.focusedWindow()
        MRUTracker.shared.recordWindowFocus(focused)

        // 秒切快速路径：先仅用可见窗口构建候选，仅当开启“显示最小化窗口”且可见窗口为空时才加载最小化窗口。
        var initialCandidates = MRUTracker.shared.appCandidatesOnScreen(
            screen,
            expandWindows: true,
            includeMinimized: false
        )
        var includedMin = false
        if initialCandidates.isEmpty && settings.showMinimizedWindows {
            initialCandidates = MRUTracker.shared.appCandidatesOnScreen(
                screen,
                expandWindows: true,
                includeMinimized: true
            )
            includedMin = true
        }
        guard !initialCandidates.isEmpty else {
            return
        }

        active = true
        activeScreen = screen
        candidates = initialCandidates
        candidatesIncludeMinimized = includedMin
        screenGroups = nil
        commandSession = true

        let targetScreenKey = ScreenLayout.screenKey(for: screen)
        let focusedOnTargetScreen = (focused != nil && focused?.screenKey == targetScreenKey)

        var focusedIndex = 0
        if focusedOnTargetScreen {
            if let focusedID = focused?.windowID {
                if let hit = candidates.firstIndex(where: { $0.window.windowID == focusedID }) {
                    focusedIndex = hit
                } else if let focusedApp = focused?.appKey,
                          let hitApp = candidates.firstIndex(where: { $0.key == focusedApp }) {
                    focusedIndex = hitApp
                }
            } else if let focusedApp = focused?.appKey,
                      let hitApp = candidates.firstIndex(where: { $0.key == focusedApp }) {
                focusedIndex = hitApp
            }
            selectedIndex = nextIndex(current: focusedIndex, count: candidates.count, reverse: reverse)
        } else {
            // 若焦点窗口在另一块屏（例如鼠标仅滑到目标屏未点击），直接选中目标屏首个最近窗口，避免跳过首位 App。
            selectedIndex = reverse ? max(0, candidates.count - 1) : 0
        }
        switchLog.notice("triggerSwitch: candidates=\(self.candidates.count), focusedIndex=\(focusedIndex), selectedIndex=\(self.selectedIndex)")
        startReleaseWatcher()
        requestPanelUpdate(immediate: false)
    }

    /// 确认选中当前候选并切换窗口焦点。
    func finishSwitcher() {
        guard active else { return }
        let target: SwitcherCandidate? = (selectedIndex >= 0 && selectedIndex < candidates.count)
            ? candidates[selectedIndex]
            : nil
        confirmCandidate(target)
    }

    /// 取消切换并清理全部浮层。
    func cancelSwitcher() {
        guard active || panelController.isAnyOverlayVisible else { return }
        dismissSession()
    }

    /// 完成指定候选的窗口激活与自动铺满。
    private func confirmCandidate(_ candidate: SwitcherCandidate?) {
        dismissSession()
        guard let candidate = candidate else { return }
        switchLog.notice("confirmCandidate: app=\(candidate.appName, privacy: .public), wid=\(candidate.window.windowID)")
        WindowService.shared.focusWindow(candidate.window, maximize: settings.maximizeWindowOnSwitch)
        MRUTracker.shared.recordWindowFocus(candidate.window)
    }

    /// 清理当前会话状态与浮层。
    private func dismissSession() {
        displayTimer?.invalidate()
        displayTimer = nil
        releaseWatcherTimer?.invalidate()
        releaseWatcherTimer = nil
        active = false
        commandSession = false
        switchKeyReleased = false
        candidates = []
        candidatesIncludeMinimized = false
        screenGroups = nil
        activeScreen = nil
        visibleStartIndex = 0
        visibleEndIndex = -1
        panelController.dismissAllOverlays()
    }

    /// 请求更新悬浮面板：若已到 0.3s 或面板已显示则立即绘制，否则开启延迟定时器（支持秒切无闪烁）。
    private func requestPanelUpdate(immediate: Bool) {
        guard active else { return }

        if immediate || panelController.isPanelVisible {
            drawPanelNow()
            return
        }

        if displayTimer != nil {
            return
        }

        displayTimer = Timer.scheduledTimer(withTimeInterval: displayDelay, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.displayTimer = nil
            if self.active && !self.panelController.isPanelVisible && self.panelController.dragState == nil && EventTapManager.isCommandCurrentlyDown() {
                self.drawPanelNow()
            }
        }
    }

    /// 若开启“显示最小化窗口”且当前面板尚未纳入最小化窗口，则在真正绘制面板前补齐。
    private func ensureMinimizedCandidatesIfNeeded() {
        guard active,
              let screen = activeScreen,
              !candidatesIncludeMinimized,
              settings.showMinimizedWindows else {
            return
        }

        let selectedWindowID = (selectedIndex >= 0 && selectedIndex < candidates.count)
            ? candidates[selectedIndex].window.windowID
            : nil

        let updated = MRUTracker.shared.appCandidatesOnScreen(
            screen,
            expandWindows: true,
            includeMinimized: true
        )
        guard !updated.isEmpty else { return }

        candidates = updated
        candidatesIncludeMinimized = true
        screenGroups = nil

        if let wid = selectedWindowID, let hit = updated.firstIndex(where: { $0.window.windowID == wid }) {
            selectedIndex = hit
        } else {
            selectedIndex = min(max(0, selectedIndex), updated.count - 1)
        }
    }

    /// 实际绘制或重绘悬浮面板。
    private func drawPanelNow() {
        displayTimer?.invalidate()
        displayTimer = nil
        ensureMinimizedCandidatesIfNeeded()

        guard active, let screen = activeScreen, !candidates.isEmpty else {
            return
        }

        if screenGroups == nil || screenGroups?.isEmpty == true {
            screenGroups = MRUTracker.shared.buildScreenGroups(
                activeScreen: screen,
                currentCandidates: candidates,
                includeMinimized: settings.showMinimizedWindows
            )
        }

        guard let groups = screenGroups, !groups.isEmpty else { return }

        let (vStart, vEnd) = panelController.showOrUpdate(
            activeScreen: screen,
            groups: groups,
            selectedIndex: selectedIndex,
            maximizeWindowOnSwitch: settings.maximizeWindowOnSwitch,
            showMinimizedWindows: settings.showMinimizedWindows
        )
        visibleStartIndex = vStart
        visibleEndIndex = vEnd
    }

    /// 重建候选列表（用于按 I 切换最小化显示时实时刷新面板）。
    private func refreshSwitcherCandidates() {
        guard active, let screen = activeScreen else { return }

        let selectedWindowID = (selectedIndex >= 0 && selectedIndex < candidates.count)
            ? candidates[selectedIndex].window.windowID
            : nil

        let updated = MRUTracker.shared.appCandidatesOnScreen(
            screen,
            expandWindows: true,
            includeMinimized: settings.showMinimizedWindows
        )
        guard !updated.isEmpty else {
            dismissSession()
            return
        }

        candidates = updated
        candidatesIncludeMinimized = settings.showMinimizedWindows
        screenGroups = MRUTracker.shared.buildScreenGroups(
            activeScreen: screen,
            currentCandidates: updated,
            includeMinimized: settings.showMinimizedWindows
        )

        if let wid = selectedWindowID, let hit = updated.firstIndex(where: { $0.window.windowID == wid }) {
            selectedIndex = hit
        } else {
            selectedIndex = min(max(0, selectedIndex), updated.count - 1)
        }
        drawPanelNow()
    }

    /// 仅在切换会话期间运行的 0.12s 释放看门狗，防止极端情况下 Cmd 释放事件丢失导致面板残留。
    private func startReleaseWatcher() {
        releaseWatcherTimer?.invalidate()
        releaseWatcherTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let mouseDown = EventTapManager.isAnyMouseButtonDown()
            if self.panelController.dragState != nil && !mouseDown {
                if self.panelController.finishAppDrag() {
                    return
                }
            }

            if !self.active {
                if self.panelController.isAnyOverlayVisible && !self.panelController.isMenuVisible {
                    self.dismissSession()
                } else if !self.panelController.isAnyOverlayVisible {
                    self.releaseWatcherTimer?.invalidate()
                    self.releaseWatcherTimer = nil
                }
                return
            }

            if mouseDown || self.panelController.dragState != nil {
                return
            }

            let elapsed = Date.timeIntervalSinceReferenceDate - self.lastSwitchEventAt
            let cmdDown = EventTapManager.isCommandCurrentlyDown()

            if !cmdDown && !self.commandSession && !self.switchKeyReleased && elapsed > 0.5 {
                self.dismissSession()
                return
            }

            if !cmdDown && (self.commandSession || self.switchKeyReleased || elapsed > 0.2) {
                self.finishSwitcher()
            }
        }
    }

    /// 计算循环后的下一个候选索引（0-based）。
    private func nextIndex(current: Int, count: Int, reverse: Bool) -> Int {
        guard count > 0 else { return 0 }
        if reverse {
            return (current - 1 + count) % count
        }
        return (current + 1) % count
    }

    // MARK: - EventTapDelegate

    func eventTapDidTriggerSwitch(reverse: Bool) {
        triggerSwitch(reverse: reverse)
    }

    func eventTapDidReleaseSwitchKey() {
        switchKeyReleased = true
        if active && commandSession && !EventTapManager.isCommandCurrentlyDown() {
            finishSwitcher()
        }
    }

    func eventTapDidReleaseCommand() {
        if active && commandSession && panelController.dragState == nil {
            finishSwitcher()
        }
    }

    func eventTapDidPressEscape() {
        cancelSwitcher()
    }

    func eventTapDidPressReturn() {
        finishSwitcher()
    }

    func eventTapDidPressDigit(_ digit: Int) {
        guard active, digit >= 1, digit <= 9 else { return }
        let idx = visibleStartIndex + (digit - 1)
        if idx >= 0 && idx <= visibleEndIndex && idx < candidates.count {
            selectedIndex = idx
            finishSwitcher()
        }
    }

    func eventTapDidPressToggleMaximize() {
        panelDidToggleMaximize()
    }

    func eventTapDidPressToggleMinimized() {
        panelDidToggleMinimized()
    }

    func eventTapDidPressArrow(up: Bool) {
        guard active else { return }
        selectedIndex = nextIndex(current: selectedIndex, count: candidates.count, reverse: up)
        requestPanelUpdate(immediate: true)
    }

    // MARK: - SwitcherPanelDelegate

    func panelDidSelectCandidate(at index: Int, isCurrentGroup: Bool, candidate: SwitcherCandidate) {
        guard active, isCurrentGroup, index >= 0, index < candidates.count else { return }
        if selectedIndex != index {
            selectedIndex = index
            drawPanelNow()
        }
    }

    func panelDidConfirmCandidate(_ candidate: SwitcherCandidate, index: Int?, isCurrentGroup: Bool) {
        if isCurrentGroup, let idx = index, idx >= 0, idx < candidates.count {
            selectedIndex = idx
        }
        confirmCandidate(candidate)
    }

    func panelDidToggleMaximize() {
        settings.maximizeWindowOnSwitch.toggle()
        panelController.showToast(
            settings.maximizeWindowOnSwitch ? "自动铺满已开启" : "自动铺满已关闭",
            on: activeScreen
        )
        if active && panelController.isPanelVisible {
            drawPanelNow()
        }
    }

    func panelDidToggleMinimized() {
        settings.showMinimizedWindows.toggle()
        panelController.showToast(
            settings.showMinimizedWindows ? "显示最小化窗口已开启" : "显示最小化窗口已关闭",
            on: activeScreen
        )
        refreshSwitcherCandidates()
    }

    func panelDidRequestAppAction(_ candidate: SwitcherCandidate, action: AppManagementAction) {
        let screen = activeScreen
        dismissSession()
        if let toast = WindowService.shared.performAppAction(candidate, action: action) {
            panelController.showToast(toast, on: screen)
        }
    }

    func panelDidMoveCandidate(_ candidate: SwitcherCandidate, to targetScreen: NSScreen) {
        let name = candidate.name.isEmpty ? "窗口" : candidate.name
        dismissSession()
        WindowService.shared.moveWindow(candidate.window, to: targetScreen, maximize: settings.maximizeWindowOnSwitch)
        MRUTracker.shared.recordWindowFocus(candidate.window)
        panelController.showToast("移动 \(name)", on: targetScreen)
    }

    func panelDidCancelDragRestoreSession() {
        commandSession = true
        switchKeyReleased = false
        lastSwitchEventAt = Date.timeIntervalSinceReferenceDate
        drawPanelNow()
    }

    func panelDidOpenAppActionMenu() {
        displayTimer?.invalidate()
        displayTimer = nil
        active = false
        commandSession = false
        switchKeyReleased = false
    }

    func panelDidClickOutsideMenu() {
        dismissSession()
    }
}
