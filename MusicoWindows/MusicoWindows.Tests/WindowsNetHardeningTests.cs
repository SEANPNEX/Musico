using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json.Nodes;
using MusicoWindows.Cloud;
using MusicoWindows.Core;
using MusicoWindows.Extensions;
using MusicoWindows.Models;

namespace MusicoWindows.Tests;

[Collection("WindowsNetStaticHooks")]
public sealed class WindowsNetHardeningTests : IDisposable
{
    public void Dispose()
    {
        ExtensionPackageLoader.DirectoryMoveOverride = null;
    }

    private static LoadedExtensionPackage CreateTestPackage(string id, string version, string marker)
    {
        var manifest = new ExtensionManifest
        {
            ApiVersion = ExtensionManifest.CurrentApiVersion,
            Id = id,
            Name = $"Test {id}",
            Version = version,
            Entry = "index.js",
            Capabilities = [ExtensionCapability.Playlist, ExtensionCapability.Stream, ExtensionCapability.Cookie],
            UrlPatterns = [@"^https://test\.example\.com/playlist/[a-z0-9]+$"],
            Permissions = new ExtensionPermissions { Hosts = ["test.example.com"] }
        };

        string script = $$"""
            // marker={{marker}}
            module.exports = {
              canHandle: function(input) {
                return { matched: true, normalizedUrl: input.extractedUrl, remoteId: "pl-1" };
              },
              fetchCollection: function() {
                return { remoteId: "pl-1", title: "{{marker}}", tracks: [] };
              },
              resolveStream: function() {
                return { url: "https://test.example.com/a.mp3", fileExtension: "mp3" };
              }
            };
            """;

        return new LoadedExtensionPackage(
            Manifest: manifest,
            EntryScriptSource: script,
            IconBytes: null,
            Format: ExtensionPackageFormat.Bundle);
    }

    // 1. ExtensionPackageLoader .bak rollback + concurrent install serialization

