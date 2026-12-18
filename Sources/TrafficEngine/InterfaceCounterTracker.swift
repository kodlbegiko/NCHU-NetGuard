import Foundation
import NetGuardCore

/// Raw hardware counter reading for a single network interface.
public struct RawInterfaceSample: Sendable, Equatable {
    public let interfaceName: String
    public let rawRxBytes: UInt64
    public let rawTxBytes: UInt64
    public let capturedAt: Date
    public let monotonicSeconds: Double
    /// Whether the underlying counter is 32-bit (e.g., legacy `if_data`) vs 64-bit (`if_data64`).
    public let is32BitCounter: Bool

    public init(
        interfaceName: String,
        rawRxBytes: UInt64,
        rawTxBytes: UInt64,
        capturedAt: Date,
        monotonicSeconds: Double,
        is32BitCounter: Bool = false
    ) {
        self.interfaceName = interfaceName
        self.rawRxBytes = rawRxBytes
        self.rawTxBytes = rawTxBytes
        self.capturedAt = capturedAt
        self.monotonicSeconds = monotonicSeconds
        self.is32BitCounter = is32BitCounter
    }
}

/// Accumulated per-interface state for the current day.
public struct InterfaceDailySummary: Codable, Sendable, Equatable {
    public let interfaceName: String
    public let kind: InterfaceKind
    public let rxBytes: UInt64
    public let txBytes: UInt64
    public let rxBytesPerSec: Double
    public let txBytesPerSec: Double
    public let freshness: DataFreshness
    public let samplingGapCount: Int
    public let counterResetCount: Int
    public let counterWrapCount: Int

    public var totalBytes: UInt64 { rxBytes &+ txBytes }
}

/// Archived totals produced when local calendar date rolls over.
public struct DailyTrafficArchive: Codable, Sendable, Equatable {
    public let dateKey: String
    public let perInterface: [String: InterfaceDailySummary]
    public let physicalRxBytes: UInt64
    public let physicalTxBytes: UInt64

    public var physicalTotalBytes: UInt64 { physicalRxBytes &+ physicalTxBytes }
}

/// Multi-interface byte counter engine with independent baselines, monotonic timing,
/// 32-bit wraparound vs reset distinction, sampling gap tracking, and cross-day rollover (NG-002).
public final class InterfaceCounterTracker: @unchecked Sendable {
    private struct InterfaceState {
        var lastRawRx: UInt64
        var lastRawTx: UInt64
        var lastMonotonic: Double
        var lastCapturedAt: Date
        var dailyRx: UInt64 = 0
        var dailyTx: UInt64 = 0
        var rxRate: Double = 0
        var txRate: Double = 0
        var presentInLatestBatch = true
        var hasLiveRate = false
        var freshness: DataFreshness = .fresh
        var gapCount: Int = 0
        var resetCount: Int = 0
        var wrapCount: Int = 0
    }

    private let lock = NSLock()
    private let calendar: Calendar
    /// Elapsed monotonic seconds above which a sample is flagged as a sleep/sampling gap.
    private let gapThresholdSeconds: Double
    /// Plausible maximum single-interval throughput (bytes/sec) used to distinguish
    /// genuine 32-bit wraparound from an interface counter reset (default: 10 Gbps = 1.25 GB/s).
    private let maxPlausibleBytesPerSec: Double
    private let maxArchivedDays: Int

    private var currentDateKey: String?
    private var states: [String: InterfaceState] = [:]
    private var _archivedDays: [DailyTrafficArchive] = []
    private var _lastSampleReadFailed: Bool = false

    public var archivedDays: [DailyTrafficArchive] {
        lock.lock()
        defer { lock.unlock() }
        return _archivedDays
    }

