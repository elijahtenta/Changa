import AppKit
import ChangaCore

/// What Changa does in Logic: reading the open project, mixing and mastering it, adding
/// Melodyne, and making a demo project of its own. Each step is logged in plain words.
extension AppModel {
    static var demoFolder: URL {
        if let set = UserDefaults.standard.string(forKey: "demoFolder") { return URL(fileURLWithPath: (set as NSString).expandingTildeInPath) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/Changa")
    }

    func tell(_ words: String) {
        log.append(words)
        status = words
        echo?(words)
        if narration { narrator.say(words) }
    }

    func startNarration() {
        Task {
            narrationNote = await narrator.prepare()
            if !narrator.ready { narration = false }
        }
    }

    /// Switch on if needed and wait for Logic to answer over the control surface.
    func desk() async throws {
        if port == nil { isOn = true }
        for _ in 0..<40 where !surface.connected { try? await Task.sleep(nanoseconds: 250_000_000) }
        guard surface.connected else {
            throw UIStop("Logic Pro has not answered Changa. Do the one-time setup in Logic (Setup, above), then try again.")
        }
        surface.link = port
        practiceMixer = nil
    }

    private func run(_ name: String, _ work: @escaping () async throws -> Void) {
        guard !busy, !working else { return }
        working = true
        ui.stopRequested = false
        surface.stopRequested = false
        ui.pace = max(1.0, UserDefaults.standard.double(forKey: "pace"))
        Task {
            do { try await work() } catch { tell("\(name) stopped: \(error.localizedDescription)") }
            working = false
        }
    }

    // MARK: Reading the open project

    /// Audio files that belong to a saved project, by lowercase name without its extension.
    static func audioFiles(of project: URL) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        for sub in ["Media/Audio Files", "Media", "Audio Files"] {
            let dir = project.appendingPathComponent(sub)
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where AudioLoader.extensions.contains(f.pathExtension.lowercased()) { found.append(f) }
        }
        let beside = project.deletingLastPathComponent().appendingPathComponent("Audio Files")
        for f in (try? fm.contentsOfDirectory(at: beside, includingPropertiesForKeys: nil)) ?? [] where AudioLoader.extensions.contains(f.pathExtension.lowercased()) { found.append(f) }
        return found
    }

    /// Read what is open in Logic and make the plan. No stems are needed.
    func readOpenProject(extraAudio: [URL] = []) async throws {
        try await desk()
        var names: [String] = []
        if LogicUI.trusted, !LogicUI.screenLocked {
            guard let front = ui.frontProject() else { throw UIStop("No project is open in Logic.") }
            project = front.name
            projectURL = front.url
            names = ui.trackNames()
        } else {
            project = "(name not readable: \(LogicUI.screenLocked ? "the screen is locked" : "Changa has no Accessibility permission"))"
            projectURL = nil
        }
        tell("Reading the project \(project) through Logic's mixer…")
        let states = await surface.readAll()
        if names.isEmpty { names = states.map { $0.shown } }
        projectTracks = names
        guard !names.isEmpty else { throw UIStop("Logic's mixer shows no tracks.") }
        tell("Tracks: " + names.joined(separator: ", ") + ".")
        tell("Faders now: " + states.map { "\($0.shown) \($0.faderDB.map { Planner.dBText($0) } ?? "?")\($0.mute ? " (muted)" : "")" }.joined(separator: ", ") + ".")

        // Audio that can be measured: the project's own files, and anything the user added.
        var files = extraAudio + stems
        if let url = projectURL { files += AppModel.audioFiles(of: url) }
        var chosen: [URL] = [], measured = Set<String>()
        for name in names {
            let want = name.lowercased()
            if let f = files.first(where: { $0.deletingPathExtension().lastPathComponent.lowercased().hasPrefix(want) })
                ?? files.first(where: { want.hasPrefix($0.deletingPathExtension().lastPathComponent.lowercased()) }) {
                chosen.append(f); measured.insert(name)
            }
        }
        unmeasured = names.filter { !measured.contains($0) }
        let (stemFiles, mixFile, refs) = (chosen, mix, references)
        let song = try await Task.detached(priority: .userInitiated) { try Listener.study(stems: stemFiles, mix: mixFile, references: refs) }.value
        var made = Planner.plan(song)
        // Name the moves after the tracks, not the files.
        made.faders = made.faders.map { move in
            let track = names.first { move.track.lowercased().hasPrefix($0.lowercased()) || $0.lowercased().hasPrefix(move.track.lowercased()) } ?? move.track
            return FaderMove(track: track, dB: move.dB, why: move.why)
        }
        plan = made
        var text = "PROJECT: \(project)\n" + Planner.describe(song, made)
        if !unmeasured.isEmpty {
            text += "\n\nNO AUDIO FILE TO MEASURE (software instruments, MIDI, or audio stored elsewhere): " + unmeasured.joined(separator: ", ")
                + ".\nAt Start, Changa plays the project for a few seconds with the master fader down and reads these tracks' level meters in Logic. That reading is rough (the meters have 13 steps)."
        }
        planText = text
        tell("Plan ready for \(project). Read it, then press Start.")
    }

