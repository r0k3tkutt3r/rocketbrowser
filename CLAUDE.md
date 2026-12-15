# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Rocket is a personal macOS web browser built on WKWebView. Pure AppKit, programmatic UI (no storyboards, no SwiftUI), no third-party dependencies, no Xcode project. One Swift module in `Sources/`, compiled directly with `swiftc`. A stripped-down iPhone/iPad version lives in `iOS/` — UIKit, same rules, and the repo's only Xcode project, because device signing needs one (see "The iOS app" below).

## Commands

Build the app bundle (output: `build/Rocket.app`):

```bash
./build.sh
```

Run it:

```bash
open build/Rocket.app
```

There is no test target. Logic is verified with small throwaway harnesses: compile the file under test together with a `main.swift` full of asserts, then run it. Example:

```bash
swiftc -swift-version 5 Sources/BookmarkStore.swift /path/to/test/main.swift -o /tmp/t && /tmp/t
```

`BookmarkStore`, `HistoryStore`, and `SuggestionEngine` are written to support this: stores take an injectable `fileURL` in `init`, and the ML functions (`SuggestionEngine.trainModel` / `.predict` / `.features`) are pure static functions with no UI or singleton dependencies. Keep new logic testable the same way.

Build the iOS app (open `iOS/Rocket.xcodeproj` in Xcode and Run, or from the shell). Signing is automatic under team `HWWPT38672`; `-allowProvisioningUpdates` lets Xcode fetch the profile:

```bash
xcodebuild -project iOS/Rocket.xcodeproj -scheme Rocket -configuration Release -destination 'generic/platform=iOS' -allowProvisioningUpdates build
```

`./build.sh --phone` does that and installs + relaunches it on the first paired iPhone (`ROCKET_DEVICE=<udid>` overrides); `./build.sh --both` is `--install` on the Mac followed by `--phone`.

To verify the app launches without stealing the user's screen, use `open -ngj build/Rocket.app` (new instance, hidden, no focus), then check `pgrep -x Rocket` and `ls ~/Library/DiagnosticReports | grep -i rocket`. The sandbox blocks `kill`; ask the user to run `pkill -x Rocket`. If Rocket is already running, plain `open` will focus the old instance instead of launching the new build — the user must quit first.

## Build system facts

- `build.sh` compiles `Sources/*.swift` with `-O -swift-version 5`, copies `Info.plist` into the bundle, and ad-hoc codesigns. Stay in Swift 5 language mode; the code is not strict-concurrency clean.
- `main.swift` is the only file allowed top-level statements.
- Minimum macOS is 14 (`-target arm64-apple-macos14.0` and `LSMinimumSystemVersion`). APIs newer than macOS 14 need an `#available` guard.
- The app icon is generated at build time, not committed: `build.sh` compiles `Tools/*.swift` (`AppIcon.draw` + a `@main` CLI) into a throwaway binary, renders the 10 `.iconset` PNGs, and packs them with `iconutil` into `Contents/Resources/Rocket.icns`, which `CFBundleIconFile` points at. There are still no image assets in the repo. Finder, Launchpad and ⌘-Tab read only that `.icns` — `NSApp.applicationIconImage` would affect just the live Dock tile, which is why it is no longer set.
- `Helpers/RocketSpeech/` is the one SwiftPM package and the one third-party dependency (kokoro-coreml, pinned by commit). It is NOT in the app bundle: Tools ▸ Read Aloud downloads it into `~/Library/Application Support/Rocket/RocketSpeech/` (`ReadAloudEngine`), because it is 38 MB in a 14 MB browser. `./build.sh --speech` builds it, `strip -x`es the dylib and executable (24 → 12.7 MB), signs them inside-out, zips the folder to `build/RocketSpeech.zip`, and writes `Helpers/RocketSpeech/release.txt` (URL, SHA-256, download and installed bytes) and prints the `gh release create speech-<sha12>` command that publishes it. Every build copies `release.txt` into the bundle's Info.plist (`RocketSpeechURL`/`SHA256`/`DownloadBytes`/`InstalledBytes`), which the app signature seals; the download is refused unless it hashes to exactly that, since it is code Rocket runs. The tag carries the hash, so a new engine never replaces the asset an older Rocket points at — publish before shipping a build whose `release.txt` changed. No `release.txt` means no Read Aloud menu. Ad-hoc builds sign the helper WITHOUT hardened runtime: under it an ad-hoc process refuses an ad-hoc dylib ("different Team IDs"), measured. Not handled: an installed engine is never updated to a newer pinned one; Remove and re-download does it.
- `Tools/` is compiled separately from `Sources/` and must never be added to the app target: it has its own `@main`. Top-level statements still require `main.swift`, hence the `@main enum`.

## Architecture

**A tab IS a window.** Rocket uses native macOS window tabbing (Safari-style), not a custom tab bar. Every tab is an `NSWindow` owned by one `BrowserWindowController`, grouped by `window.tabbingIdentifier` (`rocket.browser`, or `rocket.private` for incognito windows so they never merge with normal ones). New tabs are created with `addTabbedWindow`. `AppDelegate` keeps every live controller in its `controllers` array (`register`/`unregister`, unregistered in `windowWillClose`) — that array is the only owner, so forgetting to register leaks nothing but makes the window vanish from app-level operations.

**Incognito is a session with a self-destructing store.** "New Incognito Window" (⇧⌘N) creates an `IncognitoSession`: a `WKWebsiteDataStore(forIdentifier: UUID)` on disk at `~/Library/WebKit/com.kushmodi.rocket/WebsiteDataStore/<uuid>` (lowercased), shared by every tab/popup spawned from that window (separate ⇧⌘N windows get separate sessions). Controllers `attach()`/`detach()`; when the last one detaches, the session wipes data via `removeData(allWebsiteDataTypes)` FIRST — `WKWebsiteDataStore.remove(forIdentifier:)` reports "in use (by network process)" for as long as the app runs, so it's only a retried best-effort — then force-deletes the store directory. `IncognitoSession.purgeLeftoverStores()` sweeps crash/quit orphans at launch (identifier stores are only ever incognito). `isPrivate` is computed from `incognitoSession != nil`. Incognito also forces both content-rule lists on (ignoring toggles), injects `PrivacyShield` anti-fingerprinting scripts (GPC, screen-size = window size, hardwareConcurrency 8, fixed storage quota — see the file for what's deliberately NOT spoofed and why), searches DuckDuckGo instead of Google (`URLResolver.resolve(_:privateSearch:)`), and shows an in-memory start page (`NewTabPage.openIncognito`, loaded as a string so the URL stays `about:blank` — no file, no suggestion chips). External links from other apps route to `frontNormalBrowserController`, never into incognito. `ContentBlocker.apply(to:isIncognito:)` re-adds the PrivacyShield scripts because it wipes all user scripts — keep that invariant or settings toggles will strip incognito protections.

**Two menus, two jobs.** The View menu holds commands acting on the page in front of you (reload, zoom, bookmarks bar, full screen); the Tools menu holds everything that changes how Rocket itself behaves (ad/cookie/fingerprint toggles, search suggestions, downloads and their scanning policy, new-tab suggestions and wallpaper). Put a new feature toggle in Tools, not View. The Develop menu is the third: inspector, page source, and AI Agent Access — the MCP toggle lives there rather than in Tools because handing the browser to an agent is a developer act, not a browsing preference.

**Menus work through the responder chain.** Almost all menu items have `target: nil`. The key window's `BrowserWindowController` handles them first; `AppDelegate` is the end of the chain and handles the no-window case (e.g. ⌘T with everything closed — both classes implement `newWindowForTab(_:)` on purpose). Enabled states, checkmarks, and dynamic titles ("Add Bookmark" ↔ "Remove Bookmark") live in `validateMenuItem` on both classes. Dynamic menus (Bookmarks, New Tab Suggestions) rebuild in `menuNeedsUpdate` via `NSMenuDelegate`.

