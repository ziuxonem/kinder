import Accelerate
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// Find Duplicates: exact copies of any file (same bytes) and similar photos (resized, re-saved,
// converted, cropped or lightly edited). The scan runs off the main thread; fingerprints are
// cached in the thumbnail database so a second scan is quick.

/// One file found by the scan.
struct DupFile: Identifiable, Hashable, Sendable {
    let url: URL
    let size: Int64
    let modified: Date
    let created: Date
    /// Which scanned folder it's under (0, or 1 for the other pane when comparing two panes).
    let root: Int
    var width = 0
    var height = 0

    var id: URL { url }
    var pixels: Int { width * height }
}

/// Files the scan grouped together. `files[0]` is the suggested keeper.
struct DupGroup: Identifiable, Sendable {
    enum Kind: Sendable { case exact, similar }
    let id: String
    let kind: Kind
    let files: [DupFile]
    /// Why the keeper was picked, and what each other file is ("Smaller copy", "Cropped or edited").
    let notes: [URL: String]
    /// Bytes freed by removing every file but the keeper.
    var reclaimable: Int64 { files.dropFirst().reduce(0) { $0 + $1.size } }
}

/// A photo's fingerprint: pixel size, a 64-bit difference hash (same picture at another size or
/// quality), and Vision's feature print (also matches crops and edits), normalised to length 1.
struct PhotoPrint: Sendable {
    var file: DupFile
    let dhash: UInt64
    let vector: [Float]
}

/// Two photos the pixel check confirmed (or, for look-alikes, that only Vision finds close).
struct PhotoMatch: Sendable {
    enum Kind: Sendable { case same, crop(area: Double), lookalike }
    /// Indices into `DupScanResult.photos`; for a crop, `large` shows more and `small` is the crop.
    let large: Int
    let small: Int
    let kind: Kind
}

/// How far photo matching goes: the same picture only, also crops, also look-alikes.
enum MatchLevel: Int, CaseIterable, Sendable {
    case same, crops, lookalikes
    var title: String { ["Same Picture", "With Crops", "With Look-alikes"][rawValue] }
}

struct DupScanResult: Sendable {
    let roots: [URL]
    /// Groups of files with identical content.
    let exact: [[DupFile]]
    let photos: [PhotoPrint]
    let matches: [PhotoMatch]
    let fileCount: Int
}

struct DupProgress: Sendable {
    enum Phase: Sendable { case listing, comparing, photos, checking }
    let phase: Phase
    let done: Int
    let total: Int
}

enum DupScanner {
    static let photoTypes: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "webp", "gif", "bmp",
                                          "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "avif", "jxl"]

    static func isPhoto(_ url: URL) -> Bool { photoTypes.contains(url.pathExtension.lowercased()) }

    static func scan(roots: [URL], showHidden: Bool,
                     progress: @escaping @Sendable (DupProgress) -> Void) async throws -> DupScanResult {
        let files = try list(roots, showHidden: showHidden, progress: progress)
        try Task.checkCancellation()
        let exact = try await exactGroups(files, progress: progress)
        try Task.checkCancellation()
        let photos = try await prints(files.filter { isPhoto($0.url) && $0.size >= 4096 }, progress: progress)
        try Task.checkCancellation()
        let matches = try await verify(photos, progress: progress)
        return DupScanResult(roots: roots, exact: exact, photos: photos, matches: matches, fileCount: files.count)
    }

    // MARK: Listing

