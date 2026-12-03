//
//  SessionStore.swift
//  Soteria
//
//  Tiny JSON-file persistence for the running search session. The scanner and
//  the survey engine each snapshot their own state here so that killing and
//  relaunching the app resumes the session where it stopped — found bands,
//  identities, survey evidence and all. The ONLY things that wipe a stored
//  session are the toolbar Refresh (the app's "start over" gesture) and each
//  owner's own clear path; app restarts never do.
//
//  Files live in Application Support (not Documents — they're app state, not
//  user documents) and are written atomically: a kill mid-write leaves the
//  previous snapshot intact rather than a torn file.
//

import Foundation

enum SessionStore {
    /// Outcome of a load, so callers can tell apart "nothing saved", "saved
    /// but unreadable right now" (data protection before first unlock,
    /// transient I/O — retry later, never overwrite) and "readable but not
    /// decodable" (corruption, an incompatible shape — treat as no session;
    /// retrying that one for ever would mean never saving again).
    enum LoadResult<T> {
        case missing
        case unreadable
        case undecodable
        case value(T)
    }

    // Created once: every save/load used to re-run createDirectory.
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Session", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        return dir
    }()

    static func url(_ name: String) -> URL {
        directory.appendingPathComponent(name)
    }

    static func save<T: Encodable>(_ value: T, to name: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url(name), options: .atomic)
    }

    static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        if case .value(let value) = loadResult(type, from: name) { return value }
        return nil
    }

    static func loadResult<T: Decodable>(_ type: T.Type, from name: String) -> LoadResult<T> {
        let fileURL = url(name)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .missing }
        guard let data = try? Data(contentsOf: fileURL) else { return .unreadable }
        guard let value = try? JSONDecoder().decode(type, from: data) else { return .undecodable }
        return .value(value)
    }

    /// Move an undecodable file out of the way (kept as `<name>.undecodable`
    /// for diagnosis, replacing an older one) so the session can start fresh
    /// and the next save is not blocked by it.
    static func setAside(_ name: String) {
        let from = url(name)
        let to = url(name + ".undecodable")
        try? FileManager.default.removeItem(at: to)
        try? FileManager.default.moveItem(at: from, to: to)
    }

    static func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url(name).path)
    }

    static func remove(_ name: String) {
        try? FileManager.default.removeItem(at: url(name))
    }
}
