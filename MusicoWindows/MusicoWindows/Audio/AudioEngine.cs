using Microsoft.Win32;
using MusicoWindows.Models;
using NAudio.Wave;

namespace MusicoWindows.Audio;

/// <summary>
/// Plays one audio file at a time through AudioFileReader -> TenBandEqualizerSampleProvider -> WaveOutEvent.
/// Uses a generation token to ignore superseded PlaybackStopped callbacks and recovers output handles after sleep or device changes.
/// </summary>
public sealed class AudioEngine : IAudioEngine
{
    private static readonly TimeSpan IdleOutputReinitThreshold = TimeSpan.FromMinutes(2);

    private readonly object _lock = new();
    private AudioFileReader? _reader;
    private TenBandEqualizerSampleProvider? _equalizer;
    private WaveOutEvent? _waveOut;
    private EqSettings _eqSettings = new();
    private float _volume = 1.0f;
    private int _generation;
    private string? _loadedPath;
    private DateTimeOffset? _pausedAtUtc;
    private bool _hasStartedPlayback;
    private bool _outputNeedsReinit;
    private bool _powerEventsHooked;
    private bool _disposed;

    public event Action? TrackEnded;
    public event Action<string>? PlaybackError;

    public AudioEngine()
    {
        try
        {
            SystemEvents.PowerModeChanged += OnPowerModeChanged;
            _powerEventsHooked = true;
        }
        catch
        {
            // Ignore in headless environments without a message loop.
        }
    }

    public float Volume
    {
        get { lock (_lock) return _volume; }
        set
        {
            float clamped = Math.Clamp(value, 0f, 1f);
            lock (_lock)
            {
                _volume = clamped;
                if (_reader is not null)
                {
                    _reader.Volume = clamped;
                }
            }
        }
    }

    public double DurationSeconds
    {
        get
        {
            lock (_lock)
            {
                if (_reader is null) return 0;
                double total = _reader.TotalTime.TotalSeconds;
                return double.IsFinite(total) && total > 0 ? total : 0;
            }
        }
    }

    public double CurrentTimeSeconds
    {
        get
        {
            lock (_lock)
            {
                if (_reader is null) return 0;
                double current = _reader.CurrentTime.TotalSeconds;
                return double.IsFinite(current) && current >= 0 ? Math.Min(current, DurationSeconds) : 0;
            }
        }
    }

    public bool IsPlaying
    {
        get
        {
            lock (_lock)
            {
                return _waveOut?.PlaybackState == PlaybackState.Playing;
            }
        }
    }

    public void Load(string path)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
        {
            throw new FileNotFoundException("Audio file not found.", path);
        }

        Unload();

