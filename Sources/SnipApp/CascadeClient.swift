import AppKit
import Darwin
import Foundation
import SnipCore

/// Shared ConnectRPC client for local Antigravity Hub and any registered backend providers.
@MainActor
public enum CascadeClient {

    public typealias Backend = CascadeBackend
    public typealias Session = CascadeSession
    public typealias SessionContext = SnipCore.SessionContext
    public typealias SendTarget = CascadeSendTarget
    public typealias SendItem = CascadeSendItem

    public enum ClientError: LocalizedError {
        case localHubUnavailable
        case rpcError(Int, String)

        public var errorDescription: String? {
            switch self {
            case .localHubUnavailable:
                return "No local Antigravity Hub Language Server found."
            case .rpcError(let code, let msg):
                return "Language Server error (\(code)): \(msg)"
            }
        }
    }

    // MARK: - Persistent Preferences

    private static let backendKey = "snip.cascade.backend"
    private static let ignoredTitlesKey = "snip.cascade.ignoredTitles"

    private struct SessionCacheEntry {
        let sessions: [Session]
        let limit: Int
        let fetchedAt: Date
    }

    private struct InFlightSessionFetch {
        let limit: Int
        let task: Task<[Session], Error>
    }

    private static var sessionCache: [String: SessionCacheEntry] = [:]
    private static var inFlightSessions: [String: InFlightSessionFetch] = [:]
    private static var sessionInvalidationGen: [String: UInt64] = [:]
    static let sessionFreshTTL: TimeInterval = 3.0
    static let sessionSeedTTL: TimeInterval = 300.0

    public nonisolated static func resolveDefaultBackend(
        available: [(backend: Backend, isConfiguredForAutoFallback: Bool)],
        savedRawValue: String?,
        hasLocalAntigravityHub: () -> Bool
    ) -> Backend {
        if available.count <= 1 {
            return available.first?.backend ?? .antigravity
        }
        if let raw = savedRawValue,
           let matched = available.first(where: { $0.backend.rawValue == raw }) {
            return matched.backend
        }
        if !hasLocalAntigravityHub(),
           let fallback = available.first(where: \.isConfiguredForAutoFallback) {
            return fallback.backend
        }
        if available.contains(where: { $0.backend == .antigravity }) {
            return .antigravity
        }
        return available[0].backend
    }

    public static var backend: Backend {
        get {
            let available = BackendRegistry.availableProviders
            return resolveDefaultBackend(
                available: available.map { ($0.backend, $0.isConfiguredForAutoFallback) },
                savedRawValue: UserDefaults.standard.string(forKey: backendKey),
                hasLocalAntigravityHub: { MainActor.assumeIsolated { hasLocalAntigravityHub } }
            )
        }
        set {
            guard BackendRegistry.availableProviders.count > 1 else { return }
            let previous = UserDefaults.standard.string(forKey: backendKey)
            UserDefaults.standard.set(newValue.rawValue, forKey: backendKey)
            if previous != newValue.rawValue {
                NotificationCenter.default.post(name: .snipActiveBackendDidChange, object: nil)
            }
        }
    }

