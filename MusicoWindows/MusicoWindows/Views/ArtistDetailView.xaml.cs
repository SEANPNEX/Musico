using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using MusicoWindows.Cloud;
using MusicoWindows.Controls;
using MusicoWindows.Converters;
using MusicoWindows.Core;
using MusicoWindows.Localization;
using MusicoWindows.Models;
using MusicoWindows.Stores;

namespace MusicoWindows.Views;

public sealed class ArtistTrackRowItem : INotifyPropertyChanged
{
    private bool _isCurrent;
    private bool _isPlaying;
    private Brush _rowBackground = Brushes.Transparent;
    private Brush _titleBrush = Brushes.White;

    public required int Index { get; init; }
    public required Track Track { get; init; }
    public required string Title { get; init; }
    public required string Subtitle { get; init; }
    public required string DurationText { get; init; }
    public ArtworkCache? ArtworkCache { get; init; }
    public string? ArtworkKey { get; init; }
    public CloudThumbnailCache? ThumbnailCache { get; init; }
    public string? RemoteArtworkUrl { get; init; }
    public required bool IsAvailable { get; init; }

    public double RowOpacity => IsAvailable ? 1.0 : 0.42;
    public Visibility ActiveVisibility => _isCurrent ? Visibility.Visible : Visibility.Collapsed;
    public FontWeight TitleWeight => _isCurrent ? FontWeights.SemiBold : FontWeights.Normal;
    public string StateGlyph => _isPlaying ? "\uE768" : "\uE769";

    public bool IsCurrent
    {
        get => _isCurrent;
        set
        {
            if (_isCurrent == value) return;
            _isCurrent = value;
            OnPropertyChanged(nameof(IsCurrent));
            OnPropertyChanged(nameof(ActiveVisibility));
            OnPropertyChanged(nameof(TitleWeight));
        }
    }

    public bool IsPlaying
    {
        get => _isPlaying;
        set
        {
            if (_isPlaying == value) return;
            _isPlaying = value;
            OnPropertyChanged(nameof(IsPlaying));
            OnPropertyChanged(nameof(StateGlyph));
        }
    }

    public Brush RowBackground
    {
        get => _rowBackground;
        set
        {
            if (ReferenceEquals(_rowBackground, value)) return;
            _rowBackground = value;
            OnPropertyChanged(nameof(RowBackground));
        }
    }

    public Brush TitleBrush
    {
        get => _titleBrush;
        set
        {
            if (ReferenceEquals(_titleBrush, value)) return;
            _titleBrush = value;
            OnPropertyChanged(nameof(TitleBrush));
        }
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    private void OnPropertyChanged(string propertyName) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
}

public partial class ArtistDetailView : UserControl
{
    private ViewContext? _ctx;
    private string _artist = string.Empty;
    private IReadOnlyList<Track> _tracks = Array.Empty<Track>();
    private List<string> _trackIds = new();
    private readonly Dictionary<string, ArtistTrackRowItem> _rowById = new(StringComparer.Ordinal);
    private string? _activeTrackId;

    public event Action? BackRequested;

    public ArtistDetailView()
    {
        InitializeComponent();
        Unloaded += OnUnloaded;
    }

    public void Bind(ViewContext ctx, string artist)
    {
        Detach();
        _ctx = ctx;
        _artist = artist;
        _ctx.Services.Library.PropertyChanged += OnLibraryChanged;
        _ctx.Services.Player.PropertyChanged += OnPlayerChanged;
        LocalizationManager.LanguageChanged += OnLanguageChanged;
        Refresh();
    }

    private void OnUnloaded(object sender, RoutedEventArgs e) => Detach();

    private void Detach()
    {
        LocalizationManager.LanguageChanged -= OnLanguageChanged;
        if (_ctx is null) return;
        _ctx.Services.Library.PropertyChanged -= OnLibraryChanged;
        _ctx.Services.Player.PropertyChanged -= OnPlayerChanged;
    }

    private void OnLanguageChanged(ResolvedLanguage _) => Refresh();