    func readProject() {
        busy = true
        Task {
            do { try await readOpenProject() } catch { tell("Reading stopped: \(error.localizedDescription)") }
            busy = false
        }
    }

    // MARK: Mixing and mastering

    /// Rough level each kind of track should peak at on its own meter, in dBFS.
    static func meterTarget(_ role: Role) -> Double {
        switch role {
        case .leadVocal: return -8
        case .backingVocal: return -14
        default:
            let level = role.startingPoint.level
            return max(-20, min(-6, -8 + level))
        }
    }

    func mixOpenProject() async throws {
        guard let plan else { throw UIStop("Read the project first.") }
        try await desk()
        if LogicUI.trusted, !LogicUI.screenLocked, let front = ui.frontProject(), front.name != project {
            throw UIStop("The project in front is now \(front.name), not \(project). Read the project again first.")
        }
        tell("Mixing \(project).")
        surface.settle = UInt64(ui.pace * 1_000_000_000)
        await surface.run(plan.faders)
        // The plan gives pan as -1 (left) to 1 (right); Logic's pan runs -64 to +63, one click each.
        for pan in plan.pans where abs(pan.pan * 64) >= 1 {
            await surface.turnPan(track: pan.track, clicks: Int((pan.pan * 64).rounded()))
        }
        if !unmeasured.isEmpty {
            tell("Playing a few seconds with the master fader down to read the meters of: " + unmeasured.joined(separator: ", ") + ".")
            let peaks = await surface.sampleMeters(seconds: 6, silent: true)
            for track in unmeasured {
                guard let shown = peaks.keys.first(where: { Surface.rank(shown: $0, wanted: track) != nil }), let peak = peaks[shown] else {
                    tell("\(track): no meter reading; left alone."); continue
                }
                guard peak > -100 else { tell("\(track): its meter did not move (silent, or muted); left alone."); continue }
                let role = Role.guess(track)
                let change = max(-9, min(6, AppModel.meterTarget(role) - peak))
                let states = await surface.readAll()
                let now = states.first { Surface.rank(shown: $0.shown, wanted: track) != nil }?.faderDB ?? 0
                await surface.setFader(track: track, dB: min(6, now + change))
                tell("\(track): meter peaked near \(Int(peak)) dB (rough); fader \(change >= 0 ? "up" : "down") \(String(format: "%.1f", abs(change))) dB.")
            }
        }
        for line in surface.log where !log.contains(line) { log.append(line); echo?(line) }
        tell("Mix moves done. Put everything back undoes the fader moves.")
    }

    /// Mastering with Logic's own plug-ins on the output strip.
    func masterOpenProject() async throws {
        tell("Mastering: putting a limiter on the output of the selected track.")
        let before = ui.slots(output: true).map { $0.name }.filter { $0 != "audio plug-in" }
        let after = try await ui.insertPlugin(["Dynamics", "Adaptive Limiter"], output: true)
        if after.count > before.count { tell("On the output strip now: " + after.joined(separator: ", ") + ". It is at Logic's default settings; set its ceiling and gain by ear or to the target in the plan.") }
        else { tell("The limiter did not appear on the output strip (slots read: " + (after.isEmpty ? "empty" : after.joined(separator: ", ")) + ").") }
    }

    func startOnProject() {
        run("Mixing") {
            if self.dryRun {
                self.tell("Dry run for \(self.project). Nothing was sent to Logic. Changa would: " + ((self.plan?.faders ?? []).map { "\($0.track) fader to \(Planner.dBText($0.dB))" } + self.unmeasured.map { "read \($0)'s meter and set its fader" } + ["put a limiter on the output"]).joined(separator: "; ") + ".")
                return
            }
            try await self.mixOpenProject()
            try await self.masterOpenProject()
        }
    }

