# Manual test procedure

Prerequisites: at least one external monitor, the app built and running
(`Scripts/make-app.sh && open "build/HDMI Defubar.app"`).

## Baseline and learning

1. With all monitors connected, arrange displays as desired in
   System Settings > Displays.
2. Wait about 7 seconds (2 s settle plus 5 s stability). The menubar should show "Last action: Learned adjusted
   layout" (or use Save current layout).
3. Run `swift run hdmi-defubar --dump` and confirm `savedLayout` is non-null
   for the current `setKey`.

## Restore on reconnect

4. Unplug the HDMI monitor, wait for displays to settle, replug it.
5. If macOS assigns a new display ID and a default config, the app should
   restore resolution and arrangement within a few seconds of the settle
   window and post a notification saying it did so.
6. If macOS happens to restore the correct config itself, the app should do
   nothing (no notification).

## Learner does not fight the restorer

7. After a restore, make no changes; confirm no "Learned" action appears
   (self-caused events must not be learned).
8. Rearrange displays manually; after 5 seconds of stability the app should
   learn the new arrangement. Unplug and replug to confirm the new
   arrangement is what gets restored.

## Pause

9. Enable "Pause automatic handling". Unplug and replug a monitor and let
   macOS mess up the layout; the app must not intervene.
10. Disable pause and use "Restore saved layout" to fix it manually.

## Store corruption

11. Quit the app, corrupt the store
    (`echo garbage > ~/Library/Application\ Support/hdmi-defubar/layouts.json`),
    relaunch. The app should notify about the unreadable store, move it to
    `layouts.json.corrupt` and start fresh.

## Resolution variants

12. With all monitors connected and a layout learned, change one external to a
    different resolution in System Settings and wait for the stability window.
    The notification should say a resolution variant was learned, and the
    menubar entry for the set should become a submenu with two variants.
13. Set the resolution back and wait. The first variant should be picked up
    again, not overwritten: Manage layouts must still show exactly two
    variants, with the first one marked Active.
14. Rename the set to "Home desk" and one variant to "4K" in Manage layouts.
    Click into a name field: The current name must already be there and be
    appendable, not vanish on the first keystroke. Click elsewhere without
    pressing Enter; the name must still stick.
15. Clear a name field completely. The derived name should come back.

## Window memory

16. Enable "Remember window positions" in the menu and grant Accessibility
    access when the prompt appears (the app must be launched from
    /Applications, and the permission has to be granted again after every
    rebuild because the ad-hoc signature changes).
17. Spread windows across all monitors, wait 20 seconds, then confirm
    `swift run hdmi-defubar --dump` reports a non-zero `rememberedWindows`.
18. Unplug a monitor, wait for the windows to pile up, replug it. About a
    second and a half after the displays settle the windows should go back
    where they were, with one notification covering both the display and the
    window restore.
19. Open a new window before replugging. It must be left where it is.
20. Use "Put windows back" from the menu with everything already in place; it
    should report that nothing needed moving rather than shuffling windows.
21. Delete a variant in Manage layouts and confirm its remembered windows go
    with it (`windows.json` should no longer carry that variant id).
22. Replug the same monitor three times, waiting for the windows to settle in
    between. Confirm no capture landed within 8 seconds of a display event:
    `log show --last 10m --style compact --predicate 'subsystem == "dk.ulrik.hdmi-defubar"'`
    must show no `remembered` line less than 8 seconds after a `display event`
    line.
23. Open Manage layouts and expand History on the active variant. Each replug
    should have added at most one "before display change" and one "before
    restore" entry, each listing windows per display.
24. Press Restore on an older entry: The windows go back to it and a new "before
    restore" entry appears at the top. Press Restore on that entry to undo.

## Color signal

Needs an external display that macOS sometimes puts on YCbCr (the Odyssey
G70B). `swift run hdmi-defubar --link-status` reads the link at any time.

25. With the display on `8-bit YCbCr 4:4:4 Limited`, switch on "Keep
    <display> on RGB Full" in the menubar. Within about 5 seconds the display
    blanks briefly, `--link-status` reports `8-bit RGB Full`, one "Sharp text
    restored" notification appears and no layout or window is restored.
26. Quit and relaunch the app. The log shows "already on 8-bit RGB Full"; no
    blank, no notification.
27. Replug the HDMI cable, then sleep the Mac for a minute and wake it. Each
    time the link ends on RGB Full without any action, with a notification
    only if macOS had reverted it.
28. Revert the link without a display event, for example with
    `~/git/best-display/g70b-rgbd set 156`. Within 40 seconds the 30-second
    check switches it back.
29. Switch the toggle off and replug: The link is left as macOS picks it.
