import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Reference AIOrb / ThinkingOrb Engine
// Mathematical port of the 21st.dev `konsstepnov/ai-orb` procedural dot-orb engine.

enum AIOrbMode: String, CaseIterable, Identifiable, Sendable {
    case orbits     // working
    case globe      // searching
    case rubik      // solving
    case wave       // listening
    case web        // connecting
    case braid      // weaving
    case ribbon     // composing
    case ring       // breathing
    case morph      // shaping

    var id: String { rawValue }
}

enum AIOrbTone: String, Sendable {
    case primary
    case muted
    case attention
    case critical

    func resolvedColor(isDark: Bool) -> (r: Double, g: Double, b: Double)? {
        switch self {
        case .primary:
            // Monochrome crisp ink: pure white in dark mode, pure black in light mode (nil tint ramp)
            return nil
        case .muted:
            // Matches shadcn/tailwind --muted-foreground (oklch 70.8% dark / 55.6% light)
            return isDark ? (0.64, 0.64, 0.66) : (0.45, 0.45, 0.48)
        case .attention:
            // Matches --chart-5 / warning amber (oklch 76.9% .188 70.08)
            return isDark ? (0.98, 0.62, 0.16) : (0.85, 0.47, 0.02)
        case .critical:
            // Matches --destructive (oklch 70.4% .191 22.216 dark / 57.7% .245 27.325 light)
            return isDark ? (0.97, 0.44, 0.44) : (0.86, 0.18, 0.18)
        }
    }
}

enum AIOrbSizeBucket: Int, Sendable {
    case sm = 20
    case md = 32
    case lg = 64

    var defaultDotMultiplier: Double {
        switch self {
        case .lg: 1.0
        case .md: 1.15
        case .sm: 1.3
        }
    }

    static func nearest(for logicalSize: Double) -> AIOrbSizeBucket {
        if logicalSize <= 26 { return .sm }
        if logicalSize <= 48 { return .md }
        return .lg
    }
}

struct AIOrbDot: Sendable {
    var x: Double
    var y: Double
    var z: Double
    var r: Double
    var white: Double
    var a: Double = 1.0
}

struct AIOrbLine: Sendable {
    var x1: Double
    var y1: Double
    var x2: Double
    var y2: Double
    var white: Double
    var a: Double = 1.0
    var w: Double
}

struct AIOrbFrame: Sendable {
    var dots: [AIOrbDot]
    var lines: [AIOrbLine]
}

struct AIOrbOptions: Sendable {
    // Counts
    var latRings: Int?
    var lonDensity: Int?
    var rings: Int?
    var lanes: Int?
    var segs: Int?
    var orbitN: Int?
    var ghostN: Int?
    var nodeN: Int?
    var strandN: Int?
    var signals: Int?
    var moveCount: Int?
    var particles: Int?
    var turns: Int?
    var iconD: Double?

    // Radii / visuals
    var rBase: Double?
    var rDepth: Double?
    var rBoost: Double?
    var rActive: Double?
    var rDot: Double?
    var ghostR: Double?
    var ghostA: Double?
    var partR: Double?
    var partRDepth: Double?
    var nodeR: Double?
    var nodeRDepth: Double?
    var lineW: Double?
    var thr: Double?
    var inkFar: Double?
    var inkSpan: Double?
    var rsPow: Double?
    var rMin: Double?

    // Extras
    var scanMul: Double?
    var dimBase: Double?
    var spin: Double?
    var bandMul: Double?
    var wobMul: Double?
    var faceOn: Double?
    var spread: Double?
    var shape: Int?
}

struct AIOrbResolvedPreset: Sendable {
    let mode: AIOrbMode
    let speed: Double
    let opts: AIOrbOptions
}

enum AIOrbEngine {
    // MARK: Base options (Lw in bundle)
    private static func baseOptions(for mode: AIOrbMode) -> AIOrbOptions {
        switch mode {
        case .globe:
            return AIOrbOptions(
                latRings: 17, lonDensity: 44,
                rBase: 0.6, rDepth: 1.7, rBoost: 1.0,
                inkFar: 0.62, inkSpan: 0.54, rsPow: 0.6, rMin: 0.3
            )
        case .orbits:
            return AIOrbOptions(
                orbitN: 12, ghostN: 40, particles: 3,
                ghostR: 0.9, ghostA: 0.5, partR: 1.2, partRDepth: 1.6,
                rsPow: 0.6, rMin: 0.3
            )
        case .rubik:
            return AIOrbOptions(
                latRings: 15, lonDensity: 40, moveCount: 14,
                rBase: 0.6, rDepth: 1.7, rActive: 0.3,
                inkFar: 0.62, inkSpan: 0.54, rsPow: 0.6, rMin: 0.3
            )
        case .wave:
            return AIOrbOptions(
                lonDensity: 40, rings: 15,
                rBase: 0.6, rDepth: 1.7, rsPow: 0.6, rMin: 0.3
            )
        case .web:
            return AIOrbOptions(
                nodeN: 30, signals: 5,
                nodeR: 1.4, nodeRDepth: 1.8, lineW: 0.8, thr: 0.72,
                rsPow: 0.6, rMin: 0.3
            )
        case .braid:
            return AIOrbOptions(
                ghostN: 150, strandN: 52, turns: 3,
                rBase: 1.2, rDepth: 1.8, rsPow: 0.6, rMin: 0.3
            )
        case .ribbon:
            return AIOrbOptions(
                lanes: 5, segs: 88, ghostN: 150,
                rBase: 1.1, rDepth: 1.7, rsPow: 0.6, rMin: 0.3
            )
        case .ring:
            return AIOrbOptions(
                lanes: 5, segs: 88, ghostN: 0,
                rBase: 1.1, rDepth: 1.7, rsPow: 0.6, rMin: 0.3,
                faceOn: 1.0
            )
        case .morph:
            return AIOrbOptions(
                iconD: 1.0, rDot: 0.021, rMin: 0.25
            )
        }
    }

