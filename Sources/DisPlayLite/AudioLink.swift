import CoreAudio
import Foundation

/// 重启显示器的音频链路，不影响画面。
///
/// 接多台 DisplayPort 显示器时，插拔其中一台可能让另一台的声音通道卡住，任何程序都放不出声音。
/// 临时换一档位深再换回来，系统就会重新启动这台的音频链路，实测（M2 Max，macOS 27.2）能恢复，约 1 秒。
enum AudioLink {
    static func isDisplay(_ device: AudioObjectID) -> Bool {
        let transport = HAL.get(device, HAL.address(kAudioDevicePropertyTransportType), UInt32(0))
        return transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI
    }

    /// 是否有不止一台带声音的显示器，只有这时插拔才会互相影响。
    static var hasMultipleDisplays: Bool {
        HAL.objects(HAL.system, kAudioHardwarePropertyDevices).filter(isDisplay).count > 1
    }

    /// 会阻塞约 1 秒，不要在主线程调用。返回是否成功执行，不代表声音一定恢复。
    @discardableResult
    static func restart(_ device: AudioObjectID) -> Bool {
        let output = HAL.address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
        guard isDisplay(device), let stream = HAL.objects(device, output).first,
              let original = format(of: stream), let other = alternative(to: original, on: stream)
        else { return false }
        let changed = apply(other, to: stream)
        // 无论上一步是否生效都要还原，偶尔没生效就再试一次。
        let restored = apply(original, to: stream) || apply(original, to: stream)
        return changed && restored
    }

    private static let physicalFormat = HAL.address(kAudioStreamPropertyPhysicalFormat)

    private static func format(of stream: AudioObjectID) -> AudioStreamBasicDescription? {
        HAL.get(stream, physicalFormat, AudioStreamBasicDescription())
    }

    /// 优先只换位深，采样率不变就不会打断正在播放的程序。
    private static func alternative(
        to current: AudioStreamBasicDescription, on stream: AudioObjectID
    ) -> AudioStreamBasicDescription? {
        let options = HAL.array(
            stream, HAL.address(kAudioStreamPropertyAvailablePhysicalFormats), AudioStreamRangedDescription()
        ).map(\.mFormat).filter {
            $0.mFormatID == current.mFormatID && $0.mChannelsPerFrame == current.mChannelsPerFrame
        }
        return options.first { $0.mSampleRate == current.mSampleRate && $0.mBitsPerChannel != current.mBitsPerChannel }
            ?? options.first { $0.mSampleRate > 0 && $0.mSampleRate != current.mSampleRate }
    }

    /// 设置是异步生效的，要等读回一致。
    private static func apply(_ wanted: AudioStreamBasicDescription, to stream: AudioObjectID) -> Bool {
        guard HAL.set(stream, physicalFormat, wanted) else { return false }
        for _ in 0..<150 {
            if let now = format(of: stream), now.mSampleRate == wanted.mSampleRate,
               now.mBitsPerChannel == wanted.mBitsPerChannel { return true }
            usleep(10_000)
        }
        return false
    }
}
