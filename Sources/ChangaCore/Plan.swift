import Foundation

// From what was heard to a plan of mixing moves the user can read before anything is touched.

public enum Role: String, CaseIterable {
    case leadVocal = "Lead vocal", backingVocal = "Backing vocal or ad-lib", kick = "Kick", snare = "Snare or clap"
    case hats = "Hats or cymbals", bass = "Bass or 808", drums = "Drums", beat = "Beat (full instrumental)"
    case keys = "Keys", guitar = "Guitar", synth = "Synth or pad", effects = "Effects", other = "Other"

    /// A guess from the file or track name.
    public static func guess(_ name: String) -> Role {
        let n = name.lowercased()
        func has(_ words: String...) -> Bool { words.contains { n.contains($0) } }
        if has("adlib", "ad-lib", "ad lib", "bgv", "backing", "double", "dub", "harm", "stack") { return .backingVocal }
        if has("vocal", "vox", "lead", "verse", "hook", "rap") { return .leadVocal }
        if has("kick") { return .kick }
        if has("snare", "clap", "rim") { return .snare }
        if has("hat", "cymbal", "ride", "perc", "shaker") { return .hats }
        if has("808", "bass", "sub") { return .bass }
        if has("drum") { return .drums }
        if has("beat", "instrumental", "inst", "2track", "2-track", "two track") { return .beat }
        if has("keys", "piano", "rhodes", "organ") { return .keys }
        if has("guitar", "gtr") { return .guitar }
        if has("synth", "pad", "pluck", "arp", "string") { return .synth }
        if has("fx", "riser", "sweep", "impact") { return .effects }
        return .other
    }

    var isVocal: Bool { self == .leadVocal || self == .backingVocal }

    /// Starting level against the lead vocal, in LU, and pan (-1 left to 1 right). These are
    /// common starting points for a vocal-led mix, not measurements of any record.
    public var startingPoint: (level: Double, pan: Double) {
        switch self {
        case .leadVocal: return (0, 0)
        case .backingVocal: return (-7, 0.25)
        case .kick: return (-2, 0)
        case .snare: return (-4, 0)
        case .hats: return (-11, 0.15)
        case .bass: return (-3, 0)
        case .drums: return (-3, 0)
        case .beat: return (-2, 0)
        case .keys: return (-9, -0.2)
        case .guitar: return (-9, 0.25)
        case .synth: return (-10, -0.25)
        case .effects: return (-13, 0)
        case .other: return (-9, 0)
        }
    }
}

public struct TrackReading {
    public let name: String
    public let role: Role
    public let loudness: LoudnessReport
    public let bands: [Double]
    public let centroid: Double
    public let duration: Double
}

public struct SongReading {
    public var key: MusicalKey?
    public var tempo: Double?
    public var mood: String
    public var moodWhy: String
    public var tracks: [TrackReading]
    public var mix: TrackReading?            // a full bounce, when one was given
    public var references: [TrackReading]
    public var offKey: [String: [OffKeyNote]] // by vocal track name
}

public enum Mood {
    /// A reading of the song's feel from tempo, major or minor, loudness and brightness.
    /// These are rules of thumb on measurable sound, not a trained emotion model.
    public static func read(tempo: Double?, key: MusicalKey?, crest: Double, centroid: Double) -> (String, String) {
        let fast = (tempo ?? 100) >= 118, slow = (tempo ?? 100) < 88
        let minor = key?.minor ?? false
        let dense = crest < 11, bright = centroid > 2600
        let label: String
        switch (minor, fast, slow) {
        case (true, true, _): label = dense ? "Aggressive, driving" : "Tense, energetic"
        case (true, _, true): label = bright ? "Moody, reflective" : "Dark, heavy"
        case (true, _, _): label = dense ? "Hard-hitting, dark" : "Moody"
        case (false, true, _): label = "Upbeat, bright"
        case (false, _, true): label = "Warm, romantic"
        default: label = "Easy, positive"
        }
        let why = [
            tempo.map { String(format: "%.0f BPM", $0) } ?? "no steady pulse found",
            key.map { "\($0)" } ?? "key unclear",
            String(format: "peaks %.0f dB over the average level", crest),
            String(format: "tonal centre near %.0f Hz", centroid),
        ].joined(separator: ", ")
        return (label, why)
    }
}

public enum Listener {
    public static func read(name: String, clip: AudioClip, role: Role? = nil) -> TrackReading {
        let tone = Tone.balance(clip)
        return TrackReading(name: name, role: role ?? Role.guess(name), loudness: Loudness.measure(clip),
                            bands: tone.bands, centroid: tone.centroid, duration: clip.duration)
    }

    /// Several stems played together, as one clip. Stems at another sample rate are left out.
    static func sum(_ clips: [AudioClip]) -> AudioClip? {
        guard let longest = clips.max(by: { $0.frameCount < $1.frameCount }) else { return nil }
        var total = [Float](repeating: 0, count: longest.frameCount)
        for clip in clips where clip.sampleRate == longest.sampleRate {
            let mono = clip.mono
            for i in 0..<mono.count { total[i] += mono[i] }
        }
        return AudioClip(sampleRate: longest.sampleRate, channels: [total])
    }

