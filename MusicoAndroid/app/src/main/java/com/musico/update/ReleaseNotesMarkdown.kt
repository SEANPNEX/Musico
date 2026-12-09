package com.musico.update

sealed interface ReleaseNotesBlock {
    data class Heading(val level: Int, val text: String) : ReleaseNotesBlock
    data class Bullet(val indent: Int, val text: String) : ReleaseNotesBlock
    data class Numbered(val number: String, val text: String) : ReleaseNotesBlock
    data class Paragraph(val text: String) : ReleaseNotesBlock
    data object Divider : ReleaseNotesBlock
}

sealed interface MarkdownInline {
    data class Plain(val text: String) : MarkdownInline
    data class Bold(val text: String) : MarkdownInline
    data class Italic(val text: String) : MarkdownInline
    data class Code(val text: String) : MarkdownInline
    data class Link(val label: String, val url: String) : MarkdownInline
}

/**
 * Lightweight, dependency-free Markdown parser and GitHub release HTML-to-Markdown extractor
 * used to render structured release notes across primary API, static `release.json`, and web fallback responses.
 */
object ReleaseNotesMarkdown {

    private val scriptOrStyleRegex = Regex("(?is)<(script|style)\\b[^>]*>.*?</\\1>")
    private val headingTagRegexes = (1..4).map { level ->
        level to Regex("(?is)<h$level\\b[^>]*>(.*?)</h$level>")
    }
    private val hrRegex = Regex("(?is)<hr\\b[^>]*/>|<hr\\b[^>]*>")
    private val brRegex = Regex("(?is)<br\\s*/?>")
    private val anchorRegex = Regex("(?is)<a\\b[^>]*\\bhref\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>(.*?)</a>")
    private val boldTagRegex = Regex("(?is)<(strong|b)\\b[^>]*>(.*?)</\\1>")
    private val italicTagRegex = Regex("(?is)<(em|i)\\b[^>]*>(.*?)</\\1>")
    private val codeTagRegex = Regex("(?is)<code\\b[^>]*>(.*?)</code>")
    private val listItemRegex = Regex("(?is)<li\\b[^>]*>(.*?)</li>")
    private val blockTagRegex = Regex("(?is)</?(ul|ol|p|div|section|blockquote)\\b[^>]*>")
    private val anyTagRegex = Regex("(?s)<[^>]+>")
    private val blankCollapseRegex = Regex("\n{3,}")
    private val markdownBodyStartRegex = Regex("(?is)<div\\b[^>]*\\bclass\\s*=\\s*[\"'][^\"']*\\bmarkdown-body\\b[^\"']*[\"'][^>]*>")
    private val divTokenRegex = Regex("(?is)<div\\b[^>]*>|</div>")
    private val numericEntityRegex = Regex("&#(x?[0-9a-fA-F]+);")

    fun parseBlocks(raw: String): List<ReleaseNotesBlock> {
        val normalized = raw.replace("\r\n", "\n").replace("\r", "\n")
        val lines = normalized.split('\n')
        val blocks = mutableListOf<ReleaseNotesBlock>()
        val paragraphBuffer = mutableListOf<String>()

        fun flushParagraph() {
            if (paragraphBuffer.isEmpty()) return
            val joined = paragraphBuffer.joinToString(" ").trim()
            if (joined.isNotEmpty()) {
                blocks += ReleaseNotesBlock.Paragraph(joined)
            }
            paragraphBuffer.clear()
        }

        for (rawLine in lines) {
            val trimmed = rawLine.trim()
            if (trimmed.isEmpty()) {
                flushParagraph()
                continue
            }
            if (isHorizontalRule(trimmed)) {
                flushParagraph()
                blocks += ReleaseNotesBlock.Divider
                continue
            }
            val heading = parseHeading(trimmed)
            if (heading != null) {
                flushParagraph()
                blocks += heading
                continue
            }
            val bullet = parseBullet(rawLine)
            if (bullet != null) {
                flushParagraph()
                blocks += bullet
                continue
            }
            val numbered = parseNumbered(trimmed)
            if (numbered != null) {
                flushParagraph()
                blocks += numbered
                continue
            }
            paragraphBuffer += trimmed
        }

        flushParagraph()
        return blocks
    }

