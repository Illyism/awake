import AppIntents
import AppKit
import Foundation

struct SetAwakeIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Keep Awake"
    // Runs inside AwakeControl.appex and delegates via the awake:// URL scheme
    // to the unsandboxed Blood Awake.app host without stealing focus.
    static let openAppWhenRun = false

    @Parameter(title: "Awake")
    var value: Bool

    func perform() async throws -> some IntentResult {
        let target = value
        if let url = URL(string: "awake://set?on=\(target ? 1 : 0)") {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            _ = try? await NSWorkspace.shared.open(url, configuration: config)
        }
        for _ in 0..<25 {
            if AwakeState.isOn == target { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return .result()
    }
}
