import XCTest
@testable import DefubarCore

/// Element dictionaries as IOMobileFramebuffer reports them for the Odyssey
/// G70B over HDMI (ids from `g70b-rgbd list`, macOS 26.6.1).
private func element(_ id: UInt32, encoding: Int, fullRange: Bool, hdr: Bool = false,
                     depth: Int = 8, score: Int = 100) -> [String: Any] {
    ["ID": NSNumber(value: id), "PixelEncoding": NSNumber(value: encoding),
     "DynamicRange": NSNumber(value: fullRange ? 0 : 1), "EOTF": NSNumber(value: hdr ? 2 : 0),
     "Depth": NSNumber(value: depth), "Score": NSNumber(value: score)]
}

private let ycbcr8 = LinkColorElement(dictionary: element(156, encoding: 3, fullRange: false))!
private let rgbLimited8 = LinkColorElement(dictionary: element(154, encoding: 0, fullRange: false))!
private let rgbFull8 = LinkColorElement(dictionary: element(153, encoding: 0, fullRange: true, score: 90))!
private let rgbFull8Better = LinkColorElement(dictionary: element(152, encoding: 0, fullRange: true, score: 95))!
private let rgbFull10 = LinkColorElement(dictionary: element(157, encoding: 0, fullRange: true,
                                                             depth: 10, score: 200))!
private let hdrRGBFull10 = LinkColorElement(dictionary: element(167, encoding: 0, fullRange: true,
                                                                hdr: true, depth: 10))!

final class LinkColorElementTests: XCTestCase {
    func testDecodesTheFrameworkDictionary() {
        XCTAssertEqual(ycbcr8.id, 156)
        XCTAssertEqual(ycbcr8.encoding, .ycbcr444)
        XCTAssertFalse(ycbcr8.isFullRange)
        XCTAssertFalse(ycbcr8.isHDR)
        XCTAssertEqual(ycbcr8.depth, 8)
    }

    func testDescriptionsReadLikeTheDisplaySettings() {
        XCTAssertEqual(ycbcr8.description, "8-bit YCbCr 4:4:4 Limited")
        XCTAssertEqual(rgbFull8.description, "8-bit RGB Full")
        XCTAssertEqual(hdrRGBFull10.description, "10-bit HDR RGB Full")
    }

    func testBothYCbCr420CodesDecodeAlike() {
        let six = LinkColorElement(dictionary: element(1, encoding: 6, fullRange: false))!
        let seven = LinkColorElement(dictionary: element(2, encoding: 7, fullRange: false))!
        XCTAssertEqual(six.encoding, .ycbcr420)
        XCTAssertEqual(seven.encoding, .ycbcr420)
    }

    func testDictionaryWithoutAnIDIsRejected() {
        var dictionary = element(1, encoding: 0, fullRange: true)
        dictionary.removeValue(forKey: "ID")
        XCTAssertNil(LinkColorElement(dictionary: dictionary))
    }
}

final class LinkPolicyTests: XCTestCase {
    func testRGBFullIsSatisfiedOnlyBySDRRGBFullRange() {
        let policy = LinkPolicy.rgbFull
        XCTAssertTrue(policy.isSatisfied(by: rgbFull8))
        XCTAssertTrue(policy.isSatisfied(by: rgbFull10), "10-bit RGB Full is sharp too")
        XCTAssertFalse(policy.isSatisfied(by: ycbcr8))
        XCTAssertFalse(policy.isSatisfied(by: rgbLimited8))
        XCTAssertFalse(policy.isSatisfied(by: hdrRGBFull10))
    }

    func testTargetPrefersEightBitThenTheHighestScore() {
        let supported = [ycbcr8, rgbFull10, rgbFull8, rgbLimited8, rgbFull8Better]
        XCTAssertEqual(LinkPolicy.rgbFull.target(in: supported), rgbFull8Better)
    }

    func testTargetFallsBackToDeeperRGBFull() {
        XCTAssertEqual(LinkPolicy.rgbFull.target(in: [ycbcr8, rgbFull10]), rgbFull10)
    }
}

final class LinkDecisionTests: XCTestCase {
    func testWrongModeSwitchesToTheTarget() {
        let decision = LinkDecision.decide(current: ycbcr8, supported: [ycbcr8, rgbFull8],
                                           policy: .rgbFull)
        XCTAssertEqual(decision, .switchTo(rgbFull8))
    }

    func testRightModeIsLeftAlone() {
        XCTAssertEqual(LinkDecision.decide(current: rgbFull10, supported: [rgbFull8, rgbFull10],
                                           policy: .rgbFull), .alreadyCorrect)
    }

