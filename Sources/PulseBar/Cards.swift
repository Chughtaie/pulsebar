import SwiftUI
import OptimizerCore

// MARK: - CPU

struct CPUCard: View, Equatable {
    let cpu: CPUSnapshot
    let history: [Double]

    var body: some View {
        Card(title: "CPU", symbol: "cpu") {
            Badge(text: Theme.label(cpu.thermal), color: Theme.color(cpu.thermal), symbol: "thermometer.medium")
                .help("Thermal state")
        } content: {
            HStack(alignment: .center, spacing: 12) {
                BigValue(value: Fmt.percent(cpu.totalUsage),
                         caption: "User \(Fmt.percent(cpu.userUsage)) · System \(Fmt.percent(cpu.systemUsage))")
                Sparkline(values: history, color: .accentColor).frame(height: 38)
            }
            if !cpu.perCore.isEmpty { cores }
            HStack(spacing: 6) {
                Stat(label: "Load", value: cpu.loadAverage.prefix(3).map { String(format: "%.2f", $0) }.joined(separator: "  "))
                Spacer()
                Text("1 · 5 · 15 min").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
    }

    /// Bars shrink on machines with many cores so both groups always fit one row.
    private var barWidth: CGFloat {
        let n = CGFloat(max(1, cpu.perCore.count))
        return max(4, min(16, (300 - n * 3) / n))
    }

    private var cores: some View {
        let groups: [(CoreKind, String, Color)] = [(.performance, "Performance", Theme.performance),
                                                   (.efficiency, "Efficiency", Theme.efficiency),
                                                   (.unknown, "Cores", Color.accentColor)]
        return HStack(alignment: .bottom, spacing: 16) {
            ForEach(groups, id: \.0) { kind, name, color in
                let list = cpu.perCore.filter { $0.kind == kind }
                if !list.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .bottom, spacing: 3) {
                            ForEach(list) { c in CoreBar(usage: c.usage, color: color, barWidth: barWidth) }
                        }
                        Text("\(name) ×\(list.count)").font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

struct CoreBar: View {
    let usage: Double
    let color: Color
    var barWidth: CGFloat = 14
    // Deliberately not animated: eight bars easing for 0.35 s re-rendered the dashboard at 60 fps on every sample.
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(Color.primary.opacity(0.08))
                RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(color)
                    .frame(height: max(2, geo.size.height * CGFloat(min(1, max(0, usage)))))
            }
        }
        .frame(width: barWidth, height: 30)
        .accessibilityHidden(true)
    }
}

// MARK: - Memory

struct MemoryCard: View, Equatable {
    let memory: MemorySnapshot
    let history: [Double]

    var body: some View {
        Card(title: "Memory", symbol: "memorychip") {
            Badge(text: "Pressure: \(Theme.label(memory.pressure))", color: Theme.color(memory.pressure))
        } content: {
            HStack(alignment: .center, spacing: 12) {
                BigValue(value: Fmt.percent(memory.usedFraction),
                         caption: "\(Fmt.bytes(memory.used)) of \(Fmt.bytes(memory.total))")
                Sparkline(values: history, color: Theme.memApp).frame(height: 38)
            }
            SegmentedBar(segments: [
                Segment(id: "app", value: Double(memory.appMemory), color: Theme.memApp),
                Segment(id: "wired", value: Double(memory.wired), color: Theme.memWired),
                Segment(id: "comp", value: Double(memory.compressed), color: Theme.memCompressed),
                Segment(id: "cache", value: Double(memory.cachedFiles), color: Theme.memCached),
                Segment(id: "free", value: Double(memory.free), color: Theme.memFree),
            ])
            .accessibilityHidden(true)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
                GridRow {
                    LegendItem(color: Theme.memApp, name: "App", value: Fmt.bytes(memory.appMemory))
                    LegendItem(color: Theme.memWired, name: "Wired", value: Fmt.bytes(memory.wired))
                }
                GridRow {
                    LegendItem(color: Theme.memCompressed, name: "Compressed", value: Fmt.bytes(memory.compressed))
                    LegendItem(color: Theme.memCached, name: "Cached files", value: Fmt.bytes(memory.cachedFiles))
                }
                GridRow {
                    LegendItem(color: Theme.memFree, name: "Free", value: Fmt.bytes(memory.free))
                    Color.clear.frame(height: 1)
                }
            }
        }
    }
}

// MARK: - Swap

struct SwapCard: View, Equatable {
    let memory: MemorySnapshot
    let history: [Double]

