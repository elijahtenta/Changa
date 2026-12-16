import Accelerate
import Foundation

// What the app hears in a piece of audio: tonal balance, key, tempo and sung pitch.

public struct Band {
    public let name: String
    public let low: Double
    public let high: Double
}

public enum Tone {
    public static let bands = [
        Band(name: "Sub (20-60 Hz)", low: 20, high: 60),
        Band(name: "Bass (60-250 Hz)", low: 60, high: 250),
        Band(name: "Low mids (250-500 Hz)", low: 250, high: 500),
        Band(name: "Mids (500 Hz-2 kHz)", low: 500, high: 2000),
        Band(name: "Presence (2-6 kHz)", low: 2000, high: 6000),
        Band(name: "Air (6-16 kHz)", low: 6000, high: 16000),
    ]

    /// Share of the sound's energy in each band, in dB relative to the whole (so they compare
    /// between a quiet file and a loud one), plus the spectral centre in Hz ("brightness").
    public static func balance(_ clip: AudioClip) -> (bands: [Double], centroid: Double) {
        let fft = FFT(size: 4096)
        let power = fft.averagePower(clip.mono)
        let hz = clip.sampleRate / Double(fft.size)
        var totals = [Double](repeating: 0, count: bands.count)
        var all = 0.0, weighted = 0.0
        for (k, p) in power.enumerated() where k > 0 {
            let f = Double(k) * hz
            guard f >= 20, f <= 16000 else { continue }
            all += Double(p)
            weighted += Double(p) * f
            if let i = bands.firstIndex(where: { f >= $0.low && f < $0.high }) { totals[i] += Double(p) }
        }
        guard all > 0 else { return (bands.map { _ in -120 }, 0) }
        return (totals.map { dB($0 / all) }, weighted / all)
    }
}

public struct MusicalKey: Equatable, CustomStringConvertible {
    public static let names = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
    public let tonic: Int      // 0 = C ... 11 = B
    public let minor: Bool
    public let confidence: Double // gap between the best and second-best fit, 0-1

    public init(tonic: Int, minor: Bool, confidence: Double = 1) {
        self.tonic = tonic; self.minor = minor; self.confidence = confidence
    }

    public var description: String { MusicalKey.names[tonic] + (minor ? " minor" : " major") }

    /// The seven pitch classes of the key's scale (natural minor for a minor key).
    public var scale: Set<Int> {
        Set((minor ? [0, 2, 3, 5, 7, 8, 10] : [0, 2, 4, 5, 7, 9, 11]).map { ($0 + tonic) % 12 })
    }

    public static func == (a: MusicalKey, b: MusicalKey) -> Bool { a.tonic == b.tonic && a.minor == b.minor }
}

public enum KeyFinder {
    static let major: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    static let minor: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    /// How much of each of the twelve notes is in the sound.
    public static func chroma(_ clip: AudioClip) -> [Double] {
        // A long window, so neighbouring low notes land in different bins. Below about 100 Hz
        // the bins are still wider than a semitone, so a sub bass alone cannot name the key.
        let fft = FFT(size: 16384)
        let power = fft.averagePower(clip.mono)
        let hz = clip.sampleRate / Double(fft.size)
        var chroma = [Double](repeating: 0, count: 12)
        for (k, p) in power.enumerated() where k > 0 {
            let f = Double(k) * hz
            guard f >= 100, f <= 2000 else { continue }
            let midi = 69 + 12 * log2(f / 440)
            chroma[((Int(midi.rounded()) % 12) + 12) % 12] += sqrt(Double(p))
        }
        return chroma
    }

    /// Best-fitting key, by matching the note content against the Krumhansl key profiles.
    public static func find(_ clip: AudioClip) -> MusicalKey? { find(chroma: chroma(clip)) }