        AudioFileReader? reader = null;
        WaveOutEvent? waveOut = null;
        try
        {
            reader = new AudioFileReader(path);
            TenBandEqualizerSampleProvider eq;
            int token;

            lock (_lock)
            {
                reader.Volume = _volume;
                eq = new TenBandEqualizerSampleProvider(reader, _eqSettings);
                waveOut = new WaveOutEvent();
                token = _generation;
                waveOut.PlaybackStopped += (_, e) => HandlePlaybackStopped(token, e);
                waveOut.Init(eq);

                _reader = reader;
                _equalizer = eq;
                _waveOut = waveOut;
                _loadedPath = path;
                _pausedAtUtc = null;
                _hasStartedPlayback = false;
                _outputNeedsReinit = false;
            }
        }
        catch
        {
            waveOut?.Dispose();
            reader?.Dispose();
            throw;
        }
    }

    public void Play()
    {
        AudioFileReader? reader;
        TenBandEqualizerSampleProvider? equalizer;
        WaveOutEvent? oldOut = null;
        string? loadedPath;
        long savedPos;
        TimeSpan savedTime;
        float volume;
        EqSettings eqSettings;

        lock (_lock)
        {
            if (_disposed || _reader is null) return;
            if (_waveOut is not null &&
                _waveOut.PlaybackState == PlaybackState.Playing &&
                !_outputNeedsReinit)
            {
                return;
            }

            if (_reader.Position >= _reader.Length && _reader.Length > 0)
            {
                _reader.Position = 0;
            }

            bool shouldReinit = _waveOut is null ||
                                _outputNeedsReinit ||
                                (_hasStartedPlayback && _waveOut.PlaybackState == PlaybackState.Stopped) ||
                                (_pausedAtUtc is DateTimeOffset pausedAt &&
                                 DateTimeOffset.UtcNow - pausedAt >= IdleOutputReinitThreshold);

            if (!shouldReinit && _waveOut is not null)
            {
                try
                {
                    _waveOut.Play();
                    if (_waveOut.PlaybackState == PlaybackState.Playing)
                    {
                        _hasStartedPlayback = true;
                        _pausedAtUtc = null;
                        return;
                    }
                }
                catch
                {
                    // Fall through to output/file reinitialization.
                }
            }

            _generation++;
            oldOut = _waveOut;
            _waveOut = null;
            reader = _reader;
            equalizer = _equalizer;
            loadedPath = _loadedPath;
            savedPos = reader.Position;
            savedTime = reader.CurrentTime;
            volume = _volume;
            eqSettings = _eqSettings.Clone();
        }

        DisposeWaveOutSafely(oldOut);

        if (reader is not null && equalizer is not null &&
            TryPlayWithNewWaveOut(reader, equalizer, savedPos))
        {
            return;
        }

        if (!string.IsNullOrWhiteSpace(loadedPath) && File.Exists(loadedPath))
        {
            ReopenAndPlay(loadedPath, savedTime, volume, eqSettings);
            return;
        }

        lock (_lock)
        {
            _outputNeedsReinit = true;
        }
        throw new InvalidOperationException("Audio output device could not be resumed.");
    }

    private bool TryPlayWithNewWaveOut(
        AudioFileReader expectedReader,
        TenBandEqualizerSampleProvider equalizer,
        long savedPos)
    {
        WaveOutEvent? newOut = null;
        try
        {
            int token;
            lock (_lock)
            {
                if (_disposed || !ReferenceEquals(_reader, expectedReader)) return false;
                token = _generation;
                if (savedPos >= 0 && savedPos <= expectedReader.Length)
                {
                    expectedReader.Position = savedPos;
                }
                newOut = new WaveOutEvent();
                newOut.PlaybackStopped += (_, e) => HandlePlaybackStopped(token, e);
                newOut.Init(equalizer);
            }

            newOut.Play();

            lock (_lock)
            {
                if (_disposed || !ReferenceEquals(_reader, expectedReader))
                {
                    // Disposed or unloaded while starting; clean up below.
                }
                else if (newOut.PlaybackState == PlaybackState.Playing)
                {
                    _waveOut = newOut;
                    _hasStartedPlayback = true;
                    _outputNeedsReinit = false;
                    _pausedAtUtc = null;
                    newOut = null;
                    return true;
                }
            }
        }
        catch
        {
            // Fall through to cleanup and full reopen.
        }
        finally
        {
            DisposeWaveOutSafely(newOut);
        }

        return false;
    }

    private void ReopenAndPlay(string path, TimeSpan savedTime, float volume, EqSettings eqSettings)
    {
        AudioFileReader? freshReader = null;
        WaveOutEvent? freshOut = null;
        AudioFileReader? oldReader = null;
        WaveOutEvent? oldOut = null;

        try
        {
            freshReader = new AudioFileReader(path) { Volume = volume };
            if (savedTime > TimeSpan.Zero && freshReader.TotalTime > TimeSpan.Zero)
            {
                TimeSpan clamped = savedTime < freshReader.TotalTime ? savedTime : TimeSpan.Zero;
                freshReader.CurrentTime = clamped;
            }
            var freshEq = new TenBandEqualizerSampleProvider(freshReader, eqSettings);
            freshOut = new WaveOutEvent();

            int token;
            lock (_lock)
            {
                if (_disposed) return;
                token = ++_generation;
            }
            freshOut.PlaybackStopped += (_, e) => HandlePlaybackStopped(token, e);
            freshOut.Init(freshEq);
            freshOut.Play();

            if (freshOut.PlaybackState != PlaybackState.Playing)
            {
                throw new InvalidOperationException("Reinitialized audio output did not enter Playing state.");
            }

            lock (_lock)
            {
                if (_disposed)
                {
                    // Clean up new objects in finally/outer block.
                    throw new ObjectDisposedException(nameof(AudioEngine));
                }
                oldOut = _waveOut;
                oldReader = _reader;
                _reader = freshReader;
                _equalizer = freshEq;
                _waveOut = freshOut;
                _loadedPath = path;
                _hasStartedPlayback = true;
                _outputNeedsReinit = false;
                _pausedAtUtc = null;
                freshReader = null;
                freshOut = null;
            }
        }
        catch
        {
            lock (_lock)
            {
                _outputNeedsReinit = true;
            }
            throw;
        }
        finally
        {
            DisposeWaveOutSafely(freshOut);
            freshReader?.Dispose();
            DisposeWaveOutSafely(oldOut);
            oldReader?.Dispose();
        }
    }

    private static void DisposeWaveOutSafely(WaveOutEvent? waveOut)
    {
        if (waveOut is null) return;
        try { waveOut.Stop(); } catch { /* ignore */ }
        try { waveOut.Dispose(); } catch { /* ignore */ }
    }

    public void Pause()
    {
        lock (_lock)
        {
            _pausedAtUtc = DateTimeOffset.UtcNow;
            if (_waveOut is null) return;
            if (_waveOut.PlaybackState == PlaybackState.Playing)
            {
                _waveOut.Pause();
            }
        }
    }

    public void Seek(double seconds)
    {
        bool fireEnded = false;
        WaveOutEvent? waveOutToStop = null;
        lock (_lock)
        {
            if (_reader is null) return;
            double duration = DurationSeconds;
            double target = double.IsFinite(seconds) ? Math.Clamp(seconds, 0, duration) : 0;

            if (duration > 0 && target >= duration && _waveOut?.PlaybackState == PlaybackState.Playing)
            {
                _generation++;
                waveOutToStop = _waveOut;
                _reader.CurrentTime = _reader.TotalTime;
                fireEnded = true;
            }
            else
            {
                _reader.CurrentTime = TimeSpan.FromSeconds(target);
            }
        }

        if (waveOutToStop is not null)
        {
            try { waveOutToStop.Stop(); } catch { /* ignore */ }
        }

        if (fireEnded)
        {
            TrackEnded?.Invoke();
        }
    }

    public void Unload()
    {
        WaveOutEvent? oldOut;
        AudioFileReader? oldReader;

        lock (_lock)
        {
            _generation++;
            oldOut = _waveOut;
            oldReader = _reader;
            _waveOut = null;
            _equalizer = null;
            _reader = null;
            _loadedPath = null;
            _pausedAtUtc = null;
            _hasStartedPlayback = false;
            _outputNeedsReinit = false;
        }

        if (oldOut is not null)
        {
            try { oldOut.Stop(); } catch { /* ignore */ }
            oldOut.Dispose();
        }
        oldReader?.Dispose();
    }

    public void ApplyEq(EqSettings settings)
    {
        ArgumentNullException.ThrowIfNull(settings);
        lock (_lock)
        {
            _eqSettings = settings.Clone();
            _equalizer?.Update(_eqSettings);
        }
    }

    private void OnPowerModeChanged(object? sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode is PowerModes.Suspend or PowerModes.Resume)
        {
            lock (_lock)
            {
                _outputNeedsReinit = true;
            }
        }
    }

    private void HandlePlaybackStopped(int token, StoppedEventArgs e)
    {
        bool shouldFireEnded = false;
        string? playbackErrorMessage = null;
        lock (_lock)
        {
            if (!_disposed && token == _generation && _reader is not null)
            {
                long toleranceBytes = Math.Max(4096L, _reader.WaveFormat.AverageBytesPerSecond / 2);
                bool reachedEnd = e.Exception is null &&
                                  (_reader.Length <= 0 ||
                                   _reader.Position >= Math.Max(0L, _reader.Length - toleranceBytes));
                if (reachedEnd)
                {
                    shouldFireEnded = true;
                }
                else
                {
                    _outputNeedsReinit = true;
                    playbackErrorMessage = e.Exception?.Message ?? "Audio output was interrupted.";
                }
            }
        }

        if (shouldFireEnded)
        {
            TrackEnded?.Invoke();
        }
        else if (playbackErrorMessage is not null)
        {
            PlaybackError?.Invoke(playbackErrorMessage);
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_powerEventsHooked)
        {
            _powerEventsHooked = false;
            try { SystemEvents.PowerModeChanged -= OnPowerModeChanged; } catch { /* ignore */ }
        }
        Unload();
    }
}
