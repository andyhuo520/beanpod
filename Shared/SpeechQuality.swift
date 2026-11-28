import Accelerate
import Foundation

/// 一段录音全篇的参考电平。只依赖 Foundation + Accelerate，可在 Mac/iPhone/测试中复用。
nonisolated struct RecordingAudioProfile: Sendable {
    var noiseFloor: Float       // 20ms 帧 RMS 的 p20
    var refP90: Float           // 活跃帧（RMS > 0.008）的 p90
    var frameCount: Int
}

nonisolated enum SpeechQualityGate: Sendable {
    /// 建人物卡：门槛更严，宁可不建卡也不给噪声建档。
    case speakerCard
    /// 送 ASR：门槛略松，但仍要挡住纯噪声。
    case asr
}

nonisolated struct SpeechQualityAssessment: Sendable {
    var passes: Bool
    var qualityScore: Double
    var reasons: [String]
}

/// 三段式降噪的第二关：纯声学质量门控。全部 nonisolated 纯函数，不带任何模型或 AppKit 依赖。
nonisolated enum SpeechQuality {
    static let frameSamples = 320                  // 20 ms @ 16 kHz
    private static let activeFloor: Float = 0.008
    private static let fftSize: Int = 256

    /// 全篇参考电平：20 ms 帧算 RMS，抽样上限约 15,000 帧，避免长录音一次性开大数组。
    static func profile(_ samples: [Float], maxFrames: Int = 15_000) -> RecordingAudioProfile {
        let count = samples.count / frameSamples
        guard count > 0 else { return RecordingAudioProfile(noiseFloor: 0, refP90: 0, frameCount: 0) }
        let strideFrames = max(1, (count + maxFrames - 1) / maxFrames)
        var rms: [Float] = []
        rms.reserveCapacity(min(count, maxFrames))
        for f in stride(from: 0, to: count, by: strideFrames) {
            let base = f * frameSamples
            rms.append(rmsOf(samples, base..<(base + frameSamples)))
        }
        return RecordingAudioProfile(
            noiseFloor: percentile(rms, 0.20),
            refP90: percentile(rms.filter { $0 > activeFloor }, 0.90),
            frameCount: rms.count)
    }

    /// 两档门控。profile 为空时按当前片段自己算参考（短片段、单测友好）。
    static func assess(_ samples: [Float], gate: SpeechQualityGate,
                       profile: RecordingAudioProfile? = nil) -> SpeechQualityAssessment {
        let reference = profile ?? Self.profile(samples)
        let count = samples.count / frameSamples
        guard count >= 3 else {
            return SpeechQualityAssessment(passes: false, qualityScore: 0, reasons: ["太短，无法判断语音质量"])
        }
        var values: [Float] = []
        values.reserveCapacity(count)
        for f in 0..<count {
            let base = f * frameSamples
            values.append(rmsOf(samples, base..<(base + frameSamples)))
        }
        let p90 = percentile(values, 0.90)
        let overall = rmsOf(samples, 0..<samples.count)
        let p20 = percentile(values, 0.20)
        let active = values.filter { $0 > max(0.012, p20 * 1.6) }
        let activeRatio = Float(active.count) / Float(count)
        let dyn = p90 / max(p20, 1e-4)

        // 相对主声响度只在整篇足够响时生效：整条都录得轻，不能把轻声对话全裁掉。
        var relative: Float = 1
        if reference.refP90 >= 0.06 { relative = p90 / reference.refP90 }
        let spectrum = spectral(samples)
        var reasons: [String] = []
        var margins: [Double] = []

        func check(_ ok: Bool, _ margin: Double, _ why: String) {
            margins.append(max(0, min(1, margin)))
            if !ok { reasons.append(why) }
        }
        switch gate {
        case .speakerCard:
            check(p90 >= 0.015 && overall >= 0.008, min(Double(p90 / 0.015), Double(overall / 0.008)), "绝对响度太低")
            check(relative >= 0.12, Double(relative / 0.12), "比主声低超过 -18 dB")
            check(!(spectrum.flatness > 0.22 && spectrum.highBandRatio > 0.025) && spectrum.flatness <= 0.30,
                  1 - Double(max(0, spectrum.flatness - 0.22) / 0.08), "宽带非人声杂音")
            check(dyn >= 2.2 && activeRatio >= 0.20,
                  min(Double(dyn / 2.2), Double(activeRatio / 0.20)), "动态信噪比或活跃度不足")
        case .asr:
            check(p90 >= 0.010 && overall >= 0.005, min(Double(p90 / 0.010), Double(overall / 0.005)), "绝对响度太低")
            check(relative >= 0.08, Double(relative / 0.08), "比主声低超过 -22 dB")
            check(!(spectrum.flatness > 0.28 && spectrum.highBandRatio > 0.03),
                  1 - Double(max(0, spectrum.flatness - 0.28) / 0.02), "宽带非人声杂音")
            check(dyn >= 1.9 && activeRatio >= 0.12,
                  min(Double(dyn / 1.9), Double(activeRatio / 0.12)), "动态信噪比或活跃度不足")
        }
        let score = margins.isEmpty ? 0 : margins.reduce(0, +) / Double(margins.count)
        return SpeechQualityAssessment(passes: reasons.isEmpty, qualityScore: max(0, min(1, score)), reasons: reasons)
    }

    static func passes(_ samples: [Float], gate: SpeechQualityGate,
                       profile: RecordingAudioProfile? = nil) -> Bool {
        assess(samples, gate: gate, profile: profile).passes
    }

    // MARK: - 基础量

    private static func rmsOf(_ samples: [Float], _ range: Range<Int>) -> Float {
        let lo = max(0, range.lowerBound), hi = min(samples.count, range.upperBound)
        guard hi > lo else { return 0 }
        var sum: Float = 0
        for i in lo..<hi { sum += samples[i] * samples[i] }
        return (sum / Float(hi - lo)).squareRoot()
    }

    private static func percentile(_ values: [Float], _ p: Double) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let i = min(sorted.count - 1, max(0, Int((Double(sorted.count) - 1) * p)))
        return sorted[i]
    }

    /// 256 点 Hann FFT：300–3400 Hz 的频谱平坦度与 >3400 Hz 的能量占比。抽样最多 32 帧。
    private static func spectral(_ samples: [Float]) -> (flatness: Float, highBandRatio: Float) {
        let frames = samples.count / fftSize
        guard frames > 0 else { return (0, 0) }
        let step = max(1, frames / 32)
        let log2n = vDSP_Length(log2(Double(fftSize)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTDirection(kFFTDirection_Forward)) else { return (0, 0) }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        var real = [Float](repeating: 0, count: fftSize / 2)
        var imag = [Float](repeating: 0, count: fftSize / 2)
        var magnitudes = [Float](repeating: 0, count: fftSize / 2)
        var flatSum: Float = 0, flatCount: Float = 0, highSum: Float = 0, totalSum: Float = 0

        for f in stride(from: 0, to: frames, by: step) {
            let base = f * fftSize
            var frame = [Float](repeating: 0, count: fftSize)
            for i in 0..<fftSize { frame[i] = samples[base + i] * window[i] }
            real.withUnsafeMutableBufferPointer { r in
                imag.withUnsafeMutableBufferPointer { im in
                    var complex = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
                    frame.withUnsafeBytes { raw in
                        guard let src = raw.baseAddress?.assumingMemoryBound(to: DSPComplex.self) else { return }
                        vDSP_ctoz(src, 2, &complex, 1, vDSP_Length(fftSize / 2))
                    }
                    vDSP_fft_zrip(setup, &complex, 1, log2n, FFTDirection(kFFTDirection_Forward))
                }
            }
            // 幅值从 SplitComplex 的实部/虚部直接取。
            for i in 0..<fftSize / 2 {
                let mag = (real[i] * real[i] + imag[i] * imag[i]).squareRoot()
                magnitudes[i] = mag
            }
            let binHz = 16_000.0 / Double(fftSize)
            let lo = Int((300.0 / binHz).rounded()), hi = min(magnitudes.count - 1, Int((3400.0 / binHz).rounded()))
            guard hi > lo else { continue }
            var sum: Float = 0, logSum: Float = 0
            for i in lo...hi {
                let m = max(magnitudes[i], 1e-8)
                sum += m; logSum += logf(m)
            }
            let geo = expf(logSum / Float(hi - lo + 1))
            flatSum += geo / max(sum / Float(hi - lo + 1), 1e-8)
            flatCount += 1
            let speechBand = (0..<lo).reduce(Float(0)) { $0 + magnitudes[$1] }
            let highBand = (hi + 1..<magnitudes.count).reduce(Float(0)) { $0 + magnitudes[$1] }
            totalSum += speechBand + highBand + sum
            highSum += highBand
        }
        return (flatCount > 0 ? flatSum / flatCount : 0, totalSum > 0 ? highSum / totalSum : 0)
    }
}
