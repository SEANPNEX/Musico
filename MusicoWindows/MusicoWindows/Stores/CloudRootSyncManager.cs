using System.Diagnostics;
using System.Net.Http;
using MusicoWindows.Cloud;
using MusicoWindows.Core;
using MusicoWindows.Extensions;
using MusicoWindows.Models;

namespace MusicoWindows.Stores;

internal sealed record CloudRootScanOutcome(
    Guid RootId,
    bool Synced,
    string? UpdatedTitle,
    IReadOnlyList<Track> Tracks,
    IReadOnlyDictionary<string, string> IdMigrations,
    IReadOnlySet<string> RemovedIds);

/// <summary>
/// Owns all cloud root sync state, progressive tree background sync, export merge,
/// cloud tracking URL updates, and batched cloud metadata probing.
/// Lock hierarchy: <c>_cloudSyncLock</c> is level 4 (leaf). It NEVER reads mutable <c>_roots</c>
/// directly (always reads immutable volatile <see cref="RootSnapshot"/>) and NEVER acquires
/// <c>_libraryMutationLock</c> while holding <c>_cloudSyncLock</c>.
/// </summary>
internal sealed class CloudRootSyncManager
{
    private sealed class ActiveCloudSync
    {
        public CancellationTokenSource Cts { get; } = new();
        public CloudTreeTraversalHandle? Handle { get; set; }
        public Task Task { get; set; } = Task.CompletedTask;
    }

    private readonly LibraryStore _store;
    private readonly CloudProviderRegistry _providerRegistry;
    private readonly ArtworkCache _artwork;
    private readonly IMetadataReader _reader;
    private readonly CloudAudioCache? _cloudCache;
    private readonly HttpMessageHandler? _artworkHandler;
    private readonly CloudMetadataProbeSettingsStore _probeSettings;
    private readonly CloudMetadataProber _metadataProber;

    private readonly object _cloudSyncLock = new();
    private readonly Dictionary<Guid, ActiveCloudSync> _activeCloudSyncs = new();
    private readonly Dictionary<Guid, CloudSyncProgress> _cloudSyncProgress = new();
    private readonly Dictionary<Guid, HashSet<string>> _knownCloudSubfolders = new();
    private Guid? _lastPrioritizedRootId;
    private string? _lastPrioritizedFolderPath;

    public CloudRootSyncManager(
        LibraryStore store,
        CloudProviderRegistry providerRegistry,
        ArtworkCache artwork,
        IMetadataReader reader,
        CloudAudioCache? cloudCache,
        HttpMessageHandler? artworkHandler,
        CloudMetadataProbeSettingsStore probeSettings,
        CloudMetadataProber metadataProber)
    {
        _store = store;
        _providerRegistry = providerRegistry;
        _artwork = artwork;
        _reader = reader;
        _cloudCache = cloudCache;
        _artworkHandler = artworkHandler;
        _probeSettings = probeSettings;
        _metadataProber = metadataProber;
    }

    public CloudSyncProgress? GetCloudSyncProgress(Guid rootId)
    {
        lock (_cloudSyncLock)
        {
            return _cloudSyncProgress.TryGetValue(rootId, out var progress) ? progress : null;
        }
    }

    public bool IsSyncActive(Guid rootId)
    {
        lock (_cloudSyncLock)
        {
            return _activeCloudSyncs.ContainsKey(rootId);
        }
    }

    public Task WaitForCloudSyncAsync(Guid rootId)
    {
        lock (_cloudSyncLock)
        {
            return _activeCloudSyncs.TryGetValue(rootId, out var active)
                ? active.Task
                : Task.CompletedTask;
        }
    }

    public List<string>? GetKnownSubfoldersSnapshot(Guid rootId)
    {
        lock (_cloudSyncLock)
        {
            if (_knownCloudSubfolders.TryGetValue(rootId, out var known) && known.Count > 0)
            {
                return known.ToList();
            }
            return null;
        }
    }

    public void CancelCloudSync(Guid rootId)
    {
        ActiveCloudSync? active;
        lock (_cloudSyncLock)
        {
            if (!_activeCloudSyncs.Remove(rootId, out active))
            {
                active = null;
            }
            _cloudSyncProgress.Remove(rootId);
            _knownCloudSubfolders.Remove(rootId);
        }

        if (active is not null)
        {
            try { active.Cts.Cancel(); } catch (ObjectDisposedException) { /* finishing sync already disposed */ }
        }
    }

    public void CancelAll()
    {
        List<ActiveCloudSync> activeList;
        lock (_cloudSyncLock)
        {
            activeList = _activeCloudSyncs.Values.ToList();
            _activeCloudSyncs.Clear();
            _cloudSyncProgress.Clear();
            _knownCloudSubfolders.Clear();
        }

        foreach (var active in activeList)
        {
            try { active.Cts.Cancel(); } catch (ObjectDisposedException) { /* finishing sync already disposed */ }
        }
    }

    public void PrioritizeCloudFolder(Guid rootId, string path)
    {
        string normPath = LibraryRoot.NormalizeFolderPath(path);
        CloudTreeTraversalHandle? handle;
        bool isSameSelection;
        lock (_cloudSyncLock)
        {
            _activeCloudSyncs.TryGetValue(rootId, out var active);
            handle = active?.Handle;
            isSameSelection = _lastPrioritizedRootId == rootId &&
                              string.Equals(_lastPrioritizedFolderPath, normPath, StringComparison.OrdinalIgnoreCase);
            _lastPrioritizedRootId = rootId;
            _lastPrioritizedFolderPath = normPath;
        }

        handle?.PrioritizeFolder(normPath);
        _metadataProber.SetPrioritizedFolder(rootId, normPath);

        if (isSameSelection) return;

        EnqueueDirectFolderTracksForProbing(rootId, normPath);
    }

    public void ProbeCloudTrackOnDemand(Track? track)
    {
        if (track is null || !_probeSettings.IsEnabled) return;
        if (!NeedsCloudMetadataEnrichment(track)) return;
        _metadataProber.Enqueue([track]);
    }

    public void EnqueueCloudMetadataProbing(IEnumerable<Track> tracks)
    {
        if (!_probeSettings.IsEnabled) return;
        _metadataProber.Enqueue(tracks);
    }

    public void EnqueueDirectFolderTracksForProbing(Guid rootId, string normPath)
    {
        if (!_probeSettings.IsEnabled) return;
        var index = _store.CurrentIndex;
        var subtreeTracks = index.GetTracksUnder(rootId, normPath);
        if (subtreeTracks.Count == 0) return;

        if (subtreeTracks.Count <= LibraryStore.AutoProbeTrackThreshold)
        {
            EnqueueCloudMetadataProbing(subtreeTracks);
        }
        else
        {
            var (_, directTracks) = index.GetFolderContents(rootId, normPath);
            if (directTracks.Count > 0)
            {
                EnqueueCloudMetadataProbing(directTracks.Take(LibraryStore.MaxFolderProbeBatch));
            }
        }
    }

    public void EnqueueCloudMetadataProbingForRoots(IEnumerable<Track> tracks)
    {
        if (!_probeSettings.IsEnabled || tracks is null) return;

        var byRoot = new Dictionary<Guid, List<Track>>();
        foreach (var track in tracks)
        {
            if (!track.IsCloud) continue;
            if (!byRoot.TryGetValue(track.RootId, out var list))
            {
                list = new List<Track>();
                byRoot[track.RootId] = list;
            }
            list.Add(track);
        }

        if (byRoot.Count == 0) return;

        Guid? prioritizedRootId;
        string? prioritizedFolderPath;
        lock (_cloudSyncLock)
        {
            prioritizedRootId = _lastPrioritizedRootId;
            prioritizedFolderPath = _lastPrioritizedFolderPath;
        }

        foreach (var kvp in byRoot)
        {
            if (kvp.Value.Count <= LibraryStore.AutoProbeTrackThreshold)
            {
                EnqueueCloudMetadataProbing(kvp.Value);
            }
            else if (prioritizedRootId == kvp.Key)
            {
                EnqueueDirectFolderTracksForProbing(kvp.Key, prioritizedFolderPath ?? string.Empty);
            }
        }
    }

