import SwiftUI
import AppKit
import ServiceManagement
import OptimizerCore

@MainActor
final class LaunchAtLogin: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var error: String?

    init() { refresh() }

    func refresh() { enabled = SMAppService.mainApp.status == .enabled }

    func set(_ on: Bool) {
        error = nil
        guard Notifier.isRealAppBundle else {
            error = "Launch at login only works when PulseBar runs from PulseBar.app (build it with Scripts/build_app.sh)."
            return
        }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            self.error = "Could not \(on ? "enable" : "disable") launch at login: \(error.localizedDescription)"
        }
        refresh()
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @StateObject private var login = LaunchAtLogin()
    @State private var newProtected = ""
    @State private var confirmPurge = false

    private var s: Binding<OptimizerSettings> { $model.settings }

    var body: some View {
        Form {
            general
            cpu
            memory
            storage
            menuBar
            protected
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .alert("Free the file cache?", isPresented: $confirmPurge) {
            Button("Continue") { model.run([.purgeFileCache]) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("macOS will ask for an administrator password, then runs /usr/sbin/purge. Cached files are simply re-read from disk when needed.")
        }
    }

    // MARK: Sections

    private var general: some View {
        Section {
            Picker("Mode", selection: s.mode) {
                ForEach(OptimizerMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Text(model.settings.mode.explanation).font(.callout).foregroundStyle(.secondary)
            LabeledContent("Sample every") {
                Stepper(value: s.sampleInterval, in: 1...10, step: 1) {
                    Text("\(Int(model.settings.sampleInterval)) s").monospacedDigit()
                }
            }
            Toggle("Notifications", isOn: s.notificationsEnabled)
            Toggle("Show live CPU and memory widgets on the desktop", isOn: $model.desktopWidgetsEnabled)
            Toggle("Launch at login", isOn: Binding(get: { login.enabled }, set: { login.set($0) }))
            if let e = login.error {
                Text(e).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("General")
        } footer: {
            Text("Notifications are sent when memory pressure rises, a critical recommendation appears, or PulseBar acts automatically — at most one per kind every 10 minutes.")
        }
    }

    private var cpu: some View {
        Section {
            Toggle("Throttle sustained background CPU hogs", isOn: s.autoThrottleCPU)
            LabeledContent("CPU threshold") {
                HStack {
                    Slider(value: s.cpuHogPercent, in: 20...400, step: 10).frame(width: 190)
                    Text("\(Int(model.settings.cpuHogPercent))%").monospacedDigit().frame(width: 48, alignment: .trailing)
                }
            }
            .disabled(!model.settings.autoThrottleCPU)
            LabeledContent("Sustained for") {
                Stepper(value: s.cpuHogSustainSeconds, in: 5...600, step: 5) {
                    Text("\(Int(model.settings.cpuHogSustainSeconds)) s").monospacedDigit()
                }
            }
            .disabled(!model.settings.autoThrottleCPU)
        } header: {
            Text("CPU")
        } footer: {
            Text("100% is one full core. Throttling moves a process to the efficiency cores at low I/O priority; it is undone automatically when the process calms down, and always when PulseBar quits. The frontmost app is never throttled.")
        }
    }

    private var memory: some View {
        Section {
            LabeledContent("Flag apps using more than") {
                HStack {
                    Slider(value: Binding(get: { Double(model.settings.memoryHogBytes) / 1e9 },
                                          set: { model.settings.memoryHogBytes = UInt64(($0 * 2).rounded() / 2 * 1e9) }),
                           in: 0.5...16).frame(width: 190)
                    Text(String(format: "%.1f GB", Double(model.settings.memoryHogBytes) / 1e9)).monospacedDigit()
                        .frame(width: 60, alignment: .trailing)
                }
            }
            LabeledContent("Apps that may be frozen") {
                Menu("Add Running App") {
                    let apps = runningApps()
                    if apps.isEmpty { Text("No other apps running") }
                    ForEach(apps, id: \.bundleID) { app in
                        Button(app.name) { model.settings.freezableBundleIDs.append(app.bundleID) }
                    }
                }
                .fixedSize()
            }
            if model.settings.freezableBundleIDs.isEmpty {
                Text("None. PulseBar never freezes an app you have not listed here.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(model.settings.freezableBundleIDs, id: \.self) { id in
                HStack(spacing: 8) {
                    AppIcon(pid: -1, bundleID: id, isApp: true, size: 18)
                    Text(Self.appName(bundleID: id))
                    Text(id).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    removeButton { model.settings.freezableBundleIDs.removeAll { $0 == id } }
                }
            }
            LabeledContent("File cache") {
                Button("Free file cache (admin)…") { confirmPurge = true }
            }
        } header: {
            Text("Memory")
        } footer: {
            Text("Freezing pauses a background app (SIGSTOP) in Aggressive mode while memory pressure is high, and resumes it when you switch to it or pressure eases. Freeing the file cache rarely helps: macOS releases it by itself when apps need memory.")
        }
    }

    private var storage: some View {
        Section {
            LabeledContent("Warn when free space is below") {
                HStack {
                    Slider(value: s.lowDiskFraction, in: 0.02...0.30, step: 0.01).frame(width: 190)
                    Text(Fmt.percent(model.settings.lowDiskFraction)).monospacedDigit().frame(width: 48, alignment: .trailing)
                }
            }
            Toggle("Automatically clean caches when space is low", isOn: s.autoCleanCaches)
            if model.settings.autoCleanCaches {
                Label("PulseBar will permanently delete caches, logs and developer leftovers without asking when free space drops below the threshold. Items belonging to running apps are skipped.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent("Only items untouched for") {
                Stepper(value: s.autoCleanMinAgeDays, in: 1...90) {
                    Text("\(model.settings.autoCleanMinAgeDays) day\(model.settings.autoCleanMinAgeDays == 1 ? "" : "s")").monospacedDigit()
                }
            }
            .disabled(!model.settings.autoCleanCaches)
        } header: {
            Text("Storage")
        } footer: {
            Text("Automatic cleaning is off by default. Manual cleaning from the dashboard always shows what will be deleted first.")
        }
    }

    private var menuBar: some View {
        Section {
            let enabled = model.settings.menuBarMetrics
            ForEach(Array(enabled.enumerated()), id: \.element) { index, metric in
                HStack {
                    Toggle(metric.title, isOn: Binding(get: { true }, set: { _ in model.settings.menuBarMetrics.removeAll { $0 == metric } }))
                    Spacer()
                    Button { move(index, by: -1) } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0).accessibilityLabel("Move \(metric.title) left")
                    Button { move(index, by: 1) } label: { Image(systemName: "chevron.down") }
                        .disabled(index == enabled.count - 1).accessibilityLabel("Move \(metric.title) right")
                }
                .buttonStyle(.borderless)
            }
            ForEach(MenuBarMetric.allCases.filter { !enabled.contains($0) }, id: \.self) { metric in
                Toggle(metric.title, isOn: Binding(get: { false }, set: { _ in model.settings.menuBarMetrics.append(metric) }))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Menu Bar")
        } footer: {
            Text("Checked items appear in the menu bar from left to right in this order.")
        }
    }

    private var protected: some View {
        Section {
            ForEach(model.settings.protectedNames, id: \.self) { name in
                HStack {
                    Image(systemName: "shield.lefthalf.filled").foregroundStyle(.secondary)
                    Text(name)
                    Spacer()
                    removeButton { model.settings.protectedNames.removeAll { $0 == name } }
                }
            }
            HStack {
                TextField("Process name or bundle id", text: $newProtected, prompt: Text("e.g. Logic Pro or com.apple.logic10"))
                    .labelsHidden()
                    .onSubmit(addProtected)
                Button("Add", action: addProtected)
                    .disabled(newProtected.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Never Touch")
        } footer: {
            Text("Processes and apps listed here are never throttled or frozen automatically.")
        }
    }

    // MARK: Helpers

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "minus.circle.fill").foregroundStyle(.secondary) }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove")
    }

    private func move(_ index: Int, by delta: Int) {
        var m = model.settings.menuBarMetrics
        let j = index + delta
        guard m.indices.contains(index), m.indices.contains(j) else { return }
        m.swapAt(index, j)
        model.settings.menuBarMetrics = m
    }

    private func addProtected() {
        let n = newProtected.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        if !model.settings.protectedNames.contains(n) { model.settings.protectedNames.append(n) }
        newProtected = ""
    }

    private func runningApps() -> [(name: String, bundleID: String)] {
        let mine = Bundle.main.bundleIdentifier
        let existing = Set(model.settings.freezableBundleIDs)
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (name: String, bundleID: String)? in
                guard let id = app.bundleIdentifier, id != mine, !existing.contains(id), seen.insert(id).inserted else { return nil }
                return (app.localizedName ?? id, id)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func appName(bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: AppModel

    init(model: AppModel) { self.model = model }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(model: model))
            let w = NSWindow(contentViewController: host)
            w.title = "PulseBar Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 520, height: 640))
            w.contentMinSize = NSSize(width: 520, height: 360)
            w.contentMaxSize = NSSize(width: 520, height: 2000)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // Drop the SwiftUI tree so a closed settings window costs nothing.
        window = nil
    }
}
