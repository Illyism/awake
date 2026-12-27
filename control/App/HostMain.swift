import Darwin

@_silgen_name("blood_thread_enter")
private func bloodThreadEnter() -> Int32

@_silgen_name("blood_thread_leave")
private func bloodThreadLeave()

@_silgen_name("awake_app_entry")
private func awakeAppEntry() -> UInt8

@main
struct AwakeHostMain {
    static func main() {
        _ = bloodThreadEnter()
        let code = awakeAppEntry()
        bloodThreadLeave()
        exit(Int32(code))
    }
}
