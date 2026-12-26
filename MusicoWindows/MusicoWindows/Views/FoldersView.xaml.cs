using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Microsoft.Win32;
using MusicoWindows.Cloud;
using MusicoWindows.Controls;
using MusicoWindows.Converters;
using MusicoWindows.Core;
using MusicoWindows.Extensions;
using MusicoWindows.Localization;
using MusicoWindows.Models;
using MusicoWindows.Stores;
using MusicoWindows.Theme;

namespace MusicoWindows.Views;

public sealed class FolderBannerItem
{
    public required LibraryRoot Root { get; init; }
    public string Title { get; init; } = string.Empty;
    public string Description { get; init; } = string.Empty;
    public string? BestRecoveryProviderId { get; init; }
    public string SwitchSourceLabel { get; init; } = string.Empty;
    public Visibility SwitchSourceVisibility => string.IsNullOrEmpty(BestRecoveryProviderId) ? Visibility.Collapsed : Visibility.Visible;
    public string ManageExtensionsLabel { get; init; } = string.Empty;
}

public sealed class FolderSubfolderItem
{
    public required LibraryRoot Root { get; init; }
    public string FolderName { get; init; } = string.Empty;
    public string ChildPath { get; init; } = string.Empty;
    public string CountText { get; init; } = string.Empty;
    public bool IsTrackedSubfolder { get; init; }
    public string CloudBadgeText { get; init; } = string.Empty;
    public Visibility CloudBadgeVisibility => string.IsNullOrEmpty(CloudBadgeText) ? Visibility.Collapsed : Visibility.Visible;
    public Visibility UpdateButtonVisibility => IsTrackedSubfolder ? Visibility.Visible : Visibility.Collapsed;
    public bool IsUpdateEnabled { get; init; }
    public string UpdateLabel { get; init; } = string.Empty;
    public string UpdateTooltip { get; init; } = string.Empty;
    public string RemoveLabel { get; init; } = string.Empty;
    public string RemoveTooltip { get; init; } = string.Empty;
}

public sealed class FolderTrackItem : INotifyPropertyChanged
{
    private bool _isCurrent;
    private bool _isPlaying;
    private Brush _rowBackground = Brushes.Transparent;
    private Brush _titleBrush = Brushes.White;
    private Visibility _selectionCheckVisibility = Visibility.Collapsed;

    public int Index { get; init; }
    public int TotalDirectTracks { get; init; }
    public Guid RootId { get; init; }
    public string FolderPath { get; init; } = string.Empty;
    public string LeafName { get; init; } = string.Empty;
    public required IReadOnlyList<string> DirectTrackIds { get; init; }
    public required Track Track { get; init; }
    public string Title { get; init; } = string.Empty;
    public string Subtitle { get; init; } = string.Empty;
    public string DurationText { get; init; } = string.Empty;
    public ArtworkCache? ArtworkCache { get; init; }
    public string? ArtworkKey { get; init; }
    public CloudThumbnailCache? ThumbnailCache { get; init; }
    public string? RemoteArtworkUrl { get; init; }
    public bool IsAvailable { get; init; } = true;
    public double RowOpacity => IsAvailable ? 1.0 : 0.42;
    public Visibility ActiveVisibility => _isCurrent ? Visibility.Visible : Visibility.Collapsed;
    public string StateGlyph => _isPlaying ? "\uE768" : "\uE769";
    public Visibility StateVisibility => _isCurrent ? Visibility.Visible : Visibility.Collapsed;
    public FontWeight TitleFontWeight => _isCurrent ? FontWeights.SemiBold : FontWeights.Normal;

    public bool IsCurrent
    {
        get => _isCurrent;
        set
        {
            if (_isCurrent == value) return;
            _isCurrent = value;
            OnPropertyChanged(nameof(IsCurrent));
            OnPropertyChanged(nameof(ActiveVisibility));
            OnPropertyChanged(nameof(StateVisibility));
            OnPropertyChanged(nameof(TitleFontWeight));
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

    public Visibility SelectionCheckVisibility
    {
        get => _selectionCheckVisibility;
        set
        {
            if (_selectionCheckVisibility == value) return;
            _selectionCheckVisibility = value;
            OnPropertyChanged(nameof(SelectionCheckVisibility));
        }
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    private void OnPropertyChanged(string propertyName) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
}

public partial class FoldersView : UserControl
{
    private const string FolderDragDataFormat = "MusicoWindows.FolderTrackReorder";
    private sealed record FolderDragPayload(Guid RootId, string FolderPath, int SourceIndex);

    private ViewContext? _ctx;
    private Guid? _currentRootId;
    private string _currentPath = string.Empty;
    private bool _suppressSortSelection;
    private bool _isSelectionMode;
    private bool _suppressSelectionChanged;
    private int _directTrackCount;
    private bool _refreshQueued;
    private DispatcherTimer? _syncRefreshTimer;
    private List<FolderTrackItem> _currentTrackItems = new();
    private readonly Dictionary<string, FolderTrackItem> _trackItemById = new(StringComparer.Ordinal);
    private string? _activeTrackId;
    private Point _dragStartPoint;
    private FolderTrackItem? _dragArmedItem;

    public FoldersView()
    {
        InitializeComponent();
        RebuildSortCombo(selectedIndex: 1);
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

    public void Bind(ViewContext ctx)
    {
        Detach();
        _ctx = ctx;
        _ctx.Services.Library.PropertyChanged += OnLibraryChanged;
        _ctx.Services.Library.CloudRootMerged += OnCloudRootMerged;
        _ctx.Services.Player.PropertyChanged += OnPlayerChanged;
        LocalizationManager.LanguageChanged += OnLanguageChanged;
        PrioritizeCurrentCloudFolder();
        Refresh();
    }

    public void ResetToRoots()
    {
        bool wasDrilled = _currentRootId is not null;
        _currentRootId = null;
        _currentPath = string.Empty;
        _isSelectionMode = false;
        ClearTracksList();
        Refresh();
        if (wasDrilled)
        {
            Win10Animations.AnimateSlideX(ContentStack, -24);
        }
    }

    private void OnUnloaded(object sender, RoutedEventArgs e) => Detach();

    private void Detach()
    {
        _syncRefreshTimer?.Stop();
        _syncRefreshTimer = null;
        _refreshQueued = false;
        LocalizationManager.LanguageChanged -= OnLanguageChanged;
        if (_ctx is null) return;
        _ctx.Services.Library.PropertyChanged -= OnLibraryChanged;
        _ctx.Services.Library.CloudRootMerged -= OnCloudRootMerged;
        _ctx.Services.Player.PropertyChanged -= OnPlayerChanged;
    }

    private void OnLanguageChanged(ResolvedLanguage _)
    {
        RebuildSortCombo();
        Refresh();
    }

    private void OnLibraryChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(LibraryStore.IsScanning) or nameof(LibraryStore.ScanDone) or nameof(LibraryStore.ScanTotal))
        {
            if (!Dispatcher.CheckAccess())
            {
                Dispatcher.BeginInvoke(DispatcherPriority.Background, new Action(UpdateScanBanner));
                return;
            }
            UpdateScanBanner();
            return;
        }

        if (e.PropertyName is not (
            nameof(LibraryStore.Tracks) or
            nameof(LibraryStore.Roots) or
            nameof(CloudSyncProgress)))
        {
            return;
        }

        if (!Dispatcher.CheckAccess())
        {
            Dispatcher.BeginInvoke(DispatcherPriority.Background, new Action(ScheduleCoalescedRefresh));
            return;
        }
        ScheduleCoalescedRefresh();
    }

    private void ScheduleCoalescedRefresh()
    {
        if (_ctx is null) return;
        bool hasActiveCloudSync = _ctx.Services.Library.Roots.Any(r =>
            r.IsCloud && _ctx.Services.Library.GetCloudSyncProgress(r.Id) is { IsCompleted: false });

        if (hasActiveCloudSync)
        {
            if (_syncRefreshTimer is null)
            {
                _syncRefreshTimer = new DispatcherTimer(DispatcherPriority.Background, Dispatcher)
                {
                    Interval = TimeSpan.FromMilliseconds(600)
                };
                _syncRefreshTimer.Tick += (_, _) =>
                {
                    _syncRefreshTimer?.Stop();
                    _refreshQueued = false;
                    Refresh();
                };
            }
            if (!_syncRefreshTimer.IsEnabled)
            {
                _syncRefreshTimer.Start();
            }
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

    private void PrioritizeCurrentCloudFolder()
    {
        if (_ctx is null || _currentRootId is not Guid rid) return;
        var lib = _ctx.Services.Library;
        var root = lib.GetRoot(rid);
        if (root is { IsCloud: true })
        {
            lib.PrioritizeCloudFolder(rid, _currentPath);
        }
    }

    private void OnCloudRootMerged(Guid oldCloudRootId, Guid targetRootId, string targetRelativePath)
    {
        if (!Dispatcher.CheckAccess())
        {
            Dispatcher.BeginInvoke(() => OnCloudRootMerged(oldCloudRootId, targetRootId, targetRelativePath));
            return;
        }
        if (_ctx is null || _currentRootId != oldCloudRootId) return;
        _currentRootId = targetRootId;
        _currentPath = LibraryRoot.NormalizeFolderPath(targetRelativePath);
        Refresh();
    }

    private void OnPlayerChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(PlayerController.CurrentTrack) or nameof(PlayerController.IsPlaying))
        {
            if (_currentRootId != null) UpdateActiveTrackVisuals();
        }
    }

    private void UpdateActiveTrackVisuals()
    {
        if (_ctx is null || _trackItemById.Count == 0) return;

        string? nextId = _ctx.Services.Player.CurrentTrack?.Id;
        bool playerIsPlaying = _ctx.Services.Player.IsPlaying;
        var accentSubtle = (Brush)FindResource("AccentSubtleBrush");
        var subtleFill = (Brush)FindResource("SubtleFillBrush");
        var accentBrush = (Brush)FindResource("AccentBrush");
        var primaryBrush = (Brush)FindResource("TextPrimaryBrush");

        if (_activeTrackId is not null &&
            !string.Equals(_activeTrackId, nextId, StringComparison.Ordinal) &&
            _trackItemById.TryGetValue(_activeTrackId, out var prevItem))
        {
            prevItem.IsCurrent = false;
            prevItem.IsPlaying = false;
            prevItem.RowBackground = subtleFill;
            prevItem.TitleBrush = primaryBrush;
        }

        if (nextId is not null && _trackItemById.TryGetValue(nextId, out var nextItem))
        {
            nextItem.IsCurrent = true;
            nextItem.IsPlaying = playerIsPlaying;
            nextItem.RowBackground = accentSubtle;
            nextItem.TitleBrush = accentBrush;
        }

        _activeTrackId = nextId;
    }

    private void UpdateScanBanner()
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;

        if (lib.IsScanning)
        {
            ScanBanner.Visibility = Visibility.Visible;
            if (lib.ScanTotal > 0)
            {
                ScanStatusText.Text = L.Format("Folders_ScanningProgress", lib.ScanDone, lib.ScanTotal);
                ScanProgressBar.IsIndeterminate = false;
                ScanProgressBar.Maximum = lib.ScanTotal;
                ScanProgressBar.Value = lib.ScanDone;
            }
            else
            {
                ScanStatusText.Text = L.Get("Folders_ScanningDefault");
                ScanProgressBar.IsIndeterminate = true;
            }
        }
        else if (_currentRootId is Guid activeSyncRootId &&
                 lib.GetCloudSyncProgress(activeSyncRootId) is { IsCompleted: false } activeSync)
        {
            ScanBanner.Visibility = Visibility.Visible;
            if (activeSync.FoldersTotal > 0)
            {
                ScanStatusText.Text = L.Format(
                    "Folders_CloudSyncProgress",
                    activeSync.FoldersDone,
                    activeSync.FoldersTotal,
                    L.SongsCount(activeSync.TracksDiscovered));
                ScanProgressBar.IsIndeterminate = false;
                ScanProgressBar.Maximum = activeSync.FoldersTotal;
                ScanProgressBar.Value = activeSync.FoldersDone;
            }
            else
            {
                ScanStatusText.Text = L.Get("Folders_CloudSyncLoadingTitle");
                ScanProgressBar.IsIndeterminate = true;
            }
        }
        else
        {
            ScanBanner.Visibility = Visibility.Collapsed;
        }
        RescanButton.IsEnabled = !lib.IsScanning;
    }

    public void Refresh()
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;

        UpdateScanBanner();

        // If drilled root was removed, jump back to roots
        if (_currentRootId is Guid rid)
        {
            var activeRoot = lib.GetRoot(rid);
            if (activeRoot is null)
            {
                _currentRootId = null;
                _currentPath = string.Empty;
            }
            else
            {
                while (!string.IsNullOrEmpty(_currentPath) && activeRoot.IsExcluded(_currentPath))
                {
                    int slash = _currentPath.LastIndexOf('/');
                    _currentPath = slash >= 0 ? _currentPath[..slash] : string.Empty;
                }
            }
        }

        if (_currentRootId is Guid activeRootId)
        {
            RenderFolderContents(activeRootId);
        }
        else
        {
            RenderRoots();
        }
    }

