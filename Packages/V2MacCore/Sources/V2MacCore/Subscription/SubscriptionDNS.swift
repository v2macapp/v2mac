import Foundation

/// Spec 6.1, Subscription DNS: a DNS-over-HTTPS server for V2Mac's own direct requests
/// (subscriptions, update checks, region packs, rule sets), so a poisoned or watched local
/// resolver does not see or alter them. Empty uses the system's DNS.
public enum SubscriptionDNS {
    public static let presets = ["https://cloudflare-dns.com/dns-query", "https://dns.google/dns-query", "https://dns.quad9.net/dns-query"]

    /// The DoH URL in `text`, or nil when it is empty or not an `https://` URL with a host.
    public static func url(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.lowercased().hasPrefix("https://"), let url = URL(string: t), let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}
