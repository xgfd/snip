import Foundation
import Testing
@testable import SnipCore

@Suite("SessionMatcher")
struct SessionMatcherTests {

    private static let publicRules = SessionMatcher.CompiledRules.publicDefaults

    private func makeIsolatedSuite() -> String {
        "com.snip.tests.\(UUID().uuidString)"
    }

    private func cleanupSuite(_ suite: String) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func sampleSessions() -> [CascadeSession] {
        [
            CascadeSession(
                id: "s-snip",
                title: "Install Snip",
                lastModified: "2026-12-10T15:00:00Z",
                lastUserViewTime: "2026-12-10T15:10:00Z"
            ),
            CascadeSession(
                id: "s-inbox",
                title: "Personal Inbox Agent",
                lastModified: "2026-12-10T14:50:00Z",
                lastUserViewTime: "2026-12-10T14:55:00Z"
            ),
            CascadeSession(
                id: "s-deck",
                title: "Weekly Eng Sync deck",
                lastModified: "2026-12-10T13:00:00Z",
                lastUserViewTime: "2026-12-10T13:15:00Z"
            ),
            CascadeSession(
                id: "s-rollout",
                title: "UI Update - Release Rollout Monitor",
                lastModified: "2026-12-08T10:00:00Z",
                lastUserViewTime: "2026-12-08T10:05:00Z"
            ),
            CascadeSession(
                id: "s-riemann",
                title: "Interactive Riemann Hypothesis Animation",
                lastModified: "2026-12-06T09:00:00Z",
                lastUserViewTime: "2026-12-06T09:30:00Z"
            ),
            CascadeSession(
                id: "s-deploy",
                title: "Cloud Deployment Notes",
                lastModified: "2026-12-09T11:00:00Z",
                lastUserViewTime: "2026-12-09T11:10:00Z"
            ),
        ]
    }

    private func sampleContexts() -> [String: SessionContext] {
        [
            "s-deck": SessionContext(
                artifacts: [
                    SessionArtifact(
                        title: "Acme Voice Assistant: Q4 Demo",
                        url: "https://docs.google.com/presentation/d/1deckID/edit",
                        userFacing: true
                    )
                ],
                summaries: ["Created Google Slides deck for weekly eng sync"],
                prompts: ["Build the Acme sync deck with voice demo"],
                replies: ["Generated the recording using NeuralVoice Solstice audio and embedded it in the deck."]
            ),
            "s-rollout": SessionContext(
                artifacts: [
                    SessionArtifact(
                        title: "Feature & Rollout Monitor",
                        url: "https://example.com/rollout-monitor",
                        userFacing: true
                    )
                ],
                prompts: ["Update the release rollout monitor timeline chart"],
                replies: ["Updated the rollout tracker web UI."]
            ),
            "s-deploy": SessionContext(
                artifacts: [
                    SessionArtifact(
                        title: "Acme Platform Cloud Deployment Guide",
                        url: "https://docs.google.com/document/d/1archDoc/edit",
                        userFacing: true
                    )
                ]
            ),
        ]
    }

