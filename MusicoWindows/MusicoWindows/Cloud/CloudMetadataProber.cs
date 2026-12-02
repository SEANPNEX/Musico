using System.Net.Http;
using MusicoWindows.Core;
using MusicoWindows.Extensions;
using MusicoWindows.Models;

namespace MusicoWindows.Cloud;

public sealed record CloudMetadataProbeSettings(bool CloudMetadataProbeEnabled = true);

public sealed class CloudMetadataProbeSettingsStore
{
    private readonly string _settingsPath;
    private readonly object _lock = new();
    private CloudMetadataProbeSettings _current;

    public CloudMetadataProbeSettingsStore(string settingsPath)
    {
        _settingsPath = settingsPath;
        _current = Persistence.Load<CloudMetadataProbeSettings>(_settingsPath) ?? new CloudMetadataProbeSettings(true);
    }

    public bool IsEnabled
    {
        get
        {
            lock (_lock)
            {
                return _current.CloudMetadataProbeEnabled;
            }
        }
    }

    public void SetEnabled(bool enabled)
    {
        lock (_lock)
        {
            if (_current.CloudMetadataProbeEnabled == enabled) return;
            _current = _current with { CloudMetadataProbeEnabled = enabled };
            Persistence.Save(_current, _settingsPath);
        }
    }
}

/// <summary>
/// Lazy background metadata prober for cloud audio sources whose listings only expose
/// file names (such as Google Drive or FileEmbedded extensions). Reads up to 4 MB per track
/// via HTTP Range requests, prioritizes the folder the user is currently viewing, and
/// caps concurrency to 3 workers.
/// </summary>
public sealed class CloudMetadataProber : IDisposable
{
    public const int MaxWorkers = 3;

    private readonly CloudProviderRegistry _providerRegistry;
    private readonly ExtensionStore? _extensions;
    private readonly CloudAudioCache? _cloudCache;
    private readonly IMetadataReader _reader;
    private readonly ArtworkCache _artwork;
    private readonly Func<string, Track?> _trackLookup;
    private readonly Func<Guid, LibraryRoot?> _rootLookup;
    private readonly Func<bool> _isEnabled;
    private readonly Action<string, TrackMetadata, string?, long?> _applyEnrichment;
    private readonly HttpMessageHandler? _httpHandler;
    private readonly Action? _onIdle;

    private readonly object _lock = new();
    private readonly List<string> _pendingIds = new();
    private readonly HashSet<string> _queuedOrRunningIds = new(StringComparer.Ordinal);
    private readonly HashSet<string> _failedIds = new(StringComparer.Ordinal);
    private readonly Dictionary<string, HttpClient> _httpClients = new(StringComparer.Ordinal);
    private readonly CancellationTokenSource _disposeCts = new();

    private Guid? _priorityRootId;
    private string _priorityFolderPath = string.Empty;
    private int _activeWorkers;
    private TaskCompletionSource<bool>? _idleTcs;
    private bool _disposed;

    public CloudMetadataProber(
        CloudProviderRegistry providerRegistry,
        ExtensionStore? extensions,
        CloudAudioCache? cloudCache,
        IMetadataReader reader,
        ArtworkCache artwork,
        Func<string, Track?> trackLookup,
        Func<Guid, LibraryRoot?> rootLookup,
        Func<bool> isEnabled,
        Action<string, TrackMetadata, string?, long?> applyEnrichment,
        HttpMessageHandler? httpHandler = null,
        Action? onIdle = null)
    {
        _providerRegistry = providerRegistry ?? throw new ArgumentNullException(nameof(providerRegistry));
        _extensions = extensions;
        _cloudCache = cloudCache;
        _reader = reader ?? throw new ArgumentNullException(nameof(reader));
        _artwork = artwork ?? throw new ArgumentNullException(nameof(artwork));
        _trackLookup = trackLookup ?? throw new ArgumentNullException(nameof(trackLookup));
        _rootLookup = rootLookup ?? throw new ArgumentNullException(nameof(rootLookup));
        _isEnabled = isEnabled ?? throw new ArgumentNullException(nameof(isEnabled));
        _applyEnrichment = applyEnrichment ?? throw new ArgumentNullException(nameof(applyEnrichment));
        _httpHandler = httpHandler;
        _onIdle = onIdle;
    }

