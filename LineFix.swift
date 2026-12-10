// LineFix — hides faint, evenly spaced horizontal lines on a Mac's built-in display.
//
// Some panels show a very faint darker row every N physical pixel rows. LineFix puts a
// click-through overlay on top of everything that evens the rows out:
//
//   dim  — a faint black layer over the GOOD rows, so they match the darker ones.
//          Takes the same percentage off at every brightness → calibrate on WHITE.
//   lift — a faint white layer over the DEFECTIVE rows. Adds a lot on dark/mid tones and
//          nothing on white → calibrate on GREY, after dim. Useful when the lines are more
//          visible on darker content.
//
// Works in scaled display modes too. In e.g. "looks like 1440×900" macOS renders 2880×1800
// and the display hardware shrinks it to the 2560×1600 panel after the overlay is drawn.
// LineFix detects the panel's native resolution and maps each rendered row onto physical
// rows, shaping the pattern so it comes out right after the shrink. In a 1:1 mode
// (e.g. 1280×800 on a 2560×1600 panel) it's pixel-exact.
//
// Calibration knobs (all in PHYSICAL row units):
//   spacing  — the line repeats every N physical rows
//   position — centre of the defective row within each group (0…N)
//   width    — how many physical rows the clear gap covers

import AppKit
import Carbon.HIToolbox

// MARK: - Settings

final class Settings {
    private let d = UserDefaults.standard

    var spacing: Int {
        get { d.object(forKey: "spacing") as? Int ?? 8 }
        set { d.set(min(max(newValue, 2), 64), forKey: "spacing") }
    }
    var position: Double {
        get { d.object(forKey: "position") as? Double ?? 0.5 }
        set {
            let p = Double(spacing)
            d.set((newValue.truncatingRemainder(dividingBy: p) + p).truncatingRemainder(dividingBy: p),
                  forKey: "position")
        }
    }
    var width: Double {
        get { d.object(forKey: "width") as? Double ?? 1.0 }
        set { d.set(min(max(newValue, 0.25), 4.0), forKey: "width") }
    }
    var strength: Double {
        get { d.object(forKey: "strength") as? Double ?? 0.02 }
        set { d.set(min(max(newValue, 0), 0.15), forKey: "strength") }
    }
    var lift: Double {
        get { d.object(forKey: "lift") as? Double ?? 0 }
        set { d.set(min(max(newValue, 0), 0.10), forKey: "lift") }
    }
    var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }
    func resetCalibration() {
        for k in ["spacing", "position", "width", "strength", "lift"] { d.removeObject(forKey: k) }
    }
}

// MARK: - Pattern

/// Builds the overlay at framebuffer resolution. `ratio` = framebuffer rows per physical row
/// (1.125 at 1440×900 on a 2560×1600 panel, 1.0 in a 1:1 mode). Each framebuffer row is split
/// between "dim" and "lift" by how much of it lands on a defective physical row.
func makePattern(width: Int, height: Int, ratio: Double, spacing: Int,
                 position: Double, gapWidth: Double, strength: Double, lift: Double) -> CGImage? {
    var px = [UInt8](repeating: 0, count: width * height * 4)
    let period = Double(spacing), half = gapWidth / 2
    for y in 0..<height {
        // This framebuffer row spans [p0, p1) in physical-row units.
        let p0 = Double(y) / ratio, p1 = Double(y + 1) / ratio
        var covered = 0.0
        let kLo = Int(((p0 - position - half) / period).rounded(.down))
        let kHi = Int(((p1 - position + half) / period).rounded(.up))
        for k in kLo...kHi {
            let g0 = Double(k) * period + position - half, g1 = g0 + gapWidth
            covered += max(0, min(p1, g1) - max(p0, g0))
        }
        let coverage = min(1, covered / (p1 - p0))
        // Black dim on the good part, white lift on the defective part, merged into one
        // premultiplied pixel: out = white + content × (1 − alpha).
        let dim = strength * (1 - coverage), up = lift * coverage
        let alpha = UInt8(((dim + up) * 255).rounded())
        let white = min(alpha, UInt8((up * 255).rounded()))
        if alpha == 0 { continue }
        let base = y * width * 4
        for x in 0..<width {
            let i = base + x * 4
            px[i] = white; px[i + 1] = white; px[i + 2] = white; px[i + 3] = alpha
        }
    }
    guard let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}

// MARK: - Display helpers

func displayID(_ s: NSScreen) -> CGDirectDisplayID? {
    s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
}

func builtInScreen() -> NSScreen? {
    NSScreen.screens.first { s in displayID(s).map { CGDisplayIsBuiltin($0) != 0 } ?? false }
}

