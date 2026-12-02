import Foundation

/// Kinder was called Explorer (bundle id local.explorer.app). On the first launch under the new
/// name, it takes over Explorer's settings, thumbnail cache and web sign-ins. SFTP passwords need
/// nothing: their Keychain service name was kept.
enum Migration {
    static let oldID = "local.explorer.app"
    static let doneKey = "migratedFromExplorer"

    static func fromExplorer() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey), let newID = Bundle.main.bundleIdentifier, newID != oldID else { return }
        defer { defaults.set(true, forKey: doneKey) }

        // Settings: favorites, servers, tabs, column widths, sharing… Only into an empty domain.
        if let old = defaults.persistentDomain(forName: oldID), !old.isEmpty,
           (defaults.persistentDomain(forName: newID) ?? [:]).isEmpty {
            defaults.setPersistentDomain(old, forName: newID)
        }

        // Thumbnail cache, web sign-ins and cookies: move each folder unless Kinder already has one.
        let fm = FileManager.default
        let lib = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        for (dir, ext) in [("Caches", ""), ("WebKit", ""), ("HTTPStorages", ""), ("HTTPStorages", ".binarycookies")] {
            let from = lib.appendingPathComponent(dir).appendingPathComponent(oldID + ext)
            let to = lib.appendingPathComponent(dir).appendingPathComponent(newID + ext)
            if fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) {
                try? fm.moveItem(at: from, to: to)
            }
        }
    }
}
