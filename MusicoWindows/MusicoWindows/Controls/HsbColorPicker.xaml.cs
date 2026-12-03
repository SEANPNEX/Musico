using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using MusicoWindows.Models;
using WpfColor = System.Windows.Media.Color;

namespace MusicoWindows.Controls;

public partial class HsbColorPicker : UserControl
{
    private const double WheelSize = 184.0;
    private const double WheelCenter = WheelSize / 2.0;
    private const double OuterRadius = 86.0;
    private const double InnerRadius = 66.0;
    private const double CenterRingRadius = (OuterRadius + InnerRadius) / 2.0;
    private const double SquareLeft = 51.0;
    private const double SquareTop = 51.0;
    private const double SquareSize = 82.0;
    private const double ThumbSize = 14.0;

    private enum WheelDragTarget
    {
        None,
        Ring,
        Square
    }

    private enum SliderKind
    {
        None,
        Hue,
        Saturation,
        Brightness
    }

    private static BitmapSource? s_hueRingBitmap;

    private HsbColor _hsb = new(215.0, 0.49, 0.23);
    private bool _isUpdatingUi;
    private WheelDragTarget _wheelDragTarget = WheelDragTarget.None;
    private SliderKind _activeSlider = SliderKind.None;

    public event EventHandler<RgbColor>? ColorChangedByUser;

    public HsbColorPicker()
    {
        InitializeComponent();
        HueRingImage.Source = GetOrCreateHueRingBitmap();
        SizeChanged += OnPickerSizeChanged;
        UpdateVisuals();
    }

    private void OnPickerSizeChanged(object sender, SizeChangedEventArgs e)
    {
        ApplyResponsiveLayout(e.NewSize.Width);
    }

    private void ApplyResponsiveLayout(double width)
    {
        if (width <= 0) return;
        bool stacked = width < 460;
        if (stacked)
        {
            RootLayoutGrid.ColumnDefinitions[0].Width = new GridLength(1, GridUnitType.Star);
            RootLayoutGrid.ColumnDefinitions[1].Width = new GridLength(0);
            Grid.SetRow(WheelCanvas, 0);
            Grid.SetColumn(WheelCanvas, 0);
            WheelCanvas.HorizontalAlignment = HorizontalAlignment.Center;
            Grid.SetRow(ControlsPanel, 1);
            Grid.SetColumn(ControlsPanel, 0);
            ControlsPanel.Margin = new Thickness(0, 12, 0, 0);
        }
        else
        {
            RootLayoutGrid.ColumnDefinitions[0].Width = new GridLength(196);
            RootLayoutGrid.ColumnDefinitions[1].Width = new GridLength(1, GridUnitType.Star);
            Grid.SetRow(WheelCanvas, 0);
            Grid.SetColumn(WheelCanvas, 0);
            WheelCanvas.HorizontalAlignment = HorizontalAlignment.Left;
            Grid.SetRow(ControlsPanel, 0);
            Grid.SetColumn(ControlsPanel, 1);
            ControlsPanel.Margin = new Thickness(12, 0, 0, 0);
        }
    }

    public void SetColor(RgbColor rgb)
    {
        if (ColorMath.HsbToRgb(_hsb) == rgb)
        {
            UpdateVisuals();
            return;
        }

        _hsb = ColorMath.RgbToHsb(
            rgb,
            fallbackHue: _hsb.Hue,
            fallbackSaturation: _hsb.Saturation);
        UpdateVisuals();
    }

