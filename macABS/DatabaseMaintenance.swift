//
//  DatabaseMaintenance.swift
//
//  "Compact Database…" (issue #9). Audiobookshelf's SQLite database only
//  grows: deleting items leaves free pages behind. VACUUM rewrites the file
//  without them, but it must run while nothing else has the database open --
//  and macABS is the one thing that controls when the server runs.
//
//  Steps: stop the server, check there is room for a backup plus the rewrite,
//  copy config/ to backups/, quick_check the database, VACUUM it with the
//  sqlite3 tool that ships with macOS, report the size before/after, and
//  start the server again if it was running. VACUUM is atomic, so a failure
//  leaves the original database untouched.
//

import AppKit
import Combine
import Foundation

@MainActor
final class DatabaseMaintainer: ObservableObject {
    // Not private(set): DataRecovery.swift (restore / erase) shares them.
    @Published var isBusy = false
    /// Last outcome, shown under the menu item. Not persisted.
    @Published var statusLine = ""

    let server: ServerProcessManager
    let updater: ABSUpdater
    let backupsToKeep = 3

    init(server: ServerProcessManager, updater: ABSUpdater) {
        self.server = server
        self.updater = updater
    }

    private var databaseURL: URL {
        ABSRuntime.configDirectory.appendingPathComponent("absdatabase.sqlite")
    }

    /// Asks first, because the server stops for a moment.
    func confirmAndCompact() {
        guard !isBusy, !updater.isBusy else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Compact the Audiobookshelf database?"
        alert.informativeText = "Audiobookshelf stops briefly while unused space is reclaimed. A backup of its configuration is made first, and the server starts again afterwards if it was running."
        alert.addButton(withTitle: "Compact")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await compact() }
    }

    func compact() async {
        guard !isBusy, !updater.isBusy, !server.maintenanceBusy else { return }
        let database = databaseURL
        guard FileManager.default.fileExists(atPath: database.path) else {
            statusLine = "No database yet -- start Audiobookshelf once first."
            return
        }

        isBusy = true
        server.maintenanceBusy = true
        let wasRunning = server.isRunningOrStarting
        statusLine = "Stopping Audiobookshelf…"
        server.log("Compacting the database: stopping the server first.")
        await server.stopAndWait()

        statusLine = "Compacting the database…"
        let config = ABSRuntime.configDirectory
        let backups = ABSRuntime.backupsDirectory
        let keep = backupsToKeep
        let outcome: Result<CompactResult, Error> = await Task.detached(priority: .utility) {
            Result { try Self.perform(database: database, config: config, backups: backups, keep: keep) }
        }.value

        let message: String
        switch outcome {
        case .success(let result):
            let before = Self.format(result.before)
            let after = Self.format(result.after)
            if result.after < result.before {
                message = "Database compacted: \(before) → \(after) (saved \(Self.format(result.before - result.after)))."
            } else {
                message = "Database was already compact (\(before)); nothing to reclaim."
            }
            server.log("\(message) Backup: \(result.backupName).")
        case .failure(let error):
            message = "Compacting failed: \(error.localizedDescription) The database was left as it was."
            server.log(message)
        }
        statusLine = message

        isBusy = false
        server.maintenanceBusy = false
        if wasRunning { server.start() }
    }

    // MARK: - Work (off the main actor)

    private nonisolated struct CompactResult: Sendable {
        let before: Int64
        let after: Int64
        let backupName: String
    }

    private nonisolated enum MaintenanceError: LocalizedError {
        case notEnoughSpace(needed: Int64, available: Int64)
        case integrity(String)
        case sqlite(String)
        case backup(String)

        var errorDescription: String? {
            switch self {
            case .notEnoughSpace(let needed, let available):
                return "not enough free disk space (needs about \(DatabaseMaintainer.format(needed)), \(DatabaseMaintainer.format(available)) available)."
            case .integrity(let output): return "the database failed its integrity check (\(output))."
            case .sqlite(let why): return "sqlite3 reported: \(why)."
            case .backup(let why): return "could not back up config (\(why))."
            }
        }
    }

    private nonisolated static func perform(database: URL, config: URL, backups: URL, keep: Int) throws -> CompactResult {
        let fm = FileManager.default
        let before = fileSize(database)

        // Room for the backup copy plus VACUUM's temporary rewrite.
        let needed = directorySize(config) + before + 50_000_000
        if let free = try? config.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < needed {
            throw MaintenanceError.notEnoughSpace(needed: needed, available: free)
        }

        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let backup = backups.appendingPathComponent("config-\(stamp.string(from: Date()))-precompact", isDirectory: true)
        do {
            try fm.createDirectory(at: backups, withIntermediateDirectories: true)
            try fm.copyItem(at: config, to: backup)
        } catch {
            throw MaintenanceError.backup(error.localizedDescription)
        }

        let check = try sqlite(database, "PRAGMA quick_check;").trimmingCharacters(in: .whitespacesAndNewlines)
        guard check == "ok" else { throw MaintenanceError.integrity(String(check.prefix(200))) }

        _ = try sqlite(database, "VACUUM;")
        let after = fileSize(database)

        // Same policy as the update backups: newest few only. Names start
        // with a sortable timestamp.
        // Only config-* backups; erased-* folders are never pruned.
        if let names = try? fm.contentsOfDirectory(atPath: backups.path) {
            for name in names.filter({ $0.hasPrefix("config-") }).sorted().dropLast(keep) {
                try? fm.removeItem(at: backups.appendingPathComponent(name))
            }
        }
        return CompactResult(before: before, after: after, backupName: backup.lastPathComponent)
    }

    nonisolated static func sqlite(_ database: URL, _ sql: String, readOnly: Bool = false) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = (readOnly ? ["-readonly"] : []) + [database.path, sql]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(data: errData, encoding: .utf8) ?? "exit \(process.terminationStatus)"
            throw MaintenanceError.sqlite(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(data: outData, encoding: .utf8) ?? ""
    }

    nonisolated static func fileSize(_ url: URL) -> Int64 {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber
        return size?.int64Value ?? 0
    }

    nonisolated static func directorySize(_ url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    nonisolated static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
