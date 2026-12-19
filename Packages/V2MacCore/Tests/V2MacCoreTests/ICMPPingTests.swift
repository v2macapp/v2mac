import Foundation
import Testing
@testable import V2MacCore

@Suite struct ICMPPingTests {
    @Test func pingsThisMac() async throws {
        let ms = try #require(await ICMPPing.ping("127.0.0.1"))
        #expect(ms > 0 && ms < 2000)
    }

    @Test func noReplyIsNil() async {
        #expect(await ICMPPing.ping("not an address") == nil)
        #expect(await ICMPPing.ping("127.0.0.1", interface: "nope0") == nil)
        // Not an unused address: a VPN's TUN answers for any address itself.
        #expect(await ICMPPing.ping("127.0.0.1", timeout: 0) == nil)
    }

    @Test func checksumAddsUp() {
        let packet = ICMPPing.echoRequest(token: [0xFF, 0xFE, 0x12, 0x34])
        var sum = stride(from: 0, to: packet.count, by: 2).reduce(UInt32(0)) { $0 + (UInt32(packet[$1]) << 8 | UInt32(packet[$1 + 1])) }
        while sum > 0xFFFF { sum = sum & 0xFFFF + sum >> 16 }
        #expect(sum == 0xFFFF)
    }

    @Test func onlyItsOwnReplyCounts() {
        let header: [UInt8] = [0x45] + [UInt8](repeating: 0, count: 19)
        #expect(ICMPPing.isReply((header + [0, 0, 0, 0, 1, 2, 3, 4])[...], token: [1, 2, 3, 4]))
        #expect(!ICMPPing.isReply((header + [0, 0, 0, 0, 1, 2, 3, 5])[...], token: [1, 2, 3, 4]))
        #expect(!ICMPPing.isReply((header + [8, 0, 0, 0, 1, 2, 3, 4])[...], token: [1, 2, 3, 4]))
        #expect(!ICMPPing.isReply([0x45, 0][...], token: [1, 2, 3, 4]))
    }

    @Test func wellKnownTargetsAreDistinctAddresses() {
        #expect(Set(PingTarget.wellKnown.map(\.id)).count == PingTarget.wellKnown.count)
    }
}
