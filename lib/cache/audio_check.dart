import 'dart:io';
import 'dart:typed_data';

/// Where an audio file first breaks. [offset] is the byte where the last good
/// frame boundary lies; [at] is its playing position when it can be told.
class AudioProblem {
  final int offset;
  final Duration? at;
  final String reason;

  const AudioProblem(this.offset, this.at, this.reason);

  @override
  String toString() {
    final time = at == null
        ? ''
        : ' (${at!.inMinutes}:${(at!.inSeconds % 60).toString().padLeft(2, '0')})';
    return '$reason at byte $offset$time';
  }
}

/// Checks a whole file without decoding it, in the formats that carry their
/// own checksums. FLAC: every frame header has a CRC-8, every frame a
/// CRC-16, and frame numbers must follow each other. Ogg (Opus, Vorbis,
/// FLAC in Ogg): every page has a CRC-32 and a sequence number, and pages
/// must tile the file. A download joined at the wrong place, or holding
/// bytes from another file, breaks at least one of those.
abstract final class AudioCheck {
  /// Null when the file is sound or in a format that cannot tell.
  static AudioProblem? file(String path) {
    final raf = File(path).openSync();
    try {
      return _check(_Bytes(raf));
    } finally {
      raf.closeSync();
    }
  }

  static AudioProblem? bytes(Uint8List data) => _check(_Bytes.memory(data));

  static AudioProblem? _check(_Bytes b) {
    if (b.length >= 4 && b[0] == 0x4f && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53) return _ogg(b);
    return _flac(b);
  }

  static AudioProblem? _ogg(_Bytes b) {
    final length = b.length;
    final sequence = <int, int>{}; // next page number per open stream
    var pos = 0;
    while (pos < length) {
      if (pos + 27 > length) return AudioProblem(pos, null, 'Ogg page cut short');
      if (b[pos] != 0x4f || b[pos + 1] != 0x67 || b[pos + 2] != 0x67 || b[pos + 3] != 0x53 || b[pos + 4] != 0) {
        return AudioProblem(pos, null, 'No Ogg page where one should start');
      }
      final type = b[pos + 5];
      final serial = b[pos + 14] | b[pos + 15] << 8 | b[pos + 16] << 16 | b[pos + 17] << 24;
      final number = b[pos + 18] | b[pos + 19] << 8 | b[pos + 20] << 16 | b[pos + 21] << 24;
      final stored = b[pos + 22] | b[pos + 23] << 8 | b[pos + 24] << 16 | b[pos + 25] << 24;
      final segments = b[pos + 26];
      if (pos + 27 + segments > length) return AudioProblem(pos, null, 'Ogg page cut short');
      var size = 27 + segments;
      for (var k = 0; k < segments; k++) {
        size += b[pos + 27 + k];
      }
      if (pos + size > length) return AudioProblem(pos, null, 'Ogg page cut short');
      var crc = 0;
      for (var k = 0; k < size; k++) {
        final byte = k >= 22 && k < 26 ? 0 : b[pos + k];
        crc = ((crc << 8) & 0xffffffff) ^ _crc32[(crc >> 24) ^ byte];
      }
      if (crc != stored) return AudioProblem(pos, null, 'Ogg page fails its checksum');
      if (type & 0x02 != 0) {
        if (sequence.containsKey(serial)) return AudioProblem(pos, null, 'Ogg stream starts twice');
        if (number != 0) return AudioProblem(pos, null, 'Ogg stream does not start at page 0');
      } else if (sequence[serial] != number) {
        return AudioProblem(pos, null, 'Ogg page out of sequence');
      }
      sequence[serial] = number + 1;
      if (type & 0x04 != 0) sequence[serial] = -1; // ended: no page may follow
      pos += size;
    }
    if (pos == 0) return null;
    if (sequence.values.any((next) => next != -1)) return AudioProblem(length, null, 'Ogg stream ends early');
    return null;
  }

