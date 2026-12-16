import Foundation

/// The sounds and notes Changa puts into a demo project: a short song in A minor at 90 BPM with
/// a lead vocal line (three notes sung flat on purpose, so there is something to correct), an
/// ad-lib line, a percussion loop, and a MIDI file with drums, bass, keys and a lead synth.
/// Everything is generated here; nothing is downloaded or copied from anyone's music.
public enum DemoMaterial {
    public static let bpm = 90.0
    public static let bars = 8
    public static let sampleRate = 48000.0
    static let melody = [69, 72, 76, 74, 72, 69, 67, 69, 72, 76, 77, 76, 74, 72, 71, 69]
    /// Beats (counted from 0) where the vocal is flat, and by how many semitones.
    public static let flatNotes: [Int: Double] = [5: -0.45, 11: -0.40, 21: -0.45]

    static func hz(_ midi: Double) -> Double { 440 * pow(2, (midi - 69) / 12) }

    /// 16-bit mono WAV bytes for samples in -1...1.
    public static func wav(_ samples: [Float], sampleRate: Double = sampleRate) -> Data {
        var data = Data()
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); le(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); le(UInt32(16)); le(UInt16(1)); le(UInt16(1))
        le(UInt32(sampleRate)); le(UInt32(sampleRate) * 2); le(UInt16(2)); le(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); le(bytes)
        for s in samples { le(Int16(max(-1, min(1, s)) * 32000)) }
        return data
    }

    /// The three audio parts, by track name.
    public static func audio() -> [(name: String, samples: [Float])] {
        let beat = 60 / bpm
        let n = Int(sampleRate * Double(bars) * 4 * beat)
        var vocal = [Float](repeating: 0, count: n), adlib = vocal, perc = vocal
        var seed: UInt64 = 7
        func noise() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 30) - 1 }
        func tone(_ f: Double, _ t: Double, _ harmonics: [Double]) -> Double {
            var v = 0.0
            for (k, a) in harmonics.enumerated() { v += a * sin(2 * .pi * f * Double(k + 1) * t) }
            return v
        }
        for i in 0..<n {
            let t = Double(i) / sampleRate, b = t / beat
            let whole = Int(b), k = whole % 32, into = (b - Double(whole)) * beat
            let env = min(1, into / 0.02) * min(1, (beat - into) / 0.05)
            vocal[i] = Float(0.30 * env * tone(hz(Double(melody[k % 16]) + (flatNotes[k] ?? 0)), t, [1.0, 0.4, 0.2]))
            if whole % 4 == 3 { adlib[i] = Float(0.10 * env * tone(hz(Double(melody[k % 16]) + 12), t, [1.0, 0.2])) }
            let half = (b * 2).truncatingRemainder(dividingBy: 1) * beat / 2
            perc[i] = Float(0.25 * noise() * exp(-half * 70) * (Int(b * 2) % 2 == 1 ? 1.0 : 0.5))
        }
        return [("Lead Vocal", vocal), ("Adlibs", adlib), ("Perc Loop", perc)]
    }

    /// A Standard MIDI File (format 1) with a tempo track and four named tracks.
    public static func midiFile() -> Data {
        let ppq = 480
        func vlq(_ value: Int) -> [UInt8] {
            var v = value, out = [UInt8(v & 0x7F)]
            v >>= 7
            while v > 0 { out.insert(UInt8(v & 0x7F) | 0x80, at: 0); v >>= 7 }
            return out
        }
        func be32(_ v: Int) -> [UInt8] { [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        func chunk(_ body: [UInt8]) -> [UInt8] { Array("MTrk".utf8) + be32(body.count) + body }
        func track(_ name: String, channel: UInt8, program: UInt8?, notes: [(start: Double, length: Double, pitch: Int)], velocity: UInt8) -> [UInt8] {
            var body: [UInt8] = [0x00, 0xFF, 0x03] + vlq(name.utf8.count) + Array(name.utf8)
            if let program { body += [0x00, 0xC0 | channel, program] }
            var events: [(tick: Int, on: Bool, pitch: Int)] = []
            for n in notes {
                events.append((Int(n.start * Double(ppq)), true, n.pitch))
                events.append((Int((n.start + n.length) * Double(ppq)), false, n.pitch))
            }
            events.sort { $0.tick != $1.tick ? $0.tick < $1.tick : (!$0.on && $1.on) }
            var at = 0
            for e in events {
                body += vlq(e.tick - at) + [(e.on ? 0x90 : 0x80) | channel, UInt8(e.pitch), e.on ? velocity : 0]
                at = e.tick
            }
            return chunk(body + [0x00, 0xFF, 0x2F, 0x00])
        }
        let usPerBeat = Int(60_000_000 / bpm)
        let tempo = chunk([0x00, 0xFF, 0x51, 0x03, UInt8((usPerBeat >> 16) & 0xFF), UInt8((usPerBeat >> 8) & 0xFF), UInt8(usPerBeat & 0xFF),
                           0x00, 0xFF, 0x58, 0x04, 0x04, 0x02, 0x18, 0x08, 0x00, 0xFF, 0x59, 0x02, 0x00, 0x01, 0x00, 0xFF, 0x2F, 0x00])
        var drums: [(Double, Double, Int)] = [], bass: [(Double, Double, Int)] = [], keys: [(Double, Double, Int)] = [], lead: [(Double, Double, Int)] = []
        let roots = [45, 45, 41, 43]
        for b in 0..<(bars * 4) {
            let t = Double(b)
            drums.append((t, 0.25, b % 2 == 0 ? 36 : 38))
            drums.append((t, 0.2, 42)); drums.append((t + 0.5, 0.2, 42))
            let root = roots[(b / 4) % 4]
            bass.append((t, 0.9, root - 12))
            if b % 4 == 0 { for p in [root + 12, root + 15, root + 19] { keys.append((t, 3.8, p)) } }
            if b % 8 < 4 { lead.append((t, 0.9, melody[b % 16] + 12)) }
        }
        let header = Array("MThd".utf8) + be32(6) + [0x00, 0x01, 0x00, 0x05, UInt8(ppq >> 8), UInt8(ppq & 0xFF)]
        let all = header + tempo
            + track("Drums", channel: 9, program: nil, notes: drums.map { (start: $0.0, length: $0.1, pitch: $0.2) }, velocity: 100)
            + track("Bass", channel: 0, program: 33, notes: bass.map { (start: $0.0, length: $0.1, pitch: $0.2) }, velocity: 100)
            + track("Keys", channel: 1, program: 4, notes: keys.map { (start: $0.0, length: $0.1, pitch: $0.2) }, velocity: 80)
            + track("Lead Synth", channel: 2, program: 80, notes: lead.map { (start: $0.0, length: $0.1, pitch: $0.2) }, velocity: 90)
        return Data(all)
    }

    /// Writes the audio and MIDI into a folder. Returns the audio files, then the MIDI file.
    public static func write(to folder: URL) throws -> (audio: [URL], midi: URL) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var files: [URL] = []
        for part in audio() {
            let url = folder.appendingPathComponent(part.name + ".wav")
            try wav(part.samples).write(to: url)
            files.append(url)
        }
        let midi = folder.appendingPathComponent("Demo Instruments.mid")
        try midiFile().write(to: midi)
        return (files, midi)
    }
}

