import Cocoa
import CoreGraphics

// DeskPad-derived display owner. Fuzzy supplies a private command/status directory.
final class DisplayHelper: NSObject, NSApplicationDelegate {
    let directory: URL
    let parent: pid_t
    let physical: NSScreen
    let width: Int
    let gameHeight: Int
    var display: CGVirtualDisplay?
    var stream: CGDisplayStream?
    var preview: NSWindow?
    var timer: Timer?
    var height = 0
    var titleHeight: CGFloat
    var crop = CGRect.zero
    var lastCommand = ""
    var error = ""
    var windowID: CGWindowID = 0
    var windowPID: pid_t = 0
    var previous: (CGPoint, CGSize, Bool)?
    var showPreview = true
    var ready = false
    var settlingUntil = Date.distantPast
    var coveredSince: Date?
    var coverError = ""

    init(directory: URL, parent: pid_t, width: Int, height: Int) {
        self.directory = directory
        self.parent = parent
        self.width = width
        self.gameHeight = height
        // NSScreen.main follows the focused Roblox window onto a virtual display.
        let primaryID = CGMainDisplayID()
        physical = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == primaryID
        }!
        let frame = NSWindow.frameRect(forContentRect: CGRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable, .miniaturizable, .resizable])
        titleHeight = frame.height - CGFloat(height)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do { try createDisplay() } catch { self.error = error.localizedDescription }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    func fail(_ message: String) -> NSError { NSError(domain: "FuzzyDisplay", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }
    func set(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) throws {
        guard AXUIElementSetAttributeValue(element, attribute as CFString, value) == .success else { throw fail("Cannot set Roblox \(attribute). Check Accessibility permission.") }
    }
    func screen() -> NSScreen? {
        guard let id = display?.displayID else { return nil }
        return NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
    }
    func createDisplay() throws {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.setDispatchQueue(.main)
        descriptor.name = "Fuzzy Display"
        descriptor.vendorID = 0x4675
        descriptor.productID = 0x7A79
        descriptor.serialNum = 1
        descriptor.maxPixelsWide = UInt32(width)
        descriptor.maxPixelsHigh = 4096
        // Same physical pixel density (about 96 DPI) for every game-area size.
        descriptor.sizeInMillimeters = CGSize(width: 508.0 * Double(width) / 1920, height: 286.0 * Double(gameHeight) / 1080)
        guard let created = CGVirtualDisplay(descriptor: descriptor) else { throw fail("macOS could not create Fuzzy Display.") }
        display = created
        let insets = physical.frame.height - physical.visibleFrame.height
        try configure(height: Int(ceil(CGFloat(gameHeight) + titleHeight + insets)))
        try useSRGBProfile(created.displayID)
    }
    // Gives the display the "sRGB IEC61966-2.1" profile (Internet & Web preset).
    func useSRGBProfile(_ id: CGDirectDisplayID) throws {
        let profile = URL(fileURLWithPath: "/System/Library/ColorSync/Profiles/sRGB Profile.icc")
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { throw fail("Cannot identify Fuzzy Display for color setup.") }
        let profiles = [kColorSyncDeviceDefaultProfileID.takeUnretainedValue(): profile] as CFDictionary
        guard ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass.takeUnretainedValue(), uuid, profiles) else { throw fail("Cannot set the sRGB color profile on Fuzzy Display.") }
    }
    func configure(height: Int) throws {
        guard let display = display, height >= gameHeight, height <= 4096 else { throw fail("Invalid display geometry.") }
        stream?.stop()
        stream = nil
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: 60)]
        guard display.apply(settings) else { throw fail("macOS rejected the non-Retina display mode.") }
        self.height = height
        settlingUntil = Date().addingTimeInterval(1)
        ready = false
    }
    func validateDisplay() throws {
        guard let display = display, CGDisplayIsActive(display.displayID) != 0,
              let mode = CGDisplayCopyDisplayMode(display.displayID),
              mode.width == width, mode.height == height,
              mode.pixelWidth == width, mode.pixelHeight == height,
              let screen = screen(), screen.backingScaleFactor == 1 else {
            throw fail("Fuzzy Display is unavailable or is not running at 1x scale.")
        }
    }
    func window() throws -> (NSRunningApplication, AXUIElement)? {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "com.roblox.RobloxPlayer" }
        guard apps.count <= 1 else { throw fail("Virtual display mode supports one Roblox client. Close the extra clients.") }
        guard let app = apps.first else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard let raw = value(ax, kAXMainWindowAttribute) else { return nil }
        return (app, unsafeBitCast(raw, to: AXUIElement.self))
    }
    func frame(_ window: AXUIElement) throws -> (CGPoint, CGSize) {
        guard let p = value(window, kAXPositionAttribute), let s = value(window, kAXSizeAttribute) else { throw fail("Cannot read the Roblox window. Check Accessibility permission.") }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &point), AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &size) else { throw fail("Cannot read Roblox window geometry.") }
        return (point, size)
    }
    func prepare() throws {
        if Date() < settlingUntil { return }
        try validateDisplay()
        guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) else { throw fail("Enable Accessibility permission for Fuzzy Display, then start the macro again.") }
        guard let (app, ax) = try window() else { ready = false; windowID = 0; windowPID = 0; return }
        let pid = app.processIdentifier
        windowPID = pid
        if previous == nil {
            let (point, size) = try frame(ax)
            previous = (point, size, (value(ax, "AXFullScreen") as? Bool) == true)
        }
        if (value(ax, "AXFullScreen") as? Bool) == true {
            try set(ax, "AXFullScreen", kCFBooleanFalse)
            ready = false
            settlingUntil = Date().addingTimeInterval(1)
            return // Wait for the Space transition before moving the window.
        }
        guard let rawClose = value(ax, kAXCloseButtonAttribute) else { throw fail("Roblox does not expose its native title bar.") }
        let close = unsafeBitCast(rawClose, to: AXUIElement.self)
        let (windowPoint, _) = try frame(ax)
        let (closePoint, closeSize) = try frame(close)
        let measuredTitleHeight = 2 * (closePoint.y + closeSize.height / 2 - windowPoint.y)
        guard measuredTitleHeight > 0, measuredTitleHeight < 200 else { throw fail("Cannot measure Roblox's native title bar.") }
        titleHeight = measuredTitleHeight
        guard let targetScreen = screen() else { throw fail("Virtual screen disappeared.") }
        let insets = targetScreen.frame.height - targetScreen.visibleFrame.height
        let requiredHeight = Int(ceil(CGFloat(gameHeight) + titleHeight + insets))
        if height != requiredHeight { try configure(height: requiredHeight); return }
        let bounds = CGDisplayBounds(display!.displayID)
        let topInset = targetScreen.frame.maxY - targetScreen.visibleFrame.maxY
        crop = CGRect(x: bounds.minX, y: bounds.minY + topInset + titleHeight, width: CGFloat(width), height: CGFloat(gameHeight))
        var point = CGPoint(x: crop.minX, y: crop.minY - titleHeight)
        var size = CGSize(width: CGFloat(width), height: CGFloat(gameHeight) + titleHeight)
        try set(ax, kAXMinimizedAttribute, kCFBooleanFalse)
        try set(ax, kAXSizeAttribute, AXValueCreate(.cgSize, &size)!)
        try set(ax, kAXPositionAttribute, AXValueCreate(.cgPoint, &point)!)
        try set(ax, kAXSizeAttribute, AXValueCreate(.cgSize, &size)!)
        app.activate(options: [.activateIgnoringOtherApps])
        let (actualPoint, actualSize) = try frame(ax)
        guard abs(actualPoint.x - point.x) < 1, abs(actualPoint.y - point.y) < 1,
              abs(actualSize.width - size.width) < 1, abs(actualSize.height - size.height) < 1 else { ready = false; return }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        guard let info = windows.first(where: { info in
            guard (info[kCGWindowOwnerPID as String] as? Int) == Int(pid),
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            return abs((bounds["X"] ?? .infinity) - point.x) < 1 &&
                abs((bounds["Y"] ?? .infinity) - point.y) < 1 &&
                abs((bounds["Width"] ?? 0) - size.width) < 1 &&
                abs((bounds["Height"] ?? 0) - size.height) < 1
        }), let number = info[kCGWindowNumber as String] as? UInt32 else { ready = false; return }
        windowPID = pid
        windowID = number
        ready = true
        try startPreview()
    }
    func startPreview() throws {
        guard stream == nil, let display = display else { return }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { throw fail("Enable Screen Recording permission for Fuzzy Display, then start the macro again.") }
        if preview == nil {
            let window = NSWindow(contentRect: physical.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.backgroundColor = .black
            window.level = .statusBar
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            let view = NSView(frame: window.contentView!.bounds)
            view.wantsLayer = true
            view.layer?.contentsGravity = .resizeAspect
            window.contentView = view
            preview = window
        }
        let bounds = CGDisplayBounds(display.displayID)
        let source = CGRect(x: crop.minX - bounds.minX, y: crop.minY - bounds.minY, width: crop.width, height: crop.height)
        let properties: [CFString: Any] = [CGDisplayStream.sourceRect: source.dictionaryRepresentation, CGDisplayStream.showCursor: true, CGDisplayStream.preserveAspectRatio: true]
        guard let created = CGDisplayStream(dispatchQueueDisplay: display.displayID, outputWidth: width, outputHeight: gameHeight, pixelFormat: 1_111_970_369, properties: properties as CFDictionary, queue: .main, handler: { [weak self] status, _, surface, _ in
            if status == .frameComplete, let surface = surface { self?.preview?.contentView?.layer?.contents = surface }
        }), created.start() == .success else { throw fail("Cannot stream the Roblox preview. Check Screen Recording permission for Fuzzy Display.") }
        stream = created
        if showPreview { preview?.orderFront(nil) }
    }
    func restore() {
        guard let saved = previous, let pair = try? window() else { return }
        let ax = pair.1
        var point = saved.0
        var size = saved.1
        try? set(ax, kAXPositionAttribute, AXValueCreate(.cgPoint, &point)!)
        try? set(ax, kAXSizeAttribute, AXValueCreate(.cgSize, &size)!)
        if saved.2 { try? set(ax, "AXFullScreen", kCFBooleanTrue) }
    }
    func tick() {
        if kill(parent, 0) != 0 && errno == ESRCH { NSApp.terminate(nil); return }
        do {
            if let data = try? Data(contentsOf: directory.appendingPathComponent("command.json")),
               let command = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let id = command["id"] as? String, id != lastCommand {
                error = ""
                lastCommand = id
                switch command["action"] as? String {
                case "prepare":
                    try prepare()
                case "hide": showPreview = false; preview?.orderOut(nil)
                case "show": showPreview = true; preview?.orderFront(nil)
                case "quit": NSApp.terminate(nil); return
                default: throw fail("Unknown helper command.")
                }
            }
            if Date() < settlingUntil { publish(); return }
            try validateDisplay()
            if ready {
                let covering = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], windowID) as? [[String: Any]] ?? []
                // Only normal app windows count. Menu bar items and notification banners sit on higher layers.
                let cover = covering.first { info in
                    guard (info[kCGWindowAlpha as String] as? Double ?? 1) > 0, (info[kCGWindowLayer as String] as? Int) == 0,
                          (info[kCGWindowOwnerPID as String] as? Int) != Int(windowPID),
                          let raw = info[kCGWindowBounds as String] as? [String: Any],
                          let frame = CGRect(dictionaryRepresentation: raw as CFDictionary) else { return false }
                    return frame.intersects(crop)
                }
                if let cover = cover {
                    let since = coveredSince ?? Date()
                    coveredSince = since
                    if Date().timeIntervalSince(since) >= 4 { // Windows that appear briefly are not an error.
                        coverError = "\(cover[kCGWindowOwnerName as String] as? String ?? "Another app") covers Roblox on Fuzzy Display. Move its window away, then restart the macro."
                        error = coverError
                    }
                } else {
                    coveredSince = nil
                    if error == coverError { error = "" } // The window is gone, so the error is too.
                    coverError = ""
                }
                guard let (app, ax) = try window(), app.processIdentifier == windowPID else { ready = false; windowID = 0; publish(); return }
                let (point, size) = try frame(ax)
                if abs(point.x - crop.minX) >= 1 || abs(point.y + titleHeight - crop.minY) >= 1 || abs(size.width - CGFloat(width)) >= 1 || abs(size.height - titleHeight - CGFloat(gameHeight)) >= 1 || (value(ax, "AXFullScreen") as? Bool) == true {
                    ready = false
                    throw fail("Roblox moved or changed size. Restart the macro to restore its \(width)x\(gameHeight) game area.")
                }
            }
        } catch { self.error = error.localizedDescription; ready = false }
        publish()
    }
    func publish() {
        var state: [String: Any] = ["protocol": 1, "pid": ProcessInfo.processInfo.processIdentifier, "updated": Date().timeIntervalSince1970, "command": lastCommand, "error": error, "settling": Date() < settlingUntil, "window_ready": ready, "window_id": windowID, "window_pid": windowPID, "title_height": titleHeight]
        if let display = display {
            let bounds = CGDisplayBounds(display.displayID)
            state["display_id"] = display.displayID
            state["display"] = [bounds.minX, bounds.minY, bounds.width, bounds.height]
            state["content"] = [crop.minX, crop.minY, width, gameHeight]
        }
        do { try JSONSerialization.data(withJSONObject: state).write(to: directory.appendingPathComponent("status.json"), options: .atomic) }
        catch { fputs("Cannot write Fuzzy Display status: \(error)\n", stderr); NSApp.terminate(nil) }
    }
    func applicationWillTerminate(_ notification: Notification) { restore(); stream?.stop(); preview?.orderOut(nil); display = nil }
}

if CommandLine.arguments.contains("--version") { print("Fuzzy Display 1.1.0 protocol 1"); exit(0) }
// Game-area sizes Fuzzy offers. Each runs at 1x scale.
let sizes = ["1920x1080": (1920, 1080), "1600x900": (1600, 900), "1366x768": (1366, 768)]
guard CommandLine.arguments.count == 4, let parent = Int32(CommandLine.arguments[2]), parent > 0,
      let (width, height) = sizes[CommandLine.arguments[3]] else {
    fputs("Usage: FuzzyDisplay SESSION_DIRECTORY PARENT_PID 1920x1080|1600x900|1366x768\n", stderr)
    exit(64)
}
let app = NSApplication.shared
let helper = DisplayHelper(directory: URL(fileURLWithPath: CommandLine.arguments[1]), parent: parent, width: width, height: height)
app.delegate = helper
app.run()
