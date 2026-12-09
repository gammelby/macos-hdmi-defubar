import Foundation

// Keeping a display on a sharp link color mode.
//
// macOS picks the color encoding of an HDMI or DisplayPort link itself and
// sometimes picks a bad one: The Samsung Odyssey G70B comes up as 8-bit
// YCbCr 4:4:4 Limited after reconnect and wake, and its scaler then fringes
// text red and blue. The user marks such a display with a policy; whenever
// the link does not satisfy it, the link is switched to a color mode that
// does, keeping the current timing (resolution and refresh rate).

/// How the pixels travel over the link.
public enum LinkPixelEncoding: Equatable {
    case rgb
    case ycbcr444
    case ycbcr422
    case ycbcr420
    case other(Int)

    /// Codes as IOMobileFramebuffer reports them in `PixelEncoding`.
    init(code: Int) {
        switch code {
        case 0: self = .rgb
        case 2: self = .ycbcr422
        case 3: self = .ycbcr444
        case 6, 7: self = .ycbcr420
        default: self = .other(code)
        }
    }

    var label: String {
        switch self {
        case .rgb: return "RGB"
        case .ycbcr444: return "YCbCr 4:4:4"
        case .ycbcr422: return "YCbCr 4:2:2"
        case .ycbcr420: return "YCbCr 4:2:0"
        case .other(let code): return "encoding \(code)"
        }
    }
}

/// One color mode a display link offers: A "color element" in
/// IOMobileFramebuffer's digital-out-mode terms.
public struct LinkColorElement: Equatable {
    public let id: UInt32
    public let encoding: LinkPixelEncoding
    public let isFullRange: Bool
    public let isHDR: Bool
    public let depth: Int
    /// The framework's own preference; higher is preferred.
    public let score: Int

    public init(id: UInt32, encoding: LinkPixelEncoding, isFullRange: Bool, isHDR: Bool,
                depth: Int, score: Int) {
        self.id = id
        self.encoding = encoding
        self.isFullRange = isFullRange
        self.isHDR = isHDR
        self.depth = depth
        self.score = score
    }

    /// Decodes an element dictionary from
    /// `IOMobileFramebufferGetSupportedDigitalOutModes`.
    public init?(dictionary: [String: Any]) {
        func int(_ key: String) -> Int? { (dictionary[key] as? NSNumber)?.intValue }
        guard let id = dictionary["ID"] as? NSNumber else { return nil }
        self.init(id: id.uint32Value,
                  encoding: LinkPixelEncoding(code: int("PixelEncoding") ?? -1),
                  isFullRange: int("DynamicRange") == 0,
                  isHDR: (int("EOTF") ?? 0) != 0,
                  depth: int("Depth") ?? 0,
                  score: int("Score") ?? 0)
    }

    /// "8-bit YCbCr 4:4:4 Limited", worded like a display settings panel.
    public var description: String {
        let parts = ["\(depth)-bit", isHDR ? "HDR" : nil, encoding.label,
                     isFullRange ? "Full" : "Limited"]
        return parts.compactMap { $0 }.joined(separator: " ")
    }
}

/// What a marked display's link must satisfy. A new policy is a new case
/// here plus its rule in `isSatisfied(by:)` and `target(in:)`.
public enum LinkPolicy: String, Codable, CaseIterable {
    /// SDR RGB at full range. Any depth of at least 8 bits counts as
    /// correct, so a sharp 10-bit link is not blanked for nothing; a switch
    /// goes to 8 bits.
    case rgbFull

    public var title: String {
        switch self {
        case .rgbFull: return "RGB Full"
        }
    }

    public func isSatisfied(by element: LinkColorElement) -> Bool {
        switch self {
        case .rgbFull:
            return element.encoding == .rgb && element.isFullRange && !element.isHDR
                && element.depth >= 8
        }
    }

