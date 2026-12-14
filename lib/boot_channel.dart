import 'package:flutter/services.dart';

/// Calls from Android's MainActivity on the 'livetv/boot' channel. A channel
/// has only one handler, so every part of the app registers its methods here
/// instead of replacing each other's handler.
class BootChannel {
  BootChannel._();

  static const channel = MethodChannel('livetv/boot');
  static final Map<String, Future<Object?> Function(MethodCall call)> _handlers = {};
  static bool _installed = false;

  /// Handles [method] (sent by MainActivity) with [handler].
  static void on(String method, Future<Object?> Function(MethodCall call) handler) {
    _handlers[method] = handler;
    if (_installed) return;
    _installed = true;
    channel.setMethodCallHandler((call) async {
      final h = _handlers[call.method];
      if (h == null) throw MissingPluginException('No handler for ${call.method}');
      return h(call);
    });
  }
}
