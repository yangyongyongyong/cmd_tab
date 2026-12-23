import SwiftUI
import ApplicationServices

/// 主控制窗口 SwiftUI 视图，用于管理服务开关、系统权限、切换行为与开机自启。
struct MainWindowView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var controller = SwitcherController.shared

    @State private var inputMonitoringGranted: Bool = CGPreflightListenEventAccess()

    private let shortcutRows: [(key: String, desc: String)] = [
        ("Cmd + Tab / Shift+Tab", "在当前屏幕内正/反向切换 App（短按秒切，长按 0.3s 展开面板）"),
        ("1 ~ 9 / Return / Esc", "直达当前屏幕第 1~9 项 / 确认切换 / 取消并隐藏面板"),
        ("M / I", "面板打开时切换「自动铺满可用区域」与「显示最小化窗口」"),
        ("左键点击 / 跨屏拖拽", "点击任意屏幕行切换焦点；拖动到其他屏幕行可将窗口移过去"),
        ("右键（+ Option）", "打开 App 管理菜单：隐藏、关闭当前窗口、退出（或强制退出）"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerSection
                serviceToggleCard
                permissionCard
                behaviorSettingsCard
                newAppScreenCard
                shortcutsCard
                footerSection
            }
            .padding(20)
        }
        .frame(width: 560)
        .frame(minHeight: 660, maxHeight: 820)
        .onAppear {
            refreshPermissions()
        }
        .onReceive(controller.$accessibilityTrusted) { _ in
            inputMonitoringGranted = CGPreflightListenEventAccess()
        }
    }

    /// 顶部应用标题与实时运行状态徽标。
    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(settings.serviceEnabled ? Color.accentColor : Color.secondary)
                .frame(width: 44, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )

            VStack(alignment: .leading, spacing: 4) {
                Text("CmdTab 当前屏幕切换器")
                    .font(.title3.weight(.semibold))
                Text("纯原生 Swift 实现 · 零外部 App 依赖")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            statusBadge
        }
    }

    /// 状态徽标。
    private var statusBadge: some View {
        let (title, color): (String, Color) = {
            if !settings.serviceEnabled {
                return ("已关闭 · 官方 Cmd+Tab", .secondary)
            }
            if !controller.accessibilityTrusted {
                return ("缺少辅助功能权限", .orange)
            }
            if controller.secureInputActive {
                return ("安全输入中 · 临时回退原生", .yellow)
            }
            return ("服务运行中", .green)
        }()

        return HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(color.opacity(0.14))
        )
    }

    /// 服务总开关卡片（控制接管或恢复官方 Cmd+Tab）。
    private var serviceToggleCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $settings.serviceEnabled) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("开启当前屏幕 Cmd+Tab 切换服务")
                            .font(.headline)
                        Text(settings.serviceEnabled
                             ? "当前由 CmdTab 接管 Cmd+Tab，仅在当前屏幕内切换；多屏按行展示并支持跨屏拖拽。"
                             : "当前已停用接管，按键直接透传给系统，macOS 官方全局 Cmd+Tab 生效。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)

                Divider()

                HStack {
                    Text("底层拦截通道：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(controller.tapMode.rawValue)
                        .font(.caption.weight(.medium))
                    Spacer()
                }
            }
            .padding(6)
        }
    }

    /// 权限检查与一键引导卡片。
    private var permissionCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("系统权限")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("刷新状态") {
                        refreshPermissions()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }

                HStack {
                    Image(systemName: controller.accessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(controller.accessibilityTrusted ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("辅助功能（必需）")
                            .font(.subheadline)
                        Text(controller.accessibilityTrusted ? "已授权，可拦截 Cmd+Tab 并读取/操控窗口" : "未授权：无法拦截快捷键或读取其他应用窗口")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !controller.accessibilityTrusted {
                        Button("请求授权") {
                            WindowService.shared.resetStaleTCCAndRequestAccessibility {
                                refreshPermissions()
                            }
                        }
                        Button("系统设置") {
                            WindowService.shared.openAccessibilitySettings()
                        }
                    }
                }

                HStack {
                    Image(systemName: inputMonitoringGranted ? "checkmark.circle.fill" : "info.circle.fill")
                        .foregroundStyle(inputMonitoringGranted ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("输入监控（可选增强）")
                            .font(.subheadline)
                        Text(inputMonitoringGranted ? "已授权" : "如遇到个别场景 Cmd 释放未触发，可补充授权输入监控")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !inputMonitoringGranted {
                        Button("系统设置") {
                            WindowService.shared.openInputMonitoringSettings()
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    /// 切换行为偏好设置卡片。
    private var behaviorSettingsCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("切换行为")
                    .font(.subheadline.weight(.semibold))

                Toggle("切换或跨屏移动窗口后自动铺满可用区域（面板内按 M 切换）", isOn: $settings.maximizeWindowOnSwitch)
                    .font(.subheadline)

                Toggle("在候选中包含最小化窗口（面板内按 I 切换）", isOn: $settings.showMinimizedWindows)
                    .font(.subheadline)

                Toggle(isOn: $settings.preferMouseScreen) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("优先以鼠标所在屏幕作为当前屏幕")
                            .font(.subheadline)
                        Text("关闭时默认使用当前焦点窗口所在屏幕")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                Toggle(isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { settings.setLaunchAtLogin($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("开机自动启动")
                            .font(.subheadline)
                        if let msg = settings.launchAtLoginMessage {
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    /// 新打开 App 默认屏幕配置卡片。
    private var newAppScreenCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("新 App 默认打开屏幕")
                        .font(.subheadline.weight(.semibold))
                    Text("仅在启动新 App 或从无窗口状态重新打开时将其首波窗口移至目标屏幕，不影响已有布局")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Picker("默认打开位置", selection: $settings.newAppScreenMode) {
                    ForEach(NewAppScreenMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.menu)

                if settings.newAppScreenMode == .dockScreen {
                    HStack(spacing: 6) {
                        Image(systemName: "dock.rectangle")
                            .foregroundStyle(.secondary)
                        Text("当前 Dock 所在屏幕：\(controller.detectedDockScreenName.isEmpty ? "检测中" : controller.detectedDockScreenName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if settings.newAppScreenMode == .fixedScreen {
                    Picker("指定屏幕", selection: Binding(
                        get: { settings.newAppTargetScreenKey },
                        set: { newKey in
                            settings.newAppTargetScreenKey = newKey
                            if let matched = controller.connectedScreens.first(where: { $0.key == newKey }) {
                                settings.newAppTargetScreenName = matched.name
                            }
                        }
                    )) {
                        if !settings.newAppTargetScreenKey.isEmpty,
                           !controller.connectedScreens.contains(where: { $0.key == settings.newAppTargetScreenKey }) {
                            let label = settings.newAppTargetScreenName.isEmpty ? "已保存屏幕" : settings.newAppTargetScreenName
                            Text("\(label)（当前未连接）").tag(settings.newAppTargetScreenKey)
                        }
                        ForEach(controller.connectedScreens) { screen in
                            Text(screen.displayTitle).tag(screen.key)
                        }
                    }
                    .pickerStyle(.menu)
                }

                if settings.newAppScreenMode != .disabled {
                    Toggle("打开并移动到目标屏幕后自动铺满可用区域", isOn: $settings.maximizeNewAppWindow)
                        .font(.subheadline)

                    if !controller.accessibilityTrusted {
                        Text("提示：需要先授予上方「辅助功能」权限，才能自动调整新 App 窗口位置。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .padding(6)
        }
    }

    /// 快捷键速查卡片。
    private var shortcutsCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("快捷键与交互")
                    .font(.subheadline.weight(.semibold))

                ForEach(shortcutRows, id: \.key) { row in
                    HStack(alignment: .top, spacing: 10) {
                        Text(row.key)
                            .font(.caption.monospaced().weight(.medium))
                            .frame(width: 155, alignment: .leading)
                            .foregroundStyle(.primary)
                        Text(row.desc)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(6)
        }
    }

    /// 底部提示与退出按钮。
    private var footerSection: some View {
        HStack {
            Text("关闭本窗口后，CmdTab 仍保留在 Dock 与菜单栏中运行；点击 Dock 图标可重新打开。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("退出 CmdTab", role: .destructive) {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    /// 手动刷新系统权限与核心服务状态。
    private func refreshPermissions() {
        inputMonitoringGranted = CGPreflightListenEventAccess()
        controller.refreshRuntimeStatus()
        controller.refreshScreenListAndDock()
    }
}
