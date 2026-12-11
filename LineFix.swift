// LineFix — hides faint, evenly spaced horizontal lines on a Mac's built-in display.
//
// Some panels show a very faint darker row every N physical pixel rows. LineFix puts a
// click-through overlay on top of everything that evens the rows out.
//
// The overlay can do two things per row: multiply (black = "dim") and add (white = "lift").
// Combined, the correction it applies to a pixel of brightness c is a straight line:
//
//     correction(c) = o + m·c          (how much brighter defective rows end up vs. good rows)
//
// A real defect's curve usually isn't a straight line (e.g. ~0 on black, biggest on greys,
// small on white), so one line can't be perfect everywhere. Three modes deal with that:
//
//   Manual   — set dim and lift directly (dim: tune on white, lift: tune on grey).
//   Fixed    — you tune what each level needs (white, grey, near-black, black) on the test
//              screen; LineFix fits the best single line through those targets.
//   Adaptive — same targets, but about once a second LineFix samples a tiny thumbnail of the
//              screen and re-fits the line to the brightness mix that's on screen right now,
//              so the compromise follows the content. Needs Screen Recording permission.
//
// Works in scaled display modes too. In e.g. "looks like 1440×900" macOS renders 2880×1800
// and the display hardware shrinks it to the 2560×1600 panel after the overlay is drawn.
// LineFix detects the panel's native resolution and maps each rendered row onto physical
// rows, shaping the pattern so it comes out right after the shrink.
//
// Geometry knobs (all in PHYSICAL row units):
//   spacing  — the line repeats every N physical rows
//   position — centre of the defective row within each group (0…N)
//   width    — how many physical rows the clear gap covers

import AppKit
import Carbon.HIToolbox
import CoreMedia
import ScreenCaptureKit

let calLevels: [Double] = [1.0, 0.5, 0.1, 0.0]
let calNames = ["White 100%", "Grey 50%", "Near-black 10%", "Black 0%"]

enum Mode: String { case manual, fixed, adaptive }

// MARK: - Settings

final class Settings {
    private let d = UserDefaults.standard

    var mode: Mode {
        get { Mode(rawValue: d.string(forKey: "mode") ?? "") ?? .fixed }
        set { d.set(newValue.rawValue, forKey: "mode") }
    }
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
    // Manual mode
    var strength: Double {
        get { d.object(forKey: "strength") as? Double ?? 0.02 }
        set { d.set(min(max(newValue, 0), 0.15), forKey: "strength") }
    }
    var lift: Double {
        get { d.object(forKey: "lift") as? Double ?? 0 }
        set { d.set(min(max(newValue, 0), 0.10), forKey: "lift") }
    }
    // Fixed / Adaptive: correction each calibration level needs. Defaults to what the
    // manual dim/lift settings give, so switching modes starts from the same place.
    var targets: [Double] {
        get {
            if let a = d.array(forKey: "targets") as? [Double], a.count == calLevels.count { return a }
            return calLevels.map { lift + $0 * (strength - lift) }
        }
        set { d.set(newValue.map { min(max($0, -0.05), 0.15) }, forKey: "targets") }
    }
    var priority: Int {   // Fixed mode: 0 = balanced, 1 = protect darks, 2 = protect brights
        get { d.integer(forKey: "priority") }
        set { d.set(newValue, forKey: "priority") }
    }
    var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }
    func resetCalibration() {
        for k in ["spacing", "position", "width", "strength", "lift", "targets", "priority"] {
            d.removeObject(forKey: k)
        }
    }
}

// MARK: - Correction maths

/// Premultiplied overlay pixel: `p` = white amount, `a` = alpha. Result = p + content × (1 − a).
struct RowFx { var p: Double; var a: Double }

/// Overlay settings for good and defective rows that make defective rows end up
/// `o + m·c` brighter than good rows at content brightness c, using as little overlay as possible.
func rowParams(o: Double, m: Double) -> (good: RowFx, bad: RowFx) {
    if o >= 0 {
        let ag = max(m + o, 0)
        return (RowFx(p: 0, a: ag), RowFx(p: o, a: ag - m))
    } else {
        let ag = max(-o, m)
        return (RowFx(p: -o, a: ag), RowFx(p: 0, a: ag - m))
    }
}

