#if os(macOS)
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 头像图片的纯编码逻辑：真实 JPEG/PNG/HEIC → 居中裁 256×256 JPEG(0.85)，原子落盘。
/// 不依赖 BeanStore / PeopleDB，可在 PeopleDBTests 里用真实文件单测。
nonisolated enum AvatarImageEncoder {
    static let outputSize = 256
    static let jpegQuality: CFTimeInterval = 0.85

    /// 失败返回 false，不抛异常、不留下临时文件。
    static func encodeSquareJPEG(from sourceURL: URL, to destURL: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else { return false }
        // 16:9 横图先按短边缩放到 512，再裁正方形，避免 256 上限导致裁完放大糊掉。
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return false }

        let side = outputSize
        // 固定 32-bit sRGB：沿用原图的 alphaInfo/colorSpace 会让 24-bit JPEG、CMYK、灰度图全部失败。
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        // 先填暖白底，透明 PNG 转 JPEG 不会变黑底。
        ctx.setFillColor(CGColor(red: 0.98, green: 0.965, blue: 0.945, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))

        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let cropSide = min(w, h)
        guard let cropped = cg.cropping(to: CGRect(x: (w - cropSide) / 2, y: (h - cropSide) / 2,
                                                   width: cropSide, height: cropSide)) else { return false }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let squared = ctx.makeImage() else { return false }

        let dir = destURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent("." + destURL.lastPathComponent + "." + UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let dest = CGImageDestinationCreateWithURL(temp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, squared, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return false }
        do {
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.replaceItemAt(destURL, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: destURL)
            }
        } catch { return false }
        return true
    }
}
#endif
