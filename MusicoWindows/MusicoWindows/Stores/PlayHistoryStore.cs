using MusicoWindows.Core;
using MusicoWindows.Models;

namespace MusicoWindows.Stores;

public sealed record TopArtistStat(string Artist, int PlayCount, int TrackCount, string? ArtworkKey);

public sealed record TopAlbumStat(string Album, string Artist, int PlayCount, int TrackCount, string? ArtworkKey);

/// <summary>
/// How often and how recently each song was played, for the Stats view.
/// </summary>
public sealed class PlayHistoryStore : ObservableStore, IDisposable
{
    private sealed class HistoryFile
    {
        public Dictionary<string, PlayHistoryEntry> Entries { get; set; } = new();
        public int TotalPlays { get; set; }
        public double TotalSeconds { get; set; }
    }

    /// <summary>Songs last played longer ago than this are listed as "not played lately".</summary>
    public const int StaleAfterDays = 30;

    private readonly string _filePath;
    private readonly object _stateLock = new();
    private readonly DebouncedPersistence<HistoryFile> _persistence;
    private readonly Dictionary<string, PlayHistoryEntry> _entries;
    private int _totalPlays;
    private double _totalSeconds;

    public PlayHistoryStore(string stateDirectory)
    {
        _filePath = Path.Combine(stateDirectory, "history.json");
        var file = Persistence.Load<HistoryFile>(_filePath);
        _entries = new Dictionary<string, PlayHistoryEntry>();
        if (file?.Entries is not null)
        {
            foreach (var kvp in file.Entries)
            {
                if (!Track.HasEphemeralIdPrefix(kvp.Key))
                {
                    _entries[kvp.Key] = kvp.Value;
                }
            }
        }
        _totalPlays = file?.TotalPlays ?? 0;
        _totalSeconds = file?.TotalSeconds ?? 0;
        _persistence = new DebouncedPersistence<HistoryFile>(
            _filePath,
            CreateSnapshot,
            TimeSpan.FromMilliseconds(300));
    }

    private HistoryFile CreateSnapshot()
    {
        lock (_stateLock)
        {
            return new HistoryFile
            {
                Entries = new Dictionary<string, PlayHistoryEntry>(_entries),
                TotalPlays = _totalPlays,
                TotalSeconds = _totalSeconds
            };
        }
    }

    public IReadOnlyDictionary<string, PlayHistoryEntry> Entries => _entries;
    public int TotalPlays { get { lock (_stateLock) return _totalPlays; } }
    public double TotalSeconds { get { lock (_stateLock) return _totalSeconds; } }

    public void Save() => _persistence.SaveNow();

    public void Flush() => _persistence.Flush();

    public void Dispose() => _persistence.Dispose();

    private void ScheduleSave() => _persistence.Schedule();

    private static bool IsExcludedId(string? id) =>
        string.IsNullOrWhiteSpace(id) || Track.HasEphemeralIdPrefix(id);

    public void RecordPlay(Track track, DateTimeOffset? now = null)
    {
        if (track is null || track.IsEphemeral || IsExcludedId(track.Id)) return;
        RecordPlay(track.Id, now);
    }

    public void RecordPlay(string id, DateTimeOffset? now = null)
    {
        if (IsExcludedId(id)) return;
        var timestamp = now ?? DateTimeOffset.UtcNow;
        lock (_stateLock)
        {
            int prevCount = _entries.TryGetValue(id, out var existing) ? existing.Count : 0;
            _entries[id] = new PlayHistoryEntry(prevCount + 1, timestamp);
            _totalPlays++;
        }
        OnPropertyChanged(nameof(TotalPlays));
        OnPropertyChanged(nameof(Entries));
        ScheduleSave();
    }

    public void MarkStarted(Track track, DateTimeOffset? now = null)
    {
        if (track is null || track.IsEphemeral || IsExcludedId(track.Id)) return;
        MarkStarted(track.Id, now);
    }

    /// <summary>Notes that a song started playing: it becomes "recently played" without gaining a play.</summary>
    public void MarkStarted(string id, DateTimeOffset? now = null)
    {
        if (IsExcludedId(id)) return;
        var timestamp = now ?? DateTimeOffset.UtcNow;
        lock (_stateLock)
        {
            int prevCount = _entries.TryGetValue(id, out var existing) ? existing.Count : 0;
            _entries[id] = new PlayHistoryEntry(prevCount, timestamp);
        }
        OnPropertyChanged(nameof(Entries));
        ScheduleSave();
    }

