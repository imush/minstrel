import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'cache_store.dart';
import 'audio_check.dart';
import 'progressive_download.dart';

/// A track the cache would like to hold, remembered until there is a chance
/// to fetch it.
class WantedTrack {
  final String key;
  final DidlResource resource;
  final String didl;
  final String? serverUdn;
  final String? objectId;
  // The cache key alone can coincide across homes using the same private IP.
  String get owner => jsonEncode([home, serverUdn, objectId]);
  String? get home => HomeProxy.isHomeUrl(resource.uri) ? resource.uri.pathSegments.elementAtOrNull(1) : null;

  /// Asked for outright, rather than noted because it was played.
  ///
  /// Requested tracks go first and are fetched wherever the phone is: the
  /// point of asking is usually that you are about to lose the network.
  final bool requested;

  /// Pin it once it is held, if that was asked for at the same time.
  final bool pin;

  const WantedTrack(
    this.key,
    this.resource,
    this.didl, {
    this.serverUdn,
    this.objectId,
    this.requested = false,
    this.pin = false,
  });

  factory WantedTrack.fromItem(String key, DidlResource resource, DidlItem item,
          {bool requested = false, bool pin = false}) =>
      WantedTrack(key, resource, item.toDidlLite(), serverUdn: item.serverUdn,
          objectId: item.refId ?? item.id, requested: requested, pin: pin);

  Map<String, Object?> toJson() => {
        'key': key,
        'res': resourceToJson(resource),
        'didl': didl,
        if (serverUdn != null) 'serverUdn': serverUdn,
        if (objectId != null) 'objectId': objectId,
        if (requested) 'requested': true,
        if (pin) 'pin': true,
      };

  static WantedTrack? fromJson(Map<String, Object?> j) {
    final key = j['key'] as String?;
    final didl = j['didl'] as String?;
    final res = resourceFromJson(j['res']);
    if (key == null || didl == null || res == null) return null;
    return WantedTrack(key, res, didl,
        serverUdn: j['serverUdn'] as String?,
        objectId: j['objectId'] as String?,
        requested: j['requested'] == true,
        pin: j['pin'] == true);
  }
}

/// What became of one wish.
enum _Wish {
  /// Newly asked for.
  queued,

  /// Was already waiting to be fetched.
  waiting,

  /// Already on this device, at this quality or better.
  held,

  /// Nothing here this device could play, so nothing to keep.
  unplayable,
}

/// Fills the cache: with what has been played, and with what has been asked
/// for outright.
///
/// Local playback can read a growing download. Remote renderers continue
/// to fetch from the server independently of the phone.
///
/// Tracks noted from playing are fetched automatically only at home. An
/// album is a few hundred megabytes, and nobody asked for it. Tracks asked
/// for outright are fetched wherever the phone is.
class CacheFetcher extends ChangeNotifier {
  final CacheStore store;
  final HomeProxy proxy;
  final Future<void> Function(Uri)? keepArtwork;
  final ContentDirectory? Function(String home, String udn)? directoryFor;

  /// Seams for tests, which have no home and no network.
  @visibleForTesting
  final bool Function(Uri source)? onFreeConnection;
  @visibleForTesting
  final Future<bool> Function(Uri from, File into)? download;

  /// How many tracks to remember. A long enough tail to cover a trip's
  /// worth of listening; past that the oldest wish is not worth keeping.
  static const maxWanted = 300;

  /// Finds damage in a finished download that came without a checksum.
  /// Replaceable in tests; by default checks FLAC and Ogg off the UI isolate.
  final Future<AudioProblem?> Function(String path) checkFile;

  CacheFetcher(this.store, this.proxy,
      {this.keepArtwork, this.directoryFor, this.onFreeConnection, this.download, Future<AudioProblem?> Function(String path)? checkFile})
      : checkFile = checkFile ?? _checkAudio;

  static Future<AudioProblem?> _checkAudio(String path) => Isolate.run(() => AudioCheck.file(path));

  final List<WantedTrack> _wanted = [];
  final _deferred = <String, Timer>{};
  final _failures = <String, int>{};

