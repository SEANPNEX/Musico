using System.Net;
using System.Net.Http;
using System.Text;
using MusicoWindows.Audio;
using MusicoWindows.Cloud;
using MusicoWindows.Core;
using MusicoWindows.Models;
using MusicoWindows.Stores;
using Xunit;

namespace MusicoWindows.Tests;

public sealed class PlayerControllerTests : IDisposable
{
    private sealed class FakeAudioEngine : IAudioEngine
    {
        public float Volume { get; set; } = 1.0f;
        public double CurrentTimeSeconds { get; private set; }
        public double DurationSeconds { get; private set; }
        public bool IsPlaying { get; private set; }
        public EqSettings LastEq { get; private set; } = new();
        public HashSet<string> FailFileNames { get; } = new(StringComparer.OrdinalIgnoreCase);

        public event Action? TrackEnded;
        public event Action<string>? PlaybackError;
        public void RaiseTrackEnded() => TrackEnded?.Invoke();
        public void RaisePlaybackError(string message) => PlaybackError?.Invoke(message);
        public List<string> LoadedPaths { get; } = new();
        public bool ThrowOnPlay { get; set; }
        public bool StayStoppedOnPlay { get; set; }

        public void Load(string path)
        {
            LoadedPaths.Add(path);
            string name = Path.GetFileName(path);
            if (FailFileNames.Contains(name))
            {
                throw new InvalidOperationException("Unplayable");
            }
            ThrowOnPlay = false;
            StayStoppedOnPlay = false;
            DurationSeconds = 60.0;
            CurrentTimeSeconds = 0.0;
            IsPlaying = false;
        }

        public void Play()
        {
            if (ThrowOnPlay)
            {
                throw new InvalidOperationException("WaveOut device invalid after sleep");
            }
            if (StayStoppedOnPlay)
            {
                IsPlaying = false;
                return;
            }
            IsPlaying = true;
        }
        public void Pause() => IsPlaying = false;
        public void Seek(double seconds) => CurrentTimeSeconds = Math.Clamp(seconds, 0, DurationSeconds);
        public void Unload()
        {
            IsPlaying = false;
            DurationSeconds = 0;
            CurrentTimeSeconds = 0;
        }
        public void ApplyEq(EqSettings settings) => LastEq = settings.Clone();
        public void Dispose() => Unload();
    }

    private readonly string _stateDir = TestHelpers.MakeTempDir();
    private readonly string _musicDir = TestHelpers.MakeTempDir();
    private readonly FakeAudioEngine _engine = new();
    private readonly LibraryStore _library;
    private QueueStore _queues;
    private PlayHistoryStore _history;
    private PlayerController _player;

    public PlayerControllerTests()
    {
        TestHelpers.TouchFile(_musicDir, "a.mp3");
        TestHelpers.TouchFile(_musicDir, "b.mp3");
        TestHelpers.TouchFile(_musicDir, "bad1.mp3");
        TestHelpers.TouchFile(_musicDir, "bad2.mp3");
        TestHelpers.TouchFile(_musicDir, "bad3.mp3");

        _engine.FailFileNames.Add("bad1.mp3");
        _engine.FailFileNames.Add("bad2.mp3");
        _engine.FailFileNames.Add("bad3.mp3");

        _library = new LibraryStore(
            _stateDir,
            _musicDir,
            new StubMetadataReader(),
            new ArtworkCache(Path.Combine(_stateDir, "Art")));
        _library.RescanAsync().GetAwaiter().GetResult();

        _queues = new QueueStore(_stateDir);
        _history = new PlayHistoryStore(_stateDir);
        _player = new PlayerController(
            _library,
            _queues,
            _history,
            _engine,
            Path.Combine(_stateDir, "settings.json"),
            smtc: null,
            enableTicker: false);
    }

    public void Dispose() => _player.Dispose();

    private string Id(string relPath) => _library.Tracks.First(t => t.RelativePath == relPath).Id;

    [Fact]
    public void ListeningToHalfSongCountsOnePlay()
    {
        _player.Play([Id("a.mp3")], startAt: 0);
        _player.NoteListening(20);
        Assert.Equal(0, _history.GetCount(Id("a.mp3")));

        _player.NoteListening(10);
        Assert.Equal(1, _history.GetCount(Id("a.mp3")));

        _player.NoteListening(25);
        _player.TrackDidEnd();
        Assert.Equal(1, _history.GetCount(Id("a.mp3")));
        Assert.Equal(55, _history.TotalSeconds, precision: 3);
    }

