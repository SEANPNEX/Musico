using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using MusicoWindows.Controls;
using MusicoWindows.Core;
using MusicoWindows.Localization;
using MusicoWindows.Models;
using MusicoWindows.Stores;

namespace MusicoWindows.Views;

public sealed class AlbumCardItem : INotifyPropertyChanged
{
    private bool _isSelected;

    public int Index { get; init; }
    public required AlbumInfo Album { get; init; }
    public string DisplayTitle { get; init; } = string.Empty;
    public string DisplayArtist { get; init; } = string.Empty;
    public ArtworkCache? ArtworkCache { get; init; }
    public string? ArtworkKey => Album.ArtworkKey;

    public bool IsSelected
    {
        get => _isSelected;
        set
        {
            if (_isSelected == value) return;
            _isSelected = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(IsSelected)));
        }
    }

    public event PropertyChangedEventHandler? PropertyChanged;
}

public partial class AlbumsView : UserControl
{
    private ViewContext? _ctx;
    private bool _isSelectionMode;
    private bool _refreshQueued;
    private int _lastColumnsPerRow = -1;
    private int _lastClickedAlbumIndex = -1;
    private List<AlbumCardItem> _allCardItems = new();
    private readonly HashSet<string> _selectedAlbumIds = new(StringComparer.Ordinal);

    public AlbumsView()
    {
        InitializeComponent();
        Unloaded += OnUnloaded;
    }

    public void Bind(ViewContext ctx)
    {
        Detach();
        _ctx = ctx;
        _ctx.Services.Library.PropertyChanged += OnLibraryChanged;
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
    }

    private void OnLanguageChanged(ResolvedLanguage _) => Refresh();