    private void OnLibraryChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(LibraryStore.Tracks) or nameof(LibraryStore.Albums) or nameof(LibraryStore.Roots) or null)
        {
            Refresh();
        }
    }

    private void OnPlayerChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(PlayerController.CurrentTrack) or nameof(PlayerController.IsPlaying))
        {
            UpdateActiveTrackVisuals();
        }
    }

    private void UpdateActiveTrackVisuals()
    {
        if (_ctx is null || _rowById.Count == 0) return;

        string? nextId = _ctx.Services.Player.CurrentTrack?.Id;
        bool isPlaying = _ctx.Services.Player.IsPlaying;
        var accentSubtle = (Brush)FindResource("AccentSubtleBrush");
        var subtleFill = (Brush)FindResource("SubtleFillBrush");
        var accentBrush = (Brush)FindResource("AccentBrush");
        var primaryBrush = (Brush)FindResource("TextPrimaryBrush");

        if (_activeTrackId is not null &&
            !string.Equals(_activeTrackId, nextId, StringComparison.Ordinal) &&
            _rowById.TryGetValue(_activeTrackId, out var prevRow))
        {
            prevRow.IsCurrent = false;
            prevRow.IsPlaying = false;
            prevRow.RowBackground = subtleFill;
            prevRow.TitleBrush = primaryBrush;
        }

        if (nextId is not null && _rowById.TryGetValue(nextId, out var nextRow))
        {
            nextRow.IsCurrent = true;
            nextRow.IsPlaying = isPlaying;
            nextRow.RowBackground = accentSubtle;
            nextRow.TitleBrush = accentBrush;
        }

        _activeTrackId = nextId;
    }

    public void Refresh()
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;

        _tracks = lib.GetTracksByArtist(_artist);
        var albums = lib.GetAlbumsByArtist(_artist);

        string displayArtist = L.DisplayArtist(_artist);
        string? heroArtKey = albums.Select(a => a.ArtworkKey).FirstOrDefault(k => !string.IsNullOrEmpty(k))
            ?? _tracks.Select(t => t.ArtworkKey).FirstOrDefault(k => !string.IsNullOrEmpty(k));
        double totalDuration = _tracks.Sum(t => t.DurationSeconds);

        ArtistHeroAvatar.SetSource(lib.Artwork, heroArtKey, displayArtist, 240);
        HeroBackdropHelper.ApplyArtworkWash(HeroBackdropImage, lib.Artwork, heroArtKey);
        ArtistNameText.Text = displayArtist;
        ArtistMetaText.Text = $"{L.AlbumsCount(albums.Count)} · {L.SongsCount(_tracks.Count)} · {TimeFormatter.Format(totalDuration)}";

        AlbumsWrap.Children.Clear();
        if (albums.Count > 0)
        {
            AlbumsSection.Visibility = Visibility.Visible;
            foreach (var album in albums)
            {
                AlbumsWrap.Children.Add(AlbumsView.CreateAlbumCard(_ctx, album));
            }
        }
        else
        {
            AlbumsSection.Visibility = Visibility.Collapsed;
        }

        _rowById.Clear();
        _trackIds = _tracks.Select(t => t.Id).ToList();
        string? currentId = _ctx.Services.Player.CurrentTrack?.Id;
        bool playerIsPlaying = _ctx.Services.Player.IsPlaying;
        _activeTrackId = currentId;

        var accentSubtle = (Brush)FindResource("AccentSubtleBrush");
        var subtleFill = (Brush)FindResource("SubtleFillBrush");
        var accentBrush = (Brush)FindResource("AccentBrush");
        var primaryBrush = (Brush)FindResource("TextPrimaryBrush");

        var rootAvailability = new Dictionary<Guid, bool>(lib.Roots.Count);
        foreach (var root in lib.Roots)
        {
            rootAvailability[root.Id] = lib.IsAvailable(root);
        }

        var rows = new List<ArtistTrackRowItem>(_tracks.Count);
        for (int i = 0; i < _tracks.Count; i++)
        {
            var track = _tracks[i];
            bool isCurrent = currentId == track.Id;
            bool isPlaying = isCurrent && playerIsPlaying;
            bool isAvail = rootAvailability.TryGetValue(track.RootId, out bool avail) ? avail : lib.IsAvailable(track);

            var item = new ArtistTrackRowItem
            {
                Index = i,
                Track = track,
                Title = track.Title,
                Subtitle = L.DisplayAlbum(track.Album),
                DurationText = TimeFormatter.Format(track.DurationSeconds),
                ArtworkCache = lib.Artwork,
                ArtworkKey = track.ArtworkKey,
                ThumbnailCache = _ctx.Services.Thumbnails,
                RemoteArtworkUrl = track.RemoteArtworkUrl,
                IsAvailable = isAvail,
                IsCurrent = isCurrent,
                IsPlaying = isPlaying,
                RowBackground = isCurrent ? accentSubtle : subtleFill,
                TitleBrush = isCurrent ? accentBrush : primaryBrush
            };
            rows.Add(item);
            _rowById[track.Id] = item;
        }

        TracksList.ItemsSource = rows;
    }

    private void TrackRow_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is Border { DataContext: ArtistTrackRowItem item } border)
        {
            if (!item.IsCurrent)
                border.SetResourceReference(Border.BackgroundProperty, "SubtleHoverBrush");
            border.SetResourceReference(Border.BorderBrushProperty, "RevealBorderBrush");
        }
    }

    private void TrackRow_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is Border border)
        {
            border.ClearValue(Border.BackgroundProperty);
            border.ClearValue(Border.BorderBrushProperty);
        }
    }

    private void TrackRow_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || e.ClickCount != 1) return;
        if (sender is Border { DataContext: ArtistTrackRowItem item } && item.IsAvailable)
        {
            _ctx.Services.Player.PlayInNamedQueue(FormatArtistQueueName(_artist), _trackIds, startAt: item.Index);
        }
    }

    private void TrackRow_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: ArtistTrackRowItem item } border) return;
        var menu = TrackMenuHelper.BuildTrackMenu(
            _ctx.Services,
            [item.Track.Id],
            item.Track.IsEphemeral ? null : item.Track.Id,
            _ctx.OpenTextPrompt,
            null,
            _ctx.OpenSaveCloudTrack,
            _ctx.OpenSongInfo,
            explicitTrack: item.Track);
        menu.PlacementTarget = border;
        menu.IsOpen = true;
        e.Handled = true;
    }

    private static string FormatArtistQueueName(string artist) =>
        $"Artist: {L.DisplayArtist(artist)}";

    private void Back_Click(object sender, RoutedEventArgs e) => BackRequested?.Invoke();

    private void PlayAll_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _tracks.Count == 0) return;
        _ctx.Services.Player.PlayInNamedQueue(FormatArtistQueueName(_artist), _trackIds, startAt: 0, shuffle: false);
    }

    private void ShuffleAll_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _tracks.Count == 0) return;
        _ctx.Services.Player.PlayInNamedQueue(
            FormatArtistQueueName(_artist),
            _trackIds,
            startAt: Random.Shared.Next(_trackIds.Count),
            shuffle: true);
    }

    private void More_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        var menu = TrackMenuHelper.BuildTrackMenu(
            _ctx.Services,
            _trackIds,
            null,
            _ctx.OpenTextPrompt);
        menu.PlacementTarget = MoreButton;
        menu.IsOpen = true;
    }
}
