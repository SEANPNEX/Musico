using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using MusicoWindows.Audio;
using MusicoWindows.Core;
using MusicoWindows.Models;
using MusicoWindows.Stores;
using MusicoWindows.Theme;
using Xunit;

namespace MusicoWindows.Tests;

[CollectionDefinition("SecretProtector", DisableParallelization = true)]
public sealed class SecretProtectorCollection { }

public sealed class WindowsCoreHardeningTests
{
    private sealed class FakeAudioEngine : IAudioEngine
    {
        public float Volume { get; set; } = 1.0f;
        public double CurrentTimeSeconds { get; private set; }
        public double DurationSeconds { get; private set; } = 120.0;
        public bool IsPlaying { get; private set; }
        public event Action? TrackEnded;
        public event Action<string>? PlaybackError;

        public void Load(string path)
        {
            DurationSeconds = 120.0;
            CurrentTimeSeconds = 0;
            IsPlaying = false;
        }

        public void Play() => IsPlaying = true;
        public void Pause() => IsPlaying = false;
        public void Seek(double seconds) => CurrentTimeSeconds = Math.Clamp(seconds, 0, DurationSeconds);
        public void Unload()
        {
            IsPlaying = false;
            CurrentTimeSeconds = 0;
            DurationSeconds = 0;
        }

        public void ApplyEq(EqSettings settings) { }
        public void Dispose() => Unload();
        public void SuppressWarnings() { _ = TrackEnded; _ = PlaybackError; }
    }

    private sealed class CapturingSyncContext : SynchronizationContext
    {
        public int PostCount => _postCount;
        private int _postCount;
        public ConcurrentQueue<Action> PostedActions { get; } = new();

        public override void Post(SendOrPostCallback d, object? state)
        {
            Interlocked.Increment(ref _postCount);
            PostedActions.Enqueue(() => d(state));
        }

        public void DrainAll()
        {
            var prev = Current;
            SetSynchronizationContext(this);
            try
            {
                while (PostedActions.TryDequeue(out var action))
                {
                    action();
                }
            }
            finally
            {
                SetSynchronizationContext(prev);
            }
        }
    }

    private sealed class SlowStubMetadataReader : IMetadataReader
    {
        private readonly int _delayMs;
        public SlowStubMetadataReader(int delayMs) => _delayMs = delayMs;

        public async Task<TrackMetadata> ReadAsync(string filePath, CancellationToken ct = default)
        {
            if (_delayMs > 0)
            {
                await Task.Delay(_delayMs, ct).ConfigureAwait(false);
            }
            string stem = Path.GetFileNameWithoutExtension(filePath);
            return new TrackMetadata(
                Title: stem,
                Artist: "Scanned Artist",
                Album: "Scanned Album",
                DurationSeconds: 180);
        }
    }

