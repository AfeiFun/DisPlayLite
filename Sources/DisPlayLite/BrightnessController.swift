import AppKit
import CBridge
import os

struct Display: Identifiable, Equatable {
    enum Link: Equatable {
        case connecting   // 还没读到亮度，正在重试
        case ready
        case unresponsive // 试了多次仍没有回应，重试间隔已拉长
        case unsupported
    }

    let id: CGDirectDisplayID
    let name: String
    let isBuiltin: Bool
    var brightness: Float = 0 // 0...1，仅 ready 时有意义
    var link: Link = .connecting
}

/// 调节所有显示器的亮度：外接的走 DDC/CI，内置屏幕走系统接口。通信很慢，全部放在后台队列。
///
/// 显示器刚接上或唤醒时，往往要过一会儿才回应 DDC。所以已连接的显示器始终保留在列表里，
/// 读不到亮度就继续重试，不能当作没有这台显示器。
final class BrightnessController {
    /// 在主线程触发。
    var onChange: (([Display]) -> Void)?

    private enum Channel {
        case ddc(CFTypeRef, max: UInt16)
        case system
    }

    private struct Reading {
        let result: DLDDCResult
        var brightness: Float = 0
    }

    private static let brightnessCode: UInt8 = 0x10
    private static let retryDelays: [TimeInterval] = [1, 1, 2, 3, 5, 10, 20, 30] // 之后每分钟一次
    private static let maxAttempts = 20 // 打开菜单、唤醒或插拔都会重新计数
    private let queue = DispatchQueue(label: "displaylite.ddc", qos: .userInitiated)
    private let log = Logger(subsystem: "com.fly.displaylite", category: "ddc")
    private var channels: [CGDirectDisplayID: Channel] = [:] // 只在 queue 上访问

    // 以下只在主线程访问
    private var displays: [Display] = []
    private var pending: DispatchWorkItem?
    private var generation = 0
    private var attempts = 0
    private var misses: [CGDirectDisplayID: Int] = [:]
    private var edits: [CGDirectDisplayID: Date] = [:]

    private let lock = NSLock()
    private var targets: [CGDirectDisplayID: Float] = [:]    // 由 lock 保护

    /// 重新读取所有显示器。主线程调用。
    func scan(after delay: TimeInterval = 0) {
        attempts = 0
        refreshList()
        schedule(after: delay, all: true)
    }

