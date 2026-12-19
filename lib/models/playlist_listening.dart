/// The user's record of one song played from an isolated playlist, as the server keeps it.
class PlaylistListening {
  const PlaylistListening(
      {required this.songId,
      this.plays = 0,
      this.completes = 0,
      this.skips = 0,
      this.lastHeard,
      this.liked = false});

  final String songId;
  final int plays;
  final int completes;
  final int skips;
  final DateTime? lastHeard;

  /// Liked within the playlist, which is not a star.
  final bool liked;

  factory PlaylistListening.fromJson(Map<String, dynamic> json) =>
      PlaylistListening(
        songId: json['id'] as String,
        plays: json['plays'] as int? ?? 0,
        completes: json['completes'] as int? ?? 0,
        skips: json['skips'] as int? ?? 0,
        lastHeard: json['lastHeard'] == null
            ? null
            : DateTime.parse(json['lastHeard'] as String),
        liked: json['liked'] == true,
      );

  PlaylistListening withLiked(bool liked) => PlaylistListening(
      songId: songId,
      plays: plays,
      completes: completes,
      skips: skips,
      lastHeard: lastHeard,
      liked: liked);
}
