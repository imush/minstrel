import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'audio_byte_range.dart';
import 'launchpad.dart';
import 'video_reach.dart';

enum HomeState { connecting, connected, unreachable, notPaired }

class HomeStatus {
  final HomeState state;

  /// The launchpad address in use, when connected.
  final String? address;
  final LaunchpadProblem? problem;

  /// When unreachable: each address tried and what happened there.
  final List<String> tried;

  /// Connected through a satellite rather than directly.
  final bool viaSatellite;

  /// Connected over the home network rather than from outside. Measured
  /// when the address is chosen (see [isLocalAddress]), not read off the
  /// address: an IPv6 one looks the same from either side.
  final bool atHome;

  const HomeStatus(this.state,
      {this.address, this.problem, this.tried = const [], this.viaSatellite = false, this.atHome = false});

  /// Whether the address in use is IPv6. Written `[host]:port`, so the
  /// brackets come off before parsing.
  bool get isIPv6 {
    final host = address == null ? null : Uri.tryParse('https://$address')?.host;
    final ip = host == null ? null : InternetAddress.tryParse(host);
    return ip != null && ip.type == InternetAddressType.IPv6;
  }

}

/// Whether `host:port` [address] is on a network this device is itself on.
///
/// For IPv4 the private ranges answer it outright. IPv6 has no such
/// shortcut: a global address answers the same from the sofa as from the
/// other side of the world, which is the point of it. So the only honest
/// test is whether this device holds an address in the same /64.
///
/// Guessing wrong the cautious way — saying "outside" when at home — is not
/// free: it labels the home wrongly, and it asks the launchpad to compress
/// music that should be sent untouched over the LAN.
Future<bool> isLocalAddress(String address) async {
  final host = Uri.tryParse('https://$address')?.host;
  final ip = host == null ? null : InternetAddress.tryParse(host);
  if (ip == null) return false;
  final b = ip.rawAddress;
  if (ip.type == InternetAddressType.IPv4) {
    return b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] < 32) || (b[0] == 192 && b[1] == 168);
  }
  if (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) return true; // link-local
  if ((b[0] & 0xfe) == 0xfc) return true; // unique local
  try {
    for (final iface in await NetworkInterface.list(type: InternetAddressType.IPv6)) {
      for (final a in iface.addresses) {
        if (_sameIPv6Subnet(a.rawAddress, b)) return true;
      }
    }
  } on Object {
    // Can't tell. "Outside" costs a re-probe, which is how it recovers.
  }
  return false;
}