**State flows through stores + one notification.** `BookmarkStore` and `HistoryStore` are singletons that persist JSON into `~/Library/Application Support/Rocket/`. Every `BookmarkStore` mutation posts `.bookmarksDidChange`; the bookmarks bar in every window and each window's star toolbar item observe it and rebuild. Don't mutate bookmark state any other way — save + notify happens inside the store.

**`Bookmark` is both bookmark and folder.** One struct: `children == nil` means bookmark, `children != nil` means folder (`isFolder`). `id: UUID` is generated in a custom `init(from:)` when missing, which is how pre-folder JSON files migrate silently. Store operations (`update`, `removeItem`, `moveBookmark`) recurse through `children`.

**Web view chrome is KVO.** `BrowserWindowController.startObservations()` observes `url`, `title`, `estimatedProgress`, `isLoading`, `canGoBack`, `canGoForward` on the web view and pushes into the URL field, window title, progress bar, and toolbar validation. The controller is also the `WKNavigationDelegate`, `WKUIDelegate`, and `WKDownloadDelegate`.

**Content blocking is native WebKit rules.** `ContentBlocker` compiles two curated `WKContentRuleList`s (ads/trackers, cookie-consent) from Swift arrays of domains via `WKContentRuleListStore`. The list identifier embeds a hash of the rules JSON — editing the domain arrays automatically recompiles on next launch and prunes stale compiled lists. `apply(to:)` is idempotent (remove-all then re-add) because popup web views share the opener's `WKUserContentController`. Toggles live in the Tools menu and reload every open tab through the `applyToAllWebViews` closure set by `AppDelegate`. The ads toggle also carries `signInWallScript`, which hides Facebook's signed-out "See more on Facebook" modal. Its class names are generated, so the script matches it by shape instead: a `role="dialog"` holding both `email` and `pass` inputs. A signed-in password re-prompt has no email field, and the header log-in form is not a dialog, so neither is touched. The rule is a `:has()` stylesheet injected at document start, not a script that hunts for the modal. A document-end script waited for Facebook's bundles to load, which left the modal on screen for seconds.

**Suggestions are a tiny local MLP, deliberately not ONNX/CoreML.** `SuggestionEngine` trains a softmax net (`TinyMLP`, plain Swift SGD) on `HistoryStore` visits. Inputs are `11 + vocab.count`: day-of-week one-hot (7), cyclical time of day (2), weekend flag (1), session-start flag (1), then a one-hot of the *previous* host — that block is what lets it learn transitions (mail → calendar). Training samples are weighted by recency × `engagementWeight` (attention, not visit count), and `predict` multiplies the net's output by a per-host "due-ness" factor from `context(from:at:)` — a site is lifted when it is overdue against its own median inter-visit gap and damped when you just left it; the host you came from is never suggested. Needs ≥25 visits across ≥3 hosts or `trainModel` returns nil. Retrains at most once per day, but keeps retrying until a first model exists — the "last trained" stamp is only written on success (this was a real bug; don't reintroduce it). Changing the feature layout makes older saved models stale: `modelMatchesCurrentFeatures` compares `mlp.inputSize` against `11 + vocab.count` and forces a retrain. A stale model still predicts rather than crashing (its narrower first layer just ignores the extra inputs), so widening the vector is safe; *narrowing* it would not be. The new tab page renders predictions as chips plus a retrain button.

**The address bar shows a simplified URL, never a lie.** `URLDisplay.displayString` renders `google.com — hello` for searches and the host (minus `www.`) otherwise; deeper subdomains are deliberately kept because collapsing `accounts.google.com` to `google.com` is the phishing trick. `URLField.onFocus` swaps the real URL back in the instant the field is focused, so editing, copying and ⌘L are unaffected, and `controlTextDidEndEditing` restores the short form.

**Waypoint hosts are detected, never listed.** `WaypointDetector` decides a host is a pass-through (sign-in redirector, SSO hop, shortener) from behaviour alone: OAuth/SAML query parameters on ≥50% of visits, or ≥80% of visits under `transientDwellLimit` (12s) *and* ≥50% arrived by redirect. A host with ≥3 visits past `destinationDwellFloor` (30s) is always a destination — that guard is what keeps `github.com` in the model despite its OAuth traffic. Feeding it requires `Visit.dwell` and `Visit.viaRedirect`: `BrowserWindowController` opens a visit in `didFinish`, closes it in `didStartProvisionalNavigation` and in `windowWillClose`. `SuggestionEngine` unions these hosts with the user's manual exclusions at both training and prediction time.

**Downloads outlive the tab that started them.** `DownloadsManager.shared` is the `WKDownloadDelegate`, not the window controller, so closing a tab never kills its download. Speed comes from sampling `WKDownload.progress` on a 0.5s timer with exponential smoothing; the timer stops itself when nothing is running. Every mutation posts `.downloadsDidChange`.

**`Content-Disposition: attachment` decides, not `canShowMIMEType`.** WebKit will happily *display* a PNG or PDF the server marked as an attachment, and the `download` attribute is no help: WebKit ignores it cross-origin, as the spec says. Canva's exports are exactly that — a cross-origin `<a download>` to an S3 URL with `response-content-disposition=attachment` — so `decidePolicyFor navigationResponse` returned `.allow` and the image rendered in a tab (or, in the hidden iframe sites use, nowhere). Measured against a real controller with a local server: same-origin `<a download>`, blob, and `application/octet-stream` worked; hidden iframe, main-frame navigation, `window.open`, cross-origin `<a download>` and `target=_blank` all silently did nothing until the header was honoured. A popup whose only navigation became a download is closed by `began(_:suggestedName:)` (never the last window). Right-click ▸ Download Image is a separate door: WebKit hands that `WKDownload` over only through the private `_webView:contextMenuDidCreateDownload:` (the selector is in this macOS's WebKit; there is no public one), and without it the download has no delegate and is cancelled without a word. Synthetic right-clicks cannot exercise it — WebKit's menu comes back empty — so that path is verified by hand.

**VirusTotal sends a hash, not your file.** `VirusTotal.scan` hashes locally (streaming SHA-256) and looks the hash up; a file is only ever uploaded when `uploadsUnknownFiles` is explicitly enabled, which is off by default and gated behind a confirmation because VirusTotal retains and shares uploads. The key lives in the login keychain; `importKeyFromFileIfAvailable()` re-reads a plain-text key file at every launch (path in `VTKeyFilePath`, or `virustotalkey.txt` in Application Support) and overwrites the keychain copy, which also re-establishes the app's own ownership of the item. What counts as worth scanning is `DownloadRiskAssessor` — file *types* (executables, archives, macro documents, extensionless files) plus a 25 MB size floor.

**Attention is measured, not assumed.** `Visit.activeTime` counts only seconds where the tab was front-most *and* Rocket was the active app, capped at `Visit.activeTimeCap` (15 min) so one long session cannot dominate. `BrowserWindowController` accumulates it via `resumeActiveTiming`/`pauseActiveTiming`, driven by `windowDidBecomeKey`/`windowDidResignKey` and the `NSApplication` active notifications, and hands it to `closeVisit(id:at:activeTime:)`. `Visit.engagementSeconds` falls back to wall-clock `dwell` for history recorded before this existed.

**The new tab page talks back through one shared bridge.** `NewTabPageBridge.shared` is the only `WKScriptMessageHandler` named `rocket`, and it routes on `message.webView`, never on a captured controller. This is not cosmetic: popups inherit the opener's `userContentController`, so a per-controller handler was overwritten whenever a popup opened (the opener's messages then reloaded the popup's tab) and removed outright when the popup closed (`messageHandlers.rocket` became undefined and the page's JS threw) — both left the retrain button spinning forever. For the same reason `windowWillClose` must NOT remove that handler; the bridge is a singleton, so there is no retain cycle to break. The page also restores its own button after 8s as a backstop.

