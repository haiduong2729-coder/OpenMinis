import Foundation

/// Gửi request tới provider với **đúng bộ header của OpenCode** và đọc SSE.
///
/// Không có server trung gian, không PC/Mac: URLSession trên chính iPhone.
public final class OpenCodeTransport: @unchecked Sendable {

    public struct Response: Sendable {
        public var events: [OpenCodeStreamEvent]
        public var rawText: String
        public var usage: TokenUsage
        public var toolCalls: [OpenCodeToolCall]
        public var finishReason: String?
    }

    private let session: URLSession
    private let apiKey: String
    private let profile: OpenCodeProviderProfile
    private let context: OpenCodeRequestContext
    private let sendRequestHeader: Bool

    public init(profile: OpenCodeProviderProfile,
                apiKey: String,
                context: OpenCodeRequestContext,
                sendRequestHeader: Bool = false,
                session: URLSession? = nil) {
        self.profile = profile
        self.apiKey = apiKey
        self.context = context
        self.sendRequestHeader = sendRequestHeader

        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 600          // stream dài: chỉ chặn idle
            config.timeoutIntervalForResource = 1800
            config.httpAdditionalHeaders = [:]
            self.session = URLSession(configuration: config)
        }
    }

    // MARK: - Adapter

    var adapter: any WireProtocolAdapter {
        switch profile.wire {
        case .openAIChat:        return OpenAIChatWire()
        case .openAIResponses:   return OpenAIResponsesWire()
        case .anthropicMessages: return AnthropicWire()
        }
    }

    /// Header cuối cùng gửi đi: bộ OpenCode + header protocol + auth.
    /// Thứ tự ưu tiên: default → protocol → auth → extraHeaders (người dùng thắng).
    public func resolvedHeaders() -> [String: String] {
        var headers = OpenCodeHeaders.build(profile: profile,
                                            context: context,
                                            sendRequestHeader: sendRequestHeader)
        for (key, value) in adapter.protocolHeaders() { headers[key] = value }

        switch profile.wire {
        case .openAIChat, .openAIResponses:
            headers["Authorization"] = "Bearer \(apiKey)"
        case .anthropicMessages:
            headers["x-api-key"] = apiKey
        }

        let rendered = HeaderTemplate.render(profile.extraHeaders,
                                             sessionID: context.sessionID,
                                             requestID: context.requestID,
                                             projectID: context.projectID,
                                             affinity: context.affinity)
        for (key, value) in rendered { headers[key] = value }
        return headers
    }

    public func resolvedURL() -> URL? {
        let joined = WireJSON.join(baseURL: profile.baseURL, path: adapter.path)
        return URL(string: joined)
    }

    // MARK: - Stream

    /// Stream một lượt model. Caller tự xử lý tool call.
    public func stream(_ request: WireRequest) -> AsyncThrowingStream<OpenCodeStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.run(request: request) { event in
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Gom toàn bộ stream thành một response (dùng cho turn không cần UI realtime
    /// hoặc cho unit test với URLProtocol stub).
    public func send(_ request: WireRequest) async throws -> Response {
        var text = ""
        var usage = TokenUsage()
        var calls: [OpenCodeToolCall] = []
        var finishReason: String?

        try await run(request: request) { event in
            switch event {
            case .textDelta(let delta):      text += delta
            case .reasoningDelta:            break
            case .toolCall(let call):        calls.append(call)
            case .usage(let value):          usage = usage + value
            case .done(let reason):          finishReason = reason
            }
        }
        return Response(events: [], rawText: text, usage: usage,
                        toolCalls: calls, finishReason: finishReason)
    }

    private func run(request: WireRequest,
                     onEvent: @escaping @Sendable (OpenCodeStreamEvent) -> Void) async throws {
        guard !profile.baseURL.isEmpty, let url = resolvedURL() else {
            throw OpenCodeError.badConfig("Provider “\(profile.id)” chưa có baseURL hợp lệ")
        }
        guard !apiKey.isEmpty else {
            throw OpenCodeError.missingAPIKey(provider: profile.displayName)
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = try adapter.makeBody(request)
        for (key, value) in resolvedHeaders() {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        urlRequest.timeoutInterval = 600

        OCLog.debug("POST \(url.absoluteString)\n\(OpenCodeHeaders.debugDescription(resolvedHeaders()))")

        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw OpenCodeError.http(status: 0, body: "Không có HTTP response", requestID: context.requestID)
        }
        guard (200..<300).contains(http.statusCode) else {
            var body = ""
            for try await line in bytes.lines {
                body += line
                if body.count > 4000 { break }
            }
            throw OpenCodeError.http(status: http.statusCode, body: body,
                                     requestID: context.requestID)
        }

        var parser = SSEParser()
        let decoder = adapter.makeDecoder()

        for try await line in bytes.lines {
            try Task.checkCancellation()
            // `bytes.lines` bỏ mất newline; SSE cần newline để tách event.
            let events = parser.consume(line + "\n")
            for event in events {
                for output in decoder.decode(event) { onEvent(output) }
            }
        }
        for output in decoder.finish() { onEvent(output) }
    }

    // MARK: - Test connection

    /// Probe thật: gửi một lượt suy luận ngắn, không chỉ gọi `/models`.
    /// Spec yêu cầu "test connection via real inference probe".
    public func testConnection() async throws -> String {
        let request = WireRequest(model: profile.effectiveDefaultModel?.id ?? "default",
                                  system: nil,
                                  messages: [.user("Reply with the single word: ok")],
                                  tools: [],
                                  maxTokens: 16,
                                  temperature: 0,
                                  stream: false,
                                  quirks: profile.quirks,
                                  affinity: context.affinity)
        let response = try await send(request)
        return response.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Liệt kê model từ `GET /models` (OpenCode Zen/Go và phần lớn endpoint
    /// OpenAI-compatible đều có). Không có thì trả rỗng, không throw.
    public func listModels() async -> [String] {
        guard let url = URL(string: WireJSON.join(baseURL: profile.baseURL, path: "/models")) else { return [] }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        switch profile.wire {
        case .anthropicMessages:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        default:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.setValue(profile.effectiveUserAgent, forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        if let list = object["data"] as? [[String: Any]] {
            return list.compactMap { $0["id"] as? String }
        }
        if let list = object["models"] as? [[String: Any]] {
            return list.compactMap { $0["id"] as? String }
        }
        return []
    }
}
