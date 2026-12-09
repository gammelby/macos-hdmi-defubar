# Plan: Keep displays on a sharp color signal automatically

Status: Approved and implemented, December 9th, 2026.

## Goal

Fold `~/git/best-display` (`g70b-rgbd`) into HDMI Defubar: Whenever macOS
puts a display that the user has marked onto a blurry link color mode (today:
The Odyssey G70B on `8-bit SDR YCbCr 4:4:4 Limited`), switch it back to RGB
Full Range without changing resolution or refresh rate, and post a
notification saying what happened. Adding another display must be a click,
not a code change.

## Scope

- Port the mechanism of `g70b-rgbd.m` (private `IOMobileFramebuffer`
  Get/Set/GetSupported DigitalOutMode on the display's `AppleCLCD2` service)
  to Swift. Symbols are resolved at runtime with `dlopen`/`dlsym`, so no
  private framework is linked and a macOS update that removes them disables
  the feature instead of breaking launch.
- Per-display opt-in: The menubar gets, per connected external display, its
  current link mode ("Odyssey G70B: 8-bit YCbCr 4:4:4 Limited") and a toggle
  "Keep on RGB Full". The rule is stored by the display's hardware match key
  (`e-19501-s1536`, the same identity layouts use), so it follows the
  monitor across ports and sets. Nothing is hardcoded for the G70B.
- Policies are a small table, starting with one: "RGB Full" (SDR, RGB, Full
  range; when switching pick 8-bit, the highest Score on ties). New policies
  are a new table entry plus a test.
- Triggers: App launch, every settled display change the coordinator already
  handles (replug, wake), and `NSWorkspace.didWakeNotification`, debounced
  2 s. Added during implementation: A read-only check every 30 s, because a
  link switched back without a display change sends no event (found by
  reverting it with `g70b-rgbd set 156`). Checked off the main queue because a switch is verified after 3 s.
- Idempotence: Read first, switch only when wrong (a switch blanks the
  display for a moment). Two attempts per trigger (verify after 3 s, then
  5 s), as in `g70b-rgbd`.
- Loop guard: At most 3 switches per display per 10 minutes. Beyond that,
  stop and notify once that macOS keeps reverting it.
- The re-negotiation after a switch is marked self-caused, so layout
  restore and window capture ignore it.
- Notifications. Success: "Odyssey G70B: Sharp text restored. macOS had
  switched it to YCbCr 4:4:4 Limited; it is back on 8-bit RGB Full."
  Failure: Says which step failed. Every fix notifies (observed about once a
  day).
- README section and `docs/manual-testing.md` steps.

## Non-scope

EDID patching (spec v2 section 4), the BetterDisplay CLI fallback, HDR,
resolution or HiDPI changes, a rules editor in Manage layouts, deleting or
changing `~/git/best-display` (its LaunchAgent is not installed, so nothing
runs twice).

## Boundary interfaces

- `DefubarCore.LinkColorElement`: id, encoding, range, EOTF, depth, score,
  decoded from the framework's element dictionaries.
- `DefubarCore.LinkPolicy`: `isSatisfied(by:)` and `target(in:)`.
- `DefubarCore.LinkDecision.decide(current:supported:policy:)` returns
  `.alreadyCorrect`, `.switchTo(id)` or `.noSuitableMode`. Pure, unit tested.
- `DefubarCore.LinkRuleStore`: `link-rules.json` beside the other stores,
  match key to policy.
- `DisplayLinkSystem` protocol (core) with `IOMFBLinkSystem` (app):
  `state(forMatchKey:)` gives current id, timing id and supported elements;
  `setColor(_:timing:forMatchKey:)`. `AppleCLCD2` services are matched by
  `LegacyManufacturerID` plus `SerialNumber` (or `ProductID` without a
  serial), which equals the existing match key.
- `Coordinator.enforceLinkModes(reason:)`, `MenuView` toggle and status line.

## Gates

1. `swift test`: All existing tests pass, plus new tests for element
   decoding, the policy (8-bit chosen over 10-bit, Limited and YCbCr never
   satisfy), the decision, the loop guard and the rule store round trip.
2. With the G70B on YCbCr (it is right now, color 156): Enable the toggle.
   Within 10 s the link is RGB Full (`g70b-rgbd status` as the oracle shows
   color 153), one notification, no window moved and no layout restored.
3. Trigger again (relaunch): Log says already correct, no blank, no
   notification.
4. Replug the HDMI cable and sleep/wake: Same outcome as gate 2 without user
   action.
5. Toggle off: No switch on the next replug.

## Risks

- Private API: Can change with any macOS update. Mitigated by `dlsym` and a
  menu note "Color mode control unavailable on this macOS".
- Blanking loop if macOS reverts immediately: The loop guard caps it.
- A switch during a layout restore could interleave badly: Enforcement runs
  only after the coordinator's settle handling has finished, and its own
  events are self-caused.

## Decisions

1. 10-bit SDR RGB Full counts as correct; a switch goes to 8-bit.
2. Configuration lives in the menubar only.
