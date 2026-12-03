using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using MusicoWindows.Cloud;
using MusicoWindows.Controls;
using MusicoWindows.Converters;
using MusicoWindows.Core;
using MusicoWindows.Localization;
using MusicoWindows.Models;
using MusicoWindows.Stores;

namespace MusicoWindows.Views;

public sealed class AlbumTrackRowItem : INotifyPropertyChanged
{
    private Visibility _selectionCheckVisibility = Visibility.Collapsed;

    public int Index { get; init; }
    public string QueueName { get; init; } = string.Empty;
    public required IReadOnlyList<string> AllTrackIds { get; init; }
    public required Track Track { get; init; }
    public string Title { get; init; } = string.Empty;
    public string Subtitle { get; init; } = string.Empty;
    public string DurationText { get; init; } = string.Empty;
    public ArtworkCache? ArtworkCache { get; init; }
    public string? ArtworkKey { get; init; }
    public CloudThumbnailCache? ThumbnailCache { get; init; }
    public string? RemoteArtworkUrl { get; init; }
    public bool IsCurrent { get; init; }
    public bool IsPlaying { get; init; }
    public bool IsAvailable { get; init; } = true;
    public double RowOpacity => IsAvailable ? 1.0 : 0.42;
    public Visibility ActiveVisibility => IsCurrent ? Visibility.Visible : Visibility.Collapsed;
    public string StateGlyph => IsPlaying ? "\uE768" : "\uE769";
    public Visibility StateVisibility => IsCurrent ? Visibility.Visible : Visibility.Collapsed;
    public Brush RowBackground { get; init; } = Brushes.Transparent;
    public Brush TitleBrush { get; init; } = Brushes.White;
    public FontWeight TitleFontWeight => IsCurrent ? FontWeights.SemiBold : FontWeights.Normal;

    public Visibility SelectionCheckVisibility
    {
        get => _selectionCheckVisibility;
        set
        {
            if (_selectionCheckVisibility == value) return;
            _selectionCheckVisibility = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(SelectionCheckVisibility)));
        }
    }

    public event PropertyChangedEventHandler? PropertyChanged;
}

public partial class AlbumDetailView : UserControl
{
    private ViewContext? _ctx;
    private AlbumInfo? _album;
    private List<AlbumTrackRowItem> _rowItems = new();
    private bool _isSelectionMode;
    private bool _suppressSelectionChanged;
    private bool _refreshQueued;

    public event Action? BackRequested;

    public AlbumDetailView()
    {
        InitializeComponent();
        Unloaded += OnUnloaded;
    }

    public void Bind(ViewContext ctx, AlbumInfo album)
    {
        Detach();
        _ctx = ctx;
        _album = album;
        _isSelectionMode = false;
        ClearTracksList();
        _ctx.Services.Library.PropertyChanged += OnLibraryChanged;
        _ctx.Services.Player.PropertyChanged += OnPlayerChanged;
        LocalizationManager.LanguageChanged += OnLanguageChanged;
        Refresh();
    }

    private void OnUnloaded(object sender, RoutedEventArgs e) => Detach();

    private void Detach()
    {
        _refreshQueued = false;
        LocalizationManager.LanguageChanged -= OnLanguageChanged;
        if (_ctx is null) return;
        _ctx.Services.Library.PropertyChanged -= OnLibraryChanged;
        _ctx.Services.Player.PropertyChanged -= OnPlayerChanged;
    }

    private void OnLanguageChanged(ResolvedLanguage _) => Refresh();