    private static BitmapSource GetOrCreateHueRingBitmap()
    {
        if (s_hueRingBitmap is not null)
            return s_hueRingBitmap;

        const int scale = 2;
        const int width = (int)WheelSize * scale;
        const int height = (int)WheelSize * scale;
        const double center = WheelCenter * scale;
        const double outerPx = OuterRadius * scale;
        const double innerPx = InnerRadius * scale;
        const double featherPx = 1.5;

        var bmp = new WriteableBitmap(width, height, 96.0 * scale, 96.0 * scale, PixelFormats.Pbgra32, null);
        byte[] pixels = new byte[width * height * 4];

        for (int py = 0; py < height; py++)
        {
            double dy = (py + 0.5) - center;
            int rowOffset = py * width * 4;

            for (int px = 0; px < width; px++)
            {
                double dx = (px + 0.5) - center;
                double dist = Math.Sqrt(dx * dx + dy * dy);
                double alphaOuter = Math.Clamp((outerPx + (featherPx * 0.5) - dist) / featherPx, 0.0, 1.0);
                double alphaInner = Math.Clamp((dist - (innerPx - (featherPx * 0.5))) / featherPx, 0.0, 1.0);
                double alpha = Math.Min(alphaOuter, alphaInner);
                if (alpha <= 0.0)
                    continue;

                double deg = ColorMath.PointToHueDegrees(px + 0.5, py + 0.5, center, center);
                RgbColor rgb = ColorMath.HsbToRgb(deg, 1.0, 1.0);

                int idx = rowOffset + (px * 4);
                pixels[idx + 0] = (byte)Math.Clamp((int)Math.Round(rgb.B * alpha), 0, 255);
                pixels[idx + 1] = (byte)Math.Clamp((int)Math.Round(rgb.G * alpha), 0, 255);
                pixels[idx + 2] = (byte)Math.Clamp((int)Math.Round(rgb.R * alpha), 0, 255);
                pixels[idx + 3] = (byte)Math.Clamp((int)Math.Round(alpha * 255.0), 0, 255);
            }
        }

        bmp.WritePixels(new Int32Rect(0, 0, width, height), pixels, width * 4, 0);
        bmp.Freeze();
        s_hueRingBitmap = bmp;
        return bmp;
    }

    private void UpdateVisuals()
    {
        _isUpdatingUi = true;
        try
        {
            RgbColor currentRgb = ColorMath.HsbToRgb(_hsb);
            RgbColor pureHueRgb = ColorMath.HsbToRgb(_hsb.Hue, 1.0, 1.0);
            WpfColor currentWpf = ToWpfColor(currentRgb);
            WpfColor pureHueWpf = ToWpfColor(pureHueRgb);

            // Preview swatch & Hex field
            var previewBrush = new SolidColorBrush(currentWpf);
            previewBrush.Freeze();
            PreviewSwatch.Background = previewBrush;

            string hex = ColorMath.ToHex(currentRgb);
            if (!HexBox.IsKeyboardFocusWithin || !string.Equals(HexBox.Text, hex, StringComparison.OrdinalIgnoreCase))
            {
                HexBox.Text = hex;
            }

            // SB square horizontal layer (White -> PureHue)
            var sbHueBrush = new LinearGradientBrush(Colors.White, pureHueWpf, new Point(0, 0.5), new Point(1, 0.5));
            sbHueBrush.Freeze();
            SbHueLayer.Background = sbHueBrush;

            // Ring thumb position & fill
            (double rx, double ry) = ColorMath.HueDegreesToRingPoint(_hsb.Hue, WheelCenter, WheelCenter, CenterRingRadius);
            Canvas.SetLeft(RingThumb, rx - (ThumbSize / 2.0));
            Canvas.SetTop(RingThumb, ry - (ThumbSize / 2.0));
            var pureHueBrush = new SolidColorBrush(pureHueWpf);
            pureHueBrush.Freeze();
            RingThumbFill.Fill = pureHueBrush;

            // SB thumb position & fill
            double sbX = SquareLeft + (Math.Clamp(_hsb.Saturation, 0.0, 1.0) * SquareSize);
            double sbY = SquareTop + ((1.0 - Math.Clamp(_hsb.Brightness, 0.0, 1.0)) * SquareSize);
            Canvas.SetLeft(SbThumb, sbX - (ThumbSize / 2.0));
            Canvas.SetTop(SbThumb, sbY - (ThumbSize / 2.0));
            SbThumbFill.Fill = previewBrush;

            // Saturation & Brightness dynamic gradient tracks
            WpfColor satMin = ToWpfColor(ColorMath.HsbToRgb(_hsb.Hue, 0.0, _hsb.Brightness));
            WpfColor satMax = ToWpfColor(ColorMath.HsbToRgb(_hsb.Hue, 1.0, _hsb.Brightness));
            var satBrush = new LinearGradientBrush(satMin, satMax, new Point(0, 0.5), new Point(1, 0.5));
            satBrush.Freeze();
            SatTrackBorder.Background = satBrush;

            WpfColor briMin = ToWpfColor(ColorMath.HsbToRgb(_hsb.Hue, _hsb.Saturation, 0.0));
            WpfColor briMax = ToWpfColor(ColorMath.HsbToRgb(_hsb.Hue, _hsb.Saturation, 1.0));
            var briBrush = new LinearGradientBrush(briMin, briMax, new Point(0, 0.5), new Point(1, 0.5));
            briBrush.Freeze();
            BriTrackBorder.Background = briBrush;

            // Slider thumb fills & numeric labels
            HueThumbFill.Fill = pureHueBrush;
            SatThumbFill.Fill = previewBrush;
            BriThumbFill.Fill = previewBrush;

            HueValueText.Text = $"{(int)Math.Round(Math.Clamp(_hsb.Hue, 0.0, 360.0))}°";
            SatValueText.Text = $"{(int)Math.Round(Math.Clamp(_hsb.Saturation, 0.0, 1.0) * 100.0)}%";
            BriValueText.Text = $"{(int)Math.Round(Math.Clamp(_hsb.Brightness, 0.0, 1.0) * 100.0)}%";

            UpdateSliderThumbPosition(HueSliderArea, HueThumb, Math.Clamp(_hsb.Hue / 360.0, 0.0, 1.0));
            UpdateSliderThumbPosition(SatSliderArea, SatThumb, Math.Clamp(_hsb.Saturation, 0.0, 1.0));
            UpdateSliderThumbPosition(BriSliderArea, BriThumb, Math.Clamp(_hsb.Brightness, 0.0, 1.0));
        }
        finally
        {
            _isUpdatingUi = false;
        }
    }

