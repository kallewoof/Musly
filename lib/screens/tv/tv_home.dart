import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_localizations.dart';
import '../../models/models.dart';
import '../../providers/library_provider.dart';
import '../../providers/player_provider.dart';

/// Musly on a TV: lists only, moved through one row at a time with the remote's arrows and opened with its
/// centre button; Back goes up a level. No artwork in the lists, so an older TV keeps up.
class TvHome extends StatelessWidget {
  const TvHome({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final current = context.select<PlayerProvider, Song?>((p) => p.currentSong);
    return TvListPage(
      title: 'Musly',
      rows: [
        if (current != null)
          TvRow(
            key: const ValueKey('tv-now-playing'),
            label: '${l10n.nowPlaying}: ${current.title}',
            detail: current.artist,
            onSelect: () => openTvNowPlaying(context),
          ),
        TvRow(
          label: l10n.playlists,
          onSelect: () => _open(context, const TvPlaylistsPage()),
        ),
        TvRow(
          label: l10n.artists,
          onSelect: () => _open(context, const TvArtistsPage()),
        ),
        TvRow(
          label: l10n.songs,
          onSelect: () => _open(context, const TvSongsPage()),
        ),
      ],
    );
  }
}

/// Opens [page] without a transition: animating a whole screen is slow on an older TV.
void _open(BuildContext context, Widget page) {
  Navigator.of(context).push(PageRouteBuilder(
    pageBuilder: (_, __, ___) => page,
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
  ));
}

void openTvNowPlaying(BuildContext context) =>
    _open(context, const TvNowPlayingPage());

/// Starts [start] and shows what plays.
Future<void> _playThen(BuildContext context, Future<void> Function() start) {
  openTvNowPlaying(context);
  return start();
}

/// All songs by title, Smart Shuffle first.
class TvSongsPage extends StatelessWidget {
  const TvSongsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final library = context.watch<LibraryProvider>();
    final player = context.read<PlayerProvider>();
    final songs = byTitle(library.cachedAllSongs);
    return TvListPage(
      title: l10n.songs,
      loading: songs.isEmpty && library.isLoading,
      rows: [
        TvRow(
          key: const ValueKey('tv-smart-shuffle'),
          label: l10n.smartShuffle,
          onSelect: () => _playThen(
              context, () => player.smartShuffle(wholeLibrary: true)),
        ),
        for (var i = 0; i < songs.length; i++)
          TvRow(
            label: songs[i].title,
            detail: songs[i].artist,
            onSelect: () => _playThen(context,
                () => player.playSong(songs[i], playlist: songs, startIndex: i)),
          ),
      ],
    );
  }
}

/// [songs] sorted by title, ignoring case.
@visibleForTesting
List<Song> byTitle(List<Song> songs) => [...songs]
  ..sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));

class TvArtistsPage extends StatelessWidget {
  const TvArtistsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final library = context.watch<LibraryProvider>();
    final artists = [...library.artists]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return TvListPage(
      title: l10n.artists,
      loading: artists.isEmpty && library.isLoading,
      rows: [
        for (final artist in artists)
          TvRow(
            label: artist.name,
            onSelect: () => _open(context, TvArtistPage(artist: artist)),
          ),
      ],
    );
  }
}

/// An artist's songs, from the library: a shuffle of them first.
class TvArtistPage extends StatelessWidget {
  const TvArtistPage({super.key, required this.artist});

  final Artist artist;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final player = context.read<PlayerProvider>();
    final songs = byTitle(songsBy(
        artist, context.watch<LibraryProvider>().cachedAllSongs));
    return TvListPage(
      title: artist.name,
      rows: [
        if (songs.isNotEmpty)
          TvRow(
            label: l10n.shuffle,
            onSelect: () => _playThen(context, () {
              final shuffled = [...songs]..shuffle();
              return player.playSong(shuffled.first,
                  playlist: shuffled, startIndex: 0);
            }),
          ),
        for (var i = 0; i < songs.length; i++)
          TvRow(
            label: songs[i].title,
            detail: songs[i].album,
            onSelect: () => _playThen(context,
                () => player.playSong(songs[i], playlist: songs, startIndex: i)),
          ),
      ],
    );
  }
}

/// [artist]'s songs among [songs]: credited to the artist by id, or by name where a song has no artist id.
@visibleForTesting
List<Song> songsBy(Artist artist, List<Song> songs) => [
      for (final s in songs)
        if (s.artistId == artist.id ||
            (s.artistId == null && s.artist == artist.name))
          s
    ];

class TvPlaylistsPage extends StatelessWidget {
  const TvPlaylistsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final library = context.watch<LibraryProvider>();
    final playlists = library.playlists;
    return TvListPage(
      title: l10n.playlists,
      loading: playlists.isEmpty && library.isLoading,
      rows: [
        for (final playlist in playlists)
          TvRow(
            label: playlist.name,
            onSelect: () =>
                _open(context, TvPlaylistPage(playlist: playlist)),
          ),
      ],
    );
  }
}

