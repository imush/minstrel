import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:rxdart/rxdart.dart';

import '../app_services.dart';
import '../cache/cache_store.dart';
import 'cover_art.dart';

/// One subscription per list, independent of the output and of position ticks.
class PlayingTrackList extends StatefulWidget {
  final List<DidlObject> tracks;
  final Widget Function(int playingIndex) builder;

  const PlayingTrackList({super.key, required this.tracks, required this.builder});

  @override
  State<PlayingTrackList> createState() => _PlayingTrackListState();
}

class _PlayingTrackListState extends State<PlayingTrackList> {
  final _player = AppServices.instance.player;

  // A replacement queue can start at the same index with the same play state.
  // Use the original item even when the actual URL belongs to a cache or relay.
  late final _playing = Rx.combineLatest2(
    _player.playbackState,
    _player.queue,
    (PlaybackState state, List<MediaItem> _) {
      final index = state.queueIndex;
      final entries = _player.entries;
      if (index == null || index < 0 || index >= entries.length) return null;
      final phase = _phaseOf(state);
      return phase == null ? null : (entries[index].item, phase);
    },
  ).distinct();

  @override
  Widget build(BuildContext context) => StreamBuilder<(DidlItem, _Phase)?>(
    stream: _playing,
    builder: (_, snapshot) {
      final current = snapshot.data;
      return TrackStatus._(
        current?.$2,
        child: widget.builder(_playingIndex(widget.tracks, current?.$1)),
      );
    },
  );
}

_Phase? _phaseOf(PlaybackState state) => switch (state.processingState) {
  AudioProcessingState.ready => state.playing ? _Phase.playing : _Phase.paused,
  AudioProcessingState.loading || AudioProcessingState.buffering => _Phase.buffering,
  _ => null,
};

enum _Phase {
  playing('Now playing', Icons.play_arrow_rounded),
  paused('Paused', Icons.pause_rounded),
  buffering('Buffering', Icons.hourglass_empty_rounded);

  const _Phase(this.label, this.icon);
  final String label;
  final IconData icon;
}

// The active marker shares the list's subscription, including when its row
// stays the same but the output pauses, resumes or starts buffering.
class TrackStatus extends InheritedWidget {
  const TrackStatus._(this._phase, {required super.child});
  final _Phase? _phase;

  // The queue already knows the exact occurrence, even for repeated tracks.
  factory TrackStatus.queue(PlaybackState? state, {required Widget Function(int? activeIndex) builder}) {
    final phase = state == null ? null : _phaseOf(state);
    return TrackStatus._(phase, child: builder(phase == null ? null : state?.queueIndex));
  }

  @override
  bool updateShouldNotify(TrackStatus oldWidget) => _phase != oldWidget._phase;
}

// Prefer the actual row, then its server occurrence. Only fall back to the
// recording when looking at another listing, e.g. the album behind a playlist.
int _playingIndex(List<DidlObject> rows, DidlItem? current) {
  if (current == null || !current.isAudio) return -1;
  final exact = rows.indexOf(current);
  if (exact >= 0) return exact;
  final source = current.refId ?? current.id;
  int? reference;
  int? resource;
  late final keys = _audioKeys(current).toSet();
  for (final (index, row) in rows.indexed) {
    if (row is! DidlItem || !row.isAudio) continue;
    final sameId = current.id.isNotEmpty && row.id == current.id;
    final sameParent = row.parentId == current.parentId;
    if (row.serverUdn != null && current.serverUdn != null) {
      if (row.serverUdn != current.serverUdn) continue;
      if (sameId) return index;
      if (sameParent) continue;
      if (source.isNotEmpty && (row.refId ?? row.id) == source) reference ??= index;
    }
    // Without server identity, require matching audio before trusting row IDs.
    final sameRow = sameId && sameParent;
    if (reference != null || (resource != null && !sameRow) || keys.isEmpty) continue;
    if (_audioKeys(row).any(keys.contains)) {
      if (sameRow) return index;
      resource ??= index;
    }
  }
  return reference ?? resource ?? -1;
}

Iterable<String> _audioKeys(DidlItem item) => item.resources
    .where((r) => r.mimeType?.startsWith('audio/') ?? true)
    .map((r) => CacheStore.keyFor(r.uri)).nonNulls;

/// Shared track presentation. Each list owns its actions and numbering.
class TrackTile extends StatelessWidget {
  final String title;
  final String? subtitle;
  final int? number;
  final Uri? artUri;
  final Duration? duration;
  final bool showArtwork;
  final bool video;
  final bool playing;
  final bool checked;
  final bool dense;
  final bool enabled;
  final Widget action;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  const TrackTile({
    super.key,
    required this.title,
    required this.subtitle,
    required this.number,
    required this.artUri,
    required this.duration,
    required this.showArtwork,
    this.video = false,
    required this.playing,
    required this.action,
    required this.onTap,
    required this.onLongPress,
    this.checked = false,
    this.dense = false,
    this.enabled = true,
  });

