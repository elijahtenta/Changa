import Accelerate
import Foundation

/// Loudness the way broadcast and streaming services measure it (ITU-R BS.1770, gated).
public struct LoudnessReport {
    public let integratedLUFS: Double   // -infinity for silence
    public let peakDBFS: Double         // highest sample peak
    public let crestDB: Double          // peak minus average level: how spiky the sound is
    public let shortTermRangeLU: Double // spread between quiet and loud passages
}

struct Biquad {
    let b0, b1, b2, a1, a2: Double

    func apply(_ x: [Float]) -> [Float] {
        var y = [Float](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<x.count {
            let xn = Double(x[i])
            let yn = b0 * xn + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = xn; y2 = y1; y1 = yn
            y[i] = Float(yn)
        }
        return y
    }

    /// The two "K-weighting" filters of BS.1770, worked out for any sample rate.
    static func kWeighting(sampleRate fs: Double) -> [Biquad] {
        var filters: [Biquad] = []
        do { // high shelf: +4 dB above about 1.7 kHz
            let a = pow(10, 3.999843853973347 / 40), w = 2 * Double.pi * 1681.974450955533 / fs
            let alpha = sin(w) / (2 * 0.7071752369554196), c = cos(w), s = 2 * sqrt(a) * alpha
            let a0 = (a + 1) - (a - 1) * c + s
            filters.append(Biquad(b0: a * ((a + 1) + (a - 1) * c + s) / a0, b1: -2 * a * ((a - 1) + (a + 1) * c) / a0,
                                  b2: a * ((a + 1) + (a - 1) * c - s) / a0,
                                  a1: 2 * ((a - 1) - (a + 1) * c) / a0, a2: ((a + 1) - (a - 1) * c - s) / a0))
        }
        do { // high pass at about 38 Hz
            let w = 2 * Double.pi * 38.13547087602444 / fs
            let alpha = sin(w) / (2 * 0.5003270373238773), c = cos(w), a0 = 1 + alpha
            filters.append(Biquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0, a1: -2 * c / a0, a2: (1 - alpha) / a0))
        }
        return filters
    }
}

public enum Loudness {
    public static func measure(_ clip: AudioClip) -> LoudnessReport {
        let fs = clip.sampleRate
        let weighted = clip.channels.map { ch in Biquad.kWeighting(sampleRate: fs).reduce(ch) { $1.apply($0) } }
        let block = Int(0.4 * fs), step = Int(0.1 * fs)
        var blocks: [Double] = [] // summed mean square of each 400 ms block
        var start = 0
        while start + block <= clip.frameCount {
            var total = 0.0
            for ch in weighted {
                var ms: Float = 0
                ch.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + start, 1, &ms, vDSP_Length(block)) }
                total += Double(ms)
            }
            blocks.append(total)
            start += step
        }
        let lufs: (Double) -> Double = { -0.691 + 10 * log10(max($0, 1e-12)) }
        let mean: ([Double]) -> Double = { $0.isEmpty ? 0 : $0.reduce(0, +) / Double($0.count) }
        let heard = blocks.filter { lufs($0) > -70 }
        let relativeGate = lufs(mean(heard)) - 10
        let kept = heard.filter { lufs($0) > relativeGate }
        let integrated = kept.isEmpty ? -Double.infinity : lufs(mean(kept))

        var peak: Float = 0
        for ch in clip.channels { peak = max(peak, vDSP.maximumMagnitude(ch)) }
        var sumSquares = 0.0
        for ch in clip.channels { sumSquares += Double(vDSP.meanSquare(ch)) }
        let rms = 10 * log10(max(sumSquares / Double(max(clip.channels.count, 1)), 1e-12))
        let peakDB = 20 * log10(max(Double(peak), 1e-6))

        // Range: 3-second windows, gated 20 LU under their mean, 10th to 95th percentile.
        var shortTerm: [Double] = []
        let hops = 30 // 3 s of 100 ms steps
        if blocks.count >= hops {
            var i = 0
            while i + hops <= blocks.count {
                shortTerm.append(lufs(mean(Array(blocks[i..<i + hops]))))
                i += 10
            }
        }
        let audible = shortTerm.filter { $0 > -70 }
        var range = 0.0
        if audible.count >= 4 {
            let gate = lufs(mean(audible.map { pow(10, ($0 + 0.691) / 10) })) - 20
            let sorted = audible.filter { $0 > gate }.sorted()
            if sorted.count >= 2 {
                range = sorted[Int(Double(sorted.count - 1) * 0.95)] - sorted[Int(Double(sorted.count - 1) * 0.10)]
            }
        }
        return LoudnessReport(integratedLUFS: integrated, peakDBFS: peakDB, crestDB: peakDB - rms, shortTermRangeLU: range)
    }
}
