//
//  DataRecovery.swift
//
//  "Restore from Backup…" and "Erase All Data…" (issue #8).
//
//  macABS already backs up Audiobookshelf's config/ (database + settings)
//  before every update and every compaction. Restore puts one of those back;
//  Erase starts over from scratch. Neither deletes anything:
//
//   * Restore copies the chosen backup next to config/ first, then moves the
//     current config/ into backups/ as "config-<time>-before-restore" and
//     renames the copy into place. If any step fails, the original is put
//     back. The chosen backup itself is kept.
//   * Erase moves config/ and metadata/ into backups/erased-<time>/. Those
//     folders are never pruned automatically -- delete them in Finder once
//     you're sure.
//
//  Neither touches your audiobook/podcast files, which live wherever your
//  libraries point, only Audiobookshelf's own data folders. Both reuse
//  DatabaseMaintainer's busy flags so they can't overlap an update or a
//  compaction.
//

import AppKit
import Foundation

/// One automatic backup of config/ that macABS made.
nonisolated struct ConfigBackup: Sendable {
    let url: URL
    let date: Date
    /// Why it was made, e.g. "before compacting".
    let reason: String
    let size: Int64

    var name: String { url.lastPathComponent }

    var title: String {
        let when = date.formatted(date: .abbreviated, time: .shortened)
        return "\(when) – \(reason) (\(DatabaseMaintainer.format(size)))"
    }
}

extension DatabaseMaintainer {
    // MARK: - Restore