    /// <summary>Adds listening time in memory; callers flush with Save().</summary>
    public void AddListening(double seconds, Track? track = null)
    {
        if (seconds <= 0 || !double.IsFinite(seconds)) return;
        if (track is not null && (track.IsEphemeral || IsExcludedId(track.Id))) return;
        lock (_stateLock)
        {
            _totalSeconds += seconds;
        }
        OnPropertyChanged(nameof(TotalSeconds));
    }

    public void RemoveTracks(ISet<string> ids)
    {
        bool changed = false;
        lock (_stateLock)
        {
            foreach (string id in ids)
            {
                if (_entries.Remove(id)) changed = true;
            }
        }
        if (!changed) return;
        OnPropertyChanged(nameof(Entries));
        ScheduleSave();
    }

    public void MigrateTracks(IReadOnlyDictionary<string, string> idMigrations)
    {
        if (idMigrations.Count == 0) return;
        bool changed = false;
        lock (_stateLock)
        {
            foreach (var kvp in idMigrations)
            {
                if (_entries.Remove(kvp.Key, out var entry))
                {
                    if (_entries.TryGetValue(kvp.Value, out var existing))
                    {
                        _entries[kvp.Value] = new PlayHistoryEntry(
                            existing.Count + entry.Count,
                            existing.LastPlayedUtc >= entry.LastPlayedUtc ? existing.LastPlayedUtc : entry.LastPlayedUtc);
                    }
                    else
                    {
                        _entries[kvp.Value] = entry;
                    }
                    changed = true;
                }
            }
        }
        if (!changed) return;
        OnPropertyChanged(nameof(Entries));
        ScheduleSave();
    }

    public int GetCount(string id)
    {
        lock (_stateLock)
        {
            return _entries.TryGetValue(id, out var entry) ? entry.Count : 0;
        }
    }

    public DateTimeOffset? GetLastPlayed(string id)
    {
        lock (_stateLock)
        {
            return _entries.TryGetValue(id, out var entry) ? entry.LastPlayedUtc : null;
        }
    }

    private Dictionary<string, PlayHistoryEntry> SnapshotEntries()
    {
        lock (_stateLock)
        {
            return new Dictionary<string, PlayHistoryEntry>(_entries);
        }
    }

    private IEnumerable<(Track Track, PlayHistoryEntry Entry)> Started(IEnumerable<Track> tracks)
    {
        var snapshot = SnapshotEntries();
        foreach (var track in tracks)
        {
            if (track.IsEphemeral || IsExcludedId(track.Id)) continue;
            if (snapshot.TryGetValue(track.Id, out var entry))
            {
                yield return (track, entry);
            }
        }
    }

    private IEnumerable<(Track Track, PlayHistoryEntry Entry)> Played(IEnumerable<Track> tracks) =>
        Started(tracks).Where(x => x.Entry.Count > 0);

    public IReadOnlyList<Track> RecentlyPlayed(IEnumerable<Track> tracks) =>
        Started(tracks)
            .OrderByDescending(x => x.Entry.LastPlayedUtc)
            .Select(x => x.Track)
            .ToList();

    public IReadOnlyList<Track> MostPlayed(IEnumerable<Track> tracks) =>
        Played(tracks)
            .OrderByDescending(x => x.Entry.Count)
            .ThenByDescending(x => x.Entry.LastPlayedUtc)
            .Select(x => x.Track)
            .ToList();

    public IReadOnlyList<Track> LeastPlayed(IEnumerable<Track> tracks) =>
        Played(tracks)
            .OrderBy(x => x.Entry.Count)
            .ThenBy(x => x.Entry.LastPlayedUtc)
            .Select(x => x.Track)
            .ToList();

    public IReadOnlyList<Track> NeverPlayed(IEnumerable<Track> tracks)
    {
        var snapshot = SnapshotEntries();
        return tracks
            .Where(t => !t.IsEphemeral && !IsExcludedId(t.Id) && (!snapshot.TryGetValue(t.Id, out var e) || e.Count == 0))
            .ToList();
    }

    public IReadOnlyList<Track> NotPlayedLately(IEnumerable<Track> tracks, DateTimeOffset? now = null)
    {
        var cutoff = (now ?? DateTimeOffset.UtcNow).AddDays(-StaleAfterDays);
        return Started(tracks)
            .Where(x => x.Entry.LastPlayedUtc < cutoff)
            .OrderBy(x => x.Entry.LastPlayedUtc)
            .Select(x => x.Track)
            .ToList();
    }