    [Fact]
    public void ExtensionPackageLoader_RollbackOnSwapFailure_RestoresPreviousFilesAndKvWithZeroLeftovers()
    {
        string parentDir = TestHelpers.MakeTempDir();
        string targetDir = Path.Combine(parentDir, "com.example.rollback");

        var pkgV1 = CreateTestPackage("com.example.rollback", "1.0.0", "v1-original");
        var pkgV2 = CreateTestPackage("com.example.rollback", "2.0.0", "v2-broken");

        ExtensionPackageLoader.InstallToDirectory(pkgV1, targetDir);
        string kvPath = Path.Combine(targetDir, "kv.json");
        const string kvPayload = """{"token":{"value":"keep-me","expiresAtMs":null}}""";
        File.WriteAllText(kvPath, kvPayload, Encoding.UTF8);

        int moveCalls = 0;
        string normalizedTarget = Path.GetFullPath(targetDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        ExtensionPackageLoader.DirectoryMoveOverride = (src, dst) =>
        {
            // Scope failure injection strictly to this test's temp directory so parallel xUnit tests are unaffected.
            if (src.StartsWith(normalizedTarget, StringComparison.OrdinalIgnoreCase))
            {
                moveCalls++;
                if (src.Contains(".staging.", StringComparison.Ordinal))
                {
                    throw new IOException("Simulated swap failure moving staging to target");
                }
            }
            Directory.Move(src, dst);
        };

        try
        {
            var ex = Assert.Throws<IOException>(() => ExtensionPackageLoader.InstallToDirectory(pkgV2, targetDir));
            Assert.Contains("Simulated swap failure", ex.Message);
            Assert.Equal(2, moveCalls);
        }
        finally
        {
            ExtensionPackageLoader.DirectoryMoveOverride = null;
        }

        // Prior v1 files and kv.json are completely restored
        Assert.True(Directory.Exists(targetDir));
        Assert.Contains("1.0.0", File.ReadAllText(Path.Combine(targetDir, "manifest.json"), Encoding.UTF8));
        Assert.Contains("v1-original", File.ReadAllText(Path.Combine(targetDir, "index.js"), Encoding.UTF8));
        Assert.True(File.Exists(kvPath));
        Assert.Equal(kvPayload, File.ReadAllText(kvPath, Encoding.UTF8));

        // Zero staging or backup leftovers
        string[] leftovers = Directory.GetDirectories(parentDir)
            .Select(Path.GetFileName)
            .Where(name => name is not null && (name.Contains(".staging.", StringComparison.Ordinal) || name.Contains(".bak.", StringComparison.Ordinal)))
            .ToArray()!;
        Assert.Empty(leftovers);
    }

    [Fact]
    public async Task ExtensionPackageLoader_ConcurrentInstallsToSameDirectory_SerializeCleanlyWithZeroLeftovers()
    {
        string parentDir = TestHelpers.MakeTempDir();
        string targetDir = Path.Combine(parentDir, "com.example.concurrent");

        var pkgV1 = CreateTestPackage("com.example.concurrent", "1.0.0", "marker-v1");
        var pkgV2 = CreateTestPackage("com.example.concurrent", "2.0.0", "marker-v2");

        ExtensionPackageLoader.InstallToDirectory(pkgV1, targetDir);
        string kvPath = Path.Combine(targetDir, "kv.json");
        const string kvPayload = """{"k":{"value":"survivor","expiresAtMs":null}}""";
        File.WriteAllText(kvPath, kvPayload, Encoding.UTF8);

        var tasks = Enumerable.Range(0, 8)
            .Select(i => Task.Run(() => ExtensionPackageLoader.InstallToDirectory(i % 2 == 0 ? pkgV1 : pkgV2, targetDir)))
            .ToArray();

        await Task.WhenAll(tasks);

        Assert.True(Directory.Exists(targetDir));
        string manifestJson = File.ReadAllText(Path.Combine(targetDir, "manifest.json"), Encoding.UTF8);
        string scriptText = File.ReadAllText(Path.Combine(targetDir, "index.js"), Encoding.UTF8);

        bool isV1 = manifestJson.Contains("\"1.0.0\"", StringComparison.Ordinal);
        bool isV2 = manifestJson.Contains("\"2.0.0\"", StringComparison.Ordinal);
        Assert.True(isV1 ^ isV2);
        Assert.Contains(isV1 ? "marker-v1" : "marker-v2", scriptText);
        Assert.Equal(kvPayload, File.ReadAllText(kvPath, Encoding.UTF8));

        string[] leftovers = Directory.GetDirectories(parentDir)
            .Select(Path.GetFileName)
            .Where(name => name is not null && (name.Contains(".staging.", StringComparison.Ordinal) || name.Contains(".bak.", StringComparison.Ordinal)))
            .ToArray()!;
        Assert.Empty(leftovers);
    }

    // 2. ExtensionStore KV quota + debounced kv.json flush (DPAPI test in SecretProtector collection below)

    [Fact]
    public async Task ExtensionStore_KvQuota_Enforces256KeysAnd1MbLimitAndPrunesExpiredFirst()
    {
        string stateDir = TestHelpers.MakeTempDir();
        using var store = new ExtensionStore(stateDir);
        var extKeys = store.StageImportedPackage(CreateTestPackage("com.example.kvkeys", "1.0.0", "k"));
        var extBytes = store.StageImportedPackage(CreateTestPackage("com.example.kvbytes", "1.0.0", "b"));

        // Fill 255 permanent keys + 1 short-lived key = 256 keys
        for (int i = 0; i < ExtensionStore.MaxKvKeysPerExtension - 1; i++)
        {
            store.KvSet(extKeys.Id, $"key-{i}", "v");
        }
        store.KvSet(extKeys.Id, "ephemeral-key", "temp", ttlSeconds: 0.06);

        // Updating an existing key at 256 keys is allowed
        store.KvSet(extKeys.Id, "key-0", "updated");
        Assert.Equal("updated", store.KvGet(extKeys.Id, "key-0"));

        // Adding a 257th live key throws InvalidOperationException
        Assert.Throws<InvalidOperationException>(() => store.KvSet(extKeys.Id, "overflow-key", "nope"));

        // Wait for ephemeral-key to expire, then inserting a new key succeeds because expired entries are pruned first
        await Task.Delay(120);
        store.KvSet(extKeys.Id, "reclaimed-key", "ok");
        Assert.Equal("ok", store.KvGet(extKeys.Id, "reclaimed-key"));
        Assert.Null(store.KvGet(extKeys.Id, "ephemeral-key"));

        // Still capped at 256 live keys
        Assert.Throws<InvalidOperationException>(() => store.KvSet(extKeys.Id, "overflow-after-reclaim", "nope"));

        // Byte quota: 1 MB UTF-8 cap + expired pruning
        string payload700k = new string('a', 700 * 1024);
        string payload400k = new string('b', 400 * 1024);
        string payload250k = new string('c', 250 * 1024);

        store.KvSet(extBytes.Id, "big1", payload700k);
        Assert.Throws<InvalidOperationException>(() => store.KvSet(extBytes.Id, "big2", payload400k));
        Assert.Null(store.KvGet(extBytes.Id, "big2"));

        store.KvSet(extBytes.Id, "expiring-big", payload250k, ttlSeconds: 0.06);
        Assert.Throws<InvalidOperationException>(() => store.KvSet(extBytes.Id, "big3", payload250k));

        await Task.Delay(120);
        // Expired 250 KB entry is pruned before checking byte budget -> now succeeds
        store.KvSet(extBytes.Id, "big3", payload250k);
        Assert.Equal(payload250k, store.KvGet(extBytes.Id, "big3"));
    }

    [Fact]
    public void ExtensionStore_KvDebouncedPersistence_FlushesBeforeUpgradeAndOnDispose()
    {
        string stateDir = TestHelpers.MakeTempDir();
        var pkgV1 = CreateTestPackage("com.example.kvflush", "1.0.0", "v1");
        var pkgV2 = CreateTestPackage("com.example.kvflush", "2.0.0", "v2");

        using (var store = new ExtensionStore(stateDir))
        {
            var ext = store.StageImportedPackage(pkgV1);
            // Write KV value (debounced 300ms) and immediately upgrade before debounce fires
            store.KvSet(ext.Id, "pre_upgrade", "preserved-value");
            store.StageImportedPackage(pkgV2);

            // Upgrade must have flushed kv.json before InstallToDirectory copied it
            string kvPath = Path.Combine(ext.DirectoryPath, "kv.json");
            Assert.True(File.Exists(kvPath));
            Assert.Contains("preserved-value", File.ReadAllText(kvPath, Encoding.UTF8));

            // Write another KV value and rely on Dispose() to flush synchronously
            store.KvSet(ext.Id, "on_dispose", "flushed-on-dispose");
        }

        using var reloaded = new ExtensionStore(stateDir);
        Assert.Equal("preserved-value", reloaded.KvGet("com.example.kvflush", "pre_upgrade"));
        Assert.Equal("flushed-on-dispose", reloaded.KvGet("com.example.kvflush", "on_dispose"));
    }

    // 3. CloudStreamResolver 512-entry cap & expiry eviction

    [Fact]
    public async Task CloudStreamResolver_BoundedLruCache_CapsAt512AndPurgesExpiredEntries()
    {
        var stubProvider = new StubStreamProvider();
        var registry = new CloudProviderRegistry(new GoogleDriveClient());
        registry.SyncExtensionProviders([stubProvider]);

        try
        {
            Track MakeTrack(int index) => new(
                Id: $"track-{index}",
                RootId: Guid.Empty,
                RelativePath: $"t{index}.mp3",
                Title: $"Track {index}",
                Artist: "Artist",
                Album: "Album",
                AlbumArtist: "Artist",
                TrackNumber: index,
                DiscNumber: 1,
                DurationSeconds: 180,
                FileSize: 1000,
                ModifiedUtc: DateTimeOffset.UtcNow,
                HasEmbeddedLyrics: false,
                DateAddedUtc: DateTimeOffset.UtcNow,
                ArtworkKey: null,
                CloudSource: stubProvider.CloudSourceKey,
                RemoteTrackId: $"remote-{index}");

            for (int i = 0; i < 600; i++)
            {
                await CloudStreamResolver.ResolveAsync(registry, MakeTrack(i));
            }

            Assert.Equal(CloudStreamResolver.MaxCacheEntries, CloudStreamResolver.GetCacheCount(registry));
            Assert.Equal(600, stubProvider.ResolveCalls);

            // Recent entry (599) hits cache -> ResolveCalls stays 600
            await CloudStreamResolver.ResolveAsync(registry, MakeTrack(599));
            Assert.Equal(600, stubProvider.ResolveCalls);

            // Oldest entry (0) was evicted -> misses cache and calls provider again
            await CloudStreamResolver.ResolveAsync(registry, MakeTrack(0));
            Assert.Equal(601, stubProvider.ResolveCalls);
            Assert.Equal(CloudStreamResolver.MaxCacheEntries, CloudStreamResolver.GetCacheCount(registry));

            // Expiry eviction: entries whose (ExpiresAtUtc - 30s safety margin) expires get purged
            CloudStreamResolver.ClearCache(registry);
            Assert.Equal(0, CloudStreamResolver.GetCacheCount(registry));

            stubProvider.NextExpiresAtFactory = () => DateTimeOffset.UtcNow.AddSeconds(30.08);
            for (int i = 0; i < 5; i++)
            {
                await CloudStreamResolver.ResolveAsync(registry, MakeTrack(1000 + i));
            }
            Assert.Equal(5, CloudStreamResolver.GetCacheCount(registry));

            await Task.Delay(150);

            // Adding one non-expired entry purges all 5 expired entries
            stubProvider.NextExpiresAtFactory = () => DateTimeOffset.UtcNow.AddMinutes(10);
            await CloudStreamResolver.ResolveAsync(registry, MakeTrack(2000));
            Assert.Equal(1, CloudStreamResolver.GetCacheCount(registry));
        }
        finally
        {
            CloudStreamResolver.ClearCache(registry);
        }
    }

    // 4. CloudHttpHelper pooling key reuse + Timeout == Infinite + BytesBase64 gating

    [Fact]
    public async Task CloudHttpHelper_PoolingKeyReuse_InfiniteTimeout_AndBytesBase64Gating()
    {
        HttpClient pooled1;
        using (var lease1 = CloudHttpHelper.AcquireClient(proxyUrl: null, customHandler: null, allowAutoRedirect: true))
        using (var lease2 = CloudHttpHelper.AcquireClient(proxyUrl: "   ", customHandler: null, allowAutoRedirect: true))
        {
            pooled1 = lease1.Client;
            Assert.Same(lease1.Client, lease2.Client);
            Assert.Equal(Timeout.InfiniteTimeSpan, lease1.Client.Timeout);
        }

        // Disposing previous leases must NOT dispose the shared pooled client
        using (var lease3 = CloudHttpHelper.AcquireClient(proxyUrl: null, customHandler: null, allowAutoRedirect: true))
        {
            Assert.Same(pooled1, lease3.Client);
            Assert.Equal(Timeout.InfiniteTimeSpan, lease3.Client.Timeout);
        }

        // Equivalent proxy inputs normalize to the same pooled client
        using (var proxyA = CloudHttpHelper.AcquireClient("7890", null, allowAutoRedirect: true))
        using (var proxyB = CloudHttpHelper.AcquireClient("http://127.0.0.1:7890", null, allowAutoRedirect: true))
        using (var proxyDiff = CloudHttpHelper.AcquireClient("7891", null, allowAutoRedirect: true))
        using (var manualRedirect = CloudHttpHelper.AcquireClient(null, null, allowAutoRedirect: false))
        {
            Assert.Same(proxyA.Client, proxyB.Client);
            Assert.NotSame(proxyA.Client, pooled1);
            Assert.NotSame(proxyA.Client, proxyDiff.Client);
            Assert.NotSame(manualRedirect.Client, pooled1);
            Assert.Equal(Timeout.InfiniteTimeSpan, manualRedirect.Client.Timeout);
        }

        // Custom handler returns a dedicated client whose lease disposes only the wrapper HttpClient
        using var customHandler = new StubHttpHandler(_ => new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new ByteArrayContent(Encoding.UTF8.GetBytes("hello-bytes"))
        });

        HttpClient customClientRef;
        using (var customLease = CloudHttpHelper.AcquireClient(null, customHandler))
        {
            customClientRef = customLease.Client;
            Assert.NotSame(pooled1, customClientRef);
            Assert.Equal(Timeout.InfiniteTimeSpan, customClientRef.Timeout);
        }
        await Assert.ThrowsAsync<ObjectDisposedException>(() => customClientRef.GetAsync("https://example.com/after-dispose"));

        // Timeout CTS cancels after specified duration
        using (var timeoutCts = CloudHttpHelper.CreateTimeoutCts(CancellationToken.None, TimeSpan.FromMilliseconds(40)))
        {
            Assert.False(timeoutCts.IsCancellationRequested);
            await Task.Delay(120);
            Assert.True(timeoutCts.IsCancellationRequested);
        }

        // BytesBase64 is strictly gated on request.ReturnBytes even for small payloads
        var noBytesResp = await CloudHttpHelper.SendExtensionRequestAsync(
            new ExtensionHttpRequest { Url = "https://api.example.com/small", ReturnBytes = false },
            ["api.example.com"],
            customHandler: customHandler);
        Assert.Equal("hello-bytes", noBytesResp.Text);
        Assert.Null(noBytesResp.BytesBase64);

        var withBytesResp = await CloudHttpHelper.SendExtensionRequestAsync(
            new ExtensionHttpRequest { Url = "https://api.example.com/small", ReturnBytes = true },
            ["api.example.com"],
            customHandler: customHandler);
        Assert.Equal("hello-bytes", withBytesResp.Text);
        Assert.Equal(Convert.ToBase64String(Encoding.UTF8.GetBytes("hello-bytes")), withBytesResp.BytesBase64);
    }

