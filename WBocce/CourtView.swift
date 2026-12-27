import RealityKit
import SwiftUI

/// The live camera with the pallino and the ranked balls marked.
struct CourtView: View {
    @State private var scanner = CourtScanner()

    var body: some View {
        if !CourtScanner.isSupported {
            ContentUnavailableView("LiDAR needed", systemImage: "sensor.fill",
                                   description: Text("WBocce measures with the LiDAR scanner on iPhone Pro models."))
        } else if scanner.cameraDenied {
            ContentUnavailableView {
                Label("Camera access is off", systemImage: "camera.fill")
            } description: {
                Text("WBocce needs the camera to find the balls.")
            } actions: {
                Link("Open Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
            }
        } else {
            ZStack(alignment: .bottom) {
                ZStack {
                    CameraFeed(scanner: scanner)
                    MarkerOverlay(markers: scanner.markers)
                }
                .ignoresSafeArea()

                if let hint = scanner.hint {
                    Text(hint)
                        .font(.callout.weight(.medium))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: .capsule)
                        .padding()
                }
            }
            .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }
}

private struct CameraFeed: UIViewRepresentable {
    let scanner: CourtScanner

    func makeUIView(context: Context) -> ARView {
        #if targetEnvironment(simulator)
        return ARView(frame: .zero)
        #else
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        scanner.start(in: view)
        return view
        #endif
    }

    func updateUIView(_ view: ARView, context: Context) {}

    func makeCoordinator() -> CourtScanner { scanner }

    static func dismantleUIView(_ view: ARView, coordinator: CourtScanner) {
        coordinator.stop()
    }
}

struct MarkerOverlay: View {
    let markers: [BallMarker]

    var body: some View {
        ZStack {
            ForEach(markers) { MarkerView(marker: $0) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MarkerView: View {
    let marker: BallMarker

    private var tint: Color { marker.isPallino ? .white : Color(ycbcr: marker.color) }
    private var ring: CGFloat { max(marker.radius, 6) + 4 }

    var body: some View {
        ZStack {
            Circle()
                .stroke(.black.opacity(0.6), lineWidth: 6)
                .overlay(Circle().stroke(tint, lineWidth: 3))
                .frame(width: ring * 2, height: ring * 2)
                .position(marker.center)

            if !marker.label.isEmpty {
                VStack(spacing: 1) {
                    Text(marker.label)
                        .font(.title2.bold())
                        .foregroundStyle(marker.isPallino ? .black : .white)
                        .frame(minWidth: 32, minHeight: 32)
                        .background(marker.isPallino ? .white : .black.opacity(0.75), in: .circle)
                        .overlay(Circle().stroke(tint, lineWidth: 2))
                    if let gap = marker.gap {
                        Text(Self.describe(gap))
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .background(.black.opacity(0.6), in: .capsule)
                    }
                }
                .fixedSize()
                .position(x: marker.center.x + ring + 20, y: marker.center.y - ring)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(marker.isPallino ? "Pallino" : "Ball \(marker.label)")
    }

    private static func describe(_ metres: Float) -> String {
        Locale.current.measurementSystem == .metric
            ? String(format: "%.0f cm", metres * 100)
            : String(format: "%.1f in", metres / 0.0254)
    }
}

private extension Color {
    /// Full range BT.601, as used by the camera. Brightened a little to stand out against the ball.
    init(ycbcr c: SIMD3<Float>) {
        let y = max(c.x, 110), cb = c.y - 128, cr = c.z - 128
        func unit(_ v: Float) -> Double { Double(min(max(v / 255, 0), 1)) }
        self.init(red: unit(y + 1.402 * cr), green: unit(y - 0.344 * cb - 0.714 * cr), blue: unit(y + 1.772 * cb))
    }
}

#Preview("Markers") {
    MarkerOverlay(markers: [
        BallMarker(id: 0, center: CGPoint(x: 190, y: 400), radius: 14, label: "P", gap: nil,
                   color: SIMD3(230, 128, 128), isPallino: true),
        BallMarker(id: 1, center: CGPoint(x: 110, y: 340), radius: 28, label: "1", gap: 0.12,
                   color: SIMD3(80, 102, 205), isPallino: false),
        BallMarker(id: 2, center: CGPoint(x: 270, y: 560), radius: 32, label: "2", gap: 0.31,
                   color: SIMD3(65, 187, 106), isPallino: false),
    ])
    .background(.gray)
}
