import AVFoundation
import XCTest
@testable import ChangaCore

let fs = 44100.0

func tone(_ hz: Double, seconds: Double, amp: Double = 0.5, harmonics: Int = 1) -> [Float] {
    (0..<Int(seconds * fs)).map { i in
        var v = 0.0
        for h in 1...harmonics { v += sin(2 * .pi * hz * Double(h) * Double(i) / fs) / Double(h) }
        return Float(amp * v)
    }
}

func midiHz(_ m: Double) -> Double { 440 * pow(2, (m - 69) / 12) }

func chords(_ list: [[Int]], seconds: Double = 1.5) -> AudioClip {
    var out: [Float] = []
    for chord in list {
        var mix = [Float](repeating: 0, count: Int(seconds * fs))
        for n in chord { let t = tone(midiHz(Double(n)), seconds: seconds, amp: 0.15, harmonics: 3); for i in 0..<mix.count { mix[i] += t[i] } }
        out += mix
    }
    return AudioClip(sampleRate: fs, channels: [out])
}

func clicks(bpm: Double, seconds: Double) -> AudioClip {
    var x = [Float](repeating: 0, count: Int(seconds * fs))
    let period = 60 / bpm
    var t = 0.0
    while t < seconds - 0.1 {
        let start = Int(t * fs)
        for i in 0..<2000 where start + i < x.count { x[start + i] += Float(0.8 * exp(-Double(i) / 300) * sin(2 * .pi * 180 * Double(i) / fs)) }
        t += period
    }
    return AudioClip(sampleRate: fs, channels: [x])
}

final class LoudnessTests: XCTestCase {
    func testStereoSineAtMinus23ReadsMinus23LUFS() {
        // The EBU's own check: a 1 kHz sine at -23 dBFS in both channels must read -23.0 LUFS.
        let ch = tone(1000, seconds: 20, amp: pow(10, -23.0 / 20))
        let r = Loudness.measure(AudioClip(sampleRate: 48000, channels: [ch, ch]))
        XCTAssertEqual(r.integratedLUFS, -23.0, accuracy: 0.15)
        XCTAssertEqual(r.peakDBFS, -23.0, accuracy: 0.1)
        XCTAssertEqual(r.crestDB, 3.0, accuracy: 0.1) // a sine's peak is 3 dB over its average
    }

    func testHalvingTheLevelDropsSixLU() {
        let loud = Loudness.measure(AudioClip(sampleRate: fs, channels: [tone(440, seconds: 6, amp: 0.5)]))
        let soft = Loudness.measure(AudioClip(sampleRate: fs, channels: [tone(440, seconds: 6, amp: 0.25)]))
        XCTAssertEqual(loud.integratedLUFS - soft.integratedLUFS, 6.02, accuracy: 0.05)
    }

    func testSilenceHasNoLoudness() {
        let r = Loudness.measure(AudioClip(sampleRate: fs, channels: [[Float](repeating: 0, count: Int(fs * 3))]))
        XCTAssertFalse(r.integratedLUFS.isFinite)
    }
}

final class ListeningTests: XCTestCase {
    func testFindsCMajor() {
        let key = KeyFinder.find(chords([[48, 60, 64, 67], [53, 60, 65, 69], [55, 59, 62, 67], [48, 60, 64, 67]]))
        XCTAssertEqual(key, MusicalKey(tonic: 0, minor: false))
    }

    func testFindsAMinor() {
        let key = KeyFinder.find(chords([[45, 57, 60, 64], [50, 57, 62, 65], [52, 59, 64, 67], [45, 57, 60, 64]]))
        XCTAssertEqual(key, MusicalKey(tonic: 9, minor: true))
    }

    func testFindsFSharpMinor() {
        let key = KeyFinder.find(chords([[42, 54, 57, 61], [47, 54, 59, 62], [49, 56, 61, 64], [42, 54, 57, 61]]))
        XCTAssertEqual(key, MusicalKey(tonic: 6, minor: true))
    }

