import Foundation
import simd

/// A ball with its position fixed in the world.
nonisolated struct RankedBall: Identifiable {
    let id: Int
    var position: SIMD3<Float>
    var radius: Float
    /// Average Y, Cb, Cr of the ball's team.
    var teamColor: SIMD3<Float>
    /// 1 is closest. Nil while there is no pallino to measure from.
    var rank: Int?
    /// Gap between the ball's surface and the pallino's, in metres.
    var gap: Float?
}

nonisolated struct Standings {
    var pallino: RankedBall?
    var balls: [RankedBall] = []
}

/// Averages detections over time, so that rankings are steady and one-off mistakes are ignored.
nonisolated struct BallTracker {
    private struct Track {
        let id: Int
        var position: SIMD3<Float>
        var radius: Float
        var color: SIMD3<Float>
        /// Running share of sightings that looked like a pallino.
        var pallinoShare: Float
        var hits: Int
        /// How long the ball has been missing while the camera was looking at its spot.
        var missing: TimeInterval = 0

        var isPallino: Bool { pallinoShare > 0.5 }
    }

    private var tracks: [Track] = []
    private var nextID = 0

    private var lastUpdate: TimeInterval?

    static let matchDistance: Float = 0.07
    static let hitsToConfirm = 3
    /// Balls don't vanish, so allow for a run of bad frames before believing that one was picked up.
    static let pallinoTimeout: TimeInterval = 3
    static let ballTimeout: TimeInterval = 1.5
    static let unconfirmedTimeout: TimeInterval = 0.5

    mutating func reset() {
        tracks = []
        lastUpdate = nil
    }

    /// Confirmed balls in world space, for the detector to recheck.
    var known: [KnownBall] {
        tracks.filter { $0.hits >= Self.hitsToConfirm }
            .map { KnownBall(position: $0.position, radius: $0.radius, isPallino: $0.isPallino) }
    }

    /// `detections` must have world-space positions. Balls that are out of view are remembered,
    /// so the ranking survives the pallino sliding off the edge of the screen.
    mutating func update(_ detections: [DetectedBall], at time: TimeInterval,
                         isInView: (SIMD3<Float>) -> Bool) {
        let elapsed = min(max(time - (lastUpdate ?? time), 0), 0.3)
        lastUpdate = time
        var pairs: [(Float, Int, Int)] = []
        for (d, ball) in detections.enumerated() {
            for (t, track) in tracks.enumerated() {
                let gap = distance(ball.position, track.position)
                if gap < Self.matchDistance { pairs.append((gap, d, t)) }
            }
        }
        var usedDetections = Set<Int>(), usedTracks = Set<Int>()
        for (_, d, t) in pairs.sorted(by: { $0.0 < $1.0 })
        where !usedDetections.contains(d) && !usedTracks.contains(t) {
            usedDetections.insert(d)
            usedTracks.insert(t)
            let ball = detections[d]
            tracks[t].hits += 1
            tracks[t].missing = 0
            let blend = max(0.1, 1 / Float(tracks[t].hits))
            tracks[t].position += (ball.position - tracks[t].position) * blend
            tracks[t].radius += (ball.radius - tracks[t].radius) * blend
            tracks[t].pallinoShare += ((ball.looksLikePallino ? 1 : 0) - tracks[t].pallinoShare) * blend
            tracks[t].color += (ball.color - tracks[t].color) * blend
        }
        for (d, ball) in detections.enumerated() where !usedDetections.contains(d) {
            tracks.append(Track(id: nextID, position: ball.position, radius: ball.radius, color: ball.color,
                                pallinoShare: ball.looksLikePallino ? 1 : 0, hits: 1))
            usedTracks.insert(tracks.count - 1)
            nextID += 1
        }
        for t in tracks.indices where !usedTracks.contains(t) && isInView(tracks[t].position) {
            tracks[t].missing += elapsed
        }
        tracks.removeAll {
            $0.missing > ($0.hits < Self.hitsToConfirm ? Self.unconfirmedTimeout
                          : $0.isPallino ? Self.pallinoTimeout : Self.ballTimeout)
        }
    }

    func standings() -> Standings {
        let confirmed = tracks.filter { $0.hits >= Self.hitsToConfirm }
        // Only one ball can be the pallino. Take the one seen most, unless it has gone missing and
        // another has turned up, which means that it was moved.
        let pallino = confirmed.filter(\.isPallino).max {
            ($0.missing < 1 ? 1 : 0, $0.hits) < ($1.missing < 1 ? 1 : 0, $1.hits)
        }
        let balls = confirmed.filter { !$0.isPallino }
        let colors = Self.teamColors(balls.map(\.color))

        var result = Standings()
        result.pallino = pallino.map {
            RankedBall(id: $0.id, position: $0.position, radius: $0.radius, teamColor: $0.color)
        }
        // The balls in a set are all one size, so share the median radius instead of letting
        // per-ball measuring noise affect the order.
        let radii = balls.map(\.radius).sorted()
        result.balls = zip(balls, colors).map { ball, color in
            var ranked = RankedBall(id: ball.id, position: ball.position, radius: ball.radius, teamColor: color)
            if let pallino {
                let offset = ball.position - pallino.position
                ranked.gap = max(0, length(offset) - radii[radii.count / 2] - pallino.radius)
            }
            return ranked
        }
        if pallino != nil {
            result.balls.sort { $0.gap! < $1.gap! }
            for i in result.balls.indices { result.balls[i].rank = i + 1 }
        }
        return result
    }

    /// Splits the balls into two teams by colour, and gives each ball its team's average colour.
    static func teamColors(_ colors: [SIMD3<Float>]) -> [SIMD3<Float>] {
        guard colors.count > 1 else { return colors }
        // Hue matters more than brightness, which changes with shade.
        func apart(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { length((a - b) * SIMD3(0.4, 1, 1)) }
        var first = colors[0], second = colors[0]
        for a in colors { for b in colors where apart(a, b) > apart(first, second) { first = a; second = b } }
        func mean(_ c: [SIMD3<Float>]) -> SIMD3<Float> { c.reduce(SIMD3(), +) / Float(c.count) }
        guard apart(first, second) > 18 else {
            return Array(repeating: mean(colors), count: colors.count)   // only one team in view
        }
        for _ in 0..<8 {
            let one = colors.filter { apart($0, first) <= apart($0, second) }
            let two = colors.filter { apart($0, first) > apart($0, second) }
            guard !one.isEmpty, !two.isEmpty else { break }
            first = mean(one)
            second = mean(two)
        }
        return colors.map { apart($0, first) <= apart($0, second) ? first : second }
    }
}