    var body: some View {
        Card(title: "Swap", symbol: "arrow.left.arrow.right.square") {
            if memory.swapOutRate > 1024 || memory.swapInRate > 1024 {
                Badge(text: "Active", color: .orange, symbol: "arrow.up.arrow.down")
            }
        } content: {
            HStack(alignment: .center, spacing: 12) {
                BigValue(value: Fmt.bytes(memory.swapUsed),
                         caption: memory.swapTotal == 0 ? "No swap allocated" : "of \(Fmt.bytes(memory.swapTotal)) allocated")
                Sparkline(values: history, color: .purple).frame(height: 38)
            }
            HStack(spacing: 14) {
                Stat(label: "Out", value: UIFmt.rate(memory.swapOutRate), symbol: "arrow.up")
                Stat(label: "In", value: UIFmt.rate(memory.swapInRate), symbol: "arrow.down")
                Spacer()
            }
            Text("Swap is freed when the apps holding it quit — relaunch the heaviest ones below.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Storage

struct StorageCard: View, Equatable {
    let disk: DiskSnapshot
    let onScan: () -> Void

    static func == (a: StorageCard, b: StorageCard) -> Bool { a.disk == b.disk }

    var body: some View {
        let used = disk.total > disk.available ? disk.total - disk.available : 0
        Card(title: "Storage", symbol: "internaldrive") {
            Text("\(Fmt.percent(disk.usedFraction)) used").font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
            Button("Scan for junk…", action: onScan).controlSize(.small)
        } content: {
            SegmentedBar(segments: [
                Segment(id: "used", value: Double(used), color: Theme.loadColor(disk.usedFraction)),
                Segment(id: "free", value: Double(disk.available), color: Theme.memFree),
            ])
            .accessibilityHidden(true)
            HStack {
                Stat(label: "Used", value: Fmt.bytes(used))
                Spacer()
                Stat(label: "Available", value: Fmt.bytes(disk.available))
            }
            HStack(spacing: 14) {
                Stat(label: "Read", value: UIFmt.rate(disk.readBytesPerSec), symbol: "arrow.down.doc")
                Stat(label: "Write", value: UIFmt.rate(disk.writeBytesPerSec), symbol: "arrow.up.doc")
                Spacer(minLength: 0)
            }

        }
    }
}

// MARK: - Recommendations

struct RecommendationsSection: View, Equatable {
    let recommendations: [Recommendation]
    let onAction: (OptimizationAction) -> Void

    static func == (a: Self, b: Self) -> Bool { a.recommendations == b.recommendations }

    var body: some View {
        VStack(spacing: 8) {
            ForEach(recommendations) { rec in
                RecommendationRow(rec: rec, onAction: onAction)
            }
        }
    }
}

struct RecommendationRow: View {
    let rec: Recommendation
    let onAction: (OptimizationAction) -> Void

    var body: some View {
        let color = Theme.color(rec.severity)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: Theme.symbol(rec.severity))
                .font(.system(size: 15))
                .foregroundStyle(color)
                .frame(width: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(rec.title).font(.system(size: 12.5, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Text(rec.detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let action = rec.action {
                    HStack(spacing: 8) {
                        Button(rec.actionTitle ?? "Fix") { onAction(action) }
                            .controlSize(.small)
                        if case .purgeFileCache = action {
                            Label("Asks for an admin password", systemImage: "lock.fill")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(color.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(color.opacity(0.28), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Activity

struct ActivitySection: View, Equatable {
    let activity: [ActivityEntry]
    let managedCount: Int
    let onRestoreAll: () -> Void
    @AppStorage("activityExpanded") private var expanded = true

    static func == (a: Self, b: Self) -> Bool { a.activity == b.activity && a.managedCount == b.managedCount }

    var body: some View {
        Card(title: "Activity", symbol: "clock.arrow.circlepath") {
            if managedCount > 0 {
                Button("Restore all (\(managedCount))", action: onRestoreAll).controlSize(.small)
                    .help("Un-throttle and thaw everything PulseBar has touched")
            }
            Button { expanded.toggle() } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(expanded ? "Collapse activity" : "Expand activity")
        } content: {
            if expanded {
                if activity.isEmpty {
                    Text("Nothing yet. Actions PulseBar takes — automatic or yours — are listed here.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(activity.prefix(12)) { ActivityRow(entry: $0) }
                        if activity.count > 12 {
                            Text("\(activity.count - 12) older entries").font(.system(size: 10)).foregroundStyle(.tertiary)
                        }
                    }
                }
            } else {
                Text(activity.first.map { "Latest: \($0.title)" } ?? "No activity yet")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

struct ActivityRow: View {
    let entry: ActivityEntry
    private static let time: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .short; return f
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: entry.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(entry.success ? Color.green : Color.red)
                .padding(.top, 1.5)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(entry.title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                    if entry.automatic { Badge(text: "Auto", color: .blue, symbol: "sparkles") }
                }
                Text(entry.detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Text(Self.time.string(from: entry.date)).font(.system(size: 10)).monospacedDigit().foregroundStyle(.tertiary)
        }
    }
}
