import 'dart:math';

import 'package:flutter/foundation.dart';

import '../models/pick_reason.dart';
import '../models/song.dart';

/// How a user's listens to a song ended: heard through, or skipped early.
typedef ListenOutcomes = ({int completes, int skips});

/// What the listens say about one song: a Beta distribution over its chance of a good listen.
class SongBelief {
  const SongBelief(
      {required this.alpha,
      required this.beta,
      required this.outcomes,
      required this.artistMean,
      required this.libraryMean,
      this.newBoost = 0});

  final double alpha;
  final double beta;
  final ListenOutcomes outcomes;

  /// The artist's record from their other songs, smoothed toward [libraryMean]; null when the song has no artist,
  /// or the artist no other listens.
  final double? artistMean;

  /// The record of the user's other songs: where a song without an artist record starts.
  final double libraryMean;

  /// The completions the song counts as for being newly added and unheard (SmartShuffle.newSongBoost).
  final double newBoost;

  /// The distribution's mean: how much the user is believed to like the song, from 0 to 1, with 0.5 neutral.
  double get typical => alpha / (alpha + beta);
}

/// Picks songs for Smart Shuffle: an endless queue of what the user is likely to enjoy, mixed with music they
/// have not heard yet, by Thompson sampling.
///
/// Each song's chance of a good listen is a Beta distribution over its completions (a star counts as
/// [starWeight] of them) and skips. A song with little history starts from its artist's record, worth
/// [priorStrength] listens, so its distribution is wide: it sometimes draws high enough to be played, less
/// often as listens narrow it. Every refill draws afresh, so the queue follows what the counts have learnt.
class SmartShuffle {
  SmartShuffle({Random? random}) : _random = random ?? Random();

  final Random _random;

  /// How many listens an artist's record counts as, for a song of theirs.
  static const double priorStrength = 2.0;

  /// How many completions a star counts as.
  static const double starWeight = 3.0;

  /// An artist's songs are at least this many picks apart, when the library allows it.
  static const int artistGap = 3;

  /// The slider's middle, where songs are ranked by their draw alone.
  static const double neutralTaste = 0.5;

  /// How many completions a song added since the library's first import counts as while unheard, when just
  /// added: between a completion and a star.
  static const double newSongWeight = 1.5;

  /// How fast that fades: by half over this long.
  static const Duration newSongHalfLife = Duration(days: 30);

  /// How long after the library's earliest addition a song still belongs to its first import.
  static const Duration firstImport = Duration(days: 1);

  /// The completions [song] counts as for being new: [newSongWeight] when just added, halving every
  /// [newSongHalfLife]; none once it has been heard ([listens]), or when it came with the library's first
  /// import, which began at [libraryStart] (the earliest addition): those are as old as the library itself.
  static double newSongBoost(Song song,
      {required int listens, required DateTime now, required DateTime? libraryStart}) {
    final added = song.created;
    if (listens > 0 || added == null || libraryStart == null) return 0;
    if (added.difference(libraryStart) < firstImport) return 0;
    final days = max(0, now.difference(added).inMinutes) / Duration.minutesPerDay;
    return newSongWeight * pow(0.5, days / newSongHalfLife.inDays);
  }

  /// The earliest addition among [songs]: when the library's first import began.
  static DateTime? libraryStartOf(Iterable<Song> songs) {
    DateTime? start;
    for (final s in songs) {
      final added = s.created;
      if (added != null && (start == null || added.isBefore(start))) start = added;
    }
    return start;
  }

  /// How a song is ranked with the slider at [taste]. Left of the middle, songs heard least gain up to
  /// three times their [novelty], so at the far left a song never heard (novelty 1) outranks any heard one
  /// (at most 0.25), whatever their draws; right of it, the draw gives way to [typical], so at the far right songs play in order of
  /// how much the user likes them.
  static double rank(
      {required double draw,
      required double typical,
      required double novelty,
      required double taste}) {
    if (taste <= neutralTaste) return draw + (1 - 2 * taste) * 3 * novelty;
    final toward = 2 * taste - 1;
    return (1 - toward) * draw + toward * typical;
  }

  /// 1 for a song never heard, and at most 0.25 for one heard, less the more it was heard.
  static double novelty(int listens) => listens == 0 ? 1 : 0.5 / (1 + listens);

