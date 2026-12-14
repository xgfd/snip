import Foundation
import Testing
@testable import SnipCore

@Suite("BrainContextParser")
struct BrainContextParserTests {

    @Test("loads artifacts, userFacing metadata, summaries, and cleaned transcript messages")
    func loadsCompleteSessionContext() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("snip-brain-test-\(UUID().uuidString)", isDirectory: true)
        let cid = "session-alpha-123"
        let sessionDir = root.appendingPathComponent(cid, isDirectory: true)
        let logsDir = sessionDir.appendingPathComponent(".system_generated/logs", isDirectory: true)
        try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Created user-facing URL artifact
        try #"{"title":"Acme Voice Assistant: Q4 Demo","url":"https://docs.google.com/presentation/d/abc123XYZ/edit","description":"Fallback desc"}"#
            .write(to: sessionDir.appendingPathComponent("Deck.url.json"), atomically: true, encoding: .utf8)
        try #"{"userFacing":true,"summary":"Created slide deck for weekly eng sync","updatedAt":"2026-12-10T10:00:00Z"}"#
            .write(to: sessionDir.appendingPathComponent("Deck.url.json.metadata.json"), atomically: true, encoding: .utf8)

        // 2. Passive reference URL artifact
        try #"{"title":"Reference Doc","url":"https://example.com/ref"}"#
            .write(to: sessionDir.appendingPathComponent("Ref.url.json"), atomically: true, encoding: .utf8)
        try #"{"userFacing":false}"#
            .write(to: sessionDir.appendingPathComponent("Ref.url.json.metadata.json"), atomically: true, encoding: .utf8)

        // 3. Markdown artifact
        try "# Plan".write(to: sessionDir.appendingPathComponent("rollout_plan.md"), atomically: true, encoding: .utf8)

        // 4. Transcript log with USER_INPUT, PLANNER_RESPONSE, and noise events
        let lines = [
            #"{"type":"USER_INPUT","content":"<USER_REQUEST><snip-selection>app: Chrome</snip-selection>\nGenerate NeuralVoice Solstice audio demo</USER_REQUEST>"}"#,
            #"{"type":"TOOL_CALL","content":"ignored tool output"}"#,
            #"{"type":"PLANNER_RESPONSE","content":"Built [demo notes](file:///Users/alice/projects/notes.md) using NeuralVoice Solstice audio and linked https://status.example.com/rollout."}"#,
            #"{"type":"USER_INPUT","content":"<USER_REQUEST>Generate NeuralVoice Solstice audio demo</USER_REQUEST>"}"#,
        ].joined(separator: "\n") + "\n"
        try lines.write(to: logsDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let loaded = BrainContextParser.loadContexts(sessionIds: [cid, "missing-id"], roots: [root], configuration: .init())
        #expect(loaded.count == 1)
        let ctx = try #require(loaded[cid])

        #expect(ctx.artifacts.count == 3)
        let deck = try #require(ctx.artifacts.first { $0.title.contains("Acme Voice Assistant") })
        #expect(deck.userFacing == true)
        #expect(deck.url.contains("abc123XYZ"))

        let ref = try #require(ctx.artifacts.first { $0.title == "Reference Doc" })
        #expect(ref.userFacing == false)

        let md = try #require(ctx.artifacts.first { $0.title == "rollout plan" })
        #expect(md.userFacing == true)

        #expect(ctx.summaries.contains("Created slide deck for weekly eng sync"))

        // Duplicate USER_INPUT should be deduplicated and <snip-selection> stripped.
        #expect(ctx.prompts == ["Generate NeuralVoice Solstice audio demo"])

        // Markdown link label preserved, local file:///Users/... path stripped.
        #expect(ctx.replies.count == 1)
        let reply = ctx.replies[0]
        #expect(reply.contains("demo notes"))
        #expect(reply.contains("NeuralVoice Solstice"))
        #expect(reply.contains("https://status.example.com/rollout"))
        #expect(!reply.contains("/Users/alice/projects"))
    }

