using MusicoWindows.Core;
using MusicoWindows.Models;

namespace MusicoWindows.Stores;

/// <summary>
/// Manages playlists and favourites state guarded under the shared <c>_libraryMutationLock</c>,
/// exposing copy-on-write snapshots for lock-free UI reads.
/// </summary>
internal sealed class PlaylistAndFavouritesStore
{
    private readonly object _libraryMutationLock;
    private readonly Action _schedulePlaylistsSave;
    private readonly Action<string> _notifyPropertyChanged;

    private volatile List<Playlist> _playlists = new();
    private volatile HashSet<string> _favourites = new(StringComparer.Ordinal);
    private List<string> _favouritesOrder = new();
    private TrackSortMode _favouritesSortMode = TrackSortMode.Custom;

    public PlaylistAndFavouritesStore(
        object libraryMutationLock,
        Action schedulePlaylistsSave,
        Action<string> notifyPropertyChanged)
    {
        _libraryMutationLock = libraryMutationLock;
        _schedulePlaylistsSave = schedulePlaylistsSave;
        _notifyPropertyChanged = notifyPropertyChanged;
    }

    public IReadOnlyList<Playlist> Playlists => _playlists;
    public IReadOnlySet<string> Favourites => _favourites;

    public void Load(LibraryPersistenceCoordinator.PlaylistFile? file)
    {
        lock (_libraryMutationLock)
        {
            _playlists = file?.Playlists is not null ? new List<Playlist>(file.Playlists) : new List<Playlist>();
            _favourites = file?.Favourites is not null
                ? new HashSet<string>(file.Favourites, StringComparer.Ordinal)
                : new HashSet<string>(StringComparer.Ordinal);
            _favouritesOrder = file?.FavouritesOrder is not null ? new List<string>(file.FavouritesOrder) : new List<string>();
            _favouritesSortMode = file?.FavouritesSortMode ?? TrackSortMode.Custom;
        }
    }

    public LibraryPersistenceCoordinator.PlaylistFile CreateSnapshot()
    {
        lock (_libraryMutationLock)
        {
            return new LibraryPersistenceCoordinator.PlaylistFile
            {
                Playlists = _playlists.Select(p => p with { TrackIds = new List<string>(p.TrackIds) }).ToList(),
                Favourites = new HashSet<string>(_favourites, StringComparer.Ordinal),
                FavouritesOrder = new List<string>(_favouritesOrder),
                FavouritesSortMode = _favouritesSortMode
            };
        }
    }

    public bool IsFavourite(string id) => _favourites.Contains(id);

    public TrackSortMode GetFavouritesSortMode()
    {
        lock (_libraryMutationLock)
        {
            return _favouritesSortMode;
        }
    }

    public IReadOnlyList<Track> GetFavouriteTracks(LibraryIndex index, PlayHistoryStore? history = null)
    {
        HashSet<string> favs;
        List<string> order;
        TrackSortMode mode;
        lock (_libraryMutationLock)
        {
            favs = _favourites;
            order = new List<string>(_favouritesOrder);
            mode = _favouritesSortMode;
        }

        var favTracks = new List<Track>(favs.Count);
        foreach (var t in index.Tracks)
        {
            if (favs.Contains(t.Id))
            {
                favTracks.Add(t);
            }
        }

        if (mode == TrackSortMode.Custom)
        {
            return order.Count > 0
                ? TrackSorter.ApplyCustomOrder(favTracks, order)
                : favTracks;
        }
        return TrackSorter.Sort(favTracks, mode, history);
    }

    public void SetFavouritesSortMode(TrackSortMode mode, LibraryIndex index, PlayHistoryStore? history = null)
    {
        lock (_libraryMutationLock)
        {
            _favouritesSortMode = mode;
            if (mode != TrackSortMode.Custom)
            {
                var favTracks = index.Tracks.Where(t => _favourites.Contains(t.Id));
                _favouritesOrder = TrackSorter.Sort(favTracks, mode, history)
                    .Select(t => t.Id)
                    .ToList();
            }
        }

        _notifyPropertyChanged(nameof(LibraryStore.Favourites));
        _schedulePlaylistsSave();
    }

