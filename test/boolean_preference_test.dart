import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/app_services.dart';
import 'package:minstrel/boolean_preference.dart';
import 'package:minstrel/playback/renderer_output.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Preferences with AppPreferences {
  @override
  final SharedPreferences prefs;

  _Preferences(this.prefs);
}

void main() {
  test('a fresh install offers track details and playback controls without changing playback modes', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final settings = _Preferences(prefs);
    await settings.applyFirstRunDefaults(mobile: true);
    expect(settings.trackArtwork.value, isTrue);
    expect(settings.trackDetails.enabled.value, isTrue);
    expect(settings.trackDetails.selected.map((field) => field.label), ['Artist', 'Album']);
    expect(settings.shuffleAndRepeat.value, isTrue);
    expect(settings.playFromHereOnTap.value, isTrue);
    expect(settings.playFromHereEverywhere.value, isFalse, reason: 'the car only until the welcome screen says otherwise');
    expect(settings.playFromHereWraps.value, isFalse);
    expect(settings.shouldShowWelcome, isTrue);
    expect(settings.preloadCellular.value, isFalse);
    expect(settings.preloadTracks, 3);
    expect(prefs.getKeys(), {
      'mobilePlaybackDefaults', 'showTrackArtwork', 'showTrackDetails', 'shuffleAndRepeat', 'playFromHereOnTap',
      'playFromHereEverywhere',
    });

    await settings.trackArtwork.setEnabled(false);
    await prefs.reload();
    final restarted = _Preferences(prefs);
    await restarted.applyFirstRunDefaults(mobile: true);
    expect(restarted.shouldShowWelcome, isTrue);
    expect(restarted.trackArtwork.value, isFalse);
    expect(restarted.trackDetails.enabled.value, isTrue);
    expect(restarted.shuffleAndRepeat.value, isTrue);
    expect(restarted.playFromHereOnTap.value, isTrue);
  });

  test('an upgrade preserves implicit settings even when only the automatic budget was saved', () async {
    SharedPreferences.setMockInitialValues({'cacheBudget': 123456});
    final prefs = await SharedPreferences.getInstance();
    final settings = _Preferences(prefs);
    await settings.applyFirstRunDefaults(mobile: true);
    expect(settings.shouldShowWelcome, isFalse);
    expect(settings.preloadTracks, 0);
    expect(settings.trackArtwork.value, isFalse);
    expect(settings.trackDetails.enabled.value, isFalse);
    expect(settings.shuffleAndRepeat.value, isFalse);
    // Only the car keeps playing on from a tapped track, as it always did.
    expect(settings.playFromHereOnTap.value, isTrue);
    expect(settings.playFromHereEverywhere.value, isFalse);
    expect(prefs.getKeys(), {'cacheBudget', 'playFromHereOnTap', 'playFromHereWraps', 'playFromHereEverywhere'});
  });

  for (final on in [true, false]) {
    test('an upgrade turns Play from here on tap on in the car only, wrapping (was $on)', () async {
      SharedPreferences.setMockInitialValues({'playFromHereOnTap': on, 'cacheBudget': 1});
      final prefs = await SharedPreferences.getInstance();
      final settings = _Preferences(prefs);
      await settings.applyFirstRunDefaults(mobile: true);
      expect(settings.playFromHereOnTap.value, isTrue);
      expect(settings.playFromHereEverywhere.value, isFalse);
      expect(settings.playFromHereWraps.value, isTrue);
      // A later change in Settings stays.
      await settings.playFromHereOnTap.setEnabled(false);
      await prefs.reload();
      final restarted = _Preferences(prefs);
      await restarted.applyFirstRunDefaults(mobile: true);
      expect(restarted.playFromHereOnTap.value, isFalse);
    });
  }

  test('a fresh install restarted before the welcome screen is not taken for an upgrade', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await _Preferences(prefs).applyFirstRunDefaults(mobile: false);
    await prefs.reload();
    final restarted = _Preferences(prefs);
    await restarted.applyFirstRunDefaults(mobile: false);
    expect(restarted.playFromHereEverywhere.value, isFalse);
    expect(restarted.playFromHereWraps.value, isFalse);
  });

  test('a desktop install does not offer cellular downloads', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = _Preferences(await SharedPreferences.getInstance());
    await settings.applyFirstRunDefaults(mobile: false);
    expect(settings.shouldShowWelcome, isFalse);
    expect(settings.preloadTracks, 0);
  });

  for (final (classical, cellular) in [(false, false), (true, false), (false, true), (true, true)]) {
    test('welcome choices survive restart (classical $classical, cellular $cellular)', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final settings = _Preferences(prefs);
      await settings.applyFirstRunDefaults(mobile: true);
      final counts = <int>[];
      settings.preloadCellular.addListener(() => counts.add(settings.preloadTracks));
      await settings.finishWelcome(classical: classical, cellular: cellular);
      expect(counts, cellular ? [3] : isEmpty);
      await prefs.reload();
      final restarted = _Preferences(prefs);
      await restarted.applyFirstRunDefaults(mobile: true);
      expect(restarted.shouldShowWelcome, isFalse);
      await restarted.finishWelcome(classical: !classical, cellular: !cellular);
      expect(restarted.preloadCellular.value, cellular);
      expect(restarted.preloadTracks, 3);
      expect(restarted.trackArtwork.value, !classical);
      expect(restarted.trackDetails.enabled.value, isTrue);
      expect(restarted.trackDetails.selected.map((field) => field.label),
          classical ? ['Composer', 'Artist'] : ['Artist', 'Album']);
      expect(restarted.shuffleAndRepeat.value, !classical);
      expect(restarted.playFromHereOnTap.value, isTrue);
      expect(restarted.playFromHereEverywhere.value, !classical);
      expect(restarted.playFromHereWraps.value, !classical);
      expect(restarted.serverPlaylists.value, isFalse);
      expect(restarted.parallelDownloads.value, isFalse);
    });
  }

  test('an upgrade keeps the original credit order and explicit preload settings', () async {
    SharedPreferences.setMockInitialValues({
      'trackDetail.composer': true, 'trackDetail.album': false, 'showTrackDetails': true,
      'preloadTracks': 1, 'preloadCellular': true,
    });
    final settings = _Preferences(await SharedPreferences.getInstance());
    await settings.applyFirstRunDefaults(mobile: true);
    expect(settings.shouldShowWelcome, isFalse);
    expect(settings.trackDetails.selected.map((field) => field.label), ['Artist', 'Composer']);
    expect(settings.preloadTracks, 1);
    expect(settings.preloadCellular.value, isTrue);
  });

  for (final tablet in [false, true]) {
    testWidgets('larger mini player defaults and saved choices on a ${tablet ? 'tablet' : 'phone'}', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final settings = _Preferences(prefs);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 1;
      final size = tablet ? const Size(1024, 768) : const Size(844, 390);
      tester.view.physicalSize = size;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) => PreferenceSwitch(
        preference: settings.largerMiniPlayer(context),
        title: 'Larger mini player',
        subtitle: 'Show more information',
      )))));
      final toggle = find.byType(SwitchListTile);
      expect(tester.widget<SwitchListTile>(toggle).value, tablet);
      await tester.tap(find.text('Larger mini player'));
      await tester.pumpAndSettle();
      tester.view.physicalSize = size.flipped;
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, !tablet);
      await prefs.reload();
      final context = tester.element(toggle);
      final restored = _Preferences(prefs).largerMiniPlayer(context);
      addTearDown(restored.dispose);
      addTearDown(settings.largerMiniPlayer(context).dispose);
      expect(restored.value, !tablet);
    }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
  }

  test('a WiiM hint only supplies the initial volume switch setting', () async {
    SharedPreferences.setMockInitialValues({'volumeOff': <String>['old']});
    final prefs = await SharedPreferences.getInstance();
    final settings = _Preferences(prefs);
    addTearDown(() => RendererOutput.volumeOff.value = const {});
    AppPreferences.loadVolumeControls(prefs);
    expect(settings.volumeControl('old'), isFalse);
    expect(settings.volumeControl('mini', fixed: true), isFalse);
    expect(settings.volumeControl('mini'), isTrue);
    await settings.setVolumeControl('mini', true);
    await prefs.reload();
    AppPreferences.loadVolumeControls(prefs);
    expect(_Preferences(prefs).volumeControl('mini', fixed: true), isTrue);
    expect(settings.volumeControl('other', fixed: true), isFalse);
    await settings.setVolumeControl('mini', false);
    await prefs.reload();
    AppPreferences.loadVolumeControls(prefs);
    expect(settings.volumeControl('mini'), isFalse);
    expect(settings.volumeControl('old'), isFalse);
  });

  testWidgets('parallel downloads default to off and leave the cellular preference alone', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final settings = _Preferences(prefs);
    final cellular = settings.preloadCellular;
    final parallel = settings.parallelDownloads;
    addTearDown(cellular.dispose);
    addTearDown(parallel.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Column(children: [
      PreferenceSwitch(preference: cellular, title: 'Cellular', subtitle: 'Cellular choice'),
      PreferenceSwitch(preference: parallel, title: 'Parallel downloads', subtitle: 'Parallel choice'),
    ]))));
    Iterable<bool> switches() =>
        tester.widgetList<SwitchListTile>(find.byType(SwitchListTile)).map((tile) => tile.value);

    expect(switches(), [false, false]);
    await tester.tap(find.text('Parallel downloads'));
    await tester.pumpAndSettle();
    expect(switches(), [false, true]);
    await prefs.reload();
    final restored = _Preferences(prefs).parallelDownloads;
    addTearDown(restored.dispose);
    expect(restored.value, isTrue);
    await tester.tap(find.text('Parallel downloads'));
    await tester.pumpAndSettle();
    expect(switches(), [false, false]);
    expect(prefs.getBool('parallelDownloads'), isFalse);
    expect(prefs.containsKey('preloadCellular'), isFalse);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));
}
