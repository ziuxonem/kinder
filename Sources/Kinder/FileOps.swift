import Foundation

/// Blocking file operations; call them off the main thread.
enum FileOps {
    static var fm: FileManager { .default }

    /// "name 2.ext", "name 3.ext", … — the first one that doesn't exist in `dir`.
    static func uniqueURL(for name: String, in dir: URL) -> URL {
        var url = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: url.path) else { return url }
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? name : ns.deletingPathExtension
        var n = 2
        repeat {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        } while fm.fileExists(atPath: url.path)
        return url
    }

    static func exists(_ url: URL) -> Bool {
        // fileExists follows symlinks; a dangling link still occupies the name.
        (try? url.checkResourceIsReachable()) == true || (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    @discardableResult
    static func trash(_ url: URL) throws -> URL {
        // Test hook: act like a slow sync app (Dropbox) that makes the Trash wait.
        if let s = ProcessInfo.processInfo.environment["KINDER_SLOW_TRASH"], let secs = Double(s) { Thread.sleep(forTimeInterval: secs) }
        var result: NSURL?
        do {
            try fm.trashItem(at: url, resultingItemURL: &result)
            return (result as URL?) ?? url
        } catch let error as NSError where error.code == NSFileWriteNoPermissionError && isCloudStorage(url) {
            // Dropbox, OneDrive, Google Drive…: macOS can refuse the move to the Trash (files in a
            // shared Dropbox folder, even with full rights; Finder's own way is refused too), while
            // moving the item into the Trash folder directly works. A brief sync lock can also
            // refuse it, so try once more after a moment.
            let trash = fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
            for attempt in 0..<2 {
                let dest = uniqueURL(for: url.lastPathComponent, in: trash)
                if (try? fm.moveItem(at: url, to: dest)) != nil { return dest }
                if attempt == 0 && !Thread.isMainThread { Thread.sleep(forTimeInterval: 1.5) }
            }
            throw error
        } catch let error as NSError where error.code == NSFileWriteNoPermissionError {
            // Desktop and Documents synced by iCloud Drive: macOS refuses trashItem for Kinder
            // (Full Disk Access doesn't help), but the file may be moved into iCloud Drive's own
            // Trash folder, which is where Finder puts it too.
            guard let iCloudTrash = iCloudTrash(for: url) else { throw error }
            let dst = uniqueURL(for: url.lastPathComponent, in: iCloudTrash)
            try fm.moveItem(at: url, to: dst)
            return dst
        }
    }

    /// Failed file operations, with macOS's full error and the item's flags and permissions, in
    /// ~/Library/Logs/Kinder/errors.log (kept short), to see why something was refused.
    static func logFailure(_ what: String, _ url: URL, _ error: Error) {
        let e = error as NSError
        var parts = ["\(Date())", what, url.path, "\(e.domain) \(e.code)", e.localizedDescription]
        if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError { parts.append("underlying: \(u.domain) \(u.code) \(u.localizedDescription)") }
        var st = stat()
        if lstat(url.path, &st) == 0 {
            parts.append(String(format: "mode %o owner %d flags 0x%x", st.st_mode, st.st_uid, st.st_flags))
        }
        var pst = stat()
        if lstat(url.deletingLastPathComponent().path, &pst) == 0 {
            parts.append(String(format: "folder mode %o owner %d flags 0x%x writable %@", pst.st_mode, pst.st_uid, pst.st_flags,
                                fm.isWritableFile(atPath: url.deletingLastPathComponent().path) ? "yes" : "no"))
        }
        let log = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Kinder/errors.log")
        try? fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        var text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        text += parts.joined(separator: " | ") + "\n"
        if text.count > 200_000 { text = String(text.suffix(100_000)) }
        try? text.write(to: log, atomically: true, encoding: .utf8)
    }

    /// In a cloud storage folder (~/Library/CloudStorage/…, also reached through a link like ~/Dropbox).
    static func isCloudStorage(_ url: URL) -> Bool {
        let home = fm.homeDirectoryForCurrentUser.path
        return url.resolvingSymlinksInPath().path.hasPrefix(home + "/Library/CloudStorage/")
    }

    /// iCloud Drive's Trash folder, for an item in iCloud Drive or in Desktop/Documents when
    /// iCloud Drive syncs them (nil otherwise).
    static func iCloudTrash(for url: URL) -> URL? {
        let home = fm.homeDirectoryForCurrentUser.path
        let mobile = home + "/Library/Mobile Documents"
        let path = url.resolvingSymlinksInPath().path
        let synced = [mobile, home + "/Documents", home + "/Desktop"].contains { path.hasPrefix($0 + "/") }
        let trash = URL(fileURLWithPath: mobile + "/.Trash", isDirectory: true)
        var isDir: ObjCBool = false
        guard synced, fm.fileExists(atPath: trash.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return trash
    }

    // MARK: Sync

    struct Entry {
        let isDir: Bool
        let size: Int64
        let modified: Date
        /// How exact `modified` is: sftp listings show minutes (recent files) or only the day.
        var precision: TimeInterval = 2
    }

    static func entries(_ dir: URL, includeHidden: Bool) -> [String: Entry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: []) else { return [:] }
        var out: [String: Entry] = [:]
        for u in urls {
            let name = u.lastPathComponent
            if name == ".DS_Store" || (!includeHidden && name.hasPrefix(".")) { continue }
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
            // Packages (.app, .photoslibrary…) are recursed like folders so only changed parts are copied.
            let isDir = (v.isDirectory ?? false) && !(v.isSymbolicLink ?? false)
            out[name] = Entry(isDir: isDir, size: Int64(v.fileSize ?? 0), modified: v.contentModificationDate ?? .distantPast)
        }
        return out
    }
}

enum SyncDirection: String, CaseIterable, Identifiable {
    case leftToRight, rightToLeft, both
    var id: String { rawValue }
    var title: String {
        switch self {
        case .leftToRight: "Left → Right"
        case .rightToLeft: "Right → Left"
        case .both: "Both Ways"
        }
    }
}

struct SyncItem: Identifiable, Hashable {
    enum Op: Hashable { case copy, update, delete, conflict }

    let rel: String           // path relative to both roots
    let op: Op
    let source: Side?         // nil for delete / conflict
    let target: Side
    let isDir: Bool
    let size: Int64
    /// Update that overwrites a newer file on the target side.
    let overwritesNewer: Bool
    /// For an update: the item being replaced is a folder.
    var targetIsDir = false

    var id: String { "\(target.rawValue):\(rel)" }

    var label: String {
        switch op {
        case .copy: "Copy " + (source?.arrow ?? "")
        case .update: "Update " + (source?.arrow ?? "")
        case .delete: "Delete in \(target == .left ? "left" : "right")"
        case .conflict: "Conflict"
        }
    }

    /// Walks both trees and lists what has to happen to make them match.
    static func plan(left: URL, right: URL, direction: SyncDirection, deleteExtras: Bool,
                     includeHidden: Bool, isCancelled: () -> Bool) throws -> [SyncItem] {
        var out: [SyncItem] = []
        func root(_ s: Side) -> URL { s == .left ? left : right }

        func walk(_ rel: String) throws {
            if isCancelled() { return }
            let l = try entries(rel.isEmpty ? left : left.appendingPathComponent(rel), includeHidden: includeHidden)
            let r = try entries(rel.isEmpty ? right : right.appendingPathComponent(rel), includeHidden: includeHidden)
            let names = Set(l.keys).union(r.keys).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            for name in names {
                let path = rel.isEmpty ? name : rel + "/" + name
                switch (l[name], r[name]) {
                case let (a?, nil):
                    try oneSided(path, entry: a, present: .left)
                case let (nil, b?):
                    try oneSided(path, entry: b, present: .right)
                case let (a?, b?):
                    if a.isDir && b.isDir {
                        try walk(path)
                    } else if a.isDir != b.isDir {
                        let sizeL = a.isDir ? try treeSize(left.appendingPathComponent(path)) : a.size
                        let sizeR = b.isDir ? try treeSize(right.appendingPathComponent(path)) : b.size
                        switch direction {
                        case .leftToRight: out.append(.init(rel: path, op: .update, source: .left, target: .right, isDir: a.isDir, size: sizeL, overwritesNewer: false, targetIsDir: b.isDir))
                        case .rightToLeft: out.append(.init(rel: path, op: .update, source: .right, target: .left, isDir: b.isDir, size: sizeR, overwritesNewer: false, targetIsDir: a.isDir))
                        case .both: out.append(.init(rel: path, op: .conflict, source: nil, target: .right, isDir: false, size: 0, overwritesNewer: false))
                        }
                    } else {
                        let dt = a.modified.timeIntervalSince(b.modified)
                        let sameTime = abs(dt) <= max(a.precision, b.precision)
                        if sameTime && a.size == b.size { continue }
                        switch direction {
                        case .leftToRight:
                            out.append(.init(rel: path, op: .update, source: .left, target: .right, isDir: false, size: a.size, overwritesNewer: !sameTime && dt < 0))
                        case .rightToLeft:
                            out.append(.init(rel: path, op: .update, source: .right, target: .left, isDir: false, size: b.size, overwritesNewer: !sameTime && dt > 0))
                        case .both:
                            if sameTime {
                                out.append(.init(rel: path, op: .conflict, source: nil, target: .right, isDir: false, size: 0, overwritesNewer: false))
                            } else {
                                let src: Side = dt > 0 ? .left : .right
                                out.append(.init(rel: path, op: .update, source: src, target: src.other, isDir: false, size: dt > 0 ? a.size : b.size, overwritesNewer: false))
                            }
                        }
                    }
                case (nil, nil):
                    break
                }
            }
        }

        func oneSided(_ path: String, entry: FileOps.Entry, present: Side) throws {
            let size = entry.isDir ? try treeSize(root(present).appendingPathComponent(path)) : entry.size
            let copies = direction == .both || (direction == .leftToRight) == (present == .left)
            if copies {
                out.append(.init(rel: path, op: .copy, source: present, target: present.other, isDir: entry.isDir, size: size, overwritesNewer: false))
            } else if deleteExtras {
                out.append(.init(rel: path, op: .delete, source: nil, target: present, isDir: entry.isDir, size: size, overwritesNewer: false))
            }
        }

        try walk("")
        return out
    }

    /// A folder's entries, local or over sftp (remote symlinks are skipped: sftp would follow them).
    static func entries(_ dir: URL, includeHidden: Bool) throws -> [String: FileOps.Entry] {
        guard dir.isRemote else { return FileOps.entries(dir, includeHidden: includeHidden) }
        var out: [String: FileOps.Entry] = [:]
        let halfYearAgo = Date().addingTimeInterval(-180 * 86400)
        for item in try SFTP.list(dir) where !item.isSymlink {
            if item.name == ".DS_Store" || (!includeHidden && item.name.hasPrefix(".")) { continue }
            // "ls -l" shows hh:mm for recent files and only the date for older ones.
            out[item.name] = FileOps.Entry(isDir: item.isDir, size: max(0, item.size), modified: item.modified,
                                           precision: item.modified < halfYearAgo ? 86400 : 60)
        }
        return out
    }

    static func treeSize(_ url: URL) throws -> Int64 {
        if url.isRemote {
            return try SFTP.list(url).filter { !$0.isSymlink }.reduce(Int64(0)) {
                $0 + ($1.isDir ? try treeSize($1.url) : max(0, $1.size))
            }
        }
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        while let size: Int64 = autoreleasepool(invoking: {
            (e.nextObject() as? URL).map { Int64((try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        }) {
            total += size
        }
        return total
    }

    /// Performs one step. Local deletes and replaced files go to the Trash; on a server they're
    /// deleted (sftp has no Trash).
    func run(left: URL, right: URL) throws {
        let fm = FileManager.default
        func root(_ s: Side) -> URL { s == .left ? left : right }
        let dst = root(target).appendingPathComponent(rel)
        switch op {
        case .conflict:
            return
        case .delete:
            if dst.isRemote { try SFTP.remove(dst, isDir: isDir) } else { try FileOps.trash(dst) }
        case .copy, .update:
            guard let source else { return }
            let src = root(source).appendingPathComponent(rel)
            if src.isRemote || dst.isRemote {
                try runRemote(src, to: dst)
                return
            }
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileOps.exists(dst) {
                if !isDir && !FileOps.isDirectory(dst) {
                    // Copy beside it, then swap in place (keeps the target intact if the copy fails).
                    let tmp = dst.deletingLastPathComponent().appendingPathComponent(".\(dst.lastPathComponent).sync-\(UUID().uuidString.prefix(6))")
                    try fm.copyItem(at: src, to: tmp)
                    do { _ = try fm.replaceItemAt(dst, withItemAt: tmp) } catch {
                        try? fm.removeItem(at: tmp); throw error
                    }
                    return
                }
                try FileOps.trash(dst)
            }
            try fm.copyItem(at: src, to: dst)
        }
    }

    /// Copy/update where one or both sides are on a server. A file over a file is overwritten in
    /// place; anything else replaced (a folder, or a file ↔ folder swap) is removed first.
    private func runRemote(_ src: URL, to dst: URL) throws {
        let fm = FileManager.default
        let replacing = op == .update && (isDir || targetIsDir)
        if replacing {
            if dst.isRemote { try SFTP.remove(dst, isDir: targetIsDir) } else { try FileOps.trash(dst) }
        }
        switch (src.isRemote, dst.isRemote) {
        case (false, true):
            try SFTP.upload(src, to: dst)
        case (true, false):
            if op == .update && !replacing {
                // Download beside the old file, then swap it in.
                let tmp = dst.deletingLastPathComponent().appendingPathComponent(".\(dst.lastPathComponent).sync-\(UUID().uuidString.prefix(6))")
                try SFTP.download(src, to: tmp)
                do { _ = try fm.replaceItemAt(dst, withItemAt: tmp) } catch { try? fm.removeItem(at: tmp); throw error }
            } else {
                try SFTP.download(src, to: dst)
            }
        default:
            // Server to server: through a temporary local copy.
            let tmpDir = fm.temporaryDirectory.appendingPathComponent("Kinder-sync-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmpDir) }
            let tmp = tmpDir.appendingPathComponent(src.lastPathComponent)
            try SFTP.download(src, to: tmp)
            try SFTP.upload(tmp, to: dst)
        }
    }
}

/// Copies a file or folder with copyfile(3), reporting bytes copied so far.
/// On APFS a same-volume copy is a clone: instant, with no progress in between.
enum ProgressCopy {
    private final class Context {
        let onProgress: (Int64) -> Bool
        var finished: Int64 = 0  // bytes of files already done
        var current: Int64 = 0   // bytes of the file in progress
        var cancelled = false
        init(_ onProgress: @escaping (Int64) -> Bool) { self.onProgress = onProgress }
    }

    /// `onProgress` gets the bytes copied so far and returns false to cancel.
    static func copy(_ src: URL, to dst: URL, clone: Bool = true, onProgress: @escaping (Int64) -> Bool) throws {
        // copyfile would copy *into* an existing folder; callers pick a free name first.
        if FileOps.exists(dst) { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EEXIST)) }
        let ctx = Context(onProgress)
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, _, _, info in
            guard let info else { return COPYFILE_CONTINUE }
            let c = Unmanaged<Context>.fromOpaque(info).takeUnretainedValue()
            if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                c.current = Int64(copied)
                if c.onProgress(c.finished + c.current) { return COPYFILE_CONTINUE }
                c.cancelled = true
                return COPYFILE_QUIT
            }
            if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_FINISH {
                c.finished += c.current
                c.current = 0
            }
            return COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(ctx).toOpaque())
        var flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW_SRC | COPYFILE_EXCL)
        if clone { flags |= copyfile_flags_t(COPYFILE_CLONE) }
        let result = copyfile(src.path, dst.path, state, flags)
        let code = errno
        // A quit in recursive mode can still return success, so check our own flag too.
        if result != 0 || ctx.cancelled {
            try? FileManager.default.removeItem(at: dst) // don't leave a partial copy behind
            if ctx.cancelled || code == ECANCELED { throw CancellationError() }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    /// Bytes to copy (file lengths), for the progress total.
    static func totalBytes(_ urls: [URL], isCancelled: @escaping () -> Bool) -> Int64 {
        let walker = DiskUsageWalker(root: urls.first ?? URL(fileURLWithPath: "/"), isCancelled: isCancelled, crossVolumes: true)
        return urls.reduce(Int64(0)) { $0 + walker.size(of: $1).apparent }
    }
}
