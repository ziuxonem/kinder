import Foundation

/// Bytes used by a file or folder tree: on disk (allocated blocks, like `du`) and apparent (file lengths).
struct DUSize: Sendable, Equatable {
    var disk: Int64 = 0
    var apparent: Int64 = 0

    func value(apparent useApparent: Bool) -> Int64 { useApparent ? apparent : disk }

    static func + (a: DUSize, b: DUSize) -> DUSize { DUSize(disk: a.disk + b.disk, apparent: a.apparent + b.apparent) }
    static func += (a: inout DUSize, b: DUSize) { a = a + b }
}

/// Folder sizes from earlier scans, keyed by path, so entering a subfolder or going back up is instant.
/// An entry is dropped when that folder (or anything below it that we touched) changes.
final class DUCache: @unchecked Sendable {
    static let shared = DUCache()
    private var map: [String: DUSize] = [:]
    private let lock = NSLock()

    func get(_ path: String) -> DUSize? { let k = Self.key(path); return lock.withLock { map[k] } }
    func set(_ path: String, _ size: DUSize) { let k = Self.key(path); lock.withLock { map[k] = size } }

    /// One spelling per folder: /private/tmp, /private/var and /private/etc are also reachable as
    /// /tmp, /var and /etc, and listings and file system events don't agree on which they report.
    static func key(_ path: String) -> String {
        for prefix in ["/private/tmp", "/private/var", "/private/etc"]
        where path == prefix || path.hasPrefix(prefix + "/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    /// The folder and all its ancestors (their totals include it).
    func invalidateUp(_ path: String) {
        lock.withLock {
            var p = Self.key(path)
            while true {
                map[p] = nil
                if p == "/" || p.isEmpty { break }
                p = (p as NSString).deletingLastPathComponent
            }
        }
    }

    /// The folder, everything below it, and its ancestors (⌘R).
    func invalidateTree(_ path: String) {
        let path = Self.key(path)
        lock.withLock {
            let prefix = path.hasSuffix("/") ? path : path + "/"
            map = map.filter { !$0.key.hasPrefix(prefix) }
        }
        invalidateUp(path)
    }
}

/// Recursive `du -x`-style walk of local folders. Not thread-safe; use one per scan.
final class DiskUsageWalker {
    private static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey, .linkCountKey, .fileResourceIdentifierKey, .volumeIdentifierKey,
    ]
    private static let keySet = Set(keys)
    /// Test hook (KINDER_SLOW_DU=seconds per folder): measuring takes a while, like on a slow disk.
    private static let slow = ProcessInfo.processInfo.environment["KINDER_SLOW_DU"].flatMap(Double.init) ?? 0

    private let rootVolume: NSObject?
    private let isCancelled: () -> Bool
    /// Hard-linked files are counted once per scan, like du.
    private var seen = Set<NSObject>()

    init(root: URL, isCancelled: @escaping () -> Bool, crossVolumes: Bool = false) {
        rootVolume = crossVolumes ? nil : (try? root.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        self.isCancelled = isCancelled
    }

    func size(of url: URL) -> DUSize {
        guard let v = try? url.resourceValues(forKeys: Self.keySet) else { return DUSize() }
        return size(url, v)
    }

    private func size(_ url: URL, _ v: URLResourceValues) -> DUSize {
        let isDir = v.isDirectory == true && v.isSymbolicLink != true
        guard isDir else { return fileSize(v) }
        // Don't cross into other volumes (mounted disks, network shares), like `du -x`.
        if let rootVolume, let vol = v.volumeIdentifier as? NSObject, !vol.isEqual(rootVolume) { return DUSize() }
        let path = url.path
        if let cached = DUCache.shared.get(path) { return cached }
        // One autorelease pool per folder: the listing's temporary objects are freed as the walk
        // goes, instead of all at the end (a walk of ~/Library peaked at 350 MB without it).
        if Self.slow > 0 { Thread.sleep(forTimeInterval: Self.slow) } // test hook: a slow disk
        return autoreleasepool {
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: Self.keys, options: []) else { return DUSize() }
            var total = DUSize()
            for child in children {
                if isCancelled() { return total } // partial: not cached
                guard let cv = try? child.resourceValues(forKeys: Self.keySet) else { continue }
                total += size(child, cv)
            }
            if !isCancelled() { DUCache.shared.set(path, total) }
            return total
        }
    }

    private func fileSize(_ v: URLResourceValues) -> DUSize {
        if (v.linkCount ?? 1) > 1, let id = v.fileResourceIdentifier as? NSObject {
            if !seen.insert(id).inserted { return DUSize() }
        }
        let apparent = Int64(v.fileSize ?? 0)
        let disk = Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
        return DUSize(disk: disk, apparent: apparent)
    }
}

/// Watches every folder Disk Usage has measured (recursively, via FSEvents) and drops cached sizes
/// for whatever changes below it — by Kinder or any other app. One stream for all of them;
/// macOS batches the events, so the cost is negligible.
final class DUWatcher {
    @MainActor static let shared = DUWatcher()

    /// Called on the main thread with the folders that changed (normalized paths).
    @MainActor var onChange: ([String]) -> Void = { _ in }

    private var roots: [String] = []
    private var stream: FSEventStreamRef?

    /// Adds a folder (and so everything below it) to the watch.
    @MainActor func watch(_ path: String) {
        func covers(_ root: String, _ p: String) -> Bool { p == root || p.hasPrefix(root == "/" ? "/" : root + "/") }
        if roots.contains(where: { covers($0, path) }) { return }
        roots.removeAll { covers(path, $0) }
        roots.append(path)
        restart()
    }

    @MainActor private func restart() {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
        }
        guard !roots.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let me = Unmanaged<DUWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            var changed: [String] = []
            for i in 0..<min(count, list.count) {
                // Same form as the cache keys (e.g. /private/tmp → /tmp).
                let p = URL(fileURLWithPath: list[i]).standardizedFileURL.path
                // The kernel dropped details for this folder: everything below may have changed.
                if flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                    DUCache.shared.invalidateTree(p)
                } else {
                    DUCache.shared.invalidateUp(p)
                }
                changed.append(p)
            }
            MainActor.assumeIsolated { me.onChange(changed) }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let s = FSEventStreamCreate(nil, callback, &context, roots as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }
}