  bool _exhausted(String? key) => (_failures[key] ?? 0) >= ProgressiveDownload.failureLimit;
  bool blocked(QueueEntry entry) => _exhausted(CacheStore.keyFor(entry.resource.uri));
  /// Downloads that arrived damaged. Unlike [_failures] this never blocks
  /// playback: after two damaged copies the track just streams, uncached.
  final _damaged = <String, int>{};
  static const damagedLimit = 2;
  bool _unkeepable(String? key) => (_damaged[key] ?? 0) >= damagedLimit;
  bool _waiting(String key) => _deferred.containsKey(key) || _exhausted(key) || _unkeepable(key);

  /// Only a new user request can retry a repeatedly invalid resource.
  void retry(QueueEntry entry) {
    final key = CacheStore.keyFor(entry.resource.uri);
    if (_exhausted(key)) _failures.remove(key);
    _damaged.remove(key);
  }

  final _missing = <(Uri, String?, String)>{};

  bool isMissing(QueueEntry entry) => _missing.contains(
      (entry.resource.uri, entry.item.serverUdn, entry.item.refId ?? entry.item.id));
  // A transient window, in playback order. It must never become a saved
  // request that could run on another network or with a different queue.
  final List<WantedTrack> _ahead = [];
  final Set<String> _window = {};
  WantedTrack? _preloading;
  final _downloads = <String, ProgressiveDownload>{};
  String? _current;
  bool _allowPreload = false;
  bool preloadCellular = false;
  Completer<bool>? _promoted;
  bool _parallelDownloads = false;
  bool _sharing = false;
  Duration _reserve = Duration.zero;

  bool get allowPreload => _allowPreload;

  /// Let the existing serial preload worker overlap the current transfer.
  /// A falling reserve gives the current track the connection back.
  set parallelDownloads(bool enabled) {
    if (_parallelDownloads == enabled) return;
    _parallelDownloads = enabled;
    if (enabled) {
      _releasePreloadWorker();
    } else {
      _yieldToPlayback();
    }
  }

  // A speculative writer can become the player's writer before or after
  // parallel downloads are enabled. Serial mode always waits for completion.
  void _releasePreloadWorker() {
    if (!_parallelDownloads || _downloads[_fetching]?.playing != true) return;
    _promoted?.complete(true);
    _promoted = null;
  }

  set playbackReserve(Duration reserve) {
    if (!_parallelDownloads || !_allowPreload || _closed || _current == null) return;
    final previous = _reserve;
    // Measure a gradual decline from the high point, not just the last tick.
    if (_sharing && previous - reserve >= const Duration(seconds: 5)) _yieldToPlayback();
    if (!_sharing || reserve > previous) _reserve = reserve;
    if (!_sharing && reserve > previous && reserve >= const Duration(seconds: 24) &&
        _downloads[_current]?.playing == true) {
      _sharing = true;
      if (_ahead.isNotEmpty) unawaited(pump());
    }
  }

  void _yieldToPlayback() {
    if (!_sharing) return;
    _sharing = false;
    if (_downloads[_current]?.playing == true) _cancelPreload(retry: true);
  }

  bool get _canPreload {
    if (_parallelDownloads && !_allowPreload) return false;
    // A native gapless reader may already be fetching the next track.
    return _downloads.entries.every((e) => !e.value.playing || (e.key == _current && _sharing));
  }

  // When either network is allowed, an initial or temporary "offline"
  // report must not send a new playback request down the direct path.
  bool get _cachePlayback => store.enabled && store.budget > 0 && (_allowPreload || preloadCellular);

  set allowPreload(bool allowed) {
    if (allowed == _allowPreload) return;
    _allowPreload = allowed;
    if (allowed) {
      _downloads[_current]?.retryNow();
    } else {
      _sharing = false;
      _ahead.clear();
      _downloads[_preloading?.key]?.suspend();
      _prioritizeRequests();
    }
  }

  Future<void> _running = Future.value();
  Future<void> _covers = Future.value();
  Future<void> _saving = Future.value();
  String? _fetching;
  bool _closed = false;

  /// What is still waiting, newest wish first.
  List<WantedTrack> get wanted => List.unmodifiable(_wanted);

  /// Tracks asked for outright and not yet held, for showing progress.
  int get pendingRequests => _wanted.where((w) => w.requested).length;

  /// The track being fetched right now, if any.
  String? get fetching => _fetching;

  File get _queueFile => File('${store.dir.path}/wanted.json');

  /// Notes that [item] was played, so a copy is worth keeping.
  ///
  /// [resource] is the one playback chose, which decides the quality kept.
  void notePlayed(DidlItem item, DidlResource resource) {
    final key = CacheStore.keyFor(resource.uri);
    if (key != null) {
      store.touch(key);
      if (_cachePlayback && (_downloads.containsKey(key) || playableCopy(key, resource) != null)) return;
    }
    _want(item, resource, requested: false, pin: false);
  }

