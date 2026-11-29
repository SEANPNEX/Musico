using System;

namespace MusicoWindows.Core;

public sealed record PlayerBarLayoutState(
    bool ShowVolumeControls,
    bool ShowExtendedTransport,
    double LeftColumnWidth,
    double ArtworkSize,
    double HorizontalPadding,
    double CenterHorizontalMargin);

public sealed record FullPlayerLayoutState(
    bool IsTwoColumn,
    double ColumnHorizontalMargin);

public sealed record ShellLayoutState(
    bool EffectiveNavExpanded,
    double NavWidth,
    bool OverlaySidePanel,
    double SidePanelWidth);

/// <summary>
/// Pure-C# responsive breakpoints for Windows WPF shell, player bar, and full player.
/// </summary>
public static class ResponsiveLayout
{
    public const double PlayerBarVolumeMinWidth = 980.0;
    public const double PlayerBarExtendedTransportMinWidth = 700.0;
    public const double FullPlayerTwoColumnMinWidth = 800.0;
    public const double NavAutoCollapseMaxWidth = 860.0;
    public const double SidePanelOverlayMaxWidth = 740.0;
    public const double SidePanelWideMinWidth = 960.0;

    public static PlayerBarLayoutState ResolvePlayerBar(double width)
    {
        double w = SanitizeWidth(width);
        if (w >= PlayerBarVolumeMinWidth)
        {
            return new PlayerBarLayoutState(
                ShowVolumeControls: true,
                ShowExtendedTransport: true,
                LeftColumnWidth: 240,
                ArtworkSize: 52,
                HorizontalPadding: 16,
                CenterHorizontalMargin: 12);
        }

        if (w >= 740.0)
        {
            return new PlayerBarLayoutState(
                ShowVolumeControls: false,
                ShowExtendedTransport: true,
                LeftColumnWidth: 190,
                ArtworkSize: 52,
                HorizontalPadding: 16,
                CenterHorizontalMargin: 12);
        }

        if (w >= PlayerBarExtendedTransportMinWidth)
        {
            return new PlayerBarLayoutState(
                ShowVolumeControls: false,
                ShowExtendedTransport: true,
                LeftColumnWidth: 156,
                ArtworkSize: 46,
                HorizontalPadding: 12,
                CenterHorizontalMargin: 8);
        }

        return new PlayerBarLayoutState(
            ShowVolumeControls: false,
            ShowExtendedTransport: false,
            LeftColumnWidth: 148,
            ArtworkSize: 42,
            HorizontalPadding: 10,
            CenterHorizontalMargin: 6);
    }

    public static FullPlayerLayoutState ResolveFullPlayer(double width)
    {
        double w = SanitizeWidth(width);
        bool twoColumn = w >= FullPlayerTwoColumnMinWidth;
        return new FullPlayerLayoutState(
            IsTwoColumn: twoColumn,
            ColumnHorizontalMargin: twoColumn ? 32 : 24);
    }

    public static ShellLayoutState ResolveShell(double width, bool userNavExpanded)
    {
        double w = SanitizeWidth(width);
        bool effectiveNavExpanded = userNavExpanded && w >= NavAutoCollapseMaxWidth;
        double navWidth = effectiveNavExpanded ? 240 : 48;
        bool overlaySidePanel = w < SidePanelOverlayMaxWidth;
        double sidePanelWidth = overlaySidePanel ? 0 : (w >= SidePanelWideMinWidth ? 340 : 300);
        return new ShellLayoutState(
            EffectiveNavExpanded: effectiveNavExpanded,
            NavWidth: navWidth,
            OverlaySidePanel: overlaySidePanel,
            SidePanelWidth: sidePanelWidth);
    }

    private static double SanitizeWidth(double width) =>
        double.IsFinite(width) && width > 0 ? width : WindowStateData.DefaultWidth;
}
