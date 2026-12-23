import Cocoa

/// 切换器面板交互回调协议，由 SwitcherController 处理点击、悬停、拖拽、右键菜单与底部开关。
protocol SwitcherPanelDelegate: AnyObject {
    func panelDidSelectCandidate(at index: Int, isCurrentGroup: Bool, candidate: SwitcherCandidate)
    func panelDidConfirmCandidate(_ candidate: SwitcherCandidate, index: Int?, isCurrentGroup: Bool)
    func panelDidToggleMaximize()
    func panelDidToggleMinimized()
    func panelDidRequestAppAction(_ candidate: SwitcherCandidate, action: AppManagementAction)
    func panelDidMoveCandidate(_ candidate: SwitcherCandidate, to targetScreen: NSScreen)
    func panelDidCancelDragRestoreSession()
    func panelDidOpenAppActionMenu()
    func panelDidClickOutsideMenu()
}

/// 屏幕行投放区域描述（用于跨屏拖拽命中判定）。
private struct DropTargetInfo {
    let key: String
    let screen: NSScreen
    let isCurrent: Bool
    let frameInView: NSRect
    let frameOnScreenCocoa: NSRect
}

/// 候选块命中区域描述。
private struct ClickTargetInfo {
    enum Kind {
        case app
        case toggleMaximize
        case toggleMinimized
    }

    let id: String
    let kind: Kind
    let candidate: SwitcherCandidate?
    let index: Int
    let isCurrent: Bool
    let screen: NSScreen?
    let screenKey: String?
    let frameInView: NSRect
    let frameOnScreenCocoa: NSRect
}

/// 负责绘制悬浮切换面板、跨屏拖拽 Ghost、右键管理菜单以及轻量 HUD 提示。
final class SwitcherPanelController {
    weak var delegate: SwitcherPanelDelegate?

    private var switcherPanel: NSPanel?
    private var switcherView: SwitcherCanvasView?

    private var dragGhostPanel: NSPanel?
    private var menuPanel: NSPanel?
    private var menuTimer: Timer?
    private var toastPanel: NSPanel?
    private var toastTimer: Timer?

    private var dragMouseMonitor: Any?
    private var localDragMouseMonitor: Any?
    private var menuOutsideMonitor: Any?

    private var clickTargets: [ClickTargetInfo] = []
    private var dropTargets: [DropTargetInfo] = []

    private(set) var dragState: DragSessionState?
    private var lastGroups: [ScreenGroup] = []
    private var lastSelectedIndex: Int = 0
    private var lastActiveScreen: NSScreen?

    var isPanelVisible: Bool {
        return switcherPanel != nil
    }

    var isAnyOverlayVisible: Bool {
        return switcherPanel != nil || dragGhostPanel != nil || menuPanel != nil
    }

    var isMenuVisible: Bool {
        return menuPanel != nil
    }

    /// 根据当前屏幕分组和选中索引绘制（或刷新）悬浮面板，视觉参数与原 Hammerspoon hs.canvas 对齐。
    func showOrUpdate(
        activeScreen: NSScreen,
        groups: [ScreenGroup],
        selectedIndex: Int,
        maximizeWindowOnSwitch: Bool,
        showMinimizedWindows: Bool
    ) -> (visibleStart: Int, visibleEnd: Int) {
        self.lastActiveScreen = activeScreen
        self.lastGroups = groups
        self.lastSelectedIndex = selectedIndex

        let screenVis = activeScreen.visibleFrame
        let itemWidth: CGFloat = 92
        let panelPadding: CGFloat = 22
        let rowHeight: CGFloat = 126
        let footerHeight: CGFloat = 54
        let maxVisible = max(1, Int(floor((screenVis.width - 120) / itemWidth)))

        var currentVisibleStart = 0
        var currentVisibleEnd = -1
        var maxVisibleCount = 1

        for group in groups {
            let count = group.candidates.count
            let startIndex: Int
            let endIndex: Int
            if group.isCurrent {
                (startIndex, endIndex) = Self.visibleRange(count: count, selected: selectedIndex, maxVisible: maxVisible)
                currentVisibleStart = startIndex
                currentVisibleEnd = endIndex
            } else {
                startIndex = 0
                endIndex = min(count, maxVisible) - 1
            }
            group.visibleStartIndex = startIndex
            group.visibleEndIndex = endIndex
            if endIndex >= startIndex {
                maxVisibleCount = max(maxVisibleCount, endIndex - startIndex + 1)
            }
        }

        let panelWidth = panelPadding * 2 + CGFloat(maxVisibleCount) * itemWidth
        let panelHeight = panelPadding * 2 + CGFloat(groups.count) * rowHeight + footerHeight
        let panelX = screenVis.origin.x + (screenVis.width - panelWidth) / 2
        let panelY = screenVis.origin.y + (screenVis.height - panelHeight) / 2
        let panelRectCocoa = NSRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight)