    [Fact]
    public void LibraryIndex_TenThousandTracksNestedFolders_IsCorrectAndFast()
    {
        Guid rootA = Guid.NewGuid();
        Guid rootB = Guid.NewGuid();
        var tracks = new List<Track>(10_000);

        // 10,000 tracks across 50 top-level folders x 4 nested subfolders x 50 tracks (split across 2 roots)
        int seq = 0;
        for (int g = 0; g < 50; g++)
        {
            Guid root = g < 40 ? rootA : rootB;
            string top = $"Genre_{g:D2}";
            for (int sub = 0; sub < 4; sub++)
            {
                string subFolder = $"{top}/Album_{sub:D2}";
                for (int t = 0; t < 50; t++)
                {
                    string rel = $"{subFolder}/track_{t:D3}.mp3";
                    tracks.Add(TestHelpers.MakeTrack(
                        rel,
                        rootId: root,
                        title: $"Song {seq:D5}",
                        artist: $"Artist {g % 20:D2}",
                        album: $"Album {g:D2}_{sub:D2}"));
                    seq++;
                }
            }
        }

        var sw = Stopwatch.StartNew();
        var index = LibraryIndex.Build(tracks);
        var buildElapsed = sw.Elapsed;

        Assert.Equal(10_000, index.Tracks.Count);
        Assert.Equal(10_000, index.ById.Count);
        Assert.Equal(200, index.Albums.Count);
        Assert.Equal(20, index.Artists.Count);

        // O(direct subfolders) counts
        sw.Restart();
        var rootACounts = index.GetDirectSubfolderCounts(rootA, string.Empty);
        var genre0Counts = index.GetDirectSubfolderCounts(rootA, "Genre_00");
        var countsElapsed = sw.Elapsed;

        Assert.Equal(40, rootACounts.Count);
        Assert.All(rootACounts.Values, c => Assert.Equal(200, c));
        Assert.Equal(4, genre0Counts.Count);
        Assert.All(genre0Counts.Values, c => Assert.Equal(50, c));

        // Direct folder contents
        var (topFolders, rootDirect) = index.GetFolderContents(rootA, string.Empty);
        Assert.Equal(40, topFolders.Count);
        Assert.Empty(rootDirect);

        var (leafSubfolders, leafTracks) = index.GetFolderContents(rootA, "Genre_00/Album_00");
        Assert.Empty(leafSubfolders);
        Assert.Equal(50, leafTracks.Count);
        Assert.Equal("track_000.mp3", leafTracks[0].FileName);
        Assert.Equal("track_049.mp3", leafTracks[^1].FileName);

        // GetTracksUnder without FolderViewPrefs
        sw.Restart();
        var underGenre0 = index.GetTracksUnder(rootA, "Genre_00");
        var underNoPrefsElapsed = sw.Elapsed;
        Assert.Equal(200, underGenre0.Count);
        Assert.Equal("Genre_00/Album_00/track_000.mp3", underGenre0[0].RelativePath);
        Assert.Equal("Genre_00/Album_03/track_049.mp3", underGenre0[^1].RelativePath);

        // GetTracksUnder with FolderViewPrefs (NameDescending + Custom order on nested subfolder)
        var customIds = leafTracks.Select(t => t.Id).Reverse().ToList();
        var prefs = new Dictionary<string, FolderViewPrefs>(StringComparer.Ordinal)
        {
            [LibraryStore.MakeFolderOrderKey(rootA, "Genre_00/Album_00")] = new FolderViewPrefs(TrackSortMode.Custom, customIds),
            [LibraryStore.MakeFolderOrderKey(rootA, "Genre_00/Album_01")] = new FolderViewPrefs(TrackSortMode.NameDescending)
        };

        sw.Restart();
        var underWithPrefs = index.GetTracksUnder(rootA, "Genre_00", prefs);
        var underWithPrefsElapsed = sw.Elapsed;
        Assert.Equal(200, underWithPrefs.Count);
        Assert.Equal(customIds, underWithPrefs.Take(50).Select(t => t.Id));
        Assert.Equal(
            index.GetFolderContents(rootA, "Genre_00/Album_01").Tracks.OrderByDescending(t => t.Title, StringComparer.CurrentCultureIgnoreCase).Select(t => t.Id),
            underWithPrefs.Skip(50).Take(50).Select(t => t.Id));

        Assert.True(buildElapsed < TimeSpan.FromSeconds(3), $"Build took {buildElapsed}");
        Assert.True(countsElapsed < TimeSpan.FromMilliseconds(500), $"Counts took {countsElapsed}");
        Assert.True(underNoPrefsElapsed < TimeSpan.FromMilliseconds(500), $"GetTracksUnder (no prefs) took {underNoPrefsElapsed}");
        Assert.True(underWithPrefsElapsed < TimeSpan.FromMilliseconds(500), $"GetTracksUnder (with prefs) took {underWithPrefsElapsed}");
    }

    [Fact]
    public async Task LibraryStore_ConcurrentScanMetadataEditsPlaylistsFavouritesAndFlush_PreservesAllUserMutations()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();

        for (int i = 0; i < 24; i++)
        {
            TestHelpers.TouchFile(musicDir, $"Folder{i % 4}/song_{i:D2}.mp3");
        }

        var artwork = new ArtworkCache(Path.Combine(stateDir, "Artwork"));
        var reader = new SlowStubMetadataReader(delayMs: 8);
        using var store = new LibraryStore(stateDir, musicDir, reader, artwork, scanBatchSize: 6);
        await store.RescanAsync();
        Assert.Equal(24, store.Tracks.Count);