  CacheEntry? playableCopy(String key, DidlResource resource) =>
      store.standIn(key, resource, homeReachable: false, sinks: _localSinks);

  /// Replace speculative work, including a transfer overtaken by a skip
  /// or by the current track needing the connection again.
  void preload(Iterable<QueueEntry> entries) {
    _window.clear();
    _ahead.clear();
    for (final entry in entries.take(3)) {
      final r = entry.resource;
      final key = CacheStore.keyFor(r.uri);
      if (key == null || isMissing(entry) || !_window.add(key) || playableCopy(key, r) != null ||
          !store.wants(key, playbackQuality(r))) {
        continue;
      }
      _ahead.add(WantedTrack.fromItem(key, r, entry.item));
    }
    final active = _preloading;
    if (active != null) {
      if (_canPreload && _ahead.firstOrNull?.resource == active.resource) {
        _ahead.removeAt(0);
        _downloads[active.key]?.retryNow();
      } else {
        _cancelPreload();
      }
    }
    if (_ahead.isNotEmpty) unawaited(pump());
  }

  void _cancelPreload({bool retry = false}) {
    final want = _preloading;
    if (want == null) return;
    _preloading = null;
    final active = _downloads[want.key];
    if (active?.playing == true) return;
    active?.cancel();
    if (retry && _allowPreload && _window.contains(want.key)) _ahead.insert(0, want);
  }

  /// Asks for [items] to be kept on this device, whether or not they are
  /// played, and says what became of each.
  ///
  /// Every track is looked at on its own, so a half-finished album tops
  /// itself up rather than being taken for done.
  ///
  /// [pin] keeps them from ever being evicted, and pins what is already
  /// held. Without it they age out like anything else, which for a trip is
  /// usually what is wanted: they are the newest thing in the cache and so
  /// the last to go.
  ({int queued, int waiting, int held, int unplayable}) request(
    Iterable<DidlItem> items, {
    bool pin = false,
  }) {
    var queued = 0;
    var waiting = 0;
    var held = 0;
    var unplayable = 0;
    for (final item in items) {
      final res = ResourceSelector.select(item, _localSinks);
      if (res == null) {
        unplayable++; // no format this device's player accepts
        continue;
      }
      switch (_want(item, res, requested: true, pin: pin)) {
        case _Wish.queued:
          queued++;
        case _Wish.waiting:
          waiting++;
        case _Wish.held:
          held++;
        case _Wish.unplayable:
          unplayable++;
      }
    }
    return (queued: queued, waiting: waiting, held: held, unplayable: unplayable);
  }

  /// What [items] would take up, and what the cache has room for, so a
  /// download that cannot fit can say so before it starts rather than
  /// evict its own first tracks with its last ones.
  ({int bytes, int unknown, int room}) estimate(Iterable<DidlItem> items) {
    var bytes = 0;
    var unknown = 0;
    for (final item in items) {
      final res = ResourceSelector.select(item, _localSinks);
      if (res == null) continue;
      final key = CacheStore.keyFor(res.uri);
      final quality = playbackQuality(res);
      if (key == null || !store.wants(key, quality)) continue; // already held
      if (quality.size case final size? when size > 0) {
        bytes += size;
      } else {
        unknown++;
      }
    }
    return (bytes: bytes, unknown: unknown, room: store.roomForBatch);
  }

