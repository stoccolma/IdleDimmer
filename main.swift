import AVFoundation
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import CryptoKit
import Darwin

/// Picks the Swedish text when Swedish is the preferred system language, English otherwise.
let swedish = Locale.preferredLanguages.first?.hasPrefix("sv") == true
func t(_ english: String, _ svenska: String) -> String { swedish ? svenska : english }

final class DebugLog {
    static let shared = DebugLog()
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/IdleDimmer/debug.log")
    var enabled = UserDefaults.standard.bool(forKey: "debugLogging")
    func write(_ message: String) {
        guard enabled else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 2_000_000 {
                let old = url.appendingPathExtension("previous")
                try? FileManager.default.removeItem(at: old)
                try FileManager.default.moveItem(at: url, to: old)
            }
            let data = Data((ISO8601DateFormatter().string(from: Date()) + " " + message + "\n").utf8)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seekToEnd(); try file.write(contentsOf: data)
        } catch { NSLog("IdleDimmer debug log failed: %@", String(describing: error)) }
    }
}

final class Brightness {
    typealias Get = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    typealias Set = @convention(c) (UInt32, Float) -> Int32
    let handle: UnsafeMutableRawPointer?
    let get: Get?
    let set: Set?
    init() {
        handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
        get = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: Get.self) }
        set = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: Set.self) }
    }
    func builtIn() -> UInt32? {
        var ids = [UInt32](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }
    func read(_ id: UInt32) -> Float? {
        var value: Float = 0
        guard let get else { DebugLog.shared.write("brightness.read unavailable"); return nil }
        let result = get(id, &value)
        guard result == 0, value.isFinite, value >= 0, value <= 1 else {
            DebugLog.shared.write("brightness.read failed display=\(id) code=\(result) value=\(value)"); return nil
        }
        return value
    }
    func write(_ id: UInt32, _ value: Float) -> Bool {
        let result = set?(id, value)
        DebugLog.shared.write("brightness.write display=\(id) target=\(value) code=\(String(describing: result)) readback=\(String(describing: read(id)))")
        return result == 0
    }
}

final class KeepAwake {
    private(set) var process: Process?
    var isRunning: Bool { process?.isRunning == true }
    var onChange: (() -> Void)?
    func start() throws {
        guard !isRunning else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        // Match the previously working Terminal invocation exactly.
        task.arguments = ["-di"]
        task.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.process === finished else { return }
                self.process = nil
                DebugLog.shared.write("caffeinate exited code=\(finished.terminationStatus)")
                self.onChange?()
            }
        }
        try task.run()
        process = task
        DebugLog.shared.write("caffeinate started pid=\(task.processIdentifier)")
        onChange?()
    }
    func stop() {
        let task = process
        process = nil
        if task?.isRunning == true { task?.terminate() }
        DebugLog.shared.write("caffeinate stopped")
        onChange?()
    }
}

/// Records a short camera clip with sound when a wrong unlock code is entered.
final class IntruderCam: NSObject, AVCaptureFileOutputRecordingDelegate {
    static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/IdleDimmer")
    private let queue = DispatchQueue(label: "local.idledimmer.camera")
    private var session: AVCaptureSession?
    private var output: AVCaptureMovieFileOutput?
    static func requestAccess() {
        for media in [AVMediaType.video, .audio] where AVCaptureDevice.authorizationStatus(for: media) == .notDetermined {
            AVCaptureDevice.requestAccess(for: media) { _ in }
        }
    }
    func record(seconds: Double = 20, completion: ((URL?) -> Void)? = nil) {
        queue.async {
            guard self.session == nil else { return }   // one clip at a time
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                  let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera) else {
                DebugLog.shared.write("intruder clip skipped: camera unavailable or not permitted"); completion?(nil); return
            }
            let session = AVCaptureSession()
            let output = AVCaptureMovieFileOutput()
            guard session.canAddInput(input), session.canAddOutput(output) else { completion?(nil); return }
            session.addInput(input); session.addOutput(output)
            // Sound is optional: without microphone permission the clip is video only.
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, let mic = AVCaptureDevice.default(for: .audio),
               let sound = try? AVCaptureDeviceInput(device: mic), session.canAddInput(sound) { session.addInput(sound) }
            else { DebugLog.shared.write("intruder clip without sound: microphone unavailable or not permitted") }
            output.maxRecordedDuration = CMTime(seconds: seconds, preferredTimescale: 600)
            let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let url = IntruderCam.folder.appendingPathComponent("fel-kod-\(stamp.string(from: Date())).mov")
            try? FileManager.default.createDirectory(at: IntruderCam.folder, withIntermediateDirectories: true)
            self.session = session; self.output = output; self.completion = completion
            session.startRunning()
            output.startRecording(to: url, recordingDelegate: self)
            DebugLog.shared.write("intruder clip started \(url.lastPathComponent)")
        }
    }
    private var completion: ((URL?) -> Void)?
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        // Reaching the maximum duration is reported as an error although the file is complete.
        let finished = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? (error == nil)
        DebugLog.shared.write("intruder clip finished ok=\(finished) \(url.lastPathComponent)")
        queue.async {
            self.session?.stopRunning()
            self.session = nil; self.output = nil
            let done = self.completion; self.completion = nil
            done?(finished ? url : nil)
        }
    }
}

/// Cover window. Normally it never takes focus; in fallback mode it becomes key and reads the code itself.
final class LockPanel: NSPanel {
    var onKey: ((Int64, String, Bool) -> Void)?
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        onKey?(Int64(event.keyCode), event.characters ?? "", !event.modifierFlags.intersection([.command, .control]).isEmpty)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { true }
}

/// Decoy lock: covers every screen and swallows physical keyboard/mouse input,
/// while synthetic input and screen captures (automation agents) pass straight through.
final class FakeLock {
    private var windows: [LockPanel] = []
    private var fallback = false
    private var lastKey = Date.distantPast
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var typed = ""
    private var clock: NSTextField?
    private var date: NSTextField?
    private var field: NSTextField?
    private var screenObserver: NSObjectProtocol?
    var onUnlock: (([Date]) -> Void)?
    private var failures: [Date] = []
    var onWrongCode: (() -> Void)?
    var isLocked: Bool { tap != nil }
    var hasCode: Bool { UserDefaults.standard.string(forKey: "lockHash") != nil }