    public async Task<LibraryRoot> AddCloudRootAsync(
        string sourceUrl,
        string? cookie = null,
        string? proxyUrl = null,
        CancellationToken ct = default,
        string? preferredProviderId = null,
        string? streamQualityId = null,
        string? downloadQualityId = null)
    {
        var (provider, match) = await CloudUrlClassifier
            .ClassifyAsync(sourceUrl, _providerRegistry, preferredProviderId, ct)
            .ConfigureAwait(false);
        string effectiveUrl = !string.IsNullOrWhiteSpace(match.NormalizedUrl)
            ? match.NormalizedUrl!
            : CloudUrlClassifier.ExtractCloudUrl(sourceUrl, _providerRegistry);
        string? normalizedProxy = provider.SupportsProxy ? CloudProxyUtils.NormalizeProxyUrl(proxyUrl) : null;
        string? trimmedCookie = provider.SupportsCookies && !string.IsNullOrWhiteSpace(cookie) ? cookie.Trim() : null;
        string? normalizedStreamQuality = NormalizeQualityForProvider(provider, streamQualityId);
        string? normalizedDownloadQuality = NormalizeQualityForProvider(provider, downloadQualityId);

        if (!provider.UsesFlatCloudListing)
        {
            var session = await provider
                .StartProgressiveFetchAsync(effectiveUrl, trimmedCookie, normalizedProxy, ct)
                .ConfigureAwait(false);

            if (session is not null)
            {
                var rootResult = session.RootResult;
                string resolvedProviderId = rootResult.ResolvedProviderId ?? provider.ProviderId;
                if (IsDuplicateCloudRoot(rootResult.Kind, resolvedProviderId, rootResult.RemoteId))
                {
                    session.Dispose();
                    throw new InvalidOperationException("That cloud playlist is already in your library.");
                }

                var root = new LibraryRoot(
                    Id: Guid.NewGuid(),
                    Name: rootResult.Title,
                    Kind: rootResult.Kind,
                    Path: rootResult.SourceUrl,
                    SourceUrl: rootResult.SourceUrl,
                    RemoteId: rootResult.RemoteId,
                    Cookie: trimmedCookie,
                    ProxyUrl: normalizedProxy,
                    LastSyncedUtc: DateTimeOffset.UtcNow,
                    ProviderId: resolvedProviderId,
                    StreamQualityId: normalizedStreamQuality,
                    DownloadQualityId: normalizedDownloadQuality);

                var initialTracks = await BuildCloudTracksAsync(root, rootResult, Array.Empty<Track>(), ct, provider: provider)
                    .ConfigureAwait(false);

                lock (_cloudSyncLock)
                {
                    if (session.DiscoveredSubfolderPaths.Count > 0)
                    {
                        var known = new HashSet<string>(StringComparer.Ordinal);
                        foreach (string sub in session.DiscoveredSubfolderPaths)
                        {
                            string normSub = LibraryRoot.NormalizeFolderPath(sub);
                            if (normSub.Length > 0) known.Add(normSub);
                        }
                        _knownCloudSubfolders[root.Id] = known;
                    }

                    _cloudSyncProgress[root.Id] = new CloudSyncProgress(
                        RootId: root.Id,
                        FoldersDone: 1,
                        FoldersTotal: 1 + session.DiscoveredSubfolderPaths.Count,
                        TracksDiscovered: initialTracks.Count,
                        IsCompleted: !session.HasMoreSubfolders);
                }

                _store.AddCloudRootAndInitialTracks(root, initialTracks);
                _store.NotifyFolderAdded(root.Name, initialTracks.Select(t => t.Id).ToList());
                EnqueueCloudMetadataProbing(initialTracks.Take(LibraryStore.AutoProbeTrackThreshold));

                if (session.HasMoreSubfolders)
                {
                    var active = new ActiveCloudSync { Handle = session.TraversalHandle };
                    lock (_cloudSyncLock)
                    {
                        _activeCloudSyncs[root.Id] = active;
                    }
                    active.Task = Task.Run(() => RunTreeBackgroundSyncAsync(root, provider, session, active, initialTracks), CancellationToken.None);
                }
                else
                {
                    session.Dispose();
                }

                return root;
            }
        }

        CloudPlaylistResult result = await provider
            .FetchPlaylistAsync(effectiveUrl, trimmedCookie, normalizedProxy, ct)
            .ConfigureAwait(false);

        string flatProviderId = result.ResolvedProviderId ?? provider.ProviderId;
        if (IsDuplicateCloudRoot(result.Kind, flatProviderId, result.RemoteId))
        {
            throw new InvalidOperationException("That cloud playlist is already in your library.");
        }

        var flatRoot = new LibraryRoot(
            Id: Guid.NewGuid(),
            Name: result.Title,
            Kind: result.Kind,
            Path: result.SourceUrl,
            SourceUrl: result.SourceUrl,
            RemoteId: result.RemoteId,
            Cookie: trimmedCookie,
            ProxyUrl: normalizedProxy,
            LastSyncedUtc: DateTimeOffset.UtcNow,
            ProviderId: flatProviderId,
            StreamQualityId: normalizedStreamQuality,
            DownloadQualityId: normalizedDownloadQuality);

        var newTracks = await BuildCloudTracksAsync(flatRoot, result, Array.Empty<Track>(), ct, provider: provider)
            .ConfigureAwait(false);

        _store.AddCloudRootAndInitialTracks(flatRoot, newTracks);
        _store.NotifyFolderAdded(flatRoot.Name, newTracks.Select(t => t.Id).ToList());
        EnqueueCloudMetadataProbing(newTracks.Take(LibraryStore.AutoProbeTrackThreshold));
        return flatRoot;
    }

