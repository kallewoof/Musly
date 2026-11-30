import 'artist_ref.dart';

class Song {
  final String id;
  final String title;
  final String? album;
  final String? albumId;
  final String? artist;
  final String? artistId;
  final int? track;
  final int? year;
  final String? genre;

  /// The file's comment tag, such as where the song came from.
  final String? comment;
  final String? coverArt;
  final int? duration;
  final int? bitRate;
  final String? suffix;
  final String? contentType;
  final int? size;
  final String? path;
  final bool? starred;
  final int? userRating;
  final bool isLocal;
  final double? replayGainTrackGain;
  final double? replayGainAlbumGain;
  final double? replayGainTrackPeak;
  final double? replayGainAlbumPeak;
  final List<ArtistRef>? artistParticipants;
  final DateTime? created;

  /// When the user last played it, on any device (the server's play date); null if never.
  final DateTime? played;
  final bool? hasDolbyAtmos;

  /// The user's listens as the server counts them, across all their devices: plays, and with the
  /// unimousePlaybackOutcomes extension how they ended (skipped early, or heard to 90% or later).
  final int? playCount;
  final int? skipCount;
  final int? completeCount;

  /// The names Navidrome gives songs without an artist or album tag. The songs share the name, not an artist
  /// or album, so the taste models must not pool them as one.
  static const unknownArtist = '[Unknown Artist]';
  static const unknownAlbum = '[Unknown Album]';

  /// [artist], or null for the placeholder of a song without one.
  String? get knownArtist => artist == unknownArtist ? null : artist;

  /// [albumId], or null when the album is the placeholder of a song without one.
  String? get knownAlbumId => album == unknownAlbum ? null : albumId;

  Song({
    required this.id,
    required this.title,
    this.album,
    this.albumId,
    this.artist,
    this.artistId,
    this.track,
    this.year,
    this.genre,
    this.comment,
    this.coverArt,
    this.duration,
    this.bitRate,
    this.suffix,
    this.contentType,
    this.size,
    this.path,
    this.starred,
    this.userRating,
    this.isLocal = false,
    this.replayGainTrackGain,
    this.replayGainAlbumGain,
    this.replayGainTrackPeak,
    this.replayGainAlbumPeak,
    this.artistParticipants,
    this.created,
    this.played,
    this.hasDolbyAtmos,
    this.playCount,
    this.skipCount,
    this.completeCount,
  });

  factory Song.fromJson(Map<String, dynamic> json) {
    double? parseGain(dynamic val) {
      if (val == null) return null;
      if (val is num) return val.toDouble();
      if (val is String) {
        final cleaned = val
            .replaceAll('dB', '')
            .replaceAll('db', '')
            .replaceAll('%', '')
            .trim();
        return double.tryParse(cleaned);
      }
      return null;
    }

    final replayGain = json['replayGain'] as Map<String, dynamic>?;

    return Song(
      id: json['id']?.toString() ?? '',
      title: json['title'] ?? 'Unknown Title',
      album: json['album']?.toString(),
      albumId: json['albumId']?.toString(),
      artist: json['artist']?.toString(),
      artistId: json['artistId']?.toString(),
      track: json['track'] as int?,
      year: json['year'] as int?,
      genre: json['genre']?.toString(),
      comment: json['comment']?.toString(),
      coverArt: json['coverArt']?.toString(),
      duration: json['duration'] as int?,
      bitRate: json['bitRate'] as int?,
      suffix: json['suffix']?.toString(),
      contentType: json['contentType']?.toString(),
      size: json['size'] as int?,
      path: json['path']?.toString(),
      starred: json['starred'] != null,
      userRating: json['userRating'] as int?,
      playCount: json['playCount'] as int?,
      skipCount: json['skipCount'] as int?,
      completeCount: json['completeCount'] as int?,
      isLocal: json['isLocal'] as bool? ?? false,
      replayGainTrackGain: parseGain(replayGain?['trackGain'] ??
          json['replayGainTrackGain'] ??
          json['trackGain'] ??
          json['rgTrackGain']),
      replayGainAlbumGain: parseGain(replayGain?['albumGain'] ??
          json['replayGainAlbumGain'] ??
          json['albumGain'] ??
          json['rgAlbumGain']),
      replayGainTrackPeak: parseGain(replayGain?['trackPeak'] ??
          json['replayGainTrackPeak'] ??
          json['trackPeak'] ??
          json['rgTrackPeak']),
      replayGainAlbumPeak: parseGain(replayGain?['albumPeak'] ??
          json['replayGainAlbumPeak'] ??
          json['albumPeak'] ??
          json['rgAlbumPeak']),
      artistParticipants: ArtistRef.parseList(json['artists']),
      created: json['created'] != null
          ? DateTime.tryParse(json['created'].toString())
          : null,
      played: json['played'] != null
          ? DateTime.tryParse(json['played'].toString())
          : null,
      hasDolbyAtmos: json['hasDolbyAtmos'] as bool?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'title': title,
      'album': album,
      'albumId': albumId,
      'artist': artist,
      'artistId': artistId,
      'track': track,
      'year': year,
      'genre': genre,
      if (comment != null) 'comment': comment,
      'coverArt': coverArt,
      'duration': duration,
      'bitRate': bitRate,
      'suffix': suffix,
      'contentType': contentType,
      'size': size,
      'path': path,
      'isLocal': isLocal,
      'replayGain': {
        if (replayGainTrackGain != null) 'trackGain': replayGainTrackGain,
        if (replayGainAlbumGain != null) 'albumGain': replayGainAlbumGain,
        if (replayGainTrackPeak != null) 'trackPeak': replayGainTrackPeak,
        if (replayGainAlbumPeak != null) 'albumPeak': replayGainAlbumPeak,
      },
      if (artistParticipants != null)
        'artists':
            artistParticipants!.map((artist) => artist.toJson()).toList(),
      'created': created?.toIso8601String(),
      if (played != null) 'played': played!.toIso8601String(),
      if (hasDolbyAtmos != null) 'hasDolbyAtmos': hasDolbyAtmos,
      // fromJson reads the server's starred timestamp as presence, so any value reads back as starred.
      if (starred == true) 'starred': true,
      if (playCount != null) 'playCount': playCount,
      if (skipCount != null) 'skipCount': skipCount,
      if (completeCount != null) 'completeCount': completeCount,
    };
  }