    private static func hash(_ code: String, salt: String) -> String {
        SHA256.hash(data: Data((salt + code).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func setCode(_ code: String) {
        let salt = UUID().uuidString
        UserDefaults.standard.set(salt, forKey: "lockSalt")
        UserDefaults.standard.set(FakeLock.hash(code, salt: salt), forKey: "lockHash")
    }
    private func matches(_ code: String) -> Bool {
        guard let salt = UserDefaults.standard.string(forKey: "lockSalt"),
              let stored = UserDefaults.standard.string(forKey: "lockHash") else { return false }
        return FakeLock.hash(code, salt: salt) == stored
    }

    /// Returns false when the input filter could not be installed (missing Accessibility permission).
    func lock() -> Bool {
        guard !isLocked else { return true }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let lock = Unmanaged<FakeLock>.fromOpaque(refcon).takeUnretainedValue()
            return lock.pass(type, event) ? Unmanaged.passUnretained(event) : nil
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: CGEventMask.max, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = port
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        typed = ""; failures = []
        buildWindows()
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            if self?.isLocked == true { self?.buildWindows() }
        }
        DebugLog.shared.write("fake lock on screens=\(windows.count)")
        return true
    }
    func unlock() {
        guard let port = tap else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(port)
        tap = nil; source = nil; typed = ""
        if fallback { fallback = false; NSApp.deactivate() }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        windows.forEach { $0.orderOut(nil) }
        windows = []; clock = nil; date = nil; field = nil
        DebugLog.shared.write("fake lock off")
        let attempts = failures; failures = []
        onUnlock?(attempts)
    }

    /// true = deliver the event, false = swallow it.
    private func pass(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return true
        }
        // Hardware events come from the HID system (pid 0); posted events carry the sender's pid.
        if event.getIntegerValueField(.eventSourceUnixProcessID) != 0 { return true }
        if type == .mouseMoved { return true }
        if type == .keyDown { key(event) }
        return false
    }
    private func key(_ event: CGEvent) {
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &chars)
        key(code: event.getIntegerValueField(.keyboardEventKeycode), text: String(utf16CodeUnits: chars, count: length),
            shortcut: !event.flags.intersection([.maskCommand, .maskControl]).isEmpty)
    }
    private func key(code: Int64, text: String, shortcut: Bool) {
        // Keys pressed a while ago (for example to wake the screen) are not part of the code.
        if Date().timeIntervalSince(lastKey) > 15 { typed = "" }
        lastKey = Date()
        switch code {
        case 36, 76:
            let ok = matches(typed)
            DebugLog.shared.write("lock code entered match=\(ok) fallback=\(fallback)")
            if ok { unlock(); return }
            typed = ""
            field?.stringValue = t("Wrong password", "Fel lösenord")
            failures.append(Date())
            onWrongCode?()
            return
        case 51: if !typed.isEmpty { typed.removeLast() }
        case 53: typed = ""
        default:
            guard !shortcut, typed.count < 64 else { return }
            typed += text.filter { !($0.unicodeScalars.first?.properties.generalCategory == .control) }
        }
        field?.stringValue = typed.isEmpty ? t("Enter Password", "Ange lösenord") : String(repeating: "●", count: typed.count)
    }

    /// Called twice a second. The input filter can stop delivering keys (macOS switched it off, or
    /// another app turned on secure input); then the cover takes focus and reads the code itself,
    /// so the lock can always be opened. Agents lose keyboard focus while that lasts.
    func watchdog() {
        guard let tap else { return }
        if !CGEvent.tapIsEnabled(tap: tap) {
            DebugLog.shared.write("lock input filter was off; switching it back on")
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        let needed = !CGEvent.tapIsEnabled(tap: tap) || IsSecureEventInputEnabled()
        if needed != fallback {
            fallback = needed
            DebugLog.shared.write("lock fallback=\(needed) filterOn=\(CGEvent.tapIsEnabled(tap: tap)) secureInput=\(IsSecureEventInputEnabled())")
            windows.forEach { $0.ignoresMouseEvents = !needed }
            if !needed { NSApp.deactivate() }
        }
        if fallback && !(NSApp.isActive && windows.first?.isKeyWindow == true) {
            NSApp.activate(ignoringOtherApps: true)
            windows.first?.makeKeyAndOrderFront(nil)
        }
    }

    private func label(_ size: CGFloat, _ weight: NSFont.Weight, alpha: CGFloat) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = NSColor.white.withAlphaComponent(alpha)
        l.alignment = .center
        return l
    }
    private func buildWindows() {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        for (index, screen) in NSScreen.screens.enumerated() {
            let panel = LockPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            panel.onKey = { [weak self] code, text, shortcut in self?.key(code: code, text: text, shortcut: shortcut) }
            panel.backgroundColor = .black
            panel.isOpaque = true
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = !fallback // synthetic clicks reach the apps underneath
            panel.sharingType = .none            // invisible to screenshots and screen capture
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.wantsLayer = true
            let gradient = CAGradientLayer()
            gradient.colors = [NSColor(white: 0.13, alpha: 1).cgColor, NSColor(white: 0.02, alpha: 1).cgColor]
            gradient.frame = view.bounds
            gradient.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            view.layer?.addSublayer(gradient)
            if index == 0 {
                let date = label(22, .medium, alpha: 0.8)
                let clock = label(104, .semibold, alpha: 0.95)
                let user = label(15, .medium, alpha: 0.9)
                user.stringValue = NSFullUserName()
                let field = label(13, .regular, alpha: 0.75)
                field.stringValue = t("Enter Password", "Ange lösenord")
                let pill = NSView()
                pill.wantsLayer = true
                pill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
                pill.layer?.cornerRadius = 15
                pill.translatesAutoresizingMaskIntoConstraints = false
                field.translatesAutoresizingMaskIntoConstraints = false
                pill.addSubview(field)
                let top = NSStackView(views: [date, clock])
                let bottom = NSStackView(views: [user, pill])
                for stack in [top, bottom] {
                    stack.orientation = .vertical; stack.alignment = .centerX
                    stack.translatesAutoresizingMaskIntoConstraints = false
                    view.addSubview(stack)
                }
                top.spacing = 0; bottom.spacing = 10
                NSLayoutConstraint.activate([
                    pill.widthAnchor.constraint(equalToConstant: 200), pill.heightAnchor.constraint(equalToConstant: 30),
                    field.centerXAnchor.constraint(equalTo: pill.centerXAnchor), field.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                    field.widthAnchor.constraint(lessThanOrEqualTo: pill.widthAnchor, constant: -16),
                    top.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                    top.topAnchor.constraint(equalTo: view.topAnchor, constant: screen.frame.height * 0.1),
                    bottom.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                    bottom.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -screen.frame.height * 0.1)
                ])
                self.clock = clock; self.date = date; self.field = field
            }
            panel.contentView = view
            panel.orderFrontRegardless()
            windows.append(panel)
        }
        updateClock()
    }
    func updateClock() {
        guard isLocked else { return }
        let now = Date()
        let time = DateFormatter(); time.dateFormat = "HH:mm"
        let day = DateFormatter(); day.setLocalizedDateFormatFromTemplate("EEEEdMMMM")
        clock?.stringValue = time.string(from: now)
        date?.stringValue = day.string(from: now)
    }
}

