// swift-tools-version: 6.0
import PackageDescription
import Foundation

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

// PULSE_ONLY=metrics|engine|app restricts the package to one slice so parallel work
// on other slices can't break your build. Unset = everything.
let only = ProcessInfo.processInfo.environment["PULSE_ONLY"]

var targets: [Target] = [
    // Shared models + protocols only.
    .target(name: "OptimizerCore", path: "Sources/OptimizerCore", swiftSettings: v5),
]
var products: [Product] = []

if only == nil || only == "metrics" {
    // Mach / sysctl / libproc sampling.
    targets.append(.target(name: "SystemMetrics", dependencies: ["OptimizerCore"], path: "Sources/SystemMetrics", swiftSettings: v5))
    targets.append(.testTarget(name: "SystemMetricsTests", dependencies: ["SystemMetrics"], path: "Tests/SystemMetricsTests", swiftSettings: v5))
}
if only == nil || only == "engine" {
    // Policy, action executor, storage cleaner, settings store, engine.
    targets.append(.target(name: "OptimizerEngine", dependencies: ["OptimizerCore"], path: "Sources/OptimizerEngine", swiftSettings: v5))
    targets.append(.testTarget(name: "OptimizerEngineTests", dependencies: ["OptimizerEngine"], path: "Tests/OptimizerEngineTests", swiftSettings: v5))
}
if only == nil {
    // Menu bar app, fully wired.
    targets.append(.executableTarget(name: "PulseBar", dependencies: ["OptimizerCore", "SystemMetrics", "OptimizerEngine"],
                                     path: "Sources/PulseBar", swiftSettings: v5))
    products.append(.executable(name: "PulseBar", targets: ["PulseBar"]))
}
if only == "app" {
    // UI slice: builds against the contracts only, with PULSE_PREVIEW defined (mock engine).
    targets.append(.executableTarget(name: "PulseBar", dependencies: ["OptimizerCore"], path: "Sources/PulseBar",
                                     swiftSettings: v5 + [.define("PULSE_PREVIEW")]))
    products.append(.executable(name: "PulseBar", targets: ["PulseBar"]))
}

let package = Package(name: "PulseBar", platforms: [.macOS(.v14)], products: products, targets: targets)
