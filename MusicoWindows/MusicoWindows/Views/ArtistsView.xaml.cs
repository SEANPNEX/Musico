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
using MusicoWindows.Stores;

namespace MusicoWindows.Views;

public sealed class ArtistRowItem
{
    public string ArtistName { get; init; } = string.Empty;
    public string DisplayName { get; init; } = string.Empty;
    public string MetaText { get; init; } = string.Empty;
    public ArtworkCache? ArtworkCache { get; init; }
    public string? ArtworkKey { get; init; }
}

public partial class ArtistsView : UserControl
{
    private ViewContext? _ctx;
    private bool _refreshQueued;

    public ArtistsView()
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
        LocalizationManager.LanguageChanged -= OnLanguageChanged;
        if (_ctx is null) return;
        _ctx.Services.Library.PropertyChanged -= OnLibraryChanged;
    }

    private void OnLanguageChanged(ResolvedLanguage _) => Refresh();

    private void OnLibraryChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(LibraryStore.Artists))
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
        var artists = lib.Artists;
        CountText.Text = L.ArtistsCount(artists.Count);

        if (artists.Count == 0)
        {
            ArtistsList.ItemsSource = null;
            ArtistsList.Visibility = Visibility.Collapsed;
            EmptyState.Visibility = Visibility.Visible;
            return;
        }

        ArtistsList.Visibility = Visibility.Visible;
        EmptyState.Visibility = Visibility.Collapsed;

        var rows = new List<ArtistRowItem>(artists.Count);
        foreach (string artist in artists)
        {
            var tracks = lib.GetTracksByArtist(artist);
            var albums = lib.GetAlbumsByArtist(artist);

            string? artKey = null;
            for (int i = 0; i < albums.Count; i++)
            {
                if (!string.IsNullOrEmpty(albums[i].ArtworkKey))
                {
                    artKey = albums[i].ArtworkKey;
                    break;
                }
            }
            if (artKey is null)
            {
                for (int i = 0; i < tracks.Count; i++)
                {
                    if (!string.IsNullOrEmpty(tracks[i].ArtworkKey))
                    {
                        artKey = tracks[i].ArtworkKey;
                        break;
                    }
                }
            }

            rows.Add(new ArtistRowItem
            {
                ArtistName = artist,
                DisplayName = L.DisplayArtist(artist),
                MetaText = $"{L.AlbumsCount(albums.Count)} · {L.SongsCount(tracks.Count)}",
                ArtworkCache = lib.Artwork,
                ArtworkKey = artKey
            });
        }

        ArtistsList.ItemsSource = rows;
    }

    private void ArtistRow_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is Border b)
        {
            b.SetResourceReference(Border.BackgroundProperty, "SubtleHoverBrush");
            b.SetResourceReference(Border.BorderBrushProperty, "RevealBorderBrush");
        }
    }

    private void ArtistRow_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is Border b)
        {
            b.Background = Brushes.Transparent;
            b.BorderBrush = Brushes.Transparent;
        }
    }

    private void ArtistRow_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: ArtistRowItem item }) return;
        _ctx.OpenArtist(item.ArtistName);
    }

    private void ArtistRow_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: ArtistRowItem item } border) return;
        var trackIds = _ctx.Services.Library.GetTracksByArtist(item.ArtistName).Select(t => t.Id).ToList();
        var menu = TrackMenuHelper.BuildTrackMenu(
            _ctx.Services,
            trackIds,
            null,
            _ctx.OpenTextPrompt);
        menu.PlacementTarget = border;
        menu.IsOpen = true;
        e.Handled = true;
    }
}