        let panel: NSPanel
        let canvasView: SwitcherCanvasView
        if let existingPanel = switcherPanel, let existingView = switcherView {
            panel = existingPanel
            canvasView = existingView
            panel.setFrame(panelRectCocoa, display: false)
            canvasView.frame = NSRect(origin: .zero, size: panelRectCocoa.size)
        } else {
            panel = Self.makeOverlayPanel(frame: panelRectCocoa)
            panel.acceptsMouseMovedEvents = true
            canvasView = SwitcherCanvasView(frame: NSRect(origin: .zero, size: panelRectCocoa.size))
            canvasView.owner = self
            panel.contentView = canvasView
            switcherPanel = panel
            switcherView = canvasView
        }

        rebuildHitTargets(
            panelRectCocoa: panelRectCocoa,
            groups: groups,
            itemWidth: itemWidth,
            panelPadding: panelPadding,
            rowHeight: rowHeight,
            panelWidth: panelWidth,
            panelHeight: panelHeight
        )

        canvasView.updateRenderModel(SwitcherRenderModel(
            panelWidth: panelWidth,
            panelHeight: panelHeight,
            panelPadding: panelPadding,
            itemWidth: itemWidth,
            rowHeight: rowHeight,
            groups: groups,
            selectedIndex: selectedIndex,
            maximizeWindowOnSwitch: maximizeWindowOnSwitch,
            showMinimizedWindows: showMinimizedWindows,
            dragState: dragState
        ))
        canvasView.needsDisplay = true
        panel.orderFrontRegardless()

