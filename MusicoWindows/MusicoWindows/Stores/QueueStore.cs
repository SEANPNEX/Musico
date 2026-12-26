using MusicoWindows.Core;
using MusicoWindows.Models;

namespace MusicoWindows.Stores;

/// <summary>
/// The set of play queues and which one is active. There is always at least one queue.
/// </summary>
public sealed class QueueStore : ObservableStore, IDisposable
{
    private sealed class QueueFile
    {
        public List<PlayQueue> Queues { get; set; } = new();
        public Guid ActiveId { get; set; }
    }

    private readonly string _filePath;
    private readonly object _stateLock = new();
    private readonly DebouncedPersistence<QueueFile> _persistence;
    private List<PlayQueue> _queues;
    private Guid _activeId;
    private Guid _viewedId;

    public QueueStore(string stateDirectory)
    {
        _filePath = Path.Combine(stateDirectory, "queues.json");
        var file = Persistence.Load<QueueFile>(_filePath);
        if (file is { Queues.Count: > 0 })
        {
            _queues = file.Queues;
            _activeId = _queues.Any(q => q.Id == file.ActiveId) ? file.ActiveId : _queues[0].Id;
        }
        else
        {
            var first = new PlayQueue("Queue 1");
            _queues = [first];
            _activeId = first.Id;
        }
        _viewedId = _activeId;
        _persistence = new DebouncedPersistence<QueueFile>(
            _filePath,
            CreateSnapshot,
            TimeSpan.FromMilliseconds(300));
    }

    private QueueFile CreateSnapshot()
    {
        lock (_stateLock)
        {
            return new QueueFile
            {
                Queues = _queues.Select(q => q.Clone()).ToList(),
                ActiveId = _activeId
            };
        }
    }

    public event Action? QueuesChanged;

    public IReadOnlyList<PlayQueue> Queues
    {
        get { lock (_stateLock) return _queues.ToArray(); }
    }

    public Guid ActiveId
    {
        get { lock (_stateLock) return _activeId; }
    }

    public PlayQueue Active
    {
        get { lock (_stateLock) return _queues.FirstOrDefault(q => q.Id == _activeId) ?? _queues[0]; }
    }

    public Guid ViewedQueueId
    {
        get { lock (_stateLock) return _viewedId; }
    }

    public PlayQueue Viewed
    {
        get
        {
            lock (_stateLock)
            {
                return _queues.FirstOrDefault(q => q.Id == _viewedId)
                       ?? (_queues.FirstOrDefault(q => q.Id == _activeId) ?? _queues[0]);
            }
        }
    }

    public PlayQueue? GetById(Guid id)
    {
        lock (_stateLock) return _queues.FirstOrDefault(q => q.Id == id);
    }

    public void SelectViewedQueue(Guid id)
    {
        lock (_stateLock)
        {
            if (_queues.All(q => q.Id != id)) return;
            if (_viewedId == id) return;
            _viewedId = id;
        }
        OnPropertyChanged(nameof(ViewedQueueId));
        OnPropertyChanged(nameof(Viewed));
    }

    public HashSet<string> GetAllReferencedTrackIds()
    {
        var ids = new HashSet<string>(StringComparer.Ordinal);
        lock (_stateLock)
        {
            foreach (var q in _queues)
            {
                foreach (string id in q.TrackIds)
                {
                    if (!string.IsNullOrWhiteSpace(id))
                    {
                        ids.Add(id);
                    }
                }
            }
        }
        return ids;
    }

    public static string FormatCloudSearchQueueName(string sourceName, string query)
    {
        string ext = string.IsNullOrWhiteSpace(sourceName) ? "Cloud" : sourceName.Trim();
        string q = (query ?? string.Empty).Trim();
        return q.Length > 0 ? $"Search ({ext}): {q}" : $"Search ({ext})";
    }

    public void Save() => _persistence.SaveNow();

    public void Flush() => _persistence.Flush();

    public void Dispose() => _persistence.Dispose();

