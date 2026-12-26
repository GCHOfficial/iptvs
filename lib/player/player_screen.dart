import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../data/app_database.dart';
import '../data/diagnostics_log.dart';
import 'aspect_mode.dart';
import 'buffer_preset.dart';
import '../data/net.dart';
import '../sources/source.dart';
import 'channel_owner.dart';
import 'ios_engine.dart';
import 'live_latency.dart';
import 'live_trim.dart';
import 'live_zap_controller.dart';
import 'mpv_options.dart';
import 'player_overlay.dart';
import 'resource_counters.dart';
import 'linux_native_session.dart';
import 'mpv_log_filter.dart';
import 'upstream_eof.dart';
import 'zap_command.dart';
import 'zap_quick_list.dart';

/// Buffering/dropped this long before a non-forced live reconnect fires.
/// Mirrors Android's `ReconnectPolicy.STALL_RECONNECT_MS`.
const int kReconnectStallMs = 8000;

/// Cap on the attempt-scaled backoff between repeated reconnect attempts.
/// Mirrors Android's `ReconnectPolicy.MAX_BACKOFF_MS`.
const int kReconnectMaxBackoffMs = 30000;

/// Minimum gap (ms) required since the last reconnect attempt before the next
/// may fire. [priorAttempts] is the number of reconnect attempts already made
/// (0 before the first). A forced reconnect (a hard player error / native
/// drop) always uses the base stall threshold instead of scaling with the
/// attempt count. This is the pure Dart mirror of Android's
/// `ReconnectPolicy.minGapMs`, shared by the embedded/Windows watchdog, the
/// Linux-native IPC watchdog, and the live preview's clean-EOF restart
/// (`LivePreviewController`) so every recovery path backs off identically.
int reconnectMinGapMs({
  required int priorAttempts,
  required bool force,
  int stallMs = kReconnectStallMs,
  int maxBackoffMs = kReconnectMaxBackoffMs,
}) => force ? stallMs : ((priorAttempts + 1) * stallMs).clamp(0, maxBackoffMs);

/// Whether a media_kit `completed` event should trigger a live reconnect.
/// A clean server-side EOF surfaces as mpv `eof-reached` → `completed=true`
/// with `buffering=false`, so the buffering-gated stall watchdog can never see
/// it (and `reconnect_at_eof` can't compensate — see `kLiveMpvOptions`). Live
/// treats it as a drop, mirroring the Linux-native `end-file` drop signal; VOD
/// completing is a legitimate end of playback.
///
/// [nativeSessionActive] means specifically that a *separate* engine owns
/// playback while the media_kit `_player` sits **idle**, so a `completed` event
/// from `_player` describes a stopped engine, not the stream — the Linux native
/// mpv process, and the Android native HDR Activity. It must **not** be set for
/// the **Windows** native HWND path: there the same media_kit `_player` still
/// plays (mpv presents through the HWND surface via a `vo` swap), so its
/// `completed` genuinely describes a clean live EOF and must reconnect (the
/// reopen path is proven — `_goToLive`/`_reconnectLive` reopen `_player` on the
/// Windows native surface). See docs/player.md "Live auto-reconnect".
bool shouldReconnectOnCompleted({
  required bool completed,
  required bool isLive,
  required bool nativeSessionActive,
}) => completed && isLive && !nativeSessionActive;

/// Whether the live watchdog should reload the stream on this tick.
///
/// Two stall shapes reach it, and they differ only in patience:
///
/// - **buffering** — an underrun the loader may still recover from, so it is
///   given [stallMs] before a reload is worth the provider round trip;
/// - **ended** — a clean server-side EOF, where there is nothing left to
///   recover: mpv sits at `eof-reached` and no amount of waiting produces
///   another byte. Threshold 0.
///
/// The ended case exists because the EOF listener is **edge-triggered** while
/// [reconnectMinGapMs] is not. A `completed` event arriving inside the
/// rate-limit window (a stream that drops again within 8 s of the last
/// reconnect, which is exactly what a provider cutting the link on a timer
/// looks like) was dropped and never reconsidered: the buffering-gated poll
/// only ever read `buffering`, which is **false** at EOF. The stream stayed
/// dead with no indicator and no further attempt. Android never had this —
/// `PlayerUiState.ended` is a *level*, re-read on every tick — so the fix is
/// to give Dart the same level (`_endedPending`) rather than a second edge.
bool shouldReloadStalledLive({
  required bool buffering,
  required bool endedPending,
  required int stalledForMs,
  int stallMs = kReconnectStallMs,
}) {
  if (endedPending) return true;
  if (!buffering) return false;
  return stalledForMs >= stallMs;
}

/// Whether the VOD resume seek should be applied to the media_kit `_player`
/// once its duration is known.
///
/// [nativeSessionActive] carries exactly the meaning it has in
/// [shouldReconnectOnCompleted] — a *separate* engine owns playback and this
/// `_player` is idle — and the same **Windows exception applies**, which is why
/// this predicate exists at all rather than reusing `_nativePlaybackLaunched`
/// directly. That flag starts **true** on Windows for every non-preview open
/// (`_usesWindowsNativeSurface`), yet the Windows native HWND surface is still
/// this same `_player` presenting through a `vo` swap. Gating the resume seek on
/// it therefore suppressed the seek for *every* Windows VOD — positions were
/// saved correctly (`_persistPlaybackPosition` gates on Android/iOS only) but
/// never restored, so "Continue watching" always restarted from zero.
///
/// The engines that genuinely own their own playback receive the resume point
/// up front instead, and must not be seeked here: Android/iOS native players
/// via the `resumeMs` open payload, and the Linux native mpv process via
/// `--start=`.
bool shouldApplyEmbeddedResume({
  required Duration? pendingResume,
  required Duration duration,
  required bool nativeSessionActive,
}) =>
    pendingResume != null &&
    !nativeSessionActive &&
    duration > Duration.zero &&
    pendingResume < duration;

/// How long an iOS AVPlayer→mpv fallback may sit deferred *invisibly* before
/// the route stops waiting in silence and puts a Retry affordance on screen.
///
/// This is the value that makes the deferral un-stuck-able. Every automatic
/// wake path (Flutter lifecycle edges, the native `hostVisibility` event, the
/// 1 Hz re-evaluation poll) is a *prediction* that the app is visible again;
/// a user tapping Retry is **proof**, because an off-screen route cannot be
/// tapped. So the worst case degrades from "playback is silently dead forever"
/// to "one tap", with no dependency on any UIKit→`AppLifecycleState` mapping
/// being correct. Long enough that a control-centre pull or a two-second app
/// switch never flashes an error; short enough that a genuinely wrong
/// visibility predicate is obvious immediately.
const Duration kIosFallbackSurfaceAfter = Duration(seconds: 10);

/// User-facing text for a fallback that has been deferred long enough to
/// surface (see [kIosFallbackSurfaceAfter]). Deliberately carries no URL, no
/// AVFoundation error text and no engine name — `engineFailed` payloads embed
/// the failing locator, which carries provider credentials.
const String kIosFallbackDeferredMessage =
    'Playback was interrupted while the app was in the background.';

/// What to do *right now* with an iOS AVPlayer→mpv fallback that has been
/// accepted but not yet started.
enum IosFallbackAction {
  /// Safe to reopen on the embedded media_kit/libmpv surface immediately.
  run,

  /// Not safe yet, and not yet worth bothering the user about — keep waiting.
  wait,

  /// Not safe yet, and it has been unsafe long enough that continuing to wait
  /// invisibly would be indistinguishable from a hang. Put the error/Retry
  /// overlay up **and keep waiting** — whichever happens first (a safe window
  /// or a tap) recovers playback.
  surface,
}

/// Decides whether a pending iOS AVPlayer→mpv fallback may open libmpv now.
///
/// The reopen must not happen while nothing of this route is on screen:
/// libmpv would take a provider connection (single-connection accounts) and
/// start decoding — with background audio enabled for PiP, audibly — behind
/// the launcher or a PiP window, and media_kit's iOS GLES render context is
/// exactly the thing whose teardown/creation races (upstream #1361) when the
/// Flutter raster thread isn't running. See docs/ios.md "engineFailed is a
/// cross-language handoff".
///
/// **Three independent opinions, any one of which can veto** — belt and
/// braces, because no single one of them is trustworthy on its own:
///
/// - [nativePipActive] — `AVPictureInPictureController.isPictureInPictureActive`,
///   read in Swift at emit time. **Flutter cannot see PiP at all**, and PiP is
///   the realistic trigger for a mid-playback `engineFailed`, so this is the
///   only *authoritative* answer to the question the deferral was written for.
/// - [nativeAppActive] — `UIApplication.shared.applicationState == .active`,
///   also read in Swift. Guards the direction where Flutter's lifecycle is
///   stale or was never delivered: the player is presented `.overFullScreen`
///   precisely so that opening it does **not** fire a Flutter lifecycle
///   transition, which means Flutter's view of foregroundedness around the
///   native player is untrusted by construction.
/// - [flutterLifecycle] — Flutter's own state. Kept as the conservative
///   third opinion: anything other than `resumed` vetoes.
///
/// **A `null` opinion is an absence, not a veto.** Swift may omit either
/// native fact (an older/partial `IptvsPlayerViewController`, or a plugin
/// build with no PiP provider registered yet), and `lifecycleState` is null
/// before the first lifecycle message. Treating absence as "unsafe" would
/// manufacture exactly the silent stall this function exists to prevent, so
/// only an explicit `false`/non-`resumed` blocks.
///
/// [deferredFor] is the time since the fallback was first deferred; once it
/// reaches [surfaceAfter] the answer stops being a silent [IosFallbackAction.wait].
IosFallbackAction decideIosFallbackAction({
  required AppLifecycleState? flutterLifecycle,
  required bool? nativeAppActive,
  required bool? nativePipActive,
  required Duration deferredFor,
  Duration surfaceAfter = kIosFallbackSurfaceAfter,
}) {
  final blocked =
      nativePipActive == true ||
      nativeAppActive == false ||
      (flutterLifecycle != null &&
          flutterLifecycle != AppLifecycleState.resumed);
  if (!blocked) return IosFallbackAction.run;
  return deferredFor >= surfaceAfter
      ? IosFallbackAction.surface
      : IosFallbackAction.wait;
}

/// Well-known iOS audio-session client identifiers, mirroring Swift's
/// `AudioSessionClientId`
/// (`packages/iptvs_ios_player/ios/Core/Sources/IptvsPlayerCore/AudioSessionPolicy.swift`).
///
/// The plugin keys its claimant **set** by these exact strings, so a typo here
/// is not a compile error on either side — it is silently a fourth client that
/// nothing ever releases, leaving the process-wide session active forever.
abstract final class IosAudioSessionClient {
  /// The embedded media_kit/libmpv fullscreen surface — the AVPlayer fallback
  /// engine, and the only engine for containers AVPlayer can't take.
  static const String embeddedPlayer = 'embeddedPlayer';

  /// The live preview engine (`LivePreviewController`). Muted by default, but
  /// it still decodes and still holds a provider connection, so it must
  /// **release on app pause** while the fullscreen player keeps its claim —
  /// the asymmetry `UIBackgroundModes = [audio]` makes load-bearing
  /// (docs/ios.md "Other work required").
  static const String livePreview = 'livePreview';
}

/// One engine's claim on the process-wide iOS `AVAudioSession`.
///
/// Since the `iosManageAudioSession: false` pin (docs/ios.md Constraint 1) mpv
/// no longer activates the session itself, and the plugin's `IosAudioSession`
/// is the process's **only** owner — so an mpv-routed stream (every
/// extension-less Stalker locator, every raw `.ts`, and the live preview on
/// every iOS build) is *silent* until Dart claims a session on its behalf.
///
/// Claims are keyed by [clientId] rather than reference-counted: acquire and
/// release are idempotent and order-independent, and only an empty→non-empty
/// transition activates the real session (non-empty→empty deactivates it).
/// That is precisely what lets the presented AVPlayer controller's claim and
/// the embedded engine's claim overlap across an `engineFailed` handoff without
/// either one silencing the other.
///
/// This object holds **at most one** claim for [clientId] and is a no-op off
/// iOS ([enabled] defaults to `Platform.isIOS`).
///
/// **The failure bias is deliberate:** a throwing `acquire` still marks the
/// claim held, so the matching `release` is still sent on teardown. Releasing
/// an id the plugin never recorded is a documented no-op; *skipping* a release
/// leaves the session active for the rest of the process and stops other apps
/// resuming their audio.
class IosAudioSessionClaim {
  /// [enabled] defaults to `Platform.isIOS`, which is what makes every call
  /// site inert on every other platform without a guard of its own; tests pass
  /// it explicitly (together with a [channel] they can mock) to exercise the
  /// balance rules on the host.
  IosAudioSessionClaim(
    this.clientId, {
    this.channel = _defaultChannel,
    bool? enabled,
    this.onLogMessage,
  }) : _enabled = enabled ?? Platform.isIOS;

  /// The shared inbound/outbound native player channel. Same name the Android
  /// Activity and the Windows GDI overlay use — the audio session is one more
  /// method on it, not a new channel (and therefore not a new
  /// `ChannelHandlerOwner` surface).
  static const MethodChannel _defaultChannel = MethodChannel(
    'iptvs/native_hdr_player',
  );

  final String clientId;
  final MethodChannel channel;

  /// Where a platform failure is reported. Already redacted by the caller —
  /// see [_apply].
  final void Function(String message)? onLogMessage;

  final bool _enabled;

  bool _held = false;

  /// Whether this object currently believes it holds the claim. Exposed for
  /// tests and for balance assertions; the plugin's set is the real authority.
  bool get isHeld => _held;

  /// Claim the session for [clientId]. Idempotent — a second call while the
  /// claim is already held sends nothing.
  Future<void> acquire() => _apply(true);

  /// Drop [clientId]'s claim. Idempotent, and safe to call on a route that
  /// never acquired.
  Future<void> release() => _apply(false);

  Future<void> _apply(bool held) async {
    if (!_enabled || _held == held) return;
    // Flipped *before* the await so two calls landing in the same turn can't
    // both fire the platform call, and so a failed acquire still leaves a
    // release owed (see the failure bias in the class doc).
    _held = held;
    final method = held ? 'acquireAudioSession' : 'releaseAudioSession';
    try {
      // The reply is deliberately ignored. This channel is process-static and
      // token-owned (`ChannelHandlerOwner`), so a superseded owner's call comes
      // back null, and the plugin answers `false` — rather than throwing — for
      // a payload it can't use. Neither is actionable here.
      await channel.invokeMethod<bool>(method, {'client': clientId});
    } on MissingPluginException {
      // No plugin registered on this build/platform: nothing owns a session to
      // claim, and nothing is playing through one either.
    } catch (error) {
      // Platform error text can embed a locator (credentials in the path).
      onLogMessage?.call(
        'ios audio session $method failed: ${redactText('$error')}',
      );
    }
  }
}

/// Pure dynamic-range label from colorimetry (gamma/primaries/matrix). Shared
/// by the embedded/Windows path (media_kit [VideoParams]), the native Linux
/// path ([LinuxHdrColorimetry] read over mpv's IPC), and [isHdrColorimetry] —
/// same PQ/HLG/BT.2020/Dolby-Vision precedence either way. [hdr10Plus] only
/// distinguishes the two PQ labels; both are HDR.
@visibleForTesting
String dynamicRangeLabelFrom({
  String? gamma,
  String? primaries,
  String? matrix,
  bool hdr10Plus = false,
}) {
  final g = gamma?.toLowerCase() ?? '';
  final p = primaries?.toLowerCase() ?? '';
  final m = matrix?.toLowerCase() ?? '';
  if (m.contains('dolby') || g.contains('dolby')) return 'Dolby Vision';
  if (g.contains('pq')) return hdr10Plus ? 'HDR10+ · PQ' : 'HDR10 · PQ';
  if (g.contains('hlg')) return 'HLG';
  if (p.contains('2020')) return 'HDR · BT.2020';
  if (g.isEmpty && p.isEmpty) return '';
  return 'SDR';
}

/// Whether these colorimetry params describe an HDR source (PQ/HLG/Dolby
/// Vision, or a BT.2020 primaries signal). Drives the Linux Wayland
/// native-mpv escalation (`_PlayerScreenState._maybeEscalateLinuxNative`) and
/// feeds `decideFullscreenHandoff`'s `streamLikelyHdr` in
/// `channel_list_screen.dart`. Derived from [dynamicRangeLabelFrom] so the
/// HDR/SDR precedence stays single-sourced.
bool isHdrColorimetry({String? gamma, String? primaries, String? matrix}) {
  final label = dynamicRangeLabelFrom(
    gamma: gamma,
    primaries: primaries,
    matrix: matrix,
  );
  return label.isNotEmpty && label != 'SDR';
}

/// Identifies what's playing for the VOD resume store: where to save
/// positions and where to resume from. Absent for live streams and anything
/// the caller doesn't want remembered.
class PlaybackContext {
  final AppDatabase db;
  final String sourceId;
  final ContentKind kind;
  final String itemId;

  /// Saved position to resume at (read by the caller before pushing the
  /// player); null/zero plays from the top.
  final Duration? resumeFrom;

  const PlaybackContext({
    required this.db,
    required this.sourceId,
    required this.kind,
    required this.itemId,
    this.resumeFrom,
  });
}

/// Plays a resolved [StreamInfo] using media_kit (libmpv under the hood, so it
/// handles HEVC / AC-3 / MPEG-TS that an HTML video element can't). Controls
/// are media_kit's adaptive set, themed to match the app.
class PlayerScreen extends StatefulWidget {
  final String title;
  final StreamInfo stream;

  /// Active source's display name, shown as a badge in the player overlay.
  final String? sourceName;

  /// EPG now/next for a live channel (a one-shot snapshot taken at play time),
  /// surfaced in the overlay instead of the VOD scrubber. Null for VOD.
  final Programme? epgNow;
  final Programme? epgNext;

  /// An already-open [Player]/[VideoController] to adopt instead of opening
  /// [stream] fresh — passed when coming from a live preview that's already
  /// playing this exact stream, so going fullscreen doesn't restart playback.
  /// [PlayerScreen] does not own an adopted player: it never disposes it, that
  /// stays the caller's responsibility. Ignored on Android when the native HDR
  /// player launches (a separate Activity/hardware surface — no live decode
  /// session can be handed to it) and, on Windows, only skips reopening the
  /// media if the native HDR surface can still be created for the adopted
  /// player; otherwise it falls back to a fresh open.
  final Player? existingPlayer;
  final VideoController? existingController;

  /// Android: the live preview is already playing this exact stream on the
  /// *shared native engine*, and the native fullscreen Activity should adopt
  /// it — moving only the video output to its own surface — instead of
  /// reloading the stream. This is the seamless preview → fullscreen handoff:
  /// audio, decoder and buffer are never interrupted. Mutually exclusive with
  /// [existingPlayer] (that's the media_kit adoption used off Android).
  final bool adoptNativePreview;

  /// VOD resume context — where to persist playback positions and where to
  /// start. Null for live streams (never persisted) and untracked playback.
  final PlaybackContext? playback;

  /// Live-channel favorite integration. [favoriteInitial] seeds the overlay's
  /// star; [onSetFavorite] persists an absolute new state (the host reuses its
  /// existing favorites store, so a toggle here shows up in the channel list on
  /// return). Both are only wired for live channels; when [onSetFavorite] is
  /// null the star isn't shown.
  final bool favoriteInitial;
  final Future<void> Function(bool favorite)? onSetFavorite;

  /// In-player live channel zapping. When non-null this route is on a live
  /// channel that can be changed **without leaving the player**, and the
  /// controller — not this widget's immutable fields — is the authority for
  /// which channel that is: title, source name, EPG, favourite state, aspect
  /// mode, buffering preset and the re-resolve the reconnect watchdog uses all
  /// read through it (see the `_title` / `_epgNow` / `_freshLiveStream`
  /// accessors in the state). The widget fields remain the *initial* values
  /// and the whole answer for VOD / catch-up, which never zap.
  ///
  /// Owned by the caller (`channel_list_screen`), which created it from the
  /// launch list and disposes it when the route pops.
  final LiveZapController? zap;

  /// Re-resolves this live channel's stream fresh from the source. Used by the
  /// live reconnect watchdog and "Go to live": Stalker `create_link` URLs
  /// carry single-use/short-lived `play_token`s, so after a portal-side kill
  /// the originally resolved URL is permanently dead — a reload must get a
  /// fresh link ("resolve at play time, never ahead"). When null, reloads fall
  /// back to the original [stream] URL.
  final Future<StreamInfo?> Function()? resolveAgain;

  /// Linux only: go straight to the native mpv path on open instead of the
  /// embedded media_kit surface. Set true by the channel list for the
  /// Wayland+HDR same-channel handoff ([FullscreenHandoff.stopResolveFresh]),
  /// where the preview was already stopped and [stream] re-resolved fresh — the
  /// native mpv process can't adopt an engine, so there's nothing to keep
  /// embedded. When false (zap / EPG grid / VOD / SDR), the screen opens
  /// embedded and escalates *once* to native only if the source reports PQ/HLG
  /// on Wayland (see `_maybeEscalateLinuxNative`). Ignored off Linux and when a
  /// native launch fails (falls back to embedded either way).
  final bool preferLinuxNative;

  /// Windows only: render the adopted preview engine on the **embedded**
  /// media_kit surface (its shared texture) instead of hot-swapping mpv's `vo`
  /// to the native HDR HWND. Set true by the channel list for a same-channel
  /// **SDR** preview handoff, so preview→fullscreen (and back) is seamless — the
  /// same `Player`/`VideoController` keeps rendering, no `vo` reinit, and the
  /// preview is never disposed. HDR streams leave this false and keep the native
  /// HWND path (real D3D11 HDR, at the cost of the reinit beat) — the same
  /// "embedded by default, dedicated surface only when the stream needs it"
  /// policy Linux uses (SDR embedded, HDR native mpv). Ignored off Windows.
  final bool preferWindowsEmbedded;

  /// iOS only: stable content id for the per-session AVPlayer-failure memo
  /// ([IosEngineMemo]). A channel id for live, a media item id for VOD, or a
  /// catch-up-scoped key. When an AVPlayer attempt fails at runtime
  /// (`engineFailed`), this key is marked mpv-only so `selectIosEngine`'s rule
  /// 1 catches the same content on any later open. **Null disables the memo**
  /// for this playback — the fallback still happens, it just isn't remembered,
  /// so a caller with no stable id degrades to "retry AVPlayer next time"
  /// rather than poisoning some other content's routing. Ignored off iOS.
  final String? iosEngineKey;

  /// Debug-only: when non-null (and only honored under [kDebugMode]), passed
  /// through as `soakAutoCloseMs` on the Android native `open` call so the
  /// native Activity self-closes after this many milliseconds — lets
  /// `integration_test/player_soak_test.dart` cycle the player without a real
  /// Back press. Ignored on other platforms and in release builds.
  @visibleForTesting
  static int? debugSoakAutoCloseMs;

  const PlayerScreen({
    super.key,
    required this.title,
    required this.stream,
    this.sourceName,
    this.epgNow,
    this.epgNext,
    this.existingPlayer,
    this.existingController,
    this.adoptNativePreview = false,
    this.zap,
    this.playback,
    this.favoriteInitial = false,
    this.onSetFavorite,
    this.resolveAgain,
    this.preferLinuxNative = false,
    this.preferWindowsEmbedded = false,
    this.iosEngineKey,
    this.bufferPreset = BufferPreset.normal,
    this.initialAspectLabel,
    this.onAspectChanged,
  });

