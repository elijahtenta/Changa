import ChangaCore
import CoreMIDI
import Foundation

/// Changa's MIDI plugs. Logic Pro sees them as a device called "Changa" and talks to it as it
/// would to a mixing desk. They exist only while Changa is switched on.
@MainActor
final class MIDIPort: MIDILink {
    private var client = MIDIClientRef()
    private var source = MIDIEndpointRef()
    private var destination = MIDIEndpointRef()
    private var pending: [UInt8] = []
    var onReceive: (([UInt8]) -> Void)?

    init?(name: String) {
        guard MIDIClientCreateWithBlock(name as CFString, &client, nil) == noErr,
              MIDISourceCreate(client, name as CFString, &source) == noErr else { return nil }
        let status = MIDIDestinationCreateWithBlock(client, name as CFString, &destination) { [weak self] list, _ in
            var bytes: [UInt8] = []
            let offset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!
            for packet in list.unsafeSequence() {
                let data = UnsafeRawPointer(packet).advanced(by: offset)
                bytes.append(contentsOf: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.length)))
            }
            DispatchQueue.main.async { self?.took(bytes) }
        }
        guard status == noErr else { return nil }
    }

    /// Long messages can arrive in pieces; pass on only whole ones.
    private func took(_ bytes: [UInt8]) {
        pending += bytes
        var whole = pending
        if let open = pending.lastIndex(of: 0xF0), !pending[open...].contains(0xF7) {
            whole = Array(pending[..<open])
            pending = Array(pending[open...])
        } else { pending = [] }
        if !whole.isEmpty { onReceive?(whole) }
    }

    func send(_ bytes: [UInt8]) {
        let capacity = 1024
        guard bytes.count < capacity - 64 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<MIDIPacketList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: MIDIPacketList.self, capacity: 1)
        let first = MIDIPacketListInit(list)
        _ = MIDIPacketListAdd(list, capacity, first, 0, bytes.count, bytes)
        MIDIReceived(source, list)
    }

    func close() {
        MIDIEndpointDispose(source)
        MIDIEndpointDispose(destination)
        MIDIClientDispose(client)
    }
}
