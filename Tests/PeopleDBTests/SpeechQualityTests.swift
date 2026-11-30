import Foundation
import XCTest

final class SpeechQualityTests: XCTestCase {
    private let rate = 16_000

    /// 正常语速：0.4 幅度的语音带（带停顿），应通过两档门控。
    private func speech(seconds: Double = 6, amplitude: Float = 0.4) -> [Float] {
        let n = Int(seconds * Double(rate))
        return (0..<n).map { i in
            let t = Double(i) / Double(rate)
            let phrase = sin(t * 2 * .pi * 180) * 0.6 + sin(t * 2 * .pi * 320) * 0.4
            let envelope: Float = (t.truncatingRemainder(dividingBy: 1.2) < 0.75) ? 1 : 0.03
            return amplitude * Float(phrase) * envelope
        }
    }

    private func noise(seconds: Double = 6) -> [Float] {
        var seed: UInt64 = 9_876_543_210
        let n = Int(seconds * Double(rate))
        return (0..<n).map { _ in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int64(seed >> 33)) / Float(Int64.max) * 0.6 - 0.3
        }
    }

    func testNormalSpeechPassesBothGates() {
        let samples = speech()
        let profile = SpeechQuality.profile(samples)
        XCTAssertGreaterThan(profile.refP90, 0.06)
        XCTAssertTrue(SpeechQuality.passes(samples, gate: .speakerCard, profile: profile))
        XCTAssertTrue(SpeechQuality.passes(samples, gate: .asr, profile: profile))
    }

    func testBroadbandNoiseIsRejected() {
        let samples = noise()
        XCTAssertFalse(SpeechQuality.passes(samples, gate: .speakerCard))
        XCTAssertFalse(SpeechQuality.passes(samples, gate: .asr))
    }

    func testVeryQuietAudioIsRejectedByAbsoluteLoudness() {
        let samples = speech(seconds: 4, amplitude: 0.001)
        XCTAssertFalse(SpeechQuality.passes(samples, gate: .speakerCard))
        XCTAssertFalse(SpeechQuality.passes(samples, gate: .asr))
    }

    /// 低沉男声的低频能量占比很高，门控不能按低频一刀切。
    func testDeepMaleVoiceIsNotRejectedForLowFrequency() {
        let n = rate * 4
        let samples = (0..<n).map { i -> Float in
            let t = Double(i) / Double(rate)
            let envelope: Float = (t.truncatingRemainder(dividingBy: 1.0) < 0.7) ? 1 : 0.02
            return 0.3 * Float(sin(t * 2 * .pi * 110)) * envelope
        }
        XCTAssertTrue(SpeechQuality.passes(samples, gate: .asr))
    }

    /// 拟真人声：多阶谐波 + 0.3% 功率的辅音高频，不应被当成宽带噪声误杀。
    func testHarmonicVoiceWithTinyConsonantEnergyPasses() {
        let n = rate * 6
        let samples = (0..<n).map { i -> Float in
            let t = Double(i) / Double(rate)
            let envelope: Float = (t.truncatingRemainder(dividingBy: 1.2) < 0.8) ? 1 : 0.03
            var v = 0.0
            for (harmonic, amplitude) in [(1, 0.5), (2, 0.25), (3, 0.16), (4, 0.10), (6, 0.06)] {
                v += amplitude * sin(t * 2 * .pi * 150 * Double(harmonic))
            }
            // 高频辅音功率约占 0.3%：幅度 ≈ sqrt(0.003) × 主幅度。
            v += 0.028 * sin(t * 2 * .pi * 5_200)
            return Float(v) * envelope
        }
        let profile = SpeechQuality.profile(samples)
        let asr = SpeechQuality.assess(samples, gate: .asr, profile: profile)
        XCTAssertTrue(asr.passes, asr.reasons.joined(separator: ","))
        XCTAssertTrue(SpeechQuality.passes(samples, gate: .speakerCard, profile: profile))
    }

    /// 比主声低 -24 dB 的远场人声：两档门控都要拒绝。
    func testFarFieldVoice24dBQuieterIsRejected() {
        let main = speech(seconds: 6, amplitude: 0.4)
        let profile = SpeechQuality.profile(main)
        let factor = pow(10, -24.0 / 20.0)
        let quiet = main.map { $0 * Float(factor) }
        let card = SpeechQuality.assess(quiet, gate: .speakerCard, profile: profile)
        let asr = SpeechQuality.assess(quiet, gate: .asr, profile: profile)
        XCTAssertFalse(card.passes)
        XCTAssertFalse(asr.passes)
    }

    /// 整篇都录得轻（refP90 < 0.06）时不做相对主声裁剪，轻声对话照常放行。
    func testQuietRecordingIsNotCutByRelativeGate() {
        let samples = speech(seconds: 4, amplitude: 0.03)
        let profile = SpeechQuality.profile(samples)
        XCTAssertLessThan(profile.refP90, 0.06)
        XCTAssertTrue(SpeechQuality.passes(samples, gate: .asr, profile: profile))
    }
}
