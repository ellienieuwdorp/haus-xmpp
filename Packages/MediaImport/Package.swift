// swift-tools-version: 6.2
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .treatAllWarnings(as: .error),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
]

let package = Package(
    name: "MediaImport",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [.library(name: "MediaImport", targets: ["MediaImport"])],
    targets: [
        .target(name: "WebMDemux", swiftSettings: swiftSettings),
        .target(name: "MediaImport", dependencies: ["WebMDemux"], swiftSettings: swiftSettings),
        .testTarget(
            name: "WebMDemuxTests", dependencies: ["WebMDemux"], exclude: ["FixtureScripts"], resources: [.copy("Fixtures")],
            swiftSettings: swiftSettings
        ),
    ]
)