    public int PendingCount
    {
        get
        {
            lock (_lock)
            {
                return _pendingIds.Count;
            }
        }
    }

    public int ActiveWorkers
    {
        get
        {
            lock (_lock)
            {
                return _activeWorkers;
            }
        }
    }

    public int FailedCount
    {
        get
        {
            lock (_lock)
            {
                return _failedIds.Count;
            }
        }
    }

    public void SetPrioritizedFolder(Guid rootId, string? relativeFolderPath)
    {
        lock (_lock)
        {
            _priorityRootId = rootId;
            _priorityFolderPath = NormalizeFolderPath(relativeFolderPath);
        }
    }

    public void ClearFailedCache()
    {
        lock (_lock)
        {
            _failedIds.Clear();
        }
    }

    public void RemoveFromFailedCache(string trackId)
    {
        if (string.IsNullOrWhiteSpace(trackId)) return;
        lock (_lock)
        {
            _failedIds.Remove(trackId);
        }
    }

    public void Enqueue(IEnumerable<Track> tracks)
    {
        if (tracks is null || !_isEnabled()) return;

        bool startedAny = false;
        lock (_lock)
        {
            if (_disposed) return;

            foreach (var track in tracks)
            {
                if (!ShouldConsiderLocked(track)) continue;
                if (_queuedOrRunningIds.Add(track.Id))
                {
                    _pendingIds.Add(track.Id);
                    startedAny = true;
                }
            }

            if (startedAny || (_pendingIds.Count > 0 && _activeWorkers < MaxWorkers))
            {
                PumpWorkersLocked();
            }
        }
    }

    public Task WaitForIdleAsync(CancellationToken ct = default)
    {
        TaskCompletionSource<bool>? tcs;
        lock (_lock)
        {
            if (_pendingIds.Count == 0 && _activeWorkers == 0)
            {
                return Task.CompletedTask;
            }
            _idleTcs ??= new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            tcs = _idleTcs;
        }
        return ct.CanBeCanceled ? tcs.Task.WaitAsync(ct) : tcs.Task;
    }

    private bool ShouldConsiderLocked(Track track)
    {
        if (!track.IsCloud) return false;
        if (track.EffectiveMetadataOrigin != TrackMetadataOrigin.FilenameFallback) return false;
        if (_failedIds.Contains(track.Id)) return false;

        var root = _rootLookup(track.RootId);
        var provider = CloudStreamResolver.GetProvider(_providerRegistry, track, root);
        return provider is { IsAvailable: true, MetadataMode: CloudMetadataMode.FileEmbedded };
    }

    private void PumpWorkersLocked()
    {
        if (_disposed || !_isEnabled()) return;

        while (_activeWorkers < MaxWorkers && _pendingIds.Count > 0)
        {
            _activeWorkers++;
            _ = Task.Run(WorkerLoopAsync);
        }
    }