    fun parseInline(text: String): List<MarkdownInline> {
        if (text.isEmpty()) return emptyList()
        val spans = mutableListOf<MarkdownInline>()
        val plain = StringBuilder()

        fun flushPlain() {
            if (plain.isNotEmpty()) {
                spans += MarkdownInline.Plain(plain.toString())
                plain.clear()
            }
        }

        var i = 0
        val n = text.length
        while (i < n) {
            // Inline code: `...`
            if (text[i] == '`') {
                val end = text.indexOf('`', i + 1)
                if (end > i + 1) {
                    flushPlain()
                    spans += MarkdownInline.Code(text.substring(i + 1, end))
                    i = end + 1
                    continue
                }
            }

            // Bold: **...** or __...__
            if (i + 1 < n && ((text[i] == '*' && text[i + 1] == '*') || (text[i] == '_' && text[i + 1] == '_'))) {
                val marker = text.substring(i, i + 2)
                val end = text.indexOf(marker, i + 2)
                if (end > i + 2) {
                    flushPlain()
                    spans += MarkdownInline.Bold(text.substring(i + 2, end))
                    i = end + 2
                    continue
                }
            }

            // Link: [label](url) with balanced parenthesis support inside url
            if (text[i] == '[') {
                val closeBracket = text.indexOf(']', i + 1)
                if (closeBracket > i + 1 && closeBracket + 1 < n && text[closeBracket + 1] == '(') {
                    val closeParen = findMatchingCloseParen(text, closeBracket + 1)
                    if (closeParen > closeBracket + 2) {
                        val label = text.substring(i + 1, closeBracket)
                        val url = text.substring(closeBracket + 2, closeParen).trim()
                        flushPlain()
                        if (isSafeHttpUrl(url)) {
                            spans += MarkdownInline.Link(label = label, url = url)
                        } else {
                            spans += MarkdownInline.Plain(label)
                        }
                        i = closeParen + 1
                        continue
                    }
                }
            }

            // Italic: *...* (single asterisk not followed by space)
            if (text[i] == '*' && i + 1 < n && !text[i + 1].isWhitespace()) {
                val end = text.indexOf('*', i + 1)
                if (end > i + 1 && !text[end - 1].isWhitespace()) {
                    flushPlain()
                    spans += MarkdownInline.Italic(text.substring(i + 1, end))
                    i = end + 1
                    continue
                }
            }

            plain.append(text[i])
            i += 1
        }

        flushPlain()
        return spans
    }

    fun extractMarkdownFromGitHubReleaseHtml(html: String): String {
        val bodyHtml = extractMarkdownBodyDiv(html) ?: return ""
        var text = bodyHtml.replace("\r\n", "\n").replace("\r", "\n")

        text = scriptOrStyleRegex.replace(text, "")
        for ((level, regex) in headingTagRegexes) {
            val hashes = "#".repeat(level)
            text = regex.replace(text) { m -> "\n\n$hashes ${m.groupValues[1]}\n\n" }
        }
        text = hrRegex.replace(text, "\n\n---\n\n")
        text = brRegex.replace(text, "\n")
        text = anchorRegex.replace(text) { m ->
            val href = m.groupValues[1].trim()
            val label = anyTagRegex.replace(m.groupValues[2], "").trim()
            if (label.isNotEmpty() && isSafeHttpUrl(href)) "[$label]($href)" else label
        }
        text = boldTagRegex.replace(text) { m -> "**${m.groupValues[2]}**" }
        text = italicTagRegex.replace(text) { m -> "*${m.groupValues[2]}*" }
        text = codeTagRegex.replace(text) { m -> "`${m.groupValues[1]}`" }
        text = listItemRegex.replace(text) { m -> "\n- ${m.groupValues[1]}\n" }
        text = blockTagRegex.replace(text, "\n")
        text = anyTagRegex.replace(text, "")
        text = decodeHtmlEntities(text)

        val cleaned = text.split('\n')
            .map { line ->
                val t = line.trim()
                if (t == "-" || t == "*") "" else t
            }
            .joinToString("\n")

        return blankCollapseRegex.replace(cleaned, "\n\n").trim()
    }