  _Wish _want(DidlItem item, DidlResource resource,
      {required bool requested, required bool pin}) {
    final key = CacheStore.keyFor(resource.uri);
    if (key == null) return _Wish.unplayable; // a relay URL, or our own copy
    final identity = (resource.uri, item.serverUdn, item.refId ?? item.id);
    if (requested) {
      _missing.remove(identity);
      _failures.remove(key);
      _deferred.remove(key)?.cancel();
    } else if (_missing.contains(identity)) {
      return _Wish.unplayable;
    }
    if (!store.wants(key, requested ? playbackQuality(resource) : resource)) {
      // Already held at this quality or better; pin it if that was asked.
      if (pin) unawaited(store.setPinned(key, true));
      if (requested) _queueCover(key);
      return _Wish.held;
    }
    final had = _wanted.indexWhere((w) => w.key == key);
    // An outright request outranks a note that it was played, and keeping
    // a pin already asked for matters more than the new wish not having it.
    final keepPin = pin || (had >= 0 && _wanted[had].pin);
    final keepRequested = requested || (had >= 0 && _wanted[had].requested);
    if (had >= 0) _wanted.removeAt(had);
    _wanted.insert(
        0, WantedTrack.fromItem(key, resource, item, requested: keepRequested, pin: keepPin));
    if (_wanted.length > maxWanted) {
      final oldest = _wanted.lastIndexWhere((w) => !w.requested && store.partial(w.key) == null);
      if (oldest >= 0) _wanted.removeAt(oldest);
    }
    unawaited(_saveQueue());
    notifyListeners();
    unawaited(pump());
    // Asking again for something still waiting has changed nothing worth
    // telling anybody about.
    return had >= 0 ? _Wish.waiting : _Wish.queued;
  }

  static List<ProtocolInfo> get _localSinks =>
      Platform.isAndroid ? LocalSinks.android : LocalSinks.apple;

  // A retrying or suspended preload must not block an explicit download.
  void _prioritizeRequests() {
    if (_preloading != null && _wanted.any((w) => w.requested && !_waiting(w.key))) {
      _cancelPreload(retry: true);
    }
  }

  /// Fetches what is wanted, one track at a time.
  Future<void> pump() {
    _prioritizeRequests();
    return _running = _running.then((_) => _drain()).catchError((_) {});
  }

  Future<void> _drain() async {
    while (!_closed && (_wanted.isNotEmpty || _ahead.isNotEmpty)) {
      if (!store.enabled || store.budget <= 0) return;
      if (!await store.hasRoomOnDevice) return;
      if (_closed) return;
      final at = _nextIndex();
      final next = _ahead.indexWhere((w) => !_waiting(w.key));
      final ahead = next >= 0 && (at < 0 || !_wanted[at].requested);
      if (!ahead && at < 0) return;
      if (ahead && !_canPreload) return;
      final want = ahead ? _ahead.removeAt(next) : _wanted[at];
      if (ahead) _preloading = want;
      _fetching = want.key;
      notifyListeners();
      final quality = ahead || want.requested ? playbackQuality(want.resource) : want.resource;
      final transfer = store.wants(want.key, quality) ? _start(want, ahead) : null;
      final bool held;
      if (ahead && transfer != null) {
        final promoted = _promoted = Completer<bool>();
        _releasePreloadWorker();
        held = await Future.any([transfer.kept, promoted.future]);
        _promoted = null;
      } else {
        held = await transfer?.kept ?? true;
      }
      final retryPreload = _preloading == want && transfer?.cancelled == true;
      _fetching = null;
      // Transport failures retry in the writer. For other failures (such
      // as a temporarily unusable resource), let other requests proceed.
      // A completed preload refused for lack of space is reconsidered on
      // the next queue window, without downloading it again on a timer.
      if (!held && !_closed && (ahead ? retryPreload : _wanted.contains(want))) {
        if (ahead) _ahead.add(want);
        if (!_waiting(want.key)) {
          final delay = transfer?.unavailable == true ? const Duration(minutes: 15) : const Duration(seconds: 30);
          _deferred[want.key] = Timer(delay, () {
            _deferred.remove(want.key);
            unawaited(pump());
          });
        }
      }
      if (ahead) {
        _preloading = null;
      } else {
        if (held && _wanted.remove(want)) {
          if (want.pin) await store.setPinned(want.key, true);
          await _saveQueue();
        }
      }
      notifyListeners();
    }
  }

  // Keep the audio queue moving even if the image server is slow.
  void _queueCover(String key) {
    final keep = keepArtwork;
    if (keep == null) return;
    _covers = _covers.then((_) async {
      if (_closed || !store.enabled) return;
      final entry = store.entry(key);
      if (entry == null || entry.artworkKey == null) return;
      try {
        final uri = entry.item.albumArt;
        if (uri != null) await keep(uri).timeout(const Duration(seconds: 8));
      } on Exception {
        // A missing cover does not invalidate a successful audio download.
      }
    });
  }

  /// What to fetch next: anything asked for outright, then whatever was
  /// played that this network is the right one to fetch over.
  int _nextIndex() {
    for (var i = 0; i < _wanted.length; i++) {
      if (_wanted[i].requested && !_waiting(_wanted[i].key)) return i;
    }
    for (var i = 0; i < _wanted.length; i++) {
      if (!_waiting(_wanted[i].key) && _isFree(_wanted[i].resource.uri)) return i;
    }
    return -1;
  }

