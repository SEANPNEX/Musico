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

public sealed class PlaylistTrackRowItem : INotifyPropertyChanged
{
    private Visibility _selectionCheckVisibility = Visibility.Collapsed;

    public int Index { get; init; }
    public int TotalCount { get; init; }
    public bool IsUserPlaylist { get; init; }
    public Guid UserPlaylistId { get; init; }
    public string QueueTitle { get; init; } = string.Empty;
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
    public Visibility UserActionsVisibility => IsUserPlaylist ? Visibility.Visible : Visibility.Collapsed;
    public bool CanMoveUp => Index > 0;
    public bool CanMoveDown => Index < TotalCount - 1;
    public string MoveUpTooltip { get; init; } = string.Empty;
    public string MoveDownTooltip { get; init; } = string.Empty;
    public string RemoveTooltip { get; init; } = string.Empty;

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

public partial class PlaylistDetailView : UserControl
{
    private const string PlaylistDragDataFormat = "MusicoWindows.PlaylistTrackReorder";
    private sealed record PlaylistDragPayload(string ScopeKey, int SourceIndex);

    private ViewContext? _ctx;
    private PlaylistRef _ref = PlaylistRef.Favourites;
    private IReadOnlyList<Track> _tracks = Array.Empty<Track>();
    private List<PlaylistTrackRowItem> _rowItems = new();
    private bool _suppressSortSelection;
    private bool _isSelectionMode;
    private bool _suppressSelectionChanged;
    private bool _refreshQueued;
    private bool _pendingSyncNamedQueue;
    private Point _dragStartPoint;
    private PlaylistTrackRowItem? _dragArmedItem;

    public event Action? BackRequested;

    public PlaylistDetailView()
    {
        InitializeComponent();
        RebuildSortCombo(selectedIndex: 0);
        Unloaded += OnUnloaded;
    }

    private void RebuildSortCombo(int? selectedIndex = null)
    {
        int prev = selectedIndex ?? Math.Max(0, SortCombo.SelectedIndex);
        _suppressSortSelection = true;
        try
        {
            SortCombo.Items.Clear();
            foreach (var mode in TrackSorter.AllModes)
            {
                SortCombo.Items.Add(TrackSorter.Label(mode));
            }
            if (SortCombo.Items.Count > 0)
                SortCombo.SelectedIndex = Math.Clamp(prev, 0, SortCombo.Items.Count - 1);
        }
        finally
        {
            _suppressSortSelection = false;
        }
    }

    public void Bind(ViewContext ctx, PlaylistRef playlistRef, bool showBackButton = true)
    {
        Detach();
        _ctx = ctx;
        _ref = playlistRef;
        _isSelectionMode = false;
        ClearTracksList();
        BackBar.Visibility = showBackButton ? Visibility.Visible : Visibility.Collapsed;
        _ctx.Services.Library.PropertyChanged += OnLibraryChanged;
        _ctx.Services.Player.PropertyChanged += OnPlayerChanged;
        LocalizationManager.LanguageChanged += OnLanguageChanged;
        Refresh(syncNamedQueue: true);
    }

    private void OnUnloaded(object sender, RoutedEventArgs e) => Detach();

    private void Detach()
    {
        _refreshQueued = false;
        _pendingSyncNamedQueue = false;
        LocalizationManager.LanguageChanged -= OnLanguageChanged;
        if (_ctx is null) return;
        _ctx.Services.Library.PropertyChanged -= OnLibraryChanged;
        _ctx.Services.Player.PropertyChanged -= OnPlayerChanged;
    }

    private void OnLanguageChanged(ResolvedLanguage _)
    {
        RebuildSortCombo();
        Refresh(syncNamedQueue: false);
    }

