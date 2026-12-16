// Checks that the running Changa app really has a MIDI device on this Mac and passes messages
// both ways. Start the app with `-selfTest YES` first. Prints PASS or FAIL.
import CoreMIDI
import Foundation

func name(_ obj: MIDIObjectRef) -> String {
    var cf: Unmanaged<CFString>?
    MIDIObjectGetStringProperty(obj, kMIDIPropertyName, &cf)
    return (cf?.takeRetainedValue() as String?) ?? ""
}

let wanted = "Changa Self Test"
var client = MIDIClientRef(), outPort = MIDIPortRef(), inPort = MIDIPortRef()
MIDIClientCreateWithBlock("changa-check" as CFString, &client, nil)
var reply: [UInt8] = []
MIDIInputPortCreateWithBlock(client, "in" as CFString, &inPort) { list, _ in
    let offset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!
    for packet in list.unsafeSequence() {
        reply.append(contentsOf: UnsafeRawBufferPointer(start: UnsafeRawPointer(packet).advanced(by: offset), count: Int(packet.pointee.length)))
    }
}
MIDIOutputPortCreate(client, "out" as CFString, &outPort)
let source = (0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) }.first { name($0) == wanted }
let destination = (0..<MIDIGetNumberOfDestinations()).map { MIDIGetDestination($0) }.first { name($0) == wanted }
guard let source, let destination else { print("FAIL: no MIDI device named \(wanted) on this Mac"); exit(1) }
print("found MIDI input and output named \(wanted)")
MIDIPortConnectSource(inPort, source, nil)
let message: [UInt8] = [0xF0, 0x7D, 0x43, 0x48, 0xF7]
let raw = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 4)
let list = raw.bindMemory(to: MIDIPacketList.self, capacity: 1)
_ = MIDIPacketListAdd(list, 256, MIDIPacketListInit(list), 0, message.count, message)
MIDISend(outPort, destination, list)
let deadline = Date().addingTimeInterval(3)
while reply.isEmpty && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
print(reply == [0xF0, 0x7D, 0x4F, 0x4B, 0xF7] ? "PASS: the app received the test message and answered it" : "FAIL: no answer (got \(reply))")
exit(reply.isEmpty ? 1 : 0)
