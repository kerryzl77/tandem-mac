// swift-tools-version: 6.0
import PackageDescription

// The signed distribution excludes the evaluation runner and its desktop fixtures.
let evaluation: [Target.Dependency] = Context.environment["TANDEM_DISTRIBUTION"] == "1" ? [] : ["EvalKit"]
let package = Package(
    name: "Tandem",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "TandemApp", targets: ["TandemApp"]),
        .library(name: "TandemCapture", targets: ["TandemCapture"]),
        .library(name: "TandemSession", targets: ["TandemSession"]),
        .executable(name: "tandem-loop", targets: ["tandem-loop"]),
        .executable(name: "tandem-eval", targets: ["tandem-eval"]),
        .library(name: "TandemInput", targets: ["TandemInput"]),
        .library(name: "TandemCore", targets: ["TandemCore"]),
        .executable(name: "tandem-harness", targets: ["tandem-harness"]),
        .library(name: "TandemLive", targets: ["TandemLive"]),
        .executable(name: "tandem-spike", targets: ["tandem-spike"]),
        .executable(name: "tandem-fixture", targets: ["tandem-fixture"]),
    ],
    targets: [
        .binaryTarget(name: "LiveKitWebRTC", path: "Vendor/LiveKitWebRTC.xcframework.zip"),
        .target(name: "TandemCapture", dependencies: ["TandemInput", "TandemCore"]),
        .target(name: "TandemLive", dependencies: ["LiveKitWebRTC", "TandemCore", "TandemInput"]),
        .target(name: "TandemMemory"),
        .testTarget(name: "TandemMemoryTests", dependencies: ["TandemMemory"]),
        .target(name: "TandemSession", dependencies: ["TandemLive", "TandemCapture", "TandemCore", "TandemInput", "TandemMemory"]),
        .executableTarget(name: "tandem-loop", dependencies: ["TandemSession", "TandemLive", "TandemCore", "TandemInput"]),
        .target(name: "EvalKit", dependencies: ["TandemSession", "TandemLive", "TandemCore", "TandemInput"], path: "evals/Runner"),
        .executableTarget(name: "tandem-eval", dependencies: ["EvalKit"], path: "evals/CLI"),
        .testTarget(name: "EvalTests", dependencies: ["EvalKit"]),
        .executableTarget(name: "TandemApp", dependencies: ["TandemSession", "TandemLive", "TandemCapture",
                                                            "TandemInput", "TandemCore", "TandemMemory"] + evaluation),
        .target(name: "ClockSupport", dependencies: ["TandemCore"], path: "Tests/ClockSupport"),
        .testTarget(name: "TandemAppTests", dependencies: ["TandemApp","ClockSupport","TandemMemory"]),
        .target(name: "TandemInput"),
        .target(name: "TandemCore", dependencies: ["TandemInput"]),
        .executableTarget(name: "tandem-harness", dependencies: ["TandemCore", "TandemInput"]),
        .testTarget(name: "TandemInputTests", dependencies: ["TandemCore", "TandemInput"]),
        .target(name: "FixtureKit"),
        .executableTarget(name: "tandem-fixture", dependencies: ["FixtureKit"]),
        .executableTarget(name: "tandem-spike", dependencies: ["TandemLive", "TandemCapture", "FixtureKit", "TandemCore", "TandemInput"]),
        .testTarget(name: "TandemLiveTests", dependencies: ["ClockSupport", "TandemApp", "TandemLive", "TandemCapture", "TandemSession", "TandemInput", "TandemCore", "TandemMemory"]),
    ]
)
