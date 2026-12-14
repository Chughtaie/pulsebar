import AppKit
import SwiftUI
import OptimizerCore

// Live CPU and memory widgets that sit on the desktop (above the wallpaper and icons, below every app window).

struct WidgetData: Equatable {
    var user = 0.0, system = 0.0                 // 0...1
    var userHistory: [Double] = []
    var systemHistory: [Double] = []
    var memoryHistory: [Double] = []             // used fraction, 0...1
    var pressure: PressureLevel = .normal
    var total: UInt64 = 0, used: UInt64 = 0, cached: UInt64 = 0, swapUsed: UInt64 = 0
    var time = Date()
    static let cap = 150

    mutating func ingest(_ s: SystemSnapshot) {
        func push(_ a: inout [Double], _ v: Double) {
            a.append(min(1, max(0, v)))
            if a.count > Self.cap { a.removeFirst(a.count - Self.cap) }
        }
        user = s.cpu.userUsage; system = s.cpu.systemUsage
        push(&userHistory, user); push(&systemHistory, system)
        push(&memoryHistory, s.memory.usedFraction)
        pressure = s.memory.pressure
        total = s.memory.total; used = s.memory.used; cached = s.memory.cachedFiles; swapUsed = s.memory.swapUsed
        time = s.timestamp
    }
}

@MainActor
final class WidgetModel: ObservableObject {
    @Published var data = WidgetData()
}

@MainActor
final class DesktopWidgetController {
    static let defaultsKey = "pulsebar.desktopWidgets"
    static var enabledByDefault: Bool { UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true }

    private let model = WidgetModel()
    private var pending = WidgetData()
    private var panels: [NSPanel] = []
    private var lastStamp = Date.distantPast
    var onHide: () -> Void = {}
    var onOpenSettings: () -> Void = {}

    private(set) var enabled = false

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        if on {
            if panels.isEmpty { build() }
            model.data = pending
            panels.forEach { $0.orderFront(nil) }
        } else {
            panels.forEach { $0.orderOut(nil) }
        }
    }

    /// Called for every engine state; history keeps accumulating while hidden so the charts are full when shown.
    func update(_ state: EngineState) {
        let s = state.snapshot
        guard s.timestamp != lastStamp, s.memory.total > 0 else { return }
        lastStamp = s.timestamp
        pending.ingest(s)
        if enabled { model.data = pending }
    }

    private func build() {
        let size = NSSize(width: 344, height: 158)
        let cpu = makePanel(AnyView(CPUWidgetView(model: model)), name: "PulseBarWidgetCPU", size: size, slot: 0)
        let mem = makePanel(AnyView(MemoryWidgetView(model: model)), name: "PulseBarWidgetMemory", size: size, slot: 1)
        panels = [cpu, mem]
    }

    private func makePanel(_ view: AnyView, name: String, size: NSSize, slot: Int) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.isExcludedFromWindowsMenu = true

        let host = DraggableHostingView(rootView: view.environment(\.colorScheme, .dark))
        host.sizingOptions = []          // the panel, not the content, decides the size
        host.frame = NSRect(origin: .zero, size: size)
        let menu = NSMenu()
        let hide = NSMenuItem(title: "Hide Desktop Widgets", action: #selector(MenuTarget.fire(_:)), keyEquivalent: "")
        let settings = NSMenuItem(title: "PulseBar Settings…", action: #selector(MenuTarget.fire(_:)), keyEquivalent: "")
        let hideTarget = MenuTarget { [weak self] in self?.onHide() }
        let settingsTarget = MenuTarget { [weak self] in self?.onOpenSettings() }
        hide.target = hideTarget; settings.target = settingsTarget
        hide.representedObject = hideTarget; settings.representedObject = settingsTarget   // keep targets alive
        menu.addItem(hide); menu.addItem(settings)
        host.menu = menu
        panel.contentView = host

        // Default spot: top-right of the main screen, stacked. A position the user dragged to wins.
        if let vf = NSScreen.main?.visibleFrame {
            let x = vf.maxX - size.width - 20
            let y = vf.maxY - 20 - size.height - CGFloat(slot) * (size.height + 14)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
        panel.setFrameAutosaveName(name)
        if panel.frame.size != size { panel.setContentSize(size) }
        // If the saved spot is no longer on any screen (display unplugged), fall back to the default.
        if !NSScreen.screens.contains(where: { $0.frame.intersects(panel.frame) }), let vf = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: vf.maxX - size.width - 20,
                                         y: vf.maxY - 20 - size.height - CGFloat(slot) * (size.height + 14)))
        }
        return panel
    }
}

private final class MenuTarget: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire(_ sender: Any?) { action() }
}

private final class DraggableHostingView<V: View>: NSHostingView<V> {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Views

private enum WidgetStyle {
    static let system = Color(red: 0.96, green: 0.36, blue: 0.34)
    static let user = Color(red: 0.42, green: 0.74, blue: 0.98)
    static let secondary = Color.white.opacity(0.55)
    static let rule = Color.white.opacity(0.16)
    static func pressure(_ p: PressureLevel) -> Color {
        switch p {
        case .normal: return Color(red: 0.36, green: 0.78, blue: 0.38)
        case .warning: return Color(red: 0.96, green: 0.78, blue: 0.22)
        case .critical: return Color(red: 0.96, green: 0.33, blue: 0.30)
        }
    }
    static let timeFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .medium; return f
    }()
}