  /// Up to [count] songs from [candidates], never one in [exclude]. [recentArtists] are the artists just
  /// queued, newest last, so the gap holds across refills. Each pick's [ShufflePick] goes into [reasons].
  /// Each of [songs]' belief, by id. An artist's record comes from their songs among [songs].
  /// A newly added song unheard yet gets [newSongBoost] on its own record only: it says nothing yet about its
  /// artist or the library. [libraryStart] defaults to the earliest addition among [songs].
  static Map<String, SongBelief> beliefs(
      List<Song> songs, ListenOutcomes Function(Song) outcomes,
      {DateTime? now, DateTime? libraryStart}) {
    final at = now ?? DateTime.now();
    final start = libraryStart ?? libraryStartOf(songs);
    final counts = <String, ListenOutcomes>{};
    final evidence = <String, ({double good, double bad})>{};
    final byArtist = <String, ({double good, double bad})>{};
    var libraryGood = 0.0, libraryBad = 0.0;
    for (final song in songs) {
      final o = outcomes(song);
      counts[song.id] = o;
      final e = (
        good: o.completes + (song.starred == true ? starWeight : 0.0),
        bad: o.skips.toDouble()
      );
      evidence[song.id] = e;
      libraryGood += e.good;
      libraryBad += e.bad;
      final artist = song.knownArtist;
      if (artist != null) {
        final a = byArtist[artist] ?? (good: 0.0, bad: 0.0);
        byArtist[artist] = (good: a.good + e.good, bad: a.bad + e.bad);
      }
    }
    return {
      for (final song in songs)
        song.id: () {
          final e = evidence[song.id]!;
          // The records without this song. Most of a library is liked, so a song with nothing to go on starts
          // from the library's record rather than from even odds.
          final otherGood = libraryGood - e.good, otherBad = libraryBad - e.bad;
          final library = (otherGood + 1) / (otherGood + otherBad + 2);
          final a =
              song.knownArtist == null ? null : byArtist[song.knownArtist];
          final artistGood = (a?.good ?? 0) - e.good;
          final artistBad = (a?.bad ?? 0) - e.bad;
          // Smoothed toward the library, so an artist with one listen is not certain.
          final artist = a == null || artistGood + artistBad == 0
              ? null
              : (artistGood + priorStrength * library) /
                  (artistGood + artistBad + priorStrength);
          final mean = artist ?? library;
          final o = counts[song.id]!;
          final boost = newSongBoost(song,
              listens: max(song.playCount ?? 0, o.completes + o.skips),
              now: at,
              libraryStart: start);
          return SongBelief(
            alpha: e.good + boost + priorStrength * mean,
            beta: e.bad + priorStrength * (1 - mean),
            outcomes: o,
            artistMean: artist,
            libraryMean: library,
            newBoost: boost,
          );
        }(),
    };
  }

  List<Song> pick(
    List<Song> candidates,
    int count, {
    required Set<String> exclude,
    required ListenOutcomes Function(Song) outcomes,
    List<String?> recentArtists = const [],
    Map<String, PickReason>? reasons,
    double taste = neutralTaste,
    DateTime? now,
    DateTime? libraryStart,
  }) {
    final believed =
        beliefs(candidates, outcomes, now: now, libraryStart: libraryStart);
    final drawn = <(Song, ShufflePick)>[];
    for (final song in candidates) {
      if (exclude.contains(song.id)) continue;
      final b = believed[song.id]!;
      final o = b.outcomes;
      final draw = _beta(b.alpha, b.beta);
      final typical = b.typical;
      final listens = max(song.playCount ?? 0, o.completes + o.skips);
      drawn.add((
        song,
        ShufflePick(
          plays: song.playCount ?? 0,
          completes: o.completes,
          skips: o.skips,
          starred: song.starred == true,
          artistMean: b.artistMean,
          libraryMean: b.libraryMean,
          newBoost: b.newBoost,
          draw: draw,
          typical: typical,
          taste: taste,
          rank: rank(
              draw: draw,
              typical: typical,
              novelty: novelty(listens),
              taste: taste),
        )
      ));
    }
    // Ties (at the far right, songs no listen has told apart) go by the draw, so they still vary.
    drawn.sort((x, y) {
      final byRank = y.$2.rank.compareTo(x.$2.rank);
      return byRank != 0 ? byRank : y.$2.draw.compareTo(x.$2.draw);
    });

    final picked = <Song>[];
    final taken = <String>{};
    final lastArtists = List<String?>.of(recentArtists);
    bool spaced(Song s) =>
        s.knownArtist == null ||
        !lastArtists.reversed.take(artistGap).contains(s.knownArtist);
    for (final strict in [true, false]) {
      for (final (song, reason) in drawn) {
        if (picked.length >= count) return picked;
        if (taken.contains(song.id) || (strict && !spaced(song))) continue;
        picked.add(song);
        reasons?[song.id] = reason;
        taken.add(song.id);
        lastArtists.add(song.knownArtist);
      }
    }
    return picked;
  }

  @visibleForTesting
  double sampleBeta(double a, double b) => _beta(a, b);

  double _beta(double a, double b) {
    final x = _gamma(a);
    final y = _gamma(b);
    return x / (x + y);
  }

  /// Marsaglia and Tsang's method; a shape below 1 is boosted by 1 and scaled back.
  double _gamma(double shape) {
    if (shape < 1) {
      return _gamma(shape + 1) * pow(_random.nextDouble(), 1 / shape);
    }
    final d = shape - 1 / 3;
    final c = 1 / sqrt(9 * d);
    while (true) {
      double x, v;
      do {
        x = _normal();
        v = 1 + c * x;
      } while (v <= 0);
      v = v * v * v;
      final u = _random.nextDouble();
      if (u < 1 - 0.0331 * x * x * x * x) return d * v;
      if (log(u) < 0.5 * x * x + d * (1 - v + log(v))) return d * v;
    }
  }

  double _normal() {
    final u1 = 1 - _random.nextDouble();
    final u2 = _random.nextDouble();
    return sqrt(-2 * log(u1)) * cos(2 * pi * u2);
  }
}
