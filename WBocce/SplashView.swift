import SwiftUI

/// The opening scene: the camera pulls back from the fire while embers rise, bocce balls roll in
/// and the title drops into place. Tap to skip.
struct SplashView: View {
    var onFinish: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start: Date?

    private static let duration: TimeInterval = 3.4

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            // With Reduce Motion on, show the finished scene straight away.
            let time = reduceMotion ? Self.duration : start.map { context.date.timeIntervalSince($0) } ?? 0
            GeometryReader { proxy in
                scene(at: max(0, time), size: proxy.size)
            }
        }
        .background(.black)
        .ignoresSafeArea()
        .statusBarHidden()
        .contentShape(.rect)
        .onTapGesture(perform: onFinish)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("WBocce")
        .task {
            start = .now
            try? await Task.sleep(for: .seconds(Self.duration))
            if !Task.isCancelled { onFinish() }
        }
    }

    private func scene(at time: TimeInterval, size: CGSize) -> some View {
        // The picture has black bands above and below; 1.24x is just enough to crop them.
        let zoom = 1.24 + 0.55 * (1 - easeOut(time / 3))
        return ZStack {
            Image("FOLES_RUNNING")
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .scaleEffect(zoom, anchor: UnitPoint(x: 0.25, y: 0.5))

            // Flickering firelight.
            RadialGradient(colors: [.orange.opacity(0.28 + 0.07 * sin(time * 11) + 0.05 * sin(time * 17.3)), .clear],
                           center: UnitPoint(x: 0.55, y: 0.5), startRadius: 0, endRadius: size.height * 0.45)
                .blendMode(.plusLighter)

            LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: UnitPoint(x: 0.5, y: 0.6), endPoint: .bottom)

            if !reduceMotion { Embers(time: time) }

            VStack(spacing: 14) {
                Title(time: time - 0.7)
                RollingBalls(time: time - 0.3, width: size.width)
            }
            .position(x: size.width / 2, y: size.height * 0.81)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}

private func easeOut(_ t: Double) -> Double {
    1 - pow(1 - min(max(t, 0), 1), 3)
}

/// The name, dropped in a letter at a time.
private struct Title: View {
    let time: TimeInterval

    var body: some View {
        HStack(spacing: 1) {
            ForEach(Array("WBocce".enumerated()), id: \.offset) { index, letter in
                let t = time - Double(index) * 0.09
                Text(String(letter))
                    .offset(y: -260 * Self.drop(t))
                    .opacity(min(max(t * 8, 0), 1))
            }
        }
        .font(.system(size: 76, weight: .black, design: .rounded))
        .foregroundStyle(LinearGradient(colors: [.white, Color(red: 1, green: 0.8, blue: 0.4)],
                                        startPoint: .top, endPoint: .bottom))
        .shadow(color: .black.opacity(0.7), radius: 6, y: 4)
        .shadow(color: .orange.opacity(0.6), radius: 18)
        .fixedSize()
    }

    /// Height above rest: 1 at the start, falling to 0 with two fading bounces.
    private static func drop(_ t: Double) -> Double {
        let fall = 0.35
        if t <= 0 { return 1 }
        if t < fall { return 1 - pow(t / fall, 2) }
        var u = t - fall
        for (length, height) in [(0.26, 0.14), (0.16, 0.04)] {
            if u < length {
                let x = u / length
                return height * 4 * x * (1 - x)
            }
            u -= length
        }
        return 0
    }
}

/// Two team balls roll in from either side and come to rest by the pallino.
private struct RollingBalls: View {
    let time: TimeInterval
    let width: CGFloat

    var body: some View {
        ZStack {
            ball(radius: 13, color: Color(white: 0.96), from: -1, restingAt: 0, delay: 0, takes: 1.3)
            ball(radius: 25, color: Color(red: 0.84, green: 0.13, blue: 0.13), from: -1, restingAt: -52, delay: 0.5, takes: 1.6)
            ball(radius: 25, color: Color(red: 0.15, green: 0.36, blue: 0.85), from: 1, restingAt: 84, delay: 0.8, takes: 1.6)
        }
        .frame(height: 50)
    }

    private func ball(radius: CGFloat, color: Color, from side: CGFloat, restingAt x: CGFloat,
                      delay: Double, takes duration: Double) -> some View {
        let away = side * (width / 2 + 40) - x
        let remaining = away * (1 - easeOut((time - delay) / duration))
        // Turning by distance over radius makes it roll instead of slide.
        return BocceBall(radius: radius, color: color, turn: .radians(remaining / radius))
            .offset(x: x + remaining, y: 25 - radius)
    }
}

private struct BocceBall: View {
    let radius: CGFloat
    let color: Color
    let turn: Angle

    var body: some View {
        ZStack {
            Circle().fill(color)
            // Engraved lines, which turn with the ball.
            ZStack {
                ForEach([-0.5, 0, 0.5], id: \.self) { offset in
                    Capsule()
                        .fill(.black.opacity(0.28))
                        .frame(width: radius * 2, height: max(1.5, radius * 0.09))
                        .offset(y: radius * offset)
                }
            }
            .rotationEffect(turn + .degrees(-25))
            // Light and shade, which stay put.
            Circle().fill(RadialGradient(colors: [.white.opacity(0.75), .clear, .black.opacity(0.55)],
                                         center: UnitPoint(x: 0.33, y: 0.28), startRadius: 0, endRadius: radius * 1.6))
        }
        .frame(width: radius * 2, height: radius * 2)
        .clipShape(.circle)
        .shadow(color: .black.opacity(0.6), radius: 4, y: 4)
    }
}

/// Sparks drifting up from the fire.
private struct Embers: View {
    let time: TimeInterval

    var body: some View {
        Canvas { context, size in
            context.blendMode = .plusLighter
            for i in 0..<70 {
                // Fixed pseudo-random traits for each ember.
                func trait(_ n: Double) -> Double {
                    let v = sin(Double(i) * 12.9898 + n * 78.233) * 43758.5453
                    return v - v.rounded(.down)
                }
                let life = 1.6 + 2 * trait(1)
                let age = (time / life + trait(2)).truncatingRemainder(dividingBy: 1)
                let spread = (trait(3) - 0.5) * (0.25 + 0.7 * age)
                let sway = 0.02 * sin(time * (2 + 3 * trait(4)) + 6 * trait(5))
                let x = (0.55 + spread + sway) * size.width
                let y = (0.68 - 0.75 * age) * size.height
                let r = (1 + 2.2 * trait(6)) * (1 - 0.5 * age)
                let glow = sin(age * .pi) * (0.7 + 0.3 * sin(time * 20 + Double(i)))
                let color = Color(red: 1, green: 0.45 + 0.4 * trait(7), blue: 0.15)
                context.fill(Path(ellipseIn: CGRect(x: x - 3 * r, y: y - 3 * r, width: 6 * r, height: 6 * r)),
                             with: .color(color.opacity(0.15 * glow)))
                context.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)),
                             with: .color(color.opacity(glow)))
            }
        }
        .allowsHitTesting(false)
    }
}

#Preview {
    SplashView()
}
