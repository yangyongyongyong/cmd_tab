import Cocoa
import CoreGraphics
import ApplicationServices
import Carbon
import os

private let tapLog = Logger(subsystem: "com.luca.cmdtab", category: "EventTap")

/// 事件拦截回调协议，由 SwitcherController 实现状态机响应。
protocol EventTapDelegate: AnyObject {
    var isSwitcherSessionActive: Bool { get }
    var isSwitcherOverlayVisible: Bool { get }
    func eventTapDidTriggerSwitch(reverse: Bool)
    func eventTapDidReleaseSwitchKey()
    func eventTapDidReleaseCommand()
    func eventTapDidPressEscape()
    func eventTapDidPressReturn()
    func eventTapDidPressDigit(_ digit: Int)
    func eventTapDidPressToggleMaximize()
    func eventTapDidPressToggleMinimized()
    func eventTapDidPressArrow(up: Bool)
}

/// 负责直接拦截系统 Cmd+Tab / Cmd+Shift+Tab 及切换期间快捷键的原生 CGEventTap 管理器。
final class EventTapManager {
    enum TapMode: String {
        case disabled = "已关闭（使用系统原生 Cmd+Tab）"
        case hid = "运行中（HID 事件层拦截）"
        case session = "运行中（Session 事件层拦截）"
        case missingPermission = "未授权（需要辅助功能权限）"
    }

    static let shared = EventTapManager()

    weak var delegate: EventTapDelegate?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private(set) var currentMode: TapMode = .disabled
    private var lastTapEnabledState = false
    private var swallowNextTabKeyUp = false

    private static let keyCodeTab: Int64 = 48
    private static let keyCodeReturn: Int64 = 36
    private static let keyCodeKeypadEnter: Int64 = 76
    private static let keyCodeEscape: Int64 = 53
    private static let keyCodeI: Int64 = 34
    private static let keyCodeM: Int64 = 46
    private static let keyCodeUp: Int64 = 126
    private static let keyCodeDown: Int64 = 125

    private static let digitByKeyCode: [Int64: Int] = [
        18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
        83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6, 89: 7, 91: 8, 92: 9,
    ]

    private init() {}

    /// 根据服务开关决定开启或完全关闭 CGEventTap（关闭后系统原生 Cmd+Tab 立即生效）。
    @discardableResult
    func syncWithServiceEnabled(_ enabled: Bool) -> TapMode {
        if !enabled {
            stop()
            currentMode = .disabled
            return currentMode
        }

        if let tap = eventTap, CGEvent.tapIsEnabled(tap: tap) {
            return currentMode
        }

        return start()
    }

    /// 创建并启动 CGEventTap（优先使用 kCGHIDEventTap，失败时回退 kCGSessionEventTap）。
    @discardableResult
    func start() -> TapMode {
        stop()

        guard AXIsProcessTrusted() else {
            currentMode = .missingPermission
            return currentMode
        }

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
            | CGEventMask(1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            guard let refcon = refcon else {
                return Unmanaged.passUnretained(event)
            }
            let manager = Unmanaged<EventTapManager>.fromOpaque(refcon).takeUnretainedValue()
            return manager.handleCGEvent(proxy: proxy, type: type, event: event)
        }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        var chosenMode: TapMode = .hid
        var tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        )

