import AppMonitor
import DataStore
import Diagnostics
import Foundation
import NCHUCampusProvider
import NetGuardCore
import TrafficEngine
import XCTest

final class ObservabilityTests: XCTestCase {

    func testSQLiteTrafficStoreMigrationsCRUDCSVAndRetention() async throws {
        let store = try SQLiteTrafficStore(path: ":memory:")
        let version = try await store.schemaVersion()
        XCTAssertEqual(version, SQLiteTrafficStore.currentSchemaVersion)

        try await store.upsertDaily(DailyTrafficRow(dateKey: "2026-11-01", scope: "dormWired", rxBytes: 1_000, txBytes: 500))
        try await store.upsertDaily(DailyTrafficRow(dateKey: "2026-12-08", scope: "dormWired", rxBytes: 2_000, txBytes: 1_000))

        let rows = try await store.fetchRecentDays(limitDays: 7, scope: "dormWired")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].dateKey, "2026-12-08")
        XCTAssertEqual(rows[0].totalBytes, 3_000)

        let csv = try await store.exportDailyCSV(limitDays: 30)
        XCTAssertTrue(csv.contains("date,scope,rx_bytes,tx_bytes,total_bytes"))
        XCTAssertTrue(csv.contains("2026-12-08,dormWired,2000,1000,3000"))

        try await store.pruneOlderThan(cutoffDateKey: "2026-12-01")
        let afterPrune = try await store.fetchRecentDays(limitDays: 30)
        XCTAssertEqual(afterPrune.map(\.dateKey), ["2026-12-08"])

        try await store.deleteAllData()
        let afterDelete = try await store.fetchRecentDays(limitDays: 30)
        XCTAssertTrue(afterDelete.isEmpty)
    }

    func testMonotonicUpsertPreventsRestartZeroOverwrite() async throws {
        let store = try SQLiteTrafficStore(path: ":memory:")
        let existing = DailyTrafficRow(dateKey: "2026-12-08", scope: "dormWired", rxBytes: 1_500_000_000, txBytes: 250_000_000)
        try await store.upsertDailyMonotonic(existing)

        // Simulate app restart writing (0, 0) for the same day and scope
        let coldRestartZero = DailyTrafficRow(dateKey: "2026-12-08", scope: "dormWired", rxBytes: 0, txBytes: 0)
        try await store.upsertDailyMonotonic(coldRestartZero)

        let loaded = try await store.fetchDaily(dateKey: "2026-12-08", scope: "dormWired")
        XCTAssertEqual(loaded?.rxBytes, 1_500_000_000)
        XCTAssertEqual(loaded?.txBytes, 250_000_000)

        // Subsequent higher usage still advances cleanly
        let higher = DailyTrafficRow(dateKey: "2026-12-08", scope: "dormWired", rxBytes: 1_800_000_000, txBytes: 300_000_000)
        try await store.upsertDailyMonotonic(higher)
        let loadedHigher = try await store.fetchDaily(dateKey: "2026-12-08", scope: "dormWired")
        XCTAssertEqual(loadedHigher?.rxBytes, 1_800_000_000)
        XCTAssertEqual(loadedHigher?.txBytes, 300_000_000)
    }

    func testNCHUHTMLParserExactIPMatchAndBlocklist() {
        let sampleTop100HTML = """
        <table>
        <tr><td>12</td><td><nobr>男宿二村</nobr></td><td><nobr>140.120.1.10</nobr></td><td><nobr>5.50 GB</nobr></td><td><nobr>512 MB</nobr></td><td><nobr>6.00 GB</nobr></td></tr>
        <tr><td>13</td><td><nobr>男宿二村</nobr></td><td><nobr>140.120.1.1</nobr></td><td><nobr>1.00 GB</nobr></td><td><nobr>100 MB</nobr></td><td><nobr>1.10 GB</nobr></td></tr>
        </table>
        """

        // Must match exact IP 140.120.1.1 (rank 13) with binary 2^30 GiB (empirically verified on live NCHU Top 1000; NG-012)
        let parsed = NCHUHTMLParser.parseTop1000WithStatus(html: sampleTop100HTML, targetIP: "140.120.1.1")
        XCTAssertEqual(parsed.parsedRowCount, 2)
        XCTAssertEqual(parsed.matchedEntry?.rank, 13)
        XCTAssertEqual(parsed.matchedEntry?.rxBytes, 1_073_741_824)

        // Empirical binary unit consistency check (live NCHU row: 12.01 GB + 826.78 MB = 12.82 GB under 1024-based units)
        let dlLive = NCHUHTMLParser.parseByteUnit("12.01 GB") ?? 0
        let ulLive = NCHUHTMLParser.parseByteUnit("826.78 MB") ?? 0
        let sumGiB = Double(dlLive &+ ulLive) / Double(QuotaProfile.bytesPerBinaryGiB)
        XCTAssertEqual(sumGiB, 12.82, accuracy: 0.01)

        // P0-5: Malformed / layout-changed HTML reports 0 parsed rows (never treated as safe)
        let broken = NCHUHTMLParser.parseTop1000WithStatus(html: "<html><body>maintenance</body></html>", targetIP: "140.120.1.1")
        XCTAssertEqual(broken.parsedRowCount, 0)
        XCTAssertNil(broken.matchedEntry)

        // P1-13: Overflow byte string clamps safely without trapping
        XCTAssertEqual(NCHUHTMLParser.parseByteUnit("1e30 GB"), UInt64.max)

        // P0-3 & R2: Public blocklist with "Your IP" header + another host's red row must NOT flag self
        let headerPlusOtherRowHTML = """
        <html><body>
        <p>您的 IP: 140.120.1.1</p>
        <table>
          <tr><td>140.120.1.99</td><td><font color=red>P2P 違規鎖卡 6 小時</font></td></tr>
        </table>
        </body></html>
        """
        let notSelf = NCHUHTMLParser.parseBlocklist(html: headerPlusOtherRowHTML, targetIP: "140.120.1.1", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertFalse(notSelf.isBlocked)
        XCTAssertEqual(notSelf.freshness, .fresh)

        let matchedSelf = NCHUHTMLParser.parseBlocklist(html: headerPlusOtherRowHTML, targetIP: "140.120.1.99", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertTrue(matchedSelf.isBlocked)
        XCTAssertEqual(matchedSelf.reason, "P2P 違規鎖卡 6 小時")
        XCTAssertEqual(matchedSelf.freshness, .fresh)

        // N4: Quoted red attribute (<font size="2" color="red">) must also match
        let quotedHTML = #"<table><tr><td>140.120.1.55</td><td><font size="2" color="red">超流鎖卡</font></td></tr></table>"#
        let quotedMatch = NCHUHTMLParser.parseBlocklist(html: quotedHTML, targetIP: "140.120.1.55", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertTrue(quotedMatch.isBlocked)
        XCTAssertEqual(quotedMatch.reason, "超流鎖卡")

        let missingIP = NCHUHTMLParser.parseBlocklist(html: headerPlusOtherRowHTML, targetIP: nil, observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertEqual(missingIP.freshness, .unknown)

        // R1: Single-line / omitted-</tr> HTML must NOT attribute another IP's red font to self
        let singleLineHTML = #"<html><body>Your IP: 140.120.1.1 | 140.120.1.99 <font color="red">P2P 違規</font></body></html>"#
        let singleLineSelf = NCHUHTMLParser.parseBlocklist(html: singleLineHTML, targetIP: "140.120.1.1", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertFalse(singleLineSelf.isBlocked)
        XCTAssertEqual(singleLineSelf.freshness, .fresh)

        let singleLineOther = NCHUHTMLParser.parseBlocklist(html: singleLineHTML, targetIP: "140.120.1.99", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertTrue(singleLineOther.isBlocked)
        XCTAssertEqual(singleLineOther.reason, "P2P 違規")

        // M1: Support #ff0000, inline CSS style="color:red", and reason-before-IP single-line layouts
        let hexRedHTML = ##"<html><body>140.120.1.77 <font color="#ff0000">超流</font></body></html>"##
        let hexRes = NCHUHTMLParser.parseBlocklist(html: hexRedHTML, targetIP: "140.120.1.77", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertTrue(hexRes.isBlocked)
        XCTAssertEqual(hexRes.reason, "超流")

        let cssReasonBeforeIP = #"<html><body><span style="color: red;">惡意掃描</span> 140.120.1.88</body></html>"#
        let cssRes = NCHUHTMLParser.parseBlocklist(html: cssReasonBeforeIP, targetIP: "140.120.1.88", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertTrue(cssRes.isBlocked)
        XCTAssertEqual(cssRes.reason, "惡意掃描")

        // A3: IP-first single-line HTML where another IP's red text precedes targetIP must NOT falsely flag targetIP
        let ipFirstPrecedingRed = #"<html><body>140.120.1.1 <font color=red>他人鎖卡原因</font> | 140.120.1.99</body></html>"#
        let secondIPNotBlocked = NCHUHTMLParser.parseBlocklist(html: ipFirstPrecedingRed, targetIP: "140.120.1.99", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertFalse(secondIPNotBlocked.isBlocked)
        let firstIPBlocked = NCHUHTMLParser.parseBlocklist(html: ipFirstPrecedingRed, targetIP: "140.120.1.1", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertTrue(firstIPBlocked.isBlocked)
        XCTAssertEqual(firstIPBlocked.reason, "他人鎖卡原因")

        let emptyResp = NCHUHTMLParser.parseBlocklist(html: "   ", targetIP: "140.120.1.1", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertEqual(emptyResp.freshness, .unknown)

        // Fail-closed: arbitrary HTTP 200 error page or captive portal table without NCHU blocklist markers must be `.unknown`
        let genericErrorPage = "<html><body><h1>502 Bad Gateway</h1></body></html>"
        let genericErrRes = NCHUHTMLParser.parseBlocklist(html: genericErrorPage, targetIP: "140.120.1.1", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertFalse(genericErrRes.isBlocked)
        XCTAssertEqual(genericErrRes.freshness, .unknown)

        let captivePortalTable = "<html><body><table><tr><td>Welcome to Hotel Wi-Fi Login</td></tr></table></body></html>"
        let portalRes = NCHUHTMLParser.parseBlocklist(html: captivePortalTable, targetIP: "140.120.1.1", observedAt: Date(timeIntervalSince1970: 1_796_716_800))
        XCTAssertFalse(portalRes.isBlocked)
        XCTAssertEqual(portalRes.freshness, .unknown)
    }

    func testSQLiteAuditEventPersistenceRoundTrip() async throws {
        let store = try SQLiteTrafficStore(path: ":memory:")
        let t1 = Date(timeIntervalSince1970: 1_796_716_800)
        let t2 = Date(timeIntervalSince1970: 1_796_716_860)
        let t3 = Date(timeIntervalSince1970: 1_796_716_920)
        try await store.appendAuditEvent(
            EventRecord(id: "evt-1", timestamp: t1, category: .security, reason: "First check", outcome: .succeeded),
            keepLatest: 2
        )
        try await store.appendAuditEvent(
            EventRecord(id: "evt-2", timestamp: t2, category: .recovery, reason: "Rollback verified", outcome: .rolledBack, metadata: ["transactionID": "tx-42"]),
            keepLatest: 2
        )
        try await store.appendAuditEvent(
            EventRecord(id: "evt-3", timestamp: t3, category: .security, reason: "Third check", outcome: .succeeded),
            keepLatest: 2
        )
        let fetched = try await store.fetchRecentAuditEvents(limit: 10)
        // M3: Bounded retention keeps only latest 2 rows and preserves metadata
        XCTAssertEqual(fetched.count, 2)
        XCTAssertEqual(fetched[0].id, "evt-3")
        XCTAssertEqual(fetched[1].id, "evt-2")
        XCTAssertEqual(fetched[1].outcome, .rolledBack)
        XCTAssertEqual(fetched[1].metadata["transactionID"], "tx-42")
    }

    func testFetchRecentDaysLimitsByDistinctDatesNotRowCount() async throws {
        let store = try SQLiteTrafficStore(path: ":memory:")
        // 2 distinct dates with 2 scopes each = 4 rows total
        try await store.upsertDailyMonotonic(DailyTrafficRow(dateKey: "2026-12-07", scope: "dormWired", rxBytes: 100, txBytes: 50))
        try await store.upsertDailyMonotonic(DailyTrafficRow(dateKey: "2026-12-07", scope: "campusWifi", rxBytes: 200, txBytes: 50))
        try await store.upsertDailyMonotonic(DailyTrafficRow(dateKey: "2026-12-08", scope: "dormWired", rxBytes: 300, txBytes: 50))
        try await store.upsertDailyMonotonic(DailyTrafficRow(dateKey: "2026-12-08", scope: "campusWifi", rxBytes: 400, txBytes: 50))

        // Requesting 2 days must return all 4 rows across both distinct dates (not just 2 rows)
        let rows = try await store.fetchRecentDays(limitDays: 2)
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(Set(rows.map(\.dateKey)), ["2026-12-07", "2026-12-08"])
    }

    func testNCHUCampusProviderRateLimitingAndCacheTTL() async {
        let provider = NCHUCampusProvider(minIntervalSeconds: 60, cacheTTLSeconds: 300)
        let t0 = Date(timeIntervalSince1970: 1_796_716_800)

        let initialFreshness = await provider.freshness(at: t0)
        XCTAssertEqual(initialFreshness, .unknown)

        await provider.recordObservation(
            ProviderUsageObservation(rxBytes: 1000, txBytes: 500, observedAt: t0, freshness: .fresh),
            targetIP: "140.120.1.10",
            dateKey: "2026-12-08",
            fetchedAt: t0
        )
        let canFetchSoon = await provider.canFetch(at: t0.addingTimeInterval(30))
        XCTAssertFalse(canFetchSoon)
        let freshAt100 = await provider.freshness(at: t0.addingTimeInterval(100))
        XCTAssertEqual(freshAt100, .fresh)
        let staleAt400 = await provider.freshness(at: t0.addingTimeInterval(400))
        XCTAssertEqual(staleAt400, .stale)

        // N3: Within 60s rate-limit window, a DIFFERENT IP must receive `.unknown`, NOT old IP's cached bytes!
        let diffIP = await provider.fetchTop1000(targetIP: "140.120.1.20", now: t0.addingTimeInterval(15))
        XCTAssertEqual(diffIP.observation.freshness, .unknown)
        XCTAssertEqual(diffIP.observation.rxBytes, 0)

        // Bug #14: Within 60s rate-limit window, fetchBlocklist must NOT return IP A's blocked status for IP B!
        let blockedA = NCHUBlockStatus(isBlocked: true, reason: "P2P", observedAt: t0, freshness: .fresh)
        await provider.recordBlocklistForTesting(blockedA, targetIP: "140.120.1.10", fetchedAt: t0)
        let sameIPBlock = await provider.fetchBlocklist(targetIP: "140.120.1.10", now: t0.addingTimeInterval(10))
        XCTAssertTrue(sameIPBlock.isBlocked)
        XCTAssertEqual(sameIPBlock.freshness, .fresh)

        let diffIPBlock = await provider.fetchBlocklist(targetIP: "140.120.1.20", now: t0.addingTimeInterval(15))
        XCTAssertFalse(diffIPBlock.isBlocked)
        XCTAssertEqual(diffIPBlock.freshness, .unknown)
    }

    func testAppTrafficAggregatorComputesUnattributedBucket() {
        let csv = """
        process,bytes_in,bytes_out
        Google Chrome Helper.123,600000,100000
        Google Chrome.100,400000,50000
        git.555,200000,50000
        """
        let summary = AppTrafficAggregator.aggregate(nettopCSV: csv, physicalTotalBytes: 2_000_000)
        XCTAssertEqual(summary.topApps.first?.appName, "Google Chrome")
        XCTAssertEqual(summary.topApps.first?.totalBytes, 1_150_000)
        XCTAssertEqual(summary.attributedTotalBytes, 1_400_000)
        XCTAssertEqual(summary.unattributedBytes, 600_000)

        // R3: When physicalTotalBytes is nil (lifetime nettop -L 1), unattributedBytes must be nil
        let lifetimeSummary = AppTrafficAggregator.aggregate(nettopCSV: csv, physicalTotalBytes: nil)
        XCTAssertEqual(lifetimeSummary.attributedTotalBytes, 1_400_000)
        XCTAssertNil(lifetimeSummary.unattributedBytes)
    }

    func testDiagnosticsEngineFlagsIssuesAndRedactsSensitiveData() {
        let net = NetworkSnapshot(
            capturedAt: Date(timeIntervalSince1970: 1_796_716_800),
            primaryInterface: "en5",
            interfaces: [],
            defaultGatewayIPv4: "140.120.1.254",
            dnsServers: [],
            hasActiveVPN: true,
            reachability: .reachable
        )
        let report = DiagnosticsEngine.evaluate(network: net, safeModeActive: true, providerFreshness: .unknown)
        let codes = Set(report.issues.map(\.code))
        XCTAssertTrue(codes.contains("DIAG-SAFE-MODE"))
        XCTAssertTrue(codes.contains("DIAG-NO-DNS"))
        XCTAssertTrue(codes.contains("DIAG-VPN-ACTIVE"))
        XCTAssertTrue(codes.contains("DIAG-PROVIDER-FRESHNESS"))

        let redacted = DiagnosticsEngine.redactSensitiveText("User /Users/alice/app on 140.120.251.121 failed")
        XCTAssertEqual(redacted, "User /Users/<REDACTED>/app on <REDACTED_IP> failed")

        // Bug #12: Redact IPv6 addresses while preserving ISO8601 HH:MM:SS timestamps intact
        let ipv6AndTime = DiagnosticsEngine.redactSensitiveText("at 2026-12-15T16:07:19Z from 2001:288:5400::42 and fe80::1")
        XCTAssertEqual(ipv6AndTime, "at 2026-12-15T16:07:19Z from <REDACTED_IPV6> and <REDACTED_IPV6>")
    }
}
