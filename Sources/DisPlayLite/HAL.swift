import AudioToolbox
import CoreAudio
import Foundation

/// Core Audio 属性读写的薄封装。
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var addr = addr
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func objects(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        objects(id, address(selector))
    }

    static func objects(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> [AudioObjectID] {
        array(id, addr, AudioObjectID(0))
    }

    static func array<T: BitwiseCopyable>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> [T] {
        var addr = addr
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [T](repeating: initial, count: Int(size) / MemoryLayout<T>.stride)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &list) == noErr else { return [] }
        return Array(list.prefix(Int(size) / MemoryLayout<T>.stride))
    }

    @discardableResult
    static func set<T: BitwiseCopyable>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var addr = addr
        var value = value
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
    }

    static func isSettable(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var addr = addr
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(id, &addr)
            && AudioObjectIsPropertySettable(id, &addr, &settable) == noErr
            && settable.boolValue
    }

    static let defaultOutputAddress = address(kAudioHardwarePropertyDefaultOutputDevice)
    static let systemOutput = address(kAudioHardwarePropertyDefaultSystemOutputDevice)

    static var builtInOutput: AudioObjectID? {
        objects(system, kAudioHardwarePropertyDevices).first { id in
            var streams = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
            var size: UInt32 = 0
            return get(id, address(kAudioDevicePropertyTransportType), UInt32(0)) == kAudioDeviceTransportTypeBuiltIn
                && AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr && size > 0
        }
    }

    /// 能选作默认输出的设备。聚合设备不能软件调音，虚拟设备与显示器无关，都不列出。
    static var outputs: [AudioOutput] {
        let excluded = [kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate, kAudioDeviceTransportTypeVirtual]
        let selectable = address(kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyScopeOutput)
        return objects(system, kAudioHardwarePropertyDevices).compactMap { id in
            guard get(id, selectable, UInt32(0)) == 1,
                  get(id, address(kAudioDevicePropertyIsHidden), UInt32(0)) != 1,
                  let transport = get(id, address(kAudioDevicePropertyTransportType), UInt32(0)),
                  !excluded.contains(transport),
                  let uid = string(id, kAudioDevicePropertyDeviceUID)
            else { return nil }
            return AudioOutput(uid: uid, name: string(id, kAudioObjectPropertyName) ?? "未知设备")
        }
    }

    static var defaultOutput: AudioObjectID? {
        let id = get(system, defaultOutputAddress, AudioObjectID(0))
        return id == 0 ? nil : id
    }

    static func device(uid: String) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var name = uid as CFString
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(system, &addr, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        return status == noErr && id != 0 ? id : nil
    }

    /// 当前进程在 Core Audio 里的对象，tap 必须排除它，否则会截住自己的输出。
    static var ownProcess: AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            system, &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != 0 ? object : nil
    }

    static let volume = address(
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    static let mute = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
}

struct AudioOutput: Identifiable, Equatable {
    let uid: String
    let name: String
    var id: String { uid }
}

/// 属性监听，释放时自动注销。
final class HALListener {
    private let id: AudioObjectID
    private var addr: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    init(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, on queue: DispatchQueue, _ handler: @escaping () -> Void) {
        self.id = id
        self.addr = addr
        self.queue = queue
        block = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(id, &self.addr, queue, block)
    }

    deinit { AudioObjectRemovePropertyListenerBlock(id, &addr, queue, block) }
}
