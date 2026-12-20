import 'dart:io';

import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_services.dart';
import '../boolean_preference.dart';
import '../cache/cache_store.dart';
import '../cache/device_storage.dart';
import 'diagnostics_page.dart';
import 'offline_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  static const _original = 'original';
  final _app = AppServices.instance;

  Future<void> _openGuide() async {
    final guide = Uri.parse('https://minstrelplayer.org/app#settings');
    try {
      if (await launchUrl(guide, mode: LaunchMode.externalApplication)) return;
    } on Exception catch (error) {
      debugPrint('Could not open the user guide: $error');
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text("Couldn't open the user guide"),
        content: SelectableText(guide.toString()),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        ],
      ),
    );
  }

  /// Which homes can compress: it needs ffmpeg on their launchpad.
  String _compressionNote() {
    const what = 'Music from home played on this device over mobile data or elsewhere. '
        'Music at home, and anything passed on to a player on this network, '
        'always gets the original.';
    final homes = _app.homes.homes;
    if (homes.isEmpty) return what;
    final able = homes.where((h) => _app.homes.proxy.canCompress(h.id)).map((h) => h.name).toList();
    if (able.length == homes.length) return what;
    if (able.isEmpty) return '$what\n\nNone of your homes\' launchpads can compress yet (it needs ffmpeg), so originals are sent.';
    return '$what\n\nOnly ${able.join(', ')} can compress; others send originals.';
  }

  @override
  Widget build(BuildContext context) {
    final player = _app.player;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        actions: [
          IconButton(tooltip: 'User guide', icon: const Icon(Icons.help_outline), onPressed: _openGuide),
        ],
      ),
      body: ListView(
        children: [
          const ListTile(title: Text('Quality'), dense: true),
          RadioGroup<QualityPreference>(
            groupValue: player.preference,
            onChanged: (v) {
              if (v == null) return;
              _app.setQualityPreference(v);
              setState(() {});
            },
            child: const Column(children: [
              RadioListTile(
                value: QualityPreference.best,
                title: Text('Best available'),
                subtitle: Text('Original files, lossless where the player supports it'),
              ),
              RadioListTile(
                value: QualityPreference.dataSaver,
                title: Text('Data saver'),
                subtitle: Text('The smallest version the server offers, for cellular'),
              ),
            ]),
          ),
          const Divider(),
          const ListTile(title: Text('Away from home'), dense: true),
          // Not a saved preference: it lasts while the phone is on the
          // network it was given on. Shown only where it means something,
          // and the subtitle has to say it doesn't stick, or it reads as a
          // bug when it comes back off.
          if (_app.relay.allowed)
            SwitchListTile(
              value: true,
              title: const Text('Play home music on players here'),
              subtitle: Text('On for this network (${_app.relay.network}). '
                  'Anyone on it can reach the tracks you have queued. '
                  'Turns off by itself when you leave.'),
              onChanged: (_) async {
                await _app.relay.revoke();
                if (mounted) setState(() {});
              },
            ),
          ListTile(
            subtitle: Text(_compressionNote()),
            dense: true,
          ),
          RadioGroup<String>(
            groupValue: _app.compression ?? _original,
            onChanged: (v) {
              if (v == null) return;
              _app.setCompression(v == _original ? null : v);
              setState(() {});
            },
            child: const Column(children: [
              RadioListTile(
                value: _original,
                title: Text('Original quality'),
                subtitle: Text('Lossless files as they are, about 1 MB a minute for CD quality'),
              ),
              RadioListTile(value: 'aac-320', title: Text('High'), subtitle: Text('AAC 320 kbit/s, about 2.4 MB a minute')),
              RadioListTile(value: 'aac-256', title: Text('Very good'), subtitle: Text('AAC 256 kbit/s, about 1.9 MB a minute')),
              RadioListTile(value: 'aac-192', title: Text('Good'), subtitle: Text('AAC 192 kbit/s, about 1.4 MB a minute')),
              RadioListTile(value: 'aac-128', title: Text('Data saver'), subtitle: Text('AAC 128 kbit/s, about 1 MB a minute')),
            ]),
          ),
          const Divider(),
          const _OfflineCache(),
          const Divider(),
          SecondLineSettings(albums: _app.albumDetails, tracks: _app.trackDetails),
          const Divider(),
          const ListTile(title: Text('Optional features'), dense: true),
          _PlayFromHereSettings(app: _app),
          PreferenceSwitch(
            preference: _app.shuffleAndRepeat,
            title: 'Shuffle and repeat',
            subtitle: 'Buttons on the player, the lock screen and in the car',
          ),
          PreferenceSwitch(
            preference: _app.largerMiniPlayer(context),
            title: 'Larger mini player',
            subtitle: 'Show the album and output separately, with extra controls when space allows.',
          ),
          PreferenceSwitch(
            preference: _app.trackArtwork,
            title: 'Show track artwork',
            subtitle: 'Show thumbnails in albums, folders, search results, the queue and the playlist editor',
          ),
          PreferenceSwitch(
            preference: _app.serverPlaylists,
            title: 'Edit server playlists',
            subtitle: 'Create and edit playlists on compatible servers at home or through a launchpad with write access.',
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.network_check),
            title: const Text('Network diagnostics'),
            subtitle: const Text('A report to send when servers or a home don\'t show up'),
            onTap: () => Navigator.push(
                context, MaterialPageRoute<void>(builder: (_) => const DiagnosticsPage())),
          ),
          // The version stays last, below every setting.
          const AppVersion(),
        ],
      ),
    );
  }
}

