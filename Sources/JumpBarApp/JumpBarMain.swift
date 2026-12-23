import AppKit

@main
@MainActor
enum JumpBarMain {
    private static var delegate: AppDelegate?

    static func main() {
        let application = NSApplication.shared
        let appDelegate = AppDelegate()
        delegate = appDelegate
        application.delegate = appDelegate
        application.run()
    }
}