    func testNoSuitableModeIsReported() {
        XCTAssertEqual(LinkDecision.decide(current: ycbcr8, supported: [ycbcr8, rgbLimited8],
                                           policy: .rgbFull), .noSuitableMode)
    }

    func testUnknownCurrentElementIsNeverSwitchedBlindly() {
        XCTAssertEqual(LinkDecision.decide(current: nil, supported: [rgbFull8], policy: .rgbFull),
                       .unknownCurrent)
    }
}

final class LinkSwitchGuardTests: XCTestCase {
    func testAllowsThreeSwitchesPerDisplayInTenMinutes() {
        var guardrail = LinkSwitchGuard()
        let start = Date(timeIntervalSince1970: 1_000_000)
        for minute in 0..<3 {
            let at = start.addingTimeInterval(Double(minute) * 60)
            XCTAssertTrue(guardrail.allows("e-1-s1", at: at))
            guardrail.record("e-1-s1", at: at)
        }
        XCTAssertFalse(guardrail.allows("e-1-s1", at: start.addingTimeInterval(5 * 60)))
        XCTAssertTrue(guardrail.allows("e-2-s2", at: start.addingTimeInterval(5 * 60)),
                      "another display has its own budget")
        XCTAssertTrue(guardrail.allows("e-1-s1", at: start.addingTimeInterval(10 * 60 + 1)))
    }
}

final class LinkRuleStoreTests: XCTestCase {
    var url: URL!

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("defubar-link-\(UUID().uuidString)")
            .appendingPathComponent("link-rules.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func testRulesRoundTripAndClear() {
        let store = LinkRuleStore(url: url)
        XCTAssertNil(store.policy(forMatchKey: "e-19501-s1536"))
        store.setPolicy(.rgbFull, forMatchKey: "e-19501-s1536")
        XCTAssertEqual(LinkRuleStore(url: url).policy(forMatchKey: "e-19501-s1536"), .rgbFull)
        store.setPolicy(nil, forMatchKey: "e-19501-s1536")
        XCTAssertNil(LinkRuleStore(url: url).policy(forMatchKey: "e-19501-s1536"))
    }

    func testCorruptFileIsMovedAside() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let store = LinkRuleStore(url: url)
        XCTAssertTrue(store.recoveredFromCorruption)
        XCTAssertNil(store.policy(forMatchKey: "e-1-s1"))
    }
}

/// A display link that obeys after a configurable number of refused sets.
private final class FakeLinkSystem: DisplayLinkSystem {
    var isAvailable = true
    var present = true
    var current: UInt32
    var supported: [LinkColorElement]
    var refusals = 0
    var timing: UInt32 = 132
    var sets: [UInt32] = []
    var timings: [UInt32] = []
    /// Runs after each set, to change the display behind the enforcer's back.
    var afterSet: (FakeLinkSystem) -> Void = { _ in }

    init(current: UInt32, supported: [LinkColorElement]) {
        self.current = current
        self.supported = supported
    }

    func state(forMatchKey key: String) -> LinkState? {
        present ? LinkState(currentID: current, timingID: timing, supported: supported) : nil
    }

    func setColor(_ id: UInt32, timing: UInt32, forMatchKey key: String) -> Bool {
        sets.append(id)
        timings.append(timing)
        if refusals > 0 {
            refusals -= 1
        } else {
            current = id
        }
        afterSet(self)
        return true
    }
}

final class LinkEnforcerTests: XCTestCase {
    private var waits: [TimeInterval] = []

    private func enforcer(_ system: FakeLinkSystem) -> LinkEnforcer {
        LinkEnforcer(system: system, wait: { [unowned self] in self.waits.append($0) })
    }

    func testSwitchesAndVerifies() {
        let system = FakeLinkSystem(current: 156, supported: [ycbcr8, rgbFull8])
        var asked = 0
        let outcome = enforcer(system).enforce(matchKey: "k", policy: .rgbFull,
                                               mayAttempt: { asked += 1; return true })
        XCTAssertEqual(outcome, .changed(from: ycbcr8, to: rgbFull8))
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(system.sets, [153])
        XCTAssertEqual(waits, [3])
    }

    func testRetriesOnceThenSucceeds() {
        let system = FakeLinkSystem(current: 156, supported: [ycbcr8, rgbFull8])
        system.refusals = 1
        let outcome = enforcer(system).enforce(matchKey: "k", policy: .rgbFull)
        XCTAssertEqual(outcome, .changed(from: ycbcr8, to: rgbFull8))
        XCTAssertEqual(system.sets, [153, 153])
        XCTAssertEqual(waits, [3, 5])
    }

