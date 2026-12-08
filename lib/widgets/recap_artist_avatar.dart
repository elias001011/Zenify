import 'dart:async';
import 'dart:collection';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/services/artist_service.dart';
import 'package:musify/services/playlists_manager.dart'
    show getLikedArtistItems;
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/artwork_provider.dart';
import 'package:musify/utilities/listening_stats_utils.dart';

/// Shows the artist's real avatar on demand without scroll listeners or song
/// cover flashing: reads the shared artist cache synchronously on frame 0,
/// queues uncached lookups with bounded concurrency (max 2 in flight, skipping
/// unmounted rows), and shows a loading indicator or default person icon.
class RecapArtistAvatar extends StatefulWidget {
  const RecapArtistAvatar({
    required this.artist,
    required this.size,
    this.isOffline,
    super.key,
  });

  final ListeningArtist artist;
  final double size;

  /// Optional offline state forwarded from a parent that already listens to
  /// [offlineMode], allowing the avatar to recover when returning online
  /// without adding per-avatar listeners.
  final bool? isOffline;

  @override
  State<RecapArtistAvatar> createState() => _RecapArtistAvatarState();
}

class _RecapArtistAvatarState extends State<RecapArtistAvatar> {
  static const _maxConcurrentFetches = 2;
  static var _inFlightFetches = 0;
  static final _pendingFetches = Queue<Future<void> Function()>();

  static void _enqueueFetch(Future<void> Function() task) {
    _pendingFetches.add(task);
    _pumpQueue();
  }

  static void _pumpQueue() {
    while (_inFlightFetches < _maxConcurrentFetches &&
        _pendingFetches.isNotEmpty) {
      final next = _pendingFetches.removeFirst();
      _inFlightFetches++;
      unawaited(
        next().whenComplete(() {
          _inFlightFetches--;
          _pumpQueue();
        }),
      );
    }
  }

  String? _image;
  bool _loading = false;
  int _generation = 0;
  late bool _lastOffline;

  bool get _effectiveOffline => widget.isOffline ?? offlineMode.value;

  @override
  void initState() {
    super.initState();
    _lastOffline = _effectiveOffline;
    if (widget.isOffline == null) {
      offlineMode.addListener(_onOfflineModeChanged);
    }
    _resolve();
  }

  void _onOfflineModeChanged() {
    if (!mounted) return;
    final offline = _effectiveOffline;
    if (offline == _lastOffline) return;
    _lastOffline = offline;
    setState(_resolve);
  }

  @override
  void didUpdateWidget(covariant RecapArtistAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isOffline == null && widget.isOffline != null) {
      offlineMode.removeListener(_onOfflineModeChanged);
    } else if (oldWidget.isOffline != null && widget.isOffline == null) {
      offlineMode.addListener(_onOfflineModeChanged);
    }
    final artistChanged =
        oldWidget.artist.id != widget.artist.id ||
        oldWidget.artist.name != widget.artist.name ||
        oldWidget.artist.topSong['ytid'] != widget.artist.topSong['ytid'];
    final offline = _effectiveOffline;
    final offlineChanged = offline != _lastOffline;
    _lastOffline = offline;
    if (artistChanged || (offlineChanged && (_image == null || offline))) {
      _resolve();
    }
  }

  @override
  void dispose() {
    if (widget.isOffline == null) {
      offlineMode.removeListener(_onOfflineModeChanged);
    }
    _generation++;
    super.dispose();
  }

  void _resolve() {
    final gen = ++_generation;
    final artist = widget.artist;
    final id = artist.id;
    final name = artist.name;
    final sourceSongId = artist.topSong['ytid']?.toString();

    final cached = getCachedArtistImageSync(
      name: name,
      artistId: id,
      sourceSongId: sourceSongId,
      likedArtists: getLikedArtistItems(),
    );
    if (cached != null) {
      _image = cached;
      _loading = false;
      return;
    }

    _image = null;
    if (_effectiveOffline) {
      _loading = false;
      return;
    }

    _loading = true;
    _enqueueFetch(() async {
      if (!mounted || gen != _generation) return;
      if (_effectiveOffline) {
        // The connection went away while this waited in line.
        setState(() => _loading = false);
        return;
      }
      // Re-check cache right before network: an earlier queued item for the
      // same artist may have just populated it.
      final lateCached = getCachedArtistImageSync(
        name: name,
        artistId: id,
        sourceSongId: sourceSongId,
        likedArtists: getLikedArtistItems(),
      );
      if (lateCached != null) {
        if (mounted && gen == _generation) {
          setState(() {
            _loading = false;
            _image = lateCached;
          });
        }
        return;
      }
      await _fetchProfile(
        gen: gen,
        id: id,
        name: name,
        sourceSongId: sourceSongId,
      );
    });
  }

  Future<void> _fetchProfile({
    required int gen,
    required String? id,
    required String name,
    required String? sourceSongId,
  }) async {
    try {
      final lookup = (id != null && id.isNotEmpty) ? id : name;
      final profile = await getArtistProfile(
        lookup,
        sourceSongId: sourceSongId,
        preferredName: name,
        preferredVerified: id != null && id.isNotEmpty,
      );
      if (!mounted || gen != _generation || _effectiveOffline) return;
      final image = profile?['image']?.toString();
      setState(() {
        _loading = false;
        _image = image != null && image.isNotEmpty ? image : null;
      });
    } catch (_) {
      if (mounted && gen == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  Widget _defaultIcon(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: colors.surfaceContainerHighest,
      ),
      child: Icon(
        FluentIcons.person_24_regular,
        size: widget.size * 0.5,
        color: colors.onSurfaceVariant,
      ),
    );
  }

  Widget _loadingCircle(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: colors.surfaceContainerHighest,
      ),
      alignment: Alignment.center,
      child: SizedBox.square(
        dimension: widget.size * 0.42,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: colors.onSurfaceVariant.withValues(alpha: 0.7),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image != null &&
        (!_effectiveOffline || !image.startsWith('http'))) {
      return ClipOval(
        child: Image(
          image: ArtworkProvider.thumbnail(image, widget.size, context),
          width: widget.size,
          height: widget.size,
          fit: BoxFit.cover,
          loadingBuilder: (context, child, progress) =>
              progress == null ? child : _loadingCircle(context),
          errorBuilder: (_, _, _) => _defaultIcon(context),
        ),
      );
    }
    if (_loading) return _loadingCircle(context);
    return _defaultIcon(context);
  }
}
