import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A device preference that notifies open pages after a change is saved.
class BoolPreference extends ValueNotifier<bool> {
  final SharedPreferences _prefs;
  final String _key;

  BoolPreference(this._prefs, this._key, {bool defaultValue = false}) : super(_prefs.getBool(_key) ?? defaultValue);

  String get key => _key;

  /// A preset can leave an implicit default alone. An explicit choice must
  /// still be saved even if its value happens to match the default.
  Future<void> applyDefault(bool enabled) async {
    if (value != enabled) await setEnabled(enabled);
  }

  Future<void> setEnabled(bool enabled) async {
    if (!await _prefs.setBool(_key, enabled)) {
      throw Exception('Could not save $_key');
    }
    if (_prefs.getBool(_key) == enabled) value = enabled;
  }

  Future<void> saveFrom(BuildContext context, bool enabled) => saveSetting(context, setEnabled(enabled));
}

Future<void> saveSetting(BuildContext context, Future<void> change) async {
  try {
    await change;
  } on Exception {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text("Couldn't save this setting.")));
    }
  }
}

class TrackDetailsPreference {
  final BoolPreference enabled;
  final BoolPreference _composerFirst;
  final Map<TrackDetailField, BoolPreference> fields;
  late final changes = Listenable.merge([enabled, _composerFirst, ...fields.values]);

  TrackDetailsPreference(SharedPreferences prefs)
      : enabled = BoolPreference(prefs, 'showTrackDetails'),
        _composerFirst = BoolPreference(prefs, 'trackDetail.composerFirst'),
        fields = {
          for (final field in TrackDetailField.values)
            field: BoolPreference(prefs, 'trackDetail.${field.name}',
                defaultValue: TrackDetailField.defaults.contains(field)),
        };

  Future<void> setClassicalCredits(bool classical) async {
    await fields[TrackDetailField.album]!.applyDefault(!classical);
    await fields[TrackDetailField.composer]!.applyDefault(classical);
    await _composerFirst.applyDefault(classical);
  }

  Iterable<TrackDetailField> get selected {
    // Keep the original display order for existing listeners.
    final order = _composerFirst.value
        ? const [TrackDetailField.composer, TrackDetailField.artist, TrackDetailField.album]
        : TrackDetailField.values;
    return order.where((field) => fields[field]!.value);
  }

  String? subtitleFor(DidlItem item) {
    if (!enabled.value || !item.isAudio) return null;
    final text = item.trackSubtitle(selected);
    return text.isEmpty ? null : text;
  }

  void dispose() {
    enabled.dispose();
    _composerFirst.dispose();
    for (final preference in fields.values) {
      preference.dispose();
    }
  }
}

class PreferenceSwitch extends StatelessWidget {
  final BoolPreference preference;
  final String title;
  final String subtitle;

  const PreferenceSwitch({
    super.key,
    required this.preference,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: preference,
        builder: (context, enabled, _) => SwitchListTile(
          title: Text(title),
          subtitle: Text(subtitle),
          value: enabled,
          onChanged: (value) => preference.saveFrom(context, value),
        ),
      );
}
