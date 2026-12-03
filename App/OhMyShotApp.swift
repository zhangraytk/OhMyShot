import AppKit

@main
enum OhMyShotApp {
    static func main() {
        if Bundle.main.bundleIdentifier == "io.github.zhangraytk.test.ohmyshot",
           CommandLine.arguments == [CommandLine.arguments[0], "--verify-test-build-launch"] {
            print("OhMyShot test executable reached main")
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
