import 'dart:convert';
import 'dart:io';

import 'device.dart';
import 'home_proxy.dart';

/// WiiM still advertises 0–100 over UPnP when Fixed Volume Output is on.
/// An unavailable hint leaves the renderer's normal volume path in place.
Future<bool> readWiimFixedVolume(UpnpDevice device) async {
  final status = await _readStatus(device, 'getStatusEx');
  return status?['volume_control'] == '1';
}

/// A Connect session can leave the old UPnP queue and clock intact.
/// Only the native playlist can supply a volume for our playing track.
Future<({bool external, int? playingVolume})> readWiimInput(UpnpDevice device) async {
  final player = await _readStatus(device, 'getPlayerStatus');
  if (player == null || player['error'] != null || player['status'] == 'Failed') {
    return (external: false, playingVolume: null);
  }
  const inputs = {
    '11', '16', // Local media
    '40', '41', '42', '43', '44', '45', '47', // Analog, Bluetooth and digital inputs
    '49', '51', '54', '58', // HDMI, USB DAC, phono and ARC
  };
  final mode = player['mode']?.toString();
  final status = player['status'];
  const services = {'1', '31', '32'}; // AirPlay, Spotify Connect, TIDAL Connect
  final external = inputs.contains(mode) || (services.contains(mode) && (status == 'play' || status == 'pause'));
  final level = mode == '10' && status == 'play' ? int.tryParse('${player['vol']}') : null;
  return (external: external, playingVolume: level != null && level >= 0 && level <= 100 ? level : null);
}

/// The switch replies with plain text. The next polls confirm the source
/// and playing occurrence before the renderer can be asked to seek.
Future<void> selectWiimWifi(UpnpDevice device) async {
  await _request(device, 'setPlayerCmd:switchmode:wifi');
}

Future<Map<String, dynamic>?> _readStatus(UpnpDevice device, String command) async {
  final body = await _request(device, command);
  if (body == null) return null;
  try {
    final status = jsonDecode(body);
    return status is Map<String, dynamic> ? status : null;
  } on FormatException {
    return null;
  }
}

Future<String?> _request(UpnpDevice device, String command) async {
  if (!device.isWiiM) return null;
  final uri = Uri(scheme: 'https', host: device.location.host, path: '/httpapi.asp',
      queryParameters: {'command': command});
  if (!await isLocalAddress(uri.authority)) return null;

  // Never reuse this exception for discovery, SOAP, redirects or a proxy.
  final client = HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..badCertificateCallback = (cert, host, port) =>
        host == uri.host && port == uri.port && cert.issuer == cert.subject;

  Future<String?> read() async {
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) return null;
    final bytes = <int>[];
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 64 * 1024) return null;
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes);
  }

  try {
    return await read().timeout(const Duration(seconds: 2));
  } on Exception {
    return null;
  } finally {
    client.close(force: true);
  }
}
