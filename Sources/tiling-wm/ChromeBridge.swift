// ChromeBridge.swift — ask Chrome, through the tiling-wm extension (chrome/), to open a
// window at a given frame.
//
// Chrome's own new window copies its last-used window: that window's display and its
// fullscreen state. With a video fullscreen on a second display, every $mod+o opened a
// fullscreen window there (2026-09-26). The extension creates the window at the frame the WM
// is about to tile it to, so it opens in the current space and nothing is moved after.
// Measured 49-72ms from request to reply, against 0.3-0.8s for `open -na`.

import Foundation

enum ChromeBridge {
    /// Keep in step with twm-chrome-host.
    static let socketPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/tiling-wm/chrome.sock").path

    /// Off the main thread. `done` gets true once Chrome reports the window created;
    /// false means no extension, no host, or no answer, and the caller falls back.
    static func newWindow(_ r: CGRect, done: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInteractive).async { done(request(r)) }
    }

    private static func request(_ r: CGRect) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // Longer than the host's own 2s wait on Chrome, so its answer always arrives.
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            p.copyBytes(from: Array(socketPath.utf8).prefix(p.count - 1))
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return false }
        let req = #"{"op":"newWindow","left":\#(Int(r.minX)),"top":\#(Int(r.minY)),"width":\#(Int(r.width)),"height":\#(Int(r.height))}"#
        guard req.withCString({ write(fd, $0, strlen($0)) }) > 0 else { return false }
        shutdown(fd, SHUT_WR)
        var buf = [UInt8](repeating: 0, count: 512)
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { return false }
        return String(decoding: buf[0..<n], as: UTF8.self).contains(#""ok":true"#)
    }
}
