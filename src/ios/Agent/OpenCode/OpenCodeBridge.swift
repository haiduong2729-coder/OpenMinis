import Foundation
import OpenCodeCore

/// Cầu nối giữa engine và sandbox iSH có sẵn trong OpenMinis.
///
/// Không viết lại gì của iSH: chỉ gọi `ISHKernel.shared.executeCommandAndWait`
/// (API trong `src/ios/iSH/ISHKernel.h`, ví dụ dùng ở `ISHCommandExecutionExample.swift`).
/// Mọi lệnh chạy trong guest Alpine, phạm vi `/var/minis/workspace/<session>/`.
public final class ISHKernelRunner: WorkspaceRunner, @unchecked Sendable {

    /// Serialize lệnh: `ISHKernel` chỉ có một console shell, chạy song song sẽ trộn output.
    private let lock = NSLock()

    public init() {}

    // MARK: - WorkspaceRunner

    public func workspaceRoot(sessionID: String) -> String {
        WorkspacePath.root(sessionID: sessionID)
    }

    public func run(command: String, workdir: String?, timeout: TimeInterval) async throws -> WorkspaceCommandOutput {
        let root = workdir ?? "/var/minis/workspace"
        let wrapped = "cd \(shellQuote(root)) 2>/dev/null || cd /var/minis/workspace; \(command)"

        let started = Date()
        let (output, error) = await execute(wrapped, timeout: timeout)
        let elapsed = Date().timeIntervalSince(started)

        if let error {
            let timedOut = (error as NSError).code == -2 || elapsed >= timeout - 0.5
            return WorkspaceCommandOutput(stdout: output ?? "",
                                          stderr: error.localizedDescription,
                                          exitCode: timedOut ? 124 : 1,
                                          timedOut: timedOut)
        }
        // iSH trả output gộp; không tách được stdout/stderr một cách đáng tin,
        // nên đặt tất cả vào stdout và để `combined` xử lý.
        return WorkspaceCommandOutput(stdout: output ?? "", stderr: "", exitCode: 0)
    }

    public func readFile(_ path: String) async throws -> String {
        let (output, error) = await execute("cat \(shellQuote(path))", timeout: 60)
        if let error, (output ?? "").isEmpty {
            throw OpenCodeError.toolFailed(tool: "read", message: error.localizedDescription)
        }
        return output ?? ""
    }

    public func writeFile(_ path: String, content: String) async throws {
        let directory = (path as NSString).deletingLastPathComponent
        // Ghi qua base64 để an toàn với mọi ký tự (nháy, newline, emoji, nhị phân).
        let base64 = Data(content.utf8).base64EncodedString()
        let temp = "/tmp/ocm-write-\(UUID().uuidString).b64"

        // Chia nhỏ để không vượt giới hạn độ dài dòng lệnh của shell.
        let chunkSize = 60_000
        var offset = base64.startIndex
        var first = true
        while offset < base64.endIndex {
            let end = base64.index(offset, offsetBy: chunkSize, limitedBy: base64.endIndex) ?? base64.endIndex
            let chunk = String(base64[offset..<end])
            let operatorSymbol = first ? ">" : ">>"
            let (_, error) = await execute("printf '%s' \(shellQuote(chunk)) \(operatorSymbol) \(shellQuote(temp))",
                                           timeout: 60)
            if let error { throw OpenCodeError.toolFailed(tool: "write", message: error.localizedDescription) }
            first = false
            offset = end
        }

        let command = """
        mkdir -p \(shellQuote(directory)) && base64 -d \(shellQuote(temp)) > \(shellQuote(path)) && rm -f \(shellQuote(temp))
        """
        let (_, error) = await execute(command, timeout: 120)
        if let error { throw OpenCodeError.toolFailed(tool: "write", message: error.localizedDescription) }
    }

    public func listDirectory(_ path: String) async throws -> [String] {
        let (output, _) = await execute("ls -1ap \(shellQuote(path)) 2>/dev/null", timeout: 30)
        return (output ?? "")
            .split(separator: "\n")
            .map(String.init)
            .filter { $0 != "./" && $0 != "../" }
    }

