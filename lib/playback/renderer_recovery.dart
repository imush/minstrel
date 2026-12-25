import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio_handler.dart';
import 'home_network.dart';
import 'renderer_output.dart';

/// Restores saved outputs quietly and retries interrupted connections.
class RendererRecovery {
  RendererRecovery(this.registry, this.player, {this.open = RendererOutput.new});

  final DeviceRegistry registry;
  final MinstrelAudioHandler player;
  final RendererOutput Function(MediaRenderer) open;
  static const _homeOutput = 'lastOutput';
  static const _mobileOutput = 'lastOutput.mobile';
  static const _homeNetwork = 'outputHomeNetwork';
  late final SharedPreferences _prefs;
  HomeNetwork? _network;
  bool _atHome = true;
  bool _inCar = false;
  bool _parking = false;
  int _revision = 0;
  Timer? _departure;
  StreamSubscription<void>? _waitingForPause;
  /// The output button indicates discovery. Only a failed user request or
  /// a lost connection needs a cancellable notice in the mini player.
  final waiting = ValueNotifier<String?>(null);
  final notice = ValueNotifier<String?>(null);
  RendererOutput? _selected;
  Timer? _retry;
  Timer? _warn;

  String get _outputKey => _atHome ? _homeOutput : _mobileOutput;

  ({String id, String name})? _choice(String key) {
    if (_prefs.get(key) case [final String id, final String name] when id.isNotEmpty) {
      return (id: id, name: name.isEmpty ? 'your last output' : name);
    }
    return null;
  }

  Future<void> _save(String key, List<String> value) async {
    try {
      if (!await _prefs.setStringList(key, value)) debugPrint('Could not save $key.');
    } on Exception catch (error) {
      debugPrint('Could not save $key: $error');
    }
  }

  void start(SharedPreferences prefs, {QueueSnapshot? snapshot, Stream<bool>? carConnection, bool useProfiles = false}) {
    _prefs = prefs;
    if (useProfiles) {
      _network = HomeNetwork(registry);
      _atHome = false;
    }
    // Previous releases saved a single output. Treat it as a home choice,
    // never as permission to contact that player from the road.
    final home = _choice(_homeOutput);
    player.restore(snapshot, outputId: home?.id, deferOutput: useProfiles);
    if (home == null && snapshot != null && snapshot.outputId != player.localOutput.id) {
      unawaited(_save(_homeOutput, [snapshot.outputId, 'your last output']));
    }

    void changed() {
      if (!_inCar && !_parking) {
        final out = player.output;
        final saved = _choice(_outputKey);
        if (saved?.id != out.id || saved?.name != out.name) {
          unawaited(_save(_outputKey, [out.id, out.name]));
        }
        // Discovery may have finished before the first speaker was chosen.
        if (!_atHome && !_prefs.containsKey(_homeNetwork)) unawaited(_locate());
      }
      _select();
    }

    registry.changes.listen((_) => _locate());
    player.outputListenable.addListener(changed);
    player.restoringOutput.addListener(() {
      // Cancelling a startup attempt leaves the phone selected, so there
      // is no physical output change to notify the listener above.
      if (player.output.isLocal && player.restoredOutputId == null) changed();
    });
    player.pendingRenderer.addListener(_select);
    carConnection?.asyncMap(_carChanged).listen(null,
        onError: (Object error) => debugPrint('Could not read the car connection: $error'));
    _select();
    if (useProfiles) unawaited(_locate());
  }

  Future<void> _carChanged(bool connected) async {
    if (_inCar == connected) return;
    _inCar = connected;
    _revision++;
    _cancelDeparture();
    if (connected) {
      // Both car platforms route the local player through the vehicle.
      // Detach without sending Stop or recording a new home preference.
      if (_network != null) _atHome = false;
      await _park();
    } else if (player.output.isLocal) {
      // The car scene can disconnect before the system pauses the audio.
      // Keep the phone's place without forcing a pause or a new handoff.
      player.localOutput.cancelAutoResume();
      if (player.entries.isNotEmpty) player.saveNow();
      if (player.pendingRenderer.value != null) return;
      if (_network == null) player.restoreOutput(_choice(_homeOutput)?.id);
      unawaited(_locate(verify: true));
    }
  }

  Future<void> _park() async {
    _parking = true;
    _reset();
    try {
      await player.dropOutput();
    } finally {
      _parking = false;
      _select();
    }
  }

  void _cancelDeparture() {
    _departure?.cancel();
    _departure = null;
  }

