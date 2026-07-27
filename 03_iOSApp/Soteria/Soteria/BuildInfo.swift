//
//  BuildInfo.swift
//  Soteria
//
//  Split out of ContentView.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

// Bump these by hand any time the app source is edited. The mode-switcher
// bubble (AppModeSwitcher) reads from here so the running build is always
// self-identifying.
enum BuildInfo {
    // Version counter reset 2026-07-18: ALPHA 6.2.1 → BETA 1.0 (user call).
    static let stage   = "BETA"
    static let version = "1.14.1"
    static let date    = "2026-07-27 02:06"
}
