using TagLib;

namespace MusicoWindows.Core;

public sealed record TrackMetadata(
    string? Title = null,
    string? Artist = null,
    string? Album = null,
    string? AlbumArtist = null,
    int? TrackNumber = null,
    int? DiscNumber = null,
    double DurationSeconds = 0,
    byte[]? ArtworkBytes = null,
    string? Lyrics = null,
    string? Genre = null);

public sealed record AudioFileDetails(
    int? BitDepth = null,
    int? SampleRateHz = null,
    int? BitRateKbps = null,
    int? Channels = null,
    double DurationSeconds = 0,
    long? FileSize = null);

public interface IMetadataReader
{
    Task<TrackMetadata> ReadAsync(string filePath, CancellationToken ct = default);
}

public static class ImageFormatHelper
{
    public const int MaxSidecarImageBytes = 8 * 1024 * 1024;
    private static readonly string[] SiblingCoverExtensions = [".jpg", ".jpeg", ".png", ".webp"];

    public static string DetectMimeType(byte[]? bytes)
    {
        if (bytes is null || bytes.Length == 0)
        {
            return "image/jpeg";
        }

        // PNG: 89 50 4E 47 0D 0A 1A 0A
        if (bytes.Length >= 8 &&
            bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 &&
            bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A)
        {
            return "image/png";
        }

        // JPEG: FF D8 FF
        if (bytes.Length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF)
        {
            return "image/jpeg";
        }

        // WebP: RIFF....WEBP
        if (bytes.Length >= 12 &&
            bytes[0] == (byte)'R' && bytes[1] == (byte)'I' && bytes[2] == (byte)'F' && bytes[3] == (byte)'F' &&
            bytes[8] == (byte)'W' && bytes[9] == (byte)'E' && bytes[10] == (byte)'B' && bytes[11] == (byte)'P')
        {
            return "image/webp";
        }

        // GIF: GIF87a / GIF89a
        if (bytes.Length >= 6 &&
            bytes[0] == (byte)'G' && bytes[1] == (byte)'I' && bytes[2] == (byte)'F' && bytes[3] == (byte)'8' &&
            (bytes[4] == (byte)'7' || bytes[4] == (byte)'9') && bytes[5] == (byte)'a')
        {
            return "image/gif";
        }

        // BMP: BM
        if (bytes.Length >= 2 && bytes[0] == (byte)'B' && bytes[1] == (byte)'M')
        {
            return "image/bmp";
        }

        return "image/jpeg";
    }

    public static string DetectSidecarExtension(byte[]? bytes) => DetectMimeType(bytes) switch
    {
        "image/png" => ".png",
        "image/webp" => ".webp",
        _ => ".jpg"
    };

    public static string? FindSiblingCoverPath(string? audioFilePath)
    {
        if (string.IsNullOrWhiteSpace(audioFilePath)) return null;
        string? dir = Path.GetDirectoryName(audioFilePath);
        string stem = Path.GetFileNameWithoutExtension(audioFilePath);
        if (string.IsNullOrWhiteSpace(stem)) return null;

        foreach (string ext in SiblingCoverExtensions)
        {
            string candidate = string.IsNullOrEmpty(dir)
                ? $"{stem}{ext}"
                : Path.Combine(dir, $"{stem}{ext}");
            try
            {
                var info = new FileInfo(candidate);
                if (info.Exists && info.Length > 0 && info.Length <= MaxSidecarImageBytes)
                {
                    return candidate;
                }
            }
            catch
            {
                // Ignore inaccessible candidate paths.
            }
        }

        return null;
    }

    public static byte[]? ReadSiblingCoverBytes(string? audioFilePath)
    {
        string? path = FindSiblingCoverPath(audioFilePath);
        if (path is null) return null;
        try
        {
            byte[] bytes = System.IO.File.ReadAllBytes(path);
            return bytes.Length > 0 ? bytes : null;
        }
        catch
        {
            return null;
        }
    }
}

public sealed class TagLibMetadataReader : IMetadataReader
{
    public Task<TrackMetadata> ReadAsync(string filePath, CancellationToken ct = default)
    {
        return Task.Run(() => ReadSync(filePath), ct);
    }