    static func ignoredSessionTitles() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: ignoredTitlesKey) ?? [])
    }

    static func shutdownBackends() {
        for provider in BackendRegistry.allProviders {
            provider.stopConnectionMonitor()
            provider.shutdown()
        }
    }

    static func cachedSessions(
        for backend: Backend,
        limit: Int = 40,
        now: Date = Date()
    ) -> [Session] {
        let provider = BackendRegistry.provider(for: backend)
        guard provider.connectionWarning == nil else { return [] }
        let key = provider.contextCacheKey()
        guard let entry = sessionCache[key],
              now.timeIntervalSince(entry.fetchedAt) < sessionSeedTTL else {
            return []
        }
        return Array(entry.sessions.prefix(limit))
    }

    static func recordCachedSessions(
        _ sessions: [Session],
        for backend: Backend,
        limit: Int = 40,
        now: Date = Date()
    ) {
        let key = BackendRegistry.provider(for: backend).contextCacheKey()
        sessionCache[key] = SessionCacheEntry(sessions: sessions, limit: limit, fetchedAt: now)
    }

    public static func invalidateSessionCache(cacheKey key: String) {
        sessionInvalidationGen[key, default: 0] &+= 1
        sessionCache.removeValue(forKey: key)
        inFlightSessions[key]?.task.cancel()
        inFlightSessions.removeValue(forKey: key)
    }

    static func cachedSessionContexts(for backend: Backend) -> [String: SessionContext] {
        SessionContextLoader.cached(for: backend)
    }

    static func fetchSessionContexts(
        backend: Backend,
        sessionIds: [String],
        forceRefresh: Bool = false
    ) async -> [String: SessionContext] {
        await SessionContextLoader.fetch(
            backend: backend,
            sessionIds: sessionIds,
            forceRefresh: forceRefresh
        )
    }

    /// Warms the session list and (when cached session IDs already exist) session
    /// contexts in parallel while the capture overlay is active, so auto-matching
    /// can resolve immediately once the composer opens.
    static func prewarm(backend explicitBackend: Backend? = nil, limit: Int = 40) {
        let activeBackend = explicitBackend ?? self.backend
        let provider = BackendRegistry.provider(for: activeBackend)
        guard !provider.isDesktopPasteOnly,
              provider.unconfiguredErrorMessage == nil else {
            return
        }

        let priorSessions = cachedSessions(for: activeBackend, limit: limit)
        let priorTopIds = SessionMatcher.recentCandidateSessions(from: priorSessions).map(\.id)
        let supportsLocalFallback = provider.supportsLocalAppFallback
        Task { @MainActor in
            if supportsLocalFallback {
                let hasHub = await hasLocalAntigravityHubAsync()
                if !hasHub {
                    let loaded = await AntigravityApp.listRecentConversationsAsync(limit: 30).map {
                        CascadeSession(id: $0.id, title: $0.title)
                    }
                    recordCachedSessions(loaded, for: activeBackend, limit: 30)
                    let topIds = SessionMatcher.recentCandidateSessions(from: loaded).map(\.id)
                    if !topIds.isEmpty, Set(topIds) != Set(priorTopIds) {
                        _ = await SessionContextLoader.fetch(
                            backend: activeBackend,
                            sessionIds: topIds,
                            forceRefresh: false
                        )
                    }
                    return
                }
            }
            guard let loaded = try? await listSessions(backend: activeBackend, limit: limit) else {
                return
            }
            let topIds = SessionMatcher.recentCandidateSessions(from: loaded).map(\.id)
            if !topIds.isEmpty, Set(topIds) != Set(priorTopIds) {
                _ = await SessionContextLoader.fetch(
                    backend: activeBackend,
                    sessionIds: topIds,
                    forceRefresh: false
                )
            }
        }
        if !priorTopIds.isEmpty {
            Task { @MainActor in
                _ = await SessionContextLoader.fetch(
                    backend: activeBackend,
                    sessionIds: priorTopIds,
                    forceRefresh: false
                )
            }
        }
    }

    // MARK: - Hub Discovery

    static var hasLocalAntigravityHub: Bool {
        discoverLocalHub(descriptors: BackendRegistry.localHubDescriptors) != nil
    }

    static func hasLocalAntigravityHubAsync() async -> Bool {
        let descriptors = BackendRegistry.localHubDescriptors
        return await Task.detached(priority: .userInitiated) {
            discoverLocalHub(descriptors: descriptors) != nil
        }.value
    }

    nonisolated static func discoverLocalHub(
        descriptors: [LocalHubDescriptor]
    ) -> (hub: HubDiscovery, descriptor: LocalHubDescriptor)? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        for descriptor in descriptors {
            let daemonDir = home.appendingPathComponent(".gemini/\(descriptor.appDir)/daemon", isDirectory: true)
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: daemonDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            let candidates = files
                .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
                .sorted { lhs, rhs in
                    let ld = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let rd = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return ld > rd
                }

            for fileURL in candidates {
                guard let data = try? Data(contentsOf: fileURL),
                      let hub = try? JSONDecoder().decode(HubDiscovery.self, from: data),
                      let port = hub.effectiveHTTPPort,
                      !hub.csrfToken.isEmpty else {
                    continue
                }
                if let pid = hub.pid, pid > 0, !isProcessAlive(pid_t(pid)) {
                    continue
                }
                if isLocalPortOpen(port) {
                    return (hub, descriptor)
                }
            }
        }
        return nil
    }

    private nonisolated static func isProcessAlive(_ pid: pid_t) -> Bool {
        if Darwin.kill(pid, 0) == 0 { return true }
        return Darwin.errno == EPERM
    }

    // MARK: - Sessions & Models

    private struct ListConversationsResponse: Decodable {
        struct Item: Decodable {
            struct Metadata: Decodable {
                let parentConversationId: String?
            }
            struct Annotations: Decodable {
                let title: String?
                let pinned: Bool?
                let archived: Bool?
            }
            struct State: Decodable {
                let summary: String?
                let runState: String?
                let updateTime: String?
            }
            let id: String
            let metadata: Metadata?
            let annotations: Annotations?
            let state: State?
        }
        let conversations: [Item]?
    }

    private struct TrajectoriesResponse: Decodable {
        let trajectorySummaries: [String: TrajectorySummary]?
    }

    private struct TrajectorySummary: Decodable {
        let summary: String?
        let lastModifiedTime: String?
        let status: String?
        let killed: Bool?
        let trajectoryMetadata: TrajectoryMetadata?
        let annotations: TrajectoryAnnotations?
    }

    private struct TrajectoryMetadata: Decodable {
        let parentConversationId: String?
    }

    private struct TrajectoryAnnotations: Decodable {
        let title: String?
        let lastUserViewTime: String?
        let pinned: Bool?
        let archived: Bool?
    }

    private struct AvailableModelsResponse: Decodable {
        let response: ModelsPayload?
        let defaultAgentModelId: String?
        let models: [String: ModelEntry]?
        let agentModelSorts: [ModelSort]?
    }

    private struct ModelsPayload: Decodable {
        let defaultAgentModelId: String?
        let models: [String: ModelEntry]?
        let agentModelSorts: [ModelSort]?
    }

    private struct ModelSort: Decodable {
        let groups: [ModelGroup]?
    }

    private struct ModelGroup: Decodable {
        let modelIds: [String]?
    }

    private struct ModelEntry: Decodable {
        let model: String?
        let disabled: Bool?
    }

    private static func isRetryableTransportError(_ error: Error) -> Bool {
        guard case ClientError.rpcError(let code, _) = error else { return false }
        return code == 0 || code == 401 || code == 403 || code == 502 || code == 503
    }

    private static func withReconnect<T>(
        backend: Backend,
        operation: (CascadeConnection) async throws -> T
    ) async throws -> T {
        let provider = BackendRegistry.provider(for: backend)
        let conn = try await provider.connect(forceRefresh: false)
        guard provider.supportsReconnectRetry else {
            return try await operation(conn)
        }
        do {
            return try await operation(conn)
        } catch where isRetryableTransportError(error) {
            // Invalidate only if nobody else has already advanced the generation,
            // then pass forceRefresh: false so concurrent retries coalesce on one reconnect.
            provider.invalidateConnection(ifGeneration: conn.generation)
            let refreshed = try await provider.connect(forceRefresh: false)
            return try await operation(refreshed)
        }
    }

    static func listSessions(
        backend: Backend,
        limit: Int = 40,
        forceRefresh: Bool = false,
        now: Date = Date()
    ) async throws -> [Session] {
        let provider = BackendRegistry.provider(for: backend)
        let key = provider.contextCacheKey()
        var bypassCache = forceRefresh || (provider.connectionWarning != nil)

        while true {
            let startInvalidationGen = sessionInvalidationGen[key, default: 0]
            if !bypassCache,
               provider.connectionWarning == nil,
               let entry = sessionCache[key],
               entry.limit >= limit,
               now.timeIntervalSince(entry.fetchedAt) < sessionFreshTTL {
                return Array(entry.sessions.prefix(limit))
            }
            if !bypassCache,
               let existing = inFlightSessions[key],
               existing.limit >= limit {
                do {
                    let fetched = try await existing.task.value
                    return Array(fetched.prefix(limit))
                } catch is CancellationError {
                    // If our own task wasn't cancelled and the cache wasn't explicitly invalidated,
                    // another caller superseded the in-flight fetch (e.g. with a larger limit or
                    // forceRefresh); retry against the superseding fetch/cache instead of failing.
                    guard !Task.isCancelled,
                          sessionInvalidationGen[key, default: 0] == startInvalidationGen else {
                        throw CancellationError()
                    }
                    continue
                }
            }

            inFlightSessions[key]?.task.cancel()
            let ignored = ignoredSessionTitles()
            let fetchLimit = limit
            let forcedFetch = forceRefresh
            let task = Task<[Session], Error> { @MainActor in
                do {
                    let result: [Session]
                    if let custom = try await provider.listCustomSessions(limit: fetchLimit) {
                        result = custom.filter { !ignored.contains($0.title) }
                    } else {
                        result = try await withReconnect(backend: backend) { conn in
                            try await listSessions(conn: conn, ignored: ignored, limit: fetchLimit)
                        }
                    }
                    guard !Task.isCancelled else { throw CancellationError() }
                    let completedAt = Date()
                    let keepLargerFreshCache = !forcedFetch
                        && provider.connectionWarning == nil
                        && (sessionCache[key].map {
                            $0.limit > fetchLimit && completedAt.timeIntervalSince($0.fetchedAt) < sessionFreshTTL
                        } ?? false)
                    if !keepLargerFreshCache {
                        sessionCache[key] = SessionCacheEntry(
                            sessions: result,
                            limit: fetchLimit,
                            fetchedAt: completedAt
                        )
                    }
                    provider.noteConnectionSucceeded()
                    return result
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if !Task.isCancelled {
                        sessionCache.removeValue(forKey: key)
                        provider.noteConnectionFailed(error)
                    }
                    throw error
                }
            }
            inFlightSessions[key] = InFlightSessionFetch(limit: fetchLimit, task: task)
            do {
                let result = try await task.value
                if inFlightSessions[key]?.task == task {
                    inFlightSessions.removeValue(forKey: key)
                }
                return result
            } catch is CancellationError {
                if inFlightSessions[key]?.task == task {
                    inFlightSessions.removeValue(forKey: key)
                }
                guard !Task.isCancelled,
                      sessionInvalidationGen[key, default: 0] == startInvalidationGen else {
                    throw CancellationError()
                }
                // Superseded by a newer in-flight fetch; adopt its result on the next iteration.
                bypassCache = false
                continue
            } catch {
                if inFlightSessions[key]?.task == task {
                    inFlightSessions.removeValue(forKey: key)
                }
                throw error
            }
        }
    }

    private static func listSessions(
        conn: CascadeConnection,
        ignored: Set<String>,
        limit: Int
    ) async throws -> [Session] {
        // Run ListConversations and GetAllCascadeTrajectories concurrently
        // to avoid back-to-back RTTs while still enriching warm metadata.
        let convReqBody = Data("{\"pageSize\":\(max(limit, 50)),\"includeArchived\":false}".utf8)
        async let convResultTask: Result<Data, Error> = {
            do {
                return .success(try await ConnectRPC.serviceRPC(
                    conn: conn,
                    service: conn.conversationService,
                    method: "ListConversations",
                    body: convReqBody,
                    timeout: 6.0
                ))
            } catch {
                return .failure(error)
            }
        }()
        async let warmResultTask: Result<Data, Error> = {
            do {
                return .success(try await ConnectRPC.rpc(
                    conn: conn,
                    method: "GetAllCascadeTrajectories",
                    body: Data("{}".utf8),
                    timeout: 6.0
                ))
            } catch {
                return .failure(error)
            }
        }()

        let (convResult, warmResult) = await (convResultTask, warmResultTask)
        let warmData = try? warmResult.get()
        let warmDecoded = warmData.flatMap { try? JSONDecoder().decode(TrajectoriesResponse.self, from: $0) }
        let warmById = warmDecoded?.trajectorySummaries ?? [:]

        if case .success(let convData) = convResult,
           let decoded = try? JSONDecoder().decode(ListConversationsResponse.self, from: convData),
           let items = decoded.conversations, !items.isEmpty {
            var sessions: [Session] = []
            for item in items {
                if item.annotations?.archived == true { continue }
                if let parent = item.metadata?.parentConversationId, !parent.isEmpty { continue }
                let rawTitle = (item.annotations?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let rawSummary = (item.state?.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let title = !rawTitle.isEmpty ? rawTitle : rawSummary
                if title.isEmpty || ignored.contains(title) { continue }
                let warm = warmById[item.id]
                let isRunning = (item.state?.runState == "RUN_STATE_RUNNING")
                    || (warm?.status == "CASCADE_RUN_STATUS_RUNNING")
                sessions.append(Session(
                    id: item.id,
                    title: title,
                    summary: rawSummary,
                    lastModified: item.state?.updateTime ?? warm?.lastModifiedTime ?? "",
                    lastUserViewTime: warm?.annotations?.lastUserViewTime ?? "",
                    pinned: item.annotations?.pinned == true || warm?.annotations?.pinned == true,
                    running: isRunning
                ))
            }
            return sortAndTrimSessions(sessions, limit: limit)
        }

        let data = try warmResult.get()
        let decoded = try JSONDecoder().decode(TrajectoriesResponse.self, from: data)
        var sessions: [Session] = []
        for (cid, item) in decoded.trajectorySummaries ?? [:] {
            if item.killed == true { continue }
            if item.annotations?.archived == true { continue }
            if let parent = item.trajectoryMetadata?.parentConversationId, !parent.isEmpty { continue }
            let title = (item.annotations?.title ?? item.summary ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty || ignored.contains(title) { continue }
            sessions.append(Session(
                id: cid,
                title: title,
                summary: (item.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                lastModified: item.lastModifiedTime ?? "",
                lastUserViewTime: item.annotations?.lastUserViewTime ?? "",
                pinned: item.annotations?.pinned == true,
                running: item.status == "CASCADE_RUN_STATUS_RUNNING"
            ))
        }
        return sortAndTrimSessions(sessions, limit: limit)
    }

    private static func sortAndTrimSessions(_ sessions: [Session], limit: Int) -> [Session] {
        let sorted = sessions.sorted {
            if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
            return $0.lastModified > $1.lastModified
        }
        return Array(sorted.prefix(limit))
    }

    /// Selects the default model ID from a `GetAvailableModels` payload, matching
    /// Language Server's `effectiveDefaultAgentModelID` logic (preferring non-disabled
    /// models in `agentModelSorts[0].groups[0]` when `defaultAgentModelId` is unset).
    public nonisolated static func selectDefaultModel(from data: Data) -> String {
        guard let decoded = try? JSONDecoder().decode(AvailableModelsResponse.self, from: data) else {
            return defaultAutoModelFallback
        }
        let models = decoded.response?.models ?? decoded.models ?? [:]
        let defaultId = decoded.response?.defaultAgentModelId ?? decoded.defaultAgentModelId ?? ""
        if !defaultId.isEmpty,
           let entry = models[defaultId],
           entry.disabled != true,
           let m = entry.model, !m.isEmpty {
            return m
        }

        let sorts = decoded.response?.agentModelSorts ?? decoded.agentModelSorts ?? []
        if let ids = sorts.first?.groups?.first?.modelIds {
            for id in ids {
                if let entry = models[id], entry.disabled != true, let m = entry.model, !m.isEmpty {
                    return m
                }
            }
            if let firstId = ids.first, let m = models[firstId]?.model, !m.isEmpty {
                return m
            }
        }

        if let entry = models["auto"], entry.disabled != true, let m = entry.model, !m.isEmpty {
            return m
        }
        return defaultAutoModelFallback
    }

    private static func resolveDefaultModel(conn: CascadeConnection) async -> String {
        guard let data = try? await ConnectRPC.rpc(conn: conn, method: "GetAvailableModels", body: Data("{}".utf8), timeout: 5.0) else {
            return defaultAutoModelFallback
        }
        return selectDefaultModel(from: data)
    }

    // MARK: - Sending Screenshots & Prompts

    private struct StartCascadeRequest: Encodable {
        let source: String
        let trajectoryType: String
        let customAgentSpec: CustomAgentSpec
        let tags: [String]
    }

    private struct CustomAgentSpec: Encodable {
        let codingAgent: CodingAgentConfig
        let cascadeConfig: CascadeConfig
    }

    private struct CodingAgentConfig: Encodable {
        let extraFlags: [String: Bool]

        private struct DynamicKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: DynamicKey.self)
            for (name, value) in extraFlags {
                if let key = DynamicKey(stringValue: name) {
                    try container.encode(value, forKey: key)
                }
            }
        }
    }

    private struct CascadeConfig: Encodable {
        let plannerConfig: PlannerConfig
    }

    private struct PlannerConfig: Encodable {
        let planModel: String
    }

    private struct StartCascadeResponse: Decodable {
        let cascadeId: String?
    }

    private struct UpdateAnnotationsRequest: Encodable {
        let cascadeIds: [String]
        let annotations: AnnotationFields
        let mergeAnnotations: Bool
    }

    private struct AnnotationFields: Encodable {
        let title: String
        let pinned: Bool
    }

    private struct SendMessageRequest: Encodable {
        let cascadeId: String
        let items: [TextItem]
        let media: [PreparedMediaItem]?
        let blocking: Bool
        let cascadeConfig: CascadeConfig?
        let deliveryStrategy: String?
    }

    private struct TextItem: Encodable {
        let text: String
    }

    @discardableResult
    static func send(
        backend: Backend,
        items: [SendItem],
        target: SendTarget,
        prompt: String,
        openOrFocusAfterSend: Bool = false
    ) async throws -> String? {
        let provider = BackendRegistry.provider(for: backend)
        let cacheKey = provider.contextCacheKey()
        do {
            if let handledId = try await provider.sendCustomMessage(
                items: items,
                target: target,
                prompt: prompt,
                openOrFocus: openOrFocusAfterSend
            ) {
                if case .newChat = target {
                    sessionCache.removeValue(forKey: cacheKey)
                }
                provider.noteConnectionSucceeded()
                return handledId.isEmpty ? nil : handledId
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            sessionCache.removeValue(forKey: cacheKey)
            provider.noteConnectionFailed(error)
            throw error
        }

        // Read full-resolution PNGs and base64-encode off the main actor.
        guard let payload = await Task.detached(priority: .userInitiated, operation: {
            PayloadBuilder.prepare(items: items, prompt: prompt)
        }).value else {
            return nil
        }

        var createdCascadeId: String? = nil
        var createdModel: String? = nil

        let cascadeId: String
        do {
            cascadeId = try await withReconnect(backend: backend) { conn in
                let effectiveTarget: SendTarget = createdCascadeId.map {
                    .session(Session(id: $0, title: payload.suggestedTitle))
                } ?? target
                return try await performSend(
                    backend: backend,
                    conn: conn,
                    target: effectiveTarget,
                    payload: payload,
                    existingNewCascadeModel: createdModel,
                    onCreatedCascade: { cid, model in
                        createdCascadeId = cid
                        createdModel = model
                    }
                )
            }
            if createdCascadeId != nil {
                sessionCache.removeValue(forKey: cacheKey)
            }
            provider.noteConnectionSucceeded()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            sessionCache.removeValue(forKey: cacheKey)
            provider.noteConnectionFailed(error)
            throw error
        }
        provider.didSendMessage(
            cascadeId: cascadeId,
            openOrFocus: openOrFocusAfterSend
        )
        return cascadeId
    }

    private nonisolated static let defaultAutoModelFallback = "MODEL_PLACEHOLDER_M260"

    private static func performSend(
        backend: Backend,
        conn: CascadeConnection,
        target: SendTarget,
        payload: PreparedPayload,
        existingNewCascadeModel: String? = nil,
        onCreatedCascade: ((String, String) -> Void)? = nil
    ) async throws -> String {
        let provider = BackendRegistry.provider(for: backend)
        let resolvedCascadeId: String
        var usedModel: String? = existingNewCascadeModel
        var isNewCascade = (existingNewCascadeModel != nil)

        switch target {
        case .session(let session):
            resolvedCascadeId = session.id

        case .currentChat:
            if provider.supportsLocalAppFallback,
               let sessions = try? await listSessions(conn: conn, ignored: ignoredSessionTitles(), limit: 25),
               let matched = matchActiveAntigravitySession(in: sessions) ?? sessions.first {
                resolvedCascadeId = matched.id
            } else {
                let (cid, model) = try await createNewCascade(conn: conn, title: payload.suggestedTitle)
                resolvedCascadeId = cid
                usedModel = model
                isNewCascade = true
                onCreatedCascade?(cid, model)
            }

        case .newChat:
            let (cid, model) = try await createNewCascade(conn: conn, title: payload.suggestedTitle)
            resolvedCascadeId = cid
            usedModel = model
            isNewCascade = true
            onCreatedCascade?(cid, model)
        }

        let deliveryStrategy: String?
        if !isNewCascade, await isCascadeRunning(conn: conn, cascadeId: resolvedCascadeId) {
            deliveryStrategy = await resolveDeliveryStrategy(provider: provider, conn: conn)
        } else {
            deliveryStrategy = nil
        }

        try await sendMessageRPC(
            conn: conn,
            cascadeId: resolvedCascadeId,
            finalPrompt: payload.finalPrompt,
            mediaItems: payload.mediaItems,
            usedModel: usedModel,
            deliveryStrategy: deliveryStrategy
        )
        return resolvedCascadeId
    }

    private static func createNewCascade(conn: CascadeConnection, title: String) async throws -> (String, String) {
        let model = await resolveDefaultModel(conn: conn)
        let cid = try await createCascade(conn: conn, model: model, title: title)
        return (cid, model)
    }

    private static func isCascadeRunning(conn: CascadeConnection, cascadeId: String) async -> Bool {
        if let data = try? await ConnectRPC.rpc(conn: conn, method: "GetAllCascadeTrajectories", body: Data("{}".utf8), timeout: 5.0),
           let decoded = try? JSONDecoder().decode(TrajectoriesResponse.self, from: data),
           let summary = decoded.trajectorySummaries?[cascadeId] {
            return summary.status == "CASCADE_RUN_STATUS_RUNNING"
        }
        let convBody = Data("{\"pageSize\":50,\"includeArchived\":false}".utf8)
        if let convData = try? await ConnectRPC.serviceRPC(
            conn: conn,
            service: conn.conversationService,
            method: "ListConversations",
            body: convBody,
            timeout: 5.0
        ),
           let decoded = try? JSONDecoder().decode(ListConversationsResponse.self, from: convData),
           let match = decoded.conversations?.first(where: { $0.id == cascadeId }) {
            return match.state?.runState == "RUN_STATE_RUNNING"
        }
        return false
    }

    private static func resolveDeliveryStrategy(
        provider: any AgentBackendProvider,
        conn: CascadeConnection
    ) async -> String? {
        if let fetcher = BackendRegistry.liveDeliveryStrategyFetcher,
           let live = await fetcher(conn),
           isExplicitStrategy(live) {
            return live
        }
        if provider.supportsLocalAppFallback,
           let local = ConnectRPC.readLocalConfigDeliveryStrategy(),
           isExplicitStrategy(local) {
            return local
        }
        // Leave unset so the Language Server uses its native default instead of
        // overriding user preferences.
        return nil
    }

    private static func isExplicitStrategy(_ s: String) -> Bool {
        !s.isEmpty && !s.localizedCaseInsensitiveContains("UNSPECIFIED")
    }

    private static func sendMessageRPC(
        conn: CascadeConnection,
        cascadeId: String,
        finalPrompt: String,
        mediaItems: [PreparedMediaItem],
        usedModel: String?,
        deliveryStrategy: String?
    ) async throws {
        let cfg = usedModel.map { CascadeConfig(plannerConfig: PlannerConfig(planModel: $0)) }
        let msgReq = SendMessageRequest(
            cascadeId: cascadeId,
            items: [TextItem(text: finalPrompt)],
            media: mediaItems.isEmpty ? nil : mediaItems,
            blocking: false,
            cascadeConfig: cfg,
            deliveryStrategy: deliveryStrategy
        )
        let body = try JSONEncoder().encode(msgReq)
        do {
            _ = try await ConnectRPC.rpc(conn: conn, method: "SendUserCascadeMessage", body: body, timeout: 25.0)
        } catch ClientError.rpcError(_, let msg) where cfg == nil && msg.lowercased().contains("model") {
            let model = await resolveDefaultModel(conn: conn)
            let retryReq = SendMessageRequest(
                cascadeId: cascadeId,
                items: [TextItem(text: finalPrompt)],
                media: mediaItems.isEmpty ? nil : mediaItems,
                blocking: false,
                cascadeConfig: CascadeConfig(plannerConfig: PlannerConfig(planModel: model)),
                deliveryStrategy: deliveryStrategy
            )
            let retryBody = try JSONEncoder().encode(retryReq)
            _ = try await ConnectRPC.rpc(conn: conn, method: "SendUserCascadeMessage", body: retryBody, timeout: 25.0)
        }
    }

    private static func createCascade(conn: CascadeConnection, model: String, title: String) async throws -> String {
        let codingAgent = CodingAgentConfig(extraFlags: BackendRegistry.codingAgentFlags)
        // Omit commandExecutionPolicy and enforcedWorkspaceValidation so new chats
        // inherit each user's configured permission settings.
        let startReq = StartCascadeRequest(
            source: "CORTEX_TRAJECTORY_SOURCE_CASCADE_CLIENT",
            trajectoryType: "CORTEX_TRAJECTORY_TYPE_CASCADE",
            customAgentSpec: CustomAgentSpec(
                codingAgent: codingAgent,
                cascadeConfig: CascadeConfig(plannerConfig: PlannerConfig(planModel: model))
            ),
            tags: []
        )
        let body = try JSONEncoder().encode(startReq)
        let respData = try await ConnectRPC.rpc(conn: conn, method: "StartCascade", body: body, timeout: 10.0)
        let decoded = try JSONDecoder().decode(StartCascadeResponse.self, from: respData)
        guard let cid = decoded.cascadeId, !cid.isEmpty else {
            throw ClientError.rpcError(500, "StartCascade did not return a cascadeId")
        }

        if !title.isEmpty {
            let annReq = UpdateAnnotationsRequest(
                cascadeIds: [cid],
                annotations: AnnotationFields(title: title, pinned: false),
                mergeAnnotations: true
            )
            if let annBody = try? JSONEncoder().encode(annReq) {
                _ = try? await ConnectRPC.rpc(conn: conn, method: "UpdateConversationAnnotations", body: annBody, timeout: 5.0)
            }
        }
        return cid
    }

    private static func matchActiveAntigravitySession(in sessions: [Session]) -> Session? {
        guard let active = AntigravityApp.activeWindowTitle(), !active.isEmpty else {
            return nil
        }
        let trimmed = active.replacingOccurrences(of: "...", with: "")
        return sessions.first {
            $0.title == active || $0.title.hasPrefix(trimmed) || active.hasPrefix($0.title)
        }
    }
}