    private struct Tuning {
        let speed: Double
        let count: Double
        let size: Double
        var scanMul: Double?
        var dimBase: Double?
        var spin: Double?
        var bandMul: Double?
        var wobMul: Double?
        var spread: Double?
    }

    // MARK: Exact tuned preset table (t3 in bundle)
    private static func tuning(for mode: AIOrbMode, bucket: AIOrbSizeBucket) -> Tuning {
        switch (mode, bucket) {
        case (.orbits, .lg): return Tuning(speed: 1.885, count: 1.0, size: 1.0)
        case (.orbits, .md): return Tuning(speed: 2.9072, count: 0.4251, size: 1.6849)
        case (.orbits, .sm): return Tuning(speed: 3.9, count: 0.238, size: 2.4)

        case (.globe, .lg): return Tuning(speed: 2.015, count: 0.42, size: 1.15, scanMul: 4.08, dimBase: 0.45)
        case (.globe, .md): return Tuning(speed: 2.3803, count: 0.1839, size: 1.4769, scanMul: 4.2301, dimBase: 0.45)
        case (.globe, .sm): return Tuning(speed: 2.665, count: 0.105, size: 1.75, scanMul: 4.335, dimBase: 0.45)

        case (.rubik, .lg): return Tuning(speed: 1.82, count: 0.35, size: 1.05)
        case (.rubik, .md): return Tuning(speed: 1.8964, count: 0.1537, size: 1.4951)
        case (.rubik, .sm): return Tuning(speed: 1.95, count: 0.088, size: 1.9)

        case (.wave, .lg): return Tuning(speed: 4.388, count: 0.341, size: 1.0)
        case (.wave, .md): return Tuning(speed: 4.1512, count: 0.169, size: 1.3232)
        case (.wave, .sm): return Tuning(speed: 3.998, count: 0.105, size: 1.6)

        case (.web, .lg): return Tuning(speed: 3.315, count: 1.35, size: 0.95)
        case (.web, .md): return Tuning(speed: 5.0104, count: 0.4942, size: 1.2571)
        case (.web, .sm): return Tuning(speed: 6.63, count: 0.25, size: 1.52)

        case (.braid, .lg): return Tuning(speed: 1.625, count: 0.5, size: 1.0)
        case (.braid, .md): return Tuning(speed: 2.2234, count: 0.2056, size: 1.2011)
        case (.braid, .sm): return Tuning(speed: 2.75, count: 0.1125, size: 1.36)

        case (.ribbon, .lg): return Tuning(speed: 2.34, count: 0.25, size: 0.85, spin: 0, bandMul: 3.9, wobMul: 1.0)
        case (.ribbon, .md): return Tuning(speed: 2.7776, count: 0.0969, size: 0.9766, spin: 0, bandMul: 4.49, wobMul: 1.0)
        case (.ribbon, .sm): return Tuning(speed: 3.12, count: 0.051, size: 1.073, spin: 0, bandMul: 4.94, wobMul: 1.0)

        case (.ring, .lg): return Tuning(speed: 3.24, count: 0.25, size: 0.956, spin: 0, bandMul: 3.627, wobMul: 0.368)
        case (.ring, .md): return Tuning(speed: 3.5517, count: 0.0678, size: 1.31, spin: 0, bandMul: 3.8265, wobMul: 0.4751)
        case (.ring, .sm): return Tuning(speed: 3.78, count: 0.028, size: 1.622, spin: 0, bandMul: 3.968, wobMul: 0.565)

        case (.morph, .lg): return Tuning(speed: 2.405, count: 0.702, size: 0.395, spread: 1.45)
        case (.morph, .md): return Tuning(speed: 2.2057, count: 0.5937, size: 0.6916, spread: 1.45)
        case (.morph, .sm): return Tuning(speed: 2.08, count: 0.53, size: 1.011, spread: 1.45)
        }
    }

    static func resolvePreset(
        mode: AIOrbMode,
        bucket: AIOrbSizeBucket,
        dotSizeMultiplier: Double = 1.0
    ) -> AIOrbResolvedPreset {
        let t = tuning(for: mode, bucket: bucket)
        var opts = baseOptions(for: mode)

        if t.count != 1.0 {
            opts = scaleCounts(opts, factor: t.count)
        }
        if t.size != 1.0 {
            opts = scaleRadii(opts, factor: t.size)
        }
        if dotSizeMultiplier != 1.0 {
            opts = scaleRadii(opts, factor: max(0.1, dotSizeMultiplier))
        }
        if let v = t.scanMul { opts.scanMul = v }
        if let v = t.dimBase { opts.dimBase = v }
        if let v = t.spin { opts.spin = v }
        if let v = t.bandMul { opts.bandMul = v }
        if let v = t.wobMul { opts.wobMul = v }
        if let v = t.spread { opts.spread = v }

        return AIOrbResolvedPreset(mode: mode, speed: t.speed, opts: opts)
    }

