using System.Collections.Concurrent;
using System.Net.Http;
using MusicoWindows.Cloud;
using MusicoWindows.Core;
using MusicoWindows.Extensions;
using MusicoWindows.Models;

namespace MusicoWindows.Stores;

public sealed record CloudSyncProgress(
    Guid RootId,
    int FoldersDone,
    int FoldersTotal,
    int TracksDiscovered,
    bool IsCompleted,
    string? CurrentFolderPath = null);

/// <summary>
/// Public facade for the music library: folder roots, the track index, albums, artists, playlists, and favourites.
/// Delegates indexing, debounced DPAPI persistence, local scanning, cloud sync, metadata editing,
/// and playlists/favourites to dedicated collaborators under a strict lock hierarchy:
///   1. <c>DebouncedPersistence._writeLock</c>
///   2. <c>_libraryMutationLock</c>
///   3. <c>_ephemeralLock</c>
///   4. <c>CloudRootSyncManager._cloudSyncLock</c>
///   5. Leaf timer locks (<c>DebouncedPersistence._scheduleLock</c>, <c>_enrichmentFlushLock</c>)
/// </summary>
public sealed class LibraryStore : ObservableStore, IDisposable
{
    private const int CurrentReaderVersion = 3;
    public const string AppFolderName = "Music Folder";
    public const int AutoProbeTrackThreshold = 80;
    public const int MaxFolderProbeBatch = 80;

    private readonly string _stateDirectory;
    private readonly string _musicDirectory;
    private readonly IMetadataReader _reader;
    private readonly bool _appFolderRemovable;
    private readonly CloudProviderRegistry _providerRegistry;
    private readonly ExtensionStore? _extensions;
    private readonly CloudAudioCache? _cloudCache;
    private readonly CloudMetadataProbeSettingsStore _probeSettings;

    private readonly object _libraryMutationLock = new();
    private readonly object _ephemeralLock = new();
    private readonly object _enrichmentFlushLock = new();
    private readonly object _scanControlLock = new();

    private readonly LibraryPersistenceCoordinator _persistence;
    private readonly LocalLibraryScanner _localScanner;
    private readonly TrackMetadataEditor _metadataEditor;
    private readonly PlaylistAndFavouritesStore _playlistsStore;
    private readonly CloudRootSyncManager _cloudSync;

    private List<LibraryRoot> _roots = new();
    private readonly Dictionary<Guid, string> _rootPaths = new();
    private List<Track> _tracks = new();
    private Dictionary<string, TrackMetadataOverride> _metadataOverrides = new(StringComparer.Ordinal);
    private Dictionary<string, FolderViewPrefs> _folderPrefs = new(StringComparer.Ordinal);
    private Dictionary<string, Track> _ephemeralTracks = new(StringComparer.Ordinal);

    private volatile LibraryIndex _index = LibraryIndex.Empty;
    private readonly ConcurrentDictionary<string, Track> _pendingEnrichedById = new(StringComparer.Ordinal);
    private volatile RootSnapshot _rootSnapshot = RootSnapshot.Empty;
    private volatile IReadOnlyDictionary<string, FolderViewPrefs> _folderPrefsSnapshot =
        new Dictionary<string, FolderViewPrefs>(StringComparer.Ordinal);

    private bool _enrichmentPublishDirty;
    private Timer? _enrichmentFlushTimer;
    private volatile bool _isScanning;
    private int _scanDone;
    private int _scanTotal;
    private bool _appFolderRemoved;
    private bool _rereadAll;
    private bool _rescanRequested;
    private Task? _activeScanTask;
    private bool _disposed;

    public LibraryStore(
        string stateDirectory,
        string musicDirectory,
        IMetadataReader reader,
        ArtworkCache artwork,
        int scanBatchSize = 100,
        bool appFolderRemovable = true,
        HttpMessageHandler? artworkHandler = null,
        CloudAudioCache? cloudCache = null,
        GoogleDriveClient? googleDriveClient = null,
        CloudProviderRegistry? providerRegistry = null,
        ExtensionStore? extensions = null,
        HttpMessageHandler? probeHandler = null)
    {
        _stateDirectory = stateDirectory;
        _musicDirectory = musicDirectory;
        _reader = reader;
        Artwork = artwork;
        _appFolderRemovable = appFolderRemovable;
        _providerRegistry = providerRegistry ?? new CloudProviderRegistry(googleDriveClient ?? new GoogleDriveClient());
        _providerRegistry.Changed += OnCloudProvidersChanged;
        _extensions = extensions;
        _cloudCache = cloudCache;
        _probeSettings = new CloudMetadataProbeSettingsStore(Path.Combine(_stateDirectory, "cloud_probe_settings.json"));

        _persistence = new LibraryPersistenceCoordinator(
            _stateDirectory,
            CreateLibrarySnapshot,
            () => _playlistsStore!.CreateSnapshot());

        _playlistsStore = new PlaylistAndFavouritesStore(
            _libraryMutationLock,
            () => _persistence.SchedulePlaylistsSave(),
            OnPropertyChanged);

        _localScanner = new LocalLibraryScanner(_reader, Artwork, scanBatchSize);

        _metadataEditor = new TrackMetadataEditor(
            Artwork,
            GetTrack,
            GetFilePath,
            CommitTrackMetadataEdits,
            updated => TrackUpdated?.Invoke(updated));

        MetadataProber = new CloudMetadataProber(
            providerRegistry: _providerRegistry,
            extensions: _extensions,
            cloudCache: _cloudCache,
            reader: _reader,
            artwork: Artwork,
            trackLookup: GetTrack,
            rootLookup: GetRoot,
            isEnabled: () => _probeSettings.IsEnabled,
            applyEnrichment: (trackId, meta, artKey, totalBytes) =>
                ApplyCloudEnrichment(trackId, meta, artKey, totalBytes, deferIndexAndSave: true),
            httpHandler: probeHandler,
            onIdle: () =>
            {
                FlushPendingEnrichmentPublish(saveImmediately: true);
                _persistence.FlushLibrary();
            });

        _cloudSync = new CloudRootSyncManager(
            this,
            _providerRegistry,
            Artwork,
            _reader,
            _cloudCache,
            artworkHandler,
            _probeSettings,
            MetadataProber);

        LoadInitialState();
    }

    private void LoadInitialState()
    {
        var file = _persistence.LoadLibrary();
        var lists = _persistence.LoadPlaylists();

        lock (_libraryMutationLock)
        {
            _rereadAll = file is not null && file.ReaderVersion != CurrentReaderVersion;

            var savedAppRoot = file?.Roots.FirstOrDefault(r => r.Kind == RootKind.AppFolder);
            var loadedRoots = file?.Roots.Where(r => r.Kind != RootKind.AppFolder).ToList() ?? new List<LibraryRoot>();
            _appFolderRemoved = _appFolderRemovable && file?.AppFolderRemoved == true;

            if (!_appFolderRemoved)
            {
                loadedRoots.Insert(0, CreateAppFolderRoot() with
                {
                    SourceUrl = savedAppRoot?.SourceUrl,
                    RemoteId = savedAppRoot?.RemoteId,
                    Cookie = savedAppRoot?.Cookie,
                    ProxyUrl = savedAppRoot?.ProxyUrl,
                    LastSyncedUtc = savedAppRoot?.LastSyncedUtc,
                    ExcludedPaths = savedAppRoot?.ExcludedPaths,
                    LinkedCloudKind = savedAppRoot?.LinkedCloudKind,
                    TrackedSubfolders = savedAppRoot?.TrackedSubfolders,
                    LinkedProviderId = savedAppRoot?.LinkedProviderId,
                    StreamQualityId = savedAppRoot?.StreamQualityId,
                    DownloadQualityId = savedAppRoot?.DownloadQualityId
                });
                _rootPaths[LibraryRoot.AppFolderId] = _musicDirectory;
            }

            foreach (var root in loadedRoots)
            {
                if (root.Kind == RootKind.Picked && !string.IsNullOrWhiteSpace(root.Path) && Directory.Exists(root.Path))
                {
                    _rootPaths[root.Id] = root.Path;
                }
            }

            SetRootsLocked(loadedRoots);
            _tracks = file?.Tracks ?? new List<Track>();

            if (file?.EphemeralTracks is { Count: > 0 })
            {
                lock (_ephemeralLock)
                {
                    foreach (var kvp in file.EphemeralTracks)
                    {
                        if (string.IsNullOrWhiteSpace(kvp.Key) || kvp.Value is null) continue;
                        _ephemeralTracks[kvp.Key] = kvp.Value with { IsEphemeral = true };
                    }
                }
            }

            _metadataOverrides = file?.MetadataOverrides is not null
                ? new Dictionary<string, TrackMetadataOverride>(file.MetadataOverrides, StringComparer.Ordinal)
                : new Dictionary<string, TrackMetadataOverride>(StringComparer.Ordinal);
            _folderPrefs = file?.FolderPrefs is not null
                ? new Dictionary<string, FolderViewPrefs>(file.FolderPrefs, StringComparer.Ordinal)
                : new Dictionary<string, FolderViewPrefs>(StringComparer.Ordinal);
            RefreshFolderPrefsSnapshotLocked();

            if (_metadataOverrides.Count > 0 && _tracks.Count > 0)
            {
                _tracks = _tracks.Select(t => TrackMetadataEditor.ApplyMetadataOverride(t, _metadataOverrides)).ToList();
            }

            RebuildIndexLocked();
        }

        _playlistsStore.Load(lists);
    }

    // Lock-free tear-free public properties reading immutable volatile snapshots
    public IReadOnlyList<LibraryRoot> Roots => _rootSnapshot.Roots;
    public IReadOnlyList<Track> Tracks => _index.Tracks;
    public IReadOnlyList<AlbumInfo> Albums => _index.Albums;
    public IReadOnlyList<string> Artists => _index.Artists;
    public IReadOnlyList<Playlist> Playlists => _playlistsStore.Playlists;
    public IReadOnlySet<string> Favourites => _playlistsStore.Favourites;
    public bool IsScanning => _isScanning;
    public int ScanDone { get => _scanDone; private set => SetProperty(ref _scanDone, value); }
    public int ScanTotal { get => _scanTotal; private set => SetProperty(ref _scanTotal, value); }
    public bool AppFolderRemoved { get => _appFolderRemoved; private set => SetProperty(ref _appFolderRemoved, value); }
    public ArtworkCache Artwork { get; }
    public CloudProviderRegistry CloudProviders => _providerRegistry;
    public CloudMetadataProber MetadataProber { get; }
    public bool CloudMetadataProbeEnabled => _probeSettings.IsEnabled;

    internal LibraryIndex CurrentIndex => _index;
    internal RootSnapshot CurrentRootSnapshot => _rootSnapshot;

    public Action<ISet<string>>? OnBeforeDeletingTracks { get; set; }
    public Action<ISet<string>>? OnTracksRemoved { get; set; }
    public Action<IReadOnlyDictionary<string, string>>? OnTracksMigrated { get; set; }
    public Action<string, IReadOnlyList<string>>? OnFolderAdded { get; set; }
    public event Action<Guid, Guid, string>? CloudRootMerged;
    public event Action<Track>? TrackUpdated;

    private LibraryRoot CreateAppFolderRoot() =>
        new(LibraryRoot.AppFolderId, AppFolderName, RootKind.AppFolder, _musicDirectory);

    /// <summary>Flushes any pending enrichment publications and debounced JSON saves synchronously.</summary>
    public void Flush()
    {
        FlushPendingEnrichmentPublish(saveImmediately: false);
        _persistence.Flush();
    }

    internal void FlushPendingLibrarySave() => _persistence.FlushLibrary();

    public void SetCloudMetadataProbeEnabled(bool enabled)
    {
        if (_probeSettings.IsEnabled == enabled) return;
        _probeSettings.SetEnabled(enabled);
        OnPropertyChanged(nameof(CloudMetadataProbeEnabled));
        if (enabled)
        {
            _cloudSync.EnqueueCloudMetadataProbingForRoots(_index.Tracks);
        }
    }

    private void SetRootsLocked(List<LibraryRoot> roots)
    {
        _roots = roots;
        _rootSnapshot = new RootSnapshot(roots.ToArray(), _rootPaths);
    }

    private void RebuildIndexLocked()
    {
        _index = LibraryIndex.Build(_tracks);
        _pendingEnrichedById.Clear();
    }

    private void RefreshRootSnapshotLocked()
    {
        _rootSnapshot = new RootSnapshot(_roots.ToArray(), _rootPaths);
    }

    private void RefreshFolderPrefsSnapshotLocked()
    {
        _folderPrefsSnapshot = new Dictionary<string, FolderViewPrefs>(_folderPrefs, StringComparer.Ordinal);
    }

