import SwiftUI
#if os(macOS)
import AppKit
private typealias PlatformImage = NSImage
#else
import UIKit
private typealias PlatformImage = UIImage
#endif

/// 全 App 统一的头像：预设线稿 / 本地受管照片 / 首字母 / 待认识声音。
/// 只有暖灰底 + 单玫瑰红强调 + Theme.speakers 六色，零蓝紫。
struct PersonAvatar: View {
    @Environment(BeanStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    let person: Person
    var size: CGFloat = 32

    private static let fileCache = NSCache<NSString, PlatformImage>()

    private var color: Color {
        Theme.speakers[abs(person.colorIndex) % Theme.speakers.count]
    }

    var body: some View {
        ZStack {
            if person.status == .pending {
                Circle().fill(Theme.warm200.opacity(0.8))
                Image(systemName: "person.wave.2")
                    .font(.system(size: size * 0.42)).foregroundStyle(Theme.warm500)
                Circle().strokeBorder(Theme.warm400.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            } else if let image = resolvedImage {
                if usesLocalPhoto {
                    // 本地照片直接填满圆形，零内边距，不做暖色衬底。
                    platformImage(image).resizable().scaledToFill()
                        .frame(width: size, height: size).clipped()
                } else {
                    // 透明线稿预设：深色模式衬暖浅底板，留一圈边距才看得清。
                    Circle().fill(colorScheme == .dark ? Theme.warm100 : color.opacity(0.14))
                    platformImage(image)
                        .resizable().scaledToFit()
                        .padding(size * 0.08)
                    Circle().strokeBorder(color.opacity(0.35), lineWidth: 1)
                }
            } else {
                Circle().fill(color.opacity(0.14))
                Text(person.isMe ? "我" : String((person.displayName.isEmpty ? "?" : person.displayName).prefix(1)))
                    .font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(color.opacity(0.9))
                Circle().strokeBorder(color.opacity(0.35), lineWidth: 1)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private func platformImage(_ image: PlatformImage) -> Image {
        #if os(macOS)
        return Image(nsImage: image)
        #else
        return Image(uiImage: image)
        #endif
    }

    private var usesLocalPhoto: Bool { person.avatarKey.hasPrefix("file:") && resolvedImage != nil }

    private var resolvedImage: PlatformImage? {
        if person.avatarKey.hasPrefix("file:") {
            let name = String(person.avatarKey.dropFirst(5))
            if let cached = Self.fileCache.object(forKey: name as NSString) { return cached }
            let url = store.dataRoot.appendingPathComponent("People/Avatars", isDirectory: true).appendingPathComponent(name)
            guard let image = PlatformImage(contentsOfFile: url.path) else { return defaultPreset }
            Self.fileCache.setObject(image, forKey: name as NSString)
            return image
        }
        if person.avatarKey.isEmpty { return defaultPreset }
        if person.avatarKey.hasPrefix("preset:"),
           let n = Int(person.avatarKey.dropFirst("preset:".count)), (1...12).contains(n) {
            return Self.preset(for: n)
        }
        return nil   // "initial" 走首字母分支
    }

    private var defaultPreset: PlatformImage? {
        // "" 按 UUID 稳定映射到 12 款之一。
        Self.preset(for: AvatarKeyRules.presetIndex(for: person.id))
    }

    private static func preset(for index: Int) -> PlatformImage? {
        let name = String(format: "avatar_%02d", index)
        guard let url = Bundle.main.url(forResource: name, withExtension: "png") else { return nil }
        return PlatformImage(contentsOfFile: url.path)
    }
}
