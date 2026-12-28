// 生成 App 图标源图：swift Tools/MakeIcon.swift <输出目录>
//
// 输出 1024×1024 的 PNG，交给 make-icon.sh 切成各档尺寸并组装 icns。
// 按 macOS 图标规范布局：1024 画布内是 824×824 的连续圆角方形，四周留白给投影。

import SwiftUI
import AppKit

let canvas: CGFloat = 1024
let plate: CGFloat = 824          // 内容区边长
let corner: CGFloat = 185         // 连续圆角半径，约为内容区的 22.5%

struct IconView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.36, green: 0.55, blue: 1.00),
                            Color(red: 0.35, green: 0.24, blue: 0.86),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                // 顶部高光，模仿 macOS 图标的受光面。
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [.white.opacity(0.28), .clear],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 2)
                )
                .frame(width: plate, height: plate)
                .shadow(color: .black.opacity(0.28), radius: 22, x: 0, y: 14)

            // 显示器符号。
            Image(systemName: "play.display")
                .font(.system(size: plate * 0.44, weight: .medium))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.22), radius: 14, x: 0, y: 8)
        }
        .frame(width: canvas, height: canvas)
    }
}

@MainActor
func render(to url: URL) throws {
    let renderer = ImageRenderer(content: IconView())
    renderer.scale = 1
    renderer.isOpaque = false

    guard let image = renderer.nsImage,
          let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "MakeIcon", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "渲染失败"])
    }
    try png.write(to: url)
}

let outDir = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

let out = outDir.appendingPathComponent("icon-1024.png")
try MainActor.assumeIsolated { try render(to: out) }
print("已生成 \(out.path)")
