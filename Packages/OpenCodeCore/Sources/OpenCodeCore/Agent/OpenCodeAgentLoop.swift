import Foundation

/// Sự kiện engine phát ra cho UI (ChatView render card tương ứng).
public enum OpenCodeAgentEvent: Sendable {
    case turnStarted(messageID: String)
    case textDelta(String)
    case reasoningDelta(String)
    case toolCallStarted(OpenCodeToolCall)
    case toolCallFinished(call: OpenCodeToolCall, result: ToolExecutionResult, duration: TimeInterval)
    case usage(TokenUsage)
    case compaction(summary: String)
    case fileChanged(DiffGenerator.FileDiff)
    case turnFinished(OpenCodeMessage)
    case failed(String)
}

/// Cấu hình một lượt chạy.
public struct AgentRunConfiguration: Sendable {
    public var maxSteps: Int
    public var maxTokensPerStep: Int
    public var temperature: Double?
    public var autoCompact: Bool
    public var parallelToolCalls: Bool
    public var includeICTRLTools: Bool
    public var sendRequestHeader: Bool

    public init(maxSteps: Int = 25,
                maxTokensPerStep: Int = 8192,
                temperature: Double? = nil,
                autoCompact: Bool = true,
                parallelToolCalls: Bool = true,
                includeICTRLTools: Bool = true,
                sendRequestHeader: Bool = false) {
        self.maxSteps = maxSteps
        self.maxTokensPerStep = maxTokensPerStep
        self.temperature = temperature
        self.autoCompact = autoCompact
        self.parallelToolCalls = parallelToolCalls
        self.includeICTRLTools = includeICTRLTools
        self.sendRequestHeader = sendRequestHeader
    }
}

