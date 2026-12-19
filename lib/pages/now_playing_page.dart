import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

import '../app_services.dart';
import '../playback/output.dart';
import '../playback/renderer_output.dart';
import '../playback/system_volume.dart';
import '../widgets/cover_art.dart';
import '../widgets/format_chip.dart';
import '../widgets/library_page_route.dart';
import '../widgets/output_button.dart';
import '../widgets/output_picker.dart';
import '../widgets/playing_track.dart';
import '../widgets/track_info.dart';

class NowPlayingPage extends StatelessWidget {
  const NowPlayingPage({super.key});

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    final phone = player.localOutput;
    final homes = AppServices.instance.homes;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: ListenableBuilder(
          listenable: Listenable.merge([player.outputListenable, phone.playingFromCache, phone.preloadHome, homes]),
          builder: (context, _) {
            final cached = phone.playingFromCache.value;
            final home = phone.preloadHome.value;
            if (!player.output.isLocal || cached == null || home == null) return const SizedBox.shrink();
            final route = homes.proxy.status(home);
            if (route.state != HomeState.connected || route.atHome) return const SizedBox.shrink();
            return Text(
              cached ? 'Offline copy' : 'Streaming',
              style: theme.textTheme.labelLarge,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            );
          },
        ),
        actions: [
          StreamBuilder<PlaybackState>(
            stream: player.playbackState,
            builder: (context, snap) {
              final i = snap.data?.queueIndex;
              final entries = player.entries;
              if (i == null || i < 0 || i >= entries.length) return const SizedBox.shrink();
              final entry = entries[i];
              return IconButton(
                tooltip: 'Track info',
                icon: const Icon(Icons.info_outline),
                onPressed: () => showTrackInfo(context, entry.item, resource: entry.resource),
              );
            },
          ),
          const QueueButton(),
        ],
      ),
      body: StreamBuilder<MediaItem?>(
        stream: player.mediaItem,
        builder: (context, snap) {
          final item = snap.data;
          if (item == null) return const Center(child: Text('Nothing playing'));
          final composer = item.extras?['composer'] as String?;
          final cover = LayoutBuilder(
            builder: (context, box) {
              final size = math.min(box.maxWidth, box.maxHeight - 16).clamp(0.0, 420.0);
              return size < 80 ? const SizedBox.shrink() : Center(child: CoverArt(item.artUri, size: size));
            },
          );
          final details = <Widget>[
            if (composer != null)
              Text(
                composer,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(color: theme.colorScheme.primary),
              ),
            Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleLarge),
            if (item.artist != null)
              Text(item.artist!, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleSmall),
            if (item.album != null)
              Text(
                item.album!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            const SizedBox(height: 8),
            PlaybackProgress(key: ValueKey(item.id), duration: item.duration),
            const PlaybackControls(),
          ];
          final output = ListenableBuilder(
            listenable: player.outputListenable,
            builder: (context, _) => Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (item.extras?['format'] case final String format)
                      Flexible(
                        child: FormatChip(format: format, others: item.extras?['otherFormats'] as String?),
                      ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: ActionChip(
                        avatar: Icon(player.output.isLocal ? Icons.smartphone : Icons.speaker, size: 18),
                        label: Text(player.output.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                        onPressed: () => showOutputPicker(context),
                      ),
                    ),
                  ],
                ),
                PlaybackVolume(output: player.output),
              ],
            ),
          );
          // Everything on one screen, no scrolling: the cover takes the
          // height the rest leaves, and long titles are cut short. A phone
          // turned on its side hasn't the height for one column, so the
          // cover, output and volume go on the left and the track on the
          // right.
          return Padding(
            padding: EdgeInsets.fromLTRB(32, 0, 32, 8 + MediaQuery.paddingOf(context).bottom),
            child: LayoutBuilder(
              builder: (context, box) {
                if (box.maxWidth > box.maxHeight && box.maxHeight < 480) {
                  return Row(
                    children: [
                      Expanded(child: Column(children: [Expanded(child: cover), output])),
                      const SizedBox(width: 24),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: details,
                        ),
                      ),
                    ],
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [Expanded(child: cover), ...details, output],
                );
              },
            ),
          );
        },
      ),
    );
  }
}

class QueueButton extends StatelessWidget {
  final bool showLabel;
  final ValueChanged<Widget>? onOpen;

  const QueueButton({super.key, this.showLabel = false, this.onOpen});

  @override
  Widget build(BuildContext context) {
    void push(Widget page) => Navigator.push(context, LibraryPageRoute<void>(builder: (_) => page));
    void open() => (onOpen ?? push)(const _QueuePage());
    const icon = Icon(Icons.queue_music);
    if (!showLabel) return IconButton(tooltip: 'Queue', icon: icon, onPressed: open);
    return PlayerShortcut(onPressed: open, icon: icon, label: const Text('Queue'));
  }
}

