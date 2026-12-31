// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// The diagnostics export's per-source lines: what a source needing attention knows about why.
/// Each prints nothing while its source is fine. Error text from the owner's files and folders
/// (Obsidian, folders, Safari's store) is a domain and code (`DiagnosticErrorCode`), never a name.
enum SourceDiagnosticLines {
    static func audio(_ state: ObserverState) -> [String] {
        switch state {
        case .error(let error):
            ["audio: needs attention: \(Self.observerCause(error))"]
        case .microphoneTaken:
            ["audio: microphone taken by another app"]
        case .idle, .starting, .active, .stopping:
            []
        }
    }

    static func location(_ state: LocationState) -> [String] {
        guard case .error(let error) = state else { return [] }
        switch error {
        case .unavailable(let reason):
            return ["location: needs attention: \(JournalEventStore.exportMessage(reason))"]
        case .capabilityInsufficient:
            return ["location: needs attention: permission below the chosen detail"]
        }
    }

    static func photos(syncDiagnostics: String?, lastError: String?) -> [String] {
        guard var line = syncDiagnostics else { return [] }
        if let lastError {
            line += " lastError=\"\(JournalEventStore.exportMessage(lastError))\""
        }
        return [line]
    }

    static func obsidian(
        attention: ObsidianSourceStatus.AttentionReason?,
        incompleteScanError: String?,
        persistenceError: String?
    ) -> [String] {
        guard let attention else { return [] }
        switch attention {
        case .accessLost:
            return ["obsidian: needs attention: access_lost"]
        case .privateStoreFault:
            return ["obsidian: needs attention: private_store_fault"]
        case .privateSaveFault:
            return ["obsidian: needs attention: private_save_fault \(persistenceError ?? "unknown")"]
        case .incompleteScan:
            return ["obsidian: needs attention: incomplete_scan \(incompleteScanError ?? "unknown")"]
        case .custom:
            return ["obsidian: needs attention: other"]
        }
    }

    static func folders(_ folders: [(id: String, attention: FolderAttention, lastCheckedMs: Int64?, walkError: String?)]) -> [String] {
        folders.map { folder in
            var line = "folder \(Self.folderLabel(folder.id)): needs attention: \(folder.attention.rawValue)"
            if let lastCheckedMs = folder.lastCheckedMs {
                let checked = Date(timeIntervalSince1970: TimeInterval(lastCheckedMs) / 1000)
                line += " checked=\(ISO8601DateFormatter().string(from: checked))"
            }
            if let walkError = folder.walkError {
                line += " error=\(walkError)"
            }
            return line
        }
    }

    /// A folder's id starts with its name. Only the hash it ends in is printed.
    static func folderLabel(_ id: String) -> String {
        let end = id.suffix(9)
        if end.count == 9, end.first == "-", end.dropFirst().allSatisfy({ "0123456789abcdef".contains($0) }) {
            return String(end.dropFirst())
        }
        return String(folderSHA256Hex(Data(id.utf8)).prefix(8))
    }

    static func safari(attention: String?, lastLoadError: String?) -> [String] {
        guard attention == SafariVocabulary.unreadable else { return [] }
        return ["browser: needs attention: store_unreadable \(lastLoadError ?? "unknown")"]
    }

    /// An error the app built itself carries its reason; a system error, its description from
    /// `ObserverManager.observerError(from:)`, the same text the audio page shows. That can name the
    /// app's own audio file, never one of the owner's.
    private static func observerCause(_ error: ObserverError) -> String {
        switch error {
        case .permissionDenied: "permission_denied"
        case .audioSessionConflict: "audio_session_conflict"
        case .diskFull: "disk_full"
        case .uploadFailed: "upload_failed"
        case .unavailable(let reason): "unavailable \"\(JournalEventStore.exportMessage(reason))\""
        }
    }
}