    // Matches `ib` (scaleCounts)
    private static func scaleCounts(_ o: AIOrbOptions, factor: Double) -> AIOrbOptions {
        var out = o
        let sf = sqrt(factor)
        if let a = out.latRings, let b = out.lonDensity {
            out.latRings = max(2, jsRound(Double(a) * sf))
            out.lonDensity = max(2, jsRound(Double(b) * sf))
        } else if let a = out.rings, let b = out.lonDensity {
            out.rings = max(2, jsRound(Double(a) * sf))
            out.lonDensity = max(2, jsRound(Double(b) * sf))
        } else if let a = out.lanes, let b = out.segs {
            out.lanes = max(2, jsRound(Double(a) * sf))
            out.segs = max(2, jsRound(Double(b) * sf))
        }

        if let v = out.orbitN, v != 0 { out.orbitN = max(1, jsRound(Double(v) * factor)) }
        if let v = out.ghostN, v != 0 { out.ghostN = max(1, jsRound(Double(v) * factor)) }
        if let v = out.nodeN, v != 0 { out.nodeN = max(1, jsRound(Double(v) * factor)) }
        if let v = out.strandN, v != 0 { out.strandN = max(1, jsRound(Double(v) * factor)) }
        if let v = out.signals, v != 0 { out.signals = max(1, jsRound(Double(v) * factor)) }
        if let v = out.iconD { out.iconD = max(0.02, v * factor) }
        return out
    }

    // Matches `ab` (scaleRadii)
    private static func scaleRadii(_ o: AIOrbOptions, factor: Double) -> AIOrbOptions {
        var out = o
        out.rBase = out.rBase.map { $0 * factor }
        out.rDepth = out.rDepth.map { $0 * factor }
        out.rActive = out.rActive.map { $0 * factor }
        out.rDot = out.rDot.map { $0 * factor }
        out.ghostR = out.ghostR.map { $0 * factor }
        out.partR = out.partR.map { $0 * factor }
        out.partRDepth = out.partRDepth.map { $0 * factor }
        out.nodeR = out.nodeR.map { $0 * factor }
        out.nodeRDepth = out.nodeRDepth.map { $0 * factor }
        return out
    }

    // MARK: Math helpers
    @inline(__always) private static func jsRound(_ x: Double) -> Int {
        Int(floor(x + 0.5))
    }