  static AudioProblem? _flac(_Bytes b) {
    final length = b.length;
    var pos = 0;
    // An ID3v2 tag may precede the stream.
    if (length >= 10 && b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33) {
      final size = (b[6] & 0x7f) << 21 | (b[7] & 0x7f) << 14 | (b[8] & 0x7f) << 7 | (b[9] & 0x7f);
      pos = 10 + size + ((b[5] & 0x10) != 0 ? 10 : 0);
    }
    if (pos + 4 > length || b[pos] != 0x66 || b[pos + 1] != 0x4c || b[pos + 2] != 0x61 || b[pos + 3] != 0x43) {
      return null; // not FLAC
    }
    pos += 4;
    var sampleRate = 0;
    var totalSamples = 0;
    var first = true;
    while (true) {
      if (pos + 4 > length) return AudioProblem(pos, null, 'Metadata runs past the end');
      final header = b[pos];
      final type = header & 0x7f;
      final size = b[pos + 1] << 16 | b[pos + 2] << 8 | b[pos + 3];
      if (first) {
        if (type != 0 || size != 34 || pos + 4 + size > length) return AudioProblem(pos, null, 'No STREAMINFO');
        final s = pos + 4;
        sampleRate = b[s + 10] << 12 | b[s + 11] << 4 | b[s + 12] >> 4;
        totalSamples = (b[s + 13] & 0x0f) * 0x100000000 +
            (b[s + 14] << 24 | b[s + 15] << 16 | b[s + 16] << 8 | b[s + 17]);
        first = false;
      } else if (type == 127) {
        return AudioProblem(pos, null, 'Invalid metadata block');
      }
      pos += 4 + size;
      if (header & 0x80 != 0) break;
    }
    if (pos > length) return AudioProblem(pos, null, 'Metadata runs past the end');

    Duration? time(int sample) =>
        sampleRate > 0 ? Duration(microseconds: sample * 1000000 ~/ sampleRate) : null;

    final opening = _header(b, pos);
    if (opening == null) return AudioProblem(pos, Duration.zero, 'No audio frame after the metadata');
    var frame = opening;
    final variable = frame.variable;
    final nominal = frame.blockSize;
    int startOf(_Frame f) => f.variable ? f.number : f.number * nominal;
    if (startOf(frame) != 0) return AudioProblem(pos, Duration.zero, 'First frame does not start at zero');

    var cur = pos;
    // CRC-16 over [cur, i), [cur, i - 1) and [cur, i - 2).
    var c0 = 0, c1 = 0, c2 = 0;
    var i = cur;
    while (i < length) {
      final byte = b[i];
      if (byte == 0xff && i - cur >= 10 && i + 1 < length && (b[i + 1] & 0xfe) == 0xf8 &&
          c2 == (b[i - 2] << 8 | b[i - 1])) {
        final next = _header(b, i);
        if (next != null) {
          final expected = startOf(frame) + frame.blockSize;
          if (next.variable != variable || startOf(next) != expected) {
            return AudioProblem(i, time(expected), 'Frame out of sequence');
          }
          frame = next;
          cur = i;
          c0 = c1 = c2 = 0;
        }
      }
      c2 = c1;
      c1 = c0;
      c0 = ((c0 << 8) & 0xffff) ^ _crc16[(c0 >> 8) ^ byte];
      i++;
    }
    final end = startOf(frame) + frame.blockSize;
    bool closes(int stop) =>
        stop - cur >= 10 && _crc16Of(b, cur, stop - 2) == (b[stop - 2] << 8 | b[stop - 1]);
    // An ID3v1 tag may follow the stream.
    final tagged = length - 128 > cur && b[length - 128] == 0x54 && b[length - 127] == 0x41 && b[length - 126] == 0x47;
    if (!closes(length) && !(tagged && closes(length - 128))) {
      return AudioProblem(cur, time(startOf(frame)), 'Frame fails its checksum');
    }
    if (totalSamples > 0 && end != totalSamples) {
      return AudioProblem(length, time(end), 'Stream ends at the wrong sample');
    }
    return null;
  }

  static int _crc16Of(_Bytes b, int from, int to) {
    var crc = 0;
    for (var i = from; i < to; i++) {
      crc = ((crc << 8) & 0xffff) ^ _crc16[(crc >> 8) ^ b[i]];
    }
    return crc;
  }

