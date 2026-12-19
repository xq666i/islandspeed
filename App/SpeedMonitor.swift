import ActivityKit
import CoreLocation
import Foundation
import SwiftUI
import UIKit

@MainActor final class SpeedMonitor: ObservableObject {
    static let samplesPerSecond = 4
    static let installedVersion: (version: String, build: String)? = {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !version.isEmpty, !build.isEmpty else { return nil }
        return (version, build)
    }()
    private static let buildIdentifier = installedVersion.map { "\($0.version)/\($0.build)" }
    @Published private(set) var down: Double = 0
    @Published private(set) var up: Double = 0
    @Published private(set) var running = false
    @Published private(set) var status = "尚未开启"
    @Published private(set) var permission = "检查定位权限"
    @Published private(set) var authorized = false
    @Published private(set) var permissionButton = "申请定位权限"
    @Published private(set) var permissionHint = "定位为可选；不授权也可直接开启灵动岛。"
    @Published private(set) var locationStatus = "未开启"
    @Published private(set) var sampleCount = 0
    @Published private(set) var submitCount = 0
    @Published private(set) var lastSample: Date?
    @Published private(set) var lastSubmit: Date?
    @Published private(set) var lastGap: Double = 0
    @Published private(set) var backgroundReport = "尚未进行后台测试"
    @Published var refreshInterval = 1 { didSet { savePreferences() } }
    static let shared = SpeedMonitor()
    @Published private(set) var renewFailures = 0
    @Published private(set) var reservationPeak = 0
    @Published private(set) var reservationProbe = "尚未探测"
    @Published private(set) var reservationFailure = "尚无失败记录"
    @Published private(set) var buttonAttempts = 0
    @Published private(set) var buttonSuccesses = 0
    @Published private(set) var buttonFailures = 0
    @Published private(set) var buttonSkipped = 0
    var intentRoutingMode: String {
        #if ISLANDSPEED_MAIN_TARGET_ROUTING
        if #available(iOS 27.0, *) { return "iOS 27 显式主程序路由（.main）" }
        #endif
        return "兼容路由（未启用 iOS 27 .main）"
    }
    @Published private(set) var queueResetStatus = "尚未重置"
    @Published private(set) var foregroundRecoveryStatus: String?
    @Published private(set) var buttonStage = "尚未执行"
    @Published private(set) var buttonResult = "尚未点击"
    @Published private(set) var relayEvents: [String] = UserDefaults.standard.stringArray(forKey: "IslandSpeed.relayDiagnostics.v118") ?? []
    private func recordRelay(_ message: String) {
        let stamp = Date().formatted(.dateTime.month().day().hour().minute().second())
        relayEvents.append("\(stamp) | \(message)")
        if relayEvents.count > 120 { relayEvents.removeFirst(relayEvents.count - 120) }
        UserDefaults.standard.set(relayEvents, forKey: "IslandSpeed.relayDiagnostics.v118")
    }
    func clearRelayEvents() {
        relayEvents.removeAll()
        UserDefaults.standard.removeObject(forKey: "IslandSpeed.relayDiagnostics.v118")
    }
    private func errorDetail(_ error: Error) -> String {
        let e = error as NSError
        return "\(String(describing: error)) | \(e.domain) #\(e.code) | \(e.localizedDescription)"
    }
    @Published private(set) var effectiveInterval = 1
    @Published private(set) var activityState = "未开启"
    @Published private(set) var renewCount = 0
    @Published private(set) var renewStatus = "尚未重建"
    @Published private(set) var activityAge = 0
    @Published private(set) var lastLatency = 0.0
    @Published private(set) var attemptCount = 0
    @Published private(set) var unchangedChecks = 0
    @Published private(set) var lastPublishedValue = "—"
    typealias ReservationRequest = @MainActor (SpeedAttributes, ActivityContent<SpeedAttributes.ContentState>, AlertConfiguration, Date) throws -> Activity<SpeedAttributes>
    @Published private(set) var standaloneAttempts = 0
    @Published private(set) var standaloneSuccesses = 0
    @Published private(set) var standaloneResult = "尚未尝试"
    static var supportsReservations: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }
    @Published private(set) var relayEnabled = SpeedMonitor.supportsReservations { didSet { savePreferences() } }
    @Published var relayInterval = RelaySchedule.defaultInterval {
        didSet {
            savePreferences()
            guard !applyingPreferences, relayInterval != oldValue, running, canScheduleReservations else { return }
            // Discard any appointment plan suspended while freeing a slot.
            reservationRevision += 1
            scheduleRelay()
        }
    }
    @Published private(set) var relayStatus = "未预约"
    @Published private(set) var appointmentDates: [Date] = []
    var pendingCount: Int { appointmentDates.count }
    var queueIsReady: Bool { canScheduleReservations && pendingCount == RelaySchedule.capacity && retiringAppointments.isEmpty }
    var arrangingAppointments: Bool { starting || editing || clearingAppointments || foregroundMaintenance != nil || foregroundRecoveryRequest != nil }
    @Published private(set) var clearingAppointments = false
    @Published private(set) var foregroundRelayPaused = false
    private var canScheduleReservations: Bool { relayEnabled && !foregroundRelayPaused && !clearingAppointments }
    private var reservationRevision = 0
    private var queueAnchor: Date?
    @Published private(set) var nextForegroundReplan: ContinuousClock.Instant?
    @Published private(set) var relayCount = 0
    @Published private(set) var observedCount = 0
    @Published private(set) var observedAt: Date?
    @Published private(set) var activityAttempts = 0
    @Published private(set) var suppressedCount = 0

    typealias Island = Activity<SpeedAttributes>
    typealias Snapshot = ActivityContent<SpeedAttributes.ContentState>
    private var activity: Island?
    private var stagingActivity: Island?
    var currentActivityID: String { activity?.id ?? "无" }
    private var needsUpgradeRefresh: Bool {
        guard let activity, let build = Self.buildIdentifier else { return false }
        return activity.attributes.buildIdentifier != build
    }
    @Published var useLocation = true {
        didSet {
            if !applyingPreferences { refreshLocation() }
            savePreferences()
        }
    }
    private let location = LocationSession()
    var canUseLocation: Bool { location.canUseLocation }
    private var sessionID = UUID()
    // A stop supersedes voice requests still waiting for foreground activation.
    private var stopGeneration = 0
    private var pendingShortcutStart: Task<Void, Never>?
    private var monitoringStartedAt: Date?
    @Published private(set) var starting = false
    @Published private(set) var editing = false
    private static let renewalCooldownSeconds = 3
    private static let regularRelevanceScore = 50.0
    private static let handoffGrace = Duration.milliseconds(650)
    private static let handoffContentWait = Duration.milliseconds(750)
    private var lastManualRenew: ContinuousClock.Instant?
    private var renewalCoolingDown: Bool {
        guard let lastManualRenew else { return false }
        return lastManualRenew.duration(to: .now) < .seconds(Self.renewalCooldownSeconds)
    }
    private var knownPendingLimit = RelaySchedule.capacity
    private var releasedSlotActivityID: String?
    private var scheduled: [Island] = []
    private var ending: [String: Task<Void, Never>] = [:]
    private var meter = NetworkMeter()
    private var window = RateWindow()
    private var hasReading = false
    private var lastValid: ContinuousClock.Instant?
    private var lastTick: ContinuousClock.Instant?
    private var loop: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    private var dismissalObservers: [String: Task<Void, Never>] = [:]
    private var foregroundWork: Task<Void, Never>?
    private var sceneIsActive = false
    private enum ForegroundMaintenance: Equatable { case reset, refill, replan }
    @Published private var foregroundMaintenance: ForegroundMaintenance?
    @Published private var foregroundRecoveryRequest: RelayRecoveryLink.Target?
    private var retiringAppointments: Set<String> = []
    private var recoveryActivityID: String?
    private var baseline: (samples: Int, submits: Int, date: Date)?
    private var lastCheckDue: ContinuousClock.Instant?
    private var lastAttempt: ContinuousClock.Instant?
    private var lastState: SpeedAttributes.ContentState?
    private struct Submission {
        let start: ContinuousClock.Instant
        let task: Task<Void, Never>
    }
    private var submissions: [Int: Submission] = [:]

    private struct SavedSession: Codable {
        let id: UUID
        let monitoringStartedAt: Date?
        let currentID: String?
        let renewals: Int
        let relays: Int
        let refresh: Int
        let interval: Int
        let relayEnabled: Bool
        let location: Bool
        let recoveryActivityID: String?
    }
    private static let sessionKey = "IslandSpeed.monitoringSession.v122"
    private static let preferencesKey = "IslandSpeed.monitorPreferences"
    private var applyingPreferences = false

    private var savedSession: SavedSession? {
        guard let data = UserDefaults.standard.data(forKey: Self.sessionKey) else { return nil }
        return try? JSONDecoder().decode(SavedSession.self, from: data)
    }

    private struct Preferences: Codable {
        let refresh: Int
        let interval: Int
        let relayEnabled: Bool
        let location: Bool
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.preferencesKey),
           let preferences = try? JSONDecoder().decode(Preferences.self, from: data) {
            applyPreferences(preferences, restoringSession: false)
        }
        location.onChange = { [weak self] in self?.refreshLocation() }
        refreshLocation()
    }

    private func applyPreferences(_ preferences: Preferences, restoringSession: Bool) {
        applyingPreferences = true
        defer { applyingPreferences = false }
        refreshInterval = max(1, min(15, preferences.refresh))
        let minimum = restoringSession ? 60 : RelaySchedule.minimumInterval
        relayInterval = max(minimum, min(RelaySchedule.maximumInterval, preferences.interval))
        relayEnabled = preferences.relayEnabled && Self.supportsReservations
        useLocation = preferences.location
    }

    private func savePreferences() {
        guard !applyingPreferences else { return }
        let preferences = Preferences(refresh: refreshInterval, interval: relayInterval, relayEnabled: relayEnabled, location: useLocation)
        if let data = try? JSONEncoder().encode(preferences) {
            UserDefaults.standard.set(data, forKey: Self.preferencesKey)
        }
        saveSession()
    }

    func requestPermission() {
        switch location.authorization {
        case .notDetermined:
            permissionHint = "已请求定位权限。请在系统弹窗选择使用 App 期间允许（不要选仅允许一次），之后可申请始终允许。"
            location.requestPermission()
        case .authorizedWhenInUse:
            permissionHint = "已请求升级为始终允许。系统可能延迟或不再显示弹窗；可点击打开系统设置检查权限。"
            location.requestPermission()
        case .denied, .restricted:
            permissionHint = "定位未授权或受限，请在系统设置中检查。仍可直接开启网速。"
            openSettings()
        case .authorizedAlways:
            permissionHint = "已获得始终允许定位。"
        @unknown default:
            permissionHint = "未知定位状态，请检查系统设置。"
            openSettings()
        }
        refreshLocation()
    }
    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
    private func refreshLocation() {
        authorized = location.authorization == .authorizedAlways
        switch location.authorization {
        case .notDetermined:
            permission = "尚未授权"
            permissionButton = "申请定位权限"
        case .authorizedWhenInUse:
            permission = "使用期间允许（可尝试后台定位）"
            permissionButton = "升级为始终允许"
        case .authorizedAlways:
            permission = "始终允许"
            permissionHint = "已获得始终允许定位。"
        case .denied, .restricted:
            permission = "定位不可用，请检查系统设置"
            permissionButton = "前往设置授权"
        @unknown default:
            permission = "未知权限"
            permissionButton = "前往设置检查"
        }
        if let error = location.error, location.active { locationStatus = error }
        else if let date = location.lastEvent, location.active { locationStatus = "最近定位回调：\(date.formatted(.dateTime.hour().minute().second()))" }
        else if location.active { locationStatus = "定位服务已启动，等待回调" }
        else if running && !useLocation { locationStatus = "定位辅助已关闭" }
        else if running && !location.canUseLocation { locationStatus = "无定位辅助，切换到后台后可能暂停采样" }
        else { locationStatus = "未开启" }
        // Location assistance is optional and must never end an active Live Activity.
        // Start only in the foreground; authorization changes can arrive during a system prompt.
        if running && useLocation && location.canUseLocation && !location.active && UIApplication.shared.applicationState == .active {
            location.start()
        } else if location.active && (!running || !useLocation || !location.canUseLocation) {
            location.stop()
        }
    }
    private func saveSession() {
        guard running else { return }
        let saved = SavedSession(id: sessionID, monitoringStartedAt: monitoringStartedAt,
            currentID: activity?.id, renewals: renewCount,
            relays: relayCount, refresh: refreshInterval, interval: relayInterval,
            relayEnabled: relayEnabled, location: useLocation, recoveryActivityID: recoveryActivityID)
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.sessionKey)
        }
    }

    // Rebind only this user's previously started session. Cold intents and
    // foreground launches use the same path. Restoration makes no new requests.
    @discardableResult func restoreIfNeeded(preferring target: RelayRecoveryLink.Target? = nil) -> Bool {
        guard !running, !starting else { return running }
        let activities = Island.activities
        guard let saved = savedSession else {
            // A stop may have been recorded before ActivityKit finished canceling.
            for item in activities where !isTerminal(item) { endActivity(item) }
            return false
        }
        let owned = activities.filter { $0.attributes.sessionID == saved.id }
        let candidates = owned.filter(isLive).sorted { $0.attributes.startedAt < $1.attributes.startedAt }
        let requested = candidates.first {
            $0.id == target?.activityID && (target?.sessionID == nil || target?.sessionID == saved.id)
        }
        let savedCard = owned.first { $0.id == saved.currentID }
        if savedCard?.activityState == .dismissed || (saved.currentID != nil && savedCard == nil && requested == nil) {
            // A missing card can indicate a swipe. Adopt a remaining card in
            // this case only when the user explicitly acted on that live card.
            UserDefaults.standard.removeObject(forKey: Self.sessionKey)
            for item in owned where !isTerminal(item) { endActivity(item) }
            status = "网速卡已移除，监控已停止"
            recordRelay("恢复时找不到原网速卡，已请求解除本轮剩余预约")
            return false
        }
        let pending = owned.filter(isPending)
        guard !candidates.isEmpty || !pending.isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.sessionKey)
            return false
        }
        sessionID = saved.id
        monitoringStartedAt = saved.monitoringStartedAt
            ?? owned.lazy.compactMap { $0.attributes.monitoringStartedAt }.first
        // An older build recorded only the card's timestamp. It matches the
        // session start if the previously bound card is still the original.
        if monitoringStartedAt == nil, saved.renewals == 0, saved.relays == 0 {
            monitoringStartedAt = candidates.first { $0.id == saved.currentID }?.attributes.startedAt
        }
        applyPreferences(.init(refresh: saved.refresh, interval: saved.interval,
                               relayEnabled: saved.relayEnabled, location: saved.location), restoringSession: true)
        renewCount = saved.renewals
        relayCount = saved.relays
        // If the app was suspended during a scheduled start, hand off from the
        // saved card the same way we would when the sampler was running.
        let current = candidates.first { $0.id == saved.currentID } ?? requested ?? candidates.last
        // Continue the last published sequence, but always rebaseline the
        // network counters after a process restart.
        sampleCount = owned.compactMap { $0.content.state.sampleNumber }.max() ?? 0
        if let current, saved.currentID != current.id { relayCount += 1 }
        // A delayed older pending activity must not later replace a newer one.
        scheduled = pending
        if let current {
            discardScheduled(through: current.attributes.startedAt)
            for item in candidates where item.id != current.id {
                if item.attributes.startedAt > current.attributes.startedAt { scheduled.append(item) }
                else { _ = endActivity(item) }
            }
        }
        scheduled.sort { $0.attributes.startedAt < $1.attributes.startedAt }
        running = true
        recoveryActivityID = saved.recoveryActivityID
        bind(current)
        for item in scheduled { observeDismissal(of: item) }
        refreshQueueStatus()
        beginSampling()
        if UIApplication.shared.applicationState != .active { baseline = (sampleCount, submitCount, Date()) }
        saveSession()
        recordRelay("恢复监控：活动 \(currentActivityID)，剩余预约 \(pendingCount) 个")
        return true
    }

    private struct ShortcutFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // A visibility rejection must not keep Siri waiting for its own dismissal.
    // The app owns this one-shot retry. It is never saved across launches.
    private func retryShortcutOnActivation() {
        guard pendingShortcutStart == nil else { return }
        let generation = stopGeneration
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        recordRelay("快捷指令已交给主程序，等待前台激活")
        pendingShortcutStart = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.pendingShortcutStart = nil } }
            while true {
                guard !Task.isCancelled, generation == self.stopGeneration else { return }
                guard ContinuousClock.now < deadline else {
                    if !self.running { self.status = "未能进入前台，请重新开始监控" }
                    self.recordRelay("快捷指令未等到前台激活，已取消")
                    return
                }
                if UIApplication.shared.applicationState == .active && !self.starting { break }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            self.pendingShortcutStart = nil
            do { try await self.startFromShortcut() }
            catch { self.recordRelay("快捷指令前台启动未完成：\(error.localizedDescription)") }
        }
    }

    private func cancelShortcutRetry() {
        pendingShortcutStart?.cancel()
        pendingShortcutStart = nil
    }

    func startFromShortcut() async throws {
        try Task.checkCancellation()
        let state = UIApplication.shared.applicationState
        recordRelay("快捷指令开始，应用状态 \(state)")
        if !running && !ActivityAuthorizationInfo().areActivitiesEnabled {
            status = "请在设置中允许实时活动"
            throw ShortcutFailure(message: status)
        }
        if state == .background || (starting && !running) || (state == .inactive && pendingShortcutStart != nil) {
            retryShortcutOnActivation()
            return
        }
        cancelShortcutRetry()
        // A terminal card discovered here belongs to the previous session.
        // Closing that session must not cancel this explicit start.
        reconcile()
        let startGeneration = stopGeneration
        await start(fromShortcut: true)
        guard startGeneration == stopGeneration else { throw CancellationError() }
        if pendingShortcutStart != nil { return }
        guard running else { throw ShortcutFailure(message: status) }
        // A restored session may only have future reservations. Let any
        // foreground maintenance already creating a replacement finish first.
        if activity.map(isLive) != true && UIApplication.shared.applicationState != .active {
            retryShortcutOnActivation()
            return
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let token = sessionID
        while activity.map(isLive) != true && (editing || foregroundWork != nil) {
            guard running, token == sessionID else { throw CancellationError() }
            guard ContinuousClock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard running, token == sessionID else { throw CancellationError() }
        if activity.map(isLive) != true, !editing, foregroundWork == nil {
            _ = await renew(source: "快捷指令", request: nil, resettingQueue: true)
        }
        guard running, token == sessionID else { throw CancellationError() }
        guard activity.map(isLive) == true else {
            throw ShortcutFailure(message: "正在采样，网速卡尚未启动。请在灵动网速中检查实时活动。")
        }
        refreshLocation()
        recordRelay("快捷指令确认监控中，当前活动 \(currentActivityID)，预约 \(pendingCount) 个")
    }

    func start(fromShortcut: Bool = false) async {
        guard !running, !starting, !restoreIfNeeded() else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { status = "请在设置中允许实时活动"; return }
        starting = true
        defer { starting = false }
        let old = Island.activities.filter { !isTerminal($0) }
        for target in old { _ = endActivity(target) }
        let previousSession = sessionID
        guard await waitForEnd(old, token: previousSession) else {
            guard previousSession == sessionID else { return }
            status = "系统正在结束上次活动，请稍后再开启"; return
        }
        guard previousSession == sessionID, !Task.isCancelled else { return }
        let state = UIApplication.shared.applicationState
        if state != .active {
            guard fromShortcut else { status = "请在前台开启网速"; return }
            guard #available(iOS 17.0, *), state == .inactive else {
                retryShortcutOnActivation()
                return
            }
        }
        sessionID = UUID()
        let date = Date()
        let initial = SpeedAttributes.ContentState(down: 0, up: 0, sampledAt: date, sampleNumber: 0,
                                                   alignedRelays: relayEnabled ? 0 : nil, relayIntervalSeconds: relayInterval)
        let new: Island
        do {
            new = try Island.request(attributes: .init(sessionID: sessionID, startedAt: date,
                                                      buildIdentifier: Self.buildIdentifier, monitoringStartedAt: date),
                content: snapshot(initial), pushType: nil)
        } catch ActivityAuthorizationError.visibility where fromShortcut && state == .inactive {
            recordRelay("Siri 浮层期间系统拒绝创建网速卡，转为激活后启动")
            retryShortcutOnActivation()
            return
        } catch {
            status = "实时活动启动失败：\(error.localizedDescription)"
            recordRelay("实时活动启动失败：\(errorDetail(error))")
            return
        }
        monitoringStartedAt = date
        down = 0; up = 0; sampleCount = 0; submitCount = 0
        lastSample = nil; lastSubmit = nil; lastGap = 0; baseline = nil
        renewCount = 0; relayCount = 0; renewFailures = 0
        attemptCount = 0; unchangedChecks = 0; suppressedCount = 0
        buttonAttempts = 0; buttonSuccesses = 0; buttonFailures = 0; buttonSkipped = 0
        standaloneAttempts = 0; standaloneSuccesses = 0; reservationPeak = 0
        standaloneResult = "尚未尝试"; buttonResult = "尚未点击"; buttonStage = "尚未执行"
        reservationFailure = "尚无失败记录"; reservationProbe = "尚未探测"; renewStatus = "尚未重建"
        knownPendingLimit = RelaySchedule.capacity
        lastManualRenew = nil; backgroundReport = "尚未进行后台测试"
        running = true
        bind(new)
        beginSampling()
        saveSession()
        refreshQueueStatus()
        recordRelay("开始网速监控，预约间隔 \(relayInterval) 秒")
        if relayEnabled {
            if UIApplication.shared.applicationState == .active {
                await replanInForeground()
            } else {
                // Only the first card uses the Intent. Location and the four
                // scheduled requests run on the normal foreground path.
                foregroundMaintenance = .refill
                recordRelay("快捷指令已创建网速卡，激活后补排预约")
            }
        }
    }

    private func beginSampling() {
        meter = NetworkMeter(); _ = meter.sample()
        window = RateWindow(); hasReading = false; lastValid = nil; lastTick = .now
        status = activity == nil ? "等待预约接力，正在采样" : "监控中"
        refreshLocation()
        let token = sessionID
        loop = Task { [weak self] in
            let clock = ContinuousClock()
            let interval = Duration.milliseconds(1_000 / Self.samplesPerSecond)
            var next = clock.now.advanced(by: interval)
            while !Task.isCancelled {
                do { try await clock.sleep(until: next, tolerance: .milliseconds(10)) } catch { return }
                guard let self, self.running, self.sessionID == token, !Task.isCancelled else { return }
                self.tick()
                self.controlUpdates(at: next)
                next = next.advanced(by: interval)
                if next <= clock.now { next = clock.now.advanced(by: interval) }
            }
        }
    }

    private func tick() {
        reconcile()
        guard running else { return }
        let now = ContinuousClock.now
        schedulePeriodicReplan(at: now)
        if let lastTick {
            let gap = lastTick.duration(to: now)
            if gap > .seconds(2) { lastGap = gap / .seconds(1) }
        }
        lastTick = now
        guard let interval = meter.sample() else {
            window = RateWindow(); hasReading = false
            return
        }
        let rates = window.append(interval)
        down = rates.down; up = rates.up
        sampleCount += 1; lastSample = Date(); lastValid = now; hasReading = true
    }

    var hasRecentReading: Bool {
        hasReading && lastValid.map { $0.duration(to: .now) < .seconds(2) } == true
    }
    private func readState(pending: [Island], anchor: Date?, total: Int) -> SpeedAttributes.ContentState {
        let valid = hasRecentReading
        let previous = lastState
        let aligned = relayEnabled ? anchor.map { plan(for: $0, pending: pending).matched } : nil
        return .init(down: valid ? RateStabilizer.value(down, previous: previous?.down) : 0,
            up: valid ? RateStabilizer.value(up, previous: previous?.up) : 0,
            sampledAt: lastSample ?? Date(), sampleNumber: valid ? sampleCount : 0,
            pendingRelays: pending.count, totalRelays: total, nextRelay: pending.first?.attributes.startedAt,
            alignedRelays: aligned, lostSample: !valid && lastSample != nil ? true : nil,
            relayIntervalSeconds: relayInterval)
    }

    private func key(_ state: SpeedAttributes.ContentState) -> String {
        guard state.sampleNumber != 0 else { return state.lostSample == true ? "无样本" : "待采样" }
        return formattedPair(state.down, state.up)
    }
    private func formattedPair(_ down: Double, _ up: Double) -> String {
        let d = RateText.parts(down), u = RateText.parts(up)
        return "↓ \(d.0) \(d.1) | ↑ \(u.0) \(u.1)"
    }
    private func snapshot(_ state: SpeedAttributes.ContentState, relevanceScore: Double? = nil) -> Snapshot {
        // One keepalive per minute of valid, unchanged readings lets an
        // interrupted measurement expire without paying for per-second heartbeats.
        Snapshot(state: state, staleDate: state.lostSample == true ? nil : state.sampledAt.addingTimeInterval(90),
                 relevanceScore: relevanceScore ?? Self.regularRelevanceScore)
    }

    private func handoffScore(over previous: Island?) -> Double {
        guard let previous else { return Self.regularRelevanceScore }
        // ActivityKit favors the older card when the scores are equal.
        return min(100, max(Self.regularRelevanceScore, previous.content.relevanceScore) + 1)
    }

    private static func update(_ target: Island, with content: Snapshot, timestamp: Date) async {
        if #available(iOS 17.2, *) { await target.update(content, timestamp: timestamp) }
        else { await target.update(content) }
    }

    private func controlUpdates(at scheduledTick: ContinuousClock.Instant) {
        guard running, let activity, isLive(activity) else { return }
        let age = Int(max(0, Date().timeIntervalSince(activity.attributes.startedAt)))
        if age != activityAge { activityAge = age }
        let stateName = String(describing: activity.activityState)
        if stateName != activityState { activityState = stateName }
        let interval = max(1, refreshInterval)
        if effectiveInterval != interval { effectiveInterval = interval; lastCheckDue = nil }
        if let due = lastCheckDue, scheduledTick < due { return }
        let step = Duration.seconds(interval)
        let next = (lastCheckDue ?? scheduledTick).advanced(by: step)
        lastCheckDue = next > scheduledTick ? next : scheduledTick.advanced(by: step)
        let now = ContinuousClock.now
        if !hasRecentReading, let lastValid, lastValid.duration(to: now) < .seconds(5) { return }
        let stalled = submissions.values.contains { $0.start.duration(to: now) >= .seconds(5) }
        if latestUpdateIsStalled, status != "等待 ActivityKit 更新返回（采样继续）" { status = "等待 ActivityKit 更新返回（采样继续）" }
        if !submissions.isEmpty {
            guard #available(iOS 17.2, *), stalled, submissions.count < 2 else { return }
        }
        let state = readState(pending: pendingAppointments, anchor: activity.attributes.startedAt, total: renewCount + relayCount)
        let label = key(state)
        let refreshFreshness = hasRecentReading && lastAttempt.map { $0.duration(to: now) >= .seconds(60) } == true
        let retryUnreturned = stalled && submissions[attemptCount] != nil
        if let previous = lastState, label == key(previous),
           state.pendingRelays == previous.pendingRelays, state.totalRelays == previous.totalRelays,
           state.nextRelay == previous.nextRelay, state.alignedRelays == previous.alignedRelays,
           state.relayIntervalSeconds == previous.relayIntervalSeconds,
           !refreshFreshness && !retryUnreturned {
            unchangedChecks += 1
            return
        }
        if hasRecentReading && label != formattedPair(down, up) { suppressedCount += 1 }
        let token = sessionID
        // Keep the handoff priority until the earlier card has finished ending.
        // Return to the normal score with the next content update already due.
        let score = ending.isEmpty ? Self.regularRelevanceScore : activity.content.relevanceScore
        let content = snapshot(state, relevanceScore: score)
        // Order content revisions (including queue-only changes) separately from
        // the sample timestamp shown in the UI.
        let timestamp = Date()
        lastState = state; lastAttempt = now; lastPublishedValue = label
        attemptCount += 1; activityAttempts += 1
        let serial = attemptCount
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await Self.update(activity, with: content, timestamp: timestamp)
            guard let self, !Task.isCancelled, self.running, self.sessionID == token,
                  self.activity?.id == activity.id else { return }
            self.submissions.removeValue(forKey: serial)
            self.lastLatency = now.duration(to: .now) / .seconds(1)
            self.submitCount += 1; self.lastSubmit = Date(); self.status = "监控中"
        }
        submissions[serial] = Submission(start: now, task: task)
    }

    private var latestUpdateIsStalled: Bool {
        submissions[attemptCount].map { $0.start.duration(to: .now) >= .seconds(5) } == true
    }
    private var pendingAppointments: [Island] { scheduled.filter(isPending) }
    private func isPending(_ item: Island) -> Bool {
        if #available(iOS 26.0, *) { return item.activityState == .pending }
        return false
    }
    private func isTerminal(_ item: Island) -> Bool { item.activityState == .ended || item.activityState == .dismissed }
    private func isLive(_ item: Island) -> Bool { item.activityState == .active || item.activityState == .stale }
    private func prepareReplan(at proposed: Date) {
        let pending = pendingAppointments
        let reusable = pending.filter {
            $0.attributes.buildIdentifier == Self.buildIdentifier && ending[$0.id] == nil
        }
        let existing = reusable.map { $0.attributes.startedAt }
        let anchor = RelaySchedule.alignedAnchor(proposed, interval: relayInterval, existing: existing)
        queueAnchor = anchor
        let desired = RelaySchedule.dates(anchor: anchor, interval: relayInterval, now: proposed)
        let obsolete = RelaySchedule.obsoleteIndices(desired: desired, existing: existing)
        var retiring = Set(pending.map(\.id)).subtracting(reusable.map(\.id))
        for index in obsolete { retiring.insert(reusable[index].id) }
        retiringAppointments = retiring
    }

    private func plan(for anchor: Date, pending: [Island]) -> (matched: Int, next: Date?, release: Date?) {
        let old = pending.filter { retiringAppointments.contains($0.id) }
        let new = pending.filter { !retiringAppointments.contains($0.id) }
        return RelaySchedule.plan(anchor: queueAnchor ?? anchor, interval: relayInterval, now: Date(),
            existing: new.map { $0.attributes.startedAt },
            retiring: old.map { $0.attributes.startedAt }, available: knownPendingLimit)
    }
    private func refreshQueueStatus() {
        let pending = pendingAppointments
        retiringAppointments.formIntersection(pending.map(\.id))
        let dates = pending.map { $0.attributes.startedAt }
        if appointmentDates != dates { appointmentDates = dates }
        reservationPeak = max(reservationPeak, pendingCount)
        let matched = activity.map { plan(for: $0.attributes.startedAt, pending: pending).matched } ?? 0
        queueResetStatus = relayEnabled ? "重排进度 \(matched)/4" : "预约已关闭"
        relayStatus = relayEnabled ? "预约 \(pendingCount)/4 · \(queueResetStatus)" : "预约已关闭"
        if pendingCount > knownPendingLimit { knownPendingLimit = pendingCount }
        if pendingCount > 0 && pendingCount >= knownPendingLimit { releasedSlotActivityID = nil }
    }

    private func bind(_ target: Island?) {
        for update in submissions.values { update.task.cancel() }
        submissions.removeAll()
        observer?.cancel(); observer = nil
        if activity?.id != target?.id { queueAnchor = nil }
        activity = target
        if recoveryActivityID != target?.id {
            recoveryActivityID = nil
            foregroundRecoveryStatus = nil
        }
        lastState = nil; lastAttempt = nil; lastCheckDue = nil
        releasedSlotActivityID = nil
        activityAge = target.map { Int(max(0, Date().timeIntervalSince($0.attributes.startedAt))) } ?? 0
        activityState = target.map { String(describing: $0.activityState) } ?? "等待预约"
        guard let target else { return }
        observeDismissal(of: target)
        lastPublishedValue = "—"; activityAttempts = 0; observedCount = 0; observedAt = nil; lastLatency = 0
        let token = sessionID
        observer = Task { [weak self] in
            for await _ in target.contentUpdates {
                guard let self, !Task.isCancelled, self.running, self.sessionID == token, self.activity?.id == target.id else { return }
                self.observedCount += 1; self.observedAt = Date()
            }
        }
    }

    private func observeDismissal(of target: Island) {
        let id = target.id
        guard dismissalObservers[id] == nil, !isTerminal(target) else { return }
        let token = sessionID
        let wasLive = isLive(target)
        let updates = target.activityStateUpdates
        dismissalObservers[id] = Task { [weak self] in
            defer {
                if let self, self.sessionID == token {
                    self.dismissalObservers.removeValue(forKey: id)
                }
            }
            var appeared = wasLive
            for await state in updates {
                guard let self, self.running, self.sessionID == token, !Task.isCancelled else { return }
                if state == .active || state == .stale { appeared = true }
                if state == .dismissed {
                    if appeared { self.finish("网速卡已移除，监控已停止") }
                    return
                }
                if state == .ended && !appeared { return }
            }
        }
    }

    // Use ActivityKit's state as the source of truth. Several reservations
    // can already be active by the time iOS allows the sampler to run again.
    private func reconcile() {
        guard running else { return }
        if activity?.activityState == .dismissed { finish("网速卡已移除，监控已停止"); return }
        guard !editing else { return }
        let originalCount = scheduled.count
        scheduled.removeAll(where: isTerminal)
        if let newest = scheduled.last(where: { isLive($0) && ending[$0.id] == nil }) {
            if let old = activity, old.attributes.startedAt > newest.attributes.startedAt {
                discardScheduled(through: newest.attributes.startedAt)
                refreshQueueStatus()
            } else if let old = activity, isLive(old) {
                stageScheduledHandoff(to: newest, from: old)
                return
            } else {
                adoptScheduled(newest)
            }
        } else if originalCount != scheduled.count {
            refreshQueueStatus()
        }
        if let current = activity, current.activityState == .ended {
            dismissalObservers.removeValue(forKey: current.id)?.cancel()
            bind(nil); saveSession()
            status = "等待预约接力，正在采样"
        }
        if activity == nil && scheduled.isEmpty { finish("实时活动和预约均已结束") }
    }

    private func discardScheduled(through date: Date, keepingID: String? = nil) {
        let expired = scheduled.filter { $0.attributes.startedAt <= date }
        scheduled.removeAll { $0.attributes.startedAt <= date }
        for item in expired where item.id != keepingID { _ = endActivity(item) }
    }

    private func stageScheduledHandoff(to replacement: Island, from previous: Island) {
        let token = sessionID
        editing = true
        Task { [weak self] in
            guard let self, self.running, self.sessionID == token else { return }
            defer {
                if self.sessionID == token {
                    self.editing = false
                    self.reconcile()
                }
            }
            let pending = self.pendingAppointments.filter { $0.attributes.startedAt > replacement.attributes.startedAt }
            let first = self.readState(pending: pending, anchor: replacement.attributes.startedAt,
                                       total: self.renewCount + self.relayCount + 1)
            let content = self.snapshot(first, relevanceScore: self.handoffScore(over: previous))
            guard await self.confirmReplacement(replacement, token: token, firstContent: content),
                  self.running, self.sessionID == token, self.activity?.id == previous.id,
                  previous.activityState != .dismissed, self.isLive(replacement) else {
                if self.running, self.sessionID == token {
                    self.recordRelay("预约新卡未能接管：\(replacement.id)，状态 \(replacement.activityState)")
                }
                return
            }
            self.adoptScheduled(replacement)
        }
    }

    private func adoptScheduled(_ replacement: Island) {
        let previous = activity
        discardScheduled(through: replacement.attributes.startedAt, keepingID: replacement.id)
        bind(replacement)
        relayCount += 1
        // A staged handoff may already have submitted the first content.
        let initial = replacement.content.state
        if initial.totalRelays == renewCount + relayCount {
            lastState = initial; lastAttempt = .now; lastPublishedValue = key(initial)
        }
        renewStatus = "预约接力成功"; status = "监控中"
        saveSession()
        if let previous {
            if isTerminal(previous) { dismissalObservers.removeValue(forKey: previous.id)?.cancel() }
            else { endActivity(previous) }
        }
        retireOlderCards(after: replacement)
        recordRelay("预约接力：\(previous?.id ?? "等待中") → \(replacement.id)")
        refreshQueueStatus()
        if canScheduleReservations, UIApplication.shared.applicationState != .background, foregroundMaintenance == nil {
            foregroundMaintenance = .refill
            startForegroundWorkIfNeeded()
        }
    }

    // An earlier handoff may have left another live card behind. Never
    // retire pending reservations, newer cards or a different session.
    private func retireOlderCards(after current: Island) {
        guard isCurrent(sessionID, current.id) else { return }
        for item in Island.activities where item.attributes.sessionID == sessionID
            && item.id != current.id && item.attributes.startedAt < current.attributes.startedAt
            && isLive(item) && ending[item.id] == nil {
            recordRelay("清理本轮残留旧卡 \(item.id)")
            endActivity(item)
        }
    }

    private var endAssertion = UIBackgroundTaskIdentifier.invalid
    private func releaseEndAssertion() {
        guard endAssertion != .invalid else { return }
        let token = endAssertion; endAssertion = .invalid
        UIApplication.shared.endBackgroundTask(token)
    }
    private func retainHandoffTimeInBackground() {
        if UIApplication.shared.applicationState == .background, endAssertion == .invalid {
            endAssertion = UIApplication.shared.beginBackgroundTask(withName: "Finish IslandSpeed activities") { [weak self] in
                MainActor.assumeIsolated { self?.releaseEndAssertion() }
            }
        }
    }
    // Share the same cleanup if stop or another handoff also owns the ID.
    // Start each end independently so a slow retirement cannot block promotion.
    @discardableResult private func endActivity(_ target: Island) -> Task<Void, Never> {
        if let task = ending[target.id] { return task }
        dismissalObservers.removeValue(forKey: target.id)?.cancel()
        retainHandoffTimeInBackground()
        let task = Task { [weak self] in
            await target.end(nil, dismissalPolicy: .immediate)
            guard let self else { return }
            self.ending.removeValue(forKey: target.id)
            if self.ending.isEmpty, self.stagingActivity == nil { self.releaseEndAssertion() }
        }
        ending[target.id] = task
        return task
    }
    // The framework can acknowledge the terminal state before end() returns.
    // Bound how long a queue operation owns editing; slow cleanup continues
    // independently, and an unconfirmed slot is never reused as if it were free.
    private func waitForEnd(_ targets: [Island], token: UUID) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var poll = 5
        repeat {
            guard sessionID == token, !Task.isCancelled else { return false }
            if targets.allSatisfy(isTerminal) { return true }
            do { try await Task.sleep(for: .milliseconds(poll)) } catch { return false }
            poll = min(25, poll + 5)
        } while ContinuousClock.now < deadline
        return sessionID == token && !Task.isCancelled && targets.allSatisfy(isTerminal)
    }

    private func confirmReplacement(_ replacement: Island, token: UUID, firstContent: Snapshot? = nil,
                                    foregroundReset: Bool = false) async -> Bool {
        guard running, sessionID == token, !Task.isCancelled else { return false }
        stagingActivity = replacement
        observeDismissal(of: replacement)
        retainHandoffTimeInBackground()
        var firstUpdate: Task<Void, Never>?
        defer {
            firstUpdate?.cancel()
            if stagingActivity?.id == replacement.id {
                stagingActivity = nil
                if ending.isEmpty { releaseEndAssertion() }
            }
        }
        let previous = activity
        func canContinue() -> Bool {
            running && sessionID == token && activity?.id == previous?.id
                && previous?.activityState != .dismissed && !Task.isCancelled && !isTerminal(replacement)
        }

        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        while canContinue(), !isLive(replacement), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return false }
        }
        guard canContinue(), isLive(replacement) else { return false }

        if let firstContent {
            let timestamp = Date()
            firstUpdate = Task { [weak self] in
                guard let self, !Task.isCancelled, self.running, self.sessionID == token,
                      self.stagingActivity?.id == replacement.id else { return }
                await Self.update(replacement, with: firstContent, timestamp: timestamp)
            }
            func receivedFirstContent() -> Bool {
                let current = replacement.content
                return current.relevanceScore == firstContent.relevanceScore
                    && current.state.totalRelays == firstContent.state.totalRelays
            }
            let deadline = ContinuousClock.now.advanced(by: Self.handoffContentWait)
            while canContinue(), isLive(replacement), !receivedFirstContent(), ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(25)) }
                catch { return false }
            }
            guard canContinue(), isLive(replacement) else { return false }
            let result = receivedFirstContent() ? "已观察到首个内容状态" : "等待首个内容状态超时"
            recordRelay("预约新卡 \(replacement.id)：\(result)，目标优先级 \(firstContent.relevanceScore)")
        }

        // ActivityKit state precedes the island's presentation. Keep both
        // activities alive briefly after the replacement has a chance to render.
        if previous.map(isLive) == true {
            // Only shorten the overlap for an active, freshly requested card
            // inside the app. Preserve scheduled and button handoff protection.
            let fast = foregroundReset && replacement.activityState == .active
            let grace = UIApplication.shared.applicationState == .active
                ? Duration.milliseconds(fast ? 50 : 250) : Self.handoffGrace
            do { try await Task.sleep(for: grace) }
            catch { return false }
        }
        return canContinue() && isLive(replacement)
    }

    private func isCurrent(_ token: UUID, _ id: String) -> Bool {
        running && sessionID == token && activity?.id == id && activity.map(isLive) == true
    }
    private func removePending(_ item: Island, token: UUID) async -> Bool {
        guard sessionID == token, running, isPending(item), scheduled.contains(where: { $0.id == item.id }) else { return false }
        _ = endActivity(item)
        guard await waitForEnd([item], token: token), running else { return false }
        scheduled.removeAll { $0.id == item.id }
        refreshQueueStatus()
        return true
    }
    private func isLimit(_ error: Error) -> Bool {
        guard let authError = error as? ActivityAuthorizationError else { return false }
        switch authError {
        case .targetMaximumExceeded, .globalMaximumExceeded: return true
        default: return false
        }
    }

    typealias ImmediateRequest = @MainActor (SpeedAttributes, Snapshot) throws -> Island

    private func currentCardForAction(_ target: RelayRecoveryLink.Target) async -> Island? {
        restoreIfNeeded(preferring: target)
        reconcile()
        let activityID = target.activityID
        let token = sessionID
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        // The system can display a scheduled card while the sampler still
        // owns its predecessor during the handoff. Wait for the tapped card.
        while running, sessionID == token, activity?.id != activityID, editing,
              scheduled.contains(where: { $0.id == activityID && isLive($0) }),
              ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return nil }
        }
        guard !Task.isCancelled, isCurrent(token, activityID) else { return nil }
        return activity
    }

    func renewNow() {
        Task { _ = await renew(source: "前台", request: nil) }
    }
    func renewFromIntent(activityID: String, request: @escaping @MainActor (SpeedAttributes, Snapshot) throws -> Island) async -> Bool {
        let current = await currentCardForAction(.init(activityID: activityID, sessionID: nil))
        buttonAttempts += 1
        guard let current, isCurrent(sessionID, current.id) else {
            buttonSkipped += 1; buttonResult = "活动已变化或未监控，请从当前网速卡操作。"
            recordRelay(buttonResult); return false
        }
        let token = sessionID
        buttonStage = "主程序收到按钮"
        let success = await renew(source: "按钮", request: request, expectedActivityID: current.id)
        guard sessionID == token else { return false }
        if success { buttonSuccesses += 1 } else { buttonFailures += 1 }
        buttonStage = success ? "新活动已绑定" : "未创建新活动"
        buttonResult = "\(renewStatus) · \(relayStatus)"
        recordRelay(buttonResult)
        return success
    }

    private func renew(source: String, request: ImmediateRequest?, expectedActivityID: String? = nil, recoveringQueue: Bool = false,
                       resettingQueue: Bool = false) async -> Bool {
        reconcile()
        let fromIntent = request != nil
        let operation = fromIntent ? "刷新" : "接力"
        let old = activity
        guard running, !editing, old.map(isLive) ?? resettingQueue,
              expectedActivityID == nil || old?.id == expectedActivityID,
              fromIntent || (!Task.isCancelled && UIApplication.shared.applicationState == .active) else {
            renewStatus = "\(operation)处理中或当前活动不可用"; return false
        }
        if renewalCoolingDown {
            renewStatus = "请在上次操作三秒后重试"; return false
        }
        lastManualRenew = .now
        let token = sessionID
        editing = true
        defer { if sessionID == token { editing = false; reconcile() } }
        // Never end the displayed activity on a failed creation. Once a slot
        // was freed, retries reuse it until the user has filled the queue again.
        var released = false
        let revision = reservationRevision
        func canReplaceCurrent() -> Bool {
            running && sessionID == token && activity?.id == old?.id && (old.map(isLive) ?? resettingQueue)
                && (!(recoveringQueue || resettingQueue) || revision == reservationRevision)
        }
        func freeSlot() async -> Bool {
            guard old == nil || releasedSlotActivityID != old?.id, let last = pendingAppointments.last,
                  await removePending(last, token: token) else { return false }
            released = true; releasedSlotActivityID = old?.id
            return true
        }
        func create() throws -> (Island, SpeedAttributes.ContentState) {
            let anchor = Date()
            let state = readState(pending: pendingAppointments, anchor: anchor, total: renewCount + relayCount + 1)
            let attrs = SpeedAttributes(sessionID: token, startedAt: anchor, buildIdentifier: Self.buildIdentifier,
                                        monitoringStartedAt: monitoringStartedAt)
            let content = snapshot(state, relevanceScore: handoffScore(over: old))
            if let request { return (try request(attrs, content), state) }
            return (try Island.request(attributes: attrs, content: content, pushType: nil), state)
        }
        if fromIntent, !pendingAppointments.isEmpty, pendingAppointments.count >= knownPendingLimit {
            guard await freeSlot(), canReplaceCurrent() else {
                if sessionID == token { renewStatus = "无法确认预约已释放，保留当前活动" }; return false
            }
        }
        do {
            let new: Island, initial: SpeedAttributes.ContentState
            do { (new, initial) = try create() }
            catch {
                // A background button has one authorized creation. Foreground
                // can retry a limit error after releasing a confirmed slot.
                guard !fromIntent, !released, isLimit(error), !Task.isCancelled, UIApplication.shared.applicationState == .active,
                      await freeSlot(), canReplaceCurrent(), !Task.isCancelled, UIApplication.shared.applicationState == .active else { throw error }
                (new, initial) = try create()
            }
            recordRelay("\(source)\(operation)已请求新活动 \(new.id)，初始状态 \(new.activityState)")
            guard await confirmReplacement(new, token: token, foregroundReset: resettingQueue && !fromIntent),
                  running, sessionID == token, activity?.id == old?.id,
                  old?.activityState != .dismissed, !Task.isCancelled, isLive(new),
                  (!(recoveringQueue || resettingQueue) || revision == reservationRevision) else {
                _ = endActivity(new)
                if running, sessionID == token {
                    renewFailures += 1
                    renewStatus = "新活动未能接管，已撤销本次\(operation)"
                    recordRelay("\(renewStatus)：\(new.id)，状态 \(new.activityState)")
                }
                return false
            }
            bind(new); renewCount += 1; lastState = initial; lastAttempt = .now
            if recoveringQueue { recoveryActivityID = new.id }
            lastPublishedValue = key(initial)
            renewStatus = "\(source)\(operation)成功"; status = "监控中"
            saveSession(); refreshQueueStatus()
            recordRelay("\(source)\(operation)：\(old?.id ?? "等待中") → \(new.id)，新活动状态 \(new.activityState)")
            if let old {
                endActivity(old)
                // Give the system time to acknowledge removal before the
                // background intent returns. Cleanup continues on timeout.
                if fromIntent, !(await waitForEnd([old], token: token)), sessionID == token {
                    recordRelay("新卡已接管，仍在等待系统移除旧卡 \(old.id)")
                }
            }
            guard isCurrent(token, new.id) else { return false }
            retireOlderCards(after: new)
            if !fromIntent && canScheduleReservations {
                if resettingQueue { prepareReplan(at: new.attributes.startedAt) }
                _ = await editReservations(for: new, token: token, endingActivity: old)
            }
            return true
        } catch {
            if sessionID == token {
                renewFailures += 1; renewStatus = "\(source)\(operation)失败，保留当前网速：\(error.localizedDescription)"
                recordRelay("\(renewStatus) · \(errorDetail(error))")
                refreshQueueStatus()
            }
            return false
        }
    }

    @available(iOS 26.0, *)
    private func appendReservation(at date: Date, token: UUID, request: ReservationRequest? = nil) throws {
        let attributes = SpeedAttributes(sessionID: token, startedAt: date, buildIdentifier: Self.buildIdentifier,
                                         monitoringStartedAt: monitoringStartedAt)
        let blank = SpeedAttributes.ContentState(down: 0, up: 0, sampledAt: date, sampleNumber: 0, alignedRelays: 0,
                                                 relayIntervalSeconds: relayInterval)
        let content = snapshot(blank)
        let alert = AlertConfiguration(
            title: "灵动网速",
            body: "预约的网速活动已启动",
            sound: .named("RelaySilence.caf")
        )
        let next: Island
        if let request { next = try request(attributes, content, alert, date) }
        else { next = try ReserveOneIslandIntent.schedule(attributes, content, alert, date) }
        scheduled.append(next)
        observeDismissal(of: next)
        scheduled.sort { $0.attributes.startedAt < $1.attributes.startedAt }
        refreshQueueStatus()
    }

    private func editReservations(for current: Island, token: UUID, endingActivity: Island? = nil) async -> Bool {
        guard #available(iOS 26.0, *) else { return false }
        let revision = reservationRevision
        func canCreate() -> Bool {
            isCurrent(token, current.id) && canScheduleReservations && reservationRevision == revision
                && !Task.isCancelled && UIApplication.shared.applicationState == .active
                && !scheduled.contains(where: isLive)
        }
        // Re-entry may race with end() calls started by a cancelled pass.
        // Confirm those removals before deciding how many slots to release.
        let inFlight = pendingAppointments.filter { ending[$0.id] != nil }
        if !inFlight.isEmpty {
            guard await waitForEnd(inFlight, token: token), canCreate() else { return false }
            refreshQueueStatus()
        }
        var old = endingActivity
        var added = 0
        var retriedLimit = false
        defer { if sessionID == token { refreshQueueStatus() } }
        while added < RelaySchedule.capacity {
            guard canCreate() else { return false }
            let pending = pendingAppointments
            if let previous = old, isTerminal(previous) { old = nil }
            let obsolete = pending.filter { retiringAppointments.contains($0.id) }
            let count = RelaySchedule.retirementBatchSize(pending: pending.count, obsolete: obsolete.count,
                                                          limit: knownPendingLimit, endingCard: old != nil)
            if count > 1 || (count == 1 && old != nil) {
                // Release the farthest slots together, overlapping the old
                // card's retirement. Refill before touching the nearer slots.
                let batch = Array(obsolete.suffix(count))
                guard batch.allSatisfy(isPending), canCreate() else { return false }
                for item in batch { endActivity(item) }
                var targets = batch
                if let previous = old { targets.append(previous) }
                guard await waitForEnd(targets, token: token), canCreate() else { return false }
                old = nil
                scheduled.removeAll(where: isTerminal)
                refreshQueueStatus()
                continue
            }
            let planned = plan(for: current.attributes.startedAt, pending: pending)
            if let release = planned.release {
                let candidates = pending.filter { $0.attributes.startedAt == release }
                if let target = candidates.last(where: { retiringAppointments.contains($0.id) })
                    ?? (planned.next == nil ? nil : candidates.last) {
                    guard await removePending(target, token: token), canCreate() else { return false }
                }
            }
            guard let date = planned.next else { break }
            guard date > Date() else { return false }
            do {
                try appendReservation(at: date, token: token)
                added += 1
            } catch {
                reservationFailure = errorDetail(error)
                if isLimit(error), let older = old {
                    old = nil
                    guard await waitForEnd([older], token: token), canCreate() else { return false }
                    continue
                }
                // Replace obsolete reservations only when the system reports a smaller capacity.
                if isLimit(error), !pending.isEmpty, planned.release == nil {
                    knownPendingLimit = min(knownPendingLimit, pending.count)
                    if !retriedLimit, plan(for: current.attributes.startedAt, pending: pending).release != nil {
                        retriedLimit = true
                        continue
                    }
                }
                reservationProbe = "本次新增 \(added) 个，其他预约保留"
                recordRelay("预约失败：\(reservationFailure) · \(reservationProbe)")
                return false
            }
        }
        reservationProbe = added == 0 ? "预约已对齐" : "本次新增 \(added) 个"
        if added > 0 { recordRelay(reservationProbe) }
        return true
    }

    func reserveOneFromIntent(activityID: String, request: @escaping ReservationRequest,
                              replace: @escaping ImmediateRequest) async -> Bool {
        let current = await currentCardForAction(.init(activityID: activityID, sessionID: nil))
        standaloneAttempts += 1
        let pending = pendingAppointments
        let now = Date()
        guard #available(iOS 26.0, *), canScheduleReservations, !editing,
              let current, isCurrent(sessionID, current.id) else {
            standaloneResult = "当前活动已变化、接力忙或预约已关闭"
            recordRelay(standaloneResult)
            return false
        }

        // A late tap must not skip the missed relay and leave a frozen
        // card on the island until the next time slot. Use one request.
        if SpeedAttributes.ContentState.needsReplacement(
            pending: pending.count, startedAt: current.attributes.startedAt, interval: relayInterval,
            stale: current.activityState == .stale || latestUpdateIsStalled, now: now
        ) {
            let token = sessionID
            let switched = await renew(source: "末卡超时", request: replace,
                                       expectedActivityID: current.id, recoveringQueue: true)
            guard sessionID == token else { return false }
            if switched { standaloneSuccesses += 1 }
            standaloneResult = switched ? "预约已用完，已刷新网速卡，可继续新增预约" : renewStatus
            recordRelay(standaloneResult)
            return switched
        }
        guard let date = RelaySchedule.additionDate(anchor: queueAnchor ?? current.attributes.startedAt,
                                                   interval: relayInterval, now: now,
                                                   existing: pending.map { $0.attributes.startedAt }) else {
            standaloneResult = pending.count >= RelaySchedule.capacity ? "预约已满" : "当前活动已变化、接力忙或预约已关闭"
            recordRelay(standaloneResult)
            return false
        }
        do {
            try appendReservation(at: date, token: sessionID, request: request)
            lastCheckDue = nil
            standaloneSuccesses += 1
            standaloneResult = "新增一个预约，剩余 \(pendingCount) 个"
            recordRelay(standaloneResult)
            return true
        } catch {
            reservationFailure = errorDetail(error)
            standaloneResult = "新增预约失败：\(reservationFailure)"
            recordRelay(standaloneResult)
            return false
        }
    }

    private func replanInForeground(reporting: Bool = false) async {
        reconcile()
        guard let current = activity, running, canScheduleReservations, !editing, !Task.isCancelled,
              UIApplication.shared.applicationState == .active else { return }
        let token = sessionID
        let revision = reservationRevision
        editing = true
        defer { if sessionID == token { editing = false; reconcile() } }
        _ = await editReservations(for: current, token: token)
        if isCurrent(token, current.id), reservationRevision == revision, canScheduleReservations,
           reporting || recoveryActivityID == current.id {
            reportForegroundRecovery(for: current)
        }
    }
    func scheduleRelay() {
        guard running, relayEnabled, !clearingAppointments else { return }
        foregroundRelayPaused = false
        nextForegroundReplan = nil
        foregroundMaintenance = .replan
        startForegroundWorkIfNeeded()
    }

    func setRelayEnabled(_ enabled: Bool) {
        guard Self.supportsReservations, relayEnabled != enabled, !clearingAppointments else { return }
        relayEnabled = enabled
        lastCheckDue = nil
        if enabled { scheduleRelay() }
        else { clearReservations() }
    }

    func cancelRelay() {
        guard running, relayEnabled, !clearingAppointments else { return }
        foregroundRelayPaused = true
        clearReservations()
    }

    private func clearReservations() {
        reservationRevision += 1
        foregroundWork?.cancel()
        foregroundMaintenance = nil
        foregroundRecoveryRequest = nil
        foregroundRecoveryStatus = nil
        nextForegroundReplan = nil
        queueAnchor = nil
        retiringAppointments.removeAll()
        guard running else { return }

        reconcile()
        let targets = pendingAppointments
        guard !targets.isEmpty else { refreshQueueStatus(); return }
        let token = sessionID
        clearingAppointments = true
        for item in targets { _ = endActivity(item) }
        Task {
            _ = await waitForEnd(targets, token: token)
            guard running, sessionID == token else { return }
            clearingAppointments = false
            reconcile()
            refreshQueueStatus()
            recordRelay("解除预约，系统中仍待接力 \(pendingCount) 个")
            startForegroundWorkIfNeeded()
        }
    }

    private func schedulePeriodicReplan(at now: ContinuousClock.Instant) {
        guard sceneIsActive, UIApplication.shared.applicationState == .active, canScheduleReservations else { return }
        guard activity.map(isLive) == true else {
            if nextForegroundReplan != nil { nextForegroundReplan = nil }
            return
        }
        guard let due = nextForegroundReplan else {
            nextForegroundReplan = now.advanced(by: RelaySchedule.foregroundReplanInterval)
            return
        }
        guard now >= due, !arrangingAppointments, foregroundWork == nil else { return }
        nextForegroundReplan = now.advanced(by: RelaySchedule.foregroundReplanInterval)
        foregroundMaintenance = .replan
        startForegroundWorkIfNeeded()
    }

    func stop() { cancelShortcutRetry(); finish("已停止") }

    func stopFromShortcut() async -> Bool {
        cancelShortcutRetry()
        // Take a snapshot before suspending. Never end a later session that
        // starts while ActivityKit is acknowledging this stop.
        let reason = "已从快捷指令停止"
        var targets: [Island] = []
        if running {
            targets = finish(reason)
        } else {
            stopGeneration += 1
            sessionID = UUID()
            UserDefaults.standard.removeObject(forKey: Self.sessionKey)
            status = reason
        }
        // A cold-launch stop must also work with a missing saved session.
        // No restoration, location request or new activity is needed.
        let tracked = Set(targets.map(\.id))
        for item in Island.activities where !isTerminal(item) && !tracked.contains(item.id) {
            endActivity(item)
            targets.append(item)
        }
        let confirmed = await waitForEnd(targets, token: sessionID)
        recordRelay("快捷指令关闭 \(targets.count) 张活动及预约，系统确认：\(confirmed)")
        return confirmed
    }

    func stopFromIntent(sessionID requestedSession: UUID) async {
        let targets: [Island]
        if running, sessionID == requestedSession {
            targets = finish("已从网速卡停止")
        } else {
            // The button may be delivered to a newly launched process. Clear
            // the stored session directly so cleanup never restarts sampling.
            if !running, savedSession?.id == requestedSession {
                cancelShortcutRetry()
                UserDefaults.standard.removeObject(forKey: Self.sessionKey)
                status = "已从网速卡停止"
            }
            targets = Island.activities.filter { $0.attributes.sessionID == requestedSession && !isTerminal($0) }
            for item in targets { endActivity(item) }
            if !targets.isEmpty { recordRelay("从网速卡请求关闭 \(targets.count) 张活动及预约") }
        }
        if !targets.isEmpty, !(await waitForEnd(targets, token: sessionID)) {
            recordRelay("停止监控后仍在等待系统结束活动及预约")
        }
    }

    @discardableResult private func finish(_ reason: String) -> [Island] {
        guard running else { return [] }
        cancelShortcutRetry()
        stopGeneration += 1
        let tracked = scheduled + [activity, stagingActivity].compactMap { $0 }
        let owned = Island.activities.filter { $0.attributes.sessionID == sessionID }
        var ids: Set<String> = []
        let targets = (tracked + owned).filter { $0.activityState != .dismissed && ids.insert($0.id).inserted }
        UserDefaults.standard.removeObject(forKey: Self.sessionKey)
        running = false
        relayInterval = max(RelaySchedule.minimumInterval, relayInterval)
        sessionID = UUID(); editing = false
        monitoringStartedAt = nil
        clearingAppointments = false
        foregroundRelayPaused = false
        nextForegroundReplan = nil
        loop?.cancel(); loop = nil; foregroundWork?.cancel()
        for observer in dismissalObservers.values { observer.cancel() }
        dismissalObservers.removeAll()
        baseline = nil
        foregroundRecoveryRequest = nil; foregroundMaintenance = nil; retiringAppointments.removeAll()
        foregroundRecoveryStatus = nil
        bind(nil)
        stagingActivity = nil
        scheduled.removeAll(); appointmentDates = []
        for item in targets { endActivity(item) }
        if ending.isEmpty { releaseEndAssertion() }
        location.stop(); hasReading = false; lastValid = nil
        status = reason; activityState = "已停止"; relayStatus = "预约已取消"
        recordRelay("停止监控：\(reason)，请求结束 \(targets.count) 张活动及预约")
        return targets
    }

    func openRelayRecovery(_ target: RelayRecoveryLink.Target) {
        guard relayEnabled else { return }
        foregroundRecoveryRequest = target
        startForegroundWorkIfNeeded()
    }

    func sceneChanged(_ phase: ScenePhase) {
        sceneIsActive = phase == .active
        if phase == .background {
            cancelShortcutRetry()
            nextForegroundReplan = nil
            foregroundRelayPaused = false
            foregroundWork?.cancel()
            foregroundMaintenance = nil
            if running && baseline == nil { baseline = (sampleCount, submitCount, Date()) }
        }
        guard phase == .active else { return }
        let restored = !running && restoreIfNeeded(preferring: foregroundRecoveryRequest)
        reconcile()
        refreshLocation()
        let returned = baseline != nil
        if let baseline {
            let elapsed = Int(max(0, Date().timeIntervalSince(baseline.date)))
            backgroundReport = "离开 \(elapsed) 秒：新增 \(sampleCount - baseline.samples) 个样本，\(submitCount - baseline.submits) 次更新调用返回"
            self.baseline = nil
        }
        if running && (returned || restored || (needsUpgradeRefresh && foregroundWork == nil)) {
            if !relayEnabled && !pendingAppointments.isEmpty && !clearingAppointments { clearReservations() }
            if !foregroundRelayPaused { foregroundMaintenance = .reset }
        }
        startForegroundWorkIfNeeded()
    }

    private func startForegroundWorkIfNeeded() {
        guard sceneIsActive, foregroundWork == nil,
              foregroundRecoveryRequest != nil || foregroundMaintenance != nil else { return }
        foregroundWork = Task { [weak self] in
            guard let self else { return }
            await self.performForegroundWork()
        }
    }

    private func performForegroundWork() async {
        defer {
            foregroundWork = nil
            startForegroundWorkIfNeeded()
        }
        while sceneIsActive && !Task.isCancelled && (foregroundRecoveryRequest != nil || foregroundMaintenance != nil) {
            guard UIApplication.shared.applicationState == .active, !editing, !starting, !clearingAppointments else {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                continue
            }
            let maintenance = foregroundMaintenance
            let began = ContinuousClock.now
            let token = sessionID
            defer {
                if running, sessionID == token, !Task.isCancelled {
                    let elapsed = Int(began.duration(to: .now) / .milliseconds(1))
                    recordRelay("前台排程耗时 \(elapsed) ms，待接力 \(pendingCount)，\(queueResetStatus)")
                }
            }
            foregroundMaintenance = nil
            if let target = foregroundRecoveryRequest {
                if maintenance == .replan { foregroundMaintenance = .replan }
                let handled = await recoverQueueFromLink(target)
                if foregroundRecoveryRequest == target { foregroundRecoveryRequest = nil }
                if !handled, !Task.isCancelled, maintenance == .reset { await resetInForeground() }
            } else if maintenance == .reset {
                await resetInForeground()
            } else {
                if maintenance == .replan {
                    guard canScheduleReservations else { continue }
                    if activity.map(isLive) != true {
                        await resetInForeground()
                        continue
                    }
                    prepareReplan(at: Date())
                }
                await replanInForeground(reporting: true)
            }
        }
    }

    private func resetInForeground() async {
        refreshLocation()
        guard running else { return }
        let upgrading = needsUpgradeRefresh
        if !relayEnabled {
            if upgrading || activity?.activityState == .stale || latestUpdateIsStalled {
                _ = await renew(source: upgrading ? "版本升级" : "前台恢复", request: nil)
            }
            return
        }
        guard canScheduleReservations else { return }
        let token = sessionID
        foregroundRecoveryStatus = "正在重排全部预约…"
        // A rapid exit can cancel a foreground swap after freeing a slot.
        // The anti-double-tap window protects card creation, not queue repair.
        let freshFor = RelaySchedule.foregroundReplanInterval / .seconds(1)
        if !upgrading, let current = activity, current.activityState == .active, !latestUpdateIsStalled,
           renewalCoolingDown || Date().timeIntervalSince(current.attributes.startedAt) < freshFor {
            prepareReplan(at: Date())
            await replanInForeground(reporting: true)
            return
        }
        let renewed = await renew(source: upgrading ? "版本升级" : "回前台重排", request: nil,
                                  recoveringQueue: true, resettingQueue: true)
        guard running, sessionID == token, canScheduleReservations else { return }
        if renewed, let activity {
            reportForegroundRecovery(for: activity)
        } else {
            showForegroundRecovery("前台重排未完成，剩余 \(pendingAppointments.count) 个预约。\(renewStatus)")
        }
    }

    private func recoverQueueFromLink(_ target: RelayRecoveryLink.Target) async -> Bool {
        let matchingCard = await currentCardForAction(target)
        guard running, canScheduleReservations, !Task.isCancelled,
              let current = activity, isLive(current),
              target.sessionID.map({ $0 == sessionID }) ?? (matchingCard != nil) else {
            showForegroundRecovery("当前没有可补齐预约的网速活动。")
            return false
        }
        let token = sessionID
        let expired = Date().timeIntervalSince(current.attributes.startedAt) >= Double(relayInterval)
        let needsNewCard = current.activityState == .stale || latestUpdateIsStalled
            || (pendingAppointments.isEmpty && (recoveryActivityID != current.id || expired))
        if needsNewCard {
            let renewed = await renew(source: "预约恢复", request: nil, expectedActivityID: current.id, recoveringQueue: true)
            guard running, sessionID == token, canScheduleReservations else { return true }
            guard renewed, let replacement = activity, replacement.id != current.id,
                  isCurrent(token, replacement.id) else {
                showForegroundRecovery(renewStatus)
                return true
            }
            reportForegroundRecovery(for: replacement)
        } else {
            await replanInForeground(reporting: true)
        }
        return true
    }

    private func reportForegroundRecovery(for current: Island) {
        let pending = pendingAppointments
        let count = plan(for: current.attributes.startedAt, pending: pending).matched
        let oldCount = pending.filter { retiringAppointments.contains($0.id) }.count
        let capacity = RelaySchedule.capacity
        if count == capacity && oldCount == 0 {
            if recoveryActivityID == current.id {
                recoveryActivityID = nil
                saveSession()
            }
            showForegroundRecovery("已排好 \(count)/\(capacity) 个预约，可切回其他 App。")
        } else {
            let fallback = oldCount == 0 ? "" : "，仍有 \(oldCount) 个旧预约可接续"
            showForegroundRecovery("已排 \(count)/\(capacity) 个新预约\(fallback)。可在 App 内重排剩余预约。")
        }
    }

    private func showForegroundRecovery(_ result: String) {
        foregroundRecoveryStatus = result
        recordRelay("前台预约：\(result)")
    }

    func copyDiagnostics() {
        let lines = ["IslandSpeed \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—") · \(Date())", "定位：\(useLocation) · \(locationStatus)", "活动：\(activityState) · \(activityAge)s · 重建 \(renewCount) · ID \(currentActivityID)", renewStatus, "采样/发起/返回/同值跳过检查：\(sampleCount)/\(attemptCount)/\(submitCount)/\(unchangedChecks)", "最近发起显示值：\(lastPublishedValue)", "防抖检查抑制：\(suppressedCount) · 当前活动发起：\(activityAttempts) · 内容观察：\(observedCount)", "预约：\(relayStatus)", "接力失败：\(renewFailures)", "间隔：\(refreshInterval)s · 实际 \(effectiveInterval)s · 同值约60秒确认 · 时间戳开", "最近返回耗时：\(lastLatency)s · 循环中断：\(lastGap)s", backgroundReport]
        let extra = ["本轮成功预约峰值：\(reservationPeak) · 当前待接力：\(pendingCount) · 累计接力：\(renewCount + relayCount)",
                     "预约时间表：\(pendingAppointments.map { $0.attributes.startedAt.formatted(.dateTime.hour().minute().second()) }.joined(separator: "、"))",
                     "队列重置：\(queueResetStatus)", "最近预约探测：\(reservationProbe)", "最近预约失败：\(reservationFailure)",
                     "新增预约或末卡刷新：\(standaloneAttempts) 次，成功 \(standaloneSuccesses) 次；\(standaloneResult)",
                     "Intent 路由：\(intentRoutingMode)",
                     "按钮接力：\(buttonAttempts) 次，成功 \(buttonSuccesses) 次，失败 \(buttonFailures) 次，跳过 \(buttonSkipped) 次；阶段：\(buttonStage)；\(buttonResult)", "--- 接力事件（最近120条，跨启动保留） ---"]
        UIPasteboard.general.string = (lines + extra + relayEvents).joined(separator: "\n")
    }
}
