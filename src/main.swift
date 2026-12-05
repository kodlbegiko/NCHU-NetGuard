#if SWIFT_PACKAGE
import NetGuardCore
#endif
import Cocoa
import Foundation
import WebKit
import SwiftUI
import IOKit
import SystemConfiguration
import Network
import CoreWLAN
import CoreLocation
import CryptoKit
import UserNotifications
import UniformTypeIdentifiers
import Darwin

// MARK: - 歷史紀錄模型與管理器
struct DayTrafficRecord {
    var total: Double
    var dl: Double?
    var ul: Double?
}

// Main-thread manager; cached history avoids a database query per UI tick.
class TrafficHistoryManager {
    static let shared = TrafficHistoryManager()
    private var store: HistoryStore?
    private var cache: [String: DayTrafficRecord] = [:]
    private var initialized = false
    private(set) var healthy = true

    private func initialize() {
        guard !initialized else { return }
        initialized = true
        do {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let directory = home.appendingPathComponent("Library/Application Support/NCHU-NetGuard", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let database = try HistoryStore(url: directory.appendingPathComponent("history.sqlite"))
            let legacy = home.appendingPathComponent(".nchu_traffic_history.json")
            // Keep legacy source intact. Import cannot overwrite newer SQLite rows.
            do {
                if let data = try HistoryFileAccess.read(legacy, limit: 4 * 1024 * 1024) {
                    try database.importLegacy(data)
                }
            } catch { healthy = false }
            store = database
            try refreshCache()
        } catch {
            healthy = false
        }
    }

    private func refreshCache() throws {
        guard let store else { throw HistoryStoreError.database("unavailable") }
        cache = Dictionary(uniqueKeysWithValues: try store.recent(limit: 366).map {
            ($0.day, DayTrafficRecord(total: Double($0.total), dl: $0.download.map(Double.init),
                                      ul: $0.upload.map(Double.init)))
        })
    }

    func loadHistory() -> [String: DayTrafficRecord] {
        initialize()
        return cache
    }

    func analyticsRecords(scope: NetworkScope? = nil) throws -> [HistoryDay] {
        initialize()
        guard let store else { throw HistoryStoreError.database("unavailable") }
        return try store.recent(limit: 366, scope: scope)
    }

    @discardableResult
    func recordDay(date: String, dl: Double, ul: Double, preserveExisting: Bool = false, scopes: [NetworkScope: HistoryDay]? = nil) -> Bool {
        initialize()
        guard let store else { healthy = false; return false }
        guard dl.isFinite, ul.isFinite, dl >= 0, ul >= 0,
              dl.rounded(.towardZero) == dl, ul.rounded(.towardZero) == ul,
              dl + ul <= 9_007_199_254_740_991 else { healthy = false; return false }
        do {
            let record = try HistoryDay(day: date, total: UInt64(dl + ul),
                                        download: UInt64(dl), upload: UInt64(ul))
            if let scopes {
                try store.recordScoped(ScopedHistoryDay(aggregate: record, scopes: scopes), preserveExisting: preserveExisting)
            } else if preserveExisting { try store.insertIfAbsent(record) }
            else { try store.upsert(record) }
            try refreshCache()
            return true
        } catch {
            healthy = false
            return false
        }
    }
}

// MARK: - HTTPS 憑證處理器 (支援校園內網伺服器安全存取)
// Use URLSession's default certificate and hostname validation.

    // MARK: - JavaScript 訊息處理器
class ScriptHandler: NSObject, WKScriptMessageHandler {
    weak var app: RealtimeTrafficApp?
    init(app: RealtimeTrafficApp) { self.app = app }
    
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.isFileURL == true,
              message.frameInfo.request.url?.standardizedFileURL == Bundle.main.url(forResource: "popover", withExtension: "html")?.standardizedFileURL,
              let action = message.body as? String else { return }
        DispatchQueue.main.async { [weak self] in
            switch action {
            case "toggleFocusMode":
                self?.app?.toggleFocusMode()
            case "refresh":
                self?.app?.manualRefresh()
            case "openTop100":
                self?.app?.openTop100()
            case "openIPMS":
                self?.app?.openIPMS()
            case "showMenu":
                self?.app?.showContextMenu()
            case "toggleLidGuard":
                self?.app?.handleToggleLidGuard()
            case "toggleIdleGuard":
                self?.app?.handleToggleIdleGuard()
            case "toggleWifiFailover":
                self?.app?.handleToggleWifiFailover()
            case "switchToWifi":
                self?.app?.handleManualSwitchToWifi()
            case "restoreWired":
                self?.app?.handleRestoreWired()
            case "panicFreeze":
                self?.app?.handlePanicFreeze()
            case "toggleSplitRouting":
                self?.app?.handleToggleSplitRouting()
            case "toggleMidnightSchedule":
                self?.app?.handleToggleMidnightSchedule()
            case "toggleP2PShield":
                self?.app?.handleToggleP2PShield()
            case "killP2PApp":
                self?.app?.handleKillP2PApp()
            case "checkBlocklistNow":
                self?.app?.handleCheckBlocklistNow()
            case "openIpBlock":
                self?.app?.openIpBlock()
            case "toggleSpeedAutoSwitch":
                self?.app?.handleToggleSpeedAutoSwitch()
            case "runSpeedRaceNow":
                self?.app?.handleRunSpeedRaceNow()
            default:
                break
            }
        }
    }
}

// Explicit local QA session only. No network identity, names, addresses, or
// command lines are exported. The private live heartbeat includes PID so the
// observer can bind it to the selected process; archived samples remove it.
private final class QAHealthReporter {
    private let directory: URL
    private let directoryDevice: dev_t
    private let directoryInode: ino_t
    private let destination: URL
    private var expected: Data?
    private var lastPublish: TimeInterval?
    private var lastTick: TimeInterval?
    private var tickCount: UInt64 = 0
    private var sampleCount: UInt64 = 0
    private var measuredCount: UInt64 = 0
    private var saveCount: UInt64 = 0
    private var lastSave: TimeInterval?
    private var maxTickGap: TimeInterval = 0
    private var maxTickDuration: TimeInterval = 0
    private var maxSampleAge: TimeInterval = 0
    private var maxSaveGap: TimeInterval = 0
    private var safetyHoldTicks: UInt64 = 0
    private var visibleTicks: UInt64 = 0
    private var busySince: [String: TimeInterval] = [:]
    private var maxBusy: [String: TimeInterval] = [:]
    private var disabled = false

    static func requested() -> QAHealthReporter? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--netguard-qa-health-dir"),
              args.indices.contains(index + 1),
              args[index + 1].hasPrefix("/") else { return nil }
        return QAHealthReporter(directory: URL(fileURLWithPath: args[index + 1], isDirectory: true))
    }

    private init?(directory: URL) {
        var info = stat()
        guard directory.lastPathComponent == "health",
              directory.deletingLastPathComponent().lastPathComponent.hasPrefix("unattended-"),
              lstat(directory.path, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { return nil }
        self.directory = directory
        directoryDevice = info.st_dev
        directoryInode = info.st_ino
        destination = directory.appendingPathComponent("heartbeat.json")
        // Never adopt an existing heartbeat, including a dangling alias.
        var existing = stat()
        guard lstat(destination.path, &existing) != 0, errno == ENOENT else { return nil }
    }

    // A dedicated pre-AppKit entrypoint exercises the real writer with
    // synthetic values only, in the test runner's private temporary folder.
    static func fixture() -> Int32 {
        guard let reporter = requested() else { return 2 }
        func emit(_ value: UInt64, blocked: Bool = false) {
            reporter.sampled(measured: true)
            reporter.saved()
            let now = ProcessInfo.processInfo.systemUptime
            reporter.lastPublish = nil
            reporter.tick(start: now, sampleUptime: now, day: "2026-11-28",
                          received: value, sent: 20, sleeping: false, clockHeld: false,
                          persistenceBlocked: blocked, accountingOverflow: false, historyHealthy: true,
                          routeBusy: false, appsBusy: false, pingBusy: false, providerBusy: false, dnsBusy: false, uiVisible: false)
        }
        emit(100)
        guard let first = reporter.expected, !reporter.disabled else { return 1 }
        emit(110)
        guard let second = reporter.expected, second != first, !reporter.disabled else { return 1 }
        // The consumer must reject a recovered safety hold, even when the
        // current persistence flag is healthy. Never exercise live storage.
        emit(120, blocked: true)
        emit(130)
        guard let fourth = reporter.expected, fourth != second, !reporter.disabled else { return 1 }
        print("NETGUARD_HEARTBEAT_FIXTURE_OK")
        return 0
    }

    func sampled(measured: Bool) {
        sampleCount &+= 1
        if measured { measuredCount &+= 1 }
    }

    func saved() {
        saveCount &+= 1
        let uptime = ProcessInfo.processInfo.systemUptime
        if let lastSave { maxSaveGap = max(maxSaveGap, uptime - lastSave) }
        lastSave = uptime
    }

    func tick(start: TimeInterval, sampleUptime: TimeInterval?, day: String,
              received: UInt64, sent: UInt64, sleeping: Bool, clockHeld: Bool,
              persistenceBlocked: Bool, accountingOverflow: Bool, historyHealthy: Bool,
              routeBusy: Bool, appsBusy: Bool, pingBusy: Bool,
              providerBusy: Bool, dnsBusy: Bool, uiVisible: Bool) {
        guard !disabled else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        tickCount &+= 1
        if uiVisible { visibleTicks &+= 1 }
        if let lastTick { maxTickGap = max(maxTickGap, start - lastTick) }
        lastTick = start
        maxTickDuration = max(maxTickDuration, uptime - start)
        if let sampleUptime { maxSampleAge = max(maxSampleAge, uptime - sampleUptime) }
        if let lastSave { maxSaveGap = max(maxSaveGap, uptime - lastSave) }
        if sleeping || clockHeld || persistenceBlocked || accountingOverflow || !historyHealthy {
            safetyHoldTicks &+= 1
        }
        var ages: [String: Double] = [:]
        for (name, busy) in [("route", routeBusy), ("apps", appsBusy), ("ping", pingBusy),
                             ("provider", providerBusy), ("dns", dnsBusy)] {
            if busy {
                if busySince[name] == nil { busySince[name] = uptime }
                ages[name] = uptime - (busySince[name] ?? uptime)
            } else {
                if let since = busySince[name] {
                    maxBusy[name] = max(maxBusy[name] ?? 0, uptime - since)
                }
                busySince[name] = nil
                ages[name] = 0
            }
            maxBusy[name] = max(maxBusy[name] ?? 0, ages[name] ?? 0)
        }
        guard lastPublish.map({ uptime - $0 >= 5 }) ?? true else { return }
        var info = stat()
        guard lstat(directory.path, &info) == 0,
              info.st_dev == directoryDevice, info.st_ino == directoryInode,
              info.st_uid == geteuid(), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_mode & 0o077 == 0 else { disabled = true; return }
        let payload: [String: Any] = [
            "schema_version": 1, "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "wall_seconds": Date().timeIntervalSince1970,
            "tick_count": tickCount, "sample_cycles": sampleCount, "measured_cycles": measuredCount,
            "save_successes": saveCount, "max_tick_gap_seconds": maxTickGap,
            "max_tick_duration_seconds": maxTickDuration,
            "max_sample_age_seconds": maxSampleAge, "max_save_gap_seconds": maxSaveGap,
            "safety_hold_ticks": safetyHoldTicks, "max_busy_seconds": maxBusy,
            "visible_ticks": visibleTicks, "ui_visible": uiVisible,
            "sample_age_seconds": sampleUptime.map { NSNumber(value: uptime - $0) } as Any? ?? NSNull(),
            "save_age_seconds": lastSave.map { NSNumber(value: uptime - $0) } as Any? ?? NSNull(),
            "day": day, "received": received, "sent": sent,
            "sleeping": sleeping, "clock_held": clockHeld,
            "persistence_blocked": persistenceBlocked, "accounting_overflow": accountingOverflow,
            "history_healthy": historyHealthy, "busy_seconds": ages
        ]
        do {
            let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            try HistoryFileAccess.replaceIfUnchanged(destination, expected: expected, data: bytes, limit: 16_384)
            expected = bytes
            lastPublish = uptime
        } catch {
            // No retry storm or alternative path; the observer detects stale data.
            disabled = true
        }
    }
}