    private void OnLibraryChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(LibraryStore.Albums) or nameof(LibraryStore.Tracks) or nameof(LibraryStore.Roots))
        {
            ScheduleCoalescedRefresh();
        }
    }

    private void OnPlayerChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(PlayerController.CurrentTrack) or nameof(PlayerController.IsPlaying))
        {
            ScheduleCoalescedRefresh();
        }
    }

    private void ScheduleCoalescedRefresh()
    {
        if (_refreshQueued) return;
        _refreshQueued = true;
        Dispatcher.BeginInvoke(DispatcherPriority.Background, new Action(() =>
        {
            _refreshQueued = false;
            Refresh();
        }));
    }

    public void Refresh()
    {
        if (_ctx is null || _album is null) return;
        var lib = _ctx.Services.Library;

        // Re-fetch live album so rescan updates this page
        var live = lib.Albums.FirstOrDefault(a => a.Id == _album.Id) ?? _album;
        _album = live;

        var tracks = lib.GetTracks(live.TrackIds);
        double totalDuration = tracks.Sum(t => t.DurationSeconds);

        AlbumArt.SetSource(lib.Artwork, live.ArtworkKey, 240);
        HeroBackdropHelper.ApplyArtworkWash(HeroBackdropImage, lib.Artwork, live.ArtworkKey);
        AlbumTitleText.Text = L.DisplayAlbum(live.Title);
        AlbumArtistText.Text = L.DisplayArtist(live.Artist);
        AlbumMetaText.Text = $"{L.SongsCount(tracks.Count)} · {TimeFormatter.Format(totalDuration)}";
        SelectTracksButton.Visibility = tracks.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        var prevSelectedSet = new HashSet<string>(GetSelectedTrackIds(), StringComparer.Ordinal);
        var ids = live.TrackIds.ToList();
        string queueName = FormatAlbumQueueName(live);
        var currentTrackId = _ctx.Services.Player.CurrentTrack?.Id;
        bool playerIsPlaying = _ctx.Services.Player.IsPlaying;
        var accentSubtle = (Brush)FindResource("AccentSubtleBrush");
        var subtleFill = (Brush)FindResource("SubtleFillBrush");
        var accentBrush = (Brush)FindResource("AccentBrush");
        var primaryBrush = (Brush)FindResource("TextPrimaryBrush");
        Visibility checkVis = _isSelectionMode ? Visibility.Visible : Visibility.Collapsed;

        var rootAvailability = new Dictionary<Guid, bool>(lib.Roots.Count);
        foreach (var root in lib.Roots)
        {
            rootAvailability[root.Id] = lib.IsAvailable(root);
        }

        var items = new List<AlbumTrackRowItem>(tracks.Count);
        for (int i = 0; i < tracks.Count; i++)
        {
            var track = tracks[i];
            string displayArtist = L.DisplayArtist(track.Artist);
            string sub = track.TrackNumber is int num ? $"{num} · {displayArtist}" : displayArtist;
            bool isCurrent = currentTrackId == track.Id;
            bool isPlaying = isCurrent && playerIsPlaying;
            bool isAvail = rootAvailability.TryGetValue(track.RootId, out bool avail)
                ? avail
                : lib.IsAvailable(track);

            items.Add(new AlbumTrackRowItem
            {
                Index = i,
                QueueName = queueName,
                AllTrackIds = ids,
                Track = track,
                Title = track.Title,
                Subtitle = sub,
                DurationText = TimeFormatter.Format(track.DurationSeconds),
                ArtworkCache = lib.Artwork,
                ArtworkKey = track.ArtworkKey,
                ThumbnailCache = _ctx.Services.Thumbnails,
                RemoteArtworkUrl = track.RemoteArtworkUrl,
                IsCurrent = isCurrent,
                IsPlaying = isPlaying,
                IsAvailable = isAvail,
                RowBackground = isCurrent ? accentSubtle : subtleFill,
                TitleBrush = isCurrent ? accentBrush : primaryBrush,
                SelectionCheckVisibility = checkVis
            });
        }

        _rowItems = items;
        _suppressSelectionChanged = true;
        try
        {
            TracksList.ItemsSource = items;
            if (prevSelectedSet.Count > 0)
            {
                foreach (var item in items)
                {
                    if (prevSelectedSet.Contains(item.Track.Id))
                    {
                        TracksList.SelectedItems.Add(item);
                    }
                }
            }
        }
        finally
        {
            _suppressSelectionChanged = false;
        }

        if (tracks.Count == 0)
        {
            _isSelectionMode = false;
        }
        UpdateSelectionBar();
    }

    private void ClearTracksList()
    {
        _suppressSelectionChanged = true;
        try
        {
            TracksList.UnselectAll();
            TracksList.ItemsSource = null;
            _rowItems = new List<AlbumTrackRowItem>();
        }
        finally
        {
            _suppressSelectionChanged = false;
        }
    }

    private List<Track> GetSelectedTracks() =>
        TracksList.SelectedItems
            .OfType<AlbumTrackRowItem>()
            .Select(r => r.Track)
            .ToList();

    private List<string> GetSelectedTrackIds() =>
        GetSelectedTracks().Select(t => t.Id).ToList();

    private void UpdateSelectionCheckVisibility()
    {
        Visibility checkVis = _isSelectionMode ? Visibility.Visible : Visibility.Collapsed;
        foreach (var item in _rowItems)
        {
            item.SelectionCheckVisibility = checkVis;
        }
    }

    private void UpdateSelectionBar()
    {
        int count = GetSelectedTracks().Count;
        bool showBar = _rowItems.Count > 0 && (_isSelectionMode || count > 0);
        SelectionBar.Visibility = showBar ? Visibility.Visible : Visibility.Collapsed;
        SelectionCountText.Text = L.Format("Select_SelectedCount", count);
        BatchEditTagsButton.IsEnabled = count > 0;
        SelectAllButton.IsEnabled = _rowItems.Count > 0;
        SelectTracksButton.Style = (Style)FindResource(_isSelectionMode ? "Win10PrimaryButtonStyle" : "Win10ButtonStyle");
    }

    private void TracksList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressSelectionChanged) return;
        UpdateSelectionBar();
    }

    private void TracksList_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        MultiSelectUiHelper.HandleListKeyboardShortcuts(TracksList, e, () => CancelSelection_Click(sender, e));
    }

    private void SelectTracks_Click(object sender, RoutedEventArgs e)
    {
        _isSelectionMode = !_isSelectionMode;
        if (!_isSelectionMode)
        {
            CancelSelection_Click(sender, e);
        }
        else
        {
            UpdateSelectionCheckVisibility();
            UpdateSelectionBar();
        }
    }

    private void SelectAll_Click(object sender, RoutedEventArgs e)
    {
        if (TracksList.Items.Count == 0) return;
        _isSelectionMode = true;
        TracksList.SelectAll();
        UpdateSelectionCheckVisibility();
        UpdateSelectionBar();
    }

    private void BatchEditTags_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        var selected = GetSelectedTracks();
        if (selected.Count == 0) return;
        MultiSelectUiHelper.OpenBatchTagEdit(_ctx, selected);
    }

    private void CancelSelection_Click(object sender, RoutedEventArgs e)
    {
        _isSelectionMode = false;
        _suppressSelectionChanged = true;
        try
        {
            TracksList.UnselectAll();
        }
        finally
        {
            _suppressSelectionChanged = false;
        }
        UpdateSelectionCheckVisibility();
        UpdateSelectionBar();
    }

    private void TrackRow_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is Border { DataContext: AlbumTrackRowItem item } b)
        {
            if (TracksList.SelectedItems.Contains(item)) return;
            b.SetResourceReference(Border.BackgroundProperty, "SubtleHoverBrush");
            b.SetResourceReference(Border.BorderBrushProperty, "RevealBorderBrush");
        }
    }

    private void TrackRow_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is Border b)
        {
            b.ClearValue(Border.BackgroundProperty);
            b.ClearValue(Border.BorderBrushProperty);
        }
    }

    private void TrackRow_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_isSelectionMode && !MultiSelectUiHelper.IsSelectionModifierHeld())
        {
            e.Handled = true;
        }
    }

    private void TrackRow_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: AlbumTrackRowItem item }) return;
        if (MultiSelectUiHelper.IsSelectionModifierHeld()) return;

        if (_isSelectionMode)
        {
            MultiSelectUiHelper.ToggleListBoxItemSelection(TracksList, item);
            e.Handled = true;
            return;
        }

        if (!item.IsAvailable) return;
        _ctx.Services.Player.PlayInNamedQueue(item.QueueName, item.AllTrackIds, startAt: item.Index);
    }

    private void TrackRow_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: AlbumTrackRowItem item } border) return;
        var selectedTracks = GetSelectedTracks();
        ContextMenu menu;
        if (selectedTracks.Count > 1 && selectedTracks.Any(t => t.Id == item.Track.Id))
        {
            menu = TrackMenuHelper.BuildTrackMenu(
                _ctx.Services,
                selectedTracks.Select(t => t.Id).ToList(),
                null,
                _ctx.OpenTextPrompt,
                null,
                _ctx.OpenSaveCloudTrack,
                _ctx.OpenSongInfo,
                showToast: _ctx.ShowToast,
                openBatchTagEdit: _ctx.OpenBatchTagEdit);
        }
        else
        {
            menu = TrackMenuHelper.BuildTrackMenu(
                _ctx.Services,
                [item.Track.Id],
                item.Track.IsEphemeral ? null : item.Track.Id,
                _ctx.OpenTextPrompt,
                null,
                _ctx.OpenSaveCloudTrack,
                _ctx.OpenSongInfo,
                explicitTrack: item.Track,
                showToast: _ctx.ShowToast,
                openBatchTagEdit: _ctx.OpenBatchTagEdit);
        }
        menu.PlacementTarget = border;
        menu.IsOpen = true;
        e.Handled = true;
    }

    private static string FormatAlbumQueueName(AlbumInfo album) =>
        $"Album: {L.DisplayAlbum(album.Title)}";

    private void Back_Click(object sender, RoutedEventArgs e) => BackRequested?.Invoke();

    private void PlayAll_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _album is null || _album.TrackIds.Count == 0) return;
        _ctx.Services.Player.PlayInNamedQueue(FormatAlbumQueueName(_album), _album.TrackIds, startAt: 0, shuffle: false);
    }

    private void ShuffleAll_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _album is null || _album.TrackIds.Count == 0) return;
        _ctx.Services.Player.PlayInNamedQueue(
            FormatAlbumQueueName(_album),
            _album.TrackIds,
            startAt: Random.Shared.Next(_album.TrackIds.Count),
            shuffle: true);
    }

    private void More_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _album is null) return;
        var menu = TrackMenuHelper.BuildTrackMenu(
            _ctx.Services,
            _album.TrackIds,
            null,
            _ctx.OpenTextPrompt,
            showToast: _ctx.ShowToast,
            openBatchTagEdit: _ctx.OpenBatchTagEdit);
        menu.PlacementTarget = MoreButton;
        menu.IsOpen = true;
    }
}
