import XCTest
@testable import OpenCodeCore

/// Runner trong bộ nhớ để test tool/agent mà không cần iSH.
final class MockWorkspaceRunner: WorkspaceRunner, @unchecked Sendable {
    var files: [String: String] = [:]
    var commands: [String] = []
    var commandResults: [String: WorkspaceCommandOutput] = [:]

    func run(command: String, workdir: String?, timeout: TimeInterval) async throws -> WorkspaceCommandOutput {
        commands.append(command)
        if let match = commandResults.first(where: { command.contains($0.key) }) {
            return match.value
        }
        return WorkspaceCommandOutput(stdout: "ok", stderr: "", exitCode: 0)
    }

    func readFile(_ path: String) async throws -> String {
        guard let content = files[path] else {
            throw OpenCodeError.toolFailed(tool: "read", message: "no such file: \(path)")
        }
        return content
    }

    func writeFile(_ path: String, content: String) async throws {
        files[path] = content
    }

    func listDirectory(_ path: String) async throws -> [String] {
        files.keys.filter { $0.hasPrefix(path) }.map { String($0.dropFirst(path.count)) }
    }

    func glob(pattern: String, path: String?, includeHidden: Bool, limit: Int) async throws -> [String] {
        let root = path ?? "/"
        return files.keys.filter { $0.hasPrefix(root) }.prefix(limit).map { $0 }
    }

    func grep(pattern: String, path: String?, glob: String?, literal: Bool,
              caseSensitive: Bool, limit: Int) async throws -> [String] {
        files.filter { $0.value.contains(pattern) }.keys.prefix(limit).map { $0 }
    }

    func workspaceRoot(sessionID: String) -> String {
        WorkspacePath.root(sessionID: sessionID)
    }
}

// MARK: - Permission policy

final class PermissionPolicyTests: XCTestCase {

    func testReadAllowedByDefault() {
        let policy = PermissionPolicy()
        XCTAssertEqual(policy.decide(tool: "read", arguments: ["path": "/x"]).action, .allow)
    }

    func testWriteInsideWorkspaceAllowed() {
        let policy = PermissionPolicy()
        let decision = policy.decide(tool: "write",
                                     arguments: ["path": "/var/minis/workspace/ses_1/a.txt"])
        XCTAssertEqual(decision.action, .allow)
    }

    func testWriteOutsideWorkspaceAsks() {
        let policy = PermissionPolicy()
        let decision = policy.decide(tool: "write", arguments: ["path": "/etc/passwd"])
        XCTAssertEqual(decision.action, .ask)
    }

    func testDestructiveShellAsks() {
        let policy = PermissionPolicy()
        XCTAssertEqual(policy.decide(tool: "shell", arguments: ["command": "rm -rf /tmp/x"]).action, .ask)
        XCTAssertEqual(policy.decide(tool: "shell", arguments: ["command": "ls -la"]).action, .allow)
    }

    func testICTRLAlwaysAsks() {
        let policy = PermissionPolicy()
        XCTAssertEqual(policy.decide(tool: "ictrl_tap", arguments: ["x": 1, "y": 2]).action, .ask)
        XCTAssertEqual(policy.decide(tool: "ictrl_call", arguments: ["method": "reboot"]).action, .ask)
    }

    func testWildcardMatcher() {
        XCTAssertTrue(PermissionPolicy.matchesWildcard("*rm -rf*", "sudo rm -rf /"))
        XCTAssertFalse(PermissionPolicy.matchesWildcard("*rm -rf*", "ls"))
        XCTAssertTrue(PermissionPolicy.matchesWildcard("/var/minis/workspace/*", "/var/minis/workspace/a/b"))
        XCTAssertTrue(PermissionPolicy.matchesWildcard("*.swift", "a/b/c.swift"))
        XCTAssertFalse(PermissionPolicy.matchesWildcard("*.swift", "a/b/c.swift.bak"))
    }

    func testUnknownToolFallsBackToDefault() {
        let policy = PermissionPolicy(rules: [], defaultAction: .deny)
        XCTAssertEqual(policy.decide(tool: "mystery", arguments: [:]).action, .deny)
    }
}

// MARK: - Diff

final class DiffGeneratorTests: XCTestCase {

