import AppKit

/// 拦截键盘上的音量键和亮度键，需要“辅助功能”权限。
final class MediaKeys {
    enum Key { case volumeUp, volumeDown, mute, brightnessUp, brightnessDown }

    /// 返回 true 表示已处理，系统不再收到这次按键。`isDown` 为 false 时是松开。
    var handler: ((Key, _ isDown: Bool, _ isRepeat: Bool, _ fine: Bool) -> Bool)?

    private var tap: CFMachPort?
    var isActive: Bool { tap != nil }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func promptForTrust() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    func start() {
        guard tap == nil, Self.isTrusted else { return }
        // 14 = NX_SYSDEFINED，媒体键走这个类型；部分键盘的亮度键是普通按键。
        let mask = CGEventMask(1 << 14)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, info in
            let keys = Unmanaged<MediaKeys>.fromOpaque(info!).takeUnretainedValue()
            return keys.process(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        self.tap = tap
    }

    private func process(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false

        case .keyDown, .keyUp:
            let key: Key
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 144: key = .brightnessUp
            case 145: key = .brightnessDown
            default: return false
            }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            return handler?(key, type == .keyDown, isRepeat, isFine(event.flags)) ?? false

        default:
            guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return false }
            let key: Key
            switch (ns.data1 & 0xFFFF_0000) >> 16 {
            case 0: key = .volumeUp
            case 1: key = .volumeDown
            case 2: key = .brightnessUp
            case 3: key = .brightnessDown
            case 7: key = .mute
            default: return false
            }
            let isDown = (ns.data1 & 0xFF00) >> 8 == 0x0A
            return handler?(key, isDown, ns.data1 & 1 != 0, isFine(event.flags)) ?? false
        }
    }

    /// 与系统一致：按住 Option + Shift 时每次只调四分之一格。
    private func isFine(_ flags: CGEventFlags) -> Bool {
        flags.contains(.maskShift) && flags.contains(.maskAlternate)
    }
}
