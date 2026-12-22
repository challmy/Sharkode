import SwiftUI
import UIKit

/// Self-contained design & haptic tokens for the standalone Agent Hub module (zero external UI kit dependencies).
enum AgentHubStyle {
    static let spaceM: CGFloat = 16
    static let accent = Color(red: 0.08, green: 0.48, blue: 0.88)
    static let statusRunning = Color(red: 0.12, green: 0.50, blue: 0.90)
    static let statusApproval = Color(red: 0.88, green: 0.52, blue: 0.12)
    static let statusCompleted = Color(red: 0.14, green: 0.64, blue: 0.42)
    static let statusFailed = Color(red: 0.86, green: 0.24, blue: 0.24)

    @MainActor
    static func tapHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let gen = UIImpactFeedbackGenerator(style: style)
        gen.prepare()
        gen.impactOccurred()
    }
}

// MARK: - Custom AttributedString Keys for Markdown Decoration

private extension NSAttributedString.Key {
    static let mdInlineCodeBg = NSAttributedString.Key("Sharkode.mdInlineCodeBg")
    static let mdCodeBlockBg = NSAttributedString.Key("Sharkode.mdCodeBlockBg")
    static let mdQuoteBarColor = NSAttributedString.Key("Sharkode.mdQuoteBarColor")
    static let mdRuleColor = NSAttributedString.Key("Sharkode.mdRuleColor")
}

// MARK: - Markdown Plain Text Stripper (Used by Session List Previews & Fallback)