    func testAddedLinesOnly() {
        let diff = DiffGenerator.unifiedDiff(path: "a.txt", old: "one\ntwo", new: "one\ntwo\nthree")
        XCTAssertEqual(diff.added, 1)
        XCTAssertEqual(diff.removed, 0)
        let rendered = DiffGenerator.renderUnified(diff)
        XCTAssertTrue(rendered.contains("+three"))
        XCTAssertTrue(rendered.contains("--- a/a.txt"))
        XCTAssertTrue(rendered.contains("+++ b/a.txt"))
    }

    func testRemovedAndChanged() {
        let diff = DiffGenerator.unifiedDiff(path: "b.txt", old: "a\nb\nc", new: "a\nB\nc")
        XCTAssertEqual(diff.added, 1)
        XCTAssertEqual(diff.removed, 1)
    }

    func testIdenticalProducesNoHunks() {
        let diff = DiffGenerator.unifiedDiff(path: "c.txt", old: "same", new: "same")
        XCTAssertTrue(diff.isEmpty)
        XCTAssertEqual(DiffGenerator.renderUnified(diff), "")
    }

    func testHunkHeaderCounts() {
        let old = (1...20).map { "line\($0)" }.joined(separator: "\n")
        var lines = old.components(separatedBy: "\n")
        lines[9] = "CHANGED"
        let new = lines.joined(separator: "\n")
        let diff = DiffGenerator.unifiedDiff(path: "d.txt", old: old, new: new, context: 3)
        let hunk = try! XCTUnwrap(diff.hunks.first)
        XCTAssertEqual(hunk.oldCount, hunk.lines.filter { $0.kind != .added }.count)
        XCTAssertEqual(hunk.newCount, hunk.lines.filter { $0.kind != .removed }.count)
    }

    func testSideBySidePairsChangedLines() {
        let diff = DiffGenerator.unifiedDiff(path: "e.txt", old: "a\nb", new: "a\nB")
        let rows = DiffGenerator.sideBySide(diff)
        XCTAssertTrue(rows.contains { $0.kind == .changed && $0.left == "b" && $0.right == "B" })
    }

    func testLargeFileIsTruncatedNotHanging() {
        let old = (0..<5000).map { "l\($0)" }.joined(separator: "\n")
        let diff = DiffGenerator.unifiedDiff(path: "big.txt", old: old, new: "x")
        XCTAssertTrue(diff.truncated)
    }
}

// MARK: - Skills

final class MinisSkillLoaderTests: XCTestCase {

    private func makeTempSkills(_ files: [String: String]) throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("skills-\(UUID().uuidString)")
        for (path, content) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    func testParsesValidSkill() throws {
        let raw = """
        ---
        name: pdf-converter
        description: >
          Convert PDF files to text or images using local tools.
        compatibility: Python 3.10+
        ---

        # PDF Converter

        Use scripts/convert.py.
        """
        let skill = try MinisSkillLoader.parse(raw, directory: "pdf-converter")
        XCTAssertEqual(skill.name, "pdf-converter")
        XCTAssertTrue(skill.description.contains("Convert PDF files"))
        XCTAssertEqual(skill.compatibility, "Python 3.10+")
        XCTAssertTrue(skill.body.contains("# PDF Converter"))
    }

    func testRejectsMissingFrontmatter() {
        XCTAssertThrowsError(try MinisSkillLoader.parse("# No frontmatter", directory: "x"))
    }

    func testRejectsInvalidName() {
        let raw = """
        ---
        name: PDF_Converter
        description: x
        ---
        body
        """
        XCTAssertThrowsError(try MinisSkillLoader.parse(raw, directory: "PDF_Converter"))
    }

    func testRejectsMissingDescription() {
        let raw = """
        ---
        name: ok-name
        ---
        body
        """
        XCTAssertThrowsError(try MinisSkillLoader.parse(raw, directory: "ok-name"))
    }

    func testRejectsOverlongDescription() {
        let raw = """
        ---
        name: ok-name
        description: \(String(repeating: "a", count: 1100))
        ---
        body
        """
        XCTAssertThrowsError(try MinisSkillLoader.parse(raw, directory: "ok-name"))
    }

