import Foundation
import Network
import V2MacCore

/// Spec 6.1, Subscription DNS. Network's default privacy context covers every `URLSession` and
/// connection in this process, so all of V2Mac's own requests resolve through the DoH server.
/// The core is a separate process and keeps its own DNS settings.
enum OwnDNS {
    static func apply() {
        if let url = SubscriptionDNS.url(Prefs.subscriptionDNS) {
            NWParameters.PrivacyContext.default.requireEncryptedNameResolution(true, fallbackResolver: .https(url, serverAddresses: []))
        } else {
            NWParameters.PrivacyContext.default.requireEncryptedNameResolution(false, fallbackResolver: nil)
        }
    }
}
