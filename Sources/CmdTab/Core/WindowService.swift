import Cocoa
import CoreGraphics
import ApplicationServices
import UniformTypeIdentifiers

/// 私有符号 _AXUIElementGetWindow 的函数指针类型，用于从 AXUIElement 精确获取 CGWindowID。
private typealias AXUIElementGetWindowFunc = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

/// 传统 Carbon 前台激活函数指针类型，用于仅前置目标窗口而不抬起其他屏幕同 App 窗口。
private typealias GetProcessForPIDFunc = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
private typealias SetFrontProcessWithOptionsFunc = @convention(c) (UnsafePointer<ProcessSerialNumber>, UInt32) -> OSStatus

/// 实时 AX 标准窗口快照，供新 App 默认屏幕安置使用。
struct LiveAXWindowMeta {
    let windowID: CGWindowID
    let pid: pid_t
    let title: String
    let isStandard: Bool
    let isMinimized: Bool
    let isFullScreen: Bool
    let cgFrame: CGRect
    let screen: NSScreen?
    let axElement: AXUIElement
}

/// 窗口缓存元数据，用于秒切快速路径避免同步阻塞 AX IPC。
private struct CachedAXWindowMeta {
    let windowID: CGWindowID
    let title: String
    let isStandard: Bool
    let isMinimized: Bool
    let isFullScreen: Bool
    let cgFrame: CGRect
    let axElement: AXUIElement
}

/// 窗口枚举、属性读取与窗口操控服务（纯系统 API，不依赖外部应用）。
final class WindowService {
    static let shared = WindowService()

    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private var iconCache: [String: NSImage] = [:]
    private let cacheLock = NSLock()
    private var axCacheByPID: [pid_t: [CGWindowID: CachedAXWindowMeta]] = [:]
    private var nonAXWindowIDs = Set<CGWindowID>()

