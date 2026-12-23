import Cocoa
import ApplicationServices

/// 负责监听应用激活与窗口焦点变化，为每个屏幕独立维护 App MRU 与窗口 MRU。
final class MRUTracker {
    static let shared = MRUTracker()

    private(set) var screenMRU: [String: [String]] = [:]
    private(set) var screenWindowMRU: [String: [CGWindowID]] = [:]
    private(set) var lastFocusScreenKey: String?

    private var observersByPID: [pid_t: AXObserver] = [:]
    private var workspaceTokens: [NSObjectProtocol] = []
    private var started = false

    private init() {}

    /// 启动焦点与进程生命周期监听，并记录当前初始焦点窗口。
    func start() {
        guard !started else { return }
        started = true

        let nc = NSWorkspace.shared.notificationCenter

        workspaceTokens.append(nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let prevScreen = self.lastRecordedFocusScreen() ?? ScreenLayout.screen(containingCocoaPoint: NSEvent.mouseLocation)
            if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                self.recordWindowFocus(WindowService.shared.focusedWindow())
            } else {
                self.attachObserverIfNeeded(for: app)
                NewAppPlacementService.shared.handleApplicationActivated(app, previousActiveScreen: prevScreen)
                self.recordFocusedWindowAsync(for: app.processIdentifier)
            }
        })

        workspaceTokens.append(nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let prevScreen = self.lastRecordedFocusScreen() ?? ScreenLayout.screen(containingCocoaPoint: NSEvent.mouseLocation)
            self.attachObserverIfNeeded(for: app)
            NewAppPlacementService.shared.handleApplicationLaunched(app, previousActiveScreen: prevScreen)
        })

        workspaceTokens.append(nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            self.detachObserver(for: app.processIdentifier)
            WindowService.shared.removeAXCache(for: app.processIdentifier)
            NewAppPlacementService.shared.handleApplicationTerminated(pid: app.processIdentifier)
        })

        workspaceTokens.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.recordWindowFocus(WindowService.shared.focusedWindow())
        })

        workspaceTokens.append(nc.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            DispatchQueue.global(qos: .userInitiated).async {
                WindowService.shared.refreshAXCacheForAllRegularApps(includeAllRunning: false)
            }
        })

        refreshObserversAndInitialFocus()
    }

    /// 停止全部通知与 AXObserver 监听。
    func stop() {
        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            nc.removeObserver(token)
            NotificationCenter.default.removeObserver(token)
        }
        workspaceTokens.removeAll()

        for pid in Array(observersByPID.keys) {
            detachObserver(for: pid)
        }
        started = false
    }

    /// 在辅助功能权限授予后重新挂载已有应用的 AXObserver 并预热缓存。
    func refreshObserversAndInitialFocus() {
        guard AXIsProcessTrusted() else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != selfPID && !app.isTerminated {
            attachObserverIfNeeded(for: app)
        }
        if let focused = WindowService.shared.focusedWindow() {
            recordWindowFocus(focused)
        }
        DispatchQueue.global(qos: .utility).async {
            WindowService.shared.refreshAXCacheForAllRegularApps(includeAllRunning: false)
        }
    }

    /// 记录指定窗口在对应屏幕的 MRU 顺序（同时更新窗口 MRU 与 App MRU）。
    func recordWindowFocus(_ window: WindowInfo?) {
        guard let window = window,
              window.isStandard,
              !window.isMinimized else {
            return
        }

        let targetScreenKey = window.screenKey
        let key = window.appKey
        lastFocusScreenKey = targetScreenKey
        NewAppPlacementService.shared.markKnownWindowID(window.windowID)

        var oldWindowMRU = screenWindowMRU[targetScreenKey] ?? []
        var newWindowMRU: [CGWindowID] = [window.windowID]
        for existingID in oldWindowMRU where existingID != window.windowID {
            newWindowMRU.append(existingID)
        }
        if newWindowMRU.count > 128 {
            newWindowMRU = Array(newWindowMRU.prefix(128))
        }
        oldWindowMRU.removeAll(keepingCapacity: false)
        screenWindowMRU[targetScreenKey] = newWindowMRU

        let oldMRU = screenMRU[targetScreenKey] ?? []
        var newMRU: [String] = [key]
        for existingKey in oldMRU where existingKey != key {
            newMRU.append(existingKey)
        }
        screenMRU[targetScreenKey] = newMRU
    }

    /// 获取最近一次记录到标准焦点窗口的屏幕（在新 App 弹窗抢走焦点前作为参考）。
    func lastRecordedFocusScreen() -> NSScreen? {
        guard let key = lastFocusScreenKey else { return nil }
        return ScreenLayout.screen(forKey: key)
    }

    /// 推断“当前屏幕”：支持鼠标屏幕优先或焦点窗口所在屏幕优先。
    func currentScreen(preferMouseScreen: Bool) -> NSScreen? {
        if preferMouseScreen {
            if let mouseScreen = ScreenLayout.screen(containingCocoaPoint: NSEvent.mouseLocation) {
                return mouseScreen
            }
        }

        if let focused = WindowService.shared.focusedWindow() {
            return focused.screen
        }

        return ScreenLayout.screen(containingCocoaPoint: NSEvent.mouseLocation)
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    /// 为指定屏幕生成切换候选项列表（与原 init.lua appCandidatesOnScreen 行为一致）。
    func appCandidatesOnScreen(
        _ screen: NSScreen,
        expandWindows: Bool = true,
        includeMinimized: Bool,
        allWindows: [WindowInfo]? = nil
    ) -> [SwitcherCandidate] {
        guard let targetScreenKey = ScreenLayout.screenKey(for: screen) else {
            return []
        }

        let sourceWindows = allWindows ?? WindowService.shared.candidateWindows(includeMinimized: includeMinimized, refreshAX: includeMinimized)
        var windowsByApp: [String: [WindowInfo]] = [:]
        var fallbackOrder: [String] = []
        var orderedWindowsOnScreen: [WindowInfo] = []
        var windowByID: [CGWindowID: WindowInfo] = [:]

        for window in sourceWindows where window.screenKey == targetScreenKey {
            let key = window.appKey
            if windowsByApp[key] == nil {
                windowsByApp[key] = []
                fallbackOrder.append(key)
            }
            windowsByApp[key]?.append(window)
            orderedWindowsOnScreen.append(window)
            windowByID[window.windowID] = window
        }

        var result: [SwitcherCandidate] = []

        if expandWindows {
            var addedSingleWindowApp = Set<String>()
            var addedWindow = Set<CGWindowID>()
            var windowIndexByID: [CGWindowID: Int] = [:]

            for windows in windowsByApp.values {
                for (index, win) in windows.enumerated() {
                    windowIndexByID[win.windowID] = index + 1
                }
            }

            func addWindowCandidate(_ window: WindowInfo?) {
                guard let window = window,
                      !addedWindow.contains(window.windowID),
                      let windows = windowsByApp[window.appKey] else {
                    return
                }

                if windows.count > 1 {
                    addedWindow.insert(window.windowID)
                    result.append(SwitcherCandidate(
                        window: window,
                        key: window.appKey,
                        appName: window.appName,
                        name: window.displayTitle,
                        windows: [window],
                        windowCount: windows.count,
                        windowIndex: windowIndexByID[window.windowID] ?? 1,
                        isMinimized: window.isMinimized,
                        isWindowTile: true
                    ))
                } else if !addedSingleWindowApp.contains(window.appKey) {
                    addedWindow.insert(window.windowID)
                    addedSingleWindowApp.insert(window.appKey)
                    result.append(SwitcherCandidate(
                        window: window,
                        key: window.appKey,
                        appName: window.appName,
                        name: window.appName,
                        windows: windows,
                        windowCount: windows.count,
                        windowIndex: 1,
                        isMinimized: window.isMinimized,
                        isWindowTile: false
                    ))
                }
            }

            for wid in screenWindowMRU[targetScreenKey] ?? [] {
                addWindowCandidate(windowByID[wid])
            }
            for win in orderedWindowsOnScreen {
                addWindowCandidate(win)
            }
            return result
        }

        var added = Set<String>()
        func addAppCandidate(_ key: String) {
            guard let windows = windowsByApp[key], !added.contains(key), let first = windows.first else {
                return
            }
            let candidate = SwitcherCandidate(
                window: first,
                key: key,
                appName: first.appName,
                name: first.appName,
                windows: windows,
                windowCount: windows.count,
                windowIndex: 1,
                isMinimized: first.isMinimized,
                isWindowTile: false
            )
            result.append(candidate)
            added.insert(key)
        }

        for key in screenMRU[targetScreenKey] ?? [] {
            addAppCandidate(key)
        }
        for key in fallbackOrder {
            addAppCandidate(key)
        }
        return result
    }

    /// 构建多屏分组行数据：上下堆叠时按物理上下排序，左右排列时保持当前屏幕在第一行。
    func buildScreenGroups(
        activeScreen: NSScreen,
        currentCandidates: [SwitcherCandidate],
        includeMinimized: Bool
    ) -> [ScreenGroup] {
        guard let activeScreenKey = ScreenLayout.screenKey(for: activeScreen) else {
            return []
        }

        let sharedWindows = WindowService.shared.candidateWindows(includeMinimized: includeMinimized, refreshAX: includeMinimized)
        var groups: [ScreenGroup] = []

        func screenTitle(for screen: NSScreen, isCurrent: Bool) -> String {
            let name = screen.localizedName
            return isCurrent ? "当前屏幕 · \(name)" : "其他屏幕 · \(name)"
        }

        func addGroup(screen: NSScreen, isCurrent: Bool, prebuiltCandidates: [SwitcherCandidate]? = nil) {
            guard let sKey = ScreenLayout.screenKey(for: screen) else { return }
            let candidates = prebuiltCandidates ?? appCandidatesOnScreen(
                screen,
                expandWindows: true,
                includeMinimized: includeMinimized,
                allWindows: sharedWindows
            )
            guard !candidates.isEmpty else { return }
            groups.append(ScreenGroup(
                screen: screen,
                key: sKey,
                title: screenTitle(for: screen, isCurrent: isCurrent),
                isCurrent: isCurrent,
                candidates: candidates
            ))
        }

        var screens = NSScreen.screens
        if ScreenLayout.screensAreVerticallyStacked(screens) {
            screens.sort(by: ScreenLayout.screenPositionLessThan)
            var addedActive = false
            for screen in screens {
                let isCurrent = (ScreenLayout.screenKey(for: screen) == activeScreenKey)
                addGroup(screen: screen, isCurrent: isCurrent, prebuiltCandidates: isCurrent ? currentCandidates : nil)
                if isCurrent { addedActive = true }
            }
            if !addedActive {
                addGroup(screen: activeScreen, isCurrent: true, prebuiltCandidates: currentCandidates)
            }
        } else {
            addGroup(screen: activeScreen, isCurrent: true, prebuiltCandidates: currentCandidates)
            for screen in screens where ScreenLayout.screenKey(for: screen) != activeScreenKey {
                addGroup(screen: screen, isCurrent: false)
            }
        }

        return groups
    }

    /// 为指定常规应用注册 AXObserver 以捕获同 App 多窗口切换时的焦点变更。
    private func attachObserverIfNeeded(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular,
              observersByPID[pid] == nil,
              AXIsProcessTrusted() else {
            return
        }

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon = refcon else { return }
            let pidValue = pid_t(Int(bitPattern: refcon))
            let notifName = notification as String
            DispatchQueue.main.async {
                NewAppPlacementService.shared.handleAXWindowEvent(for: pidValue, notification: notifName)
                MRUTracker.shared.recordFocusedWindowAsync(for: pidValue)
            }
        }

        guard AXObserverCreate(pid, callback, &observer) == .success, let obs = observer else {
            return
        }

        let appAX = AXUIElementCreateApplication(pid)
        let refcon = UnsafeMutableRawPointer(bitPattern: Int(pid))
        AXObserverAddNotification(obs, appAX, kAXFocusedWindowChangedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appAX, kAXMainWindowChangedNotification as CFString, refcon)
        AXObserverAddNotification(obs, appAX, kAXWindowCreatedNotification as CFString, refcon)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        observersByPID[pid] = obs
    }

    /// 卸载指定 PID 的 AXObserver。
    private func detachObserver(for pid: pid_t) {
        guard let obs = observersByPID.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
    }

    /// 后台刷新该 PID 的 AX 缓存并更新主线程焦点 MRU。
    private func recordFocusedWindowAsync(for pid: pid_t) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            WindowService.shared.refreshAXCache(for: pid)
            DispatchQueue.main.async {
                guard let self = self,
                      let focused = WindowService.shared.focusedWindow() else {
                    return
                }
                self.recordWindowFocus(focused)
            }
        }
    }
}
