using System;
using System.ComponentModel;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using MusicoWindows.Cloud;
using MusicoWindows.Converters;
using MusicoWindows.Core;
using MusicoWindows.Localization;
using MusicoWindows.Models;
using MusicoWindows.Stores;
using MusicoWindows.Theme;
using MusicoWindows.Views;

namespace MusicoWindows.Controls;

public partial class FullPlayerView : UserControl
{
    private ViewContext? _ctx;
    private bool _isScrubbing;
    private bool? _lastIsPlaying;
    private string? _lastTrackId;
    private string? _ambientArtworkSignature;
    private CancellationTokenSource? _ambientCts;
    private CancellationTokenSource? _customBgCts;
    private string? _cachedCustomBgPath;
    private DateTime _cachedCustomBgWriteUtc;
    private bool _customBgDirty = true;
    private bool _isShowingLyricsPivot = true;
    private bool _isTwoColumn = true;
    private bool _compactRightPaneOpen;

    public event Action? CloseRequested;
    public event Action? OpenEqualizerRequested;
    public event Action? OpenSleepTimerRequested;
    public event Action<Track>? SearchOnlineLyricsRequested;
    public event Action<string, string>? ErrorOccurred;
    public event Action<string, string>? InfoOccurred;

    public FullPlayerView()
    {
        InitializeComponent();
        EmbeddedLyrics.SearchOnlineRequested += track => SearchOnlineLyricsRequested?.Invoke(track);
        EmbeddedLyrics.ErrorOccurred += (title, msg) => ErrorOccurred?.Invoke(title, msg);
        EmbeddedLyrics.InfoOccurred += (title, msg) => InfoOccurred?.Invoke(title, msg);
        LocalizationManager.LanguageChanged += _ =>
        {
            if (IsVisible) RefreshAll();
        };
        ThemeManager.AppearanceChanged += _ => Dispatcher.BeginInvoke(() =>
        {
            if (!IsVisible)
            {
                _customBgDirty = true;
                return;
            }
            RefreshCustomBackgroundLayer();
            ApplyResponsiveLayout(ActualWidth);
        });
        Loaded += (_, _) => ApplyResponsiveLayout(ActualWidth);
        Unloaded += (_, _) =>
        {
            CancelPendingAmbientDecode();
            CancelPendingCustomBgDecode();
        };
        SizeChanged += (_, _) => ApplyResponsiveLayout(ActualWidth);
    }

    public bool IsOpen => Visibility == Visibility.Visible;

    public void Initialize(ViewContext ctx)
    {
        if (_ctx != null)
        {
            _ctx.Services.Player.PropertyChanged -= OnPlayerChanged;
            _ctx.Services.Queues.PropertyChanged -= OnQueueChanged;
            _ctx.Services.Library.PropertyChanged -= OnLibraryChanged;
        }

        _ctx = ctx;
        _ctx.Services.Player.PropertyChanged += OnPlayerChanged;
        _ctx.Services.Queues.PropertyChanged += OnQueueChanged;
        _ctx.Services.Library.PropertyChanged += OnLibraryChanged;

        EmbeddedLyrics.Initialize(ctx.Services);
        EmbeddedQueues.Bind(ctx);
        if (IsVisible)
        {
            RefreshAll();
            RefreshCustomBackgroundLayer();
        }
    }

    public void Show()
    {
        _compactRightPaneOpen = false;
        Visibility = Visibility.Visible;
        ApplyResponsiveLayout(ActualWidth);
        if (_customBgDirty || CustomBackdropImage.Source is null)
        {
            _customBgDirty = false;
            RefreshCustomBackgroundLayer();
        }
        RefreshAll();
        Win10Animations.AnimateModalOpen(BackdropGrid, PlayerCard);
    }

    public void Close()
    {
        _compactRightPaneOpen = false;
        Visibility = Visibility.Collapsed;
        CloseRequested?.Invoke();
    }

    public bool HandleEscape()
    {
        if (!IsOpen) return false;
        if (!_isTwoColumn && _compactRightPaneOpen)
        {
            _compactRightPaneOpen = false;
            ApplyResponsiveLayout(ActualWidth);
            return true;
        }
        Close();
        return true;
    }