    func testALoudSubBassDoesNotChangeTheKey() {
        // A minor chords with a loud 55 Hz bass note under them, as an 808 would sit.
        var clip = chords([[45, 57, 60, 64], [50, 57, 62, 65], [52, 59, 64, 67], [45, 57, 60, 64]])
        let sub = tone(55, seconds: clip.duration, amp: 0.7)
        clip = AudioClip(sampleRate: fs, channels: [zip(clip.mono, sub).map { $0 + $1 }])
        XCTAssertEqual(KeyFinder.find(clip), MusicalKey(tonic: 9, minor: true))
    }

    func testTempoOfClickTracks() {
        for bpm in [81.0, 96, 128, 140] {
            let found = TempoFinder.find(clicks(bpm: bpm, seconds: 20))
            XCTAssertNotNil(found)
            XCTAssertEqual(found ?? 0, bpm, accuracy: 1.5, "click track at \(bpm) BPM")
        }
    }

    func testNoTempoInASteadyTone() {
        XCTAssertNil(TempoFinder.find(AudioClip(sampleRate: fs, channels: [[Float](repeating: 0, count: Int(fs * 5))])))
    }

    func testToneBalancePutsABassToneInTheBassBand() {
        let t = Tone.balance(AudioClip(sampleRate: fs, channels: [tone(100, seconds: 3)]))
        XCTAssertEqual(t.bands.firstIndex(of: t.bands.max()!), 1)
        XCTAssertEqual(t.centroid, 100, accuracy: 15)
    }

    /// A sung line in C major: C4, E4, a G4 that is 45 cents sharp, A4, and an F#4 that is not in the key.
    func testFindsTheNotesThatAreOffKey() {
        var line: [Float] = []
        let gap = [Float](repeating: 0, count: Int(0.15 * fs))
        for m in [60.0, 64.0, 67.45, 69.0, 66.0] { line += tone(midiHz(m), seconds: 0.6, amp: 0.3, harmonics: 5) + gap }
        let notes = PitchTracker.notes(AudioClip(sampleRate: fs, channels: [line]))
        XCTAssertEqual(notes.count, 5)
        for (note, expected) in zip(notes, [60.0, 64.0, 67.45, 69.0, 66.0]) { XCTAssertEqual(note.pitch, expected, accuracy: 0.05) }
        XCTAssertEqual(notes[2].start, 1.5, accuracy: 0.06)

        let off = PitchTracker.offKey(notes, key: MusicalKey(tonic: 0, minor: false))
        XCTAssertEqual(off.count, 2)
        XCTAssertEqual(off[0].target, 67)
        XCTAssertEqual(off[0].cents, 45, accuracy: 5)
        XCTAssertEqual(off[1].note.nearestName, "F#4")
        XCTAssertTrue([65, 67].contains(off[1].target))
        XCTAssertEqual(abs(off[1].cents), 100, accuracy: 5)
    }

    func testReadsAFileFromDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("changa-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = tone(440, seconds: 2)
        let format = AVAudioFormat(standardFormatWithSampleRate: fs, channels: 1)!
        try autoreleasepool { // the file is finished and closed when the writer goes away
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            try file.write(from: buffer)
        }
        let clip = try AudioLoader.load(url)
        XCTAssertEqual(clip.duration, 2, accuracy: 0.01)
        XCTAssertEqual(Loudness.measure(clip).peakDBFS, -6.02, accuracy: 0.1)
        XCTAssertThrowsError(try AudioLoader.load(URL(fileURLWithPath: "/nonexistent/song.wav")))
    }
}

final class PlanTests: XCTestCase {
    func reading(_ name: String, lufs: Double, crest: Double = 12) -> TrackReading {
        TrackReading(name: name, role: Role.guess(name), loudness: LoudnessReport(integratedLUFS: lufs, peakDBFS: lufs + crest, crestDB: crest, shortTermRangeLU: 4),
                     bands: [-30, -8, -6, -4, -9, -20], centroid: 1800, duration: 60)
    }

