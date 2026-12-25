import 'dart:convert';

import 'package:http/http.dart' as http;

import 'avtransport_queue.dart';
import 'device.dart';
import 'openhome.dart';
import 'protocol_info.dart';
import 'renderer_held_queue.dart';
import 'renderer_queue.dart';
import 'services.dart';
import 'soap.dart';
import 'wiim_queue.dart';
import 'wiim_status.dart';

/// How a renderer is driven, best first.
enum QueueStrategy {
  /// OpenHome Playlist: the open standard for renderer-held queues.
  openHome,

  /// A vendor playlist service driven through AVTransport.
  playlistExtension,

  /// The complete WiiM CurrentQueue shared with WiiM Home.
  wiim,

  /// Plain AVTransport: the phone holds the queue and hands over one track
  /// at a time.
  avTransport,
}

/// A renderer: the AVTransport and/or OpenHome services found in one
/// device description, whether on the same device or split between root
/// and embedded devices.
class MediaRenderer {
  final UpnpDevice device;
  final List<UpnpDevice> parts;
  final AVTransport? transport;
  final RenderingControl? renderingControl;
  final ConnectionManager? connectionManager;
  final OhPlaylist? ohPlaylist;
  final OhTime? ohTime;
  final OhProduct? ohProduct;
  final OhVolume? ohVolume;
  final PlaylistExtension? playlistExtension;
  final StreamMagicControl? streamMagic;
  final http.Client _http;
  final WiimQueueBackend Function()? _wiim;
  ({bool supported, bool shuffle})? _wiimSupport;

  List<ProtocolInfo>? _sinks;
  bool? _supportsSetNext;
  VolumeRange? _volumeRange;
  bool _volumeRangeRead = false;
  int? _volumeUnity;

  MediaRenderer._(
    this.device,
    this.parts,
    this._http, {
    this.transport,
    this.renderingControl,
    this.connectionManager,
    this.ohPlaylist,
    this.ohTime,
    this.ohProduct,
    this.ohVolume,
    this.playlistExtension,
    this.streamMagic,
    this._wiim,
  });

  /// Builds a renderer from the devices of one description document, or
  /// returns null if none of them can play.
  static MediaRenderer? fromDevices(List<UpnpDevice> devices, SoapClient soap, http.Client client) {
    UpnpService? find(bool Function(String type) match) {
      for (final d in devices) {
        for (final s in d.services) {
          if (match(s.serviceType)) return s;
        }
      }
      return null;
    }

    bool oh(String type, String name) => type.startsWith('urn:av-openhome-org:service:$name:');
    bool upnp(String type, String name) => type.startsWith('urn:schemas-upnp-org:service:$name:');

    final avt = find((t) => upnp(t, 'AVTransport'));
    final playlist = find((t) => oh(t, 'Playlist'));
    if (avt == null && playlist == null) return null;

    // Name the renderer after its MediaRenderer device when there is one;
    // OpenHome products sometimes carry a room-prefixed name.
    final main = devices.where((d) => d.isMediaRenderer).firstOrNull ??
        devices.where((d) => d.services.any((s) => oh(s.serviceType, 'Product'))).firstOrNull ??
        devices.first;

    T? wrap<T>(UpnpService? s, T Function(SoapClient, UpnpService) f) => s == null ? null : f(soap, s);
    final rc = find((t) => upnp(t, 'RenderingControl'));
    final cm = find((t) => upnp(t, 'ConnectionManager'));
    final ext = find((t) => t.startsWith(PlaylistExtension.serviceTypePrefix));
    final wiim = find((t) => t.startsWith(WiimQueueBackend.serviceTypePrefix));
    final transport = wrap(avt, AVTransport.new);
    return MediaRenderer._(
      main,
      devices,
      client,
      transport: transport,
      wiim: transport == null || wiim == null ? null : () => WiimQueueBackend(soap, wiim, transport, device: main),
      renderingControl: wrap(rc, RenderingControl.new),
      connectionManager: wrap(cm, ConnectionManager.new),
      ohPlaylist: wrap(playlist, OhPlaylist.new),
      ohTime: wrap(find((t) => oh(t, 'Time')), OhTime.new),
      ohProduct: wrap(find((t) => oh(t, 'Product')), OhProduct.new),
      ohVolume: wrap(find((t) => oh(t, 'Volume')), OhVolume.new),
      playlistExtension: avt == null ? null : wrap(ext, PlaylistExtension.new),
      streamMagic: wrap(find((t) => t.startsWith(StreamMagicControl.serviceTypePrefix)), StreamMagicControl.new),
    );
  }

  String get udn => device.udn;
  String get name => device.friendlyName;

