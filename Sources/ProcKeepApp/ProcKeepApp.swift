import AppKit
import ProcKeepUI

@main
enum ProcKeepAppEntry {
    static func main() {
        let app = NSApplication.shared
        let args = CommandLine.arguments
        if args.contains("--background") || args.contains("--silent") {
            app.setActivationPolicy(.accessory)
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
