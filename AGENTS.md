# Agent Notes

Portmon is a macOS menu bar app that lists everything listening locally, identifies what it
is, and lets you act on it. Swift 6, SwiftUI hosted in an AppKit panel, SwiftPM only — there
is no Xcode project.

Read this before changing anything. The **Traps** section in particular: each entry is a bug
that was found the hard way, and undoing one reintroduces it.

## Product Direction

The category is crowded with apps that list ports and kill them. That part is a commodity.

Portmon's edge is **knowing what a server actually is** — the project, the framework and
version, the git branch, whether it's still answering, what page it's serving. Detection is
the moat. When choosing between two implementations, favour the one that identifies things
more precisely, even if it costs more work.

Second principle: **honesty over convenience**. A reading we can't take renders as `—`, never
`0`. A kill that failed says so rather than animating the row away. A tunnel that isn't
resolvable yet isn't handed over as if it were.

Third: **the panel is a glance, not a dashboard**. Anything not scannable in a second belongs
in the expanded row, not on it. Rows default to Simple density for this reason.

## Repo Map

```
Sources/Portmon/
  Core/        scanning, project + framework detection, Docker, metrics, git, ancestry
  Services/    health probing, page previews, tunnels, terminal attach, app launching
  Store/       ServerStore (@Observable), filtering/sorting/grouping, preferences
  UI/          status item, panel, list, detail card, settings, hotkey, theme
  main.swift   CLI entry (--list, --login-status, --enable-login, --disable-login)

Tests/PortmonTests/     pure-logic tests only
Resources/AppIcon.icon  Icon Composer document, compiled by actool at build time
scripts/                build-app.sh, build-dmg.sh, install-local.sh, release.sh, icon/
```

`Core` never imports SwiftUI. The UI never shells out — everything that spawns a process
lives in `Core` or `Services`.

## Architecture

`PortScanner` runs `lsof -nP -iTCP -sTCP:LISTEN -F pcLn` and produces `ServerEntry` values.
Enrichers then fill in optional fields independently — metrics, git, health — so a row
renders before every enricher has finished.

`ServerStore` owns all state and rebuilds derived values (`sections`, `rows`,
`conflictPorts`) only when an input changes, via `inputsChanged()`. They were computed
properties once, and `conflictPorts` was read per row inside the list body, so the whole
folding pipeline ran n times per frame.

`ListShaper` is pure: search, sort, fold, group. Everything the list does is reproducible
from its inputs, which is why it's the part with tests.

## Traps

**The panel must not resize while open.** `NSWindow` origins are bottom-left, so a height
change moves the *top* edge and walks the panel away from the menu bar. `PanelController`
picks a size once in `sizeOnOpen` and leaves it; content scrolls. Never set
`NSHostingView.sizingOptions = .intrinsicContentSize` here.

**Anything that changes on refresh needs a reserved slot.** CPU and uptime are
monospaced-digit in fixed frames, and the row's second line is a single composed `Text`
rather than separate views, so nothing can shove anything else sideways. The sparkline uses
a floored y-axis and fixed x-slots — scaling it to its own window maximum made an idle
server redraw as a full-height cliff every two seconds.

**Only animate the list when it changes shape.** `commit()` compares row identities. A
refresh that merely moved a number must not animate, or the list shimmers while you read it.

**Automatic health checks run at most once a minute per listener.** `HealthMonitor` keeps reports across scans and discards them when the port disappears, its PID set changes or Docker reports a different container ID. Re-probing every scan rewrote the list continuously. Retain the last known container ID only when `docker ps` failed, never when it answered without that port. Discard health for ignored listeners. Skip native database protocols per row, in Docker or not, report them as non-HTTP and keep their HTTP endpoints eligible. Probe the loopback address the row is bound to, because another process can hold the same port on the other one. A connection that closes without a reply and fails HTTPS gets one scheduled retry after a minute to allow for startup, and a manual check does not use it up. Leave definite non-HTTP replies alone because every probe makes Gradle daemons log failed handshakes. Docker still needs periodic checks because its backend can outlive containers and metadata may be unavailable. Only explicit Refresh bypasses the schedule. Keep probes off the scan cycle because awaiting wedged servers made scans outlast the poll interval.