    func confirmAndRestore() {
        guard !isBusy, !updater.isBusy, !server.maintenanceBusy else { return }
        let backups = Self.availableBackups(in: ABSRuntime.backupsDirectory)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()

        guard !backups.isEmpty else {
            alert.messageText = "No backups to restore"
            alert.informativeText = "macABS backs up Audiobookshelf's database and settings before each Audiobookshelf update and before compacting the database. None have been made yet."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        alert.messageText = "Restore Audiobookshelf from a backup?"
        alert.informativeText = "Audiobookshelf stops, your current database and settings are kept as another backup, and the one you choose replaces them. Anything changed since then (listening progress, users, library edits) goes back to how it was. Your audiobook files and covers are not touched."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 380, height: 26), pullsDown: false)
        popup.addItems(withTitles: backups.map(\.title))
        alert.accessoryView = popup
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let chosen = backups[max(0, min(popup.indexOfSelectedItem, backups.count - 1))]
        Task { await restore(chosen) }
    }

    func restore(_ backup: ConfigBackup) async {
        guard !isBusy, !updater.isBusy, !server.maintenanceBusy else { return }
        isBusy = true
        server.maintenanceBusy = true
        let wasRunning = server.isRunningOrStarting
        statusLine = "Stopping Audiobookshelf…"
        server.log("Restoring \(backup.name): stopping the server first.")
        await server.stopAndWait()

        statusLine = "Restoring the backup…"
        let source = backup.url
        let config = ABSRuntime.configDirectory
        let backups = ABSRuntime.backupsDirectory
        let outcome: Result<String, Error> = await Task.detached(priority: .utility) {
            Result { try Self.performRestore(backup: source, config: config, backups: backups) }
        }.value

        let message: String
        switch outcome {
        case .success(let kept):
            message = "Restored the backup from \(backup.date.formatted(date: .abbreviated, time: .shortened))."
            server.log("\(message) Your previous data is in backups/\(kept).")
        case .failure(let error):
            message = "Restore failed: \(error.localizedDescription) Your data was left as it was."
            server.log(message)
        }
        statusLine = message

        isBusy = false
        server.maintenanceBusy = false
        if wasRunning { server.start() }
    }

    // MARK: - Erase

    func confirmAndErase() {
        guard !isBusy, !updater.isBusy, !server.maintenanceBusy else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Erase all Audiobookshelf data?"
        alert.informativeText = "This resets Audiobookshelf to a brand-new install: users, libraries, listening progress and settings, plus its metadata folder (covers, caches and Audiobookshelf's own backups).\n\nNothing is deleted. Both folders are moved into the backups folder (erased-<date>), where you can recover them in Finder. Your audiobook and podcast files are not touched.\n\nIf Audiobookshelf is running it restarts and shows the first-time setup."
        // Cancel first so Return doesn't erase.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Erase")
        alert.buttons[1].hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        Task { await erase() }
    }

    func erase() async {
        guard !isBusy, !updater.isBusy, !server.maintenanceBusy else { return }
        isBusy = true
        server.maintenanceBusy = true
        let wasRunning = server.isRunningOrStarting
        statusLine = "Stopping Audiobookshelf…"
        server.log("Erasing all data: stopping the server first.")
        await server.stopAndWait()

        statusLine = "Moving data aside…"
        let config = ABSRuntime.configDirectory
        let metadata = ABSRuntime.metadataDirectory
        let backups = ABSRuntime.backupsDirectory
        let outcome: Result<String, Error> = await Task.detached(priority: .utility) {
            Result { try Self.performErase(config: config, metadata: metadata, backups: backups) }
        }.value

        let message: String
        switch outcome {
        case .success(let folder):
            message = "All data moved to backups/\(folder). Audiobookshelf will set up fresh on the next start."
            server.log(message)
        case .failure(let error):
            message = "Erase failed: \(error.localizedDescription) Your data was left as it was."
            server.log(message)
        }
        statusLine = message

        isBusy = false
        server.maintenanceBusy = false
        // If it was running, start() opens the first-time setup because
        // config/ no longer holds a database.
        if wasRunning { server.start() }
    }

    // MARK: - Work (off the main actor)

    private nonisolated enum RecoveryError: LocalizedError {
        case noDatabase
        case integrity(String)
        case notEnoughSpace(needed: Int64, available: Int64)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noDatabase: return "that backup has no database in it."
            case .integrity(let output): return "the backup's database failed its integrity check (\(output))."
            case .notEnoughSpace(let needed, let available):
                return "not enough free disk space (needs about \(DatabaseMaintainer.format(needed)), \(DatabaseMaintainer.format(available)) available)."
            case .failed(let why): return why
            }
        }
    }

    /// Backups macABS made (config-*), newest first, that actually contain a
    /// database. Backups from before the first run can be empty folders;
    /// restoring one of those would just be an erase.
    nonisolated static func availableBackups(in directory: URL) -> [ConfigBackup] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyyMMdd-HHmmss"

        var found: [ConfigBackup] = []
        for name in names where name.hasPrefix("config-") {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: url.appendingPathComponent("absdatabase.sqlite").path) else { continue }
            // config-<yyyyMMdd>-<HHmmss>-<label>
            let parts = name.split(separator: "-", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count >= 3, let date = parser.date(from: "\(parts[1])-\(parts[2])") else { continue }
            let label = parts.count == 4 ? String(parts[3]) : ""
            found.append(ConfigBackup(url: url, date: date, reason: describe(label), size: directorySize(url)))
        }
        return found.sorted { $0.date > $1.date }
    }

    private nonisolated static func describe(_ label: String) -> String {
        switch label {
        case "precompact": return "before compacting"
        case "before-restore": return "before a restore"
        case "": return "backup"
        // The updater labels its backup with the version it was leaving.
        default: return label.hasPrefix("v") ? "before update from \(label)" : label
        }
    }

    private nonisolated static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    /// Returns the name of the folder in backups/ that now holds the data
    /// that was replaced.
    private nonisolated static func performRestore(backup: URL, config: URL, backups: URL) throws -> String {
        let fm = FileManager.default
        let database = backup.appendingPathComponent("absdatabase.sqlite")
        guard fm.fileExists(atPath: database.path) else { throw RecoveryError.noDatabase }

        // The copy needs room next to config/; the old config is only renamed.
        let needed = directorySize(backup) + 50_000_000
        if let free = try? config.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < needed {
            throw RecoveryError.notEnoughSpace(needed: needed, available: free)
        }

        // Refuse a damaged backup before anything has moved. Read-only so the
        // backup itself isn't modified.
        let check = try sqlite(database, "PRAGMA quick_check;", readOnly: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard check == "ok" else { throw RecoveryError.integrity(String(check.prefix(200))) }

        let staging = config.deletingLastPathComponent().appendingPathComponent("config.restoring", isDirectory: true)
        let kept = "config-\(stamp())-before-restore"
        let keptURL = backups.appendingPathComponent(kept, isDirectory: true)
        do {
            try? fm.removeItem(at: staging)
            try fm.copyItem(at: backup, to: staging)
            try fm.createDirectory(at: backups, withIntermediateDirectories: true)
            let hadConfig = fm.fileExists(atPath: config.path)
            if hadConfig { try fm.moveItem(at: config, to: keptURL) }
            do {
                try fm.moveItem(at: staging, to: config)
            } catch {
                // Put the original back.
                if hadConfig {
                    do { try fm.moveItem(at: keptURL, to: config) } catch {
                        throw RecoveryError.failed("could not put your data back; it is safe in backups/\(kept).")
                    }
                }
                throw error
            }
        } catch let error as RecoveryError {
            try? fm.removeItem(at: staging)
            throw error
        } catch {
            try? fm.removeItem(at: staging)
            throw RecoveryError.failed("could not restore (\(error.localizedDescription)).")
        }
        return kept
    }

    /// Returns the name of the erased-<time> folder the data was moved into.
    private nonisolated static func performErase(config: URL, metadata: URL, backups: URL) throws -> String {
        let fm = FileManager.default
        let folder = "erased-\(stamp())"
        let destination = backups.appendingPathComponent(folder, isDirectory: true)
        let movedConfig = destination.appendingPathComponent("config", isDirectory: true)
        let movedMetadata = destination.appendingPathComponent("metadata", isDirectory: true)
        var configMoved = false
        do {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            if fm.fileExists(atPath: config.path) {
                try fm.moveItem(at: config, to: movedConfig)
                configMoved = true
            }
            if fm.fileExists(atPath: metadata.path) {
                try fm.moveItem(at: metadata, to: movedMetadata)
            }
        } catch {
            // Undo the half-done move so nothing is left split.
            if configMoved {
                do { try fm.moveItem(at: movedConfig, to: config) } catch {
                    throw RecoveryError.failed("could not finish; your data is safe in backups/\(folder).")
                }
            }
            // Remove the folder only if it is empty -- never with data in it.
            if (try? fm.contentsOfDirectory(atPath: destination.path))?.isEmpty == true {
                try? fm.removeItem(at: destination)
            }
            throw RecoveryError.failed("could not move the data folders (\(error.localizedDescription)).")
        }
        return folder
    }
}
