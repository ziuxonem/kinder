import CoreGraphics
import Foundation

/// Pixel check for photos Vision found alike: are they really the same picture (resized,
/// re-saved, converted) or is one a crop of the other? Vision's feature print says what a photo
/// shows, so different photos of the same scene come out close; this only accepts pairs whose
/// pixels match. Scores on test photos: copies 0.999+, crops 0.95–0.995, overlapping burst-like
/// frames 0.76–0.85, different photos ≤ 0.76.
enum PhotoVerify {
    enum Kind: Sendable, Equatable {
        /// The same picture at another size or quality.
        case same
        /// `small` is a crop showing `area` (0…1) of `large`.
        case crop(area: Double)
    }

    static let sameThreshold: Float = 0.97
    static let cropThreshold: Float = 0.93
    static let minCropArea = 0.2

    /// `a` and `b` are two photos; returns how they relate and which one contains the other.
    static func compare(_ a: DupFile, _ b: DupFile) -> (kind: Kind, large: URL, small: URL)? {
        guard let ga = grayImage(a), let gb = grayImage(b) else { return nil }
        // Same framing: same shape and the whole pictures match.
        let ra = Double(ga.width) / Double(ga.height), rb = Double(gb.width) / Double(gb.height)
        if abs(ra - rb) / ra < 0.02 {
            let A = Gray(ga, maxSide: 96)
            let B = Gray(gb, width: A.w, height: A.h)
            if ncc(A, B, 0, 0) >= sameThreshold { return (.same, a.url, b.url) }
        }
        // Crop: look for the smaller field of view inside the other, trying the larger photo first.
        let order = a.pixels >= b.pixels ? [(ga, gb, a, b), (gb, ga, b, a)] : [(gb, ga, b, a), (ga, gb, a, b)]
        for (big, small, fb, fs) in order {
            let (score, area) = contain(big, small)
            if score >= cropThreshold, area >= minCropArea, area < 0.97 { return (.crop(area: area), fb.url, fs.url) }
        }
        return nil
    }

    // MARK: Grayscale images

    struct Gray {
        let w: Int, h: Int
        let px: [Float]

        init(_ cg: CGImage, maxSide: Int) {
            let s = Double(maxSide) / Double(max(cg.width, cg.height))
            self.init(cg, width: max(1, Int((Double(cg.width) * s).rounded())), height: max(1, Int((Double(cg.height) * s).rounded())))
        }

        init(_ cg: CGImage, width: Int, height: Int) {
            w = width; h = height
            var b = [UInt8](repeating: 0, count: w * h)
            if let ctx = CGContext(data: &b, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) {
                ctx.interpolationQuality = .high
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            px = b.map(Float.init)
        }
    }

    /// A 160-pixel grayscale copy, cached with the thumbnails (only photos that need a check get one).
    static func grayImage(_ f: DupFile) -> CGImage? {
        let key = "gray160|" + Thumbnails.keyPrefix(path: f.url.path, modified: f.modified, size: f.size)
        if let d = ThumbDB.shared.get(key), d.count > 4 {
            let w = Int(d[0]) << 8 | Int(d[1]), h = Int(d[2]) << 8 | Int(d[3])
            if w > 0, h > 0, d.count == 4 + w * h { return makeGray(Array(d.dropFirst(4)), w, h) }
        }
        guard let cg = Thumbnails.imageIO(f.url, px: 320) else { return nil }
        let g = Gray(cg, maxSide: 160)
        let bytes = g.px.map { UInt8(max(0, min(255, $0))) }
        ThumbDB.shared.put(key, path: f.url.path, data: Data([UInt8(g.w >> 8), UInt8(g.w & 255), UInt8(g.h >> 8), UInt8(g.h & 255)] + bytes))
        return makeGray(bytes, g.w, g.h)
    }

    private static func makeGray(_ bytes: [UInt8], _ w: Int, _ h: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    // MARK: Matching

    /// Normalised cross-correlation of `b` placed at (ox, oy) inside `a`: 1 = identical up to brightness and contrast.
    static func ncc(_ a: Gray, _ b: Gray, _ ox: Int, _ oy: Int) -> Float {
        var sa: Float = 0, sb: Float = 0, saa: Float = 0, sbb: Float = 0, sab: Float = 0
        let n = Float(b.w * b.h)
        a.px.withUnsafeBufferPointer { ap in
            b.px.withUnsafeBufferPointer { bp in
                for y in 0..<b.h {
                    let ar = (y + oy) * a.w + ox, br = y * b.w
                    for x in 0..<b.w {
                        let va = ap[ar + x], vb = bp[br + x]
                        sa += va; sb += vb; saa += va * va; sbb += vb * vb; sab += va * vb
                    }
                }
            }
        }
        let cov = sab - sa * sb / n, va = saa - sa * sa / n, vb = sbb - sb * sb / n
        return va > 1 && vb > 1 ? cov / (va * vb).squareRoot() : 0
    }

    /// Best placement of `small` (at any scale) inside `big`: coarse search at 64 px, refined at
    /// 160 px. Returns the score and the share of `big` that `small` covers.
    static func contain(_ big: CGImage, _ small: CGImage) -> (score: Float, area: Double) {
        let A = Gray(big, maxSide: 64)
        let aspect = Double(small.height) / Double(small.width)
        var best: (score: Float, f: Double, x: Int, y: Int) = (-1, 0, 0, 0)
        var f = 1.0
        while f >= 0.42 { // smaller than ~20% of the area isn't checked
            let bw = Int((Double(A.w) * f).rounded()), bh = Int((Double(bw) * aspect).rounded())
            if bw >= 12, bh >= 8, bh <= A.h, bw <= A.w {
                let B = Gray(small, width: bw, height: bh)
                for oy in 0...(A.h - bh) {
                    for ox in 0...(A.w - bw) {
                        let c = ncc(A, B, ox, oy)
                        if c > best.score { best = (c, f, ox, oy) }
                    }
                }
            }
            f -= 0.03
        }
        guard best.score > 0.75 else { return (best.score, 0) }
        let A2 = Gray(big, maxSide: 160)
        let k = Double(A2.w) / Double(A.w)
        var score = best.score
        var bestF = best.f
        for df in stride(from: -0.03, through: 0.03, by: 0.0075) {
            let ff = best.f + df
            let bw = Int((Double(A2.w) * ff).rounded()), bh = Int((Double(bw) * aspect).rounded())
            guard bw >= 12, bh >= 8, bh <= A2.h, bw <= A2.w else { continue }
            let B = Gray(small, width: bw, height: bh)
            let cx = Int(Double(best.x) * k), cy = Int(Double(best.y) * k)
            let y0 = max(0, cy - 4), y1 = min(A2.h - bh, cy + 4), x0 = max(0, cx - 4), x1 = min(A2.w - bw, cx + 4)
            guard y0 <= y1, x0 <= x1 else { continue }
            for oy in y0...y1 {
                for ox in x0...x1 {
                    let c = ncc(A2, B, ox, oy)
                    if c > score { score = c; bestF = ff }
                }
            }
        }
        let area = bestF * bestF * aspect * Double(A.w * A.w) / Double(A.w * A.h)
        return (score, area)
    }
}