/// The panel's physical resolution: the mode flagged native, or failing that the largest
/// 1×-scale mode (largest *pixel* mode would wrongly pick a 2× scaled mode).
func nativePanelSize(_ id: CGDirectDisplayID) -> (w: Int, h: Int)? {
    let kDisplayModeNativeFlag: UInt32 = 0x0200_0000
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    guard let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] else { return nil }
    if let m = modes.first(where: { $0.ioFlags & kDisplayModeNativeFlag != 0 }) {
        return (m.pixelWidth, m.pixelHeight)
    }
    return modes.filter { $0.pixelWidth == $0.width }
                .max { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }
                .map { ($0.pixelWidth, $0.pixelHeight) }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate {
    let settings = Settings()
    var overlay: NSWindow?
    var testWindow: NSWindow?
    var status: NSStatusItem!
    var fbSize = (w: 0, h: 0)
    var panel: (w: Int, h: Int)?
    var ratio = 1.0
    var hotKeys: [EventHotKeyRef?] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        registerHotKeys()
        rebuild()
    }

    @objc func rebuild() {
        overlay?.orderOut(nil); overlay = nil
        guard let screen = builtInScreen(), let id = displayID(screen) else {
            panel = nil; refreshMenu(); return
        }
        let scale = screen.backingScaleFactor
        fbSize = (Int(screen.frame.width * scale), Int(screen.frame.height * scale))
        panel = nativePanelSize(id)
        ratio = Double(fbSize.h) / Double(panel?.h ?? fbSize.h)

        if settings.enabled, let img = makePattern(width: fbSize.w, height: fbSize.h, ratio: ratio,
                                                   spacing: settings.spacing,
                                                   position: settings.position,
                                                   gapWidth: settings.width,
                                                   strength: settings.strength,
                                                   lift: settings.lift) {
            let win = NSWindow(contentRect: screen.frame, styleMask: .borderless,
                               backing: .buffered, defer: false, screen: screen)
            win.setFrame(screen.frame, display: false)
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.ignoresMouseEvents = true              // clicks pass straight through
            win.level = .screenSaver                   // above menu bar and full-screen apps
            win.collectionBehavior = [.canJoinAllSpaces, .stationary,
                                      .fullScreenAuxiliary, .ignoresCycle]
            win.sharingType = .none                    // keep it out of screenshots/recordings
            let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.wantsLayer = true
            v.layer?.contents = img
            v.layer?.contentsScale = scale
            v.layer?.contentsGravity = .resize
            v.layer?.magnificationFilter = .nearest    // never blend rows together
            v.layer?.minificationFilter = .nearest
            win.contentView = v
            win.orderFrontRegardless()
            overlay = win
        }
        refreshMenu()
    }

    // MARK: Menu

    func refreshMenu() {
        // SF Symbols as template images, so they follow the menu bar like system icons.
        let symbol = settings.enabled ? "display" : "display.trianglebadge.exclamationmark"
        if let img = NSImage(systemSymbolName: symbol,
                             accessibilityDescription: settings.enabled ? "LineFix on" : "LineFix off") {
            img.isTemplate = true
            status.button?.image = img
            status.button?.title = ""
        } else {
            status.button?.title = settings.enabled ? "▥" : "▢"
        }

        let m = NSMenu()
        func item(_ t: String, _ a: Selector?, _ key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: key); i.target = self; return i
        }
        if let p = panel {
            let exact = abs(ratio - 1) < 0.0001
            m.addItem(item(String(format: "Rendering %d×%d → panel %d×%d %@",
                                  fbSize.w, fbSize.h, p.w, p.h,
                                  exact ? "(pixel-exact)" : String(format: "(×%.3f)", ratio)), nil))
        } else {
            m.addItem(item("⚠️ No built-in display found", nil))
        }
        m.addItem(.separator())
        let t = item(settings.enabled ? "Overlay on   (⌃⌥⌘0)" : "Overlay off  (⌃⌥⌘0)", #selector(toggle))
        t.state = settings.enabled ? .on : .off
        m.addItem(t)
        m.addItem(.separator())

        let spacingItem = item("Line every \(settings.spacing) rows", nil)
        let sub = NSMenu()
        for n in [2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 16, 24, 32] {
            let s = item("\(n) rows", #selector(setSpacing(_:)))
            s.tag = n
            s.state = n == settings.spacing ? .on : .off
            sub.addItem(s)
        }
        spacingItem.submenu = sub
        m.addItem(spacingItem)
        m.addItem(item(String(format: "Position: %.3f rows", settings.position), nil))
        m.addItem(item("  Down ⅛ row   (⌃⌥⌘→)", #selector(posUp)))
        m.addItem(item("  Up ⅛ row     (⌃⌥⌘←)", #selector(posDown)))
        m.addItem(item(String(format: "Gap width: %.3f rows", settings.width), nil))
        m.addItem(item("  Wider        (⌃⌥⌘])", #selector(widthUp)))
        m.addItem(item("  Narrower     (⌃⌥⌘[)", #selector(widthDown)))
        m.addItem(item(String(format: "Dim: %.2f%%  — tune on WHITE", settings.strength * 100), nil))
        m.addItem(item("  Stronger     (⌃⌥⌘↑)", #selector(strengthUp)))
        m.addItem(item("  Weaker       (⌃⌥⌘↓)", #selector(strengthDown)))
        m.addItem(item(String(format: "Lift: %.2f%%  — tune on GREY", settings.lift * 100), nil))
        m.addItem(item("  More         (⌃⌥⌘=)", #selector(liftUp)))
        m.addItem(item("  Less         (⌃⌥⌘-)", #selector(liftDown)))
        m.addItem(item("Reset calibration", #selector(reset)))
        m.addItem(.separator())
        m.addItem(item(testWindow == nil ? "Show test screen (Space: white/grey/dark, Esc: close)"
                                         : "Hide test screen", #selector(toggleTestScreen)))
        m.addItem(item("Save overlay as PNG…", #selector(savePNG)))
        m.addItem(.separator())
        m.addItem(item("Quit LineFix", #selector(quit), "q"))
        status.menu = m
    }

    @objc func toggle()       { settings.enabled.toggle(); rebuild() }
    @objc func posUp()        { settings.position += 0.125; rebuild() }
    @objc func posDown()      { settings.position -= 0.125; rebuild() }
    @objc func widthUp()      { settings.width += 0.125; rebuild() }
    @objc func widthDown()    { settings.width -= 0.125; rebuild() }
    @objc func strengthUp()   { settings.strength += 0.0025; rebuild() }
    @objc func strengthDown() { settings.strength -= 0.0025; rebuild() }
    @objc func liftUp()       { settings.lift += 0.0025; rebuild() }
    @objc func liftDown()     { settings.lift -= 0.0025; rebuild() }
    @objc func reset()        { settings.resetCalibration(); rebuild() }
    @objc func quit()         { NSApp.terminate(nil) }
    @objc func setSpacing(_ sender: NSMenuItem) {
        settings.spacing = sender.tag
        settings.position = settings.position   // re-wrap into the new range
        rebuild()
    }

    // Full-screen test colours under the overlay. Space cycles, Esc closes.
    @objc func toggleTestScreen() {
        if let g = testWindow { g.orderOut(nil); testWindow = nil; refreshMenu(); return }
        guard let screen = builtInScreen() else { return }
        let g = KeyWindow(contentRect: screen.frame, styleMask: .borderless,
                          backing: .buffered, defer: false, screen: screen)
        g.setFrame(screen.frame, display: false)
        let levels: [CGFloat] = [1.0, 0.5, 0.25]          // white, mid grey, dark grey
        var idx = 0
        func paint() { g.backgroundColor = NSColor(srgbRed: levels[idx], green: levels[idx],
                                                   blue: levels[idx], alpha: 1) }
        paint()
        g.onSpace = { idx = (idx + 1) % levels.count; paint() }
        g.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        g.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        g.onEscape = { [weak self] in self?.toggleTestScreen() }
        g.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        testWindow = g
        refreshMenu()
    }

    @objc func savePNG() {
        guard let img = makePattern(width: fbSize.w, height: fbSize.h, ratio: ratio,
                                    spacing: settings.spacing, position: settings.position,
                                    gapWidth: settings.width, strength: settings.strength,
                                    lift: settings.lift) else { return }
        let p = NSSavePanel(); p.nameFieldStringValue = "overlay.png"
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url,
              let data = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
        else { return }
        try? data.write(to: url)
    }

    // MARK: Global hotkeys (Carbon; needs no extra permissions)

    func registerHotKeys() {
        let mods = UInt32(controlKey | optionKey | cmdKey)
        let keys: [(Int, UInt32)] = [(kVK_RightArrow, 1), (kVK_LeftArrow, 2),
                                     (kVK_UpArrow, 3), (kVK_DownArrow, 4),
                                     (kVK_ANSI_0, 5),
                                     (kVK_ANSI_RightBracket, 6), (kVK_ANSI_LeftBracket, 7),
                                     (kVK_ANSI_Equal, 8), (kVK_ANSI_Minus, 9)]
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let app = Unmanaged<App>.fromOpaque(ctx!).takeUnretainedValue()
            switch hk.id {
            case 1: app.posUp()
            case 2: app.posDown()
            case 3: app.strengthUp()
            case 4: app.strengthDown()
            case 5: app.toggle()
            case 6: app.widthUp()
            case 7: app.widthDown()
            case 8: app.liftUp()
            case 9: app.liftDown()
            default: break
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        for (code, id) in keys {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(code), mods, EventHotKeyID(signature: OSType(0x4C4E4658), id: id),
                                GetApplicationEventTarget(), 0, &ref)
            hotKeys.append(ref)
        }
    }
}

// Borderless windows can't become key by default; this one can, so Space/Esc work.
final class KeyWindow: NSWindow {
    var onEscape: (() -> Void)?
    var onSpace: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func keyDown(with e: NSEvent) {
        switch Int(e.keyCode) {
        case kVK_Escape: onEscape?()
        case kVK_Space:  onSpace?()
        default:         super.keyDown(with: e)
        }
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