    public async Task<LibraryRoot> UpdateCloudRootSourceAsync(
        Guid rootId,
        string newSourceUrl,
        string? cookie,
        string? proxyUrl,
        string? preferredProviderId = null,
        string? streamQualityId = null,
        string? downloadQualityId = null,
        bool updateQualityPrefs = true,
        CancellationToken ct = default)
    {
        var current = _store.GetRoot(rootId);
        if (current is null || !current.IsCloud)
        {
            throw new InvalidOperationException("Cloud folder was not found.");
        }

        var (provider, match) = await CloudUrlClassifier
            .ClassifyAsync(newSourceUrl, _providerRegistry, preferredProviderId, ct)
            .ConfigureAwait(false);

        string effectiveUrl = !string.IsNullOrWhiteSpace(match.NormalizedUrl)
            ? match.NormalizedUrl!
            : CloudUrlClassifier.ExtractCloudUrl(newSourceUrl, _providerRegistry);
        string? normalizedProxy = provider.SupportsProxy ? CloudProxyUtils.NormalizeProxyUrl(proxyUrl) : null;
        string? trimmedCookie = provider.SupportsCookies && !string.IsNullOrWhiteSpace(cookie) ? cookie.Trim() : null;
        string? normalizedStreamQuality = updateQualityPrefs
            ? NormalizeQualityForProvider(provider, streamQualityId)
            : NormalizeQualityForProvider(provider, streamQualityId ?? current.StreamQualityId);
        string? normalizedDownloadQuality = updateQualityPrefs
            ? NormalizeQualityForProvider(provider, downloadQualityId)
            : NormalizeQualityForProvider(provider, downloadQualityId ?? current.DownloadQualityId);

        bool providerChanged = !string.Equals(current.ResolvedProviderId, provider.ProviderId, StringComparison.OrdinalIgnoreCase) ||
                               current.Kind != provider.RootKind;
        bool urlChanged = !string.Equals(current.SourceUrl, effectiveUrl, StringComparison.Ordinal);
        bool authOrProxyChanged = !string.Equals(current.Cookie, trimmedCookie, StringComparison.Ordinal) ||
                                  !string.Equals(current.ProxyUrl, normalizedProxy, StringComparison.Ordinal);
        bool needsResync = providerChanged || urlChanged || authOrProxyChanged || !_store.IsAvailable(current);

        if (!needsResync)
        {
            return _store.UpdateCloudRootQualityOnly(rootId, normalizedStreamQuality, normalizedDownloadQuality);
        }

        CancelCloudSync(rootId);
        var existingTracks = _store.CurrentIndex.Tracks.Where(t => t.RootId == rootId).ToList();

        static string ResolveRootName(LibraryRoot oldRoot, string nextUrl, string? fetchedTitle)
        {
            bool sameUrl = string.Equals(oldRoot.SourceUrl, nextUrl, StringComparison.OrdinalIgnoreCase);
            if (sameUrl && !string.IsNullOrWhiteSpace(oldRoot.Name))
            {
                return oldRoot.Name;
            }
            return string.IsNullOrWhiteSpace(fetchedTitle) ? oldRoot.Name : fetchedTitle;
        }

        if (!provider.UsesFlatCloudListing)
        {
            var session = await provider
                .StartProgressiveFetchAsync(effectiveUrl, trimmedCookie, normalizedProxy, ct)
                .ConfigureAwait(false);

            if (session is not null)
            {
                var rootResult = session.RootResult;
                string resolvedProviderId = rootResult.ResolvedProviderId ?? provider.ProviderId;
                if (IsDuplicateCloudRoot(rootResult.Kind, resolvedProviderId, rootResult.RemoteId, excludeRootId: rootId))
                {
                    session.Dispose();
                    throw new InvalidOperationException("That cloud playlist is already in your library.");
                }

                var updatedRoot = current with
                {
                    Name = ResolveRootName(current, rootResult.SourceUrl, rootResult.Title),
                    Kind = rootResult.Kind,
                    Path = rootResult.SourceUrl,
                    SourceUrl = rootResult.SourceUrl,
                    RemoteId = rootResult.RemoteId,
                    Cookie = trimmedCookie,
                    ProxyUrl = normalizedProxy,
                    LastSyncedUtc = DateTimeOffset.UtcNow,
                    ProviderId = resolvedProviderId,
                    StreamQualityId = normalizedStreamQuality,
                    DownloadQualityId = normalizedDownloadQuality
                };

                var idMigrations = new Dictionary<string, string>(StringComparer.Ordinal);
                var initialTracks = await BuildCloudTracksAsync(updatedRoot, rootResult, existingTracks, ct, idMigrations, provider)
                    .ConfigureAwait(false);

                if (!_store.TryReplaceRoot(rootId, updatedRoot))
                {
                    session.Dispose();
                    throw new InvalidOperationException("Cloud folder was removed.");
                }

                if (!session.HasMoreSubfolders)
                {
                    _store.ApplyReboundCloudTracks(rootId, existingTracks, initialTracks, idMigrations, clearExistingCache: providerChanged || urlChanged);
                    foreach (var old in existingTracks) _metadataProber.RemoveFromFailedCache(old.Id);
                    EnqueueCloudMetadataProbing(initialTracks.Take(LibraryStore.AutoProbeTrackThreshold));
                    session.Dispose();
                    return updatedRoot;
                }

                lock (_cloudSyncLock)
                {
                    if (session.DiscoveredSubfolderPaths.Count > 0)
                    {
                        var known = new HashSet<string>(StringComparer.Ordinal);
                        foreach (string sub in session.DiscoveredSubfolderPaths)
                        {
                            string normSub = LibraryRoot.NormalizeFolderPath(sub);
                            if (normSub.Length > 0) known.Add(normSub);
                        }
                        _knownCloudSubfolders[rootId] = known;
                    }

                    _cloudSyncProgress[rootId] = new CloudSyncProgress(
                        RootId: rootId,
                        FoldersDone: 1,
                        FoldersTotal: 1 + session.DiscoveredSubfolderPaths.Count,
                        TracksDiscovered: initialTracks.Count,
                        IsCompleted: false);
                }

                _store.ApplyReboundCloudTracks(rootId, existingTracks, initialTracks, idMigrations, clearExistingCache: providerChanged || urlChanged);
                foreach (var old in existingTracks) _metadataProber.RemoveFromFailedCache(old.Id);
                EnqueueCloudMetadataProbing(initialTracks.Take(LibraryStore.AutoProbeTrackThreshold));

                var active = new ActiveCloudSync { Handle = session.TraversalHandle };
                lock (_cloudSyncLock)
                {
                    _activeCloudSyncs[rootId] = active;
                }
                active.Task = Task.Run(() => RunTreeBackgroundSyncAsync(updatedRoot, provider, session, active, initialTracks), CancellationToken.None);
                return updatedRoot;
            }
        }

        CloudPlaylistResult result = await provider
            .FetchPlaylistAsync(effectiveUrl, trimmedCookie, normalizedProxy, ct)
            .ConfigureAwait(false);

        string flatProviderId = result.ResolvedProviderId ?? provider.ProviderId;
        if (IsDuplicateCloudRoot(result.Kind, flatProviderId, result.RemoteId, excludeRootId: rootId))
        {
            throw new InvalidOperationException("That cloud playlist is already in your library.");
        }

        var updatedFlatRoot = current with
        {
            Name = ResolveRootName(current, result.SourceUrl, result.Title),
            Kind = result.Kind,
            Path = result.SourceUrl,
            SourceUrl = result.SourceUrl,
            RemoteId = result.RemoteId,
            Cookie = trimmedCookie,
            ProxyUrl = normalizedProxy,
            LastSyncedUtc = DateTimeOffset.UtcNow,
            ProviderId = flatProviderId,
            StreamQualityId = normalizedStreamQuality,
            DownloadQualityId = normalizedDownloadQuality
        };

        var flatMigrations = new Dictionary<string, string>(StringComparer.Ordinal);
        var syncedTracks = await BuildCloudTracksAsync(updatedFlatRoot, result, existingTracks, ct, flatMigrations, provider)
            .ConfigureAwait(false);

        if (!_store.TryReplaceRoot(rootId, updatedFlatRoot))
        {
            throw new InvalidOperationException("Cloud folder was removed.");
        }

        _store.ApplyReboundCloudTracks(rootId, existingTracks, syncedTracks, flatMigrations, clearExistingCache: providerChanged || urlChanged);
        foreach (var old in existingTracks) _metadataProber.RemoveFromFailedCache(old.Id);
        EnqueueCloudMetadataProbing(syncedTracks.Take(LibraryStore.AutoProbeTrackThreshold));
        return updatedFlatRoot;
    }

    public async Task UpdateCloudTrackingAddressAsync(
        Guid rootId,
        string relativePath,
        string newSourceUrl,
        string? cookie,
        string? proxyUrl,
        string? preferredProviderId = null,
        string? streamQualityId = null,
        string? downloadQualityId = null,
        bool updateQualityPrefs = false,
        CancellationToken ct = default)
    {
        var (provider, match) = await CloudUrlClassifier
            .ClassifyAsync(newSourceUrl, _providerRegistry, preferredProviderId, ct)
            .ConfigureAwait(false);

        string extractedUrl = !string.IsNullOrWhiteSpace(match.NormalizedUrl)
            ? match.NormalizedUrl!
            : CloudUrlClassifier.ExtractCloudUrl(newSourceUrl, _providerRegistry);
        RootKind newKind = provider.RootKind;
        string? normalizedProxy = provider.SupportsProxy ? CloudProxyUtils.NormalizeProxyUrl(proxyUrl) : null;
        string? trimmedCookie = provider.SupportsCookies && !string.IsNullOrWhiteSpace(cookie) ? cookie.Trim() : null;
        string? resolvedRemoteId = match.RemoteId ?? provider.TryExtractRemoteId(extractedUrl);
        string norm = LibraryRoot.NormalizeFolderPath(relativePath);

        _store.CommitCloudTrackingAddressUpdate(
            rootId,
            norm,
            provider,
            extractedUrl,
            newKind,
            resolvedRemoteId,
            trimmedCookie,
            normalizedProxy,
            streamQualityId,
            downloadQualityId,
            updateQualityPrefs);
    }