/// The wide mini player shows the time left beside the same seek control.
class PlaybackProgress extends StatefulWidget {
  final Duration? duration;
  final bool compact;

  const PlaybackProgress({super.key, required this.duration, this.compact = false});

  @override
  State<PlaybackProgress> createState() => _PlaybackProgressState();
}

class _PlaybackProgressState extends State<PlaybackProgress> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    return StreamBuilder<Duration>(
      stream: player.positions,
      builder: (context, snap) {
        final max = math.max(0.0, widget.duration?.inMilliseconds.toDouble() ?? 0.0);
        final value = (_dragging ?? snap.data?.inMilliseconds.toDouble() ?? 0.0).clamp(0.0, max);
        final elapsed = Duration(milliseconds: value.round());
        final slider = Slider(
          value: value,
          max: max == 0 ? 1 : max,
          onChanged: max == 0 ? null : (v) => setState(() => _dragging = v),
          onChangeEnd: (v) {
            player.seek(Duration(milliseconds: v.round()));
            setState(() => _dragging = null);
          },
        );
        // Tabular digits stop 1 and 8 from moving the colons or the slider.
        const clock = TextStyle(fontFeatures: [FontFeature.tabularFigures()]);
        final duration = widget.duration;
        final time = Text(formatDuration(elapsed, padTo: duration), style: clock, textDirection: TextDirection.ltr);
        final remaining = duration != null && duration > Duration.zero
            ? Text('-${formatDuration(duration - elapsed, padTo: duration)}', style: clock, textDirection: TextDirection.ltr)
            : const SizedBox.shrink();
        if (widget.compact && max > 0) {
          return Row(children: [time, Expanded(child: slider), remaining]);
        }
        return Column(
          children: [
            slider,
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [time, remaining],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The mini player shares the transport buttons but leaves playback modes here.
class PlaybackControls extends StatelessWidget {
  final bool compact;

  const PlaybackControls({super.key, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    return StreamBuilder<PlaybackState>(
      stream: player.playbackState,
      initialData: player.playbackState.value,
      builder: (context, snap) {
        final s = snap.data;
        final playing = s?.playing ?? false;
        final buffering = s?.processingState == AudioProcessingState.buffering;
        final icon = Icon(playing ? Icons.pause : Icons.play_arrow);
        final toggle = playing ? player.pause : player.play;
        final label = playing ? 'Pause' : 'Play';
        final buttons = [
          IconButton(
            tooltip: 'Previous track',
            iconSize: compact ? 24 : 40,
            icon: const Icon(Icons.skip_previous),
            onPressed: player.skipToPrevious,
          ),
          if (!compact) const SizedBox(width: 16),
          if (buffering)
            compact
                ? const Padding(
                    padding: EdgeInsets.all(12),
                    child: SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                : const SizedBox.square(dimension: 72, child: CircularProgressIndicator())
          else if (compact)
            IconButton.filled(tooltip: label, icon: icon, onPressed: toggle)
          else
            IconButton.filled(tooltip: label, iconSize: 56, icon: icon, onPressed: toggle),
          if (!compact) const SizedBox(width: 16),
          IconButton(
            tooltip: 'Next track',
            iconSize: compact ? 24 : 40,
            icon: const Icon(Icons.skip_next),
            onPressed: player.skipToNext,
          ),
        ];
        if (compact) return Row(mainAxisSize: MainAxisSize.min, children: buttons);
        return ValueListenableBuilder<bool>(
          valueListenable: AppServices.instance.shuffleAndRepeat,
          builder: (context, offered, _) => Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (offered) ...[
                _ModeButton(
                  icon: Icons.shuffle,
                  on: s?.shuffleMode == AudioServiceShuffleMode.all,
                  tooltip: s?.shuffleMode == AudioServiceShuffleMode.all ? 'Shuffle off' : 'Shuffle',
                  onPressed: player.toggleShuffle,
                ),
                const SizedBox(width: 4),
              ],
              ...buttons,
              if (offered) ...[
                const SizedBox(width: 4),
                _ModeButton(
                  icon: s?.repeatMode == AudioServiceRepeatMode.one ? Icons.repeat_one : Icons.repeat,
                  on: (s?.repeatMode ?? AudioServiceRepeatMode.none) != AudioServiceRepeatMode.none,
                  tooltip: switch (s?.repeatMode) {
                    AudioServiceRepeatMode.all => 'Repeat all; tap for repeat one',
                    AudioServiceRepeatMode.one => 'Repeat one; tap for off',
                    _ => 'Repeat',
                  },
                  onPressed: player.cycleRepeat,
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// Shuffle or repeat: in the accent colour while on, faded while off.
class _ModeButton extends StatelessWidget {
  final IconData icon;
  final bool on;
  final String tooltip;
  final VoidCallback onPressed;

  const _ModeButton({required this.icon, required this.on, required this.tooltip, required this.onPressed});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      iconSize: 26,
      tooltip: tooltip,
      isSelected: on,
      color: on ? scheme.primary : scheme.onSurfaceVariant.withValues(alpha: 0.6),
      icon: Icon(icon),
      onPressed: onPressed,
    );
  }
}

class PlaybackVolume extends StatelessWidget {
  final Output output;
  final bool compact;

  const PlaybackVolume({super.key, required this.output, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final out = output;
    if (out is RendererOutput) return _Volume(key: ObjectKey(out), output: out, compact: compact);
    if (out.isLocal) return _PhoneVolume(compact: compact);
    return const SizedBox.shrink();
  }
}

/// One slider for both layouts. The mini player opens it above the speaker.
class _VolumeControl extends StatelessWidget {
  final Widget slider;
  final double value;
  final String? level;
  final bool compact;
  final VoidCallback? onOpen;

  const _VolumeControl({
    required this.slider,
    required this.value,
    required this.compact,
    this.level,
    this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    if (compact) {
      return MenuAnchor(
        onOpen: onOpen,
        menuChildren: [
          SizedBox(
            width: 48,
            height: math.min(360.0, MediaQuery.sizeOf(context).height * 0.65),
            child: RotatedBox(quarterTurns: 3, child: slider),
          ),
        ],
        builder: (context, controller, _) => PlayerShortcut(
          onPressed: controller.isOpen ? controller.close : controller.open,
          icon: Icon(value == 0 ? Icons.volume_off : Icons.volume_up, semanticLabel: 'Volume'),
          label: Text(level ?? '${(value * 100).round()}%'),
        ),
      );
    }
    return Row(
      children: [
        const Icon(Icons.volume_down),
        Expanded(child: slider),
        const Icon(Icons.volume_up),
        if (level != null) SizedBox(width: 40, child: Text(level!, textAlign: TextAlign.end)),
      ],
    );
  }
}

/// The usual track with a tick where the renderer applies no gain (0 dB),
/// [at] being that point's place along the slider, 0 to 1.
class _UnityTrackShape extends RoundedRectSliderTrackShape {
  final double at;
  final Color color;

  const _UnityTrackShape(this.at, this.color);

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required TextDirection textDirection,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isDiscrete = false,
    bool isEnabled = false,
    double additionalActiveTrackHeight = 2,
  }) {
    super.paint(context, offset,
        parentBox: parentBox,
        sliderTheme: sliderTheme,
        enableAnimation: enableAnimation,
        textDirection: textDirection,
        thumbCenter: thumbCenter,
        secondaryOffset: secondaryOffset,
        isDiscrete: isDiscrete,
        isEnabled: isEnabled,
        additionalActiveTrackHeight: additionalActiveTrackHeight);
    final track = getPreferredRect(
        parentBox: parentBox, offset: offset, sliderTheme: sliderTheme, isEnabled: isEnabled, isDiscrete: isDiscrete);
    final fraction = textDirection == TextDirection.rtl ? 1 - at : at;
    final x = track.left + track.width * fraction.clamp(0, 1);
    final half = track.height / 2 + 5;
    context.canvas.drawLine(
      Offset(x, track.center.dy - half),
      Offset(x, track.center.dy + half),
      Paint()
        ..color = color
        ..strokeWidth = 2,
    );
  }
}

/// A network player's volume, kept in step with the side buttons.
class _Volume extends StatefulWidget {
  final RendererOutput output;
  final bool compact;

  const _Volume({super.key, required this.output, required this.compact});

  @override
  State<_Volume> createState() => _VolumeState();
}

class _VolumeState extends State<_Volume> {
  void Function()? _unwatch;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    // It may have been changed from elsewhere since it was last read: on
    // the renderer itself, with its knob or remote, or from another app.
    // Keep reading while this is on screen; not while the app is in the
    // background, where it keeps running to feed the renderer.
    _lifecycle = AppLifecycleListener(onResume: _watch, onHide: _unwatchNow);
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.hidden &&
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.paused) {
      _watch();
    }
  }

  void _watch() {
    _unwatch ??= widget.output.watchVolume();
    unawaited(widget.output.readVolume());
  }

  void _unwatchNow() {
    _unwatch?.call();
    _unwatch = null;
  }

  @override
  void dispose() {
    _unwatchNow();
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.output.volume,
    builder: (context, volume, _) {
      if (volume == null) return const SizedBox.shrink();
      final out = widget.output;
      final value = out.toSlider(volume);
      final unity = out.unity;
      Widget slider = Slider(
        value: value,
        allowedInteraction: widget.compact ? SliderInteraction.slideOnly : null,
        onChanged: (v) => out.setVolume(out.fromSlider(v)),
      );
      if (unity != null) {
        slider = SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackShape: _UnityTrackShape(
                out.toSlider(unity), Theme.of(context).colorScheme.onSurface),
          ),
          child: slider,
        );
      }
      return _VolumeControl(
        compact: widget.compact,
        value: value,
        level: out.atUnity ? '0 dB' : '${out.volumeLevel ?? volume}',
        onOpen: out.readVolume,
        slider: slider,
      );
    },
  );
}

/// The phone's media volume, kept in step with the side buttons.
class _PhoneVolume extends StatefulWidget {
  final bool compact;

  const _PhoneVolume({required this.compact});

  @override
  State<_PhoneVolume> createState() => _PhoneVolumeState();
}

class _PhoneVolumeState extends State<_PhoneVolume> {
  double? _volume;
  bool _dragging = false;
  StreamSubscription<double>? _changes;

  @override
  void initState() {
    super.initState();
    SystemVolume.get().then((v) {
      if (!mounted || v == null) return;
      setState(() => _volume = v);
      _changes = SystemVolume.changes.listen((value) {
        if (mounted && !_dragging) setState(() => _volume = value);
      });
    });
  }

  @override
  void dispose() {
    _changes?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_volume == null) return const SizedBox.shrink();
    return _VolumeControl(
      compact: widget.compact,
      value: _volume!.clamp(0, 1),
      slider: Slider(
        value: _volume!.clamp(0, 1),
        allowedInteraction: widget.compact ? SliderInteraction.slideOnly : null,
        onChangeStart: (_) => _dragging = true,
        onChanged: (v) {
          setState(() => _volume = v);
          SystemVolume.set(v);
        },
        onChangeEnd: (v) {
          _dragging = false;
          // The popup already sent each drag update. Lifting a finger
          // after a tap must never write the volume back to the device.
          if (!widget.compact) SystemVolume.set(v);
        },
      ),
    );
  }
}

class _QueuePage extends StatelessWidget {
  const _QueuePage();

  @override
  Widget build(BuildContext context) {
    final player = AppServices.instance.player;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Queue'),
        actions: [
          IconButton(
            tooltip: 'Clear queue',
            icon: const Icon(Icons.clear_all),
            onPressed: () async {
              await player.clearQueue();
              if (context.mounted) Navigator.pop(context);
            },
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: AppServices.instance.trackListChanges,
        builder: (_, _) => StreamBuilder<PlaybackState>(
          stream: player.playbackState,
          initialData: player.playbackState.value,
          builder: (_, state) => TrackStatus.queue(
            state.data,
            builder: (activeIndex) => StreamBuilder<List<MediaItem>>(
              stream: player.queue,
              builder: (_, _) {
                // Capture matching occurrences together, even if a queue event is still pending.
                final items = player.queue.value;
                final entries = player.entries;
                return ReorderableListView.builder(
                  buildDefaultDragHandles: false,
                  itemCount: items.length,
                  onReorderItem: player.moveQueueItem,
                  itemBuilder: (context, i) => _row(context, items[i], entries.elementAtOrNull(i), i,
                      current: i == state.data?.queueIndex, playing: i == activeIndex),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _row(BuildContext context, MediaItem item, QueueEntry? entry, int index,
      {required bool current, required bool playing}) {
    final app = AppServices.instance;
    final player = app.player;
    return Dismissible(
      key: ObjectKey(item),
      direction: DismissDirection.endToStart,
      background: Container(
        color: Theme.of(context).colorScheme.errorContainer,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 24),
        child: const Icon(Icons.delete_outline),
      ),
      onDismissed: (_) => player.removeQueueItemAt(index),
      child: TrackTile(
        dense: true,
        title: item.title,
        subtitle: entry == null ? null : app.trackDetails.subtitleFor(entry.item),
        number: index + 1,
        artUri: item.artUri,
        duration: item.duration,
        showArtwork: app.trackArtwork.value,
        playing: playing,
        // The current entry stays put even while playback is idle.
        action: current
            ? const SizedBox(width: 48)
            : ReorderableDragStartListener(
                index: index,
                child: const Padding(padding: EdgeInsets.all(12), child: Icon(Icons.drag_handle)),
              ),
        onTap: () => player.skipToQueueItem(index),
        onLongPress: entry == null ? null : () => showTrackInfo(context, entry.item, resource: entry.resource),
      ),
    );
  }
}