    // 5. GoogleDriveClient rangeProbe ResponseHeadersRead + DpapiGoogleDriveOAuthStorage atomic save
    //    + JintExtensionRuntime prepared-script cache + JsExtensionCloudProvider.TryExtractRemoteId non-blocking

    [Fact]
    public async Task GoogleDriveClient_RangeProbe_UsesResponseHeadersReadWithoutBufferingBody()
    {
        bool bodyReadAttempted = false;
        using var handler = new StubHttpHandler(req =>
        {
            Assert.NotNull(req.Headers.Range);
            var resp = new HttpResponseMessage(HttpStatusCode.PartialContent)
            {
                Content = new ThrowOnReadHttpContent(() => bodyReadAttempted = true)
            };
            resp.Content.Headers.ContentType = new MediaTypeHeaderValue("audio/flac");
            resp.Content.Headers.ContentRange = new ContentRangeHeaderValue(0, 0, 12_345_678);
            resp.Content.Headers.ContentDisposition = new ContentDispositionHeaderValue("attachment")
            {
                FileName = "track01.flac"
            };
            return resp;
        });

        var client = new GoogleDriveClient(
            handler,
            oauthTokenProvider: (_, _) => Task.FromResult<string?>("ya29.test-token"));

        var stream = await client.ResolveAudioStreamAsync("file12345");
        Assert.False(bodyReadAttempted);
        Assert.Equal(".flac", stream.Extension);
        Assert.Equal(12_345_678L, stream.ContentLength);
        Assert.Equal("Bearer ya29.test-token", stream.Headers!["Authorization"]);
    }