  static const _numberGap = 8.0;

  /// A compact icon button or checkbox.
  static const _controlHeight = 40.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final numberWidth = dense ? 24.0 : 32.0;
    final hasSubtitle = subtitle?.trim().isNotEmpty ?? false;
    final cover = showArtwork ? CoverArt.track(artUri, hasSubtitle: hasSubtitle, video: video) : null;
    final tallArtwork = cover != null && hasSubtitle;
    const artworkInset = 4.0;
    // Compact vertical density caps a dense ListTile's leading widget at 40.
    final density = tallArtwork ? const VisualDensity(horizontal: -2) : VisualDensity.compact;
    final tile = ListTile(
      dense: dense,
      visualDensity: dense ? density : null,
      // Tint only the background so track details retain their normal contrast.
      tileColor: checked
          ? theme.colorScheme.primary.withValues(alpha: 0.14)
          : playing ? theme.colorScheme.primary.withValues(alpha: 0.08) : null,
      minLeadingWidth: 0,
      horizontalTitleGap: 8,
      // Leading and trailing controls sit at the top, centred on the title's
      // first line, rather than centred on a row that may wrap. The title's
      // own padding sets the row height, as the controls used to.
      minTileHeight: 0,
      minVerticalPadding: dense ? 0 : 8,
      titleAlignment: ListTileTitleAlignment.top,
      leading: cover != null
          ? Padding(
              padding: const EdgeInsets.only(top: artworkInset),
              child: Stack(children: [
                cover,
                if (playing) const Positioned.fill(child: PlayingBars()),
              ]),
            )
          : null,
      title: Builder(builder: (context) {
        final inset = math.max(0.0, (_controlHeight - _lineHeight(context)) / 2);
        return Padding(
          padding: EdgeInsets.only(top: inset, bottom: hasSubtitle ? 0 : inset),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              SizedBox(
                width: numberWidth,
                child: Text(
                  number?.toString() ?? '',
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.visible,
                  textAlign: TextAlign.right,
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ),
              const SizedBox(width: _numberGap),
              Expanded(
                child: Text(title, maxLines: dense ? 2 : 1, overflow: TextOverflow.ellipsis,
                    style: playing ? TextStyle(color: theme.colorScheme.primary, fontWeight: FontWeight.w600) : null),
              ),
            ],
          ),
        );
      }),
      subtitle: !hasSubtitle
          ? null
          : Padding(
              padding: EdgeInsetsDirectional.only(start: numberWidth + _numberGap, bottom: dense ? 6 : 4),
              child: Text(subtitle!, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
      trailing: SizedBox(
        height: _controlHeight,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (playing && !showArtwork)
            const Padding(padding: EdgeInsets.only(right: 8), child: PlayingBars()),
          Text(formatDuration(duration), style: theme.textTheme.bodySmall),
          action,
        ]),
      ),
      enabled: enabled,
      onTap: onTap,
      onLongPress: onLongPress,
    );
    // ListTile measures the text for height. Keep both insets even at small text scales.
    return tallArtwork
        ? ConstrainedBox(constraints: BoxConstraints(minHeight: cover.size + 2 * artworkInset), child: tile)
        : tile;
  }
}

/// The height of one line in the ambient text style.
double _lineHeight(BuildContext context) {
  final painter = TextPainter(
    text: TextSpan(text: '0', style: DefaultTextStyle.of(context).style),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final height = painter.height;
  painter.dispose();
  return height;
}

/// A visual playback indicator, independent of the audio signal.
class PlayingBars extends StatefulWidget {
  const PlayingBars({super.key});

  @override
  State<PlayingBars> createState() => _PlayingBarsState();
}

class _PlayingBarsState extends State<PlayingBars> with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));
  late _Phase _phase;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _phase = context.dependOnInheritedWidgetOfExactType<TrackStatus>()?._phase ?? _Phase.playing;
    if (_phase != _Phase.playing || MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: _phase.label,
    child: RepaintBoundary(
      // Shade just the indicator so rectangular covers keep their outline.
      child: Center(
        widthFactor: 1,
        heightFactor: 1,
        child: Container(
          width: 24,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(color: const Color(0xB8000000), borderRadius: BorderRadius.circular(4)),
          child: _controller.isAnimating
              ? CustomPaint(size: const Size(18, 18), painter: _BarsPainter(_controller))
              : Icon(_phase.icon, color: Colors.white, size: 20),
        ),
      ),
    ),
  );
}

class _BarsPainter extends CustomPainter {
  final Animation<double> phase;
  _BarsPainter(this.phase) : super(repaint: phase);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 3; i++) {
      final x = 3.0 + i * 6;
      final height = 8 + 6 * math.sin(2 * math.pi * phase.value * (i + 2) + i * 2);
      canvas.drawLine(Offset(x, 16), Offset(x, 16 - height), paint);
    }
  }

  @override
  bool shouldRepaint(_BarsPainter oldDelegate) => oldDelegate.phase != phase;
}
