import SwiftUI
import OptimizerCore

enum ProcSort: String, CaseIterable, Identifiable {
    case memory = "Memory", cpu = "CPU", swapped = "Swapped"
    var id: String { rawValue }
}

/// One row of the process list: a single process, or a GUI app with all of its helpers summed.
struct ProcRow: Identifiable, Equatable {
    struct ID: Hashable {
        var isApp: Bool
        var pid: Int32
        var start: Int
    }
    var id: ID
    var name: String
    var isApp: Bool
    var pid: Int32
    var bundleID: String?
    /// The app's own process (target for quit), or the process itself.
    var primary: ProcessIdentity?
    var members: [ProcessIdentity]
    var throttledMembers: [ProcessIdentity] = []
    var frozenMembers: [ProcessIdentity] = []
    /// PulseBar itself (or one of its own processes): shown, but never offered for throttle / freeze / quit.
    var isSelf: Bool
    var frontmost: Bool
    var footprint: UInt64
    var cpu: Double
    var swapped: UInt64

    var throttled: Int { throttledMembers.count }
    var frozen: Int { frozenMembers.count }
    var helperCount: Int { isApp ? max(0, members.count - 1) : 0 }

    func metric(_ s: ProcSort) -> Double {
        switch s { case .memory: return Double(footprint); case .cpu: return cpu; case .swapped: return Double(swapped) }
    }
    func text(_ s: ProcSort) -> String {
        switch s { case .memory: return Fmt.bytes(footprint); case .cpu: return UIFmt.cpu(cpu); case .swapped: return Fmt.bytes(swapped) }
    }

    // What the row's menu sends. An app row is the app plus every helper, and the engine already expands
    // `.freeze` / `.thaw` of an app's main process to that same group — so those are sent once, for the
    // main process, never once per member as well.

    var throttleActions: [OptimizationAction] {
        let done = Set(throttledMembers)
        return members.filter { !done.contains($0) }.map { .throttle($0) }
    }
    var unthrottleActions: [OptimizationAction] { throttledMembers.map { .unthrottle($0) } }
    var freezeActions: [OptimizationAction] {
        if isApp, let primary { return [.freeze(primary)] }
        let done = Set(frozenMembers)
        return members.filter { !done.contains($0) }.map { .freeze($0) }
    }
    var thawActions: [OptimizationAction] {
        if isApp, let primary, frozenMembers.contains(primary) { return [.thaw(primary)] }
        return frozenMembers.map { .thaw($0) }
    }

    static let ownPID = ProcessInfo.processInfo.processIdentifier

    static func build(_ procs: [ProcessSample], throttled: Set<ProcessIdentity>, frozen: Set<ProcessIdentity>,
                      sort: ProcSort, limit: Int = 8, ownPID: Int32 = ProcRow.ownPID) -> [ProcRow] {
        var rows: [ProcRow] = []
        rows.reserveCapacity(procs.count)
        var appIndex: [Int32: Int] = [:]
        for p in procs {
            // Processes of other users (root daemons, WindowServer…) cannot be measured without privileges:
            // the sampler reports them with zero usage, which means "unknown", not "0 B". They cannot be
            // managed either, so they are not ranked at all.
            guard p.isOwnedByCurrentUser else { continue }
            let isApp = p.appPID != 0
            let i: Int
            if isApp, let existing = appIndex[p.appPID] {
                i = existing
            } else {
                i = rows.count
                if isApp { appIndex[p.appPID] = i }
                rows.append(ProcRow(id: ID(isApp: isApp, pid: isApp ? p.appPID : p.pid, start: isApp ? 0 : Int(p.identity.startTime)),
                                    name: isApp ? (p.appName ?? p.name) : p.name, isApp: isApp,
                                    pid: isApp ? p.appPID : p.pid, bundleID: p.bundleID, primary: nil, members: [],
                                    isSelf: (isApp ? p.appPID : p.pid) == ownPID, frontmost: false,
                                    footprint: 0, cpu: 0, swapped: 0))
            }
            if !isApp || p.pid == p.appPID {
                rows[i].primary = p.identity
                if isApp, let n = p.appName { rows[i].name = n }
            }
            rows[i].members.append(p.identity)
            if p.pid == ownPID { rows[i].isSelf = true }
            rows[i].frontmost = rows[i].frontmost || p.isFrontmost
            rows[i].footprint += p.footprintBytes
            rows[i].cpu += p.cpuPercent
            rows[i].swapped += p.nonResidentBytes
            if !throttled.isEmpty, throttled.contains(p.identity) { rows[i].throttledMembers.append(p.identity) }
            if !frozen.isEmpty, frozen.contains(p.identity) { rows[i].frozenMembers.append(p.identity) }
        }
        rows.sort {
            let a = $0.metric(sort), b = $1.metric(sort)
            if a != b { return a > b }
            return $0.pid != $1.pid ? $0.pid < $1.pid : $0.id.start < $1.id.start
        }
        // Nothing to rank by (e.g. "Swapped" when nothing is swapped): do not pad the list with zero rows.
        return Array(rows.prefix(limit).prefix { $0.metric(sort) > 0 || $0.throttled > 0 || $0.frozen > 0 })
    }
}

