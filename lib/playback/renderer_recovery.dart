import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'audio_handler.dart';
import 'renderer_output.dart';

/// Keeps the selected WiiM and its last known playback state until its live
/// queue can be read again or the listener explicitly leaves the device.
class RendererRecovery {
  RendererRecovery(this.registry, this.player);

  final DeviceRegistry registry;
  final MinstrelAudioHandler player;
  final notice = ValueNotifier<String?>(null);
  RendererOutput? _selected;
  Timer? _retry;
  Timer? _warn;

  void start() {
    registry.changes.listen((_) => _check());
    player.outputListenable.addListener(_select);
    player.pendingRenderer.addListener(_select);
    _select();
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
    final pending = player.pendingRenderer.value;
    if (pending != null) {
      _schedule(pending);
      return;
    }
    final out = _selected;
    if (out == null) return;
    if (registry.renderer(out.id) != null && !out.connectionLost.value) {
      if (_retry != null && out.renderer.strategy != QueueStrategy.wiim) _reset();
      return;
    }
    _schedule(out.renderer);
  }

  /// iPadOS may have suspended polling entirely while the WiiM advanced or
  /// another controller edited its queue. Read the device again on return.
  void resumed() {
    final out = _selected;
    if (out == null || _retry != null || out.renderer.strategy != QueueStrategy.wiim || out.state.index < 0) return;
    final found = registry.renderer(out.id);
    if (found != null) unawaited(player.adopt(RendererOutput(found)));
  }

  void _schedule(MediaRenderer out) {
    if (_retry != null) return;
    if (out.strategy == QueueStrategy.wiim) {
      _warn = Timer(const Duration(seconds: 8), () => notice.value = out.name);
    }
    _retry = Timer(const Duration(seconds: 4), () => _recover(out));
  }

  Future<void> _recover(MediaRenderer out) async {
    final retry = _retry;
    if (out.strategy != QueueStrategy.wiim) {
      if (registry.renderer(out.udn) == null) await disconnect();
      if (_retry == retry) _reset();
      return;
    }
    if (!player.connectingRenderer) {
      try {
        var found = registry.renderer(out.udn);
        if (found == null) {
          await registry.refresh();
          found = registry.renderer(out.udn);
        }
        if (_retry != retry) return;
        if (found != null && await player.adopt(RendererOutput(found))) {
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
      _retry = Timer(const Duration(seconds: 5), () => _recover(out));
    }
  }

  Future<void> disconnect() async {
    if (_retry == null) return;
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
    _retry?.cancel();
    _retry = null;
    _warn?.cancel();
    notice.value = null;
  }
}
