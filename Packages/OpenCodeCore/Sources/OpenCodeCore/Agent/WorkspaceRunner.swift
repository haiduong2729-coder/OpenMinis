import Foundation

/// Kết quả một lệnh trong sandbox.
public struct WorkspaceCommandOutput: Sendable, Equatable {
    public var stdout: String
    public var stderr: String
    public var exitCode: Int32
    public var timedOut: Bool

    public init(stdout: String = "", stderr: String = "", exitCode: Int32 = 0, timedOut: Bool = false) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.timedOut = timedOut
    }

    public var combined: String {
        var text = stdout
        if !stderr.isEmpty {
            if !text.isEmpty { text += "\n" }
            text += stderr
        }
        return text
    }
}

/// Bề mặt tối thiểu mà tool registry cần từ sandbox.
///
/// Trong app: `ISHKernelRunner` hiện thực bằng `ISHKernel.shared.executeCommandAndWait`
/// chạy trong `iSH-ARM64`, phạm vi `/var/minis/workspace/<session_id>/`
/// (`minis://workspace/`). Trong test: `MockWorkspaceRunner` dùng filesystem thật.
public protocol WorkspaceRunner: Sendable {
    /// Chạy `/bin/sh -c <command>` trong workdir (đường dẫn tuyệt đối trong guest).
    func run(command: String, workdir: String?, timeout: TimeInterval) async throws -> WorkspaceCommandOutput
    func readFile(_ path: String) async throws -> String
    func writeFile(_ path: String, content: String) async throws
    func listDirectory(_ path: String) async throws -> [String]
    func glob(pattern: String, path: String?, includeHidden: Bool, limit: Int) async throws -> [String]
    func grep(pattern: String, path: String?, glob: String?, literal: Bool,
              caseSensitive: Bool, limit: Int) async throws -> [String]
    /// Đường dẫn gốc của workspace cho session này (guest path).
    func workspaceRoot(sessionID: String) -> String
}

/// Chuẩn hoá đường dẫn người dùng/model đưa vào thành đường dẫn trong guest.
public enum WorkspacePath {
    /// `/var/minis/workspace/<sessionID>/`
    public static func root(sessionID: String) -> String {
        let safe = sessionID.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return "/var/minis/workspace/\(safe)/"
    }

    /// Chặn `..` thoát khỏi workspace và chuẩn hoá tương đối → tuyệt đối.
    public static func resolve(_ raw: String, sessionID: String) throws -> String {
        let root = root(sessionID: sessionID)
        var path = raw
        if path.hasPrefix("minis://workspace/") {
            path = String(path.dropFirst("minis://workspace/".count))
        }
        if path.hasPrefix("~/") { path = String(path.dropFirst(2)) }
        if path.hasPrefix("/") {
            // Cho phép đường dẫn tuyệt đối chỉ khi nằm trong workspace (hoặc /tmp an toàn).
            let normalized = normalize(path)
            guard normalized.hasPrefix(root) || normalized.hasPrefix("/tmp/") else {
                throw OpenCodeError.toolFailed(tool: "path",
                                               message: "đường dẫn ngoài workspace: \(raw)")
            }
            return normalized
        }
        return normalize(root + path)
    }

    static func normalize(_ path: String) -> String {
        var parts: [String] = []
        for component in path.split(separator: "/") {
            if component == "." { continue }
            if component == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(String(component))
        }
        return "/" + parts.joined(separator: "/")
    }
}
