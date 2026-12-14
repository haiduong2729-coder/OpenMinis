import Foundation

/// Kết quả thực thi tool (đưa nguyên văn làm `tool_result` cho model).
public struct ToolExecutionResult: Sendable, Equatable {
    public var content: String
    public var isError: Bool

    public init(content: String, isError: Bool = false) {
        self.content = content
        self.isError = isError
    }
}

/// Nơi agent xin phép người dùng khi policy trả `.ask`.
public protocol ApprovalGate: Sendable {
    /// Trả `true` nếu người dùng bấm Approve. `false` → tool trả lỗi "bị từ chối".
    func requestApproval(tool: String, arguments: [String: Any], reason: String) async -> Bool
}

/// Registry tool: schema khớp `packages/core/src/tool/plugin/*.ts` của OpenCode.
///
/// Tên tool **đã kiểm chứng** với bản upstream đang đọc:
/// `shell`, `read`, `write`, `edit`, `glob`, `grep`, `webfetch`, `todowrite`,
/// `skill`, `patch`, `wait`… — **không có `bash`** (bản cũ mới có). Vì nhiều model
/// được prompt theo schema cũ, registry có cờ `aliasBashToShell` (mặc định bật)
/// để nhận cả tên `bash`.
public actor OpenCodeToolRegistry {

    private let runner: any WorkspaceRunner
    private let policy: PermissionPolicy
    private let approvalGate: (any ApprovalGate)?
    private let ictrl: ICTRLClient?
    private let skills: MinisSkillLoader?
    private let aliasBashToShell: Bool
    /// Ghi lại nội dung trước khi write/edit để agent loop sinh diff.
    private let changeTracker: FileChangeTracker?
    private var todos: [TodoItem] = []

    public struct TodoItem: Sendable, Codable, Equatable {
        public var content: String
        public var status: String   // pending | in_progress | completed | cancelled
    }

    public init(runner: any WorkspaceRunner,
                policy: PermissionPolicy = PermissionPolicy(),
                approvalGate: (any ApprovalGate)? = nil,
                ictrl: ICTRLClient? = nil,
                skills: MinisSkillLoader? = nil,
                aliasBashToShell: Bool = true,
                changeTracker: FileChangeTracker? = nil) {
        self.runner = runner
        self.policy = policy
        self.approvalGate = approvalGate
        self.ictrl = ictrl
        self.skills = skills
        self.aliasBashToShell = aliasBashToShell
        self.changeTracker = changeTracker
    }

    // MARK: - Definitions

    /// Schema gửi model. Mô tả copy sát upstream để model đã quen OpenCode gọi đúng.
    public func definitions(sessionID: String, includeICTRL: Bool) -> [OpenCodeToolDefinition] {
        var tools: [OpenCodeToolDefinition] = [
            OpenCodeToolDefinition(
                name: "shell",
                description: "Execute a shell command in the on-device Alpine Linux sandbox (iSH). Commands run via /bin/sh -c with stdout and stderr captured separately. The working directory is the session workspace.",
                schema: .object(properties: [
                    ("command", .string(description: "Shell command string to execute")),
                    ("workdir", .string(description: "Working directory, absolute inside the sandbox. Defaults to the session workspace.")),
                    ("timeout", .integer(description: "Optional timeout in milliseconds (default 120000, max 600000).")),
                ], required: ["command"])
            ),
            OpenCodeToolDefinition(
                name: "read",
                description: "Read a file or list a directory. Returns line-numbered text for files.",
                schema: .object(properties: [
                    ("path", .string(description: "File or directory to read")),
                    ("offset", .integer(description: "Line or entry to start from (1-based)")),
                    ("limit", .integer(description: "Maximum number of lines or entries (default 2000)")),
                ], required: ["path"])
            ),
            OpenCodeToolDefinition(
                name: "write",
                description: "Write content to a file, creating parent directories as needed.",
                schema: .object(properties: [
                    ("path", .string(description: "Path to the file to write to")),
                    ("content", .string(description: "Content to write to the file")),
                ], required: ["path", "content"])
            ),
            OpenCodeToolDefinition(
                name: "edit",
                description: "Replace exact text in a file. oldString must match exactly and be unique unless replaceAll is true.",
                schema: .object(properties: [
                    ("path", .string(description: "File to edit")),
                    ("oldString", .string(description: "Exact text to find and replace")),
                    ("newString", .string(description: "Text to replace oldString with (must differ from oldString)")),
                    ("replaceAll", .boolean(description: "Replace every occurrence instead of requiring uniqueness")),
                ], required: ["path", "oldString", "newString"])
            ),
            OpenCodeToolDefinition(
                name: "glob",
                description: "Search file paths using a glob pattern (examples: \"**/*.ts\", \"src/**/*.tsx\").",
                schema: .object(properties: [
                    ("pattern", .string(description: "Glob pattern to match files against")),
                    ("path", .string(description: "Directory to search. Defaults to the session workspace.")),
                    ("includeHidden", .boolean(description: "Include hidden files and directories (default: false)")),
                    ("limit", .integer(description: "Maximum number of matching files to return (default 200)")),
                ], required: ["pattern"])
            ),
            OpenCodeToolDefinition(
                name: "grep",
                description: "Search file contents with a regular expression or literal text.",
                schema: .object(properties: [
                    ("pattern", .string(description: "Regular expression or literal text to match in file contents")),
                    ("path", .string(description: "File or directory to search. Defaults to the session workspace.")),
                    ("glob", .string(description: "Glob pattern to filter files (for example \"*.js\")")),
                    ("literal", .boolean(description: "Treat pattern as exact text instead of a regular expression (default: false)")),
                    ("caseSensitive", .boolean(description: "Use case-sensitive matching (default: true)")),
                    ("limit", .integer(description: "Maximum number of matching lines to return (default 200)")),
                ], required: ["pattern"])
            ),
            OpenCodeToolDefinition(
                name: "webfetch",
                description: "Fetch an HTTP(S) URL and return its content as markdown, text or html.",
                schema: .object(properties: [
                    ("url", .string(description: "The HTTP or HTTPS URL to fetch content from")),
                    ("format", .string(description: "text | markdown | html (default markdown)", enumValues: ["text", "markdown", "html"])),
                    ("timeout", .integer(description: "Optional timeout in seconds (max 120)")),
                ], required: ["url"])
            ),
            OpenCodeToolDefinition(
                name: "todowrite",
                description: "Create and update the structured todo list for this session.",
                schema: .object(properties: [
                    ("todos", .array(items: .object(properties: [
                        ("content", .string(description: "Brief description of the task")),
                        ("status", .string(description: "pending | in_progress | completed | cancelled",
                                          enumValues: ["pending", "in_progress", "completed", "cancelled"])),
                    ], required: ["content", "status"]), description: "The updated todo list")),
                ], required: ["todos"])
            ),
        ]

        if skills != nil {
            tools.append(OpenCodeToolDefinition(
                name: "skill",
                description: "Load the full body of a skill from /var/minis/skills/<name>/SKILL.md. Metadata (name + description) of every skill is already in the system prompt; call this only when you decide to use one.",
                schema: .object(properties: [
                    ("name", .string(description: "Skill directory name, lowercase kebab-case")),
                ], required: ["name"])
            ))
        }

        if includeICTRL, ictrl != nil {
            tools.append(contentsOf: [
                OpenCodeToolDefinition(
                    name: "ictrl_device_info",
                    description: "Return iCTRL device information (model, iOS version, capabilities) for the paired device.",
                    schema: .object(properties: [], required: [])
                ),
                OpenCodeToolDefinition(
                    name: "ictrl_screenshot",
                    description: "Capture a screenshot from the paired device. Returns a file path inside the workspace (JPEG by default).",
                    schema: .object(properties: [
                        ("format", .string(description: "jpeg (default) or png", enumValues: ["jpeg", "png"])),
                    ], required: [])
                ),
                OpenCodeToolDefinition(
                    name: "ictrl_tap",
                    description: "Tap at screen coordinates on the paired device.",
                    schema: .object(properties: [
                        ("x", .integer(description: "X coordinate in points")),
                        ("y", .integer(description: "Y coordinate in points")),
                    ], required: ["x", "y"])
                ),
                OpenCodeToolDefinition(
                    name: "ictrl_type",
                    description: "Type text into the focused field on the paired device.",
                    schema: .object(properties: [
                        ("text", .string(description: "Text to type")),
                    ], required: ["text"])
                ),
                OpenCodeToolDefinition(
                    name: "ictrl_call",
                    description: "Call any iCTRL JSON-RPC method directly (see GET /skill for the method list).",
                    schema: .object(properties: [
                        ("method", .string(description: "iCTRL method name, e.g. device_info, tap, swipe, launch_app")),
                        ("params", .object(properties: [], required: [], description: "Method parameters")),
                    ], required: ["method"])
                ),
            ])
        }
        return tools
    }

    // MARK: - Execution

    public func execute(call: OpenCodeToolCall, sessionID: String) async -> ToolExecutionResult {
        var name = call.name
        if aliasBashToShell && name == "bash" { name = "shell" }
        var arguments = call.arguments
        if name == "bash" { name = "shell" }
        let wantsDirectory = (arguments["path"] as? String)?.hasSuffix("/") ?? false

        // Chuẩn hoá đường dẫn trong tham số trước khi khớp policy.
        // QUAN TRỌNG: nếu resolve ném lỗi (đường dẫn thoát workspace) thì phải TỪ CHỐI,
        // không được bỏ qua rồi chạy tiếp với đường dẫn gốc.
        for key in ["path", "workdir"] {
            guard let raw = arguments[key] as? String else { continue }
            do {
                arguments[key] = try WorkspacePath.resolve(raw, sessionID: sessionID)
            } catch {
                return ToolExecutionResult(
                    content: "Đường dẫn bị từ chối (ngoài workspace): \(raw)", isError: true)
            }
        }

        let decision = policy.decide(tool: name, arguments: arguments)
        switch decision.action {
        case .deny:
            return ToolExecutionResult(content: "Tool “\(name)” bị policy chặn (\(decision.reason)).", isError: true)
        case .ask:
            guard let approvalGate else {
                return ToolExecutionResult(content: "Tool “\(name)” cần phê duyệt nhưng không có ApprovalGate.", isError: true)
            }
            let approved = await approvalGate.requestApproval(tool: name, arguments: arguments, reason: decision.reason)
            guard approved else {
                return ToolExecutionResult(content: "Người dùng từ chối chạy tool “\(name)”.", isError: true)
            }
        case .allow:
            break
        }

        do {
            return try await run(name: name, arguments: arguments, sessionID: sessionID)
        } catch let error as OpenCodeError {
            return ToolExecutionResult(content: error.localizedDescription, isError: true)
        } catch {
            return ToolExecutionResult(content: "\(error)", isError: true)
        }
    }

    private func run(name: String, arguments: [String: Any], sessionID: String) async throws -> ToolExecutionResult {
        switch name {
        case "shell":
            let command = arguments["command"] as? String ?? ""
            guard !command.isEmpty else { return ToolExecutionResult(content: "Thiếu `command`.", isError: true) }
            let timeoutMs = arguments["timeout"] as? Int ?? 120_000
            let timeout = min(Double(timeoutMs) / 1000.0, 600)
            let workdir = arguments["workdir"] as? String ?? runner.workspaceRoot(sessionID: sessionID)
            let output = try await runner.run(command: command, workdir: workdir, timeout: timeout)
            var text = output.combined
            if text.isEmpty { text = "(không có output)" }
            if output.timedOut { text += "\n[timeout sau \(Int(timeout))s]" }
            if output.exitCode != 0 { text += "\n[exit \(output.exitCode)]" }
            return ToolExecutionResult(content: text, isError: output.exitCode != 0 && !output.timedOut)

        case "read":
            let path = arguments["path"] as? String ?? ""
            let offset = max(1, arguments["offset"] as? Int ?? 1)
            let limit = min(arguments["limit"] as? Int ?? 2000, 2000)
            if wantsDirectory || path.hasSuffix("/") {
                let entries = try await runner.listDirectory(path)
                return ToolExecutionResult(content: entries.joined(separator: "\n"))
            }
            let content: String
            do {
                content = try await runner.readFile(path)
            } catch {
                // Có thể là thư mục (model không thêm "/"): thử liệt kê.
                if let entries = try? await runner.listDirectory(path), !entries.isEmpty {
                    return ToolExecutionResult(content: entries.joined(separator: "\n"))
                }
                throw error
            }
            let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
            let slice = lines.dropFirst(offset - 1).prefix(limit)
            let numbered = slice.enumerated().map { index, line in
                String(format: "%6d  %@", offset + index, String(line))
            }.joined(separator: "\n")
            return ToolExecutionResult(content: numbered)

        case "write":
            let path = arguments["path"] as? String ?? ""
            let content = arguments["content"] as? String ?? ""
            if let changeTracker { await changeTracker.recordBeforeWrite(path: path) }
            try await runner.writeFile(path, content: content)
            return ToolExecutionResult(content: "Đã ghi \(content.utf8.count) byte vào \(path)")

        case "edit":
            let path = arguments["path"] as? String ?? ""
            let oldString = arguments["oldString"] as? String ?? ""
            let newString = arguments["newString"] as? String ?? ""
            let replaceAll = arguments["replaceAll"] as? Bool ?? false
            guard oldString != newString else {
                return ToolExecutionResult(content: "oldString và newString giống nhau.", isError: true)
            }
            let original = try await runner.readFile(path)
            if let changeTracker { await changeTracker.recordBeforeWrite(path: path) }
            let occurrences = original.components(separatedBy: oldString).count - 1
            guard occurrences > 0 else {
                return ToolExecutionResult(content: "Không tìm thấy oldString trong \(path).", isError: true)
            }
            guard replaceAll || occurrences == 1 else {
                return ToolExecutionResult(content: "oldString xuất hiện \(occurrences) lần — thêm ngữ cảnh hoặc đặt replaceAll=true.", isError: true)
            }
            let updated = replaceAll
                ? original.replacingOccurrences(of: oldString, with: newString)
                : original.replacingFirstOccurrence(of: oldString, with: newString)
            try await runner.writeFile(path, content: updated)
            return ToolExecutionResult(content: "Đã sửa \(path) (\(replaceAll ? occurrences : 1) chỗ)")

        case "glob":
            let pattern = arguments["pattern"] as? String ?? ""
            let path = arguments["path"] as? String ?? runner.workspaceRoot(sessionID: sessionID)
            let includeHidden = arguments["includeHidden"] as? Bool ?? false
            let limit = min(arguments["limit"] as? Int ?? 200, 2000)
            let matches = try await runner.glob(pattern: pattern, path: path,
                                                includeHidden: includeHidden, limit: limit)
            return ToolExecutionResult(content: matches.isEmpty ? "(không có file khớp)" : matches.joined(separator: "\n"))

        case "grep":
            let pattern = arguments["pattern"] as? String ?? ""
            guard !pattern.isEmpty else { return ToolExecutionResult(content: "Pattern rỗng.", isError: true) }
            let path = arguments["path"] as? String ?? runner.workspaceRoot(sessionID: sessionID)
            let matches = try await runner.grep(pattern: pattern,
                                                path: path,
                                                glob: arguments["glob"] as? String,
                                                literal: arguments["literal"] as? Bool ?? false,
                                                caseSensitive: arguments["caseSensitive"] as? Bool ?? true,
                                                limit: min(arguments["limit"] as? Int ?? 200, 2000))
            return ToolExecutionResult(content: matches.isEmpty ? "(không khớp)" : matches.joined(separator: "\n"))

        case "webfetch":
            let url = arguments["url"] as? String ?? ""
            guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return ToolExecutionResult(content: "URL phải là http(s).", isError: true)
            }
            let timeout = min(Double(arguments["timeout"] as? Int ?? 30), 120)
            let text = try await WebFetcher.fetch(url: parsed, timeout: timeout)
            let format = arguments["format"] as? String ?? "markdown"
            return ToolExecutionResult(content: format == "html" ? text : WebFetcher.toPlainText(text))

        case "todowrite":
            let raw = arguments["todos"] as? [[String: Any]] ?? []
            todos = raw.compactMap { dict in
                guard let content = dict["content"] as? String else { return nil }
                return TodoItem(content: content, status: dict["status"] as? String ?? "pending")
            }
            let rendered = todos.map { "- [\($0.status)] \($0.content)" }.joined(separator: "\n")
            return ToolExecutionResult(content: rendered.isEmpty ? "Danh sách rỗng." : rendered)

        case "skill":
            guard let skills else { return ToolExecutionResult(content: "Skill loader chưa bật.", isError: true) }
            let name = arguments["name"] as? String ?? ""
            let body = try await skills.loadBody(name: name)
            return ToolExecutionResult(content: body)

        case "ictrl_device_info":
            guard let ictrl else { return ToolExecutionResult(content: "iCTRL chưa cấu hình.", isError: true) }
            let info = await ictrl.whoami()
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = (try? encoder.encode(info)) ?? Data()
            return ToolExecutionResult(content: String(data: data, encoding: .utf8) ?? "{}")

        case "ictrl_screenshot":
            guard let ictrl else { return ToolExecutionResult(content: "iCTRL chưa cấu hình.", isError: true) }
            let format = arguments["format"] as? String ?? "jpeg"
            let result = try await ictrl.call("screenshot", params: ["format": format])
            guard let base64 = result["data"] as? String, let bytes = Data(base64Encoded: base64) else {
                return ToolExecutionResult(content: "screenshot không trả `data` base64.", isError: true)
            }
            let path = try WorkspacePath.resolve("shots/shot-\(Int(Date().timeIntervalSince1970)).\(format == "png" ? "png" : "jpg")",
                                                 sessionID: sessionID)
            // Ghi qua shell để không cần thêm API nhị phân trên runner.
            let tempName = "shot-\(UUID().uuidString).b64"
            let tempPath = try WorkspacePath.resolve(".tmp/\(tempName)", sessionID: sessionID)
            try await runner.writeFile(tempPath, content: base64)
            _ = try await runner.run(command: "mkdir -p \"$(dirname '\(path)')\" && base64 -d '\(tempPath)' > '\(path)' && rm -f '\(tempPath)'",
                                     workdir: runner.workspaceRoot(sessionID: sessionID), timeout: 30)
            return ToolExecutionResult(content: "Ảnh đã lưu: \(path) (\(bytes.count) byte)")

        case "ictrl_tap":
            guard let ictrl else { return ToolExecutionResult(content: "iCTRL chưa cấu hình.", isError: true) }
            let x = arguments["x"] as? Int ?? 0
            let y = arguments["y"] as? Int ?? 0
            let result = try await ictrl.call("tap", params: ["x": x, "y": y])
            return ToolExecutionResult(content: "\(result)")

        case "ictrl_type":
            guard let ictrl else { return ToolExecutionResult(content: "iCTRL chưa cấu hình.", isError: true) }
            let text = arguments["text"] as? String ?? ""
            let result = try await ictrl.call("type", params: ["text": text])
            return ToolExecutionResult(content: "\(result)")

        case "ictrl_call":
            guard let ictrl else { return ToolExecutionResult(content: "iCTRL chưa cấu hình.", isError: true) }
            let method = arguments["method"] as? String ?? ""
            let params = arguments["params"] as? [String: Any] ?? [:]
            let result = try await ictrl.call(method, params: params)
            return ToolExecutionResult(content: "\(result)")

        default:
            return ToolExecutionResult(content: "Tool không tồn tại: \(name)", isError: true)
        }
    }

    public func currentTodos() -> [TodoItem] { todos }

    /// Lấy (và reset) diff của các file đã bị write/edit trong lượt này.
    public func takePendingDiffs() async -> [DiffGenerator.FileDiff] {
        guard let changeTracker else { return [] }
        return await changeTracker.pendingDiffs()
    }
}

// MARK: - Helpers

extension String {
    func replacingFirstOccurrence(of target: String, with replacement: String) -> String {
        guard let range = range(of: target) else { return self }
        return replacingCharacters(in: range, with: replacement)
    }
}

/// `webfetch` tối giản: tải về, bỏ thẻ HTML.
enum WebFetcher {
    static func fetch(url: URL, timeout: TimeInterval) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) OpenCodeMinis", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw OpenCodeError.toolFailed(tool: "webfetch",
                                           message: "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Bỏ tag, gộp khoảng trắng — đủ để model đọc nội dung, không kéo cả CSS/JS.
    static func toPlainText(_ html: String) -> String {
        var text = html
        for tag in ["script", "style", "noscript"] {
            text = text.replacingOccurrences(of: "<\(tag)[^>]*>[\\s\\S]*?</\(tag)>",
                                             with: " ", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        text = text.replacingOccurrences(of: "&lt;", with: "<")
        text = text.replacingOccurrences(of: "&gt;", with: ">")
        text = text.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