    /// Study the stems, an optional full bounce and optional reference tracks.
    public static func study(stems: [URL], mix: URL?, references: [URL], progress: (String) -> Void = { _ in }) throws -> SongReading {
        var tracks: [TrackReading] = [], offKey: [String: [OffKeyNote]] = [:]
        var vocals: [(String, AudioClip)] = []
        var musicClips: [AudioClip] = []
        for url in stems {
            let name = url.deletingPathExtension().lastPathComponent
            progress("Listening to \(name)")
            let clip = try AudioLoader.load(url)
            let reading = read(name: name, clip: clip)
            tracks.append(reading)
            if reading.role.isVocal { vocals.append((name, clip)) } else { musicClips.append(clip) }
        }
        var mixReading: TrackReading?, mixClip: AudioClip?
        if let mix = mix {
            progress("Listening to the full mix")
            let clip = try AudioLoader.load(mix)
            mixClip = clip
            mixReading = read(name: mix.deletingPathExtension().lastPathComponent, clip: clip, role: .other)
        }
        // The key and tempo come from the music, not the voice: the full mix when there is one,
        // otherwise every non-vocal stem added together.
        let musical = mixClip ?? Listener.sum(musicClips) ?? vocals.first?.1
        progress("Finding the key and tempo")
        let key = musical.flatMap { KeyFinder.find($0) }
        let tempo = musical.flatMap { TempoFinder.find($0) }
        if let key = key {
            for (name, clip) in vocals {
                progress("Checking \(name) against \(key)")
                offKey[name] = PitchTracker.offKey(PitchTracker.notes(clip), key: key)
            }
        }
        let feel = mixReading ?? tracks.max { $0.duration < $1.duration }
        let (mood, why) = feel == nil ? ("Could not tell", "no audio was given")
            : Mood.read(tempo: tempo, key: key, crest: feel?.loudness.crestDB ?? 14, centroid: feel?.centroid ?? 2000)
        var refs: [TrackReading] = []
        for url in references {
            progress("Listening to reference \(url.deletingPathExtension().lastPathComponent)")
            refs.append(read(name: url.deletingPathExtension().lastPathComponent, clip: try AudioLoader.load(url), role: .other))
        }
        return SongReading(key: key, tempo: tempo, mood: mood, moodWhy: why, tracks: tracks, mix: mixReading, references: refs, offKey: offKey)
    }
}

/// One move on a mixer channel.
public struct FaderMove: Equatable {
    public let track: String
    public let dB: Double
    public let why: String
    public init(track: String, dB: Double, why: String) { self.track = track; self.dB = dB; self.why = why }
}

public struct MixPlan {
    public var faders: [FaderMove] = []
    public var pans: [(track: String, pan: Double)] = []
    public var notes: [String] = []      // advice the app does not carry out itself
    public var vocalFixes: [String] = []
    public var master: [String] = []
}

public enum Planner {
    static let vocalAnchorLUFS = -20.0 // where the lead vocal sits before the master, leaving headroom
    public static let faderRange = -40.0...6.0

