import SwiftUI
import AppKit
import OptimizerCore
import UniformTypeIdentifiers

struct Card<Trailing: View, Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .kerning(0.6)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                trailing()
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
    }
}

extension Card where Trailing == EmptyView {
    init(title: String, symbol: String, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, symbol: symbol, trailing: { EmptyView() }, content: content)
    }
}

/// Small pill: colored dot (or symbol) + neutral text, readable on light and dark.
struct Badge: View, Equatable {
    let text: String
    let color: Color
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 8, weight: .bold)).foregroundStyle(color)
            } else {
                Circle().fill(color).frame(width: 6, height: 6)
            }
            Text(text).font(.system(size: 10, weight: .medium)).foregroundStyle(.primary.opacity(0.85))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(color.opacity(0.16)))
        .fixedSize()
    }
}

struct Sparkline: View, Equatable {
    let values: [Double]   // 0...1, oldest first
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let pts = Self.points(values, in: geo.size)
            ZStack {
                Self.area(pts, height: geo.size.height)
                    .fill(LinearGradient(colors: [color.opacity(0.30), color.opacity(0.03)], startPoint: .top, endPoint: .bottom))
                Self.line(pts)
                    .stroke(color, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            }
        }
        .accessibilityHidden(true)
    }

    private static func points(_ v: [Double], in size: CGSize) -> [CGPoint] {
        guard v.count > 1, size.width > 0 else { return [] }
        let step = size.width / CGFloat(v.count - 1)
        let h = size.height - 2
        return v.enumerated().map { i, x in
            CGPoint(x: CGFloat(i) * step, y: 1 + h * (1 - CGFloat(min(1, max(0, x)))))
        }
    }
    private static func line(_ pts: [CGPoint]) -> Path {
        var p = Path()
        guard let f = pts.first else { return p }
        p.move(to: f)
        for q in pts.dropFirst() { p.addLine(to: q) }
        return p
    }
    private static func area(_ pts: [CGPoint], height: CGFloat) -> Path {
        var p = line(pts)
        guard let f = pts.first, let l = pts.last else { return p }
        p.addLine(to: CGPoint(x: l.x, y: height))
        p.addLine(to: CGPoint(x: f.x, y: height))
        p.closeSubpath()
        return p
    }
}

struct HealthRing: View, Equatable {
    let score: Int
    var size: CGFloat = 44

    var body: some View {
        let c = Theme.healthColor(score)
        ZStack {
            Circle().stroke(Color.primary.opacity(0.10), lineWidth: 4.5)
            Circle()
                .trim(from: 0, to: CGFloat(max(0.02, min(1, Double(score) / 100))))
                .stroke(c, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(score)")
                .font(.system(size: size * 0.34, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel("Health score \(score) of 100")
    }
}

struct Segment: Equatable, Identifiable {
    let id: String
    let value: Double
    let color: Color
}

struct SegmentedBar: View, Equatable {
    let segments: [Segment]
    var height: CGFloat = 10

    var body: some View {
        GeometryReader { geo in
            let total = max(segments.map(\.value).reduce(0, +), 0.0001)
            let usable = geo.size.width - CGFloat(max(0, segments.count - 1))
            HStack(spacing: 1) {
                ForEach(segments) { s in
                    Rectangle().fill(s.color).frame(width: max(0, usable * CGFloat(s.value / total)))
                }
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: height / 2.5, style: .continuous))
    }
}

struct LegendItem: View {
    let color: Color
    let name: String
    let value: String
    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
                .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
            Text(name).font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer(minLength: 2)
            Text(value).font(.system(size: 11, weight: .medium)).monospacedDigit()
        }
    }
}

struct Stat: View {
    let label: String
    let value: String
    var symbol: String? = nil
    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary) }
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 11, weight: .medium)).monospacedDigit()
        }
        .lineLimit(1)
    }
}

struct BigValue: View {
    let value: String
    let caption: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.system(size: 24, weight: .semibold, design: .rounded)).monospacedDigit().lineLimit(1)
            Text(caption).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
        .fixedSize()
    }
}

/// App icons by bundle id / pid, cached so rows never hit NSRunningApplication on every refresh.
@MainActor
enum IconCache {
    private static var cache: [String: NSImage?] = [:]
    static let genericApp: NSImage = NSWorkspace.shared.icon(for: .applicationBundle)

    static func icon(pid: Int32, bundleID: String?) -> NSImage? {
        let key = bundleID ?? "pid-\(pid)"
        if let hit = cache[key] { return hit }
        if cache.count > 400 { cache.removeAll() }
        var img = NSRunningApplication(processIdentifier: pid)?.icon
        if img == nil, let bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            img = NSWorkspace.shared.icon(forFile: url.path)
        }
        cache[key] = .some(img)
        return img
    }
}

struct AppIcon: View {
    let pid: Int32
    let bundleID: String?
    let isApp: Bool
    var size: CGFloat = 22

    var body: some View {
        Group {
            if isApp, let img = IconCache.icon(pid: pid, bundleID: bundleID) {
                Image(nsImage: img).resizable().interpolation(.high)
            } else {
                if isApp {
                    Image(nsImage: IconCache.genericApp).resizable().interpolation(.high)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).fill(Color.primary.opacity(0.08))
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: size * 0.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(1)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Full-width segmented control (SwiftUI's segmented Picker hugs its content on macOS).
struct SegmentedPicker<T: Hashable>: View {
    let options: [(value: T, title: String)]
    @Binding var selection: T
    var height: CGFloat = 24

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { opt in
                let selected = opt.value == selection
                Button { selection = opt.value } label: {
                    Text(opt.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: height - 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(selected ? Color(nsColor: .controlColor) : Color.clear)
                                .shadow(color: .black.opacity(selected ? 0.18 : 0), radius: 1, y: 0.5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.08)))
    }
}