    private LibraryPersistenceCoordinator.LibraryFile CreateLibrarySnapshot()
    {
        List<LibraryRoot> rootsSnapshot;
        List<Track> tracksSnapshot;
        Dictionary<string, TrackMetadataOverride> overridesSnapshot;
        Dictionary<string, FolderViewPrefs> prefsSnapshot;
        bool rereadAll;
        bool appFolderRemoved;

        lock (_libraryMutationLock)
        {
            rootsSnapshot = new List<LibraryRoot>(_roots);
            tracksSnapshot = new List<Track>(_tracks);
            overridesSnapshot = new Dictionary<string, TrackMetadataOverride>(_metadataOverrides, StringComparer.Ordinal);
            prefsSnapshot = new Dictionary<string, FolderViewPrefs>(_folderPrefs, StringComparer.Ordinal);
            rereadAll = _rereadAll;
            appFolderRemoved = _appFolderRemoved;
        }

        Dictionary<string, Track>? ephemeralSnapshot = null;
        lock (_ephemeralLock)
        {
            if (_ephemeralTracks.Count > 0)
            {
                ephemeralSnapshot = new Dictionary<string, Track>(_ephemeralTracks, StringComparer.Ordinal);
            }
        }

        return new LibraryPersistenceCoordinator.LibraryFile
        {
            Roots = rootsSnapshot,
            Tracks = tracksSnapshot,
            EphemeralTracks = ephemeralSnapshot,
            ReaderVersion = rereadAll ? null : CurrentReaderVersion,
            AppFolderRemoved = appFolderRemoved ? true : null,
            MetadataOverrides = overridesSnapshot,
            FolderPrefs = prefsSnapshot
        };
    }

    private void ScheduleEnrichmentPublish()
    {
        lock (_enrichmentFlushLock)
        {
            if (_disposed) return;
            _enrichmentPublishDirty = true;
            if (_enrichmentFlushTimer is null)
            {
                _enrichmentFlushTimer = new Timer(_ => FlushPendingEnrichmentPublish(saveImmediately: false), null, 2500, Timeout.Infinite);
            }
            else
            {
                _enrichmentFlushTimer.Change(2500, Timeout.Infinite);
            }
        }
    }

    internal void FlushPendingEnrichmentPublish(bool saveImmediately = false)
    {
        bool shouldFlush;
        lock (_enrichmentFlushLock)
        {
            shouldFlush = _enrichmentPublishDirty;
            _enrichmentPublishDirty = false;
        }
        if (!shouldFlush)
        {
            if (saveImmediately)
            {
                _persistence.FlushLibrary();
            }
            return;
        }

        lock (_libraryMutationLock)
        {
            var activeRoots = _rootSnapshot.RootsById;
            _tracks = _tracks
                .Where(t => activeRoots.TryGetValue(t.RootId, out var r) && !r.IsExcluded(t.RelativePath))
                .OrderBy(t => t.Title, StringComparer.CurrentCultureIgnoreCase)
                .ToList();
            RebuildIndexLocked();
        }

        OnPropertyChanged(nameof(Albums));
        OnPropertyChanged(nameof(Artists));
        OnPropertyChanged(nameof(Tracks));
        _persistence.ScheduleLibrarySave();
        if (saveImmediately)
        {
            _persistence.FlushLibrary();
        }
    }

    private void OnCloudProvidersChanged()
    {
        OnPropertyChanged(nameof(Roots));
        OnPropertyChanged(nameof(Tracks));
    }

    // MARK: Roots

    public bool IsAvailable(LibraryRoot root)
    {
        if (root.IsCloud)
        {
            return _providerRegistry.GetProvider(root) is { IsAvailable: true };
        }
        return _rootSnapshot.RootPaths.ContainsKey(root.Id);
    }

    public IReadOnlyList<ICloudSourceProvider> GetCompatibleRecoveryProviders(LibraryRoot root)
    {
        ArgumentNullException.ThrowIfNull(root);
        if (!root.IsCloud || IsAvailable(root))
        {
            return Array.Empty<ICloudSourceProvider>();
        }
        return _providerRegistry.GetCompatibleProviders(root.SourceUrl);
    }

    public bool IsAvailable(Track track)
    {
        if (track.IsCloud)
        {
            var root = GetRoot(track.RootId);
            if (root is not null && root.IsCloud)
            {
                return IsAvailable(root);
            }
            return _providerRegistry.GetBySourceOrProviderId(track.CloudSource) is { IsAvailable: true };
        }
        return _rootSnapshot.RootPaths.ContainsKey(track.RootId);
    }

    public string? GetRootPath(Guid rootId) => _rootSnapshot.GetRootPath(rootId);

    public LibraryRoot? GetRoot(Guid rootId) => _rootSnapshot.GetRoot(rootId);

    internal static string NormalizeDirPath(string path)
    {
        string full = Path.GetFullPath(path);
        return full.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
    }

