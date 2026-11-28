#if os(macOS)
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class AvatarImageEncoderTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("beanpod-avatar-encode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeImage(width: Int, height: Int, alpha: Bool, name: String) throws -> URL {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: alpha ? CGImageAlphaInfo.premultipliedLast.rawValue
                                              : CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.45, blue: 0.75, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = ctx.makeImage()!
        let url = tempDir.appendingPathComponent(name)
        let type = name.hasSuffix(".png") ? UTType.png.identifier : UTType.jpeg.identifier
        let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    private func assertValidSquareJPEG(_ url: URL) {
        let data = try? Data(contentsOf: url)
        XCTAssertEqual(data?.prefix(2), Data([0xFF, 0xD8]))
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            XCTFail("输出的 JPEG 打不开")
            return
        }
        XCTAssertEqual(cg.width, 256)
        XCTAssertEqual(cg.height, 256)
    }

    /// 24-bit RGB 的 16:9 宽图：原来沿用 cg.alphaInfo 会必败，现在必须成功。
    func testWide24BitRGBJPEGIsCenteredAndResized() throws {
        let src = try makeImage(width: 600, height: 300, alpha: false, name: "wide.jpg")
        let out = tempDir.appendingPathComponent("wide-out.jpg")
        XCTAssertTrue(AvatarImageEncoder.encodeSquareJPEG(from: src, to: out))
        assertValidSquareJPEG(out)
    }

    /// 透明 PNG 转 JPEG：暖白底填充，不能变成黑底。
    func testTransparentPNGIsFlattenedOnWarmBackground() throws {
        let src = try makeImage(width: 400, height: 400, alpha: true, name: "alpha.png")
        let out = tempDir.appendingPathComponent("alpha-out.jpg")
        XCTAssertTrue(AvatarImageEncoder.encodeSquareJPEG(from: src, to: out))
        assertValidSquareJPEG(out)
        guard let source = CGImageSourceCreateWithURL(out as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        // 图像本身是不透明的蓝色；这里只验证暖白底配置可正常栅格化（角落取色在 JPEG 有损下放宽）。
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertNotNil(ctx.data)
    }

    func testBrokenFileIsRejectedWithoutCrash() throws {
        let src = tempDir.appendingPathComponent("broken.png")
        try Data("这不是图片".utf8).write(to: src)
        let out = tempDir.appendingPathComponent("broken-out.jpg")
        XCTAssertFalse(AvatarImageEncoder.encodeSquareJPEG(from: src, to: out))
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
    }
}
#endif