// MARK: - 主應用程式
class RealtimeTrafficApp: NSObject, NSApplicationDelegate, WKNavigationDelegate, CLLocationManagerDelegate, CWEventDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    let networkProfiles = NetworkProfilesModel()
    private let onboardingPreference = "NetGuard.networkOnboardingDismissed"
    private var onboardingWindow: NSWindowController?
    private var wifiLocationManager: CLLocationManager?
    private let wifiNameQueue = DispatchQueue(label: "NetGuard.wifi-name", qos: .utility)
    private var wifiReadToken = UUID()
    private var wifiReadBusy = false
    private var wifiReadUptime: TimeInterval?
    private var wifiEvidenceID: String?
    private var profileSession: ManualScopeSelection?
    private var profileSessionAlias: String?
    private var profileSessionFingerprint: String?
    private var profileCandidate: ManualScopeSelection?
    private var profileReadInterface: String?
    private var profileRestoreInvalid = false
    private let profileLedgerDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/NCHU-NetGuard/profile-traffic", isDirectory: true)
    private var profileLedger: ProfileTrafficLedger?
    private var priorForecastHistory: (key: String, days: [ProfileTrafficDay])?
    private var profileAttribution = ProfileTrafficAttribution()
    private var wiredProfileAttribution: [String: ProfileTrafficAttribution] = [:]
    private var wiredProfileEvidence: [String: WiredProfileEvidence] = [:]
    private lazy var wiredProfileStore = SCDynamicStoreCreate(nil, "NetGuard wired profiles" as CFString, nil, nil)

    private struct WiredProfileEvidence: Equatable {
        let id: String
        let addresses: Set<String>

        func matches(_ sample: ScopedInterfaceSample) -> Bool {
            let fields = sample.identity.split(separator: "|", maxSplits: 1)
            guard fields.count == 2, fields[0] == kSCNetworkInterfaceTypeEthernet as String else { return false }
            let ipv4 = Set(fields[1].split(separator: ",").filter { !$0.contains(":") }.map(String.init))
            return ipv4 == addresses
        }
    }

    private func readWiredProfileEvidence() -> [String: WiredProfileEvidence] {
        guard let wiredProfileStore,
              let services = SCDynamicStoreCopyMultiple(wiredProfileStore, nil,
                  ["State:/Network/Service/[^/]+/IPv4"] as CFArray) as? [String: [String: Any]]
        else { return [:] }
        var result: [String: WiredProfileEvidence] = [:]
        var seen: Set<String> = []
        var ambiguous: Set<String> = []
        for service in services.values {
            guard let name = service["InterfaceName"] as? String, name.hasPrefix("en") else { continue }
            if !seen.insert(name).inserted { ambiguous.insert(name) }
            guard service["ConfirmedInterfaceName"] as? String == name,
                  let router = service["Router"] as? String,
                  service["ARPResolvedIPAddress"] as? String == router,
                  let hardware = (service["ARPResolvedHardwareAddress"] as? String)?.lowercased(),
                  hardware.range(of: "^[0-9a-f]{2}(:[0-9a-f]{2}){5}$", options: .regularExpression) != nil,
                  hardware != "00:00:00:00:00:00",
                  let first = UInt8(hardware.prefix(2), radix: 16), first & 1 == 0,
                  let addresses = service["Addresses"] as? [String], !addresses.isEmpty else { continue }
            var address = in_addr()
            guard inet_pton(AF_INET, router, &address) == 1, address.s_addr != 0 else { continue }
            let id = SHA256.hash(data: Data(("ethernet|" + router + "|" + hardware).utf8))
                .map { String(format: "%02x", $0) }.joined()
            result[name] = WiredProfileEvidence(id: id, addresses: Set(addresses))
        }
        for name in ambiguous { result.removeValue(forKey: name) }
        return result
    }

    private var observesWiFiChanges = false
    private var initialRouteDiscoveryCompleted = false

    private struct WiFiAssociation: Equatable {
        let ssid: String?
        let id: String?

        init(interface: String) {
            let wifi = CWWiFiClient.shared().interface(withName: interface)
            let name = wifi?.ssid().flatMap { SavedNetworkProfile.validName($0) ? $0 : nil }
            ssid = name
            if let name, let bssid = wifi?.bssid()?.lowercased(),
               bssid.range(of: "^[0-9a-f]{2}(:[0-9a-f]{2}){5}$", options: .regularExpression) != nil,
               bssid != "00:00:00:00:00:00", bssid != "ff:ff:ff:ff:ff:ff" {
                id = SHA256.hash(data: Data((name + "\u{0}" + bssid).utf8))
                    .map { String(format: "%02x", $0) }.joined()
            } else {
                id = nil
            }
        }
    }

    private func configureNetworkProfiles() {
        let defaults = UserDefaults.standard
        networkProfiles.onboardingConnection = nil
        networkProfiles.enabled = defaults.bool(forKey: "NetGuard.wifiNameEnabled")
        if let data = defaults.data(forKey: "NetGuard.networkProfiles") {
            if let rows = SavedNetworkProfile.restore(data) { networkProfiles.saved = rows }
            else { profileRestoreInvalid = true; networkProfiles.message = "設定檔無法驗證；不自動覆寫" }
        }
        networkProfiles.setEnabled = { [weak self] value in self?.setWiFiNamesEnabled(value) }
        networkProfiles.requestPermission = { [weak self] in self?.requestWiFiNamePermission() }
        networkProfiles.save = { [weak self] token, name, scope, remember, applyScope in
            self?.saveNetworkProfile(token: token, name: name, scope: scope, remember: remember, applyScope: applyScope) ?? false
        }
        networkProfiles.editSaved = { [weak self] profile, name, scope in
            self?.editSavedNetworkProfile(profile, name: name, scope: scope) ?? false
        }
        networkProfiles.linkAssociation = { [weak self] token, profileID in
            self?.linkNetworkAssociation(token: token, profileID: profileID) ?? false
        }
        networkProfiles.forget = { [weak self] id in self?.forgetNetworkProfile(id) ?? false }
        networkProfiles.saveBudget = { [weak self] id, budget in self?.saveProfileBudget(id, budget: budget) ?? false }
        networkProfiles.readHistory = { [weak self] id, month in
            guard let self else { return nil }
            return try ProfileTrafficLedger(directory: self.profileLedgerDirectory, month: month).reading(profileID: id)
        }
        networkProfiles.exportHistoryBackup = { [weak self] id in self?.exportProfileHistoryBackup(id) }
        networkProfiles.restoreHistoryBackup = { [weak self] in self?.restoreProfileHistoryBackup() }
        openProfileLedger()
        if networkProfiles.enabled {
            let manager = CLLocationManager()
            wifiLocationManager = manager
            manager.delegate = self
            // Never prompt at launch; read only if already authorized.
        }
    }

    private func invalidateNetworkProfileContext() {
        profileAttribution.reset()
        wiredProfileAttribution.removeAll()
        wiredProfileEvidence.removeAll()
        wifiReadToken = UUID()
        wifiReadBusy = false
        wifiReadUptime = nil
        wifiEvidenceID = nil
        profileReadInterface = nil
        profileCandidate = nil
        profileSession = nil
        profileSessionAlias = nil
        profileSessionFingerprint = nil
        networkProfiles.ssid = nil
        networkProfiles.isEthernet = false
        networkProfiles.alias = nil
        networkProfiles.suggested = nil
        networkProfiles.matchedProfileID = nil
        networkProfiles.canEdit = false
        networkProfiles.canRemember = false
        networkProfiles.contextID = UUID()
    }

    private func setWiFiNamesEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "NetGuard.wifiNameEnabled")
        networkProfiles.enabled = enabled
        invalidateNetworkProfileContext()
        if enabled { requestWiFiNamePermission() }
        else {
            networkProfiles.wifiPermissionBlocked = false
            wifiLocationManager?.delegate = nil
            wifiLocationManager = nil
            clearCampusWiFiSelection()
            stopWiFiChangeObservation()
            networkProfiles.message = "Wi-Fi 名稱辨識已關閉；可手動命名本次連線"
        }
        syncNetworkProfileContext()
        updateStatusBar()
        updateQuickPanel()
    }

    private func requestWiFiNamePermission() {
        guard networkProfiles.enabled else { return }
        if wifiLocationManager == nil {
            let manager = CLLocationManager()
            wifiLocationManager = manager
            manager.delegate = self
        }
        guard let manager = wifiLocationManager else { return }
        syncWiFiPermissionState(manager)
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways:
            startWiFiChangeObservation()
            refreshWiFiName(force: true)
        default: networkProfiles.message = "請在系統設定 → 隱私權與安全性 → 定位服務授權 NetGuard"
        }
    }

    private func syncWiFiPermissionState(_ manager: CLLocationManager) {
        let blocked = manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted
        if networkProfiles.wifiPermissionBlocked != blocked { networkProfiles.wifiPermissionBlocked = blocked }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard networkProfiles.enabled else { return }
        syncWiFiPermissionState(manager)
        switch manager.authorizationStatus {
        case .authorizedAlways:
            startWiFiChangeObservation()
            refreshWiFiName(force: true)
        default:
            stopWiFiChangeObservation()
            invalidateNetworkProfileContext()
            networkProfiles.message = "Wi-Fi 名稱尚未授權；流量監控不受影響"
            syncNetworkProfileContext()
            if statusItem != nil { updateStatusBar() }
        }
    }

    private func startWiFiChangeObservation() {
        guard !observesWiFiChanges else { return }
        let wifi = CWWiFiClient.shared()
        wifi.delegate = self
        do {
            try wifi.startMonitoringEvent(with: .bssidDidChange)
            try wifi.startMonitoringEvent(with: .linkDidChange)
            observesWiFiChanges = true
        } catch {
            stopWiFiChangeObservation()
        }
    }

    private func stopWiFiChangeObservation() {
        let wifi = CWWiFiClient.shared()
        guard wifi.delegate === self else { return }
        try? wifi.stopMonitoringAllEvents()
        wifi.delegate = nil
        observesWiFiChanges = false
    }

    func bssidDidChangeForWiFiInterface(withName name: String) {
        wifiAssociationDidChange(interface: name)
    }

    func linkDidChangeForWiFiInterface(withName name: String) {
        wifiAssociationDidChange(interface: name)
    }

    private func wifiAssociationDidChange(interface: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.networkProfiles.enabled else { return }
            if self.campusWiFiInterface == interface {
                self.clearCampusWiFiSelection()
            }
            if interface == self.activeInterface { self.invalidateNetworkProfileContext() }
        }
    }

    private func applyWiFiAssociation(_ association: WiFiAssociation?, interface: String) {
        if networkProfiles.ssid != association?.ssid || wifiEvidenceID != association?.id {
            profileSession = nil
            profileSessionAlias = nil
            profileSessionFingerprint = nil
            networkProfiles.contextID = UUID()
        }
        if networkProfiles.ssid != association?.ssid { networkProfiles.ssid = association?.ssid }
        wifiEvidenceID = association?.id
        profileReadInterface = interface
    }

    private func refreshWiFiName(force: Bool = false) {
        guard networkProfiles.enabled, isConnected, workflowPowerGuard.allowsOptionalProbes,
              let manager = wifiLocationManager,
              manager.authorizationStatus == .authorizedAlways,
              !wifiReadBusy, let candidate = manualScopeCandidate(), !isEthernet(candidate),
              networkProfiles.saved.isEmpty || !observedWiFiInterface else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !force, let last = wifiReadUptime, now >= last, now - last < 15 { return }
        let interface = activeInterface
        let route = routeEventToken
        let token = wifiReadToken
        guard let identity = ManualScopeSelection(scope: .external, sample: candidate) else { return }
        wifiReadUptime = now
        wifiReadBusy = true
        wifiNameQueue.async { [weak self] in
            let association = WiFiAssociation(interface: interface)
            DispatchQueue.main.async {
                guard let self, self.wifiReadToken == token else { return }
                self.wifiReadBusy = false
                guard self.networkProfiles.enabled, self.routeEventToken == route,
                      self.activeInterface == interface,
                      let current = self.manualScopeCandidate(), identity.matches(current) else { return }
                self.applyWiFiAssociation(association, interface: interface)
                self.syncNetworkProfileContext()
                self.updateStatusBar()
                self.updateQuickPanel()
            }
        }
    }

    private func syncNetworkProfileContext() {
        let candidate = manualScopeCandidate()
        let connection: Bool? = initialRouteDiscoveryCompleted ? (isConnected ? candidate.map { _ in true } : false) : nil
        if networkProfiles.onboardingConnection != connection { networkProfiles.onboardingConnection = connection }
        if let candidate {
            if profileCandidate?.matches(candidate) != true {
                if profileCandidate != nil { invalidateNetworkProfileContext() }
                profileCandidate = ManualScopeSelection(scope: .external, sample: candidate)
                networkProfiles.contextID = UUID()
            }
        } else if profileCandidate != nil {
            invalidateNetworkProfileContext()
        }
        let scope = sampledScopes[activeInterface] ?? .unknown
        let ethernet = candidate.map(isEthernet) ?? false
        let wired = candidate.flatMap { wiredEvidence(for: $0, in: wiredProfileEvidence) }
        let matched = ethernet ? matchedWiredProfile(wired) :
            (canReadProfileAssociation && profileReadInterface == activeInterface
                ? SavedNetworkProfile.matching(networkProfiles.saved, id: wifiEvidenceID, ssid: networkProfiles.ssid) : nil)
        let fingerprint = ethernet ? wired?.id : wifiEvidenceID
        if networkProfiles.isEthernet != ethernet { networkProfiles.isEthernet = ethernet }
        let sessionAlias = candidate.flatMap { sample in
            profileSession?.matches(sample) == true && profileSessionFingerprint == fingerprint ? profileSessionAlias : nil
        }
        let alias = sessionAlias ?? matched?.alias
        let canEdit = candidate != nil
        let canRemember = canEdit && !profileRestoreInvalid && (ethernet ? wired != nil :
            canReadProfileAssociation && wifiEvidenceID != nil &&
            networkProfiles.ssid != nil && profileReadInterface == activeInterface)
        if networkProfiles.alias != alias { networkProfiles.alias = alias }
        if networkProfiles.scope != scope { networkProfiles.scope = scope }
        if networkProfiles.suggested != matched?.category { networkProfiles.suggested = matched?.category }
        if networkProfiles.matchedProfileID != matched?.id { networkProfiles.matchedProfileID = matched?.id }
        if networkProfiles.canEdit != canEdit { networkProfiles.canEdit = canEdit }
        if networkProfiles.canRemember != canRemember { networkProfiles.canRemember = canRemember }
        let message: String
        if profileRestoreInvalid { message = "已保存設定檔無法驗證；本次命名仍可用" }
        else if !canEdit { message = "等待有效連線採樣" }
        else if ethernet {
            if matched != nil { message = networkProfiles.ledgerUnavailable ? "已辨識有線設定檔；帳本無法更新" : "已辨識有線設定檔，流量會記入此網路帳本" }
            else if canRemember { message = "可命名並記住目前的有線網路" }
            else { message = "尚無足夠的有線網路識別資料，可先命名本次連線" }
        }
        else if !networkProfiles.enabled { message = "Wi-Fi 名稱辨識關閉；可手動命名" }
        else if matched != nil {
            message = networkProfiles.ledgerUnavailable ? "已辨識設定檔；帳本無法更新" : "已辨識設定檔；流量將記入此網路帳本"
        }
        else if networkProfiles.ssid != nil && !canRemember { message = "已讀取 Wi-Fi 名稱；基地台證據不足，僅本次命名" }
        else if !networkProfiles.linkableProfiles.isEmpty { message = "Wi-Fi 名稱相同，基地台識別不同" }
        else if canRemember { message = "新 Wi-Fi，可儲存名稱與分類提示" }
        else { message = "Wi-Fi 名稱不可用；可手動命名，流量監控不受影響" }
        if networkProfiles.message != message { networkProfiles.message = message }
    }

    private func persistNetworkProfiles(_ rows: [SavedNetworkProfile]) -> Bool {
        guard !profileRestoreInvalid, let data = try? JSONEncoder().encode(rows),
              SavedNetworkProfile.restore(data) != nil else { return false }
        UserDefaults.standard.set(data, forKey: "NetGuard.networkProfiles")
        networkProfiles.saved = rows
        return true
    }

    private func saveNetworkProfile(token: UUID, name: String, scope: NetworkScope,
                                    remember: Bool, applyScope: Bool) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token == networkProfiles.contextID, let candidate = manualScopeCandidate(),
              profileCandidate?.matches(candidate) == true,
              name.isEmpty ? !remember : SavedNetworkProfile.validName(name),
              let identity = ManualScopeSelection(scope: .external, sample: candidate) else {
            return false
        }
        let ethernet = isEthernet(candidate)
        let displayedWired = wiredEvidence(for: candidate, in: wiredProfileEvidence)
        if remember {
            guard networkProfiles.canRemember else { return false }
            let id: String
            let ssid: String
            let medium: SavedNetworkProfile.Medium?
            if ethernet {
                guard let displayedWired, wiredEvidence(for: candidate, in: readWiredProfileEvidence()) == displayedWired else { return false }
                id = displayedWired.id
                ssid = SavedNetworkProfile.ethernetLabel
                medium = .ethernet
            } else {
                guard let live = liveProfileAssociation(), let liveID = live.id, let liveSSID = live.ssid,
                      liveID == wifiEvidenceID, let displayedSSID = networkProfiles.ssid,
                      liveSSID.utf8.elementsEqual(displayedSSID.utf8) else { return false }
                id = liveID
                ssid = liveSSID
                medium = nil
            }
            let prior = SavedNetworkProfile.matching(networkProfiles.saved, id: id, ssid: ssid, medium: medium)
            let profileID = prior?.id ?? id
            let savedScope = applyScope ? scope : prior?.category ?? scope
            guard let profile = SavedNetworkProfile(id: profileID, ssid: ssid, alias: name, category: savedScope,
                                                    monthlyBudgetGB: prior?.monthlyBudgetGB,
                                                    additionalAssociationIDs: prior?.additionalAssociationIDs, medium: medium) else { return false }
            var rows = networkProfiles.saved.filter { $0.id != profileID }
            guard rows.count < 100 else { return false }
            rows.append(profile)
            guard persistNetworkProfiles(rows) else { return false }
        }
        profileSession = identity
        profileSessionAlias = name.isEmpty ? nil : name
        profileSessionFingerprint = ethernet ? displayedWired?.id : wifiEvidenceID
        if applyScope { setManualScope(scope == .unknown ? nil : scope) }
        syncNetworkProfileContext()
        publishProfileUsage(id: networkProfiles.matchedProfileID)
        networkProfiles.contextID = UUID()
        updateStatusBar()
        updateQuickPanel()
        return true
    }

    private func editSavedNetworkProfile(_ original: SavedNetworkProfile, name: String, scope: NetworkScope) -> Bool {
        guard let index = networkProfiles.saved.firstIndex(where: { $0.id == original.id }) else { return false }
        let current = networkProfiles.saved[index]
        guard current.ssid == original.ssid, current.alias == original.alias, current.category == original.category,
              let replacement = SavedNetworkProfile(id: current.id, ssid: current.ssid,
                  alias: name.trimmingCharacters(in: .whitespacesAndNewlines), category: scope,
                  monthlyBudgetGB: current.monthlyBudgetGB,
                  additionalAssociationIDs: current.additionalAssociationIDs, medium: current.medium) else { return false }
        var rows = networkProfiles.saved
        rows[index] = replacement
        guard persistNetworkProfiles(rows) else { return false }
        if networkProfiles.matchedProfileID == original.id {
            // Show the edited saved name, without changing the current accounting scope.
            profileSession = nil
            profileSessionAlias = nil
            profileSessionFingerprint = nil
        }
        syncNetworkProfileContext()
        networkProfiles.contextID = UUID()
        updateStatusBar()
        updateQuickPanel()
        return true
    }

    private func forgetNetworkProfile(_ id: String) -> Bool {
        guard networkProfiles.saved.contains(where: { $0.id == id }),
              persistNetworkProfiles(networkProfiles.saved.filter { $0.id != id }) else { return false }
        if networkProfiles.matchedProfileID == id {
            profileAttribution.reset()
            profileSession = nil
            profileSessionAlias = nil
            profileSessionFingerprint = nil
        }
        syncNetworkProfileContext()
        networkProfiles.contextID = UUID()
        updateStatusBar()
        updateQuickPanel()
        return true
    }

    private func linkNetworkAssociation(token: UUID, profileID: String) -> Bool {
        guard token == networkProfiles.contextID, networkProfiles.canRemember,
              let candidate = manualScopeCandidate(), profileCandidate?.matches(candidate) == true,
              let live = profileAssociationAtSample(), let id = live.id, let ssid = live.ssid,
              id == wifiEvidenceID, let displayedSSID = networkProfiles.ssid,
              ssid.utf8.elementsEqual(displayedSSID.utf8),
              let rows = SavedNetworkProfile.linking(networkProfiles.saved, associationID: id, ssid: ssid, to: profileID),
              persistNetworkProfiles(rows) else { return false }
        profileAttribution.reset()
        profileSession = nil
        profileSessionAlias = nil
        profileSessionFingerprint = nil
        syncNetworkProfileContext()
        networkProfiles.contextID = UUID()
        updateStatusBar()
        updateQuickPanel()
        return true
    }

    private func saveProfileBudget(_ id: String, budget: UInt64?) -> Bool {
        guard let index = networkProfiles.saved.firstIndex(where: { $0.id == id }) else { return false }
        let prior = networkProfiles.saved[index]
        guard let replacement = SavedNetworkProfile(id: prior.id, ssid: prior.ssid, alias: prior.alias,
                                                      category: prior.category, monthlyBudgetGB: budget,
                                                      additionalAssociationIDs: prior.additionalAssociationIDs, medium: prior.medium) else {
            return false
        }
        var rows = networkProfiles.saved
        rows[index] = replacement
        return persistNetworkProfiles(rows)
    }

    private var canReadProfileAssociation: Bool {
        networkProfiles.enabled && isConnected && wifiLocationManager?.authorizationStatus == .authorizedAlways
    }

    private func liveProfileAssociation() -> WiFiAssociation? {
        guard canReadProfileAssociation, observedWiFiInterface else { return nil }
        return WiFiAssociation(interface: activeInterface)
    }

    private func profileAssociationAtSample() -> WiFiAssociation? {
        guard !networkProfiles.saved.isEmpty else { return nil }
        return liveProfileAssociation()
    }

    private func isEthernet(_ sample: ScopedInterfaceSample) -> Bool {
        sample.identity.hasPrefix((kSCNetworkInterfaceTypeEthernet as String) + "|")
    }

    private func wiredEvidence(for sample: ScopedInterfaceSample,
                               in evidence: [String: WiredProfileEvidence]) -> WiredProfileEvidence? {
        guard let match = evidence[sample.counters.interfaceID], match.matches(sample) else { return nil }
        return match
    }

    private func matchedWiredProfile(_ evidence: WiredProfileEvidence?) -> SavedNetworkProfile? {
        SavedNetworkProfile.matching(networkProfiles.saved, id: evidence?.id,
                                     ssid: SavedNetworkProfile.ethernetLabel, medium: .ethernet)
    }

    private func currentSavedProfile(for candidate: ScopedInterfaceSample) -> SavedNetworkProfile? {
        if isEthernet(candidate) {
            return matchedWiredProfile(wiredEvidence(for: candidate, in: wiredProfileEvidence))
        }
        guard let live = liveProfileAssociation() else { return nil }
        return SavedNetworkProfile.matching(networkProfiles.saved, id: live.id, ssid: live.ssid)
    }

    private func saveOnboardingBudget(token: UUID, profileID: String, budget: UInt64) -> Bool {
        guard token == networkProfiles.contextID, networkProfiles.matchedProfileID == profileID,
              let candidate = manualScopeCandidate(), currentSavedProfile(for: candidate)?.id == profileID else { return false }
        if isEthernet(candidate),
           wiredEvidence(for: candidate, in: readWiredProfileEvidence()) != wiredEvidence(for: candidate, in: wiredProfileEvidence) {
            return false
        }
        return saveProfileBudget(profileID, budget: budget)
    }

    private var observedWiFiInterface: Bool {
        // CoreWLAN only vends an interface for Wi-Fi. The previous physical
        // sample also establishes whether this is the currently observed link.
        manualScopeCandidate()?.identity.hasPrefix((kSCNetworkInterfaceTypeIEEE80211 as String) + "|") == true
    }

    private func recordProfileTraffic(before: WiFiAssociation?, samples: [ScopedInterfaceSample],
                                      deltas: [String: ScopedTrafficDelta]) {
        let after = before == nil ? nil : profileAssociationAtSample()
        let association = before == after ? after : nil
        if before != nil {
            if wifiReadBusy {
                wifiReadToken = UUID()
                wifiReadBusy = false
            }
            applyWiFiAssociation(association, interface: activeInterface)
        }
        let profile = SavedNetworkProfile.matching(networkProfiles.saved, id: association?.id, ssid: association?.ssid)
        let sample = samples.first { $0.counters.interfaceID == activeInterface }
        let delta = profileAttribution.ingest(profileID: profile?.id, associationID: association?.id,
                                              sample: sample, delta: deltas[activeInterface])
        guard let profile, let delta, profileLedger != nil else { return }
        do {
            try profileLedger?.add(profileID: profile.id, day: currentDateString, received: delta.received, sent: delta.sent)
            publishProfileUsage(id: profile.id)
        } catch {
            blockProfileLedger()
        }
    }

    private func recordWiredProfileTraffic(before: [String: WiredProfileEvidence],
                                           samples: [ScopedInterfaceSample], deltas: [String: ScopedTrafficDelta]) {
        let after = before.isEmpty ? [:] : readWiredProfileEvidence()
        var checked: [String: WiredProfileEvidence] = [:]
        var nextAttribution: [String: ProfileTrafficAttribution] = [:]
        for sample in samples where isEthernet(sample) {
            let name = sample.counters.interfaceID
            guard connectedCampusInterfaces.contains(name),
                  let evidence = wiredEvidence(for: sample, in: after), evidence == before[name] else { continue }
            checked[name] = evidence
            guard let profile = matchedWiredProfile(evidence) else { continue }
            var attribution = wiredProfileAttribution[name] ?? ProfileTrafficAttribution()
            let delta = attribution.ingest(profileID: profile.id, associationID: evidence.id,
                                           sample: sample, delta: deltas[name])
            nextAttribution[name] = attribution
            guard let delta, profileLedger != nil else { continue }
            do {
                try profileLedger?.add(profileID: profile.id, day: currentDateString,
                                       received: delta.received, sent: delta.sent)
                publishProfileUsage(id: profile.id)
            } catch {
                blockProfileLedger()
            }
        }
        if checked[activeInterface]?.id != wiredProfileEvidence[activeInterface]?.id {
            throughputWindow.reset()
            profileSession = nil
            profileSessionAlias = nil
            profileSessionFingerprint = nil
            networkProfiles.contextID = UUID()
        }
        wiredProfileAttribution = nextAttribution
        wiredProfileEvidence = checked
    }

    private func publishProfileUsage(id: String?) {
        guard let id, let reading = profileLedger?.reading(profileID: id),
              networkProfiles.usage[id] != reading else { return }
        networkProfiles.usage[id] = reading
    }

    private func openProfileLedger() {
        let month = String(currentDateString.prefix(7))
        guard networkProfiles.ledgerMonth != month else { return }
        flushProfileLedger()
        profileAttribution.reset()
        wiredProfileAttribution.removeAll()
        networkProfiles.ledgerMonth = month
        networkProfiles.usage = [:]
        networkProfiles.ledgerUnavailable = false
        do {
            profileLedger = try ProfileTrafficLedger(directory: profileLedgerDirectory, month: month)
            for profile in networkProfiles.saved { publishProfileUsage(id: profile.id) }
        } catch {
            blockProfileLedger()
        }
    }

    private func exportProfileHistoryBackup(_ id: String) {
        guard !networkProfiles.historyBackupBusy else { return }
        let panel = NSSavePanel()
        panel.title = "備份此網路的設定檔與流量帳本"
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "NetGuard-network-backup-" + getTodayString() + ".json"
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        networkProfiles.historyBackupProfileID = id
        guard let profile = networkProfiles.saved.first(where: { $0.id == id }),
              let ledger = profileLedger, !networkProfiles.ledgerUnavailable else {
            networkProfiles.historyBackupMessage = "本月帳本無法讀取，未建立備份。"
            return
        }

        let directory = profileLedgerDirectory
        networkProfiles.historyBackupBusy = true
        networkProfiles.historyBackupMessage = "正在備份此網路的所有月份。"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let message: String
            do {
                try ProfileTrafficLedger.backup(profile: profile, directory: directory, current: ledger, to: destination)
                message = "備份已儲存。"
            } catch {
                message = "無法確認備份已完成。若目的地已有檔案，請使用新檔名。"
            }
            DispatchQueue.main.async {
                self?.networkProfiles.historyBackupMessage = message
                self?.networkProfiles.historyBackupBusy = false
            }
        }
    }

    private func restoreProfileHistoryBackup() {
        guard !networkProfiles.historyBackupBusy, !profileRestoreInvalid else { return }
        networkProfiles.historyRestoreMessage = ""
        let panel = NSOpenPanel()
        panel.title = "選擇個別網路備份"
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let source = panel.url else { return }

        do {
            let backup = try ProfileTrafficLedger.previewRestore(from: source)
            let restored = backup.profile
            let existing = networkProfiles.saved.first { $0.id == restored.id }
            var rows = networkProfiles.saved
            if let existing {
                guard existing.medium == restored.medium, existing.ssid.utf8.elementsEqual(restored.ssid.utf8) else {
                    networkProfiles.historyRestoreMessage = "備份與現有網路的識別資料不同，無法復原。"
                    return
                }
            } else {
                rows.append(restored)
            }
            guard SavedNetworkProfile.restore(try JSONEncoder().encode(rows)) != nil else {
                networkProfiles.historyRestoreMessage = "備份與現有網路配對有衝突，無法復原。"
                return
            }

            let preview = NSAlert()
            preview.messageText = "復原「" + (existing?.alias ?? restored.alias) + "」？"
            let count = backup.months.reduce(0) { $0 + $1.days.count }
            let budget = restored.monthlyBudgetGB.map { "\($0) GB" } ?? "未設定"
            let destination = existing == nil ? "將加入備份設定檔，月預算為 \(budget)。" :
                "將保留現有名稱、配對與月預算。"
            preview.informativeText = "備份包含 \(backup.months.count) 個月、\(count) 天。\n" + destination +
                " 帳本只補入缺少的日期，同一天保留本機紀錄。"
            preview.addButton(withTitle: "復原")
            preview.addButton(withTitle: "取消")
            let before = networkProfiles.saved
            guard preview.runModal() == .alertFirstButtonReturn else { return }
            guard networkProfiles.saved == before, !clockHeld, !networkProfiles.ledgerUnavailable,
                  profileLedger != nil else {
                networkProfiles.historyRestoreMessage = "設定檔或帳本狀態已變更，請重新選擇備份。"
                return
            }

            flushProfileLedger()
            guard profileLedger != nil else {
                networkProfiles.historyRestoreMessage = "無法先儲存本機帳本，復原未開始。"
                return
            }
            let result = try ProfileTrafficLedger.restore(backup, directory: profileLedgerDirectory,
                                                          through: getTodayString())
            guard existing != nil || persistNetworkProfiles(rows) else {
                networkProfiles.historyRestoreMessage = "帳本已復原，設定檔尚未儲存。請重試此備份。"
                return
            }
            // Reopen so sampling, all presentation surfaces and subsequent exports
            // see the same atomically published recovery.
            networkProfiles.ledgerMonth = ""
            priorForecastHistory = nil
            openProfileLedger()
            syncNetworkProfileContext()
            updateQuickPanel()
            updateStatusBar()
            networkProfiles.restoredHistoryProfileID = restored.id
            networkProfiles.historyRestoreRevision = UUID()
            networkProfiles.historyRestoreMessage = networkProfiles.ledgerUnavailable
                ? "已寫入復原資料，但本月帳本無法重新開啟。"
                : "復原完成。新增 \(result.restoredDays) 天，保留本機 \(result.retainedDays) 天。"
        } catch {
            networkProfiles.historyRestoreMessage = "無法確認復原完成。請確認備份格式、日期及帳本狀態後重試。"
        }
    }

    private func flushProfileLedger() {
        do { try profileLedger?.flush() }
        catch { blockProfileLedger() }
    }

    private func blockProfileLedger() {
        profileLedger = nil
        networkProfiles.ledgerUnavailable = true
    }

    var statusItem: NSStatusItem!
    var popover: NSPopover!
    var webView: WKWebView!
    var nativePanelEnabled = true
    let quickPanelModel = QuickPanelModel()
    var managementWindowController: NSWindowController?
    let centerNavigation = CenterNavigation()
    let managementModel = ManagementModel()
    let settingsModel = NetGuardSettingsModel()
    var activeSpeedMeasured = false
    private let qaHealth = QAHealthReporter.requested()
    
    var secondTimer: Timer?
    var serverSyncTimer: Timer?
    var pingTimer: Timer?
    var appInspectTimer: Timer?
    
    // 跨日追蹤狀態（獨立分開統計：1.有線宿網、2.興大校園Wi-Fi、3.外部網路/熱點，三者互不干擾污染）
    var currentDateString: String = ""
    private var trafficLedger = DailyTrafficLedger()
    private var accountingOverflow = false
    private var dailyScopeCoverage = DailyScopeCoverage()
    private var clockHeld = false
    private let campusUsageNotice = CampusUsageNoticeModel()
    private let campusDailyEnabledKey = "NetGuard.campusDailyUsageNotice"
    private let campusDailyDayKey = "NetGuard.lastCampusDailyUsageNoticeDay"
    private var campusDailyCheckAfter: TimeInterval = 0
    private var campusDailyCheckPending = false

    private func campusDailyUsage() -> CampusDailyUsage {
        let unknown = trafficLedger.totals(for: .unknown)
        let unknownObserved = !clockHeld && currentDateString == getTodayString() &&
            !accountingOverflow && !persistenceBlocked && (unknown.received > 0 || unknown.sent > 0)
        return CampusDailyUsage(
            dorm: hasLocalScopeEvidence(.dorm) ? trafficLedger.totals(for: .dorm) : nil,
            campusWiFi: hasLocalScopeEvidence(.campusWifi) ? trafficLedger.totals(for: .campusWifi) : nil,
            unclassified: unknownObserved ? unknown : nil)
    }

    private func nonQuotaUsageDisplay() -> NonQuotaUsageDisplay? {
        guard isConnected, workflowPowerGuard.allowsSampling, !isQuotaRestricted else { return nil }
        let observed = !clockHeld && currentDateString == getTodayString() &&
            !accountingOverflow && !persistenceBlocked && measuredSampleCount > 0
        return NonQuotaUsageDisplay.select(scope: sampledScopes[activeInterface] ?? .unknown,
            ledger: trafficLedger, todayObserved: observed,
            externalObserved: hasLocalScopeEvidence(.external))
    }

    private func hasLocalScopeEvidence(_ scope: NetworkScope) -> Bool {
        !clockHeld && currentDateString == getTodayString() && !accountingOverflow &&
        !persistenceBlocked && scopedHistoryEligible && measuredSampleCount > 0 &&
        dailyScopeCoverage.observed(scope)
    }
    var dormTodayInBytes: Double { Double(trafficLedger.totals(for: .dorm).received) }
    var dormTodayOutBytes: Double { Double(trafficLedger.totals(for: .dorm).sent) }
    var wifiTodayInBytes: Double { Double(trafficLedger.totals(for: .campusWifi).received) }
    var wifiTodayOutBytes: Double { Double(trafficLedger.totals(for: .campusWifi).sent) }
    var extTodayInBytes: Double { Double(trafficLedger.totals(for: .external).received) }
    var extTodayOutBytes: Double { Double(trafficLedger.totals(for: .external).sent) }
    
    // 向後相容屬性
    var todayInBytes: Double {
        get { return isCampusWifi ? wifiTodayInBytes : dormTodayInBytes }
    }
    var todayOutBytes: Double {
        get { return isCampusWifi ? wifiTodayOutBytes : dormTodayOutBytes }
    }
    
    // 網路環境模式 (0: 自動偵測, 1: 強制興大有線宿網, 2: 強制興大校園Wi-Fi, 3: 強制外部網路/自由模式)
    private var manualScopeSelection: ManualScopeSelection?
    private var campusWiredSelection: ManualScopeSelection?
    private var campusWiFiSelection: ManualScopeSelection?
    private var campusWiFiAssociationID: String?
    private var campusWiFiInterface: String?
    private var connectedCampusInterfaces = Set<String>()
    private var campusUsageWindow: NSWindowController?
    var networkModeOverride: Int {
        switch manualScopeSelection?.scope {
        case .dorm: return 1
        case .campusWifi: return 2
        case .external: return 3
        default: return 0
        }
    }
    
    // 是否為興大校園無線網路 (NCHU Wi-Fi: 每日下載上限 10GB / 上傳 5GB / 總額 15GB，超量限速不斷網)
    var isCampusWifi: Bool {
        return isConnected && sampledScopes[activeInterface] == .campusWifi
    }
    
    // Estimated wired dorm scope, not a verified provider classification or block status.
    var isDormNetwork: Bool {
        return isConnected && sampledScopes[activeInterface] == .dorm
    }
    
    // 是否屬於受興大流量配額管控之網路 (有線宿網或校園Wi-Fi)
    var isQuotaRestricted: Bool {
        return isDormNetwork || isCampusWifi
    }
    
    private var activeReferenceQuota: CampusReferenceQuota? {
        guard isConnected else { return nil }
        return CampusReferenceQuota(scope: sampledScopes[activeInterface] ?? .unknown)
    }

    var totalQuotaBytes: Double { Double(activeReferenceQuota?.total ?? 0) }
    var dlQuotaBytes: Double { Double(activeReferenceQuota?.download ?? 0) }
    var ulQuotaBytes: Double { Double(activeReferenceQuota?.upload ?? 0) }

    var networkTypeName: String {
        if isCampusWifi {
            return "興大校園 Wi-Fi（本機判定）"
        } else if isDormNetwork {
            return "興大宿網（手動選擇）"
        } else {
            return isConnected && sampledScopes[activeInterface] == .external ? "外部網路（估計）" : "網路歸屬未確認"
        }
    }
    
    // 警報等級追蹤
    var alertTierSent: Int = 0
    var isAlertEnabled: Bool = true
    
    // 實時狀態與網速計算
    var activeInterface: String = ""
    var currentIP: String = ""
    var isConnected: Bool = false
    var pingLatencyMs: Double = -1
    private var defaultWiFiRSSI: Int?
    private var diagnosisRequested = false
    private var diagnosisEcho: EchoProbeReading?
    private var diagnosisFinished = false
    private var wifiSignalReadAt: TimeInterval?
    private var wifiSignalReadBusy = false
    private var connectionObservedState: Bool?
    private var connectionObservedAt: TimeInterval?
    private var connectionTransitionCount = 0

    var networkQuality = NetworkQualityWindow()
    var echoWindow = EchoProbeWindow()
    var dnsReading: DNSProbeReading?
    var dnsObservedAt: TimeInterval?
    var dnsInFlight = false
    var dnsAttempted = false
    var dnsToken = UUID()
    var echoTarget: String?
    var observationSchedule = ObservationSchedule()
    var pathMonitor: NWPathMonitor?
    var routeEventToken = UUID()
    var dualStackEvidence: DualStackEvidence?
    var connectionSession = ConnectionSessionMeter()
    private var connectionSessionID = UUID()
    private var pendingConnectionRecord: SavedConnectionSession?
    private let connectionArchiveQueue = DispatchQueue(label: "NetGuard.connection-archive", qos: .utility)
    private var connectionArchiveBusy = false
    private var connectionArchive: ConnectionHistoryStore {
        ConnectionHistoryStore(directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/NCHU-NetGuard/connection-history", isDirectory: true))
    }
    var lastConnectionSamples: [ScopedInterfaceSample] = []
    var observedAddressEvidence: [String: InterfaceAddressEvidence] = [:]
    var observedTunnelCandidates: [String] = []
    var observedInterfaceRates: [String: ObservedInterfaceRate] = [:]
    var throughputWindow = ThroughputWindow()
    var trafficEventDetector = TrafficEventDetector()
    private var eventNotificationGate = TrafficEventNotificationGate()
    private var processNotificationGate = TrafficEventNotificationGate()
    private var eventNotificationToken = UUID()
    private let eventArchiveQueue = DispatchQueue(label: "NetGuard.event-archive", qos: .utility)
    private var eventArchiveBusy = false
    private var historyBundleBusy = false
    private var eventArchive: TrafficEventArchive {
        TrafficEventArchive(directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/NCHU-NetGuard/event-history", isDirectory: true))
    }
    var lastPingUptime: TimeInterval?
    var appProbeInFlight = false
    var appProbeTimestamp: TimeInterval?
    var processUsage = ProcessUsageAccumulator()
    var agentUsage = ProcessUsageAccumulator()
    private var agentHistoryUsage = ProcessUsageAccumulator()
    private var agentHistorySession = UUID()
    private var agentHistoryKey: String?
    private var agentHistoryDate: Date?
    private var agentHistoryUptime: TimeInterval?
    private let agentHistoryQueue = DispatchQueue(label: "NetGuard.agent-history", qos: .utility)
    private var agentHistoryStore: AgentHistoryStore {
        AgentHistoryStore(directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/NCHU-NetGuard/agent-history", isDirectory: true))
    }
    var processHistoryUsage = ProcessUsageAccumulator()
    var processHistorySession = UUID()
    var processHistoryDay: String?
    var processHistoryHour: Int?
    var processHistoryLastDate: Date?
    var processHistoryLastUptime: TimeInterval?
    var processHistoryEnabled = false
    private let processHistoryQueue = DispatchQueue(label: "NetGuard.process-history", qos: .utility)
    private var processHistoryBusy = false
    private var processHistoryRetention = 30
    var processHistoryStore: ProcessHistoryStore {
        ProcessHistoryStore(directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/NCHU-NetGuard/process-history", isDirectory: true))
    }
    var processObservationToken = UUID()
    var processUsageWasVisible = false
    var processBackgroundEnabled = false
    var consecutivePingFailures: Int = 0
    
    var lastRawIBytes: UInt64 = 0
    var lastRawOBytes: UInt64 = 0
    var lastTimestamp: TimeInterval = 0
    
    var scopedAccumulator = ScopedCounterAccumulator()
    var lastSampleUptime: TimeInterval?
    var sampledScopes: [String: NetworkScope] = [:]
    var unattributedInBytes: Double { Double(trafficLedger.totals(for: .unknown).received) }
    var unattributedOutBytes: Double { Double(trafficLedger.totals(for: .unknown).sent) }
    var sampleGapCount: Int = 0
    var measuredSampleCount: UInt64 = 0
    // Legacy daily files may have different attribution semantics.
    var scopedHistoryEligible = true
    var workflowPowerGuard = WorkflowPowerGuard()
    var predictionEngine = PredictionEngine()
    var predictionScope: NetworkScope = .unknown
    var predictionIdentity = Set<String>()
    var quotaAlertLedger = QuotaAlertLedger()
    private var downloadQuotaAlerts = QuotaAlertLedger()
    private var uploadQuotaAlerts = QuotaAlertLedger()
    private var campusThresholdCheckAfter: TimeInterval = 0
    private var campusThresholdCheckPending = false
    private var observationRules: ObservationRuleSet? = ObservationRuleSet(rules: [])
    private var observationRuleBytes: Data?
    private var observationRuleStatus = "尚未讀取規則"
    private var observationRuleURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NCHU-NetGuard/automation-rules.json")
    }

    private func loadObservationRules() {
        do {
            let data = try HistoryFileAccess.read(observationRuleURL, limit: 65_536)
            observationRuleBytes = data
            observationRules = try data.map { try ObservationRuleSet.decode($0) } ?? ObservationRuleSet(rules: [])
            observationRuleStatus = data == nil ? "尚未設定規則；僅供預覽" : "已載入本機規則；僅供預覽"
        } catch {
            observationRules = nil
            observationRuleStatus = "規則檔無法驗證；保留原檔，停用編輯"
        }
    }

    private func saveObservationRules(_ rules: ObservationRuleSet) {
        guard observationRules != nil else { return }
        do {
            try rules.validate()
            let data = try JSONEncoder().encode(rules)
            try HistoryFileAccess.replaceIfUnchanged(observationRuleURL, expected: observationRuleBytes,
                data: data, limit: 65_536)
            observationRuleBytes = data
            observationRules = rules
            observationRuleStatus = "已儲存本機規則；沒有執行動作"
        } catch {
            observationRules = nil
            observationRuleStatus = "規則寫入失敗或衝突；保留資料，停用編輯"
        }
        syncManagementModel()
    }
    var alertLedgerBlockedDay: String?
    var currentDownSpeed: Double = 0
    var currentUpSpeed: Double = 0
    
    var topAppConsumers: [(name: String, bytes: Double)] = []
    var providerObservation: ProviderObservation?
    var providerPollGate = ProviderPollGate()
    var providerStatusText: String {
        guard isDormNetwork, isConnected else { return "校方榜單不適用或網路未確認" }
        guard let observation = providerObservation else { return "校方資料尚未確認" }
        return observation.displayStatus(for: getTodayString(), now: Date())
    }
    private var barComponents: [BarComponent] = [.graph, .capacity]
    private var barEnglish = false
    private var dashboardPalette = DashboardPalette.classic
    private var dashboardAppearance = DashboardAppearance.system
    private var lastMenuBarDashboard: MenuBarDashboard?
    private var lastMenuBarAppearance: NSAppearance.Name?
    private var lastMenuBarRender: TimeInterval?
    var displayMode: Int = 0
    var rateDisplayUnit = RateDisplayUnit.binaryBytes
    var personalBudget: PersonalDailyBudget?
    
    // 盒蓋與離座防偷跑流量守護 (Lid & Idle Traffic Guard)
    var isLidGuardEnabled: Bool = true
    var isIdleGuardEnabled: Bool = true
    var isLidCurrentlyClosed: Bool = false
    var isUserCurrentlyIdle: Bool = false
    var isEmergencyBrakeActive: Bool = false
    var pausedPIDs: [pid_t] = []
    
    // 宿網避難與自動切換 Wi-Fi 守護 (Auto Wi-Fi Failover Guard)
    var isAutoWifiFailoverEnabled: Bool = false
    var isWiredTemporarilyDisabled: Bool = false
    var disabledWiredServiceName: String = "USB 10/100/1000 LAN"
    var isSwitchingNetwork: Bool = false
    var failoverCooldownUntil: TimeInterval = 0
    
    // 方向 1: 智慧網路調度與雙軌分流 (Smart Dual-Interface Routing & Split Tunneling)
    var isSplitRoutingEnabled: Bool = false
    var isMidnightScheduleEnabled: Bool = false
    var hasTriggeredMidnightToday: Bool = false
    
    // 雙網卡即時競速與慢速自動切換引擎 (Smart Speed Race & Auto-Switch Engine)
    var isSpeedAutoSwitchEnabled: Bool = false
    var wiredPingMs: Double = 4.0
    var wifiPingMs: Double = 46.3
    var wiredSpeedMbps: Double = 0
    var wifiSpeedMbps: Double = 0
    var wiredReachable: Bool = true
    var wifiReachable: Bool = true
    var isRunningSpeedRace: Bool = false
    var slowNetworkStreak: Int = 0
    var lastSpeedSwitchTime: TimeInterval = 0
    var speedGuardTimer: Timer?
    
    // 方向 2: 違規風險防禦與計中黑名單主動預警 (NCHU Security & Blacklist Early Warning)
    var isP2PShieldAutoKillEnabled: Bool = false
    var isP2PDetected: Bool = false
    var p2pAppName: String = ""
    var hasAlertedCurrentP2P: Bool = false
    
    var isBlacklisted: Bool = false
    var blacklistReason: String = ""
    var lastBlacklistCheckTime: String = "未檢測"
    var hasAlertedBlacklist: Bool = false
    var blacklistCheckTimer: Timer?
    
    let stateFilePath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".nchu_traffic_state.json").path
    }()

    func isLidClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        if let prop = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool {
            return prop
        }
        return false
    }

    // 取得使用者距離上次敲擊鍵盤或移動滑鼠/觸控板的閒置秒數
    func getSystemIdleSeconds() -> Double {
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    func activateLidGuard(reason: String, freezeRenderers: Bool = false) {
        sendSystemNotification(title: "流量防護提醒", body: "\(reason)：請檢查背景傳輸；安全模式不會暫停或終止程式。", isCritical: true)
    }

    func deactivateLidGuard(reason: String) {
        pausedPIDs.removeAll()
    }

    func activateIdleGuard(reason: String) {
        guard isIdleGuardEnabled && !isLidCurrentlyClosed && !workflowPowerGuard.focusEnabled else { return }
        activateLidGuard(reason: reason, freezeRenderers: false)
    }

    func deactivateIdleGuard(reason: String) {
        guard !isLidCurrentlyClosed else { return }
        deactivateLidGuard(reason: reason)
    }

    // 免拔線自動避難切換：切換至校園 Wi-Fi，同時為 Codex 及受控開發軟體保留有線專線豁免權！
    func switchToWifi(reason: String) {
        reportNetworkMutationUnavailable()
    }

    func restoreWiredNetwork(reason: String) {
        reportNetworkMutationUnavailable()
    }

    func applySplitRouting() {
        reportNetworkMutationUnavailable()
    }

    func reportNetworkMutationUnavailable() {
        isSwitchingNetwork = false
        isSplitRoutingEnabled = false
        isAutoWifiFailoverEnabled = false
        isSpeedAutoSwitchEnabled = false
        isMidnightScheduleEnabled = false
        sendSystemNotification(title: "R4.0 安全模式", body: "網路設定修改暫停，請使用 macOS 系統設定手動管理連線。", isCritical: true)
        if popover != nil && popover.isShown { pushDataToWebUI() }
    }

    // 探測單一網卡介面的即時延遲 (ms) 與有效傳輸速率 (Mbps)
    // Legacy speed-race controls are unavailable pending a verified, consented
    // interface-specific benchmark. Ordinary latency probes remain available.
    func evaluateDualNetworkSpeedAndSwitch(forceSpeedBurst: Bool = false, manualTrigger: Bool = false) {
        if manualTrigger {
            measurePingLatency()
            if popover != nil && popover.isShown { pushDataToWebUI() }
        }
    }

    // MARK: - 方向 2: 違規風險防禦與計中黑名單主動預警 (NCHU Security & Blacklist)
    private var lastP2PScanUptime: TimeInterval?
    private var lastPeriodicSaveUptime: TimeInterval?

    func checkP2PHazard() {
        guard isDormNetwork || processObservationVisible else {
            isP2PDetected = false
            p2pAppName = ""
            hasAlertedCurrentP2P = false
            lastP2PScanUptime = nil
            return
        }
        lastP2PScanUptime = ProcessInfo.processInfo.systemUptime
        let p2pKeywords = ["qbittorrent", "transmission", "bitcomet", "thunder", "xunlei", "folx", "deluge", "utorrent", "bittorrent", "webtorrent", "aria2c", "motrix", "biglybt"]
        var foundP2PName: String? = nil
        
        for app in NSWorkspace.shared.runningApplications {
            let name = (app.localizedName ?? "").lowercased()
            let bid = (app.bundleIdentifier ?? "").lowercased()
            for kw in p2pKeywords {
                if name.contains(kw) || bid.contains(kw) {
                    foundP2PName = app.localizedName ?? kw
                    break
                }
            }
            if foundP2PName != nil { break }
        }
        
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let name = foundP2PName {
                self.isP2PDetected = true
                self.p2pAppName = name
                
                if self.isDormNetwork {
                    if !self.hasAlertedCurrentP2P {
                        self.hasAlertedCurrentP2P = true
                        self.sendSystemNotification(
                            title: "🚨 興大宿網違規風險警告！",
                            body: "偵測到可能具有 P2P 功能的軟體（\(name)），不代表已違規。請確認使用情形。", isCritical: true
                        )

                    }
                }
            } else {
                self.isP2PDetected = false
                self.p2pAppName = ""
                self.hasAlertedCurrentP2P = false
            }
            if self.popover.isShown {
                self.pushDataToWebUI()
            }
        }
    }

    func killCurrentP2PApp() {
        sendSystemNotification(title: "P2P 風險提醒", body: "安全模式不會終止程式；請確認應用程式與傳輸用途後自行關閉。", isCritical: true)
    }

    func checkIpBlocklist() {
        // Provider's legacy HTML has no verified IP-specific parser.
        isBlacklisted = false
        blacklistReason = ""
        lastBlacklistCheckTime = "狀態未知：請開啟計中官方頁面核對"
        if popover != nil && popover.isShown { pushDataToWebUI() }
    }

    @objc func systemWillSleep() {
        guard workflowPowerGuard.systemSleep() else { return }
        invalidateNetworkProfileContext()
        interfaceMetadataCache.invalidate()
        clearManualScope()
        campusWiredSelection = nil
        clearCampusWiFiSelection()
        sampledScopes.removeAll()
        isConnected = false
        observationSchedule.reset()
        observedInterfaceRates = [:]
        observedTunnelCandidates = []
        observedAddressEvidence = [:]
        connectionSession.stop()
        lastConnectionSamples = []
        dualStackEvidence = nil
        networkQuality.reset()
        resetQualityEvidence()
        throughputWindow.reset()
        trafficEventDetector.resetContinuity()
        lastPingUptime = nil
        appProbeTimestamp = nil
        topAppConsumers = []
        breakProcessContinuity()
        sampleGapCount = min(sampleGapCount + 1, Int(DailyTrafficLedger.maximumTotal))
        savePersistedState()
        flushProfileLedger()
        scopedAccumulator.reset()
        predictionEngine.reset()
        lastSampleUptime = nil
        pingLatencyMs = -1
        providerObservation = nil
        providerPollGate.invalidate()
    }

    @objc func screensDidSleep() {
        workflowPowerGuard.setDisplaySleeping(true)
    }

    @objc func screensDidWake() {
        workflowPowerGuard.setDisplaySleeping(false)
    }

    @objc func toggleFocusMode() {
        workflowPowerGuard.setFocus(!workflowPowerGuard.focusEnabled)
        if workflowPowerGuard.focusEnabled {
            breakProcessContinuity()
            appProbeTimestamp = nil
            topAppConsumers = []
        }
        providerPollGate.invalidate()
        if popover != nil && popover.isShown { pushDataToWebUI() }
    }

    // Fixed policy timezone; reuse the immutable configuration, not the
    // date value. Clock changes and midnight remain visible on every call.
    private let policyDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "Asia/Taipei")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    func getTodayString() -> String {
        policyDayFormatter.string(from: Date())
    }

    func getRelativeDateLabel(targetDateStr: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        guard let targetDate = formatter.date(from: targetDateStr),
              let todayDate = formatter.date(from: currentDateString) else {
            return targetDateStr
        }
        let diff = Calendar.current.dateComponents([.day], from: targetDate, to: todayDate).day ?? 0
        switch diff {
        case 0: return "今日 (進行中)"
        case 1: return "昨日"
        case 2: return "前天"
        default: return "\(diff) 天前"
        }
    }

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = "🌐 載入中..."
            button.action = #selector(statusBarButtonClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        
        currentDateString = getTodayString()
        loadDisplayPreferences()
        configureNetworkProfiles()
        campusUsageNotice.dailyEnabled = UserDefaults.standard.bool(forKey: campusDailyEnabledKey)
        UNUserNotificationCenter.current().delegate = self
        let showOnboardingOnLaunch = shouldShowOnboarding()
        if let data = UserDefaults.standard.data(forKey: "NetGuard.eventRules"),
           let rules = TrafficEventRules.validatedDecode(data) {
            trafficEventDetector.configure(rules)
        }
        detectActiveNetworkSync()
        loadPersistedState()
        loadObservationRules()
        initHardwareCounters()
        
        setupPopoverUI()
        startPathObservation()
        syncWithTop100Server()
        // Optional process/latency probes start only when their visibility
        // or explicit background-consent policy permits them.
        checkIpBlocklist()
        checkP2PHazard()
        
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screensDidSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screensDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        
        secondTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            autoreleasepool { self?.tickRealtime() }
        }
        secondTimer?.tolerance = 0.1
        
        serverSyncTimer = Timer.scheduledTimer(withTimeInterval: 180.0, repeats: true) { [weak self] _ in
            autoreleasepool { self?.syncWithTop100Server() }
        }
        serverSyncTimer?.tolerance = 5
        
        blacklistCheckTimer = Timer.scheduledTimer(withTimeInterval: 300.0, repeats: true) { [weak self] _ in
            autoreleasepool { self?.checkIpBlocklist() }
        }
        blacklistCheckTimer?.tolerance = 10

        if showOnboardingOnLaunch { openNetworkOnboarding() }
    }

    private var lastObservedPathKey: String?

    private func startPathObservation() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let ifaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.joined(separator: ",")
            let pathKey = "\(path.status)|\(ifaces)|\(path.usesInterfaceType(.wifi))|\(path.usesInterfaceType(.wiredEthernet))|\(path.usesInterfaceType(.cellular))"
            DispatchQueue.main.async {
                guard let self else { return }
                if self.lastObservedPathKey == pathKey { return }
                self.lastObservedPathKey = pathKey
                self.routeEventToken = UUID()
                self.invalidateNetworkProfileContext()
                self.interfaceMetadataCache.invalidate()
                self.clearManualScope()
                self.sampledScopes.removeAll()
                self.scopedAccumulator.reset()
                self.lastSampleUptime = nil
                self.observedInterfaceRates = [:]
                self.currentDownSpeed = 0
                self.currentUpSpeed = 0
                self.predictionEngine.reset()
                self.connectionSession.stop()
                self.lastConnectionSamples = []
                self.dualStackEvidence = nil
                self.observedAddressEvidence = [:]
                self.observationSchedule.networkChanged()
                self.isConnected = false
                self.activeSpeedMeasured = false
                self.networkQuality.reset()
                self.resetQualityEvidence()
                self.throughputWindow.reset()
                self.trafficEventDetector.resetContinuity()
                self.lastPingUptime = nil
                self.pingLatencyMs = -1
                self.providerObservation = nil
                self.providerPollGate.invalidate()
            }
        }
        pathMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "NetGuard.path-observer"))
    }

    private func breakProcessContinuity() {
        processUsage.breakContinuity()
        managementModel.recentProcessRates = []
        agentUsage.breakContinuity()
        agentHistoryUsage.breakContinuity()
        agentHistoryDate = nil
        agentHistoryUptime = nil
        processHistoryUsage.breakContinuity()
        processHistoryLastDate = nil
        processHistoryLastUptime = nil
        processObservationToken = UUID()
        appProbeTimestamp = nil
        topAppConsumers = []
    }

    private func setProcessHistoryEnabled(_ enabled: Bool) {
        guard !processHistoryBusy, enabled != processHistoryEnabled else { return }
        breakProcessContinuity()
        processHistoryEnabled = enabled
        processHistoryUsage = ProcessUsageAccumulator()
        processHistorySession = UUID()
        processHistoryDay = nil
        processHistoryHour = nil
        managementModel.historyEnabled = enabled
        managementModel.historyStatus = enabled ? "已啟用本次執行的本機程序歷史" : "已停止新增紀錄；既有資料仍保留"
        if enabled { reloadProcessHistory() }
    }

    private func beginProcessHistoryOperation() -> Bool {
        guard !processHistoryBusy, !historyBundleBusy else { return false }
        processHistoryBusy = true
        managementModel.historyBusy = true
        return true
    }

    private func finishProcessHistoryOperation(message: String, days: [ProcessHistoryDay]?) {
        processHistoryBusy = false
        managementModel.historyBusy = false
        managementModel.historyStatus = message
        if let days { managementModel.historyDays = days }
    }

    private func reloadProcessHistory() {
        guard beginProcessHistoryOperation() else { return }
        let store = processHistoryStore
        let now = Date()
        let today = ProcessHistoryStore.hour(at: now).day
        let yesterday = ProcessHistoryStore.hour(at: now.addingTimeInterval(-86400)).day
        processHistoryQueue.async { [weak self] in
            let days = try? [today, yesterday].map { try store.read(day: $0) }
            DispatchQueue.main.async {
                self?.finishProcessHistoryOperation(
                    message: days == nil ? "歷史資料讀取失敗；未覆寫檔案" : "已讀取本機歷史",
                    days: days ?? [])
            }
        }
    }

    private func setProcessHistoryRetention(_ days: Int) {
        guard !processHistoryBusy, [7, 30, 90].contains(days) else { return }
        processHistoryRetention = days
        managementModel.historyRetention = days
        managementModel.historyStatus = "保留期限已設定；下次成功儲存後清理逾期紀錄"
    }

    private func deleteProcessHistory() {
        guard !processHistoryBusy, !historyBundleBusy else {
            managementModel.historyStatus = "有其他歷史作業執行中；本次未刪除，請完成後重新確認"
            return
        }
        setProcessHistoryEnabled(false)
        guard beginProcessHistoryOperation() else { return }
        // Disable future writes and invalidate in-flight sampling before deletion.
        breakProcessContinuity()
        let store = processHistoryStore
        processHistoryQueue.async { [weak self] in
            let count = try? store.removeAllHistory()
            DispatchQueue.main.async {
                self?.finishProcessHistoryOperation(
                    message: count.map { "已刪除 \($0) 日程序歷史；記錄維持關閉" } ?? "刪除未完全成功，請重新讀取確認",
                    days: [])
            }
        }
    }

    private func setAgentHistoryEnabled(_ enabled: Bool) {
        guard !managementModel.agentHistoryBusy else { return }
        managementModel.agentHistoryEnabled = enabled
        agentHistoryUsage = ProcessUsageAccumulator()
        agentHistorySession = UUID()
        agentHistoryKey = nil
        agentHistoryDate = nil
        agentHistoryUptime = nil
        managementModel.agentHistoryStatus = enabled ? "已允許本次執行保存 AI 工具分類" : "停止保存；既有資料保留"
    }

    private func agentHistoryOperation(delete: Bool = false) {
        guard !managementModel.agentHistoryBusy, !historyBundleBusy else { return }
        if delete { setAgentHistoryEnabled(false) }
        managementModel.agentHistoryBusy = true
        let store = agentHistoryStore
        agentHistoryQueue.async { [weak self] in
            let days: [ProcessHistoryDay]?
            do {
                if delete { try store.removeAll() }
                days = try store.readRecent()
            } catch { days = nil }
            DispatchQueue.main.async {
                guard let self else { return }
                self.managementModel.agentHistoryBusy = false
                self.managementModel.agentHistoryDays = days ?? []
                self.managementModel.agentHistoryStatus = days == nil ? "AI 歷史操作失敗" : (delete ? "已刪除本機 AI 歷史" : "已讀取最近七日觀測")
            }
        }
    }

    private func recordAgentHistory(_ counters: [ProcessCounter]?, date: Date, uptime: TimeInterval) {
        guard managementModel.agentHistoryEnabled else { return }
        guard !managementModel.agentHistoryBusy, !historyBundleBusy else {
            agentHistoryUsage.breakContinuity()
            agentHistoryDate = nil
            agentHistoryUptime = nil
            return
        }
        let hour = ProcessHistoryStore.hour(at: date)
        let key = hour.day + "-" + String(hour.hour)
        let discontinuity = agentHistoryDate.map { prior in
            guard let last = agentHistoryUptime else { return true }
            return uptime <= last || abs(date.timeIntervalSince(prior) - (uptime - last)) > 2
        } ?? false
        if agentHistoryKey != key || discontinuity {
            agentHistoryUsage = ProcessUsageAccumulator()
            agentHistorySession = UUID()
            agentHistoryKey = key
        }
        agentHistoryDate = date
        agentHistoryUptime = uptime
        let prior = agentHistoryUsage.report().measuredIntervals
        agentHistoryUsage.ingest(counters, uptime: uptime)
        let report = agentHistoryUsage.report()
        guard report.measuredIntervals > prior else { return }
        do {
            let rows = try report.rows.map { try ProcessHistoryRow(name: $0.name, download: $0.received, upload: $0.sent) }
            let bucket = try ProcessHistoryBucket(session: agentHistorySession, hour: hour.hour,
                intervals: report.measuredIntervals, rows: rows, limited: report.capacityReached)
            let store = agentHistoryStore
            managementModel.agentHistoryBusy = true
            agentHistoryQueue.async { [weak self] in
                var message = "AI 觀測增量已儲存"
                var days: [ProcessHistoryDay]?
                do {
                    try store.save(day: hour.day, bucket: bucket)
                    do { try store.prune() } catch { message += "；清理逾期資料失敗" }
                    do { days = try store.readRecent() } catch { message += "；讀取失敗"; days = [] }
                } catch { message = "AI 歷史寫入失敗" }
                let result = days, status = message
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.managementModel.agentHistoryBusy = false
                    if let result { self.managementModel.agentHistoryDays = result }
                    self.managementModel.agentHistoryStatus = status
                }
            }
        } catch { managementModel.agentHistoryStatus = "AI 歷史資料無法驗證" }
    }

    private func recordProcessHistory(_ counters: [ProcessCounter]?, date: Date, uptime: TimeInterval) {
        guard processHistoryEnabled else { return }
        // Bound the queue to one operation; do not bridge an interval skipped by I/O.
        guard !processHistoryBusy, !historyBundleBusy else {
            processHistoryUsage.breakContinuity()
            processHistoryLastDate = nil
            processHistoryLastUptime = nil
            return
        }
        let key = ProcessHistoryStore.hour(at: date)
        let clockChanged = processHistoryLastDate.map { oldDate in
            guard let oldUptime = processHistoryLastUptime else { return true }
            let elapsed = uptime - oldUptime
            return elapsed <= 0 || abs(date.timeIntervalSince(oldDate) - elapsed) > 2
        } ?? false
        if key.day != processHistoryDay || key.hour != processHistoryHour || clockChanged {
            processHistoryUsage = ProcessUsageAccumulator()
            processHistorySession = UUID()
            processHistoryDay = key.day
            processHistoryHour = key.hour
        }
        processHistoryLastDate = date
        processHistoryLastUptime = uptime
        let prior = processHistoryUsage.report().measuredIntervals
        processHistoryUsage.ingest(counters, uptime: uptime)
        let report = processHistoryUsage.report()
        guard report.measuredIntervals > prior else { return }
        do {
            let rows = try report.rows.map { try ProcessHistoryRow(name: $0.name, download: $0.received, upload: $0.sent) }
            let bucket = try ProcessHistoryBucket(session: processHistorySession, hour: key.hour,
                intervals: report.measuredIntervals, rows: rows, limited: report.capacityReached)
            guard beginProcessHistoryOperation() else { return }
            let store = processHistoryStore
            let retention = processHistoryRetention
            let now = Date()
            let today = ProcessHistoryStore.hour(at: now).day
            let yesterday = ProcessHistoryStore.hour(at: now.addingTimeInterval(-86400)).day
            processHistoryQueue.async { [weak self] in
                var message = "已儲存可辨識的程序增量"
                var days: [ProcessHistoryDay]?
                do {
                    try store.save(day: key.day, bucket: bucket)
                    do { try store.prune(keepingDays: retention, now: now) }
                    catch { message = "增量已儲存；逾期紀錄清理未完全成功" }
                    do { days = try [today, yesterday].map { try store.read(day: $0) } }
                    catch { message += "；歷史讀取失敗"; days = [] }
                } catch {
                    message = "程序歷史寫入失敗；尚未確認最新增量已保存"
                }
                let resultMessage = message
                let resultDays = days
                DispatchQueue.main.async {
                    self?.finishProcessHistoryOperation(message: resultMessage, days: resultDays)
                }
            }
        } catch {
            managementModel.historyStatus = "程序歷史寫入失敗；尚未確認最新增量已保存"
        }
    }

    private var processObservationVisible: Bool {
        popover?.isShown == true || centerManagementVisible
    }

    private var centerVisible: Bool { managementWindowController?.window?.isVisible == true }
    private var centerManagementVisible: Bool { centerVisible && centerNavigation.page.usesManagement }

    private func syncVisibleCenter() {
        guard centerVisible else { return }
        switch centerNavigation.page {
        case .overview: updateQuickPanel()
        case .settings: syncSettingsModel()
        case .history: break
        default: syncManagementModel()
        }
    }

    private var processObservationAllowed: Bool {
        workflowPowerGuard.allowsOptionalProbes && (processObservationVisible || processBackgroundEnabled)
    }

    private func setProcessBackgroundEnabled(_ enabled: Bool) {
        guard enabled != processBackgroundEnabled else { return }
        breakProcessContinuity()
        processBackgroundEnabled = enabled
        syncManagementModel()
    }

    private var processObservationStatus: String {
        if workflowPowerGuard.systemSleeping { return "系統休眠：程序觀測暫停" }
        if workflowPowerGuard.focusEnabled { return "重要工作模式：程序觀測暫停" }
        if processBackgroundEnabled { return "本次執行允許背景採樣；非完整全天紀錄" }
        if processObservationVisible { return "面板開啟期間採樣" }
        return "面板關閉：程序觀測暫停"
    }

    private func scheduleObservations(at uptime: TimeInterval) {
        let visible = processObservationVisible
        let observing = processObservationAllowed
        if !observing && processUsageWasVisible { breakProcessContinuity() }
        processUsageWasVisible = observing
        let busy = activeSpeedMeasured && max(currentDownSpeed, currentUpSpeed) >= 128 * 1024
        if !isDetectingNetwork && observationSchedule.takeRoute(now: uptime, visible: visible) {
            detectActiveNetwork()
        }
        let allowed = workflowPowerGuard.allowsOptionalProbes
        if !pingInFlight && isConnected &&
            observationSchedule.takePing(now: uptime, visible: visible, busy: busy, allowed: allowed) {
            measurePingLatency()
        }
        if !appProbeInFlight &&
            observationSchedule.takeApps(now: uptime, visible: visible, busy: busy, allowed: allowed, backgroundEnabled: processBackgroundEnabled) {
            inspectTopAppConsumers()
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let bundled = Bundle.main.url(forResource: "popover", withExtension: "html")?.standardizedFileURL
        let requested = navigationAction.request.url?.standardizedFileURL
        decisionHandler(navigationAction.targetFrame?.isMainFrame == true &&
                        requested?.isFileURL == true && requested == bundled ? .allow : .cancel)
    }

    func setupPopoverUI() {
        popover = NSPopover()
        popover.appearance = dashboardAppearance.native
        let availableHeight = NSScreen.main?.visibleFrame.height ?? 650
        let panelHeight = max(280, min(570, availableHeight - 70))
        popover.contentSize = NSSize(width: 380, height: panelHeight)
        popover.behavior = .transient
        webView = nil
        // Defer both panel implementations until the first user opening.
        // Background traffic accounting does not require a renderer.
    }

    private func preparePopoverContent() {
        guard popover.contentViewController == nil else { return }
        let panelHeight = popover.contentSize.height
        if nativePanelEnabled {
            webView = nil
            popover.contentViewController = NSHostingController(rootView: QuickPanel(
                model: quickPanelModel,
                refresh: { [weak self] in self?.manualRefresh() },
                toggleFocus: { [weak self] in self?.toggleFocusMode() },
                toggleAlerts: { [weak self] in self?.handleToggleAlert(); self?.pushDataToWebUI() },
                openHistory: { [weak self] in self?.openHistoryAnalytics() },
                openSettings: { [weak self] in self?.openNativeSettings() },
                openManagement: { [weak self] in self?.openManagementCenter() },
                openAdvanced: { [weak self] in self?.switchPanel(native: false) },
                profiles: networkProfiles,
                campusNotice: campusUsageNotice,
                notifyCampusUsage: { [weak self] in self?.sendCampusUsageNow() },
                classifyCampusUsage: { [weak self] scope in self?.setManualScope(scope) },
                openCampusUsage: { [weak self] in self?.openCampusUsage() }
            ))
            return
        }
        
        let config = WKWebViewConfiguration()
        let controller = WKUserContentController()
        controller.add(ScriptHandler(app: self), name: "nativeApp")
        config.userContentController = controller
        config.websiteDataStore = .nonPersistent()
        
        let vc = NSViewController()
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 380, height: panelHeight), configuration: config)
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        vc.view = webView
        popover.contentViewController = vc
        
        guard let htmlURL = Bundle.main.url(forResource: "popover", withExtension: "html") else {
            webView.loadHTMLString("<p>NetGuard: missing bundled interface.</p>", baseURL: nil)
            return
        }
        webView.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL)
    }

    private func currentNetworkBudget(includeForecast: Bool = false) -> CurrentNetworkBudget? {
        guard isConnected, workflowPowerGuard.allowsSampling,
              let candidate = manualScopeCandidate(), profileCandidate?.matches(candidate) == true,
              let profile = currentSavedProfile(for: candidate),
              profile.id == networkProfiles.matchedProfileID else { return nil }
        let day = getTodayString()
        let month = String(day.prefix(7))
        let usage = networkProfiles.usage[profile.id].flatMap { $0.month == month ? $0 : nil }
        var budget = CurrentNetworkBudget(name: profile.alias,
            limit: profile.monthlyBudgetGB.map { $0 * 1_000_000_000 },
            used: usage?.total,
            unavailable: networkProfiles.ledgerUnavailable || clockHeld || persistenceBlocked || accountingOverflow)
        guard includeForecast, !budget.unavailable, budget.limit != nil, let usage else { return budget }

        let now = ProcessInfo.processInfo.systemUptime
        let fresh = lastSampleUptime.map { now >= $0 && now - $0 <= 5 } ?? false
        if activeSpeedMeasured && fresh {
            let points = throughputWindow.recent(at: now)
            budget.observedBytesPerSecond = PredictionEngine.stableRecentRate(points)
        }

        let forecastDate = Date()
        let key = month + profile.id
        if priorForecastHistory?.key != key {
            let previousMonth: String? = {
                let fields = month.split(separator: "-")
                guard fields.count == 2, let year = Int(fields[0]), let number = Int(fields[1]) else { return nil }
                return String(format: "%04d-%02d", number == 1 ? year - 1 : year, number == 1 ? 12 : number - 1)
            }()
            let previous = previousMonth.flatMap {
                (try? ProfileTrafficLedger(directory: profileLedgerDirectory, month: $0))?.reading(profileID: profile.id)
            }
            priorForecastHistory = (key, previous?.days ?? [])
        }
        budget.monthlyProjection = MonthlyTrafficProjection.estimate(
            days: usage.days + (priorForecastHistory?.days ?? []), used: usage.total, at: forecastDate)
        return budget
    }

    func updateQuickPanel() {
        let scope = sampledScopes[activeInterface] ?? .unknown
        let compatible = (scope == .dorm && isDormNetwork) || (scope == .campusWifi && isCampusWifi)
        let (_, dl, ul) = getEffectiveUsedBytes()
        _ = TrafficHistoryManager.shared.loadHistory()
        let finding = DiagnosticsEngine.findings(DiagnosticInput(
            connected: isConnected, scope: scope,
            persistenceHealthy: !persistenceBlocked && TrafficHistoryManager.shared.healthy && !persistenceStatus.contains("失敗"),
            sampleGapCount: sampleGapCount,
            providerFresh: providerObservation?.isUsableRanking(for: getTodayString(), now: Date()) == true
        )).first
        let now = ProcessInfo.processInfo.systemUptime
        let fresh = lastSampleUptime.map { now >= $0 && now - $0 <= 5 } ?? false
        let speed = activeSpeedMeasured && fresh && workflowPowerGuard.allowsSampling
            ? "↓ " + formatSpeed(currentDownSpeed) + "   ↑ " + formatSpeed(currentUpSpeed) : "未量測"
        let nonQuota = nonQuotaUsageDisplay()
        let pingFresh = lastPingUptime.map { now >= $0 && now - $0 <= 120 } ?? false
        let budget = currentNetworkBudget(includeForecast: true)
        let diagnostic = finding == .scopeUnknown && budget != nil
            ? "已辨識個人網路；宿網與校園 Wi-Fi 分類尚未確認。"
            : finding?.summary ?? "狀態未知"
        let context = DashboardContext(
            externalDownload: nonQuota?.kind == .external ? nonQuota?.totals.received : nil,
            externalUpload: nonQuota?.kind == .external ? nonQuota?.totals.sent : nil,
            interfaceName: isConnected && workflowPowerGuard.allowsSampling && !activeInterface.isEmpty ? activeInterface : nil,
            latency: isConnected && pingFresh && pingLatencyMs >= 0 && workflowPowerGuard.allowsOptionalProbes
                ? String(format: "最近量測延遲 %.1f ms", pingLatencyMs) : "延遲未量測或已過期",
            rateUnit: rateDisplayUnit,
            aggregateUsage: nonQuota?.kind == .allObserved ? nonQuota?.totals : nil,
            networkLabel: networkProfiles.alias ?? networkProfiles.ssid,
            ssid: networkProfiles.ssid,
            campusUsage: campusDailyUsage(),
            canClassifyCurrentNetwork: scope == .unknown && manualScopeCandidate() != nil,
            currentBudget: budget)
        if quickPanelModel.context != context { quickPanelModel.context = context }
        let state = QuickPanelState(networkName: scope == .unknown ? "網路歸屬未確認" : networkTypeName,
            connectionKnown: isConnected && workflowPowerGuard.allowsSampling,
            scope: compatible && hasLocalScopeEvidence(scope) ? scope : .unknown,
            received: dl, sent: ul, receiveLimit: dlQuotaBytes, sendLimit: ulQuotaBytes,
            speedText: speed, diagnostic: diagnostic, forecast: forecastPresentation().message,
            provider: providerStatusText, focusEnabled: workflowPowerGuard.focusEnabled, alertsEnabled: isAlertEnabled,
            throughput: activeSpeedMeasured && fresh && workflowPowerGuard.allowsSampling ? throughputWindow.recent(at: now) : [])
        if quickPanelModel.state != state { quickPanelModel.state = state }
    }

    func switchPanel(native: Bool, show: Bool = true) {
        guard nativePanelEnabled != native else { return }
        popover?.performClose(nil)
        nativePanelEnabled = native
        setupPopoverUI()
        syncSettingsModel()
        if show, let button = statusItem.button {
            preparePopoverContent()
            pushDataToWebUI()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    @objc func openHistoryAnalytics() { openCenter(.history) }

    private func loadCenterHistory() {
        let manager = TrafficHistoryManager.shared
        let records: [HistoryDay]
        let scopedRecords: [NetworkScope: [HistoryDay]]
        let healthy: Bool
        do {
            let all = try manager.analyticsRecords()
            let byScope = try Dictionary(uniqueKeysWithValues: NetworkScope.allCases.map { scope in
                (scope, try manager.analyticsRecords(scope: scope))
            })
            records = all
            scopedRecords = byScope
            healthy = manager.healthy
        } catch {
            records = []
            scopedRecords = [:]
            healthy = false
        }
        centerNavigation.history = CenterHistorySnapshot(records: records, scopedRecords: scopedRecords,
            today: getTodayString(), healthy: healthy)
    }

    private func startConnectionSession(label: String, text: String) {
        guard connectionSession.reading()?.stopped != false else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let fresh = lastSampleUptime.map { now >= $0 && now - $0 <= 5 } ?? false
        let matches = lastConnectionSamples.filter { $0.counters.interfaceID == activeInterface }
        guard isConnected, workflowPowerGuard.allowsSampling, fresh, activeSpeedMeasured,
              matches.count == 1, let sample = matches.first,
              let gb = UInt64(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              connectionSession.begin(label: label, gigabytes: gb, sample: sample) else {
            managementModel.connectionSessionStatus = "請確認目前實體網卡已有連續採樣，並輸入有效名稱及整數 GB"
            return
        }
        connectionSessionID = UUID()
        pendingConnectionRecord = nil
        managementModel.connectionSessionStatus = "已開始；首個採樣區間不納入用量"
        syncManagementModel()
    }

    private func stopConnectionSession() {
        connectionSession.stop()
        syncManagementModel()
    }

    private func loadConnectionArchive() {
        performConnectionArchiveOperation(message: "已讀取連線紀錄") { _ in }
    }

    private func saveConnectionArchive() {
        guard !connectionArchiveBusy, let reading = connectionSession.reading(),
              reading.stopped, reading.intervals > 0 else { return }
        if pendingConnectionRecord == nil {
            pendingConnectionRecord = try? SavedConnectionSession(id: connectionSessionID,
                label: reading.label, savedAt: Date(), received: reading.received,
                sent: reading.sent, limitBytes: reading.limitBytes, intervals: reading.intervals)
        }
        guard let row = pendingConnectionRecord else {
            managementModel.connectionArchiveStatus = "連線紀錄無法驗證"
            return
        }
        performConnectionArchiveOperation(message: "已保存連線紀錄") { store in
            try store.save(row)
        }
    }

    private func deleteConnectionArchive(id: UUID) {
        performConnectionArchiveOperation(message: "已刪除指定連線紀錄") { store in
            try store.remove(id: id)
        }
    }

    private func performConnectionArchiveOperation(message: String,
        operation: @escaping @Sendable (ConnectionHistoryStore) throws -> Void) {
        guard !connectionArchiveBusy, !historyBundleBusy else {
            managementModel.connectionArchiveStatus = "另一項紀錄操作尚未完成；本次未執行"
            return
        }
        connectionArchiveBusy = true
        managementModel.connectionArchiveBusy = true
        let store = connectionArchive
        connectionArchiveQueue.async { [weak self] in
            let rows: [SavedConnectionSession]?
            let status: String
            do {
                try operation(store)
                rows = try store.read()
                status = message
            } catch {
                rows = nil
                status = "連線紀錄操作失敗或結果未確認；請重新讀取"
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.connectionArchiveBusy = false
                self.managementModel.connectionArchiveBusy = false
                self.managementModel.connectionArchiveStatus = status
                self.managementModel.connectionArchiveRows = rows ?? []
            }
        }
    }

    private func performEventArchiveOperation(message: String,
        operation: @escaping @Sendable (TrafficEventArchive) throws -> Void) {
        guard !eventArchiveBusy, !historyBundleBusy else {
            managementModel.eventArchiveStatus = "歷史備份或事件作業進行中；本次未執行"
            return
        }
        eventArchiveBusy = true
        managementModel.eventArchiveBusy = true
        let store = eventArchive
        eventArchiveQueue.async { [weak self] in
            let rows: [TrafficObservationEvent]?
            let status: String
            do {
                try operation(store)
                rows = try store.read()
                status = message
            } catch {
                rows = nil
                status = "事件紀錄操作失敗或未確認；請重新讀取"
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.eventArchiveBusy = false
                self.managementModel.eventArchiveBusy = false
                self.managementModel.eventArchiveStatus = status
                self.managementModel.eventArchiveRows = rows ?? []
            }
        }
    }

    private func setEventNotifications(_ enabled: Bool) {
        eventNotificationToken = UUID()
        let token = eventNotificationToken
        managementModel.eventNotificationsEnabled = false
        managementModel.eventNotificationBusy = enabled
        managementModel.eventNotificationStatus = enabled ? "等待 macOS 通知授權" : "本次執行已關閉通知"
        guard enabled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { [weak self] granted, error in
            let accepted = granted && error == nil
            DispatchQueue.main.async {
                guard let self, self.eventNotificationToken == token else { return }
                self.managementModel.eventNotificationBusy = false
                self.managementModel.eventNotificationsEnabled = accepted
                self.managementModel.eventNotificationStatus = accepted ? "已授權本次執行；整體與程序事件各每 120 秒最多提醒一次" : "未取得通知授權；請檢查 macOS 通知設定"
            }
        }
    }

    private func notifyNewTrafficEvent(_ event: TrafficObservationEvent, uptime: TimeInterval) {
        guard managementModel.eventNotificationsEnabled, workflowPowerGuard.allowsOptionalProbes,
              eventNotificationGate.reserve(event, uptime: uptime) else { return }
        sendEventNotification(id: event.id, title: event.kind.title,
            body: String(format: "本機觀測合計速率 %.2f MiB/s。請確認傳輸用途。", (event.bytesPerSecond ?? 0) / 1_048_576))
    }

    private func notifyHighProcessUsage(_ rate: ProcessIntervalRate, uptime: TimeInterval) {
        let id = UUID()
        guard managementModel.eventNotificationsEnabled, processObservationAllowed,
              processNotificationGate.reserve(id: id, uptime: uptime) else { return }
        let body = rate.name + String(format: " · 下載 %.2f、上傳 %.2f MiB/s。請檢查 App 是否正在下載、同步或備份。",
                                     rate.download / 1_048_576, rate.upload / 1_048_576)
        sendEventNotification(id: id, title: "程序持續高流量", body: body,
                              processToken: processObservationToken)
    }

    private func sendEventNotification(id: UUID, title: String, body: String, processToken: UUID? = nil) {
        let token = eventNotificationToken
        let generation = workflowPowerGuard.generation
        let route = routeEventToken
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            DispatchQueue.main.async {
                guard let self, self.eventNotificationToken == token,
                      self.managementModel.eventNotificationsEnabled,
                      self.workflowPowerGuard.generation == generation,
                      self.workflowPowerGuard.allowsOptionalProbes,
                      self.routeEventToken == route,
                      processToken.map({ $0 == self.processObservationToken && self.processObservationAllowed }) ?? true
                else { return }
                guard allowed else {
                    self.managementModel.eventNotificationsEnabled = false
                    self.managementModel.eventNotificationStatus = "系統通知授權已不可用；本次通知已關閉"
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = "NetGuard · " + title
                content.body = body
                let request = UNNotificationRequest(identifier: "netguard.event." + id.uuidString, content: content, trigger: nil)
                center.add(request) { [weak self] error in
                    let accepted = error == nil
                    DispatchQueue.main.async {
                        guard let self, self.eventNotificationToken == token else { return }
                        self.managementModel.eventNotificationStatus = accepted ? "系統已接受通知請求；不保證顯示" : "通知請求失敗；冷卻期間不重試"
                    }
                }
            }
        }
    }

    private func configureTrafficEvents(_ rules: TrafficEventRules) {
        guard let data = try? JSONEncoder().encode(rules),
              let validated = TrafficEventRules.validatedDecode(data) else { return }
        if trafficEventDetector.rules != validated { processUsage.breakContinuity() }
        trafficEventDetector.configure(validated)
        UserDefaults.standard.set(data, forKey: "NetGuard.eventRules")
        syncManagementModel()
    }

    func syncManagementModel() {
        if managementModel.eventRules != trafficEventDetector.rules {
            managementModel.eventRules = trafficEventDetector.rules
        }
        let session = connectionSession.reading()
        if managementModel.connectionSession != session { managementModel.connectionSession = session }
        if session?.stopped == true {
            managementModel.connectionSessionStatus = "本次計量已停止；重新開始將建立新紀錄"
        }
        let now = ProcessInfo.processInfo.systemUptime
        let connected = isConnected && workflowPowerGuard.allowsSampling
        let scope = sampledScopes[activeInterface] ?? .unknown
        let recent = processObservationAllowed ? Array(processUsage.recentRates(at: now).prefix(5)) : []
        if managementModel.recentProcessRates != recent { managementModel.recentProcessRates = recent }
        let rows = (processObservationAllowed ? topAppConsumers : []).compactMap { item -> ProcessSampleRow? in
            guard let bytes = UInt64(exactly: item.bytes) else { return nil }
            return ProcessSampleRow(name: item.name, bytes: bytes)
        }
        _ = TrafficHistoryManager.shared.loadHistory()
        let input = DiagnosticInput(connected: connected, scope: scope,
            persistenceHealthy: !persistenceBlocked && TrafficHistoryManager.shared.healthy && !persistenceStatus.contains("失敗"),
            sampleGapCount: sampleGapCount,
            providerFresh: providerObservation?.isUsableRanking(for: getTodayString(), now: Date()) == true)
        let latency = networkQuality.summary(at: now)
        let latencyStatus = latency.map { String(format: "延遲中位數 %.1f ms · 相鄰探測平均變動 %.1f ms（%d 筆）", $0.medianMilliseconds, $0.meanChangeMilliseconds, $0.sampleCount) } ?? networkQuality.state(at: now).description
        let echo = connected ? echoWindow.summary(at: now) : nil
        let echoStatus = echo.map { String(format: "ICMP %@ · 回覆 %d/%d · 未回覆 %.0f%%（近期探測）", echoTarget ?? "未知目標", $0.received, $0.sent, $0.lossFraction * 100) } ?? "ICMP 樣本不足、失敗或過期"
        let dnsFresh = dnsObservedAt.map { now >= $0 && now - $0 <= 120 } ?? false
        let dnsStatus: String
        if !connected { dnsStatus = "DNS 未量測：連線未確認" }
        else if dnsInFlight { dnsStatus = "DNS 探測執行中" }
        else if dnsFresh, let reading = dnsReading {
            dnsStatus = "dig 回應：" + reading.status + " · " + String(reading.milliseconds) + " ms"
        } else if dnsFresh && dnsAttempted { dnsStatus = "DNS 探測失敗或輸出無法驗證" }
        else { dnsStatus = "DNS 未量測或結果過期" }
        if diagnosisRequested && !diagnosisFinished {
            let dns: ConnectionAdvice.DNS
            if !dnsFresh { dns = .unmeasured }
            else if dnsReading?.status == "NOERROR" { dns = .replied }
            else { dns = .unsuccessful }
            let advice = ConnectionAdvice.evaluate(connected: connected,
                probesAllowed: workflowPowerGuard.allowsOptionalProbes, running: dnsInFlight || pingInFlight || wifiSignalReadBusy,
                defaultWiFiRSSI: defaultWiFiRSSI, echoLoss: diagnosisEcho?.lossFraction,
                latency: diagnosisEcho?.averageMilliseconds, dns: dns)
            if managementModel.diagnosis != advice { managementModel.diagnosis = advice }
            diagnosisFinished = advice != .running
        }
        let rateFresh = lastSampleUptime.map { now >= $0 && now - $0 <= 5 } ?? false
        let snapshot = ManagementSnapshot(scopes: sampledScopes, defaultInterface: activeInterface,
            connectionKnown: connected, latencyStatus: connected ? latencyStatus : "延遲未量測",
            processRows: rows, processAge: appProbeTimestamp.map { now - $0 },
            focusEnabled: workflowPowerGuard.focusEnabled, diagnosticInput: input, providerStatus: providerStatusText,
            rates: rateFresh && workflowPowerGuard.allowsSampling ? observedInterfaceRates : [:],
            tunnelCandidates: workflowPowerGuard.allowsSampling && rateFresh ? observedTunnelCandidates : [],
            sessionUsage: processUsage.report(), echoStatus: echoStatus, dnsStatus: dnsStatus,
            agentUsage: agentUsage.report(), processBackgroundEnabled: processBackgroundEnabled,
            processObservationStatus: processObservationStatus,
            routeEvidence: workflowPowerGuard.allowsSampling ? dualStackEvidence : nil, evidenceUptime: now,
            addressEvidence: workflowPowerGuard.allowsSampling && rateFresh ? observedAddressEvidence : [:],
            trafficEvents: trafficEventDetector.recent())
        if managementModel.snapshot != snapshot { managementModel.snapshot = snapshot }
        let ledgerStatus: String
        if alertLedgerBlockedDay == currentDateString {
            ledgerStatus = "提醒紀錄無法驗證，暫停今日自動提醒"
        } else if persistenceBlocked || persistenceStatus.contains("失敗") {
            ledgerStatus = "本機寫入異常，無法保證跨重啟去重"
        } else {
            ledgerStatus = "提醒等級隨每日紀錄保存；不是通知送達證明"
        }
        let ruleInput = ObservationRuleInput(
            scope: connected && scope != .unknown ? scope : nil,
            quotaTier: localQuotaAssessment()?.tier,
            connected: connected ? true : nil, focusEnabled: workflowPowerGuard.focusEnabled)
        let preview = observationRules.map { ObservationRuleEngine.preview($0, input: ruleInput) }
        let automation = AutomationSnapshot(alertsEnabled: isAlertEnabled,
            focusEnabled: workflowPowerGuard.focusEnabled, sleeping: workflowPowerGuard.systemSleeping,
            assessment: localQuotaAssessment(), ledger: quotaAlertLedger,
            day: currentDateString, ledgerStatus: ledgerStatus,
            rules: observationRules, rulePreview: preview, ruleStorageStatus: observationRuleStatus)
        if managementModel.automation != automation { managementModel.automation = automation }
    }

    private func measureExperimentalFlow(_ transport: FlowTransport) {
        guard !managementModel.flowBusy else { return }
        guard workflowPowerGuard.allowsOptionalProbes else {
            managementModel.flowReading = nil
            managementModel.flowStatus = "重要工作模式或休眠中，未執行"
            return
        }
        let generation = workflowPowerGuard.generation
        let route = routeEventToken
        managementModel.flowReading = nil
        managementModel.flowBusy = true
        managementModel.flowStatus = "正在進行一次性連線差分觀測"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let reading = HostProbeCheck.measureFlow(transport: transport)
            DispatchQueue.main.async {
                guard let self else { return }
                self.managementModel.flowBusy = false
                guard self.workflowPowerGuard.generation == generation, self.routeEventToken == route,
                      self.workflowPowerGuard.allowsOptionalProbes,
                      self.centerVisible, self.centerNavigation.page == .network else {
                    self.managementModel.flowStatus = "觀測期間狀態改變，結果已捨棄"
                    return
                }
                self.managementModel.flowReading = reading
                self.managementModel.flowStatus = reading.totals == nil ? "未取得可匹配的有效流量證據" : "一次性觀測完成（非完整網路用量）"
            }
        }
    }

    private func shouldShowOnboarding() -> Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: onboardingPreference) == nil {
            let alreadyUsed = FileManager.default.fileExists(atPath: stateFilePath) ||
                defaults.object(forKey: "NetGuard.networkProfiles") != nil
            defaults.set(alreadyUsed, forKey: onboardingPreference)
        }
        return !defaults.bool(forKey: onboardingPreference)
    }

    @objc func openNetworkOnboarding() {
        popover?.performClose(nil)
        if onboardingWindow == nil {
            let content = NSHostingController(rootView: NetworkOnboardingView(profiles: networkProfiles,
                saveCurrentBudget: { [weak self] token, id, budget in
                    self?.saveOnboardingBudget(token: token, profileID: id, budget: budget) ?? false
                },
                finish: { [weak self] in self?.onboardingWindow?.window?.performClose(nil) }))
            let initialSize = NSSize(width: 480, height: 430)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: initialSize),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "NetGuard · 首次使用引導"
            window.contentViewController = content
            window.contentMinSize = NSSize(width: 360, height: 300)
            window.setContentSize(initialSize)
            content.view.frame = NSRect(origin: .zero, size: initialSize)
            window.appearance = dashboardAppearance.native
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            onboardingWindow = NSWindowController(window: window)
        }
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow?.showWindow(nil)
        onboardingWindow?.window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === onboardingWindow?.window else { return }
        UserDefaults.standard.set(true, forKey: onboardingPreference)
        onboardingWindow = nil
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        openNativeManagement()
        return false
    }

    @objc func openCampusUsage() {
        popover?.performClose(nil)
        if campusUsageWindow == nil {
            let content = NSHostingController(rootView: CampusUsageWindowView(model: quickPanelModel,
                notice: campusUsageNotice,
                notify: { [weak self] in self?.sendCampusUsageNow() },
                configure: { [weak self] in self?.classifyConnectedCampusLinks() },
                enableWiFiNames: { [weak self] in
                    guard let self else { return }
                    if self.networkProfiles.enabled { self.requestWiFiNamePermission() }
                    else { self.setWiFiNamesEnabled(true) }
                },
                openSettings: { [weak self] in self?.openNativeSettings() }))
            let size = NSSize(width: 620, height: 490)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "NetGuard · 今日網路用量"
            window.contentViewController = content
            window.contentMinSize = NSSize(width: 360, height: 340)
            window.setContentSize(size)
            content.view.frame = NSRect(origin: .zero, size: size)
            window.isReleasedWhenClosed = false
            window.appearance = dashboardAppearance.native
            window.center()
            campusUsageWindow = NSWindowController(window: window)
        }
        updateQuickPanel()
        NSApp.activate(ignoringOtherApps: true)
        campusUsageWindow?.showWindow(nil)
        campusUsageWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func openNativeManagement() { openCenter(.network) }

    @objc func openManagementCenter() { openCenter(.overview) }

    private func selectCenterPage(_ page: CenterPage) {
        let wasAllowed = processObservationAllowed
        centerNavigation.page = page
        if wasAllowed && !processObservationAllowed { breakProcessContinuity() }
        if page == .history { loadCenterHistory() }
        syncVisibleCenter()
        if page.usesManagement {
            measurePingLatency()
            inspectTopAppConsumers()
        }
    }

    private func openCenter(_ page: CenterPage) {
        popover?.performClose(nil)
        let controller: NSWindowController
        if let existing = managementWindowController {
            controller = existing
        } else {
            let content = NSHostingController(rootView: ManagementCenter(
                navigation: centerNavigation,
                select: { [weak self] in self?.selectCenterPage($0) },
                content: { [weak self] page in
                    guard let self else { return AnyView(EmptyView()) }
                    return self.centerContent(page)
                }))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            window.title = "NetGuard · 管理中心"
            window.contentViewController = content
            let minimum = NSSize(width: 520, height: 360)
            window.contentMinSize = minimum
            // Installing the hosting controller may shrink the first frame
            // to its fitting size. Set the intended viewport after attaching it.
            let available = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1032, height: 714)
            window.setContentSize(NSSize(
                width: max(minimum.width, min(1000, available.width - 32)),
                height: max(minimum.height, min(650, available.height - 64))))
            window.appearance = dashboardAppearance.native
            window.isReleasedWhenClosed = false
            window.center()
            controller = NSWindowController(window: window)
            managementWindowController = controller
        }
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        selectCenterPage(page)
    }

    private func centerContent(_ page: CenterPage) -> AnyView {
        switch page {
        case .overview:
            return AnyView(DashboardOverview(model: quickPanelModel,
                refresh: { [weak self] in self?.manualRefresh(); self?.updateQuickPanel() },
                toggleFocus: { [weak self] in self?.toggleFocusMode(); self?.updateQuickPanel() },
                toggleAlerts: { [weak self] in self?.handleToggleAlert(); self?.updateQuickPanel() },
                openNetwork: { [weak self] in self?.selectCenterPage(.network) },
                openCampusUsage: { [weak self] in self?.openCampusUsage() }))
        case .settings: return AnyView(makeSettingsView())
        case .history: return AnyView(EmptyView()) // rendered from explicit snapshot
        default: return AnyView(makeManagementView(page))
        }
    }

    private func makeManagementView(_ page: CenterPage) -> ManagementView {
        ManagementView(
                model: managementModel,
                refresh: { [weak self] in self?.manualRefresh(); self?.syncManagementModel() },
                openProvider: { [weak self] in self?.openTop100() },
                setAlerts: { [weak self] enabled in
                    guard let self, self.isAlertEnabled != enabled else { return }
                    self.handleToggleAlert()
                    self.syncManagementModel()
                },
                setFocus: { [weak self] enabled in
                    guard let self, self.workflowPowerGuard.focusEnabled != enabled else { return }
                    self.toggleFocusMode()
                    self.syncManagementModel()
                },
                saveObservationRules: { [weak self] rules in self?.saveObservationRules(rules) },
                setHistoryEnabled: { [weak self] in self?.setProcessHistoryEnabled($0) },
                setAgentHistoryEnabled: { [weak self] in self?.setAgentHistoryEnabled($0) },
                reloadAgentHistory: { [weak self] in self?.agentHistoryOperation() },
                deleteAgentHistory: { [weak self] in self?.agentHistoryOperation(delete: true) },
                setProcessBackground: { [weak self] in self?.setProcessBackgroundEnabled($0) },
                reloadHistory: { [weak self] in self?.reloadProcessHistory() },
                diagnoseConnection: { [weak self] in self?.diagnoseConnection() },
                testDNS: { [weak self] in self?.testDNS() },
                measureFlow: { [weak self] in self?.measureExperimentalFlow($0) },
                configureTrafficEvents: { [weak self] rules in self?.configureTrafficEvents(rules) },
                setEventNotifications: { [weak self] enabled in self?.setEventNotifications(enabled) },
                saveEventArchive: { [weak self] in
                    guard let self else { return }
                    let events = self.trafficEventDetector.recent()
                    guard !events.isEmpty else { return }
                    self.performEventArchiveOperation(message: "已保存本次事件") { try $0.save(events) }
                },
                loadEventArchive: { [weak self] in
                    self?.performEventArchiveOperation(message: "已讀取事件歷史") { _ in }
                },
                clearEventArchive: { [weak self] in
                    self?.performEventArchiveOperation(message: "已清除保存的事件歷史") { try $0.clear() }
                },
                clearTrafficEvents: { [weak self] in
                    self?.trafficEventDetector.clear()
                    self?.syncManagementModel()
                },
                startConnectionSession: { [weak self] label, text in self?.startConnectionSession(label: label, text: text) },
                stopConnectionSession: { [weak self] in self?.stopConnectionSession() },
                saveConnectionArchive: { [weak self] in self?.saveConnectionArchive() },
                loadConnectionArchive: { [weak self] in self?.loadConnectionArchive() },
                deleteConnectionArchive: { [weak self] id in self?.deleteConnectionArchive(id: id) },
                setHistoryRetention: { [weak self] in self?.setProcessHistoryRetention($0) },
                deleteHistory: { [weak self] in self?.deleteProcessHistory() },
                centerPage: page,
                profiles: networkProfiles
        )
    }

    func createHistoryBundle() {
        guard !settingsModel.backupBusy else { return }
        let panel = NSSavePanel()
        panel.title = "建立完整歷史資料目錄"
        panel.nameFieldStringValue = "NetGuard-history-" + getTodayString() + "-" + String(UUID().uuidString.prefix(8))
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        guard !processHistoryBusy, !connectionArchiveBusy, !eventArchiveBusy, !managementModel.agentHistoryBusy else {
            settingsModel.backupStatus = "歷史寫入作業尚未完成；本次未建立備份"
            return
        }
        _ = TrafficHistoryManager.shared.loadHistory()
        let source = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NCHU-NetGuard/history.sqlite")
        let process = processHistoryStore
        let agents = agentHistoryStore
        let connections = connectionArchive
        let events = eventArchive
        settingsModel.backupBusy = true
        historyBundleBusy = true
        settingsModel.backupStatus = "正在建立並驗證五類歷史資料；暫停額外歷史寫入"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status: String
            do {
                let summary = try HistoryBundle.create(database: source, process: process,
                    connections: connections, events: events, agents: agents, destination: destination)
                status = "備份已建立：" + Self.bundleSummary(summary)
            } catch HistoryBundlePublicationError.durabilityUncertain {
                status = "備份副本已建立，但落盤狀態未確認；請保留副本並重新預檢，勿覆寫"
            } catch {
                status = "完整歷史備份失敗；未覆寫既有目的地"
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.historyBundleBusy = false
                self.settingsModel.backupBusy = false
                self.settingsModel.backupStatus = status
            }
        }
    }

    private static func bundleSummary(_ summary: HistoryBundleSummary) -> String {
        "V" + String(summary.version) + "：流量歷史 " + String(summary.database.recordedDays) + " 日、程序歷史 " + String(summary.processDays) +
            " 日、AI 歷史 " + (summary.agentDays.map { String($0) + " 日" } ?? "未包含") +
            "、連線 " + String(summary.connectionSessions) + " 筆、事件 " + String(summary.events) + " 筆"
    }

    func inspectHistoryBundle() {
        guard !settingsModel.backupBusy else { return }
        let panel = NSOpenPanel()
        panel.title = "唯讀預檢完整歷史備份目錄"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settingsModel.backupBusy = true
        settingsModel.backupStatus = "正在驗證目錄及雜湊"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status: String
            do {
                status = "預檢通過：" + Self.bundleSummary(try HistoryBundle.inspect(url)) + "；未匯入"
            } catch { status = "完整歷史備份預檢失敗；未變更現有資料" }
            DispatchQueue.main.async {
                self?.settingsModel.backupBusy = false
                self?.settingsModel.backupStatus = status
            }
        }
    }

    func recoverHistoryBundleCopy() {
        guard !settingsModel.backupBusy else { return }
        let sourcePanel = NSOpenPanel()
        sourcePanel.title = "選擇要復原的歷史備份目錄"
        sourcePanel.canChooseDirectories = true
        sourcePanel.canChooseFiles = false
        sourcePanel.allowsMultipleSelection = false
        guard sourcePanel.runModal() == .OK, let source = sourcePanel.url else { return }
        let destinationPanel = NSSavePanel()
        destinationPanel.title = "將備份復原至全新目錄"
        destinationPanel.nameFieldStringValue = "NetGuard-recovered-" + String(UUID().uuidString.prefix(8))
        destinationPanel.canCreateDirectories = true
        guard destinationPanel.runModal() == .OK, let destination = destinationPanel.url else { return }
        settingsModel.backupBusy = true
        settingsModel.backupStatus = "正在驗證並建立隔離復原副本"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status: String
            do {
                let summary = try HistoryBundle.recoverCopy(from: source, to: destination)
                status = "隔離復原完成：" + Self.bundleSummary(summary) + "；未取代使用中的資料"
            } catch HistoryBundlePublicationError.durabilityUncertain {
                status = "復原副本已建立，但落盤狀態未確認；請保留並重新預檢，未取代使用中的資料"
            } catch {
                status = "隔離復原失敗；未覆寫既有目的地或使用中的資料"
            }
            DispatchQueue.main.async {
                self?.settingsModel.backupBusy = false
                self?.settingsModel.backupStatus = status
            }
        }
    }

    func createHistoryBackup() {
        guard !settingsModel.backupBusy else { return }
        _ = TrafficHistoryManager.shared.loadHistory()
        let panel = NSSavePanel()
        panel.title = "建立歷史資料備份"
        panel.nameFieldStringValue = "NetGuard-history-" + getTodayString() + "-" + String(UUID().uuidString.prefix(8)) + ".sqlite"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let source = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NCHU-NetGuard/history.sqlite")
        settingsModel.backupBusy = true
        settingsModel.backupStatus = "正在建立並驗證歷史快照"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let message: String
            do {
                try HistoryStore.backup(from: source, to: destination)
                message = "歷史備份已建立並通過預檢"
            } catch {
                message = "備份失敗；未覆寫現有檔案"
            }
            DispatchQueue.main.async {
                self?.settingsModel.backupBusy = false
                self?.settingsModel.backupStatus = message
            }
        }
    }

    func inspectHistoryBackup() {
        guard !settingsModel.backupBusy else { return }
        let panel = NSOpenPanel()
        panel.title = "唯讀檢查歷史備份"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settingsModel.backupBusy = true
        settingsModel.backupStatus = "正在唯讀檢查"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let message: String
            do {
                let result = try HistoryBackupInspector.inspect(url)
                message = "預檢通過：V\(result.schemaVersion)，\(result.recordedDays) 日，\(result.classifiedRows) 筆分類紀錄。未匯入。"
            } catch {
                message = "備份預檢失敗；目前資料庫未變更"
            }
            DispatchQueue.main.async {
                self?.settingsModel.backupBusy = false
                self?.settingsModel.backupStatus = message
            }
        }
    }

    private func loadUIPreferences() {
        let defaults = UserDefaults.standard
        barComponents = BarComponent.decode(defaults.string(forKey: "NetGuard.barComponents") ?? "graph,capacity")
        barEnglish = defaults.bool(forKey: "NetGuard.barEnglish")
        dashboardPalette = DashboardPalette(rawValue: defaults.string(forKey: "NetGuard.palette") ?? "") ?? .classic
        dashboardAppearance = DashboardAppearance(rawValue: defaults.string(forKey: "NetGuard.appearance") ?? "") ?? .system
    }

    private func applyUIPreferences() {
        loadUIPreferences()
        managementWindowController?.window?.appearance = dashboardAppearance.native
        onboardingWindow?.window?.appearance = dashboardAppearance.native
        campusUsageWindow?.window?.appearance = dashboardAppearance.native
        popover?.appearance = dashboardAppearance.native
        popover?.contentViewController?.view.appearance = dashboardAppearance.native
        updateStatusBar()
    }

    private func loadDisplayPreferences() {
        let defaults = UserDefaults.standard
        loadUIPreferences()
        rateDisplayUnit = RateDisplayUnit(rawValue: defaults.string(forKey: "NetGuard.rateUnit") ?? "") ?? .binaryBytes
        if let data = defaults.data(forKey: "NetGuard.personalBudget") {
            do {
                personalBudget = try PersonalDailyBudget.decode(data)
                settingsModel.budgetStatus = "已載入個人預算"
            } catch {
                settingsModel.budgetStatus = "預算設定無法驗證；未套用"
            }
        }
    }

    private func savePersonalBudget(scope: NetworkScope, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let gb = UInt64(trimmed), let budget = try? PersonalDailyBudget(scope: scope, decimalGigabytes: gb),
              let data = try? JSONEncoder().encode(budget) else {
            settingsModel.budgetStatus = "請輸入 1–10000 的整數 GB"
            return
        }
        UserDefaults.standard.set(data, forKey: "NetGuard.personalBudget")
        personalBudget = budget
        settingsModel.budgetStatus = "個人預算已設定（本機觀測）"
        syncSettingsModel()
    }

    private func clearPersonalBudget() {
        UserDefaults.standard.removeObject(forKey: "NetGuard.personalBudget")
        personalBudget = nil
        settingsModel.budgetStatus = "已清除個人預算"
        syncSettingsModel()
    }

    private func personalBudgetReading() -> PersonalBudgetReading? {
        guard let budget = personalBudget, hasLocalScopeEvidence(budget.scope) else { return nil }
        let pair: (Double, Double)
        switch budget.scope {
        case .dorm: pair = (dormTodayInBytes, dormTodayOutBytes)
        case .campusWifi: pair = (wifiTodayInBytes, wifiTodayOutBytes)
        case .external: pair = (extTodayInBytes, extTodayOutBytes)
        case .unknown: return nil
        }
        // Per-scope measured intervals establish zero versus absence, not
        // a complete accounting day or official provider balance.
        guard let received = UInt64(exactly: pair.0), let sent = UInt64(exactly: pair.1) else { return nil }
        return budget.evaluate(received: received, sent: sent, observed: true)
    }

    func syncSettingsModel() {
        if settingsModel.rateUnit != rateDisplayUnit { settingsModel.rateUnit = rateDisplayUnit }
        if settingsModel.personalBudget != personalBudget { settingsModel.personalBudget = personalBudget }
        let reading = personalBudgetReading()
        if settingsModel.personalReading != reading { settingsModel.personalReading = reading }
        if settingsModel.alertsEnabled != isAlertEnabled { settingsModel.alertsEnabled = isAlertEnabled }
        if settingsModel.focusEnabled != workflowPowerGuard.focusEnabled { settingsModel.focusEnabled = workflowPowerGuard.focusEnabled }
        if settingsModel.nativePreview != nativePanelEnabled { settingsModel.nativePreview = nativePanelEnabled }
        if settingsModel.displayMode != displayMode { settingsModel.displayMode = displayMode }
        if settingsModel.persistenceStatus != persistenceStatus { settingsModel.persistenceStatus = persistenceStatus }
    }

    @objc func openNativeSettings() { openCenter(.settings) }

    private func makeSettingsView() -> NetGuardSettingsView {
        NetGuardSettingsView(
            model: settingsModel,
            setAlerts: { [weak self] enabled in
                guard let self, self.isAlertEnabled != enabled else { return }
                self.handleToggleAlert()
                self.syncSettingsModel()
                if self.popover.isShown { self.pushDataToWebUI() }
            },
            setFocus: { [weak self] enabled in
                guard let self, self.workflowPowerGuard.focusEnabled != enabled else { return }
                self.toggleFocusMode()
                self.syncSettingsModel()
            },
            setNativePreview: { [weak self] enabled in
                self?.switchPanel(native: enabled, show: false)
            },
            setDisplayMode: { [weak self] mode in
                guard let self, (0...4).contains(mode), self.displayMode != mode else { return }
                self.displayMode = mode
                self.savePersistedState()
                self.updateStatusBar()
                self.syncSettingsModel()
            },
            setRateUnit: { [weak self] unit in
                guard let self else { return }
                self.rateDisplayUnit = unit
                UserDefaults.standard.set(unit.rawValue, forKey: "NetGuard.rateUnit")
                self.updateStatusBar()
                self.syncSettingsModel()
            },
            saveBudget: { [weak self] scope, text in self?.savePersonalBudget(scope: scope, text: text) },
            clearBudget: { [weak self] in self?.clearPersonalBudget() },
            createBackup: { [weak self] in self?.createHistoryBackup() },
            inspectBackup: { [weak self] in self?.inspectHistoryBackup() },
            createBundle: { [weak self] in self?.createHistoryBundle() },
            inspectBundle: { [weak self] in self?.inspectHistoryBundle() },
            recoverBundle: { [weak self] in self?.recoverHistoryBundleCopy() },
            applyAppearance: { [weak self] in self?.applyUIPreferences() },
            campusNotice: campusUsageNotice,
            setDailyCampusNotice: { [weak self] enabled in self?.setDailyCampusUsageNotice(enabled) },
            sendCampusNotice: { [weak self] in self?.sendCampusUsageNow() },
            authorizeCampusThresholds: { [weak self] in
                self?.requestCampusNoticePermission { app in
                    app.campusThresholdCheckAfter = 0
                    app.campusUsageNotice.status = "已允許門檻通知。"
                }
            }
        )
    }

    @objc func toggleNativePanelPreview() {
        switchPanel(native: !nativePanelEnabled)
    }

    @objc func statusBarButtonClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp {
            showContextMenu()
            return
        }
        
        if popover.isShown {
            popover.performClose(sender)
        } else {
            preparePopoverContent()
            pushDataToWebUI()
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            // 打開面板時立即採樣最新的最耗流量 App 與 Ping 延遲，零延遲呈現
            inspectTopAppConsumers()
            measurePingLatency()
        }
    }

    func pushDataToWebUI() {
        guard popover?.contentViewController != nil else { return }
        if nativePanelEnabled {
            updateQuickPanel()
            return
        }
        let (totalUsed, dlUsed, ulUsed) = getEffectiveUsedBytes()
        let remTotal = max(0, totalQuotaBytes - totalUsed)
        let remDl = max(0, dlQuotaBytes - dlUsed)
        let remUl = max(0, ulQuotaBytes - ulUsed)
        
        let remTotalGB = remTotal / Double(CampusReferenceQuota.bytesPerGB)
        let remDlGB = remDl / Double(CampusReferenceQuota.bytesPerGB)
        let remUlGB = remUl / Double(CampusReferenceQuota.bytesPerGB)
        
        let usagePct = totalQuotaBytes > 0 ? min(totalUsed / totalQuotaBytes * 100, 100) : 0
        let dlPct = dlQuotaBytes > 0 ? min(dlUsed / dlQuotaBytes * 100, 100) : 0
        let ulPct = ulQuotaBytes > 0 ? min(ulUsed / ulQuotaBytes * 100, 100) : 0
        
        var appsArray: [[String: String]] = []
        let appNow = ProcessInfo.processInfo.systemUptime
        let appSampleFresh = processObservationAllowed &&
            (appProbeTimestamp.map { appNow >= $0 && appNow - $0 <= 30 } ?? false)
        for item in (appSampleFresh ? topAppConsumers : []).prefix(4) {
            appsArray.append(["name": item.name, "bytes": formatBytes(item.bytes)])
        }

        // Only observed scope rows belong in the local history list. The
        // aggregate daily history spans scopes and is not a campus quota.
        var histArray: [[String: String]] = []
        let todayShortDate = String(currentDateString.suffix(5))
        let todayObserved = !clockHeld && !persistenceBlocked && !accountingOverflow &&
            currentDateString == getTodayString() && measuredSampleCount > 0
        for (scope, label) in [(NetworkScope.dorm, "宿網"), (.campusWifi, "校園 Wi-Fi"), (.external, "外部網路")] {
            guard hasLocalScopeEvidence(scope) else { continue }
            let totals = trafficLedger.totals(for: scope)
            let rx = Double(totals.received), tx = Double(totals.sent)
            histArray.append(["label": "今日 " + label + "（已觀測）", "date": todayShortDate,
                "total": formatBytes(rx + tx), "dl": formatBytes(rx), "ul": formatBytes(tx), "pct": "本機紀錄"])
        }
        let history = TrafficHistoryManager.shared.loadHistory()
        for day in history.keys.filter({ $0 < currentDateString }).sorted().suffix(5).reversed() {
            guard let record = history[day] else { continue }
            histArray.append(["label": getRelativeDateLabel(targetDateStr: day), "date": String(day.suffix(5)),
                "total": formatBytes(record.total), "dl": record.dl.map { formatBytes($0) } ?? "未知",
                "ul": record.ul.map { formatBytes($0) } ?? "未知", "pct": "跨範圍合計"])
        }

        // Use the same calendar as the accepted daily accounting boundary.
        // Chart height is relative to observed bytes, never to a campus quota.
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Taipei")!
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = cal
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = cal.timeZone
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let weekdaySymbols = ["日", "一", "二", "三", "四", "五", "六"]
        let todayDate = dateFormatter.date(from: currentDateString) ?? Date()
        var chartDays: [[String: Any]] = []
        var observedTotals: [Double] = []
        var peak = 0.0
        for i in (0...6).reversed() {
            guard let date = cal.date(byAdding: .day, value: -i, to: todayDate) else { continue }
            let day = dateFormatter.string(from: date)
            let weekday = weekdaySymbols[cal.component(.weekday, from: date) - 1]
            let isToday = i == 0
            let observed = isToday ? todayObserved : history[day] != nil
            let rx = isToday ? (observed ? Double(trafficLedger.aggregate.received) : nil) : history[day]?.dl
            let tx = isToday ? (observed ? Double(trafficLedger.aggregate.sent) : nil) : history[day]?.ul
            let total = isToday ? (observed ? Double(trafficLedger.aggregate.received) + Double(trafficLedger.aggregate.sent) : 0) : (history[day]?.total ?? 0)
            if observed { observedTotals.append(total); peak = max(peak, total) }
            chartDays.append(["date": day, "shortDate": String(day.suffix(5)),
                "dayLabel": isToday ? "本日帳本" : (i == 1 ? "前一日" : weekday), "weekday": weekday,
                "totalBytes": total, "dlStr": rx.map { formatBytes($0) } ?? "未知",
                "ulStr": tx.map { formatBytes($0) } ?? "未知",
                "totalStr": observed ? formatBytes(total) : "無紀錄",
                "observed": observed, "statusLevel": "unknown", "isToday": isToday])
        }
        for index in chartDays.indices {
            let total = chartDays[index]["totalBytes"] as? Double ?? 0
            chartDays[index]["relativeHeight"] = peak > 0 ? total / peak : 0
        }
        let average = observedTotals.isEmpty ? "無紀錄" : formatBytes(observedTotals.reduce(0, +) / Double(observedTotals.count))
        let chartData: [String: Any] = [
            "days": chartDays, "avg7DayStr": average + "（有紀錄日）",
            "diffVsYesterdayStr": "不同觀測時段，未直接比較", "diffTrend": "flat",
            "maxWeekStr": observedTotals.isEmpty ? "無紀錄" : formatBytes(peak),
            "quotaGBStr": "跨範圍用量，非配額"
        ]

        let pingFresh = lastPingUptime.map { ProcessInfo.processInfo.systemUptime - $0 <= 120 } ?? false
        let pingStr = isConnected && pingFresh && pingLatencyMs >= 0 ? String(format: "%.1f ms", pingLatencyMs) : "未量測"
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let rateFresh = lastSampleUptime.map { nowUptime >= $0 && nowUptime - $0 <= 5 } ?? false
        let speedStr = activeSpeedMeasured && rateFresh && !clockHeld && workflowPowerGuard.allowsSampling
            ? String(format: "↓ %@   ↑ %@", formatSpeed(currentDownSpeed), formatSpeed(currentUpSpeed)) : "未量測"
        let extTotal = extTodayInBytes + extTodayOutBytes
        let nonQuota = nonQuotaUsageDisplay()
        
        let forecast = forecastPresentation()
        let runoutText = forecast.message
        let riskLevel = forecast.level

        let payload: [String: Any] = [
            "isDorm": isDormNetwork,
            "isCampusWifi": isCampusWifi,
            "isQuotaRestricted": isQuotaRestricted,
            "localEstimateAvailable": localQuotaAssessment() != nil,
            "externalUsageAvailable": nonQuota?.kind == .external,
            "nonQuotaUsageAvailable": nonQuota != nil,
            "nonQuotaAggregate": nonQuota?.kind == .allObserved,
            "nonQuotaDlStr": nonQuota.map { formatBytes(Double($0.totals.received)) } ?? "未量測",
            "nonQuotaUlStr": nonQuota.map { formatBytes(Double($0.totals.sent)) } ?? "未量測",
            "nonQuotaTotalStr": nonQuota.map { formatBytes(Double($0.totals.received) + Double($0.totals.sent)) } ?? "未量測",
            "networkTypeName": networkTypeName,
            "providerStatus": providerStatusText,
            "focusEnabled": workflowPowerGuard.focusEnabled,
            "workflowStatus": workflowPowerGuard.statusText,
            "networkQualityStatus": networkQuality.state(at: ProcessInfo.processInfo.systemUptime).description,
            "appSampleStatus": workflowPowerGuard.focusEnabled ? "重要工作模式：暫停採樣" : (appSampleFresh ? "程序累計快照，非今日用量" : "尚未取得近期採樣"),
            "observationStatus": !isConnected ? "網路未確認，請檢查連線" : (isQuotaRestricted ? "監控中 · 配額為本機估計" : "監控中 · 網路配額未確認"),
            "currentIP": currentIP,
            "activeInterface": activeInterface,
            "unattributedTotalStr": formatBytes(unattributedInBytes + unattributedOutBytes),
            "sampleGapCount": sampleGapCount,
            "persistenceStatus": persistenceStatus,
            "diagnosticSummary": DiagnosticsEngine.findings(DiagnosticInput(
                connected: isConnected, scope: sampledScopes[activeInterface] ?? .unknown,
                persistenceHealthy: !persistenceBlocked && TrafficHistoryManager.shared.healthy && !persistenceStatus.contains("失敗"),
                sampleGapCount: sampleGapCount,
                providerFresh: providerObservation?.isUsableRanking(for: getTodayString(), now: Date()) == true
            )).first?.summary ?? "狀態未知",
            "observedInterfaces": sampledScopes.keys.sorted().joined(separator: ", "),
            "date": currentDateString,
            "quotaTotalGB": String(format: "%.0f", totalQuotaBytes / Double(CampusReferenceQuota.bytesPerGB)),
            "quotaDlGB": String(format: "%.0f", dlQuotaBytes / Double(CampusReferenceQuota.bytesPerGB)),
            "quotaUlGB": String(format: "%.0f", ulQuotaBytes / Double(CampusReferenceQuota.bytesPerGB)),
            "remTotalStr": String(format: "%.2f", remTotalGB),
            "usagePctStr": String(format: "%.1f%%", usagePct),
            "usedTotalStr": formatBytes(totalUsed),
            "speedStr": speedStr,
            "remDlStr": String(format: "%.2f", remDlGB),
            "dlPctStr": String(format: "%.1f%%", dlPct),
            "usedDlStr": formatBytes(dlUsed),
            "remUlStr": String(format: "%.2f", remUlGB),
            "ulPctStr": String(format: "%.1f%%", ulPct),
            "usedUlStr": formatBytes(ulUsed),
            "dormDlStr": hasLocalScopeEvidence(.dorm) ? formatBytes(dormTodayInBytes) : "未量測",
            "dormUlStr": hasLocalScopeEvidence(.dorm) ? formatBytes(dormTodayOutBytes) : "未量測",
            "dormTotalStr": hasLocalScopeEvidence(.dorm) ? formatBytes(dormTodayInBytes + dormTodayOutBytes) : "未量測",
            "wifiDlStr": hasLocalScopeEvidence(.campusWifi) ? formatBytes(wifiTodayInBytes) : "未量測",
            "wifiUlStr": hasLocalScopeEvidence(.campusWifi) ? formatBytes(wifiTodayOutBytes) : "未量測",
            "wifiTotalStr": hasLocalScopeEvidence(.campusWifi) ? formatBytes(wifiTodayInBytes + wifiTodayOutBytes) : "未量測",
            "extTotalStr": hasLocalScopeEvidence(.external) ? formatBytes(extTotal) : "未量測",
            "extDlStr": hasLocalScopeEvidence(.external) ? formatBytes(extTodayInBytes) : "未量測",
            "extUlStr": hasLocalScopeEvidence(.external) ? formatBytes(extTodayOutBytes) : "未量測",
            "isLidGuardEnabled": isLidGuardEnabled,
            "isIdleGuardEnabled": isIdleGuardEnabled,
            "isAutoWifiFailoverEnabled": isAutoWifiFailoverEnabled,
            "isWiredTemporarilyDisabled": isWiredTemporarilyDisabled,
            "isUserCurrentlyIdle": isUserCurrentlyIdle,
            "isEmergencyBrakeActive": isEmergencyBrakeActive,
            "isPanicActive": !pausedPIDs.isEmpty,
            "isSplitRoutingEnabled": isSplitRoutingEnabled,
            "isMidnightScheduleEnabled": isMidnightScheduleEnabled,
            "isSpeedAutoSwitchEnabled": isSpeedAutoSwitchEnabled,
            "isRunningSpeedRace": isRunningSpeedRace,
            "wiredReachable": wiredReachable,
            "wifiReachable": wifiReachable,
            "wiredPingMs": String(format: "%.1f", wiredPingMs),
            "wifiPingMs": String(format: "%.1f", wifiPingMs),
            "wiredSpeedMbps": String(format: "%.1f", wiredSpeedMbps),
            "wifiSpeedMbps": String(format: "%.1f", wifiSpeedMbps),
            "isP2PShieldAutoKillEnabled": isP2PShieldAutoKillEnabled,
            "isP2PDetected": isP2PDetected,
            "p2pAppName": p2pAppName,
            "isBlacklisted": isBlacklisted,
            "blacklistReason": blacklistReason,
            "lastBlacklistCheckTime": lastBlacklistCheckTime,
            "runoutText": runoutText,
            "riskLevel": riskLevel,
            "latencyStr": pingStr,
            "topApps": appsArray,
            "history": histArray,
            "chartData": chartData
        ]
        
        webView?.callAsyncJavaScript("if (window.updateStats) { window.updateStats(stats); }",
                                     arguments: ["stats": payload], in: nil, in: .page,
                                     completionHandler: nil)
    }

    @objc func systemDidWake() {
        guard workflowPowerGuard.systemWake() else { return }
        isLidCurrentlyClosed = false
        isUserCurrentlyIdle = false
        isConnected = false
        currentIP = ""
        pingLatencyMs = -1
        initHardwareCounters()
        let generation = workflowPowerGuard.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.workflowPowerGuard.generation == generation,
                  self.workflowPowerGuard.allowsSampling else { return }
            self.detectActiveNetwork {
                self.syncWithTop100Server()
                if self.processObservationVisible { self.measurePingLatency() }
                self.inspectTopAppConsumers()
            }
        }
    }

    var persistenceStatus = "尚未載入"
    var persistenceBlocked = false
    private var expectedDailyStateBytes: Data?

    func loadPersistedState() {
        let today = getTodayString()
        let url = URL(fileURLWithPath: stateFilePath)
        do {
            guard let data = try HistoryFileAccess.read(url, limit: 1_048_576) else {
                persistenceStatus = "新紀錄"
                return
            }
            expectedDailyStateBytes = data
            let usage = try UsageMigration.decode(data)
            guard usage.date <= today else { throw UsageMigrationError.invalidDate }
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            // Import display preferences only, never restore unsafe automation or
            // stale hardware baselines/network identity from legacy storage.
            let mode = json["display_mode"] as? Int ?? 0
            displayMode = (0...4).contains(mode) ? mode : 0
            isAlertEnabled = json["alert_enabled"] as? Bool ?? true
            isLidGuardEnabled = json["lid_guard_enabled"] as? Bool ?? true
            isIdleGuardEnabled = json["idle_guard_enabled"] as? Bool ?? true
            var restored = DailyTrafficLedger()
            for (scope, dl, ul) in [
                (NetworkScope.dorm, usage.dormIn, usage.dormOut),
                (.campusWifi, usage.wifiIn, usage.wifiOut),
                (.external, usage.externalIn, usage.externalOut),
                (.unknown, usage.unattributedIn, usage.unattributedOut)
            ] {
                guard restored.add(scope: scope, received: dl, sent: ul) else {
                    throw UsageMigrationError.invalidCounter
                }
            }
            let restoredCoverage: DailyScopeCoverage? = usage.measuredSampleCount > 0
                ? (json["observed_scopes"] as? [String]).flatMap(DailyScopeCoverage.restore)
                : nil
            if usage.date == today {
                trafficLedger = restored
                accountingOverflow = json["accounting_overflow"] as? Bool == true
                sampleGapCount = Int(usage.sampleGapCount)
                measuredSampleCount = usage.measuredSampleCount
                scopedHistoryEligible = json["scoped_history_eligible"] as? Bool == true
                // Legacy files have no affirmative per-scope observation marker.
                if let coverage = restoredCoverage { dailyScopeCoverage = coverage }
                if json["alert_ledger_valid"] as? Bool == false {
                    alertLedgerBlockedDay = today
                } else {
                    do {
                        try Self.restoreQuotaAlertLedger(&quotaAlertLedger, json["alert_ledger"], day: today)
                        try Self.restoreQuotaAlertLedger(&downloadQuotaAlerts, json["alert_download_ledger"], day: today)
                        try Self.restoreQuotaAlertLedger(&uploadQuotaAlerts, json["alert_upload_ledger"], day: today)
                    } catch { alertLedgerBlockedDay = today }
                }
            } else {
                // Preserve the complete original file before replacing a prior day.
                let backup = url.deletingLastPathComponent().appendingPathComponent(
                    ".nchu_traffic_archive-" + usage.date + "-" + UUID().uuidString + ".json")
                try HistoryFileAccess.replaceIfUnchanged(backup, expected: nil, data: data, limit: 1_048_576)
                let dl = Double(usage.dormIn) + Double(usage.wifiIn) +
                    Double(usage.externalIn) + Double(usage.unattributedIn)
                let ul = Double(usage.dormOut) + Double(usage.wifiOut) +
                    Double(usage.externalOut) + Double(usage.unattributedOut)
                if json["accounting_overflow"] as? Bool != true && (dl + ul > 0 || usage.measuredSampleCount > 0) {
                    var scopes: [NetworkScope: HistoryDay]?
                    if json["scoped_history_eligible"] as? Bool == true, let coverage = restoredCoverage {
                        scopes = try ScopedHistoryDay.project(day: usage.date, ledger: restored, coverage: coverage).scopes
                    }
                    guard TrafficHistoryManager.shared.recordDay(date: usage.date, dl: dl, ul: ul, preserveExisting: true, scopes: scopes) else {
                        throw HistoryStoreError.database("previous day history unavailable")
                    }
                }
            }
            persistenceStatus = "已驗證本機紀錄"
        } catch {
            // Keep invalid/future/unsupported data intact for manual recovery.
            persistenceBlocked = true
            scopedHistoryEligible = false
            persistenceStatus = "舊紀錄無法驗證，已停止寫入以保護原始檔"
        }
    }

    private static func restoreQuotaAlertLedger(_ ledger: inout QuotaAlertLedger, _ raw: Any?, day: String) throws {
        guard let raw else { return }
        guard JSONSerialization.isValidJSONObject(raw) else { throw ContractError.invalidField("alertLedger") }
        let bytes = try JSONSerialization.data(withJSONObject: raw)
        try ledger.restore(day: day, tiers: JSONDecoder().decode([String: Int].self, from: bytes))
    }

    @discardableResult
    func savePersistedState(allowFinalizingPriorDay: Bool = false) -> Bool {
        let today = getTodayString()
        guard !persistenceBlocked, !clockHeld,
              currentDateString == today || (allowFinalizingPriorDay && currentDateString < today) else { return false }
        let dict: [String: Any] = [
            "schema_version": 1,
            "date": currentDateString,
            "dorm_in": NSNumber(value: trafficLedger.totals(for: .dorm).received),
            "dorm_out": NSNumber(value: trafficLedger.totals(for: .dorm).sent),
            "wifi_in": NSNumber(value: trafficLedger.totals(for: .campusWifi).received),
            "wifi_out": NSNumber(value: trafficLedger.totals(for: .campusWifi).sent),
            "ext_in": NSNumber(value: trafficLedger.totals(for: .external).received),
            "ext_out": NSNumber(value: trafficLedger.totals(for: .external).sent),
            "unattributed_in": NSNumber(value: trafficLedger.totals(for: .unknown).received),
            "unattributed_out": NSNumber(value: trafficLedger.totals(for: .unknown).sent),
            "sample_gap_count": sampleGapCount,
            "measured_sample_count": NSNumber(value: measuredSampleCount),
            "scoped_history_eligible": scopedHistoryEligible,
            "observed_scopes": dailyScopeCoverage.persisted,
            "today_in": NSNumber(value: trafficLedger.totals(for: .dorm).received),
            "today_out": NSNumber(value: trafficLedger.totals(for: .dorm).sent),
            "accounting_overflow": accountingOverflow,
            "network_mode_override": networkModeOverride,
            "display_mode": displayMode,
            "alert_enabled": isAlertEnabled,
            "alert_ledger": quotaAlertLedger.persistedTiers(day: currentDateString),
            "alert_download_ledger": downloadQuotaAlerts.persistedTiers(day: currentDateString),
            "alert_upload_ledger": uploadQuotaAlerts.persistedTiers(day: currentDateString),
            "alert_ledger_valid": alertLedgerBlockedDay != currentDateString,
            "lid_guard_enabled": isLidGuardEnabled,
            "idle_guard_enabled": isIdleGuardEnabled,
            "auto_wifi_failover_enabled": isAutoWifiFailoverEnabled,
            "is_wired_temporarily_disabled": isWiredTemporarilyDisabled,
            "disabled_wired_service_name": disabledWiredServiceName,
            "split_routing_enabled": isSplitRoutingEnabled,
            "is_split_routing_enabled": isSplitRoutingEnabled,
            "midnight_schedule_enabled": isMidnightScheduleEnabled,
            "speed_auto_switch_enabled": isSpeedAutoSwitchEnabled,
            "p2p_shield_auto_kill_enabled": isP2PShieldAutoKillEnabled,
            "is_dorm": isDormNetwork,
            "is_campus_wifi": isCampusWifi
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
            try HistoryFileAccess.replaceIfUnchanged(URL(fileURLWithPath: stateFilePath),
                expected: expectedDailyStateBytes, data: data, limit: 1_048_576)
            expectedDailyStateBytes = data
            persistenceStatus = "本機紀錄已儲存"
            qaHealth?.saved()
            return true
        } catch {
            persistenceBlocked = true
            scopedHistoryEligible = false
            persistenceStatus = "本機紀錄寫入失敗或衝突；已停止寫入"
            return false
        }
    }

    var isDetectingNetwork: Bool = false
    
    private static func discoverDefaultRoute(ipv6: Bool) -> String? {
        guard case .success(let output) = ProbeRunner.runApproved("/sbin/route",
            ["-n", "get", ipv6 ? "-inet6" : "-inet", "default"], timeout: 2, maxBytes: 65536)
        else { return nil }
        return DefaultRouteParser.interfaceName(output)
    }

    private static func discoverDefaultIPv4() -> (interface: String, ip: String) {
        guard let name = discoverDefaultRoute(ipv6: false) else { return ("", "") }
        guard case .success(let address) = ProbeRunner.runApproved("/usr/sbin/ipconfig", ["getifaddr", name], timeout: 2)
        else { return (name, "") }
        let ip = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsed = in_addr()
        guard inet_pton(AF_INET, ip, &parsed) == 1 else { return (name, "") }
        return (name, ip)
    }

    private func applyDiscoveredNetwork(interface: String, ip: String) {
        if activeInterface != interface || currentIP != ip {
            invalidateNetworkProfileContext()
            clearManualScope()
            sampledScopes.removeAll()
            scopedAccumulator.reset()
            lastSampleUptime = nil
            activeSpeedMeasured = false
            observedInterfaceRates = [:]
            currentDownSpeed = 0
            currentUpSpeed = 0
            predictionEngine.reset()
            connectionSession.stop()
            lastConnectionSamples = []
            networkQuality.reset()
            resetQualityEvidence()
            throughputWindow.reset()
            trafficEventDetector.resetContinuity()
            lastPingUptime = nil
            pingLatencyMs = -1
            providerObservation = nil
            providerPollGate.invalidate()
        }
        activeInterface = interface
        currentIP = ip
        // A default IPv4 route and address do not prove internet reachability.
        isConnected = !interface.isEmpty && !ip.isEmpty
    }

    func detectActiveNetworkSync() {
        // Start in an unknown state; discovery is performed off the main thread.
        detectActiveNetwork()
    }

    func detectActiveNetwork(completion: (() -> Void)? = nil) {
        guard !isDetectingNetwork, workflowPowerGuard.allowsSampling else { return }
        isDetectingNetwork = true
        let token = routeEventToken
        let generation = workflowPowerGuard.generation
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let observed = RealtimeTrafficApp.discoverDefaultIPv4()
            let ipv6 = RealtimeTrafficApp.discoverDefaultRoute(ipv6: true)
            let evidence = DualStackEvidence(ipv4Interface: observed.interface.isEmpty ? nil : observed.interface,
                ipv6Interface: ipv6, observedAt: ProcessInfo.processInfo.systemUptime)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isDetectingNetwork = false
                guard self.workflowPowerGuard.generation == generation,
                      self.routeEventToken == token,
                      self.workflowPowerGuard.allowsSampling else {
                    self.observationSchedule.networkChanged()
                    return
                }
                self.applyDiscoveredNetwork(interface: observed.interface, ip: observed.ip)
                self.initialRouteDiscoveryCompleted = true
                self.dualStackEvidence = evidence
                completion?()
            }
        }
    }

    func getInterfaceBytes(name: String) -> (ibytes: UInt64, obytes: UInt64)? {
        guard let reading = InterfaceMIBReader.read(name) else { return nil }
        return (reading.counters.received, reading.counters.sent)
    }

    // Read physical Ethernet/Wi-Fi counters only. No VPN/loopback double counting.
    // Interface traffic includes link-local/LAN bytes, not authoritative campus quota.
    private var interfaceMetadataCache = InterfaceMetadataCache()

    func readScopedInterfaces() -> [ScopedInterfaceSample] {
        observedTunnelCandidates = []
        observedAddressEvidence = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else {
            interfaceMetadataCache.invalidate()
            clearManualScope()
            connectedCampusInterfaces = []
            campusWiredSelection = nil
            clearCampusWiFiSelection()
            return []
        }
        defer { freeifaddrs(list) }
        // Fresh kernel link inventory on every tick. Only the relatively
        // expensive SystemConfiguration kind lookup is cached, never counters
        // or addresses. Reject ambiguous or invalid link generations.
        var inventory: [String: UInt32] = [:]
        var ambiguous = Set<String>()
        if let offset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_index) {
            for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let item = pointer.pointee
                guard let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_LINK) else { continue }
                let name = String(cString: item.ifa_name)
                guard Int(address.pointee.sa_len) >= offset + MemoryLayout<UInt16>.size else {
                    ambiguous.insert(name)
                    continue
                }
                let index = UInt32(UnsafeRawPointer(address).loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                if index == 0 || inventory.updateValue(index, forKey: name) != nil { ambiguous.insert(name) }
            }
        }
        for name in ambiguous { inventory.removeValue(forKey: name) }
        let types = interfaceMetadataCache.resolve(inventory: inventory,
            now: ProcessInfo.processInfo.systemUptime) {
            Self.readPhysicalInterfaceKinds()
        }
        var addresses: [String: [String]] = [:]
        var linkNames = Set<String>()
        var ambiguousLinks = Set<String>()
        var runningPhysicalLinks = Set<String>()
        var usableIPv6Names = Set<String>()
        var tunnels = Set<String>()
        var familyEvidence: [String: InterfaceAddressEvidence] = [:]
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = pointer.pointee
            let name = String(cString: item.ifa_name)
            if TunnelEvidence.isTunnelCandidate(name) && (item.ifa_flags & UInt32(IFF_UP)) != 0 {
                tunnels.insert(name)
            }
            guard types[name] != nil, let address = item.ifa_addr else { continue }
            if address.pointee.sa_family == UInt8(AF_INET) || address.pointee.sa_family == UInt8(AF_INET6) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if (item.ifa_flags & UInt32(IFF_UP)) != 0,
                   getnameinfo(address, socklen_t(address.pointee.sa_len), &host,
                               socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    addresses[name, default: []].append(ip)
                    if (item.ifa_flags & UInt32(IFF_UP)) != 0 {
                        if address.pointee.sa_family == UInt8(AF_INET) {
                            familyEvidence[name, default: InterfaceAddressEvidence()].observeIPv4()
                        } else {
                            // fe80::/10 is link-local; the remaining address space
                            // also includes ULA and does not imply global reachability.
                            let numeric = ip.split(separator: "%").first.map(String.init) ?? ip
                            var parsed = in6_addr()
                            if inet_pton(AF_INET6, numeric, &parsed) == 1 {
                                let bytes = withUnsafeBytes(of: &parsed) { Array($0) }
                                let linkLocal = bytes.count >= 2 && bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
                                familyEvidence[name, default: InterfaceAddressEvidence()].observeIPv6(linkLocal: linkLocal)
                                if bytes.count == 16, !linkLocal, bytes[0] != 0xff,
                                   !bytes.allSatisfy({ $0 == 0 }),
                                   !(bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes.last == 1) {
                                    usableIPv6Names.insert(name)
                                }
                            }
                        }
                    }
                }
            } else if address.pointee.sa_family == UInt8(AF_LINK) {
                if !linkNames.insert(name).inserted { ambiguousLinks.insert(name) }
                let upAndRunning = UInt32(IFF_UP | IFF_RUNNING)
                if item.ifa_flags & upAndRunning == upAndRunning { runningPhysicalLinks.insert(name) }
            }
        }
        observedTunnelCandidates = tunnels.sorted()
        observedAddressEvidence = familyEvidence
        connectedCampusInterfaces = runningPhysicalLinks.subtracting(ambiguousLinks)
        let wifiIDBefore = campusWiFiInterface.flatMap { campusAssociationID(for: $0) }
        var wifiLinkMatched = false
        let samples: [ScopedInterfaceSample] = linkNames.subtracting(ambiguousLinks).sorted().compactMap { name in
            guard let kind = types[name], let index = inventory[name],
                  let reading = InterfaceMIBReader.read(name, indexFromLinkSnapshot: index),
                  inventory[name] == reading.index else { return nil }
            let ips = Set(addresses[name, default: []]).sorted()
            let identity = ips.isEmpty ? "" : kind + "|" + ips.joined(separator: ",")
            let candidate = ScopedInterfaceSample(counters: reading.counters, scope: .unknown,
                identity: identity, counterGeneration: String(reading.index))
            // The dual connection mapping is valid only while each confirmed link matches.
            let isWiFi = kind == (kSCNetworkInterfaceTypeIEEE80211 as String)
            let physical = runningPhysicalLinks.contains(name)
            let explicit: NetworkScope?
            if name == activeInterface, isConnected, manualScopeSelection?.matches(candidate) == true {
                explicit = manualScopeSelection?.scope
            } else if physical, !isWiFi, campusWiredSelection?.matches(candidate) == true {
                explicit = .dorm
            } else if physical, isWiFi, campusWiFiSelection?.matches(candidate) == true,
                      let wifiIDBefore, wifiIDBefore == campusWiFiAssociationID,
                      campusAssociationID(for: name) == wifiIDBefore {
                wifiLinkMatched = true
                explicit = .campusWifi
            } else {
                explicit = nil
            }
            let scope = InterfaceScopeEvidence.resolve(ipv4: ips.filter { !$0.contains(":") },
                hasUsableIPv6: usableIPv6Names.contains(name),
                isWiFi: kind == (kSCNetworkInterfaceTypeIEEE80211 as String), explicit: explicit)
            return ScopedInterfaceSample(counters: reading.counters, scope: scope,
                identity: identity, counterGeneration: String(reading.index))
        }
        if let campusWiredSelection,
           !samples.contains(where: { runningPhysicalLinks.contains($0.counters.interfaceID) && campusWiredSelection.matches($0) }) {
            self.campusWiredSelection = nil
        }
        if campusWiFiSelection != nil && !wifiLinkMatched {
            clearCampusWiFiSelection()
        }
        syncCampusConnectionStatus()
        if let selection = manualScopeSelection,
           !samples.contains(where: { $0.counters.interfaceID == activeInterface &&
               isConnected && selection.matches($0) && $0.scope == selection.scope }) {
            clearManualScope()
        }
        return samples
    }

    private func clearCampusWiFiSelection() {
        campusWiFiSelection = nil
        campusWiFiAssociationID = nil
        campusWiFiInterface = nil
    }

    private func syncCampusConnectionStatus() {
        let wired = campusWiredSelection == nil ? "有線未標記" : "有線已標記為宿舍"
        let wifi = campusWiFiSelection == nil ? "Wi-Fi 未標記" : "Wi-Fi 已標記為校園"
        let status = wired + " · " + wifi
        if campusUsageNotice.connectionStatus != status { campusUsageNotice.connectionStatus = status }
    }

    private func campusAssociationID(for interface: String) -> String? {
        guard networkProfiles.enabled, wifiLocationManager?.authorizationStatus == .authorizedAlways else { return nil }
        return WiFiAssociation(interface: interface).id
    }

    private func classifyConnectedCampusLinks() {
        let variants = readScopedInterfaces().filter {
            connectedCampusInterfaces.contains($0.counters.interfaceID) &&
                ManualScopeSelection(scope: .dorm, sample: $0) != nil &&
                (observedAddressEvidence[$0.counters.interfaceID]?.hasIPv4 == true ||
                 observedAddressEvidence[$0.counters.interfaceID]?.hasNonLinkLocalIPv6 == true)
        }
        let wired = variants.filter { $0.identity.hasPrefix((kSCNetworkInterfaceTypeEthernet as String) + "|") }
        let wifi = variants.filter { $0.identity.hasPrefix((kSCNetworkInterfaceTypeIEEE80211 as String) + "|") }
        let chosenWired = wired.first { $0.counters.interfaceID == activeInterface } ?? (wired.count == 1 ? wired.first : nil)
        if let chosenWired {
            campusWiredSelection = ManualScopeSelection(scope: .dorm, sample: chosenWired)
        }
        if wifi.count == 1, let selected = wifi.first, let id = campusAssociationID(for: selected.counters.interfaceID) {
            campusWiFiSelection = ManualScopeSelection(scope: .campusWifi, sample: selected)
            campusWiFiAssociationID = id
            campusWiFiInterface = selected.counters.interfaceID
        }
        clearManualScope()
        syncCampusConnectionStatus()
        updateQuickPanel()
    }

    private static func readPhysicalInterfaceKinds() -> [String: String] {
        autoreleasepool {
            let devices = SCNetworkInterfaceCopyAll() as NSArray
            var result: [String: String] = [:]
            for item in devices {
                let interface = item as! SCNetworkInterface
                if let name = SCNetworkInterfaceGetBSDName(interface) as String?,
                   let kind = SCNetworkInterfaceGetInterfaceType(interface) as String?,
                   kind == (kSCNetworkInterfaceTypeEthernet as String) ||
                       kind == (kSCNetworkInterfaceTypeIEEE80211 as String) {
                    result[name] = kind
                }
            }
            return result
        }
    }

    func initHardwareCounters() {
        profileAttribution.reset()
        wiredProfileAttribution.removeAll()
        wiredProfileEvidence.removeAll()
        interfaceMetadataCache.invalidate()
        predictionEngine.reset()
        predictionScope = .unknown
        predictionIdentity = []
        scopedAccumulator.reset()
        throughputWindow.reset()
        trafficEventDetector.resetContinuity()
        activeSpeedMeasured = false
        observedInterfaceRates = [:]
        let samples = readScopedInterfaces()
        sampledScopes = InterfaceScopeProjection.scopes(samples)
        let uptime = ProcessInfo.processInfo.systemUptime
        _ = scopedAccumulator.ingest(samples, day: currentDateString, uptime: uptime)
        lastSampleUptime = uptime
        currentDownSpeed = 0
        currentUpSpeed = 0
    }

    private func refreshWiFiSignal(at uptime: TimeInterval) {
        guard centerVisible, workflowPowerGuard.allowsOptionalProbes, !wifiSignalReadBusy,
              wifiSignalReadAt.map({ uptime < $0 || uptime - $0 >= 30 }) ?? true else { return }
        wifiSignalReadAt = uptime
        wifiSignalReadBusy = true
        let token = routeEventToken
        let interface = activeInterface
        wifiNameQueue.async { [weak self] in
            let wifi = CWWiFiClient.shared().interfaces() ?? []
            let readings = wifi.compactMap { device -> (name: String, rssi: Int, rate: Double)? in
                guard let name = device.interfaceName else { return nil }
                let rssi = device.rssiValue()
                let rate = device.transmitRate()
                guard (-127 ... -1).contains(rssi), rate.isFinite, rate > 0 else { return nil }
                return (name, rssi, rate)
            }
            let defaultReading = readings.first { $0.name == interface }
            let reading = defaultReading ?? readings.sorted { $0.name < $1.name }.first
            let status = reading.map {
                String(format: "Wi-Fi %@ · 訊號 %d dBm · 連線速率 %.0f Mbps", $0.name, $0.rssi, $0.rate)
            } ?? "目前沒有可用的 Wi-Fi 訊號資料"
            DispatchQueue.main.async {
                guard let self else { return }
                self.wifiSignalReadBusy = false
                guard self.routeEventToken == token, self.activeInterface == interface else { return }
                self.defaultWiFiRSSI = defaultReading?.rssi
                self.managementModel.wifiSignalStatus = status
                if self.diagnosisRequested { self.syncManagementModel() }
            }
        }
    }

    private func observeConnectionStability(at uptime: TimeInterval) {
        let connected = isConnected && workflowPowerGuard.allowsSampling
        if connectionObservedState != connected {
            if connectionObservedState != nil { connectionTransitionCount += 1 }
            connectionObservedState = connected
            connectionObservedAt = uptime
        }
        let elapsed = max(0, uptime - (connectionObservedAt ?? uptime))
        managementModel.connectionStability = String(format: "%@ %.0f 分鐘 · 本次執行狀態變化 %d 次",
            connected ? "目前連線已觀測" : "目前未連線已觀測", elapsed / 60, connectionTransitionCount)
    }

    private func resetQualityEvidence() {
        defaultWiFiRSSI = nil
        diagnosisRequested = false
        diagnosisEcho = nil
        managementModel.diagnosis = nil
        managementModel.wifiSignalStatus = "Wi-Fi 訊號尚未觀測"
        wifiSignalReadAt = nil
        echoWindow.reset()
        echoTarget = nil
        dnsReading = nil
        dnsObservedAt = nil
        dnsAttempted = false
        dnsToken = UUID()
    }

    private func diagnoseConnection() {
        diagnosisRequested = true
        diagnosisFinished = false
        diagnosisEcho = nil
        if workflowPowerGuard.allowsOptionalProbes, isConnected {
            wifiSignalReadAt = nil
            defaultWiFiRSSI = nil
            refreshWiFiSignal(at: ProcessInfo.processInfo.systemUptime)
            measurePingLatency()
            testDNS()
        }
        syncManagementModel()
    }

    private func testDNS() {
        guard workflowPowerGuard.allowsOptionalProbes, isConnected, !dnsInFlight else {
            return
        }
        dnsInFlight = true
        dnsAttempted = true
        dnsReading = nil
        dnsObservedAt = nil
        let token = dnsToken
        let route = routeEventToken
        let generation = workflowPowerGuard.generation
        syncManagementModel()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = ProbeRunner.runDNS()
            let reading: DNSProbeReading?
            if case .success(let raw) = outcome { reading = DNSProbeParser.parse(raw) }
            else { reading = nil }
            DispatchQueue.main.async {
                guard let self else { return }
                self.dnsInFlight = false
                guard self.dnsToken == token, self.routeEventToken == route,
                      self.workflowPowerGuard.generation == generation, self.isConnected else {
                    self.dnsAttempted = false
                    self.syncManagementModel()
                    return
                }
                self.dnsReading = reading
                self.dnsObservedAt = ProcessInfo.processInfo.systemUptime
                self.syncManagementModel()
            }
        }
    }

    var pingInFlight = false
    func measurePingLatency() {
        guard workflowPowerGuard.allowsOptionalProbes, !pingInFlight, isConnected else { return }
        pingInFlight = true
        let token = routeEventToken
        let generation = workflowPowerGuard.generation
        let expectedIP = currentIP
        let expectedInterface = activeInterface
        let target = isQuotaRestricted ? "140.120.1.2" : "1.1.1.1"
        if echoTarget != target {
            echoWindow.reset()
            networkQuality.reset()
            pingLatencyMs = -1
            lastPingUptime = nil
            echoTarget = target
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = ProbeRunner.runApproved("/sbin/ping", ["-c", "2", "-t", "3", target], timeout: 5, maxBytes: 65536, acceptedExitCodes: [0, 2])
            let reading: EchoProbeReading?
            if case .success(let raw) = outcome { reading = EchoProbeParser.parse(raw, expectedCount: 2) }
            else { reading = nil }
            let measured = reading?.averageMilliseconds
            DispatchQueue.main.async {
                guard let self else { return }
                self.pingInFlight = false
                guard self.workflowPowerGuard.generation == generation,
                      self.routeEventToken == token, self.isConnected,
                      self.currentIP == expectedIP, self.activeInterface == expectedInterface else { return }
                let uptime = ProcessInfo.processInfo.systemUptime
                self.pingLatencyMs = measured ?? -1
                self.lastPingUptime = measured == nil ? nil : uptime
                self.networkQuality.ingest(latency: measured, uptime: uptime)
                self.echoWindow.ingest(reading, at: uptime)
                if self.diagnosisRequested && !self.diagnosisFinished {
                    self.diagnosisEcho = reading
                    self.syncManagementModel()
                }
            }
        }
    }

    func inspectTopAppConsumers() {
        guard processObservationAllowed, !appProbeInFlight else { return }
        appProbeInFlight = true
        let generation = workflowPowerGuard.generation
        let collectSession = processObservationAllowed
        let token = processObservationToken
        DispatchQueue.global(qos: .background).async { [weak self] in
            let before: [Int: ProcessTreeNode]?
            if collectSession, case .success(let raw) = ProbeRunner.runApproved("/bin/ps", ["-ax", "-o", "pid=,ppid=,lstart=,comm="], timeout: 2) {
                let parsed = AgentAttribution.parseTree(raw)
                before = parsed.isEmpty ? nil : parsed
            } else { before = nil }
            let outcome = ProbeRunner.runApproved("/usr/bin/nettop", ["-P", "-L", "1", "-J", "bytes_in,bytes_out"], timeout: 10)
            let sampledAt = ProcessInfo.processInfo.systemUptime
            let sampledDate = Date()
            let counters: [ProcessCounter]?
            let attributed: [ProcessCounter]?
            if let before, case .success(let raw) = outcome,
               case .success(let afterOutput) = ProbeRunner.runApproved("/bin/ps", ["-ax", "-o", "pid=,ppid=,lstart=,comm="], timeout: 2) {
                let after = AgentAttribution.parseTree(afterOutput)
                counters = after.isEmpty ? nil : ProcessCounterParser.parse(raw, before: before.mapValues { $0.start }, after: after.mapValues { $0.start })
                attributed = AgentAttribution.attributed(counters, before: before, after: after)
            } else { counters = nil; attributed = nil }
            let observations = AppTrafficParser.verifiedLifetime(counters)
            DispatchQueue.main.async {
                guard let self else { return }
                self.appProbeInFlight = false
                let deliveredAt = ProcessInfo.processInfo.systemUptime
                guard self.workflowPowerGuard.generation == generation,
                      collectSession, self.processObservationAllowed,
                      self.processObservationToken == token,
                      deliveredAt >= sampledAt, deliveredAt - sampledAt <= 30 else { return }
                self.processUsage.ingest(counters, uptime: sampledAt,
                                         alertRules: self.trafficEventDetector.rules)
                if let rate = self.processUsage.sustainedHigh {
                    self.notifyHighProcessUsage(rate, uptime: deliveredAt)
                }
                self.agentUsage.ingest(attributed, uptime: sampledAt)
                self.recordAgentHistory(attributed, date: sampledDate, uptime: sampledAt)
                self.recordProcessHistory(counters, date: sampledDate, uptime: sampledAt)
                self.topAppConsumers = (observations ?? []).map { (name: $0.name, bytes: Double($0.bytes)) }
                self.appProbeTimestamp = observations == nil ? nil : sampledAt
                if self.popover.isShown { self.pushDataToWebUI() }
                if self.centerManagementVisible { self.syncManagementModel() }
            }
        }
    }

    func scopedHistoryRows() -> [NetworkScope: HistoryDay]? {
        guard scopedHistoryEligible, !persistenceBlocked, !accountingOverflow else { return nil }
        return try? ScopedHistoryDay.project(day: currentDateString, ledger: trafficLedger,
                                            coverage: dailyScopeCoverage).scopes
    }

    func tickRealtime() {
        let qaStart = qaHealth.map { _ in ProcessInfo.processInfo.systemUptime }
        defer {
            if let qaHealth, let qaStart {
                let total = trafficLedger.aggregate
                qaHealth.tick(start: qaStart, sampleUptime: lastSampleUptime, day: currentDateString,
                    received: total.received, sent: total.sent,
                    sleeping: workflowPowerGuard.systemSleeping, clockHeld: clockHeld,
                    persistenceBlocked: persistenceBlocked, accountingOverflow: accountingOverflow,
                    historyHealthy: TrafficHistoryManager.shared.healthy,
                    routeBusy: isDetectingNetwork, appsBusy: appProbeInFlight, pingBusy: pingInFlight,
                    providerBusy: providerPollGate.isInFlight, dnsBusy: dnsInFlight,
                    uiVisible: popover?.isShown == true || centerVisible)
            }
        }
        guard workflowPowerGuard.allowsSampling else { return }
        let todayStr = getTodayString()
        let transition = LocalDayTransition.evaluate(previous: currentDateString, observed: todayStr)
        if transition == .backward {
            if !clockHeld {
                clockHeld = true
                sampleGapCount = min(sampleGapCount + 1, 9_007_199_254_740_991)
                scopedAccumulator.reset()
                predictionEngine.reset()
                throughputWindow.reset()
                trafficEventDetector.resetContinuity()
                connectionSession.stop()
                lastConnectionSamples = []
                lastSampleUptime = nil
                activeSpeedMeasured = false
                observedInterfaceRates = [:]
                currentDownSpeed = 0
                currentUpSpeed = 0
                providerObservation = nil
                providerPollGate.invalidate()
                persistenceStatus = "系統日期倒退；保留原帳本，暫停計量"
            }
            updateStatusBar()
            syncVisibleCenter()
            if popover?.isShown == true { pushDataToWebUI() }
            return
        }
        if clockHeld {
            clockHeld = false
            persistenceStatus = "日期已恢復；重新建立計量基準"
            scopedAccumulator.reset()
            lastSampleUptime = nil
        }
        if transition == .forward {
            if !currentDateString.isEmpty {
                let totalDl = dormTodayInBytes + wifiTodayInBytes + extTodayInBytes + unattributedInBytes
                let totalUl = dormTodayOutBytes + wifiTodayOutBytes + extTodayOutBytes + unattributedOutBytes
                if totalDl + totalUl > 0 || measuredSampleCount > 0 {
                    if persistenceBlocked || accountingOverflow || !TrafficHistoryManager.shared.recordDay(date: currentDateString, dl: totalDl, ul: totalUl, preserveExisting: true, scopes: scopedHistoryRows()) {
                        if !savePersistedState(allowFinalizingPriorDay: true) { persistenceBlocked = true }
                        // Archive the exact bytes we successfully wrote, not an
                        // independently replaceable pathname.
                        let url = URL(fileURLWithPath: stateFilePath)
                        do {
                            guard !persistenceBlocked, let bytes = expectedDailyStateBytes else {
                                throw HistoryStoreError.database("missing daily backup")
                            }
                            try HistoryFileAccess.replaceIfUnchanged(
                                url.deletingLastPathComponent().appendingPathComponent(".nchu_traffic_archive-" + currentDateString + "-" + UUID().uuidString + ".json"),
                                expected: nil, data: bytes, limit: 1_048_576)
                        } catch { persistenceBlocked = true }
                    }
                }
            }
            connectionSession.stop()
            lastConnectionSamples = []
            currentDateString = todayStr
            trafficLedger = DailyTrafficLedger()
            dailyScopeCoverage = DailyScopeCoverage()
            accountingOverflow = false
            sampleGapCount = 0
            measuredSampleCount = 0
            scopedHistoryEligible = !persistenceBlocked
            scopedAccumulator.reset()
            predictionEngine.reset()
            predictionScope = .unknown
            predictionIdentity = []
            lastSampleUptime = nil
            throughputWindow.reset()
            trafficEventDetector.resetContinuity()
            providerObservation = nil
            providerPollGate.invalidate()
            alertTierSent = 0
            if isWiredTemporarilyDisabled {
                restoreWiredNetwork(reason: "每日 00:00 額度重設")
            }
            if let b = getInterfaceBytes(name: activeInterface) {
                lastRawIBytes = b.ibytes
                lastRawOBytes = b.obytes
            }
            savePersistedState()
            if isDormNetwork {
                syncWithTop100Server()
            }
        }
        
        // 盒蓋動態偵測 (防止接外接螢幕或 displaysleep 0 時背景持續串流)
        if isLidGuardEnabled {
            let lidClosed = isLidClosed()
            if lidClosed && !isLidCurrentlyClosed {
                isLidCurrentlyClosed = true
                activateLidGuard(reason: "筆電盒蓋", freezeRenderers: true)
            } else if !lidClosed && isLidCurrentlyClosed {
                isLidCurrentlyClosed = false
                deactivateLidGuard(reason: "筆電開蓋")
            }
        }
        
        // 離座閒置動態偵測 (防止人離開座位未盒蓋，而背景被串流或下載暗中掏空流量)
        // The idle reading cannot affect either transition unless a reminder
        // is active or its existing traffic/focus precondition is satisfied.
        if isIdleGuardEnabled && !isLidCurrentlyClosed &&
            (isUserCurrentlyIdle || (!workflowPowerGuard.focusEnabled && currentDownSpeed > 150 * 1024)) {
            let idleSecs = getSystemIdleSeconds()
            if idleSecs >= 600.0 && !isUserCurrentlyIdle { // 閒置超過 10 分鐘
                if !workflowPowerGuard.focusEnabled && currentDownSpeed > 150 * 1024 {
                    isUserCurrentlyIdle = true
                    activateIdleGuard(reason: String(format: "已離座閒置 %.0f 分鐘", idleSecs / 60))
                }
            } else if idleSecs < 5.0 && isUserCurrentlyIdle {
                isUserCurrentlyIdle = false
                deactivateIdleGuard(reason: "滑鼠鍵盤操作")
            }
        }
        
        // Path events and periodic fallback are handled by ObservationSchedule.
        
        // A monotonic deadline is not tied to a particular wall-clock second.
        // Outside the dorm/visible UI, there is no reason to scan every app.
        let probeUptime = ProcessInfo.processInfo.systemUptime
        if isDormNetwork || processObservationVisible {
            if lastP2PScanUptime.map({ probeUptime < $0 || probeUptime - $0 >= 5 }) ?? true {
                checkP2PHazard()
            }
        } else if lastP2PScanUptime != nil || isP2PDetected {
            checkP2PHazard()
        }
        
        // Local day rollover is not a provider-confirmed quota reset.
        // Legacy midnight scheduling remains inactive in observation-only mode.
        
        openProfileLedger()
        let association = profileAssociationAtSample()
        let profileEditorVisible = popover.isShown || centerVisible ||
            onboardingWindow?.window?.isVisible == true
        let tracksWiredProfile = lastConnectionSamples.contains(where: isEthernet) &&
            networkProfiles.saved.contains(where: { $0.medium == .ethernet })
        let wiredBefore = profileEditorVisible || tracksWiredProfile ? readWiredProfileEvidence() : [:]
        let samples = readScopedInterfaces()
        sampledScopes = InterfaceScopeProjection.scopes(samples)
        let uptime = ProcessInfo.processInfo.systemUptime
        let elapsed = lastSampleUptime.map { max(uptime - $0, 0.001) } ?? 1
        let deltas = scopedAccumulator.ingest(samples, day: currentDateString, uptime: uptime)
        recordProfileTraffic(before: association, samples: samples, deltas: deltas)
        recordWiredProfileTraffic(before: wiredBefore, samples: samples, deltas: deltas)
        connectionSession.ingest(samples: samples, deltas: deltas, currentInterface: activeInterface, connectionKnown: isConnected)
        lastConnectionSamples = samples
        lastSampleUptime = uptime
        currentDownSpeed = 0
        currentUpSpeed = 0
        activeSpeedMeasured = false
        observedInterfaceRates = [:]
        if samples.isEmpty || deltas.values.contains(where: { $0.delta.quality != .measured }) {
            sampleGapCount = min(sampleGapCount + 1, Int(DailyTrafficLedger.maximumTotal))
        }
        let measuredCycle = deltas.values.contains(where: { $0.delta.quality == .measured })
        qaHealth?.sampled(measured: measuredCycle)
        if measuredCycle {
            measuredSampleCount = min(measuredSampleCount + 1, 9_007_199_254_740_991)
        }
        for (name, value) in deltas where value.delta.quality == .measured {
            let rx = Double(value.delta.received)
            let tx = Double(value.delta.sent)
            if value.scope == sampledScopes[name], let rate = ObservedInterfaceRate(download: rx / elapsed, upload: tx / elapsed) {
                observedInterfaceRates[name] = rate
            }
            if name == activeInterface && value.scope == sampledScopes[name] {
                activeSpeedMeasured = true
                currentDownSpeed = rx / elapsed
                currentUpSpeed = tx / elapsed
            }
            if !trafficLedger.add(scope: value.scope, received: value.delta.received, sent: value.delta.sent) {
                accountingOverflow = true
                scopedHistoryEligible = false
                sampleGapCount = min(sampleGapCount + 1, 9_007_199_254_740_991)
                predictionEngine.reset()
            } else {
                dailyScopeCoverage.observe(value)
            }
        }

        let activeSamples = samples.filter { $0.counters.interfaceID == activeInterface }
        if activeSpeedMeasured, isConnected, activeSamples.count == 1, let sample = activeSamples.first {
            let identity = activeInterface + "|" + sample.identity + "|" + sample.scope.rawValue
            throughputWindow.ingest(identity: identity, uptime: uptime,
                download: currentDownSpeed, upload: currentUpSpeed)
            let priorEventID = trafficEventDetector.latestEvent?.id
            trafficEventDetector.ingest(identity: identity, uptime: uptime, date: Date(),
                download: currentDownSpeed, upload: currentUpSpeed)
            if let event = trafficEventDetector.latestEvent, event.id != priorEventID {
                notifyNewTrafficEvent(event, uptime: uptime)
            }
        } else {
            throughputWindow.reset()
            trafficEventDetector.ingest(identity: nil, uptime: uptime, date: Date(), download: nil, upload: nil)
        }
        observeConnectionStability(at: uptime)
        refreshWiFiSignal(at: uptime)
        scheduleObservations(at: uptime)
        checkDailyCampusUsageNotice(at: uptime)
        updateForecast(samples: samples, deltas: deltas, elapsed: elapsed)

        if lastPeriodicSaveUptime.map({ uptime < $0 || uptime - $0 >= 10 }) ?? true {
            lastPeriodicSaveUptime = uptime
            flushProfileLedger()
            if !persistenceBlocked { savePersistedState() }
        }
        
        // 興大網路環境 (宿網或校園 Wi-Fi) 下啟用流量預警推播與急停防護
        checkAndSendSmartAlerts(at: uptime)
        
        syncNetworkProfileContext()
        refreshWiFiName()
        updateStatusBar(periodic: true)
        syncVisibleCenter()
        if campusUsageWindow?.window?.isVisible == true { updateQuickPanel() }

        if popover.isShown {
            pushDataToWebUI()
        }
    }

    var lastCriticalNotificationTime: TimeInterval = 0

    func updateForecast(samples: [ScopedInterfaceSample], deltas: [String: ScopedTrafficDelta], elapsed: Double) {
        let scope = sampledScopes[activeInterface] ?? .unknown
        guard isConnected, scope == .dorm || scope == .campusWifi else {
            predictionEngine.reset()
            predictionScope = .unknown
            predictionIdentity = []
            return
        }
        let scopedSamples = samples.filter { $0.scope == scope }
        let identity = Set(scopedSamples.map { $0.counters.interfaceID + "|" + $0.identity })
        if predictionScope != scope || predictionIdentity != identity {
            predictionEngine.reset()
            predictionScope = scope
            predictionIdentity = identity
        }
        guard !scopedSamples.isEmpty,
              !deltas.values.contains(where: { $0.delta.quality == .unknown || $0.scope == .unknown }),
              scopedSamples.allSatisfy({ deltas[$0.counters.interfaceID]?.scope == scope })
        else { predictionEngine.reset(); return }
        var rx: UInt64 = 0
        var tx: UInt64 = 0
        for sample in scopedSamples {
            guard let delta = deltas[sample.counters.interfaceID]?.delta,
                  delta.quality == .measured else { predictionEngine.reset(); return }
            let (nextRx, rxOverflow) = rx.addingReportingOverflow(delta.received)
            let (nextTx, txOverflow) = tx.addingReportingOverflow(delta.sent)
            guard !rxOverflow, !txOverflow else { predictionEngine.reset(); return }
            rx = nextRx
            tx = nextTx
        }
        predictionEngine.append(TrafficRateSample(seconds: elapsed, received: rx, sent: tx))
    }

    private func localQuotaAssessment() -> LocalQuotaAssessment? {
        let scope = sampledScopes[activeInterface] ?? .unknown
        guard let quota = activeReferenceQuota, hasLocalScopeEvidence(scope) else { return nil }
        return quota.assessment(for: trafficLedger.totals(for: scope))
    }

    func forecastPresentation() -> (message: String, level: String) {
        let assessment = localQuotaAssessment()
        let now = ProcessInfo.processInfo.systemUptime
        // A baseline gap is unavoidable after launch. Forecast only the
        // observed local counter, using a fresh, continuous recent window.
        // Missing historical bytes remain explicitly excluded.
        var forecast: QuotaForecast?
        if assessment != nil, workflowPowerGuard.allowsSampling, activeSpeedMeasured,
           let last = lastSampleUptime, now >= last, now - last <= 5,
           predictionScope == sampledScopes[activeInterface] {
            let (_, dl, ul) = getEffectiveUsedBytes()
            forecast = predictionEngine.forecast(receiveRemaining: UInt64(max(0, dlQuotaBytes - dl)),
                                                 sendRemaining: UInt64(max(0, ulQuotaBytes - ul)),
                                                 totalRemaining: UInt64(max(0, totalQuotaBytes - dl - ul)))
        }
        return LocalForecastPresentation.describe(assessment: assessment, forecast: forecast,
                                                  hasGaps: sampleGapCount > 0,
                                                  hasUnattributedTraffic: unattributedInBytes > 0 || unattributedOutBytes > 0)
    }

    private func pendingCampusThresholds() -> [(scope: NetworkScope, download: LocalQuotaTier, upload: LocalQuotaTier)] {
        guard isAlertEnabled, alertLedgerBlockedDay != currentDateString else { return [] }
        return [NetworkScope.dorm, .campusWifi].compactMap { scope in
            guard hasLocalScopeEvidence(scope), let quota = CampusReferenceQuota(scope: scope) else { return nil }
            let (download, upload) = quota.thresholdTiers(for: trafficLedger.totals(for: scope))
            let newDownload = download > downloadQuotaAlerts.recordedTier(day: currentDateString, scope: scope) ? download : .normal
            let newUpload = upload > uploadQuotaAlerts.recordedTier(day: currentDateString, scope: scope) ? upload : .normal
            return newDownload == .normal && newUpload == .normal ? nil : (scope, newDownload, newUpload)
        }
    }

    private func checkAndSendSmartAlerts(at uptime: TimeInterval) {
        guard isAlertEnabled, uptime >= campusThresholdCheckAfter,
              !campusThresholdCheckPending, !pendingCampusThresholds().isEmpty else { return }
        campusThresholdCheckAfter = uptime + 60
        campusThresholdCheckPending = true
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            DispatchQueue.main.async {
                guard let self else { return }
                self.campusThresholdCheckPending = false
                guard allowed else {
                    self.campusUsageNotice.status = "請在設定中允許門檻通知。"
                    return
                }
                self.deliverCampusThresholds()
            }
        }
    }

    private func deliverCampusThresholds() {
        guard workflowPowerGuard.allowsSampling else { return }
        for pending in pendingCampusThresholds() {
            guard let quota = CampusReferenceQuota(scope: pending.scope) else { continue }
            let day = currentDateString
            let totals = trafficLedger.totals(for: pending.scope)
            var lines: [String] = []
            if downloadQuotaAlerts.shouldNotify(day: day, scope: pending.scope, tier: pending.download, enabled: true) {
                lines.append(campusThresholdLine("下載", used: totals.received, limit: quota.download, tier: pending.download))
            }
            if uploadQuotaAlerts.shouldNotify(day: day, scope: pending.scope, tier: pending.upload, enabled: true) {
                lines.append(campusThresholdLine("上傳", used: totals.sent, limit: quota.upload, tier: pending.upload))
            }
            guard !lines.isEmpty else { continue }
            _ = quotaAlertLedger.shouldNotify(day: day, scope: pending.scope,
                                             tier: max(pending.download, pending.upload), enabled: true)
            guard savePersistedState() else {
                alertLedgerBlockedDay = day
                return
            }
            let content = UNMutableNotificationContent()
            let name = pending.scope == .dorm ? "宿舍網路" : "校園 Wi-Fi"
            content.title = "NetGuard · " + name + "用量提醒"
            content.body = lines.joined(separator: "\n") + "\n本機估計 · 校方每日參考門檻"
            let id = "netguard.campus-usage.threshold." + day + "." + pending.scope.rawValue + "." +
                String(pending.download.rawValue) + "." + String(pending.upload.rawValue)
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { [weak self] error in
                guard error != nil else { return }
                DispatchQueue.main.async {
                    self?.campusUsageNotice.status = "門檻通知未能送出，請檢查 macOS 通知設定。"
                }
            }
        }
    }

    private func campusThresholdLine(_ direction: String, used: UInt64, limit: UInt64, tier: LocalQuotaTier) -> String {
        let percent = tier == .critical ? 95 : tier == .high ? 85 : 70
        return "\(direction)已達 \(percent)% · " + CampusDailyUsage.amount(used) + "／" + CampusDailyUsage.reference(limit)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let campusNotice = notification.request.identifier.hasPrefix("netguard.campus-usage.")
        let trafficNotice = notification.request.identifier.hasPrefix("netguard.event.")
        completionHandler(campusNotice || trafficNotice ? [.banner, .list] : [])
    }

    private func requestCampusNoticePermission(_ action: @escaping (RealtimeTrafficApp) -> Void) {
        guard !campusUsageNotice.busy else { return }
        campusUsageNotice.busy = true
        campusUsageNotice.status = "確認 macOS 通知權限中"
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { [weak self] granted, error in
            let allowed = granted && error == nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.campusUsageNotice.busy = false
                guard allowed else {
                    self.campusUsageNotice.status = "請在「系統設定 → 通知」允許 NetGuard。"
                    return
                }
                self.campusUsageNotice.status = ""
                action(self)
            }
        }
    }

    @objc private func sendCampusUsageNow() {
        requestCampusNoticePermission { app in app.deliverCampusUsageNotice(daily: false) }
    }

    private func setDailyCampusUsageNotice(_ enabled: Bool) {
        if enabled {
            requestCampusNoticePermission { app in
                app.campusUsageNotice.dailyEnabled = true
                UserDefaults.standard.set(true, forKey: app.campusDailyEnabledKey)
                app.campusDailyCheckAfter = 0
            }
        } else {
            campusUsageNotice.dailyEnabled = false
            campusUsageNotice.status = ""
            UserDefaults.standard.set(false, forKey: campusDailyEnabledKey)
        }
    }

    private func dailyCampusNoticeDue() -> Bool {
        guard campusUsageNotice.dailyEnabled, !campusUsageNotice.busy,
              workflowPowerGuard.allowsSampling, campusDailyUsage().hasCampusSamples else { return false }
        let last = UserDefaults.standard.string(forKey: campusDailyDayKey)
        return CampusDailyUsage.shouldSendDaily(day: currentDateString, lastSent: last, now: Date())
    }

    private func checkDailyCampusUsageNotice(at uptime: TimeInterval) {
        guard !campusDailyCheckPending, uptime >= campusDailyCheckAfter, dailyCampusNoticeDue() else { return }
        campusDailyCheckAfter = uptime + 300
        campusDailyCheckPending = true
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            DispatchQueue.main.async {
                guard let self else { return }
                self.campusDailyCheckPending = false
                guard self.dailyCampusNoticeDue() else { return }
                guard allowed else {
                    self.campusUsageNotice.status = "每日通知暫停。請在「系統設定 → 通知」允許 NetGuard。"
                    return
                }
                self.deliverCampusUsageNotice(daily: true)
            }
        }
    }

    private func deliverCampusUsageNotice(daily: Bool) {
        let content = UNMutableNotificationContent()
        content.title = "NetGuard · 今日宿網與校園用量"
        content.body = campusDailyUsage().notificationBody
        let day = currentDateString
        let id = daily ? "netguard.campus-usage." + day : "netguard.campus-usage.manual"
        if daily { UserDefaults.standard.set(day, forKey: campusDailyDayKey) }
        campusUsageNotice.busy = true
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { [weak self] error in
            let failed = error != nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.campusUsageNotice.busy = false
                self.campusUsageNotice.status = failed ? "通知未能送出，請檢查 macOS 通知設定。" : "已交給 macOS 通知中心。"
            }
        }
    }

    // Fixed AppleScript program; external titles/messages are argv data, not code.
    func sendSystemNotification(title: String, body: String, isCritical: Bool = false) {
        guard isCritical else { return }
        let now = Date().timeIntervalSince1970
        guard (now - lastCriticalNotificationTime) > 14400.0 else { return }
        lastCriticalNotificationTime = now
        DispatchQueue.global(qos: .utility).async {
            _ = ProbeRunner.runApproved("/usr/bin/osascript", ["-e", "on run argv", "-e",
                "display notification (item 2 of argv) with title (item 1 of argv)",
                "-e", "end run", "--", title, body], timeout: 5)
        }
    }

    func formatSpeed(_ bytesPerSec: Double) -> String {
        rateDisplayUnit.format(bytesPerSec)
    }

    func formatBytes(_ b: Double) -> String {
        if b >= 1024 * 1024 * 1024 {
            return String(format: "%.2f GiB", b / (1024 * 1024 * 1024))
        } else if b >= 1024 * 1024 {
            return String(format: "%.1f MiB", b / (1024 * 1024))
        } else if b >= 1024 {
            return String(format: "%.0f KiB", b / 1024)
        } else {
            return String(format: "%.0f B", b)
        }
    }

    func getEffectiveUsedBytes() -> (total: Double, dl: Double, ul: Double) {
        // Provider ranking has unverified units and measurement time. Never merge
        // it with interface counters; both sources are presented independently.
        let dl = isCampusWifi ? wifiTodayInBytes : dormTodayInBytes
        let ul = isCampusWifi ? wifiTodayOutBytes : dormTodayOutBytes
        return (dl + ul, dl, ul)
    }

    func updateStatusBar(periodic: Bool = false) {
        guard let button = statusItem.button else { return }
        func setTitle(_ title: String, tooltip: String? = nil, accessibility: String? = nil) {
            if button.image != nil { button.image = nil }
            if button.imagePosition != .noImage { button.imagePosition = .noImage }
            if button.title != title { button.title = title }
            let tooltip = tooltip ?? title
            let accessibility = accessibility ?? title
            if button.toolTip != tooltip { button.toolTip = tooltip }
            if button.accessibilityLabel() != accessibility { button.setAccessibilityLabel(accessibility) }
            lastMenuBarDashboard = nil
            lastMenuBarAppearance = nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        let rateFresh = lastSampleUptime.map { now >= $0 && now - $0 <= 5 } ?? false
        let measured = isConnected && activeSpeedMeasured && rateFresh && !clockHeld && workflowPowerGuard.allowsSampling
        func tr(_ zh: String, _ en: String) -> String { barEnglish ? en : zh }
        let points = measured && displayMode == 0 && barComponents.contains(.graph) ? throughputWindow.recent(at: now) : []
        let speedUpload = measured ? "↑ " + formatSpeed(currentUpSpeed) : "↑ —"
        let speedDownload = measured ? "↓ " + formatSpeed(currentDownSpeed) : "↓ —"
        let rateText = measured ? speedDownload + " " + speedUpload : tr("即時網速未量測", "Speed unavailable")
        func showDashboard(upload: String, download: String, description: String, warning: Bool = false, status: String = "?") {
            let presentation = MenuBarDashboard(upload: upload, download: download,
                description: description, points: points, warning: warning, components: barComponents,
                speedUpload: speedUpload, speedDownload: speedDownload, statusText: status, english: barEnglish, palette: dashboardPalette,
                networkName: networkProfiles.alias ?? networkProfiles.ssid)
            let appearance = button.effectiveAppearance
            let appearanceChanged = lastMenuBarAppearance != appearance.name || button.image == nil
            let busy = measured && max(currentDownSpeed, currentUpSpeed) >= 256 * 1024
            if appearanceChanged || presentation.shouldRender(after: lastMenuBarDashboard,
                    elapsed: lastMenuBarRender.map { now - $0 }, periodic: periodic, busy: busy) {
                if !button.title.isEmpty { button.title = "" }
                if button.imagePosition != .imageOnly { button.imagePosition = .imageOnly }
                button.image = presentation.image(appearance: appearance)
                let detail = presentation.accessibilityDescription
                if button.toolTip != detail { button.toolTip = detail }
                if button.accessibilityLabel() != detail { button.setAccessibilityLabel(detail) }
                lastMenuBarDashboard = presentation
                lastMenuBarAppearance = appearance.name
                lastMenuBarRender = now
            }
        }
        
        if clockHeld {
            setTitle(tr("日期異常 · 暫停計量", "Clock error · paused"))
            return
        }
        if !isConnected {
            setTitle(tr("網路未確認", "Network unknown"))
            return
        }
        
        if accountingOverflow {
            setTitle(tr("流量紀錄不完整", "Incomplete accounting"))
            return
        }
        if let budget = currentNetworkBudget(), budget.limit != nil {
            let label = budget.remaining.map(NetworkProfilesModel.usageGB) ?? "—"
            if displayMode == 0 {
                showDashboard(upload: tr("月預算", "Monthly"), download: tr("剩 ", "Left ") + label,
                              description: budget.menuDescription)
            } else if displayMode == 2 {
                let detail = rateText + " · " + budget.menuDescription
                setTitle(rateText, tooltip: detail, accessibility: detail)
            } else {
                setTitle(budget.name + " · " + tr("剩 ", "Left ") + label, tooltip: budget.menuDescription, accessibility: budget.menuDescription)
            }
            return
        }
        if isQuotaRestricted {
            guard localQuotaAssessment() != nil else {
                if displayMode == 0 {
                    showDashboard(upload: tr("↑ 剩 —", "↑ Left —"), download: tr("↓ 剩 —", "↓ Left —"), description: tr("本機配額未確認", "Local quota unknown"))
                } else { setTitle(tr("配額未確認", "Quota unknown")) }
                return
            }
            let (totalUsed, dlUsed, ulUsed) = getEffectiveUsedBytes()
            let remTotalGB = max(0, totalQuotaBytes - totalUsed) / (1024 * 1024 * 1024)
            let remDlGB = max(0, dlQuotaBytes - dlUsed) / (1024 * 1024 * 1024)
            let remUlGB = max(0, ulQuotaBytes - ulUsed) / (1024 * 1024 * 1024)
            let bottleneckRemGB = min(remTotalGB, remDlGB, remUlGB)
            let maxUsagePct = max((totalUsed / totalQuotaBytes) * 100.0, (dlUsed / dlQuotaBytes) * 100.0, (ulUsed / ulQuotaBytes) * 100.0)
            
            let statusIcon: String
            let dotIcon: String
            let warningThreshold = isCampusWifi ? 2.5 : 1.5
            let dangerThreshold = isCampusWifi ? 1.0 : 0.7
            
            if maxUsagePct >= 90.0 || bottleneckRemGB <= dangerThreshold {
                statusIcon = "🚨"
                dotIcon = "🔴"
            } else if maxUsagePct >= 75.0 || bottleneckRemGB <= warningThreshold {
                statusIcon = "⚠️"
                dotIcon = "🟡"
            } else {
                statusIcon = isCampusWifi ? "📶" : "🌐"
                dotIcon = "🟢"
            }
            
            let displayGB = remDlGB
            
            switch displayMode {
            case 0:
                let warning = maxUsagePct >= 75.0 || bottleneckRemGB <= warningThreshold
                let highRisk = maxUsagePct >= 90.0 || bottleneckRemGB <= dangerThreshold
                showDashboard(upload: String(format: tr("↑ 剩 %.2f GiB", "↑ Left %.2f GiB"), remUlGB),
                    download: String(format: tr("↓ 剩 %.2f GiB", "↓ Left %.2f GiB"), remDlGB),
                    description: highRisk ? tr("本機估計：高用量，非校方確認餘額", "Local estimate: high usage; not provider balance") :
                        (warning ? tr("本機估計：接近額度，非校方確認餘額", "Local estimate: near quota; not provider balance") : tr("本機估計剩餘，非校方確認餘額", "Estimated remaining; not provider balance")),
                    warning: warning, status: highRisk ? "!!" : (warning ? "!" : tr("估計", "Est.")))
            case 1:
                setTitle(String(format: tr("%@ 剩 %.2f GiB", "%@ Left %.2f GiB"), statusIcon, displayGB))
            case 2:
                setTitle(rateText)
            case 3:
                setTitle(String(format: "%@ %.2f GiB", dotIcon, displayGB))
            case 4:
                setTitle(String(format: "%.2f GiB", displayGB))
            default:
                setTitle(String(format: "%@ %.2f GiB", statusIcon, displayGB))
            }
        } else {
            // Preserve real observed usage without guessing network identity.
            guard let usage = nonQuotaUsageDisplay() else {
                if displayMode == 0 {
                    showDashboard(upload: "↑ —", download: "↓ —",
                        description: tr("網路歸屬或本機用量未確認", "Network or local usage unknown"))
                } else if displayMode == 2 {
                    setTitle(rateText)
                } else {
                    setTitle(tr("流量未確認", "Usage unknown"))
                }
                return
            }
            let aggregate = usage.kind == .allObserved
            let dl = formatBytes(Double(usage.totals.received))
            let ul = formatBytes(Double(usage.totals.sent))
            let total = formatBytes(Double(usage.totals.received) + Double(usage.totals.sent))
            let prefix = aggregate ? tr("總 ", "All ") : tr("用 ", "Used ")
            let description = aggregate
                ? tr("今日全部網路本機已觀測合計，含未分類；非目前單一網路用量", "All networks today, locally observed, including unclassified; not current network alone")
                : tr("今日外部網路分類累計，本機觀測；實際配額未確認", "External usage today, locally observed; quota unknown")
            switch displayMode {
            case 0:
                showDashboard(upload: "↑ " + prefix + ul,
                    download: "↓ " + prefix + dl, description: description,
                    status: aggregate ? tr("未分類", "Scope ?") : tr("用量", "Used"))
            case 2:
                setTitle(rateText)
            default:
                // Even compact modes must distinguish all-network totals.
                setTitle(prefix + total, tooltip: description, accessibility: description + "; " + total)
            }
        }
    }

    func syncWithTop100Server() {
        guard workflowPowerGuard.allowsOptionalProbes, !clockHeld else { return }
        guard isDormNetwork, isConnected, !currentIP.isEmpty else {
            providerObservation = nil
            providerPollGate.invalidate()
            return
        }
        guard let requestID = providerPollGate.begin(at: ProcessInfo.processInfo.systemUptime) else { return }
        let expectedIP = currentIP
        let expectedDay = getTodayString()
        DispatchQueue.global(qos: .background).async { [weak self] in
            guard let self = self else { return }
            var result: ProviderObservation?
            defer {
                let observation = result
                DispatchQueue.main.async {
                    let applicable = self.isConnected && self.isDormNetwork &&
                        self.currentIP == expectedIP && self.getTodayString() == expectedDay &&
                        self.workflowPowerGuard.allowsOptionalProbes
                    if !applicable { self.providerPollGate.invalidate() }
                    let usable = observation?.isUsableRanking(for: expectedDay, now: Date()) == true
                    // A valid absent ranking is an observation, not a safe state.
                    let observedAbsent = observation?.isRecognizedAbsence(for: expectedDay, now: Date()) == true
                    guard self.providerPollGate.finish(requestID, usable: usable || observedAbsent) else { return }
                    self.providerObservation = observation
                    if self.popover != nil && self.popover.isShown { self.pushDataToWebUI() }
                }
            }
            guard let scriptPath = Bundle.main.url(forResource: "traffic_monitor", withExtension: "py")?.path else { return }
            guard case .success(let output) = ProbeRunner.runApproved("/usr/bin/python3", [scriptPath, "--json"], timeout: 15),
                  let data = output.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["schema_version"] as? Int == 1,
                  json["ip"] as? String == expectedIP,
                  let top = json["top100"] as? [String: Any],
                  let encoded = try? JSONSerialization.data(withJSONObject: top),
                  let observation = try? JSONDecoder().decode(ProviderObservation.self, from: encoded)
            else { return }
            result = observation
        }
    }

    private var loginItemURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/" + LoginItemConfiguration.label + ".plist")
    }

    private enum LoginItemState { case absent, configured, unknown }
    private func loginItemState() -> LoginItemState {
        guard let executable = Bundle.main.executableURL?.path else { return .unknown }
        do {
            guard let data = try HistoryFileAccess.read(loginItemURL, limit: LoginItemConfiguration.maximumBytes)
            else { return .absent }
            return LoginItemConfiguration.matches(data, executable: executable) ? .configured : .unknown
        } catch { return .unknown }
    }

    func toggleLaunchAtLogin() {
        guard let executable = Bundle.main.executableURL?.path else { return }
        do {
            let url = loginItemURL
            let limit = LoginItemConfiguration.maximumBytes
            if let existing = try HistoryFileAccess.read(url, limit: limit) {
                guard LoginItemConfiguration.matches(existing, executable: executable)
                else { throw HistoryStoreError.invalidRecord }
                try HistoryFileAccess.removeIfUnchanged(url, expected: existing, limit: limit)
            } else {
                try HistoryFileAccess.replaceIfUnchanged(url, expected: nil,
                    data: LoginItemConfiguration.encode(executable: executable), limit: limit)
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "登入啟動設定無法安全變更"
            alert.informativeText = "設定可能不屬於目前版本、已變更或寫入結果不明。請在系統設定中確認；本程式不會強制覆寫。"
            alert.runModal()
        }
    }

    func showContextMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector, symbol: String? = nil,
                  key: String = "", checked: Bool? = nil, enabled: Bool = true) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.target = self
            entry.isEnabled = enabled
            if let checked { entry.state = checked ? .on : .off }
            if let symbol { entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            return entry
        }
        func submenu(_ title: String, _ entries: [NSMenuItem]) {
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let child = NSMenu()
            child.autoenablesItems = false
            for entry in entries { child.addItem(entry) }
            parent.submenu = child
            parent.isEnabled = true
            menu.addItem(parent)
        }
        menu.addItem(item("開啟管理中心", #selector(openManagementCenter), symbol: "square.grid.2x2"))
        menu.addItem(item("設定…", #selector(openNativeSettings), symbol: "gearshape", key: ","))
        menu.addItem(item("首次使用引導", #selector(openNetworkOnboarding), symbol: "questionmark.circle"))
        menu.addItem(item("查看今日網路用量", #selector(openCampusUsage), symbol: "chart.bar"))
        menu.addItem(item("發送今日宿網與校園用量", #selector(sendCampusUsageNow), symbol: "bell"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(item("重要工作模式", #selector(toggleFocusMode), checked: workflowPowerGuard.focusEnabled))
        menu.addItem(item("流量用量提醒", #selector(handleToggleAlert), checked: isAlertEnabled))
        let canSelectScope = manualScopeCandidate() != nil
        submenu("網路分類 · " + networkTypeName, [
            item("我的網路／命名與辨識", #selector(openNativeManagement)),
            item("自動偵測", #selector(setNetModeAuto), checked: networkModeOverride == 0),
            item("宿網（本機估計）", #selector(setNetModeDorm), checked: networkModeOverride == 1, enabled: canSelectScope),
            item("校園 Wi-Fi（本機估計）", #selector(setNetModeWifi), checked: networkModeOverride == 2, enabled: canSelectScope),
            item("外部網路（配額未確認）", #selector(setNetModeExt), checked: networkModeOverride == 3, enabled: canSelectScope)
        ])
        submenu("選單列樣式", [
            item("自訂組合", #selector(setMode0), checked: displayMode == 0),
            item("容量與文字", #selector(setMode1), checked: displayMode == 1),
            item("即時雙向網速", #selector(setMode2), checked: displayMode == 2),
            item("容量與狀態", #selector(setMode3), checked: displayMode == 3),
            item("純數字", #selector(setMode4), checked: displayMode == 4)
        ])
        let login = loginItemState()
        submenu("進階工具", [
            item("歷史流量與匯出", #selector(openHistoryAnalytics)),
            item("網路連線", #selector(openNativeManagement)),
            item("登入時啟動", #selector(handleToggleAutoLaunch), checked: login == .configured, enabled: login != .unknown),
            item("盒蓋／睡眠傳輸提醒", #selector(handleToggleLidGuard), checked: isLidGuardEnabled),
            item("離座傳輸提醒（10 分鐘）", #selector(handleToggleIdleGuard), checked: isIdleGuardEnabled),
            item("P2P 風險提示（不終止程序）", #selector(handleToggleP2PShield), checked: isP2PShieldAutoKillEnabled),
            item("校方鎖卡狀態（需官方核對）", #selector(handleCheckBlocklistNow)),
            item("背景流量檢查提醒", #selector(handlePanicFreeze), key: "p"),
            item("重設採樣基準（保留今日紀錄）", #selector(manualResetToday)),
            item(nativePanelEnabled ? "切換至舊版面板" : "切換至原生面板", #selector(toggleNativePanelPreview))
        ])
        menu.addItem(NSMenuItem.separator())
        menu.addItem(item("退出 NetGuard", #selector(quitApp), symbol: "power", key: "q"))
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func clearManualScope() {
        guard manualScopeSelection != nil else { return }
        manualScopeSelection = nil
        sampledScopes.removeValue(forKey: activeInterface)
        activeSpeedMeasured = false
        predictionEngine.reset()
        providerObservation = nil
        providerPollGate.invalidate()
    }

    private func manualScopeCandidate() -> ScopedInterfaceSample? {
        let now = ProcessInfo.processInfo.systemUptime
        guard isConnected, workflowPowerGuard.allowsSampling,
              let last = lastSampleUptime, now >= last, now - last <= 5 else { return nil }
        let candidates = lastConnectionSamples.filter { $0.counters.interfaceID == activeInterface }
        guard candidates.count == 1, let sample = candidates.first,
              ManualScopeSelection(scope: .dorm, sample: sample) != nil else { return nil }
        return sample
    }

    private func freshManualScopeCandidate() -> ScopedInterfaceSample? {
        guard isConnected, workflowPowerGuard.allowsSampling else { return nil }
        let samples = readScopedInterfaces()
        let candidates = samples.filter { $0.counters.interfaceID == activeInterface }
        guard candidates.count == 1, let sample = candidates.first,
              ManualScopeSelection(scope: .dorm, sample: sample) != nil else { return nil }
        lastConnectionSamples = samples
        lastSampleUptime = ProcessInfo.processInfo.systemUptime
        return sample
    }

    private func setManualScope(_ scope: NetworkScope?) {
        let next: ManualScopeSelection?
        if let scope {
            guard let sample = manualScopeCandidate() ?? freshManualScopeCandidate(),
                  let selection = ManualScopeSelection(scope: scope, sample: sample) else { return }
            next = selection
        } else {
            next = nil
        }
        clearManualScope()
        manualScopeSelection = next
        if let scope, next != nil {
            sampledScopes[activeInterface] = scope
        } else {
            sampledScopes.removeValue(forKey: activeInterface)
        }
        activeSpeedMeasured = false
        predictionEngine.reset()
        providerObservation = nil
        providerPollGate.invalidate()
        savePersistedState()
        updateStatusBar()
        pushDataToWebUI()
    }

    @objc func setNetModeAuto() { setManualScope(nil) }
    @objc func setNetModeDorm() { setManualScope(.dorm) }
    @objc func setNetModeWifi() { setManualScope(.campusWifi) }
    @objc func setNetModeExt() { setManualScope(.external) }

    @objc func handleToggleAutoLaunch() { toggleLaunchAtLogin() }
    @objc func handleToggleAlert() { isAlertEnabled = !isAlertEnabled; savePersistedState() }
    @objc func handleToggleLidGuard() {
        isLidGuardEnabled = !isLidGuardEnabled
        savePersistedState()
        pushDataToWebUI()
        if !isLidGuardEnabled && isLidCurrentlyClosed {
            isLidCurrentlyClosed = false
            deactivateLidGuard(reason: "盒蓋防護已手動關閉")
        }
    }

    @objc func handleToggleIdleGuard() {
        isIdleGuardEnabled = !isIdleGuardEnabled
        savePersistedState()
        pushDataToWebUI()
        if !isIdleGuardEnabled && isUserCurrentlyIdle {
            isUserCurrentlyIdle = false
            deactivateIdleGuard(reason: "離座防護已手動關閉")
        }
    }

    @objc func handleToggleWifiFailover() {
        reportNetworkMutationUnavailable()
    }

    @objc func handleManualSwitchToWifi() {
        switchToWifi(reason: "手動觸發免拔線切換")
    }

    @objc func handleRestoreWired() {
        failoverCooldownUntil = Date().timeIntervalSince1970 + 600
        restoreWiredNetwork(reason: "手動恢復有線宿網")
    }

    @objc func handlePanicFreeze() {
        if !pausedPIDs.isEmpty {
            deactivateLidGuard(reason: "手動解除省流")
        } else {
            activateLidGuard(reason: "⚡ 一鍵急救省流")
        }
        pushDataToWebUI()
    }

    @objc func handleToggleSplitRouting() {
        reportNetworkMutationUnavailable()
    }

    @objc func handleToggleMidnightSchedule() {
        reportNetworkMutationUnavailable()
    }

    @objc func handleToggleSpeedAutoSwitch() {
        reportNetworkMutationUnavailable()
    }

    @objc func handleRunSpeedRaceNow() {
        evaluateDualNetworkSpeedAndSwitch(forceSpeedBurst: true, manualTrigger: true)
    }

    @objc func handleToggleP2PShield() {
        isP2PShieldAutoKillEnabled = false
        killCurrentP2PApp()
        pushDataToWebUI()
    }

    @objc func handleKillP2PApp() {
        killCurrentP2PApp()
    }

    @objc func handleCheckBlocklistNow() {
        checkIpBlocklist()
    }

    @objc func openIpBlock() {
        if let url = URL(string: "https://ipblock.nchu.edu.tw/cblocklist_public.php") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func setMode0() { displayMode = 0; savePersistedState(); updateStatusBar() }
    @objc func setMode1() { displayMode = 1; savePersistedState(); updateStatusBar() }
    @objc func setMode2() { displayMode = 2; savePersistedState(); updateStatusBar() }
    @objc func setMode3() { displayMode = 3; savePersistedState(); updateStatusBar() }
    @objc func setMode4() { displayMode = 4; savePersistedState(); updateStatusBar() }

    @objc func manualRefresh() {
        detectActiveNetwork()
        syncWithTop100Server()
        measurePingLatency()
        inspectTopAppConsumers()
        pushDataToWebUI()
    }

    @objc func manualResetToday() {
        // Reset sampling continuity, never erase observed bytes or imply a
        // provider quota reset.
        initHardwareCounters()
        sampleGapCount = min(sampleGapCount + 1, Int(DailyTrafficLedger.maximumTotal))
        savePersistedState()
        updateStatusBar()
        pushDataToWebUI()
    }

    @objc func openTop100() {
        if let url = URL(string: "https://top100.nchu.edu.tw") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openIPMS() {
        sendSystemNotification(title: "官方申請網址未確認", body: "舊版 HTTP 位址未驗證；請由學校計中官方網站尋找申請入口。", isCritical: false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopWiFiChangeObservation()
        flushProfileLedger()
    }

    @objc func quitApp() {
        pathMonitor?.cancel()
        savePersistedState()
        NSApplication.shared.terminate(nil)
    }
}

// Local compatibility check exits before constructing AppKit or the production delegate.
if CommandLine.arguments.dropFirst().contains("--netguard-qa-heartbeat-fixture") {
    exit(QAHealthReporter.fixture())
}
if CommandLine.arguments.dropFirst().contains("--netguard-udp-check") {
    exit(HostProbeCheck.runFlowCheck(transport: .udp))
}
if CommandLine.arguments.dropFirst().contains("--netguard-flow-check") {
    exit(HostProbeCheck.runFlowCheck())
}
if CommandLine.arguments.dropFirst().contains("--netguard-host-check") {
    exit(HostProbeCheck.run())
}
let app = NSApplication.shared
// Fixture mode bypasses the production delegate entirely.
let fixtureArguments = ["--netguard-smoke", "--netguard-onboarding-fixture"]
let delegate: NSApplicationDelegate = CommandLine.arguments.dropFirst().contains(where: fixtureArguments.contains)
    ? NetGuardSmokeDelegate() : RealtimeTrafficApp()
app.delegate = delegate
withExtendedLifetime(delegate) { app.run() }
