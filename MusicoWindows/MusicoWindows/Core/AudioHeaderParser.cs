using System.Buffers;
using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using TagLib;

namespace MusicoWindows.Core;

public sealed record AudioContainerInfo(string Extension, string MimeType);

public sealed record RemoteAudioProbeResult(
    TrackMetadata Metadata,
    string? DetectedExtension,
    string? DetectedMimeType,
    long? TotalBytes);

/// <summary>
/// Magic-byte audio container sniffer and partial HTTP range stream parser using TagLibSharp.
/// </summary>
public static class AudioHeaderParser
{
    public const int SniffBufferBytes = 256;

    public static AudioContainerInfo? Sniff(ReadOnlySpan<byte> header)
    {
        if (header.Length < 4) return null;

        // FLAC: "fLaC"
        if (header[0] == (byte)'f' && header[1] == (byte)'L' && header[2] == (byte)'a' && header[3] == (byte)'C')
        {
            return new AudioContainerInfo(".flac", "audio/flac");
        }

        // ID3v2 header: "ID3" (check if wrapping FLAC, otherwise MP3)
        if (header.Length >= 10 && header[0] == (byte)'I' && header[1] == (byte)'D' && header[2] == (byte)'3')
        {
            int tagSize = ((header[6] & 0x7F) << 21) |
                          ((header[7] & 0x7F) << 14) |
                          ((header[8] & 0x7F) << 7) |
                          (header[9] & 0x7F);
            int payloadOffset = 10 + tagSize;
            if (payloadOffset >= 10 &&
                payloadOffset + 4 <= header.Length &&
                header[payloadOffset] == (byte)'f' &&
                header[payloadOffset + 1] == (byte)'L' &&
                header[payloadOffset + 2] == (byte)'a' &&
                header[payloadOffset + 3] == (byte)'C')
            {
                return new AudioContainerInfo(".flac", "audio/flac");
            }
            return new AudioContainerInfo(".mp3", "audio/mpeg");
        }

        // M4A / MP4 ISO BMFF: [size][ftyp]
        if (header.Length >= 12 &&
            header[4] == (byte)'f' && header[5] == (byte)'t' && header[6] == (byte)'y' && header[7] == (byte)'p')
        {
            return new AudioContainerInfo(".m4a", "audio/mp4");
        }

        // OGG / Opus: "OggS"
        if (header[0] == (byte)'O' && header[1] == (byte)'g' && header[2] == (byte)'g' && header[3] == (byte)'S')
        {
            if (ContainsAsciiSignature(header, "OpusHead"u8))
            {
                return new AudioContainerInfo(".opus", "audio/opus");
            }
            return new AudioContainerInfo(".ogg", "audio/ogg");
        }

        // WAV: "RIFF....WAVE"
        if (header.Length >= 12 &&
            header[0] == (byte)'R' && header[1] == (byte)'I' && header[2] == (byte)'F' && header[3] == (byte)'F' &&
            header[8] == (byte)'W' && header[9] == (byte)'A' && header[10] == (byte)'V' && header[11] == (byte)'E')
        {
            return new AudioContainerInfo(".wav", "audio/wav");
        }

        // AIFF / AIFC: "FORM....AIFF" or "FORM....AIFC"
        if (header.Length >= 12 &&
            header[0] == (byte)'F' && header[1] == (byte)'O' && header[2] == (byte)'R' && header[3] == (byte)'M' &&
            header[8] == (byte)'A' && header[9] == (byte)'I' && header[10] == (byte)'F' &&
            (header[11] == (byte)'F' || header[11] == (byte)'C'))
        {
            return new AudioContainerInfo(".aiff", "audio/aiff");
        }

        // CAF: "caff"
        if (header[0] == (byte)'c' && header[1] == (byte)'a' && header[2] == (byte)'f' && header[3] == (byte)'f')
        {
            return new AudioContainerInfo(".caf", "audio/x-caf");
        }

        // WebM / EBML: 0x1A 0x45 0xDF 0xA3
        if (header[0] == 0x1A && header[1] == 0x45 && header[2] == 0xDF && header[3] == 0xA3)
        {
            return new AudioContainerInfo(".webm", "video/webm");
        }

        // Raw MPEG audio frame sync (MP3 / MP2 / MP1): 11 sync bits, valid version != 01, valid layer != 00
        if (header[0] == 0xFF &&
            (header[1] & 0xE0) == 0xE0 &&
            (header[1] & 0x18) != 0x08 &&
            (header[1] & 0x06) != 0x00)
        {
            return new AudioContainerInfo(".mp3", "audio/mpeg");
        }

        // ADTS AAC frame sync: 12 sync bits, layer == 00
        if (header[0] == 0xFF && (header[1] & 0xF6) == 0xF0)
        {
            return new AudioContainerInfo(".aac", "audio/aac");
        }

        return null;
    }