    @Test("preserves head and tail chunks when multi-byte UTF-8 spans the 16KB slice boundary")
    func handlesSplitUTF8AcrossHeadTailBoundary() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("snip-brain-utf8-\(UUID().uuidString)", isDirectory: true)
        let cid = "session-utf8-boundary"
        let sessionDir = root.appendingPathComponent(cid, isDirectory: true)
        let logsDir = sessionDir.appendingPathComponent(".system_generated/logs", isDirectory: true)
        try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        var lines: [String] = [
            #"{"type":"USER_INPUT","content":"<USER_REQUEST>Initial Riemann hypothesis prompt</USER_REQUEST>"}"#
        ]
        // Pad with 3-byte/4-byte UTF-8 characters so byte 16,384 lands mid-codepoint.
        let filler = String(repeating: "📌—ü", count: 80)
        for i in 0..<45 {
            lines.append(#"{"type":"TOOL_CALL","content":"pad_\#(i)_\#(filler)"}"#)
        }
        lines.append(#"{"type":"USER_INPUT","content":"<USER_REQUEST>Latest tail prompt after boundary</USER_REQUEST>"}"#)
        lines.append(#"{"type":"PLANNER_RESPONSE","content":"Final assistant reply mentioning Solstice voice synthesis."}"#)

        let content = lines.joined(separator: "\n") + "\n"
        #expect(content.utf8.count > 20_000)
        try content.write(to: logsDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let loaded = BrainContextParser.loadContexts(sessionIds: [cid], roots: [root], configuration: .init())
        let ctx = try #require(loaded[cid])
        #expect(ctx.prompts.contains("Initial Riemann hypothesis prompt"))
        #expect(ctx.prompts.contains("Latest tail prompt after boundary"))
        #expect(ctx.replies.contains { $0.contains("Solstice voice synthesis") })
    }

    @Test("enforces artifact, prompt, and reply caps and honors .md.metadata.json overrides")
    func enforcesCapsAndMarkdownMetadata() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("snip-brain-caps-\(UUID().uuidString)", isDirectory: true)
        let cid = "session-caps"
        let sessionDir = root.appendingPathComponent(cid, isDirectory: true)
        let logsDir = sessionDir.appendingPathComponent(".system_generated/logs", isDirectory: true)
        try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        for i in 1...15 {
            let name = String(format: "doc_%02d.md", i)
            try "# Doc \(i)".write(to: sessionDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
            if i == 1 {
                try #"{"userFacing":false,"summary":"Custom markdown summary override"}"#
                    .write(to: sessionDir.appendingPathComponent(name + ".metadata.json"), atomically: true, encoding: .utf8)
            }
        }

        var logLines: [String] = []
        for i in 1...6 {
            logLines.append(#"{"type":"USER_INPUT","content":"<USER_REQUEST>User prompt number \#(i)</USER_REQUEST>"}"#)
            logLines.append(#"{"type":"PLANNER_RESPONSE","content":"Assistant response message number \#(i) with details."}"#)
        }
        try (logLines.joined(separator: "\n") + "\n")
            .write(to: logsDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let loaded = BrainContextParser.loadContexts(sessionIds: [cid], roots: [root], configuration: .init())
        let ctx = try #require(loaded[cid])

        #expect(ctx.artifacts.count == 12)
        #expect(ctx.artifacts[0].title == "doc 01")
        #expect(ctx.artifacts[0].userFacing == false)
        #expect(ctx.summaries.contains("Custom markdown summary override"))
        #expect(ctx.prompts == ["User prompt number 1", "User prompt number 4", "User prompt number 5", "User prompt number 6"])
        #expect(ctx.replies.count == 3)
        #expect(ctx.replies.first?.contains("number 4") == true)
        #expect(ctx.replies.last?.contains("number 6") == true)
    }
}
