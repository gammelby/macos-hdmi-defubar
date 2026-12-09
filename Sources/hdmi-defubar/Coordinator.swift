import AppKit
import Combine
import Foundation
import DefubarCore
import os

/// Wires the watcher, engine, stores, display system, window system and
/// notifier together. Main-queue only.
final class Coordinator: ObservableObject {
    /// One resolution combination of a monitor set, as the UI sees it.
    struct VariantSummary: Identifiable {
        let id: String                // variant id
        let setKey: String
        let variant: LayoutVariant
        let isActive: Bool
        let windowCount: Int
        let windowsCapturedAt: Date?
        let history: [WindowHistoryEntry]
        var label: String { variant.label }
        var layout: SavedLayout { variant.layout }
    }

    /// One monitor set, as the UI sees it.
    struct LayoutSummary: Identifiable {
        let id: String                // set key
        let layoutSet: LayoutSet
        let isConnected: Bool
        let variants: [VariantSummary]
        /// For the connected set: The variant whose resolutions the displays
        /// are at right now, preferring the active one on a tie. Nil when the
        /// live resolutions match no saved variant, and for other sets.
        let liveVariantID: String?
        var label: String { layoutSet.displayLabel }
        var activeVariant: VariantSummary? { variants.first { $0.isActive } }
        var liveVariant: VariantSummary? { variants.first { $0.id == liveVariantID } }
        /// History can be put back only when the live resolutions are the
        /// active variant's: That is where windows are captured and restored.
        var canRestoreHistory: Bool { liveVariantID != nil && liveVariantID == activeVariant?.id }
    }

    /// One connected external display as the color signal menu shows it.
    struct LinkStatus: Identifiable, Equatable {
        let id: String                // display match key
        let name: String
        let mode: String?             // nil when the link could not be read
        let policy: LinkPolicy?
    }

    /// A restore notification held back until the window restore has run, so
    /// one reconnect produces one notification.
    private struct PendingNotice {
        var title: String
        var body: String
    }

    @Published var isPaused = false {
        didSet {
            // Changes made while paused were never looked at; look now, so
            // the current resolution gets learned and links get checked.
            if oldValue && !isPaused { displaysSettled(sawAddOrRemove: false) }
        }
    }
    @Published var statusLines: [String] = []
    @Published var lastAction = "none yet"
    @Published var hasSavedLayoutForCurrentSet = false
    @Published var layoutSummaries: [LayoutSummary] = []
    @Published var notificationsDenied = false
    @Published var linkStatuses: [LinkStatus] = []
    @Published var linkControlAvailable = false
    @Published var windowPermissionGranted = false
    @Published var windowRestoreEnabled: Bool {
        didSet {
            UserDefaults.standard.set(windowRestoreEnabled, forKey: Self.windowRestoreDefaultsKey)
            if windowRestoreEnabled && !windowSystem.isPermitted {
                windowSystem.requestPermission()
            }
            refreshWindowPermission()
        }
    }

    private static let windowRestoreDefaultsKey = "windowRestoreEnabled"

    private var engine = Engine()
    private let system: DisplaySystem
    private let store: LayoutStore
    private let windowStore: WindowStore
    private let windowHistory: WindowHistoryStore
    private let windowSystem: WindowSystem
    private let linkSystem: DisplayLinkSystem
    private let linkRules: LinkRuleStore
    private let linkEnforcer: LinkEnforcer
    /// Link reads and switches block for seconds while a switch is verified,
    /// so they run here; everything else about them happens on main.
    private let linkQueue = DispatchQueue(label: "dk.ulrik.hdmi-defubar.link")
    private var linkGuard = LinkSwitchGuard()
    private var linkCheckWork: DispatchWorkItem?
    private var linkPollTimer: Timer?
    private var linkCheckRunning = false
    private var linkCheckPending = false
    /// Problems already announced, per display, so a lasting one is said once.
    private var linkProblemsAnnounced = Set<String>()
    private var wakeObserver: NSObjectProtocol?
    private let linkLog = Logger(subsystem: "dk.ulrik.hdmi-defubar", category: "link")
    private let notifier = Notifier()
    private let watcher = DisplayWatcher()
    private var learnWork: DispatchWorkItem?
    private var restoreFinishWork: DispatchWorkItem?
    private var captureTimer: Timer?
    private var pendingNotice: PendingNotice?
    private var selfCausedUntil = Date.distantPast
    /// Until when display events may come from a link color switch. Unlike
    /// `selfCausedUntil` this only covers settles that leave the set of
    /// connected displays as it was, so unplugging another monitor meanwhile
    /// still gets its layout restored.
    private var linkSwitchUntil = Date.distantPast
    private var lastSettledSetKey: String?
    private var captureGate = CaptureGate(quietSeconds: Coordinator.captureQuietSeconds)
    /// The variant the last capture went to, which is the one a display change
    /// is about to disturb. By the time the change is reported the connected
    /// set may already be a different one.
    private var lastCapturedVariantID: String?
    private var nextRestoreIsInherited = false
    private let log = Logger(subsystem: "dk.ulrik.hdmi-defubar", category: "coordinator")

