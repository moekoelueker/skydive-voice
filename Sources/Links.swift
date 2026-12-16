import Foundation

// Every outside address the app shows lives here, so a release can review
// them in one place. The app never fetches these. They open in the browser
// only when the person clicks.
enum Links {
    static let source = URL(string:"https://github.com/moekoelueker/skydive-voice")!
    static let website = URL(string:"https://moelueker.com/tools/skydive-voice")!
    static let coffee = URL(string:"https://buymeacoffee.com/moelueker")!
    static let screenRecording = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

    static func label(_ url:URL)->String {
        (url.host ?? url.absoluteString).replacingOccurrences(of:"www.",with:"") + url.path
    }
}

enum AppInfo {
    // Version and build come from the bundle. Test harnesses have no bundle.
    static var version:String {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let short = info["CFBundleShortVersionString"] as? String else {return "Development build"}
        let build = info["CFBundleVersion"] as? String
        return build.map {"\(short) (\($0))"} ?? short
    }
}
