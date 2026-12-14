import Foundation

/// Nguồn đọc skill. Trong app là `/var/minis/skills/` trong iSH guest;
/// trong test là thư mục thật trên macOS.
public protocol SkillSource: Sendable {
    func skillDirectoryNames() async throws -> [String]
    func readFile(_ path: String) async throws -> String
}

/// Đọc qua `WorkspaceRunner` (iSH guest).
public struct WorkspaceSkillSource: SkillSource {
    let runner: any WorkspaceRunner
    public static let root = "/var/minis/skills"

    public init(runner: any WorkspaceRunner) { self.runner = runner }

    public func skillDirectoryNames() async throws -> [String] {
        let entries = try await runner.listDirectory(Self.root + "/")
        return entries
            .map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            .filter { !$0.hasPrefix(".") }
    }

    public func readFile(_ path: String) async throws -> String {
        try await runner.readFile(path)
    }
}

/// Đọc từ filesystem cục bộ (unit test / chế độ debug).
public struct LocalSkillSource: SkillSource {
    let root: URL
    public init(root: URL) { self.root = root }

    public func skillDirectoryNames() async throws -> [String] {
        let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
        return contents.filter { name in
            var isDir: ObjCBool = false
            let full = root.appendingPathComponent(name).path
            return FileManager.default.fileExists(atPath: full, isDirectory: &isDir) && isDir.boolValue
        }.sorted()
    }

    public func readFile(_ path: String) async throws -> String {
        // `path` có thể là đường dẫn guest tuyệt đối → map về root.
        let relative = path.hasPrefix("/var/minis/skills/")
            ? String(path.dropFirst("/var/minis/skills/".count))
            : path
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }
}

