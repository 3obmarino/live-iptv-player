import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'models.dart';
import 'l10n.dart';

class PlaylistResult {
  PlaylistResult(this.categories, this.channels,
      {this.expDate, this.epgUrl = ''});
  final List<Category> categories;
  final List<Channel> channels;
  final DateTime? expDate;
  final String epgUrl;
}

class ApiException implements Exception {
  ApiException(this.message);
  final String message;
  @override
  String toString() => message;
}

String describeError(Object e) {
  if (e is TimeoutException) return tr('The server did not respond in time');
  if (e is SocketException) return tr('Network error: {e}', {'e': e.message});
  if (e is http.ClientException) return tr('Network error: {e}', {'e': e.message});
  if (e is ApiException) return e.message;
  if (e is FormatException) return tr('Invalid data: {e}', {'e': e.message});
  final s = e.toString();
  return s.startsWith('Exception: ') ? s.substring(11) : s;
}

/// "example.com:8080" -> "http://example.com:8080" (no trailing slash/path).
String normalizeServer(String input) {
  var s = input.trim();
  if (s.isEmpty) return s;
  if (!s.contains('://')) s = 'http://$s';
  final u = Uri.tryParse(s);
  if (u == null || u.host.isEmpty) return s;
  return Uri(scheme: u.scheme, host: u.host, port: u.hasPort ? u.port : null)
      .toString();
}

Map<String, String> _headers(String ua) =>
    ua.isEmpty ? <String, String>{} : <String, String>{'User-Agent': ua};

String _str(Object? v) => v == null ? '' : '$v'.trim();

/// Downloads [uri] and returns the body (HTTP 200 only).
Future<Uint8List> _getBytes(http.Client client, Uri uri, Map<String, String> headers,
    {Duration timeout = const Duration(seconds: 60)}) async {
  final r = await client.get(uri, headers: headers).timeout(timeout);
  if (r.statusCode != 200) {
    throw ApiException(tr('The server responded with HTTP {c}', {'c': r.statusCode}));
  }
  return r.bodyBytes;
}

/// Decodes a JSON body; [_invalid] when it is not JSON. Pure Dart, so it
/// can run in an isolate (no translations there: the caller adds the text).
Object? _decodeJson(Uint8List bytes) {
  try {
    return jsonDecode(utf8.decode(bytes, allowMalformed: true));
  } catch (_) {
    return _invalid;
  }
}

const _invalid = #invalidJson;

Future<dynamic> _getJson(http.Client client, Uri uri, Map<String, String> headers) async {
  final v = _decodeJson(await _getBytes(client, uri, headers));
  if (v == _invalid) throw ApiException(tr('The server returned an invalid response'));
  return v;
}

/// Xtream categories + live streams from the raw response bodies, decoded
/// and turned into models in an isolate. Null for a body that is not JSON.
({List<Category>? categories, List<Channel>? channels}) parseXtreamLists(
    Uint8List catsBody, Uint8List streamsBody) {
  final cats = _decodeJson(catsBody);
  final streams = _decodeJson(streamsBody);
  List<Category>? categories;
  if (cats != _invalid) {
    categories = <Category>[];
    if (cats is List) {
      for (final c in cats) {
        if (c is Map) {
          categories.add(Category(_str(c['category_id']), _str(c['category_name'])));
        }
      }
    }
  }
  List<Channel>? channels;
  if (streams != _invalid) {
    channels = <Channel>[];
    if (streams is List) {
      for (final s in streams) {
        if (s is! Map) continue;
        final id = _str(s['stream_id']);
        if (id.isEmpty) continue;
        channels.add(Channel(
          id: id,
          name: _str(s['name']),
          logo: _str(s['stream_icon']),
          epgId: _str(s['epg_channel_id']),
          categoryId: _str(s['category_id']),
          added: int.tryParse(_str(s['added'])) ?? 0,
          number: int.tryParse(_str(s['num'])) ?? 0,
        ));
      }
    }
  }
  return (categories: categories, channels: channels);
}

Future<PlaylistResult> loadXtream(Profile p, String ua) async {
  final h = _headers(ua);
  Uri api([Map<String, String> extra = const {}]) =>
      Uri.parse('${p.server}/player_api.php').replace(queryParameters: {
        'username': p.username,
        'password': p.password,
        ...extra,
      });

  // One client for the three requests, so the connection is reused.
  final client = http.Client();
  try {
    final info = await _getJson(client, api(), h);
    DateTime? exp;
    if (info is Map) {
      final ui = info['user_info'];
      if (ui is Map) {
        if (_str(ui['auth']) == '0') {
          throw ApiException(tr('Login was rejected by the server'));
        }
        final e = int.tryParse(_str(ui['exp_date']));
        if (e != null && e > 0) {
          exp = DateTime.fromMillisecondsSinceEpoch(e * 1000);
        }
      }
    }

    // Categories and streams at the same time; decoding the (often large)
    // stream list happens off the UI thread.
    final bodies = await Future.wait([
      _getBytes(client, api({'action': 'get_live_categories'}), h),
      _getBytes(client, api({'action': 'get_live_streams'}), h),
    ]);
    final catsBody = bodies[0], streamsBody = bodies[1];
    final r = await Isolate.run(() => parseXtreamLists(catsBody, streamsBody));
    final categories = r.categories, channels = r.channels;
    if (categories == null || channels == null) {
      throw ApiException(tr('The server returned an invalid response'));
    }
    if (channels.isEmpty) throw ApiException(tr('No live channels were returned'));
    return PlaylistResult(categories, channels, expDate: exp);
  } finally {
    client.close();
  }
}