  Future<void> _locate({bool verify = false, bool grace = true}) async {
    if (_inCar || _parking) return;
    final network = _network;
    if (network != null) {
      final revision = ++_revision;
      final saved = _prefs.get(_homeNetwork);
      final identity = saved is List ? saved.whereType<String>().toList() : const <String>[];
      final speaker = player.output;
      final candidate = speaker.isLocal ? _choice(_homeOutput)?.id : speaker.id;
      final home = await network.identify(identity, candidate, verify: verify || !_atHome || _departure != null);
      if (revision != _revision || _inCar || _parking) return;
      if (home != null && identity.length < 2) {
        unawaited(_save(_homeNetwork, home));
        if (!speaker.isLocal) {
          // A first selection is provisional until the server confirms the LAN.
          unawaited(_save(_homeOutput, [speaker.id, speaker.name]));
          unawaited(_save(_mobileOutput, [player.localOutput.id, player.localOutput.name]));
        }
      }

      // Give a transient loss of Wi-Fi or a server restart time to settle.
      if (_atHome && home == null && grace) {
        _departure ??= Timer(_grace, () {
          _departure = null;
          unawaited(_locate(verify: true, grace: false));
        });
        return;
      }
      _cancelDeparture();
      final moved = _atHome != (home != null);
      _atHome = home != null;
      final target = _choice(_outputKey)?.id;
      if (moved) {
        _reset();
        if (player.output.id != target &&
            (!player.output.isLocal || player.restoredOutputId != null || player.pendingRenderer.value != null)) {
          await _park();
          if (revision != _revision || _inCar) return;
        }
      }
      // Remember the wait even before the speaker appears, so choosing
      // this device can cancel it. Only use the current profile's choice.
      if (player.output.isLocal && player.pendingRenderer.value == null && target != null &&
          target != player.localOutput.id && player.restoredOutputId != target) {
        player.restoreOutput(target);
      }
    }
    _check();
  }

  void _select() {
    _selected?.connectionLost.removeListener(_check);
    _reset();
    final out = player.output;
    _selected = out is RendererOutput ? out : null;
    _selected?.connectionLost.addListener(_check);
    _check();
  }

  void _check() {
    if (_inCar || _parking) return;
    final pending = player.pendingRenderer.value;
    if (pending != null) {
      _schedule(pending.udn, pending.name);
      return;
    }
    final restoring = player.restoredOutputId;
    if (restoring != null) {
      // The phone may still be playing as the car disconnects.
      if (player.localPlaybackActive) {
        _waitingForPause ??= player.playbackState.listen((_) {
          if (!player.localPlaybackActive) _select();
        });
        return;
      }
      _schedule(restoring, _choice(_outputKey)?.name ?? 'your last output', quiet: true);
      return;
    }
    final out = _selected;
    if (out != null && (out.connectionLost.value || registry.renderer(out.id) == null)) {
      _schedule(out.id, out.name);
    }
  }

  /// The OS may have suspended polling while the renderer advanced or
  /// another controller edited its queue. Read the device again on return.
  void resumed() => unawaited(_resume());

  Future<void> _resume() async {
    player.suspendWiiMVolume();
    if (_network != null) await _locate(verify: true);
    final out = _selected;
    if (_inCar || _parking || _departure != null || out == null || _retry != null || out.state.index < 0) return;
    final found = registry.renderer(out.id);
    if (found != null) unawaited(player.adopt(open(found)));
  }

  static const _grace = Duration(seconds: 4);

  void _schedule(String udn, String name, {bool quiet = false}) {
    if (_retry != null) return;
    if (quiet) {
      // The registry already watches the network. A powered-off output
      // needs neither a deadline nor an extra discovery loop.
      final found = registry.renderer(udn);
      waiting.value = found?.name ?? name;
      if (found == null) return;
    } else {
      _warn = Timer(const Duration(seconds: 8), () => notice.value = registry.renderer(udn)?.name ?? name);
    }
    _retry = Timer(quiet ? Duration.zero : _grace, () => _recover(udn));
  }

  Future<void> _recover(String udn) async {
    final retry = _retry;
    if (!player.connectingRenderer) {
      try {
        var found = registry.renderer(udn);
        if (found == null) {
          if (waiting.value != null) {
            _retry = null;
            return;
          }
          await registry.refresh();
          found = registry.renderer(udn);
        }
        if (_retry != retry) return;
        if (found != null && await player.adopt(open(found))) {
          if (_retry == retry) _reset();
          return;
        }
        // Discovery may still list the old address after a network change.
        if (found != null && _retry == retry) await registry.refresh();
      } on Exception {
        // Network discovery can also fail while the interface is coming back.
      }
    }
    if (_retry == retry) {
      _retry = Timer(const Duration(seconds: 5), () => _recover(udn));
    }
  }

  Future<void> disconnect() async {
    if (_retry == null && waiting.value == null) return;
    if (player.pendingRenderer.value != null) {
      await player.switchOutput(player.output);
      return;
    }
    _selected?.connectionLost.removeListener(_check);
    _selected = null;
    _reset();
    await player.dropOutput();
  }

  void _reset() {
    unawaited(_waitingForPause?.cancel());
    _waitingForPause = null;
    _retry?.cancel();
    _retry = null;
    _warn?.cancel();
    waiting.value = null;
    notice.value = null;
  }
}