    /// The key from how much of each of the twelve notes there is (from sound, or from MIDI notes).
    public static func find(chroma c: [Double]) -> MusicalKey? {
        guard c.count == 12 else { return nil }
        guard c.reduce(0, +) > 0 else { return nil }
        var scores: [(Double, Int, Bool)] = []
        for tonic in 0..<12 {
            let rotated = (0..<12).map { c[($0 + tonic) % 12] }
            scores.append((correlation(rotated, major), tonic, false))
            scores.append((correlation(rotated, minor), tonic, true))
        }
        scores.sort { $0.0 > $1.0 }
        return MusicalKey(tonic: scores[0].1, minor: scores[0].2, confidence: max(0, min(1, (scores[0].0 - scores[1].0) * 4)))
    }

    static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
        var num = 0.0, da = 0.0, db = 0.0
        for i in 0..<a.count {
            num += (a[i] - ma) * (b[i] - mb); da += (a[i] - ma) * (a[i] - ma); db += (b[i] - mb) * (b[i] - mb)
        }
        return da > 0 && db > 0 ? num / sqrt(da * db) : 0
    }
}

public enum TempoFinder {
    /// Beats per minute, from how regularly the sound's energy jumps. nil when there is no pulse.
    public static func find(_ clip: AudioClip) -> Double? {
        let x = clip.mono
        let size = 1024, hop = 256
        guard x.count > size * 8 else { return nil }
        let fft = FFT(size: size)
        var flux: [Float] = []
        var previous = [Float](repeating: 0, count: size / 2)
        x.withUnsafeBufferPointer { buf in
            var start = 0
            while start + size <= buf.count {
                let mag = fft.power(UnsafeBufferPointer(rebasing: buf[start..<start + size])).map { log1p(1000 * sqrt($0)) }
                var rise: Float = 0
                for k in 0..<mag.count { rise += max(0, mag[k] - previous[k]) }
                flux.append(rise)
                previous = mag
                start += hop
            }
        }
        let mean = vDSP.mean(flux)
        let onset = flux.map { max(0, $0 - mean) }
        guard vDSP.maximum(onset) > 0 else { return nil }
        let rate = clip.sampleRate / Double(hop) // onset samples per second
        let minLag = Int(rate * 60 / 200), maxLag = min(Int(rate * 60 / 55), onset.count / 2)
        guard maxLag > minLag + 2 else { return nil }
        var best = 0.0, bestLag = 0.0
        var scores = [Double](repeating: 0, count: maxLag + 2)
        onset.withUnsafeBufferPointer { o in
            for lag in (minLag - 1)...(maxLag + 1) {
                var dot: Float = 0
                vDSP_dotpr(o.baseAddress!, 1, o.baseAddress! + lag, 1, &dot, vDSP_Length(onset.count - lag))
                scores[lag] = Double(dot) / Double(onset.count - lag)
            }
        }
        for lag in minLag...maxLag {
            let bpm = 60 * rate / Double(lag)
            // Songs sit near 110 BPM far more often than at half or double that.
            let prior = exp(-0.5 * pow(log2(bpm / 110) / 0.8, 2))
            let score = scores[lag] * prior
            if score > best {
                best = score
                let (a, b, c) = (scores[lag - 1], scores[lag], scores[lag + 1])
                let denom = a - 2 * b + c
                bestLag = Double(lag) + (denom != 0 ? 0.5 * (a - c) / denom : 0)
            }
        }
        return bestLag > 0 ? 60 * rate / bestLag : nil
    }
}

/// One sung note: when, how long, and its pitch as a MIDI note number with decimals.
public struct SungNote {
    public let start: Double
    public let duration: Double
    public let pitch: Double

    public var nearestName: String {
        let n = Int(pitch.rounded())
        return MusicalKey.names[((n % 12) + 12) % 12] + String(n / 12 - 1)
    }
}

/// A sung note that sits off the song's key.
public struct OffKeyNote {
    public let note: SungNote
    public let target: Int      // MIDI number of the nearest note in the key
    public let cents: Double    // how far the note is from it; positive is sharp

    public var targetName: String { MusicalKey.names[((target % 12) + 12) % 12] + String(target / 12 - 1) }
}

