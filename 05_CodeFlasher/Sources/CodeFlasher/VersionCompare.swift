import Foundation

enum VersionCompare {
    static func relation(_ facts: CompareFacts) -> VersionRelation {
        guard let folder = facts.folderSHA, !folder.isEmpty else { return .unknown }
        guard let band = facts.bandSHA, !band.isEmpty else { return .bandHasNoStamp }
        if band == folder {
            if facts.folderDirty { return .uncommittedChanges }
            if facts.bandDirty { return .bandDirty }
            return .same
        }
        if facts.bandIsAncestor == true {
            return .newer(commitsAhead: facts.commitsAhead)
        }
        if facts.folderIsAncestor == true {
            return .older(commitsBehind: facts.commitsBehind)
        }
        if facts.bandIsAncestor == nil && facts.folderIsAncestor == nil {
            return .unknown
        }
        return .diverged
    }

    static func sentence(_ relation: VersionRelation) -> String {
        switch relation {
        case .same:
            return "This folder is the same commit as the band."
        case .newer(let count):
            if let count, count > 0 {
                return "This folder is newer than the band, \(count) commit\(count == 1 ? "" : "s") ahead."
            }
            return "This folder is newer than the band."
        case .older(let count):
            if let count, count > 0 {
                return "This folder is older than the band, \(count) commit\(count == 1 ? "" : "s") behind."
            }
            return "This folder is older than the band."
        case .uncommittedChanges:
            return "Same commit, but this folder has uncommitted firmware changes. A build from it would not match the band."
        case .bandDirty:
            return "Same commit, but the band was flashed from a dirty tree. This folder is the clean commit, so the two are not identical."
        case .diverged:
            return "These commits diverged. Neither is simply newer. The dates are below."
        case .bandHasNoStamp:
            return "The band did not report a build stamp. It is from before that stamp, so this folder is newer."
        case .unknown:
            return "Cannot tell which is newer. The band's commit is not in this folder's history, or git could not be read."
        }
    }

    static func isNewer(_ relation: VersionRelation) -> Bool {
        if case .newer = relation { return true }
        if case .bandHasNoStamp = relation { return true }
        return false
    }
}

enum FeedbackMatch {
    static func check(status: BandStatus, env: String) -> Check? {
        guard let expected = SystemCheck.expectedFeedback(env: env) else { return nil }
        guard let actual = status.feedback else {
            return Check(id: "feedback-match", title: "Firmware kind", detail: "The band did not report a feedback mode, so it cannot be matched to \(env).", severity: .note)
        }
        if actual == expected {
            return Check(id: "feedback-match", title: "Firmware kind", detail: "Feedback mode \(actual) matches \(env).", severity: .ok)
        }
        return Check(id: "feedback-match", title: "Firmware kind", detail: "The band reports \(actual), but \(env) builds \(expected).", severity: .problem)
    }
}
