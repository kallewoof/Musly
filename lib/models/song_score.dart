/// How a song sounds, as the server's analysis measured it (OpenSubsonic extension unimouseSongScores).
class SongScore {
  const SongScore({
    required this.extremeMetal,
    required this.burst,
    required this.happy,
    required this.valence,
  });

  /// The likelihood, 0 to 1, of the song's strongest extreme-metal style (death, black, grind, thrash...).
  final double extremeMetal;

  /// The biggest sudden rise of loudness, in LU over the 10 s before it, that ends louder than the song's
  /// average.
  final double burst;

  /// The likelihood, 0 to 1, that the song sounds happy.
  final double happy;

  /// How positive the song sounds, 1 to 9.
  final double valence;

  /// What may play while driving: no extreme metal (harsh vocals) and no burst of 15 LU or more (a quiet
  /// passage that bursts out startles the driver). Thresholds agreed with the user from a 50-song trial.
  bool get carSafe => extremeMetal < 0.15 && burst < 15;

  /// The kids' mix: upbeat and positive, and no extreme metal.
  bool get forKids => happy >= 0.5 && valence >= 6 && extremeMetal < 0.1;

  factory SongScore.fromJson(Map<String, dynamic> json) => SongScore(
        extremeMetal: (json['extremeMetal'] as num).toDouble(),
        burst: (json['burst'] as num).toDouble(),
        happy: (json['happy'] as num).toDouble(),
        valence: (json['valence'] as num).toDouble(),
      );

  Map<String, Object> toJson() => {
        'extremeMetal': extremeMetal,
        'burst': burst,
        'happy': happy,
        'valence': valence,
      };
}