    /// 动态解析 _AXUIElementGetWindow，避免强链接私有符号。
    private static let axGetWindowFn: AXUIElementGetWindowFunc? = {
        _ = AXIsProcessTrusted()
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFunc.self)
    }()

    /// 动态解析 GetProcessForPID 与 SetFrontProcessWithOptions（kSetFrontProcessFrontWindowOnly = 1）。
    private static let getProcessForPIDFn: GetProcessForPIDFunc? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID") else {
            return nil
        }
        return unsafeBitCast(sym, to: GetProcessForPIDFunc.self)
    }()

    private static let setFrontProcessWithOptionsFn: SetFrontProcessWithOptionsFunc? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SetFrontProcessWithOptions") else {
            return nil
        }
        return unsafeBitCast(sym, to: SetFrontProcessWithOptionsFunc.self)
    }()

    private init() {}

    /// 判断当前进程是否已获得 macOS 辅助功能权限。
    func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    /// 清理可能残留的旧签名 TCC 记录后重新发起辅助功能授权提示，防止 macOS 仍按旧哈希校验导致授权无效。
    func resetStaleTCCAndRequestAccessibility(completion: @escaping () -> Void) {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.luca.cmdtab"
        DispatchQueue.global(qos: .userInitiated).async {
            for service in ["Accessibility", "ListenEvent"] {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                proc.arguments = ["reset", service, bundleID]
                try? proc.run()
                proc.waitUntilExit()
            }
            DispatchQueue.main.async {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
                completion()
            }
        }
    }

    /// 打开系统设置中的“隐私与安全性 -> 辅助功能”页面。
    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 打开系统设置中的“隐私与安全性 -> 输入监控”页面。
    func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 获取 App 的唯一键（优先 bundleIdentifier，回退为本地化名称）。
    func appKey(for app: NSRunningApplication?) -> String? {
        guard let app = app else { return nil }
        return app.bundleIdentifier ?? app.localizedName
    }

    /// 获取或懒加载指定候选对应的 App 图标并缓存。
    func icon(for candidate: SwitcherCandidate) -> NSImage {
        if let cached = candidate.icon {
            return cached
        }
        let img = icon(for: candidate.window.runningApp, cacheKey: candidate.key)
        candidate.icon = img
        return img
    }

    /// 根据 NSRunningApplication 获取并缓存 App 图标。
    func icon(for app: NSRunningApplication?, cacheKey: String?) -> NSImage {
        let key = cacheKey ?? "__fallback"
        if let cached = iconCache[key] {
            return cached
        }

        if let appIcon = app?.icon {
            iconCache[key] = appIcon
            return appIcon
        }

        if let url = app?.bundleURL {
            let wsIcon = NSWorkspace.shared.icon(forFile: url.path)
            iconCache[key] = wsIcon
            return wsIcon
        }

        let fallback = NSImage(named: NSImage.applicationIconName)
            ?? NSWorkspace.shared.icon(for: .applicationBundle)
        iconCache[key] = fallback
        return fallback
    }

    /// 预热当前可见窗口的 App 图标缓存（延后执行，避免抢占首次切换耗时）。
    func warmupIconsInBackground() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let cgList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            var seen = Set<String>()
            var appsToWarm: [(String, NSRunningApplication)] = []
            for entry in cgList {
                guard (entry[kCGWindowLayer as String] as? Int) == 0,
                      let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                      pid != self.selfPID,
                      let app = NSRunningApplication(processIdentifier: pid),
                      app.activationPolicy == .regular,
                      let key = self.appKey(for: app),
                      !seen.contains(key) else {
                    continue
                }
                seen.insert(key)
                appsToWarm.append((key, app))
            }
            DispatchQueue.main.async {
                for (key, app) in appsToWarm {
                    _ = self.icon(for: app, cacheKey: key)
                }
            }
        }
    }

    /// 并发刷新全部可见常规应用的 AX 窗口缓存，确保标题与标准窗口属性最新。
    func refreshAXCacheForAllRegularApps(includeAllRunning: Bool = false) {
        guard AXIsProcessTrusted() else { return }

        var targetPIDs = Set<pid_t>()
        if includeAllRunning {
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != selfPID && !app.isTerminated {
                targetPIDs.insert(app.processIdentifier)
            }
        } else {
            let cgList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            for entry in cgList {
                if (entry[kCGWindowLayer as String] as? Int) == 0,
                   let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                   pid != selfPID,
                   let app = NSRunningApplication(processIdentifier: pid),
                   app.activationPolicy == .regular {
                    targetPIDs.insert(pid)
                }
            }
        }

        let pidList = Array(targetPIDs)
        guard !pidList.isEmpty else { return }

        var results = [pid_t: [CGWindowID: CachedAXWindowMeta]](minimumCapacity: pidList.count)
        let resultLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: pidList.count) { idx in
            let pid = pidList[idx]
            let map = self.fetchAXWindowsMap(for: pid)
            resultLock.lock()
            results[pid] = map
            resultLock.unlock()
        }

        cacheLock.lock()
        for (pid, map) in results {
            axCacheByPID[pid] = map
            for wid in map.keys { nonAXWindowIDs.remove(wid) }
        }
        cacheLock.unlock()
    }

    /// 单独刷新指定 PID 的 AX 窗口缓存（用于窗口聚焦变化时的增量更新）。
    func refreshAXCache(for pid: pid_t) {
        guard AXIsProcessTrusted(), pid != selfPID else { return }
        let map = fetchAXWindowsMap(for: pid)
        cacheLock.lock()
        axCacheByPID[pid] = map
        for wid in map.keys { nonAXWindowIDs.remove(wid) }
        cacheLock.unlock()
    }

    /// 清理已退出应用的缓存。
    func removeAXCache(for pid: pid_t) {
        cacheLock.lock()
        axCacheByPID.removeValue(forKey: pid)
        cacheLock.unlock()
    }

    /// 获取本应用自身的标准普通窗口（排除悬浮面板 NSPanel 与状态栏窗口），避免对自身做同步 AX IPC。
    private func selfStandardNSWindows() -> [NSWindow] {
        let fetch = { () -> [NSWindow] in
            return NSApp.windows.filter { win in
                !(win is NSPanel)
                    && win.level == .normal
                    && win.styleMask.contains(.titled)
                    && win.windowNumber > 0
            }
        }
        if Thread.isMainThread {
            return fetch()
        }
        return DispatchQueue.main.sync { fetch() }
    }

    /// 将本应用的 NSWindow 转换为 WindowInfo。
    private func makeSelfWindowInfo(from win: NSWindow) -> WindowInfo? {
        let app = NSRunningApplication.current
        guard let aKey = appKey(for: app) else { return nil }
        let cgFrame = ScreenLayout.cocoaToCG(win.frame)
        guard let screen = win.screen ?? ScreenLayout.screen(containingCGRect: cgFrame),
              let sKey = ScreenLayout.screenKey(for: screen) else {
            return nil
        }
        return WindowInfo(
            windowID: CGWindowID(win.windowNumber),
            pid: selfPID,
            appKey: aKey,
            appName: app.localizedName ?? "CmdTab",
            title: win.title,
            cgFrame: cgFrame,
            screen: screen,
            screenKey: sKey,
            isMinimized: win.isMiniaturized,
            isStandard: true,
            isFullScreen: win.styleMask.contains(.fullScreen),
            axElement: nil,
            runningApp: app
        )
    }

    /// 根据 windowID 查找本应用自己的 NSWindow。
    private func findSelfNSWindow(windowID: CGWindowID) -> NSWindow? {
        return selfStandardNSWindows().first(where: { CGWindowID($0.windowNumber) == windowID })
    }

    /// 枚举当前候选窗口列表（includeMinimized 为 false 时走亚毫秒 CGWindowList + 缓存快速路径）。
    func candidateWindows(includeMinimized: Bool, refreshAX: Bool = false) -> [WindowInfo] {
        if refreshAX {
            refreshAXCacheForAllRegularApps(includeAllRunning: includeMinimized)
        }

        let cgList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var result: [WindowInfo] = []
        var seenWindowIDs = Set<CGWindowID>()
        var uncachedPIDs = Set<pid_t>()

        cacheLock.lock()
        var cacheSnapshot = axCacheByPID
        var knownNonAX = nonAXWindowIDs
        cacheLock.unlock()

        let selfWindowsByID: [CGWindowID: NSWindow] = Dictionary(
            selfStandardNSWindows().map { (CGWindowID($0.windowNumber), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for entry in cgList {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let windowNumber = entry[kCGWindowNumber as String] as? Int else {
                continue
            }
            let wid = CGWindowID(windowNumber)
            if seenWindowIDs.contains(wid) { continue }

            if pid == selfPID {
                if let selfWin = selfWindowsByID[wid],
                   selfWin.isVisible,
                   !selfWin.isMiniaturized,
                   let info = makeSelfWindowInfo(from: selfWin) {
                    seenWindowIDs.insert(wid)
                    result.append(info)
                }
                continue
            }

            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1.0
            if alpha <= 0 { continue }

            guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let cgBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  cgBounds.width >= 20, cgBounds.height >= 20 else {
                continue
            }

            guard let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular,
                  !app.isHidden,
                  !app.isTerminated,
                  let aKey = appKey(for: app) else {
                continue
            }

            if knownNonAX.contains(wid) {
                continue
            }

            var axMap = cacheSnapshot[pid]
            if axMap == nil {
                uncachedPIDs.insert(pid)
            } else if axMap?[wid] == nil && !refreshAX {
                // 该 PID 已有缓存但出现新 windowID，按单 PID 增量刷新一次 AX 表，避免新建窗口被漏掉。
                let updatedMap = fetchAXWindowsMap(for: pid)
                cacheLock.lock()
                axCacheByPID[pid] = updatedMap
                if updatedMap[wid] == nil && !updatedMap.isEmpty {
                    nonAXWindowIDs.insert(wid)
                    knownNonAX.insert(wid)
                }
                cacheLock.unlock()
                cacheSnapshot[pid] = updatedMap
                axMap = updatedMap
            }

            let axMeta = axMap?[wid]
            if let axMap = axMap, !axMap.isEmpty, axMeta == nil {
                // 确认在 AX 窗口表中不存在此 windowID，过滤掉辅助透明/托盘窗口。
                continue
            }

            let isStandard = axMeta?.isStandard ?? true
            let isMinimized = axMeta?.isMinimized ?? false
            let isFullScreen = axMeta?.isFullScreen ?? false
            if !isStandard || isMinimized {
                continue
            }

            guard let screen = ScreenLayout.screen(containingCGRect: cgBounds),
                  let sKey = ScreenLayout.screenKey(for: screen) else {
                continue
            }

            let cgTitle = entry[kCGWindowName as String] as? String ?? ""
            let title = (axMeta?.title.isEmpty == false) ? (axMeta?.title ?? cgTitle) : cgTitle
            let appDisplayName = app.localizedName ?? aKey

            seenWindowIDs.insert(wid)
            result.append(WindowInfo(
                windowID: wid,
                pid: pid,
                appKey: aKey,
                appName: appDisplayName,
                title: title,
                cgFrame: cgBounds,
                screen: screen,
                screenKey: sKey,
                isMinimized: false,
                isStandard: isStandard,
                isFullScreen: isFullScreen,
                axElement: axMeta?.axElement,
                runningApp: app
            ))
        }

        // 对未缓存的 PID 在后台静默预热，保证下次切换标题与标准属性精确。
        if !uncachedPIDs.isEmpty && !refreshAX {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                for pid in uncachedPIDs {
                    self?.refreshAXCache(for: pid)
                }
            }
        }

        // 若开启显示最小化窗口，则从 AX 缓存（或刚刷新好的 AX 表）及自身窗口补充最小化窗口。
        if includeMinimized {
            for selfWin in selfWindowsByID.values where selfWin.isMiniaturized {
                let wid = CGWindowID(selfWin.windowNumber)
                if !seenWindowIDs.contains(wid), let info = makeSelfWindowInfo(from: selfWin) {
                    seenWindowIDs.insert(wid)
                    result.append(info)
                }
            }
            cacheLock.lock()
            let latestCache = axCacheByPID
            cacheLock.unlock()

            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != selfPID && !app.isTerminated {
                let pid = app.processIdentifier
                guard let aKey = appKey(for: app),
                      let map = latestCache[pid] else {
                    continue
                }
                for (_, meta) in map where meta.isMinimized {
                    if seenWindowIDs.contains(meta.windowID) { continue }
                    guard let screen = ScreenLayout.screen(containingCGRect: meta.cgFrame),
                          let sKey = ScreenLayout.screenKey(for: screen) else {
                        continue
                    }
                    seenWindowIDs.insert(meta.windowID)
                    result.append(WindowInfo(
                        windowID: meta.windowID,
                        pid: pid,
                        appKey: aKey,
                        appName: app.localizedName ?? aKey,
                        title: meta.title,
                        cgFrame: meta.cgFrame,
                        screen: screen,
                        screenKey: sKey,
                        isMinimized: true,
                        isStandard: meta.isStandard,
                        isFullScreen: meta.isFullScreen,
                        axElement: meta.axElement,
                        runningApp: app
                    ))
                }
            }
        }

        return result
    }

    /// 获取当前系统聚焦的窗口信息。
    func focusedWindow() -> WindowInfo? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.activationPolicy == .regular,
              let aKey = appKey(for: frontApp) else {
            return nil
        }

        if frontApp.processIdentifier == selfPID {
            let keyWin = Thread.isMainThread ? (NSApp.keyWindow ?? NSApp.mainWindow) : DispatchQueue.main.sync { NSApp.keyWindow ?? NSApp.mainWindow }
            if let win = keyWin,
               !(win is NSPanel),
               win.level == .normal,
               win.styleMask.contains(.titled),
               win.windowNumber > 0 {
                return makeSelfWindowInfo(from: win)
            }
            return nil
        }

        guard AXIsProcessTrusted() else {
            return nil
        }

        let pid = frontApp.processIdentifier
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAX, 0.12)

        var focusedRef: CFTypeRef?
        var axErr = AXUIElementCopyAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, &focusedRef)
        if axErr != .success || focusedRef == nil {
            axErr = AXUIElementCopyAttributeValue(appAX, kAXMainWindowAttribute as CFString, &focusedRef)
        }
        guard axErr == .success, let rawRef = focusedRef else {
            return nil
        }
        let winAX = rawRef as! AXUIElement
        guard let meta = buildMeta(from: winAX, fallbackIndex: 0) else {
            return nil
        }

        guard let screen = ScreenLayout.screen(containingCGRect: meta.cgFrame),
              let sKey = ScreenLayout.screenKey(for: screen) else {
            return nil
        }

        return WindowInfo(
            windowID: meta.windowID,
            pid: pid,
            appKey: aKey,
            appName: frontApp.localizedName ?? aKey,
            title: meta.title,
            cgFrame: meta.cgFrame,
            screen: screen,
            screenKey: sKey,
            isMinimized: meta.isMinimized,
            isStandard: meta.isStandard,
            isFullScreen: meta.isFullScreen,
            axElement: winAX,
            runningApp: frontApp
        )
    }

    /// 聚焦指定窗口，并在开启自动铺满时将窗口平铺到所在屏幕可用区域。
    func focusWindow(_ window: WindowInfo, maximize: Bool) {
        if window.pid == selfPID {
            let apply = {
                guard let nsWin = self.findSelfNSWindow(windowID: window.windowID) else {
                    return
                }
                if nsWin.isMiniaturized {
                    nsWin.deminiaturize(nil)
                }
                self.activateSelf()
                nsWin.makeKeyAndOrderFront(nil)
                if maximize && nsWin.styleMask.contains(.resizable) && !nsWin.styleMask.contains(.fullScreen) {
                    nsWin.setFrame(window.screen.visibleFrame, display: true)
                }
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
            return
        }

        let winAX = resolveAXElement(for: window)
        let app = window.runningApp ?? NSRunningApplication(processIdentifier: window.pid)

        if let winAX = winAX {
            if window.isMinimized || readBoolAttribute(winAX, kAXMinimizedAttribute) == true {
                AXUIElementSetAttributeValue(winAX, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            // 先将该窗口设为主窗口并前置，再仅激活当前窗口所在应用，避免把其他屏幕同 App 窗口一并抬起。
            AXUIElementSetAttributeValue(winAX, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(winAX, kAXRaiseAction as CFString)
        }

        activateApplication(app, pid: window.pid)

        if let winAX = winAX {
            AXUIElementSetAttributeValue(winAX, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(winAX, kAXRaiseAction as CFString)

            if maximize && window.isStandard && !window.isFullScreen {
                let targetFrame = ScreenLayout.cgVisibleFrame(of: window.screen)
                if let currentFrame = readCGRect(winAX), !ScreenLayout.framesAlmostEqual(currentFrame, targetFrame) {
                    setCGRect(winAX, frame: targetFrame)
                } else if readCGRect(winAX) == nil {
                    setCGRect(winAX, frame: targetFrame)
                }
            }
        }
    }

    /// 激活本应用自身到前台（兼容 macOS 14/15 后台协同激活限制）。
    func activateSelf() {
        activateApplication(NSRunningApplication.current, pid: selfPID)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 激活指定进程并仅前置当前窗口（macOS 14/15 下后台直接调用 NSRunningApplication.activate 会被拒绝）。
    private func activateApplication(_ app: NSRunningApplication?, pid: pid_t) {
        var activated = false

        // 1. 优先使用 SetFrontProcessWithOptions(kSetFrontProcessFrontWindowOnly=1)，仅激活当前窗口而不抬起其他屏窗口。
        if let getPSN = Self.getProcessForPIDFn, let setFront = Self.setFrontProcessWithOptionsFn {
            var psn = ProcessSerialNumber()
            if getPSN(pid, &psn) == noErr {
                let err = setFront(&psn, 1)
                if err == noErr {
                    activated = true
                }
            }
        }

        // 2. 回退使用 AXUIElement 设置 kAXFrontmostAttribute，可在无前台协作令牌时稳定置顶目标应用。
        if !activated && AXIsProcessTrusted() {
            let appAX = AXUIElementCreateApplication(pid)
            let err = AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            if err == .success {
                activated = true
            }
        }

        // 3. 兜底尝试传统 NSRunningApplication.activate。
        if !activated {
            _ = app?.activate(options: .activateIgnoringOtherApps)
        }
    }

    /// 计算窗口跨屏移动后的目标矩形（开启铺满时直接铺满目标屏可用区域，否则按比例映射）。
    func mapFrameToScreen(_ window: WindowInfo, targetScreen: NSScreen, maximize: Bool) -> CGRect {
        let targetFrame = ScreenLayout.cgVisibleFrame(of: targetScreen)
        if maximize {
            return targetFrame
        }

        let sourceFrame = ScreenLayout.cgVisibleFrame(of: window.screen)
        guard sourceFrame.width > 0, sourceFrame.height > 0 else {
            return targetFrame
        }

        let winFrame = (resolveAXElement(for: window).flatMap { readCGRect($0) }) ?? window.cgFrame
        return CGRect(
            x: targetFrame.origin.x + ((winFrame.origin.x - sourceFrame.origin.x) / sourceFrame.width) * targetFrame.width,
            y: targetFrame.origin.y + ((winFrame.origin.y - sourceFrame.origin.y) / sourceFrame.height) * targetFrame.height,
            width: (winFrame.width / sourceFrame.width) * targetFrame.width,
            height: (winFrame.height / sourceFrame.height) * targetFrame.height
        )
    }

    /// 将窗口移动到指定目标屏幕并聚焦。
    func moveWindow(_ window: WindowInfo, to targetScreen: NSScreen, maximize: Bool) {
        if window.pid == selfPID {
            let apply = {
                guard let nsWin = self.findSelfNSWindow(windowID: window.windowID) else {
                    return
                }
                if nsWin.isMiniaturized {
                    nsWin.deminiaturize(nil)
                }
                let vis = targetScreen.visibleFrame
                if nsWin.styleMask.contains(.resizable) {
                    let cgRect = self.mapFrameToScreen(window, targetScreen: targetScreen, maximize: maximize)
                    nsWin.setFrame(ScreenLayout.cgToCocoa(cgRect), display: true)
                } else {
                    let size = nsWin.frame.size
                    let centered = NSRect(
                        x: vis.origin.x + (vis.width - size.width) / 2,
                        y: vis.origin.y + (vis.height - size.height) / 2,
                        width: size.width,
                        height: size.height
                    )
                    nsWin.setFrame(centered, display: true)
                }
                self.activateSelf()
                nsWin.makeKeyAndOrderFront(nil)
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
            return
        }

        let winAX = resolveAXElement(for: window)
        let targetFrame = mapFrameToScreen(window, targetScreen: targetScreen, maximize: maximize)

        if let winAX = winAX {
            if window.isMinimized || readBoolAttribute(winAX, kAXMinimizedAttribute) == true {
                AXUIElementSetAttributeValue(winAX, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            setCGRect(winAX, frame: targetFrame)
            AXUIElementSetAttributeValue(winAX, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(winAX, kAXRaiseAction as CFString)
        }

        let app = window.runningApp ?? NSRunningApplication(processIdentifier: window.pid)
        activateApplication(app, pid: window.pid)

        if let winAX = winAX {
            AXUIElementPerformAction(winAX, kAXRaiseAction as CFString)
        }
    }

    /// 对指定候选执行管理动作（隐藏、关闭窗口、退出、强退）。
    func performAppAction(_ candidate: SwitcherCandidate, action: AppManagementAction) -> String? {
        let window = candidate.window
        if window.pid == selfPID {
            let name = candidate.appName.isEmpty ? candidate.name : candidate.appName
            switch action {
            case .cancel:
                return nil
            case .hide:
                NSApp.hide(nil)
                return "隐藏 \(name)"
            case .closeWindow:
                findSelfNSWindow(windowID: window.windowID)?.performClose(nil)
                return "关闭窗口 \(name)"
            case .quit, .forceQuit:
                NSApp.terminate(nil)
                return "退出 \(name)"
            }
        }
        let app = window.runningApp ?? NSRunningApplication(processIdentifier: window.pid)
        let name = candidate.appName.isEmpty ? candidate.name : candidate.appName

        switch action {
        case .cancel:
            return nil
        case .hide:
            app?.hide()
            return "隐藏 \(name)"
        case .closeWindow:
            if let winAX = resolveAXElement(for: window) {
                var closeBtnRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(winAX, kAXCloseButtonAttribute as CFString, &closeBtnRef) == .success,
                   let btn = closeBtnRef {
                    AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
                }
            }
            return "关闭窗口 \(name)"
        case .quit:
            app?.terminate()
            return "退出 \(name)"
        case .forceQuit:
            app?.forceTerminate()
            return "强制退出 \(name)"
        }
    }

    /// 实时查询指定 PID 的全部标准 AX 窗口并同步刷新缓存（供新 App 默认屏幕安置使用）。
    func liveStandardWindows(for pid: pid_t) -> [LiveAXWindowMeta] {
        guard AXIsProcessTrusted(), pid != selfPID else { return [] }
        let map = fetchAXWindowsMap(for: pid)
        cacheLock.lock()
        axCacheByPID[pid] = map
        for wid in map.keys { nonAXWindowIDs.remove(wid) }
        cacheLock.unlock()

        return map.values.compactMap { meta in
            guard meta.isStandard else { return nil }
            let screen = ScreenLayout.screen(containingCGRect: meta.cgFrame)
            return LiveAXWindowMeta(
                windowID: meta.windowID,
                pid: pid,
                title: meta.title,
                isStandard: meta.isStandard,
                isMinimized: meta.isMinimized,
                isFullScreen: meta.isFullScreen,
                cgFrame: meta.cgFrame,
                screen: screen,
                axElement: meta.axElement
            )
        }
    }

    /// 检查指定 PID 当前是否已经拥有任意标准窗口（包含最小化窗口）。
    func hasAnyStandardWindow(for pid: pid_t) -> Bool {
        guard pid != selfPID else { return !selfStandardNSWindows().isEmpty }
        cacheLock.lock()
        let cached = axCacheByPID[pid]
        cacheLock.unlock()
        if let cached = cached, cached.values.contains(where: { $0.isStandard }) {
            return true
        }
        let cgList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for entry in cgList {
            if (entry[kCGWindowLayer as String] as? Int) == 0,
               (entry[kCGWindowOwnerPID as String] as? pid_t) == pid,
               let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
               let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
               bounds.width >= 80, bounds.height >= 60 {
                return true
            }
        }
        return false
    }

    /// 获取当前所有活跃 App 的已有窗口 ID 集合（用于初始化已知窗口基线）。
    func allCurrentLayer0WindowIDs() -> Set<CGWindowID> {
        let cgList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var ids = Set<CGWindowID>()
        for entry in cgList {
            if (entry[kCGWindowLayer as String] as? Int) == 0,
               let num = entry[kCGWindowNumber as String] as? Int {
                ids.insert(CGWindowID(num))
            }
        }
        return ids
    }

    /// 将新创建的 AX 窗口安置于目标屏幕（支持可选铺满，或保持原尺寸比例映射并钳制到屏幕可用区域内）。
    func moveNewAXWindow(_ winAX: AXUIElement, currentFrame: CGRect, to targetScreen: NSScreen, maximize: Bool) {
        let targetVisible = ScreenLayout.cgVisibleFrame(of: targetScreen)
        guard targetVisible.width > 0, targetVisible.height > 0 else { return }

        var sizeSettableDarwin: DarwinBoolean = false
        let sizeStatus = AXUIElementIsAttributeSettable(winAX, kAXSizeAttribute as CFString, &sizeSettableDarwin)
        let canResize = (sizeStatus == .success && sizeSettableDarwin.boolValue)

        let desiredFrame: CGRect
        if maximize && canResize {
            desiredFrame = targetVisible
        } else {
            let origW = max(120, currentFrame.width)
            let origH = max(80, currentFrame.height)
            let newW = canResize ? min(origW, targetVisible.width) : origW
            let newH = canResize ? min(origH, targetVisible.height) : origH

            var newX: CGFloat
            var newY: CGFloat
            if let sourceScreen = ScreenLayout.screen(containingCGRect: currentFrame) {
                let sourceVisible = ScreenLayout.cgVisibleFrame(of: sourceScreen)
                let relX = sourceVisible.width > 0 ? (currentFrame.origin.x - sourceVisible.origin.x) / sourceVisible.width : 0.1
                let relY = sourceVisible.height > 0 ? (currentFrame.origin.y - sourceVisible.origin.y) / sourceVisible.height : 0.1
                newX = targetVisible.origin.x + relX * targetVisible.width
                newY = targetVisible.origin.y + relY * targetVisible.height
            } else {
                newX = targetVisible.origin.x + (targetVisible.width - newW) / 2
                newY = targetVisible.origin.y + (targetVisible.height - newH) / 2
            }

            // 钳制坐标确保窗口完整落在目标屏幕可用区域内。
            newX = min(max(newX, targetVisible.origin.x), max(targetVisible.origin.x, targetVisible.maxX - newW))
            newY = min(max(newY, targetVisible.origin.y), max(targetVisible.origin.y, targetVisible.maxY - newH))
            desiredFrame = CGRect(x: newX, y: newY, width: newW, height: newH)
        }

        if canResize {
            setCGRect(winAX, frame: desiredFrame)
        } else {
            var origin = desiredFrame.origin
            if let posVal = AXValueCreate(.cgPoint, &origin) {
                AXUIElementSetAttributeValue(winAX, kAXPositionAttribute as CFString, posVal)
            }
        }
    }

    /// 抓取单个 PID 的全部 AX 窗口表。
    private func fetchAXWindowsMap(for pid: pid_t) -> [CGWindowID: CachedAXWindowMeta] {
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAX, 0.15)

        var val: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &val)
        guard err == .success, let wins = val as? [AXUIElement] else {
            return [:]
        }

        var map: [CGWindowID: CachedAXWindowMeta] = [:]
        for (idx, winAX) in wins.enumerated() {
            if let meta = buildMeta(from: winAX, fallbackIndex: idx) {
                map[meta.windowID] = meta
            }
        }
        return map
    }

    /// 解析某个 WindowInfo 对应的 AXUIElement（若缓存未携带则实时按 windowID 查一次）。
    private func resolveAXElement(for window: WindowInfo) -> AXUIElement? {
        if let ax = window.axElement {
            return ax
        }
        let map = fetchAXWindowsMap(for: window.pid)
        cacheLock.lock()
        axCacheByPID[window.pid] = map
        cacheLock.unlock()
        if let hit = map[window.windowID]?.axElement {
            return hit
        }
        // 回退按坐标与标题匹配。
        return map.values.first(where: {
            ScreenLayout.framesAlmostEqual($0.cgFrame, window.cgFrame, tolerance: 8)
                || (!window.title.isEmpty && $0.title == window.title)
        })?.axElement
    }

    /// 从 AXUIElement 读取窗口元数据。
    private func buildMeta(from winAX: AXUIElement, fallbackIndex: Int) -> CachedAXWindowMeta? {
        var wid: CGWindowID = 0
        if let fn = Self.axGetWindowFn {
            _ = fn(winAX, &wid)
        }
        if wid == 0 {
            // 无私有符号时退化为稳定的伪 ID。
            wid = CGWindowID(truncatingIfNeeded: CFHash(winAX) ^ UInt(bitPattern: fallbackIndex))
        }

        let role = readStringAttribute(winAX, kAXRoleAttribute) ?? ""
        if !role.isEmpty && role != (kAXWindowRole as String) {
            return nil
        }

        let subrole = readStringAttribute(winAX, kAXSubroleAttribute) ?? ""
        let isStandard = (subrole == (kAXStandardWindowSubrole as String))
        let isMinimized = readBoolAttribute(winAX, kAXMinimizedAttribute) ?? false
        let isFullScreen = readBoolAttribute(winAX, "AXFullScreen") ?? false
        let title = readStringAttribute(winAX, kAXTitleAttribute) ?? ""
        let frame = readCGRect(winAX) ?? .zero

        return CachedAXWindowMeta(
            windowID: wid,
            title: title,
            isStandard: isStandard,
            isMinimized: isMinimized,
            isFullScreen: isFullScreen,
            cgFrame: frame,
            axElement: winAX
        )
    }

    /// 读取 AXUIElement 字符串属性。
    private func readStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &val) == .success else {
            return nil
        }
        return val as? String
    }

    /// 读取 AXUIElement 布尔属性。
    private func readBoolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &val) == .success else {
            return nil
        }
        if let num = val as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    /// 读取 AXUIElement 的坐标与尺寸（CG 坐标系）。
    private func readCGRect(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    /// 设置 AXUIElement 窗口位置与尺寸（设置两次 position 以应对跨屏尺寸约束）。
    private func setCGRect(_ element: AXUIElement, frame: CGRect) {
        var origin = frame.origin
        var size = frame.size
        if let posVal = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, posVal)
        }
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeVal)
        }
        if let posVal = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, posVal)
        }
    }
}