        return (currentVisibleStart, currentVisibleEnd)
    }

    /// 隐藏主悬浮面板。
    func hideSwitcherPanel() {
        switcherPanel?.orderOut(nil)
        switcherPanel?.close()
        switcherPanel = nil
        switcherView = nil
        clickTargets.removeAll()
        dropTargets.removeAll()
    }

    /// 隐藏右键管理菜单。
    func hideAppActionMenu() {
        menuTimer?.invalidate()
        menuTimer = nil
        if let monitor = menuOutsideMonitor {
            NSEvent.removeMonitor(monitor)
            menuOutsideMonitor = nil
        }
        menuPanel?.orderOut(nil)
        menuPanel?.close()
        menuPanel = nil
    }

    /// 隐藏跨屏拖拽 Ghost。
    func hideDragGhost() {
        dragGhostPanel?.orderOut(nil)
        dragGhostPanel?.close()
        dragGhostPanel = nil
    }

    /// 彻底清理所有浮层与拖拽状态。
    func dismissAllOverlays() {
        stopDragMonitors()
        dragState = nil
        hideSwitcherPanel()
        hideAppActionMenu()
        hideDragGhost()
    }

    /// 在当前屏幕中央展示短暂 HUD 提示（替代 hs.alert.show）。
    func showToast(_ message: String, on screen: NSScreen? = nil) {
        toastTimer?.invalidate()
        toastTimer = nil
        toastPanel?.orderOut(nil)
        toastPanel?.close()
        toastPanel = nil

        let targetScreen = screen ?? lastActiveScreen ?? ScreenLayout.screen(containingCocoaPoint: NSEvent.mouseLocation) ?? NSScreen.main ?? NSScreen.screens.first
        guard let targetScreen = targetScreen else { return }

        let font = NSFont.systemFont(ofSize: 15, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let textSize = (message as NSString).size(withAttributes: attrs)
        let width = min(560, max(160, ceil(textSize.width) + 44))
        let height: CGFloat = 44
        let vis = targetScreen.visibleFrame
        let rect = NSRect(
            x: vis.origin.x + (vis.width - width) / 2,
            y: vis.origin.y + (vis.height - height) / 2,
            width: width,
            height: height
        )

        let panel = Self.makeOverlayPanel(frame: rect)
        let view = ToastView(frame: NSRect(origin: .zero, size: rect.size), message: message)
        panel.contentView = view
        panel.orderFrontRegardless()
        toastPanel = panel

        toastTimer = Timer.scheduledTimer(withTimeInterval: 1.15, repeats: false) { [weak self] _ in
            self?.toastPanel?.orderOut(nil)
            self?.toastPanel?.close()
            self?.toastPanel = nil
            self?.toastTimer = nil
        }
    }

    /// 弹出右键 App 管理菜单（隐藏、关闭当前窗口、退出、按住 Option 显示强制退出、取消）。
    func showAppActionMenu(for candidate: SwitcherCandidate, optionDown: Bool) {
        delegate?.panelDidOpenAppActionMenu()
        hideSwitcherPanel()
        hideAppActionMenu()

        let pointCocoa = NSEvent.mouseLocation
        let screen = ScreenLayout.screen(containingCocoaPoint: pointCocoa) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = screen else { return }

        let vis = screen.visibleFrame
        let width: CGFloat = 220
        let rowHeight: CGFloat = 30
        let padding: CGFloat = 8
        let appLabel = candidate.appName.isEmpty ? candidate.name : candidate.appName

        var items: [(title: String, action: AppManagementAction)] = [
            ("隐藏 \(appLabel)", .hide),
            ("关闭当前窗口", .closeWindow),
            ("退出 \(appLabel)", .quit),
        ]
        if optionDown {
            items.append(("强制退出 \(appLabel)", .forceQuit))
        }
        items.append(("取消", .cancel))

        let height = padding * 2 + CGFloat(items.count) * rowHeight
        let x = min(max(pointCocoa.x, vis.origin.x + 8), vis.origin.x + vis.width - width - 8)
        // 鼠标所在位置作为菜单左上角，转换为 Cocoa 左下角坐标并钳制到屏幕可见区内。
        let yTop = min(max(pointCocoa.y, vis.origin.y + height + 8), vis.origin.y + vis.height - 8)
        let y = yTop - height
        let rect = NSRect(x: x, y: y, width: width, height: height)

        let panel = Self.makeOverlayPanel(frame: rect)
        panel.acceptsMouseMovedEvents = true
        let menuView = AppActionMenuView(
            frame: NSRect(origin: .zero, size: rect.size),
            items: items,
            padding: padding,
            rowHeight: rowHeight
        ) { [weak self] action in
            guard let self = self else { return }
            self.hideAppActionMenu()
            self.delegate?.panelDidRequestAppAction(candidate, action: action)
        }
        panel.contentView = menuView
        panel.orderFrontRegardless()
        menuPanel = panel

        menuOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, let mPanel = self.menuPanel else { return }
            if !mPanel.frame.contains(NSEvent.mouseLocation) {
                self.hideAppActionMenu()
                self.delegate?.panelDidClickOutsideMenu()
            }
        }

        menuTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: false) { [weak self] _ in
            self?.hideAppActionMenu()
        }
    }

    // MARK: - 鼠标事件与拖拽状态机

    /// 处理主面板内鼠标移动/悬停。
    fileprivate func handleMouseMoved(atViewPoint pt: NSPoint) {
        if dragState != nil {
            updateAppDrag()
            return
        }
        guard let target = hitTarget(atViewPoint: pt), target.kind == .app else {
            return
        }
        if target.isCurrent, let cand = target.candidate {
            delegate?.panelDidSelectCandidate(at: target.index, isCurrentGroup: true, candidate: cand)
        }
    }

    /// 处理主面板内鼠标左键按下，初始化可能发生的跨屏拖拽。
    fileprivate func handleLeftMouseDown(atViewPoint pt: NSPoint) {
        guard let target = hitTarget(atViewPoint: pt),
              target.kind == .app,
              let cand = target.candidate,
              let sKey = target.screenKey else {
            return
        }

        let startCocoa = NSEvent.mouseLocation
        dragState = DragSessionState(
            candidate: cand,
            sourceScreenKey: sKey,
            startPointCocoa: startCocoa,
            tileFrameInScreenCocoa: target.frameOnScreenCocoa
        )
        startDragMonitors()
    }

    /// 处理主面板内鼠标左键抬起。
    fileprivate func handleLeftMouseUp(atViewPoint pt: NSPoint) {
        if dragState != nil {
            _ = finishAppDrag()
            return
        }

        guard let target = hitTarget(atViewPoint: pt) else { return }
        switch target.kind {
        case .toggleMaximize:
            delegate?.panelDidToggleMaximize()
        case .toggleMinimized:
            delegate?.panelDidToggleMinimized()
        case .app:
            if let cand = target.candidate {
                delegate?.panelDidConfirmCandidate(cand, index: target.index, isCurrentGroup: target.isCurrent)
            }
        }
    }

    /// 处理主面板内鼠标右键抬起，弹出 App 管理菜单。
    fileprivate func handleRightMouseUp(atViewPoint pt: NSPoint) {
        guard let target = hitTarget(atViewPoint: pt),
              target.kind == .app,
              let cand = target.candidate else {
            return
        }
        showAppActionMenu(for: cand, optionDown: EventTapManager.isOptionCurrentlyDown())
    }

    /// 持续更新跨屏拖拽与 Ghost 跟随。
    fileprivate func updateAppDrag() {
        guard let drag = dragState else { return }
        let point = NSEvent.mouseLocation
        let dx = point.x - drag.startPointCocoa.x
        let dy = point.y - drag.startPointCocoa.y

        if !drag.dragging && (dx * dx + dy * dy) < 144 {
            return
        }

        if !drag.dragging {
            drag.dragging = true
        }

        let target = dropTarget(atCocoaPoint: point)
        let targetKey = target?.key
        if drag.targetScreenKey != targetKey {
            drag.targetScreenKey = targetKey
            drag.targetScreen = target?.screen
            switcherView?.updateDragState(drag)
            switcherView?.needsDisplay = true
        }

        updateDragGhost(atCocoaPoint: point, drag: drag)
    }

    /// 结束拖拽并根据落点判定跨屏移动、普通点击或取消拖拽。
    @discardableResult
    func finishAppDrag() -> Bool {
        guard let drag = dragState else { return false }

        let wasDragging = drag.dragging
        let point = NSEvent.mouseLocation
        let wasClick = !wasDragging && drag.tileFrameInScreenCocoa.contains(point)
        let candidate = drag.candidate

        stopDragMonitors()
        hideDragGhost()
        dragState = nil
        switcherView?.updateDragState(nil)
        switcherView?.needsDisplay = true

        if wasDragging, let targetScreen = drag.targetScreen, drag.targetScreenKey != drag.sourceScreenKey {
            hideSwitcherPanel()
            delegate?.panelDidMoveCandidate(candidate, to: targetScreen)
            return true
        }

        if wasClick {
            delegate?.panelDidConfirmCandidate(candidate, index: nil, isCurrentGroup: false)
            return true
        }

        if wasDragging {
            delegate?.panelDidCancelDragRestoreSession()
            return true
        }

        return false
    }

    /// 安装全局/本地拖拽监听，避免鼠标拖出主面板后事件丢失。
    private func startDragMonitors() {
        stopDragMonitors()
        dragMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self = self, self.dragState != nil else { return }
            if event.type == .leftMouseDragged {
                self.updateAppDrag()
            } else if event.type == .leftMouseUp {
                _ = self.finishAppDrag()
            }
        }
        localDragMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self = self, self.dragState != nil else { return event }
            if event.type == .leftMouseDragged {
                self.updateAppDrag()
            } else if event.type == .leftMouseUp {
                _ = self.finishAppDrag()
            }
            return event
        }
    }

    /// 停止拖拽监听器。
    private func stopDragMonitors() {
        if let m = dragMouseMonitor {
            NSEvent.removeMonitor(m)
            dragMouseMonitor = nil
        }
        if let m = localDragMouseMonitor {
            NSEvent.removeMonitor(m)
            localDragMouseMonitor = nil
        }
    }

    /// 创建或更新跟随鼠标的半透明 App Ghost 浮窗，保持鼠标相对偏移不跳变。
    private func updateDragGhost(atCocoaPoint point: NSPoint, drag: DragSessionState) {
        let w = drag.tileFrameInScreenCocoa.width > 0 ? drag.tileFrameInScreenCocoa.width : 78
        let h = drag.tileFrameInScreenCocoa.height > 0 ? drag.tileFrameInScreenCocoa.height : 94
        let x = point.x - drag.offsetX
        let y = point.y - drag.offsetY
        let rect = NSRect(x: x, y: y, width: w, height: h)

        if let ghost = dragGhostPanel {
            ghost.setFrame(rect, display: true)
            ghost.orderFrontRegardless()
        } else {
            let panel = Self.makeOverlayPanel(frame: rect)
            let icon = WindowService.shared.icon(for: drag.candidate)
            let ghostView = DragGhostView(
                frame: NSRect(origin: .zero, size: rect.size),
                icon: icon,
                title: Self.truncateText(drag.candidate.name, limit: 12)
            )
            panel.contentView = ghostView
            panel.orderFrontRegardless()
            dragGhostPanel = panel
        }
    }

    // MARK: - 命中区域与辅助计算

    /// 重建面板内所有候选块、投放行和底部按钮的命中区域。
    private func rebuildHitTargets(
        panelRectCocoa: NSRect,
        groups: [ScreenGroup],
        itemWidth: CGFloat,
        panelPadding: CGFloat,
        rowHeight: CGFloat,
        panelWidth: CGFloat,
        panelHeight: CGFloat
    ) {
        clickTargets.removeAll()
        dropTargets.removeAll()

        /// 将 flipped 视图坐标转换为屏幕 Cocoa 坐标（左下角原点）。
        func viewRectToScreenCocoa(_ r: NSRect) -> NSRect {
            let cocoaY = panelRectCocoa.origin.y + (panelHeight - (r.origin.y + r.height))
            return NSRect(
                x: panelRectCocoa.origin.x + r.origin.x,
                y: cocoaY,
                width: r.width,
                height: r.height
            )
        }

        for (groupIndex, group) in groups.enumerated() {
            let rowY = panelPadding + CGFloat(groupIndex) * rowHeight
            let rowViewRect = NSRect(
                x: panelPadding,
                y: rowY,
                width: panelWidth - panelPadding * 2,
                height: rowHeight
            )
            dropTargets.append(DropTargetInfo(
                key: group.key,
                screen: group.screen,
                isCurrent: group.isCurrent,
                frameInView: rowViewRect,
                frameOnScreenCocoa: viewRectToScreenCocoa(rowViewRect)
            ))

            guard group.visibleEndIndex >= group.visibleStartIndex else { continue }
            for i in group.visibleStartIndex...group.visibleEndIndex {
                let candidate = group.candidates[i]
                let localIndex = i - group.visibleStartIndex
                let itemX = panelPadding + CGFloat(localIndex) * itemWidth
                let itemY = rowY + 22
                let tileRect = NSRect(x: itemX + 7, y: itemY, width: itemWidth - 14, height: 94)

                clickTargets.append(ClickTargetInfo(
                    id: "switcher-item-\(groupIndex)-\(i)",
                    kind: .app,
                    candidate: candidate,
                    index: i,
                    isCurrent: group.isCurrent,
                    screen: group.screen,
                    screenKey: group.key,
                    frameInView: tileRect,
                    frameOnScreenCocoa: viewRectToScreenCocoa(tileRect)
                ))
            }
        }

        let maxToggleRect = NSRect(
            x: panelPadding + 4,
            y: panelHeight - panelPadding - 44 - 3,
            width: panelWidth - panelPadding * 2,
            height: 24
        )
        clickTargets.append(ClickTargetInfo(
            id: "toggle-maximize-window-on-switch",
            kind: .toggleMaximize,
            candidate: nil,
            index: -1,
            isCurrent: false,
            screen: nil,
            screenKey: nil,
            frameInView: maxToggleRect,
            frameOnScreenCocoa: viewRectToScreenCocoa(maxToggleRect)
        ))

        let minToggleRect = NSRect(
            x: panelPadding + 4,
            y: panelHeight - panelPadding - 21 - 3,
            width: panelWidth - panelPadding * 2,
            height: 24
        )
        clickTargets.append(ClickTargetInfo(
            id: "toggle-show-minimized-windows",
            kind: .toggleMinimized,
            candidate: nil,
            index: -1,
            isCurrent: false,
            screen: nil,
            screenKey: nil,
            frameInView: minToggleRect,
            frameOnScreenCocoa: viewRectToScreenCocoa(minToggleRect)
        ))
    }

    private func hitTarget(atViewPoint pt: NSPoint) -> ClickTargetInfo? {
        return clickTargets.first(where: { $0.frameInView.contains(pt) })
    }

    private func dropTarget(atCocoaPoint pt: NSPoint) -> DropTargetInfo? {
        return dropTargets.first(where: { $0.frameOnScreenCocoa.contains(pt) })
    }

    /// 计算水平滚动可见窗口范围（与原 visibleRange 一致）。
    static func visibleRange(count: Int, selected: Int, maxVisible: Int) -> (Int, Int) {
        if count <= 0 { return (0, -1) }
        if count <= maxVisible {
            return (0, count - 1)
        }
        var startIndex = selected - (maxVisible / 2)
        if startIndex < 0 { startIndex = 0 }
        if startIndex + maxVisible > count {
            startIndex = count - maxVisible
        }
        return (startIndex, startIndex + maxVisible - 1)
    }

    /// 按字符数安全截断中英文文本。
    static func truncateText(_ text: String, limit: Int) -> String {
        if text.count <= limit {
            return text
        }
        let prefixCount = max(0, limit - 1)
        return String(text.prefix(prefixCount)) + "..."
    }

    /// 将多窗口标题拆分为最多两行，超出才加省略号。
    static func splitTextTwoLines(_ text: String, firstLimit: Int, secondLimit: Int) -> (String, String?) {
        if text.count <= firstLimit {
            return (text, nil)
        }
        let firstLine = String(text.prefix(firstLimit))
        let rest = String(text.dropFirst(firstLimit))
        if rest.isEmpty {
            return (firstLine, nil)
        }
        if rest.count > max(0, secondLimit - 1) {
            let second = String(rest.prefix(max(0, secondLimit - 1))) + "..."
            return (firstLine, second)
        }
        return (firstLine, rest)
    }

    /// 创建无边框、不抢焦点、跨 Space 可见的置顶浮窗。
    private static func makeOverlayPanel(frame: NSRect) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        return panel
    }
}

