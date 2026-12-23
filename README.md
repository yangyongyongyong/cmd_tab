# 当前屏幕内 Cmd+Tab 应用切换器（原生 Swift 轻量 App）

本项目为 macOS 提供“限定在当前屏幕内”的 `Cmd+Tab` 应用与窗口切换器。已按 **纯原生 Swift + AppKit 单体轻量应用（方案 1）** 重构：**零外部 App 依赖**，不再需要安装或后台运行 Karabiner-Elements 与 Hammerspoon。

原生 macOS 的 `Cmd+Tab` 是全局 App MRU 列表，多屏场景下如果上一个 App 在另一个屏幕，切换会直接跳到其他屏幕。`CmdTab.app` 通过系统原生 `CGEventTap` 拦截 `Cmd+Tab` / `Cmd+Shift+Tab`，提供多屏友好的快速切换体验，并带有控制窗口与菜单栏开关，可随时一键切换“开启当前屏幕切换 / 关闭恢复官方 `Cmd+Tab`”。

## 核心特性

- **零第三方依赖**：单进程用户态 `.app`（约 590 KB），不安装虚拟键盘驱动（DriverKit）或后台 root 服务。
- **App 控制页面 + 菜单栏托盘**：
  - 打开 `CmdTab.app` 即可进入原生控制面板，支持一键**开启 / 关闭**拦截服务。
  - **开启时**：`Cmd+Tab` / `Cmd+Shift+Tab` 由 `CmdTab` 接管，限定当前屏幕切换。
  - **关闭时**：底层彻底卸载 `CGEventTap`，按键直接透传给系统，**macOS 官方原生 `Cmd+Tab` 行为立即生效**。
  - 控制面板内可直接配置（默认均已按当前常用习惯预设）：开启切换服务、自动铺满可用区域（默认开）、显示最小化窗口（默认开）、优先以鼠标所在屏幕作为当前屏幕（默认开，无需点击鼠标即可跟随指针所在屏弹出）、**新 App 默认打开屏幕**（默认固定到内建/主屏幕，不自动铺满）、开机自动启动（默认开，`SMAppService`），并实时检查辅助功能 / 输入监控权限状态。
- **新 App 默认打开屏幕**：
  - 解决 macOS 打开新 App 时窗口可能出现在随机历史屏幕的问题，支持 4 种策略：跟随系统默认（不干预）、**当前 Dock 栏所在屏幕**、**当前活跃屏幕（焦点/鼠标）**、**指定固定屏幕**（按屏幕 UUID 绑定，支持控制面板与菜单栏随时切换）。
  - 仅在启动新 App 或后台 0 窗口 App 重新打开首波标准窗口时生效，内置防异步坐标回弹复核，并支持可选“移动到目标屏幕后自动铺满可用区域”。
  - 应用在 Dock 栏与菜单栏均可见，切换任务（`Cmd+Tab` 或点击 Dock 图标）都能直接切回控制面板；关闭控制窗口后应用仍保留在 Dock 与菜单栏中运行。
- **与原版一致的 `Cmd+Tab` 交互与视觉样式**：
  - `Cmd+Tab`：选中当前屏幕的下一个 App / 窗口。
  - 快速按下并释放 `Cmd+Tab`：直接秒切，不绘制悬浮面板。
  - 按住 `Cmd` 超过约 `0.3s`：弹出深色圆角悬浮面板（与原 Hammerspoon 版配色、布局、字号、角标保持一致）。
  - 按住 `Cmd` 连续按 `Tab`：继续向更老的候选移动；`Cmd+Shift+Tab`：反向移动。
  - 松开 `Cmd` / 按 `Return`：切到当前选中项；按 `Esc`：取消本次切换并清理面板。
  - 面板打开时按 `1-9`：直达当前屏幕可见区域中对应编号的候选。
  - 面板打开时按 `M`：切换“自动铺满可用区域”（不进入原生全屏，不遮住菜单栏和 Dock）。
  - 面板打开时按 `I`：切换“显示最小化窗口”（最小化窗口显示“最小”角标，聚焦时自动恢复）。
  - 多屏分多行展示：显示器上下堆叠时按物理上下位置排列；左右排列时当前屏幕排在第一行。
  - 多窗口 App 自动展开为多个窗口 tile（显示最多两行窗口标题），单窗口 App 显示为 App tile，按每屏独立窗口 MRU 排序。
  - 鼠标支持：悬停当前屏幕行选中、左键点击任意屏幕行切换（支持跨屏点击）、左键拖动 tile 到其他屏幕行移动窗口（带半透明跟随 Ghost 与目标行高亮）、右键打开管理菜单（隐藏、关闭当前窗口、退出；按住 `Option` 右键额外显示强制退出）。

## 文件结构

