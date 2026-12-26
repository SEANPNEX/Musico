using MusicoWindows.Core;
using MusicoWindows.Models;

namespace MusicoWindows.Stores;

/// <summary>
/// Handles track metadata overrides and off-lock TagLib file writes, committing resulting
/// overrides, track updates, and <see cref="LibraryIndex"/> rebuilds atomically under <c>_libraryMutationLock</c>.
/// </summary>
internal sealed class TrackMetadataEditor
{
    private readonly ArtworkCache _artwork;
    private readonly Func<string, Track?> _getTrack;
    private readonly Func<Track, string?> _getFilePath;
    private readonly Func<Dictionary<string, (TrackMetadataOverride Override, Func<Track, Track> ApplyToCurrent)>, List<Track>> _commitEdits;
    private readonly Action<Track> _raiseTrackUpdated;

    public TrackMetadataEditor(
        ArtworkCache artwork,
        Func<string, Track?> getTrack,
        Func<Track, string?> getFilePath,
        Func<Dictionary<string, (TrackMetadataOverride Override, Func<Track, Track> ApplyToCurrent)>, List<Track>> commitEdits,
        Action<Track> raiseTrackUpdated)
    {
        _artwork = artwork;
        _getTrack = getTrack;
        _getFilePath = getFilePath;
        _commitEdits = commitEdits;
        _raiseTrackUpdated = raiseTrackUpdated;
    }

    public static Track ApplyMetadataOverride(
        Track track,
        IReadOnlyDictionary<string, TrackMetadataOverride> metadataOverrides)
    {
        if (!metadataOverrides.TryGetValue(track.Id, out var ov)) return track;

        string title = !string.IsNullOrWhiteSpace(ov.Title) ? ov.Title! : track.Title;
        bool ignorePlaceholderArtist = !track.IsCloud &&
            TagLibMetadataReader.IsPlaceholderArtist(ov.Artist) &&
            !TagLibMetadataReader.IsPlaceholderArtist(track.Artist);
        string artist = !string.IsNullOrWhiteSpace(ov.Artist) && !ignorePlaceholderArtist
            ? ov.Artist!
            : track.Artist;
        bool ignorePlaceholderAlbum = !track.IsCloud &&
            TagLibMetadataReader.IsPlaceholderAlbum(ov.Album) &&
            !TagLibMetadataReader.IsPlaceholderAlbum(track.Album);
        string album = !string.IsNullOrWhiteSpace(ov.Album) && !ignorePlaceholderAlbum
            ? ov.Album!
            : track.Album;
        string albumArtist = string.Equals(track.AlbumArtist, track.Artist, StringComparison.Ordinal) ||
                             string.IsNullOrWhiteSpace(track.AlbumArtist) ||
                             TagLibMetadataReader.IsPlaceholderArtist(track.AlbumArtist)
            ? artist
            : track.AlbumArtist;
        string? genre = ov.HasGenreOverride ? ov.Genre : track.Genre;
        string? artKey = !string.IsNullOrWhiteSpace(ov.ArtworkKey) ? ov.ArtworkKey : track.ArtworkKey;
        var modifiedUtc = ov.EditedUtc is DateTimeOffset edited && edited > track.ModifiedUtc
            ? edited
            : track.ModifiedUtc;

        return track with
        {
            Title = title,
            Artist = artist,
            Album = album,
            AlbumArtist = albumArtist,
            Genre = genre,
            ArtworkKey = artKey,
            ModifiedUtc = modifiedUtc,
            MetadataOrigin = TrackMetadataOrigin.UserOverride
        };
    }

    public static void SanitizeMergedLocalMetadataOverride(
        string localTrackId,
        Dictionary<string, TrackMetadataOverride> metadataOverrides)
    {
        if (!metadataOverrides.TryGetValue(localTrackId, out var ov)) return;

        bool stripArtist = !string.IsNullOrWhiteSpace(ov.Artist) &&
                           TagLibMetadataReader.IsPlaceholderArtist(ov.Artist);
        bool stripAlbum = !string.IsNullOrWhiteSpace(ov.Album) &&
                          TagLibMetadataReader.IsPlaceholderAlbum(ov.Album);
        if (!stripArtist && !stripAlbum) return;

        var cleaned = ov with
        {
            Artist = stripArtist ? null : ov.Artist,
            Album = stripAlbum ? null : ov.Album
        };
        if (string.IsNullOrWhiteSpace(cleaned.Title) &&
            string.IsNullOrWhiteSpace(cleaned.Artist) &&
            string.IsNullOrWhiteSpace(cleaned.Album) &&
            !cleaned.HasGenreOverride &&
            string.IsNullOrWhiteSpace(cleaned.ArtworkKey))
        {
            metadataOverrides.Remove(localTrackId);
        }
        else
        {
            metadataOverrides[localTrackId] = cleaned;
        }
    }

