import AppKit
import Foundation
import SnipCore

public extension Notification.Name {
    static let snipBackendStatusDidChange = Notification.Name("snip.backendStatusDidChange")
    static let snipActiveBackendDidChange = Notification.Name("snip.activeBackendDidChange")
}

public struct BackendConnectionWarning: Equatable, Sendable {
    public let summary: String
    public let detail: String?
    public let isExpired: Bool
    public let shouldNotifyUser: Bool

    public init(
        summary: String,
        detail: String? = nil,
        isExpired: Bool = true,
        shouldNotifyUser: Bool = true
    ) {
        self.summary = summary
        self.detail = detail
        self.isExpired = isExpired
        self.shouldNotifyUser = shouldNotifyUser
    }
}

public struct LocalHubDescriptor: Sendable {
    public let appDir: String
    public let conversationService: String

    public init(appDir: String, conversationService: String) {
        self.appDir = appDir
        self.conversationService = conversationService
    }
}

/// Pluggable backend provider for Snip. Local Antigravity is built in;
/// optional extensions register additional backends at startup via `BackendRegistry`.
@MainActor
public protocol AgentBackendProvider: AnyObject {
    var backend: CascadeBackend { get }
    var isAvailable: Bool { get }
    var isDesktopPasteOnly: Bool { get }
    var supportsCurrentChatTarget: Bool { get }
    var defaultTargetWhenUnmatched: CascadeSendTarget { get }
    var resolvedDesktopAppURL: URL? { get }
    var supportsLocalAppFallback: Bool { get }
    var supportsReconnectRetry: Bool { get }
    var isConfiguredForAutoFallback: Bool { get }
    var unconfiguredErrorMessage: String? { get }
    var settingsActionTitle: String? { get }
    var shouldOpenAfterSend: Bool { get }
    var showsConnectionWarnings: Bool { get }
    var connectionWarning: BackendConnectionWarning? { get }

    func statusMenuTitle() -> String
    func didSelectInStatusMenu(wasAlreadySelected: Bool)
    @discardableResult func openSettings() -> Bool
    func composerPlaceholder(hasDirectRPC: Bool) -> String
    func activeWindowTitle() -> String?
    func sendToDesktopApp(
        items: [CascadeSendItem],
        target: CascadeSendTarget,
        prompt: String,
        autoSubmit: Bool
    ) async throws
    func listCustomSessions(limit: Int) async throws -> [CascadeSession]?
    func sendCustomMessage(
        items: [CascadeSendItem],
        target: CascadeSendTarget,
        prompt: String,
        openOrFocus: Bool
    ) async throws -> String?
    func contextCacheKey() -> String
    func connect(forceRefresh: Bool) async throws -> CascadeConnection
    func invalidateConnection(ifGeneration generation: UInt64)
    func shutdown()
    func fetchSessionContexts(sessionIds: [String]) async -> [String: SessionContext]?
    func didSendMessage(cascadeId: String, openOrFocus: Bool)
    func startConnectionMonitor(onChange: @escaping @MainActor () -> Void)
    func stopConnectionMonitor()
    func probeConnectionHealth() async
    func noteConnectionSucceeded()
    func noteConnectionFailed(_ error: Error)
}

public extension AgentBackendProvider {
    var isAvailable: Bool { true }
    var isDesktopPasteOnly: Bool { false }
    var supportsCurrentChatTarget: Bool { supportsLocalAppFallback || isDesktopPasteOnly }
    var defaultTargetWhenUnmatched: CascadeSendTarget { isDesktopPasteOnly ? .currentChat : .newChat }
    var showsConnectionWarnings: Bool { !isDesktopPasteOnly && !supportsLocalAppFallback }
    var resolvedDesktopAppURL: URL? { nil }
    var connectionWarning: BackendConnectionWarning? { nil }
    func activeWindowTitle() -> String? { nil }
    func sendToDesktopApp(
        items: [CascadeSendItem],
        target: CascadeSendTarget,
        prompt: String,
        autoSubmit: Bool
    ) async throws {}
    func listCustomSessions(limit: Int) async throws -> [CascadeSession]? { nil }
    func sendCustomMessage(
        items: [CascadeSendItem],
        target: CascadeSendTarget,
        prompt: String,
        openOrFocus: Bool
    ) async throws -> String? { nil }
    func startConnectionMonitor(onChange: @escaping @MainActor () -> Void) {}
    func stopConnectionMonitor() {}
    func probeConnectionHealth() async {}
    func noteConnectionSucceeded() {}
    func noteConnectionFailed(_ error: Error) {}
}

@MainActor
public final class AntigravityBackendProvider: AgentBackendProvider {
    public static let shared = AntigravityBackendProvider()

    public let backend: CascadeBackend = .antigravity
    public let supportsLocalAppFallback = true
    public let supportsReconnectRetry = false
    public let isConfiguredForAutoFallback = false
    public let unconfiguredErrorMessage: String? = nil
    public let settingsActionTitle: String? = nil
    public let shouldOpenAfterSend = false

