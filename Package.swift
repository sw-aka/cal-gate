// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "cal-gate",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "cal-gate", targets: ["cal-gate"]),
        .executable(name: "cal-gate-human-bridge", targets: ["cal-gate-human-bridge"]),
        .executable(name: "CalGate", targets: ["CalGate"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0"),
    ],
    targets: [
        .target(name: "CalGateCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "CalGateEventKit", dependencies: ["CalGateCore"], linkerSettings: [.linkedFramework("EventKit")]),
        .target(name: "CalGateCalDAV", dependencies: ["CalGateCore"], linkerSettings: [.linkedFramework("Security")]),
        .target(name: "CalGateUI", dependencies: ["CalGateCore"]),
        .executableTarget(name: "cal-gate", dependencies: ["CalGateCore"]),
        .executableTarget(name: "cal-gate-human-bridge", dependencies: ["CalGateCore"]),
        .executableTarget(name: "CalGate", dependencies: ["CalGateCore", "CalGateEventKit", "CalGateCalDAV", "CalGateUI",
                                                         .product(name: "Sparkle", package: "Sparkle")],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
    ]
)