    public async Task<List<CloudRootScanOutcome>> SyncCloudRootsForScanAsync(
        IReadOnlyList<LibraryRoot> cloudRoots,
        IReadOnlyList<Track> snapshotTracks,
        CancellationToken ct = default)
    {
        var outcomes = new List<CloudRootScanOutcome>(cloudRoots.Count);

        foreach (var root in cloudRoots)
        {
            if (IsSyncActive(root.Id))
            {
                // Active progressive tree sync owns this root; preserve its live tracks during merge.
                continue;
            }

            var existingTracks = snapshotTracks.Where(t => t.RootId == root.Id).ToList();
            var provider = _providerRegistry.GetProvider(root);
            if (provider is null || !provider.IsAvailable)
            {
                var (enrichedList, anyChanged) = await EnrichCachedCloudTracksAsync(root, existingTracks, ct).ConfigureAwait(false);
                outcomes.Add(new CloudRootScanOutcome(
                    root.Id,
                    Synced: anyChanged,
                    UpdatedTitle: null,
                    Tracks: enrichedList,
                    IdMigrations: new Dictionary<string, string>(StringComparer.Ordinal),
                    RemovedIds: new HashSet<string>(StringComparer.Ordinal)));
                continue;
            }

            try
            {
                string source = root.SourceUrl ?? root.Path ?? string.Empty;
                CloudPlaylistResult result = await provider
                    .FetchPlaylistAsync(source, root.Cookie, root.ProxyUrl, ct)
                    .ConfigureAwait(false);

                if (result.DiscoveredSubfolderPaths is { Count: > 0 })
                {
                    lock (_cloudSyncLock)
                    {
                        var known = new HashSet<string>(StringComparer.Ordinal);
                        foreach (string sub in result.DiscoveredSubfolderPaths)
                        {
                            string normSub = LibraryRoot.NormalizeFolderPath(sub);
                            if (normSub.Length > 0) known.Add(normSub);
                        }
                        _knownCloudSubfolders[root.Id] = known;
                    }
                }

                var idMigrations = new Dictionary<string, string>(StringComparer.Ordinal);
                var synced = await BuildCloudTracksAsync(root, result, existingTracks, ct, idMigrations, provider)
                    .ConfigureAwait(false);

                var syncedIds = new HashSet<string>(synced.Select(t => t.Id), StringComparer.Ordinal);
                var removedIds = new HashSet<string>(StringComparer.Ordinal);
                foreach (var old in existingTracks)
                {
                    if (!syncedIds.Contains(old.Id) && !idMigrations.ContainsKey(old.Id))
                    {
                        removedIds.Add(old.Id);
                    }
                }

                outcomes.Add(new CloudRootScanOutcome(
                    root.Id,
                    Synced: true,
                    UpdatedTitle: result.Title,
                    Tracks: synced,
                    IdMigrations: idMigrations,
                    RemovedIds: removedIds));
            }
            catch
            {
                var (enrichedList, anyChanged) = await EnrichCachedCloudTracksAsync(root, existingTracks, ct).ConfigureAwait(false);
                outcomes.Add(new CloudRootScanOutcome(
                    root.Id,
                    Synced: anyChanged,
                    UpdatedTitle: null,
                    Tracks: enrichedList,
                    IdMigrations: new Dictionary<string, string>(StringComparer.Ordinal),
                    RemovedIds: new HashSet<string>(StringComparer.Ordinal)));
            }
        }

        return outcomes;
    }

    public async Task RegisterExportedCloudFolderAsync(
        string destinationFolder,
        LibraryRoot cloudRoot,
        bool mergeCloudRoot = false)
    {
        if (string.IsNullOrWhiteSpace(destinationFolder)) return;
        string target = LibraryStore.NormalizeDirPath(destinationFolder);

        CloudTrackingInfo? tracking = null;
        if ((cloudRoot.EffectiveCloudKind is not null || !string.IsNullOrWhiteSpace(cloudRoot.EffectiveProviderId)) &&
            !string.IsNullOrWhiteSpace(cloudRoot.SourceUrl))
        {
            tracking = new CloudTrackingInfo(
                cloudRoot.SourceUrl.Trim(),
                cloudRoot.RemoteId,
                cloudRoot.EffectiveCloudKind ?? RootKind.CloudExtension,
                cloudRoot.Cookie,
                cloudRoot.ProxyUrl,
                DateTimeOffset.UtcNow,
                cloudRoot.EffectiveProviderId,
                cloudRoot.StreamQualityId,
                cloudRoot.DownloadQualityId);
        }

        var (matchedExisting, targetRootId, targetRelPath) = _store.TryAttachExportedFolderToExistingRoot(target, tracking);
        bool isNewStandaloneRoot = false;

        if (matchedExisting)
        {
            await _store.RescanAsync().ConfigureAwait(false);
        }
        else
        {
            var addedRoot = await _store.AddRootInternalAsync(target, cloudRoot, notifyFolderAdded: !mergeCloudRoot)
                .ConfigureAwait(false);
            targetRootId = addedRoot.Id;
            targetRelPath = string.Empty;
            isNewStandaloneRoot = true;
        }

        bool hasCloudRootToMerge = mergeCloudRoot &&
                                   cloudRoot.Kind.IsCloud() &&
                                   _store.CurrentRootSnapshot.ContainsRoot(cloudRoot.Id);

        if (!hasCloudRootToMerge)
        {
            if (matchedExisting)
            {
                _store.NotifyFolderAddedByPath(target);
            }
            return;
        }

        var indexSnapshot = _store.CurrentIndex;
        var oldCloudTracks = indexSnapshot.Tracks.Where(t => t.RootId == cloudRoot.Id).ToList();
        var localTracks = _store.GetTracksUnder(targetRootId, targetRelPath).Where(t => !t.IsCloud).ToList();
        var manifest = CloudExporter.LoadManifest(target);
        var trackIdMap = BuildCloudToLocalTrackIdMap(oldCloudTracks, localTracks, targetRelPath, manifest);

        var oldCloudTrackIds = new HashSet<string>(oldCloudTracks.Select(t => t.Id), StringComparer.Ordinal);
        bool hasUnmapped = oldCloudTrackIds.Any(id => !trackIdMap.ContainsKey(id));
        if (oldCloudTracks.Count == 0 || hasUnmapped)
        {
            if (matchedExisting)
            {
                _store.NotifyFolderAddedByPath(target);
            }
            return;
        }

        CancelCloudSync(cloudRoot.Id);
        _store.CompleteCloudRootMerge(cloudRoot.Id, targetRootId, targetRelPath, isNewStandaloneRoot, trackIdMap, oldCloudTrackIds);
    }

