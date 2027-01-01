import MapKit
import SwiftUI

// Glass on iOS (ADR-016): only over a map, the drawn street or scrolling content. Never on forms,
// long text, alerts, Unknown or web answers. Text on it is ink900.

/// The system material under a light cream tint, so a map's colours and roads show through softly.
/// `bar` is the denser tint for bars that page text scrolls under.
/// Solid under Reduce Transparency and Increase Contrast.
struct PlugGlassFill<S: Shape>: View {
    let shape: S
    var solid = false
    var bar = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    private var tint: Double {
        if bar { return scheme == .dark ? PlugTokens.Glass.barDark : PlugTokens.Glass.barLight }
        return scheme == .dark ? PlugTokens.Glass.tintDark : PlugTokens.Glass.tintLight
    }

    var body: some View {
        if solid || reduceTransparency || contrast == .increased {
            shape.fill(PlugTokens.Color.sunk)
        } else {
            shape.fill(.ultraThinMaterial)
                .overlay(shape.fill(PlugTokens.Glass.tint.opacity(tint)))
        }
    }
}

private struct PlugGlassModifier: ViewModifier {
    let radius: CGFloat
    let solid: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(PlugGlassFill(shape: shape, solid: solid))
            .overlay(shape.strokeBorder(edge, lineWidth: PlugShape.rule).allowsHitTesting(false))
    }

    /// One light from the upper right: bright top and right edges, faint left and bottom.
    private var edge: AnyShapeStyle {
        if solid || reduceTransparency || contrast == .increased { return AnyShapeStyle(PlugTokens.Color.ruleControl) }
        let dark = scheme == .dark
        return AnyShapeStyle(LinearGradient(
            colors: [.white.opacity(dark ? PlugTokens.Glass.edgeLitDark : PlugTokens.Glass.edgeLitLight),
                     .white.opacity(dark ? PlugTokens.Glass.edgeDimDark : PlugTokens.Glass.edgeDimLight)],
            startPoint: .topTrailing, endPoint: .bottomLeading))
    }
}

/// The status bar's own strip: nothing over a resting hero, glass once content scrolls under it,
/// and plain paper on a page without a hero.
private struct PlugStatusStrip: ViewModifier {
    let hero: Bool
    let scrolled: Bool

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            GeometryReader { proxy in
                Group {
                    if !hero {
                        PlugTokens.Color.paper
                    } else if scrolled {
                        PlugGlassFill(shape: Rectangle(), bar: true)
                    }
                }
                .frame(height: proxy.safeAreaInsets.top)
                .offset(y: -proxy.safeAreaInsets.top)
            }
            .allowsHitTesting(false)
        }
    }
}

extension View {
    func plugGlass(radius: CGFloat = PlugTokens.Radius.control, solid: Bool = false) -> some View {
        modifier(PlugGlassModifier(radius: radius, solid: solid))
    }

    func plugStatusStrip(hero: Bool, scrolled: Bool) -> some View {
        modifier(PlugStatusStrip(hero: hero, scrolled: scrolled))
    }
}