    func testGuessesRolesFromNames() {
        XCTAssertEqual(Role.guess("Lead Vocal"), .leadVocal)
        XCTAssertEqual(Role.guess("Adlibs L"), .backingVocal)
        XCTAssertEqual(Role.guess("808"), .bass)
        XCTAssertEqual(Role.guess("TWIN beat 2track"), .beat)
        XCTAssertEqual(Role.guess("Kick"), .kick)
        XCTAssertEqual(Role.guess("Audio 7"), .other)
    }

    func testFadersBringTracksToTheirStartingLevels() {
        let song = SongReading(key: MusicalKey(tonic: 0, minor: true), tempo: 81, mood: "", moodWhy: "",
                               tracks: [reading("Lead Vocal", lufs: -24), reading("Beat", lufs: -14), reading("Adlibs", lufs: -80)],
                               mix: nil, references: [], offKey: [:])
        let plan = Planner.plan(song)
        XCTAssertEqual(plan.faders[0], FaderMove(track: "Lead Vocal", dB: 4.0, why: plan.faders[0].why)) // -24 up to -20
        XCTAssertEqual(plan.faders[1].dB, -8.0)  // -14 down to -22, two under the vocal
        XCTAssertEqual(plan.faders[2].dB, 6.0)   // never asks for more than the fader has
        XCTAssertTrue(Planner.describe(song, plan).contains("Lead Vocal: fader to +4.0 dB"))
    }

    func testMasterAdviceComparesWithTheUsersReferences() {
        var song = SongReading(key: nil, tempo: nil, mood: "", moodWhy: "", tracks: [], mix: reading("My mix", lufs: -16),
                               references: [reading("Ref A", lufs: -9), reading("Ref B", lufs: -11)], offKey: [:])
        XCTAssertTrue(Planner.plan(song).master[0].contains("Raise by 6.0 dB"))
        song.references = []
        XCTAssertTrue(Planner.plan(song).master[0].contains("-14 LUFS"))
    }

    func testListsOffKeyNotesInPlainWords() {
        let off = OffKeyNote(note: SungNote(start: 62.5, duration: 0.4, pitch: 67.45), target: 67, cents: 45)
        let song = SongReading(key: MusicalKey(tonic: 0, minor: false), tempo: 90, mood: "", moodWhy: "", tracks: [], mix: nil, references: [], offKey: ["Lead Vocal": [off]])
        XCTAssertEqual(Planner.plan(song).vocalFixes, ["Lead Vocal at 1:02.5: sung G4 is 45.0 cents sharp of G4; move it to G4."])
    }
}

@MainActor
final class DeskTests: XCTestCase {
    func testFaderCurve() {
        XCTAssertEqual(MCU.dB(forValue: MCU.value(forDB: 0)), 0, accuracy: 0.01)
        XCTAssertEqual(MCU.value(forDB: 6), MCU.faderMax, accuracy: 40) // the top of the fader is +6 dB
        XCTAssertEqual(MCU.value(forDB: -200), 0)
        for d in [-40.0, -12.5, -6.2, 0, 3.3] { XCTAssertEqual(MCU.dB(forValue: MCU.value(forDB: d)), d, accuracy: 0.02) }
    }

    func testReadsWhatAMixerSends() {
        let bytes = MCU.lcd(offset: 7, text: "Kick   ") + [0xE2, 0x10, 0x40] + [0x90, 0x11, 0x7F] + MCU.deviceQuery
        XCTAssertEqual(MCUParser.parse(bytes), [.lcd(offset: 7, text: "Kick   "), .fader(strip: 2, value: 0x2010), .led(note: 0x11, on: true), .deviceQuery])
    }

    func testAnswersWhenTheMixerAsksWhoIsThere() {
        final class Recorder: MIDILink { var sent: [[UInt8]] = []; func send(_ b: [UInt8]) { sent.append(b) } }
        let surface = Surface(), recorder = Recorder()
        surface.link = recorder
        XCTAssertFalse(surface.connected)
        surface.receive(MCU.deviceQuery)
        XCTAssertTrue(surface.connected)
        XCTAssertEqual(recorder.sent.first.map { Array($0[0..<6]) }, MCU.header + [0x01])
    }

