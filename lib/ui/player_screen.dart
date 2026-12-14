import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:window_manager/window_manager.dart';

import '../app_state.dart';
import '../player_core.dart' show PlayerCore, qualityBadges;
import '../models.dart' show Channel;
import 'common.dart';
import '../l10n.dart';

/// Full-window live player (libmpv via media_kit) with our own large
/// control overlay. Same overlay on Windows (mouse) and Android (touch).
///
/// Keys: ↑/↓ or PgUp/PgDn = channel, ←/→ = volume, Space = pause,
/// F = fullscreen, M = mute, L = channel list, I = show controls, Esc = back.
class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key, required this.playlist, required this.index});
  final List<Channel> playlist;
  final int index;
  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  /// Playback (open, retries, watchdog, background stop on Android, new
  /// player on changed settings) is the same engine the TV app uses.
  late final PlayerCore _core;
  Player get _player => _core.player;
  late int _index;
  final List<StreamSubscription<dynamic>> _subs = [];
  int _attachedGen = -1;
  final _focus = FocusNode();

  bool _fullscreen = false;
  bool _controls = true;
  bool _overBars = false;
  Timer? _hideTimer;
  Timer? _clock;
  bool _showList = false;
  ScrollController? _listCtrl;

  String? get _status => _core.status; // only set when the channel finally failed
  bool get _failed => _core.failed;
  bool get _loading => _core.loading; // calm spinner until picture or sound arrives
  bool get _playing => _core.playing;

  double _volume = 100;
  double _volumeBeforeMute = 100;
  List<AudioTrack> _audioTracks = const [];
  AudioTrack? _audioTrack;

  static bool get _desktop => Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  Channel get _channel => widget.playlist[_index];

  @override
  void initState() {
    super.initState();
    _index = (widget.index < 0 || widget.index >= widget.playlist.length) ? 0 : widget.index;
    _volume = AppState.I.settings.volume;
    _core = PlayerCore(tag: 'p', startTimeout: const Duration(seconds: 8), volume: _volume);
    _core.addListener(_onCore);
    _attach();
    if (!_desktop) {
      SystemChrome.setPreferredOrientations(
          [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    // Keeps the programme progress bar moving.
    _clock = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted && _controls) setState(() {});
    });
    _open();
  }

  void _onCore() {
    // A new player (changed settings): follow its streams.
    if (_attachedGen != _core.generation) _attach();
    if (mounted) setState(() {});
  }

  /// Quality tags, volume and audio tracks follow the current player.
  void _attach() {
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _attachedGen = _core.generation;
    final st = _player.stream;
    // Quality tags (FHD / STEREO) appear once the stream reports them.
    _subs.add(st.videoParams.listen((_) { if (mounted) setState(() {}); }));
    _subs.add(st.audioParams.listen((_) { if (mounted) setState(() {}); }));
    _subs.add(st.volume.listen((v) {
      if (mounted) setState(() => _volume = v);
    }));
    _subs.add(st.tracks.listen((t) {
      if (!mounted) return;
      setState(() {
        _audioTracks =
            t.audio.where((a) => a.id != 'auto' && a.id != 'no').toList();
      });
    }));
    _subs.add(st.track.listen((t) {
      if (mounted) setState(() => _audioTrack = t.audio);
    }));
  }

  void _open() {
    setState(() => _audioTracks = const []);
    _showControls();
    _core.play(_channel);
  }

  // ---------------------------------------------------------------- actions

  void _zap(int delta) {
    if (widget.playlist.length < 2) return;
    _playIndex((_index + delta) % widget.playlist.length);
  }

  void _playIndex(int i) {
    _index = i;
    _open();
  }

  void _showControls() {
    _hideTimer?.cancel();
    if (!_controls && mounted) setState(() => _controls = true);
    _hideTimer = Timer(const Duration(seconds: 4), _maybeHide);
  }

  void _maybeHide() {
    if (!mounted) return;
    if (_overBars || !_playing || _loading) { // keep the spinner visible
      _hideTimer = Timer(const Duration(seconds: 2), _maybeHide);
      return;
    }
    setState(() => _controls = false);
  }

  void _tapVideo() {
    if (_controls) {
      _hideTimer?.cancel();
      setState(() => _controls = false);
    } else {
      _showControls();
    }
  }

  Future<void> _toggleFullscreen() async {
    if (!_desktop) return;
    _fullscreen = !_fullscreen;
    await windowManager.setFullScreen(_fullscreen);
    if (mounted) setState(() {});
  }

  Future<void> _exitOrBack() async {
    if (_fullscreen) {
      await _toggleFullscreen();
    } else if (mounted) {
      Navigator.of(context).maybePop();
    }
  }

  Timer? _saveTimer;

  void _setVolume(double v, {bool persist = false}) {
    final nv = v.clamp(0.0, 100.0).toDouble();
    setState(() => _volume = nv);
    _core.setVolume(nv);
    if (persist && nv > 0) {
      AppState.I.settings.volume = nv;
      _saveTimer?.cancel();
      _saveTimer = Timer(const Duration(milliseconds: 800), AppState.I.save);
    }
  }

  void _volumeStep(double d) {
    _setVolume(_volume + d, persist: true);
    _showControls();
  }

  void _toggleMute() {
    if (_volume > 0) {
      _volumeBeforeMute = _volume;
      _setVolume(0);
    } else {
      _setVolume(_volumeBeforeMute <= 0 ? 50 : _volumeBeforeMute);
    }
    _showControls();
  }

  void _toggleList() {
    setState(() {
      _showList = !_showList;
      _listCtrl?.dispose();
      _listCtrl = _showList
          ? ScrollController(
              initialScrollOffset:
                  ((_index - 4) * 60.0).clamp(0.0, double.infinity).toDouble())
          : null;
    });
  }

  @override
  void dispose() {
    if (_saveTimer?.isActive ?? false) {
      _saveTimer!.cancel();
      AppState.I.save();
    }
    for (final s in _subs) {
      s.cancel();
    }
    _hideTimer?.cancel();
    _clock?.cancel();
    _listCtrl?.dispose();
    if (_fullscreen && _desktop) windowManager.setFullScreen(false);
    if (!_desktop) {
      SystemChrome.setPreferredOrientations(const []);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    _core.removeListener(_onCore);
    _core.dispose();
    _focus.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    final shortcuts = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.space): () {
        _player.playOrPause();
        _showControls();
      },
      const SingleActivator(LogicalKeyboardKey.keyF): _toggleFullscreen,
      const SingleActivator(LogicalKeyboardKey.escape): _exitOrBack,
      const SingleActivator(LogicalKeyboardKey.arrowUp): () => _zap(-1),
      const SingleActivator(LogicalKeyboardKey.arrowDown): () => _zap(1),
      const SingleActivator(LogicalKeyboardKey.pageUp): () => _zap(-1),
      const SingleActivator(LogicalKeyboardKey.pageDown): () => _zap(1),
      const SingleActivator(LogicalKeyboardKey.arrowRight): () => _volumeStep(10),
      const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _volumeStep(-10),
      const SingleActivator(LogicalKeyboardKey.keyM): _toggleMute,
      const SingleActivator(LogicalKeyboardKey.keyL): _toggleList,
      const SingleActivator(LogicalKeyboardKey.keyI): _showControls,
    };

    return Scaffold(
      backgroundColor: Colors.black,
      body: CallbackShortcuts(
        bindings: shortcuts,
        child: Focus(
          focusNode: _focus,
          autofocus: true,
          child: Row(
            children: [
              Expanded(
                child: MouseRegion(
                  cursor: _controls ? SystemMouseCursors.basic : SystemMouseCursors.none,
                  onHover: (_) => _showControls(),
                  // mouse wheel over the video = volume, like VLC
                  child: Listener(
                   onPointerSignal: (e) {
                    if (e is PointerScrollEvent && e.scrollDelta.dy != 0) {
                      GestureBinding.instance.pointerSignalResolver.register(e, (_) {
                        _volumeStep(e.scrollDelta.dy < 0 ? 5 : -5);
                      });
                    }
                   },
                   child: Stack(
                    fit: StackFit.expand,
                    children: [
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _tapVideo,
                        onDoubleTap: _desktop ? _toggleFullscreen : null,
                        onHorizontalDragEnd: (d) {
                          final v = d.primaryVelocity ?? 0;
                          if (v.abs() > 300) _zap(v < 0 ? 1 : -1);
                        },
                        child: Video(
                            key: ValueKey(_core.generation),
                            controller: _core.controller,
                            controls: NoVideoControls),
                      ),
                      IgnorePointer(
                        ignoring: !_controls,
                        child: AnimatedOpacity(
                          opacity: _controls ? 1 : 0,
                          duration: const Duration(milliseconds: 200),
                          child: _overlay(context),
                        ),
                      ),
                      if (_failed) Center(child: _statusCard()),
                    ],
                   ),
                  ),
                ),
              ),
              if (_showList) SizedBox(width: 320, child: _channelList()),
            ],
          ),
        ),
      ),
    );
  }

  Widget _bars({required Widget child}) => MouseRegion(
        onEnter: (_) => _overBars = true,
        onExit: (_) => _overBars = false,
        child: child,
      );

  Widget _overlay(BuildContext context) {
    final fav = AppState.I.isFavorite(_channel);
    final now = DateTime.now().millisecondsSinceEpoch;
    final cur = currentProgramme(_channel, now);
    final compact = MediaQuery.sizeOf(context).width < 700;

    return Stack(
      fit: StackFit.expand,
      children: [
        // Scrims so white controls stay readable on bright video.
        const Align(
          alignment: Alignment.topCenter,
          child: IgnorePointer(
            child: SizedBox(
              height: 120,
              width: double.infinity,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0x99000000), Color(0x00000000)],
                  ),
                ),
              ),
            ),
          ),
        ),
        const Align(
          alignment: Alignment.bottomCenter,
          child: IgnorePointer(
            child: SizedBox(
              height: 240,
              width: double.infinity,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [Color(0xCC000000), Color(0x00000000)],
                  ),
                ),
              ),
            ),
          ),
        ),

        // ---- top bar
        Align(
          alignment: Alignment.topCenter,
          child: _bars(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: Row(children: [
                _iconBtn(Icons.close_rounded, tr('Back (Esc)'), _exitOrBack, size: 28),
                const Spacer(),
                if (_desktop)
                  _iconBtn(
                      _fullscreen ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
                      tr('Fullscreen (F)'),
                      _toggleFullscreen),
                _iconBtn(
                  fav ? Icons.star_rounded : Icons.star_outline_rounded,
                  fav ? tr('Remove from favourites') : tr('Add to favourites'),
                  () => setState(() => AppState.I.toggleFavorite(_channel)),
                  color: fav ? kAccent : Colors.white,
                ),
                _iconBtn(Icons.format_list_bulleted_rounded, tr('Channel list (L)'), _toggleList),
              ]),
            ),
          ),
        ),

        // ---- centre: previous / play-pause / next
        Center(
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            _iconBtn(Icons.skip_previous_rounded, tr('Previous channel (↑)'), () => _zap(-1),
                size: 40),
            const SizedBox(width: 36),
            Tooltip(
              message: _playing ? tr('Pause (Space)') : tr('Play (Space)'),
              child: InkResponse(
                onTap: () {
                  _player.playOrPause();
                  _showControls();
                },
                radius: 48,
                child: Container(
                  width: 84,
                  height: 84,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.black.withOpacity(0.25),
                    border: Border.all(color: Colors.white, width: 3),
                  ),
                  child: _loading
                      ? const Padding(
                          padding: EdgeInsets.all(22),
                          child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white))
                      : Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                          size: 52, color: Colors.white),
                ),
              ),
            ),
            const SizedBox(width: 36),
            _iconBtn(Icons.skip_next_rounded, tr('Next channel (↓)'), () => _zap(1), size: 40),
          ]),
        ),

        // ---- bottom: channel + programme, progress, volume
        Align(
          alignment: Alignment.bottomCenter,
          child: _bars(
            child: Padding(
              padding: EdgeInsets.fromLTRB(24, 0, 24, compact ? 12 : 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      ChannelLogo(_channel, size: compact ? 44 : 60),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(_channel.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    color: Colors.white,
                                    fontSize: compact ? 18 : 24,
                                    fontWeight: FontWeight.w700)),
                            if (cur != null)
                              Text(cur.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: Colors.white70, fontSize: 15)),
                            if (qualityBadges(_player).isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: Wrap(spacing: 8, children: [
                                  for (final b in qualityBadges(_player))
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                      decoration: BoxDecoration(
                                        color: kAccent.withOpacity(0.18),
                                        borderRadius: BorderRadius.circular(5),
                                        border: Border.all(color: kAccent.withOpacity(0.55)),
                                      ),
                                      child: Text(b,
                                          style: const TextStyle(
                                              color: kAccent, fontSize: 12, fontWeight: FontWeight.w700)),
                                    ),
                                ]),
                              ),
                          ],
                        ),
                      ),
                      if (cur != null)
                        Text('${fmtMs(cur.start)} / ${fmtMs(cur.stop)}',
                            style: const TextStyle(color: Colors.white, fontSize: 14)),
                    ],
                  ),
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: cur?.progressAt(now) ?? 0,
                      minHeight: 4,
                      color: kAccent,
                      backgroundColor: Colors.white24,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(children: [
                    _pill(Row(mainAxisSize: MainAxisSize.min, children: [
                      _iconBtn(
                        _volume <= 0
                            ? Icons.volume_off_rounded
                            : _volume < 50
                                ? Icons.volume_down_rounded
                                : Icons.volume_up_rounded,
                        tr('Mute (M)'),
                        _toggleMute,
                        size: 24,
                      ),
                      SizedBox(
                        width: compact ? 120 : 170,
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 4,
                            activeTrackColor: Colors.white,
                            inactiveTrackColor: Colors.white30,
                            thumbColor: Colors.white,
                            overlayColor: Colors.white24,
                            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 9),
                          ),
                          child: Slider(
                            value: _volume.clamp(0.0, 100.0).toDouble(),
                            max: 100,
                            onChanged: (v) {
                              _setVolume(v);
                              _showControls();
                            },
                            onChangeEnd: (v) => _setVolume(v, persist: true),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 34,
                        child: Text('${_volume.round()}',
                            style: const TextStyle(color: Colors.white, fontSize: 13)),
                      ),
                    ])),
                    if (_audioTracks.length > 1) ...[
                      const SizedBox(width: 12),
                      _audioButton(),
                    ],
                    const Spacer(),
                  ]),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _pill(Widget child) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.black.withOpacity(0.25),
          borderRadius: BorderRadius.circular(32),
          border: Border.all(color: Colors.white, width: 2),
        ),
        child: child,
      );

  Widget _iconBtn(IconData icon, String tip, VoidCallback onTap,
      {double size = 26, Color color = Colors.white}) {
    return IconButton(
      tooltip: tip,
      onPressed: () {
        onTap();
        _showControls();
      },
      iconSize: size,
      color: color,
      icon: Icon(icon),
    );
  }

  Widget _audioButton() {
    String label(AudioTrack a, int i) {
      final parts = [a.title, a.language].whereType<String>().where((x) => x.isNotEmpty);
      return parts.isEmpty ? tr('Audio {n}', {'n': i + 1}) : parts.join(' · ');
    }

    return PopupMenuButton<int>(
      tooltip: tr('Audio track'),
      onOpened: () => _overBars = true,
      // The menu closes either way: let the controls hide again afterwards.
      onCanceled: () => _overBars = false,
      onSelected: (i) {
        _overBars = false;
        _player.setAudioTrack(_audioTracks[i]);
        _showControls();
      },
      itemBuilder: (_) => [
        for (var i = 0; i < _audioTracks.length; i++)
          CheckedPopupMenuItem(
            value: i,
            checked: _audioTrack?.id == _audioTracks[i].id,
            child: Text(label(_audioTracks[i], i)),
          ),
      ],
      child: _pill(Padding(
        padding: EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.audiotrack_rounded, color: Colors.white, size: 22),
          SizedBox(width: 6),
          Text(tr('Audio'), style: TextStyle(color: Colors.white, fontSize: 14)),
        ]),
      )),
    );
  }

  Widget _statusCard() {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
          color: Colors.black.withOpacity(0.8), borderRadius: BorderRadius.circular(14)),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(tr('Could not play this channel'),
              style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 10),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Text(_status ?? '',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 13)),
        ),
        if (_failed) ...[
          const SizedBox(height: 14),
          FilledButton(
            onPressed: _open,
            child: Text(tr('Try again')),
          ),
        ],
      ]),
    );
  }

  Widget _channelList() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return Material(
      color: const Color(0xFF141417),
      child: ListView.builder(
        controller: _listCtrl,
        itemExtent: 60,
        itemCount: widget.playlist.length,
        itemBuilder: (_, i) {
          final c = widget.playlist[i];
          final sel = i == _index;
          return ListTile(
            selected: sel,
            selectedTileColor: kAccent.withOpacity(0.22),
            leading: ChannelLogo(c, size: 32),
            title: Text(c.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 13.5,
                    fontWeight: sel ? FontWeight.w700 : FontWeight.w500)),
            subtitle: Text(currentProgramme(c, now)?.title ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white54, fontSize: 12)),
            onTap: () {
              _playIndex(i);
              _focus.requestFocus();
            },
          );
        },
      ),
    );
  }
}

