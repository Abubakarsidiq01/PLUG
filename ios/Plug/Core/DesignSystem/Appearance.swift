import SwiftUI
import UIKit

enum PlugAppearance: String, CaseIterable {
    case system, light, dark

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var icon: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max.fill"
        case .dark: "moon.stars.fill"
        }
    }
}

struct AppearanceControl: View {
    @AppStorage("plug.appearance") private var appearance = PlugAppearance.system
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
        VStack(alignment: .leading, spacing: 8) {
            Text("Appearance").plugText(.title2).accessibilityAddTraits(.isHeader)
            layout {
                ForEach(PlugAppearance.allCases, id: \.self) { option in
                    AppearanceButton(option: option, selection: $appearance, reduceMotion: reduceMotion)
                }
            }
            .padding(PlugTokens.Space.s1)
            .background(PlugTokens.Color.sunk, in: RoundedRectangle(cornerRadius: PlugShape.control + PlugTokens.Space.s1, style: .continuous))
        }
        .sensoryFeedback(.selection, trigger: appearance)
    }
}

private struct AppearanceButton: View {
    let option: PlugAppearance
    @Binding var selection: PlugAppearance
    let reduceMotion: Bool
    @State private var anchor = UIView()
    private var selected: Bool { selection == option }

    var body: some View {
        Button {
            guard !selected else { return }
            if !reduceMotion { ThemeWipe.reveal(from: anchor) }
            selection = option
        } label: {
            VStack(spacing: 6) {
                Image(systemName: option.icon).font(.title3)
                Text(option.rawValue.capitalized).font(.subheadline.weight(.medium))
            }
            .foregroundStyle(selected ? PlugTokens.Color.paper : PlugTokens.Color.ink900)
            .frame(maxWidth: .infinity, minHeight: 54)
            .padding(.vertical, 6)
            .background(selected ? PlugTokens.Color.brandGreen : .clear, in: RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous))
            .background(WipeAnchor(view: anchor).allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(PlugPressStyle())
        .accessibilityIdentifier("appearance-" + option.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct WipeAnchor: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Peel away a temporary copy of the old appearance, leaving the live view
/// hierarchy and navigation state in place. Never save a screen image to disk.
@MainActor
private final class ThemeWipe: UIView {
    static func reveal(from anchor: UIView) {
        guard let window = anchor.window, window.windowScene?.activationState == .foregroundActive else { return }
        window.subviews.compactMap { $0 as? ThemeWipe }.forEach { $0.removeFromSuperview() }
        guard let snapshot = window.snapshotView(afterScreenUpdates: false) else { return }
        let cover = ThemeWipe(frame: window.bounds)
        cover.isUserInteractionEnabled = false
        cover.accessibilityElementsHidden = true
        snapshot.frame = cover.bounds
        cover.addSubview(snapshot)
        let origin = anchor.convert(CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: window)
        let radius = hypot(max(origin.x, cover.bounds.width - origin.x), max(origin.y, cover.bounds.height - origin.y))
        func maskPath(_ r: CGFloat) -> CGPath {
            let path = UIBezierPath(rect: cover.bounds)
            path.append(UIBezierPath(ovalIn: CGRect(x: origin.x - r, y: origin.y - r, width: 2 * r, height: 2 * r)))
            return path.cgPath
        }
        let mask = CAShapeLayer()
        mask.frame = cover.bounds
        mask.fillRule = .evenOdd
        mask.path = maskPath(0.1)
        cover.layer.mask = mask
        window.addSubview(cover)
        let wipe = CABasicAnimation(keyPath: "path")
        wipe.fromValue = mask.path
        wipe.toValue = maskPath(radius + 2)
        wipe.duration = 0.46
        wipe.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0, 0.15, 1)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak cover] in cover?.removeFromSuperview() }
        mask.path = maskPath(radius + 2)
        mask.add(wipe, forKey: "appearance")
        CATransaction.commit()
    }
}

private struct CheckStroke: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.width * 0.10, y: rect.height * 0.53))
        path.addLine(to: CGPoint(x: rect.width * 0.39, y: rect.height * 0.81))
        path.addLine(to: CGPoint(x: rect.width * 0.91, y: rect.height * 0.18))
        return path
    }
}

struct DrawnCheck: View {
    let size: CGFloat
    var circled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var complete = false

    var body: some View {
        ZStack {
            if circled { Circle().fill(PlugTokens.Color.brandGreen) }
            let stroke = CheckStroke().trim(from: 0, to: complete || reduceMotion ? 1 : 0)
                .stroke(style: StrokeStyle(lineWidth: size * (circled ? 0.09 : 0.15), lineCap: .round, lineJoin: .round))
            if circled {
                stroke.foregroundStyle(PlugTokens.Color.paper).padding(size * 0.20)
            } else {
                stroke
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.27)) { complete = true }
        }
    }
}

extension AnyTransition {
    static func plugRemoval(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .identity : .asymmetric(insertion: .opacity,
            removal: .opacity.combined(with: .scale(scale: 0.90, anchor: .top)))
    }
}
