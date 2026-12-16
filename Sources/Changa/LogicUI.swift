import AppKit
import ApplicationServices
import ChangaCore

struct UIStop: Error, LocalizedError {
    let why: String
    init(_ why: String) { self.why = why }
    var errorDescription: String? { why }
}

/// Changa's hands in Logic Pro: it presses the same menus, buttons and keys a person would,
/// through macOS Accessibility. Every press is announced first and followed by a pause (one
/// second unless changed), so a person watching can follow.
@MainActor
final class LogicUI {
    nonisolated static let bundleID = "com.apple.logic10"
    var pace = 1.0
    var say: (String) -> Void = { _ in }
    var stopRequested = false

    static var trusted: Bool { AXIsProcessTrusted() }
    /// Shows macOS's own prompt that leads to the Accessibility switch for Changa.
    static func askForAccess() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    /// Shows macOS's own "Changa wants to control Logic Pro" request (Automation), if it has not
    /// been answered yet. Returns what macOS says afterwards. Call it off the main thread: it
    /// waits while the request is on screen.
    nonisolated static func askForAutomation() -> String {
        var target = AEAddressDesc()
        let id = Array(bundleID.utf8)
        guard AECreateDesc(typeApplicationBundleID, id, id.count, &target) == noErr else { return "could not address Logic Pro" }
        defer { AEDisposeDesc(&target) }
        switch AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, true) {
        case noErr: return "allowed"
        case OSStatus(errAEEventNotPermitted): return "not allowed"
        case OSStatus(procNotFound): return "Logic Pro is not open"
        case let other: return "no answer yet (\(other))"
        }
    }
    /// With the screen locked, macOS lets no app read or press another app's windows.
    static var screenLocked: Bool {
        let d = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? (d["CGSSessionScreenIsLocked"] != nil)
    }
    static let accessHelp = "Changa needs macOS's permission to press Logic's menus and buttons: System Settings > Privacy & Security > Accessibility, switch Changa on. After each new version of Changa, switch it off and on again there."

    var app: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first }
    private var root: AXUIElement? { app.map { AXUIElementCreateApplication($0.processIdentifier) } }

    // MARK: Reading

    func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    func str(_ e: AXUIElement, _ name: String) -> String { (attr(e, name) as? String) ?? "" }
    func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
    func x(_ e: AXUIElement) -> CGFloat {
        var p = CGPoint.zero
        if let v = attr(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
        return p.x
    }

    /// Every element under `from` (the whole app by default) that passes the test.
    func find(from: AXUIElement? = nil, depth: Int = 18, _ test: (AXUIElement) -> Bool) -> [AXUIElement] {
        guard let start = from ?? root else { return [] }
        var found: [AXUIElement] = [], queue: [(AXUIElement, Int)] = [(start, 0)], seen = 0
        while !queue.isEmpty, seen < 40000 {
            let (e, d) = queue.removeFirst(); seen += 1
            if test(e) { found.append(e) }
            if d < depth { for k in kids(e) { queue.append((k, d + 1)) } }
        }
        return found
    }

    func windows() -> [AXUIElement] { root.flatMap { attr($0, kAXWindowsAttribute) as? [AXUIElement] } ?? [] }
    func windowTitles() -> [String] { windows().map { str($0, kAXTitleAttribute) } }

    /// The project in front: its name and where it is saved (nil for one never saved).
    func frontProject() -> (name: String, url: URL?)? {
        for w in windows() {
            let title = str(w, kAXTitleAttribute)
            guard let cut = title.range(of: " - Tracks") ?? title.range(of: " - ") else { continue }
            let doc = str(w, kAXDocumentAttribute)
            return (String(title[..<cut.lowerBound]), doc.isEmpty ? nil : URL(string: doc))
        }
        return nil
    }

    /// The names of the tracks, in order, as the track headers show them.
    func trackNames() -> [String] {
        var names: [(Int, String)] = []
        for e in find(depth: 20, { self.str($0, kAXRoleAttribute) == "AXLayoutItem" && self.str($0, kAXDescriptionAttribute).hasPrefix("Track ") }) {
            let d = str(e, kAXDescriptionAttribute)
            guard let open = d.firstIndex(of: "“"), let close = d.lastIndex(of: "”"), open < close else { continue }
            let number = Int(d.dropFirst(6).prefix { $0.isNumber }) ?? 0
            let name = String(d[d.index(after: open)..<close])
            if !names.contains(where: { $0.0 == number }) { names.append((number, name)) }
        }
        return names.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    /// A dialog Logic is showing: its words and its buttons. Nil when there is none.
    func dialog() -> (text: String, buttons: [String], window: AXUIElement)? {
        var boxes = windows().filter { ["AXDialog", "AXSystemDialog"].contains(str($0, kAXSubroleAttribute)) }
        for w in windows() { boxes += kids(w).filter { str($0, kAXRoleAttribute) == "AXSheet" } }
        guard let box = boxes.first else { return nil }
        let texts = find(from: box, depth: 6) { self.str($0, kAXRoleAttribute) == "AXStaticText" }.map { str($0, kAXValueAttribute) }.filter { !$0.isEmpty }
        let buttons = find(from: box, depth: 6) { self.str($0, kAXRoleAttribute) == "AXButton" }.map { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
        return (texts.joined(separator: " "), buttons, box)
    }

    /// The plug-in slots of the channel strips in the inspector: the left strip is the selected
    /// track, the right one is where it plays out (usually Stereo Out). Empty slots read "audio plug-in".
    func slots(output: Bool) -> [(name: String, element: AXUIElement)] {
        let all = find(depth: 20) { self.str($0, kAXRoleAttribute) == "AXButton" && self.str($0, kAXHelpAttribute).hasPrefix("Audio Effect slot") }
        guard let left = all.map({ self.x($0) }).min() else { return [] }
        return all.filter { (self.x($0) - left > 60) == output }.map { (str($0, kAXDescriptionAttribute), $0) }
    }

    // MARK: Acting

    private func rest(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    /// Announce a step, then wait so it can be followed. Throws when the user pressed Stop, when
    /// the screen is locked, or when Changa has no permission.
    func step(_ words: String) async throws {
        if stopRequested { throw UIStop("Stopped by you.") }
        guard Self.trusted else { throw UIStop(Self.accessHelp) }
        guard !Self.screenLocked else { throw UIStop("The Mac's screen is locked, and macOS lets nothing press buttons in Logic while it is. Unlock it and start again.") }
        guard app != nil else { throw UIStop("Logic Pro is not open.") }
        say(words)
        await rest(pace)
    }

    func bringLogicForward() async {
        app?.activate()
        await rest(0.6)
    }

    func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
            usleep(40_000)
        }
    }

    func type(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        for unit in text.utf16 {
            var c = unit
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &c)
                e?.post(tap: .cghidEventTap)
                usleep(12_000)
            }
        }
    }

    @discardableResult
    func press(_ e: AXUIElement) -> Bool { AXUIElementPerformAction(e, kAXPressAction as CFString) == .success }

    /// Choose a menu command by really opening the menus: Logic only decides which commands
    /// are available at the moment a menu opens.
    func menu(_ path: [String]) async throws {
        try await step("Menu: " + path.joined(separator: " > "))
        await bringLogicForward()
        guard let root, let bar = attr(root, kAXMenuBarAttribute) else { throw UIStop("Could not reach Logic's menu bar.") }
        guard var item = kids(bar as! AXUIElement).first(where: { str($0, kAXTitleAttribute) == path[0] }) else { throw UIStop("Logic has no \(path[0]) menu.") }
        press(item)
        await rest(0.5)
        for title in path.dropFirst() {
            guard let open = kids(item).first, let next = kids(open).first(where: { str($0, kAXTitleAttribute) == title }) else {
                key(53); key(53)
                throw UIStop("Logic's menu has no \"\(title)\" under \(path[0]).")
            }
            if (attr(next, kAXEnabledAttribute) as? Bool) == false {
                key(53); key(53)
                throw UIStop("Logic has \"\(title)\" greyed out right now.")
            }
            press(next)
            await rest(0.5)
            item = next
        }
    }

    /// Wait until something is true, or give up and say what was being waited for.
    func wait(for what: String, seconds: Double = 20, _ done: () -> Bool) async throws {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if done() { return }
            if stopRequested { throw UIStop("Stopped by you.") }
            await rest(0.3)
        }
        if let d = dialog() { throw UIStop("Logic is asking: \"\(d.text)\" [\(d.buttons.joined(separator: " / "))]. Changa left it for you to answer.") }
        throw UIStop("Waited \(Int(seconds)) seconds for \(what), and it did not happen.")
    }

    /// In an open or save dialog: go straight to a file or folder by its path.
    func goTo(_ path: String) async throws {
        try await step("In the dialog: go to \((path as NSString).lastPathComponent)")
        key(5, [.maskCommand, .maskShift]) // Command-Shift-G
        await rest(1.2)
        type(path)
        await rest(1.0)
        key(36)
        await rest(1.5)
    }

    /// Press a dialog button by name, only when the dialog's words contain the expected text.
    func answer(expecting words: String, press button: String) async throws {
        guard let d = dialog(), d.text.localizedCaseInsensitiveContains(words) else { return }
        guard let b = find(from: d.window, depth: 6, { self.str($0, kAXRoleAttribute) == "AXButton" && self.str($0, kAXTitleAttribute) == button }).first else {
            throw UIStop("Logic is asking: \"\(d.text)\" and has no \"\(button)\" button. Changa left it for you.")
        }
        try await step("Logic asks: \"\(d.text)\". Answering \(button).")
        press(b)
        await rest(0.8)
    }

    /// Put a plug-in on the selected track (or on its output, usually Stereo Out) by opening the
    /// first empty Audio FX slot and walking its menu. `path` is the menu path, for example
    /// ["Dynamics", "Limiter"]. Returns the names in that strip's slots afterwards.
    func insertPlugin(_ path: [String], output: Bool) async throws -> [String] {
        let where_ = output ? "the output strip" : "the selected track"
        try await step("Opening an empty Audio FX slot on \(where_)")
        await bringLogicForward()
        guard let empty = slots(output: output).first(where: { $0.name == "audio plug-in" }) else {
            throw UIStop("Found no empty Audio FX slot on \(where_). The inspector (key I) must be showing.")
        }
        press(empty.element)
        await rest(1.2)
        var level = find(depth: 24) { self.str($0, kAXRoleAttribute) == "AXMenuItem" && self.str($0, kAXTitleAttribute) == path[0] && !self.kids($0).isEmpty }
        if level.isEmpty { level = find(depth: 24) { self.str($0, kAXRoleAttribute) == "AXMenuItem" && self.str($0, kAXTitleAttribute) == path[0] } }
        guard var item = level.first else { key(53); throw UIStop("The plug-in menu has no \"\(path[0])\".") }
        for title in path.dropFirst() {
            guard let next = find(from: item, depth: 3, { self.str($0, kAXRoleAttribute) == "AXMenuItem" && self.str($0, kAXTitleAttribute) == title }).first else {
                key(53); throw UIStop("The plug-in menu has no \"\(title)\" under \(path[0]).")
            }
            item = next
        }
        // A plug-in's own entry may open a last choice of Mono, Stereo and so on.
        let formats = find(from: item, depth: 3) { self.str($0, kAXRoleAttribute) == "AXMenuItem" && !self.str($0, kAXTitleAttribute).isEmpty && $0 != item }
        if let pick = formats.first(where: { self.str($0, kAXTitleAttribute) == "Stereo" }) ?? formats.first { item = pick }
        try await step("Choosing \(path.joined(separator: " > "))\(formats.isEmpty ? "" : " (\(str(item, kAXTitleAttribute)))")")
        press(item)
        await rest(2.5)
        if !find(depth: 6, { self.str($0, kAXRoleAttribute) == "AXMenu" && self.x($0) > 0 }).isEmpty { key(53) }
        return slots(output: output).map { $0.name }.filter { $0 != "audio plug-in" }
    }
}