    internal static Dictionary<string, string> BuildCloudToLocalTrackIdMap(
        IReadOnlyList<Track> cloudTracks,
        IReadOnlyList<Track> localTracks,
        string targetRelPath,
        CloudFolderManifest? manifest)
    {
        var map = new Dictionary<string, string>(StringComparer.Ordinal);
        if (cloudTracks.Count == 0 || localTracks.Count == 0) return map;

        string GetRelToDest(Track localTrack)
        {
            string normRel = LibraryRoot.NormalizeFolderPath(localTrack.RelativePath);
            if (string.IsNullOrEmpty(targetRelPath)) return normRel;
            string prefix = targetRelPath + "/";
            return normRel.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
                ? normRel[prefix.Length..]
                : localTrack.FileName;
        }

        var usedLocalIds = new HashSet<string>(StringComparer.Ordinal);
        var localEntries = localTracks
            .Select(lt => (
                Track: lt,
                RelToDest: GetRelToDest(lt),
                FileName: lt.FileName,
                Stem: Path.GetFileNameWithoutExtension(lt.FileName),
                TitleNorm: lt.Title.Trim(),
                ArtistNorm: lt.Artist.Trim()))
            .ToList();

        Track? TakeFirstMatch(Func<(Track Track, string RelToDest, string FileName, string Stem, string TitleNorm, string ArtistNorm), bool> predicate)
        {
            foreach (var entry in localEntries)
            {
                if (usedLocalIds.Contains(entry.Track.Id)) continue;
                if (predicate(entry))
                {
                    usedLocalIds.Add(entry.Track.Id);
                    return entry.Track;
                }
            }
            return null;
        }

        foreach (var ct in cloudTracks)
        {
            Track? matched = null;

            string? manifestRelFile = null;
            if (manifest?.Tracks is { Count: > 0 })
            {
                if (!string.IsNullOrWhiteSpace(ct.RemoteTrackId))
                {
                    manifest.Tracks.TryGetValue(ct.RemoteTrackId, out manifestRelFile);
                }
                if (string.IsNullOrWhiteSpace(manifestRelFile) && !string.IsNullOrWhiteSpace(ct.RelativePath))
                {
                    manifest.Tracks.TryGetValue(ct.RelativePath, out manifestRelFile);
                }
            }

            if (!string.IsNullOrWhiteSpace(manifestRelFile))
            {
                string normManifest = LibraryRoot.NormalizeFolderPath(manifestRelFile);
                string manifestFileName = Path.GetFileName(normManifest);
                matched = TakeFirstMatch(e =>
                    string.Equals(e.RelToDest, normManifest, StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(e.FileName, manifestFileName, StringComparison.OrdinalIgnoreCase));
            }

            if (matched is null)
            {
                string fallbackName = string.IsNullOrWhiteSpace(ct.RemoteTrackId) ? "Track" : ct.RemoteTrackId;
                string sanitizedTitle = CloudExporter.SanitizeFileName(ct.Title, fallbackName);
                string cloudFileName = ct.FileName;
                string cloudStem = Path.GetFileNameWithoutExtension(cloudFileName);
                matched = TakeFirstMatch(e =>
                    (!string.IsNullOrWhiteSpace(cloudFileName) &&
                     string.Equals(e.FileName, cloudFileName, StringComparison.OrdinalIgnoreCase)) ||
                    string.Equals(e.Stem, sanitizedTitle, StringComparison.OrdinalIgnoreCase) ||
                    (!string.IsNullOrWhiteSpace(cloudStem) &&
                     string.Equals(e.Stem, cloudStem, StringComparison.OrdinalIgnoreCase)));
            }

            if (matched is null && !string.IsNullOrWhiteSpace(ct.Title))
            {
                string ctTitle = ct.Title.Trim();
                string ctArtist = ct.Artist.Trim();
                if (!string.IsNullOrWhiteSpace(ctArtist))
                {
                    matched = TakeFirstMatch(e =>
                        string.Equals(e.TitleNorm, ctTitle, StringComparison.OrdinalIgnoreCase) &&
                        string.Equals(e.ArtistNorm, ctArtist, StringComparison.OrdinalIgnoreCase));
                }
                matched ??= TakeFirstMatch(e =>
                    string.Equals(e.TitleNorm, ctTitle, StringComparison.OrdinalIgnoreCase));
            }

            if (matched is not null && !string.Equals(ct.Id, matched.Id, StringComparison.Ordinal))
            {
                map[ct.Id] = matched.Id;
            }
        }

        return map;
    }

    private async Task RunTreeBackgroundSyncAsync(
        LibraryRoot root,
        ICloudSourceProvider provider,
        CloudTreeSession session,
        ActiveCloudSync active,
        List<Track> initialTracks)
    {
        var ct = active.Cts.Token;
        var pendingNewTracks = new List<Track>();
        var syncTimer = Stopwatch.StartNew();
        long lastUiNotifyMs = 0;
        int discoveredCount = initialTracks.Count;

        void FlushTracksBatch(List<Track> batchToFlush, bool forceNotify, bool saveToDisk)
        {
            if (!_store.CurrentRootSnapshot.ContainsRoot(root.Id))
            {
                return;
            }
            _store.MergeCloudTracksAtomic(root.Id, batchToFlush, forceNotify, saveToDisk);
        }

        try
        {
            var finalResult = await session.ContinueRemainingAsync(batch =>
            {
                if (ct.IsCancellationRequested) return;
                if (!_store.CurrentRootSnapshot.ContainsRoot(root.Id)) return;

                var batchTracks = BuildCloudTracksSync(root, provider, batch.Items, root.Name);
                List<Track>? toFlush = null;
                bool shouldNotify = false;

                lock (_cloudSyncLock)
                {
                    if (!_store.CurrentRootSnapshot.ContainsRoot(root.Id)) return;

                    if (batch.DiscoveredSubfolderPaths.Count > 0)
                    {
                        if (!_knownCloudSubfolders.TryGetValue(root.Id, out var known))
                        {
                            known = new HashSet<string>(StringComparer.Ordinal);
                            _knownCloudSubfolders[root.Id] = known;
                        }
                        foreach (string sub in batch.DiscoveredSubfolderPaths)
                        {
                            string normSub = LibraryRoot.NormalizeFolderPath(sub);
                            if (normSub.Length > 0) known.Add(normSub);
                        }
                    }

                    pendingNewTracks.AddRange(batchTracks);
                    discoveredCount += batchTracks.Count;

                    _cloudSyncProgress[root.Id] = new CloudSyncProgress(
                        RootId: root.Id,
                        FoldersDone: batch.FoldersVisited,
                        FoldersTotal: Math.Max(batch.KnownFoldersTotal, batch.FoldersVisited),
                        TracksDiscovered: discoveredCount,
                        IsCompleted: batch.IsComplete,
                        CurrentFolderPath: batch.FolderRelativePath);

                    long nowMs = syncTimer.ElapsedMilliseconds;
                    if (batch.IsComplete || pendingNewTracks.Count >= 500 || (nowMs - lastUiNotifyMs) >= 1500)
                    {
                        lastUiNotifyMs = nowMs;
                        shouldNotify = true;
                        if (pendingNewTracks.Count > 0)
                        {
                            toFlush = new List<Track>(pendingNewTracks);
                            pendingNewTracks.Clear();
                        }
                    }
                }

                if (shouldNotify)
                {
                    if (toFlush is not null)
                    {
                        FlushTracksBatch(toFlush, forceNotify: batch.IsComplete, saveToDisk: false);
                    }
                    else if (batch.IsComplete)
                    {
                        _store.NotifyTracksChanged();
                    }
                    _store.NotifyCloudSyncProgressChanged();
                }
            }, ct).ConfigureAwait(false);

            List<Track> remainingToFlush;
            bool rootStillPresent;
            lock (_cloudSyncLock)
            {
                rootStillPresent = _store.CurrentRootSnapshot.ContainsRoot(root.Id);
                remainingToFlush = new List<Track>(pendingNewTracks);
                pendingNewTracks.Clear();
            }

            if (rootStillPresent)
            {
                FlushTracksBatch(remainingToFlush, forceNotify: true, saveToDisk: false);
                var rootTracksSnapshot = _store.CurrentIndex.Tracks.Where(t => t.RootId == root.Id).ToList();
                int finalTrackCount = rootTracksSnapshot.Count;

                lock (_cloudSyncLock)
                {
                    if (_store.CurrentRootSnapshot.ContainsRoot(root.Id))
                    {
                        _cloudSyncProgress[root.Id] = new CloudSyncProgress(
                            RootId: root.Id,
                            FoldersDone: finalResult.Items.Count > 0 ? Math.Max(1, _cloudSyncProgress.GetValueOrDefault(root.Id)?.FoldersDone ?? 1) : 1,
                            FoldersTotal: Math.Max(1, _cloudSyncProgress.GetValueOrDefault(root.Id)?.FoldersTotal ?? 1),
                            TracksDiscovered: finalTrackCount,
                            IsCompleted: true);
                    }
                }

                _store.UpdateCloudRootSynced(root.Id, finalResult.Title, scheduleSave: true);
                _store.NotifyCloudSyncProgressChanged();
                EnqueueCloudMetadataProbingForRoots(rootTracksSnapshot);
            }
            else
            {
                _store.NotifyCloudSyncProgressChanged();
            }
        }
        catch (OperationCanceledException)
        {
            // Cancelled via RemoveRoot or shutdown.
        }
        catch
        {
            List<Track> remainingToFlush;
            lock (_cloudSyncLock)
            {
                remainingToFlush = new List<Track>(pendingNewTracks);
                pendingNewTracks.Clear();
                if (_cloudSyncProgress.TryGetValue(root.Id, out var prev))
                {
                    _cloudSyncProgress[root.Id] = prev with { IsCompleted = true };
                }
            }
            FlushTracksBatch(remainingToFlush, forceNotify: true, saveToDisk: true);
            _store.NotifyCloudSyncProgressChanged();
        }
        finally
        {
            lock (_cloudSyncLock)
            {
                if (_activeCloudSyncs.TryGetValue(root.Id, out var current) && ReferenceEquals(current, active))
                {
                    _activeCloudSyncs.Remove(root.Id);
                }
            }
            active.Cts.Dispose();
            session.Dispose();
        }
    }

    private bool IsDuplicateCloudRoot(RootKind kind, string? providerId, string? remoteId, Guid? excludeRootId = null) =>
        !string.IsNullOrWhiteSpace(remoteId) &&
        _store.CurrentRootSnapshot.Roots.Any(r =>
            r.Id != excludeRootId &&
            r.Kind == kind &&
            string.Equals(r.ResolvedProviderId, providerId, StringComparison.OrdinalIgnoreCase) &&
            string.Equals(r.RemoteId, remoteId, StringComparison.OrdinalIgnoreCase));

    private List<Track> BuildCloudTracksSync(
        LibraryRoot root,
        ICloudSourceProvider provider,
        IReadOnlyList<CloudPlaylistItem> items,
        string fallbackAlbum)
    {
        var now = DateTimeOffset.UtcNow;
        var list = new List<Track>(items.Count);
        foreach (var item in items)
        {
            string relPath = MakeCloudRelativePath(item);
            if (root.IsExcluded(relPath)) continue;
            string trackId = Track.MakeId(root.Id, relPath);
            list.Add(MakeCloudTrack(
                root: root,
                trackId: trackId,
                relPath: relPath,
                item: item,
                fallbackAlbum: fallbackAlbum,
                albumArtist: provider.DisplayName,
                cloudSource: provider.CloudSourceKey,
                artworkKey: null,
                dateAddedUtc: now,
                now: now));
        }
        return list;
    }

    private async Task<List<Track>> BuildCloudTracksAsync(
        LibraryRoot root,
        CloudPlaylistResult result,
        IReadOnlyList<Track> existingTracks,
        CancellationToken ct,
        IDictionary<string, string>? idMigrations = null,
        ICloudSourceProvider? provider = null)
    {
        provider ??= _providerRegistry.GetProvider(root);
        var existingByRemoteId = new Dictionary<string, Track>(StringComparer.Ordinal);
        foreach (var t in existingTracks)
        {
            if (!string.IsNullOrWhiteSpace(t.RemoteTrackId))
            {
                existingByRemoteId.TryAdd(t.RemoteTrackId, t);
            }
        }

        var urlArtCache = new Dictionary<string, string?>(StringComparer.Ordinal);
        using var artHttp = CreateArtworkHttpClient(root, provider);
        var now = DateTimeOffset.UtcNow;
        var built = new List<Track>(result.Items.Count);
        var seenTrackIds = new HashSet<string>(StringComparer.Ordinal);
        string cloudSource = provider?.CloudSourceKey ?? root.Kind switch
        {
            RootKind.CloudGoogleDrive => CloudSources.GoogleDrive,
            _ => root.EffectiveProviderId ?? "extension"
        };
        string albumArtist = provider?.DisplayName ?? CloudProviderRegistry.ResolveDisplayLabel(
            _providerRegistry,
            root.EffectiveProviderId,
            root.Kind);

        foreach (var item in result.Items)
        {
            string relPath = MakeCloudRelativePath(item);
            if (root.IsExcluded(relPath)) continue;
            string trackId = Track.MakeId(root.Id, relPath);
            if (!seenTrackIds.Add(trackId)) continue;

            existingByRemoteId.TryGetValue(item.RemoteTrackId, out var old);
            if (old is not null && !string.Equals(old.Id, trackId, StringComparison.Ordinal))
            {
                if (idMigrations is not null)
                {
                    idMigrations[old.Id] = trackId;
                }
            }

            string? artKey = null;
            if (!string.IsNullOrWhiteSpace(item.ArtworkUrl))
            {
                if (old is not null &&
                    string.Equals(old.RemoteArtworkUrl, item.ArtworkUrl, StringComparison.Ordinal) &&
                    _artwork.GetImagePath(old.ArtworkKey) is not null)
                {
                    artKey = old.ArtworkKey;
                }
                else if (urlArtCache.TryGetValue(item.ArtworkUrl, out string? cachedKey))
                {
                    artKey = cachedKey;
                }
                else
                {
                    artKey = await DownloadAndStoreArtworkAsync(artHttp, provider, item.ArtworkUrl, ct).ConfigureAwait(false);
                    urlArtCache[item.ArtworkUrl] = artKey;
                }
            }

            built.Add(await BuildAndEnrichCloudTrackAsync(
                root: root,
                trackId: trackId,
                relPath: relPath,
                item: item,
                fallbackAlbum: result.Title,
                albumArtist: albumArtist,
                cloudSource: cloudSource,
                artworkKey: artKey,
                old: old,
                dateAddedUtc: old?.DateAddedUtc ?? now,
                now: now,
                ct: ct).ConfigureAwait(false));
        }

        return built;
    }

    private async Task<Track> BuildAndEnrichCloudTrackAsync(
        LibraryRoot root,
        string trackId,
        string relPath,
        CloudPlaylistItem item,
        string fallbackAlbum,
        string albumArtist,
        string cloudSource,
        string? artworkKey,
        Track? old,
        DateTimeOffset dateAddedUtc,
        DateTimeOffset now,
        CancellationToken ct)
    {
        Track track = MakeCloudTrack(
            root: root,
            trackId: trackId,
            relPath: relPath,
            item: item,
            fallbackAlbum: fallbackAlbum,
            albumArtist: albumArtist,
            cloudSource: cloudSource,
            artworkKey: artworkKey,
            dateAddedUtc: dateAddedUtc,
            now: now);

        if (IsFileEmbeddedRoot(root) && old is not null)
        {
            track = MergePreviousFileEmbeddedEnrichment(track, old);
        }

        if (IsFileEmbeddedRoot(root) &&
            _cloudCache is not null &&
            NeedsCloudMetadataEnrichment(track) &&
            _cloudCache.TryGetCachedPath(track.Id) is string cachedPath)
        {
            var enrichment = await ReadCloudEnrichmentAsync(track, cachedPath, ct).ConfigureAwait(false);
            if (enrichment is not null)
            {
                long? cachedSize = TryGetFileLength(cachedPath);
                track = ApplyCloudEnrichmentToTrack(track, enrichment.Value.Meta, enrichment.Value.ArtworkKey, cachedSize, _store.GetMetadataOverridesSnapshot());
            }
        }

        return _store.ApplyCurrentMetadataOverride(track);
    }

    private async Task<(List<Track> Tracks, bool AnyChanged)> EnrichCachedCloudTracksAsync(
        LibraryRoot root,
        List<Track> existingTracks,
        CancellationToken ct)
    {
        if (!IsFileEmbeddedRoot(root) || _cloudCache is null || existingTracks.Count == 0)
        {
            return (existingTracks, false);
        }

        bool anyChanged = false;
        var overrides = _store.GetMetadataOverridesSnapshot();
        var result = new List<Track>(existingTracks.Count);
        foreach (var t in existingTracks)
        {
            if (NeedsCloudMetadataEnrichment(t) && _cloudCache.TryGetCachedPath(t.Id) is string cachedPath)
            {
                var enrichment = await ReadCloudEnrichmentAsync(t, cachedPath, ct).ConfigureAwait(false);
                if (enrichment is not null)
                {
                    long? cachedSize = TryGetFileLength(cachedPath);
                    var enriched = ApplyCloudEnrichmentToTrack(t, enrichment.Value.Meta, enrichment.Value.ArtworkKey, cachedSize, overrides);
                    if (!Equals(enriched, t)) anyChanged = true;
                    result.Add(enriched);
                    continue;
                }
            }
            result.Add(t);
        }
        return (result, anyChanged);
    }

    public async Task<(TrackMetadata Meta, string? ArtworkKey)?> ReadCloudEnrichmentAsync(
        Track track,
        string filePath,
        CancellationToken ct = default)
    {
        if (!track.IsCloud || string.IsNullOrWhiteSpace(filePath) || !File.Exists(filePath))
        {
            return null;
        }

        try
        {
            var meta = await _reader.ReadAsync(filePath, ct).ConfigureAwait(false);
            string? artKey = null;
            if (string.IsNullOrWhiteSpace(track.ArtworkKey) && meta.ArtworkBytes is { Length: > 0 })
            {
                artKey = _artwork.Store(meta.ArtworkBytes);
            }
            return (meta, artKey);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch
        {
            return null;
        }
    }

    public Track ApplyCloudEnrichmentToTrack(
        Track track,
        TrackMetadata meta,
        string? artKey,
        long? remoteFileSize,
        IReadOnlyDictionary<string, TrackMetadataOverride> metadataOverrides)
    {
        metadataOverrides.TryGetValue(track.Id, out var ov);

        if (track.EffectiveMetadataOrigin == TrackMetadataOrigin.UserOverride)
        {
            return track with
            {
                RemoteFileSize = remoteFileSize is > 0 ? remoteFileSize : track.RemoteFileSize
            };
        }

        string title = (ov is null || string.IsNullOrWhiteSpace(ov.Title)) && !string.IsNullOrWhiteSpace(meta.Title)
            ? meta.Title!
            : track.Title;

        string artist = (ov is null || TagLibMetadataReader.IsPlaceholderArtist(ov.Artist)) &&
                        TagLibMetadataReader.IsPlaceholderArtist(track.Artist) &&
                        !TagLibMetadataReader.IsPlaceholderArtist(meta.Artist)
            ? meta.Artist!
            : track.Artist;

        bool isFileEmbedded = IsFileEmbeddedTrack(track);
        string album = (ov is null || string.IsNullOrWhiteSpace(ov.Album)) &&
                       !TagLibMetadataReader.IsPlaceholderAlbum(meta.Album) &&
                       (TagLibMetadataReader.IsPlaceholderAlbum(track.Album) || isFileEmbedded)
            ? meta.Album!
            : track.Album;

        string albumArtist = track.AlbumArtist;
        if (TagLibMetadataReader.IsPlaceholderArtist(albumArtist))
        {
            if (!TagLibMetadataReader.IsPlaceholderArtist(meta.AlbumArtist))
            {
                albumArtist = meta.AlbumArtist!;
            }
            else if (!TagLibMetadataReader.IsPlaceholderArtist(artist))
            {
                albumArtist = artist;
            }
        }

        string? genre = (ov is null || !ov.HasGenreOverride) &&
                        string.IsNullOrWhiteSpace(track.Genre) &&
                        !string.IsNullOrWhiteSpace(meta.Genre)
            ? meta.Genre
            : track.Genre;

        string? finalArtKey = (ov is null || string.IsNullOrWhiteSpace(ov.ArtworkKey)) &&
                              string.IsNullOrWhiteSpace(track.ArtworkKey) &&
                              !string.IsNullOrWhiteSpace(artKey)
            ? artKey
            : track.ArtworkKey;

        double duration = track.DurationSeconds <= 0 && meta.DurationSeconds > 0
            ? meta.DurationSeconds
            : track.DurationSeconds;

        int? trackNo = meta.TrackNumber is > 0 ? meta.TrackNumber : track.TrackNumber;
        int? discNo = meta.DiscNumber is > 0 ? meta.DiscNumber : track.DiscNumber;
        bool hasEmbeddedLyrics = track.HasEmbeddedLyrics || meta.Lyrics is not null;
        bool hasUsefulMetadata = !string.IsNullOrWhiteSpace(meta.Title) ||
                                 !TagLibMetadataReader.IsPlaceholderArtist(meta.Artist) ||
                                 !TagLibMetadataReader.IsPlaceholderArtist(meta.AlbumArtist) ||
                                 !TagLibMetadataReader.IsPlaceholderAlbum(meta.Album) ||
                                 !string.IsNullOrWhiteSpace(meta.Genre) ||
                                 meta.DurationSeconds > 0 ||
                                 !string.IsNullOrWhiteSpace(artKey) ||
                                 meta.ArtworkBytes is { Length: > 0 } ||
                                 meta.Lyrics is not null;
        TrackMetadataOrigin nextOrigin = hasUsefulMetadata
            ? TrackMetadataOrigin.EmbeddedTags
            : track.EffectiveMetadataOrigin;

        return TrackMetadataEditor.ApplyMetadataOverride(track with
        {
            Title = title,
            Artist = artist,
            Album = album,
            AlbumArtist = albumArtist,
            Genre = genre,
            ArtworkKey = finalArtKey,
            DurationSeconds = duration,
            TrackNumber = trackNo,
            DiscNumber = discNo,
            HasEmbeddedLyrics = hasEmbeddedLyrics,
            MetadataOrigin = nextOrigin,
            RemoteFileSize = remoteFileSize is > 0 ? remoteFileSize : track.RemoteFileSize
        }, metadataOverrides);
    }

    public bool IsFileEmbeddedRoot(LibraryRoot root)
    {
        var provider = _providerRegistry.GetProvider(root);
        if (provider is not null)
        {
            return provider.MetadataMode == CloudMetadataMode.FileEmbedded;
        }
        return IsGoogleDriveRoot(root);
    }

    public static bool IsGoogleDriveRoot(LibraryRoot root) =>
        root.EffectiveCloudKind == RootKind.CloudGoogleDrive ||
        string.Equals(root.EffectiveProviderId, CloudProviderRegistry.BuiltinGoogleDriveId, StringComparison.OrdinalIgnoreCase);

    public static bool IsGoogleDriveTrack(Track track) =>
        string.Equals(track.CloudSource, CloudSources.GoogleDrive, StringComparison.OrdinalIgnoreCase) ||
        string.Equals(track.CloudSource, CloudProviderRegistry.BuiltinGoogleDriveId, StringComparison.OrdinalIgnoreCase);

    public bool IsFileEmbeddedTrack(Track track)
    {
        var root = _store.GetRoot(track.RootId);
        var provider = CloudStreamResolver.GetProvider(_providerRegistry, track, root);
        if (provider is not null)
        {
            return provider.MetadataMode == CloudMetadataMode.FileEmbedded;
        }
        return IsGoogleDriveTrack(track) ||
               track.MetadataOrigin is TrackMetadataOrigin.FilenameFallback or TrackMetadataOrigin.EmbeddedTags;
    }

    public bool NeedsCloudMetadataEnrichment(Track track) =>
        track.IsCloud &&
        IsFileEmbeddedTrack(track) &&
        track.EffectiveMetadataOrigin == TrackMetadataOrigin.FilenameFallback;

    public (RootKind? Kind, string? ProviderId) ResolveCloudFromManifest(CloudFolderManifest manifest, string sourceUrl)
    {
        if (!string.IsNullOrWhiteSpace(manifest.ProviderId))
        {
            var provider = _providerRegistry.GetById(manifest.ProviderId);
            RootKind kind = provider?.RootKind
                ?? (RootKindExtensions.TryParseCloudOrLegacy(manifest.CloudKind, out var parsed) && parsed.IsCloud()
                    ? parsed
                    : RootKind.CloudExtension);
            return (kind, manifest.ProviderId);
        }

        if (RootKindExtensions.TryParseCloudOrLegacy(manifest.CloudKind, out var parsedKind) && parsedKind.IsCloud())
        {
            return (parsedKind, parsedKind.BuiltinProviderId());
        }

        try
        {
            var classified = CloudUrlClassifier.Classify(sourceUrl, _providerRegistry);
            return (classified, classified.BuiltinProviderId());
        }
        catch
        {
            return (null, null);
        }
    }

    public static string? NormalizeQualityForProvider(ICloudSourceProvider provider, string? qualityId)
    {
        if (provider.AvailableQualities.Count == 0 || string.IsNullOrWhiteSpace(qualityId))
        {
            return null;
        }
        string trimmed = qualityId.Trim();
        var match = provider.AvailableQualities.FirstOrDefault(q =>
            string.Equals(q.Id.Trim(), trimmed, StringComparison.OrdinalIgnoreCase));
        return match?.Id.Trim();
    }

    public static void UpdateManifestOnDisk(
        string folderPath,
        string sourceUrl,
        string? remoteId,
        RootKind cloudKind,
        string? providerId,
        string? streamQualityId = null,
        string? downloadQualityId = null)
    {
        var existing = CloudExporter.LoadManifest(folderPath);
        var manifest = new CloudFolderManifest(
            SourceUrl: sourceUrl,
            RemoteId: remoteId ?? existing?.RemoteId,
            CloudKind: cloudKind.ToString(),
            LastSyncedUtc: existing?.LastSyncedUtc ?? DateTimeOffset.UtcNow,
            Tracks: existing?.Tracks is not null
                ? new Dictionary<string, string>(existing.Tracks, StringComparer.Ordinal)
                : new Dictionary<string, string>(StringComparer.Ordinal),
            ProviderId: providerId ?? existing?.ProviderId,
            StreamQualityId: streamQualityId,
            DownloadQualityId: downloadQualityId);
        CloudExporter.SaveManifest(folderPath, manifest);
    }

    public static (string Key, CloudTrackingInfo Value)? FindTrackedSubfolderEntry(
        Dictionary<string, CloudTrackingInfo>? map,
        string normalizedRelativePath)
    {
        if (map is null || map.Count == 0 || string.IsNullOrEmpty(normalizedRelativePath)) return null;
        if (map.TryGetValue(normalizedRelativePath, out var exact))
        {
            return (normalizedRelativePath, exact);
        }
        foreach (var kvp in map)
        {
            if (string.Equals(LibraryRoot.NormalizeFolderPath(kvp.Key), normalizedRelativePath, StringComparison.OrdinalIgnoreCase))
            {
                return (kvp.Key, kvp.Value);
            }
        }
        return null;
    }

    public static bool AreTrackedSubfoldersEqual(
        Dictionary<string, CloudTrackingInfo>? a,
        Dictionary<string, CloudTrackingInfo>? b)
    {
        int countA = a?.Count ?? 0;
        int countB = b?.Count ?? 0;
        if (countA != countB) return false;
        if (countA == 0) return true;

        foreach (var kvp in a!)
        {
            if (!b!.TryGetValue(kvp.Key, out var other)) return false;
            if (!string.Equals(kvp.Value.SourceUrl, other.SourceUrl, StringComparison.Ordinal) ||
                !string.Equals(kvp.Value.RemoteId, other.RemoteId, StringComparison.Ordinal) ||
                kvp.Value.CloudKind != other.CloudKind ||
                !string.Equals(kvp.Value.ResolvedProviderId, other.ResolvedProviderId, StringComparison.OrdinalIgnoreCase) ||
                kvp.Value.LastSynced != other.LastSynced ||
                !string.Equals(kvp.Value.Cookie, other.Cookie, StringComparison.Ordinal) ||
                !string.Equals(kvp.Value.ProxyUrl, other.ProxyUrl, StringComparison.Ordinal) ||
                !string.Equals(kvp.Value.StreamQualityId, other.StreamQualityId, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(kvp.Value.DownloadQualityId, other.DownloadQualityId, StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }
        }
        return true;
    }

    internal static long? TryGetFileLength(string filePath)
    {
        try
        {
            long len = new FileInfo(filePath).Length;
            return len > 0 ? len : null;
        }
        catch
        {
            return null;
        }
    }

    private Track MergePreviousFileEmbeddedEnrichment(Track fresh, Track old)
    {
        bool remoteSizeChanged = old.RemoteFileSize is > 0 &&
                                 fresh.RemoteFileSize is > 0 &&
                                 old.RemoteFileSize != fresh.RemoteFileSize;
        if (remoteSizeChanged)
        {
            _metadataProber.RemoveFromFailedCache(fresh.Id);
            return fresh;
        }

        TrackMetadataOrigin oldOrigin = old.EffectiveMetadataOrigin;
        TrackMetadataOrigin freshOrigin = fresh.EffectiveMetadataOrigin;
        long? mergedRemoteSize = fresh.RemoteFileSize ?? old.RemoteFileSize;

        if (oldOrigin > freshOrigin)
        {
            return fresh with
            {
                Title = !string.IsNullOrWhiteSpace(old.Title) ? old.Title : fresh.Title,
                Artist = !TagLibMetadataReader.IsPlaceholderArtist(old.Artist) ? old.Artist : fresh.Artist,
                Album = !TagLibMetadataReader.IsPlaceholderAlbum(old.Album) ? old.Album : fresh.Album,
                AlbumArtist = !TagLibMetadataReader.IsPlaceholderArtist(old.AlbumArtist) ? old.AlbumArtist : fresh.AlbumArtist,
                ArtworkKey = string.IsNullOrWhiteSpace(fresh.ArtworkKey) ? old.ArtworkKey : fresh.ArtworkKey,
                Genre = string.IsNullOrWhiteSpace(old.Genre) ? fresh.Genre : old.Genre,
                DurationSeconds = old.DurationSeconds > 0 ? old.DurationSeconds : fresh.DurationSeconds,
                TrackNumber = old.TrackNumber ?? fresh.TrackNumber,
                DiscNumber = old.DiscNumber ?? fresh.DiscNumber,
                HasEmbeddedLyrics = fresh.HasEmbeddedLyrics || old.HasEmbeddedLyrics,
                MetadataOrigin = oldOrigin,
                RemoteFileSize = mergedRemoteSize
            };
        }

        string title = !string.IsNullOrWhiteSpace(old.Title) && !string.Equals(old.Title, fresh.Title, StringComparison.Ordinal)
            ? old.Title
            : fresh.Title;
        string artist = TagLibMetadataReader.IsPlaceholderArtist(fresh.Artist) && !TagLibMetadataReader.IsPlaceholderArtist(old.Artist)
            ? old.Artist
            : fresh.Artist;
        string album = !TagLibMetadataReader.IsPlaceholderAlbum(old.Album) &&
                       !string.Equals(old.Album, fresh.Album, StringComparison.Ordinal)
            ? old.Album
            : fresh.Album;
        string albumArtist = TagLibMetadataReader.IsPlaceholderArtist(fresh.AlbumArtist) && !TagLibMetadataReader.IsPlaceholderArtist(old.AlbumArtist)
            ? old.AlbumArtist
            : fresh.AlbumArtist;
        string? artKey = string.IsNullOrWhiteSpace(fresh.ArtworkKey) ? old.ArtworkKey : fresh.ArtworkKey;
        string? genre = string.IsNullOrWhiteSpace(fresh.Genre) ? old.Genre : fresh.Genre;
        double duration = fresh.DurationSeconds <= 0 && old.DurationSeconds > 0 ? old.DurationSeconds : fresh.DurationSeconds;
        int? trackNo = old.TrackNumber ?? fresh.TrackNumber;
        int? discNo = old.DiscNumber ?? fresh.DiscNumber;

        return fresh with
        {
            Title = title,
            Artist = artist,
            Album = album,
            AlbumArtist = albumArtist,
            ArtworkKey = artKey,
            Genre = genre,
            DurationSeconds = duration,
            TrackNumber = trackNo,
            DiscNumber = discNo,
            HasEmbeddedLyrics = fresh.HasEmbeddedLyrics || old.HasEmbeddedLyrics,
            MetadataOrigin = freshOrigin,
            RemoteFileSize = mergedRemoteSize
        };
    }

    private Track MakeCloudTrack(
        LibraryRoot root,
        string trackId,
        string relPath,
        CloudPlaylistItem item,
        string fallbackAlbum,
        string albumArtist,
        string cloudSource,
        string? artworkKey,
        DateTimeOffset dateAddedUtc,
        DateTimeOffset now) =>
        _store.ApplyCurrentMetadataOverride(new Track(
            Id: trackId,
            RootId: root.Id,
            RelativePath: relPath,
            Title: item.Title,
            Artist: item.Artist,
            Album: string.IsNullOrWhiteSpace(item.Album) ? fallbackAlbum : item.Album,
            AlbumArtist: albumArtist,
            TrackNumber: item.TrackNumber,
            DiscNumber: 1,
            DurationSeconds: item.DurationSeconds,
            FileSize: 0,
            ModifiedUtc: now,
            HasEmbeddedLyrics: false,
            DateAddedUtc: dateAddedUtc,
            ArtworkKey: artworkKey,
            CloudSource: cloudSource,
            RemoteTrackId: item.RemoteTrackId,
            RemoteArtworkUrl: item.ArtworkUrl,
            MetadataOrigin: IsFileEmbeddedRoot(root) ? TrackMetadataOrigin.FilenameFallback : TrackMetadataOrigin.ProviderListing,
            RemoteFileSize: item.RemoteFileSize));

    private HttpClient CreateArtworkHttpClient(LibraryRoot root, ICloudSourceProvider? provider)
    {
        string? proxy = provider is { SupportsProxy: true } ? root.ProxyUrl : null;
        return CloudHttpHelper.CreateClient(proxy, _artworkHandler, TimeSpan.FromSeconds(15));
    }

    private async Task<string?> DownloadAndStoreArtworkAsync(
        HttpClient http,
        ICloudSourceProvider? provider,
        string url,
        CancellationToken ct)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, url);
            provider?.ConfigureArtworkRequest(req);
            using var resp = await http.SendAsync(req, ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode) return null;
            byte[] bytes = await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
            return _artwork.Store(bytes);
        }
        catch
        {
            return null;
        }
    }

    private static string MakeCloudRelativePath(CloudPlaylistItem item)
    {
        string ext = string.IsNullOrWhiteSpace(item.FileExtension)
            ? ".m4a"
            : item.FileExtension.StartsWith('.') ? item.FileExtension : "." + item.FileExtension;

        if (!string.IsNullOrWhiteSpace(item.RelativePath))
        {
            string[] rawSegments = item.RelativePath.Replace('\\', '/')
                .Split('/', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            var cleanSegments = new List<string>(rawSegments.Length);
            foreach (string seg in rawSegments)
            {
                string sanitized = GoogleDriveClient.SanitizePathSegment(seg, "Item");
                if (sanitized.Length > 0)
                {
                    cleanSegments.Add(sanitized);
                }
            }

            if (cleanSegments.Count > 0)
            {
                string last = cleanSegments[^1];
                if (string.IsNullOrEmpty(Path.GetExtension(last)))
                {
                    cleanSegments[^1] = $"{last}{ext}";
                }
                return string.Join('/', cleanSegments);
            }
        }

        string safe = item.RemoteTrackId
            .Replace('/', '_')
            .Replace('\\', '_')
            .Replace(':', '_')
            .Replace('?', '_')
            .Replace('&', '_')
            .Replace('=', '_')
            .Replace('|', '_');
        return $"{safe}{ext}";
    }
}