Future<PlaylistResult> loadM3u(Profile p, String ua) async {
  final client = http.Client();
  final Uint8List body;
  try {
    body = await _getBytes(client, Uri.parse(p.m3uUrl.trim()), _headers(ua),
        timeout: const Duration(seconds: 120));
  } finally {
    client.close();
  }
  final result =
      await Isolate.run(() => parseM3u(utf8.decode(body, allowMalformed: true)));
  if (result.channels.isEmpty) {
    throw ApiException(tr('No live channels found in the playlist'));
  }
  return result;
}

/// Reads the saved channel list (channels_<id>.json) in an isolate.
/// Returns empty lists when the file is missing or unreadable, like before.
Future<({List<Category> categories, List<Channel> channels})> readChannelCache(String path) =>
    Isolate.run(() async {
      final f = File(path);
      Object? cj;
      if (await f.exists()) {
        try {
          cj = jsonDecode(await f.readAsString());
        } catch (_) {}
      }
      if (cj is! Map<String, dynamic>) {
        return (categories: <Category>[], channels: <Channel>[]);
      }
      return (
        categories: [
          for (final c in (cj['categories'] as List? ?? const []))
            Category.fromJson((c as Map).cast<String, dynamic>())
        ],
        channels: [
          for (final c in (cj['channels'] as List? ?? const []))
            Channel.fromJson((c as Map).cast<String, dynamic>())
        ],
      );
    });

/// The JSON text of channels_<id>.json, encoded in an isolate.
Future<String> encodeChannelCache(List<Category> categories, List<Channel> channels) =>
    Isolate.run(() => jsonEncode({
          'categories': [for (final c in categories) c.toJson()],
          'channels': [for (final c in channels) c.toJson()],
        }));

final _attrRe = RegExp(r'([A-Za-z0-9_-]+)="([^"]*)"');

PlaylistResult parseM3u(String text) {
  var epgUrl = '';
  final channels = <Channel>[];
  final groupOrder = <String>[];
  final groupSet = <String>{};
  Map<String, String>? attrs;
  var name = '';

  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXTM3U')) {
      for (final m in _attrRe.allMatches(line)) {
        final k = m.group(1)!.toLowerCase();
        if ((k == 'url-tvg' || k == 'x-tvg-url') && epgUrl.isEmpty) {
          epgUrl = m.group(2)!.split(',').first.trim();
        }
      }
      continue;
    }
    if (line.startsWith('#EXTINF')) {
      final a = <String, String>{};
      for (final m in _attrRe.allMatches(line)) {
        a[m.group(1)!.toLowerCase()] = m.group(2)!;
      }
      attrs = a;
      final q = line.lastIndexOf('"');
      final c = line.indexOf(',', q < 0 ? 0 : q);
      name = c >= 0 ? line.substring(c + 1).trim() : '';
      continue;
    }
    if (line.startsWith('#')) continue;
    final a = attrs;
    if (a == null) continue;
    attrs = null;

    final url = line;
    final lower = url.toLowerCase();
    if (lower.contains('/movie/') || lower.contains('/series/')) continue;

    final group = (a['group-title'] ?? '').trim();
    final g = group.isEmpty ? 'Uncategorised' : group;
    if (groupSet.add(g)) groupOrder.add(g);
    channels.add(Channel(
      id: url,
      name: name.isNotEmpty ? name : (a['tvg-name'] ?? url),
      logo: a['tvg-logo'] ?? '',
      epgId: a['tvg-id'] ?? '',
      categoryId: g,
      number: channels.length + 1,
      url: url,
    ));
  }
  return PlaylistResult([for (final g in groupOrder) Category(g, g)], channels,
      epgUrl: epgUrl);
}

String streamUrl(Profile p, Channel c, String format) {
  if (!p.isXtream) return c.url;
  final ext = format == 'm3u8' ? 'm3u8' : 'ts';
  return '${p.server}/live/${Uri.encodeComponent(p.username)}/'
      '${Uri.encodeComponent(p.password)}/${c.id}.$ext';
}