    /// The mode to switch to, or nil when the display offers none that
    /// satisfies the policy.
    public func target(in supported: [LinkColorElement]) -> LinkColorElement? {
        switch self {
        case .rgbFull:
            return supported.filter(isSatisfied).min { a, b in
                // Closest to 8 bits first, then the framework's preference.
                let (da, db) = (abs(a.depth - 8), abs(b.depth - 8))
                return da != db ? da < db : a.score > b.score
            }
        }
    }
}

public enum LinkDecision: Equatable {
    case alreadyCorrect
    case switchTo(LinkColorElement)
    case noSuitableMode
    /// The current mode is not among the offered ones, so it cannot be
    /// known to be wrong; switching anyway would blank the display blindly.
    case unknownCurrent

    public static func decide(current: LinkColorElement?, supported: [LinkColorElement],
                              policy: LinkPolicy) -> LinkDecision {
        guard let current else { return .unknownCurrent }
        if policy.isSatisfied(by: current) { return .alreadyCorrect }
        guard let target = policy.target(in: supported) else { return .noSuitableMode }
        return .switchTo(target)
    }
}

/// Caps how often one display is switched, so a macOS that keeps reverting
/// the link cannot turn every revert into a blank screen.
public struct LinkSwitchGuard {
    public static let maxSwitches = 3
    public static let window: TimeInterval = 10 * 60

    private var history: [String: [Date]] = [:]

    public init() {}

    public func allows(_ matchKey: String, at date: Date) -> Bool {
        recent(matchKey, at: date).count < Self.maxSwitches
    }

    public mutating func record(_ matchKey: String, at date: Date) {
        history[matchKey] = recent(matchKey, at: date) + [date]
    }

    private func recent(_ matchKey: String, at date: Date) -> [Date] {
        (history[matchKey] ?? []).filter { date.timeIntervalSince($0) < Self.window }
    }
}

/// The link of one display as read from the framebuffer.
public struct LinkState: Equatable {
    public let currentID: UInt32
    public let timingID: UInt32
    public let supported: [LinkColorElement]

    public init(currentID: UInt32, timingID: UInt32, supported: [LinkColorElement]) {
        self.currentID = currentID
        self.timingID = timingID
        self.supported = supported
    }

    public var current: LinkColorElement? { supported.first { $0.id == currentID } }
}

/// Reads and sets display link color modes. Displays are addressed by
/// `DisplayFingerprint.matchKey`, the identity layouts use.
public protocol DisplayLinkSystem: AnyObject {
    /// False when the private API is missing on this macOS.
    var isAvailable: Bool { get }
    /// Nil when the display is absent or its link cannot be read.
    func state(forMatchKey key: String) -> LinkState?
    /// Returns whether the framework accepted the request; whether it took
    /// effect is known only by reading the state again.
    func setColor(_ id: UInt32, timing: UInt32, forMatchKey key: String) -> Bool
}

public enum LinkOutcome: Equatable {
    case alreadyCorrect(LinkColorElement)
    case changed(from: LinkColorElement?, to: LinkColorElement)
    case failed(current: LinkColorElement?, wanted: LinkColorElement)
    case noSuitableMode(current: LinkColorElement?)
    /// Wrong, but the caller declined the switch (see `mayAttempt`).
    case skipped(current: LinkColorElement?)
    case unreadable
}

/// Brings one display's link in line with its policy: Read, switch only when
/// wrong (a switch blanks the display for a moment), verify, retry once.
/// Every attempt decides afresh from what the display reports right then, so
/// a retry never sends a timing or mode that has gone stale meanwhile.
/// Blocking; run it off the main queue.
public final class LinkEnforcer {
    /// How long to wait before verifying each attempt.
    public static let verifyDelays: [TimeInterval] = [3, 5]

    private let system: DisplayLinkSystem
    private let wait: (TimeInterval) -> Void

    public init(system: DisplayLinkSystem,
                wait: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.system = system
        self.wait = wait
    }

