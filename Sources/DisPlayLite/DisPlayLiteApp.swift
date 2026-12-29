import SwiftUI

@main
struct DisPlayLiteApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra("DisPlayLite", systemImage: "display") {
            MenuView(model: .shared)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { AppModel.shared.start() }
    func applicationWillTerminate(_ notification: Notification) { AppModel.shared.stop() }
}

struct MenuView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            volume
            ForEach(model.displays) { display in
                SliderRow(
                    title: "亮度", detail: display.name, icon: "sun.max.fill",
                    value: Binding(
                        get: { display.brightness },
                        set: { model.setBrightness($0, for: display.id) }))
            }
            if model.displays.isEmpty {
                Text("没有可调亮度的外接显示器").font(.caption).foregroundStyle(.secondary)
            }
            if !model.keysEnabled {
                Notice(text: "开启“辅助功能”后才能用键盘按键调节", action: model.grantKeys)
            }
            Divider()
            HStack {
                Toggle("开机启动", isOn: Binding(get: { model.launchAtLogin }, set: model.setLaunchAtLogin))
                    .toggleStyle(.checkbox)
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 280)
        .onAppear { model.menuOpened() }
    }

    @ViewBuilder private var volume: some View {
        let audio = model.audio
        switch audio.mode {
        case .native, .software:
            SliderRow(
                title: "音量", detail: audio.deviceName, icon: model.volumeIcon,
                value: Binding(get: { audio.muted ? 0 : audio.volume }, set: model.setVolume),
                iconAction: model.toggleMute)
        case .needsPermission:
            Notice(text: "\(audio.deviceName) 不能直接调音量，需要“系统音频录制”权限来代为调节。声音只在本机处理，不会保存。",
                   action: model.grantAudio)
        case .failed(let reason):
            Text("音量暂时不可调：\(reason)").font(.caption).foregroundStyle(.secondary)
        case .none:
            Text("没有声音输出设备").font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct SliderRow: View {
    let title: String
    let detail: String
    let icon: String
    @Binding var value: Float
    var iconAction: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).fontWeight(.medium)
                Text(detail).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text("\(Int((value * 100).rounded()))%").monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.system(size: 12))
            HStack(spacing: 8) {
                Button { iconAction?() } label: { Image(systemName: icon).frame(width: 20) }
                    .buttonStyle(.plain)
                    .allowsHitTesting(iconAction != nil)
                    .accessibilityLabel(iconAction == nil ? title : "静音")
                Slider(value: $value, in: 0...1).accessibilityLabel(title)
            }
        }
    }
}

private struct Notice: View {
    let text: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("去授权", action: action).controlSize(.small)
        }
    }
}
