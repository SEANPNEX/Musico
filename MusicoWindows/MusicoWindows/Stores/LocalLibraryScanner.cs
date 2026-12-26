using System.Diagnostics;
using MusicoWindows.Cloud;
using MusicoWindows.Core;
using MusicoWindows.Models;

namespace MusicoWindows.Stores;

internal sealed record LocalRootScanInput(
    LibraryRoot Root,
    string RootPath,
    IReadOnlyList<Track> ExistingTracks);

internal sealed record LocalRootScanOutcome(
    Guid RootId,
    string RootPath,
    bool WasUnreachable,
    IReadOnlyList<(string RelativeFolder, CloudFolderManifest Manifest)> Manifests,
    IReadOnlyList<Track> ScannedTracks,
    IReadOnlySet<string> RemovedTrackIds);

internal sealed record LocalScanResult(
    IReadOnlyList<LocalRootScanOutcome> Outcomes,
    int PendingCount,
    int CompletedCount);

/// <summary>
/// Scans local library roots off the UI thread: performs directory traversal, unchanged-track filtering,
/// and sibling cover probing inside <see cref="Task.Run"/>, reads pending metadata with bounded parallelism
/// (<see cref="MaxMetadataParallelism"/> = 4), throttles progress updates (100ms), and returns structured
/// per-root results for atomic merge under <c>_libraryMutationLock</c>.
/// </summary>
internal sealed class LocalLibraryScanner
{
    public const int MaxMetadataParallelism = 4;
    public const int ProgressThrottleMs = 100;

    private readonly IMetadataReader _reader;
    private readonly ArtworkCache _artwork;
    private readonly int _scanBatchSize;

    private sealed record PendingReadItem(
        LibraryRoot Root,
        string RootPath,
        ScannedFile File,
        Track? Old);

    private sealed class RootWorkState
    {
        public required LocalRootScanInput Input { get; init; }
        public bool WasUnreachable { get; set; }
        public List<(string RelativeFolder, CloudFolderManifest Manifest)> Manifests { get; } = new();
        public List<Track> UnchangedTracks { get; } = new();
        public List<int> PendingIndices { get; } = new();
        public HashSet<string> RemovedIds { get; } = new(StringComparer.Ordinal);
    }

    public LocalLibraryScanner(IMetadataReader reader, ArtworkCache artwork, int scanBatchSize)
    {
        _reader = reader;
        _artwork = artwork;
        _scanBatchSize = Math.Max(scanBatchSize, 1);
    }