    [Fact]
    public void DpapiGoogleDriveOAuthStorage_SaveRecord_WritesAtomicallyWithNoTempLeftovers()
    {
        string stateDir = TestHelpers.MakeTempDir();
        var storage = new DpapiGoogleDriveOAuthStorage(stateDir);

        var first = new GoogleDriveOAuthRecord
        {
            ClientId = "cid-1",
            ClientSecret = "secret-1",
            AccessToken = "access-1",
            RefreshToken = "refresh-1",
            ExpiresAtEpochMs = 1_700_000_000_000,
            AccountEmail = "first@example.com"
        };
        storage.SaveRecord(first);
        Assert.Equal(first, storage.LoadRecord());

        var updated = first with
        {
            AccessToken = "access-2",
            AccountEmail = "second@example.com"
        };
        storage.SaveRecord(updated);
        Assert.Equal(updated, storage.LoadRecord());

        string[] tmpFiles = Directory.GetFiles(stateDir, "*.tmp");
        Assert.Empty(tmpFiles);
        Assert.True(File.Exists(Path.Combine(stateDir, "gdrive-oauth.dat")));
    }

    [Fact]
    public async Task JintExtensionRuntime_PreparedScriptCache_ReusesEntriesAndCapsAt64()
    {
        var manifest = CreateTestPackage("com.example.jintcache", "1.0.0", "base").Manifest;
        var runtime = new JintExtensionRuntime();
        string uniqueSalt = Guid.NewGuid().ToString("N");
        string baseScript = $$"""
            // salt={{uniqueSalt}}
            module.exports = {
              canHandle: function(input) {
                return { matched: true, normalizedUrl: input.extractedUrl, remoteId: "base-1" };
              }
            };
            """;

        long missesBeforeFirst = JintExtensionRuntime.PreparedScriptCacheMisses;
        var r1 = await runtime.CanHandleAsync(
            manifest,
            baseScript,
            new ExtCanHandleInput { RawText = "https://test.example.com/playlist/1", ExtractedUrl = "https://test.example.com/playlist/1" });
        long missesAfterFirst = JintExtensionRuntime.PreparedScriptCacheMisses;
        long hitsBeforeSecond = JintExtensionRuntime.PreparedScriptCacheHits;

        var r2 = await runtime.CanHandleAsync(
            manifest,
            baseScript,
            new ExtCanHandleInput { RawText = "https://test.example.com/playlist/2", ExtractedUrl = "https://test.example.com/playlist/2" });
        long hitsAfterSecond = JintExtensionRuntime.PreparedScriptCacheHits;

        Assert.True(r1.Matched);
        Assert.True(r2.Matched);
        Assert.True(missesAfterFirst >= missesBeforeFirst + 1);
        Assert.True(hitsAfterSecond >= hitsBeforeSecond + 1);

        // Evaluate 70 unique scripts -> bounded LRU caps cache size at 64
        for (int i = 0; i < 70; i++)
        {
            string uniqueScript = $$"""
                // unique-{{uniqueSalt}}-{{i}}
                module.exports = {
                  canHandle: function(input) {
                    return { matched: true, normalizedUrl: input.extractedUrl, remoteId: "id-{{i}}" };
                  }
                };
                """;
            var res = await runtime.CanHandleAsync(
                manifest,
                uniqueScript,
                new ExtCanHandleInput { RawText = "https://test.example.com/playlist/1", ExtractedUrl = "https://test.example.com/playlist/1" });
            Assert.Equal($"id-{i}", res.RemoteId);
        }

        Assert.Equal(JintExtensionRuntime.MaxPreparedScriptCacheEntries, JintExtensionRuntime.PreparedScriptCacheCount);
    }