    private void OnLibraryChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(LibraryStore.Playlists) or nameof(LibraryStore.Favourites) or nameof(LibraryStore.Tracks))
        {
            if (e.PropertyName is nameof(LibraryStore.Playlists) or nameof(LibraryStore.Favourites))
            {
                _pendingSyncNamedQueue = true;
            }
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
            bool sync = _pendingSyncNamedQueue;
            _pendingSyncNamedQueue = false;
            Refresh(syncNamedQueue: sync);
        }));
    }

    public void Refresh() => Refresh(syncNamedQueue: false);

    private void Refresh(bool syncNamedQueue)
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;
        var history = _ctx.Services.History;
        TrackSortMode sortMode = TrackSortMode.Custom;

        if (_ref.Kind == PlaylistKind.Favourites)
        {
            TitleText.Text = L.Get("Nav_Favourites");
            _tracks = lib.GetFavouriteTracks(history);
            sortMode = lib.GetFavouritesSortMode();
        }
        else if (_ref.Id is Guid pid)
        {
            var pl = lib.Playlists.FirstOrDefault(p => p.Id == pid);
            TitleText.Text = pl?.Name ?? L.Get("PlaylistDetail_FallbackTitle");
            _tracks = pl is null ? Array.Empty<Track>() : lib.GetPlaylistTracks(pid, history);
            sortMode = pl?.SortMode ?? TrackSortMode.Custom;
        }

        int modeIndex = 0;
        for (int i = 0; i < TrackSorter.AllModes.Count; i++)
        {
            if (TrackSorter.AllModes[i] == sortMode)
            {
                modeIndex = i;
                break;
            }
        }
        _suppressSortSelection = true;
        SortCombo.SelectedIndex = modeIndex;
        _suppressSortSelection = false;
        SortCombo.IsEnabled = _tracks.Count > 1;

        double totalDuration = _tracks.Sum(t => t.DurationSeconds);
        string? heroArtKey = _tracks.Select(t => t.ArtworkKey).FirstOrDefault(k => !string.IsNullOrEmpty(k));
        string? heroRemoteUrl = heroArtKey is null
            ? _tracks.Select(t => t.RemoteArtworkUrl).FirstOrDefault(u => !string.IsNullOrWhiteSpace(u))
            : null;
        PlaylistArt.SetSource(lib.Artwork, heroArtKey, 160, heroRemoteUrl, _ctx.Services.Thumbnails);
        HeroBackdropHelper.ApplyArtworkWash(HeroBackdropImage, lib.Artwork, heroArtKey);

        CountText.Text = _tracks.Count > 0
            ? $"{L.SongsCount(_tracks.Count)} · {TimeFormatter.Format(totalDuration)}"
            : L.SongsCount(0);
        PlayAllButton.IsEnabled = _tracks.Count > 0;
        ShuffleAllButton.IsEnabled = _tracks.Count > 0;
        SelectTracksButton.Visibility = _tracks.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        var prevSelectedSet = new HashSet<string>(GetSelectedTrackIds(), StringComparer.Ordinal);

        if (_tracks.Count == 0)
        {
            _isSelectionMode = false;
            ClearTracksList();
            TracksList.Visibility = Visibility.Collapsed;
            EmptyState.Visibility = Visibility.Visible;
            UpdateSelectionBar();
            return;
        }

        TracksList.Visibility = Visibility.Visible;
        EmptyState.Visibility = Visibility.Collapsed;

        var ids = _tracks.Select(t => t.Id).ToList();
        if (syncNamedQueue && ids.Count > 0)
        {
            _ctx.Services.Player.SyncNamedQueue(TitleText.Text, ids);
        }

        bool isUser = _ref.Kind == PlaylistKind.User && _ref.Id.HasValue;
        Guid userPlaylistId = _ref.Id ?? Guid.Empty;
        string queueTitle = TitleText.Text;
        var currentTrackId = _ctx.Services.Player.CurrentTrack?.Id;
        bool playerIsPlaying = _ctx.Services.Player.IsPlaying;
        var accentSubtle = (Brush)FindResource("AccentSubtleBrush");
        var subtleFill = (Brush)FindResource("SubtleFillBrush");
        var accentBrush = (Brush)FindResource("AccentBrush");
        var primaryBrush = (Brush)FindResource("TextPrimaryBrush");
        Visibility checkVis = _isSelectionMode ? Visibility.Visible : Visibility.Collapsed;
        string moveUpTooltip = L.Get("Common_MoveUp");
        string moveDownTooltip = L.Get("Common_MoveDown");
        string removeTooltip = L.Get("PlaylistDetail_RemoveFromPlaylist");

        var rootAvailability = new Dictionary<Guid, bool>(lib.Roots.Count);
        foreach (var root in lib.Roots)
        {
            rootAvailability[root.Id] = lib.IsAvailable(root);
        }

        var items = new List<PlaylistTrackRowItem>(_tracks.Count);
        for (int i = 0; i < _tracks.Count; i++)
        {
            var track = _tracks[i];
            bool isCurrent = currentTrackId == track.Id;
            bool isPlaying = isCurrent && playerIsPlaying;
            bool isAvail = rootAvailability.TryGetValue(track.RootId, out bool avail)
                ? avail
                : lib.IsAvailable(track);

            items.Add(new PlaylistTrackRowItem
            {
                Index = i,
                TotalCount = _tracks.Count,
                IsUserPlaylist = isUser,
                UserPlaylistId = userPlaylistId,
                QueueTitle = queueTitle,
                AllTrackIds = ids,
                Track = track,
                Title = track.Title,
                Subtitle = L.DisplayArtist(track.Artist),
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
                MoveUpTooltip = moveUpTooltip,
                MoveDownTooltip = moveDownTooltip,
                RemoveTooltip = removeTooltip,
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

        UpdateSelectionBar();
    }

    private void ClearTracksList()
    {
        _suppressSelectionChanged = true;
        try
        {
            TracksList.UnselectAll();
            TracksList.ItemsSource = null;
            _rowItems = new List<PlaylistTrackRowItem>();
        }
        finally
        {
            _suppressSelectionChanged = false;
        }
    }

    private List<Track> GetSelectedTracks() =>
        TracksList.SelectedItems
            .OfType<PlaylistTrackRowItem>()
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
        bool showBar = _tracks.Count > 0 && (_isSelectionMode || count > 0);
        SelectionBar.Visibility = showBar ? Visibility.Visible : Visibility.Collapsed;
        SelectionCountText.Text = L.Format("Select_SelectedCount", count);
        BatchEditTagsButton.IsEnabled = count > 0;
        SelectAllButton.IsEnabled = _tracks.Count > 0;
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
        if (sender is Border { DataContext: PlaylistTrackRowItem item } b)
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
        if (_ctx is null || sender is not Border { DataContext: PlaylistTrackRowItem item }) return;
        if (MultiSelectUiHelper.IsSelectionModifierHeld()) return;

        if (_isSelectionMode)
        {
            MultiSelectUiHelper.ToggleListBoxItemSelection(TracksList, item);
            e.Handled = true;
            return;
        }

        if (!item.IsAvailable) return;
        _ctx.Services.Player.PlayInNamedQueue(item.QueueTitle, item.AllTrackIds, startAt: item.Index);
    }

    private void TrackRow_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: PlaylistTrackRowItem item } border) return;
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
                item.IsUserPlaylist ? m =>
                {
                    m.Items.Add(new Separator());
                    m.Items.Add(TrackMenuHelper.CreateItem(L.Get("PlaylistDetail_RemoveFromPlaylist"), "\uE74D",
                        () => RemoveFromPlaylistWithUndo(item.UserPlaylistId, item.Index, item.Track.Title, _ctx.Services.History)));
                } : null,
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

    private void MoveUp_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (_ctx is null || sender is not Button { DataContext: PlaylistTrackRowItem item } || !item.IsUserPlaylist || !item.CanMoveUp) return;
        _ctx.Services.Library.MovePlaylistTrack(item.UserPlaylistId, item.Index, item.Index - 1, _ctx.Services.History);
    }

    private void MoveDown_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (_ctx is null || sender is not Button { DataContext: PlaylistTrackRowItem item } || !item.IsUserPlaylist || !item.CanMoveDown) return;
        _ctx.Services.Library.MovePlaylistTrack(item.UserPlaylistId, item.Index, item.Index + 1, _ctx.Services.History);
    }

    private void RemoveRow_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (_ctx is null || sender is not Button { DataContext: PlaylistTrackRowItem item } || !item.IsUserPlaylist) return;
        RemoveFromPlaylistWithUndo(item.UserPlaylistId, item.Index, item.Track.Title, _ctx.Services.History);
    }

    private static string GetDragScopeKey(PlaylistTrackRowItem item) =>
        item.IsUserPlaylist ? $"playlist:{item.UserPlaylistId:D}" : "playlist:favourites";

    private void DragHandle_PreviewMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: PlaylistTrackRowItem item })
        {
            _dragStartPoint = e.GetPosition(null);
            _dragArmedItem = item;
            e.Handled = true;
        }
    }

    private void DragHandle_PreviewMouseMove(object sender, MouseEventArgs e)
    {
        if (_dragArmedItem is null || e.LeftButton != MouseButtonState.Pressed)
        {
            if (e.LeftButton != MouseButtonState.Pressed) _dragArmedItem = null;
            return;
        }

        Point pos = e.GetPosition(null);
        if (Math.Abs(pos.X - _dragStartPoint.X) < SystemParameters.MinimumHorizontalDragDistance &&
            Math.Abs(pos.Y - _dragStartPoint.Y) < SystemParameters.MinimumVerticalDragDistance)
        {
            return;
        }

        var payload = new PlaylistDragPayload(GetDragScopeKey(_dragArmedItem), _dragArmedItem.Index);
        _dragArmedItem = null;
        if (sender is DependencyObject dragSource)
        {
            var data = new DataObject(PlaylistDragDataFormat, payload);
            DragDrop.DoDragDrop(dragSource, data, DragDropEffects.Move);
        }
    }

    private void TrackRow_DragOver(object sender, DragEventArgs e)
    {
        if (sender is not Border { DataContext: PlaylistTrackRowItem item } border) return;
        if (!e.Data.GetDataPresent(PlaylistDragDataFormat) ||
            e.Data.GetData(PlaylistDragDataFormat) is not PlaylistDragPayload payload ||
            !string.Equals(payload.ScopeKey, GetDragScopeKey(item), StringComparison.Ordinal))
        {
            e.Effects = DragDropEffects.None;
            SetDropIndicators(border, false, false);
            return;
        }

        e.Effects = DragDropEffects.Move;
        e.Handled = true;
        bool insertBefore = e.GetPosition(border).Y < border.ActualHeight / 2.0;
        SetDropIndicators(border, insertBefore, !insertBefore);
    }

    private void TrackRow_DragLeave(object sender, DragEventArgs e)
    {
        if (sender is Border border)
        {
            SetDropIndicators(border, false, false);
        }
    }

    private void TrackRow_Drop(object sender, DragEventArgs e)
    {
        if (sender is not Border { DataContext: PlaylistTrackRowItem item } border) return;
        SetDropIndicators(border, false, false);
        if (_ctx is null ||
            !e.Data.GetDataPresent(PlaylistDragDataFormat) ||
            e.Data.GetData(PlaylistDragDataFormat) is not PlaylistDragPayload payload ||
            !string.Equals(payload.ScopeKey, GetDragScopeKey(item), StringComparison.Ordinal))
        {
            return;
        }

        bool insertBefore = e.GetPosition(border).Y < border.ActualHeight / 2.0;
        int fromIndex = payload.SourceIndex;
        int targetIndex = insertBefore
            ? (fromIndex < item.Index ? item.Index - 1 : item.Index)
            : (fromIndex < item.Index ? item.Index : item.Index + 1);
        targetIndex = Math.Clamp(targetIndex, 0, Math.Max(0, item.TotalCount - 1));

        e.Handled = true;
        if (fromIndex != targetIndex)
        {
            if (item.IsUserPlaylist)
            {
                _ctx.Services.Library.MovePlaylistTrack(item.UserPlaylistId, fromIndex, targetIndex, _ctx.Services.History);
            }
            else
            {
                _ctx.Services.Library.MoveFavouriteTrack(fromIndex, targetIndex, _ctx.Services.History);
            }
        }
    }

    private static void SetDropIndicators(Border rowBorder, bool topVisible, bool bottomVisible)
    {
        if (rowBorder.Parent is Grid parentGrid)
        {
            foreach (var child in parentGrid.Children)
            {
                if (child is Border indicator)
                {
                    if (indicator.Name == "DropTopIndicator")
                        indicator.Visibility = topVisible ? Visibility.Visible : Visibility.Collapsed;
                    else if (indicator.Name == "DropBottomIndicator")
                        indicator.Visibility = bottomVisible ? Visibility.Visible : Visibility.Collapsed;
                }
            }
        }
    }

    private void SortCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressSortSelection || _ctx is null) return;
        int idx = SortCombo.SelectedIndex;
        if (idx < 0 || idx >= TrackSorter.AllModes.Count) return;

        var mode = TrackSorter.AllModes[idx];
        var lib = _ctx.Services.Library;
        var history = _ctx.Services.History;
        if (_ref.Kind == PlaylistKind.Favourites)
        {
            lib.SetFavouritesSortMode(mode, history);
        }
        else if (_ref.Id is Guid pid)
        {
            lib.SetPlaylistSortMode(pid, mode, history);
        }
    }

    private void RemoveFromPlaylistWithUndo(Guid playlistId, int index, string trackTitle, PlayHistoryStore history)
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;
        var pl = lib.Playlists.FirstOrDefault(p => p.Id == playlistId);
        if (pl is null) return;

        var savedIds = pl.TrackIds.ToList();
        var savedSort = pl.SortMode;

        lib.RemoveFromPlaylist(playlistId, index, history);
        _ctx.ShowToast?.Invoke(
            L.Format("Toast_RemovedFromPlaylist", trackTitle),
            L.Get("Common_Undo"),
            () => lib.RestorePlaylistTracks(playlistId, savedIds, savedSort));
    }

    private void Back_Click(object sender, RoutedEventArgs e) => BackRequested?.Invoke();

    private void PlayAll_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _tracks.Count == 0) return;
        var ids = _tracks.Select(t => t.Id).ToList();
        _ctx.Services.Player.PlayInNamedQueue(TitleText.Text, ids, startAt: 0, shuffle: false);
    }

    private void ShuffleAll_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _tracks.Count == 0) return;
        var ids = _tracks.Select(t => t.Id).ToList();
        _ctx.Services.Player.PlayInNamedQueue(TitleText.Text, ids, startAt: Random.Shared.Next(ids.Count), shuffle: true);
    }

    private void More_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        var ids = _tracks.Select(t => t.Id).ToList();
        var menu = TrackMenuHelper.BuildTrackMenu(
            _ctx.Services,
            ids,
            null,
            _ctx.OpenTextPrompt,
            showToast: _ctx.ShowToast,
            openBatchTagEdit: _ctx.OpenBatchTagEdit);
        menu.PlacementTarget = MoreButton;
        menu.IsOpen = true;
    }
}
