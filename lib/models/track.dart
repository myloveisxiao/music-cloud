class Track {
  final String id;
  final String uri;
  final String title;
  final String artist;
  final String album;
  final String albumId;
  final String albumArtist;
  final int duration;
  final int trackNo;
  final int discNo;
  final int year;
  final String genre;
  final String folder;
  final String fileName;
  final int size;
  final int dateAdded;
  final int sampleRate;
  final int bitDepth;
  final int bitrate;
  final int channels;
  final String codec;
  /// Remote artwork URL for cloud tracks.
  final String coverUrl;
  /// 'netease' for cloud tracks.
  final String source;

  const Track({
    required this.id,
    required this.uri,
    required this.title,
    required this.artist,
    required this.album,
    this.albumId = '',
    this.albumArtist = '',
    this.duration = 0,
    this.trackNo = 0,
    this.discNo = 0,
    this.year = 0,
    this.genre = '',
    this.folder = '',
    this.fileName = '',
    this.size = 0,
    this.dateAdded = 0,
    this.sampleRate = 0,
    this.bitDepth = 0,
    this.bitrate = 0,
    this.channels = 0,
    this.codec = '',
    this.coverUrl = '',
    this.source = '',
  });

  factory Track.fromMap(Map<dynamic, dynamic> m) => Track(
        id: (m['id'] ?? m['uri'] ?? '').toString(),
        uri: (m['uri'] ?? '').toString(),
        title: (m['title'] ?? '未知歌曲').toString(),
        artist: (m['artist'] ?? '未知艺术家').toString(),
        album: (m['album'] ?? '未知专辑').toString(),
        albumId: (m['albumId'] ?? '').toString(),
        albumArtist: (m['albumArtist'] ?? m['artist'] ?? '').toString(),
        duration: (m['duration'] as num?)?.toInt() ?? 0,
        trackNo: (m['trackNo'] as num?)?.toInt() ?? 0,
        discNo: (m['discNo'] as num?)?.toInt() ?? 0,
        year: (m['year'] as num?)?.toInt() ?? 0,
        genre: (m['genre'] ?? '').toString(),
        folder: (m['folder'] ?? '').toString(),
        fileName: (m['fileName'] ?? '').toString(),
        size: (m['size'] as num?)?.toInt() ?? 0,
        dateAdded: (m['dateAdded'] as num?)?.toInt() ?? 0,
        sampleRate: (m['sampleRate'] as num?)?.toInt() ?? 0,
        bitDepth: (m['bitDepth'] as num?)?.toInt() ?? 0,
        bitrate: (m['bitrate'] as num?)?.toInt() ?? 0,
        channels: (m['channels'] as num?)?.toInt() ?? 0,
        codec: (m['codec'] ?? '').toString(),
        coverUrl: (m['coverUrl'] ?? '').toString(),
        source: (m['source'] ?? '').toString(),
      );

  /// Copy with artwork/metadata restored from a Dart-side Track after a native
  /// round-trip (the native Track model has no coverUrl/source fields).
  Track withArtworkFrom(Track other) => Track(
        id: id,
        uri: uri,
        title: title,
        artist: artist,
        album: album,
        albumId: albumId,
        albumArtist: albumArtist,
        duration: duration,
        trackNo: trackNo,
        discNo: discNo,
        year: year,
        genre: genre,
        folder: folder,
        fileName: fileName,
        size: size,
        dateAdded: dateAdded,
        sampleRate: sampleRate,
        bitDepth: bitDepth,
        bitrate: bitrate,
        channels: channels,
        codec: codec,
        coverUrl: coverUrl.isNotEmpty ? coverUrl : other.coverUrl,
        source: source.isNotEmpty ? source : other.source,
      );

  /// Copy with only the playable uri replaced (expired cloud link / on-demand
  /// resolution). Keeps every other field, especially coverUrl/source.
  Track withUri(String newUri) => Track(
        id: id,
        uri: newUri,
        title: title,
        artist: artist,
        album: album,
        albumId: albumId,
        albumArtist: albumArtist,
        duration: duration,
        trackNo: trackNo,
        discNo: discNo,
        year: year,
        genre: genre,
        folder: folder,
        fileName: fileName,
        size: size,
        dateAdded: dateAdded,
        sampleRate: sampleRate,
        bitDepth: bitDepth,
        bitrate: bitrate,
        channels: channels,
        codec: codec,
        coverUrl: coverUrl,
        source: source,
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'uri': uri,
        'title': title,
        'artist': artist,
        'album': album,
        'albumId': albumId,
        'albumArtist': albumArtist,
        'duration': duration,
        'trackNo': trackNo,
        'discNo': discNo,
        'year': year,
        'genre': genre,
        'folder': folder,
        'fileName': fileName,
        'size': size,
        'dateAdded': dateAdded,
        'sampleRate': sampleRate,
        'bitDepth': bitDepth,
        'bitrate': bitrate,
        'channels': channels,
        'codec': codec,
        'coverUrl': coverUrl,
        'source': source,
      };

  String get key => id.isNotEmpty ? id : uri;

  /// e.g. "FLAC Hi-Res 96kHz/24bit"
  String get qualityLabel {
    if (sampleRate <= 0) return codec.isEmpty ? '' : codec;
    final khz = (sampleRate / 1000).toStringAsFixed(sampleRate % 1000 == 0 ? 0 : 1);
    final bits = bitDepth > 0 ? '/${bitDepth}bit' : '';
    final hiRes = (sampleRate > 48000 || bitDepth > 16) ? ' Hi-Res' : '';
    final lossless = const ['FLAC', 'ALAC', 'WAV', 'AIFF', 'DSD', 'APE'].contains(codec);
    final tag = lossless ? '无损' : '有损';
    return '$codec $tag ${khz}kHz$bits$hiRes';
  }

  String get durationText {
    final d = Duration(milliseconds: duration);
    final m = d.inMinutes;
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String get folderName {
    if (folder.isEmpty) return '未知文件夹';
    final parts = folder.split('/');
    return parts.isEmpty ? folder : parts.last;
  }

  @override
  bool operator ==(Object other) => other is Track && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

class AlbumGroup {
  final String name;
  final String artist;
  final List<Track> tracks;
  const AlbumGroup({required this.name, required this.artist, required this.tracks});
  String get key => '$name|$artist';
  int get duration => tracks.fold(0, (a, t) => a + t.duration);
  String? get artUri => tracks.first.albumId.isEmpty ? null : tracks.first.albumId;
}
