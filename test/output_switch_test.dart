import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart' show AudioProcessingState, AudioService, MediaAction, MediaControl;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:minstrel/car/car_library.dart';
import 'package:minstrel/car/car_services.dart';
import 'package:minstrel/playback/audio_handler.dart';
import 'package:minstrel/playback/keep_alive.dart';
import 'package:minstrel/playback/local_output.dart';
import 'package:minstrel/playback/output.dart';
import 'package:minstrel/playback/queue_file.dart';
import 'package:minstrel/playback/renderer_output.dart';
import 'package:minstrel/playback/renderer_recovery.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'library_fixtures.dart';

class _Output extends Fake implements Output {
  @override
  final String id;
  _Output(this.id, {this.updates});
  final StreamController<OutputState>? updates;

  @override
  bool get isLocal => id == 'local';
  @override
  String get name => id;
  @override
  OutputState state = OutputState.idle;
  @override
  Stream<OutputState> get states => updates?.stream ?? const Stream.empty();
  @override
  Future<List<ProtocolInfo>> sinks() async => ProtocolInfo.parseList('http-get:*:audio/flac:*');
  @override
  Future<void> setRepeat(QueueRepeat mode) async {}
  @override
  Future<void> clear() async {
    state = OutputState.idle;
  }
  @override
  Future<void> skipTo(int index) async {
    report(OutputState(index: index, playing: !isLocal || state.playing, paused: isLocal && state.paused));
  }

  int stops = 0;
  int plays = 0;
  int releases = 0;
  int loads = 0;
  bool confirmationRequested = false;
  Future<void> Function()? onLoad;
  List<QueueEntry>? uploaded;
  @override
  Future<void> play() async {
    plays++;
    report(OutputState(index: state.index, playing: true, position: state.position));
  }
  void report(OutputState next) {
    state = next;
    updates?.add(next);
  }
  @override
  Future<void> pause() async => report(OutputState(index: state.index, paused: true, position: state.position));

  @override
  Future<void> stop() async {
    stops++;
    state = OutputState(index: state.index);
  }
  @override
  Future<void> dispose() async {
    releases++;
  }
  @override
  Future<void> load(List<QueueEntry> entries, int index,
      {Duration position = Duration.zero, bool play = true, bool shuffle = false,
      Duration Function()? handoffPosition}) async {
    uploaded = entries;
    loads++;
    confirmationRequested = handoffPosition != null;
    await onLoad?.call();
    state = OutputState(index: index, playing: play, position: handoffPosition?.call() ?? position);
  }
}

class _Session extends Fake implements KeepAlive {
  bool requested = false;
  int recoveries = 0;
  @override
  bool playing = false;

  @override
  Future<void> recover({bool suspended = false}) async {
    recoveries++;
  }

  @override
  void update({required bool active, required bool playing}) {
    requested = active && playing;
    if (!requested) this.playing = false;
  }
}

class _Phone extends _Output implements LocalOutput {
  _Phone({super.updates}) : super('local');
  bool resumeCancelled = false;
  @override
  void cancelAutoResume() => resumeCancelled = true;
  @override
  Future<List<QueueEntry>?> attach(List<QueueEntry> saved) async => null;
}

UpnpDevice _description(String id, String address, {String manufacturer = ''}) => UpnpDevice.parseAll(
    '<root><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>'
    '<manufacturer>$manufacturer</manufacturer>'
    '<UDN>$id</UDN></device></root>', Uri.parse('http://$address/device.xml')).single;

class _Library extends Fake implements MediaServer {
  @override
  final UpnpDevice device;
  @override
  String get udn => device.udn;

  _Library([String id = 'uuid:library', String address = '192.168.3.8']) : device = _description(id, address);
}

class _Device extends Fake implements MediaRenderer {
  @override
  final String udn;
  @override
  UpnpDevice get device => _description(udn, '192.168.2.9');
  @override
  String get name => udn;
  @override
  final QueueStrategy strategy;
  _Device(this.strategy, [this.udn = 'renderer']);
}

// Exercise the real renderer session, including its initial zero and
// the interval between accepting a seek and reporting the new position.
class _PollingWiiM extends _Device implements BatchPlaylistBackend {
  _PollingWiiM([String id = 'renderer']) : super(QueueStrategy.wiim, id);
  @override
  UpnpDevice get device => _description(udn, '192.168.2.9', manufacturer: 'WiiM');
  int level = 15;
  final writes = <int>[];
  bool nativePlaying = true;
  final playlist = <PlaylistEntry>[];
  @override
  Future<VolumeRange?> volumeRange() async => (min: 0, max: 100);
  @override
  int? get volumeUnity => null;
  @override
  Future<int?> volume() async => level;
  @override
  Future<void> setVolume(int v) async {
    writes.add(v);
    level = v;
  }
  final uploads = <List<QueueEntry>>[];
  final seeks = <Duration>[];
  Duration position = Duration.zero;
  TransportState transportState = TransportState.playing;
  final pending = <PlaylistPoll>[];
  final jumps = <int>[];
  int currentId = 1;
  bool externalInput = false;
  bool acceptWifi = true;
  int wifiRequests = 0;

  @override
  Future<RendererQueue> createQueue({Duration pollInterval = const Duration(seconds: 1),
      bool followExternalWiiM = true}) async => RendererHeldQueue(this, pollInterval: const Duration(milliseconds: 100),
          readInput: () async => (external: externalInput, playingVolume: nativePlaying && !externalInput ? level : null));
  @override
  bool get followExternal => false;
  @override
  Future<void> prepare() async {
    wifiRequests++;
    if (acceptWifi) {
      externalInput = false;
      position = Duration.zero;
    }
  }
  @override
  Future<List<PlaylistEntry>> readList() async => playlist;
  @override
  Future<void> setQueueRepeat(QueueRepeat mode, {required bool apply, bool shuffle = false}) async {}
  @override
  Future<List<int>> load(List<QueueEntry> entries, int startIndex, {void Function(WiiMHandoff)? onPlayRequested}) async {
    uploads.add(entries);
    currentId = startIndex + 1;
    return List.generate(entries.length, (i) => i + 1);
  }
  @override
  Future<PlaylistPoll> poll() async {
    if (pending.isNotEmpty) return pending.removeAt(0);
    return PlaylistPoll(transportState, position, const Duration(minutes: 6), currentId: currentId);
  }
  @override
  Future<bool> jump(int from, int to, int toId) async {
    jumps.add(to);
    currentId = toId;
    position = Duration.zero;
    transportState = TransportState.playing;
    return true;
  }
  @override
  Future<void> seek(Duration position) async => seeks.add(position);
  @override
  Future<void> play() async => transportState = TransportState.playing;
  @override
  Future<void> pause() async => transportState = TransportState.paused;
}

class _Registry extends Fake implements DeviceRegistry {
  final updates = StreamController<void>.broadcast();
  final refreshing = Completer<void>();
  MediaRenderer? device;
  @override
  List<MediaServer> lanServers = [];
  @override
  List<MediaServer> get servers => lanServers;
  Completer<bool>? verification;
  @override
  Future<bool> confirmServer(MediaServer server) async => verification?.future ?? Future.value(true);
  @override
  Stream<void> get changes => updates.stream;
  @override
  MediaRenderer? renderer(String udn) => device?.udn == udn ? device : null;
  @override
  Future<void> refresh() => refreshing.future;
}

class _Renderer extends _Output implements RendererOutput {
  _Renderer({String id = 'renderer', QueueStrategy strategy = QueueStrategy.wiim, Stream<OutputState>? states,
      StreamController<OutputState>? updates, this.unreachable = false, this.stoppedQueue = false})
      : renderer = _Device(strategy, id), states = states ?? updates?.stream ?? const Stream.empty(), super(id, updates: updates);

  final bool unreachable;
  final bool stoppedQueue;
  @override
  final volume = ValueNotifier<int?>(null);
  @override
  bool get followsVolume => renderer.strategy != QueueStrategy.wiim;
  @override
  void releaseVolume() {}
  @override
  bool importedQueue = false;
  @override
  final Stream<OutputState> states;
  @override
  final MediaRenderer renderer;
  @override
  final connectionLost = ValueNotifier(false);
  @override
  void Function(List<QueueEntry>, int)? onOrderChanged;
  final reading = Completer<void>();
  final answer = Completer<List<QueueEntry>?>();
  bool? includeStopped;
  @override
  WiiMHandoff? pendingHandoff;
  WiiMHandoff? probed;
  List<QueueEntry>? Function()? onRecheck;
  final seeks = <Duration>[];
  Exception? seekError;

  @override
  Future<void> playSelection(int index, Duration position) async {
    await skipTo(index);
    if (position > Duration.zero) await seek(position);
  }

  @override
  Future<void> probe() async {
    await _read();
    state = OutputState.idle;
  }

  @override
  Future<List<QueueEntry>?> attach(List<QueueEntry> saved, {bool shuffle = false, bool? includeStopped}) async {
    this.includeStopped = includeStopped;
    final list = await _read();
    return stoppedQueue && includeStopped == false ? null : list;
  }

  @override
  Future<List<QueueEntry>?> confirmHandoff(WiiMHandoff handoff, {bool shuffle = false}) {
    if (probed != null && onRecheck != null) return Future.value(onRecheck!());
    probed = handoff;
    return _read();
  }

  Future<List<QueueEntry>?> _read() {
    if (!reading.isCompleted) reading.complete();
    return unreachable ? Future.error(TimeoutException('queue')) : answer.future;
  }

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
    if (seekError case final error?) throw error;
    state = OutputState(index: state.index, playing: state.playing, position: position);
  }
}