  /// The aspect mode this player opens on, as a [AspectMode.label] — the value
  /// the user last chose for this source. Null (or a label this build no longer
  /// has) falls back to [defaultAspectModeIndex].
  final String? initialAspectLabel;

  /// Called with the new [AspectMode.label] whenever the user cycles the mode,
  /// so the choice outlives the player.
  ///
  /// Without this the mode reset on every open and anyone who preferred the
  /// non-default re-pressed the button for every channel they started.
  final void Function(String label)? onAspectChanged;

  /// How much media to hold ahead, chosen per source. Reaches ExoPlayer as a
  /// name on the native `open` payload (its `LoadControl` is a build-time
  /// argument) and mpv as extra properties in [_configureNativePlayer].
  final BufferPreset bufferPreset;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen>
    with WidgetsBindingObserver {
  static const MethodChannel _nativeHdrPlayer = MethodChannel(
    'iptvs/native_hdr_player',
  );
  // Arbitrates the static channel's handler across successive States — e.g.
  // navigation replacing an old route's State before it disposes — so a
  // superseded owner's dispose can never clear a newer owner's handler. See
  // [ChannelHandlerOwner].
  static final ChannelHandlerOwner _hdrOwner = ChannelHandlerOwner(
    _nativeHdrPlayer,
  );
  int? _hdrToken;

  /// This route's claim on the process-wide iOS audio session, held **only**
  /// while the *embedded* media_kit/libmpv surface is what actually plays.
  ///
  /// The presented `IptvsPlayerViewController` manages its own per-instance
  /// claim (`fullscreenPlayer#<uuid>`) from Swift and releases it before
  /// emitting `engineFailed`, so this route must never claim on the AVPlayer
  /// path — only on the embedded fallback ([_open]'s embedded branch) and on
  /// the cross-language `engineFailed` handoff ([_startIosMpvFallback]).
  /// Released once, in [dispose].
  ///
  /// Deliberately **not** released on `AppLifecycleState.paused`: with
  /// `UIBackgroundModes = [audio]` the fullscreen player keeping its claim
  /// behind the launcher is the feature. `LivePreviewController` is the half
  /// that must release there (docs/ios.md "Other work required").
  late final IosAudioSessionClaim _iosAudioSession = IosAudioSessionClaim(
    IosAudioSessionClient.embeddedPlayer,
    channel: _nativeHdrPlayer,
    onLogMessage: _logPlayback,
  );

  // Ceilings for the lifecycle-critical native calls. Without these, a native
  // side that connects but never replies (surface creation wedged, engine
  // init hung) would leave the awaiting Dart future pending forever — the
  // player route couldn't fall back to the embedded surface or be popped, so
  // the app looks frozen. On timeout we take the same fallback path as an
  // unavailable/failed native player.
  static const Duration _nativeOpenTimeout = Duration(seconds: 10);
  static const Duration _nativeExitTimeout = Duration(seconds: 3);

  late final Player _player = _createPlayer();

  // An adopted player was already counted by whoever constructed it (e.g.
  // LivePreviewController._createPlayer) — only count one built fresh here.
  Player _createPlayer() {
    final existing = widget.existingPlayer;
    if (existing != null) return existing;
    ResourceCounters.incMediaKitPlayers();
    return Player(
      configuration: PlayerConfiguration(
        vo: _usesWindowsNativeSurface ? 'null' : null,
        osc: _usesWindowsNativeSurface,
        // 64 MB forward demuxer cache (default is 32) — smoother VOD seeking.
        bufferSize: 64 * 1024 * 1024,
        logLevel: MPVLogLevel.warn,
        // iOS: mpv's `ao_audiounit` driver unconditionally calls
        // `AVAudioSession.setActive:` YES/NO on init and dispose, and the audio
        // session is *process-wide* — so an mpv engine starting or tearing down
        // would clobber the AVPlayer engine's session state (background audio,
        // lock-screen controls). Upstream's opt-out (media-kit/media-kit #1419,
        // the git pin in pubspec.yaml) **defaults to true**, so this must be set
        // explicitly at every PlayerConfiguration site — there are exactly two,
        // here and `LivePreviewController._createPlayer`. Inert off iOS.
        iosManageAudioSession: false,
      ),
    );
  }

  /// iOS engine choice for this playback, decided once from the resolved URL
  /// (plus the per-session AVPlayer-failure memo) — the iOS counterpart of
  /// `HdrPlayerActivity`'s Exo-default/mpv-fallback split, except the decision
  /// is made in Dart because the trigger is the container. Null off iOS.
  ///
  /// Not `final`: a Swift-detected AVPlayer failure (`engineFailed`) flips this
  /// to [IosPlaybackEngine.mpv] and reopens on the embedded surface — see
  /// [_handleIosEngineFailed].
  late IosPlaybackEngine? _iosEngine = Platform.isIOS
      ? selectIosEngine(
          url: widget.stream.url,
          memoKey: widget.iosEngineKey,
          forcedMpv: IosEngineMemo.forcedMpv,
        )
      : null;

  /// True while the natively presented `IptvsPlayerViewController` (AVPlayer /
  /// `AVPlayerLayer`) owns playback, so this route renders nothing and the
  /// embedded media_kit surface is never built.
  bool get _usesIosAvPlayer => _iosEngine == IosPlaybackEngine.avPlayer;

  /// The embedded (texture) video output. **Deliberately `late`**: reading it
  /// is what constructs it, and constructing a [VideoController] is not free —
  /// on Android it means an `Utils.IsEmulator` channel round-trip, a decoder
  /// query, a SurfaceTexture/ANativeWindow allocation and ~10 mpv property
  /// sets, all on the main isolate during the exact frames that decide
  /// time-to-first-frame. Android's happy path never renders this surface (the
  /// native HDR Activity owns playback), so nothing must read this field until
  /// the embedded fallback is actually taking over — see
  /// [_ensureEmbeddedController] and the ordering in [_playbackSurface].
  late final VideoController? _controller = _buildEmbeddedController();

  /// True once this route built a [VideoController] of its *own* (rather than
  /// adopting the preview's). On Android that controller is a Flutter
  /// `SurfaceProducer`, released only when [_player]'s `dispose()` drains
  /// media_kit's `release` list — so the counter balancing it lives in
  /// [_disposePlayerNonBlocking]'s `.then`, not in `dispose()` itself.
  bool _ownsController = false;

  VideoController? _buildEmbeddedController() {
    if (_usesWindowsNativeSurface) return null;
    final adopted = widget.existingController;
    if (adopted != null) return adopted;
    _ownsController = true;
    ResourceCounters.incMediaKitVideoControllers();
    return VideoController(
      _player,
      configuration: VideoControllerConfiguration(
        // GNU/Linux defaults to `auto`, which can select fragile
        // zero-copy paths. Match the proven Windows policy: use the
        // safest available VA-API/VDPAU path and fall back cleanly.
        hwdec: Platform.isLinux ? 'auto-safe' : null,
      ),
    );
  }

  /// Forces the lazily-built [_controller] into existence. Called on the
  /// embedded-fallback path *before* [_configureNativePlayer] applies the
  /// embedded mpv options, because [VideoController] creation sets `vo`/`hwdec`
  /// itself (see `kEmbeddedAndroidVideoOptions`) — keeping it ahead of the
  /// option sweep preserves the ordering the embedded path has always had.
  VideoController? _ensureEmbeddedController() => _controller;
  final GlobalKey<PlayerVideoSurfaceState> _embeddedSurfaceKey = GlobalKey();

  /// False when [_player] was adopted from an existing preview — it's owned by
  /// the caller (e.g. [LivePreviewController]), so this screen must never
  /// dispose it.
  bool get _ownsPlayer => widget.existingPlayer == null;

  /// True once this screen has re-pointed an adopted player's video output at
  /// the Windows native HDR surface. That leaves the player's mpv `vo`/`wid`
  /// pointed at a surface this route is about to tear down, so it's no longer
  /// safe for the caller to keep using for embedded (texture) rendering —
  /// reported back via the pop result so the caller discards it.
  bool _didWindowsHotSwap = false;
  final List<StreamSubscription<dynamic>> _subs = [];
  String? _error;
  late final bool _isLive = widget.stream.isLive;

  // ── Per-channel state, which zapping makes mutable ──────────────────────────
  //
  // Everything below used to be read straight off `widget`, which was correct
  // while a route meant exactly one channel. With [PlayerScreen.zap] wired, the
  // channel changes underneath a route that never rebuilds, so each of these
  // reads the controller when there is one and falls back to the widget field
  // otherwise (VOD, catch-up, and any live open with no zap range).

  /// The stream currently playing. Starts as `widget.stream` and is replaced by
  /// each settled zap, so every locator-consuming path (reopen, header options,
  /// the native payloads) follows the channel on screen.
  late StreamInfo _stream = widget.stream;

  LiveZapController? get _zap => widget.zap;
  String get _title => _zap?.title ?? widget.title;
  String? get _sourceName => _zap?.sourceName ?? widget.sourceName;
  Programme? get _epgNow => _zap != null ? _zap!.epg.now : widget.epgNow;
  Programme? get _epgNext => _zap != null ? _zap!.epg.next : widget.epgNext;
  BufferPreset get _bufferPreset => _zap?.bufferPreset ?? widget.bufferPreset;

  // Live-channel favorite state for the overlay star (embedded path); the
  // Android native overlay tracks its own copy and reports back on close.
  late bool _favorite = widget.zap?.isFavorite ?? widget.favoriteInitial;
  bool get _canFavorite =>
      _isLive && (widget.zap != null || widget.onSetFavorite != null);

  /// Writes an absolute favourite state for the channel **currently playing**
  /// — through the zap controller when one exists, so a star pressed after
  /// three zaps is stored against that channel's own source rather than the
  /// one the route was launched with.
  Future<void> _writeFavorite(bool value) async {
    final zap = _zap;
    if (zap != null) {
      await zap.setFavorite(value);
      return;
    }
    await widget.onSetFavorite?.call(value);
  }

  /// Persists an aspect-mode label against the *owning* source of the channel
  /// currently playing, for the same reason.
  void _persistAspectLabel(String label) {
    final zap = _zap;
    if (zap != null) {
      unawaited(zap.persistAspect(label));
      return;
    }
    widget.onAspectChanged?.call(label);
  }

  // Live-edge sync for the Windows overlay: false once the user pauses live (and
  // falls behind), true again after go-to-live. Greys the LIVE badge + shows the
  // go-to-live button.
  bool _liveSynced = true;

  /// How far behind the live edge this session has drifted, and the counters
  /// that explain it. One tracker per *live session* — see [_resetLiveLatency]
  /// for every point that starts a new one, and docs/player.md "Live latency".
  ///
  /// **Measurement only.** Nothing here feeds the reconnect watchdog, the
  /// buffer presets, playback speed or the handoff windows. Its two outputs
  /// are the LIVE badge's label and the latched half of [_liveSynced] — i.e.
  /// whether "Go to live" is on screen, which is the control this measurement
  /// exists to make appear.
  final LiveLatencyTracker _latency = LiveLatencyTracker();

  /// The last delay badge/info pair actually published, so a sample that
  /// changes nothing visible costs no rebuild and no MethodChannel/IPC push.
  String _lastDelayBadge = 'LIVE';
  String _lastDelayInfo = '';

  // Live reconnect watchdog (Windows / embedded media_kit; Android reconnects in
  // its native Activity). Reload the source when a live stream stalls or errors.
  bool _buffering = false;

  /// A live clean EOF seen but not yet acted on — a **level**, not an edge.
  ///
  /// Set by the `completed` listener and cleared only when a reload actually
  /// fires (or when the stream/channel is replaced), so an EOF the
  /// [reconnectMinGapMs] rate limit suppressed is retried by the 1 s poll
  /// instead of being lost. See [shouldReloadStalledLive].
  bool _endedPending = false;
  bool _reconnecting = false;
  int _stalledSinceMs = 0;
  int _lastReconnectMs = 0;
  int _reconnectAttempt = 0;
  Timer? _reconnectTimer;

  /// Whether this live session has already written its `live upstream ended`
  /// line (see [_pollUpstreamEof]) — logged once per session, reset
  /// alongside the latency tracker in [_resetLiveLatency].
  bool _upstreamEofLogged = false;
  bool _pollingUpstreamEof = false;

  /// True while a *native* surface owns playback, so [_playbackSurface] renders
  /// a bare black fill instead of the embedded media_kit surface.
  ///
  /// Starts true on Windows (which always opens on its native HWND), **on
  /// Android**, and **on iOS when [_usesIosAvPlayer]** (the presented
  /// `IptvsPlayerViewController` owns playback exactly the way the Android
  /// Activity does): `MainActivity` answers the `open` call `true` unconditionally —
  /// engine selection, including the mpv fallback, happens inside
  /// `HdrPlayerActivity` — so the Dart embedded path is only ever reached when
  /// the *channel* itself fails (`MissingPluginException`, the 10s timeout, a
  /// `PlatformException`). Starting true means the happy path never builds a
  /// [VideoController] or a `Video` widget tree at all. The fallback branch in
  /// [_open] sets it back to false (and calls [_ensureEmbeddedController]) so
  /// the embedded path still works when the native launch really did fail.
  late bool _nativePlaybackLaunched =
      _usesWindowsNativeSurface ||
      Platform.isAndroid ||
      (Platform.isIOS && _usesIosAvPlayer);
  // Android adopted-handoff: set once the native launch failed and the
  // embedded fallback is taking over (ends the transparent handoff window).
  bool _nativeLaunchFailed = false;
  bool _isNativeFullscreen = false;
  bool _nativeControlsVisible = true;
  bool _nativeTeardownScheduled = false;
  bool _loggedActiveVo = false;
  bool _loggedHwdec = false;
  /// The last *printed* video-params line — either a complete `video
  /// format=…` line or the `video cleared` sentinel — so logging stays
  /// change-only across both. An incomplete, non-null params set (mpv filling
  /// fields in one at a time while a stream opens) never reaches here at all;
  /// see the `videoParams` listener in [initState].
  String? _lastVideoParamsLog;
  // HDR10+ detection (Windows/mpv). mpv has no clean "has HDR10+" flag, so we
  // infer it from the ST2094-40 scene dynamic-metadata sub-properties — which are
  // zero for plain HDR10 and, unlike max-pq-y, aren't synthesised by
  // `hdr-compute-peak`. Conservative: stays false (→ "HDR10 · PQ") on any
  // absence/error, only flips true once a PQ stream clearly carries scene metadata.
  bool _hdr10Plus = false;
  bool _probingHdr10Plus = false;
  DateTime? _ignoreNativeInputUntil;
  int? _windowsNativeSurface;
  // VOD resume plumbing (null when untracked / live).
  Timer? _positionPersistTimer;
  Duration? _pendingEmbeddedResume;

  /// Index into [kAspectModes]: the user's stored choice if they have one,
  /// otherwise [defaultAspectModeIndex] — Fill on a television, Fit on a
  /// desktop, and on a handset whatever the window's shape asks for (so
  /// portrait opens Fit rather than on a sliver of the frame), for the reasons
  /// documented there.
  ///
  /// Resolved with no `container`, so the default reads the host window — which
  /// is what this fullscreen route fills.
  ///
  /// The native surface's initial `panscan` is derived from this same index
  /// rather than hardcoded, so the overlay's chip can never name a mode the
  /// picture isn't in.
  late int _aspectModeIndex = resolveAspectModeIndex(widget.initialAspectLabel);

  static const List<double> _speedOptions = <double>[
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    2.0,
  ];

  // Whether playback is *currently* on the native HWND surface. Starts from the
  // initial SDR/HDR decision (`preferWindowsEmbedded`) but flips true when an
  // SDR-adopted embedded stream turns out HDR and escalates
  // (`_maybeEscalateWindowsNative`), so the runtime gates below track the actual
  // surface rather than the initial choice. `late` so it can read `widget`.
  late bool _windowsNativeActive =
      Platform.isWindows && !widget.preferWindowsEmbedded;
  // Windows embedded→native escalation guards (one-shot, re-entry-blocked),
  // mirroring the Linux `_linuxEscalated`/`_linuxEscalating` pair.
  bool _windowsEscalated = false;
  bool _windowsEscalating = false;
  bool get _usesWindowsNativeSurface => _windowsNativeActive;
  bool get _usesLinuxNativeSurface => Platform.isLinux;

  /// True when a *separate* engine owns playback and the media_kit [_player]
  /// sits idle: the Linux native mpv process, the Android native HDR Activity,
  /// the iOS presented AVPlayer controller. Events from `_player` then describe
  /// a stopped engine rather than the stream, and playback state (position,
  /// resume point) must come from — or be handed to — that engine instead.
  ///
  /// **Windows is deliberately excluded even while `_nativePlaybackLaunched` is
  /// true.** Its native HWND surface is this same `_player` presenting through a
  /// `vo` swap, so `_player` is the authority there. Testing
  /// `_nativePlaybackLaunched` directly is the recurring bug — it starts `true`
  /// on Windows for every non-preview open — so prefer this getter for any
  /// "does this player own playback?" question.
  bool get _separateEngineOwnsPlayback =>
      _linuxNativeSession != null ||
      ((Platform.isAndroid || Platform.isIOS) && _nativePlaybackLaunched);

  /// True where [PlayerVideoSurface] builds the app's own
  /// [EmbeddedPlayerControls] — mirrors the platform test in its `build`.
  ///
  /// Gates the overlay-specific key bindings (mute/info/favorite/volume). It
  /// matters most for what it **excludes**: Android's embedded path is
  /// media_kit's stock Material controls, whose buttons are focus targets that
  /// a TV D-pad walks with Up/Down — binding those arrows here would swallow
  /// the traversal and strand the user on that fallback surface.
  bool get _usesSharedEmbeddedOverlay =>
      Platform.isLinux || Platform.isWindows || Platform.isIOS;
  LinuxNativeSession? _linuxNativeSession;
  StreamSubscription<String>? _linuxNativeControlSub;
  StreamSubscription<LinuxNativePlaybackSignal>? _linuxNativePlaybackSub;
  bool _linuxNativeClosing = false;

  /// True once the native mpv reported its first file-loaded/playback-restart
  /// for the current session — gates the preview→native handoff blackout and
  /// keeps initial buffering out of the stall watchdog.
  bool _linuxNativeStarted = false;

  /// One-shot guard for the Linux embedded→native escalation: once the
  /// embedded player reports a PQ/HLG source on Wayland we escalate to native
  /// mpv exactly once and never re-escalate or de-escalate (see
  /// `_maybeEscalateLinuxNative`). `_linuxEscalating` blocks re-entry while the
  /// (async) escalation is mid-flight.
  bool _linuxEscalated = false;
  bool _linuxEscalating = false;

  /// Android adopted-handoff window: this route (pushed non-opaque by the
  /// caller) stays fully transparent so the channel list — including the
  /// preview's frozen last frame — remains visible until the native Activity's
  /// first frame covers it. No black flash in between. Ends if the native
  /// launch fails and the embedded fallback needs a real surface.
  bool get _transparentHandoff =>
      Platform.isAndroid && widget.adoptNativePreview && !_nativeLaunchFailed;

  @override
  void initState() {
    super.initState();
    // Both native-player platforms call back over this channel: Windows sends
    // input/control/closed events for its GDI overlay; Android sends `nativeClosed`
    // when its native Activity finishes. Without the Android handler, backing out
    // of the native player leaves this route stranded on the black overlay until a
    // second Back press — register it so `nativeClosed` pops us straight to the list.
    // iOS shares the same channel: the presented IptvsPlayerViewController
    // sends `nativeClosed` on dismiss, `nativePlayback`/`engineFailed` when
    // AVPlayer can't play the container, and *calls in* for `resolveAgain`.
    if (Platform.isWindows || Platform.isAndroid || Platform.isIOS) {
      _hdrToken = _hdrOwner.claim(_handleNativeHdrMethodCall);
    }
    // Only iOS needs lifecycle awareness here, for the deferred engineFailed
    // fallback (see [_handleIosEngineFailed]): reopening libmpv while the app
    // is backgrounded behind a PiP window would burn a provider connection with
    // nothing on screen. Registering unconditionally would add a no-op observer
    // on every platform, so gate it. This is deliberately only *one* of the
    // deferral's wake paths — see [decideIosFallbackAction] — because whether
    // iOS delivers a Flutter lifecycle transition around an `.overFullScreen`
    // presentation or a PiP entry is not knowable from this repo.
    if (Platform.isIOS) {
      WidgetsBinding.instance.addObserver(this);
      _lifecycleObserverRegistered = true;
    }

    // Show errors once as an overlay rather than a stream of snackbars. On a live
    // stream, auto-reconnect instead of surfacing a terminal error.
    _subs.add(
      _player.stream.error.listen((message) {
        _logPlayback('error ${_redactPlayback(message)}');
        if (!mounted) return;
        if (_isLive) {
          _reconnectLive(force: true, kind: 'error');
        } else {
          setState(() => _error = message);
        }
      }),
    );
    // Track buffering for the live reconnect watchdog.
    _subs.add(_player.stream.buffering.listen((value) => _buffering = value));
    // Clean server-side EOF (mpv eof-reached → completed=true, buffering=false)
    // is invisible to the buffering-gated watchdog above — treat it as a live
    // drop, like the Linux-native end-file signal. App-initiated stop() emits
    // completed=false, so teardown and the native handoff never trip this.
    _subs.add(
      _player.stream.completed.listen((completed) {
        if (!mounted) return;
        // Only suppress when a *separate* engine plays and this `_player` is
        // idle: the Linux native mpv process, or the Android native Activity.
        // The Windows native HWND path still plays through this same `_player`
        // (mpv presents via a `vo` swap), so `_nativePlaybackLaunched` being
        // true there must NOT suppress the reconnect — its `completed` is a real
        // live EOF and `_reconnectLive` reopens `_player` on the HWND surface.
        // iOS's AVPlayer *is* a separate engine (a presented view controller,
        // like Android's Activity), so it suppresses like Android: this
        // `_player` is idle and its `completed` describes nothing.
        if (!shouldReconnectOnCompleted(
          completed: completed,
          isLive: _isLive,
          nativeSessionActive: _separateEngineOwnsPlayback,
        )) {
          // `completed=false` is the player leaving EOF (a reopen, or an
          // app-initiated stop): whatever the pending EOF was waiting to
          // retry no longer describes the stream.
          if (!completed) _endedPending = false;
          return;
        }
        // A *level*, not just this edge: if the rate limit suppresses the
        // reconnect below, `_pollLiveReconnect` retries it rather than
        // losing the EOF forever (see [shouldReloadStalledLive]).
        _endedPending = true;
        _logPlayback('live stream completed (clean EOF) — reconnecting');
        _reconnectLive(force: true, kind: 'ended');
      }),
    );
    if (_isLive) {
      _reconnectTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        // Measurement first, then the (entirely unchanged) watchdog decision.
        // Deliberately the same tick rather than a second timer: a latency
        // sample must never be able to reorder, delay or skip a reconnect.
        _sampleLiveLatency();
        // Fire-and-forget: an mpv property read is async, but nothing it
        // reads or writes feeds the reconnect decision below, so it must
        // never be awaited into this tick.
        unawaited(_pollUpstreamEof());
        _pollLiveReconnect();
      });
      ResourceCounters.incReconnectTimers();
    }
    // VOD resume: persist the position periodically (plus on dispose and via
    // the native player's nativeClosed payload), so a crash mid-film loses at
    // most half a minute.
    if (widget.playback != null && !_isLive) {
      _positionPersistTimer = Timer.periodic(
        const Duration(seconds: 30),
        (_) => _persistPlaybackPosition(),
      );
      final resume = widget.playback!.resumeFrom;
      if (resume != null && resume > Duration.zero) {
        _pendingEmbeddedResume = resume;
      }
    }
    // Embedded resume: seek once the duration is known (a cold seek right
    // after open can land before the demuxer is ready). This covers the
    // **Windows native HWND surface** too — it is this same `_player` — which
    // is why the guard is [_separateEngineOwnsPlayback] and not
    // `_nativePlaybackLaunched` (see [shouldApplyEmbeddedResume]).
    _subs.add(
      _player.stream.duration.listen((duration) {
        final resume = _pendingEmbeddedResume;
        if (resume == null) return;
        final separateEngine = _separateEngineOwnsPlayback;
        if (!shouldApplyEmbeddedResume(
          pendingResume: resume,
          duration: duration,
          nativeSessionActive: separateEngine,
        )) {
          // Settle the resume only once this engine has really decided: a
          // zero duration means "not known yet", and a separate engine means
          // this `_player` may still take over as the embedded fallback.
          if (duration > Duration.zero && !separateEngine) {
            _pendingEmbeddedResume = null;
          }
          return;
        }
        _pendingEmbeddedResume = null;
        _logPlayback('resume seek to ${resume.inSeconds}s');
        unawaited(_player.seek(resume));
      }),
    );
    _subs.add(
      _player.stream.log.listen((entry) {
        // ffmpeg-prefixed lines (UDTA/timescale demux noise, alternating
        // `hevc: Could not find ref with POC …` / `Error constructing the frame
        // RPS` decode complaints) are non-fatal diagnostics, amplified by the
        // shared libav av_log callback relaying the native engine's software
        // decode out through media_kit's log stream. Drop them at both warn and
        // error level — genuine fatal playback failures arrive on stream.error,
        // not here — except FFmpeg's HTTP transport lines, the only record of
        // a reconnect attempt (see [shouldRelayMpvLog]).
        if (!shouldRelayMpvLog(
          level: entry.level,
          prefix: entry.prefix,
          text: entry.text,
        )) {
          return;
        }
        _logPlaybackDeduped(
          '${entry.level} ${entry.prefix}: ${_redactPlayback(entry.text)}',
        );
      }),
    );
    _subs.add(
      _player.stream.audioParams.listen((params) {
        _logPlayback(
          'audio format=${params.format} channels=${params.channels} '
          'rate=${params.sampleRate}',
        );
      }),
    );
    _subs.add(
      _player.stream.track.listen((track) {
        _logPlayback(
          'selected tracks video=${_trackSummary(track.video)} '
          'audio=${_trackSummary(track.audio)}',
        );
        _syncNativeControlState();
      }),
    );
    _subs.add(
      _player.stream.tracks.listen((tracks) {
        final audio = tracks.audio
            .where((track) => track.id != 'auto' && track.id != 'no')
            .map(_trackSummary)
            .join('; ');
        final video = tracks.video
            .where((track) => track.id != 'auto' && track.id != 'no')
            .map(_trackSummary)
            .join('; ');
        final subtitles = tracks.subtitle
            .where((track) => track.id != 'auto' && track.id != 'no')
            .map(_trackSummary)
            .join('; ');
        _logPlayback(
          'available tracks video=[${video.isEmpty ? 'none' : video}] '
          'audio=[${audio.isEmpty ? 'none' : audio}] '
          'subtitles=[${subtitles.isEmpty ? 'none' : subtitles}] '
          'externalSubtitles=${_stream.subtitles.length}',
        );
        _syncNativeControlState();
      }),
    );
    _subs.add(
      _player.stream.videoParams.listen((params) {
        // mpv re-emits identical video-params repeatedly; only log on change so
        // the exportable diagnostics log stays readable. It also emits this
        // event *while still filling the fields in* as a stream opens (format
        // first, then w/h, then the scaled display size) — a half-filled
        // params set logged `video format=null w=null h=null display=nullxnull
        // …` to the owner's export twice in a row for no reason. Log only a
        // **complete** set ([hasCompleteVideoParams]), or, once every one of
        // these fields has gone back to null (a file unload,
        // [isClearedVideoParams]), a single `video cleared` line instead —
        // both share the same change-only dedupe.
        if (hasCompleteVideoParams(params)) {
          final line = videoParamsLogLine(params);
          if (line != _lastVideoParamsLog) {
            _lastVideoParamsLog = line;
            _logPlayback(line);
          }
        } else if (isClearedVideoParams(params) &&
            _lastVideoParamsLog != 'video cleared') {
          _lastVideoParamsLog = 'video cleared';
          _logPlayback('video cleared');
        }
        unawaited(_logActiveVideoOutput());
        unawaited(_probeHdr10Plus(params));
        unawaited(_maybeEscalateLinuxNative(params));
        unawaited(_maybeEscalateWindowsNative(params));
      }),
    );
    // Clear the error overlay once playback actually starts.
    _subs.add(
      _player.stream.playing.listen((playing) {
        if (playing && _error != null && mounted) setState(() => _error = null);
        _syncNativeControlState();
      }),
    );
    // Continuous streams (position ticks several times a second, duration/
    // volume piggyback on them) go through the throttle — shipping the full
    // control-state map over the MethodChannel per tick is pure churn while
    // the overlay is hidden, and 2 Hz is plenty for a visible scrubber.
    // Discrete events (track change, play/pause, user commands) keep calling
    // _syncNativeControlState directly so the overlay never lags input.
    _subs.add(_player.stream.position.listen((_) => _requestControlSync()));
    _subs.add(_player.stream.duration.listen((_) => _requestControlSync()));
    _subs.add(_player.stream.volume.listen((_) => _requestControlSync()));

