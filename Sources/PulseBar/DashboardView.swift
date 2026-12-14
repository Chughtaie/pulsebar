import SwiftUI
import AppKit
import OptimizerCore

/// Popover root: dashboard or the storage cleaner, plus the shared confirmation dialog.
struct RootView: View {
    @ObservedObject var model: AppModel
    /// `false` renders the full content without a scroll view (snapshots).
    var scrolls = true
    var initialSort: ProcSort = .memory

    var body: some View {
        Group {
            switch model.route {
            case .dashboard: DashboardView(model: model, scrolls: scrolls, initialSort: initialSort)
            case .cleaner: CleanerView(model: model, cleaner: model.cleaner, scrolls: scrolls)
            }
        }
        .frame(width: Theme.popoverWidth)
        .alert(model.confirmation?.title ?? "",
               isPresented: Binding(get: { model.confirmation != nil }, set: { if !$0 { model.confirmation = nil } }),
               presenting: model.confirmation) { c in
            Button(c.confirmTitle, role: c.destructive ? .destructive : nil) { c.perform() }
            Button("Cancel", role: .cancel) {}
        } message: { c in
            Text(c.message)
        }
    }
}

struct DashboardView: View {
    @ObservedObject var model: AppModel
    let scrolls: Bool
    let initialSort: ProcSort

    var body: some View {
        VStack(spacing: 0) {
            HeaderView(score: model.state.healthScore,
                       managed: model.state.throttled.count + model.state.frozen.count,
                       worst: model.state.recommendations.map(\.severity).filter { $0 >= .warning }.max(),
                       mode: $model.settings.mode, optimizing: model.optimizing, toast: model.toast,
                       onOptimize: { model.optimizeNow() }, onDismissToast: { model.toast = nil })
            Divider()
            if scrolls {
                ScrollView(.vertical) { cards }
            } else {
                cards
            }
            Divider()
            FooterView(onSettings: { model.openSettings() })
        }
    }

    private var cards: some View {
        let s = model.state
        return VStack(spacing: 10) {
            if !s.recommendations.isEmpty {
                RecommendationsSection(recommendations: s.recommendations, onAction: { model.request($0) }).equatable()
            }
            CPUCard(cpu: s.snapshot.cpu, history: s.history.cpu).equatable()
            MemoryCard(memory: s.snapshot.memory, history: s.history.memory).equatable()
            SwapCard(memory: s.snapshot.memory, history: s.history.swap).equatable()
            StorageCard(disk: s.snapshot.disk, onScan: {
                model.route = .cleaner
                Task { await model.cleaner.scan() }
            }).equatable()
            ProcessesCard(processes: s.snapshot.processes, throttled: s.throttled, frozen: s.frozen, model: model,
                          initialSort: initialSort).equatable()
            ActivitySection(activity: s.activity, managedCount: s.throttled.count + s.frozen.count,
                            onRestoreAll: { model.restoreAll() }).equatable()
        }
        .padding(12)
    }
}

struct HeaderView: View {
    let score: Int
    let managed: Int
    var worst: Severity? = nil
    @Binding var mode: OptimizerMode
    let optimizing: Bool
    let toast: Toast?
    let onOptimize: () -> Void
    let onDismissToast: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 11) {
                HealthRing(score: score)
                VStack(alignment: .leading, spacing: 2) {
                    Text("PulseBar").font(.system(size: 15, weight: .bold))
                    Text(status).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                Button(action: onOptimize) {
                    HStack(spacing: 5) {
                        if optimizing {
                            ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 12, height: 12)
                        } else {
                            Image(systemName: "bolt.fill").font(.system(size: 10, weight: .bold))
                        }
                        Text("Optimize Now")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(optimizing)
                .help("Throttle background CPU hogs right now. Reversible.")
            }
            SegmentedPicker(options: OptimizerMode.allCases.map { ($0, $0.title) }, selection: $mode)
                .help(mode.explanation)
                .accessibilityLabel("Mode")
            if let toast {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: toast.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(toast.success ? Color.green : Color.orange)
                        .font(.system(size: 12))
                    Text(toast.text).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(action: onDismissToast) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss")
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var status: String {
        var s = Theme.healthLabel(score, worst: worst)
        if managed > 0 { s += " · \(managed) tamed" }
        return s
    }
}

struct FooterView: View {
    let onSettings: () -> Void
    var body: some View {
        HStack {
            Button(action: onSettings) { Label("Settings…", systemImage: "gearshape") }
                .keyboardShortcut(",", modifiers: .command)
            Spacer()
            Button { NSApp.terminate(nil) } label: { Label("Quit PulseBar", systemImage: "power") }
                .keyboardShortcut("q", modifiers: .command)
                .help("Quitting restores every throttled or frozen process")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}
