import ActivityKit
import Foundation

struct SpeedAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var down: Double
        var up: Double
        var sampledAt: Date
        var sampleNumber: Int? = nil
        var pendingRelays: Int? = nil
        var totalRelays: Int? = nil
        var nextRelay: Date? = nil
        var alignedRelays: Int? = nil
        var lostSample: Bool? = nil
        var relayIntervalSeconds: Int? = nil

        // The widget can be displaying cached state. The app evaluates the
        // same policy with the actual queue and current interval at tap time.
        static func needsReplacement(pending: Int, startedAt: Date, interval: Int?,
                                     stale: Bool, now: Date) -> Bool {
            guard pending == 0 else { return false }
            if stale { return true }
            guard let interval, interval > 0 else { return false }
            return now.timeIntervalSince(startedAt) >= Double(interval)
        }
    }
    var sessionID: UUID? = nil
    var startedAt: Date
    var buildIdentifier: String? = nil
    var monitoringStartedAt: Date? = nil
}

enum RelayRecoveryLink {
    struct Target: Equatable {
        let activityID: String
        let sessionID: UUID?
    }

    static func url(activityID: String, sessionID: UUID?) -> URL? {
        var components = URLComponents()
        components.scheme = "islandspeed"
        components.host = "relay"
        components.path = "/restore"
        var items = [URLQueryItem(name: "activity", value: activityID)]
        if let sessionID {
            items.append(URLQueryItem(name: "session", value: sessionID.uuidString))
        }
        components.queryItems = items
        return components.url
    }

    static func target(from url: URL) -> Target? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "islandspeed", components.host == "relay", components.path == "/restore",
              let items = components.queryItems, let first = items.first, first.name == "activity",
              let activityID = first.value, !activityID.isEmpty else { return nil }
        if items.count == 1 { return Target(activityID: activityID, sessionID: nil) }
        guard items.count == 2, items[1].name == "session", let value = items[1].value,
              let sessionID = UUID(uuidString: value) else { return nil }
        return Target(activityID: activityID, sessionID: sessionID)
    }
}

enum RateText {
    static func parts(_ bytes: Double) -> (String, String) {
        let v = max(0, bytes.isFinite ? bytes : 0)
        if v >= 1_000_000 {
            let n = v / 1_000_000
            return (String(format: n < 10 ? "%.1f" : "%.0f", n), "MB/s")
        }
        if v >= 1_000 {
            let n = v / 1_000
            return (String(format: n < 10 ? "%.1f" : "%.0f", n), "KB/s")
        }
        return (String(format: "%.0f", v), "B/s")
    }
}
