using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using MusicoWindows.Cloud;
using MusicoWindows.Core;

namespace MusicoWindows.Extensions;

public sealed record PendingExtensionUpdate(
    string ExtensionId,
    string UpdateUrl,
    string InstalledVersion,
    string NewVersion,
    LoadedExtensionPackage Package,
    IReadOnlyList<ExtensionCapability> AddedCapabilities,
    IReadOnlyList<string> AddedHosts,
    ExtensionManifest PreviousManifest)
{
    public bool HasPermissionEscalation => AddedCapabilities.Count > 0 || AddedHosts.Count > 0;
}

public sealed class ExtensionStore : IExtensionHostServices, IDisposable
{
    public const int MaxLogEntriesPerExtension = 200;
    public const int MaxKvKeysPerExtension = 256;
    public const int MaxKvBytesPerExtension = 1024 * 1024;
    public static readonly TimeSpan AutoUpdateInterval = TimeSpan.FromHours(6);
    private static readonly TimeSpan DownloadTimeout = TimeSpan.FromSeconds(30);

    private sealed class ExtensionStateFile
    {
        public List<ExtensionStateRecord> Extensions { get; set; } = new();
        public bool? AutoUpdateEnabled { get; set; }
        public DateTimeOffset? LastUpdateCheckUtc { get; set; }
    }

    private readonly object _stateLock = new();
    private readonly object _logsLock = new();
    private readonly object _kvLock = new();
    private readonly SemaphoreSlim _updateLock = new(1, 1);

    private readonly HttpMessageHandler? _httpHandler;
    private readonly JintExtensionRuntime _runtime;
    private readonly List<InstalledExtension> _extensions = new();
    private readonly Dictionary<string, PendingExtensionUpdate> _pendingUpdates = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, List<ExtensionLogEntry>> _logs = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Dictionary<string, ExtensionKvEntry>> _kvCache = new(StringComparer.Ordinal);
    private readonly Dictionary<string, DebouncedPersistence<Dictionary<string, ExtensionKvEntry>>> _kvWriters = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> _probedAccountCookieById = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<string> _refreshingAccountIds = new(StringComparer.OrdinalIgnoreCase);
    private bool _autoUpdateEnabled = true;
    private DateTimeOffset? _lastUpdateCheckUtc;
    private CloudProviderRegistry? _registry;
    private bool _disposed;

    public ExtensionStore(
        string? stateDirectory = null,
        HttpMessageHandler? httpHandler = null,
        JintExtensionRuntime? runtime = null,
        string? appVersion = null)
    {
        string baseStateDir = string.IsNullOrWhiteSpace(stateDirectory)
            ? Persistence.AppDataDirectory
            : stateDirectory;
        ExtensionsDirectory = Path.Combine(baseStateDir, "Extensions");
        Directory.CreateDirectory(ExtensionsDirectory);

        _httpHandler = httpHandler;
        _runtime = runtime ?? new JintExtensionRuntime(httpHandler, appVersion);

        LoadFromDisk();
    }

    public string ExtensionsDirectory { get; }
    public JintExtensionRuntime Runtime => _runtime;
    private string StateFilePath => Path.Combine(ExtensionsDirectory, "state.json");

    public event Action? Changed;
    public event Action? UpdatesChanged;
    public event Action<string>? LogsChanged;

    public bool AutoUpdateEnabled
    {
        get
        {
            lock (_stateLock)
            {
                return _autoUpdateEnabled;
            }
        }
        set
        {
            bool changed;
            lock (_stateLock)
            {
                changed = _autoUpdateEnabled != value;
                if (changed)
                {
                    _autoUpdateEnabled = value;
                    SaveStateLocked();
                }
            }
            if (changed)
            {
                UpdatesChanged?.Invoke();
                Changed?.Invoke();
            }
        }
    }

    public DateTimeOffset? LastUpdateCheckUtc
    {
        get
        {
            lock (_stateLock)
            {
                return _lastUpdateCheckUtc;
            }
        }
    }

    public IReadOnlyList<PendingExtensionUpdate> PendingUpdates
    {
        get
        {
            lock (_stateLock)
            {
                return _pendingUpdates.Values.ToList();
            }
        }
    }

    public PendingExtensionUpdate? GetPendingUpdate(string? extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return null;
        string target = extensionId.Trim();
        lock (_stateLock)
        {
            return _pendingUpdates.TryGetValue(target, out var pending) ? pending : null;
        }
    }

    public static bool TryNormalizeHttpsUrl(string? rawUrl, out string? normalized)
    {
        normalized = null;
        if (string.IsNullOrWhiteSpace(rawUrl)) return false;
        if (!Uri.TryCreate(rawUrl.Trim(), UriKind.Absolute, out var uri) ||
            !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }
        normalized = uri.AbsoluteUri;
        return true;
    }

    public static string? ResolveUpdateUrl(InstalledExtension ext)
    {
        ArgumentNullException.ThrowIfNull(ext);
        if (TryNormalizeHttpsUrl(ext.Manifest.UpdateUrl, out string? manifestUrl))
        {
            return manifestUrl;
        }
        if (TryNormalizeHttpsUrl(ext.State.SourceUrl, out string? sourceUrl))
        {
            return sourceUrl;
        }
        if (TryNormalizeHttpsUrl(ext.State.SourceLocation, out string? sourceLoc))
        {
            return sourceLoc;
        }
        return null;
    }

    public IReadOnlyList<InstalledExtension> Extensions
    {
        get
        {
            lock (_stateLock)
            {
                return _extensions.ToList();
            }
        }
    }

    public InstalledExtension? GetById(string? extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return null;
        string target = extensionId.Trim();
        lock (_stateLock)
        {
            return _extensions.FirstOrDefault(e => string.Equals(e.Id, target, StringComparison.OrdinalIgnoreCase));
        }
    }

    public InstalledExtension? GetByProviderId(string? providerId)
    {
        if (string.IsNullOrWhiteSpace(providerId)) return null;
        string target = providerId.Trim();
        if (target.StartsWith("ext.", StringComparison.OrdinalIgnoreCase))
        {
            target = target[4..];
        }
        return GetById(target);
    }

    public void BindRegistry(CloudProviderRegistry registry)
    {
        ArgumentNullException.ThrowIfNull(registry);
        _registry = registry;
        _registry.ExtensionCookieResolver = GetCookie;
        SyncToRegistry();
    }

    public void SyncToRegistry()
    {
        var registry = _registry;
        if (registry is null) return;

        List<InstalledExtension> enabled;
        lock (_stateLock)
        {
            enabled = _extensions
                .Where(e => e.IsEnabled && (
                    e.Manifest.HasCapability(ExtensionCapability.Playlist) ||
                    e.Manifest.HasCapability(ExtensionCapability.Tree) ||
                    e.Manifest.HasCapability(ExtensionCapability.Stream)))
                .ToList();
        }

        var providers = enabled
            .Select(ext => (ICloudSourceProvider)new JsExtensionCloudProvider(ext, this, _runtime))
            .ToList();
        registry.SyncExtensionProviders(providers);
    }

    public IReadOnlyList<CloudSearchExtensionDescriptor> ActiveSearchExtensions => GetActiveSearchExtensions();

    public List<CloudSearchExtensionDescriptor> GetActiveSearchExtensions()
    {
        lock (_stateLock)
        {
            return _extensions
                .Where(e => e.IsEnabled && e.Manifest.HasCapability(ExtensionCapability.Search))
                .Select(e => new CloudSearchExtensionDescriptor(
                    ExtensionId: e.Id,
                    DisplayName: e.Manifest.EffectiveBadgeLabel,
                    SearchKinds: e.Manifest.EffectiveSearchKinds,
                    SupportsStream: e.Manifest.HasCapability(ExtensionCapability.Stream),
                    SupportsCookie: e.Manifest.SupportsCookieAuth,
                    SupportsCollectionImport:
                        e.Manifest.HasCapability(ExtensionCapability.Playlist) ||
                        e.Manifest.HasCapability(ExtensionCapability.Tree)))
                .ToList();
        }
    }

