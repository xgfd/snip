import Foundation

public struct PreparedMediaItem: Encodable, Equatable, Sendable {
    public let mimeType: String
    public let inlineData: String
    public let description: String

    public init(mimeType: String, inlineData: String, description: String) {
        self.mimeType = mimeType
        self.inlineData = inlineData
        self.description = description
    }
}

public struct PreparedPayload: Equatable, Sendable {
    public let mediaItems: [PreparedMediaItem]
    public let finalPrompt: String
    public let suggestedTitle: String

    public init(mediaItems: [PreparedMediaItem], finalPrompt: String, suggestedTitle: String) {
        self.mediaItems = mediaItems
        self.finalPrompt = finalPrompt
        self.suggestedTitle = suggestedTitle
    }
}

/// Builds the multimodal ConnectRPC message payload and conversation title
/// from composer items and user prompt text.
public enum PayloadBuilder {

    public static func prepare(items: [CascadeSendItem], prompt: String) -> PreparedPayload? {
        var mediaItems: [PreparedMediaItem] = []
        var textBlocks: [String] = []
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let totalItems = items.count
        let hasExplicitRef = (1...max(totalItems, 1)).contains { trimmedPrompt.contains("#\($0)") }
        let numbered = totalItems > 1 || hasExplicitRef

        var firstCaptureHeadline: String? = nil
        var firstAttachmentName: String? = nil
        var captureCount = 0
        var imageCount = 0

        for (offset, item) in items.enumerated() {
            let idx = offset + 1
            switch item {
            case .capture(let context):
                captureCount += 1
                imageCount += 1
                if firstCaptureHeadline == nil { firstCaptureHeadline = context.headline }
                if let path = context.imagePath, let png = try? Data(contentsOf: path) {
                    let desc = numbered ? "snip_\(idx)_\(path.lastPathComponent)" : path.lastPathComponent
                    mediaItems.append(PreparedMediaItem(
                        mimeType: "image/png",
                        inlineData: png.base64EncodedString(),
                        description: desc
                    ))
                }
                textBlocks.append(context.markdown(index: numbered ? idx : nil))
            case .image(let data, let name):
                imageCount += 1
                if firstAttachmentName == nil { firstAttachmentName = name }
                mediaItems.append(PreparedMediaItem(
                    mimeType: "image/png",
                    inlineData: data.base64EncodedString(),
                    description: numbered ? "attachment_\(idx).png" : "attachment.png"
                ))
                if numbered {
                    textBlocks.append("<snip-attachment index=\"#\(idx)\">\nimage: attached as #\(idx)\n</snip-attachment>")
                }
            case .text(let filename, let content):
                if firstAttachmentName == nil { firstAttachmentName = filename }
                let header = numbered ? "#\(idx) `\(filename)`" : "`\(filename)`"
                textBlocks.append("\(header):\n```\n\(content)\n```")
            }
        }

        guard !mediaItems.isEmpty || !textBlocks.isEmpty || !trimmedPrompt.isEmpty else { return nil }

        let allScreenshots = (captureCount == totalItems && totalItems > 0)
        let allImages = (imageCount == totalItems && totalItems > 0)
        let singularNoun = allScreenshots ? "screenshot" : (allImages ? "image" : "attachment")
        let pluralNoun = allScreenshots ? "screenshots" : (allImages ? "images" : "attachments")

        let defaultQuestion = totalItems > 1
            ? "Please inspect these \(totalItems) \(pluralNoun)."
            : "Please inspect this \(singularNoun)."
        let question = trimmedPrompt.isEmpty ? defaultQuestion : trimmedPrompt
        let finalPrompt = (textBlocks + [question]).joined(separator: "\n\n")

        let fallbackTitle: String
        if totalItems > 1 {
            fallbackTitle = "\(totalItems) \(allScreenshots ? "Screenshots" : (allImages ? "Images" : "Attachments"))"
        } else {
            fallbackTitle = firstCaptureHeadline ?? firstAttachmentName ?? "Attachment"
        }
        let suggestedTitle = makeConversationTitle(prompt: trimmedPrompt, fallback: fallbackTitle)

        return PreparedPayload(mediaItems: mediaItems, finalPrompt: finalPrompt, suggestedTitle: suggestedTitle)
    }

    public static func makeConversationTitle(prompt: String, fallback: String) -> String {
        let src = prompt.isEmpty ? "Snip · \(fallback)" : prompt
        let singleLine = src
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= 48 { return singleLine }
        return String(singleLine.prefix(45)) + "…"
    }
}
