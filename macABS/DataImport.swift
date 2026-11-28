//
//  DataImport.swift
//
//  "Import Existing Data…" (issue #3): bring an Audiobookshelf install that
//  ran somewhere else (Docker, a manual install, another Mac) into macABS.
//
//  Steps, in this order so nothing is lost if one fails:
//   1. Pick a folder. It must hold config/absdatabase.sqlite (or be that
//      config folder itself). Its database is integrity-checked read-only
//      and its size reported -- all before anything is stopped or moved.
//   2. Confirm. The dialog says what will be imported, that the server stops
//      for the copy and restarts afterwards if it was running, and what
//      happens to data macABS already has.
//   3. Copy the source beside macABS's data (config.importing /
//      metadata.importing). The source is only ever read.
//   4. Move macABS's current config/ and metadata/ into
//      backups/before-import-<time>/ (never pruned automatically), then
//      rename the copies into place. Any failure puts everything back.
//
//  The server must not be running while this happens, and macABS is the one
//  thing that decides that, so the same busy flags as compaction / restore
//  / erase apply.
//

import AppKit
import Foundation

/// A validated folder to import from.
nonisolated struct ImportSource: Sendable {
    let config: URL
    /// nil when there is no metadata folder next to the config.
    let metadata: URL?
    let configSize: Int64
    let metadataSize: Int64
}

/// What a finished import did, for the status line and log.
nonisolated struct ImportResult: Sendable {
    /// Folder in backups/ holding the data that was replaced, if any.
    let aside: String?
    /// Audiobookshelf's old backup folder, if it had to be repointed.
    let repointedBackupPath: String?
}

extension DatabaseMaintainer {
    // MARK: - Flow

    func confirmAndImport() {
        guard !isBusy, !updater.isBusy, !server.maintenanceBusy else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder that contains your existing Audiobookshelf config folder (and metadata folder, if you have one)."
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        Task { await importExistingData(from: picked) }
    }

    private func importExistingData(from picked: URL) async {
        guard !isBusy, !updater.isBusy, !server.maintenanceBusy else { return }
        isBusy = true
        statusLine = "Checking the folder…"

        let own = ABSRuntime.supportDirectory
        let inspected: Result<ImportSource, Error> = await Task.detached(priority: .utility) {
            Result { try Self.inspectImportFolder(picked, own: own) }
        }.value

        let source: ImportSource
        switch inspected {
        case .failure(let error):
            isBusy = false
            statusLine = ""
            alert("Can't import from that folder", error.localizedDescription)
            return
        case .success(let found):
            source = found
        }

        guard confirmImport(source, folderName: picked.lastPathComponent) else {
            isBusy = false
            statusLine = ""
            return
        }

        server.maintenanceBusy = true
        let wasRunning = server.isRunningOrStarting
        statusLine = "Stopping Audiobookshelf…"
        server.log("Importing data from \(picked.path): stopping the server first.")
        await server.stopAndWait()

        statusLine = "Copying data…"
        let config = ABSRuntime.configDirectory
        let metadata = ABSRuntime.metadataDirectory
        let backups = ABSRuntime.backupsDirectory
        let outcome: Result<ImportResult, Error> = await Task.detached(priority: .utility) {
            Result { try Self.performImport(source: source, config: config, metadata: metadata, backups: backups) }
        }.value

        let message: String
        switch outcome {
        case .success(let result):
            var text = "Imported data from “\(picked.lastPathComponent)”."
            if let aside = result.aside { text += " Your previous data is in backups/\(aside)." }
            message = text
            server.log(message)
            if let old = result.repointedBackupPath {
                server.log("Audiobookshelf's backup folder pointed to \(old), which can't be used on this Mac; it now uses this app's metadata/backups folder.")
            }
        case .failure(let error):
            message = "Import failed: \(error.localizedDescription) Your data was left as it was."
            server.log(message)
        }
        statusLine = message

        isBusy = false
        server.maintenanceBusy = false
        if wasRunning { server.start() }
    }

