import AppKit

/// PulseBar entry point. Accessory app: no Dock icon, lives in the menu bar.
@main
@MainActor
enum PulseBarApp {
    private static var delegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        Self.delegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
