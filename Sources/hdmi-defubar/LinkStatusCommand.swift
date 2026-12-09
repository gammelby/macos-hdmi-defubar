import DefubarCore
import Foundation

/// `hdmi-defubar --link-status [--all]` prints, per external display, the
/// current link color mode and whether it is kept on a policy; `--all` also
/// lists every mode the link offers. Read-only.
enum LinkStatusCommand {
    static func run(listAll: Bool) {
        let links = IOMFBLinkSystem()
        guard links.isAvailable else {
            print("Link color control is unavailable on this macOS.")
            return
        }
        // Read-only: Inspecting must not move a corrupt file aside behind
        // the running app's back.
        let rules = LinkRuleStore(url: LinkRuleStore.defaultURL, readOnly: true)
        for display in CGDisplaySystem().currentSnapshot() where !display.fingerprint.isBuiltin {
            let key = display.fingerprint.matchKey
            let policy = rules.policy(forMatchKey: key).map { "kept on \($0.title)" } ?? "not kept"
            guard let state = links.state(forMatchKey: key) else {
                print("\(display.name) (\(key)): link unreadable, \(policy)")
                continue
            }
            let mode = state.current.map { "\($0.description) (color \($0.id))" }
                ?? "color \(state.currentID)"
            print("\(display.name) (\(key)): \(mode), timing \(state.timingID), \(policy)")
            if listAll {
                for element in state.supported {
                    print("  color \(element.id): \(element.description)")
                }
            }
        }
    }
}