**No `confirmationDialog` from the panel.** It's a separate window, so presenting it takes
key focus and dismisses the panel underneath. Confirmations are an in-panel footer bar.
Relatedly, `windowDidResignKey` must not close the panel — menus opened from inside it
resign key too.

**Status item images must be templates, and never tinted.** Set `isTemplate = true` on the
image handed to the button, *after* any `withSymbolConfiguration` (which returns a copy with
the flag cleared). Setting `contentTintColor` at all opts the button out of automatic
menu-bar adaptation, so it stops following light/dark.

**The alert dot is the one exception, and it has to pay for the adaptation itself.** A template
image is tinted wholesale to the menu bar's colour, so a badged image can't be one — the dot
would come out black. `PanelController.badged` therefore draws the plug itself, in
`labelColor`, and the image must be built with `NSImage(size:flipped:drawingHandler:)` rather
than composited once: the handler runs inside the button's own appearance, so `labelColor`
resolves to white on a dark menu bar and black on a light one. Compositing eagerly bakes in
whichever appearance was current when that scan finished, and the icon then stays that colour
through a light/dark switch. Verified both ways by switching appearance with the app running.

**The count is set as an `attributedTitle` in both states, never as `title`.** The count often
doesn't change when an alert clears, and assigning an unchanged string can leave the previous
colour in place — the number stays orange after the problem is gone.

**A menu bar signal blinks once per problem, not once per scan.** `PanelController` remembers
which issue IDs it has already flagged, which is why `ServerIssue.id` is kind-plus-port and
carries no pid: a restarted server is the same problem, and an ID that changed under it would
blink again every 15 seconds. The dot holds the state; the blink only says "look now".

**Sparkle's windows open *behind* the panel.** The panel is at `.popUpMenu` level, so an
update dialog appears underneath it and can only be read after dismissing the panel by hand.
`UpdateController` closes the panel from `SPUStandardUserDriverDelegate` — both
`standardUserDriverWillHandleShowingUpdate` and `standardUserDriverWillShowModalAlert`, since
the first covers the update dialog and the second the "you're up to date" and error alerts.
Closing runs synchronously inside the callback: a modal alert spins its own run loop, which
doesn't service queued main-actor work, so a `Task` hop wouldn't land until the alert was
already dismissed.

