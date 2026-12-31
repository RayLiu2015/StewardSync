import AppIntents

// Expose the same action in the iPhone shortcut editor and the Watch app.
// There is no remote command from the phone to the recorder.
struct OpenQuickCapture: AppIntent {
    static var title: LocalizedStringResource = "腕记快速录音"
    static var description = IntentDescription("在 Apple Watch 上开启快捷开录并授权后，运行此指令，腕记进入亮屏前台就立即录音。录音中再次运行会停止并保存。")
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    #if os(watchOS)
    static var openAppWhenRun = true
    @available(watchOS 26, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor func perform() async throws -> some IntentResult {
        Recorder.shared.openCapture(quick: true)
        return .result()
    }
    #else
    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: "请在 Apple Watch 上运行「腕记快速录音」。手机不会启动录音。")
    }
    #endif
}