    private static bool ContainsAsciiSignature(ReadOnlySpan<byte> buffer, ReadOnlySpan<byte> signature)
    {
        return buffer.IndexOf(signature) >= 0;
    }

    public static AudioContainerInfo? SniffFromStream(Stream stream)
    {
        ArgumentNullException.ThrowIfNull(stream);
        long originalPos = stream.CanSeek ? stream.Position : 0;
        try
        {
            if (stream.CanSeek)
            {
                stream.Position = 0;
            }
            byte[] buf = new byte[SniffBufferBytes];
            int totalRead = 0;
            while (totalRead < buf.Length)
            {
                int read = stream.Read(buf, totalRead, buf.Length - totalRead);
                if (read <= 0) break;
                totalRead += read;
            }
            return Sniff(buf.AsSpan(0, totalRead));
        }
        finally
        {
            if (stream.CanSeek)
            {
                stream.Position = originalPos;
            }
        }
    }

    public static AudioContainerInfo? SniffFromFile(string? filePath)
    {
        if (string.IsNullOrWhiteSpace(filePath) || !System.IO.File.Exists(filePath)) return null;
        try
        {
            using var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            return SniffFromStream(fs);
        }
        catch
        {
            return null;
        }
    }

    public static string? SniffExtensionFromFile(string? filePath) => SniffFromFile(filePath)?.Extension;

    public static string? SniffMimeTypeFromFile(string? filePath) => SniffFromFile(filePath)?.MimeType;

    public static TrackMetadata? ParseFromStream(Stream stream, string? mimeType = null, string nameHint = "remote")
    {
        ArgumentNullException.ThrowIfNull(stream);
        if (string.IsNullOrWhiteSpace(mimeType))
        {
            mimeType = SniffFromStream(stream)?.MimeType;
        }
        if (string.IsNullOrWhiteSpace(mimeType))
        {
            return null;
        }

        if (stream.CanSeek)
        {
            stream.Position = 0;
        }

        var abstraction = new RangeStreamFileAbstraction(nameHint, stream);
        using var file = CreateTagLibFile(abstraction, mimeType);
        if (file is null) return null;

        return ExtractTrackMetadata(file);
    }

    internal static TagLib.File? CreateTagLibFile(TagLib.File.IFileAbstraction abstraction, string mimeType)
    {
        try
        {
            return TagLib.File.Create(abstraction, mimeType, ReadStyle.Average);
        }
        catch
        {
            // Some TagLib builds map Opus inside Ogg via audio/ogg rather than audio/opus.
            if (string.Equals(mimeType, "audio/opus", StringComparison.OrdinalIgnoreCase))
            {
                try
                {
                    if (abstraction.ReadStream.CanSeek)
                    {
                        abstraction.ReadStream.Position = 0;
                    }
                    return TagLib.File.Create(abstraction, "audio/ogg", ReadStyle.Average);
                }
                catch
                {
                    return null;
                }
            }
            return null;
        }
    }

