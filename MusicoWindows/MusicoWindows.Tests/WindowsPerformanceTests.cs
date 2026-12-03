using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using MusicoWindows.Cloud;
using MusicoWindows.Core;
using MusicoWindows.Models;
using MusicoWindows.Stores;
using Xunit;

namespace MusicoWindows.Tests;

public class WindowsPerformanceTests
{
    private sealed class StubHttpHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> _handler;

        public StubHttpHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        {
            _handler = handler;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            _handler(request, cancellationToken);
    }

    private sealed class StubMetadataReader : IMetadataReader
    {
        private readonly Dictionary<string, TrackMetadata> _byFileName;

        public StubMetadataReader(Dictionary<string, TrackMetadata> byFileName)
        {
            _byFileName = byFileName;
        }

        public Task<TrackMetadata> ReadAsync(string filePath, CancellationToken ct = default)
        {
            string name = Path.GetFileName(filePath);
            if (_byFileName.TryGetValue(name, out var meta))
            {
                return Task.FromResult(meta);
            }
            return Task.FromResult(new TrackMetadata(Title: Path.GetFileNameWithoutExtension(name), DurationSeconds: 180));
        }
    }

    [Fact]
    public void AlbumGridHelperComputesColumnsAndChunksRowsAccurately()
    {
        Assert.Equal(1, AlbumGridHelper.ComputeColumns(0));
        Assert.Equal(1, AlbumGridHelper.ComputeColumns(-50));
        Assert.Equal(1, AlbumGridHelper.ComputeColumns(double.NaN));
        Assert.Equal(1, AlbumGridHelper.ComputeColumns(172));
        Assert.Equal(2, AlbumGridHelper.ComputeColumns(358));
        Assert.Equal(4, AlbumGridHelper.ComputeColumns(760));

        Assert.Empty(AlbumGridHelper.BuildRows(Array.Empty<int>(), 3));

        var exact = AlbumGridHelper.BuildRows([1, 2, 3, 4, 5, 6], 3);
        Assert.Equal(2, exact.Count);
        Assert.Equal([1, 2, 3], exact[0]);
        Assert.Equal([4, 5, 6], exact[1]);

        var remainder = AlbumGridHelper.BuildRows([1, 2, 3, 4, 5], 2);
        Assert.Equal(3, remainder.Count);
        Assert.Equal([1, 2], remainder[0]);
        Assert.Equal([3, 4], remainder[1]);
        Assert.Equal([5], remainder[2]);
    }

    [Fact]
    public async Task LibraryStoreIndexesStayConsistentAcrossScanUpdateAndRemove()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();
        string extraDir = TestHelpers.MakeTempDir();

        File.WriteAllBytes(Path.Combine(musicDir, "a1.mp3"), [1, 2, 3]);
        File.WriteAllBytes(Path.Combine(musicDir, "a2.mp3"), [4, 5, 6]);
        File.WriteAllBytes(Path.Combine(extraDir, "b1.mp3"), [7, 8, 9]);

        var reader = new StubMetadataReader(new Dictionary<string, TrackMetadata>(StringComparer.OrdinalIgnoreCase)
        {
            ["a1.mp3"] = new(Title: "Track A1", Artist: "Artist Alpha", AlbumArtist: "Various Artists", Album: "Comp Vol 1", DurationSeconds: 120),
            ["a2.mp3"] = new(Title: "Track A2", Artist: "Artist Beta", AlbumArtist: "Various Artists", Album: "Comp Vol 1", DurationSeconds: 150),
            ["b1.mp3"] = new(Title: "Track B1", Artist: "Artist Gamma", AlbumArtist: "Artist Gamma", Album: "Gamma LP", DurationSeconds: 200),
        });

        using var store = new LibraryStore(stateDir, musicDir, reader, new ArtworkCache(Path.Combine(stateDir, "Artwork")));
        await store.RescanAsync();
        await store.AddRootAsync(extraDir);
        var extraRoot = store.Roots.Single(r => r.Id != LibraryRoot.AppFolderId);

        Assert.NotNull(store.GetRoot(LibraryRoot.AppFolderId));
        Assert.NotNull(store.GetRoot(extraRoot.Id));
        Assert.Null(store.GetRoot(Guid.NewGuid()));

        Assert.Single(store.GetTracksByArtist("Artist Alpha"));
        Assert.Single(store.GetTracksByArtist("Artist Beta"));
        Assert.Single(store.GetTracksByArtist("Artist Gamma"));
        Assert.Empty(store.GetTracksByArtist("Nonexistent Artist"));

        // Both Artist Alpha, Artist Beta, and album-artist Various Artists resolve the compilation album.
        Assert.Single(store.GetAlbumsByArtist("Artist Alpha"));
        Assert.Single(store.GetAlbumsByArtist("Artist Beta"));
        Assert.Single(store.GetAlbumsByArtist("Various Artists"));
        Assert.Single(store.GetAlbumsByArtist("Artist Gamma"));