**Address bar completions are latency-first, not debounce-first.** There is deliberately no debounce: `AddressCompleter` (shared by both apps) renders local matches (bookmarks, history, the literal typed text) synchronously on every keystroke, then keeps at most one engine request in flight and records only the newest query as pending, firing it the moment the current one lands. A debounce meant nothing arrived until typing stopped, which is exactly what it felt like. Completions are cached per query (`AddressSuggestionProvider.cached`), so backspacing replays instantly, and the previous query's completions are carried forward while a newer request is in flight so the list never collapses mid-word. `SuggestionsDropdown.show` reuses its row views for the same reason — rebuilding the view tree on every keystroke cost ~3 ms; updating rows in place costs ~1.7 ms (p99 6.9 ms, never over a 16 ms frame). The completions session is `.ephemeral` so keystroke requests carry no cookies.

**History suggestions are ranked by usage, not recency.** `HistoryRanker` decides which past URLs reach the address bar. A site always competes as its bare root; a deeper page only earns its own row with `minimumVisitsForDeepURL` (2) visits and `minimumEngagementForDeepURL` (15s) of attention, which is what stops a chat thread or article you opened once from outranking the site itself. Scores are frecency (14-day half-life × engagement) × match quality, where quality is tiered by query length: whole-host prefix always counts, inner-label prefix needs 2+ characters, and a mid-string match needs 3+. The public suffix is excluded from label matching — without that, one "c" matches every `.com` host. Search-result URLs are never offered as deep pages (`URLDisplay.searchQuery` detects them): you would just search again.

Do NOT reuse `WaypointDetector` to filter address-bar suggestions. Its false positives are cheap for the model but expensive here — on real history it flags `github.com` and `discord.com` alongside `accounts.google.com`, and typing "git" must still offer GitHub.

**The history window searches raw, the address bar searches ranked.** `HistoryWindow` (⌘Y) filters with `HistoryGrouping.matches` — a plain case-insensitive substring test over title, URL and host — and never `HistoryRanker`. This is the mirror image of the warning above: the ranker exists to suppress one-off deep URLs so they cannot outrank a site in completions, and the history window exists precisely to find those pages again. Wiring the ranker in here would hide the only thing the screen is for. `HistoryGrouping` also owns date grouping (Today / Yesterday / weekday inside 7 days / date beyond) and is pure, so it is testable against fixed dates.

**Session restore is saved always, restored optionally.** `SessionStore` writes `session.json` on a 2s debounce (navigation, tab close) and on `applicationWillTerminate`; the `RestoreSession` toggle in Tools only decides whether *launch* consumes it. `SessionSnapshot.build` is the pure half — it drops incognito tabs and new-tab pages, drops windows left empty, and preserves window and tab order — while `AppDelegate.currentSessionSnapshot` does the untestable part, walking `window.tabGroup?.windows` for tab-bar order. The ⇧⌘T stack rides in the same file so it survives a restart.

`AppDelegate.previousSession` MUST stay an in-memory copy read once at launch. The live session overwrites `session.json` within seconds of starting up, so re-reading disk for "Reopen Last Session" would hand back the empty tab the user is looking at — the command would appear to work and do nothing.

**Tab cost is measured, not modelled.** `TabActivity` asks the kernel what a tab's web
content process is really doing — `proc_pid_rusage` for cumulative CPU and physical
footprint — sampled by one 30-second timer in `AppDelegate`, because a rate is the
difference between two samples and a menu opened cold has only one. The pid comes from
the private `_webProcessIdentifier` read through KVC behind `responds(to:)`, the same
shape as the backspace preference. Tools ▸ Tab Activity rebuilds from those readings,
worst first, and touches no page: polling a background tab's DOM would wake the very
process it is reporting on. Bytes transferred are deliberately absent — WebKit zeroes
`transferSize` for cross-origin resources without `Timing-Allow-Origin`, so the only
available number undercounts exactly the heavy pages. WebKit runs one process per *site*,
so tabs sharing a site report one set of figures between them, marked "(shared)".

**Sign-in hops are preconnected, never prefetched.** `WaypointPreconnect` warms the
TCP+TLS connection to the host that usually follows a waypoint. The *URL* an OAuth
redirector will produce is unknowable to the browser — it depends on the server's session
— but the host is learned from consecutive visits in your own history (≥3 observations,
≥50% share, within 5 minutes), and a connection is all the next hop needs early. It rides
on `rel="preconnect"`, WebKit's own primitive: measured against a local listener it opens
the TCP connection and sends no request bytes. Gated on `WaypointDetector`'s flags, whose
set is cached for 10 minutes because `analyze` parses every URL in the history. The host
travels as a `callAsyncJavaScript` argument in `.defaultClient`, never spliced into
source. Never in incognito — the prediction is drawn from normal browsing, and connecting
on its say-so would carry that history's shape into a private session. The same file
carries the half that fires far more often: `hoverScript` warms a link's origin after the
pointer rests on it for 120 ms, capped at 12 origins per page and skipping the page's own
origin. That one lives entirely in the page — the decision needs nothing native, and a
message handler would add latency to a feature whose purpose is removing it — and it is
gated on `isTrusted` like every autofill listener, so a page cannot forge hovers to make
Rocket connect somewhere (verified: a forged `mouseover` reaches the listener and warms
nothing). It is out of incognito for a plainer reason than the redirect half: "I looked at
this link" is exactly what a private window must not tell a host.

**The Develop menu drives the inspector through private API, because there is no other
door.** `isInspectable` only publishes the view to Safari's Develop menu; it does not let
the app open the inspector itself, and measured, `_WKInspector.show()` on a view with
`isInspectable` alone does nothing at all — `isConnected` stays 0. The switch that matters
is the private `developerExtrasEnabled` preference, set in `BrowserWindowController.init`
beside the backspace preference so popups get it too. With it on, `show`, `showConsole`
and `close` all work, and ⌥⌘I toggles the way Safari's does.

Turning it on is only half of it: the inspector must also be told to open **detached**,
which `forceDetachedInspector` does by writing WebKit's private
`WebKit2InspectorStartsAttached` preference. WebKit's default is attached, and attached
cannot work here — it inserts a `WKInspectorWKWebView` into the window's content view and
then resizes the inspected view by hand, while that view is pinned to all four edges with
constraints. Measured on a clean profile: the inspector lands at 1100×500 underneath a
page view still at the full 1100×752, so it is invisible behind the page, has no window of
its own to close, and flickers while Auto Layout and WebKit take turns. That was a real
bug, reported as "flashes like crazy, the pane is blank, I can't exit". Calling `detach`
straight after `show` does NOT fix it (measured: no effect at all) — the preference has to
be set before WebKit builds the inspector, which is why it is written in `init`, where it
also covers WebKit's own right-click item, and again in `callInspector`, because WebKit
rewrites that key whenever the inspector is docked or undocked by hand. Two harness
findings worth keeping: a closed `_WKInspectorWindow` stays in `NSApp.windows` hidden and
a reopen builds a second one, so "is the inspector open" means *any* inspector window is
visible; and `isVisible` on `_WKInspector` reports true for the attached-and-invisible
case, so it cannot be used to tell whether anything is actually on screen.

"View Page Source" serialises
`document.documentElement.outerHTML` into a new tab as escaped text — the live DOM, not
the bytes the server sent, which the page's own header says out loud. That tab is opened
by `openSourceTab`, not `openInNewTab(nil)`: the latter starts the new tab page loading
and the source loses the race against it, leaving you looking at the start page.

Right-click ▸ Inspect Element is guaranteed rather than assumed. WebKit adds that item
itself once developer extras are on, but its context menu is built in the web process and
cannot be opened or read from a test — a synthetic right-click produces an empty menu — so
`RocketWebView` (the only reason that subclass exists) overrides `willOpenMenu` and adds
the item when the menu does not already offer one, matching WebKit's by identifier as well
as by title so a localized build is not double-counted. WebKit's own item is left alone
where it exists, because it inspects the exact element under the pointer and an appended
item cannot. The item uses `inspectElement`, not the ⌥⌘I `showWebInspector` toggle:
validation rewrites that one's title to "Close Web Inspector" while the inspector is open,
which is right for a menu bar and wrong for a right-click.

