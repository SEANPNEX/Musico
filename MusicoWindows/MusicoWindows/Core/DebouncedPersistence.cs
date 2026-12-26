namespace MusicoWindows.Core;

/// <summary>
/// Single-writer debounced background JSON persistence helper backed by atomic <see cref="Persistence.Save{T}"/>.
/// Lock hierarchy (outer -> inner; never invert):
///   1. <c>_writeLock</c> (serializes disk writes; calls <c>snapshotFactory</c> inside <c>_writeLock</c>)
///   5. <c>_scheduleLock</c> (leaf lock; never invokes callbacks or acquires another lock)
/// </summary>
public sealed class DebouncedPersistence<T> : IDisposable where T : class
{
    public static readonly TimeSpan DefaultDebounce = TimeSpan.FromMilliseconds(300);

    private readonly string _filePath;
    private readonly Func<T> _snapshotFactory;
    private readonly TimeSpan _debounce;
    private readonly bool _swallowExceptions;

    private readonly object _writeLock = new();
    private readonly object _scheduleLock = new();

    private Timer? _timer;
    private long _dirtyGeneration;
    private long _writtenGeneration;
    private bool _disposed;

    public DebouncedPersistence(
        string filePath,
        Func<T> snapshotFactory,
        TimeSpan? debounce = null,
        bool swallowExceptions = true)
    {
        if (string.IsNullOrWhiteSpace(filePath))
            throw new ArgumentException("File path must not be empty.", nameof(filePath));
        ArgumentNullException.ThrowIfNull(snapshotFactory);

        _filePath = filePath;
        _snapshotFactory = snapshotFactory;
        _debounce = debounce is { } d && d > TimeSpan.Zero ? d : DefaultDebounce;
        _swallowExceptions = swallowExceptions;
    }

    public bool HasPendingWrite
    {
        get
        {
            lock (_scheduleLock)
            {
                return _dirtyGeneration > _writtenGeneration;
            }
        }
    }

    /// <summary>
    /// Marks state dirty and arms (or resets) the debounce timer. O(1) and non-blocking.
    /// Safe to call while holding inner domain locks because it only touches the leaf <c>_scheduleLock</c>.
    /// </summary>
    public void Schedule()
    {
        lock (_scheduleLock)
        {
            if (_disposed) return;
            _dirtyGeneration++;
            int delayMs = Math.Max(1, (int)_debounce.TotalMilliseconds);
            if (_timer is null)
            {
                _timer = new Timer(OnTimerTick, null, delayMs, Timeout.Infinite);
            }
            else
            {
                _timer.Change(delayMs, Timeout.Infinite);
            }
        }
    }

    /// <summary>
    /// Synchronously flushes any pending dirty state to disk. No-op when clean.
    /// Must NOT be called while holding inner domain locks (e.g. LibraryStore._libraryMutationLock).
    /// </summary>
    public void Flush() => FlushInternal(drainAll: true, swallowOverride: null);

    /// <summary>
    /// Forces an immediate synchronous write of the latest snapshot even if <see cref="Schedule"/> was not called.
    /// Must NOT be called while holding inner domain locks.
    /// </summary>
    public void SaveNow(bool? swallowExceptions = null)
    {
        lock (_scheduleLock)
        {
            _dirtyGeneration++;
            _timer?.Change(Timeout.Infinite, Timeout.Infinite);
        }

        FlushInternal(drainAll: true, swallowOverride: swallowExceptions);
    }

    private void OnTimerTick(object? state) =>
        FlushInternal(drainAll: false, swallowOverride: null);

    private void FlushInternal(bool drainAll, bool? swallowOverride)
    {
        bool swallow = swallowOverride ?? _swallowExceptions;

        lock (_writeLock)
        {
            while (true)
            {
                long targetGen;
                lock (_scheduleLock)
                {
                    targetGen = _dirtyGeneration;
                    if (targetGen <= _writtenGeneration)
                    {
                        return;
                    }
                    if (drainAll)
                    {
                        _timer?.Change(Timeout.Infinite, Timeout.Infinite);
                    }
                }

                T snapshot = _snapshotFactory();
                try
                {
                    Persistence.Save(snapshot, _filePath);
                }
                catch when (swallow)
                {
                    // Best-effort persistence on background/shutdown.
                }

                lock (_scheduleLock)
                {
                    if (targetGen > _writtenGeneration)
                    {
                        _writtenGeneration = targetGen;
                    }

                    if (!drainAll || _dirtyGeneration <= _writtenGeneration)
                    {
                        return;
                    }
                }
            }
        }
    }

    public void Dispose()
    {
        Timer? timer;
        lock (_scheduleLock)
        {
            if (_disposed) return;
            _disposed = true;
            timer = _timer;
            _timer = null;
        }

        timer?.Dispose();
        FlushInternal(drainAll: true, swallowOverride: true);
    }
}
