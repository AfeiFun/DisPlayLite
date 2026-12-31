import CoreAudio
import Foundation
import os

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
    var deviceUID = ""
    var volume: Float = 1
    var muted = false

    var isAdjustable: Bool { mode == .native || mode == .software }
}

/// 跟踪默认输出设备，并按需启用软件调音。内部状态只在 `queue` 上访问。
final class AudioController {
    /// 状态变化回调，在主线程触发。
    var onChange: ((AudioState) -> Void)?
    /// 可选的输出设备变化时触发，在主线程。
    var onOutputs: (([AudioOutput]) -> Void)?
    /// 确认某台设备的声音通道卡住时触发，每次故障只触发一次，在主线程。参数是设备 UID。
    var onStuck: ((String) -> Void)?

    private let queue = DispatchQueue(label: "displaylite.audio", qos: .userInitiated)
    private var state = AudioState()
    private var device = AudioObjectID(0)
    private var uid = ""
    private var engine: SoftwareVolume?

    private var defaultListener: HALListener?
    private var processListener: HALListener?
    private var devicesListener: HALListener?
    private var outputs: [AudioOutput] = []
    private var deviceIDs: Set<AudioObjectID> = []
    private var linkRefresh: DispatchWorkItem?
    private var deviceListeners: [HALListener] = []
    private var outputListeners: [AudioObjectID: HALListener] = [:]

    private var idleStop: DispatchWorkItem?
    private var timer: DispatchSourceTimer?
    /// 上次检查时的回调次数，刚启动、还没有基准时为 nil。
    private var lastCallbacks: UInt64?
    private var stalls = 0
    private var failures = 0
    private var stuckReported = false
    private var retry: DispatchWorkItem?
    private var parked: Parked?
    private let log = Logger(subsystem: "com.fly.displaylite", category: "audio")
    private let debug = ProcessInfo.processInfo.environment["DISPLAYLITE_DEBUG"] != nil

    func start() {
        queue.async { [self] in
            defaultListener = HALListener(
                HAL.system, HAL.address(kAudioHardwarePropertyDefaultOutputDevice), on: queue
            ) { [weak self] in self?.reload() }
            processListener = HALListener(
                HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList), on: queue
            ) { [weak self] in self?.updateActivity() }
            devicesListener = HALListener(
                HAL.system, HAL.address(kAudioHardwarePropertyDevices), on: queue
            ) { [weak self] in self?.updateOutputs() }
            updateOutputs()
            reload(force: true)

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// 退出前释放，让声音立刻恢复直通。启动音频可能阻塞十几秒，所以最多等 1 秒，
    /// 超时也没关系，进程退出后系统会自动清理。
    func shutdown() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            engine = nil
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
    }

    func reloadAfterWake() {
        queue.asyncAfter(deadline: .now() + 2) { [self] in reload(force: true) }
        refreshLinkSoon()
    }

