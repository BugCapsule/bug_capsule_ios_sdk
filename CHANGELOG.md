## 0.6.1

- Save Experience Analytics and recording consent before returning from
  `setConsent`, even while an upload stalls. Prevent delayed startup or a
  previous controller from restoring a withdrawn grant on restart.

- Finish pending queue cleanup before restoring a rapid re-grant after a restart.
  Ignore late frame callbacks after the recording engine is released.

- Skip alerts and unstable transitions during recording. Cover blur and glass
  surfaces and round masks outward at the final image resolution.

## 0.6.0

- Redact card numbers written with supplementary Unicode digits and preserve adjacent text across mixed digit scripts.

- Experience Analytics privacy scrub: a property, label, screen name or route
  value with a long chain of key words before a mark (for example
  `authorization-…-authorization=>` and a run of invisible characters) is now
  scrubbed in linear time at the 1,024-unit cap (up to 26 ms per value
  before). The scrubbed output is unchanged.
- Experience Analytics rows: a tap inside a `UITableView` or `UICollectionView`
  cell now names the row with one template key for every row
  (`…>UITableViewCell[*]`, and a control inside the cell keeps its own path
  below that step), flagged `element.repeated`. The key never holds a row
  position, an index path, a per-row accessibility identifier or text, so
  heatmaps of lists are no longer split by cell reuse. SwiftUI `List` rows that
  UIKit hosts in cells are flagged too and get the same template key: a
  `bugCapsuleElement` name inside a list row is not used as the key, so a
  per-row name (`row-\(id)`) never reaches analytics. Outside lists the name is
  the key, as before. SwiftUI's internal (mangled) class names appear as
  `SwiftUI` in keys, and a key longer than the 200-unit cap keeps the steps
  nearest the element behind a short stable hash of the rest, so controls in
  one row (title, favourite, buy) keep distinct keys.
