import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import 'didl.dart';
import 'home_proxy.dart';
import 'services.dart';
import 'soap.dart';
import 'xml_util.dart';

/// A queued track with the resource chosen for the current output.
class QueueEntry {
  final DidlItem item;
  final DidlResource resource;
  final Uri? _copiedFrom;

  /// A cached file has no server URL of its own. [copiedFrom] identifies
  /// the source selected for it when routing its cover.
  const QueueEntry(this.item, this.resource, {this._copiedFrom});

  /// Metadata reported for this occurrence of the same URL. Keep server
  /// fields the renderer omitted, including credits and reference IDs.
  QueueEntry withRendererMetadata(String metadata) {
    if (metadata.trim().isEmpty || metadata == didl) return this;
    try {
      final doc = XmlDocument.parse(metadata);
      final live = doc.rootElement.child('item');
      if (live == null) return this;
      final original = XmlDocument.parse(item.rawXml).rootElement;
      for (final attr in original.attributes) {
        if ((live.getAttribute(attr.name.qualified) ?? '').isEmpty) {
          live.setAttribute(attr.name.qualified, attr.value);
        }
      }
      // WiiM replaces played tracks' covers with its own HTTPS cache URLs.
      // Keep the server's artwork, including alternate sizes, for the same item.
      final sameId = (live.getAttribute('id') ?? '') == item.id;
      final sameItem = sameId && (live.getAttribute('refID') ?? '') == (item.refId ?? '');
      final keepArtwork = sameItem && item.albumArt != null;
      live.children.removeWhere((e) => e is XmlElement &&
          (e.innerText.trim().isEmpty || (keepArtwork && e.name.local == 'albumArtURI')));
      (String, String?) key(XmlElement e) =>
          (e.name.local, e.name.local == 'res' ? e.innerText.trim() : e.attr('role'));
      final fields = live.childElements.map(key).toSet();
      for (final field in original.childElements) {
        if (!sameItem && field.name.local == 'albumArtURI') continue;
        if (!fields.contains(key(field))) live.children.add(field.copy());
      }
      final server = sameId ? item.serverUdn : null;
      final updated = parseDidlLite(doc.toXmlString(), serverUdn: server).whereType<DidlItem>().firstOrNull;
      return updated == null ? this : QueueEntry(updated, resource, copiedFrom: _copiedFrom);
    } on XmlException {
      return this;
    }
  }

  /// The metadata to send the renderer along with [resource]'s URL.
  ///
  /// Normally the server's own metadata, verbatim. For a track from a
  /// paired home its `<res>` names a loopback URL the renderer can't fetch,
  /// whether the track is relayed through this phone or sent at home by
  /// its server's own address, and players that trust the metadata over
  /// the URI they were handed would fail. Artwork from the same home also
  /// needs a URL the renderer can fetch.
  String get didl => item.toDidlLite(resource: _replacesRes ? resource : null, artwork: _rendererArtwork);

  /// Only the cover URLs issued alongside a track on the phone's relay.
  Iterable<Uri> get relayedArtwork =>
      HomeProxy.isRelayUrl(resource.uri) ? _rendererArtwork.values.nonNulls : const [];

  Map<Uri, Uri?> get _rendererArtwork {
    if (HomeProxy.isHomeUrl(resource.uri) || item.albumArt == null) return const {};
    final originals = HomeProxy.isRelayedCopy(resource.uri) ? [?_copiedFrom] : item.resources.map((r) => r.uri);
    return {
      for (final art in [item.albumArt!, ...item.additionalAlbumArt])
        if (HomeProxy.isHomeUrl(art))
          art: originals.map((uri) => HomeProxy.rendererArtwork(uri, resource.uri, art)).nonNulls.firstOrNull,
    };
  }

  bool get _replacesRes =>
      HomeProxy.isRelayUrl(resource.uri) ||
      (!HomeProxy.isHomeUrl(resource.uri) && item.resources.any((r) => HomeProxy.isHomeUrl(r.uri)));
}

/// A failed transport, distinct from a renderer answering with a SOAP fault.
bool isRendererConnectionError(Object error) =>
    error is IOException || error is http.ClientException || error is TimeoutException ||
    (error is UpnpActionException && error.code == null &&
        (error.httpStatus == null || error.httpStatus == 408 || error.httpStatus == 504));

class RendererStatus {
  final TransportState state;
  final int index;
  final Duration position;
  final Duration? duration;

  /// The renderer is playing something this session didn't queue, because
  /// another control point took over.
  final bool detached;

  /// The current renderer stopped answering its status polls.
  final bool connectionLost;

  /// Volume sampled together with a confirmed playing occurrence.
  final int? playingVolume;

  const RendererStatus({
    required this.state,
    required this.index,
    required this.position,
    required this.duration,
    this.detached = false,
    this.connectionLost = false,
    this.playingVolume,
  });

  static const idle = RendererStatus(
      state: TransportState.noMediaPresent,
      index: -1,
      position: Duration.zero,
      duration: null);
}

/// What happens when a track ends: stop after the last one, go round the
/// queue again, or play the same track again.
enum QueueRepeat { off, all, one }

/// Plays a queue of tracks on a network renderer.
///
/// Implementations differ in who holds the queue. When the renderer holds it
/// (OpenHome, vendor playlist services) playback continues with the phone
/// asleep or gone; when the phone holds it (plain AVTransport) the phone
/// must stay awake to start each track after the next one.
abstract interface class RendererQueue {
  Stream<RendererStatus> get status;
  RendererStatus get current;
  List<QueueEntry> get queue;
  int get index;

  /// Whether the renderer itself holds the queue.
  bool get heldByRenderer;

  Future<void> playQueue(List<QueueEntry> entries, {int startIndex = 0});

  /// Follows whatever the renderer is already doing, without interrupting
  /// it: after an app restart, or when another app started playback.
  /// [saved] is the app's last saved queue for this renderer, which is used
  /// where it matches the renderer (it has fuller metadata). Returns false
  /// when there is nothing to follow. Only continue supplying tracks if
  /// the active session matches the saved queue.
  Future<bool> attach(List<QueueEntry> saved);

  /// Inserts [entries] so the first lands at queue position [at]
  /// (`queue.length` appends).
  Future<void> insert(int at, List<QueueEntry> entries);

  /// Removes the entry at [at]. Removing the current track moves on to the
  /// one after it.
  Future<void> removeAt(int at);

  /// Moves an entry other than the current track.
  Future<void> move(int from, int to);

  /// Puts the queue in a new order: [entries] holds the same entries as
  /// [queue], with the current track at [index]. That track plays on
  /// undisturbed. Shuffling is done this way, by the app, so that what it
  /// shows is what plays, whatever the renderer can do by itself.
  Future<void> reorder(List<QueueEntry> entries, int index);

  /// What to do when a track ends. With [QueueRepeat.one] the track plays
  /// again; skipping still moves on.
  Future<void> setRepeat(QueueRepeat mode);
  Future<void> skipTo(int index);
  Future<void> next();
  Future<void> previous();
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> dispose();
}

extension RendererStatusCopy on RendererStatus {
  RendererStatus copyWith({TransportState? state, int? index, Duration? position, bool? detached, bool? connectionLost}) =>
      RendererStatus(
        state: state ?? this.state,
        index: index ?? this.index,
        position: position ?? this.position,
        duration: duration,
        detached: detached ?? this.detached,
        connectionLost: connectionLost ?? this.connectionLost,
      );
}