/// Same /64: the standard size of a link's prefix, so the same /64 means
/// the same link.
bool _sameIPv6Subnet(List<int> a, List<int> b) {
  for (var i = 0; i < 8; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// A local HTTP server that makes paired homes look like LAN servers to the
/// rest of the app: `http://127.0.0.1:<port>/h/<home id>/...` is relayed to
/// that home's launchpad over pinned HTTPS, with the device's token.
///
/// The launchpad rewrites URLs straight into this loopback form, so browsing,
/// SOAP, album art and the audio player all work with plain local URLs, and
/// keep working when the phone moves between home Wi-Fi and the outside.
///
/// Audio downloads survive dropped connections: when the link breaks
/// mid-file, the proxy reconnects (on whichever address answers) and asks
/// for the rest with a Range request, so the player sees a pause, not an
/// error.
///
/// A loopback URL is reachable only by this device, so a renderer on the
/// LAN can't play from a home. [openRelay] adds a second listener on one of
/// this device's LAN addresses, where the same homes are served as
/// `http://<lan ip>:<port>/r/<token>/h/<home id>/...`. That listener is
/// open to everyone on that network, so it is deliberately narrow: an
/// unguessable token, GET and HEAD only, and only the paths [allowRelay]
/// names.
class HomeProxy {
  /// Used when free, so saved queues keep working across app runs.
  static const preferredPort = 47380;

  /// Loopback only. The disk writer owns the resume offset and retries.
  static const cacheRequestHeader = 'x-minstrel-cache-writer';

  /// How long a broken download keeps trying before giving up.
  final Duration maxOutage;

  /// Silence from the launchpad before resuming a stalled transfer.
  final Duration bodyIdleTimeout;

  HomeProxy({
    this.maxOutage = const Duration(minutes: 2),
    this.bodyIdleTimeout = const Duration(seconds: 10),
  });

  HttpServer? _server;
  final _links = <String, _Link>{};
  late final _artToken = _newToken();
  final _art = <String, Future<List<int>?> Function()>{};

  /// Native car lists fetch a thumbnail on demand. Only the app can register
  /// a source. No media server address or credentials go into the car URL.
  Uri carArtwork(String id, Future<List<int>?> Function() read) {
    _art.remove(id);
    if (_art.length >= 4096) _art.remove(_art.keys.first);
    _art[id] = read;
    return Uri.http('127.0.0.1:$port', '/art/$_artToken/$id');
  }

  /// The compression profile to ask launchpads for (`aac-192` and so on),
  /// or null for the original files. Only for this device's own playback
  /// away from home: at home the phone reaches the servers directly.
  String? compression;
  final _changes = StreamController<String>.broadcast();

  /// Ids of homes whose status changed.
  Stream<String> get changes => _changes.stream;

  int get port => _server!.port;

  Future<void> start({int port = preferredPort}) async {
    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException catch (e) {
      note('port $port taken (${e.osError?.message ?? e.message}), using another');
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    }
    note('listening on ${_server!.address.address}:${_server!.port}');
    _server!
      ..autoCompress = false
      ..idleTimeout = const Duration(seconds: 30)
      ..listen(_handle,
          onError: (Object e) => note('listener error: $e'),
          onDone: () => note('listener closed'));
  }

  /// What happened to the loopback listener, newest last, for the
  /// diagnostics page.
  final log = <String>[];

  /// Adds a line to [log].
  void note(String line) {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    log.add('$t $line');
    if (log.length > 40) log.removeRange(0, log.length - 40);
  }

  /// Connects to the loopback listener and asks it for nothing in
  /// particular: null when it answers, otherwise what went wrong.
  Future<String?> probe() async {
    final server = _server;
    if (server == null) return 'not started';
    try {
      final probe = await Socket.connect(InternetAddress.loopbackIPv4, server.port,
          timeout: const Duration(seconds: 1));
      probe.destroy();
      return null;
    } on Object catch (e) {
      return e is SocketException ? '${e.osError?.message ?? e.message} (errno ${e.osError?.errorCode})' : '$e';
    }
  }

  /// Listens again if the server stopped answering. iOS may take back the
  /// listening sockets of a suspended app without telling it, and on an
  /// iPadOS 27 device every home server showed "Connection refused" at
  /// 127.0.0.1 although the home itself answered (cause not yet known).
  /// Call before anything fetches through the proxy.
  Future<void> revive() async {
    final server = _server;
    if (server == null) return;
    final port = server.port;
    final why = await probe();
    if (why == null) return;
    // Not answering: listen again.
    note('not answering on $port: $why; listening again');
    await server.close(force: true);
    // The same port when it's free, so URLs handed out before still work.
    await start(port: port);
  }

  _Relay? _relay;

  /// Whether a renderer on the LAN can currently fetch home tracks through
  /// this device.
  bool get relaying => _relay != null;

  /// Finds a copy held on this device by its cache file name, so the relay
  /// can serve it to a player that cannot reach the server itself — away
  /// from home, or with home down altogether. Null where there is no cache.
  LocalCopy? Function(String name)? localCopies;

  /// How many relayed requests have been served this session. A renderer
  /// that cannot reach this device fails silently — it is handed a URL and
  /// simply never asks for it — so this is the only way to tell the
  /// difference between "playing" and "sitting there".
  int get relayServed => _relay?.served ?? 0;

  /// Opens the relay listener on [address], one of this device's own LAN
  /// addresses, and returns the base for relay URLs. Null when it can't
  /// bind. Each session gets a fresh token, so URLs from an earlier one
  /// stop working.
  Future<Uri?> openRelay(InternetAddress address) async {
    await closeRelay();
    final HttpServer server;
    try {
      server = await HttpServer.bind(address, 0);
    } on SocketException {
      return null;
    }
    server
      ..autoCompress = false
      ..idleTimeout = const Duration(seconds: 30)
      ..listen(_handle);
    final relay = _relay = _Relay(server, _newToken());
    return relay.base;
  }

  Future<void> closeRelay() async {
    final relay = _relay;
    _relay = null;
    await relay?.server.close(force: true);
  }

  /// The relay URL for a loopback home URL, or null when the relay isn't
  /// open. The URL still has to be named by [allowRelay] to be served.
  Uri? relayFor(Uri homeUrl) {
    final relay = _relay;
    if (relay == null || !isHomeUrl(homeUrl)) return null;
    return _throughRelay(relay.base, homeUrl);
  }

  static Uri _throughRelay(Uri relay, Uri homeUrl) {
    final query = homeUrl.hasQuery ? '?${homeUrl.query}' : '';
    return Uri.parse('${relay.origin}/r/${relay.pathSegments[1]}${homeUrl.path}$query');
  }

  /// The relay URL for a copy held on this device, named by its file name
  /// in the cache. Null when the relay isn't open. Still has to be named by
  /// [allowRelay] to be served.
  Uri? relayForCopy(String name) {
    final relay = _relay;
    return relay == null ? null : Uri.parse('${relay.base}/c/$name');
  }

  /// Limits the relay to the tracks and artwork of the current queue, using
  /// the relay URLs handed to the renderer. A renderer never needs more than
  /// what is queued, so a token that leaks exposes only that, not the
  /// library.
  void allowRelay(Iterable<Uri> relayUrls) {
    final relay = _relay;
    if (relay == null) return;
    final base = relay.base;
    relay.allowed = {
      for (final u in relayUrls)
        if (isRelayUrl(u) && u.scheme == base.scheme && u.authority == base.authority &&
            u.pathSegments[1] == relay.token) _relayedPath(u),
    };
  }

  /// Whether [uri] is one of this proxy's relay URLs: a home path (`h`) or
  /// a copy held on this device (`c`).
  static bool isRelayUrl(Uri uri) {
    final seg = uri.pathSegments;
    return seg.length >= 3 && seg[0] == 'r' && (seg[2] == 'h' || seg[2] == 'c');
  }

  /// Whether [uri] names a copy held on this device rather than a home.
  static bool isRelayedCopy(Uri uri) {
    final seg = uri.pathSegments;
    return seg.length >= 3 && seg[0] == 'r' && seg[2] == 'c';
  }

  /// The path a relay URL stands for: `/r/<token>/h/x/u/y` → `/h/x/u/y`.
  static String _relayedPath(Uri uri) {
    final prefix = '/r/${uri.pathSegments[1]}';
    final path = uri.path.startsWith(prefix) ? uri.path.substring(prefix.length) : uri.path;
    return uri.hasQuery ? '$path?${uri.query}' : path;
  }

  static String _newToken() {
    final rnd = Random.secure();
    return base64Url.encode(List<int>.generate(16, (_) => rnd.nextInt(256))).replaceAll('=', '');
  }

  /// Compares in constant time, so a wrong token tells nothing by how long
  /// it took to reject.
  static bool _sameToken(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  void add(Home home) {
    _links.remove(home.id)?.close();
    _links[home.id] = _Link(home, () => _changes.add(home.id), bodyIdleTimeout);
  }

  /// Takes new addresses for a home already added, without dropping
  /// downloads in progress.
  void update(Home home) {
    final link = _links[home.id];
    if (link == null) return add(home);
    link.home = home;
  }

  void remove(String id) => _links.remove(id)?.close();

  /// Finds the best address again on the next request, after the network
  /// may have changed (arriving home, leaving it). Transfers under way keep
  /// their connection.
  void recheck() {
    for (final l in _links.values) {
      l.recheck();
    }
  }

  HomeStatus status(String id) => _links[id]?.status ?? const HomeStatus(HomeState.unreachable);

  /// The loopback base for a home's URLs.
  Uri base(String id) => Uri.parse('http://127.0.0.1:$port/h/$id');

  /// Points a saved URL (from an earlier run, maybe on another port) at
  /// this proxy. A saved relay URL comes back as a loopback one: its token
  /// and the address it was served on are both gone, and this device can
  /// always play it itself.
  Uri rehome(Uri uri) {
    // A copy served to a player on the last network: the loopback form of
    // that path serves nothing, so it goes back to the server it came from
    // and is resolved again from scratch — by then the cache may not even
    // hold it any more.
    if (isRelayedCopy(uri)) {
      final name = uri.pathSegments.skip(3).join('/');
      return localCopies?.call(name)?.source ?? uri;
    }
    if (isRelayUrl(uri)) return Uri.parse('http://127.0.0.1:$port${_relayedPath(uri)}');
    return uri.host == '127.0.0.1' && uri.pathSegments.firstOrNull == 'h' && uri.port != port
        ? uri.replace(port: port)
        : uri;
  }

  /// Whether [uri] reaches a home through this proxy (so only this device
  /// can fetch it: a renderer can't).
  static bool isHomeUrl(Uri uri) => uri.host == '127.0.0.1' && uri.pathSegments.firstOrNull == 'h';

  /// The home network URL a loopback home URL stands for, for a renderer
  /// on that network: `/h/<home>/u/<ip:port>/<path>` is `http://<ip:port>/<path>`
  /// as the launchpad relays it. Null unless this device is connected to
  /// that home from inside it, since only then is the renderer it sees on
  /// the same network as the server.
  ///
  /// Without this, every track from a server known only through a
  /// launchpad -- a Subsonic account on the bridge, a server discovery here
  /// misses -- would have to pass through this phone to reach a player
  /// standing next to the server.
  Uri? lanUrlFor(Uri homeUrl) {
    final parts = lanParts(homeUrl);
    if (parts == null) return null;
    final s = status(parts.home);
    if (s.state != HomeState.connected || !s.atHome) return null;
    return parts.url;
  }

  /// Routes a home track's cover by the same path as its playable resource.
  /// Only a media URL from that track's home and server can accompany it.
  static Uri? rendererArtwork(Uri original, Uri played, Uri artwork) {
    final track = lanParts(original);
    final cover = lanParts(artwork);
    if (track == null || cover == null || track.home != cover.home ||
        track.url.authority != cover.url.authority) {
      return null;
    }
    if (played == track.url) return cover.url;
    if (played.isScheme('http') && played.host.isNotEmpty && isRelayUrl(played) &&
        (isRelayedCopy(played) || played == _throughRelay(played, original))) {
      return _throughRelay(played, artwork);
    }
    return null;
  }

  /// Splits a loopback home URL into its home id and the home network URL
  /// it relays, when the origin is a private IPv4 address and port (what
  /// launchpads relay). Null otherwise.
  static ({String home, Uri url})? lanParts(Uri homeUrl) {
    if (!isHomeUrl(homeUrl)) return null;
    final seg = homeUrl.pathSegments;
    if (seg.length < 4 || seg[2] != 'u') return null;
    final hostPort = seg[3].split(':');
    if (hostPort.length != 2) return null;
    final ip = InternetAddress.tryParse(hostPort[0]);
    final port = int.tryParse(hostPort[1]);
    if (ip == null || ip.type != InternetAddressType.IPv4 || port == null || port < 1 || port > 65535) return null;
    final b = ip.rawAddress;
    final private = b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] < 32) || (b[0] == 192 && b[1] == 168);
    if (!private) return null;
    // Keep the path exactly as escaped: tokens and ids in it must not be
    // re-encoded on the way.
    final raw = homeUrl.toString();
    final marker = '/u/${seg[3]}';
    final at = raw.indexOf(marker);
    if (at < 0) return null;
    final rest = raw.substring(at + marker.length);
    return (home: seg[1], url: Uri.parse('http://${seg[3]}${rest.isEmpty ? '/' : rest}'));
  }

  /// Connects to a home and lists its media servers.
  Future<LaunchpadInfo> info(String id) async {
    final link = _links[id];
    if (link == null) throw const LaunchpadException(LaunchpadProblem.notPaired);
    final resp = await link.send('GET', '/api/info', const {}, null, base(id));
    final body = await utf8.decodeStream(resp.timeout(bodyIdleTimeout));
    if (resp.statusCode != 200) throw LaunchpadException(_problemFor(resp) ?? LaunchpadProblem.unreachable);
    final info = LaunchpadInfo.fromJson(jsonDecode(body) as Map<String, dynamic>);
    link.transcode = info.transcode;
    link.video = info.video;
    link.canWrite = info.canWrite;
    return info;
  }

  /// A launchpad API request: [body] is sent as JSON, and the answer
  /// decoded from JSON (null when empty). A refusal throws an
  /// [HttpException] with the launchpad's explanation.
  Future<Object?> api(String id, String method, String path, [Object? body]) async {
    final link = _links[id];
    if (link == null) throw const LaunchpadException(LaunchpadProblem.notPaired);
    final resp = await link.send(
      method,
      path,
      body == null ? const {} : {'content-type': ['application/json']},
      body == null ? null : utf8.encode(jsonEncode(body)),
      base(id),
    );
    final text = await utf8.decodeStream(resp);
    if (resp.statusCode == 401) throw const LaunchpadException(LaunchpadProblem.notPaired);
    if (resp.statusCode >= 300) throw HttpException(text.trim().isEmpty ? 'HTTP ${resp.statusCode}' : text.trim());
    return text.isEmpty ? null : jsonDecode(text);
  }

  /// Whether home [id]'s launchpad can compress, as of its last answer.
  bool canCompress(String id) => _links[id]?.transcode.isNotEmpty ?? false;

  /// For showing playlist actions. The launchpad checks each write itself.
  bool canWrite(String id) => _links[id]?.canWrite ?? false;

  /// Profile a local GET for music from this home would actually request.
  String? compressionFor(String id) {
    final link = _links[id];
    final profile = compression;
    if (link == null || link.status.atHome || !link.transcode.contains(profile)) return null;
    return profile;
  }

  /// How far from home this device may fetch video from home [id], as that
  /// launchpad last said. Its owner decides; this is only so the app can
  /// grey out what it would be refused.
  VideoReach videoReach(String id) => _links[id]?.video ?? VideoReach.home;

  /// Whether video from home [id] may be played over the route in use now.
  bool videoAllowed(String id) => videoReach(id).allows(_links[id]?.status);

  Future<void> close() async {
    for (final l in _links.values) {
      l.close();
    }
    _links.clear();
    _art.clear();
    await closeRelay();
    await _server?.close(force: true);
    await _changes.close();
  }

  /// Serves a copy held on this device to a player on the network.
  ///
  /// Players ask for ranges — to seek, and some simply to start — so this
  /// answers them rather than only whole files. One range per request is
  /// all any player asks for, and multipart responses are not worth the
  /// code they would take.
  Future<void> _serveCopy(HttpRequest req, HttpResponse res, String name) async {
    final copy = localCopies?.call(name);
    if (copy == null || !await copy.file.exists()) {
      return _deny(res, HttpStatus.notFound);
    }
    final length = await copy.file.length();
    final asked = req.headers.value(HttpHeaders.rangeHeader);
    final parts = asked == null
        ? null
        : RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(asked.trim());
    final from = parts?.group(1) ?? '';
    final to = parts?.group(2) ?? '';
    // A Range in units we don't know, or one we can't make sense of, is
    // ignored and the whole file sent — what RFC 9110 asks for, and what
    // keeps an unfamiliar player working. Only a well-formed range that
    // cannot be met is refused.
    final wantsRange = parts != null && !(from.isEmpty && to.isEmpty) && length > 0;
    final range = wantsRange ? _satisfy(from, to, length) : null;
    if (wantsRange && range == null) {
      res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
      return res.close();
    }
    final (start, end) = range ?? (0, length - 1);
    res.statusCode = range == null ? HttpStatus.ok : HttpStatus.partialContent;
    res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (range != null) {
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
    }
    try {
      res.headers.contentType = ContentType.parse(copy.mimeType ?? 'application/octet-stream');
    } on FormatException {
      res.headers.contentType = ContentType.binary;
    }
    res.contentLength = end - start + 1;
    if (req.method == 'HEAD') return res.close();
    await res.addStream(copy.file.openRead(start, end + 1));
    await res.close();
  }

  /// The byte range `from`-`to` asks for, clamped to [length], or null
  /// when it cannot be met at all.
  static (int, int)? _satisfy(String from, String to, int length) {
    if (from.isEmpty) {
      final last = int.tryParse(to);
      if (last == null || last <= 0) return null;
      return (last >= length ? 0 : length - last, length - 1);
    }
    final start = int.tryParse(from);
    if (start == null || start >= length) return null;
    final end = to.isEmpty ? length - 1 : int.tryParse(to);
    if (end == null || end < start) return null;
    return (start, end >= length ? length - 1 : end);
  }

  static const _hopByHop = {
    cacheRequestHeader,
    'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization', 'te', 'trailer',
    'transfer-encoding', 'upgrade', 'host', 'content-length', 'accept-encoding', 'authorization',
  };

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    var started = false;
    try {
      final relay = _relay;
      final onRelay = relay != null && req.connectionInfo?.localPort == relay.server.port;
      // The loopback listener is this device only; the relay listener is
      // open to a whole network, so it is checked before anything else.
      var local = req.uri.path;
      if (onRelay) {
        if (req.method != 'GET' && req.method != 'HEAD') {
          return _deny(res, HttpStatus.methodNotAllowed);
        }
        final seg = req.uri.pathSegments;
        // A renderer can't send an Authorization header, so the capability
        // is the URL itself. A wrong one gets the same bare 404 as a
        // nonexistent path, so scanners learn nothing.
        if (seg.length < 3 || seg[0] != 'r' || !_sameToken(seg[1], relay.token)) {
          return _deny(res, HttpStatus.notFound);
        }
        local = local.substring('/r/${seg[1]}'.length);
        final asked = req.uri.hasQuery ? '$local?${req.uri.query}' : local;
        if (!relay.allowed.contains(asked)) return _deny(res, HttpStatus.notFound);
        relay.served++;
        // A copy held here: served from disk, with no home involved at all.
        if (local.startsWith('/c/')) {
          return await _serveCopy(req, res, local.substring('/c/'.length));
        }
      } else if (req.uri.pathSegments case ['art', final token, final id]) {
        if (req.method != 'GET' || !_sameToken(token, _artToken)) return _deny(res, HttpStatus.notFound);
        final bytes = await _art[id]?.call();
        if (bytes == null) return _deny(res, HttpStatus.notFound);
        res.headers.contentType = ContentType('image', 'png');
        res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        res.contentLength = bytes.length;
        res.add(bytes);
        await res.close();
        return;
      } else if (req.uri.pathSegments.firstOrNull == 'r') {
        // Relay URLs are not served on loopback: they carry no home id of
        // their own until the prefix is checked above.
        return _deny(res, HttpStatus.notFound);
      }
      final seg = local.split('/')..removeWhere((s) => s.isEmpty);
      final link = seg.length >= 2 && seg[0] == 'h' ? _links[seg[1]] : null;
      if (link == null) {
        final reconnecting = !onRelay && seg.length >= 2 && seg[0] == 'h' &&
            req.method == 'GET' && req.headers.value(cacheRequestHeader) == '1';
        return _deny(res, reconnecting ? HttpStatus.serviceUnavailable : HttpStatus.notFound);
      }
      final prefix = '/h/${seg[1]}';
      var path = local.substring(prefix.length);
      if (path.isEmpty) path = '/';
      if (req.uri.hasQuery) path += '?${req.uri.query}';
      final body = req.method == 'GET' || req.method == 'HEAD'
          ? null
          : await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      final headers = <String, List<String>>{};
      req.headers.forEach((k, v) {
        if (!_hopByHop.contains(k)) headers[k] = v;
      });

      final base = this.base(seg[1]);
      final profile = compressionFor(seg[1]);
      // Not for a renderer: the metadata it was given names the original
      // format, and a player handed AAC under an audio/flac label rejects
      // it. Compression is for this device's own playback.
      if (profile != null && !onRelay && req.method == 'GET' && path.startsWith('/u/')) {
        headers['x-minstrel-transcode'] = [profile];
      }
      final cacheWriter = !onRelay && req.method == 'GET' && req.headers.value(cacheRequestHeader) == '1';
      final up = !onRelay && !cacheWriter && req.method == 'GET' && path.startsWith('/u/')
          ? await link.getMedia(path, headers, base)
          : await link.send(req.method, path, headers, body, base);
      res.statusCode = up.statusCode;
      up.headers.forEach((k, v) {
        if (!_hopByHop.contains(k)) {
          for (final x in v) {
            res.headers.add(k, x, preserveHeaderCase: true);
          }
        }
      });
      res.contentLength = up.contentLength;
      started = true;
      if (req.method == 'HEAD') {
        await up.drain<void>();
      } else if (cacheWriter) {
        // Never race the writer with a second retry loop in the proxy.
        // A broken chunked response must not be mistaken for a complete file.
        res.bufferOutput = false;
        try {
          await res.addStream(up.timeout(bodyIdleTimeout));
        } on Object {
          (await res.detachSocket(writeHeaders: false)).destroy();
          return;
        }
      } else {
        await res.addStream(_resumable(link, path, headers, up, base, req.method));
      }
      await res.close();
    } on LaunchpadException catch (e) {
      if (started) return _abort(res);
      res.statusCode = e.problem == LaunchpadProblem.notPaired ? 401 : HttpStatus.gatewayTimeout;
      res.headers.set('X-Launchpad-Error', e.problem.name);
      res.write(e);
      await res.close();
    } on Object {
      // The player hung up (seek, skip) or the stream broke for good.
      await _abort(res);
    }
  }

  static Future<void> _deny(HttpResponse res, int status) async {
    res.statusCode = status;
    await res.close();
  }

  static Future<void> _abort(HttpResponse res) async {
    try {
      await res.close();
    } on Object {
      // already gone
    }
  }

  /// The body of [first], reconnecting from where it broke off when the
  /// response supports byte ranges, or is a compressed stream: the
  /// launchpad carries on converting when the phone drops out, so asking
  /// again gets the same stream, from the cache once it is done, and the
  /// part already played is skipped.
  Stream<List<int>> _resumable(_Link link, String path, Map<String, List<String>> headers,
      HttpClientResponse first, Uri base, String method) async* {
    final span = method == 'GET' ? AudioByteRange.of(first) : null;
    final profile = first.headers.value('x-minstrel-transcoded');
    final converted = method == 'GET' && first.statusCode == HttpStatus.ok && profile != null;
    if (span == null && !converted) {
      yield* first;
      return;
    }
    var pos = span?.start ?? 0;
    var end = span?.end;
    var total = span?.total;
    final etag = first.headers.value(HttpHeaders.etagHeader);
    HttpClientResponse? current = first;
    var skip = 0; // bytes of a restarted stream already passed on
    DateTime? outage;
    var delay = const Duration(milliseconds: 500);
    while (end == null || pos <= end) {
      if (current == null) {
        final since = outage ??= DateTime.now();
        if (DateTime.now().difference(since) > maxOutage) {
          throw const LaunchpadException(LaunchpadProblem.unreachable);
        }
        await Future<void>.delayed(delay);
        if (_links[link.home.id] != link) throw const LaunchpadException(LaunchpadProblem.unreachable);
        delay = Duration(milliseconds: min(delay.inMilliseconds * 2, 8000));
        try {
          final range = end == null ? 'bytes=$pos-' : 'bytes=$pos-$end';
          final r = await link.getMedia(path, {
            ...headers,
            HttpHeaders.rangeHeader: [range],
            if (etag != null && !etag.startsWith('W/')) HttpHeaders.ifRangeHeader: [etag],
          }, base);
          final same = r.headers.value('x-minstrel-transcoded') == profile &&
              (etag == null || r.headers.value(HttpHeaders.etagHeader) == etag);
          final part = r.statusCode == HttpStatus.partialContent ? AudioByteRange.of(r) : null;
          if (same && part != null && part.start == pos && (end == null || part.end <= end) &&
              (total == null || part.total == total)) {
            current = r;
            total ??= part.total;
            end ??= total == null ? part.end : total - 1;
            skip = 0;
          } else if (same && r.statusCode == HttpStatus.ok &&
              (end == null || (etag != null && !etag.startsWith('W/') && r.contentLength == total))) {
            // A full replay may replace a failed range. Keep the original
            // representation and emit only the outstanding bytes.
            current = r;
            skip = pos;
          } else {
            // A mismatched response can itself stall, or be a whole track.
            await r.listen(null).cancel();
            continue;
          }
        } on Object {
          continue;
        }
      }
      // Forward pauses and cancellation to the active read. A player that
      // stops reading must neither time out nor start another range request.
      final limit = end;
      var interrupted = false;
      final replay = current.statusCode == HttpStatus.ok && skip > 0;
      yield* current.timeout(bodyIdleTimeout).transform(StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (chunk, sink) {
          if (chunk.length <= skip) {
            skip -= chunk.length;
            return;
          }
          if (skip > 0) chunk = chunk.sublist(skip);
          skip = 0;
          if (limit != null && pos + chunk.length > limit + 1) {
            if (!replay) throw const HttpException('Launchpad exceeded the requested range');
            chunk = chunk.sublist(0, limit + 1 - pos);
          }
          pos += chunk.length;
          outage = null;
          delay = const Duration(milliseconds: 500);
          sink.add(chunk);
          if (replay && limit != null && pos > limit) sink.close();
        },
        handleError: (_, _, sink) {
          interrupted = true;
          sink.close();
        },
      ));
      // Only a clean end can finish a conversion of unknown length.
      if (!interrupted && end == null && skip == 0) return;
      current = null;
    }
  }
}