    internal fun isSafeHttpUrl(url: String): Boolean {
        val lower = url.trim().lowercase()
        return lower.startsWith("https://") || lower.startsWith("http://")
    }

    private fun findMatchingCloseParen(text: String, openParenIndex: Int): Int {
        var depth = 0
        for (idx in openParenIndex until text.length) {
            when (text[idx]) {
                '(' -> depth++
                ')' -> {
                    depth--
                    if (depth == 0) return idx
                }
            }
        }
        return -1
    }

    private fun isHorizontalRule(trimmed: String): Boolean {
        val stripped = trimmed.replace(" ", "")
        if (stripped.length < 3) return false
        return stripped.all { it == '-' } || stripped.all { it == '*' } || stripped.all { it == '_' }
    }

    private fun parseHeading(trimmed: String): ReleaseNotesBlock.Heading? {
        var hashes = 0
        while (hashes < trimmed.length && trimmed[hashes] == '#') {
            hashes++
        }
        if (hashes !in 1..6 || hashes >= trimmed.length || trimmed[hashes] != ' ') return null
        val title = trimmed.substring(hashes + 1).trim()
        if (title.isEmpty()) return null
        return ReleaseNotesBlock.Heading(level = hashes.coerceAtMost(4), text = title)
    }

    private fun parseBullet(rawLine: String): ReleaseNotesBlock.Bullet? {
        var spaces = 0
        for (ch in rawLine) {
            when (ch) {
                ' ' -> spaces++
                '\t' -> spaces += 2
                else -> break
            }
        }
        val trimmed = rawLine.trim()
        val prefixes = listOf("- ", "* ", "• ")
        for (prefix in prefixes) {
            if (trimmed.startsWith(prefix)) {
                val body = trimmed.removePrefix(prefix).trim()
                if (body.isNotEmpty()) {
                    return ReleaseNotesBlock.Bullet(indent = (spaces / 2).coerceAtMost(3), text = body)
                }
            }
        }
        return null
    }

    private fun parseNumbered(trimmed: String): ReleaseNotesBlock.Numbered? {
        val dotIdx = trimmed.indexOf('.')
        if (dotIdx <= 0 || dotIdx + 1 >= trimmed.length || trimmed[dotIdx + 1] != ' ') return null
        val numPart = trimmed.substring(0, dotIdx)
        if (!numPart.all { it in '0'..'9' }) return null
        val body = trimmed.substring(dotIdx + 2).trim()
        if (body.isEmpty()) return null
        return ReleaseNotesBlock.Numbered(number = numPart, text = body)
    }

    private fun extractMarkdownBodyDiv(html: String): String? {
        val startMatch = markdownBodyStartRegex.find(html) ?: return null
        val contentStart = startMatch.range.last + 1
        var depth = 1
        for (match in divTokenRegex.findAll(html, startIndex = contentStart)) {
            if (match.value.startsWith("</", ignoreCase = true)) {
                depth--
                if (depth == 0) {
                    return html.substring(contentStart, match.range.first)
                }
            } else {
                depth++
            }
        }
        return null
    }

    private fun decodeHtmlEntities(text: String): String {
        val basic = text
            .replace("&nbsp;", " ")
            .replace("&amp;", "&")
            .replace("&lt;", "<")
            .replace("&gt;", ">")
            .replace("&quot;", "\"")
            .replace("&#39;", "'")
            .replace("&#x27;", "'")
            .replace("&apos;", "'")

        return numericEntityRegex.replace(basic) { m ->
            val token = m.groupValues[1]
            val codePoint = if (token.startsWith("x", ignoreCase = true)) {
                token.substring(1).toIntOrNull(16)
            } else {
                token.toIntOrNull(10)
            }
            if (codePoint != null && Character.isValidCodePoint(codePoint)) {
                String(Character.toChars(codePoint))
            } else {
                m.value
            }
        }
    }
}
