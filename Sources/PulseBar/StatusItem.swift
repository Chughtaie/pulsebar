import AppKit
import SwiftUI
import OptimizerCore

/// Exactly what the status item shows. Redraw happens only when this value changes.
struct StatusDisplay: Equatable {
    enum Field: Equatable {
        case dot(PressureLevel)
        /// `widest` is the template string that reserves the field's fixed width.
        case metric(label: String, value: String, widest: String)
    }
    var fields: [Field] = []
    var managed = false   // something is throttled / frozen right now

    static func make(state: EngineState, settings: OptimizerSettings) -> StatusDisplay {
        var d = StatusDisplay()
        let s = state.snapshot
        var seen = Set<MenuBarMetric>()
        for m in settings.menuBarMetrics where seen.insert(m).inserted {
            switch m {
            case .pressureDot: d.fields.append(.dot(s.memory.pressure))
            case .cpu: d.fields.append(.metric(label: "CPU", value: Fmt.percent(min(1, s.cpu.totalUsage)), widest: "100%"))
            case .memory: d.fields.append(.metric(label: "RAM", value: Fmt.percent(min(1, s.memory.usedFraction)), widest: "100%"))
            case .swap: d.fields.append(.metric(label: "SWP", value: UIFmt.compactBytes(s.memory.swapUsed), widest: "88.8G"))
            case .disk: d.fields.append(.metric(label: "FREE", value: UIFmt.freeSpace(s.disk.available), widest: "888G"))
            }
        }
        d.managed = !state.throttled.isEmpty || !state.frozen.isEmpty
        return d
    }
}

/// Draws the status item content: stacked label/value fields with monospaced digits and fixed widths.
/// Text uses `labelColor`, resolved against the *current drawing appearance*, so it is right on light and
/// dark menu bars and with any wallpaper tint. Only the pressure dot is colored.
enum StatusRenderer {
    static let height: CGFloat = 22
    private static let labelFont = NSFont.systemFont(ofSize: 7, weight: .semibold)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private static let pad: CGFloat = 4
    private static let gap: CGFloat = 8
    private static let dotSize: CGFloat = 8
    private static let boltSize = NSSize(width: 7, height: 10)

    private static var widthCache: [String: CGFloat] = [:]
    private static func fieldWidth(label: String, widest: String) -> CGFloat {
        let key = label + "|" + widest
        if let w = widthCache[key] { return w }
        let lw = (label as NSString).size(withAttributes: [.font: labelFont, .kern: 0.4]).width
        let vw = (widest as NSString).size(withAttributes: [.font: valueFont]).width
        let w = ceil(max(lw, vw))
        widthCache[key] = w
        return w
    }

    static func width(_ d: StatusDisplay) -> CGFloat {
        if d.fields.isEmpty { return pad * 2 + 16 }
        var w = pad
        for (i, f) in d.fields.enumerated() {
            if i > 0 { w += gap }
            switch f {
            case .dot: w += dotSize
            case .metric(let l, _, let widest): w += fieldWidth(label: l, widest: widest)
            }
        }
        if d.managed { w += 4 + boltSize.width }
        return ceil(w + pad)
    }

    /// Draw into the current graphics context (non-flipped), vertically centered in `bounds`.
    static func draw(_ d: StatusDisplay, in bounds: NSRect) {
        let y0 = bounds.minY + floor((bounds.height - height) / 2)
        let primary = NSColor.labelColor
        let secondary = NSColor.labelColor.withAlphaComponent(0.62)
        var x = bounds.minX + pad

        if d.fields.isEmpty {
            // Nothing selected: keep a recognisable glyph so the item never disappears.
            if let img = symbol("gauge.with.dots.needle.33percent", size: 14, color: primary) {
                img.draw(in: NSRect(x: x, y: y0 + (height - img.size.height) / 2, width: img.size.width, height: img.size.height))
            }
            return
        }
        let right = NSMutableParagraphStyle(); right.alignment = .right
        for (i, f) in d.fields.enumerated() {
            if i > 0 { x += gap }
            switch f {
            case .dot(let level):
                let r = NSRect(x: x, y: y0 + (height - dotSize) / 2, width: dotSize, height: dotSize)
                Theme.nsColor(level).setFill()
                NSBezierPath(ovalIn: r).fill()
                // Hairline ring keeps the dot visible on wallpapers of the same hue.
                primary.withAlphaComponent(0.35).setStroke()
                let ring = NSBezierPath(ovalIn: r.insetBy(dx: 0.25, dy: 0.25)); ring.lineWidth = 0.5; ring.stroke()
                x += dotSize
            case .metric(let label, let value, let widest):
                let w = fieldWidth(label: label, widest: widest)
                (label as NSString).draw(in: NSRect(x: x, y: y0 + 12.5, width: w, height: 9),
                                         withAttributes: [.font: labelFont, .foregroundColor: secondary, .paragraphStyle: right, .kern: 0.4])
                (value as NSString).draw(in: NSRect(x: x, y: y0 + 0.5, width: w, height: 14),
                                         withAttributes: [.font: valueFont, .foregroundColor: primary, .paragraphStyle: right])
                x += w
            }
        }
        if d.managed {
            x += 4
            bolt(in: NSRect(x: x, y: y0 + (height - boltSize.height) / 2, width: boltSize.width, height: boltSize.height), color: primary)
        }
    }