/// A copy of a track held on this device, for the relay to serve.
class LocalCopy {
  final File file;

  /// What the file holds, for the Content-Type a player is given.
  final String? mimeType;

  /// The server URL this is a copy of, so a saved queue naming the copy can
  /// be turned back into something that resolves afresh on the next run.
  final Uri? source;

  const LocalCopy(this.file, this.mimeType, {this.source});
}

/// The relay listener: one session, one token, one set of allowed paths.
class _Relay {
  final HttpServer server;
  final String token;

  /// Paths of the tracks currently queued; nothing else is served.
  Set<String> allowed = const {};

  /// Requests that got past the token and the queue.
  int served = 0;

  _Relay(this.server, this.token);

  Uri get base => Uri.parse('http://${server.address.address}:${server.port}/r/$token');
}

/// Of [candidates], this device's address on the same network as [peer]:
/// the one sharing the longest prefix with it.
///
/// Guesswork, necessarily. Dart exposes no netmasks, and a connected
/// socket's `address` is the peer rather than the local end, so there is no
/// way to ask which address would be used. Requiring the first two octets
/// to match is what stops a cellular or VPN address being offered to a
/// player on the Wi-Fi.
InternetAddress? addressNearest(InternetAddress peer, Iterable<InternetAddress> candidates) {
  if (peer.type != InternetAddressType.IPv4) return null;
  InternetAddress? best;
  var bestBits = 0;
  for (final a in candidates) {
    if (a.type != InternetAddressType.IPv4 || a.isLoopback) continue;
    final bits = _commonPrefixBits(a.rawAddress, peer.rawAddress);
    if (bits > bestBits) {
      bestBits = bits;
      best = a;
    }
  }
  return bestBits >= 16 ? best : null;
}

