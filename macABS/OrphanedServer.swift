//
//  OrphanedServer.swift
//
//  The Audiobookshelf server is a separate Node process. If macABS itself
//  dies without going through Quit -- force quit, a crash, `kill -9`, or
//  Stop in Xcode while developing -- nothing tells the server to stop, and
//  it keeps its port. The next launch would then fail with "port in use" or
//  drift to another port (issue #24).
//
//  macABS writes the server's pid to server.pid in its data folder. On the
//  next start it uses these helpers to decide whether that pid is a leftover
//  to stop. It only ever acts on a process that is
//    * still alive,
//    * a Node binary from inside a macABS bundle or macABS's own versions
//      folder (so a recycled pid belonging to something else is left alone),
//    * and has been orphaned -- its parent is launchd (pid 1). A server
//      whose parent is another running macABS (for example an installed copy
//      and an Xcode build open at the same time) is NOT touched.
//

import Darwin
import Foundation

nonisolated enum OrphanedServer {
    // MARK: - pid file

    static func readPID(_ file: URL) -> pid_t? {
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1 else { return nil }
        return pid
    }

    static func writePID(_ pid: pid_t, to file: URL) {
        try? "\(pid)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    /// Removes the file. With `ifMatching`, only if it still names that pid,
    /// so a newer server's file isn't deleted by an older one's exit.
    static func removePID(at file: URL, ifMatching pid: pid_t? = nil) {
        if let pid, readPID(file) != pid { return }
        try? FileManager.default.removeItem(at: file)
    }

    // MARK: - Finding a leftover

    /// The pid of a leftover server to stop, or nil. Cleans up a stale file.
    static func find(pidFile: URL) -> pid_t? {
        guard let pid = readPID(pidFile) else { return nil }
        guard isAlive(pid) else {
            removePID(at: pidFile)
            return nil
        }
        guard let path = executablePath(of: pid), path.hasSuffix("/node/bin/node"), path.contains("macABS") else {
            // The pid was recycled by something unrelated.
            removePID(at: pidFile)
            return nil
        }
        // Only an orphan: a live macABS still owns its own server.
        guard parentPID(of: pid) == 1 else { return nil }
        return pid
    }

    static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    // MARK: - Stopping it

    /// SIGTERM, then SIGKILL if it hasn't exited after `gracePeriod`.
    /// Returns true once the process is gone.
    static func terminate(_ pid: pid_t, gracePeriod: TimeInterval) async -> Bool {
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(gracePeriod)
        while Date() < deadline {
            if !isAlive(pid) { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        kill(pid, SIGKILL)
        for _ in 0..<25 {
            if !isAlive(pid) { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return !isAlive(pid)
    }
}
