using System.Text.RegularExpressions;

namespace MusicoWindows.Core;

public sealed record ParsedFilenameMetadata(
    string Title,
    string? Artist,
    int? TrackNumber);

/// <summary>
/// Extracts optional leading track number and "Artist - Title" pairs from audio filenames.
/// </summary>
public static class FilenameMetadataParser
{
    public static readonly HashSet<string> KnownAudioExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".mp3", ".m4a", ".mp4", ".aac", ".flac", ".wav", ".aif", ".aiff", ".wma", ".ogg", ".opus", ".webm", ".alac", ".caf"
    };

    private static readonly string[] ArtistTitleDelimiters =
    [
        " - ",
        " \u2013 ", // en dash
        " \u2014 ", // em dash
        " \uFF0D "  // fullwidth hyphen-minus
    ];

    // (01) Title
    private static readonly Regex ParenTrackRegex = new(
        @"^\((\d{1,3})\)\s*(?:[-–—－._]\s*)?(?=\S)",
        RegexOptions.Compiled);

    // 1-02 Title, 1-02 - Title, 01-02. Title
    private static readonly Regex DiscTrackRegex = new(
        @"^\d{1,2}-(\d{1,3})(?:\s*[-–—－._]\s*|\s+)(?=\S)",
        RegexOptions.Compiled);

    // 01 - Title, 01 – Title
    private static readonly Regex DashTrackRegex = new(
        @"^(\d{1,3})\s*[-–—－]\s+(?=\S)",
        RegexOptions.Compiled);

    // 01. Title, 01.Title (not followed by a digit so "3.14 Pi" stays intact)
    private static readonly Regex DotTrackRegex = new(
        @"^(\d{1,3})\.(?:\s+(?=\S)|(?=[^\d\s.]))",
        RegexOptions.Compiled);

    // 01_Title, 01_ Title
    private static readonly Regex UnderscoreTrackRegex = new(
        @"^(\d{1,3})_+\s*(?=\S)",
        RegexOptions.Compiled);

    public static string StripAudioExtension(string fileName)
    {
        if (string.IsNullOrWhiteSpace(fileName)) return string.Empty;
        string trimmed = Path.GetFileName(fileName.Trim());
        string ext = Path.GetExtension(trimmed);
        if (!string.IsNullOrEmpty(ext) && KnownAudioExtensions.Contains(ext))
        {
            string stem = Path.GetFileNameWithoutExtension(trimmed).Trim();
            if (stem.Length > 0)
            {
                return stem;
            }
        }
        return trimmed;
    }

    public static ParsedFilenameMetadata Parse(string? fileName)
    {
        if (string.IsNullOrWhiteSpace(fileName))
        {
            return new ParsedFilenameMetadata(string.Empty, null, null);
        }

        string working = StripAudioExtension(fileName).Trim();
        if (working.Length == 0)
        {
            return new ParsedFilenameMetadata(string.Empty, null, null);
        }

        int? trackNumber = null;
        if (TryExtractLeadingTrackNumber(working, out int parsedTrack, out string remainder))
        {
            trackNumber = parsedTrack;
            working = remainder;
        }

        int bestIdx = -1;
        int bestLen = 0;
        foreach (string delim in ArtistTitleDelimiters)
        {
            int idx = working.IndexOf(delim, StringComparison.Ordinal);
            if (idx > 0 && (bestIdx < 0 || idx < bestIdx))
            {
                bestIdx = idx;
                bestLen = delim.Length;
            }
        }

        if (bestIdx > 0)
        {
            string artist = working[..bestIdx].Trim();
            string title = working[(bestIdx + bestLen)..].Trim();
            if (artist.Length > 0 && title.Length > 0)
            {
                return new ParsedFilenameMetadata(title, artist, trackNumber);
            }
        }

        return new ParsedFilenameMetadata(working, null, trackNumber);
    }

    private static bool TryExtractLeadingTrackNumber(string input, out int trackNumber, out string remainder)
    {
        trackNumber = 0;
        remainder = input;

        Regex[] patterns =
        [
            ParenTrackRegex,
            DiscTrackRegex,
            DashTrackRegex,
            DotTrackRegex,
            UnderscoreTrackRegex
        ];

        foreach (Regex regex in patterns)
        {
            Match m = regex.Match(input);
            if (!m.Success) continue;

            if (int.TryParse(m.Groups[1].Value, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out int num) &&
                num is >= 1 and <= 999)
            {
                string rest = input[m.Length..].Trim();
                if (rest.Length > 0)
                {
                    trackNumber = num;
                    remainder = rest;
                    return true;
                }
            }
        }

        return false;
    }
}
