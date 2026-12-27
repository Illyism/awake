import AppIntents
import Foundation

#if AWAKE_HOST_APP
@_silgen_name("blood_thread_enter")
private func bloodThreadEnter() -> Int32

@_silgen_name("blood_thread_leave")
private func bloodThreadLeave()

@_silgen_name("awake_app_intent_set")
private func awakeAppIntentSet(_ on: Int32) -> Int32
#endif

enum AwakeError: Error, CustomLocalizedStringResourceConvertible {
    case needsSudoRule

    var localizedStringResource: LocalizedStringResource {
        "Could not disable lid sleep. Run `awake setup` to install /etc/sudoers.d/awake."
    }
}

struct SetAwakeIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Keep Awake"
    // Run directly in the owning unsandboxed Awake.app host, not the sandboxed widget extension.
    static let openAppWhenRun = true

    @Parameter(title: "Awake")
    var value: Bool

    func perform() async throws -> some IntentResult {
        #if AWAKE_HOST_APP
        let target: Int32 = value ? 1 : 0
        let ok: Int32 = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                _ = bloodThreadEnter()
                defer { bloodThreadLeave() }
                continuation.resume(returning: awakeAppIntentSet(target))
            }
        }
        if ok == 0 {
            throw AwakeError.needsSudoRule
        }
        return .result()
        #else
        // openAppWhenRun = true routes execution directly into the host Awake.app bundle.
        return .result()
        #endif
    }
}