  /// A frame header at [p] whose fields and CRC-8 are valid.
  static _Frame? _header(_Bytes b, int p) {
    final length = b.length;
    if (p + 6 > length || b[p] != 0xff || (b[p + 1] & 0xfe) != 0xf8) return null;
    final variable = b[p + 1] & 1 == 1;
    final sizeCode = b[p + 2] >> 4;
    final rateCode = b[p + 2] & 0x0f;
    final channels = b[p + 3] >> 4;
    final bitsCode = (b[p + 3] >> 1) & 0x07;
    if (sizeCode == 0 || rateCode == 15 || channels > 10 || bitsCode == 3 || b[p + 3] & 1 != 0) return null;
    var q = p + 4;
    // The frame or sample number, coded like UTF-8.
    final lead = b[q++];
    int extra;
    int number;
    if (lead & 0x80 == 0) {
      extra = 0;
      number = lead;
    } else if (lead & 0xe0 == 0xc0) {
      extra = 1;
      number = lead & 0x1f;
    } else if (lead & 0xf0 == 0xe0) {
      extra = 2;
      number = lead & 0x0f;
    } else if (lead & 0xf8 == 0xf0) {
      extra = 3;
      number = lead & 0x07;
    } else if (lead & 0xfc == 0xf8) {
      extra = 4;
      number = lead & 0x03;
    } else if (lead & 0xfe == 0xfc) {
      extra = 5;
      number = lead & 0x01;
    } else if (lead == 0xfe && variable) {
      extra = 6;
      number = 0;
    } else {
      return null;
    }
    if (q + extra + 3 > length) return null;
    for (var k = 0; k < extra; k++) {
      final c = b[q++];
      if (c & 0xc0 != 0x80) return null;
      number = number << 6 | (c & 0x3f);
    }
    int blockSize;
    if (sizeCode == 1) {
      blockSize = 192;
    } else if (sizeCode <= 5) {
      blockSize = 576 << (sizeCode - 2);
    } else if (sizeCode == 6) {
      blockSize = b[q++] + 1;
    } else if (sizeCode == 7) {
      blockSize = (b[q] << 8 | b[q + 1]) + 1;
      q += 2;
    } else {
      blockSize = 256 << (sizeCode - 8);
    }
    if (rateCode == 12) {
      q += 1;
    } else if (rateCode == 13 || rateCode == 14) {
      q += 2;
    }
    if (q >= length) return null;
    var crc = 0;
    for (var k = p; k < q; k++) {
      crc = _crc8[crc ^ b[k]];
    }
    if (crc != b[q]) return null;
    return _Frame(variable, number, blockSize);
  }

  static final _crc8 = _table(0x07, 8);
  static final _crc16 = _table(0x8005, 16);
  static final _crc32 = _table(0x04c11db7, 32);

  static List<int> _table(int poly, int width) {
    final top = 1 << (width - 1);
    final mask = (1 << width) - 1;
    return List<int>.generate(256, (n) {
      var crc = n << (width - 8);
      for (var k = 0; k < 8; k++) {
        crc = crc & top != 0 ? ((crc << 1) ^ poly) & mask : (crc << 1) & mask;
      }
      return crc;
    }, growable: false);
  }
}

class _Frame {
  final bool variable;
  final int number;
  final int blockSize;
  const _Frame(this.variable, this.number, this.blockSize);
}

/// Random access to a file through a sliding window. Reads move forward
/// almost always, so a window reloads only at its end.
class _Bytes {
  final RandomAccessFile? _raf;
  final int length;
  final Uint8List _buf;
  int _base = 0;
  int _filled;

  _Bytes(RandomAccessFile raf)
      : _raf = raf,
        length = raf.lengthSync(),
        _buf = Uint8List(1 << 20),
        _filled = 0;

  _Bytes.memory(Uint8List data)
      : _raf = null,
        length = data.length,
        _buf = data,
        _filled = data.length;

  int operator [](int pos) {
    final at = pos - _base;
    if (at >= 0 && at < _filled) return _buf[at];
    if (pos < 0 || pos >= length) throw RangeError.index(pos, this, 'pos', null, length);
    _base = pos >= 64 ? pos - 64 : 0;
    _raf!.setPositionSync(_base);
    _filled = _raf.readIntoSync(_buf);
    return _buf[pos - _base];
  }
}
