import CoreAudio
import Foundation

struct AudioState: Equatable {
    enum Mode: Equatable {
        case none              // 没有输出设备
        case native            // 设备自带音量控制，交给系统
        case software          // 由本应用调音
        case needsPermission
        case failed(String)
    }

    var mode: Mode = .none
    var deviceName = ""
    var volume: Float = 1
    var muted = false

    var isAdjustable: Bool { mode == .native || mode == .software }
}

/// 跟踪默认输出设备，并按需启用软件调音。内部状态只在 `queue` 上访问。
final class AudioController {
    /// 状态变化回调，在主线程触发。
    var onChange: ((AudioState) -> Void)?

    private let queue = DispatchQueue(label: "displaylite.audio", qos: .userInitiated)
    private var state = AudioState()
    private var device = AudioObjectID(0)
    private var uid = ""
    private var engine: SoftwareVolume?

    private var defaultListener: HALListener?
    private var processListener: HALListener?
    private var deviceListeners: [HALListener] = []
    private var outputListeners: [AudioObjectID: HALListener] = [:]

    private var idleStop: DispatchWorkItem?
    private var timer: DispatchSourceTimer?
    private var lastCallbacks: UInt64 = 0
    private var stalls = 0
    private let debug = ProcessInfo.processInfo.environment["DISPLAYLITE_DEBUG"] != nil

