import Foundation
import simd

/// One camera frame plus its LiDAR depth, in the sensor's native landscape orientation.
///
/// All 3D maths in this file uses a camera space with x right, y down, z forward (metres).
nonisolated struct DetectorFrame {
    /// Working resolution. This is the chroma plane's size, half that of the luma plane.
    var width: Int
    var height: Int
    /// Full resolution luma, `2 * width` by `2 * height`.
    var luma: UnsafePointer<UInt8>
    var lumaRowBytes: Int
    /// Interleaved Cb, Cr at working resolution.
    var chroma: UnsafePointer<UInt8>
    var chromaRowBytes: Int
    /// Pinhole intrinsics at working resolution.
    var focal: SIMD2<Float>
    var center: SIMD2<Float>
    /// LiDAR depth (metres along z) and confidence (0 low, 1 medium, 2 high).
    var depth: [Float]
    var depthConfidence: [UInt8]
    var depthWidth: Int
    var depthHeight: Int
    /// Unit vector pointing away from gravity, in camera space.
    var up: SIMD3<Float>
}

nonisolated struct DetectedBall {
    /// Ball centre in camera space.
    var position: SIMD3<Float>
    /// Measured radius in metres.
    var radius: Float
    /// Mean Y, Cb, Cr of the ball's face (0...255).
    var color: SIMD3<Float>
    /// Small and white: could be the pallino.
    var looksLikePallino: Bool
    /// Fraction of the outline that was found, 0...1.
    var score: Float
    var pixel: SIMD2<Float>
    var pixelRadius: Float
    /// Found by rechecking a ball that was already being tracked.
    var isRecheck = false
}

/// A ball already being tracked, so the detector knows where to look.
nonisolated struct KnownBall {
    /// Expected centre in camera space.
    var position: SIMD3<Float>
    var radius: Float
    var isPallino: Bool
}

nonisolated struct DetectionResult {
    var foundGround: Bool
    var balls: [DetectedBall]
}