    [Fact]
    public void JsExtensionCloudProvider_TryExtractRemoteId_ReturnsNullWithoutBlockingOrInvokingJs()
    {
        string stateDir = TestHelpers.MakeTempDir();
        using var store = new ExtensionStore(stateDir);

        var manifest = new ExtensionManifest
        {
            ApiVersion = ExtensionManifest.CurrentApiVersion,
            Id = "com.example.nonblocking",
            Name = "NonBlocking",
            Version = "1.0.0",
            Entry = "index.js",
            Capabilities = [ExtensionCapability.Playlist],
            UrlPatterns = [@"^https://test\.example\.com/playlist/[a-z0-9]+$"],
            Permissions = new ExtensionPermissions { Hosts = ["test.example.com"] }
        };

        // If TryExtractRemoteId invoked JS, this hook would spin/throw
        const string hostileCanHandleScript = """
            module.exports = {
              canHandle: function() {
                while (true) {}
              },
              fetchCollection: function() {
                return { remoteId: "1", title: "t", tracks: [] };
              }
            };
            """;

        var pkg = new LoadedExtensionPackage(manifest, hostileCanHandleScript, null, ExtensionPackageFormat.Bundle);
        var installed = store.StageImportedPackage(pkg);
        store.ApproveAndEnable(installed.Id);
        var provider = new JsExtensionCloudProvider(installed, store);

        var sw = System.Diagnostics.Stopwatch.StartNew();
        string? remoteId = provider.TryExtractRemoteId("https://test.example.com/playlist/abc123");
        sw.Stop();

        Assert.Null(remoteId);
        Assert.True(sw.Elapsed < TimeSpan.FromMilliseconds(200), $"TryExtractRemoteId took {sw.ElapsedMilliseconds}ms");
    }

