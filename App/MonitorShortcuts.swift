import AppIntents
import Foundation

// Only the main app owns the sampler and the saved monitoring session.
struct StartSpeedMonitorIntent: AppIntent {
    static var isDiscoverable: Bool { true }
    static var title: LocalizedStringResource = "开始监控"
    static var description = IntentDescription("打开灵动网速，开始显示上传和下载网速，并按设置安排接力。")
    static var openAppWhenRun: Bool { true }
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    #if ISLANDSPEED_MAIN_TARGET_ROUTING
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
    #endif

    @MainActor func perform() async throws -> some IntentResult {
        try await SpeedMonitor.shared.startFromShortcut()
        return .result()
    }
}

// Keep the same shortcut identifier on iOS 16.2. On newer systems the
// voice action can request the first card while Siri still owns input.
@available(iOS 17.0, *)
extension StartSpeedMonitorIntent: LiveActivityIntent {}

struct StopSpeedMonitorIntent: AppIntent {
    static var title: LocalizedStringResource = "关闭监控"
    static var description = IntentDescription("停止网速采样和定位辅助，结束网速卡并取消剩余预约。")
    static var openAppWhenRun: Bool { false }
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    #if ISLANDSPEED_MAIN_TARGET_ROUTING
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
    #endif

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let finished = await SpeedMonitor.shared.stopFromShortcut()
        let reply: IntentDialog = finished ? "网速监控已关闭。" : "已停止采样，正在等待系统移除网速卡和预约。"
        return .result(dialog: reply)
    }
}

struct IslandSpeedShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartSpeedMonitorIntent(),
            phrases: [
                "用\(.applicationName)开始监控",
                "\(.applicationName)开始监控",
                "用\(.applicationName)监控网速"
            ],
            shortTitle: "开始监控",
            systemImageName: "play.fill"
        )
        AppShortcut(
            intent: StopSpeedMonitorIntent(),
            phrases: [
                "用\(.applicationName)关闭监控",
                "\(.applicationName)关闭监控",
                "用\(.applicationName)停止监控",
                "\(.applicationName)停止监控"
            ],
            shortTitle: "关闭监控",
            systemImageName: "stop.fill"
        )
    }
}