    func testGivesUpAfterTwoAttempts() {
        let system = FakeLinkSystem(current: 156, supported: [ycbcr8, rgbFull8])
        system.refusals = 5
        let outcome = enforcer(system).enforce(matchKey: "k", policy: .rgbFull)
        XCTAssertEqual(outcome, .failed(current: ycbcr8, wanted: rgbFull8))
        XCTAssertEqual(system.sets.count, 2)
    }

    func testEveryAttemptIsAskedForSeparately() {
        let system = FakeLinkSystem(current: 156, supported: [ycbcr8, rgbFull8])
        system.refusals = 5
        var answers = [true, false]
        let outcome = enforcer(system).enforce(matchKey: "k", policy: .rgbFull,
                                               mayAttempt: { answers.removeFirst() })
        XCTAssertEqual(outcome, .skipped(current: ycbcr8),
                       "a declined retry is a skip, so unmarking is not reported as a failure")
        XCTAssertEqual(system.sets.count, 1, "the declined retry must not switch")
    }

    func testDeclinedFirstAttemptSwitchesNothing() {
        let system = FakeLinkSystem(current: 156, supported: [ycbcr8, rgbFull8])
        XCTAssertEqual(enforcer(system).enforce(matchKey: "k", policy: .rgbFull,
                                                mayAttempt: { false }),
                       .skipped(current: ycbcr8))
        XCTAssertTrue(system.sets.isEmpty)
        XCTAssertTrue(waits.isEmpty)
    }

    func testRetryUsesTheTimingReadAfterTheFirstAttempt() {
        // The user changes the refresh rate while the first attempt is being
        // verified; the retry must not send the old timing back.
        let system = FakeLinkSystem(current: 156, supported: [ycbcr8, rgbFull8])
        system.refusals = 1
        system.afterSet = { fake in fake.timing = 140 }
        _ = enforcer(system).enforce(matchKey: "k", policy: .rgbFull)
        XCTAssertEqual(system.timings, [132, 140])
    }

    func testTimingChangedDuringTheGoAheadIsUsed() {
        let system = FakeLinkSystem(current: 156, supported: [ycbcr8, rgbFull8])
        let outcome = enforcer(system).enforce(matchKey: "k", policy: .rgbFull,
                                               mayAttempt: { system.timing = 150; return true })
        XCTAssertEqual(outcome, .changed(from: ycbcr8, to: rgbFull8))
        XCTAssertEqual(system.timings, [150])
    }

    func testDisplayGoneDuringVerificationStops() {
        let system = FakeLinkSystem(current: 156, supported: [ycbcr8, rgbFull8])
        system.refusals = 1
        system.afterSet = { fake in fake.present = false }
        XCTAssertEqual(enforcer(system).enforce(matchKey: "k", policy: .rgbFull), .unreadable)
        XCTAssertEqual(system.sets.count, 1)
    }

    func testCorrectLinkIsNeverTouched() {
        let system = FakeLinkSystem(current: 153, supported: [ycbcr8, rgbFull8])
        XCTAssertEqual(enforcer(system).enforce(matchKey: "k", policy: .rgbFull),
                       .alreadyCorrect(rgbFull8))
        XCTAssertTrue(system.sets.isEmpty)
        XCTAssertTrue(waits.isEmpty)
    }

    func testAbsentDisplayAndMissingModeAreReported() {
        let system = FakeLinkSystem(current: 156, supported: [ycbcr8, rgbLimited8])
        XCTAssertEqual(enforcer(system).enforce(matchKey: "k", policy: .rgbFull),
                       .noSuitableMode(current: ycbcr8))
        system.present = false
        XCTAssertEqual(enforcer(system).enforce(matchKey: "k", policy: .rgbFull), .unreadable)
        XCTAssertTrue(system.sets.isEmpty)
    }
}

final class LinkRuleStoreReadOnlyTests: XCTestCase {
    func testReadOnlyStoreLeavesACorruptFileAndItsBackupAlone() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("defubar-link-ro-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("link-rules.json")
        let backup = URL(fileURLWithPath: url.path + ".corrupt")
        try Data("not json".utf8).write(to: url)
        try Data("older backup".utf8).write(to: backup)
        let store = LinkRuleStore(url: url, readOnly: true)
        XCTAssertTrue(store.recoveredFromCorruption)
        store.setPolicy(.rgbFull, forMatchKey: "e-1-s1")
        XCTAssertEqual(try Data(contentsOf: url), Data("not json".utf8))
        XCTAssertEqual(try Data(contentsOf: backup), Data("older backup".utf8))
    }
}