/// Engine agent 100% on-device.
///
/// Một lượt = `prompt` của người dùng → gọi model → nếu có tool call thì chạy trong
/// sandbox rồi gọi lại model, lặp tới khi model trả lời không còn tool call hoặc
/// hết `maxSteps`. Không có server OpenCode nào ở giữa.
public actor OpenCodeAgentLoop {

    private let profile: OpenCodeProviderProfile
    private let apiKey: String
    private let sessions: OpenCodeSessionManager
    private let tools: OpenCodeToolRegistry
    private let skills: MinisSkillLoader?
    private let runner: any WorkspaceRunner
    private let configuration: AgentRunConfiguration
    private var pinnedContext: String = ""

    public init(profile: OpenCodeProviderProfile,
                apiKey: String,
                sessions: OpenCodeSessionManager,
                tools: OpenCodeToolRegistry,
                runner: any WorkspaceRunner,
                skills: MinisSkillLoader? = nil,
                configuration: AgentRunConfiguration = .init()) {
        self.profile = profile
        self.apiKey = apiKey
        self.sessions = sessions
        self.tools = tools
        self.runner = runner
        self.skills = skills
        self.configuration = configuration
    }

    /// Ngữ cảnh "ghim" không bị tóm tắt mất (file đang mở, skill đang bật…).
    public func setPinnedContext(_ value: String) { pinnedContext = value }

    // MARK: - Run

    public func run(prompt: String,
                    sessionID: String,
                    attachments: [OpenCodeContentPart] = []) -> AsyncThrowingStream<OpenCodeAgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.execute(prompt: prompt,
                                           sessionID: sessionID,
                                           attachments: attachments,
                                           emit: { continuation.yield($0) })
                    continuation.finish()
                } catch {
                    continuation.yield(.failed("\(error)"))
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func execute(prompt: String,
                         sessionID: String,
                         attachments: [OpenCodeContentPart],
                         emit: @escaping @Sendable (OpenCodeAgentEvent) -> Void) async throws {
        guard var session = await sessions.session(sessionID) else {
            throw OpenCodeError.badConfig("Không tìm thấy session \(sessionID)")
        }

        // 1) Thêm message người dùng
        let userMessage = OpenCodeMessage(role: .user, parts: [.text(prompt)] + attachments)
        session.append(userMessage)
        await sessions.update(session)

        // 2) Nén ngữ cảnh nếu cần (trước khi gọi model)
        if configuration.autoCompact {
            session = try await compactIfNeeded(session: session, emit: emit)
        }

        var totalUsage = TokenUsage()
        var step = 0

        while step < configuration.maxSteps {
            try Task.checkCancellation()
            step += 1

            let context = OpenCodeRequestContext(
                sessionID: session.id,
                parentSessionID: session.parentID,
                projectID: session.projectID
            )
            let transport = OpenCodeTransport(profile: profile,
                                              apiKey: apiKey,
                                              context: context,
                                              sendRequestHeader: configuration.sendRequestHeader)
            let system = await buildSystemPrompt(sessionID: session.id)
            let definitions = await tools.definitions(sessionID: session.id,
                                                      includeICTRL: configuration.includeICTRLTools)

            let request = WireRequest(model: session.modelID ?? profile.effectiveDefaultModel?.id ?? "",
                                      system: system,
                                      messages: session.engineMessages(),
                                      tools: definitions,
                                      maxTokens: configuration.maxTokensPerStep,
                                      temperature: configuration.temperature,
                                      stream: true,
                                      quirks: profile.quirks,
                                      affinity: context.affinity)

            let assistantID = OpenCodeIdentifier.messageID()
            emit(.turnStarted(messageID: assistantID))

            var text = ""
            var reasoning = ""
            var calls: [OpenCodeToolCall] = []
            var stepUsage = TokenUsage()
            var finish: String?

            for try await event in transport.stream(request) {
                switch event {
                case .textDelta(let delta):
                    text += delta
                    emit(.textDelta(delta))
                case .reasoningDelta(let delta):
                    reasoning += delta
                    emit(.reasoningDelta(delta))
                case .toolCall(let call):
                    calls.append(call)
                case .usage(let usage):
                    stepUsage = stepUsage + usage
                case .done(let reason):
                    finish = reason
                }
            }

            totalUsage = totalUsage + stepUsage
            if stepUsage.inputTokens > 0 || stepUsage.outputTokens > 0 {
                emit(.usage(totalUsage))
            }

            // 3) Ghi message assistant
            var parts: [OpenCodeContentPart] = []
            if !text.isEmpty { parts.append(.text(text)) }
            if !reasoning.isEmpty { parts.append(.reasoning(reasoning)) }
            for call in calls { parts.append(.toolCall(id: call.id, name: call.name, argumentsJSON: call.argumentsJSON)) }
            let assistantMessage = OpenCodeMessage(id: assistantID, role: .assistant, parts: parts)
            session.append(assistantMessage)
            session.usage = totalUsage
            await sessions.update(session)

            guard !calls.isEmpty else {
                emit(.turnFinished(assistantMessage))
                await emitDiffs(emit: emit)
                if let finish, finish.hasPrefix("error:") {
                    throw OpenCodeError.sse(finish)
                }
                return
            }

            // 4) Chạy tool
            let results: [(OpenCodeToolCall, ToolExecutionResult, TimeInterval)] =
                try await executeTools(calls, sessionID: session.id, emit: emit)

            var toolParts: [OpenCodeContentPart] = []
            for (call, result, _) in results {
                toolParts.append(.toolResult(toolCallID: call.id,
                                             content: result.content,
                                             isError: result.isError))
            }
            session.append(OpenCodeMessage(role: .tool, parts: toolParts))
            await sessions.update(session)
            await emitDiffs(emit: emit)
        }

        // Hết maxSteps: báo rõ để model/người dùng biết còn dang dở.
        emit(.failed("Đã chạm giới hạn \(configuration.maxSteps) bước — dừng để tránh vòng lặp."))
        throw OpenCodeError.toolFailed(tool: "agent", message: "vượt maxSteps")
    }

    private func executeTools(_ calls: [OpenCodeToolCall],
                              sessionID: String,
                              emit: @escaping @Sendable (OpenCodeAgentEvent) -> Void)
        async throws -> [(OpenCodeToolCall, ToolExecutionResult, TimeInterval)] {

        for call in calls { emit(.toolCallStarted(call)) }

        if configuration.parallelToolCalls && calls.count > 1 {
            // Chạy song song nhưng vẫn báo kết quả theo đúng thứ tự model gọi.
            return await withTaskGroup(of: (Int, OpenCodeToolCall, ToolExecutionResult, TimeInterval).self) { group in
                for (index, call) in calls.enumerated() {
                    group.addTask {
                        let started = Date()
                        let result = await self.tools.execute(call: call, sessionID: sessionID)
                        return (index, call, result, Date().timeIntervalSince(started))
                    }
                }
                var collected: [(Int, OpenCodeToolCall, ToolExecutionResult, TimeInterval)] = []
                for await item in group { collected.append(item) }
                collected.sort { $0.0 < $1.0 }
                for (_, call, result, duration) in collected {
                    emit(.toolCallFinished(call: call, result: result, duration: duration))
                }
                return collected.map { ($0.1, $0.2, $0.3) }
            }
        }

        var output: [(OpenCodeToolCall, ToolExecutionResult, TimeInterval)] = []
        for call in calls {
            let started = Date()
            let result = await tools.execute(call: call, sessionID: sessionID)
            let duration = Date().timeIntervalSince(started)
            emit(.toolCallFinished(call: call, result: result, duration: duration))
            output.append((call, result, duration))
        }
        return output
    }

    // MARK: - Compaction

    private func compactIfNeeded(session: OpenCodeSession,
                                 emit: @escaping @Sendable (OpenCodeAgentEvent) -> Void) async throws -> OpenCodeSession {
        let messages = session.engineMessages()
        let plan = ContextCompaction.plan(messages: messages,
                                          contextWindow: profile.effectiveDefaultModel?.contextWindow)
        guard plan.needsCompaction else { return session }

        let context = OpenCodeRequestContext(sessionID: session.id,
                                             parentSessionID: session.parentID,
                                             projectID: session.projectID)
        let transport = OpenCodeTransport(profile: profile, apiKey: apiKey, context: context)
        let summaryRequest = WireRequest(
            model: session.modelID ?? profile.effectiveDefaultModel?.id ?? "",
            system: "You compress conversation history for a coding agent. Output only the summary.",
            messages: [.user(ContextCompaction.summaryPrompt(older: plan.messagesToSummarize,
                                                             pinnedContext: pinnedContext))],
            tools: [],
            maxTokens: 2048,
            temperature: 0,
            stream: false,
            quirks: profile.quirks,
            affinity: context.affinity
        )
        let response = try await transport.send(summaryRequest)
        let summary = response.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return session }

        var compacted = session
        var rebuilt: [OpenCodeSession.StoredMessage] = []
        let summaryMessage = ContextCompaction.summaryMessage(summary)
        rebuilt.append(.init(id: summaryMessage.id, role: summaryMessage.role,
                             parts: summaryMessage.parts.map { part in
                                 if case .text(let value) = part { return .text(value) }
                                 return .text("")
                             }))
        // Giữ nguyên các message trong cửa sổ gần nhất.
        let keepIDs = Set(plan.messagesToKeep.map { $0.id })
        rebuilt.append(contentsOf: compacted.messages.filter { keepIDs.contains($0.id) })
        compacted.messages = rebuilt
        await sessions.update(compacted)
        emit(.compaction(summary: summary))
        return compacted
    }

    // MARK: - System prompt

    private func buildSystemPrompt(sessionID: String) async -> String {
        var sections: [String] = []

        sections.append("""
        You are a coding agent running entirely on the user's iPhone inside an Alpine Linux sandbox (iSH, arm64).
        The workspace root is \(runner.workspaceRoot(sessionID: sessionID)).

        Rules:
        - Use the `shell` tool to run commands; `read`, `write`, `edit`, `glob`, `grep` for files.
        - Prefer small, verifiable steps. After editing, run the code or a test.
        - Never claim a command succeeded unless you saw its output.
        - Reply in the user's language.
        """)

        if let skills {
            let metadata = await skills.metadataPrompt()
            if !metadata.isEmpty { sections.append(metadata) }
        }
        if !pinnedContext.isEmpty {
            sections.append("Pinned state:\n\(pinnedContext)")
        }
        return sections.joined(separator: "\n\n")
    }

    // MARK: - Diff

    private func emitDiffs(emit: @escaping @Sendable (OpenCodeAgentEvent) -> Void) async {
        for diff in await tools.takePendingDiffs() {
            emit(.fileChanged(diff))
        }
    }
}

