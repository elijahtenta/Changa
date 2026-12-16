import AVFoundation
import Accelerate

/// Audio read from a file: one array of samples per channel, all the same length.
public struct AudioClip {
    public let sampleRate: Double
    public let channels: [[Float]]

    public init(sampleRate: Double, channels: [[Float]]) {
        self.sampleRate = sampleRate
        self.channels = channels
    }

    public var frameCount: Int { channels.first?.count ?? 0 }
    public var duration: Double { Double(frameCount) / sampleRate }

    /// All channels averaged into one.
    public var mono: [Float] {
        guard let first = channels.first else { return [] }
        if channels.count == 1 { return first }
        var sum = [Float](repeating: 0, count: first.count)
        for ch in channels { vDSP.add(sum, ch, result: &sum) }
        return vDSP.divide(sum, Float(channels.count))
    }
}

public enum AudioError: Error, LocalizedError {
    case unreadable(String)
    public var errorDescription: String? {
        switch self { case .unreadable(let name): return "\(name) could not be read as audio." }
    }
}

public enum AudioLoader {
    public static let extensions: Set<String> = ["wav", "aif", "aiff", "caf", "mp3", "m4a", "flac", "aac"]

    /// Reads a whole audio file (up to `maxSeconds`) as 32-bit float samples.
    public static func load(_ url: URL, maxSeconds: Double = 900) throws -> AudioClip {
        guard let file = try? AVAudioFile(forReading: url) else { throw AudioError.unreadable(url.lastPathComponent) }
        let format = file.processingFormat
        let frames = AVAudioFrameCount(min(Double(file.length), maxSeconds * format.sampleRate))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw AudioError.unreadable(url.lastPathComponent)
        }
        do { try file.read(into: buffer, frameCount: frames) } catch { throw AudioError.unreadable(url.lastPathComponent) }
        guard let data = buffer.floatChannelData else { throw AudioError.unreadable(url.lastPathComponent) }
        let n = Int(buffer.frameLength)
        let channels = (0..<Int(format.channelCount)).map { Array(UnsafeBufferPointer(start: data[$0], count: n)) }
        return AudioClip(sampleRate: format.sampleRate, channels: channels)
    }
}

/// Power spectrum of fixed-size frames.
public final class FFT {
    public let size: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let window: [Float]

    public init(size: Int) {
        precondition(size > 0 && size & (size - 1) == 0, "FFT size must be a power of two")
        self.size = size
        log2n = vDSP_Length(log2(Double(size)))
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Power in each of the first size/2 bins of one windowed frame.
    public func power(_ frame: UnsafeBufferPointer<Float>) -> [Float] {
        let half = size / 2
        var windowed = [Float](repeating: 0, count: size)
        vDSP_vmul(frame.baseAddress!, 1, window, 1, &windowed, 1, vDSP_Length(size))
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var out = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBytes { raw in
                    vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &out, 1, vDSP_Length(half))
            }
        }
        return out
    }

    /// Average power spectrum over the whole signal (frames overlap by half).
    public func averagePower(_ x: [Float]) -> [Float] {
        let half = size / 2
        var sum = [Float](repeating: 0, count: half)
        var count = 0
        x.withUnsafeBufferPointer { buf in
            var start = 0
            while start + size <= buf.count {
                let p = power(UnsafeBufferPointer(rebasing: buf[start..<start + size]))
                vDSP.add(sum, p, result: &sum)
                count += 1
                start += half
            }
        }
        return count > 0 ? vDSP.divide(sum, Float(count)) : sum
    }
}

func dB(_ power: Double) -> Double { 10 * log10(max(power, 1e-12)) }