  String get formattedDuration {
    if (duration == null) return '0:00';
    final minutes = duration! ~/ 60;
    final seconds = duration! % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  Song copyWith({
    String? id,
    String? title,
    String? album,
    String? albumId,
    String? artist,
    String? artistId,
    int? track,
    int? year,
    String? genre,
    String? comment,
    String? coverArt,
    int? duration,
    int? bitRate,
    String? suffix,
    String? contentType,
    int? size,
    String? path,
    bool? starred,
    int? userRating,
    bool? isLocal,
    double? replayGainTrackGain,
    double? replayGainAlbumGain,
    double? replayGainTrackPeak,
    double? replayGainAlbumPeak,
    List<ArtistRef>? artistParticipants,
    DateTime? created,
    DateTime? played,
    bool? hasDolbyAtmos,
    int? playCount,
    int? skipCount,
    int? completeCount,
  }) {
    return Song(
      id: id ?? this.id,
      title: title ?? this.title,
      album: album ?? this.album,
      albumId: albumId ?? this.albumId,
      artist: artist ?? this.artist,
      artistId: artistId ?? this.artistId,
      track: track ?? this.track,
      year: year ?? this.year,
      genre: genre ?? this.genre,
      comment: comment ?? this.comment,
      coverArt: coverArt ?? this.coverArt,
      duration: duration ?? this.duration,
      bitRate: bitRate ?? this.bitRate,
      suffix: suffix ?? this.suffix,
      contentType: contentType ?? this.contentType,
      size: size ?? this.size,
      path: path ?? this.path,
      starred: starred ?? this.starred,
      userRating: userRating ?? this.userRating,
      isLocal: isLocal ?? this.isLocal,
      replayGainTrackGain: replayGainTrackGain ?? this.replayGainTrackGain,
      replayGainAlbumGain: replayGainAlbumGain ?? this.replayGainAlbumGain,
      replayGainTrackPeak: replayGainTrackPeak ?? this.replayGainTrackPeak,
      replayGainAlbumPeak: replayGainAlbumPeak ?? this.replayGainAlbumPeak,
      artistParticipants: artistParticipants ?? this.artistParticipants,
      created: created ?? this.created,
      played: played ?? this.played,
      hasDolbyAtmos: hasDolbyAtmos ?? this.hasDolbyAtmos,
      playCount: playCount ?? this.playCount,
      skipCount: skipCount ?? this.skipCount,
      completeCount: completeCount ?? this.completeCount,
    );
  }
}