    public async Task<int> BatchUpdateTrackMetadataAsync(
        IEnumerable<string> trackIds,
        string? artist,
        string? album,
        Func<string, TrackMetadataOverride?> getOverride,
        CancellationToken ct)
    {
        ArgumentNullException.ThrowIfNull(trackIds);

        string? normalizedArtist = string.IsNullOrWhiteSpace(artist) ? null : artist.Trim();
        string? normalizedAlbum = string.IsNullOrWhiteSpace(album) ? null : album.Trim();
        if (normalizedArtist is null && normalizedAlbum is null)
        {
            return 0;
        }

        var targetIds = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (string id in trackIds)
        {
            if (string.IsNullOrWhiteSpace(id) || !seen.Add(id)) continue;
            var track = _getTrack(id);
            if (track is null || track.IsEphemeral || Track.HasEphemeralIdPrefix(track.Id)) continue;
            targetIds.Add(id);
        }

        if (targetIds.Count == 0)
        {
            return 0;
        }

        var pendingCommits = new Dictionary<string, (TrackMetadataOverride Override, Func<Track, Track> ApplyToCurrent)>(
            targetIds.Count, StringComparer.Ordinal);
        var nowUtc = DateTimeOffset.UtcNow;

        foreach (string trackId in targetIds)
        {
            ct.ThrowIfCancellationRequested();
            var track = _getTrack(trackId);
            if (track is null || track.IsEphemeral || Track.HasEphemeralIdPrefix(track.Id)) continue;

            string finalArtist = normalizedArtist ?? track.Artist;
            string finalAlbum = normalizedAlbum ?? track.Album;

            string finalAlbumArtist = track.AlbumArtist;
            if (normalizedArtist is not null)
            {
                bool shouldAlignAlbumArtist =
                    !string.Equals(finalArtist, track.Artist, StringComparison.Ordinal) ||
                    string.Equals(track.AlbumArtist, track.Artist, StringComparison.Ordinal) ||
                    TagLibMetadataReader.IsPlaceholderArtist(track.AlbumArtist);
                if (shouldAlignAlbumArtist)
                {
                    finalAlbumArtist = finalArtist;
                }
            }

            long fileSize = track.FileSize;
            var modifiedUtc = nowUtc;
            string? filePath = !track.IsCloud ? _getFilePath(track) : null;

            if (!string.IsNullOrWhiteSpace(filePath) && File.Exists(filePath))
            {
                string? albumArtistForFile = normalizedArtist is not null ? finalAlbumArtist : null;
                await Task.Run(() =>
                {
                    if (TagLibMetadataReader.TryWriteArtistAlbumTags(filePath, normalizedArtist, normalizedAlbum, albumArtistForFile))
                    {
                        try
                        {
                            var fi = new FileInfo(filePath);
                            fileSize = fi.Length;
                            modifiedUtc = new DateTimeOffset(DateTime.SpecifyKind(fi.LastWriteTimeUtc, DateTimeKind.Utc));
                        }
                        catch
                        {
                            // Keep fallback timestamp/size if FileInfo fails.
                        }
                    }
                }, ct).ConfigureAwait(false);
            }

            var existingOv = getOverride(trackId);
            var nextOv = new TrackMetadataOverride(
                Title: existingOv?.Title,
                Artist: normalizedArtist ?? existingOv?.Artist,
                Album: normalizedAlbum ?? existingOv?.Album,
                Genre: existingOv?.Genre,
                HasGenreOverride: existingOv?.HasGenreOverride ?? false,
                ArtworkKey: existingOv?.ArtworkKey,
                EditedUtc: modifiedUtc);

            long capturedFileSize = fileSize;
            DateTimeOffset capturedModifiedUtc = modifiedUtc;
            pendingCommits[trackId] = (nextOv, current =>
            {
                string curArtist = normalizedArtist ?? current.Artist;
                string curAlbum = normalizedAlbum ?? current.Album;
                string curAlbumArtist = current.AlbumArtist;
                if (normalizedArtist is not null)
                {
                    bool align =
                        !string.Equals(curArtist, current.Artist, StringComparison.Ordinal) ||
                        string.Equals(current.AlbumArtist, current.Artist, StringComparison.Ordinal) ||
                        TagLibMetadataReader.IsPlaceholderArtist(current.AlbumArtist);
                    if (align)
                    {
                        curAlbumArtist = curArtist;
                    }
                }
                return current with
                {
                    Artist = curArtist,
                    Album = curAlbum,
                    AlbumArtist = curAlbumArtist,
                    FileSize = capturedFileSize,
                    ModifiedUtc = capturedModifiedUtc,
                    MetadataOrigin = TrackMetadataOrigin.UserOverride
                };
            });
        }

        if (pendingCommits.Count == 0)
        {
            return 0;
        }

        var committed = _commitEdits(pendingCommits);
        foreach (var updated in committed)
        {
            _raiseTrackUpdated(updated);
        }

        return committed.Count;
    }