/// The name bubble shown above a dock icon while the pointer is over it.
final class DockLabel {
    static let shared = DockLabel()
    private let panel: NSPanel
    private let text = NSTextField(labelWithString: "")
    private let back = NSVisualEffectView()
    private init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        back.material = .popover; back.blendingMode = .behindWindow; back.state = .active
        back.wantsLayer = true
        back.layer?.cornerRadius = 7
        back.layer?.cornerCurve = .continuous
        back.layer?.masksToBounds = true
        text.font = .systemFont(ofSize: 13)
        text.textColor = .labelColor
        back.addSubview(text)
        panel.contentView = back
    }
    /// `anchor` is the icon's frame in screen coordinates.
    func show(_ title: String, above anchor: NSRect) {
        text.stringValue = title
        text.sizeToFit()
        let size = NSSize(width: text.frame.width + 20, height: text.frame.height + 10)
        text.setFrameOrigin(NSPoint(x: 10, y: 5))
        var origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + 10)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) {
            origin.x = min(max(origin.x, screen.frame.minX + 4), screen.frame.maxX - size.width - 4)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }
    func hide() { panel.orderOut(nil) }
}

/// One thing in the user's own dock list.
enum DockEntry {
    case file(String)
    case spacer
    case group(name: String, paths: [String])
    var plist: [String: Any] {
        switch self {
        case .file(let path): return ["type": "file", "path": path]
        case .spacer: return ["type": "spacer"]
        case .group(let name, let paths): return ["type": "group", "name": name, "paths": paths]
        }
    }
    init?(plist: [String: Any]) {
        switch plist["type"] as? String {
        case "file":
            guard let path = plist["path"] as? String else { return nil }
            self = .file(path)
        case "spacer": self = .spacer
        case "group": self = .group(name: plist["name"] as? String ?? "", paths: plist["paths"] as? [String] ?? [])
        default: return nil
        }
    }
}

func promptText(_ title: String, initial: String = "") -> String? {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = title
    let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    input.stringValue = initial
    alert.accessoryView = input
    alert.addButton(withTitle: "OK"); alert.addButton(withTitle: t("Cancel", "Avbryt"))
    alert.window.initialFirstResponder = input
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let text = input.stringValue.trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : text
}
func chooseFiles() -> [URL] {
    NSApp.activate(ignoringOtherApps: true)
    let panel = NSOpenPanel()
    panel.message = t("Choose apps, documents or folders", "Välj appar, dokument eller mappar")
    panel.prompt = t("Add", "Lägg till")
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = true
    panel.treatsFilePackagesAsDirectories = false
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    return panel.runModal() == .OK ? panel.urls : []
}
func displayName(_ path: String) -> String {
    let name = FileManager.default.displayName(atPath: path)
    return path.hasSuffix(".app") && name.hasSuffix(".app") ? String(name.dropLast(4)) : name
}
func openItem(_ url: URL) {
    if url.pathExtension == "app" { NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) }
    else { NSWorkspace.shared.open(url) }
}

