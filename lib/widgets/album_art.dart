import 'dart:typed_data';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../core/artwork_service.dart';
import '../core/native_api.dart';
import '../models/track.dart';

/// Album artwork: local embedded art first, then an online cover, then a
/// tasteful generated gradient placeholder.
class AlbumArt extends StatefulWidget {
  final Track? track;
  final String albumId;
  final String album;
  final String artist;
  final double size;
  final double radius;
  final BoxFit fit;

  const AlbumArt({
    super.key,
    this.track,
    this.albumId = '',
    this.album = '',
    this.artist = '',
    required this.size,
    this.radius = 8,
    this.fit = BoxFit.cover,
  });

  @override
  State<AlbumArt> createState() => _AlbumArtState();
}

class _AlbumArtState extends State<AlbumArt> {
  Uint8List? _local;
  String? _remote;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant AlbumArt old) {
    super.didUpdateWidget(old);
    // Callers may identify the artwork only through [track], so compare the
    // *resolved* album identity rather than the raw optional fields.
    if (_albumIdOf(old) != _albumId ||
        _albumOf(old) != _album ||
        _artistOf(old) != _artist ||
        (old.track?.coverUrl ?? '') != (widget.track?.coverUrl ?? '')) {
      setState(() {
        _local = null;
        _remote = null;
      });
      _load();
    }
  }

  static String _albumIdOf(AlbumArt w) =>
      w.albumId.isNotEmpty ? w.albumId : (w.track?.albumId ?? '');
  static String _albumOf(AlbumArt w) =>
      w.album.isNotEmpty ? w.album : (w.track?.album ?? '');
  static String _artistOf(AlbumArt w) =>
      w.artist.isNotEmpty ? w.artist : (w.track?.artist ?? '');

  String get _albumId => _albumIdOf(widget);
  String get _album => _albumOf(widget);
  String get _artist => _artistOf(widget);

  int _loadToken = 0;

  Future<void> _load() async {
    // Skip stale responses: switching tracks quickly used to let an older,
    // slower lookup overwrite the newer artwork.
    final token = ++_loadToken;
    final albumId = _albumId;
    final album = _album;
    final artist = _artist;

    final cloudCover = widget.track?.coverUrl ?? '';
    if (cloudCover.isNotEmpty) {
      if (!mounted || token != _loadToken) return;
      setState(() => _remote = cloudCover);
      return;
    }
    Uint8List? local;
    if (albumId.isNotEmpty) {
      local = await NativeApi.albumArt(albumId);
    }
    if (!mounted || token != _loadToken) return;
    if (local != null) {
      setState(() => _local = local);
      return;
    }
    final url = await ArtworkService.resolveUrl(album, artist);
    if (!mounted || token != _loadToken) return;
    setState(() => _remote = url);
  }

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(widget.radius);
    Widget child;
    if (_local != null) {
      child = Image.memory(
        _local!,
        width: widget.size,
        height: widget.size,
        fit: widget.fit,
        gaplessPlayback: true,
      );
    } else if (_remote != null && _remote!.isNotEmpty) {
      child = CachedNetworkImage(
        imageUrl: _remote!,
        width: widget.size,
        height: widget.size,
        fit: widget.fit,
        fadeInDuration: const Duration(milliseconds: 200),
        errorWidget: (_, __, ___) => _placeholder(),
        placeholder: (_, __) => _placeholder(),
      );
    } else {
      child = _placeholder();
    }
    return ClipRRect(
      borderRadius: radius,
      child: SizedBox(width: widget.size, height: widget.size, child: child),
    );
  }

  Widget _placeholder() {
    final seed = (_album.isNotEmpty ? _album : _artist).hashCode;
    final h1 = (seed % 360).abs().toDouble();
    final h2 = ((seed ~/ 7) % 360).abs().toDouble();
    return Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            HSLColor.fromAHSL(1, h1, 0.45, 0.42).toColor(),
            HSLColor.fromAHSL(1, h2, 0.5, 0.20).toColor(),
          ],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.music_note_rounded,
          size: widget.size * 0.34,
          color: Colors.white.withValues(alpha: 0.55),
        ),
      ),
    );
  }
}