class SecondLineSettings extends StatelessWidget {
  final BoolPreference albums;
  final TrackDetailsPreference tracks;

  const SecondLineSettings({super.key, required this.albums, required this.tracks});

  @override
  Widget build(BuildContext context) => Column(children: [
        const ListTile(title: Text('Second line in lists'), dense: true),
        PreferenceSwitch(preference: albums, title: 'Albums', subtitle: 'Artist and year'),
        TrackDetailsSettings(preference: tracks),
      ]);
}

class TrackDetailsSettings extends StatelessWidget {
  final TrackDetailsPreference preference;

  const TrackDetailsSettings({super.key, required this.preference});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: preference.changes,
        builder: (context, _) => Column(children: [
          PreferenceSwitch(
            preference: preference.enabled,
            title: 'Tracks',
            subtitle: 'Choose which fields to show below the track title',
          ),
          if (preference.enabled.value)
            for (final entry in preference.fields.entries)
              CheckboxListTile(
                title: Text(entry.key.label),
                dense: true,
                value: entry.value.value,
                onChanged: (value) => entry.value.saveFrom(context, value == true),
              ),
        ]),
      );
}

/// Music kept on this phone, so it plays away from home and when home
/// can't be reached.
class _OfflineCache extends StatefulWidget {
  const _OfflineCache();

  @override
  State<_OfflineCache> createState() => _OfflineCacheState();
}

class _OfflineCacheState extends State<_OfflineCache> {
  final _app = AppServices.instance;
  Future<StorageSpace?> _space = DeviceStorage.space();

  /// While a finger is on the slider, what it says rather than what is set.
  double? _dragging;

