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
}