    public void MoveFavouriteTrack(int from, int to, LibraryIndex index, PlayHistoryStore? history = null)
    {
        var current = GetFavouriteTracks(index, history).Select(t => t.Id).ToList();
        if (from < 0 || from >= current.Count || to < 0 || to >= current.Count || from == to)
        {
            return;
        }

        string moved = current[from];
        current.RemoveAt(from);
        current.Insert(to, moved);

        lock (_libraryMutationLock)
        {
            _favouritesOrder = current;
            _favouritesSortMode = TrackSortMode.Custom;
        }

        _notifyPropertyChanged(nameof(LibraryStore.Favourites));
        _schedulePlaylistsSave();
    }

    public void ToggleFavourite(string id)
    {
        lock (_libraryMutationLock)
        {
            var nextFavs = new HashSet<string>(_favourites, StringComparer.Ordinal);
            if (!nextFavs.Remove(id))
            {
                nextFavs.Add(id);
                if (!_favouritesOrder.Contains(id, StringComparer.Ordinal))
                {
                    _favouritesOrder.Add(id);
                }
            }
            else
            {
                _favouritesOrder.RemoveAll(x => x == id);
            }
            _favourites = nextFavs;
        }

        _notifyPropertyChanged(nameof(LibraryStore.Favourites));
        _schedulePlaylistsSave();
    }

    public IReadOnlyList<Track> GetPlaylistTracks(
        Guid playlistId,
        Func<IEnumerable<string>, IReadOnlyList<Track>> getTracks,
        PlayHistoryStore? history = null)
    {
        var pl = _playlists.FirstOrDefault(p => p.Id == playlistId);
        if (pl is null) return Array.Empty<Track>();
        var tracks = getTracks(pl.TrackIds);
        return pl.SortMode == TrackSortMode.Custom
            ? tracks
            : TrackSorter.Sort(tracks, pl.SortMode, history);
    }

    public void SetPlaylistSortMode(
        Guid playlistId,
        TrackSortMode mode,
        Func<IEnumerable<string>, IReadOnlyList<Track>> getTracks,
        Func<string, bool> isIndexedTrack,
        PlayHistoryStore? history = null)
    {
        UpdatePlaylist(playlistId, pl =>
        {
            if (mode == TrackSortMode.Custom)
            {
                return pl with { SortMode = TrackSortMode.Custom };
            }

            var resolved = TrackSorter.Sort(getTracks(pl.TrackIds), mode, history).Select(t => t.Id).ToList();
            var unresolved = pl.TrackIds.Where(id => !isIndexedTrack(id));
            resolved.AddRange(unresolved);
            return pl with { TrackIds = resolved, SortMode = mode };
        });
    }

    public Guid CreatePlaylist(string name)
    {
        var playlist = new Playlist(Guid.NewGuid(), name.Trim(), new List<string>());
        lock (_libraryMutationLock)
        {
            _playlists = [.. _playlists, playlist];
        }
        _notifyPropertyChanged(nameof(LibraryStore.Playlists));
        _schedulePlaylistsSave();
        return playlist.Id;
    }

    public void RenamePlaylist(Guid id, string name)
    {
        string trimmed = name.Trim();
        if (trimmed.Length == 0) return;
        UpdatePlaylist(id, pl => pl with { Name = trimmed });
    }

    public void DeletePlaylist(Guid id)
    {
        lock (_libraryMutationLock)
        {
            _playlists = _playlists.Where(p => p.Id != id).ToList();
        }
        _notifyPropertyChanged(nameof(LibraryStore.Playlists));
        _schedulePlaylistsSave();
    }

    public void AddToPlaylist(IEnumerable<string> ids, Guid playlistId)
    {
        var toAdd = ids.ToList();
        if (toAdd.Count == 0) return;
        UpdatePlaylist(playlistId, pl =>
        {
            var next = new List<string>(pl.TrackIds);
            next.AddRange(toAdd);
            return pl with { TrackIds = next };
        });
    }

    public void RemoveFromPlaylist(
        Guid playlistId,
        int index,
        Func<IEnumerable<string>, IReadOnlyList<Track>> getTracks,
        Func<string, bool> isIndexedTrack,
        PlayHistoryStore? history)
    {
        UpdatePlaylist(playlistId, pl =>
        {
            List<string> next = pl.SortMode == TrackSortMode.Custom
                ? new List<string>(pl.TrackIds)
                : TrackSorter.Sort(getTracks(pl.TrackIds), pl.SortMode, history)
                    .Select(t => t.Id)
                    .Concat(pl.TrackIds.Where(id => !isIndexedTrack(id)))
                    .ToList();
            if (index < 0 || index >= next.Count) return pl;
            next.RemoveAt(index);
            return pl with { TrackIds = next };
        });
    }

