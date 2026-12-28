import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minstrel/cache/audio_check.dart';

/// A small but valid FLAC: mono, 16-bit, 8 kHz, frames of [block] samples
/// stored verbatim, so tests can build exact damage.
class _Flac {
  static int _crc(List<int> data, int poly, int width) {
    final top = 1 << (width - 1), mask = (1 << width) - 1;
    var crc = 0;
    for (final byte in data) {
      crc ^= byte << (width - 8);
      for (var k = 0; k < 8; k++) {
        crc = crc & top != 0 ? ((crc << 1) ^ poly) & mask : (crc << 1) & mask;
      }
    }
    return crc;
  }

  static List<int> _utf8(int n) {
    if (n < 0x80) return [n];
    if (n < 0x800) return [0xc0 | n >> 6, 0x80 | n & 0x3f];
    return [0xe0 | n >> 12, 0x80 | (n >> 6) & 0x3f, 0x80 | n & 0x3f];
  }

  /// One frame: [number] is the frame number, or the first sample when
  /// [variable].
  static List<int> frame(int number, int block, {bool variable = false, int seed = 0}) {
    final header = [
      0xff, variable ? 0xf9 : 0xf8,
      0x70 | 0x04, // block size in 16 bits after the number; 8 kHz
      0x08, // mono, 16 bits
      ..._utf8(number),
      (block - 1) >> 8, (block - 1) & 0xff,
    ];
    header.add(_crc(header, 0x07, 8));
    final body = [...header, 0x02]; // verbatim subframe
    for (var s = 0; s < block; s++) {
      final v = ((s * 37 + number * 11 + seed) % 2000) - 1000;
      body..add((v >> 8) & 0xff)..add(v & 0xff);
    }
    final crc = _crc(body, 0x8005, 16);
    return [...body, crc >> 8, crc & 0xff];
  }

  static List<int> header(int totalSamples, int block) {
    final info = ByteData(34)
      ..setUint16(0, block)
      ..setUint16(2, block);
    // 8000 Hz, 1 channel, 16 bits, total samples.
    final rate = 8000;
    info.setUint8(10, rate >> 12);
    info.setUint8(11, (rate >> 4) & 0xff);
    info.setUint8(12, (rate & 0x0f) << 4 | 0 << 1 | (15 >> 4));
    info.setUint8(13, (15 & 0x0f) << 4 | (totalSamples >> 32) & 0x0f);
    info.setUint32(14, totalSamples & 0xffffffff);
    return [...'fLaC'.codeUnits, 0x80, 0, 0, 34, ...info.buffer.asUint8List()];
  }

  static Uint8List file({int frames = 20, int block = 400, List<int> Function(int i)? frameOf}) {
    final out = header(frames * block, block);
    for (var i = 0; i < frames; i++) {
      out.addAll(frameOf?.call(i) ?? frame(i, block));
    }
    return Uint8List.fromList(out);
  }
}

/// Ogg pages with real CRC-32s: page [number] of stream [serial].
class _Ogg {
  static int _crc(List<int> data) {
    var crc = 0;
    for (final byte in data) {
      crc ^= byte << 24;
      for (var k = 0; k < 8; k++) {
        crc = crc & 0x80000000 != 0 ? ((crc << 1) ^ 0x04c11db7) & 0xffffffff : (crc << 1) & 0xffffffff;
      }
    }
    return crc;
  }

  static List<int> page(int number, {int serial = 7, bool first = false, bool last = false, int size = 300}) {
    final body = List<int>.generate(size, (i) => (i * 13 + number) & 0xff);
    final lacing = [for (var left = size; left >= 0; left -= 255) left >= 255 ? 255 : left];
    final out = [
      ...'OggS'.codeUnits, 0, (first ? 2 : 0) | (last ? 4 : 0),
      ...List.filled(8, 0), // granule position
      serial & 0xff, serial >> 8 & 0xff, serial >> 16 & 0xff, serial >> 24 & 0xff,
      number & 0xff, number >> 8 & 0xff, number >> 16 & 0xff, number >> 24 & 0xff,
      0, 0, 0, 0, lacing.length, ...lacing, ...body,
    ];
    final crc = _crc(out);
    for (var k = 0; k < 4; k++) {
      out[22 + k] = crc >> (8 * k) & 0xff;
    }
    return out;
  }

  static List<List<int>> pages(int count, {int serial = 7}) =>
      [for (var i = 0; i < count; i++) page(i, serial: serial, first: i == 0, last: i == count - 1)];

  static Uint8List join(Iterable<List<int>> pages) => Uint8List.fromList([for (final p in pages) ...p]);
}