/// Theo dõi thay đổi file do tool ghi/sửa để sinh diff cục bộ.
public actor FileChangeTracker {
    private let runner: any WorkspaceRunner
    private let sessionID: String
    private var originals: [String: String] = [:]
    private var touchedOrder: [String] = []

    public init(runner: any WorkspaceRunner, sessionID: String) {
        self.runner = runner
        self.sessionID = sessionID
    }

    /// Gọi **trước** khi tool ghi/sửa file.
    public func recordBeforeWrite(path: String) async {
        guard originals[path] == nil else { return }
        let existing = (try? await runner.readFile(path)) ?? ""
        originals[path] = existing
        touchedOrder.append(path)
    }

    /// Sinh diff cho mọi file đã đụng tới, rồi reset.
    public func pendingDiffs() async -> [DiffGenerator.FileDiff] {
        var diffs: [DiffGenerator.FileDiff] = []
        for path in touchedOrder {
            let before = originals[path] ?? ""
            let after = (try? await runner.readFile(path)) ?? ""
            if before == after { continue }
            let diff = DiffGenerator.unifiedDiff(path: path, old: before, new: after)
            if !diff.isEmpty { diffs.append(diff) }
        }
        originals.removeAll()
        touchedOrder.removeAll()
        return diffs
    }
}
