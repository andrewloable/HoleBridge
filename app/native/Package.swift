// swift-tools-version:5.9
// VPN mode's network stack for the iOS packet tunnel extension (app/ios/PacketTunnel). The same sources and defines as
// CMakeLists.txt, which builds them for Android.
import PackageDescription

let taskSystem = "netstack/third-part/hev-task-system"
// The vendored sources only work with headers as plain text, not as Clang modules, and are not ours to fix a warning in.
let vendored: [CSetting] = [.unsafeFlags(["-fno-modules", "-Wno-shorten-64-to-32"])]
let lwipDefines: [CSetting] = [.define("FD_SET_DEFINED"), .define("SOCKLEN_T_DEFINED")]

let package = Package(
    name: "HoleBridgeTun",
    platforms: [.iOS(.v15)],
    products: [.library(name: "HoleBridgeTun", type: .static, targets: ["HoleBridgeTun"])],
    targets: [
        .target(
            name: "HevTaskSystem",
            path: taskSystem,
            exclude: ["src/arch"],
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("src"),
                .define("ENABLE_STACK_OVERFLOW_DETECTION"),
                .define("ENABLE_MEMALLOC_SLICE"),
                .define("ENABLE_IO_SPLICE_SYSCALL"),
                .define("CONFIG_STACK_BACKEND", to: "STACK_MMAP"),
                .define("CONFIG_STACK_OVERFLOW_DETECTION", to: "1"),
                .define("CONFIG_MEMALLOC_SLICE_ALIGN", to: "16"),
                .define("CONFIG_MEMALLOC_SLICE_MAX_SIZE", to: "4096"),
                .define("CONFIG_MEMALLOC_SLICE_MAX_COUNT", to: "1000"),
                .define("CONFIG_SCHED_CLOCK", to: "CLOCK_NONE"),
            ] + vendored
        ),
        .target(
            name: "HevLwip",
            path: "netstack/third-part/lwip",
            exclude: ["src/include/lwip/init.h.cmake.in"],
            sources: ["src"],
            publicHeadersPath: "src/include",
            cSettings: [.headerSearchPath("src/ports/include")] + vendored + lwipDefines
        ),
        .target(
            name: "HevYaml",
            path: "netstack/third-part/yaml",
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("src"),
                .define("YAML_VERSION_MAJOR", to: "0"),
                .define("YAML_VERSION_MINOR", to: "2"),
                .define("YAML_VERSION_PATCH", to: "5"),
                .define("YAML_VERSION_STRING", to: "\"0.2.5\""),
            ] + vendored
        ),
        .target(
            name: "HoleBridgeTun",
            dependencies: ["HevTaskSystem", "HevLwip", "HevYaml"],
            path: ".",
            // hev-jni.c is Android's. The rbtree and list code is the same as in HevTaskSystem, and Xcode links objects,
            // not archives, so a second copy would clash.
            exclude: [
                "netstack/src/hev-jni.c", "netstack/src/core/src/hev-rbtree.c", "netstack/src/misc/hev-list.c",
                "netstack/src/core/LICENSE", "netstack/src/core/README.md",
            ],
            sources: ["netstack/src", "tun/holebridge_tun.c"],
            publicHeadersPath: "tun/include",
            cSettings: [
                .headerSearchPath("netstack/src"),
                .headerSearchPath("netstack/src/misc"),
                .headerSearchPath("netstack/src/core/include"),
                .headerSearchPath("netstack/third-part/lwip/src/ports/include"),
                .define("ENABLE_LIBRARY"),
            ] + vendored + lwipDefines
        ),
    ]
)