    /// 显示器插拔、唤醒可能让当前输出的这台卡住，且卡住时未必报错。
    /// 等它们都稳定下来，主动重启一次音频链路。
    func refreshLinkSoon() {
        queue.async { [self] in
            linkRefresh?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, refreshLink() else { return }
                // 之前因为通道卡住而失败的，现在可以重新接管。
                guard retry != nil || engine == nil else { return }
                failures = 0
                reload(force: true)
            }
            linkRefresh = work
            queue.asyncAfter(deadline: .now() + 3, execute: work)
        }
    }

    @discardableResult
    private func refreshLink() -> Bool {
        guard AudioLink.isDisplay(device), AudioLink.hasMultipleDisplays else { return false }
        let ok = AudioLink.restart(device)
        log.notice("为 \(self.state.deviceName, privacy: .public) 重启音频链路：\(ok ? "完成" : "未生效", privacy: .public)")
        return ok
    }

    /// 不黑屏的修复：重启音频链路并确认能播放。`done` 在主线程触发，仍无响应时会等待约 10 秒。
    func repairLink(_ done: @escaping (Bool) -> Void) {
        queue.async { [self] in
            failures = 0
            var ok = AudioLink.restart(device)
            if ok {
                reload(force: true)
                ok = retry == nil && probe()
            }
            log.notice("重启音频链路修复：\(ok ? "成功" : "失败", privacy: .public)")
            DispatchQueue.main.async { done(ok) }
        }
    }

    private func updateOutputs() {
        // 同一台显示器重新连接后名称不变、编号会变，也要重启音频链路。
        let displays = Set(HAL.objects(HAL.system, kAudioHardwarePropertyDevices).filter(AudioLink.isDisplay))
        if displays != deviceIDs {
            deviceIDs = displays
            refreshLinkSoon()
        }
        let current = HAL.outputs
        guard current != outputs else { return }
        outputs = current
        log.notice("声音输出设备：\(current.map(\.name).joined(separator: "、"), privacy: .public)")
        DispatchQueue.main.async { [self] in onOutputs?(current) }
    }

    /// 切换声音输出。不走内部队列：声音通道卡住时队列会堵住约 10 秒，换设备正是为了绕开它。
    func select(outputUID: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let target = HAL.device(uid: outputUID) else { return }
            let previous = HAL.defaultOutput
            HAL.set(HAL.system, HAL.defaultOutputAddress, target)
            // 提示音原本跟着默认输出时，一起换过去。
            if HAL.get(HAL.system, HAL.systemOutput, AudioObjectID(0)) == previous {
                HAL.set(HAL.system, HAL.systemOutput, target)
            }
        }
    }

    /// 处于失败状态时立即重试，打开菜单或插拔显示器时调用。
    func retryIfFailed() {
        queue.async { [self] in
            guard case .failed = state.mode else { return }
            failures = 0
            reload(force: true)
        }
    }

    /// 修复期间临时改动过的系统设置，结束后要还原。
    private struct Parked {
        let systemOutput: AudioObjectID?
        let speaker: AudioObjectID
        let mute: UInt32?
    }

    /// 把声音临时移到内置扬声器（静音），让其他应用停止向显示器播放。
    /// 播放过程中重新协商信号，反而会让显示器的声音通道卡住。
    func park(_ done: @escaping () -> Void) {
        queue.async { [self] in
            if let speaker = HAL.builtInOutput, speaker != device {
                let canMute = HAL.isSettable(speaker, HAL.mute)
                parked = Parked(
                    systemOutput: HAL.get(HAL.system, HAL.systemOutput, AudioObjectID(0)),
                    speaker: speaker,
                    mute: canMute ? HAL.get(speaker, HAL.mute, UInt32(0)) : nil)
                if canMute { HAL.set(speaker, HAL.mute, UInt32(1)) }
                HAL.set(HAL.system, HAL.defaultOutputAddress, speaker)
                HAL.set(HAL.system, HAL.systemOutput, speaker)
            }
            reload(force: true)
            // 给其他应用留出切换设备的时间。
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: done)
        }
    }

    private func unpark() {
        guard let parked else { return }
        self.parked = nil
        if let output = parked.systemOutput, output != 0 { HAL.set(HAL.system, HAL.systemOutput, output) }
        guard let mute = parked.mute else { return }
        // 等声音都移走后再解除静音，避免扬声器突然响一下。
        queue.asyncAfter(deadline: .now() + 1) { HAL.set(parked.speaker, HAL.mute, mute) }
    }

    /// 显示器重新协商信号后调用：切回原设备，并确认声音真的能播放。
    /// `done` 在主线程触发。硬件仍无响应时会等待约 10 秒。
    func verify(deviceUID: String, _ done: @escaping (Bool) -> Void) {
        queue.async { [self] in
            if let target = HAL.device(uid: deviceUID), target != HAL.defaultOutput {
                HAL.set(HAL.system, HAL.defaultOutputAddress, target)
            }
            unpark()
            failures = 0
            reload(force: true)

            let ok = uid == deviceUID && retry == nil && probe()
            if !ok { stuckReported = true } // 刚修过仍失败，不再自动重来
            log.notice("修复声音：\(ok ? "成功" : "失败", privacy: .public)")
            DispatchQueue.main.async { done(ok) }
        }
    }

    /// 实际启动一次音频循环，确认声音通道有响应。没有接管时无从检测，视为正常。
    private func probe() -> Bool {
        guard let engine else { return true }
        defer { updateActivity() } // 没有声音在播放时，让它按正常流程停下
        do {
            try engine.start()
            let before = engine.callbacks
            usleep(300_000)
            return engine.callbacks > before
        } catch {
            handle(error)
            return false
        }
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

        let changed = current != device || currentUID != uid
        if currentUID != uid { failures = 0 }
        retry?.cancel()
        retry = nil
        engine = nil
        deviceListeners = []
        idleStop?.cancel()
        idleStop = nil
        device = current
        uid = currentUID
        state = AudioState()
        defer { publish() }

        guard current != 0, !currentUID.isEmpty else { return }
        state.deviceUID = currentUID
        state.deviceName = HAL.string(current, kAudioObjectPropertyName) ?? "未知设备"
        log.notice("声音输出：\(self.state.deviceName, privacy: .public)")
        // 必须赶在开始播放之前，否则启动音频会先堵住约 10 秒。
        if changed { refreshLink() }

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
                },
                HALListener(current, HAL.address(kAudioDevicePropertyDeviceIsRunningSomewhere), on: queue) {
                    [weak self] in self?.updateActivity()
                },
            ]
            lastCallbacks = nil
            updateActivity()
        } catch {
            handle(error)
        }
    }

    private func readNative() {
        state.volume = HAL.get(device, HAL.volume, Float(0)) ?? state.volume
        state.muted = (HAL.get(device, HAL.mute, UInt32(0)) ?? 0) != 0
    }

    /// 睡眠唤醒、插拔显示器时设备会短暂不可用，先快速重建几次；仍不行才放弃接管。
    /// 快速重建期间保留 tap，避免突然以满音量直通。
    private func handle(_ error: Error) {
        let failure = error as? SoftwareVolume.Failure
        let message = failure?.message ?? error.localizedDescription
        guard failure?.isPermanent != true else { return fail(message, retrying: false) }
        failures += 1
        log.notice("第 \(self.failures) 次失败：\(message, privacy: .public)")
        // 先用不黑屏的办法恢复，再重试；仍然卡住才上报。
        if failure?.isStuck == true, failures <= 3 {
            let ok = AudioLink.restart(device)
            log.notice("声音通道卡住，重启音频链路：\(ok ? "完成" : "未生效", privacy: .public)")
        }
        // 连续两次都卡住才算数，排除刚接上时的短暂不可用。
        if failure?.isStuck == true, failures >= 2, !stuckReported {
            stuckReported = true
            let stuckUID = uid
            DispatchQueue.main.async { [self] in onStuck?(stuckUID) }
            // 每次重试会堵住队列约 10 秒，先让出时间给自动修复；没有启用时再接着重试。
            return scheduleRetry(after: 3)
        }
        if failures <= 3 {
            scheduleRetry(after: 0.5 * Double(failures))
        } else {
            fail(message)
        }
    }

    /// 放弃接管时一定要拆掉 tap，宁可调不了音量也不能没有声音。之后仍在后台重试。
    private func fail(_ message: String, retrying: Bool = true) {
        log.error("软件调音已停用：\(message, privacy: .public)")
        engine = nil
        state.mode = .failed(message)
        publish()
        // 每次重试都会短暂打断声音，所以间隔逐渐拉长。
        if retrying { scheduleRetry(after: min(60, 10 * Double(max(1, failures - 3)))) }
    }

    private func scheduleRetry(after delay: TimeInterval) {
        retry?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reload(force: true) }
        retry = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private var otherProcesses: [AudioObjectID] {
        let own = HAL.ownProcess
        return HAL.objects(HAL.system, kAudioHardwarePropertyProcessObjectList).filter { $0 != own }
    }

    private func isPlaying(_ processes: [AudioObjectID]) -> Bool {
        let address = HAL.address(kAudioProcessPropertyIsRunningOutput)
        return processes.contains { HAL.get($0, address, UInt32(0)) == 1 }
    }

    /// 有其他进程在播放时才运行音频循环。tap 一直静掉原声，漏掉一次“开始播放”就是完全没有声音，
    /// 所以除了监听通知，`tick` 还会定期调用这里核对。
    private func updateActivity() {
        guard let engine else {
            outputListeners = [:]
            return
        }
        // IsRunningOutput 只能读取，实测从不发通知，要监听 IsRunning。
        let running = HAL.address(kAudioProcessPropertyIsRunning)
        let processes = otherProcesses

        let alive = Set(processes)
        outputListeners = outputListeners.filter { alive.contains($0.key) }
        for process in processes where outputListeners[process] == nil {
            outputListeners[process] = HALListener(process, running, on: queue) { [weak self] in
                self?.updateActivity()
            }
        }

        if isPlaying(processes) {
            idleStop?.cancel()
            idleStop = nil
            guard !engine.isRunning, retry == nil else { return }
            do {
                try engine.start()
                lastCallbacks = nil
                log.notice("开始转发声音")
            } catch {
                handle(error)
            }
        } else if engine.isRunning, idleStop == nil {
            // 多等几秒再停，避免连续的提示音每次都被截掉开头。
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                idleStop = nil
                guard !isPlaying(otherProcesses) else { return }
                self.engine?.stop()
                log.notice("没有声音在播放，停止转发")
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
        // 放在看门狗之后执行：刚启动的循环还没有回调，不能马上判定为卡住。
        defer { updateActivity() }
        guard engine.isRunning else { return }
        guard let last = lastCallbacks else {
            lastCallbacks = engine.callbacks
            return
        }

        // 看门狗：音频循环卡住时重建，反复失败就放弃接管，把声音还给系统。
        if engine.callbacks == last {
            stalls += 1
            if stalls >= 3 {
                stalls = 0
                fail("音频循环无响应")
            } else {
                reload(force: true)
            }
        } else {
            if failures > 0 { log.notice("软件调音已恢复") }
            stalls = 0
            failures = 0
            stuckReported = false
            lastCallbacks = engine.callbacks
        }
    }
}
