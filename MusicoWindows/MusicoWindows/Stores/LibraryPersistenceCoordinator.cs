using MusicoWindows.Core;
using MusicoWindows.Models;

namespace MusicoWindows.Stores;

/// <summary>
/// Coordinates JSON persistence for <c>library.json</c> and <c>playlists.json</c> via dual
/// debounced writers (350ms) and wraps/unwraps sensitive cloud credentials with <see cref="SecretProtector"/>
/// on cloned DTOs so in-memory models remain decrypted.
/// </summary>
internal sealed class LibraryPersistenceCoordinator : IDisposable
{
    internal sealed class LibraryFile
    {
        public List<LibraryRoot> Roots { get; set; } = new();
        public List<Track> Tracks { get; set; } = new();
        public Dictionary<string, Track>? EphemeralTracks { get; set; }
        public int? ReaderVersion { get; set; }
        public bool? AppFolderRemoved { get; set; }
        public Dictionary<string, TrackMetadataOverride> MetadataOverrides { get; set; } = new();
        public Dictionary<string, FolderViewPrefs> FolderPrefs { get; set; } = new();
    }

    internal sealed class PlaylistFile
    {
        public List<Playlist> Playlists { get; set; } = new();
        public HashSet<string> Favourites { get; set; } = new();
        public List<string>? FavouritesOrder { get; set; }
        public TrackSortMode? FavouritesSortMode { get; set; }
    }

    public static readonly TimeSpan DebounceWindow = TimeSpan.FromMilliseconds(350);

    private readonly string _libraryPath;
    private readonly string _playlistsPath;
    private readonly DebouncedPersistence<LibraryFile> _libraryWriter;
    private readonly DebouncedPersistence<PlaylistFile> _playlistsWriter;

    public LibraryPersistenceCoordinator(
        string stateDirectory,
        Func<LibraryFile> librarySnapshotFactory,
        Func<PlaylistFile> playlistsSnapshotFactory)
    {
        _libraryPath = Path.Combine(stateDirectory, "library.json");
        _playlistsPath = Path.Combine(stateDirectory, "playlists.json");

        _libraryWriter = new DebouncedPersistence<LibraryFile>(
            _libraryPath,
            () => ProtectLibraryFile(librarySnapshotFactory()),
            DebounceWindow);

        _playlistsWriter = new DebouncedPersistence<PlaylistFile>(
            _playlistsPath,
            playlistsSnapshotFactory,
            DebounceWindow);
    }

    public LibraryFile? LoadLibrary()
    {
        var loaded = Persistence.Load<LibraryFile>(_libraryPath);
        if (loaded is null) return null;
        if (loaded.Roots is { Count: > 0 })
        {
            for (int i = 0; i < loaded.Roots.Count; i++)
            {
                loaded.Roots[i] = UnprotectRoot(loaded.Roots[i]);
            }
        }
        return loaded;
    }

    public PlaylistFile? LoadPlaylists() => Persistence.Load<PlaylistFile>(_playlistsPath);

    public void ScheduleLibrarySave() => _libraryWriter.Schedule();

    public void SchedulePlaylistsSave() => _playlistsWriter.Schedule();

    public void FlushLibrary() => _libraryWriter.Flush();

    public void FlushPlaylists() => _playlistsWriter.Flush();

    public void Flush()
    {
        _libraryWriter.Flush();
        _playlistsWriter.Flush();
    }

    public void Dispose()
    {
        _libraryWriter.Dispose();
        _playlistsWriter.Dispose();
    }

    private static LibraryFile ProtectLibraryFile(LibraryFile file)
    {
        var protectedRoots = new List<LibraryRoot>(file.Roots.Count);
        foreach (var root in file.Roots)
        {
            protectedRoots.Add(ProtectRoot(root));
        }

        return new LibraryFile
        {
            Roots = protectedRoots,
            Tracks = file.Tracks,
            EphemeralTracks = file.EphemeralTracks,
            ReaderVersion = file.ReaderVersion,
            AppFolderRemoved = file.AppFolderRemoved,
            MetadataOverrides = file.MetadataOverrides,
            FolderPrefs = file.FolderPrefs
        };
    }

    private static LibraryRoot ProtectRoot(LibraryRoot root)
    {
        Dictionary<string, CloudTrackingInfo>? protectedTracked = null;
        if (root.TrackedSubfolders is { Count: > 0 })
        {
            protectedTracked = new Dictionary<string, CloudTrackingInfo>(root.TrackedSubfolders.Count, StringComparer.Ordinal);
            foreach (var kvp in root.TrackedSubfolders)
            {
                var info = kvp.Value;
                protectedTracked[kvp.Key] = new CloudTrackingInfo(
                    sourceUrl: info.SourceUrl,
                    remoteId: info.RemoteId,
                    cloudKind: info.CloudKind,
                    cookie: SecretProtector.Protect(info.Cookie),
                    proxyUrl: SecretProtector.Protect(info.ProxyUrl),
                    lastSynced: info.LastSynced,
                    providerId: info.ProviderId,
                    streamQualityId: info.StreamQualityId,
                    downloadQualityId: info.DownloadQualityId);
            }
        }

        return root with
        {
            Cookie = SecretProtector.Protect(root.Cookie),
            ProxyUrl = SecretProtector.Protect(root.ProxyUrl),
            TrackedSubfolders = protectedTracked
        };
    }

    private static LibraryRoot UnprotectRoot(LibraryRoot root)
    {
        Dictionary<string, CloudTrackingInfo>? unprotectedTracked = null;
        if (root.TrackedSubfolders is { Count: > 0 })
        {
            unprotectedTracked = new Dictionary<string, CloudTrackingInfo>(root.TrackedSubfolders.Count, StringComparer.Ordinal);
            foreach (var kvp in root.TrackedSubfolders)
            {
                var info = kvp.Value;
                unprotectedTracked[kvp.Key] = new CloudTrackingInfo(
                    sourceUrl: info.SourceUrl,
                    remoteId: info.RemoteId,
                    cloudKind: info.CloudKind,
                    cookie: SecretProtector.Unprotect(info.Cookie),
                    proxyUrl: SecretProtector.Unprotect(info.ProxyUrl),
                    lastSynced: info.LastSynced,
                    providerId: info.ProviderId,
                    streamQualityId: info.StreamQualityId,
                    downloadQualityId: info.DownloadQualityId);
            }
        }

        return root with
        {
            Cookie = SecretProtector.Unprotect(root.Cookie),
            ProxyUrl = SecretProtector.Unprotect(root.ProxyUrl),
            TrackedSubfolders = unprotectedTracked
        };
    }
}
