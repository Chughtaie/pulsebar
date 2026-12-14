import AppKit
import ServiceManagement
import SwiftUI
import OptimizerCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var engine: OptimizerEngineProtocol?
    private var model: AppModel?
    private var status: StatusItemController?
    private var settingsWindow: SettingsWindowController?
    private var widgets: DesktopWidgetController?
    private var signalSources: [DispatchSourceSignal] = []
    private var lockFD: Int32 = -1
    private var stopped = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot") {
            let dir = args.indices.contains(i + 1) ? args[i + 1] : "snapshots"
            Snapshotter.run(directory: dir)   // renders offscreen and exits; never touches the menu bar
            return
        }
        guard acquireSingleInstanceLock() else {
            NSLog("PulseBar is already running — exiting.")
            exit(0)
        }
        installMainMenu()

        let engine = EngineFactory.make(.app(monitorOnly: args.contains("--monitor-only")))
        let model = AppModel(engine: engine)
        let status = StatusItemController(model: model)
        let settingsWindow = SettingsWindowController(model: model)
        let widgets = DesktopWidgetController()
        model.onStatusInputsChange = { [weak status, weak widgets] state, settings in
            status?.update(state: state, settings: settings)
            widgets?.update(state)
        }
        model.onDesktopWidgetsChange = { [weak widgets] on in widgets?.setEnabled(on) }
        widgets.onHide = { [weak model] in model?.desktopWidgetsEnabled = false }
        widgets.onOpenSettings = { [weak model] in model?.openSettings() }
        self.widgets = widgets
        model.openSettings = { [weak status, weak settingsWindow] in
            status?.closePopover()
            settingsWindow?.show()
        }
        self.engine = engine; self.model = model; self.status = status; self.settingsWindow = settingsWindow

        installSignalHandlers()
        engine.start()
        model.refreshFromEngine()
        if !args.contains("--no-widgets") { widgets.setEnabled(model.desktopWidgetsEnabled) }

        if args.contains("--enable-login-item") {
            // Used by Scripts/install.sh --login: same registration as the Settings toggle.
            do { try SMAppService.mainApp.register() } catch { NSLog("PulseBar login item: %@", error.localizedDescription) }
            let ok = SMAppService.mainApp.status == .enabled
            try? (ok ? "enabled" : "failed").write(toFile: NSTemporaryDirectory() + "pulsebar-login-item.txt", atomically: true, encoding: .utf8)
        }
        if args.contains("--open-popover") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { status.showPopover() }
        }
        if args.contains("--verbose") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NSLog("PulseBar status item: %@", status.debugDescription) }
        }
        if args.contains("--open-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { settingsWindow.show() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { shutdown() }

    /// Double-clicking the app (Finder, Spotlight, Launchpad) while it is already running: there is no
    /// Dock icon or window, so show the dashboard under the menu bar item instead of doing nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        status?.showPopover()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Restores every throttled / frozen process. Idempotent.
    private func shutdown() {
        guard !stopped else { return }
        stopped = true
        engine?.stop()
    }

    // MARK: Signals — `kill <pid>` must also restore processes before exit.

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.shutdown()
                    exit(0)
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    // MARK: Single instance

    private func acquireSingleInstanceLock() -> Bool {
        if let id = Bundle.main.bundleIdentifier {
            let me = ProcessInfo.processInfo.processIdentifier
            if NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != me }) {
                return false
            }
        }
        // Also covers bare executables (no bundle id): an advisory lock held for the process lifetime.
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let path = dir.appendingPathComponent("com.pulsebar.app.lock").path
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return false }
        lockFD = fd
        return true
    }

    // MARK: Menu (accessory apps show no menu bar, but key equivalents still route through it)

    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettingsFromMenu), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit PulseBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let windowItem = NSMenuItem(); main.addItem(windowItem)
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = window
        NSApp.mainMenu = main
    }

    @objc private func openSettingsFromMenu() { model?.openSettings() }
}
