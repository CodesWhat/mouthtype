# UI smoke test

A CI smoke test that launches the real Mouthtype bundle and drives it with XCUITest (STD-3a). It catches what the unit and
offscreen render tests can't: a bundle that assembles and signs but doesn't start, a status item that never appears, or a
Settings window that doesn't open.

## What it covers

- The app launches and stays running.
- On first run the "Set Up Mouthtype" window appears, or at least the status item does.
- The Mouthtype window opens (through the `mouthtype://open` link, sent with the smoke environment so even a relaunch stays isolated, falling back to the status item's "Open Mouthtype" row),
  and each sidebar page it can select (Home, Stats, Dictionary, Transforms, Style) shows its heading.

It doesn't dictate, insert text, or touch the microphone, speech models, or Accessibility. Mouthtype asks for none of those
at launch, so no system prompt gets in the way.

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
