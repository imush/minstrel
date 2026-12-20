import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'boolean_preference.dart';
import 'cache/artwork_cache.dart';
import 'cache/cache_fetcher.dart';
import 'cache/cache_store.dart';
import 'cache/device_storage.dart';
import 'car/car_library.dart';
import 'download/save_copy.dart';
import 'car/cache_source.dart';
import 'car/car_services.dart';
import 'car/carplay.dart';
import 'demo/demo_music.dart';
import 'homes.dart';
import 'playback/audio_handler.dart';
import 'playback/local_output.dart';
import 'playback/output.dart';
import 'playback/queue_file.dart';
import 'playback/relay.dart';
import 'playback/renderer_output.dart';
import 'playback/renderer_recovery.dart';

typedef LastPlaylistDestination = ({List<String> path, String playlist, String playlistTitle});

extension PlaylistDestinationPath on PlaylistDestination {
  // Keep each folder ID next to its title, including read-only ancestors.
  List<String> get folderPath => [
    for (final part in [...ancestors, folder]) ...[part.id, part.title],
  ];
}

mixin AppPreferences {
  SharedPreferences get prefs;

  static const _cellularKey = 'preloadCellular';
  static const _preloadKey = 'preloadTracks';
  static const _mobileDefaultsKey = 'mobilePlaybackDefaults';

  late final serverPlaylists = BoolPreference(prefs, 'editServerPlaylists');
  late final albumDetails = BoolPreference(prefs, 'showAlbumDetails', defaultValue: true);
  late final trackDetails = TrackDetailsPreference(prefs);
  late final trackArtwork = BoolPreference(prefs, 'showTrackArtwork');
  late final trackListChanges = Listenable.merge([trackArtwork, trackDetails.changes]);
  late final playFromHereOnTap = BoolPreference(prefs, 'playFromHereOnTap');
  late final playFromHereEverywhere = BoolPreference(prefs, 'playFromHereEverywhere');
  late final playFromHereWraps = BoolPreference(prefs, 'playFromHereWraps');

  /// CarPlay and Android Auto follow [playFromHereOnTap] alone. On the
  /// phone a tap plays one track unless the option covers the phone too.
  bool get playFromHereOnPhone => playFromHereOnTap.value && playFromHereEverywhere.value;
  late final shuffleAndRepeat = BoolPreference(prefs, 'shuffleAndRepeat');
  late final preloadCellular = BoolPreference(prefs, _cellularKey);
  late final parallelDownloads = BoolPreference(prefs, 'parallelDownloads');

  /// Older installs already have a cache budget, even if the user never
  /// touched a switch. Leave their implicit choices alone on upgrade.
  Future<void> applyFirstRunDefaults({required bool mobile}) async {
    if (prefs.getKeys().isNotEmpty) return _keepPlayFromHere();
    for (final option in [
      if (mobile) BoolPreference(prefs, _mobileDefaultsKey),
      trackArtwork,
      trackDetails.enabled,
      shuffleAndRepeat,
      playFromHereOnTap,
    ]) {
      try {
        await option.setEnabled(true);
      } on Exception catch (error) {
        debugPrint('Could not save a first-run setting: $error');
      }
    }
    // Saved as an explicit choice, so a restart before the welcome screen
    // doesn't take this install for an upgrade.
    try {
      await playFromHereEverywhere.setEnabled(false);
    } on Exception catch (error) {
      debugPrint('Could not save a first-run setting: $error');
    }
  }

  /// Before 1.2.44 a car tap always played on from the tapped track, and
  /// the option only changed the phone. Keep the car as it was, playing the
  /// whole list, and let a tap on the phone play one track.
  Future<void> _keepPlayFromHere() async {
    if (prefs.containsKey(playFromHereEverywhere.key)) return;
    try {
      await playFromHereOnTap.setEnabled(true);
      await playFromHereWraps.setEnabled(true);
      await playFromHereEverywhere.setEnabled(false);
    } on Exception catch (error) {
      debugPrint('Could not keep Play from here on tap: $error');
    }
  }


  // The car can start the app before the phone screen is ever opened.
  // An explicit Wi-Fi-only choice also completes the welcome screen.
  bool get _mobileDefaults => prefs.getBool(_mobileDefaultsKey) == true;
  bool get shouldShowWelcome => _mobileDefaults && !prefs.containsKey(_cellularKey);

  int get preloadTracks => (prefs.getInt(_preloadKey) ?? (_mobileDefaults ? 3 : 0)).clamp(0, 3);

  Future<void> finishWelcome({required bool classical, required bool cellular}) async {
    if (!shouldShowWelcome) return;
    await trackArtwork.applyDefault(!classical);
    await shuffleAndRepeat.applyDefault(!classical);
    await trackDetails.setClassicalCredits(classical);
    await playFromHereEverywhere.applyDefault(!classical);
    await playFromHereWraps.applyDefault(!classical);
    await preloadCellular.setEnabled(cellular);
  }

  static const _volumeOffKey = 'volumeOff';

  static void loadVolumeControls(SharedPreferences prefs) {
    RendererOutput.volumeOff.value = {...?prefs.getStringList(_volumeOffKey)};
  }

  /// Existing off choices remain authoritative. Remember an explicit on
  /// separately so a hardware hint only supplies the initial switch state.
  bool volumeControl(String udn, {bool fixed = false}) =>
      !RendererOutput.volumeOff.value.contains(udn) && (!fixed || prefs.getBool('volumeOn.$udn') == true);

  Future<void> setVolumeControl(String udn, bool on) async {
    final off = {...RendererOutput.volumeOff.value};
    on ? off.remove(udn) : off.add(udn);
    if (on) await prefs.setBool('volumeOn.$udn', true);
    await prefs.setStringList(_volumeOffKey, off.toList()..sort());
    RendererOutput.volumeOff.value = off;
  }

  // Use the short side so rotating a phone does not change its default.
  BoolPreference? _largerMiniPlayer;
  BoolPreference largerMiniPlayer(BuildContext context) => _largerMiniPlayer ??= BoolPreference(
        prefs, 'largerMiniPlayer', defaultValue: MediaQuery.sizeOf(context).shortestSide >= 600,
      );

  String _playlistDestinationKey(MediaServer server) =>
      'playlistDestinationPath.${Uri.encodeComponent(server.homeId ?? '')}/${Uri.encodeComponent(server.udn)}';

  LastPlaylistDestination? lastPlaylistDestination(MediaServer server) {
    final value = prefs.get(_playlistDestinationKey(server));
    if (value is! List || value.length < 4 || value.length.isOdd ||
        value.any((part) => part is! String || part.isEmpty)) {
      return null;
    }
    final [playlist, playlistTitle, ...path] = value.cast<String>();
    return (path: path, playlist: playlist, playlistTitle: playlistTitle);
  }

  Future<void> rememberPlaylistDestination(MediaServer server, PlaylistDestination destination,
      String playlist, String playlistTitle) async {
    try {
      final saved = await prefs.setStringList(_playlistDestinationKey(server),
          [playlist, playlistTitle, ...destination.folderPath]);
      if (!saved) debugPrint('Could not remember the playlist destination.');
    } on Object catch (error) {
      debugPrint('Could not remember the playlist destination: $error');
    }
  }
}

