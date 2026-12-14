import Foundation

/// The folder the app's data lives under, normally the user's Application Support. The CI UI smoke test (Tests/UISmoke)
/// launches the real bundle with `MOUTHTYPE_UI_SMOKE=1`, which moves the root to a temp folder named for the process, so a
/// smoke run never opens a real history database or leaves drafts behind. It changes nothing else: permissions, the
/// speech models and UserDefaults behave as in a normal launch.
public enum SupportRoot {
    public static let smokeVariable = "MOUTHTYPE_UI_SMOKE"

    public static func url(
        environment: [String: String] = ProcessInfo.processInfo.environment, processID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> URL {
        if environment[smokeVariable] == "1" {
            return FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-ui-smoke-\(processID)", isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
}
