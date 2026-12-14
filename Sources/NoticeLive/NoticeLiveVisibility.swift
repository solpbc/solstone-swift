// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated struct NoticeVisibility: Equatable, Sendable {
    var sceneActive: Bool
    var covered: Bool
    var noticeID: String?

    func isRelevant(to id: String) -> Bool {
        self.sceneActive && !self.covered && self.noticeID == id
    }
}

enum NoticeSceneVisibility {
    /// `covered` is `DashboardAdmission.covered`. The id is the published notice id.
    /// The path the journal sheet was opened with is not that id.
    @MainActor
    static func make(sceneActive: Bool, admission: DashboardAdmission, publishedNoticeID: String?) -> NoticeVisibility {
        NoticeVisibility(sceneActive: sceneActive, covered: admission.covered, noticeID: publishedNoticeID)
    }

    /// No published notice id is available until that host exists. A null id is not inline.
    @MainActor
    static func production(sceneActive: Bool) -> NoticeVisibility {
        self.make(sceneActive: sceneActive, admission: DashboardAdmission(), publishedNoticeID: nil)
    }
}

/// One read of the page-local visible-detail getter. A URL is not an input.
nonisolated enum NoticeVisibleRead {
    static let script = "(function(){try{var fn=window.__solstoneVisibleNoticeId;if(typeof fn!==\"function\")return null;var id=fn();return typeof id===\"string\"?id:null;}catch(e){return null;}})()"

    /// A 32-hex id is the only sample that can suppress. Null, a missing function,
    /// a failed load, and any other value are not evidence.
    static func noticeID(_ value: Any?) -> String? {
        guard let text = value as? String, NoticeLiveID.isNotice(text) else { return nil }
        return text
    }
}