  /// Away, the proxy may deliver AAC even for a URL ending in .flac.
  /// Compare with the requested quality but store what actually arrived.
  DidlResource playbackQuality(DidlResource resource) {
    final uri = resource.uri;
    if (!HomeProxy.isHomeUrl(uri) || uri.pathSegments.length < 2) return resource;
    return _converted(resource, proxy.compressionFor(uri.pathSegments[1]));
  }

  static DidlResource _converted(DidlResource resource, String? profile) {
    if (profile == null || !profile.startsWith('aac-')) return resource;
    final rate = int.tryParse(profile.substring(4));
    return DidlResource(
      uri: resource.uri,
      protocolInfo: const ProtocolInfo('http-get', '*', 'audio/aac', '*'),
      duration: resource.duration,
      bitrate: rate == null ? null : rate * 125,
    );
  }

  /// Update priority before replacing the speculative window. The first
  /// preload can become the current track while its download is in flight.
  void current(QueueEntry? entry) {
    final key = entry == null ? null : CacheStore.keyFor(entry.resource.uri);
    if (_current == key) return;
    final previous = _downloads[_current];
    if (previous != null && previous.playing) previous.cancel();
    _current = key;
    _sharing = false;
    _reserve = Duration.zero;
    _downloads[key]?.promote();
    _releasePreloadWorker();
    if (_parallelDownloads) preload(const []);
  }

  // The cache key alone cannot identify a partial file across homes.
  bool hasPartial(QueueEntry entry) {
    final key = CacheStore.keyFor(entry.resource.uri);
    if (key == null || !store.enabled || store.budget <= 0) return false;
    final part = store.partial(key);
    return part != null && part.bytes > 0 &&
        part.owner == WantedTrack.fromItem(key, entry.resource, entry.item).owner && part.file.existsSync();
  }

  /// Attach the native player's range requests to the same writer as the
  /// preload worker. Never create a speculative transfer on a metered path
  /// unless the listener has opted in.
  Future<ProgressiveDownload?> open(QueueEntry entry) async {
    final r = entry.resource;
    final key = CacheStore.keyFor(r.uri);
    if (key == null || _closed || !store.enabled || store.budget <= 0) return null;
    if (isMissing(entry) || blocked(entry)) throw const HttpException('Track unavailable');
    if (_unkeepable(key)) return null;
    final want = WantedTrack.fromItem(key, r, entry.item);
    var active = _downloads[key];
    if (active != null && active.owner != want.owner) active = null;
    if (active == null || active.cancelled) {
      if ((!_cachePlayback && !hasPartial(entry)) || !await store.hasRoomOnDevice) return null;
      // The output, network or cache can change during the storage query.
      if (_closed || (!_cachePlayback && !hasPartial(entry)) || !store.wants(key, playbackQuality(r))) return null;
      active = _start(want, true);
      if (!_cachePlayback && key != _current) active.suspend();
    }
    // A prepared item may read an existing prefix while offline. Only
    // fetch its missing bytes when selected or allowed to preload.
    if (!active.suspended || _cachePlayback || key == _current) active.promote();
    _releasePreloadWorker();
    if (_parallelDownloads && !_canPreload) _cancelPreload(retry: true);
    if (!await active.ready || active.cancelled) {
      await active.kept;
      if (active.storageError case final error?) throw error;
      throw const HttpException('The cache download was interrupted');
    }
    return active;
  }

  ProgressiveDownload _start(WantedTrack want, bool ahead) {
    final key = want.key;
    final existing = _downloads[key];
    if (existing != null && !existing.cancelled) {
      if (existing.owner == want.owner) return existing;
      existing.cancel();
    }
    final tmp = File('${store.dir.path}/partial-${DateTime.now().microsecondsSinceEpoch}');
    final transfer = ProgressiveDownload(proxy.rehome(want.resource.uri), tmp, store.budget, owner: want.owner);
    _downloads[key] = transfer;
    // Include setup, adoption and final cleanup in the failure boundary.
    // The worker must always receive a result so it can clear its state.
    transfer.kept = _keep(want, ahead, transfer, existing?.kept).catchError((Object error) {
      if (error is FileSystemException && !transfer.cancelled) transfer.storageError = error;
      transfer.cancel();
      return false;
    }).whenComplete(() {
      if (_downloads[key] == transfer) _downloads.remove(key);
      if (transfer.playing && !_closed && _ahead.isNotEmpty) unawaited(pump());
    });
    return transfer;
  }

