import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/painting.dart';
import 'package:http/http.dart' as http;

import 'storage.dart';

/// Channel logos cached on disk, so they are downloaded once instead of on
/// every app start. All sizes share one decoded image in memory.
class LogoCache {
  LogoCache._();

  /// Every logo is decoded at this width, whatever size it is shown at, so
  /// the guide, info panel and tiles reuse the same in-memory image.
  static const decodeWidth = 220;

  static Directory? _dir;
  static final Map<String, File> _ready = {}; // url -> file on disk
  static final Map<String, Future<File?>> _loading = {};
  static final Set<String> _failed = {};
  static int _active = 0;
  static final List<MapEntry<String, Completer<void>>> _queue = [];

  /// File names in the logos folder, read once at start-up (in an isolate)
  /// and kept up to date by downloads and [prune], so [cached] never touches
  /// the disk while a screen is being built.
  static final Set<String> _onDisk = {};
  static Future<void>? _indexing;
  static final Map<String, String> _names = {}; // url -> file name (sha1)

  /// One connection pool for all logo downloads (keeps TCP/TLS alive).
  static final http.Client _client = http.Client();

  static Directory get _folder =>
      _dir ??= Directory('${Store.dir.path}${Platform.pathSeparator}logos');

  static String _nameFor(String url) =>
      _names[url] ??= sha1.convert(utf8.encode(url)).toString();

  static File _fileFor(String url) =>
      File('${_folder.path}${Platform.pathSeparator}${_nameFor(url)}');

  /// Reads the names of the logos already on disk, off the UI thread.
  /// Called once at start-up; later calls return the same work.
  static Future<void> init() => _indexing ??= () async {
        try {
          final path = _folder.path; // read here: statics are not set in the isolate
          final names = await Isolate.run(() => _listNames(path));
          _onDisk.addAll(names);
        } catch (_) {}
      }();

  /// The image for [url] if it is already on disk (no waiting), else null.
  /// Only looks in memory: the on-disk index is read by [init].
  static ImageProvider? cached(String url) {
    var f = _ready[url];
    if (f == null && _onDisk.contains(_nameFor(url))) {
      _ready[url] = f = _fileFor(url);
    }
    return f == null ? null : provider(f);
  }

  static ImageProvider provider(File f) =>
      ResizeImage(FileImage(f), width: decodeWidth, allowUpscaling: false);

  static bool failed(String url) => _failed.contains(url);

  /// Download [url] to disk (a few downloads at a time). Logos on screen
  /// ([visible]) always go before the background prefetch of the whole list.
  static Future<File?> fetch(String url, {bool visible = true}) {
    final done = _ready[url];
    if (done != null) return Future.value(done);
    if (_failed.contains(url)) return Future.value(null);
    if (visible) _wanted.add(url);
    return _loading[url] ??= _download(url, visible ? null : _prefetchGen)
        .whenComplete(() => _loading.remove(url));
  }

  static const _maxParallel = 8;

  /// Set while the app is in the background: no new downloads start (the
  /// queue continues when the app comes back).
  static bool _paused = false;
  static bool get paused => _paused;
  static set paused(bool v) {
    _paused = v;
    if (!v) {
      while (_active < _maxParallel && _queue.isNotEmpty) {
        _active++;
        _release(handOver: true);
      }
      // The rest of the list waited while the app was in the background.
      final waiting = _prefetchWaiting;
      _prefetchWaiting = null;
      if (waiting != null) _fetchAll(waiting);
    }
  }

  /// The most logos kept on disk (about 15-40 MB); older ones are removed at
  /// start-up.
  static const _maxFiles = 1500;

  /// Removes the oldest logo files above [_maxFiles] (lists with tens of
  /// thousands of channels would otherwise fill the storage of small TV
  /// boxes). The listing, sorting and deleting run in an isolate.
  static Future<void> prune() async {
    try {
      await init();
      final path = _folder.path; // read here: statics are not set in the isolate
      final deleted = await Isolate.run(() => _pruneFolder(path, _maxFiles));
      if (deleted.isEmpty) return;
      _onDisk.removeAll(deleted);
      final gone = deleted.toSet();
      _ready.removeWhere((_, f) => gone.contains(f.uri.pathSegments.last));
    } catch (_) {}
  }

  static final Set<String> _wanted = {}; // urls shown on screen

  static Future<void> _acquire(String url) async {
    if (_active < _maxParallel && !_paused) {
      _active++;
      return;
    }
    final c = Completer<void>();
    _queue.add(MapEntry(url, c));
    await c.future; // the slot is handed over by _release
  }