struct ProcessesCard: View, Equatable {
    let processes: [ProcessSample]
    let throttled: Set<ProcessIdentity>
    let frozen: Set<ProcessIdentity>
    let model: AppModel
    @State private var sort: ProcSort

    init(processes: [ProcessSample], throttled: Set<ProcessIdentity>, frozen: Set<ProcessIdentity>, model: AppModel,
         initialSort: ProcSort = .memory) {
        self.processes = processes; self.throttled = throttled; self.frozen = frozen; self.model = model
        _sort = State(initialValue: initialSort)
    }

    static func == (a: Self, b: Self) -> Bool {
        a.processes == b.processes && a.throttled == b.throttled && a.frozen == b.frozen
    }

    var body: some View {
        let rows = ProcRow.build(processes, throttled: throttled, frozen: frozen, sort: sort)
        let top = max(rows.first?.metric(sort) ?? 1, 0.0001)
        Card(title: "Processes", symbol: "list.bullet.rectangle") {
            Text("Yours · top \(rows.count) · apps include helpers").font(.system(size: 10)).foregroundStyle(.tertiary)
                .help("Processes of other users and of the system cannot be measured or managed without administrator rights, so they are not listed.")
        } content: {
            SegmentedPicker(options: ProcSort.allCases.map { ($0, $0.rawValue) }, selection: $sort, height: 22)
                .accessibilityLabel("Sort by")
            VStack(spacing: 2) {
                ForEach(rows) { row in
                    ProcessRowView(row: row, sort: sort, fraction: row.metric(sort) / top, model: model)
                }
                if rows.isEmpty {
                    Text(processes.isEmpty ? "Waiting for the first sample…" : sort == .swapped ? "Nothing is compressed or swapped right now." : "Nothing to show.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                }
            }
            if sort == .swapped {
                Text("Memory that is not in RAM right now: compressed or swapped to disk.")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ProcessRowView: View {
    let row: ProcRow
    let sort: ProcSort
    let fraction: Double
    let model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            AppIcon(pid: row.pid, bundleID: row.bundleID, isApp: row.isApp)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(row.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if row.throttled > 0 { Badge(text: "Throttled", color: .orange, symbol: "bolt.fill") }
                    if row.frozen > 0 { Badge(text: "Frozen", color: .cyan, symbol: "snowflake") }
                }
                Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(row.text(sort))
                .font(.system(size: 12, weight: .medium)).monospacedDigit()
                .frame(minWidth: 58, alignment: .trailing)
            if !row.isSelf {
                Menu { actions } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .frame(width: 20)
                .accessibilityLabel("Actions for \(row.name)")
            } else {
                // PulseBar never offers to throttle, pause or quit itself from its own list.
                Color.clear.frame(width: 20, height: 1)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(alignment: .leading) {
            GeometryReader { geo in
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(0.09))
                    .frame(width: max(0, geo.size.width * CGFloat(min(1, max(0, fraction)))))
            }
        }
        .contentShape(Rectangle())
        .contextMenu { if !row.isSelf { actions } }
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts: [String] = []
        if row.isApp {
            if row.helperCount > 0 { parts.append("\(row.helperCount) helper\(row.helperCount == 1 ? "" : "s")") }
            else { parts.append("App") }
        } else {
            parts.append("pid \(row.pid)")
        }
        if row.frontmost { parts.append("frontmost") }
        if row.isSelf { parts.append("this app") }
        switch sort {
        case .memory: parts.append("\(UIFmt.cpu(row.cpu)) CPU")
        case .cpu, .swapped: parts.append(Fmt.bytes(row.footprint))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var actions: some View {
        let n = row.members.count
        let suffix = n > 1 ? " (\(n) processes)" : ""
        if row.throttled > 0 {
            Button("Restore Normal Priority") { model.run(row.unthrottleActions) }
        }
        if row.throttled < n {
            Button("Throttle to Efficiency Cores" + suffix) { model.run(row.throttleActions) }
        }
        if row.frozen > 0 {
            Button("Thaw") { model.run(row.thawActions) }
        }
        if row.frozen < n {
            Button("Freeze (Pause)" + suffix) { model.run(row.freezeActions) }
        }
        if let primary = row.primary {
            Divider()
            if row.isApp {
                Button("Quit…") { model.request(.quitApp(primary, relaunch: false)) }
                Button("Quit & Relaunch…") { model.request(.quitApp(primary, relaunch: true)) }
            } else {
                Button("Quit…") { model.request(.terminate(primary, force: false)) }
            }
            Button("Force Quit…", role: .destructive) { model.request(.terminate(primary, force: true)) }
        }
    }
}