    /// Returns true if the user agreed.
    private func confirmImport(_ source: ImportSource, folderName: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let hasCurrentData = FileManager.default.fileExists(
            atPath: ABSRuntime.configDirectory.appendingPathComponent("absdatabase.sqlite").path)

        var lines: [String] = []
        lines.append("Database: \(Self.format(source.configSize)) in \(source.config.path)")
        if let metadata = source.metadata {
            lines.append("Metadata: \(Self.format(source.metadataSize)) in \(metadata.path)")
        } else {
            lines.append("No metadata folder was found next to it; Audiobookshelf will start without one.")
        }
        lines.append(hasCurrentData
            ? "Your current macABS data is moved to the backups folder first (before-import-<date>), so nothing is lost."
            : "macABS has no data yet, so nothing is replaced.")
        lines.append("Audiobookshelf stops while the files are copied and restarts afterwards if it was running. If the original server is still running (for example in Docker), stop it first so its files aren't changing mid-copy.")
        lines.append("Library folder paths inside the database are absolute. If the data came from another Mac, re-point your libraries in Audiobookshelf afterwards. Data from a newer Audiobookshelf than the one in macABS may not start.")

        let alert = NSAlert()
        alert.messageText = "Import Audiobookshelf data from “\(folderName)”?"
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func alert(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - Work (off the main actor)

    private nonisolated enum ImportError: LocalizedError {
        case noDatabase
        case ownData
        case integrity(String)
        case notEnoughSpace(needed: Int64, available: Int64)
        case copy(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noDatabase:
                return "It doesn't contain Audiobookshelf data. Choose the folder that holds a config folder with absdatabase.sqlite in it (or the config folder itself)."
            case .ownData:
                return "That is macABS's own data folder. To go back to an earlier backup, use Restore from Backup… instead."
            case .integrity(let output):
                return "The database in that folder failed its integrity check (\(output))."
            case .notEnoughSpace(let needed, let available):
                return "not enough free disk space (needs about \(DatabaseMaintainer.format(needed)), \(DatabaseMaintainer.format(available)) available)."
            case .copy(let why): return why
            case .failed(let why): return why
            }
        }
    }

    /// Read-only checks of the chosen folder. Nothing is changed.
    private nonisolated static func inspectImportFolder(_ picked: URL, own: URL) throws -> ImportSource {
        let fm = FileManager.default
        let folder = picked.resolvingSymlinksInPath().standardizedFileURL
        let ownPath = own.resolvingSymlinksInPath().standardizedFileURL.path
        if folder.path == ownPath || folder.path.hasPrefix(ownPath + "/") { throw ImportError.ownData }

        let config: URL
        let metadataCandidate: URL
        if fm.fileExists(atPath: folder.appendingPathComponent("config/absdatabase.sqlite").path) {
            config = folder.appendingPathComponent("config", isDirectory: true)
            metadataCandidate = folder.appendingPathComponent("metadata", isDirectory: true)
        } else if fm.fileExists(atPath: folder.appendingPathComponent("absdatabase.sqlite").path) {
            // They picked the config folder itself; metadata would be its sibling.
            config = folder
            metadataCandidate = folder.deletingLastPathComponent().appendingPathComponent("metadata", isDirectory: true)
        } else {
            throw ImportError.noDatabase
        }

        let check = try sqlite(config.appendingPathComponent("absdatabase.sqlite"), "PRAGMA quick_check;", readOnly: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard check == "ok" else { throw ImportError.integrity(String(check.prefix(200))) }

        var isDirectory: ObjCBool = false
        let hasMetadata = fm.fileExists(atPath: metadataCandidate.path, isDirectory: &isDirectory) && isDirectory.boolValue
        return ImportSource(
            config: config,
            metadata: hasMetadata ? metadataCandidate : nil,
            configSize: directorySize(config),
            metadataSize: hasMetadata ? directorySize(metadataCandidate) : 0)
    }

    /// Returns the name of the folder in backups/ that now holds the data
    /// that was replaced, or nil if macABS had no data to move aside.
    private nonisolated static func performImport(source: ImportSource, config: URL, metadata: URL, backups: URL) throws -> ImportResult {
        let fm = FileManager.default
        let parent = config.deletingLastPathComponent()

        let needed = source.configSize + source.metadataSize + 50_000_000
        if let free = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < needed {
            throw ImportError.notEnoughSpace(needed: needed, available: free)
        }

        let stagedConfig = parent.appendingPathComponent("config.importing", isDirectory: true)
        let stagedMetadata = parent.appendingPathComponent("metadata.importing", isDirectory: true)
        func cleanStaging() {
            try? fm.removeItem(at: stagedConfig)
            try? fm.removeItem(at: stagedMetadata)
        }

        // 1. Copy. The source is only read.
        cleanStaging()
        do {
            try fm.copyItem(at: source.config, to: stagedConfig)
            if let metadataSource = source.metadata {
                try fm.copyItem(at: metadataSource, to: stagedMetadata)
            }
        } catch {
            cleanStaging()
            throw ImportError.copy("could not copy the files (\(describe(error))).")
        }

        // Audiobookshelf stores its backup folder as an absolute path in the
        // database, and refuses to start if it can't create it (for example
        // /Users/<other user>/... from another Mac). Fix the copy, never the
        // source.
        let repointed = repairBackupPath(database: stagedConfig.appendingPathComponent("absdatabase.sqlite"), metadata: metadata)

        // 2. Move the current data aside, then put the copies in place.
        let asideName = "before-import-\(stamp())"
        let aside = backups.appendingPathComponent(asideName, isDirectory: true)
        let asideConfig = aside.appendingPathComponent("config", isDirectory: true)
        let asideMetadata = aside.appendingPathComponent("metadata", isDirectory: true)
        let hadConfig = hasContent(config)
        let hadMetadata = hasContent(metadata)
        var movedConfig = false, movedMetadata = false, placedConfig = false
        do {
            if hadConfig || hadMetadata { try fm.createDirectory(at: aside, withIntermediateDirectories: true) }
            if hadConfig {
                try fm.moveItem(at: config, to: asideConfig)
                movedConfig = true
            } else {
                try? fm.removeItem(at: config)      // empty or missing; rename needs the name free
            }
            if hadMetadata {
                try fm.moveItem(at: metadata, to: asideMetadata)
                movedMetadata = true
            } else {
                try? fm.removeItem(at: metadata)
            }
            try fm.moveItem(at: stagedConfig, to: config)
            placedConfig = true
            if source.metadata != nil {
                try fm.moveItem(at: stagedMetadata, to: metadata)
            }
        } catch {
            // Undo, newest step first. Only the copy we placed is removed (the
            // metadata move is the last step, so it can't be what failed after
            // being placed).
            if placedConfig { try? fm.removeItem(at: config) }
            var restored = true
            if movedMetadata { restored = restored && ((try? fm.moveItem(at: asideMetadata, to: metadata)) != nil) }
            if movedConfig { restored = restored && ((try? fm.moveItem(at: asideConfig, to: config)) != nil) }
            cleanStaging()
            if !restored {
                throw ImportError.failed("could not put your data back; it is safe in backups/\(asideName).")
            }
            // Remove the folder only if nothing is left in it.
            if (try? fm.contentsOfDirectory(atPath: aside.path))?.isEmpty == true {
                try? fm.removeItem(at: aside)
            }
            throw ImportError.failed("could not move the data into place (\(describe(error))).")
        }
        return ImportResult(aside: (hadConfig || hadMetadata) ? asideName : nil, repointedBackupPath: repointed)
    }

    /// If the database's stored backup folder can't be created on this Mac,
    /// point it at <metadata>/backups (Audiobookshelf's own default) and
    /// return the old value. Best effort: if the setting isn't there or
    /// sqlite3 objects, nothing is changed.
    private nonisolated static func repairBackupPath(database: URL, metadata: URL) -> String? {
        let query = "SELECT json_extract(value,'$.backupPath') FROM settings WHERE key='server-settings';"
        let stored = ((try? sqlite(database, query)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stored.isEmpty, stored != "null" else { return nil }
        if canCreateDirectory(URL(fileURLWithPath: stored)) { return nil }

        let replacement = metadata.appendingPathComponent("backups", isDirectory: true).path
        let escaped = replacement.replacingOccurrences(of: "'", with: "''")
        let update = "UPDATE settings SET value = json_set(value,'$.backupPath','\(escaped)') WHERE key='server-settings';"
        guard (try? sqlite(database, update)) != nil else { return nil }
        return stored
    }

    /// True if `url` exists as a directory, or its nearest existing ancestor
    /// is a directory this user can write to (so it could be created).
    private nonisolated static func canCreateDirectory(_ url: URL) -> Bool {
        let fm = FileManager.default
        var candidate = url
        while !fm.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { return false }
            candidate = parent
        }
        var isDirectory: ObjCBool = false
        _ = fm.fileExists(atPath: candidate.path, isDirectory: &isDirectory)
        return isDirectory.boolValue && fm.isWritableFile(atPath: candidate.path)
    }

    private nonisolated static func hasContent(_ directory: URL) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return false }
        return !names.isEmpty
    }

    /// Explains the one failure people will hit: files owned by root, as in
    /// Docker volumes.
    private nonisolated static func describe(_ error: Error) -> String {
        let ns = error as NSError
        let permission = (ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError))
            || (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { $0.domain == NSPOSIXErrorDomain && ($0.code == Int(EACCES) || $0.code == Int(EPERM)) } == true
        if permission {
            return "macABS isn't allowed to read some of those files. Files owned by root, as in Docker volumes, need their ownership changed (or a copy made with sudo) first"
        }
        return error.localizedDescription
    }
}
