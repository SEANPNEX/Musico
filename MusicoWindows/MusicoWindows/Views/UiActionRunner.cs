using System;
using System.Threading.Tasks;
using System.Windows;
using MusicoWindows.Core;

namespace MusicoWindows.Views;

/// <summary>
/// Safely executes async UI click/event handlers so unhandled exceptions never escape
/// <c>async void</c> methods into <c>DispatcherUnhandledException</c> (which terminates the app).
/// </summary>
internal static class UiActionRunner
{
    public static async Task RunSafeAsync(
        Func<Task> action,
        string context,
        Action<string, string?, Action?>? showToast = null,
        string? errorTitle = null)
    {
        try
        {
            await action();
        }
        catch (OperationCanceledException)
        {
            // Expected cancellation; ignore silently.
        }
        catch (Exception ex)
        {
            CrashLogger.WriteCrashLog(ex, context);
            if (showToast is not null)
            {
                string msg = string.IsNullOrWhiteSpace(errorTitle)
                    ? ex.Message
                    : $"{errorTitle}: {ex.Message}";
                var dispatcher = Application.Current?.Dispatcher;
                if (dispatcher is not null && !dispatcher.CheckAccess())
                {
                    _ = dispatcher.BeginInvoke(() => showToast(msg, null, null));
                }
                else
                {
                    showToast(msg, null, null);
                }
            }
        }
    }
}
