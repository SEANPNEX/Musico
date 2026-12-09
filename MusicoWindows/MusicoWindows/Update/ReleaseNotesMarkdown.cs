using System.Net;
using System.Text;
using System.Text.RegularExpressions;

namespace MusicoWindows.Update;

public abstract record ReleaseNotesBlock
{
    public sealed record Heading(int Level, string Text) : ReleaseNotesBlock;
    public sealed record Bullet(int Indent, string Text) : ReleaseNotesBlock;
    public sealed record Numbered(string Number, string Text) : ReleaseNotesBlock;
    public sealed record Paragraph(string Text) : ReleaseNotesBlock;
    public sealed record Divider : ReleaseNotesBlock;
}

public abstract record MarkdownInline
{
    public sealed record Plain(string Text) : MarkdownInline;
    public sealed record Bold(string Text) : MarkdownInline;
    public sealed record Italic(string Text) : MarkdownInline;
    public sealed record Code(string Text) : MarkdownInline;
    public sealed record Link(string Label, string Url) : MarkdownInline;
}

/// <summary>
/// Lightweight, dependency-free Markdown parser and GitHub release HTML-to-Markdown extractor
/// for rendering structured release notes across primary API, static `release.json`, and web fallback responses.
/// </summary>
public static class ReleaseNotesMarkdown
{
    private static readonly Regex ScriptOrStyleRegex = new(
        @"<(script|style)\b[^>]*>.*?</\1>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);

    private static readonly (int Level, Regex Pattern)[] HeadingTagRegexes =
    [
        (1, new Regex(@"<h1\b[^>]*>(.*?)</h1>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled)),
        (2, new Regex(@"<h2\b[^>]*>(.*?)</h2>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled)),
        (3, new Regex(@"<h3\b[^>]*>(.*?)</h3>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled)),
        (4, new Regex(@"<h4\b[^>]*>(.*?)</h4>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled)),
    ];

    private static readonly Regex HrRegex = new(@"<hr\b[^>]*/?>", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex BrRegex = new(@"<br\s*/?>", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex AnchorRegex = new(
        @"<a\b[^>]*\bhref\s*=\s*[""']([^""']+)[""'][^>]*>(.*?)</a>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);
    private static readonly Regex BoldTagRegex = new(
        @"<(strong|b)\b[^>]*>(.*?)</\1>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);
    private static readonly Regex ItalicTagRegex = new(
        @"<(em|i)\b[^>]*>(.*?)</\1>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);
    private static readonly Regex CodeTagRegex = new(
        @"<code\b[^>]*>(.*?)</code>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);
    private static readonly Regex ListItemRegex = new(
        @"<li\b[^>]*>(.*?)</li>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);
    private static readonly Regex BlockTagRegex = new(
        @"</?(ul|ol|p|div|section|blockquote)\b[^>]*>",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex AnyTagRegex = new(@"<[^>]+>", RegexOptions.Singleline | RegexOptions.Compiled);
    private static readonly Regex BlankCollapseRegex = new(@"\n{3,}", RegexOptions.Compiled);
    private static readonly Regex MarkdownBodyStartRegex = new(
        @"<div\b[^>]*\bclass\s*=\s*[""'][^""']*\bmarkdown-body\b[^""']*[""'][^>]*>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);
    private static readonly Regex DivTokenRegex = new(
        @"<div\b[^>]*>|</div>",
        RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled);

    public static IReadOnlyList<ReleaseNotesBlock> ParseBlocks(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return Array.Empty<ReleaseNotesBlock>();

        string normalized = raw.Replace("\r\n", "\n").Replace("\r", "\n");
        string[] lines = normalized.Split('\n');
        var blocks = new List<ReleaseNotesBlock>();
        var paragraphBuffer = new List<string>();

        void FlushParagraph()
        {
            if (paragraphBuffer.Count == 0) return;
            string joined = string.Join(" ", paragraphBuffer).Trim();
            if (joined.Length > 0)
            {
                blocks.Add(new ReleaseNotesBlock.Paragraph(joined));
            }
            paragraphBuffer.Clear();
        }

        foreach (string rawLine in lines)
        {
            string trimmed = rawLine.Trim();
            if (trimmed.Length == 0)
            {
                FlushParagraph();
                continue;
            }

            if (IsHorizontalRule(trimmed))
            {
                FlushParagraph();
                blocks.Add(new ReleaseNotesBlock.Divider());
                continue;
            }

            if (TryParseHeading(trimmed, out var heading))
            {
                FlushParagraph();
                blocks.Add(heading!);
                continue;
            }

            if (TryParseBullet(rawLine, out var bullet))
            {
                FlushParagraph();
                blocks.Add(bullet!);
                continue;
            }

            if (TryParseNumbered(trimmed, out var numbered))
            {
                FlushParagraph();
                blocks.Add(numbered!);
                continue;
            }

            paragraphBuffer.Add(trimmed);
        }

        FlushParagraph();
        return blocks;
    }

    public static IReadOnlyList<MarkdownInline> ParseInline(string? text)
    {
        if (string.IsNullOrEmpty(text)) return Array.Empty<MarkdownInline>();

        var spans = new List<MarkdownInline>();
        var plain = new StringBuilder();

        void FlushPlain()
        {
            if (plain.Length == 0) return;
            spans.Add(new MarkdownInline.Plain(plain.ToString()));
            plain.Clear();
        }

        int i = 0;
        int n = text.Length;
        while (i < n)
        {
            // Inline code: `...`
            if (text[i] == '`')
            {
                int end = text.IndexOf('`', i + 1);
                if (end > i + 1)
                {
                    FlushPlain();
                    spans.Add(new MarkdownInline.Code(text[(i + 1)..end]));
                    i = end + 1;
                    continue;
                }
            }

            // Bold: **...** or __...__
            if (i + 1 < n && ((text[i] == '*' && text[i + 1] == '*') || (text[i] == '_' && text[i + 1] == '_')))
            {
                string marker = text.Substring(i, 2);
                int end = text.IndexOf(marker, i + 2, StringComparison.Ordinal);
                if (end > i + 2)
                {
                    FlushPlain();
                    spans.Add(new MarkdownInline.Bold(text[(i + 2)..end]));
                    i = end + 2;
                    continue;
                }
            }

            // Link: [label](url) with balanced parenthesis support inside url
            if (text[i] == '[')
            {
                int closeBracket = text.IndexOf(']', i + 1);
                if (closeBracket > i + 1 && closeBracket + 1 < n && text[closeBracket + 1] == '(')
                {
                    int closeParen = FindMatchingCloseParen(text, closeBracket + 1);
                    if (closeParen > closeBracket + 2)
                    {
                        string label = text[(i + 1)..closeBracket];
                        string url = text[(closeBracket + 2)..closeParen].Trim();
                        FlushPlain();
                        if (IsSafeHttpUrl(url))
                        {
                            spans.Add(new MarkdownInline.Link(label, url));
                        }
                        else
                        {
                            spans.Add(new MarkdownInline.Plain(label));
                        }
                        i = closeParen + 1;
                        continue;
                    }
                }
            }

            // Italic: *...*
            if (text[i] == '*' && i + 1 < n && !char.IsWhiteSpace(text[i + 1]))
            {
                int end = text.IndexOf('*', i + 1);
                if (end > i + 1 && !char.IsWhiteSpace(text[end - 1]))
                {
                    FlushPlain();
                    spans.Add(new MarkdownInline.Italic(text[(i + 1)..end]));
                    i = end + 1;
                    continue;
                }
            }

            plain.Append(text[i]);
            i++;
        }

        FlushPlain();
        return spans;
    }

    public static string ExtractMarkdownFromGitHubReleaseHtml(string? html)
    {
        if (string.IsNullOrWhiteSpace(html)) return string.Empty;
        string? bodyHtml = ExtractMarkdownBodyDiv(html);
        if (string.IsNullOrWhiteSpace(bodyHtml)) return string.Empty;

        string text = bodyHtml.Replace("\r\n", "\n").Replace("\r", "\n");
        text = ScriptOrStyleRegex.Replace(text, string.Empty);

        foreach (var (level, regex) in HeadingTagRegexes)
        {
            string hashes = new('#', level);
            text = regex.Replace(text, m => $"\n\n{hashes} {m.Groups[1].Value}\n\n");
        }

        text = HrRegex.Replace(text, "\n\n---\n\n");
        text = BrRegex.Replace(text, "\n");
        text = AnchorRegex.Replace(text, m =>
        {
            string href = m.Groups[1].Value.Trim();
            string label = AnyTagRegex.Replace(m.Groups[2].Value, string.Empty).Trim();
            return label.Length > 0 && IsSafeHttpUrl(href) ? $"[{label}]({href})" : label;
        });

        text = BoldTagRegex.Replace(text, m => $"**{m.Groups[2].Value}**");
        text = ItalicTagRegex.Replace(text, m => $"*{m.Groups[2].Value}*");
        text = CodeTagRegex.Replace(text, m => $"`{m.Groups[1].Value}`");
        text = ListItemRegex.Replace(text, m => $"\n- {m.Groups[1].Value}\n");
        text = BlockTagRegex.Replace(text, "\n");
        text = AnyTagRegex.Replace(text, string.Empty);
        text = WebUtility.HtmlDecode(text).Replace('\u00A0', ' ');

        string[] cleanedLines = text.Split('\n')
            .Select(line =>
            {
                string t = line.Trim();
                return t is "-" or "*" ? string.Empty : t;
            })
            .ToArray();

        string rejoined = string.Join("\n", cleanedLines);
        return BlankCollapseRegex.Replace(rejoined, "\n\n").Trim();
    }

    public static bool IsSafeHttpUrl(string? url)
    {
        if (string.IsNullOrWhiteSpace(url)) return false;
        return Uri.TryCreate(url.Trim(), UriKind.Absolute, out var uri)
               && (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps);
    }

    private static int FindMatchingCloseParen(string text, int openParenIndex)
    {
        int depth = 0;
        for (int idx = openParenIndex; idx < text.Length; idx++)
        {
            if (text[idx] == '(') depth++;
            else if (text[idx] == ')')
            {
                depth--;
                if (depth == 0) return idx;
            }
        }
        return -1;
    }

    private static bool IsHorizontalRule(string trimmed)
    {
        string stripped = trimmed.Replace(" ", string.Empty);
        if (stripped.Length < 3) return false;
        return stripped.All(c => c == '-')
               || stripped.All(c => c == '*')
               || stripped.All(c => c == '_');
    }

    private static bool TryParseHeading(string trimmed, out ReleaseNotesBlock.Heading? heading)
    {
        heading = null;
        int hashes = 0;
        while (hashes < trimmed.Length && trimmed[hashes] == '#')
        {
            hashes++;
        }
        if (hashes is < 1 or > 6 || hashes >= trimmed.Length || trimmed[hashes] != ' ')
        {
            return false;
        }
        string title = trimmed[(hashes + 1)..].Trim();
        if (title.Length == 0) return false;
        heading = new ReleaseNotesBlock.Heading(Math.Min(hashes, 4), title);
        return true;
    }

    private static bool TryParseBullet(string rawLine, out ReleaseNotesBlock.Bullet? bullet)
    {
        bullet = null;
        int spaces = 0;
        foreach (char c in rawLine)
        {
            if (c == ' ') spaces++;
            else if (c == '\t') spaces += 2;
            else break;
        }
        string trimmed = rawLine.Trim();
        string[] prefixes = ["- ", "* ", "\u2022 "];
        foreach (string prefix in prefixes)
        {
            if (trimmed.StartsWith(prefix, StringComparison.Ordinal))
            {
                string body = trimmed[prefix.Length..].Trim();
                if (body.Length > 0)
                {
                    bullet = new ReleaseNotesBlock.Bullet(Math.Min(spaces / 2, 3), body);
                    return true;
                }
            }
        }
        return false;
    }

    private static bool TryParseNumbered(string trimmed, out ReleaseNotesBlock.Numbered? numbered)
    {
        numbered = null;
        int dotIdx = trimmed.IndexOf('.');
        if (dotIdx <= 0 || dotIdx + 1 >= trimmed.Length || trimmed[dotIdx + 1] != ' ') return false;
        string numPart = trimmed[..dotIdx];
        if (!numPart.All(c => c is >= '0' and <= '9')) return false;
        string body = trimmed[(dotIdx + 2)..].Trim();
        if (body.Length == 0) return false;
        numbered = new ReleaseNotesBlock.Numbered(numPart, body);
        return true;
    }

    private static string? ExtractMarkdownBodyDiv(string html)
    {
        Match startMatch = MarkdownBodyStartRegex.Match(html);
        if (!startMatch.Success) return null;

        int contentStart = startMatch.Index + startMatch.Length;
        int depth = 1;
        foreach (Match token in DivTokenRegex.Matches(html, contentStart))
        {
            if (token.Value.StartsWith("</", StringComparison.OrdinalIgnoreCase))
            {
                depth--;
                if (depth == 0)
                {
                    return html[contentStart..token.Index];
                }
            }
            else
            {
                depth++;
            }
        }
        return null;
    }
}