public enum PitchTracker {
    /// The melody of a single voice, as notes (YIN pitch detection, then grouping).
    public static func notes(_ clip: AudioClip) -> [SungNote] {
        var x = clip.mono
        var fs = clip.sampleRate
        while fs > 32000 { // halve the rate: plenty for a voice, and four times quicker
            x = stride(from: 0, to: x.count - 1, by: 2).map { (x[$0] + x[$0 + 1]) / 2 }
            fs /= 2
        }
        let window = 1024, hop = 256
        let tauMin = Int(fs / 1000), tauMax = Int(fs / 70)
        guard x.count > window + tauMax else { return [] }
        let loud = Double(vDSP.rootMeanSquare(x))
        var track: [Double?] = []
        x.withUnsafeBufferPointer { buf in
            var diff = [Float](repeating: 0, count: tauMax + 1)
            var start = 0
            while start + window + tauMax <= buf.count {
                let base = buf.baseAddress! + start
                var rms: Float = 0
                vDSP_rmsqv(base, 1, &rms, vDSP_Length(window))
                if Double(rms) < max(loud * 0.15, 1e-4) { track.append(nil); start += hop; continue }
                for tau in 1...tauMax { vDSP_distancesq(base, 1, base + tau, 1, &diff[tau], vDSP_Length(window)) }
                var running: Float = 0, found: Double? = nil
                var cmnd = [Float](repeating: 1, count: tauMax + 1)
                for tau in 1...tauMax { running += diff[tau]; cmnd[tau] = running > 0 ? diff[tau] * Float(tau) / running : 1 }
                var tau = max(tauMin, 2)
                while tau < tauMax {
                    if cmnd[tau] < 0.15 {
                        while tau + 1 < tauMax, cmnd[tau + 1] < cmnd[tau] { tau += 1 }
                        let (a, b, c) = (Double(cmnd[tau - 1]), Double(cmnd[tau]), Double(cmnd[tau + 1]))
                        let denom = a - 2 * b + c
                        let exact = Double(tau) + (denom != 0 ? 0.5 * (a - c) / denom : 0)
                        found = 69 + 12 * log2(fs / exact / 440)
                        break
                    }
                    tau += 1
                }
                track.append(found)
                start += hop
            }
        }
        // Group neighbouring frames into notes. A note ends at silence, or when the pitch moves
        // more than 60 cents from the note's own middle and stays there for four frames (about
        // 45 ms): that catches a step to the next note even when the voice slides into it.
        var notes: [SungNote] = []
        var current: [Double] = [], drift: [Double] = [], begin = 0
        let frame = Double(hop) / fs
        func close(_ end: Int) {
            if current.count >= 6 { // at least about 70 ms
                let sorted = current.sorted()
                notes.append(SungNote(start: Double(begin) * frame, duration: Double(end - begin) * frame, pitch: sorted[sorted.count / 2]))
            }
            current = []
        }
        for (i, p) in track.enumerated() {
            guard let p = p else {
                current += drift; drift = []
                close(i)
                continue
            }
            if current.count >= 6, abs(p - current.sorted()[current.count / 2]) > 0.6 {
                drift.append(p)
                if drift.count >= 4 {
                    let from = i - drift.count + 1
                    close(from)
                    begin = from
                    current = drift
                    drift = []
                }
                continue
            }
            current += drift; drift = []
            if current.isEmpty { begin = i }
            current.append(p)
        }
        current += drift
        close(track.count)
        return notes
    }

    /// Notes of at least `minDuration` seconds that sit more than `tolerance` cents from the key.
    public static func offKey(_ notes: [SungNote], key: MusicalKey, tolerance: Double = 30, minDuration: Double = 0.12) -> [OffKeyNote] {
        let scale = key.scale
        return notes.compactMap { note in
            guard note.duration >= minDuration else { return nil }
            let near = Int(note.pitch.rounded())
            let target = [near, near - 1, near + 1, near - 2, near + 2]
                .filter { scale.contains((($0 % 12) + 12) % 12) }
                .min { abs(Double($0) - note.pitch) < abs(Double($1) - note.pitch) } ?? near
            let cents = (note.pitch - Double(target)) * 100
            return abs(cents) > tolerance ? OffKeyNote(note: note, target: target, cents: cents) : nil
        }
    }
}
