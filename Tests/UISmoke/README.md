# UI smoke test

A CI smoke test that launches the real Mouthtype bundle and drives it with XCUITest (STD-3a, STD-3b). It catches what the unit and
offscreen render tests can't: a bundle that assembles and signs but doesn't start, a status item that never appears, a
Settings window that doesn't open, or a dictation that doesn't get through to its card.

## What it covers

Before granting Accessibility, CI runs a take with the real permission check and a blank TextEdit document. The transcript must reach the clipboard, the card must prompt for paste and the document must stay empty. The existing insertion test checks the same path after the grant.

- The app launches and stays running. The tests wait for a ready marker (below), not just the status item, which is created before the history store opens.
- On first run the "Set Up Mouthtype" window appears, or at least the status item does.
- The Mouthtype window opens (through the `mouthtype://open` link, sent with the smoke environment so even a relaunch stays isolated, falling back to the status item's "Open Mouthtype" row),
  and each sidebar page it can select (Home, Stats, Dictionary, Transforms, Style) shows its heading.
- One dictation end to end (`testFakeDictationLandsOnTheCopyCard`). The test sends `mouthtype://smoke/dictate`, and the app
  runs a start and a stop through the normal controller with a fake capture and a fake engine that returns "Mouthtype smoke
  test take.". A smoke run reports no paste target, so the take goes to the "Nothing to paste into" card. The test waits
  up to 60 s for the card to show that text and fails if it doesn't. It then puts a sentinel on the clipboard, clicks Copy, and waits up to 5 s for the clipboard to equal the
  transcript (delivery may already have left the text there, so the sentinel is what makes the check mean something).

- One take inserted into a real window (`testFakeDictationIsInsertedIntoATextWindow`). The test opens a blank TextEdit
  document (`com.apple.TextEdit`), brings it to the front and clicks into it, then checks the workspace says TextEdit is
  frontmost and the text area has keyboard focus before anything is sent. It launches Mouthtype with the second opt-in
  (`MOUTHTYPE_UI_SMOKE_INSERT=1`), so delivery reads the real Accessibility focus and pastes with a real Cmd-V instead of landing
  on the Copy card. It sends `mouthtype://smoke/dictate` and waits up to 60 s for the document's text to contain
  "Mouthtype smoke test take.". If that never happens it says whether the "Nothing to paste into" card showed, which means
  Mouthtype found no paste target, or the "Copied. Press ⌘V to paste" card, which means Accessibility isn't trusted for it. The document is an untitled throwaway and TextEdit is
  terminated afterwards.

Apart from the insertion test, none of it touches the microphone, a speech model or the cleanup model, and Mouthtype asks
for no permission at launch, so no system prompt gets in the way. The insertion test is the one that needs a permission, below.

## The Accessibility grant

Pasting into another app needs Accessibility for the Mouthtype that CI builds, which is ad-hoc signed and has no grant. The
`xcode-27` label is a GitHub-hosted larger macOS runner (image `xcode-27-arm64`, macOS 27), not a machine of ours. Hosted macOS
images allow passwordless `sudo` and are built so the system TCC database is writable, so the job tries to grant the permission
itself:

1. `scripts/ui-smoke-grant-accessibility.sh` (refuses to run unless `GITHUB_ACTIONS` is true and `RUNNER_ENVIRONMENT` is `github-hosted`) prints `csrutil status` and the `access`
   table's schema, checks the columns it writes exist on this macOS, then inserts `kTCCServiceAccessibility` and
   `kTCCServicePostEvent` rows with `auth_value` 2 for the bundle ID and for the built app's path into
   `/Library/Application Support/com.apple.TCC/TCC.db` with `sudo sqlite3`, restarts `tccd`, and reads the rows back.
2. The step is `continue-on-error`. When it fails, a warning annotation says so and the workflow sets
   `UI_SMOKE_AX_GRANTED=0`.
3. The test step passes `UI_SMOKE_AX_GRANTED` to the tests as `TEST_RUNNER_UI_SMOKE_AX_GRANTED`. The insertion test skips with
   a message when it isn't `1`, so a runner image that refuses the write marks the cross-app part n/a instead of failing the
   Copy-card tests. When the grant reads back but the app still isn't trusted, the test fails and says so.

Nothing here weakens a normal build: the grant is made only in this CI job, for this build's bundle, and the app code needs no
permission change.

## How it runs

Mouthtype is a SwiftPM package with no Xcode app target, so this folder holds a UI-test-only Xcode project. The tests
launch the app by bundle ID (`com.codeswhat.mouthtype`) instead of building it here.

`project.yml` is an XcodeGen spec. The generated `.xcodeproj` isn't committed (`*.xcodeproj` is gitignored). SwiftPM never
sees this folder: `Package.swift` lists its test targets by name, and none of them is `UISmoke`.

The `ui-smoke` job in `.github/workflows/ui-smoke.yml` (its own workflow, so a flake can't fail the tree receipt that `swift.yml` records):

1. Builds the ad-hoc signed bundle with `scripts/build-app.sh` into a known directory.
2. Registers it with LaunchServices (`lsregister -f`) so the bundle ID resolves to that copy.
3. Installs a pinned XcodeGen release (SHA-256 checked) and generates the project.
4. Runs `xcodebuild test -scheme MouthtypeUISmoke -destination 'platform=macOS'`.
5. Uploads the `.xcresult` as `ui-smoke-xcresult` when it fails.

The job isn't a required check yet. Promote it once it has run green for a while.

## Isolation

The tests launch the app with `MOUTHTYPE_UI_SMOKE=1`. `SupportRoot` (in `MouthtypeCore`) then moves the app's data
(history database, instance lock, audio archive, recovery drafts) from Application Support to a temp folder named for the
process, so a run never opens a real history database. UserDefaults and the speech model cache aren't redirected.

## Smoke hooks in the app

All of these are inert unless the process has `MOUTHTYPE_UI_SMOKE=1` (`UISmoke.swift`, built on `SupportRoot.smokeVariable`).
A normal build has no fake engine, no fake capture, no marker and no smoke link.
- `MOUTHTYPE_UI_SMOKE_INSERT=1`, a second opt-in on top of the first. With both set, `UISmoke.focus` returns nil, so the
  inserter reads the real Accessibility focus and delivers into the frontmost app instead of the fake no-target reader. Without
  `MOUTHTYPE_UI_SMOKE=1` it does nothing.

- The fake capture and engine. `AppDelegate` swaps them in for the dictation controller and its pipeline. The fake capture
  returns two seconds of a tone, so the take counts as speech. The speech and cleanup models aren't started, the pipeline
  runs Basic cleanup, and nothing prepares or opens the real microphone (`prepareCapture` and launch's `setUpCapture` are skipped).
- `mouthtype://smoke/dictate`. A start, then a stop, through `DictationController.enqueueAutomation`. Without the flag the
  link is logged and dropped, and it never reaches the automation router, so it needs no opt-in and adds nothing to the
  documented `mouthtype://` verbs.
- The ready marker. Once `finishLaunch` runs (history store open, menu, pill and URL handling built), the status item's
  accessibility identifier becomes `mouthtype-ready`. Until then it has none.

`Tests/MouthtypeMacTests/UISmokeTests.swift` covers the gating: the link is ignored and the fakes are absent for anything but
the exact value `1`, and real insertion needs both flags at exactly `1`.

## Running it locally

It takes over the screen and needs the test runner allowed to control your Mac (System Settings, Privacy & Security,
Accessibility and Automation), so CI is the normal place. If you do run it, quit your own Mouthtype first, because the app
refuses to start a second instance, and build the bundle and register it as the job does:

```sh
bash scripts/build-app.sh
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f build/Mouthtype.app
xcodegen generate --spec Tests/UISmoke/project.yml
xcodebuild test -project Tests/UISmoke/MouthtypeUISmoke.xcodeproj -scheme MouthtypeUISmoke -destination 'platform=macOS'
```

To check that the tests compile without running them, use `xcodebuild build-for-testing` with the same arguments.