    public async Task<Track?> UpdateTrackMetadataAsync(
        string trackId,
        string title,
        string artist,
        string album,
        string? genre,
        byte[]? newArtworkBytes = null,
        CancellationToken ct = default)
    {
        var track = _getTrack(trackId);
        if (track is null || track.IsEphemeral || Track.HasEphemeralIdPrefix(track.Id)) return null;

        string finalTitle = string.IsNullOrWhiteSpace(title) ? track.Title : title.Trim();
        string finalArtist = string.IsNullOrWhiteSpace(artist) ? "Unknown Artist" : artist.Trim();
        string finalAlbum = string.IsNullOrWhiteSpace(album) ? "Unknown Album" : album.Trim();
        string? finalGenre = string.IsNullOrWhiteSpace(genre) ? null : genre.Trim();

        string? finalArtKey = track.ArtworkKey;
        byte[]? artBytesForFile = null;
        if (newArtworkBytes is { Length: > 0 })
        {
            string? storedKey = await Task.Run(() => _artwork.Store(newArtworkBytes), ct).ConfigureAwait(false);
            if (!string.IsNullOrEmpty(storedKey))
            {
                finalArtKey = storedKey;
                string? artPath = _artwork.GetImagePath(storedKey);
                if (!string.IsNullOrEmpty(artPath) && File.Exists(artPath))
                {
                    try { artBytesForFile = File.ReadAllBytes(artPath); } catch { /* ignore */ }
                }
                artBytesForFile ??= newArtworkBytes;
            }
        }

        long fileSize = track.FileSize;
        var modifiedUtc = DateTimeOffset.UtcNow;
        string? filePath = !track.IsCloud ? _getFilePath(track) : null;

        if (!string.IsNullOrWhiteSpace(filePath) && File.Exists(filePath))
        {
            await Task.Run(() =>
            {
                if (TagLibMetadataReader.TryWriteTags(filePath, finalTitle, finalArtist, finalAlbum, finalGenre, artBytesForFile))
                {
                    try
                    {
                        var fi = new FileInfo(filePath);
                        fileSize = fi.Length;
                        modifiedUtc = new DateTimeOffset(DateTime.SpecifyKind(fi.LastWriteTimeUtc, DateTimeKind.Utc));
                    }
                    catch
                    {
                        // Keep fallback timestamp/size if FileInfo fails.
                    }
                }
            }, ct).ConfigureAwait(false);
        }

        var nextOv = new TrackMetadataOverride(
            Title: finalTitle,
            Artist: finalArtist,
            Album: finalAlbum,
            Genre: finalGenre,
            HasGenreOverride: true,
            ArtworkKey: finalArtKey,
            EditedUtc: modifiedUtc);

        long capturedFileSize = fileSize;
        DateTimeOffset capturedModifiedUtc = modifiedUtc;
        var pendingCommits = new Dictionary<string, (TrackMetadataOverride Override, Func<Track, Track> ApplyToCurrent)>(StringComparer.Ordinal)
        {
            [trackId] = (nextOv, current =>
            {
                string albumArtist = string.Equals(current.AlbumArtist, current.Artist, StringComparison.Ordinal) ||
                                     string.IsNullOrWhiteSpace(current.AlbumArtist)
                    ? finalArtist
                    : current.AlbumArtist;
                return current with
                {
                    Title = finalTitle,
                    Artist = finalArtist,
                    Album = finalAlbum,
                    AlbumArtist = albumArtist,
                    Genre = finalGenre,
                    ArtworkKey = finalArtKey,
                    FileSize = capturedFileSize,
                    ModifiedUtc = capturedModifiedUtc,
                    MetadataOrigin = TrackMetadataOrigin.UserOverride
                };
            })
        };

        var committed = _commitEdits(pendingCommits);
        if (committed.Count == 0)
        {
            return null;
        }

        var updated = committed[0];
        _raiseTrackUpdated(updated);
        return updated;
    }
}