        var track0 = store.Tracks[0];
        var batchTargets = store.Tracks.Skip(1).Take(4).Select(t => t.Id).ToList();
        var favTargets = store.Tracks.Skip(5).Take(6).Select(t => t.Id).ToList();

        // Add new files so the concurrent rescan has pending reads while mutations run.
        for (int i = 24; i < 40; i++)
        {
            TestHelpers.TouchFile(musicDir, $"Folder{i % 4}/song_{i:D2}.mp3");
        }

        var scanTask = store.RescanAsync();
        var singleEditTask = Task.Run(() => store.UpdateTrackMetadataAsync(
            track0.Id,
            title: "Edited Concurrent Title",
            artist: "Edited Concurrent Artist",
            album: "Edited Concurrent Album",
            genre: "Ambient"));
        var batchEditTask = Task.Run(() => store.BatchUpdateTrackMetadataAsync(
            batchTargets,
            artist: "Batch Artist",
            album: "Batch Album"));
        var playlistTask = Task.Run(() =>
        {
            Guid plId = store.CreatePlaylist("Concurrent Mix");
            store.AddToPlaylist([track0.Id, .. batchTargets], plId);
            return plId;
        });
        var favTask = Task.Run(() =>
        {
            foreach (string id in favTargets)
            {
                store.ToggleFavourite(id);
            }
        });
        var queryReaderTask = Task.Run(() =>
        {
            for (int r = 0; r < 50; r++)
            {
                _ = store.Tracks.Count;
                _ = store.GetDirectSubfolderCounts(LibraryRoot.AppFolderId, string.Empty);
                _ = store.GetTracksUnder(LibraryRoot.AppFolderId, string.Empty);
                _ = store.Search("song");
            }
        });

        await Task.WhenAll(scanTask, singleEditTask, batchEditTask, playlistTask, favTask, queryReaderTask);
        Guid createdPlaylistId = await playlistTask;
        store.Flush();

        Assert.Equal(40, store.Tracks.Count);

        var edited0 = store.GetTrack(track0.Id)!;
        Assert.Equal("Edited Concurrent Title", edited0.Title);
        Assert.Equal("Edited Concurrent Artist", edited0.Artist);
        Assert.Equal("Edited Concurrent Album", edited0.Album);
        Assert.Equal("Ambient", edited0.Genre);

        foreach (string id in batchTargets)
        {
            var bt = store.GetTrack(id)!;
            Assert.Equal("Batch Artist", bt.Artist);
            Assert.Equal("Batch Album", bt.Album);
        }

        foreach (string id in favTargets)
        {
            Assert.True(store.IsFavourite(id));
        }

        var pl = Assert.Single(store.Playlists, p => p.Id == createdPlaylistId);
        Assert.Equal(5, pl.TrackIds.Count);

