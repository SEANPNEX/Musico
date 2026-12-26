using System.Globalization;
using MusicoWindows.Core;
using MusicoWindows.Models;

namespace MusicoWindows.Stores;

public readonly record struct FolderKey(Guid RootId, string Path);

/// <summary>
/// Immutable, lock-free snapshot of library roots and their resolved local paths.
/// Swapped atomically via a volatile reference inside <see cref="LibraryStore"/> under <c>_libraryMutationLock</c>.
/// </summary>
internal sealed class RootSnapshot
{
    public static readonly RootSnapshot Empty = new(Array.Empty<LibraryRoot>(), new Dictionary<Guid, string>());

    public RootSnapshot(IReadOnlyList<LibraryRoot> roots, IReadOnlyDictionary<Guid, string> rootPaths)
    {
        Roots = roots;
        var byId = new Dictionary<Guid, LibraryRoot>(roots.Count);
        foreach (var root in roots)
        {
            byId[root.Id] = root;
        }
        RootsById = byId;
        RootPaths = new Dictionary<Guid, string>(rootPaths);
    }

    public IReadOnlyList<LibraryRoot> Roots { get; }
    public IReadOnlyDictionary<Guid, LibraryRoot> RootsById { get; }
    public IReadOnlyDictionary<Guid, string> RootPaths { get; }

    public bool ContainsRoot(Guid rootId) => RootsById.ContainsKey(rootId);
    public LibraryRoot? GetRoot(Guid rootId) => RootsById.TryGetValue(rootId, out var r) ? r : null;
    public string? GetRootPath(Guid rootId) => RootPaths.TryGetValue(rootId, out string? p) ? p : null;
}

/// <summary>
/// Immutable, single-pass O(N) index over a library's tracks, albums, artists, and folder hierarchy.
/// Published via a volatile reference for tear-free, lock-free UI and query reads.
/// </summary>
public sealed class LibraryIndex
{
    public static readonly LibraryIndex Empty = Build(Array.Empty<Track>());

    private LibraryIndex(
        IReadOnlyList<Track> tracks,
        Dictionary<string, Track> byId,
        IReadOnlyList<AlbumInfo> albums,
        IReadOnlyList<string> artists,
        Dictionary<string, List<Track>> tracksByArtist,
        Dictionary<string, List<AlbumInfo>> albumsByArtist,
        Dictionary<FolderKey, IReadOnlyList<Track>> directTracksByFolder,
        Dictionary<FolderKey, IReadOnlyList<string>> directSubfoldersByFolder,
        Dictionary<FolderKey, int> recursiveTrackCountByFolder)
    {
        Tracks = tracks;
        ById = byId;
        Albums = albums;
        Artists = artists;
        TracksByArtist = tracksByArtist;
        AlbumsByArtist = albumsByArtist;
        DirectTracksByFolder = directTracksByFolder;
        DirectSubfoldersByFolder = directSubfoldersByFolder;
        RecursiveTrackCountByFolder = recursiveTrackCountByFolder;
    }

    public IReadOnlyList<Track> Tracks { get; }
    public IReadOnlyDictionary<string, Track> ById { get; }
    public IReadOnlyList<AlbumInfo> Albums { get; }
    public IReadOnlyList<string> Artists { get; }
    public IReadOnlyDictionary<string, List<Track>> TracksByArtist { get; }
    public IReadOnlyDictionary<string, List<AlbumInfo>> AlbumsByArtist { get; }
    public IReadOnlyDictionary<FolderKey, IReadOnlyList<Track>> DirectTracksByFolder { get; }
    public IReadOnlyDictionary<FolderKey, IReadOnlyList<string>> DirectSubfoldersByFolder { get; }
    public IReadOnlyDictionary<FolderKey, int> RecursiveTrackCountByFolder { get; }

