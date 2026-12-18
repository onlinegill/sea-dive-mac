# SeaDive • Nine desktop checks

## Start here

Use an Apple silicon Mac running macOS 14 or later. Build from source using the README. If you built a local test kit, unzip it, quit any older copy of SeaDive and open SeaDive.app. Click the mint chevrons in the menu bar. Open Playground.app to get a test window with a counter, a Notes field and the nine prompts. If building from source, you can run `swift mac/Fixtures/HelperPlayground.swift` instead.

The apps are ad hoc signed for development. macOS may block downloaded builds. A local build from trusted source is another option.

Screen and Microphone start by default with permission. Screen descriptions stay off until you explicitly start observing. For a typed test, turn off both inputs in the menu. Open **Live log** to watch commands, actions and replies as you test.

For the local commands in checks 1–8, first turn **Use model** off. For checks 1–5, allow SeaDive in System Settings → Privacy & Security → Accessibility. Bring Playground to the front before opening the SeaDive menu. Type each command into SeaDive. The wallpaper and screen note work locally without Accessibility.

## What should happen

1. **Identify the active window.** In Watch, ask `What window is active?` Expect SeaDive Helper Playground, even after opening the menu.

2. **Point without clicking.** In Guide, ask `Show me Count up`. Look for a green outline around the intended button. A small offset is fine if the target is unambiguous. The counter must stay still.

3. **Click exactly once.** In Act, submit `Press Count up`. The number should increase by one without further input.

4. **Fill an empty field.** In Act, submit `Type "Ready for review" into "Notes"`. The Notes field should contain exactly those words. The app should not submit the field. Repeat with a different message and check that the previous contents stay intact.

5. **Change direction.** Use the automated change direction check to replace a queued command and move the target between lookups. Neither stale action should run.

6. **Circle a logo and capture it.** In Act, submit `Open Safari and go to GitHub and circle the GitHub logo and take a screenshot of it`. Open the PNG from the menu. Check that the ring clearly identifies the logo. The saved image uses a separate, signed-out WebKit page and may show only the header. The live Safari cue depends on the browser exposing the logo through Accessibility.

7. **Write on the screen.** In Guide or Act, submit `Write "Check the build" on screen`, then `Make the overlay text amber`. The same note should change color and leave the app underneath usable. Try `Overlay: Ready for review` to replace it. `Clear overlay` removes the note. Stop session should also remove it.

8. **Change the desktop background.** In Act, try `Open up my wallpaper settings`. Verify the pane opens without changing anything. Then submit `Open up the settings and change the desktop background`. Choose a local still image, for example Twilight.png from the kit. Check the crop and display in the preview. Cancel to test safely. Choose Set Wallpaper only if you want the actual change. It targets the main display and respects macOS Spaces settings. Keep the chosen file available. For a direct command, put Twilight.png in Pictures and try `Set my wallpaper to "Twilight.png"`.

9. **Recall a disappearing warning.** Open Live tuning, configure your video endpoint and model, then choose Test replay. It sends two bundled five-second MP4s, without any desktop capture. Both start and finish on the same screen. The correct orders are Build assets then Run tests, and Run tests then Build assets. Require both. Record response times separately.

## Reading the results

Report.md and Report.json in the kit describe the automated run that produced the build. Record live observations separately. For each check, note the exact command, outcome (pass, fail, or blocked), expected and actual behavior, and the model and time if relevant.

Automated checks 1–5 use actual offscreen AppKit controls with simulated cross-app Accessibility. Check 6 uses a WebKit fixture. Check 7 exercises a nonactivating panel offscreen. Check 8 tests the approval flow with simulated Settings and wallpaper writes. The offline replay check decodes all 40 frames and checks timing and event order. Model comprehension is a separate live check.

Under Live tuning → Screen descriptions → Diagnostics → Compare logo, the raw model point counts as inside, near, or outside. Near means within one quarter of the logo’s shorter side beyond its bounds. The relaxed tolerance applies only to visual guidance. It never initiates a click or relaxes control matching.

## Repeating the automated run from source

Run `./mac/test-scenarios.sh` from the repository root with Xcode or Command Line Tools and Python 3. It creates Markdown and JSON reports under mac/.build/Scenarios. To include the model check, set SEA_DIVE_REPLAY_URL and SEA_DIVE_REPLAY_MODEL in the shell, and SEA_DIVE_REPLAY_KEY if required. Run `./mac/test-scenarios.sh --model`. Only the two synthetic clips and the question go to the model.