/// A playlist's songs, a shuffle of them first. Played as the playlist's, so an isolated one keeps its plays.
class TvPlaylistPage extends StatefulWidget {
  const TvPlaylistPage({super.key, required this.playlist});

  final Playlist playlist;

  @override
  State<TvPlaylistPage> createState() => _TvPlaylistPageState();
}

class _TvPlaylistPageState extends State<TvPlaylistPage> {
  List<Song>? _songs;

  @override
  void initState() {
    super.initState();
    context.read<LibraryProvider>().getPlaylist(widget.playlist.id).then(
        (p) {
      if (mounted) setState(() => _songs = p.songs ?? const []);
    }, onError: (Object e) {
      debugPrint('[TV] playlist ${widget.playlist.id} not loaded: $e');
      if (mounted) setState(() => _songs = const []);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final player = context.read<PlayerProvider>();
    final songs = _songs;
    final id = widget.playlist.id;
    return TvListPage(
      title: widget.playlist.name,
      loading: songs == null,
      rows: [
        if (songs != null && songs.isNotEmpty)
          TvRow(
            label: l10n.shuffle,
            onSelect: () => _playThen(context, () {
              final shuffled = [...songs]..shuffle();
              return player.playSong(shuffled.first,
                  playlist: shuffled, startIndex: 0, fromPlaylist: id);
            }),
          ),
        for (var i = 0; i < (songs?.length ?? 0); i++)
          TvRow(
            label: songs![i].title,
            detail: songs[i].artist,
            onSelect: () => _playThen(
                context,
                () => player.playSong(songs[i],
                    playlist: songs, startIndex: i, fromPlaylist: id)),
          ),
      ],
    );
  }
}

/// What plays, and the controls as rows.
class TvNowPlayingPage extends StatelessWidget {
  const TvNowPlayingPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final player = context.watch<PlayerProvider>();
    final song = player.currentSong;
    final theme = Theme.of(context);
    return TvListPage(
      title: l10n.nowPlaying,
      header: song == null
          ? null
          : Padding(
              padding: const EdgeInsets.only(bottom: 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(song.title,
                      style: theme.textTheme.displaySmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 8),
                  Text(
                    [song.artist, song.album]
                        .whereType<String>()
                        .join(' · '),
                    style: theme.textTheme.titleLarge
                        ?.copyWith(color: Colors.white70),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
      rows: [
        TvRow(
          key: const ValueKey('tv-play-pause'),
          label: player.isPlaying ? l10n.pause : l10n.play,
          onSelect: player.togglePlayPause,
        ),
        TvRow(label: l10n.next, onSelect: player.skipNext),
        TvRow(label: l10n.previous, onSelect: player.skipPrevious),
        if (song != null)
          TvRow(
            label: player.currentLiked
                ? l10n.removeFromFavorites
                : l10n.addToFavorites,
            onSelect: player.toggleFavorite,
          ),
      ],
    );
  }
}

/// One row of a TV list: a large label, an optional detail beside it, and a bright highlight while the remote
/// is on it.
class TvRow {
  const TvRow(
      {this.key, required this.label, this.detail, required this.onSelect});

  final Key? key;
  final String label;
  final String? detail;
  final VoidCallback onSelect;
}

/// A TV screen: a title, an optional [header], and [rows], the first focused on opening.
class TvListPage extends StatelessWidget {
  const TvListPage(
      {super.key,
      required this.title,
      required this.rows,
      this.header,
      this.loading = false});

  final String title;
  final List<TvRow> rows;
  final Widget? header;
  final bool loading;

  /// Every row the same height, so a list of thousands scrolls without measuring them.
  static const rowHeight = 64.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.fromLTRB(96, 48, 96, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: theme.textTheme.headlineLarge),
            const SizedBox(height: 24),
            if (header case final header?) header,
            if (loading)
              Text(AppLocalizations.of(context)!.loading,
                  style: theme.textTheme.titleLarge)
            else
              Expanded(
                child: ListView.builder(
                  itemExtent: rowHeight,
                  itemCount: rows.length,
                  itemBuilder: (context, i) =>
                      _TvRowTile(row: rows[i], autofocus: i == 0),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _TvRowTile extends StatefulWidget {
  const _TvRowTile({required this.row, required this.autofocus});

  final TvRow row;
  final bool autofocus;

  @override
  State<_TvRowTile> createState() => _TvRowTileState();
}

class _TvRowTileState extends State<_TvRowTile> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final row = widget.row;
    return InkWell(
      key: row.key,
      autofocus: widget.autofocus,
      onTap: row.onSelect,
      onFocusChange: (f) => setState(() => _focused = f),
      focusColor: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        alignment: Alignment.centerLeft,
        decoration: BoxDecoration(
          color: _focused ? theme.colorScheme.primary : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Flexible(
              child: Text(row.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleLarge?.copyWith(
                      color: _focused ? Colors.white : null,
                      fontWeight: _focused ? FontWeight.w600 : null)),
            ),
            if (row.detail case final detail?) ...[
              const SizedBox(width: 24),
              Expanded(
                child: Text(detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                        color: _focused ? Colors.white : Colors.white54)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