void main() {
  final items = didl([track('a', 'Phone'), track('b', 'WiiM')]).cast<DidlItem>();
  final carQueue = [for (final item in items) QueueEntry(item, item.resources.first)];
  final nativeQueue = carQueue.reversed.toList();
  late _Phone phone;
  late MinstrelAudioHandler player;
  late SharedPreferences prefs;

  void createPlayer({StreamController<OutputState>? updates, KeepAlive? keepAlive}) {
    phone = _Phone(updates: updates);
    player = MinstrelAudioHandler(localOutput: phone, keepAlive: keepAlive);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    createPlayer();
  });
  tearDown(() => player.saveNow());

  Future<void> restart(_Registry registry) async {
    player.saveNow();
    await registry.updates.close();
    await prefs.reload();
    createPlayer();
  }

  Future<void> restoreWiiM(_Renderer wiim, {List<QueueEntry>? entries}) async {
    player.restore(QueueSnapshot(outputId: wiim.id, entries: entries ?? nativeQueue,
        index: wiim.state.index, position: wiim.state.position));
    await player.switchOutput(wiim);
  }

  void expectNoTransfer(_Renderer wiim, {int stops = 0}) {
    expect(wiim.loads, 0);
    expect(wiim.plays, 0);
    expect(wiim.seeks, isEmpty);
    expect(wiim.stops, stops);
  }

  void expectCarQueueReady(_Renderer wiim, Duration position) {
    expect(wiim.reading.isCompleted, isTrue);
    expect(wiim.includeStopped, isNull);
    expectNoTransfer(wiim);
    expect(player.output, same(wiim));
    expect(player.hasPendingQueue, isTrue);
    expect(player.playbackState.value.playing, isFalse);
    expect(player.queue.value.map((m) => m.title), ['Phone', 'WiiM']);
    expect(player.playbackState.value.queueIndex, 1);
    expect(player.mediaItem.value?.title, 'WiiM');
    expect(player.snapshot().position, position);
  }

  test('a car queue selection follows the tapped occurrence and ignores a replaced queue', () async {
    final registry = _Registry();
    addTearDown(registry.updates.close);
    player.attachCar(CarLibrary(RegistrySource(registry), PhonePlayer(player), PrefsHistory(prefs)));
    final repeated = QueueEntry(items.first, items.first.resources.first);
    player.restore(QueueSnapshot(outputId: phone.id, entries: [...carQueue, repeated], index: 0, position: Duration.zero));
    final tabs = await player.getChildren(AudioService.browsableRootId);
    expect(tabs.singleWhere((tab) => tab.id == CarLibrary.queue).playable, isFalse);
    final rows = await player.getChildren(CarLibrary.queue);
    final page = await player.getChildren(CarLibrary.queue, {
      'android.media.browse.extra.PAGE': 1,
      'android.media.browse.extra.PAGE_SIZE': 1,
    });
    expect(page.single.id, rows[1].id);
    expect(rows.first.displaySubtitle, startsWith('Current'));
    expect(rows.last.displaySubtitle, isNot(startsWith('Current')));
    expect(rows.last.id, isNot(rows.first.id));
    await player.moveQueueItem(2, 1);
    final order = player.entries;
    await player.playFromMediaId(rows.last.id);
    expect(player.entries, same(order));
    expect(phone.state.index, 1);
    expect(phone.state.playing, isTrue);
    expect(phone.loads, 1);
    await player.playFromMediaId(rows.first.id);
    expect(phone.state.index, 0);
    expect(phone.loads, 1, reason: 'the loaded queue stays in place');
    await player.playItems(items, 0);
    await player.playFromMediaId(rows[1].id);
    expect(phone.state.index, 0, reason: 'the old occurrence has gone');
  });

  test('swiping the app away exits once the phone is paused', () async {
    var exits = 0;
    player.onExit = () async => exits++;
    await player.playItems(items, 0);
    expect(phone.state.playing, isTrue);
    await player.onTaskRemoved();
    expect(exits, 0, reason: 'playing on the phone goes on');
    await player.pause();
    await player.onTaskRemoved();
    expect(exits, 1, reason: 'paused');
  });

  test('swiping the app away keeps it while a network player plays, and exits once paused', () async {
    var exits = 0;
    player.onExit = () async => exits++;
    final wiim = _Renderer()
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete(nativeQueue);
    await restoreWiiM(wiim);
    await player.onTaskRemoved();
    expect(exits, 0, reason: 'the lock screen keeps its controls');
    wiim.state = const OutputState(index: 0);
    await player.onTaskRemoved();
    expect(exits, 1);
    await player.closeSession();
    expect(wiim.stops, 0);
    expect(player.playbackState.value.processingState, AudioProcessingState.idle);
  });

  test('the lock screen close button stops any player and exits, and stays out of the car', () async {
    Iterable<String> custom() => player.playbackState.value.controls
        .where((c) => c.customAction != null)
        .map((c) => c.customAction!.name);
    var exits = 0;
    const position = Duration(seconds: 37);
    player.onExit = () async {
      exits++;
      expect(player.snapshot().position, position);
    };
    final wiim = _Renderer()
      ..state = const OutputState(index: 0, playing: true, position: position)
      ..answer.complete(nativeQueue);
    await restoreWiiM(wiim);
    expect(custom(), ['close']);
    player.carConnected = true;
    expect(custom(), isEmpty);
    player.carConnected = false;
    expect(custom(), ['close']);
    await player.customAction('close');
    expect(wiim.stops, 1);
    expect(exits, 1);
  });

  testWidgets('iOS catches up after a WiiM starts early and keeps its controls in sync', (tester) async {
    final session = _Session();
    createPlayer(keepAlive: session);
    final updates = StreamController<OutputState>.broadcast(sync: true);
    addTearDown(updates.close);
    final wiim = _Renderer(states: updates.stream)
      ..state = const OutputState(index: 0, buffering: true)
      ..answer.complete(nativeQueue);
    await restoreWiiM(wiim);
    expect(player.playbackState.value.speed, 0);
    wiim.report(const OutputState(index: 0, playing: true));
    updates.add(wiim.state);
    final started = player.playbackState.value;
    expect(started.controls[1], MediaControl.pause);
    expect(started.systemActions, containsAll([MediaAction.play, MediaAction.pause, MediaAction.playPause]));

    Future<void> advance([int milliseconds = 1000]) async {
      final step = Duration(milliseconds: milliseconds);
      await tester.pump(step);
      wiim.report(OutputState(index: 0, playing: true, position: wiim.state.position + step));
      updates.add(wiim.state);
    }

    await advance();
    expect(player.playbackState.value, same(started));
    session.playing = true;
    await advance();
    final synced = player.playbackState.value;
    expect(synced.updatePosition, const Duration(seconds: 2));
    expect(synced.speed, 1);
    await advance(250);
    expect(player.playbackState.value, same(synced));
    await advance(750);
    expect(player.playbackState.value.updatePosition, const Duration(seconds: 3));
    player.refreshNowPlaying();
    await advance();
    expect(player.playbackState.value.updatePosition, const Duration(seconds: 4));
    expect(session.recoveries, 0);
    session.playing = false;
    player.refreshNowPlaying();
    await advance(500);
    await advance(500);
    expect(session.recoveries, 1);
    expect(player.playbackState.value.updatePosition, const Duration(seconds: 4));
    session.playing = true;
    await advance();
    expect(player.playbackState.value.updatePosition, const Duration(seconds: 6));
    expect(session.recoveries, 1);
    expectNoTransfer(wiim);
    await player.click();
    expect(wiim.state.playing, isFalse);
    updates.add(wiim.state);
    expect(player.playbackState.value.controls[1], MediaControl.play);
    await player.click();
    expect(wiim.state.playing, isTrue);
    expect(wiim.state.position, const Duration(seconds: 6));
    updates.add(wiim.state);
    session.playing = true;
    for (var second = 7; second <= 37; second++) {
      await advance();
      expect(player.playbackState.value.updatePosition, Duration(seconds: second));
      expect(player.playbackState.value.controls[1], MediaControl.pause);
    }
    player.carConnected = true;
    await advance();
    expect(player.playbackState.value.updatePosition, const Duration(seconds: 37));
    expect(session.recoveries, 1);
    wiim.report(const OutputState(index: 1, playing: true, duration: Duration(minutes: 4)));
    updates.add(wiim.state);
    expect(player.playbackState.value.updatePosition, Duration.zero);
    expect(player.mediaItem.value?.title, nativeQueue[1].item.title);
    expect(player.mediaItem.value?.artUri, nativeQueue[1].item.albumArt);
    player.saveNow();
  });

  testWidgets('returning to a playing WiiM restores iOS controls without a speaker command', (tester) async {
    final session = _Session();
    createPlayer(keepAlive: session);
    final original = _Renderer()
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete(nativeQueue);
    await restoreWiiM(original);
    final updates = StreamController<OutputState>.broadcast(sync: true);
    addTearDown(updates.close);
    final fresh = _Renderer(states: updates.stream)
      ..state = const OutputState(index: 1, playing: true, position: Duration(seconds: 39));
    final reconnected = player.adopt(fresh);
    await tester.pump();
    expect(session.recoveries, 0);
    fresh.answer.complete(nativeQueue);
    expect(await reconnected, isTrue);
    expect(session.recoveries, 1);
    expect(player.mediaItem.value?.title, nativeQueue.last.item.title);
    final before = player.playbackState.value;
    final item = player.mediaItem.value;
    session.playing = true;
    updates.add(fresh.state);
    final restored = player.playbackState.value;
    expect(restored, isNot(same(before)));
    expect(player.mediaItem.value, isNot(same(item)));
    expect(restored.updatePosition, fresh.state.position);
    expect(restored.controls[1], MediaControl.pause);
    updates.add(fresh.state);
    expect(player.playbackState.value, same(restored));
    expect(session.recoveries, 1);
    expectNoTransfer(original);
    expectNoTransfer(fresh);
    player.saveNow();
  });

  testWidgets('iOS offers the current cover again on lock without ticking the car or local queue', (tester) async {
    final updates = StreamController<OutputState>.broadcast(sync: true);
    addTearDown(updates.close);
    createPlayer(updates: updates, keepAlive: _Session());
    await player.playItems(items, 0);
    phone.report(phone.state);
    final state = player.playbackState.value;
    expect(state.playing, isTrue);
    expect(state.systemActions, isNot(contains(MediaAction.playPause)));
    final covers = <Uri?>[];
    final sub = player.mediaItem.listen((item) => covers.add(item?.artUri));
    addTearDown(sub.cancel);
    await tester.pump();
    player.refreshNowPlaying();
    await tester.pump();
    expect(covers, [items.first.albumArt, items.first.albumArt]);
    player.carConnected = true;
    player.refreshNowPlaying();
    await tester.pump();
    expect(covers, hasLength(2));
    expect(player.playbackState.value, same(state));
    expect(phone.loads, 1);
    player.saveNow();
  });

  test('selecting a queue row in the car brings a paused renderer queue to the phone', () async {
    final wiim = _Renderer()
      ..state = const OutputState(index: 0)
      ..answer.complete(nativeQueue);
    await restoreWiiM(wiim);
    expect(await PhonePlayer(player).resume(index: 1), isTrue);
    expect(player.output, same(phone));
    expect(phone.state.index, 1);
    expect(phone.state.playing, isTrue);
    expect(phone.uploaded!.map((e) => e.item), nativeQueue.map((e) => e.item));
  });

  test('editing a restored queue publishes the selected track before playback starts', () async {
    const position = Duration(seconds: 19);
    player.restore(QueueSnapshot(outputId: phone.id, entries: carQueue, index: 1, position: position));
    await player.moveQueueItem(0, 1);
    expect(player.playbackState.value.queueIndex, 0);
    expect(player.mediaItem.value?.title, 'WiiM');
    await player.moveQueueItem(1, 0);
    expect(player.playbackState.value.queueIndex, 1);
    await player.removeQueueItemAt(0);
    expect(player.playbackState.value.queueIndex, 0);
    expect(player.snapshot().position, position);
    await player.addToQueue([items.first]);
    await player.removeQueueItemAt(0);
    expect(player.mediaItem.value?.title, 'Phone');
    expect(player.snapshot().position, Duration.zero);
    expect(player.hasPendingQueue, isTrue);
    expect(phone.loads, 0);
  });

  for (final playing in [true, false]) {
    test('a phone with no queue leaves a ${playing ? 'playing' : 'paused'} native WiiM queue alone', () async {
      final wiim = _Renderer()
        ..state = OutputState(index: 1, playing: playing, position: const Duration(seconds: 42))
        ..answer.complete(nativeQueue);
      await player.switchOutput(wiim);
      expect(wiim.uploaded, isNull);
      expect(wiim.includeStopped, isNull);
      expect(player.queue.value, isEmpty);
      expect(player.playbackState.value.queueIndex, isNull);
      expect(player.playbackState.value.playing, isFalse);
      expect(player.mediaItem.value, isNull);
      expect(player.positions.value, Duration.zero);
      await player.play();
      expectNoTransfer(wiim);
    });
  }

  for (final strategy in QueueStrategy.values) {
    test('$strategy only requests caching for playback from the Minstrel queue', () async {
      final updates = StreamController<OutputState>.broadcast(sync: true);
      addTearDown(updates.close);
      final played = <QueueEntry>[];
      player.onPlayed = played.add;
      final renderer = _Renderer(strategy: strategy, states: updates.stream);
      if (strategy != QueueStrategy.avTransport) {
        renderer
          ..importedQueue = true
          ..state = const OutputState(index: 1, playing: true)
          ..answer.complete(nativeQueue);
      } else {
        renderer.answer.complete(null);
      }
      await player.switchOutput(renderer);
      updates.add(renderer.state);
      expect(player.playbackState.value.playing, renderer.importedQueue && strategy != QueueStrategy.wiim);
      expect(played, isEmpty);

      // Start the same track from Minstrel on the very same output.
      await player.playItems(items, 0);
      updates.add(renderer.state);
      updates.add(renderer.state);
      expect(played.single.resource.uri, carQueue.first.resource.uri);
    });
  }

  for (final imported in [true, false]) {
    test('a matching OpenHome queue retains its cache policy after restart (imported: $imported)', () async {
      final first = _Renderer(strategy: QueueStrategy.openHome)
        ..importedQueue = imported
        ..state = const OutputState(index: 1, playing: true)
        ..answer.complete(nativeQueue);
      await player.switchOutput(first);
      final saved = QueueSnapshot.decode(player.snapshot().encode())!;
      player.saveNow();
      createPlayer();
      player.restore(saved);
      final played = <QueueEntry>[];
      player.onPlayed = played.add;
      final next = _Renderer(strategy: QueueStrategy.openHome)
        ..state = first.state
        ..answer.complete(saved.entries);
      expect(await player.adopt(next), isTrue);
      expect(played, imported ? isEmpty : hasLength(1));
    });
  }

  test('moving a followed OpenHome queue to the phone enables caching', () async {
    final updates = StreamController<OutputState>.broadcast(sync: true);
    addTearDown(updates.close);
    createPlayer(updates: updates);
    final played = <QueueEntry>[];
    player.onPlayed = played.add;
    final wiim = _Renderer(strategy: QueueStrategy.openHome)
      ..importedQueue = true
      ..state = const OutputState(index: 1, playing: true)
      ..answer.complete(nativeQueue);
    await player.switchOutput(wiim);
    expect(player.playbackState.value.playing, isTrue);
    expect(played, isEmpty);

    await player.switchOutput(phone);
    updates.add(phone.state);
    updates.add(phone.state);
    expect(played.single.resource.uri, nativeQueue[1].resource.uri);
  });

  for (final native in [true, false]) {
    test('a playing phone hands off to a WiiM playing ${native ? 'its native queue' : 'HDMI'}', () async {
      const position = Duration(seconds: 19);
      await player.playItems(items, 1);
      phone.state = const OutputState(index: 1, playing: true, position: position);
      final wiim = _Renderer()..answer.complete(native ? nativeQueue : null);
      if (native) wiim.state = const OutputState(index: 0, playing: true);
      await player.switchOutput(wiim);
      expect(player.output, same(wiim));
      expect(phone.state.index, -1);
      expect(wiim.loads, 1);
      expect(wiim.confirmationRequested, isTrue);
      expect(wiim.uploaded!.map((entry) => entry.item.title), ['Phone', 'WiiM']);
      expect(wiim.state.index, 1);
      expect(wiim.state.position, position);
      expect(wiim.state.playing, isTrue);
    });
  }

  for (final saved in [false, true]) {
    for (final destination in ['same iPhone', 'WiiM on HDMI', 'WiiM with a paused queue', 'WiiM with a stopped queue']) {
      test('Play resumes a ${saved ? 'saved' : 'paused'} car queue on the $destination at the car position', () async {
        const position = Duration(minutes: 2, seconds: 19);
        if (saved) {
          player.restore(QueueSnapshot(outputId: phone.id, entries: carQueue, index: 1, position: position));
        } else {
          await player.playItems(items, 1);
          phone.state = const OutputState(index: 1, playing: true, position: position);
          await player.pause();
        }
        _Output target = phone;
        if (destination != 'same iPhone') {
          final stopped = destination == 'WiiM with a stopped queue';
          final wiim = _Renderer(stoppedQueue: stopped)..answer.complete(destination == 'WiiM on HDMI' ? null : nativeQueue);
          await player.switchOutput(wiim);
          expectCarQueueReady(wiim, position);
          target = wiim;
        }
        expect(player.snapshot().position, position);
        await player.play();
        expect(target.uploaded!.map((entry) => entry.item.title), ['Phone', 'WiiM']);
        expect(target.state.index, 1);
        expect(target.state.position, position);
        expect(target.state.playing, isTrue);
      });
    }
  }

  for (final reconnect in ['rediscovery', 'reselection', 'app restart']) {
    test('a paused car queue stays ready over a playing home album through $reconnect', () async {
      const position = Duration(minutes: 2, seconds: 19);
      final home = didl([track('home', 'Home album track')]).cast<DidlItem>().single;
      _Renderer playingAtHome() => _Renderer()
        ..state = const OutputState(index: 0, playing: true, position: Duration(seconds: 42))
        ..answer.complete([QueueEntry(home, home.resources.first)]);

      await player.playItems(items, 1);
      phone.state = const OutputState(index: 1, playing: true, position: position);
      await player.pause();
      final first = playingAtHome();
      await player.switchOutput(first);
      expectCarQueueReady(first, position);
      if (reconnect == 'app restart') {
        final saved = QueueSnapshot.decode(player.snapshot().encode())!;
        expect(saved.awaitingPlay, isTrue);
        player.saveNow();
        createPlayer();
        player.restore(saved);
      }

      final fresh = playingAtHome();
      if (reconnect == 'reselection') {
        await player.switchOutput(fresh);
      } else {
        expect(await player.adopt(fresh), isTrue);
      }
      expectCarQueueReady(fresh, position);
      expectNoTransfer(first);
      await player.play();
      expect(fresh.loads, 1);
      expect(fresh.plays, 0);
      expect(fresh.uploaded!.map((entry) => entry.item.title), ['Phone', 'WiiM']);
      expect(fresh.state.index, 1);
      expect(fresh.state.position, position);
      expect(fresh.state.playing, isTrue);
      expect(player.snapshot().awaitingPlay, isFalse);
    });
  }

  for (final restored in [false, true]) {
    test('a ${restored ? 'saved WiiM session' : 'phone with no queue'} does not import a stopped external queue', () async {
      final wiim = _Renderer(stoppedQueue: true)
        ..state = restored ? OutputState.idle : const OutputState(index: 0, position: Duration(seconds: 11))
        ..answer.complete(restored ? null : nativeQueue);
      if (restored) {
        player.restore(QueueSnapshot(outputId: wiim.id, entries: carQueue, index: 1, position: Duration.zero));
        expect(await player.adopt(wiim), isTrue);
      } else {
        await player.switchOutput(wiim);
      }
      expect(wiim.includeStopped, restored ? isFalse : isNull);
      expect(player.output, same(wiim));
      expect(player.queue.value.map((m) => m.title), restored ? ['Phone', 'WiiM'] : isEmpty);
      expect(player.playbackState.value.queueIndex, restored ? 1 : null);
      expect(player.positions.value, Duration.zero);
      expect(player.lastPlayedOnRenderer, restored);
      expectNoTransfer(wiim);
    });
  }

  for (final remote in [false, true]) {
    test('paused skips wait for Play on the ${remote ? 'renderer' : 'phone'}', () async {
      final updates = StreamController<OutputState>.broadcast(sync: true);
      addTearDown(updates.close);
      createPlayer(updates: remote ? null : updates);
      if (remote) await player.switchOutput(_Renderer(updates: updates)..answer.complete(null));
      final tracks = didl([track('1', 'First'), track('2', 'Second'), track('3', 'Third')]).cast<DidlItem>();
      await player.playItems(tracks, 1);
      expect(player.queue.value.map((t) => t.title), ['First', 'Second', 'Third']);
      expect(player.output.state.index, 1);
      final out = player.output as _Output;
      void pausedAt(Duration position) {
        final state = OutputState(index: 1, paused: true, position: position);
        out.report(state);
      }

      void expectPaused(int index) {
        expect(player.snapshot().index, index);
        expect(player.snapshot().position, Duration.zero);
        expect(player.mediaItem.value!.title, tracks[index].title);
        expect(player.playbackState.value.queueIndex, index);
        expect(player.playbackState.value.playing, isFalse);
        expect(player.playbackState.value.updatePosition, Duration.zero);
        expect(player.playbackState.value.controls, contains(MediaControl.play));
        expect(out.plays, 0);
        if (remote) expect(out.state.index, 1);
      }

      pausedAt(const Duration(milliseconds: 3001));
      await player.skipToPrevious();
      expectPaused(1);
      await player.skipToPrevious();
      expectPaused(0);
      await player.skipToNext();
      expectPaused(1);
      await player.skipToNext();
      expectPaused(2);
      await player.play();
      expect(out.state.index, 2);
      expect(out.state.playing, isTrue);
      pausedAt(const Duration(seconds: 3));
      await player.skipToPrevious();
      expect(player.snapshot().index, 0);
      expect(out.state.playing, isFalse);
    });

    test('a stopped ${remote ? 'renderer' : 'phone'} still starts on Previous and Next', () async {
      if (remote) await player.switchOutput(_Renderer()..answer.complete(null));
      await player.playItems(items, 1);
      final out = player.output as _Output;
      await player.stop();
      await player.skipToPrevious();
      expect(out.state.index, 0);
      expect(out.state.playing, isTrue);
      await player.stop();
      await player.skipToNext();
      expect(out.state.index, 1);
      expect(out.state.playing, isTrue);
    });
  }

  test('advancing between queue entries with the same stream URL updates the displayed title', () async {
    final statuses = StreamController<OutputState>(sync: true);
    addTearDown(statuses.close);
    final resource = items.first.resources.first;
    final shared = [for (final item in items) QueueEntry(item, resource)];
    final wiim = _Renderer(states: statuses.stream)
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete(shared);
    await restoreWiiM(wiim, entries: shared);
    expect(player.mediaItem.value?.title, 'Phone');
    wiim.state = const OutputState(index: 1, playing: true);
    statuses.add(wiim.state);
    expect(player.playbackState.value.queueIndex, 1);
    expect(player.mediaItem.value?.id, resource.uri.toString());
    expect(player.mediaItem.value?.title, 'WiiM');
  });

  test('a playing phone queue transfers to an idle AVTransport output', () async {
    await player.playItems(items, 1);
    final out = _Renderer(strategy: QueueStrategy.avTransport)..answer.complete(null);
    await player.switchOutput(out);
    expect(out.reading.isCompleted, isTrue);
    expect(out.uploaded!.map((e) => e.item.title), ['Phone', 'WiiM']);
    expect(out.state.index, 1);
  });

  test('an unreadable AVTransport output leaves the phone selected', () async {
    final out = _Renderer(strategy: QueueStrategy.avTransport, unreachable: true);
    await player.switchOutput(out);
    expect(player.pendingRenderer.value, same(out.renderer));
    expect(player.output, same(phone));
    expect(out.releases, 1);
  });

  for (final playing in [true, false]) {
    test('a deferred WiiM selection uses the current queue of a ${playing ? 'playing' : 'paused'} phone', () async {
      await player.playItems(items, 1);
      final wiim = _Renderer(unreachable: true);
      await player.switchOutput(wiim);
      expect(player.output, same(phone));
      expect(player.pendingRenderer.value, same(wiim.renderer));
      expect(phone.state.playing, isTrue);
      expect(phone.state.index, 1);
      expect(player.hasPendingQueue, isFalse);
      expect(wiim.releases, 1);
      expect(wiim.uploaded, isNull);

      const position = Duration(seconds: 37);
      const afterUpload = Duration(seconds: 41);
      await player.playItems(items.reversed.toList(), 0);
      final fresh = _Renderer()..onLoad = () async {
        phone.state = const OutputState(index: 0, playing: true, position: afterUpload);
      };
      final retry = player.adopt(fresh);
      await fresh.reading.future;
      phone.state = OutputState(index: 0, playing: playing, position: position);
      fresh.answer.complete(null);
      expect(await retry, isTrue);
      expect(player.output, same(fresh));
      expect(player.pendingRenderer.value, isNull);
      expect(phone.state.index, -1);
      expect(player.hasPendingQueue, !playing);
      expect(player.queue.value.map((m) => m.title), ['WiiM', 'Phone']);
      expect(player.snapshot().index, 0);
      expect(player.snapshot().position, playing ? afterUpload : position);
      expect(fresh.state.playing, playing);
      expect(fresh.loads, playing ? 1 : 0);
      if (playing) {
        expect(fresh.confirmationRequested, isTrue);
        expect(fresh.uploaded!.map((e) => e.item.title), ['WiiM', 'Phone']);
      }
    });
  }

  test('a lost connection before Play retries the selection with the phone still playing', () async {
    await player.playItems(items, 1);
    final first = _Renderer()
      ..answer.complete(null)
      ..onLoad = () async => throw ClientException('Queue upload disconnected');
    await player.switchOutput(first);
    expect(player.pendingRenderer.value, same(first.renderer));
    expect(player.output, same(phone));
    expect(phone.state.playing, isTrue);
    final restored = _Renderer()..answer.complete(null);
    expect(await player.adopt(restored), isTrue);
    expect(restored.loads, 1);
    expect(player.output, same(restored));
    expect(player.pendingRenderer.value, isNull);
  });

  test('a lost Play reply after a deferred WiiM start keeps both the phone and reconnect active', () async {
    await player.playItems(items, 1);
    await player.switchOutput(_Renderer(unreachable: true));
    final sent = Completer<void>();
    final acknowledgement = Completer<void>();
    final fresh = _Renderer()..answer.complete(null);
    fresh.onLoad = () {
      fresh.pendingHandoff = WiiMHandoff(fresh.uploaded!.asMap(), 1);
      sent.complete();
      return acknowledgement.future;
    };
    final retry = player.adopt(fresh);
    await sent.future;
    expect(player.output, same(phone));
    expect(phone.state.playing, isTrue);
    acknowledgement.completeError(TimeoutException('PlayQueueWithIndex'));
    expect(await retry, isFalse);
    expect(phone.state.playing, isTrue);
    expect(phone.state.index, 1);
    expect(player.output, same(phone));
    expect(player.pendingRenderer.value?.udn, fresh.id);
    expect(fresh.loads, 1);
    final next = _Renderer()..answer.complete(null);
    expect(await player.adopt(next), isFalse);
    expect(next.probed, same(fresh.pendingHandoff));
    expectNoTransfer(next);
  });

  group('after an unconfirmed WiiM handoff', () {
    late _Renderer attempted;

    setUp(() async {
      await player.playItems(items, 1);
      attempted = _Renderer()..answer.complete(null);
      attempted.onLoad = () async {
        attempted.pendingHandoff = WiiMHandoff(attempted.uploaded!.asMap(), 1);
        throw TimeoutException('PlayQueueWithIndex');
      };
      await player.switchOutput(attempted);
      expect(attempted.loads, 1);
      expect(player.output, same(phone));
      expect(phone.state.playing, isTrue);
      expect(player.pendingRenderer.value?.udn, attempted.id);
    });

    test('repeated silence keeps the phone playing until the uploaded occurrence is confirmed', () async {
      for (var i = 0; i < 2; i++) {
        final silent = _Renderer(unreachable: true);
        expect(await player.adopt(silent), isFalse);
        expect(silent.probed, same(attempted.pendingHandoff));
        expectNoTransfer(silent);
        expect(silent.releases, 1);
        expect(player.output, same(phone));
        expect(phone.state.playing, isTrue);
        expect(player.pendingRenderer.value?.udn, attempted.id);
      }

      final fresh = _Renderer()..state = const OutputState(index: 0, playing: true);
      final retry = player.adopt(fresh);
      await fresh.reading.future;
      const position = Duration(seconds: 43);
      phone.state = const OutputState(index: 1, playing: true, position: position);
      fresh.answer.complete(attempted.uploaded!.reversed.toList());
      expect(await retry, isTrue);
      expect(fresh.probed, same(attempted.pendingHandoff));
      expect(fresh.loads, 0);
      expect(fresh.plays, 0);
      expect(fresh.seeks, [position]);
      expect(player.output, same(fresh));
      expect(player.queue.value.map((m) => m.title), ['WiiM', 'Phone']);
      expect(player.playbackState.value.queueIndex, 0);
      expect(player.mediaItem.value?.title, 'WiiM');
      expect(player.positions.value, position);
      expect(phone.state.index, -1);
      expect(player.pendingRenderer.value, isNull);
    });

    for (final matched in [false, true]) {
      test('a refused seek ${matched ? 'stops the duplicate' : 'leaves a replacement source playing'} after rechecking', () async {
        phone.state = const OutputState(index: 1, playing: true, position: Duration(seconds: 19));
        final order = attempted.uploaded!.reversed.toList();
        var rechecked = false;
        final fresh = _Renderer()
          ..state = const OutputState(index: 0, playing: true)
          ..answer.complete(order)
          ..seekError = UpnpActionException('Seek', code: 710)
          ..onRecheck = () {
            rechecked = true;
            return matched ? order : null;
          };
        expect(await player.adopt(fresh), isFalse);
        expect(rechecked, isTrue);
        expect(fresh.stops, matched ? 1 : 0);
        expect(fresh.loads, 0);
        expect(fresh.plays, 0);
        expect(player.output, same(phone));
        expect(phone.state.playing, isTrue);
        expect(player.pendingRenderer.value, isNull);
      });
    }

    test('an unconfirmed source keeps playing untouched', () async {
      final otherSource = _Renderer()
        ..state = const OutputState(index: 0, playing: true)
        ..answer.complete(null);
      expect(await player.adopt(otherSource), isFalse);
      expect(otherSource.probed, same(attempted.pendingHandoff));
      expectNoTransfer(otherSource);
      expect(player.output, same(phone));
      expect(phone.state.playing, isTrue);
      expect(player.mediaItem.value?.title, 'WiiM');
    });

    for (final leave in [false, true]) {
      test('a late read after ${leave ? 'choosing another output' : 'disconnecting'} cannot take over', () async {
        final fresh = _Renderer()..state = const OutputState(index: 0, playing: true);
        final retry = player.adopt(fresh);
        await fresh.reading.future;
        final selected = leave ? _Output('other') : phone;
        await player.switchOutput(selected);
        fresh.answer.complete(leave ? attempted.uploaded!.reversed.toList() : null);
        expect(await retry, isFalse);
        expect(fresh.probed, same(attempted.pendingHandoff));
        expectNoTransfer(fresh, stops: leave ? 1 : 0);
        expect(fresh.releases, 1);
        expect(player.output, same(selected));
        expect(selected.state.playing, isTrue);
        expect(player.pendingRenderer.value, isNull);
      });
    }

    for (final skip in [false, true]) {
      for (final matched in [false, true]) {
        test('${skip ? 'Skip' : 'Pause'} during a read ${matched ? 'stops the confirmed duplicate' : 'leaves unrelated playback alone'}', () async {
          final fresh = _Renderer()..state = const OutputState(index: 0, playing: true);
          final retry = player.adopt(fresh);
          await fresh.reading.future;
          if (skip) {
            await player.skipToQueueItem(0);
          } else {
            await player.pause();
          }
          fresh.answer.complete(matched ? attempted.uploaded!.reversed.toList() : null);
          expect(await retry, isFalse);
          expect(fresh.loads, 0);
          expect(fresh.seeks, isEmpty);
          expect(fresh.stops, matched ? 1 : 0);
          expect(player.output, same(phone));
          expect(phone.state.index, skip ? 0 : 1);
          expect(phone.state.playing, skip);
        });
      }
    }
  });

  test('only playback of our own queue supersedes a paused selection', () async {
    final updates = StreamController<OutputState>.broadcast(sync: true);
    addTearDown(updates.close);
    const paused = OutputState(index: 0, paused: true, position: Duration(seconds: 42));
    final wiim = _Renderer(updates: updates)..state = paused..answer.complete(nativeQueue);
    await restoreWiiM(wiim);
    await player.skipToNext();
    wiim.report(paused);
    expect(player.mediaItem.value!.title, 'Phone');
    expect(player.positions.value, Duration.zero);
    expect(player.snapshot().awaitingPlay, isTrue);
    expectNoTransfer(wiim);
    wiim.report(const OutputState(index: 0, playing: true, position: Duration(seconds: 43)));
    expect(player.mediaItem.value!.title, 'WiiM');
    expect(player.positions.value.inSeconds, 43);
    expect(player.playbackState.value.playing, isTrue);
    expect(player.snapshot().awaitingPlay, isFalse);
    wiim.report(paused);
    await player.skipToNext();
    wiim.report(const OutputState(index: 0, paused: true, position: Duration(seconds: 69)));
    expect(player.mediaItem.value!.title, 'WiiM');
    expect(player.positions.value.inSeconds, 69);
    wiim.report(paused);
    await player.skipToNext();
    wiim.report(const OutputState(detachedIndex: 0, position: Duration(seconds: 42)));
    expect(player.lastPlayedOnRenderer, isTrue);
    expect(player.snapshot().entries, nativeQueue);
    expect(player.positions.value.inSeconds, 42);
    expectNoTransfer(wiim);
  });

  test('a WiiM track change keeps the iOS session and lock screen clock running', () async {
    final session = _Session();
    createPlayer(keepAlive: session);
    final device = _PollingWiiM();
    final out = RendererOutput(device);
    addTearDown(out.dispose);
    const limit = Duration(seconds: 2);
    await out.load(nativeQueue, 0);
    await out.states.firstWhere((s) => s.playing).timeout(limit);
    await restoreWiiM(_Renderer(states: out.states)
      ..state = out.state
      ..answer.complete(nativeQueue));
    expect(player.playbackState.value.playing, isTrue);
    expect(session.requested, isTrue);
    session.playing = true; // The simulated iOS player is now ready.
    device.currentId = 2;
    device.pending.addAll(const [
      PlaylistPoll(TransportState.transitioning, Duration.zero, null, currentId: -1, trackConfirmed: false),
      PlaylistPoll(TransportState.stopped, Duration.zero, null, currentId: 2),
    ]);
    final next = await player.playbackState.firstWhere((s) => s.queueIndex == 1).timeout(limit);
    expect(session.playing, isTrue);
    expect(player.mediaItem.value?.title, nativeQueue.last.item.title);
    expect(next.controls[1], MediaControl.pause);
    expect(next.updatePosition, Duration.zero);
    device.position = const Duration(seconds: 1);
    await player.playbackState.firstWhere((s) => s.updatePosition == device.position).timeout(limit);
    device.transportState = TransportState.stopped;
    final end = await player.playbackState.firstWhere((s) => !s.playing).timeout(limit);
    expect(session.playing, isFalse);
    expect(end.processingState, AudioProcessingState.completed);
  });

  for (final (duration, saved, replay) in const [
    (Duration(seconds: 387), Duration(seconds: 387), true),
    (Duration(seconds: 387, milliseconds: 600), Duration(seconds: 387), true),
    (Duration(seconds: 387), Duration(seconds: 388), true),
    (Duration(seconds: 387), Duration(seconds: 386, milliseconds: 900), false),
    (null, Duration(seconds: 159), false),
  ]) {
    test('one Play ${replay ? 'restarts' : 'resumes'} the last WiiM track ($saved of ${duration ?? 'unknown'})', () async {
      final device = _PollingWiiM();
      final out = RendererOutput(device);
      addTearDown(out.dispose);
      final last = didl([track('last', 'Digital Mass', duration: duration)]).single as DidlItem;
      final entries = [...nativeQueue, QueueEntry(last, last.resources.first)];
      final snapshot = QueueSnapshot(outputId: out.id, entries: entries, index: entries.length - 1, position: saved);
      player.restore(QueueSnapshot.decode(snapshot.encode()));
      expect(await player.adopt(out), isTrue);
      expect(player.lastPlayedOnRenderer, isTrue);
      expect(player.positions.value, saved);
      expect(device.uploads, isEmpty);

      await player.play();
      final playing = await player.playbackState.firstWhere((s) => s.playing).timeout(const Duration(seconds: 2));
      expect(playing.queueIndex, entries.length - 1);
      expect(device.seeks, [if (!replay) saved]);
      expect(playing.updatePosition, replay ? Duration.zero : saved);
      expect(device.uploads.single.map((e) => e.item.title), entries.map((e) => e.item.title));
      expect(player.mediaItem.value!.title, 'Digital Mass');
      expect(player.lastPlayedOnRenderer, isFalse);
    });
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    test('opening Minstrel on $platform leaves Connect alone until our track plays, including after Pause', () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const channel = MethodChannel('org.minstrelplayer/volume');
      const changes = MethodChannel('org.minstrelplayer/volume/changes');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final phoneWrites = <double>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'get') return 0.6;
        if (call.method == 'set') phoneWrites.add(call.arguments as double);
        return null;
      });
      messenger.setMockMethodCallHandler(changes, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(changes, null);
      });

      const limit = Duration(seconds: 2);
      final device = _PollingWiiM()..externalInput = true;
      final out = RendererOutput(device);
      addTearDown(out.dispose);
      Future<void> sideButtons(int level) async {
        if (platform == TargetPlatform.iOS) {
          await messenger.handlePlatformMessage(changes.name, changes.codec.encodeSuccessEnvelope(level / 100), null);
        } else {
          await player.androidSetRemoteVolume(level);
        }
        await pumpEventQueue();
      }

      Future<void> waitForState(bool Function(OutputState) matches) async {
        await out.states.firstWhere(matches).timeout(limit);
        await pumpEventQueue(); // Also deliver the platform channel callbacks.
      }

      player.restore(QueueSnapshot(outputId: out.id, entries: nativeQueue, index: 1, position: Duration.zero));
      expect(await player.adopt(out), isTrue);
      await pumpEventQueue();
      expect(out.volumeLevel, 15);
      await sideButtons(75);
      expect(device.writes, isEmpty);
      expect(phoneWrites, isEmpty);
      expect(device.wifiRequests, 0);

      device.nativePlaying = false;
      await player.play();
      await waitForState((s) => s.playing);
      expect(device.writes, isEmpty); // A stale UPnP PLAYING alone is insufficient.
      expect(phoneWrites, isEmpty);
      device.nativePlaying = true;
      await waitForState((_) => out.followsVolume);
      expect(device.writes, isEmpty); // The speaker keeps its own level.
      expect(phoneWrites, platform == TargetPlatform.iOS ? [0.15] : isEmpty);
      await sideButtons(19);
      expect(device.writes, [19]);
      await player.pause();
      device.level = 12;
      await out.readVolume();
      await waitForState((s) => s.paused);
      expect(device.writes, [19]);
      await player.play();
      await waitForState((s) => s.playing);
      expect(device.writes, [19]); // Turned down elsewhere: Play doesn't turn it back up.
      phoneWrites.clear();
      device.externalInput = true;
      RendererRecovery(_Registry(), player).resumed();
      await sideButtons(70);
      await player.playbackState.firstWhere((s) => !s.playing).timeout(limit);
      await pumpEventQueue();
      expect(player.lastPlayedOnRenderer, isTrue);
      expect(device.writes, [19]);
      expect(phoneWrites, isEmpty);
    });
  }

  test('reattaching to a matching playing queue is passive until a manual adjustment or Play', () async {
    final device = _PollingWiiM();
    for (final (i, entry) in nativeQueue.indexed) {
      device.playlist.add(PlaylistEntry(i + 1, entry.resource.uri, entry.didl));
    }
    final out = RendererOutput(device);
    addTearDown(out.dispose);
    player.restore(QueueSnapshot(outputId: out.id, entries: nativeQueue, index: 0, position: Duration.zero));
    expect(await player.adopt(out), isTrue);
    expect(out.state.playing, isTrue);
    device.position = const Duration(seconds: 5);
    await out.states.firstWhere((s) => s.position == device.position).timeout(const Duration(seconds: 2));
    expect(out.followsVolume, isFalse);
    expect(device.writes, isEmpty);
    out.setVolume(18);
    await pumpEventQueue();
    expect(device.writes, [18]);
  });

  test('starting playback never sets the WiiM volume, also with the control turned off', () async {
    final device = _PollingWiiM('other')..level = 9;
    final out = RendererOutput(device);
    addTearDown(out.dispose);
    addTearDown(() => RendererOutput.volumeOff.value = const {});
    await out.load(nativeQueue, 0);
    await out.states.firstWhere((s) => s.playing).timeout(const Duration(seconds: 2));
    expect(device.writes, isEmpty);
    await out.pause();
    RendererOutput.volumeOff.value = {out.id};
    device.level = 17;
    await out.play();
    await out.states.firstWhere((s) => s.playing).timeout(const Duration(seconds: 2));
    expect(device.writes, isEmpty);
  });

  for (final refused in [false, true]) {
    final when = refused ? 'after a refused switch' : 'on the first tap';
    test('WiiM Play switches to Wi-Fi and resumes the frozen track $when', () async {
      const saved = Duration(seconds: 43);
      const limit = Duration(seconds: 2);
      final device = _PollingWiiM()..position = saved;
      final out = RendererOutput(device);
      addTearDown(out.dispose);
      player.restore(QueueSnapshot(outputId: out.id, entries: nativeQueue, index: 1, position: Duration.zero));
      expect(await player.adopt(out), isTrue);
      await player.play();
      await player.playbackState.firstWhere((s) => s.playing).timeout(limit);

      // The TV reports PLAYING and the old track with an unrelated clock.
      device
        ..externalInput = true
        ..position = const Duration(minutes: 5);
      await player.playbackState.firstWhere((s) => !s.playing).timeout(limit);
      expect(player.lastPlayedOnRenderer, isTrue);
      expect(player.positions.value, saved);
      expect(device.transportState, TransportState.playing);
      expect(device.uploads, hasLength(1));
      expect(device.wifiRequests, 0);

      if (refused) {
        // If the speaker ignores the request, never seek the TV.
        device.acceptWifi = false;
        await player.play().timeout(limit);
        expect(device.wifiRequests, 1);
        expect(device.seeks, isEmpty);
        final parked = QueueSnapshot.decode(player.snapshot().encode())!;
        expect(parked.lastPlayedOnRenderer, isTrue);
        expect(parked.index, 1);
        expect(parked.position, saved);
        device.acceptWifi = true;
      }
      await player.play().timeout(limit);
      expect(device.wifiRequests, refused ? 2 : 1);
      expect(device.externalInput, isFalse);
      expect(device.uploads, [nativeQueue, if (refused) nativeQueue, nativeQueue]);
      expect(device.currentId, 2);
      expect(device.seeks, [saved]);
      expect(player.playbackState.value.playing, isTrue);
    });
  }

  test('resuming a WiiM queue never publishes the temporary start of the track', () async {
    final device = _PollingWiiM();
    final out = RendererOutput(device);
    addTearDown(out.dispose);
    final states = <OutputState>[];
    final sub = out.states.where((s) => s.index >= 0).listen(states.add);
    addTearDown(sub.cancel);
    const saved = Duration(minutes: 2, seconds: 39, milliseconds: 300);
    await out.load(nativeQueue, 1, position: saved);
    expect(device.seeks, [saved]);
    await out.states.skip(1).first;
    expect(states.first.buffering, isTrue);
    expect(states.any((s) => s.playing), isTrue);
    expect(states.map((s) => s.position), everyElement(saved));
    device.position = const Duration(seconds: 159);
    await out.states.skip(1).first;
    expect(out.state.position, saved);
    device.position = const Duration(seconds: 160);
    await out.states.firstWhere((s) => s.position == device.position);
    await out.pause();
    expect(out.state.paused, isTrue);
    await out.playSelection(0, Duration.zero);
    final next = await out.states.firstWhere((s) => s.playing && s.index == 0);
    expect(device.jumps, [0]);
    expect(next.position, Duration.zero);
  });

  test('a new seek, another track or an ignored WiiM seek releases the saved position', () async {
    final device = _PollingWiiM();
    final out = RendererOutput(device);
    addTearDown(out.dispose);
    const saved = Duration(minutes: 2);
    for (final change in ['seek', 'track', 'timeout']) {
      await out.load(nativeQueue, 0, position: saved);
      expect(out.state.position, saved);
      if (change == 'seek') await out.seek(Duration.zero);
      if (change == 'track') device.currentId = 2;
      final released = await out.states.firstWhere((s) => s.position == Duration.zero);
      expect(released.index, change == 'track' ? 1 : 0, reason: change);
    }
  });

  test('a WiiM takeover freezes the last track, retires system controls and waits for Play after restart', () async {
    final session = _Session();
    createPlayer(keepAlive: session);
    final updates = StreamController<OutputState>.broadcast(sync: true);
    addTearDown(updates.close);
    const position = Duration(milliseconds: 43210);
    final wiim = _Renderer(states: updates.stream)
      ..state = const OutputState(index: 1, playing: true, position: position)
      ..answer.complete(nativeQueue);
    await restoreWiiM(wiim);
    session.playing = true;
    final original = player.mediaItem.value!;
    final saved = <QueueSnapshot>[];
    player.onSnapshot = saved.add;
    wiim.report(const OutputState(detachedIndex: 1, position: position));
    updates.add(wiim.state);
    expect(session.playing, isFalse);
    expect(player.lastPlayedOnRenderer, isTrue);
    expect(player.playbackState.value.playing, isFalse);
    expect(player.playbackState.value.processingState, AudioProcessingState.idle);
    expect(player.playbackState.value.controls, isEmpty);
    expect(player.playbackState.value.systemActions, isEmpty);
    expect(player.playbackState.value.errorMessage, isNull);
    expect(player.positions.value, position);
    expect(player.mediaItem.value, same(original));
    expect(saved.last.index, 1);
    expect(saved.last.position, position);
    expect(saved.last.awaitingPlay, isTrue);
    expect(await player.pruneQueue((_) => false), 0);
    expect(player.queue.value.map((t) => t.title), ['WiiM', 'Phone']);
    await player.skipToQueueItem(0);
    await player.seek(Duration.zero);
    await player.pause();
    await player.stop();
    expectNoTransfer(wiim);
    expect(player.snapshot().position, position);
    player.saveNow();
    createPlayer();
    player.restore(QueueSnapshot.decode(saved.last.encode()), deferOutput: true);
    final deferred = player.snapshot();
    expect(deferred.outputId, wiim.id);
    expect(deferred.awaitingPlay, isTrue);
    expect(deferred.lastPlayedOnRenderer, isTrue);
    player.saveNow();
    createPlayer();
    player.restore(QueueSnapshot.decode(deferred.encode()));
    final next = _Renderer()..answer.complete(carQueue);
    expect(await player.adopt(next), isTrue);
    expect(next.includeStopped, isNull);
    expectNoTransfer(next);
    expect(player.lastPlayedOnRenderer, isTrue);
    expect(player.mediaItem.value!.title, original.title);
    expect(player.mediaItem.value!.artUri, original.artUri);
    expect(player.mediaItem.value!.extras!['format'], original.extras!['format']);
    expect(player.positions.value, position);
    await player.offerModes(true);
    await player.toggleShuffle();
    await player.cycleRepeat();
    expect(player.shuffled, isTrue);
    expect(player.repeat, QueueRepeat.all);
    expect(player.mediaItem.value!.title, original.title);
    expect(player.positions.value, position);
    await player.toggleShuffle();
    const chosen = Duration(minutes: 2, seconds: 39);
    await player.seek(chosen, fromPlayer: true);
    expect(player.positions.value, chosen);
    expect(player.snapshot().position, chosen);
    expectNoTransfer(next);
    await player.play();
    expect(next.loads, 1);
    expect(next.uploaded!.map((e) => e.item.title), ['WiiM', 'Phone']);
    expect(next.state.index, 1);
    expect(next.state.position, chosen);
    expect(player.lastPlayedOnRenderer, isFalse);
    expect(player.snapshot().awaitingPlay, isFalse);
  });

  for (final stopped in [false, true]) {
    test('a deferred WiiM restore keeps the queue and follows only an active session (stopped: $stopped)', () async {
      const position = Duration(seconds: 42);
      final wiim = _Renderer(stoppedQueue: stopped)
        ..state = stopped ? OutputState.idle : const OutputState(index: 0, playing: true, position: Duration(seconds: 56))
        ..answer.complete(nativeQueue);
      player.restore(QueueSnapshot(outputId: wiim.id, entries: nativeQueue, index: 1, position: position),
          deferOutput: true);
      expect(player.restoredOutputId, isNull);
      expect(await player.pruneQueue((_) => false), 0);
      final saved = player.snapshot();
      expect(saved.outputId, wiim.id);
      expect(saved.entries, nativeQueue);
      player.saveNow();
      createPlayer();
      player.restore(QueueSnapshot.decode(saved.encode()), outputId: wiim.id);
      expect(await player.adopt(wiim), isTrue);
      expect(player.lastPlayedOnRenderer, stopped);
      expect(player.playbackState.value.playing, !stopped);
      expect(player.playbackState.value.queueIndex, stopped ? 1 : 0);
      expect(player.positions.value, stopped ? position : const Duration(seconds: 56));
      expectNoTransfer(wiim);
    });
  }

  for (final previous in [false, true]) {
    test('${previous ? 'Previous' : 'Next'} takes back the WiiM with the saved Minstrel queue', () async {
      final wiim = _Renderer()..answer.complete(null);
      player.restore(QueueSnapshot(outputId: wiim.id, entries: nativeQueue, index: previous ? 1 : 0,
          position: const Duration(seconds: 42)));
      expect(await player.adopt(wiim), isTrue);
      expect(player.lastPlayedOnRenderer, isTrue);
      expectNoTransfer(wiim);
      if (previous) {
        await player.skipToPrevious();
      } else {
        await player.skipToNext();
      }
      expect(wiim.loads, 1);
      expect(wiim.uploaded, nativeQueue);
      expect(wiim.state.index, previous ? 0 : 1);
      expect(wiim.state.position, Duration.zero);
      expect(wiim.state.playing, isTrue);
      expect(player.lastPlayedOnRenderer, isFalse);
      expect(player.playbackState.value.playing, isTrue);
    });
  }

  test('an old imported WiiM snapshot cannot become a Minstrel checkpoint', () async {
    final wiim = _Renderer()..answer.complete(nativeQueue);
    player.restore(QueueSnapshot(outputId: wiim.id, entries: nativeQueue, index: 0,
        position: Duration.zero, followingRendererQueue: true));
    expect(await player.adopt(wiim), isTrue);
    expect(wiim.includeStopped, isNull);
    expect(player.queue.value, isEmpty);
    expect(player.mediaItem.value, isNull);
    expectNoTransfer(wiim);
  });

  test('a fresh session for the same OpenHome renderer adopts the new track and queue together', () async {
    final first = _Renderer(strategy: QueueStrategy.openHome)
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete(nativeQueue);
    await player.switchOutput(first);
    final fresh = _Renderer(strategy: QueueStrategy.openHome)
      ..state = const OutputState(index: 1, position: Duration(seconds: 17))
      ..answer.complete(nativeQueue.reversed.toList());
    expect(await player.adopt(fresh), isTrue);
    expect(player.output, same(fresh));
    expect(player.queue.value.map((m) => m.title), ['Phone', 'WiiM']);
    expect(player.mediaItem.value?.title, 'WiiM');
    expect(player.playbackState.value.queueIndex, 1);
    expect(player.positions.value, const Duration(seconds: 17));
    expect(first.stops, 0);
    expect(first.releases, 1);
    expect(fresh.uploaded, isNull);
  });

  test('ending a cold restore discards an outstanding read without stopping the renderer', () async {
    final wiim = _Renderer();
    player.restore(QueueSnapshot(outputId: wiim.id, entries: nativeQueue, index: 1, position: Duration.zero));
    expect(player.snapshot().outputId, wiim.id);
    final restoring = player.adopt(wiim);
    await wiim.reading.future;
    await player.dropOutput();
    wiim.answer.complete(nativeQueue);
    expect(await restoring, isFalse);
    expect(player.output, same(phone));
    expect(player.snapshot().outputId, phone.id);
    expect(player.hasPendingQueue, isTrue);
    expect(wiim.stops, 0);
    expect(wiim.uploaded, isNull);
    expect(wiim.releases, 1);
  });

  for (final manual in [true, false]) {
    test('${manual ? 'reselecting' : 'reconnecting to'} a WiiM on HDMI keeps its last queue ready for Play', () async {
      const position = Duration(seconds: 23);
      final first = _Renderer()
        ..state = const OutputState(index: 1, playing: true, position: position)
        ..answer.complete(nativeQueue);
      await restoreWiiM(first);

      final wiim = _Renderer()..answer.complete(null);
      if (manual) {
        await player.switchOutput(wiim);
      } else {
        expect(await player.adopt(wiim), isTrue);
      }
      expect(wiim.includeStopped, isTrue);
      expect(player.output, same(wiim));
      expect(player.hasPendingQueue, isTrue);
      expect(player.snapshot().index, 1);
      expect(player.snapshot().position, position);
      expect(player.queue.value.map((m) => m.title), ['WiiM', 'Phone']);
      expect(wiim.uploaded, isNull);
      expect(first.stops, 0);
      expect(first.releases, 1);
      final again = _Renderer(stoppedQueue: true)..answer.complete(nativeQueue);
      expect(await player.adopt(again), isTrue);
      expect(again.includeStopped, isNull);
      expect(player.lastPlayedOnRenderer, isTrue);
      expect(player.hasPendingQueue, isTrue);
      expect(again.uploaded, isNull);
      await player.switchOutput(phone);
      expect(player.output, same(phone));
      expect(wiim.stops, 0);
      expect(again.stops, 0);
    });
  }

  test('a track selected during a read takes precedence over the old device status', () async {
    final first = _Renderer()
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete(nativeQueue);
    await restoreWiiM(first);
    final fresh = _Renderer();
    final reconnecting = player.adopt(fresh);
    await fresh.reading.future;
    await player.skipToQueueItem(1);
    fresh.answer.complete(nativeQueue);
    expect(await reconnecting, isFalse);
    expect(player.output, same(first));
    expect(player.snapshot().index, 1);
    expect(fresh.releases, 1);
  });

  test('overlapping saves keep the last complete queue and its exact position', () async {
    final dir = await Directory.systemTemp.createTemp('minstrel-queue-');
    addTearDown(() => dir.delete(recursive: true));
    final queue = QueueFile(dir);
    expect(await queue.read(), isNull);
    await player.playItems(items, 0);
    final first = queue.save(player.snapshot(), includeServerUdn: false);
    const position = Duration(milliseconds: 129345);
    phone.state = const OutputState(index: 1, position: position);
    final last = queue.save(player.snapshot(), includeServerUdn: true);
    await Future.wait([first, last]);

    final saved = await QueueFile(dir).read();
    expect(saved!.entries.map((entry) => entry.item.title), ['Phone', 'WiiM']);
    expect(saved.index, 1);
    expect(saved.position, position);
    expect(await dir.list().length, 1);
  });

  group('CarPlay and Android Auto', () {
    late StreamController<bool> car;
    late _Registry registry;
    late _Renderer home;
    late RendererRecovery recovery;
    late Map<String, int> prefixes;

    // Create the streams and renderer completers inside the widget clock.
    void prepareCar() {
      car = StreamController<bool>();
      registry = _Registry()..lanServers = [_Library()];
      prefixes = {'192.168.2.3': 23};
      const channel = MethodChannel('org.minstrelplayer/lan');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'prefixes') throw MissingPluginException();
        return prefixes;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      home = _Renderer();
      recovery = RendererRecovery(registry, player, open: (_) => home);
    }

    testWidgets('continuous position ticks cannot postpone a checkpoint indefinitely', (tester) async {
      final updates = StreamController<OutputState>.broadcast();
      createPlayer(updates: updates);
      final saved = <QueueSnapshot>[];
      player.onSnapshot = saved.add;
      await player.playItems(items, 0);
      for (var tick = 1; tick <= 20; tick++) {
        phone.report(OutputState(index: 1, playing: true, position: Duration(milliseconds: tick * 100)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(saved.single.index, 1);
      expect(saved.single.position, const Duration(seconds: 2));
      await updates.close();
      player.saveNow();
    });

    testWidgets('disconnect and native pause save immediately and Play restores the paused track', (tester) async {
      final updates = StreamController<OutputState>.broadcast();
      createPlayer(updates: updates);
      prepareCar();
      registry.lanServers = [];
      recovery.start(prefs, carConnection: car.stream, useProfiles: true);
      car.add(true);
      await tester.pump();
      await player.playItems(items, 1);
      final saved = <QueueSnapshot>[];
      player.onSnapshot = saved.add;
      const before = Duration(seconds: 81);
      phone.report(const OutputState(index: 1, playing: true, position: before));
      await tester.pump();
      car.add(false);
      await tester.pump();
      expect(saved.single.position, before);
      expect(phone.state.playing, isTrue);
      expect(phone.resumeCancelled, isTrue);

      // A route change pauses the native player without a handler command.
      const paused = Duration(milliseconds: 81535);
      phone.report(const OutputState(index: 1, position: paused));
      await tester.pump();
      expect(saved.last.position, paused);
      final snapshot = QueueSnapshot.decode(saved.last.encode());
      await updates.close();
      await car.close();
      await registry.updates.close();
      createPlayer();
      player.restore(snapshot);
      await player.play();
      expect(phone.state.index, 1);
      expect(phone.state.position, paused);
      expect(phone.state.playing, isTrue);
      player.saveNow();
    });

    testWidgets('a car launch keeps the home choice across playback and a restart', (tester) async {
      prepareCar();
      final saved = QueueSnapshot(outputId: home.id, entries: carQueue, index: 1, position: Duration.zero);
      registry.device = home.renderer;
      car.add(true);
      recovery.start(prefs, snapshot: saved, carConnection: car.stream, useProfiles: true);
      await tester.pump();
      await PhonePlayer(player).playItems(items, 1);
      car.add(true);
      registry.updates.add(null);
      recovery.resumed();
      await tester.pump(const Duration(minutes: 2));
      expect(recovery.notice.value, isNull);
      expect(home.reading.isCompleted, isFalse);
      expect(phone.state.playing, isTrue);
      final inCar = player.snapshot();
      expect(inCar.outputId, phone.id);
      await car.close();
      await restart(registry);
      final fresh = _Registry()
        ..device = home.renderer
        ..lanServers = [_Library()];
      home.answer.complete(nativeQueue);
      RendererRecovery(fresh, player, open: (_) => home).start(prefs, snapshot: inCar, useProfiles: true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expectCarQueueReady(home, Duration.zero);
      await fresh.updates.close();
      player.saveNow();
    });

    testWidgets('leaving the car waits for the home LAN and its direct server before restoring', (tester) async {
      prepareCar();
      registry.lanServers.insert(0, _Library('uuid:second', '192.168.3.15'));
      registry.device = home.renderer;
      await prefs.setStringList('lastOutput', [home.id, home.name]);
      recovery.start(prefs, carConnection: car.stream, useProfiles: true);
      await tester.pump();
      expect(prefs.getStringList('outputHomeNetwork'), containsAll(['uuid:library', 'uuid:second']));
      car.add(true);
      await tester.pump();
      prefixes = {};
      car.add(false);
      await tester.pump();
      await tester.pump(const Duration(minutes: 2));
      expect(recovery.notice.value, isNull);
      expect(player.restoredOutputId, isNull);

      // A hotel with the same private subnet, then a different network
      // with the same server, then a stale entry at the old address.
      prefixes = {'192.168.2.42': 23};
      registry.lanServers = [_Library('uuid:hotel')];
      registry.updates.add(null);
      await tester.pump();
      expect(player.restoredOutputId, isNull);
      prefixes = {'192.168.2.42': 24};
      // Only one of the two home servers is back online.
      registry.lanServers = [_Library()];
      registry.updates.add(null);
      await tester.pump();
      expect(player.restoredOutputId, isNull);
      prefixes = {'192.168.2.42': 23};
      registry.verification = Completer<bool>()..complete(false);
      recovery.resumed();
      await tester.pump();
      expect(player.restoredOutputId, isNull);
      expect(home.reading.isCompleted, isFalse);

      // A recheck from before entering the car must not change its route.
      registry.verification = Completer<bool>();
      recovery.resumed();
      await tester.pump();
      car.add(true);
      await tester.pump();
      registry.verification!.complete(true);
      await tester.pump(const Duration(seconds: 10));
      expect(player.restoredOutputId, isNull);
      expect(recovery.notice.value, isNull);
      home.answer.complete(nativeQueue);
      car.add(false);
      await tester.pump();
      expect(player.restoredOutputId, home.id);
      await tester.pump(const Duration(seconds: 4));
      expect(player.output, same(home));
      expectNoTransfer(home);
      await car.close();
      await registry.updates.close();
      player.saveNow();
    });

    testWidgets('choosing the phone ends a wait for a missing mobile speaker without changing home', (tester) async {
      prepareCar();
      registry.lanServers = [];
      final travel = _Renderer(id: 'travel');
      await prefs.setStringList('lastOutput', [home.id, home.name]);
      await prefs.setStringList('lastOutput.mobile', [travel.id, travel.name]);
      recovery.start(prefs, carConnection: car.stream, useProfiles: true);
      await tester.pump();
      expect(recovery.waiting.value, travel.name);
      expect(recovery.notice.value, isNull);
      await player.switchOutput(phone);
      registry.device = travel.renderer;
      registry.updates.add(null);
      await tester.pump(const Duration(minutes: 2));
      expect(recovery.waiting.value, isNull);
      expect(player.restoredOutputId, isNull);
      expect(player.output, same(phone));
      expect(prefs.getStringList('lastOutput.mobile')?.first, phone.id);
      expect(prefs.getStringList('lastOutput')?.first, home.id);
      await car.close();
      await registry.updates.close();
      player.saveNow();
    });

    testWidgets('a phone chosen at home survives a trip with another output and a restart', (tester) async {
      prepareCar();
      final first = _Renderer()..answer.complete(null);
      registry.device = first.renderer;
      recovery.start(prefs, carConnection: car.stream, useProfiles: true);
      await player.switchOutput(first);
      await tester.pump();
      expect(prefs.getStringList('outputHomeNetwork'), contains('uuid:library'));
      await player.switchOutput(phone);
      expect(prefs.getStringList('lastOutput')?.first, phone.id);

      registry.lanServers = [];
      registry.updates.add(null);
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      final travel = _Renderer(id: 'travel')..answer.complete(null);
      registry.device = travel.renderer;
      await player.switchOutput(travel);
      expect(prefs.getStringList('lastOutput.mobile')?.first, travel.id);
      expect(prefs.getStringList('lastOutput')?.first, phone.id);
      car.add(true);
      await tester.pump();
      expect(player.output, same(phone));
      expectNoTransfer(travel);
      await car.close();
      await restart(registry);

      final next = _Renderer(id: 'travel')..answer.complete(null);
      final fresh = _Registry()..device = next.renderer;
      final after = RendererRecovery(fresh, player, open: (_) => next)..start(prefs, useProfiles: true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(player.output, same(next));
      fresh.device = home.renderer;
      fresh.lanServers = [_Library()];
      fresh.updates.add(null);
      await tester.pump();
      await tester.pump(const Duration(seconds: 12));
      expect(player.output, same(phone));
      expect(after.notice.value, isNull);
      expectNoTransfer(next);
      expect(prefs.getStringList('lastOutput.mobile')?.first, travel.id);
      await fresh.updates.close();
      player.saveNow();
    });

    testWidgets('late discovery keeps the parked phone queue and a brief LAN loss does not detach', (tester) async {
      prepareCar();
      registry.device = home.renderer;
      await prefs.setStringList('lastOutput', [home.id, home.name]);
      const position = Duration(minutes: 3, seconds: 15);
      final saved = QueueSnapshot(outputId: phone.id, entries: carQueue, index: 1, position: position);
      registry.lanServers = [];
      recovery.start(prefs, snapshot: saved, carConnection: car.stream, useProfiles: true);
      await tester.pump(const Duration(seconds: 30));
      expect(recovery.notice.value, isNull);
      expect(player.output, same(phone));
      registry.lanServers = [_Library()];
      registry.updates.add(null);
      home.answer.complete(nativeQueue);
      await tester.pump();
      expect(player.restoredOutputId, home.id);
      await tester.pump(const Duration(seconds: 4));
      expectCarQueueReady(home, position);

      registry.lanServers = [];
      registry.updates.add(null);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      registry.lanServers = [_Library()];
      registry.updates.add(null);
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      expect(player.output, same(home));
      expect(home.releases, 0);
      registry.lanServers = [];
      registry.device = null;
      registry.updates.add(null);
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 10));
      expect(recovery.notice.value, isNull);
      expect(player.output, same(phone));
      expectNoTransfer(home);
      expect(prefs.getStringList('lastOutput')?.first, home.id);
      await car.close();
      await registry.updates.close();
      player.saveNow();
    });

    testWidgets('connecting clears the waiting indicator and ignores the outstanding WiiM read', (tester) async {
      prepareCar();
      registry.device = home.renderer;
      final saved = QueueSnapshot(outputId: home.id, entries: carQueue, index: 1, position: Duration.zero);
      recovery.start(prefs, snapshot: saved, carConnection: car.stream, useProfiles: true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 8));
      expect(home.reading.isCompleted, isTrue);
      expect(recovery.waiting.value, home.name);
      expect(recovery.notice.value, isNull);
      car.add(true);
      await tester.pump();
      expect(recovery.waiting.value, isNull);
      expect(recovery.notice.value, isNull);
      home.answer.complete(nativeQueue);
      await tester.pump(const Duration(seconds: 15));
      expect(player.output, same(phone));
      expect(home.releases, 1);
      expectNoTransfer(home);
      car.add(false);
      registry.device = null;
      await tester.pump();
      expect(player.restoredOutputId, home.id);
      await tester.pump(const Duration(seconds: 8));
      expect(recovery.notice.value, isNull);
      expect(recovery.waiting.value, isNotNull);
      await player.switchOutput(phone);
      expect(recovery.waiting.value, isNull);
      expect(prefs.getStringList('lastOutput')?.first, phone.id);
      registry.refreshing.complete();
      await car.close();
      await registry.updates.close();
      player.saveNow();
    });

    testWidgets('leaving a playing WiiM alone and returning with a paused phone queue', (tester) async {
      final updates = StreamController<OutputState>.broadcast();
      createPlayer(updates: updates);
      prepareCar();
      const position = Duration(seconds: 23);
      final first = _Renderer()
        ..state = const OutputState(index: 1, playing: true, position: position)
        ..answer.complete(carQueue);
      registry.device = first.renderer;
      recovery.start(prefs, carConnection: car.stream, useProfiles: true);
      await restoreWiiM(first, entries: carQueue);
      await tester.pump();
      car.add(true);
      await tester.pump();
      expect(player.output, same(phone));
      expectNoTransfer(first);
      expect(first.releases, 1);
      expect(phone.loads, 0);
      expect(await PhonePlayer(player).resume(), isTrue);
      updates.add(phone.state);
      expect(phone.state.position, position);
      expect(prefs.getStringList('lastOutput')?.first, first.id);
      car.add(false);
      await tester.pump();
      expect(player.restoredOutputId, home.id);
      await tester.pump(const Duration(seconds: 10));
      expect(phone.state.playing, isTrue);
      expect(home.reading.isCompleted, isFalse);
      expect(recovery.notice.value, isNull);
      home.answer.complete(nativeQueue);
      await player.pause();
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expectCarQueueReady(home, position);
      expect(player.snapshot().awaitingPlay, isTrue);
      await updates.close();
      await car.close();
      await registry.updates.close();
      player.saveNow();
    });
  });

  testWidgets('a saved output survives a missing queue and late discovery, without importing the live WiiM queue', (tester) async {
    final first = _Renderer()..answer.complete(null);
    final registry = _Registry()..device = first.renderer;
    RendererRecovery(registry, player).start(prefs);
    await player.switchOutput(first);
    expect(player.queue.value, isEmpty);
    expectNoTransfer(first);
    await restart(registry);
    final lateRegistry = _Registry()..refreshing.complete();
    final stale = _Renderer(unreachable: true);
    final live = _Renderer()
      ..state = const OutputState(index: 1, playing: true, position: Duration(seconds: 37))
      ..answer.complete(nativeQueue);
    final opened = <String>[];
    final recovery = RendererRecovery(lateRegistry, player, open: (device) {
      opened.add(device.udn);
      return opened.length == 1 ? stale : live;
    })..start(prefs, snapshot: QueueSnapshot.decode('broken'));
    await tester.pump(const Duration(hours: 2));
    expect(recovery.waiting.value, first.name);
    expect(recovery.notice.value, isNull);
    expect(opened, isEmpty);
    expect(player.output, same(phone));
    lateRegistry.device = live.renderer;
    lateRegistry.updates.add(null);
    await tester.pump();
    await tester.pump(Duration.zero);
    expect(stale.reading.isCompleted, isTrue);
    expect(recovery.waiting.value, first.name);
    expect(recovery.notice.value, isNull);
    await tester.pump(const Duration(seconds: 5));
    expect(recovery.waiting.value, isNull);
    expect(recovery.notice.value, isNull);
    expect(opened, [first.id, first.id]);
    expect(player.output, same(live));
    expect(player.mediaItem.value, isNull);
    expect(player.queue.value, isEmpty);
    expect(player.snapshot().position, Duration.zero);
    expect(player.playbackState.value.playing, isFalse);
    expectNoTransfer(stale);
    expectNoTransfer(live);
    await lateRegistry.updates.close();
    player.saveNow();
  });

  testWidgets('an empty legacy snapshot migrates once and picking the phone ends the wait', (tester) async {
    final registry = _Registry();
    final saved = QueueSnapshot(outputId: 'renderer', entries: const [], index: -1, position: Duration.zero);
    final recovery = RendererRecovery(registry, player)..start(prefs, snapshot: saved);
    await tester.pump(const Duration(seconds: 8));
    expect(recovery.notice.value, isNull);
    expect(recovery.waiting.value, isNotNull);
    expect(prefs.getStringList('lastOutput')?.first, saved.outputId);
    await player.switchOutput(phone);
    expect(recovery.waiting.value, isNull);
    expect(recovery.notice.value, isNull);
    registry.refreshing.complete();
    await restart(registry);
    final fresh = _Registry()..device = _Device(QueueStrategy.wiim);
    final next = RendererRecovery(fresh, player)..start(prefs, snapshot: saved);
    await tester.pump(const Duration(seconds: 10));
    expect(next.notice.value, isNull);
    expect(player.snapshot().outputId, phone.id);
    await fresh.updates.close();
  });

  test('clearing a restored queue keeps the saved output without staging playback', () async {
    final wiim = _Renderer()..answer.complete(null);
    player.restore(QueueSnapshot(outputId: wiim.id, entries: carQueue, index: 1,
        position: const Duration(seconds: 23), awaitingPlay: true));
    await player.clearQueue();
    expect(player.snapshot().outputId, wiim.id);
    expect(player.snapshot().awaitingPlay, isFalse);
    expect(await player.adopt(wiim), isTrue);
    expect(player.queue.value, isEmpty);
    expectNoTransfer(wiim);
  });

  testWidgets('a newer OpenHome output wins over an older parked queue and stays selected until Cancel', (tester) async {
    final other = _Renderer(strategy: QueueStrategy.openHome)..answer.complete(null);
    final registry = _Registry()..device = other.renderer;
    await prefs.setStringList('lastOutput', [other.id, other.name]);
    final saved = QueueSnapshot(outputId: 'old', entries: carQueue, index: 0, position: Duration.zero, awaitingPlay: true);
    final recovery = RendererRecovery(registry, player, open: (_) => other)..start(prefs, snapshot: saved);
    expect(player.snapshot().awaitingPlay, isFalse);
    await tester.pump(const Duration(seconds: 4));
    expect(player.output, same(other));
    expectNoTransfer(other);
    registry.device = null;
    registry.updates.add(null);
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(player.output, same(other));
    await tester.pump(const Duration(seconds: 4));
    expect(recovery.notice.value, other.name);
    expect(recovery.waiting.value, isNull);
    await recovery.disconnect();
    registry.refreshing.complete();
    expect(player.output, same(phone));
    expect(recovery.notice.value, isNull);
    await registry.updates.close();
    player.saveNow();
  });

  for (final action in ['select phone', 'play locally', 'reselect WiiM']) {
    testWidgets('$action during startup cannot trigger a late handoff', (tester) async {
      const position = Duration(seconds: 23);
      final wiim = _Renderer();
      final registry = _Registry()..device = wiim.renderer;
      final saved = QueueSnapshot(outputId: wiim.id, entries: carQueue, index: 1, position: position, awaitingPlay: true);
      final recovery = RendererRecovery(registry, player, open: (_) => wiim)..start(prefs, snapshot: saved);
      if (action == 'reselect WiiM') {
        wiim.answer.complete(nativeQueue);
        await player.switchOutput(wiim);
        expectCarQueueReady(wiim, position);
        expect(player.snapshot().awaitingPlay, isTrue);
      } else {
        await tester.pump(const Duration(seconds: 8));
        expect(wiim.reading.isCompleted, isTrue);
        expect(recovery.waiting.value, wiim.name);
        expect(recovery.notice.value, isNull);
        if (action == 'select phone') {
          await player.switchOutput(phone);
        } else {
          await player.play();
        }
        wiim.answer.complete(nativeQueue);
        await tester.pump(const Duration(seconds: 10));
        expect(player.output, same(phone));
        expect(phone.state.playing, action == 'play locally');
        expect(prefs.getStringList('lastOutput')?.first, phone.id);
        expectNoTransfer(wiim);
      }
      expect(recovery.notice.value, isNull);
      await registry.updates.close();
      player.saveNow();
    });
  }

  for (final strategy in QueueStrategy.values) {
    testWidgets('$strategy retries a lost session without transferring the queue', (tester) async {
      final active = _Renderer(strategy: strategy)
        ..state = const OutputState(index: 0, playing: true)
        ..answer.complete(nativeQueue);
      final fresh = _Renderer(strategy: strategy)
        ..state = const OutputState(index: 1, playing: true);
      final registry = _Registry()..device = active.renderer;
      final recovery = RendererRecovery(registry, player, open: (_) => fresh)..start(prefs);
      if (strategy == QueueStrategy.wiim) {
        await restoreWiiM(active);
      } else {
        await player.switchOutput(active);
      }
      active.connectionLost.value = true;
      await tester.pump(const Duration(seconds: 8));
      expect(recovery.waiting.value, isNull);
      expect(recovery.notice.value, active.name);
      expect(player.output, same(active));
      fresh.answer.complete(nativeQueue);
      await tester.pump();
      expect(recovery.notice.value, isNull);
      expect(player.output, same(fresh));
      expect(player.snapshot().index, 1);
      expectNoTransfer(active);
      expectNoTransfer(fresh);
      await registry.updates.close();
      player.saveNow();
    });

    testWidgets('$strategy selecting an unresponsive speaker supersedes the silent launch wait', (tester) async {
      final saved = _Renderer(id: 'old', strategy: strategy);
      final unavailable = _Renderer(strategy: strategy, unreachable: true);
      final registry = _Registry();
      await prefs.setStringList('lastOutput', [saved.id, saved.name]);
      final recovery = RendererRecovery(registry, player, open: (_) => saved)..start(prefs);
      expect(recovery.waiting.value, saved.name);
      await player.switchOutput(unavailable);
      expect(recovery.waiting.value, isNull);
      registry.device = saved.renderer;
      registry.updates.add(null);
      await tester.pump(const Duration(seconds: 8));
      expect(recovery.notice.value, unavailable.name);
      await recovery.disconnect();
      registry.refreshing.complete();
      await tester.pump(const Duration(minutes: 2));
      expect(recovery.notice.value, isNull);
      expect(recovery.waiting.value, isNull);
      expect(saved.reading.isCompleted, isFalse);
      expect(player.pendingRenderer.value, isNull);
      expect(player.output, same(phone));
      expectNoTransfer(unavailable);
      await registry.updates.close();
      player.saveNow();
    });
  }

  for (final cancel in [false, true]) {
    testWidgets('a slow first WiiM read clears its warning on ${cancel ? 'Cancel' : 'success'}', (tester) async {
      await player.playItems(items, 1);
      final wiim = _Renderer();
      final registry = _Registry();
      final recovery = RendererRecovery(registry, player)..start(prefs);
      final selecting = player.switchOutput(wiim);
      await wiim.reading.future;
      await tester.pump(const Duration(seconds: 7));
      expect(recovery.notice.value, isNull);
      await tester.pump(const Duration(seconds: 1));
      expect(recovery.notice.value, wiim.name);
      expect(player.output, same(phone));
      expect(prefs.containsKey('lastOutput'), isFalse);
      expect(phone.state.playing, isTrue);
      if (cancel) await recovery.disconnect();
      registry.device = wiim.renderer;
      wiim.answer.complete(null);
      await selecting;
      registry.refreshing.complete();
      await tester.pump(const Duration(seconds: 10));
      expect(recovery.notice.value, isNull);
      expect(player.output, same(cancel ? phone : wiim));
      expect(prefs.getStringList('lastOutput')?.first, cancel ? isNull : wiim.id);
      expect(player.pendingRenderer.value, isNull);
      expect(wiim.loads, cancel ? 0 : 1);
      await registry.updates.close();
      player.saveNow();
    });
  }

  for (final pending in [false, true]) {
    testWidgets('disconnecting an unreachable ${pending ? 'requested' : 'active'} WiiM cancels its retry', (tester) async {
      const state = OutputState(index: 1, playing: true, position: Duration(seconds: 23));
      final wiim = _Renderer(unreachable: pending);
      final registry = _Registry()..device = wiim.renderer;
      final recovery = RendererRecovery(registry, player)..start(prefs);
      if (pending) {
        await player.playItems(items, 1);
        phone.state = state;
      } else {
        wiim.state = state;
        wiim.answer.complete(nativeQueue);
        player.restore(QueueSnapshot(outputId: wiim.id, entries: nativeQueue, index: state.index, position: state.position));
      }
      await player.switchOutput(wiim);
      registry.device = null;
      registry.updates.add(null);
      await tester.pump();
      await tester.pump(const Duration(seconds: 7));
      expect(recovery.notice.value, isNull);
      expect(player.output, same(pending ? phone : wiim));
      await tester.pump(const Duration(seconds: 1));
      expect(recovery.notice.value, wiim.name);
      expect(player.snapshot().index, 1);
      await recovery.disconnect();
      expect(recovery.notice.value, isNull);
      expect(player.pendingRenderer.value, isNull);
      expect(player.output, same(phone));
      expect(player.snapshot().position, state.position);
      expect(player.hasPendingQueue, !pending);
      expect(phone.state.playing, pending);
      expect(wiim.stops, 0);
      registry.device = wiim.renderer;
      registry.refreshing.complete();
      await tester.pump(const Duration(seconds: 10));
      expect(player.output, same(phone));
      await registry.updates.close();
      player.saveNow();
    });
  }
}