    @Test("matches direct session title embedded in window title segments")
    func directWindowSegmentTitleMatch() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let input = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Antigravity",
                    bundleID: "com.google.antigravity",
                    windowTitle: "Antigravity - Install Snip - Workspace"
                )
            ]
        )
        let result = await SessionMatcher.bestMatch(
            input: input,
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(result.session?.id == "s-snip")
    }

    @Test("matches created user-facing Google Slides artifact after suffix stripping")
    func createdArtifactMatch() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let input = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "Acme Voice Assistant: Q4 Demo - Google Slides"
                )
            ]
        )
        let result = await SessionMatcher.bestMatch(
            input: input,
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(result.session?.id == "s-deck")
        #expect(result.reason == "Created this doc/page")
    }

    @Test("Jaccard mutual coverage gate rejects unrelated doc sharing only generic prefix")
    func unrelatedPrefixDocRejected() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let input = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "Acme Platform Quarterly Compliance Budget Review - Google Docs"
                )
            ]
        )
        let result = await SessionMatcher.bestMatch(
            input: input,
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(result.session == nil)
    }

    @Test("meta-word downweighting prevents generic OCR text from hijacking unrelated agent session")
    func metaWordDoesNotHijack() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let input = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [],
            ocrTexts: ["which agent did you use to create this recording?"]
        )
        let result = await SessionMatcher.bestMatch(
            input: input,
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(result.session?.id != "s-inbox")
    }

    @Test("rejects Calendar, Prime Video, and unrelated topic tabs to New Conversation")
    func noiseTabsFallBackToNewConversation() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let sessionsWithoutRiemann = sampleSessions().filter { $0.id != "s-riemann" }
        let noiseTitles = [
            "Google Calendar - Week of December 7, 2026",
            "Prime Video: Clarkson's Farm – Season 3",
            "Riemann Zeta & Riemann Hypothesis — Interactive Visual Notes",
        ]

        for title in noiseTitles {
            let input = SessionMatcher.QueryInput(
                backend: .antigravity,
                captures: [
                    SessionMatcher.CaptureSignal(
                        appName: "Google Chrome",
                        bundleID: "com.google.Chrome",
                        windowTitle: title
                    )
                ]
            )
            let result = await SessionMatcher.bestMatch(
                input: input,
                sessions: sessionsWithoutRiemann,
                contexts: sampleContexts(),
                suiteName: suite,
                rules: Self.publicRules
            )
            #expect(result.session == nil, "Expected nil for noise tab: \(title), got \(result.session?.title ?? "nil") (\(result.reason))")
        }
    }

    @Test("matches cold sessions like Riemann Hypothesis and Release Rollout Monitor")
    func coldSessionsMatchAccurately() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let riemannInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "Riemann Zeta & Riemann Hypothesis — Interactive Visual Notes"
                )
            ]
        )
        let riemannRes = await SessionMatcher.bestMatch(
            input: riemannInput,
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(riemannRes.session?.id == "s-riemann")

        let rolloutInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "Feature & Rollout Monitor · host"
                )
            ]
        )
        let rolloutRes = await SessionMatcher.bestMatch(
            input: rolloutInput,
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(rolloutRes.session?.id == "s-rollout")
    }

    @Test("matches assistant reply tokens and GitHub repo slugs")
    func replyTokensAndSlugCoverage() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let replyInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "NeuralVoice Solstice Audio"
                )
            ]
        )
        let replyRes = await SessionMatcher.bestMatch(
            input: replyInput,
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(replyRes.session?.id == "s-deck")

        let slugInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "Releases · xgfd/agent-snip"
                )
            ]
        )
        let slugRes = await SessionMatcher.bestMatch(
            input: slugInput,
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(slugRes.session?.id == "s-snip")
    }

    @Test("learned window affinity routes repeats and expires after TTL")
    func learnedWindowAffinityLifecycle() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let t0: TimeInterval = 1_800_000_000
        let cap = SessionMatcher.CaptureSignal(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            windowTitle: "Metrics Dashboard Console"
        )

        await MainActor.run {
            SessionMatcher.recordSend(
                backend: .antigravity,
                captures: [cap],
                ocrTexts: [],
                sessionId: "s-inbox",
                suiteName: suite,
                now: t0,
                rules: Self.publicRules
            )
        }

        // 1. Fresh repeat capture within TTL hits learned affinity.
        let freshRes = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(backend: .antigravity, captures: [cap]),
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            now: t0 + 300,
            rules: Self.publicRules
        )
        #expect(freshRes.session?.id == "s-inbox")

        // 2. After 6h affinity TTL expires, generic tab no longer routes via affinity.
        let expiredRes = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(backend: .antigravity, captures: [cap]),
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            now: t0 + 7 * 3600,
            rules: Self.publicRules
        )
        #expect(expiredRes.session == nil)
    }

    @Test("needsOCRFallback skips titled windows and descriptive files, triggers for generic captures")
    func ocrFallbackGating() {
        #expect(SessionMatcher.needsOCRFallback(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            windowTitle: "Feature & Rollout Monitor",
            rules: Self.publicRules
        ) == false)
        #expect(SessionMatcher.needsOCRFallback(
            appName: "Figma",
            bundleID: "com.figma.Desktop",
            windowTitle: nil,
            rules: Self.publicRules
        ) == false)
        #expect(SessionMatcher.needsOCRFallback(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            windowTitle: "New Tab",
            rules: Self.publicRules
        ) == true)
        #expect(SessionMatcher.needsOCRFallback(
            appName: "Antigravity",
            bundleID: "com.google.antigravity",
            windowTitle: "Antigravity",
            rules: Self.publicRules
        ) == true)

        #expect(SessionMatcher.needsOCRFallback(imageName: "Pasted image", rules: Self.publicRules) == true)
        #expect(SessionMatcher.needsOCRFallback(imageName: "Screenshot 2026-12-10 at 10.00.00.png", rules: Self.publicRules) == true)
        #expect(SessionMatcher.needsOCRFallback(imageName: "Screenshot-2026-12-10.png", rules: Self.publicRules) == true)
        #expect(SessionMatcher.needsOCRFallback(imageName: "screen-shot-01.png", rules: Self.publicRules) == true)
        #expect(SessionMatcher.needsOCRFallback(imageName: "architecture-diagram.png", rules: Self.publicRules) == false)
    }

    @Test("strips audio indicator and browser suffix in any order and matches public structured IDs")
    func browserAudioSuffixAndStructuredIDs() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let chromeAudioInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "(2) Acme Voice Assistant: Q4 Demo - Google Slides - Google Chrome 🔊"
                )
            ]
        )
        let audioRes = await SessionMatcher.bestMatch(
            input: chromeAudioInput,
            sessions: sampleSessions(),
            contexts: sampleContexts(),
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(audioRes.session?.id == "s-deck")
        #expect(audioRes.reason == "Created this doc/page")

        let docSessions = sampleSessions() + [
            CascadeSession(id: "s-doc", title: "Quarterly Roadmap", lastModified: "2026-12-10T11:00:00Z")
        ]
        let docContexts: [String: SessionContext] = [
            "s-doc": SessionContext(artifacts: [
                SessionArtifact(
                    title: "Roadmap",
                    url: "https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQrStUvWx/edit",
                    userFacing: true
                )
            ])
        ]
        let docInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            textSnippets: ["See https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQrStUvWx/edit"]
        )
        let docRes = await SessionMatcher.bestMatch(
            input: docInput,
            sessions: docSessions,
            contexts: docContexts,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(docRes.session?.id == "s-doc")
        #expect(docRes.reason == "Matched ticket/ID")
    }

    @Test("Jira ID matching is case-sensitive and textSnippets extract structured IDs")
    func caseSensitiveJiraAndTextSnippetIDs() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let sessions = sampleSessions() + [
            CascadeSession(id: "s-jira", title: "PROJ-4321 voice timeout fix", lastModified: "2026-12-10T12:00:00Z"),
            CascadeSession(id: "s-pr", title: "Review PR #42 auth refactor", lastModified: "2026-12-10T11:30:00Z"),
            CascadeSession(id: "s-tech", title: "UTF-16 encoding notes", lastModified: "2026-12-10T11:00:00Z"),
        ]
        let contexts: [String: SessionContext] = [
            "s-jira": SessionContext(prompts: ["Investigate PROJ-9876 on staging"]),
            "s-tech": SessionContext(prompts: ["Check utf-16 and sha-256 behavior on macos-14"]),
        ]

        // Uppercase Jira key matches as structured ID.
        let jiraRes = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(backend: .antigravity, ocrTexts: ["status of PROJ-4321"]),
            sessions: sessions,
            contexts: contexts,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(jiraRes.session?.id == "s-jira")
        #expect(jiraRes.reason == "Matched ticket/ID")

        // 2-digit PR #42 in captured text triggers structured ID extraction.
        let prRes = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(backend: .antigravity, ocrTexts: ["check PR #42 comments"]),
            sessions: sessions,
            contexts: contexts,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(prRes.session?.id == "s-pr")
        #expect(prRes.reason == "Matched ticket/ID")

        // Lowercase technical strings like utf-16 / sha-256 / macos-14 must NOT trigger ID match.
        let techRes = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(backend: .antigravity, ocrTexts: ["check sha-256 hash"]),
            sessions: sessions,
            contexts: contexts,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(techRes.reason != "Matched ticket/ID")

        // Attached textSnippets structured ID routes to the matching session.
        let snippetRes = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(
                backend: .antigravity,
                textSnippets: ["See ticket PROJ-9876 for full trace."]
            ),
            sessions: sessions,
            contexts: contexts,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(snippetRes.session?.id == "s-jira")
        #expect(snippetRes.reason == "Matched ticket/ID")
    }

    @Test("scoring is deterministic, isolates backends, expires vocab after 14d, and matches OCR artifacts")
    func determinismBackendIsolationVocabAndOCR() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let sessions = sampleSessions()
        let contexts = sampleContexts()
        let otherBackend = CascadeBackend(rawValue: "secondary", displayName: "Secondary")

        // 1. Deterministic scoring when exact window token and OCR prefix hit the same target token.
        let detInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "rollout monitor"
                )
            ],
            ocrTexts: ["rollouts monitoring"]
        )
        let baseline = await SessionMatcher.bestMatch(
            input: detInput,
            sessions: sessions,
            contexts: contexts,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(baseline.session?.id == "s-rollout")
        for _ in 0..<15 {
            let repeatRes = await SessionMatcher.bestMatch(
                input: detInput,
                sessions: sessions,
                contexts: contexts,
                suiteName: suite,
                rules: Self.publicRules
            )
            #expect(repeatRes.session?.id == baseline.session?.id)
            #expect(abs(repeatRes.score - baseline.score) < 1e-12)
        }

        // 2. Backend isolation + 14-day vocab TTL.
        let t0: TimeInterval = 1_800_000_000
        let cap = SessionMatcher.CaptureSignal(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            windowTitle: "Unique Staging Console"
        )
        await MainActor.run {
            SessionMatcher.recordSend(
                backend: otherBackend,
                captures: [cap],
                ocrTexts: ["quasar nebula telemetry"],
                sessionId: "s-inbox",
                suiteName: suite,
                now: t0,
                rules: Self.publicRules
            )
        }

        // Affinity recorded for another backend must not leak onto .antigravity.
        let otherBackendRes = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(backend: .antigravity, captures: [cap]),
            sessions: sessions,
            contexts: contexts,
            suiteName: suite,
            now: t0 + 60,
            rules: Self.publicRules
        )
        #expect(otherBackendRes.session == nil)

        // Learned OCR vocabulary hits within 14 days and expires after 15 days.
        let vocabHit = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(
                backend: otherBackend,
                captures: [
                    SessionMatcher.CaptureSignal(
                        appName: "Google Chrome",
                        bundleID: "com.google.Chrome",
                        windowTitle: "quasar nebula"
                    )
                ]
            ),
            sessions: sessions,
            contexts: contexts,
            suiteName: suite,
            now: t0 + 3 * 24 * 3600,
            rules: Self.publicRules
        )
        #expect(vocabHit.session?.id == "s-inbox")

        let vocabExpired = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(
                backend: otherBackend,
                captures: [
                    SessionMatcher.CaptureSignal(
                        appName: "Google Chrome",
                        bundleID: "com.google.Chrome",
                        windowTitle: "quasar nebula"
                    )
                ]
            ),
            sessions: sessions,
            contexts: contexts,
            suiteName: suite,
            now: t0 + 15 * 24 * 3600,
            rules: Self.publicRules
        )
        #expect(vocabExpired.session == nil)

        // 3. OCR-based created artifact matching.
        let ocrArtRes = await SessionMatcher.bestMatch(
            input: SessionMatcher.QueryInput(
                backend: .antigravity,
                ocrTexts: ["Acme Voice Assistant: Q4 Demo\nSlide 1 of 5"]
            ),
            sessions: sessions,
            contexts: contexts,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(ocrArtRes.session?.id == "s-deck")
        #expect(ocrArtRes.reason == "Created this doc/page")

        // 4. Deterministic prefix tie-breaking when two tokens in the same tier tie at 0.85.
        let tieSession = CascadeSession(id: "s-tie", title: "Deployer Pipeline", lastModified: "2026-12-10T15:00:00Z")
        let tieContext: [String: SessionContext] = [
            "s-tie": SessionContext(artifacts: [
                SessionArtifact(title: "Deploys Checklist", url: "", userFacing: true)
            ])
        ]
        let tieInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "deploy pipeline"
                )
            ]
        )
        let tieBase = await SessionMatcher.bestMatch(
            input: tieInput,
            sessions: [tieSession],
            contexts: tieContext,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(tieBase.session?.id == "s-tie")
        for _ in 0..<15 {
            let r = await SessionMatcher.bestMatch(
                input: tieInput,
                sessions: [tieSession],
                contexts: tieContext,
                suiteName: suite,
                rules: Self.publicRules
            )
            #expect(abs(r.score - tieBase.score) < 1e-12)
        }
    }

    @Test("recentCandidateSessions orders by max(lastUserViewTime, lastModified) and caps to limit")
    func recentCandidateOrdering() {
        let s1 = CascadeSession(id: "1", title: "Old mod, new view", lastModified: "2026-12-01T00:00:00Z", lastUserViewTime: "2026-12-10T12:00:00Z")
        let s2 = CascadeSession(id: "2", title: "Newest mod", lastModified: "2026-12-10T15:00:00Z", lastUserViewTime: "")
        let s3 = CascadeSession(id: "3", title: "Oldest", lastModified: "2026-12-02T00:00:00Z", lastUserViewTime: "2026-12-03T00:00:00Z")

        let top2 = SessionMatcher.recentCandidateSessions(from: [s3, s1, s2], limit: 2)
        #expect(top2.map(\.id) == ["2", "1"])
    }

    @Test("matches short 2-character CJK session titles and artifacts")
    func shortCJKSessionTitlesMatch() async {
        let suite = makeIsolatedSuite()
        defer { cleanupSuite(suite) }

        let cjkSessions = sampleSessions() + [
            CascadeSession(id: "s-explain", title: "解释", lastModified: "2026-12-13T22:00:00Z"),
            CascadeSession(id: "s-weekly", title: "项目推进", lastModified: "2026-12-13T21:00:00Z"),
        ]
        let cjkContexts = sampleContexts().merging([
            "s-weekly": SessionContext(artifacts: [
                SessionArtifact(title: "周报", url: "", userFacing: true)
            ])
        ]) { _, new in new }

        let titleInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Antigravity",
                    bundleID: "com.google.antigravity",
                    windowTitle: "解释 - Standalone - Antigravity"
                )
            ]
        )
        let titleRes = await SessionMatcher.bestMatch(
            input: titleInput,
            sessions: cjkSessions,
            contexts: cjkContexts,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(titleRes.session?.id == "s-explain")
        #expect(titleRes.reason == "Conversation open in window")

        let artInput = SessionMatcher.QueryInput(
            backend: .antigravity,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "周报 - Google Docs"
                )
            ]
        )
        let artRes = await SessionMatcher.bestMatch(
            input: artInput,
            sessions: cjkSessions,
            contexts: cjkContexts,
            suiteName: suite,
            rules: Self.publicRules
        )
        #expect(artRes.session?.id == "s-weekly")
        #expect(artRes.reason == "Created this doc/page")
    }
}