int _commonPrefixBits(List<int> a, List<int> b) {
  var n = 0;
  for (var i = 0; i < 4; i++) {
    final diff = a[i] ^ b[i];
    if (diff == 0) {
      n += 8;
      continue;
    }
    for (var bit = 7; bit >= 0 && (diff >> bit) & 1 == 0; bit--) {
      n++;
    }
    break;
  }
  return n;
}

/// This device's own address on the network it reaches [target] by. Null
/// when the target isn't an IPv4 address on a network this device is on:
/// the relay serves IPv4 LANs, which is what renderers speak.
Future<InternetAddress?> localAddressToward(Uri target) async {
  try {
    final peer = InternetAddress.tryParse(target.host) ??
        (await InternetAddress.lookup(target.host, type: InternetAddressType.IPv4)).firstOrNull;
    if (peer == null) return null;
    final ifaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
    return addressNearest(peer, [for (final i in ifaces) ...i.addresses]);
  } on Object {
    return null;
  }
}

LaunchpadProblem? _problemFor(HttpClientResponse r) {
  final kind = r.headers.value('x-launchpad-error');
  return switch (kind) {
    'server-unreachable' => LaunchpadProblem.serverUnreachable,
    'unknown-server' => LaunchpadProblem.unknownServer,
    _ => r.statusCode == 401
        ? LaunchpadProblem.notPaired
        : r.statusCode == 429
            ? LaunchpadProblem.blocked
            : null,
  };
}

