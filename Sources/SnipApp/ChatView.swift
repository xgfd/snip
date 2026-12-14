import AppKit
import SnipCore
import SwiftUI
import UniformTypeIdentifiers

private struct BannerHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct ChatView: View {

    @ObservedObject var model: ComposerModel
    let initialTarget: CascadeSendTarget?
    var onAddSnip: () -> Void
    var onInsertRef: (Int) -> Void
    var onComposerHeightChange: (CGFloat) -> Void
    var onBannerHeightChange: @MainActor @Sendable (CGFloat) -> Void = { _ in }
    var onClose: (Bool) -> Void

    @State private var backend: CascadeBackend
    @State private var dropTargeted: Bool = false
    @State private var hoveredItemID: UUID? = nil
    @State private var hoveringAddSnip: Bool = false
    @State private var dictationBaseDraft: String = ""

    @State private var target: CascadeSendTarget
    @State private var userManuallyPickedTarget: Bool
    @State private var isAutoSelectedTarget: Bool = false
    @State private var autoMatchReason: String? = nil
    @State private var matchTask: Task<Void, Never>? = nil
    @State private var refreshTask: Task<Void, Never>? = nil
    @State private var contextTask: Task<Void, Never>? = nil
    @State private var agyActiveTitle: String? = nil
    @State private var agyHasDirectRPC: Bool = true
    @State private var sessions: [CascadeSession] = []
    @State private var sessionContexts: [String: SessionContext] = [:]
    @State private var loadingSessions: Bool = false
    @State private var sessionError: String? = nil
    @State private var connectionWarning: BackendConnectionWarning? = nil
    @StateObject private var dictation = Dictation()

    init(
        model: ComposerModel,
        initialBackend: CascadeBackend? = nil,
        initialTarget: CascadeSendTarget? = nil,
        initialManualTarget: Bool = false,
        onAddSnip: @escaping () -> Void,
        onInsertRef: @escaping (Int) -> Void,
        onComposerHeightChange: @escaping (CGFloat) -> Void,
        onBannerHeightChange: @escaping @MainActor @Sendable (CGFloat) -> Void = { _ in },
        onClose: @escaping (Bool) -> Void
    ) {
        self.model = model
        self.initialTarget = initialTarget
        self.onAddSnip = onAddSnip
        self.onInsertRef = onInsertRef
        self.onComposerHeightChange = onComposerHeightChange
        self.onBannerHeightChange = onBannerHeightChange
        self.onClose = onClose
        let resolvedBackend = initialBackend ?? CascadeClient.backend
        let resolvedProvider = BackendRegistry.provider(for: resolvedBackend)
        let defaultTarget: CascadeSendTarget = resolvedProvider.defaultTargetWhenUnmatched
        _backend = State(initialValue: resolvedBackend)
        _target = State(initialValue: initialTarget ?? defaultTarget)
        _userManuallyPickedTarget = State(initialValue: initialManualTarget)
        let initialWarning: BackendConnectionWarning? =
            resolvedProvider.showsConnectionWarnings
            ? resolvedProvider.connectionWarning
            : nil
        _connectionWarning = State(initialValue: initialWarning)
    }