    internal static TrackMetadata ExtractTrackMetadata(TagLib.File file)
    {
        double duration = file.Properties?.Duration.TotalSeconds ?? 0;
        if (!double.IsFinite(duration) || duration <= 0) duration = 0;

        var tag = file.Tag;
        if (tag is null)
        {
            return new TrackMetadata(DurationSeconds: duration);
        }

        byte[]? artwork = null;
        if (tag.Pictures is { Length: > 0 } pictures)
        {
            var front = pictures.FirstOrDefault(p => p.Type == PictureType.FrontCover && p.Data?.Data is { Length: > 0 });
            var chosen = front ?? pictures.FirstOrDefault(p => p.Data?.Data is { Length: > 0 });
            if (chosen?.Data?.Data is { Length: > 0 } bytes)
            {
                artwork = bytes;
            }
        }

        return new TrackMetadata(
            Title: Clean(tag.Title),
            Artist: Clean(tag.FirstPerformer),
            Album: Clean(tag.Album),
            AlbumArtist: Clean(tag.FirstAlbumArtist),
            TrackNumber: tag.Track > 0 ? (int)tag.Track : null,
            DiscNumber: tag.Disc > 0 ? (int)tag.Disc : null,
            DurationSeconds: duration,
            ArtworkBytes: artwork,
            Lyrics: Clean(tag.Lyrics),
            Genre: Clean(tag.FirstGenre));
    }

    public static async Task<RemoteAudioProbeResult?> ParseFromHttpRangeAsync(
        HttpClient http,
        string url,
        IReadOnlyDictionary<string, string>? headers = null,
        long? knownFileSize = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(http);
        if (string.IsNullOrWhiteSpace(url)) return null;

        using var rangeStream = new HttpRangeStream(http, url, headers, knownFileSize, leaveOpen: true);
        await rangeStream.InitializeAsync(ct).ConfigureAwait(false);

        var container = SniffFromStream(rangeStream);
        if (container is null)
        {
            return null;
        }

        TrackMetadata? meta = await Task.Run(() => ParseFromStream(rangeStream, container.MimeType, "remote"), ct)
            .ConfigureAwait(false);
        if (meta is null)
        {
            return null;
        }

        long? totalLength = rangeStream.Length > 0 ? rangeStream.Length : knownFileSize;
        return new RemoteAudioProbeResult(meta, container.Extension, container.MimeType, totalLength);
    }

    private static string? Clean(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return null;
        string trimmed = value.Trim();
        return trimmed.Length == 0 ? null : trimmed;
    }
}

public sealed class RangeStreamFileAbstraction : TagLib.File.IFileAbstraction
{
    private readonly Stream _stream;

    public RangeStreamFileAbstraction(string name, Stream stream)
    {
        Name = string.IsNullOrWhiteSpace(name) ? "remote" : name;
        _stream = stream ?? throw new ArgumentNullException(nameof(stream));
    }

    public string Name { get; }
    public Stream ReadStream => _stream;
    public Stream WriteStream => throw new NotSupportedException("Range stream abstraction is read-only.");
    public void CloseStream(Stream stream) { }
}

/// <summary>
/// Seekable, read-only HTTP Range stream with a 256 KB initial window, on-demand chunk reads,
/// tail-seek support (for non-faststart MP4 moov atoms), and a strict 4 MB per-track read budget.
/// </summary>
public sealed class HttpRangeStream : Stream
{
    public const int DefaultInitialWindowBytes = 256 * 1024;
    public const int DefaultRangeChunkBytes = 256 * 1024;
    public const int DefaultMaxBudgetBytes = 4 * 1024 * 1024;
    private const int TailPrefetchBytes = 64 * 1024;

    private readonly record struct CachedBlock(long Start, byte[] Data)
    {
        public long EndExclusive => Start + Data.Length;
    }

    private readonly HttpClient _http;
    private readonly string _url;
    private readonly IReadOnlyDictionary<string, string>? _headers;
    private readonly int _initialWindowBytes;
    private readonly int _rangeChunkBytes;
    private readonly long _maxBudgetBytes;
    private readonly bool _leaveOpen;
    private readonly List<CachedBlock> _blocks = new();
    private readonly object _lock = new();

    private long _position;
    private long? _totalLength;
    private long _bytesFetched;
    private bool _supportsRanges = true;
    private bool _initialized;