    private void ScheduleSave() => _persistence.Schedule();

    public void Update(Guid id, Action<PlayQueue> action)
    {
        bool isActive;
        bool isViewed;
        lock (_stateLock)
        {
            var queue = _queues.FirstOrDefault(q => q.Id == id);
            if (queue is null) return;
            action(queue);
            isActive = id == _activeId;
            isViewed = id == _viewedId;
        }
        ScheduleSave();
        OnPropertyChanged(nameof(Queues));
        if (isActive)
        {
            OnPropertyChanged(nameof(Active));
        }
        if (isViewed)
        {
            OnPropertyChanged(nameof(Viewed));
        }
        QueuesChanged?.Invoke();
    }

    public void UpdateActive(Action<PlayQueue> action) => Update(_activeId, action);

    /// <summary>Records the playback position in memory without writing to disk; flush via Save().</summary>
    public void SetActivePosition(double seconds)
    {
        lock (_stateLock)
        {
            Active.PositionSeconds = seconds;
        }
    }

    public static string FormatSearchQueueName(SearchField field, string query)
    {
        string trimmed = query.Trim();
        string prefix = field switch
        {
            SearchField.Artist => "Artist",
            SearchField.Album => "Album",
            SearchField.Genre => "Genre",
            _ => "Keyword"
        };
        return $"{prefix}: {trimmed}";
    }

    public (Guid QueueId, bool WasActive) CreateOrReplaceQueue(
        string name,
        IReadOnlyList<string> trackIds,
        int startAt = 0,
        bool activate = false,
        bool? shuffle = null)
    {
        string title = name.Trim();
        if (title.Length == 0)
        {
            title = "Queue";
        }

        bool existingMatched = false;
        bool wasActive = false;
        bool activeChanged = false;
        bool isActive = false;
        bool isViewed = false;
        Guid resultId;

        lock (_stateLock)
        {
            var existing = _queues.FirstOrDefault(q => string.Equals(q.Name, title, StringComparison.Ordinal));
            if (existing is not null)
            {
                existingMatched = true;
                wasActive = existing.Id == _activeId;
                existing.Replace(trackIds, startAt);
                if (shuffle is bool s)
                {
                    existing.SetShuffle(s);
                }

                if (activate && _activeId != existing.Id)
                {
                    _activeId = existing.Id;
                    activeChanged = true;
                }

                isActive = _activeId == existing.Id;
                isViewed = _viewedId == existing.Id;
                resultId = existing.Id;
            }
            else
            {
                var queue = new PlayQueue(title);
                queue.Replace(trackIds, startAt);
                if (shuffle is bool shuf)
                {
                    queue.SetShuffle(shuf);
                }
                _queues = [.. _queues, queue];

                if (activate)
                {
                    _activeId = queue.Id;
                    activeChanged = true;
                    isActive = true;
                }
                resultId = queue.Id;
            }
        }

        ScheduleSave();
        if (activeChanged)
        {
            OnPropertyChanged(nameof(ActiveId));
        }
        OnPropertyChanged(nameof(Queues));
        if (isActive)
        {
            OnPropertyChanged(nameof(Active));
        }
        if (existingMatched && isViewed)
        {
            OnPropertyChanged(nameof(Viewed));
        }
        QueuesChanged?.Invoke();
        return (resultId, wasActive);
    }

    public void SortQueue(Guid id, TrackSortMode mode, LibraryStore library, PlayHistoryStore history)
    {
        Update(id, q => q.Sort(mode, library.GetTrack, history.GetCount));
    }

    public void SortActive(TrackSortMode mode, LibraryStore library, PlayHistoryStore history) =>
        SortQueue(_activeId, mode, library, history);

    public Guid AddQueue(string? name = null) =>
        AddQueue(name, Array.Empty<string>(), 0, activate: false);

