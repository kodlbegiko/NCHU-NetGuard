/// Reuses the measured physical counter delta only when both endpoints
/// resolve to the same saved network profile and link identity.
public struct ProfileTrafficAttribution: Sendable {
    private var previous: (id: String, associationID: String, link: ManualScopeSelection)?

    public init() {}
    public mutating func reset() { previous = nil }

    public mutating func ingest(profileID: String?, associationID: String?, sample: ScopedInterfaceSample?,
                                delta: ScopedTrafficDelta?) -> TrafficDelta? {
        let prior = previous
        previous = nil
        guard let profileID, let associationID, let sample,
              let link = ManualScopeSelection(scope: .external, sample: sample) else { return nil }
        previous = (profileID, associationID, link)
        guard let prior, prior.id == profileID, prior.associationID == associationID, prior.link.matches(sample),
              let delta, delta.delta.quality == .measured else { return nil }
        return delta.delta
    }
}
