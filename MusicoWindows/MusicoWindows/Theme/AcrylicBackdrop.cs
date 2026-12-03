using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using MusicoWindows.Core;
using MusicoWindows.Models;

namespace MusicoWindows.Theme;

/// <summary>
/// Applies Windows 11 native DWM rounded corners / system backdrop (when opaque default)
/// and Windows 10 Acrylic / BlurBehind window composition via SetWindowCompositionAttribute
/// (for custom opacity or tinted translucency across Windows 10 and Windows 11).
/// </summary>
public static class AcrylicBackdrop
{
    private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWA_SYSTEMBACKDROP_TYPE = 38;

    private const int DWMWCP_ROUND = 2;

    private const int DWMSBT_NONE = 1;
    private const int DWMSBT_TRANSIENTWINDOW = 3;

    private enum AccentState
    {
        ACCENT_DISABLED = 0,
        ACCENT_ENABLE_GRADIENT = 1,
        ACCENT_ENABLE_TRANSPARENTGRADIENT = 2,
        ACCENT_ENABLE_BLURBEHIND = 3,
        ACCENT_ENABLE_ACRYLICBLURBEHIND = 4,
        ACCENT_INVALID_STATE = 5
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct AccentPolicy
    {
        public AccentState AccentState;
        public uint AccentFlags;
        public uint GradientColor;
        public int AnimationId;
    }

    private enum WindowCompositionAttribute
    {
        WCA_ACCENT_POLICY = 19
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WindowCompositionAttributeData
    {
        public WindowCompositionAttribute Attribute;
        public IntPtr Data;
        public int SizeOfData;
    }

    [DllImport("user32.dll")]
    private static extern int SetWindowCompositionAttribute(IntPtr hwnd, ref WindowCompositionAttributeData data);

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int dwAttribute, ref int pvAttribute, int cbAttribute);

    /// <summary>
    /// Applies Windows 11 DWM attributes and Acrylic / BlurBehind composition to the window.
    /// </summary>
    public static void Apply(
        Window window,
        bool isDark,
        Color? tintBaseColor = null,
        double backgroundOpacity = 1.0,
        bool hasCustomBackgroundColor = false,
        bool hasBackgroundImage = false,
        double? sidebarOpacity = null,
        bool hasCustomSidebarColor = false)
    {
        if (!OperatingSystem.IsWindows())
            return;

        try
        {
            var hwnd = new WindowInteropHelper(window).Handle;
            if (hwnd == IntPtr.Zero)
                return;

            var hwndSource = HwndSource.FromHwnd(hwnd);
            if (hwndSource?.CompositionTarget != null)
            {
                hwndSource.CompositionTarget.BackgroundColor = Colors.Transparent;
            }

            Version osVersion = Environment.OSVersion.Version;
            if (WindowsVersionHelper.IsWindows11(osVersion))
            {
                int darkMode = isDark ? 1 : 0;
                DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref darkMode, sizeof(int));

                int cornerPref = DWMWCP_ROUND;
                DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, ref cornerPref, sizeof(int));
            }

            WindowsBackdropKind kind = WindowsVersionHelper.ResolveBackdropKind(
                osVersion,
                backgroundOpacity,
                hasCustomBackgroundColor,
                hasBackgroundImage,
                sidebarOpacity,
                hasCustomSidebarColor);

            if (kind == WindowsBackdropKind.DwmTransientWindow)
            {
                ApplyCompositionPolicy(hwnd, new AccentPolicy { AccentState = AccentState.ACCENT_DISABLED });
                int backdropType = DWMSBT_TRANSIENTWINDOW;
                DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, ref backdropType, sizeof(int));
                return;
            }