enum AgentHubMarkdown {
    /// Strips Markdown syntax cleanly for compact single/two-line session previews.
    static func plainPreview(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        // Remove fenced code block markers while preserving inner code summary.
        text = text.replacingOccurrences(of: #"```[A-Za-z0-9_+\-\.]*"#, with: "", options: .regularExpression)
        // Convert links [label](url) -> label.
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\(([^)]+)\)"#, with: "$1", options: .regularExpression)
        // Strip heading prefixes, blockquote markers, horizontal rules, list bullets, table separators.
        let cleanedLines: [String] = text.components(separatedBy: "\n").compactMap { rawLine in
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return nil }
            if trimmed.range(of: #"^(\|?\s*:?-{2,}:?\s*\|)+\s*:?-{2,}:?\s*\|?$"#, options: .regularExpression) != nil {
                return nil
            }
            if trimmed.range(of: #"^([-*_])\1{2,}$"#, options: .regularExpression) != nil {
                return nil
            }
            var line = trimmed
            line = line.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"^>\s?"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"^[-*+]\s+\[[ xX]\]\s+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"^[-*+]\s+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"^\|\s*|\s*\|$"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"\s*\|\s*"#, with: " · ", options: .regularExpression)
            // Inline emphasis & code ticks
            line = line.replacingOccurrences(of: #"\*\*\*([^*]+)\*\*\*"#, with: "$1", options: .regularExpression)
            line = line.replacingOccurrences(of: #"\*\*([^*]+)\*\*"#, with: "$1", options: .regularExpression)
            line = line.replacingOccurrences(of: #"__([^_]+)__"#, with: "$1", options: .regularExpression)
            line = line.replacingOccurrences(of: #"~~([^~]+)~~"#, with: "$1", options: .regularExpression)
            line = line.replacingOccurrences(of: #"`([^`]+)`"#, with: "$1", options: .regularExpression)
            line = line.replacingOccurrences(of: #"(?<!\*)\*([^*\n]+)\*(?!\*)"#, with: "$1", options: .regularExpression)
            return line.trimmingCharacters(in: .whitespaces)
        }
        return cleanedLines.joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

// MARK: - Structured Markdown Document Model & Source-Mapped Renderer

struct AgentMarkdownTheme {
    let textColor: UIColor
    let secondaryTextColor: UIColor
    let linkColor: UIColor
    let inlineCodeTextColor: UIColor
    let inlineCodeBgColor: UIColor
    let codeBlockTextColor: UIColor
    let codeBlockBgColor: UIColor
    let quoteBarColor: UIColor
    let ruleColor: UIColor
    let selectionTintColor: UIColor
    let tableBorderColor: Color
    let tableHeaderBgColor: Color
    let tableStripeBgColor: Color
    let baseFontSize: CGFloat

    static let standard = AgentMarkdownTheme(
        textColor: .label,
        secondaryTextColor: .secondaryLabel,
        linkColor: .systemBlue,
        inlineCodeTextColor: UIColor { tc in
            tc.userInterfaceStyle == .dark
                ? UIColor(red: 0.96, green: 0.64, blue: 0.56, alpha: 1)
                : UIColor(red: 0.72, green: 0.16, blue: 0.24, alpha: 1)
        },
        inlineCodeBgColor: UIColor { tc in
            tc.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.11)
                : UIColor.black.withAlphaComponent(0.065)
        },
        codeBlockTextColor: UIColor { tc in
            tc.userInterfaceStyle == .dark
                ? UIColor(white: 0.92, alpha: 1)
                : UIColor(white: 0.14, alpha: 1)
        },
        codeBlockBgColor: UIColor { tc in
            tc.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.08)
                : UIColor.black.withAlphaComponent(0.048)
        },
        quoteBarColor: UIColor.systemBlue.withAlphaComponent(0.55),
        ruleColor: UIColor.separator,
        selectionTintColor: .systemBlue,
        tableBorderColor: Color(uiColor: .separator).opacity(0.6),
        tableHeaderBgColor: Color(uiColor: .tertiarySystemFill),
        tableStripeBgColor: Color(uiColor: .quaternarySystemFill),
        baseFontSize: 15
    )

    static let onDark = AgentMarkdownTheme(
        textColor: .white,
        secondaryTextColor: UIColor.white.withAlphaComponent(0.76),
        linkColor: UIColor(red: 0.62, green: 0.86, blue: 1.0, alpha: 1),
        inlineCodeTextColor: UIColor(red: 1.0, green: 0.88, blue: 0.68, alpha: 1),
        inlineCodeBgColor: UIColor.white.withAlphaComponent(0.16),
        codeBlockTextColor: UIColor(white: 0.96, alpha: 1),
        codeBlockBgColor: UIColor.white.withAlphaComponent(0.13),
        quoteBarColor: UIColor.white.withAlphaComponent(0.55),
        ruleColor: UIColor.white.withAlphaComponent(0.26),
        selectionTintColor: UIColor(red: 0.45, green: 0.82, blue: 1.0, alpha: 1),
        tableBorderColor: Color.white.opacity(0.24),
        tableHeaderBgColor: Color.white.opacity(0.16),
        tableStripeBgColor: Color.white.opacity(0.07),
        baseFontSize: 15
    )
}

/// Maps rendered UTF-16 character spans back to exact UTF-16 slices in the original Markdown source.
struct MarkdownSourceSegment {
    let renderRange: NSRange
    let markdownRange: NSRange
    let atomicSyntax: Bool // True for decorated spans like `**bold**` or `` `code` `` so partial drags never emit broken syntax
}

struct RenderedMarkdownRun {
    let rawMarkdown: String
    let attributed: NSAttributedString
    let segments: [MarkdownSourceSegment]

    func plainText(for range: NSRange) -> String {
        let full = attributed.string as NSString
        guard full.length > 0 else { return "" }
        let safe = clamped(range, maxLength: full.length)
        guard safe.length > 0 else { return "" }
        return full.substring(with: safe)
            .replacingOccurrences(of: "\u{2009}", with: "")
            .replacingOccurrences(of: "\u{200B}", with: "")
    }

    /// Reconstructs clean Markdown for any user-dragged UTF-16 selection range.
    func markdownText(for range: NSRange) -> String {
        let renderedNS = attributed.string as NSString
        let rawNS = rawMarkdown as NSString
        guard renderedNS.length > 0 else { return "" }
        let safe = clamped(range, maxLength: renderedNS.length)
        guard safe.length > 0 else { return "" }
        if safe.location == 0 && safe.length >= renderedNS.length {
            return rawMarkdown
        }

        func cleanFallback(_ s: String) -> String {
            s.replacingOccurrences(of: "\u{2009}", with: "")
                .replacingOccurrences(of: "\u{200B}", with: "")
        }

        var pieces: [(rawRange: NSRange?, fallbackText: String)] = []
        let selEnd = safe.location + safe.length

        for seg in segments {
            let segStart = seg.renderRange.location
            let segEnd = segStart + seg.renderRange.length
            if segEnd <= safe.location { continue }
            if segStart >= selEnd { break }

            let interStart = max(safe.location, segStart)
            let interEnd = min(selEnd, segEnd)
            let interLen = interEnd - interStart
            guard interLen > 0 else { continue }

            let coversWholeSegment = (interStart == segStart && interEnd == segEnd)
            if coversWholeSegment {
                pieces.append((seg.markdownRange, ""))
            } else if !seg.atomicSyntax && seg.renderRange.length == seg.markdownRange.length {
                let offsetInSeg = interStart - segStart
                let subRaw = NSRange(location: seg.markdownRange.location + offsetInSeg, length: interLen)
                if subRaw.location + subRaw.length <= rawNS.length {
                    pieces.append((subRaw, ""))
                } else {
                    pieces.append((nil, cleanFallback(renderedNS.substring(with: NSRange(location: interStart, length: interLen)))))
                }
            } else {
                // Partial drag inside a formatted inline span (e.g. half of **bold**): emit clean selected text without dangling markers.
                pieces.append((nil, cleanFallback(renderedNS.substring(with: NSRange(location: interStart, length: interLen)))))
            }
        }

        if pieces.isEmpty {
            return cleanFallback(renderedNS.substring(with: safe))
        }

        // Merge contiguous/nearby raw Markdown slices so block prefixes (`# `, `- `, ``` ) stay intact when spanning lines.
        var out = ""
        var openRawRange: NSRange?

        func flushOpenRaw() {
            guard let r = openRawRange, r.location + r.length <= rawNS.length else {
                openRawRange = nil
                return
            }
            out += rawNS.substring(with: r)
            openRawRange = nil
        }

        for piece in pieces {
            if let r = piece.rawRange {
                if let cur = openRawRange {
                    let curEnd = cur.location + cur.length
                    if r.location >= curEnd && (r.location - curEnd) <= 8 {
                        let gap = rawNS.substring(with: NSRange(location: curEnd, length: r.location - curEnd))
                        if gap.allSatisfy({ $0 == "\n" || $0 == " " || $0 == "\t" || $0 == "`" || $0 == ">" || $0 == "#" || $0 == "-" || $0 == "*" }) {
                            openRawRange = NSRange(location: cur.location, length: (r.location + r.length) - cur.location)
                            continue
                        }
                    }
                    flushOpenRaw()
                }
                openRawRange = r
            } else {
                flushOpenRaw()
                out += piece.fallbackText
            }
        }
        flushOpenRaw()
        return out.isEmpty ? cleanFallback(renderedNS.substring(with: safe)) : out
    }

    private func clamped(_ range: NSRange, maxLength: Int) -> NSRange {
        let loc = max(0, min(range.location, maxLength))
        let len = max(0, min(range.length, maxLength - loc))
        return NSRange(location: loc, length: len)
    }
}

struct MarkdownTableData: Identifiable {
    let id: String
    let rawMarkdown: String
    let headers: [String]
    let alignments: [HorizontalAlignment]
    let rows: [[String]]
}

enum MarkdownChunk: Identifiable {
    case richText(id: String, run: RenderedMarkdownRun)
    case table(MarkdownTableData)

    var id: String {
        switch self {
        case .richText(let id, _): return id
        case .table(let t): return t.id
        }
    }
}

// MARK: - Full-Featured Markdown Parser (Headings, Lists, Tasks, Quotes, Fenced Code, Rules, Inline, Tables)

enum AgentMarkdownParser {
    private final class CachedChunksBox: NSObject {
        let chunks: [MarkdownChunk]
        init(_ chunks: [MarkdownChunk]) { self.chunks = chunks }
    }

    private static let chunkCache: NSCache<NSString, CachedChunksBox> = {
        let cache = NSCache<NSString, CachedChunksBox>()
        cache.countLimit = 256
        return cache
    }()

    private struct LineSlice {
        let text: String
        let rawRange: NSRange // UTF-16 range inside normalized source
    }

    static func parseChunks(markdown rawInput: String, theme: AgentMarkdownTheme, cacheKeyPrefix: String = "") -> [MarkdownChunk] {
        let key: NSString? = cacheKeyPrefix.isEmpty ? nil : NSString(string: "\(cacheKeyPrefix)\u{0}\(rawInput)")
        if let key, let cached = chunkCache.object(forKey: key) {
            return cached.chunks
        }
        let normalized = rawInput
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = splitLinesWithUTF16Ranges(normalized)
        guard !lines.isEmpty else { return [] }

        var chunks: [MarkdownChunk] = []
        var textAccumulator: [LineSlice] = []
        var idx = 0
        var chunkIndex = 0

        func flushTextAccumulator() {
            guard !textAccumulator.isEmpty else { return }
            let run = buildRichTextRun(lines: textAccumulator, fullSource: normalized, theme: theme)
            if run.attributed.length > 0 {
                chunks.append(.richText(id: "rt-\(chunkIndex)", run: run))
                chunkIndex += 1
            }
            textAccumulator = []
        }

        while idx < lines.count {
            let trimmed = lines[idx].text.trimmingCharacters(in: .whitespaces)
            // Keep fenced code blocks atomic so pipes inside code are never misread as tables.
            if trimmed.hasPrefix("```") {
                let start = idx
                idx += 1
                while idx < lines.count {
                    let closeTrim = lines[idx].text.trimmingCharacters(in: .whitespaces)
                    idx += 1
                    if closeTrim.hasPrefix("```") { break }
                }
                textAccumulator.append(contentsOf: lines[start..<idx])
                continue
            }

            // Detect GFM pipe table: header row + separator row (e.g. |---|---|)
            if idx + 1 < lines.count,
               let alignments = parseTableSeparator(lines[idx + 1].text),
               let headers = parseTableRow(lines[idx].text),
               headers.count >= 2 {
                flushTextAccumulator()
                let tableStartLoc = lines[idx].rawRange.location
                var rows: [[String]] = []
                var tableEndLoc = lines[idx + 1].rawRange.location + lines[idx + 1].rawRange.length
                idx += 2
                while idx < lines.count {
                    let rowTrim = lines[idx].text.trimmingCharacters(in: .whitespaces)
                    if rowTrim.isEmpty || !rowTrim.contains("|") { break }
                    guard let cells = parseTableRow(lines[idx].text) else { break }
                    rows.append(cells)
                    tableEndLoc = lines[idx].rawRange.location + lines[idx].rawRange.length
                    idx += 1
                }
                let rawNS = normalized as NSString
                let rawSlice = rawNS.substring(with: NSRange(location: tableStartLoc, length: max(0, tableEndLoc - tableStartLoc)))
                let colCount = max(headers.count, rows.map(\.count).max() ?? headers.count)
                let paddedHeaders = padRow(headers, to: colCount)
                let paddedAlign = (0..<colCount).map { $0 < alignments.count ? alignments[$0] : .leading }
                let paddedRows = rows.map { padRow($0, to: colCount) }
                chunks.append(.table(MarkdownTableData(
                    id: "tbl-\(chunkIndex)",
                    rawMarkdown: rawSlice,
                    headers: paddedHeaders,
                    alignments: paddedAlign,
                    rows: paddedRows
                )))
                chunkIndex += 1
                continue
            }

            textAccumulator.append(lines[idx])
            idx += 1
        }
        flushTextAccumulator()
        if let key {
            chunkCache.setObject(CachedChunksBox(chunks), forKey: key)
        }
        return chunks
    }

    /// Renders a single inline Markdown string (e.g. inside a table cell) into a selectable `RenderedMarkdownRun`.
    static func renderInlineOnly(_ raw: String, theme: AgentMarkdownTheme, bold: Bool = false, fontSize: CGFloat? = nil) -> RenderedMarkdownRun {
        let size = fontSize ?? (theme.baseFontSize - 1)
        let baseFont = bold ? UIFont.systemFont(ofSize: size, weight: .semibold) : UIFont.systemFont(ofSize: size, weight: .regular)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2.5
        let out = NSMutableAttributedString()
        var segments: [MarkdownSourceSegment] = []
        appendInlineMarkdown(
            raw,
            rawBaseLocation: 0,
            into: out,
            segments: &segments,
            baseFont: baseFont,
            textColor: theme.textColor,
            paragraphStyle: para,
            theme: theme
        )
        return RenderedMarkdownRun(rawMarkdown: raw, attributed: out, segments: segments)
    }

    private static func splitLinesWithUTF16Ranges(_ text: String) -> [LineSlice] {
        let ns = text as NSString
        guard ns.length > 0 else { return [] }
        var result: [LineSlice] = []
        var loc = 0
        while loc <= ns.length {
            let searchRange = NSRange(location: loc, length: ns.length - loc)
            let nl = ns.range(of: "\n", options: [], range: searchRange)
            if nl.location == NSNotFound {
                let r = NSRange(location: loc, length: ns.length - loc)
                result.append(LineSlice(text: ns.substring(with: r), rawRange: r))
                break
            } else {
                let r = NSRange(location: loc, length: nl.location - loc)
                result.append(LineSlice(text: ns.substring(with: r), rawRange: r))
                loc = nl.location + 1
                if loc == ns.length {
                    break
                }
            }
        }
        return result
    }

    private static func buildRichTextRun(lines: [LineSlice], fullSource: String, theme: AgentMarkdownTheme) -> RenderedMarkdownRun {
        guard let first = lines.first, let last = lines.last else {
            return RenderedMarkdownRun(rawMarkdown: "", attributed: NSAttributedString(), segments: [])
        }
        let chunkOrigin = first.rawRange.location
        let chunkEnd = last.rawRange.location + last.rawRange.length
        let fullNS = fullSource as NSString
        let chunkRaw = fullNS.substring(with: NSRange(location: chunkOrigin, length: max(0, chunkEnd - chunkOrigin)))

        let out = NSMutableAttributedString()
        var segments: [MarkdownSourceSegment] = []

        func appendNewlineIfNeeded() {
            guard out.length > 0 else { return }
            out.append(NSAttributedString(string: "\n", attributes: [
                .font: UIFont.systemFont(ofSize: theme.baseFontSize),
                .foregroundColor: theme.textColor
            ]))
        }

        let bodyFont = UIFont.systemFont(ofSize: theme.baseFontSize, weight: .regular)
        let monoFont = UIFont.monospacedSystemFont(ofSize: max(12.5, theme.baseFontSize - 2), weight: .regular)

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let localLineLoc = line.rawRange.location - chunkOrigin
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)

            // Skip redundant blank lines (paragraph spacing handles vertical rhythm cleanly).
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block ```lang ... ```
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                let blockRawStart = localLineLoc
                var codeLines: [String] = []
                i += 1
                var blockRawEnd = localLineLoc + line.rawRange.length
                while i < lines.count {
                    let cur = lines[i]
                    let curTrim = cur.text.trimmingCharacters(in: .whitespaces)
                    blockRawEnd = (cur.rawRange.location - chunkOrigin) + cur.rawRange.length
                    i += 1
                    if curTrim.hasPrefix("```") { break }
                    codeLines.append(cur.text)
                }

                appendNewlineIfNeeded()

                let codeBody = codeLines.isEmpty ? " " : codeLines.joined(separator: "\n")
                let displayCode = lang.isEmpty ? codeBody : "\(lang.uppercased())\n\(codeBody)"
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 3.0
                para.paragraphSpacingBefore = 6
                para.paragraphSpacing = 8
                para.firstLineHeadIndent = 10
                para.headIndent = 10
                para.tailIndent = -10

                let renderStart = out.length
                if !lang.isEmpty {
                    let headerAttrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
                        .foregroundColor: theme.secondaryTextColor,
                        .paragraphStyle: para,
                        .mdCodeBlockBg: theme.codeBlockBgColor
                    ]
                    out.append(NSAttributedString(string: lang.uppercased() + "\n", attributes: headerAttrs))
                }
                let codeAttrs: [NSAttributedString.Key: Any] = [
                    .font: monoFont,
                    .foregroundColor: theme.codeBlockTextColor,
                    .paragraphStyle: para,
                    .mdCodeBlockBg: theme.codeBlockBgColor
                ]
                out.append(NSAttributedString(string: codeBody, attributes: codeAttrs))
                let renderLen = out.length - renderStart
                _ = displayCode
                segments.append(MarkdownSourceSegment(
                    renderRange: NSRange(location: renderStart, length: renderLen),
                    markdownRange: NSRange(location: blockRawStart, length: max(0, blockRawEnd - blockRawStart)),
                    atomicSyntax: true
                ))
                continue
            }

            // 2. Horizontal Rule (---, ***, ___)
            if trimmed.range(of: #"^([-*_])(\s*\1){2,}$"#, options: .regularExpression) != nil {
                appendNewlineIfNeeded()
                let para = NSMutableParagraphStyle()
                para.paragraphSpacingBefore = 6
                para.paragraphSpacing = 6
                let renderStart = out.length
                out.append(NSAttributedString(string: "\u{200B}", attributes: [
                    .font: UIFont.systemFont(ofSize: 8),
                    .foregroundColor: UIColor.clear,
                    .paragraphStyle: para,
                    .mdRuleColor: theme.ruleColor
                ]))
                segments.append(MarkdownSourceSegment(
                    renderRange: NSRange(location: renderStart, length: out.length - renderStart),
                    markdownRange: NSRange(location: localLineLoc, length: line.rawRange.length),
                    atomicSyntax: true
                ))
                i += 1
                continue
            }

            // 3. ATX Heading (# ~ ######)
            if let headingMatch = matchHeading(line.text) {
                appendNewlineIfNeeded()
                let level = headingMatch.level
                let fontSize: CGFloat = {
                    switch level {
                    case 1: return theme.baseFontSize + 5
                    case 2: return theme.baseFontSize + 3.5
                    case 3: return theme.baseFontSize + 2
                    default: return theme.baseFontSize + 0.5
                    }
                }()
                let weight: UIFont.Weight = level <= 2 ? .bold : .semibold
                let headingFont = UIFont.systemFont(ofSize: fontSize, weight: weight)
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 3
                para.paragraphSpacingBefore = out.length == 0 ? 0 : (level <= 2 ? 10 : 7)
                para.paragraphSpacing = 4

                let renderStart = out.length
                appendInlineMarkdown(
                    headingMatch.body,
                    rawBaseLocation: localLineLoc + headingMatch.bodyUTF16Offset,
                    into: out,
                    segments: &segments,
                    baseFont: headingFont,
                    textColor: theme.textColor,
                    paragraphStyle: para,
                    theme: theme
                )
                // If user selects the full heading, map back to include `# ` prefix.
                if out.length > renderStart {
                    segments.removeAll { $0.renderRange.location >= renderStart }
                    segments.append(MarkdownSourceSegment(
                        renderRange: NSRange(location: renderStart, length: out.length - renderStart),
                        markdownRange: NSRange(location: localLineLoc, length: line.rawRange.length),
                        atomicSyntax: true
                    ))
                }
                i += 1
                continue
            }

            // 4. Blockquote (`> ...`)
            if let quote = matchBlockquote(line.text) {
                appendNewlineIfNeeded()
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 3.5
                para.paragraphSpacing = 4
                para.firstLineHeadIndent = 14
                para.headIndent = 14
                let quoteFont = UIFont.systemFont(ofSize: theme.baseFontSize - 0.5, weight: .regular)
                let renderStart = out.length
                appendInlineMarkdown(
                    quote.body,
                    rawBaseLocation: localLineLoc + quote.bodyUTF16Offset,
                    into: out,
                    segments: &segments,
                    baseFont: quoteFont,
                    textColor: theme.secondaryTextColor,
                    paragraphStyle: para,
                    theme: theme,
                    extraAttributes: [.mdQuoteBarColor: theme.quoteBarColor]
                )
                if out.length > renderStart {
                    // Preserve leading `> ` when the entire quote line is selected.
                    let existing = segments.filter { $0.renderRange.location >= renderStart }
                    if existing.count == 1, let only = existing.first {
                        segments.removeLast()
                        segments.append(MarkdownSourceSegment(
                            renderRange: only.renderRange,
                            markdownRange: NSRange(location: localLineLoc, length: line.rawRange.length),
                            atomicSyntax: only.atomicSyntax
                        ))
                    }
                }
                i += 1
                continue
            }

            // 5. Task list / Unordered list / Ordered list
            if let listItem = matchListItem(line.text) {
                appendNewlineIfNeeded()
                let indentPx = CGFloat(min(listItem.indentSpaces / 2, 4)) * 14.0
                let bulletWidth: CGFloat = listItem.markerDisplay.count > 2 ? 26 : 18
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 3.5
                para.paragraphSpacing = 3.5
                para.firstLineHeadIndent = indentPx
                para.headIndent = indentPx + bulletWidth

                let markerStart = out.length
                let markerColor = listItem.isTaskChecked ? UIColor.systemGreen : theme.secondaryTextColor
                out.append(NSAttributedString(string: listItem.markerDisplay + " ", attributes: [
                    .font: UIFont.systemFont(ofSize: theme.baseFontSize, weight: .semibold),
                    .foregroundColor: markerColor,
                    .paragraphStyle: para
                ]))
                segments.append(MarkdownSourceSegment(
                    renderRange: NSRange(location: markerStart, length: out.length - markerStart),
                    markdownRange: NSRange(location: localLineLoc, length: listItem.bodyUTF16Offset),
                    atomicSyntax: true
                ))

                appendInlineMarkdown(
                    listItem.body,
                    rawBaseLocation: localLineLoc + listItem.bodyUTF16Offset,
                    into: out,
                    segments: &segments,
                    baseFont: bodyFont,
                    textColor: theme.textColor,
                    paragraphStyle: para,
                    theme: theme
                )
                i += 1
                continue
            }

            // 6. Standard paragraph line
            appendNewlineIfNeeded()
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 4.0
            para.paragraphSpacing = 6.0
            appendInlineMarkdown(
                line.text,
                rawBaseLocation: localLineLoc,
                into: out,
                segments: &segments,
                baseFont: bodyFont,
                textColor: theme.textColor,
                paragraphStyle: para,
                theme: theme
            )
            i += 1
        }

        return RenderedMarkdownRun(rawMarkdown: chunkRaw, attributed: out, segments: segments)
    }

    // MARK: Inline Markdown Parser

    private static func appendInlineMarkdown(
        _ text: String,
        rawBaseLocation: Int,
        into out: NSMutableAttributedString,
        segments: inout [MarkdownSourceSegment],
        baseFont: UIFont,
        textColor: UIColor,
        paragraphStyle: NSParagraphStyle,
        theme: AgentMarkdownTheme,
        extraAttributes: [NSAttributedString.Key: Any] = [:]
    ) {
        let ns = text as NSString
        let total = ns.length
        var pos = 0

        func baseAttrs(font: UIFont? = nil, color: UIColor? = nil, extra: [NSAttributedString.Key: Any] = [:]) -> [NSAttributedString.Key: Any] {
            var a = extraAttributes
            a[.font] = font ?? baseFont
            a[.foregroundColor] = color ?? textColor
            a[.paragraphStyle] = paragraphStyle
            for (k, v) in extra { a[k] = v }
            return a
        }

        func appendPlain(_ range: NSRange) {
            guard range.length > 0 else { return }
            let str = ns.substring(with: range)
            let renderStart = out.length
            out.append(NSAttributedString(string: str, attributes: baseAttrs()))
            segments.append(MarkdownSourceSegment(
                renderRange: NSRange(location: renderStart, length: out.length - renderStart),
                markdownRange: NSRange(location: rawBaseLocation + range.location, length: range.length),
                atomicSyntax: false
            ))
        }

        var plainStart = 0

        while pos < total {
            let ch = ns.character(at: pos)

            // 1. Inline code: `code`
            if ch == 96 { // '`'
                let search = NSRange(location: pos + 1, length: total - (pos + 1))
                let close = ns.range(of: "`", options: [], range: search)
                if close.location != NSNotFound && close.location > pos + 1 {
                    appendPlain(NSRange(location: plainStart, length: pos - plainStart))
                    let inner = ns.substring(with: NSRange(location: pos + 1, length: close.location - (pos + 1)))
                    let codeFont = UIFont.monospacedSystemFont(ofSize: max(12.5, baseFont.pointSize - 1.5), weight: .regular)
                    let renderStart = out.length
                    out.append(NSAttributedString(
                        string: "\u{2009}\(inner)\u{2009}",
                        attributes: baseAttrs(
                            font: codeFont,
                            color: theme.inlineCodeTextColor,
                            extra: [.mdInlineCodeBg: theme.inlineCodeBgColor]
                        )
                    ))
                    segments.append(MarkdownSourceSegment(
                        renderRange: NSRange(location: renderStart, length: out.length - renderStart),
                        markdownRange: NSRange(location: rawBaseLocation + pos, length: (close.location + 1) - pos),
                        atomicSyntax: true
                    ))
                    pos = close.location + 1
                    plainStart = pos
                    continue
                }
            }

            // 2. Markdown link: [label](url)
            if ch == 91 { // '['
                let afterOpen = NSRange(location: pos + 1, length: total - (pos + 1))
                let closeBracket = ns.range(of: "](", options: [], range: afterOpen)
                if closeBracket.location != NSNotFound {
                    let urlSearchStart = closeBracket.location + 2
                    let urlSearch = NSRange(location: urlSearchStart, length: total - urlSearchStart)
                    let closeParen = ns.range(of: ")", options: [], range: urlSearch)
                    if closeParen.location != NSNotFound && closeBracket.location > pos + 1 {
                        let label = ns.substring(with: NSRange(location: pos + 1, length: closeBracket.location - (pos + 1)))
                        let urlStr = ns.substring(with: NSRange(location: urlSearchStart, length: closeParen.location - urlSearchStart))
                        appendPlain(NSRange(location: plainStart, length: pos - plainStart))
                        let renderStart = out.length
                        var linkExtra: [NSAttributedString.Key: Any] = [
                            .underlineStyle: NSUnderlineStyle.single.rawValue
                        ]
                        if let u = URL(string: urlStr), ["http", "https", "mailto"].contains(u.scheme?.lowercased() ?? "") {
                            linkExtra[.link] = u
                        }
                        out.append(NSAttributedString(
                            string: label,
                            attributes: baseAttrs(font: baseFont, color: theme.linkColor, extra: linkExtra)
                        ))
                        segments.append(MarkdownSourceSegment(
                            renderRange: NSRange(location: renderStart, length: out.length - renderStart),
                            markdownRange: NSRange(location: rawBaseLocation + pos, length: (closeParen.location + 1) - pos),
                            atomicSyntax: true
                        ))
                        pos = closeParen.location + 1
                        plainStart = pos
                        continue
                    }
                }
            }

            // 3. Bold + Italic: ***text***
            if ch == 42 && pos + 5 < total && ns.substring(with: NSRange(location: pos, length: 3)) == "***" {
                let search = NSRange(location: pos + 3, length: total - (pos + 3))
                let close = ns.range(of: "***", options: [], range: search)
                if close.location != NSNotFound && close.location > pos + 3 {
                    appendPlain(NSRange(location: plainStart, length: pos - plainStart))
                    let inner = ns.substring(with: NSRange(location: pos + 3, length: close.location - (pos + 3)))
                    let renderStart = out.length
                    out.append(NSAttributedString(
                        string: inner,
                        attributes: baseAttrs(font: fontWithTraits(baseFont, traits: [.traitBold, .traitItalic]))
                    ))
                    segments.append(MarkdownSourceSegment(
                        renderRange: NSRange(location: renderStart, length: out.length - renderStart),
                        markdownRange: NSRange(location: rawBaseLocation + pos, length: (close.location + 3) - pos),
                        atomicSyntax: true
                    ))
                    pos = close.location + 3
                    plainStart = pos
                    continue
                }
            }

            // 4. Bold: **text** or __text__
            if (ch == 42 || ch == 95) && pos + 3 < total {
                let delim = ch == 42 ? "**" : "__"
                if ns.substring(with: NSRange(location: pos, length: 2)) == delim {
                    let search = NSRange(location: pos + 2, length: total - (pos + 2))
                    let close = ns.range(of: delim, options: [], range: search)
                    if close.location != NSNotFound && close.location > pos + 2 {
                        appendPlain(NSRange(location: plainStart, length: pos - plainStart))
                        let inner = ns.substring(with: NSRange(location: pos + 2, length: close.location - (pos + 2)))
                        let renderStart = out.length
                        out.append(NSAttributedString(
                            string: inner,
                            attributes: baseAttrs(font: fontWithTraits(baseFont, traits: [.traitBold]))
                        ))
                        segments.append(MarkdownSourceSegment(
                            renderRange: NSRange(location: renderStart, length: out.length - renderStart),
                            markdownRange: NSRange(location: rawBaseLocation + pos, length: (close.location + 2) - pos),
                            atomicSyntax: true
                        ))
                        pos = close.location + 2
                        plainStart = pos
                        continue
                    }
                }
            }

            // 5. Strikethrough: ~~text~~
            if ch == 126 && pos + 3 < total && ns.substring(with: NSRange(location: pos, length: 2)) == "~~" {
                let search = NSRange(location: pos + 2, length: total - (pos + 2))
                let close = ns.range(of: "~~", options: [], range: search)
                if close.location != NSNotFound && close.location > pos + 2 {
                    appendPlain(NSRange(location: plainStart, length: pos - plainStart))
                    let inner = ns.substring(with: NSRange(location: pos + 2, length: close.location - (pos + 2)))
                    let renderStart = out.length
                    out.append(NSAttributedString(
                        string: inner,
                        attributes: baseAttrs(
                            color: theme.secondaryTextColor,
                            extra: [.strikethroughStyle: NSUnderlineStyle.single.rawValue]
                        )
                    ))
                    segments.append(MarkdownSourceSegment(
                        renderRange: NSRange(location: renderStart, length: out.length - renderStart),
                        markdownRange: NSRange(location: rawBaseLocation + pos, length: (close.location + 2) - pos),
                        atomicSyntax: true
                    ))
                    pos = close.location + 2
                    plainStart = pos
                    continue
                }
            }

            // 6. Italic: *text* (avoid matching standalone `* ` bullets or `**`)
            if ch == 42 && pos + 2 < total && ns.character(at: pos + 1) != 32 && ns.character(at: pos + 1) != 42 {
                let search = NSRange(location: pos + 1, length: total - (pos + 1))
                let close = ns.range(of: "*", options: [], range: search)
                if close.location != NSNotFound && close.location > pos + 1 && ns.character(at: close.location - 1) != 32 {
                    appendPlain(NSRange(location: plainStart, length: pos - plainStart))
                    let inner = ns.substring(with: NSRange(location: pos + 1, length: close.location - (pos + 1)))
                    let renderStart = out.length
                    out.append(NSAttributedString(
                        string: inner,
                        attributes: baseAttrs(font: fontWithTraits(baseFont, traits: [.traitItalic]))
                    ))
                    segments.append(MarkdownSourceSegment(
                        renderRange: NSRange(location: renderStart, length: out.length - renderStart),
                        markdownRange: NSRange(location: rawBaseLocation + pos, length: (close.location + 1) - pos),
                        atomicSyntax: true
                    ))
                    pos = close.location + 1
                    plainStart = pos
                    continue
                }
            }

            pos += 1
        }

        if plainStart < total {
            appendPlain(NSRange(location: plainStart, length: total - plainStart))
        }
    }

    private static func fontWithTraits(_ font: UIFont, traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        let combined = font.fontDescriptor.symbolicTraits.union(traits)
        if let desc = font.fontDescriptor.withSymbolicTraits(combined) {
            return UIFont(descriptor: desc, size: font.pointSize)
        }
        if traits.contains(.traitBold) {
            return UIFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        }
        return font
    }

    // MARK: Block Matchers

    private static func matchHeading(_ line: String) -> (level: Int, body: String, bodyUTF16Offset: Int)? {
        let ns = line as NSString
        var idx = 0
        while idx < ns.length && ns.character(at: idx) == 32 { idx += 1 }
        let hashStart = idx
        while idx < ns.length && ns.character(at: idx) == 35 { idx += 1 } // '#'
        let level = idx - hashStart
        guard level >= 1 && level <= 6, idx < ns.length, ns.character(at: idx) == 32 else { return nil }
        while idx < ns.length && ns.character(at: idx) == 32 { idx += 1 }
        guard idx < ns.length else { return nil }
        return (level, ns.substring(from: idx), idx)
    }

    private static func matchBlockquote(_ line: String) -> (body: String, bodyUTF16Offset: Int)? {
        let ns = line as NSString
        var idx = 0
        while idx < ns.length && ns.character(at: idx) == 32 { idx += 1 }
        guard idx < ns.length && ns.character(at: idx) == 62 else { return nil } // '>'
        idx += 1
        if idx < ns.length && ns.character(at: idx) == 32 { idx += 1 }
        return (ns.substring(from: idx), idx)
    }

    private static func matchListItem(_ line: String) -> (indentSpaces: Int, markerDisplay: String, body: String, bodyUTF16Offset: Int, isTaskChecked: Bool)? {
        let ns = line as NSString
        var idx = 0
        while idx < ns.length && (ns.character(at: idx) == 32 || ns.character(at: idx) == 9) {
            idx += 1
        }
        let indent = idx
        guard idx + 1 < ns.length else { return nil }

        // Task item: - [ ] / - [x]
        let rest = ns.substring(from: idx)
        if rest.hasPrefix("- [ ] ") || rest.hasPrefix("* [ ] ") {
            return (indent, "○", String(rest.dropFirst(6)), idx + 6, false)
        }
        if rest.hasPrefix("- [x] ") || rest.hasPrefix("- [X] ") || rest.hasPrefix("* [x] ") || rest.hasPrefix("* [X] ") {
            return (indent, "●", String(rest.dropFirst(6)), idx + 6, true)
        }

        // Unordered bullet: - / * / + / •
        let ch = ns.character(at: idx)
        if (ch == 45 || ch == 42 || ch == 43 || ch == 0x2022), ns.character(at: idx + 1) == 32 {
            return (indent, "•", ns.substring(from: idx + 2), idx + 2, false)
        }

        // Ordered list: 1. / 2)
        var dIdx = idx
        while dIdx < ns.length {
            let dc = ns.character(at: dIdx)
            if dc >= 48 && dc <= 57 { dIdx += 1 } else { break }
        }
        if dIdx > idx && dIdx + 1 < ns.length {
            let sep = ns.character(at: dIdx)
            if (sep == 46 || sep == 41) && ns.character(at: dIdx + 1) == 32 {
                let num = ns.substring(with: NSRange(location: idx, length: dIdx - idx + 1))
                return (indent, num, ns.substring(from: dIdx + 2), dIdx + 2, false)
            }
        }
        return nil
    }

    private static func parseTableRow(_ line: String) -> [String]? {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        let cells = trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        return cells.count >= 2 ? cells : nil
    }

    private static func parseTableSeparator(_ line: String) -> [HorizontalAlignment]? {
        guard let cells = parseTableRow(line) else { return nil }
        var aligns: [HorizontalAlignment] = []
        for c in cells {
            let s = c.trimmingCharacters(in: .whitespaces)
            guard s.range(of: #"^:?-{2,}:?$"#, options: .regularExpression) != nil else { return nil }
            if s.hasPrefix(":") && s.hasSuffix(":") {
                aligns.append(.center)
            } else if s.hasSuffix(":") {
                aligns.append(.trailing)
            } else {
                aligns.append(.leading)
            }
        }
        return aligns
    }

    private static func padRow(_ row: [String], to count: Int) -> [String] {
        if row.count >= count { return Array(row.prefix(count)) }
        return row + Array(repeating: "", count: count - row.count)
    }
}

// MARK: - TextKit 1 Custom Layout Manager (Code Block Cards, Inline Code Pills, Quote Bars, Rules)

private final class MarkdownLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage,
              let ctx = UIGraphicsGetCurrentContext(),
              let container = textContainers.first else { return }

        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let containerWidth = container.size.width

        // 1. Code block rounded cards
        storage.enumerateAttribute(.mdCodeBlockBg, in: charRange, options: []) { value, range, _ in
            guard let bg = value as? UIColor else { return }
            let gRange = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var unionRect = CGRect.null
            enumerateLineFragments(forGlyphRange: gRange) { rect, _, _, _, _ in
                unionRect = unionRect.union(rect)
            }
            guard !unionRect.isNull else { return }
            let box = CGRect(
                x: origin.x,
                y: origin.y + unionRect.minY - 3,
                width: max(40, containerWidth),
                height: unionRect.height + 6
            )
            ctx.saveGState()
            bg.setFill()
            UIBezierPath(roundedRect: box, cornerRadius: 9).fill()
            ctx.restoreGState()
        }

        // 2. Inline code subtle rounded pills
        storage.enumerateAttribute(.mdInlineCodeBg, in: charRange, options: []) { value, range, _ in
            guard let bg = value as? UIColor else { return }
            let gRange = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            enumerateEnclosingRects(forGlyphRange: gRange, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                let pill = rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -1.5, dy: 0.5)
                ctx.saveGState()
                bg.setFill()
                UIBezierPath(roundedRect: pill, cornerRadius: 4.5).fill()
                ctx.restoreGState()
            }
        }