    private static TrackMetadata ReadSync(string filePath)
    {
        TrackMetadata? parsed = null;
        try
        {
            using var file = TagLib.File.Create(filePath);
            parsed = ExtractWithSiblingArtwork(file, filePath);
        }
        catch
        {
            parsed = null;
        }

        if (parsed is not null && HasUsefulMetadata(parsed))
        {
            return parsed;
        }

        // Fall back to magic-byte container MIME when TagLib.File.Create fails on a
        // mis-extended file or misses tags due to container/extension mismatch.
        string? detectedMime = AudioHeaderParser.SniffMimeTypeFromFile(filePath);
        if (!string.IsNullOrWhiteSpace(detectedMime))
        {
            try
            {
                using var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                var abstraction = new RangeStreamFileAbstraction(Path.GetFileName(filePath), fs);
                using var file = AudioHeaderParser.CreateTagLibFile(abstraction, detectedMime);
                if (file is not null)
                {
                    var sniffedParsed = ExtractWithSiblingArtwork(file, filePath);
                    if (HasUsefulMetadata(sniffedParsed) || parsed is null)
                    {
                        return sniffedParsed;
                    }
                }
            }
            catch
            {
                // Ignore fallback failure and return primary or sibling cover result below.
            }
        }

        return parsed ?? new TrackMetadata(
            ArtworkBytes: ImageFormatHelper.ReadSiblingCoverBytes(filePath));
    }

    private static TrackMetadata ExtractWithSiblingArtwork(TagLib.File file, string filePath)
    {
        var extracted = AudioHeaderParser.ExtractTrackMetadata(file);
        if (extracted.ArtworkBytes is null)
        {
            byte[]? sibling = ImageFormatHelper.ReadSiblingCoverBytes(filePath);
            if (sibling is not null)
            {
                return extracted with { ArtworkBytes = sibling };
            }
        }
        return extracted;
    }

    private static bool HasUsefulMetadata(TrackMetadata meta)
    {
        return meta.DurationSeconds > 0 ||
               !string.IsNullOrWhiteSpace(meta.Title) ||
               !string.IsNullOrWhiteSpace(meta.Artist) ||
               !string.IsNullOrWhiteSpace(meta.Album) ||
               !string.IsNullOrWhiteSpace(meta.AlbumArtist) ||
               !string.IsNullOrWhiteSpace(meta.Genre) ||
               !string.IsNullOrWhiteSpace(meta.Lyrics) ||
               meta.ArtworkBytes is { Length: > 0 };
    }

    public static AudioFileDetails ReadAudioDetails(string? filePath)
    {
        if (string.IsNullOrWhiteSpace(filePath) || !System.IO.File.Exists(filePath))
        {
            return new AudioFileDetails();
        }

        long? fileSize = null;
        try { fileSize = new FileInfo(filePath).Length; } catch { /* ignore */ }

        int? bitDepth = null;
        int? sampleRate = null;
        int? bitRate = null;
        int? channels = null;
        double duration = 0;

        try
        {
            using var file = TagLib.File.Create(filePath);
            ReadProperties(file.Properties, ref bitDepth, ref sampleRate, ref bitRate, ref channels, ref duration);
        }
        catch
        {
            // Fall through to magic-byte MIME fallback below.
        }

        if (duration <= 0 && sampleRate is null && bitRate is null)
        {
            string? detectedMime = AudioHeaderParser.SniffMimeTypeFromFile(filePath);
            if (!string.IsNullOrWhiteSpace(detectedMime))
            {
                try
                {
                    using var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                    var abstraction = new RangeStreamFileAbstraction(Path.GetFileName(filePath), fs);
                    using var file = AudioHeaderParser.CreateTagLibFile(abstraction, detectedMime);
                    if (file is not null)
                    {
                        ReadProperties(file.Properties, ref bitDepth, ref sampleRate, ref bitRate, ref channels, ref duration);
                    }
                }
                catch
                {
                    // Ignore unreadable headers; return whatever FileInfo gave us.
                }
            }
        }

#if WINDOWS
        if (bitDepth is null && string.Equals(Path.GetExtension(filePath), ".wav", StringComparison.OrdinalIgnoreCase))
        {
            try
            {
                using var wav = new NAudio.Wave.WaveFileReader(filePath);
                if (wav.WaveFormat.BitsPerSample > 0) bitDepth = wav.WaveFormat.BitsPerSample;
                sampleRate ??= wav.WaveFormat.SampleRate > 0 ? wav.WaveFormat.SampleRate : null;
                channels ??= wav.WaveFormat.Channels > 0 ? wav.WaveFormat.Channels : null;
                if (duration <= 0 && wav.TotalTime.TotalSeconds > 0) duration = wav.TotalTime.TotalSeconds;
            }
            catch
            {
                // Best effort only.
            }
        }
#endif

        return new AudioFileDetails(bitDepth, sampleRate, bitRate, channels, duration, fileSize);
    }