    public func statusMenuTitle() -> String {
        "Send to Antigravity"
    }

    public func didSelectInStatusMenu(wasAlreadySelected: Bool) {}

    @discardableResult
    public func openSettings() -> Bool {
        false
    }

    public func composerPlaceholder(hasDirectRPC: Bool) -> String {
        hasDirectRPC
            ? "Ask Antigravity… (Enter to send)"
            : "Ask Antigravity… (or press Enter to paste)"
    }

    public func activeWindowTitle() -> String? {
        AntigravityApp.activeWindowTitle()
    }

    public func contextCacheKey() -> String {
        "antigravity"
    }

    public func connect(forceRefresh: Bool) async throws -> CascadeConnection {
        let descriptors = BackendRegistry.localHubDescriptors
        let discovered = await Task.detached(priority: .userInitiated) {
            CascadeClient.discoverLocalHub(descriptors: descriptors)
        }.value
        guard let found = discovered, let port = found.hub.effectiveHTTPPort else {
            throw CascadeClient.ClientError.localHubUnavailable
        }
        return CascadeConnection(
            port: port,
            csrfToken: found.hub.csrfToken,
            generation: 0,
            conversationService: found.descriptor.conversationService
        )
    }

    public func invalidateConnection(ifGeneration generation: UInt64) {}
    public func shutdown() {}

    public func fetchSessionContexts(sessionIds: [String]) async -> [String: SessionContext]? {
        await Task.detached(priority: .utility) {
            BrainContextParser.loadContexts(sessionIds: sessionIds)
        }.value
    }

    public func didSendMessage(cascadeId: String, openOrFocus: Bool) {}
}

@MainActor
public final class DesktopAppBackendProvider: AgentBackendProvider {
    public static let claude = DesktopAppBackendProvider(
        backend: .claude,
        spec: DesktopAppSpec(
            displayName: "Claude",
            bundleIDs: ["com.anthropic.claudefordesktop"],
            fallbackAppNames: ["Claude"]
        ),
        cliSessionProvider: CLIBackendProvider.claudeCode
    )

    public static let chatgpt = DesktopAppBackendProvider(
        backend: .chatgpt,
        spec: DesktopAppSpec(
            displayName: "ChatGPT",
            bundleIDs: ["com.openai.chat"],
            fallbackAppNames: ["ChatGPT"]
        )
    )

    public static let codex = DesktopAppBackendProvider(
        backend: .codex,
        spec: DesktopAppSpec(
            displayName: "Codex",
            bundleIDs: ["com.openai.codex"],
            fallbackAppNames: ["Codex"]
        )
    )

    public let backend: CascadeBackend
    public let spec: DesktopAppSpec
    public let cliSessionProvider: CLIBackendProvider?
    public var isDesktopPasteOnly: Bool { !(cliSessionProvider?.isAvailable ?? false) }
    public let supportsCurrentChatTarget = true
    public let defaultTargetWhenUnmatched: CascadeSendTarget = .currentChat
    public let supportsLocalAppFallback = false
    public let supportsReconnectRetry = false
    public let isConfiguredForAutoFallback = false
    public let unconfiguredErrorMessage: String? = nil
    public let settingsActionTitle: String? = nil
    public let shouldOpenAfterSend = true
    public let showsConnectionWarnings = false

    public init(
        backend: CascadeBackend,
        spec: DesktopAppSpec,
        cliSessionProvider: CLIBackendProvider? = nil
    ) {
        self.backend = backend
        self.spec = spec
        self.cliSessionProvider = cliSessionProvider
    }

    public var resolvedDesktopAppURL: URL? {
        DesktopAppSender.resolveAppURL(for: spec)
    }

    public var isAvailable: Bool {
        resolvedDesktopAppURL != nil
    }

    public func statusMenuTitle() -> String {
        "Send to \(backend.displayName)"
    }

    public func didSelectInStatusMenu(wasAlreadySelected: Bool) {}

    @discardableResult
    public func openSettings() -> Bool {
        false
    }

    public func composerPlaceholder(hasDirectRPC: Bool) -> String {
        "Ask \(backend.displayName)… (Enter to send)"
    }

    public func activeWindowTitle() -> String? {
        DesktopAppSender.activeWindowTitle(for: spec)
    }

    public func sendToDesktopApp(
        items: [CascadeSendItem],
        target: CascadeSendTarget,
        prompt: String,
        autoSubmit: Bool
    ) async throws {
        try await DesktopAppSender.send(
            spec: spec,
            items: items,
            target: target,
            prompt: prompt,
            autoSubmit: autoSubmit
        )
    }

    public func listCustomSessions(limit: Int) async throws -> [CascadeSession]? {
        guard let cliSessionProvider else { return nil }
        guard cliSessionProvider.isAvailable else { return [] }
        return try await cliSessionProvider.listCustomSessions(limit: limit)
    }