        // Reload from disk and confirm zero lost user overrides, favourites, or playlists
        using var reloaded = new LibraryStore(stateDir, musicDir, new SlowStubMetadataReader(0), artwork);
        Assert.Equal(40, reloaded.Tracks.Count);
        Assert.Equal("Edited Concurrent Title", reloaded.GetTrack(track0.Id)?.Title);
        Assert.Equal("Batch Artist", reloaded.GetTrack(batchTargets[0])?.Artist);
        Assert.All(favTargets, id => Assert.True(reloaded.IsFavourite(id)));
        Assert.Contains(reloaded.Playlists, p => p.Id == createdPlaylistId && p.TrackIds.Count == 5);
    }

    [Fact]
    public async Task PlayerController_MarshalsOffUiLibraryCallbacks_DetachesOnShutdown_AndRunsTickerOnlyWhilePlaying()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();
        TestHelpers.TouchFile(musicDir, "a.mp3");
        TestHelpers.TouchFile(musicDir, "b.mp3");

        var artwork = new ArtworkCache(Path.Combine(stateDir, "Artwork"));
        using var library = new LibraryStore(stateDir, musicDir, new SlowStubMetadataReader(0), artwork);
        await library.RescanAsync();

        var trackA = library.Tracks.First(t => t.RelativePath == "a.mp3");
        var trackB = library.Tracks.First(t => t.RelativePath == "b.mp3");

        using var queues = new QueueStore(stateDir);
        using var history = new PlayHistoryStore(stateDir);
        var engine = new FakeAudioEngine();

        var uiContext = new CapturingSyncContext();
        var prevCtx = SynchronizationContext.Current;
        PlayerController player;
        SynchronizationContext.SetSynchronizationContext(uiContext);
        try
        {
            player = new PlayerController(
                library,
                queues,
                history,
                engine,
                Path.Combine(stateDir, "settings.json"),
                smtc: null,
                enableTicker: true);
        }
        finally
        {
            SynchronizationContext.SetSynchronizationContext(prevCtx);
        }

        // Ticker starts idle before playback begins
        Assert.False(player.IsPlaying);
        Assert.False(player.IsTickerRunning);

        player.Play([trackA.Id, trackB.Id], startAt: 0);
        Assert.True(player.IsPlaying);
        Assert.True(player.IsTickerRunning);

        player.Pause();
        Assert.False(player.IsPlaying);
        Assert.False(player.IsTickerRunning);

        // Trigger OnTracksMigrated and OnTracksRemoved from a thread-pool thread -> must post to captured UI SynchronizationContext!
        int postsBefore = uiContext.PostCount;
        await Task.Run(() =>
        {
            library.OnTracksMigrated?.Invoke(new Dictionary<string, string>(StringComparer.Ordinal)
            {
                [trackA.Id] = trackB.Id
            });
            library.OnTracksRemoved?.Invoke(new HashSet<string>(StringComparer.Ordinal) { trackB.Id });
        });

        Assert.True(uiContext.PostCount >= postsBefore + 2, "Off-UI callbacks must post to SynchronizationContext.");
        // Before draining UI context, queue has not yet been mutated from the background thread
        Assert.Equal(2, queues.Active.TrackIds.Count);

        uiContext.DrainAll();
        Assert.Empty(queues.Active.TrackIds);

        // Shutdown must detach all LibraryStore callbacks and stop ticker
        player.Shutdown();
        Assert.Null(library.OnBeforeDeletingTracks);
        Assert.Null(library.OnTracksRemoved);
        Assert.Null(library.OnTracksMigrated);
        Assert.Null(library.OnFolderAdded);
        Assert.False(player.IsTickerRunning);

        // Any queued post arriving after Shutdown is safely ignored
        uiContext.DrainAll();
    }

    [Fact]
    public void FolderScanner_SkipsSymlinkCyclesAndStillFindsRegularAudioFiles()
    {
        string root = TestHelpers.MakeTempDir();
        TestHelpers.TouchFile(root, "root_song.mp3");
        TestHelpers.TouchFile(root, "sub/nested_song.flac");

        string subDir = Path.Combine(root, "sub");
        string loopLink = Path.Combine(subDir, "loop");
        Directory.CreateSymbolicLink(loopLink, root);

        var sw = Stopwatch.StartNew();
        var (files, _) = FolderScanner.ScanWithManifests(root);
        sw.Stop();

        Assert.NotNull(files);
        Assert.Equal(["root_song.mp3", "sub/nested_song.flac"], files!.Select(f => f.RelativePath));
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(5), $"Symlink scan took unexpectedly long: {sw.Elapsed}");
    }

    [Fact]
    public async Task DebouncedPersistence_CoalescesBurstWritesAndFlushesLatestOnDispose()
    {
        string dir = TestHelpers.MakeTempDir();
        string path = Path.Combine(dir, "state.json");

        int version = 0;
        int snapshotCalls = 0;

        using (var writer = new DebouncedPersistence<Dictionary<string, int>>(
            path,
            () =>
            {
                Interlocked.Increment(ref snapshotCalls);
                return new Dictionary<string, int> { ["v"] = Volatile.Read(ref version) };
            },
            debounce: TimeSpan.FromMilliseconds(120)))
        {
            for (int i = 1; i <= 50; i++)
            {
                Volatile.Write(ref version, i);
                writer.Schedule();
            }

            // Wait slightly longer than debounce window so burst coalesces into ~1 write
            await Task.Delay(250);
            int callsAfterBurst = Volatile.Read(ref snapshotCalls);
            Assert.InRange(callsAfterBurst, 1, 3);

            var loadedBurst = Persistence.Load<Dictionary<string, int>>(path);
            Assert.NotNull(loadedBurst);
            Assert.Equal(50, loadedBurst!["v"]);

            // Schedule one more write and immediately dispose -> Dispose must flush synchronously!
            Volatile.Write(ref version, 99);
            writer.Schedule();
        }

        var loadedAfterDispose = Persistence.Load<Dictionary<string, int>>(path);
        Assert.NotNull(loadedAfterDispose);
        Assert.Equal(99, loadedAfterDispose!["v"]);
    }

    [Fact]
    public void AppearanceStore_SaveIsSynchronousAndSaveDebouncedFlushesCleanly()
    {
        string dir = TestHelpers.MakeTempDir();
        using var store = new AppearanceStore(dir);

        var syncSaved = store.Save(new AppearanceSettings { ThemeMode = AppThemeMode.Dark });
        Assert.Equal(AppThemeMode.Dark, store.Load().ThemeMode);
        Assert.Equal(AppThemeMode.Dark, syncSaved.ThemeMode);

        store.SaveDebounced(new AppearanceSettings { ThemeMode = AppThemeMode.Light });
        store.Flush();
        Assert.Equal(AppThemeMode.Light, store.Load().ThemeMode);
    }

    [Fact]
    public async Task DeferredApplyCloudEnrichment_UpdatesGetTrackImmediatelyWithoutRebuildingIndexUntilFlushed()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();
        var artwork = new ArtworkCache(Path.Combine(stateDir, "Artwork"));

        var handler = new StubHttpHandler(_ =>
        {
            string html = """
            <html><head><title>Deferred Mix - Google Drive</title></head><body>
            <script>window['_DRIVE_ivd'] = '[["gd_def_1",["gdDefRoot"],"01 - Raw.mp3","audio/mpeg"]]';</script>
            </body></html>
            """;
            return new System.Net.Http.HttpResponseMessage(System.Net.HttpStatusCode.OK)
            {
                Content = new System.Net.Http.StringContent(html, Encoding.UTF8, "text/html")
            };
        });

        var gdrive = new MusicoWindows.Cloud.GoogleDriveClient(handler);
        using var store = new LibraryStore(
            stateDir,
            musicDir,
            new SlowStubMetadataReader(0),
            artwork,
            googleDriveClient: gdrive,
            probeHandler: handler);
        store.SetCloudMetadataProbeEnabled(false);

        await store.AddCloudRootAsync("https://drive.google.com/drive/folders/gdDefRoot");
        var initial = Assert.Single(store.Tracks);
        var indexBefore = store.CurrentIndex;

        var enriched = store.ApplyCloudEnrichment(
            initial.Id,
            new TrackMetadata(Title: "Deferred Title", Artist: "Deferred Artist", Album: "Deferred Album", DurationSeconds: 210),
            artKey: null,
            remoteFileSize: 4096,
            deferIndexAndSave: true);

        Assert.NotNull(enriched);
        // GetTrack reflects enriched metadata immediately while CurrentIndex is NOT rebuilt yet.
        Assert.Equal("Deferred Title", store.GetTrack(initial.Id)?.Title);
        Assert.Equal("Deferred Artist", store.GetTrack(initial.Id)?.Artist);
        Assert.Same(indexBefore, store.CurrentIndex);

        // Flushing publishes the rebuilt index and clears pending overlay.
        store.FlushPendingEnrichmentPublish(saveImmediately: true);
        Assert.NotSame(indexBefore, store.CurrentIndex);
        Assert.Equal("Deferred Title", store.Tracks.Single(t => t.Id == initial.Id).Title);
        Assert.Contains("Deferred Artist", store.Artists);
        Assert.Contains(store.Albums, a => a.Title == "Deferred Album");
    }

    private sealed class StubHttpHandler : System.Net.Http.HttpMessageHandler
    {
        private readonly Func<System.Net.Http.HttpRequestMessage, System.Net.Http.HttpResponseMessage> _fn;
        public StubHttpHandler(Func<System.Net.Http.HttpRequestMessage, System.Net.Http.HttpResponseMessage> fn) => _fn = fn;
        protected override Task<System.Net.Http.HttpResponseMessage> SendAsync(
            System.Net.Http.HttpRequestMessage request,
            CancellationToken cancellationToken) => Task.FromResult(_fn(request));
    }
}