    /// Regular files below the roots: no symlinks, no package contents (apps, Photos libraries),
    /// no other volumes, hard links counted once.
    static func list(_ roots: [URL], showHidden: Bool, progress: @Sendable (DupProgress) -> Void) throws -> [DupFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey,
                                      .fileSizeKey, .contentModificationDateKey, .creationDateKey,
                                      .volumeIdentifierKey, .fileResourceIdentifierKey]
        var out: [DupFile] = []
        var seenPaths = Set<String>()
        var inodeSet = Set<NSObject>()
        var lastReport = Date.distantPast
        for (i, root) in roots.enumerated() {
            let rootVolume = try? root.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
            var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
            if !showHidden { options.insert(.skipsHiddenFiles) }
            guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: options) else { continue }
            // Each step in its own autorelease pool, so the walk's temporary objects don't pile up.
            while true {
                if Task.isCancelled { throw CancellationError() }
                let more: Bool = autoreleasepool {
                    guard let url = e.nextObject() as? URL else { return false }
                    guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return true }
                    if v.isDirectory == true {
                        if v.isPackage == true { e.skipDescendants(); return true }
                        if let rootVolume, let vol = v.volumeIdentifier as? NSObject, !vol.isEqual(rootVolume) { e.skipDescendants() }
                        return true
                    }
                    guard v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize, size > 0 else { return true }
                    guard seenPaths.insert(url.path).inserted else { return true }
                    if let inode = v.fileResourceIdentifier as? NSObject {
                        if inodeSet.contains(inode) { return true }
                        inodeSet.insert(inode)
                    }
                    out.append(DupFile(url: url, size: Int64(size), modified: v.contentModificationDate ?? .distantPast,
                                       created: v.creationDate ?? v.contentModificationDate ?? .distantPast, root: i))
                    if Date().timeIntervalSince(lastReport) > 0.15 {
                        lastReport = Date()
                        progress(DupProgress(phase: .listing, done: out.count, total: 0))
                    }
                    return true
                }
                if !more { break }
            }
        }
        return out
    }

    // MARK: Exact copies

    /// Same size → same first and last 64 KB → same SHA-256 of the whole file. Most files are
    /// ruled out by size alone and never read.
    static func exactGroups(_ files: [DupFile], progress: @escaping @Sendable (DupProgress) -> Void) async throws -> [[DupFile]] {
        let bySize = Dictionary(grouping: files, by: \.size).values.filter { $0.count > 1 }
        let candidates = bySize.flatMap { $0 }
        let total = candidates.count
        let counter = Counter()
        var partial: [String: [DupFile]] = [:]
        try await forEach(candidates, limit: 6) { f -> (DupFile, String)? in
            let key = partialHash(f).map { "\(f.size)|\($0)" }
            let n = counter.next()
            if n % 50 == 0 { progress(DupProgress(phase: .comparing, done: n, total: total)) }
            return key.map { (f, $0) }
        } collect: { f, key in partial[key, default: []].append(f) }

        var groups: [[DupFile]] = []
        var needFull: [DupFile] = []
        for (_, same) in partial where same.count > 1 {
            // Up to 128 KB the first and last 64 KB are the whole file: no second read needed.
            if same[0].size <= 128 * 1024 { groups.append(same) } else { needFull.append(contentsOf: same) }
        }
        var full: [String: [DupFile]] = [:]
        try await forEach(needFull, limit: 4) { f -> (DupFile, String)? in
            fullHash(f).map { (f, "\(f.size)|\($0)") }
        } collect: { f, key in full[key, default: []].append(f) }
        groups += full.values.filter { $0.count > 1 }
        progress(DupProgress(phase: .comparing, done: total, total: total))
        return groups
    }

    static func partialHash(_ f: DupFile) -> String? {
        guard let h = try? FileHandle(forReadingFrom: f.url) else { return nil }
        defer { try? h.close() }
        let chunk = 64 * 1024
        var hasher = SHA256()
        guard let head = try? h.read(upToCount: chunk) else { return nil }
        hasher.update(data: head)
        if f.size > Int64(chunk) {
            try? h.seek(toOffset: UInt64(max(Int64(chunk), f.size - Int64(chunk))))
            if let tail = try? h.readToEnd() { hasher.update(data: tail) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fullHash(_ f: DupFile) -> String? {
        let key = "sha256|" + Thumbnails.keyPrefix(path: f.url.path, modified: f.modified, size: f.size)
        if let hit = ThumbDB.shared.get(key) { return String(decoding: hit, as: UTF8.self) }
        guard let h = try? FileHandle(forReadingFrom: f.url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while true {
            if Task.isCancelled { return nil }
            guard let data = try? h.read(upToCount: 1 << 20), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        ThumbDB.shared.put(key, path: f.url.path, data: Data(hex.utf8))
        return hex
    }

    // MARK: Checking photo pairs

    /// Vision proposes pairs (distance up to 0.75: copies measured ≤ 0.35, crops ≤ 0.6, different
    /// photos 0.9 and up); the pixel check confirms same pictures and crops, so the wide net costs
    /// time, not accuracy. Unconfirmed pairs closer than 0.3 are kept as look-alikes, shown only
    /// when asked for.
    static func verify(_ photos: [PhotoPrint], progress: @escaping @Sendable (DupProgress) -> Void) async throws -> [PhotoMatch] {
        var candidates: [(Int, Int, Float)] = []
        let maxDist: Float = 0.75
        DupGrouper.pairs(photos.map(\.vector), minCos: 1 - maxDist * maxDist / 2) { i, j, cos in
            candidates.append((i, j, (max(0, 2 - 2 * cos)).squareRoot()))
        }
        let counter = Counter()
        var out: [PhotoMatch] = []
        let total = candidates.count
        try await forEach(candidates.map { Candidate(i: $0.0, j: $0.1, dist: $0.2) }, limit: 6) { c -> PhotoMatch? in
            let n = counter.next()
            if n % 5 == 0 { progress(DupProgress(phase: .checking, done: n, total: total)) }
            let a = photos[c.i].file, b = photos[c.j].file
            if let r = PhotoVerify.compare(a, b) {
                let large = r.large == a.url ? c.i : c.j
                switch r.kind {
                case .same: return PhotoMatch(large: large, small: large == c.i ? c.j : c.i, kind: .same)
                case .crop(let area): return PhotoMatch(large: large, small: large == c.i ? c.j : c.i, kind: .crop(area: area))
                }
            }
            return c.dist <= 0.3 ? PhotoMatch(large: c.i, small: c.j, kind: .lookalike) : nil
        } collect: { m in out.append(m) }
        progress(DupProgress(phase: .checking, done: total, total: total))
        return out
    }

    private struct Candidate: Sendable { let i: Int; let j: Int; let dist: Float }

    // MARK: Photo fingerprints

    static func prints(_ photos: [DupFile], progress: @escaping @Sendable (DupProgress) -> Void) async throws -> [PhotoPrint] {
        let counter = Counter()
        var out: [PhotoPrint] = []
        try await forEach(photos, limit: 4) { f -> PhotoPrint? in
            let p = fingerprint(f)
            let n = counter.next()
            if n % 10 == 0 { progress(DupProgress(phase: .photos, done: n, total: photos.count)) }
            return p
        } collect: { p in out.append(p) }
        progress(DupProgress(phase: .photos, done: photos.count, total: photos.count))
        return out
    }

    static func fingerprint(_ f: DupFile) -> PhotoPrint? {
        let key = "print1|" + Thumbnails.keyPrefix(path: f.url.path, modified: f.modified, size: f.size)
        if let data = ThumbDB.shared.get(key), let p = decode(data, file: f) { return p }
        guard let src = CGImageSourceCreateWithURL(f.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var w = props[kCGImagePropertyPixelWidth] as? Int, var h = props[kCGImagePropertyPixelHeight] as? Int,
              min(w, h) >= 32 else { return nil }
        if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&w, &h) }
        guard let cg = Thumbnails.imageIO(f.url, px: 512) else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        guard (try? VNImageRequestHandler(cgImage: cg).perform([request])) != nil,
              let obs = request.results?.first, obs.elementType == .float else { return nil }
        var v = obs.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        var norm: Float = 0
        vDSP_svesq(v, 1, &norm, vDSP_Length(v.count))
        norm = sqrt(norm)
        if norm > 0 { var s = 1 / norm; vDSP_vsmul(v, 1, &s, &v, 1, vDSP_Length(v.count)) }
        var file = f
        file.width = w
        file.height = h
        let p = PhotoPrint(file: file, dhash: dhash(cg), vector: v)
        ThumbDB.shared.put(key, path: f.url.path, data: encode(p))
        return p
    }

    /// Difference hash: 9×8 grayscale, one bit per "is this pixel brighter than its right neighbour".
    static func dhash(_ cg: CGImage) -> UInt64 {
        var px = [UInt8](repeating: 0, count: 9 * 8)
        guard let ctx = CGContext(data: &px, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 9, height: 8))
        var bits: UInt64 = 0
        for y in 0..<8 { for x in 0..<8 where px[y * 9 + x] > px[y * 9 + x + 1] { bits |= 1 << UInt64(y * 8 + x) } }
        return bits
    }

    private static func encode(_ p: PhotoPrint) -> Data {
        var d = Data()
        var w = Int32(p.file.width), h = Int32(p.file.height), hash = p.dhash, n = Int32(p.vector.count)
        d.append(Data(bytes: &w, count: 4)); d.append(Data(bytes: &h, count: 4))
        d.append(Data(bytes: &hash, count: 8)); d.append(Data(bytes: &n, count: 4))
        p.vector.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    private static func decode(_ d: Data, file: DupFile) -> PhotoPrint? {
        guard d.count >= 20 else { return nil }
        return d.withUnsafeBytes { raw -> PhotoPrint? in
            let w = raw.loadUnaligned(fromByteOffset: 0, as: Int32.self)
            let h = raw.loadUnaligned(fromByteOffset: 4, as: Int32.self)
            let hash = raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
            let n = Int(raw.loadUnaligned(fromByteOffset: 16, as: Int32.self))
            guard n > 0, d.count == 20 + n * 4 else { return nil }
            var v = [Float](repeating: 0, count: n)
            for i in 0..<n { v[i] = raw.loadUnaligned(fromByteOffset: 20 + i * 4, as: Float.self) }
            var f = file
            f.width = Int(w); f.height = Int(h)
            return PhotoPrint(file: f, dhash: hash, vector: v)
        }
    }

    // MARK: Helpers

    /// Runs `work` on up to `limit` items at once and hands each result to `collect` (serially).
    static func forEach<T: Sendable, R: Sendable>(_ items: [T], limit: Int, _ work: @escaping @Sendable (T) -> R?,
                                                  collect: (R) -> Void) async throws {
        try await withThrowingTaskGroup(of: R?.self) { group in
            var next = 0
            for _ in 0..<min(limit, items.count) {
                let item = items[next]; next += 1
                group.addTask { work(item) }
            }
            while let r = try await group.next() {
                if Task.isCancelled { group.cancelAll(); throw CancellationError() }
                if let r { collect(r) }
                if next < items.count {
                    let item = items[next]; next += 1
                    group.addTask { work(item) }
                }
            }
        }
    }

    static func forEach<T: Sendable, A: Sendable, B: Sendable>(_ items: [T], limit: Int, _ work: @escaping @Sendable (T) -> (A, B)?,
                                                               collect: (A, B) -> Void) async throws {
        try await forEach(items, limit: limit, { work($0).map { Pair(a: $0.0, b: $0.1) } }) { (p: Pair<A, B>) in collect(p.a, p.b) }
    }

    private struct Pair<A: Sendable, B: Sendable>: Sendable { let a: A; let b: B }

    final class Counter: @unchecked Sendable {
        private var n = 0
        private let lock = NSLock()
        func next() -> Int { lock.withLock { n += 1; return n } }
    }
}

// MARK: - Grouping

enum DupGrouper {
    static func groups(_ r: DupScanResult, level: MatchLevel) -> [DupGroup] {
        var exactOf: [URL: Int] = [:]
        for (i, g) in r.exact.enumerated() { for f in g { exactOf[f.url] = i } }
        var droppedExact = Set<Int>()
        var out: [DupGroup] = []

        // Similar photos, from the pairs the pixel check confirmed (and look-alikes if asked).
        // Each group forms around a leader and takes only photos matched to the leader itself,
        // so a group can't chain from one photo to the next. Leaders are photos that aren't a
        // crop of something, largest first.
        let n = r.photos.count
        if n > 1 {
            var edges = [[(Int, PhotoMatch.Kind)]](repeating: [], count: n)
            var isCrop = [Bool](repeating: false, count: n)
            for m in r.matches {
                switch m.kind {
                case .same: break
                case .crop: if level == .same { continue } else { isCrop[m.small] = true }
                case .lookalike: if level != .lookalikes { continue }
                }
                edges[m.large].append((m.small, m.kind))
                edges[m.small].append((m.large, m.kind))
            }
            let order = (0..<n).sorted { a, b in
                let fa = r.photos[a].file, fb = r.photos[b].file
                if isCrop[a] != isCrop[b] { return !isCrop[a] }
                return fa.pixels != fb.pixels ? fa.pixels > fb.pixels : fa.created < fb.created
            }
            var taken = [Bool](repeating: false, count: n)
            for leader in order where !taken[leader] && !edges[leader].isEmpty {
                let members = edges[leader].filter { !taken[$0.0] }
                guard !members.isEmpty else { continue }
                taken[leader] = true
                for m in members { taken[m.0] = true }
                let prints = [r.photos[leader]] + members.map { r.photos[$0.0] }
                var relation: [URL: PhotoMatch.Kind] = [:]
                for m in members { relation[r.photos[m.0].file.url] = m.1 }
                // All identical: shown as an exact group instead.
                let ids = prints.map { exactOf[$0.file.url] }
                if let first = ids.first, let e = first, ids.allSatisfy({ $0 == e }) { continue }
                for p in prints { if let e = exactOf[p.file.url], r.exact[e].allSatisfy({ f in prints.contains { $0.file.url == f.url } }) { droppedExact.insert(e) } }
                out.append(similarGroup(leader: r.photos[leader], prints: prints, relation: relation, exactOf: exactOf,
                                        twoRoots: r.roots.count > 1))
            }
        }
        // Exact copies (photos that also form a similar group are shown there instead).
        for (i, g) in r.exact.enumerated() where !droppedExact.contains(i) {
            var files = g
            for p in r.photos { if let k = files.firstIndex(where: { $0.url == p.file.url }) { files[k] = p.file } }
            out.append(exactGroup(files, twoRoots: r.roots.count > 1))
        }
        // Comparing two panes: only what's in both.
        if r.roots.count > 1 { out = out.filter { g in Set(g.files.map(\.root)).count > 1 } }
        return out.sorted { ($0.reclaimable, $0.files.count) > ($1.reclaimable, $1.files.count) }
    }

    /// Calls `found` for every pair (i < j) whose cosine similarity is at least `minCos`.
    /// One matrix product per block of rows (Accelerate), so tens of thousands of photos are fine.
    static func pairs(_ vectors: [[Float]], minCos: Float, found: (Int, Int, Float) -> Void) {
        let n = vectors.count
        guard n > 1, let dim = vectors.first?.count, dim > 0 else { return }
        var m = [Float](repeating: 0, count: n * dim)
        for (i, v) in vectors.enumerated() where v.count == dim { m.replaceSubrange(i * dim..<(i + 1) * dim, with: v) }
        // The same vectors as columns (dim × n), so each block is one product: rows×dim · dim×n.
        var t = [Float](repeating: 0, count: n * dim)
        vDSP_mtrans(m, 1, &t, 1, vDSP_Length(dim), vDSP_Length(n))
        let block = 512
        var sims = [Float](repeating: 0, count: block * n)
        var start = 0
        while start < n {
            let rows = min(block, n - start)
            m.withUnsafeBufferPointer { all in
                vDSP_mmul(all.baseAddress! + start * dim, 1, t, 1, &sims, 1,
                          vDSP_Length(rows), vDSP_Length(n), vDSP_Length(dim))
            }
            for r in 0..<rows {
                let i = start + r
                for j in (i + 1)..<n where sims[r * n + j] >= minCos { found(i, j, sims[r * n + j]) }
            }
            start += rows
        }
    }

    // MARK: Keepers and notes

    private static let copyName = try! NSRegularExpression(pattern: #"(?i)( copy( \d+)?|\s?\(\d+\)| \d+)$"#)

    /// Downloads, Trash and names like "photo copy" or "photo (1)" are the likelier copies.
    static func looksLikeCopy(_ f: DupFile) -> Bool {
        let stem = f.url.deletingPathExtension().lastPathComponent
        return copyName.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) != nil
    }
    static func inJunkFolder(_ f: DupFile) -> Bool {
        let p = f.url.path
        return p.contains("/Downloads/") || p.contains("/.Trash/") || p.contains("/Trash/")
    }

    /// Exact copies: keep the one in the other pane (when comparing two), then not in Downloads or
    /// the Trash, not named like a copy, the oldest, the shortest path.
    static func exactGroup(_ files: [DupFile], twoRoots: Bool) -> DupGroup {
        let sorted = files.sorted { a, b in
            func key(_ f: DupFile) -> (Int, Int, Int) { (twoRoots && f.root == 1 ? 0 : 1, inJunkFolder(f) ? 1 : 0, looksLikeCopy(f) ? 1 : 0) }
            if key(a) != key(b) { return key(a) < key(b) }
            if a.created != b.created { return a.created < b.created }
            return a.url.path.count < b.url.path.count
        }
        var notes: [URL: String] = [sorted[0].url: twoRoots && sorted[0].root == 1 ? "In the other pane" : "Oldest"]
        for f in sorted.dropFirst() { notes[f.url] = "Same content" }
        return DupGroup(id: "x|" + sorted.map(\.url.path).sorted().joined(separator: "|"), kind: .exact, files: sorted, notes: notes)
    }

    /// Format preference between copies of the same age and pixel count.
    static func formatRank(_ f: DupFile) -> Int {
        switch f.url.pathExtension.lowercased() {
        case "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2": 0
        case "heic", "heif", "tif", "tiff", "png", "avif", "jxl": 1
        case "jpg", "jpeg": 2
        default: 3
        }
    }

    /// Similar photos: the keeper is chosen among the leader and its same-picture copies (never a
    /// crop or look-alike): the one in the other pane (when comparing two), then the most pixels,
    /// RAW over the rest, not a copy-looking name or folder, the oldest, the better format, the larger file.
    static func similarGroup(leader: PhotoPrint, prints: [PhotoPrint], relation: [URL: PhotoMatch.Kind],
                             exactOf: [URL: Int], twoRoots: Bool) -> DupGroup {
        func isCopy(_ p: PhotoPrint) -> Bool {
            if p.file.url == leader.file.url { return true }
            if case .same = relation[p.file.url] { return true }
            return false
        }
        let sorted = prints.sorted { a, b in
            if isCopy(a) != isCopy(b) { return isCopy(a) }
            let fa = a.file, fb = b.file
            func key(_ f: DupFile) -> (Int, Int, Int, Int, Int) {
                (twoRoots && f.root == 1 ? 0 : 1, -f.pixels, formatRank(f) == 0 ? 0 : 1, inJunkFolder(f) ? 1 : 0, looksLikeCopy(f) ? 1 : 0)
            }
            if key(fa) != key(fb) { return key(fa) < key(fb) }
            // Same pixels: the older file is more likely the original (a conversion is made later).
            if fa.created != fb.created { return fa.created < fb.created }
            if formatRank(fa) != formatRank(fb) { return formatRank(fa) < formatRank(fb) }
            return fa.size > fb.size
        }
        let keep = sorted[0].file
        var notes: [URL: String] = [keep.url: twoRoots && keep.root == 1 ? "In the other pane" : "Largest"]
        for p in sorted.dropFirst() {
            let f = p.file
            if let e = exactOf[f.url], e == exactOf[keep.url] {
                notes[f.url] = "Same content"
            } else if isCopy(p) {
                notes[f.url] = f.pixels < keep.pixels * 98 / 100 ? "Smaller copy"
                    : f.pixels > keep.pixels * 102 / 100 ? "Larger version" : "Re-saved copy"
            } else if case .crop(let area) = relation[f.url] {
                notes[f.url] = "Crop, \(Int((area * 100).rounded()))% of the picture"
            } else {
                notes[f.url] = "Looks similar, not the same picture"
            }
        }
        let files = sorted.map(\.file)
        return DupGroup(id: "s|" + files.map(\.url.path).sorted().joined(separator: "|"), kind: .similar, files: files, notes: notes)
    }

}
