import Foundation

/// Where Changa's MIDI goes: a real connection to Logic, or the practice mixer.
@MainActor
public protocol MIDILink: AnyObject {
    func send(_ bytes: [UInt8])
}

/// Changa as a control desk: it remembers what the mixer shows (track names, fader positions,
/// mute and solo lights) and moves things the way a hand on the desk would.
@MainActor
public final class Surface {
    public struct Strip {
        public var name = ""
        public var fader: Int?      // last position the mixer reported
        public var mute = false
        public var solo = false
        public var meter = 0        // highest meter step seen since the last reset, 0-12
        public var ring: Int?       // knob lights, 1-11; 6 is the middle
    }

    /// One track as the mixer reports it.
    public struct TrackState: Equatable {
        public let shown: String
        public let faderDB: Double?
        public let mute: Bool
        public let solo: Bool
    }

    public private(set) var masterFader: Int?
    /// The lower line of the desk's display: Logic writes the value being changed there.
    public var lowerLine: String { String(display[56..<112]) }

    public private(set) var strips = [Strip](repeating: Strip(), count: 8)
    public private(set) var connected = false       // the mixer has spoken to us
    public private(set) var log: [String] = []
    public var onChange: (() -> Void)?
    public weak var link: MIDILink?
    /// How long to wait for the mixer to react after a button press. Zero in tests.
    public var settle: UInt64 = 120_000_000
    public var stopRequested = false

    private var display = [Character](repeating: " ", count: 112)
    /// Fader positions before Changa first moved them, by track name, for "put everything back".
    public private(set) var originals: [String: Int] = [:]

    public init() {}

    func note(_ text: String) {
        log.append(text)
        onChange?()
    }

    /// Feed in whatever the mixer sent.
    public func receive(_ bytes: [UInt8]) {
        for event in MCUParser.parse(bytes) {
            switch event {
            case .deviceQuery:
                connected = true
                link?.send(MCU.hostConnectionQuery())
            case .connectionReply:
                connected = true
                link?.send(MCU.connectionConfirmation())
            case .versionRequest:
                link?.send(MCU.versionReply())
            case .lcd(let offset, let text):
                connected = true
                for (i, ch) in text.enumerated() where offset + i < display.count { display[offset + i] = ch }
                for s in 0..<8 { strips[s].name = String(display[(s * 7)..<(s * 7 + 7)]).trimmingCharacters(in: .whitespaces) }
            case .fader(let strip, let value):
                connected = true
                if strip < 8 { strips[strip].fader = value } else if strip == 8 { masterFader = value }
            case .led(let note, let on):
                connected = true
                if (MCU.mute..<MCU.mute + 8).contains(note) { strips[Int(note - MCU.mute)].mute = on }
                if (MCU.solo..<MCU.solo + 8).contains(note) { strips[Int(note - MCU.solo)].solo = on }
            case .meter(let strip, let level):
                connected = true
                if strip < 8 { strips[strip].meter = max(strips[strip].meter, level) }
            case .ring(let strip, let position):
                if strip < 8 { strips[strip].ring = position }
            case .other: break
            }
        }
        onChange?()
    }

    private func pause() async { if settle > 0 { try? await Task.sleep(nanoseconds: settle) } }

    private func press(_ note: UInt8) async {
        for message in MCU.press(note) { link?.send(message) }
        await pause()
    }

    /// The names on the eight strips in front of us.
    public var page: [String] { strips.map { $0.name } }

    /// Logic shortens track names to fit a seven-character display, so "Lead Vocal" may arrive
    /// as "Lead Vo" and "Vocal Polish" as "VocPol". How well a strip's name fits the wanted
    /// name: 0 the same, 1 the wanted name cut short, 2 a shortening that keeps the letters in
    /// order and the first letter of every word. Nil when it is not the same track: "VOCALS"
    /// is not "Vocal Polish", because nothing in it stands for "Polish".
    public static func rank(shown: String, wanted: String) -> Int? {
        let keep: (String) -> String = { $0.lowercased().filter { $0.isLetter || $0.isNumber } }
        let a = keep(shown), b = keep(wanted)
        guard !a.isEmpty, !b.isEmpty, a.first == b.first else { return nil }
        if a == b { return 0 }
        if b.hasPrefix(a) { return 1 }
        guard a.count >= 3 else { return nil }
        var rest = Substring(b)
        for ch in a {
            guard let i = rest.firstIndex(of: ch) else { return nil }
            rest = rest[rest.index(after: i)...]
        }
        // Every word of the wanted name must be represented by its first letter, in order.
        var left = Substring(a)
        for word in wanted.split(whereSeparator: { !($0.isLetter || $0.isNumber) }) {
            guard let initial = word.lowercased().first, let i = left.firstIndex(of: initial) else { return nil }
            left = left[left.index(after: i)...]
        }
        return 2
    }

    public static func matches(shown: String, wanted: String) -> Bool { rank(shown: shown, wanted: wanted) != nil }

