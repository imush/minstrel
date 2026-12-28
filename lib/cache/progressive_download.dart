import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:minstrel_core/minstrel_core.dart';

import 'partial_track.dart';
import 'representation_digest.dart';

/// One writer per track. Readers can seek independently, but never see a byte
/// before the write completes. Only a gap-free file becomes an offline entry.
class ProgressiveDownload {
  static const failureLimit = 3;

  static bool temporary(int status) =>
      status >= 500 || status == HttpStatus.requestTimeout || status == HttpStatus.tooManyRequests;

  static bool errorDocument(String? type) =>
      const {'text/html', 'application/json', 'text/xml', 'application/xml'}.contains(type);

  final Uri uri;
  final String? owner;
  PartialTrack part;
  File get file => part.file;
  final Duration timeout;
  final int limit;
  final _ready = Completer<bool>();
  bool _cancelled = false;
  Completer<void>? _retry;
  Completer<void>? _changed;
  HttpClient? _client;
  int _cursor = 0;
  int? _seek;
  bool _finished = false;
  int? _verifyFrom;
  bool changed = false;
  bool missing = false;
  bool unavailable = false;
  FileSystemException? storageError;
  String? get profile => part.profile;
  String? get mimeType => part.mimeType;
  int? get length => part.length;
  bool _playing = false;
  bool _suspended = false;
  late final Future<bool> kept;

  ProgressiveDownload(this.uri, File file, this.limit,
      {this.owner, this.timeout = const Duration(seconds: 25)}) : part = (PartialTrack(file)..owner = owner);

  Future<bool> get ready => _ready.future;
  bool get cancelled => _cancelled;
  bool get playing => _playing;
  bool get suspended => _suspended;

  void promote() {
    if (_playing) return;
    _playing = true;
    retryNow();
  }

  /// Losing an eligible network is not a change of playlist. Hold the
  /// speculative prefix without using a socket or spending retry attempts.
  void suspend() {
    if (playing || cancelled || _suspended) return;
    retryNow();
    _suspended = true;
    _client?.close(force: true);
  }

  void retryNow() {
    _suspended = false;
    _retry?.complete();
    _retry = null;
  }

  void cancel() {
    if (cancelled) return;
    _cancelled = true;
    if (!_ready.isCompleted) _ready.complete(false);
    retryNow();
    _client?.close(force: true);
    _wake();
  }

  void _wake() {
    _changed?.complete();
    _changed = null;
  }

  Stream<List<int>> read(int start, int? end, {Future<void>? closed}) async* {
    // Cancelling an async generator cannot interrupt an await in a hole.
    // Release this descriptor even when the writer is offline indefinitely.
    var stopped = false;
    closed?.then((_) {
      stopped = true;
      _wake();
    });
    // The writer renames the file on adoption. An open descriptor keeps
    // referring to the same bytes across that rename on iOS and Android.
    RandomAccessFile reader;
    try {
      reader = await file.open();
    } on PathNotFoundException {
      if (!await kept) rethrow;
      reader = await file.open();
    }
    try {
      await reader.setPosition(start);
      var at = start;
      var first = true;
      while (!stopped && (end == null || at < end)) {
        final available = _verifyFrom == null ? part.endAt(at) : max(at, min(part.endAt(at), _verifyFrom!));
        if (at == available) {
          if (changed) throw const HttpException('Audio representation changed');
          if (missing) throw const HttpException('Track no longer available');
          if (storageError case final error?) throw error;
          if (cancelled) break;
          if (_finished) {
            if (at < (length ?? at)) throw const HttpException('Interrupted cache read');
            break;
          }
          // Only a new reader can redirect the writer. A reader left
          // waiting at the old position must not undo the player's seek.
          if (_verifyFrom == null && first && part.canResume && length != null && at != _cursor && at != _seek && at < length!) {
            _seek = at;
            _client?.close(force: true);
            retryNow();
          }
          first = false;
          await (_changed ??= Completer<void>()).future;
          continue;
        }
        first = false;
        final size = min(65536, min(available, end ?? available) - at);
        final data = await reader.read(size);
        if (data.isEmpty) throw const FileSystemException('Incomplete cache read');
        at += data.length;
        yield data;
      }
    } finally {
      await reader.close();
    }
  }