  // An HTTP status alone cannot distinguish a lost satellite route from
  // a deleted track. Ask the original library about the underlying item,
  // never a playlist reference or an object on another server.
  Future<bool> _confirmedMissing(WantedTrack want) async {
    final home = want.home;
    final udn = want.serverUdn;
    final id = want.objectId;
    if (home == null || udn == null || udn.isEmpty || id == null || id.isEmpty || id == '0') return false;
    final route = proxy.status(home);
    if (!route.viaSatellite || route.state != HomeState.connected) return false;
    final directory = directoryFor?.call(home, udn);
    if (directory == null || directory.service.deviceUdn != udn) return false;
    final control = directory.service.controlUrl;
    if (!HomeProxy.isHomeUrl(control) || control.origin != proxy.base(home).origin ||
        control.pathSegments.elementAtOrNull(1) != home || control.pathSegments.elementAtOrNull(2) != 'u') {
      return false;
    }
    try {
      await directory.metadata(id);
    } on UpnpActionException catch (error) {
      return error.action == 'Browse' && error.code == 701 && error.httpStatus == HttpStatus.internalServerError &&
          identical(proxy.status(home), route) && identical(directoryFor?.call(home, udn), directory);
    } on Exception {
      // Unreachable, timed out or malformed. Keep every byte and retry.
    }
    return false;
  }

  Future<bool> _keep(WantedTrack want, bool ahead, ProgressiveDownload transfer, Future<bool>? previous) async {
    // Let a cancelled writer close its descriptor before reopening the prefix.
    await previous;
    if (transfer.cancelled) return false;
    final partial = store.partial(want.key);
    if (partial != null && partial.file.existsSync()) {
      if (partial.owner == want.owner) {
        transfer.part = partial;
      } else {
        await store.retirePartial(want.key, partial);
        if (transfer.cancelled) return false;
      }
    }
    final part = transfer.part;
    part.cancelWriter = transfer.cancel;
    final tmp = part.file;
    try {
      await store.dir.create(recursive: true);
      if (transfer.cancelled) return false;
      final override = download;
      final complete = override == null
          ? await transfer.write(
              remember: (p) => store.rememberPartial(want.key, p),
              confirmMissing: () => _confirmedMissing(want),
              onInterrupted: () {
                if (_downloads[_current] == transfer) _yieldToPlayback();
              })
          : await override(transfer.uri, tmp);
      // Only count conclusive response failures. Timeouts, lost routes,
      // cancellation and suspensions never spend a track's retry budget.
      if (!transfer.cancelled && !_closed) {
        if (transfer.changed || transfer.unavailable || (override != null && !complete)) {
          _failures.update(want.key, (count) => count + 1, ifAbsent: () => 1);
        } else if (complete) {
          _failures.remove(want.key);
        }
      }
      if (transfer.changed && !transfer.cancelled && !_closed) {
        await store.retirePartial(want.key, part);
        transfer.cancel();
        return false;
      }
      if (transfer.missing && !transfer.cancelled && !_closed) {
        _missing.add((want.resource.uri, want.serverUdn, want.objectId!));
        if (!_wanted.any((other) => other.key == want.key && other.owner != want.owner)) {
          drop({want.key});
        }
        // A separate completed copy has no stored server UDN. Never infer
        // its provenance from a matching URL, especially for pinned tracks.
        if (part.owner == want.owner && store.partial(want.key) == part) {
          await store.remove(want.key, partialOnly: true);
        }
        return false;
      }
      if (!complete || transfer.cancelled || _closed ||
          (ahead && _preloading != want && !transfer.playing)) {
        transfer.cancel();
        return false;
      }
      // A server checksum was already verified. Without one, check what
      // the format itself can tell before keeping the copy for offline.
      if (part.digest == null) {
        AudioProblem? problem;
        try {
          problem = await checkFile(tmp.path);
        } on FileSystemException {
          problem = null; // adoption reports storage trouble itself
        }
        if (transfer.cancelled || _closed) return false;
        if (problem != null) {
          debugPrint('Cache: not keeping ${want.resource.uri}: $problem');
          _damaged.update(want.key, (count) => count + 1, ifAbsent: () => 1);
          transfer.cancel();
          if (store.partial(want.key) == part) await store.remove(want.key, partialOnly: true);
          return false;
        }
      }
      final resource = _converted(want.resource, transfer.profile);
      final kept = await store.adopt(tmp,
          key: want.key, resource: resource, didl: want.didl,
          preserve: want.requested || transfer.playing
              ? const {}
              : _window.takeWhile((key) => key != want.key).toSet());
      if (kept != null) {
        part.file = store.fileOf(kept);
        _queueCover(want.key);
      }
      return kept != null || (store.entry(want.key)?.resource.atLeast(resource) ?? false);
    } finally {
      part.cancelWriter = null;
      if (part.bytes > 0 && store.partial(want.key) == part) {
        await store.trim();
      } else if (part.file == tmp && !transfer.changed) {
        await _discard(tmp);
      }
    }
  }