    /// True when the most recent `ingest(_:)` batch was empty (e.g. `sysctl` read failed),
    /// signaling UI that live throughput is unavailable rather than genuinely 0 bps.
    public var lastSampleReadFailed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _lastSampleReadFailed
    }

    public init(
        calendar: Calendar = .current,
        gapThresholdSeconds: Double = 30.0,
        maxPlausibleBytesPerSec: Double = 1_250_000_000.0,
        maxArchivedDays: Int = 7
    ) {
        self.calendar = calendar
        self.gapThresholdSeconds = gapThresholdSeconds
        self.maxPlausibleBytesPerSec = maxPlausibleBytesPerSec
        self.maxArchivedDays = max(1, maxArchivedDays)
    }

    /// Ingests a batch of interface counter samples. Returns an archive if a day rollover occurred.
    /// If `samples` is empty (e.g. underlying `sysctl` read failed), preserves daily accumulators,
    /// zeroes instantaneous rates, and marks tracked interfaces `.stale` so phantom speed never sticks.
    @discardableResult
    public func ingest(_ samples: [RawInterfaceSample], at capturedAt: Date? = nil) -> DailyTrafficArchive? {
        lock.lock()
        defer { lock.unlock() }
        let archive = (capturedAt ?? samples.first?.capturedAt).flatMap { rolloverIfNeededLocked(at: $0) }
        guard !samples.isEmpty else {
            _lastSampleReadFailed = true
            for name in states.keys {
                states[name]?.rxRate = 0
                states[name]?.txRate = 0
                states[name]?.freshness = .stale
                states[name]?.presentInLatestBatch = false
                states[name]?.hasLiveRate = false
            }
            return archive
        }
        _lastSampleReadFailed = false

        var seenNames = Set<String>()
        seenNames.reserveCapacity(samples.count)
        for sample in samples {
            seenNames.insert(sample.interfaceName)
            ingestSingleLocked(sample)
        }

        // Zero live rates for any previously-seen interface that was unplugged/removed so phantom throughput never sticks
        for name in states.keys where !seenNames.contains(name) {
            states[name]?.rxRate = 0
            states[name]?.txRate = 0
            states[name]?.presentInLatestBatch = false
            states[name]?.hasLiveRate = false
        }
        return archive
    }

    /// Live interval evidence is independent of the daily ledger's freshness.
    /// An empty/incomplete physical measurement is nil; a measured idle interval is 0/0.
    public func liveRates(includeInterfaces: Bool = true) -> LiveRateSnapshot {
        lock.lock()
        defer { lock.unlock() }
        var rates: [String: LiveTransferRate] = [:]
        var rx = 0.0
        var tx = 0.0
        var hasPhysical = false
        var complete = true
        for (name, state) in states where state.presentInLatestBatch {
            let physical = InterfaceClassifier.classify(name).isCountedInPhysicalTotal
            hasPhysical = hasPhysical || physical
            guard state.hasLiveRate else {
                if physical { complete = false }
                continue
            }
            if includeInterfaces {
                rates[name] = LiveTransferRate(rxBytesPerSecond: state.rxRate, txBytesPerSecond: state.txRate)
            }
            if physical {
                rx += state.rxRate
                tx += state.txRate
            }
        }
        let combined = hasPhysical && complete ? LiveTransferRate(rxBytesPerSecond: rx, txBytesPerSecond: tx) : nil
        return LiveRateSnapshot(physical: combined, byInterface: rates)
    }

    /// Resume requires two observed counters for a current rate, but keeps daily byte accounting intact.
    public func invalidateLiveRateContinuity() {
        lock.lock()
        defer { lock.unlock() }
        for name in states.keys {
            states[name]?.presentInLatestBatch = false
            states[name]?.hasLiveRate = false
        }
    }

    /// Clears all in-memory interface baselines, daily counters, and archived days so
    /// subsequent `ingest()` calls establish fresh zero-delta baselines (P1 delete-all fix).
    public func resetAll() {
        lock.lock()
        defer { lock.unlock() }
        states.removeAll()
        currentDateKey = nil
        _archivedDays.removeAll()
        _lastSampleReadFailed = false
    }

    /// Returns per-interface daily summaries keyed by interface name.
    public func summaries() -> [String: InterfaceDailySummary] {
        lock.lock()
        defer { lock.unlock() }
        return summariesLocked()
    }

    private func summariesLocked() -> [String: InterfaceDailySummary] {
        var result: [String: InterfaceDailySummary] = [:]
        for (name, st) in states {
            result[name] = InterfaceDailySummary(
                interfaceName: name,
                kind: InterfaceClassifier.classify(name),
                rxBytes: st.dailyRx,
                txBytes: st.dailyTx,
                rxBytesPerSec: st.rxRate,
                txBytesPerSec: st.txRate,
                freshness: st.freshness,
                samplingGapCount: st.gapCount,
                counterResetCount: st.resetCount,
                counterWrapCount: st.wrapCount
            )
        }
        return result
    }

    /// Returns deduplicated totals across physical interfaces only (excluding VPN/virtual tunnels).
    public func physicalTotals() -> (rxBytes: UInt64, txBytes: UInt64, totalBytes: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return physicalTotalsLocked()
    }

    private func physicalTotalsLocked() -> (rxBytes: UInt64, txBytes: UInt64, totalBytes: UInt64) {
        var rx: UInt64 = 0
        var tx: UInt64 = 0
        for (name, st) in states {
            if InterfaceClassifier.classify(name).isCountedInPhysicalTotal {
                rx &+= st.dailyRx
                tx &+= st.dailyTx
            }
        }
        return (rx, tx, rx &+ tx)
    }

    /// Exports `NetGuardCore.TrafficSnapshot` records for all tracked interfaces.
    public func snapshots() -> [TrafficSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return states.map { (name, st) in
            let kind = InterfaceClassifier.classify(name)
            return TrafficSnapshot(
                interfaceName: name,
                rxBytes: st.dailyRx,
                txBytes: st.dailyTx,
                capturedAt: st.lastCapturedAt,
                monotonicSeconds: st.lastMonotonic,
                source: .interfaceCounter,
                freshness: st.freshness,
                isVirtual: !kind.isCountedInPhysicalTotal
            )
        }.sorted { $0.interfaceName < $1.interfaceName }
    }

    // MARK: - Private

    /// Shared calendar day key for the scope ledger and its persisted snapshots.
    public func dateKey(for date: Date) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// Uses the exact calendar that owns the ledger dates, including daylight-saving boundaries.
    public func secondsUntilLocalDayEnds(after date: Date) -> Double? {
        guard let day = calendar.dateInterval(of: .day, for: date) else { return nil }
        let remaining = day.end.timeIntervalSince(date)
        return remaining.isFinite && remaining > 0 ? remaining : nil
    }

    /// Calendar dates in the same local calendar as this ledger, oldest first and including today.
    public func recentDateKeys(endingAt date: Date, limitDays: Int) -> [String] {
        guard limitDays > 0 else { return [] }
        let end = calendar.startOfDay(for: date)
        return (0..<limitDays).reversed().compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: end).map { dateKey(for: $0) }
        }
    }

    private func rolloverIfNeededLocked(at date: Date) -> DailyTrafficArchive? {
        let newKey = dateKey(for: date)
        guard let existingKey = currentDateKey else {
            currentDateKey = newKey
            return nil
        }
        guard existingKey != newKey else { return nil }

        let currentSummaries = summariesLocked()
        let totals = physicalTotalsLocked()
        let archive = DailyTrafficArchive(
            dateKey: existingKey,
            perInterface: currentSummaries,
            physicalRxBytes: totals.rxBytes,
            physicalTxBytes: totals.txBytes
        )
        _archivedDays.append(archive)
        if _archivedDays.count > maxArchivedDays {
            _archivedDays.removeFirst(_archivedDays.count - maxArchivedDays)
        }

        // Reset daily accumulators and freshness while keeping raw counter baselines intact.
        for key in states.keys {
            states[key]?.dailyRx = 0
            states[key]?.dailyTx = 0
            states[key]?.gapCount = 0
            states[key]?.resetCount = 0
            states[key]?.wrapCount = 0
            states[key]?.freshness = .fresh
        }
        currentDateKey = newKey
        return archive
    }

    private func ingestSingleLocked(_ sample: RawInterfaceSample) {
        guard var prev = states[sample.interfaceName] else {
            // Cold start / hotplug: establish baseline with 0 delta (no fake uptime spike).
            states[sample.interfaceName] = InterfaceState(
                lastRawRx: sample.rawRxBytes,
                lastRawTx: sample.rawTxBytes,
                lastMonotonic: sample.monotonicSeconds,
                lastCapturedAt: sample.capturedAt
            )
            return
        }

        let hadPreviousSample = prev.presentInLatestBatch
        prev.presentInLatestBatch = true
        prev.hasLiveRate = false
        let elapsed = sample.monotonicSeconds - prev.lastMonotonic
        guard elapsed.isFinite, elapsed > 0 else {
            // Non-monotonic or duplicate timestamp: update baseline conservatively without spike.
            prev.lastRawRx = sample.rawRxBytes
            prev.lastRawTx = sample.rawTxBytes
            prev.lastMonotonic = sample.monotonicSeconds
            prev.lastCapturedAt = sample.capturedAt
            prev.rxRate = 0
            prev.txRate = 0
            prev.freshness = .stale
            states[sample.interfaceName] = prev
            return
        }

        let hasGap = elapsed > gapThresholdSeconds
        if hasGap {
            prev.gapCount += 1
        }

        let rxOutcome = computeDelta(
            previous: prev.lastRawRx,
            current: sample.rawRxBytes,
            elapsed: elapsed,
            is32Bit: sample.is32BitCounter
        )
        let txOutcome = computeDelta(
            previous: prev.lastRawTx,
            current: sample.rawTxBytes,
            elapsed: elapsed,
            is32Bit: sample.is32BitCounter
        )

        prev.dailyRx &+= rxOutcome.delta
        prev.dailyTx &+= txOutcome.delta
        prev.rxRate = Double(rxOutcome.delta) / elapsed
        prev.txRate = Double(txOutcome.delta) / elapsed
        prev.hasLiveRate = hadPreviousSample && !hasGap && !rxOutcome.wasReset && !txOutcome.wasReset
            && prev.rxRate.isFinite && prev.txRate.isFinite

        if rxOutcome.wasReset || txOutcome.wasReset {
            prev.resetCount += 1
        }
        if rxOutcome.wasWrap || txOutcome.wasWrap {
            prev.wrapCount += 1
        }

        // Keep daily freshness `.stale` for the remainder of the day whenever a sampling gap or counter reset occurred today
        // (until midnight rollover or resetAll() clears gapCount/resetCount), preventing missed sleep traffic from silently turning `.fresh`.
        prev.freshness = (prev.gapCount > 0 || prev.resetCount > 0) ? .stale : .fresh
        prev.lastRawRx = sample.rawRxBytes
        prev.lastRawTx = sample.rawTxBytes
        prev.lastMonotonic = sample.monotonicSeconds
        prev.lastCapturedAt = sample.capturedAt
        states[sample.interfaceName] = prev
    }

    private func computeDelta(
        previous: UInt64,
        current: UInt64,
        elapsed: Double,
        is32Bit: Bool
    ) -> (delta: UInt64, wasWrap: Bool, wasReset: Bool) {
        if current >= previous {
            return (current - previous, false, false)
        }

        // Counter decreased: check if plausible 32-bit wraparound vs interface reset/replug.
        if is32Bit && previous <= UInt64(UInt32.max) && current <= UInt64(UInt32.max) {
            let wrapDelta = (UInt64(UInt32.max) - previous) + 1 + current
            let maxPlausibleDelta = UInt64(max(elapsed, 1.0) * maxPlausibleBytesPerSec)
            if wrapDelta <= maxPlausibleDelta {
                return (wrapDelta, true, false)
            }
        }

        // Otherwise treat as counter reset (replug, sleep reset, driver reload): do not fabricate spike.
        return (0, false, true)
    }
}
