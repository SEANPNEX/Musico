using System;
using System.Diagnostics;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using MusicoWindows.Localization;
using MusicoWindows.Stores;
using MusicoWindows.Theme;
using MusicoWindows.Update;

namespace MusicoWindows.Controls;

public partial class UpdateDialog : UserControl
{
    private AppServices? _services;
    private Action? _initiateShutdown;
    private UpdateCheckResult? _currentResult;
    private CancellationTokenSource? _cts;
    private bool _isBusy;

    public UpdateDialog()
    {
        InitializeComponent();
        LocalizationManager.LanguageChanged += _ =>
        {
            if (IsOpen && _currentResult is not null && !_isBusy)
                ApplyCheckResult(_currentResult);
        };
    }

    public bool IsOpen => Visibility == Visibility.Visible;

    public async void Show(AppServices services, Action initiateShutdown)
    {
        _services = services;
        _initiateShutdown = initiateShutdown;
        _isBusy = false;

        Visibility = Visibility.Visible;
        Win10Animations.AnimateModalOpen(BackdropGrid, DialogCard);

        if (services.Update.LatestCheckResult is { IsUpdateAvailable: true } cached)
        {
            ApplyCheckResult(cached);
        }
        else
        {
            await CheckNowAsync();
        }
    }

    public void Close()
    {
        if (_isBusy) return;
        _cts?.Cancel();
        _cts?.Dispose();
        _cts = null;
        Visibility = Visibility.Collapsed;
    }

    private async Task CheckNowAsync()
    {
        if (_services is null || _isBusy) return;

        _cts?.Cancel();
        _cts?.Dispose();
        _cts = new CancellationTokenSource();

        SetBusy(true, L.Get("Update_Checking"), indeterminate: true);
        ErrorBanner.Visibility = Visibility.Collapsed;
        ReleaseNotesSection.Visibility = Visibility.Collapsed;
        UpdateActionsPanel.Visibility = Visibility.Collapsed;
        SecondaryActionsPanel.Visibility = Visibility.Visible;

        TitleText.Text = L.Get("Update_CheckingTitle");
        VersionSummaryText.Text = L.Format("Update_CurrentVersion", _services.Update.CurrentVersion);
        ModeSubtitleText.Text = _services.Update.IsPortable ? L.Get("Update_ModePortable") : L.Get("Update_ModeInstaller");
        AssetSizeText.Text = string.Empty;

        try
        {
            UpdateCheckResult result = await _services.Update.CheckForUpdatesAsync(manual: true, _cts.Token);
            SetBusy(false);
            ApplyCheckResult(result);
        }
        catch (OperationCanceledException)
        {
            SetBusy(false);
        }
    }

    private void ApplyCheckResult(UpdateCheckResult result)
    {
        _currentResult = result;
        string modeLabel = result.IsPortable ? L.Get("Update_PackagePortable") : L.Get("Update_PackageInstaller");

        if (result.Status == UpdateCheckStatus.UpdateAvailable && result.Release is { } rel)
        {
            TitleText.Text = L.Get("Update_AvailableTitle");
            VersionSummaryText.Text = $"{result.CurrentVersion}  \u2192  {rel.Version}";
            ModeSubtitleText.Text = string.IsNullOrWhiteSpace(rel.Title)
                ? L.Format("Update_PackageLabel", modeLabel)
                : $"{rel.Title} \u00B7 {modeLabel}";
            AssetSizeText.Text = result.SelectedAsset is { Size: > 0 } asset
                ? FormatBytes(asset.Size)
                : string.Empty;

            RenderReleaseNotes(rel.ReleaseNotes);
            ReleaseNotesSection.Visibility = Visibility.Visible;

            if (result.SelectedAsset is null)
            {
                ShowError(L.Format("Update_NoCompatibleAsset", modeLabel, rel.TagName));
                UpdateNowButton.IsEnabled = false;
            }
            else
            {
                ErrorBanner.Visibility = Visibility.Collapsed;
                UpdateNowButton.IsEnabled = true;
            }

            UpdateActionsPanel.Visibility = Visibility.Visible;
            SecondaryActionsPanel.Visibility = Visibility.Collapsed;
            return;
        }

        ReleaseNotesSection.Visibility = Visibility.Collapsed;
        UpdateActionsPanel.Visibility = Visibility.Collapsed;
        SecondaryActionsPanel.Visibility = Visibility.Visible;
        AssetSizeText.Text = string.Empty;

        if (result.Status == UpdateCheckStatus.Error)
        {
            TitleText.Text = L.Get("Update_FailedTitle");
            VersionSummaryText.Text = L.Format("Update_CurrentVersion", result.CurrentVersion);
            ModeSubtitleText.Text = L.Format("Update_PackageLabel", modeLabel);
            ShowError(string.IsNullOrWhiteSpace(result.ErrorMessage)
                ? L.Get("Update_UnableToReach")
                : result.ErrorMessage);
        }
        else
        {
            TitleText.Text = L.Get("Update_UpToDateTitle");
            VersionSummaryText.Text = L.Format("Update_UpToDateVersion", result.CurrentVersion);
            ModeSubtitleText.Text = L.Format("Update_PackageLabel", modeLabel);
            ErrorBanner.Visibility = Visibility.Collapsed;
        }
    }