    private static void ReadProperties(
        TagLib.Properties? props,
        ref int? bitDepth,
        ref int? sampleRate,
        ref int? bitRate,
        ref int? channels,
        ref double duration)
    {
        if (props is null) return;
        if (props.BitsPerSample > 0) bitDepth = props.BitsPerSample;
        if (props.AudioSampleRate > 0) sampleRate = props.AudioSampleRate;
        if (props.AudioBitrate > 0) bitRate = props.AudioBitrate;
        if (props.AudioChannels > 0) channels = props.AudioChannels;
        double d = props.Duration.TotalSeconds;
        if (double.IsFinite(d) && d > 0) duration = d;
    }

    internal static bool IsPlaceholderArtist(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return true;
        string trimmed = value.Trim();
        return trimmed.Equals("Google Drive", StringComparison.OrdinalIgnoreCase) ||
               trimmed.Equals("Unknown Artist", StringComparison.OrdinalIgnoreCase);
    }

    internal static bool IsPlaceholderAlbum(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return true;
        return value.Trim().Equals("Unknown Album", StringComparison.OrdinalIgnoreCase);
    }

    internal static bool HasNonEmptyStrings(string[]? values) =>
        values is { Length: > 0 } && values.Any(v => !string.IsNullOrWhiteSpace(v));

    public static bool TryWriteTags(
        string filePath,
        string? title,
        string? artist,
        string? album,
        string? genre,
        byte[]? artworkBytes = null,
        string? albumArtist = null)
    {
        if (string.IsNullOrWhiteSpace(filePath) || !System.IO.File.Exists(filePath))
        {
            return false;
        }

        try
        {
            var attrs = System.IO.File.GetAttributes(filePath);
            if ((attrs & FileAttributes.ReadOnly) != 0)
            {
                return false;
            }

            using var file = TagLib.File.Create(filePath);
            if (file.Tag is null) return false;

            if (!string.IsNullOrWhiteSpace(title))
            {
                file.Tag.Title = title.Trim();
            }

            if (!string.IsNullOrWhiteSpace(artist))
            {
                if (!IsPlaceholderArtist(artist) || !HasNonEmptyStrings(file.Tag.Performers))
                {
                    file.Tag.Performers = [artist.Trim()];
                }
            }

            if (!string.IsNullOrWhiteSpace(album))
            {
                if (!IsPlaceholderAlbum(album) || string.IsNullOrWhiteSpace(file.Tag.Album))
                {
                    file.Tag.Album = album.Trim();
                }
            }

            if (!string.IsNullOrWhiteSpace(albumArtist))
            {
                if (!IsPlaceholderArtist(albumArtist) || !HasNonEmptyStrings(file.Tag.AlbumArtists))
                {
                    file.Tag.AlbumArtists = [albumArtist.Trim()];
                }
            }

            if (!string.IsNullOrWhiteSpace(genre))
            {
                file.Tag.Genres = [genre.Trim()];
            }

            if (artworkBytes is { Length: > 0 })
            {
                var picture = new TagLib.Picture(new TagLib.ByteVector(artworkBytes))
                {
                    Type = TagLib.PictureType.FrontCover,
                    MimeType = ImageFormatHelper.DetectMimeType(artworkBytes),
                    Description = "Cover"
                };
                file.Tag.Pictures = [picture];
            }

            file.Save();
            return true;
        }
        catch
        {
            return false;
        }
    }

    public static bool TryWriteArtistAlbumTags(
        string filePath,
        string? artist,
        string? album,
        string? albumArtist = null)
    {
        if (string.IsNullOrWhiteSpace(filePath) || !System.IO.File.Exists(filePath))
        {
            return false;
        }

        string? normalizedArtist = string.IsNullOrWhiteSpace(artist) ? null : artist.Trim();
        string? normalizedAlbum = string.IsNullOrWhiteSpace(album) ? null : album.Trim();
        string? normalizedAlbumArtist = string.IsNullOrWhiteSpace(albumArtist) ? null : albumArtist.Trim();
        if (normalizedArtist is null && normalizedAlbum is null && normalizedAlbumArtist is null)
        {
            return false;
        }

        try
        {
            var attrs = System.IO.File.GetAttributes(filePath);
            if ((attrs & FileAttributes.ReadOnly) != 0)
            {
                return false;
            }

            using var file = TagLib.File.Create(filePath);
            if (file.Tag is null) return false;

            if (normalizedArtist is not null)
            {
                file.Tag.Performers = [normalizedArtist];
            }
            if (normalizedAlbumArtist is not null)
            {
                file.Tag.AlbumArtists = [normalizedAlbumArtist];
            }
            if (normalizedAlbum is not null)
            {
                file.Tag.Album = normalizedAlbum;
            }

            file.Save();
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static string? Clean(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return null;
        string trimmed = value.Trim();
        return trimmed.Length == 0 ? null : trimmed;
    }
}
