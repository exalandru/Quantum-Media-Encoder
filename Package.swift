// swift-tools-version: 6.0
import PackageDescription

// Pure SwiftPM, no third-party dependency (nothing checks this automatically). The one package it takes is the suite's own QuantumKit, consumed by path (ADR 0004), and only
// its Foundation-only QuantumUpdates product (the "update available" check): no model store, no SwiftUI.
// QMECore holds everything testable without a window (probe, recipe, pipeline);
// QMEBench is the internal golden binary driving the same engine; the future
// SwiftUI app is a third facade over QMECore, never a fork of it.
let package = Package(
    name: "QuantumMediaEncoder",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QMECore", targets: ["QMECore"]),
        .executable(name: "qmebench", targets: ["QMEBench"]),
        // The GUI product is NOT named `qme`: that name is reserved for the future CLI.
        // The bundle executable is still called QME (see Makefile / Info.plist).
        .executable(name: "QMEApp", targets: ["QMEApp"]),
    ],
    dependencies: [
        .package(path: "../QuantumKit"),
    ],
    targets: [
        .target(name: "QMECore"),
        // Pure GUI logic (folder scan, import selection, job/preset stores, geometry rules): no SwiftUI.
        .target(name: "QMEAppModel", dependencies: ["QMECore"]),
        .executableTarget(name: "QMEBench", dependencies: ["QMECore"]),
        .executableTarget(name: "QMEApp", dependencies: ["QMECore", "QMEAppModel", .product(name: "QuantumUpdates", package: "QuantumKit")]),
        .testTarget(name: "QMECoreTests", dependencies: ["QMECore"], exclude: ["Fixtures"]),
        .testTarget(name: "QMEAppTests", dependencies: ["QMEAppModel", "QMECore"]),
    ]
)