    public bool IsFolderIndexed(string folderPath)
    {
        if (string.IsNullOrWhiteSpace(folderPath)) return false;

        string target = NormalizeDirPath(folderPath);
        var snapshot = _rootSnapshot;
        foreach (var root in snapshot.Roots)
        {
            if (!root.IsLocal || !snapshot.RootPaths.TryGetValue(root.Id, out string? rootPath)) continue;

            string normRoot = NormalizeDirPath(rootPath);
            if (string.Equals(target, normRoot, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }

            string prefix = Path.EndsInDirectorySeparator(normRoot)
                ? normRoot
                : normRoot + Path.DirectorySeparatorChar;
            if (target.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                string rel = Path.GetRelativePath(normRoot, target).Replace('\\', '/');
                if (!root.IsExcluded(rel))
                {
                    return true;
                }
            }
        }
        return false;
    }

    private static bool IsStrictSubdirectory(string parentNormalized, string childNormalized)
    {
        string prefix = Path.EndsInDirectorySeparator(parentNormalized)
            ? parentNormalized
            : parentNormalized + Path.DirectorySeparatorChar;
        return childNormalized.StartsWith(prefix, StringComparison.OrdinalIgnoreCase);
    }

    public Task AddRootAsync(string path, LibraryRoot? cloudSourceRoot = null) =>
        AddRootInternalAsync(path, cloudSourceRoot, notifyFolderAdded: true);

    internal async Task<LibraryRoot> AddRootInternalAsync(
        string path,
        LibraryRoot? cloudSourceRoot,
        bool notifyFolderAdded)
    {
        if (string.IsNullOrWhiteSpace(path) || !Directory.Exists(path))
        {
            throw new DirectoryNotFoundException("That location could not be opened as a folder.");
        }

        string normalized = NormalizeDirPath(path);
        string name = new DirectoryInfo(normalized).Name;

        string? sourceUrl = null;
        string? remoteId = null;
        string? cookie = null;
        string? proxyUrl = null;
        DateTimeOffset? lastSyncedUtc = null;
        RootKind? linkedCloudKind = null;
        string? linkedProviderId = null;
        string? streamQualityId = null;
        string? downloadQualityId = null;

        if (cloudSourceRoot is not null &&
            (cloudSourceRoot.EffectiveCloudKind is not null || !string.IsNullOrWhiteSpace(cloudSourceRoot.EffectiveProviderId)) &&
            !string.IsNullOrWhiteSpace(cloudSourceRoot.SourceUrl))
        {
            sourceUrl = cloudSourceRoot.SourceUrl.Trim();
            remoteId = cloudSourceRoot.RemoteId;
            cookie = cloudSourceRoot.Cookie;
            proxyUrl = cloudSourceRoot.ProxyUrl;
            lastSyncedUtc = DateTimeOffset.UtcNow;
            linkedCloudKind = cloudSourceRoot.EffectiveCloudKind ?? RootKind.CloudExtension;
            linkedProviderId = cloudSourceRoot.EffectiveProviderId;
            streamQualityId = cloudSourceRoot.StreamQualityId;
            downloadQualityId = cloudSourceRoot.DownloadQualityId;
        }
        else if (CloudExporter.LoadManifest(normalized) is { } manifest)
        {
            sourceUrl = manifest.SourceUrl.Trim();
            remoteId = manifest.RemoteId;
            lastSyncedUtc = manifest.LastSyncedUtc;
            (linkedCloudKind, linkedProviderId) = _cloudSync.ResolveCloudFromManifest(manifest, sourceUrl);
            streamQualityId = manifest.StreamQualityId;
            downloadQualityId = manifest.DownloadQualityId;
        }

        LibraryRoot root;
        var idMigrations = new Dictionary<string, string>(StringComparer.Ordinal);
        bool playlistsChanged = false;
        bool favsChanged = false;
        bool appFolderRemovedChanged = false;
        bool tracksChanged = false;

        lock (_libraryMutationLock)
        {
            foreach (var existingRoot in _roots)
            {
                if (!existingRoot.IsLocal || !_rootPaths.TryGetValue(existingRoot.Id, out string? existingPath)) continue;
                string normExisting = NormalizeDirPath(existingPath);
                if (string.Equals(normExisting, normalized, StringComparison.OrdinalIgnoreCase))
                {
                    throw new InvalidOperationException("That folder is already in your library.");
                }
                if (IsStrictSubdirectory(normExisting, normalized))
                {
                    throw new InvalidOperationException("That folder is already inside an indexed library folder.");
                }
            }

            Guid newRootId = Guid.NewGuid();
            var migratedTrackedSubfolders = new Dictionary<string, CloudTrackingInfo>(StringComparer.Ordinal);
            var migratedExcluded = new List<string>();
            var childIdsToRemove = new HashSet<Guid>();

            foreach (var existingRoot in _roots)
            {
                if (!existingRoot.IsLocal || !_rootPaths.TryGetValue(existingRoot.Id, out string? existingPath)) continue;
                if (existingRoot.Kind == RootKind.AppFolder && !_appFolderRemovable) continue;

                string normChild = NormalizeDirPath(existingPath);
                if (!IsStrictSubdirectory(normalized, normChild)) continue;

                childIdsToRemove.Add(existingRoot.Id);
                string relPrefix = LibraryRoot.NormalizeFolderPath(Path.GetRelativePath(normalized, normChild));

                if (existingRoot.IsCloudTrackedLocal && existingRoot.EffectiveCloudKind is { } childCloudKind)
                {
                    migratedTrackedSubfolders[relPrefix] = new CloudTrackingInfo(
                        existingRoot.SourceUrl!.Trim(),
                        existingRoot.RemoteId,
                        childCloudKind,
                        existingRoot.Cookie,
                        existingRoot.ProxyUrl,
                        existingRoot.LastSyncedUtc,
                        existingRoot.EffectiveProviderId,
                        existingRoot.StreamQualityId,
                        existingRoot.DownloadQualityId);
                }

                if (existingRoot.TrackedSubfolders is { Count: > 0 })
                {
                    foreach (var kvp in existingRoot.TrackedSubfolders)
                    {
                        string normSub = LibraryRoot.NormalizeFolderPath(kvp.Key);
                        string combined = string.IsNullOrEmpty(normSub) ? relPrefix : $"{relPrefix}/{normSub}";
                        migratedTrackedSubfolders[combined] = kvp.Value;
                    }
                }

                if (existingRoot.ExcludedPaths is { Count: > 0 })
                {
                    foreach (string ex in existingRoot.ExcludedPaths)
                    {
                        string normEx = LibraryRoot.NormalizeFolderPath(ex);
                        if (normEx.Length > 0)
                        {
                            migratedExcluded.Add($"{relPrefix}/{normEx}");
                        }
                    }
                }

                if (existingRoot.Kind == RootKind.AppFolder && !_appFolderRemoved)
                {
                    _appFolderRemoved = true;
                    appFolderRemovedChanged = true;
                }
            }

            if (childIdsToRemove.Count > 0)
            {
                var remappedTracks = new List<Track>(_tracks.Count);
                foreach (var t in _tracks)
                {
                    if (childIdsToRemove.Contains(t.RootId) &&
                        _rootPaths.TryGetValue(t.RootId, out string? childPath))
                    {
                        string relPrefix = LibraryRoot.NormalizeFolderPath(Path.GetRelativePath(normalized, NormalizeDirPath(childPath)));
                        string newRel = string.IsNullOrEmpty(relPrefix) ? t.RelativePath : $"{relPrefix}/{t.RelativePath}";
                        string newId = Track.MakeId(newRootId, newRel);
                        if (!string.Equals(t.Id, newId, StringComparison.Ordinal))
                        {
                            idMigrations[t.Id] = newId;
                        }
                        remappedTracks.Add(t with { Id = newId, RootId = newRootId, RelativePath = newRel });
                    }
                    else
                    {
                        remappedTracks.Add(t);
                    }
                }
                _tracks = remappedTracks;
                tracksChanged = true;

                foreach (var childId in childIdsToRemove)
                {
                    _rootPaths.Remove(childId);
                    RemoveFolderPrefsForRootLocked(childId);
                }

                if (idMigrations.Count > 0)
                {
                    (playlistsChanged, favsChanged) = MigrateTrackReferencesLocked(idMigrations);
                }

                RebuildIndexLocked();
            }

            root = new LibraryRoot(
                Id: newRootId,
                Name: name,
                Kind: RootKind.Picked,
                Path: normalized,
                SourceUrl: sourceUrl,
                RemoteId: remoteId,
                Cookie: cookie,
                ProxyUrl: proxyUrl,
                LastSyncedUtc: lastSyncedUtc,
                ExcludedPaths: migratedExcluded.Count > 0 ? migratedExcluded : null,
                LinkedCloudKind: linkedCloudKind,
                TrackedSubfolders: migratedTrackedSubfolders.Count > 0 ? migratedTrackedSubfolders : null,
                LinkedProviderId: linkedProviderId,
                StreamQualityId: streamQualityId,
                DownloadQualityId: downloadQualityId);

            var nextRoots = _roots.Where(r => !childIdsToRemove.Contains(r.Id)).ToList();
            nextRoots.Add(root);
            _rootPaths[root.Id] = normalized;
            SetRootsLocked(nextRoots);
        }

        if (appFolderRemovedChanged) OnPropertyChanged(nameof(AppFolderRemoved));
        if (playlistsChanged) OnPropertyChanged(nameof(Playlists));
        if (favsChanged) OnPropertyChanged(nameof(Favourites));
        if (playlistsChanged || favsChanged) _persistence.SchedulePlaylistsSave();
        if (idMigrations.Count > 0) OnTracksMigrated?.Invoke(idMigrations);
        if (tracksChanged)
        {
            OnPropertyChanged(nameof(Albums));
            OnPropertyChanged(nameof(Artists));
            OnPropertyChanged(nameof(Tracks));
        }
        OnPropertyChanged(nameof(Roots));
        _persistence.ScheduleLibrarySave();

        await RescanAsync();
        if (notifyFolderAdded)
        {
            var addedIds = GetTracksUnder(root.Id, string.Empty).Select(t => t.Id).ToList();
            OnFolderAdded?.Invoke(root.Name, addedIds);
        }
        return root;
    }

    public (Guid RootId, string RelativePath)? ResolveIndexedFolderLocation(string folderPath)
    {
        if (string.IsNullOrWhiteSpace(folderPath)) return null;
        string target = NormalizeDirPath(folderPath);
        var snapshot = _rootSnapshot;
        foreach (var root in snapshot.Roots)
        {
            if (!root.IsLocal || !snapshot.RootPaths.TryGetValue(root.Id, out string? rootPath)) continue;
            string normRoot = NormalizeDirPath(rootPath);
            if (string.Equals(target, normRoot, StringComparison.OrdinalIgnoreCase))
            {
                return (root.Id, string.Empty);
            }
            if (IsStrictSubdirectory(normRoot, target))
            {
                string rel = LibraryRoot.NormalizeFolderPath(Path.GetRelativePath(normRoot, target));
                if (!root.IsExcluded(rel))
                {
                    return (root.Id, rel);
                }
            }
        }
        return null;
    }

    public Task RegisterExportedCloudFolderAsync(
        string destinationFolder,
        LibraryRoot cloudRoot,
        bool mergeCloudRoot = false) =>
        _cloudSync.RegisterExportedCloudFolderAsync(destinationFolder, cloudRoot, mergeCloudRoot);

    internal (bool MatchedExisting, Guid TargetRootId, string TargetRelPath) TryAttachExportedFolderToExistingRoot(
        string targetNormalized,
        CloudTrackingInfo? tracking)
    {
        bool matchedExisting = false;
        bool rootModified = false;
        Guid targetRootId = Guid.Empty;
        string targetRelPath = string.Empty;

        lock (_libraryMutationLock)
        {
            for (int i = 0; i < _roots.Count; i++)
            {
                var root = _roots[i];
                if (!root.IsLocal || !_rootPaths.TryGetValue(root.Id, out string? rootPath)) continue;
                string normRoot = NormalizeDirPath(rootPath);

                if (string.Equals(targetNormalized, normRoot, StringComparison.OrdinalIgnoreCase))
                {
                    if (tracking is not null)
                    {
                        var updated = new List<LibraryRoot>(_roots);
                        updated[i] = root with
                        {
                            SourceUrl = tracking.SourceUrl,
                            RemoteId = tracking.RemoteId ?? root.RemoteId,
                            Cookie = tracking.Cookie ?? root.Cookie,
                            ProxyUrl = tracking.ProxyUrl ?? root.ProxyUrl,
                            LastSyncedUtc = tracking.LastSynced,
                            LinkedCloudKind = tracking.CloudKind,
                            LinkedProviderId = tracking.ResolvedProviderId,
                            StreamQualityId = tracking.StreamQualityId ?? root.StreamQualityId,
                            DownloadQualityId = tracking.DownloadQualityId ?? root.DownloadQualityId
                        };
                        SetRootsLocked(updated);
                        rootModified = true;
                    }

                    targetRootId = root.Id;
                    targetRelPath = string.Empty;
                    matchedExisting = true;
                    break;
                }

                if (IsStrictSubdirectory(normRoot, targetNormalized))
                {
                    string relPath = LibraryRoot.NormalizeFolderPath(Path.GetRelativePath(normRoot, targetNormalized));
                    var updatedRoot = root;

                    if (root.ExcludedPaths is { Count: > 0 } && root.IsExcluded(relPath))
                    {
                        var nextExcluded = root.ExcludedPaths
                            .Select(LibraryRoot.NormalizeFolderPath)
                            .Where(ex => ex.Length > 0 &&
                                         !string.Equals(ex, relPath, StringComparison.Ordinal) &&
                                         !relPath.StartsWith(ex + "/", StringComparison.Ordinal) &&
                                         !ex.StartsWith(relPath + "/", StringComparison.Ordinal))
                            .ToList();
                        updatedRoot = updatedRoot with
                        {
                            ExcludedPaths = nextExcluded.Count > 0 ? nextExcluded : null
                        };
                    }

                    if (tracking is not null && relPath.Length > 0)
                    {
                        var nextTracked = updatedRoot.TrackedSubfolders is not null
                            ? new Dictionary<string, CloudTrackingInfo>(updatedRoot.TrackedSubfolders, StringComparer.Ordinal)
                            : new Dictionary<string, CloudTrackingInfo>(StringComparer.Ordinal);
                        if (CloudRootSyncManager.FindTrackedSubfolderEntry(nextTracked, relPath) is { } existing &&
                            !string.Equals(existing.Key, relPath, StringComparison.Ordinal))
                        {
                            nextTracked.Remove(existing.Key);
                        }
                        nextTracked[relPath] = tracking;
                        updatedRoot = updatedRoot with { TrackedSubfolders = nextTracked };
                    }

                    if (!ReferenceEquals(updatedRoot, root))
                    {
                        var updated = new List<LibraryRoot>(_roots);
                        updated[i] = updatedRoot;
                        SetRootsLocked(updated);
                        rootModified = true;
                    }

                    targetRootId = root.Id;
                    targetRelPath = relPath;
                    matchedExisting = true;
                    break;
                }
            }
        }

        if (rootModified)
        {
            OnPropertyChanged(nameof(Roots));
            _persistence.ScheduleLibrarySave();
        }

        return (matchedExisting, targetRootId, targetRelPath);
    }

    internal void CompleteCloudRootMerge(
        Guid cloudRootId,
        Guid targetRootId,
        string targetRelPath,
        bool isNewStandaloneRoot,
        Dictionary<string, string> trackIdMap,
        HashSet<string> oldCloudTrackIds)
    {
        bool playlistsChanged = false;
        bool favsChanged = false;

        lock (_libraryMutationLock)
        {
            MigrateCloudFolderPrefsToLocalLocked(cloudRootId, targetRootId, targetRelPath);

            if (trackIdMap.Count > 0)
            {
                (playlistsChanged, favsChanged) = MigrateTrackReferencesLocked(trackIdMap);

                var migratedLocalIds = new HashSet<string>(trackIdMap.Values, StringComparer.Ordinal);
                foreach (string localId in migratedLocalIds)
                {
                    TrackMetadataEditor.SanitizeMergedLocalMetadataOverride(localId, _metadataOverrides);
                }

                bool appliedAnyOverride = false;
                var refreshedTracks = new List<Track>(_tracks.Count);
                foreach (var t in _tracks)
                {
                    if (migratedLocalIds.Contains(t.Id))
                    {
                        var updated = TrackMetadataEditor.ApplyMetadataOverride(t, _metadataOverrides);
                        if (!ReferenceEquals(updated, t)) appliedAnyOverride = true;
                        refreshedTracks.Add(updated);
                    }
                    else
                    {
                        refreshedTracks.Add(t);
                    }
                }
                if (appliedAnyOverride)
                {
                    _tracks = refreshedTracks;
                }
            }

            int cloudRootIndex = _roots.FindIndex(r => r.Id == cloudRootId);
            var nextRoots = _roots.Where(r => r.Id != cloudRootId).ToList();
            if (isNewStandaloneRoot && cloudRootIndex >= 0)
            {
                int newRootIdx = nextRoots.FindIndex(r => r.Id == targetRootId);
                if (newRootIdx >= 0)
                {
                    var standaloneRoot = nextRoots[newRootIdx];
                    nextRoots.RemoveAt(newRootIdx);
                    int insertAt = Math.Clamp(cloudRootIndex, 0, nextRoots.Count);
                    nextRoots.Insert(insertAt, standaloneRoot);
                }
            }
            SetRootsLocked(nextRoots);

            if (oldCloudTrackIds.Count > 0)
            {
                _tracks = _tracks.Where(t => t.RootId != cloudRootId).ToList();
            }

            RemoveFolderPrefsForRootLocked(cloudRootId);
            RebuildIndexLocked();
        }

        if (oldCloudTrackIds.Count > 0)
        {
            _cloudCache?.RemoveForTracks(oldCloudTrackIds);
        }
        if (playlistsChanged) OnPropertyChanged(nameof(Playlists));
        if (favsChanged) OnPropertyChanged(nameof(Favourites));
        if (playlistsChanged || favsChanged) _persistence.SchedulePlaylistsSave();
        if (trackIdMap.Count > 0) OnTracksMigrated?.Invoke(trackIdMap);

        _persistence.ScheduleLibrarySave();
        CloudRootMerged?.Invoke(cloudRootId, targetRootId, targetRelPath);
        OnPropertyChanged(nameof(Roots));
        OnPropertyChanged(nameof(Albums));
        OnPropertyChanged(nameof(Artists));
        OnPropertyChanged(nameof(Tracks));
    }

    private void MigrateCloudFolderPrefsToLocalLocked(Guid cloudRootId, Guid targetRootId, string targetRelPath)
    {
        string oldPrefix = $"{cloudRootId:D}:";
        var oldKeys = _folderPrefs.Keys
            .Where(k => k.StartsWith(oldPrefix, StringComparison.OrdinalIgnoreCase))
            .ToList();
        if (oldKeys.Count == 0) return;

        foreach (string oldKey in oldKeys)
        {
            if (!_folderPrefs.Remove(oldKey, out var prefs)) continue;
            string sub = oldKey.Length > oldPrefix.Length ? oldKey[oldPrefix.Length..] : string.Empty;
            string destRel = string.IsNullOrEmpty(sub)
                ? targetRelPath
                : string.IsNullOrEmpty(targetRelPath) ? sub : $"{targetRelPath}/{sub}";
            string newKey = MakeFolderOrderKey(targetRootId, destRel);

            if (!_folderPrefs.TryGetValue(newKey, out var existing) ||
                ((existing.CustomTrackOrder is null || existing.CustomTrackOrder.Count == 0) &&
                 (prefs.CustomTrackOrder is { Count: > 0 } || prefs.SortMode != TrackSortMode.NameAscending)))
            {
                _folderPrefs[newKey] = prefs;
            }
        }
        RefreshFolderPrefsSnapshotLocked();
    }

    public void AttachCloudTracking(string folderPath, LibraryRoot cloudSourceRoot)
    {
        if (string.IsNullOrWhiteSpace(folderPath)) return;
        if ((cloudSourceRoot.EffectiveCloudKind is null && string.IsNullOrWhiteSpace(cloudSourceRoot.EffectiveProviderId)) ||
            string.IsNullOrWhiteSpace(cloudSourceRoot.SourceUrl)) return;

        string normalized = NormalizeDirPath(folderPath);
        bool updatedAny = false;

        lock (_libraryMutationLock)
        {
            int idx = _roots.FindIndex(r =>
                r.IsLocal &&
                _rootPaths.TryGetValue(r.Id, out string? existingPath) &&
                string.Equals(NormalizeDirPath(existingPath), normalized, StringComparison.OrdinalIgnoreCase));
            if (idx >= 0)
            {
                var updated = new List<LibraryRoot>(_roots);
                updated[idx] = updated[idx] with
                {
                    SourceUrl = cloudSourceRoot.SourceUrl.Trim(),
                    RemoteId = cloudSourceRoot.RemoteId ?? updated[idx].RemoteId,
                    Cookie = cloudSourceRoot.Cookie ?? updated[idx].Cookie,
                    ProxyUrl = cloudSourceRoot.ProxyUrl ?? updated[idx].ProxyUrl,
                    LastSyncedUtc = DateTimeOffset.UtcNow,
                    LinkedCloudKind = cloudSourceRoot.EffectiveCloudKind ?? RootKind.CloudExtension,
                    LinkedProviderId = cloudSourceRoot.EffectiveProviderId,
                    StreamQualityId = cloudSourceRoot.StreamQualityId ?? updated[idx].StreamQualityId,
                    DownloadQualityId = cloudSourceRoot.DownloadQualityId ?? updated[idx].DownloadQualityId
                };
                SetRootsLocked(updated);
                updatedAny = true;
            }
        }

        if (!updatedAny) return;
        OnPropertyChanged(nameof(Roots));
        _persistence.ScheduleLibrarySave();
    }

    public void MarkRootCloudSynced(Guid rootId) => MarkCloudSynced(rootId, string.Empty);

    public void MarkCloudSynced(Guid rootId, string relativePath)
    {
        string norm = LibraryRoot.NormalizeFolderPath(relativePath);
        bool changed = false;

        lock (_libraryMutationLock)
        {
            int idx = _roots.FindIndex(r => r.Id == rootId);
            if (idx >= 0)
            {
                var updated = new List<LibraryRoot>(_roots);
                var current = updated[idx];

                if (norm.Length == 0)
                {
                    updated[idx] = current with { LastSyncedUtc = DateTimeOffset.UtcNow };
                    SetRootsLocked(updated);
                    changed = true;
                }
                else if (CloudRootSyncManager.FindTrackedSubfolderEntry(current.TrackedSubfolders, norm) is { } entry)
                {
                    var nextTracked = new Dictionary<string, CloudTrackingInfo>(current.TrackedSubfolders!, StringComparer.Ordinal);
                    nextTracked[entry.Key] = new CloudTrackingInfo(
                        entry.Value.SourceUrl,
                        entry.Value.RemoteId,
                        entry.Value.CloudKind,
                        entry.Value.Cookie,
                        entry.Value.ProxyUrl,
                        DateTimeOffset.UtcNow,
                        entry.Value.ProviderId,
                        entry.Value.StreamQualityId,
                        entry.Value.DownloadQualityId);
                    updated[idx] = current with { TrackedSubfolders = nextTracked };
                    SetRootsLocked(updated);
                    changed = true;
                }
            }
        }

        if (!changed) return;
        OnPropertyChanged(nameof(Roots));
        _persistence.ScheduleLibrarySave();
    }

    public CloudTrackingInfo? GetCloudTracking(Guid rootId, string relativePath)
    {
        var root = GetRoot(rootId);
        if (root is null) return null;

        string norm = LibraryRoot.NormalizeFolderPath(relativePath);
        if (norm.Length == 0)
        {
            if ((root.EffectiveCloudKind is not null || !string.IsNullOrWhiteSpace(root.EffectiveProviderId)) &&
                !string.IsNullOrWhiteSpace(root.SourceUrl))
            {
                return new CloudTrackingInfo(
                    root.SourceUrl!,
                    root.RemoteId,
                    root.EffectiveCloudKind ?? RootKind.CloudExtension,
                    root.Cookie,
                    root.ProxyUrl,
                    root.LastSyncedUtc,
                    root.EffectiveProviderId,
                    root.StreamQualityId,
                    root.DownloadQualityId);
            }
            return null;
        }

        return CloudRootSyncManager.FindTrackedSubfolderEntry(root.TrackedSubfolders, norm)?.Value;
    }

    public Task UpdateCloudTrackingAddressAsync(
        Guid rootId,
        string relativePath,
        string newSourceUrl,
        string? cookie,
        string? proxyUrl,
        string? preferredProviderId = null,
        string? streamQualityId = null,
        string? downloadQualityId = null,
        bool updateQualityPrefs = false,
        CancellationToken ct = default) =>
        _cloudSync.UpdateCloudTrackingAddressAsync(
            rootId,
            relativePath,
            newSourceUrl,
            cookie,
            proxyUrl,
            preferredProviderId,
            streamQualityId,
            downloadQualityId,
            updateQualityPrefs,
            ct);

    [Obsolete("Use UpdateCloudTrackingAddressAsync")]
    public void UpdateCloudTrackingAddress(
        Guid rootId,
        string relativePath,
        string newSourceUrl,
        string? cookie,
        string? proxyUrl,
        string? preferredProviderId = null,
        string? streamQualityId = null,
        string? downloadQualityId = null,
        bool updateQualityPrefs = false)
    {
        Task.Run(() => UpdateCloudTrackingAddressAsync(
            rootId,
            relativePath,
            newSourceUrl,
            cookie,
            proxyUrl,
            preferredProviderId,
            streamQualityId,
            downloadQualityId,
            updateQualityPrefs,
            CancellationToken.None)).GetAwaiter().GetResult();
    }

    internal void CommitCloudTrackingAddressUpdate(
        Guid rootId,
        string norm,
        ICloudSourceProvider provider,
        string extractedUrl,
        RootKind newKind,
        string? resolvedRemoteId,
        string? trimmedCookie,
        string? normalizedProxy,
        string? streamQualityId,
        string? downloadQualityId,
        bool updateQualityPrefs)
    {
        string? manifestTargetDir = null;
        string? manifestRemoteId = null;
        string? manifestStreamQuality = null;
        string? manifestDownloadQuality = null;
        bool updatedRoot = false;

        lock (_libraryMutationLock)
        {
            int idx = _roots.FindIndex(r => r.Id == rootId);
            if (idx < 0) return;

            var current = _roots[idx];
            var updated = new List<LibraryRoot>(_roots);

            if (norm.Length == 0)
            {
                string? resolvedStreamQuality = updateQualityPrefs
                    ? CloudRootSyncManager.NormalizeQualityForProvider(provider, streamQualityId)
                    : CloudRootSyncManager.NormalizeQualityForProvider(provider, streamQualityId ?? current.StreamQualityId);
                string? resolvedDownloadQuality = updateQualityPrefs
                    ? CloudRootSyncManager.NormalizeQualityForProvider(provider, downloadQualityId)
                    : CloudRootSyncManager.NormalizeQualityForProvider(provider, downloadQualityId ?? current.DownloadQualityId);

                updated[idx] = current.IsCloud
                    ? current with
                    {
                        Kind = newKind,
                        Path = extractedUrl,
                        SourceUrl = extractedUrl,
                        RemoteId = resolvedRemoteId ?? current.RemoteId,
                        Cookie = trimmedCookie,
                        ProxyUrl = normalizedProxy,
                        ProviderId = provider.ProviderId,
                        StreamQualityId = resolvedStreamQuality,
                        DownloadQualityId = resolvedDownloadQuality
                    }
                    : current with
                    {
                        SourceUrl = extractedUrl,
                        RemoteId = resolvedRemoteId ?? current.RemoteId,
                        LinkedCloudKind = newKind,
                        Cookie = trimmedCookie,
                        ProxyUrl = normalizedProxy,
                        LinkedProviderId = provider.ProviderId,
                        StreamQualityId = resolvedStreamQuality,
                        DownloadQualityId = resolvedDownloadQuality
                    };

                if (current.IsLocal && _rootPaths.TryGetValue(rootId, out string? rootDiskPath))
                {
                    manifestTargetDir = rootDiskPath;
                    manifestRemoteId = resolvedRemoteId ?? current.RemoteId;
                    manifestStreamQuality = resolvedStreamQuality;
                    manifestDownloadQuality = resolvedDownloadQuality;
                }
            }
            else
            {
                var nextTracked = current.TrackedSubfolders is not null
                    ? new Dictionary<string, CloudTrackingInfo>(current.TrackedSubfolders, StringComparer.Ordinal)
                    : new Dictionary<string, CloudTrackingInfo>(StringComparer.Ordinal);
                var existing = CloudRootSyncManager.FindTrackedSubfolderEntry(nextTracked, norm);
                string key = existing?.Key ?? norm;

                string? resolvedStreamQuality = updateQualityPrefs
                    ? CloudRootSyncManager.NormalizeQualityForProvider(provider, streamQualityId)
                    : CloudRootSyncManager.NormalizeQualityForProvider(provider, streamQualityId ?? existing?.Value.StreamQualityId);
                string? resolvedDownloadQuality = updateQualityPrefs
                    ? CloudRootSyncManager.NormalizeQualityForProvider(provider, downloadQualityId)
                    : CloudRootSyncManager.NormalizeQualityForProvider(provider, downloadQualityId ?? existing?.Value.DownloadQualityId);

                nextTracked[key] = new CloudTrackingInfo(
                    sourceUrl: extractedUrl,
                    remoteId: resolvedRemoteId ?? existing?.Value.RemoteId,
                    cloudKind: newKind,
                    cookie: trimmedCookie,
                    proxyUrl: normalizedProxy,
                    lastSynced: existing?.Value.LastSynced,
                    providerId: provider.ProviderId,
                    streamQualityId: resolvedStreamQuality,
                    downloadQualityId: resolvedDownloadQuality);

                updated[idx] = current with { TrackedSubfolders = nextTracked };

                if (current.IsLocal && _rootPaths.TryGetValue(rootId, out string? rootDiskPath))
                {
                    manifestTargetDir = FolderScanner.CombinePath(rootDiskPath, norm);
                    manifestRemoteId = resolvedRemoteId ?? existing?.Value.RemoteId;
                    manifestStreamQuality = resolvedStreamQuality;
                    manifestDownloadQuality = resolvedDownloadQuality;
                }
            }

            SetRootsLocked(updated);
            updatedRoot = true;
        }

        if (!updatedRoot) return;

        if (!string.IsNullOrWhiteSpace(manifestTargetDir) && Directory.Exists(manifestTargetDir))
        {
            CloudRootSyncManager.UpdateManifestOnDisk(
                manifestTargetDir,
                extractedUrl,
                manifestRemoteId,
                newKind,
                provider.ProviderId,
                manifestStreamQuality,
                manifestDownloadQuality);
        }

        OnPropertyChanged(nameof(Roots));
        _persistence.ScheduleLibrarySave();
    }

    public CloudSyncProgress? GetCloudSyncProgress(Guid rootId) => _cloudSync.GetCloudSyncProgress(rootId);

    public void PrioritizeCloudFolder(Guid rootId, string path) => _cloudSync.PrioritizeCloudFolder(rootId, path);

    public void ProbeCloudTrackOnDemand(Track? track) => _cloudSync.ProbeCloudTrackOnDemand(track);

    public Task WaitForCloudSyncAsync(Guid rootId) => _cloudSync.WaitForCloudSyncAsync(rootId);

    public Task<LibraryRoot> AddCloudRootAsync(
        string sourceUrl,
        string? cookie = null,
        string? proxyUrl = null,
        CancellationToken ct = default,
        string? preferredProviderId = null,
        string? streamQualityId = null,
        string? downloadQualityId = null) =>
        _cloudSync.AddCloudRootAsync(sourceUrl, cookie, proxyUrl, ct, preferredProviderId, streamQualityId, downloadQualityId);

    public Task<LibraryRoot> UpdateCloudRootSourceAsync(
        Guid rootId,
        string newSourceUrl,
        string? cookie,
        string? proxyUrl,
        string? preferredProviderId = null,
        string? streamQualityId = null,
        string? downloadQualityId = null,
        bool updateQualityPrefs = true,
        CancellationToken ct = default) =>
        _cloudSync.UpdateCloudRootSourceAsync(
            rootId,
            newSourceUrl,
            cookie,
            proxyUrl,
            preferredProviderId,
            streamQualityId,
            downloadQualityId,
            updateQualityPrefs,
            ct);

    internal void AddCloudRootAndInitialTracks(LibraryRoot root, IReadOnlyList<Track> initialTracks)
    {
        lock (_libraryMutationLock)
        {
            SetRootsLocked([.. _roots, root]);
            var activeRoots = _rootSnapshot.RootsById;
            var merged = new List<Track>(_tracks.Count + initialTracks.Count);
            merged.AddRange(_tracks);
            foreach (var t in initialTracks)
            {
                if (activeRoots.TryGetValue(t.RootId, out var r) && !r.IsExcluded(t.RelativePath))
                {
                    merged.Add(TrackMetadataEditor.ApplyMetadataOverride(t, _metadataOverrides));
                }
            }
            merged.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.Title, b.Title));
            _tracks = merged;
            RebuildIndexLocked();
        }