**Scheduled updates are announced by us, not by Sparkle.** `UpdateWindowObserver` returns
`false` from `standardUserDriverShouldHandleShowingScheduledUpdate`, so a check nobody asked for
never throws a dialog up — for an accessory app that dialog lands behind whatever you're
working in, which Sparkle itself warns about ("users may not take notice to update alerts that
show up in the background"). The version arrives through
`standardUserDriverWillHandleShowingUpdate` with `handleShowingUpdate == false` and becomes
`pendingUpdate`, which the panel footer offers as "Update to x.y.z". Opting in requires
`supportsGentleScheduledUpdateReminders` — these are optional Objective-C protocol methods, so a
misspelled Swift signature compiles happily and is simply never called. Verify at runtime.

**Anything in the panel that hands over to Sparkle must `dismiss()` first.** Sparkle only tells
the delegate it's about to show an alert when the check was *user*-initiated
(`SPUStandardUserDriver.m`: `if (state.userInitiated && ...)`). Clicking the footer reminder
re-focuses an alert found on Sparkle's own schedule, so nothing is announced and the panel would
sit on top of the window it just asked for. Don't reach for a "Sparkle is showing something"
flag to solve this: the session-finish callback hangs off Sparkle's abort path, so the flag can
stick, and a stuck flag means a menu bar app that won't open its menu.

The residue: clicking the status item while an update alert is up still covers it, and
dismissing the panel reveals it again. Left alone deliberately — that's the user choosing the
panel, not a dialog appearing somewhere they can't see.

**The menu bar dot means a *server* needs attention, and nothing else.** A pending app update
is not a server problem, and the tooltip enumerates servers. If the dot ever starts meaning
"something, somewhere" both signals stop being worth reading.

**Verify the update flow with `Portmon_OPEN_ON_LAUNCH=update`.** The panel's overflow menu
can't be reached through accessibility, so there's no way to click "Check for Updates" from a
script. That value opens the panel, waits until it's unambiguously up, then asks for an update.
Test against an isolated bundle ID — `BUNDLE_ID=is.ian.portmon.updatecheck VERSION=0.2.9
BUILD_NUMBER=3 ./scripts/build-app.sh` — so Sparkle's state doesn't land in the real domain.
Sparkle only runs a scheduled check in a *fresh* domain, so `defaults delete` it between runs;
deleting `SULastCheckTime` alone isn't enough. `SUEnableAutomaticChecks -bool YES` exercises the
gentle reminder, `NO` exercises the user-initiated path without a scheduled check racing it.
Quit every other copy first: the hotkey belongs to whichever instance registered it, and the
panel can only be opened from a script by hotkey.

**Issues are folded per port, not per entry.** Both halves of a conflict are one conflict, and
a stale worktree holding a contested port is usually *why* it's contested — one kill fixes
both. Counting them separately makes the menu bar overstate how much is wrong.

**Ports are identifiers, not quantities.** `Text("\(port)")` localises 4321 into "4,321".
Use `Text(verbatim:)`.

**`cloudflared --http-host-header` needs the `=` form.** Passed as a separate argument it
prints its help and never starts. Without the flag, dev servers reject the request — Vite
answers "This host is not allowed".

**Tunnel URLs aren't resolvable when cloudflared prints them.** Measured: URL at 5.4s, DNS at
8.6s. Opening one inside that window gets NXDOMAIN, which macOS caches, so the link keeps
failing long after the tunnel is healthy. `waitUntilResolvable` checks via `dig @1.1.1.1`
deliberately — asking the system resolver would cache the very negative answer we're
avoiding.

**Keep draining cloudflared's output** for the tunnel's whole life. Stop reading and the pipe
fills, which blocks cloudflared and takes the tunnel down.

**Missing metrics render as `—`, never `0`.** Root- and other-user-owned processes reject
`proc_pidinfo`. A zero reads as "idle", which is a lie. They sort last, not as zero.

**Kill reports failure.** `kill(2)` returns EPERM for processes you don't own. Animating the
row away regardless is a lie — the server is still there and returns on the next scan.

**Never signal `com.docker.backend`.** It holds the port of every container, so killing it for one port takes all of them down. Kill and Restart use `killablePIDs`, which leaves it out whether or not the container is known. A row has no container whenever `docker ps` fails or doesn't list the port, and then the footer says it couldn't be identified. Stop and Restart on a container go through `docker stop` and `docker restart`.

**Don't hand-draw an `.icns`.** macOS 26 puts a legacy icon in its own rounded container but
doesn't mask it, so a self-drawn squircle renders as a squircle inside a squircle, and a
full-bleed square renders as a square. `actool` compiles `Resources/AppIcon.icon` into both
`Assets.car` (macOS 26) and a generated `.icns` (macOS 15 and earlier) from one source.

**`lockFocus()` renders at the display's backing scale.** On Retina, asking for 1024 gives
2048, and `iconutil` silently drops a rendition whose pixel size is wrong. Draw into an
`NSBitmapImageRep` with explicit pixel dimensions.

## Code Style

4-space indent. No force unwraps. `guard` for early exit.

Comments explain *why*, not what. Most comments in this codebase mark a trap — don't remove
them as noise.

Design tokens live in `UI/Theme.swift`. If a spacing, radius or colour value is used twice,
it belongs there.

`UserDefaults` keys are shared with the pre-rewrite release (`pinnedKeys`, `ignoredPorts`,
`ignoredCommands`, `ignoredTargets`, `showAllProcesses`). Don't rename them or people lose
their configuration.

The app's name and identity are build variables (`APP_NAME`, `EXECUTABLE_NAME`, `BUNDLE_ID`,
`SIGN_IDENTITY`), and `AppInfo` reads them from the bundle. Don't hardcode any of them in
source.