    public func glob(pattern: String, path: String?, includeHidden: Bool, limit: Int) async throws -> [String] {
        let root = path ?? "/var/minis/workspace"
        // Liệt kê rồi khớp bằng matcher của engine — tránh phụ thuộc `globstar` của busybox.
        let (output, _) = await execute("find \(shellQuote(root)) -type f 2>/dev/null", timeout: 120)
        let files = (output ?? "").split(separator: "\n").map(String.init)
        let relative = files.map { file -> (String, String) in
            let rel = file.hasPrefix(root.hasSuffix("/") ? root : root + "/")
                ? String(file.dropFirst(root.hasSuffix("/") ? root.count : root.count + 1))
                : file
            return (file, rel)
        }
        let matcher = GlobMatcher(pattern: pattern, includeHidden: includeHidden)
        return relative.filter { matcher.matches($0.1) }.map(\.0).prefix(limit).map { $0 }
    }

    public func grep(pattern: String, path: String?, glob: String?, literal: Bool,
                     caseSensitive: Bool, limit: Int) async throws -> [String] {
        var flags = "-rn"
        if !caseSensitive { flags += "i" }
        if literal { flags += "F" }
        if let glob, !glob.isEmpty { flags += " --include=\(shellQuote(glob))" }
        let target = path ?? "/var/minis/workspace"
        let command = "grep \(flags) -m \(max(1, limit)) -e \(shellQuote(pattern)) \(shellQuote(target)) 2>/dev/null | head -n \(limit)"
        let (output, _) = await execute(command, timeout: 120)
        return (output ?? "").split(separator: "\n").map(String.init)
    }

    // MARK: - Private

    private func execute(_ command: String, timeout: TimeInterval) async -> (String?, Error?) {
        await withCheckedContinuation { continuation in
            // ISHKernel dùng chung một console shell → xếp hàng, không chạy chồng.
            let work = {
                ISHKernel.shared.executeCommandAndWait(command, timeout: timeout) { output, error in
                    continuation.resume(returning: (output, error))
                }
            }
            if lock.try() {
                work()
                lock.unlock()
            } else {
                DispatchQueue.global(qos: .userInitiated).async {
                    self.lock.lock()
                    work()
                    self.lock.unlock()
                }
            }
        }
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Glob matcher hỗ trợ `**`, `*`, `?`, `{a,b}` — đủ cho tool `glob`.
struct GlobMatcher {
    let pattern: String
    let includeHidden: Bool

    func matches(_ path: String) -> Bool {
        if !includeHidden {
            let components = path.split(separator: "/")
            if components.contains(where: { $0.hasPrefix(".") }) { return false }
        }
        return expandBraces(pattern).contains { matchSegments(Array($0), Array(path)) }
    }

    private func expandBraces(_ value: String) -> [String] {
        guard let open = value.firstIndex(of: "{"),
              let close = value[open...].firstIndex(of: "}") else { return [value] }
        let prefix = String(value[value.startIndex..<open])
        let suffix = String(value[value.index(after: close)...])
        let options = value[value.index(after: open)..<close].split(separator: ",").map(String.init)
        return options.flatMap { expandBraces(prefix + $0 + suffix) }
    }

    /// `**` khớp nhiều segment, `*` khớp trong một segment.
    private func matchSegments(_ pattern: [Character], _ text: [Character]) -> Bool {
        var memo: [String: Bool] = [:]

        func go(_ pi: Int, _ ti: Int) -> Bool {
            let key = "\(pi):\(ti)"
            if let cached = memo[key] { return cached }
            var result: Bool

            if pi == pattern.count {
                result = ti == text.count
            } else if pattern[pi] == "*" && pi + 1 < pattern.count && pattern[pi + 1] == "*" {
                // `**` — gộp các dấu * liền nhau.
                var next = pi
                while next < pattern.count && pattern[next] == "*" { next += 1 }
                // Bỏ "/" ngay sau ** nếu có (dạng `**/x`).
                if next < pattern.count && pattern[next] == "/" {
                    result = go(next + 1, ti) || (ti < text.count && go(pi, ti + 1))
                } else {
                    result = go(next, ti) || (ti < text.count && go(pi, ti + 1))
                }
            } else if pattern[pi] == "*" {
                var next = ti
                result = false
                while true {
                    if go(pi + 1, next) { result = true; break }
                    if next >= text.count || text[next] == "/" { break }
                    next += 1
                }
            } else if ti < text.count && (pattern[pi] == "?" || pattern[pi] == text[ti]) {
                result = go(pi + 1, ti + 1)
            } else {
                result = false
            }
            memo[key] = result
            return result
        }
        return go(0, 0)
    }
}