// MARK: - 自定义绘制视图

private struct SwitcherRenderModel {
    let panelWidth: CGFloat
    let panelHeight: CGFloat
    let panelPadding: CGFloat
    let itemWidth: CGFloat
    let rowHeight: CGFloat
    let groups: [ScreenGroup]
    let selectedIndex: Int
    let maximizeWindowOnSwitch: Bool
    let showMinimizedWindows: Bool
    var dragState: DragSessionState?
}

/// 主切换器画布视图（使用 flipped 坐标系与原 Hammerspoon hs.canvas 一一对应）。
private final class SwitcherCanvasView: NSView {
    weak var owner: SwitcherPanelController?
    private var model: SwitcherRenderModel?

    override var isFlipped: Bool { true }

    /// 更新当前待渲染模型。
    func updateRenderModel(_ model: SwitcherRenderModel) {
        self.model = model
    }

    /// 局部更新拖拽目标高亮状态。
    func updateDragState(_ drag: DragSessionState?) {
        self.model?.dragState = drag
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        owner?.handleMouseMoved(atViewPoint: pt)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        owner?.handleLeftMouseDown(atViewPoint: pt)
    }

    override func mouseDragged(with event: NSEvent) {
        owner?.updateAppDrag()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        owner?.handleLeftMouseUp(atViewPoint: pt)
    }

