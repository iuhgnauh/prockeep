import Darwin
import Foundation

public final class CrashRecoveryController: @unchecked Sendable {
    private let paths: XDGPaths
    private let appPID: @Sendable () -> pid_t
    private let openExecutableURL: URL
    private let lock = NSLock()
    private var watchdog: Process?

    public init(paths: XDGPaths = .shared) {
        self.paths = paths
        self.appPID = { getpid() }
        self.openExecutableURL = URL(fileURLWithPath: "/usr/bin/open")
    }

    init(
        paths: XDGPaths,
        appPID: @escaping @Sendable () -> pid_t,
        openExecutableURL: URL
    ) {
        self.paths = paths
        self.appPID = appPID
        self.openExecutableURL = openExecutableURL
    }

    public var cleanExitMarkerURL: URL {
        paths.stateDir.appendingPathComponent("app-watchdog-clean-exit", isDirectory: false)
    }

    private var scriptURL: URL {
        paths.stateDir.appendingPathComponent("app-watchdog.sh", isDirectory: false)
    }

    private var stampURL: URL {
        paths.stateDir.appendingPathComponent("app-watchdog-stamp", isDirectory: false)
    }

    public func setEnabled(_ enabled: Bool, bundlePath: String = Bundle.main.bundlePath) {
        lock.lock()
        defer { lock.unlock() }

        stopWatchdogLocked()
        guard enabled else { return }
        startWatchdogLocked(bundlePath: bundlePath)
    }

    public func markCleanExitAndStop() {
        lock.lock()
        defer { lock.unlock() }

        try? FileManager.default.createDirectory(at: paths.stateDir, withIntermediateDirectories: true)
        try? "\(appPID())".write(to: cleanExitMarkerURL, atomically: true, encoding: .utf8)
        stopWatchdogLocked()
    }

    private func startWatchdogLocked(bundlePath: String) {
        guard bundlePath.hasSuffix(".app"),
              FileManager.default.fileExists(atPath: bundlePath) else {
            return
        }

        do {
            try FileManager.default.createDirectory(at: paths.stateDir, withIntermediateDirectories: true)
        } catch {
            return
        }

        let script = """
        #!/bin/sh
        app_pid="$1"
        marker="$2"
        stamp="$3"
        app_path="$4"
        open_executable="$5"

        while kill -0 "$app_pid" 2>/dev/null; do
          sleep 1
        done

        clean_pid=$(cat "$marker" 2>/dev/null)
        if [ "$clean_pid" = "$app_pid" ]; then
          exit 0
        fi

        if [ ! -d "$app_path" ]; then
          exit 0
        fi

        now=$(date +%s)
        last=$(cat "$stamp" 2>/dev/null || echo 0)
        case "$last" in
          ''|*[!0-9]*) last=0 ;;
        esac
        if [ $((now - last)) -lt 10 ]; then
          exit 0
        fi
        printf '%s' "$now" > "$stamp"

        sleep 0.8
        if [ -d "$app_path" ]; then
          "$open_executable" -g "$app_path" --args --background
        fi
        """

        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        } catch {
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            scriptURL.path,
            "\(appPID())",
            cleanExitMarkerURL.path,
            stampURL.path,
            bundlePath,
            openExecutableURL.path
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            watchdog = process
        } catch {
            watchdog = nil
        }
    }

    private func stopWatchdogLocked() {
        guard let watchdog else { return }
        if watchdog.isRunning {
            watchdog.terminate()
        }
        self.watchdog = nil
    }
}
