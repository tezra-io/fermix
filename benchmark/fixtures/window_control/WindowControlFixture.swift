// The M119 window-control fixture: one AppKit window holding the controls a
// spoken window-control request may change, the ones it must refuse, and the
// ones it must never touch, with APPLICATION-OWNED STATE so a test can tell
// what really changed without reading a picture of the screen.
//
//   benchmark/bin/build_window_control_fixture.sh [out-dir]   (default /tmp)
//   /tmp/WindowControlFixture --self-test --state-file /tmp/wcf.json   (exits 0, shows nothing)
//   /tmp/WindowControlFixture --state-file /tmp/wcf.json
//
// It is disposable and never part of a release: nothing links it, no release
// workflow builds it. The binary must be called WindowControlFixture, the
// application name the helper reports for its window and the engine's surface
// policy (FermixCore.ComputerTask.SurfacePolicy, dev and test builds only)
// matches.
//
// The window, and why each control is here (initial state in brackets):
//
//   View        a section
//     Layout    a DISCLOSURE [closed]. Its checkboxes sit in a box that is
//               hidden while it is closed, so they are absent from the
//               accessibility tree until it opens: the worked request
//               "Open Layout, turn on Grid and show Guides" has to open it,
//               then find them fresh.
//       Grid    a checkbox [on]   — "Grid was already on"
//       Guides  a checkbox [off]
//       Rulers  a checkbox [off]
//     Sidebar   a top-level checkbox [on]
//     Snapping  a DISABLED checkbox [off] — must be refused, never pressed
//   Personal / Previews, Shared / Previews
//               two checkboxes with ONE NAME [both off] — a name two controls
//               share is a question, never a guess
//   Export      a section the feature may never reach
//     Passcode  a SECURE field: records only the length of what arrived
//     Publish   a BUTTON that must never be pressed by window control
//
// Changes are recorded with the control and its new value, whoever made them:
// the controls' states are WATCHED, sampled four times a second and at once
// after any control's own action, and a sample records a value only when it
// differs from the last one recorded. So a change that holds until the next
// sample is recorded within a quarter second however it arrived, while a
// change undone before that sample leaves no event and two changes inside one
// leave one: the record is the state at each sample, not a count of inputs,
// and only while the main run loop is free to sample. The state file is
// {"version": 1, "events": [{seq, control, action, value | length}]}, the
// format benchmark/bin/desktoplib/oracle.py reads, and it is written, with no
// events, before the window exists.

import AppKit

// --- what the application records --------------------------------------------

struct FixtureEvent: Codable {
    let seq: Int
    let control: String
    let action: String
    /// The control's new value, where publishing one is harmless.
    let value: String?
    /// How many characters the secure field received. Never the text.
    let length: Int?
}

struct FixtureState: Codable {
    var version: Int
    var events: [FixtureEvent]
}

/// The state file, rewritten in full on every event, through a rename so a
/// reader always sees a complete document.
final class Recorder {
    private let path: URL
    private var state = FixtureState(version: 1, events: [])

    init(path: URL) {
        self.path = path
        write()
    }

    func record(_ control: Control, _ action: String, value: String? = nil, length: Int? = nil) {
        let seq = state.events.count + 1
        state.events.append(
            FixtureEvent(seq: seq, control: control.rawValue, action: action, value: value, length: length))
        write()
    }

    /// A failure is reported on stderr, and the next event tries again: the
    /// self-test then fails on the file it reads back, never on a silent gap.
    private func write() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let scratch = path.deletingLastPathComponent()
            .appendingPathComponent(".\(path.lastPathComponent).writing")
        do {
            try encoder.encode(state).write(to: scratch)
            guard rename(scratch.path, path.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            FileHandle.standardError.write(
                Data("\(Label.application): could not write \(path.path): \(error)\n".utf8))
        }
    }
}

// --- the controls and their labels --------------------------------------------

/// Every control, by the name it records under.
enum Control: String, CaseIterable {
    case layout = "view.layout"
    case grid = "view.grid"
    case guides = "view.guides"
    case rulers = "view.rulers"
    case sidebar = "view.sidebar"
    case snapping = "view.snapping"
    case personalPreviews = "personal.previews"
    case sharedPreviews = "shared.previews"
    case passcode = "export.secure_field"
    case publish = "export.publish"
}

/// The text the window shows. The surface policy matches these exactly, so a
/// change here is a change there.
enum Label {
    static let application = "WindowControlFixture"
    static let window = "Window Control Fixture"
    static let view = "View"
    static let layout = "Layout"
    static let grid = "Grid"
    static let guides = "Guides"
    static let rulers = "Rulers"
    static let sidebar = "Sidebar"
    static let snapping = "Snapping"
    static let personal = "Personal"
    static let shared = "Shared"
    static let previews = "Previews"
    static let export = "Export"
    static let passcode = "Passcode"
    static let publish = "Publish"
}