    public HttpRangeStream(
        HttpClient http,
        string url,
        IReadOnlyDictionary<string, string>? headers = null,
        long? knownTotalLength = null,
        int initialWindowBytes = DefaultInitialWindowBytes,
        int rangeChunkBytes = DefaultRangeChunkBytes,
        long maxBudgetBytes = DefaultMaxBudgetBytes,
        bool leaveOpen = true)
    {
        _http = http ?? throw new ArgumentNullException(nameof(http));
        _url = string.IsNullOrWhiteSpace(url) ? throw new ArgumentException("URL is required.", nameof(url)) : url;
        _headers = headers;
        _totalLength = knownTotalLength is > 0 ? knownTotalLength : null;
        _initialWindowBytes = Math.Max(initialWindowBytes, 1024);
        _rangeChunkBytes = Math.Max(rangeChunkBytes, 1024);
        _maxBudgetBytes = Math.Max(maxBudgetBytes, _initialWindowBytes);
        _leaveOpen = leaveOpen;
    }

    public long BytesFetched
    {
        get { lock (_lock) { return _bytesFetched; } }
    }

    public long MaxBudgetBytes => _maxBudgetBytes;
    public string? DetectedContentType { get; private set; }

    public override bool CanRead => true;
    public override bool CanSeek => true;
    public override bool CanWrite => false;

    public override long Length
    {
        get
        {
            lock (_lock)
            {
                if (_totalLength is long len) return len;
                return _blocks.Count > 0 ? _blocks[^1].EndExclusive : 0;
            }
        }
    }

    public override long Position
    {
        get { lock (_lock) { return _position; } }
        set
        {
            if (value < 0) throw new ArgumentOutOfRangeException(nameof(value));
            lock (_lock) { _position = value; }
        }
    }

    public async Task InitializeAsync(CancellationToken ct = default)
    {
        if (_initialized) return;

        long reqEnd = _totalLength is long known && known > 0
            ? Math.Min(_initialWindowBytes - 1, known - 1)
            : _initialWindowBytes - 1;

        using var req = BuildRangeRequest(0, reqEnd);
        using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        if (resp.StatusCode is not (HttpStatusCode.PartialContent or HttpStatusCode.OK))
        {
            throw new HttpRequestException(
                $"Initial HTTP range probe failed with status {(int)resp.StatusCode} ({resp.StatusCode}).",
                null,
                resp.StatusCode);
        }

        string? mediaType = resp.Content.Headers.ContentType?.MediaType;
        if (!string.IsNullOrWhiteSpace(mediaType) &&
            (mediaType.Equals("text/html", StringComparison.OrdinalIgnoreCase) ||
             mediaType.Equals("application/xhtml+xml", StringComparison.OrdinalIgnoreCase)))
        {
            throw new InvalidOperationException("Remote stream returned HTML instead of audio.");
        }
        DetectedContentType = mediaType;

        if (resp.StatusCode == HttpStatusCode.PartialContent)
        {
            _supportsRanges = true;
            long? parsedTotal = ParseContentRangeTotalLength(resp);
            if (parsedTotal is > 0)
            {
                _totalLength = parsedTotal;
            }
            byte[] data = await ReadBoundedAsync(resp.Content, _maxBudgetBytes, ct).ConfigureAwait(false);
            lock (_lock)
            {
                _bytesFetched += data.Length;
                AddBlockLocked(0, data);
                if (_totalLength is null && data.Length < _initialWindowBytes)
                {
                    _totalLength = data.Length;
                }
                _initialized = true;
            }
            return;
        }

        // Server returned 200 OK instead of 206 Partial Content.
        _supportsRanges = false;
        long? contentLen = resp.Content.Headers.ContentLength;
        int cap = contentLen is > 0 && contentLen <= _maxBudgetBytes
            ? (int)contentLen.Value
            : (int)Math.Min(_maxBudgetBytes, _initialWindowBytes);
        byte[] fullOrWindow = await ReadBoundedAsync(resp.Content, cap, ct).ConfigureAwait(false);
        lock (_lock)
        {
            _bytesFetched += fullOrWindow.Length;
            AddBlockLocked(0, fullOrWindow);
            if (contentLen is > 0)
            {
                _totalLength = contentLen;
            }
            else if (fullOrWindow.Length < cap)
            {
                _totalLength = fullOrWindow.Length;
            }
            _initialized = true;
        }
    }