    private async void UpdateNow_Click(object sender, RoutedEventArgs e)
    {
        if (_services is null || _currentResult is null || _isBusy) return;

        _cts?.Cancel();
        _cts?.Dispose();
        _cts = new CancellationTokenSource();

        ErrorBanner.Visibility = Visibility.Collapsed;
        SetBusy(true, L.Get("Update_Preparing"), indeterminate: true);

        var progress = new Progress<UpdateProgress>(p =>
        {
            ProgressStatusText.Text = p.Stage;
            if (p.Percent is double pct)
            {
                DownloadProgressBar.IsIndeterminate = false;
                DownloadProgressBar.Value = pct;
                ProgressPercentText.Text = $"{pct:0}%";
            }
            else
            {
                DownloadProgressBar.IsIndeterminate = true;
                ProgressPercentText.Text = string.Empty;
            }
        });

        try
        {
            await _services.Update.DownloadAndApplyUpdateAsync(
                _currentResult,
                () => Dispatcher.Invoke(() => _initiateShutdown?.Invoke()),
                progress,
                _cts.Token);
        }
        catch (OperationCanceledException)
        {
            SetBusy(false);
        }
        catch (Exception ex)
        {
            SetBusy(false);
            ShowError(ex.Message);
        }
    }

    private void SkipVersion_Click(object sender, RoutedEventArgs e)
    {
        if (_services is null || _currentResult?.Release is null || _isBusy) return;
        _services.Update.SkipVersion(_currentResult.Release.Version);
        Close();
    }