        // Updating track metadata refreshes O(1) artist indexes.
        var a1 = store.GetTracksByArtist("Artist Alpha")[0];
        await store.UpdateTrackMetadataAsync(a1.Id, "Track A1", "Artist Alpha Renamed", "Comp Vol 1", null);
        Assert.Empty(store.GetTracksByArtist("Artist Alpha"));
        Assert.Single(store.GetTracksByArtist("Artist Alpha Renamed"));

        // Removing a root updates _rootsById and artist/album indexes immediately.
        store.RemoveRoot(extraRoot.Id);
        Assert.Null(store.GetRoot(extraRoot.Id));
        Assert.Empty(store.GetTracksByArtist("Artist Gamma"));
        Assert.Empty(store.GetAlbumsByArtist("Artist Gamma"));
    }

    [Fact]
    public async Task LargeCloudRootUsesLazyMetadataProbingUntilFolderOpenedOrTrackPlayed()
    {
        string stateDir = TestHelpers.MakeTempDir();
        string musicDir = TestHelpers.MakeTempDir();
        string cacheDir = TestHelpers.MakeTempDir();

        byte[] flacSubA = CreateMinimalFlacWithTags("SubA Tagged", "SubA Artist", "SubA Album");
        byte[] flacSubB = CreateMinimalFlacWithTags("SubB Tagged", "SubB Artist", "SubB Album");

        var probedFileIds = new HashSet<string>(StringComparer.Ordinal);
        object probeLock = new();

        // Build > AutoProbeTrackThreshold tracks across SubA (45 tracks) and SubB (45 tracks), 0 at root.
        int perSubfolder = (LibraryStore.AutoProbeTrackThreshold / 2) + 5; // 45 each -> 90 total

        string BuildFolderIvd(string prefix, int count)
        {
            var sb = new StringBuilder("[");
            for (int i = 0; i < count; i++)
            {
                if (i > 0) sb.Append(',');
                string id = $"{prefix}_{i:D3}";
                sb.Append($"{{\"id\":\"{id}\",\"name\":\"{i + 1:D2} - {prefix} Song {i}.flac\",\"mimeType\":\"audio/flac\",\"size\":\"{flacSubA.Length}\"}}");
            }
            sb.Append(']');
            return sb.ToString();
        }

        string subAIvd = BuildFolderIvd("gdA", perSubfolder);
        string subBIvd = BuildFolderIvd("gdB", perSubfolder);

        var handler = new StubHttpHandler((req, _) =>
        {
            string uri = req.RequestUri!.AbsoluteUri;
            if (uri.Contains("/drive/folders/largeRoot", StringComparison.Ordinal))
            {
                string rows = """["subAId",["largeRoot"],"SubA","application/vnd.google-apps.folder"],["subBId",["largeRoot"],"SubB","application/vnd.google-apps.folder"]""";
                string html = $"<html><head><title>Large Drive - Google Drive</title></head><body><script>window['_DRIVE_ivd'] = '[[{rows}]]';</script></body></html>";
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(html, Encoding.UTF8, "text/html") });
            }
            if (uri.Contains("/drive/folders/subAId", StringComparison.Ordinal))
            {
                string html = $"<html><head><title>SubA - Google Drive</title></head><body><script>window['_DRIVE_ivd'] = '{subAIvd}';</script></body></html>";
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(html, Encoding.UTF8, "text/html") });
            }
            if (uri.Contains("/drive/folders/subBId", StringComparison.Ordinal))
            {
                string html = $"<html><head><title>SubB - Google Drive</title></head><body><script>window['_DRIVE_ivd'] = '{subBIvd}';</script></body></html>";
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(html, Encoding.UTF8, "text/html") });
            }
            if (uri.StartsWith("https://drive.usercontent.google.com/download", StringComparison.Ordinal))
            {
                int idStart = uri.IndexOf("id=", StringComparison.Ordinal);
                string fid = idStart >= 0 ? uri[(idStart + 3)..].Split('&')[0] : string.Empty;
                lock (probeLock) { probedFileIds.Add(fid); }
                byte[] payload = fid.StartsWith("gdB_", StringComparison.Ordinal) ? flacSubB : flacSubA;
                return Task.FromResult(ServeRange(req, payload));
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        var gdrive = new GoogleDriveClient(handler);
        var artwork = new ArtworkCache(Path.Combine(stateDir, "Artwork"));
        var cloudCache = new CloudAudioCache(cacheDir, handler: handler);
        using var store = new LibraryStore(
            stateDir,
            musicDir,
            new TagLibMetadataReader(),
            artwork,
            cloudCache: cloudCache,
            googleDriveClient: gdrive,
            probeHandler: handler);

        var root = await store.AddCloudRootAsync("https://drive.google.com/drive/folders/largeRoot");
        await store.WaitForCloudSyncAsync(root.Id);
        await store.MetadataProber.WaitForIdleAsync();

        Assert.Equal(perSubfolder * 2, store.Tracks.Count);
        lock (probeLock)
        {
            Assert.Empty(probedFileIds);
        }

        // Opening SubA lazily probes SubA's direct tracks without touching SubB.
        store.PrioritizeCloudFolder(root.Id, "SubA");
        await store.MetadataProber.WaitForIdleAsync();

        lock (probeLock)
        {
            Assert.Equal(perSubfolder, probedFileIds.Count(id => id.StartsWith("gdA_", StringComparison.Ordinal)));
            Assert.Equal(0, probedFileIds.Count(id => id.StartsWith("gdB_", StringComparison.Ordinal)));
        }

        // Playing a single track from unopened SubB probes only that track on demand.
        var targetSubBTrack = store.Tracks.First(t => t.RemoteTrackId == "gdB_000");
        store.ProbeCloudTrackOnDemand(targetSubBTrack);
        await store.MetadataProber.WaitForIdleAsync();

        var enrichedB = store.GetTrack(targetSubBTrack.Id)!;
        Assert.Equal("SubB Tagged", enrichedB.Title);
        Assert.Equal("SubB Artist", enrichedB.Artist);
        lock (probeLock)
        {
            Assert.Equal(1, probedFileIds.Count(id => id.StartsWith("gdB_", StringComparison.Ordinal)));
        }
    }

    private static HttpResponseMessage ServeRange(HttpRequestMessage req, byte[] fullBytes)
    {
        long start = 0;
        long end = fullBytes.Length - 1;
        if (req.Headers.Range is { } range && range.Ranges.FirstOrDefault() is { } first)
        {
            start = first.From ?? 0;
            end = Math.Min(first.To ?? (fullBytes.Length - 1), fullBytes.Length - 1);
        }
        int len = (int)Math.Max(0, end - start + 1);
        byte[] slice = new byte[len];
        Array.Copy(fullBytes, start, slice, 0, len);
        var resp = new HttpResponseMessage(HttpStatusCode.PartialContent)
        {
            Content = new ByteArrayContent(slice)
        };
        resp.Content.Headers.ContentType = new MediaTypeHeaderValue("audio/flac");
        resp.Content.Headers.ContentRange = new ContentRangeHeaderValue(start, start + len - 1, fullBytes.Length);
        return resp;
    }

    private static byte[] CreateMinimalFlacWithTags(string title, string artist, string album)
    {
        using var ms = new MemoryStream();
        ms.Write(Encoding.ASCII.GetBytes("fLaC"));

        // STREAMINFO metadata block (34 bytes, not last)
        ms.WriteByte(0x00);
        ms.Write([0x00, 0x00, 0x22]);
        byte[] streamInfo = new byte[34];
        streamInfo[0] = 0x10; streamInfo[1] = 0x00;
        streamInfo[2] = 0x10; streamInfo[3] = 0x00;
        // 44100 Hz, 2 channels, 16 bps, 44100 samples (1s)
        streamInfo[10] = 0x0A; streamInfo[11] = 0xC4; streamInfo[12] = 0x42;
        streamInfo[13] = 0xF0; streamInfo[14] = 0x00; streamInfo[15] = 0x00;
        streamInfo[16] = 0xAC; streamInfo[17] = 0x44;
        ms.Write(streamInfo);

        // VORBIS_COMMENT metadata block (type 4, last = 0x84)
        using var vc = new MemoryStream();
        void WriteLe32(int v)
        {
            vc.WriteByte((byte)(v & 0xFF));
            vc.WriteByte((byte)((v >> 8) & 0xFF));
            vc.WriteByte((byte)((v >> 16) & 0xFF));
            vc.WriteByte((byte)((v >> 24) & 0xFF));
        }
        byte[] vendor = Encoding.UTF8.GetBytes("MusicoTest");
        WriteLe32(vendor.Length);
        vc.Write(vendor);

        string[] comments = [$"TITLE={title}", $"ARTIST={artist}", $"ALBUM={album}"];
        WriteLe32(comments.Length);
        foreach (string c in comments)
        {
            byte[] cb = Encoding.UTF8.GetBytes(c);
            WriteLe32(cb.Length);
            vc.Write(cb);
        }

        byte[] vcBytes = vc.ToArray();
        ms.WriteByte(0x84);
        ms.WriteByte((byte)((vcBytes.Length >> 16) & 0xFF));
        ms.WriteByte((byte)((vcBytes.Length >> 8) & 0xFF));
        ms.WriteByte((byte)(vcBytes.Length & 0xFF));
        ms.Write(vcBytes);

        // Minimal padding frame bytes
        ms.Write(new byte[64]);
        return ms.ToArray();
    }
}
