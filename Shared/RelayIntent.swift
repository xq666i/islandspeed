import ActivityKit
import AppIntents
import Foundation

private struct RelayIntentError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func requireHostApp(_ message: String = "请打开灵动网速，由主 App 处理接力。") throws {
    throw RelayIntentError(message: message)
}

@available(iOS 17.0, *)
struct StopIslandMonitorIntent: LiveActivityIntent {
    static var isDiscoverable: Bool { false }
    static var title: LocalizedStringResource = "停止监控"
    static var description = IntentDescription("停止本次网速监控，并取消剩余的接力预约。")
    static var openAppWhenRun: Bool = false
    #if ISLANDSPEED_MAIN_TARGET_ROUTING
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
    #endif
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }

    @Parameter(title: "监控会话标识") var sessionID: String
    init() { sessionID = "" }
    init(sessionID: UUID) { self.sessionID = sessionID.uuidString }

    @MainActor func perform() async throws -> some IntentResult {
        #if ISLANDSPEED_APP
        guard let id = UUID(uuidString: sessionID) else {
            throw RelayIntentError(message: "无法识别这张网速卡的监控会话。")
        }
        await SpeedMonitor.shared.stopFromIntent(sessionID: id)
        #else
        try requireHostApp("停止监控需要由灵动网速主程序处理。")
        #endif
        return .result()
    }
}

@available(iOS 17.0, *)
struct RelayIslandMainIntent: LiveActivityIntent {
    static var isDiscoverable: Bool { false }
    static var title: LocalizedStringResource = "刷新"
    static var description = IntentDescription("创建新的网速活动，保留其余预约。")
    static var openAppWhenRun: Bool = false
    #if ISLANDSPEED_MAIN_TARGET_ROUTING
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
    #endif
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }

    @Parameter(title: "当前活动标识") var activityID: String
    init() { activityID = "" }
    init(activityID: String) { self.activityID = activityID }

    @MainActor func perform() async throws -> some IntentResult {
        #if ISLANDSPEED_APP
        let monitor = SpeedMonitor.shared
        guard await monitor.renewFromIntent(activityID: activityID, request: { attributes, content in
            try Activity<SpeedAttributes>.request(attributes: attributes, content: content, pushType: nil)
        }) else { throw RelayIntentError(message: monitor.buttonResult) }
        #else
        try requireHostApp()
        #endif
        return .result()
    }
}

@available(iOS 17.0, *)
struct ReserveOneIslandIntent: LiveActivityIntent {
    static var isDiscoverable: Bool { false }
    static var title: LocalizedStringResource = "新增预约"
    static var description = IntentDescription("新增一个预约。预约用完且网速卡已超时，先刷新网速卡。")
    static var openAppWhenRun: Bool = false
    #if ISLANDSPEED_MAIN_TARGET_ROUTING
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
    #endif
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }

    @Parameter(title: "当前活动标识") var activityID: String
    init() { activityID = "" }
    init(activityID: String) { self.activityID = activityID }

    #if ISLANDSPEED_APP
    @available(iOS 26.0, *)
    @MainActor static func schedule(_ attributes: SpeedAttributes, _ content: ActivityContent<SpeedAttributes.ContentState>,
                                    _ alert: AlertConfiguration, _ date: Date) throws -> Activity<SpeedAttributes> {
        if #available(iOS 27.0, *) {
            return try Activity.request(attributes: attributes, content: content, pushType: nil,
                style: .standard, alertConfiguration: alert, start: date)
        }
        // Keep the original entry point shipped in the iOS 26.0 SDK.
        return try Activity.request(attributes: attributes, content: content, pushType: nil,
            style: .standard, alertConfiguration: alert, startDate: date)
    }
    #endif

    @MainActor func perform() async throws -> some IntentResult {
        #if ISLANDSPEED_APP
        let monitor = SpeedMonitor.shared
        guard #available(iOS 26.0, *) else { throw RelayIntentError(message: "当前系统不支持预约活动。") }
        guard await monitor.reserveOneFromIntent(activityID: activityID, request: Self.schedule, replace: { attributes, content in
            try Activity<SpeedAttributes>.request(attributes: attributes, content: content, pushType: nil)
        }) else { throw RelayIntentError(message: monitor.standaloneResult) }
        #else
        try requireHostApp()
        #endif
        return .result()
    }
}
