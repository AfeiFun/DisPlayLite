import CBridge
import CoreAudio
import Foundation

/// 给一台没有音量控制的输出设备做软件调音。
///
/// tap 截住其他进程发往该设备的声音并静掉原声，乘上增益后由聚合设备送回同一台设备。
/// tap 在整个生命周期内保持静音，所以开始播放的瞬间不会漏出满音量的声音；
/// 音频循环则只在有进程播放时才运行，否则会一直阻止电脑睡眠。
///
/// 所有方法都必须在同一个串行队列上调用。
final class SoftwareVolume {
    struct Failure: Error {
        let message: String
        /// 设备本身不适用时重试没有意义。
        var isPermanent = false
        /// 设备的声音通道卡住，任何应用都无法向它播放。
        var isStuck = false
    }

    let device: AudioObjectID
    private let gain = dl_gain_create()
    private var tap = AudioObjectID(0)
    private var aggregate = AudioObjectID(0)
    private var proc: AudioDeviceIOProcID?
    private(set) var isRunning = false

    init(device: AudioObjectID, uid: String) throws {
        self.device = device
        do { try build(uid: uid) } catch { teardown(); throw error }
    }

    deinit {
        teardown()
        dl_gain_destroy(gain)
    }

    func setGain(_ value: Float) { dl_gain_set(gain, value) }
    var callbacks: UInt64 { dl_gain_callbacks(gain) }

    func takePeaks() -> (input: Float, output: Float) {
        var i: Float = 0, o: Float = 0
        dl_gain_take_peaks(gain, &i, &o)
        return (i, o)
    }

    func start() throws {
        guard !isRunning else { return }
        let status = AudioDeviceStart(aggregate, proc)
        // 硬件没有响应时会阻塞约 10 秒再返回这个错误，此时任何应用都无法向该设备播放。
        if status == kAudioHardwareNotRunningError {
            throw Failure(message: "显示器的声音通道没有启动，请修复声音或重新插拔视频线", isStuck: true)
        }
        try check(status, "启动音频")
        isRunning = true
    }

    func stop() {
        guard isRunning else { return }
        AudioDeviceStop(aggregate, proc)
        isRunning = false
    }

    private func build(uid: String) throws {
        guard let own = HAL.ownProcess else { throw Failure(message: "无法识别自身音频进程") }

        let desc = CATapDescription(excludingProcesses: [own], deviceUID: uid, stream: 0)
        desc.name = "DisPlayLite"
        desc.isPrivate = true
        desc.muteBehavior = .muted
        try check(AudioHardwareCreateProcessTap(desc, &tap), "创建音频接管")

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DisPlayLite",
            kAudioAggregateDeviceUIDKey: "com.fly.displaylite.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: desc.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate), "创建输出设备")

        let format = HAL.get(
            aggregate, HAL.address(kAudioDevicePropertyStreamFormat, kAudioDevicePropertyScopeOutput),
            AudioStreamBasicDescription())
        guard let format, format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32
        else { throw Failure(message: "不支持这台设备的音频格式", isPermanent: true) }

        try check(
            AudioDeviceCreateIOProcID(aggregate, dl_gain_ioproc, UnsafeMutableRawPointer(gain), &proc),
            "创建音频回调")
    }

    private func teardown() {
        stop()
        if aggregate != 0 {
            if let proc { AudioDeviceDestroyIOProcID(aggregate, proc) }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        proc = nil
        aggregate = 0
        tap = 0
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw Failure(message: "\(step)失败（\(status)）") }
    }
}
