import Foundation
@preconcurrency import CoreLocation

/// On macOS, access-point identity may be hidden unless the user permits location access.
/// This adapter never starts location updates or reads geographic coordinates.
final class WiFiIdentityPermission: NSObject, CLLocationManagerDelegate {
    enum Status: Sendable {
        case pending, allowed, denied
    }

    private let manager = CLLocationManager()
    private let changed: @Sendable (Status) -> Void

    init(changed: @escaping @Sendable (Status) -> Void) {
        self.changed = changed
        super.init()
        manager.delegate = self
    }

    func request() {
        let status = manager.authorizationStatus
        changed(Self.project(status))
        if status == .notDetermined { manager.requestWhenInUseAuthorization() }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        changed(Self.project(manager.authorizationStatus))
    }

    private static func project(_ value: CLAuthorizationStatus) -> Status {
        switch value {
        case .notDetermined: return .pending
        case .authorizedAlways, .authorizedWhenInUse: return .allowed
        default: return .denied
        }
    }
}