/// Weighted least-squares straight line through the calibration targets.
func fitLine(_ k: [Double], weights w: [Double]) -> (o: Double, m: Double) {
    var sw = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
    for i in k.indices {
        let x = calLevels[i], y = k[i], ww = w[i]
        sw += ww; sx += ww * x; sy += ww * y; sxx += ww * x * x; sxy += ww * x * y
    }
    let den = sw * sxx - sx * sx
    if sw == 0 { return (0, 0) }
    if abs(den) < 1e-12 { return (sy / sw, 0) }
    let m = (sw * sxy - sx * sy) / den
    return ((sy - m * sx) / sw, m)
}

// MARK: - Pattern

// 1-D ordered dither thresholds: alternating columns round up/down so the average lands on
// the exact in-between value. 8-bit alpha alone only has ~0.4% steps.
let bayer: [Double] = [0, 4, 2, 6, 1, 5, 3, 7].map { ($0 + 0.5) / 8 }

/// Builds the overlay at framebuffer resolution. `ratio` = framebuffer rows per physical row
/// (1.125 at 1440×900 on a 2560×1600 panel, 1.0 in a 1:1 mode). Each framebuffer row is a
/// blend of the good-row and defective-row settings by how much of it lands on a defective row.
func makePattern(width: Int, height: Int, ratio: Double, spacing: Int,
                 position: Double, gapWidth: Double, good: RowFx, bad: RowFx) -> CGImage? {
    var px = [UInt8](repeating: 0, count: width * height * 4)
    var cache: [Int: [UInt8]] = [:]      // only a handful of distinct rows exist; build each once
    let period = Double(spacing), half = gapWidth / 2
    px.withUnsafeMutableBufferPointer { buf in
        for y in 0..<height {
            let p0 = Double(y) / ratio, p1 = Double(y + 1) / ratio
            var covered = 0.0
            let kLo = Int(((p0 - position - half) / period).rounded(.down))
            let kHi = Int(((p1 - position + half) / period).rounded(.up))
            for k in kLo...kHi {
                let g0 = Double(k) * period + position - half, g1 = g0 + gapWidth
                covered += max(0, min(p1, g1) - max(p0, g0))
            }
            let key = Int((min(1, covered / (p1 - p0)) * 4096).rounded())
            if cache[key] == nil {
                let c = Double(key) / 4096
                let A = ((1 - c) * good.a + c * bad.a) * 255
                let P = ((1 - c) * good.p + c * bad.p) * 255
                var row = [UInt8](repeating: 0, count: width * 4)
                if A > 0 {
                    for x in 0..<width {
                        let t = bayer[x & 7]
                        let a = min(255, max(0, (A + t).rounded(.down)))
                        let p = min(a, max(0, (P + t).rounded(.down)))
                        let i = x * 4
                        row[i] = UInt8(p); row[i + 1] = UInt8(p); row[i + 2] = UInt8(p); row[i + 3] = UInt8(a)
                    }
                }
                cache[key] = row
            }
            cache[key]!.withUnsafeBufferPointer { src in
                (buf.baseAddress! + y * width * 4).update(from: src.baseAddress!, count: width * 4)
            }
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

// MARK: - Screen sampler (Adaptive mode)

/// Captures a tiny thumbnail of the display about once a second and reports how much of the
/// screen sits near each calibration level (white / grey / near-black / black).
final class Sampler: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "linefix.sampler", qos: .utility)
    var onWeights: (([Double]) -> Void)?
    var onError: ((String) -> Void)?

    func start(displayID: CGDirectDisplayID, excludingWindowNumber: Int?) {
        stop()
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            guard let content,
                  let display = content.displays.first(where: { $0.displayID == displayID }) else {
                DispatchQueue.main.async {
                    self.onError?(error.map { _ in "needs Screen Recording permission" } ?? "display not found")
                }
                return
            }
            let excluded = content.windows.filter { $0.windowID == CGWindowID(excludingWindowNumber ?? -1) }
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let cfg = SCStreamConfiguration()
            cfg.width = 64
            cfg.height = 40
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)   // ≤ 1 frame per second
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.showsCursor = false
            cfg.queueDepth = 3
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            do {
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
            } catch {
                DispatchQueue.main.async { self.onError?("couldn't start capture") }
                return
            }
            s.startCapture { err in
                if err != nil { DispatchQueue.main.async { self.onError?("needs Screen Recording permission") } }
            }
            self.stream = s
        }
    }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = sb.imageBuffer else { return }   // idle frames carry no image
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        // Spread each pixel between the two nearest calibration levels (linear "hat" weights).
        let levels = calLevels                                  // 1.0, 0.5, 0.1, 0.0
        var hist = [Double](repeating: 0, count: levels.count)
        for y in 0..<h {
            let row = ptr + y * bpr
            for x in 0..<w {
                let b = Double(row[x * 4]), g = Double(row[x * 4 + 1]), r = Double(row[x * 4 + 2])
                let v = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255
                for i in 0..<(levels.count - 1) {
                    let hi = levels[i], lo = levels[i + 1]
                    if v >= lo && v <= hi {
                        let f = (v - lo) / (hi - lo)
                        hist[i] += f; hist[i + 1] += 1 - f
                        break
                    }
                }
            }
        }
        let n = Double(w * h)
        let weights = hist.map { $0 / n }
        DispatchQueue.main.async { self.onWeights?(weights) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onError?("capture stopped") }
    }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let settings = Settings()
    let sampler = Sampler()
    var overlay: NSWindow?
    var overlayView: NSView?
    var testWindow: KeyWindow?
    var testLabel: NSTextField?
    var testLevel = 0
    var previewFit = false
    var status: NSStatusItem!
    var fbSize = (w: 0, h: 0)
    var panel: (w: Int, h: Int)?
    var ratio = 1.0
    var liveWeights: [Double]?          // latest screen-content mix (Adaptive)
    var samplerError: String?
    var applied: (o: Double, m: Double)?
    var hotKeys: [EventHotKeyRef?] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu(); menu.delegate = self
        status.menu = menu
        sampler.onWeights = { [weak self] w in self?.contentChanged(w) }
        sampler.onError = { [weak self] e in
            self?.samplerError = e; self?.liveWeights = nil; self?.update(animated: true)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        registerHotKeys()
        screensChanged()
    }

    // MARK: Overlay window (created once per display configuration, then only its image changes)

    @objc func screensChanged() {
        overlay?.orderOut(nil); overlay = nil; overlayView = nil
        guard let screen = builtInScreen(), let id = displayID(screen) else {
            panel = nil; sampler.stop(); updateIcon(); return
        }
        let scale = screen.backingScaleFactor
        fbSize = (Int(screen.frame.width * scale), Int(screen.frame.height * scale))
        panel = nativePanelSize(id)
        ratio = Double(fbSize.h) / Double(panel?.h ?? fbSize.h)

        let win = NSWindow(contentRect: screen.frame, styleMask: .borderless,
                           backing: .buffered, defer: false, screen: screen)
        win.setFrame(screen.frame, display: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true              // clicks pass straight through
        win.level = .screenSaver                   // above menu bar and full-screen apps
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        win.sharingType = .none                    // keep it out of screenshots/recordings
        let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.wantsLayer = true
        v.layer?.contentsScale = scale
        v.layer?.contentsGravity = .resize
        v.layer?.magnificationFilter = .nearest    // never blend rows together
        v.layer?.minificationFilter = .nearest
        win.contentView = v
        win.orderFrontRegardless()
        overlay = win; overlayView = v
        applied = nil
        restartSampler()
        update(animated: false)
    }

    func restartSampler() {
        guard settings.mode == .adaptive, settings.enabled,
              let screen = builtInScreen(), let id = displayID(screen) else {
            sampler.stop(); liveWeights = nil; return
        }
        samplerError = nil
        sampler.start(displayID: id, excludingWindowNumber: overlay?.windowNumber)
    }

    // MARK: Which correction line to apply right now

    var calibrating: Bool { testWindow != nil && !previewFit && settings.mode != .manual }

    func currentLine() -> (o: Double, m: Double) {
        switch settings.mode {
        case .manual:
            return (settings.lift, settings.strength - settings.lift)
        case .fixed, .adaptive:
            if calibrating { return (settings.targets[testLevel], 0) }   // constant on the test level
            return fitLine(settings.targets, weights: currentWeights())
        }
    }

    func currentWeights() -> [Double] {
        if settings.mode == .adaptive, let w = liveWeights {
            return w.map { $0 + 0.01 }   // small floor keeps the fit stable
        }
        switch settings.priority {
        case 1:  return [1, 1, 4, 4]     // protect darks
        case 2:  return [4, 4, 1, 1]     // protect brights
        default: return [1, 1, 1, 1]
        }
    }

    func contentChanged(_ w: [Double]) {
        liveWeights = w
        samplerError = nil
        update(animated: true)
    }

    /// Redraws the overlay image if the correction changed noticeably.
    func update(animated: Bool, force: Bool = false) {
        updateIcon()
        guard let v = overlayView else { return }
        guard settings.enabled else {
            v.layer?.contents = nil; applied = nil; return
        }
        let line = currentLine()
        if !force, let a = applied,
           calLevels.allSatisfy({ abs((a.o + a.m * $0) - (line.o + line.m * $0)) < 0.0004 }) {
            return   // change too small to see; skip the redraw
        }
        let fx = rowParams(o: line.o, m: line.m)
        guard let img = makePattern(width: fbSize.w, height: fbSize.h, ratio: ratio,
                                    spacing: settings.spacing, position: settings.position,
                                    gapWidth: settings.width, good: fx.good, bad: fx.bad) else { return }
        if animated {
            let t = CATransition(); t.type = .fade; t.duration = 0.25
            v.layer?.add(t, forKey: "contents")
        }
        v.layer?.contents = img
        applied = line
        updateTestLabel()
    }

    // MARK: Menu

    func updateIcon() {
        let symbol = settings.enabled ? "display" : "display.trianglebadge.exclamationmark"
        if let img = NSImage(systemSymbolName: symbol,
                             accessibilityDescription: settings.enabled ? "LineFix on" : "LineFix off") {
            img.isTemplate = true
            status.button?.image = img
            status.button?.title = ""
        } else {
            status.button?.title = settings.enabled ? "▥" : "▢"
        }
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        func item(_ t: String, _ a: Selector?, _ key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: key); i.target = self; return i
        }
        func pct(_ v: Double) -> String { String(format: "%+.2f%%", v * 100) }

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

        // Mode
        let modeItem = item("Mode: \(["manual": "Manual", "fixed": "Fixed", "adaptive": "Adaptive"][settings.mode.rawValue]!)", nil)
        let modes = NSMenu()
        for (title, mode) in [("Adaptive — follows what's on screen (needs Screen Recording)", Mode.adaptive),
                              ("Fixed — best compromise for all levels", Mode.fixed),
                              ("Manual — set dim and lift yourself", Mode.manual)] {
            let i = item(title, #selector(setMode(_:)))
            i.representedObject = mode.rawValue
            i.state = settings.mode == mode ? .on : .off
            modes.addItem(i)
        }
        modeItem.submenu = modes
        m.addItem(modeItem)

        if settings.mode == .adaptive {
            if let e = samplerError {
                m.addItem(item("⚠️ Adaptive \(e) — using Fixed", nil))
                m.addItem(item("  Open Screen Recording settings…", #selector(openScreenRecording)))
            } else if let w = liveWeights {
                m.addItem(item(String(format: "  Screen now: bright %.0f%% · grey %.0f%% · dark %.0f%%",
                                      (w[0]) * 100, (w[1]) * 100, (w[2] + w[3]) * 100), nil))
            } else {
                m.addItem(item("  Waiting for first sample…", nil))
            }
        }
        if settings.mode == .fixed {
            let pr = item("  Priority: \(["Balanced", "Protect darks", "Protect brights"][settings.priority])", nil)
            let sub = NSMenu()
            for (n, title) in ["Balanced", "Protect darks", "Protect brights"].enumerated() {
                let i = item(title, #selector(setPriority(_:))); i.tag = n
                i.state = n == settings.priority ? .on : .off
                sub.addItem(i)
            }
            pr.submenu = sub
            m.addItem(pr)
        }
        m.addItem(.separator())

        // Strength settings
        if settings.mode == .manual {
            m.addItem(item(String(format: "Dim: %.2f%%  — tune on WHITE", settings.strength * 100), nil))
            m.addItem(item("  Stronger     (⌃⌥⌘↑)", #selector(up)))
            m.addItem(item("  Weaker       (⌃⌥⌘↓)", #selector(down)))
            m.addItem(item(String(format: "Lift: %.2f%%  — tune on GREY", settings.lift * 100), nil))
            m.addItem(item("  More         (⌃⌥⌘=)", #selector(liftUp)))
            m.addItem(item("  Less         (⌃⌥⌘-)", #selector(liftDown)))
        } else {
            m.addItem(item("Targets (tune each on the test screen):", nil))
            let line = fitLine(settings.targets, weights: currentWeights())
            for (i, name) in calNames.enumerated() {
                let k = settings.targets[i], fit = line.o + line.m * calLevels[i]
                m.addItem(item("  \(name): \(pct(k))   (now off by \(pct(fit - k)))", nil))
            }
            m.addItem(item("  All stronger  (⌃⌥⌘↑)", #selector(up)))
            m.addItem(item("  All weaker    (⌃⌥⌘↓)", #selector(down)))
        }
        m.addItem(.separator())

        // Geometry
        let spacingItem = item("Line every \(settings.spacing) rows", nil)
        let sub = NSMenu()
        for n in [2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 16, 24, 32] {
            let s = item("\(n) rows", #selector(setSpacing(_:))); s.tag = n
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
        m.addItem(item("Reset calibration", #selector(reset)))
        m.addItem(.separator())
        m.addItem(item(testWindow == nil ? "Show test screen…" : "Hide test screen", #selector(toggleTestScreen)))
        m.addItem(item("Save overlay as PNG…", #selector(savePNG)))
        m.addItem(.separator())
        m.addItem(item("Quit LineFix", #selector(quit), "q"))
    }

    // MARK: Actions

    @objc func toggle() { settings.enabled.toggle(); restartSampler(); update(animated: false, force: true) }
    @objc func setMode(_ s: NSMenuItem) {
        settings.mode = Mode(rawValue: s.representedObject as? String ?? "") ?? .fixed
        restartSampler(); update(animated: false, force: true)
    }
    @objc func setPriority(_ s: NSMenuItem) { settings.priority = s.tag; update(animated: false) }
    @objc func setSpacing(_ s: NSMenuItem) {
        settings.spacing = s.tag
        settings.position = settings.position   // re-wrap into the new range
        update(animated: false, force: true)
    }
    @objc func posUp()     { settings.position += 0.125; update(animated: false, force: true) }
    @objc func posDown()   { settings.position -= 0.125; update(animated: false, force: true) }
    @objc func widthUp()   { settings.width += 0.125; update(animated: false, force: true) }
    @objc func widthDown() { settings.width -= 0.125; update(animated: false, force: true) }

    /// ↑ / ↓: Manual → dim. Fixed/Adaptive → the level shown on the test screen while
    /// calibrating, otherwise all targets together.
    @objc func up()   { adjust(+1) }
    @objc func down() { adjust(-1) }
    func adjust(_ dir: Double) {
        switch settings.mode {
        case .manual:
            settings.strength += 0.0025 * dir
        case .fixed, .adaptive:
            var k = settings.targets
            if calibrating { k[testLevel] += 0.001 * dir }
            else { k = k.map { dir > 0 ? $0 * 1.05 : $0 / 1.05 } }
            settings.targets = k
        }
        update(animated: false)
    }
    @objc func liftUp()   { guard settings.mode == .manual else { return adjust(+1) }
                            settings.lift += 0.0025; update(animated: false) }
    @objc func liftDown() { guard settings.mode == .manual else { return adjust(-1) }
                            settings.lift -= 0.0025; update(animated: false) }
    @objc func reset()    { settings.resetCalibration(); update(animated: false, force: true) }
    @objc func quit()     { NSApp.terminate(nil) }
    @objc func openScreenRecording() {
        NSWorkspace.shared.open(URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    // MARK: Test screen

    @objc func toggleTestScreen() {
        if let g = testWindow {
            g.orderOut(nil); testWindow = nil; testLabel = nil; previewFit = false
            update(animated: false, force: true); return
        }
        guard let screen = builtInScreen() else { return }
        let g = KeyWindow(contentRect: screen.frame, styleMask: .borderless,
                          backing: .buffered, defer: false, screen: screen)
        g.setFrame(screen.frame, display: false)
        g.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        g.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.drawsBackground = true
        label.backgroundColor = NSColor(white: 0, alpha: 0.55)
        label.alignment = .center
        g.contentView?.addSubview(label)
        g.onKey = { [weak self] code in self?.testKey(code) ?? false }
        testWindow = g; testLabel = label
        testLevel = 0; previewFit = false
        paintTestScreen()
        g.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        update(animated: false, force: true)
    }

    func paintTestScreen() {
        let v = calLevels[testLevel]
        testWindow?.backgroundColor = NSColor(srgbRed: v, green: v, blue: v, alpha: 1)
        updateTestLabel()
    }

    func updateTestLabel() {
        guard let label = testLabel, let g = testWindow else { return }
        let name = calNames[testLevel]
        let text: String
        switch settings.mode {
        case .manual:
            text = "\(name)  ·  ↑/↓ dim (tune on white)  ·  ⌃⌥⌘ =/− lift (tune on grey)  ·  Space: next  ·  Esc: close"
        case .fixed, .adaptive:
            if previewFit {
                text = "\(name)  ·  PREVIEW of the \(settings.mode == .adaptive ? "adaptive" : "fixed") result  ·  P: back to tuning  ·  Space: next  ·  Esc: close"
            } else {
                text = String(format: "%@  ·  ↑/↓ until the lines vanish (%+.2f%%)  ·  Space: next level  ·  P: preview  ·  Esc: close",
                              name, settings.targets[testLevel] * 100)
            }
        }
        label.stringValue = "  " + text + "  "
        label.sizeToFit()
        let f = g.frame
        label.setFrameOrigin(NSPoint(x: (f.width - label.frame.width) / 2, y: 40))
    }

    /// Keys inside the test screen (no modifiers needed). Returns true if handled.
    func testKey(_ code: Int) -> Bool {
        switch code {
        case kVK_Escape:     toggleTestScreen()
        case kVK_Space:      testLevel = (testLevel + 1) % calLevels.count; paintTestScreen()
                             update(animated: false, force: true)
        case kVK_ANSI_P:     previewFit.toggle(); update(animated: false, force: true)
        case kVK_UpArrow:    up()
        case kVK_DownArrow:  down()
        case kVK_RightArrow: posUp()
        case kVK_LeftArrow:  posDown()
        default:             return false
        }
        updateTestLabel()
        return true
    }

    @objc func savePNG() {
        let line = currentLine(), fx = rowParams(o: line.o, m: line.m)
        guard let img = makePattern(width: fbSize.w, height: fbSize.h, ratio: ratio,
                                    spacing: settings.spacing, position: settings.position,
                                    gapWidth: settings.width, good: fx.good, bad: fx.bad) else { return }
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
            case 3: app.up()
            case 4: app.down()
            case 5: app.toggle()
            case 6: app.widthUp()
            case 7: app.widthDown()
            case 8: app.liftUp()
            case 9: app.liftDown()
            default: break
            }
            app.updateTestLabel()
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

// Borderless windows can't become key by default; this one can, so the test-screen keys work.
final class KeyWindow: NSWindow {
    var onKey: ((Int) -> Bool)?
    override var canBecomeKey: Bool { true }
    override func keyDown(with e: NSEvent) {
        if onKey?(Int(e.keyCode)) != true { super.keyDown(with: e) }
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
