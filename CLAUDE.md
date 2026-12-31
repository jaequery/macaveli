# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Repo layout

Monorepo with two apps, no monorepo tooling — each app builds independently.

- `macos/` — the macOS menubar app (Swift, Xcode, Sparkle auto-updates). All
  paths in this doc that begin with `Macaveli/` or refer to `Makefile`,
  `scripts/`, etc. live under `macos/`. **Exception: `appcast.xml` lives at the
  monorepo root** — it's the committed source of truth that `generate_appcast`
  reads/rewrites; the *served* feed is a copy uploaded to the CDN (see the
  Updates section). The `make appcast`/`make release` scripts read and write the
  repo-root copy one level up from `macos/`.
- `web/` — the marketing landing page (Next.js 15, TypeScript, Tailwind v4).
  See `web/README.md`.

The remaining sections describe the macOS app; run all macOS commands from
`macos/`.

## Build & run (macOS app)

The Makefile is the canonical way to build outside of Xcode (Xcode signing is fiddly — see README). Run from `macos/`.

- `make build` — `xcodebuild -scheme Macaveli build SYMROOT=$PWD/build`, drops the app at `./build/Debug/Macaveli.app`.
- `make run` — build + open the debug app.
- `make dmg` — runs `scripts/build-dmg.sh`: archives Release, exports a Developer-ID-signed `.app`, re-signs the bundled `ffmpeg` (Xcode misses it because it's a plain Resource, not an "Embed & Sign" build-phase output), builds a DMG with a `/Applications` symlink, signs it, then notarizes + staples via `notarytool`. Outputs `build/Macaveli-<version>.dmg` plus a stable-named `build/Macaveli.dmg`.
- `make upload` — runs `scripts/upload-dmg.sh`: uploads `build/Macaveli-<version>.dmg` to the DO Spaces CDN bucket (creds from repo-root `.env`) and writes the versioned CDN URL to `build/dmg-url.txt`.
- `make publish-web` — writes `../web/version.json` = `{"version","downloadUrl"}` using the just-uploaded CDN URL. The bucket hosts the DMG (nothing is copied into `web/public/`); the landing page and changelog import `version.json` and point the Download CTA at `downloadUrl` (`web/app/page.tsx`, `web/app/changelog/page.tsx`).
- `make release` — full pipeline: `bump-version → dmg → upload → publish-web → appcast-release → upload-appcast → commit-release`. The final commit+push of `version.json` triggers a Vercel redeploy, so the website download link updates to the new version automatically. **Changelog release notes (`web/app/changelog/data.ts`) are NOT auto-written — when cutting/assisting a release, author the new `Release` entry (newest first) as part of the release: derive user-facing, benefit-oriented `changes` (`type`: feature/fix/improvement) from the commits since the last tag, not raw commit messages.**
- `make appcast <export-folder>` — runs `scripts/generate-appcast.sh`: zips the exported `.app`, runs Sparkle's `generate_appcast` (found under `~/Library/Developer/Xcode/DerivedData/Macaveli*`), signs the zip, and rewrites each enclosure URL to the CDN zip (`<S3_CDN_URL>/Macaveli.zip`). Copies the updated `appcast.xml` back to the repo root. `make upload-appcast` then pushes `appcast.xml` + the signed zip to the CDN.
- `make generate-keys` — wraps `scripts/generate-keys.sh` (Sparkle EdDSA keypair).

### One-time setup for `make dmg`

`build-dmg.sh` pre-flights both of these and fails loudly with instructions if missing.

1. Install a **Developer ID Application** cert from <https://developer.apple.com/account/resources/certificates/list> into the login keychain. The Xcode-managed "Apple Development" cert is dev-only — Gatekeeper won't accept it.
2. Create a `notarytool` keychain profile (one time): `xcrun notarytool store-credentials macaveli-notary --apple-id <email> --team-id 7BWUZV469T --password <app-specific password from appleid.apple.com>`.

Local-test escape hatch: `SKIP_NOTARIZE=1 make dmg` builds a signed-but-not-notarized DMG (Gatekeeper warns users) without needing the notary profile.

There is no test target.

### Accessibility-permissions gotcha when iterating locally

macOS keys accessibility grants by bundle id + binary signature. Running multiple builds (Xcode, `make`, an installed release) confuses System Settings → Privacy & Security → Accessibility — only one will keep the permission. If hotkeys silently stop working after a rebuild: quit every Macaveli instance, delete it from the Accessibility list, relaunch the build under test, re-grant.

## Architecture

macOS menu-bar app (SwiftUI `MenuBarExtra` in `Macaveli/src/App.swift`, with an `NSApplicationDelegateAdaptor` for lifecycle). No main window — UI lives in the menubar popover.

### Control flow when a hotkey fires

The interesting code path is hotkey → mouse event interception → AX window manipulation. Three singletons cooperate:

1. **`HotkeysManager.shared`** (`src/Manager/HotkeysManager.swift`) — loads `UserHotkey`s from `UserDefaults` (one per `HotkeyType`: `.move`, `.resize`). For each hotkey it picks one of two registration paths based on whether the hotkey is modifier-only:
   - **Normal hotkey** (has a non-modifier key): registered via ShortcutRecorder's `GlobalShortcutMonitor` with separate `.down` / `.up` `ShortcutAction`s.
   - **Modifier-only** (e.g. just `⌃⌥`): ShortcutRecorder doesn't deliver key-up for these, so it falls back to `NSEvent.addGlobalMonitorForEvents` + `addLocalMonitorForEvents` watching `.flagsChanged`. `handleFlagsChanged` force-stops tracking on every flag change, then starts again if the current modifier mask matches.
2. **`CGEventSupervisor`** (SPM dep) — when a `UserHotkey` has a `mouseButton` other than `.none`, `startTracking` subscribes to `.leftMouseDown`/`.rightMouseDown` (and `…Up`) CGEvents, **cancels** them (so the host app never sees the click), and uses them as the start/stop trigger for `MouseTracker`. When `mouseButton == .none`, `MouseTracker` starts immediately on hotkey-down.
3. **`MouseTracker.shared`** (`src/Manager/MouseTracker.swift`) — once started, calls `WindowManager.getCurrentWindow()` once to snapshot the target window, then installs an `NSEvent.addGlobalMonitorForEvents` for the appropriate drag/move event type and updates the window's AX `kAXPositionAttribute` / `kAXSizeAttribute` on each callback. A 4 s `trackingTimer` auto-stops tracking as a safety net.

`AppDelegate.applicationDidFinishLaunching` touches `HotkeysManager.shared` immediately so hotkeys work before the menubar UI is ever opened.

### Window targeting

`WindowManager.getCurrentWindow()` (`src/Manager/WindowManager.swift`) finds the window under the cursor in two stages:

1. Primary: `AXUIElementCopyElementAtPosition` on the system-wide AX element, then walk parents until the element with role `kAXWindowRole` is found.
2. Fallback (when AX hit-testing fails): enumerate `CGWindowListCopyWindowInfo` sorted by layer, find the first window whose bounds contain the cursor, then pull its `AXUIElement` via the owning PID.

Windows belonging to Macaveli itself are skipped. Windows from apps in `IGNORE_APP_BUNDLE_ID` (`src/Constants.swift` — CleanShotX, HazeOver, the notification center) are skipped at both the targeting step and the `MouseTracker.shouldIgnore` step. Add new opt-outs here.

### Quadrant resize

When the `useQuadrants` preference is on, `MouseTracker.prepareTracking` snapshots which 3×3 cell of the window the cursor started in (`determineQuadrant`). `resizeWindowBasedOnMouseLocation` then dispatches per-cell logic: corners pin the opposite corner, edges resize one axis, **center resizes symmetrically from the middle**. Note the y-axis flip — AX uses top-left origin while `NSEvent.mouseLocation` uses bottom-left, hence `convertYCoordinateBecauseTheAreTwoFuckingCoordinateSystems` in `WindowManager`.

### Never Sleep + the SleepGuard root daemon

`DisplaySleepManager` (`src/Manager/DisplaySleepManager.swift`) owns the "Never
Sleep" control — three rungs: `.off`, `.whileLidOpen` (IOKit display-sleep
assertion, no root, released on quit), and `.evenLidClosed` (`pmset disablesleep
1`, needs root via an `osascript … with administrator privileges` prompt; the
only lever that survives a lid-close, and it can't be scoped to AC-only).

Because `.evenLidClosed` would otherwise strand the Mac awake on battery (lid
shut, in a bag, no screen to warn on), it's bounded from both ends:

- **Enable-gate:** `setMode` refuses to *enter* `.evenLidClosed` unless on AC
  (`onACPower()`, a synchronous `IOPSGetProvidingPowerSourceType` read).
- **Auto-revert:** a tiny root LaunchDaemon, **SleepGuard**, is registered via
  `SMAppService.daemon` while `.evenLidClosed` is active and unregistered when
  leaving it (`setSleepGuard`). Its *entire* job: on a power-source change, if on
  battery **and** `disablesleep == 1`, run `pmset -a disablesleep 0`. So an
  unplug auto-clears the dangerous state with no user present.

**SleepGuard security posture (by construction):** no IPC (takes no commands —
it can only ever *clear* the setting, never enable, so there's no channel to
drive a root process); no interpolated input (the one command is the fixed
literal `pmset -a disablesleep 0`); event-driven via
`IOPSNotificationCreateRunLoopSource` (blocks in `CFRunLoopRun`, ~0 CPU/battery
idle, never polls); and it ships **inside** the signed/notarized app bundle on a
root-owned, Gatekeeper-validated path (no user-writable launch target). Source:
`Helper/SleepGuard/main.swift`; launchd job: `Helper/com.jaequery.Macaveli.SleepGuard.plist`.
It logs to `/Library/Logs/Macaveli-SleepGuard.log`. First registration sends the
user to System Settings → Login Items to approve the background item.

**Build/packaging:** the helper is NOT an Xcode target — it's compiled + embedded
by `scripts/embed-sleepguard.sh`, called post-build from both `make build`
(Debug, `Apple Development`, non-hardened) and `scripts/build-dmg.sh` (Release,
Developer ID, hardened runtime + secure timestamp, so notarization accepts it).
The script builds a universal binary, drops it at `Contents/MacOS/MacaveliSleepGuard`
+ `Contents/Library/LaunchDaemons/`, signs it, then re-seals the app shell. It
derives the exact signing identity from the app's own signature to dodge the
"ambiguous Apple Development cert" trap. `make build` strips any prior embed
before `xcodebuild` runs so the incremental code-sign step never chokes on the
post-build helper.

### Remote (view + control other Macs)

`RemoteMacManager` (`src/Manager/RemoteMacManager.swift`) + `RemoteMacSection`
(`src/View/RemoteMacView.swift`, mounted as the **Remote** group in its own
**Remote** tab, `RemoteTabView` in `CheatsheetView.swift`). Macaveli streams no pixels itself — it finds Macs and hands a `vnc://` URL
to Apple's Screen Sharing.app (opened by bundle id `com.apple.ScreenSharing`, so a
third-party VNC client can't hijack it), which owns auth, encryption, view and
control.

- **Discovery:** `NWBrowser` on Bonjour `_rfb._tcp` (needs `NSBonjourServices` +
  `NSLocalNetworkUsageDescription` in `Macaveli-Info.plist`; macOS 15 prompts once).
  Service names are the Sharing "Computer Name", not dialable host names, so
  connecting to a nearby Mac first resolves it to IPv4 with a throwaway
  `NWConnection`. Policy-denied browsing surfaces a Local Network hint.
- **Saved Macs:** typed addresses (host, IP, `host:port`, `vnc://…`) normalized by
  `RemoteAddress.vncURL` (passwords stripped) and stored as JSON under the
  `remoteMacs` UserDefaults key.
- **This Mac:** "Screen Sharing on?" = a loopback TCP connect to 5900 (also true
  for Remote Management / other VNC servers). Off → deep-links System Settings →
  Sharing. On → lists `<LocalHostName>.local`, `en*` IPv4s and the Tailscale
  `utun` 100.64/10 address, click-to-copy.
- **Internet reach** is via the user's own network path (Tailscale recommended);
  there is no Macaveli relay. Never suggest port-forwarding 5900.

### Share links (upload a capture, copy a link)

Screenshots and recordings can be uploaded to macaveli.com and replaced on the
clipboard by a link that lasts 30 days. The server side is in `web/`
(`web/README.md`, "Share links").

- **Consent first:** automatic uploads are off (`shareAutomatically`) until the
  user turns them on, from the one-time question after the first capture
  (`shareAsked`) or the menu switch. The annotator's "Copy link" works either
  way after the same notice (`shareNoticeAccepted`). With it off, nothing may
  touch the network without a click on Copy link, Try again or Delete. Clipboard history is never uploaded.
- **`ShareClient.swift`** (Foundation only): the API calls, retries, and
  `ShareUpload`, which streams 16 MB parts from disk, four at a time. Running it
  again after a failure resumes with the parts already sent.
- **`ShareManager.swift`**: consent, jobs, the clipboard rule, link history in
  Application Support (`Macaveli/SharedLinks`), delete tokens in the Keychain.
  The link replaces the clipboard only if `NSPasteboard.changeCount` is what it was
  when the capture ended, or if what is there is the automatic link of an
  earlier capture.
- **`ScreenshotManager`** also compares `changeCount` before and after
  `screencapture`: a cancelled capture leaves an older image there, which must
  never be uploaded.
- **Big recordings:** an MP4 over 100 MB (with Optimize off) gets a temporary
  smaller copy (`RecordingExporter.smallerCopy`). The saved file is never touched.
- **`ShareCard.swift`** is the corner card. It is taken off screen while a capture
  runs, as `sharingType = .none` alone is ignored by newer ScreenCaptureKit.
  `SharedLinksView.swift` is the menu section.

### Updates (Sparkle)

`UpdatesManager` wraps `SPUStandardUpdaterController`. The feed URL and public EdDSA key are baked into `Macaveli-Info.plist` (`SUFeedURL`, `SUPublicEDKey`). `SUFeedURL` points at the **CDN** (`https://macaveli.sfo3.cdn.digitaloceanspaces.com/appcast.xml`), not GitHub — so auto-updates keep working even if the repo goes private. `appcast.xml` is committed at the repo root as the source of truth and regenerated by `make appcast` after exporting a release build; `generate-appcast.sh` rewrites each enclosure to the CDN zip (`…/Macaveli.zip`), and `make release` (via `upload-appcast`) uploads the regenerated appcast + signed zip to the CDN with `no-cache` (both use stable keys and are overwritten each release, so they must not be cached as immutable). The CDN base comes from `S3_CDN_URL` in `.env`.

**If you flip the repo private:** `SUFeedURL` already points at the CDN, so do it in this order — (1) cut at least one release *while still public* so users update to a build carrying the CDN feed URL, then (2) flip private. Apps shipped before the CDN feed was introduced had `…/main/appcast.xml` (GitHub raw) baked in; once the repo is private that URL 404s and those apps can't self-heal (the feed they fetch is the dead one). They'd need a manual reinstall.

## SPM dependencies (resolved by Xcode, not Package.swift)

Declared in `Macaveli.xcodeproj/project.pbxproj`:

- `ShortcutRecorder` — global hotkey registration + recorder UI.
- `CGEventSupervisor` — low-level CGEvent tap with per-subscriber cancel semantics; used to swallow the mouse-down that triggers a drag.
- `Sparkle` — auto-updates.
- `LaunchAtLogin-Modern` — login item toggle.

## Preferences

All settings live in `UserDefaults` via plain string keys. The canonical list is `PreferenceKey` in `src/Manager/Preferences.swift` (`focusOnApp`, `showMenuBarIcon`, `useQuadrants`, `requireMouseClick`, `shareAutomatically`). Saved remote Macs live under `remoteMacs` (JSON, see `RemoteMacManager`). Per-hotkey state is stored separately by `HotkeysManager` under `"<HotkeyType>"` (archived `Shortcut`) and `"<HotkeyType>_mouseButton"`.

## Design System

Always read `DESIGN.md` (repo root) before making any visual or UI decision, in the
macOS app **and** the web landing page — they share one system. Font choices, color
tokens, spacing, layout, and aesthetic direction are defined there. North star:
"one install, your Mac is ready" (Apple-native minimalism; SF Pro + JetBrains Mono
signature; cyan→pink aurora wash for hero/first-run only). Do not deviate without
explicit user approval. In QA mode, flag any UI that doesn't match `DESIGN.md`.
