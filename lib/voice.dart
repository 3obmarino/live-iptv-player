import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'boot_channel.dart';
import 'epg.dart';
import 'l10n.dart';
import 'models.dart';

/// Voice search with the device's own speech recognizer (Android phones and
/// Google TV). Nothing is recorded by the app itself.
class Voice {
  static const _ch = MethodChannel('livetv/boot');
  static bool _handler = false;

  /// What has been heard so far while listening (live text).
  static final partial = ValueNotifier<String>('');

  /// ready | speaking | processing | '' (idle)
  static final state = ValueNotifier<String>('');

  static void _ensureHandler() {
    if (_handler) return;
    _handler = true;
    // Shared with the updater's "installFailed": see BootChannel.
    BootChannel.on('voicePartial', (call) async {
      partial.value = '${call.arguments ?? ''}';
      return null;
    });
    BootChannel.on('voiceState', (call) async {
      state.value = '${call.arguments ?? ''}';
      return null;
    });
  }

  static Future<bool> available() async => Platform.isAndroid;

  /// Listens with the device's speech recognizer inside the app (asks for
  /// the microphone the first time). Returns the text, or a message in
  /// [VoiceResult.error] that can be shown to the user.
  static Future<VoiceResult> listenFull() async {
    if (!Platform.isAndroid) return const VoiceResult(null, 'unavailable');
    _ensureHandler();
    partial.value = '';
    state.value = 'starting';
    try {
      final m = await _ch.invokeMapMethod<String, Object?>('listen', {
        'language': L10n.isDanish ? 'da-DK' : null,
      });
      final text = (m?['text'] as String?)?.trim();
      final err = m?['error'] as String?;
      if (text != null && text.isNotEmpty) return VoiceResult(text, null);
      return VoiceResult(null, err ?? 'e7');
    } catch (_) {
      return const VoiceResult(null, 'unavailable');
    } finally {
      state.value = '';
    }
  }

  /// Same as [listenFull] but just the text (phone search field).
  static Future<String?> listen() async => (await listenFull()).text;

  static Future<void> stop() => _ch.invokeMethod<void>('stopListening').catchError((_) {});
  static Future<void> cancel() => _ch.invokeMethod<void>('cancelListening').catchError((_) {});

  /// Text entry in the Android input dialog (TV keyboard).
  static Future<String?> type(String label, String text, {String? hint}) async {
    try {
      return await _ch.invokeMethod<String>(
          'editText', {'label': label, 'text': text, 'kind': 'search', 'hint': hint ?? ''});
    } catch (_) {
      return null;
    }
  }

  /// A friendly message for an error code from [listenFull].
  static String message(String code) => switch (code) {
        'permission' || 'e9' => tr('LiveTV Player may not use the microphone. Allow it in Settings > Apps > LiveTV Player > Permissions.'),
        'unavailable' => tr('Voice search is not available on this device. Type instead.'),
        'e2' || 'e1' => tr('No internet connection for voice search.'),
        'cancelled' => '',
        _ => tr('Didn\'t catch that. Press the mic and try again.'),
      };
}

class VoiceResult {
  const VoiceResult(this.text, this.error);
  final String? text;
  final String? error;
}

/// Channel names often differ a bit from what is spoken ("dr 1" vs "DR1",
/// "tv2" vs "TV 2"): compare without spaces and punctuation.
String searchKey(String s) =>
    s.toLowerCase().replaceAll(RegExp(r'[\s\-_.:|/\\()\[\]]+'), '');

bool matchesSearch(String name, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  final n = name.toLowerCase();
  if (n.contains(q)) return true;
  // every spoken word must appear (in any order), or the squashed form
  final words = q.split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
  if (words.every((w) => n.contains(w))) return true;
  return searchKey(name).contains(searchKey(query));
}

/// Search result list: channels whose name matches first, then channels with
/// a programme (now or later in the TV guide) whose title matches, soonest
/// first. So "kessler" finds the channel showing a programme of that name.
List<Channel> searchChannels(List<Channel> channels, EpgData epg, String query) {
  final q = query.trim();
  if (q.isEmpty) return const <Channel>[];
  final now = DateTime.now().millisecondsSinceEpoch;
  final byName = <Channel>[];
  final byProg = <(Channel, int)>[];
  for (final c in channels) {
    if (matchesSearch(c.name, q)) {
      byName.add(c);
      continue;
    }
    for (final p in epg.forChannel(c)) {
      if (p.stop <= now) continue;
      if (matchesSearch(p.title, q)) {
        byProg.add((c, p.start));
        break;
      }
    }
  }
  byProg.sort((a, b) => a.$2.compareTo(b.$2));
  return [...byName, for (final e in byProg) e.$1];
}