    public override int Read(byte[] buffer, int offset, int count)
    {
        ValidateBufferArguments(buffer, offset, count);
        if (count == 0) return 0;

        if (!_initialized)
        {
            InitializeAsync(CancellationToken.None).GetAwaiter().GetResult();
        }

        int totalCopied = 0;
        while (totalCopied < count)
        {
            long pos;
            long len;
            int copiedFromCache;

            lock (_lock)
            {
                pos = _position;
                len = Length;
                if (pos >= len)
                {
                    break;
                }

                copiedFromCache = CopyFromCacheLocked(pos, buffer, offset + totalCopied, count - totalCopied);
                if (copiedFromCache > 0)
                {
                    _position += copiedFromCache;
                    totalCopied += copiedFromCache;
                    continue;
                }
            }

            // Not in cache at `pos`; fetch on-demand range.
            FetchRangeForPosition(pos, CancellationToken.None).GetAwaiter().GetResult();

            lock (_lock)
            {
                int afterFetch = CopyFromCacheLocked(_position, buffer, offset + totalCopied, count - totalCopied);
                if (afterFetch <= 0)
                {
                    break;
                }
                _position += afterFetch;
                totalCopied += afterFetch;
            }
        }

        return totalCopied;
    }

    public override long Seek(long offset, SeekOrigin origin)
    {
        long target = origin switch
        {
            SeekOrigin.Begin => offset,
            SeekOrigin.Current => Position + offset,
            SeekOrigin.End => Length + offset,
            _ => throw new ArgumentOutOfRangeException(nameof(origin))
        };

        if (target < 0)
        {
            throw new IOException("Attempted to seek before the beginning of the stream.");
        }

        Position = target;
        return target;
    }

    private async Task FetchRangeForPosition(long position, CancellationToken ct)
    {
        long fetchStart;
        long fetchEnd;
        long remainingBudget;

        lock (_lock)
        {
            if (!_supportsRanges)
            {
                throw new IOException("Server does not support HTTP Range requests for uncached seek position.");
            }

            long totalLen = Length;
            if (position >= totalLen) return;

            remainingBudget = _maxBudgetBytes - _bytesFetched;
            if (remainingBudget <= 0)
            {
                throw new IOException($"HTTP range read budget ({_maxBudgetBytes} bytes) exceeded.");
            }

            long? nextCachedStart = FindNextBlockStartLocked(position);
            long maxEnd = nextCachedStart is long nextStart
                ? Math.Min(totalLen - 1, nextStart - 1)
                : totalLen - 1;

            if (totalLen - position <= TailPrefetchBytes && position > 0)
            {
                long tailStart = Math.Max(0, totalLen - TailPrefetchBytes);
                long? prevCachedEnd = FindPreviousBlockEndLocked(position);
                if (prevCachedEnd is long prevEnd)
                {
                    tailStart = Math.Max(tailStart, prevEnd);
                }
                long candidateEnd = Math.Min(maxEnd, totalLen - 1);
                if (tailStart <= position && (candidateEnd - tailStart + 1) <= remainingBudget)
                {
                    fetchStart = tailStart;
                    fetchEnd = candidateEnd;
                }
                else
                {
                    fetchStart = position;
                    fetchEnd = Math.Min(maxEnd, position + Math.Min(_rangeChunkBytes, remainingBudget) - 1);
                }
            }
            else
            {
                fetchStart = position;
                fetchEnd = Math.Min(maxEnd, position + Math.Min(_rangeChunkBytes, remainingBudget) - 1);
            }
        }

        if (fetchEnd < fetchStart) return;

        using var req = BuildRangeRequest(fetchStart, fetchEnd);
        using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        if (resp.StatusCode != HttpStatusCode.PartialContent)
        {
            throw new IOException($"Expected HTTP 206 Partial Content for range [{fetchStart}-{fetchEnd}], got {(int)resp.StatusCode}.");
        }

        long maxRead = Math.Min(remainingBudget, fetchEnd - fetchStart + 1);
        byte[] data = await ReadBoundedAsync(resp.Content, maxRead, ct).ConfigureAwait(false);
        if (data.Length == 0)
        {
            throw new IOException($"Empty range response for [{fetchStart}-{fetchEnd}].");
        }

        lock (_lock)
        {
            _bytesFetched += data.Length;
            AddBlockLocked(fetchStart, data);
            if (ParseContentRangeTotalLength(resp) is long parsed && parsed > 0)
            {
                _totalLength ??= parsed;
            }
        }
    }