    private void ApplyResponsiveLayout(double width)
    {
        double resolvedWidth = width > 0 ? width : WindowStateData.DefaultWidth;
        FullPlayerLayoutState state = ResponsiveLayout.ResolveFullPlayer(resolvedWidth);
        if (state.IsTwoColumn && !_isTwoColumn)
        {
            _compactRightPaneOpen = false;
        }
        _isTwoColumn = state.IsTwoColumn;

        LeftColumnGrid.Margin = new Thickness(state.ColumnHorizontalMargin, 20, state.ColumnHorizontalMargin, 20);

        if (state.IsTwoColumn)
        {
            LeftColDef.Width = new GridLength(1, GridUnitType.Star);
            DividerColDef.Width = new GridLength(1, GridUnitType.Pixel);
            RightColDef.Width = new GridLength(1, GridUnitType.Star);

            Grid.SetColumn(LeftColumnGrid, 0);
            Grid.SetColumnSpan(LeftColumnGrid, 1);
            LeftColumnGrid.IsHitTestVisible = true;

            VerticalDivider.Visibility = Visibility.Visible;

            Grid.SetColumn(RightColumnGrid, 2);
            Grid.SetColumnSpan(RightColumnGrid, 1);
            Panel.SetZIndex(RightColumnGrid, 0);
            RightColumnGrid.Background = Brushes.Transparent;
            RightColumnGrid.Visibility = Visibility.Visible;

            CompactQueueButton.Visibility = Visibility.Collapsed;
            CompactLyricsButton.Visibility = Visibility.Collapsed;
            CompactPaneCloseButton.Visibility = Visibility.Collapsed;
        }
        else
        {
            LeftColDef.Width = new GridLength(1, GridUnitType.Star);
            DividerColDef.Width = new GridLength(0, GridUnitType.Pixel);
            RightColDef.Width = new GridLength(0, GridUnitType.Pixel);

            Grid.SetColumn(LeftColumnGrid, 0);
            Grid.SetColumnSpan(LeftColumnGrid, 3);
            LeftColumnGrid.IsHitTestVisible = !_compactRightPaneOpen;

            VerticalDivider.Visibility = Visibility.Collapsed;
            CompactQueueButton.Visibility = Visibility.Visible;
            CompactLyricsButton.Visibility = Visibility.Visible;

            if (_compactRightPaneOpen)
            {
                Grid.SetColumn(RightColumnGrid, 0);
                Grid.SetColumnSpan(RightColumnGrid, 3);
                Panel.SetZIndex(RightColumnGrid, 5);
                RightColumnGrid.Background = CreateCompactOverlayBrush();
                RightColumnGrid.Visibility = Visibility.Visible;
                CompactPaneCloseButton.Visibility = Visibility.Visible;
            }
            else
            {
                RightColumnGrid.Visibility = Visibility.Collapsed;
                CompactPaneCloseButton.Visibility = Visibility.Collapsed;
            }
        }
    }

    private static SolidColorBrush CreateCompactOverlayBrush()
    {
        ThemePalette? palette = ThemeManager.CurrentPalette;
        RgbColor baseColor = palette is not null
            ? new RgbColor(palette.ContentBackground.R, palette.ContentBackground.G, palette.ContentBackground.B)
            : (ThemeManager.IsDark ? new RgbColor(0x14, 0x14, 0x14) : new RgbColor(0xF2, 0xF2, 0xF2));
        var brush = new SolidColorBrush(Color.FromArgb(0xD8, baseColor.R, baseColor.G, baseColor.B));
        brush.Freeze();
        return brush;
    }

