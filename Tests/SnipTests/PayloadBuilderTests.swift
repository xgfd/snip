import Foundation
import Testing
@testable import SnipCore

@Suite("PayloadBuilder")
struct PayloadBuilderTests {

    @Test("text-only attachment with empty prompt builds valid payload instead of dropping")
    func textOnlyAttachmentEmptyPrompt() throws {
        let payload = try #require(PayloadBuilder.prepare(
            items: [.text(filename: "crash.log", content: "fatal error: index out of range")],
            prompt: ""
        ))
        #expect(payload.mediaItems.isEmpty)
        #expect(payload.finalPrompt.contains("`crash.log`:"))
        #expect(payload.finalPrompt.contains("fatal error: index out of range"))
        #expect(payload.finalPrompt.contains("Please inspect this attachment."))
        #expect(payload.suggestedTitle == "Snip · crash.log")
    }

    @Test("returns nil when no items and blank prompt")
    func emptyReturnsNil() {
        #expect(PayloadBuilder.prepare(items: [], prompt: "   \n ") == nil)
    }

    @Test("mixed attachments enable 1-based numbering and encode PNG bytes")
    func mixedNumberedAttachments() throws {
        let tmpPNG = FileManager.default.temporaryDirectory
            .appendingPathComponent("payload-test-\(UUID().uuidString).png")
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        try fakePNG.write(to: tmpPNG)
        defer { try? FileManager.default.removeItem(at: tmpPNG) }

        let cap = SelectionContext(
            kind: .region,
            rect: CGRect(x: 0, y: 0, width: 200, height: 100),
            appName: "Google Chrome",
            windowTitle: "Dashboard",
            imagePath: tmpPNG
        )
        let pasted = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x03])

        let payload = try #require(PayloadBuilder.prepare(
            items: [
                .capture(cap),
                .image(pasted, name: "Pasted image"),
                .text(filename: "diff.patch", content: "+hello"),
            ],
            prompt: "#1 fix header\n#2 compare\n#3 apply"
        ))

        #expect(payload.mediaItems.count == 2)
        #expect(payload.mediaItems[0].inlineData == fakePNG.base64EncodedString())
        #expect(payload.mediaItems[0].description.hasPrefix("snip_1_"))
        #expect(payload.mediaItems[1].description == "attachment_2.png")
        #expect(payload.finalPrompt.contains("<snip-selection index=\"1\">"))
        #expect(payload.finalPrompt.contains("<snip-attachment index=\"#2\">"))
        #expect(payload.finalPrompt.contains("#3 `diff.patch`:"))
        #expect(payload.suggestedTitle == "#1 fix header #2 compare #3 apply")
    }

    @Test("makeConversationTitle collapses newlines and truncates past 48 chars")
    func conversationTitleFormatting() {
        let long = "Line one\n" + String(repeating: "a", count: 60)
        let title = PayloadBuilder.makeConversationTitle(prompt: long, fallback: "Fallback")
        #expect(!title.contains("\n"))
        #expect(title.count == 46) // 45 chars + "…"
        #expect(title.hasSuffix("…"))
    }
}