/// App-wide singletons, created once in main().
class AppServices with AppPreferences {
  static late final AppServices instance;

  final http.Client http_;
  final DeviceRegistry registry;
  final MinstrelAudioHandler player;
  late final rendererRecovery = RendererRecovery(registry, player);
  @override
  final SharedPreferences prefs;
  final Homes homes;
  final CarLibrary car;

  /// Permission for players on the network the phone is on to fetch home
  /// tracks through it.
  final Relay relay;

  /// Music kept on this device, and the fetch that fills it. Set up in
  /// [_startCache], which needs the application support directory.
  late final CacheStore cache;

  /// The car's view of [cache], wired up before the store exists.
  late final CacheSource carCache;
  late final CacheFetcher cacheFetcher;

  AppServices._(this.http_, this.registry, this.player, this.prefs, this.homes, this.car)
      : relay = Relay(homes.proxy);

  static const _manualKey = 'manualDevices';
  static const _rememberedKey = 'rememberedDevices';
  static const _qualityKey = 'quality';
  static const _compressionKey = 'awayCompression';
  static const _cacheOnKey = 'cacheEnabled';
  static const _cacheBudgetKey = 'cacheBudget';
  static const _preloadNetwork = EventChannel('org.minstrelplayer/preloadNetwork');
  static const _multicast = MethodChannel('org.minstrelplayer/multicast');