  /// Retry a broken transfer without ever replacing the bytes already
  /// consumed by a decoder. A stalled body is as much an outage as a reset.
  Future<bool> write({
    Future<void> Function(PartialTrack)? remember,
    Future<bool> Function()? confirmMissing,
    void Function()? onInterrupted,
  }) async {
    RandomAccessFile? writer;
    try {
      writer = await file.open(mode: part.bytes > 0 ? FileMode.append : FileMode.write);
      if (cancelled) return false;
      _cursor = part.endAt(0);
      if (part.bytes > 0) {
        if (await writer.length() != part.extent) {
          changed = true;
          return false;
        }
        if (cancelled) return false;
        if (part.digest != null) _verifyFrom = part.bytes == length ? 0 : _cursor;
        _ready.complete(true);
      }
      var delay = const Duration(milliseconds: 500);
      var fullOnly = false;
      // A prefix without a validator must be replayed and compared from
      // zero. Never append a suffix to an unverified sparse legacy file.
      if (!part.canResume && part.extent > part.bytes) {
        changed = true;
        return false;
      }
      while (!cancelled) {
        if (_suspended) {
          _retry = Completer<void>();
          await _retry!.future;
          continue;
        }
        final before = part.bytes;
        if (before == length) {
          final digest = part.digest;
          if (digest != null) {
            await writer.flush();
            changed = (await sha256.bind(file.openRead()).single).toString() != digest;
            if (changed) return false;
            _verifyFrom = null;
          }
          return true;
        }
        _cursor = part.endAt(_seek ?? _cursor);
        _seek = null;
        if (_cursor == length) _cursor = part.endAt(0);
        final start = _cursor;
        final stop = part.nextStart(start);
        // Persist the gap boundaries before extending the physical file.
        // On restart its length must never be mistaken for a full track.
        if (part.writingFrom != null || start > part.extent) {
          part.writingFrom = start;
          await remember?.call(part);
          if (cancelled || _suspended || _seek != null) continue;
        }
        final client = _client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
        try {
          final request = await client.getUrl(uri).timeout(timeout);
          if (HomeProxy.isHomeUrl(uri)) request.headers.set(HomeProxy.cacheRequestHeader, '1');
          RepresentationDigest.request(request.headers);
          final ranged = part.canResume && !fullOnly && (start > 0 || stop != null);
          if (ranged) {
            request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-${stop == null ? '' : stop - 1}');
            if (part.tag != null) request.headers.set(HttpHeaders.ifRangeHeader, part.tag!);
          }
          final response = await request.close().timeout(timeout);
          if (cancelled || _suspended || _seek != null) continue;
          final status = response.statusCode;
          if (status == HttpStatus.notFound || status == HttpStatus.gone) {
            // A proxy can answer 404 without ever reaching the library.
            client.close(force: true);
            final confirmed = await confirmMissing?.call() ?? false;
            if (cancelled || _suspended || _seek != null) continue;
            if (confirmed) {
              missing = true;
              return false;
            }
            unavailable = true;
            return false;
          }
          if (ranged && status == HttpStatus.requestedRangeNotSatisfiable) {
            // Retry once without Range. _store checks every repeated byte.
            fullOnly = true;
            continue;
          }
          if (temporary(status)) {
            throw const HttpException('Audio temporarily unavailable');
          }
          if (!_accept(response, ranged ? start : 0, ranged ? stop : null)) {
            unavailable = true;
            return false;
          }
          if (!_ready.isCompleted) {
            await remember?.call(part);
            if (cancelled) return false;
            _ready.complete(true);
          }
          _cursor = status == HttpStatus.ok ? 0 : start;
          await writer.setPosition(_cursor);
          await for (final data in response.timeout(timeout)) {
            if (cancelled) return false;
            if (!await _store(writer, data)) {
              unavailable = true;
              return false;
            }
            if (_seek != null || _suspended) break;
          }
          if (!cancelled && !_suspended && _seek == null && _cursor == 0) {
            unavailable = true;
            return false;
          }
          // A clean EOF also establishes the length of a chunked stream.
          // Reuse it if adoption needs another attempt after a storage error.
          if (length == null && _cursor > 0 && _cursor == part.extent && !cancelled && !_suspended) {
            part.length = _cursor;
          }
          if (part.bytes == length) continue;
          if (_cursor == stop || _cursor == length) continue;
        } on IOException catch (error) {
          if (error is FileSystemException) rethrow;
        } on TimeoutException {
          // A silent socket can survive a mobile network change.
        } finally {
          client.close(force: true);
          _client = null;
        }
        // Keep playing the saved prefix. A suffix received after a broken
        // connection must pass whole-file verification before it is read.
        if (part.digest != null && part.bytes > 0 && _seek == null) _verifyFrom ??= part.endAt(0);
        if (_suspended || _seek != null) continue;
        if (cancelled) return false;
        if (playing) onInterrupted?.call();
        if (part.bytes > before) delay = const Duration(milliseconds: 500);
        _retry = Completer<void>();
        await _retry!.future.timeout(delay, onTimeout: () {});
        _retry = null;
        delay = Duration(milliseconds: min(delay.inMilliseconds * 2, 8000));
      }
      return false;
    } on FileSystemException catch (error) {
      storageError = error;
      rethrow;
    } finally {
      if (!_ready.isCompleted) _ready.complete(false);
      _finished = true;
      _wake();
      await writer?.close();
    }
  }