        // 3. Blockquote left vertical accent bars
        storage.enumerateAttribute(.mdQuoteBarColor, in: charRange, options: []) { value, range, _ in
            guard let color = value as? UIColor else { return }
            let gRange = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var unionRect = CGRect.null
            enumerateLineFragments(forGlyphRange: gRange) { rect, _, _, _, _ in
                unionRect = unionRect.union(rect)
            }
            guard !unionRect.isNull else { return }
            let bar = CGRect(
                x: origin.x + 2,
                y: origin.y + unionRect.minY + 1,
                width: 3,
                height: max(12, unionRect.height - 2)
            )
            ctx.saveGState()
            color.setFill()
            UIBezierPath(roundedRect: bar, cornerRadius: 1.5).fill()
            ctx.restoreGState()
        }

        // 4. Horizontal rules
        storage.enumerateAttribute(.mdRuleColor, in: charRange, options: []) { value, range, _ in
            guard let color = value as? UIColor else { return }
            let gRange = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = boundingRect(forGlyphRange: gRange, in: container)
            let rule = CGRect(
                x: origin.x,
                y: origin.y + rect.midY,
                width: max(20, containerWidth),
                height: 0.75
            )
            ctx.saveGState()
            color.setFill()
            UIBezierPath(rect: rule).fill()
            ctx.restoreGState()
        }
    }
}

