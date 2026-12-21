import Foundation

/// Appends timestamped lines to ~/Library/Logs/SlideChick.log. The log survives relaunches,
/// so a problem can be traced after the fact; it starts over once it passes 4 MB.
enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SlideChick.log")
    private static let queue = DispatchQueue(label: "slidechick.log")
    private static let start = Date()
    private static let handle: FileHandle? = {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
        if size == nil || size! > 4_000_000 { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
        handle?.write("\n==== launch \(Date()) ====\n".data(using: .utf8)!)
        return handle
    }()

    static func write(_ message: @autoclosure () -> String) {
        let line = String(format: "%8.3f %@\n", Date().timeIntervalSince(start), message())
        queue.async { handle?.write(line.data(using: .utf8)!) }
    }

    /// The last `limit` lines written since this launch (everything queued so far included).
    static func recent(limit: Int) -> [String] {
        queue.sync {}  // let pending writes land first
        guard let file = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? file.close() }
        let size = (try? file.seekToEnd()) ?? 0
        let window: UInt64 = 1_000_000
        try? file.seek(toOffset: size > window ? size - window : 0)
        let text = String(decoding: file.readDataToEndOfFile(), as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if let launch = lines.lastIndex(where: { $0.hasPrefix("==== launch") }) { lines = Array(lines[launch...]) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return Array(lines.suffix(limit))
    }

    /// Seconds since launch, on the same clock as the log's first column.
    static var uptime: TimeInterval { Date().timeIntervalSince(start) }
}