    [Fact]
    public void UnplayableFileIsSkippedAndThreeFailuresStopWithError()
    {
        _player.Play([Id("bad1.mp3"), Id("a.mp3")], startAt: 0);
        Assert.Equal("a.mp3", _player.CurrentTrack?.RelativePath);
        Assert.Equal(1, _queues.Active.CurrentIndex);

        _player.Play([Id("bad1.mp3"), Id("bad2.mp3"), Id("bad3.mp3"), Id("a.mp3")], startAt: 0);
        Assert.NotNull(_player.ErrorMessage);
        Assert.False(_player.IsPlaying);
        Assert.Equal(2, _queues.Active.CurrentIndex);
    }

    [Fact]
    public void PreviousRestartsAfterThreeSecondsOtherwiseGoesBack()
    {
        _player.Play([Id("a.mp3"), Id("b.mp3")], startAt: 1);
        _player.Seek(10);
        _player.Previous();
        Assert.Equal("b.mp3", _player.CurrentTrack?.RelativePath);
        Assert.Equal(0, _player.CurrentTimeSeconds, precision: 2);

        _player.Previous();
        Assert.Equal("a.mp3", _player.CurrentTrack?.RelativePath);
    }

    [Fact]
    public void SleepAtEndOfTrackLoadsNextPaused()
    {
        _player.Play([Id("a.mp3"), Id("b.mp3")], startAt: 0);
        _player.SetSleep(SleepState.EndOfTrack);
        _player.TrackDidEnd();

        Assert.Equal("b.mp3", _player.CurrentTrack?.RelativePath);
        Assert.False(_player.IsPlaying);
        Assert.Equal(SleepModeKind.Off, _player.SleepState.Kind);
    }

    [Fact]
    public void EqSettingsPersistAcrossControllerInstances()
    {
        _player.ApplyEq(new EqSettings
        {
            Enabled = true,
            PreampDb = 2f,
            Gains = EqPreset.All[3].Gains,
            PresetName = "Rock"
        });
        _player.Shutdown();

        _queues = new QueueStore(_stateDir);
        _history = new PlayHistoryStore(_stateDir);
        _player = new PlayerController(
            _library,
            _queues,
            _history,
            _engine,
            Path.Combine(_stateDir, "settings.json"),
            smtc: null,
            enableTicker: false);

        Assert.Equal("Rock", _player.Eq.PresetName);
        Assert.True(_player.Eq.Enabled);
        Assert.True(_engine.LastEq.Enabled);
    }

