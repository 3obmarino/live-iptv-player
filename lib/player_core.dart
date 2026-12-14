import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'app_state.dart';
import 'diag.dart';
import 'models.dart';
import 'l10n.dart';
import 'video_surface.dart';

/// Playback engine shared by the TV app and the phone/desktop player
/// screen: opens channels, reconnects dropped streams, reports status. UI
/// listens via ChangeNotifier.
class PlayerCore extends ChangeNotifier with WidgetsBindingObserver {
  /// [tag]: name in the player log ('tv', 'p'). [startTimeout]: reopen a
  /// channel when nothing has started by then. [volume]: 0-100, kept for
  /// new players (see [setVolume]); null leaves mpv's default.
  PlayerCore({
    this.tag = 'tv',
    this.startTimeout = const Duration(seconds: 10),
    double? volume,
  }) : _volume = volume {
    WidgetsBinding.instance.addObserver(this);
    _create();
  }

  final String tag;
  final Duration startTimeout;
  double? _volume;

  /// The current mpv player and its video output. A new one is made when
  /// the player settings changed (see [play]), so [generation] changes:
  /// screens re-attach to [player] and rebuild the Video widget when it does.
  late Player player;
  late VideoController controller;
  int generation = 0;
  final List<StreamSubscription<dynamic>> _subs = [];
  late Future<void> _ready;

  /// True while another app is in front: nothing may (re)start playback.
  bool _background = false;

  void _create() {
    generation++;
    _madeWith = _settingsKey();
    final p = newPlayer();
    player = p;
    final c = VideoController(p, configuration: videoConfig());
    controller = c;
    attachPlayerLog(p, controller, _subs, tag);
    _subs.add(p.stream.error.listen(_onError));
    _subs.add(p.stream.completed.listen((done) {
      if (done) _scheduleRetry('The stream ended');
    }));
    _subs.add(p.stream.playing.listen((v) {
      playing = v;
      notifyListeners();
    }));
    // The stream really runs once a picture size or sound format is known.
    void started(_) {
      if (!streamStarted(p)) return;
      _startTimer?.cancel();
      if (_retries != 0 || status != null || failed || loading) {
        _retries = 0;
        status = null;
        failed = false;
        loading = false;
        notifyListeners();
      }
    }
    _subs.add(p.stream.width.listen(started));
    _subs.add(p.stream.audioParams.listen(started));
    _ready = _configure(p, c);
  }

  /// The hardware decoding and user agent settings the current player was
  /// made with. Changed in the settings, they apply from the next channel
  /// on, with a new player (see [play]).
  String _madeWith = '';
  static String _settingsKey() =>
      '${AppState.I.settings.hwdec}|${AppState.I.settings.userAgent}';

  /// A new player for changed settings: the new one is made first (the
  /// screens re-attach and the Video widget takes its controller), the old
  /// one is stopped at once and freed a moment later.
  void _rebuild() {
    final old = player;
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _retryTimer?.cancel();
    _startTimer?.cancel();
    Diag.log('[$tag] player settings changed (hwdec=${AppState.I.settings.hwdec}): new player');
    _create();
    notifyListeners();
    old.stop().catchError((_) {}).whenComplete(() {
      Timer(const Duration(seconds: 2), () => old.dispose().catchError((_) {}));
    });
  }

  Channel? channel;
  bool playing = false;
  String? status;
  bool failed = false;
  /// Opening (or quietly retrying) a channel that hasn't started yet: the UI
  /// shows only a calm spinner. [status] is set only when it finally fails.
  bool loading = false;
  int _retries = 0;
  Timer? _retryTimer;
  Timer? _startTimer;
  bool _disposed = false;

  bool get _mayPlay => !_disposed && !_background;

  /// Before the first channel: the video output exists, its surface has its
  /// final size (see VideoSurface), then the live-stream settings.
  Future<void> _configure(Player p, VideoController c) async {
    try {
      await c.platform.future.timeout(const Duration(seconds: 5));
    } catch (_) {
      // No video output in time: open anyway (sound, and a later picture).
    }
    await VideoSurface.presize(p, c);
    await tuneForLive(p);
    final v = _volume;
    if (v != null) await p.setVolume(v);
  }

  /// Volume 0-100 for this player and the ones made after it.
  void setVolume(double v) {
    _volume = v;
    player.setVolume(v);
  }

  /// Counts [play] calls: when zapping fast, an older call that is still
  /// waiting must not overtake the newest one.
  int _playSeq = 0;