    override func rightMouseDown(with event: NSEvent) {
        // 接管右键按下，确保无边框浮窗能够稳定收到 rightMouseUp。
    }

    override func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        owner?.handleRightMouseUp(atViewPoint: pt)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let m = model else { return }

        // 1. 主面板背景（#141417, alpha 0.88, 圆角 18）
        let bgPath = NSBezierPath(roundedRect: bounds, xRadius: 18, yRadius: 18)
        NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.09, alpha: 0.88).setFill()
        bgPath.fill()

        // 2. 分屏渲染每一行
        for (groupIndex, group) in m.groups.enumerated() {
            let rowY = m.panelPadding + CGFloat(groupIndex) * m.rowHeight

            // 跨屏拖拽高亮框
            if let drag = m.dragState, drag.dragging, drag.targetScreenKey == group.key, drag.sourceScreenKey != group.key {
                let dropRect = NSRect(
                    x: m.panelPadding + 2,
                    y: rowY + 16,
                    width: m.panelWidth - m.panelPadding * 2 - 4,
                    height: m.rowHeight - 12
                )
                let strokePath = NSBezierPath(roundedRect: dropRect, xRadius: 14, yRadius: 14)
                strokePath.lineWidth = 2.2
                NSColor(calibratedRed: 0.22, green: 0.62, blue: 1.0, alpha: 0.95).setStroke()
                strokePath.stroke()
            }

            // 屏幕标题
            let titleAlpha: CGFloat = group.isCurrent ? 0.9 : 0.58
            drawText(
                group.title,
                in: NSRect(x: m.panelPadding + 8, y: rowY, width: m.panelWidth - m.panelPadding * 2 - 16, height: 18),
                fontSize: 12,
                color: NSColor(calibratedWhite: 1.0, alpha: titleAlpha),
                alignment: .left
            )

            // 右侧溢出计数
            if group.candidates.count > group.visibleEndIndex + 1 {
                drawText(
                    "\(group.visibleEndIndex + 1) / \(group.candidates.count)",
                    in: NSRect(x: m.panelPadding + 8, y: rowY, width: m.panelWidth - m.panelPadding * 2 - 16, height: 18),
                    fontSize: 10,
                    color: NSColor(calibratedWhite: 1.0, alpha: 0.42),
                    alignment: .right
                )
            }

            guard group.visibleEndIndex >= group.visibleStartIndex else { continue }
            for i in group.visibleStartIndex...group.visibleEndIndex {
                let candidate = group.candidates[i]
                let localIndex = i - group.visibleStartIndex
                let itemX = m.panelPadding + CGFloat(localIndex) * m.itemWidth
                let itemY = rowY + 22
                let selected = group.isCurrent && (i == m.selectedIndex)

                // 选中蓝底圆角高亮
                if selected {
                    let selRect = NSRect(x: itemX + 7, y: itemY, width: m.itemWidth - 14, height: 94)
                    let selPath = NSBezierPath(roundedRect: selRect, xRadius: 12, yRadius: 12)
                    NSColor(calibratedRed: 0.22, green: 0.46, blue: 0.95, alpha: 0.9).setFill()
                    selPath.fill()
                }

                // App 图标（48x48）
                let icon = WindowService.shared.icon(for: candidate)
                let iconRect = NSRect(x: itemX + 22, y: itemY + 10, width: 48, height: 48)
                icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)

                // 右上角状态角标（最小 / N窗）
                var badgeText: String?
                var badgeFill = NSColor(calibratedRed: 0.95, green: 0.42, blue: 0.12, alpha: selected ? 1.0 : 0.86)
                if candidate.isMinimized {
                    badgeText = "最小"
                    badgeFill = NSColor(calibratedRed: 0.36, green: 0.42, blue: 0.52, alpha: selected ? 1.0 : 0.86)
                } else if candidate.windowCount > 1 && !candidate.isWindowTile {
                    badgeText = "\(candidate.windowCount)窗"
                }

                if let badgeText = badgeText {
                    let badgeRect = NSRect(x: itemX + 52, y: itemY + 7, width: 28, height: 17)
                    let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 7, yRadius: 7)
                    badgeFill.setFill()
                    badgePath.fill()
                    drawCenteredBadgeText(
                        badgeText,
                        in: badgeRect,
                        fontSize: 9,
                        color: NSColor(calibratedWhite: 1.0, alpha: 0.95)
                    )
                }

                // 标题文字（单窗显示 App 名，多窗展开 tile 显示两行窗口标题）
                let labelFrame = NSRect(x: itemX + 4, y: itemY + 60, width: m.itemWidth - 8, height: 28)
                if candidate.isWindowTile {
                    let (firstLine, secondLine) = SwitcherPanelController.splitTextTwoLines(candidate.name, firstLimit: 15, secondLimit: 15)
                    let firstY = secondLine != nil ? labelFrame.origin.y : labelFrame.origin.y + 7
                    drawText(
                        firstLine,
                        in: NSRect(x: labelFrame.origin.x, y: firstY, width: labelFrame.width, height: 14),
                        fontSize: 9,
                        color: NSColor(calibratedWhite: 1.0, alpha: selected ? 1.0 : 0.82),
                        alignment: .center
                    )
                    if let secondLine = secondLine {
                        drawText(
                            secondLine,
                            in: NSRect(x: labelFrame.origin.x, y: labelFrame.origin.y + 13, width: labelFrame.width, height: 14),
                            fontSize: 9,
                            color: NSColor(calibratedWhite: 1.0, alpha: selected ? 0.95 : 0.72),
                            alignment: .center
                        )
                    }
                } else {
                    drawText(
                        SwitcherPanelController.truncateText(candidate.name, limit: 12),
                        in: NSRect(x: labelFrame.origin.x, y: labelFrame.origin.y + 6, width: labelFrame.width, height: 18),
                        fontSize: 11,
                        color: NSColor(calibratedWhite: 1.0, alpha: selected ? 1.0 : 0.78),
                        alignment: .center
                    )
                }

                // 当前屏幕行 1-9 数字直达角标
                let digit = localIndex + 1
                if group.isCurrent && digit <= 9 {
                    let digitRect = NSRect(x: itemX + 14, y: itemY + 7, width: 17, height: 17)
                    let digitPath = NSBezierPath(roundedRect: digitRect, xRadius: 7, yRadius: 7)
                    NSColor(calibratedWhite: 0.0, alpha: selected ? 0.36 : 0.5).setFill()
                    digitPath.fill()
                    drawCenteredBadgeText(
                        "\(digit)",
                        in: digitRect,
                        fontSize: 10,
                        color: NSColor(calibratedWhite: 1.0, alpha: 0.9)
                    )
                }
            }
        }

        // 3. 底部两个持久化复选开关
        drawFooterToggle(
            y: m.panelHeight - m.panelPadding - 44,
            panelPadding: m.panelPadding,
            panelWidth: m.panelWidth,
            checked: m.maximizeWindowOnSwitch,
            label: "自动铺满可用区域    M 切换"
        )
        drawFooterToggle(
            y: m.panelHeight - m.panelPadding - 21,
            panelPadding: m.panelPadding,
            panelWidth: m.panelWidth,
            checked: m.showMinimizedWindows,
            label: "显示最小化窗口    I 切换"
        )
    }

    /// 绘制底部复选框与说明文字。
    private func drawFooterToggle(
        y: CGFloat,
        panelPadding: CGFloat,
        panelWidth: CGFloat,
        checked: Bool,
        label: String
    ) {
        let boxRect = NSRect(x: panelPadding + 8, y: y + 2, width: 16, height: 16)
        let boxPath = NSBezierPath(roundedRect: boxRect, xRadius: 4, yRadius: 4)
        boxPath.lineWidth = 1.4
        NSColor(calibratedWhite: 1.0, alpha: 0.55).setStroke()
        boxPath.stroke()

        if checked {
            drawCenteredBadgeText(
                "✓",
                in: NSRect(x: panelPadding + 8, y: y, width: 16, height: 18),
                fontSize: 13,
                color: NSColor(calibratedWhite: 1.0, alpha: 0.9)
            )
        }

        drawText(
            label,
            in: NSRect(x: panelPadding + 32, y: y + 1, width: panelWidth - panelPadding * 2 - 40, height: 18),
            fontSize: 11,
            color: NSColor(calibratedWhite: 1.0, alpha: 0.58),
            alignment: .left
        )
    }

    /// 通用文本绘制辅助方法。
    private func drawText(
        _ text: String,
        in rect: NSRect,
        fontSize: CGFloat,
        color: NSColor,
        alignment: NSTextAlignment
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byClipping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }

    /// 垂直水平居中绘制角标文字。
    private func drawCenteredBadgeText(_ text: String, in rect: NSRect, fontSize: CGFloat, color: NSColor) {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let sz = (text as NSString).size(withAttributes: attrs)
        let drawRect = NSRect(
            x: rect.origin.x + (rect.width - sz.width) / 2,
            y: rect.origin.y + (rect.height - sz.height) / 2,
            width: sz.width,
            height: sz.height
        )
        (text as NSString).draw(in: drawRect, withAttributes: attrs)
    }
}

