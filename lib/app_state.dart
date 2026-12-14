import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'api.dart';
import 'boot_channel.dart';
import 'demo.dart';
import 'epg.dart';
import 'models.dart';
import 'secure_store.dart';
import 'logo_cache.dart';
import 'storage.dart';
import 'l10n.dart';
import 'diag.dart';

/// Single app-wide state object. Widgets listen with ListenableBuilder.
class AppState extends ChangeNotifier {
  AppState._();
  static final AppState I = AppState._();

  Settings settings = Settings();
  List<Profile> profiles = [];
  String? activeId;

  List<Category> categories = [];
  List<Channel> channels = [];

  /// Ask the visible screen to play a channel (reminder "Watch now").
  final playRequest = ValueNotifier<Channel?>(null);
  bool loadingChannels = false;
  String? channelsError;
  DateTime? _lastChannelAttempt;

  EpgData _epgRaw = EpgData.empty();
  EpgData epg = EpgData.empty();
  bool epgLoading = false;
  String? epgError;
  DateTime? _lastEpgAttempt;

  Timer? _ticker;

  Profile? get active {
    for (final p in profiles) {
      if (p.id == activeId) return p;
    }
    return null;
  }

  ThemeMode get themeMode => switch (settings.themeMode) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };

  // ---------------------------------------------------------------- startup

  bool _bg = false; // headless background refresh: no logo downloads

  Future<void> init({bool background = false}) async {
    _bg = background;
    await Store.init();
    // Android: the background job asks the running app (still in memory,
    // sent to the background) to refresh, instead of starting a second
    // engine that would write the same files. See RefreshJob.kt.
    if (!background && Platform.isAndroid) {
      BootChannel.on('backgroundRefresh', (_) async {
        await refreshForBackgroundJob();
        return null;
      });
    }
    if (kDemo) {
      // Emulator test build: invented channels and guide, no network setup.
      profiles = [
        Profile(
          id: 'demo',
          name: 'Demo',
          type: ProfileType.m3u,
          m3uUrl: 'demo',
          channelsUpdated: DateTime.now(),
          epgUpdated: DateTime.now(),
        )
      ];
      activeId = 'demo';
      categories = demoCategories();
      channels = demoChannels();
      _epgRaw = demoEpg(channels);
      _applyShift();
      _prefetchLogos();
      notifyListeners();
      return;
    }
    final j = await Store.readJson('state.json');
    var needsSave = false;
    if (j is Map<String, dynamic>) {
      final sj = j['settings'];
      if (sj is Map) settings = Settings.fromJson(sj.cast<String, dynamic>());
      L10n.setting = settings.language;
      final pl = j['profiles'];
      if (pl is List) {
        profiles = [
          for (final p in pl) Profile.fromJson((p as Map).cast<String, dynamic>())
        ];
        // Login fields still in the plain file (older versions, or a secure
        // store that failed last time): save() below moves them out.
        const secretKeys = ['username', 'password', 'm3uUrl', 'customEpgUrl', 'playlistEpgUrl'];
        needsSave = pl.any((p) => p is Map && secretKeys.any(p.containsKey));
      }
      activeId = j['active'] as String?;
    }
    // Login details live in the OS-encrypted store. Older versions kept them
    // in state.json: those are migrated by the save() below.
    // Index the logo cache off the UI thread while the rest loads.
    if (!background) unawaited(LogoCache.init());
    for (final p in profiles) {
      final sec = await SecretStore.read(p.id);
      if (sec != null) p.applySecrets(sec);
    }
    if (active == null && profiles.isNotEmpty) {
      activeId = profiles.first.id;
      needsSave = true;
    }
    // Only write state.json when something was migrated or fixed above.
    if (needsSave) await save();
    // The background job loads the (large) channel list and guide only when
    // there is something to refresh: see backgroundRefresh().
    if (!background) {
      await _loadActiveCaches();
      unawaited(LogoCache.prune());
    }

    // The scheduler. This is what fixes the "auto refresh never happens" bug:
    // every minute we check whether the EPG is older than the chosen
    // frequency and refresh it. It also catches up after sleep/hibernate,
    // because "due" is computed from the saved last-refresh time, not from
    // a one-shot timer.
    if (background) return;
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(minutes: 1), (_) => _tick());
    Timer(const Duration(seconds: 2), _tick);
  }

  // ------------------------------------------------- background (Android)

  static const _aliveFile = 'app-alive';

  /// The running app marks itself alive every minute, so the background job
  /// leaves the work to it.
  void _markAlive() {
    try {
      Store.file(_aliveFile).writeAsStringSync('${DateTime.now().millisecondsSinceEpoch}');
    } catch (_) {}
  }

  /// Run by Android's job scheduler (about every hour) while the app is
  /// closed: refreshes the channel list and the TV guide when they are due,
  /// exactly as the app itself would.
  Future<void> backgroundRefresh() async {
    try {
      await _backgroundRefresh();
    } finally {
      await Diag.flush(); // the background process may end right after
    }
  }

  Future<void> _backgroundRefresh() async {
    await init(background: true);
    try {
      final f = Store.file(_aliveFile);
      if (f.existsSync()) {
        final t = int.tryParse(f.readAsStringSync()) ?? 0;
        if (DateTime.now().millisecondsSinceEpoch - t < 3 * 60000) return; // app is open
      }
    } catch (_) {}
    await _refreshDue(loadCaches: true);
  }

  /// The background job's turn while the app itself is still in memory
  /// (Android keeps it after HOME): the app does the refresh, so its
  /// lists and the files on disk stay the same.
  Future<void> refreshForBackgroundJob() async {
    if (kDemo) return;
    Diag.log('[bg] refresh asked by the background job (app in memory)');
    try {
      await _refreshDue(loadCaches: false);
    } catch (_) {
      // Network or provider trouble: the next run (or the app) tries again.
    } finally {
      await Diag.flush();
    }
  }

  /// Refreshes the channel list and the guide if they are due.
  Future<void> _refreshDue({required bool loadCaches}) async {
    final p = active;
    if (p == null) return;
    final now = DateTime.now();
    bool older(DateTime? t, Duration d) => t == null || now.difference(t) > d;
    final channelsStale = older(p.channelsUpdated, const Duration(hours: 24));
    // Cheap check first, from the saved times alone: most runs end here
    // without reading or parsing anything big.
    final epgMaybe = settings.epgEnabled &&
        p.effectiveEpgUrl.isNotEmpty &&
        older(p.epgUpdated, Duration(hours: settings.epgRefreshHours > 0 ? settings.epgRefreshHours.clamp(6, 24 * 7).toInt() : 24));
    if (!channelsStale && !epgMaybe) {
      Diag.log('[bg] nothing due');
      return;
    }
    if (loadCaches) await _loadActiveCaches();
    if (channelsStale && !loadingChannels) await refreshChannels(p, silent: true);
    if (epgDue && !epgLoading) await refreshEpg();
  }

  Future<void> _loadActiveCaches() async {
    final p = active;
    channels = [];
    categories = [];
    _epgRaw = EpgData.empty();
    epg = EpgData.empty();
    channelsError = null;
    epgError = null;
    if (p == null) {
      notifyListeners();
      return;
    }
    final saved = await readChannelCache(Store.file('channels_${p.id}.json').path);
    categories = saved.categories;
    channels = saved.channels;
    _prefetchLogos();
    final cached = await readEpgCache(Store.file('epg_${p.id}.json').path);
    if (cached != null) _epgRaw = cached;
    _applyShift();
    notifyListeners();
  }

  /// Logos of favourites and recently watched channels at once, the rest
  /// of the list a little later (see LogoCache.prefetch).
  void _prefetchLogos() {
    if (_bg) return;
    final fav = active?.favorites ?? const <String>{};
    LogoCache.prefetch(channels.map((c) => c.logo), first: [
      for (final c in recentChannels) c.logo,
      for (final c in channels)
        if (fav.contains(c.id)) c.logo,
    ]);
  }

  void _applyShift() {
    epg = _epgRaw.shifted(settings.epgTimeShiftHours * 3600000);
  }

  Future<void> save() async {
    if (kDemo) return;
    final secured = <String>{};
    for (final p in profiles) {
      if (await SecretStore.write(p.id, p.secrets)) secured.add(p.id);
    }
    await Store.writeJson('state.json', {
      'settings': settings.toJson(),
      // Login fields only go to the plain file if the secure store failed.
      'profiles': [
        for (final p in profiles) p.toJson(includeSecrets: !secured.contains(p.id))
      ],
      'active': activeId,
    });
  }

  // ---------------------------------------------------------------- backup

  /// Everything needed to set the app up again: settings, profiles with
  /// favourites, favourite categories and recents, and (if [logins]) the
  /// usernames, passwords and playlist links.
  Map<String, dynamic> backupJson({required bool logins}) => {
        'app': 'LiveTV Player',
        'backup': 1,
        'created': DateTime.now().toIso8601String(),
        'settings': settings.toJson(),
        'active': activeId,
        'profiles': [for (final p in profiles) p.toJson(includeSecrets: logins)],
      };

  /// Restores a backup made by [backupJson]. Profiles with the same id are
  /// replaced, others added. Returns the number of profiles restored.
  Future<int> restoreBackup(Map<String, dynamic> j) async {
    if (j['app'] != 'LiveTV Player' || j['profiles'] is! List) {
      throw const FormatException('Not a LiveTV Player backup');
    }
    final sj = j['settings'];
    if (sj is Map) {
      settings = Settings.fromJson(sj.cast<String, dynamic>());
      L10n.setting = settings.language;
    }
    var n = 0;
    _touch();
    for (final raw in j['profiles'] as List) {
      final p = Profile.fromJson((raw as Map).cast<String, dynamic>());
      final i = profiles.indexWhere((x) => x.id == p.id);
      if (i >= 0) {
        // keep this device's login if the backup was made without logins
        final old = profiles[i];
        if (p.username.isEmpty && p.password.isEmpty && p.m3uUrl.isEmpty) {
          p.applySecrets(old.secrets);
        }
        profiles[i] = p;
      } else {
        profiles.add(p);
      }
      n++;
    }
    final a = j['active'] as String?;
    if (a != null && profiles.any((p) => p.id == a)) activeId = a;
    activeId ??= profiles.isEmpty ? null : profiles.first.id;
    await save();
    await _loadActiveCaches();
    final act = active;
    if (act != null) refreshChannels(act, silent: true);
    notifyListeners();
    return n;
  }

  // -------------------------------------------------------------- scheduler

  /// Android: while another app is in front, LiveTV Player does no work of
  /// its own (no refreshes, no logo downloads), so it never competes with
  /// that app for network, CPU or memory. The background job takes over.
  bool backgrounded = false;
  void setBackgrounded(bool v) {
    if (backgrounded == v) return;
    backgrounded = v;
    LogoCache.paused = v;
    Diag.log(v ? '[app] in background: pausing work' : '[app] back in front');
    if (v) unawaited(Diag.flush());
    if (!v) _tick();
  }

  void _tick() {
    if (kDemo) return;
    if (backgrounded && Platform.isAndroid) return;
    _markAlive();
    final p = active;
    if (p == null) return;
    final now = DateTime.now();
    final channelsStale = channels.isEmpty ||
        p.channelsUpdated == null ||
        now.difference(p.channelsUpdated!) > const Duration(hours: 24);
    final mayRetry = _lastChannelAttempt == null ||
        now.difference(_lastChannelAttempt!) > const Duration(minutes: 15);
    if (!loadingChannels && channelsStale && mayRetry) {
      refreshChannels(p, silent: true);
      return; // EPG check runs on a later tick, once channels exist
    }
    if (epgDue) refreshEpg();
  }

  /// When the next automatic EPG refresh will happen (null = never).
  DateTime? get nextEpgRefresh {
    final p = active;
    if (p == null || !settings.epgEnabled || settings.epgRefreshHours <= 0) {
      return null;
    }
    final last = p.epgUpdated;
    if (last == null) return DateTime.now();
    return last.add(Duration(hours: settings.epgRefreshHours));
  }

  bool get epgDue {
    final p = active;
    if (p == null || !settings.epgEnabled || epgLoading || channels.isEmpty) {
      return false;
    }
    if (p.effectiveEpgUrl.isEmpty) return false;
    // After a failed attempt, wait 15 minutes before trying again.
    if (_lastEpgAttempt != null &&
        DateTime.now().difference(_lastEpgAttempt!) <
            const Duration(minutes: 15)) {
      return false;
    }
    // Never loaded: always fetch once, even if auto refresh is disabled.
    if (_epgRaw.isEmpty && p.epgUpdated == null) return true;
    // The guide is running out (providers often send only a day or so):
    // fetch a new one now instead of waiting for the regular refresh. This
    // also covers a PC that slept past the end of the guide.
    if (settings.epgRefreshHours > 0 &&
        (p.epgUpdated == null ||
            DateTime.now().difference(p.epgUpdated!) > const Duration(hours: 6)) &&
        _epgRaw.lastStop <
            DateTime.now().add(const Duration(hours: 6)).millisecondsSinceEpoch) {
      return true;
    }
    final next = nextEpgRefresh;
    return next != null && !DateTime.now().isBefore(next);
  }

  // ----------------------------------------------------------------- loading

  /// Returns an error message, or null on success.
  /// With [addIfValid], [p] is only added/updated in the profile list once
  /// its channel list loaded, so a wrong server or login is never saved.
  Future<String?> refreshChannels(Profile p,
      {bool silent = false, bool addIfValid = false}) async {
    if (kDemo) {
      if (addIfValid) await addOrUpdateProfile(p);
      return null;
    }
    if (addIfValid) {
      while (loadingChannels) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    if (loadingChannels) return null;
    loadingChannels = true;
    _lastChannelAttempt = DateTime.now();
    if (p.id == activeId) channelsError = null;
    notifyListeners();
    try {
      final r = p.isXtream
          ? await loadXtream(p, settings.userAgent)
          : await loadM3u(p, settings.userAgent);
      if (r.expDate != null) p.expDate = r.expDate;
      if (!p.isXtream) p.playlistEpgUrl = r.epgUrl;
      if (addIfValid) await addOrUpdateProfile(p);
      p.channelsUpdated = DateTime.now();
      await Store.writeString(
          'channels_${p.id}.json', await encodeChannelCache(r.categories, r.channels));
      if (p.id == activeId) {
        categories = r.categories;
        channels = r.channels;
        _prefetchLogos();
        // Channel list changed: rebuild the EPG lookup memo.
        _applyShift();
      }
      await save();
      return null;
    } catch (e) {
      final msg = describeError(e);
      if (!addIfValid && p.id == activeId) channelsError = msg;
      return msg;
    } finally {
      loadingChannels = false;
      notifyListeners();
    }
  }

  /// Downloads and parses the EPG for the active profile.
  /// Returns an error message, or null on success.
  Future<String?> refreshEpg() async {
    if (kDemo) return null;
    final p = active;
    if (p == null) return 'No profile selected';
    if (epgLoading) return null;
    final url = p.effectiveEpgUrl;
    if (url.isEmpty) return tr('This profile has no EPG URL');
    if (channels.isEmpty) return tr('Load the channel list first');

    epgLoading = true;
    epgError = null;
    _lastEpgAttempt = DateTime.now();
    notifyListeners();
    final tmp = Store.file('epg_download.tmp');
    try {
      await downloadEpg(url, settings.userAgent, tmp);
      final ids = <String>{
        for (final c in channels)
          if (c.epgId.isNotEmpty) c.epgId
      };
      final names = <String>{for (final c in channels) normalizeName(c.name)};
      final data = await parseEpgFile(tmp.path, ids, names);
      if (data.isEmpty) {
        throw Exception(tr('The EPG contained no programmes for your channels'));
      }
      Diag.log('EPG refreshed: ${data.byId.length} channel(s), guide until '
          '${DateTime.fromMillisecondsSinceEpoch(data.lastStop)}');
      await Store.writeString('epg_${p.id}.json', await encodeEpg(data));
      p.epgUpdated = DateTime.now();
      if (p.id == activeId) {
        _epgRaw = data;
        _applyShift();
      }
      await save();
      return null;
    } catch (e) {
      epgError = describeError(e);
      Diag.log('EPG refresh failed: $epgError');
      return epgError;
    } finally {
      epgLoading = false;
      try {
        if (await tmp.exists()) await tmp.delete();
      } on FileSystemException catch (_) {}
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------- settings

  Future<void> updateSettings(void Function(Settings s) change) async {
    final oldShift = settings.epgTimeShiftHours;
    change(settings);
    L10n.setting = settings.language;
    if (settings.epgTimeShiftHours != oldShift) _applyShift();
    notifyListeners();
    await save();
    _tick(); // e.g. a shorter frequency may make a refresh due right now
  }

  // ---------------------------------------------------------------- profiles

  Future<void> addOrUpdateProfile(Profile p) async {
    _touch();
    final i = profiles.indexWhere((x) => x.id == p.id);
    if (i >= 0) {
      profiles[i] = p;
    } else {
      profiles.add(p);
    }
    activeId ??= p.id;
    await save();
    notifyListeners();
  }

  Future<void> profileChanged(Profile p) async {
    _touch();
    await save();
    notifyListeners();
  }

  Future<void> deleteProfile(Profile p) async {
    profiles.removeWhere((x) => x.id == p.id);
    _touch();
    await SecretStore.delete(p.id);
    await Store.delete('channels_${p.id}.json');
    await Store.delete('epg_${p.id}.json');
    if (activeId == p.id) {
      activeId = profiles.isEmpty ? null : profiles.first.id;
      await _loadActiveCaches();
    }
    await save();
    notifyListeners();
  }

  Future<void> setActive(Profile p) async {
    if (activeId == p.id) return;
    activeId = p.id;
    _lastEpgAttempt = null;
    _lastChannelAttempt = null;
    await _loadActiveCaches();
    await save();
    _tick();
    // Show the cached list at once, then fetch a fresh one in the background.
    refreshChannels(p, silent: true);
  }

  // ----------------------------------------------- derived lists (cached)

  /// Bumped when favourite categories, recents or the profiles change.
  /// Together with the identity of [channels], [categories] and [active]
  /// it decides when the cached lists below must be worked out again, so
  /// screens can ask for them on every build without walking every channel.
  int _rev = 0;
  void _touch() => _rev++;
  Object? _memoKey;
  List<Category> _catsWithChannels = const [];
  List<Category> _catsFavFirst = const [];
  List<Channel> _recent = const [];

  void _memo() {
    final key = (channels, categories, active, _rev);
    if (key == _memoKey) return;
    _memoKey = key;
    final counts = <String, int>{};
    for (final c in channels) {
      counts[c.categoryId] = (counts[c.categoryId] ?? 0) + 1;
    }
    _catsWithChannels = categories.where((c) => (counts[c.id] ?? 0) > 0).toList();
    final favCats = active?.favoriteCategories ?? const <String>{};
    _catsFavFirst = List.of(_catsWithChannels)
      ..sort((a, b) =>
          (favCats.contains(a.id) ? 0 : 1).compareTo(favCats.contains(b.id) ? 0 : 1));
    final byId = {for (final c in channels) c.id: c};
    _recent = [
      for (final id in active?.recents ?? const <String>[])
        if (byId[id] != null) byId[id]!
    ];
  }

  /// Categories that have channels, favourite categories first.
  List<Category> get categoriesFavFirst {
    _memo();
    return _catsFavFirst;
  }

  /// The category a profile opens on: the first favourite category, else
  /// the first category that has channels. Null when nothing is loaded yet.
  String? firstCategoryId() {
    _memo();
    final favCats = active?.favoriteCategories ?? const <String>{};
    for (final c in _catsWithChannels) {
      if (favCats.contains(c.id)) return c.id;
    }
    return _catsWithChannels.isEmpty ? null : _catsWithChannels.first.id;
  }

  // ------------------------------------------------------ favourites/recents

  bool isFavorite(Channel c) => active?.favorites.contains(c.id) ?? false;

  void toggleFavorite(Channel c) {
    final p = active;
    if (p == null) return;
    if (!p.favorites.remove(c.id)) p.favorites.add(c.id);
    notifyListeners();
    save();
  }

  bool isFavoriteCategory(String id) =>
      active?.favoriteCategories.contains(id) ?? false;

  void toggleFavoriteCategory(String id) {
    final p = active;
    if (p == null) return;
    if (!p.favoriteCategories.remove(id)) p.favoriteCategories.add(id);
    _touch();
    notifyListeners();
    save();
  }

  void addRecent(Channel c) {
    final p = active;
    if (p == null) return;
    p.recents.remove(c.id);
    p.recents.insert(0, c.id);
    if (p.recents.length > 30) p.recents.removeRange(30, p.recents.length);
    _touch();
    save();
  }

  /// Recently watched channels that are in the current list (cached).
  List<Channel> get recentChannels {
    _memo();
    return _recent;
  }

  String streamUrlFor(Channel c) =>
      streamUrl(active!, c, settings.streamFormat);
}