`APP_NAME` is the display name and `EXECUTABLE_NAME` the binary inside the bundle, and they
differ on purpose: `Portmon.app` containing `MacOS/portmon`. Capitalising a command is
unusual, and it would break anyone scripting `portmon` on a case-sensitive volume. The DMG
takes the lowercase name too, because it ends up in a download URL that the appcast has
already published.

## Development Commands

```sh
swift build                  # build
swift run portmon            # run from source (no bundle: previews and login items won't work)
swift run portmon --list     # scan and print as TSV — fastest way to check detection
swift test                   # pure-logic tests
make build                   # build dist/Portmon.app
make publish-local           # build, sign, install to /Applications, relaunch
make dmg                     # drag-install DMG
```

`Portmon_OPEN_ON_LAUNCH=1|expand|settings|update` drives the panel on launch, for screenshots
and UI checks without a real click. `update` also asks Sparkle for an update once the panel is
up — see the Traps entry, which has the rest of the setup that check needs.

## Verification

Tests cover the pure logic only: lsof parsing, Docker port mapping, search and regex,
nil-safe metric sorting, sibling-port folding, conflict detection, classification, exposure,
ancestry trust, tunnel URL extraction. The UI is untested.

For anything touching live processes, verify against real state rather than reasoning about
it. `swift run portmon --list` before and after a detection change is the quickest useful
diff.

Several bugs here were only visible when the built app was actually launched — a dynamic-link
failure and a hardened-runtime failure both passed every build check and appeared only at
runtime. Don't claim something works because it compiles.

## Bundle Size

The release bundle is ~7.1 MB, ~4.1 MB compressed into the DMG.

**The app ships universal**, so it runs on every Mac that runs macOS 15 rather than only Apple
Silicon. That costs ~2.3 MB — the second slice of both the app binary and Sparkle. It's a
deliberate trade: nothing in the codebase is architecture-specific, so the alternative was
excluding Intel Macs purely as an artefact of `swift build` targeting the build machine.

`BUILD_DIR` is read from `swift build --show-bin-path` with the arch flags, never hardcoded. A
universal build lands in `.build/apple/Products/Release`, but `.build/release` is a symlink to
the single-arch directory that survives any earlier plain `swift build` — copying from it
ships one slice inside an app that claims two, and nothing about that fails loudly.

Two steps still trim what's genuinely dead, both before signing since `codesign` seals bytes:

`strip -x` on the main binary. A SwiftPM release build leaves the full symbol table behind —
over half the executable, and nothing reads it at runtime. `-x` drops local symbols only, so
public frames still symbolicate in a crash report. Universal: 4.7 MB → 2.3 MB.

Sparkle's `Headers`, `PrivateHeaders` and `Modules` are deleted. They're what you'd compile
against; a shipped app linked at build time and never opens them.

There's also a thinning step that reduces Sparkle to the app's architecture. It reads that arch
off the built binary and **no-ops while the app is universal** — it exists so that going back to
single-arch doesn't leave a megabyte of unreachable Sparkle behind. Don't hardcode `arm64` into
it; that's what makes it safe to leave in place.

The rest is the icon: `Assets.car` (1.45 MB, the layered icon macOS 26 renders itself) plus
`AppIcon.icns` (0.58 MB, for macOS 15–25). Both eras have to ship, so the icon is ~2 MB and
that's the floor unless the minimum target moves to macOS 26.