    public async Task<LocalScanResult> ScanAsync(
        IReadOnlyList<LocalRootScanInput> inputs,
        IReadOnlyDictionary<string, TrackMetadataOverride> metadataOverridesSnapshot,
        bool rereadAll,
        Action<int, int> onProgress,
        Action<IReadOnlyDictionary<Guid, List<Track>>> onIntermediateBatch,
        CancellationToken ct = default)
    {
        if (inputs.Count == 0)
        {
            onProgress(0, 0);
            return new LocalScanResult(Array.Empty<LocalRootScanOutcome>(), 0, 0);
        }

        // Phase 1: Directory walk + unchanged filtering + sibling cover probing all off UI thread.
        var (rootStates, pending) = await Task.Run(() =>
            DiscoverAndPartition(inputs, metadataOverridesSnapshot, rereadAll), ct).ConfigureAwait(false);

        onProgress(0, pending.Count);

        var readResults = new Track?[pending.Count];
        int completedCount = 0;

        if (pending.Count > 0)
        {
            var now = DateTimeOffset.UtcNow;
            var progressStopwatch = Stopwatch.StartNew();
            object progressLock = new();
            long lastProgressReportMs = -ProgressThrottleMs;
            int nextBatchThreshold = _scanBatchSize;

            var parallelOptions = new ParallelOptions
            {
                MaxDegreeOfParallelism = MaxMetadataParallelism,
                CancellationToken = ct
            };

            await Parallel.ForEachAsync(Enumerable.Range(0, pending.Count), parallelOptions, async (index, token) =>
            {
                var item = pending[index];
                string fullPath = FolderScanner.CombinePath(item.RootPath, item.File.RelativePath);

                var meta = await _reader.ReadAsync(fullPath, token).ConfigureAwait(false);
                string? artKey = meta.ArtworkBytes is { Length: > 0 } ? _artwork.Store(meta.ArtworkBytes) : null;
                var track = MakeRawTrack(item.Root, item.File, meta, artKey, item.Old?.DateAddedUtc ?? now);
                Volatile.Write(ref readResults[index], track);

                int done = Interlocked.Increment(ref completedCount);
                bool emitBatch = false;
                bool emitProgress = false;

                lock (progressLock)
                {
                    if (done < pending.Count && done >= nextBatchThreshold)
                    {
                        while (nextBatchThreshold <= done)
                        {
                            nextBatchThreshold += _scanBatchSize;
                        }
                        emitBatch = true;
                        emitProgress = true;
                        lastProgressReportMs = progressStopwatch.ElapsedMilliseconds;
                    }
                    else
                    {
                        long elapsed = progressStopwatch.ElapsedMilliseconds;
                        if (done == pending.Count || elapsed - lastProgressReportMs >= ProgressThrottleMs)
                        {
                            emitProgress = true;
                            lastProgressReportMs = elapsed;
                        }
                    }
                }

                if (emitProgress)
                {
                    onProgress(done, pending.Count);
                }

                if (emitBatch)
                {
                    var batchByRoot = BuildSnapshotByRoot(rootStates, pending, readResults, includeOldFallbacks: true);
                    onIntermediateBatch(batchByRoot);
                }
            }).ConfigureAwait(false);

            onProgress(completedCount, pending.Count);
        }

        // Phase 3: Build final structured per-root outcomes.
        var outcomes = new List<LocalRootScanOutcome>(rootStates.Count);
        foreach (var state in rootStates)
        {
            if (state.WasUnreachable)
            {
                outcomes.Add(new LocalRootScanOutcome(
                    state.Input.Root.Id,
                    state.Input.RootPath,
                    WasUnreachable: true,
                    Manifests: Array.Empty<(string, CloudFolderManifest)>(),
                    ScannedTracks: state.Input.ExistingTracks,
                    RemovedTrackIds: state.RemovedIds));
                continue;
            }

            var tracksForRoot = new List<Track>(state.UnchangedTracks.Count + state.PendingIndices.Count);
            tracksForRoot.AddRange(state.UnchangedTracks);
            foreach (int idx in state.PendingIndices)
            {
                var built = Volatile.Read(ref readResults[idx]);
                if (built is not null)
                {
                    tracksForRoot.Add(built);
                }
            }

            outcomes.Add(new LocalRootScanOutcome(
                state.Input.Root.Id,
                state.Input.RootPath,
                WasUnreachable: false,
                Manifests: state.Manifests,
                ScannedTracks: tracksForRoot,
                RemovedTrackIds: state.RemovedIds));
        }

        return new LocalScanResult(outcomes, pending.Count, completedCount);
    }

