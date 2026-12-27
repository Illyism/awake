import Darwin

@_silgen_name("blood_thread_enter")
private func bloodThreadEnter() -> Int32

@_silgen_name("blood_thread_leave")
private func bloodThreadLeave()

@_silgen_name("blood_last_trap_code")
private func bloodLastTrapCode() -> Int32

@_silgen_name("blood_last_trap_msg")
private func bloodLastTrapMsg() -> UnsafePointer<CChar>?

@_silgen_name("awake_app_entry")
private func awakeAppEntry() -> UInt8

@main
struct AwakeHostMain {
    static func main() {
        _ = bloodThreadEnter()
        let code = awakeAppEntry()
        let trapCode = bloodLastTrapCode()
        if trapCode != 0 {
            let msgPtr = bloodLastTrapMsg()
            let msg = msgPtr.map { String(cString: $0) } ?? "unknown trap"
            let line = "awake: blood trap (\(trapCode)): \(msg)\n"
            line.withCString { ptr in
                _ = fputs(ptr, stderr)
            }
            bloodThreadLeave()
            exit(101)
        }
        bloodThreadLeave()
        exit(Int32(code))
    }
}
