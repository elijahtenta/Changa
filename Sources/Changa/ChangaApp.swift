import ChangaCore
import SwiftUI

@main
enum Launcher {
    /// `Changa --plan <stems folder> [--mix file] [--ref file ...]` prints the plan and exits,
    /// without opening the menu-bar app. Everything else starts the app.
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if let r = args.firstIndex(of: "--render-panel"), r + 1 < args.count {
            MainActor.assumeIsolated { renderPanel(to: args[r + 1], planFrom: args.dropFirst(r + 2).first) }
            return
        }
        // `Changa --task demo|read|mix|melodyne` runs the same work as the panel's buttons, from
        // Terminal, printing each step. Run this way, macOS applies Terminal's permissions.
        if let r = args.firstIndex(of: "--task"), r + 1 < args.count {
            let task = args[r + 1]
            Task { @MainActor in
                _ = NSApplication.shared
                let model = AppModel()
                model.echo = { print($0); fflush(stdout) }
                model.dryRun = false
                do {
                    switch task {
                    case "demo": try await model.makeDemoNow(thenMix: true)
                    case "read": try await model.readOpenProject(); print(model.planText)
                    case "mix": try await model.readOpenProject(); try await model.mixOpenProject(); try await model.masterOpenProject()
                    case "melodyne": try await model.addMelodyneNow()
                    case "access": print("Accessibility for this run: \(LogicUI.trusted ? "granted" : "not granted") | screen locked: \(LogicUI.screenLocked)")
                    default: print("Tasks: demo, read, mix, melodyne, access")
                    }
                } catch { print("Stopped: \(error.localizedDescription)") }
                exit(0)
            }
            RunLoop.main.run()
            return
        }
        if let r = args.firstIndex(of: "--probe"), r + 1 < args.count {
            let track = args[r + 1]
            Task { @MainActor in await probe(track: track) }
            RunLoop.main.run()
            return
        }
        if let r = args.firstIndex(of: "--wiggle"), r + 1 < args.count {
            let track = args[r + 1]
            Task { @MainActor in await wiggle(track: track) }
            RunLoop.main.run()
            return
        }
        if let r = args.firstIndex(of: "--render-screens"), r + 2 < args.count {
            MainActor.assumeIsolated { renderScreens(to: args[r + 1], stemsFolder: args[r + 2]) }
            return
        }
        guard let i = args.firstIndex(of: "--plan"), i + 1 < args.count else { ChangaApp.main(); return }
        func after(_ flag: String) -> [URL] {
            args.indices.filter { args[$0] == flag && $0 + 1 < args.count }.map { URL(fileURLWithPath: args[$0 + 1]) }
        }
        let folder = URL(fileURLWithPath: args[i + 1])
        let stems = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { AudioLoader.extensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        do {
            let song = try Listener.study(stems: stems, mix: after("--mix").first, references: after("--ref"))
            print(Planner.describe(song, Planner.plan(song)))
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}

/// Draws the panel to a picture without showing a window, to check the layout.
@MainActor
func renderPanel(to path: String, planFrom: String?) {
    _ = NSApplication.shared
    let model = AppModel()
    if let planFrom, let text = try? String(contentsOfFile: planFrom, encoding: .utf8) {
        model.planText = text
        model.status = "Plan ready. Read it, then press Start."
        model.log = ["Dry run. Nothing was sent to Logic. Changa would make these moves:", "Lead Vocal: fader to +4.0 dB."]
    }
    let host = NSHostingView(rootView: Panel(model: model).background(Color(nsColor: .windowBackgroundColor)))
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    host.layoutSubtreeIfNeeded()
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
    host.cacheDisplay(in: host.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    print("panel \(Int(host.bounds.width)) x \(Int(host.bounds.height)) drawn to \(path)")
}

/// A live check of everything the desk route offers besides faders: reads the whole mixer,
/// then on one named track turns pan right and back, mutes and unmutes, and reads the meters
/// with the master fader down so nothing is heard. Everything is put back.
@MainActor
func probe(track: String) async {
    func nap(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    func out(_ text: String) { print(text); fflush(stdout) }
    let surface = Surface()
    guard let port = MIDIPort(name: "Changa") else { out("Could not create Changa's MIDI device."); exit(1) }
    port.onReceive = { bytes in surface.receive(bytes) }
    surface.link = port
    for _ in 0..<40 where !surface.connected { port.send(MCU.hostConnectionQuery()); await nap(0.25) }
    guard surface.connected else { out("Logic did not answer Changa."); exit(2) }
    await nap(1.0)
    let all = await surface.readAll()
    out("Mixer: " + all.map { "\($0.shown) \($0.faderDB.map { Planner.dBText($0) } ?? "?")\($0.mute ? " muted" : "")" }.joined(separator: ", "))
    out("Master fader: " + (surface.masterFader.map { Planner.dBText(MCU.dB(forValue: $0)) } ?? "not reported"))
    let right = await surface.turnPan(track: track, clicks: 20)
    let back = await surface.turnPan(track: track, clicks: -20)
    out("Pan: after 20 clicks right Logic shows \"\(right ?? "?")\"; after 20 back \"\(back ?? "?")\"")
    await surface.setMute(track: track, on: true)
    await surface.setMute(track: track, on: false)
    let peaks = await surface.sampleMeters(seconds: 3, silent: true)
    out("Meters (rough, master down while playing): " + peaks.sorted { $0.key < $1.key }.map { "\($0.key) \(Int($0.value)) dB" }.joined(separator: ", "))
    out("Master fader after: " + (surface.masterFader.map { Planner.dBText(MCU.dB(forValue: $0)) } ?? "not reported"))
    out(surface.log.joined(separator: "\n"))
    port.close()
    exit(0)
}

/// A live check that Changa can move a fader in Logic: connects as the "Changa" desk, finds the
/// named track, moves its fader clearly up and down three times, then puts it back exactly
/// where Logic said it was. Prints what Logic reported at each stage.
@MainActor
func wiggle(track: String) async {
    func nap(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    func out(_ text: String) { print(text); fflush(stdout) }
    let surface = Surface()
    guard let port = MIDIPort(name: "Changa") else { out("Could not create Changa's MIDI device."); exit(1) }
    port.onReceive = { bytes in surface.receive(bytes) }
    surface.link = port
    for _ in 0..<40 where !surface.connected {
        port.send(MCU.hostConnectionQuery())
        await nap(0.25)
    }
    guard surface.connected else { out("Logic did not answer Changa within 10 seconds. Nothing was moved."); exit(2) }
    await nap(1.0)
    out("Logic is talking to Changa. Tracks on the desk now: " + surface.page.filter { !$0.isEmpty }.joined(separator: ", "))
    guard let strip = await surface.find(track) else {
        out("No track matching \"\(track)\" was found in the mixer. Nothing was moved. Last page seen: " + surface.page.joined(separator: ", "))
        exit(3)
    }
    await nap(0.4)
    let shown = surface.strips[strip].name
    guard let start = surface.strips[strip].fader else {
        out("Found \"\(shown)\" on strip \(strip + 1), but Logic has not reported where its fader is, so it was left alone.")
        exit(4)
    }
    let startDB = MCU.dB(forValue: start)
    out("Found \"\(shown)\" on strip \(strip + 1). Logic reports its fader at \(Planner.dBText(startDB)).")
    let high = MCU.value(forDB: min(startDB + 4, 6)), low = MCU.value(forDB: startDB - 8)
    func glide(from a: Int, to b: Int) async {
        port.send([0x90, MCU.faderTouch + UInt8(strip), 0x7F])
        for step in 1...24 {
            port.send(MCU.fader(strip: strip, value: a + (b - a) * step / 24))
            await nap(0.03)
        }
        port.send([0x90, MCU.faderTouch + UInt8(strip), 0x00])
        await nap(0.35)
    }
    var seen: [String] = []
    var at = start
    for _ in 0..<3 {
        await glide(from: at, to: high); at = high
        seen.append(surface.strips[strip].fader.map { Planner.dBText(MCU.dB(forValue: $0)) } ?? "?")
        await glide(from: at, to: low); at = low
        seen.append(surface.strips[strip].fader.map { Planner.dBText(MCU.dB(forValue: $0)) } ?? "?")
    }
    await glide(from: at, to: start)
    await nap(0.5)
    let end = surface.strips[strip].fader
    out("Sent: up to \(Planner.dBText(MCU.dB(forValue: high))) and down to \(Planner.dBText(MCU.dB(forValue: low))), three times.")
    out("Logic reported after each move: " + seen.joined(separator: ", "))
    out("Put back. Logic now reports the fader at \(end.map { Planner.dBText(MCU.dB(forValue: $0)) } ?? "?") (it started at \(Planner.dBText(startDB))).")
    port.close()
    exit(0)
}

/// Draws the panel as it stands to a picture, at twice the size for a sharp image.
@MainActor
func draw(_ model: AppModel, to path: String) {
    let host = NSHostingView(rootView: Panel(model: model).background(Color(nsColor: .windowBackgroundColor)))
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    host.layoutSubtreeIfNeeded()
    let size = host.bounds.size
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    print("\(Int(size.width)) x \(Int(size.height)) drawn to \(path)")
}

/// Pictures of the panel at three real moments, without showing a window: as it opens, with the
/// plan for the given stems, and after a run on the practice mixer. Changa stays switched off
/// throughout, so no MIDI device is created and nothing can reach Logic.
@MainActor
func renderScreens(to folder: String, stemsFolder: String) {
    _ = NSApplication.shared
    let model = AppModel()
    func wait(_ what: String, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(120)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        if !done() { FileHandle.standardError.write(Data("timed out waiting for \(what)\n".utf8)); exit(1) }
    }
    draw(model, to: folder + "/1 Menu bar panel.png")

    model.stems = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: stemsFolder), includingPropertiesForKeys: nil)) ?? [])
        .filter { AudioLoader.extensions.contains($0.pathExtension.lowercased()) }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    model.listen()
    wait("the plan") { !model.busy }
    model.start() // dry run is on: this only lists the moves
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    draw(model, to: folder + "/2 Mix plan.png")

    model.dryRun = false
    model.practice = true
    model.start()
    wait("the practice mixer") { !model.working && model.log.contains { $0.hasPrefix("Practice mixer now reads") } }
    draw(model, to: folder + "/3 Practice mixer.png")
}

struct ChangaApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra("Changa", systemImage: model.isOn ? "slider.vertical.3" : "slider.horizontal.3") {
            Panel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct Panel: View {
    @ObservedObject var model: AppModel
    @State private var showSetup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Changa").font(.title2.bold())
                Spacer()
                Toggle(model.isOn ? "On" : "Off", isOn: $model.isOn).toggleStyle(.switch)
            }
            connection
            Divider()
            HStack {
                Button(model.busy ? "Reading…" : "Read the project") { model.readProject() }.disabled(model.busy || model.working)
                Button("Make a demo project") { model.makeDemo() }.disabled(model.busy || model.working)
                    .help("Changa creates a new Logic project with audio, MIDI and software instruments, then mixes and masters it.")
            }
            HStack {
                Button("Vocal: add Melodyne") { model.addMelodyne() }.disabled(model.busy || model.working)
                    .help("Puts Melodyne on the track you have selected in Logic and opens it.")
                Toggle("Narration", isOn: $model.narration).help("Says what Changa is doing, in your own Personal Voice only.")
            }
            Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            if !model.narrationNote.isEmpty {
                Text(model.narrationNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("Optional extras: stems, a bounce, reference tracks", isExpanded: $model.showExtras) {
                files
                Button(model.busy ? "Listening…" : "Listen to these files") { model.listen() }.disabled(model.busy || model.working)
            }.font(.callout)
            if !model.planText.isEmpty {
                ScrollView { Text(model.planText).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 190).padding(8).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Toggle("Dry run (show only)", isOn: $model.dryRun)
                Toggle("Practice mixer", isOn: $model.practice).help("Makes the moves on a stand-in mixer inside Changa, not in Logic.")
            }
            HStack {
                Button("Start") { model.start() }.keyboardShortcut(.defaultAction).disabled(model.busy || model.working)
                Button("Stop") { model.stop() }.disabled(!model.working)
                Button("Put everything back") { model.putBack() }.disabled(model.working)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            if !model.log.isEmpty {
                ScrollView { Text(model.log.joined(separator: "\n")).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 110).padding(8).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
            Text("Changa never saves, bounces or closes your project (it saves only demo projects it made itself). Nothing in your project moves until you press Start.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 460)
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(model.logicRunning ? "Logic Pro is open" + (model.project.isEmpty ? "" : ": " + model.project) : "Logic Pro is not open", systemImage: model.logicRunning ? "checkmark.circle.fill" : "circle")
            Label(model.access ? "Changa may press Logic's menus and buttons" : "Changa may not press Logic's menus yet", systemImage: model.access ? "checkmark.circle.fill" : "circle")
            if !model.access {
                Text(LogicUI.accessHelp).font(.caption).fixedSize(horizontal: false, vertical: true)
                Button("Open the Accessibility setting") { LogicUI.askForAccess() }.buttonStyle(.link)
            }
            Label(!model.isOn ? "Changa is off: Logic cannot see it" : model.logicAnswered ? "Logic Pro is talking to Changa" : "Waiting for Logic Pro to answer",
                  systemImage: model.logicAnswered ? "checkmark.circle.fill" : "circle")
            Button(showSetup ? "Hide setup" : "Setup (one time, in Logic)") { showSetup.toggle() }.buttonStyle(.link)
            if showSetup {
                Text("""
                1. Switch Changa on (top right).
                2. In Logic Pro: Logic Pro menu > Settings > Advanced, and turn on Enable Complete Features.
                3. Logic Pro menu > Control Surfaces > Setup…
                4. In the Setup window: New > Install…, pick Mackie Control (Mackie Designs), click Add.
                5. Click the new Mackie Control picture. On the left, set Output Port to Changa and Input Port to Changa.
                6. Close the window. The second line above turns to "Logic Pro is talking to Changa".
                These steps come from Logic's own documentation for control surfaces; they have not been checked in Logic 13 from inside Changa.
                """).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            Text("Changa moves faders, pan and mute through Logic's control surface, and presses menus and plug-in slots one second apart. Work inside Melodyne's own window is yours; Changa tells you what to set.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: 6) {
            row("Stems", detail: model.stems.isEmpty ? "none" : "\(model.stems.count) file\(model.stems.count == 1 ? "" : "s")") {
                model.choose("Choose the stems, or the folder they are in", many: true) { model.stems = $0 }
            }
            row("Full mix (bounce)", detail: model.mix?.lastPathComponent ?? "none") {
                model.choose("Choose a bounce of the whole mix", many: false) { model.mix = $0.first }
            }
            row("References you own", detail: model.references.isEmpty ? "none" : "\(model.references.count) file\(model.references.count == 1 ? "" : "s")") {
                model.choose("Choose reference tracks you own", many: true) { model.references = $0 }
            }
            Text("Not needed. Changa reads the open project. Add files here only if you want them measured as well: stems named like their tracks, a bounce for mastering targets, or a reference track you own to match. Audio stays on this Mac.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ title: String, detail: String, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title).frame(width: 130, alignment: .leading)
            Text(detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Choose…", action: action)
        }
        .font(.callout)
    }
}
