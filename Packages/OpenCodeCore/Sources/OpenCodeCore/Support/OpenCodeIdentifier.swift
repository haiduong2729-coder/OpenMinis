import Foundation

/// Sinh ID đúng định dạng `anomalyco/opencode`.
///
/// Nguồn đối chiếu: `packages/schema/src/identifier.ts` (hàm `create`) và
/// `packages/schema/src/session-id.ts` (`"ses_" + descending()`).
///
/// Thuật toán upstream:
/// ```
/// length = 26, chars = "0-9A-Za-z" (62 ký tự)
/// current = BigInt(timestamp) * 0x1000 + counter
/// value   = descending ? ~current : current
/// time    = 6 byte của value, big-endian  → 12 ký tự hex
/// random  = 14 ký tự base62 (byte % 62)
/// id      = time + random                  → 26 ký tự
/// session = "ses_" + id
/// ```
/// Vì vậy `ses_` + 26 ký tự (tổng 30). Regex `^ses_[0-9a-f]{64}$` trong
/// `session/model-request.ts:538` chỉ dùng cho ID kiểu cũ (64 hex) để cắt prefix
/// khi làm cache key — không phải định dạng hiện hành.
public enum OpenCodeIdentifier {
    private static let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
    private static let bodyLength = 14      // 26 - 12 ký tự hex thời gian

    // Trạng thái tăng dần phải tuần tự như upstream: cùng một ms thì counter +1.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastTimestamp: UInt64 = 0
    nonisolated(unsafe) private static var counter: UInt64 = 0

    /// `Identifier.descending()` — dùng cho session.
    public static func descending(timestamp: UInt64? = nil) -> String {
        create(descending: true, timestamp: timestamp ?? nowMillis())
    }

    /// `Identifier.ascending()` — dùng cho message, part…
    public static func ascending(timestamp: UInt64? = nil) -> String {
        create(descending: false, timestamp: timestamp ?? nowMillis())
    }

    public static func sessionID() -> String { "ses_" + descending() }
    public static func messageID() -> String { "msg_" + ascending() }
    public static func partID() -> String { "prt_" + ascending() }

    static func nowMillis() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    static func create(descending: Bool, timestamp: UInt64) -> String {
        lock.lock()
        if timestamp != lastTimestamp {
            lastTimestamp = timestamp
            counter = 0
        }
        counter += 1
        let count = counter
        lock.unlock()

        let current = timestamp &* 0x1000 &+ count
        let value = descending ? ~current : current

        var time = ""
        time.reserveCapacity(12)
        for index in 0..<6 {
            let byte = (value >> UInt64(40 - 8 * index)) & 0xff
            time += String(format: "%02x", UInt8(truncatingIfNeeded: byte))
        }

        var random = ""
        random.reserveCapacity(bodyLength)
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<bodyLength {
            let byte = UInt8.random(in: 0...255, using: &generator)
            random.append(alphabet[Int(byte) % alphabet.count])
        }
        return time + random
    }
}

/// `SessionAffinity.get()` — `session/model-request.ts` / `session/affinity.ts`:
/// con dùng chung affinity của cha, fork dùng của nguồn fork, còn lại là chính nó.
public enum SessionAffinity {
    public static func affinity(id: String, parentID: String?, forkSessionID: String?) -> String {
        parentID ?? forkSessionID ?? id
    }
}
