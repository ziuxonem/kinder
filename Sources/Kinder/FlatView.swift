import CoreServices
import Foundation

// "Files in Subfolders" (⌘B): a tab lists every file below its folder in one flat list, with a
// Folder column. The listing streams in batches and stops at a limit; afterwards an FSEvents
// watcher keeps it current by re-listing only the folders that changed.

enum FlatListing {
    /// More than this and the list stops (and says so): a whole home folder would never finish.
    static let limit = 200_000

    struct Result: Sendable {
        var files: [FileItem] = []
        /// Folders seen (paths), to spot new and removed subfolders later.
        var dirs: Set<String> = []
        var truncated = false
    }

    /// Files below `dir` (inclusive), with `subfolder` set relative to `root`. Skips packages'
    /// contents (apps, Photos libraries count as one item), other drives, and hidden items unless
    /// `showHidden`. Calls `batch` with chunks as it goes (from this thread).
    static func scan(_ dir: URL, root: URL, showHidden: Bool, limit: Int = limit,
                     cancelled: () -> Bool = { Task.isCancelled }, batch: ([FileItem]) -> Void = { _ in }) -> Result {
        // The enumerator doesn't enter a symlinked folder (~/Dropbox): walk its target instead.
        let dir = dir.linkTarget, root = root.linkTarget
        var out = Result()
        out.dirs.insert(dir.path)
        let keys = FileItem.keys + [.volumeIdentifierKey]
        let rootVolume = try? root.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !showHidden { options.insert(.skipsHiddenFiles) }
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys, options: options) else { return out }
        var pending: [FileItem] = []
        var last = Date()
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        // Each step in its own autorelease pool: the enumerator's temporary objects would
        // otherwise pile up until the whole walk ends (hundreds of MB for ~/Library).
        walk: while !cancelled() {
            let stop: Bool = autoreleasepool {
                guard let url = e.nextObject() as? URL else { return true }
                guard var item = FileItem(url: url) else { return false }
                if item.isDir {
                    if let rootVolume, let v = (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject,
                       !v.isEqual(rootVolume) {
                        e.skipDescendants(); return false
                    }
                    out.dirs.insert(url.path)
                    return false
                }
                let parent = url.deletingLastPathComponent().path
                item.subfolder = parent.hasPrefix(rootPath) ? String(parent.dropFirst(rootPath.count)) : ""
                pending.append(item)
                out.files.append(item)
                if out.files.count >= limit { out.truncated = true; return true }
                if pending.count >= 2000 || Date().timeIntervalSince(last) > 0.4 {
                    batch(pending); pending = []; last = Date()
                }
                return false
            }
            if stop { break walk }
        }
        if !pending.isEmpty { batch(pending) }
        return out
    }

    /// What changed under the watched folders, worked out off the main thread: for each changed
    /// folder, its files are listed again, new subfolders are scanned whole, and vanished
    /// subfolders are dropped.
    struct Update: Sendable {
        var removeParents: Set<String> = []   // drop files directly in these folders
        var removeTrees: Set<String> = []     // drop everything below these folders
        var add: [FileItem] = []
        var dirsAdded: Set<String> = []
    }

    static func update(changed: [String], knownDirs: Set<String>, root: URL, showHidden: Bool) -> Update {
        let root = root.linkTarget
        var u = Update()
        let fm = FileManager.default
        for d in Set(changed) { autoreleasepool {
            let dirURL = URL(fileURLWithPath: d)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: d, isDirectory: &isDir), isDir.boolValue else {
                u.removeTrees.insert(d); return
            }
            u.removeParents.insert(d)
            let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
            let sub = d.hasPrefix(rootPath) ? String(d.dropFirst(rootPath.count)) : ""
            var options: FileManager.DirectoryEnumerationOptions = []
            if !showHidden { options.insert(.skipsHiddenFiles) }
            let now = (try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: FileItem.keys, options: options)) ?? []
            var subdirsNow = Set<String>()
            for url in now {
                guard var item = FileItem(url: url) else { continue }
                if item.isDir {
                    subdirsNow.insert(url.path)
                    if !knownDirs.contains(url.path) {
                        // A new folder (or one moved in): take everything in it.
                        let r = scan(url, root: root, showHidden: showHidden, cancelled: { false })
                        u.add += r.files
                        u.dirsAdded.formUnion(r.dirs)
                    }
                } else {
                    item.subfolder = sub
                    u.add.append(item)
                }
            }
            // Subfolders that were here and aren't any more.
            for k in knownDirs where URL(fileURLWithPath: k).deletingLastPathComponent().path == d && !subdirsNow.contains(k) {
                u.removeTrees.insert(k)
            }
        } }
        return u
    }
}

/// Watches a folder tree with FSEvents and reports the folders that changed (real paths, e.g.
/// /private/tmp rather than /tmp) on the main thread. `rescan` means "too much changed, list again".
final class TreeWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: @MainActor ([String], _ rescan: Bool) -> Void

    @MainActor init?(_ root: URL, onChange: @escaping @MainActor ([String], Bool) -> Void) {
        self.onChange = onChange
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let me = Unmanaged<TreeWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            var rescan = false
            var dirs: [String] = []
            for i in 0..<min(count, list.count) {
                if flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged) != 0 { rescan = true }
                var p = list[i]
                if p.count > 1, p.hasSuffix("/") { p.removeLast() }
                dirs.append(p)
            }
            MainActor.assumeIsolated { me.onChange(dirs, rescan) }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        let real = root.resolvingSymlinksInPath().path
        guard let s = FSEventStreamCreate(nil, callback, &context, [real] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags) else { return nil }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    deinit {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
    }
}
