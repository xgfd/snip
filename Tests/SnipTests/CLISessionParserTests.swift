import Foundation
import SnipCore
import Testing

@Suite("CLISessionParser")
struct CLISessionParserTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snip-cli-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("loads Claude Code sessions from sessions-index.json and live jsonl transcripts")
    func loadsClaudeSessions() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let projA = root.appendingPathComponent("projects/-Users-alice-code-webapp", isDirectory: true)
        let projB = root.appendingPathComponent("projects/-Users-alice-code-billing", isDirectory: true)
        try FileManager.default.createDirectory(at: projA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projB, withIntermediateDirectories: true)

        // Session 1: in sessions-index.json AND has live .jsonl with custom-title override.
        let sid1 = "11111111-1111-1111-1111-111111111111"
        let sidSidechain = "22222222-2222-2222-2222-222222222222"
        let indexJSON = """
        {
          "version": 1,
          "entries": [
            {
              "sessionId": "\(sid1)",
              "summary": "Old auto summary",
              "firstPrompt": "Fix checkout layout",
              "projectPath": "/Users/alice/code/webapp",
              "modified": "2026-06-01T09:00:00Z",
              "isSidechain": false
            },
            {
              "sessionId": "\(sidSidechain)",
              "summary": "Subagent task",
              "firstPrompt": "Run grep",
              "projectPath": "/Users/alice/code/webapp",
              "modified": "2026-06-01T12:00:00Z",
              "isSidechain": true
            }
          ]
        }
        """
        try Data(indexJSON.utf8).write(to: projA.appendingPathComponent("sessions-index.json"))

        let transcript1 = [
            #"{"type":"user","isMeta":true,"sessionId":"\#(sid1)","cwd":"/Users/alice/code/webapp","timestamp":"2026-06-01T08:59:00Z","message":{"role":"user","content":"<command-name>/clear</command-name>"}}"#,
            #"{"type":"user","sessionId":"\#(sid1)","cwd":"/Users/alice/code/webapp","timestamp":"2026-06-01T09:01:00Z","message":{"role":"user","content":"Fix checkout button alignment on Safari"}}"#,
            #"{"type":"assistant","sessionId":"\#(sid1)","timestamp":"2026-06-01T09:02:00Z","message":{"role":"assistant","content":[{"type":"text","text":"Updated flexbox gap in CheckoutBar.tsx so the button stays aligned."}]}}"#,
            #"{"type":"custom-title","sessionId":"\#(sid1)","customTitle":"Checkout Safari Alignment","timestamp":"2026-06-01T09:05:00Z"}"#,
        ].joined(separator: "\n") + "\n"
        try Data(transcript1.utf8).write(to: projA.appendingPathComponent("\(sid1).jsonl"))

        // Subagent file must be ignored.
        try Data(#"{"type":"user","sessionId":"agent-999","timestamp":"2026-06-01T15:00:00Z","message":{"role":"user","content":"Internal subagent prompt"}}"# .utf8)
            .write(to: projA.appendingPathComponent("agent-999.jsonl"))

        // Session 2: brand-new unindexed .jsonl in second project.
        let sid2 = "33333333-3333-3333-3333-333333333333"
        let transcript2 = [
            #"{"type":"user","sessionId":"\#(sid2)","cwd":"/Users/alice/code/billing","timestamp":"2026-06-02T10:00:00Z","message":{"role":"user","content":[{"type":"text","text":"Investigate Stripe webhook retry loop"}]}}"#,
            #"{"type":"assistant","sessionId":"\#(sid2)","timestamp":"2026-06-02T10:01:00Z","message":{"role":"assistant","content":[{"type":"text","text":"Found missing idempotency key in invoice webhook handler."}]}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(transcript2.utf8).write(to: projB.appendingPathComponent("\(sid2).jsonl"))

        let entries = CLISessionParser.loadClaudeSessions(claudeDir: root, limit: 10)
        #expect(entries.count == 2)

        // Most recent first (sid2 then sid1).
        #expect(entries[0].session.id == sid2)
        #expect(entries[0].session.title == "Investigate Stripe webhook retry loop")
        #expect(entries[0].session.workingDirectory == "/Users/alice/code/billing")
        #expect(entries[0].context.summaries.contains("billing"))
        #expect(entries[0].context.replies.first?.contains("idempotency") == true)

        #expect(entries[1].session.id == sid1)
        #expect(entries[1].session.title == "Checkout Safari Alignment")
        #expect(entries[1].session.workingDirectory == "/Users/alice/code/webapp")
        #expect(entries[1].context.prompts == ["Fix checkout button alignment on Safari"])
    }

    @Test("loads Codex CLI rollout sessions, overlays session_index.jsonl, and filters noise/archived/subagents")
    func loadsCodexSessions() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let dayDir = root.appendingPathComponent("sessions/2026/06/05", isDirectory: true)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

        let sidNamed = "0194b1e8-aaaa-7000-8000-000000000001"
        let sidArchived = "0194b1e8-bbbb-7000-8000-000000000002"
        let sidSubagent = "0194b1e8-cccc-7000-8000-000000000003"
        let sidUnnamed = "0194b1e8-dddd-7000-8000-000000000004"

        let indexLines = [
            #"{"id":"\#(sidNamed)","thread_name":"Old Thread Name","updated_at":"2026-06-05T08:00:00Z"}"#,
            #"{"id":"\#(sidNamed)","thread_name":"Auth Token Refresh","updated_at":"2026-06-05T11:30:00Z"}"#,
            #"{"id":"\#(sidArchived)","thread_name":"Archived Chat","updated_at":"2026-06-05T12:00:00Z","archived":true}"#,
        ].joined(separator: "\n") + "\n"
        try Data(indexLines.utf8).write(to: root.appendingPathComponent("session_index.jsonl"))

        let rolloutNamed = [
            #"{"timestamp":"2026-06-05T10:00:00Z","type":"session_meta","payload":{"id":"\#(sidNamed)","cwd":"/Users/alice/code/auth-svc","timestamp":"2026-06-05T10:00:00Z"}}"#,
            #"{"timestamp":"2026-06-05T10:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>\n  <cwd>/Users/alice/code/auth-svc</cwd>\n</environment_context>"}]}}"#,
            #"{"timestamp":"2026-06-05T10:00:02Z","type":"event_msg","payload":{"type":"user_message","message":"Fix OAuth refresh race condition"}}"#,
            #"{"timestamp":"2026-06-05T10:00:10Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Added single-flight mutex around refreshToken() calls."}]}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(rolloutNamed.utf8).write(to: dayDir.appendingPathComponent("rollout-2026-06-05-\(sidNamed).jsonl"))

        let rolloutArchived = [
            #"{"timestamp":"2026-06-05T11:00:00Z","type":"session_meta","payload":{"id":"\#(sidArchived)","cwd":"/Users/alice/code/old"}}"#,
            #"{"timestamp":"2026-06-05T11:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"Old archived request"}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(rolloutArchived.utf8).write(to: dayDir.appendingPathComponent("rollout-2026-06-05-\(sidArchived).jsonl"))

        let rolloutSubagent = [
            #"{"timestamp":"2026-06-05T12:00:00Z","type":"session_meta","payload":{"id":"\#(sidSubagent)","cwd":"/Users/alice/code/auth-svc","source":{"subagent":"worker"}}}"#,
            #"{"timestamp":"2026-06-05T12:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"Subagent worker task"}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(rolloutSubagent.utf8).write(to: dayDir.appendingPathComponent("rollout-2026-06-05-\(sidSubagent).jsonl"))

        let rolloutUnnamed = [
            #"{"timestamp":"2026-06-05T09:00:00Z","type":"session_meta","payload":{"id":"\#(sidUnnamed)","cwd":"/Users/alice/code/metrics-ui"}}"#,
            #"{"timestamp":"2026-06-05T09:00:05Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Add latency p99 chart tooltip"}]}}"#,
        ].joined(separator: "\n") + "\n"
        try Data(rolloutUnnamed.utf8).write(to: dayDir.appendingPathComponent("rollout-2026-06-05-\(sidUnnamed).jsonl"))

        // Also verify CODEX_HOME environment override works when codexDir is nil.
        let entries = CLISessionParser.loadCodexSessions(
            codexDir: nil,
            environment: ["CODEX_HOME": root.path],
            limit: 10
        )
        #expect(entries.count == 2)
        #expect(entries[0].session.id == sidNamed)
        #expect(entries[0].session.title == "Auth Token Refresh")
        #expect(entries[0].session.workingDirectory == "/Users/alice/code/auth-svc")
        #expect(entries[0].context.prompts == ["Fix OAuth refresh race condition"])
        #expect(entries[0].context.replies.first?.contains("single-flight mutex") == true)
        #expect(entries[0].context.summaries.contains("auth-svc"))

        #expect(entries[1].session.id == sidUnnamed)
        #expect(entries[1].session.title == "Add latency p99 chart tooltip")
        #expect(entries[1].session.workingDirectory == "/Users/alice/code/metrics-ui")
    }

    @Test("builds safe CLI prompts, commands, and POSIX-quoted launch scripts for Claude Code and Codex CLI")
    func buildsCommandsAndScripts() {
        let dir = URL(fileURLWithPath: "/tmp/snip/run-1", isDirectory: true)
        let img1 = dir.appendingPathComponent("snip-1.png")
        let img2 = dir.appendingPathComponent("snip-2.png")
        let txt = dir.appendingPathComponent("3-error.log")

        let attachments = [
            CLIAttachment(index: 1, imagePath: img1, displayName: "Region 400×300", captureMarkdown: "<snip-selection index=\"#1\">\napp: Safari\n</snip-selection>"),
            CLIAttachment(index: 2, imagePath: img2, displayName: "Pasted image"),
            CLIAttachment(index: 3, textPath: txt, displayName: "error.log"),
        ]

        let claudePrompt = CLISessionParser.buildPrompt(
            kind: .claudeCode,
            attachments: attachments,
            userPrompt: "- compare #1 and #2 with #3"
        )
        #expect(claudePrompt.contains(img1.path))
        #expect(claudePrompt.contains(img2.path))
        #expect(claudePrompt.contains(txt.path))
        #expect(claudePrompt.contains("- compare #1 and #2 with #3"))

        let claudeResumeArgs = CLISessionParser.buildCommand(
            kind: .claudeCode,
            executablePath: "/Users/alice/.local/bin/claude",
            attachmentsDirectory: dir,
            imagePaths: [img1, img2],
            sessionId: "sess-123",
            prompt: claudePrompt
        )
        #expect(claudeResumeArgs == [
            "/Users/alice/.local/bin/claude",
            "--add-dir", dir.path,
            "--resume", "sess-123",
            "--", claudePrompt,
        ])

        let codexPrompt = CLISessionParser.buildPrompt(
            kind: .codex,
            attachments: attachments,
            userPrompt: ""
        )
        #expect(codexPrompt.contains("Please inspect these 3 attachments."))
        #expect(codexPrompt.contains(txt.path))

        let codexResumeArgs = CLISessionParser.buildCommand(
            kind: .codex,
            executablePath: "/opt/homebrew/bin/codex",
            attachmentsDirectory: dir,
            imagePaths: [img1, img2],
            sessionId: "0194-codex",
            prompt: codexPrompt
        )
        #expect(codexResumeArgs == [
            "/opt/homebrew/bin/codex",
            "resume",
            "-i", img1.path,
            "-i", img2.path,
            "--add-dir", dir.path,
            "--", "0194-codex", codexPrompt,
        ])

        let codexNewArgs = CLISessionParser.buildCommand(
            kind: .codex,
            executablePath: "/opt/homebrew/bin/codex",
            attachmentsDirectory: dir,
            imagePaths: [img1],
            sessionId: nil,
            prompt: "- check this"
        )
        #expect(codexNewArgs == [
            "/opt/homebrew/bin/codex",
            "-i", img1.path,
            "--add-dir", dir.path,
            "--", "- check this",
        ])

        let trickyPrompt = "fix 'quote' & $(whoami) `id`\nline2"
        let script = CLISessionParser.buildLaunchScript(
            workingDirectory: "/Users/alice/my 'project'",
            executablePath: "/opt/homebrew/bin/claude",
            arguments: ["/opt/homebrew/bin/claude", "--", trickyPrompt]
        )
        #expect(script.hasPrefix("#!/bin/zsh\n"))
        #expect(script.contains("cd '/Users/alice/my '\\''project'\\''' 2>/dev/null || cd \"$HOME\""))
        #expect(script.contains("exec '/opt/homebrew/bin/claude' '--' 'fix '\\''quote'\\'' & $(whoami) `id`\nline2'"))
    }

    @Test("resolves CLI executables across PATH, ~/.local/bin, and newest nvm node version")
    func resolvesExecutables() throws {
        let fakeHome = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        let oldNvm = fakeHome.appendingPathComponent(".nvm/versions/node/v18.20.0/bin", isDirectory: true)
        let newNvm = fakeHome.appendingPathComponent(".nvm/versions/node/v22.14.0/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: oldNvm, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newNvm, withIntermediateDirectories: true)

        let oldBin = oldNvm.appendingPathComponent("codex-test-bin")
        let newBin = newNvm.appendingPathComponent("codex-test-bin")
        try Data("#!/bin/sh\n".utf8).write(to: oldBin)
        try Data("#!/bin/sh\n".utf8).write(to: newBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: oldBin.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBin.path)

        let resolved = CLISessionParser.resolveExecutable(
            named: "codex-test-bin",
            environment: ["PATH": "/nonexistent"],
            homeDirectory: fakeHome
        )
        #expect(resolved == newBin.path)

        // Non-executable file is skipped.
        let localBinDir = fakeHome.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBinDir, withIntermediateDirectories: true)
        let nonExec = localBinDir.appendingPathComponent("nonexec-test-bin")
        try Data("not executable".utf8).write(to: nonExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)

        let missing = CLISessionParser.resolveExecutable(
            named: "nonexec-test-bin",
            environment: ["PATH": "/nonexistent"],
            homeDirectory: fakeHome
        )
        #expect(missing == nil)
    }

    @Test("SessionMatcher routes screenshots to parsed Claude Code CLI sessions")
    func autoMatchesClaudeSession() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let proj = root.appendingPathComponent("projects/-Users-alice-code-checkout-ui", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        let sid = "44444444-4444-4444-4444-444444444444"
        let transcript = [
            #"{"type":"user","sessionId":"\#(sid)","cwd":"/Users/alice/code/checkout-ui","timestamp":"2026-06-10T10:00:00Z","message":{"role":"user","content":"Fix Stripe Checkout PaymentModal dark mode border"}}"#,
            #"{"type":"custom-title","sessionId":"\#(sid)","customTitle":"Stripe PaymentModal Dark Mode","timestamp":"2026-06-10T10:05:00Z"}"#,
        ].joined(separator: "\n") + "\n"
        try Data(transcript.utf8).write(to: proj.appendingPathComponent("\(sid).jsonl"))

        let entries = CLISessionParser.loadClaudeSessions(claudeDir: root, limit: 10)
        let sessions = entries.map(\.session)
        let contexts = Dictionary(uniqueKeysWithValues: entries.map { ($0.session.id, $0.context) })

        let suite = "snip.tests.cli.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let input = SessionMatcher.QueryInput(
            backend: .claudeCLI,
            captures: [
                SessionMatcher.CaptureSignal(
                    appName: "Google Chrome",
                    bundleID: "com.google.Chrome",
                    windowTitle: "Stripe PaymentModal Dark Mode - localhost:3000 - Google Chrome"
                )
            ],
            textSnippets: ["the border still looks bright"]
        )

        let result = await SessionMatcher.bestMatch(
            input: input,
            sessions: sessions,
            contexts: contexts,
            suiteName: suite
        )
        #expect(result.session?.id == sid)
    }
}