    private async Task WorkerLoopAsync()
    {
        try
        {
            while (!_disposeCts.IsCancellationRequested && _isEnabled())
            {
                string? trackId;
                lock (_lock)
                {
                    if (_disposed || _pendingIds.Count == 0 || !_isEnabled())
                    {
                        break;
                    }
                    trackId = DequeueNextTrackIdLocked();
                }

                if (trackId is null) break;

                try
                {
                    await ProbeTrackAsync(trackId, _disposeCts.Token).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (_disposeCts.IsCancellationRequested)
                {
                    break;
                }
                catch
                {
                    lock (_lock)
                    {
                        _failedIds.Add(trackId);
                    }
                }
                finally
                {
                    lock (_lock)
                    {
                        _queuedOrRunningIds.Remove(trackId);
                    }
                }
            }
        }
        finally
        {
            bool shouldFlushIdle = false;
            lock (_lock)
            {
                if (_activeWorkers == 1 && (_pendingIds.Count == 0 || !_isEnabled() || _disposed))
                {
                    shouldFlushIdle = true;
                }
            }
            if (shouldFlushIdle)
            {
                try
                {
                    _onIdle?.Invoke();
                }
                catch
                {
                    // Best-effort idle flush.
                }
            }

            TaskCompletionSource<bool>? toComplete = null;
            lock (_lock)
            {
                _activeWorkers = Math.Max(0, _activeWorkers - 1);
                if (_activeWorkers == 0 && (_pendingIds.Count == 0 || !_isEnabled() || _disposed))
                {
                    if (!_isEnabled() || _disposed)
                    {
                        foreach (string id in _pendingIds)
                        {
                            _queuedOrRunningIds.Remove(id);
                        }
                        _pendingIds.Clear();
                    }
                    toComplete = _idleTcs;
                    _idleTcs = null;
                }
                else if (_pendingIds.Count > 0 && _activeWorkers < MaxWorkers && !_disposed && _isEnabled())
                {
                    PumpWorkersLocked();
                }
            }
            toComplete?.TrySetResult(true);
        }
    }

    private string? DequeueNextTrackIdLocked()
    {
        if (_pendingIds.Count == 0) return null;

        if (_priorityRootId is Guid rootId)
        {
            int childIdx = -1;
            int ancestorIdx = -1;
            int rootIdx = -1;

            for (int i = 0; i < _pendingIds.Count; i++)
            {
                var track = _trackLookup(_pendingIds[i]);
                if (track is null || track.RootId != rootId) continue;

                string folder = NormalizeFolderPath(track.FolderPath);
                if (string.Equals(folder, _priorityFolderPath, StringComparison.OrdinalIgnoreCase))
                {
                    string exact = _pendingIds[i];
                    _pendingIds.RemoveAt(i);
                    return exact;
                }

                if (!string.IsNullOrEmpty(_priorityFolderPath))
                {
                    if (childIdx < 0 && folder.StartsWith(_priorityFolderPath + "/", StringComparison.OrdinalIgnoreCase))
                    {
                        childIdx = i;
                    }
                    else if (ancestorIdx < 0 && !string.IsNullOrEmpty(folder) &&
                             _priorityFolderPath.StartsWith(folder + "/", StringComparison.OrdinalIgnoreCase))
                    {
                        ancestorIdx = i;
                    }
                }
                if (rootIdx < 0) rootIdx = i;
            }

            int chosen = childIdx >= 0 ? childIdx : (ancestorIdx >= 0 ? ancestorIdx : rootIdx);
            if (chosen >= 0)
            {
                string id = _pendingIds[chosen];
                _pendingIds.RemoveAt(chosen);
                return id;
            }
        }

        string first = _pendingIds[0];
        _pendingIds.RemoveAt(0);
        return first;
    }

    private async Task ProbeTrackAsync(string trackId, CancellationToken ct)
    {
        var track = _trackLookup(trackId);
        if (track is null || !track.IsCloud) return;
        if (track.EffectiveMetadataOrigin != TrackMetadataOrigin.FilenameFallback) return;

        var root = _rootLookup(track.RootId);
        var provider = CloudStreamResolver.GetProvider(_providerRegistry, track, root);
        if (provider is not { IsAvailable: true, MetadataMode: CloudMetadataMode.FileEmbedded })
        {
            return;
        }

        // Fast-path: if the track already exists in CloudAudioCache, parse tags directly from disk.
        if (_cloudCache?.TryGetCachedPath(track.Id) is string cachedPath && File.Exists(cachedPath))
        {
            var localMeta = await _reader.ReadAsync(cachedPath, ct).ConfigureAwait(false);
            if (!HasUsefulMetadata(localMeta))
            {
                return;
            }
            long? localSize = null;
            try { localSize = new FileInfo(cachedPath).Length; } catch { /* ignore */ }
            string? localArtKey = string.IsNullOrWhiteSpace(track.ArtworkKey) && localMeta.ArtworkBytes is { Length: > 0 }
                ? _artwork.Store(localMeta.ArtworkBytes)
                : null;
            _applyEnrichment(track.Id, localMeta, localArtKey, localSize);
            return;
        }

        CloudAudioStream streamInfo = await CloudStreamResolver.ResolveAsync(
            _providerRegistry,
            track,
            root,
            _extensions,
            forceRefresh: false,
            ct: ct,
            purpose: CloudStreamPurpose.Stream).ConfigureAwait(false);

        string? proxy = provider.SupportsProxy && !string.IsNullOrWhiteSpace(root?.ProxyUrl)
            ? root.ProxyUrl
            : null;
        var http = GetOrCreateHttpClient(proxy);

        var probeResult = await AudioHeaderParser.ParseFromHttpRangeAsync(
            http,
            streamInfo.Url,
            streamInfo.Headers,
            knownFileSize: streamInfo.ContentLength ?? track.RemoteFileSize,
            ct: ct).ConfigureAwait(false);

        if (probeResult is null || !HasUsefulMetadata(probeResult.Metadata))
        {
            lock (_lock)
            {
                _failedIds.Add(track.Id);
            }
            return;
        }

        string? artKey = string.IsNullOrWhiteSpace(track.ArtworkKey) && probeResult.Metadata.ArtworkBytes is { Length: > 0 }
            ? _artwork.Store(probeResult.Metadata.ArtworkBytes)
            : null;

        _applyEnrichment(track.Id, probeResult.Metadata, artKey, probeResult.TotalBytes);
    }

    private static bool HasUsefulMetadata(TrackMetadata meta) =>
        !string.IsNullOrWhiteSpace(meta.Title) ||
        !TagLibMetadataReader.IsPlaceholderArtist(meta.Artist) ||
        !TagLibMetadataReader.IsPlaceholderArtist(meta.AlbumArtist) ||
        !TagLibMetadataReader.IsPlaceholderAlbum(meta.Album) ||
        !string.IsNullOrWhiteSpace(meta.Genre) ||
        meta.DurationSeconds > 0 ||
        meta.ArtworkBytes is { Length: > 0 } ||
        meta.Lyrics is not null;

    private static string NormalizeFolderPath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return string.Empty;
        return path.Replace('\\', '/').Trim().Trim('/');
    }

    private HttpClient GetOrCreateHttpClient(string? proxyUrl)
    {
        string key = proxyUrl?.Trim() ?? string.Empty;
        lock (_lock)
        {
            if (_httpClients.TryGetValue(key, out var existing))
            {
                return existing;
            }
            var created = CloudHttpHelper.CreateClient(
                string.IsNullOrEmpty(key) ? null : key,
                _httpHandler,
                TimeSpan.FromSeconds(25));
            _httpClients[key] = created;
            return created;
        }
    }

    public void Dispose()
    {
        List<HttpClient> clientsToDispose;
        lock (_lock)
        {
            if (_disposed) return;
            _disposed = true;
            foreach (string id in _pendingIds)
            {
                _queuedOrRunningIds.Remove(id);
            }
            _pendingIds.Clear();
            clientsToDispose = _httpClients.Values.ToList();
            _httpClients.Clear();
            _idleTcs?.TrySetResult(true);
            _idleTcs = null;
        }

        _disposeCts.Cancel();
        _disposeCts.Dispose();
        foreach (var client in clientsToDispose)
        {
            client.Dispose();
        }
    }
}