  // A server can ignore Range. Verify any bytes it replays, including
  // previously downloaded sections beyond a gap, before using new data.
  Future<bool> _store(RandomAccessFile writer, List<int> data) async {
    if (_cursor + data.length > (length ?? limit)) return false;
    var offset = 0;
    while (offset < data.length) {
      final known = part.endAt(_cursor);
      final available = known > _cursor;
      final boundary = available ? known : part.nextStart(_cursor) ?? length ?? limit;
      final count = min(data.length - offset, boundary - _cursor);
      if (available) {
        final prior = await writer.read(count);
        if (prior.length != count) return false;
        for (var i = 0; i < count; i++) {
          if (prior[i] != data[offset + i]) {
            changed = true;
            return false;
          }
        }
      } else {
        await writer.writeFrom(data, offset, offset + count);
        part.record(_cursor, _cursor + count);
        _wake();
      }
      _cursor += count;
      offset += count;
    }
    return true;
  }

  bool _accept(HttpClientResponse response, int start, int? stop) {
    final headers = response.headers;
    final encoding = headers.value('x-minstrel-transcoded');
    final type = headers.contentType?.mimeType;
    if (response.statusCode != HttpStatus.ok && response.statusCode != HttpStatus.partialContent) return false;
    if (errorDocument(type)) return false;
    final value = headers.value(HttpHeaders.etagHeader);
    final tag = value != null && RegExp(r'^"[^"]*"$').hasMatch(value) ? value : null;
    // A transcoder may forward validators for the original FLAC. They
    // cannot identify the converted bytes sent to the decoder.
    final digest = encoding == null ? RepresentationDigest.read(headers)?.toString() : null;
    final modified = encoding == null ? headers.value(HttpHeaders.lastModifiedHeader) : null;
    // A missing date proves nothing; a different one means a new file.
    final redated = part.modified != null && modified != null && part.modified != modified;
    if (_ready.isCompleted && (encoding != profile || type != mimeType || redated ||
        (part.tag != null && part.tag != tag) || (part.digest != null && part.digest != digest))) {
      changed = true;
      return false;
    }
    if (response.statusCode == HttpStatus.partialContent && (start > 0 || stop != null)) {
      final range = AudioByteRange.of(response);
      if (range == null || range.start != start) return false;
      final total = range.total;
      if (total == null || total > limit || range.end != (stop ?? total) - 1) return false;
      if (length != null && length != total) {
        changed = true;
        return false;
      }
      part.length = total;
    } else if (response.statusCode == HttpStatus.ok) {
      final size = response.contentLength;
      if (size == 0 || size > limit) return false;
      if (size > 0 && length != null && size != length) {
        changed = true;
        return false;
      }
      if (size > 0) part.length = size;
    } else {
      return false;
    }
    // Never retroactively identify an old prefix by a later response.
    if (!_ready.isCompleted) {
      part.tag = encoding == null ? tag : null;
      part.digest = digest;
      part.modified = modified;
    }
    part.profile = encoding;
    part.mimeType = type;
    return true;
  }
}