    @inline(__always) private static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }

    @inline(__always) private static func frac(_ x: Double) -> Double {
        x - floor(x)
    }

    @inline(__always) private static func hashD(_ a: Double, _ b: Double) -> Double {
        frac(sin(a * 12.9898 + b * 78.233) * 43758.5453)
    }

    @inline(__always) private static func vnoise(_ x: Double, _ y: Double) -> Double {
        let ix = floor(x)
        let iy = floor(y)
        var fx = x - ix
        var fy = y - iy
        fx = fx * fx * (3 - 2 * fx)
        fy = fy * fy * (3 - 2 * fy)
        let m = hashD(ix, iy)
        let d = hashD(ix + 1, iy)
        let p = hashD(ix, iy + 1)
        let g = hashD(ix + 1, iy + 1)
        return m + (d - m) * fx + (p - m) * fy + (m - d - p + g) * fx * fy
    }

    @inline(__always) private static func fibDir(_ i: Int, _ n: Int) -> (Double, Double, Double) {
        let golden = Double.pi * (3 - sqrt(5))
        let y = 1 - 2 * (Double(i) + 0.5) / Double(n)
        let r = sqrt(max(0, 1 - y * y))
        let theta = Double(i) * golden
        return (r * cos(theta), y, r * sin(theta))
    }

    @inline(__always) private static func angleDelta(_ a: Double, _ b: Double) -> Double {
        atan2(sin(a - b), cos(a - b))
    }

    @inline(__always) private static func smoothE(_ t: Double) -> Double {
        t * t * (3 - 2 * t)
    }

    @inline(__always) private static func radiusScale(_ size: Double, _ powExp: Double) -> Double {
        pow(size / 300.0, powExp)
    }

    @inline(__always) private static func posMod(_ a: Double, _ m: Double) -> Double {
        let r = a.truncatingRemainder(dividingBy: m)
        return r < 0 ? r + m : r
    }

    private struct Proj {
        let sp: Double, cp: Double, sy: Double, cy: Double
        let ox: Double, oy: Double, scale: Double

        init(yaw: Double, pitch: Double, ox: Double, oy: Double, scale: Double) {
            sp = sin(pitch)
            cp = cos(pitch)
            sy = sin(yaw)
            cy = cos(yaw)
            self.ox = ox
            self.oy = oy
            self.scale = scale
        }

        @inline(__always) func callAsFunction(_ x: Double, _ y: Double, _ z: Double) -> (Double, Double, Double) {
            let x1 = x * cy + z * sy
            let z1 = -x * sy + z * cy
            let y2 = y * cp - z1 * sp
            let z2 = y * sp + z1 * cp
            return (ox + x1 * scale, oy - y2 * scale, z2)
        }
    }

    private static func finalizeFrame(_ dots: [AIOrbDot], _ lines: [AIOrbLine] = [], rMin: Double = 0.3) -> AIOrbFrame {
        var outDots: [AIOrbDot] = []
        outDots.reserveCapacity(dots.count)
        for var d in dots {
            if d.a < 0.02 { continue }
            d.r = max(rMin, d.r)
            outDots.append(d)
        }
        outDots.sort { $0.z < $1.z }
        let outLines = lines.isEmpty ? [] : lines.filter { $0.a >= 0.02 }
        return AIOrbFrame(dots: outDots, lines: outLines)
    }

    // MARK: Frame dispatcher
    static func frame(
        mode: AIOrbMode,
        size: Double,
        time t: Double,
        opts o: AIOrbOptions,
        audioLevel: Double = 0
    ) -> AIOrbFrame {
        switch mode {
        case .orbits: return frameOrbits(size, t, o)
        case .globe: return frameGlobe(size, t, o)
        case .rubik: return frameRubik(size, t, o)
        case .wave: return frameWave(size, t, o, audioLevel: audioLevel)
        case .web: return frameWeb(size, t, o)
        case .braid: return frameBraid(size, t, o)
        case .ribbon: return frameRibbon(size, t, o)
        case .ring: return frameRibbon(size, t, o)
        case .morph: return frameMorph(size, t, o)
        }
    }

    // MARK: 1. Orbits (`working` / thinking)
    private static func frameOrbits(_ size: Double, _ t: Double, _ o: AIOrbOptions) -> AIOrbFrame {
        let cx = size / 2, cy = size / 2, h = size / 2 * 0.82
        let proj = Proj(yaw: t * 0.12, pitch: 0.3, ox: cx, oy: cy, scale: 1)
        let d = radiusScale(size, o.rsPow ?? 0.6)
        var dots: [AIOrbDot] = []

        let orbitN = o.orbitN ?? 12
        let ghostN = o.ghostN ?? 40
        let particles = o.particles ?? 3
        let ghostR = o.ghostR ?? 0.9
        let ghostA = o.ghostA ?? 0.5
        let partR = o.partR ?? 1.2
        let partRDepth = o.partRDepth ?? 1.6

        for x in 0..<orbitN {
            let xd = Double(x)
            let m = hashD(xd, 1.7)
            let e = hashD(xd, 5.2)
            let ov = hashD(xd, 8.9)
            let r = h * (0.45 + 0.52 * m)
            let phi = m * 2 * .pi
            let theta = acos(2 * e - 1)
            let nx = sin(theta) * cos(phi)
            let ny = cos(theta)
            let nz = sin(theta) * sin(phi)

            var ux = -ny, uy = nx
            let uz = 0.0
            let uLen = max(1e-6, sqrt(ux * ux + uy * uy))
            ux /= uLen
            uy /= uLen

            let vx = ny * uz - nz * uy
            let vy = nz * ux - nx * uz
            let vz = nx * uy - ny * ux

            let omega = (0.25 + 0.55 * ov) * (ov > 0.5 ? 1 : -1)

            for c in 0..<ghostN {
                let ang = Double(c) / Double(ghostN) * 2 * .pi
                let ca = cos(ang), sa = sin(ang)
                let (px, py, pz) = proj(
                    (ux * ca + vx * sa) * r,
                    (uy * ca + vy * sa) * r,
                    (uz * ca + vz * sa) * r
                )
                let zn = (pz / r + 1) / 2
                dots.append(AIOrbDot(x: px, y: py, z: pz, r: ghostR * d, white: 0.72, a: ghostA * (0.4 + 0.6 * zn)))
            }

            for c in 0..<particles {
                let ang = t * omega + Double(c) / Double(particles) * 2 * .pi + e * 6
                let ca = cos(ang), sa = sin(ang)
                let (px, py, pz) = proj(
                    (ux * ca + vx * sa) * r,
                    (uy * ca + vy * sa) * r,
                    (uz * ca + vz * sa) * r
                )
                let zn = (pz / r + 1) / 2
                dots.append(AIOrbDot(x: px, y: py, z: pz, r: (partR + partRDepth * zn) * d, white: 0.3 - 0.22 * zn))
            }
        }
        return finalizeFrame(dots, rMin: o.rMin ?? 0.3)
    }

    // MARK: 2. Globe (`searching` / tool-call)
    private static func frameGlobe(_ size: Double, _ t: Double, _ o: AIOrbOptions) -> AIOrbFrame {
        let cx = size / 2, cy = size / 2, h = size / 2 * 0.82
        let pitch = 0.4 + 0.06 * sin(t * 0.35)
        let proj = Proj(yaw: t * 0.5, pitch: pitch, ox: cx, oy: cy, scale: h)
        let scan = t * (0.5 + (1.7 - 0.5) * (o.scanMul ?? 1.0))
        let d = radiusScale(size, o.rsPow ?? 0.6)
        let dimBase = o.dimBase ?? 1.0
        let latRings = o.latRings ?? 17
        let lonDensity = o.lonDensity ?? 44
        let rBase = o.rBase ?? 0.6
        let rDepth = o.rDepth ?? 1.7
        let rBoost = o.rBoost ?? 1.0
        let inkFar = o.inkFar ?? 0.62
        let inkSpan = o.inkSpan ?? 0.54

        var dots: [AIOrbDot] = []
        for i in 0...latRings {
            let lat = -.pi / 2 + Double(i) / Double(latRings) * .pi
            let cl = cos(lat), sl = sin(lat)
            let count = max(1, jsRound(abs(cl) * Double(lonDensity)))
            for j in 0..<count {
                let lon = Double(j) / Double(count) * 2 * .pi
                let (px, py, pz) = proj(cl * cos(lon), sl, cl * sin(lon))
                let zn = (pz + 1) / 2
                let delta = angleDelta(lon + t * 0.5, scan)
                let glow = exp(-(delta * delta) / 0.18) * max(0, pz)
                dots.append(
                    AIOrbDot(
                        x: px, y: py, z: pz,
                        r: (rBase + rDepth * zn + rBoost * glow) * d,
                        white: inkFar - inkSpan * zn,
                        a: dimBase + (1 - dimBase) * min(1, glow)
                    )
                )
            }
        }
        return finalizeFrame(dots, rMin: o.rMin ?? 0.3)
    }

    // MARK: 3. Rubik (`solving` / reasoning)
    private struct RubikMove {
        let axis: Int
        let lo: Double
        let hi: Double
        let ang: Double
    }

    private static func makeRubikMoves(_ count: Int) -> [RubikMove] {
        var moves: [RubikMove] = []
        moves.reserveCapacity(count)
        for i in 0..<count {
            let id = Double(i)
            let axis = min(2, Int(floor(hashD(id, 2.3) * 3)))
            let lo = -1.0 + 0.5 * Double(min(3, Int(floor(hashD(id, 5.9) * 4))))
            let sign: Double = hashD(id, 7.7) < 0.5 ? 1 : -1
            moves.append(RubikMove(axis: axis, lo: lo, hi: lo + 0.5, ang: sign * .pi / 2))
        }
        return moves
    }

    private static func solveCycle(_ t: Double, moveCount: Int, moveDur: Double, hold: Double) -> ([Double], Int) {
        let cycle = 2 * Double(moveCount) * moveDur + hold
        let local = posMod(t, cycle)
        var amounts = [Double](repeating: 0, count: moveCount)
        var active = -1
        if local < 2 * Double(moveCount) * moveDur {
            let idx = Int(floor(local / moveDur))
            let g = (local - Double(idx) * moveDur) / moveDur
            let ease = 1 - pow(1 - min(1, g / 0.7), 3)
            if idx < moveCount {
                for k in 0..<idx { amounts[k] = 1 }
                amounts[idx] = ease
                active = idx
            } else {
                let rev = 2 * moveCount - 1 - idx
                for k in 0..<rev { amounts[k] = 1 }
                amounts[rev] = 1 - ease
                active = rev
            }
        }
        return (amounts, active)
    }

    private static func applyRubikMoves(
        _ p: (Double, Double, Double),
        moves: [RubikMove],
        amounts: [Double],
        active: Int
    ) -> (Double, Double, Double, Bool) {
        var (x, y, z) = p
        var isActive = false
        for i in 0..<moves.count {
            let amt = amounts[i]
            if amt <= 0 { continue }
            let mv = moves[i]
            let coord = mv.axis == 0 ? x : (mv.axis == 1 ? y : z)
            if coord < mv.lo || coord >= mv.hi { continue }
            if i == active { isActive = true }
            let ang = mv.ang * amt
            let c = cos(ang), s = sin(ang)
            if mv.axis == 0 {
                let ny = y * c - z * s
                z = y * s + z * c
                y = ny
            } else if mv.axis == 1 {
                let nx = x * c + z * s
                z = -x * s + z * c
                x = nx
            } else {
                let nx = x * c - y * s
                y = x * s + y * c
                x = nx
            }
        }
        return (x, y, z, isActive)
    }

    private static func frameRubik(_ size: Double, _ t: Double, _ o: AIOrbOptions) -> AIOrbFrame {
        let cx = size / 2, cy = size / 2, h = size / 2 * 0.82
        let proj = Proj(yaw: t * 0.55, pitch: 0.35 + 0.1 * sin(t * 0.9), ox: cx, oy: cy, scale: h)
        let d = radiusScale(size, o.rsPow ?? 0.6)
        let moveCount = o.moveCount ?? 14
        let moves = makeRubikMoves(moveCount)
        let (amounts, active) = solveCycle(t, moveCount: moveCount, moveDur: 0.42, hold: 1.2)
        let latRings = o.latRings ?? 15
        let lonDensity = o.lonDensity ?? 40
        let rBase = o.rBase ?? 0.6
        let rDepth = o.rDepth ?? 1.7
        let rActive = o.rActive ?? 0.3
        let inkFar = o.inkFar ?? 0.62
        let inkSpan = o.inkSpan ?? 0.54

        var dots: [AIOrbDot] = []
        for i in 0...latRings {
            let lat = -.pi / 2 + Double(i) / Double(latRings) * .pi
            let cl = cos(lat), sl = sin(lat)
            let count = max(1, jsRound(abs(cl) * Double(lonDensity)))
            for j in 0..<count {
                let lon = Double(j) / Double(count) * 2 * .pi
                let (mx, my, mz, isAct) = applyRubikMoves(
                    (cl * cos(lon), sl, cl * sin(lon)),
                    moves: moves, amounts: amounts, active: active
                )
                let (px, py, pz) = proj(mx, my, mz)
                let zn = (pz + 1) / 2
                dots.append(
                    AIOrbDot(
                        x: px, y: py, z: pz,
                        r: (rBase + rDepth * zn + (isAct ? rActive : 0)) * d,
                        white: inkFar - inkSpan * zn - (isAct ? 0.14 : 0)
                    )
                )
            }
        }
        return finalizeFrame(dots, rMin: o.rMin ?? 0.3)
    }

    // MARK: 4. Wave (`listening`)
    private static func frameWave(_ size: Double, _ t: Double, _ o: AIOrbOptions, audioLevel: Double) -> AIOrbFrame {
        let cx = size / 2, cy = size / 2, h = size / 2 * 0.874
        let proj = Proj(yaw: t * 0.18, pitch: 0.38, ox: cx, oy: cy, scale: 1)
        let d = radiusScale(size, o.rsPow ?? 0.6)
        let rings = o.rings ?? 15
        let lonDensity = o.lonDensity ?? 40
        let rBase = o.rBase ?? 0.6
        let rDepth = o.rDepth ?? 1.7
        // Preserves exact reference look at rest (audioLevel == 0); subtly lifts wave amplitude when speaking.
        let amp = 0.105 + min(0.06, max(0, audioLevel) * 0.06)

        var dots: [AIOrbDot] = []
        for s in 0...rings {
            let lat = -.pi / 2 + Double(s) / Double(rings) * .pi
            let cl = cos(lat), sl = sin(lat)
            let w = 0.62 * sin(t * 2.1 - Double(s) * 0.52) + 0.38 * sin(t * 1.27 + Double(s) * 0.83)
            let r = h * (0.88 + amp * w)
            let count = max(1, jsRound(abs(cl) * Double(lonDensity)))
            for j in 0..<count {
                let lon = Double(j) / Double(count) * 2 * .pi
                let (px, py, pz) = proj(cl * cos(lon) * r, sl * r, cl * sin(lon) * r)
                let zn = (pz / h + 1) / 2
                let crest = max(0, w)
                dots.append(
                    AIOrbDot(
                        x: px, y: py, z: pz,
                        r: (rBase + rDepth * zn) * (1 + 0.4 * crest) * d,
                        white: 0.66 - 0.56 * zn - 0.1 * crest
                    )
                )
            }
        }
        return finalizeFrame(dots, rMin: o.rMin ?? 0.3)
    }

    // MARK: 5. Web (`connecting` / tool-result)
    private static func frameWeb(_ size: Double, _ t: Double, _ o: AIOrbOptions) -> AIOrbFrame {
        let cx = size / 2, cy = size / 2
        let h = size / 2 * 0.8 * (o.spread ?? 1.0)
        let proj = Proj(yaw: t * 0.12, pitch: 0.32, ox: cx, oy: cy, scale: h)
        let d = radiusScale(size, o.rsPow ?? 0.6)
        let nodeN = o.nodeN ?? 30
        let thr = o.thr ?? 0.72
        let nodeR = o.nodeR ?? 1.4
        let nodeRDepth = o.nodeRDepth ?? 1.8
        let lineW = max(0.6, (o.lineW ?? 0.8) * d)

        var nodes: [(Double, Double, Double)] = []
        nodes.reserveCapacity(nodeN)
        for i in 0..<nodeN {
            let id = Double(i)
            let f = fibDir(i, nodeN)
            let x = f.0 + 0.3 * (vnoise(id * 0.31 + 9, t * 0.24) - 0.5) * 2
            let y = f.1 + 0.3 * (vnoise(id * 0.53 + 27, t * 0.21) - 0.5) * 2
            let z = f.2 + 0.3 * (vnoise(id * 0.77 + 55, t * 0.27) - 0.5) * 2
            let len = sqrt(x * x + y * y + z * z)
            nodes.append((x / len, y / len, z / len))
        }

        var projected: [(Double, Double, Double)] = []
        projected.reserveCapacity(nodeN)
        for n in nodes {
            projected.append(proj(n.0, n.1, n.2))
        }

        var lines: [AIOrbLine] = []
        for i in 0..<nodeN {
            for j in (i + 1)..<nodeN {
                let dx = nodes[i].0 - nodes[j].0
                let dy = nodes[i].1 - nodes[j].1
                let dz = nodes[i].2 - nodes[j].2
                let dist = sqrt(dx * dx + dy * dy + dz * dz)
                if dist >= thr { continue }
                let p1 = projected[i]
                let p2 = projected[j]
                let zn = ((p1.2 + p2.2) / 2 + 1) / 2
                lines.append(
                    AIOrbLine(
                        x1: p1.0, y1: p1.1,
                        x2: p2.0, y2: p2.1,
                        white: 0.42,
                        a: (1 - dist / thr) * (0.3 + 0.55 * zn),
                        w: lineW
                    )
                )
            }
        }

        var dots: [AIOrbDot] = []
        for i in 0..<nodeN {
            let p = projected[i]
            let zn = (p.2 + 1) / 2
            let pulse = 1 + 0.25 * sin(t * 1.4 + Double(i) * 2.7)
            dots.append(
                AIOrbDot(x: p.0, y: p.1, z: p.2, r: (nodeR + nodeRDepth * zn) * pulse * d, white: 0.55 - 0.45 * zn)
            )
        }

        let signals = o.signals ?? 5
        for s in 0..<signals {
            let sd = Double(s)
            let phase = t * 0.55 + sd * 7.31
            let nIdx = floor(phase)
            let a = Int(floor(hashD(nIdx, sd * 3.1 + 1.7) * Double(nodeN)))
            let b = Int(floor(hashD(nIdx, sd * 5.7 + 4.2) * Double(nodeN)))
            if a == b || a >= nodeN || b >= nodeN { continue }
            let q = frac(phase)
            let lx = lerp(nodes[a].0, nodes[b].0, q)
            let ly = lerp(nodes[a].1, nodes[b].1, q)
            let lz = lerp(nodes[a].2, nodes[b].2, q)
            let len = max(1e-6, sqrt(lx * lx + ly * ly + lz * lz))
            let (px, py, pz) = proj(lx / len, ly / len, lz / len)
            let zn = (pz + 1) / 2
            dots.append(
                AIOrbDot(x: px, y: py, z: pz, r: (nodeR * 1.5 + nodeRDepth * zn) * d, white: 0.05, a: 0.5 + 0.5 * zn)
            )
        }

        return finalizeFrame(dots, lines, rMin: o.rMin ?? 0.3)
    }

    // MARK: 6. Braid (`weaving`)
    private static func frameBraid(_ size: Double, _ t: Double, _ o: AIOrbOptions) -> AIOrbFrame {
        let cx = size / 2, cy = size / 2, h = size / 2 * 0.76
        let proj = Proj(yaw: t * 0.4, pitch: 0.3, ox: cx, oy: cy, scale: 1)
        let d = radiusScale(size, o.rsPow ?? 0.6)
        var dots: [AIOrbDot] = []

        let ghostN = o.ghostN ?? 150
        for i in 0..<ghostN {
            let f = fibDir(i, ghostN)
            let (px, py, pz) = proj(f.0 * h, f.1 * h, f.2 * h)
            let zn = (pz / h + 1) / 2
            dots.append(AIOrbDot(x: px, y: py, z: pz, r: 0.8 * d, white: 0.78, a: 0.1 + 0.22 * zn))
        }

        let strandN = o.strandN ?? 52
        let turns = Double(o.turns ?? 3)
        let rBase = o.rBase ?? 1.2
        let rDepth = o.rDepth ?? 1.8

        for s in 0..<3 {
            let offset = Double(s) / 3.0 * 2 * .pi
            for e in 0..<strandN {
                let u = (frac(Double(e) / Double(strandN) + t * 0.045) * 2 - 1) * 0.96
                let rad = sqrt(max(0, 1 - u * u))
                let fade = min(1, (1 - abs(u)) / 0.1)
                let ang = u * .pi * turns + offset
                let mod = 1 + 0.075 * sin(u * .pi * turns * 2 + offset * 2 + t * 0.8)
                let q = rad * h * mod
                let (px, py, pz) = proj(cos(ang) * q, u * h * mod, sin(ang) * q)
                let zn = (pz / h + 1) / 2
                dots.append(
                    AIOrbDot(
                        x: px, y: py, z: pz,
                        r: (rBase + rDepth * zn) * d,
                        white: 0.55 - 0.45 * zn,
                        a: fade * (0.45 + 0.55 * zn)
                    )
                )
            }
        }
        return finalizeFrame(dots, rMin: o.rMin ?? 0.3)
    }

    // MARK: 7 & 8. Ribbon (`composing` / speaking) & Ring (`breathing` / idle)
    private static func frameRibbon(_ size: Double, _ t: Double, _ o: AIOrbOptions) -> AIOrbFrame {
        let cx = size / 2, cy = size / 2, h = size / 2 * 0.78
        let spin = o.spin ?? 1.0
        let tilt = 0.3
        let proj = Proj(yaw: t * 0.1 * spin, pitch: tilt, ox: cx, oy: cy, scale: 1)
        let d = radiusScale(size, o.rsPow ?? 0.6)
        let faceOn = (o.faceOn ?? 0) != 0
        var dots: [AIOrbDot] = []

        let ghostN = o.ghostN ?? 150
        for i in 0..<ghostN {
            let f = fibDir(i, ghostN)
            let (px, py, pz) = proj(f.0 * h, f.1 * h, f.2 * h)
            let zn = (pz / h + 1) / 2
            dots.append(AIOrbDot(x: px, y: py, z: pz, r: 0.8 * d, white: 0.78, a: 0.1 + 0.22 * zn))
        }

        let xAng = t * 0.24 * spin
        let mAng = faceOn ? -tilt : 0.55 + 0.3 * sin(t * 0.18) * spin
        let ex = cos(xAng), ey = 0.0, ez = sin(xAng)
        let nx = -ez * sin(mAng), ny = cos(mAng), nz = ex * sin(mAng)
        let qx = ey * nz - ez * ny
        let qy = ez * nx - ex * nz
        let qz = ex * ny - ey * nx

        let wobMul = o.wobMul ?? 1.0
        let W = 0.23 * wobMul
        let zRad = faceOn ? h / (1 + 0.85 * W) : h
        let lanes = o.lanes ?? 5
        let segs = o.segs ?? 88
        let nt = max(1, jsRound(Double(lanes) * (o.bandMul ?? 1.0)))
        let rBase = o.rBase ?? 1.1
        let rDepth = o.rDepth ?? 1.7

        for lane in 0..<nt {
            let lOff = (Double(lane) - Double(nt - 1) / 2.0) * 0.075
            let lNorm = abs(Double(lane) - Double(nt - 1) / 2.0) / max(1.0, Double(nt - 1) / 2.0)
            for seg in 0..<segs {
                let c = Double(seg) / Double(segs) * 2 * .pi
                let pWob = (0.16 * sin(c * 3 - t * 1.7 + Double(lane) * 0.22) + 0.07 * sin(c * 5 + t * 1.1)) * wobMul
                let H = faceOn ? 1 + pWob : 1
                let at = faceOn ? lOff : lOff + pWob
                let cc = cos(c), sc = sin(c)
                let vx = ex * cc + nx * sc + qx * at
                let vy = ey * cc + ny * sc + qy * at
                let vz = ez * cc + nz * sc + qz * at
                let len = sqrt(vx * vx + vy * vy + vz * vz)
                let et = zRad * H
                let (px, py, pz) = proj(vx / len * et, vy / len * et, vz / len * et)
                let zn = (pz / h + 1) / 2
                dots.append(
                    AIOrbDot(
                        x: px, y: py, z: pz,
                        r: (rBase + rDepth * zn) * (1 - 0.25 * lNorm) * d,
                        white: 0.52 - 0.44 * zn + 0.18 * lNorm,
                        a: 0.4 + 0.6 * zn
                    )
                )
            }
        }
        return finalizeFrame(dots, rMin: o.rMin ?? 0.3)
    }

    // MARK: 9. Morph (`shaping` / waiting-approval)
    private static func polyPath(_ points: [(Double, Double)]) -> (Double) -> (Double, Double) {
        let n = points.count
        var lens: [Double] = []
        lens.reserveCapacity(n)
        var total = 0.0
        for i in 0..<n {
            let a = points[i]
            let b = points[(i + 1) % n]
            let len = hypot(b.0 - a.0, b.1 - a.1)
            lens.append(len)
            total += len
        }
        return { t in
            let target = t * total
            var acc = 0.0
            var idx = 0
            while idx < n - 1 && acc + lens[idx] < target {
                acc += lens[idx]
                idx += 1
            }
            let a = points[idx]
            let b = points[(idx + 1) % n]
            let segLen = lens[idx]
            let u = segLen > 0 ? min(1, (target - acc) / segLen) : 0
            return (a.0 + (b.0 - a.0) * u, a.1 + (b.1 - a.1) * u)
        }
    }

    private static let morphShapes: [(Double) -> (Double, Double)] = [
        // Circle
        { t in
            let a = -.pi / 2 + t * 2 * .pi
            return (cos(a) * 0.24, sin(a) * 0.24)
        },
        // Triangle
        polyPath([(0, -0.26), (0.24, 0.16), (-0.24, 0.16)]),
        // Square
        polyPath([(0, -0.2), (0.2, -0.2), (0.2, 0.2), (-0.2, 0.2), (-0.2, -0.2)])
    ]

    private static func frameMorph(_ size: Double, _ t: Double, _ o: AIOrbOptions) -> AIOrbFrame {
        let holdDur = 1.4
        let morphDur = 0.9
        let stepDur = holdDur + morphDur
        let shapeCount = morphShapes.count
        let cycle = posMod(t, stepDur * Double(shapeCount))

        let forcedShape: Int
        if let s = o.shape, s >= 0, s < shapeCount {
            forcedShape = s
        } else {
            forcedShape = -1
        }

        let fromIdx = forcedShape >= 0 ? forcedShape : Int(floor(cycle / stepDur))
        let localT = forcedShape >= 0 ? posMod(t, stepDur) : cycle - Double(fromIdx) * stepDur
        let blend = forcedShape >= 0 ? 0.0 : (localT > holdDur ? smoothE((localT - holdDur) / morphDur) : 0.0)
        let spread = o.spread ?? 1.0
        let fnA = morphShapes[fromIdx]
        let fnB = forcedShape >= 0 ? fnA : morphShapes[(fromIdx + 1) % shapeCount]

        let sampleCount = 160
        var pts: [(Double, Double)] = []
        pts.reserveCapacity(sampleCount)
        for i in 0..<sampleCount {
            let u = Double(i) / Double(sampleCount)
            let pA = fnA(u)
            let pB = fnB(u)
            pts.append(((pA.0 + (pB.0 - pA.0) * blend) * spread, (pA.1 + (pB.1 - pA.1) * blend) * spread))
        }

        var lens: [Double] = []
        lens.reserveCapacity(sampleCount)
        var totalLen = 0.0
        for i in 0..<sampleCount {
            let a = pts[i]
            let b = pts[(i + 1) % sampleCount]
            let seg = hypot(b.0 - a.0, b.1 - a.1)
            lens.append(seg)
            totalLen += seg
        }

        let dotCount = max(6, jsRound(34.0 * (o.iconD ?? 1.0)))
        let dotR = (o.rDot ?? 0.021) * 1.35 * spread
        let breathe = 1 + 0.02 * sin(localT * 3.1)
        let center = size / 2

        var dots: [AIOrbDot] = []
        dots.reserveCapacity(dotCount)
        var j = 0
        var acc = 0.0
        for i in 0..<dotCount {
            let target = Double(i) / Double(dotCount) * totalLen
            while j < sampleCount - 1 && acc + lens[j] < target {
                acc += lens[j]
                j += 1
            }
            let a = pts[j]
            let b = pts[(j + 1) % sampleCount]
            let seg = lens[j]
            let u = seg > 0 ? min(1, (target - acc) / seg) : 0
            let px = (a.0 + (b.0 - a.0) * u) * breathe
            let py = (a.1 + (b.1 - a.1) * u) * breathe
            dots.append(AIOrbDot(x: center + px * size, y: center + py * size, z: 0, r: max(0.35, dotR * size), white: 0.1))
        }
        return finalizeFrame(dots, rMin: o.rMin ?? 0.25)
    }

    // MARK: 4-Color Freefall Orb Palette (#26648E -> #4F8FC0 -> #53D2DC -> #FFE3B3)
    static let freefallPalette: [(r: Double, g: Double, b: Double)] = [
        (38.0 / 255.0, 100.0 / 255.0, 142.0 / 255.0),  // #26648E
        (79.0 / 255.0, 143.0 / 255.0, 192.0 / 255.0),  // #4F8FC0
        (83.0 / 255.0, 210.0 / 255.0, 220.0 / 255.0),  // #53D2DC
        (255.0 / 255.0, 227.0 / 255.0, 179.0 / 255.0), // #FFE3B3
    ]

    static func paletteColor(
        x: Double,
        y: Double,
        size: Double,
        time: Double,
        white: Double,
        alpha: Double,
        softness: Double = 1.0
    ) -> GraphicsContext.Shading {
        let w = min(1.0, max(0.0, white))
        let brightness = 1.0 - w
        let cx = size * 0.5
        let cy = size * 0.5
        let angle = atan2(y - cy, x - cx)
        let swirl = 0.5 + 0.5 * sin(angle * 1.15 - time * 0.35 + (brightness - 0.5) * 1.2)
        let u = min(1.0, max(0.0, swirl * 0.62 + brightness * 0.38))

        let p = freefallPalette
        let rgb: (r: Double, g: Double, b: Double)
        if u < 0.33 {
            let k = u / 0.33
            rgb = (lerp(p[0].r, p[1].r, k), lerp(p[0].g, p[1].g, k), lerp(p[0].b, p[1].b, k))
        } else if u < 0.67 {
            let k = (u - 0.33) / 0.34
            rgb = (lerp(p[1].r, p[2].r, k), lerp(p[1].g, p[2].g, k), lerp(p[1].b, p[2].b, k))
        } else {
            let k = (u - 0.67) / 0.33
            rgb = (lerp(p[2].r, p[3].r, k), lerp(p[2].g, p[3].g, k), lerp(p[2].b, p[3].b, k))
        }

        let finalAlpha = min(1.0, max(0.0, alpha * (0.48 + 0.52 * brightness) * softness))
        return .color(Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: finalAlpha))
    }

    // MARK: Ink color helper (`eb` in bundle)
    static func inkColor(white: Double, alpha: Double, isDark: Bool, tint: (r: Double, g: Double, b: Double)?) -> GraphicsContext.Shading {
        let w = min(1, max(0, white))
        guard let tint else {
            let v = isDark ? 1.0 - w : w
            return .color(Color(.sRGB, red: v, green: v, blue: v, opacity: alpha))
        }
        if isDark {
            let k = 1.0 - w
            return .color(Color(.sRGB, red: tint.r * k, green: tint.g * k, blue: tint.b * k, opacity: alpha))
        } else {
            return .color(
                Color(
                    .sRGB,
                    red: tint.r + (1.0 - tint.r) * w,
                    green: tint.g + (1.0 - tint.g) * w,
                    blue: tint.b + (1.0 - tint.b) * w,
                    opacity: alpha
                )
            )
        }
    }
}
