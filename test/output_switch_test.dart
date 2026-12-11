import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:minstrel/playback/audio_handler.dart';
import 'package:minstrel/playback/local_output.dart';
import 'package:minstrel/playback/output.dart';
import 'package:minstrel/playback/renderer_output.dart';
import 'package:minstrel/playback/renderer_recovery.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'library_fixtures.dart';

class _Output extends Fake implements Output {
  @override
  final String id;
  _Output(this.id);

  @override
  bool get isLocal => id == 'local';
  @override
  String get name => id;
  @override
  OutputState state = OutputState.idle;
  @override
  Stream<OutputState> get states => const Stream.empty();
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
    state = OutputState(index: index, playing: true);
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
    state = OutputState(index: state.index, playing: true, position: state.position);
  }
  @override
  Future<void> stop() async {
    stops++;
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

class _Phone extends _Output implements LocalOutput {
  _Phone() : super('local');

  @override
  Future<void> pause() async {
    state = OutputState(index: state.index, position: state.position);
  }
}

class _Device extends Fake implements MediaRenderer {
  @override
  String get udn => 'renderer';
  @override
  String get name => udn;
  @override
  final QueueStrategy strategy;
  _Device(this.strategy);
}

class _Registry extends Fake implements DeviceRegistry {
  final updates = StreamController<void>.broadcast();
  final refreshing = Completer<void>();
  MediaRenderer? device;
  @override
  Stream<void> get changes => updates.stream;
  @override
  MediaRenderer? renderer(String udn) => device;
  @override
  Future<void> refresh() => refreshing.future;
}

class _Renderer extends _Output implements RendererOutput {
  _Renderer({QueueStrategy strategy = QueueStrategy.wiim, this.states = const Stream.empty(),
      this.unreachable = false, this.stoppedQueue = false})
      : renderer = _Device(strategy), super('renderer');

  final bool unreachable;
  final bool stoppedQueue;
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

  setUp(() {
    phone = _Phone();
    player = MinstrelAudioHandler(localOutput: phone);
  });
  tearDown(() => player.saveNow());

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

  for (final playing in [true, false]) {
    test('a phone with no queue follows a ${playing ? 'playing' : 'paused'} native WiiM queue', () async {
      final wiim = _Renderer()
        ..state = OutputState(index: 1, playing: playing, position: const Duration(seconds: 42))
        ..answer.complete(nativeQueue);
      await player.switchOutput(wiim);
      expect(wiim.uploaded, isNull);
      expect(player.queue.value.map((m) => m.title), ['WiiM', 'Phone']);
      expect(player.playbackState.value.queueIndex, 1);
      expect(player.playbackState.value.playing, playing);
      expect(player.mediaItem.value?.title, 'Phone');
      expect(player.positions.value, const Duration(seconds: 42));
    });
  }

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
        player = MinstrelAudioHandler(localOutput: _Phone())..restore(saved);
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
    test('a ${restored ? 'saved WiiM session' : 'phone with no queue'} follows the stopped native queue read-only', () async {
      final wiim = _Renderer(stoppedQueue: true)
        ..state = const OutputState(index: 0, position: Duration(seconds: 11))
        ..answer.complete(nativeQueue);
      if (restored) {
        player.restore(QueueSnapshot(outputId: wiim.id, entries: carQueue, index: 1, position: Duration.zero));
        expect(await player.adopt(wiim), isTrue);
      } else {
        await player.switchOutput(wiim);
      }
      expect(wiim.includeStopped, isTrue);
      expect(player.output, same(wiim));
      expect(player.queue.value.map((m) => m.title), ['WiiM', 'Phone']);
      expect(player.playbackState.value.queueIndex, 0);
      expect(player.positions.value, wiim.state.position);
      expectNoTransfer(wiim);
    });
  }

  test('advancing between queue entries with the same stream URL updates the displayed title', () async {
    final statuses = StreamController<OutputState>(sync: true);
    addTearDown(statuses.close);
    final resource = items.first.resources.first;
    final wiim = _Renderer(states: statuses.stream)
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete([for (final item in items) QueueEntry(item, resource)]);
    await player.switchOutput(wiim);
    expect(player.mediaItem.value?.title, 'Phone');
    wiim.state = const OutputState(index: 1, playing: true);
    statuses.add(wiim.state);
    expect(player.playbackState.value.queueIndex, 1);
    expect(player.mediaItem.value?.id, resource.uri.toString());
    expect(player.mediaItem.value?.title, 'WiiM');
  });

  test('a playing phone queue transfers to an idle AVTransport output', () async {
    await player.playItems(items, 1);
    final out = _Renderer(strategy: QueueStrategy.avTransport);
    await player.switchOutput(out);
    expect(out.reading.isCompleted, isFalse);
    expect(out.uploaded!.map((e) => e.item.title), ['Phone', 'WiiM']);
    expect(out.state.index, 1);
  });

  test('an unreadable AVTransport output leaves the phone selected', () async {
    final out = _Renderer(strategy: QueueStrategy.avTransport, unreachable: true);
    await expectLater(player.switchOutput(out), throwsA(isA<TimeoutException>()));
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

  test('a fresh session for the same renderer adopts the new track and queue together', () async {
    final first = _Renderer()
      ..state = const OutputState(index: 0, playing: true)
      ..answer.complete(nativeQueue);
    await player.switchOutput(first);
    final fresh = _Renderer()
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
      await player.switchOutput(first);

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
      expect(again.includeStopped, isFalse);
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
    await player.switchOutput(first);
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

  for (final cancel in [false, true]) {
    testWidgets('a slow first WiiM read clears its warning on ${cancel ? 'Cancel' : 'success'}', (tester) async {
      await player.playItems(items, 1);
      final wiim = _Renderer();
      final registry = _Registry();
      final recovery = RendererRecovery(registry, player)..start();
      final selecting = player.switchOutput(wiim);
      await wiim.reading.future;
      await tester.pump(const Duration(seconds: 7));
      expect(recovery.notice.value, isNull);
      await tester.pump(const Duration(seconds: 1));
      expect(recovery.notice.value, wiim.name);
      expect(player.output, same(phone));
      expect(phone.state.playing, isTrue);
      if (cancel) await recovery.disconnect();
      registry.device = wiim.renderer;
      wiim.answer.complete(null);
      await selecting;
      registry.refreshing.complete();
      await tester.pump(const Duration(seconds: 10));
      expect(recovery.notice.value, isNull);
      expect(player.output, same(cancel ? phone : wiim));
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
      final recovery = RendererRecovery(registry, player)..start();
      if (pending) {
        await player.playItems(items, 1);
        phone.state = state;
      } else {
        wiim.state = state;
        wiim.answer.complete(nativeQueue);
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