    private void RenderReleaseNotes(string? rawNotes)
    {
        ReleaseNotesPanel.Children.Clear();
        var blocks = ReleaseNotesMarkdown.ParseBlocks(rawNotes);
        var uiFont = TryFindResource("Win10Font") as FontFamily ?? new FontFamily("Segoe UI");
        var codeFont = new FontFamily("Consolas");

        if (blocks.Count == 0)
        {
            var empty = new TextBlock
            {
                Text = L.Get("Update_NoReleaseNotes"),
                FontFamily = uiFont,
                FontSize = 12,
                LineHeight = 18,
                TextWrapping = TextWrapping.Wrap
            };
            empty.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
            ReleaseNotesPanel.Children.Add(empty);
            return;
        }

        for (int i = 0; i < blocks.Count; i++)
        {
            ReleaseNotesBlock block = blocks[i];
            switch (block)
            {
                case ReleaseNotesBlock.Heading heading:
                {
                    var tb = new TextBlock
                    {
                        FontFamily = uiFont,
                        FontSize = heading.Level switch
                        {
                            1 => 15,
                            2 => 14,
                            3 => 13,
                            _ => 12.5
                        },
                        FontWeight = heading.Level <= 2 ? FontWeights.Bold : FontWeights.SemiBold,
                        LineHeight = heading.Level <= 2 ? 20 : 18,
                        TextWrapping = TextWrapping.Wrap,
                        Margin = new Thickness(0, i == 0 ? 0 : (heading.Level <= 2 ? 10 : 7), 0, 4)
                    };
                    tb.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
                    AppendInlineMarkdown(tb.Inlines, heading.Text, codeFont);
                    ReleaseNotesPanel.Children.Add(tb);
                    break;
                }

                case ReleaseNotesBlock.Bullet bullet:
                {
                    var row = new Grid
                    {
                        Margin = new Thickness(bullet.Indent * 14, 0, 0, 4)
                    };
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

                    var marker = new TextBlock
                    {
                        Text = "\u2022",
                        FontFamily = uiFont,
                        FontSize = 12,
                        FontWeight = FontWeights.SemiBold,
                        LineHeight = 18,
                        Margin = new Thickness(0, 0, 7, 0)
                    };
                    marker.SetResourceReference(TextBlock.ForegroundProperty, "AccentBrush");
                    Grid.SetColumn(marker, 0);

                    var body = new TextBlock
                    {
                        FontFamily = uiFont,
                        FontSize = 12,
                        LineHeight = 18,
                        TextWrapping = TextWrapping.Wrap
                    };
                    body.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
                    AppendInlineMarkdown(body.Inlines, bullet.Text, codeFont);
                    Grid.SetColumn(body, 1);

                    row.Children.Add(marker);
                    row.Children.Add(body);
                    ReleaseNotesPanel.Children.Add(row);
                    break;
                }

                case ReleaseNotesBlock.Numbered numbered:
                {
                    var row = new Grid
                    {
                        Margin = new Thickness(0, 0, 0, 4)
                    };
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

                    var marker = new TextBlock
                    {
                        Text = $"{numbered.Number}.",
                        FontFamily = uiFont,
                        FontSize = 12,
                        FontWeight = FontWeights.SemiBold,
                        LineHeight = 18,
                        Margin = new Thickness(0, 0, 6, 0)
                    };
                    marker.SetResourceReference(TextBlock.ForegroundProperty, "AccentBrush");
                    Grid.SetColumn(marker, 0);

                    var body = new TextBlock
                    {
                        FontFamily = uiFont,
                        FontSize = 12,
                        LineHeight = 18,
                        TextWrapping = TextWrapping.Wrap
                    };
                    body.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
                    AppendInlineMarkdown(body.Inlines, numbered.Text, codeFont);
                    Grid.SetColumn(body, 1);

                    row.Children.Add(marker);
                    row.Children.Add(body);
                    ReleaseNotesPanel.Children.Add(row);
                    break;
                }

                case ReleaseNotesBlock.Paragraph paragraph:
                {
                    var tb = new TextBlock
                    {
                        FontFamily = uiFont,
                        FontSize = 12,
                        LineHeight = 18,
                        TextWrapping = TextWrapping.Wrap,
                        Margin = new Thickness(0, 0, 0, 6)
                    };
                    tb.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
                    AppendInlineMarkdown(tb.Inlines, paragraph.Text, codeFont);
                    ReleaseNotesPanel.Children.Add(tb);
                    break;
                }

                case ReleaseNotesBlock.Divider:
                {
                    var line = new Border
                    {
                        Height = 1,
                        Margin = new Thickness(0, 6, 0, 6)
                    };
                    line.SetResourceReference(Border.BackgroundProperty, "ControlBorderBrush");
                    ReleaseNotesPanel.Children.Add(line);
                    break;
                }
            }
        }
    }