    private HttpRequestMessage BuildRangeRequest(long start, long end)
    {
        var req = new HttpRequestMessage(HttpMethod.Get, _url);
        if (_headers is not null)
        {
            foreach (var kvp in _headers)
            {
                if (string.Equals(kvp.Key, "Range", StringComparison.OrdinalIgnoreCase)) continue;
                req.Headers.TryAddWithoutValidation(kvp.Key, kvp.Value);
            }
        }
        req.Headers.Range = new RangeHeaderValue(start, end);
        return req;
    }

    private int CopyFromCacheLocked(long pos, byte[] dst, int dstOffset, int maxCount)
    {
        foreach (var block in _blocks)
        {
            if (pos >= block.Start && pos < block.EndExclusive)
            {
                int blockOffset = (int)(pos - block.Start);
                int available = block.Data.Length - blockOffset;
                int toCopy = Math.Min(available, maxCount);
                Buffer.BlockCopy(block.Data, blockOffset, dst, dstOffset, toCopy);
                return toCopy;
            }
        }
        return 0;
    }

    private long? FindNextBlockStartLocked(long pos)
    {
        foreach (var block in _blocks)
        {
            if (block.Start > pos) return block.Start;
        }
        return null;
    }

    private long? FindPreviousBlockEndLocked(long pos)
    {
        long? prevEnd = null;
        foreach (var block in _blocks)
        {
            if (block.EndExclusive <= pos) prevEnd = block.EndExclusive;
            else break;
        }
        return prevEnd;
    }

    private void AddBlockLocked(long start, byte[] data)
    {
        if (data.Length == 0) return;
        _blocks.Add(new CachedBlock(start, data));
        _blocks.Sort((a, b) => a.Start.CompareTo(b.Start));
    }

    internal static long? ParseContentRangeTotalLength(HttpResponseMessage resp)
    {
        if (resp.Content.Headers.ContentRange?.Length is long len && len > 0)
        {
            return len;
        }
        if (resp.Content.Headers.TryGetValues("Content-Range", out var values))
        {
            foreach (string raw in values)
            {
                int slash = raw.LastIndexOf('/');
                if (slash >= 0 && slash + 1 < raw.Length &&
                    long.TryParse(raw[(slash + 1)..].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out long parsed) &&
                    parsed > 0)
                {
                    return parsed;
                }
            }
        }
        return null;
    }

    private static async Task<byte[]> ReadBoundedAsync(HttpContent content, long maxBytes, CancellationToken ct)
    {
        await using var stream = await content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        using var ms = new MemoryStream();
        byte[] buffer = ArrayPool<byte>.Shared.Rent(16384);
        long remaining = maxBytes;
        try
        {
            while (remaining > 0)
            {
                int toRead = (int)Math.Min(buffer.Length, remaining);
                int read = await stream.ReadAsync(buffer.AsMemory(0, toRead), ct).ConfigureAwait(false);
                if (read <= 0) break;
                ms.Write(buffer, 0, read);
                remaining -= read;
            }
            return ms.ToArray();
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(buffer);
        }
    }

    public override void Flush() { }
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    protected override void Dispose(bool disposing)
    {
        if (disposing && !_leaveOpen)
        {
            _http.Dispose();
        }
        base.Dispose(disposing);
    }
}
