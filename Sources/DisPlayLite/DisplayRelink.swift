import AppKit

/// 让显示器重新协商视频信号，用来恢复没有启动的声音通道。
/// 做法是临时换一档刷新率再换回来，期间该显示器会黑屏一两秒。
enum DisplayRelink {
    /// 找到声音设备所在的显示器。两边的名称可能不同，所以比对 EDID 里的厂商和产品编号：
    /// 设备 UID 以“厂商-产品”开头，其中产品编号的字节顺序与 CoreGraphics 相反。
    static func display(forAudioUID uid: String) -> CGDirectDisplayID? {
        let matches = NSScreen.screens.compactMap(\.displayID).filter { id in
            guard CGDisplayIsBuiltin(id) == 0 else { return false }
            let vendor = UInt16(truncatingIfNeeded: CGDisplayVendorNumber(id))
            let product = UInt16(truncatingIfNeeded: CGDisplayModelNumber(id)).byteSwapped
            return uid.uppercased().hasPrefix(String(format: "%04X%04X-", vendor, product))
        }
        return matches.count == 1 ? matches[0] : nil // 两台同型号时无法区分，不冒险
    }

    static func isAvailable(for display: CGDirectDisplayID) -> Bool {
        CGDisplayCopyDisplayMode(display).flatMap { alternative(to: $0, on: display) } != nil
    }

    /// 在主线程调用；`done` 也在主线程，参数表示原来的显示模式是否已恢复。
    static func run(_ display: CGDirectDisplayID, done: @escaping (Bool) -> Void) {
        guard let original = CGDisplayCopyDisplayMode(display),
              let other = alternative(to: original, on: display),
              apply(other, to: display)
        else { return done(false) }

        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            var restored = apply(original, to: display)
            if !restored {
                CGRestorePermanentDisplayConfiguration()
                restored = CGDisplayCopyDisplayMode(display)?.refreshRate == original.refreshRate
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { done(restored) }
        }
    }

    /// 分辨率和缩放都不变，只换刷新率，这样窗口不会移位。优先选 60Hz。
    private static func alternative(to current: CGDisplayMode, on display: CGDirectDisplayID) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode] ?? []
        return modes
            .filter {
                $0.width == current.width && $0.height == current.height
                    && $0.pixelWidth == current.pixelWidth && $0.pixelHeight == current.pixelHeight
                    && $0.isUsableForDesktopGUI() && abs($0.refreshRate - current.refreshRate) > 1
            }
            .min { abs($0.refreshRate - 60) < abs($1.refreshRate - 60) }
    }

    /// 只在本应用运行期间生效，不写入系统设置；万一中途退出，系统会自动还原。
    private static func apply(_ mode: CGDisplayMode, to display: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        guard CGConfigureDisplayWithDisplayMode(config, display, mode, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forAppOnly) == .success
    }
}