    /// Small lightning bolt, drawn as a path so it stays crisp at 7×10 pt.
    private static func bolt(in r: NSRect, color: NSColor) {
        let p = NSBezierPath()
        func pt(_ fx: CGFloat, _ fy: CGFloat) -> NSPoint { NSPoint(x: r.minX + fx * r.width, y: r.minY + fy * r.height) }
        p.move(to: pt(0.62, 1.0)); p.line(to: pt(0.0, 0.42)); p.line(to: pt(0.42, 0.42))
        p.line(to: pt(0.30, 0.0)); p.line(to: pt(1.0, 0.60)); p.line(to: pt(0.56, 0.60))
        p.close()
        color.setFill(); p.fill()
    }

    private static func symbol(_ name: String, size: CGFloat, color: NSColor) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .medium).applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }

    /// Offscreen bitmap (used by `--snapshot`), on a menu-bar-like backdrop.
    static func bitmap(_ d: StatusDisplay, dark: Bool, scale: CGFloat = 4) -> NSBitmapImageRep? {
        let size = NSSize(width: width(d) + 24, height: height + 2)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            (dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.90, alpha: 1)).setFill()
            NSRect(origin: .zero, size: size).fill()
            draw(d, in: NSRect(x: 12, y: 1, width: width(d), height: height))
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
}

/// Passive subview of the status bar button; the button keeps handling clicks and highlight.
final class StatusItemView: NSView {
    var display = StatusDisplay() { didSet { if display != oldValue { needsDisplay = true } } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { StatusRenderer.draw(display, in: bounds) }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
    override var allowsVibrancy: Bool { false }
}

@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let view = StatusItemView()
    private let popover = NSPopover()
    private let model: AppModel
    private var hosting: NSHostingController<RootView>?
    private var widthConstraint: NSLayoutConstraint?

    init(model: AppModel) {
        self.model = model
        super.init()
        item.autosaveName = "PulseBarStatusItem"
        if let button = item.button {
            button.title = ""
            button.image = nil
            button.target = self
            button.action = #selector(toggle(_:))
            button.setAccessibilityLabel("PulseBar")
            // Centered in the button: the system adds its own horizontal padding around `length`.
            view.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(view)
            let width = view.widthAnchor.constraint(equalToConstant: 20)
            widthConstraint = width
            NSLayoutConstraint.activate([
                width,
                view.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                view.topAnchor.constraint(equalTo: button.topAnchor),
                view.bottomAnchor.constraint(equalTo: button.bottomAnchor),
            ])
        }
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.delegate = self
        // A transient popover only closes on a click elsewhere while we are the active app. Close it as soon
        // as the user moves on, so the dashboard is never left rendering in the background.
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePopover() }
        }
        update(state: model.latest, settings: model.settings, force: true)
    }

    override var debugDescription: String {
        let frame = item.button?.window?.frame ?? .zero
        let screen = item.button?.window?.screen?.frame ?? .zero
        return "viewFrame=\(view.frame) buttonBounds=\(item.button?.bounds ?? .zero) visible=\(item.isVisible) width=\(item.length) windowFrame=\(frame) screen=\(screen) "
            + "occluded=\(!(item.button?.window?.occlusionState.contains(.visible) ?? false)) popoverShown=\(popover.isShown)"
    }

    func update(state: EngineState, settings: OptimizerSettings, force: Bool = false) {
        let d = StatusDisplay.make(state: state, settings: settings)
        guard force || d != view.display else { return }
        let w = StatusRenderer.width(d)
        if item.length != w { item.length = w }
        widthConstraint?.constant = w
        view.display = d
        item.button?.setAccessibilityValue(accessibilityText(d))
    }

    private func accessibilityText(_ d: StatusDisplay) -> String {
        d.fields.map { f -> String in
            switch f {
            case .dot(let p): return "Memory pressure \(Theme.label(p))"
            case .metric(let l, let v, _): return "\(l) \(v)"
            }
        }.joined(separator: ", ") + (d.managed ? ", processes throttled" : "")
    }

    @objc private func toggle(_ sender: Any?) {
        if popover.isShown { popover.performClose(sender) } else { showPopover() }
    }

    func showPopover() {
        guard let button = item.button, !popover.isShown else { return }
        let visible = (button.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        let height = min(Theme.popoverMaxHeight, max(360, visible - 40))
        if hosting == nil {
            hosting = NSHostingController(rootView: RootView(model: model))
            popover.contentViewController = hosting
        }
        popover.contentSize = NSSize(width: Theme.popoverWidth, height: height)
        model.route = .dashboard
        model.dashboardVisible = true        // publishes the latest state before the popover appears
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func closePopover() { if popover.isShown { popover.performClose(nil) } }

    func popoverDidClose(_ notification: Notification) {
        // Stop feeding SwiftUI: while closed only the status item is updated.
        model.dashboardVisible = false
        model.toast = nil
        // A pending "Quit X?" must not reappear (with a stale target) the next time the popover opens.
        model.confirmation = nil
        // Drop the whole SwiftUI tree: it is rebuilt in a few ms on the next open and frees ~40 MB meanwhile.
        popover.contentViewController = nil
        hosting = nil
    }
}