    private void OnPlayerChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!IsVisible) return;
        if (e.PropertyName is nameof(PlayerController.CurrentTimeSeconds) or nameof(PlayerController.DurationSeconds))
        {
            UpdateProgress();
            return;
        }
        if (e.PropertyName is nameof(PlayerController.CurrentTrack)
            or nameof(PlayerController.IsPlaying)
            or nameof(PlayerController.CurrentTrackAvailableQualities)
            or nameof(PlayerController.CurrentQualityLabel)
            or nameof(PlayerController.CurrentQualityId)
            or nameof(PlayerController.Eq)
            or nameof(PlayerController.SleepState)
            or null)
        {
            RefreshAll();
        }
    }

    private void OnQueueChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!IsVisible) return;
        RefreshAll();
    }

    private void OnLibraryChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!IsVisible) return;
        if (e.PropertyName == nameof(LibraryStore.Favourites)) RefreshAll();
    }

    private void UpdateProgress()
    {
        if (_ctx is null || _isScrubbing) return;
        var player = _ctx.Services.Player;
        bool hasTrack = player.CurrentTrack != null;
        double duration = Math.Max(player.DurationSeconds, 1);
        double current = Math.Clamp(player.CurrentTimeSeconds, 0, duration);
        ScrubberSlider.Maximum = duration;
        ScrubberSlider.Value = hasTrack ? current : 0;
        UpdateTimeLabels(hasTrack ? current : 0, hasTrack ? player.DurationSeconds : 0);
    }

    private void RefreshAll()
    {
        if (_ctx is null) return;
        var services = _ctx.Services;
        var player = services.Player;
        var track = player.CurrentTrack;
        var queue = services.Queues.Active;

        CoverArt.SetSource(services.Library.Artwork, track?.ArtworkKey, 600, track?.RemoteArtworkUrl, services.Thumbnails);
        UpdateAmbientBackdrop(services, track);
        if (!string.Equals(_lastTrackId, track?.Id, StringComparison.Ordinal))
        {
            _lastTrackId = track?.Id;
            if (IsOpen)
            {
                Win10Animations.AnimateFadeIn(CoverArt, 0.35, 220);
            }
        }
        if (_lastIsPlaying != player.IsPlaying)
        {
            _lastIsPlaying = player.IsPlaying;
            Win10Animations.AnimateScale(CoverArt, player.IsPlaying ? 1.0 : 0.94, 260);
        }

        TitleText.Text = track?.Title ?? L.Get("FullPlayer_NothingPlaying");
        MetaText.Text = track != null
            ? $"{L.DisplayArtist(track.Artist)} — {L.DisplayAlbum(track.Album)}"
            : L.Get("PlayerBar_PickSong");

        bool hasTrack = track != null;
        SongInfoButton.IsEnabled = hasTrack;
        FavouriteButton.IsEnabled = hasTrack && !track!.IsEphemeral;
        ShuffleButton.IsEnabled = hasTrack;
        PrevButton.IsEnabled = hasTrack;
        PlayPauseButton.IsEnabled = hasTrack;
        NextButton.IsEnabled = hasTrack;
        RepeatButton.IsEnabled = hasTrack;
        ScrubberSlider.IsEnabled = hasTrack;

        var qualities = player.CurrentTrackAvailableQualities;
        bool showQuality = hasTrack && qualities.Count > 0;
        QualityButton.Visibility = showQuality ? Visibility.Visible : Visibility.Collapsed;
        if (showQuality)
        {
            QualityButtonText.Text = !string.IsNullOrWhiteSpace(player.CurrentQualityLabel)
                ? player.CurrentQualityLabel
                : L.Get("Quality_Select");
        }

        bool isFav = track != null && services.Library.IsFavourite(track.Id);
        FavouriteButton.Content = isFav ? "\uEB52" : "\uEB51";
        FavouriteButton.SetResourceReference(ForegroundProperty, isFav ? "AccentBrush" : "TextSecondaryBrush");

        PlayPauseButton.Content = player.IsPlaying ? "\uE769" : "\uE768";

        UpdateProgress();

        ShuffleButton.SetResourceReference(ForegroundProperty, queue.Shuffle ? "AccentBrush" : "TextSecondaryBrush");
        RepeatButton.Content = queue.RepeatMode == RepeatMode.One ? "\uE8ED" : "\uE8EE";
        RepeatButton.SetResourceReference(ForegroundProperty, queue.RepeatMode == RepeatMode.Off ? "TextSecondaryBrush" : "AccentBrush");

        if (queue.CurrentIndex is int idx && queue.TrackIds.Count > 0)
        {
            QueuePositionText.Text = L.Format("FullPlayer_QueuePosition", queue.Name, idx + 1, queue.TrackIds.Count);
        }
        else
        {
            QueuePositionText.Text = queue.Name;
        }

        EqButton.SetResourceReference(ForegroundProperty, player.Eq.Enabled ? "AccentBrush" : "TextPrimaryBrush");
        SleepButton.SetResourceReference(ForegroundProperty, player.SleepState.Kind != SleepModeKind.Off ? "AccentBrush" : "TextPrimaryBrush");
    }

    private void UpdateTimeLabels(double current, double total)
    {
        ElapsedText.Text = TimeFormatter.Format(current);
        RemainingText.Text = "-" + TimeFormatter.Format(Math.Max(total - current, 0));
    }

    private void Close_Click(object sender, RoutedEventArgs e) => Close();

    private void Artwork_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        LyricsPivotTab.IsChecked = true;
        if (!_isTwoColumn)
        {
            _compactRightPaneOpen = true;
            ApplyResponsiveLayout(ActualWidth);
        }
    }

    private void CompactQueue_Click(object sender, RoutedEventArgs e)
    {
        if (_compactRightPaneOpen && QueuePivotTab.IsChecked == true)
        {
            _compactRightPaneOpen = false;
        }
        else
        {
            QueuePivotTab.IsChecked = true;
            _compactRightPaneOpen = true;
        }
        ApplyResponsiveLayout(ActualWidth);
    }

    private void CompactLyrics_Click(object sender, RoutedEventArgs e)
    {
        if (_compactRightPaneOpen && LyricsPivotTab.IsChecked == true)
        {
            _compactRightPaneOpen = false;
        }
        else
        {
            LyricsPivotTab.IsChecked = true;
            _compactRightPaneOpen = true;
        }
        ApplyResponsiveLayout(ActualWidth);
    }

    private void CompactPaneClose_Click(object sender, RoutedEventArgs e)
    {
        _compactRightPaneOpen = false;
        ApplyResponsiveLayout(ActualWidth);
    }
    private void SongInfo_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx?.Services.Player.CurrentTrack is { } track)
            _ctx.OpenSongInfo?.Invoke(track);
    }

    private void Quality_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        var player = _ctx.Services.Player;
        var qualities = player.CurrentTrackAvailableQualities;
        if (qualities.Count == 0) return;

        string? currentId = player.CurrentQualityId;
        var menu = new ContextMenu();
        foreach (var opt in qualities)
        {
            string label = !string.IsNullOrWhiteSpace(opt.Badge)
                ? $"{opt.Label} ({opt.Badge})"
                : opt.Label;
            bool isCurrent = string.Equals(opt.Id, currentId, StringComparison.OrdinalIgnoreCase);
            string qualityId = opt.Id;
            menu.Items.Add(TrackMenuHelper.CreateItem(
                label,
                isCurrent ? "\uE73E" : null,
                () => _ = SwitchTrackQualityAsync(qualityId)));
        }

        menu.PlacementTarget = QualityButton;
        menu.IsOpen = true;
    }

    private async System.Threading.Tasks.Task SwitchTrackQualityAsync(string qualityId)
    {
        if (_ctx is null) return;
        try
        {
            bool switched = await _ctx.Services.Player.SwitchCurrentTrackQualityAsync(qualityId);
            if (!switched && _ctx.Services.Player.ErrorMessage is { Length: > 0 } err)
            {
                ErrorOccurred?.Invoke(L.Get("Quality_SwitchFailedTitle"), err);
            }
        }
        catch (Exception ex)
        {
            ErrorOccurred?.Invoke(L.Get("Quality_SwitchFailedTitle"), ex.Message);
        }
    }

    private void TrackInfo_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx?.Services.Player.CurrentTrack is not { } track) return;
        var menu = TrackMenuHelper.BuildTrackMenu(
            _ctx.Services,
            [track.Id],
            track.IsEphemeral ? null : track.Id,
            _ctx.OpenTextPrompt,
            null,
            _ctx.OpenSaveCloudTrack,
            _ctx.OpenSongInfo,
            explicitTrack: track);
        menu.PlacementTarget = TrackInfoBar;
        menu.IsOpen = true;
        e.Handled = true;
    }

    private void Favourite_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx?.Services.Player.CurrentTrack is { IsEphemeral: false } track)
            _ctx.Services.Library.ToggleFavourite(track.Id);
    }

    private void Shuffle_Click(object sender, RoutedEventArgs e) => _ctx?.Services.Player.ToggleShuffle();
    private void Prev_Click(object sender, RoutedEventArgs e) => _ctx?.Services.Player.Previous();
    private void PlayPause_Click(object sender, RoutedEventArgs e) => _ctx?.Services.Player.TogglePlayPause();
    private void Next_Click(object sender, RoutedEventArgs e) => _ctx?.Services.Player.Next();
    private void Repeat_Click(object sender, RoutedEventArgs e) => _ctx?.Services.Player.CycleRepeat();
    private void Eq_Click(object sender, RoutedEventArgs e) => OpenEqualizerRequested?.Invoke();
    private void Sleep_Click(object sender, RoutedEventArgs e) => OpenSleepTimerRequested?.Invoke();

    private void PivotTab_Checked(object sender, RoutedEventArgs e)
    {
        if (EmbeddedLyrics is null || EmbeddedQueues is null) return;
        bool showLyrics = LyricsPivotTab.IsChecked == true;
        if (showLyrics == _isShowingLyricsPivot)
        {
            EmbeddedLyrics.Visibility = showLyrics ? Visibility.Visible : Visibility.Collapsed;
            EmbeddedQueues.Visibility = showLyrics ? Visibility.Collapsed : Visibility.Visible;
            return;
        }

        _isShowingLyricsPivot = showLyrics;
        UIElement incoming = showLyrics ? EmbeddedLyrics : EmbeddedQueues;
        UIElement outgoing = showLyrics ? EmbeddedQueues : EmbeddedLyrics;
        outgoing.Visibility = Visibility.Collapsed;
        incoming.Visibility = Visibility.Visible;

        double slideOffset = showLyrics ? -14.0 : 14.0;
        Win10Animations.AnimatePivotSwitch(incoming, slideOffset, 240);
    }

    private void Scrubber_PreviewMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        _isScrubbing = true;
        ScrubberSlider.Tag = "Scrubbing";
        ElapsedText.SetResourceReference(TextBlock.ForegroundProperty, "AccentBrush");
        ElapsedText.FontWeight = FontWeights.SemiBold;
    }

    private void Scrubber_PreviewMouseLeftButtonUp(object sender, MouseButtonEventArgs e) => FinishScrub();
    private void Scrubber_LostMouseCapture(object sender, MouseEventArgs e) => FinishScrub();

    private void FinishScrub()
    {
        if (!_isScrubbing) return;
        _isScrubbing = false;
        ScrubberSlider.Tag = null;
        ElapsedText.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
        ElapsedText.FontWeight = FontWeights.Normal;
        _ctx?.Services.Player.Seek(ScrubberSlider.Value);
    }

    private void CancelPendingAmbientDecode()
    {
        var cts = _ambientCts;
        _ambientCts = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { /* ignore */ }
            cts.Dispose();
        }
    }

    private void CancelPendingCustomBgDecode()
    {
        var cts = _customBgCts;
        _customBgCts = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { /* ignore */ }
            cts.Dispose();
        }
    }

    private void UpdateAmbientBackdrop(AppServices services, Track? track)
    {
        string sig = track is null
            ? string.Empty
            : $"{track.Id}|{track.ArtworkKey}|{track.RemoteArtworkUrl}";
        if (string.Equals(_ambientArtworkSignature, sig, StringComparison.Ordinal))
            return;
        _ambientArtworkSignature = sig;

        CancelPendingAmbientDecode();

        if (track is null)
        {
            AmbientBackdropImage.Source = null;
            AmbientBackdropHost.Visibility = Visibility.Collapsed;
            return;
        }

        if (!string.IsNullOrWhiteSpace(track.ArtworkKey))
        {
            var cts = new CancellationTokenSource();
            _ambientCts = cts;
            _ = LoadAmbientLocalOrRemoteAsync(services, track.ArtworkKey, track.RemoteArtworkUrl, sig, cts.Token);
            return;
        }

        if (CloudThumbnailCache.IsAllowedHttpsUrl(track.RemoteArtworkUrl))
        {
            string remoteUrl = track.RemoteArtworkUrl!.Trim();
            if (services.Thumbnails.TryGetBitmap(remoteUrl, 240, out var cached) && cached is not null)
            {
                ShowAmbientBitmap(cached);
                return;
            }

            var cts = new CancellationTokenSource();
            _ambientCts = cts;
            _ = LoadAmbientRemoteAsync(services.Thumbnails, remoteUrl, sig, cts.Token);
            return;
        }

        AmbientBackdropImage.Source = null;
        AmbientBackdropHost.Visibility = Visibility.Collapsed;
    }

    private async Task LoadAmbientLocalOrRemoteAsync(
        AppServices services,
        string artworkKey,
        string? remoteArtworkUrl,
        string expectedSig,
        CancellationToken ct)
    {
        BitmapImage? decoded = null;
        try
        {
            decoded = await Task.Run(() => DecodeLocalAmbientBitmap(services.Library.Artwork, artworkKey, ct), ct)
                .ConfigureAwait(false);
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
            try
            {
                await Dispatcher.InvokeAsync(() =>
                {
                    if (ct.IsCancellationRequested) return;
                    if (!string.Equals(_ambientArtworkSignature, expectedSig, StringComparison.Ordinal)) return;
                    ShowAmbientBitmap(decoded);
                }, DispatcherPriority.Background);
            }
            catch (OperationCanceledException)
            {
                // Dispatcher shutting down.
            }
            return;
        }

        if (CloudThumbnailCache.IsAllowedHttpsUrl(remoteArtworkUrl))
        {
            string remoteUrl = remoteArtworkUrl!.Trim();
            await LoadAmbientRemoteAsync(services.Thumbnails, remoteUrl, expectedSig, ct).ConfigureAwait(false);
            return;
        }

        try
        {
            await Dispatcher.InvokeAsync(() =>
            {
                if (ct.IsCancellationRequested) return;
                if (!string.Equals(_ambientArtworkSignature, expectedSig, StringComparison.Ordinal)) return;
                AmbientBackdropImage.Source = null;
                AmbientBackdropHost.Visibility = Visibility.Collapsed;
            }, DispatcherPriority.Background);
        }
        catch (OperationCanceledException)
        {
            // Dispatcher shutting down.
        }
    }

    private static BitmapImage? DecodeLocalAmbientBitmap(ArtworkCache cache, string artworkKey, CancellationToken ct)
    {
        if (ct.IsCancellationRequested) return null;
        string? path = cache.GetImagePath(artworkKey);
        if (string.IsNullOrEmpty(path) || !File.Exists(path)) return null;

        try
        {
            var bmp = new BitmapImage();
            bmp.BeginInit();
            bmp.UriSource = new Uri(path, UriKind.Absolute);
            bmp.CacheOption = BitmapCacheOption.OnLoad;
            bmp.DecodePixelWidth = 240;
            bmp.EndInit();
            bmp.Freeze();
            return bmp;
        }
        catch
        {
            return null;
        }
    }

    private async Task LoadAmbientRemoteAsync(
        CloudThumbnailCache cache,
        string url,
        string expectedSig,
        CancellationToken ct)
    {
        try
        {
            var bmp = await cache.GetBitmapAsync(url, 240, ct).ConfigureAwait(false);
            if (ct.IsCancellationRequested || bmp is null) return;
            await Dispatcher.InvokeAsync(() =>
            {
                if (ct.IsCancellationRequested) return;
                if (!string.Equals(_ambientArtworkSignature, expectedSig, StringComparison.Ordinal)) return;
                ShowAmbientBitmap(bmp);
            }, DispatcherPriority.Background);
        }
        catch
        {
            // Ignore remote ambient artwork errors.
        }
    }

    private void ShowAmbientBitmap(BitmapImage bmp)
    {
        AmbientBackdropImage.Source = bmp;
        AmbientBackdropHost.Visibility = Visibility.Visible;
        Win10Animations.AnimateFadeIn(AmbientBackdropImage, 0.0, 280);
    }

    private void RefreshCustomBackgroundLayer()
    {
        AppearanceSettings settings = ThemeManager.CurrentSettings;
        string? imagePath = ThemeManager.ResolveBackgroundImagePath();
        if (string.IsNullOrWhiteSpace(imagePath))
        {
            CancelPendingCustomBgDecode();
            _cachedCustomBgPath = null;
            CustomBackdropImage.Source = null;
            CustomBackdropImage.Visibility = Visibility.Collapsed;
            CustomBackdropScrim.Visibility = Visibility.Collapsed;
            return;
        }

        if (string.Equals(_cachedCustomBgPath, imagePath, StringComparison.OrdinalIgnoreCase) &&
            CustomBackdropImage.Source is not null)
        {
            ApplyCustomBackgroundVisuals(settings);
        }

        CancelPendingCustomBgDecode();
        var cts = new CancellationTokenSource();
        _customBgCts = cts;
        string? knownPath = _cachedCustomBgPath;
        DateTime knownWriteUtc = _cachedCustomBgWriteUtc;
        bool hasSource = CustomBackdropImage.Source is not null;
        _ = DecodeCustomBackgroundAsync(imagePath, knownPath, knownWriteUtc, hasSource, cts.Token);
    }

    private async Task DecodeCustomBackgroundAsync(
        string imagePath,
        string? knownPath,
        DateTime knownWriteUtc,
        bool hasSource,
        CancellationToken ct)
    {
        (bool exists, bool changed, DateTime writeUtc, BitmapImage? bitmap) result;
        try
        {
            result = await Task.Run(() =>
            {
                if (ct.IsCancellationRequested || !File.Exists(imagePath))
                    return (false, false, default(DateTime), (BitmapImage?)null);

                DateTime writeUtc = File.GetLastWriteTimeUtc(imagePath);
                if (hasSource &&
                    string.Equals(knownPath, imagePath, StringComparison.OrdinalIgnoreCase) &&
                    knownWriteUtc == writeUtc)
                {
                    return (true, false, writeUtc, (BitmapImage?)null);
                }

                byte[] bytes = File.ReadAllBytes(imagePath);
                if (ct.IsCancellationRequested)
                    return (true, false, writeUtc, (BitmapImage?)null);

                using var ms = new MemoryStream(bytes);
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.StreamSource = ms;
                bmp.EndInit();
                bmp.Freeze();
                return (true, true, writeUtc, (BitmapImage?)bmp);
            }, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch
        {
            result = (false, false, default, null);
        }

        if (ct.IsCancellationRequested) return;

        try
        {
            await Dispatcher.InvokeAsync(() =>
            {
                if (ct.IsCancellationRequested) return;
                if (!result.exists)
                {
                    _cachedCustomBgPath = null;
                    CustomBackdropImage.Source = null;
                    CustomBackdropImage.Visibility = Visibility.Collapsed;
                    CustomBackdropScrim.Visibility = Visibility.Collapsed;
                    return;
                }

                if (result.changed && result.bitmap is not null)
                {
                    CustomBackdropImage.Source = result.bitmap;
                    _cachedCustomBgPath = imagePath;
                    _cachedCustomBgWriteUtc = result.writeUtc;
                }

                if (CustomBackdropImage.Source is not null)
                {
                    ApplyCustomBackgroundVisuals(ThemeManager.CurrentSettings);
                }
            }, DispatcherPriority.Background);
        }
        catch (OperationCanceledException)
        {
            // Dispatcher shutting down.
        }
    }

    private void ApplyCustomBackgroundVisuals(AppearanceSettings settings)
    {
        CustomBackdropImage.Opacity = settings.BackgroundImageOpacity;
        CustomBackdropImage.Effect = settings.BackgroundImageBlur > 0.05
            ? new BlurEffect
            {
                Radius = settings.BackgroundImageBlur,
                KernelType = KernelType.Gaussian
            }
            : null;
        CustomBackdropImage.Visibility = Visibility.Visible;

        ThemePalette? palette = ThemeManager.CurrentPalette;
        RgbColor scrimBase = palette is not null
            ? new RgbColor(palette.ContentBackground.R, palette.ContentBackground.G, palette.ContentBackground.B)
            : (ThemeManager.IsDark ? new RgbColor(0x14, 0x14, 0x14) : new RgbColor(0xF2, 0xF2, 0xF2));
        byte scrimAlpha = ColorMath.ComputeBackgroundScrimAlpha(settings);

        var scrimBrush = new SolidColorBrush(Color.FromArgb(scrimAlpha, scrimBase.R, scrimBase.G, scrimBase.B));
        scrimBrush.Freeze();
        CustomBackdropScrim.Background = scrimBrush;
        CustomBackdropScrim.Visibility = Visibility.Visible;
    }

    private void Scrubber_ValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_isScrubbing && _ctx is not null)
            UpdateTimeLabels(e.NewValue, _ctx.Services.Player.DurationSeconds);
    }
}