**Watched values are read by loading the page, not by scraping it.** A price is almost
always written in by script, so `PageWatchChecker` loads the page in a `WKWebView` that
never appears on screen — against the normal data store, so the page shows *your*
session's price — and reads the element with `innerText` (which is why that view has a
real size even though nothing draws it). The element is pinned by a CSS path built from
the selection at the moment the watch is made, and the watch is refused unless that path
selects back to exactly the node highlighted, which `captureScript` reports as `ok`. Two
things make a single read worthless: WebKit throttles off-screen views hard, and pages
show a placeholder before the real number — reading once after `didFinish` returns
"loading…", which is how the first version of this failed its own test. So the value is
polled until two consecutive reads agree *and* `settleFloor` has passed. Checks run
strictly one at a time and no watch may be faster than hourly; this is a background
errand, not a crawl. A change sets `unread`, which is the Dock badge, and opening
Tools ▸ Watches is what counts as having looked. The badge and a Dock bounce are the
notification on purpose: `UNUserNotificationCenter` wants a registered bundle and raises
rather than failing without one, which is a poor trade for a badge. A badge is also easy
to miss on an icon you have just clicked, so launch opens a popover in the front window
for anything that moved while Rocket was closed. What it shows is `PageWatch.unannounced`:
still `unread` *and* changed since the `WatchesAnnouncedAt` stamp, the first condition so
the menu silences it and the second so quitting twice does not deliver the same news
twice. Showing it writes the stamp and deliberately does not mark anything read —
dismissing a popover is not reading the list, and the ● marks carry the news for the
rest of the run. `watchNotificationPopover(for:)` takes the watches it renders instead of
reading the store, which is what lets a harness build and open it with no browser window
and no watches.json anywhere near it.

**A comparison is a name shared by several watches, not a second kind of thing.**
`Comparison` groups `PageWatch`es by an optional `comparison` name and orders them
cheapest first with `WatchValue.number`, which already knows that "$1,299.00" and
"€1.299,00" are the same money. Everything else — the selector capture, the off-screen
recheck, the change detection, the storage — is the watch machinery unchanged, which is
why adding this needed one optional field: the synthesized decoder reads a missing key
as nil, so every watch written before comparisons existed migrates as an ungrouped one.
Values that do not parse as numbers are sorted behind the ones that do rather than
dropped, so a comparison whose site redesigned itself looks wrong instead of looking
empty. The one piece of news a lone watch cannot carry is the cheapest changing hands,
so `PageWatchChecker` reads the group's leader either side of an update and posts
`.comparisonLeaderChanged` when it differs — the watch that moved is deliberately not
the test, because a price *rising* hands the lead to a rival that never changed.

The comparison page is a rendering of the store, never a second copy of it:
`Comparison.open` regenerates `compare.html` and loads it, and every
`.watchesDidChange` rewrites whichever tab is showing it, which is what puts a removed
row or a fresh price on screen with nobody reloading anything. It is opened through
`openBlankTab` (renamed from `openSourceTab`) rather than `openInNewTab(nil)` for the
reason that function documents — a tab whose content Rocket supplies itself must not
race the start page. Its two controls ride the existing `rocket` message handler, and
both refuse to act unless `message.webView.url` is the comparison page: any site can
post to that handler. `page(for:)` is pure and takes the groups it renders, so the whole
layout is testable with no store and no browser; it escapes attribute values with its
own helper because `htmlEscaped` leaves quotes alone, and a page title is written by the
site.

**Browser-install promos are matched by shape, not by selector.** `PromoBlocker` strips "install Chrome" cards from Google's services. Google rotates those class names and ids constantly, so it instead looks for a card-sized block (≤400 characters, climbing at most 8 ancestors) that either links to a Chrome install URL or carries a high-precision pitch phrase *and* owns a button. The ancestor cap is the guard that keeps it from eating an article that merely discusses Chrome, and it no-ops entirely on Google's real Chrome download pages. Its `MutationObserver` sweeps on a `setTimeout`, not `requestAnimationFrame` — rAF is suspended for non-rendering views, so promos in background tabs survived.

**Passwords are enclave-gated; the index deliberately is not.** `PasswordStore` keeps two encryption tiers in `passwords.vault`. Secrets (passwords, notes, OTP seeds) sit under a vault key K that only opens through a Secure Enclave key created with `.userPresence` — every use needs Touch ID or the macOS password, enforced by the enclave itself rather than by app code. The site/username index sits under a second key Ki that a *silent* enclave key opens with no prompt. That asymmetry is the whole design: it is what lets the dropdown and the manager list accounts before you authenticate, the way Chrome and Safari do. The index is still unreadable off this Mac, and local malware learning site+username pairs was accepted because `history.json` already exposes every site in plain text. K is additionally wrapped under a PBKDF2-stretched recovery key (shown once at setup), which is the only way into the vault on another Mac; `needsRestore` is set when the *silent* wrap fails to open, because that is the one check that needs no prompt. `mutate`/`withSecrets` are the only path to K. `markUsed` touches the index only and must stay prompt-free.

**A same-user process is in the threat model, so nothing in the file is trusted because it is there.** Two things used to be forgeable by any process running as you, with no prompt: the gated wrap (ECIES needs only the public half, so a script could wrap its own K and Rocket would seal later saves under it) and the index (Ki opens silently, and the site-to-password link lived only there). Version 2 closes both. `wrapGated` derives its key from ECDH between the gated key and `VaultCrypto.gatedPeer`, a compiled-in point whose private half was discarded, so writing a gated wrap takes the same authentication as reading one; the peer is never read from the file, because a stored peer is one the attacker picks. `VaultSecrets.sealedIndex` is the authoritative copy of the index (minus `lastUsed`, which `markUsed` writes without K), and `mutate`, the only path to secrets, refuses with `.tampered` unless it matches before anything is released. That one check covers passwords and passkeys alike. A row a forged index adds can still be *listed*, since the list needs no prompt, but opening it fails. Tampering sets `needsRestore`, and `restore` rebuilds from the sealed copy, which is also why one damaged index byte no longer costs the vault. Version 1 files are refused everywhere, restore included (`VaultError.legacyFormat`): with no `sealedIndex`, the site each password belongs to is whatever the silently-openable index says, so a planted old-format file restored with the real recovery key would bless a forged map. Restore decides by whether `sealedIndex` is present, never by the version field. `load` also refuses a gated slot whose key answers a no-UI context (`usableWithoutPresence`), which catches a planted silent key.

Not closed, because it needs an anchor the attacker cannot write and an ad-hoc build has none: replacing the gated *blob* with a fresh enclave key and a whole fabricated vault. It cannot reach real secrets, since it has no K, but entries stop working and retyped passwords would land in the attacker's vault. An access control that demands presence from Rocket's context yet opens to an application password would pass `usableWithoutPresence`. The real answer is a Developer ID signature: a pin in the keychain under a team-bound ACL, plus library validation and App Management protecting the bundle.

Every enclave call and PBKDF2 derivation runs on `PasswordStore.queue`, never on main: the enclave may raise its own authentication dialog, and a million PBKDF2 rounds drop frames. State (`file`, `entries`, `indexKey`, `cachedKey`) is read and written on main only; the queue gets immutable copies. The `mutate` body closure therefore runs off-main and must stay pure data work — no UI in it. `PasswordsLockAfter` defaults to 0, meaning every single operation authenticates; `AppDelegate` also drops any cached key on sleep, screen lock, session switch and quit.

**Autofill runs in an isolated content world.** `PasswordAutofill.script` is a `WKUserScript` in `WKContentWorld.world(name: "RocketPasswords")` with its handler registered in that same world, so pages can neither see `window.__rocketPasswords` nor post to the handler — and the world has its own DOM prototypes, so a page overriding `HTMLInputElement.prototype.value` cannot intercept a fill. `ContentBlocker.apply` re-adds it unconditionally for the same reason it re-adds PrivacyShield: that method wipes all user scripts, so a settings toggle must never be able to strip autofill (the "Autofill Passwords" preference is checked natively, when a field reports focus). `PasswordAutofillBridge` is a singleton routing on `message.webView`, exactly like `NewTabPageBridge` and for the same popup reason, so `windowWillClose` must NOT remove the handler. The page only ever reports field ids, rectangles, focus and submits; the account list is a native `PasswordDropdown` panel; nothing fills without a click in native UI; passwords ride as `callAsyncJavaScript` arguments rather than spliced-in source; and a frame is offered accounts only when its registrable domain matches the page's (`SiteMatcher`). `SavePolicy.decide` is pure, so every branch of the save/update/ignore decision is tested.

