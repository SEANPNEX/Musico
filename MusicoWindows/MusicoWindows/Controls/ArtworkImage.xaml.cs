using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using MusicoWindows.Cloud;
using MusicoWindows.Core;

namespace MusicoWindows.Controls;

public partial class ArtworkImage : UserControl
{
    private static readonly BitmapLruCache ImageCache = new(capacity: 400);
    private CancellationTokenSource? _loadCts;
    private string? _displayedCacheKey;
    private bool _suppressRefresh;

    public static readonly DependencyProperty ArtworkKeyProperty =
        DependencyProperty.Register(nameof(ArtworkKey), typeof(string), typeof(ArtworkImage),
            new PropertyMetadata(null, OnArtworkChanged));

    public static readonly DependencyProperty ArtworkCacheProperty =
        DependencyProperty.Register(nameof(ArtworkCache), typeof(ArtworkCache), typeof(ArtworkImage),
            new PropertyMetadata(null, OnArtworkChanged));

    public static readonly DependencyProperty RemoteArtworkUrlProperty =
        DependencyProperty.Register(nameof(RemoteArtworkUrl), typeof(string), typeof(ArtworkImage),
            new PropertyMetadata(null, OnArtworkChanged));

    public static readonly DependencyProperty ThumbnailCacheProperty =
        DependencyProperty.Register(nameof(ThumbnailCache), typeof(CloudThumbnailCache), typeof(ArtworkImage),
            new PropertyMetadata(null, OnArtworkChanged));

    public static readonly DependencyProperty DecodeSizeProperty =
        DependencyProperty.Register(nameof(DecodeSize), typeof(int), typeof(ArtworkImage),
            new PropertyMetadata(160, OnArtworkChanged));

    public static readonly DependencyProperty GlyphSizeProperty =
        DependencyProperty.Register(nameof(GlyphSize), typeof(double), typeof(ArtworkImage),
            new PropertyMetadata(20.0, OnGlyphSizeChanged));

    public ArtworkImage()
    {
        InitializeComponent();
        Unloaded += (_, _) => CancelPendingLoads();
    }

    public string? ArtworkKey
    {
        get => (string?)GetValue(ArtworkKeyProperty);
        set => SetValue(ArtworkKeyProperty, value);
    }

    public ArtworkCache? ArtworkCache
    {
        get => (ArtworkCache?)GetValue(ArtworkCacheProperty);
        set => SetValue(ArtworkCacheProperty, value);
    }

    public string? RemoteArtworkUrl
    {
        get => (string?)GetValue(RemoteArtworkUrlProperty);
        set => SetValue(RemoteArtworkUrlProperty, value);
    }

    public CloudThumbnailCache? ThumbnailCache
    {
        get => (CloudThumbnailCache?)GetValue(ThumbnailCacheProperty);
        set => SetValue(ThumbnailCacheProperty, value);
    }

    public int DecodeSize
    {
        get => (int)GetValue(DecodeSizeProperty);
        set => SetValue(DecodeSizeProperty, value);
    }

    public double GlyphSize
    {
        get => (double)GetValue(GlyphSizeProperty);
        set => SetValue(GlyphSizeProperty, value);
    }

