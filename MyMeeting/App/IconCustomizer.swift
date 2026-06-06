import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 应用图标自定义（照搬 My-Portrait App customize）：选图 → squircle 裁剪 → 运行时换 Dock 图标 + 落盘持久化。
enum IconCustomizer {
    static var savedIconURL: URL { DatabasePaths.dataRoot.appendingPathComponent("custom-icon.png") }

    /// 选图 + 裁剪 + 应用 + 记录路径。返回是否成功。
    @MainActor static func pickAndApply() -> Bool {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose an image for the app icon"
        guard panel.runModal() == .OK, let src = panel.url else { return false }
        guard writeDockIcon(src: src, dest: savedIconURL) else { return false }
        ConfigStore.shared.update { $0.general.customIconPath = savedIconURL.path }
        applySavedIcon()
        return true
    }

    /// 启动时/改后应用已保存的自定义图标（无则不动，用 bundle 默认）。
    @MainActor static func applySavedIcon() {
        let path = ConfigStore.snapshot.general.customIconPath
        guard !path.isEmpty, let img = NSImage(contentsOfFile: path) else { return }
        NSApplication.shared.applicationIconImage = img
    }

    /// 恢复默认图标。
    @MainActor static func reset() {
        ConfigStore.shared.update { $0.general.customIconPath = "" }
        NSApplication.shared.applicationIconImage = nil
        try? FileManager.default.removeItem(at: savedIconURL)
    }

    // MARK: - squircle 裁剪（照搬 My-Portrait writeDockIcon：居中方裁 → 824/1024 body + 22.5% 圆角 + 透明留白）

    private static func writeDockIcon(src: URL, dest: URL) -> Bool {
        guard let cg = loadCGImage(src) else { return false }
        let cropped = centerSquareCrop(cg)
        let size = 1024
        let bodySize = Double(size) * (824.0 / 1024.0)
        let offset = (Double(size) - bodySize) / 2
        let radius = bodySize * 0.225
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.interpolationQuality = .high
        let bodyRect = CGRect(x: offset, y: offset, width: bodySize, height: bodySize)
        let path = CGPath(roundedRect: bodyRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState(); ctx.addPath(path); ctx.clip(); ctx.draw(cropped, in: bodyRect); ctx.restoreGState()
        guard let out = ctx.makeImage(),
              let dst = CGImageDestinationCreateWithURL(dest as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dst, out, nil)
        return CGImageDestinationFinalize(dst)
    }

    private static func loadCGImage(_ url: URL) -> CGImage? {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(s, 0, nil)
    }
    private static func centerSquareCrop(_ cg: CGImage) -> CGImage {
        let side = min(cg.width, cg.height)
        let r = CGRect(x: (cg.width - side) / 2, y: (cg.height - side) / 2, width: side, height: side)
        return cg.cropping(to: r) ?? cg
    }
}