        if tap == nil {
            chosenMode = .session
            tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: userInfo
            )
        }

        guard let createdTap = tap else {
            currentMode = .missingPermission
            return currentMode
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, createdTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: createdTap, enable: true)

        self.eventTap = createdTap
        self.runLoopSource = source
        self.currentMode = chosenMode
        self.lastTapEnabledState = true
        tapLog.notice("EventTap started: \(chosenMode.rawValue, privacy: .public)")
        return chosenMode
    }

    /// 彻底移除并释放 CGEventTap，恢复系统原生事件通路。
    func stop() {
        swallowNextTabKeyUp = false
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if self.eventTap != nil {
            tapLog.notice("EventTap stopped")
        }
        eventTap = nil
        runLoopSource = nil
        lastTapEnabledState = false
    }

    /// 查询底层 CGEventTap 当前是否处于活跃可用状态。
    var isTapEnabled: Bool {
        guard let tap = eventTap else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    /// 检测系统当前是否处于安全键盘输入（Secure Input）状态。
    var isSecureInputEnabled: Bool {
        return IsSecureEventInputEnabled()
    }

    /// 判断当前硬件状态中 Command 键是否处于按下状态。
    static func isCommandCurrentlyDown() -> Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        if flags.contains(.maskCommand) {
            return true
        }
        return NSEvent.modifierFlags.contains(.command)
    }

    /// 判断当前硬件状态中 Option 键是否处于按下状态。
    static func isOptionCurrentlyDown() -> Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        if flags.contains(.maskAlternate) {
            return true
        }
        return NSEvent.modifierFlags.contains(.option)
    }

    /// 判断当前是否有任意鼠标按键按下。
    static func isAnyMouseButtonDown() -> Bool {
        return NSEvent.pressedMouseButtons != 0
    }

    /// 事件回调核心逻辑：保持极低耗时，重活统一派发到主队列异步执行。
    private func handleCGEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapLog.warning("EventTap disabled by system (type=\(type.rawValue)), re-enabling=\(AppSettings.shared.serviceEnabled)")
            if AppSettings.shared.serviceEnabled, let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard AppSettings.shared.serviceEnabled, let delegate = delegate else {
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .keyDown && keyCode == Self.keyCodeEscape {
            if delegate.isSwitcherSessionActive || delegate.isSwitcherOverlayVisible {
                DispatchQueue.main.async {
                    delegate.eventTapDidPressEscape()
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown && keyCode == Self.keyCodeTab {
            let hasCommand = flags.contains(.maskCommand)
            let hasOtherBlockingMod = flags.contains(.maskControl) || flags.contains(.maskAlternate)
            if hasCommand && !hasOtherBlockingMod {
                let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                swallowNextTabKeyUp = true
                if !isAutorepeat {
                    let reverse = flags.contains(.maskShift)
                    DispatchQueue.main.async {
                        delegate.eventTapDidTriggerSwitch(reverse: reverse)
                    }
                }
                return nil
            }
        }

        if type == .keyUp && keyCode == Self.keyCodeTab {
            if swallowNextTabKeyUp || delegate.isSwitcherSessionActive {
                swallowNextTabKeyUp = false
                DispatchQueue.main.async {
                    delegate.eventTapDidReleaseSwitchKey()
                }
                return nil
            }
        }

        guard delegate.isSwitcherSessionActive else {
            return Unmanaged.passUnretained(event)
        }

        if type == .flagsChanged {
            if !flags.contains(.maskCommand) {
                DispatchQueue.main.async {
                    delegate.eventTapDidReleaseCommand()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            if keyCode == Self.keyCodeM {
                DispatchQueue.main.async {
                    delegate.eventTapDidPressToggleMaximize()
                }
                return nil
            }
            if keyCode == Self.keyCodeI {
                DispatchQueue.main.async {
                    delegate.eventTapDidPressToggleMinimized()
                }
                return nil
            }
            if keyCode == Self.keyCodeReturn || keyCode == Self.keyCodeKeypadEnter {
                DispatchQueue.main.async {
                    delegate.eventTapDidPressReturn()
                }
                return nil
            }
            if keyCode == Self.keyCodeUp || keyCode == Self.keyCodeDown {
                let isUp = (keyCode == Self.keyCodeUp)
                DispatchQueue.main.async {
                    delegate.eventTapDidPressArrow(up: isUp)
                }
                return nil
            }
            if let digit = Self.digitByKeyCode[keyCode] {
                DispatchQueue.main.async {
                    delegate.eventTapDidPressDigit(digit)
                }
                return nil
            }
        }

        return Unmanaged.passUnretained(event)
    }
}