    private static (List<RootWorkState> States, List<PendingReadItem> Pending) DiscoverAndPartition(
        IReadOnlyList<LocalRootScanInput> inputs,
        IReadOnlyDictionary<string, TrackMetadataOverride> metadataOverridesSnapshot,
        bool rereadAll)
    {
        var states = new List<RootWorkState>(inputs.Count);
        var pending = new List<PendingReadItem>();

        foreach (var input in inputs)
        {
            var state = new RootWorkState { Input = input };
            states.Add(state);

            var (scanned, manifestFolders) = FolderScanner.ScanWithManifests(input.RootPath);
            if (scanned is null ||
                (scanned.Count == 0 && input.ExistingTracks.Count > 0 && input.Root.Kind == RootKind.Picked))
            {
                state.WasUnreachable = true;
                continue;
            }

            // Pre-load manifests off-lock inside Task.Run so LibraryStore never does disk I/O under _libraryMutationLock.
            foreach (string relDir in manifestFolders)
            {
                string normRel = LibraryRoot.NormalizeFolderPath(relDir);
                if (normRel.Length == 0 || input.Root.IsExcluded(normRel)) continue;

                string fullDir = FolderScanner.CombinePath(input.RootPath, normRel);
                var manifest = CloudExporter.LoadManifest(fullDir);
                if (manifest is not null)
                {
                    state.Manifests.Add((normRel, manifest));
                }
            }

            var existingByRel = new Dictionary<string, Track>(input.ExistingTracks.Count, StringComparer.Ordinal);
            foreach (var t in input.ExistingTracks)
            {
                existingByRel.TryAdd(t.RelativePath, t);
            }

            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (var file in scanned)
            {
                if (input.Root.IsExcluded(file.RelativePath)) continue;
                if (!seen.Add(file.RelativePath)) continue;

                if (!rereadAll
                    && existingByRel.TryGetValue(file.RelativePath, out var old)
                    && old.FileSize == file.FileSize
                    && (Math.Abs((old.ModifiedUtc - file.ModifiedUtc).TotalSeconds) < 0.001 ||
                        (metadataOverridesSnapshot.TryGetValue(old.Id, out var ov) &&
                         ov.EditedUtc is DateTimeOffset edited &&
                         file.ModifiedUtc <= edited))
                    && !(old.ArtworkKey is null &&
                         ImageFormatHelper.FindSiblingCoverPath(FolderScanner.CombinePath(input.RootPath, file.RelativePath)) is not null))
                {
                    state.UnchangedTracks.Add(old);
                }
                else
                {
                    existingByRel.TryGetValue(file.RelativePath, out var oldTrack);
                    int idx = pending.Count;
                    pending.Add(new PendingReadItem(input.Root, input.RootPath, file, oldTrack));
                    state.PendingIndices.Add(idx);
                }
            }

            foreach (var kvp in existingByRel)
            {
                if (!seen.Contains(kvp.Key))
                {
                    state.RemovedIds.Add(kvp.Value.Id);
                }
            }
        }

        return (states, pending);
    }

    private static Dictionary<Guid, List<Track>> BuildSnapshotByRoot(
        List<RootWorkState> states,
        List<PendingReadItem> pending,
        Track?[] readResults,
        bool includeOldFallbacks)
    {
        var map = new Dictionary<Guid, List<Track>>(states.Count);
        foreach (var state in states)
        {
            if (state.WasUnreachable) continue;
            var list = new List<Track>(state.UnchangedTracks.Count + state.PendingIndices.Count);
            list.AddRange(state.UnchangedTracks);
            foreach (int idx in state.PendingIndices)
            {
                var built = Volatile.Read(ref readResults[idx]);
                if (built is not null)
                {
                    list.Add(built);
                }
                else if (includeOldFallbacks && pending[idx].Old is { } old)
                {
                    list.Add(old);
                }
            }
            map[state.Input.Root.Id] = list;
        }
        return map;
    }

    internal static Track MakeRawTrack(
        LibraryRoot root,
        ScannedFile file,
        TrackMetadata metadata,
        string? artworkKey,
        DateTimeOffset dateAdded)
    {
        string fileName = Path.GetFileName(file.RelativePath);
        string titleFallback = Path.GetFileNameWithoutExtension(fileName);
        int lastSlash = file.RelativePath.LastIndexOf('/');
        string folderName = lastSlash > 0
            ? Path.GetFileName(file.RelativePath[..lastSlash])
            : string.Empty;

        string artist = metadata.Artist ?? "Unknown Artist";
        return new Track(
            Id: Track.MakeId(root.Id, file.RelativePath),
            RootId: root.Id,
            RelativePath: file.RelativePath,
            Title: metadata.Title ?? titleFallback,
            Artist: artist,
            Album: metadata.Album ?? (string.IsNullOrEmpty(folderName) ? "Unknown Album" : folderName),
            AlbumArtist: metadata.AlbumArtist ?? artist,
            TrackNumber: metadata.TrackNumber,
            DiscNumber: metadata.DiscNumber,
            DurationSeconds: metadata.DurationSeconds,
            FileSize: file.FileSize,
            ModifiedUtc: file.ModifiedUtc,
            HasEmbeddedLyrics: metadata.Lyrics is not null,
            DateAddedUtc: dateAdded,
            ArtworkKey: artworkKey,
            Genre: metadata.Genre);
    }
}
