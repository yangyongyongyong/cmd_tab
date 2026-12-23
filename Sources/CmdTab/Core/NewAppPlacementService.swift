import Cocoa
import ApplicationServices

/// 新打开 App 窗口默认屏幕安置会话状态。
private struct PendingPlacementSession {
    let targetScreenKey: String?
    var deadline: Date
    var firstLargePlaced: Bool
}

/// 负责在打开新 App（或从无窗口状态重新打开）时，自动将首波标准窗口安置到指定屏幕或 Dock 所在屏幕。
final class NewAppPlacementService {
    static let shared = NewAppPlacementService()

    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private var started = false
    private var knownWindowIDs = Set<CGWindowID>()
    private var handledWindowIDs = Set<CGWindowID>()
    private var pendingByPID: [pid_t: PendingPlacementSession] = [:]
    private var scheduledProbePIDs = Set<pid_t>()

    private init() {}

    /// 启动服务并建立初始已有窗口基线，避免误移动启动前已存在的窗口。
    func start() {
        guard !started else { return }
        started = true
        knownWindowIDs = WindowService.shared.allCurrentLayer0WindowIDs()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            WindowService.shared.refreshAXCacheForAllRegularApps(includeAllRunning: true)
            let running = NSWorkspace.shared.runningApplications
            var extraIDs: [CGWindowID] = []
            for app in running where app.activationPolicy == .regular && app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                let wins = WindowService.shared.liveStandardWindows(for: app.processIdentifier)
                extraIDs.append(contentsOf: wins.map { $0.windowID })
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                for wid in extraIDs {
                    self.knownWindowIDs.insert(wid)
                }
            }
        }
    }

    /// 停止服务并清理临时会话状态。
    func stop() {
        started = false
        pendingByPID.removeAll()
        scheduledProbePIDs.removeAll()
    }

    /// 记录已知窗口 ID（由 MRUTracker 在焦点变更或刷新时同步调用）。
    func markKnownWindowID(_ windowID: CGWindowID) {
        knownWindowIDs.insert(windowID)
    }

    /// 根据当前配置解析目标屏幕。
    func resolveTargetScreen(fallbackActiveScreen: NSScreen? = nil) -> NSScreen? {
        let settings = AppSettings.shared
        switch settings.newAppScreenMode {
        case .disabled:
            return nil
        case .dockScreen:
            return ScreenLayout.dockScreen()
        case .activeScreen:
            if settings.preferMouseScreen,
               let mouseScreen = ScreenLayout.screen(containingCocoaPoint: NSEvent.mouseLocation) {
                return mouseScreen
            }
            return fallbackActiveScreen
                ?? MRUTracker.shared.lastRecordedFocusScreen()
                ?? MRUTracker.shared.currentScreen(preferMouseScreen: settings.preferMouseScreen)
        case .fixedScreen:
            return ScreenLayout.screen(forKey: settings.newAppTargetScreenKey)
        }
    }

    /// 响应新 App 启动事件：开启 15 秒启动期窗口捕获并在多个时间点兜底探测。
    func handleApplicationLaunched(_ app: NSRunningApplication, previousActiveScreen: NSScreen?) {
        guard started else { return }
        let pid = app.processIdentifier
        guard pid != selfPID,
              app.activationPolicy == .regular,
              AppSettings.shared.newAppScreenMode != .disabled,
              AXIsProcessTrusted() else {
            return
        }

        let targetScreen = resolveTargetScreen(fallbackActiveScreen: previousActiveScreen)
        let targetKey = ScreenLayout.screenKey(for: targetScreen)
        guard targetKey != nil else { return }

        pendingByPID[pid] = PendingPlacementSession(
            targetScreenKey: targetKey,
            deadline: Date().addingTimeInterval(15.0),
            firstLargePlaced: false
        )

        scheduleProbe(for: pid, delay: 0.18)
        scheduleProbe(for: pid, delay: 0.65)
        scheduleProbe(for: pid, delay: 1.50)
    }

    /// 响应 App 激活事件：处理已启动 App 或“无窗口后台常驻 App 点击图标重新打开”的场景。
    func handleApplicationActivated(_ app: NSRunningApplication, previousActiveScreen: NSScreen?) {
        guard started else { return }
        let pid = app.processIdentifier
        guard pid != selfPID,
              app.activationPolicy == .regular,
              AppSettings.shared.newAppScreenMode != .disabled,
              AXIsProcessTrusted() else {
            return
        }

        if let session = pendingByPID[pid], session.deadline > Date() {
            scheduleProbe(for: pid, delay: 0.08)
            return
        }

        // 在主线程快照 knownWindowIDs，避免跨线程并发读写 Set。
        let knownSnapshot = self.knownWindowIDs
        // 若该 App 在启动或运行时没有任何已知标准窗口（例如关闭所有窗口后再次从 Dock/Spotlight 打开），同样安置新窗口。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let liveWins = WindowService.shared.liveStandardWindows(for: pid)
            let hasKnownWindow = liveWins.contains { knownSnapshot.contains($0.windowID) }
            let hasNewWindow = liveWins.contains { !knownSnapshot.contains($0.windowID) && !$0.isMinimized }

            DispatchQueue.main.async {
                guard self.started,
                      AppSettings.shared.newAppScreenMode != .disabled else {
                    return
                }
                if !hasKnownWindow && (liveWins.isEmpty || hasNewWindow) {
                    let targetScreen = self.resolveTargetScreen(fallbackActiveScreen: previousActiveScreen)
                    guard let targetKey = ScreenLayout.screenKey(for: targetScreen) else { return }
                    self.pendingByPID[pid] = PendingPlacementSession(
                        targetScreenKey: targetKey,
                        deadline: Date().addingTimeInterval(3.0),
                        firstLargePlaced: false
                    )
                    self.scheduleProbe(for: pid, delay: 0.08)
                    self.scheduleProbe(for: pid, delay: 0.35)
                } else {
                    for win in liveWins {
                        self.knownWindowIDs.insert(win.windowID)
                    }
                }
            }
        }
    }

    /// 响应 AXObserver 通知（如 kAXWindowCreatedNotification），加速捕获新窗口。
    func handleAXWindowEvent(for pid: pid_t, notification: String) {
        guard started,
              pid != selfPID,
              AppSettings.shared.newAppScreenMode != .disabled,
              AXIsProcessTrusted() else {
            return
        }

        if let session = pendingByPID[pid], session.deadline > Date() {
            // 等待 80ms 让应用完成初始 frame 与 subrole 赋值后再判定与移动。
            scheduleProbe(for: pid, delay: 0.08)
            return
        }

        if notification == (kAXWindowCreatedNotification as String) {
            let knownSnapshot = self.knownWindowIDs
            // 非启动期如果此前没有任何已知窗口，也视为重新打开 App UI。
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                let liveWins = WindowService.shared.liveStandardWindows(for: pid)
                let knownCount = liveWins.filter { knownSnapshot.contains($0.windowID) }.count
                DispatchQueue.main.async {
                    guard self.started, AppSettings.shared.newAppScreenMode != .disabled else { return }
                    if knownCount == 0 && !liveWins.isEmpty {
                        let targetScreen = self.resolveTargetScreen()
                        guard let targetKey = ScreenLayout.screenKey(for: targetScreen) else { return }
                        self.pendingByPID[pid] = PendingPlacementSession(
                            targetScreenKey: targetKey,
                            deadline: Date().addingTimeInterval(2.5),
                            firstLargePlaced: false
                        )
                        self.scheduleProbe(for: pid, delay: 0.08)
                    } else {
                        for win in liveWins {
                            self.knownWindowIDs.insert(win.windowID)
                        }
                    }
                }
            }
        }
    }

    /// 清理已退出应用的临时状态。
    func handleApplicationTerminated(pid: pid_t) {
        pendingByPID.removeValue(forKey: pid)
        scheduledProbePIDs.remove(pid)
    }

    /// 延迟调度对指定 PID 的窗口探测。
    private func scheduleProbe(for pid: pid_t, delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.probeAndPlaceWindows(for: pid)
        }
    }

    /// 探测并把尚未安置的新标准窗口移动到目标屏幕。
    private func probeAndPlaceWindows(for pid: pid_t) {
        guard started,
              AppSettings.shared.newAppScreenMode != .disabled,
              AXIsProcessTrusted(),
              let session = pendingByPID[pid] else {
            return
        }

        if Date() > session.deadline {
            pendingByPID.removeValue(forKey: pid)
            return
        }

        let targetScreen: NSScreen? = {
            if let key = session.targetScreenKey, let matched = ScreenLayout.screen(forKey: key) {
                return matched
            }
            return resolveTargetScreen()
        }()

        guard let targetScreen = targetScreen,
              let targetKey = ScreenLayout.screenKey(for: targetScreen) else {
            return
        }

        let maximizeNew = AppSettings.shared.maximizeNewAppWindow

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let liveWins = WindowService.shared.liveStandardWindows(for: pid)

            DispatchQueue.main.async {
                guard self.started, var currentSession = self.pendingByPID[pid] else { return }
                var movedWindowIDs: [CGWindowID] = []

                for win in liveWins {
                    if self.knownWindowIDs.contains(win.windowID) || self.handledWindowIDs.contains(win.windowID) {
                        continue
                    }
                    guard win.isStandard,
                          !win.isMinimized,
                          !win.isFullScreen,
                          win.cgFrame.width >= 80,
                          win.cgFrame.height >= 60 else {
                        continue
                    }

                    self.knownWindowIDs.insert(win.windowID)
                    self.handledWindowIDs.insert(win.windowID)

                    let currentScreenKey = ScreenLayout.screenKey(for: win.screen)
                    if currentScreenKey != targetKey || maximizeNew {
                        WindowService.shared.moveNewAXWindow(
                            win.axElement,
                            currentFrame: win.cgFrame,
                            to: targetScreen,
                            maximize: maximizeNew
                        )
                        movedWindowIDs.append(win.windowID)
                    }

                    if !currentSession.firstLargePlaced && win.cgFrame.width >= 200 && win.cgFrame.height >= 150 {
                        currentSession.firstLargePlaced = true
                        currentSession.deadline = min(currentSession.deadline, Date().addingTimeInterval(2.0))
                        self.pendingByPID[pid] = currentSession
                    }
                }

                if !movedWindowIDs.isEmpty {
                    // 防止 Electron / JetBrains 等应用在创建后异步恢复旧显示器坐标，320ms 后复核一次。
                    self.scheduleAntiRestoreCheck(
                        pid: pid,
                        windowIDs: Set(movedWindowIDs),
                        targetScreen: targetScreen,
                        targetKey: targetKey,
                        maximize: maximizeNew
                    )
                }
            }
        }
    }

    /// 移动后做一次防坐标回弹复核，确保异步恢复窗口状态的 App 也留在目标屏幕。
    private func scheduleAntiRestoreCheck(
        pid: pid_t,
        windowIDs: Set<CGWindowID>,
        targetScreen: NSScreen,
        targetKey: String,
        maximize: Bool
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            guard let self = self,
                  self.started,
                  AppSettings.shared.newAppScreenMode != .disabled,
                  !EventTapManager.isAnyMouseButtonDown() else {
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let liveWins = WindowService.shared.liveStandardWindows(for: pid)
                DispatchQueue.main.async {
                    for win in liveWins where windowIDs.contains(win.windowID) {
                        guard !win.isMinimized, !win.isFullScreen else { continue }
                        let nowKey = ScreenLayout.screenKey(for: win.screen)
                        if nowKey != targetKey {
                            WindowService.shared.moveNewAXWindow(
                                win.axElement,
                                currentFrame: win.cgFrame,
                                to: targetScreen,
                                maximize: maximize
                            )
                        }
                    }
                    DispatchQueue.global(qos: .utility).async {
                        WindowService.shared.refreshAXCache(for: pid)
                    }
                }
            }
        }
    }
}
