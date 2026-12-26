using System;
using System.Collections.Generic;
using System.Windows.Media.Imaging;

namespace MusicoWindows.Controls;

/// <summary>
/// Thread-safe bounded LRU cache for frozen WPF BitmapImage instances.
/// Prevents whole-cache eviction cliffs while keeping memory usage bounded.
/// </summary>
internal sealed class BitmapLruCache
{
    public const long DefaultMaxBytes = 64L * 1024 * 1024;

    private readonly int _capacity;
    private readonly long _maxBytes;
    private readonly object _lock = new();
    private readonly Dictionary<string, LinkedListNode<CacheEntry>> _map;
    private readonly LinkedList<CacheEntry> _lru = new();
    private long _totalBytes;

    private readonly record struct CacheEntry(string Key, BitmapImage Image, long EstimatedBytes);

    public BitmapLruCache(int capacity = 400, long maxBytes = DefaultMaxBytes)
    {
        _capacity = Math.Max(1, capacity);
        _maxBytes = Math.Max(1024L * 1024, maxBytes);
        _map = new Dictionary<string, LinkedListNode<CacheEntry>>(StringComparer.Ordinal);
    }

    public bool TryGet(string key, out BitmapImage? bitmap)
    {
        lock (_lock)
        {
            if (_map.TryGetValue(key, out var node))
            {
                if (!ReferenceEquals(_lru.First, node))
                {
                    _lru.Remove(node);
                    _lru.AddFirst(node);
                }
                bitmap = node.Value.Image;
                return true;
            }
        }

        bitmap = null;
        return false;
    }

    public void Set(string key, BitmapImage bitmap)
    {
        long bytes = EstimateBytes(bitmap);
        lock (_lock)
        {
            if (_map.TryGetValue(key, out var existing))
            {
                _totalBytes = Math.Max(0, _totalBytes - existing.Value.EstimatedBytes);
                existing.Value = new CacheEntry(key, bitmap, bytes);
                _totalBytes += bytes;
                if (!ReferenceEquals(_lru.First, existing))
                {
                    _lru.Remove(existing);
                    _lru.AddFirst(existing);
                }
            }
            else
            {
                var node = new LinkedListNode<CacheEntry>(new CacheEntry(key, bitmap, bytes));
                _lru.AddFirst(node);
                _map[key] = node;
                _totalBytes += bytes;
            }

            while ((_map.Count > _capacity || (_totalBytes > _maxBytes && _map.Count > 1)) && _lru.Last is { } tail)
            {
                _lru.RemoveLast();
                _map.Remove(tail.Value.Key);
                _totalBytes = Math.Max(0, _totalBytes - tail.Value.EstimatedBytes);
            }
        }
    }

    private static long EstimateBytes(BitmapImage bitmap)
    {
        try
        {
            long width = Math.Max(1, bitmap.PixelWidth);
            long height = Math.Max(1, bitmap.PixelHeight);
            return width * height * 4L;
        }
        catch
        {
            return 64L * 1024;
        }
    }
}