```text
cmd_tab/
  Package.swift
  Resources/
    AppIcon.icns
    Info.plist
  Sources/
    CmdTab/
      App/
        AppDelegate.swift            # 菜单栏状态项、主控制窗口生命周期
        AppSettings.swift            # UserDefaults 持久化与 SMAppService 开机自启
        main.swift                   # App 启动入口
      Core/
        EventTapManager.swift        # CGEventTap (HID/Session) 拦截与热键转发
        MRUTracker.swift             # NSWorkspace + AXObserver 每屏独立 App/窗口 MRU
        NewAppPlacementService.swift # 新打开 App 首波窗口默认屏幕安置与防回弹复核
        ScreenLayout.swift           # Cocoa/CG 坐标系转换与多屏排列识别
        SwitcherController.swift     # 切换会话状态机、0.3s 延迟显示与释放看门狗
        WindowModels.swift           # 窗口、候选项、屏幕分组与拖拽状态模型
        WindowService.swift          # CGWindowList 快速枚举、AX 窗口缓存与窗口操控
      UI/
        MainWindowView.swift         # SwiftUI 主控制页面（服务开关/权限/行为/自启）
        SwitcherPanelController.swift # 悬浮切换面板、拖拽 Ghost、右键菜单与 HUD
  scripts/
    setup-local-cert.sh              # 可选：在本机登录钥匙串创建并信任自签名代码签名证书
    build-app.sh                     # 编译并自动选择本地/开发者证书签名生成 build/CmdTab.app
    install.sh                       # 构建安装到 /Applications/CmdTab.app（自动备份停用旧版冲突配置）
    disable-current-screen-switcher.sh # 退出 CmdTab.app 并恢复原生 Cmd+Tab
  hammerspoon/                       # 旧版 Hammerspoon 脚本（历史留存）
  karabiner/                         # 旧版 Karabiner 配置（历史留存）
  LICENSE                          # MIT + NO CLAUDE License (MITNC-1.0)
  README.md
  AGENT_PROMPT.md
```

## 构建与安装

### 0. （可选，推荐本机开发自用）配置本地代码签名证书

如果在本机需要频繁修改代码并重新运行 `install.sh`，使用默认 `ad-hoc` 临时签名会因为每次二进制哈希（`cdhash`）变化而导致 macOS 要求重新授权「辅助功能」。先执行一次本脚本在登录钥匙串创建并信任本地代码签名证书后，后续构建会自动使用该证书签名，**本机更新不再要求重复授权**：

```bash
/Users/luca/cmd_tab/scripts/setup-local-cert.sh
```

> 说明：本机自签名证书仅用于当前电脑开发更新；若对外分发 Release 给其他用户且希望更新免重授权、无 Gatekeeper 拦截，需使用 Apple `Developer ID Application` 证书（可通过 `CODESIGN_IDENTITY` 环境变量或自动识别钥匙串）并配合公证。

### 1. 仅编译生成 `.app`

```bash
/Users/luca/cmd_tab/scripts/build-app.sh
```

构建产物位于 `/Users/luca/cmd_tab/build/CmdTab.app`。

### 2. 编译并安装到 `/Applications/CmdTab.app`

```bash
/Users/luca/cmd_tab/scripts/install.sh
```

安装脚本会：
- 编译并签名生成 `CmdTab.app`，安装到 `/Applications/CmdTab.app`。
- 若检测到旧版 `~/.config/karabiner/karabiner.json` 或 `~/.hammerspoon/init.lua` 中包含原切换器规则，会自动重命名备份停用，避免 Karabiner 把 `Cmd+Tab` 提前转走。
- 默认自动打开 `CmdTab.app` 控制面板（传入 `--no-open` 可仅安装不自动弹出）。

首次安装（或从临时 `ad-hoc` 签名切换到本地证书签名）后，请在控制面板中点击**请求授权**（会自动清理旧签名残留记录并弹出授权提示），或在 **系统设置 -> 隐私与安全性 -> 辅助功能** 中重新添加勾选 `CmdTab`（直接反复开关旧条目不会更新 macOS 内部的签名指纹）。

## 已知边界

- **Secure Input（安全键盘输入）**：当焦点位于系统密码输入框或开启了安全键盘输入的终端时，macOS 会屏蔽所有用户态 `CGEventTap`，此时 `Cmd+Tab` 会自动回退为系统原生切换器（这也是不依赖 DriverKit 内核/虚拟键盘驱动的系统级安全边界）。

## 停用与回滚

除了直接在 `CmdTab` 控制面板或菜单栏把总开关关闭（立即恢复官方 `Cmd+Tab`）外，也可以执行脚本彻底退出并停用：

```bash
/Users/luca/cmd_tab/scripts/disable-current-screen-switcher.sh
```

## 开源协议

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](./LICENSE)

本项目采用 **[MIT + NO CLAUDE License (`MITNC-1.0`)](./LICENSE)**（SPDX 标识：`LicenseRef-MITNC-1.0`）：

- **允许**：对除排除方之外的任何个人或实体，授予类似 MIT 的权限——可免费使用、复制、修改、合并、发布、分发、再许可及售卖本软件及其衍生作品（需保留原版权声明及第 2 节排除条款）。
- **排除方（No Claude Exclusion）**：明确排除 **Anthropic, PBC** 及其关联实体、代表其行事的人员与代理、以及其拥有/控制/运营的爬虫、训练/微调/蒸馏/评测流水线、产品与内部研究模型，保留一切著作权、专利及文本数据挖掘（TDM）权利。
- **注意**：由于包含针对特定实体的排除条款，`MITNC-1.0` 属于 **Source-Available（源码可用）** 许可，而非 OSI 认证的标准开源协议（GitHub 识别为 `Other`）。