/// One home's connection: which launchpad address works right now.
class _Link {
  Home home;
  final void Function() _changed;
  final Duration _bodyIdleTimeout;
  bool _mismatch = false;
  late final HttpClient _client = pinnedHttpClient(home.fingerprint, onMismatch: () => _mismatch = true);
  String? _address;
  DateTime? _probedAt;

  /// Compression profiles the launchpad offers.
  List<String> transcode = const [];

  /// How far from home this device may fetch video.
  VideoReach video = VideoReach.home;
  bool canWrite = false;
  Future<String>? _probing;
  HomeStatus status = const HomeStatus(HomeState.connecting);

  _Link(this.home, this._changed, this._bodyIdleTimeout);

  void _set(HomeStatus s) {
    if (s.state == status.state &&
        s.address == status.address &&
        s.problem == status.problem &&
        s.viaSatellite == status.viaSatellite &&
        s.atHome == status.atHome &&
        s.tried.join('\n') == status.tried.join('\n')) {
      return;
    }
    status = s;
    _changed();
  }

  void recheck() {
    if (_probing == null) _address = null;
  }

  Future<String> _connect() {
    final addr = _address;
    if (addr != null) {
      // Recheck now and then, to move to the LAN address on arriving home.
      final stale = DateTime.now().difference(_probedAt!) > const Duration(minutes: 2);
      if (stale && _probing == null && !status.atHome) unawaited(_probe().catchError((_) => addr));
      return Future.value(addr);
    }
    return _probe();
  }