Field rectangles arrive as CSS pixels plus the top-level viewport width, and the native side derives the scale from `webView.bounds.width / viewportWidth` rather than assuming 1.0 — the same trick `ImageTextScanner` uses, and what makes the panel land correctly under ⌘+/⌘− zoom. `screenRect` refuses to trust a measurement it cannot sanity-check (zero-size rect, an unlaid-out web view, a scale outside 0.2–5, or a result on no screen at all) and falls back to the toolbar key button, because a number taken on faith puts the panel in a corner of the display. `PasswordDropdown.frame(width:height:below:within:)` then clamps: below the field normally, flipped above it when the field sits low, never past an edge, and pinned inside as a last resort. It is pure so the placement rules are testable without a screen — the panel appearing cut off at the top-left corner was a real bug.

**Passkeys are Rocket's own authenticator, not Apple's.** WKWebView's WebAuthn needs the restricted `com.apple.developer.web-browser.public-key-credential` entitlement, which an ad-hoc build cannot carry, so `Passkeys.script` replaces `navigator.credentials.create/get` (publicKey only) and `PublicKeyCredential` in the page world, and `WebAuthn` answers them: ES256 keys, attestation "none", sign count 0, flags UP|UV. The private key is in `VaultSecrets.passkeyKeys`; the rest (`PasskeyEntry`) is in the index so the sheet and the account list need no prompt. Both containers decode new keys with `decodeIfPresent`, which is how older vaults migrate. The page-world handler is reachable by any page, so nothing it sends is trusted: the origin is the frame's `WKSecurityOrigin`, `clientDataJSON` is built natively, the RP id must sit between the host and its registrable domain (`WebAuthn.isValid`), and nothing is created or signed without a native click plus the vault's authentication. Conditional mediation (`mediation: "conditional"`) parks the request on `PasskeyController.conditional` and the autofill dropdown lists its passkeys above passwords. Incognito may sign in but never creates one. Not supported: security keys, phone (hybrid) sign-in, and passkeys held by Apple Passwords or Google Password Manager — neither exports them to another browser. Verified by a WKWebView harness running the real script, with the output checked by `@simplewebauthn/server`.

**Chrome passwords import without a CSV.** `ChromeImport` copies each profile's `Login Data` (and `-wal`) to a private temp dir, reads `logins` with SQLite, and decrypts `v10` values with AES-128-CBC under PBKDF2-SHA1("Chrome Safe Storage" keychain password, "saltysalt", 1003). Reading that keychain item raises macOS's consent dialog and blocks, so it runs off main. Apple Passwords has no such door; its CSV export goes through the CSV importer.

**AI agents drive Rocket over MCP, and Rocket is the server.** `AgentServer` listens on
`127.0.0.1:9317` (`AgentPort` overrides) and answers `POST /mcp` with plain JSON-RPC —
`initialize`, `tools/list`, `tools/call`, `ping`; notifications get 202. No second
binary, no shim: Develop ▸ AI Agent Access copies the one-line `claude mcp add` command or
the Codex `config.toml` block, token included. It serves the initialize-handshake
generation of the protocol on purpose: the 2026-07-28 revision is stateless
(`server/discover`), and every client that speaks it probes, gets method-not-found here
and falls back to `initialize`, which is the documented path. The endpoint is a door into
logged-in sessions, so `AgentServer.rejection(for:token:)` is the part that matters:
`Host` must be loopback (DNS rebinding arrives with its own host name), any request with
`Origin` or `Sec-Fetch-Site` is refused (a page's `fetch` always sends one, an agent's
client never does), `Content-Type` must be `application/json` (a page cannot send that
cross-origin without a preflight nobody answers), and a bearer token generated once into
`UserDefaults` keeps other macOS accounts on the same Mac out — loopback is shared
between users, which is the gap Chrome's remote debugging has. `AgentAccess` reads
`?? false`, the same exception as `RestoreSession` and for the same reason. Incognito
tabs are filtered in `AppDelegate`'s `AgentContext`, not in the tools, so no tool can
reach one by accident. The tool table is `AgentTools.all`: `snapshot` numbers the visible
interactive elements and keeps them on `window.__rocketRefs` in the isolated
`RocketAgent` content world — that world's globals persist for the document, so
`click`/`type` find the same nodes, and its pristine prototypes are what make the
`HTMLInputElement.prototype.value` setter trustworthy, the same trick autofill uses —
while `read` and `evaluate` run in `.page` so the model sees the page's real globals. A
tool's own failure travels in-band as `isError`, so the model reads it and tries
something else; only protocol trouble is a JSON-RPC error. `open`/`navigate`/`click`/
`type` wait for the load they trigger so an agent never has to poll. Clicks are
synthetic (`el.click()`, `isTrusted` false); a site that ignores those needs a native
event at the element's rect, which is the documented upgrade.

**Dark mode rewrites the page's CSS; it never inverts the page.** `DarkMode` (Tools ▸
Dark Mode for All Websites, or View ▸ Dark Mode for <site> per site, stored in
`DarkModeSites` and covering subdomains) reads every stylesheet and appends one adopted
`CSSStyleSheet` holding the same selectors with new colours, so specificity, `:hover`,
`@media` and named `@layer` order all survive and images/video/`url()` are untouched
because nothing rewrites them. Hue and saturation are kept; only lightness moves
(`CURVE`: backgrounds down, text up, borders between). A colour variable can serve two
roles at once, so each gets `--rd-bg--x`/`--rd-text--x`/`--rd-border--x` copies and every
colour property reading `var(--x)` is rewritten to `var(--rd-ROLE--x, var(--x))` — the
fallback is what keeps an undefined copy from making the property invalid. Inline
styles and legacy `bgcolor`/`<font color>` attributes are converted on the element
(Hacker News is all `bgcolor`). Cross-origin sheets the page cannot read are fetched by
`StyleSheetFetcher` over an ephemeral session, `text/css` only, never for loopback,
private-range or dotless hosts (`mayFetch`) — the override sheet is readable by the page,
so an unrestricted fetcher would let a page read CSS off the local network. The script
lives in the `RocketDark` world so pages cannot post to that fetcher. Pages that are
already dark are left alone twice over: the web view's appearance turns dark
(`updateAppearance`, re-run on every commit) so `prefers-color-scheme` themes win, and the
script samples the page's own background with its sheet disabled and stands down if it
is dark. It is injected whenever any site could want it and decides per frame from the
top-level host (`location.ancestorOrigins`), since user scripts belong to a web view,
not a site. Not handled: shadow DOM, SVG presentation attributes, text drawn over
background images.

