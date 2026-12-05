import Foundation

extension RoutingMode: Codable {}

/// Spec 8.6, Scenes: the routing mode to use on a Wi-Fi network, picked at connect and after every
/// network change. Stored in `scenes` as JSON; empty text is no scenes.
public struct Scenes: Codable, Sendable, Equatable {
    public struct Scene: Codable, Sendable, Hashable, Identifiable {
        public var id = UUID()
        /// The Wi-Fi network's name, compared exactly.
        public var wifi: String
        public var mode: RoutingMode

        public init(wifi: String, mode: RoutingMode) {
            self.wifi = wifi
            self.mode = mode
        }
    }

    public var scenes: [Scene] = []
    /// The mode on any other network, wired or Wi-Fi; nil keeps the current mode.
    public var other: RoutingMode?

    public init(scenes: [Scene] = [], other: RoutingMode? = nil) {
        self.scenes = scenes
        self.other = other
    }

    public var isEmpty: Bool { scenes.isEmpty && other == nil }

    /// The mode for the network `ssid` names (nil: not on Wi-Fi, or its name cannot be read);
    /// nil when nothing applies and the current mode stays.
    public func mode(wifi ssid: String?) -> RoutingMode? {
        if let ssid, let scene = scenes.first(where: { !$0.wifi.isEmpty && $0.wifi == ssid }) { return scene.mode }
        return other
    }

    public static func decode(_ json: String) -> Scenes {
        (try? JSONDecoder().decode(Scenes.self, from: Data(json.utf8))) ?? Scenes()
    }

    public var encoded: String {
        isEmpty ? "" : (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}
