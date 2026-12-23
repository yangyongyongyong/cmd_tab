import Cocoa
import CoreGraphics
import ApplicationServices

/// 已连接显示器的描述信息，供 UI 选择器与固定屏幕策略使用。
struct ConnectedScreenInfo: Identifiable, Hashable {
    let key: String
    let name: String
    let isPrimary: Bool
    let width: Int
    let height: Int

    var id: String { key }

    /// 格式化展示名称（例如 "T24s-28 (1920×1080)" 或 "Built-in Retina Display · 主屏"）。
    var displayTitle: String {
        let res = "\(width)×\(height)"
        return isPrimary ? "\(name)（主屏 · \(res)）" : "\(name)（\(res)）"
    }
}

/// 屏幕布局与坐标系工具，统一 Cocoa（左下角原点）与 CG/AX（左上角原点）坐标。
enum ScreenLayout {
    /// 获取主屏幕高度，用于 Cocoa 与 CoreGraphics 坐标系互转。
    static func primaryScreenHeight() -> CGFloat {
        return NSScreen.screens.first?.frame.height ?? 0
    }

    /// 获取屏幕稳定唯一标识（优先使用 CGDisplayUUID，保证多屏顺序与 MRU 一致）。
    static func screenKey(for screen: NSScreen?) -> String? {
        guard let screen = screen else { return nil }
        if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            let displayID = CGDirectDisplayID(number.uint32Value)
            if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() {
                return CFUUIDCreateString(nil, uuid) as String
            }
            return String(displayID)
        }
        return screen.localizedName
    }

    /// 根据稳定标识查找当前已连接的 NSScreen。
    static func screen(forKey key: String) -> NSScreen? {
        guard !key.isEmpty else { return nil }
        for screen in NSScreen.screens {
            if screenKey(for: screen) == key {
                return screen
            }
        }
        return nil
    }

    /// 获取“指定固定屏幕”默认目标（优先本机内建显示器，若无则回退为主屏）。
    static func defaultFixedScreenInfo() -> ConnectedScreenInfo? {
        let screens = NSScreen.screens
        let primaryKey = screenKey(for: screens.first)
        for screen in screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                let displayID = CGDirectDisplayID(number.uint32Value)
                if CGDisplayIsBuiltin(displayID) != 0, let key = screenKey(for: screen) {
                    return ConnectedScreenInfo(
                        key: key,
                        name: screen.localizedName,
                        isPrimary: key == primaryKey,
                        width: Int(screen.frame.width),
                        height: Int(screen.frame.height)
                    )
                }
            }
        }
        return connectedScreenInfos().first
    }

    /// 枚举当前全部已连接屏幕及其展示信息（主屏排在最前，其余按物理位置排序）。
    static func connectedScreenInfos() -> [ConnectedScreenInfo] {
        let screens = NSScreen.screens
        let primaryKey = screenKey(for: screens.first)
        var infos: [ConnectedScreenInfo] = []
        for screen in screens {
            guard let key = screenKey(for: screen) else { continue }
            infos.append(ConnectedScreenInfo(
                key: key,
                name: screen.localizedName,
                isPrimary: key == primaryKey,
                width: Int(screen.frame.width),
                height: Int(screen.frame.height)
            ))
        }
        return infos
    }

    /// 检测当前 Dock 栏所在的屏幕（依次尝试 AXList 坐标、CGWindowList Dock 层窗口、visibleFrame 边缘差）。
    static func dockScreen() -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        if screens.count == 1 {
            return screens.first
        }

        if let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            let dockPID = dockApp.processIdentifier

            // 1. 优先通过 Dock 的 AXList 子元素坐标定位（在多屏动态切换 Dock 所在屏时也能实时反映当前屏幕）。
            if AXIsProcessTrusted() {
                let dockAX = AXUIElementCreateApplication(dockPID)
                AXUIElementSetMessagingTimeout(dockAX, 0.08)
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(dockAX, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children {
                        var roleRef: CFTypeRef?
                        _ = AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef)
                        if (roleRef as? String) == (kAXListRole as String) {
                            var posRef: CFTypeRef?
                            var sizeRef: CFTypeRef?
                            if AXUIElementCopyAttributeValue(child, kAXPositionAttribute as CFString, &posRef) == .success,
                               AXUIElementCopyAttributeValue(child, kAXSizeAttribute as CFString, &sizeRef) == .success,
                               let posVal = posRef,
                               let sizeVal = sizeRef {
                                var pt = CGPoint.zero
                                var sz = CGSize.zero
                                if AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
                                   AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz),
                                   sz.width > 0, sz.height > 0 {
                                    let rect = CGRect(origin: pt, size: sz)
                                    if let matched = screen(containingCGRect: rect) {
                                        return matched
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // 2. 回退使用 WindowServer 中 Dock 进程 layer=20 且名为 "Dock" 的可见窗口。
            let cgList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            for entry in cgList {
                guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid == dockPID,
                      let layer = entry[kCGWindowLayer as String] as? Int, layer == 20,
                      let name = entry[kCGWindowName as String] as? String, name == "Dock",
                      let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                      let cgBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      cgBounds.width > 0, cgBounds.height > 0 else {
                    continue
                }
                if let matched = screen(containingCGRect: cgBounds) {
                    return matched
                }
            }
        }

        // 3. 回退根据屏幕底/左/右边缘的 Dock 预留空间判断（适用于未开启自动隐藏时）。
        for screen in screens {
            let f = screen.frame
            let vf = screen.visibleFrame
            if (vf.minY - f.minY) > 4 || (vf.minX - f.minX) > 4 || (f.maxX - vf.maxX) > 4 {
                return screen
            }
        }

        return screens.first ?? NSScreen.main
    }

    /// 将 Cocoa 矩形（左下角原点）转换为 CG/AX 矩形（主屏左上角原点）。
    static func cocoaToCG(_ rect: NSRect) -> CGRect {
        let primaryH = primaryScreenHeight()
        return CGRect(
            x: rect.origin.x,
            y: primaryH - (rect.origin.y + rect.size.height),
            width: rect.size.width,
            height: rect.size.height
        )
    }

    /// 将 CG/AX 矩形（主屏左上角原点）转换为 Cocoa 矩形（左下角原点）。
    static func cgToCocoa(_ rect: CGRect) -> NSRect {
        let primaryH = primaryScreenHeight()
        return NSRect(
            x: rect.origin.x,
            y: primaryH - (rect.origin.y + rect.size.height),
            width: rect.size.width,
            height: rect.size.height
        )
    }

    /// 将 Cocoa 点转换为 CG/AX 点。
    static func cocoaPointToCG(_ point: NSPoint) -> CGPoint {
        let primaryH = primaryScreenHeight()
        return CGPoint(x: point.x, y: primaryH - point.y)
    }

    /// 将 CG/AX 点转换为 Cocoa 点。
    static func cgPointToCocoa(_ point: CGPoint) -> NSPoint {
        let primaryH = primaryScreenHeight()
        return NSPoint(x: point.x, y: primaryH - point.y)
    }

    /// 返回屏幕完整区域（CG 坐标系，对应 Hammerspoon screen:fullFrame）。
    static func cgFullFrame(of screen: NSScreen) -> CGRect {
        return cocoaToCG(screen.frame)
    }

    /// 返回屏幕可用区域，排除菜单栏与 Dock（CG 坐标系，对应 Hammerspoon screen:frame）。
    static func cgVisibleFrame(of screen: NSScreen) -> CGRect {
        return cocoaToCG(screen.visibleFrame)
    }

    /// 根据 CG 坐标系中的窗口矩形查找重叠面积最大的屏幕。
    static func screen(containingCGRect rect: CGRect) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for screen in screens {
            let full = cgFullFrame(of: screen)
            let inter = full.intersection(rect)
            if !inter.isNull && !inter.isEmpty {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestScreen = screen
                }
            }
        }
        if let best = bestScreen {
            return best
        }

        let center = CGPoint(x: rect.midX, y: rect.midY)
        return screen(containingCGPoint: center) ?? NSScreen.main ?? screens.first
    }

    /// 根据 CG 坐标系中的点查找所属屏幕。
    static func screen(containingCGPoint point: CGPoint) -> NSScreen? {
        for screen in NSScreen.screens {
            if cgFullFrame(of: screen).contains(point) {
                return screen
            }
        }
        return nil
    }

    /// 根据 Cocoa 坐标系中的点查找所属屏幕（如 NSEvent.mouseLocation），边缘 1px 未命中时回退最近屏幕。
    static func screen(containingCocoaPoint point: NSPoint) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        for screen in screens {
            if screen.frame.contains(point) {
                return screen
            }
        }

        // 处理鼠标贴近屏幕右上边缘（如 x == maxX 或 y == maxY）导致半开区间 contains 返回 false 的情况。
        var nearest: NSScreen?
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        for screen in screens {
            let f = screen.frame
            let clampedX = min(max(point.x, f.minX), f.maxX)
            let clampedY = min(max(point.y, f.minY), f.maxY)
            let dx = point.x - clampedX
            let dy = point.y - clampedY
            let distSq = dx * dx + dy * dy
            if distSq < bestDistSq {
                bestDistSq = distSq
                nearest = screen
            }
        }
        return nearest
    }

    /// 计算两段一维区间的重叠长度。
    static func axisOverlap(startA: CGFloat, sizeA: CGFloat, startB: CGFloat, sizeB: CGFloat) -> CGFloat {
        return max(0, min(startA + sizeA, startB + sizeB) - max(startA, startB))
    }

    /// 判断多显示器是否为纯上下堆叠排列（与原 Hammerspoon screensAreVerticallyStacked 算法一致）。
    static func screensAreVerticallyStacked(_ screens: [NSScreen]) -> Bool {
        guard screens.count >= 2 else { return false }

        var verticalPairs = 0
        var horizontalPairs = 0
        for i in 0..<(screens.count - 1) {
            for j in (i + 1)..<screens.count {
                let a = cgFullFrame(of: screens[i])
                let b = cgFullFrame(of: screens[j])
                let xOverlap = axisOverlap(startA: a.origin.x, sizeA: a.width, startB: b.origin.x, sizeB: b.width)
                let yOverlap = axisOverlap(startA: a.origin.y, sizeA: a.height, startB: b.origin.y, sizeB: b.height)
                let xRatio = xOverlap / max(1, min(a.width, b.width))
                let yRatio = yOverlap / max(1, min(a.height, b.height))

                if xRatio > 0.25 && yRatio <= 0.25 {
                    verticalPairs += 1
                } else if yRatio > 0.25 && xRatio <= 0.25 {
                    horizontalPairs += 1
                }
            }
        }

        return verticalPairs > 0 && horizontalPairs == 0
    }

    /// 按物理位置从上到下、从左到右比较两个屏幕（CG 坐标系）。
    static func screenPositionLessThan(_ a: NSScreen, _ b: NSScreen) -> Bool {
        let frameA = cgFullFrame(of: a)
        let frameB = cgFullFrame(of: b)
        if abs(frameA.origin.y - frameB.origin.y) > 8 {
            return frameA.origin.y < frameB.origin.y
        }
        return frameA.origin.x < frameB.origin.x
    }

    /// 判断两个矩形在容差内是否几乎相等。
    static func framesAlmostEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2) -> Bool {
        return abs(a.origin.x - b.origin.x) <= tolerance
            && abs(a.origin.y - b.origin.y) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }
}