Verify a universal build with `lipo -archs` on the app binary *and* on Sparkle's five Mach-Os,
then run the Intel slice under Rosetta — `arch -x86_64 …/MacOS/portmon --list`. Sparkle is a
load-time dependency, so the app surviving launch under `arch -x86_64` is what proves its Intel
slice resolves.

## Releasing

Pushing a `v*` tag runs `.github/workflows/release.yml`. One runner builds the app without any secrets. A second, fresh one signs it with Portmon's self-signed identity, makes the DMG, signs that for Sparkle, writes the update feed and publishes all of it as a GitHub release. Keep them apart: build dependencies can run any code, and the second runner holds both keys, so it runs only macOS tools and this repository's scripts. `scripts/package-release.sh` is that second half, and CI runs it with throwaway keys. **Publishing the release is what ships the update.**

`scripts/release.sh` is the local path for a Developer ID build: it builds, signs, runs a pre-flight, produces a DMG, notarises, staples and writes the same feed.

The pre-flight deliberately does **not** run `spctl --assess`: an app that's signed but not
yet notarised always reports `rejected / source=Unnotarized Developer ID`, so gating on it
would abort every release before it could be notarised. It asserts the hardened-runtime flag
and launches the app instead. `spctl` runs after stapling, where it reflects what a
downloader actually gets.

**The update feed is `appcast.xml` on the latest GitHub release.** Installed copies read `releases/latest/download/appcast.xml`, which GitHub redirects to the newest release that isn't a draft or pre-release. A latest release without that file breaks update checks for everyone. The feed URL is baked into every build's Info.plist and cannot move afterwards without orphaning everyone on an older version, so it defaults in `build-app.sh` rather than being passed per release. (It also means the repo has to stay public.)

**Every build that people run must be signed with the "Portmon Signing" identity.** macOS ties permissions such as Automation to the signature, and an ad-hoc one changes with every build, so one ad-hoc release makes everyone grant them again. `scripts/create-signing-identity.sh` creates the identity in the login keychain and stores the same one in the `SIGNING_IDENTITY_P12` and `SIGNING_IDENTITY_PASSWORD` Actions secrets. The release fails without them. CI signs its bundle with a throwaway identity through the same `scripts/import-signing-identity.sh`, because codesign on the macOS 26 runners is stricter than on macOS 27: v0.3.8 passed locally and failed there. It is Portmon's own rather than shared with other apps, because a leaked identity lets someone sign as every app that uses it. It uses the hardened runtime, so other processes can't inject a library and borrow those permissions. A self-signed app has no Team ID, so without `Resources/SelfSigned.entitlements` library validation refuses to load Sparkle and the app exits on launch. Never add `allow-dyld-environment-variables` there.

**Local builds carry the latest release's build number.** Sparkle compares only that number, so `install-local.sh` reads it from the feed and labels the build `x.y.z-local`. With a lower number the app would offer to replace the local build with the release.

**0.3.4 to 0.3.6 can never update themselves.** They shipped with a feed URL on a `main` branch that doesn't exist, and with the public key of the project this one is derived from, whose private half we don't hold. Sparkle only accepts a new key from a build signed with the old one, or with a matching Developer ID, and these are ad-hoc signed. Their users have to download a newer version by hand once.

Update signing is an EdDSA key pair generated by Sparkle's `generate_keys --account portmon`. The **public** half is pinned as the default `SPARKLE_PUBLIC_KEY` in `build-app.sh` — it ships in every copy's Info.plist, so it isn't a secret, and like the feed URL it can't change without invalidating every signature an installed copy will accept. The **private** half lives in the login keychain and in the `SPARKLE_PRIVATE_KEY` Actions secret, and must never enter the repo.

`scripts/sign-update.sh` signs the DMG and writes the feed for both paths. It checks the signature against the public key inside the built app, because signing with the wrong key succeeds and every installed copy then refuses the update. It also refuses a build number that doesn't match the app.

Losing the private key means no existing install can ever be updated again — they'd each have to
re-download by hand. An Actions secret can't be read back, so it is not a backup. Keep one outside the login keychain.