    private sealed class AsyncStubHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> _fn;
        public AsyncStubHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> fn) => _fn = fn;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            _fn(request, cancellationToken);
    }

    [Fact]
    public async Task RapidCloudTrackSkipsCancelStaleLoadAndPrefetchNext()
    {
        var slowGate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var handler = new AsyncStubHandler(async (req, ct) =>
        {
            string url = req.RequestUri!.AbsoluteUri;
            if (url.StartsWith("https://cdn.example/", StringComparison.Ordinal))
            {
                if (url.Contains("vidSlow0001", StringComparison.Ordinal))
                {
                    await slowGate.Task.WaitAsync(ct);
                }
                if (req.Headers.Range is not null)
                {
                    return new HttpResponseMessage(HttpStatusCode.PartialContent)
                    {
                        Content = new ByteArrayContent([1, 2, 3, 4, 5, 6, 7, 8])
                    };
                }
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent([1, 2, 3, 4, 5, 6, 7, 8])
                };
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        string script = """
            var manifest = {
              apiVersion: 1,
              id: 'race-ext',
              name: 'Race Source',
              version: '1.0.0',
              capabilities: ['playlist', 'stream'],
              urlPatterns: ['^https://race\\.example/playlist/'],
              permissions: { hosts: ['race.example', 'cdn.example'] }
            };
            function canHandle(input) {
              return { matched: true, normalizedUrl: input.extractedUrl, remoteId: 'PLRaceTest12345', kind: 'playlist' };
            }
            async function fetchCollection(ctx, req) {
              return {
                remoteId: 'PLRaceTest12345',
                title: 'Cloud',
                tracks: [
                  { remoteTrackId: 'vidSlow0001', title: 'Slow 1', artist: 'Artist', trackNumber: 1 },
                  { remoteTrackId: 'vidFast0002', title: 'Fast 2', artist: 'Artist', trackNumber: 2 },
                  { remoteTrackId: 'vidNext0003', title: 'Next 3', artist: 'Artist', trackNumber: 3 }
                ]
              };
            }
            async function resolveStream(ctx, req) {
              return { url: 'https://cdn.example/' + req.remoteTrackId + '.m4a', fileExtension: 'm4a' };
            }
            module.exports = { manifest: manifest, canHandle: canHandle, fetchCollection: fetchCollection, resolveStream: resolveStream };
            """;

        var registry = new MusicoWindows.Extensions.CloudProviderRegistry();
        var extStore = new MusicoWindows.Extensions.ExtensionStore(_stateDir);
        extStore.BindRegistry(registry);
        var inst = extStore.StageImportedPackage(MusicoWindows.Extensions.ExtensionPackageLoader.LoadSingleFileScript(script));
        extStore.ApproveAndEnable(inst.Id);

        var cache = new CloudAudioCache(Path.Combine(_stateDir, "CloudCache"), handler: handler);
        var lib = new LibraryStore(
            _stateDir,
            _musicDir,
            new StubMetadataReader(),
            new ArtworkCache(Path.Combine(_stateDir, "Art2")),
            artworkHandler: handler,
            cloudCache: cache,
            providerRegistry: registry);

        await lib.AddCloudRootAsync("https://race.example/playlist/PLRaceTest12345");
        var cloudTracks = lib.Tracks.Where(t => t.IsCloud).OrderBy(t => t.TrackNumber).ToList();
        Assert.Equal(3, cloudTracks.Count);

        var q = new QueueStore(_stateDir);
        var h = new PlayHistoryStore(_stateDir);
        using var player = new PlayerController(
            lib,
            q,
            h,
            _engine,
            Path.Combine(_stateDir, "settings_cloud.json"),
            smtc: null,
            enableTicker: false,
            cloudCache: cache,
            providerRegistry: registry);

        _engine.LoadedPaths.Clear();

        // Start slow track 1, then immediately skip to track 2 before track 1 resolves.
        player.Play(cloudTracks.Select(t => t.Id).ToList(), startAt: 0);
        player.Next();

        // Release slow track 1 after skip; stale load must NOT overwrite track 2.
        slowGate.TrySetResult();

        for (int i = 0; i < 200 && !player.IsPlaying; i++)
        {
            await Task.Delay(25);
        }

        Assert.Equal(cloudTracks[1].Id, player.CurrentTrack?.Id);
        Assert.True(player.IsPlaying);
        Assert.Single(_engine.LoadedPaths);
        Assert.Contains(cloudTracks[1].Id, _engine.LoadedPaths[0]);

        // Next track (#3) should be prefetched into CloudCache in the background.
        for (int i = 0; i < 200 && cache.TryGetCachedPath(cloudTracks[2].Id) is null; i++)
        {
            await Task.Delay(25);
        }
        Assert.NotNull(cache.TryGetCachedPath(cloudTracks[2].Id));
    }

    [Fact]
    public void SyncNamedQueueAndPlayInNamedQueueManageQueuesNonDestructively()
    {
        string idA = Id("a.mp3");
        string idB = Id("b.mp3");

        // Start playback in default main queue.
        _player.Play([idA], startAt: 0);
        Guid initialActiveId = _queues.ActiveId;
        Assert.True(_player.IsPlaying);
        Assert.Equal(idA, _player.CurrentTrack?.Id);

        // Non-empty guard: empty list does NOT create an empty named queue.
        _player.SyncNamedQueue("Empty Playlist", Array.Empty<string>());
        Assert.DoesNotContain(_queues.Queues, q => q.Name == "Empty Playlist");

        // SyncNamedQueue creates/updates named queue without interrupting active playback or switching ActiveId.
        _player.SyncNamedQueue("Road Mix", [idA, idB]);
        var roadQueue = _queues.Queues.FirstOrDefault(q => q.Name == "Road Mix");
        Assert.NotNull(roadQueue);
        Assert.Equal([idA, idB], roadQueue!.TrackIds);
        Assert.Equal(initialActiveId, _queues.ActiveId);
        Assert.Equal(idA, _player.CurrentTrack?.Id);
        Assert.True(_player.IsPlaying);

        // Re-syncing existing named queue updates tracks in place without adding duplicate queues.
        _player.SyncNamedQueue("Road Mix", [idB, idA]);
        Assert.Equal(1, _queues.Queues.Count(q => q.Name == "Road Mix"));
        roadQueue = _queues.Queues.First(q => q.Name == "Road Mix");
        Assert.Equal([idB, idA], roadQueue.TrackIds);
        Assert.Equal(initialActiveId, _queues.ActiveId);

        // PlayInNamedQueue activates/updates the named queue and starts playback at requested index & shuffle mode.
        _player.PlayInNamedQueue("Road Mix", [idA, idB], startAt: 1, shuffle: true);
        Assert.Equal(roadQueue.Id, _queues.ActiveId);
        Assert.Equal(idB, _player.CurrentTrack?.Id);
        Assert.True(_queues.Active.Shuffle);
        Assert.True(_player.IsPlaying);
    }

    [Fact]
    public void ResumeRecoversWhenEnginePlayThrowsAfterIdle()
    {
        string idA = Id("a.mp3");
        _player.Play([idA], startAt: 0);
        _player.Seek(18);
        _player.Pause();
        Assert.False(_player.IsPlaying);

        int loadsBefore = _engine.LoadedPaths.Count;
        _engine.ThrowOnPlay = true;

        _player.Resume();

        Assert.Equal(loadsBefore + 1, _engine.LoadedPaths.Count);
        Assert.True(_player.IsPlaying);
        Assert.Null(_player.ErrorMessage);
        Assert.Equal(18, _player.CurrentTimeSeconds, precision: 2);
    }

    [Fact]
    public void ResumeRecoversWhenEngineStaysStoppedAfterPlayAndPreservesPauseSeek()
    {
        string idA = Id("a.mp3");
        _player.Play([idA], startAt: 0);
        _player.Pause();
        _player.Seek(22);

        int loadsBefore = _engine.LoadedPaths.Count;
        _engine.StayStoppedOnPlay = true;

        _player.Resume();

        Assert.Equal(loadsBefore + 1, _engine.LoadedPaths.Count);
        Assert.True(_player.IsPlaying);
        Assert.Equal(22, _player.CurrentTimeSeconds, precision: 2);
    }

    [Fact]
    public void EnginePlaybackErrorAutoRecoversAndClearsLoadedStateIfUnrecoverable()
    {
        string idA = Id("a.mp3");
        _player.Play([idA], startAt: 0);
        _player.Seek(15);

        int loadsBefore = _engine.LoadedPaths.Count;
        _engine.RaisePlaybackError("Audio device disconnected");

        Assert.Equal(loadsBefore + 1, _engine.LoadedPaths.Count);
        Assert.True(_player.IsPlaying);
        Assert.Equal(15, _player.CurrentTimeSeconds, precision: 2);

        // Second consecutive error stops with ErrorMessage and clears _isLoaded so later Resume() recovers.
        _engine.RaisePlaybackError("Device still unavailable");
        Assert.False(_player.IsPlaying);
        Assert.Equal("Device still unavailable", _player.ErrorMessage);

        int loadsAfterFailure = _engine.LoadedPaths.Count;
        _player.Resume();
        Assert.Equal(loadsAfterFailure + 1, _engine.LoadedPaths.Count);
        Assert.True(_player.IsPlaying);
        Assert.Null(_player.ErrorMessage);
        Assert.Equal(15, _player.CurrentTimeSeconds, precision: 2);
    }

    [Fact]
    public void EnginePlaybackErrorWhilePausedSilentlyMarksReloadForNextResume()
    {
        string idA = Id("a.mp3");
        _player.Play([idA], startAt: 0);
        _player.Seek(27);
        _player.Pause();
        int loadsBefore = _engine.LoadedPaths.Count;

        _engine.RaisePlaybackError("Idle output handle lost");
        Assert.False(_player.IsPlaying);
        Assert.Null(_player.ErrorMessage);
        Assert.Equal(loadsBefore, _engine.LoadedPaths.Count);

        _player.Resume();
        Assert.Equal(loadsBefore + 1, _engine.LoadedPaths.Count);
        Assert.True(_player.IsPlaying);
        Assert.Equal(27, _player.CurrentTimeSeconds, precision: 2);
    }

    [Fact]
    public async Task CloudLoadForceRefreshesExpiredCachedStreamUrlAndRespectsExpiresAtMargin()
    {
        var resolveCalls = new List<bool>();
        var handler = new AsyncStubHandler((req, _) =>
        {
            string url = req.RequestUri!.AbsoluteUri;
            if (url.Contains("/expired.m4a", StringComparison.Ordinal))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.Forbidden));
            }
            if (url.Contains("/fresh.m4a", StringComparison.Ordinal))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent([1, 2, 3, 4, 5, 6, 7, 8])
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        string script = """
            var manifest = {
              apiVersion: 1,
              id: 'idle-expire-ext',
              name: 'Expire Source',
              version: '1.0.0',
              capabilities: ['playlist', 'stream'],
              urlPatterns: ['^https://expire\\.example/playlist/'],
              permissions: { hosts: ['expire.example', 'cdn.example'] }
            };
            function canHandle(input) {
              return { matched: true, normalizedUrl: input.extractedUrl, remoteId: 'PLExpire123', kind: 'playlist' };
            }
            async function fetchCollection(ctx, req) {
              return {
                remoteId: 'PLExpire123',
                title: 'Expire Mix',
                tracks: [
                  { remoteTrackId: 'exp1', title: 'Track Expire', artist: 'Artist', trackNumber: 1 }
                ]
              };
            }
            async function resolveStream(ctx, req) {
              var count = Number(ctx.kv.get('resolveCount') || '0') + 1;
              ctx.kv.set('resolveCount', String(count));
              if (count === 1) {
                return {
                  url: 'https://cdn.example/expired.m4a',
                  fileExtension: 'm4a',
                  expiresAtMs: Date.now() + 10000
                };
              }
              return {
                url: 'https://cdn.example/fresh.m4a',
                fileExtension: 'm4a',
                expiresAtMs: Date.now() + 600000
              };
            }
            module.exports = { manifest: manifest, canHandle: canHandle, fetchCollection: fetchCollection, resolveStream: resolveStream };
            """;

        var registry = new MusicoWindows.Extensions.CloudProviderRegistry();
        var extStore = new MusicoWindows.Extensions.ExtensionStore(_stateDir);
        extStore.BindRegistry(registry);
        var inst = extStore.StageImportedPackage(MusicoWindows.Extensions.ExtensionPackageLoader.LoadSingleFileScript(script));
        extStore.ApproveAndEnable(inst.Id);

        var cache = new CloudAudioCache(Path.Combine(_stateDir, "CloudCacheExpire"), handler: handler);
        var lib = new LibraryStore(
            _stateDir,
            _musicDir,
            new StubMetadataReader(),
            new ArtworkCache(Path.Combine(_stateDir, "ArtExpire")),
            artworkHandler: handler,
            cloudCache: cache,
            providerRegistry: registry);

        await lib.AddCloudRootAsync("https://expire.example/playlist/PLExpire123");
        var track = lib.Tracks.First(t => t.IsCloud);
        var root = lib.GetRoot(track.RootId);

        // First resolve returns a short-lived URL (< 30s margin), so CloudStreamResolver must not cache it.
        var first = await CloudStreamResolver.ResolveAsync(registry, track, root, extStore);
        Assert.Equal("https://cdn.example/expired.m4a", first.Url);
        resolveCalls.Add(false);

        var second = await CloudStreamResolver.ResolveAsync(registry, track, root, extStore);
        Assert.Equal("https://cdn.example/fresh.m4a", second.Url);

        // Also verify PlayerController refreshes on 403 when a stale cached URL fails during download.
        CloudStreamResolver.ClearCache(registry);
        string staleScript = script.Replace("Date.now() + 10000", "Date.now() + 600000");
        var registry2 = new MusicoWindows.Extensions.CloudProviderRegistry();
        var dir2 = TestHelpers.MakeTempDir();
        var extStore2 = new MusicoWindows.Extensions.ExtensionStore(dir2);
        extStore2.BindRegistry(registry2);
        var inst2 = extStore2.StageImportedPackage(MusicoWindows.Extensions.ExtensionPackageLoader.LoadSingleFileScript(staleScript));
        extStore2.ApproveAndEnable(inst2.Id);

        var cache2 = new CloudAudioCache(Path.Combine(dir2, "CloudCache"), handler: handler);
        var lib2 = new LibraryStore(
            dir2,
            _musicDir,
            new StubMetadataReader(),
            new ArtworkCache(Path.Combine(dir2, "Art")),
            artworkHandler: handler,
            cloudCache: cache2,
            providerRegistry: registry2);
        await lib2.AddCloudRootAsync("https://expire.example/playlist/PLExpire123");
        var track2 = lib2.Tracks.First(t => t.IsCloud);

        using var player2 = new PlayerController(
            lib2,
            new QueueStore(dir2),
            new PlayHistoryStore(dir2),
            _engine,
            Path.Combine(dir2, "settings.json"),
            smtc: null,
            enableTicker: false,
            cloudCache: cache2,
            providerRegistry: registry2,
            extensions: extStore2);

        _engine.LoadedPaths.Clear();
        player2.Play([track2.Id], startAt: 0);

        for (int i = 0; i < 200 && !player2.IsPlaying; i++)
        {
            await Task.Delay(25);
        }

        Assert.True(player2.IsPlaying);
        Assert.Null(player2.ErrorMessage);
        Assert.Single(_engine.LoadedPaths);
    }
}
