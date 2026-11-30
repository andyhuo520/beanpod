import BeanKit
import Foundation

/// 链接重下的校验依据：标称时长、字幕末句、旧音频实测时长取最大；候选实测值不参与基准。
nonisolated enum LinkMetadata {
    static func referenceDuration(infoJSON: Data?, vtt: String?, oldAudioDuration: Double?) -> Double? {
        var infoDuration: Double?
        if let infoJSON,
           let json = try? JSONSerialization.jsonObject(with: infoJSON) as? [String: Any] {
            infoDuration = (json["duration"] as? NSNumber).map(\.doubleValue)
        }
        var subtitleEnd: Double?
        if let vtt, let last = SubtitleParser.coalesce(SubtitleParser.parse(vtt)).last {
            subtitleEnd = last.end ?? last.start
        }
        return [infoDuration, subtitleEnd, oldAudioDuration].compactMap { $0 }.max()
    }
}