// MARK: - Selectable UITextView with Strict Custom Edit Menu Order: 复制 · 纯文本 · 全选 · 分享

private final class SelectableMarkdownUITextView: UITextView {
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.copy(_:))
            || action == #selector(UIResponderStandardEditActions.selectAll(_:))
            || action == #selector(UIResponderStandardEditActions.select(_:)) {
            return super.canPerformAction(action, withSender: sender)
        }
        return false
    }
}

struct SelectableMarkdownTextView: UIViewRepresentable {
    let run: RenderedMarkdownRun
    let selectionTintColor: UIColor
    var hugWidth: Bool = false
    let onCopyFeedback: (String) -> Void
    let onShareSelection: (String, String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        // Explicit TextKit 1 assembly so `MarkdownLayoutManager.drawBackground` renders code cards,
        // inline code pills, quote bars and horizontal rules reliably on iOS 16.6+.
        let storage = NSTextStorage()
        let layoutManager = MarkdownLayoutManager()
        let textContainer = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)

        let tv = SelectableMarkdownUITextView(frame: .zero, textContainer: textContainer)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.dataDetectorTypes = []
        tv.linkTextAttributes = [:]
        tv.tintColor = selectionTintColor
        tv.delegate = context.coordinator
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.required, for: .vertical)
        tv.attributedText = run.attributed
        context.coordinator.lastRenderedMarkdown = run.rawMarkdown
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        uiView.tintColor = selectionTintColor
        if context.coordinator.lastRenderedMarkdown != run.rawMarkdown
            || uiView.attributedText.length != run.attributed.length {
            let savedSelection = uiView.selectedRange
            uiView.attributedText = run.attributed
            context.coordinator.lastRenderedMarkdown = run.rawMarkdown
            context.coordinator.lastFittedSize = .zero
            if savedSelection.length > 0 && savedSelection.location + savedSelection.length <= run.attributed.length {
                uiView.selectedRange = savedSelection
            }
            uiView.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let fallbackWidth = max(200, UIScreen.main.bounds.width - 72)
        let maxWidth: CGFloat = {
            if let pw = proposal.width, pw.isFinite, pw > 20 { return pw }
            if uiView.bounds.width > 20 { return uiView.bounds.width }
            return fallbackWidth
        }()
        let coord = context.coordinator
        if coord.lastFittedSize.height > 0,
           coord.lastSizeMarkdown == run.rawMarkdown,
           coord.lastSizeHugWidth == hugWidth,
           abs(coord.lastSizeWidth - maxWidth) < 0.5 {
            return coord.lastFittedSize
        }
        let fitted = uiView.sizeThatFits(CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
        let finalWidth: CGFloat
        if hugWidth {
            uiView.textContainer.size = CGSize(width: maxWidth, height: .greatestFiniteMagnitude)
            uiView.layoutManager.ensureLayout(for: uiView.textContainer)
            let usedWidth = ceil(uiView.layoutManager.usedRect(for: uiView.textContainer).width) + 2
            finalWidth = min(maxWidth, max(24, usedWidth))
        } else {
            finalWidth = maxWidth
        }
        let resolved = CGSize(width: finalWidth, height: ceil(max(18, fitted.height)))
        coord.lastSizeWidth = maxWidth
        coord.lastSizeMarkdown = run.rawMarkdown
        coord.lastSizeHugWidth = hugWidth
        coord.lastFittedSize = resolved
        return resolved
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SelectableMarkdownTextView
        var lastRenderedMarkdown: String = ""
        var lastSizeWidth: CGFloat = 0
        var lastSizeMarkdown: String = ""
        var lastSizeHugWidth: Bool = false
        var lastFittedSize: CGSize = .zero

        init(parent: SelectableMarkdownTextView) {
            self.parent = parent
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0 else { return nil }

            let copyMarkdownAction = UIAction(title: "复制") { [weak self] _ in
                guard let self else { return }
                let md = self.parent.run.markdownText(for: range)
                UIPasteboard.general.string = md
                AgentHubStyle.tapHaptic(.light)
                self.parent.onCopyFeedback("已复制选中内容")
            }

            let copyPlainAction = UIAction(title: "纯文本") { [weak self] _ in
                guard let self else { return }
                let plain = self.parent.run.plainText(for: range)
                UIPasteboard.general.string = plain
                AgentHubStyle.tapHaptic(.light)
                self.parent.onCopyFeedback("已复制纯文本")
            }

            let selectAllAction = UIAction(title: "全选") { [weak textView] _ in
                guard let textView else { return }
                textView.selectAll(nil)
                // Re-present edit menu above the full selection so the user can immediately tap 复制 / 纯文本 / 分享.
                DispatchQueue.main.async {
                    if let interaction = textView.interactions.compactMap({ $0 as? UIEditMenuInteraction }).first {
                        let anchor = CGPoint(x: textView.bounds.midX, y: max(12, min(textView.bounds.midY, 44)))
                        interaction.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: anchor))
                    }
                }
            }

            let shareAction = UIAction(title: "分享") { [weak self] _ in
                guard let self else { return }
                let md = self.parent.run.markdownText(for: range)
                let plain = self.parent.run.plainText(for: range)
                AgentHubStyle.tapHaptic(.light)
                self.parent.onShareSelection(md, plain)
            }

            // Strictly enforce requested order: 复制 -> 纯文本 -> 全选 -> 分享
            return UIMenu(children: [
                copyMarkdownAction,
                copyPlainAction,
                selectAllAction,
                shareAction
            ])
        }

        func textView(
            _ textView: UITextView,
            shouldInteractWith URL: URL,
            in characterRange: NSRange,
            interaction: UITextItemInteraction
        ) -> Bool {
            // Allow normal tap to open web links, while long-press stays free for text range selection.
            return interaction == .invokeDefaultAction
        }
    }
}

