import DataStore
import Foundation
import NetGuardCore
import PredictionEngine
import TrafficEngine

/// App-binary fixture path. This runs before AppKit, NetGuardViewModel, host probes, UserDefaults,
/// SQLite or notification services are created. Every input below is synthetic.
enum NativeFixtureSmoke {
    static let successLine = "NETGUARD_PACKAGED_FIXTURES_OK checks=10"

    static func run() -> Bool {
        var scopes = InterfaceScopeAttribution()
        let initial = scopes.beginProbe()
        guard scopes.publish(["en0": .campusWifi, "en5": .dormWired], for: initial) else { return false }
        _ = scopes.stableInterfaces(in: ["en0", "en5"])
        scopes.invalidate(interface: "en0")
        guard !scopes.publish(["en0": .campusWifi], for: initial),
              scopes.stableInterfaces(in: ["en0", "en5"]) == ["en5"] else { return false }

        var wifi = WiFiLinkEvidence()
        guard wifi.bind(before: "fixture-a", after: "fixture-a", at: 10),
              !wifi.renew(matching: "fixture-b", at: 11, maxAge: 25),
              !wifi.isCurrent(at: 40, maxAge: 25) else { return false }

        let previousDay = "2026-12-16"
        let day = "2026-12-17"
        var boundary = CounterDayBoundary()
        _ = boundary.interfacesCrossingDay(endingOn: previousDay, sampledInterfaces: ["en0"])
        _ = boundary.interfacesCrossingDay(endingOn: day, sampledInterfaces: [])
        guard boundary.interfacesCrossingDay(endingOn: day, sampledInterfaces: ["en0", "en5"]) == ["en0"] else { return false }

        var ledger = ScopedDailyLedger()
        ledger.startDay(previousDay)
        ledger.record(scope: "dormWired", bytes: .init(rx: 9))
        ledger.startDay(day)
        ledger.restore(dateKey: previousDay, base: ["dormWired": .init(rx: 100)])
        guard ledger.totals.isEmpty,
              ledger.pendingWrites.first?.dateKey == previousDay,
              ledger.pendingWrites.first?.totals["dormWired"]?.rx == 109 else { return false }

        let gib = Double(QuotaProfile.bytesPerBinaryGiB)
        let alert = QuotaNotificationPlanner.candidates(
            dayKey: day, profile: .nchuDormWiredBaseline,
            used: .init(rx: UInt64(6.8 * gib)), freshness: .fresh
        )
        guard alert.count == 1, alert.first?.percent == 95,
              alert.first?.isNew(after: 95) == false else { return false }

        var quit = LedgerTerminationGate()
        guard let ticket = quit.begin(), quit.begin() == nil, quit.finish(ticket), !quit.finish(ticket) else { return false }
        let date = Date(timeIntervalSince1970: 1_798_761_600) // 2027-01-01 00:00 UTC
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let keys = InterfaceCounterTracker(calendar: calendar).recentDateKeys(endingAt: date, limitDays: 3)
        let history = DailyTrafficHistory(dateKeys: keys, rows: [
            .init(dateKey: "2026-12-30", scope: "dormWired", rxBytes: 42, txBytes: 5),
            .init(dateKey: "2026-12-31", scope: CounterDayBoundary.unassignedScope, rxBytes: 9, txBytes: 0),
            .init(dateKey: "2027-01-01", scope: "campusWifi", rxBytes: 0, txBytes: 0)
        ])
        guard history.dateKeys == ["2026-12-30", "2026-12-31", "2027-01-01"],
              history.missingDayCount == 1,
              history.recordedDays.map(\.dateKey) == ["2026-12-30", "2027-01-01"],
              history.recordedDays.map(\.totalBytes) == [47, 0] else { return false }
        let liveTracker = InterfaceCounterTracker(calendar: calendar)
        func sample(_ uptime: Double) -> RawInterfaceSample {
            .init(interfaceName: "en0", rawRxBytes: 100, rawTxBytes: 100,
                  capturedAt: date.addingTimeInterval(uptime), monotonicSeconds: uptime)
        }
        var trend = LiveRateTrend()
        liveTracker.ingest([sample(1)])
        guard liveTracker.liveRates().physical == nil else { return false }
        liveTracker.ingest([sample(2)])
        let idle = LiveTransferRate(rxBytesPerSecond: 0, txBytesPerSecond: 0)
        guard liveTracker.liveRates().physical == idle else { return false }
        trend.record(liveTracker.liveRates().physical, uptime: 2)
        liveTracker.ingest([], at: date.addingTimeInterval(4))
        guard liveTracker.liveRates().physical == nil else { return false }
        trend.record(liveTracker.liveRates().physical, uptime: 4)
        liveTracker.ingest([sample(6)])
        guard liveTracker.liveRates().physical == nil else { return false }
        liveTracker.ingest([sample(8)])
        trend.record(liveTracker.liveRates().physical, uptime: 8)
        guard trend.recordedPoints.map(\.secondsFromLatest) == [-6, 0],
              trend.recordedPoints.map(\.rate) == [idle, idle],
              trend.recordedPoints.first?.segment != trend.recordedPoints.last?.segment,
              trend.recentRates(limit: 3) == [idle, nil, idle] else { return false }
        let beforeMidnight = date.addingTimeInterval(-60)
        let countdownCalendar = InterfaceCounterTracker(calendar: calendar)
        guard let horizon = countdownCalendar.secondsUntilLocalDayEnds(after: beforeMidnight) else { return false }
        var measuredHistory = MeasuredThroughputHistory()
        for offset in -11...0 {
            measuredHistory.record(1_000_000, at: beforeMidnight.addingTimeInterval(Double(offset)))
        }
        let estimated = TrafficPredictor.forecastTimeToQuota(
            remainingBytes: 600_000_000, samples: measuredHistory.samples, secondsUntilLocalDayEnds: horizon
        )
        let waiting = TrafficPredictor.detectSpikeAnomaly(currentBytesPerSecond: nil, baselineSamples: measuredHistory.samples)
        let measured = TrafficPredictor.detectSpikeAnomaly(currentBytesPerSecond: 1_000_000, baselineSamples: measuredHistory.samples)
        guard estimated.limit == .localDayEndsFirst, estimated.estimatedSecondsToQuota == nil,
              waiting.assessment == .insufficientData, measured.assessment == .noSpike else { return false }
        var saveSchedule = LedgerCheckpointSchedule()
        guard saveSchedule.begin(at: 100), !saveSchedule.begin(at: 100, immediate: true) else { return false }
        saveSchedule.finish(at: 101, outcome: .failed)
        guard !saveSchedule.isDue(at: 105), saveSchedule.begin(at: 106) else { return false }
        saveSchedule.finish(at: 107, outcome: .saved)
        guard !saveSchedule.isDue(at: 166), saveSchedule.isDue(at: 167) else { return false }
        return true
    }
}