    // MARK: Melodyne on the selected vocal track

    func addMelodyneNow() async throws {
        let before = ui.slots(output: false).map { $0.name }.filter { $0 != "audio plug-in" }
        var after: [String] = []
        do { after = try await ui.insertPlugin(["Audio Units", "Celemony", "Melodyne (ARA)"], output: false) }
        catch { tell("Through Audio Units > Celemony it did not work (\(error.localizedDescription)); trying the recent list."); after = try await ui.insertPlugin(["Melodyne (ARA)"], output: false) }
        guard after.count > before.count else { throw UIStop("Melodyne did not appear in the track's slots (they read: " + (after.isEmpty ? "empty" : after.joined(separator: ", ")) + ").") }
        tell("On the track now: " + after.joined(separator: ", ") + ".")
        let key = planText.split(separator: "\n").first { $0.hasPrefix("Key:") }.map(String.init) ?? ""
        tell("In Melodyne: select all notes, open the Correct Pitch macro and set Pitch Center to 100%. " + (key.isEmpty ? "Read the project first to get the key." : "Set its scale to the song's key (\(key.replacingOccurrences(of: "Key: ", with: "").components(separatedBy: "  ").first ?? "")) and turn on Snap to Scale.") + " Changa cannot press buttons inside Melodyne's own window.")
    }

    func addMelodyne() { run("Adding Melodyne") { try await self.addMelodyneNow() } }

    // MARK: A demo project made by Changa

    func makeDemoNow(thenMix: Bool) async throws {
        try await ui.step("Checking Logic before making a demo project")
        if let open = ui.frontProject() {
            throw UIStop("\(open.name) is open in Logic. Changa never closes a project: close it yourself, then press Make a demo project again.")
        }
        guard let logic = ui.app?.bundleURL else { throw UIStop("Logic Pro is not open.") }
        let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd HH.mm"
        let name = "Changa Demo " + stamp.string(from: Date())
        let folder = AppModel.demoFolder
        let material = try DemoMaterial.write(to: folder.appendingPathComponent(name + " material"))
        tell("Made the demo material: " + material.audio.map { $0.deletingPathExtension().lastPathComponent }.joined(separator: ", ") + " and a MIDI file with drums, bass, keys and a lead synth.")

        try await ui.step("Opening the three audio files in Logic, which starts a new project with one audio track each")
        let config = NSWorkspace.OpenConfiguration()
        _ = try await NSWorkspace.shared.open(material.audio, withApplicationAt: logic, configuration: config)
        try await ui.wait(for: "the new project with three audio tracks", seconds: 40) { self.ui.trackNames().count >= 3 }
        tell("New project open with tracks: " + ui.trackNames().joined(separator: ", ") + ".")

        try await ui.menu(["File", "Import", "MIDI File…"])
        try await ui.wait(for: "Logic's import dialog") { self.ui.windowTitles().contains { $0.hasPrefix("Import") } }
        try await ui.goTo(material.midi.path)
        try await ui.step("Pressing Import")
        ui.key(36)
        try await ui.wait(for: "the MIDI tracks to arrive", seconds: 40) { self.ui.trackNames().count >= 6 }
        tell("Tracks now: " + ui.trackNames().joined(separator: ", ") + ".")

        let target = folder.appendingPathComponent(name)
        try await ui.menu(["File", "Save As…"])
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try await ui.goTo(target.path)
        try await ui.step("Pressing Save")
        ui.key(36)
        try await ui.wait(for: "the project to be saved in \(folder.lastPathComponent)", seconds: 40) {
            (self.ui.frontProject()?.url?.path ?? "").hasPrefix(folder.path)
        }
        tell("Saved the demo project as \(ui.frontProject()?.url?.path ?? target.path).")
        guard thenMix else { return }

        try await readOpenProject(extraAudio: material.audio)
        try await mixOpenProject()
        do { try await masterOpenProject() } catch { tell("Mastering step stopped: \(error.localizedDescription)") }
        do {
            await surface.pressButton(MCU.select, track: "Lead Vocal", word: "selected")
            try await addMelodyneNow()
        } catch { tell("Melodyne step stopped: \(error.localizedDescription)") }
        if (ui.frontProject()?.url?.path ?? "").hasPrefix(folder.path) {
            try await ui.menu(["File", "Save"])
            tell("Saved the demo project. It is left open in Logic.")
        }
    }

    func makeDemo() { run("Making the demo project") { try await self.makeDemoNow(thenMix: true) } }
}
