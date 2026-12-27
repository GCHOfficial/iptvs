# CLAUDE.md

Guidance for working in this repository. Keep it accurate — update it when the architecture
changes. This file is the compact, always-loaded layer: the map, the invariants, the rules.
Deep detail (mechanisms, rationale, failure history) lives in `docs/*.md` — **read the relevant
doc before working in its area**, and update doc + this file together when behavior changes:

- [docs/implementation-plan.md](docs/implementation-plan.md) — temporary audit-remediation ledger; update its checklist, evidence, decisions, and progress entry in every related PR.
- [docs/validation-baseline.md](docs/validation-baseline.md) — reproducible large-ingestion workloads, public schema history, performance evidence, and native-device validation matrix.
- [docs/android-signing.md](docs/android-signing.md) — signing-compromise evidence, package-identity recovery decision, protected release-key setup, and APK certificate gates.
- [docs/store-publishing.md](docs/store-publishing.md) — Android/Play and Windows/Microsoft Store identities, signing roles, packaging, channel-specific updater ownership, and the per-release submission procedure. Scoped to what a *future* release needs; the completed one-time launch checklists and certification evidence were moved to a gitignored `docs/private/` record.
- [docs/ios.md](docs/ios.md) — **player implemented, nothing shipped to users yet.** The iOS scope: why the App Store is deliberately skipped, AltStore Classic sideloading (worldwide, $0, 7-day expiry) and its source manifest, and the player — a **single full-hybrid release** (no staged mpv-only tier): a presented `IptvsPlayerViewController` owning an `AVPlayerLayer` (default engine, real HDR/PiP/AirPlay) with libmpv via `media_kit` as the fallback for containers AVFoundation refuses (always SDR on iOS). Compiles, `swift test`, and simulator builds are green; on-device validation (real HDR, real provider headers) is still outstanding. The audio-session blocker is resolved via a git-pin to media_kit's unreleased `iosManageAudioSession` (upstream cadence has stalled — assume a git-pin, not a release, is the long-term posture). AltStore PAL and tvOS are out of scope, with the PAL rejection recorded as a revisitable decision.
- [docs/sources.md](docs/sources.md) — the provider layer's intricate corners: Stalker adult ("censored") genres that `get_all_channels` omits, multiple EPG guides per source (the claim rules that decide which guide serves a channel, and why a row union would be wrong), how each provider obtains a subscription expiry (Stalker's authorize-before-asking ordering, field/format coverage, the far-future sentinel and its phone-number trap, the shape-only diagnostics), the device-local expiry cache and its staleness rules, and the M3U→Xtream upgrade — where it runs, why cloud-managed sources are skipped, and why the web panel suggests while only the app can prove; and playlists imported from a file (own copy, device-only, the two ways in).
- [docs/tv-navigation.md](docs/tv-navigation.md) — the D-pad/focus system: selection models, the Back ladder, `TvTextField`/`FocusableCard` internals, the EPG grid cursor.
- [docs/player.md](docs/player.md) — the playback stack: Android dual-engine + HDR, Windows native surface, iOS native surface (implemented, on-device validation pending), the shared-engine preview handoff, auto-reconnect, PiP.
- [docs/cloud-sync.md](docs/cloud-sync.md) — the Supabase panel, pairing, the RLS security model, cloud + device-side profiles.
- [docs/updates.md](docs/updates.md) — the self-update pipeline: release changelog, per-platform install, update-dialog focus behavior.

**Upkeep rule:** documentation updates land **in the same commit/PR** as the change that
invalidates them. If a change alters behavior described in a detail doc, update that doc; if it
alters a rule or invariant summarized here, update this file too. Subagents are instructed to
flag doc impact in their reports — the orchestrator owns making the updates happen before the
work is considered done.

## What this is

`iptvs` is a cross-platform Flutter IPTV player (Windows, Linux AppImage, Android incl. Android TV, plus the
usual Flutter targets). It connects to user-configured IPTV providers, caches their
channel/VOD/EPG data locally, enriches movie/series metadata from public APIs, and plays streams
with libmpv (via `media_kit`) so it handles HEVC / AC-3 / MPEG-TS that an HTML video element
can't. There is no backend for playback — the app talks directly to user-supplied provider panels
and public metadata APIs. The one *optional* backend is a Supabase-backed cloud source panel
(docs/cloud-sync.md); it's off unless built with Supabase config and never touches playback.

## Commands

```bash
flutter analyze        # must be clean before committing
flutter test           # unit tests live under test/
flutter run -d windows
flutter run -d android --flavor development --dart-define=DISTRIBUTION_CHANNEL=development
```

Lints: `package:flutter_lints`. **Every `import 'package:flutter/material.dart'` carries a `// ignore: deprecated_member_use` on the line above** — Flutter 3.50 deprecates that library for `package:material_ui`, which is a separate *copy*, not a re-export. Switching our imports while media_kit_video (its `MaterialVideoControls`), sentry_flutter, flutter_localizations, qr_flutter and cached_network_image's `octo_image` still use Flutter's copy would split Theme/Material/Localizations ancestors at runtime; it is an interim until they move. A new file importing material needs the same line or `flutter analyze` fails. CI ([`.github/workflows/build.yml`](.github/workflows/build.yml)):
analyze + test + the Lua OSD gate (`luac5.1 -p` and `linux/mpv/overlay_layout_test.lua` — the only
thing that executes the Linux native overlay outside a Wayland+HDR session) + the panel's
`npm test` (`pages.yml` is deploy-only and post-merge, so this job is the panel suite's only
pull-request gate), then Windows and a universal Android APK — whose job also runs the Kotlin
unit tests (`:app:testDevelopmentDebugUnitTest`; nothing else compiles `android/app/src/test`). The Windows libmpv DLL is fetched at
configure time by `windows/CMakeLists.txt`; the Android libdovi AAR comes from **Git LFS**
(`android/app/libs/libmpv-dovi.aar`), so a clone needs LFS to build Android. The Windows runner
compiles `/utf-8` (non-ASCII literals trip C4066 under `/WX`). A fixed public debug keystore is
committed for non-distributable debug builds. Release builds fail closed unless protected signing
environment variables are present, and the release workflow verifies the resulting certificate.
PR CI also runs one release build signed with that public debug key — solely so release lint
(`lintVital*`, which debug builds skip; it broke v0.1.44) gates PRs; the APK is deleted, never uploaded;
see `docs/android-signing.md` before touching package identity or signing.
A **separate, non-required** workflow ([`android-tv-emulator.yml`](.github/workflows/android-tv-emulator.yml))
drives the TV-only Android flows on KVM-accelerated emulators (`tool/android_tv_emulator_check.sh`
over `adb`: D-pad first run → DemoSource → preview → shared-engine fullscreen → Back ladder →
"Go to live" → zap), on PRs touching `android/**`/`lib/player/**`/`lib/screens/**`, plus dispatch
and a weekly cron — **there is no x86_64 Android TV image below API 36**, so API 28 (the
SurfaceTexture-finalizer level) runs on `google_apis;x86_64` with a TV screen profile and API 36 on
the real `android-tv` image, plus a third leg re-running API 36 under the debug-only
`--force-skia-gl` override so the non-default renderer is driven end to end; an emulator validates
input/lifecycle, never decoders, HDR or
passthrough (docs/validation-baseline.md "Android TV emulator CI"). A fourth leg
(`build-apk-livecut` + `drive-live-cut`) bakes in `--dart-define=IPTVS_LIVE_CUT_URL=…` to turn on
two otherwise-nonexistent `DemoSource` channels and drives them against the synthetic
burst/hold/close provider `tool/live_cut_server.py`, asserting the Android stitched-handover live
splice end to end (same doc, same heading).
Direct in-app updates fail closed unless an Ed25519-signed release manifest authenticates the
exact platform filename, size, and SHA-256; GitHub-direct Linux updates replace a writable
running AppImage via a detached helper. See `docs/updates.md` before changing release assets.
The Linux AppImage does **not** bundle mpv (CI installs `mpv`/`libmpv-dev` only for the embedded
fallback build/link) — native Linux playback runtime-discovers and version-gates the host's mpv
(>= 0.40 required); see `docs/player.md`.
Only the three **release** workflows pass `--dart-define=SENTRY_DSN=${{ vars.SENTRY_DSN }}`;
`build.yml` passes none, on any build, so CI's deliberate crashes never reach the shared quota.
**One exception, and it is dispatch-only:** [`crash-test-apk.yml`](.github/workflows/crash-test-apk.yml)
builds a debug-signed `--release` **development**-flavor APK with the DSN *and*
`--dart-define=IPTVS_CRASH_TEST=true`, which forces the Sentry `environment` to `crashtest` so
those manufactured events are filterable and never mix with real ones. It runs on
`workflow_dispatch` alone, uploads a 7-day artifact that is never published, and changes **no**
other gate — consent switch, crash-loop guard and `CrashBudget` all still apply, because the
budget is part of what the test proves. It exists because nothing else can prove the pipeline:
CI may not carry a DSN, a unit test cannot start the SDK, and the NDK/tombstone handlers only
exist on a real device. See `docs/updates.md` "The crash-test APK".
A **second dispatch-only one**, [`renderer-test-apk.yml`](.github/workflows/renderer-test-apk.yml),
builds the same kind of not-for-distribution development APK with the DSN and **Impeller off**
(`IPTVS_DISABLE_IMPELLER=true` → `io.flutter.embedding.android.EnableImpeller=false`, i.e. Skia
OpenGL; every other build carries an inert `.unset` key). It has no crash actions and verifies the
opt-out in the built APK. It exists for the TCL/RTD2875P heap-corruption diagnosis
(docs/validation-baseline.md); never ship the opt-out in a release.
`sentry_flutter` builds sentry-native (Breakpad) from source at CMake configure time on
Windows/Linux, which is why the Linux jobs install `libcurl4-openssl-dev`; its Darwin half is
**SwiftPM-only**, which works because `ios/Runner.xcodeproj` already carries the
`FlutterGeneratedPluginSwiftPackage` reference. See `docs/updates.md`.

## Orchestration workflow

The lead session (Opus 5) is the **orchestrator**: plan, decompose, synthesize — and keep its own
context lean by delegating rather than doing mechanical work itself.

- **Reasoning-heavy phases** (architecture, debugging complex issues, algorithm design — in this
  repo: focus/D-pad logic, the player stack, `LibraryRepository` merge paths, migrations, RLS)
  → **deep-reasoner** (Opus 5, `.claude/agents/deep-reasoner.md`).
- **Mechanical work** (boilerplate, tests following existing patterns, formatting, simple edits)
  → **fast-worker** (Sonnet 5, `.claude/agents/fast-worker.md`).
- **Registration:** discovery happens at session startup, reads `.claude/agents/*.md` at
  **project level**, and **fails silently on malformed YAML frontmatter**. No `~/.claude/agents/`
  symlinks are needed — that older advice was wrong, and the directory does not exist on the
  current machine while project-level discovery works fine. The classic failure is an unquoted
  `description:` whose text contains a `": "` (e.g. "In this repo: writing tests") — YAML rejects
  the plain scalar and the agent vanishes with no error, which is exactly how `fast-worker` went
  missing. **Always quote `description:`.** Fixing a definition re-registers the agent *mid-session*
  (observed), so a restart is not required — but the fixed agent only becomes callable once that
  re-registration lands. **Fallback** while a named type still isn't registered ("agent type not
  found"): spawn
  `general-purpose` with the matching `model`
  override and make the agent's first instruction "read `.claude/agents/<name>.md` and adopt it
  as your operating rules" — keep the definition file the single source of truth instead of
  paraphrasing it into the prompt.
- **High-stakes decisions**: one deep-reasoner pass that must develop **≥2 competing designs and
  argue the winner**; the orchestrator adjudicates. Reserve a true second, independently framed
  run for hard-to-reverse decisions (schema migrations, RLS changes).
- **Plan waves by file overlap.** Agents whose edits can't collide run in parallel in the same
  tree; every implementing agent's prompt carries an explicit file-ownership list ("you own X;
  don't touch Y"). Clusters that share files run in sequence — or run the shared-file cluster as
  a **read-only diagnose/design pass** in the first wave (no file footprint, so it parallelizes
  freely) and implement from its report in the next.
- **Handoffs between waves**: pass the design report verbatim, plus two caveats — line numbers
  may be stale (match by function name), and the tree contains uncommitted work from other
  agents (build on top; never revert unexpected diffs).
- If an agent dies mid-task (rate limit, crash), **resume it via SendMessage** — its context
  (spec, files already read) survives; a fresh spawn re-pays the whole cold start. Stagger heavy
  Opus agents that don't strictly need to run concurrently — parallel Opus waves can hit
  session usage limits.
- When delegating work in an area covered by a `docs/*.md` detail doc, tell the agent to read
  that doc first — agents get this file automatically, but not the detail docs.

## Architecture

Layered, provider-agnostic. The golden rule: **the UI and cache never know which kind of provider
they're talking to** — everything goes through the `Source` interface.

```
screens/  ──▶  LibraryRepository  ──▶  Source (Stalker | Xtream | M3U | Demo)
                      │                        │
                      ▼                        ▼
                 AppDatabase (SQLite)    MetadataProvider (TMDB | TVDB | MDBList)
```

- **`lib/sources/source.dart`** — the core domain models (`Channel`, `MediaItem`, `Category`,
  `Programme`, `StreamInfo`, `ContentKind`) and the `Source` interface. To add a provider you
  implement this one interface and change nothing else. Read the doc comments here first.
- **`lib/sources/*_source.dart`** — provider implementations: `stalker_source.dart` (MAG portal,
  the largest/most intricate), `xtream_source.dart`, `m3u_source.dart`, `demo_source.dart` (used
  by tests). `Source.subscriptionExpiry()` feeds the sources screen's expiry badge as an explicit
  dated/unlimited/unknown value (never collapse unlimited into unknown); shared parsing lives in
  `expiry.dart` — **read [docs/sources.md](docs/sources.md) before touching expiry or the
  M3U→Xtream upgrade.** Stalker also backfills adult ("censored") genres that
  `get_all_channels` omits, via per-genre `get_ordered_list` (docs/sources.md). The **portal
  watchdog (keep-alive)** was a falsifiable hypothesis test in 0.1.80 and is **removed** — the next
  export showed the provider closing the body at ~6 s behind a 21 s buffer (not a ~30 s session
  timeout at all) and every `get_events` answering with a null `js`, which `_looksTokenInvalid`
  read as a bad token, so each poll re-handshook mid-playback. Don't re-propose it without reading
  docs/sources.md "The portal watchdog (keep-alive) — tried in 0.1.80 and removed"; the latency it
  was really chasing is answered by the Android pre-resolved reconnect (docs/player.md).
  Invariants: Stalker **authorizes before asking** (`connect()`, i.e.
  handshake **+ `get_profile`**, before `account_info` — `_call` only guarantees the handshake, and
  the sources screen builds a fresh source per card, which is why the badge read unknown on every
  portal). A far-future sentinel is **unlimited**, but only when written as a date — a bare number
  that far out is a phone number, not a lifetime. An unknown answer logs the payload as key *names*
  plus `expiryValueShape` masks, never values (`phone`/`fname`/`ls` are customer PII). Answers are
  cached device-side (`data/expiry_cache.dart`) — **never in `SourceConfig.settings`**, which rides
  the source row into the cloud; serving from cache is logged and saving a source forces a
  re-check, because a cache that can hide a diagnostic has to say when it is doing so.
  An M3U source that is really an Xtream `get.php` panel is **upgraded** (`upgradeM3uToXtream`):
  fails closed on anything but a real `player_api.php` authentication, keeps the same source id,
  runs on edit-save, at load time (`HomeShell`, background, never on the boot path), and from
  `source_settings_screen`'s tile. **Load time skips cloud-managed sources** — a pull would revert
  them. The web panel detects the same shape but only ever *suggests*: a browser cannot verify a
  provider (mixed content, then CORS, then an unreadable opaque response), so the panel asks and
  the app proves.
  An M3U source can instead be a **file the user imported** (`SourceConfig.localPlaylistId`,
  `data/local_playlist_store.dart`): the app keeps its own copy under an opaque id, `playlistUrl` is
  absent, and it is **never pushed to the cloud nor recorded as managed** (`pushableSources`).
  Replacing the file must call `AppDatabase.invalidateChannels`, since the channel cache has no age
  check. Android picks with `PlaylistPicker.kt`; don't swap in `file_selector_android`, which loads
  the whole file into the Java heap. Televisions without a file dialog use the LAN upload page
  (`data/playlist_upload_server.dart`). See docs/sources.md "Playlists imported from a file".