/// 跨屏拖拽时跟随鼠标的半透明 Ghost 视图。
private final class DragGhostView: NSView {
    private let icon: NSImage
    private let title: String

    override var isFlipped: Bool { true }

    init(frame: NSRect, icon: NSImage, title: String) {
        self.icon = icon
        self.title = title
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14)
        NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.09, alpha: 0.72).setFill()
        path.fill()

        let iconRect = NSRect(x: (bounds.width - 48) / 2, y: 10, width: 48, height: 48)
        icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byClipping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: 0.86),
            .paragraphStyle: paragraph,
        ]
        let labelRect = NSRect(x: 4, y: bounds.height - 26, width: bounds.width - 8, height: 18)
        (title as NSString).draw(in: labelRect, withAttributes: attrs)
    }
}

/// 右键 App 管理菜单视图（样式与原 Hammerspoon 自绘菜单一致）。
private final class AppActionMenuView: NSView {
    private let items: [(title: String, action: AppManagementAction)]
    private let padding: CGFloat
    private let rowHeight: CGFloat
    private let onSelect: (AppManagementAction) -> Void
    private var hoveredIndex: Int?

    override var isFlipped: Bool { true }

    init(
        frame: NSRect,
        items: [(title: String, action: AppManagementAction)],
        padding: CGFloat,
        rowHeight: CGFloat,
        onSelect: @escaping (AppManagementAction) -> Void
    ) {
        self.items = items
        self.padding = padding
        self.rowHeight = rowHeight
        self.onSelect = onSelect
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let idx = rowIndex(at: pt)
        if hoveredIndex != idx {
            hoveredIndex = idx
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil {
            hoveredIndex = nil
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let idx = rowIndex(at: pt), idx >= 0, idx < items.count {
            onSelect(items[idx].action)
        }
    }

    private func rowIndex(at pt: NSPoint) -> Int? {
        guard pt.x >= padding, pt.x <= bounds.width - padding else { return nil }
        let idx = Int(floor((pt.y - padding) / rowHeight))
        guard idx >= 0, idx < items.count else { return nil }
        return idx
    }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.09, alpha: 0.94).setFill()
        bg.fill()

        for (index, item) in items.enumerated() {
            let rowY = padding + CGFloat(index) * rowHeight
            if hoveredIndex == index {
                let hoverRect = NSRect(x: padding, y: rowY + 2, width: bounds.width - padding * 2, height: rowHeight - 4)
                let hoverPath = NSBezierPath(roundedRect: hoverRect, xRadius: 7, yRadius: 7)
                NSColor(calibratedRed: 0.22, green: 0.46, blue: 0.95, alpha: 0.78).setFill()
                hoverPath.fill()
            }

            let alpha: CGFloat = (item.action == .forceQuit) ? 0.95 : 0.84
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: alpha),
            ]
            let textRect = NSRect(x: padding + 8, y: rowY + 7, width: bounds.width - padding * 2 - 16, height: 18)
            (item.title as NSString).draw(in: textRect, withAttributes: attrs)
        }
    }
}

/// 短暂 HUD 提示视图。
private final class ToastView: NSView {
    private let message: String

    init(frame: NSRect, message: String) {
        self.message = message
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.09, alpha: 0.88).setFill()
        bg.fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: 0.94),
        ]
        let sz = (message as NSString).size(withAttributes: attrs)
        let rect = NSRect(
            x: (bounds.width - sz.width) / 2,
            y: (bounds.height - sz.height) / 2,
            width: sz.width,
            height: sz.height
        )
        (message as NSString).draw(in: rect, withAttributes: attrs)
    }
}
