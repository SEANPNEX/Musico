using System;
using System.Globalization;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using MusicoWindows.Core;

namespace MusicoWindows.Controls;

public partial class ArtistAvatar : UserControl
{
    private static readonly BitmapLruCache AvatarImageCache = new(capacity: 400);
    private CancellationTokenSource? _decodeCts;
    private bool _suppressRefresh;

    public static readonly DependencyProperty ArtworkCacheProperty =
        DependencyProperty.Register(nameof(ArtworkCache), typeof(ArtworkCache), typeof(ArtistAvatar),
            new PropertyMetadata(null, OnSourceChanged));

    public static readonly DependencyProperty ArtworkKeyProperty =
        DependencyProperty.Register(nameof(ArtworkKey), typeof(string), typeof(ArtistAvatar),
            new PropertyMetadata(null, OnSourceChanged));

    public static readonly DependencyProperty DisplayArtistProperty =
        DependencyProperty.Register(nameof(DisplayArtist), typeof(string), typeof(ArtistAvatar),
            new PropertyMetadata(string.Empty, OnSourceChanged));

    public static readonly DependencyProperty DecodeSizeProperty =
        DependencyProperty.Register(nameof(DecodeSize), typeof(int), typeof(ArtistAvatar),
            new PropertyMetadata(96, OnSourceChanged));

    public ArtistAvatar()
    {
        InitializeComponent();
        SizeChanged += (_, _) => UpdateMonogramFontSize();
        Unloaded += (_, _) => CancelPendingDecode();
    }

    public ArtworkCache? ArtworkCache
    {
        get => (ArtworkCache?)GetValue(ArtworkCacheProperty);
        set => SetValue(ArtworkCacheProperty, value);
    }

    public string? ArtworkKey
    {
        get => (string?)GetValue(ArtworkKeyProperty);
        set => SetValue(ArtworkKeyProperty, value);
    }

    public string DisplayArtist
    {
        get => (string)GetValue(DisplayArtistProperty);
        set => SetValue(DisplayArtistProperty, value);
    }

    public int DecodeSize
    {
        get => (int)GetValue(DecodeSizeProperty);
        set => SetValue(DecodeSizeProperty, value);
    }

    private static void OnSourceChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is ArtistAvatar avatar && !avatar._suppressRefresh)
        {
            avatar.Refresh();
        }
    }

    public void SetSource(ArtworkCache? cache, string? artworkKey, string displayArtist, int decodeSize = 96)
    {
        _suppressRefresh = true;
        try
        {
            ArtworkCache = cache;
            DecodeSize = decodeSize;
            DisplayArtist = displayArtist;
            ArtworkKey = artworkKey;
        }
        finally
        {
            _suppressRefresh = false;
        }
        Refresh();
    }

    private void CancelPendingDecode()
    {
        var cts = _decodeCts;
        _decodeCts = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { /* ignore */ }
            cts.Dispose();
        }
    }

    private void Refresh()
    {
        CancelPendingDecode();
        UpdateMonogramFontSize();

        string artistLabel = DisplayArtist ?? string.Empty;
        string? key = ArtworkKey;
        var cache = ArtworkCache;
        int bucket = DecodeSize <= 96 ? 96 : DecodeSize <= 240 ? 240 : 600;

        if (!string.IsNullOrWhiteSpace(key) && cache is not null)
        {
            string cacheKey = $"{key}:{bucket}";
            if (AvatarImageCache.TryGet(cacheKey, out var cached) && cached is not null)
            {
                ApplyBitmap(cached);
                return;
            }

            ApplyMonogram(artistLabel);
            var cts = new CancellationTokenSource();
            _decodeCts = cts;
            _ = LoadAvatarBitmapAsync(cache, key, bucket, cacheKey, cts.Token);
            return;
        }

        ApplyMonogram(artistLabel);
    }

    private async Task LoadAvatarBitmapAsync(
        ArtworkCache cache,
        string key,
        int bucket,
        string cacheKey,
        CancellationToken ct)
    {
        BitmapImage? decoded = null;
        try
        {
            decoded = await Task.Run(() => DecodeBitmap(cache, key, bucket, ct), ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch
        {
            decoded = null;
        }

        if (ct.IsCancellationRequested || decoded is null) return;

        AvatarImageCache.Set(cacheKey, decoded);
        await Dispatcher.InvokeAsync(() =>
        {
            if (ct.IsCancellationRequested) return;
            int currentBucket = DecodeSize <= 96 ? 96 : DecodeSize <= 240 ? 240 : 600;
            if (!string.Equals(ArtworkKey, key, StringComparison.Ordinal) || currentBucket != bucket) return;
            ApplyBitmap(decoded);
        }, DispatcherPriority.Background);
    }

    private static BitmapImage? DecodeBitmap(ArtworkCache cache, string key, int bucket, CancellationToken ct)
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

    private void ApplyBitmap(BitmapImage bitmap)
    {
        var brush = new ImageBrush(bitmap)
        {
            Stretch = Stretch.UniformToFill
        };
        brush.Freeze();
        AvatarEllipse.Fill = brush;
        AvatarEllipse.SetResourceReference(System.Windows.Shapes.Shape.StrokeProperty, "ControlBorderBrush");
        MonogramText.Visibility = Visibility.Collapsed;
    }

    private void ApplyMonogram(string displayArtist)
    {
        AvatarEllipse.SetResourceReference(System.Windows.Shapes.Shape.FillProperty, "AccentSubtleBrush");
        AvatarEllipse.SetResourceReference(System.Windows.Shapes.Shape.StrokeProperty, "AccentBrush");
        MonogramText.Text = ExtractMonogram(displayArtist);
        MonogramText.Visibility = Visibility.Visible;
    }

    private void UpdateMonogramFontSize()
    {
        double basis = !double.IsNaN(Width) && Width > 0 ? Width : ActualWidth;
        if (basis > 0)
        {
            MonogramText.FontSize = Math.Max(11, basis * 0.40);
        }
    }

    private static string ExtractMonogram(string displayArtist)
    {
        if (string.IsNullOrWhiteSpace(displayArtist)) return "?";
        string trimmed = displayArtist.Trim();
        var enumerator = StringInfo.GetTextElementEnumerator(trimmed);
        if (enumerator.MoveNext())
        {
            return enumerator.GetTextElement().ToUpperInvariant();
        }
        return "?";
    }
}
