import Darwin
import Foundation

/// A well-known public address to ping from the menu bar panel (spec 10.5).
public struct PingTarget: Identifiable, Hashable, Sendable {
    public let name: String
    public let address: String
    public var id: String { address }

    public static let wellKnown = [
        PingTarget(name: "Cloudflare", address: "1.1.1.1"),
        PingTarget(name: "Google", address: "8.8.8.8"),
        PingTarget(name: "Level3", address: "4.2.2.4"),
        PingTarget(name: "Quad9", address: "9.9.9.9"),
        PingTarget(name: "OpenDNS", address: "208.67.222.222"),
        PingTarget(name: "AdGuard", address: "94.140.14.14"),
        PingTarget(name: "Control D", address: "76.76.2.0"),
    ]
}

/// One ICMP echo, as `ping` sends. macOS allows it without root on a datagram socket.
public enum ICMPPing {
    /// Milliseconds until the reply, or nil when none came. IPv4 addresses only.
    /// `interface` pins the echo to a network, so that it does not enter the TUN.
    public static func ping(_ address: String, interface: String? = nil, timeout: TimeInterval = 2) async -> Double? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: send(address, interface: interface, timeout: timeout))
            }
        }
    }

    private static func send(_ address: String, interface: String?, timeout: TimeInterval) -> Double? {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        guard inet_pton(AF_INET, address, &target.sin_addr) == 1 else { return nil }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if let interface {
            var index = if_nametoindex(interface)
            guard index != 0, setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0 else { return nil }
        }

        let token = (0..<4).map { _ in UInt8.random(in: 0...255) }
        let packet = echoRequest(token: token)
        let start = ContinuousClock.now
        let sent = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard sent == packet.count else { return nil }

        var buffer = [UInt8](repeating: 0, count: 1500)
        while true {
            let left = timeout * 1000 - (ContinuousClock.now - start) / .milliseconds(1)
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard left > 0, poll(&descriptor, 1, Int32(left.rounded(.up))) > 0 else { return nil }
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { return nil }
            // The socket can also see answers to other programs' pings.
            if isReply(buffer[..<count], token: token) { return (ContinuousClock.now - start) / .milliseconds(1) }
        }
    }

    /// `token` is the identifier and sequence number, by which the reply is known.
    static func echoRequest(token: [UInt8]) -> [UInt8] {
        var packet: [UInt8] = [8, 0, 0, 0] + token + [UInt8](repeating: 0, count: 56)
        var sum: UInt32 = 0
        for i in stride(from: 0, to: packet.count, by: 2) { sum += UInt32(packet[i]) << 8 | UInt32(packet[i + 1]) }
        while sum > 0xFFFF { sum = sum & 0xFFFF + sum >> 16 }
        let checksum = ~UInt16(sum)
        packet[2] = UInt8(checksum >> 8)
        packet[3] = UInt8(checksum & 0xFF)
        return packet
    }

    /// macOS hands over the IPv4 header too.
    static func isReply(_ bytes: ArraySlice<UInt8>, token: [UInt8]) -> Bool {
        guard let first = bytes.first else { return false }
        let icmp = bytes.dropFirst(Int(first & 0x0F) * 4)
        return icmp.count >= 8 && icmp.first == 0 && Array(icmp.dropFirst(4).prefix(4)) == token
    }
}