  /// Whether fetching [uri] costs nobody anything: a server on this network,
  /// or a home reached over its own network rather than from outside.
  bool _isFree(Uri uri) {
    final override = onFreeConnection;
    if (override != null) return override(uri);
    if (HomeProxy.isHomeUrl(uri)) {
      final seg = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      if (seg.length < 2) return false;
      final status = proxy.status(seg[1]);
      return status.state == HomeState.connected && status.atHome;
    }
    return true; // a server named directly is one on this network
  }

  static Future<void> _discard(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } on FileSystemException {
      // Nothing to clean up.
    }
  }

  Future<void> load() async {
    _wanted.clear();
    try {
      final rows = jsonDecode(await _queueFile.readAsString()) as List;
      for (final row in rows) {
        final w = WantedTrack.fromJson((row as Map).cast<String, Object?>());
        if (w != null) _wanted.add(w);
      }
    } on Object {
      // No queue yet, or one we can't read; the next play rebuilds it.
    }
    // Part-fetched files from a run that was killed mid-download.
    await _sweepPartials();
    notifyListeners();
  }

  Future<void> _sweepPartials() async {
    if (!await store.dir.exists()) return;
    await for (final f in store.dir.list()) {
      if (f is File && f.uri.pathSegments.last.startsWith('fetching-')) {
        await _discard(f);
      }
    }
  }

  /// Waits for current downloads, the queue file and pending covers in tests.
  @visibleForTesting
  Future<void> get saved async {
    await Future.wait(_downloads.values.map((transfer) => transfer.kept));
    await Future.wait([_saving, _covers]);
  }

  /// Writes the queue, serialised so two notes in quick succession cannot
  /// interleave into a half-written file.
  Future<void> _saveQueue() {
    final rows = [for (final w in _wanted) w.toJson()];
    return _saving = _saving.then((_) async {
      try {
        await store.dir.create(recursive: true);
        await _queueFile.writeAsString(jsonEncode(rows));
      } on Object {
        // The queue is a convenience; losing it costs a re-fetch.
      }
    });
  }

  /// Forgets what is still wanted among [keys], leaving everything else.
  void drop(Set<String> keys) {
    for (final key in keys) {
      _deferred.remove(key)?.cancel();
      _downloads[key]?.cancel();
    }
    _window.removeAll(keys);
    _ahead.removeWhere((w) => keys.contains(w.key));
    if (keys.contains(_preloading?.key)) _cancelPreload();
    final before = _wanted.length;
    _wanted.removeWhere((w) => keys.contains(w.key));
    if (_wanted.length == before) return;
    unawaited(_saveQueue());
    notifyListeners();
  }

  void _cancelDownloads() {
    for (final timer in _deferred.values) {
      timer.cancel();
    }
    _missing.clear();
    _failures.clear();
    _damaged.clear();
    _deferred.clear();
    preload(const []);
    for (final transfer in _downloads.values) {
      transfer.cancel();
    }
  }

  /// Stop pending writes as part of the owner's unpinned cache clear.
  void forgetUnpinned() {
    final pins = {for (final want in _wanted) if (want.pin) want.key};
    drop({..._window, ..._downloads.keys, ..._wanted.map((w) => w.key)}..removeAll(pins));
  }

  /// Forgets everything still wanted, for a full clear or disabling storage.
  Future<void> forget() async {
    _cancelDownloads();
    _wanted.clear();
    await _saving;
    await _discard(_queueFile);
    notifyListeners();
  }

  void close() {
    _closed = true;
    _cancelDownloads();
  }
}