/// Finds bocce balls by looking for circles that are the right physical size.
///
/// LiDAR gives the ground plane. A ball resting on the ground has a known distance at every pixel,
/// so its size on screen is known too. That removes most of the ambiguity in finding circles, and
/// intersecting the view ray with the plane locates a ball better than its few LiDAR samples would.
nonisolated final class BallDetector {
    /// Physical radii searched, in metres. Pallinos are 40-60 mm across, bocce balls 90-110 mm.
    static let pallinoRadii: [Float] = [0.021, 0.025, 0.029, 0.034]
    static let ballRadii: [Float] = [0.045, 0.050, 0.055]
    static let pallinoRange: ClosedRange<Float> = 0.015...0.042
    static let ballRange: ClosedRange<Float> = 0.039...0.064

    private struct Plane {
        var normal: SIMD3<Float>   // unit, pointing up
        var height: Float          // camera height above the plane
    }

    private var width = 0
    private var height = 0
    private var y: [Float] = []
    private var cb: [Float] = []
    private var cr: [Float] = []
    private var votes: [[Float]] = [[], []]
    /// Half-size copies of the image, where fine texture is averaged away.
    private var coarse: [[Float]] = [[], [], []]

    /// Balls in `known` are rechecked where they should be, with more lenient limits than new finds.
    func detect(_ frame: DetectorFrame, known: [KnownBall] = []) -> DetectionResult {
        guard let ground = fitGround(frame) else {
            return DetectionResult(foundGround: false, balls: [])
        }
        load(frame)
        castVotes(frame, ground)

        var found: [DetectedBall] = []
        for ball in known where ball.position.z > 0.2 {
            let p = SIMD2(ball.position.x, ball.position.y) / ball.position.z * frame.focal + frame.center
            if let match = verify(p, frame, ground, nominal: ball.radius,
                                  range: ball.isPallino ? Self.pallinoRange : Self.ballRange, recheck: ball) {
                found.append(match)
            }
        }
        for (index, range) in [Self.pallinoRange, Self.ballRange].enumerated() {
            let nominal: Float = index == 0 ? 0.025 : 0.050
            for peak in peaks(in: votes[index], frame, ground, nominal: nominal, limit: index == 0 ? 250 : 80) {
                if let ball = verify(peak, frame, ground, nominal: nominal, range: range) {
                    found.append(ball)
                }
            }
        }
        return DetectionResult(foundGround: true, balls: removeOverlaps(found))
    }

    // MARK: Geometry

    private func ray(_ p: SIMD2<Float>, _ f: DetectorFrame) -> SIMD3<Float> {
        SIMD3((p.x - f.center.x) / f.focal.x, (p.y - f.center.y) / f.focal.y, 1)
    }

    /// Depth of a ball of `radius` resting on the ground and centred at pixel `p`.
    private func restingDepth(_ p: SIMD2<Float>, radius: Float, _ f: DetectorFrame, _ g: Plane) -> Float? {
        let slope = dot(g.normal, ray(p, f))
        guard slope < -0.02 else { return nil }   // at or above the horizon
        let z = (radius - g.height) / slope
        return z > 0.2 && z < 8 ? z : nil
    }

    /// Fits the dominant near-level plane to the LiDAR points.
    private func fitGround(_ f: DetectorFrame) -> Plane? {
        let sx = Float(f.width) / Float(f.depthWidth), sy = Float(f.height) / Float(f.depthHeight)
        var points: [SIMD3<Float>] = []
        for v in stride(from: 2, to: f.depthHeight, by: 5) {
            for u in stride(from: 2, to: f.depthWidth, by: 5) {
                let i = v * f.depthWidth + u
                let z = f.depth[i]
                guard f.depthConfidence[i] >= 1, z.isFinite, z > 0.2, z < 6 else { continue }
                points.append(ray(SIMD2((Float(u) + 0.5) * sx - 0.5, (Float(v) + 0.5) * sy - 0.5), f) * z)
            }
        }
        guard points.count > 150 else { return nil }

        func isInlier(_ p: SIMD3<Float>, _ g: Plane) -> Bool {
            abs(dot(g.normal, p) + g.height) < 0.010 + 0.005 * p.z
        }

        var random = SystemRandomNumberGenerator()
        var best: Plane?
        var bestCount = 0
        for _ in 0..<100 {
            let a = points.randomElement(using: &random)!
            let b = points.randomElement(using: &random)!
            let c = points.randomElement(using: &random)!
            var n = cross(b - a, c - a)
            let len = length(n)
            guard len > 0.005 else { continue }
            n /= len
            if dot(n, f.up) < 0 { n = -n }
            let plane = Plane(normal: n, height: -dot(n, a))
            guard dot(n, f.up) > 0.98, plane.height > 0.25 else { continue }
            var count = 0
            for p in points where isInlier(p, plane) { count += 1 }
            if count > bestCount { bestCount = count; best = plane }
        }
        guard var plane = best, bestCount > points.count / 4 else { return nil }

        // Least squares polish: height along `up` as a linear function of the two level axes.
        let up = f.up
        let e1 = normalize(cross(up, abs(up.z) < 0.9 ? SIMD3(0, 0, 1) : SIMD3(1, 0, 0)))
        let e2 = cross(up, e1)
        for _ in 0..<2 {
            var ata = simd_double3x3(0)
            var atb = SIMD3<Double>()
            for p in points where isInlier(p, plane) {
                let row = SIMD3<Double>(Double(dot(p, e1)), Double(dot(p, e2)), 1)
                ata += simd_double3x3(columns: (row * row.x, row * row.y, row))
                atb += row * Double(dot(p, up))
            }
            guard abs(ata.determinant) > 1e-6 else { break }
            let s = ata.inverse * atb
            let raw = up - e1 * Float(s.x) - e2 * Float(s.y)
            let len = length(raw)
            plane = Plane(normal: raw / len, height: -Float(s.z) / len)
        }
        return plane.height > 0.25 && dot(plane.normal, up) > 0.98 ? plane : nil
    }

    // MARK: Candidate search

    private func load(_ f: DetectorFrame) {
        let w = f.width, h = f.height
        if w != width || h != height {
            width = w; height = h
            y = [Float](repeating: 0, count: w * h)
            cb = y; cr = y
            votes = Array(repeating: [Float](repeating: 0, count: (w / 2) * (h / 2)), count: 2)
        }
        y.withUnsafeMutableBufferPointer { y in
            cb.withUnsafeMutableBufferPointer { cb in
                cr.withUnsafeMutableBufferPointer { cr in
                    for v in 0..<h {
                        let l0 = f.luma + 2 * v * f.lumaRowBytes
                        let l1 = l0 + f.lumaRowBytes
                        let c = f.chroma + v * f.chromaRowBytes
                        for u in 0..<w {
                            let i = v * w + u
                            let sum = Int(l0[2 * u]) + Int(l0[2 * u + 1]) + Int(l1[2 * u]) + Int(l1[2 * u + 1])
                            y[i] = Float(sum) * 0.25
                            cb[i] = Float(c[2 * u])
                            cr[i] = Float(c[2 * u + 1])
                        }
                    }
                }
            }
        }
    }

    private func shrink(_ src: [Float]) -> [Float] {
        let w = width, hw = w / 2, hh = height / 2
        var out = [Float](repeating: 0, count: hw * hh)
        src.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                for v in 0..<hh {
                    for u in 0..<hw {
                        let i = 2 * v * w + 2 * u
                        o[v * hw + u] = (s[i] + s[i + 1] + s[i + w] + s[i + w + 1]) * 0.25
                    }
                }
            }
        }
        return out
    }

    /// Every edge votes for the centres of the circles it could belong to: one ball radius away,
    /// along the gradient, on either side. Votes are kept at half the working resolution. Bocce balls
    /// are searched for in the coarse image, and the smaller pallino in the working image.
    private func castVotes(_ f: DetectorFrame, _ g: Plane) {
        let vw = width / 2, vh = height / 2
        let slopeX = g.normal.x / f.focal.x
        let slopeY = g.normal.y / f.focal.y
        let slope0 = g.normal.z - slopeX * f.center.x - slopeY * f.center.y
        coarse = [shrink(y), shrink(cb), shrink(cr)]

        for k in 0..<2 {
            let isCoarse = k == 1
            let zoom: Float = isCoarse ? 2 : 1           // working pixels per pixel of this level
            let toVotes: Float = isCoarse ? 1 : 0.5
            let w = isCoarse ? vw : width, h = isCoarse ? vh : height
            // Pixel radius = scale * -(normal . ray), which is linear across the image.
            let scales = (isCoarse ? Self.ballRadii : Self.pallinoRadii).map { f.focal.x * $0 / (g.height - $0) / zoom }
            let planes = isCoarse ? coarse : [y, cb, cr]
            votes[k].withUnsafeMutableBufferPointer { acc in
                acc.update(repeating: 0)
                planes[0].withUnsafeBufferPointer { y in
                    planes[1].withUnsafeBufferPointer { cb in
                        planes[2].withUnsafeBufferPointer { cr in
                            for v in 1..<(h - 1) {
                                for u in 1..<(w - 1) {
                                    let drop = -(slope0 + (slopeX * Float(u) + slopeY * Float(v)) * zoom)
                                    if drop < 0.02 { continue }
                                    let i = v * w + u
                                    var gx = y[i + 1] - y[i - 1], gy = y[i + w] - y[i - w]
                                    var m = gx * gx + gy * gy
                                    let bx = 3 * (cb[i + 1] - cb[i - 1]), by = 3 * (cb[i + w] - cb[i - w])
                                    let bm = bx * bx + by * by
                                    if bm > m { gx = bx; gy = by; m = bm }
                                    let rx = 3 * (cr[i + 1] - cr[i - 1]), ry = 3 * (cr[i + w] - cr[i - w])
                                    let rm = rx * rx + ry * ry
                                    if rm > m { gx = rx; gy = ry; m = rm }
                                    if m < 100 { continue }
                                    let mag = m.squareRoot()
                                    let ux = gx / mag, uy = gy / mag
                                    let weight = min(mag, 80)
                                    for s in scales {
                                        let r = s * drop
                                        if r < 2 || r > 160 { continue }
                                        let share = weight / r
                                        let px = Int((Float(u) + ux * r) * toVotes), py = Int((Float(v) + uy * r) * toVotes)
                                        if px >= 0 && px < vw && py >= 0 && py < vh { acc[py * vw + px] += share }
                                        let qx = Int((Float(u) - ux * r) * toVotes), qy = Int((Float(v) - uy * r) * toVotes)
                                        if qx >= 0 && qx < vw && qy >= 0 && qy < vh { acc[qy * vw + qx] += share }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func peaks(in acc: [Float], _ f: DetectorFrame, _ g: Plane, nominal: Float, limit: Int) -> [SIMD2<Float>] {
        let vw = width / 2, vh = height / 2
        var smooth = [Float](repeating: 0, count: acc.count)
        acc.withUnsafeBufferPointer { a in
            smooth.withUnsafeMutableBufferPointer { s in
                for v in 1..<(vh - 1) {
                    for u in 1..<(vw - 1) {
                        let i = v * vw + u
                        s[i] = a[i - vw - 1] + a[i - vw] + a[i - vw + 1]
                             + a[i - 1] + a[i] + a[i + 1]
                             + a[i + vw - 1] + a[i + vw] + a[i + vw + 1]
                    }
                }
            }
        }
        var found: [(Float, SIMD2<Float>)] = []
        smooth.withUnsafeBufferPointer { s in
            for v in 2..<(vh - 2) {
                for u in 2..<(vw - 2) {
                    let i = v * vw + u
                    let value = s[i]
                    if value < 15 { continue }
                    var isPeak = true
                    search: for dv in -2...2 {
                        for du in -2...2 where s[i + dv * vw + du] > value {
                            isPeak = false
                            break search
                        }
                    }
                    if isPeak { found.append((value, SIMD2(Float(2 * u) + 0.5, Float(2 * v) + 0.5))) }
                }
            }
        }
        found.sort { $0.0 > $1.0 }

        // Keep the strongest peaks, at most one per ball-sized neighbourhood.
        var kept: [SIMD2<Float>] = []
        for (_, p) in found {
            guard let z = restingDepth(p, radius: nominal, f, g) else { continue }
            let r = f.focal.x * nominal / z
            if kept.contains(where: { distance($0, p) < 0.5 * r }) { continue }
            kept.append(p)
            if kept.count == limit { break }
        }
        return kept
    }

    // MARK: Verification

    private func sample(_ x: Float, _ yy: Float) -> SIMD3<Float>? {
        guard x >= 0, yy >= 0, x < Float(width - 1), yy < Float(height - 1) else { return nil }
        let u = Int(x), v = Int(yy), i = v * width + u
        let a = x - Float(u), b = yy - Float(v)
        func at(_ j: Int) -> SIMD3<Float> { SIMD3(y[j], cb[j], cr[j]) }
        let top = at(i) * (1 - a) + at(i + 1) * a
        let bottom = at(i + width) * (1 - a) + at(i + width + 1) * a
        return top * (1 - b) + bottom * b
    }

    /// Colour difference that counts hue more than brightness, as shading changes brightness.
    private func contrast(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        length((a - b) * SIMD3(0.5, 2, 2))
    }

    /// How badly `c` fits a ball whose face is `face`, allowing for light and shade, which scale
    /// brightness and colour together. White has no hue to hold on to, so it gets less leeway.
    private func mismatch(_ c: SIMD3<Float>, _ face: SIMD3<Float>) -> Float {
        let grey = SIMD3<Float>(0, 128, 128), weight = SIMD3<Float>(0.5, 2, 2)
        let a = (c - grey) * weight, b = (face - grey) * weight
        let colorful = length(SIMD2(face.y - 128, face.z - 128)) > 0.24 * face.x
        let shade = dot(a, b) / max(dot(b, b), 1)
        return length(a - b * min(1.5, max(colorful ? 0.4 : 0.75, shade)))
    }

    private func ringColors(_ p: SIMD2<Float>, _ r: Float) -> [SIMD3<Float>]? {
        var out: [SIMD3<Float>] = []
        for k in 0..<24 {
            let a = Float(k) / 24 * 2 * .pi
            let reach = r * (k % 2 == 0 ? 1 : 0.8)
            if let c = sample(p.x + cos(a) * reach, p.y + sin(a) * reach) { out.append(c) }
        }
        return out.count >= 12 ? out : nil
    }

    private static let spokes = 48

    /// Finds the circle where the colour at `start` gives way to something else.
    private func outline(around start: SIMD2<Float>, expected: Float) -> Circle? {
        guard let face = ringColors(start, expected * 0.45),
              let surroundings = ringColors(start, expected * 1.45) else { return nil }
        let faceColor = median(face)
        // A sample belongs to the ball if it is nearer the face's colour than the ground typically is.
        let typicalInside = face.map { mismatch($0, faceColor) }.sorted()[face.count / 2]
        let typicalOutside = surroundings.map { mismatch($0, faceColor) }.sorted()[surroundings.count / 2]
        guard typicalOutside > typicalInside + 12 else { return nil }
        let limit = typicalInside + 0.5 * (typicalOutside - typicalInside)

        // Walk outwards along spokes. The outline is where the running total of evidence for
        // "still on the ball" peaks, which individual bright pebbles or blades of grass can't upset.
        let spokes = Self.spokes
        let step = max(0.5, expected * 0.05)
        var edges: [SIMD2<Float>] = []
        for k in 0..<spokes {
            let angle = Float(k) / Float(spokes) * 2 * .pi
            let dir = SIMD2(cos(angle), sin(angle))
            var rho = expected * 0.3
            var total: Float = 0, best: Float = 0, bestRho: Float = 0
            while rho <= expected * 1.7 {
                let p = start + dir * rho
                guard let c = sample(p.x, p.y) else { break }
                total += max(-1, min(1, (limit - mismatch(c, faceColor)) / (0.5 * limit)))
                if total > best { best = total; bestRho = rho + step / 2 }
                rho += step
            }
            if bestRho > expected * 0.4, bestRho < expected * 1.6 { edges.append(start + dir * bestRho) }
        }
        guard edges.count >= spokes / 2 else { return nil }
        return fitCircle(edges, expected: expected)
    }

    private func verify(_ start: SIMD2<Float>, _ f: DetectorFrame, _ g: Plane,
                        nominal: Float, range: ClosedRange<Float>, recheck: KnownBall? = nil) -> DetectedBall? {
        guard let startDepth = restingDepth(start, radius: nominal, f, g) else { return nil }
        let expected = f.focal.x * nominal / startDepth
        guard expected >= 2.5 else { return nil }

        guard let first = outline(around: start, expected: expected),
              let circle = outline(around: first.center, expected: first.radius) else { return nil }
        let score = Float(circle.inliers) / Float(Self.spokes)
        guard score >= (recheck == nil ? 0.58 : 0.42) else { return nil }

        // Physical size, from the depth of a ball resting there.
        var radius = nominal
        var depth = startDepth
        for _ in 0..<3 {
            guard let z = restingDepth(circle.center, radius: radius, f, g) else { return nil }
            depth = z
            radius = circle.radius * z / f.focal.x
        }
        guard range.contains(radius) else { return nil }

        // Colour of the face against its surroundings.
        var samples: [SIMD3<Float>] = [], around: [SIMD3<Float>] = []
        for ring in [Float(0), 0.25, 0.5, 0.7] {
            let n = ring == 0 ? 1 : 16
            for k in 0..<n {
                let a = Float(k) / Float(n) * 2 * .pi
                let p = circle.center + SIMD2(cos(a), sin(a)) * ring * circle.radius
                if let c = sample(p.x, p.y) { samples.append(c) }
            }
        }
        for k in 0..<32 {
            let a = Float(k) / 32 * 2 * .pi
            let p = circle.center + SIMD2(cos(a), sin(a)) * (circle.radius * 1.35 + 1)
            if let c = sample(p.x, p.y) { around.append(c) }
        }
        guard samples.count > 30, around.count > 16 else { return nil }
        let color = median(samples), background = median(around)
        guard contrast(color, background) > (recheck == nil ? 16 : 10) else { return nil }
        // Balls are plain; a patch of gravel or leaves is not.
        let unevenness = samples.map { mismatch($0, color) }.sorted()[samples.count * 3 / 4]
        let separation = around.map { mismatch($0, color) }.sorted()[around.count / 2]
        guard unevenness < (recheck == nil ? 0.5 : 0.7) * separation else { return nil }

        // White is judged loosely: a large coloured floor throws off the camera's white balance, and
        // indoor light is dim, but the pallino is still pale and brighter than what it lies on.
        let isSmall = Self.pallinoRange.contains(radius)
        let chroma = length(SIMD2(color.y - 128, color.z - 128))
        let isPale = chroma < (recheck?.isPallino == true ? 0.42 : 0.32) * color.x
        let isWhite = isPale && color.x > background.x + 8 && color.x > 45
        let isPallino = isSmall && isWhite
        if !isPallino {
            guard Self.ballRange.contains(radius) else { return nil }
            // LiDAR smooths away something as small as a pallino, so only bigger balls get this test.
            guard standsProud(circle.center, depth: depth, radius: radius, f, g) else { return nil }
        }

        return DetectedBall(position: ray(circle.center, f) * depth, radius: radius, color: color,
                            looksLikePallino: isPallino, score: score,
                            pixel: circle.center, pixelRadius: circle.radius, isRecheck: recheck != nil)
    }

    /// Uses LiDAR to reject flat things such as stains, leaves and court markings.
    private func standsProud(_ p: SIMD2<Float>, depth: Float, radius: Float,
                             _ f: DetectorFrame, _ g: Plane) -> Bool {
        // Small, distant balls cover too few LiDAR samples for this to be a fair test.
        let samplesAcross = 2 * radius / depth * f.focal.x * Float(f.depthWidth) / Float(f.width)
        guard samplesAcross > 8 else { return true }
        let u = Int((p.x + 0.5) * Float(f.depthWidth) / Float(f.width))
        let v = Int((p.y + 0.5) * Float(f.depthHeight) / Float(f.height))
        guard u >= 1, v >= 1, u < f.depthWidth - 1, v < f.depthHeight - 1 else { return true }
        var nearest = Float.infinity
        for dv in -1...1 {
            for du in -1...1 {
                let i = (v + dv) * f.depthWidth + u + du
                if f.depthConfidence[i] >= 1, f.depth[i] > 0.1 { nearest = min(nearest, f.depth[i]) }
            }
        }
        guard nearest.isFinite else { return true }
        let heightAboveGround = dot(g.normal, ray(p, f)) * nearest + g.height
        return heightAboveGround > 0.2 * radius
    }

    private func median(_ values: [SIMD3<Float>]) -> SIMD3<Float> {
        func mid(_ v: [Float]) -> Float { v.sorted()[v.count / 2] }
        return SIMD3(mid(values.map(\.x)), mid(values.map(\.y)), mid(values.map(\.z)))
    }

    private struct Circle {
        var center: SIMD2<Float>
        var radius: Float
        var inliers: Int
    }

    private func fitCircle(_ pts: [SIMD2<Float>], expected: Float) -> Circle? {
        let tolerance = max(0.7, expected * 0.07)
        func inliers(_ c: SIMD2<Float>, _ r: Float) -> [SIMD2<Float>] {
            pts.filter { abs(distance($0, c) - r) < tolerance }
        }
        var best: [SIMD2<Float>] = []
        let n = pts.count
        for i in 0..<60 {
            // Spread the three points around the outline so the circle is well determined.
            let a = pts[(i * 7) % n], b = pts[(i * 7 + n / 3 + i % 5) % n], c = pts[(i * 7 + 2 * n / 3 + i % 3) % n]
            guard let (center, r) = circumcircle(a, b, c), r > expected * 0.6, r < expected * 1.5 else { continue }
            let set = inliers(center, r)
            if set.count > best.count { best = set }
        }
        guard best.count >= 8 else { return nil }
        var result: Circle?
        for _ in 0..<3 {
            guard let (c, r) = leastSquaresCircle(best) else { break }
            let set = inliers(c, r)
            guard set.count >= 8 else { break }
            result = Circle(center: c, radius: r, inliers: set.count)
            best = set
        }
        return result
    }

    private func circumcircle(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> (SIMD2<Float>, Float)? {
        let p = b - a, q = c - a
        let d = 2 * (p.x * q.y - p.y * q.x)
        guard abs(d) > 1e-3 else { return nil }
        let pp = dot(p, p), qq = dot(q, q)
        let o = SIMD2((q.y * pp - p.y * qq) / d, (p.x * qq - q.x * pp) / d)
        return (a + o, length(o))
    }

    private func leastSquaresCircle(_ pts: [SIMD2<Float>]) -> (SIMD2<Float>, Float)? {
        let mean = pts.reduce(SIMD2<Float>(), +) / Float(pts.count)
        var m = simd_double3x3(0)
        var rhs = SIMD3<Double>()
        for p in pts {
            let q = SIMD2<Double>(p - mean)
            let row = SIMD3(q.x, q.y, 1)
            m += simd_double3x3(columns: (row * row.x, row * row.y, row))
            rhs += row * dot(q, q)
        }
        guard abs(m.determinant) > 1e-6 else { return nil }
        let s = m.inverse * rhs
        let r2 = s.z + (s.x * s.x + s.y * s.y) / 4
        guard r2 > 0 else { return nil }
        return (mean + SIMD2(Float(s.x / 2), Float(s.y / 2)), Float(r2.squareRoot()))
    }

    private func removeOverlaps(_ balls: [DetectedBall]) -> [DetectedBall] {
        // Big balls get a head start, so a glint on a ball does not become a pallino.
        func rank(_ b: DetectedBall) -> Float { b.score + (b.looksLikePallino ? 0 : 0.1) + (b.isRecheck ? 0.2 : 0) }
        var kept: [DetectedBall] = []
        for b in balls.sorted(by: { rank($0) > rank($1) }) {
            if !kept.contains(where: { distance($0.pixel, b.pixel) < 0.8 * max($0.pixelRadius, b.pixelRadius) }) {
                kept.append(b)
            }
        }
        return kept
    }
}
