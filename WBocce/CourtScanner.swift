import ARKit
import Observation
import RealityKit
import UIKit

/// A circle to draw over the live view, in view points.
struct BallMarker: Identifiable {
    let id: Int
    var center: CGPoint
    var radius: CGFloat
    /// "P" for the pallino, otherwise the ball's rank.
    var label: String
    var gap: Float?
    var color: SIMD3<Float>
    var isPallino: Bool
}

/// Runs the AR session, feeds frames to the detector and turns the results into on-screen markers.
@Observable
final class CourtScanner: NSObject {
    private(set) var markers: [BallMarker] = []
    private(set) var hint: String? = "Point the camera at the court"
    private(set) var cameraDenied = false

    static var isSupported: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }

    @ObservationIgnored private weak var view: ARView?
    @ObservationIgnored private var tracker = BallTracker()
    @ObservationIgnored private var standings = Standings()
    @ObservationIgnored private let worker = DetectionWorker()
    @ObservationIgnored private var isDetecting = false
    @ObservationIgnored private var lastDetection: TimeInterval = 0
    @ObservationIgnored private var foundGround = false
    /// Raised on every reset, so results from before it are thrown away.
    @ObservationIgnored private var generation = 0

    private static let detectionInterval: TimeInterval = 0.1

    func start(in view: ARView) {
        self.view = view
        view.session.delegate = self
        run()
    }

    func stop() {
        view?.session.pause()
    }

    private func run() {
        let configuration = ARWorldTrackingConfiguration()
        configuration.frameSemantics = .sceneDepth
        view?.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        reset()
    }

    private func reset() {
        generation += 1
        tracker.reset()
        standings = Standings()
        markers = []
        foundGround = false
    }

    private func detect(in frame: ARFrame) {
        guard !isDetecting, frame.timestamp - lastDetection >= Self.detectionInterval,
              let depth = frame.sceneDepth else { return }
        isDetecting = true
        lastDetection = frame.timestamp

        // Hand over only the buffers. Holding on to the ARFrame would stall the camera.
        let input = DetectionInput(image: frame.capturedImage, depth: depth.depthMap,
                                   confidence: depth.confidenceMap, intrinsics: frame.camera.intrinsics,
                                   cameraToWorld: frame.camera.transform, known: tracker.known)
        let time = frame.timestamp
        let generation = generation
        Task {
            let result = await worker.detect(input)
            isDetecting = false
            guard generation == self.generation, let result else { return }
            foundGround = result.foundGround
            // Without the ground nothing can be found, so that says nothing about missing balls.
            if result.foundGround { tracker.update(result.balls, at: time, isInView: input.isInView) }
            standings = tracker.standings()
        }
    }

    /// Reprojects the balls on every frame, so the circles stay put as the phone moves.
    private func updateMarkers(for frame: ARFrame) {
        guard let view, let orientation = view.window?.windowScene?.effectiveGeometry.interfaceOrientation else { return }
        let size = view.bounds.size
        let camera = frame.camera
        let toCamera = camera.transform.inverse
        let right = SIMD3(camera.transform.columns.0.x, camera.transform.columns.0.y, camera.transform.columns.0.z)

        func marker(_ ball: RankedBall, label: String, isPallino: Bool) -> BallMarker? {
            guard (toCamera * SIMD4(ball.position, 1)).z < -0.1 else { return nil }
            let center = camera.projectPoint(ball.position, orientation: orientation, viewportSize: size)
            let edge = camera.projectPoint(ball.position + right * ball.radius, orientation: orientation, viewportSize: size)
            guard CGRect(origin: .zero, size: size).contains(center) else { return nil }
            return BallMarker(id: ball.id, center: center, radius: hypot(edge.x - center.x, edge.y - center.y),
                              label: label, gap: ball.gap, color: ball.teamColor, isPallino: isPallino)
        }

        var next: [BallMarker] = []
        let pallino = standings.pallino.flatMap { marker($0, label: "P", isPallino: true) }
        if let pallino { next.append(pallino) }
        // Rank only what is on screen. Standings are already sorted, closest first.
        var rank = 0
        for ball in standings.balls {
            guard var ballMarker = marker(ball, label: "", isPallino: false) else { continue }
            if standings.pallino != nil {
                rank += 1
                ballMarker.label = "\(rank)"
            } else {
                ballMarker.gap = nil
            }
            next.append(ballMarker)
        }
        markers = next

        let newHint: String? = if case .normal = camera.trackingState {
            if !foundGround { "Point the camera at the court" }
            else if standings.pallino == nil { "Looking for the pallino. Move closer if it's in view." }
            else if rank == 0 { "Looking for bocce balls" }
            else { nil }
        } else {
            "Move the phone slowly to get started"
        }
        if newHint != hint { hint = newHint }
    }
}

