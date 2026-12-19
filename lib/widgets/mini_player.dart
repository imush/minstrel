import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';

import '../app_services.dart';
import '../pages/now_playing_page.dart';
import 'cover_art.dart';
import 'library_page_route.dart';
import 'output_button.dart';
import 'scrolling_text.dart';

/// Keep the current list in place even if its viewport grows while covered.
Future<void> pushKeepingScrollPosition(BuildContext context, Widget page,
    {bool Function()? sameList}) async {
  final controller = PrimaryScrollController.maybeOf(context);
  final original = controller?.positions.singleOrNull;
  final offset = original?.pixels;
  final viewport = original != null && original.hasViewportDimension ? original.viewportDimension : null;

  bool restore({required bool beforeLayout}) {
    if (controller == null || offset == null) return false;
    if (!context.mounted || !(sameList?.call() ?? controller.positions.contains(original))) return false;
    final position = controller.positions.singleOrNull;
    if (position == null || !position.hasContentDimensions) return false;
    // At the original size the saved offset is more accurate than a lazy
    // list's estimate. A taller viewport may already be at its new end.
    final target = beforeLayout && position.viewportDimension == viewport
        ? offset
        : offset.clamp(position.minScrollExtent, position.maxScrollExtent).toDouble();
    if (position.pixels == target) return false;
    position.jumpTo(target);
    return true;
  }

  final route = LibraryPageRoute<void>(builder: (_) => page, restoreScroll: restore);
  await Navigator.of(context).push(route);
  if (controller == null || offset == null) return;
  await route.completed;
  // A resize or a change to the mini player can alter the available range.
  if (context.mounted && ModalRoute.isCurrentOf(context) == true) restore(beforeLayout: false);
}

/// Compact player shown under every page while something is queued.
class MiniPlayer extends StatelessWidget {
  final ValueChanged<Widget>? onOpen;

  const MiniPlayer({super.key, this.onOpen});

  @override
  Widget build(BuildContext context) {
    final recovery = AppServices.instance.rendererRecovery;
    return ValueListenableBuilder<String?>(
      valueListenable: recovery.notice,
      child: _track(context),
      builder: (context, name, child) {
        if (name == null) return child!;
        // A speaker can be selected before the first track is queued.
        return Material(
          color: Theme.of(context).colorScheme.surfaceContainer,
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  dense: true,
                  title: Semantics(
                    liveRegion: true,
                    child: Text('Connecting to $name', maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  trailing: TextButton(onPressed: recovery.disconnect, child: const Text('Cancel')),
                ),
                child!,
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _track(BuildContext context) {
    final player = AppServices.instance.player;
    void push(Widget page) => pushKeepingScrollPosition(context, page);
    final open = onOpen ?? push;
    return StreamBuilder<MediaItem?>(
      stream: player.mediaItem,
      initialData: player.mediaItem.value,
      builder: (context, snap) {
        final item = snap.data;
        if (item == null) return const SizedBox.shrink();
        final credits = (item.displaySubtitle ?? item.artist)?.trim();
        final album = item.album?.trim();
        final text = Theme.of(context).textTheme;
        return Material(
          color: Theme.of(context).colorScheme.surfaceContainer,
          child: SafeArea(
            top: false,
            child: InkWell(
              key: const ValueKey('mini-player'),
              onTap: () => open(const NowPlayingPage()),
              child: ValueListenableBuilder<bool>(
                valueListenable: AppServices.instance.largerMiniPlayer(context),
                builder: (context, larger, _) => LayoutBuilder(builder: (context, constraints) {
                  final width = constraints.maxWidth - 24;
                  final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
                  final narrow = larger && width < 480;
                  final shortcuts = larger && width >= 640 && scale <= 1.5;
                  final seek = shortcuts && width >= 900 * scale.clamp(1, 1.5) && (item.duration?.inMilliseconds ?? 0) > 0;
                  final details = Row(
                    children: [
                      CoverArt(item.artUri, size: larger ? 48 : 44),
                      const SizedBox(width: 12),
                      Expanded(
                        child: DefaultTextStyle.merge(
                          style: text.bodySmall,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              ScrollingText(item.title, style: text.bodyMedium),
                              if (larger) ...[
                                if (credits != null && credits.isNotEmpty) Text(credits),
                                if (album != null && album.isNotEmpty) Text(album),
                              ] else
                                ListenableBuilder(
                                  listenable: player.outputListenable,
                                  builder: (context, _) => Text([
                                    if (credits != null && credits.isNotEmpty) credits,
                                    player.output.name,
                                  ].join(' · ')),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  );
                  const edge = 2.0;
                  const output = OutputButton(showName: true);
                  const controls = PlaybackControls(compact: true);
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!seek)
                        StreamBuilder<Duration>(
                          stream: player.positions,
                          builder: (context, s) {
                            final pos = s.data ?? Duration.zero;
                            final dur = item.duration;
                            final v = dur == null || dur.inMilliseconds == 0
                                ? 0.0
                                : (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0);
                            return LinearProgressIndicator(value: v, minHeight: edge);
                          },
                        ),
                      Padding(
                        // Count the progress line as the top inset.
                        padding: EdgeInsets.fromLTRB(12, seek ? edge : 0, 12, edge),
                        child: narrow
                            ? Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  details,
                                  Row(children: [Expanded(child: output), controls]),
                                ],
                              )
                            : Row(
                                children: [
                                  Expanded(child: details),
                                  controls,
                                  if (seek)
                                    Expanded(
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 12),
                                        child: PlaybackProgress(
                                          key: ValueKey(item.id),
                                          duration: item.duration,
                                          compact: true,
                                        ),
                                      ),
                                    ),
                                  if (larger) const SizedBox(width: 132, child: output),
                                  if (shortcuts) ...[
                                    QueueButton(showLabel: true, onOpen: open),
                                    ListenableBuilder(
                                      listenable: player.outputListenable,
                                      builder: (context, _) => PlaybackVolume(output: player.output, compact: true),
                                    ),
                                  ],
                                ],
                              ),
                      ),
                    ],
                  );
                }),
              ),
            ),
          ),
        );
      },
    );
  }
}