- **`lib/data/library_repository.dart`** — orchestration between a `Source` and the cache: serves
  from SQLite when fresh, refreshes EPG on its own schedule, handles paging (`loadMore*`), runs
  metadata enrichment. The most logic-dense file; treat its cache/refresh/merge paths carefully.
  EPG contract: a normally completed empty `Source.epg` result is **success** and atomically
  replaces the cache (clears stale rows, advances `epg_synced_at`); a thrown error retains the
  last good guide with the un-advanced timestamp as the failure record. `replaceEpgStream` is
  the streamed counterpart (large XMLTV guides via the optional `BatchedEpgSource` capability):
  same one-transaction, success-empty semantics, and a cancelled feed must end in a thrown
  `LoadCancelledException` — never a quiet stream close — so the transaction rolls back instead
  of committing a half-fed guide.
  **`load` returns as soon as the channels are ready and refreshes the guide behind them** — and
  the two things that make that safe are load-bearing, not incidental. `ProgrammeSpool`
  (`data/programme_spool.dart`) drains the merged guide to a temp file *before* the transaction
  opens, because `replaceEpgStream` otherwise held its write transaction across each guide's
  **download**, on the single sqflite connection the whole app shares — which serialises reads
  too, and has no upper bound when a guide server stalls. `AppDatabase.epgIngest`
  (`data/epg_ingest.dart`) keeps one refresh at a time app-wide and *waits for* a superseded one
  to stop, not merely cancels it — and `close()` must `await epgIngest.shutdown()`, because an
  ingest mid-transaction doesn't stop when the connection closes; skipping the wait just moves it
  into `_db.close()`, which has no cancellation and logs nothing (a widget test hung there for its
  full ten-minute timeout). A replaced
  guide is announced on `AppDatabase.epgChanged` **carrying the source id** (a refresh for the
  source the user just left reaches the same stream, and re-reading for it would blank the current
  source's now/next). Staleness is decided in `load` before scheduling, so a load with nothing to
  do leaves `pendingEpgRefresh` null — the live status line reads that to say `· updating guide…`.
  Don't reintroduce an `await` on the refresh, and don't feed a lazy provider stream straight into
  `replaceEpgStream`. Because the guide now lands *after* the list is built, two states are
  surfaced that used to be impossible: `LiveController.expectsEpg` sizes rows tall while a refresh
  runs on a source whose `capabilitiesOf(...).epg` is `supported` (an `unknown` source waits and
  sees, so it isn't sized tall for a guide that never comes), and `epgUnavailable` —
  `lastEpgRefreshFailed` **and** an empty guide — reads `· guide unavailable`, since a failure
  behind a *cached* guide is the retain policy working. See [docs/sources.md](docs/sources.md). Don't reintroduce an `isNotEmpty` guard before `replaceEpg`/
  `replaceEpgStream`, and don't write the `sources` row with `INSERT OR REPLACE` (it destroys
  columns the writer doesn't own — see `replaceLibrary`).
- **`lib/data/app_database.dart`** — local SQLite cache keyed by `Source.id`, versioned schema
  with hand-rolled `onUpgrade`. See "Database migrations" below. **Catalog-sized writes flush in
  `_libraryInsertChunk` (1000) row chunks** (`replaceLibrary`, `replaceMediaLibrary`,
  `appendMediaItems`; the EPG paths have their own `_epgInsertChunk`): on Android sqflite is a
  MethodChannel, so one batch carrying a 250k-channel catalog is a single
  `StandardMessageCodec` message encoded on the UI isolate and decoded into the Java heap — the
  second shipped ANR. A `batch.commit` inside a transaction does **not** COMMIT, so chunking
  changes neither atomicity nor the `onlyIfAbsent` predicate's evaluation inside the transaction;
  the chunks must stay in **list order** (see "Category order").
- **`lib/data/*_client.dart`** + **`metadata_provider.dart`** — `MetadataProvider`s enriching
  `MediaItem`s with posters/overviews/ratings. `ratingsOnly` providers (MDBList) only contribute
  ratings and run after a visual provider has matched.
- **`lib/data/source_store.dart`** — persists `SourceConfig`s (credentials included) in the OS
  keychain via `flutter_secure_storage`, plus the active source and metadata config. The whole
  source list lives under one storage key (fine: the Windows v4 backend is a DPAPI file with no
  per-entry size cap; Android likewise).
  **Android backup and device-to-device transfer are off** (`allowBackup="false"` plus
  `res/xml/data_extraction_rules.xml` excluding every domain; on targetSdk ≥ 31 `allowBackup`
  alone does not stop device transfer). A restore could never work: the Keystore key doesn't
  travel, so `flutter_secure_storage` wipes the restored store (`resetOnError`), and the cache
  comes back keyed to source ids `newSourceId()` won't reproduce. Cloud pairing is the way to move
  a setup. Decided 2026-11-03; re-enabling backup needs a design that survives a lost key.
- **`lib/data/local_profile_store.dart`** — device profiles: keychain-persisted `LocalProfile`s,
  per-cloud-profile `ProfileSnapshot`s, the picker's startup mode. See docs/cloud-sync.md.
- **A form that rebuilds `fields`/`settings` from its own controllers must carry forward the
  keys it doesn't render.** `EditSourceScreen._save` and the panel's source form both do this:
  the Dart side keeps unrendered `fields` entries, the panel re-merges unrendered *secret* keys
  (`carryUnrenderedSecrets`) because `set_source_secret` replaces the payload wholesale. Both are
  gated on the kind being unchanged, since field keys are provider-specific. Without it an
  unrelated edit — fixing a label typo, renaming a source in the panel — silently destroys
  `epgUrls` on every paired device. This has now bitten twice (hidden categories and catch-up
  overrides via `settings`, then EPG guides via `fields`); write new keys to be safe by default.
- **`lib/screens/`** — UI. `home_shell.dart` resolves the active source and builds its
  repository. The main browsing UI: `channel_list_screen.dart` (screen state, routes, dialogs,
  and controller/focus ownership), `channel_list_chrome.dart` (tabs, toolbar, dropdowns —
  controller notifications rebuild scoped `ListenableBuilder` subtrees, never the whole screen),
  `live_tab_view.dart` (live body: channel list, category pane, preview panel, catch-up +
  phone-preview sheets), `media_tab_view.dart` (movies/series grid, details sheet, series
  browser; its **"Continue watching" rail leads with the series name**, resolved
  episode -> season -> series by `readSeriesTitlesForEpisodes` — an episode row's own
  `title` is the *episode* name, so a rail of those read as unrelated titles. The tile has exactly
  two single-line runs and its rail height is derived from that, so the episode name lives in the
  semantics label rather than a third line), `live_focus_coordinator.dart` (the live D-pad selection model),
  `epg_grid_screen.dart` (the TV-guide timeline, selection-cursor model) — both navigation models
  are documented in docs/tv-navigation.md. `sources_screen.dart` manages provider configs
  (add/edit/delete/activate, ↑/↓ reorder via `SourceStore.setAll`) and is also where the
  app-level settings cards live — the profile-picker mode, the GitHub update track, and the
  device-local **"Send crash reports"** switch, which is drawn only when a DSN was compiled in;
  `source_settings_screen.dart`
  toggles a source's categories and edits advanced catch-up timezone/offset/window overrides
  (persisted on `SourceConfig.settings`); its category rows are **lazy slivers**, because
  `ListView(children: [...])` builds every child up front and a portal with thousands of
  categories rebuilt all of them on every keystroke and every toggle — the D-pad took seconds to
  answer. The filtered lists are cached on the query and the hidden-id set is resolved once per
  section, since `hiddenCategoryIds` rebuilds a `Set` per call. `SourceCapabilityReporter` owns the EPG/catch-up/
  resolution summary; the UI preserves `unknown` for playlist-dependent M3U behavior rather
  than guessing. Favorites are tagged from
  the per-item surfaces and appear as a "Favorites" entry atop each category list. Live adds a
  second **"Favorites · All sources"** entry when favorites exist in a source *other* than the
  active one (`kAllSourcesFavoritesCategoryId`, `global_favorites_controller.dart`): it is **not**
  a filter over the loaded catalog but a cache read across every `source_id`, so it lists channels
  the active source has never heard of. It needs no schema or cloud change — the `favorites` key is
  already `(source_id, kind, item_id)` and `SecretLocatorVault` is process-wide, not per-source —
  and it plays a row through a repository built for its *owning* config (`_repoFor`), never the
  active one. Rows carry an **EPG keyed by `(sourceId, channelId)`**
  (`GlobalFavoritesController.epgFor`, refreshed on the same one-minute cadence as the active
  guide) — never the *active* source's maps, which are keyed by a channel id a foreign row can
  collide with, so reading them would print another provider's programme against this channel.
  Every surface that prints a programme resolves through the owning source (`_epgFor`): the row,
  the preview panel, the phone sheet and the fullscreen player. `LiveTabView.epgFor` is that
  pair-keyed path, and `showsEpg` — not `now.isNotEmpty` — is now the row-height input, because a
  view served by `epgFor` has empty maps while its rows are the tall kind. A foreign source's
  guide is only refreshed while that source is active and so can be stale; that degrades to
  *nothing* rather than to something wrong, since both halves of the query are bounded by the
  current instant. The refresh uses the channel-constrained `nowNextForChannels` (the row set is a
  small known list — the case that query exists for), not the whole-source `nowNext`.
  A favorite starred on the **active** source reaches this view immediately through
  `applyLocalChange`, which inserts the row in catalog order with no I/O: the write goes through
  `FavoritesController`, which knows nothing about this controller, so without it the view only
  caught up on the next full reload. It is an insertion rather than a reload because it runs on
  every star press, and a reload re-reads the OS keychain and requeries every contributing source.
  They **do preview**, on the owning source's repository
  (`LivePreviewController.start(from:)`), and go fullscreen through the same seamless handoff as
  any other row (`_openLivePlayer(repo:)`); the star and the reconnect re-resolve are likewise
  routed to the owning source. The controller **fails soft** — a keychain or cache
  error empties the view rather than taking the main channel list down with it.
  **The preview's identity is `(sourceId, channelId)`, never the channel id alone**
  (`LivePreviewController.isPreviewing`, the screen's `_isPreviewing`/`_repoForChannel`). Channel
  ids are unique only *within* a provider, and this view is exactly where two of them meet — an id
  match alone can be a different provider's channel, which silently means going fullscreen on the
  wrong stream, suppressing a hover re-arm that should have fired, or locking the preview panel to
  the wrong row. Every "is this the previewing channel?" comparison in `channel_list_screen` and
  `live_tab_view` goes through that pair; the one inside `_openLivePlayer`'s read-once block reads
  `previewSourceId` as a local beside `previewChannelId` rather than calling the helper, because
  re-reading the controller mid-decision is the desync that block exists to prevent.
  **Every Favorites view is ordered by the catalog, never by insertion**
  (`favorites_order.dart`): source order (the sources screen's own arrangement) → category order
  → the channel's order inside that category. Favorites are a *set* keyed by
  `(source_id, kind, item_id)` synced as a delta, so there is deliberately nowhere to store a
  sequence — two devices could not agree on one, which is the conflict class the delta exists to
  avoid — and the order is therefore derived at display time. Callers pass rows **already filtered
  out of the catalog in catalog order** and `orderedByCatalog` only regroups them, so there is no
  index to build over a 250k-channel list and nothing that can drift out of step with it; the
  incoming order survives as the innermost tie-break, which is **explicit because `List.sort` is
  not stable**. An unranked row (category dropped by a refresh, null `categoryId`, deleted source)
  sorts *last* — it is still a deliberate pick, and ranking it 0 would float the least
  identifiable rows to the top. The live view ranks against the **full** category list, not the
  visible one, because a favorite is shown even when its category is disabled. The category order
  it ranks against is now stable in its own right — see "Category order" below.
  Live channels
  with an archive (`Channel.hasArchive`) get a catch-up button (`CatchupSheet`, played via
  `Source.resolveArchive`). `diagnostics_screen.dart` views/exports the in-memory log;
  `profile_pick_screen.dart` is the boot-time profile picker.
- **`lib/widgets/`** — shared widgets: `focusable_card.dart` and `tv_text_field.dart` (central to
  TV navigation — see docs/tv-navigation.md), `app_bar_action.dart` (AppBar actions are icon +
  **label** on the wide layout — every TV, where a remote can't hover a tooltip — and icon-only
  with a tooltip below it; use it rather than a bare `IconButton` for AppBar actions),
  `profile_avatar.dart`, `favorite_controls.dart`,
  `release_notes_view.dart` (dependency-free changelog renderer used by the update dialog), and
  `image_utils.dart` (all network images go through `cached_network_image` with display-sized
  decode — don't add bare `Image.network`). **Pass `memCacheWidth` alone, never both dimensions:**
  both non-null selects `ResizeImagePolicy.exact`, which decodes to the target aspect *regardless
  of the source's* — i.e. `BoxFit.fill` at decode time, leaving the `BoxFit.cover` that was meant
  to crop with nothing to crop. Every VOD poster was stretched 5–38% (varying tile to tile in one
  row, since the box aspect moved with how much text a tile carried) and a backdrop-less
  continue-watching thumb squashed 2:3 into 16:9. Use `ResizeImage(..., policy: .fit)` explicitly
  if a ceiling on the other axis is ever genuinely wanted.
  **On Windows/Linux the image index is saved through `data/image_disk_cache.dart`**, installed in
  `main`'s boot tuple: the package renames a temp file over its index with no fallback, Windows
  refuses that on the Store build, and each refusal was a Sentry event. Don't build a
  `DefaultCacheManager` beside it, since both would write the same index file.
  **`memCacheWidth` is part of the cache key, so a size that wobbles is a re-decode** — a miss
  re-runs the whole async resolve with the `placeholder` on screen. Decode widths snap *up* to
  `kImageCacheSizeBucket` (32 physical px) so a window drag / text-scale change / fractional grid
  division reuses the bitmap, and — the bug that prompted it — **a focus indicator must never
  change layout**: `FocusableCard`'s ring is a `foregroundDecoration` behind a fixed-width
  transparent border (`kFocusableCardBorderWidth`, which `MediaGridMetrics.tileBorder` reads
  rather than restates), because a `decoration` border insets the child and animating it
  1→2 px re-decoded every poster the D-pad walked over (docs/tv-navigation.md). Every `errorWidget` must call
  `logImageFailure` (`image` diagnostics scope, redacted, throttled): call sites deliberately render
  the *same* widget for `placeholder` and `errorWidget`, so a screen of fallbacks is otherwise
  indistinguishable from one still loading — which is exactly why a real "no artwork until restart"
  report left nothing in the exported log.
- **`lib/theme.dart` carries the design tokens, the breakpoints, and the motion helper.**
  **The wide/narrow choice goes through `isWideLayout(size)`, never a bare width comparison** — a
  television is the two-pane layout whatever its logical width says. Logical width is physical
  pixels over the device pixel ratio, so one 4K panel reports 960 at dpr 4.0 and 873 at dpr 4.4:
  a set-top box lands either side of `kWideLayoutMinWidth` on a density it picked, and the phone
  layout it falls into is silent (no category pane, no preview panel, so no shared-engine preview
  path at all). `isTelevision` (`data/device_class.dart`) is resolved **once, awaited in `main`
  before the first frame** off the existing `iptvs/device` channel, and fails closed to false.
  Kotlin answers it from `UiModeManager` **or** the leanback/television system features, because
  boxes that report `UI_MODE_TYPE_NORMAL` while being televisions are common. Don't lower
  `kWideLayoutMinWidth` to fix a TV — that band exists to keep large phones in landscape on the
  handset layout.
  `AppColors` includes semantic `danger`/`warning`/`success` (they exist because six call sites had
  hand-rolled the same red) and `accentFill` — `accent` darkened just enough that white 14 px bold
  clears WCAG AA 4.5:1 on a filled button (measured 4.64:1; plain `accent` is 3.95:1), while
  `accent` itself stays the brand hue for rings and progress, where it sits on the dark ground.
  Every breakpoint lives here and **must be measured against `MediaQuery.sizeOf`**, never a
  `LayoutBuilder`'s post-`SafeArea` constraints. Route explicit animation durations through
  `appMotion(context, …)` — Flutter honours the "remove animations" accessibility flag for its own
  route transitions but not for `AnimatedContainer` and friends, which is most of what this app
  animates.
- **`lib/player/player_screen.dart`** — playback lifecycle/native coordination;
  `player_overlay.dart` contains the embedded presentation widgets. See "Player" below +
  docs/player.md.

## Key conventions

- **Provider-specific data rides in `extra`.** `Channel`/`MediaItem` carry a
  `Map<String,dynamic> extra` that only the owning `Source` interprets (Stalker `cmd`, Xtream
  stream id, etc.). Keep provider details out of the shared models and out of the UI.
- **Resolve streams at play time, never ahead.** Stalker `create_link` URLs are short-lived.
  `Source.resolve` / `resolveMedia` are called right before playback.
- **Sealed playback locators: models come out of the cache encrypted; only `LibraryRepository`
  reveals them.** `protectSecretLocators` encrypts the locator fields of `extra` (`url`, `cmd`,
  `streamUrl`, …) into `extra['secretLocator']` on write; `readChannels`/`readMediaItems`/
  `readMediaItemsByIds` map rows **synchronously with no crypto** and hand back *sealed* models
  (decrypting a 250k-channel library to play one channel was the dominant cold-start cost — see
  docs/validation-baseline.md). `AppDatabase.revealChannel`/`revealMediaItem` decrypt one model,
  and are called at exactly these **reveal points** in `library_repository.dart`: `resolve`,
  `resolveArchive`, `resolveMedia`, `mediaDetails`, and the **`parent` argument** of `loadMedia`
  and `loadMoreMedia` (`StalkerSource._seasonPlaybackHints` reads a *cached* season's
  `extra['cmd']` to build playable episodes — the easiest one to miss). Reveal is a no-op on an
  already-plaintext model, so it's always safe to add one. Missing a reveal point makes that
  content silently unplayable, so every `Source` site that consumes a locator field carries a
  release-inert `assert(!hasSealedLocator(...))` (`m3u_source` resolve/resolveArchive,
  `stalker_source` resolve/resolveMedia/`_seasonPlaybackHints`) — keep that assert when adding a
  locator-consuming path. Write paths must survive a *sealed* model round-tripping back through
  them (`protectSecretLocators` preserves the existing ciphertext when it finds no plaintext
  locator); `resetEnrichedMediaDisplayFields` relies on this. On-disk format is unchanged — this
  is a model-lifetime contract, not a schema one.
  **Writing seals in bulk, off the calling isolate, before the transaction opens.**
  `protectSecretLocatorsBulk` splits the maps inline (no crypto), then hands only the *locator*
  submaps to a worker in `kLocatorSealChunkRows` (10k) chunks, skipping the hop below
  `kInlineLocatorSealRows` (256) where the spawn would dominate — the raw key crosses so the
  worker can rebuild it with `newSecretKeyFromBytes` and keep the round-key memoization (never
  log it). `cryptography`'s pure-Dart AES-GCM completes *synchronously* behind its Future, so the
  old one-`await`-per-row loop never yielded to the event loop and — in `replaceLibrary` — ran
  *inside* the write transaction, holding the single shared sqflite connection for a whole
  catalog's crypto. That was a shipped ANR (`DartAesGcm._ghash`). Don't reintroduce a per-row
  seal on a list-sized write path, and don't move one back inside a transaction. That includes
  `_migrateLegacyCacheSecrets`, the one-shot repair that runs when `SecretLocatorVault.generatedNewKey`
  (a pre-sealing upgrade, or a backup-restored install whose key didn't survive): it sealed per
  row inside its own transaction until it moved to the bulk path too. Pinned by `test/sealed_locator_reveal_test.dart`,
  the "AppDatabase sealed locators" group in `test/persistence_test.dart` (including a
  `SecretLocatorVault.decryptCount` assertion that a bulk read decrypts *nothing*), and
  `test/secret_locator_vault_test.dart`.
- **Async publishes are generation-guarded.** `MediaTabController`, `LiveController`, and
  `HomeShell._loadActive` each hold a monotonic `_loadGeneration`: only dataset-replacing ops
  (`load`, `setCategory`) bump it and publish results only if still current; subordinate ops
  (`loadMore`, `search`, `clearSearch`, `refreshNowNext`) read it without bumping and abandon
  superseded results — so a refresh always beats an in-flight pagination, never the reverse.
  Disposal is expressed solely through `_disposed`, checked in `_set` (the only
  `notifyListeners` site). Pinned by `test/media_tab_controller_test.dart` and
  `test/live_controller_test.dart` — keep new async publish paths behind these guards.
  Additive to (never instead of) the generation guard: a `LoadToken`
  (`lib/data/load_token.dart`) per generation stops a superseded load from **overwriting a
  populated cache** (the generation guard only stops the UI publish). It is
  delivered via the settable `LibraryRepository.loadToken` field — set in the same synchronous
  prologue as the call, read into a local before the method's first `await` — not a method
  parameter, because the pinned tests' `_GatedRepo` overrides would break on any signature change.
  **A settable field is inherited unless a caller claims it**, and the repository is shared: the
  movie and series `MediaTabController`s are built over one, each cancels only its own token, and
  `dispose` cancels one outright. So every caller sets `loadToken` in its own prologue — including
  the non-controller ones, `MediaDetailsSheet`'s season/episode drill-downs, which set it to
  **null** (nothing can supersede a load writing to its own `(kind, parentId)` key) rather than
  inheriting a token that may already be cancelled. Pinned by `test/media_details_episode_test.dart`.
  **Overwriting, not writing: a superseded load still *seeds an empty* cache**
  (`db.replaceLibrary`/`replaceMediaLibrary`'s `onlyIfAbsent`, whose predicate is evaluated
  *inside* the write transaction and is the exact complement of the matching cache-read gate).
  Refusing the write outright is how a device gets permanently stuck, and it is a field report,
  not a hypothesis: a 66 MB playlist costs ~55 s on a low-end TV box (29 s download + 26 s
  isolate parse), every repository rebuild cancelled the load — the load-time M3U→Xtream probe
  alone does one per app start — and the finished catalog was discarded, so the cache stayed
  empty and the next attempt paid the full 55 s again, forever. Overwriting stays barred because
  the channel cache has **no age check** (anything written stands until a forced refresh),
  commit order is not fetch order, and `upgradeM3uToXtream` keeps the source id — so a late M3U
  write can land playlist-shaped rows under a source that is now Xtream, whose `resolve` falls
  back to `channel.id`, silently unplaying every channel. `loadMoreMedia` keeps the plain skip:
  it guards page bookkeeping, not freshness, and returns early when there is no cache to seed.
  A superseded load also schedules **no** EPG refresh — `EpgIngestCoordinator` is last-start-wins,
  so a late one would take the slot from the correct refresh already running. `loadToken` does
  not reach the EPG batch path at all; the coordinator mints its own tokens for that. Pinned by
  `test/epg_batch_cancel_test.dart` and the "replaceLibrary onlyIfAbsent" group in
  `test/persistence_test.dart`.
- **Large provider payloads are ingested one-pass off the main isolate.** Xtream/Stalker
  catalogs ≥256 KB go bytes-in→typed-list-out through top-level workers
  (`decodeLiveChannelsBytes`/`decodeMediaItemsBytes`, Stalker `_ingestStalkerChannels` and, for its portal-wide `get_epg_info`, `_ingestStalkerEpg`) — the
  dynamic JSON graph never crosses the isolate boundary; smaller payloads parse inline (isolate
  spawn would dominate). Downloaded XMLTV guides go **to a file, never to memory**
  (`xmltvGuideFeed` → `downloadXmltvGuide` → `readToFile`), and the worker inflates and
  event-parses them from disk
  (`parseXmltvFileBatched`), skipping unmatched programmes at the start tag — so a guide's size
  costs disk and parse time, not RAM (`kEpgWorkload` 512 MiB body / 4 GiB decoded; don't
  reintroduce a whole-body read on that path — docs/sources.md "Guide size"). Batches stay
  bounded (single in-flight batch by design) on their way into `replaceEpgStream`.
  **Guide downloads ask for gzip and are conditional.** `downloadXmltvGuide` (shared by M3U,
  Xtream and Stalker) sends `Accept-Encoding: gzip` explicitly, because these clients'
  deliberate `autoUncompress = false` — which keeps `dart:io`'s unbounded decoder out — also
  suppresses the default header, so a guide arrived uncompressed however the server was
  configured (a real export: 196,725,492 bytes on *every* refresh). The body is stored as
  received and inflated from its magic bytes, so `Content-Encoding: gzip` and a `.xml.gz` served
  as-is both work, and the 512 MiB ceiling now bounds *compressed* bytes while the decoded one is
  enforced on each inflation pass. Each guide's last body is kept **per URL** in the app-private
  cache (`data/epg_guide_cache.dart`, `getApplicationCacheDirectory()`, file names
  `sha256(url)` — **never** the URL, which carries credentials — sidecar device-local, never
  `SourceConfig.settings`), revalidated with `If-None-Match`/`If-Modified-Since`, and **a 304 is
  fed to the parser exactly as a fresh download would have been**, so the EPG contract above is
  untouched. Per guide, because the merge is rebuilt whole each refresh. Eviction is a size cap
  with LRU — not `invalidateEpg`, which exists to redo the *merge* and leaves the bytes valid.
  Anything unusable (no cache dir, bad sidecar, length mismatch, an unasked-for 304) falls back
  to an unconditional download and never fails a refresh. Pinned by
  `test/epg_guide_cache_test.dart`.
  Sources with a batched guide implement the optional `BatchedEpgSource` capability interface —
  deliberately separate from `Source`, since `implements` doesn't inherit default bodies.
  Don't add new parse/map work on the main isolate for provider-sized payloads, and don't
  return both a dynamic and a typed graph from a worker.
  A source that memoizes its catalog in memory (Stalker `_channelCache`, M3U `_ensureParsed`,
  Xtream `_mediaListCache`) implements the same-shaped optional `RefreshableSource { invalidate() }`
  so a *forced* reload actually re-hits the provider: `LibraryRepository.load`/`loadMedia` call
  `invalidate()` (via `is RefreshableSource`) only when `forceRefresh` is true — never on a
  non-forced load or on `loadMoreMedia` pagination.
- **A source can carry several XMLTV guides, and they merge per *channel*, never per
  row.** `fields['epgUrls']` (newline-separated, **additional** guides only — the primary stays
  `epgUrl`/`url-tvg`, `xmltv.php` or `get_epg_info`, so an older build pulling this source still
  reads guide 1)
  feeds `mergeEpgGuides` (`sources/epg_guides.dart`), capped at `kMaxEpgGuides`. A channel is
  claimed by the first guide that carries it and later guides are filtered against those claims,
  because `nowNext`'s "now" half has no `GROUP BY` and folds rows into a map by channel id — two
  guides covering one channel would make its now-playing programme *nondeterministic* and draw
  overlapping cells in the EPG grid. **Failure policy turns on whether the failing guide had
  already yielded:** a guide that fails *before* yielding (refused, 404, bad gzip) wrote nothing
  and is skipped — the provider's own guide being the broken one is exactly why a user adds a
  top-up — while one that fails **mid-feed rethrows**, because its batches are already in the
  caller's transaction and completing normally would commit a *truncated* guide as a whole one,
  dropping the previous guide and advancing `epg_synced_at`. All failing likewise rethrows, since
  `replaceEpgStream` reads a normally-completed empty stream as a successful *empty* guide.
  Matching is `tvg-id` first, then normalised display names for whatever the ids missed
  (`sources/epg_matching.dart`), and **names are for user-added guides only** (`epgNameIndexFor`)
  — a provider's guide and its playlist share ids by construction, so enabling names there would
  change every existing install's EPG on upgrade and put a 250k-channel index build on the main
  isolate for users who added nothing. On **Stalker**, whose channels carry no `tvg-id` at all,
  names are the only path; its own guide is not XMLTV, so it joins the merge as a plain feed, and
  its third-party downloads deliberately bypass the portal transport, which would otherwise send
  the MAC cookie and Bearer token to an arbitrary user-supplied host. Saving the guide list calls
  `AppDatabase.invalidateEpg` (clears `epg_synced_at`, **keeps** the programmes), or the change
  would be invisible until the guide aged out. Read
  [docs/sources.md](docs/sources.md) before touching the claim rules.
- **Liveness is provider metadata, not inferred.** `StreamInfo.isLive` is set by the `Source`.
  Don't guess from stream duration (an HLS live window looks finite). Live = no seek bar.
- **Secrets must never reach logs, on-screen errors, or exported diagnostics.** Provider URLs and
  errors carry credentials. Use `redactUrl` (`lib/data/net.dart`) for any URL that goes into an
  error/log, and `redactText` (same file) for free-form text that may *embed* a URL — it also
  replaces the account name in home-directory paths (`C:\Users\<user>\…`) and
  scrubs credential-shaped *path* segments (`/live/user/pass/1.ts`): token/long-shaped segments,
  plus the two segments right after an IPTV route keyword (`live|movie|movies|series|timeshift|play`)
  regardless of length (the stream id/filename stays), which `redactUrl`'s query-focused redaction
  doesn't touch. Stalker additionally uses `redactStalkerDiagnostic` /
  `_redactUrl` for MAC/Bearer tokens. The diagnostics log is user-exportable — assume anything
  you log may be shared for support. **Redaction is not a reason to log nothing**: a failure line
  must name the *source* (`repo.source.name`) and carry the exception type plus its redacted text
  (`detail=`), because `sourceLoadErrorMessage` is a deliberately coarse bucket and an export of
  those alone could not tell an `HTTP 403` from a closed client — nor, on a four-source install,
  say which source failed.
- **A provider that answered with a status gets that status quoted back at the user.**
  `sourceLoadErrorMessage` reads `HTTP <nnn>` out of the thrown message and maps 401/403/407 to
  credentials, 404/410 to the URL, 429 to rate-limiting, and **everything else to the provider** —
  including codes outside the standard range, since a real report arrived as `HTTP 884`. The status
  is printed on purpose: the URL beside it is already redacted, so the number leaks nothing, and
  attributing a refusal to the provider stops the old generic "check its details and try again"
  sending users to re-type credentials that a `player_api.php` call had authenticated seconds
  earlier. The keyword path stays for status-less failures — `{"user_info":{"auth":0}}` arrives as
  HTTP 200 and only `XtreamSource.connect` knows it failed. Pinned by
  `test/source_load_error_test.dart`.
- **HTTP timeouts.** All `HttpClient`s set `connectionTimeout` (TCP handshake only). For the
  response, use `response.readBytes()` and `.timeout(kHttpReadTimeout)` on `request.close()`
  (both in `lib/data/net.dart`) — `connectionTimeout` does **not** cover a server that connects
  then stalls mid-body.
- **Crash reporting is Sentry, on by default, and gated three ways before anything starts.**
  `lib/data/crash_reporter.dart` calls `SentryFlutter.init` only when a DSN was compiled in
  (`--dart-define=SENTRY_DSN`, a repo *variable*; empty on dev builds, forks and every test), the
  user's "Send crash reports" switch is on (device-local in the keychain — **never**
  `SourceConfig.settings`, which syncs), and the crash-loop guard has not tripped. Declining to
  init is the only kill switch that covers the *native* handlers too, since the Dart SDK is what
  starts them. It is **started un-awaited in `main`, beside the boot reads**: `SentryFlutter.init`
  awaits its integrations — including the JNI `SentryAndroid.init` — before returning, so awaiting
  it would put native SDK startup in front of the first frame.
  **Never add Sentry's HTTP or tracing integrations, and never add the Sentry Gradle plugin.**
  `sentry_dio`/`SentryHttpClient` would send the full provider URL *with its query string*; the
  Gradle plugin's bytecode instrumentation turns `android.util.Log` into breadcrumbs and
  auto-instruments HTTP. `tracesSampleRate` stays unset, `enableAutoPerformanceTracing` false,
  and `recordHttpBreadcrumbs = false` is load-bearing on iOS/macOS alone — it defaults to **true**
  and drives sentry-cocoa's NSURLSession swizzling, which records every provider request. Replay,
  screenshots and view hierarchy are all off and set explicitly. **The R8 mapping is uploaded
  without it:** every `--release` build is obfuscated, so each Android CI job generates a UUID into
  `IPTVS_SENTRY_PROGUARD_UUID`, `build.gradle.kts` writes it to the manifest as
  `io.sentry.proguard-uuid` (and rewrites the *key*, never blanking the value, when there is none),
  and `tool/sentry_upload_proguard_mapping.sh` uploads `mapping.txt` under that same UUID.
  **And Dart must set `SentryFlutterOptions.proguardUuid` from that manifest value**
  (`sentryProguardUuid` over `iptvs/device`): `sentry_flutter`'s `configureAndroidOptions` assigns
  the Dart field over the manifest's, so leaving it null silently un-links every Java/Kotlin event.
  **Dart `beforeSend` is not the whole chokepoint.** `sentry_flutter` pushes Dart events *down*
  into the native SDK and nothing comes back up, so Android Java/NDK/tombstone events and
  Windows/Linux Breakpad crashes never reach it. Android therefore has a second scrubber in
  Kotlin (`android/app/src/main/kotlin/.../crash/NativeCrashScrubber`), installed over the
  plugin's own `beforeSend` through `iptvs/device` as soon as init returns — sentry-java runs
  `beforeSend` for cached outbox envelopes too, with no "is cached" exemption, so that one
  callback covers all three Android sources. Both sides run **every** string through
  `redactText` plus a credential-pair pass (`cleanCrashText` / `CrashScrub.redactText`), and drop
  `request`/`user` outright.
  **The quota guard is client-side because the plan has no per-project rate limit** and the
  50 000 errors/month is shared with another product: `CrashBudget` (shared line-oriented file,
  read and written by both languages) caps 5/session, 20/rolling-24 h and **60/rolling-30-days** —
  that last one is what bounds the monthly exposure to ~830 installs — plus one event per
  fingerprint per 24 h. **That fingerprint is built from the *innermost* frames** (in-app ones if
  the event has any, else the innermost three), because Sentry stores a stack trace **outermost
  first**: reading from the front took `ZygoteInit.main`/`RuntimeInit$MethodAndArgsCaller.run`/
  `Method.invoke` and gave every uncaught main-thread Kotlin exception one identity. On Android
  *no* frame is ever in-app — sentry-java's only `inAppInclude` is the **applicationId**
  (`com.gchofficial.iptvs.player…`) while the classes are under the **namespace**
  `com.gchofficial.iptvs` — so the fallback is the whole rule there, and widening the include would
  not help (R8 ships them renamed). Dart and Kotlin must keep the identical rule; they share one
  budget file. A refusal logs one credential-free line naming the reason
  (`duplicate|session|day|month`) and the fingerprint's first 8 hex chars — `DiagnosticsLog` in
  Dart, `Log.w` in Kotlin (no native→Dart log relay survives a crashing thread).
  Desktop Breakpad crashes are the one source outside the per-event cap
  (sentry-native exposes no hook `sentry_flutter` wires up); they are still covered by the
  crash-loop guard, since a withheld init never flushes them.
  **`kCrashTest` is the fourth gate, and it only ever *adds* a surface.**
  `bool.fromEnvironment('IPTVS_CRASH_TEST')` (`lib/data/crash_test.dart`) is a compile-time
  `const false` in every shipped build, so the Diagnostics "Crash test" section, the four
  deliberate faults and the `iptvs/device` `crashTestThrow` call are all unreachable and
  tree-shaken. The Kotlin half reads the **same** define — `build.gradle.kts` decodes Flutter's
  `dart-defines` project property into `BuildConfig.CRASH_TEST` rather than taking a second
  switch of its own, because two switches that can be set independently eventually disagree
  silently. When it is on, the only behavioural change is `environment = 'crashtest'`; every gate
  above still runs. Detail: docs/updates.md
  "Crash reporting (Sentry)", docs/player.md "Crash reporting and the native crash handlers".

## TV / remote navigation (essentials)

Full D-pad navigability is a hard requirement (Android TV target). **Read
docs/tv-navigation.md before touching focus or navigation code** — the current design replaced a
per-row-focus approach whose races produced repeated D-pad bugs, and the doc records why.

- Lists/grids use `FocusableCard`; text inputs use `TvTextField` ("OK to edit") — never a bare
  `TextField` on a TV-facing screen (it traps D-pad focus). The profile-PIN dialog
  (`widgets/pin_entry.dart`) takes that further and uses **no text field at all** off desktop: a
  3x4 pad of `FocusableCard`s is arrow-navigable by construction and needs no IME, while hardware
  digits still bubble up from the focused button so a remote's number keys work
  (`pinKeypadForPlatform`). **That pad fits the window rather than scrolling** — a D-pad cannot
  scroll a modal, so a key below the fold is a profile that cannot be opened: `Flexible` +
  `FittedBox(scaleDown)`, the explanatory line dropped below a 420 px viewport, and digit labels
  opted out of text scaling. Swept over sizes and text scales in `test/layout_overflow_test.dart`.
- **Exception:** the two live-tab lists and the EPG grid are **selection models** — one focus
  node + a selected index; rows are *not* focus targets. Never add focus nodes to their rows.
  Both live lists set an explicit `itemExtent` (`kChannelRowExtentWithEpg` 112 /
  `kChannelRowExtentPlain` 72 / `kCategoryRowExtent` 48 in `live_tab_view.dart`) — uniform rows
  make index→offset exact; the tallest EPG row must fit the extent.
- **The EPG grid's horizontal reveal must use the geometry the row painted, not the programme's
  own times.** Grid rows are horizontally virtualized, so a reveal that pans away from the cursor
  doesn't hide the selected cell — it stops building it, and the guide "jumps somewhere with no
  apparent focus". `_revealProgrammeAt` therefore takes (items, index) and passes `nextStart` to
  `_cellWidth` exactly as `_layouts()` does, and a cell `width >= _timelineWidth` is revealed from
  its **leading** edge (the title is drawn there).
- **Movement is deliberately asymmetric: Down wraps; Up never wraps — it escapes upward.**
  Right first enters the selected channel row's **favorite star** (the intra-row
  `ChannelRowColumn`; OK there toggles the favorite in place) and Left peels it back before
  crossing panes; beyond that Left/Right cross panes, and every arrow is consumed (geometry
  traversal never runs in the live body).
- **A body with no focusable rows must put focus on its own action.** The live tab is a
  selection model, so when a load fails there are no rows *and* no focus targets: the "Try again"
  button rendered, was the only thing on screen, and could not be pressed from a remote. Both
  tabs' error bodies are now `SourceErrorView` (`widgets/source_error_view.dart`), whose retry
  autofocuses — safe because that body only mounts on a failed load, which replaces the list
  wholesale. Pinned by `test/source_error_view_test.dart`.
- **The Back ladder** (`channel_list_screen` `_handleRootBack`): Back never changes data or
  filters — it peels exactly one rung per press toward the exit (rung list in
  docs/tv-navigation.md); chrome (AppBar/toolbar buttons, route key `''`) sits above the ladder;
  exit is behind a double-Back snackbar.
- Pinned by `test/live_focus_coordinator_test.dart`, `test/channel_list_focus_test.dart`,
  `test/epg_grid_test.dart`, `test/tv_text_field_test.dart` — keep them green.
- Selection-model rows still expose accessibility semantics: useful
  channel/programme labels, selected state, list position, activation, and
  favorite state/action. `FocusableCard` consumers should provide a concise
  `semanticsLabel` when visual descendants would otherwise read as a fragmented
  tile.
- **The fullscreen live player has its own key map, live only while chrome is hidden.** Arrows zap
  only when `live && !chromeVisible`: Up = the next higher list index (`index + 1`) and **both
  directions wrap** — a deliberate divergence from the live tab's Up-never-wraps rule, since there
  is nothing here for Up to escape *to*. Right is the "previous channel" toggle, and **Left (or
  GUIDE) opens the quick list** (Phase 6). Digits, PageUp/Down, CHANNEL_UP/DOWN
  and the last-channel key are
  live regardless of chrome, since they're unambiguous; none of the zap keys ever reveal the
  chrome — revealing it on the first Up would hand the second Up to the control row instead of the
  next channel. With chrome visible, Up/Down keep their ordinary volume binding. The digit-entry
  constants and key map (`kDigitEntryCommitDelay`/`kDigitEntryMaxDigits`/`kDigitEntryKeys`) are
  shared between `LiveFocusCoordinator` (the live tab) and `player/zap_command.dart` (in-player) —
  typing a channel number on a remote is the same gesture in both places. A digit match is scoped
  to the **zap range only** (never the whole source); a miss shows "No channel N" in the banner
  and leaves playback alone. **Android implements the same rules natively (Phase 2, done):**
  `ZapKeyPolicy` (Android-free, pinned like `PlayerBackPolicy`/`ReconnectPolicy`) is consulted in
  `HdrPlayerActivity.dispatchKeyEvent` ahead of Back/`super`, digit-pending Back/OK read a native
  mirror of `setZapBanner`'s buffer rather than round-tripping to Dart, and a settled `zapTo`
  rebuilds the engine only when headers or the buffer preset actually changed (resetting every
  watchdog counter either way, never `armHandoff`) — a rebuild of an adopted engine un-adopts via
  `SharedEngine.invalidateFromFullscreen` first. The favorite star reports **both** live (`nativeZap
  favorite:0|1`, so a session that has zapped away updates the right channel) and at close
  (`RESULT_FAVORITE`, the one guaranteed to survive a kill) — both absolute, never a toggle, so they
  can't disagree. **Phases 3–5 are now implemented too**: the shared Flutter overlay draws its own
  bottom-bar banner (`ZapBannerState`, pure — reused by Windows' SDR embedded surface), the Windows
  native HWND surface owns a C++ key ring (`zap_key_policy.h`, a structural mirror of `ZapKeyPolicy`)
  plus its own GDI banner, and the Linux Lua OSD registers its own zap-only key bindings per stream
  and draws the same banner. Only iOS's zap input remains outstanding.
  Detail: docs/player.md "Live zapping", "Android native input + banner (Phase 2)", "Windows",
  "Linux"; the key table is in docs/tv-navigation.md "In-player navigation".
- **The quick list (Phase 6) is a mode stack over one list, not a three-column panel.**
  categories → channels (each with a now-playing line) → that channel's schedule for **today**;
  Right/OK descends, Left/Back ascends, Back at the top closes. It opens on the *channels* mode
  positioned on the playing channel — the only rung that needs no fetch, so it draws on the frame
  of the keypress. **Picking a category re-ranges the session's Up/Down too** (an empty one is
  refused rather than applied, since a session with no entries has no channel to be on); on the
  cross-source Favorites range, whose rows have no provider categories, the top mode lists the
  **owning sources** instead. OK on a channel zaps to it through the ordinary settle path and
  closes; OK on a **past** programme of an archive channel does **not** play catch-up in place —
  catch-up is VOD-shaped, so the controller records `pendingCatchup`, asks the route to close, and
  the channel list opens it through the shipped `_playCatchup`. While the list is open it owns
  navigation: nothing changes channel except an explicit OK, digits move the cursor instead of
  zapping, and the zap banner yields to it. Dart owns cursor, mode and paging; natives get a
  **window** of ~40 preformatted rows (`setQuickList`, `kZapWindowRows`) and send
  `zap:list`/`zap:close`/`zap:move:±n`/`zap:activate`/`zap:descend`/`zap:back`. The frozen payload
  is in docs/player.md "The quick list (Phase 6)"; the selection model and its Back rungs are
  in docs/tv-navigation.md. **Every surface renders it** (Flutter overlay, Android Compose, Windows
  GDI, Linux Lua) and every renderer **prints, never formats or derives**; the highlight is drawn at
  `selectedIndex - windowStart`, never from a row's own `selected` flag, so scroll and highlight are
  one computation. **While the list is open, its surface claims the arrows and Back regardless of
  chrome visibility** (the one exception to "arrows zap only while chrome is hidden" — a list on
  screen gives them an unambiguous job) and opening it stands the chrome down, since a control row
  left up behind it strands the D-pad. Desktops have no GUIDE key: Windows uses `G`, Linux `g`
  (registered per stream like every zap-only mpv key). Android's quick-list Back is a rung on
  `nextPlayerBackAction` (a gesture Back has a list to close) while the digit rung deliberately is not.

## Cloud sync + profiles (essentials)

Optional Supabase-backed web panel for managing sources; device pairs by code, pulls the profile's
sources/metadata/favorites, and can push back. Hidden entirely unless built with
`SUPABASE_URL`/`SUPABASE_ANON_KEY` (`cloud_config.dart` `isConfigured`). **Read
docs/cloud-sync.md before touching sync, pairing, profiles, or `supabase/`.** Non-negotiables:

- The **anon key ships in clients by design**; access control is *only* RLS + `SECURITY DEFINER`
  RPCs (`supabase/migrations/`, deny-by-default — read the first migration's header before
  changing it). The `service_role` key must never appear in any client or this repo.
- **Favorites are the one collection that syncs automatically** (`cloud_auto_sync.dart`, started
  from `HomeShell`; everything else stays manual Pull/Push). That works only because they push a
  **delta**, not a set: `push_favorites_delta` merges adds/removes per row under the profile's row
  lock, so same-row conflicts resolve by arrival order and **no `updated_at` revision guard is
  needed**. The delta comes from `favorites_outbox` (schema v14), written only by `setFavorite`
  (user intent) and never by the pull, which rebases the outbox onto the pulled state.
- **No tombstones in `profiles.favorites`, deliberately — don't add keys to that element shape.**
  A removal drops the element outright. Tombstones only pay off in a "changes since T" sync; this
  pull **mirrors** the profile, so an absent favorite is already a deletion on every device. More
  importantly the shipped `pullFavorites` reads only `source_id`/`kind`/`item_id`, so any new key
  is invisible to it — a `deleted_at` entry looked like an ordinary favorite, meaning an old store
  build would pull a deleted favorite back and push the resurrection to everyone. That is why the
  legacy whole-set `push_favorites` stays forever and why the migration is safe to deploy ahead of
  a store release: nothing changes what an old client reads or writes.
- Devices are anonymous users with **no direct table writes**; the only device→cloud write path
  is the owner-scoped `push_*` RPCs. Push is row-level last-write-wins **refined by field-preserve**:
  broad fields merge through `merge_preserving_nonempty(stored, incoming)` so a device push can
  never blank a stored non-empty value — **only a direct panel edit can clear one**.
- **Ownership is a schema invariant, not just an RPC predicate.** `profiles`/`sources` carry a
  redundant `unique (id, owner)` and every owner-bearing child is pinned by a composite FK
  `(parent_id, owner) → parent(id, owner)` (`..._tenant_isolation.sql`), so a row whose owner
  disagrees with its parent's is unrepresentable. This exists because an owner-guarded
  `ON CONFLICT` **skips silently instead of rejecting**, which let a crafted `push_sources` payload
  plant a credential on another account's source. Keep new child tables inside that pattern.
- **Never add `alter table … force row level security`.** The five RPC-only secret tables have
  zero policies by design and the `SECURITY DEFINER` RPCs run as `postgres`, which owns the tables
  — `FORCE` would make every one of those RPCs silently read and write nothing. Defence in depth is
  the table-level `REVOKE` (which also strips TRUNCATE — RLS does not filter TRUNCATE). Rationale
  in docs/cloud-sync.md.
- **A new trigger function must be revoked from `anon, authenticated`, not just `public`.**
  Supabase's default privileges grant those two roles EXECUTE *directly* on every function created
  in `public`, so the usual `revoke … from public` leaves them holding it. Nothing is exploitable
  (a function `returns trigger` can only be called as a trigger, and PostgREST never exposes one) —
  it is advisor hygiene, swept in `..._diagnostics_delete.sql` and pinned forward by
  `01_baseline_invariants`. **Revoking EXECUTE never stops a trigger firing**: the function is
  permission-checked at `CREATE TRIGGER`, and firing it goes through a cached `FmgrInfo` that fmgr
  invokes without a privilege check — `15_profiles_favorites_revision.test.sql` demonstrates it,
  writing `sources`/`profiles` as `authenticated` and asserting on what the triggers did.
- **Secrets are isolated + optionally E2EE (Phase 2/3 — implemented; docs/cloud-sync.md).** The
  cloud `sources.fields`/`metadata_configs.config` rows carry only **broad** keys (a server strip
  trigger enforces it); secret keys (`secret_keys.dart`: mac/username/password/playlistUrl/epgUrl/
  epgUrls/userAgent; tmdb/tvdb/tvdbPin/mdblist keys) travel through dedicated RPCs (`get_secrets`, a
  per-source `secret` element on `push_sources`, `p_secret` on the 3-arg `push_metadata`) as
  `{format:0|1,payload}`. **Absent secret = server preserves** (never blanks). When a profile opts
  into E2EE the secret is `format` 1 — AES-256-GCM under a per-profile content key the device
  unwraps with its own P-256 key pair (`cloud_crypto.dart`; **secret format is server-enforced**).
  `CloudCryptoStatus` = off/ready/**locked**; a locked device (no CK — devices never prompt for the
  passphrase) disables Push and badges credential-less sources as needs-attention (fail closed,
  never activate empty credentials). Pull applies a **defensive local overlay** so a locked/partial
  profile never blanks a locally-held secret. **The server is not trusted on E2EE state:** both
  clients keep a sticky per-profile mark (device `cloud_e2ee_marks`, panel `iptvs_e2ee_seen`), and a
  server reporting E2EE *off* — or an *older* `ck_version` — after a client has seen it on is treated
  as a **downgrade** and fails closed to `locked`, never to plaintext. Only an explicit local
  acknowledgement clears the mark, because a legitimate panel-side disable is indistinguishable from
  the attack. Write paths throw rather than emit `format 0`; the read path still degrades to empty.
  Crypto is protected vs DB-at-rest / operator / broad
  RLS bugs, **not** vs an unlocked/XSS'd panel or a paired device holding the CK; `rotate_content_key`
  is the revocation remedy (against a compromised *device* — not against a compromised backend). `package:cryptography` 2.9.0 has no VM/native ECDH, so P-256 is pure-Dart
  in `cloud_crypto.dart` (RFC-5903-validated); vectors in `test/fixtures/crypto_vectors.json`.
- **The pairing screen's QR is a shortcut over the existing code flow, not a new path.** It encodes
  `<panelUrl>/?code=…` (`pairingPanelLink`); the panel accepts it only in `gen_pairing_code()`'s
  exact shape (`pairingCodeFromUrl`), **stashes it in `localStorage` under the code's own 10-minute
  TTL** (`emailRedirectTo` carries no query and the magic link often opens a new tab, so nothing
  else survives sign-in — and widening the redirect would risk the exact allow-list), and **clears
  it only on a successful `claim_pairing`**: both `onAuthStateChange` and `getSession()` render on
  load, so a consume-on-render blanks the form the other pass just filled. The QR sits
  beside the printed code and link, never instead of them, and every failure (bad `PANEL_URL`,
  blank code, over-long payload) drops the QR rather than the screen. Rendering is
  `PairingQrView` (`lib/widgets/pairing_qr.dart`), swept over sizes/text scales in
  `test/pairing_qr_test.dart`: it sizes the symbol against the window (a fixed `size` narrower than
  its slot is clamped on **width only** and draws an unscannable rectangle) and bounds the link at
  `maxLinkLength`, because **`QrValidator.validate` reports `valid` for a payload that then throws
  in the painter** — `_calculateTypeNumberFromData` walks versions 1..39 and returns the largest
  when nothing fits rather than failing.
- **The panel re-renders on a change of signed-in *identity*, never on an auth event.**
  supabase-js re-emits `SIGNED_IN` on every hidden→visible transition and `TOKEN_REFRESHED` on its
  refresh ticker; `render()` rebuilds the tab body, and the panel's sub-views (source editor,
  metadata form, a half-typed Pair form) live only there — so the old handler threw the user's open
  form away, and re-locked the CK, every time they switched browser tabs. `sessionIdentityChanged`
  (`panel/src/validate.js`) gates it on the user id; `secrets.lock()` likewise notifies only when
  something was really unlocked. Read [docs/cloud-sync.md](docs/cloud-sync.md) before adding a
  `render()` to any listener.
- **A device is named at pairing time, and RPC overloads here are arity-distinct with no
  `DEFAULT`.** The device sends a platform-derived suggestion (`request_pairing(p_label)` →
  `pairings.suggested_label`); the panel's Pair form sends an optional name
  (`claim_pairing(p_code, p_label)`). Precedence is **panel > existing `devices.label` (same owner
  only) > suggestion > `''`** — the scalar form of the never-blank rule, so a blank panel field
  can't clobber a hand-chosen name, and a cross-account re-pair never inherits the old owner's
  name. `suggested_label` is attacker-controlled (anonymous device → another account's device
  list): bounded 256 (**must stay ≤ `devices_validate`'s limit**, or a device can deny its owner's
  claim), control-chars rejected, frozen on UPDATE, `esc()`-rendered. **Never add a `DEFAULT`
  beside a narrower overload** — PostgREST matches on the parameter-name set and answers
  `PGRST203`, breaking 100% of pairings; the narrow forms stay forever as delegates because app
  installs are arbitrarily old and a panel tab outlives a deploy. Device-side naming is
  deliberately zero-typing (read-only hint, no focus target) — the primary device is a TV remote.
- Every profile (local and cloud) owns a `ProfileSnapshot`; switching snapshots the outgoing
  state and restores the incoming one, keeping cloud-managed source ids scoped per profile so
  pulls never leak sources across profiles (`local_profile_store.dart`).
- **A profile can carry an optional 4-digit PIN, and it is a gate on a shared television — not a
  security control.** Ten thousand values means whoever holds the verifier recovers the PIN
  whatever the KDF cost, so `profiles.pin` is a **broad** column (encrypting it would buy nothing
  and would make the gate unenforceable on an E2EE-**locked** device, which is the one that most
  needs it), and `kProfilePinIterations` is sized for a set-top box verifying on the UI path, not
  for an attacker. What makes guessing impractical is the dialog's cooldown (5 misses → 30 s).
  The format `pbkdf2-sha256$<iters>$<salt>$<hash>` is a **three-implementation contract** —
  `profile_pin.dart` derives *and checks*, `panel/src/pin.js` only ever *sets* (a browser cannot
  be asked to prove a PIN), Postgres validates the shape only — and both client tests assert the
  same vectors, because nothing would reveal a mismatch later. An unparseable verifier **fails
  closed** (a future format must not read as "no PIN" on an older build), and the server's shape
  check is deliberately *narrower* than the app's parser — storing a verifier the device cannot
  read is the unopenable profile that check exists to prevent. Devices write it through
  `set_profile_pin`, never directly; a PIN change advances `profiles.updated_at` (deliberately
  *not* favorites-exempt). The wrong-PIN cooldown is **per profile, not per dialog** — in the
  dialog's state it reset on every Cancel, which made it decoration. Device-side: a locked *active* profile overrides the startup mode and
  withdraws Skip, the active profile isn't re-asked outside that boot, cloud verifiers are
  mirrored **with their names** in `LocalProfileStore.cloudPins` so an offline boot can still draw
  and unlock one, and manage-mode **delete is deliberately not behind the PIN** — it reveals
  nothing and is the only way out of a forgotten PIN on a local profile. Read
  [docs/cloud-sync.md](docs/cloud-sync.md) "Profile PINs" before touching any of it.
- The app boots into `ProfilePickScreen`, which self-decides via
  `shouldShowPickerAtStartup(mode, profileCount, activeProfileLocked:, hasActiveProfile:)` —
  single-profile installs boot straight to `HomeShell` unless the active profile is PIN-locked, or
  the device is **ownerless**: the state deleting the active profile leaves behind (empty
  baseline, nothing marked active — deliberately, so no snapshot is overwritten with state that
  isn't its own). The picker is the only thing that restores a snapshot, so short-circuiting past
  it there boots into an empty library that a relaunch cannot repair — `auto` with one profile
  left never opens the picker again. Ownerless is a **persisted mark**
  (`LocalProfileStore.ownerless`), never inferred from "is an entry drawn as active": an offline
  device can't draw its active cloud profile *and still holds its sources*, while a stale cloud
  `active_profile_id` (never cleared by switching to a local profile) would otherwise claim the
  empty baseline through both the boot short-circuit and `_selectProfile`'s identity shortcut.
  While it is set, `_check` marks no entry active at all. Delete-of-active also **adopts the sole
  survivor** when it is local and unlocked (`_adoptSoleSurvivor`); a locked or cloud survivor is
  left for the picker.
- **"Send diagnostics" is the one anon-role write path, so every bound on it is global.**
  `submit_diagnostics` (`..._diagnostics.sql`) is the only write RPC granted to `anon` — a
  session-less install holding just the publishable key — because requiring a session would mint a
  permanent `auth.users` row per submission (the ~1,900-anonymous-users bill, paid once already) and
  still bound nothing, since sessions are free to mint. **There is therefore no subject to meter**:
  256 KiB per body, **120 submissions/hour globally**, 2000 rows / 64 MiB, a 72 h eviction floor,
  30-day expiry swept lazily by the next writer and filtered on every read. The client trims
  oldest-first to fit (`DiagnosticsLog.asTextBounded`); the server recomputes `body_bytes` itself,
  never trusting the caller. The table is **insert-only**, enforced by a `BEFORE UPDATE OR DELETE`
  trigger that binds the **table owner** too and re-checks each row's own eligibility rather than
  trusting the transaction-local sweep flag — and it carries **no column `CHECK`s**, because a CHECK
  violation's "Failing row contains (...)" DETAIL would echo the whole log body. Reads are
  `support_list_diagnostics`/`support_get_diagnostics`, gated on a `support_readers` row seeded by
  hand from the dashboard: **empty = nobody reads anything**. A reader may also
  **delete** one report (`support_delete_diagnostics`, `..._diagnostics_delete.sql`, the panel's
  per-row Delete) — the promised *third sweep mode* rather than a loosening: a client can set the
  `iptvs.diagnostics_sweep` GUC all it likes and still holds no table privilege to delete with, and
  the `'support'` branch re-checks `is_support_reader()`, so a dashboard session (no JWT, no
  `auth.uid()`) is still refused and "the guard binds the table owner" survives. The `D-XXXXXX` code is an **identifier, not a bearer token** (no
  non-developer read path exists); the QR encodes the bare code, never a URL. Client-side the anon
  role comes for free — `supabase_flutter` falls back to the publishable key as the bearer when
  there is no session — so `submitDiagnostics` must never call `ensureAnonSession()`. The LAN
  fallback (`diagnostics_share_server.dart`) touches no backend: ephemeral port, one constant-time
  `/<32 hex>` route, `Host:` must be an IP literal (checked before the path, so the 403/404 split is
  not a path oracle), no CORS, `no-store`, ≤5 min, stopped on dispose and on background. The consent
  text is verbatim in `kDiagnosticsConsentText`, **Cancel holds default focus** (irreversible action,
  remote control), and there is no `TextField` *or* `SelectableText` on the route — the latter builds
  a read-only `EditableText`, the same D-pad trap. Read docs/cloud-sync.md "Diagnostics submission".
- Cloud writes are bounded by BEFORE-triggers on the tables (binding panel *direct* writes too)
  plus pre-mutation count/size guards in the push RPCs, and pushes are rate-limited DB-side —
  limits are sized ≥10x over a 250k-channel portal, and rejections are `iptvs: `-prefixed
  `check_violation` errors that never echo payload values. Every `SECURITY DEFINER` function pins
  `search_path = ''`. Last-write-wins timestamp authority is server `now()` — clients send no
  timestamps. `profiles.updated_at` is the whole-snapshot revision: source and metadata child
  mutations advance it through `touch_profile_snapshot_revision`, so destructive device pushes
  can detect intervening panel changes. **A favorites-only update is exempt** — `profiles_touch`
  preserves the revision when nothing but `favorites` moved, because favorites are device-owned
  (the panel never touches them) and automatic pushing would otherwise fire the "panel changed"
  overwrite warning constantly, training users to click through it. The child-revision path sets
  a transaction-local `iptvs.force_profile_revision` flag so its `updated_at`-only write is *not*
  exempt; both directions are pinned by `supabase/tests/15_profiles_favorites_revision.test.sql`,
  and the "still advances" cases matter most — a revision that silently stops moving disarms the
  guard. Client error surfaces (`friendlyCloudError`, panel `friendlyError`) must never
  render Postgres `details`/`hint` (CHECK-style "Failing row contains" leaks credentials).

## Category order

**`readCategories`/`readMediaCategories` order by `rowid`, which is the provider's own order —
never by `title`.** A fresh load shows `Source.categories()` (the provider's arrangement, the one
the user recognises) while the cached read used to re-sort alphabetically, so the pane silently
reshuffled between a forced refresh and the next app start — and once Favorites derived their
order from it (`favorites_order.dart`), the favorites list reshuffled too.

The **invariant that makes an implicit rowid sound is that these tables are never patched in
place**: `replaceLibrary`/`replaceMediaLibrary` delete the source's rows and re-insert the whole
list, in list order, in one transaction, so SQLite hands out ascending rowids along it. (The inserts are flushed in
bounded chunks inside that one transaction — `_libraryInsertChunk` — which stays order-preserving
only because the chunks commit in list order and the categories are flushed before the first row
chunk. Keep both when touching those loops.) A stored
`position` column would be a second copy of a number the table already has, bought with a
migration. **If a path is ever added that updates a category row in place, add the column
instead.** (`replaceMediaLibrary`'s paged `parentId != null` branch re-inserts categories without
deleting first, so `ConflictAlgorithm.replace` moves them all to fresh rowids — harmless, because
it rewrites the whole list in order.) Two non-hazards, recorded so they aren't re-litigated:
`VACUUM` renumbers rowids but rewrites rows *in rowid order*, so relative order survives (and
nothing here vacuums); a duplicate category id inside one payload collapses to the *later*
position, the same row the alphabetical read would have shown. Pinned by `persistence_test.dart`.

## Database migrations

`AppDatabase` is at `schemaVersion = 14` (v14: `favorites_outbox`, the pending local favorite
changes a cloud *delta* push sends — a favorite in the cloud but not locally is either "deleted
here" or "added there and not pulled yet", and `favorites` alone can't tell those apart; written
only by `setFavorite` (user intent), never by the pull, which mirrors through
`clearFavorites`/`setFavorites`; v9: `favorites` table, deliberately separate from
`channels`/`media_items` so a refresh never drops favorites; v10: `channels.archive_days` →
`Channel.hasArchive` / catch-up; v11: VOD playback positions / Continue Watching; v12:
`idx_prog_source_start(source_id, start)` on `programmes` for the source+time now/next lookup —
channel-scoped guide/catch-up queries keep using `idx_prog_lookup`; v13:
`idx_prog_now(source_id, start, stop, channel_id)`, the *covering* index for the now/next "now"
query — `stop` is in the index so the `stop > ?` term is decided without a table lookup per
candidate row). The two `nowNext` halves are index-pinned by design: "now" is served by
`idx_prog_now`, and "next" carries an explicit **`INDEXED BY idx_prog_lookup`** because the
planner otherwise picks `idx_prog_source_start` and sorts every future programme through a temp
B-tree (measured 952 ms vs 98 ms on a 960k-programme guide; `ANALYZE`, which production never
runs, picks the pinned index on its own). That pin is a hard dependency — dropping or renaming
`idx_prog_lookup` makes the query fail outright — so the v13 branch re-asserts it, and
`explainNowQueryPlan`/`explainNextQueryPlan` pin both plans in `persistence_test.dart`. When
changing the schema: bump `schemaVersion`, add an
`onUpgrade` branch, make new tables/columns idempotent (`CREATE TABLE IF NOT EXISTS`, the
`_isDuplicateColumn` guard) — **and keep every branch re-entrant**: there is no `onDowngrade`
handler, so an older build opened against a newer file silently re-stamps the version down
without undoing anything, and upgrading again re-runs the branches over a schema that already
has their changes. **Design trap:** upgrading from before v3 calls `_createMediaTables`,
which builds the *current* media schema, so later `oldV >= 3` ALTER branches are intentionally
skipped for those users — therefore **any table `_createMediaTables` doesn't create must also
have an `oldV < N` repair branch**, or fresh installs miss it (the v7 `external_metadata` bug:
created only in an `oldV >= 3 && oldV < 7` branch, fresh installs crashed on every metadata
query; v8 fixed it both ways). `AppDatabase.openAt(path)` is the `@visibleForTesting` seam used
by `test/persistence_test.dart`. Connection tuning lives in `onConfigure` (WAL, `synchronous =
NORMAL`, an 8 MB `cache_size`); `sqflite` runs it outside the migration transaction, which is
what makes `journal_mode` legal there. `temp_store` is deliberately left at the default —
`readChannels` sorts by `number, name` unindexed, so `MEMORY` would move an unbounded sorter
into RAM on a 250k-channel source. **Supported upgrades are the publicly shipped schemas only**
(8–12 → current; tag ranges in docs/validation-baseline.md), pinned by
`test/released_schema_fixtures_test.dart` — per released version: fixture → migrate →
pragma-based schema parity with a fresh install → seeded-data checks → stable second open. Keep
that suite green (and extend the fixtures) whenever the schema changes; pre-v8 branches are
best-effort dev-era repair paths outside the claim.

## Player (essentials)

`player_screen.dart` plays a resolved `StreamInfo` via `media_kit`, with native-HDR paths on
Android (`HdrPlayerActivity`: **ExoPlayer default**, **mpv fallback** only when ExoPlayer can't
decode the video — chiefly DV P5 on non-DV hardware, needing the vendored libdovi AAR — **or the
audio**, see below), Windows (native
HWND surface, mpv d3d11 — for HDR; a same-channel **SDR** preview→fullscreen stays on the embedded
texture for a seamless handoff via `preferWindowsEmbedded`, escalating embedded→native once on
PQ/HLG detection, the same SDR-embedded/HDR-native split Linux uses), and iOS (**implemented,
on-device validation pending** — a presented `UIViewController` owning an `AVPlayerLayer`, the
`HdrPlayerActivity` analogue: **AVPlayer default** for real HDR/PiP/AirPlay, **libmpv via
`media_kit` fallback**, always SDR on iOS, for containers AVFoundation refuses; see docs/ios.md
and docs/player.md "iOS"). Linux: embedded
`media_kit_video`/libmpv (with the shared Flutter
overlay) is the default fullscreen path, and a host-discovered (not bundled), version-gated
(>= 0.40, 0.41 recommended) native mpv window with an IPTVS-specific GPU/OSD Lua overlay is used
**only for an HDR stream on Wayland** (X11 has no HDR output path, and SDR gains nothing from the
non-adoptable native process) — same-channel-preview HDR is decided ahead in `_openLivePlayer`,
otherwise `PlayerScreen` escalates embedded→native once on PQ/HLG detection. Other platforms:
embedded `media_kit_video`, HDR tone-mapped to SDR.
**Read docs/player.md before touching playback, preview, or overlay code.** Non-negotiables:

- **Renderer: Impeller everywhere except a runtime SoC denylist (RTD2875P → Skia GL).**
  `player/RendererPolicy.kt` (pure, `RendererPolicyTest`) matches `Build.SOC_MODEL` **exactly**
  (case-insensitive after trim; API 31+, null below) against a one-entry denylist and
  `MainActivity.getFlutterEngineFlags()` — the single override, and the only hook that reaches
  `FlutterLoader.ensureInitializationComplete` for how this app starts its engine (Flutter 3.50
  moved it there from the deprecated `getFlutterShellArgs()`) — adds
  `--enable-impeller=false`. Precedence: an `EnableImpeller` **manifest** entry wins and this
  contributes nothing (so `renderer-test-apk.yml` and a future Impeller-pinned A/B aren't
  defeated, and two contradictory `--enable-impeller=` values can never meet), then the debug-only `--ez iptvsForceSkiaGl true`, then the denylist, then
  Impeller. The decision is read back at boot over `iptvs/device` (`renderer`), logged once as
  `renderer=… reason=…`, and set as the Sentry `renderer` tag on **both** the Dart scope (synced
  to Java by `enableNdkScopeSync`) and in `NativeCrashScrubber`'s `beforeSend`. **A report about an
  earlier process** (tombstone, ANR exit record, cached NDK envelope — all sent by the *next*
  launch) is tagged from that process's own `pid renderer` record (`crash/RendererHistory.kt`), or
  left untagged — never with the uploader's renderer, which is how 0.1.78's IPTVS-C read
  `skia-gl`. **Flutter-upgrade caveat:** the opt-out is deprecated and Flutter says it will
  go away — when it does this silently stops working while still reporting `skia-gl`, so re-check
  `FlutterEngineFlags.ENABLE_IMPELLER` (`io.flutter.embedding.engine.flags` since 3.50; still
  present, still `allowedInRelease`), that the hook is still the one the delegate calls, and the
  matcher test on **every Flutter bump**. The engine's own logcat says which renderer won: an
  honoured opt-out prints `[Action Required]: Impeller opt-out deprecated.`, Impeller prints
  `Using the Impeller rendering backend`. Detail + the on-device confirmation still owed:
  docs/player.md "The Flutter renderer".
- **Windows handoff: set `wid` before `vo`** in `_configureNativePlayer`, or mpv flashes a stray
  top-level window.
- **Windows: the runner sizes mpv's VO window itself** (`ResyncNativeVideoRenderer`) — never rely on
  mpv's `--wid` parent hook. mpv reaches `ResizeBuffers` only via a real `WM_SIZE` on its child HWND
  (`VO_EVENT_RESIZE`), and its `EqualRect` early-out never revisits a size it missed: a dropped edge
  left a `1920x1080` surface with mpv's child at the pre-fullscreen `1264x681`, painting the top-left
  with black around it, permanently. The post-transition passes additionally **force** a `WM_SIZE`
  (1px step) even when sizes agree, covering the sibling failure where `resize()` abandoned a
  swapchain resize mid-frame — same symptom, and undetectable from Dart (`osd-dimensions` reads
  `vo->dwidth/dheight`, already correct there). A repaint-level "VO refresh" fixes neither.
- **Android preview and fullscreen share one engine** (`SharedEngine` adoption) — only one
  provider connection ever exists (single-connection accounts); the Activity never releases an
  adopted engine and **hands it back in `finish()`, not `onDestroy`** (Dart's return leg runs as
  soon as the result arrives, and `onDestroy` can lag seconds on a TV box — a zapped return's
  stop/open used to land on a still-adopted engine and leave the preview black), and the preview is never paused around the *adopted* handoff. But **any
  *non*-adopted fullscreen (last-channel zap, EPG-grid play) must silence the running preview** in
  `_openLivePlayer` — even one previewing a *different* channel — or its audio doubles up behind the
  new pipeline: a same-channel preview is *paused* (resumed on return, `pausedPreview`), a
  different-channel one is *stopped* (`stoppedPreview`, releases the 2nd connection; not restarted).
  **iOS's AVPlayer↔mpv engine switch is a cross-engine case of the same rule: stop + re-resolve,
  never pause** — a paused media_kit engine still holds its provider connection, and accounts are
  single-connection, so pausing across a Dart↔Swift handoff would double-connect exactly like an
  unpaused different-channel preview would.
- **The preview→fullscreen handoff's *return* leg has its own liveness watch, in the engine.**
  `ExoPlayerEngine.attachPreviewSurface` arms `previewFrameWatch`: no frame within
  `PREVIEW_NO_FRAME_REBUILD_MS` (3 s, sized like the forward leg's `HANDOFF_NO_FRAME_STALL_MS`
  and for the same IDR-wait reason) triggers **one** `rebuildVideoDecoder`, then a log-only
  verify pass. It lives in the engine rather than in `HdrPlayerActivity` because the Activity —
  which owns the forward leg's `FrameLivenessWatch` and its ticker — is finishing by the time the
  return leg runs, so the return leg had no watchdog and no recovery at all. Coming back is the
  same output-surface transition as the claim, on the same hardware that re-instantiates a codec
  for one, and a `setOutputSurface` that produced no frames left the preview black
  **permanently**, with nothing in the log but silence where a `first frame sinceReattachMs=`
  should be. Found on a stream that changed codec mid-session (HEVC→H.264 across a `kind=ended`
  reconnect), so the codec handed back to the preview was one created against the *Activity's*
  SurfaceView — nothing channel-specific, and any reconnect during a long fullscreen session
  reaches it.
- On a TV remote the preview is **deliberate and locked**: only OK (or a pointer tap on the row)
  starts/switches it; D-pad focus movement never does. The preview engine is stopped when the app
  backgrounds or exits. A second OK **while that same channel's preview is still resolving waits
  for the in-flight resolve and then goes fullscreen** (`decideChannelPlayAction` →
  `LivePreviewController.pendingStart`) — it must never fall through to "start a preview", which
  superseded the in-flight `create_link` with a second one and reloaded the running shared engine:
  the visible stream reload behind the Android TV "it reconnects when I go fullscreen" reports.
- **The live chrome is one layout on every surface that draws its own overlay.** Where the VOD
  scrubber sits, live gets a three-row EPG strip (programme title + `HH:mm – HH:mm`, progress bar,
  `Next · HH:mm – HH:mm · title`); LIVE is a **top-bar badge**, and the badges read source, LIVE,
  resolution, HDR, fps, clock — in the compact labels every native uses (`1080p`, `HDR10`, `50fps`,
  **nothing** for SDR; Dart's pure `resolutionBadgeLabel`/`hdrBadgeLabel`/`fpsBadgeLabel`/
  `sourceBadgeLabel`/`playerClockLabel`). **Control buttons are one geometry across the surfaces**
  — 44x40 r12 in the Flutter pointer metrics (`EmbeddedOverlayMetrics`) and the Windows GDI overlay
  (`kNativeButtonWidth`/`kNativeButtonHeight`/`kNativeButtonRadius`), 44dp on Android
  (`PlayerDimens.ButtonSize`); a text button picks its own width, never its own height. The GDI
  overlay additionally draws text with **`ANTIALIASED_QUALITY`, never ClearType** — it is a
  per-pixel-alpha layered window, where ClearType's subpixel filter leaves colour fringes it never
  writes alpha for (docs/player.md "Windows"). The jump-to-live-edge control is a plain text chip reading
  **"Go to live"** on every surface — never "LIVE", which duplicated the status badge greying beside
  it — and it **hands focus to play/pause before it disappears** (it is the one control that removes
  itself while focused; on a D-pad that stranded the remote until Back). Android Compose, iOS UIKit,
  the Windows GDI overlay, the Linux Lua OSD and the shared Flutter `EmbeddedPlayerControls` must all
  agree — the two Windows surfaces show the same channel to the same user, chosen only by whether
  the stream is HDR. The Lua OSD is pinned by `linux/mpv/overlay_layout_test.lua` (headless ASS
  render, run in CI with `luac5.1 -p`) — the only thing that executes that script outside a
  Wayland+HDR session. **The in-player zap banner is a fifth thing all four surfaces must agree
  on**: an identity run (channel number · name, or an accent digit readout mid-entry, or a transient
  message/position-of-total), plus the same live EPG strip, in the same bottom-bar slot — reusing the
  bar's own drawing rather than a layout of its own (`ZapBannerState`/`_zapBanner` in Dart,
  `PaintZapBanner`/`DrawChannelIdentityRow` in the Windows GDI overlay, `draw_zap_banner` in the Lua
  OSD, `ZapBanner` in Compose). **The banner shows the cursor's channel and guide; the bottom bar
  shows the playing one** — a held key's acknowledgement has to be ahead of what is actually on
  screen, and reading the playing channel's fields there would show yesterday's channel through the
  banner during a fast scan.
- **Overlay Back is owned by the root `onPreviewKeyEvent`** (not the `BackHandler`) so a focused
  control can't eat the first press to clear its highlight; single-press peels menu→info→hide→exit.
  **Every surface answers that same ladder**, including the shared Flutter overlay
  (`EmbeddedPlayerControlsState.handleBackPeel`, which used to peel the info panel *only* — so Esc
  with the chrome up left the player outright) and, natively, the Windows HWND surface
  (`windows/runner/player_back_policy.h`, where Escape used to exit outright from any state; it
  carries no quick-list rung, because the key ring claims that press first). The Flutter menu
  rung is the Navigator's, since the track menus are modal routes that answer Escape themselves. The route's Escape binding is the one key
  binding that must **not** reveal the chrome first, or the hide rung would undo the reveal and
  the exit rung would be unreachable. The on-screen back arrow still exits directly.
  Relies on predictive back staying **off** (no `enableOnBackInvokedCallback`). Live channels get a
  **favorite star**, and it is in **one slot on every surface**: the control row, immediately right
  of "Go to live", at that row's ordinary button size (Kotlin `RightCluster`, iOS `clusterStack`,
  the Windows GDI `BottomLayout::favorite`, the Flutter `cluster`, the Lua OSD). **The quick-list
  opener has one slot the same way**, so the rule is a two-control one: the same row, the opener
  immediately *left* of "Go to live" and the star immediately *right*, both at ordinary button
  geometry, on every surface, the opener drawn only when the stream is **live and zap is
  enabled** (Android `EXTRA_ZAP_ENABLED`, Windows `zapEnabled` on `setControlState`, Flutter
  `zapEnabled`, Lua the presence of the pushed `quickList` block — all fail closed). It is tinted
  by nothing (it opens a panel; it isn't state) and is a focus stop like the star. It is the only
  way a mouse or a finger reaches the list. **Windows' opener toggles** (`zap:list`/`zap:close`,
  the only mouse-only way to close a panel that isn't a hit target) because that surface keeps
  its chrome up over the list; Android, Linux and the Flutter overlay only **open**, since
  opening stands their chrome down and takes the button off screen. Each surface draws its own
  icon set's bulleted-list glyph. The keyboard half is `GUIDE` **and `G`**, which every desktop
  surface binds (the Windows key ring, the Lua OSD's `g`, and the shared Flutter overlay's `keyG`
  — no PC keyboard has a `GUIDE` key, and Windows SDR live lands on that overlay). Windows/Flutter/Lua
  used to draw it in the top bar among the badges at three different sizes. The accent tints the
  *glyph*, never the button, whose filled state means focus. The native one round-trips state via
  Intent extra + a
  `RESULT_FAVORITE` reply on close (no live channel from the Activity to Dart).
- **Buffer depth is a per-source preset, and only the *sustained cushion* moves between the
  presets.** `settings['bufferPreset']` (`low`/`normal`/`high`/`max`, absent = normal; labelled
  Small/Normal/Large/Extra large) reaches ExoPlayer
  as a name on the native `open` payload — its `LoadControl` is a build-time argument, so
  `SharedEngine` rebuilds the engine when the preset changes, exactly as it does for changed
  headers — and mpv as **`cache-secs` only**, layered over `kLiveMpvOptions`
  (`player/buffer_preset.dart`, applied on the embedded, preview, Windows-native, Linux-native and
  Android-fallback paths). `demuxer-max-bytes` is deliberately left alone: media_kit already owns
  it via `PlayerConfiguration.bufferSize`, and this app sets it *per surface*, so driving it from
  the preset would override two deliberate different choices with one — and retune the VOD cache
  (sized for seek smoothness) from a control whose UI talks about stability.
  **The start gates deliberately do not move:** what absorbs network variance once playing is
  `min`/`maxBufferMs`, while the gates decide how long a zap stares at black — and they cannot
  rise far anyway, because a stream below the resume threshold sits in `STATE_BUFFERING` and
  `ReconnectPolicy.STALL_RECONNECT_MS` (8 s) of that reloads the source, so the 4x margin caps the
  resume threshold at 2 s. `normal` keeps the previously hardcoded *durations* on both engines (the
  mpv map is *empty*).
  **Every preset above `low` caps the buffer in *bytes*** (`ExoBufferPolicy.Durations.
  targetBufferBytes`): `normal` 48 MiB and `high` 64 MiB with `prioritizeTimeOverSize: true`
  (wave 2), and `max` 64 MiB with `false`. With media3 judging "full" by duration alone, a ceiling
  is bounded only by duration x bitrate. A provider that sends a connect backlog fills it at once,
  which on a high-bitrate channel is an OOM on a 2 GiB TV box rather than a deeper buffer.
  `low` stays `C.LENGTH_UNSET` + `true`. `ExoBufferPolicyTest` pins the rule forward: every preset
  above `low` caps its bytes, and only one deeper than `high` may stop prioritising time. An older
  build parses `max` as `normal`.
  iOS takes the same name on the same payload and applies it as
  `AVPlayerItem.preferredForwardBufferDuration`, held on the engine (not passed to `load`) so a
  reconnect or "Go to live" keeps it — a preset that survived only the first open would revert to
  automatic buffering on exactly the flaky link it was raised for. **`normal` leaves that property
  unset on purpose**: AVFoundation's default (0) means "the player chooses", and writing a concrete
  duration in its place would change the default install while claiming to preserve it — the same
  reason the mpv map for `normal` is empty. `ExoBufferPolicyTest` asserts every invariant for
  **every** preset, which is the point now that the durations are user-selectable.
- **The aspect cycle is Fit → Fill → Stretch → 16:9 → 4:3, and `Fill` ≠ `Stretch`.** Fill *crops*
  to fill and keeps the picture's shape (`RESIZE_MODE_ZOOM` / mpv `panscan=1.0` /
  `.resizeAspectFill` / `BoxFit.cover`); Stretch *distorts* to fill and keeps every pixel
  (`RESIZE_MODE_FILL` / mpv `keepaspect=no` / `.resize` / `BoxFit.fill`). Every mode restores
  `keepaspect` explicitly, because the modes are cycled and leaving Stretch must undo it.
  **The cycle is shared, not per-surface** (`player/aspect_mode.dart` — `kAspectModes`, pinned by
  `test/aspect_mode_test.dart`; it used to be private to `_PlayerScreenState`, so Kotlin and Swift
  were pinned and Dart was not). **The default is the container's shape, not the app's taste:**
  `defaultAspectModeIndex({container})` picks **Fill on a television** — a fixed 16:9 panel that
  never rotates and usually matches the content, where Fill and Fit are indistinguishable and
  differ only on 4:3 material — **Fit on a desktop**, whose window is whatever shape it was dragged
  to, so Fill would crop continuously and by an amount that changes as it is resized, and on a
  **handset/tablet whatever the window's own shape asks for**. That last one is the correction: a
  phone *rotates*, nothing pins the player to landscape, and in portrait Fill opened on a vertical
  sliver of the middle of the frame. The window's aspect is tested against `kFillMinContainerAspect`
  (4:3 — the narrowest shape TV material was authored for; above it Fill trims, below it Fill
  discards), so landscape still opens Fill and portrait and near-square foldables open Fit. The
  container is read from `PlatformDispatcher`'s view, **not a `MediaQuery`**, because the player
  resolves its mode in a `late` field initialiser that runs before the first build; an unreadable
  window **fails to Fit**, which shows every pixel. A stored choice still wins over all of it.
  Kotlin's and Swift's `Fill` initial values are the **seedless fallback**, not a second copy of
  this rule — every native open carries `aspect` on its payload — and are kept equal to each other
  so the two native surfaces can't disagree when neither was told. It keys off
  `isTelevision`/`Platform`/the window, **never off which rendering surface is in use**: on Windows
  the native and embedded surfaces are chosen purely by HDR, so keying off the surface would frame
  the same channel differently depending on its dynamic range. **The choice persists**, per source, in
  `settings['aspectMode']` (`SourceConfig.aspectModeLabel`, saved by
  `channel_list_screen._persistAspectMode` against the *owning* config, so a cross-source favorite
  stores against its own provider) — a broad key, not a secret, riding the existing blob. It
  round-trips through the native players too (`EXTRA_ASPECT` in, `RESULT_ASPECT` out on Android),
  so a change made in the native overlay persists exactly like one made on the Flutter side, and a
  label this build doesn't know is dropped rather than stored. The Windows native surface's
  initial `panscan`/`keepaspect`/`video-aspect-override` are **derived from the resolved index**,
  not hardcoded — they are halves of one statement, and the chip previously said "Fill" while
  the embedded surfaces rendered letterboxed; all three because a restored index can be `16:9` or
  `4:3`, which only the override expresses. `RESULT_ASPECT` comes back for **VOD too**, unlike the
  favorite beside it. The
  **embedded** surface is framed by Flutter (`Video(fit:)`), not by the mpv properties, so
  `AspectMode` carries both — the two surfaces swap on one machine on HDR alone, and framing must
  not change with a stream's dynamic range. iOS offers the three that map onto `videoGravity`
  exactly; 16:9/4:3 would need a hand-computed layer transform (docs/ios.md). Android's player
  theme sets `windowLayoutInDisplayCutoutMode=shortEdges` so video reaches into the notch — safe
  only because the Compose overlay insets itself with `safeDrawingPadding()`.
- **Live delay is measured per session, and it is what makes "Go to live" appear** (wave 1 of
  the live-latency work; docs/player.md "Live latency").
  - `LiveLatencyTracker` (Dart `player/live_latency.dart`, Kotlin `LiveLatency.kt`, Swift
    `LiveLatency.swift`, one spec, six shared parity vectors) baselines on first media progress,
    then banks `max(0, dWall − dMedia)` per tick. **No cap on `dWall`**: a pause, stall or
    background gap *is* lag. A media jump re-anchors and adds nothing.
  - `liveSynced` now means "at the live edge": the old pause rule **or** drift ≥ 30 s, **latched**
    until a reset (load, reconnect, zap, golive, engine, claim), because the chip removes itself
    while focused. It used to be pause-only, so a stream that drifted through rebuffering showed a
    green LIVE and no chip.
  - Badge `LIVE` / `LIVE -1:23` (**ASCII hyphen-minus**) and a live-only `Live delay` info row
    (`1:23 · buffer 24s`), the same on all five surfaces.
  - Android's Activity and iOS's controller compute their own. **Dart computes for every
    media_kit surface and Linux native mpv**, and pushes preformatted `liveDelayBadge` /
    `liveDelayInfo` to Windows and Linux, whose renderers print only. iOS ignores Dart's
    `liveSynced`. Previews measure nothing.
  - **Wave 2: the delay counts the provider's connect backlog** (`delay = backlog + drift −
    credited`, a lower bound; `backlog = max(ahead + credited − drift)`). Providers send a backlog
    faster than real time at connect and playback starts at its oldest frame, so a smaller
    readahead does **not** reduce delay; never "fix" delay by shrinking a buffer. Credit grows only
    through a verified skip or a sample marked `catchingUp`. S1–S5 parity is asserted identically in
    Dart, Kotlin and Swift.
  - **Removing it:** on mpv, "Go to live" is an **in-cache skip** (`live_trim.dart`). It verifies
    after 300 ms and otherwise falls back to the unchanged reload; it's suppressed while
    reconnecting, zap settling, escalating, un-baselined or paused, and never automatic. ExoPlayer
    can't seek inside a live buffer (any seek restarts the load), so Android uses **1.05x
    catch-up** (`CatchUpPolicy`, owner-approved). It runs only above the preset's `minBufferMs +
    10 s`, with every veto forcing 1.0 (including passthrough audio, the handoff window and HLS), a
    read-back, and a reset to 1.0 at handback so the preview never runs fast. A backlog delay
    latches the chip only where the surface can trim (mpv); on ExoPlayer and iOS it's shown, not
    offered.
  - **`reconnect_streamed=0`** for live, in Dart and Kotlin alike. A close-delimited live body makes
    FFmpeg retry a spent per-connection token, or splice older backlog in. The watchdog's
    re-resolving reload owns live recovery.
  - ExoPlayer `normal`/`high` carry byte caps (48/64 MiB); durations unchanged.
- **Live auto-reconnect reloads the source** (capped backoff, "Reconnecting…" indicator); VOD
  keeps the manual error/Retry overlay. **A stall is three shapes on Android, not two:** buffering,
  ended, and **playing-but-not-rendering** — `isBuffering`/`ended` are the engine's own *claims*,
  and a decoder re-instantiated across the preview→fullscreen surface swap sits in `STATE_READY`
  reporting `isPlaying` with nothing on screen, so every flag read healthy and the freeze was
  permanent *and* unlogged. `FrameLivenessWatch` (pure, in `ReconnectPolicy.kt`) samples
  `PlaybackEngine.renderedFrameCount` on the existing 500 ms tick; `-1` (mpv, audio-only channels),
  any non-healthy state, **a decoder whose `droppedBufferCount` is climbing *inside the handoff
  window*** (dropping frames means decoding them — alive but behind, and the rebuild that window
  arms cannot make a decoder faster; **outside** it, dropping every frame is a frozen picture that
  a reload genuinely fixes, so it must still escalate), and **a counter never seen to advance** are
  all **inert**, never a stall —
  that last one because a counter that never moved can't be told apart from a decode path that
  doesn't report one, and a stream rendering *nothing* is a buffering stall the older watchdog
  already owns. **The one exception is the adopted handoff, where the proof already exists:** the
  Activity calls `armHandoff(now, renderedFrameCount)` when it adopts, because those frames were
  drawn by that same renderer moments ago — without it, a handoff that freezes the decoder *before
  its first frame* stays inert forever (measured: 11.2 s of black ending in the user pressing Back).
  **Inside the handoff window there are two clocks:** `HANDOFF_NO_FRAME_STALL_MS` (3 s) until the
  claimed surface draws a frame of its own, and `HANDOFF_POST_FRAME_STALL_MS` (1 s) once it has,
  because a live stream that drew a frame a second ago and claims to be playing unbuffered has
  drawn twenty-five more. The ticker drops to `HANDOFF_POLL_MS` (125 ms) while `inHandoffWindow`
  so 1 s is eight samples, not one gap. **Both clocks are deliberately generous, because the two
  errors are not symmetric.** They were 1.5 s / 500 ms, sized from a single healthy claim that drew
  in 251 ms — and an Amlogic set-top box then fired a *spurious* rebuild on two consecutive opens
  of the same 1080p channel: one at 1576 ms against a first frame that legitimately landed at
  `sinceClaimMs=1830` (first-frame latency after an output-surface switch is a wait for the next
  IDR — a whole GOP on broadcast MPEG-TS), one at 502 ms against `dropped=0 skipped=0 toKeyframe=0`,
  a decoder in no distress at all. Each false rebuild costs another codec release, another IDR wait
  and a dropped-frame catch-up against a still-running audio clock — i.e. it *is* the "black screen
  going fullscreen, then the picture runs behind the sound" report. A false **negative** costs only
  latency: `armHandoff` leaves `sawProgress` set, so the ordinary 6 s `NO_FRAME_STALL_MS` clock
  still catches the freeze once the window closes. Nothing goes undetected — it is decided later.
  Keep `HANDOFF_WINDOW_MS` clear of both clocks summed, or the window closes before its own
  recovery can run (`ReconnectPolicyTest` asserts it).
  **The frame counter must be read through `ExoPlayerEngine.videoCounters()`**, which calls
  `DecoderCounters.ensureUpdated()` — the fields are plain `int`s written on the playback thread and
  the entire stall decision is "this number did not change between polls", so without that barrier a
  stale read is indistinguishable from a wedged decoder. Never read `player.videoDecoderCounters`
  directly. **"Has drawn" comes from the renderer
  (`onClaimedSurfaceFirstFrame` → `markHandoffFirstFrame(now)`), never from the frame counter** — the
  counter is surface-agnostic and the claim is deferred, so preview frames would trip the short
  clock on a healthy handoff and rebuild (then reload) a working decoder. `markHandoffFirstFrame`
  also restarts the progress clock at that frame, because the post-frame clock means "drew, then
  stopped" and must be measured from the frame rather than from the last counter movement (which
  during a deferred claim is preview frames on the old texture).
  `attachOwnSurface`'s `playerView.player = null; … = player` is **not** a spare output transition
  and must not be replaced with a direct `setVideoSurfaceView`: `attachPreviewTexture` already
  nulled it, so the first line no-ops — and dropping the second leaves PlayerView player-less with
  its shutter closed over a rendering decoder (permanent black), plus no aspect resize or subtitles.
  Both clocks run for `HANDOFF_WINDOW_MS`
  (5 s) after the claim, and inside that window the **first recovery is a local decoder rebuild, not
  a reload** (`tryHandoffDecoderRebuild` → `PlaybackEngine.rebuildVideoDecoder` → a custom
  `PlayerMessage` making `HdrMediaCodecVideoRenderer` do `releaseCodec()` +
  `maybeInitCodecOrBypass()` — verbatim what media3 does for itself on a device it *knows*
  mishandles `MediaCodec.setOutputSurface`, decided by evidence instead of by a device list this
  chipset isn't on). One attempt, then the ordinary reload: a reload spends a provider round trip,
  the whole buffer and a second connection to replace the one thing that broke, and the evidence
  says only the decoder did (same URL, same surface, minutes of clean playback after).
  The Activity also reports surface-claim
  mode/wait, first-frame latency, stream shape, reconnect `kind=` + frame tallies
  (`rendered/dropped/toKeyframe/skipped/inits`, which separate "throwing frames away to catch up"
  from "stopped emitting"), re-resolve outcome and engine
  swaps into the **exportable** log — everything after `adopted=…` used to be silent, which is why
  a handoff report could arrive looking healthy. Keep that relay credential-free (docs/player.md).
  Four independent watchdogs (Kotlin for Android native;
  Dart for Windows/embedded; Dart-over-IPC for Linux native mpv; Swift for iOS native), sharing one
  timing policy (`reconnectMinGapMs`, mirrored by Kotlin `ReconnectPolicy` and Swift
  `ReconnectPolicy`). **All four now re-resolve before reloading** (Stalker `play_token`s are
  single-use, so retrying the same URL a portal already killed can never reconnect) — Android's
  and iOS's reload each go through a single-flight re-resolve gate shared with their own "Go to
  live", so a reconnect and a manual go-live can't both fire overlapping `create_link` calls.
  iOS's live watchdog is additionally inert before the stream's first frame: a stream that never
  starts hands off to the mpv fallback at 10s (`PlaybackStartBackstop`) rather than reconnecting on
  the usual 8/16/24/30s cadence. A **clean server-side EOF** maps
  to media_kit `completed=true`/`buffering=false` — invisible to the buffering-gated stall poll —
  so live treats `completed` as a drop (`shouldReconnectOnCompleted`; VOD completing stays a
  legitimate end), and the preview auto-restarts its own channel on EOF, capped by the same
  policy (`reconnect_at_eof` must stay out of `kLiveMpvOptions` — it hangs HLS on FFmpeg 8).
  **That EOF must be a *level*, not an edge** (`_endedPending`): the listener is edge-triggered
  while `reconnectMinGapMs` is not, so an EOF arriving inside the 8 s window was dropped and
  never reconsidered — the poll read `_buffering`, which is false at EOF — leaving the stream
  dead with no indicator. The poll now treats `_buffering || _endedPending` as stalled with
  **threshold 0** for ended (`shouldReloadStalledLive`), mirroring Android's sticky
  `PlayerUiState.ended`; the flag clears only when a reload really fires (or on `_goToLive`/a
  zap reset). **Who closed it is logged ahead of when the picture ran dry**: mpv surfaces write
  `live upstream ended ahead=…ms` off `demuxer-cache-state.eof` (`upstream_eof.dart`) and Android
  writes `stream source eof sinceLoadMs=… ahead=… played=… bytes=…` off media3's
  `AnalyticsListener.onLoadCompleted` on a **progressive** period (`StreamEofPolicy`: live only,
  **`DATA_TYPE_MEDIA` + `TRACK_TYPE_UNKNOWN` + an item `Util.inferContentType` calls progressive**,
  capped per load — the track type alone was wrong, because an HLS/DASH *manifest* and every live
  *playlist refresh* also complete as `TRACK_TYPE_UNKNOWN`, so 0.1.81 read each one as the body
  closing and pre-resolved against an **open** stream), with `ahead=`
  now on Android's `live reconnect` line too. The mpv one is diagnostics-only and changes no
  threshold; Android's is now also an input (below). The reconnect log line carries
  `kind=ended|buffering|error` (Android's `stallKind`
  vocabulary) and `ahead=<ms>` buffered at the decision, so an export can tell a cushion never
  built from one built and drained.
  **On Android that source EOF now does work: it *permits* a pre-resolve of the next locator,
  requested once the remaining cushion is nearly spent rather than at the EOF itself**
  (`PRE_RESOLVE_AHEAD_MS`, 10 s; `player/LiveFastReconnect.kt`, pinned by
  `LiveFastReconnectTest`) — a request fired at the EOF of a provider whose backlog drains for
  20+ s would otherwise go stale waiting for a reload that doesn't need it yet (`path=resolve
  ageMs=32089` in a 0.1.81 export). A provider that sends a connect backlog closes the body ~6 s in
  and the buffer hides it for another ~20 s, so by the time `kind=ended` fires there has been ample
  time to mint the next link — and `ENDED_RECONNECT_MS` (2 s) plus a `create_link` round trip were
  being spent *after* the picture had already frozen. The Activity stores the pre-resolved locator
  — or, on a fullscreen session where a stitched handover (below) is already parked waiting for
  one, hands it straight to the splice instead, never both — and, on a clean drop with a **fresh**
  one in hand (`FRESH_MS` 30 s, now comfortable margin over the 10 s trigger rather than a tight
  fit to backlog depth), loads it on the deciding tick: no threshold, no round trip. It is an
  **additional** path — no existing reconnect constant moves, and a stall, a forced error
  reconnect, an mpv fallback or a stale/absent locator all take today's path unchanged. Invariants:
  one locator at a time, **consumed or discarded by every reload** (`play_token`s are single-use),
  discarded on zap / Go-to-live / fallback / finish, only ever requested *after* the body has
  closed (so no second connection is ever implied), and backed off for the session after
  `MAX_CONSECUTIVE_FAILURES` (3) pre-resolved reconnects that each died inside `FAILURE_WINDOW_MS`
  (8 s). Lines: `live pre-resolve requested sinceLoadMs=… ahead=…`, `live pre-resolve ready
  ageMs=… ok=…`, `path=preresolved|resolve ageMs=…` on the reconnect line, and `live pre-resolve
  disabled failures=… playedMs=…`. The Dart/media_kit/mpv and Swift watchdogs are deliberately
  **unchanged** — the evidence is Android-only, one variable at a time (docs/player.md "The
  pre-resolved reconnect").
  **The stitched handover (Android) pre-empts auto-reconnect when armed**, so a provider's link
  rotation costs nothing visible at all. `StitchingDataSource` wraps the engine's own live
  `DataSource` and, when the body ends, splices the next pre-resolved link onto it instead of
  letting ExoPlayer's load complete — one player, one decoder, one audio sink throughout, by
  construction. Armed only when: the provider has been *proven*, this session, to rotate its
  locators (never assumed from provider kind); the session is fullscreen (never the preview); and
  the body is the live stream's own progressive content at position 0 of the item's own URL.
  Unarmed, or a link `TsSplicer` can't handle, is a byte-for-byte delegate — the shipped path is
  untouched. Every candidate is verified before one byte reaches the extractor; any rejection
  closes the candidate and returns `END_OF_INPUT`, and today's reconnect takes over exactly as
  before. The candidate opens only after the old body has closed and is closed again before
  `END_OF_INPUT` is returned (never two connections); its deadline (`STITCH_ABORT_AHEAD_MS`, 3 s of
  remaining cushion) is strictly above `MAX_BLOCKING_CALL_MS` — a connect plus the wait for the
  response head, 1 s each — which is what keeps that ordering and still lands a failed handover's
  stream in `STATE_ENDED` rather than `STATE_BUFFERING`, and the loader carries
  `PRE_COMMIT_BUDGET_MS` (4 s) of its own so the whole pre-commit phase, **open included**, is
  bounded (nothing can poll a blocking call). **Short timeouts are a property of being a
  *candidate*, never of a committed link**: a promoted one rebuilds media3's 8 s read timeout by
  retrying (`POST_COMMIT_READ_TIMEOUT_MS`), or an ordinary Wi-Fi hiccup the shipped path absorbs
  would become a load error retrying a spent token. A commit also **adopts the spliced locator as
  the session's `url`/`headers`** — the mpv fallback, `ResolveAgainReply` and the `refreshed`
  comparison all read them. Every loader→main report carries its coordinator session and is
  dropped when stale (`StitchCoordinator.isCurrent`); the fail-safe re-ask runs only after a
  fallback that actually **spent** a locator, never for
  `cancelled`/`same-url`/`resolve-failed`/`disabled` — a cancelled handover's replacement stream
  has an *open* body, and the EOF gate exists precisely because a `create_link` against one can
  kill it. A zap clears the rotation proof, both failure streaks and the stand-down latch
  (`resetForZap`): a verdict about provider X says nothing about Y. Read docs/player.md "The
  stitched handover (Android)" before touching `TsSplicer`, `StitchCoordinator` or
  `StitchingDataSource`.
  **One engine must never carry two live watchdogs.** The embedded seamless handoff
  (`decision.adoptsEmbeddedPreview`) builds the route with `existingPlayer: _preview.player`, so
  `LivePreviewController.adoptedByFullscreen` is set around the push and makes the preview's EOF
  recovery inert (`previewOwnsEofRecovery`) until the route pops. Without it a single clean EOF
  reopened the player twice *and* re-applied `setVolume(muted ? 0 : 100)` from the preview's
  remembered mute — a hover-started preview came back from a reconnect silent, and a
  single-connection provider saw two overlapping `create_link` calls. Live
  reloads **re-resolve** via
  `PlayerScreen.resolveAgain` when wired (Stalker `play_token`s are single-use — a stale URL can
  never reconnect after a portal-side kill).
- Playback headers go to both `Media(httpHeaders:)` and mpv `user-agent`/`referrer` properties;
  all playback logs go through `_logPlayback` (redacted). mpv's `http-header-fields` is a
  comma-parsed list — never naively join it: Linux sends a native JSON array over IPC, Android
  encodes items with mpv `%n%` raw-length quoting (`MpvOptionEncoding`).
- Both media_kit and the libmpv AAR ship `libmpv.so` — `jniLibs.pickFirsts` must keep the
  libdovi/libplacebo one.
- **Undecodable *audio* is an mpv fallback reason, not just undecodable video.** An audio track
  with no `MediaCodec` is deselected by `DefaultTrackSelector` **silently** — no error, no state
  change, picture and no sound (DVB MP2 on a phone). `ExoPlayerEngine.onTracksChanged` therefore
  also runs `detectUnsupportedAudio`, and `onUnsupportedVideo` is now
  **`onUnsupportedStream(reason)`** (`EngineFallbackReason`: `video|audio|decode|source`, printed
  on the `engine fallback` line). The rule is capability-based, never a codec list, and lives in
  the Android-free `AudioTrackPolicy` (`AudioTrackPolicyTest`): fall back only when there is ≥1
  audio track and **none** is playable — a mixed MP2+AC-3 stream stays on ExoPlayer, and a stream
  with *no* audio is reported (`audio tracks=0`) rather than swapped, since mpv wouldn't help.
  "Playable" allows `FORMAT_EXCEEDS_CAPABILITIES`, mirroring what the selector will actually do.
  Fullscreen and preview behave exactly as they do for video. Four diagnostic shapes make
  "no audio" / "undecodable audio" / "decoded silence" separable in an export
  (`audio tracks=`, `audio decoder=`, `audio codec|sink error`, `audio health … peak=`), the last
  via a pass-through `AudioProcessor` in `HdrRenderersFactory.buildAudioSink` that never alters
  samples and is inert outside its 5 s window; mpv prints `audio format=… channels=…` for parity.
  Detail: docs/player.md "Audio is a fallback reason too".
- **Every container ExoPlayer serves needs its media3 module declared.** `DefaultMediaSourceFactory`
  loads factories reflectively, so a missing module is a `ClassNotFoundException` out of
  `setMediaItem`, i.e. an Activity-launch crash (how `.mpd` channels crashed on v0.1.61).
  `-exoplayer`, `-hls` and `-dash` are declared. SmoothStreaming and RTSP deliberately are not, and
  reach mpv because `ExoPlayerEngine.load` catches any `Throwable` and *posts* `triggerFallback()`
  (the fallback releases this engine). Pinned by `MediaSourceModulesTest`.
- **Don't touch `setDetachSurfaceTimeoutMs`.** media3 blocks main on `surfaceDestroyed` for up to
  2 s, and that block is what stops a codec rendering into a torn-down `BLASTBufferQueue` (a shipped
  SIGSEGV). On timeout media3 *stops the player*, and `<= 0` fails every detach, so there is no
  cheaper setting, only a worse one. `ExoPlayerEngine.attachWithDetachProbe` logs
  `surface detach blocked main <n>ms` above 250 ms instead.
- **The Android preview must never materialise a media_kit texture it won't render.** Reading
  `LivePreviewController.controller` constructs a Flutter `SurfaceProducer` whose only release is
  the owning `Player.dispose()`. One that reaches the GC finalizer is released off the platform
  thread by `SurfaceTextureSurfaceProducer.finalize` (API < 29) and SIGSEGVs in
  `ConsumerBase::onLastStrongRef`, a shipped crash on API-28 boxes. `PreviewVideo` renders through
  `previewSurfaceFor` (no embedded branch without an embedded player), and `stop()` keeps
  `nativeActive` true until the engine has stopped, so the surface fields never disagree and the
  native view isn't unmounted under a running decoder. Counted by
  `ResourceCounters.mediaKitVideoControllers`. docs/player.md has the detail.
- The bundled Inter faces are packaged **uncompressed** (`androidResources.noCompress`): a deflated
  font is inflated on the thread that first lays out text in it, which is Flutter's UI thread (a
  shipped ANR). It costs ~1.3 MB installed, since the faces ride in both `res/font/` and
  `flutter_assets`.
- **Debug-only resource counters must balance.** Every player-lifecycle resource is counted in
  the layer that owns it — Dart `ResourceCounters` (media_kit players and their video controllers, the live watchdog timer,
  channel-owner claims, Linux native mpv IPC sessions, the LAN diagnostics share and playlist upload servers), Kotlin `DebugCounters` (Exo/mpv engines, preview views, progress ticker,
  `SharedEngine` slot), C++ `windowsSurfaces`/`windowsOverlays`/`windowsOverlayDibs` (the last is
  the cached overlay back-buffer DIB), Swift (`iosAvPlayers`/`iosPlayerControllers`/
  `iosPipControllers`/`iosTimeObservers`/`iosAudioClients` — `iosTimeObservers` matters because an
  un-removed periodic time observer retains the `AVPlayer` forever) — all release-inert
  (`kDebugMode`/`BuildConfig.DEBUG`/`#ifndef NDEBUG`) and merged by `ResourceCounters.snapshot()`
  via a `debugCounters` method on the existing HDR channel, called on Android/Windows/iOS.
  Counters must return to zero after an
  open/close cycle; `integration_test/player_soak_test.dart` (owner-run on hardware, never CI)
  asserts it over 100 cycles. When adding a lifecycle resource or a new create/dispose path, keep
  the counting balanced. Detail: docs/player.md "Debug resource counters + lifecycle soak".
- **Inbound native channels are token-owned.** `iptvs/native_hdr_player` and
  `iptvs/native_preview` are process-static; handler registration goes through
  `ChannelHandlerOwner` (`lib/player/channel_owner.dart`): claim bumps a monotonic token,
  release clears only if still current, superseded owners' calls are ignored — so an old
  route's dispose can't null a newer route's handler. Cleanup is identical on Android, Windows
  and iOS (Dart-side; natives are owner-agnostic — the iOS plugin reuses the same
  `iptvs/native_hdr_player` channel name Android already registers). Real handlers keep a
  `mounted`/`_disposed` second gate. Pinned by `test/channel_owner_test.dart`.
- **`iosManageAudioSession: false` is set at both `PlayerConfiguration` sites**
  (`lib/player/player_screen.dart`, `lib/screens/live_preview_controller.dart`) — done, not
  pending. The option defaults to `true`, so dropping it at either site silently reintroduces
  mpv's `ao_audiounit` clobbering the process-wide `AVAudioSession` state AVPlayer owns.
  `media_kit` is git-pinned to an upstream commit carrying the option (unreleased — docs/ios.md
  Constraint 1). Both sites construct a `PlayerConfiguration` independently, so keep the line at
  each one when either site's construction changes.
- **iOS `engineFailed` never dead-ends** — the reopen gate is three vetoes (native PiP, native app
  state, Flutter lifecycle), any absence is not a veto, and a deferral that outlasts
  `kIosFallbackSurfaceAfter` surfaces Retry rather than waiting silently. Detail: docs/ios.md
  "What routes to which engine", docs/player.md "iOS".
- **In-player live zapping (channel up/down, previous-channel, digit entry) is Dart-authoritative
  (Phases 1–6 implemented on Android, the Flutter overlay, Windows and Linux; iOS zap input
  pending).** `LiveZapController`
  (`lib/player/live_zap_controller.dart`)
  owns the launch-range list, the cursor and the resolve; every native surface is an **input
  source and a view**, never a second copy of the list — the launch range's ordering rules (the
  category filter, favourites' catalog order, the cross-source Favorites view's per-row
  `SourceConfig`) already live in exactly one place, and re-deriving any of them in Kotlin/C++/Lua
  would be a second place for them to drift into playing provider B's channel through provider A's
  resolve. Every surface speaks **one command vocabulary**, parsed by `parseZapCommand`
  (`zap:up|down|prev|list|close|activate|back|digit:N|move:±N`, `favorite:0|1`) —
  Android's `nativeZap`, Windows' existing `nativeControl`, Linux's existing `iptvs-control`
  property, and the shared Flutter overlay's own key map, all through the same parser. Outbound:
  `zapTo` (the settled channel, carries the locator — **never logged**) and `setZapBanner` (the
  **cursor's** channel, so a held key shows where it's got to; deliberately not routed through the
  2 Hz `setControlState` coalescer, since a banner has to track every press). A cursor move waits
  `kZapSettleDelay` (600 ms) before it resolves and plays — a held key costs one `create_link`, not
  one per channel passed — and the settle is **stop → resolve → play**, because single-connection
  accounts refuse the new stream while the old one holds the slot; a failed zap reverts the cursor
  and re-plays the channel that was on screen. **The surface never changes on a zap** — no
  embedded↔native de-escalation path exists — but the one-shot HDR/PQ escalation is re-armed per
  zap, since a zapped-to channel deserves its own chance at a real HDR surface.
  `PlayerScreen.resolveAgain` now re-resolves the channel **on screen** (`zap.resolveCurrent()`,
  not the route's launch channel), and the reconnect watchdog stands down while `zap.settling` — a
  settling zap deliberately stopped the stream it would otherwise reconnect. Favourite and aspect
  writes (including native `RESULT_FAVORITE`/`RESULT_ASPECT`) apply to the **current** entry's
  *owning* source, which a cross-source zap changes mid-session. A zap never *resumes* the live
  preview on return (`decidePreviewReturn`) — that would show the channel the user navigated away
  from — it **restarts** it (stop, then resolve) on the channel the session **ended** on, wherever
  an un-zapped return would have brought a preview back. The channel list restores selection to
  that ended channel, and **follows a quick-list re-range into its category** (`_followZapRange`;
  active-source categories only — the cross-source range's per-source sub-ranges are already inside
  the view it launched from), since otherwise the row isn't in the list and selection fell to row 0.
  "Previous channel" is a channel **plus the range it was played from**: recalling one the quick
  list re-ranged away from restores that range with it, rather than being a dead key. It also
  **outlives the session**: the ending controller's `ZapRecall` seeds the next one
  (`_zapRecall`), so fullscreen A → Back → fullscreen B recalls A. The launch range is a snapshot at open time, wrapped **lazily**
  (`zapEntriesOf`) so an unfiltered 250k-channel source costs nothing up front: cross-source
  Favorites contribute their own per-row `SourceConfig`; a search falls back to the whole active
  source minus hidden categories (a search result has no meaningful "next channel"); otherwise the
  visible category, in catalog order; the EPG grid hands over the list it is already showing.
  Detail: docs/player.md "Live zapping".

## In-app updates (essentials)

Self-updates from GitHub Releases (`GCHOfficial/iptvs`): shared Dart service
(`update_service.dart`, pure version compare, unit-tested) + keychain prefs (`update_store.dart`)
+ per-platform installer (`update_installer.dart`: Android system installer via FileProvider;
Windows PowerShell swap + `exit(0)`, spawned via `cmd /c start` — `windowsUpdaterLaunch` — not a
bare detached `powershell.exe`, which a GUI parent's exit killed mid-`Wait-Process` before any
work, silently no-opping the update). The Windows runner is **single-instance**
(`windows/runner/single_instance.cpp`, a named mutex before the engine starts — two processes on
one SQLite file were IPTVS-F/P/Q/R); it waits out a departing instance so the updater's relaunch
takes over, and a hand-off to a live window exits **0**, since the helper rolls back on a non-zero
early exit (docs/updates.md). `update_flow.dart` drives prompt → download →
install; Android persists a verified pending APK, retries it after unknown-source settings, and
offers to resume it after OEM installer/settings detours with repeat cache hash + native
package/signer checks. Dialogs are D-pad-safe (primary action autofocuses; the update dialog traps focus).
Release bodies open with an AI-generated changelog (fail-open Gemini step in release.yml),
rendered by `ReleaseNotesView`. Detail: docs/updates.md.

## Testing notes

- **`flutter test` locally is not the same suite CI runs, and the difference is
  silently reported as "skipped".** `channel_list_focus_test.dart` builds a real preview player, so
  **22 of its 23 tests skip on any machine without libmpv** — which is every Windows dev box. The
  whole Back-ladder and live-focus model therefore runs *only* on CI's Linux runner. A local
  `flutter test` will happily print "All tests passed!" with a hard `assert` failure sitting in
  that suite. Read the `~N` skipped count, not just the pass count, and treat focus/Back-ladder
  changes as unverified until CI says otherwise.
- `test/layout_overflow_test.dart` is the one test that **loads real font assets** (Inter, from
  `android/app/src/main/res/font/`). `flutter_test`'s default font lays every line out at exactly
  `1.0 × fontSize`, so any bug that depends on real line metrics — the whole class of fixed-extent
  row/tile overflows — is invisible to every other test in the suite. Sweep window sizes *and*
  text scales there, and assert `tester.takeException()` is null.
- Mostly pure-logic / persistence unit tests; use `DemoSource` or a small fake `Source` rather
  than hitting the network. Real widget tests exist for `TvTextField`, focus/Back-ladder
  behavior, the EPG grid, and the update dialog — keep them green when touching those areas.
- The data layer is well covered: Stalker series/episode parsing, Xtream mapping & paging, XMLTV,
  redaction, metadata config, source-hint language detection (`widget_test.dart` — mostly logic
  tests despite the name); redaction + DB migrations + repository cache behaviour (`net_test.dart`,
  `persistence_test.dart`).
- Migration coverage: `released_schema_fixtures_test.dart` pins every publicly shipped upgrade
  path (v8–v11 → current: schema parity with fresh install, seeded-data survival, stable second
  open); `persistence_test.dart` keeps the v1→current chain and the v7→8 `external_metadata`
  repair as regression tests. **Known gap:** the v3→7 ALTER/`media_page_state` rebuild branches
  are uncovered — dev-era paths outside the supported claim, worth tests only if they change.
- Kotlin has a plain-JUnit harness (`android/app/src/test/kotlin/` — over 20 files today, including
  `CrashScrubTest`, `CrashTestTest`, `PlayerBackPolicyTest`, `ReconnectPolicyTest`,
  `LiveResolveTest`, `RendererPolicyTest`, `StreamEofPolicyTest`, `LiveFastReconnectTest`,
  `TsSplicerTest`, `StitchCoordinatorTest`, `LiveStitchPolicyTest`; run via
  `./gradlew :app:testDevelopmentDebugUnitTest`) for pure logic
  extracted from the native player — not an exhaustive list, check the directory rather than
  assuming a class is uncovered. CI's Android job runs it (after the first `flutter build apk`,
  which generates the uncommitted `android/gradlew`); before that step existed nothing compiled
  these sources, so a broken Kotlin test could sit green. `integration_test/player_soak_test.dart` is owner-run on real
  hardware only (see docs/player.md) — plain `flutter test` doesn't collect it.
- The Linux native OSD has its own harness, in Lua: `linux/mpv/overlay_layout_test.lua` stubs the
  three mpv modules `iptvs_overlay.lua` requires, renders a frame per scenario and asserts on the
  emitted ASS events (row order, badge order, the live strip clearing the transport row). Run it with
  `lua linux/mpv/overlay_layout_test.lua` — mpv's dialect is 5.1, and CI runs it plus `luac5.1 -p`.
  Nothing else in the suite executes that script: it only renders on Wayland+HDR. It also covers the
  zap banner (`draw_zap_banner`/`draw_channel_identity_row`) and the key policy
  (`zap_key_command`) and the quick list (`draw_quick_list`, its 40-row slice), exercised through a test-only seam the module exports rather than by
  simulating real mpv key dispatch.
- **Reading Android ANR traces: Dart runs on the Android main thread** (since Flutter 3.47 the
  UI thread is merged into it, and the raster thread too while a hybrid-composition platform view, e.g. the
  preview, is mounted). Microtasks run inside the looper's native callback, so the *Java* frame of
  nearly every ANR reads `MessageQueue.nativePollOnce` and Play groups unrelated stalls under one
  "main thread idle" issue. Read main's **native** frames. Version codes are the Google Play
  workflow's run number (vc12 = v0.1.70).
- Credential-shaped test fixtures (`username=u&password=p` in URL literals) trip GitGuardian on
  every PR that adds one — it's a false positive to dismiss in their dashboard, or avoid the
  literal `username=…&password=…` pattern when the parser under test doesn't need it.