    private static void OnGlyphSizeChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is ArtworkImage control)
        {
            control.PlaceholderGlyph.FontSize = (double)e.NewValue;
        }
    }

    private static void OnArtworkChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is ArtworkImage control && !control._suppressRefresh)
        {
            control.Refresh();
        }
    }

    public void SetSource(
        ArtworkCache? cache,
        string? artworkKey,
        int decodeSize = 160,
        string? remoteArtworkUrl = null,
        CloudThumbnailCache? thumbnailCache = null)
    {
        _suppressRefresh = true;
        try
        {
            ArtworkCache = cache;
            DecodeSize = decodeSize;
            RemoteArtworkUrl = remoteArtworkUrl;
            ThumbnailCache = thumbnailCache;
            ArtworkKey = artworkKey;
        }
        finally
        {
            _suppressRefresh = false;
        }
        Refresh();
    }

    private void CancelPendingLoads()
    {
        var cts = _loadCts;
        _loadCts = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { /* ignore */ }
            cts.Dispose();
        }
    }

    private void Refresh()
    {
        CancelPendingLoads();
        int bucket = DecodeSize <= 96 ? 96 : DecodeSize <= 240 ? 240 : 600;
        string? localKey = ArtworkKey;
        var localCache = ArtworkCache;

        if (!string.IsNullOrWhiteSpace(localKey) && localCache is not null)
        {
            string cacheKey = $"{localKey}:{bucket}";
            if (ImageCache.TryGet(cacheKey, out var cached) && cached is not null)
            {
                _displayedCacheKey = cacheKey;
                ShowBitmap(cached);
                return;
            }

            if (!string.Equals(_displayedCacheKey, cacheKey, StringComparison.Ordinal))
            {
                ShowPlaceholder();
            }

            var cts = new CancellationTokenSource();
            _loadCts = cts;
            _ = LoadLocalOrRemoteAsync(localCache, localKey, bucket, cacheKey, RemoteArtworkUrl, ThumbnailCache, cts.Token);
            return;
        }

        TryLoadRemote(RemoteArtworkUrl, ThumbnailCache, bucket);
    }

    private void TryLoadRemote(string? remoteUrlRaw, CloudThumbnailCache? thumbCache, int bucket)
    {
        if (CloudThumbnailCache.IsAllowedHttpsUrl(remoteUrlRaw) && thumbCache is not null)
        {
            string remoteUrl = remoteUrlRaw!.Trim();
            if (thumbCache.TryGetBitmap(remoteUrl, bucket, out var cachedRemote) && cachedRemote is not null)
            {
                _displayedCacheKey = $"remote:{remoteUrl}:{bucket}";
                ShowBitmap(cachedRemote);
                return;
            }

            ShowPlaceholder();
            var cts = new CancellationTokenSource();
            _loadCts = cts;
            _ = LoadRemoteThumbnailAsync(thumbCache, remoteUrl, bucket, cts.Token);
            return;
        }

        ShowPlaceholder();
    }

    private async Task LoadLocalOrRemoteAsync(
        ArtworkCache cache,
        string key,
        int bucket,
        string cacheKey,
        string? remoteUrlRaw,
        CloudThumbnailCache? thumbCache,
        CancellationToken ct)
    {
        BitmapImage? decoded = null;
        try
        {
            decoded = await Task.Run(() => DecodeLocalBitmap(cache, key, bucket, ct), ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch
        {
            decoded = null;
        }

        if (ct.IsCancellationRequested) return;

        if (decoded is not null)
        {
            ImageCache.Set(cacheKey, decoded);
            await Dispatcher.InvokeAsync(() =>
            {
                if (ct.IsCancellationRequested) return;
                int currentBucket = DecodeSize <= 96 ? 96 : DecodeSize <= 240 ? 240 : 600;
                if (!string.Equals(ArtworkKey, key, StringComparison.Ordinal) || currentBucket != bucket) return;
                _displayedCacheKey = cacheKey;
                ShowBitmap(decoded);
            }, DispatcherPriority.Background);
            return;
        }

        if (CloudThumbnailCache.IsAllowedHttpsUrl(remoteUrlRaw) && thumbCache is not null)
        {
            string remoteUrl = remoteUrlRaw!.Trim();
            await LoadRemoteThumbnailAsync(thumbCache, remoteUrl, bucket, ct).ConfigureAwait(false);
        }
    }

    private static BitmapImage? DecodeLocalBitmap(ArtworkCache cache, string key, int bucket, CancellationToken ct)
    {
        if (ct.IsCancellationRequested) return null;
        string? path = cache.GetImagePath(key);
        if (string.IsNullOrEmpty(path) || !File.Exists(path)) return null;

        try
        {
            var bitmap = new BitmapImage();
            bitmap.BeginInit();
            bitmap.UriSource = new Uri(path, UriKind.Absolute);
            bitmap.CacheOption = BitmapCacheOption.OnLoad;
            bitmap.DecodePixelWidth = bucket;
            bitmap.EndInit();
            bitmap.Freeze();
            return bitmap;
        }
        catch
        {
            return null;
        }
    }

    private async Task LoadRemoteThumbnailAsync(
        CloudThumbnailCache cache,
        string url,
        int bucket,
        CancellationToken ct)
    {
        try
        {
            var bmp = await cache.GetBitmapAsync(url, bucket, ct).ConfigureAwait(false);
            if (ct.IsCancellationRequested || bmp is null) return;

            await Dispatcher.InvokeAsync(() =>
            {
                if (ct.IsCancellationRequested) return;
                if (!string.Equals(RemoteArtworkUrl?.Trim(), url, StringComparison.Ordinal)) return;
                _displayedCacheKey = $"remote:{url}:{bucket}";
                ShowBitmap(bmp);
            }, DispatcherPriority.Background);
        }
        catch
        {
            // Keep placeholder on cancelled/failed thumbnail fetch.
        }
    }

    private void ShowBitmap(BitmapImage bitmap)
    {
        CoverImage.Source = bitmap;
        CoverImage.Visibility = Visibility.Visible;
        PlaceholderGlyph.Visibility = Visibility.Collapsed;
    }

    private void ShowPlaceholder()
    {
        _displayedCacheKey = null;
        CoverImage.Source = null;
        CoverImage.Visibility = Visibility.Collapsed;
        PlaceholderGlyph.Visibility = Visibility.Visible;
    }
}