    public Guid AddQueue(string? name, IReadOnlyList<string> trackIds, int startAt = 0, bool activate = false)
    {
        PlayQueue queue;
        lock (_stateLock)
        {
            string title = name?.Trim() ?? string.Empty;
            if (title.Length == 0)
            {
                var used = new HashSet<string>(_queues.Select(q => q.Name), StringComparer.Ordinal);
                for (int n = 1; ; n++)
                {
                    string candidate = $"Queue {n}";
                    if (!used.Contains(candidate))
                    {
                        title = candidate;
                        break;
                    }
                }
            }

            queue = new PlayQueue(title);
            if (trackIds.Count > 0)
            {
                queue.Replace(trackIds, startAt);
            }
            _queues = [.. _queues, queue];
            if (activate)
            {
                _activeId = queue.Id;
            }
        }

        ScheduleSave();
        if (activate)
        {
            OnPropertyChanged(nameof(ActiveId));
            OnPropertyChanged(nameof(Active));
        }
        OnPropertyChanged(nameof(Queues));
        QueuesChanged?.Invoke();
        return queue.Id;
    }

    public void Rename(Guid id, string name)
    {
        string title = name.Trim();
        if (title.Length == 0) return;
        Update(id, q => q.Name = title);
    }

    /// <summary>Deletes a queue. The last remaining queue cannot be deleted.</summary>
    public void Delete(Guid id)
    {
        bool activeChanged = false;
        bool viewedChanged = false;
        lock (_stateLock)
        {
            if (_queues.Count <= 1) return;
            int index = _queues.FindIndex(q => q.Id == id);
            if (index < 0) return;

            var updated = new List<PlayQueue>(_queues);
            updated.RemoveAt(index);
            _queues = updated;

            if (_activeId == id)
            {
                _activeId = _queues[Math.Min(index, _queues.Count - 1)].Id;
                activeChanged = true;
            }

            if (_viewedId == id)
            {
                _viewedId = _queues[Math.Min(index, _queues.Count - 1)].Id;
                viewedChanged = true;
            }
        }

        ScheduleSave();
        if (activeChanged)
        {
            OnPropertyChanged(nameof(ActiveId));
            OnPropertyChanged(nameof(Active));
        }
        if (viewedChanged)
        {
            OnPropertyChanged(nameof(ViewedQueueId));
            OnPropertyChanged(nameof(Viewed));
        }
        OnPropertyChanged(nameof(Queues));
        QueuesChanged?.Invoke();
    }

    public void SetActive(Guid id)
    {
        lock (_stateLock)
        {
            if (_queues.All(q => q.Id != id)) return;
            if (_activeId == id) return;
            _activeId = id;
        }
        ScheduleSave();
        OnPropertyChanged(nameof(ActiveId));
        OnPropertyChanged(nameof(Active));
    }

    /// <summary>Drops tracks that left the library from every queue.</summary>
    public void RemoveTracks(ISet<string> ids)
    {
        if (ids.Count == 0) return;
        lock (_stateLock)
        {
            foreach (var q in _queues)
            {
                var valid = new HashSet<string>(q.TrackIds);
                valid.ExceptWith(ids);
                q.RemoveTracksNotIn(valid);
            }
        }
        ScheduleSave();
        OnPropertyChanged(nameof(Queues));
        OnPropertyChanged(nameof(Active));
        OnPropertyChanged(nameof(Viewed));
        QueuesChanged?.Invoke();
    }

    /// <summary>Updates track IDs across all queues when legacy track paths/IDs migrate.</summary>
    public void MigrateTracks(IReadOnlyDictionary<string, string> idMigrations)
    {
        if (idMigrations.Count == 0) return;
        bool changed = false;
        lock (_stateLock)
        {
            foreach (var q in _queues)
            {
                if (q.MigrateTrackIds(idMigrations))
                {
                    changed = true;
                }
            }
        }
        if (!changed) return;
        ScheduleSave();
        OnPropertyChanged(nameof(Queues));
        OnPropertyChanged(nameof(Active));
        OnPropertyChanged(nameof(Viewed));
        QueuesChanged?.Invoke();
    }
}
