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
    private readonly int _capacity;
    private readonly object _lock = new();
    private readonly Dictionary<string, LinkedListNode<CacheEntry>> _map;
    private readonly LinkedList<CacheEntry> _lru = new();

    private readonly record struct CacheEntry(string Key, BitmapImage Image);

    public BitmapLruCache(int capacity = 400)
    {
        _capacity = Math.Max(1, capacity);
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
        lock (_lock)
        {
            if (_map.TryGetValue(key, out var existing))
            {
                existing.Value = new CacheEntry(key, bitmap);
                if (!ReferenceEquals(_lru.First, existing))
                {
                    _lru.Remove(existing);
                    _lru.AddFirst(existing);
                }
                return;
            }

            var node = new LinkedListNode<CacheEntry>(new CacheEntry(key, bitmap));
            _lru.AddFirst(node);
            _map[key] = node;

            while (_map.Count > _capacity && _lru.Last is { } tail)
            {
                _lru.RemoveLast();
                _map.Remove(tail.Value.Key);
            }
        }
    }
}
