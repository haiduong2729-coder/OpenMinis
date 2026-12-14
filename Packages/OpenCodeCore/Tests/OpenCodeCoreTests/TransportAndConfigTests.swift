import XCTest
@testable import OpenCodeCore

/// Header gửi provider — đối chiếu `session/model-request.ts:522-536`.
final class OpenCodeHeadersTests: XCTestCase {

    private func makeProfile(extra: [String: String] = [:],
                             userAgentOverride: String? = nil,
                             quirks: ProviderQuirks = .default) -> OpenCodeProviderProfile {
        OpenCodeProviderProfile(
            id: "opencode-zen",
            displayName: "OpenCode Zen",
            baseURL: "https://opencode.ai/zen/v1",
            wire: .openAIChat,
            extraHeaders: extra,
            userAgentOverride: userAgentOverride,
            identity: OpenCodeIdentity(channel: "cli", version: "1.18.0", name: "cli"),
            quirks: quirks
        )
    }

    func testExactHeaderSetMatchesUpstream() {
        let context = OpenCodeRequestContext(sessionID: "ses_abc", projectID: "global")
        let headers = OpenCodeHeaders.build(profile: makeProfile(), context: context)

        XCTAssertEqual(headers["x-opencode-session-id"], "ses_abc")
        XCTAssertEqual(headers["x-opencode-session"], "ses_abc")
        XCTAssertEqual(headers["x-session-affinity"], "ses_abc")
        XCTAssertEqual(headers["X-Session-Id"], "ses_abc")
        XCTAssertEqual(headers["x-opencode-project"], "global")
        XCTAssertEqual(headers["x-opencode-client"], "cli")
        XCTAssertEqual(headers["User-Agent"], "opencode/cli/1.18.0/cli")

        // Upstream KHÔNG gửi header này.
        XCTAssertNil(headers["x-opencode-request"])
        // Không có session cha thì không có header cha.
        XCTAssertNil(headers["x-opencode-parent-session-id"])
        XCTAssertNil(headers["x-parent-session-id"])
    }

    func testParentSessionAddsBothParentHeadersAndSharesAffinity() {
        let context = OpenCodeRequestContext(sessionID: "ses_child", parentSessionID: "ses_parent")
        let headers = OpenCodeHeaders.build(profile: makeProfile(), context: context)

        XCTAssertEqual(headers["x-opencode-parent-session-id"], "ses_parent")
        XCTAssertEqual(headers["x-parent-session-id"], "ses_parent")
        // SessionAffinity.get(): con dùng affinity của cha.
        XCTAssertEqual(headers["x-session-affinity"], "ses_parent")
        XCTAssertEqual(headers["x-opencode-session"], "ses_parent")
        // Nhưng session-id vẫn là của con.
        XCTAssertEqual(headers["x-opencode-session-id"], "ses_child")
    }

    func testExtraHeadersWinOverDefaults() {
        let profile = makeProfile(extra: ["User-Agent": "my-custom-agent/9",
                                          "x-opencode-client": "desktop"])
        let headers = OpenCodeHeaders.build(profile: profile,
                                            context: OpenCodeRequestContext(sessionID: "ses_1"))
        XCTAssertEqual(headers["User-Agent"], "my-custom-agent/9")
        XCTAssertEqual(headers["x-opencode-client"], "desktop")
    }

    func testHeaderTemplating() {
        let profile = makeProfile(extra: [
            "x-project": "{{project_id}}",
            "x-turn": "{{request_id}}",
            "x-ses": "{{session_id}}",
            "x-aff": "{{affinity}}",
        ])
        let context = OpenCodeRequestContext(sessionID: "ses_x", projectID: "proj_9", requestID: "req_1")
        let headers = OpenCodeHeaders.build(profile: profile, context: context)
        XCTAssertEqual(headers["x-project"], "proj_9")
        XCTAssertEqual(headers["x-turn"], "req_1")
        XCTAssertEqual(headers["x-ses"], "ses_x")
        XCTAssertEqual(headers["x-aff"], "ses_x")
    }

    func testQuirksCanDropAffinityAndProjectHeaders() {
        let quirks = ProviderQuirks(sendAffinityHeaders: false, sendProjectHeader: false)
        let headers = OpenCodeHeaders.build(profile: makeProfile(quirks: quirks),
                                            context: OpenCodeRequestContext(sessionID: "ses_1"))
        XCTAssertNil(headers["x-session-affinity"])
        XCTAssertNil(headers["x-opencode-session"])
        XCTAssertNil(headers["x-opencode-project"])
        // session-id vẫn gửi: không có cờ nào tắt được nó (upstream luôn gửi).
        XCTAssertEqual(headers["x-opencode-session-id"], "ses_1")
    }

    func testOptInRequestHeader() {
        let headers = OpenCodeHeaders.build(profile: makeProfile(),
                                            context: OpenCodeRequestContext(sessionID: "ses_1", requestID: "req_7"),
                                            sendRequestHeader: true)
        XCTAssertEqual(headers["x-opencode-request"], "req_7")
    }

