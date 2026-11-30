import Foundation
import NIO
import StreamProtocol
import LedgehostCore

// PointerTracker — tails `xquery pointer` for kinds 26 and 14 (the
// vendored contracts): the host's pointer position, sent to every
// watching session except the one driving input (the injector), and
// the host's cursor shape, sent to every watching session. Both run
// only while some session watches a source. `xquery` prints one
// "ptr <x> <y>" line (root coordinates) per move at ~30 Hz, and one
// "csr …" line per XFixes cursor-image change, which is the throttle
// — nothing goes on the wire while the pointer idles.
// Each watcher gets coordinates as fractions of ITS source's frame:
// the root for the desktop, the watched window's rect for a window
// source (inside=false when the pointer is outside it, matching the
// vendored "off the stream" payload). Per-session dedup on
// (inside,x,y) keeps repeated positions off the wire even when the
// `seen` counter moves.
// Cursor shapes are deduped by content signature (CursorDeduper) and
// coalesced to ≥20 ms between broadcasts — a new shape inside the
// window defers to the next tick's flush, latest wins. The current
// blob is cached so a session that starts viewing is handed the
// shape as it stands (deliverCursor).

final class PointerTracker {
    let loop: EventLoop
    private let display: String
    private let xauthority: String?
    private var process: Process?
    private var stopping = false
    private var pending = ""        // unterminated line fragment

    init(loop: EventLoop, display: String, xauthority: String?) {
        self.loop = loop
        self.display = display
        self.xauthority = xauthority
    }

    /// Called on the event loop whenever the watcher set may have
    /// changed: the tailer runs only while watchers exist — no
    /// viewers means no pointer traffic and no polling helper.
    func noteWatchersChanged() {
        if registry.watchers.isEmpty { stop() } else { start() }
    }

    private func start() {
        guard process == nil else { return }
        var paths: [String] = []
        if let exe = Bundle.main.executableURL {
            paths.append(exe.deletingLastPathComponent().appendingPathComponent("xquery").path)
        }
        paths.append(FileManager.default.currentDirectoryPath + "/bin/xquery")
        guard let url = paths.lazy.map({ URL(fileURLWithPath: $0) })
                .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            print(Log.stamp(), "ledgehostd: pointer: xquery not found — pointer updates unavailable")
            return
        }
        let p = Process()
        p.executableURL = url
        p.arguments = ["pointer"]
        var env: [String: String] = ["DISPLAY": display, "PATH": "/usr/bin:/bin",
                                   "HOME": NSHomeDirectory()]
        if let xauthority { env["XAUTHORITY"] = xauthority }
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardInput = Pipe()
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard !data.isEmpty, let self else { return }
            self.feed(bytes: data)
        }
        p.terminationHandler = { [weak self] _ in
            self?.loop.execute { [weak self] in
                guard let self, !self.stopping else { return }
                self.process = nil
                if !registry.watchers.isEmpty {
                    self.loop.scheduleTask(in: .seconds(1)) { [weak self] in self?.start() }
                }
            }
        }
        do { try p.run(); process = p }
        catch {
            print(Log.stamp(), "ledgehostd: pointer: xquery spawn failed: \(error)")
        }
    }

    func stop() {
        stopping = true
        process?.terminate()
        process = nil
        pending = ""
    }

    /// Parses on the readability queue; each completed line hops to
    /// the event loop. Lines: "root <w> <h>" (rootSize in the window
    /// tracker is authoritative; this line is consumed only), and
    /// "ptr <x> <y>" / "ptr -1 -1" (off the screen).
    private func feed(bytes: Data) {
        guard let chunk = String(data: bytes, encoding: .utf8) else { return }
        pending += chunk
        var lines: [String] = []
        while let nl = pending.firstIndex(of: "\n") {
            lines.append(String(pending[pending.startIndex..<nl]))
            pending.removeSubrange(pending.startIndex...nl)
        }
        for line in lines {
            if line.hasPrefix("ptr ") {
                let f = line.split(separator: " ")
                if f.count == 3,
                   let x = Int(f[1]), let y = Int(f[2]) {
                    let rx = x, ry = y
                    loop.execute { [weak self] in self?.broadcast(rx: rx, ry: ry) }
                }
            } else if line.hasPrefix("csr ") {
                if let image = CursorImage(line: line) {
                    let blob = image.shapeBlob()
                    let signature = image.signature
                    loop.execute { [weak self] in
                        self?.cursorChanged(blob: blob, signature: signature)
                    }
                } else {
                    print(Log.stamp(), "ledgehostd: pointer: malformed csr line (\(line.count) chars) — dropped")
                }
            }
        }
    }

    private func broadcast(rx: Int, ry: Int) {
        for session in registry.watchers where !session.isDrivingPointer {
            session.pointerChanged(rx: rx, ry: ry)
        }
    }

    // MARK: - Cursor shape (kind 14)

    private var deduper = CursorDeduper()
    /// The shape as it stands — handed to sessions that start viewing.
    private var currentBlob: Data?
    private var lastCursorSentAt: UInt64 = 0
    private var pendingCursor: Data?
    private var cursorFlushScheduled = false

    /// A watching session's first blob: the current shape, or none yet
    /// (the startup csr line lands within a tick of the tailer and
    /// broadcasts to it like any other watcher).
    func deliverCursor(to session: ConnectionHandler) {
        if let blob = currentBlob {
            session.cursorShape(blob)
        }
    }

    private func cursorChanged(blob: Data, signature: CursorImage.Signature) {
        guard deduper.shouldSend(signature) else { return }
        currentBlob = blob
        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastCursorSentAt >= 20_000_000 {
            lastCursorSentAt = now
            for session in registry.watchers {
                session.cursorShape(blob)
            }
        } else {
            // Inside the 20 ms window: hold the newest shape and flush
            // it once — bursts collapse to the latest blob.
            pendingCursor = blob
            guard !cursorFlushScheduled else { return }
            cursorFlushScheduled = true
            loop.scheduleTask(in: .milliseconds(20)) { [weak self] in
                guard let self else { return }
                self.cursorFlushScheduled = false
                if let blob = self.pendingCursor {
                    self.pendingCursor = nil
                    self.lastCursorSentAt = DispatchTime.now().uptimeNanoseconds
                    for session in registry.watchers {
                        session.cursorShape(blob)
                    }
                }
            }
        }
    }
}