  /// UDNs of every device this renderer was assembled from, for matching
  /// SSDP announcements.
  Set<String> get udns => {for (final d in parts) d.udn};

  QueueStrategy get strategy => ohPlaylist != null
      ? QueueStrategy.openHome
      : playlistExtension != null
          ? QueueStrategy.playlistExtension
          : _wiim != null && _wiimSupport?.supported != false
              ? QueueStrategy.wiim
              : QueueStrategy.avTransport;

  /// Whether playback continues without the phone.
  bool get holdsQueue => strategy != QueueStrategy.avTransport;

  /// Formats the renderer accepts. Cached; an empty list means unknown, in
  /// which case callers should assume common formats.
  Future<List<ProtocolInfo>> sinks() async {
    if (_sinks != null) return _sinks!;
    try {
      _sinks = connectionManager != null
          ? await connectionManager!.sinkProtocols()
          : await ohPlaylist?.protocolInfo() ?? const [];
    } on Object {
      _sinks = const [];
    }
    return _sinks!;
  }

  Future<bool> supportsSetNext() async {
    final t = transport;
    if (t == null) return false;
    return _supportsSetNext ??= await AVTransport.supportsSetNext(t.service, (u) async {
      final r = await _http.get(u).timeout(const Duration(seconds: 5));
      return utf8.decode(r.bodyBytes, allowMalformed: true);
    });
  }

  /// A queue using the best strategy this renderer supports.
  Future<RendererQueue> createQueue({Duration pollInterval = const Duration(seconds: 1),
      bool followExternalWiiM = true}) async {
    switch (strategy) {
      case QueueStrategy.openHome:
        return RendererHeldQueue(
          OpenHomeBackend(ohPlaylist!, time: ohTime, product: ohProduct),
          pollInterval: pollInterval,
        );
      case QueueStrategy.playlistExtension:
        return RendererHeldQueue(
          PlaylistExtensionBackend(playlistExtension!, transport!, control: streamMagic),
          pollInterval: pollInterval,
        );
      case QueueStrategy.wiim:
        final backend = _wiim!()..followExternal = followExternalWiiM;
        final support = _wiimSupport ??= await backend.supported();
        if (support.supported) {
          return RendererHeldQueue(backend, pollInterval: pollInterval, nativeShuffle: support.shuffle,
              readInput: !followExternalWiiM && device.isWiiM ? () => readWiimInput(device) : null);
        }
        continue plain;
      plain:
      case QueueStrategy.avTransport:
        return AvTransportQueue(
          transport: transport!,
          renderingControl: renderingControl,
          sinks: await sinks(),
          supportsSetNext: await supportsSetNext(),
          pollInterval: pollInterval,
        );
    }
  }

  /// Share one read per discovered renderer between Play on and playback.
  late final Future<bool> wiimFixedVolume = readWiimFixedVolume(device);

  Future<int?> volume() async {
    if (await wiimFixedVolume) return null;
    return ohVolume != null ? ohVolume!.volume() : renderingControl?.volume();
  }

  Future<void> setVolume(int v) async {
    // Even an explicit preference cannot change a fixed hardware output.
    final range = _volumeRange;
    if ((range != null && range.min == range.max) || await wiimFixedVolume) return;
    if (ohVolume != null) {
      await ohVolume!.setVolume(v);
    } else {
      await renderingControl?.setVolume(v);
    }
  }

  /// The level at which the renderer passes the signal at 0 dB, as an
  /// OpenHome renderer reports it; known after [volumeRange]. Other
  /// renderers don't say, so this stays null for them.
  int? get volumeUnity => _volumeUnity;

  /// The scale [volume] and [setVolume] use, as the renderer declares it;
  /// null if it declares none (callers then assume 0 to 100). Cached once
  /// read; a failed read is retried next time.
  Future<VolumeRange?> volumeRange() async {
    if (_volumeRangeRead) return _volumeRange;
    try {
      final oh = ohVolume;
      final rc = renderingControl;
      if (oh != null) {
        final (:max, :unity) = await oh.characteristics();
        if (max != null && max >= 0) _volumeRange = (min: 0, max: max);
        if (max != null && unity != null && unity > 0 && unity <= max) _volumeUnity = unity;
      } else if (rc != null) {
        final r = await SoapClient(_http, timeout: const Duration(seconds: 5))
            .serviceDescription(rc.service.scpdUrl, retryOnDisconnect: true);
        if (r.statusCode != 200) return null;
        _volumeRange = RenderingControl.volumeRangeIn(utf8.decode(r.bodyBytes, allowMalformed: true));
      }
    } on Object {
      return null;
    }
    _volumeRangeRead = true;
    return _volumeRange;
  }
}
