import AppKit
import Foundation
import SnipCore
import Speech
import Testing
@testable import SnipApp

@Suite(.serialized)
struct SnipAppTests {

    @Test
    func resolveDefaultBackendRespectsFilteredOutAntigravity() {
        let filteredAvailable: [(backend: CascadeBackend, isConfiguredForAutoFallback: Bool)] = [
            (.claudeCLI, false),
            (.codexCLI, false),
        ]
        // Even if a local Antigravity hub is running, never return .antigravity when it is not available.
        let picked = CascadeClient.resolveDefaultBackend(
            available: filteredAvailable,
            savedRawValue: nil,
            hasLocalAntigravityHub: { true }
        )
        #expect(picked == .claudeCLI)

        // Saved preference is ignored if that backend was filtered out.
        let ignoredSaved = CascadeClient.resolveDefaultBackend(
            available: filteredAvailable,
            savedRawValue: CascadeBackend.antigravity.rawValue,
            hasLocalAntigravityHub: { true }
        )
        #expect(ignoredSaved == .claudeCLI)

        // Saved preference is honored when present in available.
        let honoredSaved = CascadeClient.resolveDefaultBackend(
            available: filteredAvailable,
            savedRawValue: CascadeBackend.codexCLI.rawValue,
            hasLocalAntigravityHub: { true }
        )
        #expect(honoredSaved == .codexCLI)
    }

    @Test
    func resolveDefaultBackendPrefersAutoFallbackWhenNoLocalHub() {
        let customRemote = CascadeBackend(rawValue: "remote-hub", displayName: "Remote Hub")
        let available: [(backend: CascadeBackend, isConfiguredForAutoFallback: Bool)] = [
            (.antigravity, false),
            (customRemote, true),
        ]
        let noHub = CascadeClient.resolveDefaultBackend(
            available: available,
            savedRawValue: nil,
            hasLocalAntigravityHub: { false }
        )
        #expect(noHub == customRemote)

        let withHub = CascadeClient.resolveDefaultBackend(
            available: available,
            savedRawValue: nil,
            hasLocalAntigravityHub: { true }
        )
        #expect(withHub == .antigravity)
    }