  /// Now Playing reads the same file as browsing and offline playback.
  static Future<String?> artworkFile(Uri uri) async {
    final cache = artworkCache;
    final store = cache.store;
    if (store == null) return null;
    await cache.keep(uri);
    return store.artworkPath(uri);
  }

  static Future<void> init() async {
    final client = http.Client();
    // Music playback: keeps playing in the background and with the screen
    // locked, and shows Now Playing controls.
    final session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.music());
    final player = await AudioService.init(
      builder: () => MinstrelAudioHandler(localOutput: LocalOutput(session: session)),
      artworkFile: artworkFile,
      queueArtwork: Platform.isAndroid ? carArt : null,
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'org.minstrelplayer.playback',
        androidNotificationChannelName: 'Playback',
        androidNotificationIcon: 'drawable/ic_stat_minstrel',
        androidStopForegroundOnPause: false,
        // Android Auto: searchable, lists with artwork.
        androidBrowsableRootExtras: {
          'android.media.browse.SEARCH_SUPPORTED': true,
          AndroidContentStyle.supportedKey: true,
          AndroidContentStyle.browsableHintKey: AndroidContentStyle.listItemHintValue,
          AndroidContentStyle.playableHintKey: AndroidContentStyle.listItemHintValue,
        },
      ),
    );
    final prefs = await SharedPreferences.getInstance();
    AppPreferences.loadVolumeControls(prefs);
    player.preference = QualityPreference.values
            .where((q) => q.name == prefs.getString(_qualityKey))
            .firstOrNull ??
        QualityPreference.best;
    final registry = DeviceRegistry(client)
      ..remember([for (final l in prefs.getStringList(_rememberedKey) ?? const <String>[]) Uri.parse(l)])
      ..onRemembered = (locations) =>
          unawaited(prefs.setStringList(_rememberedKey, [for (final l in locations) l.toString()]));
    // What is held on this device joins the servers in the car's menus; the
    // store itself arrives later, in _startCache.
    final carCache = CacheSource();
    final car = CarLibrary(
        MergedSource(RegistrySource(registry), carCache), PhonePlayer(player), PrefsHistory(prefs));
    instance = AppServices._(client, registry, player, prefs, await Homes.start(registry), car);
    final mobile = Platform.isIOS || Platform.isAndroid;
    await instance.applyFirstRunDefaults(mobile: mobile);
    car.playFromHereOnTap = instance.playFromHereOnTap;
    car.playFromHereWraps = instance.playFromHereWraps;
    instance.carCache = carCache;
    instance.homes.proxy.compression = prefs.getString(_compressionKey);
    player.relay = instance.relay;
    // Coming back to the app may mean a new network: home Wi-Fi, cellular.
    AppLifecycleListener(onResume: () async {
      // iOS may have taken back the sockets while the app was suspended.
      unawaited(Platform.isIOS ? instance.registry.reopen() : instance.registry.refresh());
      instance.rendererRecovery.resumed();
      // The network may have changed meanwhile: on arriving home, use the
      // home address rather than going out and back in.
      instance.homes.proxy.recheck();
      // Permission to relay belongs to one network; coming back may be on
      // another.
      unawaited(instance.relay.recheck());
      await instance.homes.proxy.revive();
      unawaited(instance.homes.refreshAll());
    });
    await instance._startCache();
    await instance._startModes();
    // The queue first: a car may be asking for it while discovery waits
    // on servers that are out of reach.
    final snapshot = await instance._restoreQueue();
    instance.registry.changes.listen((_) => unawaited(instance.relay.recheck()));
    instance.rendererRecovery.start(
      prefs,
      snapshot: snapshot,
      useProfiles: mobile,
      carConnection: mobile
          ? const EventChannel('org.minstrelplayer/carConnection').receiveBroadcastStream().cast<bool>()
          : null,
    );
    // Both car menus need the artwork proxy and the restored queue on their first request.
    player.attachCar(car);
    if (Platform.isIOS) unawaited(CarPlayBridge(car, player, instance.shuffleAndRepeat).start());
    await instance._startDiscovery();
  }

  static const _repeatKey = 'repeatMode';
  static const _shuffledKey = 'shuffled';

  /// Shuffle and repeat as left last time, when offered at all; before
  /// the queue comes back, which a shuffled queue's order depends on.
  Future<void> _startModes() async {
    await player.offerModes(shuffleAndRepeat.value);
    player.restoreModes(
      QueueRepeat.values.where((m) => m.name == prefs.getString(_repeatKey)).firstOrNull ?? QueueRepeat.off,
      prefs.getBool(_shuffledKey) ?? false,
    );
    player.onModes = (repeat, shuffled) {
      unawaited(prefs.setString(_repeatKey, repeat.name));
      unawaited(prefs.setBool(_shuffledKey, shuffled));
    };
    shuffleAndRepeat.addListener(() => unawaited(player.offerModes(shuffleAndRepeat.value)));
  }

  /// Sets up the offline cache and starts filling it.
  Future<void> _startCache() async {
    // Application Support, not a caches directory: both platforms empty
    // those under pressure, which would throw away pinned music. The name
    // is also in the Android backup rules, which leave it out of backups.
    final dir = Directory('${(await getApplicationSupportDirectory()).path}/music-cache');
    cache = CacheStore(dir)..enabled = prefs.getBool(_cacheOnKey) ?? true;
    final saved = prefs.getInt(_cacheBudgetKey);
    // A tenth of the free space, the first time the app is run here.
    cache.budget = saved ?? CacheStore.defaultBudget(await DeviceStorage.space());
    if (saved == null) await prefs.setInt(_cacheBudgetKey, cache.budget);
    await cache.load();
    carCache.attach(cache);
    await DeviceStorage.excludeFromBackup(dir.path);

    // A film saved last time may still be sitting in the cache directory,
    // along with the copy the share sheet was handed.
    unawaited(cleanSaveScratch());

    artworkCache = ArtworkCache(
      store: cache,
      proxy: homes.proxy,
      resolveHome: (uri) {
        final id = uri.pathSegments.elementAtOrNull(1);
        return homes.homes.any((h) => h.id == id) ? homes.proxy.rehome(uri) : null;
      },
    );
    cacheFetcher = CacheFetcher(cache, homes.proxy,
        keepArtwork: artworkCache.keep,
        directoryFor: (home, udn) =>
            registry.homeServers(home).where((s) => s.udn == udn).firstOrNull?.contentDirectory);
    await cacheFetcher.load();
    player.onPlayed = (e) => cacheFetcher.notePlayed(e.item, e.resource);
    player.localOutput.sourceFor = _playFrom;
    player.localOutput.cacheFetcher = cacheFetcher;
    cache.playingKey = () {
      final uri = player.localOutput.cachedOrigin;
      return uri == null ? null : CacheStore.keyFor(uri);
    };
    player.outputListenable.addListener(_configurePreload);
    preloadCellular.addListener(_configurePreload);
    parallelDownloads.addListener(_setParallelDownloads);
    _configurePreload();
    player.copyForRenderer = _copyForRenderer;
    homes.proxy.localCopies = (name) {
      final held = cache.byFile(name);
      return held == null
          ? null
          : LocalCopy(cache.fileOf(held), held.resource.mimeType,
              source: held.resource.uri);
    };
    // Arriving home is what gives the fetch its chance; losing a network is
    // what makes part of the queue unplayable.
    homes.proxy.changes.listen((_) {
      unawaited(cacheFetcher.pump());
      _pruneQueueSoon();
    });
    registry.changes.listen((_) => _pruneQueueSoon());
    AppLifecycleListener(
      onResume: () {
        unawaited(cacheFetcher.pump());
        _pruneQueueSoon();
      },
      onHide: cache.flushArtwork,
      onDetach: cache.flushArtwork,
    );
    unawaited(cacheFetcher.pump());

    // The demo is for when there is nothing else; once there is, it goes.
    registry.changes.listen((_) => _retireDemoSoon());
    homes.addListener(_retireDemoSoon);
    // Earlier builds could keep the demo alongside one's own servers.
    unawaited(prefs.remove('demoAlways'));
    _retireDemoSoon();
  }

  /// A server or home of one's own: found on the network, paired, or added
  /// by address. Until there is one, the servers page offers [DemoMusic].
  bool get hasOwnMusic =>
      registry.servers.isNotEmpty || homes.homes.isNotEmpty || manualDevices.isNotEmpty;

  /// Whether the servers page offers [DemoMusic].
  bool get offersDemo => !hasOwnMusic;

  Timer? _demoTimer;

  /// Removes the demo once there is music of one's own, after a while: a
  /// server glimpsed for a moment on some network is no reason to take away
  /// what somebody is trying the app with. Not while the queue holds demo
  /// tracks either; the next change tries again.
  void _retireDemoSoon() {
    if (offersDemo) {
      _demoTimer?.cancel();
      _demoTimer = null;
      return;
    }
    _demoTimer ??= Timer(const Duration(seconds: 30), () async {
      _demoTimer = null;
      if (offersDemo) return;
      final playing = player.entries.any((e) => DemoMusic.isDemo(CacheStore.keyFor(e.resource.uri) ?? ''));
      if (playing) return;
      cacheFetcher.drop(DemoMusic.keys);
      await DemoMusic.removeFrom(cache);
    });
  }

  /// Where to fetch a queued track's bytes on this device.
  ///
  /// With preloading enabled, reuse any playable copy before contacting
  /// the server. Other outputs keep their existing quality preference.
  DidlResource _playFrom(QueueEntry e) {
    final uri = e.resource.uri;
    final key = CacheStore.keyFor(uri);
    if (key == null) return e.resource; // a relay URL, or already a cached file
    final (onThisNetwork: near, reachable: up) = _sourceState(uri);
    final preloading = player.localOutput.preloadClient != null;
    if (near && up && !preloading) return e.resource;
    final hit = cache.standIn(key, cacheFetcher.playbackQuality(e.resource),
        homeReachable: up, preferCached: preloading,
        sinks: Platform.isAndroid ? LocalSinks.android : LocalSinks.apple);
    if (hit == null) return e.resource;
    cache.touch(key);
    return hit.resource.withUri(cache.fileOf(hit).uri);
  }

  Future<void> setPreloadTracks(int count) async {
    await prefs.setInt(AppPreferences._preloadKey, count.clamp(0, 3));
    _configurePreload();
  }

  StreamSubscription<List<QueueEntry>>? _preloading;

  void _setParallelDownloads() {
    cacheFetcher.parallelDownloads = parallelDownloads.value && player.localOutput.preloadClient != null &&
        player.output.isLocal;
  }

  /// Follow the actual device network. A direct URL, a reachable home
  /// or a VPN alone cannot tell us whether this transfer uses mobile data.
  void _configurePreload() {
    unawaited(_preloading?.cancel());
    _preloading = null;
    cacheFetcher.allowPreload = false;
    cacheFetcher.preload(const []);
    final local = player.localOutput;
    final count = preloadTracks;
    final enabled = count > 0 && cache.enabled && cache.budget > 0 && (Platform.isIOS || Platform.isAndroid);
    local.preloadClient = enabled ? http_ : null;
    _setParallelDownloads();
    cacheFetcher.preloadCellular = enabled && player.output.isLocal && preloadCellular.value;
    if (!enabled || !player.output.isLocal) {
      cacheFetcher.current(null);
      return;
    }
    _preloading = preloadOnNetwork(
      local.upcoming(count),
      _preloadNetwork.receiveBroadcastStream(),
      cellular: preloadCellular.value,
      onPermission: (allowed) => cacheFetcher.allowPreload = allowed,
    ).listen((entries) {
      if (cacheFetcher.allowPreload) cacheFetcher.preload(entries);
    }, onError: (Object _) => cacheFetcher.preload(const []));
  }

  @visibleForTesting
  static Stream<List<QueueEntry>> preloadOnNetwork(
    Stream<List<QueueEntry>> upcoming,
    Stream<dynamic> network, {
    required bool cellular,
    void Function(bool)? onPermission,
  }) {
    final permission = network.onErrorReturn('offline').map((connection) =>
        connection == 'wifi' || (cellular && connection == 'cellular'));
    return Rx.combineLatest2(upcoming, permission, (List<QueueEntry> entries, bool allowed) {
      onPermission?.call(allowed);
      return allowed ? entries : const <QueueEntry>[];
    });
  }

  /// Where a track's server is: on this network, and answering at all.
  ///
  /// A server behind a launchpad is judged by the launchpad's connection. A
  /// server named directly is judged by whether discovery can still see it,
  /// which is the only way to tell a server that is off — or a network we
  /// have left — from one that is simply slow.
  ({bool onThisNetwork, bool reachable}) _sourceState(Uri uri) {
    if (HomeProxy.isHomeUrl(uri)) {
      final seg = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      final status = homes.proxy.status(seg.length > 1 ? seg[1] : '');
      final up = status.state == HomeState.connected;
      return (onThisNetwork: up && status.atHome, reachable: up);
    }
    final here = registry.servers
        .any((s) => s.device.location.authority == uri.authority);
    return (onThisNetwork: here, reachable: here);
  }

  Timer? _pruneTimer;

  /// Drops queued tracks that have become unreachable, once things settle.
  ///
  /// The wait matters more than it looks. On starting, and for a while
  /// after joining a network, discovery has found nothing yet and every
  /// track would look unreachable; pruning then would throw away the queue
  /// that had just been restored. Any further change starts the wait again,
  /// so a network coming up cancels it rather than racing it.
  void _pruneQueueSoon() {
    _pruneTimer?.cancel();
    _pruneTimer = Timer(const Duration(seconds: 45), () async {
      _pruneTimer = null;
      if (player.entries.isEmpty) return;
      // Restored queues can be paused for longer than the discovery grace
      // period. Keep the upcoming tracks until their server returns.
      if (player.output.isLocal && player.localOutput.preloadClient != null) return;
      await player.pruneQueue(_reachableNow);
    });
  }

  /// Whether a queued track can be got at from here at all: its server
  /// answers, or a copy is held on this device.
  ///
  /// Formats don't come into it — that is the output's business, and
  /// resolving the queue reports it separately.
  bool _reachableNow(QueueEntry e) {
    final uri = e.resource.uri;
    if (_sourceState(uri).reachable) return true;
    final key = CacheStore.keyFor(uri);
    // A relay URL is one we minted for a player on some other network;
    // nothing here can judge it, so it is left alone.
    if (key == null) return true;
    return cache.entry(key) != null;
  }

  /// What to hand a renderer for a track whose server it cannot reach:
  /// a copy held here, served through the relay.
  ///
  /// Only when the server is out of our reach too. While it answers, the
  /// renderer is sent to it — directly on this network, or relayed from
  /// home as before — because that is the full-quality copy.
  DidlResource? _copyForRenderer(DidlResource wanted, List<ProtocolInfo> sinks) {
    final key = CacheStore.keyFor(wanted.uri);
    if (key == null) return null;
    final (onThisNetwork: near, reachable: up) = _sourceState(wanted.uri);
    if (near && up) return null;
    final hit = cache.standIn(key, wanted, homeReachable: up, sinks: sinks);
    if (hit == null) return null;
    // Needs the relay open; without permission this falls back to the home
    // route, which asks for it.
    final via = homes.proxy.relayForCopy(hit.file);
    if (via == null) return null;
    cache.touch(key);
    return hit.resource.withUri(via);
  }

  /// Keeps [items] on this device whether or not they are played, for a
  /// flight or a drive out of signal.
  ({int queued, int waiting, int held, int unplayable}) download(
    Iterable<DidlItem> items, {
    bool pin = false,
  }) =>
      cacheFetcher.request(items, pin: pin);

  /// Turning off music storage empties the store. Subsequent browsing
  /// can still keep artwork within the smaller allowance.
  Future<void> setCacheEnabled(bool on) async {
    cache.enabled = on;
    _configurePreload();
    await prefs.setBool(_cacheOnKey, on);
    if (on) {
      await cache.trim();
      unawaited(cacheFetcher.pump());
    } else {
      await cacheFetcher.forget();
      await cache.clear();
    }
  }

  Future<void> setCacheBudget(int bytes) async {
    cache.budget = bytes;
    _configurePreload();
    await prefs.setInt(_cacheBudgetKey, bytes);
    await cache.trim();
    unawaited(cacheFetcher.pump());
  }

  /// A missing or unreadable queue must not prevent restoring the output.
  Future<QueueSnapshot?> _restoreQueue() async {
    final file = QueueFile(await getApplicationSupportDirectory());
    final snapshot = await file.read();
    player.onSnapshot = (snap) => unawaited(file.save(snap, includeServerUdn: serverPlaylists.value || cache.enabled));
    // Install the lifecycle hooks after reading, so startup cannot overwrite the saved queue.
    AppLifecycleListener(onHide: player.saveNow, onDetach: player.saveNow);
    return snapshot == null ? null : _rehomed(snapshot);
  }

  /// Tracks from a paired home go through the local proxy, whose port may
  /// differ from the last run.
  QueueSnapshot _rehomed(QueueSnapshot snap) => QueueSnapshot(
        outputId: snap.outputId,
        index: snap.index,
        position: snap.position,
        awaitingPlay: snap.awaitingPlay,
        followingRendererQueue: snap.followingRendererQueue,
        unshuffled: snap.unshuffled,
        entries: [
          for (final e in snap.entries) QueueEntry(e.item, e.resource.withUri(homes.proxy.rehome(e.resource.uri))),
        ],
      );

  Future<void> _startDiscovery() async {
    if (Platform.isAndroid) {
      // Android drops multicast packets unless an app holds a MulticastLock.
      try {
        await _multicast.invokeMethod('acquire');
      } on PlatformException {
        // Search responses are unicast and still arrive without it.
      }
    }
    await registry.start();
    for (final url in manualDevices) {
      try {
        await registry.addManual(Uri.parse(url));
      } on Object {
        // Unreachable right now (VPN down, server off); kept for later.
      }
    }
  }

  Future<void> setQualityPreference(QualityPreference q) async {
    player.preference = q;
    await prefs.setString(_qualityKey, q.name);
  }

  /// The compression to ask launchpads for when playing from home away
  /// from it (`aac-192` and so on), or null for the original files.
  String? get compression => homes.proxy.compression;

  Future<void> setCompression(String? profile) async {
    homes.proxy.compression = profile;
    if (profile == null) {
      await prefs.remove(_compressionKey);
    } else {
      await prefs.setString(_compressionKey, profile);
    }
  }

  List<String> get manualDevices => prefs.getStringList(_manualKey) ?? const [];

  Future<void> addManualDevice(Uri location) async {
    await registry.addManual(location);
    final list = {...manualDevices, location.toString()}.toList();
    await prefs.setStringList(_manualKey, list);
  }

  Future<void> removeManualDevice(Uri location) async {
    registry.removeManual(location);
    await prefs.setStringList(
        _manualKey, manualDevices.where((u) => u != location.toString()).toList());
  }

  /// Output for a given id: `local` or a renderer UDN.
  Output? outputFor(String id) {
    if (id == 'local') return player.localOutput;
    final r = registry.renderer(id);
    if (id == player.output.id && r?.strategy != QueueStrategy.wiim) return player.output;
    return r == null ? null : RendererOutput(r);
  }
}