    private sealed class StubStreamProvider : ICloudSourceProvider
    {
        private int _calls;
        public int ResolveCalls => Volatile.Read(ref _calls);
        public Func<DateTimeOffset?>? NextExpiresAtFactory { get; set; }

        public string ProviderId => "ext.com.example.stub";
        public string DisplayName => "Stub";
        public string BadgeLabel => "STUB";
        public RootKind RootKind => RootKind.CloudExtension;
        public string CloudSourceKey => "ext.com.example.stub";
        public bool SupportsCookies => false;
        public bool SupportsProxy => false;
        public bool SupportsCollectionImport => false;
        public bool UsesFlatCloudListing => true;
        public bool SupportsProgressiveTree => false;
        public CloudMetadataMode MetadataMode => CloudMetadataMode.ApiProvided;
        public bool IsAvailable => true;
        public IReadOnlyList<ExtensionQualityOption> AvailableQualities => Array.Empty<ExtensionQualityOption>();
        public string? DefaultStreamQualityId => null;
        public string? DefaultDownloadQualityId => null;

        public bool MatchesUrlPattern(string? candidate) => false;

        public Task<CloudCanHandleResult> TryMatchAsync(string rawInput, string extractedUrl, CancellationToken ct = default) =>
            Task.FromResult(new CloudCanHandleResult(false));