    _wireZapController();

    _open();
  }

  // ── Live zapping ───────────────────────────────────────────────────────────

  /// Hands the zap controller the two things only this route can do — stop the
  /// current stream and play the next one on the surface already in use — and
  /// subscribes to its cursor so the banner/overlay follow a held key
  /// immediately, well before the settled channel is resolved.
  void _wireZapController() {
    final zap = _zap;
    if (zap == null) return;
    zap.onStopCurrent = _zapStopCurrent;
    zap.onPlay = _zapPlay;
    // The one thing the quick list asks the *route* to do: end the live
    // session so the channel list can open catch-up, which is VOD-shaped and
    // deliberately never played in place (see
    // [LiveZapController.pendingCatchup]).
    zap.onExitRequested = _back;
    zap.addListener(_onZapChanged);
  }

  /// When the zap controller last notified, in epoch milliseconds.
  ///
  /// Only the Linux native overlay reads it (through the `zap` block of the
  /// `iptvs-state` push): it keys the banner's 3 s auto-hide, so each press
  /// restarts the countdown while an unrelated state push — an aspect cycle,
  /// the reconnect chip — carries the same stamp and leaves the banner alone.
  /// Kotlin's `PlayerUiState.zapBannerAtMs` is the same value on the same job.
  /// 0 means "no zap has happened yet", which the overlay must not draw.
  int _zapBannerAtMs = 0;

  void _onZapChanged() {
    if (!mounted) return;
    // The embedded overlay reads title / EPG / favourite / aspect through the
    // accessors above, so a rebuild is how it follows the cursor.
    setState(() {});
    _zapBannerAtMs = DateTime.now().millisecondsSinceEpoch;
    unawaited(_pushZapBanner());
    unawaited(_pushQuickList());
  }

  /// The cursor's banner, as the Linux native overlay's `iptvs-state` push
  /// carries it. Null when this route has no zap session, which is what keeps
  /// a non-zapping session's pushes byte-identical to before.
  Map<String, Object?>? _zapOverlayPayload() {
    final zap = _zap;
    if (zap == null) return null;
    return <String, Object?>{...zap.bannerPayload(), 'atMs': _zapBannerAtMs};
  }

  /// The quick list as the Linux native overlay's `iptvs-state` push carries
  /// it — a **sibling** of the `zap` block, not a field inside it, because
  /// the two describe different things (the banner is the cursor's channel,
  /// the quick list is a browsable list that may be showing a different
  /// source's categories entirely) and they carry colliding key names.
  ///
  /// Null when this route has no zap session; a closed list is pushed as
  /// `{open: false, …}` so the Lua side always has something to tear down
  /// with rather than having to treat "absent" as "close".
  Map<String, Object?>? _quickListOverlayPayload() => _zap?.quickListPayload();

  /// The shared Flutter overlay's quick list, or null off any route that
  /// doesn't zap. The overlay draws it itself from this pure value object —
  /// the exact arrangement [ZapBannerState] already uses, for the same
  /// libmpv-free-testability reason.
  ZapQuickListState? _quickListState() {
    final zap = _zap;
    if (zap == null || !_isLive) return null;
    return zap.quickList;
  }

  /// Pushes the quick list to a native surface that draws its own chrome.
  /// Same transport, tolerance and Linux special case as [_pushZapBanner].
  Future<void> _pushQuickList() async {
    final zap = _zap;
    if (zap == null) return;
    if (_linuxNativeSession != null) {
      // Already carried by the `iptvs-state` push [_pushZapBanner] sent.
      return;
    }
    if (!(_separateEngineOwnsPlayback || _usesWindowsNativeSurface)) return;
    try {
      await _nativeHdrPlayer.invokeMethod<void>(
        'setQuickList',
        zap.quickListPayload(),
      );
    } on MissingPluginException {
      // Native half not implemented on this platform/build — expected until
      // the Kotlin/C++ renderers land against this payload.
    } catch (error) {
      _logPlayback('zap quick list push failed: ${_redactPlayback('$error')}');
    }
  }

  /// The Phase 3 counterpart of [_pushZapBanner] for the shared Flutter
  /// overlay (Linux, and the Windows SDR preview→fullscreen surface): builds
  /// [ZapBannerState] from the same cursor snapshot, rather than pushing a
  /// wire payload to a native surface. Null off any route that doesn't zap —
  /// VOD, catch-up, and a live open with no zap range all carry no banner.
  ZapBannerState? _zapBannerState() {
    final zap = _zap;
    if (zap == null || !_isLive) return null;
    final entry = zap.current;
    final guide = zap.cursorEpg;
    return ZapBannerState(
      revision: zap.bannerRevision,
      channelNumber: entry.number,
      channelName: entry.name,
      logoUrl: entry.channel.logo,
      digits: zap.digitBuffer,
      message: zap.message,
      position: zap.index + 1,
      total: zap.entries.length,
      epgNow: guide.now,
      epgNext: guide.next,
    );
  }

  /// Pushes the cursor's presentation to a native surface that draws its own
  /// chrome. Fire-and-forget and failure-tolerant: until the Kotlin/C++ halves
  /// land (Phase 2/4) this method simply isn't implemented natively, and a
  /// banner that doesn't draw must never break playback.
  Future<void> _pushZapBanner() async {
    final zap = _zap;
    if (zap == null) return;
    // Linux's native surface draws its chrome in mpv's own OSD, not through a
    // method channel: its banner rides the `iptvs-state` push the Lua overlay
    // already parses. Checked first because `_separateEngineOwnsPlayback` is
    // true there too, and `setZapBanner` has no Linux native half to reach.
    if (_linuxNativeSession != null) {
      await _pushLinuxOverlayState();
      return;
    }
    if (!(_separateEngineOwnsPlayback || _usesWindowsNativeSurface)) return;
    try {
      await _nativeHdrPlayer.invokeMethod<void>(
        'setZapBanner',
        zap.bannerPayload(),
      );
    } on MissingPluginException {
      // Native half not implemented on this platform/build — expected.
    } catch (error) {
      _logPlayback('zap banner push failed: ${_redactPlayback('$error')}');
    }
  }

  /// Frees the provider connection before the next channel is resolved.
  ///
  /// Single-connection accounts refuse a second `create_link` while the first
  /// stream is still open, so this is not an optimisation. The engines that
  /// own playback out of process stop as part of applying the new locator
  /// (`zapTo` on Android/iOS, `loadfile … replace` on Linux native), so only
  /// the surfaces this `_player` actually drives stop here.
  Future<void> _zapStopCurrent() async {
    if (_separateEngineOwnsPlayback) return;
    try {
      await _player.stop();
    } catch (error) {
      _logPlayback('zap stop failed: ${_redactPlayback('$error')}');
    }
  }

  /// Applies a settled zap on the surface already in use.
  ///
  /// **The surface never changes on a zap** (docs/player.md "Live zapping"):
  /// there is no de-escalation path anywhere, and building one would mean
  /// killing an mpv process (Linux) or tearing down an HWND (Windows) every
  /// time the user crossed an HDR/SDR boundary. What *is* re-armed is the
  /// one-shot embedded→native escalation, so a newly zapped-to HDR channel on
  /// an embedded surface still gets its single chance at a real HDR surface.
  Future<void> _zapPlay(StreamInfo stream, ZapEntry entry) async {
    if (!mounted) return;
    _stream = stream;
    _logPlayback(
      'zap play source=${entry.sourceName} channel=${entry.name} '
      'id=${entry.channelId}',
    );
    // Per-channel presentation. Favourite and aspect are per *owning* source,
    // which a cross-source zap changes.
    _favorite = _zap?.isFavorite ?? _favorite;
    _aspectModeIndex = resolveAspectModeIndex(_zap?.aspectLabel);
    // A new stream deserves its own single escalation chance, and its own HDR
    // probe — the flags are otherwise spent for the whole session.
    _windowsEscalated = false;
    _linuxEscalated = false;
    _hdr10Plus = false;
    _lastVideoParamsLog = null;
    // The stop above was ours, not a drop: reset every watchdog counter so the
    // new channel starts on a clean stall clock and full backoff budget.
    _reconnectAttempt = 0;
    _lastReconnectMs = 0;
    _stalledSinceMs = 0;
    _buffering = false;
    _endedPending = false;
    _liveSynced = true;
    _resetLiveLatency('zap');
    if (_reconnecting) {
      _reconnecting = false;
      _onReconnectingChanged();
    }

    if (_separateEngineOwnsPlayback && !_usesLinuxNativeSurface) {
      // Android's Activity / iOS's presented controller own the engine; they
      // stop, rebuild if the headers or preset changed, and reload.
      await _invokeNativeZapTo(stream, entry);
    } else if (_linuxNativeSession != null) {
      final session = _linuxNativeSession!;
      await session.command(
        LinuxNativeSession.buildHeaderFieldsCommand(stream.headers),
      );
      await session.command(['set_property', 'force-media-title', entry.name]);
      await session.command(['loadfile', stream.url, 'replace']);
      await _pushLinuxOverlayState();
    } else {
      // Embedded, and the Windows native HWND — which is this same `_player`
      // presenting through a `vo` swap, so it reopens exactly the way
      // `_goToLive` does, on the surface it already holds.
      final platform = _player.platform;
      if (platform is NativePlayer) {
        for (final option in mpvBufferOptions(_bufferPreset).entries) {
          try {
            await platform.setProperty(option.key, option.value);
          } catch (error) {
            _logPlayback('warn mpv zap ${option.key} failed: $error');
          }
        }
        if (stream.headers.isNotEmpty) {
          await _setNativeHeaderOptions(platform, stream.headers);
        }
      }
      await _player.open(
        Media(
          stream.url,
          httpHeaders: stream.headers.isEmpty ? null : stream.headers,
        ),
      );
    }
    if (!mounted) return;
    setState(() {});
    await _syncNativeControlState();
    await _pushZapBanner();
  }

  /// The outbound half of the zap wire contract for an engine that owns
  /// playback out of process. Carries the new locator *and* everything the
  /// native overlay presents, because a zap changes all of it at once.
  ///
  /// Never logged: the payload holds a provider locator and its headers.
  Future<void> _invokeNativeZapTo(StreamInfo stream, ZapEntry entry) async {
    try {
      await _nativeHdrPlayer.invokeMethod<Map<Object?, Object?>>('zapTo', {
        'url': stream.url,
        'headers': stream.headers,
        'title': entry.name,
        'sourceName': entry.sourceName,
        if (entry.number != null) 'channelNumber': entry.number,
        'channelName': entry.name,
        if (entry.channel.logo != null) 'logoUrl': entry.channel.logo,
        'isLive': true,
        'bufferPreset': _bufferPreset.storageName,
        'aspect': kAspectModes[_aspectModeIndex].label,
        'canFavorite': _canFavorite,
        'isFavorite': _favorite,
        ..._epgPayload(),
      });
    } on MissingPluginException {
      // Phase 2 hasn't landed on this platform yet: the native engine keeps
      // playing the previous channel rather than the app crashing. Logged so a
      // report of "the banner moves but the picture doesn't" is readable.
      _logPlayback('zap unsupported by native player (zapTo not implemented)');
    } catch (error) {
      _logPlayback('zap apply failed: ${_redactPlayback('$error')}');
    }
  }

  /// Routes one command from the shared zap vocabulary, whichever surface it
  /// came from. Returns whether the controller consumed it.
  bool _handleZapCommand(ZapCommand command) {
    final zap = _zap;
    if (zap == null || !_isLive) return false;
    if (command.kind == ZapCommandKind.favorite) {
      // The native overlay owns its own star and reports the new state; this
      // side has to follow it, or the *next* `zapTo` payload would push a
      // stale `isFavorite` back and undo the toggle on the surface that made
      // it. (The close-time `RESULT_FAVORITE` is the other, idempotent half.)
      final value = command.value == 1;
      if (_favorite != value && mounted) setState(() => _favorite = value);
    }
    return zap.handleCommand(command);
  }

  /// Whether the **arrow** keys currently belong to zapping on this surface.
  ///
  /// Deliberately narrower than the other zap keys: digits, page and channel
  /// keys are unambiguous, while arrows are also how a visible overlay is
  /// navigated. Evaluated at press time, never at build time — the chrome's
  /// visibility changes without rebuilding this widget.
  ///
  /// Excluded on purpose: the Windows native HWND surface (its GDI overlay
  /// owns its own keyboard ring), any out-of-process engine (its own surface
  /// has the focus), and Android's embedded fallback, whose stock media_kit
  /// controls are focus targets a TV D-pad walks with Up/Down — binding the
  /// arrows there would strand the user on that surface.
  bool get _zapArrowKeysActive {
    if (_zap == null || !_isLive) return false;
    if (!_usesSharedEmbeddedOverlay) return false;
    if (_usesWindowsNativeSurface || _separateEngineOwnsPlayback) return false;
    return !(_embeddedSurfaceKey.currentState?.chromeVisible ?? false);
  }

  /// Whether the unambiguous zap keys (digits, PageUp/Down, CHANNEL_UP/DOWN,
  /// LAST_CHANNEL) are live — the same surfaces, but regardless of chrome.
  bool get _zapDirectKeysActive {
    if (_zap == null || !_isLive) return false;
    if (!_usesSharedEmbeddedOverlay) return false;
    return !(_usesWindowsNativeSurface || _separateEngineOwnsPlayback);
  }

  /// Whether the in-player quick list is on screen. While it is, the arrows
  /// belong to **it** rather than to channel up/down — the list is the thing
  /// the user is looking at, and nothing may change channel behind it except
  /// an explicit OK on a row (see [LiveZapController.handleCommand]).
  bool get _zapListOpen => _zap?.quickListOpen ?? false;

  /// A zap keypress deliberately does **not** call [_handlePlaybackInput]:
  /// revealing the chrome on the first Up would hand the second Up to the
  /// control row instead of the next channel, which is the opposite of what
  /// the key was pressed for. The banner is what acknowledges the press.
  bool _handleZapInput(ZapCommand command) => _handleZapCommand(command);

  /// `GUIDE` / `G` / the control row's quick-list button: open the list, or
  /// close it if it is already up. A dedicated opener that did nothing the
  /// second time reads as a dead key (and a dead button).
  void _toggleQuickList() {
    _handleZapInput(
      ZapCommand(
        _zapListOpen ? ZapCommandKind.closeList : ZapCommandKind.openList,
      ),
    );
  }

  /// Whether this route can open the quick list at all — what gates the
  /// control row's quick-list button on the shared Flutter overlay. Live plus
  /// a zap session; the pointer/touch counterpart of the `G`/`GUIDE` keys,
  /// which is the only way a mouse or a finger can reach the list.
  bool get _zapEnabled => _zap != null && _isLive;

  Future<void> _open() async {
    if (mounted) setState(() => _error = null);
    // A fresh open, or a preview->fullscreen claim of an already-running
    // engine — the same thing as far as the measurement is concerned: this
    // stream starts at the live edge and its drift starts at zero.
    _resetLiveLatency(widget.existingPlayer != null ? 'claim' : 'load');
    _showNativeControls(scheduleHide: false);
    _logPlayback(
      'open live=$_isLive url=${_redactPlayback(_stream.url)} '
      'surface=${_usesWindowsNativeSurface
          ? 'native-windows'
          : _usesLinuxNativeSurface
          ? (widget.preferLinuxNative ? 'linux-native-attempt' : 'linux-embedded')
          : 'embedded'} '
      'headers=${_stream.headers.keys.join(',')} '
      'instance=${identityHashCode(this)} adopted=${widget.existingPlayer != null}',
    );

    if (await _tryOpenNativeHdrPlayer()) {
      if (mounted) setState(() => _nativePlaybackLaunched = true);
      // iOS: seed the presented controller's chrome and its `MPNowPlayingInfo`
      // entry with the presentation state (title, source, EPG, favorite). The
      // `open` payload carried the same fields, but this is the only push the
      // route makes deterministically once the controller exists, and it is
      // what keeps Now Playing correct after a live EPG rollover. Inert
      // everywhere else — `_drivesNativeControlState` is false on Android, and
      // Windows never reaches this branch.
      unawaited(_syncNativeControlState());
      // The native Activity now owns playback of this stream from scratch —
      // an adopted (preview) player isn't rendered anywhere and would just
      // waste decode/bandwidth (and, if unmuted, double up audio) left
      // running behind it.
      if (widget.existingPlayer != null) unawaited(_player.pause());
      return;
    }

    if (_usesLinuxNativeSurface && widget.preferLinuxNative) {
      // Wayland+HDR same-channel handoff ([FullscreenHandoff.stopResolveFresh]):
      // the channel list already stopped the preview and re-resolved [stream]
      // fresh (the native mpv process can't adopt a running engine, so no
      // existingPlayer was handed over). Go straight to native — this is the
      // honest fresh-open cost of real Wayland HDR output. SDR and X11 never
      // set this flag (native buys nothing there); they open embedded below,
      // and only escalate to native if the source turns out to be PQ/HLG on
      // Wayland (see `_maybeEscalateLinuxNative`).
      if (await _startLinuxNativeSession(_stream)) return;
      _logPlayback('native linux player unavailable; using embedded fallback');
    }

    // Adopted-handoff path that failed to launch natively: the preview's shared
    // engine was deliberately left playing (seamless handoff), but this route is
    // now about to open the stream itself — silence the engine or the audio
    // doubles up behind the embedded fallback.
    if (widget.adoptNativePreview) {
      try {
        await const MethodChannel('iptvs/native_preview')
            .invokeMethod<void>('pause');
      } catch (_) {}
    }

    int? nativeWindowHandle;
    if (_usesWindowsNativeSurface) {
      nativeWindowHandle = await _createWindowsNativeHdrSurface();
      if (nativeWindowHandle == null) {
        // No native HWND to hand mpv's `wid`/`vo` to: proceeding would leave
        // audio-only playback behind a black overlay with no visible failure
        // (embeddedVideoOptionsForPlatform() is empty on Windows and
        // _controller is null, so nothing ever renders). Surface the same
        // error/Retry overlay VOD errors use instead — Retry re-runs _open,
        // including this surface-creation attempt.
        if (mounted) {
          setState(() {
            _nativePlaybackLaunched = false;
            _error = "Couldn't create the video surface.";
          });
        }
        return;
      }
    } else if (mounted) {
      // The embedded surface is taking over (on Android: the native channel
      // itself failed). Build the VideoController now, before the mpv options
      // below land — its creation sets `vo`/`hwdec` itself, and on Android it
      // was deliberately skipped until this point.
      _ensureEmbeddedController();
      setState(() {
        _nativePlaybackLaunched = false;
        _nativeLaunchFailed = true;
      });
      // iOS: media_kit no longer activates `AVAudioSession` itself
      // (`iosManageAudioSession: false`), so this engine would play **silently**
      // until the route claims the session. Awaited so the claim lands before
      // mpv brings its audio output up. Reached both by an mpv-routed open
      // (`selectIosEngine` chose mpv, so `_tryOpenNativeHdrPlayer` declined) and
      // by an AVPlayer-routed open whose native launch failed outright. Inert on
      // every other platform.
      await _iosAudioSession.acquire();
    }

    // Keep a backward cache so scrubbing back through a VOD doesn't refetch
    // already-downloaded data. (Forward cache comes from bufferSize above.)
    final platform = _player.platform;
    if (platform is NativePlayer) {
      await _configureNativePlayer(platform, nativeWindowHandle);
    }

    // headers carry things like a MAG User-Agent for Stalker; empty for plain HLS.
    if (_stream.headers.isNotEmpty && platform is NativePlayer) {
      await _setNativeHeaderOptions(platform, _stream.headers);
    }

    // An adopted player is already open and playing this exact stream — the
    // preview it came from resolved and opened it moments ago. On Windows that
    // only holds once the native HDR surface above was actually created (the
    // properties just applied re-pointed its video output at that surface); if
    // surface creation failed, fall through to a fresh open like any other
    // Windows playback. Off Windows there's no separate surface to switch —
    // the embedded VideoController already adopted the same player/controller.
    final adopting = widget.existingPlayer != null;
    final canSkipOpen =
        adopting && (!_usesWindowsNativeSurface || nativeWindowHandle != null);
    if (canSkipOpen && _usesWindowsNativeSurface) _didWindowsHotSwap = true;
    if (!canSkipOpen) {
      await _player.open(
        Media(
          _stream.url,
          httpHeaders: _stream.headers.isEmpty ? null : _stream.headers,
        ),
      );
    }
    // Only force full volume when adopting a preview: the TV live preview plays
    // muted, so an adopted engine may arrive at zero volume and must be made
    // audible. A plain fresh open (default 100) or an error-overlay Retry must
    // NOT clobber a volume the user deliberately lowered.
    if (adopting) await _player.setVolume(100);
    if (canSkipOpen) await _player.play();
    _showNativeControls();
  }

  Future<bool> _tryOpenNativeHdrPlayer() async {
    // Android always tries (engine selection happens inside HdrPlayerActivity).
    // iOS only tries when `selectIosEngine` picked AVPlayer — an mpv-routed
    // stream must never present the native controller, since the presented
    // controller has no libmpv of its own (libmpv is only reachable from Dart
    // via media_kit; see docs/ios.md "engineFailed is a cross-language
    // handoff").
    if (!Platform.isAndroid && !(Platform.isIOS && _usesIosAvPlayer)) {
      return false;
    }
    final platformName = Platform.isIOS ? 'ios' : 'android';
    try {
      final opened = await _nativeHdrPlayer
          .invokeMethod<bool>('open', {
            'url': _stream.url,
            'title': _title,
            if (_sourceName != null) 'sourceName': _sourceName,
            'headers': _stream.headers,
            'isLive': _stream.isLive,
            'bufferPreset': _bufferPreset.storageName,
            // So the native fullscreen player opens on the same mode the rest
            // of the app is in, rather than its own compiled-in default.
            'aspect': kAspectModes[_aspectModeIndex].label,
            // Android-only: iOS has no shared-engine adoption to ask for (see
            // docs/ios.md "Known parity gaps" — every AVPlayer open is a fresh
            // resolve, and an `IosSharedEngine` analogue is a deferred idea).
            if (Platform.isAndroid) 'adoptShared': widget.adoptNativePreview,
            'resumeMs': widget.playback?.resumeFrom?.inMilliseconds ?? 0,
            'canFavorite': _canFavorite,
            'isFavorite': _favorite,
            // Whether this route has a zap session at all — what gates the
            // native overlay's quick-list button, the pointer half of
            // `GUIDE`/`G` (see docs/player.md, "The opener in the control
            // row"). Read off `widget.zap`, not `_zapEnabled`, because the
            // `open` payload is built before `_isLive` can change and the
            // natives read it as `EXTRA_ZAP_ENABLED` once, at launch; they
            // fail closed, so an older build that doesn't send it simply
            // draws no button.
            'zapEnabled': widget.zap != null,
            if (kDebugMode && PlayerScreen.debugSoakAutoCloseMs != null)
              'soakAutoCloseMs': PlayerScreen.debugSoakAutoCloseMs,
            ..._epgPayload(),
            'subtitles': _stream.subtitles
                .map(
                  (subtitle) => {
                    'url': subtitle.url,
                    'label': subtitle.label,
                    if (subtitle.language != null)
                      'language': subtitle.language,
                  },
                )
                .toList(growable: false),
          })
          .timeout(_nativeOpenTimeout);
      _logPlayback(
        opened == true
            ? 'native hdr player launched platform=$platformName'
            : 'native hdr player unavailable platform=$platformName',
      );
      return opened == true;
    } on TimeoutException {
      _logPlayback('native hdr player timed out platform=$platformName');
      return false;
    } on MissingPluginException catch (error) {
      _logPlayback('native hdr player missing: $error');
      return false;
    } on PlatformException catch (error) {
      _logPlayback('native hdr player failed: ${error.code} ${error.message}');
      return false;
    }
  }

  Future<int?> _createWindowsNativeHdrSurface() async {
    if (!Platform.isWindows) return null;
    try {
      final handle = await _nativeHdrPlayer
          .invokeMethod<int>('createSurface', {'topInset': 0, 'bottomInset': 0})
          .timeout(_nativeOpenTimeout);
      if (handle == null || handle == 0) {
        _logPlayback('native hdr surface unavailable platform=windows');
        return null;
      }
      _windowsNativeSurface = handle;
      if (mounted) setState(() => _nativePlaybackLaunched = true);
      await _syncNativeControlState();
      _logPlayback('native hdr surface created platform=windows hwnd=$handle');
      return handle;
    } on TimeoutException {
      _logPlayback('native hdr surface timed out platform=windows');
      return null;
    } on MissingPluginException catch (error) {
      _logPlayback('native hdr surface missing: $error');
      return null;
    } on PlatformException catch (error) {
      _logPlayback('native hdr surface failed: ${error.code} ${error.message}');
      return null;
    }
  }

  void _scheduleWindowsNativeTeardown({bool prepared = false}) {
    if (!Platform.isWindows || _nativeTeardownScheduled) return;
    _nativeTeardownScheduled = true;
    if (!prepared) unawaited(_prepareWindowsNativeExit());
  }

  Future<void> _prepareWindowsNativeExit() async {
    if (!Platform.isWindows) return;
    // Closing the window disposes the player while this is still queued, and
    // media_kit throws on a disposed player. Already silent is the goal here.
    _player.setVolume(0).ignore();
    _player.pause().ignore();
    try {
      await _nativeHdrPlayer
          .invokeMethod<bool>('prepareExit')
          .timeout(_nativeExitTimeout);
    } on TimeoutException {
      _logPlayback('native hdr prepare exit timed out platform=windows');
    } catch (error) {
      _logPlayback('native hdr prepare exit failed: $error');
    }
    // Tear down our own tracking regardless of the native reply — we're
    // leaving the native surface, so a hung/failed prepareExit must not strand
    // the Dart state (and block the route pop) with a stale surface handle.
    _windowsNativeSurface = null;
    _isNativeFullscreen = false;
    _nativeControlsVisible = true;
  }

  Future<void> _setNativeFullscreen(bool fullscreen) async {
    if (!Platform.isWindows) return;
    try {
      final changed = await _nativeHdrPlayer.invokeMethod<bool>(
        'setFullscreen',
        {'fullscreen': fullscreen, 'pinControls': !_player.state.playing},
      );
      if (mounted) {
        setState(() => _isNativeFullscreen = changed ?? fullscreen);
      }
      await _syncNativeControlState();
      _showNativeControls(scheduleHide: _player.state.playing);
    } catch (error) {
      _logPlayback('native fullscreen failed: $error');
    }
  }

  Future<void> _toggleNativeFullscreen() async {
    if (!_usesWindowsNativeSurface) return;
    _showNativeControls(scheduleHide: _player.state.playing);
    await _setNativeFullscreen(!_isNativeFullscreen);
  }

  /// Fullscreen for whichever surface is actually on screen.
  ///
  /// On **Windows this is a window operation, not a player one** — the runner's
  /// `setFullscreen` channel resizes the OS window, and `_setNativeFullscreen`
  /// gates only on `Platform.isWindows`, so it works just as well behind the
  /// embedded surface as behind the native one. The SDR path was previously
  /// sent to `media_kit_video`'s `toggleFullscreen`, which drives its own
  /// window handling and does nothing under this app's custom runner: the
  /// on-screen button (and `F`) were dead on the whole Windows SDR
  /// preview→fullscreen path while advertising themselves as working.
  ///
  /// On **Linux** `media_kit_video`'s toggle is not merely inert, it is wrong:
  /// `enterFullscreen` *pushes another route* holding a bare `Video` with
  /// media_kit's own stock controls. `PlayerScreen` is already a fullscreen
  /// route, so that would swap this app's entire overlay — EPG, badges,
  /// favourite star, go-to-live, the track menus, the Back ladder — for
  /// media_kit's default chrome, on top of the player the user is already in.
  /// Only the *window* half of what it does is wanted, which is exactly what
  /// `defaultEnterNativeFullscreen`/`defaultExitNativeFullscreen` are.
  ///
  /// Tracked in [_embeddedWindowFullscreen] because those two helpers are
  /// one-way calls with no state of their own.
  Future<void> _toggleFullscreenForCurrentSurface() async {
    // The native surface owns the GDI control overlay, so it alone may go
    // through `_toggleNativeFullscreen`.
    if (_usesWindowsNativeSurface) {
      await _toggleNativeFullscreen();
      return;
    }
    if (Platform.isWindows || Platform.isLinux) {
      // **Not `_setNativeFullscreen`.** That is not a pure window call: it
      // ends with `_syncNativeControlState()` + `_showNativeControls()`, which
      // on the *embedded* path spawns the native GDI control overlay — a
      // layered Win32 window whose teardown only the native surface manages.
      // It then outlived the player route and sat over the channel list
      // eating input. `Utils.EnterNativeFullscreen` is the window half on its
      // own, with no controls and no route push.
      await _setEmbeddedWindowFullscreen(!_embeddedWindowFullscreen);
      return;
    }
    _embeddedSurfaceKey.currentState?.togglePlayerFullscreen();
  }

  Future<void> _setEmbeddedWindowFullscreen(bool fullscreen) async {
    if (_embeddedWindowFullscreen == fullscreen) return;
    try {
      await (fullscreen
          ? defaultEnterNativeFullscreen()
          : defaultExitNativeFullscreen());
      _embeddedWindowFullscreen = fullscreen;
      if (mounted) setState(() {});
    } catch (error) {
      _logPlayback('window fullscreen failed: $error');
    }
  }

  /// Whether [_toggleFullscreenForCurrentSurface] has put the *window* into
  /// fullscreen on the Linux embedded path.
  bool _embeddedWindowFullscreen = false;

  // Windows always-on-top mini-player: a compact frameless topmost window,
  // draggable by its video area. Toggled with the M key; the native side owns
  // the geometry and restores the previous placement on exit.
  bool _isNativeMiniPlayer = false;

  Future<void> _toggleNativeMiniPlayer() async {
    if (!_usesWindowsNativeSurface) return;
    try {
      final mini = await _nativeHdrPlayer.invokeMethod<bool>('setMiniPlayer', {
        'mini': !_isNativeMiniPlayer,
      });
      _isNativeMiniPlayer = mini ?? !_isNativeMiniPlayer;
      _logPlayback('native mini-player=$_isNativeMiniPlayer');
      await _syncNativeControlState();
    } catch (error) {
      _logPlayback('native mini-player failed: $error');
    }
  }

  Future<dynamic> _handleNativeHdrMethodCall(MethodCall call) async {
    if (!mounted) return null;
    if (call.method == 'nativeInput') {
      final ignoreUntil = _ignoreNativeInputUntil;
      if (ignoreUntil != null && DateTime.now().isBefore(ignoreUntil)) {
        return;
      }
      _showNativeControls();
    } else if (call.method == 'nativeControl') {
      final command = call.arguments?.toString();
      if (command != null) await _handleNativeControlCommand(command);
    } else if (call.method == 'nativeZap') {
      // The inbound half of the zap wire contract. The native surface names a
      // *command*, never a channel — it holds no list and no cursor (see
      // `live_zap_controller.dart`), so an unknown or malformed string is
      // simply dropped rather than guessed at.
      final args = call.arguments;
      final raw = args is Map ? args['command']?.toString() : null;
      final command = parseZapCommand(raw);
      if (command != null) _handleZapCommand(command);
    } else if (call.method == 'resolveAgain') {
      // Inbound re-resolve for a native watchdog that owns playback out of
      // process (iOS's presented controller): Stalker `create_link` URLs carry
      // single-use `play_token`s, so after a portal-side kill the URL the
      // native side is holding is permanently dead and reloading it can never
      // succeed. `_freshLiveStream` already falls back to the original stream
      // when `resolveAgain` is unwired or throws, so this always answers with
      // something playable. `ChannelHandlerOwner`'s wrapper propagates the
      // return value straight back to the platform side.
      final fresh = await _freshLiveStream();
      return <String, Object?>{'url': fresh.url, 'headers': fresh.headers};
    } else if (call.method == 'nativeDiagnostic') {
      // A credential-free note from the native player (Android's
      // `MainActivity.logPlaybackDiagnostic`), recorded in the same exportable
      // log as Dart's own playback lines so a handoff can be read end to end:
      // `fullscreen open decision=…` from the channel list, then what the
      // Activity actually did with it. `_logPlayback` redacts regardless.
      final args = call.arguments;
      if (args is Map) {
        final note = args['note']?.toString();
        if (note != null && note.isNotEmpty) _logPlayback(note);
      }
    } else if (call.method == 'nativePlayback') {
      final args = call.arguments;
      if (args is! Map) return null;
      switch (args['event']) {
        case 'engineFailed':
          _handleIosEngineFailed(args);
        case 'hostVisibility':
          // Authoritative UIApplication/PiP state straight from Swift — the
          // wake signal for a deferred fallback that does not route through
          // Flutter's lifecycle plumbing (see [_handleIosHostVisibility]).
          _handleIosHostVisibility(args);
      }
    } else if (call.method == 'nativeClosed') {
      // The native Activity reports its final VOD position on exit; persist it
      // as the resume point (live playback sends no args).
      final args = call.arguments;
      final playback = widget.playback;
      if (args is Map) {
        if (playback != null) {
          final positionMs = (args['positionMs'] as num?)?.toInt();
          final durationMs = (args['durationMs'] as num?)?.toInt();
          if (positionMs != null && durationMs != null && durationMs > 0) {
            // Awaited — the caller (_playMedia) reloads "Continue watching"
            // right after this route pops, so the write must land first.
            await playback.db.savePlaybackPosition(
              playback.sourceId,
              playback.kind,
              playback.itemId,
              position: Duration(milliseconds: positionMs),
              duration: Duration(milliseconds: durationMs),
            );
          }
        }
        // The native overlay's final favorite state — persist it (awaited, like
        // the position, so the channel list re-read after the pop sees it).
        final favorite = args['favorite'];
        if (favorite is bool && favorite != _favorite) {
          _favorite = favorite;
          await _writeFavorite(favorite);
        }
        // The aspect the user left the native overlay in. Persisted the same
        // way a change made on this side is, so the two surfaces cannot end up
        // remembering different modes for one source.
        final aspect = args['aspect'];
        if (aspect is String) {
          final index = aspectModeIndexOf(aspect);
          if (index >= 0 && index != _aspectModeIndex) {
            _aspectModeIndex = index;
            _persistAspectLabel(kAspectModes[index].label);
          }
        }
      }
      await _finishNativePlayback();
    }
  }

  /// The out-of-Flutter native player (Android `HdrPlayerActivity`, iOS
  /// `IptvsPlayerViewController`) closed itself — pop this route so the caller
  /// lands back on the list.
  ///
  /// The one case that must **not** pop is an iOS `engineFailed` fallback: the
  /// controller dismisses itself there too, but Dart has deliberately kept the
  /// route alive and reopened the same content on the embedded mpv surface. The
  /// contract is that Swift sends `engineFailed` *instead of* `nativeClosed`,
  /// so this is belt-and-braces — but honoring a straggler would tear down the
  /// playback the fallback just recovered.
  Future<void> _finishNativePlayback() async {
    if ((!Platform.isAndroid && !Platform.isIOS) || !mounted) return;
    if (_iosEngineFallbackStarted) return;
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    } else {
      setState(() => _nativePlaybackLaunched = false);
    }
  }

  /// One-shot guard for the iOS AVPlayer→mpv runtime fallback. Set the moment
  /// an `engineFailed` event is accepted — *before* the (possibly deferred)
  /// reopen actually runs — so a second failure report, or a straggling
  /// `nativeClosed` from the dismissing controller, can't double-open the
  /// embedded player or pop the route out from under it.
  bool _iosEngineFallbackStarted = false;

  /// An accepted `engineFailed` that has not yet reopened on the embedded mpv
  /// surface, because [decideIosFallbackAction] says nothing of this route is
  /// on screen. Holds the position to resume at (null for live / no useful
  /// position) until a safe window appears.
  bool _iosFallbackPending = false;
  Duration? _iosFallbackPosition;
  DateTime? _iosFallbackDeferredAt;

  /// **Level-triggered** re-evaluation while a fallback is pending. Every other
  /// wake path is edge-triggered (a Flutter lifecycle transition, a native
  /// `hostVisibility` event) and can therefore be *missed* — an edge that never
  /// arrives is indistinguishable from one that arrived before we listened.
  /// A poll cannot miss an edge, and it is also what advances the deferral
  /// clock toward [kIosFallbackSurfaceAfter]. Armed only while pending,
  /// cancelled on run/dispose — bounded by the route, like the VOD
  /// position-persist timer, so it stays out of `ResourceCounters` for the
  /// same reason (docs/player.md "Debug resource counters").
  Timer? _iosFallbackTimer;

  /// True once the pending fallback has put the Retry overlay on screen.
  bool _iosFallbackSurfaced = false;

  /// Last **authoritative** host facts reported by Swift over
  /// `nativePlayback`/`hostVisibility` (and on the `engineFailed` payload
  /// itself). `null` means Swift has never stated them — an absence, never a
  /// veto; see [decideIosFallbackAction].
  bool? _iosHostAppActive;
  bool? _iosHostPipActive;
  bool _lifecycleObserverRegistered = false;

  /// AVPlayer couldn't play this container after all — the cross-language
  /// runtime fallback (docs/ios.md "What routes to which engine"). Swift has
  /// already torn down and dismissed `IptvsPlayerViewController` and sends
  /// this *instead of* `nativeClosed`, because the Dart route must survive to
  /// host the embedded mpv surface.
  ///
  /// Same one-shot / re-resolve / position-capture discipline as
  /// [_maybeEscalateLinuxNative], with one iOS-specific rule: **the reopen only
  /// happens while something of this route can actually be on screen** — see
  /// [decideIosFallbackAction] for the three opinions that gate it and why no
  /// single one of them is trusted alone. Everything cheap and safe happens
  /// here regardless (the one-shot guard, the [IosEngineMemo] write, the
  /// position capture); only the `open()` waits.
  ///
  /// The wait can never dead-end: it is re-evaluated on every Flutter lifecycle
  /// edge, on every native `hostVisibility` event, on a 1 Hz poll, and it puts
  /// a Retry affordance on screen after [kIosFallbackSurfaceAfter].
  ///
  /// Deliberately **synchronous** end to end (the reopen itself is fired off
  /// separately): there is then no `await` window between setting the one-shot
  /// guard and reading the visibility signals, so a lifecycle change can never
  /// land in the middle of the decision.
  void _handleIosEngineFailed(Map<Object?, Object?> args) {
    if (!Platform.isIOS || _iosEngineFallbackStarted) return;
    _iosEngineFallbackStarted = true;
    // AVFoundation error payloads (`AVError`, `NSUnderlyingError`) routinely
    // embed the failing URL, which carries provider credentials — never log
    // this raw.
    final reason = args['reason']?.toString();
    _logPlayback(
      'ios engine failed engine=avPlayer '
      'reason=${reason == null ? 'unknown' : _redactPlayback(reason)} '
      'pipWasActive=${args['pipWasActive'] == true}',
    );
    // Rule 1 of `selectIosEngine`: this content never gets AVPlayer again this
    // session, so a re-entry (zap back, retry) skips straight to mpv instead of
    // replaying the failure. A null `iosEngineKey` opts out (no-op).
    IosEngineMemo.markMpvOnly(widget.iosEngineKey);
    final positionMs = (args['positionMs'] as num?)?.toInt() ?? 0;
    final position = positionMs > 0 ? Duration(milliseconds: positionMs) : null;
    // The emit-time host snapshot Swift stated on this very payload. Absent
    // keys stay `null` (no opinion) rather than defaulting either way.
    _applyIosHostVisibility(args);
    _iosFallbackPending = true;
    _iosFallbackPosition = position;
    _iosFallbackDeferredAt = DateTime.now();
    _evaluateIosFallback();
  }

  /// Records the authoritative host facts Swift stated on an `engineFailed` or
  /// `hostVisibility` payload. Only explicit booleans are taken — a missing or
  /// wrongly-typed key leaves the previous opinion (or none) in place.
  void _applyIosHostVisibility(Map<Object?, Object?> args) {
    final appActive = args['appActive'];
    if (appActive is bool) _iosHostAppActive = appActive;
    final pipActive = args['pipActive'];
    if (pipActive is bool) _iosHostPipActive = pipActive;
  }

  /// Swift reported that the host application state or PiP state changed. This
  /// is the wake signal that does **not** route through Flutter's lifecycle
  /// plumbing at all, so it still arrives if presenting/dismissing
  /// `.overFullScreen` (or entering PiP) turns out to fire no Flutter
  /// transition — the mapping this design deliberately refuses to depend on.
  void _handleIosHostVisibility(Map<Object?, Object?> args) {
    if (!Platform.isIOS) return;
    _applyIosHostVisibility(args);
    if (!_iosFallbackPending) return;
    _logPlayback(
      'ios host visibility appActive=$_iosHostAppActive '
      'pipActive=$_iosHostPipActive',
    );
    _evaluateIosFallback();
  }

  /// The single decision point for a pending fallback: asks the pure
  /// [decideIosFallbackAction] and acts. Safe to call from any wake path and
  /// any number of times — it is idempotent and no-ops once nothing is pending.
  void _evaluateIosFallback() {
    if (!_iosFallbackPending || !mounted) return;
    final since = _iosFallbackDeferredAt;
    final action = decideIosFallbackAction(
      flutterLifecycle: WidgetsBinding.instance.lifecycleState,
      nativeAppActive: _iosHostAppActive,
      nativePipActive: _iosHostPipActive,
      deferredFor: since == null
          ? Duration.zero
          : DateTime.now().difference(since),
    );
    if (action == IosFallbackAction.run) {
      _runIosFallbackNow();
      return;
    }
    // Still blocked. Arm the poll once (the log rides on the arming so a
    // multi-minute deferral doesn't spam the exportable diagnostics log at
    // 1 Hz), then surface the Retry affordance once the clock runs out.
    if (_iosFallbackTimer == null) {
      _logPlayback(
        'ios engine fallback deferred (host not visible) '
        'flutter=${WidgetsBinding.instance.lifecycleState} '
        'appActive=$_iosHostAppActive pipActive=$_iosHostPipActive',
      );
      _iosFallbackTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _evaluateIosFallback(),
      );
    }
    if (action == IosFallbackAction.surface && !_iosFallbackSurfaced) {
      _iosFallbackSurfaced = true;
      _logPlayback(
        'ios engine fallback still deferred after '
        '${kIosFallbackSurfaceAfter.inSeconds}s — surfacing retry',
      );
      setState(() => _error = kIosFallbackDeferredMessage);
    }
  }

  /// Starts the pending fallback unconditionally. Reached either because
  /// [decideIosFallbackAction] said it is safe, or because the user tapped
  /// Retry on the surfaced overlay — which is the strongest visibility proof
  /// available, since an off-screen route cannot be tapped.
  void _runIosFallbackNow() {
    if (!_iosFallbackPending) return;
    _iosFallbackPending = false;
    _iosFallbackTimer?.cancel();
    _iosFallbackTimer = null;
    _iosFallbackDeferredAt = null;
    _iosFallbackSurfaced = false;
    final position = _iosFallbackPosition;
    _iosFallbackPosition = null;
    _logPlayback('ios engine fallback starting');
    // The reopen is the last recovery this route has, so a throw inside it must
    // land on the visible error/Retry overlay rather than as an unhandled async
    // error behind a black surface. Retry then re-runs `_open`, which by now
    // routes to the embedded surface (`_iosEngine` is mpv).
    unawaited(
      _startIosMpvFallback(position).catchError((Object error) {
        _logPlayback(
          'ios engine fallback failed: ${_redactPlayback(error.toString())}',
        );
        if (mounted) {
          setState(() => _error = "Couldn't restart playback on this device.");
        }
      }),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // Re-evaluate on *every* transition, not just `resumed`: the deferral is
    // released by a predicate over three signals, and a transition to any of
    // them can be the one that unblocks it.
    if (!_iosFallbackPending) return;
    _evaluateIosFallback();
  }

  /// Reopens the current content on the embedded media_kit/libmpv surface after
  /// AVPlayer failed. Live re-resolves first ([_freshLiveStream]) — a failed
  /// AVPlayer attempt still burned the single-use Stalker `play_token` the URL
  /// carried, so reopening the same locator could never work. VOD reuses the
  /// existing [_pendingEmbeddedResume] seek so it continues where AVPlayer got
  /// to rather than rewinding.
  Future<void> _startIosMpvFallback(Duration? position) async {
    if (!mounted) return;
    setState(() {
      _iosEngine = IosPlaybackEngine.mpv;
      _nativePlaybackLaunched = false;
      _error = null;
    });
    // Force the lazily-built VideoController into existence *before* the mpv
    // option sweep below — its creation sets `vo`/`hwdec` itself, the same
    // ordering the Android embedded fallback in `_open` relies on.
    _ensureEmbeddedController();
    // The dismissing controller released its own `fullscreenPlayer#<uuid>`
    // claim *before* emitting `engineFailed` (the documented ordering in
    // `IptvsPlayerViewController.reportEngineFailed`), so the session is
    // unclaimed at this instant — nothing else will make libmpv audible.
    // Idempotent, so a Retry-driven second pass through here is free.
    await _iosAudioSession.acquire();
    final platform = _player.platform;
    if (platform is NativePlayer) {
      await _configureNativePlayer(platform, null);
      if (_stream.headers.isNotEmpty) {
        await _setNativeHeaderOptions(platform, _stream.headers);
      }
    }
    if (!mounted) return;
    final stream = _isLive ? await _freshLiveStream() : _stream;
    if (!mounted) return;
    // Set before open(): the seek runs off the duration stream once the
    // demuxer reports it (a cold seek right after open lands too early).
    if (!_isLive && position != null && position > Duration.zero) {
      _pendingEmbeddedResume = position;
    }
    _logPlayback(
      'ios engine fallback opening embedded mpv live=$_isLive '
      'resume=${position?.inSeconds ?? 0}s',
    );
    // Cross-engine handoff: AVPlayer measured (natively) up to here, libmpv
    // starts its own session from the live edge.
    _resetLiveLatency('engine');
    await _player.open(
      Media(
        stream.url,
        httpHeaders: stream.headers.isEmpty ? null : stream.headers,
      ),
    );
  }

  Future<void> _finishLinuxNativePlayback(LinuxNativeSession session) async {
    if (_linuxNativeClosing || _linuxNativeSession != session || !mounted) {
      return;
    }
    // The standalone window can be closed directly. Capture its final IPC
    // position before dropping the session reference or the embedded player
    // fallback will have no useful state to persist.
    try {
      await _persistPlaybackPosition();
    } catch (error) {
      _logPlayback('warn native Linux position save failed: $error');
    }
    if (!mounted || _linuxNativeSession != session) return;
    await _linuxNativeControlSub?.cancel();
    await _linuxNativePlaybackSub?.cancel();
    if (!mounted || _linuxNativeSession != session) return;
    _linuxNativeControlSub = null;
    _linuxNativePlaybackSub = null;
    _linuxNativeSession = null;
    ResourceCounters.decLinuxNativeSessions();
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop(_didWindowsHotSwap);
    } else {
      setState(() => _nativePlaybackLaunched = false);
    }
  }

  /// Drives the live reconnect watchdog from the native mpv process's
  /// drop/stall/resume signals. Feeds the same `_buffering` flag the
  /// embedded/Windows watchdog uses, so `_pollLiveReconnect`'s 8s stall
  /// threshold, attempt-scaled backoff, counter reset and "Reconnecting…"
  /// clearing all apply unchanged; a hard drop additionally forces an
  /// immediate first retry (mirroring the embedded error path).
  void _handleLinuxNativePlaybackSignal(LinuxNativePlaybackSignal signal) {
    if (!mounted || _linuxNativeSession == null || _linuxNativeClosing) return;
    switch (signal) {
      case LinuxNativePlaybackSignal.dropped:
        // VOD keeps the terminal-frame contract (no auto-reconnect): mpv's
        // --keep-open holds the last frame; Back exits cleanly.
        if (!_isLive) return;
        _buffering = true;
        unawaited(_reconnectLive(force: true, kind: 'ended'));
      case LinuxNativePlaybackSignal.stalled:
        // Initial buffering before the first file-loaded is startup latency,
        // not a mid-play stall — feeding it to the watchdog made slow HLS
        // warmups eat a pointless reload at the 8s threshold.
        if (!_isLive || !_linuxNativeStarted) return;
        _buffering = true;
      case LinuxNativePlaybackSignal.resumed:
        _buffering = false;
        _markLinuxNativeStarted();
    }
  }

  /// First load/playback signal from the native mpv: only now swap this route
  /// to the native-playback build. Until then the route keeps rendering the
  /// adopted (already paused — see _open) preview engine's frozen last frame,
  /// so the handoff shows freeze-frame → native video with no black gap.
  void _markLinuxNativeStarted() {
    if (_linuxNativeStarted || _linuxNativeSession == null) return;
    _linuxNativeStarted = true;
    if (mounted) setState(() => _nativePlaybackLaunched = true);
  }

  /// Launches the standalone native mpv session for [stream] and wires all its
  /// signals (control events, drop/stall/resume reconnect signals, the exit
  /// handler, the blackout deferral, colorimetry probe) plus its resource
  /// counter. Returns true when the session started (this screen now drives it),
  /// false when the native path was unavailable and the caller should fall back
  /// to the embedded surface. Reused by both the direct open ([preferLinuxNative])
  /// and the embedded→native escalation ([_maybeEscalateLinuxNative]).
  /// [resumeOverride] replaces the widget's static resume point when the
  /// caller knows a fresher position (the escalation passes the embedded
  /// player's live position so VOD doesn't rewind by the embedded phase).
  Future<bool> _startLinuxNativeSession(
    StreamInfo stream, {
    Duration? resumeOverride,
  }) async {
    final native = await LinuxNativeSession.start(
      bufferPreset: _bufferPreset,
      stream: stream,
      title: _title,
      sourceName: _sourceName,
      epgNow: _epgNow,
      epgNext: _epgNext,
      canFavorite: _canFavorite,
      favorite: _favorite,
      liveSynced: _liveSynced,
      aspectLabel: kAspectModes[_aspectModeIndex].label,
      resumeFrom: resumeOverride ?? widget.playback?.resumeFrom,
    );
    if (native == null) return false;
    if (!mounted || _linuxNativeClosing) {
      // The route was popped (or teardown began) while mpv was spawning and
      // connecting its IPC socket — a window of several seconds. Adopting the
      // session into a dead State would orphan a fullscreen mpv process:
      // dispose() has already run and saw a null session, and the exit-code
      // handler bails on !mounted without cleaning up. Kill it here instead;
      // the counter was never incremented, so balance holds.
      unawaited(native.dispose());
      return false;
    }
    _linuxNativeSession = native;
    ResourceCounters.incLinuxNativeSessions();
    _linuxNativeClosing = false;
    _linuxNativeControlSub = native.controlEvents.listen(
      _handleLinuxNativeControl,
    );
    // Live auto-reconnect: the embedded/Windows watchdog watches media_kit
    // streams, but here the native mpv process plays and the embedded _player
    // is idle — so drive _buffering (and a fast first retry) off mpv's
    // drop/stall/resume IPC signals instead.
    _linuxNativePlaybackSub = native.playbackEvents.listen(
      _handleLinuxNativePlaybackSignal,
    );
    // Handoff blackout deferral: this route keeps rendering the embedded
    // surface's frozen last frame until the native mpv reports its file
    // loaded/playing — _markLinuxNativeStarted then swaps to the
    // native-playback build, right as mpv's window (created at file load,
    // --force-window=yes) appears already bearing video. A fallback timer
    // covers a native process that never signals.
    _linuxNativeStarted = false;
    unawaited(
      native.exitCode.then((code) {
        _logPlayback(
          'linux native process exited code=$code '
          'instance=${identityHashCode(this)}',
        );
        return _finishLinuxNativePlayback(native);
      }),
    );
    unawaited(
      Future<void>.delayed(const Duration(seconds: 10), () {
        if (mounted && _linuxNativeSession == native) {
          _markLinuxNativeStarted();
        }
      }),
    );
    _logPlayback(
      'native hdr player launched platform=linux backend=${native.backend.name} '
      'mpv=${native.mpvVersionLabel} context=${native.gpuContextLabel} '
      'vo=gpu-next hwdec=auto-safe',
    );
    // Give mpv a moment to open the stream and start decoding before reading
    // back the output colorimetry — video-target-params is only populated once
    // the render pipeline has produced a frame.
    unawaited(
      Future<void>.delayed(const Duration(seconds: 2), () {
        if (!mounted || _linuxNativeSession != native) return;
        unawaited(_probeLinuxNativeHdr(native));
      }),
    );
    return true;
  }

  /// Linux embedded→native escalation, driven off the embedded player's
  /// [VideoParams] stream. The default Linux fullscreen path is embedded
  /// media_kit (seamless, one provider connection); the native mpv window buys
  /// nothing for SDR and nothing at all on X11 (no HDR output there). But a
  /// real PQ/HLG source on Wayland *does* want native mpv's HDR passthrough, so
  /// the first time the embedded player reports HDR colorimetry — and only if
  /// the native path is actually usable ([LinuxNativeSession.nativeLikelyAvailable]
  /// is Wayland-gated) — escalate exactly once: re-resolve fresh (Stalker tokens
  /// are single-use and the embedded engine holds the connection), stop the
  /// embedded playback to free that connection, and launch native. One-shot:
  /// never re-escalates, never de-escalates. Mirrors Android's "default engine,
  /// escalate only when the stream needs it".
  Future<void> _maybeEscalateLinuxNative(VideoParams params) async {
    if (!_usesLinuxNativeSurface) return;
    // Already native (direct open or a prior escalation), or one already
    // resolved/in-flight — nothing to do.
    if (widget.preferLinuxNative) return;
    if (_linuxNativeSession != null || _linuxEscalated || _linuxEscalating) {
      return;
    }
    if (!isHdrColorimetry(
      gamma: params.gamma,
      primaries: params.primaries,
      matrix: params.colormatrix,
    )) {
      return;
    }
    _linuxEscalating = true;
    // Only escalate when the native path can actually run (Wayland + a host mpv
    // >= 0.40). On X11 / below the floor this is false, so we stay embedded.
    if (!await LinuxNativeSession.nativeLikelyAvailable()) {
      _linuxEscalating = false;
      return;
    }
    // Re-check the one-shot guards after the await — a teardown or a competing
    // videoParams event may have raced in.
    if (!mounted || _linuxNativeSession != null || _linuxEscalated) {
      _linuxEscalating = false;
      return;
    }
    _linuxEscalated = true; // one-shot: never re-escalate
    _logPlayback(
      'linux native escalation: PQ/HLG source on Wayland — switching '
      'embedded → native mpv',
    );
    // A different engine, a fresh resolve and a fresh open: the drift measured
    // against the embedded engine describes a stream that is about to stop.
    _resetLiveLatency('engine');
    // Fresh resolve: the embedded engine holds the (possibly single-use)
    // connection/token, so native must open a freshly resolved URL.
    final fresh = await _freshLiveStream();
    if (!mounted) {
      _linuxEscalating = false;
      return;
    }
    // Free the provider connection before native opens (single-connection
    // portals refuse a second), then launch native with the fresh stream.
    // For VOD/catch-up, carry the embedded player's actual position across
    // the switch — the widget's resumeFrom predates the embedded phase, and
    // stop() discards the live position.
    final embeddedPosition = _isLive ? null : _player.state.position;
    await _player.stop();
    final started = await _startLinuxNativeSession(
      fresh,
      resumeOverride:
          (embeddedPosition != null && embeddedPosition > Duration.zero)
          ? embeddedPosition
          : null,
    );
    if (!started && mounted) {
      // Native was predicted available but failed to launch — resume embedded
      // playback (honest SDR tone-mapped fallback) rather than leaving a
      // stopped player behind a black surface.
      _logPlayback('linux native escalation failed; staying embedded');
      await _player.open(
        Media(
          fresh.url,
          httpHeaders: fresh.headers.isEmpty ? null : fresh.headers,
        ),
      );
    }
    _linuxEscalating = false;
  }

  /// Windows counterpart of [_maybeEscalateLinuxNative]: an SDR-adopted embedded
  /// open ([preferWindowsEmbedded]) whose stream turns out HDR (PQ/HLG) switches
  /// to the native HWND surface so real D3D11 HDR engages. The ahead-of-time
  /// colorimetry read in `_openLivePlayer` can miss HDR when the preview hadn't
  /// decoded it yet (a cold/fast preview→fullscreen), which otherwise left an
  /// HDR channel stuck on the tone-mapped SDR embedded surface until reopened.
  /// One-shot; unlike Linux this reuses the *same* media_kit player (a `vo`
  /// hot-swap, no fresh resolve) — the cost is a brief mid-playback switch.
  Future<void> _maybeEscalateWindowsNative(VideoParams params) async {
    // Only from the SDR-adopted embedded path. VOD and HDR-native opens never
    // set preferWindowsEmbedded, so they never reach here (already native).
    if (!Platform.isWindows || !widget.preferWindowsEmbedded) return;
    if (_windowsNativeActive || _windowsEscalated || _windowsEscalating) return;
    if (!isHdrColorimetry(
      gamma: params.gamma,
      primaries: params.primaries,
      matrix: params.colormatrix,
    )) {
      return;
    }
    _windowsEscalating = true;
    _windowsEscalated =
        true; // one-shot: never retry, even if the surface fails
    _logPlayback(
      'windows native escalation: PQ/HLG source — switching embedded → '
      'native HWND',
    );
    // Same `_player`, new surface: a `vo`/`wid` hot-swap is a surface claim,
    // and mpv re-creates its render pipeline across it.
    _resetLiveLatency('engine');
    // Creates the HWND surface *and* the GDI overlay, sets _windowsNativeSurface
    // / _nativePlaybackLaunched, and syncs control state (see
    // _createWindowsNativeHdrSurface / CreateNativeVideoSurface).
    final handle = await _createWindowsNativeHdrSurface();
    if (!mounted) {
      // Route popped mid-escalation: tear the just-created surface down so it
      // isn't orphaned.
      if (handle != null) await _prepareWindowsNativeExit();
      _windowsEscalating = false;
      return;
    }
    if (handle == null) {
      // Surface creation failed — stay on the embedded (tone-mapped SDR) surface
      // rather than leaving a black native overlay.
      _logPlayback(
        'windows native escalation: surface unavailable, staying embedded',
      );
      _windowsEscalating = false;
      return;
    }
    _windowsNativeActive = true;
    // The adopted preview player's video output now lives on the HWND (about to
    // be torn down on exit), so the channel list must discard + restart the
    // preview on return rather than resuming it — the same as a normal native
    // hot-swap.
    _didWindowsHotSwap = true;
    final platform = _player.platform;
    if (platform is NativePlayer) {
      // wid-before-vo hot-swap of the already-playing player (see
      // _configureNativePlayer's ordering note).
      await _configureNativePlayer(platform, handle);
      if (_stream.headers.isNotEmpty) {
        await _setNativeHeaderOptions(platform, _stream.headers);
      }
    }
    if (!mounted) {
      _windowsEscalating = false;
      return;
    }
    _showNativeControls();
    _windowsEscalating = false;
  }

  Future<void> _handleLinuxNativeControl(String command) async {
    final session = _linuxNativeSession;
    if (session == null) return;
    // Same vocabulary as Android's `nativeZap` and the Windows overlay's
    // `nativeControl` — the Lua OSD emits the identical strings.
    final zapCommand = parseZapCommand(command);
    if (zapCommand != null && _handleZapCommand(zapCommand)) return;
    switch (command) {
      case 'back':
        await _exitAndPop();
      case 'playPause':
        // Route through _togglePlayback (not a direct 'cycle pause' send) so
        // the live _liveSynced=false transition and overlay-state push run
        // the same as every other play/pause trigger.
        await _togglePlayback();
      case 'seekBack':
        _seekBy(-10);
      case 'seekForward':
        _seekBy(10);
      case 'mute':
        await session.command(const ['cycle', 'mute']);
      case 'goLive':
        await _goToLive();
      case 'favorite':
        _toggleFavorite();
        await _pushLinuxOverlayState();
      case 'audio':
        await session.command(const ['cycle', 'audio']);
      case 'subtitle':
        await session.command(const ['cycle', 'sub']);
      case 'aspect':
        // Dart owns the label sequence (shared with the Windows overlay via
        // kAspectModes/_aspectModeIndex) so the overlay always shows the mode
        // mpv actually ended up in, rather than mpv cycling its own
        // 'video-aspect-override' values out of step with a hardcoded label.
        _aspectModeIndex = (_aspectModeIndex + 1) % kAspectModes.length;
        final mode = kAspectModes[_aspectModeIndex];
        _persistAspectLabel(mode.label);
        await session.command(['set_property', 'panscan', mode.panscan]);
        // Pushed by every mode, not only Stretch: the cycle has to undo it on
        // the next press.
        await session.command(['set_property', 'keepaspect', mode.keepaspect]);
        await session.command([
          'set_property',
          'video-aspect-override',
          mode.aspect,
        ]);
        _logPlayback('native linux aspect mode=${mode.label}');
        await _pushLinuxOverlayState();
      case 'fullscreen':
        await session.command(const ['cycle', 'fullscreen']);
    }
  }

  void _showNativeControls({bool scheduleHide = true}) {
    if (!_usesWindowsNativeSurface) return;
    if (mounted && !_nativeControlsVisible) {
      setState(() => _nativeControlsVisible = true);
    } else {
      _nativeControlsVisible = true;
    }
    unawaited(
      _nativeHdrPlayer.invokeMethod<bool>('showControls', {
        'visible': true,
        'scheduleHide': scheduleHide,
      }),
    );
  }

  /// Any user input (key or pointer) brings the chrome back.
  ///
  /// This used to only handle the Windows *native* surface, so on every
  /// embedded surface — Linux (the default there), the Windows SDR handoff,
  /// and iOS's mpv path — the whole `CallbackShortcuts` set was a no-op for
  /// visibility. A keyboard-only user could hide the chrome, press Space, and
  /// be left with a paused frame and no way back without a pointer, because
  /// `_scheduleHide` refuses to re-arm while paused. See
  /// [PlayerVideoSurfaceState.revealChrome].
  void _handlePlaybackInput() {
    if (_usesWindowsNativeSurface) {
      _showNativeControls();
      return;
    }
    _embeddedSurfaceKey.currentState?.revealChrome();
  }

  Future<void> _handleNativeControlCommand(String command) async {
    // The Windows GDI overlay reuses this existing method for the shared zap
    // vocabulary rather than adding a second inbound channel surface — one
    // parser, one meaning, whichever surface sent it.
    final zapCommand = parseZapCommand(command);
    if (zapCommand != null && _handleZapCommand(zapCommand)) {
      await _syncNativeControlState();
      return;
    }
    if (command.startsWith('seekPercent:')) {
      final ratio = double.tryParse(command.substring('seekPercent:'.length));
      final duration = _player.state.duration;
      if (ratio != null && duration > Duration.zero) {
        await _player.seek(
          Duration(
            milliseconds: (duration.inMilliseconds * ratio.clamp(0.0, 1.0))
                .round(),
          ),
        );
      }
      await _syncNativeControlState();
      return;
    }
    if (command.startsWith('volumePercent:')) {
      final ratio = double.tryParse(command.substring('volumePercent:'.length));
      if (ratio != null) {
        await _player.setVolume((ratio.clamp(0.0, 1.0) * 100).roundToDouble());
      }
      await _syncNativeControlState();
      return;
    }
    if (command.startsWith('subtitleTrack:')) {
      final id = command.substring('subtitleTrack:'.length);
      await _selectNativeSubtitleTrack(id);
      await _syncNativeControlState();
      return;
    }
    if (command.startsWith('audioTrack:')) {
      final id = command.substring('audioTrack:'.length);
      await _selectNativeAudioTrack(id);
      await _syncNativeControlState();
      return;
    }
    if (command.startsWith('speed:')) {
      final rate = double.tryParse(command.substring('speed:'.length));
      if (rate != null) await _player.setRate(rate);
      await _syncNativeControlState();
      return;
    }
    if (command.startsWith('menu:')) {
      // The native overlay owns menu open/close state; refresh so the menu it
      // just opened renders the latest track/option list.
      await _syncNativeControlState();
      return;
    }
    switch (command) {
      case 'back':
        _back();
        break;
      case 'playPause':
        final wasPlaying = _player.state.playing;
        await _togglePlayback();
        if (wasPlaying) _showNativeControls(scheduleHide: false);
        break;
      case 'seekBack':
        _seekBy(-10);
        break;
      case 'seekForward':
        _seekBy(10);
        break;
      case 'muteToggle':
        final volume = _player.state.volume;
        await _player.setVolume(volume > 0 ? 0 : 100);
        break;
      case 'fullscreen':
        await _toggleNativeFullscreen();
        break;
      case 'aspect':
        await _cycleNativeAspect();
        break;
      case 'goLive':
        // Live IPTV streams are usually non-seekable ("Cannot seek in this
        // stream"), so reopen the source instead of seeking — reconnecting drops
        // the buffer and resumes at the live edge.
        await _goToLive();
        break;
      case 'info':
        // The native overlay owns the info-panel open state; refresh so it
        // renders with the latest metadata.
        await _syncNativeControlState();
        break;
      case 'favorite':
        // Dart owns the favorites store; toggle it and the trailing sync below
        // pushes the new state back to the overlay star.
        _toggleFavorite();
        break;
      case 'show':
        break;
    }
    await _syncNativeControlState();
  }

  // Watchdog: a live stream stuck buffering past the threshold gets reloaded.
  void _pollLiveReconnect() {
    if (!_isLive || !mounted) return;
    // A settling zap deliberately stopped the stream and is resolving the
    // next one; reading that as a stall would reconnect the channel the user
    // has just left. Mirrors Kotlin's `resolveGate.inFlight` early return.
    if (_zap?.settling ?? false) {
      _stalledSinceMs = 0;
      return;
    }
    // Two stall shapes, mirroring Kotlin's `uiState.isBuffering || ended`:
    // an underrun, and a clean EOF the rate limit may have suppressed.
    if (!_buffering && !_endedPending) {
      _stalledSinceMs = 0;
      _reconnectAttempt = 0;
      if (_reconnecting) {
        _reconnecting = false;
        _onReconnectingChanged();
      }
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_stalledSinceMs == 0) _stalledSinceMs = now;
    if (shouldReloadStalledLive(
      buffering: _buffering,
      endedPending: _endedPending,
      stalledForMs: now - _stalledSinceMs,
    )) {
      unawaited(
        _reconnectLive(
          force: false,
          kind: _endedPending ? 'ended' : 'buffering',
        ),
      );
    }
  }

  /// Reload the live source to reconnect, with capped backoff between attempts.
  /// [force] (a hard error) skips the stall threshold but still rate-limits.
  Future<void> _reconnectLive({
    required bool force,
    required String kind,
  }) async {
    if (!_isLive || !mounted) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final minGap = reconnectMinGapMs(
      priorAttempts: _reconnectAttempt,
      force: force,
    );
    // Suppressed by the rate limit — deliberately **without** clearing
    // `_endedPending`, so the poll brings this EOF back when the gap elapses.
    if (_lastReconnectMs != 0 && now - _lastReconnectMs < minGap) return;
    _reconnectAttempt++;
    _lastReconnectMs = now;
    _stalledSinceMs = now;
    // The reload really is firing now; a later EOF sets the level again.
    _endedPending = false;
    _liveSynced = true; // a reconnect reopens at the live edge
    _resetLiveLatency('reconnect');
    if (!_reconnecting) {
      _reconnecting = true;
      _onReconnectingChanged();
    }
    // `kind=` mirrors Android's `stallKind` so one vocabulary reads across
    // both exports, and `ahead=` is how much media was buffered at the moment
    // the decision was taken — without it an export cannot tell a cushion that
    // was never built (a link that can't get ahead, or a provider closing the
    // connection on a timer) from one that was built and then drained, which
    // is the whole question a buffer setting is asked to answer. Durations
    // only; no URL.
    _logPlayback(
      'live reconnect attempt=$_reconnectAttempt force=$force kind=$kind '
      'ahead=${_bufferedAheadMs()}ms',
    );
    try {
      final stream = await _freshLiveStream();
      if (!mounted) return;
      final linuxSession = _linuxNativeSession;
      if (linuxSession != null) {
        // The native mpv process owns playback (the embedded _player is idle),
        // so reload the source in mpv — same live-edge `loadfile replace` as
        // "Go to live", with headers refreshed alongside the (possibly
        // re-resolved) URL.
        await linuxSession.command(
          LinuxNativeSession.buildHeaderFieldsCommand(stream.headers),
        );
        await linuxSession.command(['loadfile', stream.url, 'replace']);
      } else {
        await _player.open(
          Media(
            stream.url,
            httpHeaders: stream.headers.isEmpty ? null : stream.headers,
          ),
        );
      }
    } catch (error) {
      _logPlayback('live reconnect failed: ${_redactPlayback('$error')}');
    }
  }

  /// Milliseconds of media buffered ahead of the playhead on the media_kit
  /// `_player`, or `-1` where that player is idle because a separate engine
  /// owns playback (Android/iOS native, Linux native mpv) and its buffer
  /// numbers describe nothing.
  int _bufferedAheadMs() {
    if (_separateEngineOwnsPlayback || _linuxNativeSession != null) return -1;
    final state = _player.state;
    final ahead = state.buffer - state.position;
    return ahead.isNegative ? 0 : ahead.inMilliseconds;
  }

  /// Whether **Dart** is the engine that can measure this stream's latency.
  ///
  /// True for every media_kit surface this route drives — the embedded one,
  /// the Windows native HWND (that is this same `_player` presenting through a
  /// `vo` swap), and the Android/iOS media_kit fallbacks — plus the Linux
  /// native mpv process, whose position and cache depth Dart polls over IPC.
  ///
  /// False where a *separate* engine owns playback and computes its own
  /// numbers: Android's `HdrPlayerActivity` and iOS's presented
  /// `IptvsPlayerViewController`. Pushing a Dart-computed delay to those would
  /// be pushing an idle player's zeros over a real measurement.
  bool get _measuresLiveLatency {
    if (!_isLive) return false;
    if (_linuxNativeSession != null) return true;
    return !_separateEngineOwnsPlayback;
  }

  /// The LIVE badge's text for every surface this route feeds: `LIVE`, or
  /// `LIVE -1:23` once drifted past [kLiveDriftWarnMs]. Each surface keeps its
  /// own greyed-when-unsynced styling; this is only the label.
  String get _liveDelayBadge =>
      _measuresLiveLatency ? liveDelayBadgeLabel(_latency.delayMs) : 'LIVE';

  /// The Stream information panel's "Live delay" value. Empty means **omit the
  /// row** — VOD, and any surface whose engine Dart doesn't measure.
  String get _liveDelayInfo => _measuresLiveLatency
      ? liveDelayInfoValue(_latency.delayMs, _latency.aheadMs)
      : '';

  /// Whether this surface can actually *remove* delay without a reload — i.e.
  /// whether offering "Go to live" for a backlog delay would be honest.
  ///
  /// Every surface Dart measures is a libmpv one (media_kit is libmpv on every
  /// platform, and the Linux native window is mpv itself), and mpv can seek
  /// forward inside its own demuxer cache on a live TS. So here the two
  /// questions have the same answer — but they are **not** the same question,
  /// and the natives prove it: ExoPlayer and AVPlayer measure the same delay
  /// and cannot trim it, so on those surfaces a backlog is shown and not
  /// offered (a reload would simply re-receive the backlog and the chip would
  /// be lying). See `live_trim.dart` and docs/player.md "Live latency".
  bool get _canTrimLiveCache => _measuresLiveLatency;

  /// Starts a new live-latency session. [reason] is one of the contract's
  /// `load|reconnect|zap|golive|engine|claim`, and a session that had measured
  /// drift says so in the exportable log on its way out.
  ///
  /// It deliberately does **not** touch [_liveSynced]. The things that put a
  /// stream back *in sync* are go-live, a reload, a zap and a reconnect, and
  /// each of those already sets it true at its own site; an engine swap or a
  /// surface claim restarts the measurement without claiming the user's pause
  /// never happened.
  void _resetLiveLatency(String reason) {
    if (!_isLive) return;
    if (_latency.hasResetWorthLogging) {
      _logPlayback(_latency.resetLogLine(reason));
    }
    _latency.reset();
    _lastDelayBadge = 'LIVE';
    _lastDelayInfo = '';
    // Every reset point here is a new stream or a new engine instance for
    // this one — a fresh demuxer whose own EOF hasn't been seen yet — so the
    // upstream-EOF once-flag resets alongside it (see [_pollUpstreamEof]).
    _upstreamEofLogged = false;
    _linuxNativeSession?.resetUpstreamEofLogged();
  }

  /// One latency sample, taken on the 1 Hz live poll the reconnect watchdog
  /// already runs (see [initState]) — no timer of its own, and nothing it
  /// reads or writes is an input to [_pollLiveReconnect].
  void _sampleLiveLatency() {
    if (!mounted || !_measuresLiveLatency) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = _linuxNativeSession;
    final int positionMs;
    final int aheadMs;
    final bool playing;
    if (session != null) {
      // The native mpv window is a separate OS process, so its position and
      // cache depth arrive through that session's own 1 Hz IPC poll rather
      // than off `_player` (which is idle here). Nothing to sample until it
      // has read one.
      final position = session.lastPositionMs;
      if (position == null) return;
      positionMs = position;
      aheadMs = session.lastBufferedAheadMs;
      // mpv's `pause` isn't mirrored here and doesn't need to be: `playing`
      // only gates the *baseline*, and a pause shows up as media time not
      // advancing — which is drift either way, by design.
      playing = _linuxNativeStarted;
    } else {
      positionMs = _player.state.position.inMilliseconds;
      aheadMs = _bufferedAheadMs();
      playing = _player.state.playing;
    }
    // `catchingUp` is deliberately never set here: the catch-up speed-up is
    // ExoPlayer's (docs/player.md "Live catch-up"), and nothing on a Dart-driven
    // mpv surface ever plays faster than 1x — this surface removes delay by
    // trimming its cache instead, which reports itself through
    // [LiveLatencyTracker.credit].
    final crossed = _latency.sample(
      nowMs: now,
      positionMs: positionMs,
      aheadMs: aheadMs,
      playing: playing,
      buffering: _buffering,
    );
    if (crossed) {
      _logPlayback(_latency.behindLogLine);
    } else if (_latency.takePeriodicLog(nowMs: now, playing: playing)) {
      _logPlayback(_latency.logLine);
    }
    // Two rules, OR'd. Accumulated **drift** drops sync on any surface — that
    // delay is this app's doing and a reload really does fix it. The
    // backlog-inclusive **delay** drops it only where the surface can trim,
    // because offering "Go to live" for a provider backlog it would only
    // re-receive is a control that lies. Both are level tests rather than
    // edges, which is safe because `_liveSynced` latches false itself; only
    // the `behind` *line* is edge-triggered, by the tracker's own latch.
    final behind =
        crossed ||
        _latency.driftMs >= kLiveDriftWarnMs ||
        (_canTrimLiveCache && _latency.delayMs >= kLiveDriftWarnMs);
    _publishLiveLatency(dropSync: behind);
  }

  /// Applies the latched drift half of [_liveSynced] and pushes a *changed*
  /// badge/info pair to whichever surface is drawing.
  void _publishLiveLatency({required bool dropSync}) {
    final badge = _liveDelayBadge;
    final info = _liveDelayInfo;
    final dropsSync = dropSync && _liveSynced;
    if (!dropsSync && badge == _lastDelayBadge && info == _lastDelayInfo) {
      return;
    }
    _lastDelayBadge = badge;
    _lastDelayInfo = info;
    // **Latched:** drift can only ever take sync away. It is given back by a
    // reset (go-live / reload / zap / reconnect), never by the number dipping
    // back under the threshold — "Go to live" is the one control that removes
    // itself while focused, so a gate that oscillated around a threshold would
    // strand a D-pad (docs/tv-navigation.md).
    if (dropsSync) _liveSynced = false;
    if (_linuxNativeSession != null) {
      unawaited(_pushLinuxOverlayState());
    } else if (_usesWindowsNativeSurface) {
      // Through the existing 2 Hz coalescer rather than around it: a delay
      // badge is a once-a-second string, not an input acknowledgement. Losing
      // sync is a visible state change, so that one pushes directly.
      _requestControlSync();
      if (dropsSync) unawaited(_syncNativeControlState());
    }
    if (mounted) setState(() {});
  }

  /// Polls mpv's demuxer-level EOF signal on the same 1 Hz tick as the
  /// reconnect watchdog and the latency sample (see [initState]) — no timer
  /// of its own. See `upstream_eof.dart` for why this is a different moment
  /// from the player's own `completed`/`eof-reached`, which the `stream.
  /// completed` listener already handles. Live media_kit surfaces only: the
  /// Linux native mpv process is a separate OS process, polled by
  /// [LinuxNativeSession] instead (see its own poll), and Android/iOS native
  /// engines are out of scope here.
  Future<void> _pollUpstreamEof() async {
    if (!mounted ||
        !_isLive ||
        _upstreamEofLogged ||
        _pollingUpstreamEof ||
        _linuxNativeSession != null ||
        _separateEngineOwnsPlayback) {
      return;
    }
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    _pollingUpstreamEof = true;
    try {
      final raw = await platform.getProperty('demuxer-cache-state/eof');
      if (!mounted || _upstreamEofLogged || !parseMpvEofFlag(raw)) return;
      _upstreamEofLogged = true;
      _logPlayback(upstreamEofLogLine(_bufferedAheadMs()));
    } catch (_) {
      // Property unavailable on this mpv build, or the player was mid-teardown
      // when asked — nothing to report either way.
    } finally {
      _pollingUpstreamEof = false;
    }
  }

  /// The stream to use for a live reload: freshly re-resolved when the caller
  /// provided [PlayerScreen.resolveAgain] (Stalker tokens are single-use — see
  /// its doc), the original resolved stream otherwise or on resolve failure.
  Future<StreamInfo> _freshLiveStream() async {
    // Zapping makes "this channel" mutable, so the re-resolve has to follow
    // the channel on screen. A null answer means a zap owns the round trip (or
    // the resolve failed), which collapses to the pre-existing rule: keep the
    // locator we already hold.
    final zap = _zap;
    if (zap != null) {
      try {
        final fresh = await zap.resolveCurrent();
        if (fresh != null) return fresh;
      } catch (error) {
        _logPlayback('re-resolve failed: ${_redactPlayback('$error')}');
      }
      return _stream;
    }
    final resolve = widget.resolveAgain;
    if (resolve == null) return _stream;
    try {
      final fresh = await resolve();
      if (fresh != null) return fresh;
    } catch (error) {
      _logPlayback('re-resolve failed: ${_redactPlayback('$error')}');
    }
    return _stream;
  }

  void _onReconnectingChanged() {
    if (_usesWindowsNativeSurface) {
      if (_reconnecting) _showNativeControls(scheduleHide: false);
      unawaited(_syncNativeControlState());
    } else if (_linuxNativeSession != null) {
      // The native mpv overlay draws its own "Reconnecting…" chip from the
      // pushed state; the embedded Flutter chip (below) is hidden behind the
      // mpv window on this path.
      unawaited(_pushLinuxOverlayState());
    } else if (mounted) {
      setState(() {});
    }
  }

  /// Pushes the current overlay state to the native mpv Lua overlay, including
  /// the live-reconnect indicator. Centralises the (otherwise repeated) full
  /// `updateOverlayState` argument list for the state the reconnect watchdog
  /// mutates.
  Future<void> _pushLinuxOverlayState() async {
    final session = _linuxNativeSession;
    if (session == null) return;
    await session.updateOverlayState(
      title: _title,
      sourceName: _sourceName,
      epgNow: _epgNow,
      epgNext: _epgNext,
      canFavorite: _canFavorite,
      favorite: _favorite,
      isLive: _isLive,
      liveSynced: _liveSynced,
      liveDelayBadge: _liveDelayBadge,
      liveDelayInfo: _liveDelayInfo,
      aspectLabel: kAspectModes[_aspectModeIndex].label,
      reconnecting: _reconnecting,
      hdr10Plus: _hdr10Plus,
      zap: _zapOverlayPayload(),
      quickList: _quickListOverlayPayload(),
    );
  }

  // Coalesces continuous-stream control-state syncs (see initState) to 2 Hz.
  // Note the native overlay auto-hides on its own timer without telling Dart,
  // so visibility can't gate this — the throttle alone does the work. Any
  // user action syncs directly, so the overlay never reappears stale.
  Timer? _controlSyncThrottle;

  void _requestControlSync() {
    // Windows-only on purpose, unlike [_syncNativeControlState]: this throttle
    // exists for the *continuous* position/duration/volume streams, and those
    // only mean anything where Dart's `_player` is the transport authority. On
    // iOS the presented controller owns them and the idle `_player` would just
    // ship zeros the controller correctly ignores.
    if (!Platform.isWindows || _windowsNativeSurface == null) return;
    if (_controlSyncThrottle?.isActive ?? false) return;
    _controlSyncThrottle = Timer(const Duration(milliseconds: 500), () {
      if (!mounted) return;
      unawaited(_syncNativeControlState());
    });
  }

  /// True while an **out-of-Flutter** overlay is being driven from Dart and so
  /// wants `setControlState` pushes: the Windows GDI overlay (once its HWND
  /// exists) and the presented iOS `IptvsPlayerViewController` (once it owns
  /// playback). Android's Activity is deliberately absent — it is seeded from
  /// the `open` Intent extras and has no inbound control-state channel.
  bool get _drivesNativeControlState =>
      (Platform.isWindows && _windowsNativeSurface != null) ||
      (Platform.isIOS && _usesIosAvPlayer && _nativePlaybackLaunched);

  /// The half of the control state that is **presentation only** — what the
  /// stream *is*, not where playback has got to.
  ///
  /// This is everything the iOS controller reads (`applyControlState` ignores
  /// position/duration/playing/track lists by design), and it is the correct
  /// split rather than a convenience one: while a native engine owns playback
  /// the embedded `_player` sits idle reporting zeros — the same reason
  /// [_persistPlaybackPosition] is a no-op there — so pushing Dart's transport
  /// state would rewrite the lock screen with a stopped player's truth.
  Map<String, Object?> _presentationControlState() => {
    'title': _title,
    if (_sourceName != null) 'sourceName': _sourceName,
    ..._epgPayload(),
    'isLive': _isLive,
    'liveSynced': _liveSynced,
    'canFavorite': _canFavorite,
    'isFavorite': _favorite,
    'reconnecting': _reconnecting,
  };

  Future<void> _syncNativeControlState() async {
    if (!_drivesNativeControlState) return;
    try {
      await _nativeHdrPlayer.invokeMethod<bool>('setControlState', {
        ..._presentationControlState(),
        // Windows only: there the native HWND renders *this* `_player` (mpv via
        // a `vo` swap), so Dart genuinely is the transport authority. On iOS the
        // presented controller's own `AvPlayerEngine` is, and these keys would
        // be both wrong and ignored.
        if (Platform.isWindows) ...{
          'playing': _player.state.playing,
          'fullscreen': _isNativeFullscreen,
          'positionMs': _player.state.position.inMilliseconds.toDouble(),
          'durationMs': _player.state.duration.inMilliseconds.toDouble(),
          'volume': _player.state.volume,
          'selectedSubtitleId': _player.state.track.subtitle.id,
          'subtitleTracks': _nativeSubtitleTrackPayload(),
          'selectedAudioId': _player.state.track.audio.id,
          'audioTracks': _nativeAudioTrackPayload(),
          'selectedSpeedId': _speedId(_player.state.rate),
          'speedOptions': _speedOptionPayload(),
          'aspectLabel': kAspectModes[_aspectModeIndex].label,
          // Windows' GDI overlay owns its own key ring and has to decide
          // synchronously whether an arrow belongs to zapping
          // (`windows/runner/zap_key_policy.h`). Without this it would claim
          // the arrows on any *live* route — including one opened with no zap
          // controller, such as the EPG grid's own play path — where Dart
          // declines the command and the key becomes dead instead of
          // revealing the chrome.
          'zapEnabled': widget.zap != null,
          // Live latency, **preformatted**: the GDI overlay prints these and
          // never derives them, exactly as it does the quick list. Windows
          // only — not in [_presentationControlState] — because iOS's
          // presented controller owns its own engine and computes its own
          // delay natively; pushing an idle `_player`'s "LIVE" there would
          // overwrite a real measurement with a placeholder. An empty
          // `liveDelayInfo` means "omit the Live delay row".
          'liveDelayBadge': _liveDelayBadge,
          'liveDelayInfo': _liveDelayInfo,
          ..._streamInfoPayload(),
        },
      });
    } catch (error) {
      // Platform error text can embed a locator — never log it raw.
      _logPlayback('native control state failed: ${_redactPlayback('$error')}');
    }
  }

  Future<void> _selectNativeSubtitleTrack(String id) async {
    final tracks = _nativeSubtitleTracks();
    SubtitleTrack? selected;
    for (final track in tracks) {
      if (track.id == id) {
        selected = track;
        break;
      }
    }
    if (selected == null) return;
    _logPlayback(
      'native subtitle select id=${selected.id} '
      'label=${_subtitleTrackLabel(selected)}',
    );
    await _player.setSubtitleTrack(selected);
    final platform = _player.platform;
    if (platform is NativePlayer) {
      final properties = selected.id == 'no'
          ? const <String, String>{
              'sid': 'no',
              'secondary-sid': 'no',
              'sub-visibility': 'no',
            }
          : <String, String>{
              if (selected.id == 'auto') 'sid': 'auto',
              if (int.tryParse(selected.id) != null) 'sid': selected.id,
              'sub-visibility': 'yes',
              'sub-ass': 'yes',
              'sub-use-margins': 'no',
            };
      for (final entry in properties.entries) {
        try {
          await platform.setProperty(entry.key, entry.value);
        } catch (error) {
          _logPlayback(
            'warn mpv subtitle option ${entry.key}=${entry.value} failed: '
            '$error',
          );
        }
      }
    }
  }

  List<Map<String, String>> _nativeSubtitleTrackPayload() {
    final tracks = _nativeSubtitleTracks();
    // Only surface the subtitles button when there is something to pick beyond
    // the Auto/Off defaults (e.g. most live IPTV has none).
    final hasReal = tracks.any(
      (track) => track.id != 'auto' && track.id != 'no',
    );
    if (!hasReal) return const [];
    return tracks
        .map((track) => {'id': track.id, 'label': _subtitleTrackLabel(track)})
        .toList(growable: false);
  }

  List<AudioTrack> _nativeAudioTracks() {
    return _player.state.tracks.audio
        .where((track) => track.id != 'auto' && track.id != 'no')
        .toList();
  }

  List<Map<String, String>> _nativeAudioTrackPayload() {
    final tracks = _nativeAudioTracks();
    // Switching is only meaningful with at least two real tracks.
    if (tracks.length < 2) return const [];
    return tracks
        .map((track) => {'id': track.id, 'label': _audioTrackLabel(track)})
        .toList(growable: false);
  }

  String _audioTrackLabel(AudioTrack track) {
    final parts = <String>[];
    final language = track.language?.trim();
    if (language != null && language.isNotEmpty) {
      parts.add(language.toUpperCase());
    }
    final title = track.title?.trim();
    if (title != null && title.isNotEmpty) parts.add(title);
    final codec = _codecLabel(track.codec);
    if (codec.isNotEmpty) parts.add(codec);
    final channels = _channelsLabel(track);
    if (channels.isNotEmpty) parts.add(channels);
    if (parts.isEmpty) return 'Audio ${track.id}';
    return parts.join(' · ');
  }

  Future<void> _selectNativeAudioTrack(String id) async {
    AudioTrack? selected;
    for (final track in _nativeAudioTracks()) {
      if (track.id == id) {
        selected = track;
        break;
      }
    }
    if (selected == null) return;
    _logPlayback(
      'native audio select id=${selected.id} '
      'label=${_audioTrackLabel(selected)}',
    );
    await _player.setAudioTrack(selected);
  }

  String _speedId(double rate) => rate.toStringAsFixed(2);

  String _speedLabel(double rate) {
    if (rate == 1.0) return 'Normal (1.0×)';
    final text = rate == rate.roundToDouble()
        ? rate.toStringAsFixed(1)
        : rate.toString();
    return '$text×';
  }

  List<Map<String, String>> _speedOptionPayload() {
    if (_isLive) return const [];
    return _speedOptions
        .map((rate) => {'id': _speedId(rate), 'label': _speedLabel(rate)})
        .toList(growable: false);
  }

  Future<void> _cycleNativeAspect() async {
    _aspectModeIndex = (_aspectModeIndex + 1) % kAspectModes.length;
    _persistAspectLabel(kAspectModes[_aspectModeIndex].label);
    // The embedded overlay reads its `aspectLabel` from this index through
    // `PlayerScreen.build`, and `_syncNativeControlState()` below is a no-op
    // off the native surfaces — so without an explicit rebuild the new text
    // chip kept rendering the *previous* mode while the picture changed under
    // it. A control that lies about its own state is worse than the bare icon
    // it replaced. (The Linux-native branch is unaffected; it pushes the label
    // over IPC.)
    if (mounted) setState(() {});
    final mode = kAspectModes[_aspectModeIndex];
    final platform = _player.platform;
    if (platform is NativePlayer) {
      final properties = <String, String>{
        'panscan': mode.panscan,
        'video-aspect-override': mode.aspect,
        // Restored explicitly by every mode, not just set by Stretch: the modes
        // are cycled, so leaving Stretch has to undo it on the next press.
        'keepaspect': mode.keepaspect,
      };
      for (final entry in properties.entries) {
        try {
          await platform.setProperty(entry.key, entry.value);
        } catch (error) {
          _logPlayback('warn mpv aspect ${entry.key} failed: $error');
        }
      }
    }
    _logPlayback('native aspect mode=${mode.label}');
    await _syncNativeControlState();
  }

  // The selected track often reads as the `auto` placeholder (null codec/fps)
  // even while a concrete track is playing, so fall back to the first real
  // track for the info panel's codec/fps/channels.
  VideoTrack _infoVideoTrack() {
    final selected = _player.state.track.video;
    if (selected.codec != null || selected.fps != null) return selected;
    for (final track in _player.state.tracks.video) {
      if (track.id != 'auto' && track.id != 'no') return track;
    }
    return selected;
  }

  AudioTrack _infoAudioTrack() {
    final selected = _player.state.track.audio;
    if (selected.codec != null || selected.channels != null) return selected;
    for (final track in _player.state.tracks.audio) {
      if (track.id != 'auto' && track.id != 'no') return track;
    }
    return selected;
  }

  // Live EPG now/next snapshot for the native overlays. Epoch values are passed
  // as doubles (ms) so they survive the MethodChannel without int32 truncation.
  Map<String, Object?> _epgPayload() {
    final now = _epgNow;
    final next = _epgNext;
    return {
      if (now != null) ...{
        'epgNowTitle': now.title,
        'epgNowStartMs': now.start.millisecondsSinceEpoch.toDouble(),
        'epgNowStopMs': now.stop.millisecondsSinceEpoch.toDouble(),
        if (now.description != null && now.description!.isNotEmpty)
          'epgNowDesc': now.description,
      },
      if (next != null) ...{
        'epgNextTitle': next.title,
        'epgNextStartMs': next.start.millisecondsSinceEpoch.toDouble(),
        'epgNextStopMs': next.stop.millisecondsSinceEpoch.toDouble(),
      },
    };
  }

  Map<String, Object?> _streamInfoPayload() {
    final params = _player.state.videoParams;
    final video = _infoVideoTrack();
    final audio = _infoAudioTrack();
    return {
      'videoWidth': params.w ?? video.w ?? 0,
      'videoHeight': params.h ?? video.h ?? 0,
      'fps': video.fps ?? 0.0,
      'dynamicRange': _dynamicRangeLabel(params),
      'videoCodec': _codecLabel(video.codec),
      'audioCodec': _codecLabel(audio.codec),
      'audioChannels': _channelsLabel(audio),
    };
  }

  String _dynamicRangeLabel(VideoParams params) => _dynamicRangeLabelFrom(
    gamma: params.gamma,
    primaries: params.primaries,
    matrix: params.colormatrix,
  );

  /// Shared by [_dynamicRangeLabel] (embedded/Windows, from media_kit's
  /// [VideoParams]) and [_probeLinuxNativeHdr] (native Linux, from
  /// [LinuxHdrColorimetry] read over mpv's own IPC socket) — same label
  /// vocabulary, same PQ/HLG/BT.2020/Dolby Vision precedence either way.
  /// Delegates to the pure top-level [dynamicRangeLabelFrom], threading this
  /// screen's live [_hdr10Plus] state so both PQ variants render correctly.
  String _dynamicRangeLabelFrom({
    String? gamma,
    String? primaries,
    String? matrix,
  }) => dynamicRangeLabelFrom(
    gamma: gamma,
    primaries: primaries,
    matrix: matrix,
    hdr10Plus: _hdr10Plus,
  );

  /// Best-effort HDR10+ detection for the Windows/embedded mpv path (see
  /// [_hdr10Plus]). The native Linux path is probed separately by
  /// [_probeLinuxNativeHdr] — the native mpv process is a different OS
  /// process from the embedded [_player], so its video params never reach
  /// `_player.stream.videoParams` in the first place.
  ///
  /// mpv exposes no "has HDR10+" flag, so we read the ST2094-40 per-scene
  /// dynamic-metadata sub-properties. These are non-zero only when the stream
  /// actually carries dynamic metadata and — unlike `max-pq-y`/`sig-peak` — are
  /// not synthesised by `hdr-compute-peak`, so they don't false-positive on plain
  /// HDR10. Any missing property / error leaves us at "HDR10 · PQ".
  Future<void> _probeHdr10Plus(VideoParams params) async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    if (_linuxNativeSession != null) return;
    final gamma = params.gamma?.toLowerCase() ?? '';
    if (!gamma.contains('pq')) {
      // Not PQ -> can't be HDR10+. Clear any stale detection from a prior stream.
      _hdr10Plus = false;
      return;
    }
    if (_hdr10Plus || _probingHdr10Plus) return;
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    _probingHdr10Plus = true;
    try {
      for (final prop in const [
        'video-params/scene-max-r',
        'video-params/scene-max-g',
        'video-params/scene-max-b',
        'video-params/scene-avg',
      ]) {
        final raw = (await platform.getProperty(prop)).trim();
        final value = double.tryParse(raw);
        if (value != null && value > 0) {
          _hdr10Plus = true;
          _logPlayback('hdr10+ detected via $prop=$value');
          unawaited(_syncNativeControlState());
          // The embedded Linux overlay reads the label through
          // _dynamicRangeLabel — rebuild so the badge upgrades immediately
          // instead of on its next scheduled refresh.
          if (mounted) setState(() {});
          break;
        }
      }
    } catch (_) {
      // Property unavailable on this mpv build -> stay at HDR10 (conservative).
    } finally {
      _probingHdr10Plus = false;
    }
  }

  /// Native-Linux counterpart to [_probeHdr10Plus]. Called once, shortly
  /// after [LinuxNativeSession.start] launches, since there's no equivalent
  /// of media_kit's `videoParams` stream to trigger on: the native mpv
  /// process is a separate OS process, so its output never reaches the
  /// embedded [_player]. Reads the output colorimetry over the session's own
  /// IPC socket (preferring the post-render `video-target-params`, so a
  /// tone-mapped-to-SDR stream is reported honestly) and logs it to
  /// diagnostics either way, so exported logs show whether HDR actually
  /// engaged — then upgrades PQ to HDR10+ if real ST2094-40 scene metadata is
  /// present, mirroring the Windows heuristic in [_probeHdr10Plus].
  Future<void> _probeLinuxNativeHdr(LinuxNativeSession session) async {
    if (_linuxNativeSession != session) return;
    final colorimetry = await session.hdrColorimetry();
    if (_linuxNativeSession != session) return;
    final dynamicRange = _dynamicRangeLabelFrom(
      gamma: colorimetry.gamma,
      primaries: colorimetry.primaries,
      matrix: colorimetry.colormatrix,
    );
    _logPlayback(
      'linux native colorimetry gamma=${colorimetry.gamma} '
      'primaries=${colorimetry.primaries} sigPeak=${colorimetry.sigPeak} '
      'dynamicRange=$dynamicRange',
    );
    final gamma = colorimetry.gamma?.toLowerCase() ?? '';
    if (gamma.contains('pq') && colorimetry.hasHdr10PlusMetadata) {
      _hdr10Plus = true;
      _logPlayback('hdr10+ detected via video-target-params scene metadata');
      // The Lua badge can't read scene metadata itself — ship the upgrade to
      // the overlay now that it's known.
      await _pushLinuxOverlayState();
    }
  }

  String _codecLabel(String? codec) {
    if (codec == null || codec.trim().isEmpty) return '';
    switch (codec.toLowerCase()) {
      case 'hevc':
        return 'HEVC';
      case 'h264':
        return 'H.264';
      case 'mpeg2video':
        return 'MPEG-2';
      case 'av1':
        return 'AV1';
      case 'vp9':
        return 'VP9';
      case 'eac3':
        return 'E-AC3';
      case 'ac3':
        return 'AC3';
      case 'aac':
        return 'AAC';
      case 'mp3':
        return 'MP3';
      default:
        return codec.toUpperCase();
    }
  }

  String _channelsLabel(AudioTrack track) {
    final channels = track.channels?.trim();
    if (channels != null && channels.isNotEmpty) return channels;
    final count = track.audiochannels ?? track.channelscount;
    if (count != null && count > 0) {
      if (count == 1) return 'Mono';
      if (count == 2) return 'Stereo';
      return '$count ch';
    }
    return '';
  }

  List<SubtitleTrack> _nativeSubtitleTracks() {
    final external = _stream.subtitles.map(
      (subtitle) => SubtitleTrack.uri(
        subtitle.url,
        title: subtitle.label,
        language: subtitle.language,
      ),
    );
    final real = _player.state.tracks.subtitle
        .where((track) => track.id != 'auto' && track.id != 'no')
        .toList();
    final seen = <String>{'auto', 'no'};
    final merged = <SubtitleTrack>[SubtitleTrack.auto(), SubtitleTrack.no()];
    for (final track in [...external, ...real]) {
      if (seen.add(track.id)) merged.add(track);
    }
    return merged;
  }

  String _subtitleTrackLabel(SubtitleTrack track) {
    if (track.id == 'auto') return 'Auto';
    if (track.id == 'no') return 'Off';
    final title = track.title?.trim();
    if (title != null && title.isNotEmpty) return title;
    final language = track.language?.trim();
    if (language != null && language.isNotEmpty) return language.toUpperCase();
    return 'Subtitle ${track.id}';
  }

  Widget _playbackSurface() {
    // Transparent while the adopted-handoff Activity launches/plays — the
    // route below (channel list + frozen preview frame) shows through instead
    // of a black flash.
    if (_transparentHandoff) return const SizedBox.expand();
    // Order matters: the native check comes first so the happy path never
    // *reads* `_controller` — reading it is what constructs it (see the field's
    // doc comment). Only once the embedded surface is genuinely going to render
    // do we pay for a VideoController.
    if (_nativePlaybackLaunched) return _nativePlaybackOverlay();
    if (_controller == null) return _nativePlaybackOverlay();
    return PlayerVideoSurface(
      videoFit: kAspectModes[_aspectModeIndex].fit,
      key: _embeddedSurfaceKey,
      player: _player,
      controller: _controller,
      title: _title,
      sourceName: _sourceName,
      aspectLabel: kAspectModes[_aspectModeIndex].label,
      // Windows fullscreen is a window operation the runner owns; media_kit's
      // own toggle is inert here. See [_toggleFullscreenForCurrentSurface].
      onRequestFullscreen: (Platform.isWindows || Platform.isLinux)
          ? () => unawaited(_toggleFullscreenForCurrentSurface())
          : null,
      epgNow: _epgNow,
      epgNext: _epgNext,
      isLive: _isLive,
      canFavorite: _canFavorite,
      favorite: _favorite,
      liveSynced: _liveSynced,
      liveDelayBadge: _liveDelayBadge,
      liveDelayInfo: _liveDelayInfo,
      zap: _zapBannerState(),
      quickList: _quickListState(),
      zapEnabled: _zapEnabled,
      onOpenQuickList: _zapEnabled ? _toggleQuickList : null,
      dynamicRangeLabel: _dynamicRangeLabel,
      onBack: _back,
      onToggleFavorite: _toggleFavorite,
      onPlayPause: _togglePlayback,
      onGoLive: _goToLive,
      onCycleAspect: _cycleNativeAspect,
    );
  }

  /// Whether an in-cache skip is off the table right now, whatever the cache
  /// looks like.
  ///
  /// A reconnect (or an EOF that has already decided one is owed) is on its
  /// way to a fresh connection, and trimming a cache that is about to be
  /// thrown away buys nothing while risking a seek into the dying demuxer's
  /// tail. A settling zap has *deliberately stopped* the stream it is about to
  /// replace. An escalation is mid-swap between two surfaces. And
  /// `!_latency.baselined` is this route's handoff window: every
  /// preview→fullscreen claim, engine swap and reload calls
  /// [_resetLiveLatency], so an un-baselined tracker means no media has moved
  /// on *this* session yet — there is nothing to trim and `time-pos` describes
  /// the previous one.
  bool get _liveTrimSuppressed =>
      _reconnecting ||
      _endedPending ||
      (_zap?.settling ?? false) ||
      _windowsEscalating ||
      _linuxEscalating ||
      !_latency.baselined;

  /// "Go to live" without a reload: step the playhead forward over the
  /// backlog mpv has already downloaded.
  ///
  /// Returns true when the skip was made **and verified**, i.e. the caller
  /// must not go on to reload. Every other outcome — a surface that can't
  /// trim, a suppression, an unreadable or too-shallow cache, a seek that
  /// didn't take — returns false and falls through to the reload path
  /// unchanged. The fallback is the point: this is an optimisation over a
  /// control that already worked, and it must never be able to leave the
  /// press unanswered. See `live_trim.dart` for the arithmetic and the
  /// evidence.
  ///
  /// Never automatic. The watchdog's reconnect and the zap settle keep their
  /// reloads; only the user's own press reaches here.
  Future<bool> _tryLiveCacheSkip() async {
    if (!_canTrimLiveCache || _liveTrimSuppressed) return false;
    final session = _linuxNativeSession;
    final platform = _player.platform;
    if (session == null && platform is! NativePlayer) return false;

    // Read both ends fresh. The 1 Hz latency sample's figures are up to a
    // second old, and this computes a seek target *and* the distance it must
    // be seen to move — stale inputs would aim short and then fail their own
    // verification.
    Future<int?> readPosition() async => session != null
        ? session.readPositionMs()
        : _mpvPropertyMs(platform as NativePlayer, 'time-pos');

    final int? positionMs;
    final int aheadMs;
    try {
      // **A paused stream keeps the reload.** Trimming its cache would answer
      // "Go to live" by moving the playhead and leaving the picture frozen
      // where the user paused it, while the reload has always resumed at the
      // live edge — and the verification below would be reading a playhead
      // that nothing but the seek itself moves. The native session has no
      // local mirror of mpv's pause state, so ask mpv, exactly as
      // [_togglePlayback] does.
      final playing = session != null
          ? (await session.getPropertyBool('pause')) == false
          : _player.state.playing;
      if (!playing) return false;
      positionMs = await readPosition();
      aheadMs = session != null
          ? await session.readBufferedAheadMs()
          : await _mpvPropertyMs(
                  platform as NativePlayer,
                  'demuxer-cache-duration',
                ) ??
                -1;
    } catch (_) {
      _logPlayback(liveTrimUnavailableLogLine(LiveTrimUnavailable.unknown));
      return false;
    }
    if (!mounted) return false;
    if (positionMs == null) {
      _logPlayback(liveTrimUnavailableLogLine(LiveTrimUnavailable.unknown));
      return false;
    }

    final decision = decideLiveTrim(positionMs: positionMs, aheadMs: aheadMs);
    if (!decision.canSkip) {
      _logPlayback(liveTrimUnavailableLogLine(decision.unavailable!));
      return false;
    }

    // `absolute+keyframes`: a live TS has no index, so an exact seek would ask
    // the demuxer to decode up to the target. Keyframe-accurate lands on the
    // IDR at or before it, which is also why the verification below accepts
    // half the requested jump.
    final target = (decision.targetPositionMs / 1000).toStringAsFixed(3);
    try {
      if (session != null) {
        await session.command(['seek', target, 'absolute+keyframes']);
      } else {
        await (platform as NativePlayer).command([
          'seek',
          target,
          'absolute+keyframes',
        ]);
      }
      await Future<void>.delayed(kTrimVerifyDelay);
      if (!mounted) return false;
      final after = await readPosition();
      if (after == null) {
        _logPlayback(
          liveTrimUnavailableLogLine(LiveTrimUnavailable.unverified),
        );
        return false;
      }
      final jumped = after - positionMs;
      if (!decision.verifiedBy(jumped)) {
        _logPlayback(
          liveTrimUnavailableLogLine(LiveTrimUnavailable.unverified),
        );
        return false;
      }
      // The **measured** jump, not the requested one: a keyframe seek lands
      // where it lands, and crediting more than was taken would under-report
      // the delay for the rest of the session.
      _latency.credit(jumped);
      _logPlayback(
        liveTrimSkipLogLine(jumpedMs: jumped, aheadBeforeMs: aheadMs),
      );
    } catch (_) {
      _logPlayback(liveTrimUnavailableLogLine(LiveTrimUnavailable.unverified));
      return false;
    }
    if (!mounted) return false;
    _restoreLiveSync();
    return true;
  }

  /// Reads an mpv property expected to hold seconds, in milliseconds, or null
  /// when this build/stream won't answer.
  Future<int?> _mpvPropertyMs(NativePlayer platform, String property) async {
    final raw = await platform.getProperty(property);
    final seconds = double.tryParse(raw.trim());
    if (seconds == null || seconds.isNaN) return null;
    return (seconds * 1000).round();
  }

  /// Puts the stream back "at the live edge" for every surface this route
  /// draws — the half of go-live that isn't the reload.
  ///
  /// The two natives have to be told explicitly: `liveSynced` is what gates
  /// their "Go to live" chip, and it is a visible state change rather than a
  /// once-a-second number, so it goes around the 2 Hz control coalescer the
  /// same way losing sync does in [_publishLiveLatency].
  void _restoreLiveSync() {
    if (!mounted) return;
    setState(() => _liveSynced = true);
    if (_linuxNativeSession != null) {
      unawaited(_pushLinuxOverlayState());
    } else if (_usesWindowsNativeSurface) {
      unawaited(_syncNativeControlState());
    }
  }

  Future<void> _goToLive() async {
    if (!_isLive) return;
    // Try to step over the backlog inside the cache first: on an mpv surface
    // that is a seek, against a reload's provider round trip, fresh token and
    // emptied buffer. It answers the press itself when it verifies, and is
    // otherwise invisible — every failure path falls through to exactly the
    // reload this control has always done.
    if (await _tryLiveCacheSkip()) return;
    if (!mounted) return;
    // An explicit jump to the live edge is the reload a pending EOF was
    // waiting for; letting it stand would reconnect again a tick later.
    _endedPending = false;
    // Reset before the (possibly slow) re-resolve rather than after the
    // reopen: the tracker is unbaselined until media moves again, so the
    // round trip itself can't be charged to the new session as drift.
    _resetLiveLatency('golive');
    final stream = await _freshLiveStream();
    if (!mounted) return;
    if (_linuxNativeSession != null) {
      final session = _linuxNativeSession!;
      await session.command(
        LinuxNativeSession.buildHeaderFieldsCommand(stream.headers),
      );
      await session.command(['loadfile', stream.url, 'replace']);
      if (mounted) setState(() => _liveSynced = true);
      await _pushLinuxOverlayState();
      return;
    }
    await _player.open(
      Media(
        stream.url,
        httpHeaders: stream.headers.isEmpty ? null : stream.headers,
      ),
    );
    if (mounted) setState(() => _liveSynced = true);
  }

  Future<void> _togglePlayback() async {
    if (_linuxNativeSession != null) {
      final session = _linuxNativeSession!;
      // Mirror the embedded branch below: pausing a synced live stream drops
      // sync, so the overlay's "Go to live" affordance and LIVE pill greying
      // must follow. The native session has no local mirror of mpv's
      // playing/paused state, so ask mpv directly (before toggling) rather
      // than guessing.
      if (_isLive && _liveSynced) {
        final paused = await session.getPropertyBool('pause');
        if (paused == false && mounted) {
          setState(() => _liveSynced = false);
        }
      }
      await session.command(const ['cycle', 'pause']);
      if (_isLive) await _pushLinuxOverlayState();
      return;
    }
    if (_isLive && _player.state.playing && mounted) {
      setState(() => _liveSynced = false);
    }
    await _player.playOrPause();
  }

  Future<void> _configureNativePlayer(
    NativePlayer platform,
    int? nativeWindowHandle,
  ) async {
    // Layered over the base options rather than replacing them: the preset
    // only carries cache depth, and `normal` carries nothing at all so an
    // untouched source runs mpv's own defaults exactly as before.
    final bufferOptions = mpvBufferOptions(_bufferPreset);
    final options = _isLive
        ? {...kLiveMpvOptions, ...bufferOptions}
        : <String, String>{
            ...bufferOptions,
            // File-cache creation can fail for provider HTTP URLs on Windows,
            // and mpv still has the in-memory buffer configured above.
            'cache-on-disk': 'no',
            'demuxer-max-back-bytes': '48MiB',
            'network-timeout': '15',
          };
    // Logged unconditionally, including `normal`. Gating it on the options
    // being non-empty meant a diagnostics export could not tell "the user chose
    // normal" from "the preset never reached the player" — which is exactly the
    // question a buffering report asks.
    _logPlayback(
      'buffer preset=${_bufferPreset.storageName} '
      'mpv=${bufferOptions.isEmpty ? 'defaults' : bufferOptions}',
    );

    final videoOptions = nativeWindowHandle != null
        ? <String, String>{
            // On Windows, prefer mpv's D3D11 path and advertise HDR metadata
            // to the display stack. With a native HWND, mpv presents directly
            // instead of round-tripping frames through Flutter's SDR texture.
            'vid': 'auto',
            // gpu-next is libplacebo's renderer; it has the modern HDR and
            // Dolby Vision (P5/P8) handling the legacy 'gpu' VO lacks. Requires
            // a libplacebo-enabled libmpv (see windows/libmpv/README.md);
            // falls back to 'gpu' when that build isn't present.
            'vo': 'gpu-next,gpu',
            'gpu-api': 'd3d11',
            'gpu-context': 'd3d11',
            // Hardware-decode on the GPU. `auto-safe` lets mpv negotiate the
            // best working method (d3d11va zero-copy with this d3d11 path) and
            // fall back cleanly to software when a codec/driver combo isn't
            // supported — forcing `d3d11va` could half-init and stall/desync.
            // 4K HEVC/10-bit is too heavy for software decode, so we want HW.
            'hwdec': 'auto-safe',
            // 10-bit swapchain so HDR/10-bit output isn't truncated to 8-bit,
            // without forcing the desktop into HDR globally.
            'd3d11-output-format': 'rgb10_a2',
            'osd-level': '1',
            'target-colorspace-hint': 'yes',
            'tone-mapping': 'auto',
            'hdr-compute-peak': 'yes',
            // Derived from the resolved initial mode, not hardcoded — these
            // must agree or the chip names a mode the picture isn't in. All
            // three levers, not just panscan: the index is restored from the
            // user's stored choice now, so it can open on 16:9 or 4:3, which
            // only `video-aspect-override` expresses.
            'panscan': kAspectModes[_aspectModeIndex].panscan,
            'keepaspect': kAspectModes[_aspectModeIndex].keepaspect,
            'video-aspect-override': kAspectModes[_aspectModeIndex].aspect,
            'sub-ass': 'yes',
            'sub-visibility': 'yes',
            'secondary-sub-visibility': 'yes',
            'sub-use-margins': 'no',
          }
        : embeddedVideoOptionsForPlatform();

    final nativeWindowOptions = nativeWindowHandle == null
        ? const <String, String>{}
        : <String, String>{
            'wid': nativeWindowHandle.toString(),
            'force-window': 'yes',
            'keepaspect-window': 'yes',
          };

    // Order matters: options apply sequentially, and `wid` must land before
    // `vo`/`force-window`. Setting `vo=gpu-next` on an already-playing player
    // (the preview hot-swap) with no `wid` yet makes mpv create the VO in its
    // *own* top-level window, then recreate it into the child surface when
    // `wid` arrives — visible as a stray window popping up during the
    // preview → fullscreen handoff.
    await applyMpvOptions(platform, {
      ...options,
      ...nativeWindowOptions,
      ...videoOptions,
    }, onWarn: (message) => _logPlayback('warn $message'));
  }

  // Logs which video output / decoder mpv actually initialized — tells us
  // whether `gpu-next` loaded or fell back to `gpu`, and the active colorspace.
  Future<void> _logActiveVideoOutput() async {
    if (_loggedActiveVo && _loggedHwdec) return;
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    try {
      if (!_loggedActiveVo) {
        final vo = await platform.getProperty('current-vo');
        if (vo.isNotEmpty) {
          _loggedActiveVo = true;
          _logPlayback('active vo=$vo');
        }
      }
      // The decoder initializes a beat after the VO, so hwdec-current is often
      // still empty on the first videoParams event — only log it (once) once it's
      // actually engaged, so an empty reading isn't mistaken for software decode.
      if (!_loggedHwdec) {
        final hwdec = await platform.getProperty('hwdec-current');
        if (hwdec.isNotEmpty && hwdec != 'no') {
          _loggedHwdec = true;
          _logPlayback('active hwdec=$hwdec');
        }
      }
    } catch (error) {
      _loggedActiveVo = true;
      _loggedHwdec = true;
      _logPlayback('warn query active vo failed: $error');
    }
  }

  Future<void> _setNativeHeaderOptions(
    NativePlayer platform,
    Map<String, String> headers,
  ) async {
    final userAgent = headers.entries
        .where((entry) => entry.key.toLowerCase() == 'user-agent')
        .map((entry) => entry.value)
        .firstOrNull;
    if (userAgent != null && userAgent.isNotEmpty) {
      try {
        await platform.setProperty('user-agent', userAgent);
      } catch (error) {
        _logPlayback('warn mpv user-agent failed: $error');
      }
    }
    final referrer = headers.entries
        .where((entry) {
          final key = entry.key.toLowerCase();
          return key == 'referer' || key == 'referrer';
        })
        .map((entry) => entry.value)
        .firstOrNull;
    if (referrer != null && referrer.isNotEmpty) {
      try {
        await platform.setProperty('referrer', referrer);
      } catch (error) {
        _logPlayback('warn mpv referrer failed: $error');
      }
    }
  }

  /// Persist the embedded or Linux-native player's current VOD position. The
  /// Android native Activity and the iOS presented controller report their
  /// position via `nativeClosed` instead.
  ///
  /// Returns the write's Future so exit paths can await it — the "Continue
  /// watching" rail is reloaded right after this route pops, and `pop()`'s
  /// Future resolves as soon as `pop()` is *called*, well before this route's
  /// `dispose()` (previously the only place a generic Back saved the final
  /// position) actually runs on the next frame. A fire-and-forget save there
  /// raced the reload and reliably lost, which is why the rail looked stale
  /// until a manual refresh re-read the by-then-completed write.
  Future<void> _persistPlaybackPosition() async {
    final playback = widget.playback;
    if (playback == null || _isLive) return;
    // Android's Activity and iOS's presented controller both own the position
    // and report it back through `nativeClosed`; this `_player` is idle, so
    // reading its (zero) position here would overwrite the real one.
    if ((Platform.isAndroid || Platform.isIOS) && _nativePlaybackLaunched) {
      return;
    }
    final linuxSession = _linuxNativeSession;
    if (linuxSession != null) {
      final linuxState = await linuxSession.playbackState();
      if (linuxState == null) return;
      await playback.db.savePlaybackPosition(
        playback.sourceId,
        playback.kind,
        playback.itemId,
        position: linuxState.position,
        duration: linuxState.duration,
      );
      return;
    }
    final position = _player.state.position;
    final duration = _player.state.duration;
    if (duration <= Duration.zero) return;
    await playback.db.savePlaybackPosition(
      playback.sourceId,
      playback.kind,
      playback.itemId,
      position: position,
      duration: duration,
    );
  }

  @override
  void dispose() {
    _logPlayback('player dispose instance=${identityHashCode(this)}');
    // The zap controller is the *caller's* (it outlives this route long enough
    // for the channel list to read where the session ended), so unhook rather
    // than dispose — and unhook the play/stop callbacks too, or a settle that
    // lands after the pop would reopen a torn-down surface.
    final zap = _zap;
    if (zap != null) {
      zap.removeListener(_onZapChanged);
      zap.onPlay = null;
      zap.onStopCurrent = null;
    }
    if (_lifecycleObserverRegistered) {
      WidgetsBinding.instance.removeObserver(this);
      _lifecycleObserverRegistered = false;
    }
    final token = _hdrToken;
    if (token != null) {
      _hdrOwner.release(token);
    }
    // Balances every acquire this route made (the embedded branch of `_open`
    // and the `engineFailed` fallback), and is a no-op if it made none — an
    // AVPlayer-routed route never claims here, and the presented controller
    // released its own claim independently. Unbalanced, this would leave the
    // process-wide session active forever and block other apps from resuming
    // audio, which is why it sits with the other unconditional teardown.
    unawaited(_iosAudioSession.release());
    _positionPersistTimer?.cancel();
    // The route is going away, so a pending iOS fallback is moot — but the
    // poll must not outlive it (it captures `this` and calls setState).
    _iosFallbackPending = false;
    _iosFallbackTimer?.cancel();
    _iosFallbackTimer = null;
    // Last-resort safety net (e.g. dispose without an explicit exit path) —
    // the real save-before-pop is in _exitAndPop/nativeClosed, both of which
    // run and complete well before this.
    unawaited(_persistPlaybackPosition());
    final reconnectTimer = _reconnectTimer;
    if (reconnectTimer != null) {
      final wasActive = reconnectTimer.isActive;
      reconnectTimer.cancel();
      if (wasActive) ResourceCounters.decReconnectTimers();
    }
    _controlSyncThrottle?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _flushDedup();
    if (Platform.isWindows && _windowsNativeSurface != null) {
      _scheduleWindowsNativeTeardown();
    }
    unawaited(_teardownLinuxNative());
    _disposePlayerNonBlocking();
    super.dispose();
  }

  /// Tears down the Linux-native session state: marks closing, cancels the
  /// IPC subscriptions, and — only if this call is the one that still owns a
  /// live session (_exitAndPop, _finishLinuxNativePlayback, or dispose may
  /// each get here first) — disposes it and decrements its counter, so no
  /// path can double-decrement. Sole teardown implementation; `dispose()`
  /// fire-and-forgets it, `_exitAndPop` awaits it.
  Future<void> _teardownLinuxNative() async {
    _linuxNativeClosing = true;
    final controlSub = _linuxNativeControlSub;
    final playbackSub = _linuxNativePlaybackSub;
    _linuxNativeControlSub = null;
    _linuxNativePlaybackSub = null;
    final linuxSession = _linuxNativeSession;
    _linuxNativeSession = null;
    await controlSub?.cancel();
    await playbackSub?.cancel();
    if (linuxSession != null) {
      await linuxSession.dispose();
      ResourceCounters.decLinuxNativeSessions();
    }
  }

  void _disposePlayerNonBlocking() {
    // An adopted player is the caller's; so is the controller that came with
    // it (`existingPlayer`/`existingController` are always passed together),
    // so nothing here is this route's to count down.
    if (!_ownsPlayer) return;
    // media_kit's `VideoController` has no `dispose()` — disposing the player
    // is what drains `player.platform.release` into `VideoOutputManager.Dispose`
    // and releases the Android SurfaceProducer. So the controller's count
    // comes off exactly here, once that future completes.
    void released() {
      ResourceCounters.decMediaKitPlayers();
      if (_ownsController) ResourceCounters.decMediaKitVideoControllers();
    }

    final platform = _player.platform;
    if (Platform.isWindows && platform is NativePlayer) {
      unawaited(platform.dispose(synchronized: false).then((_) => released()));
    } else {
      unawaited(_player.dispose().then((_) => released()));
    }
  }

  void _back() {
    unawaited(_exitAndPop());
  }

  Future<void> _exitAndPop() async {
    // Hand the window back before leaving. `defaultEnterNativeFullscreen` has
    // no owner but this route, so skipping it would strand the whole app
    // fullscreen after the player closed.
    await _setEmbeddedWindowFullscreen(false);
    // Await the final position write before popping — see the doc comment on
    // _persistPlaybackPosition for why this can't be fire-and-forget here.
    await _persistPlaybackPosition();
    await _teardownLinuxNative();
    if (Platform.isWindows && _nativePlaybackLaunched) {
      await _prepareWindowsNativeExit();
      _scheduleWindowsNativeTeardown(prepared: true);
    }
    if (mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop(_didWindowsHotSwap);
    }
  }

  void _toggleFavorite() {
    if (!_canFavorite) return;
    final next = !_favorite;
    setState(() => _favorite = next);
    unawaited(_writeFavorite(next));
  }

  void _seekBy(int seconds) {
    if (_isLive) return; // live has no meaningful timeline to seek
    if (_linuxNativeSession != null) {
      unawaited(_linuxNativeSession!.command(['seek', seconds, 'relative']));
      return;
    }
    final pos = _player.state.position + Duration(seconds: seconds);
    _player.seek(pos < Duration.zero ? Duration.zero : pos);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _transparentHandoff ? Colors.transparent : Colors.black,
      body: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (_handleZapInput(const ZapCommand(ZapCommandKind.back))) return;
            // Deliberately **no** `_handlePlaybackInput()` here, unlike every
            // other binding: Escape is the peel key, and revealing the chrome
            // first would make the "hide visible chrome" rung undo the reveal
            // instead of peeling — Escape from a hidden-chrome player would
            // then never reach the exit rung at all.
            //
            // Single-press peel on the shared embedded overlay (Linux + Windows
            // SDR): one rung per press — info panel, then visible chrome — and
            // only once nothing is left does the press exit, which is the
            // native overlays' menu→info→hide→exit ladder. (An open track/
            // subtitle/speed menu is a modal route that answers Escape itself,
            // so it peels first without this binding ever running.) The
            // on-screen back arrow still exits directly (handled inside the
            // overlay).
            if (_embeddedSurfaceKey.currentState?.handleBackPeel() ?? false) {
              return;
            }
            _back();
          },
          const SingleActivator(LogicalKeyboardKey.space): () {
            _handlePlaybackInput();
            unawaited(_togglePlayback());
          },
          const SingleActivator(LogicalKeyboardKey.select): () {
            // A half-typed channel number commits on OK rather than waiting
            // out its idle timer; only then does OK mean what it always did.
            if (_handleZapInput(const ZapCommand(ZapCommandKind.activate))) {
              return;
            }
            _handlePlaybackInput();
            unawaited(_togglePlayback());
          },
          const SingleActivator(LogicalKeyboardKey.enter): () {
            // A half-typed channel number commits on OK rather than waiting
            // out its idle timer; only then does OK mean what it always did.
            if (_handleZapInput(const ZapCommand(ZapCommandKind.activate))) {
              return;
            }
            _handlePlaybackInput();
            unawaited(_togglePlayback());
          },
          const SingleActivator(LogicalKeyboardKey.mediaPlayPause): () {
            _handlePlaybackInput();
            unawaited(_togglePlayback());
          },
          const SingleActivator(LogicalKeyboardKey.mediaPlay): () {
            _handlePlaybackInput();
            _player.play();
          },
          const SingleActivator(LogicalKeyboardKey.mediaPause): () {
            _handlePlaybackInput();
            _player.pause();
          },
          // Live + chrome hidden: Left opens the quick list (Phase 6 — not
          // consumed yet, so it falls through and simply reveals the chrome)
          // and Right is the "last channel" toggle. Both are free on live
          // today: `_seekBy` early-returns for a live stream, so these were
          // dead keys there.
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
            // Left opens the quick list, and once it is open Left is how the
            // mode stack is climbed back up (schedule → channels →
            // categories → closed) — the same peel-one-rung shape the live
            // tab's Back ladder uses, and the mirror of Right descending it.
            if (_zapArrowKeysActive &&
                _handleZapInput(
                  ZapCommand(
                    _zapListOpen
                        ? ZapCommandKind.back
                        : ZapCommandKind.openList,
                  ),
                )) {
              return;
            }
            _handlePlaybackInput();
            _seekBy(-10);
          },
          const SingleActivator(LogicalKeyboardKey.arrowRight): () {
            if (_zapArrowKeysActive &&
                _handleZapInput(
                  ZapCommand(
                    _zapListOpen
                        ? ZapCommandKind.descend
                        : ZapCommandKind.previousChannel,
                  ),
                )) {
              return;
            }
            _handlePlaybackInput();
            _seekBy(10);
          },
          const SingleActivator(LogicalKeyboardKey.keyF): () {
            _handlePlaybackInput();
            // Gate on the *surface*, not the platform. This used to read
            // `Platform.isLinux`, which sent the Windows **SDR-embedded** path
            // — the common Windows live path, reached through the same-channel
            // preview→fullscreen handoff — into `_toggleNativeFullscreen()`,
            // where it early-returned on `!_usesWindowsNativeSurface` and did
            // nothing at all, while the on-screen button sat there tooltipped
            // "Fullscreen (F)" and worked.
            unawaited(_toggleFullscreenForCurrentSurface());
          },
          // `M`: mini-player on the Windows native surface (the native side
          // owns the window geometry, so it can only act there), mute
          // everywhere else — which is what the Linux Lua OSD has always bound
          // it to, and the usual media-player convention. The two surfaces are
          // mutually exclusive, so there is no real collision.
          const SingleActivator(LogicalKeyboardKey.keyM): () {
            _handlePlaybackInput();
            if (_usesWindowsNativeSurface) {
              _toggleNativeMiniPlayer();
              return;
            }
            _embeddedSurfaceKey.currentState?.toggleMute();
          },
          if (_usesSharedEmbeddedOverlay) ...{
            const SingleActivator(LogicalKeyboardKey.keyI): () {
              _handlePlaybackInput();
              _embeddedSurfaceKey.currentState?.toggleInfo();
            },
            const SingleActivator(LogicalKeyboardKey.keyS): () {
              _handlePlaybackInput();
              _embeddedSurfaceKey.currentState?.toggleOverlayFavorite();
            },
            // Up/Down zap channels on a live stream **only while the chrome
            // is hidden**; with the bars on screen they stay volume, so the
            // control is never lost — just contextual, the same way the
            // native overlays hand the arrows to their control rows.
            const SingleActivator(LogicalKeyboardKey.arrowUp): () {
              // Over an open quick list the arrows move the **cursor**, and
              // they move it the way it looks: Up is one row up the list
              // (`zap:move:-1`), not "channel up", which is the next row
              // *down*. The dedicated CHANNEL_UP/PAGE_UP keys keep their own
              // list-order meaning — see `_handleQuickListCommand`.
              if (_zapArrowKeysActive &&
                  _handleZapInput(
                    _zapListOpen
                        ? const ZapCommand(ZapCommandKind.move, -1)
                        : const ZapCommand(ZapCommandKind.channelUp),
                  )) {
                return;
              }
              _handlePlaybackInput();
              _embeddedSurfaceKey.currentState?.adjustVolume(5);
            },
            const SingleActivator(LogicalKeyboardKey.arrowDown): () {
              if (_zapArrowKeysActive &&
                  _handleZapInput(
                    _zapListOpen
                        ? const ZapCommand(ZapCommandKind.move, 1)
                        : const ZapCommand(ZapCommandKind.channelDown),
                  )) {
                return;
              }
              _handlePlaybackInput();
              _embeddedSurfaceKey.currentState?.adjustVolume(-5);
            },
          },
          // Unambiguous zap keys: a dedicated remote key or a typed number
          // means one thing whether the chrome is up or not.
          if (_zapDirectKeysActive) ...{
            const SingleActivator(LogicalKeyboardKey.channelUp): () =>
                _handleZapInput(const ZapCommand(ZapCommandKind.channelUp)),
            const SingleActivator(LogicalKeyboardKey.pageUp): () =>
                _handleZapInput(const ZapCommand(ZapCommandKind.channelUp)),
            const SingleActivator(LogicalKeyboardKey.channelDown): () =>
                _handleZapInput(const ZapCommand(ZapCommandKind.channelDown)),
            const SingleActivator(LogicalKeyboardKey.pageDown): () =>
                _handleZapInput(const ZapCommand(ZapCommandKind.channelDown)),
            const SingleActivator(LogicalKeyboardKey.mediaLast): () =>
                _handleZapInput(
                  const ZapCommand(ZapCommandKind.previousChannel),
                ),
            // GUIDE is a dedicated key with no other meaning on this screen,
            // so — unlike Left — it opens the quick list whether the chrome
            // is up or not. Pressed again it closes it, because a dedicated
            // key that does nothing the second time reads as a dead remote.
            const SingleActivator(LogicalKeyboardKey.guide): _toggleQuickList,
            // `G` is the desktop stand-in for `GUIDE`, which no PC keyboard
            // has: the Windows native key ring already binds it and the Lua
            // OSD binds `g`, so without it the one desktop surface a Windows
            // SDR live stream actually lands on (this overlay) had no guide
            // key at all. Same toggle, same chrome-independence. It collides
            // with nothing — this screen binds only F, M, I and S.
            const SingleActivator(LogicalKeyboardKey.keyG): _toggleQuickList,
            for (final entry in kDigitEntryKeys.entries)
              SingleActivator(entry.key): () => _handleZapInput(
                ZapCommand(ZapCommandKind.digit, entry.value),
              ),
          },
        },
        child: Listener(
          onPointerHover: (_) => _handlePlaybackInput(),
          onPointerDown: (_) => _handlePlaybackInput(),
          onPointerMove: (_) => _handlePlaybackInput(),
          child: Focus(
            autofocus: true,
            child: Stack(
              children: [
                Positioned.fill(child: _playbackSurface()),
                if (_error case final error?)
                  Positioned.fill(
                    child: PlayerErrorOverlay(
                      message: error,
                      onBack: _back,
                      // A surfaced iOS fallback must retry *the fallback*, not
                      // `_open`: `_open` would reuse `widget.stream`, whose
                      // single-use Stalker `play_token` the failed AVPlayer
                      // attempt already burned. `_runIosFallbackNow` re-resolves
                      // through `_freshLiveStream` and keeps the VOD resume
                      // position. The tap itself is the visibility proof the
                      // deferral was waiting for.
                      onRetry: _iosFallbackPending ? _runIosFallbackNow : _open,
                    ),
                  ),
                // Windows draws its own "Reconnecting…" in the native overlay;
                // this covers the embedded media_kit path.
                if (_reconnecting && !_usesWindowsNativeSurface)
                  Positioned(
                    top: 24,
                    left: 0,
                    right: 0,
                    child: const Center(child: PlayerReconnectChip()),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // The native player (Android Activity / Windows HWND) renders over this route
  // and owns its own controls; this surface is only ever visible for the launch
  // flicker and is auto-popped on `nativeClosed`. Keep it a bare black fill — no
  // labels or buttons that would read as a stray extra screen.
  Widget _nativePlaybackOverlay() => const ColoredBox(color: Colors.black);

  // Redaction lives in net.dart (redactText) so the preview controller and
  // any other user-visible error path share the same scrubbing.
  String _redactPlayback(String value) => redactText(value);

  void _logPlayback(String message) {
    DiagnosticsLog.instance.add('player', message);
    developer.log(message, name: 'iptvs.player');
    debugPrint('[iptvs.player] $message');
  }

  // Collapses runs of identical messages (e.g. the hundreds of repeated
  // `hevc: Could not find ref with POC …` errors from bad DV P5 muxing) into a
  // single line plus a `(×N)` summary, so the exportable diagnostics stay
  // readable. Non-repeating lines pass straight through.
  String? _lastDedupMessage;
  int _dedupCount = 0;

  void _logPlaybackDeduped(String message) {
    if (message == _lastDedupMessage) {
      _dedupCount++;
      return;
    }
    _flushDedup();
    _lastDedupMessage = message;
    _logPlayback(message);
  }

  void _flushDedup() {
    if (_dedupCount > 0 && _lastDedupMessage != null) {
      _logPlayback('$_lastDedupMessage (×${_dedupCount + 1})');
    }
    _lastDedupMessage = null;
    _dedupCount = 0;
  }

  String _trackSummary(dynamic track) {
    final codec = track.codec == null ? '' : ' codec=${track.codec}';
    final decoder = track.decoder == null ? '' : ' decoder=${track.decoder}';
    final channels = track.channels == null
        ? ''
        : ' channels=${track.channels}';
    final rate = track.samplerate == null ? '' : ' rate=${track.samplerate}';
    final size = track.w == null || track.h == null
        ? ''
        : ' ${track.w}x${track.h}';
    return '${track.id}$codec$decoder$channels$rate$size';
  }
}