/// Loader `MinisSkills` với đúng 3 tầng như README của `OpenMinis/MinisSkills`:
///
/// 1. **Metadata** (`name` + `description`) — luôn nằm trong system prompt (~100 từ/skill).
/// 2. **Body** `SKILL.md` — chỉ nạp khi model gọi tool `skill` hoặc người dùng bật.
/// 3. **Tài nguyên** (`scripts/`, `references/`, `assets/`) — chỉ đọc/chạy khi được nhắc tới.
///
/// Ràng buộc frontmatter theo README:
/// - `name`: bắt buộc, ≤ 64 ký tự, lowercase kebab-case.
/// - `description`: bắt buộc, không rỗng, ≤ 1024 ký tự.
/// - `compatibility`: tuỳ chọn.
public actor MinisSkillLoader {

    public struct Skill: Sendable, Equatable, Identifiable {
        public var id: String { name }
        public let name: String
        public let description: String
        public let compatibility: String?
        public let directory: String
        public let body: String
        /// Tài nguyên đi kèm (tầng 3) — chỉ tên, chưa nạp nội dung.
        public let resources: [String]
    }

    public struct ValidationIssue: Sendable, Equatable {
        public let directory: String
        public let message: String
    }

    private let source: any SkillSource
    private var cache: [String: Skill] = [:]
    private var issues: [ValidationIssue] = []

    public init(source: any SkillSource) {
        self.source = source
    }

    // MARK: - Scan

    /// Quét toàn bộ skill một lần, cache lại. Trả về danh sách hợp lệ.
    @discardableResult
    public func reload() async -> [Skill] {
        var loaded: [Skill] = []
        issues.removeAll()
        let names: [String]
        do { names = try await source.skillDirectoryNames() } catch {
            issues.append(.init(directory: "-", message: "Không đọc được /var/minis/skills: \(error)"))
            return []
        }
        for name in names {
            let skillPath = "\(WorkspaceSkillSource.root)/\(name)/SKILL.md"
            do {
                let raw = try await source.readFile(skillPath)
                let parsed = try Self.parse(raw, directory: name)
                loaded.append(parsed)
                cache[name] = parsed
            } catch let error as SkillParseError {
                issues.append(.init(directory: name, message: error.description))
            } catch {
                // Thư mục không có SKILL.md là bình thường (assets…), bỏ qua im lặng.
                continue
            }
        }
        return loaded.sorted { $0.name < $1.name }
    }

    public func skills() async -> [Skill] {
        if cache.isEmpty { return await reload() }
        return cache.values.sorted { $0.name < $1.name }
    }

    public func validationIssues() -> [ValidationIssue] { issues }

    /// Tầng 1: metadata gọn cho system prompt.
    /// Giới hạn ~100 từ/skill: cắt description nếu quá dài.
    public func metadataPrompt(maxSkills: Int = 200) async -> String {
        let all = await skills().prefix(maxSkills)
        guard !all.isEmpty else { return "" }
        var lines = ["## Skills (load the body with the `skill` tool when relevant)"]
        for skill in all {
            let short = Self.truncateWords(skill.description, limit: 100)
            lines.append("- **\(skill.name)** — \(short)")
        }
        return lines.joined(separator: "\n")
    }

    /// Tầng 2: body đầy đủ, chỉ nạp khi cần.
    public func loadBody(name: String) async throws -> String {
        if let cached = cache[name] { return cached.body }
        let all = await reload()
        guard let match = all.first(where: { $0.name == name }) else {
            throw OpenCodeError.toolFailed(tool: "skill", message: "Không có skill “\(name)”")
        }
        return match.body
    }

    /// Tầng 3: đọc một tài nguyên cụ thể, có chặn thoát thư mục.
    public func loadResource(skill: String, relativePath: String) async throws -> String {
        guard !relativePath.contains("..") else {
            throw OpenCodeError.toolFailed(tool: "skill", message: "đường dẫn tài nguyên không hợp lệ")
        }
        let path = "\(WorkspaceSkillSource.root)/\(skill)/\(relativePath)"
        return try await source.readFile(path)
    }

    // MARK: - Parse

    public enum SkillParseError: Error, CustomStringConvertible {
        case missingFrontmatter
        case missingField(String)
        case invalidName(String)
        case descriptionTooLong(Int)

        public var description: String {
            switch self {
            case .missingFrontmatter: return "Thiếu YAML frontmatter (--- … ---)"
            case .missingField(let f): return "Thiếu field bắt buộc “\(f)”"
            case .invalidName(let n): return "name “\(n)” không phải lowercase kebab-case hoặc dài quá 64 ký tự"
            case .descriptionTooLong(let n): return "description dài \(n) ký tự (tối đa 1024)"
            }
        }
    }

    static func parse(_ raw: String, directory: String) throws -> Skill {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            throw SkillParseError.missingFrontmatter
        }
        guard let endIndex = lines.dropFirst().firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == "---"
        }) else { throw SkillParseError.missingFrontmatter }

        let frontmatterLines = Array(lines[1..<endIndex])
        let body = lines[(endIndex + 1)...].joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var fields: [String: String] = [:]
        var currentKey: String?
        var buffer: [String] = []

        func flush() {
            guard let key = currentKey else { return }
            fields[key] = buffer.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            buffer.removeAll()
        }

        for line in frontmatterLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if let colon = trimmed.firstIndex(of: ":"),
               !trimmed.hasPrefix("-"),
               line.first.map({ !$0.isWhitespace }) == true {
                flush()
                let key = String(trimmed[trimmed.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
                var value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if value == ">" || value == "|" || value == ">-" || value == "|-" { value = "" }
                currentKey = key
                if !value.isEmpty { buffer.append(value) }
            } else {
                buffer.append(trimmed)
            }
        }
        flush()

        guard let name = fields["name"], !name.isEmpty else { throw SkillParseError.missingField("name") }
        guard let description = fields["description"], !description.isEmpty else {
            throw SkillParseError.missingField("description")
        }
        guard name.count <= 64, isKebabCase(name) else { throw SkillParseError.invalidName(name) }
        guard description.count <= 1024 else { throw SkillParseError.descriptionTooLong(description.count) }

        return Skill(name: name,
                     description: description,
                     compatibility: fields["compatibility"].flatMap { $0.isEmpty ? nil : $0 },
                     directory: directory,
                     body: body,
                     resources: [])
    }

    static func isKebabCase(_ value: String) -> Bool {
        let pattern = "^[a-z0-9]+(-[a-z0-9]+)*$"
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    static func truncateWords(_ text: String, limit: Int) -> String {
        let words = text.split(separator: " ")
        guard words.count > limit else { return text }
        return words.prefix(limit).joined(separator: " ") + "…"
    }
}