void main() {
  final frameBytes = _Flac.frame(0, 400).length;
  final audioStart = _Flac.header(0, 400).length;

  test('a sound file passes', () {
    expect(AudioCheck.bytes(_Flac.file()), isNull);
  });

  test('variable block numbering passes', () {
    final data = _Flac.file(frameOf: (i) => _Flac.frame(i * 400, 400, variable: true));
    expect(AudioCheck.bytes(data), isNull);
  });

  test('anything that is not FLAC is not judged', () {
    expect(AudioCheck.bytes(Uint8List.fromList([1, 2, 3, 4, 5, 6])), isNull);
    expect(AudioCheck.bytes(Uint8List(0)), isNull);
  });

  test('ID3 tags before and after the stream are allowed', () {
    final id3v2 = [...'ID3'.codeUnits, 4, 0, 0, 0, 0, 0, 5, 1, 2, 3, 4, 5];
    final id3v1 = [...'TAG'.codeUnits, ...List.filled(125, 0x20)];
    expect(AudioCheck.bytes(Uint8List.fromList([...id3v2, ..._Flac.file(), ...id3v1])), isNull);
  });

  test('one wrong byte is found in its frame, with the time', () {
    final data = _Flac.file();
    data[audioStart + 7 * frameBytes + 100] ^= 0x40;
    final problem = AudioCheck.bytes(data)!;
    expect(problem.reason, 'Frame fails its checksum');
    expect(problem.offset, audioStart + 7 * frameBytes);
    expect(problem.at, const Duration(milliseconds: 350)); // 7 * 400 / 8000 s
  });

  test('a piece cut out of the middle is found where it starts', () {
    final whole = _Flac.file();
    final cut = audioStart + 5 * frameBytes + 30;
    final data = Uint8List.fromList([...whole.sublist(0, cut), ...whole.sublist(cut + 500)]);
    expect(AudioCheck.bytes(data)!.offset, audioStart + 5 * frameBytes);
  });

  test('frames from another place that check out on their own are out of sequence', () {
    final data = _Flac.file(frameOf: (i) => _Flac.frame(i < 10 ? i : i + 3, 400));
    final problem = AudioCheck.bytes(data)!;
    expect(problem.reason, 'Frame out of sequence');
    expect(problem.offset, audioStart + 10 * frameBytes);
  });

  test('a file cut at a frame boundary ends at the wrong sample', () {
    final whole = _Flac.file();
    final data = whole.sublist(0, audioStart + 12 * frameBytes);
    expect(AudioCheck.bytes(data)!.reason, 'Stream ends at the wrong sample');
  });

  test('a file cut inside a frame fails that frame', () {
    final whole = _Flac.file();
    final data = whole.sublist(0, audioStart + 12 * frameBytes + 99);
    expect(AudioCheck.bytes(data)!.offset, audioStart + 12 * frameBytes);
  });

  test('a file on disk is read through its window like bytes in memory', () {
    final dir = Directory.systemTemp.createTempSync('flac_check');
    addTearDown(() => dir.deleteSync(recursive: true));
    // Large enough to cross several 1 MiB windows.
    final good = _Flac.file(frames: 3000, frameOf: (i) => _Flac.frame(i, 400, seed: i));
    final f = File('${dir.path}/t.flac')..writeAsBytesSync(good);
    expect(AudioCheck.file(f.path), isNull);
    good[good.length ~/ 2] ^= 1;
    f.writeAsBytesSync(good);
    expect(AudioCheck.file(f.path), isNotNull);
  });

  group('Ogg', () {
    final pages = _Ogg.pages(10);

    test('a sound stream passes, also two streams side by side', () {
      expect(AudioCheck.bytes(_Ogg.join(pages)), isNull);
      final other = _Ogg.pages(3, serial: 9);
      expect(AudioCheck.bytes(_Ogg.join([pages[0], other[0], ...pages.skip(1), ...other.skip(1)])), isNull);
    });

    test('one wrong byte fails its page', () {
      final data = _Ogg.join(pages);
      final at = pages.take(4).fold(0, (n, p) => n + p.length);
      data[at + 100] ^= 0x10;
      expect(AudioCheck.bytes(data), isA<AudioProblem>()
          .having((p) => p.reason, 'reason', 'Ogg page fails its checksum').having((p) => p.offset, 'offset', at));
    });

    test('pages that check out on their own but are out of order are refused', () {
      final data = _Ogg.join([...pages.take(4), pages[5], pages[4], ...pages.skip(6)]);
      expect(AudioCheck.bytes(data)!.reason, 'Ogg page out of sequence');
    });

    test('bytes between pages are refused', () {
      final data = _Ogg.join([...pages.take(4), [1, 2, 3], ...pages.skip(4)]);
      expect(AudioCheck.bytes(data)!.reason, 'No Ogg page where one should start');
    });

    test('a stream cut at a page boundary ends early', () {
      expect(AudioCheck.bytes(_Ogg.join(pages.take(6)))!.reason, 'Ogg stream ends early');
    });

    test('a stream cut inside a page is cut short', () {
      final data = _Ogg.join(pages);
      expect(AudioCheck.bytes(data.sublist(0, data.length - 50))!.reason, 'Ogg page cut short');
    });
  });
}