            if (WindowsVersionHelper.SupportsDwmSystemBackdrop(osVersion))
            {
                int noneBackdrop = DWMSBT_NONE;
                DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, ref noneBackdrop, sizeof(int));
            }

            double clampedBgOpacity = AppearanceSettings.ClampBackgroundOpacity(backgroundOpacity);
            double clampedSidebarOpacity = sidebarOpacity.HasValue
                ? AppearanceSettings.ClampSidebarOpacity(sidebarOpacity.Value)
                : clampedBgOpacity;
            double effectiveMinOpacity = Math.Min(clampedBgOpacity, clampedSidebarOpacity);

            Color resolvedTint = tintBaseColor ?? (isDark ? Color.FromRgb(0x18, 0x18, 0x18) : Color.FromRgb(0xF2, 0xF2, 0xF2));
            uint tintAbgr = ColorMath.ToAcrylicAbgr(
                new RgbColor(resolvedTint.R, resolvedTint.G, resolvedTint.B),
                effectiveMinOpacity);

            var accent = new AccentPolicy
            {
                AccentState = kind == WindowsBackdropKind.Acrylic
                    ? AccentState.ACCENT_ENABLE_ACRYLICBLURBEHIND
                    : AccentState.ACCENT_ENABLE_BLURBEHIND,
                AccentFlags = 2,
                GradientColor = tintAbgr,
                AnimationId = 0
            };

            ApplyCompositionPolicy(hwnd, accent);
        }
        catch
        {
            // Silently ignore if DWM composition is unavailable (e.g., RDP or Basic theme)
        }
    }

    /// <summary>
    /// Temporarily downgrades ACCENT_ENABLE_ACRYLICBLURBEHIND to ACCENT_ENABLE_GRADIENT during
    /// interactive window move/resize to avoid the well-known Windows DWM Acrylic drag stutter,
    /// and restores full Acrylic composition once the move/resize ends.
    /// </summary>
    public static void SetDragPerformanceMode(
        Window window,
        bool dragging,
        bool isDark,
        Color? tintBaseColor = null,
        double backgroundOpacity = 1.0,
        bool hasCustomBackgroundColor = false,
        bool hasBackgroundImage = false,
        double? sidebarOpacity = null,
        bool hasCustomSidebarColor = false)
    {
        if (!OperatingSystem.IsWindows())
            return;

        try
        {
            Version osVersion = Environment.OSVersion.Version;
            WindowsBackdropKind kind = WindowsVersionHelper.ResolveBackdropKind(
                osVersion,
                backgroundOpacity,
                hasCustomBackgroundColor,
                hasBackgroundImage,
                sidebarOpacity,
                hasCustomSidebarColor);

            if (kind != WindowsBackdropKind.Acrylic)
                return;

            if (!dragging)
            {
                Apply(
                    window,
                    isDark,
                    tintBaseColor,
                    backgroundOpacity,
                    hasCustomBackgroundColor,
                    hasBackgroundImage,
                    sidebarOpacity,
                    hasCustomSidebarColor);
                return;
            }

            var hwnd = new WindowInteropHelper(window).Handle;
            if (hwnd == IntPtr.Zero)
                return;

            Color resolvedTint = tintBaseColor ?? (isDark ? Color.FromRgb(0x18, 0x18, 0x18) : Color.FromRgb(0xF2, 0xF2, 0xF2));
            uint opaqueTintAbgr = (0xFFu << 24) | ((uint)resolvedTint.B << 16) | ((uint)resolvedTint.G << 8) | resolvedTint.R;

            var accent = new AccentPolicy
            {
                AccentState = AccentState.ACCENT_ENABLE_GRADIENT,
                AccentFlags = 2,
                GradientColor = opaqueTintAbgr,
                AnimationId = 0
            };
            ApplyCompositionPolicy(hwnd, accent);
        }
        catch
        {
            // Ignore composition errors during move/size transitions.
        }
    }

    private static void ApplyCompositionPolicy(IntPtr hwnd, AccentPolicy accent)
    {
        int size = Marshal.SizeOf(accent);
        IntPtr accentPtr = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.StructureToPtr(accent, accentPtr, false);
            var data = new WindowCompositionAttributeData
            {
                Attribute = WindowCompositionAttribute.WCA_ACCENT_POLICY,
                SizeOfData = size,
                Data = accentPtr
            };
            SetWindowCompositionAttribute(hwnd, ref data);
        }
        finally
        {
            Marshal.FreeHGlobal(accentPtr);
        }
    }
}