- Experience Analytics heatmaps on scrolling screens: a tap, double tap or long
  press inside a vertical scroll view (table, collection with a vertical layout,
  scroll view, SwiftUI `ScrollView`) now carries its document position
  (`pos.docY` and `view.scrollY`/`docH`), so the dashboard can place it below
  the first screen. Taps on fixed bars carry none, as before. `ui.scroll`
  reports the scroll view's own height and sends `docH` only for vertical
  scrolls. A rotation or a layout-direction change (including a
  `semanticContentAttribute` override on the screen's root view) shows in the
  next event's layout at once. The new values are numbers only; no text is
  read.
- **New core consent API:** `BugCapsule.setCollectionEnabled(_:)` and
  `BugCapsule.isCollectionEnabled`, plus `BugCapsuleConfig.collectionEnabled`
  (default `true`, so default behavior is unchanged). The switch can be called
  before `start`, and the choice is saved on the device even before the SDK has
  opened its storage. It wins over the config default at every later launch.
  **`setCollectionEnabled(false)` deletes data on the device:** saved and queued
  capsules, crash journals, queued monitoring events and Experience Analytics
  data (including its device id). It also stops capture, monitoring and
  Experience Analytics. `setCollectionEnabled(true)` after that takes effect at
  the next launch.
- Add opt-in Experience Analytics (`BugCapsuleExperience`), off by default and
  inactive until the app calls `start()`, the user grants `analytics` consent
  and the project's remote config enables it. It provides screen visits,
  logical taps, double taps, long presses, swipes, scroll depth, navigation
  (including back/pop), errors linked to monitoring events, traces and
  capsules, app hangs, typed custom events and untrusted outcomes, plus
  forward-only `identify`/`reset`. Taps are observed by a passive gesture
  recognizer on the app's windows, so `BugCapsuleWindow` is not required.
- Add optional masked visual recording (`recordingEnabled`, separate
  `recording` consent, independently sampled). It captures the key window at
  2 fps or less, only when the screen changes. Text, inputs, images, web,
  video and SwiftUI content are painted over before encoding, and the
  keyboard is never captured.
- Experience Analytics privacy:
  - Screen keys, element keys, names, labels and property values follow the
    backend's canonical privacy rules, so iOS, Android and the server store
    the same key for the same screen. Screen names keep their spaces and case
    (`Order Details`, never `Order-Details`), are NFC-normalized and are sent
    decoded, with `routeMode: "native"`. Plain names keep `#` and `?` as text.
  - Secrets are redacted on the device: card numbers in any grouping or
    digit script (Arabic-Indic, Persian, full-width), also behind two
    percent-encodings; password-like tokens; named one-time codes; emails;
    phone numbers; and API keys. They become `:redacted` in keys and
    `[REDACTED]` in property values and labels, always before the length
    cut. An integer property that is a card number becomes `[REDACTED]`.
    Event and outcome names that carry a secret are not sent. Ordinary names
    such as `Cart (3)`, `Wallet: $25.00` or `Step 2: Payment` are kept.
  - A secret-named `name=value` pair (`password=…`, `pin=…`, `sms.code=…`)
    keeps its name and loses its value: `id/password=:redacted` in keys,
    `password=[REDACTED]` in labels and property values. A bare name such as
    `password` is kept, and a value that is already redacted is left as is.
    Secrets are found by position, not spelling: after a secret name (also
    `csrf`, `xsrf`, `refresh`, `access`, `sig`, `signature`, `key`), any
    separator run with a mark (`:`, `=`, `：`, `＝`, `->`, `=>`, quotes,
    spaces, index groups such as `user[password]`, percent-encoded or not)
    redacts the rest of the key segment, or the next value in text.
    Digits glued to a secret name (`pin1234=…`, `otp_1=…`, `token-３=…`)
    do not hide it; names such as `v2=3`, `page2=5` and `id1=7` are kept.
  - In labels and property values, an unquoted secret value ends before the
    next secret pair (`password=x/token="v"` becomes
    `password=[REDACTED]/token="[REDACTED]"`), and a value that ends in a
    mark right before a quoted string takes that string too, so a marker is
    never followed by a quoted secret. App `redactKeys` pairs follow the same
    boundary.
  - An auth scheme word inside a value (`mode=Bearer x`, `x/Basic y`) never
    hides the token after it. Punctuation or a string prefix before a quoted
    secret (`password=("x")`, `{"password": ["x"]}`, `password=r"x"`,
    `password = @"x"`) no longer hides it, also for app `redactKeys`. `|`,
    `+`, `#`, `?`, tab and every invisible format character (also outside
    the BMP) end a value before the next secret pair.
  - A label or property value longer than 1,024 UTF-16 units is sent as
    `[REDACTED]`; screen and element keys are cut to 1,024 units before they
    are normalized (and to 200 after, as before). Normalization is linear:
    an adversarial value costs at most a few milliseconds on the Experience
    queue (it took seconds on long digit/separator runs before).
  - The main thread only captures: tap keys, classes and labels, screen
    names (also from view controller classes) and `track`/`outcome` values
    are copied, cut to 1,025 UTF-16 units and queued. Every rule, the
    normalization and `screenNameMapper` run on the Experience queue, which
    gives each event a 250 ms scrub budget (the thread's CPU time, so a busy
    device does not use it up). Properties that would start
    after the budget is spent are dropped, never sent unscrubbed; a screen or
    element key that runs past it drops the event. A wall-clock backstop of
    1,000 ms per event drops the same way when the thread is starved. Drops
    are counted locally (`ea_props_dropped_budget` in the SDK log).
  - The scrub runs outside the Experience engine's lock. `status`, tap
    capture and screen changes on the main thread read a published snapshot,
    so a slow event no longer blocks them (they waited seconds before). At
    most 512 data events wait on the queue; more are dropped and counted
    (`ea_events_dropped_queue_full`); lifecycle, consent and stop are kept.
  - Free-text, label and key rules no longer backtrack on runs of U+FEFF or
    of adjacent `[REDACTED]` markers (seconds before, linear now). Output is
    unchanged.
  - `Authorization` values, emails and `otp`/`pin`/`cvv`/`code` numbers are
    matched without backtracking over runs of spaces, quotes, dots or
    invisible characters after the name (up to 1.6 s on a 1,024-unit value
    before, a few milliseconds now). Output is unchanged.
  - A separator such as `≠` and its decomposed form (`=` + U+0338) are now
    kept apart, so a pair is redacted the same way whatever came earlier in
    the value.
  - Pair detection no longer backtracks over soft hyphens or `_ . -` runs,
    and element keys no longer rescan long runs of spaces, NBSP or ZWSP: a
    1,024-unit value costs a few milliseconds instead of seconds. Output is
    unchanged.
  - Authorization schemes (`Bearer`, `Basic`, `Token`, `Digest`, `ApiKey`,
    any casing) redact only a token-shaped value (a digit, `+/=_-`, mixed case
    or 20+ characters), so `Token balance` and `Basic Settings` are kept;
    after an `Authorization` name in any spelling the value is redacted.
  - A card written in one digit script glued to digits of another is found,
    also when its groups are separated by HTML or JS whitespace escapes
    (`&nbsp;`, `&#32;`, `\u0020`, …).
  - Invisible format characters (RLM, LRM, ZWSP, WJ, ALM, BOM) around a
    separator no longer hide a value; encoded separators (`&#61;`, `&colon;`,
    `\u003d`, …), `name:/value` and values behind three percent-encodings are
    caught too.
  - When an app rule redacts a pair the shared rules did not, the whole value
    (a quoted value with its quotes) is redacted; a marker is never followed
    by the value it hides.
  - An element label that carries a secret is no longer sent (the server
    drops it); other labels are cut at 40 characters without splitting a
    marker.
  - App `redactKeys` and `redactPatterns` apply to Experience labels and
    property values; the built-in device auth-scheme rule does not (the
    shared rule above replaces it there). Crash, capsule and network
    redaction is unchanged.
  - Keys and values are stable when sent again: the length cut never splits
    a `:redacted`, `[REDACTED]` or `:id` marker, element keys are trimmed of
    Unicode spaces, URL-shaped screen keys keep `%23` and `%3F` encoded, and
    only allow-listed HTML tags count as web fallback keys.
  - Withdrawing `analytics` consent also deletes the device id. A withdrawal
    made before `start()` is saved at once and deletes what an earlier run
    queued.
  - `identify` called before the project config is known applies only to
    later events and always emits `identity.identify`.
  - `reset()` called before the project config is known drops every event
    buffered so far (reported in the session's `dropped` count) and rotates
    the device id, so nothing from the previous user reaches the next
    user's session.
- Recordings mask any view that draws its own content: `draw(_:)` overrides,
  bitmap layer contents, text, vector shape paths (`CAShapeLayer`, so text
  drawn as glyph outlines), replicator and emitter layers, and layers with a
  compositing filter. Navigation and tab bars on iOS 26+ no longer turn the
  whole frame gray, and the selected-tab lens is recorded as a masked box
  instead of a black block. Gradients and plain backgrounds stay visible.
- App hangs report the measured hang duration to Experience Analytics (was
  the 2 s detection threshold), measured from when the main run loop last
  ran rather than from the watchdog's next check.
- Experience Analytics uploads honor `Retry-After` given as seconds or as an
  HTTP date, capped at one day.
- `RemoteCaptureConfig.experience` exposes the project's `experience` block.
  When the backend omits it, the cached config is byte-identical to before.

## 0.5.1 — 2026-12-27

- Bound patch receipt diagnostics and repair queued reports from earlier app versions.

## 0.5.0 — 2026-12-18

- Distinguish failure scenarios within a session. Check coverage before sending queued recordings. Older servers continue to receive uploads.

# Changelog

## 0.4.3 — 2026-12-02

- Honor monitoring flush deadlines even when a transport ignores cancellation.
- Add regression coverage for delayed, uncancellable uploads.

## 0.4.2 — 2026-11-29

- Preserve the previous run's crash event and capsule when the SDK closes early.
- Wait for queued crash processing before stopping monitoring; retain pending crash reports and journals if monitoring has already stopped.
- Stabilize crash tests by waiting for queued session work and allowing for gzip size variation.

## 0.4.1 — 2026-11-19

- Stable release of the Ios SDK based on 0.4.1-beta.7.

## 0.4.1-beta.7 — 2026-11-09

- BugCapsulePatch bundles the runtime built from patch engine `84e0431`: a
  launch that changes nothing writes nothing, mutations are refused after an
  uncommitted boot, and a truncated keyring file never blocks launch.
  `runtime-provenance.json` now records that build (it still described the
  November 1 candidate, so `scripts/verify-patch-runtime.py` failed).
- A root-verified keyring delivered with a 503 `channel_invalidated` response
  is applied, so a channel whose only signing key was revoked recovers once a
  new key re-signs it.
- Patch tests for iOS-only APIs are guarded so `swift test` on macOS compiles.
- PatchLab (internal lab app, not shipped): smoke-checked health, configurable
  base build for upgrade runs, opt-in local monitoring with the patch binding
  and an opt-in one-shot crash, used for simulator crash-to-rollback acceptance.

## 0.4.1-beta.6 — 2026-11-03

- Add Verdict v2 evaluation and positive replay evidence.
- Redact all BugCapsule credential formats and omit network bodies in production by default.
- Apply app storage policy on restore; remote settings can only narrow local collection policy.
- Refuse credentials over plain HTTP.

## 0.4.1-beta.5

- Expose the optional iOS `BugCapsulePatch` product directly from the canonical
  repository-root SwiftPM package alongside core and XCTest helpers.
- Bundle the pinned iOS device/simulator runtime with complete SHA256 inventory;
  source release archives now retain the patch package and binaries.
- Preserve macOS core builds while keeping patch APIs iOS-only.


- Capsules with screenshots are no longer rejected: `capturedAtT` now moves
  with the event time when a capsule is rebased to its anchor. With a first
  frame over 1 s the backend answered `invalid_capsule` and dropped the whole
  capsule.
- Release-health sessions report `patchBaseBuildId` and `patchSetDigest`, so
  patch rollouts can be judged from real sessions. A session recovered on the
  next launch reports the patch it ran, not the current one.
- URLSession interception: a followed redirect could end the request on the
  3xx response when that response reached the loading system before the app's
  answer. The 3xx now waits for the answer, in capture and in replay. A
  refused redirect delivers its 3xx after 1 second, as a refusal can't be
  detected sooner; followed redirects don't wait.
- Native adapters: no `native.event` is recorded after its subscription was
  cancelled or ended. A cancel during an event could put the event after
  `native.cancel` in the capsule.
- Emergency recovery: guard decisions are recorded into capsules and replayed
  (emergency-client-v1 §7.8). A decision that changes writes an
  `emergency.decision` event through the usual capture path; subjects are
  written only as a hash, and at most 256 feature and subject pairs are
  tracked. Decisions made before recording starts are written when it starts,
  and every periodic checkpoint is followed by one event per tracked decision.
  `manifest.capabilities["emergency.decisions"]` is `supported`, or `partial`
  past the limit or when the capture rules drop a decision or change its `key`,
  `subject` or `action` (such a decision isn't kept). During replay `evaluate` returns
  the recorded decision with source `.replay` and no policy object, instead of
  always `ALLOW`; a feature the capsule has no decision for is still allowed.
  Idle compression ignores these events. `BugCapsule.emergency.updates` does
  nothing during a replay: no provider call, no App Store lookup, no status;
  `checkAvailability` reports no update available and `presentUpdate` returns
  `.notAvailable`. Passes the shared vectors in
  `spec-fixtures/emergency-v1/replay-decisions.json`.
- Emergency recovery: App Store update adapter and runtime reports
  (emergency-client-v1 §7.6, §7.7). `EmergencyConfiguration.updateProvider`
  takes an `EmergencyUpdateProvider`; `AppStoreUpdateProvider` checks the
  listed version with the public iTunes lookup API (bundle id and device
  storefront, overridable) against a `REQUIRE_UPDATE` decision's required
  version, and shows the App Store page (`SKStoreProductViewController`, or
  the store URL). `BugCapsule.emergency.updates` offers
  `checkAvailability(requiredVersion:)` / `checkAvailability(for:)`,
  `presentUpdate(from:)`, `markDeclined()` and `status`; failures are typed
  `EmergencyUpdateError`s and never count as available. The adapter's state
  is sent as `RUNTIME` receipts (on change, never the same object twice in a
  row, at most one per 60 s, latest wins; not in replay), and `APPLIED` /
  `FAILED` receipts carry it. Nothing is ever installed or downloaded.
  Objective-C: `BCAppStoreUpdateProvider`, `BCEmergencyConfiguration.updateProvider`,
  `BCEmergency.updates` (`BCEmergencyUpdates`).
- Emergency recovery (feature guards): `BugCapsule.emergency` fetches the
  project's signed emergency policies, verifies them (ECDSA P-256 against the
  `bcek.v1` trust anchor compiled into the app), caches them and answers
  `evaluate(featureKey:subject:)` / `isFeatureAllowed(_:)` synchronously:
  `ALLOW`, `BLOCK`, `READ_ONLY`, `REQUIRE_UPDATE`, `SHOW_MAINTENANCE`,
  `DISABLE_FEATURE` or `USE_SAFE_FALLBACK`, with the operator's message.
  Per-key failure modes (`failOpen` default, `failClosed`,
  `useLastValidPolicy`) apply when no usable document exists. Refreshes every
  60 s in the foreground and on resume, backs off on failures, stops on a
  refused credential, sends apply/reject receipts, and works without
  `BugCapsule.start` or with capture disabled. `changes`, `observe(_:)` and
  `status` report state; an Objective-C surface (`BCEmergency`) is included.
  Policies carry no code. Implements emergency-client-v1
  (`docs/emergency-client-v1.md`) and passes its shared vectors
  (`spec-fixtures/emergency-v1`).
- URLSession (security): the app's session delegate works for instrumented
  sessions. Authentication challenges (certificate pinning, mTLS client
  certificates, HTTP auth) were answered with default handling below the
  SDK and never reached the delegate; they are now forwarded to the app's
  session. Redirects were followed below the SDK without asking the
  delegate or applying its redirect policy; the app's session now decides
  and a followed redirect is re-issued through it. Capture records each
  redirect hop as its own exchange (the 3xx without its body, then the
  target) and replay serves recorded redirects as redirects. Capsules
  recorded before replay as before.
- URLSession (security): every instrumented configuration gets its own
  downstream session, built from a copy of that configuration. Requests
  were re-issued with the configuration passed to `instrument(_:)` last,
  so one session's `httpAdditionalHeaders` (e.g. `Authorization`) went out
  on another session's requests, an ephemeral session's cookies were stored
  in `HTTPCookieStorage.shared`, and the original session's cache policy,
  TLS, proxy and timeout settings were not applied. `URLSession.shared`
  (`instrumentSharedSession()`) uses `URLSessionConfiguration.default`.
  `instrument(_:)` now inserts a `BugCapsuleURLProtocol` subclass created
  for that configuration, so `protocolClasses.first` is no longer
  `BugCapsuleURLProtocol.self` itself; custom protocol classes of one
  configuration no longer run for another's requests.
- URLSession: a response is always delivered to the request that made it.
  Requests on two instrumented sessions in flight at the same time could
  get each other's response, and one of them then never completed.

## 0.4.1-beta.4 — 2026-10-28

- Apply the project's `maxInteractionPayloadBytes` capture setting to every interaction adapter (`RemoteCaptureConfig.maxInteractionPayloadBytes`).
- Crash capsules keep at most 98 app labels, so the two crash labels fit and an app with 99 or more labels no longer loses its crash capsule to validation.

## 0.4.1-beta.3 — 2026-10-27

- Read capsule spec v2 (interaction dependencies) as well as v1; write v2
  only for capsules that recorded a WebSocket or a native adapter.
- Add WebSocket capture and offline replay through `BugCapsuleWebSocket` and
  `BugCapsuleWebSockets`.
- Add the native adapter API (`BugCapsuleNativeAdapter`,
  `BugCapsuleNativeBridge`), an example location adapter and
  `BugCapsuleAdapterConformance` for testing adapters offline.
- Verdicts report interaction reason codes; replay refuses capsules whose
  dependencies this app can't serve (`dependency.unsupported`).
- The project's capture settings can switch off a single adapter.
- Crash reporting:
  - Sessions recovered on the next launch (`crashed`, `abnormal`, `exited`)
    and native crash events keep the release and environment of the run
    that ended, also after an app update. Session files from older versions
    fall back to the current release.
  - Native crash reports (signals and Mach exceptions) include every thread
    as `event.threads`, not only the crashing one: crashed thread first, then
    main; at most 100 threads, 250 frames for the crashed one, 40 for the
    others, 1,500 in all and 448 KiB of JSON. App hang events attach every
    thread too (main, the hung one, first).
  - On arm64, a crash in a leaf function now includes its caller (the link
    register) as the first caller frame.
  - MetricKit (iOS 14+): crash diagnostics become `fatal` events (mechanism
    `metrickit`), hang diagnostics `app_hang` errors, both with
    `data.source: "metrickit"`. One BugCapsule already reported (a crash
    report or a watchdog hang of the same process, or within 60 s) is not
    sent again. `enableMetricKit: false` turns it off.
  - A crash report, the recovered session and MetricKit events are written
    to the outbox before the report is deleted, so a crash right after
    launch doesn't lose them.
  - Add `BugCapsuleCrashBridge`, for SDKs that embed BugCapsule for iOS
    (the Flutter SDK): crash handlers, hang watchdog and MetricKit without
    the SDK's sessions or uploads. Same shape as Android's `CrashBridge`
    (`install`, `updateScope(json:)`, `takePendingEvents(timeoutMs:)`,
    `setListener`, `lastRunCrashed`, `nativeCrashHandlerInstalled`).
- Crash capsules (crash-capsules.md): a native crash is now replayable.
  - While a session records, a crash journal mirrors the flight recorder
    to `Application Support/bugcapsule/journal/<pid>/` (header, launch and
    newest periodic checkpoint, one events file per checkpoint), written by
    a background queue at least every 250 ms and at once on a checkpoint, a
    failure and going to the background; at most `2 × maxCapsuleBytes`;
    protected until first unlock. The synchronous NSException capsule
    deletes it; a session that doesn't record keeps none.
  - On the next launch, a signal or Mach crash report of a process that
    kept a journal becomes a capsule (failure kind `crash`, signature
    `crash:<type>`, e.g. `crash:SIGSEGV`, `crash:EXC_BAD_ACCESS`), built off
    the main thread and queued before its `fatal` event, which carries its
    `capsuleId`. The capsule is spec v2, `partial` (`crash.native` gap), with
    `labels.source: "crash_journal"`, `labels["crash.mechanism"]` and
    `stats.journalGapMs`. Crash capsules don't count against
    `maxCapsulesPerSession`.
  - MetricKit: the journal of a process that died in the foreground without
    a crash report is kept up to 7 days; a MetricKit crash diagnostic of
    that process (iOS 17+ `pid`) gets its capsule when it arrives. A
    watchdog kill (`0x8badf00d`) is type `ApplicationNotResponding`.
  - Unclaimed journals are deleted on the next launch, any journal after
    7 days, all of them by the kill switch.
  - Crash reports now carry the crash time in milliseconds (`timems`).
  - Replay: `BugCapsuleXCTest` (which now depends on `BugCapsule`) judges
    a crash capsule's attempt from the simulator's crash report when the
    app dies: `reproduced` for the same signal / Mach exception / uncaught
    NSException (`failure.different_frame` when the in-app frame differs),
    `inconclusive` with `failure.different` for another type. In the app,
    an `ApplicationNotResponding` capsule is reproduced when the main thread
    is blocked past 2 s. New `ReplayOutcome.inconclusive` and
    `ReplayReport.reasonCodes`.
  - Reading: failure kind `crash` (with `failure.crash`) is valid in spec v2
    documents, and `stats.journalGapMs`.

## 0.4.1-beta.2 — 2026-10-25

- Add single SDK token setup and connection status diagnostics.
- Report missing replay instrumentation and stop uploads when credentials are rejected.
- Update developer setup and integration documentation.
