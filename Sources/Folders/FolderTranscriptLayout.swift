// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneMobile

/// Locally recognize conversation exports before offering their bytes to a journal.
nonisolated enum FolderTranscriptLayout {
    static let structured: Set<String> = ["json", "csv", "tsv", "html"]
    static let maxBytes = 32 * 1024 * 1024

    private struct CompiledRegex: @unchecked Sendable {
        let expression: NSRegularExpression?

        init(_ pattern: String) {
            self.expression = try? NSRegularExpression(pattern: pattern)
        }
    }

    private static let maxNamedExportLines = 200_000
    private static let discordBorder = String(repeating: "=", count: 62)
    private static let otterFooter = "Transcribed by https://otter.ai"
    private static let roleNames: Set<String> = [
        "user", "assistant", "human", "system", "chatgpt", "claude", "gemini",
    ]
    private static let roleMarkers = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "*"))

    private static let timestampRegex = CompiledRegex(
        #"^[\u200e\u200f]?(?:\d\d:\d\d:\d\d From [^\r\n:]{1,100} *:|\[\d{1,4}[-/\.]\d{1,2}[-/\.]\d{1,4},?\s+\d{1,2}:\d\d(?::\d\d)?(?:\s*[AP]M)?\]\s+[^:\r\n]{1,60}:|\d{1,2}[/\.]\d{1,2}[/\.]\d{2,4},?\s+\d{1,2}:\d\d(?:\s*[AP]M)? - [^:\r\n]{1,60}:|\d{4}-\d\d-\d\d \d\d:\d\d [^:\r\n]{1,60}:|\[\d\d:\d\d:\d\d\.\d{3} --> \d\d:\d\d:\d\d\.\d{3}\])"#
    )
    private static let otterClockRegex = CompiledRegex(
        #"^(?:[^:]{1,60}?\s{2,})?[0-9]{1,3}:[0-5][0-9](?::[0-5][0-9])?$"#
    )
    private static let ircLineRegex = CompiledRegex(
        #"^[0-9]{2}:[0-9]{2}(?::[0-9]{2})?\s+<[ @+%~&]?([^>]{1,40})>\s+\S"#
    )
    private static let ircSystemRegex = CompiledRegex(
        #"^[0-9]{2}:[0-9]{2} -!-"#
    )

    static func recognize(_ ext: String, data: Data?) -> StructuredExport {
        if structured.contains(ext), let data, data.count <= maxBytes {
            return StructuredExport.recognize(ext, data: data)
        }
        return recognizesText(ext, data: data) ? .transcript : .noMatch
    }

    private static func recognizesText(_ ext: String, data: Data?) -> Bool {
        if ext == "vtt" || ext == "srt" { return true }
        guard let data, data.count <= maxBytes else { return false }
        guard var text = String(data: data, encoding: .utf8), !text.contains("\0") else { return false }
        if text.first == "\u{feff}" { text.removeFirst() }
        switch ext {
        case "txt", "md", "markdown", "log":
            if namedTextExport(text) { return true }
            var speakers = Set<String>()
            var checkedLines = 0
            Self.forEachNonEmptyLine(in: text) { line in
                checkedLines += 1
                if let colon = line.firstIndex(of: ":") {
                    let name = line[..<colon].trimmingCharacters(in: Self.roleMarkers).lowercased()
                    if Self.roleNames.contains(name),
                       !line[line.index(after: colon)...].trimmingCharacters(in: Self.roleMarkers).isEmpty
                    {
                        speakers.insert(name)
                        if speakers.count >= 2 { return false }
                    }
                }
                return checkedLines < 256
            }
            if speakers.count >= 2 { return true }

            // Distinguish timestamped chat exports from ordinary notes with section labels.
            guard let regex = Self.timestampRegex.expression else { return false }
            var matches = 0
            Self.forEachNonEmptyLine(in: text) { line in
                guard Self.mayStartWithTimestamp(line) else { return true }
                let lineString = String(line)
                if regex.firstMatch(in: lineString, range: NSRange(lineString.startIndex..., in: lineString)) != nil {
                    matches += 1
                    if matches >= 2 { return false }
                }
                return true
            }
            return matches >= 2
        default:
            return false
        }
    }

    private static func namedTextExport(_ text: String) -> Bool {
        let hasBorder = text.contains(Self.discordBorder)
        let hasFooter = text.contains(Self.otterFooter)
        let hasIRC = text.contains(" <")
        guard hasBorder || hasFooter || hasIRC else { return false }

        if hasBorder || hasFooter {
            if let lines = Self.trimmedNonEmptyLines(text),
               lines.count >= 3,
               lines.count <= Self.maxNamedExportLines
            {
                if hasBorder, Self.isDiscordExport(lines) { return true }
                if hasFooter, Self.isOtterExport(lines) { return true }
            }
        }
        if hasIRC, Self.isIRCExport(text) { return true }
        return false
    }

    private static func isDiscordExport(_ lines: [String]) -> Bool {
        guard lines.count >= 9,
              lines.first == Self.discordBorder,
              lines[1].hasPrefix("Guild: "),
              lines[2].hasPrefix("Channel: "),
              lines.last == Self.discordBorder,
              lines[lines.count - 3] == Self.discordBorder,
              lines[lines.count - 2].hasPrefix("Exported "),
              lines[lines.count - 2].hasSuffix(" message(s)")
        else { return false }
        return lines[3..<(lines.count - 3)].contains { $0.hasPrefix("[") && $0.contains("] ") }
    }

    private static func isOtterExport(_ lines: [String]) -> Bool {
        guard lines.last == Self.otterFooter,
              let clockRegex = Self.otterClockRegex.expression
        else { return false }
        var turns = 0
        var hasBody = false
        for line in lines.dropLast() {
            if clockRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                guard turns == 0 || hasBody else { return false }
                turns += 1
                hasBody = false
            } else {
                guard turns > 0 else { return false }
                hasBody = true
            }
        }
        return turns >= 2 && hasBody
    }

    private static func isIRCExport(_ text: String) -> Bool {
        guard let ircRegex = Self.ircLineRegex.expression,
              let systemRegex = Self.ircSystemRegex.expression
        else { return false }
        var speakers = Set<String>()
        var turns = 0
        var nonEmptyLines = 0
        var valid = true
        Self.forEachNonEmptyLine(in: text) { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return true }
            nonEmptyLines += 1
            if nonEmptyLines > Self.maxNamedExportLines {
                valid = false
                return false
            }
            let range = NSRange(line.startIndex..., in: line)
            if let match = ircRegex.firstMatch(in: line, range: range),
               let speaker = Range(match.range(at: 1), in: line)
            {
                speakers.insert(line[speaker].lowercased())
                turns += 1
            } else if !line.hasPrefix("--- "),
                      systemRegex.firstMatch(in: line, range: range) == nil
            {
                valid = false
                return false
            }
            return true
        }
        return valid && nonEmptyLines >= 3 && turns >= 3 && speakers.count >= 2
    }

    private static func trimmedNonEmptyLines(_ text: String) -> [String]? {
        var lines: [String] = []
        var exceeded = false
        Self.forEachNonEmptyLine(in: text) { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                if lines.count == Self.maxNamedExportLines {
                    exceeded = true
                    return false
                }
                lines.append(trimmed)
            }
            return true
        }
        return exceeded ? nil : lines
    }

    private static func mayStartWithTimestamp(_ line: Substring) -> Bool {
        for scalar in line.unicodeScalars {
            let value = scalar.value
            if value == 0x200E || value == 0x200F || value == 0xFEFF {
                continue
            }
            return value == 0x5B || (value >= 0x30 && value <= 0x39)
        }
        return false
    }

    /// Iterates non-empty lines lazily matching `text.split(whereSeparator: \.isNewline)`
    /// (skips empty `""` segments between newlines while preserving whitespace-only lines).
    private static func forEachNonEmptyLine(in text: String, _ body: (Substring) -> Bool) {
        let utf8 = text.utf8
        var lineStart = utf8.startIndex
        var idx = utf8.startIndex
        while idx < utf8.endIndex {
            let byte = utf8[idx]
            let nextIdx: String.Index
            if byte == 0x0A || byte == 0x0B || byte == 0x0C {
                nextIdx = utf8.index(after: idx)
            } else if byte == 0x0D {
                let afterCR = utf8.index(after: idx)
                if afterCR < utf8.endIndex, utf8[afterCR] == 0x0A {
                    nextIdx = utf8.index(after: afterCR)
                } else {
                    nextIdx = afterCR
                }
            } else if byte == 0xC2 {
                let b1 = utf8.index(after: idx)
                if b1 < utf8.endIndex, utf8[b1] == 0x85 {
                    nextIdx = utf8.index(after: b1)
                } else {
                    idx = utf8.index(after: idx)
                    continue
                }
            } else if byte == 0xE2 {
                let b1 = utf8.index(after: idx)
                if b1 < utf8.endIndex, utf8[b1] == 0x80 {
                    let b2 = utf8.index(after: b1)
                    if b2 < utf8.endIndex, utf8[b2] == 0xA8 || utf8[b2] == 0xA9 {
                        nextIdx = utf8.index(after: b2)
                    } else {
                        idx = utf8.index(after: idx)
                        continue
                    }
                } else {
                    idx = utf8.index(after: idx)
                    continue
                }
            } else {
                idx = utf8.index(after: idx)
                continue
            }
            if lineStart < idx {
                if !body(text[lineStart..<idx]) { return }
            }
            lineStart = nextIdx
            idx = nextIdx
        }
        if lineStart < utf8.endIndex {
            _ = body(text[lineStart..<utf8.endIndex])
        }
    }
}
