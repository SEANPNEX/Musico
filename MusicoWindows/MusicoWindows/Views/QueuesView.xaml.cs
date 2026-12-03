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

public sealed class QueueTrackRowItem
{
    public int Index { get; init; }
    public Guid QueueId { get; init; }
    public int TotalCount { get; init; }
    public Track? Track { get; init; }
    public bool IsMissing => Track is null;
    public string MissingText { get; init; } = string.Empty;
    public Visibility MissingVisibility => IsMissing ? Visibility.Visible : Visibility.Collapsed;
    public Visibility TrackVisibility => IsMissing ? Visibility.Collapsed : Visibility.Visible;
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
    public bool CanMoveUp => Index > 0;
    public bool CanMoveDown => Index < TotalCount - 1;
    public bool IsCompact { get; init; }
    public Visibility ReorderButtonsVisibility => IsCompact ? Visibility.Collapsed : Visibility.Visible;
    public Visibility DurationVisibility => IsCompact ? Visibility.Collapsed : Visibility.Visible;
    public Thickness TitleMargin => IsCompact ? new Thickness(8, 0, 6, 0) : new Thickness(12, 0, 12, 0);
    public Thickness RowPadding => IsCompact ? new Thickness(6, 6, 6, 6) : new Thickness(10, 7, 10, 7);
    public string MoveUpTooltip { get; init; } = string.Empty;
    public string MoveDownTooltip { get; init; } = string.Empty;
    public string RemoveTooltip { get; init; } = string.Empty;
}

public partial class QueuesView : UserControl
{
    private const string QueueDragDataFormat = "MusicoWindows.QueueTrackReorder";
    private sealed record QueueDragPayload(Guid QueueId, int SourceIndex);

    private ViewContext? _ctx;
    private bool _compact;
    private bool _suppressSortSelection;
    private bool _refreshQueued;
    private bool _refreshPending;
    private Point _dragStartPoint;
    private QueueTrackRowItem? _dragArmedItem;

