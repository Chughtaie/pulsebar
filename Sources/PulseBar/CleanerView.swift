import SwiftUI
import OptimizerCore

struct CleanerView: View {
    let model: AppModel
    @ObservedObject var cleaner: CleanerModel
    var scrolls = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { model.route = .dashboard } label: { Label("Dashboard", systemImage: "chevron.left") }
                    .buttonStyle(.borderless)
                Spacer()
                Text("Clean Up Storage").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { Task { await cleaner.scan() } } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .disabled(cleaner.phase == .scanning || cleaner.phase == .cleaning)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 14).padding(.vertical, 11)
            Divider()
            content
        }
    }

    @ViewBuilder private var content: some View {
        switch cleaner.phase {
        case .idle, .scanning:
            busy("Measuring caches, logs and developer junk…")
        case .cleaning:
            busy("Deleting selected items…")
        case .results:
            if cleaner.items.isEmpty {
                placeholder(symbol: "sparkles", title: "Nothing to clean", detail: "No caches, logs or developer leftovers worth removing were found.")
            } else {
                results
            }
        case .done(let result):
            done(result)
        }
    }

    private func busy(_ text: String) -> some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.regular)
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 260, maxHeight: scrolls ? .infinity : 260)
    }

    private func placeholder(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 30)).foregroundStyle(.secondary)
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 260, maxHeight: scrolls ? .infinity : 260)
    }

    private var results: some View {
        VStack(spacing: 0) {
            let list = VStack(spacing: 10) {
                ForEach(cleaner.grouped, id: \.category) { group in
                    CleanCategoryCard(category: group.category, items: group.items, cleaner: cleaner)
                }
                Text("Items marked “In use” belong to an app that is running. They are left unchecked; cleaning them is safe but the app may rebuild them immediately.")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            if scrolls { ScrollView { list } } else { list }
            Divider()
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(cleaner.selected.count) of \(cleaner.items.count) selected").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(Fmt.bytes(cleaner.selectedBytes)).font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                }
                Spacer()
                Button("Clean…") { confirm() }
                    .buttonStyle(.borderedProminent)
                    .disabled(cleaner.selected.isEmpty)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
    }

    private func confirm() {
        let items = cleaner.selectedItems.sorted { $0.sizeBytes > $1.sizeBytes }
        let n = items.count
        let size = Fmt.bytes(cleaner.selectedBytes)
        let names = items.prefix(3).map(\.displayName).joined(separator: ", ") + (n > 3 ? " and \(n - 3) more" : "")
        model.confirmation = Confirmation(
            title: "Delete \(n) item\(n == 1 ? "" : "s")?",
            message: "This permanently deletes \(names) — \(size) in total. It cannot be undone. Caches are rebuilt by apps as needed.",
            confirmTitle: "Delete \(size)", destructive: true,
            perform: { Task { await cleaner.clean() } })
    }

    private func done(_ r: CleanResult) -> some View {
        let body = VStack(spacing: 12) {
            Image(systemName: r.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 34))
                .foregroundStyle(r.failures.isEmpty ? Color.green : Color.orange)
            Text("Freed \(Fmt.bytes(r.freedBytes))").font(.system(size: 20, weight: .semibold, design: .rounded))
            Text("\(r.removedCount) item\(r.removedCount == 1 ? "" : "s") removed"
                 + (r.failures.isEmpty ? "" : " · \(r.failures.count) could not be removed"))
                .font(.system(size: 12)).foregroundStyle(.secondary)
            if !r.failures.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(r.failures.enumerated()), id: \.offset) { _, f in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 10)).foregroundStyle(.red).padding(.top, 2)
                            Text(f).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.red.opacity(0.08)))
            }
            HStack {
                Button("Scan Again") { Task { await cleaner.scan() } }
                Button("Done") { model.route = .dashboard }.buttonStyle(.borderedProminent)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        return Group {
            if scrolls { ScrollView { body } } else { body }
        }
    }
}

struct CleanCategoryCard: View {
    let category: CleanCategory
    let items: [CleanableItem]
    @ObservedObject var cleaner: CleanerModel

    var body: some View {
        let total = items.map(\.sizeBytes).reduce(0, +)
        let selectedCount = items.filter { cleaner.selected.contains($0.id) }.count
        Card(title: category.title, symbol: category.symbol) {
            Text(Fmt.bytes(total)).font(.system(size: 11, weight: .semibold)).monospacedDigit()
            Button(selectedCount == items.count ? "None" : "All") {
                cleaner.setCategory(items, on: selectedCount != items.count)
            }
            .buttonStyle(.borderless).font(.system(size: 11))
            .frame(minWidth: 30, alignment: .trailing)
        } content: {
            VStack(spacing: 6) {
                ForEach(items) { item in
                    HStack(spacing: 8) {
                        Toggle(isOn: Binding(get: { cleaner.selected.contains(item.id) }, set: { _ in cleaner.toggle(item) })) {
                            HStack(spacing: 6) {
                                Text(item.displayName).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                                if item.inUse { Badge(text: "In use", color: .orange) }
                            }
                        }
                        .toggleStyle(.checkbox)
                        Spacer(minLength: 4)
                        if let d = item.lastModified {
                            Text(Self.age(d)).font(.system(size: 10)).foregroundStyle(.tertiary)
                        }
                        Text(Fmt.bytes(item.sizeBytes)).font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                            .frame(minWidth: 56, alignment: .trailing)
                    }
                    .help(item.url.path)
                }
            }
        }
    }

    static func age(_ date: Date) -> String {
        let days = Int(Date().timeIntervalSince(date) / 86_400)
        if days <= 0 { return "today" }
        if days == 1 { return "1 day ago" }
        if days < 60 { return "\(days) days ago" }
        return "\(days / 30) months ago"
    }
}
