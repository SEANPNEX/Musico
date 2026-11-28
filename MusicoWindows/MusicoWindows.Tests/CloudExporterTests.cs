using System.Net;
using System.Net.Http;
using System.Text;
using MusicoWindows.Cloud;
using MusicoWindows.Core;
using MusicoWindows.Extensions;
using MusicoWindows.Models;
using MusicoWindows.Stores;
using Xunit;

namespace MusicoWindows.Tests;

public sealed class CloudExporterTests
{
    // Valid 67-byte 1x1 RGB PNG so Windows WIC BitmapDecoder accepts it in CI as well as macOS.
    private static readonly byte[] ValidPngBytes =
    [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0x1F, 0xEA, 0x02,
        0x00, 0x03, 0xEF, 0x01, 0x99, 0xC3, 0x49, 0xF5, 0x60, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
        0x44, 0xAE, 0x42, 0x60, 0x82
    ];

    private sealed class StubHttpHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, HttpResponseMessage> _responder;
        public int RequestCount { get; private set; }

        public StubHttpHandler(Func<HttpRequestMessage, HttpResponseMessage> responder)
        {
            _responder = responder;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            RequestCount++;
            return Task.FromResult(_responder(request));
        }
    }

    private static byte[] MakeMinimalMp3Bytes()
    {
        // Two valid MPEG-1 Layer 3 frames (44.1 kHz, 128 kbps, 417 bytes each).
        const int frameSize = 417;
        byte[] data = new byte[frameSize * 2];
        for (int f = 0; f < 2; f++)
        {
            int offset = f * frameSize;
            data[offset] = 0xFF;
            data[offset + 1] = 0xFB;
            data[offset + 2] = 0x90;
            data[offset + 3] = 0x00;
        }
        return data;
    }

    private static byte[] MakeMinimalM4aHeaderBytes() =>
    [
        0x00, 0x00, 0x00, 0x18,
        (byte)'f', (byte)'t', (byte)'y', (byte)'p',
        (byte)'M', (byte)'4', (byte)'A', (byte)' ',
        0x00, 0x00, 0x00, 0x00,
        (byte)'M', (byte)'4', (byte)'A', (byte)' ',
        (byte)'i', (byte)'s', (byte)'o', (byte)'m'
    ];

    private sealed class StubExtensionProvider : ICloudSourceProvider
    {
        private readonly Func<string, string?, Task<CloudAudioStream>> _resolve;
        private readonly Func<string, Task<CloudPlaylistResult>>? _fetch;

        public StubExtensionProvider(
            string providerId,
            Func<string, string?, Task<CloudAudioStream>> resolve,
            Func<string, Task<CloudPlaylistResult>>? fetch = null,
            IReadOnlyList<ExtensionQualityOption>? qualities = null)
        {
            ProviderId = providerId;
            _resolve = resolve;
            _fetch = fetch;
            AvailableQualities = qualities ?? Array.Empty<ExtensionQualityOption>();
        }

        public string ProviderId { get; }
        public string DisplayName => "Stub Cloud";
        public string BadgeLabel => "Stub";
        public RootKind RootKind => RootKind.CloudExtension;
        public string CloudSourceKey => ProviderId;
        public bool SupportsCookies => true;
        public bool SupportsProxy => true;
        public bool UsesFlatCloudListing => true;
        public bool SupportsProgressiveTree => false;
        public CloudMetadataMode MetadataMode => CloudMetadataMode.ApiProvided;
        public bool SupportsCollectionImport => true;
        public bool IsAvailable => true;
        public IReadOnlyList<ExtensionQualityOption> AvailableQualities { get; }
        public string? DefaultStreamQualityId => AvailableQualities.FirstOrDefault()?.Id;
        public string? DefaultDownloadQualityId => AvailableQualities.FirstOrDefault()?.Id;
        public bool MatchesUrlPattern(string? candidate) => !string.IsNullOrWhiteSpace(candidate) && candidate.Contains("stub.example", StringComparison.OrdinalIgnoreCase);
        public Task<CloudCanHandleResult> TryMatchAsync(string rawInput, string extractedUrl, CancellationToken ct = default) =>
            Task.FromResult(new CloudCanHandleResult(MatchesUrlPattern(extractedUrl), extractedUrl, "stub-1", "playlist"));
        public string? TryExtractRemoteId(string url) => "stub-1";
        public Task<CloudPlaylistResult> FetchPlaylistAsync(string sourceUrl, string? cookie, string? proxyUrl, CancellationToken ct = default) =>
            _fetch is not null ? _fetch(sourceUrl) : throw new NotSupportedException();
        public Task<CloudTreeSession?> StartProgressiveFetchAsync(string sourceUrl, string? cookie, string? proxyUrl, CancellationToken ct = default) =>
            Task.FromResult<CloudTreeSession?>(null);
        public Task<CloudAudioStream> ResolveAudioStreamAsync(string remoteTrackId, string? relativePath, string? cookie, string? proxyUrl, bool forceRefresh = false, CancellationToken ct = default, string? quality = null, CloudStreamPurpose purpose = CloudStreamPurpose.Stream) =>
            _resolve(remoteTrackId, quality);
        public void ConfigureArtworkRequest(HttpRequestMessage request) { }
    }

    private static CloudProviderRegistry MakeRegistryWithStub(
        HttpMessageHandler? handler = null,
        Func<string, string?, Task<CloudAudioStream>>? resolve = null,
        Func<string, Task<CloudPlaylistResult>>? fetch = null,
        IReadOnlyList<ExtensionQualityOption>? qualities = null)
    {
        var registry = new CloudProviderRegistry(new GoogleDriveClient(handler));
        if (resolve is not null)
        {
            registry.RegisterExtensionProvider(new StubExtensionProvider("ext.stub", resolve, fetch, qualities));
        }
        return registry;
    }

    private static Track MakeCloudTrack(
        Guid rootId,
        string remoteId,
        string title,
        string artist = "Cloud Artist",
        string album = "Cloud Album",
        int? trackNumber = 1,
        string? artworkKey = null,
        string source = "ext.stub")
    {
        string relPath = $"{remoteId}.m4a";
        return new Track(
            Id: Track.MakeId(rootId, relPath),
            RootId: rootId,
            RelativePath: relPath,
            Title: title,
            Artist: artist,
            Album: album,
            AlbumArtist: source switch
            {
                CloudSources.Bilibili => "Bilibili",
                CloudSources.GoogleDrive => "Google Drive",
                CloudSources.YouTube => "YouTube",
                _ => "Stub Cloud"
            },
            TrackNumber: trackNumber,
            DiscNumber: 1,
            DurationSeconds: 180,
            FileSize: 0,
            ModifiedUtc: DateTimeOffset.UnixEpoch,
            HasEmbeddedLyrics: false,
            DateAddedUtc: DateTimeOffset.UnixEpoch,
            ArtworkKey: artworkKey,
            CloudSource: source,
            RemoteTrackId: remoteId);
    }

    [Fact]
    public void SanitizeFileNameStripsIllegalCharsTrimsDotsAndSpacesAndHandlesReservedNames()
    {
        Assert.Equal("Hello World", CloudExporter.SanitizeFileName("Hello/\\:*?\"<>| World", "Fallback"));
        Assert.Equal("Clean", CloudExporter.SanitizeFileName("  Cl\0e\na\tn\x1F...   ", "Fallback"));
        Assert.Equal("Fallback", CloudExporter.SanitizeFileName("...   /\\:*?", "Fallback"));
        Assert.Equal("Fallback", CloudExporter.SanitizeFileName(null, "Fallback"));

        foreach (string reserved in new[] { "CON", "prn", "Aux", "NUL", "COM1", "com9", "LPT1", "lpt9" })
        {
            string sanitized = CloudExporter.SanitizeFileName(reserved, "Fallback");
            Assert.NotEqual(reserved, sanitized, StringComparer.OrdinalIgnoreCase);
            Assert.StartsWith("_", sanitized);
        }

        Assert.Equal("_CON.txt", CloudExporter.SanitizeFileName("CON.txt", "Fallback"));
        Assert.Equal("Console", CloudExporter.SanitizeFileName("Console", "Fallback"));
        Assert.Equal("COM10", CloudExporter.SanitizeFileName("COM10", "Fallback"));

        string longName = new string('a', 118) + "...   " + new string('b', 80);
        string capped = CloudExporter.SanitizeFileName(longName, "Fallback");
        Assert.True(capped.Length <= CloudExporter.MaxFileNameLength);
        Assert.False(capped.EndsWith('.'));
        Assert.False(capped.EndsWith(' '));
    }

    [Fact]
    public void GetUniqueFilePathAppendsNumberedSuffixOnCollisions()
    {
        string dir = TestHelpers.MakeTempDir();
        string p1 = CloudExporter.GetUniqueFilePath(dir, "My Song", "m4a");
        Assert.Equal(Path.Combine(dir, "My Song.m4a"), p1);
        File.WriteAllText(p1, "1");

        string p2 = CloudExporter.GetUniqueFilePath(dir, "My Song", ".m4a");
        Assert.Equal(Path.Combine(dir, "My Song (2).m4a"), p2);
        File.WriteAllText(p2, "2");

        string p3 = CloudExporter.GetUniqueFilePath(dir, "My Song", ".m4a");
        Assert.Equal(Path.Combine(dir, "My Song (3).m4a"), p3);
    }

    [Fact]
    public async Task ExportTrackAsyncUsesCachedAudioWithoutNetworkAndWritesTagsAndCoverArt()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string cacheDir = Path.Combine(stateDir, "CloudCache");
        string destDir = TestHelpers.MakeTempDir();
        Directory.CreateDirectory(cacheDir);

        var artwork = new ArtworkCache(Path.Combine(stateDir, "Artwork"));
        string? artKey = artwork.Store(ValidPngBytes);
        Assert.NotNull(artKey);

        var rootId = Guid.NewGuid();
        var root = new LibraryRoot(rootId, "My YT Mix", RootKind.CloudYouTube, "https://youtube.com/playlist?list=PL1");
        var track = MakeCloudTrack(rootId, "vid00000001", "City: Lights?", artist: "Neon Band", album: "Night Drive", trackNumber: 4, artworkKey: artKey);

        // Pre-populate CloudAudioCache with a valid minimal MP3 so zero HTTP calls happen.
        byte[] mp3Bytes = MakeMinimalMp3Bytes();
        File.WriteAllBytes(Path.Combine(cacheDir, $"{track.Id}.mp3"), mp3Bytes);

        var handler = new StubHttpHandler(_ => throw new InvalidOperationException("Network should not be called for cached tracks."));
        var cache = new CloudAudioCache(cacheDir, handler: handler);
        var exporter = new CloudExporter(cache, MakeRegistryWithStub(handler), artwork);

        string exported = await exporter.ExportTrackAsync(track, root, destDir);

        Assert.Equal(0, handler.RequestCount);
        Assert.Equal(Path.Combine(destDir, "City Lights.mp3"), exported);
        Assert.True(File.Exists(exported));
        Assert.Empty(Directory.GetFiles(destDir, "*.tmp"));

        using var tagged = TagLib.File.Create(exported);
        Assert.Equal("City: Lights?", tagged.Tag.Title);
        Assert.Equal(["Neon Band"], tagged.Tag.Performers);
        Assert.Equal("Night Drive", tagged.Tag.Album);
        Assert.Equal(4u, tagged.Tag.Track);
        Assert.Single(tagged.Tag.Pictures);
    }

    [Fact]
    public async Task ExportTrackAsyncDownloadsViaStubbedHttpHandlerAndHandlesUnrecognizedContainerGracefully()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string destDir = TestHelpers.MakeTempDir();

        var rootId = Guid.NewGuid();
        var root = new LibraryRoot(rootId, "Stub Singles", RootKind.CloudExtension, "https://stub.example/playlist/1", ProviderId: "ext.stub");
        var track = MakeCloudTrack(rootId, "vid00000002", "CON");

        byte[] audioPayload = Encoding.UTF8.GetBytes("stub-m4a-stream-bytes");
        var handler = new StubHttpHandler(req =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            if (uri == "https://cdn.example/audio/vid2.m4a")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(audioPayload)
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var cache = new CloudAudioCache(cacheDir, handler: handler);
        var registry = MakeRegistryWithStub(handler, (_, _) => Task.FromResult(new CloudAudioStream("https://cdn.example/audio/vid2.m4a", ".m4a")));
        var exporter = new CloudExporter(cache, registry);

        string exported = await exporter.ExportTrackAsync(track, root, destDir);

        Assert.Equal(Path.Combine(destDir, "_CON.m4a"), exported);
        Assert.True(File.Exists(exported));
        Assert.Equal(audioPayload, File.ReadAllBytes(exported));
        Assert.Empty(Directory.GetFiles(destDir, "*.tmp"));
    }

    [Fact]
    public async Task ExportTrackAsyncRejectsLocalTrack()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string destDir = TestHelpers.MakeTempDir();
        var localTrack = TestHelpers.MakeTrack("song.mp3");
        var exporter = new CloudExporter(new CloudAudioCache(cacheDir), new CloudProviderRegistry());

        await Assert.ThrowsAsync<InvalidOperationException>(() =>
            exporter.ExportTrackAsync(localTrack, null, destDir));
    }

    [Fact]
    public async Task ExportPlaylistAsyncToleratesPartialFailuresReportsProgressAndDeduplicatesNames()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string parentDir = TestHelpers.MakeTempDir();

        var rootId = Guid.NewGuid();
        var root = new LibraryRoot(rootId, "Road/Trip: Mix", RootKind.CloudExtension, "https://stub.example/playlist/PLmix", ProviderId: "ext.stub");

        var t1 = MakeCloudTrack(rootId, "vid00000010", "Same Title", trackNumber: 1);
        var t2Broken = MakeCloudTrack(rootId, "vid00000011", "Broken Track", trackNumber: 2);
        var t3Duplicate = MakeCloudTrack(rootId, "vid00000012", "Same Title", trackNumber: 3);

        byte[] m4aBytes = MakeMinimalM4aHeaderBytes();
        var handler = new StubHttpHandler(req =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            if (uri.StartsWith("https://cdn.example/", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(m4aBytes)
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var cache = new CloudAudioCache(cacheDir, handler: handler);
        var registry = MakeRegistryWithStub(handler, (remoteId, _) =>
        {
            if (remoteId == "vid00000011")
            {
                throw new CloudServiceException(CloudErrorCode.NoPlayableStream, "Not found");
            }
            return Task.FromResult(new CloudAudioStream($"https://cdn.example/{remoteId}", ".m4a"));
        });
        var exporter = new CloudExporter(cache, registry);

        var progressEvents = new List<CloudExportProgress>();
        var syncProgress = new SynchronousProgress<CloudExportProgress>(p => progressEvents.Add(p));

        var result = await exporter.ExportPlaylistAsync(
            root,
            [t1, t2Broken, t3Duplicate],
            parentDir,
            root.Name,
            syncProgress);

        string expectedFolder = Path.Combine(parentDir, "RoadTrip Mix");
        Assert.Equal(expectedFolder, result.DestinationFolder);
        Assert.Equal(2, result.SavedCount);
        Assert.Equal(1, result.FailedCount);
        Assert.Single(result.Errors);
        Assert.Contains("Broken Track", result.Errors[0]);

        Assert.True(File.Exists(Path.Combine(expectedFolder, "Same Title.m4a")));
        Assert.True(File.Exists(Path.Combine(expectedFolder, "Same Title (2).m4a")));
        Assert.False(File.Exists(Path.Combine(expectedFolder, "Broken Track.m4a")));
        Assert.Empty(Directory.GetFiles(expectedFolder, "*.tmp"));

        Assert.True(progressEvents.Count >= 4);
        Assert.Equal((0, 3), (progressEvents[0].Completed, progressEvents[0].Total));
        Assert.Equal((3, 3), (progressEvents[^1].Completed, progressEvents[^1].Total));
        Assert.Contains(progressEvents, p => p.Completed == 1 && p.Total == 3);
        Assert.Contains(progressEvents, p => p.Completed == 2 && p.Total == 3);
        Assert.Contains(progressEvents, p => p.BytesDownloaded > 0);
        for (int i = 1; i < progressEvents.Count; i++)
        {
            Assert.True(progressEvents[i].Completed >= progressEvents[i - 1].Completed);
        }
    }

    [Fact]
    public async Task ExportPlaylistAsyncRespectsCancellation()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string parentDir = TestHelpers.MakeTempDir();

        var rootId = Guid.NewGuid();
        var root = new LibraryRoot(rootId, "Cancel Mix", RootKind.CloudYouTube, "https://youtube.com/playlist?list=PLcancel");
        var t1 = MakeCloudTrack(rootId, "vid00000020", "First");
        var t2 = MakeCloudTrack(rootId, "vid00000021", "Second");
        File.WriteAllBytes(Path.Combine(cacheDir, $"{t1.Id}.mp3"), MakeMinimalMp3Bytes());
        File.WriteAllBytes(Path.Combine(cacheDir, $"{t2.Id}.mp3"), MakeMinimalMp3Bytes());

        var exporter = new CloudExporter(new CloudAudioCache(cacheDir), new CloudProviderRegistry());
        using var cts = new CancellationTokenSource();

        var progress = new SynchronousProgress<CloudExportProgress>(p =>
        {
            if (p.Completed == 1)
            {
                cts.Cancel();
            }
        });

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            exporter.ExportPlaylistAsync(root, [t1, t2], parentDir, "Cancel Mix", progress, cts.Token));

        string destFolder = Path.Combine(parentDir, "Cancel Mix");
        Assert.True(File.Exists(Path.Combine(destFolder, "First.mp3")));
        Assert.False(File.Exists(Path.Combine(destFolder, "Second.mp3")));
    }

    [Fact]
    public async Task LibraryStoreIsFolderIndexedDetectsRootsAndSubfolders()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();
        string subDir = Path.Combine(musicDir, "Saved Cloud");
        string excludedDir = Path.Combine(musicDir, "Excluded");
        string outsideDir = TestHelpers.MakeTempDir();
        Directory.CreateDirectory(subDir);
        Directory.CreateDirectory(excludedDir);

        var store = new LibraryStore(
            stateDir,
            musicDir,
            new StubMetadataReader(),
            new ArtworkCache(Path.Combine(stateDir, "Artwork")));

        Assert.True(store.IsFolderIndexed(musicDir));
        Assert.True(store.IsFolderIndexed(subDir));
        Assert.False(store.IsFolderIndexed(outsideDir));

        store.RemoveSubfolder(LibraryRoot.AppFolderId, "Excluded");
        Assert.False(store.IsFolderIndexed(excludedDir));

        await store.AddRootAsync(outsideDir);
        Assert.True(store.IsFolderIndexed(outsideDir));
    }

    [Fact]
    public async Task ExportPlaylistWritesManifestWithoutCookieAndUpdateLocalFolderDownloadsOnlyNewAndMissing()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string parentDir = TestHelpers.MakeTempDir();

        var cloudId = Guid.NewGuid();
        var cloudRoot = new LibraryRoot(
            Id: cloudId,
            Name: "Tracked Mix",
            Kind: RootKind.CloudExtension,
            Path: "https://stub.example/playlist/PLtrack",
            SourceUrl: "https://stub.example/playlist/PLtrack",
            RemoteId: "PLtrack",
            Cookie: "SECRET_COOKIE=should_not_persist",
            ProviderId: "ext.stub");

        var t1 = MakeCloudTrack(cloudId, "vid_1", "Song One", trackNumber: 1);
        var t2 = MakeCloudTrack(cloudId, "vid_2", "Song Two", trackNumber: 2);
        byte[] m4aBytes = MakeMinimalM4aHeaderBytes();

        var requestedIds = new List<string>();
        var handler = new StubHttpHandler(req =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            if (uri.StartsWith("https://cdn.example/", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(m4aBytes)
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var registry = MakeRegistryWithStub(handler, (remoteId, _) =>
        {
            requestedIds.Add(remoteId);
            return Task.FromResult(new CloudAudioStream($"https://cdn.example/{remoteId}.m4a", ".m4a"));
        });
        var exporter = new CloudExporter(new CloudAudioCache(cacheDir, handler: handler), registry);
        var exportResult = await exporter.ExportPlaylistAsync(cloudRoot, [t1, t2], parentDir, "Tracked Mix");
        Assert.Equal(2, exportResult.SavedCount);

        string manifestPath = Path.Combine(exportResult.DestinationFolder, CloudExporter.ManifestFileName);
        Assert.True(File.Exists(manifestPath));
        string rawManifest = File.ReadAllText(manifestPath);
        Assert.DoesNotContain("SECRET_COOKIE", rawManifest, StringComparison.Ordinal);

        var loaded = CloudExporter.LoadManifest(exportResult.DestinationFolder);
        Assert.NotNull(loaded);
        Assert.Equal("https://stub.example/playlist/PLtrack", loaded!.SourceUrl);
        Assert.Equal(RootKind.CloudExtension.ToString(), loaded.CloudKind);
        Assert.Equal(2, loaded.Tracks.Count);

        // Delete Song Two on disk, keep Song One, add an unrelated user file, and clear requestedIds.
        File.Delete(Path.Combine(exportResult.DestinationFolder, "Song Two.m4a"));
        string keepNotePath = Path.Combine(exportResult.DestinationFolder, "Custom Note.txt");
        File.WriteAllText(keepNotePath, "keep me");
        requestedIds.Clear();

        var localTrackedRoot = new LibraryRoot(
            Id: Guid.NewGuid(),
            Name: "Tracked Mix",
            Kind: RootKind.Picked,
            Path: exportResult.DestinationFolder,
            SourceUrl: cloudRoot.SourceUrl,
            RemoteId: cloudRoot.RemoteId,
            LinkedCloudKind: RootKind.CloudExtension,
            LinkedProviderId: "ext.stub");

        var updateResult = await exporter.UpdateLocalFolderAsync(
            localTrackedRoot,
            fetchPlaylist: (_, _, _, _, _) => Task.FromResult(new CloudPlaylistResult(
                Kind: RootKind.CloudExtension,
                RemoteId: "PLtrack",
                Title: "Tracked Mix",
                SourceUrl: "https://stub.example/playlist/PLtrack",
                ProviderId: "ext.stub",
                Items:
                [
                    new CloudPlaylistItem("vid_1", "Song One", "Artist", "Tracked Mix", 180, null, 1),
                    new CloudPlaylistItem("vid_2", "Song Two", "Artist", "Tracked Mix", 190, null, 2),
                    new CloudPlaylistItem("vid_3", "Song Three", "Artist", "Tracked Mix", 200, null, 3),
                ])));

        Assert.Equal(2, updateResult.AddedCount);
        Assert.Equal(1, updateResult.SkippedCount);
        Assert.Equal(0, updateResult.FailedCount);
        Assert.Equal(3, updateResult.TotalRemoteCount);
        Assert.Equal(["vid_2", "vid_3"], requestedIds);
        Assert.True(File.Exists(Path.Combine(exportResult.DestinationFolder, "Song One.m4a")));
        Assert.True(File.Exists(Path.Combine(exportResult.DestinationFolder, "Song Two.m4a")));
        Assert.True(File.Exists(Path.Combine(exportResult.DestinationFolder, "Song Three.m4a")));
        Assert.True(File.Exists(keepNotePath));

        var updatedManifest = CloudExporter.LoadManifest(exportResult.DestinationFolder);
        Assert.NotNull(updatedManifest);
        Assert.Equal(3, updatedManifest!.Tracks.Count);
        Assert.Equal("Song Three.m4a", updatedManifest.Tracks["vid_3"]);
    }

    [Fact]
    public async Task LibraryStoreAddRootAutoDetectsCloudManifest()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();
        string savedDir = TestHelpers.MakeTempDir();

        CloudExporter.SaveManifest(
            savedDir,
            new CloudFolderManifest(
                SourceUrl: "https://www.bilibili.com/video/BV1xx411c7mD",
                RemoteId: "BV1xx411c7mD",
                CloudKind: RootKind.CloudBilibili.ToString(),
                LastSyncedUtc: DateTimeOffset.UtcNow,
                Tracks: new Dictionary<string, string> { ["BV1xx411c7mD_1"] = "Track.m4a" }));

        var store = new LibraryStore(
            stateDir,
            musicDir,
            new StubMetadataReader(),
            new ArtworkCache(Path.Combine(stateDir, "Artwork")));

        await store.AddRootAsync(savedDir);

        var added = Assert.Single(store.Roots, r => string.Equals(r.Path, Path.GetFullPath(savedDir), StringComparison.OrdinalIgnoreCase));
        Assert.True(added.IsCloudTrackedLocal);
        Assert.Equal(RootKind.Picked, added.Kind);
        Assert.Equal(RootKind.CloudBilibili, added.LinkedCloudKind);
        Assert.Equal("https://www.bilibili.com/video/BV1xx411c7mD", added.SourceUrl);
        Assert.Equal("BV1xx411c7mD", added.RemoteId);
        Assert.Null(added.Cookie);
    }

    [Fact]
    public async Task ExportPlaylistAndIncrementalUpdateWorkForGoogleDrive()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string parentDir = TestHelpers.MakeTempDir();

        var cloudId = Guid.NewGuid();
        string folderUrl = "https://drive.google.com/drive/folders/gdFolder1?resourcekey=0-rkFolder";
        var cloudRoot = new LibraryRoot(
            Id: cloudId,
            Name: "Drive Jazz",
            Kind: RootKind.CloudGoogleDrive,
            Path: folderUrl,
            SourceUrl: folderUrl,
            RemoteId: "gdFolder1");

        var t1 = MakeCloudTrack(cloudId, "gd_file_1?resourcekey=0-rk1", "Blue Note", artist: "Google Drive", album: "Drive Jazz", trackNumber: 1, source: CloudSources.GoogleDrive);
        var t2 = MakeCloudTrack(cloudId, "gd_file_2", "Autumn Leaves", artist: "Google Drive", album: "SubDisc", trackNumber: 2, source: CloudSources.GoogleDrive);
        byte[] mp3Bytes = MakeMinimalMp3Bytes();

        var downloadedIds = new List<string>();
        bool includeThirdTrack = false;

        var handler = new StubHttpHandler(req =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            if (uri.Contains("/drive/folders/gdFolder1", StringComparison.Ordinal))
            {
                string rows = includeThirdTrack
                    ? """["gd_file_1",["gdFolder1"],"Blue Note.mp3","audio/mpeg","https://drive.google.com/file/d/gd_file_1/view?resourcekey=0-rk1"],["gd_file_2",["gdFolder1"],"Autumn Leaves.mp3","audio/mpeg"],["gd_file_3",["gdFolder1"],"Night Train.mp3","audio/mpeg"]"""
                    : """["gd_file_1",["gdFolder1"],"Blue Note.mp3","audio/mpeg","https://drive.google.com/file/d/gd_file_1/view?resourcekey=0-rk1"],["gd_file_2",["gdFolder1"],"Autumn Leaves.mp3","audio/mpeg"]""";
                string html = $"<html><head><title>Drive Jazz - Google Drive</title></head><body><script>window['_DRIVE_ivd'] = '[[{rows}]]';</script></body></html>";
                return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(html, Encoding.UTF8, "text/html") };
            }

            if (uri.StartsWith("https://drive.usercontent.google.com/download", StringComparison.Ordinal))
            {
                string fileId = uri.Contains("id=gd_file_1", StringComparison.Ordinal) ? "gd_file_1"
                    : uri.Contains("id=gd_file_2", StringComparison.Ordinal) ? "gd_file_2"
                    : "gd_file_3";
                if (req.Headers.Range is null)
                {
                    downloadedIds.Add(fileId);
                }

                var resp = new HttpResponseMessage(req.Headers.Range is not null ? HttpStatusCode.PartialContent : HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(mp3Bytes)
                };
                resp.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("audio/mpeg");
                return resp;
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var exporter = new CloudExporter(
            new CloudAudioCache(cacheDir, handler: handler),
            new CloudProviderRegistry(new GoogleDriveClient(handler)));

        var exportResult = await exporter.ExportPlaylistAsync(cloudRoot, [t1, t2], parentDir, "Drive Jazz");
        Assert.Equal(2, exportResult.SavedCount);
        Assert.Equal(0, exportResult.FailedCount);
        Assert.True(File.Exists(Path.Combine(exportResult.DestinationFolder, "Blue Note.mp3")));
        Assert.True(File.Exists(Path.Combine(exportResult.DestinationFolder, "Autumn Leaves.mp3")));

        var manifest = CloudExporter.LoadManifest(exportResult.DestinationFolder);
        Assert.NotNull(manifest);
        Assert.Equal(RootKind.CloudGoogleDrive.ToString(), manifest!.CloudKind);
        Assert.Equal(2, manifest.Tracks.Count);

        // Delete Autumn Leaves locally, add gd_file_3 remotely, and run incremental update via _googleDrive client.
        File.Delete(Path.Combine(exportResult.DestinationFolder, "Autumn Leaves.mp3"));
        includeThirdTrack = true;
        downloadedIds.Clear();

        var trackedLocalRoot = new LibraryRoot(
            Id: Guid.NewGuid(),
            Name: "Drive Jazz",
            Kind: RootKind.Picked,
            Path: exportResult.DestinationFolder,
            SourceUrl: cloudRoot.SourceUrl,
            RemoteId: cloudRoot.RemoteId,
            LinkedCloudKind: RootKind.CloudGoogleDrive);

        var updateResult = await exporter.UpdateLocalFolderAsync(trackedLocalRoot);
        Assert.Equal(2, updateResult.AddedCount);
        Assert.Equal(1, updateResult.SkippedCount);
        Assert.Equal(0, updateResult.FailedCount);
        Assert.Equal(3, updateResult.TotalRemoteCount);
        Assert.Equal(["gd_file_2", "gd_file_3"], downloadedIds);
        Assert.True(File.Exists(Path.Combine(exportResult.DestinationFolder, "Blue Note.mp3")));
        Assert.True(File.Exists(Path.Combine(exportResult.DestinationFolder, "Autumn Leaves.mp3")));
        Assert.True(File.Exists(Path.Combine(exportResult.DestinationFolder, "Night Train.mp3")));
    }

    [Fact]
    public async Task ExportTrackAsyncReportsByteProgressAndSpeed()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string destDir = TestHelpers.MakeTempDir();
        var rootId = Guid.NewGuid();
        var track = MakeCloudTrack(rootId, "vidbyteprog1", "Large Bitstream");

        byte[] payload = new byte[200_000];
        Array.Fill(payload, (byte)0x5A);

        var handler = new StubHttpHandler(req =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            if (uri.StartsWith("https://cdn.example/large.m4a", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(payload)
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var registry = MakeRegistryWithStub(handler, (_, _) => Task.FromResult(new CloudAudioStream("https://cdn.example/large.m4a", ".m4a")));
        var exporter = new CloudExporter(
            new CloudAudioCache(cacheDir, handler: handler),
            registry);

        var progressEvents = new List<CloudExportProgress>();
        var progress = new SynchronousProgress<CloudExportProgress>(p => progressEvents.Add(p));

        string exported = await exporter.ExportTrackAsync(track, root: null, destDir, progress);
        Assert.Equal(payload, File.ReadAllBytes(exported));
        Assert.NotEmpty(progressEvents);
        Assert.Equal(1, progressEvents[^1].Completed);
        Assert.Equal(1, progressEvents[^1].Total);
        Assert.Equal(200_000, progressEvents[^1].BytesDownloaded);
        Assert.Equal(200_000, progressEvents[^1].TotalBytes);
        Assert.Equal(1.0, progressEvents[^1].OverallFraction);
        Assert.Contains(progressEvents, p => p.BytesDownloaded > 0 && p.BytesPerSecond >= 0);
    }

    [Fact]
    public async Task UpdateLocalFolderAsyncSubfolderWithTrackingOverrideUpdatesManifestSourceUrl()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string parentDir = TestHelpers.MakeTempDir();
        string subDir = Path.Combine(parentDir, "SubAlbum");
        Directory.CreateDirectory(subDir);

        byte[] m4aBytes = MakeMinimalM4aHeaderBytes();
        CloudExporter.SaveManifest(subDir, new CloudFolderManifest(
            SourceUrl: "https://stub.example/playlist/PL_STALE_OLD",
            RemoteId: "PL_STALE_OLD",
            CloudKind: RootKind.CloudExtension.ToString(),
            LastSyncedUtc: DateTimeOffset.UtcNow.AddDays(-1),
            Tracks: new Dictionary<string, string>(StringComparer.Ordinal),
            ProviderId: "ext.stub"));

        var requestedUrls = new List<string>();
        var handler = new StubHttpHandler(req =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            requestedUrls.Add(uri);

            if (uri.StartsWith("https://cdn.example/fresh.m4a", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(m4aBytes)
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var registry = MakeRegistryWithStub(
            handler,
            resolve: (_, _) => Task.FromResult(new CloudAudioStream("https://cdn.example/fresh.m4a", ".m4a")),
            fetch: url =>
            {
                requestedUrls.Add(url);
                return Task.FromResult(new CloudPlaylistResult(
                    Kind: RootKind.CloudExtension,
                    RemoteId: "PL_OVERRIDE_NEW",
                    Title: "Updated SubAlbum",
                    SourceUrl: url,
                    ProviderId: "ext.stub",
                    Items: [new CloudPlaylistItem("vidnew00001", "Fresh Air", "Cloud Band", "Updated SubAlbum", 180, null, 1)]));
            });
        var exporter = new CloudExporter(new CloudAudioCache(cacheDir, handler: handler), registry);

        var localParentRoot = new LibraryRoot(Guid.NewGuid(), "Music Parent", RootKind.Picked, parentDir);
        var overrideTracking = new CloudTrackingInfo(
            sourceUrl: "https://stub.example/playlist/PL_OVERRIDE_NEW",
            remoteId: "PL_OVERRIDE_NEW",
            cloudKind: RootKind.CloudExtension,
            providerId: "ext.stub");

        var progressEvents = new List<CloudExportProgress>();
        var result = await exporter.UpdateLocalFolderAsync(
            localParentRoot,
            progress: new SynchronousProgress<CloudExportProgress>(p => progressEvents.Add(p)),
            targetFolderPath: subDir,
            trackingOverride: overrideTracking);

        Assert.Equal(1, result.AddedCount);
        Assert.Equal(0, result.FailedCount);
        Assert.True(File.Exists(Path.Combine(subDir, "Fresh Air.m4a")));
        Assert.Contains(requestedUrls, u => u.Contains("PL_OVERRIDE_NEW", StringComparison.Ordinal));
        Assert.DoesNotContain(requestedUrls, u => u.Contains("PL_STALE_OLD", StringComparison.Ordinal));

        var reloadedManifest = CloudExporter.LoadManifest(subDir);
        Assert.NotNull(reloadedManifest);
        Assert.Equal("https://stub.example/playlist/PL_OVERRIDE_NEW", reloadedManifest!.SourceUrl);
        Assert.Equal("PL_OVERRIDE_NEW", reloadedManifest.RemoteId);
        Assert.Contains(progressEvents, p => p.BytesDownloaded > 0);
    }

    [Fact]
    public async Task ExportTrackAsyncForwardsQualityOverrideToCacheAndResolver()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string destDir = TestHelpers.MakeTempDir();
        byte[] mp3Bytes = MakeMinimalMp3Bytes();
        var rootId = Guid.NewGuid();
        var track = MakeCloudTrack(rootId, "vid_q1", "Quality Track");
        var root = new LibraryRoot(
            Id: rootId,
            Name: "Stub",
            Kind: RootKind.CloudExtension,
            Path: null,
            SourceUrl: "https://stub.example/playlist/PL_Q",
            RemoteId: "PL_Q",
            ProviderId: "ext.stub");

        var downloadedUrls = new List<string>();
        var handler = new StubHttpHandler(req =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            if (req.Method == HttpMethod.Get && uri.StartsWith("https://cdn.example/", StringComparison.Ordinal))
            {
                downloadedUrls.Add(uri);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(mp3Bytes)
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var cache = new CloudAudioCache(cacheDir, handler: handler);
        var registry = MakeRegistryWithStub(
            handler,
            resolve: (_, quality) => Task.FromResult(new CloudAudioStream(
                quality == "low" ? "https://cdn.example/low-48.m4a" : "https://cdn.example/high-128.m4a",
                ".m4a",
                ActualQuality: quality)),
            qualities: [new ExtensionQualityOption("highest", "High"), new ExtensionQualityOption("low", "Low")]);
        var exporter = new CloudExporter(cache, registry);

        string savedPath = await exporter.ExportTrackAsync(
            track,
            root,
            destDir,
            progress: null,
            suppliedArtworkBytes: null,
            qualityOverride: "low");

        Assert.True(File.Exists(savedPath));
        Assert.NotEmpty(downloadedUrls);
        Assert.All(downloadedUrls, u => Assert.Equal("https://cdn.example/low-48.m4a", u));
        Assert.NotNull(cache.TryGetCachedPath(track.Id, "low"));
        Assert.Null(cache.TryGetCachedPath(track.Id, "highest"));
    }

    [Fact]
    public async Task GoogleDriveExportPreservesRealEmbeddedTagsAndArtworkWhenPlaceholderSupplied()
    {
        string cacheDir = TestHelpers.MakeTempDir();
        string destDir = TestHelpers.MakeTempDir();
        string fixturePath = Path.Combine(TestHelpers.MakeTempDir(), "tagged-drive-fixture.mp3");
        File.WriteAllBytes(fixturePath, MakeMinimalMp3Bytes());
        using (var tagFile = TagLib.File.Create(fixturePath))
        {
            tagFile.Tag.Title = "Midnight Reverie";
            tagFile.Tag.Performers = ["Real Studio Artist"];
            tagFile.Tag.Album = "Real Studio Album";
            tagFile.Tag.AlbumArtists = ["Real Album Artist"];
            tagFile.Tag.Genres = ["Jazz"];
            tagFile.Tag.Pictures =
            [
                new TagLib.Picture(new TagLib.ByteVector(ValidPngBytes))
                {
                    Type = TagLib.PictureType.FrontCover,
                    MimeType = "image/png"
                }
            ];
            tagFile.Save();
        }
        byte[] taggedMp3Bytes = File.ReadAllBytes(fixturePath);

        var cloudId = Guid.NewGuid();
        var gdriveTrack = MakeCloudTrack(
            cloudId,
            "gd_tagged_1",
            "Midnight Reverie",
            artist: "Google Drive",
            album: "Drive Folder",
            trackNumber: 1,
            source: CloudSources.GoogleDrive);
        var cloudRoot = new LibraryRoot(
            Id: cloudId,
            Name: "Drive Folder",
            Kind: RootKind.CloudGoogleDrive,
            Path: "https://drive.google.com/drive/folders/gdFolderTagged",
            SourceUrl: "https://drive.google.com/drive/folders/gdFolderTagged",
            RemoteId: "gdFolderTagged");

        var handler = new StubHttpHandler(req =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            if (uri.StartsWith("https://drive.usercontent.google.com/download", StringComparison.Ordinal))
            {
                var resp = new HttpResponseMessage(req.Headers.Range is not null ? HttpStatusCode.PartialContent : HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(taggedMp3Bytes)
                };
                resp.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("audio/mpeg");
                return resp;
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var exporter = new CloudExporter(
            new CloudAudioCache(cacheDir, handler: handler),
            new CloudProviderRegistry(new GoogleDriveClient(handler)));

        string savedPath = await exporter.ExportTrackAsync(gdriveTrack, cloudRoot, destDir);
        Assert.True(File.Exists(savedPath));

        using var exportedTag = TagLib.File.Create(savedPath);
        Assert.Equal("Midnight Reverie", exportedTag.Tag.Title);
        Assert.Equal(["Real Studio Artist"], exportedTag.Tag.Performers);
        Assert.Equal("Real Studio Album", exportedTag.Tag.Album);
        Assert.Equal(["Real Album Artist"], exportedTag.Tag.AlbumArtists);
        Assert.Equal(["Jazz"], exportedTag.Tag.Genres);
        Assert.Single(exportedTag.Tag.Pictures);
        Assert.Equal(ValidPngBytes, exportedTag.Tag.Pictures[0].Data.Data);
    }

    [Fact]
    public void TagLibMetadataReaderTryWriteTagsPreservesExistingEmbeddedTagsAndPicturesAgainstPlaceholders()
    {
        string mp3Path = Path.Combine(TestHelpers.MakeTempDir(), "preserve.mp3");
        File.WriteAllBytes(mp3Path, MakeMinimalMp3Bytes());
        using (var initial = TagLib.File.Create(mp3Path))
        {
            initial.Tag.Title = "Original Title";
            initial.Tag.Performers = ["Original Artist"];
            initial.Tag.Album = "Original Album";
            initial.Tag.AlbumArtists = ["Original Album Artist"];
            initial.Tag.Genres = ["Ambient"];
            initial.Tag.Pictures =
            [
                new TagLib.Picture(new TagLib.ByteVector(ValidPngBytes))
                {
                    Type = TagLib.PictureType.FrontCover,
                    MimeType = "image/png"
                }
            ];
            initial.Save();
        }

        bool ok = TagLibMetadataReader.TryWriteTags(
            mp3Path,
            title: "Updated Title",
            artist: "Google Drive",
            album: "Unknown Album",
            genre: null,
            artworkBytes: null);
        Assert.True(ok);

        using var after = TagLib.File.Create(mp3Path);
        Assert.Equal("Updated Title", after.Tag.Title);
        Assert.Equal(["Original Artist"], after.Tag.Performers);
        Assert.Equal("Original Album", after.Tag.Album);
        Assert.Equal(["Original Album Artist"], after.Tag.AlbumArtists);
        Assert.Equal(["Ambient"], after.Tag.Genres);
        Assert.Single(after.Tag.Pictures);
        Assert.Equal(ValidPngBytes, after.Tag.Pictures[0].Data.Data);
    }

    private sealed class SynchronousProgress<T> : IProgress<T>
    {
        private readonly Action<T> _handler;
        public SynchronousProgress(Action<T> handler) => _handler = handler;
        public void Report(T value) => _handler(value);
    }
}