    /// 按当前连接的显示器更新列表，已知的亮度和状态保留。
    private func refreshList() {
        let known = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0) })
        let current = Self.connected().map { found -> Display in
            var display = found
            let id = found.id
            if let old = known[id] {
                display.brightness = old.brightness
                display.link = old.link
            }
            return display
        }
        if current.map(\.id) != displays.map(\.id) {
            log.notice("显示器：\(current.map { "\($0.name)(\($0.id))" }.joined(separator: "、"), privacy: .public)")
        }
        let ids = Set(current.map(\.id))
        misses = misses.filter { ids.contains($0.key) }
        edits = edits.filter { ids.contains($0.key) }
        update(current)
    }

    /// 从系统的在线列表取，而不是 NSScreen：镜像显示时，后者只包含其中一台。
    private static func connected() -> [Display] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        let screens = NSScreen.screens
        return ids.prefix(Int(count)).compactMap { id in
            let info = dl_display_info(id) as? [String: Any] ?? [:]
            // 隔空播放、屏幕共享等虚拟显示器没有背光可调。
            for key in ["kCGDisplayIsVirtualDevice", "kCGDisplayIsAirPlay"]
            where (info[key] as? NSNumber)?.boolValue == true { return nil }
            let names = info["DisplayProductName"] as? [String: String] ?? [:]
            let name = screens.first { $0.displayID == id }?.localizedName
                ?? names["zh_CN"] ?? names["en_US"] ?? names.values.first ?? "显示器"
            return Display(id: id, name: name, isBuiltin: CGDisplayIsBuiltin(id) != 0)
        }
    }

    private func update(_ list: [Display]) {
        guard list != displays else { return }
        displays = list
        onChange?(list)
    }

    private func schedule(after delay: TimeInterval, all: Bool) {
        pending?.cancel()
        generation += 1
        let current = generation
        let work = DispatchWorkItem { [self] in
            refreshList() // 延迟期间可能又有变化
            // 重试时只问没读到的，不去动已经正常的显示器。
            let ids = displays.filter { all || needsRetry($0) }.map(\.id)
            let connected = Set(displays.map(\.id))
            let started = Date()
            queue.async { [self] in
                channels = channels.filter { connected.contains($0.key) }
                let readings = ids.map { ($0, read($0)) }
                DispatchQueue.main.async { [self] in
                    guard current == generation else { return } // 已经有更新的扫描
                    finish(readings, started: started)
                }
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func read(_ id: CGDirectDisplayID) -> Reading {
        if CGDisplayIsBuiltin(id) != 0 {
            var value: Float = 0
            guard dl_system_brightness_get(id, &value) else { return Reading(result: DLDDCNoReply) }
            channels[id] = .system
            return Reading(result: DLDDCOK, brightness: min(max(value, 0), 1))
        }
        guard let service = dl_ddc_open(id) else { return Reading(result: DLDDCNoReply) }
        var current: UInt16 = 0, max: UInt16 = 0
        let result = dl_ddc_read(service, Self.brightnessCode, &current, &max)
        guard result == DLDDCOK else { return Reading(result: result) }
        channels[id] = .ddc(service, max: max)
        return Reading(result: result, brightness: min(Float(current) / Float(max), 1))
    }

    private func finish(_ readings: [(CGDirectDisplayID, Reading)], started: Date) {
        attempts += 1
        var list = displays
        for (id, reading) in readings {
            guard let index = list.firstIndex(where: { $0.id == id }) else { continue }
            let before = list[index].link
            switch reading.result {
            case DLDDCOK:
                misses[id] = nil
                list[index].link = .ready
                // 读取期间用户又调过，以用户的为准。
                if (edits[id] ?? .distantPast) < started { list[index].brightness = reading.brightness }
            case DLDDCUnsupported:
                misses[id] = nil
                list[index].link = .unsupported
            default:
                let count = misses[id, default: 0] + 1
                misses[id] = count
                // 原本正常的偶尔漏一次回应，不急着改状态。
                if before != .ready || count >= 3 { list[index].link = count >= 6 ? .unresponsive : .connecting }
            }
            if list[index].link != before {
                log.notice("\(list[index].name, privacy: .public)(\(id)) 亮度通道：\(String(describing: list[index].link), privacy: .public)")
            }
        }
        update(list)
        if displays.contains(where: needsRetry), attempts < Self.maxAttempts {
            schedule(after: attempts <= Self.retryDelays.count ? Self.retryDelays[attempts - 1] : 60, all: false)
        }
    }

    private func needsRetry(_ display: Display) -> Bool {
        display.link == .connecting || display.link == .unresponsive || misses[display.id] != nil
    }

    /// 拖动滑块时请求很密，只发送最新的值，中间的跳过。
    /// 主线程调用。
    func set(_ value: Float, for id: CGDirectDisplayID) {
        edits[id] = Date()
        if let index = displays.firstIndex(where: { $0.id == id }) { displays[index].brightness = value }
        lock.lock()
        let queued = targets.updateValue(value, forKey: id) != nil
        lock.unlock()
        guard !queued else { return }
        queue.async { [self] in
            lock.lock()
            let latest = targets.removeValue(forKey: id)
            lock.unlock()
            guard let latest, let channel = channels[id] else { return }
            switch channel {
            case .system:
                _ = dl_system_brightness_set(id, latest)
            case .ddc(let service, let max):
                let raw = UInt16((latest * Float(max)).rounded())
                _ = dl_ddc_write(service, Self.brightnessCode, raw)
                confirm(raw, on: service, for: id)
            }
        }
    }

    /// 显示器偶尔会漏掉间隔太近的指令，但写入接口仍返回成功，所以停手后要读回核对。
    private func confirm(_ raw: UInt16, on service: CFTypeRef, for id: CGDirectDisplayID) {
        for _ in 0..<3 {
            usleep(80_000)
            lock.lock()
            let superseded = targets[id] != nil
            lock.unlock()
            guard !superseded else { return } // 还有更新的值在排队，由它负责核对

            var current: UInt16 = 0, max: UInt16 = 0
            if dl_ddc_read(service, Self.brightnessCode, &current, &max) == DLDDCOK, current == raw { return }
            _ = dl_ddc_write(service, Self.brightnessCode, raw)
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
