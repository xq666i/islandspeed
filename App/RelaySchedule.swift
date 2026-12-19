import Foundation

enum RelaySchedule {
    static let capacity = 4
    static let minimumInterval = 120
    static let maximumInterval = 300
    static let defaultInterval = 240
    static let foregroundReplanInterval = Duration.seconds(10)
    static let intervalOptions = Array(stride(from: minimumInterval, through: maximumInterval, by: 30))

    // The grid belongs to the active activity, even after a delayed wake.
    static func dates(anchor: Date, interval: Int, now: Date) -> [Date] {
        let step = Double(max(1, interval))
        let first = floor(max(0, now.timeIntervalSince(anchor)) / step) + 1
        return (0..<capacity).map { anchor.addingTimeInterval((first + Double($0)) * step) }
    }

    // ActivityKit may round dates when storing an activity across launches.
    static func matches(_ lhs: Date, _ rhs: Date) -> Bool {
        abs(lhs.timeIntervalSince(rhs)) < 0.5
    }

    // Reuse a subsecond-aligned grid as a whole. Otherwise an interval
    // change can interleave rounded old times and fractional new times.
    static func alignedAnchor(_ anchor: Date, interval: Int, existing: [Date]) -> Date {
        for date in dates(anchor: anchor, interval: interval, now: anchor) {
            if let kept = existing.first(where: { matches($0, date) }) {
                return anchor.addingTimeInterval(kept.timeIntervalSince(date))
            }
        }
        return anchor
    }

    // Match each slot once. An almost simultaneous second replan can reuse
    // an already aligned appointment without another end/request round trip.
    static func obsoleteIndices(desired: [Date], existing: [Date]) -> [Int] {
        var remaining = desired
        return existing.indices.filter { index in
            guard let slot = remaining.firstIndex(where: { matches(existing[index], $0) }) else { return true }
            remaining.remove(at: slot)
            return false
        }
    }

    // Only batch at capacity. Leave two usable reservations until replacements
    // have been accepted. Smaller queues keep the single-slot fallback.
    static func retirementBatchSize(pending: Int, obsolete: Int, limit: Int, endingCard: Bool) -> Int {
        guard pending + (endingCard ? 1 : 0) >= limit else { return 0 }
        return min(2, obsolete, max(0, pending - 2))
    }

    static func plan(anchor: Date, interval: Int, now: Date, existing: [Date], retiring: [Date] = [], available: Int = capacity)
        -> (matched: Int, next: Date?, release: Date?) {
        let desired = dates(anchor: anchor, interval: interval, now: now)
        let usual = plan(desired: desired, existing: existing, available: available)
        if let lastOld = retiring.max() {
            // Old appointments occupy slots, even when their times match the
            // new plan. Never create two appointments for the same time.
            let sameTime = usual.next.flatMap { next in retiring.first { matches($0, next) } }
            let needsSlot = existing.count + retiring.count >= available || usual.next == nil
            return (usual.matched, usual.next, sameTime ?? (needsSlot ? lastOld : nil))
        }
        // A manual handoff changes the anchor. Keep the existing cadence when
        // it preserves more appointments and its first handoff is no later.
        guard let first = existing.filter({ $0 > max(now, anchor) }).min(), first < desired[0] else { return usual }
        let step = Double(max(1, interval))
        let retainedDates = (0..<capacity).map { first.addingTimeInterval(Double($0) * step) }
        let retained = plan(desired: retainedDates, existing: existing, available: available)
        return retained.matched > usual.matched ? retained : usual
    }

    static func additionDate(anchor: Date, interval: Int, now: Date, existing: [Date]) -> Date? {
        guard existing.count < capacity else { return nil }
        return plan(anchor: anchor, interval: interval, now: now, existing: existing).next
    }

    static func plan(desired: [Date], existing: [Date], available: Int = capacity) -> (matched: Int, next: Date?, release: Date?) {
        var unmatched = existing
        var missing: [Date] = []
        for date in desired {
            if let index = unmatched.firstIndex(where: { matches($0, date) }) {
                unmatched.remove(at: index)
            } else {
                missing.append(date)
            }
        }
        return (desired.count - missing.count, missing.first,
                existing.count >= available ? unmatched.max() : nil)
    }
}
