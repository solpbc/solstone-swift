// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneRust

public enum ImportRules {
    public enum Step: Int32, Sendable { case create, save, start, inspect }
    public enum Identity: Int32, Sendable { case missing, null, other, matching, invalid }
    public enum Proof: Int32, Sendable { case fault = -1, other, staged, started, duplicate, review }

    public static func answer(
        _ step: Step, http: Int, id: Identity, status: String, reason: String, kind: String
    ) -> Proof {
        let words = [status, reason, kind]
        guard let code = Int32(exactly: http),
              words.allSatisfy({ $0.utf8.count <= 1024 && !$0.utf8.contains(0) }) else { return .other }
        let bytes = Array(words.joined(separator: "\0").utf8)
        return bytes.withUnsafeBufferPointer {
            Proof(rawValue: sol_import_proof(step.rawValue, code, id.rawValue, $0.baseAddress, $0.count)) ?? .fault
        }
    }

    public static func open(
        http: Int, sameItem: Bool, sameUpload: Bool, total: Int64, reported: Int64,
        next: Int64, chunk: Int64, minimum: Int64
    ) -> Bool {
        guard let code = Int32(exactly: http) else { return false }
        return sol_import_open(code, sameItem ? 1 : 0, sameUpload ? 1 : 0, total, reported, next, chunk, minimum) == 1
    }

    public static func accepted(
        offset: Int64, total: Int64, sent: Int, next: Int64, reported: Int64, complete: Bool
    ) -> Bool {
        sol_import_receipt(offset, total, Int64(sent), next, reported, complete ? 1 : 0) == 1
    }

    public static func length(_ size: Int, offset: Int64, total: Int64) -> Int {
        Int(sol_import_length(Int64(size), offset, total))
    }

    public static func resumed(
        advertised: Int, current: Int, previous: Int64, next: Int64, total: Int64, attempt: Int?
    ) -> Int {
        Int(sol_import_resume(1, Int64(advertised), Int64(current), previous, next, total, Int64(attempt ?? 0)))
    }

    public static func growth(advertised: Int, current: Int, streak: Int, sent: Int, nanos: Int64) -> (Int, Int) {
        let result = sol_import_grow(1, Int64(advertised), Int64(current), Int32(clamping: streak), Int64(sent), nanos)
        return (Int(result.size), Int(result.streak))
    }
}