        public string? TryExtractRemoteId(string url) => null;

        public Task<CloudPlaylistResult> FetchPlaylistAsync(string sourceUrl, string? cookie, string? proxyUrl, CancellationToken ct = default) =>
            throw new NotSupportedException();

        public Task<CloudTreeSession?> StartProgressiveFetchAsync(string sourceUrl, string? cookie, string? proxyUrl, CancellationToken ct = default) =>
            Task.FromResult<CloudTreeSession?>(null);

        public Task<CloudAudioStream> ResolveAudioStreamAsync(
            string remoteTrackId,
            string? relativePath,
            string? cookie,
            string? proxyUrl,
            bool forceRefresh = false,
            CancellationToken ct = default,
            string? quality = null,
            CloudStreamPurpose purpose = CloudStreamPurpose.Stream)
        {
            int count = Interlocked.Increment(ref _calls);
            return Task.FromResult(new CloudAudioStream(
                Url: $"https://cdn.example.com/{remoteTrackId}/{count}.mp3",
                Extension: "mp3",
                ExpiresAtUtc: NextExpiresAtFactory?.Invoke()));
        }

        public void ConfigureArtworkRequest(HttpRequestMessage request) { }
    }

    private sealed class StubHttpHandler(Func<HttpRequestMessage, HttpResponseMessage> responder) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(responder(request));
    }

    private sealed class ThrowOnReadHttpContent(Action onReadAttempted) : HttpContent
    {
        protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context)
        {
            onReadAttempted();
            throw new InvalidOperationException("Body stream should not be buffered when ResponseHeadersRead is used.");
        }

        protected override Task<Stream> CreateContentReadStreamAsync()
        {
            onReadAttempted();
            throw new InvalidOperationException("Body stream should not be opened when ResponseHeadersRead is used.");
        }

        protected override bool TryComputeLength(out long length)
        {
            length = 1;
            return true;
        }
    }
}

[Collection("SecretProtector")]
public sealed class ExtensionStoreSecretProtectorTests : IDisposable
{
    public void Dispose()
    {
        SecretProtector.ProtectOverride = null;
        SecretProtector.UnprotectOverride = null;
    }

    private static byte[] XorTransform(byte[] input)
    {
        byte[] output = new byte[input.Length];
        for (int i = 0; i < input.Length; i++)
        {
            output[i] = (byte)(input[i] ^ 0x5A);
        }
        return output;
    }