/// One soft brass light from the upper right (ADR-016), behind a page that has no map or street.
/// Use as a page background: `.background { PlugAmbient() }`. It draws the paper too.
struct PlugAmbient: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        PlugTokens.Color.paper
            .overlay {
                if contrast != .increased {
                    let strength = scheme == .dark ? PlugTokens.Light.darkOpacity : PlugTokens.Light.lightOpacity
                    RadialGradient(colors: [PlugTokens.Color.brandBrass.opacity(strength), PlugTokens.Color.brandBrass.opacity(0)],
                                   center: .topTrailing, startRadius: 0, endRadius: 370)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The top of a page: a map of the rough area with one glass panel over it, and optional controls
/// (`top`) above the panel. Without an area, and at accessibility text sizes, the same content sits
/// on the plain page. Words in the panel are ink900; pass `solid` while it shows quieter inks.
struct PlugHero<Top: View, Panel: View>: View {
    let area: RequestLocation?
    /// Draws the search distance as a circle; a server value, never a guess.
    var radiusMeters: Int? = nil
    var solid = false
    /// Map left clear between the top controls and the panel.
    var clearance: CGFloat = PlugTokens.Space.s12
    @ViewBuilder let top: () -> Top
    @ViewBuilder let panel: () -> Panel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let area = typeSize.isAccessibilitySize ? nil : area
        VStack(alignment: .leading, spacing: 0) {
            top()
                .padding(.horizontal, area == nil ? PlugTokens.Space.s6 : PlugTokens.Space.s2)
            VStack(alignment: .leading, spacing: PlugTokens.Space.s4, content: panel)
                .padding(PlugTokens.Space.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    if area != nil { Color.clear.plugGlass(radius: PlugTokens.Radius.card, solid: solid) }
                }
                .padding(.horizontal, PlugTokens.Space.s2)
                .padding(.top, area == nil ? PlugTokens.Space.s2 : clearance)
        }
        .frame(maxWidth: PlugTokens.Layout.measure, alignment: .leading)
        .frame(maxWidth: .infinity)
        // The map shows below the panel, so Apple's mark is never covered.
        .padding(.bottom, area == nil ? 0 : PlugTokens.Space.s8)
        .background {
            if let area {
                // Up past the status and navigation bars and a pull on the page.
                PlugMapHero(area: area, radiusMeters: radiusMeters).padding(.top, -PlugTokens.Space.s16 * 3)
            }
        }
    }
}

extension PlugHero where Top == EmptyView {
    init(area: RequestLocation?, radiusMeters: Int? = nil, solid: Bool = false,
         clearance: CGFloat = PlugTokens.Space.s12, @ViewBuilder panel: @escaping () -> Panel) {
        self.init(area: area, radiusMeters: radiusMeters, solid: solid, clearance: clearance,
                  top: { EmptyView() }, panel: panel)
    }
}

/// The navigation bar over a map: the title, and the back button when given, on small glass plates.
struct PlugMapBar: ViewModifier {
    let title: String
    let shown: Bool
    let back: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(shown && back != nil)
            .background { if shown && back != nil { KeepsSwipeBack().frame(width: 0, height: 0).accessibilityHidden(true) } }
            .toolbar {
                if shown {
                    ToolbarItem(placement: .principal) {
                        Text(title).plugText(.action).lineLimit(1).fixedSize()
                            .foregroundStyle(PlugTokens.Color.ink900)
                            .padding(.horizontal, PlugTokens.Space.s4)
                            .frame(minHeight: PlugTokens.minTouchTarget)
                            .plugGlass()
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
            .modifier(FlatToolbarButton(systemImage: "chevron.left", label: "Back", placement: .topBarLeading,
                                        plate: true, shown: shown && back != nil) { back?() })
    }
}

/// Hiding the system back button also turns off the edge swipe; this keeps it on.
private struct KeepsSwipeBack: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private weak var previous: UIGestureRecognizerDelegate?
        private weak var gesture: UIGestureRecognizer?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let pop = navigationController?.interactivePopGestureRecognizer, pop.delegate !== self else { return }
            previous = pop.delegate
            gesture = pop
            pop.delegate = self
            pop.isEnabled = true
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if gesture?.delegate === self { gesture?.delegate = previous }
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            (navigationController?.viewControllers.count ?? 0) > 1 && navigationController?.transitionCoordinator == nil
        }
    }
}

/// A still Apple map of a coarse area, slightly softened and warmed, as decoration behind the
/// top of a page. The centre is rounded to about 1 km and never marked. Kept in memory only; plain
/// paper until it arrives and whenever it cannot load.
struct PlugMapHero: View {
    let area: RequestLocation
    var radiusMeters: Int? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var picture: UIImage?
    @State private var drawn: Drawing?

    private struct Drawing: Equatable {
        let latitude, longitude: Double
        let size: CGSize
        let dark: Bool
        let radius: Int?
        func samePlace(as other: Drawing?) -> Bool {
            latitude == other?.latitude && longitude == other?.longitude && dark == other?.dark && radius == other?.radius
        }
    }

