import DataStore
import Foundation
import NetGuardCore
import TrafficEngine

/// App-binary fixture path. This runs before AppKit, NetGuardViewModel, host probes, UserDefaults,
/// SQLite or notification services are created. Every input below is synthetic.
enum NativeFixtureSmoke {
    static let successLine = "NETGUARD_PACKAGED_FIXTURES_OK checks=7"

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

        let alert = QuotaNotificationPlanner.candidates(
            dayKey: day, profile: .nchuDormWiredBaseline,
            used: .init(rx: 6_800_000_000), freshness: .fresh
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
        return true
    }
}
