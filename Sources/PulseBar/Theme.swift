import SwiftUI
import AppKit
import OptimizerCore

enum Theme {
    static let popoverWidth: CGFloat = 380
    static let popoverMaxHeight: CGFloat = 640
    static let cardRadius: CGFloat = 10

    static let performance = Color.blue
    static let efficiency = Color.teal

    static let memApp = Color.blue
    static let memWired = Color.orange
    static let memCompressed = Color.purple
    static let memCached = Color.gray
    static let memFree = Color.primary.opacity(0.10)

    static func color(_ p: PressureLevel) -> Color {
        switch p { case .normal: return .green; case .warning: return .yellow; case .critical: return .red }
    }
    static func nsColor(_ p: PressureLevel) -> NSColor {
        switch p { case .normal: return .systemGreen; case .warning: return .systemYellow; case .critical: return .systemRed }
    }
    static func label(_ p: PressureLevel) -> String {
        switch p { case .normal: return "Normal"; case .warning: return "Warning"; case .critical: return "Critical" }
    }
    static func color(_ s: Severity) -> Color {
        switch s { case .info: return .blue; case .warning: return .orange; case .critical: return .red }
    }
    static func symbol(_ s: Severity) -> String {
        switch s {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "exclamationmark.octagon.fill"
        }
    }
    static func color(_ t: ThermalLevel) -> Color {
        switch t { case .nominal: return .green; case .fair: return .yellow; case .serious: return .orange; case .critical: return .red }
    }
    static func label(_ t: ThermalLevel) -> String {
        switch t { case .nominal: return "Cool"; case .fair: return "Warm"; case .serious: return "Hot"; case .critical: return "Critical" }
    }
    static func healthColor(_ score: Int) -> Color {
        score >= 75 ? .green : score >= 50 ? .yellow : score >= 25 ? .orange : .red
    }
    /// Wording tracks the score, and is never more reassuring than the worst open recommendation.
    static func healthLabel(_ score: Int, worst: Severity? = nil) -> String {
        var level = score >= 85 ? 0 : score >= 65 ? 1 : score >= 40 ? 2 : 3
        if let worst {
            if worst == .warning { level = max(level, 1) }
            if worst == .critical { level = max(level, 2) }
        }
        return ["Running well", "Under some strain", "Struggling", "Critical"][level]
    }
    /// Usage color for a 0...1 load value.
    static func loadColor(_ v: Double) -> Color { v >= 0.9 ? .red : v >= 0.7 ? .orange : .accentColor }
}

extension OptimizerMode {
    var title: String {
        switch self { case .monitorOnly: return "Monitor"; case .balanced: return "Balanced"; case .aggressive: return "Aggressive" }
    }
    var explanation: String {
        switch self {
        case .monitorOnly: return "Only watches. Nothing is changed automatically."
        case .balanced: return "Moves sustained background CPU hogs to efficiency cores. Fully reversible."
        case .aggressive: return "Lower thresholds, and pauses the apps you allow while memory pressure is high."
        }
    }
}

extension MenuBarMetric {
    var title: String {
        switch self {
        case .pressureDot: return "Memory pressure dot"
        case .cpu: return "CPU"
        case .memory: return "Memory"
        case .swap: return "Swap"
        case .disk: return "Free storage"
        }
    }
}

extension CleanCategory {
    var title: String {
        switch self {
        case .appCaches: return "App Caches"
        case .logs: return "Logs"
        case .xcodeDerivedData: return "Xcode Derived Data"
        case .xcodeDeviceSupport: return "Xcode Device Support"
        case .simulatorCaches: return "Simulator Caches"
        case .developerToolCaches: return "Developer Tool Caches"
        case .trash: return "Trash"
        }
    }
    var symbol: String {
        switch self {
        case .appCaches: return "square.stack.3d.up"
        case .logs: return "doc.text"
        case .xcodeDerivedData: return "hammer"
        case .xcodeDeviceSupport: return "iphone"
        case .simulatorCaches: return "ipad.and.iphone"
        case .developerToolCaches: return "wrench.and.screwdriver"
        case .trash: return "trash"
        }
    }
}

enum UIFmt {
    static func rate(_ bytesPerSec: Double) -> String { Fmt.bytes(UInt64(max(0, bytesPerSec))) + "/s" }
    static func cpu(_ percent: Double) -> String {
        percent < 9.95 ? String(format: "%.1f%%", max(0, percent)) : String(format: "%.0f%%", percent)
    }
    /// Compact value for the menu bar, e.g. "14.1G", "512M", "0".
    /// Available disk space in decimal GB, the way Finder reports it.
    static func freeSpace(_ b: UInt64) -> String {
        let gb = Double(b) / 1_000_000_000
        if gb >= 999.5 { return String(format: "%.1fT", gb / 1000) }
        if gb >= 99.95 { return String(format: "%.0fG", gb) }
        return String(format: "%.1fG", gb)
    }
    static func compactBytes(_ b: UInt64) -> String {
        let gb = Double(b) / 1_073_741_824
        if gb >= 99.95 { return String(format: "%.0fG", gb) }
        if gb >= 0.95 { return String(format: "%.1fG", gb) }
        let mb = Double(b) / 1_048_576
        if mb >= 1 { return String(format: "%.0fM", mb) }
        return "0"
    }
}