    public QueuesView()
    {
        InitializeComponent();
        RebuildSortCombo(selectedIndex: 0);
        IsVisibleChanged += OnIsVisibleChanged;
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

    public bool Compact
    {
        get => _compact;
        set
        {
            _compact = value;
            HeaderBorder.Padding = value ? new Thickness(16, 12, 16, 10) : new Thickness(24, 20, 24, 14);
            TitleText.FontSize = value ? 16 : 24;
            QueuesSelectorPanel.Padding = value ? new Thickness(16, 10, 16, 10) : new Thickness(24, 12, 24, 12);
            if (value)
            {
                QueuesSelectorPanel.Background = Brushes.Transparent;
            }
            else
            {
                QueuesSelectorPanel.SetResourceReference(Border.BackgroundProperty, "CardBackgroundBrush");
            }
            TracksList.Padding = value ? new Thickness(10, 8, 10, 8) : new Thickness(20, 12, 20, 12);
        }
    }

    public void Bind(ViewContext ctx)
    {
        Detach();
        _ctx = ctx;
        _ctx.Services.Queues.PropertyChanged += OnQueueStoreChanged;
        _ctx.Services.Player.PropertyChanged += OnPlayerChanged;
        _ctx.Services.Library.PropertyChanged += OnLibraryStoreChanged;
        LocalizationManager.LanguageChanged += OnLanguageChanged;
        Refresh();
    }

    private void OnIsVisibleChanged(object sender, DependencyPropertyChangedEventArgs e)
    {
        if (IsVisible && _refreshPending)
        {
            _refreshPending = false;
            Refresh();
        }
    }

    private void OnUnloaded(object sender, RoutedEventArgs e) => Detach();

    private void Detach()
    {
        _refreshQueued = false;
        LocalizationManager.LanguageChanged -= OnLanguageChanged;
        if (_ctx is null) return;
        _ctx.Services.Queues.PropertyChanged -= OnQueueStoreChanged;
        _ctx.Services.Player.PropertyChanged -= OnPlayerChanged;
        _ctx.Services.Library.PropertyChanged -= OnLibraryStoreChanged;
    }

    private void OnLanguageChanged(ResolvedLanguage _)
    {
        RebuildSortCombo();
        ScheduleCoalescedRefresh();
    }

    private void OnQueueStoreChanged(object? sender, PropertyChangedEventArgs e) => ScheduleCoalescedRefresh();

    private void OnLibraryStoreChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(LibraryStore.Tracks) or nameof(LibraryStore.Roots))
        {
            ScheduleCoalescedRefresh();
        }
    }

    private void OnPlayerChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(PlayerController.CurrentTrack)
            or nameof(PlayerController.IsPlaying))
        {
            ScheduleCoalescedRefresh();
        }
    }

    private void ScheduleCoalescedRefresh()
    {
        if (_ctx is null) return;
        if (!IsVisible)
        {
            _refreshPending = true;
            return;
        }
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
        if (_ctx is null) return;
        if (!IsVisible)
        {
            _refreshPending = true;
            return;
        }
        _refreshPending = false;

        var services = _ctx.Services;
        var viewed = services.Queues.Viewed;

        SubtitleText.Text = $"{viewed.Name} · {L.SongsCount(viewed.TrackIds.Count)}";
        ClearButton.IsEnabled = viewed.TrackIds.Count > 0;
        DeleteButton.IsEnabled = services.Queues.Queues.Count > 1;
        SortCombo.IsEnabled = viewed.TrackIds.Count > 1;

        int modeIndex = 0;
        for (int i = 0; i < TrackSorter.AllModes.Count; i++)
        {
            if (TrackSorter.AllModes[i] == viewed.SortMode)
            {
                modeIndex = i;
                break;
            }
        }
        _suppressSortSelection = true;
        SortCombo.SelectedIndex = modeIndex;
        _suppressSortSelection = false;

        BuildQueueChips(services);
        BuildQueueTracks(services, viewed);
    }

    private void BuildQueueChips(AppServices services)
    {
        QueueCardsPanel.Children.Clear();
        foreach (var q in services.Queues.Queues)
        {
            bool isPlayingQueue = q.Id == services.Queues.ActiveId;
            bool isViewedQueue = q.Id == services.Queues.ViewedQueueId;
            bool isAudioPlaying = isPlayingQueue && services.Player.IsPlaying;
            Guid qid = q.Id;

            string summary = L.Get("Queues_EmptyChip");
            if (q.CurrentTrackId is string tid && services.Library.GetTrack(tid) is { } current)
            {
                double pos = isPlayingQueue ? services.Player.CurrentTimeSeconds : q.PositionSeconds;
                summary = $"{L.SongsCount(q.TrackIds.Count)} · {current.Title} ({TimeFormatter.Format(pos)})";
            }

            var chip = new Border
            {
                Margin = new Thickness(0, 0, 8, 6),
                Padding = isViewedQueue ? new Thickness(9, 5, 9, 5) : new Thickness(10, 6, 10, 6),
                BorderThickness = isViewedQueue ? new Thickness(2) : new Thickness(1),
                CornerRadius = new CornerRadius(4),
                Cursor = Cursors.Hand,
                ClipToBounds = true,
                MaxWidth = _compact ? 256 : 320
            };
            chip.SetResourceReference(Border.BackgroundProperty, isViewedQueue ? "AccentSubtleBrush" : "ContentBackgroundBrush");
            chip.SetResourceReference(Border.BorderBrushProperty, isViewedQueue ? "AccentBrush" : "ControlBorderBrush");

            var stack = new StackPanel();
            var topRow = new Grid();
            topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            if (isPlayingQueue)
            {
                var speaker = new TextBlock
                {
                    Text = "\uE767",
                    FontFamily = (FontFamily)FindResource("Win10GlyphFont"),
                    FontSize = 12,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 5, 0)
                };
                speaker.SetResourceReference(TextBlock.ForegroundProperty, "AccentBrush");
                Grid.SetColumn(speaker, 0);
                topRow.Children.Add(speaker);
            }

            var nameTb = new TextBlock
            {
                Text = q.Name,
                FontFamily = (FontFamily)FindResource("Win10Font"),
                FontSize = 13,
                FontWeight = isViewedQueue ? FontWeights.SemiBold : FontWeights.Normal,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center
            };
            nameTb.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
            Grid.SetColumn(nameTb, 1);
            topRow.Children.Add(nameTb);

            if (isPlayingQueue)
            {
                var badge = new Border
                {
                    Margin = new Thickness(6, 0, 0, 0),
                    Padding = new Thickness(5, 1, 5, 1),
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(4),
                    VerticalAlignment = VerticalAlignment.Center
                };
                badge.SetResourceReference(Border.BackgroundProperty, isAudioPlaying ? "AccentBrush" : "AccentSubtleBrush");
                badge.SetResourceReference(Border.BorderBrushProperty, "AccentBrush");

                var badgeTb = new TextBlock
                {
                    Text = isAudioPlaying ? L.Get("Queues_PlayingBadge") : L.Get("Queues_CurrentBadge"),
                    FontFamily = (FontFamily)FindResource("Win10Font"),
                    FontSize = 9.5,
                    FontWeight = FontWeights.SemiBold
                };
                badgeTb.SetResourceReference(TextBlock.ForegroundProperty, isAudioPlaying ? "TextOnAccentBrush" : "AccentBrush");
                badge.Child = badgeTb;
                Grid.SetColumn(badge, 2);
                topRow.Children.Add(badge);
            }

            var sumTb = new TextBlock
            {
                Text = summary,
                FontFamily = (FontFamily)FindResource("Win10Font"),
                FontSize = 11,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 2, 0, 0)
            };
            sumTb.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");

            stack.Children.Add(topRow);
            stack.Children.Add(sumTb);
            chip.Child = stack;

            chip.MouseLeftButtonUp += (_, _) => services.Queues.SelectViewedQueue(qid);
            chip.MouseEnter += (_, _) =>
            {
                if (!isViewedQueue) chip.SetResourceReference(Border.BorderBrushProperty, "RevealBorderBrush");
            };
            chip.MouseLeave += (_, _) =>
            {
                chip.SetResourceReference(Border.BorderBrushProperty, isViewedQueue ? "AccentBrush" : "ControlBorderBrush");
            };

            PlayQueue capturedQueue = q;
            chip.ContextMenu = new ContextMenu();
            chip.ContextMenuOpening += (_, e) =>
            {
                var menu = new ContextMenu();
                menu.Items.Add(TrackMenuHelper.CreateItem(L.Get("Common_RenameEllipsis"), "\uE70F", () => PromptRename(capturedQueue)));
                if (services.Queues.Queues.Count > 1)
                {
                    menu.Items.Add(TrackMenuHelper.CreateItem(L.Get("Common_Delete"), "\uE74D", () => services.Player.DeleteQueue(qid)));
                }
                e.Handled = true;
                menu.PlacementTarget = chip;
                menu.IsOpen = true;
            };

            QueueCardsPanel.Children.Add(chip);
        }
    }

    private void BuildQueueTracks(AppServices services, PlayQueue viewed)
    {
        if (viewed.TrackIds.Count == 0)
        {
            TracksList.ItemsSource = null;
            TracksList.Visibility = Visibility.Collapsed;
            EmptyState.Visibility = Visibility.Visible;
            return;
        }

        TracksList.Visibility = Visibility.Visible;
        EmptyState.Visibility = Visibility.Collapsed;

        bool isPlayingQueue = viewed.Id == services.Queues.ActiveId;
        Guid viewedId = viewed.Id;
        int totalCount = viewed.TrackIds.Count;
        var lib = services.Library;
        var accentSubtle = (Brush)FindResource("AccentSubtleBrush");
        var subtleFill = (Brush)FindResource("SubtleFillBrush");
        var accentBrush = (Brush)FindResource("AccentBrush");
        var primaryBrush = (Brush)FindResource("TextPrimaryBrush");
        string missingLabel = L.Get("Queues_MissingSong");
        string moveUpTooltip = L.Get("Common_MoveUp");
        string moveDownTooltip = L.Get("Common_MoveDown");
        string removeTooltip = L.Get("Queues_RemoveFromQueue");

        var rootAvailability = new Dictionary<Guid, bool>(lib.Roots.Count);
        foreach (var root in lib.Roots)
        {
            rootAvailability[root.Id] = lib.IsAvailable(root);
        }

        var items = new List<QueueTrackRowItem>(totalCount);
        for (int i = 0; i < totalCount; i++)
        {
            string id = viewed.TrackIds[i];
            var track = lib.GetTrack(id);
            if (track is null)
            {
                items.Add(new QueueTrackRowItem
                {
                    Index = i,
                    QueueId = viewedId,
                    TotalCount = totalCount,
                    Track = null,
                    MissingText = missingLabel
                });
                continue;
            }

            bool isCurrent = isPlayingQueue && viewed.CurrentIndex == i;
            bool isPlaying = isCurrent && services.Player.IsPlaying;
            bool isAvail = rootAvailability.TryGetValue(track.RootId, out bool avail)
                ? avail
                : lib.IsAvailable(track);

            items.Add(new QueueTrackRowItem
            {
                Index = i,
                QueueId = viewedId,
                TotalCount = totalCount,
                Track = track,
                Title = track.Title,
                Subtitle = L.DisplayArtist(track.Artist),
                DurationText = TimeFormatter.Format(track.DurationSeconds),
                ArtworkCache = lib.Artwork,
                ArtworkKey = track.ArtworkKey,
                ThumbnailCache = services.Thumbnails,
                RemoteArtworkUrl = track.RemoteArtworkUrl,
                IsCurrent = isCurrent,
                IsPlaying = isPlaying,
                IsAvailable = isAvail,
                IsCompact = _compact,
                RowBackground = isCurrent ? accentSubtle : subtleFill,
                TitleBrush = isCurrent ? accentBrush : primaryBrush,
                MoveUpTooltip = moveUpTooltip,
                MoveDownTooltip = moveDownTooltip,
                RemoveTooltip = removeTooltip
            });
        }

        TracksList.ItemsSource = items;
    }

    private void QueueRow_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is Border b)
        {
            b.SetResourceReference(Border.BackgroundProperty, "SubtleHoverBrush");
            b.SetResourceReference(Border.BorderBrushProperty, "RevealBorderBrush");
        }
    }

    private void QueueRow_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is Border { DataContext: QueueTrackRowItem item } b)
        {
            b.Background = item.RowBackground;
            b.BorderBrush = Brushes.Transparent;
        }
    }

    private void QueueRow_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: QueueTrackRowItem { Track: not null } item }) return;
        if (!item.IsAvailable) return;
        _ctx.Services.Player.PlayTrack(item.QueueId, item.Index);
    }

    private void QueueRow_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: QueueTrackRowItem { Track: { } track } item } border) return;
        var services = _ctx.Services;
        var menu = TrackMenuHelper.BuildTrackMenu(
            services,
            [track.Id],
            track.IsEphemeral ? null : track.Id,
            _ctx.OpenTextPrompt,
            m =>
            {
                m.Items.Add(new Separator());
                m.Items.Add(TrackMenuHelper.CreateItem(L.Get("Queues_RemoveFromQueue"), "\uE74D",
                    () => services.Player.RemoveFromQueue(item.QueueId, item.Index)));
            },
            _ctx.OpenSaveCloudTrack,
            _ctx.OpenSongInfo,
            explicitTrack: track,
            targetQueueId: item.QueueId);
        menu.PlacementTarget = border;
        menu.IsOpen = true;
        e.Handled = true;
    }

    private void MoveUp_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (_ctx is null || sender is not Button { DataContext: QueueTrackRowItem item } || !item.CanMoveUp) return;
        _ctx.Services.Player.MoveInQueue(item.QueueId, item.Index, item.Index - 1);
    }

    private void MoveDown_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (_ctx is null || sender is not Button { DataContext: QueueTrackRowItem item } || !item.CanMoveDown) return;
        _ctx.Services.Player.MoveInQueue(item.QueueId, item.Index, item.Index + 1);
    }

    private void RemoveRow_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (_ctx is null || sender is not Button { DataContext: QueueTrackRowItem item }) return;
        _ctx.Services.Player.RemoveFromQueue(item.QueueId, item.Index);
    }

    private void DragHandle_PreviewMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: QueueTrackRowItem item })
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

        var payload = new QueueDragPayload(_dragArmedItem.QueueId, _dragArmedItem.Index);
        _dragArmedItem = null;
        if (sender is DependencyObject dragSource)
        {
            var data = new DataObject(QueueDragDataFormat, payload);
            DragDrop.DoDragDrop(dragSource, data, DragDropEffects.Move);
        }
    }

    private void QueueRow_DragOver(object sender, DragEventArgs e)
    {
        if (sender is not Border { DataContext: QueueTrackRowItem item } border) return;
        if (!e.Data.GetDataPresent(QueueDragDataFormat) ||
            e.Data.GetData(QueueDragDataFormat) is not QueueDragPayload payload ||
            payload.QueueId != item.QueueId)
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

    private void QueueRow_DragLeave(object sender, DragEventArgs e)
    {
        if (sender is Border border)
        {
            SetDropIndicators(border, false, false);
        }
    }

    private void QueueRow_Drop(object sender, DragEventArgs e)
    {
        if (sender is not Border { DataContext: QueueTrackRowItem item } border) return;
        SetDropIndicators(border, false, false);
        if (_ctx is null ||
            !e.Data.GetDataPresent(QueueDragDataFormat) ||
            e.Data.GetData(QueueDragDataFormat) is not QueueDragPayload payload ||
            payload.QueueId != item.QueueId)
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
            _ctx.Services.Player.MoveInQueue(item.QueueId, fromIndex, targetIndex);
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
        _ctx.Services.Player.SortQueue(_ctx.Services.Queues.ViewedQueueId, TrackSorter.AllModes[idx]);
    }

    private void NewQueue_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        Guid id = _ctx.Services.Queues.AddQueue(null);
        _ctx.Services.Queues.SelectViewedQueue(id);
    }

    private void RenameQueue_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        PromptRename(_ctx.Services.Queues.Viewed);
    }

    private void PromptRename(PlayQueue queue)
    {
        if (_ctx is null) return;
        Guid qid = queue.Id;
        _ctx.OpenTextPrompt(
            L.Get("Queues_RenameTitle"),
            L.Get("Queues_RenameMessage"),
            queue.Name,
            L.Get("Common_Rename"),
            name => _ctx.Services.Queues.Rename(qid, name));
    }

    private void DeleteQueue_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _ctx.Services.Queues.Queues.Count <= 1) return;
        var viewed = _ctx.Services.Queues.Viewed;
        _ctx.Services.Player.DeleteQueue(viewed.Id);
    }

    private void ClearQueue_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        var viewed = _ctx.Services.Queues.Viewed;
        Guid targetId = viewed.Id;
        string queueName = viewed.Name;
        var savedIds = viewed.TrackIds.ToList();
        int savedIndex = viewed.CurrentIndex ?? 0;
        double savedPos = targetId == _ctx.Services.Queues.ActiveId
            ? _ctx.Services.Player.CurrentTimeSeconds
            : viewed.PositionSeconds;
        var savedSort = viewed.SortMode;

        _ctx.OpenConfirm(
            L.Format("Queues_ClearConfirmTitle", queueName),
            L.Format("Queues_ClearConfirmMessage", queueName),
            L.Get("Queues_ClearConfirmAction"),
            () =>
            {
                _ctx.Services.Player.ClearQueue(targetId);
                if (savedIds.Count > 0)
                {
                    _ctx.ShowToast?.Invoke(
                        L.Format("Toast_ClearedQueue", queueName),
                        L.Get("Common_Undo"),
                        () =>
                        {
                            _ctx.Services.Queues.Update(targetId, q =>
                            {
                                q.Replace(savedIds, savedIndex);
                                q.PositionSeconds = savedPos;
                                q.SortMode = savedSort;
                            });
                            if (targetId == _ctx.Services.Queues.ActiveId)
                            {
                                _ctx.Services.Player.Restore();
                            }
                        });
                }
            },
            true);
    }
}
