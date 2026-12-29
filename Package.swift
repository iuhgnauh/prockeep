// swift-tools-version: 6.0
import Foundation
import PackageDescription

let developerFrameworksSearchPaths: [String] = {
    var candidates = [
        "/Library/Developer/CommandLineTools/Library/Developer/Frameworks",
        "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Frameworks"
    ]
    if let envDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] {
        candidates.insert("\(envDir)/Platforms/MacOSX.platform/Developer/Library/Frameworks", at: 0)
        candidates.insert("\(envDir)/Developer/Frameworks", at: 1)
    }
    return candidates.filter { path in
        FileManager.default.fileExists(atPath: "\(path)/Testing.framework")
    }
}()

let testingSearchFlags: [String] = developerFrameworksSearchPaths.flatMap { ["-F", $0] }

let releaseSwiftSettings: [SwiftSetting] = [
    .unsafeFlags(["-Osize"], .when(configuration: .release))
]

let releaseLinkerSettings: [LinkerSetting] = [
    .unsafeFlags(["-Xlinker", "-dead_strip", "-Xlinker", "-no_exported_symbols"], .when(configuration: .release))
]

let testSwiftSettings: [SwiftSetting] = testingSearchFlags.isEmpty ? [] : [
    .unsafeFlags(testingSearchFlags)
]

let testLinkerSettings: [LinkerSetting] = {
    guard !developerFrameworksSearchPaths.isEmpty else { return [] }
    var flags = testingSearchFlags + ["-framework", "Testing"]
    for fwPath in developerFrameworksSearchPaths {
        flags += ["-Xlinker", "-rpath", "-Xlinker", fwPath]
        let usrLib = URL(fileURLWithPath: fwPath)
            .deletingLastPathComponent()
            .appendingPathComponent("usr/lib")
            .path
        if FileManager.default.fileExists(atPath: usrLib) {
            flags += ["-Xlinker", "-rpath", "-Xlinker", usrLib]
        }
    }
    return [.unsafeFlags(flags)]
}()

let package = Package(
    name: "ProcKeep",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ProcKeepApp", targets: ["ProcKeepApp"]),
        .executable(name: "prockeep", targets: ["ProcKeepCLI"]),
        .executable(name: "ProcKeepTestRunner", targets: ["ProcKeepTestRunner"])
    ],
    targets: [
        .target(
            name: "ProcKeepCore",
            path: "Sources/ProcKeepCore",
            swiftSettings: releaseSwiftSettings
        ),
        .executableTarget(
            name: "ProcKeepCLI",
            dependencies: ["ProcKeepCore"],
            path: "Sources/ProcKeepCLI",
            swiftSettings: releaseSwiftSettings,
            linkerSettings: releaseLinkerSettings
        ),
        .target(
            name: "ProcKeepUI",
            dependencies: ["ProcKeepCore"],
            path: "Sources/ProcKeepUI",
            resources: [
                .process("Resources")
            ],
            swiftSettings: releaseSwiftSettings
        ),
        .executableTarget(
            name: "ProcKeepApp",
            dependencies: ["ProcKeepUI", "ProcKeepCore"],
            path: "Sources/ProcKeepApp",
            swiftSettings: releaseSwiftSettings,
            linkerSettings: releaseLinkerSettings
        ),
        .target(
            name: "ProcKeepCoreTests",
            dependencies: ["ProcKeepCore"],
            path: "Tests/ProcKeepCoreTests",
            swiftSettings: testSwiftSettings
        ),
        .target(
            name: "IntegrationTests",
            dependencies: ["ProcKeepCore", "ProcKeepUI"],
            path: "Tests/IntegrationTests",
            swiftSettings: testSwiftSettings
        ),
        .executableTarget(
            name: "ProcKeepTestRunner",
            dependencies: ["ProcKeepCoreTests", "IntegrationTests", "ProcKeepCore", "ProcKeepUI"],
            path: "Tests/ProcKeepTestRunner",
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        )
    ]
)