    /// Two decimal places, about 1 km: the only position this view gives to Apple Maps.
    static func center(of area: RequestLocation) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: (area.latitude * 100).rounded() / 100,
                               longitude: (area.longitude * 100).rounded() / 100)
    }

    var body: some View {
        GeometryReader { proxy in
            let center = Self.center(of: area)
            // Steps of 64 pt, so a growing ask field does not draw a new map on every line.
            let wanted = Drawing(latitude: center.latitude, longitude: center.longitude,
                                 size: CGSize(width: proxy.size.width.rounded(), height: (proxy.size.height / 64).rounded(.up) * 64),
                                 dark: scheme == .dark, radius: radiusMeters)
            ZStack(alignment: .bottom) {
                PlugTokens.Color.paper
                if let picture {
                    // Cropped from the top only: Apple's mark sits in the bottom corner.
                    Image(uiImage: picture)
                        .saturation(scheme == .dark ? PlugTokens.Glass.mapSaturationDark : PlugTokens.Glass.mapSaturationLight)
                        .colorMultiply(PlugTokens.Glass.map)
                        .transition(.opacity)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
            .clipped()
            .task(id: wanted) { await draw(wanted) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func draw(_ wanted: Drawing) async {
        guard wanted != drawn, wanted.size.width > 0, wanted.size.height > 0 else { return }
        // A map of another area, or in the other appearance, never stays up while this one loads.
        if !wanted.samePlace(as: drawn) { picture = nil; drawn = nil }
        let options = MKMapSnapshotter.Options()
        let map = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
        map.pointOfInterestFilter = .excludingAll
        map.showsTraffic = false
        options.preferredConfiguration = map
        let center = CLLocationCoordinate2D(latitude: wanted.latitude, longitude: wanted.longitude)
        if let radius = wanted.radius {
            // The whole circle, with a margin, across the narrower side.
            let span = Double(radius) * 2.4
            options.region = MKCoordinateRegion(center: center, latitudinalMeters: span, longitudinalMeters: span)
        } else {
            options.camera = MKMapCamera(lookingAtCenter: center, fromDistance: 5_000, pitch: 0, heading: 0)
        }
        options.size = wanted.size
        options.traitCollection = UITraitCollection {
            $0.userInterfaceStyle = wanted.dark ? .dark : .light
            $0.displayScale = scale
        }
        guard let snapshot = try? await MKMapSnapshotter(options: options).start(), !Task.isCancelled else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: PlugTokens.Motion.base)) { picture = Self.image(snapshot, center: center, radius: wanted.radius) }
        drawn = wanted
    }

    /// The map with its search circle, in brand green.
    private static func image(_ snapshot: MKMapSnapshotter.Snapshot, center: CLLocationCoordinate2D, radius: Int?) -> UIImage {
        guard let radius else { return snapshot.image }
        let edge = MKCoordinateRegion(center: center, latitudinalMeters: Double(radius) * 2, longitudinalMeters: 0)
        let middle = snapshot.point(for: center)
        let top = snapshot.point(for: CLLocationCoordinate2D(latitude: center.latitude + edge.span.latitudeDelta / 2,
                                                             longitude: center.longitude))
        let reach = abs(middle.y - top.y)
        let format = UIGraphicsImageRendererFormat()
        format.scale = snapshot.image.scale
        return UIGraphicsImageRenderer(size: snapshot.image.size, format: format).image { _ in
            snapshot.image.draw(at: .zero)
            let green = UIColor(PlugTokens.Color.brandGreen).resolvedColor(with: snapshot.traitCollection)
            let circle = UIBezierPath(ovalIn: CGRect(x: middle.x - reach, y: middle.y - reach, width: reach * 2, height: reach * 2))
            green.withAlphaComponent(0.07).setFill()
            circle.fill()
            green.withAlphaComponent(0.6).setStroke()
            circle.lineWidth = 1
            circle.stroke()
        }
    }
}