    func testResolvedHeadersIncludeAuthPerProtocol() {
        let context = OpenCodeRequestContext(sessionID: "ses_1")

        let chat = OpenCodeTransport(profile: makeProfile(), apiKey: "sk-test", context: context)
        let chatHeaders = chat.resolvedHeaders()
        XCTAssertEqual(chatHeaders["Authorization"], "Bearer sk-test")
        XCTAssertEqual(chatHeaders["Content-Type"], "application/json")
        XCTAssertEqual(chatHeaders["Accept"], "text/event-stream")
        XCTAssertEqual(chatHeaders["x-opencode-session"], "ses_1")

        var anthropic = ProviderPresets.anthropic
        anthropic.baseURL = "https://api.anthropic.com"
        let transport = OpenCodeTransport(profile: anthropic, apiKey: "ak-test", context: context)
        let headers = transport.resolvedHeaders()
        XCTAssertEqual(headers["x-api-key"], "ak-test")
        XCTAssertEqual(headers["anthropic-version"], "2023-06-01")
        XCTAssertNil(headers["Authorization"])
    }

    func testURLJoining() {
        let context = OpenCodeRequestContext(sessionID: "ses_1")
        var profile = makeProfile()
        profile.baseURL = "https://opencode.ai/zen/v1/"
        let transport = OpenCodeTransport(profile: profile, apiKey: "k", context: context)
        XCTAssertEqual(transport.resolvedURL()?.absoluteString,
                       "https://opencode.ai/zen/v1/chat/completions")

        profile.wire = .anthropicMessages
        profile.baseURL = "https://api.anthropic.com"
        let anthropicTransport = OpenCodeTransport(profile: profile, apiKey: "k", context: context)
        XCTAssertEqual(anthropicTransport.resolvedURL()?.absoluteString,
                       "https://api.anthropic.com/v1/messages")
    }
}

/// SSE parser.
final class SSEParserTests: XCTestCase {

    func testParsesEventsAcrossChunkBoundaries() {
        var parser = SSEParser()
        var events: [SSEParser.Event] = []

        events += parser.consume("data: {\"a\":")
        events += parser.consume("1}\n\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].data, "{\"a\":1}")

        events = parser.consume("event: delta\ndata: line1\ndata: line2\n\n")
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].event, "delta")
        XCTAssertEqual(events[0].data, "line1\nline2")
    }

    func testIgnoresCommentsAndKeepsAlive() {
        var parser = SSEParser()
        let events = parser.consume(": ping\n\n")
        XCTAssertTrue(events.isEmpty)
    }

    func testFinishFlushesTrailingEvent() {
        var parser = SSEParser()
        _ = parser.consume("data: {\"done\":true}")
        let events = parser.finish()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].data, "{\"done\":true}")
    }

    func testCRLFIsHandled() {
        var parser = SSEParser()
        let events = parser.consume("data: x\r\n\r\n")
        XCTAssertEqual(events.first?.data, "x")
    }
}

/// ID định dạng OpenCode.
final class IdentifierTests: XCTestCase {

    func testSessionIDFormat() {
        for _ in 0..<200 {
            let id = OpenCodeIdentifier.sessionID()
            XCTAssertTrue(id.hasPrefix("ses_"))
            XCTAssertEqual(id.count, 4 + 26)
            let body = String(id.dropFirst(4))
            XCTAssertNotNil(body.range(of: "^[0-9a-f]{12}[0-9A-Za-z]{14}$", options: .regularExpression),
                            "Sai định dạng: \(id)")
        }
    }

    func testIdentifierUniquenessWithinSameMillisecond() {
        let ids = Set((0..<500).map { _ in OpenCodeIdentifier.ascending(timestamp: 1_700_000_000_000) })
        XCTAssertEqual(ids.count, 500, "counter phải tăng trong cùng một ms")
    }

    func testDescendingEncodesInvertedTimestamp() {
        // descending = ~current, nên byte đầu là phần bù của timestamp → giảm dần theo thời gian.
        let early = OpenCodeIdentifier.descending(timestamp: 1_600_000_000_000)
        let late = OpenCodeIdentifier.descending(timestamp: 1_700_000_000_000)
        let earlyPrefix = String(early.prefix(12))
        let latePrefix = String(late.prefix(12))
        XCTAssertGreaterThan(earlyPrefix, latePrefix, "descending phải giảm dần")
    }

    func testMessageAndPartPrefixes() {
        XCTAssertTrue(OpenCodeIdentifier.messageID().hasPrefix("msg_"))
        XCTAssertTrue(OpenCodeIdentifier.partID().hasPrefix("prt_"))
    }

