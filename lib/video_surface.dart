import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// Android: the video picture is drawn onto one surface of a fixed size.
///
/// Why: media_kit_video (1.3.x) makes its Android video surface 1x1 and only
/// resizes it to the stream's size once the first picture size is known.
/// That resize makes a new surface, and media_kit then re-creates mpv's
/// video output with *synchronous* mpv calls on the main thread
/// (`vo=null`, `wid`, `vo=mediacodec_embed`, `vid=auto`) while the stream is
/// already playing. mpv has to tear down and rebuild the video decoder, and
/// the main thread waits for it: normally about a second, on slow boxes (and
/// the emulator) long enough for "LiveTV Player isn't responding". With a
/// 1x1 surface the first channel also starts with software decoding.
///
/// So the surface gets its final size before the first channel opens
/// ([presize]), and media_kit_video's later resize requests are kept at that
/// size ([AppBinding]). The surface is then never replaced during playback.
/// The Video widget still gets each stream's own size, so the picture keeps
/// its proportions; the decoder scales into the surface.
class VideoSurface {
  VideoSurface._();

  static const width = 1920;
  static const height = 1080;

  static const _channel = 'com.alexmercerind/media_kit_video';
  static const _setSize = 'VideoOutputManager.SetSurfaceSize';
  static const _codec = StandardMethodCodec();

  /// media_kit_video's resize request with our fixed size instead of the
  /// stream's. Anything else passes unchanged (also if the plugin's message
  /// format ever changes: then this simply does nothing).
  static ByteData? _rewrite(String channel, ByteData? message) {
    if (channel != _channel || message == null) return message;
    try {
      final call = _codec.decodeMethodCall(message);
      if (call.method != _setSize || call.arguments is! Map) return message;
      final args = Map<Object?, Object?>.from(call.arguments as Map);
      if (args['width'] == '$width' && args['height'] == '$height') return message;
      args['width'] = '$width';
      args['height'] = '$height';
      return _codec.encodeMethodCall(MethodCall(_setSize, args));
    } catch (_) {
      return message;
    }
  }

  /// Gives [controller]'s surface its final size before anything plays, and
  /// waits (at most 2 s) until media_kit has taken the new surface into use.
  static Future<void> presize(Player player, VideoController controller) async {
    if (!Platform.isAndroid) return;
    try {
      final pc = await controller.platform.future.timeout(const Duration(seconds: 5));
      bool ready() {
        final r = pc.rect.value;
        return r != null && r.width == width && r.height == height;
      }

      if (ready()) return;
      final handle = await player.handle;
      final done = Completer<void>();
      void check() {
        if (ready() && !done.isCompleted) done.complete();
      }

      pc.rect.addListener(check);
      try {
        await const MethodChannel(_channel).invokeMethod<void>(_setSize, {
          'handle': '$handle',
          'width': '$width',
          'height': '$height',
        });
        check();
        await done.future.timeout(const Duration(seconds: 2), onTimeout: () {});
      } finally {
        pc.rect.removeListener(check);
      }
    } catch (_) {
      // No video output, or the plugin works differently: it keeps its own
      // sizing then, as before.
    }
  }
}

/// The app's Flutter binding: as the standard one, but on Android the
/// messages to media_kit_video go through [VideoSurface] (see there).
/// Created first thing in main().
class AppBinding extends WidgetsFlutterBinding {
  @override
  BinaryMessenger createBinaryMessenger() {
    final m = super.createBinaryMessenger();
    return Platform.isAndroid ? _SurfaceSizeMessenger(m) : m;
  }
}

class _SurfaceSizeMessenger extends BinaryMessenger {
  const _SurfaceSizeMessenger(this._inner);
  final BinaryMessenger _inner;

  @override
  Future<ByteData?>? send(String channel, ByteData? message) =>
      _inner.send(channel, VideoSurface._rewrite(channel, message));

  @override
  void setMessageHandler(String channel, MessageHandler? handler) =>
      _inner.setMessageHandler(channel, handler);

  @override
  Future<void> handlePlatformMessage(
    String channel,
    ByteData? data,
    PlatformMessageResponseCallback? callback,
  ) =>
      // ignore: deprecated_member_use
      _inner.handlePlatformMessage(channel, data, callback);
}