    private static void UpdateSliderThumbPosition(FrameworkElement area, FrameworkElement thumb, double fraction)
    {
        double w = area.ActualWidth;
        double h = area.ActualHeight;
        if (w <= 0 || h <= 0)
            return;

        double usableW = Math.Max(1.0, w - ThumbSize);
        double left = Math.Clamp(fraction, 0.0, 1.0) * usableW;
        double top = (h - ThumbSize) / 2.0;
        Canvas.SetLeft(thumb, left);
        Canvas.SetTop(thumb, top);
    }

    private void ApplyUserHsb(HsbColor next)
    {
        _hsb = new HsbColor(
            Math.Clamp(double.IsNaN(next.Hue) || double.IsInfinity(next.Hue) ? 0.0 : next.Hue, 0.0, 360.0),
            Math.Clamp(double.IsNaN(next.Saturation) || double.IsInfinity(next.Saturation) ? 0.0 : next.Saturation, 0.0, 1.0),
            Math.Clamp(double.IsNaN(next.Brightness) || double.IsInfinity(next.Brightness) ? 0.0 : next.Brightness, 0.0, 1.0));
        UpdateVisuals();
        ColorChangedByUser?.Invoke(this, ColorMath.HsbToRgb(_hsb));
    }

    private void WheelCanvas_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        Point pt = e.GetPosition(WheelCanvas);
        double dx = pt.X - WheelCenter;
        double dy = pt.Y - WheelCenter;
        double dist = Math.Sqrt(dx * dx + dy * dy);
        _wheelDragTarget = dist >= (InnerRadius - 4.0) ? WheelDragTarget.Ring : WheelDragTarget.Square;
        WheelCanvas.CaptureMouse();
        ApplyWheelPoint(pt);
        e.Handled = true;
    }

    private void WheelCanvas_MouseMove(object sender, MouseEventArgs e)
    {
        if (_wheelDragTarget == WheelDragTarget.None)
            return;
        ApplyWheelPoint(e.GetPosition(WheelCanvas));
    }

    private void WheelCanvas_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_wheelDragTarget == WheelDragTarget.None)
            return;
        _wheelDragTarget = WheelDragTarget.None;
        WheelCanvas.ReleaseMouseCapture();
        e.Handled = true;
    }

    private void WheelCanvas_LostMouseCapture(object sender, MouseEventArgs e)
    {
        _wheelDragTarget = WheelDragTarget.None;
    }

    private void ApplyWheelPoint(Point pt)
    {
        switch (_wheelDragTarget)
        {
            case WheelDragTarget.Ring:
            {
                double deg = ColorMath.PointToHueDegrees(pt.X, pt.Y, WheelCenter, WheelCenter);
                ApplyUserHsb(_hsb with { Hue = deg });
                break;
            }
            case WheelDragTarget.Square:
            {
                (double s, double b) = ColorMath.PointToSaturationBrightness(pt.X, pt.Y, SquareLeft, SquareTop, SquareSize);
                ApplyUserHsb(_hsb with { Saturation = s, Brightness = b });
                break;
            }
        }
    }

    private void HueSlider_MouseLeftButtonDown(object sender, MouseButtonEventArgs e) =>
        BeginSliderDrag(SliderKind.Hue, HueSliderArea, e);

    private void HueSlider_MouseMove(object sender, MouseEventArgs e)
    {
        if (_activeSlider == SliderKind.Hue)
            ApplySliderPoint(SliderKind.Hue, HueSliderArea, e.GetPosition(HueSliderArea));
    }

    private void SatSlider_MouseLeftButtonDown(object sender, MouseButtonEventArgs e) =>
        BeginSliderDrag(SliderKind.Saturation, SatSliderArea, e);

    private void SatSlider_MouseMove(object sender, MouseEventArgs e)
    {
        if (_activeSlider == SliderKind.Saturation)
            ApplySliderPoint(SliderKind.Saturation, SatSliderArea, e.GetPosition(SatSliderArea));
    }

    private void BriSlider_MouseLeftButtonDown(object sender, MouseButtonEventArgs e) =>
        BeginSliderDrag(SliderKind.Brightness, BriSliderArea, e);

    private void BriSlider_MouseMove(object sender, MouseEventArgs e)
    {
        if (_activeSlider == SliderKind.Brightness)
            ApplySliderPoint(SliderKind.Brightness, BriSliderArea, e.GetPosition(BriSliderArea));
    }

    private void BeginSliderDrag(SliderKind kind, FrameworkElement area, MouseButtonEventArgs e)
    {
        _activeSlider = kind;
        area.CaptureMouse();
        ApplySliderPoint(kind, area, e.GetPosition(area));
        e.Handled = true;
    }

    private void Slider_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_activeSlider == SliderKind.None)
            return;
        _activeSlider = SliderKind.None;
        if (sender is UIElement area && area.IsMouseCaptured)
            area.ReleaseMouseCapture();
        e.Handled = true;
    }

    private void Slider_LostMouseCapture(object sender, MouseEventArgs e)
    {
        _activeSlider = SliderKind.None;
    }

    private void SliderArea_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateVisuals();

    private void ApplySliderPoint(SliderKind kind, FrameworkElement area, Point pt)
    {
        double w = area.ActualWidth;
        if (w <= 0)
            return;

        double usableW = Math.Max(1.0, w - ThumbSize);
        double fraction = Math.Clamp((pt.X - (ThumbSize / 2.0)) / usableW, 0.0, 1.0);
        switch (kind)
        {
            case SliderKind.Hue:
                ApplyUserHsb(_hsb with { Hue = fraction * 360.0 });
                break;
            case SliderKind.Saturation:
                ApplyUserHsb(_hsb with { Saturation = fraction });
                break;
            case SliderKind.Brightness:
                ApplyUserHsb(_hsb with { Brightness = fraction });
                break;
        }
    }

    private void HexBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_isUpdatingUi || !IsLoaded)
            return;
        if (!ColorMath.TryParseHex(HexBox.Text, out var rgb))
            return;

        if (ColorMath.HsbToRgb(_hsb) != rgb)
        {
            _hsb = ColorMath.RgbToHsb(rgb, fallbackHue: _hsb.Hue, fallbackSaturation: _hsb.Saturation);
            UpdateVisuals();
        }
        ColorChangedByUser?.Invoke(this, rgb);
    }

    private void HexBox_LostFocus(object sender, RoutedEventArgs e)
    {
        if (!IsLoaded)
            return;
        UpdateVisuals();
    }

    private static WpfColor ToWpfColor(RgbColor rgb) => WpfColor.FromRgb(rgb.R, rgb.G, rgb.B);
}