[Collection("SecretProtector")]
public sealed class SecretProtectorHardeningTests : IDisposable
{
    public void Dispose()
    {
        SecretProtector.ProtectOverride = null;
        SecretProtector.UnprotectOverride = null;
    }

    private static byte[] XorTransform(byte[] input)
    {
        var output = new byte[input.Length];
        for (int i = 0; i < input.Length; i++)
        {
            output[i] = (byte)(input[i] ^ 0x5A);
        }
        return output;
    }

    [Fact]
    public void SecretProtector_DpapiRoundtripIdempotenceLegacyPlaintextAndFailClosed()
    {
        SecretProtector.ProtectOverride = XorTransform;
        SecretProtector.UnprotectOverride = XorTransform;

        // Roundtrip with dpapi: prefix
        string? wrapped = SecretProtector.Protect("SESSDATA=secret-cookie-123");
        Assert.NotNull(wrapped);
        Assert.StartsWith(SecretProtector.Prefix, wrapped!, StringComparison.Ordinal);
        Assert.DoesNotContain("secret-cookie-123", wrapped!, StringComparison.Ordinal);

        // Idempotent: never double-wraps
        Assert.Equal(wrapped, SecretProtector.Protect(wrapped));

        // Unprotect restores exact plaintext
        Assert.Equal("SESSDATA=secret-cookie-123", SecretProtector.Unprotect(wrapped));

        // Legacy plaintext passes through unchanged
        Assert.Equal("http://127.0.0.1:7890", SecretProtector.Unprotect("http://127.0.0.1:7890"));

        // Invalid Base64 or undecryptable dpapi: blobs fail closed (null)
        Assert.Null(SecretProtector.Unprotect("dpapi:!!!not-valid-base64!!!"));
        Assert.Null(SecretProtector.Unprotect("dpapi:"));

        SecretProtector.UnprotectOverride = _ => throw new System.Security.Cryptography.CryptographicException("bad key");
        Assert.Null(SecretProtector.Unprotect(wrapped));
    }

