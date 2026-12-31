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
            if model.canRepair || model.isRepairing { repair }
            ForEach(model.displays) { display in
                if display.link == .ready {
                    SliderRow(
                        title: "亮度", detail: display.name, icon: "sun.max.fill",
                        value: Binding(
                            get: { display.brightness },
                            set: { model.setBrightness($0, for: display.id) }))
                } else {
                    BrightnessStatus(display: display)
                }
            }
            if model.displays.isEmpty {
                Text("没有连接外接显示器").font(.caption).foregroundStyle(.secondary)
            }
            if !model.keysEnabled {
                Notice(text: "开启“辅助功能”后才能用键盘按键调节", action: model.grantKeys)
            }
            Divider()
            HStack {
                Toggle("开机启动", isOn: Binding(get: { model.launchAtLogin }, set: model.setLaunchAtLogin))
                Toggle("自动修复声音", isOn: $model.autoRepair)
                    .help("显示器的声音通道卡住时自动修复。屏幕会黑一两秒，全屏演示时可以关闭。")
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 280)
    }

    private var repair: some View {
        HStack {
            Text(model.isRepairing ? "正在修复，最多约 20 秒…" : "显示器没有声音？")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("修复声音", action: model.repairAudio)
                .controlSize(.small)
                .disabled(model.isRepairing)
                .help("临时切换刷新率，让显示器重新连接声音。屏幕会黑一两秒；同时接了其他显示器时，它们可能会没有声音。")
        }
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

/// 亮度暂时调不了时仍显示这台显示器，并说明原因。
private struct BrightnessStatus: View {
    let display: ExternalDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("亮度").fontWeight(.medium)
                Text(display.name).foregroundStyle(.secondary).lineLimit(1)
            }
            .font(.system(size: 12))
            Text(reason).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var reason: String {
        switch display.link {
        case .unsupported: "这台显示器不支持从电脑调亮度"
        case .unresponsive: "显示器没有回应，仍在自动重试"
        case .connecting, .ready: "正在连接亮度控制…"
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