    public static func plan(_ song: SongReading) -> MixPlan {
        var plan = MixPlan()
        let hasLead = song.tracks.contains { $0.role == .leadVocal }
        for t in song.tracks {
            guard t.loudness.integratedLUFS.isFinite else {
                plan.notes.append("\(t.name) is silent; left alone.")
                continue
            }
            let start = t.role.startingPoint
            let target = vocalAnchorLUFS + start.level
            let gain = min(max(target - t.loudness.integratedLUFS, Planner.faderRange.lowerBound), Planner.faderRange.upperBound)
            let reason = t.role == .leadVocal ? "the lead vocal is the anchor at \(fmt(vocalAnchorLUFS)) LUFS"
                : "\(t.role.rawValue.lowercased()) sits \(fmt(-start.level)) LU under the lead vocal to start"
            plan.faders.append(FaderMove(track: t.name, dB: (gain * 10).rounded() / 10, why: "measured \(fmt(t.loudness.integratedLUFS)) LUFS; \(reason)"))
            if start.pan != 0 { plan.pans.append((t.name, start.pan)) }
            if t.role.isVocal {
                plan.notes.append("\(t.name): high-pass around 90 Hz to clear rumble under the voice.")
                if t.loudness.crestDB > 18 {
                    plan.notes.append("\(t.name): the level swings a lot (peaks \(fmt(t.loudness.crestDB)) dB over average). Compress about 4:1 for roughly \(fmt(min(8, t.loudness.crestDB - 14))) dB of reduction on the loud words.")
                }
                if t.bands.count > 4, t.bands[2] - t.bands[4] > 9 {
                    plan.notes.append("\(t.name): heavy in the low mids against its presence. Try a 2-3 dB dip near 300 Hz and a gentle lift near 4 kHz.")
                }
            }
        }
        if !hasLead && !song.tracks.isEmpty {
            plan.notes.append("No track name looked like a lead vocal, so levels were set from each track's own starting point. Name the vocal track \"Lead Vocal\" for a better balance.")
        }
        for (name, list) in song.offKey.sorted(by: { $0.key < $1.key }) {
            if list.isEmpty {
                plan.vocalFixes.append("\(name): every held note is within 30 cents of \(song.key.map { "\($0)" } ?? "the key").")
            }
            for o in list.prefix(40) {
                plan.vocalFixes.append("\(name) at \(clock(o.note.start)): sung \(o.note.nearestName) is \(fmt(abs(o.cents))) cents \(o.cents > 0 ? "sharp" : "flat") of \(o.targetName); move it to \(o.targetName).")
            }
            if list.count > 40 { plan.vocalFixes.append("\(name): \(list.count - 40) more notes not listed.") }
        }
        if let mix = song.mix {
            if let ref = average(song.references) {
                plan.master.append("Loudness: your mix is \(fmt(mix.loudness.integratedLUFS)) LUFS, your references average \(fmt(ref.lufs)) LUFS. \(change(ref.lufs - mix.loudness.integratedLUFS, unit: "dB")) at the master, with a limiter ceiling of -1 dB.")
                for (i, band) in Tone.bands.enumerated() where abs(ref.bands[i] - mix.bands[i]) >= 2 {
                    let diff = ref.bands[i] - mix.bands[i]
                    plan.master.append("\(band.name): your mix has \(fmt(abs(diff))) dB \(diff > 0 ? "less" : "more") here than your references.")
                }
                plan.master.append("Punch: your peaks stand \(fmt(mix.loudness.crestDB)) dB over the average, your references \(fmt(ref.crest)) dB.")
            } else {
                plan.master.append("Loudness: your mix is \(fmt(mix.loudness.integratedLUFS)) LUFS with peaks at \(fmt(mix.loudness.peakDBFS)) dBFS. Streaming services play music back at about -14 LUFS; add a reference track you own to match a specific record instead.")
            }
        } else {
            plan.master.append("Give the app a bounce of the full mix to get mastering targets.")
        }
        return plan
    }

    static func average(_ refs: [TrackReading]) -> (lufs: Double, bands: [Double], crest: Double)? {
        let ok = refs.filter { $0.loudness.integratedLUFS.isFinite }
        guard !ok.isEmpty else { return nil }
        let n = Double(ok.count)
        return (ok.map { $0.loudness.integratedLUFS }.reduce(0, +) / n,
                (0..<Tone.bands.count).map { i in ok.map { $0.bands[i] }.reduce(0, +) / n },
                ok.map { $0.loudness.crestDB }.reduce(0, +) / n)
    }

    static func fmt(_ v: Double) -> String { String(format: "%.1f", v) }
    static func clock(_ s: Double) -> String { String(format: "%d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60)) }
    static func change(_ d: Double, unit: String) -> String {
        abs(d) < 0.5 ? "No change needed" : "\(d > 0 ? "Raise" : "Lower") by \(fmt(abs(d))) \(unit)"
    }

    /// The whole plan in plain words.
    public static func describe(_ song: SongReading, _ plan: MixPlan) -> String {
        var out: [String] = []
        out.append("THE SONG")
        out.append("Key: \(song.key.map { "\($0)" } ?? "could not tell")   Tempo: \(song.tempo.map { String(format: "%.0f BPM", $0) } ?? "no steady pulse found")")
        out.append("Feel (an estimate from the sound, not a trained emotion model): \(song.mood). Based on \(song.moodWhy).")
        out.append("")
        out.append("FADERS (carried out in Logic when you press Start)")
        if plan.faders.isEmpty { out.append("No stems were given, so there are no fader moves.") }
        for f in plan.faders { out.append("\(f.track): fader to \(dBText(f.dB)). Why: \(f.why).") }
        if !plan.pans.isEmpty {
            out.append("")
            out.append("PAN (suggested; set these by hand in this version)")
            for p in plan.pans { out.append("\(p.track): \(Int(abs(p.pan) * 64)) \(p.pan < 0 ? "left" : "right")") }
        }
        out.append("")
        out.append("VOCAL TUNING (found by the app; the moves in Flex Pitch are yours to make in this version)")
        out.append(contentsOf: plan.vocalFixes.isEmpty ? ["No vocal stem was given."] : plan.vocalFixes)
        if !plan.notes.isEmpty {
            out.append("")
            out.append("EQ AND COMPRESSION (suggested; not applied by the app in this version)")
            out.append(contentsOf: plan.notes)
        }
        out.append("")
        out.append("MASTER (suggested)")
        out.append(contentsOf: plan.master)
        out.append("")
        out.append("Starting levels and pans are common starting points for a vocal-led mix, not measurements of any record.")
        return out.joined(separator: "\n")
    }

    public static func dBText(_ v: Double) -> String { String(format: "%+.1f dB", v) }
}