    public static LibraryIndex Build(IReadOnlyList<Track> tracks)
    {
        var trackList = tracks is List<Track> existingList
            ? existingList.ToArray()
            : tracks.ToArray();

        int count = trackList.Length;
        var byId = new Dictionary<string, Track>(count, StringComparer.Ordinal);
        var albumGroups = new Dictionary<string, List<Track>>(StringComparer.Ordinal);
        var tracksByArtist = new Dictionary<string, List<Track>>(StringComparer.Ordinal);
        var directTracksMutable = new Dictionary<FolderKey, List<Track>>();
        var directSubfoldersSets = new Dictionary<FolderKey, HashSet<string>>();
        var recursiveCounts = new Dictionary<FolderKey, int>();

        for (int i = 0; i < count; i++)
        {
            var track = trackList[i];
            byId.TryAdd(track.Id, track);

            string albumKey = $"{track.AlbumArtist}\u001F{track.Album}";
            if (!albumGroups.TryGetValue(albumKey, out var albumTrackList))
            {
                albumTrackList = new List<Track>();
                albumGroups[albumKey] = albumTrackList;
            }
            albumTrackList.Add(track);

            if (!tracksByArtist.TryGetValue(track.Artist, out var artistTrackList))
            {
                artistTrackList = new List<Track>();
                tracksByArtist[track.Artist] = artistTrackList;
            }
            artistTrackList.Add(track);

            // Folder tree indexing (single O(depth) walk per track)
            string folder = track.FolderPath;
            if (folder.Length > 0 && (folder.IndexOf('\\') >= 0 || folder[0] == '/' || folder[^1] == '/'))
            {
                folder = LibraryRoot.NormalizeFolderPath(folder);
            }

            var directKey = new FolderKey(track.RootId, folder);
            if (!directTracksMutable.TryGetValue(directKey, out var directList))
            {
                directList = new List<Track>();
                directTracksMutable[directKey] = directList;
            }
            directList.Add(track);

            string cur = folder;
            while (true)
            {
                var curKey = new FolderKey(track.RootId, cur);
                recursiveCounts.TryGetValue(curKey, out int prevCount);
                recursiveCounts[curKey] = prevCount + 1;

                if (cur.Length == 0)
                {
                    break;
                }

                int lastSlash = cur.LastIndexOf('/');
                string parent = lastSlash < 0 ? string.Empty : cur[..lastSlash];
                string childName = lastSlash < 0 ? cur : cur[(lastSlash + 1)..];

                var parentKey = new FolderKey(track.RootId, parent);
                if (!directSubfoldersSets.TryGetValue(parentKey, out var subSet))
                {
                    subSet = new HashSet<string>(StringComparer.Ordinal);
                    directSubfoldersSets[parentKey] = subSet;
                }
                subSet.Add(childName);

                cur = parent;
            }
        }

        // Pre-sort direct tracks by FileName
        var directTracksByFolder = new Dictionary<FolderKey, IReadOnlyList<Track>>(directTracksMutable.Count);
        foreach (var kvp in directTracksMutable)
        {
            var list = kvp.Value;
            if (list.Count > 1)
            {
                list.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.FileName, b.FileName));
            }
            directTracksByFolder[kvp.Key] = list;
        }

        // Pre-sort direct subfolders
        var directSubfoldersByFolder = new Dictionary<FolderKey, IReadOnlyList<string>>(directSubfoldersSets.Count);
        foreach (var kvp in directSubfoldersSets)
        {
            var list = kvp.Value.ToList();
            if (list.Count > 1)
            {
                list.Sort(StringComparer.CurrentCultureIgnoreCase);
            }
            directSubfoldersByFolder[kvp.Key] = list;
        }

        // Albums
        var albums = new List<AlbumInfo>(albumGroups.Count);
        foreach (var kvp in albumGroups)
        {
            var sorted = kvp.Value;
            sorted.Sort((a, b) =>
            {
                int disc = (a.DiscNumber ?? 1).CompareTo(b.DiscNumber ?? 1);
                if (disc != 0) return disc;
                int num = (a.TrackNumber ?? int.MaxValue).CompareTo(b.TrackNumber ?? int.MaxValue);
                if (num != 0) return num;
                return StringComparer.CurrentCultureIgnoreCase.Compare(a.Title, b.Title);
            });

            string? art = null;
            var trackIds = new List<string>(sorted.Count);
            foreach (var t in sorted)
            {
                trackIds.Add(t.Id);
                art ??= t.ArtworkKey;
            }

            albums.Add(new AlbumInfo(
                Id: kvp.Key,
                Title: sorted[0].Album,
                Artist: sorted[0].AlbumArtist,
                TrackIds: trackIds,
                ArtworkKey: art));
        }

        albums.Sort((a, b) =>
        {
            int titleCmp = StringComparer.CurrentCultureIgnoreCase.Compare(a.Title, b.Title);
            return titleCmp != 0 ? titleCmp : StringComparer.Ordinal.Compare(a.Artist, b.Artist);
        });

        // Albums by artist
        var albumsByArtist = new Dictionary<string, List<AlbumInfo>>(StringComparer.Ordinal);
        var seenArtists = new HashSet<string>(StringComparer.Ordinal);
        foreach (var album in albums)
        {
            seenArtists.Clear();
            seenArtists.Add(album.Artist);
            foreach (string trackId in album.TrackIds)
            {
                if (byId.TryGetValue(trackId, out var t))
                {
                    seenArtists.Add(t.Artist);
                }
            }
            foreach (string artist in seenArtists)
            {
                if (!albumsByArtist.TryGetValue(artist, out var artistAlbums))
                {
                    artistAlbums = new List<AlbumInfo>();
                    albumsByArtist[artist] = artistAlbums;
                }
                artistAlbums.Add(album);
            }
        }

        var artists = tracksByArtist.Keys.ToList();
        artists.Sort(StringComparer.CurrentCultureIgnoreCase);

        return new LibraryIndex(
            trackList,
            byId,
            albums,
            artists,
            tracksByArtist,
            albumsByArtist,
            directTracksByFolder,
            directSubfoldersByFolder,
            recursiveCounts);
    }

    public Track? GetTrack(string id) =>
        !string.IsNullOrEmpty(id) && ById.TryGetValue(id, out var track) ? track : null;

    public IReadOnlyList<Track> GetTracksByArtist(string artist) =>
        TracksByArtist.TryGetValue(artist, out var list) ? list : Array.Empty<Track>();

    public IReadOnlyList<AlbumInfo> GetAlbumsByArtist(string artist) =>
        AlbumsByArtist.TryGetValue(artist, out var list) ? list : Array.Empty<AlbumInfo>();

    public (IReadOnlyList<string> Folders, IReadOnlyList<Track> Tracks) GetFolderContents(
        Guid rootId,
        string path,
        IReadOnlyDictionary<string, FolderViewPrefs>? folderPrefs = null,
        PlayHistoryStore? history = null,
        IReadOnlyCollection<string>? knownCloudSubfolders = null,
        LibraryRoot? root = null)
    {
        string normPath = LibraryRoot.NormalizeFolderPath(path);
        var key = new FolderKey(rootId, normPath);

        IReadOnlyList<string> folders = DirectSubfoldersByFolder.TryGetValue(key, out var indexedFolders)
            ? indexedFolders
            : Array.Empty<string>();

        if (knownCloudSubfolders is { Count: > 0 })
        {
            string prefix = string.IsNullOrEmpty(normPath) ? string.Empty : normPath + "/";
            HashSet<string>? mergedFolders = null;
            foreach (string subRel in knownCloudSubfolders)
            {
                if (root is not null && root.IsExcluded(subRel)) continue;
                if (!subRel.StartsWith(prefix, StringComparison.Ordinal)) continue;
                string rest = subRel[prefix.Length..];
                if (rest.Length == 0) continue;
                int slash = rest.IndexOf('/');
                string directFolder = slash >= 0 ? rest[..slash] : rest;
                if (directFolder.Length == 0) continue;

                if (mergedFolders is null)
                {
                    bool alreadyPresent = false;
                    for (int i = 0; i < folders.Count; i++)
                    {
                        if (string.Equals(folders[i], directFolder, StringComparison.Ordinal))
                        {
                            alreadyPresent = true;
                            break;
                        }
                    }
                    if (alreadyPresent) continue;
                    mergedFolders = new HashSet<string>(folders, StringComparer.Ordinal);
                }
                mergedFolders.Add(directFolder);
            }

            if (mergedFolders is not null)
            {
                var sorted = mergedFolders.ToList();
                sorted.Sort(StringComparer.CurrentCultureIgnoreCase);
                folders = sorted;
            }
        }

        IReadOnlyList<Track> direct = DirectTracksByFolder.TryGetValue(key, out var indexedDirect)
            ? indexedDirect
            : Array.Empty<Track>();

        if (direct.Count > 0 &&
            folderPrefs is { Count: > 0 } &&
            folderPrefs.TryGetValue(LibraryStore.MakeFolderOrderKey(rootId, normPath), out var prefs))
        {
            direct = prefs.SortMode == TrackSortMode.Custom
                ? TrackSorter.ApplyCustomOrder(direct, prefs.CustomTrackOrder)
                : TrackSorter.Sort(direct, prefs.SortMode, history);
        }

        return (folders, direct);
    }

    /// <summary>Returns recursive track counts for each direct subfolder under (rootId, path) in O(direct subfolders).</summary>
    public Dictionary<string, int> GetDirectSubfolderCounts(Guid rootId, string path)
    {
        string normPath = LibraryRoot.NormalizeFolderPath(path);
        var key = new FolderKey(rootId, normPath);
        if (!DirectSubfoldersByFolder.TryGetValue(key, out var subfolders) || subfolders.Count == 0)
        {
            return new Dictionary<string, int>(StringComparer.Ordinal);
        }

        var counts = new Dictionary<string, int>(subfolders.Count, StringComparer.Ordinal);
        foreach (string sub in subfolders)
        {
            string childPath = string.IsNullOrEmpty(normPath) ? sub : $"{normPath}/{sub}";
            if (RecursiveTrackCountByFolder.TryGetValue(new FolderKey(rootId, childPath), out int count))
            {
                counts[sub] = count;
            }
        }
        return counts;
    }

    /// <summary>
    /// Collects every track in the subtree rooted at <c>(rootId, path)</c> in O(subtree) time,
    /// respecting persisted folder sort/custom orders when present.
    /// </summary>
    public IReadOnlyList<Track> GetTracksUnder(
        Guid rootId,
        string path,
        IReadOnlyDictionary<string, FolderViewPrefs>? folderPrefs = null,
        PlayHistoryStore? history = null)
    {
        string normPath = LibraryRoot.NormalizeFolderPath(path);
        bool hasPrefsInTree = false;

        if (folderPrefs is { Count: > 0 })
        {
            string rootPrefix = $"{rootId:D}:";
            string selfKey = LibraryStore.MakeFolderOrderKey(rootId, normPath);
            string subKeyPrefix = string.IsNullOrEmpty(normPath)
                ? rootPrefix
                : $"{selfKey}/";

            if (folderPrefs.ContainsKey(selfKey))
            {
                hasPrefsInTree = true;
            }
            else
            {
                foreach (string key in folderPrefs.Keys)
                {
                    if (key.StartsWith(subKeyPrefix, StringComparison.Ordinal))
                    {
                        hasPrefsInTree = true;
                        break;
                    }
                }
            }
        }

        int estimatedCapacity = RecursiveTrackCountByFolder.TryGetValue(new FolderKey(rootId, normPath), out int est)
            ? est
            : 0;
        if (estimatedCapacity == 0)
        {
            return Array.Empty<Track>();
        }

        var result = new List<Track>(estimatedCapacity);
        if (!hasPrefsInTree)
        {
            CollectSubtreeRaw(rootId, normPath, result);
            result.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.RelativePath, b.RelativePath));
            return result;
        }

        CollectSubtreeOrdered(rootId, normPath, folderPrefs!, history, result);
        return result;
    }

    private void CollectSubtreeRaw(Guid rootId, string normPath, List<Track> output)
    {
        var key = new FolderKey(rootId, normPath);
        if (DirectTracksByFolder.TryGetValue(key, out var direct))
        {
            output.AddRange(direct);
        }
        if (DirectSubfoldersByFolder.TryGetValue(key, out var subfolders))
        {
            foreach (string sub in subfolders)
            {
                string childPath = string.IsNullOrEmpty(normPath) ? sub : $"{normPath}/{sub}";
                CollectSubtreeRaw(rootId, childPath, output);
            }
        }
    }

    private void CollectSubtreeOrdered(
        Guid rootId,
        string normPath,
        IReadOnlyDictionary<string, FolderViewPrefs> folderPrefs,
        PlayHistoryStore? history,
        List<Track> output)
    {
        var (subfolders, directTracks) = GetFolderContents(rootId, normPath, folderPrefs, history);
        output.AddRange(directTracks);
        foreach (string sub in subfolders)
        {
            string childPath = string.IsNullOrEmpty(normPath) ? sub : $"{normPath}/{sub}";
            CollectSubtreeOrdered(rootId, childPath, folderPrefs, history, output);
        }
    }

    public IReadOnlyList<Track> Search(string query, SearchField field = SearchField.Keyword)
    {
        string needle = query.Trim();
        if (needle.Length == 0) return Array.Empty<Track>();

        var compare = CultureInfo.CurrentCulture.CompareInfo;
        const CompareOptions options = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace;
        var results = new List<Track>();

        for (int i = 0; i < Tracks.Count; i++)
        {
            var t = Tracks[i];
            bool matched = field switch
            {
                SearchField.Artist => compare.IndexOf(t.Artist, needle, options) >= 0,
                SearchField.Album => compare.IndexOf(t.Album, needle, options) >= 0,
                SearchField.Genre => t.Genre is not null && compare.IndexOf(t.Genre, needle, options) >= 0,
                _ => compare.IndexOf(t.Title, needle, options) >= 0 ||
                     compare.IndexOf(t.Artist, needle, options) >= 0 ||
                     compare.IndexOf(t.Album, needle, options) >= 0 ||
                     (t.Genre is not null && compare.IndexOf(t.Genre, needle, options) >= 0)
            };

            if (matched)
            {
                results.Add(t);
            }
        }

        return results;
    }
}