    /// Bring a named track onto the desk by paging through the whole mixer, eight tracks at a
    /// time, and choosing the best fit. Returns the strip it sits on, or nil when no track
    /// fits or when two tracks fit equally well (a wrong fader is worse than no move).
    public func find(_ wanted: String) async -> Int? {
        // Go to the first page, then walk right until the page stops changing.
        for _ in 0..<32 {
            let before = page
            await press(MCU.bankLeft)
            if page == before { break }
        }
        var best: (rank: Int, bank: Int, strip: Int)?
        var tie = false
        var bank = 0
        for _ in 0..<32 {
            if stopRequested { return nil }
            for (s, name) in page.enumerated() {
                guard let r = Surface.rank(shown: name, wanted: wanted) else { continue }
                if best == nil || r < best!.rank { best = (r, bank, s); tie = false }
                else if r == best!.rank { tie = true }
            }
            let before = page
            await press(MCU.bankRight)
            if page == before { break }
            bank += 1
        }
        guard let found = best else { return nil }
        if tie {
            note("More than one track could be \"\(wanted)\"; left alone. Give the tracks different names.")
            return nil
        }
        for _ in 0..<32 {
            let before = page
            await press(MCU.bankLeft)
            if page == before { break }
        }
        for _ in 0..<found.bank { await press(MCU.bankRight) }
        guard Surface.rank(shown: page[found.strip], wanted: wanted) != nil else { return nil }
        return found.strip
    }

    /// Move one track's fader. Returns false when the track is not in the mixer.
    @discardableResult
    public func setFader(track: String, dB: Double) async -> Bool {
        guard let strip = await find(track) else {
            note("Could not find a track named \"\(track)\" in the mixer; skipped.")
            return false
        }
        let shown = strips[strip].name
        if originals[track] == nil, let was = strips[strip].fader { originals[track] = was }
        let value = MCU.value(forDB: dB)
        link?.send([0x90, MCU.faderTouch + UInt8(strip), 0x7F])
        link?.send(MCU.fader(strip: strip, value: value))
        link?.send([0x90, MCU.faderTouch + UInt8(strip), 0x00])
        await pause()
        note("\(track) (shown as \"\(shown)\"): fader to \(Planner.dBText(dB)).")
        return true
    }

    /// Carry out the fader moves of a plan, in order, until done or stopped.
    public func run(_ moves: [FaderMove]) async {
        stopRequested = false
        note("Started: \(moves.count) fader move\(moves.count == 1 ? "" : "s").")
        var done = 0
        for move in moves {
            if stopRequested { note("Stopped by you after \(done) move\(done == 1 ? "" : "s")."); return }
            if await setFader(track: move.track, dB: move.dB) { done += 1 }
        }
        note("Finished: \(done) of \(moves.count) fader moves made.")
    }

    /// Put every fader Changa moved back where the mixer said it was.
    public func restore() async {
        stopRequested = false
        var count = 0
        for (track, value) in originals.sorted(by: { $0.key < $1.key }) {
            guard let strip = await find(track) else { note("Could not find \"\(track)\" to put it back."); continue }
            link?.send([0x90, MCU.faderTouch + UInt8(strip), 0x7F])
            link?.send(MCU.fader(strip: strip, value: value))
            link?.send([0x90, MCU.faderTouch + UInt8(strip), 0x00])
            await pause()
            note("\(track): fader back to \(Planner.dBText(MCU.dB(forValue: value))).")
            count += 1
        }
        originals = [:]
        note(count == 0 ? "Nothing to put back." : "Put back \(count) fader\(count == 1 ? "" : "s").")
    }

    public func clearLog() { log = []; onChange?() }

    private func firstPage() async {
        for _ in 0..<32 {
            let before = page
            await press(MCU.bankLeft)
            if page == before { break }
        }
    }

    /// Every track in the mixer, in order, read by paging through it.
    public func readAll() async -> [TrackState] {
        await firstPage()
        var all: [TrackState] = []
        for _ in 0..<32 {
            if stopRequested { break }
            for s in strips where !s.name.isEmpty {
                all.append(TrackState(shown: s.name, faderDB: s.fader.map { MCU.dB(forValue: $0) }, mute: s.mute, solo: s.solo))
            }
            let before = page
            await press(MCU.bankRight)
            if page == before { break }
        }
        await firstPage()
        return all
    }

    /// Press a strip button (mute, solo or select) for a named track.
    @discardableResult
    public func pressButton(_ base: UInt8, track: String, word: String) async -> Bool {
        guard let strip = await find(track) else { note("Could not find \"\(track)\"; skipped."); return false }
        await press(base + UInt8(strip))
        note("\(track): \(word).")
        return true
    }

    public func setMute(track: String, on: Bool) async {
        guard let strip = await find(track) else { note("Could not find \"\(track)\"; skipped."); return }
        if strips[strip].mute != on { await press(MCU.mute + UInt8(strip)) }
        note("\(track): \(strips[strip].mute == on ? (on ? "muted" : "unmuted") : "mute button pressed, but the light did not change").")
    }

