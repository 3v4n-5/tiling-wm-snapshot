// Log.swift — append-only dev log at ~/Library/Logs/tiling-wm.log.
// Simple by design for M0; revisit (os_log / rotation) at M6.

import Foundation

enum Log {
    private static let path = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/tiling-wm.log")

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// The input tap logs from its own thread; one writer at a time keeps lines whole.
    private static let lock = NSLock()

    static func info(_ msg: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "\(stamp.string(from: Date()))  \(msg)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
        if let h = try? FileHandle(forWritingTo: path) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? line.write(to: path, atomically: true, encoding: .utf8)
        }
    }
}