    public async Task<ExtSearchPage> SearchAsync(
        string extensionId,
        string query,
        ExtensionSearchKind? kind = null,
        string? cursor = null,
        int limit = 30,
        string? proxyUrl = null,
        CancellationToken ct = default)
    {
        InstalledExtension? ext;
        string? cookie;
        lock (_stateLock)
        {
            ext = _extensions.FirstOrDefault(e =>
                string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase) &&
                e.IsEnabled &&
                e.Manifest.HasCapability(ExtensionCapability.Search));
            cookie = ext is not null && ext.Manifest.SupportsCookieAuth
                ? ext.State.Cookie
                : null;
        }

        if (ext is null)
        {
            throw new CloudServiceException(
                CloudErrorCode.ExtensionUnavailable,
                $"Search extension '{extensionId}' is unavailable or disabled.");
        }

        string script = ReadScriptSource(ext);
        var req = new ExtSearchRequest
        {
            Query = (query ?? string.Empty).Trim(),
            Kind = kind?.ToWireString(),
            Cursor = string.IsNullOrWhiteSpace(cursor) ? null : cursor.Trim(),
            Limit = limit > 0 ? limit : 30,
            Cookie = string.IsNullOrWhiteSpace(cookie) ? null : cookie
        };

        return await _runtime.SearchAsync(
            ext.Manifest,
            script,
            req,
            proxyUrl: proxyUrl,
            host: this,
            ct: ct).ConfigureAwait(false);
    }

    public async Task<CloudPlaylistResult> FetchCollectionPreviewAsync(
        string extensionId,
        string collectionUrl,
        string? proxyUrl = null,
        CancellationToken ct = default)
    {
        InstalledExtension? ext;
        string? cookie;
        lock (_stateLock)
        {
            ext = _extensions.FirstOrDefault(e =>
                string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase) &&
                e.IsEnabled);
            cookie = ext is not null && ext.Manifest.SupportsCookieAuth
                ? ext.State.Cookie
                : null;
        }

        if (ext is null)
        {
            throw new CloudServiceException(
                CloudErrorCode.ExtensionUnavailable,
                $"Extension '{extensionId}' is unavailable or disabled.");
        }

        var provider = _registry?.GetById(CloudSources.Extension(ext.Id))
                       ?? new JsExtensionCloudProvider(ext, this, _runtime);
        return await provider.FetchPlaylistAsync(
            collectionUrl,
            string.IsNullOrWhiteSpace(cookie) ? null : cookie,
            proxyUrl,
            ct).ConfigureAwait(false);
    }

    public string? GetCookie(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return null;
        lock (_stateLock)
        {
            var ext = _extensions.FirstOrDefault(e => string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase));
            return string.IsNullOrWhiteSpace(ext?.State.Cookie) ? null : ext!.State.Cookie;
        }
    }

    public string? GetAccountName(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return null;
        lock (_stateLock)
        {
            var ext = _extensions.FirstOrDefault(e => string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase));
            return string.IsNullOrWhiteSpace(ext?.State.AccountName) ? null : ext!.State.AccountName!.Trim();
        }
    }

    public bool IsRefreshingAccount(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return false;
        lock (_stateLock)
        {
            return _refreshingAccountIds.Contains(extensionId.Trim());
        }
    }

    public void SetCookie(string extensionId, string? cookie, string? accountName = null)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return;
        string? normalized = string.IsNullOrWhiteSpace(cookie) ? null : cookie.Trim();
        string? normalizedAccountName = normalized is null || string.IsNullOrWhiteSpace(accountName)
            ? null
            : accountName.Trim();
        lock (_stateLock)
        {
            int idx = FindIndexLocked(extensionId);
            if (idx < 0) return;

            var ext = _extensions[idx];
            if (!ext.Manifest.SupportsCookieAuth) return;

            string? currentCookie = string.IsNullOrWhiteSpace(ext.State.Cookie) ? null : ext.State.Cookie.Trim();
            string? currentAccount = string.IsNullOrWhiteSpace(ext.State.AccountName) ? null : ext.State.AccountName.Trim();
            bool cookieChanged = !string.Equals(currentCookie, normalized, StringComparison.Ordinal);

            string? nextAccount = normalized is null
                ? null
                : (cookieChanged ? normalizedAccountName : (normalizedAccountName ?? currentAccount));
            bool accountChanged = !string.Equals(currentAccount, nextAccount, StringComparison.Ordinal);

            if (!cookieChanged && !accountChanged)
            {
                return;
            }

            ext.State.Cookie = normalized;
            ext.State.AccountName = nextAccount;
            if (normalized is null)
            {
                _probedAccountCookieById.Remove(ext.Id);
            }
            else if (nextAccount is not null)
            {
                _probedAccountCookieById[ext.Id] = normalized;
            }
            else
            {
                _probedAccountCookieById.Remove(ext.Id);
            }
            SaveStateLocked();
        }
        Changed?.Invoke();
    }

    private void ApplyAccountName(string extensionId, string expectedCookie, string? accountName)
    {
        string? normalizedAccount = string.IsNullOrWhiteSpace(accountName) ? null : accountName.Trim();
        bool changed = false;
        lock (_stateLock)
        {
            int idx = FindIndexLocked(extensionId);
            if (idx < 0) return;
            var ext = _extensions[idx];
            if (!ext.Manifest.SupportsCookieAuth) return;
            string? currentCookie = string.IsNullOrWhiteSpace(ext.State.Cookie) ? null : ext.State.Cookie.Trim();
            if (!string.Equals(currentCookie, expectedCookie, StringComparison.Ordinal)) return;

            string? currentAccount = string.IsNullOrWhiteSpace(ext.State.AccountName) ? null : ext.State.AccountName.Trim();
            if (string.Equals(currentAccount, normalizedAccount, StringComparison.Ordinal)) return;

            ext.State.AccountName = normalizedAccount;
            SaveStateLocked();
            changed = true;
        }
        if (changed)
        {
            Changed?.Invoke();
        }
    }

    public async Task<ExtAccountInfo?> RefreshAccountInfoAsync(
        string extensionId,
        bool force = false,
        string? proxyUrl = null,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return null;

        InstalledExtension? ext;
        string? cookie;
        string script;
        lock (_stateLock)
        {
            ext = _extensions.FirstOrDefault(e => string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase));
            if (ext is null || !ext.IsEnabled || !ext.Manifest.SupportsCookieAuth) return null;
            cookie = string.IsNullOrWhiteSpace(ext.State.Cookie) ? null : ext.State.Cookie.Trim();
            if (cookie is null) return null;

            bool hasAccount = !string.IsNullOrWhiteSpace(ext.State.AccountName);
            bool alreadyProbed = _probedAccountCookieById.TryGetValue(ext.Id, out string? probed) &&
                                 string.Equals(probed, cookie, StringComparison.Ordinal);
            if (!force && (hasAccount || alreadyProbed))
            {
                return null;
            }
            if (!_refreshingAccountIds.Add(ext.Id))
            {
                return null;
            }
            _probedAccountCookieById[ext.Id] = cookie;
        }

        Changed?.Invoke();
        try
        {
            script = ReadScriptSource(ext);
            ExtAccountInfo? info = await _runtime.GetAccountInfoAsync(
                ext.Manifest,
                script,
                cookie,
                proxyUrl: proxyUrl,
                host: this,
                ct: ct).ConfigureAwait(false);
            if (info is not null)
            {
                if (info.SignedIn && !string.IsNullOrWhiteSpace(info.AccountName))
                {
                    ApplyAccountName(ext.Id, cookie, info.AccountName);
                }
                else if (!info.SignedIn)
                {
                    ApplyAccountName(ext.Id, cookie, null);
                }
            }
            return info;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch
        {
            return null;
        }
        finally
        {
            lock (_stateLock)
            {
                _refreshingAccountIds.Remove(ext.Id);
            }
            Changed?.Invoke();
        }
    }

    public async Task RefreshMissingAccountInfosAsync(string? proxyUrl = null, CancellationToken ct = default)
    {
        List<string> candidateIds;
        lock (_stateLock)
        {
            candidateIds = _extensions
                .Where(e =>
                    e.IsEnabled &&
                    e.Manifest.SupportsCookieAuth &&
                    !string.IsNullOrWhiteSpace(e.State.Cookie) &&
                    string.IsNullOrWhiteSpace(e.State.AccountName))
                .Select(e => e.Id)
                .ToList();
        }
        foreach (string id in candidateIds)
        {
            ct.ThrowIfCancellationRequested();
            await RefreshAccountInfoAsync(id, force: false, proxyUrl: proxyUrl, ct: ct).ConfigureAwait(false);
        }
    }

    public string? GetStreamQualityId(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return null;
        lock (_stateLock)
        {
            var ext = _extensions.FirstOrDefault(e => string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase));
            if (ext is null) return null;
            return ext.Manifest.FindQuality(ext.State.StreamQualityId)?.Id.Trim();
        }
    }

    public void SetStreamQualityId(string extensionId, string? qualityId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return;
        lock (_stateLock)
        {
            int idx = FindIndexLocked(extensionId);
            if (idx < 0) return;
            var ext = _extensions[idx];
            string? normalized = ext.Manifest.FindQuality(qualityId)?.Id.Trim();
            if (string.Equals(ext.State.StreamQualityId, normalized, StringComparison.OrdinalIgnoreCase))
            {
                return;
            }
            ext.State.StreamQualityId = normalized;
            SaveStateLocked();
        }
        Changed?.Invoke();
    }

    public string? GetDownloadQualityId(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return null;
        lock (_stateLock)
        {
            var ext = _extensions.FirstOrDefault(e => string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase));
            if (ext is null) return null;
            return ext.Manifest.FindQuality(ext.State.DownloadQualityId)?.Id.Trim();
        }
    }

    public void SetDownloadQualityId(string extensionId, string? qualityId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return;
        lock (_stateLock)
        {
            int idx = FindIndexLocked(extensionId);
            if (idx < 0) return;
            var ext = _extensions[idx];
            string? normalized = ext.Manifest.FindQuality(qualityId)?.Id.Trim();
            if (string.Equals(ext.State.DownloadQualityId, normalized, StringComparison.OrdinalIgnoreCase))
            {
                return;
            }
            ext.State.DownloadQualityId = normalized;
            SaveStateLocked();
        }
        Changed?.Invoke();
    }

    public async Task<ExtQrLoginSession> StartQrLoginAsync(
        string extensionId,
        string? proxyUrl = null,
        CancellationToken ct = default)
    {
        InstalledExtension? ext;
        lock (_stateLock)
        {
            ext = _extensions.FirstOrDefault(e =>
                string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase) &&
                e.IsEnabled &&
                e.Manifest.SupportsQrLogin);
        }
        if (ext is null)
        {
            throw new CloudServiceException(
                CloudErrorCode.ExtensionUnavailable,
                $"QR login is unavailable or extension '{extensionId}' is disabled.");
        }

        string script = ReadScriptSource(ext);
        return await _runtime.StartQrLoginAsync(
            ext.Manifest,
            script,
            proxyUrl: proxyUrl,
            host: this,
            ct: ct).ConfigureAwait(false);
    }

    public async Task<ExtQrLoginPollResult> PollQrLoginAsync(
        string extensionId,
        string sessionId,
        string? proxyUrl = null,
        CancellationToken ct = default)
    {
        InstalledExtension? ext;
        lock (_stateLock)
        {
            ext = _extensions.FirstOrDefault(e =>
                string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase) &&
                e.IsEnabled &&
                e.Manifest.SupportsQrLogin);
        }
        if (ext is null)
        {
            throw new CloudServiceException(
                CloudErrorCode.ExtensionUnavailable,
                $"QR login is unavailable or extension '{extensionId}' is disabled.");
        }

        string script = ReadScriptSource(ext);
        ExtQrLoginPollResult result = await _runtime.PollQrLoginAsync(
            ext.Manifest,
            script,
            sessionId,
            proxyUrl: proxyUrl,
            host: this,
            ct: ct).ConfigureAwait(false);

        if (result.Status == ExtQrLoginStatus.Confirmed && !string.IsNullOrWhiteSpace(result.Cookie))
        {
            SetCookie(ext.Id, result.Cookie, result.AccountName);
            if (string.IsNullOrWhiteSpace(result.AccountName))
            {
                ExtAccountInfo? info = await RefreshAccountInfoAsync(
                    ext.Id,
                    force: true,
                    proxyUrl: proxyUrl,
                    ct: ct).ConfigureAwait(false);
                if (info?.SignedIn == true && !string.IsNullOrWhiteSpace(info.AccountName))
                {
                    result = result with { AccountName = info.AccountName };
                }
            }
        }

        return result;
    }

    public List<CloudLyricsExtensionDescriptor> GetActiveLyricsExtensions()
    {
        lock (_stateLock)
        {
            return _extensions
                .Where(e => e.IsEnabled && e.Manifest.HasCapability(ExtensionCapability.Lyrics))
                .Select(e => new CloudLyricsExtensionDescriptor(e.Id, e.Manifest.EffectiveBadgeLabel))
                .ToList();
        }
    }

    public async Task<List<CloudLyricsCandidate>> SearchLyricsAsync(
        string extensionId,
        CloudLyricsQuery query,
        string? proxyUrl = null,
        CancellationToken ct = default)
    {
        InstalledExtension? ext;
        string? cookie;
        lock (_stateLock)
        {
            ext = _extensions.FirstOrDefault(e =>
                string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase) &&
                e.IsEnabled &&
                e.Manifest.HasCapability(ExtensionCapability.Lyrics));
            cookie = ext is not null && ext.Manifest.SupportsCookieAuth && !string.IsNullOrWhiteSpace(ext.State.Cookie)
                ? ext.State.Cookie.Trim()
                : null;
        }
        if (ext is null)
        {
            throw CloudLyricsException.ProviderUnavailable(extensionId);
        }

        string script = File.ReadAllText(ext.EntryScriptPath, Encoding.UTF8);
        List<JintExtensionRuntime.ExtLyricsCandidateSpec> specs = await _runtime.SearchLyricsAsync(
            ext.Manifest,
            script,
            query,
            proxyUrl: proxyUrl,
            host: this,
            cookie: cookie,
            ct: ct).ConfigureAwait(false);

        var candidates = new List<CloudLyricsCandidate>(specs.Count);
        for (int i = 0; i < specs.Count; i++)
        {
            var s = specs[i];
            string title = (s.Title ?? string.Empty).Trim();
            string artist = (s.Artist ?? string.Empty).Trim();
            string? synced = string.IsNullOrWhiteSpace(s.SyncedLyrics) ? null : s.SyncedLyrics.Trim();
            string? plain = string.IsNullOrWhiteSpace(s.PlainLyrics) ? null : s.PlainLyrics.Trim();
            string? trans = string.IsNullOrWhiteSpace(s.TranslatedLyrics) ? null : s.TranslatedLyrics.Trim();
            bool isInst = s.Instrumental == true;
            string itemId = string.IsNullOrWhiteSpace(s.ExternalId) ? $"row-{i}" : s.ExternalId.Trim();

            var cand = new CloudLyricsCandidate(
                Id: $"ext.{ext.Id}:{itemId}",
                ProviderId: $"ext.{ext.Id}",
                SourceName: ext.Manifest.EffectiveBadgeLabel,
                Title: title.Length > 0 ? title : query.TrimmedTitle,
                Artist: artist.Length > 0 ? artist : query.TrimmedArtist,
                Album: string.IsNullOrWhiteSpace(s.Album) ? null : s.Album.Trim(),
                DurationSec: s.DurationSec,
                IsInstrumental: isInst,
                SyncedLyrics: synced,
                PlainLyrics: plain,
                TranslatedLyrics: trans);
            if (cand.HasUsableContent)
            {
                candidates.Add(cand);
            }
        }
        return candidates;
    }

    public async Task<InstalledExtension> ImportFromFileAsync(string filePath, CancellationToken ct = default)
    {
        LoadedExtensionPackage pkg = await Task.Run(() => ExtensionPackageLoader.LoadFromFile(filePath), ct)
            .ConfigureAwait(false);
        return StageImportedPackage(pkg, sourceLocation: filePath, sourceUrl: null);
    }

    public async Task<IReadOnlyList<InstalledExtension>> ImportPackagesFromFileAsync(string filePath, CancellationToken ct = default)
    {
        IReadOnlyList<LoadedExtensionPackage> packages = await Task.Run(() => ExtensionPackageLoader.LoadPackagesFromFile(filePath), ct)
            .ConfigureAwait(false);
        var installed = new List<InstalledExtension>(packages.Count);
        foreach (LoadedExtensionPackage pkg in packages)
        {
            installed.Add(StageImportedPackage(pkg, sourceLocation: filePath, sourceUrl: null));
        }
        return installed;
    }

    public async Task<IReadOnlyList<InstalledExtension>> ImportPackagesFromFilesAsync(
        IEnumerable<string> filePaths,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(filePaths);
        var byId = new Dictionary<string, InstalledExtension>(StringComparer.OrdinalIgnoreCase);
        var orderedIds = new List<string>();
        foreach (string path in filePaths)
        {
            if (string.IsNullOrWhiteSpace(path)) continue;
            IReadOnlyList<InstalledExtension> batch = await ImportPackagesFromFileAsync(path, ct).ConfigureAwait(false);
            foreach (InstalledExtension ext in batch)
            {
                if (!byId.ContainsKey(ext.Id))
                {
                    orderedIds.Add(ext.Id);
                }
                byId[ext.Id] = ext;
            }
        }
        return orderedIds.Select(id => byId[id]).ToList();
    }

    public static string? NormalizeAuthToken(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        string trimmed = raw.Trim();
        if (trimmed.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
        {
            trimmed = trimmed[7..].Trim();
        }
        return string.IsNullOrWhiteSpace(trimmed) ? null : trimmed;
    }

    private static string? ExtractNormalizedHost(string? rawUrl)
    {
        if (string.IsNullOrWhiteSpace(rawUrl)) return null;
        return Uri.TryCreate(rawUrl.Trim(), UriKind.Absolute, out var uri) && !string.IsNullOrWhiteSpace(uri.Host)
            ? uri.Host.Trim().ToLowerInvariant()
            : null;
    }

    public async Task<InstalledExtension> ImportFromUrlAsync(
        string url,
        string? authToken = null,
        string? proxyUrl = null,
        CancellationToken ct = default)
    {
        if (!TryNormalizeHttpsUrl(url, out string? normalizedUrl) || normalizedUrl is null)
        {
            throw new ArgumentException("Extension URL must be a valid https:// URL.", nameof(url));
        }

        string? cleanToken = NormalizeAuthToken(authToken);
        string? authHost = cleanToken is null ? null : ExtractNormalizedHost(normalizedUrl);
        LoadedExtensionPackage pkg = await DownloadPackageAsync(normalizedUrl, proxyUrl, cleanToken, ct).ConfigureAwait(false);
        return StageImportedPackage(pkg, sourceLocation: normalizedUrl, sourceUrl: normalizedUrl, sourceAuthToken: cleanToken, sourceAuthHost: authHost);
    }

    public async Task<IReadOnlyList<InstalledExtension>> ImportPackagesFromUrlAsync(
        string url,
        string? authToken = null,
        string? proxyUrl = null,
        CancellationToken ct = default)
    {
        if (!TryNormalizeHttpsUrl(url, out string? normalizedUrl) || normalizedUrl is null)
        {
            throw new ArgumentException("Extension URL must be a valid https:// URL.", nameof(url));
        }

        string? cleanToken = NormalizeAuthToken(authToken);
        string? authHost = cleanToken is null ? null : ExtractNormalizedHost(normalizedUrl);
        IReadOnlyList<LoadedExtensionPackage> packages = await DownloadPackagesAsync(normalizedUrl, proxyUrl, cleanToken, ct).ConfigureAwait(false);
        string? singleSourceUrl = packages.Count == 1 ? normalizedUrl : null;
        var installed = new List<InstalledExtension>(packages.Count);
        foreach (LoadedExtensionPackage pkg in packages)
        {
            installed.Add(StageImportedPackage(pkg, sourceLocation: normalizedUrl, sourceUrl: singleSourceUrl, sourceAuthToken: cleanToken, sourceAuthHost: authHost));
        }
        return installed;
    }

    public async Task<ExtensionUpdateCheckSummary> CheckForUpdatesIfDueAsync(
        DateTimeOffset? nowUtc = null,
        string? proxyUrl = null,
        CancellationToken ct = default)
    {
        DateTimeOffset now = nowUtc ?? DateTimeOffset.UtcNow;
        lock (_stateLock)
        {
            if (!_autoUpdateEnabled)
            {
                return new ExtensionUpdateCheckSummary(WasSkippedByThrottleOrSetting: true, Array.Empty<ExtensionUpdateItemResult>());
            }

            if (_lastUpdateCheckUtc is DateTimeOffset last && (now - last) < AutoUpdateInterval)
            {
                return new ExtensionUpdateCheckSummary(WasSkippedByThrottleOrSetting: true, Array.Empty<ExtensionUpdateItemResult>());
            }
        }

        return await CheckForUpdatesAsync(extensionId: null, proxyUrl: proxyUrl, nowUtc: now, ct: ct)
            .ConfigureAwait(false);
    }

    public async Task<ExtensionUpdateCheckSummary> CheckForUpdatesAsync(
        string? extensionId = null,
        string? proxyUrl = null,
        DateTimeOffset? nowUtc = null,
        CancellationToken ct = default)
    {
        await _updateLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            DateTimeOffset now = nowUtc ?? DateTimeOffset.UtcNow;
            List<InstalledExtension> targets;
            lock (_stateLock)
            {
                if (string.IsNullOrWhiteSpace(extensionId))
                {
                    _lastUpdateCheckUtc = now;
                    SaveStateLocked();
                    targets = _extensions.ToList();
                }
                else
                {
                    string targetId = extensionId.Trim();
                    targets = _extensions
                        .Where(e => string.Equals(e.Id, targetId, StringComparison.OrdinalIgnoreCase))
                        .ToList();
                }
            }

            var results = new List<ExtensionUpdateItemResult>(targets.Count);
            bool anyChange = false;
            bool anyUpdateStateChange = false;

            foreach (var installed in targets)
            {
                ct.ThrowIfCancellationRequested();
                var itemResult = await CheckSingleExtensionUpdateAsync(installed, proxyUrl, ct).ConfigureAwait(false);
                results.Add(itemResult);
                if (itemResult.Outcome == ExtensionUpdateOutcome.AppliedSilently)
                {
                    anyChange = true;
                    anyUpdateStateChange = true;
                }
                else if (itemResult.Outcome == ExtensionUpdateOutcome.StagedForReview)
                {
                    anyUpdateStateChange = true;
                }
            }

            if (anyChange)
            {
                SyncToRegistry();
                Changed?.Invoke();
            }
            if (anyUpdateStateChange)
            {
                UpdatesChanged?.Invoke();
            }

            return new ExtensionUpdateCheckSummary(WasSkippedByThrottleOrSetting: false, results);
        }
        finally
        {
            _updateLock.Release();
        }
    }

    public InstalledExtension ApprovePendingUpdate(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId))
        {
            throw new ArgumentException("Extension id is required.", nameof(extensionId));
        }

        string trimmedId = extensionId.Trim();
        FlushKv(trimmedId);

        InstalledExtension applied;
        lock (_stateLock)
        {
            if (!_pendingUpdates.TryGetValue(trimmedId, out var pending))
            {
                throw new KeyNotFoundException($"No pending update for extension '{extensionId}'.");
            }

            applied = ApplyPackageUpdateLocked(pending.ExtensionId, pending.Package, clearPendingReview: true);
            _pendingUpdates.Remove(pending.ExtensionId);
            SaveStateLocked();
        }

        SyncToRegistry();
        UpdatesChanged?.Invoke();
        Changed?.Invoke();
        return applied;
    }

    public bool DismissPendingUpdate(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return false;
        bool removed;
        lock (_stateLock)
        {
            removed = _pendingUpdates.Remove(extensionId.Trim());
        }
        if (removed)
        {
            UpdatesChanged?.Invoke();
            Changed?.Invoke();
        }
        return removed;
    }

    private async Task<ExtensionUpdateItemResult> CheckSingleExtensionUpdateAsync(
        InstalledExtension installed,
        string? proxyUrl,
        CancellationToken ct)
    {
        string? updateUrl = ResolveUpdateUrl(installed);
        if (updateUrl is null)
        {
            return new ExtensionUpdateItemResult(
                installed.Id,
                null,
                ExtensionUpdateOutcome.SkippedNoUrl,
                InstalledVersion: installed.Manifest.Version);
        }

        try
        {
            string? updateHost = ExtractNormalizedHost(updateUrl);
            string? savedToken = NormalizeAuthToken(installed.State.SourceAuthToken);
            string? savedHost = installed.State.SourceAuthHost?.Trim().ToLowerInvariant();
            string? matchedToken = savedToken is not null && !string.IsNullOrEmpty(savedHost) &&
                                   string.Equals(updateHost, savedHost, StringComparison.OrdinalIgnoreCase)
                ? savedToken
                : null;
            LoadedExtensionPackage remotePkg = await DownloadPackageAsync(updateUrl, proxyUrl, matchedToken, ct).ConfigureAwait(false);

            if (!string.Equals(remotePkg.Manifest.Id, installed.Manifest.Id, StringComparison.Ordinal))
            {
                return new ExtensionUpdateItemResult(
                    installed.Id,
                    updateUrl,
                    ExtensionUpdateOutcome.Failed,
                    InstalledVersion: installed.Manifest.Version,
                    RemoteVersion: remotePkg.Manifest.Version,
                    ErrorMessage: $"Extension update id '{remotePkg.Manifest.Id}' does not match '{installed.Manifest.Id}'.");
            }

            if (!ExtensionVersionComparer.IsStrictlyNewer(remotePkg.Manifest.Version, installed.Manifest.Version))
            {
                lock (_stateLock)
                {
                    _pendingUpdates.Remove(installed.Id);
                }
                return new ExtensionUpdateItemResult(
                    installed.Id,
                    updateUrl,
                    ExtensionUpdateOutcome.UpToDate,
                    InstalledVersion: installed.Manifest.Version,
                    RemoteVersion: remotePkg.Manifest.Version);
            }

            ExtensionPermissionEscalation escalation = ExtensionPermissionAnalyzer.AnalyzeEscalation(
                installed.Manifest,
                remotePkg.Manifest);

            if (escalation.HasEscalation || installed.PendingPermissionReview)
            {
                var pending = new PendingExtensionUpdate(
                    ExtensionId: installed.Id,
                    UpdateUrl: updateUrl,
                    InstalledVersion: installed.Manifest.Version,
                    NewVersion: remotePkg.Manifest.Version,
                    Package: remotePkg,
                    AddedCapabilities: escalation.AddedCapabilities,
                    AddedHosts: escalation.AddedHosts,
                    PreviousManifest: installed.Manifest);

                lock (_stateLock)
                {
                    _pendingUpdates[installed.Id] = pending;
                }

                return new ExtensionUpdateItemResult(
                    installed.Id,
                    updateUrl,
                    ExtensionUpdateOutcome.StagedForReview,
                    InstalledVersion: installed.Manifest.Version,
                    RemoteVersion: remotePkg.Manifest.Version);
            }

            FlushKv(installed.Id);

            lock (_stateLock)
            {
                ApplyPackageUpdateLocked(installed.Id, remotePkg, clearPendingReview: false);
                _pendingUpdates.Remove(installed.Id);
                SaveStateLocked();
            }

            return new ExtensionUpdateItemResult(
                installed.Id,
                updateUrl,
                ExtensionUpdateOutcome.AppliedSilently,
                InstalledVersion: installed.Manifest.Version,
                RemoteVersion: remotePkg.Manifest.Version);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex)
        {
            return new ExtensionUpdateItemResult(
                installed.Id,
                updateUrl,
                ExtensionUpdateOutcome.Failed,
                InstalledVersion: installed.Manifest.Version,
                ErrorMessage: ex.Message);
        }
    }

    private async Task<LoadedExtensionPackage> DownloadPackageAsync(
        string httpsUrl,
        string? proxyUrl,
        string? authToken,
        CancellationToken ct)
    {
        IReadOnlyList<LoadedExtensionPackage> packages = await DownloadPackagesAsync(httpsUrl, proxyUrl, authToken, ct).ConfigureAwait(false);
        if (packages.Count != 1)
        {
            throw new InvalidDataException($"Downloaded archive contains {packages.Count} extensions; expected a single extension package.");
        }
        return packages[0];
    }

    private async Task<IReadOnlyList<LoadedExtensionPackage>> DownloadPackagesAsync(
        string httpsUrl,
        string? proxyUrl,
        string? authToken,
        CancellationToken ct)
    {
        if (!TryNormalizeHttpsUrl(httpsUrl, out string? normalized) || normalized is null ||
            !Uri.TryCreate(normalized, UriKind.Absolute, out var uri))
        {
            throw new ArgumentException("Extension URL must be a valid https:// URL.", nameof(httpsUrl));
        }

        string? cleanToken = NormalizeAuthToken(authToken);
        using var lease = CloudHttpHelper.AcquireClient(proxyUrl, _httpHandler);
        using var timeoutCts = CloudHttpHelper.CreateTimeoutCts(ct, DownloadTimeout);
        using var req = new HttpRequestMessage(HttpMethod.Get, uri);
        if (cleanToken is not null)
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", cleanToken);
        }
        using var resp = await lease.Client.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, timeoutCts.Token).ConfigureAwait(false);
        resp.EnsureSuccessStatusCode();

        if (resp.RequestMessage?.RequestUri is Uri finalUri &&
            !string.Equals(finalUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidDataException("Extension download redirected to a non-HTTPS URL.");
        }

        await using var stream = await resp.Content.ReadAsStreamAsync(timeoutCts.Token).ConfigureAwait(false);
        using var ms = new MemoryStream();
        byte[] buffer = new byte[16384];
        long total = 0;
        while (true)
        {
            int read = await stream.ReadAsync(buffer.AsMemory(0, buffer.Length), timeoutCts.Token).ConfigureAwait(false);
            if (read <= 0) break;
            total += read;
            if (total > ExtensionPackageLoader.MaxUncompressedBytes)
            {
                throw new InvalidDataException(
                    $"Downloaded extension exceeds maximum size of {ExtensionPackageLoader.MaxUncompressedBytes / (1024 * 1024)} MB.");
            }
            ms.Write(buffer, 0, read);
        }

        byte[] bytes = ms.ToArray();
        string? hint = Path.GetFileName((resp.RequestMessage?.RequestUri ?? uri).AbsolutePath);
        return await Task.Run(() => ExtensionPackageLoader.LoadPackagesFromBytes(bytes, hint), ct)
            .ConfigureAwait(false);
    }

    private InstalledExtension ApplyPackageUpdateLocked(
        string extensionId,
        LoadedExtensionPackage pkg,
        bool clearPendingReview)
    {
        int idx = FindIndexLocked(extensionId);
        if (idx < 0)
        {
            throw new KeyNotFoundException($"Extension '{extensionId}' is not installed.");
        }

        var existing = _extensions[idx];
        string extDir = GetExtensionDirectory(pkg.Manifest.Id);
        ExtensionPackageLoader.InstallToDirectory(pkg, extDir);

        var settings = new Dictionary<string, JsonElement>(existing.State.Settings, StringComparer.Ordinal);
        bool nextPendingReview = clearPendingReview ? false : existing.State.PendingPermissionReview;
        bool nextEnabled = clearPendingReview && existing.State.PendingPermissionReview
            ? true
            : existing.State.Enabled;

        var state = new ExtensionStateRecord
        {
            Id = pkg.Manifest.Id,
            Enabled = nextEnabled,
            PendingPermissionReview = nextPendingReview,
            Format = pkg.Format,
            SourceLocation = existing.State.SourceLocation,
            SourceUrl = existing.State.SourceUrl,
            SourceAuthToken = existing.State.SourceAuthToken,
            SourceAuthHost = existing.State.SourceAuthHost,
            InstalledUtc = DateTimeOffset.UtcNow,
            Cookie = pkg.Manifest.SupportsCookieAuth ? existing.State.Cookie : null,
            AccountName = (pkg.Manifest.SupportsCookieAuth && !string.IsNullOrWhiteSpace(existing.State.Cookie))
                ? existing.State.AccountName
                : null,
            Settings = settings,
            StreamQualityId = pkg.Manifest.FindQuality(existing.State.StreamQualityId)?.Id.Trim(),
            DownloadQualityId = pkg.Manifest.FindQuality(existing.State.DownloadQualityId)?.Id.Trim()
        };

        var updated = BuildInstalledExtension(pkg.Manifest, state, extDir);
        _extensions[idx] = updated;
        _probedAccountCookieById.Remove(pkg.Manifest.Id);
        return updated;
    }

    public InstalledExtension StageImportedPackage(
        LoadedExtensionPackage pkg,
        string? sourceLocation = null,
        string? sourceUrl = null,
        string? sourceAuthToken = null,
        string? sourceAuthHost = null)
    {
        ArgumentNullException.ThrowIfNull(pkg);
        string extDir = GetExtensionDirectory(pkg.Manifest.Id);
        FlushKv(pkg.Manifest.Id);
        ExtensionPackageLoader.InstallToDirectory(pkg, extDir);

        string? normalizedSourceUrl = TryNormalizeHttpsUrl(sourceUrl, out string? su)
            ? su
            : null;
        string? normalizedToken = NormalizeAuthToken(sourceAuthToken);
        string? normalizedHost = normalizedToken is not null
            ? (sourceAuthHost?.Trim().ToLowerInvariant() ?? ExtractNormalizedHost(normalizedSourceUrl ?? sourceLocation))
            : null;

        InstalledExtension installed;
        lock (_stateLock)
        {
            var existing = _extensions.FirstOrDefault(e =>
                string.Equals(e.Id, pkg.Manifest.Id, StringComparison.OrdinalIgnoreCase));

            var settings = existing is not null
                ? new Dictionary<string, JsonElement>(existing.State.Settings, StringComparer.Ordinal)
                : new Dictionary<string, JsonElement>(StringComparer.Ordinal);

            var state = new ExtensionStateRecord
            {
                Id = pkg.Manifest.Id,
                Enabled = false,
                PendingPermissionReview = true,
                Format = pkg.Format,
                SourceLocation = sourceLocation,
                SourceUrl = normalizedSourceUrl,
                SourceAuthToken = normalizedToken ?? existing?.State.SourceAuthToken,
                SourceAuthHost = normalizedToken is not null ? normalizedHost : existing?.State.SourceAuthHost,
                InstalledUtc = DateTimeOffset.UtcNow,
                Cookie = pkg.Manifest.SupportsCookieAuth ? existing?.State.Cookie : null,
                AccountName = (pkg.Manifest.SupportsCookieAuth && !string.IsNullOrWhiteSpace(existing?.State.Cookie))
                    ? existing?.State.AccountName
                    : null,
                Settings = settings,
                StreamQualityId = pkg.Manifest.FindQuality(existing?.State.StreamQualityId)?.Id.Trim(),
                DownloadQualityId = pkg.Manifest.FindQuality(existing?.State.DownloadQualityId)?.Id.Trim()
            };

            installed = BuildInstalledExtension(pkg.Manifest, state, extDir);

            _extensions.RemoveAll(e => string.Equals(e.Id, pkg.Manifest.Id, StringComparison.OrdinalIgnoreCase));
            _extensions.Add(installed);
            _pendingUpdates.Remove(pkg.Manifest.Id);
            _probedAccountCookieById.Remove(pkg.Manifest.Id);
            SaveStateLocked();
        }

        SyncToRegistry();
        UpdatesChanged?.Invoke();
        Changed?.Invoke();
        return installed;
    }

    public void ApproveAndEnable(string extensionId)
    {
        lock (_stateLock)
        {
            int idx = FindIndexLocked(extensionId);
            if (idx < 0)
            {
                throw new KeyNotFoundException($"Extension '{extensionId}' is not installed.");
            }
            var ext = _extensions[idx];
            ext.State.PendingPermissionReview = false;
            ext.State.Enabled = true;
            SaveStateLocked();
        }

        SyncToRegistry();
        Changed?.Invoke();
    }

    public void ApproveAndEnableBatch(IEnumerable<string> extensionIds)
    {
        ArgumentNullException.ThrowIfNull(extensionIds);
        bool anyChanged = false;
        lock (_stateLock)
        {
            foreach (string rawId in extensionIds)
            {
                if (string.IsNullOrWhiteSpace(rawId)) continue;
                int idx = FindIndexLocked(rawId);
                if (idx < 0) continue;
                var ext = _extensions[idx];
                ext.State.PendingPermissionReview = false;
                ext.State.Enabled = true;
                anyChanged = true;
            }
            if (anyChanged)
            {
                SaveStateLocked();
            }
        }

        if (anyChanged)
        {
            SyncToRegistry();
            Changed?.Invoke();
        }
    }

    public void SetEnabled(string extensionId, bool enabled)
    {
        lock (_stateLock)
        {
            int idx = FindIndexLocked(extensionId);
            if (idx < 0) return;

            var ext = _extensions[idx];
            if (enabled && ext.State.PendingPermissionReview)
            {
                throw new InvalidOperationException("Extension permissions must be reviewed and approved before enabling.");
            }
            if (ext.State.Enabled == enabled) return;

            ext.State.Enabled = enabled;
            SaveStateLocked();
        }

        SyncToRegistry();
        Changed?.Invoke();
    }

    public bool Uninstall(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return false;

        string? dirToDelete = null;
        lock (_stateLock)
        {
            int idx = FindIndexLocked(extensionId);
            if (idx < 0) return false;
            dirToDelete = _extensions[idx].DirectoryPath;
            _extensions.RemoveAt(idx);
            _pendingUpdates.Remove(extensionId.Trim());
            _probedAccountCookieById.Remove(extensionId.Trim());
            _refreshingAccountIds.Remove(extensionId.Trim());
            SaveStateLocked();
        }

        lock (_logsLock)
        {
            _logs.Remove(extensionId);
        }
        DebouncedPersistence<Dictionary<string, ExtensionKvEntry>>? removedWriter = null;
        lock (_kvLock)
        {
            _kvCache.Remove(extensionId);
            _kvWriters.Remove(extensionId, out removedWriter);
        }
        removedWriter?.Dispose();

        if (!string.IsNullOrWhiteSpace(dirToDelete) && Directory.Exists(dirToDelete))
        {
            try { Directory.Delete(dirToDelete, recursive: true); } catch { /* best effort */ }
        }

        SyncToRegistry();
        Changed?.Invoke();
        return true;
    }

    public string ReadScriptSource(InstalledExtension ext)
    {
        ArgumentNullException.ThrowIfNull(ext);
        if (!File.Exists(ext.EntryScriptPath))
        {
            throw new CloudServiceException(
                CloudErrorCode.ExtensionUnavailable,
                $"Extension entry script is missing for '{ext.Id}'.");
        }
        return File.ReadAllText(ext.EntryScriptPath, Encoding.UTF8);
    }

    // Typed Settings

    public string? GetSettingJson(string extensionId, string key)
    {
        if (string.IsNullOrWhiteSpace(extensionId) || string.IsNullOrWhiteSpace(key)) return null;
        lock (_stateLock)
        {
            var ext = _extensions.FirstOrDefault(e => string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase));
            if (ext is null) return null;

            if (ext.State.Settings.TryGetValue(key, out var val))
            {
                return val.GetRawText();
            }

            var spec = ext.Manifest.Settings?.FirstOrDefault(s => string.Equals(s.Key, key, StringComparison.Ordinal));
            return spec?.Default is JsonElement defVal ? defVal.GetRawText() : null;
        }
    }

    public bool GetSettingBool(string extensionId, string key)
    {
        string? raw = GetSettingJson(extensionId, key);
        if (string.IsNullOrWhiteSpace(raw)) return false;
        try
        {
            using var doc = JsonDocument.Parse(raw);
            return doc.RootElement.ValueKind switch
            {
                JsonValueKind.True => true,
                JsonValueKind.False => false,
                JsonValueKind.String when bool.TryParse(doc.RootElement.GetString(), out bool b) => b,
                _ => false
            };
        }
        catch
        {
            return false;
        }
    }

    public string GetSettingString(string extensionId, string key)
    {
        string? raw = GetSettingJson(extensionId, key);
        if (string.IsNullOrWhiteSpace(raw)) return string.Empty;
        try
        {
            using var doc = JsonDocument.Parse(raw);
            return doc.RootElement.ValueKind switch
            {
                JsonValueKind.String => doc.RootElement.GetString() ?? string.Empty,
                JsonValueKind.Null or JsonValueKind.Undefined => string.Empty,
                JsonValueKind.True => "true",
                JsonValueKind.False => "false",
                _ => doc.RootElement.ToString()
            };
        }
        catch
        {
            return string.Empty;
        }
    }

    public void SetSettingValue(string extensionId, string key, bool value) =>
        SetSettingJsonElement(extensionId, key, JsonSerializer.SerializeToElement(value, ExtensionJson.Options));

    public void SetSettingValue(string extensionId, string key, string? value) =>
        SetSettingJsonElement(extensionId, key, JsonSerializer.SerializeToElement(value ?? string.Empty, ExtensionJson.Options));

    public void SetSettingJsonElement(string extensionId, string key, JsonElement value)
    {
        if (string.IsNullOrWhiteSpace(extensionId) || string.IsNullOrWhiteSpace(key)) return;
        lock (_stateLock)
        {
            int idx = FindIndexLocked(extensionId);
            if (idx < 0) return;

            _extensions[idx].State.Settings[key] = value.Clone();
            SaveStateLocked();
        }
        Changed?.Invoke();
    }

    // TTL-capable KV store (kv.json) with quota & debounced persistence

    public string? KvGet(string extensionId, string key)
    {
        if (string.IsNullOrWhiteSpace(extensionId) || string.IsNullOrWhiteSpace(key)) return null;
        lock (_kvLock)
        {
            var dict = LoadKvDictLocked(extensionId);
            if (!dict.TryGetValue(key, out var entry)) return null;

            if (entry.ExpiresAtMs is long exp && DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() >= exp)
            {
                dict.Remove(key);
                ScheduleKvSaveLocked(extensionId);
                return null;
            }
            return entry.Value;
        }
    }

    public void KvSet(string extensionId, string key, string value, double? ttlSeconds = null)
    {
        if (string.IsNullOrWhiteSpace(extensionId) || string.IsNullOrWhiteSpace(key)) return;
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        long? expiresAtMs = ttlSeconds is double ttl && !double.IsNaN(ttl) && !double.IsInfinity(ttl) && ttl > 0
            ? nowMs + (long)Math.Round(ttl * 1000.0)
            : null;
        string safeValue = value ?? string.Empty;

        lock (_kvLock)
        {
            var dict = LoadKvDictLocked(extensionId);
            bool prunedAny = PruneExpiredKvEntriesLocked(dict, nowMs);

            bool isNewKey = !dict.ContainsKey(key);
            if (isNewKey && dict.Count + 1 > MaxKvKeysPerExtension)
            {
                if (prunedAny) ScheduleKvSaveLocked(extensionId);
                throw new InvalidOperationException(
                    $"Extension KV quota exceeded: maximum {MaxKvKeysPerExtension} keys per extension.");
            }

            long totalBytes = ComputeKvBytesLocked(dict, excludeKey: key)
                              + Encoding.UTF8.GetByteCount(key)
                              + Encoding.UTF8.GetByteCount(safeValue);
            if (totalBytes > MaxKvBytesPerExtension)
            {
                if (prunedAny) ScheduleKvSaveLocked(extensionId);
                throw new InvalidOperationException(
                    $"Extension KV quota exceeded: maximum {MaxKvBytesPerExtension} bytes per extension.");
            }

            dict[key] = new ExtensionKvEntry(safeValue, expiresAtMs);
            ScheduleKvSaveLocked(extensionId);
        }
    }

    public void KvRemove(string extensionId, string key)
    {
        if (string.IsNullOrWhiteSpace(extensionId) || string.IsNullOrWhiteSpace(key)) return;
        lock (_kvLock)
        {
            var dict = LoadKvDictLocked(extensionId);
            if (dict.Remove(key))
            {
                ScheduleKvSaveLocked(extensionId);
            }
        }
    }

    /// <summary>
    /// Synchronously flushes pending debounced <c>kv.json</c> writes to disk.
    /// Must not be called while holding <c>_kvLock</c>.
    /// </summary>
    public void FlushKv(string? extensionId = null)
    {
        List<DebouncedPersistence<Dictionary<string, ExtensionKvEntry>>> writers;
        lock (_kvLock)
        {
            if (!string.IsNullOrWhiteSpace(extensionId))
            {
                string trimmed = extensionId.Trim();
                writers = _kvWriters.TryGetValue(trimmed, out var single)
                    ? [single]
                    : [];
            }
            else
            {
                writers = _kvWriters.Values.ToList();
            }
        }

        foreach (var writer in writers)
        {
            writer.Flush();
        }
    }

    public void Dispose()
    {
        List<DebouncedPersistence<Dictionary<string, ExtensionKvEntry>>> writers;
        lock (_kvLock)
        {
            if (_disposed) return;
            _disposed = true;
            writers = _kvWriters.Values.ToList();
            _kvWriters.Clear();
        }

        foreach (var writer in writers)
        {
            writer.Dispose();
        }
        _updateLock.Dispose();
    }

    // 200-entry ring buffer logs

    public void AppendLog(string extensionId, ExtensionLogLevel level, string message)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return;
        string sanitized = RedactCookieFromMessage(extensionId, message ?? string.Empty);
        var entry = new ExtensionLogEntry(
            DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            level,
            sanitized);

        lock (_logsLock)
        {
            if (!_logs.TryGetValue(extensionId, out var list))
            {
                list = new List<ExtensionLogEntry>();
                _logs[extensionId] = list;
            }
            list.Add(entry);
            while (list.Count > MaxLogEntriesPerExtension)
            {
                list.RemoveAt(0);
            }
        }

        LogsChanged?.Invoke(extensionId);
    }

    public IReadOnlyList<ExtensionLogEntry> GetLogs(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return Array.Empty<ExtensionLogEntry>();
        lock (_logsLock)
        {
            return _logs.TryGetValue(extensionId, out var list)
                ? list.ToList()
                : Array.Empty<ExtensionLogEntry>();
        }
    }

    public void ClearLogs(string extensionId)
    {
        if (string.IsNullOrWhiteSpace(extensionId)) return;
        bool changed;
        lock (_logsLock)
        {
            changed = _logs.Remove(extensionId);
        }
        if (changed)
        {
            LogsChanged?.Invoke(extensionId);
        }
    }

    private string RedactCookieFromMessage(string extensionId, string message)
    {
        if (string.IsNullOrEmpty(message)) return string.Empty;
        string? cookie = GetCookie(extensionId);
        if (string.IsNullOrWhiteSpace(cookie) || cookie.Length < 3) return message;

        string redacted = message.Replace(cookie, "[REDACTED]", StringComparison.Ordinal);
        string escaped = Uri.EscapeDataString(cookie);
        if (!string.Equals(escaped, cookie, StringComparison.Ordinal) && escaped.Length >= 3)
        {
            redacted = redacted.Replace(escaped, "[REDACTED]", StringComparison.OrdinalIgnoreCase);
        }
        return redacted;
    }

    private void LoadFromDisk()
    {
        var stateFile = Persistence.Load<ExtensionStateFile>(StateFilePath);
        if (stateFile is null) return;

        bool prunedMissing = false;
        lock (_stateLock)
        {
            _autoUpdateEnabled = stateFile.AutoUpdateEnabled ?? true;
            _lastUpdateCheckUtc = stateFile.LastUpdateCheckUtc;

            if (stateFile.Extensions is null || stateFile.Extensions.Count == 0)
            {
                return;
            }

            foreach (var state in stateFile.Extensions)
            {
                if (string.IsNullOrWhiteSpace(state.Id)) continue;
                state.Cookie = SecretProtector.Unprotect(state.Cookie);
                state.SourceAuthToken = SecretProtector.Unprotect(state.SourceAuthToken);
                if (string.IsNullOrWhiteSpace(state.SourceUrl) &&
                    TryNormalizeHttpsUrl(state.SourceLocation, out string? migratedSourceUrl))
                {
                    state.SourceUrl = migratedSourceUrl;
                }
                string extDir = GetExtensionDirectory(state.Id);
                string manifestPath = Path.Combine(extDir, "manifest.json");
                if (!File.Exists(manifestPath))
                {
                    prunedMissing = true;
                    continue;
                }

                try
                {
                    byte[] bytes = File.ReadAllBytes(manifestPath);
                    var manifest = JsonSerializer.Deserialize<ExtensionManifest>(bytes, ExtensionJson.Options);
                    if (manifest is null)
                    {
                        prunedMissing = true;
                        continue;
                    }
                    ExtensionManifestValidator.Validate(manifest);
                    var installed = BuildInstalledExtension(manifest, state, extDir);
                    if (!File.Exists(installed.EntryScriptPath))
                    {
                        prunedMissing = true;
                        continue;
                    }
                    _extensions.Add(installed);
                }
                catch
                {
                    prunedMissing = true;
                }
            }

            if (prunedMissing)
            {
                SaveStateLocked();
            }
        }
    }

    private static InstalledExtension BuildInstalledExtension(
        ExtensionManifest manifest,
        ExtensionStateRecord state,
        string extDir)
    {
        string entryPath = Path.Combine(
            extDir,
            manifest.EffectiveEntry.Replace('\\', '/').TrimStart('/').Replace('/', Path.DirectorySeparatorChar));
        string iconCandidate = Path.Combine(extDir, "icon.png");
        string? iconPath = File.Exists(iconCandidate) ? iconCandidate : null;

        return new InstalledExtension(
            Manifest: manifest,
            State: state,
            DirectoryPath: extDir,
            EntryScriptPath: entryPath,
            IconPath: iconPath);
    }

    private string GetExtensionDirectory(string extensionId) =>
        Path.Combine(ExtensionsDirectory, extensionId);

    private int FindIndexLocked(string extensionId) =>
        _extensions.FindIndex(e => string.Equals(e.Id, extensionId, StringComparison.OrdinalIgnoreCase));

    private void SaveStateLocked()
    {
        var stateFile = new ExtensionStateFile
        {
            Extensions = _extensions.Select(e => ProtectStateForPersistence(e.State)).ToList(),
            AutoUpdateEnabled = _autoUpdateEnabled,
            LastUpdateCheckUtc = _lastUpdateCheckUtc
        };
        Persistence.Save(stateFile, StateFilePath);
    }

    private static ExtensionStateRecord ProtectStateForPersistence(ExtensionStateRecord source) =>
        new()
        {
            Id = source.Id,
            Enabled = source.Enabled,
            PendingPermissionReview = source.PendingPermissionReview,
            Format = source.Format,
            SourceLocation = source.SourceLocation,
            SourceUrl = source.SourceUrl,
            SourceAuthToken = SecretProtector.Protect(source.SourceAuthToken),
            SourceAuthHost = source.SourceAuthHost,
            InstalledUtc = source.InstalledUtc,
            Cookie = SecretProtector.Protect(source.Cookie),
            AccountName = source.AccountName,
            Settings = source.Settings,
            StreamQualityId = source.StreamQualityId,
            DownloadQualityId = source.DownloadQualityId
        };

    private Dictionary<string, ExtensionKvEntry> LoadKvDictLocked(string extensionId)
    {
        if (_kvCache.TryGetValue(extensionId, out var cached))
        {
            return cached;
        }

        string kvPath = Path.Combine(GetExtensionDirectory(extensionId), "kv.json");
        var loaded = Persistence.Load<Dictionary<string, ExtensionKvEntry>>(kvPath)
                     ?? new Dictionary<string, ExtensionKvEntry>(StringComparer.Ordinal);
        var normalized = new Dictionary<string, ExtensionKvEntry>(loaded, StringComparer.Ordinal);
        _kvCache[extensionId] = normalized;
        return normalized;
    }

    private static bool PruneExpiredKvEntriesLocked(Dictionary<string, ExtensionKvEntry> dict, long nowMs)
    {
        List<string>? expiredKeys = null;
        foreach (var kvp in dict)
        {
            if (kvp.Value.ExpiresAtMs is long exp && nowMs >= exp)
            {
                expiredKeys ??= new List<string>();
                expiredKeys.Add(kvp.Key);
            }
        }

        if (expiredKeys is null) return false;
        foreach (string expired in expiredKeys)
        {
            dict.Remove(expired);
        }
        return true;
    }

    private static long ComputeKvBytesLocked(Dictionary<string, ExtensionKvEntry> dict, string? excludeKey)
    {
        long total = 0;
        foreach (var kvp in dict)
        {
            if (excludeKey is not null && string.Equals(kvp.Key, excludeKey, StringComparison.Ordinal))
            {
                continue;
            }
            total += Encoding.UTF8.GetByteCount(kvp.Key);
            total += Encoding.UTF8.GetByteCount(kvp.Value.Value ?? string.Empty);
        }
        return total;
    }

    private void ScheduleKvSaveLocked(string extensionId)
    {
        if (_disposed) return;
        string extDir = GetExtensionDirectory(extensionId);
        if (!Directory.Exists(extDir)) return;

        if (!_kvWriters.TryGetValue(extensionId, out var writer))
        {
            string kvPath = Path.Combine(extDir, "kv.json");
            writer = new DebouncedPersistence<Dictionary<string, ExtensionKvEntry>>(
                kvPath,
                snapshotFactory: () => SnapshotKvDict(extensionId),
                debounce: DebouncedPersistence<Dictionary<string, ExtensionKvEntry>>.DefaultDebounce,
                swallowExceptions: true);
            _kvWriters[extensionId] = writer;
        }

        writer.Schedule();
    }

    private Dictionary<string, ExtensionKvEntry> SnapshotKvDict(string extensionId)
    {
        lock (_kvLock)
        {
            return _kvCache.TryGetValue(extensionId, out var dict)
                ? new Dictionary<string, ExtensionKvEntry>(dict, StringComparer.Ordinal)
                : new Dictionary<string, ExtensionKvEntry>(StringComparer.Ordinal);
        }
    }
}
