// swift-tools-version: 6.2
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .treatAllWarnings(as: .error),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("ImmutableWeakCaptures"),
]

// Decoding, demuxing and pixel copying build as for Release in every configuration: unoptimised, a Debug build
// decodes 1080p 10-bit `VP9` at about 30 frames a second instead of 440. These flags come after a Debug build's
// `-O0` and `-Onone`, so they win. SwiftPM takes unsafe flags only from a root or local package, as this one is.
let optimised: [SwiftSetting] = swiftSettings + [.unsafeFlags(["-O"])]

// The vendored decoders are unmodified upstream sources; VendorManifest.json lists every file and the configuration
// that produced the generated ones, and Scripts/verify_vendor.py checks them. `-Os` is Xcode's Release level; `-O2`
// was 5 to 10 percent faster at 2160p for 230 KB more in each binary.
let releaseBuild: [CSetting] = [.define("NDEBUG"), .unsafeFlags(["-Os"])]

let dav1dSources = [
    "generated/bitdepth",
    "upstream/src/arm/cpu.c", "upstream/src/cdf.c", "upstream/src/cpu.c", "upstream/src/ctx.c", "upstream/src/data.c",
    "upstream/src/decode.c", "upstream/src/dequant_tables.c", "upstream/src/getbits.c", "upstream/src/intra_edge.c",
    "upstream/src/itx_1d.c", "upstream/src/lf_mask.c", "upstream/src/lib.c", "upstream/src/log.c",
    "upstream/src/mem.c", "upstream/src/msac.c", "upstream/src/obu.c", "upstream/src/pal.c",
    "upstream/src/picture.c", "upstream/src/qm.c", "upstream/src/ref.c", "upstream/src/refmvs.c",
    "upstream/src/scan.c", "upstream/src/tables.c", "upstream/src/thread_task.c", "upstream/src/warpmv.c",
    "upstream/src/wedge.c",
    "upstream/src/arm/64/cdef.S", "upstream/src/arm/64/cdef16.S", "upstream/src/arm/64/filmgrain.S",
    "upstream/src/arm/64/filmgrain16.S", "upstream/src/arm/64/ipred.S", "upstream/src/arm/64/ipred16.S",
    "upstream/src/arm/64/itx.S", "upstream/src/arm/64/itx16.S", "upstream/src/arm/64/lf_mask.S",
    "upstream/src/arm/64/loopfilter.S", "upstream/src/arm/64/loopfilter16.S", "upstream/src/arm/64/looprestoration.S",
    "upstream/src/arm/64/looprestoration16.S", "upstream/src/arm/64/looprestoration_common.S",
    "upstream/src/arm/64/mc.S", "upstream/src/arm/64/mc16.S", "upstream/src/arm/64/mc16_sve.S",
    "upstream/src/arm/64/mc_dotprod.S", "upstream/src/arm/64/msac.S", "upstream/src/arm/64/refmvs.S",
]

let package = Package(
    name: "MediaImport",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [.library(name: "MediaImport", targets: ["MediaImport"])],
    targets: [
        .target(
            name: "CLibVPX",
            exclude: ["LICENSE.libvpx", "PATENTS.libvpx"],
            sources: ["upstream", "generated/vpx_config.c"],
            cSettings: releaseBuild + [.headerSearchPath("upstream"), .headerSearchPath("generated")]),
        .target(
            name: "CDav1d",
            exclude: ["LICENSE.dav1d"],
            sources: dav1dSources,
            cSettings: releaseBuild + [
                .headerSearchPath("upstream"), .headerSearchPath("upstream/src"),
                .headerSearchPath("upstream/include"), .headerSearchPath("include/dav1d"),
                .headerSearchPath("generated"),
            ]),
        .target(
            name: "CVorbis",
            exclude: ["LICENSE.libogg", "LICENSE.libvorbis"],
            sources: ["upstream"],
            cSettings: releaseBuild + [
                .headerSearchPath("upstream/libvorbis/lib"),
                // libvorbis stores longs in ints throughout; upstream builds without this warning.
                .disableWarning("shorten-64-to-32"),
            ]),
        .target(name: "WebMDemux", swiftSettings: optimised),
        .target(
            name: "MediaImport", dependencies: ["WebMDemux", "CLibVPX", "CDav1d", "CVorbis"],
            swiftSettings: optimised),
        .testTarget(
            name: "MediaImportTests", dependencies: ["MediaImport"], exclude: ["make_fixtures.py"],
            resources: [.copy("Fixtures")],
            swiftSettings: swiftSettings),
        .testTarget(
            name: "WebMDemuxTests", dependencies: ["WebMDemux"], exclude: ["FixtureScripts"], resources: [.copy("Fixtures")],
            swiftSettings: swiftSettings),
    ]
)
