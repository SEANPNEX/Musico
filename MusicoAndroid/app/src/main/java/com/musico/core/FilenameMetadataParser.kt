package com.musico.core

import com.musico.cloud.GoogleDriveClient

data class ParsedFilenameMetadata(
    val title: String,
    val artist: String? = null,
    val trackNumber: Int? = null,
)

/**
 * Extracts optional leading track number, artist, and title from an audio filename
 * without inventing synthetic artist placeholders.
 */
object FilenameMetadataParser {
    private val DISC_TRACK_PREFIX = Regex("""^(\d{1,2})-(\d{1,3})(?:\s*[-–—－.]\s*|\s+)(.+)$""")
    private val PAREN_TRACK_PREFIX = Regex("""^\((\d{1,3})\)\s*(?:[-–—－.]\s*)?(.+)$""")
    private val DASH_TRACK_PREFIX = Regex("""^(\d{1,3})\s+[-–—－]\s+(.+)$""")
    private val DOT_OR_UNDERSCORE_TRACK_PREFIX = Regex("""^(\d{1,3})(?:\.(?:\s+|(?=[^\d\s]))|\s*_+\s*)(.+)$""")
    private val SPACED_ARTIST_TITLE_DELIMITER = Regex("""\s+[-–—－]\s+""")

    fun stripKnownAudioExtension(rawName: String): String {
        val name = rawName.substringAfterLast('/').substringAfterLast('\\').trim()
        if (name.isEmpty()) return ""
        val dot = name.lastIndexOf('.')
        if (dot <= 0 || dot >= name.length - 1) return name
        val ext = name.substring(dot + 1).trim().lowercase()
        return if (ext in GoogleDriveClient.SUPPORTED_AUDIO_EXTENSIONS) {
            name.substring(0, dot).trim().ifEmpty { name }
        } else {
            name
        }
    }

    fun parse(rawFilename: String): ParsedFilenameMetadata {
        val stem = stripKnownAudioExtension(rawFilename)
        if (stem.isEmpty()) return ParsedFilenameMetadata(title = "")

        val (trackNumber, remainder) = extractLeadingTrackNumber(stem)
        val split = splitArtistAndTitle(remainder)
        return ParsedFilenameMetadata(
            title = split.second.ifEmpty { stem },
            artist = split.first,
            trackNumber = trackNumber,
        )
    }

    private fun extractLeadingTrackNumber(stem: String): Pair<Int?, String> {
        DISC_TRACK_PREFIX.matchEntire(stem)?.let { m ->
            val num = m.groupValues[2].toIntOrNull()
            val rest = m.groupValues[3].trim()
            if (num != null && num in 1..999 && rest.isNotEmpty()) {
                return num to rest
            }
        }
        PAREN_TRACK_PREFIX.matchEntire(stem)?.let { m ->
            val num = m.groupValues[1].toIntOrNull()
            val rest = m.groupValues[2].trim()
            if (num != null && num in 1..999 && rest.isNotEmpty()) {
                return num to rest
            }
        }
        DASH_TRACK_PREFIX.matchEntire(stem)?.let { m ->
            val num = m.groupValues[1].toIntOrNull()
            val rest = m.groupValues[2].trim()
            if (num != null && num in 1..999 && rest.isNotEmpty()) {
                return num to rest
            }
        }
        DOT_OR_UNDERSCORE_TRACK_PREFIX.matchEntire(stem)?.let { m ->
            val num = m.groupValues[1].toIntOrNull()
            val rest = m.groupValues[2].trim()
            if (num != null && num in 1..999 && rest.isNotEmpty()) {
                return num to rest
            }
        }
        return null to stem
    }

    private fun splitArtistAndTitle(input: String): Pair<String?, String> {
        val match = SPACED_ARTIST_TITLE_DELIMITER.find(input) ?: return null to input.trim()
        val left = input.substring(0, match.range.first).trim()
        val right = input.substring(match.range.last + 1).trim()
        return if (left.isNotEmpty() && right.isNotEmpty()) {
            left to right
        } else {
            null to input.trim()
        }
    }
}
