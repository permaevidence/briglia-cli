import ArgumentParser
import Foundation

/// Folders of its own for a selftest that uses the default stores.
enum SelftestFolders {
    /// `StoragePaths` keeps the folders of its first read for the whole
    /// process. Call this before anything reads a setting; if something
    /// already did, it stops the test before it can change the Briglia
    /// installed on this computer.
    static func use(_ root: URL) throws {
        for (key, directory) in [("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"), ("XDG_CACHE_HOME", "cache")] {
            setenv(key, root.appendingPathComponent(directory).path, 1)
        }
        for used in [StoragePaths.configRoot, StoragePaths.dataRoot] where !used.path.hasPrefix(root.path + "/") {
            throw ValidationError("This selftest needs folders of its own, but Briglia uses \(used.path). Nothing was changed.")
        }
    }
}