    private void RenderRoots()
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;

        TitleText.Text = L.Get("Folders_Title");
        SubtitleText.Text = L.Get("Folders_RootsSubtitle");
        DrillBar.Visibility = Visibility.Collapsed;
        _isSelectionMode = false;
        _directTrackCount = 0;
        ClearTracksList();
        ContentStack.Children.Clear();
        RootsScroll.Visibility = Visibility.Visible;
        UpdateSelectionBar();

        var trackCountByRoot = new Dictionary<Guid, int>();
        foreach (var track in lib.Tracks)
        {
            trackCountByRoot.TryGetValue(track.RootId, out int c);
            trackCountByRoot[track.RootId] = c + 1;
        }

        foreach (var root in lib.Roots)
        {
            bool available = lib.IsAvailable(root);
            int count = trackCountByRoot.GetValueOrDefault(root.Id);
            Guid rootId = root.Id;

            var card = new Border
            {
                Margin = new Thickness(0, 0, 0, 8),
                Padding = new Thickness(16, 14, 16, 14),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(4),
                Cursor = Cursors.Hand
            };
            card.SetResourceReference(Border.BackgroundProperty, "CardBackgroundBrush");
            card.SetResourceReference(Border.BorderBrushProperty, "ControlBorderBrush");

            var grid = new Grid();
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(36) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

            var icon = new TextBlock
            {
                Text = root.Kind == RootKind.AppFolder
                    ? "\uE8D6"
                    : root.IsCloud
                        ? "\uE753"
                        : "\uE8B7",
                FontFamily = (FontFamily)FindResource("Win10GlyphFont"),
                FontSize = 20,
                VerticalAlignment = VerticalAlignment.Center
            };
            icon.SetResourceReference(TextBlock.ForegroundProperty, available ? "AccentBrush" : "WarningTextBrush");
            Grid.SetRow(icon, 0);
            Grid.SetColumn(icon, 0);

            var info = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 0, 0) };
            var titleRow = new Grid { VerticalAlignment = VerticalAlignment.Center };
            titleRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            titleRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var nameTb = new TextBlock
            {
                Text = L.DisplayRootName(root),
                FontFamily = (FontFamily)FindResource("Win10Font"),
                FontSize = 15,
                FontWeight = FontWeights.SemiBold,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center
            };
            nameTb.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
            Grid.SetColumn(nameTb, 0);
            titleRow.Children.Add(nameTb);

            if (root.IsCloud || root.IsCloudTrackedLocal)
            {
                var badge = CreateCloudBadge(root.EffectiveProviderId, root.EffectiveCloudKind ?? root.Kind, isLocal: !root.IsCloud);
                Grid.SetColumn(badge, 1);
                titleRow.Children.Add(badge);
            }

            string locationDisplay = root.IsCloud
                ? (root.SourceUrl ?? root.Path ?? string.Empty)
                : root.IsCloudTrackedLocal && !string.IsNullOrWhiteSpace(root.SourceUrl)
                    ? $"{root.Path ?? string.Empty} · {root.SourceUrl}"
                    : (root.Path ?? string.Empty);
            var sync = root.IsCloud ? lib.GetCloudSyncProgress(root.Id) : null;
            string? syncSuffix = sync is { IsCompleted: false }
                ? L.Format("Folders_CloudSyncCompact", sync.FoldersDone, sync.FoldersTotal, L.SongsCount(sync.TracksDiscovered))
                : null;
            var detailTb = new TextBlock
            {
                Text = available
                    ? (syncSuffix is not null
                        ? $"{L.SongsCount(count)} · {syncSuffix} · {locationDisplay}"
                        : $"{L.SongsCount(count)} · {locationDisplay}")
                    : root.IsCloud
                        ? L.Get("Folders_ExtensionUnavailable")
                        : L.Get("Folders_Unavailable"),
                FontFamily = (FontFamily)FindResource("Win10Font"),
                FontSize = 12,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 3, 0, 0)
            };
            detailTb.SetResourceReference(TextBlock.ForegroundProperty, available ? "TextSecondaryBrush" : "WarningTextBrush");

            info.Children.Add(titleRow);
            info.Children.Add(detailTb);
            Grid.SetRow(info, 0);
            Grid.SetColumn(info, 1);

            var actions = new WrapPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 10, 0, 0) };
            if (!available && root.Kind == RootKind.Picked)
            {
                var locateBtn = new Button
                {
                    Content = L.Get("Folders_LocateAgain"),
                    Style = (Style)FindResource("Win10ButtonStyle"),
                    Margin = new Thickness(0, 0, 8, 4)
                };
                locateBtn.Click += (_, e) =>
                {
                    e.Handled = true;
                    _ = UiActionRunner.RunSafeAsync(
                        () => PickAndRelocateAsync(rootId),
                        "FoldersView.LocateAgainButton",
                        _ctx?.ShowToast);
                };
                actions.Children.Add(locateBtn);
            }
            else if (!available && root.IsCloud)
            {
                var recoveryMatches = lib.GetCompatibleRecoveryProviders(root);
                if (recoveryMatches.Count > 0)
                {
                    var bestMatchId = recoveryMatches[0].ProviderId;
                    var switchBtn = new Button
                    {
                        Content = L.Get("Folders_SwitchSource"),
                        Style = (Style)FindResource("Win10PrimaryButtonStyle"),
                        Margin = new Thickness(0, 0, 8, 4)
                    };
                    switchBtn.Click += (_, e) =>
                    {
                        e.Handled = true;
                        PromptEditCloudSource(root, string.Empty, bestMatchId);
                    };
                    actions.Children.Add(switchBtn);
                }

                var extBtn = new Button
                {
                    Content = L.Get("Folders_ManageExtensions"),
                    Style = (Style)FindResource("Win10ButtonStyle"),
                    Margin = new Thickness(0, 0, 8, 4)
                };
                extBtn.Click += (_, e) =>
                {
                    e.Handled = true;
                    _ctx.OpenExtensions?.Invoke();
                };
                actions.Children.Add(extBtn);
            }

            if (root.IsCloud)
            {
                var saveBtn = new Button
                {
                    Style = (Style)FindResource("Win10ButtonStyle"),
                    ToolTip = L.Get("Folders_SaveCloudTooltip"),
                    Margin = new Thickness(0, 0, 8, 4),
                    IsEnabled = count > 0 && available
                };
                var saveContent = new StackPanel { Orientation = Orientation.Horizontal };
                saveContent.Children.Add(new TextBlock
                {
                    Text = "\uE896",
                    FontFamily = (FontFamily)FindResource("Win10GlyphFont"),
                    FontSize = 12,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 6, 0)
                });
                saveContent.Children.Add(new TextBlock
                {
                    Text = L.Get("Folders_SaveToLocal"),
                    VerticalAlignment = VerticalAlignment.Center
                });
                saveBtn.Content = saveContent;
                saveBtn.Click += (_, e) =>
                {
                    e.Handled = true;
                    var tracksToSave = lib.GetTracksUnder(rootId, string.Empty);
                    _ctx.OpenSaveCloudPlaylist?.Invoke(root, tracksToSave, true);
                };
                actions.Children.Add(saveBtn);
            }

            if (root.IsCloudTrackedLocal && available)
            {
                var updateBtn = new Button
                {
                    Style = (Style)FindResource("Win10ButtonStyle"),
                    ToolTip = L.Get("Folders_UpdateFromCloud"),
                    Margin = new Thickness(0, 0, 8, 4)
                };
                var updateContent = new StackPanel { Orientation = Orientation.Horizontal };
                updateContent.Children.Add(new TextBlock
                {
                    Text = "\uE896",
                    FontFamily = (FontFamily)FindResource("Win10GlyphFont"),
                    FontSize = 12,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 6, 0)
                });
                updateContent.Children.Add(new TextBlock
                {
                    Text = L.Get("Folders_UpdateFromCloud"),
                    VerticalAlignment = VerticalAlignment.Center
                });
                updateBtn.Content = updateContent;
                updateBtn.Click += (_, e) =>
                {
                    e.Handled = true;
                    _ctx.OpenUpdateTrackedFolder?.Invoke(root);
                };
                actions.Children.Add(updateBtn);
            }

            var removeBtn = new Button
            {
                Style = (Style)FindResource("Win10ButtonStyle"),
                ToolTip = L.Get("Folders_RemoveFromLibraryTooltip"),
                Margin = new Thickness(0, 0, 0, 4)
            };
            var removeContent = new StackPanel { Orientation = Orientation.Horizontal };
            removeContent.Children.Add(new TextBlock
            {
                Text = "\uE74D",
                FontFamily = (FontFamily)FindResource("Win10GlyphFont"),
                FontSize = 12,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 6, 0)
            });
            removeContent.Children.Add(new TextBlock
            {
                Text = L.Get("Folders_RemoveFolder"),
                VerticalAlignment = VerticalAlignment.Center
            });
            removeBtn.Content = removeContent;
            removeBtn.Click += (_, e) =>
            {
                e.Handled = true;
                ConfirmRemoveRoot(root);
            };
            actions.Children.Add(removeBtn);
            Grid.SetRow(actions, 1);
            Grid.SetColumn(actions, 1);

            grid.Children.Add(icon);
            grid.Children.Add(info);
            grid.Children.Add(actions);
            card.Child = grid;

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
            card.MouseLeftButtonUp += (_, _) =>
            {
                _currentRootId = rootId;
                _currentPath = string.Empty;
                _isSelectionMode = false;
                ClearTracksList();
                PrioritizeCurrentCloudFolder();
                Refresh();
                Win10Animations.AnimateSlideX(FolderItemsList.Visibility == Visibility.Visible ? (UIElement)FolderItemsList : RootsScroll, 24);
            };

            LibraryRoot capturedRoot = root;
            bool capturedAvailable = available;
            card.ContextMenu = new ContextMenu();
            card.ContextMenuOpening += (_, e) =>
            {
                if (_ctx is null) return;
                var currentLib = _ctx.Services.Library;
                var rootTracks = currentLib.GetTracksUnder(rootId, string.Empty, _ctx.Services.History);
                var rootTrackIds = rootTracks.Select(t => t.Id).ToList();
                var menu = TrackMenuHelper.BuildTrackMenu(
                    _ctx.Services,
                    rootTrackIds,
                    null,
                    _ctx.OpenTextPrompt,
                    m =>
                    {
                        if (rootTrackIds.Count > 0)
                        {
                            m.Items.Insert(0, TrackMenuHelper.CreateItem(
                                L.Get("Common_Play"),
                                "\uE768",
                                () => _ctx.Services.Player.PlayInNamedQueue(L.DisplayRootName(capturedRoot), rootTrackIds)));
                            m.Items.Insert(1, new Separator());
                        }
                        m.Items.Add(new Separator());
                        if (capturedRoot.IsCloud)
                        {
                            m.Items.Add(TrackMenuHelper.CreateItem(
                                L.Get("Folders_SaveToLocal"),
                                "\uE896",
                                () => _ctx.OpenSaveCloudPlaylist?.Invoke(capturedRoot, rootTracks, true),
                                rootTracks.Count > 0 && capturedAvailable));
                            if (!capturedAvailable && capturedRoot.IsCloud)
                            {
                                var recoveryMatches = currentLib.GetCompatibleRecoveryProviders(capturedRoot);
                                if (recoveryMatches.Count > 0)
                                {
                                    string bestMatchId = recoveryMatches[0].ProviderId;
                                    m.Items.Add(TrackMenuHelper.CreateItem(
                                        L.Get("Folders_SwitchSource"),
                                        "\uE8AB",
                                        () => PromptEditCloudSource(capturedRoot, string.Empty, bestMatchId)));
                                }
                            }
                            m.Items.Add(TrackMenuHelper.CreateItem(
                                L.Get("Folders_EditCloudSource"),
                                "\uE70F",
                                () => PromptEditCloudSource(capturedRoot, string.Empty)));
                        }
                        if (capturedRoot.IsCloudTrackedLocal)
                        {
                            m.Items.Add(TrackMenuHelper.CreateItem(
                                L.Get("Folders_UpdateFromCloud"),
                                "\uE896",
                                () => OpenTrackedUpdate(capturedRoot, string.Empty),
                                capturedAvailable));
                            m.Items.Add(TrackMenuHelper.CreateItem(
                                L.Get("Folders_EditCloudSource"),
                                "\uE70F",
                                () => PromptEditCloudSource(capturedRoot, string.Empty)));
                        }
                        if (capturedRoot.Kind == RootKind.Picked)
                        {
                            m.Items.Add(TrackMenuHelper.CreateItem(
                                L.Get("Folders_LocateAgain"),
                                "\uE8DA",
                                () => _ = UiActionRunner.RunSafeAsync(
                                    () => PickAndRelocateAsync(rootId),
                                    "FoldersView.LocateAgainMenu",
                                    _ctx.ShowToast)));
                        }
                        int excludedCount = capturedRoot.ExcludedPaths?.Count ?? 0;
                        if (excludedCount > 0)
                        {
                            m.Items.Add(TrackMenuHelper.CreateItem(
                                L.Format("Folders_RestoreRemovedSubfolders", excludedCount),
                                "\uE7A7",
                                () => _ = UiActionRunner.RunSafeAsync(
                                    () => currentLib.RestoreExcludedFoldersAsync(rootId),
                                    "FoldersView.RestoreExcludedFolders",
                                    _ctx.ShowToast)));
                        }
                        m.Items.Add(TrackMenuHelper.CreateItem(L.Get("Folders_RemoveFolder"), "\uE74D", () => ConfirmRemoveRoot(capturedRoot)));
                    });
                e.Handled = true;
                menu.PlacementTarget = card;
                menu.IsOpen = true;
            };

            ContentStack.Children.Add(card);
        }

        if (lib.AppFolderRemoved)
        {
            var restoreBtn = new Button
            {
                Style = (Style)FindResource("Win10ButtonStyle"),
                HorizontalAlignment = HorizontalAlignment.Left,
                Margin = new Thickness(0, 8, 0, 0)
            };
            var sp = new StackPanel { Orientation = Orientation.Horizontal };
            sp.Children.Add(new TextBlock
            {
                Text = "\uE8D6",
                FontFamily = (FontFamily)FindResource("Win10GlyphFont"),
                FontSize = 14,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 8, 0)
            });
            sp.Children.Add(new TextBlock { Text = L.Get("Folders_RestoreMusicFolder"), VerticalAlignment = VerticalAlignment.Center });
            restoreBtn.Content = sp;
            restoreBtn.Click += (_, _) => _ = UiActionRunner.RunSafeAsync(
                () => lib.RestoreAppFolderAsync(),
                "FoldersView.RestoreAppFolder",
                _ctx?.ShowToast);
            ContentStack.Children.Add(restoreBtn);
        }
    }

    private void RenderFolderContents(Guid rootId)
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;
        var root = lib.GetRoot(rootId);
        if (root is null) return;

        bool isSyncing = root.IsCloud && lib.GetCloudSyncProgress(rootId) is { IsCompleted: false };

        var currentTracking = root.IsLocal ? lib.GetCloudTracking(rootId, _currentPath) : null;
        string displayFolderPath = string.IsNullOrEmpty(_currentPath)
            ? (root.Path ?? string.Empty)
            : FolderScanner.CombinePath(root.Path ?? string.Empty, _currentPath);

        string leafName = string.IsNullOrEmpty(_currentPath)
            ? L.DisplayRootName(root)
            : _currentPath.Split('/').Last();
        TitleText.Text = leafName;
        SubtitleText.Text = root.IsCloud
            ? (root.SourceUrl ?? root.Path ?? string.Empty)
            : currentTracking is not null && !string.IsNullOrWhiteSpace(currentTracking.SourceUrl)
                ? $"{displayFolderPath} · {currentTracking.SourceUrl}"
                : displayFolderPath;
        DrillBar.Visibility = Visibility.Visible;
        NewFolderButton.Visibility = root.IsLocal && lib.IsAvailable(root) ? Visibility.Visible : Visibility.Collapsed;
        SaveCloudFolderButton.Visibility = root.IsCloud ? Visibility.Visible : Visibility.Collapsed;
        UpdateTrackedFolderButton.Visibility = root.IsLocal && currentTracking is not null && lib.IsAvailable(root)
            ? Visibility.Visible
            : Visibility.Collapsed;
        EditCloudSourceButton.Visibility = (root.IsCloud && string.IsNullOrEmpty(_currentPath))
            || (root.IsLocal && currentTracking is not null)
            ? Visibility.Visible
            : Visibility.Collapsed;
        RemoveRootButton.Visibility = Visibility.Visible;

        BuildBreadcrumbs(root);

        var history = _ctx.Services.History;
        TrackSortMode sortMode = lib.GetFolderSortMode(rootId, _currentPath);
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

        var (subfolders, directTracks) = lib.GetFolderContents(rootId, _currentPath, history);
        var subfolderCounts = subfolders.Count > 0
            ? lib.GetDirectSubfolderCounts(rootId, _currentPath)
            : new Dictionary<string, int>(StringComparer.Ordinal);
        bool hasAnyTracksUnder = directTracks.Count > 0 || subfolderCounts.Values.Any(c => c > 0);
        var previouslySelectedIds = GetSelectedTrackIds();
        _directTrackCount = directTracks.Count;

        SortCombo.IsEnabled = directTracks.Count > 1;
        PlayFolderButton.IsEnabled = hasAnyTracksUnder;
        ShuffleFolderButton.IsEnabled = hasAnyTracksUnder;
        SelectTracksButton.Visibility = directTracks.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        SaveCloudFolderButton.IsEnabled = root.IsCloud && lib.IsAvailable(root) && hasAnyTracksUnder;

        ContentStack.Children.Clear();
        ClearTracksList();

        bool showExtensionBanner = root.IsCloud && !lib.IsAvailable(root);

        if (!hasAnyTracksUnder && subfolders.Count == 0)
        {
            RootsScroll.Visibility = Visibility.Visible;
            if (showExtensionBanner)
            {
                ContentStack.Children.Add(BuildExtensionUnavailableBanner(root));
            }
            var empty = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 48, 0, 0) };
            empty.Children.Add(new TextBlock
            {
                Text = "\uE8B7",
                FontFamily = (FontFamily)FindResource("Win10GlyphFont"),
                FontSize = 36,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 0, 0, 10)
            });
            var t1 = new TextBlock
            {
                Text = isSyncing ? L.Get("Folders_CloudSyncLoadingTitle") : L.Get("Folders_EmptyTitle"),
                FontFamily = (FontFamily)FindResource("Win10Font"),
                FontSize = 17,
                FontWeight = FontWeights.SemiBold,
                TextWrapping = TextWrapping.Wrap,
                TextAlignment = TextAlignment.Center,
                HorizontalAlignment = HorizontalAlignment.Center
            };
            t1.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
            var t2 = new TextBlock
            {
                Text = isSyncing ? L.Get("Folders_CloudSyncLoadingDesc") : L.Get("Folders_EmptyDesc"),
                FontFamily = (FontFamily)FindResource("Win10Font"),
                FontSize = 13,
                TextWrapping = TextWrapping.Wrap,
                TextAlignment = TextAlignment.Center,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 4, 0, 0)
            };
            t2.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
            empty.Children.Add(t1);
            empty.Children.Add(t2);
            ContentStack.Children.Add(empty);
            _isSelectionMode = false;
            UpdateSelectionBar();
            return;
        }

        RootsScroll.Visibility = Visibility.Collapsed;
        var listItems = new List<object>((showExtensionBanner ? 1 : 0) + subfolders.Count + directTracks.Count);

        if (showExtensionBanner)
        {
            string providerLabel = CloudProviderRegistry.ResolveDisplayLabel(
                _ctx.Services.CloudProviders,
                root.EffectiveProviderId,
                root.Kind);
            var recoveryMatches = lib.GetCompatibleRecoveryProviders(root);
            listItems.Add(new FolderBannerItem
            {
                Root = root,
                Title = L.Format("Folders_ExtensionBannerTitle", providerLabel),
                Description = recoveryMatches.Count > 0
                    ? L.Format("Folders_ExtensionRecoveryBannerDesc", recoveryMatches[0].DisplayName)
                    : L.Get("Folders_ExtensionBannerDesc"),
                BestRecoveryProviderId = recoveryMatches.Count > 0 ? recoveryMatches[0].ProviderId : null,
                SwitchSourceLabel = L.Get("Folders_SwitchSource"),
                ManageExtensionsLabel = L.Get("Folders_ManageExtensions")
            });
        }

        bool rootAvailable = lib.IsAvailable(root);
        string updateLabel = L.Get("Folders_UpdateFromCloud");
        string removeLabel = L.Get("Folders_RemoveFolder");
        string removeTooltip = L.Get("Folders_RemoveFromLibraryTooltip");

        foreach (string folderName in subfolders)
        {
            string childPath = string.IsNullOrEmpty(_currentPath) ? folderName : $"{_currentPath}/{folderName}";
            int subfolderTrackCount = subfolderCounts.GetValueOrDefault(folderName);
            var subTracking = root.IsLocal ? lib.GetCloudTracking(rootId, childPath) : null;
            bool isTrackedSubfolder = subTracking is not null && subTracking.CloudKind.IsCloud();
            string badgeText = string.Empty;
            if (isTrackedSubfolder)
            {
                string cloudName = CloudProviderRegistry.ResolveDisplayLabel(
                    _ctx.Services.CloudProviders,
                    subTracking!.ResolvedProviderId,
                    subTracking.CloudKind);
                badgeText = L.Format("Folders_CloudLocalBadge", cloudName);
            }

            listItems.Add(new FolderSubfolderItem
            {
                Root = root,
                FolderName = folderName,
                ChildPath = childPath,
                CountText = L.SongsCount(subfolderTrackCount),
                IsTrackedSubfolder = isTrackedSubfolder,
                CloudBadgeText = badgeText,
                IsUpdateEnabled = rootAvailable,
                UpdateLabel = updateLabel,
                UpdateTooltip = updateLabel,
                RemoveLabel = removeLabel,
                RemoveTooltip = removeTooltip
            });
        }

        var directIds = directTracks.Select(t => t.Id).ToList();
        var prevSelectedSet = new HashSet<string>(previouslySelectedIds, StringComparer.Ordinal);
        var currentTrackId = _ctx.Services.Player.CurrentTrack?.Id;
        bool playerIsPlaying = _ctx.Services.Player.IsPlaying;
        var accentSubtle = (Brush)FindResource("AccentSubtleBrush");
        var subtleFill = (Brush)FindResource("SubtleFillBrush");
        var accentBrush = (Brush)FindResource("AccentBrush");
        var primaryBrush = (Brush)FindResource("TextPrimaryBrush");
        Visibility checkVis = _isSelectionMode ? Visibility.Visible : Visibility.Collapsed;

        var trackItems = new List<FolderTrackItem>(directTracks.Count);
        _trackItemById.Clear();
        _activeTrackId = currentTrackId;
        for (int i = 0; i < directTracks.Count; i++)
        {
            var track = directTracks[i];
            bool isCurrent = currentTrackId == track.Id;
            bool isPlaying = isCurrent && playerIsPlaying;
            var item = new FolderTrackItem
            {
                Index = i,
                TotalDirectTracks = directTracks.Count,
                RootId = rootId,
                FolderPath = _currentPath,
                LeafName = leafName,
                DirectTrackIds = directIds,
                Track = track,
                Title = track.Title,
                Subtitle = track.IsCloud ? L.DisplayArtist(track.Artist) : track.FileName,
                DurationText = TimeFormatter.Format(track.DurationSeconds),
                ArtworkCache = lib.Artwork,
                ArtworkKey = track.ArtworkKey,
                ThumbnailCache = _ctx.Services.Thumbnails,
                RemoteArtworkUrl = track.RemoteArtworkUrl,
                IsCurrent = isCurrent,
                IsPlaying = isPlaying,
                IsAvailable = rootAvailable,
                RowBackground = isCurrent ? accentSubtle : subtleFill,
                TitleBrush = isCurrent ? accentBrush : primaryBrush,
                SelectionCheckVisibility = checkVis
            };
            trackItems.Add(item);
            _trackItemById[track.Id] = item;
            listItems.Add(item);
        }

        _currentTrackItems = trackItems;
        FolderItemsList.Visibility = Visibility.Visible;

        _suppressSelectionChanged = true;
        try
        {
            FolderItemsList.ItemsSource = listItems;
            if (prevSelectedSet.Count > 0)
            {
                foreach (var item in trackItems)
                {
                    if (prevSelectedSet.Contains(item.Track.Id))
                    {
                        FolderItemsList.SelectedItems.Add(item);
                    }
                }
            }
        }
        finally
        {
            _suppressSelectionChanged = false;
        }

        if (directTracks.Count == 0)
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
            FolderItemsList.UnselectAll();
            FolderItemsList.ItemsSource = null;
            FolderItemsList.Visibility = Visibility.Collapsed;
            _currentTrackItems = new List<FolderTrackItem>();
            _trackItemById.Clear();
            _activeTrackId = null;
        }
        finally
        {
            _suppressSelectionChanged = false;
        }
    }

    private List<Track> GetSelectedTracks() =>
        FolderItemsList.SelectedItems
            .OfType<FolderTrackItem>()
            .Select(r => r.Track)
            .ToList();

    private List<string> GetSelectedTrackIds() =>
        GetSelectedTracks().Select(t => t.Id).ToList();

    private void UpdateTrackSelectionCheckVisibility()
    {
        Visibility checkVis = _isSelectionMode ? Visibility.Visible : Visibility.Collapsed;
        foreach (var item in _currentTrackItems)
        {
            item.SelectionCheckVisibility = checkVis;
        }
    }

    private void UpdateSelectionBar()
    {
        int count = GetSelectedTracks().Count;
        bool showBar = _currentRootId is not null && _directTrackCount > 0 && (_isSelectionMode || count > 0);
        SelectionBar.Visibility = showBar ? Visibility.Visible : Visibility.Collapsed;
        SelectionCountText.Text = L.Format("Select_SelectedCount", count);
        BatchEditTagsButton.IsEnabled = count > 0;
        SelectAllButton.IsEnabled = _directTrackCount > 0;
        SelectTracksButton.Style = (Style)FindResource(_isSelectionMode ? "Win10PrimaryButtonStyle" : "Win10ButtonStyle");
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
            UpdateTrackSelectionCheckVisibility();
            UpdateSelectionBar();
        }
    }

    private void SelectAll_Click(object sender, RoutedEventArgs e)
    {
        if (_currentTrackItems.Count == 0) return;
        _isSelectionMode = true;
        _suppressSelectionChanged = true;
        try
        {
            FolderItemsList.UnselectAll();
            foreach (var item in _currentTrackItems)
            {
                FolderItemsList.SelectedItems.Add(item);
            }
        }
        finally
        {
            _suppressSelectionChanged = false;
        }
        UpdateTrackSelectionCheckVisibility();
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
            FolderItemsList.UnselectAll();
        }
        finally
        {
            _suppressSelectionChanged = false;
        }
        UpdateTrackSelectionCheckVisibility();
        UpdateSelectionBar();
    }

    private void FolderItemsList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressSelectionChanged) return;
        UpdateSelectionBar();
    }

    private void FolderItemsList_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.A && (Keyboard.Modifiers & ModifierKeys.Control) != 0)
        {
            SelectAll_Click(sender, e);
            e.Handled = true;
        }
        else if (e.Key == Key.Escape && (_isSelectionMode || GetSelectedTracks().Count > 0))
        {
            CancelSelection_Click(sender, e);
            e.Handled = true;
        }
    }

    private void BannerSwitchSource_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is Button { DataContext: FolderBannerItem item } && !string.IsNullOrEmpty(item.BestRecoveryProviderId))
        {
            PromptEditCloudSource(item.Root, string.Empty, item.BestRecoveryProviderId);
        }
    }

    private void BannerManageExtensions_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        _ctx?.OpenExtensions?.Invoke();
    }

    private void SubfolderRow_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is Border b)
        {
            b.SetResourceReference(Border.BackgroundProperty, "SubtleHoverBrush");
            b.SetResourceReference(Border.BorderBrushProperty, "RevealBorderBrush");
        }
    }

    private void SubfolderRow_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is Border b)
        {
            b.Background = Brushes.Transparent;
            b.BorderBrush = Brushes.Transparent;
        }
    }

    private void SubfolderRow_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (sender is not Border { DataContext: FolderSubfolderItem item }) return;
        _currentPath = item.ChildPath;
        _isSelectionMode = false;
        ClearTracksList();
        PrioritizeCurrentCloudFolder();
        Refresh();
        Win10Animations.AnimateSlideX(FolderItemsList.Visibility == Visibility.Visible ? (UIElement)FolderItemsList : RootsScroll, 24);
        e.Handled = true;
    }

    private void SubfolderRow_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: FolderSubfolderItem item } row) return;
        var currentLib = _ctx.Services.Library;
        var folderTracks = currentLib.GetTracksUnder(item.Root.Id, item.ChildPath, _ctx.Services.History);
        var folderTrackIds = folderTracks.Select(t => t.Id).ToList();
        var menu = TrackMenuHelper.BuildTrackMenu(
            _ctx.Services,
            folderTrackIds,
            null,
            _ctx.OpenTextPrompt,
            m =>
            {
                if (folderTrackIds.Count > 0)
                {
                    m.Items.Insert(0, TrackMenuHelper.CreateItem(
                        L.Get("Common_Play"),
                        "\uE768",
                        () => _ctx.Services.Player.PlayInNamedQueue(item.FolderName, folderTrackIds)));
                    m.Items.Insert(1, new Separator());
                }
                m.Items.Add(new Separator());
                if (item.IsTrackedSubfolder)
                {
                    m.Items.Add(TrackMenuHelper.CreateItem(
                        L.Get("Folders_UpdateFromCloud"),
                        "\uE896",
                        () => OpenTrackedUpdate(item.Root, item.ChildPath),
                        currentLib.IsAvailable(item.Root)));
                    m.Items.Add(TrackMenuHelper.CreateItem(
                        L.Get("Folders_EditCloudSource"),
                        "\uE70F",
                        () => PromptEditCloudSource(item.Root, item.ChildPath)));
                }
                m.Items.Add(TrackMenuHelper.CreateItem(
                    L.Get("Folders_RemoveFolder"),
                    "\uE74D",
                    () => ConfirmRemoveSubfolder(item.Root, item.ChildPath, navigateUpOnConfirm: false)));
            });
        menu.PlacementTarget = row;
        menu.IsOpen = true;
        e.Handled = true;
    }

    private void SubfolderUpdate_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is Button { DataContext: FolderSubfolderItem item })
        {
            OpenTrackedUpdate(item.Root, item.ChildPath);
        }
    }

    private void SubfolderRemove_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is Button { DataContext: FolderSubfolderItem item })
        {
            ConfirmRemoveSubfolder(item.Root, item.ChildPath, navigateUpOnConfirm: false);
        }
    }

    private void FolderTrackRow_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is Border { DataContext: FolderTrackItem item } b)
        {
            if (FolderItemsList.SelectedItems.Contains(item)) return;
            b.SetResourceReference(Border.BackgroundProperty, "SubtleHoverBrush");
            b.SetResourceReference(Border.BorderBrushProperty, "RevealBorderBrush");
        }
    }

    private void FolderTrackRow_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is Border b)
        {
            b.ClearValue(Border.BackgroundProperty);
            b.ClearValue(Border.BorderBrushProperty);
        }
    }

    private void FolderTrackRow_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_isSelectionMode && !MultiSelectUiHelper.IsSelectionModifierHeld())
        {
            e.Handled = true;
        }
    }

    private void FolderTrackRow_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: FolderTrackItem item }) return;
        if (MultiSelectUiHelper.IsSelectionModifierHeld()) return;

        if (_isSelectionMode)
        {
            MultiSelectUiHelper.ToggleListBoxItemSelection(FolderItemsList, item);
            e.Handled = true;
            return;
        }

        if (!item.IsAvailable) return;
        _ctx.Services.Player.PlayInNamedQueue(item.LeafName, item.DirectTrackIds, item.Index);
    }

    private void FolderTrackRow_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_ctx is null || sender is not Border { DataContext: FolderTrackItem item } border) return;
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
                openDeleteChoice: _ctx.OpenDeleteChoice,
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
                openDeleteChoice: _ctx.OpenDeleteChoice,
                showToast: _ctx.ShowToast,
                openBatchTagEdit: _ctx.OpenBatchTagEdit);
        }
        menu.PlacementTarget = border;
        menu.IsOpen = true;
        e.Handled = true;
    }

    private void FolderDragHandle_PreviewMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: FolderTrackItem item })
        {
            _dragStartPoint = e.GetPosition(null);
            _dragArmedItem = item;
            e.Handled = true;
        }
    }

    private void FolderDragHandle_PreviewMouseMove(object sender, MouseEventArgs e)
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

        var payload = new FolderDragPayload(_dragArmedItem.RootId, _dragArmedItem.FolderPath, _dragArmedItem.Index);
        _dragArmedItem = null;
        if (sender is DependencyObject dragSource)
        {
            var data = new DataObject(FolderDragDataFormat, payload);
            DragDrop.DoDragDrop(dragSource, data, DragDropEffects.Move);
        }
    }

    private void FolderTrackRow_DragOver(object sender, DragEventArgs e)
    {
        if (sender is not Border { DataContext: FolderTrackItem item } border) return;
        if (!e.Data.GetDataPresent(FolderDragDataFormat) ||
            e.Data.GetData(FolderDragDataFormat) is not FolderDragPayload payload ||
            payload.RootId != item.RootId ||
            !string.Equals(payload.FolderPath, item.FolderPath, StringComparison.Ordinal))
        {
            e.Effects = DragDropEffects.None;
            SetFolderDropIndicators(border, false, false);
            return;
        }

        e.Effects = DragDropEffects.Move;
        e.Handled = true;
        bool insertBefore = e.GetPosition(border).Y < border.ActualHeight / 2.0;
        SetFolderDropIndicators(border, insertBefore, !insertBefore);
    }

    private void FolderTrackRow_DragLeave(object sender, DragEventArgs e)
    {
        if (sender is Border border)
        {
            SetFolderDropIndicators(border, false, false);
        }
    }

    private void FolderTrackRow_Drop(object sender, DragEventArgs e)
    {
        if (sender is not Border { DataContext: FolderTrackItem item } border) return;
        SetFolderDropIndicators(border, false, false);
        if (_ctx is null ||
            !e.Data.GetDataPresent(FolderDragDataFormat) ||
            e.Data.GetData(FolderDragDataFormat) is not FolderDragPayload payload ||
            payload.RootId != item.RootId ||
            !string.Equals(payload.FolderPath, item.FolderPath, StringComparison.Ordinal))
        {
            return;
        }

        bool insertBefore = e.GetPosition(border).Y < border.ActualHeight / 2.0;
        int fromIndex = payload.SourceIndex;
        int targetIndex = insertBefore
            ? (fromIndex < item.Index ? item.Index - 1 : item.Index)
            : (fromIndex < item.Index ? item.Index : item.Index + 1);
        targetIndex = Math.Clamp(targetIndex, 0, Math.Max(0, item.TotalDirectTracks - 1));

        e.Handled = true;
        if (fromIndex != targetIndex)
        {
            _ctx.Services.Library.MoveFolderTrack(item.RootId, item.FolderPath, fromIndex, targetIndex, _ctx.Services.History);
        }
    }

    private static void SetFolderDropIndicators(Border rowBorder, bool topVisible, bool bottomVisible)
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

    private void BuildBreadcrumbs(LibraryRoot root)
    {
        BreadcrumbPanel.Children.Clear();

        void AddCrumb(string text, Action onClick, bool isLast)
        {
            if (isLast)
            {
                var tb = new TextBlock
                {
                    Text = text,
                    ToolTip = text,
                    FontFamily = (FontFamily)FindResource("Win10Font"),
                    FontSize = 13,
                    FontWeight = FontWeights.SemiBold,
                    MaxWidth = 240,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center,
                    Padding = new Thickness(4, 2, 4, 2)
                };
                tb.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
                BreadcrumbPanel.Children.Add(tb);
            }
            else
            {
                var btnLabel = new TextBlock
                {
                    Text = text,
                    MaxWidth = 240,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center
                };
                var btn = new Button
                {
                    Content = btnLabel,
                    ToolTip = text,
                    Style = (Style)FindResource("Win10FlatButtonStyle"),
                    Padding = new Thickness(6, 3, 6, 3),
                    FontSize = 13
                };
                btn.Click += (_, _) => onClick();
                BreadcrumbPanel.Children.Add(btn);

                var sep = new TextBlock
                {
                    Text = "\uE76C",
                    FontFamily = (FontFamily)FindResource("Win10GlyphFont"),
                    FontSize = 10,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(2, 0, 2, 0)
                };
                sep.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
                BreadcrumbPanel.Children.Add(sep);
            }
        }

        string[] segments = string.IsNullOrEmpty(_currentPath) ? Array.Empty<string>() : _currentPath.Split('/');
        AddCrumb(L.Get("Folders_Title"), ResetToRoots, false);
        AddCrumb(L.DisplayRootName(root), () => { _currentPath = string.Empty; _isSelectionMode = false; ClearTracksList(); PrioritizeCurrentCloudFolder(); Refresh(); Win10Animations.AnimateSlideX(FolderItemsList.Visibility == Visibility.Visible ? (UIElement)FolderItemsList : RootsScroll, -24); }, segments.Length == 0);

        string accum = string.Empty;
        for (int i = 0; i < segments.Length; i++)
        {
            accum = i == 0 ? segments[i] : $"{accum}/{segments[i]}";
            string target = accum;
            AddCrumb(segments[i], () => { _currentPath = target; _isSelectionMode = false; ClearTracksList(); PrioritizeCurrentCloudFolder(); Refresh(); Win10Animations.AnimateSlideX(FolderItemsList.Visibility == Visibility.Visible ? (UIElement)FolderItemsList : RootsScroll, -24); }, i == segments.Length - 1);
        }
    }

    private async void AddFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        var dlg = new OpenFolderDialog
        {
            Title = L.Get("Folders_SelectMusicFolderTitle")
        };
        if (dlg.ShowDialog() != true) return;

        await UiActionRunner.RunSafeAsync(async () =>
        {
            try
            {
                await _ctx.Services.Library.AddRootAsync(dlg.FolderName);
            }
            catch (Exception ex)
            {
                _ctx.OpenConfirm(L.Get("Folders_CouldNotAddTitle"), ex.Message, L.Get("Common_OK"), null, false);
            }
        }, "FoldersView.AddFolder", _ctx.ShowToast);
    }

    private async System.Threading.Tasks.Task PickAndRelocateAsync(Guid rootId)
    {
        if (_ctx is null) return;
        var dlg = new OpenFolderDialog
        {
            Title = L.Get("Folders_LocateFolderTitle")
        };
        if (dlg.ShowDialog() != true) return;

        try
        {
            await _ctx.Services.Library.RelocateRootAsync(rootId, dlg.FolderName);
        }
        catch (Exception ex)
        {
            _ctx.OpenConfirm(L.Get("Folders_CouldNotLocateTitle"), ex.Message, L.Get("Common_OK"), null, false);
        }
    }

    private void ConfirmRemoveRoot(LibraryRoot root)
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;
        string displayName = L.DisplayRootName(root);
        var affectedTracks = lib.GetTracksUnder(root.Id, string.Empty);
        string? exactPath = root.IsCloud
            ? (root.SourceUrl ?? root.Path)
            : (lib.GetRootPath(root.Id) ?? root.Path);
        bool canRecycle = root.Kind == RootKind.Picked && lib.IsAvailable(root) && !string.IsNullOrWhiteSpace(exactPath);

        void OnRemoveFromLibrary()
        {
            lib.RemoveRoot(root.Id);
            _ctx.ShowToast?.Invoke(L.Format("Toast_RemovedFromLibrary", displayName), null, null);
        }

        void OnMoveToRecycleBin()
        {
            var ids = affectedTracks.Select(t => t.Id).ToList();
            try
            {
                lib.DeleteFolderFiles(root.Id, string.Empty);
                foreach (string id in ids)
                {
                    _ctx.Services.Lyrics.RemoveImported(id);
                }
                _ctx.ShowToast?.Invoke(L.Format("Toast_MovedToRecycleBin", displayName), null, null);
            }
            catch (Exception ex)
            {
                _ctx.OpenConfirm(L.Get("Delete_FailedTitle"), ex.Message, L.Get("Common_OK"), null, false);
            }
        }

        if (_ctx.OpenDeleteChoice is not null)
        {
            _ctx.OpenDeleteChoice(new DeleteChoiceRequest(
                Title: L.Format("Folders_RemoveConfirmTitle", displayName),
                Message: root.IsCloud
                    ? L.Get("Folders_RemoveConfirmCloudMessage")
                    : L.Get("Folders_RemoveConfirmLocalMessage"),
                ItemName: displayName,
                ExactPath: exactPath,
                SongCountText: L.SongsCount(affectedTracks.Count),
                RemoveFromLibraryLabel: L.Get("Delete_RemoveFromLibrary"),
                OnRemoveFromLibrary: OnRemoveFromLibrary,
                MoveToRecycleBinLabel: canRecycle ? L.Get("Delete_MoveToRecycleBin") : null,
                OnMoveToRecycleBin: canRecycle ? OnMoveToRecycleBin : null));
        }
        else
        {
            _ctx.OpenConfirm(
                L.Format("Folders_RemoveConfirmTitle", displayName),
                root.IsCloud
                    ? L.Get("Folders_RemoveConfirmCloudMessage")
                    : L.Get("Folders_RemoveConfirmLocalMessage"),
                L.Get("Folders_RemoveConfirmAction"),
                OnRemoveFromLibrary,
                true);
        }
    }

    private void ConfirmRemoveSubfolder(LibraryRoot root, string path, bool navigateUpOnConfirm)
    {
        if (_ctx is null) return;
        var lib = _ctx.Services.Library;
        string leaf = path.Split('/').LastOrDefault() ?? path;
        var affectedTracks = lib.GetTracksUnder(root.Id, path);
        string? rootDiskPath = lib.GetRootPath(root.Id) ?? root.Path;
        string? exactPath = root.IsCloud
            ? (root.SourceUrl ?? root.Path)
            : (!string.IsNullOrWhiteSpace(rootDiskPath) ? FolderScanner.CombinePath(rootDiskPath, path) : path);
        bool canRecycle = root.IsLocal && lib.IsAvailable(root) && !string.IsNullOrWhiteSpace(exactPath);

        void NavigateUpIfNeeded()
        {
            if (navigateUpOnConfirm)
            {
                int slash = _currentPath.LastIndexOf('/');
                _currentPath = slash >= 0 ? _currentPath[..slash] : string.Empty;
                Refresh();
                Win10Animations.AnimateSlideX(FolderItemsList.Visibility == Visibility.Visible ? (UIElement)FolderItemsList : RootsScroll, -24);
            }
        }

        void OnRemoveFromLibrary()
        {
            lib.RemoveSubfolder(root.Id, path);
            NavigateUpIfNeeded();
            _ctx.ShowToast?.Invoke(L.Format("Toast_RemovedFromLibrary", leaf), null, null);
        }

        void OnMoveToRecycleBin()
        {
            var ids = affectedTracks.Select(t => t.Id).ToList();
            try
            {
                lib.DeleteFolderFiles(root.Id, path);
                foreach (string id in ids)
                {
                    _ctx.Services.Lyrics.RemoveImported(id);
                }
                NavigateUpIfNeeded();
                _ctx.ShowToast?.Invoke(L.Format("Toast_MovedToRecycleBin", leaf), null, null);
            }
            catch (Exception ex)
            {
                _ctx.OpenConfirm(L.Get("Delete_FailedTitle"), ex.Message, L.Get("Common_OK"), null, false);
            }
        }

        if (_ctx.OpenDeleteChoice is not null)
        {
            _ctx.OpenDeleteChoice(new DeleteChoiceRequest(
                Title: L.Format("Folders_RemoveConfirmTitle", leaf),
                Message: root.IsCloud
                    ? L.Get("Folders_RemoveConfirmCloudMessage")
                    : L.Get("Folders_RemoveConfirmLocalMessage"),
                ItemName: leaf,
                ExactPath: exactPath,
                SongCountText: L.SongsCount(affectedTracks.Count),
                RemoveFromLibraryLabel: L.Get("Delete_RemoveFromLibrary"),
                OnRemoveFromLibrary: OnRemoveFromLibrary,
                MoveToRecycleBinLabel: canRecycle ? L.Get("Delete_MoveToRecycleBin") : null,
                OnMoveToRecycleBin: canRecycle ? OnMoveToRecycleBin : null));
        }
        else
        {
            _ctx.OpenConfirm(
                L.Format("Folders_RemoveConfirmTitle", leaf),
                root.IsCloud
                    ? L.Get("Folders_RemoveConfirmCloudMessage")
                    : L.Get("Folders_RemoveConfirmLocalMessage"),
                L.Get("Folders_RemoveConfirmAction"),
                OnRemoveFromLibrary,
                true);
        }
    }

    private void AddCloudFolder_Click(object sender, RoutedEventArgs e)
    {
        _ctx?.OpenAddCloudFolder?.Invoke();
    }

    private void SaveCloudFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _currentRootId is not Guid rid) return;
        var root = _ctx.Services.Library.GetRoot(rid);
        if (root is null || !root.IsCloud) return;
        var tracks = _ctx.Services.Library.GetTracksUnder(rid, _currentPath);
        if (tracks.Count == 0) return;
        _ctx.OpenSaveCloudPlaylist?.Invoke(root, tracks, string.IsNullOrEmpty(_currentPath));
    }

    private void UpdateTrackedFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _currentRootId is not Guid rid) return;
        var root = _ctx.Services.Library.GetRoot(rid);
        if (root is null || !root.IsLocal) return;
        if (_ctx.Services.Library.GetCloudTracking(rid, _currentPath) is null) return;
        OpenTrackedUpdate(root, _currentPath);
    }

    private void EditCloudSource_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _currentRootId is not Guid rid) return;
        var root = _ctx.Services.Library.GetRoot(rid);
        if (root is null) return;
        if (root.IsCloud && string.IsNullOrEmpty(_currentPath))
        {
            PromptEditCloudSource(root, string.Empty);
            return;
        }
        if (!root.IsLocal || _ctx.Services.Library.GetCloudTracking(rid, _currentPath) is null) return;
        PromptEditCloudSource(root, _currentPath);
    }

    private void OpenTrackedUpdate(LibraryRoot root, string relativePath)
    {
        if (_ctx is null) return;
        string norm = LibraryRoot.NormalizeFolderPath(relativePath);
        if (norm.Length == 0)
        {
            _ctx.OpenUpdateTrackedFolder?.Invoke(root);
        }
        else
        {
            _ctx.OpenUpdateTrackedSubfolder?.Invoke(root, norm);
        }
    }

    private void PromptEditCloudSource(LibraryRoot root, string relativePath, string? preselectedProviderId = null)
    {
        if (_ctx is null) return;
        _ctx.OpenEditCloudSource?.Invoke(root, relativePath, preselectedProviderId);
    }

    private Border BuildExtensionUnavailableBanner(LibraryRoot root)
    {
        string providerLabel = CloudProviderRegistry.ResolveDisplayLabel(
            _ctx?.Services.CloudProviders,
            root.EffectiveProviderId,
            root.Kind);
        var recoveryMatches = _ctx?.Services.Library.GetCompatibleRecoveryProviders(root)
            ?? Array.Empty<ICloudSourceProvider>();

        var banner = new Border
        {
            Margin = new Thickness(0, 0, 0, 14),
            Padding = new Thickness(14, 12, 14, 8),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(0)
        };
        banner.SetResourceReference(Border.BackgroundProperty, "WarningBannerBrush");
        banner.SetResourceReference(Border.BorderBrushProperty, "WarningTextBrush");

        var grid = new Grid();
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(28) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var warnGlyph = new TextBlock
        {
            Text = "\uE7BA",
            FontFamily = (FontFamily)FindResource("Win10GlyphFont"),
            FontSize = 17,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(0, 2, 0, 0)
        };
        warnGlyph.SetResourceReference(TextBlock.ForegroundProperty, "WarningTextBrush");
        Grid.SetRow(warnGlyph, 0);
        Grid.SetColumn(warnGlyph, 0);

        var textPanel = new StackPanel { Margin = new Thickness(6, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
        var titleTb = new TextBlock
        {
            Text = L.Format("Folders_ExtensionBannerTitle", providerLabel),
            FontFamily = (FontFamily)FindResource("Win10Font"),
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            TextWrapping = TextWrapping.Wrap
        };
        titleTb.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        var descTb = new TextBlock
        {
            Text = recoveryMatches.Count > 0
                ? L.Format("Folders_ExtensionRecoveryBannerDesc", recoveryMatches[0].DisplayName)
                : L.Get("Folders_ExtensionBannerDesc"),
            FontFamily = (FontFamily)FindResource("Win10Font"),
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 2, 0, 0)
        };
        descTb.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
        textPanel.Children.Add(titleTb);
        textPanel.Children.Add(descTb);
        Grid.SetRow(textPanel, 0);
        Grid.SetColumn(textPanel, 1);

        var actionPanel = new WrapPanel
        {
            Orientation = Orientation.Horizontal,
            Margin = new Thickness(6, 10, 0, 0)
        };
        if (recoveryMatches.Count > 0)
        {
            string bestMatchId = recoveryMatches[0].ProviderId;
            var switchBtn = new Button
            {
                Style = (Style)FindResource("Win10PrimaryButtonStyle"),
                Content = L.Get("Folders_SwitchSource"),
                Margin = new Thickness(0, 0, 8, 4),
                VerticalAlignment = VerticalAlignment.Center
            };
            switchBtn.Click += (_, _) => PromptEditCloudSource(root, string.Empty, bestMatchId);
            actionPanel.Children.Add(switchBtn);
        }

        var manageBtn = new Button
        {
            Style = (Style)FindResource("Win10ButtonStyle"),
            Content = L.Get("Folders_ManageExtensions"),
            Margin = new Thickness(0, 0, 0, 4),
            VerticalAlignment = VerticalAlignment.Center
        };
        manageBtn.Click += (_, _) => _ctx?.OpenExtensions?.Invoke();
        actionPanel.Children.Add(manageBtn);
        Grid.SetRow(actionPanel, 1);
        Grid.SetColumn(actionPanel, 1);

        grid.Children.Add(warnGlyph);
        grid.Children.Add(textPanel);
        grid.Children.Add(actionPanel);
        banner.Child = grid;
        return banner;
    }

    private Border CreateCloudBadge(string? providerId, RootKind cloudKind, bool isLocal)
    {
        var badge = new Border
        {
            MaxWidth = 140,
            Margin = new Thickness(8, 0, 0, 0),
            Padding = new Thickness(6, 2, 6, 2),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(0),
            VerticalAlignment = VerticalAlignment.Center
        };
        badge.SetResourceReference(Border.BackgroundProperty, "AccentSubtleBrush");
        badge.SetResourceReference(Border.BorderBrushProperty, "AccentBrush");

        string cloudName = CloudProviderRegistry.ResolveDisplayLabel(
            _ctx?.Services.CloudProviders,
            providerId,
            cloudKind);
        var badgeText = new TextBlock
        {
            Text = isLocal ? L.Format("Folders_CloudLocalBadge", cloudName) : cloudName,
            FontFamily = (FontFamily)FindResource("Win10Font"),
            FontSize = 10,
            FontWeight = FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        badgeText.SetResourceReference(TextBlock.ForegroundProperty, "AccentBrush");
        badge.Child = badgeText;
        return badge;
    }

    private void RemoveRoot_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _currentRootId is not Guid rid) return;
        var root = _ctx.Services.Library.GetRoot(rid);
        if (root is null) return;
        if (string.IsNullOrEmpty(_currentPath))
        {
            ConfirmRemoveRoot(root);
        }
        else
        {
            ConfirmRemoveSubfolder(root, _currentPath, navigateUpOnConfirm: true);
        }
    }

    private async void Rescan_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null) return;
        await UiActionRunner.RunSafeAsync(
            () => _ctx.Services.Library.RescanAsync(),
            "FoldersView.Rescan",
            _ctx.ShowToast);
    }

    private void SortCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressSortSelection || _ctx is null || _currentRootId is not Guid rid) return;
        int idx = SortCombo.SelectedIndex;
        if (idx < 0 || idx >= TrackSorter.AllModes.Count) return;
        _ctx.Services.Library.SetFolderSortMode(rid, _currentPath, TrackSorter.AllModes[idx]);
    }

    private void NewFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _currentRootId is not Guid rid) return;
        string targetPath = _currentPath;
        _ctx.OpenTextPrompt(
            L.Get("Folders_NewFolder"),
            L.Get("Folders_NewFolderPrompt"),
            string.Empty,
            L.Get("Common_Create"),
            name => _ = UiActionRunner.RunSafeAsync(async () =>
            {
                try
                {
                    await _ctx.Services.Library.CreateSubfolderAsync(rid, targetPath, name);
                }
                catch (Exception ex)
                {
                    _ctx.OpenConfirm(L.Get("Folders_CouldNotCreateTitle"), ex.Message, L.Get("Common_OK"), null, false);
                }
            }, "FoldersView.CreateSubfolder", _ctx.ShowToast));
    }

    private void PlayFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _currentRootId is not Guid rid) return;
        var root = _ctx.Services.Library.GetRoot(rid);
        if (root is null) return;
        string leafName = string.IsNullOrEmpty(_currentPath) ? root.Name : _currentPath.Split('/').Last();
        var ids = _ctx.Services.Library.GetTracksUnder(rid, _currentPath, _ctx.Services.History).Select(t => t.Id).ToList();
        if (ids.Count == 0) return;
        _ctx.Services.Player.PlayInNamedQueue(leafName, ids, startAt: 0, shuffle: false);
    }

    private void ShuffleFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_ctx is null || _currentRootId is not Guid rid) return;
        var root = _ctx.Services.Library.GetRoot(rid);
        if (root is null) return;
        string leafName = string.IsNullOrEmpty(_currentPath) ? root.Name : _currentPath.Split('/').Last();
        var ids = _ctx.Services.Library.GetTracksUnder(rid, _currentPath, _ctx.Services.History).Select(t => t.Id).ToList();
        if (ids.Count == 0) return;
        _ctx.Services.Player.PlayInNamedQueue(leafName, ids, startAt: Random.Shared.Next(ids.Count), shuffle: true);
    }
}