    public void RestorePlaylistTracks(Guid playlistId, IReadOnlyList<string> trackIds, TrackSortMode sortMode)
    {
        UpdatePlaylist(playlistId, pl => pl with
        {
            TrackIds = trackIds.ToList(),
            SortMode = sortMode
        });
    }

    public void MovePlaylistTrack(
        Guid playlistId,
        int from,
        int to,
        Func<IEnumerable<string>, IReadOnlyList<Track>> getTracks,
        PlayHistoryStore? history)
    {
        UpdatePlaylist(playlistId, pl =>
        {
            List<string> next = pl.SortMode == TrackSortMode.Custom
                ? new List<string>(pl.TrackIds)
                : TrackSorter.Sort(getTracks(pl.TrackIds), pl.SortMode, history).Select(t => t.Id).ToList();

            if (from < 0 || from >= next.Count || to < 0 || to >= next.Count || from == to)
                return pl;

            string item = next[from];
            next.RemoveAt(from);
            next.Insert(to, item);
            return pl with { TrackIds = next, SortMode = TrackSortMode.Custom };
        });
    }

    /// <summary>Caller MUST hold <c>_libraryMutationLock</c>.</summary>
    public (bool PlaylistsChanged, bool FavouritesChanged) MigrateTrackReferencesLocked(
        IReadOnlyDictionary<string, string> idMigrations)
    {
        bool playlistsChanged = false;
        var updatedPlaylists = new List<Playlist>(_playlists.Count);
        foreach (var pl in _playlists)
        {
            bool changed = false;
            var nextIds = new List<string>(pl.TrackIds.Count);
            foreach (string id in pl.TrackIds)
            {
                if (idMigrations.TryGetValue(id, out string? replacement))
                {
                    nextIds.Add(replacement);
                    changed = true;
                }
                else
                {
                    nextIds.Add(id);
                }
            }
            if (changed) playlistsChanged = true;
            updatedPlaylists.Add(changed ? pl with { TrackIds = nextIds } : pl);
        }
        if (playlistsChanged)
        {
            _playlists = updatedPlaylists;
        }

        bool favsChanged = false;
        var nextFavs = new HashSet<string>(_favourites, StringComparer.Ordinal);
        foreach (var kvp in idMigrations)
        {
            if (nextFavs.Remove(kvp.Key))
            {
                nextFavs.Add(kvp.Value);
                favsChanged = true;
            }
        }
        for (int i = 0; i < _favouritesOrder.Count; i++)
        {
            if (idMigrations.TryGetValue(_favouritesOrder[i], out string? replacement))
            {
                _favouritesOrder[i] = replacement;
                favsChanged = true;
            }
        }
        if (favsChanged)
        {
            _favourites = nextFavs;
        }

        return (playlistsChanged, favsChanged);
    }

    /// <summary>Caller MUST hold <c>_libraryMutationLock</c>.</summary>
    public void ForgetLocked(ISet<string> ids)
    {
        var updatedPlaylists = new List<Playlist>(_playlists.Count);
        foreach (var pl in _playlists)
        {
            var filtered = pl.TrackIds.Where(id => !ids.Contains(id)).ToList();
            updatedPlaylists.Add(pl with { TrackIds = filtered });
        }
        _playlists = updatedPlaylists;

        var nextFavs = new HashSet<string>(_favourites, StringComparer.Ordinal);
        nextFavs.ExceptWith(ids);
        _favourites = nextFavs;
        _favouritesOrder = _favouritesOrder.Where(id => !ids.Contains(id)).ToList();
    }

    private void UpdatePlaylist(Guid id, Func<Playlist, Playlist> updater)
    {
        bool changed = false;
        lock (_libraryMutationLock)
        {
            int index = _playlists.FindIndex(p => p.Id == id);
            if (index >= 0)
            {
                var updated = new List<Playlist>(_playlists);
                updated[index] = updater(updated[index]);
                _playlists = updated;
                changed = true;
            }
        }

        if (!changed) return;
        _notifyPropertyChanged(nameof(LibraryStore.Playlists));
        _schedulePlaylistsSave();
    }
}
