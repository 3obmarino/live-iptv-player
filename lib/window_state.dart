import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import 'diag.dart';
import 'storage.dart';

/// Windows: remembers where the window was (which screen, size, maximized)
/// and opens there again next time.
class WindowState with WindowListener {
  WindowState._();
  static final I = WindowState._();
  static const _file = 'window.json';
  Timer? _save;

  /// Call once at start-up, after windowManager.ensureInitialized().
  Future<void> restore() async {
    if (!Platform.isWindows) return;
    windowManager.addListener(this);
    try {
      final j = await Store.readJson(_file);
      if (j is! Map) return;
      final r = Rect.fromLTWH(
        (j['x'] as num).toDouble(),
        (j['y'] as num).toDouble(),
        (j['w'] as num).toDouble(),
        (j['h'] as num).toDouble(),
      );
      if (r.width < 200 || r.height < 150) return;
      // Only if that spot is still on a screen (a monitor may be gone).
      final displays = await screenRetriever.getAllDisplays();
      final onScreen = displays.any((d) {
        final pos = d.visiblePosition ?? Offset.zero;
        final size = d.visibleSize ?? d.size;
        final area = pos & size;
        final hit = area.intersect(r);
        return hit.width >= 120 && hit.height >= 80;
      });
      if (!onScreen) {
        Diag.log('[window] saved position is off-screen, using default');
        return;
      }
      await windowManager.setBounds(r);
      if (j['max'] == true) await windowManager.maximize();
    } catch (e) {
      Diag.log('[window] restore failed: $e');
    }
  }

  void _later() {
    _save?.cancel();
    _save = Timer(const Duration(milliseconds: 600), _write);
  }

  Future<void> _write() async {
    try {
      if (await windowManager.isFullScreen() || await windowManager.isMinimized()) return;
      final max = await windowManager.isMaximized();
      final prev = await Store.readJson(_file);
      Rect r;
      if (max && prev is Map) {
        // Keep the normal size and spot; just remember it was maximized.
        r = Rect.fromLTWH((prev['x'] as num).toDouble(), (prev['y'] as num).toDouble(),
            (prev['w'] as num).toDouble(), (prev['h'] as num).toDouble());
        // ...unless it was maximized on another screen: then remember that screen.
        final now = await windowManager.getBounds();
        if (!now.overlaps(r)) r = now.deflate(40);
      } else {
        r = await windowManager.getBounds();
      }
      await Store.writeJson(_file, {'x': r.left, 'y': r.top, 'w': r.width, 'h': r.height, 'max': max});
    } catch (_) {}
  }

  @override
  void onWindowMoved() => _later();
  @override
  void onWindowResized() => _later();
  @override
  void onWindowMaximize() => _later();
  @override
  void onWindowUnmaximize() => _later();
  @override
  void onWindowClose() => _write();
}