// MARK: - Complete Message Markdown View (Rich Text + Horizontally Scrollable Tables)

struct AgentMarkdownMessageView: View, Equatable {
    enum Tone: Equatable {
        case standard
        case onDark
    }

    let markdown: String
    let tone: Tone
    var hugWidth: Bool = false
    let onCopyFeedback: (String) -> Void
    let onShareSelection: (String, String) -> Void

    static func == (lhs: AgentMarkdownMessageView, rhs: AgentMarkdownMessageView) -> Bool {
        lhs.markdown == rhs.markdown && lhs.tone == rhs.tone && lhs.hugWidth == rhs.hugWidth
    }

    private var theme: AgentMarkdownTheme {
        tone == .onDark ? .onDark : .standard
    }

    var body: some View {
        let cachePrefix = tone == .onDark ? "D" : "S"
        let chunks = AgentMarkdownParser.parseChunks(markdown: markdown, theme: theme, cacheKeyPrefix: cachePrefix)
        let shouldHug = hugWidth && chunks.count == 1 && !chunks.contains(where: { if case .table = $0 { return true } else { return false } })
        VStack(alignment: .leading, spacing: 10) {
            ForEach(chunks) { chunk in
                switch chunk {
                case .richText(_, let run):
                    SelectableMarkdownTextView(
                        run: run,
                        selectionTintColor: theme.selectionTintColor,
                        hugWidth: shouldHug,
                        onCopyFeedback: onCopyFeedback,
                        onShareSelection: onShareSelection
                    )
                case .table(let table):
                    AgentMarkdownTableView(
                        table: table,
                        theme: theme,
                        onCopyFeedback: onCopyFeedback,
                        onShareSelection: onShareSelection
                    )
                }
            }
        }
        .frame(maxWidth: shouldHug ? nil : .infinity, alignment: .leading)
    }
}