    func testNameMatching() {
        XCTAssertTrue(Surface.matches(shown: "Lead Vo", wanted: "Lead Vocal"))
        XCTAssertTrue(Surface.matches(shown: "LdVocal", wanted: "Lead Vocal"))
        XCTAssertTrue(Surface.matches(shown: "808", wanted: "808"))
        XCTAssertFalse(Surface.matches(shown: "Kick", wanted: "Snare"))
        XCTAssertFalse(Surface.matches(shown: "", wanted: "Kick"))
        // Found in a real session: "VOCALS" was taken for "Vocal Polish", whose strip reads "VocPol".
        XCTAssertTrue(Surface.matches(shown: "VocPol", wanted: "Vocal Polish"))
        XCTAssertFalse(Surface.matches(shown: "VOCALS", wanted: "Vocal Polish"))
        XCTAssertTrue(Surface.matches(shown: "VOCALS", wanted: "Vocals"))
        XCTAssertEqual(Surface.rank(shown: "Kick", wanted: "Kick"), 0)
        XCTAssertFalse(Surface.matches(shown: "Lead Vo", wanted: "Lead Guitar Solo".replacingOccurrences(of: "Lead ", with: "Rhythm ")))
    }

    func desk(_ names: [String]) -> (Surface, PracticeMixer) {
        let surface = Surface(), mixer = PracticeMixer(names: names)
        surface.settle = 0
        surface.link = mixer
        mixer.surface = surface
        mixer.connect()
        return (surface, mixer)
    }

    func testMovesFadersAcrossPagesAndPutsThemBack() async {
        let names = (1...19).map { "Audio \($0)" } + ["Lead Vocal", "Kick", "808"]
        let (surface, mixer) = desk(names)
        XCTAssertEqual(surface.page.first, "Audio 1")
        await surface.run([FaderMove(track: "Lead Vocal", dB: -6.2, why: ""), FaderMove(track: "Audio 3", dB: 2.0, why: ""),
                           FaderMove(track: "Tambourine", dB: -3, why: ""), FaderMove(track: "808", dB: -11.5, why: "")])
        XCTAssertEqual(mixer.level(of: "Lead Vocal")!, -6.2, accuracy: 0.02)
        XCTAssertEqual(mixer.level(of: "Audio 3")!, 2.0, accuracy: 0.02)
        XCTAssertEqual(mixer.level(of: "808")!, -11.5, accuracy: 0.02)
        XCTAssertEqual(mixer.level(of: "Kick")!, 0, accuracy: 0.02) // untouched
        XCTAssertTrue(surface.log.contains("Lead Vocal (shown as \"Lead Vo\"): fader to -6.2 dB."))
        XCTAssertTrue(surface.log.contains("Could not find a track named \"Tambourine\" in the mixer; skipped."))
        XCTAssertEqual(surface.log.last, "Finished: 3 of 4 fader moves made.")

        await surface.restore()
        for n in ["Lead Vocal", "Audio 3", "808"] { XCTAssertEqual(mixer.level(of: n)!, 0, accuracy: 0.02) }
        XCTAssertEqual(surface.log.last, "Put back 3 faders.")
    }

    func testStopHaltsBeforeTheNextMove() async {
        let (surface, mixer) = desk(["Lead Vocal", "Kick"])
        surface.onChange = { [weak surface] in if surface?.log.contains(where: { $0.hasPrefix("Lead Vocal") }) == true { surface?.stopRequested = true } }
        await surface.run([FaderMove(track: "Lead Vocal", dB: -3, why: ""), FaderMove(track: "Kick", dB: -9, why: "")])
        XCTAssertEqual(mixer.level(of: "Kick")!, 0, accuracy: 0.02)
        XCTAssertEqual(surface.log.last, "Stopped by you after 1 move.")
    }

    // MARK: Project-driven additions

