import NetGuardCore

/// A local observation of one scope, not an estimate derived from unrelated interfaces.
public struct ScopedCounterObservation: Equatable, Sendable {
    public let freshness: DataFreshness
    public let rxBytesPerSecond: Double
}

/// Attribution is assigned by observed network evidence. UI profile selection is not an input.
public struct InterfaceScopeAttribution: Sendable {
    public private(set) var generation: UInt64 = 0
    private var scopes: [String: QuotaScope] = [:]
    private var previousSampleScopes: [String: QuotaScope] = [:]

    public init() {}

    public mutating func beginProbe() -> UInt64 {
        generation &+= 1
        return generation
    }

    public mutating func invalidate(interface: String? = nil) {
        generation &+= 1
        if let interface {
            scopes.removeValue(forKey: interface)
            previousSampleScopes.removeValue(forKey: interface)
        } else {
            scopes.removeAll()
            clearIntervalBaseline()
        }
    }

    @discardableResult
    public mutating func publish(_ scopes: [String: QuotaScope], for probe: UInt64) -> Bool {
        guard probe == generation else { return false }
        self.scopes = scopes
        return true
    }

    public func scope(for interface: String) -> QuotaScope {
        scopes[interface] ?? .unclassified
    }

    public mutating func clearIntervalBaseline() {
        previousSampleScopes.removeAll()
    }

    /// A counter delta spans two samples. Only attribute it when both ends agree.
    /// When evidence changed, was invalidated, or went missing, the caller retains that delta as unclassified.
    public mutating func stableInterfaces(in sample: Set<String>) -> Set<String> {
        let stable = sample.filter { previousSampleScopes[$0] == scope(for: $0) }
        previousSampleScopes = Dictionary(uniqueKeysWithValues: sample.map { ($0, scope(for: $0)) })
        return stable
    }

    /// Requires a measured stable interval on every sampled physical interface assigned to this scope.
    /// A partial sum would look like low usage and is deliberately unavailable.
    public func measuredDownloadRate(
        for scope: QuotaScope,
        sampledInterfaces: Set<String>,
        stableInterfaces: Set<String>,
        byInterface: [String: LiveTransferRate]
    ) -> Double? {
        var hasPhysical = false
        var rate = 0.0
        for name in sampledInterfaces where self.scope(for: name) == scope && InterfaceClassifier.classify(name).isCountedInPhysicalTotal {
            guard stableInterfaces.contains(name), let measurement = byInterface[name] else { return nil }
            rate += measurement.rxBytesPerSecond
            hasPhysical = true
        }
        return hasPhysical && rate.isFinite ? rate : nil
    }

    public func observe(
        _ scope: QuotaScope,
        summaries: [InterfaceDailySummary],
        sampledInterfaces: Set<String>,
        hasRestoredHistory: Bool
    ) -> ScopedCounterObservation {
        let sampled = summaries.filter {
            $0.kind.isCountedInPhysicalTotal &&
            sampledInterfaces.contains($0.interfaceName) &&
            self.scope(for: $0.interfaceName) == scope
        }
        guard !sampled.isEmpty else {
            return ScopedCounterObservation(freshness: .unknown, rxBytesPerSecond: 0)
        }
        let freshness: DataFreshness
        if sampled.allSatisfy({ $0.freshness == .unknown }) {
            freshness = .unknown
        } else if !hasRestoredHistory || sampled.contains(where: { $0.freshness != .fresh }) {
            freshness = .stale
        } else {
            freshness = .fresh
        }
        return ScopedCounterObservation(
            freshness: freshness,
            rxBytesPerSecond: sampled.reduce(0) { $0 + $1.rxBytesPerSec }
        )
    }
}
