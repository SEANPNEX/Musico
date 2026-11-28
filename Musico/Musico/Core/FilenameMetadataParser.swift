import Foundation

struct ParsedFilenameMetadata: Equatable, Sendable {
    var title: String
    var artist: String?
    var trackNumber: Int?
}

/// Extracts optional leading track number, artist, and title from an audio filename.
enum FilenameMetadataParser {
    private static let knownExtensions: Set<String> = [
        "mp3", "m4a", "mp4", "aac", "flac", "wav", "aif", "aiff", "caf", "alac", "ogg", "opus", "webm", "wma"
    ]

    private static let artistTitleDelimiters = [" - ", " – ", " — ", " － "]

    private static let parenTrackRegex = try! NSRegularExpression(
        pattern: #"^\((\d{1,3})\)\s*(?:[-–—－._]\s*)?(.+)$"#,
        options: []
    )
    private static let discTrackRegex = try! NSRegularExpression(
        pattern: #"^\d{1,2}-(\d{2,3})(?:\s+[-–—－]\s*|\s+|\.\s+|_+)(.+)$"#,
        options: []
    )
    private static let leadingTrackRegex = try! NSRegularExpression(
        pattern: #"^(\d{1,3})(?:\s+[-–—－]\s+|\.\s+|_+)(.+)$"#,
        options: []
    )

    static func parse(_ rawFilename: String) -> ParsedFilenameMetadata {
        let trimmed = rawFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = stripKnownAudioExtension(trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stem.isEmpty else {
            return ParsedFilenameMetadata(title: trimmed, artist: nil, trackNumber: nil)
        }

        let (trackNumber, remainder) = extractLeadingTrackNumber(from: stem)
        let cleanRemainder = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        let working = cleanRemainder.isEmpty ? stem : cleanRemainder

        if let (artist, title) = splitFirstArtistTitle(working) {
            return ParsedFilenameMetadata(title: title, artist: artist, trackNumber: trackNumber)
        }
        return ParsedFilenameMetadata(title: working, artist: nil, trackNumber: trackNumber)
    }

    static func stripKnownAudioExtension(_ raw: String) -> String {
        guard let dot = raw.lastIndex(of: ".") else { return raw }
        let extStart = raw.index(after: dot)
        guard extStart < raw.endIndex else { return raw }
        let ext = raw[extStart...].lowercased()
        guard knownExtensions.contains(ext) else { return raw }
        let prefix = String(raw[..<dot])
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? raw : prefix
    }

    private static func extractLeadingTrackNumber(from text: String) -> (Int?, String) {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for regex in [parenTrackRegex, discTrackRegex, leadingTrackRegex] {
            if let match = regex.firstMatch(in: text, range: nsRange),
               let numRange = Range(match.range(at: 1), in: text),
               let restRange = Range(match.range(at: 2), in: text),
               let number = Int(text[numRange]),
               (1...999).contains(number) {
                let rest = String(text[restRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty {
                    return (number, rest)
                }
            }
        }
        return (nil, text)
    }

    private static func splitFirstArtistTitle(_ text: String) -> (artist: String, title: String)? {
        var earliestRange: Range<String.Index>?
        for delimiter in artistTitleDelimiters {
            if let found = text.range(of: delimiter) {
                if let current = earliestRange {
                    if found.lowerBound < current.lowerBound {
                        earliestRange = found
                    }
                } else {
                    earliestRange = found
                }
            }
        }
        guard let range = earliestRange else { return nil }
        let artist = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty, !title.isEmpty else { return nil }
        return (artist, title)
    }
}