    private let learnSeconds: TimeInterval = 5.0
    private let selfCausedSeconds: TimeInterval = 5.0
    /// How long after the display transaction windows are put back. Long
    /// enough for WindowServer to finish its own shuffling first.
    private let windowRestoreDelay: TimeInterval = 1.5
    /// How often the current arrangement is remembered.
    private let captureInterval: TimeInterval = 20.0
    /// Quiet period after any display event during which nothing is captured,
    /// so a post-unplug pile-up cannot overwrite a good arrangement before the
    /// restore has run.
    private static let captureQuietSeconds: TimeInterval = 8.0
    /// Display events arrive in bursts; the link is checked this long after
    /// the last one.
    private let linkCheckDelay: TimeInterval = 2.0
    /// A link can fall back to a blurry mode without any display event, so
    /// marked displays are also read this often. A read does not disturb the
    /// display; only a wrong mode leads to a switch.
    private let linkPollInterval: TimeInterval = 30.0

    init(system: DisplaySystem, store: LayoutStore, windowStore: WindowStore,
         windowHistory: WindowHistoryStore, windowSystem: WindowSystem,
         linkSystem: DisplayLinkSystem, linkRules: LinkRuleStore) {
        self.system = system
        self.store = store
        self.windowStore = windowStore
        self.windowHistory = windowHistory
        self.windowSystem = windowSystem
        self.linkSystem = linkSystem
        self.linkRules = linkRules
        self.linkEnforcer = LinkEnforcer(system: linkSystem)
        windowRestoreEnabled = UserDefaults.standard.bool(forKey: Self.windowRestoreDefaultsKey)
    }