    @Test
    func hubDiscoveryEffectiveHTTPPortPrefersLocalPortAndRejectsNonPositive() throws {
        let both = try JSONDecoder().decode(
            HubDiscovery.self,
            from: Data(#"{"localHttpPort":5001,"httpPort":5002,"csrfToken":"tok"}"#.utf8)
        )
        #expect(both.effectiveHTTPPort == 5001)

        let fallback = try JSONDecoder().decode(
            HubDiscovery.self,
            from: Data(#"{"localHttpPort":0,"httpPort":5002,"csrfToken":"tok"}"#.utf8)
        )
        #expect(fallback.effectiveHTTPPort == 5002)

        let none = try JSONDecoder().decode(
            HubDiscovery.self,
            from: Data(#"{"localHttpPort":0,"httpPort":-1,"csrfToken":"tok"}"#.utf8)
        )
        #expect(none.effectiveHTTPPort == nil)
    }

    @Test
    func sessionContextLoaderSanitizesIDs() {
        let tooLong = String(repeating: "a", count: 81)
        let exact80 = String(repeating: "b", count: 80)
        let result = SessionContextLoader.sanitizeSessionIDs([
            "abc-123_XYZ",
            exact80,
            tooLong,
            "",
            "../etc/passwd",
            "id with space",
            "bad;cmd",
            "unicode-é",
        ])
        #expect(result == ["abc-123_XYZ", exact80])
    }

    @Test
    func connectRPCValidateHTTPResponseHandlesSuccessAndErrorTruncation() throws {
        let ok = try ConnectRPC.validateHTTPResponse(data: Data("{\"ok\":true}".utf8), statusCode: 200)
        #expect(String(decoding: ok, as: UTF8.self) == "{\"ok\":true}")

        do {
            _ = try ConnectRPC.validateHTTPResponse(data: Data(), statusCode: 503)
            Issue.record("Expected rpcError for HTTP 503")
        } catch let CascadeClient.ClientError.rpcError(code, message) {
            #expect(code == 503)
            #expect(message == "HTTP 503")
        }

        let longBody = String(repeating: "x", count: 300)
        do {
            _ = try ConnectRPC.validateHTTPResponse(data: Data(longBody.utf8), statusCode: 400)
            Issue.record("Expected rpcError for HTTP 400")
        } catch let CascadeClient.ClientError.rpcError(code, message) {
            #expect(code == 400)
            #expect(message.count == 240)
        }
    }

    @Test
    func desktopAppSenderFocusGuardMatchesExpectedBundleIDs() {
        #expect(
            DesktopAppSender.isTargetFrontmost(
                frontmostBundleID: "com.google.antigravity",
                expectedBundleIDs: ["com.google.antigravity"]
            ) == true
        )
        #expect(
            DesktopAppSender.isTargetFrontmost(
                frontmostBundleID: "COM.ANTHROPIC.CLAUDEFS",
                expectedBundleIDs: ["com.anthropic.claudefordesktop", "com.anthropic.claudefs"]
            ) == true
        )
        #expect(
            DesktopAppSender.isTargetFrontmost(
                frontmostBundleID: "com.apple.Terminal",
                expectedBundleIDs: ["com.google.antigravity"]
            ) == false
        )
        #expect(
            DesktopAppSender.isTargetFrontmost(
                frontmostBundleID: nil,
                expectedBundleIDs: ["com.google.antigravity"]
            ) == false
        )
    }

    @Test
    func cliBackendPruneOldAttachmentsEnforcesAgeAndCountCaps() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("snip-cli-prune-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let now = Date()
        let ages: [(name: String, ageSeconds: TimeInterval)] = [
            ("newest", 10),
            ("second", 20),
            ("third", 30),
            ("expired", 7200),
        ]
        for entry in ages {
            let dir = root.appendingPathComponent(entry.name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let mtime = now.addingTimeInterval(-entry.ageSeconds)
            try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: dir.path)
        }

        CLIBackendProvider.pruneOldAttachments(maxAge: 3600, maxCount: 2, in: root)

        let remaining = try fm.contentsOfDirectory(atPath: root.path).sorted()
        #expect(remaining == ["newest", "second"])
    }

    @Test
    func cascadeClientSelectDefaultModelAndDictationOnDeviceConfig() {
        let payload = Data(
            """
            {
              "response": {
                "models": {
                  "m1": { "model": "MODEL_DISABLED", "disabled": true },
                  "m2": { "model": "MODEL_ENABLED", "disabled": false }
                },
                "agentModelSorts": [
                  { "groups": [ { "modelIds": ["m1", "m2"] } ] }
                ]
              }
            }
            """.utf8
        )
        #expect(CascadeClient.selectDefaultModel(from: payload) == "MODEL_ENABLED")

        let req = SFSpeechAudioBufferRecognitionRequest()
        Dictation.configureRecognitionRequest(req)
        #expect(req.requiresOnDeviceRecognition == true)
        #expect(req.shouldReportPartialResults == true)
    }

    @Test
    @MainActor
    func pasteboardSnapshotCapturesRestoresAndRespectsChangeCount() {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        pb.clearContents()
        pb.setString("original clipboard text", forType: .string)
        let snapshot = DesktopAppSender.PasteboardSnapshot.capture(from: pb)

        pb.clearContents()
        pb.setString("temporary snip payload", forType: .string)
        let expectedChangeCount = pb.changeCount

        // Restores original content when no concurrent clipboard write occurred.
        snapshot.restore(to: pb, onlyIfChangeCount: expectedChangeCount)
        #expect(pb.string(forType: .string) == "original clipboard text")

        // Skips restore when the user copied something else meanwhile.
        pb.clearContents()
        pb.setString("user copied new text", forType: .string)
        snapshot.restore(to: pb, onlyIfChangeCount: expectedChangeCount)
        #expect(pb.string(forType: .string) == "user copied new text")
    }

    @Test
    @MainActor
    func backendRegistryOrdersRPCAheadOfSecondaryAndResolvesSingleAvailable() {
        let customBackend = CascadeBackend(rawValue: "test-rpc-order", displayName: "Test RPC")
        final class StubRPCProvider: AgentBackendProvider {
            let backend: CascadeBackend
            let isAvailable = true
            let isDesktopPasteOnly = false
            let supportsLocalAppFallback = false
            let supportsReconnectRetry = false
            let isConfiguredForAutoFallback = false
            let unconfiguredErrorMessage: String? = nil
            let settingsActionTitle: String? = nil
            let shouldOpenAfterSend = false
            let showsConnectionWarnings = false
            init(backend: CascadeBackend) { self.backend = backend }
            func statusMenuTitle() -> String { backend.displayName }
            func didSelectInStatusMenu(wasAlreadySelected: Bool) {}
            func openSettings() -> Bool { false }
            func composerPlaceholder(hasDirectRPC: Bool) -> String { "" }
            func contextCacheKey() -> String { backend.rawValue }
            func connect(forceRefresh: Bool) async throws -> CascadeConnection {
                throw CascadeClient.ClientError.localHubUnavailable
            }
            func invalidateConnection(ifGeneration generation: UInt64) {}
            func shutdown() {}
            func fetchSessionContexts(sessionIds: [String]) async -> [String: SessionContext]? { nil }
            func didSendMessage(cascadeId: String, openOrFocus: Bool) {}
        }

        let original = BackendRegistry.allProviders
        let originalOrder = original.map(\.backend)
        defer {
            BackendRegistry.filterProviders { _ in false }
            for p in original { BackendRegistry.register(p) }
            #expect(BackendRegistry.allProviders.map(\.backend) == originalOrder)
        }

        BackendRegistry.register(StubRPCProvider(backend: customBackend))
        let backends = BackendRegistry.allProviders.map(\.backend)
        let customIdx = backends.firstIndex(of: customBackend)
        let claudeIdx = backends.firstIndex(of: .claude)
        #expect(customIdx != nil)
        if let customIdx, let claudeIdx {
            #expect(customIdx < claudeIdx)
        }
        #expect(BackendRegistry.provider(for: customBackend).backend == customBackend)

        // When filtered down to a single non-antigravity backend, provider(for:) falls back to it.
        BackendRegistry.filterProviders { $0.backend == customBackend }
        #expect(BackendRegistry.provider(for: .antigravity).backend == customBackend)
        #expect(
            CascadeClient.resolveDefaultBackend(
                available: [(customBackend, false)],
                savedRawValue: nil,
                hasLocalAntigravityHub: { true }
            ) == customBackend
        )
        #expect(
            CascadeClient.resolveDefaultBackend(
                available: [],
                savedRawValue: nil,
                hasLocalAntigravityHub: { false }
            ) == .antigravity
        )
    }

    @Test
    @MainActor
    func desktopAppBackendReturnsEmptySessionsWhenClaudeCLIMissing() async throws {
        let missingCLI = CLIBackendProvider(
            backend: .claudeCLI,
            kind: .claudeCode,
            executableResolver: { _ in nil }
        )
        let desktop = DesktopAppBackendProvider(
            backend: .claude,
            spec: DesktopAppSpec(
                displayName: "Claude",
                bundleIDs: ["com.anthropic.claudefordesktop"],
                fallbackAppNames: ["Claude"]
            ),
            cliSessionProvider: missingCLI
        )

        #expect(desktop.isDesktopPasteOnly == true)
        let sessions = try await desktop.listCustomSessions(limit: 10)
        // Must return [] (not nil) so CascadeClient never falls through to connect().
        #expect(sessions == [])
        let contexts = await desktop.fetchSessionContexts(sessionIds: ["abc"])
        #expect(contexts == nil)
    }

    @Test
    func claudeDesktopEnvironmentAndHandoffProcessHandlePathOutputAndTimeout() async throws {
        let env = CLIBackendProvider.claudeDesktopEnvironment(
            executablePath: "/Users/dev/.nvm/versions/node/v22/bin/claude",
            baseEnv: ["PATH": "/usr/bin:/bin:/opt/homebrew/bin"],
            homeDir: "/Users/dev"
        )
        let pathEntries = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(pathEntries.first == "/Users/dev/.nvm/versions/node/v22/bin")
        #expect(pathEntries.contains("/opt/homebrew/bin"))
        #expect(pathEntries.contains("/usr/local/bin"))
        #expect(pathEntries.contains("/Users/dev/.local/bin"))
        // Deduplicated: /opt/homebrew/bin appears only once.
        #expect(pathEntries.filter { $0 == "/opt/homebrew/bin" }.count == 1)

        let ok = try await CLIBackendProvider.runHandoffProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'hello-handoff'"],
            workingDirectory: FileManager.default.temporaryDirectory.path,
            environment: env,
            timeoutSeconds: 3.0
        )
        #expect(ok.status == 0)
        #expect(ok.output == "hello-handoff")
        #expect(ok.timedOut == false)

        // Verify non-zero exit with invalid UTF-8 bytes preserves lossy diagnostics instead of dropping them.
        let badUTF8 = try await CLIBackendProvider.runHandoffProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'err-\\377-tail'; exit 7"],
            workingDirectory: FileManager.default.temporaryDirectory.path,
            environment: env,
            timeoutSeconds: 3.0
        )
        #expect(badUTF8.status == 7)
        #expect(badUTF8.output.contains("err-"))
        #expect(badUTF8.output.contains("-tail"))

        // Verify >64 KiB output drains continuously without pipe deadlock and caps output size.
        let large = try await CLIBackendProvider.runHandoffProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "dd if=/dev/zero bs=1024 count=96 2>/dev/null | tr '\\0' 'a'"],
            workingDirectory: FileManager.default.temporaryDirectory.path,
            environment: env,
            timeoutSeconds: 5.0
        )
        #expect(large.status == 0)
        #expect(large.output.count == 65_536)

        // Verify launch failure surfaces CLIError.claudeDesktopHandoffFailed.
        do {
            _ = try await CLIBackendProvider.runHandoffProcess(
                executableURL: URL(fileURLWithPath: "/nonexistent/snip-missing-binary"),
                arguments: [],
                workingDirectory: FileManager.default.temporaryDirectory.path,
                environment: env,
                timeoutSeconds: 1.0
            )
            Issue.record("Expected launch failure error")
        } catch is CLIBackendProvider.CLIError {
            // Expected
        }

        // Verify timeout escalates from SIGTERM to SIGKILL promptly even if SIGTERM is trapped.
        let start = Date()
        let hung = try await CLIBackendProvider.runHandoffProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; sleep 10"],
            workingDirectory: FileManager.default.temporaryDirectory.path,
            environment: env,
            timeoutSeconds: 0.2
        )
        #expect(hung.timedOut == true)
        #expect(Date().timeIntervalSince(start) < 2.5)
    }

    @Test
    func sigtermHandlerDeliversSignalAndPreservesChildDefaultSigterm() async throws {
        final class SignalFlag: @unchecked Sendable {
            let lock = NSLock()
            var received = false
        }
        let flag = SignalFlag()
        let source = AppDelegate.makeSigtermSource {
            flag.lock.withLock { flag.received = true }
        }
        defer {
            source.cancel()
            AppDelegate.resetSigtermHandler()
        }

        // Verify SIGTERM triggers the DispatchSource handler without killing the process.
        AppDelegate.sendSigtermToSelf()
        for _ in 0..<40 where !flag.lock.withLock({ flag.received }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(flag.lock.withLock { flag.received } == true)

        // Because makeSigtermSource installs a caught handler (not SIG_IGN), POSIX exec()
        // must reset SIGTERM to SIG_DFL in child processes so proc.terminate() stops them.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["10"]
        try child.run()
        let start = Date()
        child.terminate()
        child.waitUntilExit()
        #expect(child.terminationReason == .uncaughtSignal)
        #expect(Date().timeIntervalSince(start) < 2.0)
    }

    @Test
    func abortModalAndScheduleMainTerminationUnblocksModalAndHandlesIdle() async throws {
        final class ModalState: @unchecked Sendable {
            let lock = NSLock()
            var timedOutInModal = false
            var modalResponse: NSApplication.ModalResponse?
            var terminated = false
            var modalFinished = false
        }
        let state = ModalState()

        // Mirrors Notifier.warn / openSettings running app.runModal(for:) inside a
        // DispatchQueue.main callout while SIGTERM arrives on a background queue.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let app = NSApplication.shared
                let panel = NSPanel(
                    contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                panel.isReleasedWhenClosed = false
                panel.animationBehavior = .none
                defer { panel.close() }

                let watchdog = Timer(timeInterval: 1.0, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        state.lock.withLock { state.timedOutInModal = true }
                        app.stopModal(withCode: .cancel)
                    }
                }
                RunLoop.main.add(watchdog, forMode: .modalPanel)

                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) {
                    AppDelegate.abortModalAndScheduleMainTermination {
                        state.lock.withLock { state.terminated = true }
                    }
                }

                let response = app.runModal(for: panel)
                watchdog.invalidate()
                state.lock.withLock {
                    state.modalResponse = response
                    state.modalFinished = true
                }
            }
        }

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let done = state.lock.withLock {
                state.modalFinished && (state.timedOutInModal || state.terminated)
            }
            if done { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let modalSnapshot = state.lock.withLock {
            (state.modalFinished, state.timedOutInModal, state.modalResponse, state.terminated)
        }
        #expect(modalSnapshot.0 == true)
        #expect(modalSnapshot.1 == false)
        #expect(modalSnapshot.2 == .abort)
        #expect(modalSnapshot.3 == true)

        // Idle case (no modal window open): termination still runs cleanly on the main queue.
        state.lock.withLock { state.terminated = false }
        AppDelegate.abortModalAndScheduleMainTermination {
            state.lock.withLock { state.terminated = true }
        }
        let idleDeadline = Date().addingTimeInterval(2.0)
        while Date() < idleDeadline && !state.lock.withLock({ state.terminated }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(state.lock.withLock { state.terminated } == true)
    }

    @Test
    @MainActor
    func cascadeClientCachesCoalescesPrewarmsAndInvalidatesSessions() async throws {
        @MainActor
        final class AsyncGate {
            private var isOpen = false
            private var waiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []
            private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
            private(set) var arrivalCount = 0

            func wait() async throws {
                arrivalCount += 1
                let arrivals = arrivalWaiters
                arrivalWaiters.removeAll()
                for cont in arrivals { cont.resume() }

                if isOpen { return }
                try Task.checkCancellation()
                let waiterId = UUID()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        if isOpen {
                            cont.resume()
                        } else if Task.isCancelled {
                            cont.resume(throwing: CancellationError())
                        } else {
                            waiters.append((waiterId, cont))
                        }
                    }
                } onCancel: {
                    Task { @MainActor in
                        self.cancelWaiter(id: waiterId)
                    }
                }
            }

            func waitForArrivals(_ count: Int) async {
                while arrivalCount < count {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        if arrivalCount >= count {
                            cont.resume()
                        } else {
                            arrivalWaiters.append(cont)
                        }
                    }
                }
            }

            func open() {
                isOpen = true
                let current = waiters
                waiters.removeAll()
                for (_, cont) in current { cont.resume() }
            }

            private func cancelWaiter(id: UUID) {
                guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
                let (_, cont) = waiters.remove(at: idx)
                cont.resume(throwing: CancellationError())
            }
        }

        @MainActor
        final class StubProvider: AgentBackendProvider {
            let backend: CascadeBackend
            let cacheKey: String
            var supportsLocalAppFallback: Bool { false }
            var supportsReconnectRetry: Bool { false }
            var isConfiguredForAutoFallback: Bool { false }
            var unconfiguredErrorMessage: String? { nil }
            var settingsActionTitle: String? { nil }
            var shouldOpenAfterSend: Bool { false }

            var connectionWarning: BackendConnectionWarning?
            var connectionSucceededCount = 0
            var connectionFailedCount = 0

            var listCalls = 0
            var listGates: [AsyncGate] = []
            var listError: Error?
            var contextStartedWhileListInFlight = false
            var listInFlight = false
            var sessionsToReturn: [CascadeSession] = []
            var contextFetchArgs: [[String]] = []
            var contextsToReturn: [String: SessionContext] = [:]
            var onContextFetchComplete: (([String]) -> Void)?

            init(backend: CascadeBackend, cacheKey: String) {
                self.backend = backend
                self.cacheKey = cacheKey
            }

            func statusMenuTitle() -> String { "Stub" }
            func didSelectInStatusMenu(wasAlreadySelected: Bool) {}
            func openSettings() -> Bool { false }
            func composerPlaceholder(hasDirectRPC: Bool) -> String { "" }
            func contextCacheKey() -> String { cacheKey }
            func connect(forceRefresh: Bool) async throws -> CascadeConnection {
                CascadeConnection(port: 1, csrfToken: "x", generation: 1, conversationService: "svc")
            }
            func invalidateConnection(ifGeneration generation: UInt64) {}
            func shutdown() {}
            func didSendMessage(cascadeId: String, openOrFocus: Bool) {}
            func noteConnectionSucceeded() {
                connectionSucceededCount += 1
                connectionWarning = nil
            }
            func noteConnectionFailed(_ error: Error) {
                connectionFailedCount += 1
                connectionWarning = BackendConnectionWarning(summary: error.localizedDescription)
            }

            func listCustomSessions(limit: Int) async throws -> [CascadeSession]? {
                listCalls += 1
                listInFlight = true
                defer { listInFlight = false }
                if !listGates.isEmpty {
                    let gate = listGates.removeFirst()
                    try await gate.wait()
                }
                if let error = listError {
                    throw error
                }
                return Array(sessionsToReturn.prefix(limit))
            }

            func fetchSessionContexts(sessionIds: [String]) async -> [String: SessionContext]? {
                if listInFlight {
                    contextStartedWhileListInFlight = true
                }
                contextFetchArgs.append(sessionIds)
                var out: [String: SessionContext] = [:]
                for id in sessionIds {
                    if let ctx = contextsToReturn[id] {
                        out[id] = ctx
                    }
                }
                onContextFetchComplete?(sessionIds)
                return out
            }
        }

        let stubBackend = CascadeBackend(rawValue: "stub-cache-\(UUID().uuidString)", displayName: "Stub")
        let cacheKey = "stub:\(UUID().uuidString)"
        let stub = StubProvider(backend: stubBackend, cacheKey: cacheKey)
        let s1 = CascadeSession(id: "s1", title: "Alpha", lastModified: "2026-12-15T10:00:00Z")
        let s2 = CascadeSession(id: "s2", title: "Beta", lastModified: "2026-12-15T09:00:00Z")
        let s3 = CascadeSession(id: "s3", title: "Gamma", lastModified: "2026-12-15T11:00:00Z")
        stub.sessionsToReturn = [s1, s2]
        stub.contextsToReturn = [
            "s1": SessionContext(prompts: ["alpha prompt"]),
            "s2": SessionContext(prompts: ["beta prompt"]),
            "s3": SessionContext(prompts: ["gamma prompt"]),
        ]

        BackendRegistry.register(stub)
        defer {
            SessionContextLoader.invalidate(cacheKey: cacheKey)
            BackendRegistry.filterProviders { $0.backend != stubBackend }
        }

        // 1. Concurrent listSessions calls coalesce deterministically into a single fetch.
        let coalesceGate = AsyncGate()
        stub.listGates = [coalesceGate]
        let firstTask = Task { @MainActor in
            try await CascadeClient.listSessions(backend: stubBackend, limit: 40)
        }
        await coalesceGate.waitForArrivals(1)
        let secondTask = Task { @MainActor in
            try await CascadeClient.listSessions(backend: stubBackend, limit: 10)
        }
        await Task.yield()
        coalesceGate.open()
        let r1 = try await firstTask.value
        let r2 = try await secondTask.value
        #expect(stub.listCalls == 1)
        #expect(r1.map(\.id) == ["s1", "s2"])
        #expect(r2.map(\.id) == ["s1", "s2"])

        // 1b. A larger concurrent fetch superseding a smaller in-flight fetch resolves both cleanly.
        SessionContextLoader.invalidate(cacheKey: cacheKey)
        let smallGate = AsyncGate()
        let largeGate = AsyncGate()
        stub.listGates = [smallGate, largeGate]
        let smallTask = Task { @MainActor in
            try await CascadeClient.listSessions(backend: stubBackend, limit: 1)
        }
        await smallGate.waitForArrivals(1)
        let largeTask = Task { @MainActor in
            try await CascadeClient.listSessions(backend: stubBackend, limit: 40)
        }
        await largeGate.waitForArrivals(1)
        largeGate.open()
        let smallResult = try await smallTask.value
        let largeResult = try await largeTask.value
        #expect(smallResult.map(\.id) == ["s1"])
        #expect(largeResult.map(\.id) == ["s1", "s2"])
        let callsAfterSupersede = stub.listCalls

        // 1c. invalidateSessionCache cancels an in-flight fetch without restarting on the stale key.
        SessionContextLoader.invalidate(cacheKey: cacheKey)
        let invGate = AsyncGate()
        stub.listGates = [invGate]
        let invTask = Task { @MainActor in
            try await CascadeClient.listSessions(backend: stubBackend, limit: 40)
        }
        await invGate.waitForArrivals(1)
        CascadeClient.invalidateSessionCache(cacheKey: cacheKey)
        do {
            _ = try await invTask.value
            Issue.record("Expected CancellationError after invalidateSessionCache")
        } catch is CancellationError {
            // Expected.
        }
        #expect(stub.listCalls == callsAfterSupersede + 1)
        let callsAfterInv = stub.listCalls

        // 2. Fresh cache hit serves without calling provider again (and slices smaller limits).
        _ = try await CascadeClient.listSessions(backend: stubBackend, limit: 40)
        let callsAfterWarm = stub.listCalls
        #expect(callsAfterWarm == callsAfterInv + 1)
        let cachedSlice = try await CascadeClient.listSessions(backend: stubBackend, limit: 1)
        #expect(stub.listCalls == callsAfterWarm)
        #expect(cachedSlice.map(\.id) == ["s1"])
        #expect(CascadeClient.cachedSessions(for: stubBackend).map(\.id) == ["s1", "s2"])
        #expect(
            CascadeClient.cachedSessions(
                for: stubBackend,
                now: Date().addingTimeInterval(CascadeClient.sessionSeedTTL + 1.0)
            ).isEmpty
        )

        // 2b. Active connectionWarning hides cached seeds and forces a live fetch that clears it.
        stub.connectionWarning = BackendConnectionWarning(summary: "Tunnel expired")
        #expect(CascadeClient.cachedSessions(for: stubBackend).isEmpty)
        let succeededBeforeWarningRecovery = stub.connectionSucceededCount
        let recovered = try await CascadeClient.listSessions(backend: stubBackend, limit: 40, forceRefresh: false)
        #expect(stub.listCalls == callsAfterWarm + 1)
        #expect(stub.connectionSucceededCount == succeededBeforeWarningRecovery + 1)
        #expect(stub.connectionWarning == nil)
        #expect(recovered.map(\.id) == ["s1", "s2"])

        // 2c. A failing listSessions clears stale cached sessions and cleans up in-flight state.
        let failedBeforeError = stub.connectionFailedCount
        stub.listError = NSError(domain: "SnipTests", code: 503, userInfo: [NSLocalizedDescriptionKey: "offline"])
        do {
            _ = try await CascadeClient.listSessions(backend: stubBackend, limit: 40, forceRefresh: true)
            Issue.record("Expected provider error")
        } catch {
            // Expected.
        }
        #expect(stub.connectionFailedCount == failedBeforeError + 1)
        #expect(CascadeClient.cachedSessions(for: stubBackend).isEmpty)
        stub.listError = nil

        // 3. TTL expiry triggers a fresh fetch; forceRefresh also bypasses cache.
        stub.sessionsToReturn = [s3, s1, s2]
        let callsBeforeExpiry = stub.listCalls
        let afterRecovery = try await CascadeClient.listSessions(backend: stubBackend, limit: 40)
        #expect(stub.listCalls == callsBeforeExpiry + 1)
        #expect(afterRecovery.map(\.id) == ["s3", "s1", "s2"])
        #expect(stub.connectionWarning == nil)

        let afterExpiry = try await CascadeClient.listSessions(
            backend: stubBackend,
            limit: 40,
            now: Date().addingTimeInterval(CascadeClient.sessionFreshTTL + 1.0)
        )
        #expect(stub.listCalls == callsBeforeExpiry + 2)
        #expect(afterExpiry.map(\.id) == ["s3", "s1", "s2"])

        _ = try await CascadeClient.listSessions(backend: stubBackend, limit: 40, forceRefresh: true)
        #expect(stub.listCalls == callsBeforeExpiry + 3)

        // 4. SessionContextLoader keeps 45s TTL and fetches only missing IDs on partial hits.
        #expect(SessionContextLoader.freshTTL == 45.0)
        let ctx12 = await SessionContextLoader.fetch(backend: stubBackend, sessionIds: ["s1", "s2"])
        #expect(stub.contextFetchArgs == [["s1", "s2"]])
        #expect(ctx12["s1"]?.prompts == ["alpha prompt"])

        let ctx123 = await SessionContextLoader.fetch(
            backend: stubBackend,
            sessionIds: ["s1", "s2", "s3"],
            now: Date().addingTimeInterval(20.0)
        )
        #expect(stub.contextFetchArgs == [["s1", "s2"], ["s3"]])
        #expect(ctx123["s3"]?.prompts == ["gamma prompt"])

        // Full refresh after TTL expiry resets scannedIds so omitted IDs are re-fetched next time.
        _ = await SessionContextLoader.fetch(
            backend: stubBackend,
            sessionIds: ["s1"],
            now: Date().addingTimeInterval(SessionContextLoader.freshTTL + 5.0)
        )
        _ = await SessionContextLoader.fetch(
            backend: stubBackend,
            sessionIds: ["s1", "s2"]
        )
        #expect(stub.contextFetchArgs == [["s1", "s2"], ["s3"], ["s1"], ["s2"]])

        // 5. prewarm starts context refresh in parallel while listSessions is still in flight,
        //    then fetches only newly appeared session IDs once listSessions completes.
        SessionContextLoader.invalidate(cacheKey: cacheKey)
        #expect(CascadeClient.cachedSessions(for: stubBackend).isEmpty)
        CascadeClient.recordCachedSessions(
            [s1, s2],
            for: stubBackend,
            limit: 40,
            now: Date().addingTimeInterval(-(CascadeClient.sessionFreshTTL + 5.0))
        )
        let prewarmListGate = AsyncGate()
        let firstCtxDone = AsyncGate()
        let secondCtxDone = AsyncGate()
        stub.listGates = [prewarmListGate]
        stub.contextFetchArgs = []
        stub.contextStartedWhileListInFlight = false
        stub.onContextFetchComplete = { ids in
            if ids == ["s1", "s2"] {
                firstCtxDone.open()
            } else if ids == ["s3"] {
                secondCtxDone.open()
            }
        }
        let callsBeforePrewarm = stub.listCalls
        CascadeClient.prewarm(backend: stubBackend, limit: 40)
        await prewarmListGate.waitForArrivals(1)
        try await firstCtxDone.wait()
        prewarmListGate.open()
        try await secondCtxDone.wait()
        #expect(stub.listCalls == callsBeforePrewarm + 1)
        #expect(stub.contextStartedWhileListInFlight == true)
        #expect(stub.contextFetchArgs == [["s1", "s2"], ["s3"]])
    }
}