/// One icon in the extra dock: an app, document or folder, a collection, a spacer, or the Trash.
final class DockTile: NSView {
    enum Kind { case file(URL), trash, spacer, group(name: String, paths: [String]) }
    static let dotSpace: CGFloat = 8
    let kind: Kind
    /// Position in the user's own list; nil for mirrored, running-only and Trash tiles.
    let entryIndex: Int?
    /// Part of the fixed section (own list or mirrored Dock), as opposed to running-only apps and the Trash.
    let pinned: Bool
    let running: Bool
    private let title: String
    private let icons: [NSImage]
    private var pressed = false
    static func width(of kind: Kind, size: CGFloat) -> CGFloat {
        if case .spacer = kind { return (size * 0.5).rounded() }
        return size
    }
    init(kind: Kind, entryIndex: Int?, pinned: Bool, running: Bool, size: CGFloat) {
        self.kind = kind; self.entryIndex = entryIndex; self.pinned = pinned; self.running = running
        switch kind {
        case .file(let url):
            icons = [NSWorkspace.shared.icon(forFile: url.path)]
            title = displayName(url.path)
        case .trash:
            icons = [NSImage(named: ExtraDock.trashIsFull() ? NSImage.trashFullName : NSImage.trashEmptyName) ?? NSWorkspace.shared.icon(forFile: ExtraDock.trashURL.path)]
            title = t("Trash", "Papperskorgen")
        case .spacer:
            icons = []; title = ""
        case .group(let name, let paths):
            icons = paths.prefix(4).map { NSWorkspace.shared.icon(forFile: $0) }
            title = name
        }
        super.init(frame: NSRect(x: 0, y: 0, width: DockTile.width(of: kind, size: size), height: size + DockTile.dotSpace))
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { nil }
    var screenFrame: NSRect? { window.map { $0.convertToScreen(convert(bounds, to: nil)) } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // activeAlways: the dock belongs to a background app, so the default tracking would never fire.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) {
        guard !title.isEmpty, let frame = screenFrame else { return }
        DockLabel.shared.show(title, above: frame)
    }
    override func mouseExited(with event: NSEvent) { DockLabel.shared.hide() }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { DockLabel.shared.hide() }
    }
    override func draw(_ dirtyRect: NSRect) {
        let side = bounds.height - DockTile.dotSpace
        let box = NSRect(x: 0, y: DockTile.dotSpace, width: side, height: side)
        let alpha: CGFloat = pressed ? 0.55 : 1
        switch kind {
        case .spacer: break
        case .group:
            // A plate with up to four small icons, like a folder of apps.
            let plate = box.insetBy(dx: side * 0.06, dy: side * 0.06)
            NSColor.labelColor.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: plate, xRadius: side * 0.2, yRadius: side * 0.2).fill()
            let cell = plate.width * 0.36, margin = (plate.width - 2 * cell) / 3
            for (i, icon) in icons.enumerated() {
                let x = plate.minX + margin + CGFloat(i % 2) * (cell + margin)
                let y = plate.maxY - margin - cell - CGFloat(i / 2) * (cell + margin)
                icon.draw(in: NSRect(x: x, y: y, width: cell, height: cell), from: .zero, operation: .sourceOver, fraction: alpha)
            }
        default:
            icons.first?.draw(in: box, from: .zero, operation: .sourceOver, fraction: alpha)
        }
        if running {
            NSColor.labelColor.withAlphaComponent(0.8).setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.width / 2 - 2, y: 1.5, width: 4, height: 4)).fill()
        }
    }
    override func mouseDown(with event: NSEvent) { pressed = true; needsDisplay = true }
    override func mouseUp(with event: NSEvent) {
        pressed = false; needsDisplay = true
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        switch kind {
        case .file(let url): GroupPopup.shared.close(); openItem(url)
        case .trash: GroupPopup.shared.close(); NSWorkspace.shared.open(ExtraDock.trashURL)
        case .spacer: break
        case .group(let name, let paths):
            DockLabel.shared.hide()
            if let index = entryIndex, let frame = screenFrame { GroupPopup.shared.toggle(index: index, name: name, paths: paths, anchor: frame) }
        }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard entryIndex != nil else { return nil }
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }
        switch kind {
        case .group:
            add(t("Add apps or documents…", "Lägg till appar eller dokument…"), #selector(addToGroup))
            add(t("Rename…", "Byt namn…"), #selector(renameGroup))
            add(t("Remove collection", "Ta bort samlingen"), #selector(removeEntry))
        case .spacer: add(t("Remove spacer", "Ta bort mellanrummet"), #selector(removeEntry))
        case .file: add(t("Remove from this dock", "Ta bort från den här dockan"), #selector(removeEntry))
        case .trash: return nil
        }
        return menu
    }
    @objc private func removeEntry() { if let i = entryIndex { ExtraDock.removeEntry(at: i) } }
    @objc private func renameGroup() { if let i = entryIndex { ExtraDock.renameGroup(at: i) } }
    @objc private func addToGroup() {
        guard let i = entryIndex else { return }
        let urls = chooseFiles()
        if !urls.isEmpty { ExtraDock.addFiles(urls, toGroupAt: i) }
    }
}

/// One item inside an open collection.
final class PopupCell: NSView {
    static let size = NSSize(width: 92, height: 86)
    private let path: String
    private let groupIndex: Int
    private let icon: NSImage
    init(path: String, groupIndex: Int) {
        self.path = path; self.groupIndex = groupIndex
        icon = NSWorkspace.shared.icon(forFile: path)
        super.init(frame: NSRect(origin: .zero, size: PopupCell.size))
        let name = NSTextField(labelWithString: displayName(path))
        name.font = .systemFont(ofSize: 11)
        name.alignment = .center
        name.lineBreakMode = .byTruncatingMiddle
        name.frame = NSRect(x: 2, y: 4, width: PopupCell.size.width - 4, height: 16)
        addSubview(name)
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        icon.draw(in: NSRect(x: (bounds.width - 52) / 2, y: 26, width: 52, height: 52), from: .zero, operation: .sourceOver, fraction: 1)
    }
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        GroupPopup.shared.close()
        openItem(URL(fileURLWithPath: path))
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let entry = NSMenuItem(title: t("Remove from collection", "Ta bort från samlingen"), action: #selector(remove), keyEquivalent: "")
        entry.target = self
        menu.addItem(entry)
        return menu
    }
    @objc private func remove() { ExtraDock.removeFromGroup(at: groupIndex, path: path) }
}

/// The panel that opens above a collection and shows what is in it.
final class GroupPopup {
    static let shared = GroupPopup()
    private var panel: NSPanel?
    private var monitors: [Any] = []
    private var shownIndex: Int?
    func toggle(index: Int, name: String, paths: [String], anchor: NSRect) {
        if shownIndex == index { close(); return }
        close()
        let columns = max(1, min(paths.count, 5)), rows = max(1, Int((Double(paths.count) / 5).rounded(.up)))
        let pad: CGFloat = 14, header: CGFloat = 26
        let width = max(CGFloat(columns) * PopupCell.size.width + 2 * pad, 240)
        let height = header + CGFloat(rows) * PopupCell.size.height + 2 * pad - (paths.isEmpty ? 30 : 0)
        let back = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        back.material = .popover; back.blendingMode = .behindWindow; back.state = .active
        back.wantsLayer = true
        back.layer?.cornerRadius = 16
        back.layer?.cornerCurve = .continuous
        back.layer?.masksToBounds = true
        back.layer?.borderWidth = 1
        back.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        let title = NSTextField(labelWithString: name)
        title.font = .boldSystemFont(ofSize: 13)
        title.alignment = .center
        title.frame = NSRect(x: pad, y: height - pad - 18, width: width - 2 * pad, height: 18)
        back.addSubview(title)
        if paths.isEmpty {
            let hint = NSTextField(labelWithString: t("Drop apps or documents on the collection", "Släpp appar eller dokument på samlingen"))
            hint.font = .systemFont(ofSize: 11)
            hint.textColor = .secondaryLabelColor
            hint.alignment = .center
            hint.frame = NSRect(x: pad, y: pad + 6, width: width - 2 * pad, height: 16)
            back.addSubview(hint)
        }
        let left = (width - CGFloat(columns) * PopupCell.size.width) / 2
        for (i, path) in paths.enumerated() {
            let cell = PopupCell(path: path, groupIndex: index)
            cell.setFrameOrigin(NSPoint(x: left + CGFloat(i % 5) * PopupCell.size.width,
                                        y: height - pad - header - CGFloat(i / 5 + 1) * PopupCell.size.height))
            back.addSubview(cell)
        }
        var origin = NSPoint(x: anchor.midX - width / 2, y: anchor.maxY + 12)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) {
            origin.x = min(max(origin.x, screen.frame.minX + 6), screen.frame.maxX - width - 6)
        }
        let panel = NSPanel(contentRect: NSRect(origin: origin, size: back.frame.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 2)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.contentView = back
        panel.orderFrontRegardless()
        self.panel = panel
        shownIndex = index
        // A click anywhere else closes it. Clicks on the dock itself are left to the tiles.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in self?.close() }) { monitors.append(global) }
    }
    func close() {
        panel?.orderOut(nil)
        panel = nil
        shownIndex = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }
}

/// The dock bar. Files dropped on it are added to the user's own list, or to the collection under the pointer.
final class DockBar: NSVisualEffectView {
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        let tiles = subviews.compactMap { $0 as? DockTile }
        if let hit = tiles.first(where: { $0.frame.contains(point) }), case .group = hit.kind, let index = hit.entryIndex {
            DispatchQueue.main.async { ExtraDock.addFiles(urls, toGroupAt: index) }
            return true
        }
        let fixed = tiles.filter(\.pinned)
        let position = fixed.filter { $0.frame.midX < point.x }.count
        let before = position < fixed.count ? fixed[position].entryIndex : nil
        DispatchQueue.main.async { ExtraDock.insertFiles(urls, before: before, position: position) }
        return true
    }
}

/// A plain copy of the Dock on every screen the real Dock is not on: the real Dock's apps or the
/// user's own list (apps, documents, folders, collections, spacers), plus whatever else is running,
/// and the Trash. Click to open or switch. No magnification or badges.
final class ExtraDock {
    private var panels: [NSPanel] = []
    private var observers: [NSObjectProtocol] = []
    private var shown = ""
    private(set) var enabled = false
    static weak var active: ExtraDock?
    static var onChange: (() -> Void)?
    private var trashWasFull = false
    private var ticks = 0
    init() { ExtraDock.active = self }

    static let trashURL = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory() + "/.Trash")
    /// false when the Trash is empty or macOS does not let the app look inside it.
    static func trashIsFull() -> Bool {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: trashURL.path)) ?? []
        return items.contains { $0 != ".DS_Store" }
    }

    // MARK: Settings

    /// false: mirror the real Dock. true: show the user's own list.
    static var usesCustomItems: Bool {
        get { UserDefaults.standard.bool(forKey: "extraDockCustom") }
        set { UserDefaults.standard.set(newValue, forKey: "extraDockCustom"); active?.rebuild() }
    }
    /// Space between icons, in points.
    static var gap: CGFloat {
        get { UserDefaults.standard.object(forKey: "extraDockGap") == nil ? 4 : CGFloat(UserDefaults.standard.double(forKey: "extraDockGap")) }
        set { UserDefaults.standard.set(Double(newValue), forKey: "extraDockGap"); active?.rebuild() }
    }
    static func entries() -> [DockEntry] {
        if let stored = UserDefaults.standard.array(forKey: "extraDockEntries") as? [[String: Any]] { return stored.compactMap(DockEntry.init(plist:)) }
        // Lists saved by the first version were plain paths.
        return (UserDefaults.standard.stringArray(forKey: "extraDockItems") ?? []).map { .file($0) }
    }
    static func setEntries(_ list: [DockEntry]) {
        UserDefaults.standard.set(list.map(\.plist), forKey: "extraDockEntries")
        active?.rebuild()
    }
    /// Switches to the user's own list, starting it as a copy of the real Dock when it is empty.
    static func useOwnList() {
        if entries().isEmpty { UserDefaults.standard.set(mirrored().map { DockEntry.file($0.path).plist }, forKey: "extraDockEntries") }
        if !usesCustomItems { usesCustomItems = true }
    }
    static func append(_ entry: DockEntry) { useOwnList(); setEntries(entries() + [entry]) }
    static func removeEntry(at index: Int) {
        var list = entries()
        guard list.indices.contains(index) else { return }
        list.remove(at: index)
        setEntries(list)
    }
    static func renameGroup(at index: Int) {
        var list = entries()
        guard list.indices.contains(index), case .group(let name, let paths) = list[index],
              let new = promptText(t("Name of the collection", "Samlingens namn"), initial: name) else { return }
        list[index] = .group(name: new, paths: paths)
        setEntries(list)
    }
    static func addFiles(_ urls: [URL], toGroupAt index: Int) {
        var list = entries()
        guard list.indices.contains(index), case .group(let name, var paths) = list[index] else { return }
        for path in urls.map(\.path) where !paths.contains(path) { paths.append(path) }
        list[index] = .group(name: name, paths: paths)
        setEntries(list)
    }
    static func removeFromGroup(at index: Int, path: String) {
        var list = entries()
        guard list.indices.contains(index), case .group(let name, let paths) = list[index] else { return }
        list[index] = .group(name: name, paths: paths.filter { $0 != path })
        setEntries(list)
    }
    /// `before` is the entry to insert in front of when the own list is already showing; `position`
    /// is the same place counted in icons, used when the list has just been copied from the real Dock.
    static func insertFiles(_ urls: [URL], before: Int?, position: Int) {
        let wasOwn = usesCustomItems
        useOwnList()
        var list = entries()
        let present = Set(list.compactMap { entry -> String? in if case .file(let path) = entry { return path } else { return nil } })
        var seen = Set<String>()
        let new = urls.map(\.path).filter { !present.contains($0) && seen.insert($0).inserted }
        let at = min(wasOwn ? (before ?? list.count) : position, list.count)
        list.insert(contentsOf: new.map { .file($0) }, at: at)
        setEntries(list)
    }

    // MARK: Lifecycle

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0); DistributedNotificationCenter.default().removeObserver($0); NotificationCenter.default.removeObserver($0) }
        observers = []
        if on {
            let rebuild: (Notification) -> Void = { [weak self] _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.rebuild() } }
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
                observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: rebuild))
            }
            observers.append(DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.dock.prefchanged"), object: nil, queue: .main, using: rebuild))
            observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: rebuild))
        }
        rebuild()
    }

    /// Screens without the real Dock. The Dock reserves space on the screen it is on; when it is
    /// hidden nothing shows where it lives, so the primary screen is assumed.
    private func targets() -> [NSScreen] {
        let screens = NSScreen.screens
        guard enabled, screens.count > 1 else { return [] }
        let withDock = screens.filter { s in
            s.visibleFrame.minY - s.frame.minY > 10 || s.visibleFrame.minX - s.frame.minX > 10 || s.frame.maxX - s.visibleFrame.maxX > 10
        }
        let real = withDock.isEmpty ? [screens[0]] : withDock
        return screens.filter { s in !real.contains { $0 === s } }
    }
    /// Called twice a second: follow the real Dock when it moves to another screen.
    func tick() {
        guard enabled else { return }
        let now = targets().map { NSStringFromRect($0.frame) }.joined()
        ticks += 1
        let trashChanged = ticks % 6 == 0 && !panels.isEmpty && ExtraDock.trashIsFull() != trashWasFull
        if now != shown || trashChanged { rebuild() }
    }

    // MARK: Contents

    static func key(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
    /// The real Dock's apps, Finder first.
    static func mirrored() -> [URL] {
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        let stored = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] ?? []
        var apps = [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")]
        for entry in stored {
            guard let tile = entry["tile-data"] as? [String: Any], let file = tile["file-data"] as? [String: Any],
                  let text = file["_CFURLString"] as? String,
                  let url = text.hasPrefix("file:") ? URL(string: text) : URL(fileURLWithPath: text),
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            apps.append(url)
        }
        return apps
    }
    struct Slot { let kind: DockTile.Kind; let entryIndex: Int?; let pinned: Bool; let running: Bool; let dividerBefore: Bool }
    static func slots() -> [Slot] {
        let live = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)
        let running = Set(live.map(key))
        var result: [Slot] = []
        var known = Set<String>()
        func file(_ url: URL, _ index: Int?) {
            known.insert(key(url))
            result.append(Slot(kind: .file(url), entryIndex: index, pinned: true, running: running.contains(key(url)), dividerBefore: false))
        }
        if usesCustomItems {
            for (index, entry) in entries().enumerated() {
                switch entry {
                case .file(let path): if FileManager.default.fileExists(atPath: path) { file(URL(fileURLWithPath: path), index) }
                case .spacer: result.append(Slot(kind: .spacer, entryIndex: index, pinned: true, running: false, dividerBefore: false))
                case .group(let name, let paths):
                    let present = paths.filter { FileManager.default.fileExists(atPath: $0) }
                    result.append(Slot(kind: .group(name: name, paths: present), entryIndex: index, pinned: true, running: false, dividerBefore: false))
                }
            }
        } else {
            mirrored().forEach { file($0, nil) }
        }
        var first = true
        for url in live where known.insert(key(url)).inserted {
            result.append(Slot(kind: .file(url), entryIndex: nil, pinned: false, running: true, dividerBefore: first))
            first = false
        }
        result.append(Slot(kind: .trash, entryIndex: nil, pinned: false, running: false, dividerBefore: true))
        return result
    }
    static func tileSize() -> CGFloat {
        let stored = (CFPreferencesCopyAppValue("tilesize" as CFString, "com.apple.dock" as CFString) as? NSNumber)?.doubleValue ?? 48
        return CGFloat(min(max(stored, 28), 96))
    }
    /// The dock bar itself, sized to its contents and no wider than `maxWidth`.
    static func makeBar(maxWidth: CGFloat) -> DockBar {
        let all = slots()
        let pad: CGFloat = 8, gap = ExtraDock.gap, dividerWidth: CGFloat = 13
        let units = all.reduce(CGFloat(0)) { $0 + DockTile.width(of: $1.kind, size: 100) / 100 }
        let fixed = 2 * pad + gap * CGFloat(all.count - 1) + dividerWidth * CGFloat(all.filter(\.dividerBefore).count)
        let size = max(min(tileSize(), ((maxWidth - fixed) / max(units, 1)).rounded(.down)), 16)
        let height = size + DockTile.dotSpace + 10
        let bar = DockBar(frame: NSRect(x: 0, y: 0, width: 10, height: height))
        bar.material = .popover; bar.blendingMode = .behindWindow; bar.state = .active
        bar.wantsLayer = true
        bar.layer?.cornerRadius = height * 0.3
        bar.layer?.cornerCurve = .continuous
        bar.layer?.masksToBounds = true
        bar.layer?.borderWidth = 1
        bar.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        bar.registerForDraggedTypes([.fileURL])
        var x = pad
        for slot in all {
            if slot.dividerBefore {
                let line = NSView(frame: NSRect(x: x + 4, y: DockTile.dotSpace + 4 + size * 0.1, width: 1, height: size * 0.8))
                line.wantsLayer = true
                line.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.25).cgColor
                bar.addSubview(line)
                x += dividerWidth
            }
            let tile = DockTile(kind: slot.kind, entryIndex: slot.entryIndex, pinned: slot.pinned, running: slot.running, size: size)
            tile.setFrameOrigin(NSPoint(x: x, y: 4))
            bar.addSubview(tile)
            x += tile.frame.width + gap
        }
        bar.setFrameSize(NSSize(width: x - gap + pad, height: height))
        return bar
    }

    func rebuild() {
        GroupPopup.shared.close()
        DockLabel.shared.hide()
        panels.forEach { $0.orderOut(nil) }
        panels = []
        let screens = targets()
        shown = screens.map { NSStringFromRect($0.frame) }.joined()
        trashWasFull = ExtraDock.trashIsFull()
        DebugLog.shared.write("extra dock enabled=\(enabled) screens=\(NSScreen.screens.count) shownOn=\(screens.count) custom=\(ExtraDock.usesCustomItems)")
        for screen in screens {
            let bar = ExtraDock.makeBar(maxWidth: screen.frame.width - 24)
            let origin = NSPoint(x: screen.frame.midX - bar.frame.width / 2, y: screen.frame.minY + 6)
            let panel = NSPanel(contentRect: NSRect(origin: origin, size: bar.frame.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            panel.contentView = bar
            panel.orderFrontRegardless()
            panels.append(panel)
        }
        ExtraDock.onChange?()
    }
}

final class Controller: NSObject, NSApplicationDelegate {
    let brightness = Brightness()
    let keepAwake = KeepAwake()
    let fakeLock = FakeLock()
    let intruderCam = IntruderCam()
    let extraDock = ExtraDock()
    var dockItem: NSMenuItem!
    var dockMirrorItem: NSMenuItem!
    var dockCustomItem: NSMenuItem!
    var dockGapItems: [(NSMenuItem, CGFloat)] = []
    var lockStartedKeepAwake = false
    var awakeItem: NSMenuItem!
    var item: NSStatusItem!
    var timer: Timer?
    var saved: (UInt32, Float)?
    var prepared: (id: UInt32, value: Float, time: TimeInterval)?
    var manualPreparation = false
    var restorePending = false
    var dimRequest: DispatchWorkItem?
    var enabled = true
    var previousIdle: Double = 0
    var waitForActivity = false
    let delay = 300.0
    let dimLevel: Float = 0.05
    let idleTitle = t("5 minutes idle → 5% brightness", "5 minuter inaktiv → 5 % ljusstyrka")
    var status: NSMenuItem!
    var toggle: NSMenuItem!
    var debugItem: NSMenuItem!
    var lastSample = Date.distantPast
    var lastTick = Date()
    // While fake-locked only physical input counts, so agent activity does not undo the dim.
    func idle() -> Double { CGEventSource.secondsSinceLastEventType(fakeLock.isLocked ? .hidSystemState : .combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!) }
    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateIcon()

        let menu = NSMenu()
        func add(_ title: String, _ symbol: String, _ action: Selector?) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(entry)
            return entry
        }
        status = NSMenuItem(title: idleTitle, action: nil, keyEquivalent: "")
        menu.addItem(status)
        menu.addItem(.separator())
        toggle = add(t("Dim automatically", "Dimma automatiskt"), "sun.min", #selector(toggleEnabled))
        toggle.state = .on
        awakeItem = add(t("Keep Mac awake", "Håll datorn vaken"), "cup.and.saucer", #selector(toggleKeepAwake))
        _ = add(t("Dim now", "Dimma nu"), "moon", #selector(dimNow))
        _ = add(t("Restore brightness", "Återställ ljusstyrka"), "sun.max", #selector(restoreNow))
        menu.addItem(.separator())
        _ = add(t("Lock screen (decoy)", "Lås skärmen (skenlås)"), "lock", #selector(lockScreen))
        _ = add(t("Set unlock code…", "Ställ in upplåsningskod…"), "key", #selector(chooseCode))
        _ = add(t("Show wrong-code clips", "Visa filmer från fel kod"), "video", #selector(openClips))
        menu.addItem(.separator())
        dockItem = add(t("Dock on other screens", "Docka på övriga skärmar"), "dock.rectangle", #selector(toggleDock))
        extraDock.setEnabled(UserDefaults.standard.bool(forKey: "extraDock"))
        let contents = add(t("Dock contents", "Dockans innehåll"), "square.grid.2x2", nil)
        let choices = NSMenu()
        func choice(_ title: String, _ action: Selector) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self; choices.addItem(entry)
            return entry
        }
        dockMirrorItem = choice(t("Same as the Dock", "Samma som Dockan"), #selector(dockMirror))
        dockCustomItem = choice(t("My own selection", "Eget urval"), #selector(dockCustom))
        choices.addItem(.separator())
        _ = choice(t("Add apps or documents…", "Lägg till appar eller dokument…"), #selector(dockAdd))
        _ = choice(t("New collection…", "Ny samling…"), #selector(dockNewGroup))
        _ = choice(t("Add spacer", "Lägg till mellanrum"), #selector(dockAddSpacer))
        _ = choice(t("Clear my selection", "Töm eget urval"), #selector(dockClear))
        choices.addItem(.separator())
        let spacing = NSMenuItem(title: t("Icon spacing", "Avstånd mellan ikoner"), action: nil, keyEquivalent: "")
        let gaps = NSMenu()
        for (title, value) in [(t("Tight", "Tätt"), CGFloat(0)), (t("Normal", "Normalt"), 4), (t("Wide", "Luftigt"), 10), (t("Extra wide", "Extra luftigt"), 18)] {
            let entry = NSMenuItem(title: title, action: #selector(dockGap(_:)), keyEquivalent: "")
            entry.target = self; entry.tag = Int(value); gaps.addItem(entry)
            dockGapItems.append((entry, value))
        }
        spacing.submenu = gaps
        choices.addItem(spacing)
        ExtraDock.onChange = { [weak self] in self?.updateDockMenu() }
        contents.submenu = choices
        updateDockMenu()
        menu.addItem(.separator())
        debugItem = add(t("Debug logging", "Debugloggning"), "ladybug", #selector(toggleDebug))
        debugItem.state = DebugLog.shared.enabled ? .on : .off
        _ = add(t("Open debug log", "Öppna debugloggen"), "doc.text", #selector(openLog))
        _ = add(t("Capture debug snapshot", "Spara debugögonblick"), "camera.viewfinder", #selector(snapshot))
        menu.addItem(.separator())
        _ = add(t("Quit IdleDimmer", "Avsluta IdleDimmer"), "power", #selector(quit))
        keepAwake.onChange = { [weak self] in
            guard let self else { return }
            self.awakeItem.state = self.keepAwake.isRunning ? .on : .off
            self.updateIcon()
        }
        fakeLock.onWrongCode = { [weak self] in self?.intruderCam.record() }
        fakeLock.onUnlock = { [weak self] attempts in
            guard let self else { return }
            // Deferred: this runs inside the input filter callback.
            if !attempts.isEmpty { DispatchQueue.main.async { self.reportAttempts(attempts) } }
            if self.lockStartedKeepAwake { self.keepAwake.stop() }
            self.lockStartedKeepAwake = false
            self.previousIdle = self.idle()
        }
        item.menu = menu
        DebugLog.shared.write("launch build=2026-12-01-dock-collections pid=\(ProcessInfo.processInfo.processIdentifier)")
        previousIdle = idle()
        // Starting the utility never immediately dims a long-idle desktop.
        waitForActivity = previousIdle >= delay
        let pollingTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        timer = pollingTimer
        RunLoop.main.add(pollingTimer, forMode: .common)
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke), name: name, object: nil)
        }
        if brightness.builtIn().flatMap({ brightness.read($0) }) == nil {
            status.title = t("Built-in display brightness unavailable", "Den inbyggda skärmens ljusstyrka går inte att styra")
        }
    }
    func tick() {
        let gap = Date().timeIntervalSince(lastTick); lastTick = Date()
        if gap > 2 { DebugLog.shared.write("timer gap seconds=\(gap)") }
        if DebugLog.shared.enabled && Date().timeIntervalSince(lastSample) >= 5 { snapshot() }
        fakeLock.updateClock()
        fakeLock.watchdog()
        extraDock.tick()
        if restorePending { restore() }
        let now = idle()
        guard now.isFinite, now >= 0 else { return }
        let activity = now < previousIdle || now < 0.6
        previousIdle = now
        if activity {
            if !manualPreparation {
                if prepared != nil { DebugLog.shared.write("automatic preparation cancelled by activity") }
                prepared = nil
            }
            waitForActivity = false
            if saved != nil { DebugLog.shared.write("activity detected idle=\(now)"); restore() }
        }
        if let sample = prepared, ProcessInfo.processInfo.systemUptime - sample.time >= 2 {
            applyDim()
        } else if enabled && !waitForActivity && saved == nil && prepared == nil && now >= delay - 2 { dim() }
    }
    func dim() {
        guard saved == nil, prepared == nil, let id = brightness.builtIn(), let value = brightness.read(id) else { return }
        guard value > dimLevel else { waitForActivity = true; return }
        prepared = (id, value, ProcessInfo.processInfo.systemUptime)
        DebugLog.shared.write("pre-dim fixed target display=\(id) brightness=\(value); waiting 2 seconds")
    }
    func applyDim() {
        guard saved == nil, let sample = prepared else { return }
        prepared = nil
        manualPreparation = false
        guard brightness.builtIn() == sample.id else { return }
        saved = (sample.id, sample.value)
        if !brightness.write(sample.id, dimLevel) {
            // A failed call may still have changed the screen; retain the target.
            restorePending = true
            status.title = t("Dim failed — restoring saved brightness", "Dimning misslyckades — återställer ljusstyrkan")
            return
        }
        DebugLog.shared.write("dim applied; fixed restore target=\(sample.value)")
        status.title = t("Dimmed — move mouse or press a key", "Dimmad — rör musen eller tryck på en tangent")
    }
    func restore() {
        guard let (id, value) = saved else { restorePending = false; return }
        restorePending = true
        DebugLog.shared.write("restore fixed target display=\(id) target=\(value)")
        let wrote = brightness.write(id, value)
        let actual = brightness.read(id)
        if wrote, let actual, abs(actual - value) <= 0.01 {
            saved = nil
            restorePending = false
        }
        DebugLog.shared.write("restore verified=\(!restorePending) readback=\(String(describing: actual))")
        status.title = restorePending ? t("Restoring brightness — retry pending", "Återställer ljusstyrkan — försöker igen") : idleTitle
    }
    @objc func dimNow() {
        dimRequest?.cancel()
        let request = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.previousIdle = self.idle()
            self.prepared = nil
            self.dim()
            self.manualPreparation = self.prepared != nil
            DebugLog.shared.write("manual dim preparation=\(self.manualPreparation)")
        }
        dimRequest = request
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: request)
    }
    @objc func restoreNow() {
        dimRequest?.cancel()
        prepared = nil
        manualPreparation = false
        restore(); waitForActivity = true
    }
    @objc func woke() { DebugLog.shared.write("wake notification"); restoreNow() }
    @objc func toggleDebug() {
        DebugLog.shared.enabled.toggle()
        UserDefaults.standard.set(DebugLog.shared.enabled, forKey: "debugLogging")
        debugItem.state = DebugLog.shared.enabled ? .on : .off
        DebugLog.shared.write("debug enabled"); snapshot()
    }
    @objc func openLog() {
        if !DebugLog.shared.enabled { toggleDebug() }
        snapshot(); NSWorkspace.shared.open(DebugLog.shared.url)
    }
    @objc func snapshot() {
        guard DebugLog.shared.enabled else { return }
        lastSample = Date()
        let id = brightness.builtIn()
        DebugLog.shared.write("snapshot idle=\(idle()) enabled=\(enabled) keepAwake=\(keepAwake.isRunning) wait=\(waitForActivity) pending=\(restorePending) saved=\(String(describing: saved)) display=\(String(describing: id)) brightness=\(String(describing: id.flatMap { brightness.read($0) }))")
    }
    @objc func toggleKeepAwake() {
        if keepAwake.isRunning { keepAwake.stop() }
        else {
            do { try keepAwake.start() }
            catch {
                DebugLog.shared.write("caffeinate launch failed: \(error)")
                let alert = NSAlert()
                alert.messageText = t("Could not keep the Mac awake", "Kunde inte hålla datorn vaken")
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }
    /// Asks for a new unlock code; returns true when one was saved.
    @discardableResult @objc func chooseCode() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = t("Unlock code for the decoy lock", "Upplåsningskod för skenlåset")
        alert.informativeText = t("Type the code and press Return on the locked screen to unlock. At least 4 characters.", "Skriv koden och tryck Retur på den låsta skärmen för att låsa upp. Minst 4 tecken.")
        let input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = input
        alert.addButton(withTitle: t("Save", "Spara")); alert.addButton(withTitle: t("Cancel", "Avbryt"))
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        guard input.stringValue.count >= 4 else { return chooseCode() }
        fakeLock.setCode(input.stringValue)
        return true
    }
    func reportAttempts(_ attempts: [Date]) {
        let time = DateFormatter(); time.dateFormat = "HH:mm:ss"
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = attempts.count == 1 ? t("1 wrong-code attempt while the screen was locked", "1 försök med fel kod medan skärmen var låst") : t("\(attempts.count) wrong-code attempts while the screen was locked", "\(attempts.count) försök med fel kod medan skärmen var låst")
        alert.informativeText = t("Times: ", "Tidpunkter: ") + attempts.prefix(20).map { time.string(from: $0) }.joined(separator: ", ") + (attempts.count > 20 ? " …" : "") + "\n\n" + t("The clips are in", "Filmerna ligger i") + " \(IntruderCam.folder.path)."
        alert.addButton(withTitle: t("Show clips", "Visa filmer")); alert.addButton(withTitle: "OK")
        if alert.runModal() == .alertFirstButtonReturn { openClips() }
    }
    func updateDockMenu() {
        dockItem.state = extraDock.enabled ? .on : .off
        dockMirrorItem.state = ExtraDock.usesCustomItems ? .off : .on
        dockCustomItem.state = ExtraDock.usesCustomItems ? .on : .off
        for (entry, value) in dockGapItems { entry.state = ExtraDock.gap == value ? .on : .off }
    }
    @objc func toggleDock() {
        extraDock.setEnabled(!extraDock.enabled)
        UserDefaults.standard.set(extraDock.enabled, forKey: "extraDock")
        updateDockMenu()
    }
    @objc func dockMirror() { ExtraDock.usesCustomItems = false; updateDockMenu() }
    @objc func dockCustom() { ExtraDock.useOwnList(); updateDockMenu() }
    @objc func dockAdd() {
        let urls = chooseFiles()
        guard !urls.isEmpty else { return }
        ExtraDock.insertFiles(urls, before: nil, position: Int.max)
    }
    @objc func dockNewGroup() {
        guard let name = promptText(t("Name of the collection", "Samlingens namn")) else { return }
        ExtraDock.append(.group(name: name, paths: []))
    }
    @objc func dockAddSpacer() { ExtraDock.append(.spacer) }
    @objc func dockClear() {
        UserDefaults.standard.removeObject(forKey: "extraDockItems")
        ExtraDock.usesCustomItems = false
        ExtraDock.setEntries([])
    }
    @objc func dockGap(_ sender: NSMenuItem) { ExtraDock.gap = CGFloat(sender.tag) }
    @objc func openClips() {
        try? FileManager.default.createDirectory(at: IntruderCam.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(IntruderCam.folder)
    }
    @objc func lockScreen() {
        guard fakeLock.hasCode || chooseCode() else { return }
        IntruderCam.requestAccess()   // ask now, not from under the lock screen
        guard fakeLock.lock() else {
            // Shows the system prompt that deep-links to the Accessibility pane.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = t("The decoy lock needs Accessibility permission", "Skenlåset behöver behörigheten Hjälpmedel")
            alert.informativeText = t("Without it, physical key presses and clicks cannot be blocked. Allow IdleDimmer under System Settings → Privacy & Security → Accessibility, then choose Lock screen again.", "Utan den kan fysiska tangent- och mustryck inte stoppas. Tillåt IdleDimmer under Systeminställningar → Integritet och säkerhet → Hjälpmedel och välj sedan Lås skärmen igen.")
            alert.runModal()
            return
        }
        // Sleep would trigger the real lock and stop the agents.
        if !keepAwake.isRunning {
            do { try keepAwake.start(); lockStartedKeepAwake = true }
            catch { DebugLog.shared.write("caffeinate launch failed during fake lock: \(error)") }
        }
        previousIdle = idle()
    }
    func updateIcon() {
        item.button?.attributedTitle = NSAttributedString(string: "◐", attributes: [
            .foregroundColor: keepAwake.isRunning ? NSColor.systemOrange : (enabled ? NSColor.systemGreen : NSColor.white),
            .font: NSFont.systemFont(ofSize: 17)
        ])
        let on = t("on", "på"), off = t("off", "av")
        item.button?.toolTip = "IdleDimmer — " + t("dimming", "dimning") + ": \(enabled ? on : off), " + t("keep awake", "håll vaken") + ": \(keepAwake.isRunning ? on : off)"
    }
    @objc func toggleEnabled() {
        enabled.toggle(); toggle.state = enabled ? .on : .off
        updateIcon()
        if !enabled { restoreNow() }
    }
    @objc func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) { timer?.invalidate(); fakeLock.unlock(); keepAwake.stop(); restore() }
}

if let flag = CommandLine.arguments.firstIndex(of: "--dock-snapshot"), CommandLine.arguments.count > flag + 1 {
    // Draws the extra dock's contents to a PNG (without the blur) to check layout.
    _ = NSApplication.shared
    let bar = ExtraDock.makeBar(maxWidth: 1800)
    let host = NSView(frame: bar.frame.insetBy(dx: -12, dy: -12))
    host.wantsLayer = true
    host.layer?.backgroundColor = NSColor(white: 0.25, alpha: 1).cgColor
    bar.setFrameOrigin(NSPoint(x: 12, y: 12)); host.addSubview(bar)
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
    print("slots=\(ExtraDock.slots().count) tile=\(ExtraDock.tileSize()) gap=\(ExtraDock.gap) size=\(bar.frame.size)")
} else if let flag = CommandLine.arguments.firstIndex(of: "--camera-test") {
    // Records a short clip exactly as a wrong code would, then prints the file path.
    let seconds = CommandLine.arguments.dropFirst(flag + 1).first.flatMap(Double.init) ?? 3
    print("camera authorization=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue) (3 = allowed)")
    let cam = IntruderCam()
    cam.record(seconds: seconds) { url in print(url?.path ?? "No clip recorded"); exit(url == nil ? 1 : 0) }
    RunLoop.main.run(until: Date().addingTimeInterval(seconds + 10)); print("Timed out"); exit(1)
} else if CommandLine.arguments.contains("--probe") {
    let b = Brightness()
    guard let id = b.builtIn(), let value = b.read(id), b.set != nil else {
        print("Built-in brightness control unavailable"); exit(1)
    }
    print("Built-in display \(id); brightness \(value); idle \(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!)) seconds")
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = Controller()
    app.delegate = controller
    app.run()
}
