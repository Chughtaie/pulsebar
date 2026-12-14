import AppKit
import SwiftUI
import OptimizerCore

/// `--snapshot <dir>`: renders the UI offscreen to PNG files in light and dark appearance, then exits.
@MainActor
enum Snapshotter {
    static func run(directory: String) {
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Task { @MainActor in
            let engine = EngineFactory.make(.snapshot)
            let model = AppModel(engine: engine)
            engine.start()
            #if !PULSE_PREVIEW
            try? await Task.sleep(nanoseconds: 3_500_000_000)   // let the real sampler produce deltas
            #endif
            model.dashboardVisible = true
            model.refreshFromEngine()
            var written: [String] = []
            func save(_ rep: NSBitmapImageRep?, _ name: String) {
                guard let data = rep?.representation(using: .png, properties: [:]) else { return }
                let url = dir.appendingPathComponent(name)
                try? data.write(to: url)
                written.append(url.path)
            }
            for dark in [false, true] {
                let tag = dark ? "dark" : "light"
                model.route = .dashboard
                model.toast = nil
                save(render(RootView(model: model, scrolls: false), dark: dark), "dashboard-full-\(tag).png")
                model.toast = Toast(text: "Optimized: 2 actions applied. Throttled swift-frontend and more.", success: true)
                save(render(RootView(model: model, scrolls: true).frame(height: Theme.popoverMaxHeight), dark: dark), "popover-\(tag).png")
                model.toast = nil
                save(render(RootView(model: model, scrolls: false, initialSort: .swapped), dark: dark), "dashboard-swapped-\(tag).png")

                model.route = .cleaner
                await model.cleaner.scan()
                save(render(RootView(model: model, scrolls: false), dark: dark), "cleaner-\(tag).png")
                model.cleaner.phase = .done(CleanResult(freedBytes: 14_300_000_000, removedCount: 9,
                                                        failures: ["Spotify: cache is in use — quit Spotify and try again."]))
                save(render(RootView(model: model, scrolls: false), dark: dark), "cleaner-done-\(tag).png")
                model.cleaner.phase = .idle

                save(render(SettingsView(model: model).frame(height: 1500), dark: dark), "settings-\(tag).png")

                if dark { save(widgetSnapshot(model.latest.snapshot), "widgets.png") }
                save(StatusRenderer.bitmap(StatusDisplay.make(state: model.latest, settings: model.settings), dark: dark), "statusitem-\(tag).png")
                var all = model.settings
                all.menuBarMetrics = [.pressureDot, .cpu, .memory, .swap, .disk]
                save(StatusRenderer.bitmap(StatusDisplay.make(state: model.latest, settings: all), dark: dark), "statusitem-all-\(tag).png")
            }
            engine.stop()
            EngineFactory.cleanUpSnapshotFiles()
            for p in written { print(p) }
            exit(0)
        }
    }

    static func widgetSnapshot(_ snap: SystemSnapshot) -> NSBitmapImageRep? {
        let wm = WidgetModel()
        var d = WidgetData(); d.ingest(snap)
        // One real sample is not a chart: fill the history with a plausible wobble around it.
        var u: [Double] = [], sy: [Double] = [], m: [Double] = []
        let memNow: Double = snap.memory.usedFraction
        for i in 0..<WidgetData.cap {
            let x = Double(i)
            let wobbleU: Double = 0.7 + 0.6 * abs(sin(x * 0.9)) * abs(cos(x * 0.23))
            let wobbleS: Double = 0.7 + 0.5 * abs(sin(x * 1.3))
            u.append(max(0.01, d.user * wobbleU))
            sy.append(max(0.01, d.system * wobbleS))
            m.append(memNow + (i < 60 ? 0.04 : 0))
        }
        d.userHistory = u; d.systemHistory = sy; d.memoryHistory = m
        wm.data = d
        let pair = VStack(spacing: 14) {
            CPUWidgetView(model: wm).frame(width: 344, height: 158)
            MemoryWidgetView(model: wm).frame(width: 344, height: 158)
        }
        .padding(16)
        .background(Color(red: 0.35, green: 0.45, blue: 0.6))
        return render(pair, dark: true)
    }

    static func render<V: View>(_ view: V, dark: Bool) -> NSBitmapImageRep? {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = view
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
        let host = NSHostingView(rootView: root)
        host.appearance = appearance
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 400, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        window.setContentSize(size)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        host.layoutSubtreeIfNeeded()
        // Always 2x so the PNGs are sharp regardless of the display the tool happens to run on.
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * scale),
                                         pixelsHigh: Int(host.bounds.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        window.close()
        return rep
    }
}
