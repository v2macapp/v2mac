import Foundation

/// Spec 8.4, Proxy chain: a share-link server that connects through another share-link server.
/// It runs as a full config of two outbounds, so routing, Via, WARP, TUN names, the kill switch,
/// fragment and the upstream proxy all treat it the way they treat any full config with a dialer chain.
public enum ProxyChain {
    public static let serverTag = "proxy"
    public static let hopTag = "chain-hop"
    /// Stands in for a hop that no longer exists, so the server is never reached directly.
    public static let missingHop: JSONValue = ["protocol": "blackhole"]

    /// `server` dialling through `hop`: `Client → hop → server → site`.
    public static func config(server: JSONValue, hop: JSONValue) -> JSONValue {
        let stream = server["streamSettings"] ?? [:]
        let sockopt = (stream["sockopt"] ?? [:]).setting("dialerProxy", to: .string(hopTag))
        let first = InsecureTLS.stripping(server).setting("tag", to: .string(serverTag)).setting("streamSettings", to: stream.setting("sockopt", to: sockopt))
        return ["outbounds": [first, InsecureTLS.stripping(hop).setting("tag", to: .string(hopTag))]]
    }
}
