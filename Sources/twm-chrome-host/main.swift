// twm-chrome-host — native-messaging host between tiling-wm and its Chrome extension.
//
// Chrome starts this when the extension (chrome/) connects and keeps it running while
// the port is open. It listens on a Unix socket: the WM connects, writes one JSON
// request, closes its write side and reads back one JSON reply. To and from Chrome,
// each message is a 4-byte native-endian length followed by UTF-8 JSON.
//
// build.sh registers this binary with Chrome (NativeMessagingHosts/local.tiling_wm.json).

import Foundation

// A WM that hung up before the reply must not take the host down with SIGPIPE.
signal(SIGPIPE, SIG_IGN)

// Keep in step with ChromeBridge.socketPath in the WM.
let dir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/tiling-wm")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let path = dir.appendingPathComponent("chrome.sock").path

func readExactly(_ n: Int) -> Data? {
    var d = Data()
    while d.count < n {
        let chunk = FileHandle.standardInput.readData(ofLength: n - d.count)
        if chunk.isEmpty { return nil }
        d.append(chunk)
    }
    return d
}

func sendToChrome(_ body: Data) {
    var n = UInt32(body.count)
    var frame = Data(bytes: &n, count: 4)
    frame.append(body)
    FileHandle.standardOutput.write(frame)
}

// Replies from the extension. Chrome closing the port ends stdin, and the host with it.
var replies: [Data] = []
let cond = NSCondition()
Thread {
    while let len = readExactly(4) {
        let n = len.withUnsafeBytes { $0.load(as: UInt32.self) }
        guard let body = readExactly(Int(n)) else { break }
        cond.lock(); replies.append(body); cond.signal(); cond.unlock()
    }
    unlink(path)
    exit(0)
}.start()

unlink(path)
let fd = socket(AF_UNIX, SOCK_STREAM, 0)
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
withUnsafeMutableBytes(of: &addr.sun_path) { p in
    p.copyBytes(from: Array(path.utf8).prefix(p.count - 1))
}
let bound = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard bound == 0, listen(fd, 4) == 0 else { exit(1) }

while true {
    let c = accept(fd, nil, nil)
    if c < 0 { continue }
    var req = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let r = read(c, &buf, buf.count)
        if r <= 0 { break }
        req.append(contentsOf: buf[0..<r])
    }
    cond.lock()
    replies.removeAll()
    sendToChrome(req)
    let deadline = Date().addingTimeInterval(2)
    while replies.isEmpty && cond.wait(until: deadline) {}
    let reply = replies.isEmpty ? Data(#"{"ok":false,"error":"no reply from Chrome"}"#.utf8)
                                : replies.removeFirst()
    cond.unlock()
    _ = reply.withUnsafeBytes { write(c, $0.baseAddress, reply.count) }
    close(c)
}