    func testAffinityRules() {
        XCTAssertEqual(SessionAffinity.affinity(id: "ses_a", parentID: nil, forkSessionID: nil), "ses_a")
        XCTAssertEqual(SessionAffinity.affinity(id: "ses_a", parentID: "ses_p", forkSessionID: nil), "ses_p")
        XCTAssertEqual(SessionAffinity.affinity(id: "ses_a", parentID: nil, forkSessionID: "ses_f"), "ses_f")
        XCTAssertEqual(SessionAffinity.affinity(id: "ses_a", parentID: "ses_p", forkSessionID: "ses_f"), "ses_p")
    }
}

/// Import `opencode.json`.
final class OpenCodeConfigTests: XCTestCase {

    private let modernJSON = """
    {
      "$schema": "https://opencode.ai/config.json",
      "model": "opencode/gpt-5.1-codex",
      "providers": {
        "opencode": {
          "name": "OpenCode Zen",
          "package": "@opencode/ai/providers/openai-compatible",
          "baseURL": "https://opencode.ai/zen/v1",
          "headers": { "x-custom": "{{session_id}}" },
          "models": {
            "gpt-5.1-codex": { "name": "GPT-5.1 Codex", "limit": { "context": 400000, "output": 128000 } },
            "kimi-k2": { "name": "Kimi K2" }
          }
        }
      }
    }
    """

    private let legacyJSON = """
    {
      "provider": {
        "nvidia": {
          "npm": "@ai-sdk/openai-compatible",
          "options": {
            "baseURL": "https://integrate.example/v1",
            "headers": { "X-Extra": "1" }
          },
          "models": {
            "meta/llama-3.3-70b": { "name": "Llama 3.3" }
          }
        }
      }
    }
    """

    func testParsesModernSchema() throws {
        let result = try OpenCodeConfigLoader.importJSON(Data(modernJSON.utf8))
        XCTAssertEqual(result.profiles.count, 1)
        let profile = result.profiles[0]
        XCTAssertEqual(profile.id, "opencode")
        XCTAssertEqual(profile.baseURL, "https://opencode.ai/zen/v1")
        XCTAssertEqual(profile.wire, .openAIChat)
        XCTAssertEqual(profile.extraHeaders["x-custom"], "{{session_id}}")
        XCTAssertEqual(profile.models.count, 2)
        XCTAssertEqual(profile.models.first(where: { $0.id == "gpt-5.1-codex" })?.contextWindow, 400_000)
        XCTAssertEqual(result.defaultModel, "opencode/gpt-5.1-codex")
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testParsesLegacySchemaWithNPMAndOptions() throws {
        let result = try OpenCodeConfigLoader.importJSON(Data(legacyJSON.utf8))
        let profile = try XCTUnwrap(result.profiles.first)
        XCTAssertEqual(profile.id, "nvidia")
        XCTAssertEqual(profile.baseURL, "https://integrate.example/v1")
        XCTAssertEqual(profile.legacyNPM, "@ai-sdk/openai-compatible")
        XCTAssertEqual(profile.extraHeaders["X-Extra"], "1")
        XCTAssertEqual(profile.models.first?.id, "meta/llama-3.3-70b")
    }

    func testWarnsWhenBaseURLMissing() throws {
        let json = #"{"providers":{"x":{"name":"X","models":{}}}}"#
        let result = try OpenCodeConfigLoader.importJSON(Data(json.utf8))
        XCTAssertTrue(result.warnings.contains { $0.contains("baseURL") })
    }

    func testExportNeverContainsSecrets() throws {
        var profile = ProviderPresets.openCodeZen
        profile.extraHeaders = ["x-a": "b"]
        let data = try OpenCodeConfigLoader.export(profiles: [profile], defaultModel: "opencode/gpt-5.1-codex")
        let text = String(data: data, encoding: .utf8)!
        XCTAssertTrue(text.contains("\"providers\""))
        XCTAssertFalse(text.lowercased().contains("apikey"))
        XCTAssertFalse(text.lowercased().contains("api_key"))
        XCTAssertFalse(text.contains("sk-"))
    }

    func testWireInference() {
        XCTAssertEqual(OpenCodeConfigLoader.inferWire(packageName: "@ai-sdk/anthropic", baseURL: ""), .anthropicMessages)
        XCTAssertEqual(OpenCodeConfigLoader.inferWire(packageName: "@ai-sdk/openai", baseURL: ""), .openAIResponses)
        XCTAssertEqual(OpenCodeConfigLoader.inferWire(packageName: "@ai-sdk/openai-compatible", baseURL: ""), .openAIChat)
        XCTAssertEqual(OpenCodeConfigLoader.inferWire(packageName: nil, baseURL: "https://opencode.ai/zen/v1"), .openAIChat)
    }

    func testUserAgentFormat() {
        let identity = OpenCodeIdentity(channel: "cli", version: "1.18.0", name: "cli")
        XCTAssertEqual(identity.userAgent, "opencode/cli/1.18.0/cli")
    }
}