/// What a Standard MIDI File holds, read without playing it: enough to tell its key, tempo and
/// which parts are in it. MIDI has no sound of its own, so there is no loudness to measure.
public struct MIDIReading {
    public struct Part { public let name: String; public let notes: Int; public let lowest: Int; public let highest: Int; public let drums: Bool }
    public var tempo: Double?
    public var parts: [Part] = []
    /// How much time is spent on each of the twelve notes (drums left out), for finding the key.
    public var chroma = [Double](repeating: 0, count: 12)

    public var key: MusicalKey? { KeyFinder.find(chroma: chroma) }

    public static func read(_ data: Data) -> MIDIReading? {
        let b = [UInt8](data)
        guard b.count > 14, Array(b[0..<4]) == Array("MThd".utf8) else { return nil }
        var reading = MIDIReading()
        var i = 8 + Int(b[4]) << 24 + Int(b[5]) << 16 + Int(b[6]) << 8 + Int(b[7])
        while i + 8 <= b.count, Array(b[i..<(i + 4)]) == Array("MTrk".utf8) {
            let length = Int(b[i + 4]) << 24 | Int(b[i + 5]) << 16 | Int(b[i + 6]) << 8 | Int(b[i + 7])
            let end = min(i + 8 + length, b.count)
            var p = i + 8, status: UInt8 = 0, tick = 0
            var name = "", count = 0, low = 127, high = 0, drums = false
            var started: [Int: Int] = [:]
            func vlq() -> Int { var v = 0; while p < end { let c = b[p]; p += 1; v = v << 7 | Int(c & 0x7F); if c & 0x80 == 0 { break } }; return v }
            while p < end {
                tick += vlq()
                guard p < end else { break }
                if b[p] & 0x80 != 0 { status = b[p]; p += 1 }
                if status == 0xFF {
                    guard p < end else { break }
                    let type = b[p]; p += 1
                    let len = vlq()
                    if type == 0x03, p + len <= end { name = String(decoding: b[p..<(p + len)], as: UTF8.self) }
                    if type == 0x51, len == 3, p + 3 <= end {
                        let us = Int(b[p]) << 16 | Int(b[p + 1]) << 8 | Int(b[p + 2])
                        if us > 0, reading.tempo == nil { reading.tempo = 60_000_000 / Double(us) }
                    }
                    p += len
                } else if status == 0xF0 || status == 0xF7 {
                    p += vlq()
                } else {
                    let kind = status & 0xF0, channel = status & 0x0F
                    let size = (kind == 0xC0 || kind == 0xD0) ? 1 : 2
                    guard p + size <= end else { break }
                    if kind == 0x90, b[p + 1] > 0 {
                        count += 1; low = min(low, Int(b[p])); high = max(high, Int(b[p]))
                        if channel == 9 { drums = true } else { started[Int(b[p])] = tick }
                    } else if kind == 0x80 || kind == 0x90, let from = started.removeValue(forKey: Int(b[p])) {
                        reading.chroma[Int(b[p]) % 12] += Double(tick - from)
                    }
                    p += size
                }
            }
            if count > 0 { reading.parts.append(Part(name: name, notes: count, lowest: low, highest: high, drums: drums)) }
            i = end
        }
        return reading
    }
}