    private var displayedConnectionWarning: BackendConnectionWarning? {
        let provider = activeProvider
        guard provider.showsConnectionWarnings else { return nil }
        if let warning = connectionWarning {
            return warning
        }
        if let err = sessionError, !err.isEmpty {
            return BackendConnectionWarning(
                summary: err,
                detail: nil,
                isExpired: provider.unconfiguredErrorMessage == nil,
                shouldNotifyUser: false
            )
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            capturesStrip
            VStack(spacing: 0) {
                if let errorBanner = model.errorBanner, !errorBanner.isEmpty {
                    errorRow(errorBanner)
                } else if let warning = displayedConnectionWarning {
                    connectionWarningRow(warning)
                }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: BannerHeightKey.self, value: proxy.size.height)
                }
            )
            .onPreferenceChange(BannerHeightKey.self) { [onBannerHeightChange] height in
                Task { @MainActor in
                    onBannerHeightChange(height)
                }
            }
            Divider()
            targetBar
            Divider()
            composer
        }
        .frame(minWidth: 380, minHeight: 172)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(dropTargeted ? 0.8 : 0), lineWidth: 2)
                .padding(2)
        )
        .onAppear {
            let provider = activeProvider
            agyActiveTitle = provider.activeWindowTitle()
            if initialTarget == nil {
                userManuallyPickedTarget = false
                isAutoSelectedTarget = false
                autoMatchReason = nil
                target = provider.defaultTargetWhenUnmatched
            }
            if !provider.isDesktopPasteOnly {
                refreshSessions()
            }
        }
        .onChange(of: backend) {
            CascadeClient.backend = backend
            let provider = activeProvider
            matchTask?.cancel()
            matchTask = nil
            refreshTask?.cancel()
            refreshTask = nil
            contextTask?.cancel()
            contextTask = nil
            userManuallyPickedTarget = false
            isAutoSelectedTarget = false
            autoMatchReason = nil
            agyActiveTitle = provider.activeWindowTitle()
            target = provider.defaultTargetWhenUnmatched
            sessions = []
            sessionError = nil
            connectionWarning = provider.showsConnectionWarnings
                ? provider.connectionWarning
                : nil
            loadingSessions = false
            if provider.isDesktopPasteOnly {
                sessionContexts = [:]
            } else {
                sessionContexts = CascadeClient.cachedSessionContexts(for: backend)
                refreshSessions()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .snipBackendStatusDidChange)) { _ in
            let provider = activeProvider
            guard provider.showsConnectionWarnings else { return }
            let hadWarning = (connectionWarning != nil || sessionError != nil)
            let next = provider.connectionWarning
            connectionWarning = next
            if next == nil && hadWarning && !loadingSessions && sessions.isEmpty {
                refreshSessions(forceSessions: true, forceContexts: true)
            }
        }
        .onChange(of: model.items.count) { _, newCount in
            if newCount == 0 {
                onClose(true)
            } else {
                scheduleAutoMatch(delayMs: 0)
            }
        }
        .onChange(of: model.ocrTick) {
            scheduleAutoMatch(delayMs: 0)
        }
        .onChange(of: model.newChatRequestTick) {
            selectManualTarget(.newChat)
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: handleDrop)
        .onChange(of: dictation.isRecording) {
            if dictation.isRecording {
                dictationBaseDraft = model.draft
            }
        }
        .onChange(of: dictation.transcriptRevision) {
            let spoken = dictation.transcript
            if dictationBaseDraft.isEmpty {
                model.draft = spoken
            } else if spoken.isEmpty {
                model.draft = dictationBaseDraft
            } else {
                let sep = dictationBaseDraft.last?.isWhitespace == true ? "" : " "
                model.draft = dictationBaseDraft + sep + spoken
            }
        }
        .onDisappear {
            matchTask?.cancel()
            matchTask = nil
            refreshTask?.cancel()
            refreshTask = nil
            contextTask?.cancel()
            contextTask = nil
            dictation.stop()
        }
    }

    private func copyItemImageToClipboard(_ item: ComposerItem) {
        switch item.kind {
        case .capture(let ctx):
            guard let path = ctx.imagePath else { return }
            Task { @MainActor in
                let png = await Task.detached(priority: .userInitiated) {
                    try? Data(contentsOf: path)
                }.value
                guard let png else { return }
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setData(png, forType: .png)
            }
        case .image(let data, _):
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setData(data, forType: .png)
        case .text:
            break
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let targetModel = model
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { [weak targetModel] url, _ in
                guard let url else { return }
                Task { @MainActor in
                    guard let targetModel else { return }
                    Self.loadAndAppendFile(at: url, to: targetModel)
                }
            }
        }
        return !providers.isEmpty
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK {
            let targetModel = model
            for url in panel.urls {
                Self.loadAndAppendFile(at: url, to: targetModel)
            }
        }
    }

    private enum LoadedAttachment: Sendable {
        case image(Data, String, CGImage?)
        case text(String, String)
        case unsupported(String)
    }

    private nonisolated static let maxTextAttachmentBytes = 512 * 1024

    private static func loadAndAppendFile(at url: URL, to targetModel: ComposerModel) {
        Task { @MainActor [weak targetModel] in
            let loaded: LoadedAttachment = await Task.detached(priority: .userInitiated) {
                guard !url.hasDirectoryPath else {
                    return .unsupported(url.lastPathComponent)
                }
                if let png = ImageEncoding.readFileAsPNG(at: url) {
                    return .image(png, url.lastPathComponent, ImageEncoding.makeThumbnailCGImage(from: png))
                }
                if let fh = try? FileHandle(forReadingFrom: url) {
                    defer { try? fh.close() }
                    if let chunk = try? fh.read(upToCount: maxTextAttachmentBytes + 1),
                       !chunk.isEmpty {
                        let truncatedByBytes = chunk.count > maxTextAttachmentBytes
                        let slice = truncatedByBytes ? chunk.prefix(maxTextAttachmentBytes) : chunk
                        // Validate UTF-8 (trim up to 3 trailing bytes if sliced mid-codepoint).
                        var decoded: String? = String(data: slice, encoding: .utf8)
                        if decoded == nil && truncatedByBytes {
                            for trim in 1...3 where slice.count > trim {
                                if let s = String(data: slice.dropLast(trim), encoding: .utf8) {
                                    decoded = s
                                    break
                                }
                            }
                        }
                        if let text = decoded {
                            let capped: String
                            if text.count > 200_000 {
                                capped = String(text.prefix(200_000)) + "\n…(truncated)"
                            } else if truncatedByBytes {
                                capped = text + "\n…(truncated)"
                            } else {
                                capped = text
                            }
                            return .text(url.lastPathComponent, capped)
                        }
                    }
                }
                return .unsupported(url.lastPathComponent)
            }.value

            guard let targetModel else { return }
            switch loaded {
            case .image(let png, let name, let thumbCG):
                let thumb = thumbCG.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                    ?? NSImage(data: png)
                targetModel.appendImage(png, name: name, thumbnail: thumb)
            case .text(let name, let content):
                targetModel.appendText(filename: name, content: content)
            case .unsupported(let name):
                Notifier.warn("Couldn't attach \(name) — not an image or text file.")
            }
        }
    }

    private func errorRow(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .lineLimit(2)
            Spacer()
            Button {
                model.errorBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.red.opacity(0.10))
    }

    private func connectionWarningRow(_ warning: BackendConnectionWarning) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(warning.summary)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            if activeProvider.unconfiguredErrorMessage != nil,
               let settingsTitle = activeProvider.settingsActionTitle {
                Button(settingsTitle) {
                    if activeProvider.openSettings() {
                        refreshSessions(forceSessions: true, forceContexts: true)
                    }
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
            } else {
                Button(loadingSessions ? "Checking…" : "Retry") {
                    refreshSessions(forceSessions: true, forceContexts: true)
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
                .disabled(loadingSessions)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.14))
        .help(warning.detail ?? warning.summary)
    }

    private var multiAppSummary: String {
        var seen = Set<String>()
        var names: [String] = []
        for item in model.items {
            if let app = item.captureContext?.appName, !app.isEmpty, seen.insert(app).inserted {
                names.append(app)
            }
        }
        return names.joined(separator: ", ")
    }

    private var header: some View {
        HStack(spacing: 8) {
            if model.items.count == 1, let first = model.items.first {
                VStack(alignment: .leading, spacing: 1) {
                    Text(first.displayName).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    if let sub = first.captureContext?.subhead, !sub.isEmpty {
                        Text(sub).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    let allCaptures = model.items.allSatisfy { $0.captureContext != nil }
                    let allImages = model.items.allSatisfy { $0.isImage }
                    let noun = allCaptures ? "Screenshots" : (allImages ? "Images" : "Attachments")
                    Text("\(model.items.count) \(noun)")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    if !multiAppSummary.isEmpty {
                        Text(multiAppSummary)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private var capturesStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(model.items.enumerated()), id: \.element.id) { idx, item in
                    let refNum = idx + 1
                    let isFlashing = (model.highlightedItemID == item.id)
                    let isHovered = (hoveredItemID == item.id)
                    let borderColor: Color = isFlashing
                        ? Color.accentColor
                        : (isHovered ? Color.accentColor.opacity(0.65) : Color.secondary.opacity(0.25))

                    ZStack(alignment: .topLeading) {
                        Group {
                            if let thumb = item.thumbnail {
                                Image(nsImage: thumb)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 72, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5)
                                            .stroke(borderColor, lineWidth: isFlashing ? 2 : 1)
                                    )
                            } else if item.isImage {
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(Color.secondary.opacity(0.15))
                                    .frame(width: 72, height: 48)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5)
                                            .stroke(borderColor, lineWidth: isFlashing ? 2 : 1)
                                    )
                            } else {
                                VStack(spacing: 3) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 15))
                                        .foregroundStyle(.secondary)
                                    Text(item.displayName)
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .padding(.horizontal, 6)
                                .frame(width: 72, height: 48)
                                .background(
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(Color.secondary.opacity(0.10))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(borderColor, lineWidth: isFlashing ? 2 : 1)
                                )
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                        .onTapGesture {
                            onInsertRef(refNum)
                        }

                        Text("#\(refNum)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(isFlashing ? Color.accentColor : Color.black.opacity(0.72))
                            )
                            .padding(3)
                            .allowsHitTesting(false)
                    }
                    .overlay(alignment: .topTrailing) {
                        if model.items.count > 1 || isHovered {
                            Button {
                                model.removeItem(id: item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.white, Color.black.opacity(0.72))
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .zIndex(20)
                            .help("Remove #\(refNum)")
                        }
                    }
                    .onHover { hovering in
                        hoveredItemID = hovering ? item.id : (hoveredItemID == item.id ? nil : hoveredItemID)
                    }
                    .contextMenu {
                        Button(refNum <= 9 ? "Insert #\(refNum) (⌘\(refNum))" : "Insert #\(refNum)") {
                            onInsertRef(refNum)
                        }
                        if item.isImage {
                            Button("Copy Image") { copyItemImageToClipboard(item) }
                        }
                        Divider()
                        Button("Remove") { model.removeItem(id: item.id) }
                    }
                    .help(refNum <= 9
                          ? "Click or press ⌘\(refNum) to reference #\(refNum)"
                          : "Click to reference #\(refNum)")
                }

                Button(action: onAddSnip) {
                    VStack(spacing: 2) {
                        if hoveringAddSnip {
                            Text("⌥⌘S")
                                .font(.system(size: 9, weight: .medium))
                        }
                        Image(systemName: "plus")
                            .font(.system(size: hoveringAddSnip ? 12 : 15, weight: .medium))
                    }
                    .foregroundStyle(hoveringAddSnip ? Color.accentColor : Color.secondary)
                    .frame(width: 48, height: 48)
                    .background(
                        ZStack {
                            RoundedRectangle(cornerRadius: 5)
                                .fill(Color.primary.opacity(hoveringAddSnip ? 0.06 : 0.001))
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                .foregroundStyle(hoveringAddSnip ? Color.accentColor.opacity(0.7) : Color.secondary.opacity(0.35))
                        }
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .onHover { hovering in hoveringAddSnip = hovering }
                .help("Add another screenshot (⌥⌘S)")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private var activeProvider: any AgentBackendProvider {
        BackendRegistry.provider(for: backend)
    }

    private var targetBar: some View {
        let providers = BackendRegistry.availableProviders
        let configurableProviders = providers.filter { $0.settingsActionTitle != nil }
        return HStack(spacing: 8) {
            if providers.count <= 1 && configurableProviders.isEmpty {
                Text(backend.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
            } else {
                Menu {
                    ForEach(providers, id: \.backend.id) { provider in
                        Button {
                            backend = provider.backend
                        } label: {
                            if backend == provider.backend {
                                Label(provider.backend.displayName, systemImage: "checkmark")
                            } else {
                                Text(provider.backend.displayName)
                            }
                        }
                    }
                    if !configurableProviders.isEmpty {
                        Divider()
                        ForEach(configurableProviders, id: \.backend.id) { provider in
                            if let title = provider.settingsActionTitle {
                                Button(title) {
                                    if provider.openSettings() {
                                        if backend == provider.backend {
                                            refreshSessions(forceSessions: true, forceContexts: true)
                                        } else {
                                            backend = provider.backend
                                        }
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Text(backend.displayName)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .controlSize(.small)
                .fixedSize()
                .layoutPriority(1)
            }

            Text("→")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize()
                .layoutPriority(1)

            sessionMenu

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var sessionMenu: some View {
        let provider = activeProvider
        return Menu {
            if provider.isDesktopPasteOnly {
                Button {
                    selectManualTarget(.currentChat)
                } label: {
                    if case .currentChat = target {
                        Label(currentChatLabel, systemImage: "checkmark")
                    } else {
                        Text(currentChatLabel)
                    }
                }

                Button {
                    selectManualTarget(.newChat)
                } label: {
                    if case .newChat = target {
                        Label("New Chat (⌘N)", systemImage: "checkmark")
                    } else {
                        Text("New Chat (⌘N)")
                    }
                }
            } else {
                if provider.supportsCurrentChatTarget {
                    Button {
                        selectManualTarget(.currentChat)
                    } label: {
                        let isCurrentSelected: Bool = {
                            switch target {
                            case .currentChat:
                                return true
                            case .session(let selected):
                                return currentChatSession.map { $0.id == selected.id } ?? false
                            case .newChat:
                                return false
                            }
                        }()
                        if isCurrentSelected {
                            Label(currentChatLabel, systemImage: "checkmark")
                        } else {
                            Text(currentChatLabel)
                        }
                    }
                }

                Button {
                    selectManualTarget(.newChat)
                } label: {
                    let newLabel: String = {
                        if provider is DesktopAppBackendProvider {
                            return "New Chat (⌘N)"
                        }
                        return (provider.supportsLocalAppFallback && !agyHasDirectRPC) ? "New Conversation (⌘N)" : "New Conversation"
                    }()
                    if case .newChat = target {
                        Label(newLabel, systemImage: "checkmark")
                    } else {
                        Text(newLabel)
                    }
                }

                if !otherSessions.isEmpty {
                    Divider()
                    ForEach(otherSessions) { conv in
                        Button {
                            selectManualTarget(.session(conv))
                        } label: {
                            let prefix = conv.pinned ? "📌 " : ""
                            let folder = conv.workingDirectory.isEmpty
                                ? ""
                                : URL(fileURLWithPath: conv.workingDirectory).lastPathComponent
                            let suffix = (!folder.isEmpty && !conv.title.localizedCaseInsensitiveContains(folder))
                                ? " (\(folder))"
                                : ""
                            let display = prefix + conv.title + suffix
                            if case .session(let selected) = target, selected.id == conv.id {
                                Label(display, systemImage: "checkmark")
                            } else {
                                Text(display)
                            }
                        }
                    }
                } else if loadingSessions {
                    Divider()
                    Text("Loading sessions…")
                } else if let err = sessionError {
                    Divider()
                    Text(err)
                    if let settingsTitle = provider.settingsActionTitle {
                        Button(settingsTitle) {
                            if provider.openSettings() {
                                refreshSessions(forceSessions: true, forceContexts: true)
                            }
                        }
                    }
                }

                Divider()
                if userManuallyPickedTarget {
                    Button("Auto-match Conversation") {
                        userManuallyPickedTarget = false
                        scheduleAutoMatch(delayMs: 0)
                    }
                }
                Button("Refresh") {
                    refreshSessions(forceSessions: true, forceContexts: true)
                }
            }
        } label: {
            let connWarning = displayedConnectionWarning
            HStack(spacing: 4) {
                if connWarning != nil && !loadingSessions {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                } else if isAutoSelectedTarget && !provider.isDesktopPasteOnly {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text(
                    (connWarning != nil && !loadingSessions && sessions.isEmpty)
                        ? (provider.unconfiguredErrorMessage != nil ? "Host not set" : "Disconnected")
                        : selectedTargetLabel
                )
                .font(.system(size: 11))
                .foregroundStyle((connWarning != nil && !loadingSessions && sessions.isEmpty) ? .orange : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
        }
        .controlSize(.small)
        .frame(minWidth: 60, maxWidth: 260, alignment: .leading)
        .layoutPriority(0)
        .help(
            displayedConnectionWarning.map { $0.detail ?? $0.summary }
            ?? (provider.isDesktopPasteOnly
                ? "Choose whether to paste into the current chat or start a new chat"
                : (isAutoSelectedTarget
                   ? "Auto: \(autoMatchReason ?? "best match") (click to pick manually)"
                   : "Choose target conversation"))
        )
    }

    private func selectManualTarget(_ newTarget: CascadeSendTarget) {
        matchTask?.cancel()
        matchTask = nil
        userManuallyPickedTarget = true
        isAutoSelectedTarget = false
        autoMatchReason = nil
        target = newTarget
    }

    /// Runs the local SessionMatcher after `delayMs` of no further edits/snips
    /// and visibly updates `target` (selecting New Conversation if no close match).
    private func scheduleAutoMatch(delayMs: Int) {
        guard !userManuallyPickedTarget, !activeProvider.isDesktopPasteOnly else { return }
        matchTask?.cancel()
        guard !sessions.isEmpty else {
            guard !loadingSessions else { return }
            target = activeProvider.defaultTargetWhenUnmatched
            isAutoSelectedTarget = true
            autoMatchReason = activeProvider.defaultTargetWhenUnmatched == .currentChat
                ? "No matching Code session — Current Chat"
                : "No existing sessions — New Conversation"
            return
        }
        let activeBackend = backend
        let snapshotSessions = sessions
        let snapshotContexts = sessionContexts
        let input = model.makeMatcherInput(backend: activeBackend)
        matchTask = Task { @MainActor in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled, !userManuallyPickedTarget, activeBackend == backend else { return }
            let result = await SessionMatcher.bestMatch(
                input: input,
                sessions: snapshotSessions,
                contexts: snapshotContexts
            )
            guard !Task.isCancelled, !userManuallyPickedTarget, activeBackend == backend else { return }
            if let matched = result.session {
                target = .session(matched)
                autoMatchReason = result.reason
            } else {
                target = activeProvider.defaultTargetWhenUnmatched
                autoMatchReason = activeProvider.defaultTargetWhenUnmatched == .currentChat
                    ? "No close match — Current Chat"
                    : result.reason
            }
            isAutoSelectedTarget = true
            matchTask = nil
        }
    }

    private var selectedTargetLabel: String {
        switch target {
        case .currentChat:
            return currentChatLabel
        case .newChat:
            if activeProvider is DesktopAppBackendProvider {
                return "New Chat (⌘N)"
            }
            return (activeProvider.supportsLocalAppFallback && !agyHasDirectRPC) ? "New Conversation (⌘N)" : "New Conversation"
        case .session(let conv):
            return conv.title
        }
    }

    private var currentChatSession: CascadeSession? {
        guard activeProvider.supportsLocalAppFallback else { return nil }
        if let title = agyActiveTitle, !title.isEmpty {
            let trimmed = title.replacingOccurrences(of: "...", with: "")
            return sessions.first {
                $0.title == title || $0.title.hasPrefix(trimmed) || title.hasPrefix($0.title)
            }
        }
        return sessions.first
    }

    private var currentChatLabel: String {
        if let session = currentChatSession {
            return session.title
        }
        if let title = agyActiveTitle, !title.isEmpty {
            return title
        }
        return (activeProvider is DesktopAppBackendProvider) ? "Current Chat" : "Current Conversation"
    }

    private var otherSessions: [CascadeSession] {
        guard activeProvider.supportsLocalAppFallback, let currentID = currentChatSession?.id else { return sessions }
        return sessions.filter { $0.id != currentID }
    }

    private func refreshSessions(forceSessions: Bool = false, forceContexts: Bool = false) {
        refreshTask?.cancel()
        refreshTask = nil
        contextTask?.cancel()
        contextTask = nil
        sessionError = nil
        let activeBackend = backend
        let provider = BackendRegistry.provider(for: activeBackend)
        sessionContexts = CascadeClient.cachedSessionContexts(for: activeBackend)

        if let unconfigured = provider.unconfiguredErrorMessage {
            loadingSessions = false
            sessions = []
            sessionError = unconfigured
            connectionWarning = BackendConnectionWarning(
                summary: unconfigured,
                detail: nil,
                isExpired: false,
                shouldNotifyUser: false
            )
            isAutoSelectedTarget = false
            autoMatchReason = nil
            return
        }

        // Seed from the in-memory session cache so auto-matching runs immediately
        // instead of waiting on a remote round-trip, then refresh in the background.
        if sessions.isEmpty {
            let cached = CascadeClient.cachedSessions(for: activeBackend, limit: 40)
            if !cached.isEmpty {
                sessions = cached
                if !userManuallyPickedTarget {
                    scheduleAutoMatch(delayMs: 0)
                }
            }
        }

        // Start context loading in parallel with session refresh using cached IDs
        // (or coalesce onto a pre-warmed fetch) on normal opens.
        let earlyTopIds: Set<String>
        if !forceContexts && !sessions.isEmpty {
            earlyTopIds = Set(SessionMatcher.recentCandidateSessions(from: sessions).map(\.id))
            if !earlyTopIds.isEmpty {
                refreshSessionContexts(for: activeBackend, sessions: sessions, force: false)
            }
        } else {
            earlyTopIds = []
        }

        loadingSessions = sessions.isEmpty
        let supportsLocalFallback = provider.supportsLocalAppFallback
        refreshTask = Task { @MainActor in
            if supportsLocalFallback {
                let hasHub = await CascadeClient.hasLocalAntigravityHubAsync()
                guard !Task.isCancelled, activeBackend == backend else { return }
                agyHasDirectRPC = hasHub
                if !hasHub {
                    let loaded = await AntigravityApp.listRecentConversationsAsync(limit: 30).map {
                        CascadeSession(id: $0.id, title: $0.title)
                    }
                    guard !Task.isCancelled, activeBackend == backend else { return }
                    CascadeClient.recordCachedSessions(loaded, for: activeBackend, limit: 30)
                    let changed = (loaded != sessions)
                    sessions = loaded
                    loadingSessions = false
                    if !userManuallyPickedTarget && (changed || (!isAutoSelectedTarget && matchTask == nil)) {
                        scheduleAutoMatch(delayMs: 0)
                    }
                    let loadedTopIds = Set(SessionMatcher.recentCandidateSessions(from: loaded).map(\.id))
                    if earlyTopIds.isEmpty || loadedTopIds != earlyTopIds {
                        refreshSessionContexts(for: activeBackend, sessions: loaded, force: forceContexts)
                    }
                    return
                }
            }

            do {
                let effectiveForceSessions = forceSessions
                    || (provider.showsConnectionWarnings && provider.connectionWarning != nil)
                let loaded = try await CascadeClient.listSessions(
                    backend: activeBackend,
                    limit: 40,
                    forceRefresh: effectiveForceSessions
                )
                guard !Task.isCancelled, activeBackend == backend else { return }
                let changed = (loaded != sessions)
                sessions = loaded
                sessionError = nil
                connectionWarning = provider.showsConnectionWarnings ? provider.connectionWarning : nil
                loadingSessions = false
                if userManuallyPickedTarget {
                    if case .session(let chosen) = target,
                       let updated = loaded.first(where: { $0.id == chosen.id }) {
                        target = .session(updated)
                    }
                } else if changed || (!isAutoSelectedTarget && matchTask == nil) {
                    scheduleAutoMatch(delayMs: 0)
                }
                let loadedTopIds = Set(SessionMatcher.recentCandidateSessions(from: loaded).map(\.id))
                if earlyTopIds.isEmpty || loadedTopIds != earlyTopIds {
                    refreshSessionContexts(for: activeBackend, sessions: loaded, force: forceContexts)
                }
            } catch is CancellationError {
                if !Task.isCancelled, activeBackend == backend {
                    loadingSessions = false
                }
            } catch {
                guard !Task.isCancelled, activeBackend == backend else { return }
                sessionError = error.localizedDescription
                if supportsLocalFallback {
                    agyHasDirectRPC = false
                    let loaded = await AntigravityApp.listRecentConversationsAsync(limit: 30).map {
                        CascadeSession(id: $0.id, title: $0.title)
                    }
                    guard !Task.isCancelled, activeBackend == backend else { return }
                    CascadeClient.recordCachedSessions(loaded, for: activeBackend, limit: 30)
                    let changed = (loaded != sessions)
                    sessions = loaded
                    loadingSessions = false
                    if !userManuallyPickedTarget && (changed || (!isAutoSelectedTarget && matchTask == nil)) {
                        scheduleAutoMatch(delayMs: 0)
                    }
                    let loadedTopIds = Set(SessionMatcher.recentCandidateSessions(from: loaded).map(\.id))
                    if earlyTopIds.isEmpty || loadedTopIds != earlyTopIds {
                        refreshSessionContexts(for: activeBackend, sessions: loaded, force: forceContexts)
                    }
                } else {
                    contextTask?.cancel()
                    contextTask = nil
                    sessions = []
                    loadingSessions = false
                    connectionWarning = provider.connectionWarning ?? BackendConnectionWarning(
                        summary: error.localizedDescription,
                        detail: nil,
                        isExpired: true,
                        shouldNotifyUser: false
                    )
                    if !userManuallyPickedTarget {
                        target = provider.defaultTargetWhenUnmatched
                        isAutoSelectedTarget = false
                        autoMatchReason = nil
                    }
                }
            }
        }
    }

    private func refreshSessionContexts(for activeBackend: CascadeBackend, sessions: [CascadeSession], force: Bool) {
        contextTask?.cancel()
        contextTask = nil
        let topIds = SessionMatcher.recentCandidateSessions(from: sessions).map(\.id)
        guard !topIds.isEmpty else { return }
        contextTask = Task { @MainActor in
            let fetched = await CascadeClient.fetchSessionContexts(
                backend: activeBackend,
                sessionIds: topIds,
                forceRefresh: force
            )
            guard !Task.isCancelled, activeBackend == backend else { return }
            if fetched != sessionContexts {
                sessionContexts = fetched
                if !userManuallyPickedTarget {
                    scheduleAutoMatch(delayMs: 0)
                }
            }
        }
    }

    private var isSelectedTargetRunning: Bool {
        switch target {
        case .session(let s):
            return s.running
        case .currentChat:
            return currentChatSession?.running ?? false
        case .newChat:
            return false
        }
    }

    private var composerPlaceholder: String {
        if isSelectedTargetRunning {
            return "Session running — Enter to queue…"
        }
        if model.items.count > 1 {
            return "Click a shot or press ⌘1–⌘\(min(model.items.count, 9)) to ref it…"
        }
        return activeProvider.composerPlaceholder(hasDirectRPC: agyHasDirectRPC)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button(action: pickFiles) {
                Image(systemName: "paperclip")
                    .font(.system(size: 14))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)

            ZStack(alignment: .topLeading) {
                if model.draft.isEmpty {
                    Text(composerPlaceholder)
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .padding(.top, 2)
                        .padding(.leading, 2)
                        .allowsHitTesting(false)
                }
                ComposerTextView(
                    text: $model.draft,
                    focusTick: model.focusTick,
                    onSubmit: send,
                    onHeightChange: onComposerHeightChange
                )
            }
            .frame(minHeight: ComposerTextView.minHeight, idealHeight: ComposerTextView.minHeight, maxHeight: .infinity)

            Button {
                if !dictation.isRecording {
                    dictationBaseDraft = model.draft
                }
                dictation.toggle()
            } label: {
                Image(systemName: dictation.isRecording ? "mic.fill" : "mic")
                    .font(.system(size: 14))
                    .foregroundStyle(dictation.isRecording ? .red : .secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)

            Button(action: send) {
                Image(systemName: isSelectedTargetRunning ? "clock.arrow.circlepath" : "arrow.up.circle.fill")
                    .font(.system(size: 18))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(isSelectedTargetRunning ? "Session is running — queue message" : "Send")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func send() {
        matchTask?.cancel()
        matchTask = nil
        let rawDraft = model.draft
        let q = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        dictation.stop()
        let savedItems = model.items
        let sendItems = savedItems.map(\.sendItem)
        let activeBackend = backend
        let chosenTarget = target
        let wasManual = userManuallyPickedTarget
        let matcherInput = model.makeMatcherInput(backend: activeBackend)
        let provider = BackendRegistry.provider(for: activeBackend)
        let directAgy = provider.supportsLocalAppFallback ? agyHasDirectRPC : false
        let shouldOpenOrFocus = provider.shouldOpenAfterSend

        model.draft = ""
        model.errorBanner = nil
        let willSwitchFocus = shouldOpenOrFocus
            || provider.isDesktopPasteOnly
            || (provider.supportsLocalAppFallback && !directAgy)
        onClose(!willSwitchFocus)

        if provider.isDesktopPasteOnly {
            Task { @MainActor in
                do {
                    try await provider.sendToDesktopApp(
                        items: sendItems,
                        target: chosenTarget,
                        prompt: q,
                        autoSubmit: true
                    )
                } catch {
                    ChatPanelController.shared.handleSendFailure(
                        items: savedItems,
                        draft: rawDraft,
                        errorMessage: error.localizedDescription,
                        backend: activeBackend,
                        target: chosenTarget,
                        wasManualTarget: wasManual || chosenTarget != .newChat
                    )
                }
            }
            return
        }

        if provider.supportsLocalAppFallback && !directAgy {
            let legacyTarget: AntigravityApp.SendTarget
            switch chosenTarget {
            case .currentChat:
                legacyTarget = .currentChat
            case .newChat:
                legacyTarget = .newChat
            case .session(let conv):
                legacyTarget = .conversation(AntigravityApp.ConversationTarget(id: conv.id, title: conv.title))
            }
            Task { @MainActor in
                do {
                    try await AntigravityApp.send(
                        items: sendItems,
                        target: legacyTarget,
                        prompt: q,
                        autoSubmit: true
                    )
                } catch {
                    ChatPanelController.shared.handleSendFailure(
                        items: savedItems,
                        draft: rawDraft,
                        errorMessage: error.localizedDescription,
                        backend: activeBackend,
                        target: chosenTarget,
                        wasManualTarget: wasManual || chosenTarget != .newChat
                    )
                }
            }
            return
        }

        Task { @MainActor in
            do {
                let sentCascadeId = try await CascadeClient.send(
                    backend: activeBackend,
                    items: sendItems,
                    target: chosenTarget,
                    prompt: q,
                    openOrFocusAfterSend: shouldOpenOrFocus
                )
                if let sentCascadeId, !sentCascadeId.isEmpty {
                    SessionMatcher.recordSend(
                        backend: activeBackend,
                        captures: matcherInput.captures,
                        ocrTexts: matcherInput.ocrTexts,
                        sessionId: sentCascadeId
                    )
                }
            } catch {
                ChatPanelController.shared.handleSendFailure(
                    items: savedItems,
                    draft: rawDraft,
                    errorMessage: error.localizedDescription,
                    backend: activeBackend,
                    target: chosenTarget,
                    wasManualTarget: wasManual || chosenTarget != .newChat
                )
            }
        }
    }
}
