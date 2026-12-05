import Foundation
import Testing
@testable import V2MacCore

@Suite struct ScenesTests {
    @Test func picksTheNetworksMode() {
        let s = Scenes(scenes: [.init(wifi: "Home", mode: .direct), .init(wifi: "Café", mode: .global)], other: .bypassRegions)
        #expect(s.mode(wifi: "Home") == .direct)
        #expect(s.mode(wifi: "Café") == .global)
        #expect(s.mode(wifi: "home") == .bypassRegions, "names are compared exactly")
        #expect(s.mode(wifi: nil) == .bypassRegions)
        #expect(Scenes(scenes: s.scenes).mode(wifi: "Office") == nil, "no other mode keeps the current one")
        #expect(Scenes(scenes: [.init(wifi: "", mode: .direct)]).mode(wifi: "") == nil)
    }

    @Test func roundTrips() {
        let s = Scenes(scenes: [.init(wifi: "Home", mode: .rulesOnly)], other: .global)
        #expect(Scenes.decode(s.encoded) == s)
        #expect(Scenes().encoded == "")
        #expect(Scenes.decode("") == Scenes() && Scenes.decode("garbage") == Scenes())
    }
}