  /// Asks the device for its free space again, after something changed it.
  ///
  /// The future is made first and only then stored: handing setState a
  /// closure that returns one is an error, and an arrow body returns what
  /// it assigns.
  void _remeasure() {
    final asking = DeviceStorage.space();
    setState(() {
      _space = asking;
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _app.cache,
        builder: (context, _) => FutureBuilder<StorageSpace?>(
          future: _space,
          builder: (context, snap) => _section(context, snap.data),
        ),
      );

  Widget _section(BuildContext context, StorageSpace? space) {
    final cache = _app.cache;
    final on = cache.enabled;
    final held = cache.bytes;
    final budgetGb = (cache.budget / gigabyte).round();
    // The slider can reach whatever is free plus what the cache already
    // holds, since that space comes back as it is re-used.
    final roomGb = ((space?.free ?? 0) + held) ~/ gigabyte;
    final maxGb = [roomGb, budgetGb, 1].reduce((a, b) => a > b ? a : b).clamp(1, 512);
    final showGb = (_dragging ?? budgetGb.toDouble()).clamp(1, maxGb).round();
    final dim = on ? null : TextStyle(color: Theme.of(context).disabledColor);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const ListTile(title: Text('Offline'), dense: true),
        SwitchListTile(
          value: on,
          title: const Text('Keep music on this device'),
          subtitle: const Text(
              'Tracks you play are saved while you are at home, so they play '
              'away from home and when home can\'t be reached.'),
          onChanged: (v) => v ? _turnOn() : _turnOff(context),
        ),
        if (on && (Platform.isIOS || Platform.isAndroid)) ...[
          ListTile(
            title: const Text('Preload upcoming tracks'),
            subtitle: const Text('Save the playing track and up to this many upcoming tracks on Wi-Fi. '
                'Applies to new queues on this device.'),
            trailing: DropdownButton<int>(
              value: _app.preloadTracks,
              items: [
                const DropdownMenuItem(value: 0, child: Text('Off')),
                for (var count = 1; count <= 3; count++)
                  DropdownMenuItem(value: count, child: Text('$count')),
              ],
              onChanged: (count) async {
                if (count == null) return;
                await _app.setPreloadTracks(count);
                if (mounted) setState(() {});
              },
            ),
          ),
          if (_app.preloadTracks > 0) ...[
            PreferenceSwitch(
              preference: _app.preloadCellular,
              title: 'Also preload on cellular',
              subtitle: 'Keep music ready through gaps in reception. Tracks you skip may already have used mobile data.',
            ),
            PreferenceSwitch(
              preference: _app.parallelDownloads,
              title: 'Parallel downloads',
              subtitle: 'Preload the next track while the current one downloads. '
                  'Playback takes priority if the connection slows.',
            ),
          ],
        ],
        ListTile(
          title: Text(on ? 'Room for music and artwork' : 'Room for artwork'),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (on) Slider(
                value: showGb.toDouble(),
                min: 1,
                max: maxGb.toDouble(),
                divisions: maxGb > 1 ? maxGb - 1 : null,
                label: '$showGb GB',
                onChanged: (v) => setState(() => _dragging = v),
                onChangeEnd: (v) async {
                  final wanted = v.round() * gigabyte;
                  // Dropping this clears the slider back to what is stored,
                  // which is what shows if the change is turned down.
                  setState(() => _dragging = null);
                  // Pins have to fit: they are the one thing eviction
                  // cannot reclaim, so a limit below them would be a limit
                  // the cache could never keep.
                  if (wanted < cache.pinnedBytes) {
                    await _refuseShrink(context);
                    return;
                  }
                  if (wanted < cache.bytes && !await _confirmShrink(context, wanted)) {
                    return;
                  }
                  await _app.setCacheBudget(wanted);
                  _remeasure();
                },
              ),
              Text(_summary(held, _dragging == null ? cache.storageLimit : showGb * gigabyte, space)),
            ],
          ),
        ),
        if (on) ..._notices(context, space),
        ListTile(
          leading: const Icon(Icons.library_music_outlined),
          title: Text('See what is here', style: dim),
          onTap: on
              ? () => Navigator.push(
                  context, MaterialPageRoute(builder: (_) => const OfflinePage()))
              : null,
        ),
        if (held > 0) ...[
          // Only worth offering apart when a pin would survive it.
          if (cache.pinnedBytes > 0 && cache.unpinnedBytes > 0)
            ListTile(
              leading: const Icon(Icons.cleaning_services_outlined),
              title: const Text('Free up space'),
              subtitle: Text('Removes ${formatBytes(cache.unpinnedBytes)}, '
                  'keeping the ${formatBytes(cache.pinnedBytes)} you pinned'),
              onTap: () => _freeUpSpace(context),
            ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: Text(cache.pinnedBytes > 0 ? 'Clear everything, pinned included' : 'Clear it now'),
            subtitle: Text('Frees ${formatBytes(held)}'),
            onTap: () => _clear(context),
          ),
        ],
      ],
    );
  }

  /// What is held, what it may grow to, and what the phone has left.
  String _summary(int held, int budget, StorageSpace? space) {
    final line = 'Holding ${formatBytes(held)} of ${formatBytes(budget)}';
    return space == null ? line : '$line · ${formatBytes(space.free)} free on this device';
  }

  /// Why nothing is being saved, when that is the case. Worth saying: the
  /// feature looks broken otherwise.
  List<Widget> _notices(BuildContext context, StorageSpace? space) {
    final cache = _app.cache;
    final String? why;
    if (space != null && space.full >= CacheStore.brake) {
      why = 'This phone is nearly full, so nothing new is being saved. '
          'Clear the cache, or remove other files, to start again.';
    } else if (cache.budget <= 0) {
      why = 'No room is set aside, so nothing is being saved.';
    } else if (cache.pinnedFillBudget) {
      why = 'Pinned music fills the space, so nothing new is being saved. '
          'Unpin something, or allow more room.';
    } else {
      why = null;
    }
    if (why == null) return const [];
    return [
      ListTile(
        leading: Icon(Icons.warning_amber_rounded, color: Theme.of(context).colorScheme.error),
        title: Text(why, style: Theme.of(context).textTheme.bodyMedium),
      ),
    ];
  }

  /// Asks before lowering the limit past what is already held, since that
  /// deletes music rather than only limiting what is kept in future.
  Future<bool> _confirmShrink(BuildContext context, int wanted) async {
    final cache = _app.cache;
    // Pins are not evicted, so they are not what gets freed.
    final loose = cache.bytes - cache.pinnedBytes;
    final going = (cache.bytes - wanted).clamp(0, loose);
    final agreed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(going > 0 ? 'Remove ${formatBytes(going)} of music?' : 'Allow less room?'),
        content: Text([
          if (going > 0)
            'Lowering the limit to ${formatBytes(wanted)} removes about '
                '${formatBytes(going)}, the least recently played first.'
          else
            'Everything here is pinned, so nothing can be removed to fit '
                '${formatBytes(wanted)}.',
          if (cache.pinnedBytes > 0 && going > 0) 'Pinned music is kept.',
        ].join(' ')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(going > 0 ? 'Remove' : 'Allow less')),
        ],
      ),
    );
    return agreed == true;
  }

  Future<void> _turnOn() async {
    await _app.setCacheEnabled(true);
    _remeasure();
  }

  /// Turning it off deletes what is held, so it asks first.
  Future<void> _turnOff(BuildContext context) async {
    final cache = _app.cache;
    if (cache.bytes > 0 && !await _confirm(context, 'Stop keeping music here?')) return;
    await _app.setCacheEnabled(false);
    _remeasure();
  }

  /// Says why the limit cannot go that low, rather than quietly setting a
  /// limit the cache would always be over.
  Future<void> _refuseShrink(BuildContext context) async {
    final pinned = _app.cache.pinnedBytes;
    final least = (pinned + gigabyte - 1) ~/ gigabyte;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Pinned music needs the room'),
        content: Text(
          'You have pinned ${formatBytes(pinned)}, and pinned music is never '
          'removed to make room. Unpin some of it, or allow at least '
          '$least GB.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK')),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const OfflinePage()));
            },
            child: const Text('See what is pinned'),
          ),
        ],
      ),
    );
  }

  /// Removes what merely accumulated, keeping what was pinned on purpose.
  Future<void> _freeUpSpace(BuildContext context) async {
    final cache = _app.cache;
    final going = cache.unpinnedBytes;
    final agreed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Free ${formatBytes(going)}?'),
        content: Text(
          'This removes the music that built up from listening, and keeps the '
          '${formatBytes(cache.pinnedBytes)} you pinned.\n\n'
          'Your library at home is untouched, and anything you play again is '
          'kept afresh.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Free it')),
        ],
      ),
    );
    if (agreed != true) return;
    _app.cacheFetcher.forgetUnpinned();
    await cache.clearUnpinned();
    _remeasure();
  }

  Future<void> _clear(BuildContext context) async {
    if (!await _confirm(context, 'Clear everything kept here?')) return;
    await _app.cacheFetcher.forget();
    await _app.cache.clear();
    _remeasure();
  }

  Future<bool> _confirm(BuildContext context, String title) async {
    final cache = _app.cache;
    final pinned = cache.entries.where((e) => e.pinned).length;
    final agreed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(
          'This deletes the ${formatBytes(cache.bytes)} of ${cache.enabled ? 'music and artwork' : 'artwork'} on this device'
          '${pinned == 0 ? '' : ', including $pinned pinned ${pinned == 1 ? 'track' : 'tracks'}'}.\n\n'
          'Your library at home is untouched.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Keep it')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    return agreed == true;
  }
}