  Future<String> _probe() => _probing ??= () async {
        _mismatch = false;
        try {
          final addr = await findLaunchpad(_client, home.addresses,
              relays: home.relays, token: home.token, mismatched: () => _mismatch, bodyIdleTimeout: _bodyIdleTimeout);
          _address = addr;
          _probedAt = DateTime.now();
          _set(HomeStatus(HomeState.connected,
              address: addr,
              viaSatellite: home.relays.contains(addr),
              atHome: await isLocalAddress(addr)));
          return addr;
        } on LaunchpadException catch (e) {
          if (_address == null) {
            _set(HomeStatus(e.problem == LaunchpadProblem.notPaired ? HomeState.notPaired : HomeState.unreachable,
                problem: e.problem, tried: e.tried));
          }
          rethrow;
        } finally {
          _probing = null;
        }
      }();

  // A range rejection is an HTTP issue, even with no disk cache. Retry
  // once as a full GET. The caller checks any already-started response.
  Future<HttpClientResponse> getMedia(String path, Map<String, List<String>> headers, Uri base) async {
    final response = await send('GET', path, headers, null, base);
    if (response.statusCode != HttpStatus.requestedRangeNotSatisfiable ||
        !headers.containsKey(HttpHeaders.rangeHeader)) {
      return response;
    }
    await response.listen(null).cancel();
    return send('GET', path, Map.of(headers)
      ..remove(HttpHeaders.rangeHeader)
      ..remove(HttpHeaders.ifRangeHeader), null, base);
  }

