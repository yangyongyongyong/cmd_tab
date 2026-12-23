import Foundation
import ServiceManagement
import Combine

/// 新打开 App 窗口时的默认屏幕分配策略。
enum NewAppScreenMode: String, CaseIterable, Identifiable {
    case disabled = "disabled"
    case dockScreen = "dockScreen"
    case activeScreen = "activeScreen"
    case fixedScreen = "fixedScreen"

    var id: String { rawValue }

    /// 返回用于界面展示的中文策略名称。
    var displayName: String {
        switch self {
        case .disabled:
            return "跟随系统默认（不干预）"
        case .dockScreen:
            return "当前 Dock 栏所在屏幕"
        case .activeScreen:
            return "当前活跃屏幕（焦点/鼠标）"
        case .fixedScreen:
            return "指定固定屏幕"
        }
    }
}

/// 全局配置模型，负责持久化服务开关与切换器行为偏好。
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private enum Keys {
        static let serviceEnabled = "cmdTab.serviceEnabled"
        static let maximizeWindowOnSwitch = "cmdTab.maximizeWindowOnSwitch"
        static let showMinimizedWindows = "cmdTab.showMinimizedWindows"
        static let preferMouseScreen = "cmdTab.preferMouseScreen"
        static let newAppScreenMode = "cmdTab.newAppScreenMode"
        static let newAppTargetScreenKey = "cmdTab.newAppTargetScreenKey"
        static let newAppTargetScreenName = "cmdTab.newAppTargetScreenName"
        static let maximizeNewAppWindow = "cmdTab.maximizeNewAppWindow"
        static let launchAtLoginInitialized = "cmdTab.launchAtLoginInitialized"
    }

    private let defaults = UserDefaults.standard

    /// 是否开启当前屏幕 Cmd+Tab 拦截服务（关闭后恢复系统原生 Cmd+Tab）。
    @Published var serviceEnabled: Bool {
        didSet {
            defaults.set(serviceEnabled, forKey: Keys.serviceEnabled)
        }
    }

    /// 切换或跨屏移动窗口后是否自动铺满屏幕可用区域。
    @Published var maximizeWindowOnSwitch: Bool {
        didSet {
            defaults.set(maximizeWindowOnSwitch, forKey: Keys.maximizeWindowOnSwitch)
        }
    }

    /// 是否在切换器候选中包含最小化窗口。
    @Published var showMinimizedWindows: Bool {
        didSet {
            defaults.set(showMinimizedWindows, forKey: Keys.showMinimizedWindows)
        }
    }

    /// 是否优先以鼠标所在屏幕作为当前屏幕（默认使用焦点窗口所在屏幕）。
    @Published var preferMouseScreen: Bool {
        didSet {
            defaults.set(preferMouseScreen, forKey: Keys.preferMouseScreen)
        }
    }

    /// 打开新 App 时的默认目标屏幕策略。
    @Published var newAppScreenMode: NewAppScreenMode {
        didSet {
            defaults.set(newAppScreenMode.rawValue, forKey: Keys.newAppScreenMode)
        }
    }

    /// 指定固定屏幕模式下的目标屏幕唯一标识（CGDisplayUUID）。
    @Published var newAppTargetScreenKey: String {
        didSet {
            defaults.set(newAppTargetScreenKey, forKey: Keys.newAppTargetScreenKey)
        }
    }

    /// 指定固定屏幕模式下的目标屏幕名称（用于断线时在 UI 提示）。
    @Published var newAppTargetScreenName: String {
        didSet {
            defaults.set(newAppTargetScreenName, forKey: Keys.newAppTargetScreenName)
        }
    }

    /// 新打开的 App 窗口移动到目标屏幕后是否自动铺满可用区域。
    @Published var maximizeNewAppWindow: Bool {
        didSet {
            defaults.set(maximizeNewAppWindow, forKey: Keys.maximizeNewAppWindow)
        }
    }

    /// 登录自启状态（由 SMAppService.mainApp 管理）。
    @Published var launchAtLogin: Bool = false

    /// 登录自启操作错误提示（如有）。
    @Published var launchAtLoginMessage: String?

    /// 初始化配置并加载默认值。
    private init() {
        if defaults.object(forKey: Keys.serviceEnabled) == nil {
            defaults.set(true, forKey: Keys.serviceEnabled)
        }
        if defaults.object(forKey: Keys.maximizeWindowOnSwitch) == nil {
            defaults.set(true, forKey: Keys.maximizeWindowOnSwitch)
        }
        if defaults.object(forKey: Keys.showMinimizedWindows) == nil {
            defaults.set(true, forKey: Keys.showMinimizedWindows)
        }
        if defaults.object(forKey: Keys.preferMouseScreen) == nil {
            defaults.set(true, forKey: Keys.preferMouseScreen)
        }
        if defaults.object(forKey: Keys.newAppScreenMode) == nil {
            defaults.set(NewAppScreenMode.fixedScreen.rawValue, forKey: Keys.newAppScreenMode)
        }
        if defaults.object(forKey: Keys.newAppTargetScreenKey) == nil,
           let defaultScreen = ScreenLayout.defaultFixedScreenInfo() {
            defaults.set(defaultScreen.key, forKey: Keys.newAppTargetScreenKey)
            defaults.set(defaultScreen.name, forKey: Keys.newAppTargetScreenName)
        }
        if defaults.object(forKey: Keys.maximizeNewAppWindow) == nil {
            defaults.set(false, forKey: Keys.maximizeNewAppWindow)
        }
        if defaults.object(forKey: Keys.launchAtLoginInitialized) == nil {
            defaults.set(true, forKey: Keys.launchAtLoginInitialized)
            if Bundle.main.bundleURL.pathExtension == "app" && SMAppService.mainApp.status != .enabled {
                try? SMAppService.mainApp.register()
            }
        }

        self.serviceEnabled = defaults.bool(forKey: Keys.serviceEnabled)
        self.maximizeWindowOnSwitch = defaults.bool(forKey: Keys.maximizeWindowOnSwitch)
        self.showMinimizedWindows = defaults.bool(forKey: Keys.showMinimizedWindows)
        self.preferMouseScreen = defaults.bool(forKey: Keys.preferMouseScreen)
        let rawMode = defaults.string(forKey: Keys.newAppScreenMode) ?? NewAppScreenMode.fixedScreen.rawValue
        self.newAppScreenMode = NewAppScreenMode(rawValue: rawMode) ?? .fixedScreen
        self.newAppTargetScreenKey = defaults.string(forKey: Keys.newAppTargetScreenKey) ?? ""
        self.newAppTargetScreenName = defaults.string(forKey: Keys.newAppTargetScreenName) ?? ""
        self.maximizeNewAppWindow = defaults.bool(forKey: Keys.maximizeNewAppWindow)
        refreshLaunchAtLoginStatus()
    }

    /// 刷新系统登录自启项状态。
    func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLogin = (status == .enabled)
    }

    /// 设置是否开机自动启动。
    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
        } catch {
            refreshLaunchAtLoginStatus()
            launchAtLoginMessage = "更新开机自启失败（需以 .app 运行）：\(error.localizedDescription)"
        }
    }
}