    func start() {
        notifier.requestAuthorization()
        if store.recoveredFromCorruption {
            notifier.post(title: "Layout store reset",
                          body: "The layout store was unreadable and has been moved aside; starting fresh.")
        }
        if windowStore.recoveredFromCorruption {
            notifier.post(title: "Window memory reset",
                          body: "The remembered window positions were unreadable and have been moved aside; starting fresh.")
        }
        if windowHistory.recoveredFromCorruption {
            notifier.post(title: "Window history reset",
                          body: "The window history was unreadable and has been moved aside; starting fresh.")
        }
        if linkRules.recoveredFromCorruption {
            notifier.post(title: "Color signal settings reset",
                          body: "The list of displays kept on RGB Full was unreadable and has been moved aside; mark them again from the menubar.")
        }
        linkControlAvailable = linkSystem.isAvailable
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleLinkCheck(reason: "wake")
            }
        watcher.onEvent = { [weak self] flags in
            self?.displayEventReceived(flags: flags)
        }
        watcher.onSettled = { [weak self] sawAddOrRemove in
            self?.displaysSettled(sawAddOrRemove: sawAddOrRemove)
        }
        watcher.start()
        displaysSettled(sawAddOrRemove: false)
        refreshNotificationStatus()
        refreshWindowPermission()
        startCaptureTimer()
        startLinkPollTimer()
    }

    func refreshNotificationStatus() {
        notifier.authorizationDenied { [weak self] denied in
            self?.notificationsDenied = denied
        }
    }

    func refreshWindowPermission() {
        windowPermissionGranted = windowSystem.isPermitted
    }

    func openNotificationSettings() {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications?id=\(bundleID)") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Prompts for the Accessibility permission and opens the pane, since the
    /// prompt alone is easy to miss and cannot be re-shown.
    func requestWindowPermission() {
        if !windowSystem.isPermitted {
            clearStaleAccessibilityEntry()
        }
        windowSystem.requestPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshWindowPermission()
    }

    /// Removes this app's own entry from the Accessibility list.
    ///
    /// The entry names the code signature that was approved. After a rebuild
    /// or re-signing it no longer matches: The switch can be on while the app
    /// is refused, and macOS shows no prompt while the entry exists. Removing
    /// it lets the prompt appear and the new entry match this build. Only
    /// called while the app is not trusted, so a working grant is never lost.
    private func clearStaleAccessibilityEntry() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            log.notice("cleared Accessibility entry: tccutil exit \(process.terminationStatus)")
        } catch {
            log.error("could not run tccutil: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Link color mode

    /// Marks or unmarks a display to be kept on a policy, and checks it right
    /// away when marked.
    func setLinkPolicy(_ policy: LinkPolicy?, forMatchKey key: String) {
        linkRules.setPolicy(policy, forMatchKey: key)
        linkStatuses = linkStatuses.map {
            $0.id == key ? LinkStatus(id: $0.id, name: $0.name, mode: $0.mode, policy: policy) : $0
        }
        if policy != nil {
            linkProblemsAnnounced = linkProblemsAnnounced.filter { !$0.hasSuffix("|\(key)") }
            scheduleLinkCheck(reason: "marked", delay: 0.2)
        }
    }

    /// Reads the link of every connected external display for the menu.
    func refreshLinkStatuses() {
        guard linkSystem.isAvailable, !linkCheckRunning else { return }
        let displays = externalDisplays()
        linkQueue.async { [weak self] in
            guard let self else { return }
            let modes = self.readModes(displays)
            DispatchQueue.main.async { self.publishStatuses(displays, modes: modes) }
        }
    }

    private func startLinkPollTimer() {
        guard linkSystem.isAvailable else { return }
        linkPollTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: linkPollInterval, repeats: true) { [weak self] _ in
            let now = Date()
            guard let self, !self.linkRules.rules.isEmpty, self.linkCheckWork == nil,
                  now >= self.selfCausedUntil, now >= self.linkSwitchUntil else { return }
            self.runLinkCheck(reason: "poll", quiet: true)
        }
        timer.tolerance = linkPollInterval / 4
        linkPollTimer = timer
    }

    private func scheduleLinkCheck(reason: String, delay: TimeInterval? = nil) {
        guard linkSystem.isAvailable, !isPaused else { return }
        linkCheckWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.linkCheckWork = nil
            self?.runLinkCheck(reason: reason)
        }
        linkCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (delay ?? linkCheckDelay), execute: work)
    }

    private struct LinkJob {
        let key: String
        let name: String
        let policy: LinkPolicy
    }

    private enum LinkResult {
        case outcome(LinkOutcome)
        /// Wrong mode, but this display used up its switches for now.
        case throttled(current: LinkColorElement?)
    }

    /// Why a switch was not attempted, decided on main right before it.
    private enum LinkRefusal {
        case unmarkedOrPaused
        case budgetSpent
    }

    /// - Parameter quiet: Leaves a check that finds everything correct out of
    ///   the log, so the poll does not write a line every 30 seconds.
    private func runLinkCheck(reason: String, quiet: Bool = false) {
        guard !isPaused else { return }
        if linkCheckRunning {
            linkCheckPending = true
            return
        }
        let displays = externalDisplays()
        let jobs = displays.compactMap { display -> LinkJob? in
            guard let policy = linkRules.policy(forMatchKey: display.key) else { return nil }
            return LinkJob(key: display.key, name: display.name, policy: policy)
        }
        linkCheckRunning = true
        if !quiet {
            linkLog.notice("link check (\(reason, privacy: .public)): \(jobs.count) marked of \(displays.count) external")
        }
        linkQueue.async { [weak self] in
            guard let self else { return }
            var results: [(LinkJob, LinkResult)] = []
            for job in jobs {
                results.append((job, self.check(job)))
            }
            let modes = self.readModes(displays)
            DispatchQueue.main.async {
                self.linkCheckRunning = false
                self.publishStatuses(displays, modes: modes)
                for (job, result) in results {
                    self.report(result, for: job, quiet: quiet)
                }
                if self.linkCheckPending {
                    self.linkCheckPending = false
                    self.scheduleLinkCheck(reason: "pending")
                }
            }
        }
    }

    /// Runs on the link queue.
    private func check(_ job: LinkJob) -> LinkResult {
        var refusal: LinkRefusal?
        let outcome = linkEnforcer.enforce(matchKey: job.key, policy: job.policy) {
            // Decided on main right before every attempt, the retry
            // included: The mark can have been removed, handling paused or
            // the budget spent while the previous attempt was verified.
            DispatchQueue.main.sync {
                let now = Date()
                guard !self.isPaused, self.linkRules.policy(forMatchKey: job.key) == job.policy else {
                    refusal = .unmarkedOrPaused
                    return false
                }
                guard self.linkGuard.allows(job.key, at: now) else {
                    refusal = .budgetSpent
                    return false
                }
                self.linkGuard.record(job.key, at: now)
                // The re-negotiation is ours: Layout handling must not treat
                // it as a change to restore or learn from.
                let verifyTime = LinkEnforcer.verifyDelays.max() ?? 0
                self.linkSwitchUntil = max(self.linkSwitchUntil,
                                           now.addingTimeInterval(verifyTime + self.selfCausedSeconds))
                return true
            }
        }
        if case .skipped(let current) = outcome, refusal == .budgetSpent {
            return .throttled(current: current)
        }
        return .outcome(outcome)
    }

    private func report(_ result: LinkResult, for job: LinkJob, quiet: Bool) {
        func announceOnce(_ problem: String, title: String, body: String) {
            let tag = "\(problem)|\(job.key)"
            guard !linkProblemsAnnounced.contains(tag) else { return }
            linkProblemsAnnounced.insert(tag)
            notifier.post(title: title, body: body)
        }
        func clearProblems() {
            linkProblemsAnnounced = linkProblemsAnnounced.filter { !$0.hasSuffix("|\(job.key)") }
        }
        let wanted = job.policy.title
        switch result {
        case .outcome(.alreadyCorrect(let mode)):
            if !quiet { linkLog.notice("\(job.name, privacy: .public) already on \(mode.description, privacy: .public)") }
            clearProblems()
        case .outcome(.changed(let from, let to)):
            linkLog.notice("\(job.name, privacy: .public) changed from \(from?.description ?? "unknown", privacy: .public) to \(to.description, privacy: .public)")
            clearProblems()
            // Its own events count as self-caused a little past the switch,
            // as after a layout restore.
            linkSwitchUntil = max(linkSwitchUntil, Date().addingTimeInterval(selfCausedSeconds))
            lastAction = "Restored sharp text on \(job.name)"
            let before = from.map { "macOS had switched it to \($0.description), which blurs text." }
                ?? "macOS had switched it to a color mode that blurs text."
            notifier.post(title: "\(job.name): Sharp text restored",
                          body: "\(before) It is back on \(to.description).")
        case .outcome(.failed(let current, let target)):
            linkLog.error("\(job.name, privacy: .public) did not take \(target.description, privacy: .public)")
            lastAction = "Could not fix the color signal of \(job.name)"
            announceOnce("failed", title: "\(job.name): Color signal not fixed",
                         body: "Switching to \(target.description) did not take; the link is still \(current?.description ?? "in an unknown mode"). It is tried again on the next display change.")
        case .outcome(.noSuitableMode(let current)):
            linkLog.error("\(job.name, privacy: .public) offers no \(wanted, privacy: .public) mode")
            announceOnce("no-mode", title: "\(job.name): No \(wanted) mode",
                         body: "At this resolution the display offers no \(wanted) mode, so the color signal was left on \(current?.description ?? "its current mode").")
        case .outcome(.unreadable):
            linkLog.error("\(job.name, privacy: .public): link unreadable or its current mode unknown; left alone")
        case .outcome(.skipped):
            linkLog.notice("\(job.name, privacy: .public): switch skipped, unmarked or paused meanwhile")
        case .throttled(let current):
            linkLog.error("\(job.name, privacy: .public): switch limit reached")
            announceOnce("throttled", title: "\(job.name): macOS keeps reverting the color signal",
                         body: "It went back to \(current?.description ?? "a blurry mode") \(LinkSwitchGuard.maxSwitches) times within \(Int(LinkSwitchGuard.window / 60)) minutes. Correcting it is paused for now so the screen does not keep blanking.")
        }
    }

    private func externalDisplays() -> [(key: String, name: String)] {
        system.currentSnapshot()
            .filter { !$0.fingerprint.isBuiltin }
            .map { (key: $0.fingerprint.matchKey, name: $0.name.isEmpty ? "Unnamed display" : $0.name) }
    }

    /// Runs on the link queue.
    private func readModes(_ displays: [(key: String, name: String)]) -> [String: String] {
        var modes: [String: String] = [:]
        for display in displays {
            modes[display.key] = linkSystem.state(forMatchKey: display.key)?.current?.description
        }
        return modes
    }

    /// On main, with the marks as they are now rather than when the read
    /// started, so a toggle flipped meanwhile is not shown flipped back.
    private func publishStatuses(_ displays: [(key: String, name: String)], modes: [String: String]) {
        linkStatuses = displays.map { display in
            LinkStatus(id: display.key, name: display.name, mode: modes[display.key],
                       policy: linkRules.policy(forMatchKey: display.key))
        }
    }

    // MARK: - Event handling

    private func displayEventReceived(flags: CGDisplayChangeSummaryFlags) {
        let now = Date()
        log.notice("display event: flags=\(flags.rawValue)")
        // The first event of a burst: The last capture still shows the
        // arrangement from before the disturbance, so keep it.
        if captureGate.allows(at: now), let variantID = lastCapturedVariantID,
           let current = windowStore.snapshot(forVariantID: variantID) {
            windowHistory.checkpoint(current.windows, forVariantID: variantID,
                                     reason: .beforeDisplayChange, at: now)
        }
        captureGate.noteDisplayActivity(at: now)
    }

    private func displaysSettled(sawAddOrRemove: Bool) {
        captureGate.noteDisplayActivity(at: Date())
        let snapshot = system.currentSnapshot()
        let setKey = DisplayFingerprint.setKey(for: snapshot.map(\.fingerprint))
        let saved = store.activeLayout(forSetKey: setKey)
        // A color switch keeps every display connected; a settle that saw a
        // display come or go, or changed the set, is a real change.
        let linkCaused = Date() < linkSwitchUntil && setKey == lastSettledSetKey && !sawAddOrRemove
        let selfCaused = Date() < selfCausedUntil || linkCaused
        lastSettledSetKey = setKey
        // Unknown set containing externals: borrow each display's known mode
        // from other layouts (applied, never saved). Built-in-only sets skip
        // this so the engine's automatic MacBook entry still happens.
        var effectiveSaved = saved
        nextRestoreIsInherited = false
        if saved == nil, snapshot.contains(where: { !$0.fingerprint.isBuiltin }),
           let synthetic = ModeInheritance.syntheticLayout(for: snapshot,
                                                           from: store.allLayouts()) {
            effectiveSaved = synthetic
            nextRestoreIsInherited = true
        }
        log.notice("settled: setKey=\(setKey, privacy: .public) selfCaused=\(selfCaused) hasSaved=\(saved != nil) inherited=\(self.nextRestoreIsInherited) sawAddOrRemove=\(sawAddOrRemove)")
        let effects = engine.displaysSettled(snapshot, selfCaused: selfCaused, savedLayout: effectiveSaved,
                                             sawDisplaysAddedOrRemoved: sawAddOrRemove)
        updateStatus(snapshot: snapshot, hasSaved: saved != nil)
        refreshNotificationStatus()
        if isPaused {
            cancelLearnTimer()
            return
        }
        run(effects)
        scheduleLinkCheck(reason: "displays settled")
    }

    private func run(_ effects: [EngineEffect]) {
        for effect in effects {
            switch effect {
            case .cancelLearnTimer:
                cancelLearnTimer()
            case .startLearnTimer:
                startLearnTimer()
            case .saveLayout(let layout):
                learn(layout)
            case .applyLayout(let layout):
                restore(layout, inherited: nextRestoreIsInherited)
            case .restoreWindows:
                scheduleRestoreFinish()
            }
        }
    }

    private func learn(_ layout: SavedLayout) {
        let result = store.learn(layout)
        let label = store.set(forSetKey: result.setKey)?.displayLabel ?? layout.derivedName
        if result.isNewVariant && !result.isNewSet {
            let variant = store.set(forSetKey: result.setKey)?.variant(withID: result.variantID)
            let modes = variant?.label ?? layout.derivedVariantName
            lastAction = "Learned new variant: \(modes)"
            log.notice("learned new variant for \(result.setKey, privacy: .public)")
            notifier.post(title: "Resolution variant learned",
                          body: "Remembered \(modes) as a new variant of \(label).")
        } else {
            lastAction = "Learned layout: \(label)"
            log.notice("learned layout for \(result.setKey, privacy: .public)")
            notifier.post(title: "Layout learned", body: "Learned layout \(label).")
        }
        refreshDerivedState()
    }

    private func restore(_ layout: SavedLayout, inherited: Bool = false) {
        selfCausedUntil = Date().addingTimeInterval(selfCausedSeconds)
        let result = system.apply(layout)
        if let failure = result.failureMessage {
            lastAction = "Restore failed"
            notifier.post(title: "Restore failed", body: "Could not restore the saved layout: \(failure).")
            return
        }
        if result.applied.isEmpty {
            // Nothing needed changing; the windows may still be wrong, so the
            // restore finish still runs, it just has nothing to announce.
            lastAction = "Layout already matched"
            log.notice("restore was a no-op")
            scheduleRestoreFinish()
            return
        }
        let names = result.applied.joined(separator: ", ")
        var body: String
        if inherited {
            lastAction = "Applied known display modes"
            body = "New monitor combination; applied the known resolution for \(names). Arrange the displays once to save this layout."
        } else {
            lastAction = "Restored saved layout"
            body = "\(names) came up with a changed configuration; restored your saved layout."
        }
        if !result.substitutions.isEmpty {
            body += " Closest available mode was used for \(result.substitutions.joined(separator: ", "))."
        }
        pendingNotice = PendingNotice(title: inherited ? "Applied known modes" : "Layout restored",
                                      body: body)
        scheduleRestoreFinish()
        refreshDerivedState()
    }

    /// Runs the window restore once the displays have stopped moving, then
    /// posts the single notification for the whole reconnect.
    private func scheduleRestoreFinish() {
        guard restoreFinishWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restoreFinishWork = nil
            self.finishRestore()
        }
        restoreFinishWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + windowRestoreDelay, execute: work)
    }

    private func finishRestore() {
        let notice = pendingNotice
        pendingNotice = nil
        let windows = restoreWindows()
        var body = notice?.body
        if let windows, windows.moved > 0 {
            let sentence = "Put \(windows.moved) \(windows.moved == 1 ? "window" : "windows") back."
            body = body.map { "\($0) \(sentence)" } ?? sentence
            lastAction = notice == nil ? "Restored windows" : lastAction
        }
        if let windows, !windows.failed.isEmpty {
            let count = windows.failed.count
            body = (body ?? "") + " \(count) \(count == 1 ? "window" : "windows") would not move."
        }
        guard let body, !body.isEmpty else { return }
        notifier.post(title: notice?.title ?? "Windows restored", body: body)
        refreshDerivedState()
    }

    private func startLearnTimer() {
        learnWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let snapshot = self.system.currentSnapshot()
            self.run(self.engine.learnTimerFired(snapshot))
        }
        learnWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + learnSeconds, execute: work)
    }

    private func cancelLearnTimer() {
        learnWork?.cancel()
        learnWork = nil
    }

    // MARK: - Windows

    private func startCaptureTimer() {
        captureTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: captureInterval, repeats: true) { [weak self] _ in
            self?.captureWindowsIfStable()
        }
        timer.tolerance = captureInterval / 4
        captureTimer = timer
    }

    private func captureWindowsIfStable() {
        guard windowRestoreEnabled, !isPaused, windowSystem.isPermitted else { return }
        let now = Date()
        guard captureGate.allows(at: now), now >= selfCausedUntil, now >= linkSwitchUntil else {
            log.notice("capture skipped: displays changed recently")
            return
        }
        captureWindows()
    }

    /// Remembers the current arrangement for the active variant of the
    /// connected set. Returns how many windows were seen, or nil when there is
    /// no variant to attach them to.
    @discardableResult
    private func captureWindows() -> Int? {
        let snapshot = system.currentSnapshot()
        let setKey = DisplayFingerprint.setKey(for: snapshot.map(\.fingerprint))
        guard let variantID = store.set(forSetKey: setKey)?.activeVariant?.id else { return nil }
        let windows = WindowPlacement.capture(windowSystem.currentWindows(), displays: snapshot)
        // Asking every application for its windows takes a moment, and the
        // event for a change in that moment cannot be delivered until this
        // returns.
        guard system.currentSnapshot() == snapshot else {
            log.notice("capture discarded: displays changed while it ran")
            return nil
        }
        lastCapturedVariantID = variantID
        let saved = windowStore.save(windows, forVariantID: variantID)
        let checkpointed = windowHistory.checkpoint(windows, forVariantID: variantID, reason: .periodic)
        if saved {
            let counts = WindowPlacement.summary(of: windows, displays: SavedLayout(from: snapshot).displays)
            log.notice("remembered \(windows.count) windows for \(setKey, privacy: .public): \(counts, privacy: .public)")
        }
        if saved || checkpointed {
            refreshDerivedState()
        }
        return windows.count
    }

    /// - Parameter explicit: The user asked for it (menu or history), which
    ///   works even when automatic window memory is switched off.
    private func restoreWindows(explicit: Bool = false) -> WindowRestoreResult? {
        guard explicit || windowRestoreEnabled, windowSystem.isPermitted else { return nil }
        let snapshot = system.currentSnapshot()
        let setKey = DisplayFingerprint.setKey(for: snapshot.map(\.fingerprint))
        guard let variantID = store.set(forSetKey: setKey)?.activeVariant?.id,
              let remembered = windowStore.snapshot(forVariantID: variantID),
              !remembered.windows.isEmpty else { return nil }
        let live = windowSystem.currentWindows()
        let moves = WindowPlacement.plan(saved: remembered.windows, live: live, displays: snapshot)
        guard !moves.isEmpty else { return nil }
        // What is on screen may be exactly what macOS just put back correctly,
        // so it must survive this restore even if the restore turns out wrong.
        if windowHistory.checkpoint(WindowPlacement.capture(live, displays: snapshot),
                                    forVariantID: variantID, reason: .beforeRestore) {
            refreshDerivedState()
        }
        let result = windowSystem.apply(moves)
        log.notice("restored \(result.moved) windows, \(result.failed.count) refused")
        return result
    }

    // MARK: - Menu actions

    func saveCurrentLayout() {
        let result = store.learn(SavedLayout(from: system.currentSnapshot()))
        lastAction = result.isNewVariant ? "Saved as new variant" : "Saved current layout"
        captureWindows()
        refreshDerivedState()
    }

    /// Records the current state as an extra variant even when its resolutions
    /// are already known, for deliberately keeping two arrangements of the
    /// same modes.
    func saveCurrentAsNewVariant() {
        store.saveAsNewVariant(SavedLayout(from: system.currentSnapshot()))
        lastAction = "Saved as new variant"
        captureWindows()
        refreshDerivedState()
    }

    func restoreSavedLayout() {
        let snapshot = system.currentSnapshot()
        let setKey = DisplayFingerprint.setKey(for: snapshot.map(\.fingerprint))
        guard let saved = store.activeLayout(forSetKey: setKey) else { return }
        restore(saved)
    }

    /// Restores a specific layout; only meaningful for the connected set.
    func restoreLayout(setKey: String) {
        let snapshot = system.currentSnapshot()
        guard setKey == DisplayFingerprint.setKey(for: snapshot.map(\.fingerprint)),
              let saved = store.activeLayout(forSetKey: setKey) else { return }
        restore(saved)
    }

    /// Makes a variant active and applies it, which is what picking a
    /// resolution combination from the menu means.
    func useVariant(setKey: String, variantID: String) {
        let snapshot = system.currentSnapshot()
        guard setKey == DisplayFingerprint.setKey(for: snapshot.map(\.fingerprint)) else { return }
        store.setActiveVariant(setKey: setKey, variantID: variantID)
        refreshDerivedState()
        guard let layout = store.set(forSetKey: setKey)?.variant(withID: variantID)?.layout else {
            return
        }
        restore(layout)
    }

    func deleteLayout(setKey: String) {
        store.deleteSet(forSetKey: setKey)
        windowStore.prune(keeping: store.allVariantIDs())
        windowHistory.prune(keeping: store.allVariantIDs())
        refreshDerivedState()
    }

    func deleteVariant(setKey: String, variantID: String) {
        store.deleteVariant(setKey: setKey, variantID: variantID)
        windowStore.prune(keeping: store.allVariantIDs())
        windowHistory.prune(keeping: store.allVariantIDs())
        refreshDerivedState()
    }

    func renameLayout(setKey: String, to name: String) {
        store.renameSet(setKey: setKey, to: name)
        refreshDerivedState()
    }

    func renameVariant(setKey: String, variantID: String, to name: String) {
        store.renameVariant(setKey: setKey, variantID: variantID, to: name)
        refreshDerivedState()
    }

    func rememberWindowsNow() {
        guard windowSystem.isPermitted else {
            requestWindowPermission()
            return
        }
        guard let count = captureWindows() else {
            lastAction = "No layout to attach windows to"
            return
        }
        lastAction = "Remembered \(count) \(count == 1 ? "window" : "windows")"
        refreshDerivedState()
    }

    func restoreWindowsNow() {
        guard windowSystem.isPermitted else {
            requestWindowPermission()
            return
        }
        guard let result = restoreWindows(explicit: true) else {
            lastAction = "Windows already in place"
            return
        }
        lastAction = "Put \(result.moved) \(result.moved == 1 ? "window" : "windows") back"
    }

    func forgetWindows(variantID: String) {
        windowStore.delete(forVariantID: variantID)
        refreshDerivedState()
    }

    /// Goes back to an earlier arrangement of the active variant of the
    /// connected set. What is on screen goes into the history first, so this
    /// can be undone from the same list.
    func restoreWindowHistory(setKey: String, variantID: String, entryID: String) {
        guard windowSystem.isPermitted else {
            requestWindowPermission()
            return
        }
        let snapshot = system.currentSnapshot()
        // Rechecked here, not only in the panel: The resolutions may have
        // changed since it was drawn, and the entry's positions belong to its
        // variant's geometry.
        guard setKey == DisplayFingerprint.setKey(for: snapshot.map(\.fingerprint)),
              let active = store.set(forSetKey: setKey)?.activeVariant, active.id == variantID,
              active.layout.modeSignature == SavedLayout(from: snapshot).modeSignature,
              let entry = windowHistory.entries(forVariantID: variantID)
                .first(where: { $0.id == entryID }) else {
            lastAction = "Not restored: The displays are not at that resolution"
            refreshDerivedState()
            return
        }
        let live = WindowPlacement.capture(windowSystem.currentWindows(), displays: snapshot)
        windowHistory.recall(entry, forVariantID: variantID, replacing: live, in: windowStore)
        if let result = restoreWindows(explicit: true) {
            lastAction = "Put \(result.moved) \(result.moved == 1 ? "window" : "windows") back from history"
        } else {
            lastAction = "Windows already in place"
        }
        refreshDerivedState()
    }

    // MARK: - Status

    private func updateStatus(snapshot: [DisplaySnapshot], hasSaved: Bool) {
        statusLines = snapshot.map { display in
            "\(display.name): \(display.pointWidth)x\(display.pointHeight) @ \(Int(display.refresh.rounded())) Hz"
        }
        hasSavedLayoutForCurrentSet = hasSaved
        rebuildSummaries(snapshot: snapshot)
    }

    private func refreshDerivedState() {
        let snapshot = system.currentSnapshot()
        let setKey = DisplayFingerprint.setKey(for: snapshot.map(\.fingerprint))
        hasSavedLayoutForCurrentSet = store.set(forSetKey: setKey) != nil
        rebuildSummaries(snapshot: snapshot)
    }

    private func rebuildSummaries(snapshot: [DisplaySnapshot]) {
        let currentSetKey = DisplayFingerprint.setKey(for: snapshot.map(\.fingerprint))
        let liveSignature = SavedLayout(from: snapshot).modeSignature
        layoutSummaries = store.allSets()
            .map { setKey, set in
                let variants = set.variants.map { variant in
                    let windows = windowStore.snapshot(forVariantID: variant.id)
                    return VariantSummary(id: variant.id, setKey: setKey, variant: variant,
                                          isActive: variant.id == set.activeVariantID,
                                          windowCount: windows?.windows.count ?? 0,
                                          windowsCapturedAt: windows?.capturedAt,
                                          history: windowHistory.entries(forVariantID: variant.id))
                }
                let isConnected = setKey == currentSetKey
                let matching = isConnected
                    ? set.variants.filter { $0.layout.modeSignature == liveSignature } : []
                let live = matching.first { $0.id == set.activeVariantID } ?? matching.first
                return LayoutSummary(id: setKey, layoutSet: set, isConnected: isConnected,
                                     variants: variants, liveVariantID: live?.id)
            }
            .sorted {
                if $0.isConnected != $1.isConnected { return $0.isConnected }
                return $0.label < $1.label
            }
    }
}
