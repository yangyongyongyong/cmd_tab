import Cocoa
import ApplicationServices

/// 单个可用窗口的快照信息。
final class WindowInfo {
    let windowID: CGWindowID
    let pid: pid_t
    let appKey: String
    let appName: String
    let title: String
    let cgFrame: CGRect
    let screen: NSScreen
    let screenKey: String
    let isMinimized: Bool
    let isStandard: Bool
    let isFullScreen: Bool
    let axElement: AXUIElement?
    let runningApp: NSRunningApplication?

    /// 构造窗口信息实例。
    init(
        windowID: CGWindowID,
        pid: pid_t,
        appKey: String,
        appName: String,
        title: String,
        cgFrame: CGRect,
        screen: NSScreen,
        screenKey: String,
        isMinimized: Bool,
        isStandard: Bool,
        isFullScreen: Bool,
        axElement: AXUIElement?,
        runningApp: NSRunningApplication?
    ) {
        self.windowID = windowID
        self.pid = pid
        self.appKey = appKey
        self.appName = appName
        self.title = title
        self.cgFrame = cgFrame
        self.screen = screen
        self.screenKey = screenKey
        self.isMinimized = isMinimized
        self.isStandard = isStandard
        self.isFullScreen = isFullScreen
        self.axElement = axElement
        self.runningApp = runningApp
    }

    /// 生成展示用窗口标题（为空时回退为 App 名称）。
    var displayTitle: String {
        return title.isEmpty ? appName : title
    }
}

/// 切换面板中的一个候选项（单窗口 App 或展开后的单个窗口 tile）。
final class SwitcherCandidate {
    let window: WindowInfo
    let key: String
    let appName: String
    let name: String
    let windows: [WindowInfo]
    let windowCount: Int
    let windowIndex: Int
    let isMinimized: Bool
    let isWindowTile: Bool
    var icon: NSImage?

    /// 构造候选项实例。
    init(
        window: WindowInfo,
        key: String,
        appName: String,
        name: String,
        windows: [WindowInfo],
        windowCount: Int,
        windowIndex: Int,
        isMinimized: Bool,
        isWindowTile: Bool,
        icon: NSImage? = nil
    ) {
        self.window = window
        self.key = key
        self.appName = appName
        self.name = name
        self.windows = windows
        self.windowCount = windowCount
        self.windowIndex = windowIndex
        self.isMinimized = isMinimized
        self.isWindowTile = isWindowTile
        self.icon = icon
    }
}

/// 按显示器分组的面板行数据。
final class ScreenGroup {
    let screen: NSScreen
    let key: String
    let title: String
    let isCurrent: Bool
    var candidates: [SwitcherCandidate]
    var visibleStartIndex: Int = 0
    var visibleEndIndex: Int = -1

    /// 构造屏幕分组实例。
    init(screen: NSScreen, key: String, title: String, isCurrent: Bool, candidates: [SwitcherCandidate]) {
        self.screen = screen
        self.key = key
        self.title = title
        self.isCurrent = isCurrent
        self.candidates = candidates
        if !candidates.isEmpty {
            self.visibleStartIndex = 0
            self.visibleEndIndex = candidates.count - 1
        }
    }
}

/// 右键 App 管理菜单支持的动作类型。
enum AppManagementAction {
    case hide
    case closeWindow
    case quit
    case forceQuit
    case cancel
}

/// 跨屏拖拽移动窗口状态。
final class DragSessionState {
    let candidate: SwitcherCandidate
    let sourceScreenKey: String
    let startPointCocoa: NSPoint
    let tileFrameInScreenCocoa: NSRect
    let offsetX: CGFloat
    let offsetY: CGFloat
    var dragging: Bool = false
    var targetScreen: NSScreen?
    var targetScreenKey: String?

    /// 构造拖拽会话状态。
    init(
        candidate: SwitcherCandidate,
        sourceScreenKey: String,
        startPointCocoa: NSPoint,
        tileFrameInScreenCocoa: NSRect
    ) {
        self.candidate = candidate
        self.sourceScreenKey = sourceScreenKey
        self.startPointCocoa = startPointCocoa
        self.tileFrameInScreenCocoa = tileFrameInScreenCocoa
        self.offsetX = startPointCocoa.x - tileFrameInScreenCocoa.origin.x
        self.offsetY = startPointCocoa.y - tileFrameInScreenCocoa.origin.y
    }
}