    [Fact]
    public void ExtensionStore_StateJson_DpapiProtectsCookieAndAuthTokenAndSupportsLegacyPlaintext()
    {
        SecretProtector.ProtectOverride = XorTransform;
        SecretProtector.UnprotectOverride = XorTransform;

        string stateDir = TestHelpers.MakeTempDir();
        var manifest = new ExtensionManifest
        {
            ApiVersion = ExtensionManifest.CurrentApiVersion,
            Id = "com.example.dpapiext",
            Name = "DPAPI Ext",
            Version = "1.0.0",
            Entry = "index.js",
            Capabilities = [ExtensionCapability.Playlist, ExtensionCapability.Cookie],
            UrlPatterns = [@"^https://secure\.example\.com/p/\d+$"],
            Permissions = new ExtensionPermissions { Hosts = ["secure.example.com"] }
        };
        const string script = """
            module.exports = {
              canHandle: function(i) { return { matched: true, normalizedUrl: i.extractedUrl, remoteId: "1" }; },
              fetchCollection: function() { return { remoteId: "1", title: "T", tracks: [] }; }
            };
            """;
        var pkg = new LoadedExtensionPackage(manifest, script, null, ExtensionPackageFormat.Bundle);

        const string rawCookie = "SESSDATA=super-secret-ext-cookie";
        const string rawToken = "ghp_super_secret_token_999";

        using (var store = new ExtensionStore(stateDir))
        {
            var ext = store.StageImportedPackage(
                pkg,
                sourceLocation: "https://secure.example.com/ext.musico.js",
                sourceUrl: "https://secure.example.com/ext.musico.js",
                sourceAuthToken: rawToken,
                sourceAuthHost: "secure.example.com");
            store.SetCookie(ext.Id, rawCookie, "Alice");

            // In-memory values stay decrypted
            Assert.Equal(rawCookie, store.GetCookie(ext.Id));
            Assert.Equal(rawToken, store.GetById(ext.Id)!.State.SourceAuthToken);
        }

        // On disk, Cookie and SourceAuthToken must be DPAPI-wrapped and never plaintext
        string statePath = Path.Combine(stateDir, "Extensions", "state.json");
        string rawJson = File.ReadAllText(statePath, Encoding.UTF8);
        Assert.DoesNotContain(rawCookie, rawJson, StringComparison.Ordinal);
        Assert.DoesNotContain(rawToken, rawJson, StringComparison.Ordinal);
        Assert.Contains(SecretProtector.Prefix, rawJson, StringComparison.Ordinal);

        // Reloading unprotects both secrets cleanly
        using (var reloaded = new ExtensionStore(stateDir))
        {
            Assert.Equal(rawCookie, reloaded.GetCookie("com.example.dpapiext"));
            Assert.Equal(rawToken, reloaded.GetById("com.example.dpapiext")!.State.SourceAuthToken);
        }

        // Legacy plaintext state.json remains backward-compatible on load
        var legacyDoc = JsonNode.Parse(rawJson)!.AsObject();
        var legacyExt = legacyDoc["extensions"]![0]!.AsObject();
        legacyExt["cookie"] = "LEGACY_COOKIE=plain-123";
        legacyExt["sourceAuthToken"] = "legacy_plain_token";
        File.WriteAllText(statePath, legacyDoc.ToJsonString());

        using (var legacyLoaded = new ExtensionStore(stateDir))
        {
            Assert.Equal("LEGACY_COOKIE=plain-123", legacyLoaded.GetCookie("com.example.dpapiext"));
            Assert.Equal("legacy_plain_token", legacyLoaded.GetById("com.example.dpapiext")!.State.SourceAuthToken);
        }

        // Corrupted dpapi: blob fails closed to null
        legacyExt["cookie"] = "dpapi:!!!not-valid-base64!!!";
        legacyExt["sourceAuthToken"] = "dpapi:!!!not-valid-base64!!!";
        File.WriteAllText(statePath, legacyDoc.ToJsonString());

        using (var corruptLoaded = new ExtensionStore(stateDir))
        {
            Assert.Null(corruptLoaded.GetCookie("com.example.dpapiext"));
            Assert.Null(corruptLoaded.GetById("com.example.dpapiext")!.State.SourceAuthToken);
        }
    }
}
