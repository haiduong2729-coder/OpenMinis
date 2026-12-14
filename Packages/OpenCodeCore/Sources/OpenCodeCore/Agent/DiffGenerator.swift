import Foundation

/// Sinh diff **ngay trên máy** từ thay đổi trong workspace — không cần server.
/// Dùng cho card "View diff" trong ChatView và cho `git diff` fallback.
public enum DiffGenerator {

    public struct Line: Sendable, Equatable {
        public enum Kind: String, Sendable { case context = " ", added = "+", removed = "-" }
        public var kind: Kind
        public var text: String
    }

    public struct Hunk: Sendable, Equatable {
        public var oldStart: Int
        public var oldCount: Int
        public var newStart: Int
        public var newCount: Int
        public var lines: [Line]
    }

    public struct FileDiff: Sendable, Equatable {
        public var path: String
        public var hunks: [Hunk]
        public var added: Int
        public var removed: Int
        public var truncated: Bool

        public var isEmpty: Bool { hunks.isEmpty }
    }

    /// Giới hạn để không treo máy khi file khổng lồ (LCS là O(n·m)).
    public static let maxLines = 4000

    /// Unified diff kiểu `git diff` (context 3 dòng).
    public static func unifiedDiff(path: String, old: String, new: String, context: Int = 3) -> FileDiff {
        let oldLines = old.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let newLines = new.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        guard oldLines.count <= maxLines, newLines.count <= maxLines else {
            let removed = oldLines.count, added = newLines.count
            let lines = oldLines.map { Line(kind: .removed, text: $0) }
                + newLines.map { Line(kind: .added, text: $0) }
            return FileDiff(path: path,
                            hunks: [Hunk(oldStart: 1, oldCount: removed,
                                         newStart: 1, newCount: added, lines: lines)],
                            added: added, removed: removed, truncated: true)
        }

        let ops = diffOps(oldLines, newLines)
        var added = 0, removed = 0
        for op in ops {
            switch op.kind {
            case .added: added += 1
            case .removed: removed += 1
            case .context: break
            }
        }
        return FileDiff(path: path,
                        hunks: makeHunks(ops, context: context),
                        added: added, removed: removed, truncated: false)
    }

    // MARK: - LCS diff

    private static func diffOps(_ a: [String], _ b: [String]) -> [Line] {
        // Bảng LCS; cắt bớt khi 1 phía rỗng.
        let n = a.count, m = b.count
        if n == 0 { return b.map { Line(kind: .added, text: $0) } }
        if m == 0 { return a.map { Line(kind: .removed, text: $0) } }

        var table = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j]
                    ? table[i + 1][j + 1] + 1
                    : max(table[i + 1][j], table[i][j + 1])
            }
        }

        var ops: [Line] = []
        var i = 0, j = 0
        while i < n && j < m {
            if a[i] == b[j] {
                ops.append(Line(kind: .context, text: a[i]))
                i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                ops.append(Line(kind: .removed, text: a[i]))
                i += 1
            } else {
                ops.append(Line(kind: .added, text: b[j]))
                j += 1
            }
        }
        while i < n { ops.append(Line(kind: .removed, text: a[i])); i += 1 }
        while j < m { ops.append(Line(kind: .added, text: b[j])); j += 1 }
        return ops
    }

    private static func makeHunks(_ ops: [Line], context: Int) -> [Hunk] {
        var hunks: [Hunk] = []
        var index = 0
        var oldLine = 1, newLine = 1

        while index < ops.count {
            // Tìm dòng thay đổi tiếp theo.
            while index < ops.count && ops[index].kind == .context {
                oldLine += 1; newLine += 1; index += 1
            }
            guard index < ops.count else { break }

            let hunkOldStart = max(1, oldLine - context)
            let hunkNewStart = max(1, newLine - context)
            var lines: [Line] = []
            var cursor = index

            // Lùi context phía trước.
            let back = min(context, index)
            for k in (index - back)..<index { lines.append(ops[k]) }
            var o = oldLine - back, nn = newLine - back

            var pendingContext = 0
            while cursor < ops.count {
                let op = ops[cursor]
                if op.kind == .context {
                    pendingContext += 1
                    lines.append(op)
                    o += 1; nn += 1; cursor += 1
                    // Đủ context rồi mà phía sau không còn thay đổi gần → đóng hunk.
                    if pendingContext > context * 2 { break }
                    continue
                }
                pendingContext = 0
                lines.append(op)
                if op.kind == .removed { o += 1 } else { nn += 1 }
                cursor += 1
            }
            // Cắt đuôi context dư.
            while let last = lines.last, last.kind == .context, lines.filter({ $0.kind != .context }).isEmpty == false {
                // Giữ tối đa `context` dòng context ở cuối.
                let trailing = lines.reversed().prefix { $0.kind == .context }.count
                if trailing > context {
                    lines.removeLast()
                    o -= 1; nn -= 1
                } else { break }
            }

            let oldCount = lines.filter { $0.kind != .added }.count
            let newCount = lines.filter { $0.kind != .removed }.count
            hunks.append(Hunk(oldStart: hunkOldStart, oldCount: oldCount,
                              newStart: hunkNewStart, newCount: newCount,
                              lines: lines))
            index = cursor
            oldLine = o; newLine = nn
        }
        return hunks
    }

    // MARK: - Rendering

    public static func renderUnified(_ diff: FileDiff) -> String {
        guard !diff.isEmpty else { return "" }
        var out = ["--- a/\(diff.path)", "+++ b/\(diff.path)"]
        for hunk in diff.hunks {
            out.append("@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@")
            for line in hunk.lines {
                out.append(line.kind.rawValue + line.text)
            }
        }
        return out.joined(separator: "\n")
    }

    /// Dữ liệu cho chế độ side-by-side: mỗi hàng gồm (trái, phải, loại).
    public struct SideBySideRow: Sendable, Equatable {
        public enum Kind: String, Sendable { case unchanged, changed, added, removed }
        public var kind: Kind
        public var left: String?
        public var right: String?
        public var leftNumber: Int?
        public var rightNumber: Int?
    }

    public static func sideBySide(_ diff: FileDiff) -> [SideBySideRow] {
        var rows: [SideBySideRow] = []
        for hunk in diff.hunks {
            var oldNo = hunk.oldStart, newNo = hunk.newStart
            var pendingRemoved: [(String, Int)] = []
            var pendingAdded: [(String, Int)] = []

            func flush() {
                let count = max(pendingRemoved.count, pendingAdded.count)
                for index in 0..<count {
                    let left = index < pendingRemoved.count ? pendingRemoved[index] : nil
                    let right = index < pendingAdded.count ? pendingAdded[index] : nil
                    let kind: SideBySideRow.Kind
                    if left != nil && right != nil { kind = .changed }
                    else if left != nil { kind = .removed }
                    else { kind = .added }
                    rows.append(SideBySideRow(kind: kind, left: left?.0, right: right?.0,
                                              leftNumber: left?.1, rightNumber: right?.1))
                }
                pendingRemoved.removeAll()
                pendingAdded.removeAll()
            }

            for line in hunk.lines {
                switch line.kind {
                case .context:
                    flush()
                    rows.append(SideBySideRow(kind: .unchanged, left: line.text, right: line.text,
                                              leftNumber: oldNo, rightNumber: newNo))
                    oldNo += 1; newNo += 1
                case .removed:
                    pendingRemoved.append((line.text, oldNo)); oldNo += 1
                case .added:
                    pendingAdded.append((line.text, newNo)); newNo += 1
                }
            }
            flush()
        }
        return rows
    }
}