    public IReadOnlyList<TopArtistStat> GetTopArtists(IEnumerable<Track> tracks, int limit = 5)
    {
        if (limit <= 0) return Array.Empty<TopArtistStat>();

        var snapshot = SnapshotEntries();
        var grouped = new Dictionary<string, (int PlayCount, int TrackCount, DateTimeOffset LastPlayed, string? ArtworkKey)>(StringComparer.Ordinal);
        foreach (var track in tracks)
        {
            if (track.IsEphemeral || IsExcludedId(track.Id)) continue;
            string artist = string.IsNullOrWhiteSpace(track.Artist) ? "Unknown Artist" : track.Artist;
            snapshot.TryGetValue(track.Id, out var entry);
            int count = entry?.Count ?? 0;
            DateTimeOffset last = count > 0 ? entry!.LastPlayedUtc : DateTimeOffset.MinValue;

            if (grouped.TryGetValue(artist, out var acc))
            {
                grouped[artist] = (
                    acc.PlayCount + count,
                    acc.TrackCount + 1,
                    last > acc.LastPlayed ? last : acc.LastPlayed,
                    acc.ArtworkKey ?? track.ArtworkKey);
            }
            else
            {
                grouped[artist] = (count, 1, last, track.ArtworkKey);
            }
        }

        return grouped
            .Where(kvp => kvp.Value.PlayCount > 0)
            .OrderByDescending(kvp => kvp.Value.PlayCount)
            .ThenByDescending(kvp => kvp.Value.LastPlayed)
            .ThenBy(kvp => kvp.Key, StringComparer.CurrentCultureIgnoreCase)
            .Take(limit)
            .Select(kvp => new TopArtistStat(kvp.Key, kvp.Value.PlayCount, kvp.Value.TrackCount, kvp.Value.ArtworkKey))
            .ToList();
    }

    public IReadOnlyList<TopAlbumStat> GetTopAlbums(IEnumerable<Track> tracks, int limit = 5)
    {
        if (limit <= 0) return Array.Empty<TopAlbumStat>();

        var snapshot = SnapshotEntries();
        var grouped = new Dictionary<string, (string Album, string Artist, int PlayCount, int TrackCount, DateTimeOffset LastPlayed, string? ArtworkKey)>(StringComparer.Ordinal);
        foreach (var track in tracks)
        {
            if (track.IsEphemeral || IsExcludedId(track.Id)) continue;
            string album = string.IsNullOrWhiteSpace(track.Album) ? "Unknown Album" : track.Album;
            string albumArtist = string.IsNullOrWhiteSpace(track.AlbumArtist)
                ? (string.IsNullOrWhiteSpace(track.Artist) ? "Unknown Artist" : track.Artist)
                : track.AlbumArtist;
            string key = $"{albumArtist}\u001F{album}";

            snapshot.TryGetValue(track.Id, out var entry);
            int count = entry?.Count ?? 0;
            DateTimeOffset last = count > 0 ? entry!.LastPlayedUtc : DateTimeOffset.MinValue;

            if (grouped.TryGetValue(key, out var acc))
            {
                grouped[key] = (
                    acc.Album,
                    acc.Artist,
                    acc.PlayCount + count,
                    acc.TrackCount + 1,
                    last > acc.LastPlayed ? last : acc.LastPlayed,
                    acc.ArtworkKey ?? track.ArtworkKey);
            }
            else
            {
                grouped[key] = (album, albumArtist, count, 1, last, track.ArtworkKey);
            }
        }

        return grouped
            .Where(kvp => kvp.Value.PlayCount > 0)
            .OrderByDescending(kvp => kvp.Value.PlayCount)
            .ThenByDescending(kvp => kvp.Value.LastPlayed)
            .ThenBy(kvp => kvp.Value.Album, StringComparer.CurrentCultureIgnoreCase)
            .Take(limit)
            .Select(kvp => new TopAlbumStat(kvp.Value.Album, kvp.Value.Artist, kvp.Value.PlayCount, kvp.Value.TrackCount, kvp.Value.ArtworkKey))
            .ToList();
    }

    public double GetPlayedLibraryFraction(IEnumerable<Track> tracks)
    {
        var snapshot = SnapshotEntries();
        int total = 0;
        int played = 0;
        foreach (var track in tracks)
        {
            if (track.IsEphemeral || IsExcludedId(track.Id)) continue;
            total++;
            if (snapshot.TryGetValue(track.Id, out var entry) && entry.Count > 0) played++;
        }
        return total == 0 ? 0.0 : (double)played / total;
    }
}
