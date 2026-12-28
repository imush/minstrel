import 'dart:io';

/// The half-open ranges actually written to a growing track. A seek may
/// extend the file past a hole, so file length alone is not playable data.
class PartialTrack {
  File file;
  final _ranges = <(int, int)>[];
  int get bytes => _ranges.fold(0, (n, range) => n + range.$2 - range.$1);
  int get extent => _ranges.lastOrNull?.$2 ?? 0;
  int? writingFrom;
  int? length;
  String? tag;
  String? digest;
  /// The server's Last-Modified for the bytes written so far. Not used to
  /// resume, only to refuse joining bytes from two versions of a file.
  String? modified;
  bool get canResume => profile == null && (tag != null || digest != null);
  String? owner;
  String? profile;
  String? mimeType;
  void Function()? cancelWriter;

  PartialTrack(this.file);

  /// Exclusive end of contiguous data at [at], or [at] inside a gap.
  int endAt(int at) {
    for (final (start, end) in _ranges) {
      if (at < start) break;
      if (at < end) return end;
    }
    return at;
  }

  int? nextStart(int at) {
    for (final (start, _) in _ranges) {
      if (start > at) return start;
    }
    return null;
  }

  /// The single writer fills gaps only. Join both neighbours when the
  /// last write of a gap reaches a range already fetched for a seek.
  void record(int start, int end) {
    var i = _ranges.indexWhere((r) => r.$2 >= start);
    if (i < 0) i = _ranges.length;
    if (i < _ranges.length && _ranges[i].$2 == start) {
      start = _ranges.removeAt(i).$1;
    }
    if (i < _ranges.length && _ranges[i].$1 == end) {
      end = _ranges.removeAt(i).$2;
    }
    _ranges.insert(i, (start, end));
  }

  Map<String, Object?> toJson() => {
    'file': file.uri.pathSegments.last,
    if (length != null) 'length': length,
    if (writingFrom != null) ...{
      'writingFrom': writingFrom,
      'ranges': [for (final (a, b) in _ranges) [a, b]],
    },
    if (tag != null) 'tag': tag,
    if (digest != null) 'digest': digest,
    if (modified != null) 'modified': modified,
    if (owner != null) 'owner': owner,
    if (profile != null) 'profile': profile,
    if (mimeType != null) 'mime': mimeType,
  };

  static Future<PartialTrack?> restore(Directory dir, Object? row) async {
    if (row is! Map || row['file'] is! String) return null;
    final name = row['file'] as String;
    if (!RegExp(r'^partial-[0-9]+$').hasMatch(name)) return null;
    final file = File('${dir.path}/$name');
    if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file) return null;
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size <= 0) return null;
    final length = row['length'];
    if (length != null && (length is! int || length < stat.size)) return null;
    final part = PartialTrack(file)
      ..length = length as int?
      ..tag = row['tag'] as String?
      ..digest = row['digest'] as String?
      ..modified = row['modified'] as String?
      ..owner = row['owner'] as String?
      ..profile = row['profile'] as String?
      ..mimeType = row['mime'] as String?;
    if (part.profile != null) {
      part.tag = null;
      part.digest = null;
      part.modified = null;
    }
    if (row.containsKey('ranges') || row.containsKey('writingFrom')) {
      final from = row['writingFrom'];
      final ranges = row['ranges'];
      if (length is! int || from is! int || from < 0 || from >= length || ranges is! List) return null;
      part.writingFrom = from;
      for (final pair in ranges) {
        if (pair case [int a, int b] when a >= part.extent && a < b && b <= stat.size) {
          part.record(a, b);
        } else {
          return null;
        }
      }
      // A process exit may precede the next index flush. Only the active
      // tail can be inferred from the file size, never an interior hole.
      if (part.extent < stat.size) {
        if (from >= stat.size) return null;
        part.record(from > part.extent ? from : part.extent, stat.size);
      }
    } else {
      part.record(0, stat.size);
    }
    return part;
  }
}
