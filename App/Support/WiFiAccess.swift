import AppKit
import CoreLocation
import CoreWLAN

/// Spec 8.6, Scenes: macOS gives an app the Wi-Fi network's name only with Location access.
@MainActor @Observable
final class WiFiAccess: NSObject, CLLocationManagerDelegate {
    static let shared = WiFiAccess()
    private let manager = CLLocationManager()
    private(set) var status: CLAuthorizationStatus

    override private init() {
        status = manager.authorizationStatus
        super.init()
        manager.delegate = self
    }

    var isAllowed: Bool { status == .authorizedAlways }
    var isDenied: Bool { status == .denied || status == .restricted }

    /// Asks once; after a refusal only System Settings can change it.
    func request() {
        if isDenied {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!)
        } else if status == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
    }

    /// The Wi-Fi network's name; nil off Wi-Fi or without access.
    var currentSSID: String? { isAllowed ? CWWiFiClient.shared().interface()?.ssid() : nil }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in self.status = status }
    }
}
