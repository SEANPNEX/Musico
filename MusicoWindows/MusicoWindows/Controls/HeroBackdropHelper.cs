using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using MusicoWindows.Core;

namespace MusicoWindows.Controls;

/// <summary>
/// Loads a blurred artwork wash for hero headers in album, artist, and playlist detail views.
/// Decodes off the UI thread with a shared bounded LRU cache and per-target cancellation.
/// </summary>
public static class HeroBackdropHelper
{
    private const int HeroDecodeWidth = 240;
    private static readonly BitmapLruCache HeroCache = new(capacity: 64, maxBytes: 16L * 1024 * 1024);
    private static readonly ConditionalWeakTable<Image, CancellationTokenSource> PendingLoads = new();

    public static void ApplyArtworkWash(Image target, ArtworkCache? cache, string? artworkKey, double blurRadius = 30.0)
    {
        if (target is null) return;

        CancelPending(target);

        if (string.IsNullOrWhiteSpace(artworkKey) || cache is null)
        {
            ClearTarget(target);
            return;
        }

        string cacheKey = $"{artworkKey}:{HeroDecodeWidth}";
        if (HeroCache.TryGet(cacheKey, out var cached) && cached is not null)
        {
            ApplyBitmap(target, cached, blurRadius);
            return;
        }

        var cts = new CancellationTokenSource();
        PendingLoads.AddOrUpdate(target, cts);
        _ = LoadAndApplyAsync(target, cache, artworkKey, cacheKey, blurRadius, cts);
    }

    private static void CancelPending(Image target)
    {
        if (PendingLoads.TryGetValue(target, out var existing))
        {
            PendingLoads.Remove(target);
            try { existing.Cancel(); } catch { /* ignore */ }
            existing.Dispose();
        }
    }

    private static async Task LoadAndApplyAsync(
        Image target,
        ArtworkCache cache,
        string artworkKey,
        string cacheKey,
        double blurRadius,
        CancellationTokenSource cts)
    {
        CancellationToken ct = cts.Token;
        BitmapImage? decoded = null;
        try
        {
            decoded = await Task.Run(() => DecodeBitmap(cache, artworkKey, ct), ct).ConfigureAwait(false);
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
            HeroCache.Set(cacheKey, decoded);
        }

        try
        {
            await target.Dispatcher.InvokeAsync(() =>
            {
                if (ct.IsCancellationRequested) return;
                if (!PendingLoads.TryGetValue(target, out var current) || !ReferenceEquals(current, cts))
                    return;

                if (decoded is not null)
                {
                    ApplyBitmap(target, decoded, blurRadius);
                }
                else
                {
                    ClearTarget(target);
                }
            }, DispatcherPriority.Background);
        }
        catch (TaskCanceledException)
        {
            // Dispatcher shutting down.
        }
    }

    private static BitmapImage? DecodeBitmap(ArtworkCache cache, string artworkKey, CancellationToken ct)
    {
        if (ct.IsCancellationRequested) return null;
        string? path = cache.GetImagePath(artworkKey);
        if (string.IsNullOrEmpty(path) || !File.Exists(path)) return null;

        try
        {
            var bitmap = new BitmapImage();
            bitmap.BeginInit();
            bitmap.UriSource = new Uri(path, UriKind.Absolute);
            bitmap.CacheOption = BitmapCacheOption.OnLoad;
            bitmap.DecodePixelWidth = HeroDecodeWidth;
            bitmap.EndInit();
            bitmap.Freeze();
            return bitmap;
        }
        catch
        {
            return null;
        }
    }

    private static void ApplyBitmap(Image target, BitmapImage bitmap, double blurRadius)
    {
        target.Source = bitmap;
        target.Effect = new BlurEffect
        {
            Radius = blurRadius,
            KernelType = KernelType.Gaussian
        };
        target.Visibility = Visibility.Visible;
    }

    private static void ClearTarget(Image target)
    {
        target.Source = null;
        target.Effect = null;
        target.Visibility = Visibility.Collapsed;
    }
}
