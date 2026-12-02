using System.Buffers.Binary;
using System.IO.Compression;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using MusicoWindows.Cloud;
using MusicoWindows.Core;
using MusicoWindows.Extensions;
using MusicoWindows.Models;
using MusicoWindows.Stores;
using Xunit;

namespace MusicoWindows.Tests;

public sealed class CloudMetadataParsingTests
{
    private sealed class StubHttpHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> _responder;

        public StubHttpHandler(Func<HttpRequestMessage, HttpResponseMessage> responder)
            => _responder = (req, _) => Task.FromResult(responder(req));

        public StubHttpHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> responder)
            => _responder = responder;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            return _responder(request, cancellationToken);
        }
    }

    // =========================================================================
    // Stage 1: FilenameMetadataParser & Models Contract
    // =========================================================================

    [Theory]
    [InlineData("01 - Hikaru Utada - First Love.flac", 1, "Hikaru Utada", "First Love")]
    [InlineData("02. Self-Control.mp3", 2, null, "Self-Control")]
    [InlineData("03_U.N.Owen Was Her.wav", 3, null, "U.N.Owen Was Her")]
    [InlineData("1-04 - Jean-Luc – Deep Dive.m4a", 4, "Jean-Luc", "Deep Dive")]
    [InlineData("(05) Aimer — Brave Shine.opus", 5, "Aimer", "Brave Shine")]
    [InlineData("Artist \uFF0D Fullwidth Title.ogg", null, "Artist", "Fullwidth Title")]
    [InlineData("First - Second - Third.mp3", null, "First", "Second - Third")]
    [InlineData("00 - Invalid Track Zero.mp3", 0, null, "Invalid Track Zero")]
    [InlineData("3.14 Pi Song.mp3", null, null, "3.14 Pi Song")]
    [InlineData("  Plain Track Without Ext  ", null, null, "Plain Track Without Ext")]
    public void FilenameMetadataParserExtractsTrackNumberArtistAndTitle(
        string input,
        int? expectedTrackNumber,
        string? expectedArtist,
        string expectedTitle)
    {
        var parsed = FilenameMetadataParser.Parse(input);
        if (expectedTrackNumber == 0)
        {
            // Out-of-range track numbers (0 or >999) are NOT stripped as leading track numbers.
            Assert.Null(parsed.TrackNumber);
            Assert.Equal("00", parsed.Artist);
            Assert.Equal("Invalid Track Zero", parsed.Title);
            return;
        }

        Assert.Equal(expectedTrackNumber, parsed.TrackNumber);
        Assert.Equal(expectedArtist, parsed.Artist);
        Assert.Equal(expectedTitle, parsed.Title);
    }

    [Fact]
    public void ExtensionManifestMetadataModeJsonDefaultsAndRoundTrips()
    {
        var defaultManifest = JsonSerializer.Deserialize<ExtensionManifest>(
            """{"id":"ext.api","name":"Api","version":"1.0.0"}""",
            ExtensionJson.Options);
        Assert.NotNull(defaultManifest);
        Assert.Equal(CloudMetadataMode.ApiProvided, defaultManifest!.EffectiveMetadataMode);

        var unknownManifest = JsonSerializer.Deserialize<ExtensionManifest>(
            """{"id":"ext.unk","name":"Unk","version":"1.0.0","metadataMode":"future_mode"}""",
            ExtensionJson.Options);
        Assert.NotNull(unknownManifest);
        Assert.Equal(CloudMetadataMode.ApiProvided, unknownManifest!.EffectiveMetadataMode);

        var embeddedManifest = JsonSerializer.Deserialize<ExtensionManifest>(
            """{"id":"ext.emb","name":"Emb","version":"1.0.0","metadataMode":"file_embedded"}""",
            ExtensionJson.Options);
        Assert.NotNull(embeddedManifest);
        Assert.Equal(CloudMetadataMode.FileEmbedded, embeddedManifest!.EffectiveMetadataMode);

        string serialized = JsonSerializer.Serialize(embeddedManifest, ExtensionJson.Options);
        Assert.Contains("\"metadataMode\":\"file_embedded\"", serialized, StringComparison.Ordinal);
    }

    [Fact]
    public void TrackMetadataOriginLegacyInferenceAndJsonSerialization()
    {
        var baseTrack = new Track(
            Id: "id1",
            RootId: Guid.NewGuid(),
            RelativePath: "song.mp3",
            Title: "Song",
            Artist: "Google Drive",
            Album: "Folder",
            AlbumArtist: "Google Drive",
            TrackNumber: 1,
            DiscNumber: 1,
            DurationSeconds: 0,
            FileSize: 0,
            ModifiedUtc: DateTimeOffset.UnixEpoch,
            HasEmbeddedLyrics: false,
            DateAddedUtc: DateTimeOffset.UnixEpoch,
            CloudSource: CloudSources.GoogleDrive);

        Assert.Equal(TrackMetadataOrigin.FilenameFallback, baseTrack.EffectiveMetadataOrigin);

        // Even after Artist was parsed from filename, gdrive track with no duration/art/genre/lyrics infers FilenameFallback.
        var parsedNameTrack = baseTrack with { Artist = "Unknown Artist" };
        Assert.Equal(TrackMetadataOrigin.FilenameFallback, parsedNameTrack.EffectiveMetadataOrigin);

        // GDrive track that already received embedded tags infers EmbeddedTags.
        var enrichedGdrive = baseTrack with { Artist = "Real Artist", DurationSeconds = 180 };
        Assert.Equal(TrackMetadataOrigin.EmbeddedTags, enrichedGdrive.EffectiveMetadataOrigin);

        // Other cloud source infers ProviderListing; local track infers EmbeddedTags.
        var otherCloud = baseTrack with { CloudSource = CloudSources.Bilibili, Artist = "Some Uploader" };
        Assert.Equal(TrackMetadataOrigin.ProviderListing, otherCloud.EffectiveMetadataOrigin);

        var localTrack = baseTrack with { CloudSource = null, Artist = "Local Artist" };
        Assert.Equal(TrackMetadataOrigin.EmbeddedTags, localTrack.EffectiveMetadataOrigin);

        // Explicit wire serialization check
        var withExplicit = parsedNameTrack with
        {
            MetadataOrigin = TrackMetadataOrigin.UserOverride,
            RemoteFileSize = 123456
        };
        string json = JsonSerializer.Serialize(withExplicit, Persistence.JsonOptions);
        Assert.Contains("\"user_override\"", json, StringComparison.Ordinal);
        Assert.Contains("\"remoteFileSize\":123456", json, StringComparison.Ordinal);

        var roundTripped = JsonSerializer.Deserialize<Track>(json, Persistence.JsonOptions);
        Assert.NotNull(roundTripped);
        Assert.Equal(TrackMetadataOrigin.UserOverride, roundTripped!.MetadataOrigin);
        Assert.Equal(123456L, roundTripped.RemoteFileSize);
    }

    [Fact]
    public async Task GoogleDriveClientUsesFilenameParserCapturesSizeAndForwardsFallbackExtension()
    {
        const string folderIvd = """[["gd1",["rootA"],"03 - Artist A - Song Title.flac","audio/flac"]]""";
        var handler = new StubHttpHandler(req =>
        {
            string url = req.RequestUri!.AbsoluteUri;
            if (url.Contains("/drive/folders/rootA", StringComparison.Ordinal))
            {
                string html = $"<html><head><title>Drive Mix - Google Drive</title></head><body><script>window['_DRIVE_ivd'] = '{folderIvd}';</script></body></html>";
                return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(html, Encoding.UTF8, "text/html") };
            }
            if (url.Contains("drive.google.com/file/d/single1/view", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("<html><head><title>UnknownToken - Google Drive</title></head></html>", Encoding.UTF8, "text/html")
                };
            }
            if (url.StartsWith("https://drive.usercontent.google.com/download", StringComparison.Ordinal))
            {
                if (url.Contains("id=single1", StringComparison.Ordinal))
                {
                    var probeResp = new HttpResponseMessage(HttpStatusCode.PartialContent)
                    {
                        Content = new ByteArrayContent([0x66])
                    };
                    probeResp.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
                    probeResp.Content.Headers.ContentRange = new ContentRangeHeaderValue(0, 0, 987654);
                    probeResp.Content.Headers.ContentDisposition = new ContentDispositionHeaderValue("attachment")
                    {
                        FileName = "07. Solo Artist - Probe Track.flac"
                    };
                    return probeResp;
                }

                // Opaque octet-stream response with no filename header: fallbackExtension from provider must win!
                var fallbackResp = new HttpResponseMessage(HttpStatusCode.PartialContent)
                {
                    Content = new ByteArrayContent([0x66])
                };
                fallbackResp.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
                fallbackResp.Content.Headers.ContentRange = new ContentRangeHeaderValue(0, 0, 444555);
                return fallbackResp;
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var client = new GoogleDriveClient(handler);
        var folder = await client.FetchPlaylistAsync("https://drive.google.com/drive/folders/rootA");
        var folderItem = Assert.Single(folder.Items);
        Assert.Equal("Song Title", folderItem.Title);
        Assert.Equal("Artist A", folderItem.Artist);
        Assert.Equal(3, folderItem.TrackNumber);
        Assert.DoesNotContain("Google Drive", folderItem.Artist, StringComparison.Ordinal);

        var single = await client.FetchPlaylistAsync("https://drive.google.com/file/d/single1/view");
        var singleItem = Assert.Single(single.Items);
        Assert.Equal("Probe Track", singleItem.Title);
        Assert.Equal("Solo Artist", singleItem.Artist);
        Assert.Equal(7, singleItem.TrackNumber);
        Assert.Equal(".flac", singleItem.FileExtension);
        Assert.Equal(987654L, singleItem.RemoteFileSize);

        // Authorized/OAuth or fallback ResolveAudioStreamAsync forwards fallbackExtension instead of null!
        var provider = new GoogleDriveCloudProvider(client);
        var resolved = await provider.ResolveAudioStreamAsync("gd_opaque", "Sub/Song.flac", null, null);
        Assert.Equal(".flac", resolved.Extension);
        Assert.Equal(444555L, resolved.ContentLength);
    }

    // =========================================================================
    // Stage 2: Magic-Byte Sniffing, CloudAudioCache, MetadataReader, HttpRangeStream
    // =========================================================================

    [Theory]
    [InlineData(".flac", "audio/flac", new byte[] { (byte)'f', (byte)'L', (byte)'a', (byte)'C', 0, 0, 0, 0x22 })]
    [InlineData(".mp3", "audio/mpeg", new byte[] { (byte)'I', (byte)'D', (byte)'3', 3, 0, 0, 0, 0, 0, 0 })]
    [InlineData(".mp3", "audio/mpeg", new byte[] { 0xFF, 0xFB, 0x90, 0x00, 0, 0, 0, 0 })]
    [InlineData(".m4a", "audio/mp4", new byte[] { 0, 0, 0, 0x18, (byte)'f', (byte)'t', (byte)'y', (byte)'p', (byte)'M', (byte)'4', (byte)'A', (byte)' ' })]
    [InlineData(".ogg", "audio/ogg", new byte[] { (byte)'O', (byte)'g', (byte)'g', (byte)'S', 0, 2, 0, 0 })]
    [InlineData(".opus", "audio/opus", new byte[] { (byte)'O', (byte)'g', (byte)'g', (byte)'S', 0, 2, 0, 0, (byte)'O', (byte)'p', (byte)'u', (byte)'s', (byte)'H', (byte)'e', (byte)'a', (byte)'d' })]
    [InlineData(".wav", "audio/wav", new byte[] { (byte)'R', (byte)'I', (byte)'F', (byte)'F', 0x24, 0, 0, 0, (byte)'W', (byte)'A', (byte)'V', (byte)'E' })]
    [InlineData(".aiff", "audio/aiff", new byte[] { (byte)'F', (byte)'O', (byte)'R', (byte)'M', 0x24, 0, 0, 0, (byte)'A', (byte)'I', (byte)'F', (byte)'F' })]
    [InlineData(".caf", "audio/x-caf", new byte[] { (byte)'c', (byte)'a', (byte)'f', (byte)'f', 0, 1, 0, 0 })]
    [InlineData(".webm", "video/webm", new byte[] { 0x1A, 0x45, 0xDF, 0xA3, 0, 0, 0, 0 })]
    public void AudioHeaderParserSniffsAllSupportedContainers(string expectedExt, string expectedMime, byte[] magicBytes)
    {
        var info = AudioHeaderParser.Sniff(magicBytes);
        Assert.NotNull(info);
        Assert.Equal(expectedExt, info!.Extension);
        Assert.Equal(expectedMime, info.MimeType);
    }

    [Fact]
    public async Task CloudAudioCacheAndMetadataReaderReconcileMisExtendedAudioFiles()
    {
        string tempDir = TestHelpers.MakeTempDir();
        string cacheDir = Path.Combine(tempDir, "cache");
        byte[] flacBytes = CreateMinimalFlacWithTags("True Flac Title", "True Flac Artist", "True Flac Album");

        // Download claims ".m4a" even though bytes are FLAC container!
        var handler = new StubHttpHandler(_ => new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new ByteArrayContent(flacBytes)
        });
        var cache = new CloudAudioCache(cacheDir, handler: handler);
        string savedPath = await cache.GetOrDownloadAsync(
            "mis_ext_1",
            _ => Task.FromResult(new CloudAudioStream("https://cdn.example/wrong.m4a", ".m4a")));

        Assert.EndsWith(".flac", savedPath, StringComparison.OrdinalIgnoreCase);

        // Save the FLAC payload with a bogus ".m4a" extension on disk and verify TagLibMetadataReader falls back via magic-byte MIME.
        string misNamedLocal = Path.Combine(tempDir, "disguised.m4a");
        await File.WriteAllBytesAsync(misNamedLocal, flacBytes);

        var reader = new TagLibMetadataReader();
        var meta = await reader.ReadAsync(misNamedLocal);
        Assert.Equal("True Flac Title", meta.Title);
        Assert.Equal("True Flac Artist", meta.Artist);
        Assert.Equal("True Flac Album", meta.Album);

        // FolderScanner includes modern lossless/stream containers.
        Assert.Contains("mp4", FolderScanner.AudioExtensions);
        Assert.Contains("alac", FolderScanner.AudioExtensions);
        Assert.Contains("caf", FolderScanner.AudioExtensions);
    }

    [Fact]
    public async Task HttpRangeStreamSupportsPartialReadsNonFaststartMp4AndEnforces4MbBudget()
    {
        // Build a synthetic ~380 KB MP4 where moov+meta is at the END (beyond the 256 KB initial window).
        byte[] nonFaststartMp4 = CreateNonFaststartM4aWithTags(
            mdatPayloadSize: 380 * 1024,
            title: "Tail Moov Song",
            artist: "Range Stream Band",
            album: "End Atom EP");

        int rangeRequests = 0;
        var handler = new StubHttpHandler(req => ServeRange(req, nonFaststartMp4, ref rangeRequests));
        using var http = new HttpClient(handler);

        var probe = await AudioHeaderParser.ParseFromHttpRangeAsync(http, "https://cdn.example/nonfaststart.m4a");
        Assert.NotNull(probe);
        Assert.Equal(".m4a", probe!.DetectedExtension);
        Assert.Equal((long)nonFaststartMp4.Length, probe.TotalBytes);
        Assert.Equal("Tail Moov Song", probe.Metadata.Title);
        Assert.Equal("Range Stream Band", probe.Metadata.Artist);
        Assert.Equal("End Atom EP", probe.Metadata.Album);
        Assert.True(rangeRequests >= 2, $"Expected at least initial + tail range reads, got {rangeRequests}");

        // Verify strict 4 MB per-track budget cap when scanning a huge unparseable stream.
        byte[] hugeGarbage = new byte[10 * 1024 * 1024];
        int hugeRequests = 0;
        var hugeHandler = new StubHttpHandler(req => ServeRange(req, hugeGarbage, ref hugeRequests));
        using var hugeHttp = new HttpClient(hugeHandler);
        using var rangeStream = new HttpRangeStream(hugeHttp, "https://cdn.example/huge.bin");
        await rangeStream.InitializeAsync();

        byte[] readBuf = new byte[1024 * 1024];
        bool budgetExceededThrown = false;
        try
        {
            for (int i = 0; i < 10; i++)
            {
                int n = await rangeStream.ReadAsync(readBuf);
                if (n == 0) break;
            }
        }
        catch (IOException)
        {
            budgetExceededThrown = true;
        }
        Assert.True(budgetExceededThrown);
        Assert.True(rangeStream.BytesFetched <= HttpRangeStream.DefaultMaxBudgetBytes,
            $"Fetched {rangeStream.BytesFetched} bytes which exceeded 4 MB budget.");
    }

    // =========================================================================
    // Stage 3 & 4: CloudMetadataProber, Settings, Precedence, Live Player, Exporter
    // =========================================================================

    [Fact]
    public async Task CloudMetadataProberRespectsSettingsConcurrencyPriorityDedupeAndSizeChange()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();
        string extCacheDir = Path.Combine(stateDir, "ext");

        // Verify CloudMetadataProbeSettingsStore defaults true and persists toggles.
        string probeSettingsPath = Path.Combine(TestHelpers.MakeTempDir(), "cloud_probe_settings.json");
        var settingsStore = new CloudMetadataProbeSettingsStore(probeSettingsPath);
        Assert.True(settingsStore.IsEnabled);
        settingsStore.SetEnabled(false);
        Assert.False(new CloudMetadataProbeSettingsStore(probeSettingsPath).IsEnabled);

        byte[] flac1 = CreateMinimalFlacWithTags("First Tagged", "Band Alpha", "Album One");
        byte[] flac2V1 = CreateMinimalFlacWithTags("Second V1", "Band Beta", "Album Two");
        byte[] flac2V2 = CreateMinimalFlacWithTags("Second V2 Updated", "Band Beta Two", "Album Two");
        bool returnUpdatedSize = false;
        bool failTrack3Once = true;

        var probeOrder = new List<string>();
        int currentConcurrent = 0;
        int maxConcurrent = 0;
        object statsLock = new();

        var handler = new StubHttpHandler(async (req, ct) =>
        {
            string uri = req.RequestUri!.AbsoluteUri;

            // Folder ivd listing for 4 tracks (1 in FolderA, 3 in FolderB)
            if (uri.Contains("/drive/folders/rootProbe", StringComparison.Ordinal))
            {
                string subFolders = """["subA",["rootProbe"],"FolderA","application/vnd.google-apps.folder"],["subB",["rootProbe"],"FolderB","application/vnd.google-apps.folder"]""";
                string html = $"<html><head><title>Probe Root - Google Drive</title></head><body><script>window['_DRIVE_ivd'] = '[[{subFolders}]]';</script></body></html>";
                return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(html, Encoding.UTF8, "text/html") };
            }
            if (uri.Contains("/drive/folders/subA", StringComparison.Ordinal))
            {
                string rows = """["gd_p1",["subA"],"01 - File One.flac","audio/flac"]""";
                string html = $"<html><head><title>FolderA - Google Drive</title></head><body><script>window['_DRIVE_ivd'] = '[[{rows}]]';</script></body></html>";
                return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(html, Encoding.UTF8, "text/html") };
            }
            if (uri.Contains("/drive/folders/subB", StringComparison.Ordinal))
            {
                long p2Size = returnUpdatedSize ? flac2V2.Length : flac2V1.Length;
                string rows =
                    $"[\"gd_p2\",[\"subB\"],\"02 - File Two.flac\",\"audio/flac\",null,null,{p2Size}]," +
                    """["gd_p3",["subB"],"03 - Fail First.flac","audio/flac"],["gd_p4",["subB"],"04 - File Four.flac","audio/flac"]""";
                string html = $"<html><head><title>FolderB - Google Drive</title></head><body><script>window['_DRIVE_ivd'] = '[[{{\"id\":\"gd_p2\",\"name\":\"02 - File Two.flac\",\"mimeType\":\"audio/flac\",\"size\":\"{p2Size}\"}},{rows}]]';</script></body></html>";
                // Simpler pure object array inside _DRIVE_ivd:
                string objIvd = $$"""[{"id":"gd_p2","name":"02 - File Two.flac","mimeType":"audio/flac","size":"{{p2Size}}"},{"id":"gd_p3","name":"03 - Fail First.flac","mimeType":"audio/flac"},{"id":"gd_p4","name":"04 - File Four.flac","mimeType":"audio/flac"}]""";
                html = $"<html><head><title>FolderB - Google Drive</title></head><body><script>window['_DRIVE_ivd'] = '{objIvd}';</script></body></html>";
                return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(html, Encoding.UTF8, "text/html") };
            }

            if (uri.StartsWith("https://drive.usercontent.google.com/download", StringComparison.Ordinal))
            {
                if (req.Headers.Range is { } range && range.Ranges.FirstOrDefault() is { From: 0, To: 0 })
                {
                    string fid = uri.Contains("id=gd_p2", StringComparison.Ordinal) ? "gd_p2"
                        : uri.Contains("id=gd_p3", StringComparison.Ordinal) ? "gd_p3"
                        : uri.Contains("id=gd_p4", StringComparison.Ordinal) ? "gd_p4"
                        : "gd_p1";
                    if (fid == "gd_p3" && failTrack3Once)
                    {
                        return new HttpResponseMessage(HttpStatusCode.InternalServerError);
                    }
                    byte[] target = fid == "gd_p2" ? (returnUpdatedSize ? flac2V2 : flac2V1) : flac1;
                    var resp = new HttpResponseMessage(HttpStatusCode.PartialContent)
                    {
                        Content = new ByteArrayContent([target[0]])
                    };
                    resp.Content.Headers.ContentType = new MediaTypeHeaderValue("audio/flac");
                    resp.Content.Headers.ContentRange = new ContentRangeHeaderValue(0, 0, target.Length);
                    return resp;
                }

                lock (statsLock)
                {
                    currentConcurrent++;
                    if (currentConcurrent > maxConcurrent) maxConcurrent = currentConcurrent;
                }
                try
                {
                    await Task.Delay(25, ct);
                    string fid = uri.Contains("id=gd_p2", StringComparison.Ordinal) ? "gd_p2"
                        : uri.Contains("id=gd_p3", StringComparison.Ordinal) ? "gd_p3"
                        : uri.Contains("id=gd_p4", StringComparison.Ordinal) ? "gd_p4"
                        : "gd_p1";
                    lock (statsLock) { probeOrder.Add(fid); }

                    if (fid == "gd_p3" && failTrack3Once)
                    {
                        return new HttpResponseMessage(HttpStatusCode.InternalServerError);
                    }
                    byte[] payload = fid == "gd_p2" ? (returnUpdatedSize ? flac2V2 : flac2V1) : flac1;
                    int dummyReqs = 0;
                    return ServeRange(req, payload, ref dummyReqs);
                }
                finally
                {
                    lock (statsLock) { currentConcurrent--; }
                }
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var gdrive = new GoogleDriveClient(handler);
        var artwork = new ArtworkCache(Path.Combine(stateDir, "Artwork"));
        var cloudCache = new CloudAudioCache(extCacheDir, handler: handler);
        using var store = new LibraryStore(
            stateDir,
            musicDir,
            new TagLibMetadataReader(),
            artwork,
            cloudCache: cloudCache,
            googleDriveClient: gdrive,
            probeHandler: handler);

        Assert.True(store.CloudMetadataProbeEnabled);
        var root = await store.AddCloudRootAsync("https://drive.google.com/drive/folders/rootProbe");
        await store.WaitForCloudSyncAsync(root.Id);
        await store.MetadataProber.WaitForIdleAsync();

        Assert.True(maxConcurrent <= CloudMetadataProber.MaxWorkers);

        // gd_p1, gd_p2, gd_p4 succeeded -> EmbeddedTags; gd_p3 failed once and is deduped in failed cache!
        var t1 = store.Tracks.Single(t => t.RemoteTrackId == "gd_p1");
        Assert.Equal("First Tagged", t1.Title);
        Assert.Equal("Band Alpha", t1.Artist);
        Assert.Equal(TrackMetadataOrigin.EmbeddedTags, t1.MetadataOrigin);

        var t2 = store.Tracks.Single(t => t.RemoteTrackId == "gd_p2");
        Assert.Equal("Second V1", t2.Title);
        Assert.Equal((long)flac2V1.Length, t2.RemoteFileSize);

        var t3 = store.Tracks.Single(t => t.RemoteTrackId == "gd_p3");
        Assert.Equal(TrackMetadataOrigin.FilenameFallback, t3.MetadataOrigin);
        Assert.Equal(1, store.MetadataProber.FailedCount);

        // Re-enqueuing without manual rescan skips gd_p3 (session dedupe).
        int beforeDedupeHits = probeOrder.Count(id => id == "gd_p3");
        store.MetadataProber.Enqueue(store.Tracks);
        await store.MetadataProber.WaitForIdleAsync();
        Assert.Equal(beforeDedupeHits, probeOrder.Count(id => id == "gd_p3"));

        // UserOverride wins over subsequent EmbeddedTags updates!
        await store.UpdateTrackMetadataAsync(t1.Id, "User Custom Title", "User Artist", "User Album", "Synth");
        var t1User = store.GetTrack(t1.Id)!;
        Assert.Equal(TrackMetadataOrigin.UserOverride, t1User.MetadataOrigin);

        // Change gd_p2 size remotely + allow gd_p3 to succeed, then manual RescanAsync clears failed cache and re-probes gd_p2 & gd_p3!
        returnUpdatedSize = true;
        failTrack3Once = false;
        await store.RescanAsync();
        await store.MetadataProber.WaitForIdleAsync();

        var t1After = store.Tracks.Single(t => t.RemoteTrackId == "gd_p1");
        Assert.Equal("User Custom Title", t1After.Title);
        Assert.Equal(TrackMetadataOrigin.UserOverride, t1After.MetadataOrigin);

        var t2After = store.Tracks.Single(t => t.RemoteTrackId == "gd_p2");
        Assert.Equal("Second V2 Updated", t2After.Title);
        Assert.Equal("Band Beta Two", t2After.Artist);
        Assert.Equal((long)flac2V2.Length, t2After.RemoteFileSize);

        var t3After = store.Tracks.Single(t => t.RemoteTrackId == "gd_p3");
        Assert.Equal("First Tagged", t3After.Title);
        Assert.Equal(TrackMetadataOrigin.EmbeddedTags, t3After.MetadataOrigin);
    }

    [Fact]
    public async Task FileEmbeddedJsExtensionAndExporterPreserveNestedFoldersAndEmbeddedTags()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();
        string cacheDir = TestHelpers.MakeTempDir();
        string exportParent = TestHelpers.MakeTempDir();

        byte[] flacBytes = CreateMinimalFlacWithTags("Embedded Track", "Real Embedded Artist", "Real Embedded Album");

        var handler = new StubHttpHandler(req =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            if (uri.StartsWith("https://cdn.example.test/files/", StringComparison.Ordinal))
            {
                int dummy = 0;
                return ServeRange(req, flacBytes, ref dummy);
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        string script = """
            exports.canHandle = (input) => ({ matched: true, normalizedUrl: input.extractedUrl, remoteId: "drv1", kind: "folder" });
            exports.fetchCollection = async () => ({
              remoteId: "drv1",
              title: "NAS Archive",
              tracks: [
                {
                  remoteTrackId: "f1",
                  title: "01 - Temp Name.flac",
                  relativePath: "Disc 1/Bonus/01 - Temp Name.flac",
                  fileSize: 4096
                }
              ]
            });
            exports.resolveStream = async (ctx, req) => ({
              url: "https://cdn.example.test/files/" + req.remoteTrackId,
              fileExtension: ".flac"
            });
            """;

        byte[] zip = MakeExtensionZipBytes(
            "com.test.nasembedded",
            "1.0.0",
            ["playlist", "stream"],
            ["cdn.example.test"],
            urlPatterns: ["^https?://nas\\.example\\.test/"],
            metadataMode: "file_embedded",
            script: script);

        var registry = new CloudProviderRegistry(new GoogleDriveClient(handler));
        var extStore = new ExtensionStore(stateDir, handler);
        extStore.BindRegistry(registry);
        var pkg = ExtensionPackageLoader.LoadFromBytes(zip, "nas-embedded.musicoext");
        var staged = extStore.StageImportedPackage(pkg);
        extStore.ApproveAndEnable(staged.Id);

        var provider = registry.GetById("ext.com.test.nasembedded");
        Assert.NotNull(provider);
        Assert.Equal(CloudMetadataMode.FileEmbedded, provider!.MetadataMode);

        var cloudCache = new CloudAudioCache(cacheDir, handler: handler);
        using var store = new LibraryStore(
            stateDir,
            musicDir,
            new TagLibMetadataReader(),
            new ArtworkCache(Path.Combine(stateDir, "Artwork")),
            cloudCache: cloudCache,
            providerRegistry: registry,
            extensions: extStore,
            probeHandler: handler);

        var root = await store.AddCloudRootAsync("https://nas.example.test/share/drv1");
        await store.MetadataProber.WaitForIdleAsync();

        var track = Assert.Single(store.Tracks);
        Assert.Equal("Embedded Track", track.Title);
        Assert.Equal("Real Embedded Artist", track.Artist);
        Assert.Equal("Real Embedded Album", track.Album);
        Assert.Equal(TrackMetadataOrigin.EmbeddedTags, track.MetadataOrigin);

        // Export nested cloud root preserves subfolder hierarchy ("Disc 1/Bonus/...") without overwriting embedded tags!
        var exporter = new CloudExporter(cloudCache, registry, store.Artwork, extStore);
        var exportResult = await exporter.ExportPlaylistAsync(root, [track], exportParent, "NAS Archive");
        Assert.Equal(1, exportResult.SavedCount);

        string expectedNestedPath = Path.Combine(exportResult.DestinationFolder, "Disc 1", "Bonus", "Embedded Track.flac");
        Assert.True(File.Exists(expectedNestedPath), $"Expected nested export at {expectedNestedPath}");

        var exportedManifest = CloudExporter.LoadManifest(exportResult.DestinationFolder);
        Assert.NotNull(exportedManifest);
        Assert.Equal("Disc 1/Bonus/Embedded Track.flac", exportedManifest!.Tracks["f1"]);

        using var exportedTag = TagLib.File.Create(expectedNestedPath);
        Assert.Equal("Embedded Track", exportedTag.Tag.Title);
        Assert.Equal("Real Embedded Artist", exportedTag.Tag.FirstPerformer);

        // Traversal segments ("..") in Track.RelativePath must never escape the export directory.
        string traversalDir = TestHelpers.MakeTempDir();
        var traversalTrack = track with { Id = Track.MakeId(root.Id, "Safe/../../Escape/track.flac"), RelativePath = "Safe/../../Escape/track.flac", RemoteTrackId = "f1" };
        var traversalRes = await exporter.ExportPlaylistAsync(root, [traversalTrack], traversalDir, "TraversalCheck");
        Assert.Equal(1, traversalRes.SavedCount);
        string safeDest = Path.Combine(traversalRes.DestinationFolder, "Safe", "Escape", "Embedded Track.flac");
        Assert.True(File.Exists(safeDest), $"Expected sanitized nested export inside root at {safeDest}");
    }

    // =========================================================================
    // Synthetic Audio Container & HTTP Range Helpers
    // =========================================================================

    private static HttpResponseMessage ServeRange(HttpRequestMessage req, byte[] fullPayload, ref int rangeCount)
    {
        if (req.Headers.Range is { } rangeHeader && rangeHeader.Ranges.FirstOrDefault() is { } range)
        {
            rangeCount++;
            long from = range.From ?? Math.Max(0, fullPayload.Length - (range.To ?? 0));
            long to = range.To is long t && range.From.HasValue ? Math.Min(t, fullPayload.Length - 1) : fullPayload.Length - 1;
            if (from < 0 || from >= fullPayload.Length || to < from)
            {
                return new HttpResponseMessage(HttpStatusCode.RequestedRangeNotSatisfiable);
            }
            int len = (int)(to - from + 1);
            byte[] slice = new byte[len];
            Buffer.BlockCopy(fullPayload, (int)from, slice, 0, len);
            var resp = new HttpResponseMessage(HttpStatusCode.PartialContent)
            {
                Content = new ByteArrayContent(slice)
            };
            resp.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
            resp.Content.Headers.ContentRange = new ContentRangeHeaderValue(from, to, fullPayload.Length);
            return resp;
        }

        var fullResp = new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new ByteArrayContent(fullPayload)
        };
        fullResp.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        return fullResp;
    }

    private static byte[] CreateMinimalFlacWithTags(string title, string artist, string album)
    {
        // Minimal valid FLAC stream with STREAMINFO (44.1kHz, 2ch, 16bit, 44100 samples = 1s) + VORBIS_COMMENT + tiny silent frame.
        byte[] streamInfo = new byte[34];
        // min/max block size = 4096
        streamInfo[0] = 0x10; streamInfo[1] = 0x00;
        streamInfo[2] = 0x10; streamInfo[3] = 0x00;
        // Sample rate 44100 (20 bits), channels-1=1 (3 bits), bps-1=15 (5 bits), totalSamples=44100 (36 bits)
        ulong packed = ((ulong)44100 << 44) | ((ulong)1 << 41) | ((ulong)15 << 36) | 44100UL;
        for (int i = 0; i < 8; i++)
        {
            streamInfo[10 + i] = (byte)((packed >> (56 - i * 8)) & 0xFF);
        }

        byte[] vcPayload = BuildVorbisCommentPayload(
            ("TITLE", title),
            ("ARTIST", artist),
            ("ALBUM", album));

        using var ms = new MemoryStream();
        ms.Write("fLaC"u8);
        // Header 0: STREAMINFO, not last
        ms.WriteByte(0x00);
        WriteUInt24BigEndian(ms, (uint)streamInfo.Length);
        ms.Write(streamInfo);
        // Header 1: VORBIS_COMMENT (type 4), last metadata block (0x84)
        ms.WriteByte(0x84);
        WriteUInt24BigEndian(ms, (uint)vcPayload.Length);
        ms.Write(vcPayload);
        // Minimal audio bytes padding
        ms.Write(new byte[64]);
        return ms.ToArray();
    }

    private static byte[] BuildVorbisCommentPayload(params (string Key, string Value)[] entries)
    {
        using var ms = new MemoryStream();
        byte[] vendor = "MusicoTest"u8.ToArray();
        WriteUInt32LittleEndian(ms, (uint)vendor.Length);
        ms.Write(vendor);
        WriteUInt32LittleEndian(ms, (uint)entries.Length);
        foreach (var (k, v) in entries)
        {
            byte[] utf8 = Encoding.UTF8.GetBytes($"{k}={v}");
            WriteUInt32LittleEndian(ms, (uint)utf8.Length);
            ms.Write(utf8);
        }
        return ms.ToArray();
    }

    private static byte[] CreateNonFaststartM4aWithTags(int mdatPayloadSize, string title, string artist, string album)
    {
        byte[] ftyp = Atom("ftyp", [
            (byte)'M', (byte)'4', (byte)'A', (byte)' ',
            0, 0, 0, 0,
            (byte)'M', (byte)'4', (byte)'A', (byte)' ',
            (byte)'i', (byte)'s', (byte)'o', (byte)'m'
        ]);
        byte[] mdat = Atom("mdat", new byte[mdatPayloadSize]);

        // mvhd (version 0, 100 bytes total payload = 4 flags + 96)
        byte[] mvhdPayload = new byte[100];
        BinaryPrimitives.WriteUInt32BigEndian(mvhdPayload.AsSpan(12, 4), 1000); // timescale = 1000
        BinaryPrimitives.WriteUInt32BigEndian(mvhdPayload.AsSpan(16, 4), 5000); // duration = 5s
        byte[] mvhd = Atom("mvhd", mvhdPayload);

        byte[] ilst = Atom("ilst", [
            .. IlstTextItem("©nam", title),
            .. IlstTextItem("©ART", artist),
            .. IlstTextItem("©alb", album)
        ]);
        byte[] hdlr = Atom("hdlr", [0, 0, 0, 0, 0, 0, 0, 0, (byte)'m', (byte)'d', (byte)'i', (byte)'r', (byte)'a', (byte)'p', (byte)'p', (byte)'l', 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        byte[] metaPayload = [0, 0, 0, 0, .. hdlr, .. ilst];
        byte[] meta = Atom("meta", metaPayload);
        byte[] udta = Atom("udta", meta);
        byte[] moov = Atom("moov", [.. mvhd, .. udta]);

        return [.. ftyp, .. mdat, .. moov];
    }

    private static byte[] IlstTextItem(string fourCc, string value)
    {
        byte[] utf8 = Encoding.UTF8.GetBytes(value);
        byte[] dataPayload = [0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, .. utf8];
        byte[] dataAtom = Atom("data", dataPayload);
        // Apple FourCC starts with Latin-1 0xA9 for ©
        byte[] tagBytes = Encoding.Latin1.GetBytes(fourCc);
        byte[] box = new byte[8 + dataAtom.Length];
        BinaryPrimitives.WriteInt32BigEndian(box.AsSpan(0, 4), box.Length);
        tagBytes.CopyTo(box, 4);
        dataAtom.CopyTo(box, 8);
        return box;
    }

    private static byte[] Atom(string fourCc, byte[] payload)
    {
        byte[] box = new byte[8 + payload.Length];
        BinaryPrimitives.WriteInt32BigEndian(box.AsSpan(0, 4), box.Length);
        Encoding.ASCII.GetBytes(fourCc, box.AsSpan(4, 4));
        payload.CopyTo(box, 8);
        return box;
    }

    private static void WriteUInt24BigEndian(Stream s, uint val)
    {
        s.WriteByte((byte)((val >> 16) & 0xFF));
        s.WriteByte((byte)((val >> 8) & 0xFF));
        s.WriteByte((byte)(val & 0xFF));
    }

    private static void WriteUInt32LittleEndian(Stream s, uint val)
    {
        Span<byte> buf = stackalloc byte[4];
        BinaryPrimitives.WriteUInt32LittleEndian(buf, val);
        s.Write(buf);
    }

    private static byte[] MakeExtensionZipBytes(
        string id,
        string version,
        string[] capabilities,
        string[] hosts,
        string[] urlPatterns,
        string metadataMode,
        string script)
    {
        var manifest = new Dictionary<string, object?>
        {
            ["apiVersion"] = ExtensionManifest.CurrentApiVersion,
            ["id"] = id,
            ["name"] = id,
            ["version"] = version,
            ["entry"] = "index.js",
            ["capabilities"] = capabilities,
            ["permissions"] = new { hosts },
            ["urlPatterns"] = urlPatterns,
            ["metadataMode"] = metadataMode
        };

        using var ms = new MemoryStream();
        using (var zip = new ZipArchive(ms, ZipArchiveMode.Create, leaveOpen: true))
        {
            var mEntry = zip.CreateEntry("manifest.json");
            using (var w = new StreamWriter(mEntry.Open(), new UTF8Encoding(false)))
                w.Write(JsonSerializer.Serialize(manifest));

            var sEntry = zip.CreateEntry("index.js");
            using (var w = new StreamWriter(sEntry.Open(), new UTF8Encoding(false)))
                w.Write(script);
        }
        return ms.ToArray();
    }

    [Fact]
    public async Task LargeGoogleDriveOAuthImportSkipsSubfolderMetadataAndFlushesDeferredEnrichment()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();

        const int folderCount = 120;
        const int tracksPerFolder = 10;
        byte[] sampleFlac = CreateMinimalFlacWithTags("Probed Song", "Probed Artist", "Probed Album");

        int rootMetaCalls = 0;
        int subfolderMetaCalls = 0;

        var handler = new StubHttpHandler((req, ct) =>
        {
            string uri = req.RequestUri!.AbsoluteUri;

            // OAuth file metadata call: GET /drive/v3/files/{id}?fields=...
            if (uri.StartsWith("https://www.googleapis.com/drive/v3/files/bigRoot?", StringComparison.Ordinal))
            {
                Interlocked.Increment(ref rootMetaCalls);
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"bigRoot","name":"Big Library","mimeType":"application/vnd.google-apps.folder"}""", Encoding.UTF8, "application/json")
                });
            }
            if (uri.StartsWith("https://www.googleapis.com/drive/v3/files/sub_", StringComparison.Ordinal) &&
                !uri.Contains("alt=media", StringComparison.Ordinal))
            {
                Interlocked.Increment(ref subfolderMetaCalls);
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"sub_x","name":"Sub","mimeType":"application/vnd.google-apps.folder"}""", Encoding.UTF8, "application/json")
                });
            }

            // OAuth folder list call: GET /drive/v3/files?q=...
            if (uri.StartsWith("https://www.googleapis.com/drive/v3/files?q=", StringComparison.Ordinal))
            {
                if (uri.Contains("bigRoot", StringComparison.Ordinal))
                {
                    var items = Enumerable.Range(0, folderCount)
                        .Select(i => new { id = $"sub_{i:D3}", name = $"Album {i:D3}", mimeType = GoogleDriveClient.FolderMimeType });
                    string json = JsonSerializer.Serialize(new { files = items });
                    return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent(json, Encoding.UTF8, "application/json")
                    });
                }

                int subIdxStart = uri.IndexOf("sub_", StringComparison.Ordinal);
                if (subIdxStart >= 0)
                {
                    string subId = uri.Substring(subIdxStart, 7);
                    var items = Enumerable.Range(0, tracksPerFolder)
                        .Select(j => new
                        {
                            id = $"{subId}_t{j:D2}",
                            name = $"{j + 1:D2} - Track {j + 1}.flac",
                            mimeType = "audio/flac",
                            size = sampleFlac.Length.ToString()
                        });
                    string json = JsonSerializer.Serialize(new { files = items });
                    return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent(json, Encoding.UTF8, "application/json")
                    });
                }
            }

            // OAuth alt=media range probe (only probe first 2 tracks cleanly; 500 others to keep test fast)
            if (uri.Contains("alt=media", StringComparison.Ordinal))
            {
                if (uri.Contains("/sub_000_t00?", StringComparison.Ordinal) || uri.Contains("/sub_000_t01?", StringComparison.Ordinal))
                {
                    var range = req.Headers.Range?.Ranges.FirstOrDefault();
                    long from = range?.From ?? 0;
                    long to = Math.Min(sampleFlac.Length - 1, range?.To ?? (sampleFlac.Length - 1));
                    int len = (int)(to - from + 1);
                    byte[] slice = new byte[len];
                    Array.Copy(sampleFlac, from, slice, 0, len);
                    var resp = new HttpResponseMessage(HttpStatusCode.PartialContent)
                    {
                        Content = new ByteArrayContent(slice)
                    };
                    resp.Content.Headers.ContentType = new MediaTypeHeaderValue("audio/flac");
                    resp.Content.Headers.ContentRange = new ContentRangeHeaderValue(from, to, sampleFlac.Length);
                    return Task.FromResult(resp);
                }
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        var gdrive = new GoogleDriveClient(handler, oauthTokenProvider: (_, _) => Task.FromResult<string?>("test-oauth-token"));
        var artwork = new ArtworkCache(Path.Combine(stateDir, "Artwork"));
        var cloudCache = new CloudAudioCache(Path.Combine(stateDir, "CloudCache"));
        using var store = new LibraryStore(
            stateDir,
            musicDir,
            new TagLibMetadataReader(),
            artwork,
            cloudCache: cloudCache,
            googleDriveClient: gdrive,
            probeHandler: handler);

        // Disable automatic prober during crawl timing test, then probe targeted tracks explicitly.
        store.SetCloudMetadataProbeEnabled(false);

        var sw = System.Diagnostics.Stopwatch.StartNew();
        var root = await store.AddCloudRootAsync("https://drive.google.com/drive/folders/bigRoot");
        await store.WaitForCloudSyncAsync(root.Id).WaitAsync(TimeSpan.FromSeconds(10));
        sw.Stop();

        Assert.Equal(folderCount * tracksPerFolder, store.Tracks.Count);
        Assert.Equal(1, rootMetaCalls);
        Assert.Equal(0, subfolderMetaCalls);
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(5), $"Large Drive sync took too long: {sw.Elapsed}");

        var subfolderCounts = store.GetDirectSubfolderCounts(root.Id, string.Empty);
        Assert.Equal(folderCount, subfolderCounts.Count);
        Assert.All(subfolderCounts.Values, c => Assert.Equal(tracksPerFolder, c));

        // Now verify deferred prober enrichment flushes to Tracks, Albums, Artists, and library.json on idle.
        store.SetCloudMetadataProbeEnabled(true);
        var probeTargets = store.Tracks.Where(t => t.RemoteTrackId is "sub_000_t00" or "sub_000_t01").ToList();
        Assert.Equal(2, probeTargets.Count);
        store.MetadataProber.Enqueue(probeTargets);
        await store.MetadataProber.WaitForIdleAsync().WaitAsync(TimeSpan.FromSeconds(10));

        var enriched0 = store.Tracks.Single(t => t.RemoteTrackId == "sub_000_t00");
        Assert.Equal("Probed Song", enriched0.Title);
        Assert.Equal("Probed Artist", enriched0.Artist);
        Assert.Contains(store.Albums, a => a.Title == "Probed Album");
        Assert.Contains("Probed Artist", store.Artists);

        // Reload from disk to verify deferred save flushed before WaitForIdleAsync resolved.
        using var reloaded = new LibraryStore(
            stateDir,
            musicDir,
            new TagLibMetadataReader(),
            artwork,
            cloudCache: cloudCache,
            googleDriveClient: gdrive,
            probeHandler: handler);
        var persisted0 = reloaded.Tracks.Single(t => t.RemoteTrackId == "sub_000_t00");
        Assert.Equal("Probed Song", persisted0.Title);
        Assert.Equal("Probed Artist", persisted0.Artist);
    }
}