  Future<void> play(Channel c) async {
    channel = c; // remembered, so it starts again on return
    final seq = ++_playSeq;
    if (_madeWith != _settingsKey() && _mayPlay) _rebuild();
    final gen = generation;
    await _ready;
    if (seq != _playSeq || !_mayPlay || gen != generation) return;
    Diag.log('[$tag] open channel #${c.number} "${c.name}"');
    AppState.I.addRecent(c);
    _retryTimer?.cancel();
    _retries = 0;
    status = null;
    failed = false;
    loading = true;
    notifyListeners();
    await player.open(Media(AppState.I.streamUrlFor(c)));
    // A newer channel was picked while this one opened: it owns the player.
    if (seq != _playSeq) return;
    if (!_mayPlay || gen != generation) {
      // The app went to the background while the channel was opening.
      Diag.log('[$tag] left the app while opening: not playing');
      if (!_disposed) player.stop().catchError((_) {});
      return;
    }
    _watchStart();
  }

  /// Some providers answer the first request for a channel that isn't
  /// running yet with a short HLS playlist mpv refuses to play, while mpv
  /// still reports "playing". Reopen if nothing has started after 10 s.
  void _watchStart() {
    _startTimer?.cancel();
    _startTimer = Timer(startTimeout, () {
      if (_mayPlay && channel != null && !streamStarted(player)) {
        Diag.log('[$tag] nothing started after ${startTimeout.inSeconds} s: reopening');
        _scheduleRetry('No picture or sound');
      }
    });
  }

  void retry() {
    final c = channel;
    if (c != null) play(c);
  }

  void _onError(String e) {
    if (!_mayPlay) return;
    // mpv reports harmless errors while a stream plays fine; only a stream
    // that never started (no picture size, no sound format) needs a retry.
    if (streamStarted(player)) return;
    if (_retryTimer?.isActive ?? false) return; // one retry per burst
    _scheduleRetry(e);
  }

  void _scheduleRetry(String reason) {
    if (!_mayPlay || channel == null) return;
    if (_retries >= 5) {
      failed = true;
      loading = false;
      status = tr('This channel isn\'t responding right now. Try again in a moment, or pick another channel.');
      notifyListeners();
      return;
    }
    _retries++;
    Diag.log('[$tag] retry $_retries after: $reason');
    notifyListeners();
    _retryTimer?.cancel();
    final gen = generation;
    _retryTimer = Timer(Duration(seconds: 2 * _retries), () {
      final c = channel;
      if (_mayPlay && gen == generation && c != null) {
        player.open(Media(AppState.I.streamUrlFor(c)));
        _watchStart();
      }
    });
  }

  /// Leaving the app (HOME): stop the stream and everything that could start
  /// it again (watchdog, retries, error handling, a channel still opening),
  /// so nothing keeps playing or downloading while another app (HBO Max,
  /// TV 2 Play ...) is in front. On return the channel starts again.
  /// Android only: on Windows the player keeps playing when minimised.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!Platform.isAndroid) return;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      if (_background || _disposed) return;
      _background = true;
      _retryTimer?.cancel();
      _startTimer?.cancel();
      // Stopping ends the download and frees mpv's decoder and buffers.
      // (Disposing the whole player here left a black picture on return.)
      Diag.log('[$tag] app in background: stopping the player');
      player.stop();
    } else if (state == AppLifecycleState.resumed && _background) {
      _background = false;
      retry();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _disposed = true;
    _retryTimer?.cancel();
    _startTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    player.dispose();
    super.dispose();
  }
}

/// Android / Google TV: let the hardware decoder draw straight onto the
/// screen (mediacodec_embed) instead of copying every frame through the GPU.
/// That copy is what makes 1080p/4K live TV stutter on TV boxes.
VideoControllerConfiguration videoConfig() {
  final hw = AppState.I.settings.hwdec;
  if (Platform.isAndroid && hw) {
    return const VideoControllerConfiguration(
      vo: 'mediacodec_embed',
      hwdec: 'mediacodec',
    );
  }
  return VideoControllerConfiguration(enableHardwareAcceleration: hw);
}

/// A Player whose mpv messages reach [attachPlayerLog] when logging is on.
Player newPlayer() => Player(
    configuration: PlayerConfiguration(
        logLevel: Diag.enabled ? MPVLogLevel.info : MPVLogLevel.error));