    /// - Parameter mayAttempt: Asked right before every switch. Returning
    ///   false stops without switching (the rule was removed, handling was
    ///   paused or the switch budget is spent); returning true commits to the
    ///   attempt, so the caller charges it and marks its display events.
    public func enforce(matchKey: String, policy: LinkPolicy,
                        mayAttempt: () -> Bool = { true }) -> LinkOutcome {
        guard var state = system.state(forMatchKey: matchKey) else { return .unreadable }
        let before = state.current
        var lastTarget: LinkColorElement?
        for (attempt, delay) in Self.verifyDelays.enumerated() {
            switch LinkDecision.decide(current: state.current, supported: state.supported,
                                       policy: policy) {
            case .alreadyCorrect:
                guard let now = state.current else { return .unreadable }
                return attempt == 0 ? .alreadyCorrect(now) : .changed(from: before, to: now)
            case .noSuitableMode:
                return .noSuitableMode(current: state.current)
            case .unknownCurrent:
                return .unreadable
            case .switchTo:
                // Declined at any attempt is a skip, not a failure: The mark
                // was removed, handling paused or the budget spent.
                guard mayAttempt() else { return .skipped(current: state.current) }
                // The go-ahead can take a moment; decide once more from what
                // the display reports right before the write, so a timing the
                // user changed meanwhile is not sent back.
                guard let latest = system.state(forMatchKey: matchKey) else { return .unreadable }
                guard case .switchTo(let target) = LinkDecision.decide(
                    current: latest.current, supported: latest.supported, policy: policy) else {
                    state = latest
                    continue
                }
                lastTarget = target
                _ = system.setColor(target.id, timing: latest.timingID, forMatchKey: matchKey)
                wait(delay)
                guard let fresh = system.state(forMatchKey: matchKey) else { return .unreadable }
                state = fresh
            }
        }
        if let now = state.current, policy.isSatisfied(by: now) {
            return .changed(from: before, to: now)
        }
        // Every pass that did not return switched, so a target was chosen.
        guard let wanted = lastTarget else { return .unreadable }
        return .failed(current: state.current, wanted: wanted)
    }
}

/// Which displays the user wants kept on which policy, by match key.
/// JSON beside the other stores; not thread-safe, use from the main queue.
public final class LinkRuleStore {
    private struct RuleFile: Codable {
        var version = 1
        var rules: [String: LinkPolicy] = [:]
    }

    public private(set) var recoveredFromCorruption = false
    private let url: URL
    private let readOnly: Bool
    private var file: RuleFile

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("hdmi-defubar/link-rules.json")
    }

    /// - Parameter readOnly: Suppresses every write, including moving a
    ///   corrupt file aside, so inspection cannot change the store.
    public init(url: URL, readOnly: Bool = false) {
        self.url = url
        self.readOnly = readOnly
        if let data = try? Data(contentsOf: url) {
            if let decoded = try? JSONDecoder().decode(RuleFile.self, from: data) {
                file = decoded
            } else {
                file = RuleFile()
                recoveredFromCorruption = true
                if !readOnly {
                    let aside = URL(fileURLWithPath: url.path + ".corrupt")
                    try? FileManager.default.removeItem(at: aside)
                    try? FileManager.default.moveItem(at: url, to: aside)
                }
            }
        } else {
            file = RuleFile()
        }
    }

    public func policy(forMatchKey key: String) -> LinkPolicy? {
        file.rules[key]
    }

    public var rules: [String: LinkPolicy] { file.rules }

    /// Nil removes the rule.
    public func setPolicy(_ policy: LinkPolicy?, forMatchKey key: String) {
        guard file.rules[key] != policy else { return }
        file.rules[key] = policy
        persist()
    }

    private func persist() {
        guard !readOnly else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(file).write(to: url, options: .atomic)
        } catch {
            // In-memory state stays authoritative, as in the other stores.
        }
    }
}
