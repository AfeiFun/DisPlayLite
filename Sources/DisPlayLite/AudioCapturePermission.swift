import Foundation

/// “系统音频录制”权限。系统没有公开的查询接口，而未授权时 tap 只会给出静音，
/// 必须先确认授权再接管声音，否则会让整台电脑没有声音。
enum AudioCapturePermission {
    enum Status { case granted, denied, undetermined }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let lib = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static var status: Status {
        guard let lib, let sym = dlsym(lib, "TCCAccessPreflight") else { return .denied }
        switch unsafeBitCast(sym, to: Preflight.self)(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .undetermined
        }
    }

    static func request(_ done: @escaping (Bool) -> Void) {
        guard let lib, let sym = dlsym(lib, "TCCAccessRequest") else { return done(false) }
        unsafeBitCast(sym, to: Request.self)(service, nil, done)
    }
}