private struct WidgetChrome<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(white: 0.14).opacity(0.93)))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
            .foregroundStyle(.white)
    }
}

private struct WidgetRow: View {
    var label: String
    var value: String
    var color: Color = .white
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).font(.system(size: 13)).lineLimit(1).fixedSize()
            Spacer(minLength: 4)
            Text(value).font(.system(size: 13).monospacedDigit()).foregroundStyle(color).lineLimit(1).fixedSize()
        }
    }
}

private struct WidgetRule: View {
    var body: some View { Rectangle().fill(WidgetStyle.rule).frame(height: 1) }
}

private struct WidgetFooter: View {
    var time: Date
    var body: some View {
        Text("Live · \(WidgetStyle.timeFormatter.string(from: time))")
            .font(.system(size: 9, weight: .medium).monospacedDigit())
            .foregroundStyle(WidgetStyle.secondary)
            .frame(maxWidth: .infinity)
    }
}

private struct WidgetTitle: View {
    var text: String
    var body: some View {
        VStack(spacing: 5) {
            Text(text).font(.system(size: 10, weight: .semibold)).tracking(0.6)
                .foregroundStyle(WidgetStyle.secondary).frame(maxWidth: .infinity)
            WidgetRule()
        }
    }
}

/// Filled line charts, newest sample at the right edge. `series` are drawn back to front.
private struct AreaChart: View {
    var series: [(values: [Double], color: Color)]
    var capacity: Int = WidgetData.cap
    var body: some View {
        Canvas { ctx, size in
            for s in series where s.values.count > 1 {
                let step = size.width / CGFloat(max(1, capacity - 1))
                let x0 = size.width - CGFloat(s.values.count - 1) * step
                var line = Path()
                for (i, v) in s.values.enumerated() {
                    let p = CGPoint(x: x0 + CGFloat(i) * step, y: size.height - CGFloat(v) * (size.height - 1) - 0.5)
                    if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
                }
                var fill = line
                fill.addLine(to: CGPoint(x: size.width, y: size.height))
                fill.addLine(to: CGPoint(x: x0, y: size.height))
                fill.closeSubpath()
                ctx.fill(fill, with: .color(s.color.opacity(0.55)))
                ctx.stroke(line, with: .color(s.color), lineWidth: 1)
            }
        }
        .drawingGroup()
    }
}

struct CPUWidgetView: View {
    @ObservedObject var model: WidgetModel
    private func pct(_ v: Double) -> String { String(format: "%.2f%%", max(0, v) * 100) }
    var body: some View {
        let d = model.data
        // The chart stacks user on top of system, so the top edge is total load.
        let total = zip(d.userHistory, d.systemHistory).map { min(1, $0 + $1) }
        WidgetChrome {
            HStack(spacing: 12) {
                VStack(spacing: 7) {
                    WidgetRow(label: "System:", value: pct(d.system), color: WidgetStyle.system)
                    WidgetRule()
                    WidgetRow(label: "User:", value: pct(d.user), color: WidgetStyle.user)
                    WidgetRule()
                    WidgetRow(label: "Idle:", value: pct(1 - d.user - d.system))
                    Spacer(minLength: 0)
                    WidgetFooter(time: d.time)
                }
                .frame(width: 140)
                Rectangle().fill(WidgetStyle.rule).frame(width: 1)
                VStack(spacing: 6) {
                    WidgetTitle(text: "CPU LOAD")
                    AreaChart(series: [(total, WidgetStyle.user), (d.systemHistory, WidgetStyle.system)])
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("CPU load: system \(pct(d.system)), user \(pct(d.user))")
    }
}

struct MemoryWidgetView: View {
    @ObservedObject var model: WidgetModel
    private func gb(_ b: UInt64) -> String { String(format: "%.2f GB", Double(b) / 1_073_741_824) }
    var body: some View {
        let d = model.data
        WidgetChrome {
            HStack(spacing: 12) {
                VStack(spacing: 6) {
                    WidgetTitle(text: "MEMORY PRESSURE")
                    AreaChart(series: [(d.memoryHistory, WidgetStyle.pressure(d.pressure))])
                }
                .frame(width: 118)
                Rectangle().fill(WidgetStyle.rule).frame(width: 1)
                VStack(spacing: 6) {
                    WidgetRow(label: "Physical Memory:", value: gb(d.total))
                    WidgetRule()
                    WidgetRow(label: "Memory Used:", value: gb(d.used))
                    WidgetRule()
                    WidgetRow(label: "Cached Files:", value: gb(d.cached))
                    WidgetRule()
                    WidgetRow(label: "Swap Used:", value: gb(d.swapUsed))
                    Spacer(minLength: 0)
                    WidgetFooter(time: d.time)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Memory: \(gb(d.used)) of \(gb(d.total)) used, swap \(gb(d.swapUsed))")
    }
}