    /// Turn a track's pan knob by a number of clicks (positive is right) and report what Logic
    /// then shows. One click is one pan step in Logic.
    @discardableResult
    public func turnPan(track: String, clicks: Int) async -> String? {
        guard clicks != 0, let strip = await find(track) else { return nil }
        var left = abs(clicks)
        while left > 0 {
            let n = min(left, 15)
            link?.send(MCU.knob(strip: strip, clicks: clicks > 0 ? n : -n))
            left -= n
            await pause()
        }
        let cell = String(Array(lowerLine)[(strip * 7)..<(strip * 7 + 7)]).trimmingCharacters(in: .whitespaces)
        note("\(track): pan turned \(abs(clicks)) click\(abs(clicks) == 1 ? "" : "s") \(clicks > 0 ? "right" : "left")\(cell.isEmpty ? "" : "; Logic shows \(cell)").")
        return cell
    }

    /// Play the project for a few seconds and note how high each track's meter goes, by name.
    /// With `silent`, the master fader is pulled down first and put back after, so nothing is
    /// heard: the tracks' own meters still move. Returns rough dBFS peaks (see MCU.meterDB).
    public func sampleMeters(seconds: Double, silent: Bool) async -> [String: Double] {
        var peaks: [String: Double] = [:]
        let master = masterFader
        if silent { link?.send(MCU.fader(strip: 8, value: 0)); await pause() }
        await firstPage()
        for _ in 0..<32 {
            if stopRequested { break }
            for s in 0..<8 { strips[s].meter = 0 }
            await press(MCU.rewind)
            await press(MCU.play)
            if settle > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            await press(MCU.stop)
            for s in strips where !s.name.isEmpty { peaks[s.name] = MCU.meterDB[min(s.meter, 12)] }
            let before = page
            await press(MCU.bankRight)
            if page == before { break }
        }
        await firstPage()
        if silent, let master { link?.send(MCU.fader(strip: 8, value: master)); await pause() }
        return peaks
    }
}

/// A stand-in for Logic's mixer that speaks the same desk protocol. Used by the tests and by
/// the app's practice mode, so the moves can be watched without touching a real session.
@MainActor
public final class PracticeMixer: MIDILink {
    public struct Track {
        public var name: String
        public var fader: Int
        public var mute = false
    }

    public private(set) var tracks: [Track]
    public private(set) var bank = 0
    public private(set) var master = MCU.value(forDB: 0)
    public private(set) var playing = false
    /// Meter step each track shows while playing, by name (tests set this).
    public var levels: [String: Int] = [:]
    public weak var surface: Surface?

    public init(names: [String]) {
        tracks = names.map { Track(name: $0, fader: MCU.value(forDB: 0)) }
    }

    /// What Logic does when it starts talking to a desk: show the first eight tracks.
    public func connect() { refresh() }

    static func shorten(_ name: String) -> String { String(name.prefix(7)) }

    private func refresh() {
        var line = ""
        for s in 0..<8 {
            let i = bank + s
            line += PracticeMixer.shorten(i < tracks.count ? tracks[i].name : "").padding(toLength: 7, withPad: " ", startingAt: 0)
        }
        surface?.receive(MCU.lcd(offset: 0, text: line))
        for s in 0..<8 where bank + s < tracks.count {
            surface?.receive(MCU.fader(strip: s, value: tracks[bank + s].fader))
            surface?.receive([0x90, MCU.mute + UInt8(s), tracks[bank + s].mute ? 0x7F : 0x00])
        }
    }

    public func send(_ bytes: [UInt8]) {
        for event in MCUParser.parse(bytes) {
            switch event {
            case .fader(let strip, let value) where strip == 8:
                master = value
                surface?.receive(MCU.fader(strip: 8, value: value))
            case .fader(let strip, let value) where bank + strip < tracks.count:
                tracks[bank + strip].fader = value
                surface?.receive(MCU.fader(strip: strip, value: value)) // the mixer echoes the move
            case .led(let note, let on) where on:
                if note == MCU.play {
                    playing = true
                    for s in 0..<8 where bank + s < tracks.count {
                        surface?.receive([0xD0, UInt8(s << 4) | UInt8(levels[tracks[bank + s].name] ?? 0)])
                    }
                } else if note == MCU.stop { playing = false }
                else if note == MCU.bankRight, bank + 8 < tracks.count { bank += 8; refresh() }
                else if note == MCU.bankLeft, bank > 0 { bank -= 8; refresh() }
                else if (MCU.mute..<MCU.mute + 8).contains(note), bank + Int(note - MCU.mute) < tracks.count {
                    tracks[bank + Int(note - MCU.mute)].mute.toggle(); refresh()
                }
            default: break
            }
        }
    }

    public func level(of name: String) -> Double? {
        tracks.first { $0.name == name }.map { MCU.dB(forValue: $0.fader) }
    }
}