    public func sendCustomMessage(
        items: [CascadeSendItem],
        target: CascadeSendTarget,
        prompt: String,
        openOrFocus: Bool
    ) async throws -> String? {
        if case .session = target, let cliSessionProvider {
            return try await cliSessionProvider.sendCustomMessage(
                items: items,
                target: target,
                prompt: prompt,
                openOrFocus: openOrFocus,
                preferDesktopApp: true
            )
        }
        try await sendToDesktopApp(items: items, target: target, prompt: prompt, autoSubmit: true)
        return ""
    }

    public func contextCacheKey() -> String {
        cliSessionProvider?.contextCacheKey() ?? backend.rawValue
    }

    public func connect(forceRefresh: Bool) async throws -> CascadeConnection {
        throw CascadeClient.ClientError.localHubUnavailable
    }

    public func invalidateConnection(ifGeneration generation: UInt64) {}
    public func shutdown() {}

    public func fetchSessionContexts(sessionIds: [String]) async -> [String: SessionContext]? {
        guard let cliSessionProvider, cliSessionProvider.isAvailable else { return nil }
        return await cliSessionProvider.fetchSessionContexts(sessionIds: sessionIds)
    }

    public func didSendMessage(cascadeId: String, openOrFocus: Bool) {}
}

@MainActor
public enum BackendRegistry {
    private static var providers: [any AgentBackendProvider] = [
        AntigravityBackendProvider.shared,
        CLIBackendProvider.claudeCode,
        CLIBackendProvider.codex,
        DesktopAppBackendProvider.claude,
        DesktopAppBackendProvider.chatgpt,
        DesktopAppBackendProvider.codex,
    ]
    private static var localHubDescriptorsStorage: [LocalHubDescriptor] = [
        LocalHubDescriptor(
            appDir: "antigravity",
            conversationService: "product.v1.ConversationService"
        )
    ]
    private static var codingAgentFlagsStorage: [String: Bool] = [:]
    private static var liveDeliveryStrategyFetcherStorage: (@Sendable (CascadeConnection) async -> String?)?

    public static var allProviders: [any AgentBackendProvider] { providers }

    /// Providers currently available on this Mac (always includes non-desktop RPC providers,
    /// plus installed desktop apps deduplicated by resolved `.app` bundle URL).
    public static var availableProviders: [any AgentBackendProvider] {
        var result: [any AgentBackendProvider] = []
        var seenDesktopURLs = Set<URL>()
        for provider in providers {
            guard provider.isAvailable else { continue }
            if let appURL = provider.resolvedDesktopAppURL {
                if !seenDesktopURLs.insert(appURL).inserted {
                    continue
                }
            }
            result.append(provider)
        }
        return result.isEmpty ? [AntigravityBackendProvider.shared] : result
    }

    public static var allBackends: [CascadeBackend] { availableProviders.map(\.backend) }

    public static func provider(for backend: CascadeBackend) -> any AgentBackendProvider {
        providers.first { $0.backend == backend } ?? providers.first ?? AntigravityBackendProvider.shared
    }

    public static func backend(rawValue: String) -> CascadeBackend? {
        availableProviders.first { $0.backend.rawValue == rawValue }?.backend
    }

    public static func register(_ provider: any AgentBackendProvider) {
        if let idx = providers.firstIndex(where: { $0.backend == provider.backend }) {
            providers[idx] = provider
        } else {
            // Insert additional RPC providers right after Antigravity (before CLI & desktop paste backends)
            // so primary agent hubs stay grouped at the top.
            let isPrimaryRPC =
                !provider.isDesktopPasteOnly
                && !(provider is CLIBackendProvider)
                && !(provider is DesktopAppBackendProvider)
            if isPrimaryRPC,
               let firstSecondaryIdx = providers.firstIndex(where: {
                   $0.isDesktopPasteOnly || ($0 is CLIBackendProvider) || ($0 is DesktopAppBackendProvider)
               }) {
                providers.insert(provider, at: firstSecondaryIdx)
            } else {
                providers.append(provider)
            }
        }
    }

    /// Restricts registered providers to those matching `isIncluded`.
    /// Useful for builds that disable third-party AI backends.
    public static func filterProviders(_ isIncluded: (any AgentBackendProvider) -> Bool) {
        providers = providers.filter(isIncluded)
    }

    public static var localHubDescriptors: [LocalHubDescriptor] { localHubDescriptorsStorage }

    public static func registerLocalHub(_ descriptor: LocalHubDescriptor) {
        if !localHubDescriptorsStorage.contains(where: { $0.appDir == descriptor.appDir }) {
            localHubDescriptorsStorage.append(descriptor)
        }
    }

    public static var codingAgentFlags: [String: Bool] {
        get { codingAgentFlagsStorage }
        set { codingAgentFlagsStorage = newValue }
    }

    public static var liveDeliveryStrategyFetcher: (@Sendable (CascadeConnection) async -> String?)? {
        get { liveDeliveryStrategyFetcherStorage }
        set { liveDeliveryStrategyFetcherStorage = newValue }
    }
}

public enum SnipAppLauncher {
    @MainActor
    public static func run() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory) // menu-bar only, no Dock icon
        app.run()
    }
}
