using MusicoWindows.Core;
using Xunit;

namespace MusicoWindows.Tests;

public sealed class ResponsiveLayoutTests
{
    [Fact]
    public void WindowMinDimensionsAllowCompactDesktopWindows()
    {
        Assert.Equal(560, WindowStateData.MinWidth);
        Assert.Equal(520, WindowStateData.MinHeight);
    }

    [Theory]
    [InlineData(560, false, false, 148, 42, 10, 6)]
    [InlineData(699, false, false, 148, 42, 10, 6)]
    [InlineData(700, false, true, 156, 46, 12, 8)]
    [InlineData(739, false, true, 156, 46, 12, 8)]
    [InlineData(740, false, true, 190, 52, 16, 12)]
    [InlineData(820, false, true, 190, 52, 16, 12)]
    [InlineData(979, false, true, 190, 52, 16, 12)]
    [InlineData(980, true, true, 240, 52, 16, 12)]
    [InlineData(1180, true, true, 240, 52, 16, 12)]
    public void PlayerBarAdaptsVolumeAndTransportAcrossWidthTiers(
        double width,
        bool expectedVolume,
        bool expectedExtended,
        double expectedLeftWidth,
        double expectedArtwork,
        double expectedPadding,
        double expectedCenterMargin)
    {
        PlayerBarLayoutState state = ResponsiveLayout.ResolvePlayerBar(width);
        Assert.Equal(expectedVolume, state.ShowVolumeControls);
        Assert.Equal(expectedExtended, state.ShowExtendedTransport);
        Assert.Equal(expectedLeftWidth, state.LeftColumnWidth);
        Assert.Equal(expectedArtwork, state.ArtworkSize);
        Assert.Equal(expectedPadding, state.HorizontalPadding);
        Assert.Equal(expectedCenterMargin, state.CenterHorizontalMargin);
    }

    [Theory]
    [InlineData(560, false, 24)]
    [InlineData(799, false, 24)]
    [InlineData(800, true, 32)]
    [InlineData(1180, true, 32)]
    public void FullPlayerSwitchesBetweenStatus2SingleColumnAndStatus3TwoColumn(
        double width,
        bool expectedTwoColumn,
        double expectedMargin)
    {
        FullPlayerLayoutState state = ResponsiveLayout.ResolveFullPlayer(width);
        Assert.Equal(expectedTwoColumn, state.IsTwoColumn);
        Assert.Equal(expectedMargin, state.ColumnHorizontalMargin);
    }

    [Theory]
    [InlineData(560, true, false, 48, true, 0)]
    [InlineData(739, true, false, 48, true, 0)]
    [InlineData(740, true, false, 48, false, 300)]
    [InlineData(859, true, false, 48, false, 300)]
    [InlineData(860, true, true, 240, false, 300)]
    [InlineData(959, true, true, 240, false, 300)]
    [InlineData(960, true, true, 240, false, 340)]
    [InlineData(1180, false, false, 48, false, 340)]
    public void ShellResolvesNavAutoCollapseAndSidePanelDockOrOverlay(
        double width,
        bool userNavExpanded,
        bool expectedNavExpanded,
        double expectedNavWidth,
        bool expectedOverlaySidePanel,
        double expectedSidePanelWidth)
    {
        ShellLayoutState state = ResponsiveLayout.ResolveShell(width, userNavExpanded);
        Assert.Equal(expectedNavExpanded, state.EffectiveNavExpanded);
        Assert.Equal(expectedNavWidth, state.NavWidth);
        Assert.Equal(expectedOverlaySidePanel, state.OverlaySidePanel);
        Assert.Equal(expectedSidePanelWidth, state.SidePanelWidth);
    }
}
