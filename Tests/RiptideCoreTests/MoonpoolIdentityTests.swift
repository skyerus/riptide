import Testing
@testable import RiptideCore

@Test func moonpoolIdentitiesAreStableAcrossLaunches() {
    // Golden values catch changes in hash, draw order, palette or shader mapping.
    let hermes = MoonpoolIdentity("hermes")
    #expect(hermes.pattern == .braid)
    #expect(abs(hermes.tint.y - 0.9325) < 0.001)
    #expect(abs(hermes.speed + 0.702) < 0.001)
    #expect(MoonpoolIdentity("openclaw").pattern == .orbit)
    #expect(MoonpoolIdentity("codex").pattern == .curtain)
    #expect(MoonpoolIdentity("hermes") == hermes)
}

@Test func moonpoolGeneratesDistinctPalettesAndMotionForSimilarIDs() {
    let orbs = (0..<512).map { MoonpoolIdentity("workspace-\($0)") }
    #expect(Set(orbs.map(\.tint)).count == orbs.count)
    #expect(Set(orbs.map { SIMD3($0.speed, $0.phase, $0.variation) }).count == orbs.count)
    #expect(Set(orbs.map(\.pattern)) == Set(MoonpoolIdentity.Pattern.allCases))
    #expect(orbs.contains { $0.speed < 0 } && orbs.contains { $0.speed > 0 })
    for orb in orbs {
        #expect(orb.tint != orb.accent)
        #expect(orb.tint.min() > 0 && orb.tint.max() <= 1)
        #expect(orb.accent.min() > 0 && orb.accent.max() <= 1)
        #expect((0.65...1.5).contains(abs(orb.speed)))
        #expect((0..<1).contains(orb.variation))
    }
}
