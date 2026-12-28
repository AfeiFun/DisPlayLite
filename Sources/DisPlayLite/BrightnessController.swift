import AppKit
import CBridge

struct ExternalDisplay: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    var brightness: Float // 0...1
}

/// 通过 DDC/CI 调外接显示器亮度。通信很慢，全部放在后台队列。
final class BrightnessController {
    /// 在主线程触发。
    var onChange: (([ExternalDisplay]) -> Void)?

    private struct Channel {
        let service: CFTypeRef
        let max: UInt16
    }

    private static let brightnessCode: UInt8 = 0x10
    private let queue = DispatchQueue(label: "displaylite.ddc", qos: .userInitiated)
    private var channels: [CGDirectDisplayID: Channel] = [:] // 只在 queue 上访问
    private var pendingScan: DispatchWorkItem?               // 只在主线程访问

    private let lock = NSLock()
    private var targets: [CGDirectDisplayID: Float] = [:]    // 由 lock 保护

    /// 显示器刚接上或唤醒时还不能响应 DDC，需要延迟再扫描。主线程调用。
    func scan(after delay: TimeInterval = 0) {
        pendingScan?.cancel()
        let screens = NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
            guard let id = screen.displayID, CGDisplayIsBuiltin(id) == 0 else { return nil }
            return (id, screen.localizedName)
        }
        let work = DispatchWorkItem { [self] in
            var found: [ExternalDisplay] = []
            var channels: [CGDirectDisplayID: Channel] = [:]
            for (id, name) in screens {
                guard let service = dl_ddc_open(id) else { continue }
                var current: UInt16 = 0, max: UInt16 = 0
                guard dl_ddc_read(service, Self.brightnessCode, &current, &max) else { continue }
                channels[id] = Channel(service: service, max: max)
                found.append(ExternalDisplay(id: id, name: name, brightness: Float(current) / Float(max)))
            }
            self.channels = channels
            DispatchQueue.main.async { [self] in onChange?(found) }
        }
        pendingScan = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 拖动滑块时请求很密，只发送最新的值，中间的跳过。
    func set(_ value: Float, for id: CGDirectDisplayID) {
        lock.lock()
        let queued = targets.updateValue(value, forKey: id) != nil
        lock.unlock()
        guard !queued else { return }
        queue.async { [self] in
            lock.lock()
            let latest = targets.removeValue(forKey: id)
            lock.unlock()
            guard let latest, let channel = channels[id] else { return }
            let raw = UInt16((latest * Float(channel.max)).rounded())
            _ = dl_ddc_write(channel.service, Self.brightnessCode, raw)
            confirm(raw, on: channel, for: id)
        }
    }

    /// 显示器偶尔会漏掉间隔太近的指令，但写入接口仍返回成功，所以停手后要读回核对。
    private func confirm(_ raw: UInt16, on channel: Channel, for id: CGDirectDisplayID) {
        for _ in 0..<3 {
            usleep(80_000)
            lock.lock()
            let superseded = targets[id] != nil
            lock.unlock()
            guard !superseded else { return } // 还有更新的值在排队，由它负责核对

            var current: UInt16 = 0, max: UInt16 = 0
            if dl_ddc_read(channel.service, Self.brightnessCode, &current, &max), current == raw { return }
            _ = dl_ddc_write(channel.service, Self.brightnessCode, raw)
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