    func testMetadataPromptIsLevel1Only() async throws {
        let root = try makeTempSkills([
            "one/SKILL.md": "---\nname: one\ndescription: First skill.\n---\nSECRET BODY ONE",
            "two/SKILL.md": "---\nname: two\ndescription: Second skill.\n---\nSECRET BODY TWO",
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let loader = MinisSkillLoader(source: LocalSkillSource(root: root))
        let prompt = await loader.metadataPrompt()
        XCTAssertTrue(prompt.contains("one"))
        XCTAssertTrue(prompt.contains("First skill."))
        // Tầng 1 KHÔNG được chứa body.
        XCTAssertFalse(prompt.contains("SECRET BODY ONE"))

        let body = try await loader.loadBody(name: "one")
        XCTAssertTrue(body.contains("SECRET BODY ONE"))
    }

    func testLoadResourceBlocksTraversal() async throws {
        let root = try makeTempSkills(["one/SKILL.md": "---\nname: one\ndescription: d\n---\nb"])
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = MinisSkillLoader(source: LocalSkillSource(root: root))
        do {
            _ = try await loader.loadResource(skill: "one", relativePath: "../../etc/passwd")
            XCTFail("phải chặn ..")
        } catch { /* expected */ }
    }
}

// MARK: - Compaction

final class ContextCompactionTests: XCTestCase {

    func testNoCompactionWhenSmall() {
        let messages = (0..<5).map { _ in OpenCodeMessage.user("hi") }
        let plan = ContextCompaction.plan(messages: messages, contextWindow: 200_000)
        XCTAssertFalse(plan.needsCompaction)
    }

    func testCompactionTriggersAndKeepsRecent() {
        let big = String(repeating: "x", count: 40_000)
        let messages = (0..<40).map { _ in OpenCodeMessage.user(big) }
        let plan = ContextCompaction.plan(messages: messages, contextWindow: 32_000, keepRecentMessages: 10)
        XCTAssertTrue(plan.needsCompaction)
        XCTAssertEqual(plan.messagesToKeep.count, 10)
        XCTAssertEqual(plan.messagesToSummarize.count, 30)
    }

    func testCutNeverSplitsToolResults() {
        var messages: [OpenCodeMessage] = []
        for _ in 0..<30 {
            messages.append(OpenCodeMessage(role: .assistant,
                                            parts: [.toolCall(id: "c", name: "shell", argumentsJSON: "{}")]))
            messages.append(OpenCodeMessage(role: .tool,
                                            parts: [.toolResult(toolCallID: "c", content: String(repeating: "y", count: 5000), isError: false)]))
        }
        let plan = ContextCompaction.plan(messages: messages, contextWindow: 8_000, keepRecentMessages: 5)
        if plan.needsCompaction, let firstKept = plan.messagesToKeep.first {
            XCTAssertNotEqual(firstKept.role, .tool, "không được bắt đầu bằng tool_result mồ côi")
        }
    }

    func testVietnameseTextEstimatesHigherThanLatin() {
        let latin = ContextCompaction.estimateText(String(repeating: "a", count: 1000))
        let vietnamese = ContextCompaction.estimateText(String(repeating: "ế", count: 1000))
        XCTAssertGreaterThan(vietnamese, latin)
    }
}

// MARK: - Tool registry

final class ToolRegistryTests: XCTestCase {

    private func makeRegistry(runner: MockWorkspaceRunner,
                              policy: PermissionPolicy = PermissionPolicy(rules: [], defaultAction: .allow))
        -> OpenCodeToolRegistry {
        OpenCodeToolRegistry(runner: runner, policy: policy)
    }

    func testWriteThenRead() async throws {
        let runner = MockWorkspaceRunner()
        let registry = makeRegistry(runner: runner)
        let session = "ses_test"

        let write = await registry.execute(
            call: OpenCodeToolCall(id: "1", name: "write",
                                   argumentsJSON: #"{"path":"/var/minis/workspace/ses_test/a.txt","content":"hello"}"#),
            sessionID: session)
        XCTAssertFalse(write.isError)
        XCTAssertEqual(runner.files["/var/minis/workspace/ses_test/a.txt"], "hello")

        let read = await registry.execute(
            call: OpenCodeToolCall(id: "2", name: "read",
                                   argumentsJSON: #"{"path":"/var/minis/workspace/ses_test/a.txt"}"#),
            sessionID: session)
        XCTAssertTrue(read.content.contains("hello"))
    }

    func testEditRequiresUniqueMatch() async throws {
        let runner = MockWorkspaceRunner()
        let path = "/var/minis/workspace/ses_test/b.txt"
        runner.files[path] = "foo foo"
        let registry = makeRegistry(runner: runner)

        let ambiguous = await registry.execute(
            call: OpenCodeToolCall(id: "1", name: "edit",
                                   argumentsJSON: #"{"path":"\#(path)","oldString":"foo","newString":"bar"}"#),
            sessionID: "ses_test")
        XCTAssertTrue(ambiguous.isError)

        let replaceAll = await registry.execute(
            call: OpenCodeToolCall(id: "2", name: "edit",
                                   argumentsJSON: #"{"path":"\#(path)","oldString":"foo","newString":"bar","replaceAll":true}"#),
            sessionID: "ses_test")
        XCTAssertFalse(replaceAll.isError)
        XCTAssertEqual(runner.files[path], "bar bar")
    }

    func testBashAliasRoutesToShell() async throws {
        let runner = MockWorkspaceRunner()
        let registry = makeRegistry(runner: runner)
        _ = await registry.execute(
            call: OpenCodeToolCall(id: "1", name: "bash", argumentsJSON: #"{"command":"echo hi"}"#),
            sessionID: "ses_test")
        XCTAssertEqual(runner.commands.first, "echo hi")
    }

    func testDeniedToolNeverRuns() async throws {
        let runner = MockWorkspaceRunner()
        let policy = PermissionPolicy(rules: [.init(tool: "shell", pattern: "*", action: .deny)],
                                      defaultAction: .allow)
        let registry = OpenCodeToolRegistry(runner: runner, policy: policy)
        let result = await registry.execute(
            call: OpenCodeToolCall(id: "1", name: "shell", argumentsJSON: #"{"command":"ls"}"#),
            sessionID: "ses_test")
        XCTAssertTrue(result.isError)
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testPathTraversalIsRejected() async throws {
        let runner = MockWorkspaceRunner()
        let registry = makeRegistry(runner: runner)
        let result = await registry.execute(
            call: OpenCodeToolCall(id: "1", name: "write",
                                   argumentsJSON: #"{"path":"/etc/passwd","content":"x"}"#),
            sessionID: "ses_test")
        XCTAssertTrue(result.isError)
    }

    func testDefinitionsMatchUpstreamNames() async throws {
        let registry = makeRegistry(runner: MockWorkspaceRunner())
        let names = await registry.definitions(sessionID: "ses_test", includeICTRL: false).map(\.name)
        for expected in ["shell", "read", "write", "edit", "glob", "grep", "webfetch", "todowrite"] {
            XCTAssertTrue(names.contains(expected), "thiếu tool \(expected)")
        }
        XCTAssertFalse(names.contains("bash"), "upstream dùng `shell`, không phải `bash`")
    }
}

// MARK: - Wire bodies

final class WireBodyTests: XCTestCase {

    private func request(tools: Bool = false, quirks: ProviderQuirks = .default) -> WireRequest {
        WireRequest(model: "m", system: "sys",
                    messages: [.user("hi")],
                    tools: tools ? [OpenCodeToolDefinition(name: "read", description: "d",
                                                          schema: .object(properties: [("path", .string())],
                                                                          required: ["path"]))] : [],
                    maxTokens: 100, stream: true, quirks: quirks, affinity: "ses_aff")
    }

    func testOpenAIChatBody() throws {
        let body = try OpenAIChatWire().makeBody(request(tools: true))
        let object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(object["model"] as? String, "m")
        XCTAssertEqual(object["stream"] as? Bool, true)
        XCTAssertEqual(object["max_tokens"] as? Int, 100)
        XCTAssertEqual(object["prompt_cache_key"] as? String, "ses_aff")
        XCTAssertEqual(object["store"] as? Bool, false)
        let messages = object["messages"] as! [[String: Any]]
        XCTAssertEqual(messages.first?["role"] as? String, "system")
        XCTAssertEqual((object["tools"] as! [[String: Any]]).count, 1)
    }

    func testOpenAIChatStripsFieldsWhenQuirkEnabled() throws {
        let quirks = ProviderQuirks(stripPromptCacheKey: true, stripStore: true, stripStreamUsage: true)
        let body = try OpenAIChatWire().makeBody(request(tools: true, quirks: quirks))
        let object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertNil(object["prompt_cache_key"])
        XCTAssertNil(object["store"])
        XCTAssertNil(object["stream_options"])
    }

    func testAnthropicBodyHasCacheControlAndVersionHeader() throws {
        let wire = AnthropicWire()
        let body = try wire.makeBody(request(tools: true))
        let object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(object["max_tokens"] as? Int, 100)
        let system = object["system"] as! [[String: Any]]
        XCTAssertEqual((system.first?["cache_control"] as? [String: Any])?["type"] as? String, "ephemeral")
        let tools = object["tools"] as! [[String: Any]]
        XCTAssertNotNil(tools.last?["cache_control"])
        XCTAssertEqual(wire.protocolHeaders()["anthropic-version"], "2023-06-01")
    }

    func testAnthropicToolResultBecomesUserMessage() throws {
        let messages: [OpenCodeMessage] = [
            .user("run it"),
            OpenCodeMessage(role: .assistant, parts: [.toolCall(id: "t1", name: "shell", argumentsJSON: #"{"command":"ls"}"#)]),
            OpenCodeMessage(role: .tool, parts: [.toolResult(toolCallID: "t1", content: "ok", isError: false)]),
        ]
        let body = try AnthropicWire().makeBody(WireRequest(model: "m", messages: messages))
        let object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let encoded = object["messages"] as! [[String: Any]]
        XCTAssertEqual(encoded.last?["role"] as? String, "user")
        let content = encoded.last?["content"] as! [[String: Any]]
        XCTAssertEqual(content.first?["type"] as? String, "tool_result")
    }

    func testOpenAIResponsesBody() throws {
        let body = try OpenAIResponsesWire().makeBody(request(tools: true))
        let object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(object["instructions"] as? String, "sys")
        XCTAssertEqual(object["max_output_tokens"] as? Int, 100)
        let tools = object["tools"] as! [[String: Any]]
        XCTAssertEqual(tools.first?["type"] as? String, "function")
        XCTAssertEqual(tools.first?["name"] as? String, "read")
    }
}

// MARK: - Wire decoders

final class WireDecoderTests: XCTestCase {

    func testOpenAIChatDecoderAccumulatesToolCallDeltas() {
        let decoder = OpenAIChatDecoder()
        _ = decoder.decode(.init(event: nil,
                                 data: #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"shell","arguments":"{\"comm"}}]}}]}"#,
                                 id: nil))
        _ = decoder.decode(.init(event: nil,
                                 data: #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"and\":\"ls\"}"}}]}}]}"#,
                                 id: nil))
        let final = decoder.decode(.init(event: nil,
                                         data: #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
                                         id: nil))
        let calls = final.compactMap { event -> OpenCodeToolCall? in
            if case .toolCall(let call) = event { return call }
            return nil
        }
        XCTAssertEqual(calls.first?.name, "shell")
        XCTAssertEqual(calls.first?.string("command"), "ls")
    }

    func testAnthropicDecoderToolUse() {
        let decoder = AnthropicDecoder()
        _ = decoder.decode(.init(event: nil,
                                 data: #"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"read"}}"#,
                                 id: nil))
        _ = decoder.decode(.init(event: nil,
                                 data: #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"a\"}"}}"#,
                                 id: nil))
        let events = decoder.decode(.init(event: nil, data: #"{"type":"content_block_stop","index":1}"#, id: nil))
        let call = events.compactMap { event -> OpenCodeToolCall? in
            if case .toolCall(let call) = event { return call }
            return nil
        }.first
        XCTAssertEqual(call?.name, "read")
        XCTAssertEqual(call?.string("path"), "a")
    }

    func testAnthropicDecoderUsage() {
        let decoder = AnthropicDecoder()
        _ = decoder.decode(.init(event: nil,
                                 data: #"{"type":"message_start","message":{"usage":{"input_tokens":120,"cache_read_input_tokens":80}}}"#,
                                 id: nil))
        _ = decoder.decode(.init(event: nil, data: #"{"type":"message_delta","usage":{"output_tokens":42}}"#, id: nil))
        let events = decoder.decode(.init(event: nil, data: #"{"type":"message_stop"}"#, id: nil))
        let usage = events.compactMap { event -> TokenUsage? in
            if case .usage(let value) = event { return value }
            return nil
        }.first
        XCTAssertEqual(usage?.inputTokens, 120)
        XCTAssertEqual(usage?.cachedInputTokens, 80)
        XCTAssertEqual(usage?.outputTokens, 42)
    }
}
