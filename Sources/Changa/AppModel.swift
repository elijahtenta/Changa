import AppKit
import ChangaCore
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var isOn = false { didSet { isOn ? switchOn() : switchOff() } }
    @Published var logicRunning = false
    @Published var logicAnswered = false
    @Published var stems: [URL] = []
    @Published var mix: URL?
    @Published var references: [URL] = []
    @Published var status = "Open a project in Logic, then press Read the project."
    @Published var project = ""            // the project Changa is about to work on, by name
    @Published var access = LogicUI.trusted
    @Published var narration = false { didSet { narration ? startNarration() : narrator.hush() } }
    @Published var narrationNote = ""
    @Published var showExtras = false
    @Published var planText = ""
    @Published var log: [String] = []
    @Published var busy = false
    @Published var working = false
    @Published var dryRun = true
    @Published var practice = false

    var plan: MixPlan?
    var port: MIDIPort?
    var practiceMixer: PracticeMixer?
    let surface = Surface()
    let ui = LogicUI()
    let narrator = Narrator()
    var projectURL: URL?
    var projectTracks: [String] = []
    var unmeasured: [String] = []          // tracks with no audio file to measure: read from meters at Start
    /// Prints each log line as it happens (used when Changa is run from Terminal).
    var echo: ((String) -> Void)?
    private var timer: Timer?
    private var selfTestPort: MIDIPort?

    init() {
        // Started with --ask-access, Changa shows macOS's own requests straight away: the one
        // that leads to its Accessibility switch, and the one to control Logic Pro.
        if CommandLine.arguments.contains("--ask-access") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                LogicUI.askForAccess()
                DispatchQueue.global().async { NSLog("Changa automation: %@", LogicUI.askForAutomation()) }
            }
        }
        surface.onChange = { [weak self] in
            guard let self else { return }
            self.log = self.surface.log
            self.logicAnswered = self.surface.connected && self.practiceMixer == nil
        }
        ui.say = { [weak self] words in self?.tell(words) }
        if UserDefaults.standard.bool(forKey: "selfTest") {
            // A check that this Mac lets Changa create its MIDI device and pass messages both
            // ways. It uses its own device name and a private test message, and never answers
            // Logic, so a running session is not disturbed.
            selfTestPort = MIDIPort(name: "Changa Self Test")
            selfTestPort?.onReceive = { [weak self] bytes in
                if bytes == [0xF0, 0x7D, 0x43, 0x48, 0xF7] { self?.selfTestPort?.send([0xF0, 0x7D, 0x4F, 0x4B, 0xF7]) }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.logicRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.logic10").isEmpty
                self?.access = LogicUI.trusted
            }
        }
    }

    private func switchOn() {
        guard port == nil else { return }
        guard let p = MIDIPort(name: "Changa") else {
            status = "Could not create Changa's MIDI device on this Mac."
            isOn = false
            return
        }
        p.onReceive = { [weak self] bytes in self?.surface.receive(bytes) }
        port = p
        if !practice { surface.link = p }
        p.send(MCU.hostConnectionQuery()) // say hello, as a desk does when it is switched on
    }

    private func switchOff() {
        surface.stopRequested = true
        port?.close()
        port = nil
        logicAnswered = false
    }

    func choose(_ title: String, many: Bool, done: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.allowsMultipleSelection = many
        panel.canChooseDirectories = many
        panel.canChooseFiles = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        var files: [URL] = []
        for url in panel.urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let inside = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
                files += inside.filter { AudioLoader.extensions.contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            } else { files.append(url) }
        }
        done(files)
    }

    func listen() {
        guard !stems.isEmpty || mix != nil else { status = "Add stems or a bounce of the mix first."; return }
        busy = true
        planText = ""
        let (stems, mix, references) = (stems, mix, references)
        Task.detached(priority: .userInitiated) {
            do {
                let song = try Listener.study(stems: stems, mix: mix, references: references) { step in
                    Task { @MainActor in self.status = step + "…" }
                }
                let plan = Planner.plan(song)
                let text = Planner.describe(song, plan)
                await MainActor.run {
                    self.plan = plan
                    self.planText = text
                    self.status = "Plan ready. Read it, then press Start."
                    self.busy = false
                }
            } catch {
                await MainActor.run { self.status = error.localizedDescription; self.busy = false }
            }
        }
    }

    func start() {
        // A plan read from the open project is carried out in Logic itself.
        if !project.isEmpty, !practice { startOnProject(); return }
        guard let plan, !plan.faders.isEmpty else { status = "There are no fader moves yet. Add stems and press Listen."; return }
        surface.clearLog()
        if dryRun {
            log = ["Dry run. Nothing was sent to Logic. Changa would make these moves:"] + plan.faders.map { "\($0.track): fader to \(Planner.dBText($0.dB))." }
            status = "Dry run shown below. Turn off Dry run to make the moves."
            return
        }
        if practice {
            let mixer = PracticeMixer(names: plan.faders.map { $0.track })
            mixer.surface = surface
            surface.link = mixer
            practiceMixer = mixer
            mixer.connect()
        } else {
            practiceMixer = nil
            guard isOn, let port else { status = "Switch Changa on first."; return }
            surface.link = port
            guard surface.connected else {
                status = "Logic Pro has not answered Changa yet. Do the one-time setup in Logic (see Setup), then try again."
                return
            }
        }
        working = true
        status = practice ? "Practice mixer: making the moves…" : "Moving faders in Logic…"
        Task {
            await surface.run(plan.faders)
            if let mixer = practiceMixer {
                log.append("Practice mixer now reads: " + mixer.tracks.map { "\($0.name) \(Planner.dBText(MCU.dB(forValue: $0.fader)))" }.joined(separator: ", ") + ".")
            }
            working = false
            status = "Done. Put everything back undoes Changa's moves."
        }
    }

    func stop() {
        ui.stopRequested = true
        surface.stopRequested = true
        status = "Stopping after the current move."
    }

    func putBack() {
        working = true
        Task {
            await surface.restore()
            working = false
            status = "Faders are back where Changa found them."
        }
    }
}