**Read Aloud is Kokoro in a helper process, not in Rocket.** Right-click on selected text ▸ Read Aloud (inserted under WebKit's plain Copy, which only appears with a selection) sends the top frame's `getSelection()` to `ReadAloud`, which talks newline-delimited JSON to `rocket-speech`: requests in, base64 Float32 24 kHz PCM chunks out, streamed so playback starts on the first sentence. Chosen after comparing ports on this M2 Air: kokoro-coreml (Neural Engine + GPU) beat the MLX port by 8–20× at a third of the memory. Measured here: warm, 18 s of speech in 0.69 s with first audio at 169 ms; a cold helper speaks after ~1.5 s at ~350 MB resident. The first launch of a *newly built* helper binary takes ~6 s, because Core ML recompiles its models for each new binary. The first use ever downloads ~210 MB into `~/Library/Caches/kokoro-coreml`. It is a separate process for two reasons: Rocket stays a dependency-free swiftc build, and quitting the helper is the only way to give its memory back, which `ReadAloud.idleTimeout` (5 min) does by closing its stdin. Every request and stop bumps `requestID`, and anything that arrives for an older id is dropped. That is the whole cancellation story, together with the helper cancelling its in-flight task whenever a new line arrives. Tools ▸ Read Aloud picks `af_heart` or `am_michael` (`ReadAloudVoice`). Only af_heart is in the starter bundle, and the SDK refuses any voice its `KokoroRuntimeManifest.json` doesn't list. That file can't be edited in place, because every launch re-verifies it against the pinned hosted manifest. Pulling the 2.3 GB full bundle for a 510 KB voice made no sense either. So the helper's `withExtraVoices` builds `~/Library/Caches/kokoro-coreml-rocket/` out of **hard links** to the starter's files (the SDK refuses symlinks; hard links cost no disk), adds each hash-checked voice from `extraVoices`, and writes a manifest listing them. The starter's compiled-model cache is reused. A new voice needs an entry in both `extraVoices` and `ReadAloud.Voice`. The pill (`ReadAloudPill`) is the feedback and the way out: loading / download % / reading, plus stop. Mac only, macOS 15+.

**Popup contract.** In `createWebViewWith`, the new `WKWebView` MUST be built with the exact configuration WebKit passes in — never a copy. Everywhere else (⌘T, ⌘-click), new tabs copy the current web view's configuration so private tabs stay private.

**The iOS app compiles the Mac's files; it never copies them.** `iOS/Rocket.xcodeproj` lists fifteen files from `../Sources` one by one in its "Shared" group — the stores, `ContentBlocker`/`PrivacyShield`/`PromoBlocker`, `SuggestionEngine` and `WaypointDetector`/`WaypointPreconnect`, `IncognitoSession`, `NewTabPage`, `SessionStore`, `URLDisplay` (which now also holds `URLResolver` and `htmlEscaped`) and `AddressSuggestions` (the provider plus `AddressCompleter`, split out of `SearchSuggestions.swift` so they carry no AppKit). A shared file must stay Foundation/WebKit-only; `ContentBlocker` wraps its one AppKit-world dependency, the password autofill script, in `#if os(macOS)`. The iOS sources in `iOS/Rocket/` are a file-system-synchronized group, so new files there join the target on their own; a new *shared* file has to be added to the project by hand. Deliberately left on the Mac: forced dark mode, downloads acceleration and VirusTotal scanning, watches and comparisons, the MCP agent server, Tab Activity, Read Aloud, and the password vault — iOS's own AutoFill works in `WKWebView` login fields. Downloads are plain `WKDownload`s into `Documents/Downloads`, which the Files app shows.

On iOS a tab is a `Tab` object (its web view's navigation and UI delegate, so background tabs still record history), and `BrowserViewController` swaps web views in and out of an autoresizing host view — the same fullscreen rule as the Mac. There are two modes, like Safari: every incognito tab shares one `IncognitoSession`, and the switch at the top of the tab overview is the way out — `closePrivateTabs` closes them all at once, and the last detach wipes the store (verified on the simulator: the `WebsiteDataStore/<uuid>` directory is gone the moment the switch flips). "New Tab" opens in the current mode. The chrome is Safari's bottom layout: one glass row of back/forward, a deliberately narrow address bar, and share/bookmarks/⋯, floating over a page that runs to the bottom edge. `applyBottomInset` sets the scroll view's bottom `contentInset` to the overlap, which WebKit also treats as the obscured area, so a page's fixed footer stays above the row. It measures the chrome by centre and bounds, never `frame`, because the scroll-away transform moves the frame. Scrolling down sends the row away and leaves a small site-name pill; scrolling up, reaching the top, or navigating brings it back. Only the reader's drags count, never a page's scripted scroll. ⋯ is a tap-for-menu whose first item folds the row to the address bar and ⋯ (`BottomButtonsCollapsed`, remembered). There is no tabs button: dragging the address bar sideways pages between tabs of the current mode, with the neighbour's live web view parked beside the page and moving with it 1:1, and dragging it up opens the overview. The release decision uses Apple's momentum projection (`0.998` deceleration), not the release point, so a short flick switches. The settle is a `UIViewPropertyAnimator` a new drag can grab mid-flight, and a drag with no tab that way rubber-bands. VoiceOver gets the same moves as custom actions on the field. The upward drag and the overview share one motion, taken frame by frame from a screen recording of Safari. Once the drag starts, the bar vanishes and the page becomes a rounded card over the overview's backdrop (`enterLiftedState`). The card keeps the screen's aspect and shrinks while its bottom edge tracks the finger (`liftPage`). On release, `TabOverviewTransition` flies a snapshot of it into the card's slot, cropping to 3:4 on the way, with a slightly bouncy spring that picks up the finger's speed. Closing retraces that path with the live browser view, masked to the card's crop and grown back to the screen. Only a card's picture hides during the flight, so its title is already there when the page lands; waiting for the spring to settle left the card bare for about 0.3 s. A single tab gets a large centred card, as in Safari. The grid reads only `shownTabs`, its own copy, which changes only together with the grid. It once read the browser's live tab list, and + creates a tab before the overview closes, so the closing animation asked for a card the grid did not have and UIKit aborted the app on every +. Moving between normal and incognito, either with the overview's switch or with New Incognito Tab, passes through black over one second (`UIWindow.fadeThroughBlack`), and the change is made while the screen is black. The start page does not scroll or bounce. `Tab` turns scrolling off on commit, and it recognises the incognito start page's about:blank only straight after opening it, so a popup a site writes into about:blank still scrolls. The status-bar strip takes the page's `themeColor`, falling back to `underPageBackgroundColor`, and flips the status bar text for contrast. The start pages carry a `theme-color` meta for that reason.

WebKit publishes page audio to the lock screen as Now Playing and never withdraws it: a one-second pronunciation clip on Google sat there with no way to dismiss it. Rocket has no background-audio mode, so nothing plays once it is backgrounded anyway, which is why `sceneDidEnterBackground` pauses and then suspends every tab's media (`setMediaSuspended`) and `sceneWillEnterForeground` lifts the suspension. Pausing first means lifting it resumes nothing on its own. Suspension is the public lever that makes a session ineligible for Now Playing; whether the lock-screen entry actually clears is confirmed by hand on a device, since no harness can read the lock screen. Session restore is unconditional on iOS, unlike the Mac's `RestoreSession ?? false`: iOS ends backgrounded apps by itself, and losing every tab to that reads as a crash rather than a launch choice. `sceneDidEnterBackground` is the last guaranteed moment to write, and it refuses to flush while no tab exists yet, because that means the saved session has not been restored and writing would erase it.

The icon is still drawn in code: a "Render App Icon" build phase compiles `Tools/` for the Mac and runs `MakeIcon --ios`, which writes a full-bleed 1024 px `AppIcon.png` into the asset catalog (gitignored). That phase clears `SDKROOT`, because Xcode points it at the iOS SDK, and needs `ENABLE_USER_SCRIPT_SANDBOXING = NO`. Signing: team `HWWPT38672`'s wildcard team profile covers `com.kushmodi.rocket.ios`. Its `application-identifier` begins `E62E62HRTH.`, which is the team's legacy App ID prefix, not another team — `codesign -d -vv` shows `TeamIdentifier=HWWPT38672`.

## Gotchas

- `WKWebsiteDataStore.fetchAllDataStoreIdentifiers` SEGFAULTS if it is the process's first WebKit call (its completion dispatches to a WebKit RunLoop that only other WebKit entry points initialize). `IncognitoSession.purgeLeftoverStores` touches `WKWebsiteDataStore.default()` first for exactly this reason — keep that line, and warm WebKit the same way before any early data-store API call.
- `PrivacyShield` scripts are injected into ALL windows while `FingerprintProtection` is on (incognito: always, regardless of the toggle) — the injection decision lives in `ContentBlocker.apply`. Canvas/audio farbling noise is seeded per app launch (`sessionSeed`) XOR per site origin: deterministic within a session so repeated reads agree, different across launches so the hash can't track. Keep that determinism — pure random noise per read is detectable and can break sites.
- Never install by `cp -R build/Rocket.app /Applications/` over an existing copy. cp merges the new files into the old bundle in place, and macOS keeps that path's previous code signature cached — the result passes `codesign --verify` on disk but the kernel SIGKILLs it at launch with "Code Signature Invalid" (termination namespace CODESIGNING, "Taskgated Invalid Signature"). `./build.sh --install` does it correctly: `rm -rf` the destination, `ditto`, then re-sign. Re-signing an already-broken copy in place (`codesign --force --sign - /Applications/Rocket.app`) is the recovery.
- Two copies of Rocket with the same bundle id (`/Applications/Rocket.app` plus `build/Rocket.app`) confuse Launch Services enough that System Settings drops Rocket from its "Default web browser" list. `AppDelegate.setAsDefaultBrowser` bypasses that by calling `NSWorkspace.setDefaultApplication(at:toOpenURLsWithScheme:)` for https then http; `isDefaultBrowser` compares bundle ids (not paths) because Launch Services stores the handler by id. Setting a `build/` copy as default is a trap — `build.sh` `rm -rf`s that bundle every build — hence the warning alert for non-`/Applications` copies.
- `nextNavigationIsUserInitiated` exists so a typed URL or a bookmark is not misfiled as a redirect: `load(_:)` sets it, and `decidePolicyFor` consumes it when classifying a `.other` navigation. Break this and the waypoint detector starts excluding sites you actually visit.
- The web view is hosted by **autoresizing inside a plain host view**; only the host is
  pinned with constraints. Never give the web view itself
  `translatesAutoresizingMaskIntoConstraints = false`. Element fullscreen (a player's ⛶
  button) makes WebKit re-parent the web view into its own `WebCoreFullScreenWindow` and
  size it with `setFrame:` alone; a constraint-pinned view has no constraints there, so
  the first Auto Layout pass in that window solves it to `(0, 0, 0, 0)`. Traced on this
  machine: the pass runs from the `makeKeyAndOrderFront:` inside WebKit's own enter path,
  and it only fires once that window has a layout engine — a fresh window has none, so
  the *first* fullscreen worked and the *second* showed a blank page (reported as "the
  video goes black the second time", on skipcut.com's YouTube embed). WebKit saves and
  restores the *host's* constraints across the trip (`_saveConstraintsOf:` skips
  autoresizing ones), which is why the constraints must live on the host and not on the
  web view. A whole-app harness that moves the web view into a second window and forces a
  layout pass reproduces both halves (collapse for a pinned view, survival for this one).
- The downloads toolbar item MUST keep its custom `NSButton` view. A plain image `NSToolbarItem` has a nil `view`, and the popover then has nothing to anchor to (this was a real bug — the panel silently never opened).
- The Delete key maps to "go back" in stock WKWebView. It's disabled via the private `backspaceKeyNavigationEnabled` WebKit preference (set through KVC, guarded by `responds(to:)` in `BrowserWindowController.init`). Keep the guard.
- The user agent is set to exactly match Safari (`applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"`); some sites (Google sign-in) break on the default WKWebView agent.
- macOS gives no public API for Apple Passwords / iCloud Keychain autofill in WKWebView — it's Safari-only. Don't chase it; logins persist via the default `WKWebsiteDataStore` instead.
- `NewTabPage.isNewTabURL` distinguishes the internal start page (a `file://` URL) from real pages — it gates history recording, bookmarking, and the URL field showing empty. Check it when adding anything that reacts to the current URL.
- History recording is skipped for incognito windows, non-http(s) schemes, and the navigation right after an error page (`suppressHistoryOnce`).
- Settings are plain `UserDefaults` keys read with `object(forKey:) as? Bool ?? true` so the default is "on": `ShowBookmarksBar`, `BlockAds`, `HideCookieBanners`, `FingerprintProtection`, `SuggestionsEnabled`, `SearchSuggestions`, plus `VTScanPolicy`, `VTUploadUnknownFiles`, `VTKeyFilePath`, plus `SuggestionsExcludedHosts`, `SuggestionsLastTrained`, `Homepage`.
- `RestoreSession`, `AgentAccess` and `ForceDarkMode` are the deliberate exceptions to that convention: they read `?? false`. Restoring tabs changes what launching the app does, agent access changes who can act in the browser, and forced dark mode changes how every website looks — all things to opt into rather than discover. Not typos — don't "fix" them. `AgentPort` and `AgentToken` ride alongside.
- History recording is gated on `SuggestionEngine.shared.isEnabled` (see the `didFinish` guard). Turning off new-tab suggestions therefore stops history collection entirely, which would leave the ⌘Y window mysteriously empty — so its empty state says so and names the setting. Removing that gate would silently start logging for someone who opted out; treat it as a deliberate product decision, not cleanup.
- `DateFormatter.calendar` does not carry the calendar's time zone — the formatter keeps its own and falls back to the system's. That agrees by luck when both are `.current` and diverges the moment a caller passes another calendar, which is exactly what the tests do. `HistoryGrouping.makeFormatter` sets both; do the same anywhere else a calendar is threaded through.
- The data-protection keychain and `SecKeyCreateRandomKey` with `kSecAttrTokenIDSecureEnclave` both return `-34018` ("missing entitlement") under ad-hoc signing, and adding `keychain-access-groups` or `application-identifier` to an ad-hoc signature gets the binary SIGKILLed by AMFI at launch. CryptoKit's `SecureEnclave.P256` is the one enclave API that needs no entitlement, which is why `SecureEnclaveProvider` uses it and stores the opaque key blob inside `passwords.vault` rather than in the keychain. All of this was measured on this machine; don't "fix" it back to the keychain.
- `build.sh` signs with hardened runtime and `Entitlements.plist`, preferring a Developer ID Application certificate for team `HWWPT38672` and falling back to ad-hoc with a loud warning when that certificate is not in the keychain. The difference is not cosmetic: hardened runtime only enforces **library validation** — nothing but Apple-signed or same-team code may load into the process — when a real team backs the signature. Under ad-hoc there is no team, so the injection barrier the vault leans on is not actually there, and anyone can re-sign a modified copy ad-hoc and still call it Rocket. Check which you got with `codesign -d -vv build/Rocket.app`: `Signature=adhoc` / `TeamIdentifier=not set` means the fallback ran. `Entitlements.plist` must hold ONLY the unrestricted device entitlements (camera, audio-input, location) the existing `Info.plist` usage strings need — a restricted entitlement kills an ad-hoc build at launch. Override the identity with `ROCKET_SIGN_ID=…`.
- The ad-hoc fallback signs with an explicit `--requirements '=designated => identifier "com.kushmodi.rocket"'`. Without it an ad-hoc binary's designated requirement is its cdhash, new on every build, and the login keychain — which stores that requirement in the VirusTotal item's access list — asked for the password on every launch after `--install`. With it the keychain knows Rocket by bundle id. The first launch after the change prompts once more (the old list holds only cdhashes); "Always Allow" then covers every later build. A Developer ID signature makes this moot and is the better end state.
- Distribution needs a Developer ID signature with `--timestamp` (automatic when the certificate is present) plus `./build.sh --notarize`, which submits to Apple, staples the ticket into the bundle so Gatekeeper clears it offline, and checks the result with `spctl`. Developer ID signing alone is NOT enough — since macOS 10.15 an un-notarized download is refused with "Apple cannot check it for malicious software". Builds are Apple Silicon only by choice; an Intel Mac cannot run them, which would need a second slice and `lipo`. No secret ships in the bundle: it is `Info.plist`, `PkgInfo`, the binary and the generated `.icns`, and the VirusTotal key lives in the keychain or a file outside it.
- `SiteMatcher` decides registrable domains from the full Public Suffix List, both sections, compiled into `Sources/PublicSuffixList.swift` (regenerate with `Tools/update-public-suffixes.py`; the command is in its header). That is the guard against handing one site's password to another: a hand list was measured against the real one and merged the tenants of thousands of suffixes (`victim.replit.app` with `attacker.replit.app`, `victim.biz.pl` with `attacker.biz.pl`). `SiteMatcher.extraSuffixes` holds shared hosts the list lacks; adding one is always safe. `www.` is never stripped before computing the domain (it made `www.github.io` a claimant for `github.io`), any host whose last label is numeric or hex is an IP address, and `host(from:)` drops a trailing dot. Getting the matcher too *narrow* only hides an account, which is a UX bug, not a security one — when in doubt, be narrow.
- A **generated** password is never treated as one Rocket already has. `filledByRocket` normally means "the vault put this here, so there is nothing new to record", but "Use Strong Password" fills a value that exists nowhere else. Every password-change and reset form is a new-password box with no username box, which made that shortcut match the very account being replaced and drop the new password in silence — the vault kept the dead one. `SavePolicy.decide` therefore takes `generated` (tracked in its own `generatedByRocket` WeakMap in the page script, compared by value so a hand-edited box stops counting), and the offer is held the instant the password is made rather than when the page submits: `capture` depends on the page firing a `submit` or a click inside the form's scope, and for a password nobody has ever seen, one missed event is the only copy. A real submit replaces the held one, adding the username. The generated hold also gets 30 minutes instead of 60 seconds, because the rest of a sign-up form takes longer than a minute. For the same reason the "Use Strong Password" row is not offered where the promise underneath it ("Rocket will offer to save it") cannot be kept: incognito, or "Offer to Save Passwords" off.
- `SavePolicy.decide` offers an **update** only on an exact host match, though it offers **fills** across the registrable domain. That asymmetry is deliberate: filling across a domain is a convenience, while silently rewriting a different host's stored password is how one compromised subdomain overwrites the real site's entry.
- The autofill script ignores any event whose `isTrusted` is false, on EVERY listener — `focusin`, `focusout`, `keydown`, `mousedown`, `input`, `submit` and `click`. DOM events reach listeners in every content world, so a gap in this is a real hole: with `keydown` ungated a page could dispatch ArrowDown + Enter at a focused password field and drive the native panel into filling itself; with `focusin` ungated it could raise the real account panel over a decoy of its own drawing; with `submit` ungated it could forge a save prompt for a password it chose. Rocket's own `setValue` calls `el.focus()`, which the OS marks trusted, so the gate costs nothing.
- Autofill is refused on plain `http`, except loopback (`SiteMatcher.isLoopback`). A warning row was the earlier behaviour and it was not enough — it left a judgement with someone who has no way to make it. Loopback is exempt because there is no network hop to intercept, and local development would otherwise break.
- Auto-submit needs positive evidence the form is a sign-IN, not merely the absence of evidence it is a sign-UP: `record.usernameAnnounced` requires a field that announces itself as a username (`autocomplete`, `type=email`, or a name/id/placeholder that says so). Without it, "Enter your password to delete your account" — one password box, `current-password`, a `Delete account` submit button — classifies as a sign-in, and a deny-list can only ever name the dangers someone thought of. `findSubmitButton` also requires the control to FOLLOW the password field, which is what keeps the "Continue with Google" row above a login form from being clicked.
- The recovery key goes to the clipboard through `PasswordClipboard`, concealed and self-clearing, because it opens the whole vault on any Mac — copying it is closer to exporting the master key than to copying one password.
- `PasswordStore.load()` treats a vault file that exists but cannot be read as `needsRestore`, and `setUp` refuses when the file exists. Both are load-bearing: the earlier version let an unreadable vault look like a fresh install, so the next save wrote an empty vault over it and destroyed every password past any recovery key.
- Vault operations (`mutate`, `setUp`, `restore`, `replaceRecoveryKey`) run one at a time through `PasswordStore.exclusively`: each snapshots the file when it starts and writes a successor, so two in flight lost a save while both reported success. Every write also checks, under `flock` on `passwords.vault.lock`, that the disk still holds the bytes this instance last read or wrote (`diskDigest`); a second Rocket with a stale copy gets `changedElsewhere` and reloads instead of overwriting. Rotating the recovery key re-keys the vault (fresh K and Ki): re-wrapping the old K left the old key plus any backup able to open today's file. A key unlocked across a lock is not cached (`lockGeneration`).
- Every write of `passwords.vault` happens on the main thread, even though the crypto around it runs on `PasswordStore.queue`. `markUsed` writes synchronously from main, so a queue-side write of an older snapshot could land last — reverting an edit, or silently undoing a recovery-key rotation the user was already told was irreversible.
- `PasswordsNeverSaveHosts` is plain `UserDefaults` on purpose: it has to be consulted while the vault is locked, and it reveals less than history already does. Chrome stores the same list unencrypted. The other password settings are `PasswordsAutofill`, `PasswordsOfferToSave` and `PasswordsSubmitAfterFill` (`?? true`) and `PasswordsLockAfter` (`?? 0`, i.e. authenticate every time).
- Auto-submit after a fill picks a control rather than blindly pressing Return: `findSubmitButton` prefers a real submit control, accepts a button whose label reads like signing in, and rejects one that reads like "forgot", "show", "sign up" or "remember". Only then does it fall back to `form.requestSubmit()` and finally to synthetic Return keys, which is all a formless single-page login understands. It never fires on a sign-up form (`record.isSignUp`) or after "Use Strong Password", because those still need the rest of their fields. The 150 ms delay before submitting is load-bearing: a framework needs a tick to process the `input` events before its sign-in button stops being disabled. Verified against real DOM — decoy "Forgot password?", "Show" and "Create account" controls are all correctly passed over, and a "Remember me" checkbox is left alone.
- `VaultSecrets.byID` is keyed by `uuidString`, not by `UUID`: a `[UUID: X]` dictionary encodes as a flat JSON array, which is unreadable and order-dependent.
- The recovery key is Crockford base32 without I, L, O or U, and `RecoveryKey.normalize` maps O→0 and I/L→1, so a key transcribed from paper still decodes. It is also case- and separator-insensitive.
- Anything showing decrypted text listens for `.passwordsDidLock` and clears. Wiping the vault key while a revealed password, its notes and its one-time-code seed are still on screen protects nothing; the manager also clears when Rocket stops being the active app.
- Known and accepted, so nobody re-discovers them as bugs: the vault has no rollback protection (an attacker who can write the file can restore an older authentic one — AES-GCM proves integrity, not freshness); the clipboard's concealed marker is advisory, not enforced by the OS; `isInspectable` is on, which is a deliberate product decision for a personal browser but does expose page DOM, including a filled password, to Web Inspector; and `.userPresence` is used rather than `.biometryCurrentSet` on purpose — the stricter flag would invalidate the vault key whenever a fingerprint is enrolled or removed, destroying the vault for anyone without their recovery key.
- A whole-app harness (`swiftc Sources/*.swift` minus `main.swift`, plus your own
  `main.swift`) is the way to exercise anything that needs a real `BrowserWindowController`
  — but it writes to the **real** `~/Library/Application Support/Rocket/`, because
  `FileManager.urls(for: .applicationSupportDirectory)` ignores `$HOME`. Redirecting HOME
  does nothing. Pass an explicit `fileURL:` to the stores you touch, and set
  `UserDefaults.standard.set(false, forKey: "SuggestionsEnabled")` first, which is the
  gate `didFinish` checks before recording history. Skipping that put two junk visits in
  a real history file.
- Tab hibernation (discard an idle background tab, reload it on focus) was measured and
  abandoned; the numbers are here so nobody builds it twice. An offscreen `WKWebView`
  already costs ~0% CPU — WebKit suspends non-visible views on its own — and its memory
  is not reclaimable through public API: loading `about:blank` over a page holding an
  8M-element JS array left the web process at 71.6 MB, still 71.0 MB after a second
  navigation and eight idle seconds, and releasing the `WKWebView` outright did not end
  the process either. `interactionState` does round-trip a tab perfectly (restoring it
  sets the URL and begins loading synchronously, back/forward list intact) — it just buys
  nothing here. Use Tab Activity to see what a tab actually costs before optimising it.
- All user data lives in `~/Library/Application Support/Rocket/` (`bookmarks.json`, `history.json`, `session.json`, `suggestions.json`, `passwords.vault` and its `passwords.vault.lock`, `watches.json`, `newtab.html`, `compare.html`, `wallpaper-*`). The vault is written atomically at mode 0600. Wallpaper files get a timestamped name on every change for cache busting.
