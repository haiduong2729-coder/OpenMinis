import Foundation
import OSLog

/// Log một cửa cho cả package. Không telemetry, không upload — chỉ OSLog + ring buffer
/// trong bộ nhớ để màn Debug của app đọc được (yêu cầu "Zero Telemetry").
public enum OCLog {
    private static let logger = Logger(subsystem: "app.opencodominis.core", category: "core")

    /// Ring buffer thread-safe, giữ 500 dòng gần nhất cho UI Debug.
    public actor Buffer {
        public static let shared = Buffer()
        private var lines: [String] = []
        private let cap = 500

        func append(_ line: String) {
            lines.append(line)
            if lines.count > cap { lines.removeFirst(lines.count - cap) }
        }

        public func snapshot() -> [String] { lines }
        public func clear() { lines.removeAll() }
    }

    public enum Level: String, Sendable {
        case debug, info, warn, error
    }

    public static func log(_ level: Level, _ message: @autoclosure () -> String,
                           file: String = #fileID, line: Int = #line) {
        let text = message()
        switch level {
        case .debug: logger.debug("\(text, privacy: .public)")
        case .info:  logger.info("\(text, privacy: .public)")
        case .warn:  logger.warning("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let short = file.split(separator: "/").last.map(String.init) ?? file
        let rendered = "[\(stamp)] \(level.rawValue.uppercased()) \(short):\(line) \(text)"
        Task { await Buffer.shared.append(rendered) }
    }

    public static func debug(_ m: @autoclosure () -> String) { log(.debug, m()) }
    public static func info(_ m: @autoclosure () -> String) { log(.info, m()) }
    public static func warn(_ m: @autoclosure () -> String) { log(.warn, m()) }
    public static func error(_ m: @autoclosure () -> String) { log(.error, m()) }
}

/// Lỗi chung của engine. Mọi lỗi đi qua đây để UI map sang card tiếng Việt/Anh.
public enum OpenCodeError: Error, LocalizedError, Sendable {
    case badConfig(String)
    case missingAPIKey(provider: String)
    case unsupportedProtocol(String)
    case http(status: Int, body: String, requestID: String?)
    case sse(String)
    case decoding(String)
    case toolNotPermitted(String)
    case toolFailed(tool: String, message: String)
    case cancelled
    case ictrl(String)
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .badConfig(let s):        return "Cấu hình không hợp lệ: \(s)"
        case .missingAPIKey(let p):    return "Thiếu API key cho provider “\(p)”"
        case .unsupportedProtocol(let p): return "Wire protocol chưa hỗ trợ: \(p)"
        case .http(let status, let body, let rid):
            let tail = rid.map { " (request \($0))" } ?? ""
            return "HTTP \(status)\(tail): \(body.prefix(600))"
        case .sse(let s):              return "Lỗi stream SSE: \(s)"
        case .decoding(let s):         return "Không parse được response: \(s)"
        case .toolNotPermitted(let t): return "Tool “\(t)” bị policy chặn"
        case .toolFailed(let t, let m): return "Tool “\(t)” lỗi: \(m)"
        case .cancelled:               return "Đã huỷ"
        case .ictrl(let s):            return "iCTRL: \(s)"
        case .keychain(let st):        return "Keychain lỗi (OSStatus \(st))"
        }
    }
}
