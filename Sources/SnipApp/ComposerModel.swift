import AppKit
import Foundation
import SnipCore

/// Unified strip item: captures, pasted images, and dropped/picked files share
/// one chronological order so adding a new snip never renumbers existing items,
/// and removing any item cleanly updates `#N` references in the chat box.
struct ComposerItem: Identifiable {
    enum Kind {
        case capture(SelectionContext)
        case image(data: Data, name: String)
        case text(filename: String, content: String)
    }

    let id = UUID()
    let kind: Kind
    var thumbnail: NSImage?

    var isImage: Bool {
        switch kind {
        case .capture, .image: return true
        case .text: return false
        }
    }

    var displayName: String {
        switch kind {
        case .capture(let ctx): return ctx.headline
        case .image(_, let name): return name
        case .text(let filename, _): return filename
        }
    }

    var captureContext: SelectionContext? {
        if case .capture(let ctx) = kind { return ctx }
        return nil
    }

    var sendItem: CascadeSendItem {
        switch kind {
        case .capture(let ctx): return .capture(ctx)
        case .image(let data, let name): return .image(data, name: name)
        case .text(let filename, let content): return .text(filename: filename, content: content)
        }
    }
}

@MainActor
final class ComposerModel: ObservableObject {
    @Published var items: [ComposerItem]
    @Published var draft: String
    @Published var errorBanner: String?
    @Published var focusTick: Int = 0
    @Published var highlightedItemID: UUID? = nil
    @Published var ocrTexts: [UUID: String] = [:]
    @Published var ocrTick: Int = 0
    @Published var newChatRequestTick: UInt64 = 0

    init(
        items: [ComposerItem],
        draft: String = "",
        errorBanner: String? = nil
    ) {
        self.items = items
        self.draft = draft
        self.errorBanner = errorBanner
        for item in items {
            if case .capture(let ctx) = item.kind, item.thumbnail == nil {
                loadThumbnail(for: item.id, path: ctx.imagePath)
            }
            scheduleOCR(for: item)
        }
    }

    func appendCapture(_ context: SelectionContext) {
        let item = ComposerItem(kind: .capture(context), thumbnail: nil)
        items.append(item)
        loadThumbnail(for: item.id, path: context.imagePath)
        scheduleOCR(for: item)
    }

    func appendImage(_ data: Data, name: String, thumbnail: NSImage?) {
        let item = ComposerItem(kind: .image(data: data, name: name), thumbnail: thumbnail)
        items.append(item)
        flashHighlight(for: item.id)
        scheduleOCR(for: item)
    }

    func appendText(filename: String, content: String) {
        let item = ComposerItem(kind: .text(filename: filename, content: content), thumbnail: nil)
        items.append(item)
        flashHighlight(for: item.id)
    }

    /// Removes the item with `id` and rewrites `#N` references in `draft`
    /// atomically so remaining items keep matching their `#N` numbers.
    func removeItem(id: UUID) {
        guard let removedOffset = items.firstIndex(where: { $0.id == id }) else { return }
        let mapping = DraftRefEditor.removalMapping(oldCount: items.count, removedOffset: removedOffset)

        items.remove(at: removedOffset)
        ocrTexts.removeValue(forKey: id)
        let updatedDraft = DraftRefEditor.rewriteImageReferences(in: draft, mapping: mapping)
        if updatedDraft != draft {
            draft = updatedDraft
        }
    }

    func makeMatcherInput(backend: CascadeBackend) -> SessionMatcher.QueryInput {
        var captures: [SessionMatcher.CaptureSignal] = []
        var attachmentNames: [String] = []
        var ocrList: [String] = []
        var textSnippets: [String] = []

        for item in items {
            switch item.kind {
            case .capture(let ctx):
                captures.append(SessionMatcher.CaptureSignal(
                    appName: ctx.appName,
                    bundleID: ctx.bundleID,
                    windowTitle: ctx.windowTitle
                ))
            case .image(_, let name):
                if name != "Pasted image" && name != "Pasted screenshot" {
                    attachmentNames.append(name)
                }
            case .text(let filename, let content):
                attachmentNames.append(filename)
                textSnippets.append(content)
            }
            if let ocr = ocrTexts[item.id], !ocr.isEmpty {
                ocrList.append(ocr)
            }
        }

        return SessionMatcher.QueryInput(
            backend: backend,
            captures: captures,
            attachmentNames: attachmentNames,
            ocrTexts: ocrList,
            textSnippets: textSnippets
        )
    }

    private func scheduleOCR(for item: ComposerItem) {
        let id = item.id
        switch item.kind {
        case .capture(let ctx):
            guard let path = ctx.imagePath else { return }
            // Skip OCR when window title / dedicated app metadata is already descriptive.
            guard SessionMatcher.needsOCRFallback(
                appName: ctx.appName,
                bundleID: ctx.bundleID,
                windowTitle: ctx.windowTitle
            ) else { return }
            Task { @MainActor [weak self] in
                let text = await SessionMatcher.recognizeText(fromImageAt: path)
                guard let self, self.items.contains(where: { $0.id == id }) else { return }
                if !text.isEmpty {
                    self.ocrTexts[id] = text
                    self.ocrTick &+= 1
                }
            }
        case .image(let data, let name):
            // Skip OCR when a dropped/picked image already has a descriptive filename.
            guard SessionMatcher.needsOCRFallback(imageName: name) else { return }
            Task { @MainActor [weak self] in
                let text = await SessionMatcher.recognizeText(fromPNGData: data)
                guard let self, self.items.contains(where: { $0.id == id }) else { return }
                if !text.isEmpty {
                    self.ocrTexts[id] = text
                    self.ocrTick &+= 1
                }
            }
        case .text:
            break
        }
    }

    func flashHighlight(for id: UUID) {
        highlightedItemID = id
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            if self?.highlightedItemID == id {
                self?.highlightedItemID = nil
            }
        }
    }

    private func loadThumbnail(for id: UUID, path: URL?) {
        guard let path else { return }
        Task.detached(priority: .userInitiated) {
            let thumbCG = ImageEncoding.makeThumbnailCGImage(at: path, maxPixelSize: 288)
            await MainActor.run { [weak self] in
                guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                if let thumbCG {
                    self.items[idx].thumbnail = NSImage(
                        cgImage: thumbCG,
                        size: NSSize(width: thumbCG.width, height: thumbCG.height)
                    )
                } else {
                    self.items[idx].thumbnail = NSImage(contentsOf: path)
                }
            }
        }
    }
}