// ARKit calls these on the main queue, because no delegate queue is set.
extension CourtScanner: ARSessionDelegate {
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        if case .normal = frame.camera.trackingState { detect(in: frame) }
        updateMarkers(for: frame)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        reset()
        if (error as? ARError)?.code == .cameraUnauthorized {
            cameraDenied = true
        } else {
            hint = "The camera stopped: \(error.localizedDescription)"
        }
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        run()
    }
}

/// Everything detection needs from an ARFrame. The buffers are only ever read.
nonisolated struct DetectionInput: @unchecked Sendable {
    var image: CVPixelBuffer
    var depth: CVPixelBuffer
    var confidence: CVPixelBuffer?
    var intrinsics: simd_float3x3
    var cameraToWorld: simd_float4x4
    /// Balls already being tracked, in world space.
    var known: [KnownBall]

    /// Whether a world position is comfortably inside the captured image.
    func isInView(_ position: SIMD3<Float>) -> Bool {
        let p = cameraToWorld.inverse * SIMD4(position, 1)
        guard p.z < -0.1 else { return false }
        let u = intrinsics[2][0] - p.x / p.z * intrinsics[0][0]
        let v = intrinsics[2][1] + p.y / p.z * intrinsics[1][1]
        let w = Float(CVPixelBufferGetWidth(image)), h = Float(CVPixelBufferGetHeight(image))
        return u > 0.04 * w && u < 0.96 * w && v > 0.04 * h && v < 0.96 * h
    }
}

/// Runs the detector off the main thread.
actor DetectionWorker {
    private let detector = BallDetector()

    /// Returns detections with positions in world space.
    func detect(_ input: DetectionInput) -> DetectionResult? {
        let image = input.image, depthMap = input.depth
        guard CVPixelBufferGetPlaneCount(image) == 2 else { return nil }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
            CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
        }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1),
              let depthBase = CVPixelBufferGetBaseAddress(depthMap) else { return nil }

        let dw = CVPixelBufferGetWidth(depthMap), dh = CVPixelBufferGetHeight(depthMap)
        var depth: [Float] = []
        depth.reserveCapacity(dw * dh)
        for row in 0..<dh {
            let line = (depthBase + row * CVPixelBufferGetBytesPerRow(depthMap)).assumingMemoryBound(to: Float32.self)
            depth.append(contentsOf: UnsafeBufferPointer(start: line, count: dw))
        }
        var confidence = [UInt8](repeating: 2, count: dw * dh)
        if let map = input.confidence, CVPixelBufferGetWidth(map) == dw, CVPixelBufferGetHeight(map) == dh {
            CVPixelBufferLockBaseAddress(map, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
            if let base = CVPixelBufferGetBaseAddress(map) {
                for row in 0..<dh {
                    let line = (base + row * CVPixelBufferGetBytesPerRow(map)).assumingMemoryBound(to: UInt8.self)
                    for column in 0..<dw { confidence[row * dw + column] = line[column] }
                }
            }
        }

        // ARKit's camera space has y up and z backwards; the detector's has y down and z forwards.
        let k = input.intrinsics, m = input.cameraToWorld
        let up = SIMD3(m.columns.0.y, -m.columns.1.y, -m.columns.2.y)
        let frame = DetectorFrame(
            width: CVPixelBufferGetWidthOfPlane(image, 1), height: CVPixelBufferGetHeightOfPlane(image, 1),
            luma: UnsafePointer(luma.assumingMemoryBound(to: UInt8.self)),
            lumaRowBytes: CVPixelBufferGetBytesPerRowOfPlane(image, 0),
            chroma: UnsafePointer(chroma.assumingMemoryBound(to: UInt8.self)),
            chromaRowBytes: CVPixelBufferGetBytesPerRowOfPlane(image, 1),
            focal: SIMD2(k[0][0], k[1][1]) / 2,
            center: (SIMD2(k[2][0], k[2][1]) + 0.5) / 2 - 0.5,
            depth: depth, depthConfidence: confidence, depthWidth: dw, depthHeight: dh, up: up)

        let toCamera = m.inverse
        let known = input.known.map { ball in
            var ball = ball
            let p = toCamera * SIMD4(ball.position, 1)
            ball.position = SIMD3(p.x, -p.y, -p.z)
            return ball
        }
        var result = detector.detect(frame, known: known)
        for i in result.balls.indices {
            let p = result.balls[i].position
            let world = m * SIMD4(p.x, -p.y, -p.z, 1)
            result.balls[i].position = SIMD3(world.x, world.y, world.z)
        }
        return result
    }
}
