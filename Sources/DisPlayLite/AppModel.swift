import AppKit
import ServiceManagement

/// 汇总音量、亮度和权限状态，供菜单界面使用。只在主线程访问。
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var audio = AudioState()
    @Published private(set) var displays: [Display] = []
    @Published private(set) var outputs: [AudioOutput] = []
    @Published private(set) var keysEnabled = false
    @Published private(set) var isRepairing = false
    @Published var autoRepair = UserDefaults.standard.object(forKey: "autoRepair") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoRepair, forKey: "autoRepair") }
    }
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    private let audioController = AudioController()
    private let brightnessController = BrightnessController()
    private let keys = MediaKeys()
    private let hud = HUD()
    private var trustTimer: Timer?
    private var lastAutoRepair: Date?
    private static let step: Float = 1.0 / 16

    func start() {
        audioController.onChange = { [weak self] in self?.audio = $0 }
        audioController.onOutputs = { [weak self] in self?.outputs = $0 }
        audioController.onStuck = { [weak self] in self?.autoRepairIfAllowed(uid: $0) }
        brightnessController.onChange = { [weak self] in self?.displays = $0 }
        keys.handler = { [weak self] in self?.handle($0, isDown: $1, isRepeat: $2, fine: $3) ?? false }

        audioController.start()
        brightnessController.scan()
        if AudioCapturePermission.status == .undetermined { audioController.requestPermission { _ in } }

        if !MediaKeys.isTrusted { MediaKeys.promptForTrust() }
        enableKeysWhenTrusted()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.brightnessController.scan(after: 2)
            self?.audioController.retryIfFailed()
        }
        // 菜单内容的 onAppear 只在第一次打开时触发，所以改用窗口通知。HUD 不会成为 key 窗口。
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.menuOpened() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.brightnessController.scan(after: 3)
            self?.audioController.refreshLinkSoon()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.brightnessController.scan(after: 3)
            self?.audioController.reloadAfterWake()
        }
    }

    func stop() { audioController.shutdown() }

    /// 打开菜单时重新读取，跟上用显示器自带按键做的调整。
    private func menuOpened() {
        brightnessController.scan()
        audioController.retryIfFailed()
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: 调节

    func selectOutput(_ uid: String) { audioController.select(outputUID: uid) }

    /// 显示器的声音设备名常与显示器名不同（如 Type_C），统一用显示器名。
    func name(of output: AudioOutput) -> String {
        guard let id = DisplayRelink.display(forAudioUID: output.uid),
              let display = displays.first(where: { $0.id == id }) else { return output.name }
        return display.name
    }

    func setVolume(_ value: Float) {
        audio.volume = min(max(value, 0), 1)
        if audio.volume > 0 { audio.muted = false }
        audioController.setVolume(audio.volume)
    }

    func toggleMute() {
        audio.muted.toggle()
        audioController.setMuted(audio.muted)
    }

    func setBrightness(_ value: Float, for id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }) else { return }
        displays[index].brightness = min(max(value, 0), 1)
        brightnessController.set(displays[index].brightness, for: id)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("DisPlayLite: 切换开机启动失败 — \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: 修复声音

    /// 当前输出设备是外接显示器。
    var canRepair: Bool { DisplayRelink.display(forAudioUID: audio.deviceUID) != nil }

    /// 不黑屏的办法已经试过仍不行时才会走到这里，接下来只能切换刷新率。屏幕会黑一两秒，所以限制频率：每次故障只试一次，且两次之间至少隔 5 分钟。
    private func autoRepairIfAllowed(uid: String) {
        guard !isRepairing, audio.deviceUID == uid else { return }
        let screen = NSScreen.screens.first { $0.displayID == DisplayRelink.display(forAudioUID: uid) }
        if !autoRepair, canRepair {
            hud.show(icon: "exclamationmark.triangle.fill", text: "显示器没有声音，可在菜单里修复", on: screen)
            return
        }
        let recent = lastAutoRepair.map { Date().timeIntervalSince($0) < 300 } ?? false
        guard let id = DisplayRelink.display(forAudioUID: uid), DisplayRelink.isAvailable(for: id), !recent else {
            hud.show(icon: "exclamationmark.triangle.fill", text: "显示器没有声音，请插拔视频线", on: screen)
            return
        }
        lastAutoRepair = Date()
        hud.show(icon: "wrench.and.screwdriver.fill", text: "正在恢复声音，屏幕会黑一下", on: screen)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in relink(id, uid: uid) }
    }

    /// 先重启音频链路，不影响画面；不行再切换刷新率，屏幕会黑一两秒。
    func repairAudio() {
        let uid = audio.deviceUID
        guard !isRepairing, let id = DisplayRelink.display(forAudioUID: uid) else { return }
        isRepairing = true
        audioController.repairLink { [self] ok in
            isRepairing = false
            if !ok, DisplayRelink.isAvailable(for: id) { return relink(id, uid: uid) }
            hud.show(icon: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                     text: ok ? "声音已恢复" : "未恢复，请重新插拔视频线",
                     on: NSScreen.screens.first { $0.displayID == id })
        }
    }

    private func relink(_ id: CGDirectDisplayID, uid: String) {
        guard !isRepairing else { return }
        isRepairing = true
        audioController.park { [self] in
            DisplayRelink.run(id) { [self] restored in
                audioController.verify(deviceUID: uid) { [self] ok in
                    isRepairing = false
                    let text = !restored ? "请检查显示器刷新率" : ok ? "声音已恢复" : "未恢复，请重新插拔视频线"
                    hud.show(icon: ok && restored ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                             text: text, on: NSScreen.screens.first { $0.displayID == id })
                }
            }
        }
    }

    // MARK: 权限

    func grantAudio() {
        if AudioCapturePermission.status == .undetermined {
            audioController.requestPermission { _ in }
        } else {
            openPrivacy("Privacy_ScreenCapture") // “系统音频录制”和录屏在同一页
        }
    }

    func grantKeys() { openPrivacy("Privacy_Accessibility") }

    private func openPrivacy(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    private func enableKeysWhenTrusted() {
        keys.start()
        keysEnabled = keys.isActive
        guard !keysEnabled, trustTimer == nil else { return }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else { return }
            keys.start()
            guard keys.isActive else { return }
            keysEnabled = true
            timer.invalidate()
            trustTimer = nil
        }
    }

    // MARK: 按键

    private func handle(_ key: MediaKeys.Key, isDown: Bool, isRepeat: Bool, fine: Bool) -> Bool {
        let step = fine ? Self.step / 4 : Self.step
        switch key {
        case .volumeUp, .volumeDown, .mute:
            // 设备自带音量控制时让系统自己处理，保留原生体验。
            guard audio.mode == .software else { return false }
            guard isDown else { return true }
            if key == .mute {
                if !isRepeat { toggleMute() }
            } else {
                setVolume(snap(audio.volume, by: key == .volumeUp ? step : -step))
            }
            hud.show(icon: volumeIcon, value: audio.muted ? 0 : audio.volume, on: screenUnderMouse)

        case .brightnessUp, .brightnessDown:
            guard let display = brightnessTarget else { return false }
            guard isDown else { return true }
            let value = min(max(snap(display.brightness, by: key == .brightnessUp ? step : -step), 0), 1)
            setBrightness(value, for: display.id)
            hud.show(icon: "sun.max.fill", value: value, on: NSScreen.screens.first { $0.displayID == display.id })
        }
        return true
    }

    /// 对齐到整格，避免拖过滑块后按键出现零碎数值。
    private func snap(_ value: Float, by step: Float) -> Float {
        let unit = abs(step)
        return ((value / unit).rounded() + (step > 0 ? 1 : -1)) * unit
    }

    var volumeIcon: String {
        if audio.muted || audio.volume == 0 { return "speaker.slash.fill" }
        if audio.volume < 0.34 { return "speaker.wave.1.fill" }
        return audio.volume < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
    }

    private var screenUnderMouse: NSScreen? {
        NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
    }

    /// 调鼠标所在的显示器；鼠标在内置屏幕上时交还给系统。
    private var brightnessTarget: Display? {
        guard let id = screenUnderMouse?.displayID else { return nil }
        return displays.first { $0.id == id && !$0.isBuiltin && $0.link == .ready }
    }
}