/// Writes what [p] does to the local player log (see [Diag]).
void attachPlayerLog(Player p, VideoController c, List<StreamSubscription<dynamic>> subs, String tag) {
  if (!Diag.enabled) return;
  final sw = Stopwatch()..start();
  String t() => '[$tag ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(2)}s]';
  Diag.log('${t()} create player (${Platform.operatingSystem} ${Platform.operatingSystemVersion}, '
      'hwdec=${AppState.I.settings.hwdec}, format=${AppState.I.settings.streamFormat})');
  c.platform.future.then((_) => Diag.log('${t()} video output ready'),
      onError: (e) => Diag.log('${t()} video output FAILED: $e'));
  c.id.addListener(() => Diag.log('${t()} texture id ${c.id.value}'));
  c.rect.addListener(() => Diag.log('${t()} texture size ${c.rect.value?.width}x${c.rect.value?.height}'));
  c.waitUntilFirstFrameRendered.then((_) => Diag.log('${t()} FIRST FRAME rendered'), onError: (_) {});
  subs.add(p.stream.playing.listen((v) => Diag.log('${t()} playing=$v')));
  subs.add(p.stream.buffering.listen((v) => Diag.log('${t()} buffering=$v')));
  subs.add(p.stream.videoParams.listen((v) =>
      Diag.log('${t()} video ${v.w}x${v.h} ${v.pixelformat} ${v.hwPixelformat ?? ''}')));
  subs.add(p.stream.audioParams.listen((v) =>
      Diag.log('${t()} audio ${v.format} ${v.sampleRate}Hz ${v.channelCount}ch')));
  subs.add(p.stream.tracks.listen((v) =>
      Diag.log('${t()} tracks video=${v.video.length} audio=${v.audio.length}')));
  subs.add(p.stream.error.listen((e) => Diag.log('${t()} ERROR $e')));
  subs.add(p.stream.log.listen((l) {
    final pre = l.prefix;
    if (l.level == 'error' || l.level == 'warn' ||
        pre.startsWith('vo') || pre.startsWith('vd') || pre == 'cplayer') {
      Diag.log('${t()} mpv ${l.level} $pre: ${l.text.trim()}');
    }
  }));
}

/// True once the stream really runs: a picture size or a sound format is
/// known. mpv's own "playing" flag turns on even when opening failed.
bool streamStarted(Player p) =>
    (p.state.width ?? 0) > 0 || (p.state.audioParams.sampleRate ?? 0) > 0;

/// mpv settings for smooth, long-running live streams.
Future<void> tuneForLive(Player player) async {
  final platform = player.platform;
  if (platform is! NativePlayer) return;
  final props = <String, String>{
    // reconnect dropped HTTP streams inside ffmpeg first
    'stream-lavf-o': 'reconnect=1,reconnect_streamed=1,reconnect_delay_max=5',
    // a few seconds of buffer smooths out network hiccups
    'cache': 'yes',
    'cache-on-disk': 'no', // memory only (logged "Failed to create file cache")
    'cache-secs': '8',
    'demuxer-readahead-secs': '8',
    'demuxer-max-bytes': '64MiB',
    'demuxer-max-back-bytes': '8MiB',
    // drop late frames instead of slowing down; keep audio steady
    'framedrop': 'vo',
    'audio-buffer': '0.5',
    // decode audio ourselves (no passthrough): passthrough to soundbars /
    // eARC is a common cause of audio going silent after a while
    'audio-spdif': '',
    // live streams: never stop at "end of file" on a short read
    'keep-open': 'no',
  };
  final ua = AppState.I.settings.userAgent;
  if (ua.isNotEmpty) props['user-agent'] = ua;
  for (final e in props.entries) {
    try {
      await platform.setProperty(e.key, e.value);
    } catch (_) {}
  }
}


/// FHD / 25 FPS / STEREO from mpv's own status events. (Reading mpv
/// properties directly blocks the UI thread while a stream connects.)
List<String> qualityBadges(Player player) {
  final st = player.state;
  final h = st.videoParams.h ?? 0;
  final fps = st.track.video.fps ?? 0;
  final ch = st.audioParams.channelCount ?? 0;
  return <String>[
    if (h >= 2000) 'UHD' else if (h >= 1000) 'FHD' else if (h >= 700) 'HD' else if (h > 0) 'SD',
    if (fps > 0) '${fps.round()} FPS',
    if (ch == 1) 'MONO' else if (ch == 2) 'STEREO' else if (ch == 6) '5.1' else if (ch == 8) '7.1' else if (ch > 2) '$ch CH',
  ];
}
