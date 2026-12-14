import Foundation

/// Pure string/offset helpers for managing `#1`, `#2`, ... attachment references
/// inside the composer draft (atomic renumbering on item removal, sorted list
/// insertion, cursor jump to existing lines, and inline spacing).
public enum DraftRefEditor {

    public struct InsertionPlan: Equatable, Sendable {
        public let insertOffset: Int
        public let insertion: String
        public let cursorOffset: Int

        public init(insertOffset: Int, insertion: String, cursorOffset: Int) {
            self.insertOffset = insertOffset
            self.insertion = insertion
            self.cursorOffset = cursorOffset
        }
    }

    private static let leadingRefRegex = try! NSRegularExpression(pattern: #"^[ \t]*#([1-9]\d*)(?:\s|$)"#)
    private static let anyRefRegex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_#])#([1-9]\d*)(?![A-Za-z0-9_])"#)

    /// Extracts the leading `#<digits>` reference number if a line starts with one
    /// (e.g. `#2 fix this` -> `2`), or nil for ordinary prose/continuation lines.
    public static func leadingRefNumber(of line: String) -> Int? {
        let ns = line as NSString
        guard let m = leadingRefRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              m.range(at: 1).location != NSNotFound else {
            return nil
        }
        return Int(ns.substring(with: m.range(at: 1)))
    }

    /// Finds the UTF-16 offset at the end of an existing line starting with `#<index>`
    /// (excluding any trailing newline), so clicking `#1` again jumps back to that line.
    public static func endOfExistingLine(for index: Int, in text: String) -> Int? {
        let nsText = text as NSString
        guard nsText.length > 0 else { return nil }
        var offset = 0
        while offset < nsText.length {
            let lineRange = nsText.lineRange(for: NSRange(location: offset, length: 0))
            let lineStr = nsText.substring(with: lineRange)
            if leadingRefNumber(of: lineStr) == index {
                var end = lineRange.location + lineRange.length
                while end > lineRange.location {
                    let ch = nsText.character(at: end - 1)
                    if ch == 0x0A || ch == 0x0D { end -= 1 } else { break }
                }
                return end
            }
            if lineRange.length == 0 { break }
            offset = lineRange.location + lineRange.length
        }
        return nil
    }

    /// When the composer is in per-image `#N` list mode, computes where to insert
    /// a new `#<index> ` line so `#N` lines stay sorted in ascending numeric order
    /// (right before the first line with `#M` where `M > index`, or at the end).
    public static func sortedListInsertion(
        for index: Int,
        in text: String,
        cursorLocation: Int
    ) -> InsertionPlan? {
        let nsText = text as NSString
        guard nsText.length > 0 else { return nil }

        var hasAnyRefLine = false
        var firstGreaterLineStart: Int? = nil
        var offset = 0
        while offset < nsText.length {
            let lineRange = nsText.lineRange(for: NSRange(location: offset, length: 0))
            let lineStr = nsText.substring(with: lineRange)
            if let num = leadingRefNumber(of: lineStr) {
                hasAnyRefLine = true
                if firstGreaterLineStart == nil && num > index {
                    firstGreaterLineStart = lineRange.location
                }
            }
            if lineRange.length == 0 { break }
            offset = lineRange.location + lineRange.length
        }
        guard hasAnyRefLine else { return nil }

        // Only insert as a sorted list line when the cursor is on a `#M` line
        // or an empty line (not mid-sentence on a plain prose line).
        let clampedCursor = min(max(cursorLocation, 0), nsText.length)
        let currentLineRange: NSRange
        if clampedCursor == nsText.length && text.hasSuffix("\n") {
            currentLineRange = NSRange(location: clampedCursor, length: 0)
        } else {
            currentLineRange = nsText.lineRange(for: NSRange(location: clampedCursor, length: 0))
        }
        let currentLine = nsText.substring(with: currentLineRange)
        let cursorOnEmptyOrRefLine = currentLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || leadingRefNumber(of: currentLine) != nil
        guard cursorOnEmptyOrRefLine else { return nil }

        let prefix = "#\(index) "
        let prefixLen = (prefix as NSString).length
        if let beforeLoc = firstGreaterLineStart {
            return InsertionPlan(insertOffset: beforeLoc, insertion: prefix + "\n", cursorOffset: beforeLoc + prefixLen)
        }
        if text.hasSuffix("\n") {
            return InsertionPlan(insertOffset: nsText.length, insertion: prefix, cursorOffset: nsText.length + prefixLen)
        }
        return InsertionPlan(insertOffset: nsText.length, insertion: "\n" + prefix, cursorOffset: nsText.length + 1 + prefixLen)
    }

    /// Formats an inline `#<index>` insertion with smart leading/trailing spaces
    /// around the UTF-16 `range` in `text`.
    public static func inlineInsertion(for index: Int, in text: String, range: NSRange) -> String {
        let nsText = text as NSString
        let rawRef = "#\(index)"

        let needsLeadingSpace: Bool
        if range.location > 0 && range.location <= nsText.length {
            let prev = nsText.substring(with: NSRange(location: range.location - 1, length: 1))
            needsLeadingSpace = prev.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
                && prev != "(" && prev != "["
        } else {
            needsLeadingSpace = false
        }

        let endLoc = range.location + range.length
        let needsTrailingSpace: Bool
        if endLoc < nsText.length {
            let next = nsText.substring(with: NSRange(location: endLoc, length: 1))
            needsTrailingSpace = next.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
                && ![",", ".", ")", "]", ":", ";", "!", "?"].contains(next)
        } else {
            needsTrailingSpace = true
        }

        return (needsLeadingSpace ? " " : "") + rawRef + (needsTrailingSpace ? " " : "")
    }

    /// Single-pass regex rewriter for `#1`, `#2`, ... references.
    /// - Shifted numbers (`#3` -> `#2`) are rewritten atomically with no cascade.
    /// - Deleted numbers (`#removed`) strip their standalone empty line if the
    ///   line had no other text, or remove the stale `#removed` token inline.
    public static func rewriteImageReferences(in text: String, mapping: [Int: Int?]) -> String {
        guard !text.isEmpty, !mapping.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        let fullRange = NSRange(location: 0, length: mutable.length)
        let matches = anyRefRegex.matches(in: text, range: fullRange)
        guard !matches.isEmpty else { return text }

        for match in matches.reversed() {
            let numRange = match.range(at: 1)
            guard numRange.location != NSNotFound,
                  let oldNum = Int(mutable.substring(with: numRange)),
                  let mapped = mapping[oldNum] else {
                continue
            }

            if let newNum = mapped {
                if newNum != oldNum {
                    mutable.replaceCharacters(in: match.range, with: "#\(newNum)")
                }
            } else {
                let lineRange = mutable.lineRange(for: match.range)
                let lineStr = mutable.substring(with: lineRange)
                let trimmedLine = lineStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedLine == "#\(oldNum)" {
                    var deleteRange = lineRange
                    if deleteRange.location + deleteRange.length == mutable.length,
                       !lineStr.hasSuffix("\n"),
                       deleteRange.location > 0,
                       mutable.character(at: deleteRange.location - 1) == 0x0A {
                        deleteRange.location -= 1
                        deleteRange.length += 1
                    }
                    mutable.deleteCharacters(in: deleteRange)
                } else {
                    var del = match.range
                    let afterLoc = del.location + del.length
                    if afterLoc < mutable.length, mutable.character(at: afterLoc) == 0x20 {
                        del.length += 1
                    } else if del.location > 0, mutable.character(at: del.location - 1) == 0x20 {
                        del.location -= 1
                        del.length += 1
                    }
                    mutable.deleteCharacters(in: del)
                }
            }
        }
        return mutable as String
    }

    /// Builds the atomic 1-based `#N` renumbering map when removing the item at `removedOffset`.
    public static func removalMapping(oldCount: Int, removedOffset: Int) -> [Int: Int?] {
        guard oldCount > 0, removedOffset >= 0, removedOffset < oldCount else { return [:] }
        let removedNumber = removedOffset + 1
        var mapping: [Int: Int?] = [:]
        for oldNum in 1...oldCount {
            if oldNum < removedNumber {
                mapping[oldNum] = oldNum
            } else if oldNum == removedNumber {
                mapping[oldNum] = .some(nil)
            } else {
                mapping[oldNum] = oldNum - 1
            }
        }
        return mapping
    }
}
