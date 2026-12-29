import SwiftUI

/// 按键调节时短暂出现的提示条。
final class HUD {
    private let model = HUDModel()
    private var hide: DispatchWorkItem?
    private lazy var panel: NSPanel = {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 48),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: HUDView(model: model))
        return panel
    }()

    func show(icon: String, value: Float, on screen: NSScreen?) {
        model.text = nil
        model.value = value
        present(icon: icon, for: 1.2, on: screen)
    }

    func show(icon: String, text: String, on screen: NSScreen?) {
        model.text = text
        present(icon: icon, for: 4, on: screen)
    }

    private func present(icon: String, for duration: TimeInterval, on screen: NSScreen?) {
        model.icon = icon
        guard let area = (screen ?? NSScreen.main)?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: area.midX - 130, y: area.maxY - 64))
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        hide?.cancel()
        let work = DispatchWorkItem { [panel] in
            NSAnimationContext.runAnimationGroup {
                $0.duration = 0.25
                panel.animator().alphaValue = 0
            }
        }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}

private final class HUDModel: ObservableObject {
    @Published var icon = "speaker.wave.2.fill"
    @Published var value: Float = 0
    @Published var text: String?
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: model.icon).frame(width: 24)
            if let text = model.text {
                Text(text).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
            } else {
                GeometryReader { geo in
                    Capsule().fill(.primary.opacity(0.18))
                        .overlay(alignment: .leading) {
                            Capsule().fill(.primary).frame(width: geo.size.width * CGFloat(model.value))
                        }
                        .clipShape(Capsule())
                }
                .frame(height: 6)
                Text("\(Int((model.value * 100).rounded()))")
                    .font(.system(size: 13, weight: .medium)).monospacedDigit()
                    .frame(width: 28, alignment: .trailing)
            }
        }
        .padding(.horizontal, 16)
        .frame(width: 260, height: 48)
        .background(.regularMaterial, in: Capsule())
    }
}