  static void _release({bool handOver = false}) {
    if (_queue.isEmpty || (_paused && !handOver)) {
      _active--;
      return;
    }
    // On-screen logos first, then the rest in list order. (Checking at
    // release time matters: after a channel refresh the whole list is
    // queued before the screen asks for its logos.)
    var i = _queue.indexWhere((e) => _wanted.contains(e.key));
    if (i < 0) i = 0;
    _queue.removeAt(i).value.complete();
  }

  /// [prefetchGen]: set for background prefetches. Such a download is
  /// dropped (not failed) if a newer list replaced its list (another
  /// profile) before its turn came, unless the logo is on screen by then.
  static Future<File?> _download(String url, int? prefetchGen) async {
    final f = _fileFor(url);
    if (await f.exists()) {
      _onDisk.add(_nameFor(url));
      return _ready[url] = f;
    }
    await _acquire(url);
    if (prefetchGen != null && prefetchGen != _prefetchGen && !_wanted.contains(url)) {
      _release();
      return null;
    }
    try {
      final r = await _client.get(Uri.parse(url)).timeout(const Duration(seconds: 15));
      if (r.statusCode != 200 || r.bodyBytes.isEmpty) throw 'HTTP ${r.statusCode}';
      await _folder.create(recursive: true);
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsBytes(r.bodyBytes, flush: true);
      await tmp.rename(f.path);
      _onDisk.add(_nameFor(url));
      return _ready[url] = f;
    } catch (_) {
      _failed.add(url); // retried on next app start
      return null;
    } finally {
      _wanted.remove(url);
      _release();
    }
  }

  static Timer? _prefetchLater;

  /// The rest of the list, kept while the app is in the background when the
  /// delayed prefetch was due; fetched when the app comes back.
  static List<String>? _prefetchWaiting;

  /// Bumped by every [prefetch]: queued downloads of an older list are
  /// dropped (see [_download]).
  static int _prefetchGen = 0;

  /// Download logos in the background, so scrolling the guide rarely waits
  /// for the network. [first] (favourites and recently watched) start at
  /// once; the rest of the list waits [_prefetchDelay], so the first channel
  /// gets the network and CPU to itself at start-up. Logos that come on
  /// screen are always fetched at once (see [fetch]).
  static void prefetch(Iterable<String> urls, {Iterable<String> first = const []}) {
    // A new list (e.g. another profile) replaces the old one: its delayed
    // part, its waiting part and its queued downloads go.
    _prefetchLater?.cancel();
    _prefetchLater = null;
    _prefetchWaiting = null;
    _prefetchGen++;
    final now = first.where((u) => u.isNotEmpty).toSet();
    for (final u in now) {
      fetch(u, visible: false);
    }
    // Only the start of a very long list: the rest loads when it's shown.
    final rest = urls.where((u) => u.isNotEmpty && !now.contains(u)).toSet().take(1500).toList();
    if (rest.isEmpty) return;
    _prefetchLater = Timer(_prefetchDelay, () {
      _prefetchLater = null;
      if (_paused) {
        // In the background: nothing is queued now; it starts on return.
        _prefetchWaiting = rest;
        return;
      }
      _fetchAll(rest);
    });
  }

  static void _fetchAll(List<String> urls) {
    for (final u in urls) {
      fetch(u, visible: false);
    }
  }

  static const _prefetchDelay = Duration(seconds: 12);
}

// ------------------------------------------------- isolate work (no UI)

/// Names of the files in [path] (empty if the folder does not exist yet).
List<String> _listNames(String path) {
  final d = Directory(path);
  if (!d.existsSync()) return const [];
  return [
    for (final e in d.listSync())
      if (e is File && !e.path.endsWith('.tmp')) e.uri.pathSegments.last
  ];
}

/// Deletes the oldest files above [max] in [path]; returns their names.
List<String> _pruneFolder(String path, int max) {
  final d = Directory(path);
  if (!d.existsSync()) return const [];
  final files = d.listSync().whereType<File>().toList();
  if (files.length <= max) return const [];
  // Read each file's time once (not inside the sort comparator).
  final withTime = <MapEntry<File, DateTime>>[];
  for (final f in files) {
    try {
      withTime.add(MapEntry(f, f.statSync().modified));
    } catch (_) {}
  }
  withTime.sort((a, b) => b.value.compareTo(a.value));
  final deleted = <String>[];
  for (final e in withTime.skip(max)) {
    try {
      e.key.deleteSync();
      deleted.add(e.key.uri.pathSegments.last);
    } catch (_) {}
  }
  return deleted;
}