    [Fact]
    public void LibraryPersistenceCoordinator_WrapsCredentialsOnDiskWhileKeepingInMemoryDecrypted()
    {
        SecretProtector.ProtectOverride = XorTransform;
        SecretProtector.UnprotectOverride = XorTransform;

        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();
        var artwork = new ArtworkCache(Path.Combine(stateDir, "Artwork"));

        using (var store = new LibraryStore(stateDir, musicDir, new StubMetadataReader(), artwork))
        {
            var cloudSource = new LibraryRoot(
                Id: Guid.NewGuid(),
                Name: "Source",
                Kind: RootKind.CloudGoogleDrive,
                Path: "https://drive.google.com/drive/folders/abc123",
                SourceUrl: "https://drive.google.com/drive/folders/abc123",
                RemoteId: "abc123",
                Cookie: "NID=top-secret-token",
                ProxyUrl: "http://user:pass@127.0.0.1:7890",
                ProviderId: "builtin.gdrive");

            store.AttachCloudTracking(musicDir, cloudSource);
            store.Flush();

            // In-memory model stays decrypted
            var inMemoryRoot = store.GetRoot(LibraryRoot.AppFolderId)!;
            Assert.Equal("NID=top-secret-token", inMemoryRoot.Cookie);
            Assert.Equal("http://user:pass@127.0.0.1:7890", inMemoryRoot.ProxyUrl);
        }

        // Raw JSON on disk must store dpapi:-prefixed ciphertexts, never plaintext secrets
        string rawJson = File.ReadAllText(Path.Combine(stateDir, "library.json"), Encoding.UTF8);
        Assert.Contains("\"dpapi:", rawJson, StringComparison.Ordinal);
        Assert.DoesNotContain("top-secret-token", rawJson, StringComparison.Ordinal);
        Assert.DoesNotContain("user:pass@127.0.0.1:7890", rawJson, StringComparison.Ordinal);

        // Reloading LibraryStore decrypts seamlessly back into memory
        using var reloaded = new LibraryStore(stateDir, musicDir, new StubMetadataReader(), artwork);
        var reloadedRoot = reloaded.GetRoot(LibraryRoot.AppFolderId)!;
        Assert.Equal("NID=top-secret-token", reloadedRoot.Cookie);
        Assert.Equal("http://user:pass@127.0.0.1:7890", reloadedRoot.ProxyUrl);
    }
}
