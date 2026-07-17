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
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Session", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        return dir
    }

    static func url(_ name: String) -> URL {
        directory.appendingPathComponent(name)
    }

    static func save<T: Encodable>(_ value: T, to name: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url(name), options: .atomic)
    }

    static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = try? Data(contentsOf: url(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url(name).path)
    }

    static func remove(_ name: String) {
        try? FileManager.default.removeItem(at: url(name))
    }
}