    private void AppendInlineMarkdown(InlineCollection inlines, string text, FontFamily codeFont)
    {
        foreach (MarkdownInline span in ReleaseNotesMarkdown.ParseInline(text))
        {
            switch (span)
            {
                case MarkdownInline.Plain plain:
                    inlines.Add(new Run(plain.Text));
                    break;

                case MarkdownInline.Bold bold:
                {
                    var run = new Run(bold.Text) { FontWeight = FontWeights.SemiBold };
                    run.SetResourceReference(TextElement.ForegroundProperty, "TextPrimaryBrush");
                    inlines.Add(run);
                    break;
                }

                case MarkdownInline.Italic italic:
                    inlines.Add(new Run(italic.Text) { FontStyle = FontStyles.Italic });
                    break;

                case MarkdownInline.Code code:
                {
                    var run = new Run($" {code.Text} ")
                    {
                        FontFamily = codeFont,
                        FontSize = 11.5
                    };
                    run.SetResourceReference(TextElement.ForegroundProperty, "TextPrimaryBrush");
                    run.SetResourceReference(TextElement.BackgroundProperty, "ControlBorderBrush");
                    inlines.Add(run);
                    break;
                }

                case MarkdownInline.Link link:
                {
                    if (ReleaseNotesMarkdown.IsSafeHttpUrl(link.Url) && Uri.TryCreate(link.Url, UriKind.Absolute, out var uri))
                    {
                        var hyperlink = new Hyperlink(new Run(link.Label))
                        {
                            NavigateUri = uri
                        };
                        hyperlink.SetResourceReference(TextElement.ForegroundProperty, "AccentBrush");
                        hyperlink.RequestNavigate += (_, args) =>
                        {
                            args.Handled = true;
                            if (ReleaseNotesMarkdown.IsSafeHttpUrl(args.Uri?.AbsoluteUri))
                            {
                                try
                                {
                                    Process.Start(new ProcessStartInfo(args.Uri!.AbsoluteUri) { UseShellExecute = true });
                                }
                                catch (Exception ex)
                                {
                                    ShowError(L.Format("Update_OpenBrowserError", ex.Message));
                                }
                            }
                        };
                        inlines.Add(hyperlink);
                    }
                    else
                    {
                        inlines.Add(new Run(link.Label));
                    }
                    break;
                }
            }
        }
    }

    private void OpenReleasePage_Click(object sender, RoutedEventArgs e)
    {
        string? url = _currentResult?.Release?.HtmlUrl;
        if (string.IsNullOrWhiteSpace(url))
        {
            url = UpdateService.ReleasesPageUrl;
        }

        try
        {
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            ShowError(L.Format("Update_OpenBrowserError", ex.Message));
        }
    }

    private async void CheckAgain_Click(object sender, RoutedEventArgs e) => await CheckNowAsync();

    private void SetBusy(bool busy, string? status = null, bool indeterminate = true)
    {
        _isBusy = busy;
        CloseIconButton.IsEnabled = !busy;
        CloseButton.IsEnabled = !busy;
        CheckAgainButton.IsEnabled = !busy;
        UpdateNowButton.IsEnabled = !busy && _currentResult?.SelectedAsset is not null;
        SkipVersionButton.IsEnabled = !busy;
        OpenReleaseFromUpdateButton.IsEnabled = !busy;
        OpenReleasePageButton.IsEnabled = !busy;

        if (busy)
        {
            ProgressPanel.Visibility = Visibility.Visible;
            ProgressStatusText.Text = status ?? string.Empty;
            ProgressPercentText.Text = string.Empty;
            DownloadProgressBar.IsIndeterminate = indeterminate;
            DownloadProgressBar.Value = 0;
        }
        else
        {
            ProgressPanel.Visibility = Visibility.Collapsed;
            DownloadProgressBar.IsIndeterminate = false;
        }
    }

    private void ShowError(string message)
    {
        ErrorText.Text = message;
        ErrorBanner.Visibility = Visibility.Visible;
    }

    private static string FormatBytes(long bytes)
    {
        if (bytes < 1024) return $"{bytes} B";
        double kb = bytes / 1024.0;
        if (kb < 1024) return $"{kb:0.0} KB";
        double mb = kb / 1024.0;
        return $"{mb:0.0} MB";
    }

    private void Close_Click(object sender, RoutedEventArgs e) => Close();

    private void Overlay_MouseDown(object sender, MouseButtonEventArgs e) => Close();

    private void Card_MouseDown(object sender, MouseButtonEventArgs e) => e.Handled = true;
}