private struct AgentMarkdownTableView: View {
    let table: MarkdownTableData
    let theme: AgentMarkdownTheme
    let onCopyFeedback: (String) -> Void
    let onShareSelection: (String, String) -> Void

    private func columnWidth(for colIndex: Int) -> CGFloat {
        let headerLen = colIndex < table.headers.count ? table.headers[colIndex].count : 0
        let maxRowLen = table.rows.map { colIndex < $0.count ? $0[colIndex].count : 0 }.max() ?? 0
        let peak = max(headerLen, maxRowLen)
        return CGFloat(min(220, max(88, peak * 11 + 24)))
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(table.headers.enumerated()), id: \.offset) { colIdx, header in
                        SelectableMarkdownTextView(
                            run: AgentMarkdownParser.renderInlineOnly(header, theme: theme, bold: true, fontSize: 13),
                            selectionTintColor: theme.selectionTintColor,
                            onCopyFeedback: onCopyFeedback,
                            onShareSelection: onShareSelection
                        )
                        .frame(width: columnWidth(for: colIdx), alignment: Alignment(horizontal: table.alignments[colIdx], vertical: .top))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        if colIdx + 1 < table.headers.count {
                            Rectangle().fill(theme.tableBorderColor).frame(width: 0.5)
                        }
                    }
                }
                .background(theme.tableHeaderBgColor)

                Rectangle().fill(theme.tableBorderColor).frame(height: 0.75)

                ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIdx, row in
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { colIdx, cell in
                            SelectableMarkdownTextView(
                                run: AgentMarkdownParser.renderInlineOnly(cell, theme: theme, bold: false, fontSize: 13),
                                selectionTintColor: theme.selectionTintColor,
                                onCopyFeedback: onCopyFeedback,
                                onShareSelection: onShareSelection
                            )
                            .frame(width: columnWidth(for: colIdx), alignment: Alignment(horizontal: table.alignments[colIdx], vertical: .top))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            if colIdx + 1 < row.count {
                                Rectangle().fill(theme.tableBorderColor).frame(width: 0.5)
                            }
                        }
                    }
                    .background(rowIdx % 2 == 1 ? theme.tableStripeBgColor : Color.clear)

                    if rowIdx + 1 < table.rows.count {
                        Rectangle().fill(theme.tableBorderColor.opacity(0.6)).frame(height: 0.5)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(theme.tableBorderColor, lineWidth: 0.75)
            }
        }
    }
}
