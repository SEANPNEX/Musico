import Foundation
import SwiftUI

/// Block-level AST node parsed from GitHub release notes Markdown.
enum ReleaseNotesBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case bullet(indent: Int, text: String)
    case numbered(number: String, text: String)
    case paragraph(text: String)
    case divider
}

/// Lightweight, dependency-free Markdown parser and GitHub release HTML-to-Markdown extractor
/// for rendering release notes across primary API, static `release.json`, and web fallback responses.
enum ReleaseNotesMarkdown {
    static func parseBlocks(_ raw: String) -> [ReleaseNotesBlock] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = normalized.components(separatedBy: "\n")
        var blocks: [ReleaseNotesBlock] = []
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if !joined.isEmpty {
                blocks.append(.paragraph(text: joined))
            }
            paragraphBuffer.removeAll(keepingCapacity: true)
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if isHorizontalRule(trimmed) {
                flushParagraph()
                blocks.append(.divider)
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(heading)
                continue
            }

            if let bullet = parseBullet(rawLine) {
                flushParagraph()
                blocks.append(bullet)
                continue
            }

            if let numbered = parseNumbered(trimmed) {
                flushParagraph()
                blocks.append(numbered)
                continue
            }

            paragraphBuffer.append(trimmed)
        }

        flushParagraph()
        return blocks
    }

    static func attributedInline(
        _ text: String,
        codeBackground: Color,
        linkColor: Color
    ) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var attributed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)

        for run in attributed.runs {
            let range = run.range
            if let url = run.link {
                let scheme = url.scheme?.lowercased() ?? ""
                if scheme == "http" || scheme == "https" {
                    attributed[range].foregroundColor = linkColor
                    attributed[range].underlineStyle = .single
                } else {
                    attributed[range].link = nil
                }
            }
            if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                attributed[range].font = .system(.callout, design: .monospaced)
                attributed[range].backgroundColor = codeBackground
            }
        }

        return attributed
    }

    /// Extracts readable Markdown release notes from a GitHub `/releases/tag/<tag>` HTML page
    /// when both `api.github.com` and `release.json` are unavailable.
    static func extractMarkdownFromGitHubReleaseHTML(_ html: String) -> String {
        guard let bodyHTML = extractMarkdownBodyDiv(from: html) else {
            return ""
        }

        var text = bodyHTML
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Remove scripts/styles if any ever appear inside the fragment.
        text = replaceRegex(text, pattern: #"(?is)<(script|style)\b[^>]*>.*?</\1>"#, template: "")

        // Headings h1-h4
        for level in 1...4 {
            let prefix = String(repeating: "#", count: level)
            text = replaceRegex(
                text,
                pattern: "(?is)<h\(level)\\b[^>]*>(.*?)</h\(level)>",
                template: "\n\n\(prefix) $1\n\n"
            )
        }

        // Horizontal rules & breaks
        text = replaceRegex(text, pattern: #"(?is)<hr\b[^>]*\/?>"#, template: "\n\n---\n\n")
        text = replaceRegex(text, pattern: #"(?is)<br\s*/?>"#, template: "\n")

        // Anchor links (only preserve http/https URLs)
        text = convertAnchorTags(text)

        // Inline formatting
        text = replaceRegex(text, pattern: #"(?is)<(strong|b)\b[^>]*>(.*?)</\1>"#, template: "**$2**")
        text = replaceRegex(text, pattern: #"(?is)<(em|i)\b[^>]*>(.*?)</\1>"#, template: "*$2*")
        text = replaceRegex(text, pattern: #"(?is)<code\b[^>]*>(.*?)</code>"#, template: "`$1`")

        // List items & paragraphs
        text = replaceRegex(text, pattern: #"(?is)<li\b[^>]*>(.*?)</li>"#, template: "\n- $1\n")
        text = replaceRegex(text, pattern: #"(?is)</?(ul|ol|p|div|section|blockquote)\b[^>]*>"#, template: "\n")

        // Strip all remaining HTML tags
        text = replaceRegex(text, pattern: #"(?s)<[^>]+>"#, template: "")

        // Decode HTML entities
        text = decodeHTMLEntities(text)

        // Clean up line-level whitespace and excess blank lines
        let cleanedLines = text.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "-" || trimmed == "*" { return "" }
            return trimmed
        }
        let rejoined = cleanedLines.joined(separator: "\n")
        let collapsed = replaceRegex(rejoined, pattern: #"\n{3,}"#, template: "\n\n")
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Block Parsing Helpers

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        return stripped.allSatisfy({ $0 == "-" })
            || stripped.allSatisfy({ $0 == "*" })
            || stripped.allSatisfy({ $0 == "_" })
    }

    private static func parseHeading(_ trimmed: String) -> ReleaseNotesBlock? {
        var hashes = 0
        for ch in trimmed {
            if ch == "#" {
                hashes += 1
            } else {
                break
            }
        }
        guard (1...6).contains(hashes) else { return nil }
        let idx = trimmed.index(trimmed.startIndex, offsetBy: hashes)
        guard idx < trimmed.endIndex, trimmed[idx] == " " else { return nil }
        let title = trimmed[idx...].trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        return .heading(level: min(hashes, 4), text: title)
    }

    private static func parseBullet(_ rawLine: String) -> ReleaseNotesBlock? {
        var leadingSpaces = 0
        for ch in rawLine {
            if ch == " " {
                leadingSpaces += 1
            } else if ch == "\t" {
                leadingSpaces += 2
            } else {
                break
            }
        }
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        let prefixes = ["- ", "* ", "• "]
        for prefix in prefixes {
            if trimmed.hasPrefix(prefix) {
                let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !body.isEmpty {
                    return .bullet(indent: min(leadingSpaces / 2, 3), text: body)
                }
            }
        }
        return nil
    }

    private static func parseNumbered(_ trimmed: String) -> ReleaseNotesBlock? {
        guard let dotIdx = trimmed.firstIndex(of: ".") else { return nil }
        let numberPart = String(trimmed[..<dotIdx])
        guard !numberPart.isEmpty, numberPart.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        let afterDot = trimmed.index(after: dotIdx)
        guard afterDot < trimmed.endIndex, trimmed[afterDot] == " " else { return nil }
        let body = trimmed[afterDot...].trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        return .numbered(number: numberPart, text: body)
    }

    // MARK: - HTML Extraction Helpers

    private static func extractMarkdownBodyDiv(from html: String) -> String? {
        guard let startRegex = try? NSRegularExpression(
            pattern: #"(?is)<div\b[^>]*\bclass\s*=\s*["'][^"']*\bmarkdown-body\b[^"']*["'][^>]*>"#
        ) else {
            return nil
        }
        let nsHTML = html as NSString
        let fullRange = NSRange(location: 0, length: nsHTML.length)
        guard let startMatch = startRegex.firstMatch(in: html, range: fullRange) else {
            return nil
        }

        let contentStart = startMatch.range.location + startMatch.range.length
        guard let divTokenRegex = try? NSRegularExpression(pattern: #"(?is)<div\b[^>]*>|</div>"#) else {
            return nil
        }

        var depth = 1
        let searchRange = NSRange(location: contentStart, length: nsHTML.length - contentStart)
        var closingLocation: Int?
        divTokenRegex.enumerateMatches(in: html, range: searchRange) { match, _, stop in
            guard let match else { return }
            let token = nsHTML.substring(with: match.range).lowercased()
            if token.hasPrefix("</div") {
                depth -= 1
                if depth == 0 {
                    closingLocation = match.range.location
                    stop.pointee = true
                }
            } else {
                depth += 1
            }
        }

        guard let end = closingLocation, end >= contentStart else {
            return nil
        }
        return nsHTML.substring(with: NSRange(location: contentStart, length: end - contentStart))
    }

    private static func convertAnchorTags(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?is)<a\b[^>]*\bhref\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>"#
        ) else {
            return html
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return html }

        var result = html
        for match in matches.reversed() {
            let href = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawLabel = ns.substring(with: match.range(at: 2))
            let cleanLabel = replaceRegex(rawLabel, pattern: #"(?s)<[^>]+>"#, template: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement: String
            if !cleanLabel.isEmpty,
               let url = URL(string: href),
               let scheme = url.scheme?.lowercased(),
               (scheme == "http" || scheme == "https") {
                replacement = "[\(cleanLabel)](\(href))"
            } else {
                replacement = cleanLabel
            }
            if let swiftRange = Range(match.range, in: result) {
                result.replaceSubrange(swiftRange, with: replacement)
            }
        }
        return result
    }

    private static func replaceRegex(_ input: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let range = NSRange(location: 0, length: (input as NSString).length)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: template)
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        var out = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")

        guard let numRegex = try? NSRegularExpression(pattern: #"&#(x?[0-9a-fA-F]+);"#) else {
            return out
        }
        let ns = out as NSString
        let matches = numRegex.matches(in: out, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            let token = ns.substring(with: match.range(at: 1))
            let scalarVal: UInt32?
            if token.hasPrefix("x") || token.hasPrefix("X") {
                scalarVal = UInt32(token.dropFirst(), radix: 16)
            } else {
                scalarVal = UInt32(token, radix: 10)
            }
            if let scalarVal, let scalar = UnicodeScalar(scalarVal),
               let swiftRange = Range(match.range, in: out) {
                out.replaceSubrange(swiftRange, with: String(Character(scalar)))
            }
        }
        return out
    }
}