    func testMeterAndKnobMessagesAreRead() {
        XCTAssertEqual(MCUParser.parse([0xD0, 0x2A]), [.meter(strip: 2, level: 10)])
        XCTAssertEqual(MCUParser.parse([0xB0, 0x33, 0x06]), [.ring(strip: 3, position: 6)])
        XCTAssertEqual(MCU.knob(strip: 1, clicks: 5), [0xB0, 0x11, 0x05])
        XCTAssertEqual(MCU.knob(strip: 1, clicks: -5), [0xB0, 0x11, 0x45])
        XCTAssertEqual(MCU.meterDB.count, 13)
    }

    @MainActor
    func testWholeMixerIsReadAcrossPages() async {
        let names = (1...11).map { "Track \($0)" }
        let mixer = PracticeMixer(names: names)
        let surface = Surface(); surface.settle = 0
        mixer.surface = surface; surface.link = mixer; mixer.connect()
        let all = await surface.readAll()
        XCTAssertEqual(all.count, 11)
        XCTAssertEqual(all.first?.shown, "Track 1")
        XCTAssertEqual(all.last?.shown, "Track 1") // "Track 11" cut to seven characters, as a desk shows it
    }

    @MainActor
    func testMetersAreReadWithTheMasterDownAndPutBack() async {
        let mixer = PracticeMixer(names: ["Bass", "Keys"])
        mixer.levels = ["Bass": 9, "Keys": 5]
        let surface = Surface(); surface.settle = 0
        mixer.surface = surface; surface.link = mixer; mixer.connect()
        mixer.send(MCU.fader(strip: 8, value: MCU.value(forDB: 0)))
        let peaks = await surface.sampleMeters(seconds: 0, silent: true)
        XCTAssertEqual(peaks["Bass"], -6)
        XCTAssertEqual(peaks["Keys"], -20)
        XCTAssertEqual(mixer.master, MCU.value(forDB: 0)) // back where it was
        XCTAssertFalse(mixer.playing)
    }

    @MainActor
    func testMuteIsSetOnlyWhenNeeded() async {
        let mixer = PracticeMixer(names: ["Kick", "Snare"])
        let surface = Surface(); surface.settle = 0
        mixer.surface = surface; surface.link = mixer; mixer.connect()
        await surface.setMute(track: "Snare", on: true)
        XCTAssertTrue(mixer.tracks[1].mute)
        await surface.setMute(track: "Snare", on: true)
        XCTAssertTrue(mixer.tracks[1].mute)
        await surface.setMute(track: "Snare", on: false)
        XCTAssertFalse(mixer.tracks[1].mute)
    }

    func testDemoMaterialIsWhatItSays() throws {
        let parts = DemoMaterial.audio()
        XCTAssertEqual(parts.map { $0.name }, ["Lead Vocal", "Adlibs", "Perc Loop"])
        let seconds = Double(parts[0].samples.count) / DemoMaterial.sampleRate
        XCTAssertEqual(seconds, Double(DemoMaterial.bars) * 4 * 60 / DemoMaterial.bpm, accuracy: 0.01)
        let wav = DemoMaterial.wav(parts[0].samples)
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(wav.count, 44 + parts[0].samples.count * 2)
        // The vocal is in A minor, and its three flat notes are found.
        let clip = AudioClip(sampleRate: DemoMaterial.sampleRate, channels: [parts[0].samples])
        let key = try XCTUnwrap(KeyFinder.find(clip))
        XCTAssertEqual(key.description, "A minor")
        let off = PitchTracker.offKey(PitchTracker.notes(clip), key: key)
        XCTAssertEqual(off.count, DemoMaterial.flatNotes.count)
    }

    func testMIDIFileIsReadForKeyTempoAndParts() throws {
        let reading = try XCTUnwrap(MIDIReading.read(DemoMaterial.midiFile()))
        XCTAssertEqual(try XCTUnwrap(reading.tempo), 90, accuracy: 0.01)
        XCTAssertEqual(reading.parts.map { $0.name }, ["Drums", "Bass", "Keys", "Lead Synth"])
        XCTAssertTrue(reading.parts[0].drums)
        XCTAssertEqual(reading.key?.description, "A minor")
        XCTAssertNil(MIDIReading.read(Data([1, 2, 3])))
    }
}