    private void OnLibraryChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(LibraryStore.Albums))
        {
            if (_refreshQueued) return;
            _refreshQueued = true;
            Dispatcher.BeginInvoke(DispatcherPriority.Background, new Action(() =>
            {
                _refreshQueued = false;
                Refresh();
            }));
        }
    }

    public void Refresh()
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;
        var albums = lib.Albums;
        CountText.Text = L.AlbumsCount(albums.Count);
        SelectAlbumsButton.Visibility = albums.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        if (albums.Count == 0)
        {
            _isSelectionMode = false;
            _selectedAlbumIds.Clear();
            _allCardItems = new List<AlbumCardItem>();
            _lastClickedAlbumIndex = -1;
            AlbumRowsList.ItemsSource = null;
            AlbumRowsList.Visibility = Visibility.Collapsed;
            EmptyState.Visibility = Visibility.Visible;
            UpdateSelectionBar();
            return;
        }

        AlbumRowsList.Visibility = Visibility.Visible;
        EmptyState.Visibility = Visibility.Collapsed;

        var validIds = new HashSet<string>(albums.Count, StringComparer.Ordinal);
        var items = new List<AlbumCardItem>(albums.Count);
        for (int i = 0; i < albums.Count; i++)
        {
            var album = albums[i];
            validIds.Add(album.Id);
            items.Add(new AlbumCardItem
            {
                Index = i,
                Album = album,
                DisplayTitle = L.DisplayAlbum(album.Title),
                DisplayArtist = L.DisplayArtist(album.Artist),
                ArtworkCache = lib.Artwork,
                IsSelected = _selectedAlbumIds.Contains(album.Id)
            });
        }
        _selectedAlbumIds.IntersectWith(validIds);
        _allCardItems = items;
        if (_lastClickedAlbumIndex >= items.Count)
        {
            _lastClickedAlbumIndex = -1;
        }

        RebuildRows(force: true);
        UpdateSelectionBar();
    }

    private void RebuildRows(bool force)
    {
        double width = AlbumRowsList.ActualWidth > 0 ? AlbumRowsList.ActualWidth - 56 : 760;
        int cols = AlbumGridHelper.ComputeColumns(width);
        if (!force && cols == _lastColumnsPerRow)
        {
            return;
        }
        _lastColumnsPerRow = cols;
        AlbumRowsList.ItemsSource = AlbumGridHelper.BuildRows(_allCardItems, cols);
    }

    private void AlbumRowsList_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (_allCardItems.Count > 0 && Math.Abs(e.NewSize.Width - e.PreviousSize.Width) > 0.5)
        {
            RebuildRows(force: false);
        }
    }

    private void AlbumCard_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: AlbumCardItem item }) return;

        bool ctrlHeld = (Keyboard.Modifiers & ModifierKeys.Control) != 0;
        bool shiftHeld = (Keyboard.Modifiers & ModifierKeys.Shift) != 0;

        if (shiftHeld && _lastClickedAlbumIndex >= 0 && _lastClickedAlbumIndex < _allCardItems.Count)
        {
            int start = Math.Min(_lastClickedAlbumIndex, item.Index);
            int end = Math.Max(_lastClickedAlbumIndex, item.Index);
            if (!ctrlHeld)
            {
                ClearSelectionItems();
            }
            for (int i = start; i <= end; i++)
            {
                SelectCardItem(_allCardItems[i], true);
            }
            UpdateSelectionBar();
            e.Handled = true;
            return;
        }

        if (ctrlHeld || _isSelectionMode)
        {
            bool nextState = !item.IsSelected;
            SelectCardItem(item, nextState);
            _lastClickedAlbumIndex = item.Index;
            UpdateSelectionBar();
            e.Handled = true;
            return;
        }

        _lastClickedAlbumIndex = item.Index;
        _ctx.OpenAlbum(item.Album);
    }

    private void AlbumCard_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: AlbumCardItem item } border) return;

        IReadOnlyList<string> trackIds = _selectedAlbumIds.Count > 1 && _selectedAlbumIds.Contains(item.Album.Id)
            ? GetSelectedTrackIds()
            : item.Album.TrackIds;

        var menu = TrackMenuHelper.BuildTrackMenu(
            _ctx.Services,
            trackIds,
            null,
            _ctx.OpenTextPrompt,
            openBatchTagEdit: _ctx.OpenBatchTagEdit);
        menu.PlacementTarget = border;
        menu.IsOpen = true;
        e.Handled = true;
    }

    private void SelectCardItem(AlbumCardItem item, bool selected)
    {
        item.IsSelected = selected;
        if (selected)
        {
            _selectedAlbumIds.Add(item.Album.Id);
        }
        else
        {
            _selectedAlbumIds.Remove(item.Album.Id);
        }
    }

    private void ClearSelectionItems()
    {
        _selectedAlbumIds.Clear();
        foreach (var card in _allCardItems)
        {
            card.IsSelected = false;
        }
    }

    public static Border CreateAlbumCard(ViewContext ctx, AlbumInfo album)
    {
        var card = new Border
        {
            Width = 172,
            Margin = new Thickness(0, 0, 14, 16),
            Padding = new Thickness(8),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(4),
            Cursor = Cursors.Hand,
            Tag = album
        };
        card.SetResourceReference(Border.BackgroundProperty, "CardBackgroundBrush");
        card.SetResourceReference(Border.BorderBrushProperty, "ControlBorderBrush");

        var stack = new StackPanel();
        var art = new ArtworkImage
        {
            Width = 154,
            Height = 154,
            GlyphSize = 36
        };
        art.SetSource(ctx.Services.Library.Artwork, album.ArtworkKey, 240);

        var titleTb = new TextBlock
        {
            Text = L.DisplayAlbum(album.Title),
            FontFamily = new FontFamily("Segoe UI"),
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis,
            Margin = new Thickness(0, 8, 0, 0)
        };
        titleTb.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");

        var artistTb = new TextBlock
        {
            Text = L.DisplayArtist(album.Artist),
            FontFamily = new FontFamily("Segoe UI"),
            FontSize = 12,
            TextTrimming = TextTrimming.CharacterEllipsis,
            Margin = new Thickness(0, 2, 0, 0)
        };
        artistTb.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");

        stack.Children.Add(art);
        stack.Children.Add(titleTb);
        stack.Children.Add(artistTb);
        card.Child = stack;

        card.MouseEnter += (_, _) =>
        {
            card.SetResourceReference(Border.BackgroundProperty, "CardHoverBrush");
            card.SetResourceReference(Border.BorderBrushProperty, "RevealBorderBrush");
        };
        card.MouseLeave += (_, _) =>
        {
            card.SetResourceReference(Border.BackgroundProperty, "CardBackgroundBrush");
            card.SetResourceReference(Border.BorderBrushProperty, "ControlBorderBrush");
        };
        card.MouseLeftButtonUp += (_, _) => ctx.OpenAlbum(album);

        card.ContextMenu = new ContextMenu();
        card.ContextMenuOpening += (_, e) =>
        {
            var menu = TrackMenuHelper.BuildTrackMenu(
                ctx.Services,
                album.TrackIds,
                null,
                ctx.OpenTextPrompt,
                openBatchTagEdit: ctx.OpenBatchTagEdit);
            e.Handled = true;
            menu.PlacementTarget = card;
            menu.IsOpen = true;
        };

        return card;
    }

    private List<string> GetSelectedTrackIds()
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var ids = new List<string>();
        foreach (var card in _allCardItems)
        {
            if (!_selectedAlbumIds.Contains(card.Album.Id)) continue;
            foreach (var id in card.Album.TrackIds)
            {
                if (seen.Add(id)) ids.Add(id);
            }
        }
        return ids;
    }

    private List<Track> GetSelectedEditableTracks()
    {
        if (_ctx is null) return [];
        return _ctx.Services.Library.GetTracks(GetSelectedTrackIds())
            .Where(t => !t.IsEphemeral && !Track.HasEphemeralIdPrefix(t.Id))
            .ToList();
    }

    private void UpdateSelectionBar()
    {
        int selectedAlbums = _selectedAlbumIds.Count;
        bool showBar = _allCardItems.Count > 0 && (_isSelectionMode || selectedAlbums > 0);
        SelectionBar.Visibility = showBar ? Visibility.Visible : Visibility.Collapsed;
        SelectionCountText.Text = L.Format("Select_SelectedCount", selectedAlbums);
        BatchEditTagsButton.IsEnabled = selectedAlbums > 0 && GetSelectedEditableTracks().Count > 0;
        SelectAllButton.IsEnabled = _allCardItems.Count > 0;
        SelectAlbumsButton.Style = (Style)FindResource(_isSelectionMode ? "Win10PrimaryButtonStyle" : "Win10ButtonStyle");
    }

    private void AlbumRowsList_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.A && (Keyboard.Modifiers & ModifierKeys.Control) != 0)
        {
            SelectAll_Click(sender, e);
            e.Handled = true;
        }
        else if (e.Key == Key.Escape && (_isSelectionMode || _selectedAlbumIds.Count > 0))
        {
            CancelSelection_Click(sender, e);
            e.Handled = true;
        }
    }

    private void SelectAlbums_Click(object sender, RoutedEventArgs e)
    {
        _isSelectionMode = !_isSelectionMode;
        if (!_isSelectionMode)
        {
            CancelSelection_Click(sender, e);
        }
        else
        {
            UpdateSelectionBar();
        }
    }

    private void SelectAll_Click(object sender, RoutedEventArgs e)
    {
        if (_allCardItems.Count == 0) return;
        _isSelectionMode = true;
        foreach (var card in _allCardItems)
        {
            SelectCardItem(card, true);
        }
        UpdateSelectionBar();
    }

    private void BatchEditTags_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        var tracks = GetSelectedEditableTracks();
        if (tracks.Count == 0) return;
        MultiSelectUiHelper.OpenBatchTagEdit(_ctx, tracks);
    }

    private void CancelSelection_Click(object sender, RoutedEventArgs e)
    {
        _isSelectionMode = false;
        ClearSelectionItems();
        UpdateSelectionBar();
    }
}
