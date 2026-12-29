import AppKit
import Darwin
import Foundation
import Testing

private func configureIsolatedXDG() -> URL {
    let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("prockeep-tests-\(UUID().uuidString)", isDirectory: true)
    let dirs = [
        ("XDG_CONFIG_HOME", base.appendingPathComponent("config")),
        ("XDG_DATA_HOME", base.appendingPathComponent("data")),
        ("XDG_STATE_HOME", base.appendingPathComponent("state")),
        ("XDG_CACHE_HOME", base.appendingPathComponent("cache")),
        ("XDG_RUNTIME_DIR", base.appendingPathComponent("runtime"))
    ]
    for (envKey, dirURL) in dirs {
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        setenv(envKey, dirURL.path, 1)
    }
    return base
}

@main
enum ProcKeepTestRunner {
    static let usage = """
    Usage: ProcKeepTestRunner [--help] [swift-testing options]

    Runs the ProcKeep test suites. Pass --help to print this message without
    starting a test run. Any other arguments are forwarded to Swift Testing,
    for example --filter <pattern> or --skip <pattern>.
    """

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--help") || arguments.contains("-h") {
            print(usage)
            Foundation.exit(0)
        }

        let sandbox = configureIsolatedXDG()
        _ = await MainActor.run {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
        }

        let status = await Testing.__swiftPMEntryPoint() as Int32
        try? FileManager.default.removeItem(at: sandbox)
        Foundation.exit(status)
    }
}