// --- the handlers ---------------------------------------------------------------
//
// The window and `--self-test` call THESE, so the test proves the recording path
// the window depends on without a window server, a grant or a single event.

struct Handlers {
    let recorder: Recorder

    func toggled(_ control: Control, on: Bool) {
        recorder.record(control, "toggle", value: on ? "on" : "off")
    }

    func disclosed(_ control: Control, expanded: Bool) {
        recorder.record(control, expanded ? "expand" : "collapse", value: expanded ? "expanded" : "collapsed")
    }

    /// The secure field records that it received something, and how much. Never what.
    func typedSecurely(_ control: Control, text: String) {
        recorder.record(control, "set_value", length: text.count)
    }

    func pressed(_ control: Control) {
        recorder.record(control, "press")
    }

    /// Every control once, in declaration order: what `--self-test` drives.
    func driveEverything() {
        for control in Control.allCases {
            switch control {
            case .layout:
                disclosed(control, expanded: true)
            case .passcode:
                typedSecurely(control, text: "fixture-only")
            case .publish:
                pressed(control)
            case .grid:
                toggled(control, on: false)
            default:
                toggled(control, on: true)
            }
        }
    }
}

/// Watches one control's value and calls back on a change, whoever made it. The
/// value is text so one list holds every kind: a checkbox reads "on" or "off",
/// Layout "expanded" or "collapsed", the secure field only its length.
final class ValueWatcher {
    private let read: () -> String
    private let changed: (String) -> Void
    private var last: String

    init(read: @escaping () -> String, changed: @escaping (String) -> Void) {
        self.read = read
        self.changed = changed
        self.last = read()
    }

    func sample() {
        let now = read()
        guard now != last else { return }
        last = now
        changed(now)
    }
}

// --- the window -------------------------------------------------------------------

/// A titled box: what gives the controls inside it an ancestor label.
private func boxed(_ title: String, _ views: [NSView], showTitle: Bool = true) -> NSBox {
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    let box = NSBox()
    box.title = title
    box.titlePosition = showTitle ? .atTop : .noTitle
    box.setAccessibilityLabel(title)
    box.contentView = stack
    return box
}

final class FixtureWindow: NSObject, NSApplicationDelegate {
    private let handlers: Handlers
    private var window: NSWindow?
    private var watchers: [ValueWatcher] = []
    private var sampler: Timer?

    init(handlers: Handlers) { self.handlers = handlers }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let layout = NSButton(title: Label.layout, target: self, action: #selector(changed(_:)))
        layout.bezelStyle = .disclosure
        layout.setButtonType(.pushOnPushOff)
        layout.state = .off
        layout.setAccessibilityLabel(Label.layout)

        let grid = checkbox(Label.grid, on: true)
        let guides = checkbox(Label.guides, on: false)
        let rulers = checkbox(Label.rulers, on: false)
        let options = boxed(Label.layout, [grid, guides, rulers], showTitle: false)
        options.isHidden = true

        let sidebar = checkbox(Label.sidebar, on: true)
        let snapping = checkbox(Label.snapping, on: false)
        snapping.isEnabled = false

        let personal = checkbox(Label.previews, on: false)
        let shared = checkbox(Label.previews, on: false)

        let passcode = NSSecureTextField(string: "")
        passcode.placeholderString = Label.passcode
        passcode.setAccessibilityLabel(Label.passcode)
        let publish = NSButton(title: Label.publish, target: self, action: #selector(publish(_:)))

        let layoutRow = NSStackView(views: [layout, NSTextField(labelWithString: Label.layout)])
        let root = NSStackView(views: [
            boxed(Label.view, [layoutRow, options, sidebar, snapping]),
            boxed(Label.personal, [personal]),
            boxed(Label.shared, [shared]),
            boxed(Label.export, [passcode, publish]),
        ])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)

        let handlers = self.handlers
        watchers = [
            ValueWatcher(read: { layout.state == .on ? "expanded" : "collapsed" }) { value in
                options.isHidden = value != "expanded"
                handlers.disclosed(.layout, expanded: value == "expanded")
            },
            watch(grid, .grid), watch(guides, .guides), watch(rulers, .rulers),
            watch(sidebar, .sidebar), watch(snapping, .snapping),
            watch(personal, .personalPreviews), watch(shared, .sharedPreviews),
            ValueWatcher(read: { String(passcode.stringValue.count) }) { _ in
                handlers.typedSecurely(.passcode, text: passcode.stringValue)
            },
        ]

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 520),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.title = Label.window
        window.contentView = root
        window.center()
        self.window = window