/// Sizes as people read them: tenths of a gigabyte until it is big enough
/// not to matter, megabytes below that.
String formatBytes(int bytes) {
  if (bytes >= gigabyte) {
    final gb = bytes / gigabyte;
    return gb < 10 ? '${gb.toStringAsFixed(1)} GB' : '${gb.round()} GB';
  }
  return '${(bytes / (1024 * 1024)).round()} MB';
}

/// The version and build, for reports from testers.
class AppVersion extends StatelessWidget {
  const AppVersion({super.key});

  static final _info = PackageInfo.fromPlatform();

  @override
  Widget build(BuildContext context) => FutureBuilder(
        future: _info,
        builder: (context, snap) => Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            snap.hasData ? 'Minstrel ${snap.data!.version} (build ${snap.data!.buildNumber})' : '',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      );
}

/// The two choices only matter, and only show, while the option is on.
class _PlayFromHereSettings extends StatelessWidget {
  final AppServices app;

  const _PlayFromHereSettings({required this.app});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([app.playFromHereOnTap, app.playFromHereEverywhere, app.playFromHereWraps]),
        builder: (context, _) {
          Widget choice<T>(String title, T group, List<(T, String, String)> options, Future<void> Function(T) save) =>
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 16),
                child: RadioGroup<T>(
                  groupValue: group,
                  onChanged: (value) {
                    if (value != null) saveSetting(context, save(value));
                  },
                  child: Column(children: [
                    ListTile(title: Text(title), dense: true),
                    for (final (value, label, detail) in options)
                      RadioListTile<T>(value: value, title: Text(label), subtitle: Text(detail)),
                  ]),
                ),
              );

          return Column(children: [
            PreferenceSwitch(
              preference: app.playFromHereOnTap,
              title: 'Play from here on tap',
              subtitle: 'Tap a track to play it and the rest of the list. Use Previous or Next to move through it.',
            ),
            if (app.playFromHereOnTap.value) ...[
              choice('Where', app.playFromHereEverywhere.value, const [
                (false, 'In the car only', 'CarPlay and Android Auto. On the phone, a tap plays just that track.'),
                (true, 'Everywhere', 'In the car and on the phone'),
              ], app.playFromHereEverywhere.setEnabled),
              choice('How far', app.playFromHereWraps.value, const [
                (false, 'To the end of the list', 'Stops after the last track'),
                (true, 'The whole list', 'After the last track, continues from the first up to the one you tapped'),
              ], app.playFromHereWraps.setEnabled),
            ],
          ]);
        },
      );
}