    func start() {
        queue.async { [self] in
            defaultListener = HALListener(
                HAL.system, HAL.address(kAudioHardwarePropertyDefaultOutputDevice), on: queue
            ) { [weak self] in self?.reload() }
            processListener = HALListener(
                HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList), on: queue
            ) { [weak self] in self?.updateActivity() }
            reload(force: true)

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// 退出前同步释放，让声音立刻恢复直通。
    func shutdown() { queue.sync { engine = nil } }

    func reloadAfterWake() {
        queue.asyncAfter(deadline: .now() + 2) { [self] in reload(force: true) }
    }

    func requestPermission(_ done: @escaping (Bool) -> Void) {
        AudioCapturePermission.request { [self] granted in
            queue.async { self.reload(force: true) }
            DispatchQueue.main.async { done(granted) }
        }
    }

    func setVolume(_ value: Float) {
        queue.async { [self] in
            guard state.isAdjustable else { return }
            state.volume = min(max(value, 0), 1)
            if state.volume > 0 { state.muted = false }
            apply()
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async { [self] in
            guard state.isAdjustable else { return }
            state.muted = muted
            apply()
        }
    }

    // MARK: 内部

    private func apply() {
        switch state.mode {
        case .native:
            HAL.set(device, HAL.volume, state.volume)
            if HAL.isSettable(device, HAL.mute) { HAL.set(device, HAL.mute, UInt32(state.muted ? 1 : 0)) }
        case .software:
            UserDefaults.standard.set(state.volume, forKey: volumeKey)
            engine?.setGain(softwareGain)
        default: break
        }
        publish()
    }

    /// 人耳对响度的感受接近对数，用平方曲线让滑块各段的变化更均匀。
    private var softwareGain: Float { state.muted ? 0 : state.volume * state.volume }
    private var volumeKey: String { "volume.\(uid)" }

    private func publish() {
        let snapshot = state
        DispatchQueue.main.async { [self] in onChange?(snapshot) }
    }

    private func reload(force: Bool = false) {
        let current = HAL.defaultOutput ?? 0
        let currentUID = current == 0 ? "" : HAL.string(current, kAudioDevicePropertyDeviceUID) ?? ""
        guard force || current != device || currentUID != uid else { return }

        engine = nil
        deviceListeners = []
        idleStop?.cancel()
        idleStop = nil
        device = current
        uid = currentUID
        state = AudioState()
        defer { publish() }

        guard current != 0, !currentUID.isEmpty else { return }
        state.deviceName = HAL.string(current, kAudioObjectPropertyName) ?? "未知设备"

        if HAL.isSettable(current, HAL.volume) {
            state.mode = .native
            readNative()
            deviceListeners = [HAL.volume, HAL.mute].map { addr in
                HALListener(current, addr, on: queue) { [weak self] in
                    self?.readNative()
                    self?.publish()
                }
            }
            return
        }

        let transport = HAL.get(current, HAL.address(kAudioDevicePropertyTransportType), UInt32(0))
        if transport == kAudioDeviceTransportTypeAggregate {
            state.mode = .failed("聚合设备不支持软件调音")
            return
        }
        guard AudioCapturePermission.status == .granted else {
            state.mode = .needsPermission
            return
        }

        state.volume = UserDefaults.standard.object(forKey: volumeKey) as? Float ?? 1
        do {
            let engine = try SoftwareVolume(device: current, uid: currentUID)
            engine.setGain(softwareGain)
            self.engine = engine
            state.mode = .software
            deviceListeners = [
                HALListener(current, HAL.address(kAudioDevicePropertyNominalSampleRate), on: queue) {
                    [weak self] in self?.reload(force: true)
                }
            ]
            lastCallbacks = 0
            updateActivity()
        } catch {
            fail((error as? SoftwareVolume.Failure)?.message ?? error.localizedDescription)
        }
    }

    private func readNative() {
        state.volume = HAL.get(device, HAL.volume, Float(0)) ?? state.volume
        state.muted = (HAL.get(device, HAL.mute, UInt32(0)) ?? 0) != 0
    }

    /// 出错时一定要拆掉 tap，宁可调不了音量也不能没有声音。
    private func fail(_ message: String) {
        NSLog("DisPlayLite: 软件调音已停用 — \(message)")
        engine = nil
        state.mode = .failed(message)
        publish()
    }

    /// 有其他进程在播放时才运行音频循环。
    private func updateActivity() {
        guard let engine else {
            outputListeners = [:]
            return
        }
        let running = HAL.address(kAudioProcessPropertyIsRunningOutput)
        let own = HAL.ownProcess
        let processes = HAL.objects(HAL.system, kAudioHardwarePropertyProcessObjectList).filter { $0 != own }

        let alive = Set(processes)
        outputListeners = outputListeners.filter { alive.contains($0.key) }
        for process in processes where outputListeners[process] == nil {
            outputListeners[process] = HALListener(process, running, on: queue) { [weak self] in
                self?.updateActivity()
            }
        }

        if processes.contains(where: { HAL.get($0, running, UInt32(0)) == 1 }) {
            idleStop?.cancel()
            idleStop = nil
            guard !engine.isRunning else { return }
            do {
                try engine.start()
                lastCallbacks = engine.callbacks
            } catch {
                fail((error as? SoftwareVolume.Failure)?.message ?? error.localizedDescription)
            }
        } else if engine.isRunning, idleStop == nil {
            // 多等几秒再停，避免连续的提示音每次都被截掉开头。
            let work = DispatchWorkItem { [weak self] in
                self?.engine?.stop()
                self?.idleStop = nil
            }
            idleStop = work
            queue.asyncAfter(deadline: .now() + 8, execute: work)
        }
    }

    private func tick() {
        if state.mode == .needsPermission, AudioCapturePermission.status == .granted {
            reload(force: true)
            return
        }
        guard let engine else { return }
        if debug {
            let p = engine.takePeaks()
            FileHandle.standardError.write(Data(
                "running=\(engine.isRunning) callbacks=\(engine.callbacks) volume=\(state.volume) in=\(p.input) out=\(p.output)\n".utf8))
        }
        guard engine.isRunning else { return }

        // 看门狗：音频循环卡住时重建，反复失败就放弃接管，把声音还给系统。
        if engine.callbacks == lastCallbacks {
            stalls += 1
            if stalls >= 3 {
                stalls = 0
                fail("音频循环无响应")
            } else {
                reload(force: true)
            }
        } else {
            stalls = 0
            lastCallbacks = engine.callbacks
        }
    }
}
