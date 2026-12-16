import AVFoundation

/// Says out loud what Changa is doing, in the user's own Personal Voice and no other. If this
/// Mac has no Personal Voice, or Changa is not allowed to use it, the narrator stays silent and
/// explains what to set up. It never falls back to a system voice.
@MainActor
final class Narrator {
    private let synth = AVSpeechSynthesizer()
    private var voice: AVSpeechSynthesisVoice?
    private(set) var ready = false

    static let setupSteps = """
    To narrate in your own voice, this Mac needs a Personal Voice made from your recordings:
    1. Open System Settings > Accessibility > Personal Voice.
    2. Choose Create a Personal Voice and read the phrases it shows, in a quiet room. The Mac then prepares the voice; this can take hours and it carries on while the Mac is charging and locked.
    3. On the same page, turn on "Allow apps to request to use".
    4. Come back here and turn Narration on. macOS asks whether Changa may use your voice: choose Allow.
    Until then Changa stays silent rather than speak in any other voice.
    """

    /// Asks macOS for the user's Personal Voice. Returns a line for the panel.
    func prepare() async -> String {
        guard #available(macOS 14.0, *) else { return "Narration needs macOS 14 or later." }
        let status = await withCheckedContinuation { (c: CheckedContinuation<AVSpeechSynthesizer.PersonalVoiceAuthorizationStatus, Never>) in
            AVSpeechSynthesizer.requestPersonalVoiceAuthorization { c.resume(returning: $0) }
        }
        switch status {
        case .authorized:
            voice = AVSpeechSynthesisVoice.speechVoices().first { $0.voiceTraits.contains(.isPersonalVoice) }
            ready = voice != nil
            return ready ? "Narration is on, in your Personal Voice (\(voice!.name))." : "Changa is allowed to use a Personal Voice, but this Mac has none yet.\n" + Narrator.setupSteps
        case .denied: return "macOS has Changa's use of your Personal Voice switched off. Turn it on in System Settings > Accessibility > Personal Voice.\n" + Narrator.setupSteps
        case .unsupported: return "Personal Voice is not available on this Mac.\n" + Narrator.setupSteps
        default: return "Changa has not been allowed to use your Personal Voice yet.\n" + Narrator.setupSteps
        }
    }

    func say(_ text: String) {
        guard ready, let voice else { return }
        let line = AVSpeechUtterance(string: text)
        line.voice = voice
        synth.speak(line)
    }

    func hush() { synth.stopSpeaking(at: .immediate); ready = false }
}
