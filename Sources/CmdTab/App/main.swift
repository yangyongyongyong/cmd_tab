import Cocoa

/// 应用主入口：以常规前台应用模式启动（在 Dock 与任务切换器中可见），同时保留菜单栏快捷入口。
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
