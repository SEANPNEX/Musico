import Foundation

struct ScannedFile: Hashable, Sendable {
    var relativePath: String
    var fileSize: Int64
    var modified: Date
    /// An iCloud file that is not downloaded: only a hidden `.name.ext.icloud` stub is on disk.
    var isPlaceholder = false
}

struct ScannedRoot: Sendable {
    var files: [ScannedFile]
    var manifests: [String: CloudFolderManifest]
}

enum FolderScanner {
    static let audioExtensions: Set<String> = ["mp3", "m4a", "mp4", "aac", "flac", "wav", "aif", "aiff", "caf", "alac"]

    private static func isAudio(_ name: String) -> Bool {
        audioExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// Recursively walks `root` once, collecting both audio files and `.musico-cloud.json` manifests.
    /// Returns nil when the folder cannot be listed at all (offline, unmounted), which is
    /// different from a folder that is readable and empty.
    static func scanRoot(root: URL) -> ScannedRoot? {
        guard (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil,
              let enumerator = FileManager.default.enumerator(atPath: root.path) else { return nil }
        var files: [ScannedFile] = []
        var manifests: [String: CloudFolderManifest] = [:]
        let decoder = JSONDecoder()

        while let path = enumerator.nextObject() as? String {
            let name = (path as NSString).lastPathComponent
            let attributes = enumerator.fileAttributes
            let isDirectory = attributes?[.type] as? FileAttributeType == .typeDirectory
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            let modified = attributes?[.modificationDate] as? Date ?? .distantPast

            // Check `.musico-cloud.json` before skipping dotfiles.
            if !isDirectory && name == CloudFolderManifest.fileName {
                let fileURL = root.appendingPathComponent(path, isDirectory: false)
                if let data = try? Data(contentsOf: fileURL),
                   let manifest = try? decoder.decode(CloudFolderManifest.self, from: data) {
                    let folderRel = LibraryRoot.normalizeFolderPath((path as NSString).deletingLastPathComponent)
                    manifests[folderRel] = manifest
                }
                continue
            }

            if name.hasPrefix(".") {
                if isDirectory {
                    enumerator.skipDescendants()
                } else if name.hasSuffix(".icloud") {
                    let realName = String(name.dropFirst().dropLast(".icloud".count))
                    guard isAudio(realName) else { continue }
                    let folder = (path as NSString).deletingLastPathComponent
                    let realPath = folder.isEmpty ? realName : folder + "/" + realName
                    files.append(ScannedFile(relativePath: realPath.precomposedStringWithCanonicalMapping,
                                             fileSize: size, modified: modified, isPlaceholder: true))
                }
                continue
            }

            guard !isDirectory, isAudio(name) else { continue }
            files.append(ScannedFile(relativePath: path.precomposedStringWithCanonicalMapping,
                                     fileSize: size, modified: modified))
        }

        files.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        return ScannedRoot(files: files, manifests: manifests)
    }

    /// Recursively lists audio files under `root`, as NFC-normalised paths relative to it.
    /// Returns nil when the folder cannot be listed at all (offline, unmounted), which is
    /// different from a folder that is readable and empty.
    static func scan(root: URL) -> [ScannedFile]? {
        scanRoot(root: root)?.files
    }

    /// Recursively discovers `.musico-cloud.json` manifests under `root`, keyed by normalized
    /// folder path (`""` for a manifest directly inside `root`).
    static func scanCloudManifests(root: URL) -> [String: CloudFolderManifest] {
        scanRoot(root: root)?.manifests ?? [:]
    }

    static func url(root: URL, relativePath: String) -> URL {
        root.appendingPathComponent(relativePath, isDirectory: false)
    }
}