  /// Sends a request to the launchpad, finding a working address first and
  /// trying another once if the request is safe to repeat.
  Future<HttpClientResponse> send(
      String method, String path, Map<String, List<String>> headers, List<int>? body, Uri base) async {
    for (var attempt = 0;; attempt++) {
      final addr = await _connect();
      var canRetry = attempt == 0;
      try {
        final rq = await _client.openUrl(method, Uri.parse('https://$addr$path'));
        rq.followRedirects = false;
        headers.forEach(rq.headers.set);
        rq.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${home.token}');
        rq.headers.set('X-Minstrel-Base', base.toString());
        // UPnP reads and writes both use POST. Once we start sending a write,
        // a lost reply could mean the server already added the track.
        if (canRetry && method == 'POST' && path.startsWith('/u/')) {
          final action = rq.headers.value('soapaction')?.split('#').last.replaceAll('"', '');
          canRetry = action == 'Browse' || action == 'Search' || action?.startsWith('Get') == true;
        }
        if (body != null) {
          rq.contentLength = body.length;
          rq.add(body);
        }
        final resp = await rq.close().timeout(const Duration(seconds: 60));
        if (resp.statusCode == 401) {
          _set(const HomeStatus(HomeState.notPaired, problem: LaunchpadProblem.notPaired));
        }
        return resp;
      } on Object catch (e) {
        if (!isConnectionError(e)) rethrow;
        _address = null;
        if (!canRetry) {
          final tried = ['$addr — ${describeFailure(e, mismatched: _mismatch)}'];
          _set(HomeStatus(HomeState.unreachable,
              problem: _mismatch ? LaunchpadProblem.wrongCertificate : LaunchpadProblem.unreachable,
              tried: tried));
          throw LaunchpadException(LaunchpadProblem.unreachable, e, tried);
        }
      }
    }
  }

  void close() => _client.close(force: true);
}
