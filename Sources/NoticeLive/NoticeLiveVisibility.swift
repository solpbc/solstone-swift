// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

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
