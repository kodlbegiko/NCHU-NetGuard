import Foundation

/// Categorizes macOS network interfaces to prevent double-counting VPN/virtual tunnels (NG-002).
public enum InterfaceKind: String, Codable, Sendable, Equatable {
    case physical
    case vpnTunnel
    case loopback
    case virtualSystem
    case unknown

    /// Only physical interfaces contribute to physical link totals; VPN/tunnel bytes
    /// traverse a physical NIC underneath and would double-count if summed together.
    public var isCountedInPhysicalTotal: Bool {
        self == .physical
    }
}

public enum InterfaceClassifier {
    private static let vpnPrefixes = ["utun", "ipsec", "ppp", "wg"]
    private static let loopbackPrefixes = ["lo"]
    private static let virtualPrefixes = [
        "awdl", "llw", "bridge", "ap", "anpi", "gif", "stf", "vmenet", "feth", "XHC", "pktap"
    ]
    private static let physicalPrefixes = ["en", "pdp_ip"]

    public static func classify(_ interfaceName: String) -> InterfaceKind {
        let name = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .unknown }

        if loopbackPrefixes.contains(where: { name.hasPrefix($0) }) {
            return .loopback
        }
        if vpnPrefixes.contains(where: { name.hasPrefix($0) }) {
            return .vpnTunnel
        }
        if virtualPrefixes.contains(where: { name.hasPrefix($0) }) {
            return .virtualSystem
        }
        if physicalPrefixes.contains(where: { name.hasPrefix($0) }) {
            return .physical
        }
        return .unknown
    }
}
