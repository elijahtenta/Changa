import Foundation

// The Mackie Control protocol: the language hardware mixing desks use to drive Logic Pro.
// Changa presents itself to Logic as one of these desks (eight channel strips and a master).

public enum MCU {
    public static let header: [UInt8] = [0xF0, 0x00, 0x00, 0x66, 0x14]
    public static let faderMax = 16383

    // Buttons are MIDI notes. Strip buttons add the strip number 0-7.
    public static let solo: UInt8 = 0x08, mute: UInt8 = 0x10, select: UInt8 = 0x18
    public static let bankLeft: UInt8 = 0x2E, bankRight: UInt8 = 0x2F
    public static let faderTouch: UInt8 = 0x68
    public static let play: UInt8 = 0x5E, stop: UInt8 = 0x5D, rewind: UInt8 = 0x5B
    /// The knob above each strip (pan, in Logic's normal view). Turning it sends a controller
    /// with a number of clicks: 1-15 clockwise, 65-79 anticlockwise.
    public static func knob(strip: Int, clicks: Int) -> [UInt8] {
        let n = UInt8(min(abs(clicks), 15))
        return [0xB0, 0x10 + UInt8(strip & 0x07), clicks >= 0 ? n : 0x40 | n]
    }
    /// What a strip's level meter value means, in dBFS, as the desk's documentation gives it.
    /// Thirteen coarse steps, so this is a rough reading, not a measurement.
    public static let meterDB: [Double] = [-144, -60, -50, -40, -30, -20, -14, -10, -8, -6, -4, -2, 0]

    public static func press(_ note: UInt8) -> [[UInt8]] { [[0x90, note, 0x7F], [0x90, note, 0x00]] }

    /// A fader position, 0 to 16383. Strip 8 is the master fader.
    public static func fader(strip: Int, value: Int) -> [UInt8] {
        let v = min(max(value, 0), faderMax)
        return [0xE0 | UInt8(strip & 0x0F), UInt8(v & 0x7F), UInt8((v >> 7) & 0x7F)]
    }

    /// Text for the desk's two-line, 56-character-per-line display (what Logic sends to show track names).
    public static func lcd(offset: Int, text: String) -> [UInt8] {
        header + [0x12, UInt8(offset)] + text.unicodeScalars.map { UInt8($0.value < 128 ? $0.value : 0x3F) } + [0xF7]
    }

    public static let deviceQuery: [UInt8] = header + [0x00, 0xF7]
    static let serial: [UInt8] = Array("CHANGA1".utf8)

    /// What the desk answers when the computer asks who is there.
    public static func hostConnectionQuery() -> [UInt8] { header + [0x01] + serial + [0x01, 0x02, 0x03, 0x04, 0xF7] }
    public static func connectionConfirmation() -> [UInt8] { header + [0x03] + serial + [0xF7] }
    public static func versionReply() -> [UInt8] { header + [0x14] + Array("V1.00".utf8) + [0xF7] }

    /// Logic's fader travel: 0 dB at 90/127 of the way up and +6 dB at the top. This is the
    /// curve Logic documents for its volume faders; it has not been checked against Logic 13
    /// through a control surface, so Changa also reads back what Logic reports.
    public static func value(forDB dB: Double) -> Int {
        if dB <= -96 { return 0 }
        let position = 90.0 / 127.0 * pow(10, dB / 40)
        return Int((min(max(position, 0), 1) * Double(faderMax)).rounded())
    }

    public static func dB(forValue value: Int) -> Double {
        let position = Double(value) / Double(faderMax)
        return position <= 0 ? -144 : 40 * log10(position * 127 / 90)
    }
}

public enum MCUEvent: Equatable {
    case fader(strip: Int, value: Int)
    case led(note: UInt8, on: Bool)       // a button light, e.g. a mute or solo light
    case meter(strip: Int, level: Int)    // 0-12, see MCU.meterDB
    case ring(strip: Int, position: Int)  // the lights around a knob, 1-11; 6 is the middle
    case lcd(offset: Int, text: String)
    case deviceQuery
    case connectionReply
    case versionRequest
    case other
}

public enum MCUParser {
    /// Splits a run of MIDI bytes into the messages a desk cares about.
    public static func parse(_ bytes: [UInt8]) -> [MCUEvent] {
        var events: [MCUEvent] = []
        var i = 0
        while i < bytes.count {
            let status = bytes[i]
            if status == 0xF0 {
                guard let end = bytes[i...].firstIndex(of: 0xF7) else { break }
                let body = Array(bytes[i...end])
                if body.count >= 7, Array(body[0..<5]) == MCU.header {
                    switch body[5] {
                    case 0x00: events.append(.deviceQuery)
                    case 0x02: events.append(.connectionReply)
                    case 0x13: events.append(.versionRequest)
                    case 0x12 where body.count >= 8:
                        events.append(.lcd(offset: Int(body[6]), text: String(decoding: body[7..<(body.count - 1)], as: UTF8.self)))
                    default: events.append(.other)
                    }
                } else { events.append(.other) }
                i = end + 1
            } else if status & 0xF0 == 0xE0, i + 2 < bytes.count {
                events.append(.fader(strip: Int(status & 0x0F), value: Int(bytes[i + 1]) | (Int(bytes[i + 2]) << 7)))
                i += 3
            } else if status & 0xF0 == 0x90, i + 2 < bytes.count {
                events.append(.led(note: bytes[i + 1], on: bytes[i + 2] > 0))
                i += 3
            } else if status & 0xF0 == 0x80, i + 2 < bytes.count {
                events.append(.led(note: bytes[i + 1], on: false))
                i += 3
            } else if status & 0xF0 == 0xD0, i + 1 < bytes.count {
                let level = Int(bytes[i + 1] & 0x0F)
                events.append(level <= 12 ? .meter(strip: Int(bytes[i + 1] >> 4), level: level) : .other); i += 2
            } else if status & 0xF0 == 0xB0, i + 2 < bytes.count, (0x30...0x37).contains(bytes[i + 1]) {
                events.append(.ring(strip: Int(bytes[i + 1] - 0x30), position: Int(bytes[i + 2] & 0x0F))); i += 3
            } else if status & 0xF0 == 0xC0 {
                events.append(.other); i += 2
            } else if status & 0x80 != 0, status < 0xF0 {
                events.append(.other); i += 3
            } else { i += 1 }
        }
        return events
    }
}
