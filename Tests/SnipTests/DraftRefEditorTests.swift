import Foundation
import Testing
@testable import SnipCore

@Suite("DraftRefEditor")
struct DraftRefEditorTests {

    @Test("leadingRefNumber extracts valid leading #N lines and ignores prose")
    func leadingRefNumber() {
        #expect(DraftRefEditor.leadingRefNumber(of: "#1 fix this") == 1)
        #expect(DraftRefEditor.leadingRefNumber(of: "  #12\talign icon\n") == 12)
        #expect(DraftRefEditor.leadingRefNumber(of: "#3") == 3)
        #expect(DraftRefEditor.leadingRefNumber(of: "#0 invalid") == nil)
        #expect(DraftRefEditor.leadingRefNumber(of: "check #1 here") == nil)
        #expect(DraftRefEditor.leadingRefNumber(of: "#1abc") == nil)
        #expect(DraftRefEditor.leadingRefNumber(of: "##2 heading") == nil)
    }

    @Test("endOfExistingLine finds UTF-16 offset excluding trailing newlines")
    func endOfExistingLine() {
        let text = "#1 remove\n#2 change button\r\n#3 align"
        #expect(DraftRefEditor.endOfExistingLine(for: 1, in: text) == 9)
        #expect(DraftRefEditor.endOfExistingLine(for: 2, in: text) == 26)
        #expect(DraftRefEditor.endOfExistingLine(for: 3, in: text) == (text as NSString).length)
        #expect(DraftRefEditor.endOfExistingLine(for: 4, in: text) == nil)
    }

    @Test("sortedListInsertion keeps #N lines ordered regardless of click sequence")
    func sortedListInsertionOrdering() {
        let text = "#1 first\n#3 third"
        let plan = DraftRefEditor.sortedListInsertion(
            for: 2,
            in: text,
            cursorLocation: (text as NSString).length
        )
        #expect(plan == DraftRefEditor.InsertionPlan(insertOffset: 9, insertion: "#2 \n", cursorOffset: 12))

        let mutable = NSMutableString(string: text)
        mutable.insert(plan!.insertion, at: plan!.insertOffset)
        #expect(mutable as String == "#1 first\n#2 \n#3 third")
    }

    @Test("sortedListInsertion appends at end with or without trailing newline")
    func sortedListInsertionAppend() {
        let noNewline = "#1 a\n#2 b"
        let plan1 = DraftRefEditor.sortedListInsertion(for: 4, in: noNewline, cursorLocation: 9)
        #expect(plan1 == DraftRefEditor.InsertionPlan(insertOffset: 9, insertion: "\n#4 ", cursorOffset: 13))

        let withNewline = "#1 a\n#2 b\n"
        let plan2 = DraftRefEditor.sortedListInsertion(for: 4, in: withNewline, cursorLocation: 10)
        #expect(plan2 == DraftRefEditor.InsertionPlan(insertOffset: 10, insertion: "#4 ", cursorOffset: 13))
    }

    @Test("sortedListInsertion backs off on plain prose lines or drafts without list refs")
    func sortedListInsertionProseGuard() {
        let proseOnly = "please compare these two screens"
        #expect(DraftRefEditor.sortedListInsertion(for: 1, in: proseOnly, cursorLocation: 10) == nil)

        let mixed = "#1 header\nplease compare here"
        #expect(DraftRefEditor.sortedListInsertion(for: 2, in: mixed, cursorLocation: 20) == nil)
    }

    @Test("inlineInsertion adds smart spacing around words, brackets, and punctuation")
    func inlineInsertionSpacing() {
        #expect(DraftRefEditor.inlineInsertion(for: 1, in: "", range: NSRange(location: 0, length: 0)) == "#1 ")
        #expect(DraftRefEditor.inlineInsertion(for: 2, in: "checkthis", range: NSRange(location: 5, length: 0)) == " #2 ")
        #expect(DraftRefEditor.inlineInsertion(for: 2, in: "see ()", range: NSRange(location: 5, length: 0)) == "#2")
        #expect(DraftRefEditor.inlineInsertion(for: 2, in: "compare, please", range: NSRange(location: 7, length: 0)) == " #2")
        #expect(DraftRefEditor.inlineInsertion(for: 2, in: "look at ", range: NSRange(location: 8, length: 0)) == "#2 ")
    }

    @Test("removalMapping builds 1-based atomic map and guards out-of-bounds")
    func removalMapping() {
        let map = DraftRefEditor.removalMapping(oldCount: 4, removedOffset: 1)
        #expect(map[1] == .some(1))
        #expect(map[2] == .some(nil))
        #expect(map[3] == .some(2))
        #expect(map[4] == .some(3))
        #expect(DraftRefEditor.removalMapping(oldCount: 0, removedOffset: 0).isEmpty)
        #expect(DraftRefEditor.removalMapping(oldCount: 2, removedOffset: 5).isEmpty)
    }

    @Test("rewriteImageReferences shifts numbers atomically without cascading")
    func rewriteAtomicShift() {
        let draft = "#1 first\n#2 second\n#3 third"
        let map = DraftRefEditor.removalMapping(oldCount: 3, removedOffset: 0)
        let rewritten = DraftRefEditor.rewriteImageReferences(in: draft, mapping: map)
        #expect(rewritten == "first\n#1 second\n#2 third")
    }

    @Test("rewriteImageReferences strips standalone removed line cleanly including last line")
    func rewriteStandaloneLines() {
        let middle = "#1 keep\n#2 \n#3 keep too"
        let midMap = DraftRefEditor.removalMapping(oldCount: 3, removedOffset: 1)
        #expect(DraftRefEditor.rewriteImageReferences(in: middle, mapping: midMap) == "#1 keep\n#2 keep too")

        let trailing = "#1 keep\n#2"
        let endMap = DraftRefEditor.removalMapping(oldCount: 2, removedOffset: 1)
        #expect(DraftRefEditor.rewriteImageReferences(in: trailing, mapping: endMap) == "#1 keep")
    }

    @Test("rewriteImageReferences cleans inline removed tokens and ignores non-ref hashes")
    func rewriteInlineAndNonRefs() {
        let draft = "compare #1 with #2 and #3 (keep foo#2 and ##2 and #2bar)"
        let map = DraftRefEditor.removalMapping(oldCount: 3, removedOffset: 1)
        let rewritten = DraftRefEditor.rewriteImageReferences(in: draft, mapping: map)
        #expect(rewritten == "compare #1 with and #2 (keep foo#2 and ##2 and #2bar)")
    }
}