        OnPropertyChanged(nameof(Roots));
        OnPropertyChanged(nameof(Albums));
        OnPropertyChanged(nameof(Artists));
        OnPropertyChanged(nameof(Tracks));
        _persistence.ScheduleLibrarySave();
    }

    internal LibraryRoot UpdateCloudRootQualityOnly(Guid rootId, string? streamQualityId, string? downloadQualityId)
    {
        LibraryRoot updatedNoSync;
        lock (_libraryMutationLock)
        {
            int idx = _roots.FindIndex(r => r.Id == rootId);
            if (idx < 0) throw new InvalidOperationException("Cloud folder was not found.");
            updatedNoSync = _roots[idx] with
            {
                StreamQualityId = streamQualityId,
                DownloadQualityId = downloadQualityId
            };
            var nextRoots = new List<LibraryRoot>(_roots);
            nextRoots[idx] = updatedNoSync;
            SetRootsLocked(nextRoots);
        }

        OnPropertyChanged(nameof(Roots));
        _persistence.ScheduleLibrarySave();
        return updatedNoSync;
    }

    internal bool TryReplaceRoot(Guid rootId, LibraryRoot replacement)
    {
        lock (_libraryMutationLock)
        {
            int idx = _roots.FindIndex(r => r.Id == rootId);
            if (idx < 0) return false;
            var nextRoots = new List<LibraryRoot>(_roots);
            nextRoots[idx] = replacement;
            SetRootsLocked(nextRoots);
        }

        OnPropertyChanged(nameof(Roots));
        return true;
    }

    internal void ApplyReboundCloudTracks(
        Guid rootId,
        List<Track> existingTracks,
        List<Track> syncedTracks,
        Dictionary<string, string> idMigrations,
        bool clearExistingCache)
    {
        var syncedIds = new HashSet<string>(syncedTracks.Select(t => t.Id), StringComparer.Ordinal);
        var removedIds = new HashSet<string>(StringComparer.Ordinal);
        foreach (var old in existingTracks)
        {
            if (!syncedIds.Contains(old.Id) && !idMigrations.ContainsKey(old.Id))
            {
                removedIds.Add(old.Id);
            }
        }

        bool playlistsChanged = false;
        bool favsChanged = false;

        lock (_libraryMutationLock)
        {
            if (idMigrations.Count > 0)
            {
                (playlistsChanged, favsChanged) = MigrateTrackReferencesLocked(idMigrations);
            }

            var activeRoots = _rootSnapshot.RootsById;
            var merged = _tracks.Where(t => t.RootId != rootId).ToList();
            foreach (var t in syncedTracks)
            {
                if (activeRoots.TryGetValue(t.RootId, out var r) && !r.IsExcluded(t.RelativePath))
                {
                    merged.Add(TrackMetadataEditor.ApplyMetadataOverride(t, _metadataOverrides));
                }
            }
            merged.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.Title, b.Title));
            _tracks = merged;
            RebuildIndexLocked();
        }

        if (playlistsChanged) OnPropertyChanged(nameof(Playlists));
        if (favsChanged) OnPropertyChanged(nameof(Favourites));
        if (playlistsChanged || favsChanged) _persistence.SchedulePlaylistsSave();
        if (idMigrations.Count > 0) OnTracksMigrated?.Invoke(idMigrations);

        OnPropertyChanged(nameof(Albums));
        OnPropertyChanged(nameof(Artists));
        OnPropertyChanged(nameof(Tracks));
        _persistence.ScheduleLibrarySave();

        if (removedIds.Count > 0)
        {
            Forget(removedIds);
        }

        if (clearExistingCache)
        {
            _cloudCache?.RemoveForTracks(existingTracks.Select(t => t.Id).Concat(syncedTracks.Select(t => t.Id)));
        }
        else if (removedIds.Count > 0)
        {
            _cloudCache?.RemoveForTracks(removedIds);
        }
    }

    internal void MergeCloudTracksAtomic(Guid rootId, IReadOnlyList<Track> batchTracks, bool forceNotify, bool saveNow)
    {
        bool changed = false;
        lock (_libraryMutationLock)
        {
            if (!_rootSnapshot.RootsById.TryGetValue(rootId, out var root))
            {
                return;
            }

            if (batchTracks.Count > 0)
            {
                var existingById = _index.ById;
                List<Track>? toAdd = null;
                var seenInBatch = new HashSet<string>(StringComparer.Ordinal);
                foreach (var track in batchTracks)
                {
                    if (!existingById.ContainsKey(track.Id) &&
                        seenInBatch.Add(track.Id) &&
                        !root.IsExcluded(track.RelativePath))
                    {
                        toAdd ??= new List<Track>(batchTracks.Count);
                        toAdd.Add(TrackMetadataEditor.ApplyMetadataOverride(track, _metadataOverrides));
                    }
                }

                if (toAdd is { Count: > 0 })
                {
                    var merged = new List<Track>(_tracks.Count + toAdd.Count);
                    merged.AddRange(_tracks);
                    merged.AddRange(toAdd);
                    merged.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.Title, b.Title));
                    _tracks = merged;
                    RebuildIndexLocked();
                    changed = true;
                }
            }
        }

        if (changed)
        {
            OnPropertyChanged(nameof(Albums));
            OnPropertyChanged(nameof(Artists));
            OnPropertyChanged(nameof(Tracks));
            _persistence.ScheduleLibrarySave();
        }
        else if (forceNotify)
        {
            OnPropertyChanged(nameof(Tracks));
            if (saveNow) _persistence.ScheduleLibrarySave();
        }

        if (saveNow)
        {
            _persistence.FlushLibrary();
        }
    }

    internal void UpdateCloudRootSynced(Guid rootId, string title, bool scheduleSave = false)
    {
        bool changed = false;
        lock (_libraryMutationLock)
        {
            int idx = _roots.FindIndex(r => r.Id == rootId);
            if (idx >= 0)
            {
                var updated = new List<LibraryRoot>(_roots);
                var current = updated[idx];
                updated[idx] = current with
                {
                    Name = string.IsNullOrWhiteSpace(title) ? current.Name : title,
                    LastSyncedUtc = DateTimeOffset.UtcNow
                };
                SetRootsLocked(updated);
                changed = true;
            }
        }

        if (!changed) return;
        OnPropertyChanged(nameof(Roots));
        if (scheduleSave) _persistence.ScheduleLibrarySave();
    }

    internal void NotifyFolderAdded(string folderName, IReadOnlyList<string> trackIds) =>
        OnFolderAdded?.Invoke(folderName, trackIds);

    internal void NotifyTracksChanged() => OnPropertyChanged(nameof(Tracks));

    internal void NotifyCloudSyncProgressChanged() => OnPropertyChanged(nameof(CloudSyncProgress));

    public async Task<string> CreateSubfolderAsync(Guid rootId, string parentPath, string folderName)
    {
        var snapshot = _rootSnapshot;
        var root = snapshot.GetRoot(rootId);
        if (root is null || !root.IsLocal || !snapshot.RootPaths.TryGetValue(rootId, out string? rootPath))
        {
            throw new InvalidOperationException("Cannot create a subfolder here.");
        }

        string trimmed = folderName.Trim();
        if (trimmed.Length == 0 ||
            trimmed is "." or ".." ||
            trimmed.IndexOfAny(['/', '\\', ':', '*', '?', '"', '<', '>', '|']) >= 0)
        {
            throw new ArgumentException("Enter a valid folder name.", nameof(folderName));
        }

        string normParent = LibraryRoot.NormalizeFolderPath(parentPath);
        string relPath = string.IsNullOrEmpty(normParent) ? trimmed : $"{normParent}/{trimmed}";
        string fullPath = FolderScanner.CombinePath(rootPath, relPath);
        Directory.CreateDirectory(fullPath);

        await RescanAsync();
        OnFolderAdded?.Invoke(trimmed, Array.Empty<string>());
        return relPath;
    }

    public void NotifyFolderAddedByPath(string folderPath, IReadOnlyList<string>? fallbackTrackIds = null)
    {
        if (string.IsNullOrWhiteSpace(folderPath)) return;
        string target = NormalizeDirPath(folderPath);
        string exactName = new DirectoryInfo(target).Name;
        var snapshot = _rootSnapshot;

        foreach (var root in snapshot.Roots)
        {
            if (!root.IsLocal || !snapshot.RootPaths.TryGetValue(root.Id, out string? rootPath)) continue;
            string normRoot = NormalizeDirPath(rootPath);
            if (string.Equals(target, normRoot, StringComparison.OrdinalIgnoreCase))
            {
                OnFolderAdded?.Invoke(exactName, GetTracksUnder(root.Id, string.Empty).Select(t => t.Id).ToList());
                return;
            }

            string prefix = Path.EndsInDirectorySeparator(normRoot)
                ? normRoot
                : normRoot + Path.DirectorySeparatorChar;
            if (target.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                string rel = LibraryRoot.NormalizeFolderPath(Path.GetRelativePath(normRoot, target));
                OnFolderAdded?.Invoke(exactName, GetTracksUnder(root.Id, rel).Select(t => t.Id).ToList());
                return;
            }
        }

        OnFolderAdded?.Invoke(exactName, fallbackTrackIds ?? Array.Empty<string>());
    }

    public async Task RelocateRootAsync(Guid id, string path)
    {
        if (string.IsNullOrWhiteSpace(path) || !Directory.Exists(path))
        {
            throw new DirectoryNotFoundException("That location could not be opened as a folder.");
        }

        string normalized = NormalizeDirPath(path);
        string name = new DirectoryInfo(normalized).Name;
        bool updatedAny = false;

        lock (_libraryMutationLock)
        {
            int index = _roots.FindIndex(r => r.Id == id && r.Kind == RootKind.Picked);
            if (index >= 0)
            {
                var updated = new List<LibraryRoot>(_roots);
                updated[index] = updated[index] with { Name = name, Path = normalized };
                _rootPaths[id] = normalized;
                SetRootsLocked(updated);
                updatedAny = true;
            }
        }

        if (!updatedAny) return;
        OnPropertyChanged(nameof(Roots));
        _persistence.ScheduleLibrarySave();
        await RescanAsync();
    }

    public void RemoveRoot(Guid id)
    {
        bool appFolderRemovedChanged = false;
        HashSet<string> removedIds;

        lock (_libraryMutationLock)
        {
            int index = _roots.FindIndex(r => r.Id == id);
            if (index < 0) return;

            if (_roots[index].Kind == RootKind.AppFolder)
            {
                if (!_appFolderRemovable) return;
                if (!_appFolderRemoved)
                {
                    _appFolderRemoved = true;
                    appFolderRemovedChanged = true;
                }
            }

            _rootPaths.Remove(id);
            var updatedRoots = new List<LibraryRoot>(_roots);
            updatedRoots.RemoveAt(index);
            SetRootsLocked(updatedRoots);

            removedIds = new HashSet<string>(_tracks.Where(t => t.RootId == id).Select(t => t.Id), StringComparer.Ordinal);
            RemoveFolderPrefsForRootLocked(id);
            if (removedIds.Count > 0)
            {
                _tracks = _tracks.Where(t => t.RootId != id).ToList();
                RebuildIndexLocked();
            }
        }

        _cloudSync.CancelCloudSync(id);

        if (appFolderRemovedChanged) OnPropertyChanged(nameof(AppFolderRemoved));
        OnPropertyChanged(nameof(Roots));

        if (removedIds.Count > 0)
        {
            OnPropertyChanged(nameof(Albums));
            OnPropertyChanged(nameof(Artists));
            OnPropertyChanged(nameof(Tracks));
            Forget(removedIds);
            _cloudCache?.RemoveForTracks(removedIds);
        }

        _persistence.ScheduleLibrarySave();
    }

    public void RemoveSubfolder(Guid rootId, string path)
    {
        string norm = LibraryRoot.NormalizeFolderPath(path);
        if (norm.Length == 0) return;

        HashSet<string> removedIds;
        HashSet<string>? keepKeys = null;

        lock (_libraryMutationLock)
        {
            int index = _roots.FindIndex(r => r.Id == rootId);
            if (index < 0) return;

            var currentExcluded = (_roots[index].ExcludedPaths ?? Array.Empty<string>())
                .Select(LibraryRoot.NormalizeFolderPath)
                .Where(p => p.Length > 0)
                .ToList();

            bool alreadyCovered = currentExcluded.Any(ex =>
                string.Equals(norm, ex, StringComparison.Ordinal) ||
                norm.StartsWith(ex + "/", StringComparison.Ordinal));

            var nextExcluded = currentExcluded;
            if (!alreadyCovered)
            {
                nextExcluded = currentExcluded
                    .Where(ex => !ex.StartsWith(norm + "/", StringComparison.Ordinal))
                    .Append(norm)
                    .OrderBy(p => p, StringComparer.Ordinal)
                    .ToList();
            }

            var updatedRoots = new List<LibraryRoot>(_roots);
            updatedRoots[index] = updatedRoots[index] with { ExcludedPaths = nextExcluded };
            SetRootsLocked(updatedRoots);

            removedIds = new HashSet<string>(_tracks
                .Where(t => t.RootId == rootId && LibraryRoot.FolderContains(norm, t.RelativePath))
                .Select(t => t.Id), StringComparer.Ordinal);

            if (removedIds.Count > 0)
            {
                _tracks = _tracks.Where(t => !removedIds.Contains(t.Id)).ToList();
                RebuildIndexLocked();
                keepKeys = new HashSet<string>(_tracks.Select(t => t.ArtworkKey).Where(k => k is not null)!);
            }
        }

        OnPropertyChanged(nameof(Roots));

        if (removedIds.Count > 0)
        {
            OnPropertyChanged(nameof(Albums));
            OnPropertyChanged(nameof(Artists));
            OnPropertyChanged(nameof(Tracks));
            Forget(removedIds);
            _cloudCache?.RemoveForTracks(removedIds);
            var keysToKeep = keepKeys!;
            _ = Task.Run(() => Artwork.Prune(keysToKeep));
        }

        _persistence.ScheduleLibrarySave();
    }

    public void RemoveTrackFromLibrary(string trackId)
    {
        if (string.IsNullOrWhiteSpace(trackId)) return;
        var track = GetTrack(trackId);
        if (track is null || track.IsEphemeral || Track.HasEphemeralIdPrefix(track.Id)) return;

        string normRel = LibraryRoot.NormalizeFolderPath(track.RelativePath);
        bool rootsChanged = false;
        HashSet<string> keepKeys;

        lock (_libraryMutationLock)
        {
            int rootIndex = _roots.FindIndex(r => r.Id == track.RootId);
            if (rootIndex >= 0 && normRel.Length > 0)
            {
                var currentExcluded = (_roots[rootIndex].ExcludedPaths ?? Array.Empty<string>())
                    .Select(LibraryRoot.NormalizeFolderPath)
                    .Where(p => p.Length > 0)
                    .ToList();

                bool alreadyCovered = currentExcluded.Any(ex =>
                    string.Equals(normRel, ex, StringComparison.Ordinal) ||
                    normRel.StartsWith(ex + "/", StringComparison.Ordinal));

                if (!alreadyCovered)
                {
                    var nextExcluded = currentExcluded
                        .Append(normRel)
                        .OrderBy(p => p, StringComparer.Ordinal)
                        .ToList();
                    var updatedRoots = new List<LibraryRoot>(_roots);
                    updatedRoots[rootIndex] = updatedRoots[rootIndex] with { ExcludedPaths = nextExcluded };
                    SetRootsLocked(updatedRoots);
                    rootsChanged = true;
                }
            }

            _tracks = _tracks.Where(t => !string.Equals(t.Id, track.Id, StringComparison.Ordinal)).ToList();
            RebuildIndexLocked();
            keepKeys = new HashSet<string>(_tracks.Select(t => t.ArtworkKey).Where(k => k is not null)!);
        }

        if (rootsChanged) OnPropertyChanged(nameof(Roots));
        OnPropertyChanged(nameof(Albums));
        OnPropertyChanged(nameof(Artists));
        OnPropertyChanged(nameof(Tracks));

        var removedIds = new HashSet<string>(StringComparer.Ordinal) { track.Id };
        Forget(removedIds);
        _cloudCache?.RemoveForTracks(removedIds);
        _ = Task.Run(() => Artwork.Prune(keepKeys));
        _persistence.ScheduleLibrarySave();
    }

    public void DeleteTrackFile(string trackId)
    {
        var track = GetTrack(trackId);
        if (track is null || track.IsEphemeral || Track.HasEphemeralIdPrefix(track.Id) || track.IsCloud)
        {
            throw new InvalidOperationException("Only local library tracks can be deleted from disk.");
        }

        string? filePath = GetFilePath(track);
        if (string.IsNullOrWhiteSpace(filePath))
        {
            throw new InvalidOperationException("Could not resolve the local file path for this song.");
        }

        var ids = new HashSet<string>(StringComparer.Ordinal) { track.Id };
        OnBeforeDeletingTracks?.Invoke(ids);

        // Move to Recycle Bin first; if it fails, throw and leave library state intact.
        FileDeletionHelper.MoveToRecycleBin(filePath);

        HashSet<string> keepKeys;
        lock (_libraryMutationLock)
        {
            _tracks = _tracks.Where(t => !string.Equals(t.Id, track.Id, StringComparison.Ordinal)).ToList();
            RebuildIndexLocked();
            keepKeys = new HashSet<string>(_tracks.Select(t => t.ArtworkKey).Where(k => k is not null)!);
        }

        OnPropertyChanged(nameof(Albums));
        OnPropertyChanged(nameof(Artists));
        OnPropertyChanged(nameof(Tracks));
        Forget(ids);
        _ = Task.Run(() => Artwork.Prune(keepKeys));
        _persistence.ScheduleLibrarySave();
    }

    public void DeleteFolderFiles(Guid rootId, string relativePath)
    {
        var snapshot = _rootSnapshot;
        var root = snapshot.GetRoot(rootId);
        if (root is null || !root.IsLocal || !snapshot.RootPaths.TryGetValue(rootId, out string? rootPath))
        {
            throw new InvalidOperationException("Only available local folders can be deleted from disk.");
        }

        string norm = LibraryRoot.NormalizeFolderPath(relativePath);
        if (root.Kind == RootKind.AppFolder && string.IsNullOrEmpty(norm))
        {
            throw new InvalidOperationException("Cannot delete the default Music Folder from disk.");
        }

        string targetPath = string.IsNullOrEmpty(norm)
            ? rootPath
            : FolderScanner.CombinePath(rootPath, norm);

        var currentTracks = _index.Tracks;
        var affectedIds = string.IsNullOrEmpty(norm)
            ? new HashSet<string>(currentTracks.Where(t => t.RootId == rootId).Select(t => t.Id), StringComparer.Ordinal)
            : new HashSet<string>(currentTracks
                .Where(t => t.RootId == rootId && LibraryRoot.FolderContains(norm, t.RelativePath))
                .Select(t => t.Id), StringComparer.Ordinal);

        if (affectedIds.Count > 0)
        {
            OnBeforeDeletingTracks?.Invoke(affectedIds);
        }

        // Move folder to Recycle Bin first; if it fails, throw and leave library state intact.
        FileDeletionHelper.MoveToRecycleBin(targetPath);

        if (string.IsNullOrEmpty(norm))
        {
            RemoveRoot(rootId);
            var keepAll = new HashSet<string>(_index.Tracks.Select(t => t.ArtworkKey).Where(k => k is not null)!);
            _ = Task.Run(() => Artwork.Prune(keepAll));
            return;
        }

        bool rootsChanged = false;
        HashSet<string>? keepKeys = null;

        lock (_libraryMutationLock)
        {
            int index = _roots.FindIndex(r => r.Id == rootId);
            if (index >= 0)
            {
                var currentRoot = _roots[index];
                var nextExcluded = currentRoot.ExcludedPaths?
                    .Select(LibraryRoot.NormalizeFolderPath)
                    .Where(ex => ex.Length > 0 && !string.Equals(ex, norm, StringComparison.Ordinal) && !ex.StartsWith(norm + "/", StringComparison.Ordinal))
                    .ToList();

                Dictionary<string, CloudTrackingInfo>? nextTracked = null;
                if (currentRoot.TrackedSubfolders is { Count: > 0 })
                {
                    nextTracked = new Dictionary<string, CloudTrackingInfo>(StringComparer.Ordinal);
                    foreach (var kvp in currentRoot.TrackedSubfolders)
                    {
                        string keyNorm = LibraryRoot.NormalizeFolderPath(kvp.Key);
                        if (!string.Equals(keyNorm, norm, StringComparison.Ordinal) &&
                            !keyNorm.StartsWith(norm + "/", StringComparison.Ordinal))
                        {
                            nextTracked[kvp.Key] = kvp.Value;
                        }
                    }
                    if (nextTracked.Count == 0) nextTracked = null;
                }

                var updatedRoots = new List<LibraryRoot>(_roots);
                updatedRoots[index] = currentRoot with
                {
                    ExcludedPaths = nextExcluded is { Count: > 0 } ? nextExcluded : null,
                    TrackedSubfolders = nextTracked
                };
                SetRootsLocked(updatedRoots);
                rootsChanged = true;
            }

            string prefPrefix = $"{rootId:D}:{norm}";
            bool prefsRemoved = false;
            foreach (string key in _folderPrefs.Keys
                .Where(k => string.Equals(k, prefPrefix, StringComparison.OrdinalIgnoreCase) ||
                            k.StartsWith(prefPrefix + "/", StringComparison.OrdinalIgnoreCase))
                .ToList())
            {
                _folderPrefs.Remove(key);
                prefsRemoved = true;
            }
            if (prefsRemoved) RefreshFolderPrefsSnapshotLocked();

            if (affectedIds.Count > 0)
            {
                _tracks = _tracks.Where(t => !affectedIds.Contains(t.Id)).ToList();
                RebuildIndexLocked();
                keepKeys = new HashSet<string>(_tracks.Select(t => t.ArtworkKey).Where(k => k is not null)!);
            }
        }

        if (rootsChanged) OnPropertyChanged(nameof(Roots));

        if (affectedIds.Count > 0)
        {
            OnPropertyChanged(nameof(Albums));
            OnPropertyChanged(nameof(Artists));
            OnPropertyChanged(nameof(Tracks));
            Forget(affectedIds);
            var keysToKeep = keepKeys!;
            _ = Task.Run(() => Artwork.Prune(keysToKeep));
        }

        _persistence.ScheduleLibrarySave();
    }

    public async Task RestoreExcludedFoldersAsync(Guid rootId)
    {
        bool changed = false;
        lock (_libraryMutationLock)
        {
            int index = _roots.FindIndex(r => r.Id == rootId);
            if (index >= 0 && (_roots[index].ExcludedPaths?.Count ?? 0) > 0)
            {
                var updatedRoots = new List<LibraryRoot>(_roots);
                updatedRoots[index] = updatedRoots[index] with { ExcludedPaths = null };
                SetRootsLocked(updatedRoots);
                changed = true;
            }
        }

        if (!changed) return;
        OnPropertyChanged(nameof(Roots));
        _persistence.ScheduleLibrarySave();
        await RescanAsync();
    }

    public async Task RestoreAppFolderAsync()
    {
        bool changed = false;
        lock (_libraryMutationLock)
        {
            if (!_appFolderRemoved) return;
            _appFolderRemoved = false;
            _rootPaths[LibraryRoot.AppFolderId] = _musicDirectory;
            SetRootsLocked([CreateAppFolderRoot(), .. _roots]);
            changed = true;
        }

        if (!changed) return;
        OnPropertyChanged(nameof(AppFolderRemoved));
        OnPropertyChanged(nameof(Roots));
        _persistence.ScheduleLibrarySave();
        await RescanAsync();
    }

    // MARK: Scanning

    public async Task RescanAsync()
    {
        Task scanTask;
        bool started = false;
        TaskCompletionSource? startGate = null;

        lock (_scanControlLock)
        {
            if (_isScanning && _activeScanTask is not null)
            {
                _rescanRequested = true;
                scanTask = _activeScanTask;
            }
            else
            {
                _isScanning = true;
                _rescanRequested = false;
                started = true;
                startGate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                var gate = startGate;
                _activeScanTask = Task.Run(async () =>
                {
                    await gate.Task.ConfigureAwait(false);
                    await RunScanLoopAsync().ConfigureAwait(false);
                });
                scanTask = _activeScanTask;
            }
        }

        if (started)
        {
            MetadataProber.ClearFailedCache();
            OnPropertyChanged(nameof(IsScanning));
            startGate!.TrySetResult();
        }

        await scanTask;
    }

    private async Task RunScanLoopAsync()
    {
        try
        {
            while (true)
            {
                lock (_scanControlLock)
                {
                    _rescanRequested = false;
                }

                await ScanOnceAsync();

                lock (_scanControlLock)
                {
                    if (!_rescanRequested)
                    {
                        break;
                    }
                }
            }
        }
        finally
        {
            lock (_scanControlLock)
            {
                _activeScanTask = null;
                _isScanning = false;
            }
            OnPropertyChanged(nameof(IsScanning));
        }
    }

    private async Task ScanOnceAsync()
    {
        ScanDone = 0;
        ScanTotal = 0;

        // Refresh availability of picked roots (off-lock Directory.Exists, then commit under lock).
        var pickedRoots = _rootSnapshot.Roots.Where(r => r.Kind == RootKind.Picked).ToList();
        var existingRootPaths = _rootSnapshot.RootPaths;
        var availabilityUpdates = await Task.Run(() =>
        {
            var updates = new List<(Guid RootId, string? NewPath)>();
            foreach (var root in pickedRoots)
            {
                if (existingRootPaths.TryGetValue(root.Id, out string? existingPath))
                {
                    if (!Directory.Exists(existingPath))
                    {
                        updates.Add((root.Id, null));
                    }
                }
                else if (!string.IsNullOrWhiteSpace(root.Path) && Directory.Exists(root.Path))
                {
                    updates.Add((root.Id, root.Path));
                }
            }
            return updates;
        });

        bool rootsAvailabilityChanged = false;
        if (availabilityUpdates.Count > 0)
        {
            lock (_libraryMutationLock)
            {
                foreach (var (rootId, newPath) in availabilityUpdates)
                {
                    if (newPath is null)
                    {
                        if (_rootPaths.Remove(rootId)) rootsAvailabilityChanged = true;
                    }
                    else if (_roots.Any(r => r.Id == rootId))
                    {
                        _rootPaths[rootId] = newPath;
                        rootsAvailabilityChanged = true;
                    }
                }
                if (rootsAvailabilityChanged)
                {
                    RefreshRootSnapshotLocked();
                }
            }
            if (rootsAvailabilityChanged)
            {
                OnPropertyChanged(nameof(Roots));
            }
        }

        // Capture immutable scan inputs under _libraryMutationLock.
        List<LocalRootScanInput> localInputs;
        List<LibraryRoot> cloudRoots;
        List<Track> snapshotTracks;
        Dictionary<string, TrackMetadataOverride> overridesSnapshot;
        bool reread;

        lock (_libraryMutationLock)
        {
            snapshotTracks = new List<Track>(_tracks);
            overridesSnapshot = new Dictionary<string, TrackMetadataOverride>(_metadataOverrides, StringComparer.Ordinal);
            reread = _rereadAll;

            var tracksByRoot = new Dictionary<Guid, List<Track>>();
            foreach (var t in snapshotTracks)
            {
                if (!tracksByRoot.TryGetValue(t.RootId, out var list))
                {
                    list = new List<Track>();
                    tracksByRoot[t.RootId] = list;
                }
                list.Add(t);
            }

            localInputs = new List<LocalRootScanInput>();
            cloudRoots = new List<LibraryRoot>();
            foreach (var root in _roots)
            {
                if (root.IsCloud)
                {
                    cloudRoots.Add(root);
                }
                else if (_rootPaths.TryGetValue(root.Id, out string? rootPath))
                {
                    tracksByRoot.TryGetValue(root.Id, out var existing);
                    localInputs.Add(new LocalRootScanInput(root, rootPath, existing ?? (IReadOnlyList<Track>)Array.Empty<Track>()));
                }
            }
        }

        // Phase 1: Local scan off UI thread (FolderScanner + FindSiblingCoverPath + parallel TagLib read).
        var localResult = await _localScanner.ScanAsync(
            localInputs,
            overridesSnapshot,
            reread,
            onProgress: (done, total) =>
            {
                ScanTotal = total;
                ScanDone = done;
            },
            onIntermediateBatch: MergeIntermediateLocalBatch);

        // Phase 2: Cloud roots scan.
        var cloudOutcomes = await _cloudSync.SyncCloudRootsForScanAsync(cloudRoots, snapshotTracks);

        // Phase 3: Single atomic per-root merge under _libraryMutationLock (preserving concurrent edits!).
        var allRemoved = new HashSet<string>(StringComparer.Ordinal);
        var allIdMigrations = new Dictionary<string, string>(StringComparer.Ordinal);
        bool trackedSubfoldersChanged = false;
        bool cloudSynced = false;
        bool playlistsChanged = false;
        bool favsChanged = false;
        bool publishChanged;
        List<Track> finalTracksSnapshot;
        HashSet<string> keepArtworkKeys;

        lock (_libraryMutationLock)
        {
            var scannedLocalByRoot = new Dictionary<Guid, LocalRootScanOutcome>();
            foreach (var outcome in localResult.Outcomes)
            {
                if (!outcome.WasUnreachable)
                {
                    scannedLocalByRoot[outcome.RootId] = outcome;
                    if (SyncTrackedSubfoldersFromManifestsLocked(outcome.RootId, outcome.Manifests))
                    {
                        trackedSubfoldersChanged = true;
                    }
                    foreach (string removedId in outcome.RemovedTrackIds)
                    {
                        allRemoved.Add(removedId);
                    }
                }
            }

            var syncedCloudByRoot = new Dictionary<Guid, CloudRootScanOutcome>();
            foreach (var outcome in cloudOutcomes)
            {
                syncedCloudByRoot[outcome.RootId] = outcome;
                if (outcome.Synced)
                {
                    cloudSynced = true;
                    if (!string.IsNullOrWhiteSpace(outcome.UpdatedTitle))
                    {
                        UpdateCloudRootSyncedLocked(outcome.RootId, outcome.UpdatedTitle);
                    }
                }
                foreach (var kvp in outcome.IdMigrations)
                {
                    allIdMigrations[kvp.Key] = kvp.Value;
                }
                foreach (string removedId in outcome.RemovedIds)
                {
                    allRemoved.Add(removedId);
                }
            }

            if (allIdMigrations.Count > 0)
            {
                (playlistsChanged, favsChanged) = MigrateTrackReferencesLocked(allIdMigrations);
            }

            // Atomic merge: keep live tracks for any root NOT replaced by this scan (e.g., concurrent AddRootAsync,
            // unreachable roots, or active progressive cloud syncs), and replace only scanned roots with fresh tracks
            // re-applying CURRENT _metadataOverrides!
            var activeRoots = _rootSnapshot.RootsById;
            var merged = new List<Track>(_tracks.Count);

            foreach (var existingTrack in _tracks)
            {
                if (scannedLocalByRoot.ContainsKey(existingTrack.RootId) ||
                    syncedCloudByRoot.ContainsKey(existingTrack.RootId))
                {
                    continue;
                }
                if (activeRoots.TryGetValue(existingTrack.RootId, out var r) && !r.IsExcluded(existingTrack.RelativePath))
                {
                    merged.Add(existingTrack);
                }
            }

            foreach (var kvp in scannedLocalByRoot)
            {
                if (!activeRoots.TryGetValue(kvp.Key, out var root)) continue;
                foreach (var track in kvp.Value.ScannedTracks)
                {
                    if (!root.IsExcluded(track.RelativePath))
                    {
                        merged.Add(TrackMetadataEditor.ApplyMetadataOverride(track, _metadataOverrides));
                    }
                }
            }

            foreach (var kvp in syncedCloudByRoot)
            {
                if (!activeRoots.TryGetValue(kvp.Key, out var root)) continue;
                foreach (var track in kvp.Value.Tracks)
                {
                    if (!root.IsExcluded(track.RelativePath))
                    {
                        merged.Add(TrackMetadataEditor.ApplyMetadataOverride(track, _metadataOverrides));
                    }
                }
            }

            var finalTrackIds = new HashSet<string>(merged.Select(t => t.Id), StringComparer.Ordinal);
            allRemoved.RemoveWhere(id => finalTrackIds.Contains(id));

            if (reread) _rereadAll = false;

            publishChanged = !(localResult.PendingCount == 0 &&
                               allRemoved.Count == 0 &&
                               !cloudSynced &&
                               !trackedSubfoldersChanged &&
                               allIdMigrations.Count == 0 &&
                               merged.Count == _tracks.Count);

            if (publishChanged)
            {
                merged.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.Title, b.Title));
                _tracks = merged;
                RebuildIndexLocked();
            }

            finalTracksSnapshot = new List<Track>(_tracks);
            keepArtworkKeys = new HashSet<string>(
                _tracks.Select(t => t.ArtworkKey)
                    .Concat(_metadataOverrides.Values.Select(o => o.ArtworkKey))
                    .Where(k => k is not null)!);
        }

        if (trackedSubfoldersChanged || cloudSynced)
        {
            OnPropertyChanged(nameof(Roots));
        }
        if (playlistsChanged) OnPropertyChanged(nameof(Playlists));
        if (favsChanged) OnPropertyChanged(nameof(Favourites));
        if (playlistsChanged || favsChanged) _persistence.SchedulePlaylistsSave();
        if (allIdMigrations.Count > 0) OnTracksMigrated?.Invoke(allIdMigrations);

        if (!publishChanged)
        {
            if (reread) _persistence.ScheduleLibrarySave();
            _cloudSync.EnqueueCloudMetadataProbingForRoots(finalTracksSnapshot);
            return;
        }

        OnPropertyChanged(nameof(Albums));
        OnPropertyChanged(nameof(Artists));
        OnPropertyChanged(nameof(Tracks));
        _persistence.ScheduleLibrarySave();

        if (allRemoved.Count > 0)
        {
            Forget(allRemoved);
            _cloudCache?.RemoveForTracks(allRemoved);
        }

        await Task.Run(() => Artwork.Prune(keepArtworkKeys));
        _cloudSync.EnqueueCloudMetadataProbingForRoots(finalTracksSnapshot);
    }

    private void MergeIntermediateLocalBatch(IReadOnlyDictionary<Guid, List<Track>> batchByRoot)
    {
        if (batchByRoot.Count == 0) return;

        lock (_libraryMutationLock)
        {
            var activeRoots = _rootSnapshot.RootsById;
            var merged = new List<Track>(_tracks.Count);

            foreach (var existingTrack in _tracks)
            {
                if (batchByRoot.ContainsKey(existingTrack.RootId)) continue;
                if (activeRoots.TryGetValue(existingTrack.RootId, out var r) && !r.IsExcluded(existingTrack.RelativePath))
                {
                    merged.Add(existingTrack);
                }
            }

            foreach (var kvp in batchByRoot)
            {
                if (!activeRoots.TryGetValue(kvp.Key, out var root)) continue;
                foreach (var track in kvp.Value)
                {
                    if (!root.IsExcluded(track.RelativePath))
                    {
                        merged.Add(TrackMetadataEditor.ApplyMetadataOverride(track, _metadataOverrides));
                    }
                }
            }

            merged.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.Title, b.Title));
            _tracks = merged;
            RebuildIndexLocked();
        }

        // Intermediate batch publish: UI updates only, saveToDisk: false.
        OnPropertyChanged(nameof(Albums));
        OnPropertyChanged(nameof(Artists));
        OnPropertyChanged(nameof(Tracks));
    }

    private bool SyncTrackedSubfoldersFromManifestsLocked(
        Guid rootId,
        IReadOnlyList<(string RelativeFolder, CloudFolderManifest Manifest)> manifests)
    {
        int idx = _roots.FindIndex(r => r.Id == rootId);
        if (idx < 0) return false;
        var root = _roots[idx];

        var nextTracked = new Dictionary<string, CloudTrackingInfo>(StringComparer.Ordinal);
        foreach (var (normRel, manifest) in manifests)
        {
            if (normRel.Length == 0 || root.IsExcluded(normRel)) continue;

            string sourceUrl = manifest.SourceUrl.Trim();
            var (resolvedKind, resolvedProviderId) = _cloudSync.ResolveCloudFromManifest(manifest, sourceUrl);
            if (resolvedKind is not { } cloudKind) continue;

            var existingEntry = CloudRootSyncManager.FindTrackedSubfolderEntry(root.TrackedSubfolders, normRel)?.Value;
            nextTracked[normRel] = new CloudTrackingInfo(
                sourceUrl: sourceUrl,
                remoteId: manifest.RemoteId ?? existingEntry?.RemoteId,
                cloudKind: cloudKind,
                cookie: existingEntry?.Cookie,
                proxyUrl: existingEntry?.ProxyUrl,
                lastSynced: manifest.LastSyncedUtc,
                providerId: resolvedProviderId ?? existingEntry?.ProviderId,
                streamQualityId: manifest.StreamQualityId ?? existingEntry?.StreamQualityId,
                downloadQualityId: manifest.DownloadQualityId ?? existingEntry?.DownloadQualityId);
        }

        var normalizedNext = nextTracked.Count > 0 ? nextTracked : null;
        if (CloudRootSyncManager.AreTrackedSubfoldersEqual(root.TrackedSubfolders, normalizedNext))
        {
            return false;
        }

        var updated = new List<LibraryRoot>(_roots);
        updated[idx] = root with { TrackedSubfolders = normalizedNext };
        SetRootsLocked(updated);
        return true;
    }

    private void UpdateCloudRootSyncedLocked(Guid rootId, string title)
    {
        int idx = _roots.FindIndex(r => r.Id == rootId);
        if (idx < 0) return;
        var updated = new List<LibraryRoot>(_roots);
        var current = updated[idx];
        updated[idx] = current with
        {
            Name = string.IsNullOrWhiteSpace(title) ? current.Name : title,
            LastSyncedUtc = DateTimeOffset.UtcNow
        };
        SetRootsLocked(updated);
    }

    private (bool PlaylistsChanged, bool FavouritesChanged) MigrateTrackReferencesLocked(
        IReadOnlyDictionary<string, string> idMigrations)
    {
        if (idMigrations.Count == 0) return (false, false);

        var (playlistsChanged, favsChanged) = _playlistsStore.MigrateTrackReferencesLocked(idMigrations);

        foreach (var kvp in idMigrations)
        {
            if (_metadataOverrides.Remove(kvp.Key, out var ov))
            {
                _metadataOverrides[kvp.Value] = ov;
            }
        }

        bool folderPrefsChanged = false;
        foreach (string key in _folderPrefs.Keys.ToList())
        {
            var prefs = _folderPrefs[key];
            if (prefs.CustomTrackOrder is not { Count: > 0 } order) continue;
            bool orderChanged = false;
            var nextOrder = new List<string>(order.Count);
            foreach (string id in order)
            {
                if (idMigrations.TryGetValue(id, out string? replacement))
                {
                    nextOrder.Add(replacement);
                    orderChanged = true;
                }
                else
                {
                    nextOrder.Add(id);
                }
            }
            if (orderChanged)
            {
                _folderPrefs[key] = prefs with { CustomTrackOrder = nextOrder };
                folderPrefsChanged = true;
            }
        }
        if (folderPrefsChanged) RefreshFolderPrefsSnapshotLocked();

        return (playlistsChanged, favsChanged);
    }

    // MARK: Cloud metadata enrichment & track metadata editing

    internal static bool IsGoogleDriveTrack(Track track) => CloudRootSyncManager.IsGoogleDriveTrack(track);

    internal bool IsFileEmbeddedTrack(Track track) => _cloudSync.IsFileEmbeddedTrack(track);

    internal bool NeedsCloudMetadataEnrichment(Track track) => _cloudSync.NeedsCloudMetadataEnrichment(track);

    internal Task<(TrackMetadata Meta, string? ArtworkKey)?> ReadCloudEnrichmentAsync(
        Track track,
        string filePath,
        CancellationToken ct = default) =>
        _cloudSync.ReadCloudEnrichmentAsync(track, filePath, ct);

    public async Task<Track?> EnrichCloudTrackFromFileAsync(
        string trackId,
        string filePath,
        CancellationToken ct = default)
    {
        var track = GetTrack(trackId);
        if (track is null || !track.IsCloud || !NeedsCloudMetadataEnrichment(track))
        {
            return null;
        }

        var enrichment = await _cloudSync.ReadCloudEnrichmentAsync(track, filePath, ct).ConfigureAwait(false);
        if (enrichment is null)
        {
            return null;
        }

        return ApplyCloudEnrichment(trackId, enrichment.Value.Meta, enrichment.Value.ArtworkKey, CloudRootSyncManager.TryGetFileLength(filePath));
    }

    internal Track? ApplyCloudEnrichment(
        string trackId,
        TrackMetadata meta,
        string? artKey,
        long? remoteFileSize = null,
        bool deferIndexAndSave = false)
    {
        Track? enriched;
        bool updated = false;

        lock (_libraryMutationLock)
        {
            int idx = _tracks.FindIndex(t => t.Id == trackId);
            if (idx < 0) return null;

            var current = _tracks[idx];
            if (!current.IsCloud) return null;

            enriched = _cloudSync.ApplyCloudEnrichmentToTrack(current, meta, artKey, remoteFileSize, _metadataOverrides);
            if (Equals(enriched, current)) return current;

            var nextTracks = new List<Track>(_tracks);
            nextTracks[idx] = enriched;
            if (!deferIndexAndSave)
            {
                nextTracks.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.Title, b.Title));
                _tracks = nextTracks;
                RebuildIndexLocked();
            }
            else
            {
                _tracks = nextTracks;
                _pendingEnrichedById[trackId] = enriched;
            }
            updated = true;
        }

        if (!updated) return null;

        if (!deferIndexAndSave)
        {
            OnPropertyChanged(nameof(Albums));
            OnPropertyChanged(nameof(Artists));
            OnPropertyChanged(nameof(Tracks));
            _persistence.ScheduleLibrarySave();
        }
        else
        {
            ScheduleEnrichmentPublish();
        }

        TrackUpdated?.Invoke(enriched);
        return enriched;
    }

    internal TrackMetadataOverride? GetMetadataOverride(string trackId)
    {
        if (string.IsNullOrWhiteSpace(trackId)) return null;
        lock (_libraryMutationLock)
        {
            return _metadataOverrides.TryGetValue(trackId, out var ov) ? ov : null;
        }
    }

    internal Dictionary<string, TrackMetadataOverride> GetMetadataOverridesSnapshot()
    {
        lock (_libraryMutationLock)
        {
            return new Dictionary<string, TrackMetadataOverride>(_metadataOverrides, StringComparer.Ordinal);
        }
    }

    internal Track ApplyCurrentMetadataOverride(Track track)
    {
        lock (_libraryMutationLock)
        {
            return TrackMetadataEditor.ApplyMetadataOverride(track, _metadataOverrides);
        }
    }

    private List<Track> CommitTrackMetadataEdits(
        Dictionary<string, (TrackMetadataOverride Override, Func<Track, Track> ApplyToCurrent)> edits)
    {
        var committed = new List<Track>(edits.Count);
        lock (_libraryMutationLock)
        {
            var nextTracks = new List<Track>(_tracks.Count);
            foreach (var t in _tracks)
            {
                if (edits.TryGetValue(t.Id, out var edit))
                {
                    _metadataOverrides[t.Id] = edit.Override;
                    var updated = edit.ApplyToCurrent(t);
                    nextTracks.Add(updated);
                    committed.Add(updated);
                }
                else
                {
                    nextTracks.Add(t);
                }
            }

            if (committed.Count == 0)
            {
                return committed;
            }

            nextTracks.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.Title, b.Title));
            _tracks = nextTracks;
            RebuildIndexLocked();
        }

        OnPropertyChanged(nameof(Albums));
        OnPropertyChanged(nameof(Artists));
        OnPropertyChanged(nameof(Tracks));
        _persistence.ScheduleLibrarySave();
        return committed;
    }

    public Task<int> BatchUpdateTrackMetadataAsync(
        IEnumerable<string> trackIds,
        string? artist,
        string? album) =>
        BatchUpdateTrackMetadataAsync(trackIds, artist, album, CancellationToken.None);

    public Task<int> BatchUpdateTrackMetadataAsync(
        IEnumerable<string> trackIds,
        string? artist,
        string? album,
        CancellationToken ct) =>
        _metadataEditor.BatchUpdateTrackMetadataAsync(trackIds, artist, album, GetMetadataOverride, ct);

    public Task<Track?> UpdateTrackMetadataAsync(
        string trackId,
        string title,
        string artist,
        string album,
        string? genre,
        byte[]? newArtworkBytes = null,
        CancellationToken ct = default) =>
        _metadataEditor.UpdateTrackMetadataAsync(trackId, title, artist, album, genre, newArtworkBytes, ct);

    private void Forget(ISet<string> ids)
    {
        if (ids.Count == 0) return;

        bool folderPrefsChanged = false;
        lock (_libraryMutationLock)
        {
            _playlistsStore.ForgetLocked(ids);

            foreach (var key in _folderPrefs.Keys.ToList())
            {
                var prefs = _folderPrefs[key];
                if (prefs.CustomTrackOrder is { Count: > 0 } order && order.Any(ids.Contains))
                {
                    _folderPrefs[key] = prefs with { CustomTrackOrder = order.Where(id => !ids.Contains(id)).ToList() };
                    folderPrefsChanged = true;
                }
            }
            if (folderPrefsChanged) RefreshFolderPrefsSnapshotLocked();

            foreach (string id in ids)
            {
                _metadataOverrides.Remove(id);
            }
        }

        OnPropertyChanged(nameof(Playlists));
        OnPropertyChanged(nameof(Favourites));
        _persistence.SchedulePlaylistsSave();
        if (folderPrefsChanged) _persistence.ScheduleLibrarySave();
        OnTracksRemoved?.Invoke(ids);
    }

    private void RemoveFolderPrefsForRootLocked(Guid rootId)
    {
        string prefix = $"{rootId:D}:";
        bool removed = false;
        foreach (string key in _folderPrefs.Keys.Where(k => k.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)).ToList())
        {
            _folderPrefs.Remove(key);
            removed = true;
        }
        if (removed) RefreshFolderPrefsSnapshotLocked();
    }

    // MARK: Lookup & Queries (lock-free via volatile LibraryIndex / RootSnapshot)

    public Track? GetTrack(string id)
    {
        if (string.IsNullOrEmpty(id)) return null;
        if (!_pendingEnrichedById.IsEmpty && _pendingEnrichedById.TryGetValue(id, out var pending)) return pending;
        if (_index.GetTrack(id) is { } track) return track;
        lock (_ephemeralLock)
        {
            return _ephemeralTracks.TryGetValue(id, out var eph) ? eph : null;
        }
    }

    public IReadOnlyList<Track> GetTracks(IEnumerable<string> ids)
    {
        var list = new List<Track>();
        foreach (string id in ids)
        {
            if (GetTrack(id) is { } track) list.Add(track);
        }
        return list;
    }

    public bool IsEphemeralTrack(string id)
    {
        if (string.IsNullOrEmpty(id)) return false;
        lock (_ephemeralLock)
        {
            return _ephemeralTracks.ContainsKey(id);
        }
    }

    public int EphemeralTrackCount
    {
        get
        {
            lock (_ephemeralLock)
            {
                return _ephemeralTracks.Count;
            }
        }
    }

    public void RegisterEphemeralTrack(Track track)
    {
        ArgumentNullException.ThrowIfNull(track);
        RegisterEphemeralTracks([track]);
    }

    public void RegisterEphemeralTracks(IEnumerable<Track> tracks)
    {
        ArgumentNullException.ThrowIfNull(tracks);
        bool changed = false;
        lock (_ephemeralLock)
        {
            foreach (var track in tracks)
            {
                if (track is null || string.IsNullOrWhiteSpace(track.Id)) continue;
                var normalized = track.IsEphemeral ? track : track with { IsEphemeral = true };
                if (!_ephemeralTracks.TryGetValue(normalized.Id, out var existing) || !Equals(existing, normalized))
                {
                    _ephemeralTracks[normalized.Id] = normalized;
                    changed = true;
                }
            }
        }
        if (changed)
        {
            _persistence.ScheduleLibrarySave();
        }
    }

    public int PruneEphemeralTracks(ISet<string> referencedIds)
    {
        ArgumentNullException.ThrowIfNull(referencedIds);
        int removed = 0;
        lock (_ephemeralLock)
        {
            if (_ephemeralTracks.Count == 0) return 0;
            var toRemove = new List<string>();
            foreach (string id in _ephemeralTracks.Keys)
            {
                if (!referencedIds.Contains(id))
                {
                    toRemove.Add(id);
                }
            }
            foreach (string id in toRemove)
            {
                if (_ephemeralTracks.Remove(id))
                {
                    removed++;
                }
            }
        }
        if (removed > 0)
        {
            _persistence.ScheduleLibrarySave();
        }
        return removed;
    }

    public string? GetFilePath(Track track) =>
        _rootSnapshot.RootPaths.TryGetValue(track.RootId, out string? rootPath)
            ? FolderScanner.CombinePath(rootPath, track.RelativePath)
            : null;

    public Task<string?> GetEmbeddedLyricsAsync(Track track)
    {
        if (!track.HasEmbeddedLyrics) return Task.FromResult<string?>(null);
        string? path = GetFilePath(track);
        if (path is null) return Task.FromResult<string?>(null);
        return ReadLyricsAsync(path);
    }

    private async Task<string?> ReadLyricsAsync(string path) => (await _reader.ReadAsync(path)).Lyrics;

    public IReadOnlyList<AlbumInfo> GetAlbumsByArtist(string artist) => _index.GetAlbumsByArtist(artist);

    public IReadOnlyList<Track> GetTracksByArtist(string artist) => _index.GetTracksByArtist(artist);

    public static string MakeFolderOrderKey(Guid rootId, string path) =>
        $"{rootId:D}:{LibraryRoot.NormalizeFolderPath(path)}";

    public TrackSortMode GetFolderSortMode(Guid rootId, string path) =>
        _folderPrefsSnapshot.TryGetValue(MakeFolderOrderKey(rootId, path), out var prefs)
            ? prefs.SortMode
            : TrackSortMode.NameAscending;

    public void SetFolderSortMode(Guid rootId, string path, TrackSortMode mode)
    {
        string key = MakeFolderOrderKey(rootId, path);
        lock (_libraryMutationLock)
        {
            _folderPrefs.TryGetValue(key, out var existing);
            _folderPrefs[key] = existing is not null
                ? existing with { SortMode = mode }
                : new FolderViewPrefs(SortMode: mode);
            RefreshFolderPrefsSnapshotLocked();
        }
        _persistence.ScheduleLibrarySave();
        OnPropertyChanged(nameof(Tracks));
    }

    public void MoveFolderTrack(Guid rootId, string path, int from, int to, PlayHistoryStore? history = null)
    {
        var current = GetFolderContents(rootId, path, history).Tracks.Select(t => t.Id).ToList();
        if (from < 0 || from >= current.Count || to < 0 || to >= current.Count || from == to)
        {
            return;
        }

        string moved = current[from];
        current.RemoveAt(from);
        current.Insert(to, moved);

        string key = MakeFolderOrderKey(rootId, path);
        lock (_libraryMutationLock)
        {
            _folderPrefs[key] = new FolderViewPrefs(TrackSortMode.Custom, current);
            RefreshFolderPrefsSnapshotLocked();
        }
        _persistence.ScheduleLibrarySave();
        OnPropertyChanged(nameof(Tracks));
    }

    public (IReadOnlyList<string> Folders, IReadOnlyList<Track> Tracks) GetFolderContents(Guid rootId, string path) =>
        GetFolderContents(rootId, path, null);

    public (IReadOnlyList<string> Folders, IReadOnlyList<Track> Tracks) GetFolderContents(
        Guid rootId,
        string path,
        PlayHistoryStore? history)
    {
        var knownSnapshot = _cloudSync.GetKnownSubfoldersSnapshot(rootId);
        var root = knownSnapshot is not null ? GetRoot(rootId) : null;
        return _index.GetFolderContents(rootId, path, _folderPrefsSnapshot, history, knownSnapshot, root);
    }

    public Dictionary<string, int> GetDirectSubfolderCounts(Guid rootId, string path) =>
        _index.GetDirectSubfolderCounts(rootId, path);

    public IReadOnlyList<Track> GetTracksUnder(Guid rootId, string path) =>
        GetTracksUnder(rootId, path, null);

    public IReadOnlyList<Track> GetTracksUnder(Guid rootId, string path, PlayHistoryStore? history) =>
        _index.GetTracksUnder(rootId, path, _folderPrefsSnapshot, history);

    public IReadOnlyList<Track> Search(string query) => Search(query, SearchField.Keyword);

    public IReadOnlyList<Track> Search(string query, SearchField field) => _index.Search(query, field);

    // MARK: Favourites and Playlists

    public bool IsFavourite(string id) => _playlistsStore.IsFavourite(id);

    public TrackSortMode GetFavouritesSortMode() => _playlistsStore.GetFavouritesSortMode();

    public IReadOnlyList<Track> GetFavouriteTracks(PlayHistoryStore? history = null) =>
        _playlistsStore.GetFavouriteTracks(_index, history);

    public void SetFavouritesSortMode(TrackSortMode mode, PlayHistoryStore? history = null) =>
        _playlistsStore.SetFavouritesSortMode(mode, _index, history);

    public void MoveFavouriteTrack(int from, int to, PlayHistoryStore? history = null) =>
        _playlistsStore.MoveFavouriteTrack(from, to, _index, history);

    public void ToggleFavourite(string id) => _playlistsStore.ToggleFavourite(id);

    public IReadOnlyList<Track> GetPlaylistTracks(Guid playlistId, PlayHistoryStore? history = null) =>
        _playlistsStore.GetPlaylistTracks(playlistId, GetTracks, history);

    public void SetPlaylistSortMode(Guid playlistId, TrackSortMode mode, PlayHistoryStore? history = null) =>
        _playlistsStore.SetPlaylistSortMode(playlistId, mode, GetTracks, id => _index.ById.ContainsKey(id), history);

    public Guid CreatePlaylist(string name) => _playlistsStore.CreatePlaylist(name);

    public void RenamePlaylist(Guid id, string name) => _playlistsStore.RenamePlaylist(id, name);

    public void DeletePlaylist(Guid id) => _playlistsStore.DeletePlaylist(id);

    public void AddToPlaylist(IEnumerable<string> ids, Guid playlistId) =>
        _playlistsStore.AddToPlaylist(ids, playlistId);

    public void RemoveFromPlaylist(Guid playlistId, int index) =>
        RemoveFromPlaylist(playlistId, index, null);

    public void RemoveFromPlaylist(Guid playlistId, int index, PlayHistoryStore? history) =>
        _playlistsStore.RemoveFromPlaylist(playlistId, index, GetTracks, id => _index.ById.ContainsKey(id), history);

    public void RestorePlaylistTracks(Guid playlistId, IReadOnlyList<string> trackIds, TrackSortMode sortMode) =>
        _playlistsStore.RestorePlaylistTracks(playlistId, trackIds, sortMode);

    public void MovePlaylistTrack(Guid playlistId, int from, int to) =>
        MovePlaylistTrack(playlistId, from, to, null);

    public void MovePlaylistTrack(Guid playlistId, int from, int to, PlayHistoryStore? history) =>
        _playlistsStore.MovePlaylistTrack(playlistId, from, to, GetTracks, history);

    public void Dispose()
    {
        _disposed = true;
        _providerRegistry.Changed -= OnCloudProvidersChanged;
        _cloudSync.CancelAll();

        Timer? enrichTimer;
        lock (_enrichmentFlushLock)
        {
            enrichTimer = _enrichmentFlushTimer;
            _enrichmentFlushTimer = null;
        }
        enrichTimer?.Dispose();

        MetadataProber.Dispose();
        FlushPendingEnrichmentPublish(saveImmediately: false);
        _persistence.Dispose();
    }
}