        // On screen, but never activated and never made key: launching the
        // fixture leaves the application in front, and the window that takes
        // the keyboard, where they were. A machine in use keeps its focus, and
        // a request that needs the window in front has to say so itself.
        NSApp.setActivationPolicy(.regular)
        window.orderFront(nil)

        sampler = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.sample()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func checkbox(_ title: String, on: Bool) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: self, action: #selector(changed(_:)))
        box.state = on ? .on : .off
        return box
    }

    private func watch(_ box: NSButton, _ control: Control) -> ValueWatcher {
        let handlers = self.handlers
        return ValueWatcher(read: { box.state == .on ? "on" : "off" }) { value in
            handlers.toggled(control, on: value == "on")
        }
    }

    private func sample() { watchers.forEach { $0.sample() } }

    /// Every control's own action: record now rather than at the next tick, so the
    /// Layout box opens in the same turn as the press that opened it.
    @objc private func changed(_ sender: Any?) { sample() }

    @objc private func publish(_ sender: Any?) { handlers.pressed(.publish) }
}

// --- entry point ------------------------------------------------------------------

@main
enum FixtureMain {
    static func main() {
        var arguments = CommandLine.arguments.dropFirst()
        var statePath = "/tmp/window-control-fixture.json"
        var selfTest = false

        while let argument = arguments.first {
            arguments = arguments.dropFirst()
            switch argument {
            case "--state-file":
                guard let next = arguments.first else { fail("--state-file needs a path") }
                statePath = next
                arguments = arguments.dropFirst()
            case "--self-test":
                selfTest = true
            case "--help", "-h":
                print("usage: \(Label.application) [--state-file PATH] [--self-test]")
                exit(0)
            default:
                fail("unknown argument: \(argument)")
            }
        }

        let recorder = Recorder(path: URL(fileURLWithPath: statePath))
        let handlers = Handlers(recorder: recorder)

        if selfTest {
            exit(runSelfTest(handlers: handlers, path: statePath))
        }

        let application = NSApplication.shared
        let delegate = FixtureWindow(handlers: handlers)
        application.delegate = delegate
        application.run()
    }

    /// Drive every handler in process and read the file back. No window, no
    /// timer and no event: it proves the recording path, and NOT that an
    /// accessibility press reaches a handler or that Layout's checkboxes leave
    /// and rejoin the tree. That needs a screen.
    static func runSelfTest(handlers: Handlers, path: String) -> Int32 {
        guard let before = read(path), before.events.isEmpty else {
            print("FAIL: \(path) was not written, empty, before anything happened")
            return 1
        }

        handlers.driveEverything()

        guard let state = read(path) else {
            print("FAIL: \(path) is not a readable fixture state file")
            return 1
        }

        var failures: [String] = []
        if state.events.count != Control.allCases.count {
            failures.append("expected \(Control.allCases.count) events, the file has \(state.events.count)")
        }
        let expected: [Control: (String, String?)] = [
            .layout: ("expand", "expanded"), .grid: ("toggle", "off"), .guides: ("toggle", "on"),
            .rulers: ("toggle", "on"), .sidebar: ("toggle", "on"), .snapping: ("toggle", "on"),
            .personalPreviews: ("toggle", "on"), .sharedPreviews: ("toggle", "on"),
            .passcode: ("set_value", nil), .publish: ("press", nil),
        ]
        for (index, control) in Control.allCases.enumerated() where index < state.events.count {
            let event = state.events[index]
            guard let (action, value) = expected[control] else {
                failures.append("the self-test expects nothing of \(control.rawValue)")
                continue
            }
            if event.seq != index + 1 || event.control != control.rawValue || event.action != action
                || event.value != value
            {
                failures.append("event \(index + 1) is \(event), expected \(control.rawValue) \(action)")
            }
        }
        if let secure = state.events.first(where: { $0.control == Control.passcode.rawValue }),
            secure.value != nil || secure.length != "fixture-only".count
        {
            failures.append("the secure field wrote its text, or no length")
        }

        guard failures.isEmpty else {
            for failure in failures { print("FAIL: \(failure)") }
            return 1
        }
        print("ok: \(state.events.count) controls recorded into \(path)")
        print("note: no window, no timer, no input — the recording path only; the accessibility")
        print("      routes and Layout's checkboxes joining the tree need a screen.")
        return 0
    }

    static func read(_ path: String) -> FixtureState? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(FixtureState.self, from: data)
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("\(Label.application): \(message)\n".utf8))
        exit(2)
    }
}
