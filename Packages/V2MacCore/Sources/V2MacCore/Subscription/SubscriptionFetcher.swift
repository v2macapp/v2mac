import Foundation
import Network

public enum FetchRoute: Sendable, Equatable {
    /// Plain `URLSession`.
    case direct
    /// Through the running core's local SOCKS5 listener.
    case proxy(host: String, port: Int, username: String?, password: String?)

    public static func localProxy(port: Int, username: String? = nil, password: String? = nil) -> FetchRoute {
        .proxy(host: "127.0.0.1", port: port, username: username, password: password)
    }
}

public struct SubscriptionFetcher: Sendable {
    public var userAgent: String
    public var timeout: TimeInterval
    public var maxBytes: Int
    /// Sent with every request after the User-Agent, e.g. `DeviceHeaders` (spec 6.1).
    public var extraHeaders: [String: String]

    public init(userAgent: String, extraHeaders: [String: String] = [:], timeout: TimeInterval = 15, maxBytes: Int = 10 * 1024 * 1024) {
        self.userAgent = userAgent
        self.extraHeaders = extraHeaders
        self.timeout = timeout
        self.maxBytes = maxBytes
    }

    /// Downloads the raw body and response headers (any 2xx accepted, redirects followed unless https → http).
    public func download(url: URL, route: FetchRoute) async throws -> (body: Data, headers: [String: String]) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else {
            throw SubscriptionError.invalidURL
        }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }
        request.timeoutInterval = timeout

        do {
            let (body, http) = try await BoundedFetch.data(for: request, route: route, timeout: timeout, maxBytes: maxBytes)
            guard (200..<300).contains(http.statusCode) else { throw SubscriptionError.http(http.statusCode) }
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                if let k = k as? String, let v = v as? String { headers[k.lowercased()] = v }
            }
            return (body, headers)
        } catch let error as SubscriptionError {
            throw error
        } catch is BoundedFetch.TooLarge {
            throw SubscriptionError.tooLarge
        } catch let error as URLError {
            throw SubscriptionError.network(error.localizedDescription)
        }
    }

    public func fetch(url: URL, route: FetchRoute) async throws -> SubscriptionResult {
        let (body, headers) = try await download(url: url, route: route)
        return try SubscriptionParser.parse(body: body, headers: headers)
    }
}

/// Spec 6.1: the opt-in device headers that subscription panels use to limit devices.
public enum DeviceHeaders {
    /// `id` is the app's own random device ID, never the Mac's hardware UUID.
    public static func make(id: String, osVersion: OperatingSystemVersion, model: String) -> [String: String] {
        [
            "x-hwid": id,
            "x-device-os": "macOS",
            "x-ver-os": "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)",
            "x-device-model": model,
        ]
    }

    /// The Mac's model identifier, e.g. `Mac14,2`.
    public static var currentModel: String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "Mac" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "Mac" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
