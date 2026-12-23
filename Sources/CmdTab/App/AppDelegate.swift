import Cocoa
import SwiftUI
import Combine

/// 应用生命周期代理：维护菜单栏图标、主控制窗口以及核心切换服务的启停。
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var mainWindow: NSWindow?

    private var toggleMenuItem: NSMenuItem?
    private var statusMenuItem: NSMenuItem?
    private var maximizeMenuItem: NSMenuItem?
    private var minimizedMenuItem: NSMenuItem?
    private var mouseScreenMenuItem: NSMenuItem?
    private var newAppScreenMenu: NSMenu?

    private var cancellables = Set<AnyCancellable>()

    /// 应用启动完成：初始化后台切换服务、创建菜单栏入口并展示主控制页面。
    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        setupStatusItem()
        SwitcherController.shared.start()
        observeStateForMenuUpdates()

        if !CommandLine.arguments.contains("--background") {
            showMainWindow()
        }
    }

    /// 用户从 Finder / Spotlight 再次打开应用时，重新唤出主控制窗口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    /// 应用退出前清理底层 EventTap 并还原系统原生行为。
    func applicationWillTerminate(_ notification: Notification) {
        SwitcherController.shared.stop()
    }

    /// 点击窗口关闭按钮时隐藏窗口，保持菜单栏后台运行。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    /// 打开或前置主控制窗口。
    @objc func showMainWindow() {
        if mainWindow == nil {
            let hostingController = NSHostingController(rootView: MainWindowView())
            let window = NSWindow(contentViewController: hostingController)
            window.title = "CmdTab 当前屏幕切换器"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            mainWindow = window
        }

        WindowService.shared.activateSelf()
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    /// 构建标准系统菜单栏，使 Cmd+W / Cmd+M / Cmd+H / Cmd+Q 等快捷键正常工作。
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "隐藏 CmdTab", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 CmdTab", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    /// 初始化状态栏图标与菜单项。
    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: "CmdTab")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()

        let statusLine = NSMenuItem(title: "状态：初始化中", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        statusMenuItem = statusLine

        let toggleItem = NSMenuItem(title: "开启当前屏幕 Cmd+Tab 切换", action: #selector(toggleServiceEnabled), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        toggleMenuItem = toggleItem

        menu.addItem(.separator())

        let maxItem = NSMenuItem(title: "切换后自动铺满可用区域", action: #selector(toggleMaximize), keyEquivalent: "")
        maxItem.target = self
        menu.addItem(maxItem)
        maximizeMenuItem = maxItem

        let minItem = NSMenuItem(title: "显示最小化窗口", action: #selector(toggleMinimized), keyEquivalent: "")
        minItem.target = self
        menu.addItem(minItem)
        minimizedMenuItem = minItem

        let mouseItem = NSMenuItem(title: "优先鼠标所在屏幕", action: #selector(toggleMouseScreen), keyEquivalent: "")
        mouseItem.target = self
        menu.addItem(mouseItem)
        mouseScreenMenuItem = mouseItem

        let newAppParent = NSMenuItem(title: "新 App 默认打开屏幕", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.delegate = self
        newAppParent.submenu = sub
        newAppScreenMenu = sub
        menu.addItem(newAppParent)

        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "打开控制面板...", action: #selector(showMainWindow), keyEquivalent: ",")
        openItem.target = self
        menu.addItem(openItem)

        let quitItem = NSMenuItem(title: "退出 CmdTab", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
        syncMenuState()
    }

    /// 监听状态变更并同步菜单栏勾选状态与状态文案。
    private func observeStateForMenuUpdates() {
        let settings = AppSettings.shared
        let controller = SwitcherController.shared

        Publishers.CombineLatest4(
            settings.$serviceEnabled,
            settings.$maximizeWindowOnSwitch,
            settings.$showMinimizedWindows,
            settings.$preferMouseScreen
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.syncMenuState()
        }
        .store(in: &cancellables)

        controller.$tapMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncMenuState()
            }
            .store(in: &cancellables)

        controller.$accessibilityTrusted
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncMenuState()
            }
            .store(in: &cancellables)

        Publishers.CombineLatest(settings.$newAppScreenMode, settings.$newAppTargetScreenKey)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncMenuState()
            }
            .store(in: &cancellables)
    }

    /// 刷新菜单栏各项展示状态。
    private func syncMenuState() {
        let settings = AppSettings.shared
        let controller = SwitcherController.shared

        if !settings.serviceEnabled {
            statusMenuItem?.title = "状态：已关闭（官方 Cmd+Tab 生效）"
        } else if !controller.accessibilityTrusted {
            statusMenuItem?.title = "状态：等待辅助功能权限"
        } else {
            statusMenuItem?.title = "状态：\(controller.tapMode.rawValue)"
        }

        toggleMenuItem?.state = settings.serviceEnabled ? .on : .off
        maximizeMenuItem?.state = settings.maximizeWindowOnSwitch ? .on : .off
        minimizedMenuItem?.state = settings.showMinimizedWindows ? .on : .off
        mouseScreenMenuItem?.state = settings.preferMouseScreen ? .on : .off

        if let button = statusItem?.button {
            let symbolName = settings.serviceEnabled ? "macwindow.on.rectangle" : "macwindow"
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "CmdTab")
            button.image?.isTemplate = true
        }
    }

    /// 菜单项：切换服务总开关。
    @objc private func toggleServiceEnabled() {
        AppSettings.shared.serviceEnabled.toggle()
    }

    /// 菜单项：切换自动铺满。
    @objc private func toggleMaximize() {
        AppSettings.shared.maximizeWindowOnSwitch.toggle()
    }

    /// 菜单项：切换显示最小化窗口。
    @objc private func toggleMinimized() {
        AppSettings.shared.showMinimizedWindows.toggle()
    }

    /// 菜单项：切换鼠标屏幕优先。
    @objc private func toggleMouseScreen() {
        AppSettings.shared.preferMouseScreen.toggle()
    }

    /// 动态构建「新 App 默认打开屏幕」子菜单，实时列出已连接显示器与当前勾选状态。
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === newAppScreenMenu else { return }
        menu.removeAllItems()
        let settings = AppSettings.shared

        let disabledItem = NSMenuItem(title: NewAppScreenMode.disabled.displayName, action: #selector(selectNewAppMode(_:)), keyEquivalent: "")
        disabledItem.target = self
        disabledItem.representedObject = NewAppScreenMode.disabled.rawValue
        disabledItem.state = (settings.newAppScreenMode == .disabled) ? .on : .off
        menu.addItem(disabledItem)

        let dockTitle = "当前 Dock 栏所在屏幕（\(ScreenLayout.dockScreen()?.localizedName ?? "主屏")）"
        let dockItem = NSMenuItem(title: dockTitle, action: #selector(selectNewAppMode(_:)), keyEquivalent: "")
        dockItem.target = self
        dockItem.representedObject = NewAppScreenMode.dockScreen.rawValue
        dockItem.state = (settings.newAppScreenMode == .dockScreen) ? .on : .off
        menu.addItem(dockItem)

        let activeItem = NSMenuItem(title: NewAppScreenMode.activeScreen.displayName, action: #selector(selectNewAppMode(_:)), keyEquivalent: "")
        activeItem.target = self
        activeItem.representedObject = NewAppScreenMode.activeScreen.rawValue
        activeItem.state = (settings.newAppScreenMode == .activeScreen) ? .on : .off
        menu.addItem(activeItem)

        menu.addItem(.separator())

        let headerItem = NSMenuItem(title: "指定固定屏幕：", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        for screenInfo in ScreenLayout.connectedScreenInfos() {
            let sItem = NSMenuItem(title: "  \(screenInfo.displayTitle)", action: #selector(selectFixedScreen(_:)), keyEquivalent: "")
            sItem.target = self
            sItem.representedObject = [screenInfo.key, screenInfo.name]
            sItem.state = (settings.newAppScreenMode == .fixedScreen && settings.newAppTargetScreenKey == screenInfo.key) ? .on : .off
            menu.addItem(sItem)
        }

        menu.addItem(.separator())

        let maxNewItem = NSMenuItem(title: "移动到目标屏幕后自动铺满", action: #selector(toggleMaximizeNewApp), keyEquivalent: "")
        maxNewItem.target = self
        maxNewItem.state = settings.maximizeNewAppWindow ? .on : .off
        maxNewItem.isEnabled = (settings.newAppScreenMode != .disabled)
        menu.addItem(maxNewItem)
    }

    /// 菜单项：选择新 App 默认屏幕策略（关闭 / Dock 屏 / 活跃屏）。
    @objc private func selectNewAppMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = NewAppScreenMode(rawValue: raw) else {
            return
        }
        AppSettings.shared.newAppScreenMode = mode
    }

    /// 菜单项：选择固定目标屏幕。
    @objc private func selectFixedScreen(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        AppSettings.shared.newAppTargetScreenKey = pair[0]
        AppSettings.shared.newAppTargetScreenName = pair[1]
        AppSettings.shared.newAppScreenMode = .fixedScreen
    }

    /// 菜单项：切换新 App 窗口自动铺满。
    @objc private func toggleMaximizeNewApp() {
        AppSettings.shared.maximizeNewAppWindow.toggle()
    }

    /// 菜单项：退出应用。
    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
